/// Admission of REST calls through the transport pool kernel
/// (`camunda.contract.TransportPoolState`, transport.pool-overflow):
/// synchronous calls wait on their own thread, asynchronous ones queue
/// without blocking any thread, and every slot is released by the engine's
/// completion sink with what the backend reported about its connections.
module camunda.pooladmission;

@safe:

import camunda.config : CamundaConfig, HttpPoolOverflow;
import camunda.contract : InitiationAdmission, InitiationOverflow, PoolAcquire, TransportPoolState, splitTiming;
import camunda.errors : BackpressureException, CamundaException, PoolRejectedException, NetworkException, SendDeadlineException, SendStage;
import camunda.http : HttpEngine, HttpRequest, HttpResult, HttpSink, WireRequest, engineClosedError, toWire;
import camunda.transport : RetryCancellation;
import camunda.safeio : Chan, JoinHandle, Lock, Locked, ThreadSafe, cancelStopAtExit, monoNowMs,
    spawnBackground, stopAtExit;

/// Raised when a call's `RetryCancellation` reports cancelled while it
/// waits for a slot, or between admission and sending: nothing was sent.
class AdmissionCancelledException : CamundaException
{
    this(string msg, string file = __FILE__, size_t line = __LINE__)
    {
        super(msg, file, line);
    }
}

/// Whether `cancel` is set and reports cancelled (a throwing hook counts
/// as cancelled: fail closed).
// Per thread (module-level variables are thread-local in D): the pool whose
// reaper this thread is, and the objects whose first `close` this thread is
// running. A `close` called on such a thread while that close is in progress
// returns at once instead of waiting for itself.
private Object reaperOf;

/// Whether the calling thread is a pool reaper (tests).
version (unittest) package bool onSomeReaper() { return reaperOf !is null; }
package Object[] closingHere;

/// The state behind a close signal (`AdmissionPool`, `Transport`).
package enum CloseState : int
{
    running, /// no close yet, or the elected closer is still running
    pending, /// the closer could not start its thread: the next `close` finishes it
    done,    /// every thread joined and every detached result delivered
}

/// `xs` without its first occurrence of `x`.
package Object[] removeOne(Object[] xs, Object x)
{
    foreach (i, o; xs)
        if (o is x) return xs[0 .. i] ~ xs[i + 1 .. $];
    return xs;
}

private bool isCancelled(RetryCancellation cancel)
{
    if (cancel is null) return false;
    try return cancel.retryCancelled();
    catch (Exception) return true;
}

/// An admitted call: whether the kernel had it open a connection, and when.
struct PoolSlot
{
    bool newConnection;
    long admittedAtMs;
    /// How long admission waited; deducted from the request timeout.
    long waitedMs;
}

/// The transport pool for `cap` calls: HTTP/1.1 (one stream per
/// connection), with `config`'s overflow policy and wait.
TransportPoolState newTransportPool(long cap, const ref CamundaConfig config)
{
    const overflow = config.httpPoolOverflow == HttpPoolOverflow.block
        ? InitiationOverflow.block : InitiationOverflow.failFast;
    return TransportPoolState.make(cap, 1, overflow, config.httpPoolMaxWaitMs);
}

/// The request timeout left after waiting `waitedMs` for admission (at least 1 ms).
long deductWait(long timeoutMs, long waitedMs) pure nothrow @nogc
{
    const left = timeoutMs - (waitedMs > 0 ? waitedMs : 0);
    return left > 1 ? left : 1;
}

unittest
{
    assert(deductWait(200, 0) == 200);
    assert(deductWait(200, 150) == 50);
    assert(deductWait(200, 600) == 1);
}

/// Count one connection the backend opened that the kernel did not reserve
/// (it replaced a closed one). The kernel has no transition for it outside
/// `acquire`, so this does the same bookkeeping as `acquire`'s open.
private void noteOpened(ref TransportPoolState p) pure nothrow @nogc
{
    p.open++;
    if (p.lost > 0)
    {
        p.lost--;
        if (p.reconnects < int.max) p.reconnects++;
    }
}

/// Every idle open connection in `p` closed (the backend dropped its
/// connection cache); connections carrying a call stay open.
void dropIdleConnections(ref TransportPoolState p) pure nothrow @nogc
{
    while (p.open > 0 && p.idleStreams > 0) p.connectionClosed(0);
}

unittest
{
    auto p = TransportPoolState.make(3, 1, InitiationOverflow.failFast, 0);
    p.acquire(0);
    p.acquire(0);
    p.release();
    assert(p.open == 2 && p.inFlight == 1);
    dropIdleConnections(p);
    assert(p.open == 1 && p.inFlight == 1 && p.lost == 1);
    p.release();
    dropIdleConnections(p);
    assert(p.open == 0);
}

/// Set the open connections of idle pool `p` (no call in flight) to the
/// `live` sockets its connection cache holds: closes the backend made
/// count as lost. Extra sockets are a bookkeeping correction, not a
/// reconnect: every socket the backend really opened was already counted
/// when its call was released, so a surplus first takes back a loss
/// counted for a socket that in fact stayed cached (a fresh transfer closed
/// by FORBID_REUSE beside a warm one), then counts as opened.
void reconcileSockets(ref TransportPoolState p, long live) pure nothrow @nogc
{
    if (p.inFlight != 0 || live < 0) return;
    while (p.open > live) p.connectionClosed(0);
    while (p.open < live)
    {
        p.open++;
        if (p.lost > 0) p.lost--;
    }
}

unittest
{
    auto p = TransportPoolState.make(2, 1, InitiationOverflow.failFast, 0);
    p.acquire(0);
    p.acquire(0);
    p.release();
    reconcileSockets(p, 0); // a call in flight: unchanged
    assert(p.open == 2);
    p.release();
    reconcileSockets(p, 1);
    assert(p.open == 1 && p.lost == 1 && p.reconnects == 0);
    reconcileSockets(p, 2);
    assert(p.open == 2 && p.lost == 0 && p.reconnects == 0);
}

unittest
{
    // Cap 1, one cached socket; a fresh transfer opens a second one that
    // FORBID_REUSE closes. Its release counts the cached one lost and
    // reconnected; reconciling to the one cached socket undoes the loss
    // without counting a second reconnect.
    auto p = TransportPoolState.make(1, 1, InitiationOverflow.failFast, 0);
    p.acquire(0);
    p.release();
    p.connectionClosed(0);
    p.acquire(0); // reconnect: lost 1 -> 0, reconnects 1
    p.release();
    p.connectionClosed(0); // the FORBID_REUSE close, counted as a loss
    const before = p.reconnects;
    reconcileSockets(p, 1);
    assert(p.open == 1 && p.lost == 0 && p.reconnects == before);
}

/// Release a call in `p` (`Pool_Release`) from what the backend reported in
/// `r` (`HttpResult.connectionsOpened` / `connectionGone`), applying the
/// actual opens and closes together:
///
/// - a reservation (`reserved`: `acquire` counted a new connection) the call
///   never used is rolled back, and is not a disconnect: a refused or
///   timed-out dial, a call that never reached the wire;
/// - a connection the call opened beyond its reservation replaced a pooled
///   one that had closed (the server or the idle timeout): recorded closed
///   and reopened, which counts a reconnect;
/// - a connection gone when the call ended (`Connection: close`, a dropped
///   socket) is recorded closed with the call on it.
///
/// Where the backend cannot tell (-1), the kernel's reservation stands and
/// a failure after sending counts as a closed connection.
void releaseSlot(ref TransportPoolState p, bool reserved, const ref HttpResult r) pure nothrow @nogc
{
    const failed = r.error.length > 0;
    const neverSent = r.neverSent;
    long opened = r.connectionsOpened;
    int gone = r.connectionGone;
    if (opened < 0) opened = reserved && !neverSent ? 1 : 0;
    if (gone < 0) gone = failed && !neverSent ? 1 : 0;
    // A dial that never carried the request is not an open connection,
    // and its failure is not a disconnect. A refused dial may report no
    // open at all: with a reservation, rolling the reservation back is the
    // only change; no other (healthy) connection is recorded closed.
    if (neverSent && gone == 1 && (opened > 0 || reserved))
    {
        if (opened > 0) opened--;
        gone = 0;
    }
    const res = reserved ? 1 : 0;
    if (opened < res)
    {
        if (p.open > 0) p.open--;
    }
    else
        foreach (_; res .. opened)
        {
            p.connectionClosed(0);
            noteOpened(p);
        }
    if (gone == 1)
    {
        p.connectionClosed(1);
        p.release(true);
    }
    else p.release(false);
}

unittest // releaseSlot: actual opens and closes, reservations rolled back
{
    HttpResult ok;
    ok.connectionsOpened = 1;
    ok.connectionGone = 0;
    // Reserved and used: one idle connection afterwards.
    auto p = TransportPoolState.make(1, 1, InitiationOverflow.failFast, 0);
    assert(p.acquire(0).newConnection);
    releaseSlot(p, true, ok);
    assert(p.open == 1 && p.inFlight == 0 && p.idleStreams == 1 && p.reconnects == 0);

    // A refused first dial: rolled back, no connection, no reconnect later.
    HttpResult refused;
    refused.error = "Couldn't connect to server";
    refused.stage = SendStage.notSent;
    refused.connectionsOpened = 1;
    refused.connectionGone = 1;
    auto q = TransportPoolState.make(1, 1, InitiationOverflow.failFast, 0);
    assert(q.acquire(0).newConnection);
    releaseSlot(q, true, refused);
    assert(q.open == 0 && q.lost == 0 && q.inFlight == 0);
    assert(q.acquire(0).newConnection);
    releaseSlot(q, true, ok);
    assert(q.reconnects == 0, "a refused dial counted as a disconnect");

    // A synchronous configuration error: nothing opened, nothing closed.
    HttpResult cfg;
    cfg.error = "bad TLS option";
    cfg.configError = true;
    auto c = TransportPoolState.make(1, 1, InitiationOverflow.failFast, 0);
    assert(c.acquire(0).newConnection);
    releaseSlot(c, true, ok);
    assert(!c.acquire(0).newConnection);
    releaseSlot(c, false, cfg);
    assert(c.open == 1 && c.lost == 0, "a configuration error closed a healthy socket");

    // Cap 1: libcurl replaced a stale idle connection. The close and the
    // replacement apply together, on this call.
    HttpResult replaced = ok;
    auto s = TransportPoolState.make(1, 1, InitiationOverflow.failFast, 0);
    assert(s.acquire(0).newConnection);
    releaseSlot(s, true, ok);
    assert(!s.acquire(0).newConnection);
    releaseSlot(s, false, replaced);
    assert(s.open == 1 && s.lost == 0 && s.reconnects == 1);

    // `Connection: close` on a 200: the socket is gone afterwards.
    HttpResult closed = ok;
    closed.connectionGone = 1;
    auto k = TransportPoolState.make(1, 1, InitiationOverflow.failFast, 0);
    assert(k.acquire(0).newConnection);
    releaseSlot(k, true, closed);
    assert(k.open == 0 && k.lost == 1 && k.inFlight == 0 && k.orphaned == 0);
    assert(k.acquire(0).newConnection && k.reconnects == 1);

    // Unknown (WinHTTP): the reservation stands; a sent failure closes it.
    HttpResult unknown;
    auto w = TransportPoolState.make(1, 1, InitiationOverflow.failFast, 0);
    assert(w.acquire(0).newConnection);
    releaseSlot(w, true, unknown);
    assert(w.open == 1);
    HttpResult dropped;
    dropped.error = "connection reset";
    dropped.stage = SendStage.sent;
    assert(!w.acquire(0).newConnection);
    releaseSlot(w, false, dropped);
    assert(w.open == 0 && w.lost == 1 && w.inFlight == 0);

    // A refused dial reporting no open (gone or not) while another call is
    // in flight: only the reservation is rolled back; the busy connection
    // stays counted.
    foreach (goneFlag; [0, 1, -1])
    {
        HttpResult noOpen;
        noOpen.error = "Couldn't connect to server";
        noOpen.stage = SendStage.notSent;
        noOpen.connectionsOpened = 0;
        noOpen.connectionGone = goneFlag;
        auto m = TransportPoolState.make(3, 1, InitiationOverflow.failFast, 0);
        assert(m.acquire(0).newConnection); // in flight on a healthy socket
        assert(m.acquire(0).newConnection); // reserves a second
        releaseSlot(m, true, noOpen);
        assert(m.open == 1 && m.lost == 0 && m.inFlight == 1 && m.orphaned == 0,
            "a refused dial removed a healthy connection");
        releaseSlot(m, true, ok);
        assert(m.open == 1 && m.inFlight == 0 && m.reconnects == 0);
    }
}

