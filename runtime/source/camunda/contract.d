/// The JobWorker arithmetic contract, ported from the SPARK-proved
/// `Camunda_Contract` package of
/// https://github.com/camunda/orchestration-cluster-api-ada
/// (`src/camunda_contract.ads`, conformance traces in `spec/traces/`).
///
/// Every function is `pure nothrow @nogc @safe` and total: out-of-range
/// arguments are clamped to the proved ranges instead of failing. The
/// invariants of each state hold for a state built with its `make`
/// constructor and changed only through its transition methods; the
/// fields stay public plain data, and writing them directly (e.g.
/// `inFlight > capacity`, `minLimit > maxLimit`) voids the guarantees.
///
/// - `WorkerSlotState`: in-flight slot accounting. `inFlight` stays in
///   `0 .. capacity`, over-activation saturates, release never underflows.
/// - `BackpressureState`: AIMD limit, cut by about 10% (at least one) on
///   429/503, raised by `ceil(maxLimit / 4)` every `recoveryWindow` healthy
///   outcomes, kept in `[minLimit, maxLimit]`; `observeOnly` never lowers it.
/// - `isRetryableStatus`, `isBackpressureStatus`, `retryDelayMs`:
///   overflow-free exponential backoff in `[baseMs, maxDelayMs]`.
/// - `LeaseState`: a job may be settled only while its lease is held.
/// - `usesBackpressureGate`: only activation is gated; complete, fail and
///   throw drain the broker and never wait on the gate (see
///   https://github.com/camunda/orchestration-cluster-api-dlang/issues/50).
/// - `decideHandler`: which job command, if any, follows a handler's return
///   or raise.
/// - `CommandSettle`: one job command from send to confirmed outcome; it
///   decides when the activation slot is freed and when the job counts as
///   completed (no resend after an unknown outcome).
/// - `PollState`: when the next activation may be sent (empty, full,
///   error and auth pacing); `shouldRepoll`.
/// - `AuthBackoffState`: one client-wide backoff after 401 / 403, with a
///   single probe per window.
/// - `InitiationLimiterState`, `initiationStep`, `routeOutcome`: initiating
///   calls (create, deploy, publish, broadcast) are capped optionally, fail
///   fast on 429 / 503 unless opted in, and never feed the activation gate.
module camunda.contract;

@safe:
pure:
nothrow:
@nogc:

enum int maxSlots = 10_000;
enum int maxDelayMsLimit = 600_000;
enum int maxAttempts = 100;
enum int maxRecoveryWindow = 10_000;

private int clampInt(long v, int lo, int hi)
{
    return v < lo ? lo : v > hi ? hi : cast(int) v;
}

// ─── 1. Worker in-flight slots ──────────────────────────────────────────────

struct WorkerSlotState
{
pure nothrow @nogc:

    int capacity = 32;
    int inFlight;
    bool stopped;

    /// A fresh state: nothing in flight, running. `capacity` is clamped
    /// to `1 .. maxSlots`.
    static WorkerSlotState make(long capacity)
    {
        WorkerSlotState s;
        s.capacity = clampInt(capacity, 1, maxSlots);
        return s;
    }

    /// `capacity - inFlight`.
    int freeSlots() const { return capacity - inFlight; }

    /// How many jobs to ask for: 0 when stopped, else
    /// `min(freeSlots, permitted)`.
    int requestedBatchSize(long permitted) const
    {
        if (stopped) return 0;
        const p = clampInt(permitted, 1, maxSlots);
        return freeSlots <= p ? freeSlots : p;
    }

    /// Take up to `count` slots; returns how many were taken. Saturates at
    /// `capacity`; takes nothing when stopped.
    int reserveSlots(long count)
    {
        const c = clampInt(count, 0, maxSlots);
        if (stopped) return 0;
        const taken = c <= freeSlots ? c : freeSlots;
        inFlight += taken;
        return taken;
    }

    /// Free `count` slots, clamping at zero. Returns `wakePoller`: true when
    /// the release took a running worker from full to not-full, so a poller
    /// parked on a full batch should activate again now. A threshold other
    /// than "was full" is adapter policy and does not belong here.
    bool releaseSlots(long count)
    {
        const c = clampInt(count, 0, maxSlots);
        const wasFull = inFlight == capacity;
        inFlight = c >= inFlight ? 0 : inFlight - c;
        return !stopped && wasFull && inFlight < capacity;
    }

    void markStopped() { stopped = true; }

    /// Stopped with nothing in flight.
    bool isDrained() const { return stopped && inFlight == 0; }
}

// ─── 2. AIMD backpressure ───────────────────────────────────────────────────

struct BackpressureState
{
pure nothrow @nogc:

    int minLimit = 1;
    int maxLimit = 32;
    int currentLimit = 32;
    int healthyStreak;
    int recoveryWindow = 16;
    /// The LEGACY profile: backpressure is observed but never lowers
    /// `currentLimit`, which stays at `maxLimit`.
    bool observeOnly;

    /// Starts at `maxLimit`. Arguments are clamped to their ranges and
    /// `minLimit` to at most `maxLimit`.
    static BackpressureState make(long minLimit = 1, long maxLimit = 32, long recoveryWindow = 16,
        bool observeOnly = false)
    {
        BackpressureState b;
        b.maxLimit = clampInt(maxLimit, 1, maxSlots);
        b.minLimit = clampInt(minLimit, 1, b.maxLimit);
        b.currentLimit = b.maxLimit;
        b.recoveryWindow = clampInt(recoveryWindow, 1, maxRecoveryWindow);
        b.observeOnly = observeOnly;
        return b;
    }

    /// A 429/503: `max(minLimit, min(currentLimit - 1, round(currentLimit * 0.9)))`.
    /// Camunda emits 429/503 as a routine flow signal, so one signal sheds
    /// about 10% (at least one slot), not half. The healthy streak is kept.
    /// Does nothing with `observeOnly`.
    void onBackpressure()
    {
        if (observeOnly) return;
        const ninety = (currentLimit * 9 + 5) / 10;
        const reduced = currentLimit - 1 < ninety ? currentLimit - 1 : ninety;
        currentLimit = reduced < minLimit ? minLimit : reduced;
    }

    /// A healthy outcome: every `recoveryWindow`-th in a row raises the
    /// limit by `ceil(maxLimit / 4)` (up to `maxLimit`).
    void onHealthy()
    {
        if (healthyStreak + 1 >= recoveryWindow)
        {
            healthyStreak = 0;
            const step_ = (maxLimit + 3) / 4;
            currentLimit = currentLimit + step_ >= maxLimit ? maxLimit : currentLimit + step_;
        }
        else healthyStreak++;
    }
}

/// The default activation floor for a worker of `capacity` slots:
/// `max(1, capacity / 4)`.
int activationFloor(long capacity)
{
    const c = clampInt(capacity, 1, maxSlots);
    return c / 4 < 1 ? 1 : c / 4;
}

// ─── 3. Retry and backoff ───────────────────────────────────────────────────

/// 0 (network failure), 429, 502, 503, 504.
bool isRetryableStatus(long status)
{
    return status == 0 || status == 429 || status == 502 || status == 503 || status == 504;
}

/// 429, 503.
bool isBackpressureStatus(long status)
{
    return status == 429 || status == 503;
}

/// The server says the request was not applied: 429, 503.
bool isNotAppliedStatus(long status)
{
    return status == 429 || status == 503;
}

/// A 5xx other than 503: the request may have been applied.
bool isOutcomeUnknownStatus(long status)
{
    return status >= 500 && status != 503;
}

/// `min(maxDelayMs, baseMs * 2^(attempt-1))`, without overflow. Arguments
/// are clamped: `attempt` to `1 .. maxAttempts`, the delays to
/// `1 .. maxDelayMsLimit`, and `baseMs` to at most `maxDelayMs`.
int retryDelayMs(long attempt, long baseMs, long maxDelayMs)
{
    const a = clampInt(attempt, 1, maxAttempts);
    const hi = clampInt(maxDelayMs, 1, maxDelayMsLimit);
    int d = clampInt(baseMs, 1, hi);
    foreach (_; 2 .. a + 1)
    {
        if (d > hi / 2) return hi;
        d *= 2;
    }
    return d;
}

/// Default base and cap of the job worker's activation error backoff
/// (`activate.error-backoff`, Ada `spec/traces/poll.json`).
enum int activationBackoffBaseMs = 2_000;
/// ditto
enum int activationBackoffCapMs = 60_000;

/// Whether a failed activation counts towards the error backoff streak
/// (`activate.error-backoff`): a transport error (status 0), a 5xx or a
/// 429. Other statuses (401/403, other 4xx) neither grow nor reset it.
bool isTransientActivationStatus(long status)
{
    return status == 0 || status == 429 || (status >= 500 && status <= 599);
}

