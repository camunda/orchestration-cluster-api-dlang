/// Adaptive global backpressure controller.
///
/// Escalates on broker backpressure signals (HTTP 429 / 503 / RESOURCE_EXHAUSTED)
/// and throttles calls via an adaptive concurrency limiter. Which calls feed
/// it is the kernel's `routeOf`: initiating calls report backpressure to
/// their caller, and job commands to nobody. `InitiationLimiter` is the
/// optional fixed cap on initiating calls.
module camunda.backpressure;

@safe:

import camunda.clock : Clock;
import camunda.config : BackpressureProfile, CamundaConfig, InitiationOverflowPolicy;
import camunda.contract : GateSeverity, HttpGateState, InitiationAdmission, InitiationLimiterState,
    InitiationOverflow, SignalClass, SignalRoute, gateMsLast, isBackpressureStatus, pollMsLast, routeOf, routeOutcome;
import camunda.errors;
import std.algorithm : max, min;

public import camunda.contract : PermitToken;

enum BackpressureSeverity
{
    healthy,
    soft,
    severe,
}

struct BackpressureState
{
    BackpressureSeverity severity;
    uint consecutive;
    bool unlimited = true;
    uint permitsMax;
    uint permitsCurrent;
    uint waiters;
    long backoffMs;
}

bool isBackpressureResponse(int status, string body_)
{
    import std.algorithm : canFind;
    const exhausted = body_.length && body_.canFind("RESOURCE_EXHAUSTED");
    if (status == 429 || status == 503) return true;
    if (status == 500) return exhausted;
    return exhausted;
}

bool isBackpressureError(Exception err)
{
    // An unknown-outcome wrapper (#168) is classified by the final
    // attempt's failure when recorded, else by its cause.
    if (auto unk = cast(OutcomeUnknownException) err)
    {
        if (unk.finalFailure !is null) return isBackpressureError(unk.finalFailure);
        if (auto cause = cast(Exception) unk.next) return isBackpressureError(cause);
    }
    // So is a fail-fast initiating call's error (#171).
    if (auto bp = cast(BackpressureException) err)
        if (auto cause = cast(Exception) bp.next) return isBackpressureError(cause);
    if (auto api = cast(ApiException) err)
        return isBackpressureResponse(api.status, api.body_);
    return false;
}

unittest
{
    assert(isBackpressureError(new OutcomeUnknownException(503, 2, new ApiException(503, ""))));
    assert(isBackpressureError(new OutcomeUnknownException(500, 1,
        new ApiException(500, `{"title":"RESOURCE_EXHAUSTED"}`))));
    assert(!isBackpressureError(new OutcomeUnknownException(504, 1, new ApiException(504, ""))));
    assert(isBackpressureError(new BackpressureException(429, 1, new ApiException(429, ""))));
    assert(!isBackpressureError(new BackpressureException("waiter queue at capacity")));
    assert(!isBackpressureError(new OutcomeUnknownException(0, 1, new NetworkException("x"))));
    // A 504 then a final 503: classified by the final failure.
    auto mixed = new OutcomeUnknownException(503, 2, new ApiException(504, ""));
    assert(!isBackpressureError(mixed));
    mixed.finalFailure = new ApiException(503, "");
    assert(isBackpressureError(mixed));
    mixed.finalFailure = new ApiException(500, `{"title":"RESOURCE_EXHAUSTED"}`);
    assert(isBackpressureError(mixed));
}

/// The status the kernel routes for a call's final outcome: 200 for a
/// success, the backpressure status for a backpressure failure (429 when the
/// body, not the status, says so), else 0 (it changes nothing).
long signalStatus(Exception failure)
{
    if (failure is null) return 200;
    if (!isBackpressureError(failure)) return 0;
    if (auto api = cast(ApiException) failure)
        if (isBackpressureStatus(api.status)) return api.status;
    return 429;
}

unittest
{
    assert(signalStatus(null) == 200);
    assert(signalStatus(new ApiException(503, "")) == 503);
    assert(signalStatus(new ApiException(500, "RESOURCE_EXHAUSTED")) == 429);
    assert(signalStatus(new ApiException(500, "")) == 0);
    assert(signalStatus(new NetworkException("x")) == 0);
}