/// An asynchronous call waiting for a slot.
private struct Waiter
{
    WireRequest req;
    ThreadSafe!HttpSink sink;
    long tag;
    long startMs;
    /// Its own request timeout (`long.max`: none).
    long budgetMs;
    /// When set and cancelled, the call is dropped unsent.
    RetryCancellation cancel;
    /// Set once the kernel has answered `wait` for it. Before that (its
    /// first probe) the pool's maximum wait does not apply, as on the
    /// synchronous path: an idle pool admits it however long it took to
    /// reach the queue.
    bool probed;
    /// Non-zero: a synchronous caller's place in the queue (`admit`), with
    /// no request or sink. The step grants it a slot in arrival order with
    /// the asynchronous calls; its own thread handles its deadlines.
    long syncId;
}

/// What the queue decided for a synchronous caller's place (`admit`).
private struct SyncGrant
{
    bool admitted;
    PoolSlot slot;
}

/// What to do, outside the locks, with a waiter the queue moved on.
private struct Action
{
    Waiter w;
    /// Admitted: submit with this slot; otherwise deliver `failure`.
    bool admitted;
    PoolSlot slot;
    HttpResult failure;
}

/// One transport pool with its admission queue. A transport has two
/// (`Transport`): ordinary calls, and long polls (job activation,
/// `awaitCompletion`) with their own cap, so long polls can never take the
/// slots job completions need.
private enum Expiry { none, send, budget, pool }

/// The SDK-managed auth headers of a call, read again once it is admitted:
/// an OAuth token may expire while the call waits for a slot. Implemented
/// by `Transport`; must be thread-safe.
interface AdmissionAuth
{
    /// The headers to set on an admitted call (empty: keep its own). With
    /// `mayFetch` false never blocks and returns false when a token must
    /// first be fetched. Throws when getting them fails.
    bool admittedHeaders(out string[string] h, bool mayFetch);
    /// The result to deliver for a failure thrown by `admittedHeaders`.
    HttpResult authFailure(Exception e, long tag);
}

/// `headers` with every entry of `fresh` set, replacing any header of the
/// same name in another case.
private string[string] withHeaders(const string[string] headers, const string[string] fresh)
{
    import std.uni : sicmp;
    string[string] r;
    outer: foreach (k, v; headers)
    {
        foreach (f, _; fresh) if (sicmp(f, k) == 0) continue outer;
        r[k] = v;
    }
    foreach (k, v; fresh) r[k] = v;
    return r;
}

final class AdmissionPool
{
    private shared Locked!TransportPoolState _pool;
    private HttpEngine _engine;
    /// The setting that sets the cap, for messages.
    private string _capName;
    private long _cap;
    private bool _block;
    private long _maxWaitMs;
    // The asynchronous queue, under `_qlock` (taken before the pool's lock,
    // never after it).
    private Lock _qlock;
    private Waiter[] _waiters;
    /// Decisions for synchronous callers queued in `_waiters`, by `syncId`
    /// (under `_qlock`).
    private SyncGrant[long] _grants;
    private long _nextSyncId;
    /// Bumped (under `_qlock` and the pool's lock) on every grant, so a
    /// synchronous caller waiting on the pool's lock wakes for it.
    private shared long _grantSeq;
    private bool _closed;
    /// `_closed`, readable without `_qlock` (the synchronous waiters'
    /// predicate runs under the pool's lock only).
    private shared bool _closing;
    private bool _reaping;
    /// Set when the queue changes, so the reaper recomputes its deadline.
    private shared bool _wake;
    // The reaper thread (running, or the last one), under `_threadLock`.
    private Lock _threadLock;
    // Serialises `close`, so a concurrent caller waits for the reaper join
    // in progress instead of returning while the reaper still runs.
    private Lock _closeLock;
    /// Set (under `_closeLock`) by the first `close`.
    private bool _closeStarted;
    /// The shutdown state (`CloseState`): later callers wait for `done`,
    /// or take over a shutdown left `pending`.
    private shared Locked!int _closedSignal;
    /// The newest `HttpResult.socketSeq` seen (under `_qlock`).
    private long _socketSeq;
    /// The socket count of that snapshot, -1 when unknown or invalidated by
    /// a cache drop (atomic: the drop callback does not take `_qlock`).
    private shared long _socketCount = -1;
    private JoinHandle _reaper;
    private size_t _exitStop;

    /// A pool of `cap` calls on `engine`, with `config`'s overflow policy.
    /// `auth`, when set, refreshes an admitted call's auth headers (see
    /// `AdmissionAuth`).
    this(HttpEngine engine, long cap, string capName, const ref CamundaConfig config,
        AdmissionAuth auth = null)
    {
        _auth = auth;
        import core.atomic : atomicStore;
        atomicStore(_pool, new shared Locked!TransportPoolState(newTransportPool(cap, config)));
        _engine = engine;
        _capName = capName;
        _cap = cap;
        _block = config.httpPoolOverflow == HttpPoolOverflow.block;
        _maxWaitMs = config.httpPoolMaxWaitMs;
        _qlock = new Lock;
        _threadLock = new Lock;
        _closeLock = new Lock;
        _closedSignal = new shared Locked!int(CloseState.running);
        // The engine closes every idle cached socket when it drops its
        // cache: count them closed, so the next admission never reuses one.
        auto self = this;
        engine.onCacheDropped(() nothrow @safe {
            import core.atomic : atomicStore;
            atomicStore(self._socketCount, -1L);
            try self.pool.update((ref TransportPoolState p) { dropIdleConnections(p); });
            catch (Exception) {}
        });
    }

    /// This pool as a value other threads may hold.
    ThreadSafe!AdmissionPool threadSafe()
    {
        // The kernel state is `Locked`, the queue is under `_qlock`, the
        // reaper fields under `_threadLock`, `_wake` is atomic, the rest is
        // fixed at construction, and `HttpEngine` locks its own.
        return ThreadSafe!AdmissionPool.assumeThreadSafe(this);
    }

    private shared(Locked!TransportPoolState) pool()
    {
        import core.atomic : atomicLoad;
        return atomicLoad(_pool);
    }

    /// A snapshot of the kernel state.
    TransportPoolState snapshot() { return pool.get(); }

    /// Tests: hold (`true`) or free (`false`) one slot as a call in flight would.
    version (unittest) package void holdSlotForTest(bool hold)
    {
        pool.update((ref TransportPoolState p) { if (hold) p.acquire(0); else p.release(); });
    }

    /// Calls waiting in the asynchronous queue.
    size_t queued() { return _qlock.run(() => asyncWaiting); }

    /// Asynchronous calls in the queue (under `_qlock`).
    private size_t asyncWaiting() const
    {
        size_t n;
        foreach (ref w; _waiters) if (!w.syncId) n++;
        return n;
    }

    /// Synchronous callers in the queue (tests).
    version (unittest) package size_t syncQueued()
    {
        return _qlock.run(() => _waiters.length - asyncWaiting);
    }

    private PoolRejectedException rejected(long waitedMs) const
    {
        import std.conv : to;
        return new PoolRejectedException("transport pool full: " ~ _cap.to!string
            ~ " calls in flight (" ~ _capName ~ ")"
            ~ (_block ? ", waited " ~ waitedMs.to!string ~ " ms" : ""));
    }

    private static string budgetMessage(long waitedMs)
    {
        import std.conv : to;
        return "request timed out after " ~ waitedMs.to!string ~ " ms waiting for a transport pool slot";
    }

    private enum sendBeforeMessage =
        "not sent: the latest send time passed while waiting for a transport pool slot";
    private enum cancelledMessage =
        "not sent: the call was cancelled while waiting for a transport pool slot";
    /// How often a waiter with a cancellation rechecks it.
    private enum cancelPollMs = 50;

    /// What stops an admitted call from being sent now: the original
    /// deadlines rechecked at the moment of sending (time may have passed
    /// since admission, e.g. in another call's callback), and cancellation.
    /// Returns `HttpResult.init` (no error) when it may go; otherwise the
    /// not-sent result to deliver.
    private static HttpResult preSend(long now, long startMs, long budgetMs, long sendBeforeMonoMs,
        RetryCancellation cancel)
    {
        HttpResult f;
        if (isCancelled(cancel))
        {
            f.notSent = true;
            f.error = cancelledMessage;
        }
        else if (sendBeforeMonoMs != long.max && now >= sendBeforeMonoMs)
        {
            f.notSent = true;
            f.error = sendBeforeMessage;
        }
        else if (budgetMs != long.max && now - startMs >= budgetMs)
        {
            f.error = budgetMessage(now - startMs);
            f.stage = SendStage.notSent;
        }
        return f;
    }

    /// `preSend` with the cancellation hook run first and the clock sampled
    /// after it, so a slow hook can never let a stale `now` pass a deadline
    /// that expired while it ran. `now` is that sample, for the remaining
    /// engine timeout.
    private static HttpResult preSendNow(out long now, long startMs, long budgetMs, long sendBeforeMonoMs,
        RetryCancellation cancel)
    {
        const cancelled = isCancelled(cancel);
        now = monoNowMs;
        if (cancelled)
        {
            HttpResult f;
            f.notSent = true;
            f.error = cancelledMessage;
            return f;
        }
        return preSend(now, startMs, budgetMs, sendBeforeMonoMs, null);
    }

    /// Admit a call on this thread (`Pool_Acquire`): at once under the cap;
    /// over it, FAIL_FAST raises and BLOCK waits on this thread until a slot
    /// frees, raising `BackpressureException` (status 0, nothing sent) once
    /// it has waited the pool's maximum. It never waits past the request's
    /// own timeout (`requestBudgetMs`, a not-sent `NetworkException`) or its
    /// latest send time (`sendBeforeMonoMs`, `SendDeadlineException`).
    /// A set `cancel` that reports cancelled ends the wait with
    /// `AdmissionCancelledException` (rechecked every `cancelPollMs`).
    ///
    /// A caller that must wait takes its place in the same queue as the
    /// asynchronous calls (`submit`) and is admitted in arrival order with
    /// them: a later call never passes an earlier synchronous waiter.
    PoolSlot admit(long requestBudgetMs = long.max, long sendBeforeMonoMs = long.max,
        RetryCancellation cancel = null)
    {
        import core.atomic : atomicLoad;
        const start = monoNowMs;
        if (isCancelled(cancel)) throw new AdmissionCancelledException(cancelledMessage);
        PoolAcquire r;
        long now, id;
        Expiry stop;
        bool closed;
        Action[] actions;
        _qlock.run({
            // Shutdown is checked under the same lock as `acquire`, so a
            // waiter never outlives `close` until its pool timeout.
            if (_closed) { closed = true; return; }
            pool.update((ref TransportPoolState p) {
                // The first probe always asks with zero wait, so a clock
                // tick before the lock cannot reject an idle pool.
                now = monoNowMs;
                stop = expiry(now, start, requestBudgetMs, sendBeforeMonoMs, false);
                if (stop != Expiry.none && stop != Expiry.pool) return;
                stop = Expiry.none;
                // Nobody queued (or FAIL_FAST, which never queues): ask the
                // kernel directly. Otherwise queue behind the earlier calls.
                if (!_block || !hasWaiters)
                {
                    r = p.acquire(0);
                    if (r.admission != InitiationAdmission.wait) return;
                }
                id = ++_nextSyncId;
                Waiter w;
                w.syncId = id;
                w.startMs = start;
                w.budgetMs = long.max;
                w.probed = true;
                _waiters ~= w;
                step(p, now, null, actions);
            });
        });
        run(actions);
        if (closed) throw new CamundaException(engineClosedError);
        if (stop == Expiry.send) throw new SendDeadlineException(sendBeforeMessage);
        if (!id)
        {
            if (r.admission == InitiationAdmission.admitted) return PoolSlot(r.newConnection, now, now - start);
            throw rejected(0);
        }
        for (;;)
        {
            SyncGrant g;
            bool granted;
            long seen;
            _qlock.run({
                seen = atomicLoad(_grantSeq);
                granted = takeGrant(id, g);
                if (!granted && _closed) closed = true;
            });
            if (granted) return grantedSlot(g, start, requestBudgetMs, sendBeforeMonoMs);
            if (closed) throw new CamundaException(engineClosedError);
            const cancelledNow = isCancelled(cancel);
            now = monoNowMs;
            stop = expiry(now, start, requestBudgetMs, sendBeforeMonoMs, true);
            if (cancelledNow || stop != Expiry.none)
            {
                // Leave the queue, unless the slot was granted meanwhile
                // (`perform` rechecks the deadlines before sending).
                Action[] acts;
                _qlock.run({
                    granted = takeGrant(id, g);
                    if (granted) return;
                    removeSync(id);
                    if (!_closed) pool.update((ref TransportPoolState p) { step(p, now, null, acts); });
                });
                run(acts);
                if (granted) return grantedSlot(g, start, requestBudgetMs, sendBeforeMonoMs);
                if (cancelledNow) throw new AdmissionCancelledException(cancelledMessage);
                if (stop == Expiry.send) throw new SendDeadlineException(sendBeforeMessage);
                if (stop == Expiry.budget)
                {
                    auto n = new NetworkException(budgetMessage(now - start));
                    n.stage = SendStage.notSent;
                    throw n;
                }
                throw rejected(now - start);
            }
            const elapsed = now - start;
            long left = _maxWaitMs > 0 ? _maxWaitMs - elapsed : long.max;
            if (requestBudgetMs != long.max && requestBudgetMs - elapsed < left) left = requestBudgetMs - elapsed;
            if (sendBeforeMonoMs != long.max && sendBeforeMonoMs - now < left) left = sendBeforeMonoMs - now;
            if (cancel !is null && cancelPollMs < left) left = cancelPollMs;
            if (left > 1_000) left = 1_000;
            pool.await((ref const TransportPoolState p) => atomicLoad(_grantSeq) != seen || atomicLoad(_closing),
                (ref TransportPoolState p) {}, left > 1 ? left : 1);
        }
    }