/// The window of the delay before the next activation after the `streak`-th
/// consecutive transient activation failure (`activate.error-backoff`):
/// `[max(D - D/2, P), max(D, P)]` with `D = min(cap, base * 2^(streak-1))`
/// and `P` the poll interval (equal jitter). Never 0 after an error.
struct DelayWindow
{
    long loMs; /// inclusive
    long hiMs; /// inclusive
}

/// ditto
DelayWindow activationErrorBackoff(long streak, long pollIntervalMs,
    long baseMs = activationBackoffBaseMs, long capMs = activationBackoffCapMs)
{
    // Capped doubling in long arithmetic: the supplied cap wins, not the
    // retry helper's maxDelayMsLimit ceiling.
    enum long maxFloorMs = long.max / 4;
    // Base and cap are clamped to at least 1 ms (as retryDelayMs does): a
    // zero base could never double towards the cap, and the window must
    // stay nonzero even with a zero poll interval.
    long cap = capMs < 1 ? 1 : (capMs > maxFloorMs ? maxFloorMs : capMs);
    long d = baseMs < 1 ? 1 : (baseMs > cap ? cap : baseMs);
    for (long i = 1; i < streak && d < cap; ++i)
        d = d > cap / 2 ? cap : d * 2;
    // The poll interval is a floor of its own and may exceed the backoff
    // cap (and maxDelayMsLimit): keep it whole, bounded only to stay
    // overflow-safe when added to a clock.
    const long p = pollIntervalMs < 0 ? 0 : (pollIntervalMs > maxFloorMs ? maxFloorMs : pollIntervalMs);
    const lo = d - d / 2;
    return DelayWindow(lo > p ? lo : p, d > p ? d : p);
}

/// A delay in `w` for a uniform `u` in `[0, 1)` (clamped).
long pickDelayMs(DelayWindow w, double u)
{
    if (!(u > 0)) u = 0; // also NaN
    if (u >= 1) u = 0.999_999;
    if (w.hiMs <= w.loMs) return w.loMs;
    // Width as ulong: hi - lo cannot overflow unsigned, and +1 is done in
    // double so [0, long.max] stays in range. Clamp to the inclusive hi.
    const ulong span = cast(ulong) w.hiMs - cast(ulong) w.loMs;
    const ulong off = cast(ulong)((cast(double) span + 1.0) * u);
    return off >= span ? w.hiMs : cast(long)(cast(ulong) w.loMs + off);
}

unittest // PollState honours a poll interval above pollMsLast
{
    auto p = PollState.make(900_000);
    assert(p.step(PollEvent.activateOk, 0).minMs == 900_000);
    assert(p.step(PollEvent.activateError, 0, ActivateErrorClass.auth).minMs == 900_000);
    assert(p.step(PollEvent.activateError).minMs == 900_000);
    assert(!p.step(PollEvent.tick, 0, ActivateErrorClass.transient, 600_000).ready);
}

unittest // PollState: transient errors double up to the cap and stay there
{
    auto p = PollState.make(0);
    int[8] his;
    foreach (ref h; his) h = p.step(PollEvent.activateError).maxMs;
    assert(his == [2_000, 4_000, 8_000, 16_000, 32_000, 60_000, 60_000, 60_000]);
    const o = p.step(PollEvent.activateError);
    assert(o.minMs == 30_000 && o.maxMs == 60_000 && o.pacing == PollPacing.error && !o.ready);
}

unittest // PollState: a success at the cap resets to the base (activate.backoff-reset)
{
    foreach (nJobs; [0L, 3L])
    {
        auto p = PollState.make(0);
        foreach (_; 0 .. 20) p.step(PollEvent.activateError);
        assert(p.backoffMs == 60_000);
        p.step(PollEvent.activateOk, nJobs);
        assert(p.streak == 0 && p.backoffMs == 0);
        const o = p.step(PollEvent.activateError);
        assert(o.minMs == 1_000 && o.maxMs == 2_000, "the success did not reset the backoff");
    }
}

unittest // PollState: an auth error neither grows nor resets the transient streak
{
    auto p = PollState.make(250);
    p.step(PollEvent.activateError);
    const a = p.step(PollEvent.activateError, 0, ActivateErrorClass.auth);
    assert(a.pacing == PollPacing.authHold && a.minMs == 250 && a.maxMs == 250);
    assert(p.streak == 1 && p.backoffMs == 2_000);
    const o = p.step(PollEvent.activateError);
    assert(o.minMs == 2_000 && o.maxMs == 4_000, "the auth error reset or grew the streak");
}

unittest // PollState: the streak saturates at errorStreakLast
{
    auto p = PollState.make(0);
    foreach (_; 0 .. errorStreakLast + 50) p.step(PollEvent.activateError);
    assert(p.streak == errorStreakLast && p.backoffMs == 60_000);
}

unittest // PollState: a full batch re-polls at once whatever the interval; empty waits it
{
    auto p = PollState.make(5_000);
    const empty = p.step(PollEvent.activateOk, 0);
    assert(!empty.ready && empty.minMs == 5_000 && empty.pacing == PollPacing.empty);
    assert(!p.step(PollEvent.tick, 0, ActivateErrorClass.transient, 4_999).ready);
    assert(p.step(PollEvent.tick, 0, ActivateErrorClass.transient, 5_000).ready);
    // After the empty poll set a 5 s wait, a full batch clears it.
    p.step(PollEvent.activateOk, 0);
    const full = p.step(PollEvent.activateOk, 4);
    assert(full.ready && full.minMs == 0 && full.pacing == PollPacing.immediate,
        "a full batch did not clear the empty-poll wait");
    assert(p.step(PollEvent.tick, 0, ActivateErrorClass.transient, 0).ready);
}

unittest // PollState: a tick during an error backoff is ready only from the window's low end
{
    auto p = PollState.make(0);
    p.step(PollEvent.activateError);
    assert(!p.step(PollEvent.tick, 0, ActivateErrorClass.transient, 999).ready);
    assert(p.step(PollEvent.tick, 0, ActivateErrorClass.transient, 1_000).ready);
}

unittest // PollState.make clamps a base above the cap and non-positive inputs
{
    auto p = PollState.make(-10, 90_000, 5_000);
    assert(p.errorBaseMs == 5_000 && p.errorCapMs == 5_000 && p.pollIntervalMs == 0);
    assert(p.step(PollEvent.activateError).maxMs == 5_000);
    auto q = PollState.make(0, 0, 0);
    const o = q.step(PollEvent.activateError);
    assert(o.maxMs >= 1 && o.minMs >= 1, "an error delay must never be 0");
}

unittest // activate.error-backoff windows (poll.json)
{
    assert(activationErrorBackoff(1, 250) == DelayWindow(1000, 2000));
    assert(activationErrorBackoff(2, 250) == DelayWindow(2000, 4000));
    assert(activationErrorBackoff(3, 0) == DelayWindow(4000, 8000));
    assert(activationErrorBackoff(100, 0) == DelayWindow(30_000, 60_000)); // cap
    assert(activationErrorBackoff(1, 5000) == DelayWindow(5000, 5000)); // floor above backoff
    assert(activationErrorBackoff(2, 3000) == DelayWindow(3000, 4000));
    assert(activationErrorBackoff(1, 900_000) == DelayWindow(900_000, 900_000)); // floor above 10 min
    assert(activationErrorBackoff(1, long.max).loMs == long.max / 4);
    assert(activationErrorBackoff(1, -5) == DelayWindow(1000, 2000));
    assert(pickDelayMs(DelayWindow(1000, 2000), 0) == 1000);
    assert(pickDelayMs(DelayWindow(1000, 2000), 0.999_999_9) == 2000);
    assert(pickDelayMs(DelayWindow(5000, 5000), 0.5) == 5000);
    assert(pickDelayMs(DelayWindow(1, 2), double.nan) == 1);
    // Caps above maxDelayMsLimit are honoured.
    assert(activationErrorBackoff(1, 0, 900_000, 900_000) == DelayWindow(450_000, 900_000));
    assert(activationErrorBackoff(3, 0, 300_000, 900_000) == DelayWindow(450_000, 900_000));
    assert(activationErrorBackoff(long.max, 0) == DelayWindow(30_000, 60_000));
    // No signed overflow for extreme windows.
    assert(pickDelayMs(DelayWindow(0, long.max), 0.5) >= 0);
    assert(pickDelayMs(DelayWindow(0, long.max), 0.999_999_9) > long.max / 2);
    assert(pickDelayMs(DelayWindow(long.max - 1, long.max), 0.999_999_9) == long.max);
    assert(pickDelayMs(DelayWindow(long.min, long.max), 0.5) >= long.min);
    assert(pickDelayMs(DelayWindow(10, 5), 0.5) == 10);
    // Nonpositive base or cap: never a zero delay, and doubling still reaches the cap.
    assert(activationErrorBackoff(1, 0, 0, 60_000) == DelayWindow(1, 1));
    assert(activationErrorBackoff(1, 0, -5, 60_000) == DelayWindow(1, 1));
    assert(activationErrorBackoff(long.max, 0, 0, 60_000) == DelayWindow(30_000, 60_000));
    assert(activationErrorBackoff(5, 0, 2_000, 0) == DelayWindow(1, 1));
    assert(activationErrorBackoff(5, 0, 0, -1) == DelayWindow(1, 1));
    assert(activationErrorBackoff(5, 0, long.min, long.min).loMs >= 1);
    assert(isTransientActivationStatus(0) && isTransientActivationStatus(503)
        && isTransientActivationStatus(500) && isTransientActivationStatus(429));
    assert(!isTransientActivationStatus(401) && !isTransientActivationStatus(403)
        && !isTransientActivationStatus(400) && !isTransientActivationStatus(404));
}