/// The client's optional cap on concurrent initiating calls: the adapter
/// (lock, clock, waiting) around the kernel's `InitiationLimiterState`.
/// Thread-safe; waiting holds no lock.
final class InitiationLimiter
{
    import camunda.safeio : Lock;
    private Lock lock;
    private Clock clock;
    private InitiationLimiterState state_;
    /// How long a waiting call sleeps before it asks the kernel again.
    private enum long probeMs = 5;

    this(const ref CamundaConfig config, Clock clock)
    {
        this.clock = clock;
        this.lock = new Lock;
        if (config.initiationMaxInFlight > 0)
            state_ = InitiationLimiterState.make(config.initiationMaxInFlight,
                config.initiationOverflow == InitiationOverflowPolicy.block
                    ? InitiationOverflow.block : InitiationOverflow.failFast,
                config.initiationMaxWaitMs);
    }

    /// A snapshot of the kernel state.
    InitiationLimiterState state() const { return lock.run(() => state_); }

    /// Admit one call, or throw `BackpressureException` (status 0, nothing
    /// sent). Pair every return with one `release`. `cancelled` ends a wait.
    void acquire(string operation, scope bool delegate() @safe cancelled, string cancelMsg)
    {
        import std.format : format;
        const start = clock.nowMs;
        // The first probe counts as no wait, so a free place is taken
        // whatever `maxWaitMs` is.
        long waited = 0;
        for (;;)
        {
            int inFlight;
            const admission = lock.run(() {
                const a = state_.acquire(waited);
                inFlight = state_.inFlight;
                return a;
            });
            final switch (admission)
            {
            case InitiationAdmission.admitted: return;
            case InitiationAdmission.rejected:
                throw new BackpressureException(format(
                    "%s: initiation limiter full (%s in flight); not sent", operation, inFlight));
            case InitiationAdmission.wait: break;
            }
            if (cancelled !is null && cancelled()) throw new CamundaException(cancelMsg);
            clock.sleep(probeMs);
            waited = min(max(clock.nowMs - start, 0), pollMsLast);
        }
    }

    /// Give back the place `acquire` took.
    void release() { lock.run({ state_.release(); }); }
}

unittest // disabled by default: nothing is counted and nothing waits
{
    import camunda.clock : TestClock;
    auto clock = new TestClock;
    auto c = CamundaConfig.fromMap(null);
    auto l = new InitiationLimiter(c, clock);
    foreach (_; 0 .. 1000) l.acquire("op", null, null);
    assert(!l.state.enabled && l.state.inFlight == 0 && clock.sleeps.length == 0);
}

unittest // FAIL_FAST rejects at once; a release frees the place
{
    import camunda.clock : TestClock;
    import std.exception : collectException;
    auto clock = new TestClock;
    auto c = CamundaConfig.fromMap(["CAMUNDA_SDK_INITIATION_MAX_IN_FLIGHT": "2"]);
    auto l = new InitiationLimiter(c, clock);
    l.acquire("op", null, null);
    l.acquire("op", null, null);
    auto e = collectException!BackpressureException(l.acquire("op", null, null));
    assert(e !is null && e.status == 0 && e.attempts == 0 && clock.sleeps.length == 0);
    assert(e.msg == "backpressure error: op: initiation limiter full (2 in flight); not sent", e.msg);
    l.release();
    l.acquire("op", null, null);
    assert(l.state.inFlight == 2);
}

unittest // BLOCK waits up to the deadline, takes a freed place, and stops on cancel
{
    import camunda.clock : TestClock;
    import std.exception : collectException;
    auto clock = new TestClock;
    auto c = CamundaConfig.fromMap(["CAMUNDA_SDK_INITIATION_MAX_IN_FLIGHT": "1",
        "CAMUNDA_SDK_INITIATION_OVERFLOW": "block", "CAMUNDA_SDK_INITIATION_MAX_WAIT_MS": "50"]);
    auto l = new InitiationLimiter(c, clock);
    l.acquire("op", null, null);
    const start = clock.nowMs;
    assert(collectException!BackpressureException(l.acquire("op", () => false, "closed")) !is null);
    assert(clock.nowMs - start == 50);
    int asked;
    l.acquire("op", () { if (++asked == 3) l.release(); return false; }, "closed");
    assert(asked == 3 && l.state.inFlight == 1);
    auto e = collectException!CamundaException(l.acquire("op", () => true, "closed"));
    assert(e !is null && e.msg == "closed" && cast(BackpressureException) e is null);
    assert(l.state.inFlight == 1);
}