    /// Whether any call or synchronous caller is queued (under `_qlock`).
    private bool hasWaiters() const { return _waiters.length > 0; }

    /// Take the decision for synchronous caller `id` (under `_qlock`).
    private bool takeGrant(long id, out SyncGrant g)
    {
        if (auto pg = id in _grants)
        {
            g = *pg;
            _grants.remove(id);
            return true;
        }
        return false;
    }

    /// Remove synchronous caller `id` from the queue (under `_qlock`).
    private void removeSync(long id)
    {
        foreach (i, ref w; _waiters)
            if (w.syncId == id)
            {
                _waiters = _waiters[0 .. i] ~ _waiters[i + 1 .. $];
                return;
            }
    }

    /// The slot granted to a synchronous waiter, or the error it gets. A
    /// grant decided after one of the waiter's deadlines (its thread was
    /// descheduled past it) is given back and fails with the deadline that
    /// expired first at the grant time (send time, then pool, then budget),
    /// as if the waiter had checked in time: never sent.
    private PoolSlot grantedSlot(SyncGrant g, long start, long requestBudgetMs, long sendBeforeMonoMs)
    {
        if (!g.admitted) throw rejected(monoNowMs - start);
        auto s = g.slot;
        s.waitedMs = s.admittedAtMs - start;
        const late = expiry(s.admittedAtMs, start, requestBudgetMs, sendBeforeMonoMs, true);
        if (late == Expiry.none) return s;
        HttpResult f;
        f.stage = SendStage.notSent;
        f.notSent = true;
        release(s, f);
        if (late == Expiry.send) throw new SendDeadlineException(sendBeforeMessage);
        if (late == Expiry.budget)
        {
            auto n = new NetworkException(budgetMessage(s.waitedMs));
            n.stage = SendStage.notSent;
            throw n;
        }
        throw rejected(s.waitedMs);
    }

    /// Admit `req` and submit it to the engine without blocking: at once
    /// under the cap; over it, FAIL_FAST delivers a `poolRejected` result
    /// and BLOCK queues the call. A queued call is admitted when a slot is
    /// released, and fails when its deadline passes first (the pool's
    /// maximum wait, its request timeout, or its latest send time, which
    /// delivers `notSent`). Every result reaches `sink`, carrying `tag`.
    /// A set `cancel` that reports cancelled before the call is sent drops
    /// it, delivered as not sent (e.g. a job worker's activation after the
    /// worker gave up at its shutdown deadline).
    void submit(ref HttpRequest req, ThreadSafe!HttpSink sink, long tag, RetryCancellation cancel = null)
    {
        import core.atomic : atomicStore;
        req.pooled = true;
        auto w = Waiter(toWire(req), sink, tag, monoNowMs, req.timeoutMs > 0 ? req.timeoutMs : long.max, cancel);
        Action[] actions;
        bool startReaper, closed;
        // Only this call's own hook runs here, outside the locks: the other
        // waiters' hooks are caller code of other requests and are polled
        // by the reaper, never on a submitting thread.
        version (unittest) tlsInSubmit = true;
        RetryCancellation[] cancelled;
        if (isCancelled(cancel)) cancelled ~= cancel;
        version (unittest) tlsInSubmit = false;
        _qlock.run({
            if (_closed)
            {
                closed = true;
                return;
            }
            _waiters ~= w;
            atomicStore(_wake, true);
            // Wakes the reaper too (every update notifies the pool's waiters).
            pool.update((ref TransportPoolState p) { step(p, monoNowMs, cancelled, actions); });
            if (asyncWaiting && !_reaping)
            {
                _reaping = true;
                startReaper = true;
            }
        });
        if (closed)
        {
            deliverQuietly(w, closedResult());
            return;
        }
        run(actions);
        if (startReaper) spawnReaper();
    }

    /// Release `slot` with the call's result (in the engine's completion
    /// sink, before the result is passed on), then admit queued calls.
    void release(PoolSlot slot, const ref HttpResult r)
    {
        // Runs on the engine's I/O thread (from `PoolSink.deliver`), before
        // the completed call's caller is woken: never call a queued call's
        // `retryCancelled` hook here. A hook is caller code and may wait for
        // a lock that caller holds. The reaper (and `submit`, on a caller's
        // thread) poll hooks every `cancelPollMs` and drop the calls they
        // find cancelled; one cancelled since the last poll may still be
        // admitted here, as cancellation is only polled.
        version (unittest)
        {
            tlsInRelease = true;
            scope (exit) tlsInRelease = false;
        }
        Action[] actions;
        _qlock.run({
            pool.update((ref TransportPoolState p) {
                releaseSlot(p, slot.newConnection, r);
                // The newest socket count of this pool's cache (#223): with
                // no call in flight, the open connections are exactly the
                // sockets the cache holds. The count is kept, so a last
                // release without a snapshot (a call that never reached the
                // engine) still reconciles against it.
                import core.atomic : atomicLoad, atomicStore;
                if (r.poolSockets >= 0 && r.socketSeq > _socketSeq)
                {
                    _socketSeq = r.socketSeq;
                    atomicStore(_socketCount, r.poolSockets);
                }
                const known = atomicLoad(_socketCount);
                if (p.inFlight == 0 && known >= 0) reconcileSockets(p, known);
                if (!_closed) step(p, monoNowMs, null, actions);
            });
        });
        run(actions, false);
    }

    /// Which of a waiter's deadlines expired first by `now`: its latest send
    /// time, its request budget, or (BLOCK) the pool's maximum wait. Ties go
    /// to the send time, then the pool. A zero maximum wait never expires
    /// here: the kernel's zero-wait probe admits or rejects the call.
    private Expiry expiry(long now, long startMs, long budgetMs, long sendBeforeMonoMs,
        bool budgetApplies) const pure nothrow @nogc
    {
        long at = long.max;
        Expiry which = Expiry.none;
        if (sendBeforeMonoMs != long.max && now >= sendBeforeMonoMs)
        {
            at = sendBeforeMonoMs;
            which = Expiry.send;
        }
        if (_block && _maxWaitMs > 0 && now - startMs >= _maxWaitMs && startMs + _maxWaitMs < at)
        {
            at = startMs + _maxWaitMs;
            which = Expiry.pool;
        }
        if (budgetApplies && budgetMs != long.max && now - startMs >= budgetMs && startMs + budgetMs < at)
        {
            at = startMs + budgetMs;
            which = Expiry.budget;
        }
        return which;
    }

    /// The queued calls' cancellations that report cancelled, evaluated
    /// outside every pool lock: a hook is caller code and may take an
    /// application lock held by a thread that is submitting to this pool.
    /// `extra` (when set) is added as already evaluated.
    private RetryCancellation[] cancelledWaiters(RetryCancellation extra = null)
    {
        RetryCancellation[] hooks;
        _qlock.run({
            foreach (ref w; _waiters)
                if (w.cancel !is null) hooks ~= w.cancel;
        });
        RetryCancellation[] out_;
        if (extra !is null) out_ ~= extra;
        foreach (c; hooks)
            if (isCancelled(c)) out_ ~= c;
        return out_;
    }

    /// Expire overdue waiters and those whose cancellation was found set
    /// (`cancelled`, evaluated before the locks), then admit from the head
    /// while slots are free. Runs under `_qlock` and the pool's lock and
    /// calls no caller code.
    private void step(ref TransportPoolState p, long now, const(RetryCancellation)[] cancelled,
        ref Action[] actions)
    {
        static bool among(const(RetryCancellation)[] set, const RetryCancellation c)
        {
            if (c is null) return false;
            foreach (x; set)
                if (x is c) return true;
            return false;
        }
        version (unittest)
        {
            tlsInStep = true;
            scope (exit) tlsInStep = false;
        }
        // Every action taken from the queue counts as being handed over
        // until `run` has delivered or submitted it (see `sweepCancelled`).
        const before = actions.length;
        scope (exit) _handing += actions.length - before;
        if (!_waiters.length) return;
        Waiter[] keep;
        foreach (ref w; _waiters)
        {
            // A synchronous caller handles its own deadlines (`admit`).
            if (w.syncId)
            {
                keep ~= w;
                continue;
            }
            const waited = now - w.startMs;
            HttpResult f;
            auto e = expiry(now, w.startMs, w.budgetMs, w.req.sendBeforeMonoMs, true);
            // First probe: the pool's maximum wait starts after a `wait`.
            // The request timeout still applies.
            if (!w.probed && e == Expiry.pool)
                e = w.budgetMs != long.max && waited >= w.budgetMs ? Expiry.budget : Expiry.none;
            if (among(cancelled, w.cancel))
            {
                f.notSent = true;
                f.error = cancelledMessage;
            }
            else if (e == Expiry.send)
            {
                f.notSent = true;
                f.error = sendBeforeMessage;
            }
            else if (e == Expiry.budget)
            {
                f.error = budgetMessage(waited);
                f.stage = SendStage.notSent;
            }
            else if (e == Expiry.pool)
            {
                // The kernel rejects a call that has waited its maximum.
                f.poolRejected = true;
                f.stage = SendStage.notSent;
                f.error = rejected(waited).msg;
            }
            else
            {
                keep ~= w;
                continue;
            }
            actions ~= Action(w, false, PoolSlot.init, f);
        }
        // Admit in arrival order while the kernel has room, synchronous
        // callers and asynchronous calls alike (one FIFO order).
        size_t taken;
        bool granted;
        foreach (ref w; keep)
        {
            if (w.syncId)
            {
                // Asked with zero wait: its own thread applies the pool's
                // maximum wait.
                const s = p.acquire(0);
                if (s.admission == InitiationAdmission.wait) break;
                taken++;
                _grants[w.syncId] = SyncGrant(s.admission == InitiationAdmission.admitted,
                    PoolSlot(s.newConnection, now, 0));
                granted = true;
                continue;
            }
            // BLOCK with a zero maximum wait: ask the kernel with zero wait,
            // so a clock tick since the call arrived cannot reject an idle
            // pool (it admits, or rejects when full). A first probe also
            // asks with zero wait.
            const waited = !w.probed || (_block && _maxWaitMs == 0) ? 0 : now - w.startMs;
            const a = p.acquire(waited);
            if (a.admission == InitiationAdmission.wait) break;
            taken++;
            if (a.admission == InitiationAdmission.admitted)
            {
                actions ~= Action(w, true, PoolSlot(a.newConnection, now, waited));
                continue;
            }
            HttpResult f;
            f.poolRejected = true;
            f.stage = SendStage.notSent;
            f.error = rejected(waited).msg;
            actions ~= Action(w, false, PoolSlot.init, f);
        }
        _waiters = keep[taken .. $];
        foreach (ref w; _waiters) w.probed = true;
        if (granted)
        {
            import core.atomic : atomicOp;
            atomicOp!"+="(_grantSeq, 1);
        }
        // Waiters were removed (admitted or ended): wake the reaper so it
        // recomputes its deadline from the queue left, or exits (#200).
        if (actions.length > before)
        {
            import core.atomic : atomicStore;
            atomicStore(_wake, true);
        }
    }