// ─── 4. Job lease ───────────────────────────────────────────────────────────

enum LeaseState
{
    /// The job is activated and its deadline has not passed: the job may
    /// be settled.
    held,
    /// The lease ran out or was revoked.
    lost,
    /// The job was completed, failed or errored.
    settled,
    /// Not a state of the Ada machine, and no transition reaches it: kept
    /// so that code naming it still compiles.
    none,
}

/// A job may be settled only while its lease is held.
bool maySettle(LeaseState s) { return s == LeaseState.held; }

/// Settle: `held -> settled`; any other state is left as it is. Returns
/// whether the settle was allowed. `kind` is recorded by the caller; the
/// transition does not depend on it.
bool settle(ref LeaseState s)
{
    if (s != LeaseState.held) return false;
    s = LeaseState.settled;
    return true;
}

/// `held -> lost`. Already lost or settled stays as it is. The clock that
/// decides the lease has run out stays in the adapter.
void expireLease(ref LeaseState s)
{
    if (s == LeaseState.held) s = LeaseState.lost;
}

// ─── 5. RPC-scoped backpressure gating ──────────────────────────────────────

enum RpcKind
{
    activate,
    complete,
    fail,
    throwError,
}

/// Only activation waits on the worker-poller AIMD gate.
bool usesBackpressureGate(RpcKind k) { return k == RpcKind.activate; }

/// Activation is admitted only while outstanding jobs are below the AIMD
/// limit. Complete, fail and throw are always admitted: they drain the broker.
bool admitsRpc(const BackpressureState b, RpcKind rpc, long outstanding)
{
    if (rpc != RpcKind.activate) return true;
    const held = clampInt(outstanding, 0, maxSlots);
    return held < b.currentLimit;
}

// ─── 6. Per-call retry decision ─────────────────────────────────────────────

enum CallClass
{
    ordinary,
    job,
}

enum RetryCommand
{
    complete,
    fail,
    throwError,
}

enum RetryAction
{
    done,
    retry,
    giveUp,
}

enum GiveUpReason
{
    none,
    exhausted,
    outcomeUnknown,
    notFound,
    terminal,
}

struct RetryDecision
{
    RetryAction action = RetryAction.done;
    GiveUpReason reason = GiveUpReason.none;
    int delayMs;
    int nextAttempt = 1;
}

/// A job command the server said was not applied: 429, 503, or a transport
/// failure before the request was sent.
bool isJobCommandRetryable(long status, bool requestSent)
{
    return status == 429 || status == 503 || (status == 0 && !requestSent);
}

/// A job command that failed and may nevertheless have been applied.
bool isJobCommandOutcomeUnknown(long status, bool requestSent)
{
    return (status == 0 && requestSent) || (status >= 500 && status != 503);
}

/// One retry decision. Does not sleep, open a connection, or raise.
///
/// Idempotent ordinary calls retry status 0, 429, 502, 503, 504 until
/// `maxAttempts`; `requestSent`, `command`, `fenced`, `sawUnknown` and
/// `withinCutoff` are ignored for them.
///
/// Non-idempotent ordinary calls (`idempotent = false`, e.g. a create)
/// retry a not-applied failure (429, 503, never sent). An unknown outcome
/// (a 5xx other than 503, or a failure after sending) gives up with
/// `outcomeUnknown`, unless `retryUnknownOutcome` and the status is
/// retryable (0, 502, 504). Once `sawUnknown`, every give-up is
/// `outcomeUnknown`.
///
/// Job commands retry a not-applied status always, and an unknown outcome
/// when `command` is complete, or the command is fenced, or `withinCutoff`
/// is true. `withinCutoff` is the adapter's "next send is still before
/// deadline - margin" bit; the clock stays outside. A 404, or a fenced 409,
/// on attempt > 1 is done. A 404 on attempt 1 is not-found. Jitter stays in
/// the adapter. `sawUnknown` is the flag from earlier attempts, before this
/// response.
RetryDecision step(CallClass class_, long attempt, long status, bool requestSent,
    long maxAttempts_, long baseMs, long maxDelayMs, RetryCommand command = RetryCommand.complete,
    bool fenced = false, bool sawUnknown = false, bool withinCutoff = false, bool idempotent = true,
    bool retryUnknownOutcome = false)
{
    const a = clampInt(attempt, 1, maxAttempts);
    const cap = clampInt(maxAttempts_, 1, maxAttempts);
    const unknownNow = sawUnknown || isJobCommandOutcomeUnknown(status, requestSent);
    const maySendRetry = command == RetryCommand.complete || fenced || !unknownNow || withinCutoff;

    RetryDecision done_;
    done_.action = RetryAction.done;
    done_.nextAttempt = a;

    RetryDecision retryNow()
    {
        RetryDecision d;
        d.action = RetryAction.retry;
        d.delayMs = retryDelayMs(a, baseMs, maxDelayMs);
        d.nextAttempt = a < maxAttempts ? a + 1 : a;
        return d;
    }

    RetryDecision stop(GiveUpReason why)
    {
        RetryDecision d;
        d.action = RetryAction.giveUp;
        d.reason = why;
        d.nextAttempt = a;
        return d;
    }

    if (status >= 200 && status <= 299) return done_;

    if (class_ == CallClass.job)
    {
        if (a > 1 && (status == 404 || (status == 409 && fenced))) return done_;
        if ((isJobCommandRetryable(status, requestSent) || isJobCommandOutcomeUnknown(status, requestSent))
            && maySendRetry)
        {
            if (a < cap && a < maxAttempts) return retryNow();
            if (unknownNow) return stop(GiveUpReason.outcomeUnknown);
            return stop(GiveUpReason.exhausted);
        }
        if (status == 404) return stop(GiveUpReason.notFound);
        if (isJobCommandOutcomeUnknown(status, requestSent)
            || (sawUnknown && isJobCommandRetryable(status, requestSent)))
            return stop(GiveUpReason.outcomeUnknown);
        return stop(GiveUpReason.terminal);
    }

    if (!idempotent)
    {
        if (isJobCommandRetryable(status, requestSent)
            || (retryUnknownOutcome && isRetryableStatus(status)
                && isJobCommandOutcomeUnknown(status, requestSent)))
        {
            if (a < cap && a < maxAttempts) return retryNow();
            if (unknownNow) return stop(GiveUpReason.outcomeUnknown);
            return stop(GiveUpReason.exhausted);
        }
        // A later rejection does not show the earlier unknown attempt was
        // not applied.
        if (unknownNow) return stop(GiveUpReason.outcomeUnknown);
        return stop(GiveUpReason.terminal);
    }

    if (isRetryableStatus(status))
    {
        if (a < cap && a < maxAttempts) return retryNow();
        return stop(GiveUpReason.exhausted);
    }
    return stop(GiveUpReason.terminal);
}

/// The retry decision for an initiating call (create, deploy, publish,
/// broadcast): a 429 / 503 gives up (`terminal`, or `outcomeUnknown` after
/// `sawUnknown`) unless `retryBackpressure`; otherwise `step` for an
/// ordinary call.
RetryDecision initiationStep(long attempt, long status, bool requestSent, long maxAttempts_,
    long baseMs, long maxDelayMs, bool sawUnknown = false, bool idempotent = false,
    bool retryUnknownOutcome = false, bool retryBackpressure = false)
{
    if (isBackpressureStatus(status) && !retryBackpressure)
    {
        RetryDecision d;
        d.action = RetryAction.giveUp;
        d.reason = sawUnknown ? GiveUpReason.outcomeUnknown : GiveUpReason.terminal;
        d.nextAttempt = clampInt(attempt, 1, maxAttempts);
        return d;
    }
    return step(CallClass.ordinary, attempt, status, requestSent, maxAttempts_, baseMs, maxDelayMs,
        RetryCommand.complete, false, sawUnknown, false, idempotent, retryUnknownOutcome);
}