private enum uint MAX_WAITERS = 1000;
private enum long BACKOFF_INITIAL_MS = 25;
private enum long BACKOFF_MAX_MS = 2000;
private enum uint BACKOFF_ESCALATE = 2;

/// Adaptive backpressure manager shared by a client and its workers.
///
/// The cap, severity and permit counters are `HttpGateState` (the proved
/// kernel). This class is the adapter: the lock, the waiter queue, the
/// sleep, and the floor backoff. `acquire` / `release` keep the v11
/// signatures. `acquireToken` returns the token a generation-correct
/// `release` must be given; a previous-generation token only drains
/// carried occupancy and cannot free a permit of the current epoch.
///
/// Thread-safe: every method takes `lock`, and `acquire` sleeps between
/// attempts without holding it, so workers on several threads share one
/// gate.
final class BackpressureManager
{
    import camunda.safeio : Lock;
    private Lock lock;
    private Clock clock;
    private HttpGateState gate;
    private uint waiters;
    private long backoffMs;

    this(BackpressureProfile profile, Clock clock)
    {
        this.clock = clock;
        this.lock = new Lock;
        this.gate = HttpGateState.make(profile == BackpressureProfile.legacy);
    }

    BackpressureState state() const
    {
        BackpressureState s;
        lock.run({
            s.severity = cast(BackpressureSeverity) gate.severity;
            s.consecutive = cast(uint) gate.consecutive;
            s.unlimited = gate.unlimited;
            s.permitsMax = cast(uint) gate.reportedPermitsMax;
            s.permitsCurrent = cast(uint) gate.outstanding;
            s.waiters = waiters;
            s.backoffMs = backoffMs;
        });
        return s;
    }

    /// Acquire a permit. Blocks (via the injected clock) while the cap is held.
    /// Fail-fast if the waiter queue is at capacity.
    ///
    /// This does not return the token. A later `release()` frees one permit
    /// of the current epoch (or one carried, if the epoch changed). Call
    /// `acquireToken` when the release must name the generation it took.
    void acquire()
    {
        cast(void) acquireToken(null);
    }

    /// ditto, abandoning the wait once `cancelled` returns true.
    void acquire(scope bool delegate() @safe cancelled, string cancelMsg = "the request was cancelled")
    {
        cast(void) acquireToken(cancelled, cancelMsg);
    }

    /// `acquire` that returns the token `release(PermitToken)` must be given.
    /// A previous-generation token only drains carried occupancy.
    PermitToken acquireToken(scope bool delegate() @safe cancelled = null,
        string cancelMsg = "the request was cancelled")
    {
        bool waiting;
        PermitToken token;
        // A wait interrupted (the sleep throws, or the waiter queue is full)
        // leaves the waiter count as it found it. No permit is counted
        // before `tryAcquire` returns true, and nothing can fail after.
        scope (failure) if (waiting) lock.run({ waiters -= 1; });
        for (;;)
        {
            if (cancelled !is null && cancelled())
                throw new CamundaException(cancelMsg);
            long delay;
            if (lock.run(() => tryAcquire(waiting, delay, token))) return token;
            clock.sleep(delay);
        }
    }

    /// One attempt at a permit, under `lock`. On failure, joins the waiters
    /// (once) and sets `delay` to how long to sleep before the next attempt.
    private bool tryAcquire(ref bool waiting, ref long delay, ref PermitToken token)
    {
        auto got = gate.acquirePermit();
        if (got.acquired)
        {
            token = got.token;
            if (waiting) waiters -= 1;
            return true;
        }
        // LEGACY is observe-only: it never gates. Past the kernel's slot
        // bound the call proceeds uncounted rather than waiting.
        if (gate.observeOnly)
        {
            token = got.token; // uncounted: its release is a no-op
            if (waiting) waiters -= 1;
            return true;
        }
        if (!waiting)
        {
            if (waiters >= MAX_WAITERS)
                throw new BackpressureException("waiter queue at capacity");
            waiters += 1;
            waiting = true;
        }
        delay = backoffMs > 0 ? backoffMs : 1;
        return false;
    }