    /// Submit the admitted calls; end the failed ones.
    /// `hooks`: whether this thread may call `retryCancelled` hooks (not
    /// on the engine's I/O thread, see `release`). `onReaper`: this is the
    /// reaper thread.
    ///
    /// One rule for every call taken off the queue (#200): it gets exactly
    /// one terminal result, delivered by the reaper with no lock held, and
    /// its slot (when admitted) is released exactly once. Off the reaper a
    /// failure releases the slot at once, then goes to the reaper as an
    /// unadmitted action carrying its result: a sink is caller code and may
    /// wait for a lock the submitting (or I/O) thread holds.
    private void run(Action[] actions, bool hooks = true, bool onReaper = false)
    {
        Action[] deferred;
        scope (exit) if (deferred.length) defer(deferred);
        foreach (ref a; actions)
        {
            // On the engine's I/O thread (`hooks` false, from `release`),
            // run no caller code: an admitted call whose cancellation must
            // be rechecked is sent by the reaper.
            if (!onReaper && (!a.admitted || (!hooks && a.w.cancel !is null)))
            {
                deferred ~= a;
                continue;
            }
            // The auth headers are read again after admission (a token may
            // have expired in the queue). Only the reaper may wait for a
            // token fetch; elsewhere a call whose token must be fetched goes
            // to the reaper, still counted as being handed over.
            string[string] fresh;
            Exception authError;
            if (a.admitted && _auth !is null)
            {
                bool ready;
                try ready = _auth.admittedHeaders(fresh, false);
                catch (Exception e)
                {
                    ready = true;
                    authError = e;
                }
                if (!ready && !onReaper)
                {
                    deferred ~= a;
                    continue;
                }
                if (!ready)
                {
                    // A call cancelled while it waited for its slot is not
                    // held up by a token fetch.
                    long ignored;
                    auto late = preSendNow(ignored, a.w.startMs, a.w.budgetMs, a.w.req.sendBeforeMonoMs, a.w.cancel);
                    if (!late.error.length)
                    {
                        try _auth.admittedHeaders(fresh, true);
                        catch (Exception e) authError = e;
                    }
                }
            }
            // Ends the call: releases its slot (once, when admitted), then
            // delivers `r` here on the reaper or hands it to the reaper.
            bool handed = true;
            scope (exit) if (handed) _qlock.run({ _handing--; });
            void end(HttpResult r)
            {
                if (a.admitted) release(a.slot, r);
                if (onReaper)
                {
                    deliverQuietly(a.w, r);
                    return;
                }
                handed = false; // still counted until the reaper delivers it
                deferred ~= Action(a.w, false, PoolSlot.init, r);
            }
            if (!a.admitted)
            {
                deliverQuietly(a.w, a.failure);
                continue;
            }
            if (authError !is null)
            {
                end(_auth.authFailure(authError, a.w.tag));
                continue;
            }
            // Recheck the original deadlines and cancellation now: earlier
            // actions (callbacks) may have run since admission.
            long now;
            auto late = preSendNow(now, a.w.startMs, a.w.budgetMs, a.w.req.sendBeforeMonoMs, hooks ? a.w.cancel : null);
            if (late.error.length)
            {
                end(late);
                continue;
            }
            // `close` may have begun while the hook ran: never hand a call
            // to the engine once the pool is closing (#199). The hand-off is
            // registered under `_qlock`, and `close` waits for registered
            // hand-offs, so a call that loses to `close` ends as not sent.
            if (!beginHandOff())
            {
                end(closedResult());
                continue;
            }
            auto req = a.w.req.toRequest;
            if (fresh.length) req.headers = withHeaders(req.headers, fresh);
            if (req.timeoutMs > 0) req.timeoutMs = deductWait(req.timeoutMs, now - a.w.startMs);
            version (unittest) if (_onHandOff !is null) _onHandOff(req);
            auto sink = PoolSink.of(threadSafe, a.slot, a.w.sink);
            HttpResult refused;
            {
                scope (exit) endHandOff();
                try _engine.submit(req, sink, a.w.tag);
                catch (Exception e)
                {
                    refused.error = e.msg;
                    refused.configError = true;
                }
            }
            if (refused.error.length) end(refused);
        }
    }

    /// Hand calls to the reaper (see `run`), starting one if needed. On a
    /// closed pool (no reaper will run) they end on this thread, with no
    /// lock held: an admitted one's slot released, delivered as closed.
    private void defer(Action[] deferred)
    {
        import core.atomic : atomicStore;
        bool closed, startReaper;
        _qlock.run({
            closed = _closed;
            if (closed) return;
            _deferred ~= deferred;
            atomicStore(_wake, true);
            if (!_reaping)
            {
                _reaping = true;
                startReaper = true;
            }
        });
        if (closed)
        {
            endAll(deferred, closedResult());
            return;
        }
        pool.update((ref TransportPoolState p) {}); // wake the reaper
        if (startReaper) spawnReaper();
    }

    /// End calls no reaper will hand on, on this thread with no lock held:
    /// an admitted one gets `r` and its slot back; an unadmitted one keeps
    /// the result it already carries (its slot, if any, is already back).
    private void endAll(Action[] actions, HttpResult r)
    {
        foreach (ref a; actions)
        {
            scope (exit) _qlock.run({ _handing--; });
            if (a.admitted)
            {
                release(a.slot, r);
                deliverQuietly(a.w, r);
            }
            else deliverQuietly(a.w, a.failure.error.length ? a.failure : r);
        }
    }

    /// Hand `r`, the terminal result of a call that never reached this
    /// pool's queue (e.g. cancelled while it waited for its auth headers),
    /// to the reaper for delivery to `sink`. `sweepCancelled` waits for it.
    void post(ThreadSafe!HttpSink sink, long tag, HttpResult r)
    {
        Waiter w;
        w.sink = sink;
        w.tag = tag;
        _qlock.run({ _handing++; });
        defer([Action(w, false, PoolSlot.init, r)]);
    }

    /// The reaper thread could not start: nothing would expire, recheck or
    /// send what is queued, so end it all now. Clears `_reaping` and
    /// detaches the waiters and deferred calls under `_qlock` (so no later
    /// release can still admit them), then ends them outside every lock:
    /// one result per call, a slot released only for an admitted one.
    private void reaperFailed(string why)
    {
        Waiter[] ended;
        Action[] deferred;
        _qlock.run({
            _reaping = false;
            // Synchronous callers stay queued: releases still admit them.
            foreach (ref w; _waiters) if (!w.syncId) ended ~= w;
            Waiter[] sync;
            foreach (ref w; _waiters) if (w.syncId) sync ~= w;
            _waiters = sync;
            deferred = _deferred;
            _deferred = null;
        });
        HttpResult r;
        r.error = why;
        r.configError = true;
        endAll(deferred, r);
        foreach (ref w; ended) deliverQuietly(w, r);
    }

    /// Register a hand-off to the engine, unless the pool is closed.
    /// `close` waits for every registered hand-off to end.
    private bool beginHandOff()
    {
        return _qlock.run({
            if (_closed) return false;
            _sending++;
            return true;
        });
    }

    private void endHandOff()
    {
        _qlock.run({ _sending--; });
    }

    /// Hand-offs to the engine in progress (under `_qlock`).
    private size_t _sending;

    /// Admitted calls the reaper sends after rechecking their cancellation
    /// (under `_qlock`).
    private Action[] _deferred;
    private AdmissionAuth _auth;
    version (unittest) private void delegate(const ref HttpRequest) @safe _onHandOff;
    /// Test hooks: never start the reaper (it counts as running), or fail
    /// its start.
    version (unittest) private bool _holdReaper, _failSpawn;

    private static HttpResult closedResult()
    {
        HttpResult r;
        r.error = engineClosedError;
        r.configError = true;
        return r;
    }

    private static void deliverQuietly(const ref Waiter w, HttpResult r)
    {
        r.tag = w.tag;
        try w.sink.get.deliver(r);
        catch (Exception) {}
    }

    private void spawnReaper()
    {
        // Ended outside `_threadLock` (see `run`): a sink may wait for a
        // lock held by a thread in `close`, which takes `_threadLock`.
        string failed;
        scope (exit) if (failed.length) reaperFailed(failed);
        _threadLock.run({
            // `close` may have run since `submit` decided to start a reaper:
            // never start one, or register an exit hook, on a closed pool.
            bool closed;
            _qlock.run({ closed = _closed; if (closed) _reaping = false; });
            if (closed) return;
            // The last reaper gave up under `_qlock` and takes no lock after
            // that, so this only waits for it to return.
            _reaper.join(false);
            version (unittest) if (_holdReaper) return; // stays "reaping", no thread
            try
            {
                version (unittest) if (_failSpawn) throw new Exception("injected reaper start failure");
                _reaper = spawnBackground(&reapLoop, threadSafe);
            }
            catch (Exception e)
            {
                failed = e.msg.length ? e.msg : "could not start the pool reaper";
                return;
            }
            if (_exitStop == 0)
            {
                // Stop it at runtime exit unless the pool is closed first.
                auto self = this;
                _exitStop = stopAtExit(() nothrow @safe {
                    try self.close();
                    catch (Exception) {}
                });
            }
        });
    }

    /// Expires queued calls at their deadlines (a release admits them
    /// before that). Exits when the queue is empty.
    private static void reapLoop(ThreadSafe!AdmissionPool self)
    {
        import core.atomic : atomicLoad, atomicStore;
        auto q = self.get;
        reaperOf = q;
        for (;;)
        {
            Action[] actions;
            bool idle;
            long until;
            atomicStore(q._wake, false);
            auto cancelled = q.cancelledWaiters();
            q._qlock.run({
                const now = monoNowMs;
                actions = q._deferred;
                q._deferred = null;
                if (!q._closed) q.pool.update((ref TransportPoolState p) { q.step(p, now, cancelled, actions); });
                idle = q._closed || !q.asyncWaiting;
                if (!idle) until = q.nextDeadline;
            });
            // Delivered while still marked reaping: a callback that submits
            // to a full pool never makes this thread join itself. Only here
            // may an admitted call wait for an OAuth token fetch.
            q.run(actions, true, true);
            if (idle)
            {
                bool exit;
                q._qlock.run({
                    // Recheck: a delivery may have queued another call.
                    if (!q._deferred.length && (q._closed || !q.asyncWaiting))
                    {
                        q._reaping = false;
                        exit = true;
                    }
                });
                if (exit) return;
                continue;
            }
            // Wait until the original deadline, not a fresh one after delivery.
            const wait = until - monoNowMs;
            if (wait > 0)
            {
                // Woken early by a change to the queue (a new waiter, close).
                q.pool.await((ref const TransportPoolState p) => atomicLoad(q._wake) || monoNowMs >= until,
                    (ref TransportPoolState p) {}, wait);
            }
        }
    }