// ─── 7. HTTP permit gate ────────────────────────────────────────────────────

enum GateSeverity
{
    healthy,
    soft,
    severe,
}

enum int maxGeneration = 1_000_000_000;

/// Epoch stamped on a permit. Cleared `counted` makes a second release a no-op.
struct PermitToken
{
    bool counted;
    int generation;
}

struct AcquirePermit
{
    bool acquired;
    PermitToken token;
}

enum long gateMsLast = 1_000_000_000;

/// Outcome window of the HTTP gate: judged once it holds `minRatioSamples`
/// outcomes; low-ratio when fewer than `lowRatioPercent` % were
/// backpressure; dropped after `windowIdleResetMs` without outcomes.
enum int windowCountLast = 1_000_000;
/// ditto
enum int minRatioSamples = 10;
/// ditto
enum int lowRatioPercent = 10;
/// ditto
enum long windowIdleResetMs = 10_000;

/// Modular distance on the wrapping gate clock (`0 .. gateMsLast`).
/// The adapter reduces its monotonic clock modulo `gateMsLast + 1`
/// before passing it in.
long elapsedMs(long now, long since)
{
    if (now >= since) return now - since;
    return now + (gateMsLast - since) + 1;
}

private int scaleDown(int permits, int num, int den)
{
    const raw = (cast(long) permits * num + den - 1) / den;
    if (raw < 1) return 1;
    if (raw > permits) return permits;
    return cast(int) raw;
}

private int scaleUp(int permits, int num, int den)
{
    const raw = (cast(long) permits * num + den - 1) / den;
    if (raw > maxSlots) return maxSlots;
    if (raw < permits) return permits;
    return cast(int) raw;
}

private int clampInFlight(int inFlight, int cap)
{
    return inFlight > cap ? cap : inFlight;
}

/// The HTTP permit gate. Jitter, sleep and the waiter queue stay in the
/// adapter. A caller releases the token `acquirePermit` returned; two counted
/// tokens of the same generation are interchangeable, a previous-generation
/// token only drains `carried`.
struct HttpGateState
{
pure nothrow @nogc:

    bool observeOnly;
    bool unlimited = true;
    int permitsMax = 16;
    int inFlight;
    int carried;
    int floor = 1;
    int bootstrap = 16;
    int softNum = 7;
    int softDen = 10;
    int severeNum = 1;
    int severeDen = 2;
    int growNum = 3;
    int growDen = 2;
    bool growEnabled = true;
    int severeThreshold = 3;
    int consecutive;
    GateSeverity severity = GateSeverity.healthy;
    long lastEventMs;
    long lastRecoverMs;
    long healthySinceMs;
    bool hasHealthySince;
    int recoveryInterval = 1_000;
    int recoveryStep = 1;
    int decayQuietMs = 2_000;
    int unlimitedAfterMs = 30_000;
    bool unlimitedImmediate;
    int windowBackpressure;
    int windowHealthy;
    long lastOutcomeMs;
    bool hasLastOutcome;
    int generation;

    /// Defaults match the JS balanced profile and the generated traces.
    static HttpGateState make(bool observeOnly = false)
    {
        HttpGateState g;
        g.observeOnly = observeOnly;
        g.unlimited = true;
        g.permitsMax = 16;
        g.floor = 1;
        g.bootstrap = 16;
        return g;
    }

    /// 0 while unlimited: there is no cap to report. Otherwise `permitsMax`.
    int reportedPermitsMax() const { return unlimited ? 0 : permitsMax; }

    /// Outstanding calls, both epochs. What a metric should show.
    int outstanding() const { return inFlight + carried; }

    AcquirePermit acquirePermit()
    {
        AcquirePermit r;
        r.token.generation = generation;
        if (observeOnly || unlimited)
        {
            if (inFlight + carried < maxSlots)
            {
                carried++;
                r.acquired = true;
                r.token.counted = true;
            }
        }
        else if (inFlight + carried < permitsMax)
        {
            inFlight++;
            r.acquired = true;
            r.token.counted = true;
        }
        return r;
    }

    void releasePermit(ref PermitToken token)
    {
        const live = token.counted;
        const gen = token.generation;
        token.counted = false;
        if (!live) return;
        if (unlimited || gen != generation)
        {
            if (carried > 0) carried--;
        }
        else if (inFlight > 0) inFlight--;
        else if (carried > 0) carried--;
    }

    // Count one outcome in the window. When either counter is full, halve
    // both first, so the ratio the window judges is preserved.
    private void countOutcome(bool isBp)
    {
        if (windowBackpressure == windowCountLast || windowHealthy == windowCountLast)
        {
            windowBackpressure /= 2;
            windowHealthy /= 2;
        }
        if (isBp) windowBackpressure++;
        else windowHealthy++;
    }

    private void clearHealthySince()
    {
        hasHealthySince = false;
        healthySinceMs = 0;
    }

    // Judge the window ending at this check. Resets it when sampled.
    private void judgeWindow(out bool sampled, out bool low)
    {
        const long bp = windowBackpressure;
        const long total = bp + windowHealthy;
        sampled = total >= minRatioSamples;
        if (sampled)
        {
            windowBackpressure = 0;
            windowHealthy = 0;
        }
        low = sampled && bp * 100 < total * lowRatioPercent;
    }

    // Stamp an outcome; drop a carried window after an idle gap.
    private void beginOutcome(long nowMs)
    {
        if (hasLastOutcome && elapsedMs(nowMs, lastOutcomeMs) > windowIdleResetMs)
        {
            // Unjudged pressure must not keep a sustained-health clock alive.
            if (windowBackpressure > 0) clearHealthySince();
            windowBackpressure = 0;
            windowHealthy = 0;
        }
        lastOutcomeMs = nowMs;
        hasLastOutcome = true;
    }

    // While unlimited with a sustained-health clock, lone signals are
    // tolerated. Once per recoveryInterval, a sampled window that is not
    // low-ratio clears the clock, so the next signal boots a cap.
    private void judgeUnlimitedWindow(long nowMs)
    {
        if (observeOnly || !unlimited || !hasHealthySince) return;
        if (elapsedMs(nowMs, lastRecoverMs) < recoveryInterval) return;
        lastRecoverMs = nowMs;
        bool sampled, low;
        judgeWindow(sampled, low);
        if (sampled && !low) clearHealthySince();
    }

    private int grownLow() const
    {
        int grown = permitsMax <= maxSlots - recoveryStep ? permitsMax + recoveryStep : maxSlots;
        if (growEnabled)
        {
            const up = scaleUp(permitsMax, growNum, growDen);
            if (up > grown) grown = up;
        }
        return grown;
    }

    void onHttpBackpressure(long nowMs)
    {
        // A signal after a long silence while unlimited is a fresh episode,
        // not part of a trickle: expire the stale sustained-health clock.
        if (unlimited && hasHealthySince && elapsedMs(nowMs, lastEventMs) >= unlimitedAfterMs)
            clearHealthySince();
        beginOutcome(nowMs);
        lastEventMs = nowMs;
        if (consecutive < int.max) consecutive++;
        countOutcome(true);
        judgeUnlimitedWindow(nowMs);

        // Back-to-back signals, or one already severe, interrupt the
        // sustained-health clock.
        if (consecutive > 1 || consecutive >= severeThreshold) clearHealthySince();

        if (!observeOnly && unlimited && !hasHealthySince)
        {
            permitsMax = bootstrap;
            unlimited = false;
            if (generation < maxGeneration) generation++;
            // The window measures this capped period only.
            windowBackpressure = 0;
            windowHealthy = 0;
        }

        int next;
        if (consecutive >= severeThreshold)
        {
            severity = GateSeverity.severe;
            if (observeOnly || unlimited) return;
            next = scaleDown(permitsMax, severeNum, severeDen);
        }
        else
        {
            // A trickle signal while the sustained-health clock runs is
            // judged by the window ratio: no soft, no shrink.
            if (severity == GateSeverity.healthy && !hasHealthySince) severity = GateSeverity.soft;
            if (observeOnly || unlimited || severity == GateSeverity.healthy || hasHealthySince) return;
            next = scaleDown(permitsMax, softNum, softDen);
        }

        if (next < floor) next = floor;
        if (next < permitsMax)
        {
            const kept = clampInFlight(inFlight, next);
            const surplus = inFlight - kept;
            inFlight = kept;
            carried += surplus;
            permitsMax = next;
        }
    }