    /// Free one permit without a token: one of the current epoch if any are
    /// in flight, otherwise one carried from a previous epoch. A caller that
    /// held the token should pass it, so a stale generation cannot free a
    /// permit of the current epoch.
    void release()
    {
        lock.run({
            if (gate.outstanding == 0) return;
            PermitToken token;
            token.counted = true;
            if (gate.unlimited || gate.inFlight > 0)
                token.generation = gate.generation;
            else
                token.generation = gate.generation == 0 ? 1 : gate.generation - 1;
            gate.releasePermit(token);
        });
    }

    /// ditto, naming the generation `acquireToken` returned. Consumes the
    /// caller's token: a second release of the same token is a no-op.
    void release(ref PermitToken token)
    {
        lock.run({ gate.releasePermit(token); });
    }

    void recordHealthyHint() { recordOutcome(SignalClass.activation, 200); }

    void recordBackpressure() { recordOutcome(SignalClass.activation, 429); }

    /// Report one call's final outcome (see `signalStatus`). The kernel's
    /// `routeOutcome` decides whether `class_` reaches the gate.
    void recordOutcome(SignalClass class_, long status)
    {
        lock.run({
            gate.routeOutcome(class_, status, gateNow());
            if (routeOf(class_) != SignalRoute.toHttpGate) return;
            if (gate.unlimited) backoffMs = 0;
            if (isBackpressureStatus(status)
                && !gate.unlimited && gate.permitsMax <= gate.floor
                && gate.severity == GateSeverity.severe)
            {
                if (backoffMs == 0) backoffMs = BACKOFF_INITIAL_MS;
                else
                {
                    backoffMs *= BACKOFF_ESCALATE;
                    if (backoffMs > BACKOFF_MAX_MS) backoffMs = BACKOFF_MAX_MS;
                }
            }
        });
    }

    /// The kernel clock is `0 .. gateMsLast` and wraps. Reduce the adapter
    /// clock before handing it in.
    private long gateNow() const
    {
        auto now = clock.nowMs();
        if (now < 0) now = 0;
        return now % (gateMsLast + 1);
    }
}

unittest
{
    assert(isBackpressureResponse(429, ""));
    assert(isBackpressureResponse(503, ""));
    assert(isBackpressureResponse(500, "RESOURCE_EXHAUSTED"));
    assert(!isBackpressureResponse(500, "boom"));
    assert(!isBackpressureResponse(404, ""));
}

unittest
{
    import camunda.clock : TestClock;
    auto clock = new TestClock;
    auto bp = new BackpressureManager(BackpressureProfile.balanced, clock);
    assert(bp.state.unlimited);
    auto token = bp.acquireToken();
    bp.release(token);
    bp.recordBackpressure();
    assert(!bp.state.unlimited);
    // Bootstrap 16, then the same event soft-scales: ceil(16 * 7/10) = 12.
    assert(bp.state.permitsMax == 12);
    assert(bp.state.severity == BackpressureSeverity.soft);
}

unittest
{
    import camunda.clock : TestClock;
    auto clock = new TestClock;
    auto bp = new BackpressureManager(BackpressureProfile.legacy, clock);
    bp.recordBackpressure();
    bp.recordBackpressure();
    bp.recordBackpressure();
    assert(bp.state.unlimited); // observe-only never gates
}

unittest
{
    // Shared by several threads, the gate never hands out more permits than
    // its cap and ends balanced.
    import camunda.clock : liveClock;
    import camunda.safeio : JoinHandle, ThreadSafe, spawn;
    static void hammer(ThreadSafe!BackpressureManager g)
    {
        auto bp = g.get;
        foreach (_; 0 .. 300)
        {
            auto token = bp.acquireToken();
            const s = bp.state();
            assert(s.permitsCurrent <= s.permitsMax, "permit cap exceeded");
            bp.release(token);
        }
    }
    auto bp = new BackpressureManager(BackpressureProfile.balanced, liveClock());
    bp.recordBackpressure(); // limited mode: bootstrap then soft-scale to 12
    bp.recordBackpressure();
    bp.recordBackpressure(); // severe: cap shrinks
    bp.recordBackpressure(); // cap 3 < 4 threads: the waiting path runs
    assert(bp.state().permitsMax == 3);
    // BackpressureManager takes its lock in every method.
    auto g = ThreadSafe!BackpressureManager.assumeThreadSafe(bp);
    JoinHandle[4] hs;
    foreach (ref h; hs) h = spawn(&hammer, g);
    foreach (ref h; hs) h.join();
    assert(bp.state().permitsCurrent == 0);
    assert(bp.state().waiters == 0);
}