    /// The earliest instant a queued call expires (under `_qlock`).
    private long nextDeadline()
    {
        long next = long.max;
        foreach (ref w; _waiters)
        {
            if (w.syncId) continue; // its own thread handles its deadlines
            long d = w.req.sendBeforeMonoMs;
            if (w.budgetMs != long.max && w.startMs + w.budgetMs < d) d = w.startMs + w.budgetMs;
            if (_block && _maxWaitMs > 0 && w.startMs + _maxWaitMs < d) d = w.startMs + _maxWaitMs;
            // A cancellation has no deadline: poll it.
            if (w.cancel !is null && monoNowMs + cancelPollMs < d) d = monoNowMs + cancelPollMs;
            if (d < next) next = d;
        }
        return next == long.max ? monoNowMs + 1_000 : next;
    }

    /// Deliver every queued call whose cancellation reports cancelled, now
    /// and on this thread (delivered as not sent), instead of at the
    /// reaper's next poll. Hooks are evaluated outside the locks.
    void sweepCancelled()
    {
        auto cancelled = cancelledWaiters();
        Action[] actions;
        if (cancelled.length)
        {
            _qlock.run({
                if (!_closed) pool.update((ref TransportPoolState p) { step(p, monoNowMs, cancelled, actions); });
            });
            run(actions);
        }
        // Another thread (the reaper, a completion) may have taken calls
        // off the queue and not delivered them yet: wait (briefly, bounded)
        // until it has, so the caller sees every not-sent result now.
        import camunda.safeio : sleepMs;
        const until = monoNowMs + handOverWaitMs;
        while (_qlock.run({ return _handing; }) > 0 && monoNowMs < until) sleepMs(1);
    }

    /// The longest `sweepCancelled` waits for another thread's hand-over.
    private enum long handOverWaitMs = 1_000;

    /// Actions taken off the queue (under `_qlock`) not yet delivered or
    /// submitted by `run`.
    private size_t _handing;

    /// Refuse new calls, end the queued ones (the engine is closed), and
    /// join the reaper. Idempotent and thread-safe.
    ///
    /// Callback contract (#200), for every result sink this pool delivers
    /// to: (a) a callback may call `close`; there it only requests the
    /// shutdown and returns at once; (b) a callback must not wait for
    /// another thread to finish `close` (that thread may be joining the
    /// thread running the callback); (c) `close` on any other thread
    /// returns after every callback has finished.
    ///
    /// The first caller is elected under `_closeLock` and alone detaches
    /// the queued work, joins the reaper, delivers the detached results
    /// (no lock held), and only then sets the close signal. On this pool's
    /// reaper or an engine thread, that runs on a separate thread; if that
    /// thread cannot start, the shutdown stays pending and the next
    /// `close` from another thread (or the exit hook) finishes it.
    void close()
    {
        bool first;
        _closeLock.run({
            first = !_closeStarted;
            _closeStarted = true;
        });
        const here = onCloseThread || onEngineThread;
        if (!first)
        {
            if (here) return;
            bool takeOver;
            _closedSignal.await((ref const int s) => s != CloseState.running, (ref int s) {
                takeOver = s == CloseState.pending;
                if (takeOver) s = CloseState.running;
            });
            if (takeOver) finishClose(_closeDetached);
            return;
        }
        auto d = detach();
        if (here)
        {
            _closeDetached = d;
            if (!finishInBackground())
                _closedSignal.update((ref int s) { s = CloseState.pending; });
            return;
        }
        finishClose(d);
    }

    /// Steps after the election, run on a separate thread; false when it
    /// could not start (the shutdown then stays pending).
    private bool finishInBackground()
    {
        import camunda.safeio : spawnDaemon;
        try
        {
            version (unittest) if (_failCloseSpawn) throw new Exception("injected close thread failure");
            spawnDaemon(&finishCloseOn, threadSafe);
            return true;
        }
        catch (Exception) return false;
    }

    private static void finishCloseOn(ThreadSafe!AdmissionPool self)
    {
        auto q = self.get;
        q.finishClose(q._closeDetached);
    }

    /// Join the reaper, deliver `d`, drop the exit registration, then set
    /// the close signal (in that order, also on failure).
    private void finishClose(Detached d)
    {
        closingHere ~= cast(Object) this;
        scope (exit) closingHere = removeOne(closingHere, cast(Object) this);
        size_t exitStop;
        scope (exit) _closedSignal.update((ref int s) { s = CloseState.done; });
        scope (exit) cancelStopAtExit(exitStop);
        scope (exit) d.deliver();
        // A hand-off that won against `close` finishes before `close`
        // returns, so the engine is closed only after it has the call.
        import camunda.safeio : sleepMs;
        while (_qlock.run({ return _sending; }) > 0) sleepMs(1);
        JoinHandle h;
        _threadLock.run({
            h = _reaper;
            _reaper = JoinHandle.init;
            exitStop = _exitStop;
            _exitStop = 0;
        });
        h.join(false);
    }

    /// Work `close` took off the pool, delivered by the elected closer.
    package static struct Detached
    {
        private Waiter[] waiters;
        private Action[] deferred;

        /// One closed result per call (an unadmitted deferred call keeps
        /// the result it already carries). Calls caller code: never under
        /// a lock.
        void deliver()
        {
            auto ws = waiters;
            auto ds = deferred;
            waiters = null;
            deferred = null;
            const r = closedResult();
            foreach (ref a; ds) deliverQuietly(a.w, a.admitted || !a.failure.error.length ? r : a.failure);
            foreach (ref w; ws) deliverQuietly(w, r);
        }
    }

    /// The elected closer's detached work (see `finishClose`).
    private Detached _closeDetached;
    version (unittest) private bool _failCloseSpawn;

    /// Step 1 of `close`: refuse new calls and take every queued and
    /// deferred call off the pool under `_qlock`, releasing an admitted
    /// one's slot, without calling any caller code. Returns them for
    /// delivery once the close signal is set. Idempotent.
    package Detached detach()
    {
        import core.atomic : atomicStore;
        Detached d;
        _qlock.run({
            _closed = true;
            atomicStore(_closing, true);
            // Synchronous callers wake on `_closing` and end themselves.
            foreach (ref w; _waiters) if (!w.syncId) d.waiters ~= w;
            _waiters = null;
            d.deferred = _deferred;
            _deferred = null;
            atomicStore(_wake, true);
        });
        pool.update((ref TransportPoolState p) {}); // wake the reaper
        const r = closedResult();
        foreach (ref a; d.deferred)
        {
            _qlock.run({ _handing--; });
            if (a.admitted) release(a.slot, r); // closed: admits nobody
        }
        return d;
    }

    /// Whether the calling thread is one `close` joins (this pool's reaper)
    /// or the thread running this pool's first `close`.
    bool onCloseThread() const
    {
        foreach (o; closingHere) if (o is cast(const Object) this) return true;
        return reaperOf is cast(const Object) this;
    }

    /// Whether the calling thread is one of this pool's engine threads.
    bool onEngineThread() const { return _engine.onEngineThread; }

    /// The first half of `close`: refuse new calls and end the queued and
    /// deferred ones, without waiting for the reaper. A reaper inside an
    /// OAuth refresh runs on the engine; `Transport.close` stops admission
    /// to both pools, closes the engine (ending that token request), then
    /// calls `close` to join the reapers. Idempotent and thread-safe.
    void stopAdmission()
    {
        // `detach` calls no caller code (a sink may wait for a lock a
        // concurrent closer holds); the results are delivered after it.
        detach().deliver();
    }

    /// Admit, submit and wait on this thread for a synchronous call; the
    /// slot is released in the engine's completion sink, before the caller
    /// wakes. Returns the result, with the queued / server split.
    /// The original deadlines and `cancel` are rechecked after admission,
    /// right before the call is handed to the engine.
    HttpResult perform(ref HttpRequest req, RetryCancellation cancel = null)
    {
        const start = monoNowMs;
        const budget = req.timeoutMs > 0 ? req.timeoutMs : long.max;
        const slot = admit(budget, req.sendBeforeMonoMs, cancel);
        // A synchronous call may fetch a token here: it runs on the caller's
        // thread, which already waited for authentication.
        if (_auth !is null)
        {
            try
            {
                string[string] fresh;
                if (_auth.admittedHeaders(fresh, true) && fresh.length)
                    req.headers = withHeaders(req.headers, fresh);
            }
            catch (Exception e)
            {
                auto f = _auth.authFailure(e, 0);
                release(slot, f);
                throw e;
            }
        }
        long now;
        auto late = preSendNow(now, start, budget, req.sendBeforeMonoMs, cancel);
        if (late.error.length)
        {
            release(slot, late);
            if (late.error == cancelledMessage) throw new AdmissionCancelledException(late.error);
            if (late.notSent) throw new SendDeadlineException(late.error);
            auto n = new NetworkException(late.error);
            n.stage = SendStage.notSent;
            throw n;
        }
        if (!beginHandOff())
        {
            // `close` began after admission: never sent.
            auto c = closedResult();
            release(slot, c);
            throw new CamundaException(c.error);
        }
        req.pooled = true;
        if (req.timeoutMs > 0) req.timeoutMs = deductWait(req.timeoutMs, now - start);
        version (unittest) if (_onHandOff !is null) _onHandOff(req);
        auto ch = Chan!HttpResult.make;
        import camunda.http : ChanSink;
        // Ends once the engine has the call, not when it completes: `close`
        // waits only for the hand-off.
        {
            scope (exit) endHandOff();
            try _engine.submit(req, PoolSink.of(threadSafe, slot, ChanSink.of(ch)), 0);
            catch (Exception e)
            {
                HttpResult r;
                r.error = e.msg;
                r.configError = true;
                release(slot, r);
                throw e;
            }
        }
        HttpResult r;
        ch.take(r);
        return r;
    }
}

/// Releases a call's slot when its result arrives (on the engine's thread),
/// fills in its queued / server split, then passes the result on.
private final class PoolSink : HttpSink
{
    private ThreadSafe!AdmissionPool pool;
    private PoolSlot slot;
    private ThreadSafe!HttpSink inner;

    static ThreadSafe!HttpSink of(ThreadSafe!AdmissionPool pool, PoolSlot slot, ThreadSafe!HttpSink inner)
    {
        auto s = new PoolSink;
        s.pool = pool;
        s.slot = slot;
        s.inner = inner;
        // Immutable after construction; the pool and `inner` are
        // thread-safe by their own claims.
        return ThreadSafe!HttpSink.assumeThreadSafe(s);
    }

    override void deliver(HttpResult r)
    {
        if (!r.error.length && r.response.sentAtMs != 0)
        {
            // Only when the backend knows when the request went out
            // (libcurl); otherwise the split stays unset (WinHTTP).
            const t = splitTiming(slot.admittedAtMs, r.response.sentAtMs,
                r.response.respondedAtMs ? r.response.respondedAtMs : monoNowMs);
            r.response.queuedMs = t.queuedMs;
            r.response.serverMs = t.serverMs;
        }
        pool.get.release(slot, r);
        inner.get.deliver(r);
    }
}

// FAIL_FAST raises at once over the cap; BLOCK waits on the calling thread
// and raises once it has waited its maximum; the latest send time and the
// request timeout bound the wait too.
unittest
{
    import std.exception : collectException;
    auto engine = new HttpEngine(2);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_OVERFLOW": "FAIL_FAST"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    const a = pool.admit();
    assert(a.newConnection);
    auto e = collectException!BackpressureException(pool.admit());
    assert(e !is null && e.status == 0 && e.attempts == 0);
    HttpResult ok;
    ok.connectionsOpened = 1;
    ok.connectionGone = 0;
    pool.release(a, ok);
    assert(!pool.admit().newConnection, "a released connection is reused");

    auto bcfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30"]);
    auto b = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", bcfg);
    b.admit();
    const start = monoNowMs;
    assert(collectException!BackpressureException(b.admit()) !is null);
    assert(monoNowMs - start >= 30, "BLOCK gave up before maxWaitMs");
    // The latest send time ends the wait first, as not sent.
    auto lcfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000"]);
    auto l = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", lcfg);
    l.admit();
    const t0 = monoNowMs;
    assert(collectException!SendDeadlineException(l.admit(long.max, t0 + 20)) !is null);
    assert(monoNowMs - t0 < 5_000, "waited past the latest send time");
    auto n = collectException!NetworkException(l.admit(20));
    assert(n !is null && n.stage == SendStage.notSent);
}