    void onHttpHealthy(long nowMs)
    {
        beginOutcome(nowMs);
        // A success breaks the run: consecutive counts back-to-back signals.
        consecutive = 0;
        // The window measures capped periods only (and the unlimited
        // tolerance stretch, so its window can be judged).
        if (!unlimited || hasHealthySince) countOutcome(false);
        judgeUnlimitedWindow(nowMs);
        maybeRecover(nowMs);
    }

    private void maybeRecover(long nowMs)
    {
        if (observeOnly || unlimited) return;
        if (elapsedMs(nowMs, lastRecoverMs) < recoveryInterval) return;
        lastRecoverMs = nowMs;

        bool sampled, low;
        judgeWindow(sampled, low);

        // A sampled window that is not low-ratio is sustained pressure:
        // stop the clock and resume throttling.
        const worsening = sampled && !low;
        if (worsening)
        {
            clearHealthySince();
            if (severity == GateSeverity.healthy) severity = GateSeverity.soft;
        }

        // Quiet only counts while no unjudged signal is carried over.
        const quiet = elapsedMs(nowMs, lastEventMs) > decayQuietMs && windowBackpressure == 0;
        if ((quiet || low) && !worsening)
        {
            if (severity == GateSeverity.severe) severity = GateSeverity.soft;
            else if (severity == GateSeverity.soft) severity = GateSeverity.healthy;
            if (severity == GateSeverity.healthy)
            {
                consecutive = 0;
                // A running clock keeps its timestamp.
                if (!hasHealthySince)
                {
                    hasHealthySince = true;
                    healthySinceMs = nowMs;
                }
            }
        }

        if (severity == GateSeverity.healthy)
        {
            // Pending unjudged signals: hold until the window is judged.
            if (windowBackpressure > 0) return;
            if (hasHealthySince && generation <= maxGeneration - 2
                && (unlimitedImmediate || elapsedMs(nowMs, healthySinceMs) >= unlimitedAfterMs))
            {
                carried += inFlight;
                inFlight = 0;
                generation++;
                unlimited = true;
                windowBackpressure = 0;
                windowHealthy = 0;
                return;
            }
            // A low-ratio window grows by at least recoveryStep; quiet-only
            // recovery stays multiplier-only.
            if (low) permitsMax = grownLow();
            else if (growEnabled) permitsMax = scaleUp(permitsMax, growNum, growDen);
            return;
        }

        if (low)
        {
            // Mostly-successful window: grow past the bootstrap cap.
            permitsMax = grownLow();
            return;
        }

        // Additive recovery while not yet healthy, up to bootstrap.
        if (permitsMax < bootstrap)
        {
            int grown = permitsMax <= maxSlots - recoveryStep ? permitsMax + recoveryStep : maxSlots;
            if (grown > bootstrap) grown = bootstrap;
            permitsMax = grown;
        }
    }
}

/// Whether the gate is capped at its floor.
bool atFloor(const ref HttpGateState g)
{
    return !g.unlimited && g.permitsMax == g.floor;
}

/// Default base and cap of `gateFloorBackoff`.
enum int floorBackoffBaseMs = 25;
/// ditto
enum int floorBackoffCapMs = 2_000;

/// A delay window `[minMs, maxMs]` (equal jitter).
struct FloorBackoff
{
    int minMs;
    int maxMs;
}

/// `D - D / 2`: the lower bound of an equal-jitter window ending at `d`.
long jitterMin(long d) { return d - d / 2; }

/// The pause before the next activation while the gate is at its floor and
/// still seeing back-to-back backpressure: `retryDelayMs(consecutive)` with
/// equal jitter. `[0, 0]` otherwise.
FloorBackoff gateFloorBackoff(const ref HttpGateState g, long baseMs = floorBackoffBaseMs,
    long capMs = floorBackoffCapMs)
{
    if (atFloor(g) && g.consecutive > 0)
    {
        const d = retryDelayMs(g.consecutive < maxAttempts ? g.consecutive : maxAttempts, baseMs, capMs);
        return FloorBackoff(cast(int) jitterMin(d), d);
    }
    return FloorBackoff(0, 0);
}

// ─── 10. Poll pacing ────────────────────────────────────────────────────────

/// Bounds of the poll machine's millisecond fields.
enum int pollMsLast = 600_000;
/// ditto
enum int errorStreakLast = 100;

/// An activation failure: `auth` (401, 403) holds at the poll interval,
/// `transient` grows the error backoff.
enum ActivateErrorClass
{
    transient,
    auth,
}

/// ditto
ActivateErrorClass classifyActivateError(long status)
{
    return status == 401 || status == 403 ? ActivateErrorClass.auth : ActivateErrorClass.transient;
}

enum PollEvent
{
    activateOk,
    activateError,
    tick,
}

enum PollPacing
{
    immediate,
    empty,
    error,
    authHold,
}

struct PollOutput
{
    int minMs;
    int maxMs;
    PollPacing pacing = PollPacing.immediate;
    bool ready = true;
}

/// When the next activation may be sent. A full batch re-polls at once, an
/// empty one waits the poll interval, a transient error doubles the backoff
/// from `errorBaseMs` up to `errorCapMs` (floored at the poll interval), an
/// auth error holds at the poll interval. `tick` asks whether `elapsedMs`
/// since the last result is enough.
struct PollState
{
pure nothrow @nogc:

    int errorBaseMs = activationBackoffBaseMs;
    int errorCapMs = activationBackoffCapMs;
    int pollIntervalMs;
    int streak;
    int backoffMs;
    PollPacing pacing = PollPacing.immediate;
    int waitMinMs;
    int waitMaxMs;

    static PollState make(long pollIntervalMs = 0, long errorBaseMs = activationBackoffBaseMs,
        long errorCapMs = activationBackoffCapMs)
    {
        PollState p;
        p.errorCapMs = clampInt(errorCapMs, 1, pollMsLast);
        p.errorBaseMs = clampInt(errorBaseMs, 1, p.errorCapMs);
        // The poll interval is the worker's configured floor: honoured above
        // pollMsLast, as activationErrorBackoff honours it (a 15-minute
        // floor must not shrink to 10 minutes).
        p.pollIntervalMs = clampInt(pollIntervalMs, 0, int.max);
        return p;
    }

    PollOutput step(PollEvent event, long nJobs = 0, ActivateErrorClass class_ = ActivateErrorClass.transient,
        long elapsed = 0)
    {
        const floor_ = pollIntervalMs;
        final switch (event)
        {
        case PollEvent.tick:
            return PollOutput(waitMinMs, waitMaxMs, pacing, elapsed >= waitMinMs);
        case PollEvent.activateOk:
            streak = 0;
            backoffMs = 0;
            if (nJobs == 0)
            {
                pacing = PollPacing.empty;
                waitMinMs = floor_;
                waitMaxMs = floor_;
            }
            else
            {
                // The poll interval paces empty polls only, never a full batch.
                pacing = PollPacing.immediate;
                waitMinMs = 0;
                waitMaxMs = 0;
            }
            break;
        case PollEvent.activateError:
            if (class_ == ActivateErrorClass.auth)
            {
                pacing = PollPacing.authHold;
                waitMinMs = floor_;
                waitMaxMs = floor_;
            }
            else
            {
                int next;
                if (streak == 0) next = errorBaseMs;
                else if (backoffMs > errorCapMs / 2) next = errorCapMs;
                else next = 2 * backoffMs;
                if (streak < errorStreakLast) streak++;
                backoffMs = next;
                pacing = PollPacing.error;
                const lo = cast(int) jitterMin(next);
                waitMinMs = lo < floor_ ? floor_ : lo;
                waitMaxMs = next < floor_ ? floor_ : next;
            }
            break;
        }
        return PollOutput(waitMinMs, waitMaxMs, pacing, waitMinMs == 0);
    }
}

/// Whether the worker should poll again: not stopped, and at least the
/// activation floor of slots free.
bool shouldRepoll(const ref WorkerSlotState s)
{
    return !s.stopped && s.freeSlots >= activationFloor(s.capacity);
}

// ─── 11. Client-scoped auth backoff ─────────────────────────────────────────

/// Default base and cap of the auth rejection backoff.
enum int authBaseMs = 2_000;
/// ditto
enum int authCapMs = 60_000;

enum AuthEvent
{
    rejected,
    requestOk,
    transientError,
    probe,
    tick,
}

struct AuthOutput
{
    bool probeAllowed = true;
    bool logRejected;
    bool logRecovered;
    bool logReminder;
    long waitMs;
}

/// One backoff for the whole client after a 401 / 403: the window doubles
/// from `baseMs` to `capMs` per rejection, one probe is let through per
/// window, a success clears it. Logs once on entry and on recovery, and
/// every `reminderMs` (0: never) while rejected, on `tick`.
struct AuthBackoffState
{
pure nothrow @nogc:

    int baseMs = authBaseMs;
    int capMs = authCapMs;
    int reminderMs;
    bool isRejected;
    int streak;
    int windowMs;
    long windowStartMs;
    bool probeTaken;
    long lastLogMs;

    static AuthBackoffState make(long baseMs = authBaseMs, long capMs = authCapMs, long reminderMs = 0)
    {
        AuthBackoffState a;
        a.capMs = clampInt(capMs, 1, pollMsLast);
        a.baseMs = clampInt(baseMs, 1, a.capMs);
        a.reminderMs = clampInt(reminderMs, 0, pollMsLast);
        return a;
    }

    /// Whether a request may go out at `nowMs`.
    bool windowOpen(long nowMs) const
    {
        return !isRejected || !probeTaken || elapsedMs(nowMs, windowStartMs) >= windowMs;
    }

    AuthOutput step(AuthEvent event, long nowMs)
    {
        const was = isRejected;
        AuthOutput o;
        final switch (event)
        {
        case AuthEvent.rejected:
            if (!isRejected)
            {
                isRejected = true;
                streak = 1;
                windowMs = baseMs;
                lastLogMs = nowMs;
            }
            else
            {
                windowMs = windowMs > capMs / 2 ? capMs : 2 * windowMs;
                if (streak < errorStreakLast) streak++;
            }
            windowStartMs = nowMs;
            probeTaken = true;
            break;
        case AuthEvent.requestOk:
            isRejected = false;
            streak = 0;
            windowMs = 0;
            windowStartMs = 0;
            probeTaken = false;
            if (was) lastLogMs = nowMs;
            break;
        case AuthEvent.transientError:
            break;
        case AuthEvent.probe:
            if (isRejected)
            {
                if (!probeTaken || elapsedMs(nowMs, windowStartMs) >= windowMs)
                {
                    windowStartMs = nowMs;
                    probeTaken = true;
                }
                else o.probeAllowed = false;
            }
            break;
        case AuthEvent.tick:
            if (isRejected && reminderMs > 0 && elapsedMs(nowMs, lastLogMs) >= reminderMs)
            {
                lastLogMs = nowMs;
                o.logReminder = true;
            }
            break;
        }
        if (event != AuthEvent.probe) o.probeAllowed = !isRejected;
        o.logRejected = isRejected && !was;
        o.logRecovered = was && !isRejected;
        if (isRejected)
        {
            const e = elapsedMs(nowMs, windowStartMs);
            o.waitMs = e >= windowMs ? 0 : windowMs - e;
        }
        return o;
    }
}

// ─── 12. Call-class routing and the initiation limiter ─────────────────────

/// Which calls feed the HTTP gate: activations do; initiating calls report
/// backpressure to their caller; everything else is exempt.
enum SignalClass
{
    activation,
    initiation,
    exempt,
}

/// Where a call's backpressure signal goes.
enum SignalRoute
{
    toHttpGate,
    toCaller,
    nowhere,
}

/// ditto
SignalRoute routeOf(SignalClass class_)
{
    final switch (class_)
    {
    case SignalClass.activation: return SignalRoute.toHttpGate;
    case SignalClass.initiation: return SignalRoute.toCaller;
    case SignalClass.exempt: return SignalRoute.nowhere;
    }
}

/// Feed one outcome to the gate if `class_` is `activation`: a 2xx is
/// healthy, a 429 / 503 is backpressure, anything else is ignored.
void routeOutcome(ref HttpGateState g, SignalClass class_, long status, long nowMs)
{
    if (class_ != SignalClass.activation) return;
    if (status >= 200 && status <= 299) g.onHttpHealthy(nowMs);
    else if (isBackpressureStatus(status)) g.onHttpBackpressure(nowMs);
}

enum InitiationOverflow
{
    failFast,
    block,
}

enum InitiationAdmission
{
    admitted,
    wait,
    rejected,
}

enum int defaultInitiationCap = 256;

/// An optional cap on concurrent initiating calls. Disabled by default
/// (every call admitted). When full, `failFast` rejects and `block` waits
/// up to `maxWaitMs`, never admitting after the deadline.
struct InitiationLimiterState
{
pure nothrow @nogc:

    bool enabled;
    int cap = defaultInitiationCap;
    InitiationOverflow overflow = InitiationOverflow.failFast;
    int maxWaitMs;
    int inFlight;

    static InitiationLimiterState make()
    {
        return InitiationLimiterState.init;
    }

    static InitiationLimiterState make(long cap, InitiationOverflow overflow, long maxWaitMs)
    {
        InitiationLimiterState l;
        l.enabled = true;
        l.cap = clampInt(cap, 1, maxSlots);
        l.overflow = overflow;
        l.maxWaitMs = clampInt(maxWaitMs, 0, pollMsLast);
        return l;
    }

    /// `waitedMs`: how long this call has waited so far (0 on its first try).
    InitiationAdmission acquire(long waitedMs)
    {
        if (!enabled) return InitiationAdmission.admitted;
        // The block deadline expired while waiting: never admit late.
        if (overflow == InitiationOverflow.block && waitedMs > 0 && waitedMs >= maxWaitMs)
            return InitiationAdmission.rejected;
        if (inFlight < cap)
        {
            inFlight++;
            return InitiationAdmission.admitted;
        }
        if (overflow == InitiationOverflow.block && waitedMs < maxWaitMs) return InitiationAdmission.wait;
        return InitiationAdmission.rejected;
    }

    void release()
    {
        if (inFlight > 0) inFlight--;
    }
}

// ─── 8. Handler settlement ──────────────────────────────────────────────────

/// How the user handler ended, as the adapter classifies it.
enum HandlerOutcome
{
    /// The handler returned a settlement kind.
    returned,
    /// The handler raised, and not a job-command error for this job.
    raised,
    /// The handler raised a job-command error for this same job.
    commandError,
}

/// The settlement a handler returned.
enum SettlementKind
{
    complete,
    leave,
    fail,
    throwError,
}

/// The command the harness sends after the handler.
enum HandlerCommand
{
    none,
    complete,
    fail,
    throwError,
}

enum HandlerReason
{
    apply,
    leave,
    skipLedger,
    commandError,
}

struct HandlerDecision
{
    HandlerCommand command = HandlerCommand.none;
    /// `fail`'s retries; 0 for any other command.
    int retries;
    HandlerReason reason = HandlerReason.apply;
    /// With `skipLedger`: the command that was not sent.
    HandlerCommand suppressed = HandlerCommand.none;
}

private int failRetries(long asked, long jobRetries)
{
    if (asked >= 0) return clampInt(asked, 0, int.max);
    return jobRetries > 0 ? clampInt(jobRetries - 1, 0, int.max) : 0;
}

/// One command, or none, after the user handler returns or raises.
///
/// A raise is `fail` with `max(0, jobRetries - 1)`, never `throw`. A
/// returned `fail` uses `askedRetries` when it is `>= 0`, otherwise the
/// same decrement. A returned `throw` carries no retry count.
/// `ledgerTerminal` (a terminal command was recorded, or its outcome is
/// unknown) suppresses the command (`skipLedger`, `suppressed` names it)
/// except a returned `leave`, which sends nothing anyway. A
/// `commandError` for this job sends nothing.
HandlerDecision decideHandler(HandlerOutcome outcome, SettlementKind kind = SettlementKind.complete,
    bool ledgerTerminal = false, long jobRetries = 1, long askedRetries = -1)
{
    HandlerDecision d;
    const jr = jobRetries < 0 ? 0 : jobRetries;
    if (ledgerTerminal && !(outcome == HandlerOutcome.returned && kind == SettlementKind.leave))
    {
        d.reason = HandlerReason.skipLedger;
        if (outcome != HandlerOutcome.returned) d.suppressed = HandlerCommand.fail;
        else final switch (kind)
        {
        case SettlementKind.complete: d.suppressed = HandlerCommand.complete; break;
        case SettlementKind.leave: d.suppressed = HandlerCommand.fail; break;
        case SettlementKind.fail: d.suppressed = HandlerCommand.fail; break;
        case SettlementKind.throwError: d.suppressed = HandlerCommand.throwError; break;
        }
        return d;
    }
    final switch (outcome)
    {
    case HandlerOutcome.commandError:
        d.reason = HandlerReason.commandError;
        return d;
    case HandlerOutcome.raised:
        d.command = HandlerCommand.fail;
        d.retries = failRetries(-1, jr);
        return d;
    case HandlerOutcome.returned:
        final switch (kind)
        {
        case SettlementKind.complete: d.command = HandlerCommand.complete; break;
        case SettlementKind.leave: d.reason = HandlerReason.leave; break;
        case SettlementKind.throwError: d.command = HandlerCommand.throwError; break;
        case SettlementKind.fail:
            d.command = HandlerCommand.fail;
            d.retries = failRetries(askedRetries, jr);
            break;
        }
        return d;
    }
}