unittest
{
    // An interrupted wait for a permit leaves the counters unchanged.
    import camunda.clock : Clock;
    static final class InterruptingClock : Clock
    {
        long nowMs() const { return 0; }
        long nowWallMs() const { return 0; }
        void sleep(long ms) { throw new Exception("interrupted"); }
    }
    auto bp = new BackpressureManager(BackpressureProfile.balanced, new InterruptingClock);
    bp.recordBackpressure();
    const cap = bp.state.permitsMax;
    PermitToken[] held;
    foreach (_; 0 .. cap) held ~= bp.acquireToken(); // the cap is now held
    const before = bp.state();
    assert(before.permitsCurrent == cap && before.waiters == 0);
    bool thrown;
    try bp.acquire();
    catch (Exception e) thrown = true;
    assert(thrown);
    const after = bp.state();
    assert(after.permitsCurrent == before.permitsCurrent);
    assert(after.waiters == 0);
    foreach (token; held) bp.release(token);
    assert(bp.state().permitsCurrent == 0);
}

unittest
{
    // The tokenless v11 release() frees current-epoch permits first, then
    // carried ones, and is a no-op once nothing is outstanding.
    import camunda.clock : TestClock;
    auto bp = new BackpressureManager(BackpressureProfile.balanced, new TestClock);
    bp.release(); // nothing outstanding: no-op
    assert(bp.state.permitsCurrent == 0);
    bp.recordBackpressure(); // limited
    const cap = bp.state.permitsMax;
    foreach (_; 0 .. cap) bp.acquire();
    bp.recordBackpressure(); // cap shrinks: surplus moves to carried
    const inFlight = bp.gate.inFlight;
    const carried = bp.gate.carried;
    assert(carried > 0 && inFlight > 0);
    assert(inFlight + carried == cap);
    foreach (i; 0 .. inFlight)
    {
        bp.release();
        assert(bp.gate.carried == carried, "carried freed before in-flight");
    }
    assert(bp.gate.inFlight == 0);
    foreach (_; 0 .. carried) bp.release();
    assert(bp.gate.carried == 0);
    assert(bp.state.permitsCurrent == 0);
    bp.release(); // drained: still a no-op
    assert(bp.state.permitsCurrent == 0);
}

unittest
{
    // Releasing the same token twice must not free another holder's permit.
    import camunda.clock : TestClock;
    auto bp = new BackpressureManager(BackpressureProfile.balanced, new TestClock);
    auto a = bp.acquireToken();
    auto b = bp.acquireToken();
    assert(bp.state.permitsCurrent == 2);
    bp.release(a);
    assert(!a.counted);
    bp.release(a);
    assert(bp.state.permitsCurrent == 1);
    bp.release(b);
    assert(bp.state.permitsCurrent == 0);
}

unittest // waiting on a full gate is not a healthy event: it never loosens the cap
{
    import camunda.clock : TestClock;
    import camunda.errors : CamundaException;
    auto clock = new TestClock;
    auto bp = new BackpressureManager(BackpressureProfile.balanced, clock);
    bp.recordBackpressure();
    const cap = bp.state.permitsMax;
    foreach (_; 0 .. cap) bp.acquire();
    int polls;
    bool threw;
    try bp.acquire(() => ++polls > 1_000_000 || clock.nowMs() >= 120_000);
    catch (CamundaException) threw = true;
    assert(threw, "a full gate with no releases must not admit another request");
    assert(clock.nowMs() >= 60_000, "the wait must span the recovery and decay windows");
    assert(bp.state.permitsMax == cap);
    assert(!bp.state.unlimited);
    assert(bp.state.severity == BackpressureSeverity.soft);
    assert(bp.state.permitsCurrent == cap);
}

@("legacy profile never gates, even past the kernel slot bound")
unittest
{
    import camunda.clock : TestClock;
    auto bp = new BackpressureManager(BackpressureProfile.legacy, new TestClock);
    PermitToken[] held;
    foreach (_; 0 .. 10_001) held ~= bp.acquireToken();
    assert(!held[$ - 1].counted);
    assert(bp.state.waiters == 0);
    bp.release(held[$ - 1]); // no-op
    foreach (ref t; held[0 .. $ - 1]) bp.release(t);
    assert(bp.state.permitsCurrent == 0);
}