version (unittest) private final class Collect : HttpSink
{
    private Chan!HttpResult ch;
    this(Chan!HttpResult ch) { this.ch = ch; }
    override void deliver(HttpResult r) { ch.put(r); }
}

// Asynchronous admission never blocks the caller: over the cap a call
// queues, a release admits it (on the releasing thread), and a queued call
// whose latest send time passes is delivered as not sent, whose wait runs
// out as backpressure.
unittest
{
    auto engine = new HttpEngine(2);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "200"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    scope (exit) pool.close();
    const held = pool.admit();
    auto ch = Chan!HttpResult.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new Collect(ch)); // a channel is thread-safe

    // Bounded by its latest send time: delivered as not sent, quickly.
    HttpRequest a;
    a.method = "POST";
    a.url = "http://127.0.0.1:9/a";
    a.timeoutMs = 10_000;
    a.sendBeforeMonoMs = monoNowMs + 20;
    const t0 = monoNowMs;
    pool.submit(a, sink, 1);
    assert(monoNowMs - t0 < 100, "submit blocked");
    assert(pool.queued == 1);
    HttpResult r;
    ch.take(r);
    assert(r.tag == 1 && r.notSent && !r.poolRejected, r.error);
    assert(collectSendDeadline(r));

    // Unbounded: waits the pool's maximum, then backpressure (status 0).
    HttpRequest b = a;
    b.sendBeforeMonoMs = long.max;
    pool.submit(b, sink, 2);
    ch.take(r);
    assert(r.tag == 2 && r.poolRejected && monoNowMs - t0 >= 200, r.error);

    // A release admits the next queued call (it then fails to connect to
    // the discard port, which releases its own slot).
    HttpRequest c = b;
    c.timeoutMs = 2_000;
    pool.submit(c, sink, 3);
    assert(pool.queued == 1);
    HttpResult freed;
    freed.connectionsOpened = 0;
    freed.connectionGone = 0;
    pool.release(held, freed);
    assert(pool.queued == 0, "a release did not admit the queued call");
    ch.take(r);
    assert(r.tag == 3 && !r.poolRejected && !r.notSent);
    assert(pool.snapshot.inFlight == 0);
}

version (unittest) private bool collectSendDeadline(const HttpResult r)
{
    import std.exception : collectException;
    return collectException!SendDeadlineException(r.get) !is null;
}

// BLOCK with a zero maximum wait admits an async call on an idle pool and
// rejects it on a full one (a zero-wait probe), like the synchronous path.
// A closed pool fails a synchronous admission at once with the closed error.
unittest
{
    import std.exception : collectException;
    auto engine = new HttpEngine(2);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "0"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    auto ch = Chan!HttpResult.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new Collect(ch)); // a channel is thread-safe
    HttpRequest a;
    a.method = "POST";
    a.url = "http://127.0.0.1:9/a";
    a.timeoutMs = 2_000;
    pool.submit(a, sink, 1);
    HttpResult r;
    ch.take(r);
    assert(r.tag == 1 && !r.poolRejected, "zero wait rejected an idle pool: " ~ r.error);
    assert(pool.snapshot.inFlight == 0);
    const held = pool.admit();
    pool.submit(a, sink, 2);
    ch.take(r);
    assert(r.tag == 2 && r.poolRejected, "zero wait did not reject a full pool");
    pool.close();
    auto e = collectException!CamundaException(pool.admit());
    assert(e !is null && e.msg == engineClosedError);
    HttpResult none;
    none.connectionsOpened = 0;
    none.connectionGone = 0;
    pool.release(held, none);
}

// The earliest expired deadline decides the error, whatever the check order.
unittest
{
    auto engine = new HttpEngine(1);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "20"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    // Request timeout 10, pool 20, checked at 25: the request timeout.
    assert(pool.expiry(25, 0, 10, long.max, true) == Expiry.budget);
    // Pool 20 before request timeout 30.
    assert(pool.expiry(35, 0, 30, long.max, true) == Expiry.pool);
    // Send time 15 before the pool's 20.
    assert(pool.expiry(25, 0, long.max, 15, true) == Expiry.send);
    // Ties: send, then pool.
    assert(pool.expiry(25, 0, 20, 20, true) == Expiry.send);
    assert(pool.expiry(25, 0, 20, long.max, true) == Expiry.pool);
    assert(pool.expiry(5, 0, 10, long.max, true) == Expiry.none);
}

version (unittest) private bool tlsInStep; // set while `step` runs (thread-local)
version (unittest) private bool tlsInRelease;
version (unittest) private bool tlsInSubmit; // set while `submit` evaluates hooks (thread-local) // set while `release` runs (thread-local)

// Review: cancellation hooks never run under the pool locks (they are
// caller code and may take a lock another submitting thread holds).
unittest
{
    static final class Probe : RetryCancellation
    {
        import core.atomic : atomicLoad, atomicStore;
        shared bool underLock;
        shared bool inRelease;
        shared bool on;
        override bool retryCancelled()
        {
            if (tlsInStep) atomicStore(underLock, true);
            if (tlsInRelease) atomicStore(inRelease, true);
            return atomicLoad(on);
        }
    }
    auto engine = new HttpEngine(2);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    scope (exit) pool.close();
    const held = pool.admit();
    auto ch = Chan!HttpResult.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new Collect(ch)); // a channel is thread-safe
    HttpRequest a;
    a.method = "POST";
    a.url = "http://127.0.0.1:9/a";
    a.timeoutMs = 10_000;
    auto c = new Probe;
    pool.submit(a, sink, 1, c);
    import core.atomic : atomicLoad, atomicStore;
    atomicStore(c.on, true);
    pool.sweepCancelled();
    HttpResult r;
    ch.take(r);
    assert(r.notSent && !atomicLoad(c.underLock));
    HttpResult freed;
    freed.connectionsOpened = 0;
    freed.connectionGone = 0;
    pool.release(held, freed);
}

// Review: `release` runs on the engine's I/O thread before the finished
// call's caller wakes, so it never calls a queued call's cancellation hook
// (the hook may wait for a lock that caller holds).
unittest
{
    static final class Probe : RetryCancellation
    {
        bool inRelease;
        override bool retryCancelled()
        {
            if (tlsInRelease) inRelease = true;
            return false;
        }
    }
    auto engine = new HttpEngine(2);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    scope (exit) pool.close();
    const held = pool.admit();
    auto ch = Chan!HttpResult.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new Collect(ch)); // a channel is thread-safe
    HttpRequest a;
    a.method = "POST";
    a.url = "http://127.0.0.1:9/a";
    a.timeoutMs = 10_000;
    auto c = new Probe;
    pool.submit(a, sink, 1, c);
    HttpResult freed;
    pool.release(held, freed); // admits and submits the queued call
    HttpResult r;
    ch.take(r);
    assert(!c.inRelease);
}

// Review (#200): `release` runs on the engine's I/O thread before the
// finished call's caller wakes, so it never delivers another queued call's
// failure there (that sink is caller code and may wait for a lock the
// finished call's caller holds): the reaper delivers it.
unittest
{
    static final class Where : HttpSink
    {
        import core.atomic : atomicStore;
        private Chan!HttpResult ch;
        shared bool inRelease;
        this(Chan!HttpResult ch) { this.ch = ch; }
        override void deliver(HttpResult r)
        {
            if (tlsInRelease) atomicStore(inRelease, true);
            ch.put(r);
        }
    }
    import core.atomic : atomicLoad;
    auto engine = new HttpEngine(2);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    scope (exit) pool.close();
    const held = pool.admit();
    auto ch = Chan!HttpResult.make;
    auto where = new Where(ch);
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(where); // a channel is thread-safe
    HttpRequest a;
    a.method = "GET";
    a.url = "http://127.0.0.1:9/a";
    // Queued and already past its request timeout, not yet reaped.
    pool._qlock.run({ pool._waiters ~= Waiter(toWire(a), sink, 1, monoNowMs - 100, 10, null); });
    HttpResult freed;
    pool.release(held, freed);
    HttpResult r;
    ch.take(r);
    assert(r.stage == SendStage.notSent && r.error.length, r.error);
    assert(!atomicLoad(where.inRelease), "an expired call's sink ran on the completion thread");
}

// Review (#200): `step` wakes the reaper whenever it takes waiters off the
// queue, so a release that drains the queue lets the reaper recompute its
// deadline (or exit) instead of sleeping to the old one.
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    auto engine = new HttpEngine(1);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    scope (exit) pool.close();
    auto ch = Chan!HttpResult.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new Collect(ch)); // a channel is thread-safe
    HttpRequest a;
    a.method = "GET";
    a.url = "http://127.0.0.1:9/a";
    // Nothing taken off the queue: no wake.
    {
        TransportPoolState p = pool.snapshot;
        p.acquire(0);
        Action[] actions;
        pool._waiters = [Waiter(toWire(a), sink, 1, monoNowMs, long.max, null)];
        atomicStore(pool._wake, false);
        pool.step(p, monoNowMs, null, actions);
        assert(actions.length == 0 && !atomicLoad(pool._wake));
    }
    // Admitted: woken.
    {
        TransportPoolState p = pool.snapshot;
        Action[] actions;
        atomicStore(pool._wake, false);
        pool.step(p, monoNowMs, null, actions);
        assert(actions.length == 1 && actions[0].admitted && atomicLoad(pool._wake));
    }
    // Expired: woken.
    {
        TransportPoolState p = pool.snapshot;
        p.acquire(0);
        Action[] actions;
        pool._waiters = [Waiter(toWire(a), sink, 1, monoNowMs - 100, 10, null)];
        atomicStore(pool._wake, false);
        pool.step(p, monoNowMs, null, actions);
        assert(actions.length == 1 && !actions[0].admitted && atomicLoad(pool._wake));
    }
    pool._handing = 0; // the actions above were never run
    pool._waiters = null;
}

// Review: BLOCK with a zero maximum wait admits a queued call when a slot
// frees, whatever time passed since it arrived.
unittest
{
    auto engine = new HttpEngine(1);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "0"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    scope (exit) pool.close();
    TransportPoolState p = pool.snapshot;
    Action[] actions;
    auto ch = Chan!HttpResult.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new Collect(ch)); // a channel is thread-safe
    HttpRequest a;
    a.method = "GET";
    a.url = "http://127.0.0.1:9/a";
    pool._waiters ~= Waiter(toWire(a), sink, 1, monoNowMs - 5, long.max, null);
    pool.step(p, monoNowMs, null, actions);
    assert(actions.length == 1 && actions[0].admitted, "an idle pool rejected a zero-wait call");
}

// Review: an async call's first probe does not apply the pool's maximum
// wait (time spent before it reached the queue, e.g. in a cancellation
// hook, must not reject an idle pool); a later probe does.
unittest
{
    auto engine = new HttpEngine(1);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "1"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    scope (exit) pool.close();
    auto ch = Chan!HttpResult.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new Collect(ch)); // a channel is thread-safe
    HttpRequest a;
    a.method = "GET";
    a.url = "http://127.0.0.1:9/a";
    // Idle pool, first probe 5 ms after arrival: admitted.
    {
        TransportPoolState p = pool.snapshot;
        Action[] actions;
        pool._waiters ~= Waiter(toWire(a), sink, 1, monoNowMs - 5, long.max, null);
        pool.step(p, monoNowMs, null, actions);
        assert(actions.length == 1 && actions[0].admitted, "first probe rejected on an idle pool");
    }
    // The request timeout still applies on the first probe.
    {
        TransportPoolState p = pool.snapshot;
        Action[] actions;
        pool._waiters = [Waiter(toWire(a), sink, 1, monoNowMs - 5, 2, null)];
        pool.step(p, monoNowMs, null, actions);
        assert(actions.length == 1 && !actions[0].admitted && !actions[0].failure.poolRejected);
    }
    // Full pool: the first probe waits; past the maximum wait it is rejected.
    {
        TransportPoolState p = pool.snapshot;
        p.acquire(0);
        Action[] actions;
        pool._waiters = [Waiter(toWire(a), sink, 1, monoNowMs - 5, long.max, null)];
        pool.step(p, monoNowMs, null, actions);
        assert(actions.length == 0 && pool._waiters.length == 1 && pool._waiters[0].probed);
        pool.step(p, monoNowMs, null, actions);
        assert(actions.length == 1 && actions[0].failure.poolRejected);
        pool._waiters = null;
    }
}