// ─── 9. Command settlement (REST + Falcon) ──────────────────────────────────

/// `pending -> sent -> confirmed | rejected | unknown`; the last three are
/// final and absorbing.
enum SettlePhase
{
    pending,
    sent,
    confirmed,
    rejected,
    unknown,
}

enum SettleTransport
{
    rest,
    falcon,
}

/// What the adapter observed. REST: 2xx is `ackOk`; 404, 409 and other
/// terminal 4xx are `ackRejected`; 429/503 are `ackNotApplied`; a failure
/// before the write is `errorBeforeSend`; a timeout, 504 or a drop after
/// the write is `errorAfterSend`; giving up before any write is `abandon`.
enum SettleEvent
{
    send,
    ackOk,
    ackRejected,
    ackNotApplied,
    errorBeforeSend,
    errorAfterSend,
    duplicateAck,
    ackForUnknownCommand,
    fallbackToRest,
    abandon,
    tick,
}

struct SettleOutput
{
    /// Entering a final state: free the job's activation slot (exactly once).
    bool releaseSlot;
    /// Entering `confirmed`: count the job's command as done.
    bool countCompleted;
    /// The event changed nothing.
    bool ignored;
}

/// One job command (complete / fail / throw) from send to its outcome.
struct CommandSettle
{
pure nothrow @nogc:

    SettlePhase phase = SettlePhase.pending;
    SettleTransport transport = SettleTransport.rest;
    bool attempted;
    bool released;
    bool completed;
    int ackTimeoutMs = 30_000;

    /// A pending command. `ackTimeoutMs` is clamped to `1 .. int.max`.
    static CommandSettle make(SettleTransport transport, long ackTimeoutMs = 30_000)
    {
        CommandSettle c;
        c.transport = transport;
        c.ackTimeoutMs = clampInt(ackTimeoutMs, 1, int.max);
        return c;
    }

    bool isFinal() const { return phase >= SettlePhase.confirmed; }
    bool countsAsCompleted() const { return phase == SettlePhase.confirmed; }
    bool mayReleaseSlot() const { return isFinal; }
    bool maySend() const { return phase == SettlePhase.pending; }
    bool mayRetry() const { return phase == SettlePhase.pending && attempted; }

    /// One event. `elapsedMs` (time since `send`) is read by `tick` only.
    SettleOutput step(SettleEvent event, long elapsedMs = 0)
    {
        SettleOutput o;
        o.ignored = true;
        if (isFinal) return o;

        void finish(SettlePhase p)
        {
            phase = p;
            released = true;
            completed = p == SettlePhase.confirmed;
            o.releaseSlot = true;
            o.countCompleted = completed;
            o.ignored = false;
        }

        final switch (event)
        {
        case SettleEvent.send:
            if (phase == SettlePhase.pending)
            {
                phase = SettlePhase.sent;
                o.ignored = false;
            }
            break;
        case SettleEvent.ackOk:
            if (phase == SettlePhase.sent) finish(SettlePhase.confirmed);
            break;
        case SettleEvent.ackRejected:
            if (phase == SettlePhase.sent) finish(SettlePhase.rejected);
            break;
        case SettleEvent.ackNotApplied:
            if (phase == SettlePhase.sent)
            {
                phase = SettlePhase.pending;
                attempted = true;
                o.ignored = false;
            }
            break;
        case SettleEvent.errorBeforeSend:
            if (phase == SettlePhase.pending)
            {
                attempted = true;
                o.ignored = false;
            }
            break;
        case SettleEvent.errorAfterSend:
            if (phase == SettlePhase.sent) finish(SettlePhase.unknown);
            break;
        case SettleEvent.duplicateAck:
        case SettleEvent.ackForUnknownCommand:
            break;
        case SettleEvent.fallbackToRest:
            // The link dropped after the write: never resend.
            if (phase == SettlePhase.sent) finish(SettlePhase.unknown);
            else if (transport == SettleTransport.falcon)
            {
                transport = SettleTransport.rest;
                o.ignored = false;
            }
            break;
        case SettleEvent.abandon:
            if (phase == SettlePhase.pending) finish(SettlePhase.rejected);
            break;
        case SettleEvent.tick:
            if (phase == SettlePhase.sent && elapsedMs >= ackTimeoutMs) finish(SettlePhase.unknown);
            break;
        }
        return o;
    }

    /// `step` composed with the worker's slot accounting: the slot is
    /// released iff `releaseSlot`, by exactly one.
    SettleOutput stepAndRelease(ref WorkerSlotState slots, SettleEvent event, long elapsedMs = 0)
    {
        auto o = step(event, elapsedMs);
        if (o.releaseSlot) slots.releaseSlots(1);
        return o;
    }
}

// ─── Unit tests ─────────────────────────────────────────────────────────────

unittest // wakePoller fires only when a running worker leaves full
{
    auto s = WorkerSlotState.make(10);
    assert(s.reserveSlots(10) == 10);
    assert(s.releaseSlots(1)); // was full
    assert(!s.releaseSlots(1)); // already not full
    s.reserveSlots(10);
    s.markStopped();
    assert(!s.releaseSlots(10), "stopped worker must not wake the poller");
    assert(s.isDrained);
}

unittest // clamping keeps invariants
{
    auto s = WorkerSlotState.make(0);
    assert(s.capacity == 1);
    assert(s.reserveSlots(-5) == 0 && s.inFlight == 0);
    assert(retryDelayMs(1000, 50, 5000) == 5000);
    assert(retryDelayMs(1, 50, 5000) == 50);
    assert(retryDelayMs(3, 50, 5000) == 200);
    auto b = BackpressureState.make(10, 5, 0);
    assert(b.minLimit == 5 && b.maxLimit == 5 && b.recoveryWindow == 1);
}

unittest // leases and gating
{
    auto l = LeaseState.held;
    assert(maySettle(l) && settle(l) && l == LeaseState.settled);
    assert(!settle(l));
    auto n = LeaseState.lost;
    assert(!settle(n) && n == LeaseState.lost);
    assert(LeaseState.init == LeaseState.held);
    assert(!maySettle(LeaseState.none));
    assert(usesBackpressureGate(RpcKind.activate));
    assert(!usesBackpressureGate(RpcKind.complete));
    assert(!usesBackpressureGate(RpcKind.fail));
    assert(!usesBackpressureGate(RpcKind.throwError));
}

unittest // settle: the slot is released exactly once; unknown is never resent
{
    auto c = CommandSettle.make(SettleTransport.rest);
    assert(c.maySend && !c.mayRetry);
    assert(!c.step(SettleEvent.send).ignored);
    auto o = c.step(SettleEvent.errorAfterSend);
    assert(o.releaseSlot && !o.countCompleted && c.phase == SettlePhase.unknown);
    assert(!c.maySend && !c.mayRetry);
    o = c.step(SettleEvent.ackOk);
    assert(o.ignored && !o.releaseSlot && !o.countCompleted && !c.countsAsCompleted);
}

unittest // handler: a raise is a fail with retries - 1, never a throw
{
    auto d = decideHandler(HandlerOutcome.raised, SettlementKind.throwError, false, 3);
    assert(d.command == HandlerCommand.fail && d.retries == 2);
    d = decideHandler(HandlerOutcome.returned, SettlementKind.leave, true);
    assert(d.command == HandlerCommand.none && d.reason == HandlerReason.leave);
    assert(activationFloor(32) == 8 && activationFloor(3) == 1);
}

// ─── 16. Transport pool (transport.pool-overflow / capacity / reuse) ────────
//
// Port of `Transport_Pool_State` (orchestration-cluster-api-ada#108): what
// happens between "the kernel admitted this call" and "its bytes are on the
// wire". Wire capacity = connections x streams (streams = 1 for HTTP/1.1).
// Admitted in-flight never exceeds the cap, and the cap never exceeds wire
// capacity, so an admitted call never waits in the HTTP library's own queue.
// Over the cap a call is rejected at once (`failFast`) or waits in the kernel
// (`block`) until it has waited `maxWaitMs`. A new connection is opened only
// when every open stream is busy; a release keeps the connection (keep-alive)
// and a connection opened to replace a closed one counts as a reconnect.

enum int poolStreamsLast = 1_000;
enum int poolConnectionsLast = 10_000;
enum int reconnectCountLast = 1_000_000_000;

/// Connections x streams.
long wireCapacity(long connections, long streams)
{
    return connections * streams;
}

