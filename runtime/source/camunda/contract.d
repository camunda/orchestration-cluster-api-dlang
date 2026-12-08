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
/// - `BackpressureState`: AIMD limit, lowered by ~10% on 429/503, raised
///   by `ceil(maxLimit / 4)` every `recoveryWindow` healthy outcomes, kept
///   in `[minLimit, maxLimit]`; `activationFloor` is its worker floor.
/// - `isRetryableStatus`, `isBackpressureStatus`, `retryDelayMs`:
///   overflow-free exponential backoff in `[baseMs, maxDelayMs]`.
/// - `LeaseState`: a job may be settled only while its lease is held.
/// - `usesBackpressureGate`: only activation is gated; complete, fail and
///   throw drain the broker and never wait on the gate (see
///   https://github.com/camunda/orchestration-cluster-api-dlang/issues/50).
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

    int minLimit = 8;
    int maxLimit = 32;
    int currentLimit = 32;
    int healthyStreak;
    int recoveryWindow = 16;
    /// LEGACY: backpressure is observed but never lowers the limit.
    bool observeOnly;

    /// Starts at `maxLimit`. Arguments are clamped to their ranges and
    /// `minLimit` to at most `maxLimit`.
    static BackpressureState make(long minLimit = 8, long maxLimit = 32, long recoveryWindow = 16,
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

    /// A 429/503: lower the limit by ~10% (rounded to nearest, at least one
    /// slot, not below `minLimit`). The healthy streak is kept: Camunda 8
    /// sends 429/503 as a routine flow signal, so only sustained
    /// backpressure drives the limit down (see
    /// https://github.com/camunda/orchestration-cluster-api-ada/issues/32).
    void onBackpressure()
    {
        if (observeOnly) return;
        const tenth = (currentLimit * 9 + 5) / 10;
        const reduced = tenth < currentLimit - 1 ? tenth : currentLimit - 1;
        currentLimit = reduced < minLimit ? minLimit : reduced;
    }

    /// A healthy outcome: every `recoveryWindow`-th raises the limit by
    /// `ceil(maxLimit / 4)` (up to `maxLimit`).
    void onHealthy()
    {
        if (healthyStreak + 1 >= recoveryWindow)
        {
            healthyStreak = 0;
            const step = (maxLimit + 3) / 4;
            currentLimit = currentLimit + step >= maxLimit ? maxLimit : currentLimit + step;
        }
        else healthyStreak++;
    }
}

/// The activation AIMD floor for a worker of `capacity` slots:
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

// ─── 4. Job lease ───────────────────────────────────────────────────────────

enum LeaseState
{
    /// The job was activated without a lease.
    none,
    /// The worker holds the lease: the job may be settled.
    held,
    /// The lease ran out or was revoked.
    lost,
    /// The job was completed, failed or errored.
    settled,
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
/// Ordinary calls retry status 0, 429, 502, 503, 504 until `maxAttempts`.
/// `requestSent`, `command`, `fenced`, `sawUnknown` and `withinCutoff` are
/// ignored for that class.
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
    bool fenced = false, bool sawUnknown = false, bool withinCutoff = false)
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

    if (isRetryableStatus(status))
    {
        if (a < cap && a < maxAttempts) return retryNow();
        return stop(GiveUpReason.exhausted);
    }
    return stop(GiveUpReason.terminal);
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

    void onHttpBackpressure(long nowMs)
    {
        lastEventMs = nowMs;
        hasHealthySince = false;
        healthySinceMs = 0;
        if (consecutive < int.max) consecutive++;

        if (observeOnly)
        {
            if (consecutive >= severeThreshold) severity = GateSeverity.severe;
            else if (severity == GateSeverity.healthy) severity = GateSeverity.soft;
            return;
        }

        if (unlimited)
        {
            permitsMax = bootstrap;
            unlimited = false;
            if (generation < maxGeneration) generation++;
        }

        int next;
        if (consecutive >= severeThreshold)
        {
            severity = GateSeverity.severe;
            next = scaleDown(permitsMax, severeNum, severeDen);
        }
        else if (severity == GateSeverity.healthy)
        {
            severity = GateSeverity.soft;
            next = scaleDown(permitsMax, softNum, softDen);
        }
        else next = scaleDown(permitsMax, softNum, softDen);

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
        if (observeOnly || unlimited) return;
        if (elapsedMs(nowMs, lastRecoverMs) < recoveryInterval) return;
        lastRecoverMs = nowMs;

        const quiet = elapsedMs(nowMs, lastEventMs) > decayQuietMs;
        if (quiet)
        {
            if (severity == GateSeverity.severe) severity = GateSeverity.soft;
            else if (severity == GateSeverity.soft)
            {
                severity = GateSeverity.healthy;
                hasHealthySince = true;
                healthySinceMs = nowMs;
                consecutive = 0;
            }
        }

        if (severity != GateSeverity.healthy)
        {
            if (permitsMax < bootstrap)
            {
                int grown = permitsMax <= maxSlots - recoveryStep
                    ? permitsMax + recoveryStep : maxSlots;
                if (grown > bootstrap) grown = bootstrap;
                permitsMax = grown;
            }
        }
        else
        {
            if (hasHealthySince
                && (unlimitedImmediate || elapsedMs(nowMs, healthySinceMs) >= unlimitedAfterMs))
            {
                carried += inFlight;
                inFlight = 0;
                unlimited = true;
                if (generation < maxGeneration) generation++;
                return;
            }
            if (growEnabled) permitsMax = scaleUp(permitsMax, growNum, growDen);
        }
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
    assert(!maySettle(LeaseState.none));
    assert(usesBackpressureGate(RpcKind.activate));
    assert(!usesBackpressureGate(RpcKind.complete));
    assert(!usesBackpressureGate(RpcKind.fail));
    assert(!usesBackpressureGate(RpcKind.throwError));
}

unittest // activation floor and observe-only (issue 133)
{
    assert(activationFloor(32) == 8 && activationFloor(3) == 1 && activationFloor(0) == 1);
    auto b = BackpressureState.make(activationFloor(32), 32, 16);
    foreach (_; 0 .. 100) b.onBackpressure();
    assert(b.currentLimit == 8);
    auto l = BackpressureState.make(8, 32, 16, true);
    foreach (_; 0 .. 100) l.onBackpressure();
    assert(l.currentLimit == 32);
}