version (unittest) private final class FlagCancel : RetryCancellation
{
    import core.atomic : atomicLoad, atomicStore;
    private shared bool on;
    void set() { atomicStore(on, true); }
    override bool retryCancelled() { return atomicLoad(on); }
}

// Review: cancellation reaches admission. A synchronous wait for a slot
// ends with `AdmissionCancelledException`, and a queued async call (e.g. a
// job worker's activation after it gave up) is delivered as not sent.
unittest
{
    import std.exception : collectException;
    auto engine = new HttpEngine(2);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    scope (exit) pool.close();
    const held = pool.admit();
    auto c = new FlagCancel;
    c.set();
    const t0 = monoNowMs;
    assert(collectException!AdmissionCancelledException(pool.admit(long.max, long.max, c)) !is null);
    assert(monoNowMs - t0 < 5_000, "a cancelled wait did not end");

    auto ch = Chan!HttpResult.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new Collect(ch)); // a channel is thread-safe
    HttpRequest a;
    a.method = "POST";
    a.url = "http://127.0.0.1:9/a";
    a.timeoutMs = 10_000;
    auto q = new FlagCancel;
    pool.submit(a, sink, 7, q);
    assert(pool.queued == 1);
    q.set();
    HttpResult r;
    ch.take(r);
    assert(r.tag == 7 && r.notSent && r.error == AdmissionPool.cancelledMessage, r.error);

    // Cancelled while queued, then a slot frees: still not sent.
    auto q2 = new FlagCancel;
    pool.submit(a, sink, 8, q2);
    q2.set();
    HttpResult freed;
    freed.connectionsOpened = 0;
    freed.connectionGone = 0;
    pool.release(held, freed);
    ch.take(r);
    assert(r.tag == 8 && r.notSent, r.error);
    assert(pool.snapshot.inFlight == 0);
}

// Review: the original deadlines are rechecked at send time, after admission.
unittest
{
    // Latest send time passed: not sent.
    auto s = AdmissionPool.preSend(100, 0, long.max, 50, null);
    assert(s.notSent && s.error == AdmissionPool.sendBeforeMessage);
    // Request budget spent: a not-sent timeout.
    auto b = AdmissionPool.preSend(100, 0, 80, long.max, null);
    assert(b.error.length && b.stage == SendStage.notSent);
    // Still within both: may go.
    assert(!AdmissionPool.preSend(10, 0, 80, 50, null).error.length);
    // Cancelled wins; a throwing hook counts as cancelled.
    auto c = new FlagCancel;
    c.set();
    assert(AdmissionPool.preSend(10, 0, 80, 50, c).error == AdmissionPool.cancelledMessage);
    static final class Throws : RetryCancellation
    {
        override bool retryCancelled() { throw new Exception("x"); }
    }
    assert(AdmissionPool.preSend(10, 0, 80, 50, new Throws).notSent);
}

// Review (#199): a cancellation hook that returns false only after the send
// deadline (or the request budget) has passed must not let the call go on a
// clock sample taken before the hook ran.
unittest
{
    import camunda.safeio : monoNowMs, sleepMs;
    static final class Slow : RetryCancellation
    {
        override bool retryCancelled() { sleepMs(40); return false; }
    }
    long now;
    const start = monoNowMs;
    auto s = AdmissionPool.preSendNow(now, start, long.max, start + 20, new Slow);
    assert(s.notSent && s.error == AdmissionPool.sendBeforeMessage);
    assert(now >= start + 20);
    auto b = AdmissionPool.preSendNow(now, monoNowMs, 20, long.max, new Slow);
    assert(b.error.length && b.stage == SendStage.notSent);
}

// Review (#199): a deferred call whose cancellation hook is still running
// on the reaper when `close` begins is not handed to the (still open)
// engine afterwards: it ends as closed, not sent.
version (unittest) private final class GateCancel : RetryCancellation
{
    import core.atomic : atomicLoad, atomicStore;
    private shared bool armed;
    Chan!int entered, go;
    this() { entered = Chan!int.make; go = Chan!int.make; }
    void arm() { atomicStore(armed, true); }
    override bool retryCancelled()
    {
        if (atomicLoad(armed))
        {
            atomicStore(armed, false);
            entered.put(1);
            int x;
            go.take(x);
        }
        return false;
    }
}

unittest
{
    import camunda.safeio : sleepMs;
    auto engine = new HttpEngine(2);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    scope (exit) pool.close();
    const held = pool.admit();
    auto ch = Chan!HttpResult.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new Collect(ch)); // a channel is thread-safe
    HttpRequest a;
    a.method = "POST";
    a.url = "http://127.0.0.1:9/a";
    a.timeoutMs = 10_000;
    auto gate = new GateCancel;
    pool.submit(a, sink, 9, gate);
    gate.arm();
    HttpResult freed;
    pool.release(held, freed);
    int x;
    gate.entered.take(x); // the reaper is inside the hook
    static void closer(ThreadSafe!AdmissionPool p) { p.get.close(); }
    auto h = spawnBackground(&closer, pool.threadSafe);
    sleepMs(100); // let `close` start and wait for the reaper
    gate.go.put(1);
    h.join(false);
    HttpResult r;
    ch.take(r);
    assert(r.tag == 9 && r.error == engineClosedError, r.error);
}

// Review (#199): `submit` evaluates only its own cancellation hook, never
// another queued call's (that hook is other caller code and is polled by
// the reaper).
unittest
{
    static final class Probe : RetryCancellation
    {
        import core.atomic : atomicLoad, atomicStore;
        private shared bool onSubmit;
        bool calledOnSubmit() { return atomicLoad(onSubmit); }
        void reset() { atomicStore(onSubmit, false); }
        override bool retryCancelled()
        {
            if (tlsInSubmit) atomicStore(onSubmit, true);
            return false;
        }
    }
    auto engine = new HttpEngine(2);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    const held = pool.admit();
    auto ch = Chan!HttpResult.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new Collect(ch)); // a channel is thread-safe
    HttpRequest a;
    a.method = "POST";
    a.url = "http://127.0.0.1:9/a";
    a.timeoutMs = 10_000;
    auto first = new Probe;
    pool.submit(a, sink, 1, first);
    first.reset(); // its own submit may evaluate it
    pool.submit(a, sink, 2);
    pool.submit(a, sink, 3, new FlagCancel);
    assert(!first.calledOnSubmit, "submit ran another waiter's cancellation hook");
    pool.close();
    HttpResult r;
    foreach (i; 0 .. 3) ch.take(r);
    HttpResult none;
    pool.release(held, none);
}

// Review (#199): a hand-off registered before `close` holds `close` until
// it ends; after `close` none can be registered (the call ends not sent).
unittest
{
    import camunda.safeio : sleepMs;
    import core.atomic : atomicLoad, atomicStore;
    auto engine = new HttpEngine(1);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "0"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    assert(pool.beginHandOff());
    static shared bool closed;
    static void closer(ThreadSafe!AdmissionPool p) { p.get.close(); atomicStore(closed, true); }
    auto h = spawnBackground(&closer, pool.threadSafe);
    sleepMs(50);
    assert(!atomicLoad(closed), "close returned while a hand-off was in progress");
    pool.endHandOff();
    h.join(false);
    assert(atomicLoad(closed));
    assert(!pool.beginHandOff(), "a hand-off was registered after close");
}

// Review (#199): a synchronous call that loses to `close` after admission
// (here: while its cancellation hook runs) is released as not sent and
// never reaches the engine.
unittest
{
    import std.exception : collectException;
    auto engine = new HttpEngine(2);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    auto gate = new GateCancel;
    gate.arm();
    static void performer(ThreadSafe!AdmissionPool p, ThreadSafe!GateCancel g, Chan!string out_)
    {
        HttpRequest a;
        a.method = "POST";
        a.url = "http://127.0.0.1:9/a";
        a.timeoutMs = 10_000;
        try
        {
            p.get.perform(a, g.get);
            out_.put("sent");
        }
        catch (Exception e) out_.put(e.msg);
    }
    auto res = Chan!string.make;
    auto h = spawnBackground(&performer, pool.threadSafe,
        ThreadSafe!GateCancel.assumeThreadSafe(gate), res); // the gate only uses atomics and channels
    int x;
    gate.entered.take(x); // admitted (or admitting), inside the hook
    pool.close();
    gate.go.put(1);
    string msg;
    res.take(msg);
    h.join(false);
    assert(msg == engineClosedError, msg);
    assert(pool.snapshot.inFlight == 0);
}

// #200: an OAuth token that expired while a call waited for a slot is read
// again after admission, so the call never sends the stale one. On the
// I/O thread (a release) the fetch is never run: the reaper does it. A
// synchronous call refreshes on its own thread.
unittest
{
    import core.atomic : atomicLoad, atomicOp, atomicStore;
    static final class Expired : AdmissionAuth
    {
        shared int fetches;
        shared bool fetchedInRelease;
        override bool admittedHeaders(out string[string] h, bool mayFetch)
        {
            if (!mayFetch) return false; // the cached token has expired
            if (tlsInRelease) atomicStore(fetchedInRelease, true);
            atomicOp!"+="(fetches, 1);
            h["Authorization"] = "Bearer new";
            return true;
        }
        override HttpResult authFailure(Exception e, long tag)
        {
            HttpResult r;
            r.tag = tag;
            r.error = e.msg;
            return r;
        }
    }
    auto engine = new HttpEngine(2);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "5000"]);
    auto auth = new Expired;
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg, auth);
    scope (exit) pool.close();
    auto sent = Chan!string.make;
    pool._onHandOff = (ref const HttpRequest r) @safe {
        string v;
        int n;
        foreach (k, val; r.headers)
        {
            import std.uni : sicmp;
            if (sicmp(k, "authorization") == 0) { v = val; n++; }
        }
        sent.put(n == 1 ? v : "duplicated");
    };
    HttpRequest a;
    a.method = "POST";
    a.url = "http://127.0.0.1:9/a";
    a.timeoutMs = 2_000;
    a.headers["authorization"] = "Bearer old";

    // Asynchronous: admitted by a release (the I/O thread's path).
    const held = pool.admit();
    auto ch = Chan!HttpResult.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new Collect(ch)); // a channel is thread-safe
    pool.submit(a, sink, 1);
    assert(pool.queued == 1);
    HttpResult freed;
    pool.release(held, freed);
    string v;
    sent.take(v);
    assert(v == "Bearer new", "the queued call kept its expired token: " ~ v);
    assert(!atomicLoad(auth.fetchedInRelease), "the token was fetched on the I/O thread");
    HttpResult r;
    ch.take(r);
    assert(r.tag == 1);

    // Synchronous: refreshed after admission, on the caller's thread.
    HttpRequest b = a;
    try pool.perform(b);
    catch (Exception) {} // the discard port refuses the connection
    sent.take(v);
    assert(v == "Bearer new", "the synchronous call kept its expired token: " ~ v);
    assert(atomicLoad(auth.fetches) == 2);
}

// #200: whatever the queue does, every call gets exactly one result, from
// the reaper with no lock held, and its slot back exactly once.
version (unittest) private bool tlsSubmitting; // the test thread is in `submit`

version (unittest) private final class OnThread : HttpSink
{
    Chan!HttpResult ch;
    private shared bool inSubmit;
    this(Chan!HttpResult ch) { this.ch = ch; }
    override void deliver(HttpResult r)
    {
        import core.atomic : atomicStore;
        if (tlsSubmitting) atomicStore(inSubmit, true);
        ch.put(r);
    }
    bool deliveredInSubmit() { import core.atomic : atomicLoad; return atomicLoad(inSubmit); }
}

version (unittest) private HttpRequest discard(long sendBeforeIn = 0)
{
    HttpRequest a;
    a.method = "POST";
    a.url = "http://127.0.0.1:9/a";
    a.timeoutMs = 10_000;
    if (sendBeforeIn > 0) a.sendBeforeMonoMs = monoNowMs + sendBeforeIn;
    return a;
}