/// Connections needed to carry `cap` concurrent requests: ceil(cap / streams).
int poolSizeFor(long cap, long streams)
{
    const c = clampInt(cap, 1, maxSlots);
    const s = clampInt(streams, 1, poolStreamsLast);
    const q = c / s;
    return c % s == 0 ? q : q + 1;
}

/// How a pool is sized: from the admission cap (the default), or the cap is
/// bounded to a fixed pool.
enum PoolSizing
{
    fromCap,
    boundedToPool,
}

/// Wire timing of one call (same definition in every SDK).
struct CallTiming
{
    /// Admission until the request's bytes are on the wire.
    long queuedMs;
    /// Bytes on the wire until the response.
    long serverMs;
}

/// Split a call's wall time at the moment its bytes went on the wire. Out of
/// order inputs are clamped (sent into `[admitted, responded]`).
CallTiming splitTiming(long admittedAtMs, long sentAtMs, long respondedAtMs)
{
    if (respondedAtMs < admittedAtMs) respondedAtMs = admittedAtMs;
    if (sentAtMs < admittedAtMs) sentAtMs = admittedAtMs;
    if (sentAtMs > respondedAtMs) sentAtMs = respondedAtMs;
    return CallTiming(sentAtMs - admittedAtMs, respondedAtMs - sentAtMs);
}

/// What kind of call the transport pool rejected locally
/// (`Pool_Call_Kind`, transport.pool-rejected-command).
enum PoolCallKind
{
    /// A terminal job command (complete / fail / throw error).
    jobCommand,
    /// A user's ordinary request.
    ordinary,
}

/// What to do with a call the transport pool rejected locally, before it
/// was sent (`Pool_Rejection_Step`, transport.pool-rejected-command).
///
/// - `ordinary`: the rejection is final (`giveUp`, `terminal`).
/// - `jobCommand`: retry after `retryDelayMs(attempt, baseMs, maxDelayMs)`
///   while the retry would be sent before the lease deadline
///   (`nowMs + delay < deadlineMs`), else `giveUp`, `exhausted`.
///   `deadlineMs` 0 (unknown) gives up at once.
RetryDecision poolRejectionStep(PoolCallKind kind, long attempt, long nowMs, long deadlineMs,
    long baseMs, long maxDelayMs)
{
    const a = clampInt(attempt, 1, maxAttempts);
    if (kind == PoolCallKind.ordinary)
        return RetryDecision(RetryAction.giveUp, GiveUpReason.terminal, 0, a);
    const d = retryDelayMs(a, baseMs, maxDelayMs);
    if (deadlineMs > nowMs && d < deadlineMs - nowMs)
        return RetryDecision(RetryAction.retry, GiveUpReason.none, d, a < maxAttempts ? a + 1 : maxAttempts);
    return RetryDecision(RetryAction.giveUp, GiveUpReason.exhausted, 0, a);
}

unittest
{
    with (PoolCallKind)
    {
        assert(poolRejectionStep(ordinary, 1, 0, 1_000_000, 100, 2000)
            == RetryDecision(RetryAction.giveUp, GiveUpReason.terminal, 0, 1));
        assert(poolRejectionStep(jobCommand, 3, 300, 1000, 100, 2000)
            == RetryDecision(RetryAction.retry, GiveUpReason.none, 400, 4));
        assert(poolRejectionStep(jobCommand, 4, 700, 1000, 100, 2000)
            == RetryDecision(RetryAction.giveUp, GiveUpReason.exhausted, 0, 4));
        assert(poolRejectionStep(jobCommand, 1, 0, 0, 100, 2000).reason == GiveUpReason.exhausted);
    }
}

/// The answer to `TransportPoolState.acquire`.
struct PoolAcquire
{
    InitiationAdmission admission = InitiationAdmission.rejected;
    /// The adapter opens one more connection for this call (else reuses one).
    bool newConnection;
}

struct TransportPoolState
{
pure nothrow @nogc:

    int connections = 1;
    int streams = 1;
    int cap = 1;
    InitiationOverflow overflow = InitiationOverflow.failFast;
    int maxWaitMs;
    int inFlight;
    /// Open connections.
    int open;
    /// Connections closed and not yet replaced.
    int lost;
    /// Calls in flight whose connection closed: they hold an admission slot
    /// but no stream.
    int orphaned;
    int reconnects;

    /// A pool sized from the admission cap (`Make_Transport_Pool`).
    static TransportPoolState make(long cap, long streams, InitiationOverflow overflow, long maxWaitMs)
    {
        TransportPoolState p;
        p.cap = clampInt(cap, 1, maxSlots);
        p.streams = clampInt(streams, 1, poolStreamsLast);
        p.connections = poolSizeFor(p.cap, p.streams);
        p.overflow = overflow;
        p.maxWaitMs = clampInt(maxWaitMs, 0, pollMsLast);
        return p;
    }

    /// Admission bounded to a fixed pool (`Make_Bounded_Transport_Pool`):
    /// cap = min(cap, wire capacity).
    static TransportPoolState makeBounded(long connections, long streams, long cap,
        InitiationOverflow overflow, long maxWaitMs)
    {
        TransportPoolState p;
        p.connections = clampInt(connections, 1, poolConnectionsLast);
        p.streams = clampInt(streams, 1, poolStreamsLast);
        const wire = wireCapacity(p.connections, p.streams);
        const c = clampInt(cap, 1, maxSlots);
        p.cap = c < wire ? c : cast(int) wire;
        p.overflow = overflow;
        p.maxWaitMs = clampInt(maxWaitMs, 0, pollMsLast);
        return p;
    }

    long wire() const { return wireCapacity(connections, streams); }

    /// Calls in flight on connections that are still open.
    int liveInFlight() const { return inFlight - orphaned; }

    /// Free streams on the open connections.
    int idleStreams() const
    {
        const total = open * streams;
        return total > liveInFlight ? total - liveInFlight : 0;
    }

    /// Calls orphaned when one open connection closes (`Closed_Orphans`).
    int closedOrphans(long calls) const
    {
        const live = liveInFlight;
        const c = clampInt(calls, 0, int.max);
        int reported = c;
        if (streams < reported) reported = streams;
        if (live < reported) reported = live;
        const rest = (open - 1) * streams;
        const forced = live > rest ? live - rest : 0;
        return reported > forced ? reported : forced;
    }

    /// Ask to put one call on the wire (`Pool_Acquire`). `waitedMs`: how long
    /// it has already waited (0 on its first try).
    PoolAcquire acquire(long waitedMs)
    {
        PoolAcquire r;
        if (overflow == InitiationOverflow.block && waitedMs > 0 && waitedMs >= maxWaitMs)
            r.admission = InitiationAdmission.rejected;
        else if (inFlight < cap)
        {
            if (idleStreams == 0)
            {
                r.newConnection = true;
                open++;
                if (lost > 0)
                {
                    lost--;
                    if (reconnects < reconnectCountLast) reconnects++;
                }
            }
            inFlight++;
            r.admission = InitiationAdmission.admitted;
        }
        else if (overflow == InitiationOverflow.block && waitedMs < maxWaitMs)
            r.admission = InitiationAdmission.wait;
        else
            r.admission = InitiationAdmission.rejected;
        return r;
    }

    /// A call is done (`Pool_Release`); its connection stays open.
    /// `onClosedConnection`: its connection closed while it was in flight.
    void release(bool onClosedConnection = false)
    {
        if (onClosedConnection && orphaned > 0)
        {
            orphaned--;
            inFlight--;
        }
        else if (inFlight > 0)
        {
            inFlight--;
            if (orphaned > inFlight) orphaned = inFlight;
        }
    }

    /// An open connection closed (`Pool_Connection_Closed`) with `calls` in
    /// flight on it. No-op when none is open.
    void connectionClosed(long calls = 0)
    {
        if (open > 0)
        {
            orphaned += closedOrphans(calls);
            open--;
            lost++;
        }
    }
}

unittest // transport pool: sized from the cap, keep-alive, timing
{
    assert(poolSizeFor(5, 2) == 3 && poolSizeFor(4, 2) == 2 && poolSizeFor(3, 1) == 3);
    auto p = TransportPoolState.make(2, 1, InitiationOverflow.failFast, 0);
    assert(p.acquire(0) == PoolAcquire(InitiationAdmission.admitted, true));
    p.release();
    assert(p.acquire(0) == PoolAcquire(InitiationAdmission.admitted, false) && p.open == 1);
    assert(splitTiming(2000, 2007, 2057) == CallTiming(7, 50));
    auto b = TransportPoolState.makeBounded(2, 1, 100, InitiationOverflow.block, 50);
    assert(b.cap == 2);
}