// `submit` never delivers another call's result on the submitting thread
// (its step may expire that call): the reaper does.
unittest
{
    import camunda.safeio : sleepMs;
    auto engine = new HttpEngine(1);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "10000"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    const held = pool.admit();
    pool._holdReaper = true;
    auto ch = Chan!HttpResult.make;
    auto other = new OnThread(ch);
    auto a = discard(10);
    pool.submit(a, ThreadSafe!HttpSink.assumeThreadSafe(other), 1); // a channel is thread-safe
    sleepMs(30); // its latest send time passes while no reaper runs
    auto b = discard();
    tlsSubmitting = true;
    pool.submit(b, ThreadSafe!HttpSink.assumeThreadSafe(new OnThread(Chan!HttpResult.make)), 2);
    tlsSubmitting = false;
    pool.close(); // no reaper ran: close ends what it would have delivered
    HttpResult r;
    assert(ch.takeFor(r, 2_000) && r.tag == 1 && r.notSent, "the expired call got no result");
    assert(!other.deliveredInSubmit, "another call's result was delivered inside submit");
    HttpResult none;
    pool.release(held, none);
    assert(pool.snapshot.inFlight == 0);
}

// A failed reaper start ends the deferred calls, releasing only the slots
// of admitted ones: an expired waiter never held one.
unittest
{
    import camunda.safeio : sleepMs;
    auto engine = new HttpEngine(2);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "10000"]);
    auto pool = new AdmissionPool(engine, 2, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    scope (exit) pool.close();
    const held1 = pool.admit();
    const held2 = pool.admit();
    pool._holdReaper = true;
    auto ch = Chan!HttpResult.make;
    auto a = discard(10);
    pool.submit(a, ThreadSafe!HttpSink.assumeThreadSafe(new OnThread(ch)), 1); // a channel is thread-safe
    sleepMs(30);
    pool._qlock.run({ pool._reaping = false; });
    pool._holdReaper = false;
    pool._failSpawn = true;
    HttpResult none;
    pool.release(held1, none); // expires the waiter, defers it, the reaper fails to start
    HttpResult r;
    assert(ch.takeFor(r, 2_000) && r.tag == 1, "the expired call got no result");
    import std.conv : to;
    assert(pool.snapshot.inFlight == 1, "live transfers undercounted: " ~ pool.snapshot.inFlight.to!string);
    pool.release(held2, none);
}

// `close` ends deferred calls (an admitted one waiting for the reaper's
// cancellation recheck) and returns their slots, instead of stranding them.
unittest
{
    auto engine = new HttpEngine(1);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "10000"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    const held = pool.admit();
    pool._holdReaper = true;
    auto ch = Chan!HttpResult.make;
    auto a = discard();
    pool.submit(a, ThreadSafe!HttpSink.assumeThreadSafe(new OnThread(ch)), 1, new FlagCancel); // a channel is thread-safe
    HttpResult none;
    pool.release(held, none); // admits it; its recheck is deferred to the (held) reaper
    assert(pool._qlock.run({ return pool._deferred.length; }) == 1);
    pool.close();
    HttpResult r;
    assert(ch.takeFor(r, 2_000) && r.tag == 1 && r.error == engineClosedError, "a deferred call was stranded");
    assert(pool.snapshot.inFlight == 0, "a deferred call's slot was never returned");
}

// Review (#200): `stopAdmission` refuses new calls without joining the
// reaper, so `Transport.close` can close the engine (ending a token request
// the reaper waits for) before it joins; `close` then joins it.
unittest
{
    import camunda.safeio : sleepMs;
    import core.atomic : atomicLoad;
    static final class Stalled : AdmissionAuth
    {
        Chan!int entered, go;
        this() { entered = Chan!int.make; go = Chan!int.make; }
        override bool admittedHeaders(out string[string] h, bool mayFetch)
        {
            if (!mayFetch) return false; // a token must be fetched
            entered.put(1);
            int x;
            go.takeFor(x, 10_000); // the token request, until the engine closes
            throw new Exception("the HTTP engine is closed");
        }
        override HttpResult authFailure(Exception e, long tag)
        {
            HttpResult r;
            r.tag = tag;
            r.error = e.msg;
            return r;
        }
    }
    auto engine = new HttpEngine(2);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000"]);
    auto auth = new Stalled;
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg, auth);
    scope (exit) pool.close();
    const held = pool.admit();
    auto ch = Chan!HttpResult.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new Collect(ch)); // a channel is thread-safe
    HttpRequest a;
    a.method = "POST";
    a.url = "http://127.0.0.1:9/a";
    a.timeoutMs = 10_000;
    pool.submit(a, sink, 4);
    HttpResult freed;
    pool.release(held, freed); // admits it; the reaper refreshes its token
    int x;
    auth.entered.take(x); // the reaper waits for the token request
    const start = monoNowMs;
    pool.stopAdmission();
    assert(monoNowMs - start < 1_000, "stopAdmission waited for the reaper");
    bool refused;
    try pool.admit();
    catch (Exception) refused = true;
    assert(refused, "admission not stopped");
    auth.go.put(1); // closing the engine ends the token request
    pool.close();
    HttpResult r;
    assert(ch.takeFor(r, 5_000) && r.tag == 4 && r.error.length, "no result after close");
}

// Review (#200): if the shutdown thread cannot start when a rejection
// callback on the reaper calls `close`, the callback still returns at once
// (it never joins its own reaper inline); the shutdown stays pending and
// the next `close` from another thread finishes it.
unittest
{
    static final class CloseOnReject : HttpSink
    {
        ThreadSafe!AdmissionPool p;
        Chan!bool returned;
        this(ThreadSafe!AdmissionPool p, Chan!bool c) { this.p = p; returned = c; }
        override void deliver(HttpResult r)
        {
            p.get.close();
            returned.put(true);
        }
    }
    auto engine = new HttpEngine(1);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    pool._failCloseSpawn = true;
    const held = pool.admit();
    auto ch = Chan!bool.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new CloseOnReject(pool.threadSafe, ch)); // fields fixed
    HttpRequest a;
    a.method = "POST";
    a.url = "http://127.0.0.1:9/a";
    a.timeoutMs = 100; // expires on the reaper
    pool.submit(a, sink, 1);
    bool ok;
    assert(ch.takeFor(ok, 10_000) && ok, "close on the reaper did not return with no shutdown thread");
    pool.close(); // takes over the pending shutdown and joins the reaper
    assert(pool._closedSignal.get == CloseState.done);
}

// #224: a FAIL_FAST rejection of the submitted call itself is never
// delivered on the submitting thread (the sink is caller code and may wait
// for a lock the submitter holds): it goes through asynchronous delivery.
unittest
{
    auto engine = new HttpEngine(1);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_OVERFLOW": "FAIL_FAST"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    scope (exit) pool.close();
    const held = pool.admit();
    auto ch = Chan!HttpResult.make;
    auto sink = new OnThread(ch);
    auto a = discard();
    tlsSubmitting = true;
    pool.submit(a, ThreadSafe!HttpSink.assumeThreadSafe(sink), 1); // a channel is thread-safe
    tlsSubmitting = false;
    HttpResult r;
    assert(ch.takeFor(r, 5_000) && r.tag == 1 && r.poolRejected, "no pool rejection: " ~ r.error);
    assert(!sink.deliveredInSubmit, "a pool rejection was delivered on the submitting thread");
    HttpResult none;
    pool.release(held, none);
}

// #224: a timeout callback runs on the reaper, which `close` joins. If it
// calls `close` while another thread is already closing (and joining that
// reaper), the nested call returns at once and the first `close` completes.
version (unittest) private void closeOnThread(ThreadSafe!AdmissionPool p, Chan!int done)
{
    p.get.close();
    done.put(1);
}

unittest
{
    import camunda.safeio : sleepMs, spawnBackground;
    static final class CloseWhileClosing : HttpSink
    {
        ThreadSafe!AdmissionPool p;
        Chan!int entered, returned;
        this(ThreadSafe!AdmissionPool p, Chan!int e, Chan!int r) { this.p = p; entered = e; returned = r; }
        override void deliver(HttpResult r)
        {
            auto q = p.get;
            entered.put(1);
            const until = monoNowMs + 10_000;
            bool seen = false;
            while (monoNowMs < until)
            {
                seen = q._closeLock.run({ return q._closeStarted; });
                if (seen) break;
                sleepMs(1);
            }
            if (!seen) { returned.put(0); return; } // missed rendezvous: fail, do not become the first closer
            q.close();
            returned.put(1);
        }
    }
    auto engine = new HttpEngine(1);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    const held = pool.admit();
    auto entered = Chan!int.make;
    auto returned = Chan!int.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new CloseWhileClosing(pool.threadSafe, entered, returned)); // fields fixed
    HttpRequest a;
    a.method = "POST";
    a.url = "http://127.0.0.1:9/a";
    a.timeoutMs = 50; // times out in the queue: delivered by the reaper
    pool.submit(a, sink, 1);
    int v;
    assert(entered.takeFor(v, 10_000), "the timeout was not delivered");
    auto done = Chan!int.make;
    auto h = spawnBackground(&closeOnThread, pool.threadSafe, done);
    assert(returned.takeFor(v, 15_000), "close from a timeout callback did not return during a close");
    assert(v == 1, "the callback never saw the concurrent close start");
    assert(done.takeFor(v, 10_000), "close deadlocked on a timeout callback that calls close");
    h.join(false);
    assert(pool._closedSignal.get == CloseState.done);
    HttpResult none;
    pool.release(held, none);
}

// #225: synchronous and asynchronous waiters share one FIFO order. A
// synchronous caller that queued first is admitted by the next release,
// before an asynchronous call submitted after it (that call stays queued).
unittest
{
    import camunda.safeio : sleepMs;
    auto engine = new HttpEngine(2);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    scope (exit) pool.close();
    pool._holdReaper = true; // the queued asynchronous call is never reaped here
    const held = pool.admit();
    static void admitter(ThreadSafe!AdmissionPool p, Chan!string out_, Chan!int go)
    {
        try
        {
            const s = p.get.admit(10_000);
            out_.put("admitted");
            int x;
            go.take(x);
            HttpResult ok;
            p.get.release(s, ok);
        }
        catch (Exception e) out_.put(e.msg);
    }
    auto res = Chan!string.make;
    auto go = Chan!int.make;
    auto h = spawnBackground(&admitter, pool.threadSafe, res, go);
    const until = monoNowMs + 5_000;
    while (pool.syncQueued == 0 && monoNowMs < until) sleepMs(1);
    assert(pool.syncQueued == 1, "the synchronous caller did not queue");
    // A later asynchronous call queues behind it.
    auto ch = Chan!HttpResult.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new Collect(ch)); // a channel is thread-safe
    HttpRequest a;
    a.method = "GET";
    a.url = "http://127.0.0.1:9/a";
    a.timeoutMs = 60_000;
    pool.submit(a, sink, 7);
    assert(pool.queued == 1);
    HttpResult freed;
    pool.release(held, freed);
    string msg;
    res.take(msg);
    assert(msg == "admitted", msg);
    // The release went to the earlier synchronous caller: the later
    // asynchronous call is still queued.
    assert(pool.queued == 1, "a later asynchronous call passed an earlier synchronous waiter");
    go.put(1);
    h.join(false);
    // The synchronous caller's release then admits the asynchronous call
    // (sent to a closed port: it gets a result either way).
    assert(pool.queued == 0 && pool.syncQueued == 0);
    pool._holdReaper = false;
}

// #225: a synchronous caller that gives up while queued leaves the queue,
// so it never holds up the calls behind it.
unittest
{
    import std.exception : collectException;
    auto engine = new HttpEngine(2);
    scope (exit) engine.close();
    auto cfg = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000"]);
    auto pool = new AdmissionPool(engine, 1, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", cfg);
    scope (exit) pool.close();
    const held = pool.admit();
    auto e = collectException!NetworkException(pool.admit(30));
    assert(e !is null && e.stage == SendStage.notSent);
    assert(pool.syncQueued == 0);
    HttpResult freed;
    pool.release(held, freed);
    const again = pool.admit(1_000);
    pool.release(again, freed);
}
