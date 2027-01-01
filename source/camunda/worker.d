/// Job workers: activate jobs of a given type, run a handler on a pool of
/// threads, apply each result.
///
/// The model (as in the other Camunda SDKs): `maxJobsActive` caps the jobs
/// the worker holds at once; whenever enough capacity frees up the worker
/// activates more, sized to the free capacity.
///
/// Engine I/O and user code are separate. The thread that calls `run` is
/// the dispatcher: it sends the activation long poll and every
/// complete/fail/error call through the client's I/O thread (one libcurl
/// multi loop over a small keep-alive connection pool, see
/// `camunda.http.HttpEngine`) and never blocks on one. Handler threads only
/// run the handler: each gets an already parsed job and hands its
/// `JobAction` back to the dispatcher. So the engine connections and file
/// descriptors a worker uses do not grow with `handlerThreads`
/// (camunda/orchestration-cluster-api-dlang#54).
///
/// The handler pool is elastic: it starts with `coreHandlerThreads`
/// threads, adds one whenever a job is dispatched and none is free, and
/// retires the extra ones after `threadIdleTimeoutMs` without the pool
/// being fully busy.
module camunda.worker;

@safe:

import camunda.client : CamundaClient;
import camunda.clock : Clock;
import camunda.config : JobCommandRetryConfig, LogLevel, UnfencedJobCommandRetry, WorkerDefaults;
import camunda.errors;
import camunda.generated;
import camunda.http : HttpResult, HttpSink, sendDeadlineEnforceable;
import camunda.transport : JobCommandStats, RetryCancellation;
import camunda.jsonx;
import camunda.retry : JobCommandKind, closingReason, unknownOutcomeMessage;
import camunda.contract : CommandSettle, HandlerCommand, HandlerDecision, HandlerOutcome, HandlerReason,
    SettlementKind, SettleTransport, decideHandler;
import camunda.safeio : Chan, Isolated, JoinHandle, ThreadSafe, assumeIsolated, isSendable, spawn;
import std.json;

/// Configuration for a `JobWorker`. A zero or null field is unset: the
/// worker takes it from the client's `CAMUNDA_WORKER_*` defaults (see
/// `WorkerDefaults`), so explicit settings always win over the environment.
struct JobWorkerConfig
{
    string jobType;
    /// Most jobs held at once (activated and not yet completed, failed or
    /// left). Each activation asks for the free capacity. Default 32
    /// (`CAMUNDA_WORKER_MAX_CONCURRENT_JOBS`).
    int maxJobsActive;
    /// Most threads running the handler; 0 means four per CPU core, at
    /// most `maxJobsActive`. Handler threads only run user code, so this
    /// sets how many handlers run at once, not how many connections the
    /// worker opens.
    int handlerThreads;
    /// Handler threads kept even when idle; 0 means `min(2, effectiveThreads)`.
    int coreHandlerThreads;
    /// Retire handler threads above the core once the pool has not been
    /// fully busy for this long. 0 means 30 s.
    long threadIdleTimeoutMs;
    /// Job lease duration. Default 60 s (`CAMUNDA_WORKER_TIMEOUT`).
    long jobTimeoutMs;
    /// Long-poll timeout of an activation request. Default 10 s
    /// (`CAMUNDA_WORKER_REQUEST_TIMEOUT`).
    long requestTimeoutMs;
    /// Pause after an activation that returned no jobs (for servers that
    /// answer at once rather than long-polling).
    long pollIntervalMs = 100;
    /// How long `run` waits, once stopping, for the jobs it holds to be
    /// settled. Each job still held then is reported once: a command sent
    /// without an answer yet in `WorkerStats.outcomeUnknown`, a command
    /// waiting for a retry in `WorkerStats.actionFailures`, and a job still
    /// with (or queued for) a handler in `WorkerStats.unaccounted`. `run`
    /// returns without waiting for their handler threads. An
    /// activation request still in flight then is not waited for either and
    /// is counted in `WorkerStats.abandonedActivations`: jobs it activates
    /// stay locked on the engine until `jobTimeoutMs`. 0 means 30 s.
    long shutdownTimeoutMs;
    /// Default "d-sdk-worker" (`CAMUNDA_WORKER_NAME`).
    string workerName;
    string[] fetchVariables;
    /// Tenants to activate jobs for. Empty: `CAMUNDA_TENANT_IDS`, then the
    /// default tenant. Not sent when `tenantFilter` is `ASSIGNED`.
    string[] tenantIds;
    long startupJitterMaxSeconds;
    /// Activate jobs with a job lease (`withLease`): each job then carries
    /// a job lease token, and its complete / fail / throw-error commands are
    /// fenced by it (see README "Retries for job commands"). Default off.
    bool withLease;
    // Fields added after v11.0.0 go below, at the end.
    /// Overrides the client's `CAMUNDA_JOB_COMMAND_RETRY_UNFENCED` for this
    /// worker: whether unfenced `failJob` / `throwError` are retried after
    /// an unknown outcome. Unset: the client's setting.
    import std.typecons : Nullable;
    Nullable!UnfencedJobCommandRetry unfencedFailAndError;
    /// Overrides the client's `CAMUNDA_JOB_COMMAND_RETRY_LEASE_MARGIN_MS`
    /// for this worker. Unset: the client's setting.
    Nullable!long leaseMarginMs;
    /// How the engine picks the tenants to activate jobs for: `PROVIDED`
    /// (those in `tenantIds`) or `ASSIGNED` (all tenants assigned to the
    /// authenticated principal; `tenantIds` is then not sent). Unset: the
    /// property is not sent, which the engine treats as `PROVIDED`.
    Nullable!TenantFilterEnum tenantFilter;

    static JobWorkerConfig create(string jobType)
    {
        JobWorkerConfig c;
        c.jobType = jobType;
        return c;
    }

    static JobWorkerConfig fromDefaults(string jobType, const ref WorkerDefaults defaults)
    {
        auto c = JobWorkerConfig.create(jobType);
        c.applyDefaults(defaults);
        return c;
    }

    /// Fill the unset fields from `defaults`.
    void applyDefaults(const ref WorkerDefaults defaults)
    {
        if (!jobTimeoutMs) jobTimeoutMs = defaults.timeoutMs;
        if (!maxJobsActive) maxJobsActive = defaults.maxConcurrentJobs;
        if (!requestTimeoutMs) requestTimeoutMs = defaults.requestTimeoutMs;
        if (!workerName.length) workerName = defaults.name;
        if (!startupJitterMaxSeconds) startupJitterMaxSeconds = defaults.startupJitterMaxSeconds;
    }

    JobWorkerConfig maxJobs(int n) { maxJobsActive = n; return this; }
    JobWorkerConfig shutdownTimeout(long ms) { shutdownTimeoutMs = ms; return this; }
    JobWorkerConfig threads(int n) { handlerThreads = n; return this; }
    JobWorkerConfig coreThreads(int n) { coreHandlerThreads = n; return this; }
    JobWorkerConfig idleTimeoutMs(long ms) { threadIdleTimeoutMs = ms; return this; }
    JobWorkerConfig timeoutMs(long ms) { jobTimeoutMs = ms; return this; }
    JobWorkerConfig name(string n) { workerName = n; return this; }
    JobWorkerConfig variables(string[] names) { fetchVariables = names; return this; }
    JobWorkerConfig tenants(string[] ids) { tenantIds = ids; return this; }
    /// Set the tenant filtering strategy (see `tenantFilter`).
    JobWorkerConfig withTenantFilter(TenantFilterEnum filter) { tenantFilter = filter; return this; }
    JobWorkerConfig lease(bool enabled) { withLease = enabled; return this; }
    /// Set this worker's unfenced `failJob` / `throwError` retry (see
    /// `unfencedFailAndError`), and optionally its lease margin.
    JobWorkerConfig jobCommandRetry(UnfencedJobCommandRetry mode, long marginMs = -1)
    {
        unfencedFailAndError = mode;
        if (marginMs >= 0) leaseMarginMs = marginMs;
        return this;
    }

    /// The job-command retry this worker uses: its own settings over the
    /// client's (`client`: explicit client config over the environment over
    /// the default `off`).
    JobCommandRetryConfig effectiveJobCommandRetry(const JobCommandRetryConfig client) const
    {
        JobCommandRetryConfig r = client;
        if (!unfencedFailAndError.isNull) r.unfencedFailAndError = unfencedFailAndError.get;
        if (!leaseMarginMs.isNull) r.leaseMarginMs = leaseMarginMs.get;
        return r;
    }

    /// Most handler threads alive at once.
    int effectiveThreads() const
    {
        import std.algorithm.comparison : clamp, max;
        import std.parallelism : totalCPUs;
        if (handlerThreads > 0) return handlerThreads;
        return clamp(4 * totalCPUs, 1, max(1, maxJobsActive));
    }

    /// Handler threads started up front and kept when idle.
    int effectiveCoreThreads() const
    {
        import std.algorithm.comparison : clamp, max, min;
        const most = max(1, effectiveThreads);
        return coreHandlerThreads > 0 ? clamp(coreHandlerThreads, 1, most) : min(2, most);
    }

    /// Idle time after which extra handler threads retire.
    long effectiveIdleTimeoutMs() const
    {
        return threadIdleTimeoutMs > 0 ? threadIdleTimeoutMs : 30_000;
    }

    /// `shutdownTimeoutMs`, or 30 s when unset.
    long effectiveShutdownTimeoutMs() const
    {
        return shutdownTimeoutMs > 0 ? shutdownTimeoutMs : 30_000;
    }
}

/// Handler pool size so far, for tests and tuning.
struct PoolStats
{
    int live;      /// handler threads running now
    int peak;      /// most handler threads alive at once
    long spawned;  /// handler threads started
    long retired;  /// handler threads retired after idling
}

/// Counters of a worker's activity so far.
struct WorkerStats
{
    long activated;          /// jobs received from activations
    long completed;          /// completeJob calls that succeeded
    long failed;             /// failJob calls that succeeded (incl. handler exceptions)
    long errored;            /// throwJobError calls that succeeded
    long left;               /// jobs the handler chose to leave
    long handlerExceptions;  /// handler threw; the job was failed with retries - 1
    long actionFailures;     /// a complete/fail/error call itself failed (incl. 404 job not found)
    long activationFailures; /// activation requests that failed (then backed off)
    long handlerAborts;      /// a handler thread died (an `Error`) holding a job; the job is counted as left
    long unaccounted;        /// jobs still with (or queued for) a handler when the shutdown timeout ran out
    /// Activation requests still in flight when the shutdown timeout ran
    /// out. Jobs such a request activates are never seen by the worker and
    /// stay locked on the engine until their job timeout.
    long abandonedActivations;
    // Fields added after v11.0.0 go below, at the end, to keep the layout
    // compatible (see README "API compatibility").
    /// Jobs the server returned beyond the free slots. They are dropped
    /// without a command and time out on the engine.
    long overActivated;
    /// A complete/fail/error call whose outcome is unknown (504, 502, 500,
    /// read timeout, reset after sending): it may have been applied. It is
    /// not retried and no `failJob` follows; if it was not applied, the job
    /// times out and is activated again.
    long outcomeUnknown;
    /// A complete/fail/error retry that got 404 (the first attempt landed,
    /// or the job is gone) or, for a command fenced by a job lease token,
    /// 409 (the job was re-activated). Counted as done, not as a failure.
    long doneOnRetry;
}

/// A worker's run state, shared by its poller, its handler threads and
/// whoever stops it. Every member is atomic.
final class WorkerControl : JobCommandStats
{
    import core.atomic : atomicLoad, atomicOp, atomicStore;
    private shared bool stopping_;
    // Each `run` is a generation. When the shutdown timeout runs out, that
    // run's generation is recorded here: its handler threads then run no
    // job they take, since nobody is left to settle it. A later `run` has a
    // new generation, so its handlers are not affected. The record is a
    // watermark: every generation up to it stays abandoned, so a second
    // timed-out run does not revive the first one's handlers.
    private shared long runGen_, abandonedGen_;
    private shared long activated, completed, failed, errored, left, overActivated,
        handlerExceptions, actionFailures, outcomeUnknown, activationFailures,
        handlerAborts, unaccounted, abandonedActivations, doneOnRetry;
    private shared int poolLive, poolPeak;
    private shared long poolSpawned, poolRetired;
    // Test-only: handler threads that have left `handlerLoop`, so a test
    // can wait for a detached handler's bookkeeping without sleeping.
    version (unittest) private shared long handlerExits;
    // Test-only: timed waits the dispatcher entered with an activation
    // backoff pending, after it checked `stopping`.
    version (unittest) private shared long backoffWaits;
    // Test-only: the scheduled activation retry on the worker's clock
    // (a `monoNowMs` time for the live clock),
    // published before `backoffWaits` is counted.
    version (unittest) private shared long backoffRetryAtMono;

    /// Ask the worker to stop: it activates no more jobs, finishes the ones
    /// it holds, and `run` returns (within the shutdown timeout).
    void stop() { atomicStore(stopping_, true); }

    /// A handler-issued job command was done on a retry (see
    /// `JobLease.stats`).
    override void countDoneOnRetry() { count!"doneOnRetry"; }

    /// Whether the shutdown timeout ran out with jobs held.
    /// Cleared when the worker runs again.
    bool abandoned() const
    {
        const g = atomicLoad(runGen_);
        return g > 0 && atomicLoad(abandonedGen_) == g;
    }

    package void abandon() { atomicStore(abandonedGen_, atomicLoad(runGen_)); }

    /// Whether the run of generation `gen`, or a later one, timed out on
    /// shutdown. A run that ended in time waited for all its handlers, so
    /// none of an earlier generation is left to be wrongly skipped.
    private bool abandonedRun(long gen) const { return gen <= atomicLoad(abandonedGen_); }

    private long generation() const { return atomicLoad(runGen_); }

    /// Whether `stop` was called.
    bool stopping() const { return atomicLoad(stopping_); }

    /// A snapshot of the handler pool.
    PoolStats pool() const
    {
        PoolStats p;
        p.live = atomicLoad(poolLive);
        p.peak = atomicLoad(poolPeak);
        p.spawned = atomicLoad(poolSpawned);
        p.retired = atomicLoad(poolRetired);
        return p;
    }

    private void poolGrew(int live)
    {
        atomicStore(poolLive, live);
        if (live > atomicLoad(poolPeak)) atomicStore(poolPeak, live);
        atomicOp!"+="(poolSpawned, 1);
    }

    private void poolShrank(int live, long n)
    {
        atomicStore(poolLive, live);
        atomicOp!"+="(poolRetired, n);
    }

    /// A snapshot of the counters.
    WorkerStats stats() const
    {
        WorkerStats s;
        s.activated = atomicLoad(activated);
        s.completed = atomicLoad(completed);
        s.failed = atomicLoad(failed);
        s.errored = atomicLoad(errored);
        s.left = atomicLoad(left);
        s.overActivated = atomicLoad(overActivated);
        s.handlerExceptions = atomicLoad(handlerExceptions);
        s.actionFailures = atomicLoad(actionFailures);
        s.outcomeUnknown = atomicLoad(outcomeUnknown);
        s.activationFailures = atomicLoad(activationFailures);
        s.handlerAborts = atomicLoad(handlerAborts);
        s.unaccounted = atomicLoad(unaccounted);
        s.abandonedActivations = atomicLoad(abandonedActivations);
        s.doneOnRetry = atomicLoad(doneOnRetry);
        return s;
    }

    private void count(string field)(long n = 1)
    {
        atomicOp!"+="(mixin(field), n);
    }

    private void restart()
    {
        atomicOp!"+="(runGen_, 1);
        atomicStore(stopping_, false);
    }
}

unittest // abandonment is a watermark across successive shutdown timeouts
{
    auto c = new WorkerControl;
    c.restart();
    const g1 = c.generation;
    c.abandon();
    assert(c.abandonedRun(g1) && c.abandoned);
    c.restart();
    const g2 = c.generation;
    assert(!c.abandoned && !c.abandonedRun(g2));
    assert(c.abandonedRun(g1), "first run revived by a restart");
    c.abandon();
    assert(c.abandonedRun(g1), "first run revived by a second timeout");
    assert(c.abandonedRun(g2) && c.abandoned);
    c.restart();
    assert(!c.abandoned && !c.abandonedRun(c.generation));
}

/// A job delivered to a worker handler.
struct Job
{
    ActivatedJobResult raw;
    private import camunda.clock : Clock;
    private Clock _clock;
    private ThreadSafe!CamundaClient _client;
    private ThreadSafe!WorkerControl _control;

    string key() const { return raw.jobKey.value; }
    string type() const { return raw.type; }
    string processInstanceKey() const { return raw.processInstanceKey.value; }
    string elementId() const { return raw.elementId.value; }
    int retries() const { return raw.retries; }
    JSONValue variables() const { return raw.variables; }
    JSONValue customHeaders() const { return raw.customHeaders; }
    string leaseToken() const
    {
        return leaseTokenOf(raw);
    }
    Clock clock() { return _clock; }
    /// The worker's client, for calls the handler makes itself.
    CamundaClient client() { return _client.get; }
    /// Stop the worker that delivered this job (see `WorkerControl.stop`).
    void stopWorker() { _control.get.stop(); }

    // Fields added after v11.0.0 go below, at the end.
    private CommandLedger _ledger;
    version (unittest) private static JobAction lastSettled;

    /// Complete this job now, from inside the handler. The worker records
    /// the command, and sends no automatic complete (or `failJob`) for this
    /// job afterwards, whatever the handler returns or throws.
    void complete(JSONValue variables = JSONValue.init)
    {
        settle(variables.type == JSONType.null_ ? JobAction.complete() : JobAction.completeWith(variables));
    }

    /// Complete this job now with `variables` and a job `result` (user task
    /// corrections or denial, ad-hoc sub-process elements to activate).
    void complete(JSONValue variables, JobResult result)
    {
        settle(JobAction.completeWith(variables).withResult(result));
    }

    /// Complete this job now with `variables`, a job `result` and a business
    /// id for its (root) process instance. Pass `JobResult.init` for no result.
    void complete(JSONValue variables, JobResult result, BusinessId businessId)
    {
        auto a = JobAction.completeWith(variables).withBusinessId(businessId);
        if (result.raw.type != JSONType.null_) a = a.withResult(result);
        settle(a);
    }

    /// Fail this job now, from inside the handler (`retries < 0`: the
    /// engine's default). No automatic command follows for this job.
    void fail(string errorMessage, int retries = -1, long retryBackoffMs = 0)
    {
        auto a = JobAction.fail(errorMessage);
        a.retries = retries;
        a.retryBackoffMs = retryBackoffMs;
        settle(a);
    }

    /// Fail this job now and set `variables` on the job's local scope.
    void fail(string errorMessage, int retries, long retryBackoffMs, JSONValue variables)
    {
        settle(JobAction.fail(errorMessage, retries, retryBackoffMs, variables));
    }

    /// Throw a BPMN error for this job now, from inside the handler. No
    /// automatic command follows for this job.
    void throwError(string errorCode, string errorMessage = null)
    {
        settle(JobAction.bpmnError(errorCode, errorMessage));
    }

    /// Throw a BPMN error for this job now, with `variables` for the
    /// catching error event.
    void throwError(string errorCode, string errorMessage, JSONValue variables)
    {
        settle(JobAction.bpmnError(errorCode, errorMessage, variables));
    }

    /// Send `action` for this job now (`leave` sends nothing). The command
    /// is recorded in the job's command ledger before it is sent, so even
    /// when it throws (its outcome may be unknown) the worker does not send
    /// an automatic command after the handler.
    ///
    /// Throws without sending anything when the job's lease is no longer
    /// held: an earlier command settled the job (or may have), or the job's
    /// timeout passed, so the engine may have given it to another worker.
    void settle(JobAction action)
    {
        version (unittest) lastSettled = action;
        if (action.kind == JobAction.Kind.leave) return;
        const c = command(this, action);
        if (_ledger !is null)
        {
            // After a shutdown timeout the job is already counted as
            // unaccounted and no dispatcher is left: send nothing more.
            if (_control.get !is null && _control.get.abandonedRun(_ledger.gen))
                throw new CamundaException("camunda worker: the run was abandoned at its shutdown timeout; "
                    ~ "not sending " ~ c.path);
            if (_client.get !is null && !_client.get.transport.maySettleJobLease(c.jobKey, _ledger.leaseId))
            {
                import camunda.transport : noteJobCommandFailure;
                auto refused = new CamundaException(leaseNotHeldMessage(c.jobKey, c.path));
                noteJobCommandFailure(refused, c.jobKey, false);
                throw refused;
            }
            _ledger.record(action.kind);
        }
        // A rejected command leaves the lease held: the handler may send another.
        void settleLease() { if (_ledger !is null) _client.get.transport.settleJobLease(c.jobKey, _ledger.leaseId); }
        import camunda.transport : takeJobCommandDoneOnRetry, isUnknownJobCommandFailureFor;
        takeJobCommandDoneOnRetry(c.jobKey);
        try _client.get.transport.requestForLease(c.path, parseJSON(c.body_), _ledger is null ? 0 : _ledger.leaseId);
        catch (Exception e)
        {
            import camunda.retry : isUnknownOutcome;
            // An earlier attempt's unknown outcome counts, even when the
            // last response was a definite failure.
            const unknown = isUnknownOutcome(e) || isUnknownJobCommandFailureFor(e, c.jobKey);
            if (_ledger !is null) _ledger.settle(unknown ? CommandOutcome.unknown : CommandOutcome.failed);
            if (unknown) settleLease();
            throw e;
        }
        settleLease();
        // Done on retry: superseded, not applied (counted as doneOnRetry).
        if (_ledger !is null)
            _ledger.settle(takeJobCommandDoneOnRetry(c.jobKey) ? CommandOutcome.doneOnRetry : CommandOutcome.applied);
    }

    /// Whether the handler already sent a terminal command (complete, fail
    /// or throwError) for this job through this `Job`, whatever its outcome.
    bool terminalCommandSent() const
    {
        return _ledger !is null && _ledger.terminal;
    }
}

/// Cancels transport retries of the commands of one run's jobs once that
/// run was abandoned at its shutdown timeout (#94): such a job is already
/// counted as unaccounted and no dispatcher is left to settle it.
private final class RunRetryCancellation : RetryCancellation
{
    private WorkerControl ctl;
    private long gen;
    this(WorkerControl ctl, long gen) { this.ctl = ctl; this.gen = gen; }
    override bool retryCancelled() { return ctl.abandonedRun(gen); }
}

/// The commands a handler sent for one activated job.
private final class CommandLedger
{
    JobAction.Kind kind;   /// the terminal command that counts
    bool terminal;         /// a terminal command was sent (outcome may be unknown)
    CommandOutcome outcome; /// how that terminal command ended
    long gen;              /// the run that activated the job

    ulong leaseId;         /// the activation's lease on the transport (0: none)

    this(long gen, ulong leaseId = 0) { this.gen = gen; this.leaseId = leaseId; }

    /// A command is about to be sent. The first one counts, unless the
    /// engine rejected it (`failed`): then the handler's next command
    /// replaces it, so the stats match what the engine applied. An applied
    /// or unknown command keeps counting.
    void record(JobAction.Kind k)
    {
        if (!terminal || outcome == CommandOutcome.failed)
        {
            kind = k;
            outcome = CommandOutcome.pending;
        }
        terminal = true;
    }

    /// The outcome of the command that counts.
    void settle(CommandOutcome o)
    {
        if (outcome == CommandOutcome.pending) outcome = o;
    }
}

/// Why a job command was not sent.
private string leaseNotHeldMessage(string jobKey, string path)
{
    return "camunda worker: job " ~ jobKey ~ " is no longer held (already settled, or its timeout passed); "
        ~ "not sending " ~ path;
}

/// How a handler-issued terminal command ended. The dispatcher counts it
/// when the handler is done (`handled` or `aborted`), so a run abandoned at
/// its shutdown timeout counts the job once, as unaccounted.
private enum CommandOutcome
{
    pending,  /// still being sent (or the thread died while sending it)
    applied,  /// the engine accepted it
    unknown,  /// no answer: it may have been applied
    failed,   /// rejected: not applied
    doneOnRetry, /// superseded on a retry (404 / fenced 409): counted as doneOnRetry
}

/// The action a handler asks the worker to take after processing a job.
struct JobAction
{
    enum Kind { complete, fail, error, leave }
    Kind kind = Kind.complete;
    JSONValue variables;
    string errorMessage;
    string errorCode;
    int retries = -1;
    long retryBackoffMs;

    static JobAction complete()
    {
        JobAction a;
        a.kind = Kind.complete;
        return a;
    }

    static JobAction completeWith(JSONValue variables)
    {
        auto a = complete();
        a.variables = variables;
        return a;
    }

    static JobAction fail(string errorMessage)
    {
        JobAction a;
        a.kind = Kind.fail;
        a.errorMessage = errorMessage;
        return a;
    }

    static JobAction bpmnError(string errorCode, string errorMessage = null)
    {
        JobAction a;
        a.kind = Kind.error;
        a.errorCode = errorCode;
        a.errorMessage = errorMessage;
        return a;
    }

    /// Fail with `retries` (`< 0`: the job's retries minus one), a retry backoff and
    /// `variables` for the job's local scope.
    static JobAction fail(string errorMessage, int retries, long retryBackoffMs, JSONValue variables)
    {
        auto a = fail(errorMessage);
        a.retries = retries;
        a.retryBackoffMs = retryBackoffMs;
        a.variables = variables;
        return a;
    }

    /// A BPMN error with `variables` for the catching error event.
    static JobAction bpmnError(string errorCode, string errorMessage, JSONValue variables)
    {
        auto a = bpmnError(errorCode, errorMessage);
        a.variables = variables;
        return a;
    }

    /// This action with `variables` (complete, fail or BPMN error).
    JobAction withVariables(JSONValue variables) const
    {
        JobAction a = this;
        a.variables = variables;
        return a;
    }

    /// This completion with a job `result` (`JobCompletionRequest.result`).
    JobAction withResult(JobResult result) const
    {
        JobAction a = this;
        a.result = result;
        a.hasResult = true;
        return a;
    }

    /// This completion with a business id (`JobCompletionRequest.businessId`).
    JobAction withBusinessId(BusinessId businessId) const
    {
        JobAction a = this;
        a.businessId = businessId;
        return a;
    }

    // Fields added after v11.0.0 go below, at the end.
    JobResult result;      /// completion only: sent when `hasResult`
    bool hasResult;
    BusinessId businessId; /// completion only: sent when its value is non-empty

    static JobAction leave()
    {
        JobAction a;
        a.kind = Kind.leave;
        return a;
    }
}

/// Thrown by a handler to fail its job with explicit retries, backoff and
/// variables (the worker sends `failJob` with all of them). Any other
/// exception fails the job with its message and `retries - 1`.
class JobFailureException : CamundaException
{
    int retries = -1;      /// `< 0`: the job's retries minus one
    long retryBackoffMs;   /// `<= 0`: no backoff
    JSONValue variables;   /// set on the job's local scope

    this(string errorMessage, int retries = -1, long retryBackoffMs = 0,
        JSONValue variables = JSONValue.init, string file = __FILE__, size_t line = __LINE__)
    {
        super(errorMessage, file, line);
        this.retries = retries;
        this.retryBackoffMs = retryBackoffMs;
        this.variables = variables;
    }
}

/// Thrown by a handler to throw a BPMN error for its job, with `variables`
/// for the catching error event.
class JobBpmnErrorException : CamundaException
{
    string errorCode;
    JSONValue variables;

    this(string errorCode, string errorMessage = null, JSONValue variables = JSONValue.init,
        string file = __FILE__, size_t line = __LINE__)
    {
        super(errorMessage, file, line);
        this.errorCode = errorCode;
        this.variables = variables;
    }
}

/// How a handler that threw `e` (not a job-command failure) ended, in the
/// handler kernel's terms, and what it asked for. The two exceptions that
/// name an action are that action, returned; any other is a raise.
private JobAction actionForHandlerException(Exception e, out HandlerOutcome outcome)
{
    outcome = HandlerOutcome.returned;
    if (auto f = cast(JobFailureException) e)
        return JobAction.fail(f.msg, f.retries, f.retryBackoffMs, f.variables);
    if (auto b = cast(JobBpmnErrorException) e)
        return JobAction.bpmnError(b.errorCode, b.msg, b.variables);
    outcome = HandlerOutcome.raised;
    return JobAction.fail(e.msg);
}

/// The command the worker sends once the handler ended: the handler kernel
/// (`camunda.contract.decideHandler`) picks it, and a failure's retries.
/// `asked` supplies the content. `leave` when nothing is to be sent.
private JobAction automaticAction(JobAction asked, HandlerOutcome outcome, bool ledgerTerminal,
    int jobRetries, out HandlerDecision decision)
{
    decision = decideHandler(outcome, settlementKind(asked.kind), ledgerTerminal, jobRetries, asked.retries);
    final switch (decision.command)
    {
    case HandlerCommand.none: return JobAction.leave();
    case HandlerCommand.complete: return asked;
    case HandlerCommand.throwError: return asked;
    case HandlerCommand.fail:
        asked.retries = decision.retries;
        return asked;
    }
}

private SettlementKind settlementKind(JobAction.Kind kind) pure nothrow @nogc
{
    final switch (kind)
    {
    case JobAction.Kind.complete: return SettlementKind.complete;
    case JobAction.Kind.fail: return SettlementKind.fail;
    case JobAction.Kind.error: return SettlementKind.throwError;
    case JobAction.Kind.leave: return SettlementKind.leave;
    }
}

unittest
{
    HandlerDecision d;
    auto a = automaticAction(JobAction.fail("x"), HandlerOutcome.returned, false, 3, d);
    assert(a.kind == JobAction.Kind.fail && a.retries == 2, "a returned fail without retries: retries - 1");
    assert(automaticAction(JobAction.fail("x", 7, 0, JSONValue.init), HandlerOutcome.returned, false, 3, d).retries == 7);
    assert(automaticAction(JobAction.fail("x"), HandlerOutcome.raised, false, 0, d).retries == 0);
    assert(automaticAction(JobAction.complete(), HandlerOutcome.returned, true, 3, d).kind == JobAction.Kind.leave);
    assert(d.reason == HandlerReason.skipLedger);
    assert(automaticAction(JobAction.leave(), HandlerOutcome.commandError, false, 3, d).kind == JobAction.Kind.leave);
}

/// The status of a failed activation for the error backoff: the HTTP
/// status of an API error, else 0 (it grows the streak): a transport error,
/// an OAuth token endpoint outage, or a malformed response (an activation
/// body that does not parse, or an unusable 2xx from the token endpoint).
/// A credential rejection by the token endpoint maps to 401 (it holds the
/// streak).
package int activationFailureStatus(Exception e)
{
    if (auto api = cast(ApiException) e) return api.status;
    if (auto a = cast(AuthException) e) return a.outage || a.malformed ? 0 : 401;
    return 0;
}

unittest
{
    assert(activationFailureStatus(null) == 0);
    assert(activationFailureStatus(new ApiException(503, "")) == 503);
    assert(activationFailureStatus(new AuthException("no token")) == 401);
    assert(activationFailureStatus(new NetworkException("reset")) == 0);
    assert(activationFailureStatus(new SerializationException("bad json")) == 0);
}

// OAuth failures by class: a token endpoint outage or malformed answer grows
// the activation backoff streak; a credential rejection holds it.
unittest
{
    import camunda.contract : isTransientActivationStatus;
    import camunda.http : HttpResult;
    import std.exception : collectException;
    static struct Case { string name; bool outage; bool malformed; bool transient; }
    static immutable Case[] cases = [
        Case("connection error", true, false, true),
        Case("timeout", true, false, true),
        Case("HTTP 500", true, false, true),
        Case("HTTP 503", true, false, true),
        Case("2xx not JSON", false, true, true),
        Case("2xx no token", false, true, true),
        Case("HTTP 400 invalid_grant", false, false, false),
        Case("HTTP 401 invalid_client", false, false, false),
    ];
    foreach (c; cases)
    {
        auto a = new AuthException(c.name);
        a.outage = c.outage;
        a.malformed = c.malformed;
        assert(isTransientActivationStatus(activationFailureStatus(a)) == c.transient, c.name);
        // The class survives delivery through an `HttpResult`.
        HttpResult r;
        r.authError = true;
        r.authOutage = c.outage;
        r.authMalformed = c.malformed;
        r.error = a.msg;
        auto e = cast(AuthException) collectException(r.get());
        assert(e !is null && e.outage == c.outage && e.malformed == c.malformed, c.name);
        assert(isTransientActivationStatus(activationFailureStatus(e)) == c.transient, c.name);
    }
}

/// A job handler. It runs on the worker's handler threads, so it is a plain
/// function: give it state through the `run` context argument, which must
/// be sendable (immutable data, `shared`, `Chan`, `ThreadSafe`, ...).
alias JobHandler = JobAction function(Job) @safe;

/// A continuously polling job worker with a pool of handler threads.
final class JobWorker
{
    private CamundaClient client;
    private JobWorkerConfig config;
    private WorkerControl ctl;

    /// The tag of the activation request; commands get 1, 2, ...
    private enum long activationTag = 0;
    /// Tests only: a fixed command retry delay instead of the jittered
    /// backoff, so a retry's due time is deterministic.
    version (unittest) private long fixedRetryDelayMs = -1;
    /// Tests only: a fixed jitter in `[0, 1)` for the activation error
    /// backoff instead of a random one.
    version (unittest) private double fixedActivationJitter = double.nan;
    /// Tests only: a smaller activation error backoff base (ms) so a
    /// scripted run of throttles stays short; 0 keeps the default.
    version (unittest) private long testActivationBackoffBaseMs = 0;

    private long activationBackoffBase()
    {
        import camunda.contract : activationBackoffBaseMs;
        version (unittest) if (testActivationBackoffBaseMs > 0) return testActivationBackoffBaseMs;
        return activationBackoffBaseMs;
    }

    private double activationJitter()
    {
        import camunda.safeio : unitRandom;
        version (unittest) if (fixedActivationJitter == fixedActivationJitter) return fixedActivationJitter;
        return unitRandom();
    }

    this(CamundaClient client, JobWorkerConfig config)
    {
        this.client = client;
        WorkerDefaults builtIn;
        config.applyDefaults(builtIn);
        import camunda.contract : maxSlots;
        import std.conv : text;
        // The slot contract caps capacity at maxSlots; reject a larger
        // setting instead of silently activating fewer jobs.
        if (config.maxJobsActive < 1 || config.maxJobsActive > maxSlots)
            throw new ConfigException(text("JobWorkerConfig.maxJobsActive must be in 1 .. ", maxSlots,
                ", got ", config.maxJobsActive));
        if (!config.leaseMarginMs.isNull && config.leaseMarginMs.get < 0)
            throw new ConfigException(text("JobWorkerConfig.leaseMarginMs must not be negative, got ",
                config.leaseMarginMs.get));
        this.config = config;
        this.ctl = new WorkerControl;
    }

    /// Stop the worker (see `WorkerControl.stop`). From another thread, use
    /// `control`.
    void stop() { ctl.stop(); }

    /// The run state, for other threads: `control.get.stop()`,
    /// `control.get.stats()`.
    ThreadSafe!WorkerControl control()
    {
        // WorkerControl's members are all atomic.
        return ThreadSafe!WorkerControl.assumeThreadSafe(ctl);
    }

    /// Counters so far.
    WorkerStats stats() const { return ctl.stats(); }

    /// Handler pool size so far.
    PoolStats pool() const { return ctl.pool(); }

    /// Run until `stop`. This thread dispatches: it sends the activation
    /// long poll and the complete/fail/error calls through the client's I/O
    /// thread without waiting on them, and hands parsed jobs to up to
    /// `config.effectiveThreads` handler threads (an elastic pool: it
    /// starts with `config.effectiveCoreThreads`, grows when a job finds no
    /// free thread, and shrinks back after `config.effectiveIdleTimeoutMs`
    /// without being fully busy). A handler that throws fails its job with
    /// one retry fewer. A complete/fail/error call that fails transiently
    /// is retried per `CAMUNDA_SDK_HTTP_RETRY_*`. Failed activations back
    /// off (the `poll` kernel machine): the first transient failure waits
    /// 1–2 s by default, later ones double up to a 60 s cap, and
    /// `pollIntervalMs` is a floor. A 401/403 opens the client-wide auth
    /// window (the `auth` machine: 2 s doubling to 60 s, one probe per
    /// window, cleared by any successful request of the client). Rethrows `LeaseNotHonored`, after the jobs
    /// already held finish.
    void run(JobHandler handler)
    {
        run(&callPlain, handler);
    }

    /// ditto, passing `context` to every handler call.
    void run(Ctx)(JobAction function(Job, Ctx) @safe handler, Ctx context)
        if (isSendable!Ctx)
    {
        import camunda.contract : BackpressureState, CommandSettle, RetryAction, RpcKind, SettleEvent, SettleTransport, SignalClass,
            ActivateErrorClass, AuthEvent, PollEvent, PollOutput, PollState,
            WorkerSlotState, activationBackoffCapMs, activationFloor, admitsRpc, classifyActivateError, isBackpressureStatus,
            DelayWindow, pickDelayMs, shouldRepoll,
            usesBackpressureGate;
        import camunda.retry : backoffDelayMs, decideJobCommand, isBudgetSpent, isUnknownOutcome,
            jobCommandLog, jobCommandRetryAllowedAt, jobCommandSendBeforeMs, retriesExhaustedMessage,
            unknownOutcomeMessage;
        import camunda.transport : JobLease, definiteFailureMessage, isDefiniteJobCommandFailure, logDoneOnRetry;
        import std.algorithm.comparison : max, min;
        ctl.restart();
        long gen = ctl.generation;
        auto retryCancel = new RunRetryCancellation(ctl, gen);
        auto clock = client.clock;
        if (config.startupJitterMaxSeconds > 0)
        {
            import camunda.safeio : unitRandom;
            auto jitter = cast(long)(config.startupJitterMaxSeconds * 1000 * unitRandom());
            // Interruptible: a stop (or a newer run) during the jitter
            // returns without activating, within the shutdown timeout.
            if (!startupWait(clock, jitter, () => ctl.stopping || ctl.generation != gen))
                return;
        }
        auto transport = client.transport;
        const retry = transport.config.retry;
        const commandRetry = config.effectiveJobCommandRetry(transport.config.jobCommandRetry);
        const logLevel = transport.config.logLevel;
        // Jobs whose lease this run registered on the transport; dropped as
        // they settle, and the rest when `run` returns.
        // By lease id: activations of the same job may overlap (an old
        // handler outlives its lease), and each keeps its own lease.
        string[ulong] leased; // job key
        bool abandoned; // the shutdown timeout ran out with jobs held
        // After a shutdown timeout, detached handlers may still send
        // commands: their leases stay registered, so a later activation of
        // the same job is ambiguous and its token is never borrowed by them
        // (see `Transport.jobLease`).
        // A detached handler forgets its own lease when it returns; leases
        // of jobs no handler holds (`unheld`) are dropped here.
        bool[ulong] unheld;
        scope (exit) foreach (id, key; leased)
            if (!abandoned || id in unheld) transport.forgetJobLease(key, id);
        void forget(ulong leaseId)
        {
            if (auto key = leaseId in leased)
            {
                transport.forgetJobLease(*key, leaseId);
                leased.remove(leaseId);
            }
        }
        long activationSentMs;
        // Slot accounting and the activation AIMD limit follow the
        // SPARK-proved contract (camunda.contract): held jobs never exceed
        // the capacity, a release never underflows, and the batch asked for
        // is min(free slots, AIMD limit).
        auto slots = WorkerSlotState.make(max(1, config.maxJobsActive));
        const cap = slots.capacity;
        auto aimd = BackpressureState.make(activationFloor(cap), cap, 16);
        // LEGACY is observe-only (as in BackpressureManager): the batch
        // limit stays at the capacity; the activation backoff still applies.
        import camunda.config : BackpressureProfile;
        const adaptive = transport.config.backpressureProfile != BackpressureProfile.legacy;
        // Only activation is gated; job commands drain the broker.
        static assert(usesBackpressureGate(RpcKind.activate));
        static assert(!usesBackpressureGate(RpcKind.complete) && !usesBackpressureGate(RpcKind.fail)
            && !usesBackpressureGate(RpcKind.throwError));
        auto tickets = Chan!Ticket.make;
        auto events = Chan!Event.make;
        // EventSink only puts on a channel, which is thread-safe.
        auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new EventSink(events));
        JoinHandle[] handlers;
        int live;     // threads serving jobs
        int retiring; // threads sent a retire signal and not yet exited
        scope (exit)
        {
            // After a shutdown timeout, jobs still queued for a handler are
            // discarded (they are counted in `unaccounted`): no dispatcher
            // is left to settle what a late handler would do with them.
            if (abandoned)
            {
                Ticket dropped;
                while (tickets.tryTake(dropped)) unheld[dropped.leaseId] = true;
                // Jobs a handler already finished with: settled by nobody.
                Event ev;
                while (events.tryTake(ev))
                    if (ev.kind == Event.Kind.handled || ev.kind == Event.Kind.aborted)
                        unheld[ev.command.leaseId] = true;
            }
            tickets.close();
            // A thread that died was reported (`aborted`) and accounted
            // for, so what killed it is not rethrown. After a shutdown
            // timeout, threads still running are not waited for.
            foreach (ref h; handlers)
                if (!abandoned || !h.running) h.join(false);
                else h.detach(); // do not keep the process alive at exit
            ctl.poolShrank(0, 0);
        }
        const maxThreads = max(1, config.effectiveThreads);
        const coreThreads = config.effectiveCoreThreads;
        const idleTimeout = config.effectiveIdleTimeoutMs;
        const shutdownTimeout = config.effectiveShutdownTimeoutMs;
        long stopDeadlineMs = long.max; // set when stopping starts
        int busy;  // handed to a handler that has not returned yet
        bool activating;
        long authHoldUntilMs; // client auth window closed until this (0: none)
        // activate.error-backoff / activate.auth-backoff: the poll machine
        // paces this worker; the client-wide auth machine lives on the
        // transport (`Transport.authStep`).
        auto poll = PollState.make(config.pollIntervalMs, activationBackoffBase(), activationBackoffCapMs);
        // Where the poll machine's elapsed time starts: the last activation
        // result, plus the jitter drawn above the machine's minimum wait.
        long pollSinceMs = clock.nowMs;
        PollOutput pollTick()
        {
            return poll.step(PollEvent.tick, 0, ActivateErrorClass.transient, clock.nowMs - pollSinceMs);
        }
        void paced(const PollOutput o)
        {
            pollSinceMs = clock.nowMs + pickDelayMs(DelayWindow(o.minMs, o.maxMs), activationJitter()) - o.minMs;
        }
        Exception fatal;
        Pending[long] inFlight; // sent commands, by tag
        Pending[long] retrying; // commands waiting to be sent again
        long nextTag = activationTag + 1;

        void grow()
        {
            handlers ~= spawn(&handlerLoop!Ctx, tickets, events, client.threadSafe, control, gen, handler, context);
            live++;
            ctl.poolGrew(live + retiring);
        }
        // A job no command is sent for: its slot is free at once.
        void released(ulong leaseId)
        {
            forget(leaseId);
            slots.releaseSlots(1);
        }
        // A job command's outcome goes through the settle kernel
        // (camunda.contract.CommandSettle): it alone frees the job's slot
        // (exactly once) and counts the command as done (only on a 2xx).
        // REST retries stay inside the retry rule; the kernel sees the
        // command's final outcome, so after an unknown one nothing is resent.
        void settleCommand(ref Pending p, scope const SettleEvent[] events...)
        {
            foreach (e; events)
            {
                const o = p.settle.stepAndRelease(slots, e);
                if (o.releaseSlot) forget(p.command.leaseId);
                if (o.countCompleted)
                    final switch (p.command.kind)
                    {
                    case JobAction.Kind.complete: ctl.count!"completed"; break;
                    case JobAction.Kind.fail: ctl.count!"failed"; break;
                    case JobAction.Kind.error: ctl.count!"errored"; break;
                    case JobAction.Kind.leave: ctl.count!"left"; break;
                    }
            }
            assert(p.settle.isFinal, "a job command left its settle kernel open");
        }
        // The latest send time of `p`'s next attempt. The first goes out
        // before the lease runs out or not at all. A retry after a local
        // pool rejection is bounded by the lease whatever the wire-attempt
        // count: a late dispatch must not send it after the lease expired.
        long sendBeforeFor(const ref Pending p)
        {
            const b = p.attempt > 1 ? jobCommandSendBeforeMs(commandKind(p.command.kind), p.command.fenced,
                p.unknownSeen, commandRetry, p.deadlineMs) : p.expiresAtMs;
            return p.poolRejections > 0 ? min(b, p.expiresAtMs) : b;
        }
        void send(long tag, Pending p)
        {
            inFlight[tag] = p;
            // Each carries its latest send time: the transport enforces it
            // after authentication and again when a connection is free.
            // Every attempt carries the run's cancellation into admission.
            try
            {
                version (unittest) if (failSubmitFromAttempt > 0 && p.attempt >= failSubmitFromAttempt)
                    throw new CamundaException("the HTTP engine is closed");
                version (unittest) if (poolRejectSubmits > 0)
                {
                    // As a full FAIL_FAST transport pool would: nothing sent.
                    poolRejectSubmits--;
                    HttpResult r;
                    r.tag = tag;
                    r.poolRejected = true;
                    r.error = "transport pool full (test)";
                    Event ev;
                    ev.kind = Event.Kind.http;
                    ev.http = r;
                    events.put(ev);
                    return;
                }
                transport.submitJson("POST", p.command.path, p.command.body_, sink, tag,
                    false, 0, sendBeforeFor(p),
                    retryCancel, // every attempt: one queued past the shutdown cutoff is never sent
                    p.attempt == 1 && p.poolRejections == 0);
            }
            catch (Exception e)
            {
                inFlight.remove(tag);
                // Not sent (e.g. the client is closing). After an earlier
                // unknown outcome (504) the command may have landed: keep it
                // unknown and warn, with the reason the retry was not sent.
                if (p.unknownSeen)
                {
                    jobCommandLog(logLevel, LogLevel.warn, unknownOutcomeMessage(p.command.jobKey,
                        commandKind(p.command.kind), p.attempt - 1, retryNotSentReason(e)));
                    ctl.count!"outcomeUnknown";
                    settleCommand(p, SettleEvent.send, SettleEvent.errorAfterSend);
                }
                else
                {
                    ctl.count!"actionFailures";
                    settleCommand(p, SettleEvent.errorBeforeSend, SettleEvent.abandon);
                }
            }
        }
        void activationFailed(Exception e = null)
        {
            ctl.count!"activationFailures";
            if (auto api = cast(ApiException) e)
                if (adaptive && isBackpressureStatus(api.status)) aimd.onBackpressure();
            // The worker only classifies the failure; the kernel picks the
            // wait. A transient one grows the poll machine's error streak; a
            // 401/403 holds it at the poll interval and opens (or widens) the
            // client-wide auth window (activate.auth-backoff).
            const cls = classifyActivateError(activationFailureStatus(e));
            paced(poll.step(PollEvent.activateError, 0, cls));
            const now = clock.nowMs;
            // The auth hold is kept apart from poll pacing: another
            // request's success clears it early (see the main loop).
            if (cls == ActivateErrorClass.auth)
            {
                const w = transport.authStep(AuthEvent.rejected).waitMs;
                authHoldUntilMs = w > long.max - now ? long.max : now + w;
            }
        }
        void activate()
        {
            // activate.auth-backoff: while the client is rejected, one probe
            // per window; any worker's success reopens it for all.
            const gate = transport.authStep(AuthEvent.probe);
            if (!gate.probeAllowed)
            {
                authHoldUntilMs = clock.nowMs + max(1, gate.waitMs);
                return;
            }
            try
            {
                const timeout = max(30_000, config.requestTimeoutMs + 10_000);
                // Before submitting: the local lease bound (sent + timeout)
                // must never be later than the engine's deadline.
                activationSentMs = clock.nowMs;
                // Cancelled with the run: an activation still queued for a
                // long-poll slot when the worker gives up at its shutdown
                // deadline must never lease jobs nobody handles.
                transport.submitJson("POST", "/jobs/activation", activationBody(slots.requestedBatchSize(aimd.currentLimit)), sink,
                    activationTag, true, timeout, long.max, retryCancel);
                activating = true;
            }
            catch (Exception e) activationFailed(e);
        }
        void activated(HttpResult r)
        {
            activating = false;
            // The lease runs from when the activation went out, not from
            // when it was queued for a long-poll slot.
            import camunda.safeio : monoNowMs;
            const leaseStartMs = activationSendClockMs(activationSentMs, clock.nowMs, monoNowMs,
                r.response.sentAtMs);
            JSONValue[] jobs;
            typeof(transport.checked(r)) res;
            try res = transport.checked(r);
            catch (Exception e)
            {
                transport.recordOutcome(e); // activations are not retried
                activationFailed(e);
                return;
            }
            try
            {
                auto payload = parseJSON(res.body_);
                if (payload.type == JSONType.object)
                    if (auto p = "jobs" in payload)
                        if (p.type == JSONType.array) jobs = p.arrayNoRef;
            }
            catch (Exception e)
            {
                // A 2xx proves the credentials even when its body is bad:
                // clear the auth window once, without a healthy hint.
                transport.authStep(AuthEvent.requestOk);
                activationFailed(e);
                return;
            }
            transport.recordOutcome(null);
            // activate.backoff-reset: any success, with or without jobs.
            paced(poll.step(PollEvent.activateOk, jobs.length));
            if (adaptive) aimd.onHealthy();
            ctl.count!"activated"(jobs.length);
            if (config.withLease)
                foreach (j; jobs)
                {
                    auto a = ActivatedJobResult.fromJson(j);
                    if (!leaseTokenOf(a).length)
                    {
                        // The server ignored the lease request: hand out
                        // nothing and stop, as these jobs cannot be settled
                        // under the protocol the handler expects.
                        fatal = new LeaseNotHonored(a.has_jobKey ? a.jobKey.value : "", "withLease");
                        return;
                    }
                }
            // Over-activation (more jobs than free slots) saturates: the
            // excess is left, and the engine hands it out again after its
            // timeout.
            const taken = slots.reserveSlots(jobs.length);
            if (taken < jobs.length)
            {
                ctl.count!"overActivated"(jobs.length - taken);
                jobs = jobs[0 .. taken];
            }
            foreach (j; jobs)
            {
                // Register the job's lease: its token (if any), when it runs
                // out, and the bound for retries, both on the monotonic
                // clock. The engine's deadline is wall-clock; the local bound
                // (activation sent + timeout) is never later than the true
                // one, but much earlier after a long wait for a job.
                auto a = ActivatedJobResult.fromJson(j);
                ulong leaseId;
                if (a.has_jobKey && a.jobKey.value.length)
                {
                    JobLease l;
                    l.token = leaseTokenOf(a);
                    l.deadlineMs = jobLeaseDeadlineMs(leaseStartMs, config.jobTimeoutMs,
                        a.has_deadline ? a.deadline : 0, clock.nowMs, clock.nowWallMs);
                    l.expiresAtMs = jobLeaseExpiryMs(leaseStartMs, config.jobTimeoutMs,
                        a.has_deadline ? a.deadline : 0, clock.nowMs, clock.nowWallMs);
                    l.hasCommandRetry = true;
                    l.commandRetry = commandRetry;
                    l.stats = ctl;
                    l.cancel = retryCancel;
                    leaseId = transport.registerJobLease(a.jobKey.value, l);
                    leased[leaseId] = a.jobKey.value;
                }
                busy++;
                // The parsed response is dropped below; each job subtree
                // goes to exactly one handler thread.
                tickets.put(Ticket(false, assumeIsolated(j), leaseId));
            }
        }
        // The handler settled the job itself: its command's outcome goes
        // through the same settle kernel.
        void settledByHandler(ref Command cmd)
        {
            auto p = Pending(cmd);
            final switch (cmd.outcome)
            {
            case CommandOutcome.applied:
                settleCommand(p, SettleEvent.send, SettleEvent.ackOk);
                break;
            // Sent, and the thread died before it ended: may be applied.
            case CommandOutcome.pending:
            case CommandOutcome.unknown:
                ctl.count!"outcomeUnknown";
                settleCommand(p, SettleEvent.send, SettleEvent.errorAfterSend);
                break;
            case CommandOutcome.failed:
                ctl.count!"actionFailures";
                settleCommand(p, SettleEvent.send, SettleEvent.ackRejected);
                break;
            case CommandOutcome.doneOnRetry: // counted by the client
                settleCommand(p, SettleEvent.send, SettleEvent.ackRejected);
                break;
            }
        }
        void handle(ref Event ev)
        {
            final switch (ev.kind)
            {
            case Event.Kind.retired:
                retiring--;
                ctl.poolShrank(live + retiring, 0);
                return;
            case Event.Kind.aborted:
                // The thread died holding a job: free its slot and count
                // the job as left (the engine hands it out again after its
                // timeout), unless the handler had already sent a terminal
                // command for it: then that command's outcome is counted.
                // The pool replaces the thread when needed.
                busy--;
                live--;
                ctl.count!"handlerAborts";
                if (ev.command.byHandler) settledByHandler(ev.command);
                else
                {
                    released(ev.command.leaseId);
                    ctl.count!"left";
                }
                ctl.poolShrank(live + retiring, 0);
                return;
            case Event.Kind.handled:
                busy--;
                if (ev.command.byHandler)
                {
                    settledByHandler(ev.command);
                    return;
                }
                if (ev.command.kind == JobAction.Kind.leave || !ev.command.path.length)
                {
                    // Without a path the command could not even be built
                    // (counted by the handler).
                    released(ev.command.leaseId);
                    if (ev.command.kind == JobAction.Kind.leave) ctl.count!"left";
                    return;
                }
                auto fresh = Pending(ev.command);
                const key = ev.command.jobKey;
                if (ev.command.leaseId)
                {
                    const lease = transport.jobLeaseById(key, ev.command.leaseId);
                    fresh.deadlineMs = lease.deadlineMs;
                    fresh.expiresAtMs = lease.expiryMs;
                }
                // This is the job's one automatic command, so it settles
                // the lease. A lost lease (the job's timeout passed) or one
                // the handler settled is never settled again.
                if (!transport.settleJobLease(key, ev.command.leaseId))
                {
                    jobCommandLog(logLevel, LogLevel.warn, leaseNotHeldMessage(key, ev.command.path));
                    ctl.count!"actionFailures";
                    settleCommand(fresh, SettleEvent.errorBeforeSend, SettleEvent.abandon);
                    return;
                }
                send(nextTag++, fresh);
                return;
            case Event.Kind.http:
                if (ev.http.tag == activationTag)
                {
                    activated(ev.http);
                    return;
                }
                auto p = ev.http.tag in inFlight;
                if (p is null) return;
                auto pending = *p;
                inFlight.remove(ev.http.tag);
                const key = pending.command.jobKey;
                const kind = commandKind(pending.command.kind);
                try
                {
                    transport.checked(ev.http);
                    transport.recordOutcome(null, true, SignalClass.exempt);
                    settleCommand(pending, SettleEvent.send, SettleEvent.ackOk);
                }
                catch (Exception caught)
                {
                    Exception e = caught;
                    // A pool retry that could not go out before the lease
                    // deadline was never sent: report the rejection.
                    // A missing pre-send hook (libcurl < 7.80) is permanent:
                    // let it end normally with its upgrade diagnostic.
                    import camunda.retry : sendHookMissingReason;
                    if (cast(SendDeadlineException) e && pending.poolRejections > 0 && pending.attempt == 1
                        && sendHookMissingReason(e) is null)
                        e = new PoolRejectedException("transport pool full: the lease deadline passed before the retry could be sent");
                    if (cast(PoolRejectedException) e)
                    {
                        // Rejected locally by a full transport pool: never
                        // sent, so not a wire attempt (`attempt` stays). Retry while it would
                        // go out before the lease deadline
                        // (transport.pool-rejected-command).
                        import camunda.contract : PoolCallKind, poolRejectionStep;
                        const now = clock.nowMs;
                        const dl = pending.expiresAtMs == long.max || pending.expiresAtMs < 0 ? 0 : pending.expiresAtMs;
                        const d = poolRejectionStep(PoolCallKind.jobCommand, ++pending.poolRejections,
                            now < 0 ? 0 : now, dl, retry.baseDelayMs, retry.maxDelayMs);
                        if (d.action == RetryAction.retry)
                        {
                            pending.dueMs = now + d.delayMs;
                            retrying[ev.http.tag] = pending;
                            return;
                        }
                    }
                    // The job-command retry rule (#84): see
                    // `decideJobCommand`. This is the only retry loop
                    // for them: the submit path does not retry.
                    long delay = backoffDelayMs(retry, pending.attempt - 1);
                    version (unittest) if (fixedRetryDelayMs >= 0) delay = fixedRetryDelayMs;
                    const d = decideJobCommand(e, pending.attempt, retry.maxAttempts, kind, pending.command.fenced,
                        commandRetry, clock.nowMs + delay, pending.deadlineMs, pending.unknownSeen);
                    if (d.action == RetryAction.done)
                    {
                        transport.recordOutcome(null, false, SignalClass.exempt); // no 2xx: auth unconfirmed
                        logDoneOnRetry(logLevel, key, kind, e);
                        ctl.count!"doneOnRetry";
                        // Final, but not a confirmed completion.
                        settleCommand(pending, SettleEvent.send, SettleEvent.ackRejected);
                        return;
                    }
                    if (isUnknownOutcome(e)) pending.unknownSeen = true;
                    if (d.action == RetryAction.retry)
                    {
                        pending.attempt = d.nextAttempt;
                        // Like the blocking path, only a command given up
                        // on counts as backpressure.
                        pending.dueMs = clock.nowMs + delay;
                        retrying[ev.http.tag] = pending;
                        return;
                    }
                    transport.recordOutcome(e, false, SignalClass.exempt);
                    // No failJob either way: the engine could not take this
                    // command, so it would not take a failJob either.
                    if (isBudgetSpent(d, pending.attempt, retry.maxAttempts))
                    {
                        jobCommandLog(logLevel, LogLevel.warn, retriesExhaustedMessage(key, kind, pending.attempt));
                        if (pending.unknownSeen) ctl.count!"outcomeUnknown";
                        else ctl.count!"actionFailures";
                    }
                    else if (pending.unknownSeen)
                    {
                        // An earlier attempt may have landed: same as the
                        // blocking path, whatever the last error was.
                        jobCommandLog(logLevel, LogLevel.warn, sinkUnknownOutcomeWarning(key, kind,
                            // A retry dropped at its latest send time, or
                            // rejected by a full pool, was never sent.
                            cast(SendDeadlineException) e || cast(PoolRejectedException) e
                                ? pending.attempt - 1 : pending.attempt, e));
                        ctl.count!"outcomeUnknown";
                    }
                    else if (isDefiniteJobCommandFailure(e))
                    {
                        jobCommandLog(logLevel, LogLevel.warn, definiteFailureMessage(key, kind, e));
                        ctl.count!"actionFailures";
                    }
                    else if (reportCommandFailure(pending.command.path, e, warnEnabled(logLevel)))
                        ctl.count!"outcomeUnknown";
                    else ctl.count!"actionFailures";
                    settleCommand(pending, SettleEvent.send,
                        pending.unknownSeen || isUnknownOutcome(e) ? SettleEvent.errorAfterSend : SettleEvent.ackRejected);
                }
                return;
            }
        }

        foreach (_; 0 .. coreThreads) grow();
        // Last time every live thread had a job (or the pool last changed).
        long lastFullMs = clock.nowMs;
        for (;;)
        {
            Event ev;
            while (events.tryTake(ev)) handle(ev);
            const now = clock.nowMs;
            // No retry is sent once the shutdown deadline is reached: the
            // timeout below reports it as not applied, never as sent.
            const pastDeadline = (ctl.stopping || fatal !is null) && stopDeadlineMs != long.max
                && now >= stopDeadlineMs;
            foreach (tag; retrying.keys)
                if (!pastDeadline && retrying[tag].dueMs <= now)
                {
                    auto p = retrying[tag];
                    retrying.remove(tag);
                    // Re-check the lease bound at dispatch: a late loop
                    // must not send an unfenced retry past it. Read the
                    // clock per retry: earlier sends in this batch take time.
                    if (!jobCommandRetryAllowedAt(commandKind(p.command.kind), p.command.fenced,
                            p.unknownSeen, commandRetry, clock.nowMs, p.deadlineMs))
                    {
                        jobCommandLog(logLevel, LogLevel.warn, unknownOutcomeMessage(p.command.jobKey,
                            commandKind(p.command.kind), p.attempt - 1));
                        ctl.count!"outcomeUnknown";
                        settleCommand(p, SettleEvent.send, SettleEvent.errorAfterSend);
                        continue;
                    }
                    send(tag, p);
                }
            // Join retirees that have exited (they left their slot already).
            if (handlers.length > live + retiring) pruneFinished(handlers);
            // Threads still retiring keep their slot until they exit.
            while (busy > live && live + retiring < maxThreads) grow();
            if (busy >= live) lastFullMs = now;
            else if (live > coreThreads && now - lastFullMs >= idleTimeout)
            {
                // Retire the threads that were not needed for a whole idle
                // period. A retire ticket is the signal; idle threads take
                // it, busy ones only after their job.
                const target = max(coreThreads, busy);
                const n = live - target;
                foreach (_; 0 .. n) tickets.put(Ticket(true));
                live = target;
                retiring += n;
                ctl.poolShrank(live + retiring, n);
                lastFullMs = now;
            }
            const stopping = ctl.stopping || fatal !is null;
            if (stopping && !activating && slots.inFlight == 0) break;
            if (stopping && stopDeadlineMs == long.max) stopDeadlineMs = now + shutdownTimeout;
            if (stopping && now >= stopDeadlineMs)
            {
                // Bounded drain: report what is still held, do not hang.
                // Each held job is reported exactly once: a command already
                // sent has an unknown outcome, a command waiting for its
                // retry was not applied, and the rest (handlers still
                // running, jobs still queued) is unaccounted. No dispatcher
                // is left to read a late response, so none is counted twice.
                // A queued retry whose earlier attempt had an unknown
                // outcome may have landed: it counts as unknown, not as
                // not applied.
                // A command still queued for a pool slot was never sent:
                // abandon the run first (its cancellation fires; a handler
                // that takes a ticket from now on sees the flag and skips
                // it), have the pools deliver those commands as not sent
                // now, and account them like a command waiting for its
                // retry: not applied, unless an earlier attempt's outcome
                // was unknown. Other events are left in the queue.
                ctl.abandon();
                transport.sweepCancelled();
                {
                    Event[] other;
                    Event q;
                    while (events.tryTake(q))
                    {
                        // An activation still queued for a long-poll slot
                        // never reached the server: it leased no jobs, so
                        // it is not an abandoned activation.
                        if (q.kind == Event.Kind.http && q.http.neverSent
                            && q.http.tag == activationTag && activating)
                        {
                            activating = false;
                            continue;
                        }
                        if (q.kind == Event.Kind.http && q.http.neverSent)
                            if (auto p = q.http.tag in inFlight)
                            {
                                retrying[q.http.tag] = *p;
                                inFlight.remove(q.http.tag);
                                continue;
                            }
                        other ~= q;
                    }
                    foreach (ref o; other) events.put(o);
                }
                size_t retryUnknown;
                foreach (ref p; retrying) if (p.unknownSeen) retryUnknown++;
                const drained = drainAccounting(slots.inFlight, inFlight.length + retryUnknown,
                    retrying.length - retryUnknown);
                const warn = warnEnabled(transport.config.logLevel);
                foreach (p; inFlight) reportAbandonedCommand(p.command.path, true, warn);
                foreach (p; retrying) reportAbandonedCommand(p.command.path, p.unknownSeen, warn);
                // The settle kernel frees their slots; their leases are
                // dropped too (no handler holds them).
                foreach (ref p; inFlight) settleCommand(p, SettleEvent.send, SettleEvent.errorAfterSend);
                foreach (ref p; retrying)
                    if (p.unknownSeen) settleCommand(p, SettleEvent.send, SettleEvent.errorAfterSend);
                    else settleCommand(p, SettleEvent.errorBeforeSend, SettleEvent.abandon);
                inFlight = null;
                retrying = null;
                if (drained.unknown > 0) ctl.count!"outcomeUnknown"(drained.unknown);
                if (drained.notApplied > 0) ctl.count!"actionFailures"(drained.notApplied);
                if (drained.unaccounted > 0) ctl.count!"unaccounted"(drained.unaccounted);
                // An activation long poll may outlast the timeout; the jobs
                // it returns are not seen here, so record the request.
                if (activating) ctl.count!"abandonedActivations";
                abandoned = true;
                break;
            }
            // Activate when enough capacity is free, unless queued jobs wait
            // for slots that retiring threads still hold.
            const wanted = !stopping && !activating && shouldRepoll(slots)
                && admitsRpc(aimd, RpcKind.activate, slots.inFlight)
                && !(busy > live && retiring > 0);
            // An auth hold ends at its deadline or as soon as any request of
            // the client clears the auth window (checked every stopPollMs).
            if (authHoldUntilMs != 0 && (now >= authHoldUntilMs || transport.authWindowOpen()))
                authHoldUntilMs = 0;
            if (wanted && pollTick().ready && authHoldUntilMs == 0) activate();

            // Wait for the next event, bounded by the next deadline on the
            // injected clock: idle retirement, a command retry, or the
            // next activation.
            long deadline = long.max;
            if (live > coreThreads && busy < live) deadline = min(deadline, lastFullMs + idleTimeout);
            foreach (p; retrying) deadline = min(deadline, p.dueMs);
            deadline = min(deadline, stopDeadlineMs);
            // `stop` sends no event: look for it now and then (also while
            // idle or backing off), so the worker stops on time.
            if (!stopping) deadline = min(deadline, now + stopPollMs);
            // Read again: a failed `activate` paces the next one.
            const pollDueMs = pollSinceMs + pollTick().minMs;
            if (wanted && !activating) deadline = min(deadline, max(now + 1, max(pollDueMs, authHoldUntilMs)));
            version (unittest) if (wanted && !activating && pollDueMs > now)
            {
                import core.atomic : atomicStore;
                // Clock time: for the live clock (the only one tests read
                // this with) `nowMs` is `monoNowMs`, so no rebasing needed.
                atomicStore(ctl.backoffRetryAtMono, pollDueMs);
                ctl.count!"backoffWaits";
            }
            const got = deadline == long.max ? events.take(ev) : takeUntil(events, ev, clock, deadline);
            if (got) handle(ev);
        }
        if (fatal !is null) throw fatal;
    }

    private string activationBody(int count)
    {
        auto req = JobActivationRequest.initEmpty();
        req.type(config.jobType);
        req.maxJobsToActivate(count);
        req.timeout(config.jobTimeoutMs);
        req.requestTimeout(config.requestTimeoutMs);
        req.worker(config.workerName);
        if (config.fetchVariables.length) req.fetchVariable(config.fetchVariables);
        if (!config.tenantFilter.isNull) req.tenantFilter(config.tenantFilter.get);
        // With `ASSIGNED` the engine ignores tenant ids, so none are sent
        // (also none that come from `CAMUNDA_TENANT_IDS`).
        const assigned = !config.tenantFilter.isNull && config.tenantFilter.get == TenantFilterEnum.ASSIGNED;
        if (config.tenantIds.length && !assigned)
        {
            TenantId[] ids;
            foreach (t; config.tenantIds) ids ~= TenantId.assumeExists(t);
            req.tenantIds(ids);
        }
        if (config.withLease) req.withLease(true);
        return client.withDefaultJobTenants(req.toJson()).toString();
    }

    private static JobAction callPlain(Job job, JobHandler handler)
    {
        return handler(job);
    }

    /// Take from `ch` until `clock` reaches `deadlineMs`. On the live
    /// clock this is a plain timed wait; an injected clock is waited on in
    /// short `clock.sleep` slices, so it decides when the deadline has
    /// passed.
    private static bool takeUntil(T)(Chan!T ch, out T v, Clock clock, long deadlineMs)
    {
        import camunda.clock : LiveClock;
        enum sliceMs = 5;
        const live = cast(LiveClock) clock !is null;
        for (;;)
        {
            if (ch.tryTake(v)) return true;
            const left = deadlineMs - clock.nowMs;
            if (left <= 0) return false;
            if (live)
            {
                if (ch.takeFor(v, left)) return true;
            }
            else clock.sleep(left < sliceMs ? left : sliceMs);
        }
    }

    /// Join and drop the handles of threads that have retired.
    /// Returns how many were reaped.
    private static int pruneFinished(ref JoinHandle[] handlers)
    {
        JoinHandle[] keep;
        int reaped;
        foreach (ref h; handlers)
        {
            if (h.running) keep ~= h;
            else
            {
                h.join(false); // a thread that died was already reported
                reaped++;
            }
        }
        handlers = keep;
        return reaped;
    }
}

/// How often (ms) the dispatcher checks for `stop` while it holds jobs.
private enum long stopPollMs = 100;

/// Sleep `jitterMs` through `clock` in `stopPollMs` slices, checking
/// `cancelled` before each slice. Returns false (at once) when cancelled.
private bool startupWait(C)(C clock, long jitterMs, scope bool delegate() @safe cancelled)
{
    const deadline = clock.nowMs + jitterMs;
    for (;;)
    {
        if (cancelled()) return false;
        const left = deadline - clock.nowMs;
        if (left <= 0) return true;
        clock.sleep(left < stopPollMs ? left : stopPollMs);
    }
}

unittest // stop during the startup jitter returns promptly, without activating
{
    import camunda.clock : TestClock;
    auto clock = new TestClock;
    int checks;
    assert(!startupWait(clock, 30_000, () => ++checks > 3));
    assert(clock.nowMs <= 3 * stopPollMs, "stop was not seen during the jitter");
}

unittest // without a stop, the full jitter elapses before the first activation
{
    import camunda.clock : TestClock;
    auto clock = new TestClock;
    assert(startupWait(clock, 1_234, () => false));
    assert(clock.nowMs == 1_234);
    assert(startupWait(clock, 0, () => false) && clock.nowMs == 1_234);
}

/// A job for a handler thread, or the signal to retire.
private struct Ticket
{
    bool retire;
    Isolated!JSONValue job;
    ulong leaseId; // the job's lease on the transport (0: none)
}

/// The engine call that settles a job once its handler returned (none for
/// `leave`, or when the call could not be built: `path` is empty then).
private struct Command
{
    JobAction.Kind kind;
    string path;
    string body_;
    string jobKey;
    bool fenced; // carries a job lease token
    ulong leaseId; // the activation's lease on the transport (0: none)
    /// The handler already settled the job itself: send nothing, count
    /// nothing more, count `outcome`, and free the slot.
    bool byHandler;
    /// For `byHandler`: how the handler's command ended.
    CommandOutcome outcome;

    /// Mark the job as settled by the handler's own `kind` command.
    void settledByHandler(JobAction.Kind kind, CommandOutcome outcome)
    {
        this.kind = kind;
        byHandler = true;
        this.outcome = outcome;
    }
}

/// Tests: when > 0, the dispatcher's submit throws (as a closing client
/// does) from this attempt on. Thread-local: set on the thread that runs
/// the worker.
version (unittest) private uint failSubmitFromAttempt;
version (unittest) private uint poolRejectSubmits; // reject this many submits as a full pool

/// The job command a `JobAction.Kind` sends (`leave` sends none).
private JobCommandKind commandKind(JobAction.Kind kind)
{
    final switch (kind)
    {
    case JobAction.Kind.fail: return JobCommandKind.fail;
    case JobAction.Kind.error: return JobCommandKind.throwError;
    case JobAction.Kind.complete, JobAction.Kind.leave: return JobCommandKind.complete;
    }
}

/// What the dispatcher reacts to.
private struct Event
{
    enum Kind { handled, retired, http, aborted }
    Kind kind;
    Command command; // handled
    HttpResult http; // http
}

/// A command and how often it was sent.
private struct Pending
{
    Command command;
    uint attempt = 1; // the wire attempt being sent (from the kernel's `nextAttempt`)
    long dueMs; // when retrying: when to send it again
    long deadlineMs = long.max; // the bound for retries (monotonic), long.max if unknown
    long expiresAtMs = long.max; // when the lease runs out (monotonic), long.max if unknown
    bool unknownSeen; // an attempt's outcome was unknown
    long poolRejections; // local transport pool rejections (nothing sent)
    // The command's settle lifecycle: frees the slot and counts completion.
    CommandSettle settle = CommandSettle.make(SettleTransport.rest);
}

/// Hands the engine's results to the dispatcher.
private final class EventSink : HttpSink
{
    private Chan!Event events;
    this(Chan!Event events) { this.events = events; }
    override void deliver(HttpResult r)
    {
        Event e;
        e.kind = Event.Kind.http;
        e.http = r;
        events.put(e);
    }
}

/// One handler thread: take parsed jobs until the channel closes or a
/// retire ticket comes, run the handler, and hand the resulting engine
/// call back to the dispatcher (which sends it). It makes no engine call
/// itself.
private void handlerLoop(Ctx)(Chan!Ticket tickets, Chan!Event events,
    ThreadSafe!CamundaClient client, ThreadSafe!WorkerControl control, long gen,
    JobAction function(Job, Ctx) @safe handler, Ctx context)
{
    auto c = client.get;
    auto ctl = control.get;
    // Commands this thread's handlers send stop retrying at this run's
    // shutdown deadline, even when overlapping activations of a job make
    // the lease lookup by key ambiguous (#94).
    import camunda.transport : setThreadRetryCancellation;
    setThreadRetryCancellation(new RunRetryCancellation(ctl, gen));
    scope (exit) setThreadRetryCancellation(null);
    version (unittest) import core.atomic : atomicOp;
    version (unittest) scope (exit) atomicOp!"+="(ctl.handlerExits, 1);
    Ticket t;
    while (tickets.take(t))
    {
        // After a shutdown timeout, a ticket taken during or after the
        // drain is already counted in `unaccounted`: do not run it.
        if (ctl.abandonedRun(gen))
        {
            if (t.leaseId)
            {
                // Not run: drop its lease (the dispatcher may be gone).
                auto a = ActivatedJobResult.fromJson(t.job.take);
                if (a.has_jobKey) c.transport.forgetJobLease(a.jobKey.value, t.leaseId);
            }
            return;
        }
        Event done;
        if (t.retire)
        {
            done.kind = Event.Kind.retired;
            events.put(done); // wake the dispatcher to reuse the slot
            return;
        }
        // If anything escapes (an `Error`: the thread dies), tell the
        // dispatcher, so the job's slot is freed and accounted for.
        bool reported;
        Job job;
        scope (exit) if (!reported)
        {
            Event aborted;
            aborted.kind = Event.Kind.aborted;
            aborted.command.jobKey = jobKeyOf(job);
            aborted.command.leaseId = t.leaseId;
            if (job._ledger !is null && job._ledger.terminal)
                aborted.command.settledByHandler(job._ledger.kind, job._ledger.outcome);
            events.put(aborted);
        }
        // A handler that outlives a shutdown timeout drops its own lease
        // once it returns: nobody else settles it (see `run`). An aborted
        // handler (an `Error` escaped) can issue no more commands, so its
        // lease goes too, before the aborted event is published: a shutdown
        // that drains events in between must not leave it registered.
        scope (exit) if ((!reported || ctl.abandonedRun(gen)) && t.leaseId)
            c.transport.forgetJobLease(jobKeyOf(job), t.leaseId);
        job.raw = ActivatedJobResult.fromJson(t.job.take);
        job._clock = c.clock;
        job._client = client;
        job._control = control;
        import camunda.transport : clearJobCommandFailures;
        clearJobCommandFailures();
        job._ledger = new CommandLedger(gen, t.leaseId);
        JobAction action;
        auto outcome = HandlerOutcome.returned;
        bool threw;
        try action = handler(job, context);
        catch (Exception e)
        {
            import camunda.transport : isJobCommandFailureFor, isUnknownJobCommandFailureFor;
            threw = true;
            // A command the handler sent itself is counted by its ledger.
            // After a shutdown timeout the job is already counted as
            // unaccounted: a (cancelled) command failure is not counted again.
            const own = job._ledger.terminal || ctl.abandonedRun(gen);
            if (isJobCommandFailureFor(e, jobKeyOf(job)))
            {
                // The SDK's own job command for this job failed (it was
                // already retried per the job-command rule, and warned
                // about if it may have landed).
                if (own) {}
                else if (isUnknownJobCommandFailureFor(e, jobKeyOf(job))) ctl.count!"outcomeUnknown";
                else ctl.count!"actionFailures";
                outcome = HandlerOutcome.commandError;
            }
            else
            {
                ctl.count!"handlerExceptions";
                action = actionForHandlerException(e, outcome);
            }
        }
        HandlerDecision decision;
        action = automaticAction(action, outcome, job._ledger.terminal, job.retries, decision);
        done.kind = Event.Kind.handled;
        if (job._ledger.terminal)
        {
            // The handler settled the job itself: no automatic command.
            if (decision.reason == HandlerReason.skipLedger && debugEnabled(c.transport.config.logLevel))
                reportSkippedCommand(job.key, job._ledger.kind, threw);
            done.command.settledByHandler(job._ledger.kind, job._ledger.outcome);
        }
        else try done.command = command(job, action);
        catch (Exception e)
        {
            ctl.count!"actionFailures";
            done.command = Command(JobAction.Kind.complete); // no path: the dispatcher drops the job
            done.command.jobKey = jobKeyOf(job);
            done.command.leaseId = t.leaseId;
        }
        done.command.leaseId = t.leaseId;
        reported = true;
        events.put(done);
    }
}

/// The key of `job`, or null when it has none.
private string jobKeyOf(const ref Job job)
{
    return job.raw.has_jobKey ? job.raw.jobKey.value : null;
}

/// The job lease token of an activated job: only a non-empty string counts
/// (`jobLeaseToken: null` means the job is not fenced).
private string leaseTokenOf(const ActivatedJobResult a)
{
    if (a.raw.type != JSONType.object) return null;
    if (auto p = "jobLeaseToken" in a.raw.objectNoRef)
        if (p.type == JSONType.string) return p.str;
    return null;
}

/// Log a failed job command at warn level (no stack trace). Returns
/// whether its outcome is unknown (it may have been applied). No `failJob`
/// follows either way.
private bool reportCommandFailure(string path, Exception e, bool warn)
{
    import camunda.retry : isUnknownOutcome;
    import camunda.safeio : stdErr;
    const msg = commandFailureMessage(path, e);
    if (warn)
    {
        try stdErr.writeln(msg);
        catch (Exception) {}
    }
    return isUnknownOutcome(e);
}

/// How the jobs still held at a shutdown timeout are reported: each in
/// exactly one bucket. `held` counts every held slot, which includes the
/// jobs whose command was sent (`sent`) or waits for a retry (`waiting`).
private struct Drained
{
    long unknown;     /// sent, no answer: the outcome is unknown
    long notApplied;  /// waiting for a retry: the last attempt was not applied
    long unaccounted; /// still with a handler or queued for one
}

/// ditto
private Drained drainAccounting(long held, size_t sent, size_t waiting) pure nothrow @nogc
{
    Drained d;
    d.unknown = cast(long) sent;
    d.notApplied = cast(long) waiting;
    const commands = d.unknown + d.notApplied;
    d.unaccounted = held > commands ? held - commands : 0;
    return d;
}

unittest // every held job lands in exactly one bucket
{
    auto d = drainAccounting(5, 2, 1);
    assert(d.unknown == 2 && d.notApplied == 1 && d.unaccounted == 2);
    d = drainAccounting(0, 0, 0);
    assert(d.unknown == 0 && d.notApplied == 0 && d.unaccounted == 0);
    d = drainAccounting(3, 0, 0);
    assert(d.unknown == 0 && d.notApplied == 0 && d.unaccounted == 3);
    d = drainAccounting(1, 1, 0);
    assert(d.unknown == 1 && d.unaccounted == 0);
}

/// When an activation went out, on the worker's clock: its send time
/// (`sentAtMono`, `monoNowMs`; 0 when the backend does not report it)
/// carried over to the clock by its age, never before it was submitted
/// (`submittedMs`) nor after now. Falls back to `submittedMs`.
long activationSendClockMs(long submittedMs, long nowMs, long nowMono, long sentAtMono) pure nothrow @nogc
{
    import camunda.transport : sendClockMs;
    return sendClockMs(submittedMs, nowMs, nowMono, sentAtMono);
}

unittest
{
    // Queued 5 s for a slot, sent 1 s ago: the lease starts at the send.
    assert(activationSendClockMs(1_000, 7_000, 50_000, 49_000) == 6_000);
    // No send time reported: when it was submitted.
    assert(activationSendClockMs(1_000, 7_000, 50_000, 0) == 1_000);
    // Never before submission (clock skew between the two clocks).
    assert(activationSendClockMs(1_000, 7_000, 50_000, 40_000) == 1_000);
    // A send time in the future of `nowMono` is ignored.
    assert(activationSendClockMs(1_000, 7_000, 50_000, 60_000) == 1_000);
}

/// A job's lease deadline on the monotonic clock: the local bound
/// (activation sent + job timeout), or the engine's `deadline` (wall-clock
/// epoch ms, `<= 0` when absent) converted to the monotonic clock, if that
/// is earlier. The result is never later than either.
long jobLeaseDeadlineMs(long activationSentMs, long jobTimeoutMs, long engineDeadlineWallMs,
    long nowMs, long nowWallMs) pure nothrow @nogc
{
    import std.algorithm.comparison : min;
    long d = activationSentMs + jobTimeoutMs;
    if (engineDeadlineWallMs > 0) d = min(d, nowMs + (engineDeadlineWallMs - nowWallMs));
    return d;
}

unittest
{
    // No engine deadline: the local bound.
    assert(jobLeaseDeadlineMs(1_000, 60_000, 0, 1_050, 5_000_000) == 61_000);
    // An earlier engine deadline wins, converted from wall to monotonic.
    assert(jobLeaseDeadlineMs(1_000, 60_000, 5_000_300, 1_050, 5_000_000) == 1_350);
    // A later engine deadline never extends the local bound.
    assert(jobLeaseDeadlineMs(1_000, 60_000, 5_900_000, 1_050, 5_000_000) == 61_000);
}

/// When a job's lease runs out, on the monotonic clock: the engine's
/// `deadline` (wall-clock epoch ms, `<= 0` when absent), kept within what is
/// certain whatever the two wall clocks say: the engine activated the job
/// after the activation was sent and before its answer was handled (`nowMs`).
/// Without a `deadline`, the later end, so a job still held is not refused.
long jobLeaseExpiryMs(long activationSentMs, long jobTimeoutMs, long engineDeadlineWallMs,
    long nowMs, long nowWallMs) pure nothrow @nogc
{
    import std.algorithm.comparison : max, min;
    const last = nowMs + jobTimeoutMs;
    if (engineDeadlineWallMs <= 0) return last;
    return max(activationSentMs + jobTimeoutMs, min(last, nowMs + (engineDeadlineWallMs - nowWallMs)));
}

unittest
{
    // A 30 s long poll with a 10 s timeout, activated 1 s before the answer.
    assert(jobLeaseExpiryMs(1_000, 10_000, 5_009_000, 31_000, 5_000_000) == 40_000);
    assert(jobLeaseExpiryMs(1_000, 10_000, 0, 31_000, 5_000_000) == 41_000);
    // Skewed wall clocks, either way.
    assert(jobLeaseExpiryMs(1_000, 10_000, 4_000_000, 31_000, 5_000_000) == 11_000);
    assert(jobLeaseExpiryMs(1_000, 10_000, 6_000_000, 31_000, 5_000_000) == 41_000);
}

/// Warn about a job command given up on at a shutdown timeout.
private void reportAbandonedCommand(string path, bool sent, bool warn)
{
    import camunda.safeio : stdErr;
    if (!warn) return;
    const msg = sent
        ? "camunda worker: WARN shutdown timeout with the command in flight; outcome unknown, the job may have completed, otherwise it will time out and be re-activated: POST " ~ path
        : "camunda worker: WARN shutdown timeout before the command's retry; not applied, the job will time out and be re-activated: POST " ~ path;
    try stdErr.writeln(msg);
    catch (Exception) {}
}

/// Whether `level` lets debug messages through.
private bool debugEnabled(LogLevel level) pure nothrow @nogc
{
    return level == LogLevel.debug_ || level == LogLevel.trace;
}

unittest
{
    assert(!debugEnabled(LogLevel.info));
    assert(debugEnabled(LogLevel.debug_));
    assert(debugEnabled(LogLevel.trace));
}

/// The debug message for an automatic command skipped because the handler
/// already sent a terminal command for the job.
private string skippedCommandMessage(string jobKey, JobAction.Kind sent, bool threw)
{
    import std.conv : to;
    return "camunda worker: DEBUG job " ~ jobKey ~ ": the handler already sent " ~ sent.to!string
        ~ "; skipping the automatic " ~ (threw ? "failJob after its exception" : "command after it returned");
}

unittest
{
    import std.algorithm.searching : canFind;
    assert(skippedCommandMessage("1", JobAction.Kind.fail, true).canFind("skipping the automatic failJob"));
    assert(skippedCommandMessage("1", JobAction.Kind.complete, false).canFind("already sent complete"));
}

private void reportSkippedCommand(string jobKey, JobAction.Kind sent, bool threw)
{
    import camunda.safeio : stdErr;
    try stdErr.writeln(skippedCommandMessage(jobKey, sent, threw));
    catch (Exception) {}
}

/// Whether `level` lets warnings through (`off` and `error` suppress them).
private bool warnEnabled(LogLevel level) pure nothrow @nogc
{
    return level != LogLevel.off && level != LogLevel.error;
}

unittest
{
    assert(!warnEnabled(LogLevel.off));
    assert(!warnEnabled(LogLevel.error));
    assert(warnEnabled(LogLevel.warn));
    assert(warnEnabled(LogLevel.info));
    assert(warnEnabled(LogLevel.trace));
}

/// The warning for a failed job command.
private string commandFailureMessage(string path, Exception e)
{
    import camunda.retry : isUnknownOutcome;
    if (auto api = cast(ApiException) e)
        if (api.status == 404)
            return "camunda worker: WARN job not found (already completed, failed or timed out): POST " ~ path;
    if (isUnknownOutcome(e))
        return "camunda worker: WARN outcome unknown; the job may have completed, otherwise it will time out "
            ~ "and be re-activated: POST " ~ path ~ " (" ~ failureSummary(e) ~ ")";
    return "camunda worker: WARN job command failed: POST " ~ path ~ " (" ~ failureSummary(e) ~ ")";
}

/// The warning when a sink-delivered failure stops a command after an
/// earlier unknown outcome. A close delivered through the sink (refused,
/// queued or abandoned retry) names the shutdown, not "unfenced" (#91).
private string sinkUnknownOutcomeWarning(string key, JobCommandKind kind, uint attempts, Exception e)
{
    import camunda.retry : sendHookMissingReason;
    auto reason = closingReason(e);
    if (reason is null) reason = sendHookMissingReason(e);
    return reason is null ? unknownOutcomeMessage(key, kind, attempts)
        : unknownOutcomeMessage(key, kind, attempts, reason);
}

unittest
{
    import std.algorithm.searching : canFind;
    import camunda.http : engineClosedError;
    import camunda.errors : RequestAbandonedException;
    foreach (e; [cast(Exception) new CamundaException(engineClosedError), new RequestAbandonedException("x")])
    {
        auto w = sinkUnknownOutcomeWarning("1", JobCommandKind.complete, 2, e);
        assert(w.canFind("the client is closing") && !w.canFind("unfenced"), w);
    }
    auto w = sinkUnknownOutcomeWarning("1", JobCommandKind.fail, 2, new ApiException(503, "x"));
    assert(w.canFind("unfenced"), w);
}

/// Why a retry was not sent, safe to log: the known shutdown text, else
/// only `failureSummary` (a raw message may carry secrets or control
/// characters).
private string retryNotSentReason(Exception e)
{
    import camunda.http : engineClosedError;
    return "retry not sent: " ~ (e.msg == engineClosedError ? engineClosedError : failureSummary(e));
}

unittest
{
    import std.algorithm.searching : canFind;
    import camunda.http : engineClosedError;
    assert(retryNotSentReason(new CamundaException(engineClosedError)).canFind(engineClosedError));
    auto leak = retryNotSentReason(new CamundaException("token=secret\nFAKE LOG"));
    assert(!leak.canFind("secret") && !leak.canFind("\n") && leak.canFind("CamundaException"), leak);
}

/// Safe metadata for a failure: the exception type and, for API errors,
/// the HTTP status. Never the message, which can echo response bodies or
/// token-endpoint errors and carry control characters into the log.
private string failureSummary(Exception e)
{
    import std.conv : to;
    import std.string : lastIndexOf;
    const full = typeid(e).name;
    const dot = full.lastIndexOf('.');
    string name = dot >= 0 ? full[dot + 1 .. $] : full;
    if (auto api = cast(ApiException) e) return name ~ " HTTP " ~ api.status.to!string;
    return name;
}

unittest
{
    import std.algorithm.searching : canFind;
    assert(commandFailureMessage("/jobs/1/completion", new ApiException(404, "")).canFind("job not found"));
    assert(commandFailureMessage("/jobs/1/completion", new ApiException(504, "")).canFind("outcome unknown"));
    assert(commandFailureMessage("/jobs/1/completion", new ApiException(400, "")).canFind("command failed"));
    // Raw messages (response bodies, token errors) never reach the log.
    auto leak = commandFailureMessage("/jobs/1/completion", new ApiException(504, "secret\nFAKE LOG"));
    assert(!leak.canFind("secret") && leak.canFind("ApiException HTTP 504"), leak);
}

/// The engine call for `action` on `job`.
private Command command(const ref Job job, JobAction action)
{
    import std.uri : encodeComponent;
    Command c;
    c.kind = action.kind;
    c.jobKey = job.key;
    c.fenced = job.leaseToken.length > 0;
    const base = "/jobs/" ~ encodeComponent(job.key) ~ "/";
    final switch (action.kind)
    {
    case JobAction.Kind.leave:
        return c;
    case JobAction.Kind.complete:
        auto req = JobCompletionRequest.initEmpty();
        if (action.variables.type != JSONType.null_)
            req.variables(action.variables);
        if (action.hasResult) req.result(action.result);
        if (action.businessId.value.length) req.businessId(action.businessId);
        if (job.leaseToken.length)
            req.jobLeaseToken(JobLeaseToken.assumeExists(job.leaseToken));
        c.path = base ~ "completion";
        c.body_ = req.toJson().toString();
        return c;
    case JobAction.Kind.fail:
        auto req = JobFailRequest.initEmpty();
        if (action.errorMessage.length) req.errorMessage(action.errorMessage);
        if (action.retries >= 0) req.retries(action.retries);
        if (action.retryBackoffMs > 0) req.retryBackOff(action.retryBackoffMs);
        if (action.variables.type != JSONType.null_)
            req.variables(action.variables);
        if (job.leaseToken.length)
            req.jobLeaseToken(JobLeaseToken.assumeExists(job.leaseToken));
        c.path = base ~ "failure";
        c.body_ = req.toJson().toString();
        return c;
    case JobAction.Kind.error:
        auto req = JobErrorRequest.initEmpty();
        req.errorCode(action.errorCode);
        if (action.errorMessage.length) req.errorMessage(action.errorMessage);
        if (action.variables.type != JSONType.null_)
            req.variables(action.variables);
        if (job.leaseToken.length)
            req.jobLeaseToken(JobLeaseToken.assumeExists(job.leaseToken));
        c.path = base ~ "error";
        c.body_ = req.toJson().toString();
        return c;
    }
}

unittest
{
    import std.algorithm.comparison : clamp;
    import std.parallelism : totalCPUs;
    auto cfg = JobWorkerConfig.create("payment-service").maxJobs(20).name("payment-worker");
    assert(cfg.jobType == "payment-service");
    assert(cfg.maxJobsActive == 20);
    assert(cfg.effectiveThreads == clamp(4 * totalCPUs, 1, 20));
    assert(JobWorkerConfig.create("x").maxJobs(1).effectiveThreads == 1);
    assert(JobWorkerConfig.create("x").maxJobs(10_000).effectiveThreads == 4 * totalCPUs);
    assert(cfg.threads(4).effectiveThreads == 4);
    assert(cfg.workerName == "payment-worker");
    auto a = JobAction.completeWith(JSONValue(["paid": JSONValue(true)]));
    assert(a.kind == JobAction.Kind.complete);
}

version (unittest)
{
    /// A fake job API on its own thread. Hands out `total` jobs (retries 3;
    /// every 10th has variable `boom`), long-poll-free; answers completion
    /// and failure. Once every job is completed or failed it sends a summary
    /// on `done`: "completed failed maxOutstanding badFailures", where a bad
    /// failure is one without retries 2 and a message. It serves until
    /// `quit` gets a value. The port goes out first on `port`.
    private void fakeJobServer(int total, Chan!int port, Chan!string done, Chan!int quit)
    {
        fakeJobServerWith(total, 0, port, done, quit);
    }

    /// `fakeJobServer` answering every request `latencyMs` late (without
    /// holding up the others), like an engine behind a slow link. The
    /// summary gets a fifth field, the connections it accepted, and a sixth:
    /// the most completions it held unanswered at once.
    private void fakeJobServerWith(int total, long latencyMs, Chan!int port, Chan!string done, Chan!int quit)
    {
        import camunda.safeio : monoNowMs;
        static struct Reply { size_t conn; long due; string text; bool completion; }
        Reply[] replies;
        int accepted;
        import std.algorithm.comparison : max, min;
        import std.algorithm.searching : canFind, startsWith;
        import std.conv : to;
        import std.format : format;
        import std.socket : TcpSocket, InternetAddress, Socket, SocketSet, SocketOption, SocketOptionLevel;
        import std.string : indexOf, strip, toLower;
        import core.time : msecs;
        auto listener = new TcpSocket();
        scope (exit) listener.close();
        listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
        listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        listener.listen(64);
        port.put((cast(InternetAddress) listener.localAddress).port);
        Socket[] conns;
        string[] pending;
        bool[] dead;
        int handedOut, completed, failed, maxOutstanding, badFailures;
        // Completions received and not yet answered, and the most at once.
        int completionsOpen, peakCompletionsOpen;
        bool reported;
        auto set = new SocketSet();
        int q;
        while (!quit.tryTake(q))
        {
            set.reset();
            set.add(listener);
            foreach (c; conns) set.add(c);
            // Send the replies that are due.
            Reply[] later;
            foreach (r; replies)
                if (r.due <= monoNowMs)
                {
                    conns[r.conn].send(r.text);
                    if (r.completion) completionsOpen--;
                }
                else later ~= r;
            replies = later;
            if (Socket.select(set, null, null, (replies.length ? 1 : 50).msecs) <= 0) continue;
            if (set.isSet(listener))
            {
                accepted++;
                conns ~= listener.accept();
                pending ~= "";
            }
            foreach (i, c; conns)
            {
                if (!set.isSet(c)) continue;
                ubyte[8192] chunk;
                const n = c.receive(chunk[]);
                if (n <= 0) continue;
                pending[i] ~= cast(const(char)[]) chunk[0 .. n];
                for (;;)
                {
                    const end = pending[i].indexOf("\r\n\r\n");
                    if (end < 0) break;
                    const head = pending[i][0 .. end + 4];
                    size_t bodyLen;
                    const cl = head.toLower.indexOf("\r\ncontent-length:");
                    if (cl >= 0)
                    {
                        auto rest = head[cl + 17 .. $];
                        bodyLen = rest[0 .. rest.indexOf("\r\n")].strip.to!size_t;
                    }
                    if (pending[i].length < head.length + bodyLen) break;
                    const body_ = pending[i][head.length .. head.length + bodyLen];
                    pending[i] = pending[i][head.length + bodyLen .. $];
                    string reply = "{}";
                    if (head.startsWith("POST /v2/jobs/activation "))
                    {
                        const want = parseJSON(body_)["maxJobsToActivate"].integer.to!int;
                        string[] jobs;
                        foreach (_; 0 .. min(want, total - handedOut))
                        {
                            handedOut++;
                            jobs ~= format(`{"jobKey":"%d","type":"t","retries":3,"variables":{"boom":%s}}`,
                                handedOut, handedOut % 10 == 0 ? "true" : "false");
                        }
                        import std.array : join;
                        reply = `{"jobs":[` ~ jobs.join(",") ~ `]}`;
                    }
                    const isCompletion = head.canFind("/completion ");
                    if (isCompletion)
                    {
                        completed++;
                        completionsOpen++;
                        peakCompletionsOpen = max(peakCompletionsOpen, completionsOpen);
                    }
                    else if (head.canFind("/failure "))
                    {
                        failed++;
                        auto f = parseJSON(body_);
                        if (!("retries" in f) || f["retries"].integer != 2 || !("errorMessage" in f))
                            badFailures++;
                    }
                    maxOutstanding = max(maxOutstanding, handedOut - completed - failed);
                    replies ~= Reply(i, monoNowMs + latencyMs,
                        format("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s",
                        reply.length, reply), isCompletion);
                    if (!reported && completed + failed == total)
                    {
                        reported = true;
                        done.put(format("%d %d %d %d %d %d", completed, failed, maxOutstanding, badFailures, accepted,
                            peakCompletionsOpen));
                    }
                }
            }
        }
        foreach (c; conns) c.close();
    }

    /// Handlers running right now, and the most seen at once.
    private final class Gauge
    {
        import camunda.safeio : Lock;
        private Lock lock;
        private int now, peak_;
        this() { lock = new Lock; }
        void enter()
        {
            lock.run({
                now++;
                if (now > peak_) peak_ = now;
            });
        }
        void exit() { lock.run({ now--; }); }
        int peak() const { return lock.run(() => peak_); }
    }

    private JobAction gaugedHandler(Job job, ThreadSafe!Gauge gauge)
    {
        gauge.get.enter();
        scope (exit) gauge.get.exit();
        job.clock.sleep(5);
        if (job.variables["boom"].boolean) throw new Exception("boom");
        return JobAction.complete();
    }

    private void stopWhenDone(Chan!string done, Chan!string relay, ThreadSafe!WorkerControl ctl)
    {
        // Bounded: if the job never settles (a regression), stop anyway so
        // the test fails on its counts instead of hanging.
        string summary;
        if (!done.takeFor(summary, 10_000)) summary = "timeout";
        ctl.get.stop();
        relay.put(summary);
    }

    /// Stop the worker after `ms`, with requests in flight.
    private void stopAfter(long ms, ThreadSafe!WorkerControl ctl)
    {
        import camunda.safeio : sleepMs;
        sleepMs(ms);
        ctl.get.stop();
    }
}

// Stopping the worker and closing the client with requests in flight
// returns promptly and leaves no SDK thread running: the handler threads
// were joined by `run`, the I/O and preparation threads by `close`
// (camunda/orchestration-cluster-api-dlang#79).
unittest
{
    import camunda.safeio : monoNowMs;
    import std.conv : to;
    import std.format : format;
    auto port = Chan!int.make;
    auto done = Chan!string.make;
    auto quit = Chan!int.make;
    // Every engine answer takes 300 ms, so commands and the next
    // activation are in flight when the worker stops.
    auto server = spawn(&fakeJobServerWith, 1_000, 300L, port, done, quit);
    scope (exit) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
    ]);
    auto worker = client.createJobWorker(JobWorkerConfig.create("t").maxJobs(8).threads(4));
    worker.config.pollIntervalMs = 10;
    worker.config.shutdownTimeoutMs = 2_000;
    auto stopper = spawn(&stopAfter, 700L, worker.control);
    const start = monoNowMs;
    worker.run(&sleepyHandler, 50L);
    stopper.join();
    // Cleanup detaches the handlers of an abandoned run and still reports
    // an empty pool, so the pool count only proves every handler was
    // joined when the run was not abandoned.
    assert(!worker.control.get.abandoned, "the run timed out with handlers running");
    assert(worker.stats.unaccounted == 0, format("%s", worker.stats));
    assert(worker.pool.live == 0, format("%s handler threads outlived run", worker.pool.live));
    client.close();
    const elapsed = monoNowMs - start;
    assert(client.transport.engine.threadsAlive == 0, "an I/O thread outlived close");
    assert(elapsed < 5_000, format("shutdown took %s ms", elapsed));
    import std.exception : collectException;
    assert(collectException!CamundaException(client.topology()) !is null, "a closed client sent a request");
}

// The worker holds at most maxJobsActive jobs, handles them on its handler
// threads in parallel, completes them all, and fails a job whose handler
// throws with one retry fewer.
unittest
{
    import std.conv : to;
    import std.format : format;
    auto port = Chan!int.make;
    auto done = Chan!string.make;
    auto relay = Chan!string.make;
    auto quit = Chan!int.make;
    auto server = spawn(&fakeJobServer, 200, port, done, quit);
    scope (exit) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
    ]);
    auto worker = client.createJobWorker(
        JobWorkerConfig.create("t").maxJobs(8).threads(4));
    worker.config.pollIntervalMs = 10;
    auto stopper = spawn(&stopWhenDone, done, relay, worker.control);
    // Gauge takes its lock in every method.
    auto gauge = ThreadSafe!Gauge.assumeThreadSafe(new Gauge);
    worker.run(&gaugedHandler, gauge);
    stopper.join();
    string summary;
    relay.take(summary);
    int completed, failed, maxOutstanding, badFailures;
    import std.format : formattedRead;
    auto fields = summary;
    fields.formattedRead("%d %d %d %d", completed, failed, maxOutstanding, badFailures);
    assert(completed == 180 && failed == 20, summary);
    assert(badFailures == 0, summary);
    assert(maxOutstanding <= 8, "held more than maxJobsActive: " ~ summary);
    const int peak = gauge.get.peak;
    assert(peak >= 2 && peak <= 4, format("handler concurrency %d, want 2..4", peak));
    const s = worker.stats;
    assert(s.completed == 180 && s.failed == 20 && s.handlerExceptions == 20, format("%s", s));
    assert(s.activated == 200 && s.actionFailures == 0, format("%s", s));
}

version (unittest)
{
    /// How long the server holds back the job of its first activation.
    private shared long scriptedActivationDelayMs;

    /// A fake engine with one job (`jobJson`, key 1). Requests to
    /// `POST /v2/jobs/1/<command>` answer the statuses in `statuses` in
    /// turn, then 200. When such a request succeeded, or `settle` of them
    /// arrived, it sends "commands others tokens" on `done`: the requests
    /// to `<command>`, the job commands to other paths (e.g. a follow-up
    /// failJob), and the job commands that carried a `jobLeaseToken`.
    /// A status of 0 closes the connection after reading the request,
    /// without an answer: a transport failure after the command was sent.
    /// Serves until `quit`.
    private void scriptedCommandServer(immutable(int)[] statuses, int settle, string command, string jobJson,
        Chan!int port, Chan!string done, Chan!int quit)
    {
        import std.algorithm.searching : canFind, startsWith;
        import std.conv : to;
        import std.format : format;
        import std.socket : TcpSocket, InternetAddress, Socket, SocketSet, SocketOption, SocketOptionLevel;
        import std.string : indexOf, strip, toLower;
        import core.time : msecs;
        auto listener = new TcpSocket();
        scope (exit) listener.close();
        listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
        listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        listener.listen(16);
        port.put((cast(InternetAddress) listener.localAddress).port);
        Socket[] conns;
        string[] pending;
        bool[] dead;
        bool handedOut, reported;
        int commands, others, tokens;
        auto set = new SocketSet();
        int q;
        const target = "/v2/jobs/1/" ~ command ~ " ";
        while (!quit.tryTake(q))
        {
            set.reset();
            set.add(listener);
            foreach (i, c; conns) if (!dead[i]) set.add(c);
            if (Socket.select(set, null, null, 50.msecs) <= 0) continue;
            if (set.isSet(listener))
            {
                conns ~= listener.accept();
                pending ~= "";
                dead ~= false;
            }
            foreach (i, c; conns)
            {
                if (dead[i] || !set.isSet(c)) continue;
                ubyte[8192] chunk;
                const n = c.receive(chunk[]);
                if (n <= 0) continue;
                pending[i] ~= cast(const(char)[]) chunk[0 .. n];
                for (;;)
                {
                    const end = pending[i].indexOf("\r\n\r\n");
                    if (end < 0) break;
                    const head = pending[i][0 .. end + 4];
                    size_t bodyLen;
                    const cl = head.toLower.indexOf("\r\ncontent-length:");
                    if (cl >= 0)
                    {
                        auto rest = head[cl + 17 .. $];
                        bodyLen = rest[0 .. rest.indexOf("\r\n")].strip.to!size_t;
                    }
                    if (pending[i].length < head.length + bodyLen) break;
                    const body_ = pending[i][head.length .. head.length + bodyLen];
                    pending[i] = pending[i][head.length + bodyLen .. $];
                    int status = 200;
                    string reply = "{}";
                    const isTarget = head.canFind(target);
                    if (head.startsWith("POST /v2/jobs/activation "))
                    {
                        import camunda.safeio : sleepMs;
                        import core.atomic : atomicLoad;
                        if (!handedOut) sleepMs(atomicLoad(scriptedActivationDelayMs));
                        reply = handedOut ? `{"jobs":[]}` : `{"jobs":[` ~ jobJson ~ `]}`;
                        handedOut = true;
                    }
                    else if (head.canFind("/v2/stall ")) status = -1;
                    else if (isTarget)
                    {
                        if (commands < statuses.length) status = statuses[commands];
                        commands++;
                        import core.atomic : atomicStore;
                        atomicStore(scriptedCommandsSeen, commands);
                    }
                    else if (head.canFind("/v2/jobs/1/")) others++;
                    if (head.canFind("/v2/jobs/1/") && body_.canFind(`"jobLeaseToken"`)) tokens++;
                    if (status == 0)
                    {
                        if (!reported && isTarget && commands >= settle)
                        {
                            reported = true;
                            done.put(format("%d %d %d", commands, others, tokens));
                        }
                        c.close();
                        dead[i] = true;
                        break;
                    }
                    // Status -1: never answer (the outcome stays unknown).
                    if (status != -1)
                        c.send(format("HTTP/1.1 %d X\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s",
                            status, reply.length, reply));
                    if (!reported && isTarget && (status == 200 || commands >= settle))
                    {
                        reported = true;
                        done.put(format("%d %d %d", commands, others, tokens));
                    }
                }
            }
        }
        foreach (i, c; conns) if (!dead[i]) c.close();
        done.put(format("%d %d %d", commands, others, tokens));
    }

    /// What `commandHandler` does with its job.
    private enum Act { complete, fail, error, raise, clientComplete, clientFail, jobFail }

    private JobAction commandHandler(Job job, Act act)
    {
        import camunda.generated : JobKey, JobCompletionRequest;
        final switch (act)
        {
        case Act.complete: return JobAction.complete();
        case Act.fail: return JobAction.fail("nope");
        case Act.error: return JobAction.bpmnError("E1");
        case Act.raise: throw new Exception("handler bug");
        case Act.clientComplete:
            // The handler sends the command itself, by key, through the
            // client; a failure of it propagates out of the handler.
            job.client.completeJob(JobKey.assumeExists(job.key));
            return JobAction.leave();
        case Act.clientFail:
            job.client.failJob(JobKey.assumeExists(job.key));
            return JobAction.leave();
        case Act.jobFail:
            // The handler settles the job through `Job` and swallows a
            // failure: its ledger alone decides what is counted.
            try job.fail("nope");
            catch (Exception) {}
            return JobAction.leave();
        }
    }

    private enum plainJob = `{"jobKey":"1","type":"t","retries":3,"variables":{}}`;
    private enum leasedJob = `{"jobKey":"1","type":"t","retries":3,"variables":{},"jobLeaseToken":"tok-1"}`;

    /// Run one job through a worker against `scriptedCommandServer`.
    /// Returns the server's "commands others tokens", read a moment after
    /// the worker settled, and the worker's stats. `cfg` adjusts the
    /// worker config; `env` adds client settings. `shutdownMs` sets the
    /// shutdown timeout; `fixedRetryMs` fixes the command retry delay.
    /// Target commands the running `scriptedCommandServer` has received.
    private shared int scriptedCommandsSeen;
    /// `scriptedCommandsSeen` when the last `scriptedCommandRun`'s
    /// `worker.run` returned (after any shutdown timeout's abandon).
    private int scriptedCommandsAtReturn;

    private string scriptedCommandRun(immutable(int)[] statuses, int settle, Act act, string jobJson,
        out WorkerStats stats, string[string] env = null,
        JobWorkerConfig function(JobWorkerConfig) @safe cfg = null, long shutdownMs = 0,
        long fixedRetryMs = -1, Clock clock = null, bool awaitHandlers = false)
    {
        import std.conv : to;
        static immutable commands = ["completion", "failure", "error", "failure", "completion", "failure", "failure"];
        auto port = Chan!int.make;
        auto done = Chan!string.make;
        auto relay = Chan!string.make;
        auto quit = Chan!int.make;
        auto server = spawn(&scriptedCommandServer, statuses, settle, commands[act], jobJson, port, done, quit);
        bool joined;
        scope (exit) if (!joined) { quit.put(1); server.join(); }
        int p;
        port.take(p);
        string[string] settings = [
            "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
            "CAMUNDA_AUTH_STRATEGY": "NONE",
            "CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS": "5",
            "CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS": "1",
            "CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS": "5",
        ];
        foreach (k, v; env) settings[k] = v;
        import camunda.transport : CamundaOptions;
        CamundaOptions o;
        o.config = settings;
        auto client = clock is null ? CamundaClient.fromEnv(settings) : CamundaClient.create(o.withClock(clock));
        auto wc = JobWorkerConfig.create("t").maxJobs(1).threads(1).shutdownTimeout(shutdownMs);
        if (cfg !is null) wc = cfg(wc);
        auto worker = client.createJobWorker(wc);
        worker.config.pollIntervalMs = 10;
        worker.fixedRetryDelayMs = fixedRetryMs;
        auto stopper = spawn(&stopWhenDone, done, relay, worker.control);
        {
            import core.atomic : atomicStore;
            atomicStore(scriptedCommandsSeen, 0);
        }
        worker.run(&commandHandler, act);
        {
            import core.atomic : atomicLoad;
            scriptedCommandsAtReturn = atomicLoad(scriptedCommandsSeen);
        }
        stopper.join();
        // Give a (wrong) retry or follow-up failJob time to arrive.
        import camunda.safeio : sleepMs;
        sleepMs(300);
        if (awaitHandlers)
        {
            // Wait until every handler thread has left `handlerLoop`, so a
            // late handler's post-return bookkeeping is in the snapshot.
            import core.atomic : atomicLoad;
            auto ctl = worker.control.get;
            const spawned = ctl.pool.spawned;
            foreach (_; 0 .. 10_000)
            {
                if (atomicLoad(ctl.handlerExits) >= spawned) break;
                sleepMs(1);
            }
            assert(atomicLoad(ctl.handlerExits) >= spawned, "a late handler thread did not exit");
        }
        stats = worker.stats;
        string summary;
        relay.take(summary);
        quit.put(1);
        server.join();
        joined = true;
        done.take(summary); // the final counts
        return summary;
    }

    /// The job-command log lines (this thread) that contain `needle`.
    private size_t logLinesWith(string needle)
    {
        import camunda.retry : jobCommandLogLines;
        import std.algorithm.searching : canFind, count;
        return jobCommandLogLines.count!(l => l.canFind(needle));
    }
}

// Harness for the handler-settled (own command) tests: counts completions,
// failures and errors.
version (unittest)
{
    /// A fake engine with one job (key 1). `POST /v2/jobs/1/completion`
    /// answers the statuses in `statuses` in turn, then 200. When the
    /// completion succeeded, or `settle` completion requests arrived, it
    /// sends "completions failures" on `done`. Serves until `quit`.
    private void scriptedCompletionServer(immutable(int)[] statuses, int settle, Chan!int port,
        Chan!string done, Chan!int quit)
    {
        import std.algorithm.searching : canFind, startsWith;
        import std.conv : to;
        import std.format : format;
        import std.socket : TcpSocket, InternetAddress, Socket, SocketSet, SocketOption, SocketOptionLevel;
        import std.string : indexOf, strip, toLower;
        import core.time : msecs;
        auto listener = new TcpSocket();
        scope (exit) listener.close();
        listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
        listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        listener.listen(16);
        port.put((cast(InternetAddress) listener.localAddress).port);
        Socket[] conns;
        string[] pending;
        bool handedOut, reported;
        int completions, failures, errors;
        auto set = new SocketSet();
        int q;
        while (!quit.tryTake(q))
        {
            set.reset();
            set.add(listener);
            foreach (c; conns) set.add(c);
            if (Socket.select(set, null, null, 50.msecs) <= 0) continue;
            if (set.isSet(listener))
            {
                conns ~= listener.accept();
                pending ~= "";
            }
            foreach (i, c; conns)
            {
                if (!set.isSet(c)) continue;
                ubyte[8192] chunk;
                const n = c.receive(chunk[]);
                if (n <= 0) continue;
                pending[i] ~= cast(const(char)[]) chunk[0 .. n];
                for (;;)
                {
                    const end = pending[i].indexOf("\r\n\r\n");
                    if (end < 0) break;
                    const head = pending[i][0 .. end + 4];
                    size_t bodyLen;
                    const cl = head.toLower.indexOf("\r\ncontent-length:");
                    if (cl >= 0)
                    {
                        auto rest = head[cl + 17 .. $];
                        bodyLen = rest[0 .. rest.indexOf("\r\n")].strip.to!size_t;
                    }
                    if (pending[i].length < head.length + bodyLen) break;
                    pending[i] = pending[i][head.length + bodyLen .. $];
                    int status = 200;
                    string reply = "{}";
                    if (head.startsWith("POST /v2/jobs/activation "))
                    {
                        reply = handedOut ? `{"jobs":[]}`
                            : `{"jobs":[{"jobKey":"1","type":"t","retries":3,"variables":{}}]}`;
                        handedOut = true;
                    }
                    else if (head.canFind("/completion "))
                    {
                        if (completions < statuses.length) status = statuses[completions];
                        completions++;
                    }
                    else if (head.canFind("/failure "))
                        failures++;
                    else if (head.canFind("/error "))
                        errors++;
                    // Status 0: never answer (the outcome stays unknown).
                    if (status != 0)
                        c.send(format("HTTP/1.1 %d X\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s",
                            status, reply.length, reply));
                    const terminal = head.canFind("/failure ") || head.canFind("/error ")
                        || (head.canFind("/completion ") && (status == 200 || completions >= settle));
                    if (!reported && terminal)
                    {
                        reported = true;
                        done.put(format("%d %d %d", completions, failures, errors));
                    }
                }
            }
        }
        foreach (c; conns) c.close();
        done.put(format("%d %d %d", completions, failures, errors));
    }

    private JobAction completeHandler(Job job, int unused)
    {
        return JobAction.complete();
    }

    /// Run one job through a worker against `scriptedCompletionServer`.
    /// Returns the server's completion and failure request counts, read a
    /// moment after the worker settled, and the worker's stats.
    private string scriptedCompletionRun(immutable(int)[] statuses, int settle, out WorkerStats stats,
        long shutdownMs = 0, long fixedRetryMs = -1,
        JobAction function(Job, int) @safe handler = &completeHandler)
    {
        return scriptedCompletionRunCtx(statuses, settle, stats, shutdownMs, fixedRetryMs, handler, 0);
    }

    /// ditto, passing `context` to the handler. If `afterRun` is given, it
    /// runs after the first stats snapshot, and `lateStats` is then filled
    /// with a fresh one.
    private string scriptedCompletionRunCtx(Ctx)(immutable(int)[] statuses, int settle, out WorkerStats stats,
        long shutdownMs, long fixedRetryMs, JobAction function(Job, Ctx) @safe handler, Ctx context,
        scope void delegate() @safe afterRun = null, scope WorkerStats* lateStats = null)
    {
        import std.conv : to;
        auto port = Chan!int.make;
        auto done = Chan!string.make;
        auto relay = Chan!string.make;
        auto quit = Chan!int.make;
        auto server = spawn(&scriptedCompletionServer, statuses, settle, port, done, quit);
        bool joined;
        scope (exit) if (!joined) { quit.put(1); server.join(); }
        int p;
        port.take(p);
        auto client = CamundaClient.fromEnv([
            "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
            "CAMUNDA_AUTH_STRATEGY": "NONE",
            "CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS": "5",
            "CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS": "1",
            "CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS": "5",
        ]);
        auto worker = client.createJobWorker(JobWorkerConfig.create("t").maxJobs(1).threads(1)
            .shutdownTimeout(shutdownMs));
        worker.config.pollIntervalMs = 10;
        worker.fixedRetryDelayMs = fixedRetryMs;
        auto stopper = spawn(&stopWhenDone, done, relay, worker.control);
        worker.run(handler, context);
        stopper.join();
        // Give a (wrong) retry or follow-up failJob time to arrive.
        import camunda.safeio : sleepMs;
        sleepMs(300);
        stats = worker.stats;
        if (afterRun !is null)
        {
            afterRun();
            // Wait until every handler thread has left `handlerLoop`, so
            // a late handler's post-return bookkeeping is in the snapshot.
            import core.atomic : atomicLoad;
            auto ctl = worker.control.get;
            const spawned = ctl.pool.spawned;
            foreach (_; 0 .. 10_000)
            {
                if (atomicLoad(ctl.handlerExits) >= spawned) break;
                sleepMs(1);
            }
            assert(atomicLoad(ctl.handlerExits) >= spawned, "a late handler thread did not exit");
            if (lateStats !is null) *lateStats = worker.stats;
        }
        string summary;
        relay.take(summary);
        quit.put(1);
        server.join();
        joined = true;
        done.take(summary); // the final counts
        return summary;
    }
}

// #84: completeJob with an unknown outcome (504) is retried, without a lease
// token and with one; no failJob follows.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([504], 2, Act.complete, plainJob, s);
    assert(summary == "2 0 0", summary);
    assert(s.completed == 1 && s.outcomeUnknown == 0 && s.failed == 0, format("%s", s));
    summary = scriptedCommandRun([504], 2, Act.complete, leasedJob, s);
    assert(summary == "2 0 2", summary); // the token went out on both attempts
    assert(s.completed == 1 && s.outcomeUnknown == 0, format("%s", s));
}

// A job command the server did not apply (503, 429) is retried.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([503, 429], 3, Act.complete, plainJob, s);
    assert(summary == "3 0 0", summary);
    assert(s.completed == 1 && s.outcomeUnknown == 0 && s.actionFailures == 0, format("%s", s));
}

// Shutdown with a sent command that never gets an answer: when the shutdown
// timeout runs out, the command is recorded once as an unknown outcome (not
// as unaccounted too), and no failJob follows.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([-1], 1, Act.complete, plainJob, s, null, null, 200);
    assert(summary == "1 0 0", summary);
    assert(s.outcomeUnknown == 1 && s.unaccounted == 0 && s.actionFailures == 0
        && s.completed == 0 && s.failed == 0, format("%s", s));
}

// Shutdown while a not-applied command waits for its retry: the retry is not
// sent after the timeout, and the command is recorded once as not applied.
// The retry delay is fixed far past the timeout, so it cannot fire first.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([503], 1, Act.complete, plainJob, s, null, null, 200, 60_000);
    assert(summary == "1 0 0", summary);
    assert(s.actionFailures == 1 && s.outcomeUnknown == 0 && s.unaccounted == 0
        && s.completed == 0 && s.failed == 0, format("%s", s));
}

version (unittest)
{
    private JobAction failThenReturn(Job job, int unused)
    {
        job.fail("boom", 0);
        return JobAction.complete();
    }

    private JobAction errorThenReturn(Job job, int unused)
    {
        job.throwError("E1", "bpmn");
        return JobAction.complete();
    }

    private JobAction completeThenReturn(Job job, int unused)
    {
        job.complete(JSONValue(["x": JSONValue(1)]));
        return JobAction.complete();
    }

    private JobAction rejectedCompleteThenFail(Job job, int unused)
    {
        try job.complete();
        catch (Exception e) job.fail("complete rejected", 0);
        return JobAction.complete();
    }

    private JobAction completeThenFail(Job job, int unused)
    {
        job.complete();
        try job.fail("late", 0);
        catch (Exception e) {}
        return JobAction.complete();
    }

    private JobAction failThenThrow(Job job, int unused)
    {
        job.fail("boom", 0);
        throw new Exception("handler failed after fail");
    }
}

// A handler that sends a terminal command itself gets no automatic command
// after it, whether it returns normally or throws (fail, throwError, complete).
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCompletionRun([], 1, s, 0, -1, &failThenReturn);
    assert(summary == "0 1 0", summary);
    assert(s.failed == 1 && s.completed == 0, format("%s", s));

    summary = scriptedCompletionRun([], 1, s, 0, -1, &errorThenReturn);
    assert(summary == "0 0 1", summary);
    assert(s.errored == 1 && s.completed == 0, format("%s", s));

    summary = scriptedCompletionRun([], 1, s, 0, -1, &completeThenReturn);
    assert(summary == "1 0 0", summary);
    assert(s.completed == 1, format("%s", s));

    summary = scriptedCompletionRun([], 1, s, 0, -1, &failThenThrow);
    assert(summary == "0 1 0", summary);
    assert(s.failed == 1 && s.handlerExceptions == 1, format("%s", s));
}

// A rejected handler command (4xx) is replaced by the handler's next one:
// complete rejected, then fail accepted, counts as failed, not as an
// action failure. An applied command keeps counting over a later one.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCompletionRun([409], 2, s, 0, -1, &rejectedCompleteThenFail);
    assert(summary == "1 1 0", summary);
    assert(s.failed == 1 && s.actionFailures == 0 && s.completed == 0, format("%s", s));

    summary = scriptedCompletionRun([], 1, s, 0, -1, &completeThenFail);
    assert(s.completed == 1 && s.failed == 0, format("%s", s));
}

version (unittest)
{
    private JobAction completeThenDie(Job job, int unused)
    {
        job.complete();
        throw new Error("handler thread dies after completing");
    }

    /// Channels the test uses to hold `completeThenHang` past the run.
    struct HangGate
    {
        Chan!int release;  /// the test puts once the run has returned
        Chan!int finished; /// the handler puts once it is about to return
    }

    private JobAction completeThenHang(Job job, HangGate gate)
    {
        job.complete();
        int unused;
        gate.release.take(unused);
        gate.finished.put(1);
        return JobAction.complete();
    }
}

// A handler thread that dies (an `Error`) after its own complete counts the
// job as completed, not also as left; the abort is still recorded.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCompletionRun([], 1, s, 0, -1, &completeThenDie);
    assert(summary == "1 0 0", summary);
    assert(s.completed == 1 && s.handlerAborts == 1 && s.left == 0, format("%s", s));
}

// A handler that completes the job and then outlasts the shutdown timeout:
// the job is reported once, as unaccounted, not also as completed.
unittest
{
    import std.format : format;
    WorkerStats s, late;
    auto gate = HangGate(Chan!int.make, Chan!int.make);
    // The handler stays blocked until the run has returned (abandoned at its
    // shutdown timeout); only then is it released, and the late snapshot is
    // taken after it has returned.
    void releaseAndWait() @safe
    {
        gate.release.put(1);
        int unused;
        gate.finished.take(unused);
    }
    auto summary = scriptedCompletionRunCtx([], 1, s, 100, -1, &completeThenHang, gate,
        &releaseAndWait, &late);
    assert(summary == "1 0 0", summary);
    assert(s.unaccounted == 1 && s.completed == 0, format("%s", s));
    // The late handler counts nothing after the run ended.
    assert(late.unaccounted == 1 && late.completed == 0 && late.failed == 0, format("%s", late));
}

// After the run was abandoned at its shutdown timeout, a handler's own
// command is not sent (no dispatcher is left, the job is unaccounted).
unittest
{
    import std.exception : assertThrown;
    auto ctl = new WorkerControl;
    ctl.restart();
    const gen = ctl.generation;
    ctl.abandon();
    Job job;
    job.raw = ActivatedJobResult.fromJson(parseJSON(`{"jobKey":"1","retries":3}`));
    job._control = ThreadSafe!WorkerControl.assumeThreadSafe(ctl);
    job._ledger = new CommandLedger(gen);
    assertThrown!CamundaException(job.complete());
    assert(!job.terminalCommandSent);
}

// A handler's own command with an unknown outcome (504) also suppresses the
// automatic one: the client retries it (#84) and nothing more is sent.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCompletionRun([504], 2, s, 0, -1, &completeThenReturn);
    assert(summary == "2 0 0", summary);
    assert(s.completed == 1 && s.outcomeUnknown == 0, format("%s", s));
}

// Same, after an unknown outcome (504): the queued retry may have landed,
// so the shutdown records it as outcome unknown, not as not applied.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([504], 1, Act.complete, plainJob, s, null, null, 200, 60_000);
    assert(summary == "1 0 0", summary);
    assert(s.actionFailures == 0 && s.outcomeUnknown == 1 && s.unaccounted == 0
        && s.completed == 0 && s.failed == 0, format("%s", s));
}

// A 404 on a first attempt is an action failure, not retried, no failJob.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([404], 1, Act.complete, plainJob, s);
    assert(summary == "1 0 0", summary);
    assert(s.actionFailures == 1 && s.outcomeUnknown == 0, format("%s", s));
}

// #84: 404 on a retry counts as done (any command): no failure, no failJob.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([504, 404], 2, Act.complete, plainJob, s);
    assert(summary == "2 0 0", summary);
    assert(s.doneOnRetry == 1 && s.actionFailures == 0 && s.outcomeUnknown == 0, format("%s", s));
}

// #84: 409 on a retry of a leased command counts as done (superseded).
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([504, 409], 2, Act.fail, leasedJob, s);
    assert(summary == "2 0 2", summary);
    assert(s.doneOnRetry == 1 && s.actionFailures == 0 && s.failed == 0, format("%s", s));
    // Unfenced, a 409 is not "superseded": it is a plain failure.
    summary = scriptedCommandRun([503, 409], 2, Act.fail, plainJob, s);
    assert(summary == "2 0 0", summary);
    assert(s.doneOnRetry == 0 && s.actionFailures == 1, format("%s", s));
}

// #84: failJob / throwError without a token after an unknown outcome are not
// retried when the switch is off (the default).
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([504], 1, Act.fail, plainJob, s);
    assert(summary == "1 0 0", summary);
    assert(s.outcomeUnknown == 1 && s.failed == 0, format("%s", s));
    summary = scriptedCommandRun([504], 1, Act.error, plainJob, s);
    assert(summary == "1 0 0", summary);
    assert(s.outcomeUnknown == 1 && s.errored == 0, format("%s", s));
}

// #84: failJob / throwError WITH a token after an unknown outcome are retried.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([504], 2, Act.fail, leasedJob, s);
    assert(summary == "2 0 2", summary);
    assert(s.failed == 1 && s.outcomeUnknown == 0, format("%s", s));
    summary = scriptedCommandRun([504], 2, Act.error, leasedJob, s);
    assert(summary == "2 0 2", summary);
    assert(s.errored == 1, format("%s", s));
}

// #84: with `within-lease`, an unfenced failJob after an unknown outcome is
// retried, and the retries stop at deadline - margin (job timeout 400 ms,
// margin 200 ms, one attempt every 20-40 ms: the retry limit of 100 is never
// reached).
unittest
{
    import core.atomic : atomicStore;
    import camunda.http : sendHookMode, sendHookTestModes;
    // Both libcurl behaviours, whatever libcurl the host has.
    foreach (hookMode; sendHookTestModes)
    {
        atomicStore(sendHookMode, cast(int) hookMode);
        scope (exit) atomicStore(sendHookMode, 0);
        import std.conv : to;
        import std.format : format;
        import std.algorithm.searching : canFind;
        WorkerStats s;
        immutable(int)[] all504;
        foreach (_; 0 .. 100) all504 ~= 504;
        auto summary = scriptedCommandRun(all504, 100, Act.fail, plainJob, s, [
            "CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS": "100",
            "CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS": "40",
            "CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS": "40",
        ], (JobWorkerConfig c) => c.timeoutMs(400).jobCommandRetry(UnfencedJobCommandRetry.withinLease, 200));
        int commands;
        import std.format : formattedRead;
        auto rest = summary;
        rest.formattedRead!"%d"(commands);
        assert((sendDeadlineEnforceable ? commands > 1 : commands == 1) && commands < 30, summary);
        assert(s.outcomeUnknown == 1 && s.failed == 0, format("%s", s));
    }
}

// #95: the engine's deadline cuts the retries off when it is earlier than
// the local bound. A fake clock whose wall time is far ahead of its
// monotonic time checks the wall-to-monotonic conversion: the job's
// engine deadline is 1000 ms (wall) away, its timeout 60 s, the margin
// 100 ms, one retry every 20 ms of fake time. Every attempt strictly
// before the 900 ms cutoff fits in at most 900 / 20 = 45 dispatches (a
// 46th would land at or after it); bounded by the timeout alone, all 100
// would be. The wide window keeps slow thread scheduling (which advances
// the fake clock in `takeUntil`) from consuming it before a retry.
unittest
{
    import core.atomic : atomicStore;
    import camunda.http : sendHookMode, sendHookTestModes;
    // Both libcurl behaviours, whatever libcurl the host has.
    foreach (hookMode; sendHookTestModes)
    {
        atomicStore(sendHookMode, cast(int) hookMode);
        scope (exit) atomicStore(sendHookMode, 0);
        import std.format : format, formattedRead;
        enum offset = 1_700_000_000_000L;
        auto clock = new SleepDrivenClock(offset);
        immutable(int)[] all504;
        foreach (_; 0 .. 100) all504 ~= 504;
        const job = format(`{"jobKey":"1","type":"t","retries":3,"variables":{},"deadline":%d}`,
            clock.nowWallMs + 1000);
        WorkerStats s;
        auto summary = scriptedCommandRun(all504, 100, Act.fail, job, s, [
            "CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS": "100",
        ], (JobWorkerConfig c) => c.timeoutMs(60_000).jobCommandRetry(UnfencedJobCommandRetry.withinLease, 100),
            0, 20, clock);
        int commands;
        auto rest = summary;
        rest.formattedRead!"%d"(commands);
        assert((sendDeadlineEnforceable ? commands > 1 : commands == 1) && commands <= 45, summary);
        assert(s.outcomeUnknown == 1 && s.failed == 0, format("%s", s));
    }
}

version (unittest)
{
    /// Whether `commands` sent attempts fit `sleeps` retry delays on a
    /// TestClock: one attempt, then one after each sleep. With a send
    /// deadline (`mayDropLast`), the attempt after the last sleep may be
    /// dropped before it is sent: the fake-time budget left is converted to a
    /// real monotonic budget, and when only a few ms are left (say 1 ms) a
    /// slow runner passes it before the engine starts the send. Only the last
    /// one: a dropped send ends the retries.
    bool attemptsFollowSleeps(long commands, size_t sleeps, bool mayDropLast) pure nothrow @nogc
    {
        return commands == sleeps + 1 || (mayDropLast && sleeps > 0 && commands == sleeps);
    }
}

unittest
{
    assert(attemptsFollowSleeps(42, 41, true));
    assert(attemptsFollowSleeps(41, 41, true)); // the last send was dropped (CI, Windows)
    assert(!attemptsFollowSleeps(41, 41, false));
    assert(!attemptsFollowSleeps(40, 41, true));
    assert(!attemptsFollowSleeps(0, 0, true));
}

// #95: the engine-deadline cutoff on the blocking path, on a TestClock. The
// lease deadline is derived from an engine deadline earlier than the local
// bound; no attempt is sent at or after `deadline - margin`.
unittest
{
    import core.atomic : atomicStore;
    import camunda.http : sendHookMode, sendHookTestModes;
    // Both libcurl behaviours, whatever libcurl the host has.
    foreach (hookMode; sendHookTestModes)
    {
        atomicStore(sendHookMode, cast(int) hookMode);
        scope (exit) atomicStore(sendHookMode, 0);
        import camunda.clock : TestClock;
        import camunda.generated : JobKey;
        import camunda.transport : CamundaOptions, JobLease;
        import std.conv : to;
        import std.format : format, formattedRead;
        immutable(int)[] all504;
        foreach (_; 0 .. 200) all504 ~= 504;
        auto port = Chan!int.make;
        auto done = Chan!string.make;
        auto quit = Chan!int.make;
        auto server = spawn(&scriptedCommandServer, all504, 1_000, "failure", plainJob, port, done, quit);
        bool joined;
        scope (exit) if (!joined) { quit.put(1); server.join(); }
        int p;
        port.take(p);
        auto clock = new TestClock(10_000);
        CamundaOptions o;
        o.config = [
            "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
            "CAMUNDA_AUTH_STRATEGY": "NONE",
            "CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS": "200",
            "CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS": "100",
            "CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS": "100",
        ];
        auto client = CamundaClient.create(o.withClock(clock));
        enum margin = 500;
        // Activation sent at 10_000 with a 60 s timeout; the engine says 2 s.
        const deadline = jobLeaseDeadlineMs(10_000, 60_000, clock.nowWallMs + 2_000, clock.nowMs, clock.nowWallMs);
        assert(deadline == 12_000);
        const bound = deadline - margin;
        JobLease lease;
        lease.deadlineMs = deadline;
        lease.hasCommandRetry = true;
        lease.commandRetry.unfencedFailAndError = UnfencedJobCommandRetry.withinLease;
        lease.commandRetry.leaseMarginMs = margin;
        client.transport.registerJobLease("1", lease);
        Exception err;
        try client.failJob(JobKey.assumeExists("1"));
        catch (Exception e) err = e;
        assert(err !is null, "504s must not end as success");
        quit.put(1);
        server.join();
        joined = true;
        string summary;
        done.take(summary);
        int commands;
        auto rest = summary;
        rest.formattedRead!"%d"(commands);
        const sleeps = clock.sleeps;
        assert((sendDeadlineEnforceable ? commands > 1 : commands == 1) && attemptsFollowSleeps(commands, sleeps.length, true),
            format("%s %s", summary, sleeps));
        long at = 10_000;
        foreach (d; sleeps) at += d;
        assert(at < bound, format("an attempt was sent at %s, at or past %s", at, bound));
    }
}

// #95: a definite failure (4xx other than 404/408/409/429) of a worker's job
// command is logged once at warn with the job key and command type, and
// not retried.
unittest
{
    import camunda.retry : captureJobCommandLog, jobCommandLogLines;
    import std.format : format;
    jobCommandLogLines = null;
    captureJobCommandLog = true;
    scope (exit) captureJobCommandLog = false;
    WorkerStats s;
    auto summary = scriptedCommandRun([400], 1, Act.fail, plainJob, s);
    assert(summary == "1 0 0", summary);
    assert(s.actionFailures == 1 && s.outcomeUnknown == 0, format("%s", s));
    assert(logLinesWith("WARN job 1: failJob rejected with HTTP 400") == 1, format("%s", jobCommandLogLines));
    jobCommandLogLines = null;
    summary = scriptedCommandRun([422], 1, Act.complete, plainJob, s);
    assert(summary == "1 0 0", summary);
    assert(logLinesWith("WARN job 1: completeJob rejected with HTTP 422") == 1, format("%s", jobCommandLogLines));
}

// #95: the same on the blocking client path (`client.failJob` by key).
unittest
{
    import camunda.generated : JobKey;
    import camunda.retry : captureJobCommandLog, jobCommandLogLines;
    import std.conv : to;
    import std.format : format;
    jobCommandLogLines = null;
    captureJobCommandLog = true;
    scope (exit) captureJobCommandLog = false;
    auto port = Chan!int.make;
    auto done = Chan!string.make;
    auto quit = Chan!int.make;
    auto server = spawn(&scriptedCommandServer, [403].idup, 1, "failure", plainJob, port, done, quit);
    bool joined;
    scope (exit) if (!joined) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
    ]);
    Exception err;
    try client.failJob(JobKey.assumeExists("1"));
    catch (Exception e) err = e;
    assert(err !is null, "a 403 must not end as success");
    quit.put(1);
    server.join();
    joined = true;
    string summary;
    done.take(summary);
    assert(summary == "1 0 0", summary);
    assert(logLinesWith("WARN job 1: failJob rejected with HTTP 403") == 1, format("%s", jobCommandLogLines));
}

// #84: an unknown outcome followed by a not-applied stop (504, then 503
// past the lease bound) still counts as outcome unknown and warns once.
unittest
{
    import core.atomic : atomicStore;
    import camunda.http : sendHookMode, sendHookTestModes;
    // Both libcurl behaviours, whatever libcurl the host has.
    foreach (hookMode; sendHookTestModes)
    {
        atomicStore(sendHookMode, cast(int) hookMode);
        scope (exit) atomicStore(sendHookMode, 0);
        import camunda.retry : captureJobCommandLog, jobCommandLogLines;
        import std.format : format;
        jobCommandLogLines = null;
        captureJobCommandLog = true;
        scope (exit) captureJobCommandLog = false;
        WorkerStats s;
        immutable(int)[] script = [504];
        foreach (_; 0 .. 99) script ~= 503;
        auto summary = scriptedCommandRun(script, 100, Act.fail, plainJob, s, [
            "CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS": "100",
            "CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS": "40",
            "CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS": "40",
        ], (JobWorkerConfig c) => c.timeoutMs(400).jobCommandRetry(UnfencedJobCommandRetry.withinLease, 200));
        int commands;
        import std.format : formattedRead;
        auto rest = summary;
        rest.formattedRead!"%d"(commands);
        assert((sendDeadlineEnforceable ? commands > 1 : commands == 1) && commands < 30, summary);
        assert(s.outcomeUnknown == 1 && s.actionFailures == 0 && s.failed == 0, format("%s", s));
        assert(logLinesWith("failJob outcome unknown after") == 1, format("%s", jobCommandLogLines));
        assert(logLinesWith("WARN") == 1, format("%s", jobCommandLogLines));
    }
}

// #91: a client-close exception on the retry after a 504 keeps the
// outcome unknown and warns once (with the close error); no failure is
// reported and no failJob follows.
unittest
{
    import camunda.retry : captureJobCommandLog, jobCommandLogLines;
    import std.format : format;
    jobCommandLogLines = null;
    captureJobCommandLog = true;
    failSubmitFromAttempt = 2;
    scope (exit) { captureJobCommandLog = false; failSubmitFromAttempt = 0; }
    WorkerStats s;
    auto summary = scriptedCommandRun([504], 1, Act.complete, plainJob, s);
    assert(summary == "1 0 0", summary);
    assert(s.outcomeUnknown == 1 && s.actionFailures == 0 && s.failed == 0 && s.completed == 0,
        format("%s", s));
    assert(logLinesWith("completeJob outcome unknown after 1 attempt(s)") == 1, format("%s", jobCommandLogLines));
    assert(logLinesWith("the HTTP engine is closed") == 1, format("%s", jobCommandLogLines));
    assert(logLinesWith("WARN") == 1, format("%s", jobCommandLogLines));
}

// transport.pool-rejected-command: a worker-returned command the full
// transport pool rejects locally (nothing sent) is retried while the lease
// allows, and the rejections do not count as wire attempts.
unittest
{
    import std.format : format;
    import camunda.http : sendHookMode, SendHookMode;
    import core.atomic : atomicLoad, atomicStore;
    // The retries have a latest send time: emulate the pre-send hook so
    // they go out on libcurl 7.68-7.79 too.
    const savedHookMode = atomicLoad(sendHookMode);
    atomicStore(sendHookMode, cast(int) SendHookMode.emulated);
    scope (exit) atomicStore(sendHookMode, savedHookMode);
    poolRejectSubmits = 2;
    scope (exit) poolRejectSubmits = 0;
    WorkerStats s;
    auto summary = scriptedCommandRun([], 1, Act.complete, plainJob, s, [
        "CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS": "1",
        "CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS": "5",
        "CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS": "5",
    ]);
    assert(summary == "1 0 0", summary);
    assert(s.completed == 1 && s.actionFailures == 0 && s.outcomeUnknown == 0, format("%s", s));
    assert(poolRejectSubmits == 0);
}

// #84: retries exhausted give no failJob and exactly one warn log.
unittest
{
    import camunda.retry : captureJobCommandLog, jobCommandLogLines;
    import std.format : format;
    jobCommandLogLines = null;
    captureJobCommandLog = true;
    scope (exit) captureJobCommandLog = false;
    WorkerStats s;
    auto summary = scriptedCommandRun([504, 504, 504, 504, 504], 5, Act.complete, plainJob, s);
    assert(summary == "5 0 0", summary);
    assert(s.outcomeUnknown == 1 && s.failed == 0, format("%s", s));
    assert(logLinesWith("job 1: completeJob outcome unknown after 5 attempts") == 1, format("%s", jobCommandLogLines));
    assert(logLinesWith("WARN") == 1, format("%s", jobCommandLogLines));
}

// #84: a handler error still gives failJob.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([], 1, Act.raise, plainJob, s);
    assert(summary == "1 0 0", summary);
    assert(s.handlerExceptions == 1 && s.failed == 1, format("%s", s));
}

// #84: a job command the handler sends itself (by key, through the client)
// carries the job's lease token and is retried by the same rule; when it
// fails, the worker does not turn that into failJob.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([504], 2, Act.clientComplete, leasedJob, s);
    assert(summary == "2 0 2", summary);
    assert(s.left == 1 && s.failed == 0, format("%s", s));
    summary = scriptedCommandRun([400], 1, Act.clientComplete, leasedJob, s);
    assert(summary == "1 0 1", summary);
    assert(s.failed == 0 && s.handlerExceptions == 0 && s.actionFailures == 1, format("%s", s));
}

// #84: a command sent through `Job` that ends done on a retry was
// superseded, not applied: it counts in doneOnRetry only, not in failed.
// One that saw an unknown outcome and then a definite failure counts as
// outcomeUnknown, not actionFailures.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([504, 409], 2, Act.jobFail, leasedJob, s);
    assert(summary == "2 0 2", summary);
    assert(s.doneOnRetry == 1 && s.failed == 0 && s.actionFailures == 0, format("%s", s));
    summary = scriptedCommandRun([504, 404], 2, Act.jobFail, leasedJob, s);
    assert(summary == "2 0 2", summary);
    assert(s.doneOnRetry == 1 && s.failed == 0 && s.actionFailures == 0, format("%s", s));
    summary = scriptedCommandRun([504, 400], 2, Act.jobFail, leasedJob, s);
    assert(summary == "2 0 2", summary);
    assert(s.outcomeUnknown == 1 && s.actionFailures == 0 && s.failed == 0, format("%s", s));
}

// #84: a handler-issued command treated as done on a retry (404; 409 when
// fenced) counts in doneOnRetry, once, like a dispatcher-issued one.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([504, 404], 2, Act.clientComplete, plainJob, s);
    assert(summary == "2 0 0", summary);
    assert(s.doneOnRetry == 1 && s.left == 1 && s.actionFailures == 0, format("%s", s));
    summary = scriptedCommandRun([503, 409], 2, Act.clientFail, leasedJob, s);
    assert(summary == "2 0 2", summary);
    assert(s.doneOnRetry == 1 && s.left == 1 && s.actionFailures == 0, format("%s", s));
}

// #84: a handler-issued unfenced failJob whose outcome is unknown (504,
// retries off) counts as outcome unknown, not as an action failure. (The
// client warns on the handler thread, which the log capture cannot see.)
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([504], 1, Act.clientFail, plainJob, s);
    assert(summary == "1 0 0", summary);
    assert(s.outcomeUnknown == 1 && s.actionFailures == 0 && s.failed == 0, format("%s", s));
}

// #84: `jobLeaseToken: null` is not a lease token (the job is unfenced).
unittest
{
    assert(leaseTokenOf(ActivatedJobResult.fromJson(parseJSON(`{"jobKey":"1","jobLeaseToken":null}`))) is null);
    assert(leaseTokenOf(ActivatedJobResult.fromJson(parseJSON(`{"jobKey":"1"}`))) is null);
    assert(leaseTokenOf(ActivatedJobResult.fromJson(parseJSON(`{"jobKey":"1","jobLeaseToken":"t"}`))) == "t");
}

// #84: precedence of the unfenced retry switch: per worker, then explicit
// client config, then environment, then the default `off`.
unittest
{
    import camunda.config : CamundaConfig;
    auto byDefault = CamundaConfig.fromMap(null).jobCommandRetry;
    auto client = CamundaConfig.fromMap(["CAMUNDA_JOB_COMMAND_RETRY_UNFENCED": "within-lease",
        "CAMUNDA_JOB_COMMAND_RETRY_LEASE_MARGIN_MS": "700"]).jobCommandRetry;
    auto plain = JobWorkerConfig.create("t");
    assert(plain.effectiveJobCommandRetry(byDefault).unfencedFailAndError == UnfencedJobCommandRetry.off);
    assert(plain.effectiveJobCommandRetry(client).unfencedFailAndError == UnfencedJobCommandRetry.withinLease);
    assert(plain.effectiveJobCommandRetry(client).leaseMarginMs == 700);
    auto own = JobWorkerConfig.create("t").jobCommandRetry(UnfencedJobCommandRetry.off, 50);
    assert(own.effectiveJobCommandRetry(client).unfencedFailAndError == UnfencedJobCommandRetry.off);
    assert(own.effectiveJobCommandRetry(client).leaseMarginMs == 50);
    auto modeOnly = JobWorkerConfig.create("t").jobCommandRetry(UnfencedJobCommandRetry.withinLease);
    assert(modeOnly.effectiveJobCommandRetry(byDefault).unfencedFailAndError == UnfencedJobCommandRetry.withinLease);
    assert(modeOnly.effectiveJobCommandRetry(byDefault).leaseMarginMs == 2000);
}

version (unittest)
{
    private JobAction sleepyHandler(Job job, long sleepMs)
    {
        job.clock.sleep(sleepMs);
        return JobAction.complete();
    }

    /// Run `total` jobs of `sleepMs` work each through a worker against a
    /// fake engine answering `latencyMs` late. Returns the elapsed time,
    /// the connections the engine accepted, the connections the client's
    /// engine opened, the handler pool's peak, and the most completions the
    /// engine held unanswered at once.
    private long[5] timedRun(int total, long latencyMs, int maxJobs, int threads, long sleepMs,
        int maxConnections = 16)
    {
        import camunda.safeio : monoNowMs;
        import std.conv : to;
        import std.format : formattedRead;
        auto port = Chan!int.make;
        auto done = Chan!string.make;
        auto relay = Chan!string.make;
        auto quit = Chan!int.make;
        auto server = spawn(&fakeJobServerWith, total, latencyMs, port, done, quit);
        scope (exit) { quit.put(1); server.join(); }
        int p;
        port.take(p);
        auto client = CamundaClient.fromEnv([
            "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
            "CAMUNDA_AUTH_STRATEGY": "NONE",
            "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": maxConnections.to!string,
        ]);
        auto worker = client.createJobWorker(
            JobWorkerConfig.create("t").maxJobs(maxJobs).threads(threads).coreThreads(threads));
        worker.config.pollIntervalMs = 10;
        auto stopper = spawn(&stopWhenDone, done, relay, worker.control);
        const start = monoNowMs;
        worker.run(&sleepyHandler, sleepMs);
        const elapsed = monoNowMs - start;
        stopper.join();
        string summary;
        relay.take(summary);
        int completed, failed, maxOutstanding, badFailures, accepted, peakCompletionsOpen;
        summary.formattedRead("%d %d %d %d %d %d", completed, failed, maxOutstanding, badFailures, accepted,
            peakCompletionsOpen);
        assert(completed == total && failed == 0, summary);
        assert(worker.stats.completed == total && worker.stats.actionFailures == 0);
        return [elapsed, accepted, client.transport.engine.connectionsOpened, worker.pool.peak,
            peakCompletionsOpen];
    }
}

// A worker with 200+ handler threads keeps its engine connections (and so
// its file descriptors) bounded by the client's connection limit, not by
// the thread count (camunda/orchestration-cluster-api-dlang#54).
unittest
{
    import std.format : format;
    const r = timedRun(2_000, 0, 512, 256, 5);
    // The connection limit (16, CAMUNDA_SDK_HTTP_MAX_CONNECTIONS) plus the
    // activation long poll.
    enum bound = 16 + 1;
    assert(r[3] >= 200, format("pool peaked at %s threads, want 200+", r[3]));
    assert(r[1] <= bound, format("engine accepted %s connections from %s handler threads", r[1], r[3]));
    assert(r[2] <= bound, format("client opened %s connections", r[2]));
}

// Engine latency does not block handler threads: completions overlap on the
// I/O thread (camunda/orchestration-cluster-api-dlang#54). A design where each
// completion blocks its handler thread has at most one completion per
// handler thread in flight; here the fake engine sees more completions
// unanswered at once than there are handler threads. This checks the
// structure, not wall-clock time, so a slow or noisy machine cannot fail it:
// a slower machine only lets more completions pile up behind the latency.
unittest
{
    import std.format : format;
    enum threads = 4;
    // 1 ms of handler work against 50 ms of engine latency; enough
    // connections and job slots that neither caps the overlap.
    const r = timedRun(400, 50, 512, threads, 1, 64);
    assert(r[4] > threads, format("at most %s completions in flight with %s handler threads: "
        ~ "completions block handler threads", r[4], threads));
}

// Explicit settings win over CAMUNDA_WORKER_* defaults; unset ones take them.
unittest
{
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:1",
        "CAMUNDA_WORKER_MAX_CONCURRENT_JOBS": "5",
        "CAMUNDA_WORKER_TIMEOUT": "7000",
    ]);
    auto explicit = client.createJobWorker(JobWorkerConfig.create("t").maxJobs(8).timeoutMs(9000));
    assert(explicit.config.maxJobsActive == 8 && explicit.config.jobTimeoutMs == 9000);
    auto fromEnv = client.createJobWorker(JobWorkerConfig.create("t"));
    assert(fromEnv.config.maxJobsActive == 5 && fromEnv.config.jobTimeoutMs == 7000);
    assert(fromEnv.config.requestTimeoutMs == 10_000 && fromEnv.config.workerName == "d-sdk-worker");
    auto bare = new JobWorker(client, JobWorkerConfig.create("t"));
    import std.algorithm.comparison : min;
    import std.parallelism : totalCPUs;
    assert(bare.config.maxJobsActive == 32 && bare.config.effectiveThreads == min(32, 4 * totalCPUs));
}

// maxJobsActive outside the slot contract's 1 .. maxSlots is rejected, not clamped.
unittest
{
    import std.exception : assertThrown;
    import camunda.contract : maxSlots;
    auto client = CamundaClient.fromEnv(["CAMUNDA_REST_ADDRESS": "http://127.0.0.1:1"]);
    assert(client.createJobWorker(JobWorkerConfig.create("t").maxJobs(maxSlots)).config.maxJobsActive == maxSlots);
    assertThrown!ConfigException(client.createJobWorker(JobWorkerConfig.create("t").maxJobs(maxSlots + 1)));
    assertThrown!ConfigException(client.createJobWorker(JobWorkerConfig.create("t").maxJobs(-1)));
}

// #84: a negative worker lease margin would let retries pass the lease
// deadline; it is rejected like the client setting.
unittest
{
    import std.exception : assertThrown;
    import camunda.config : UnfencedJobCommandRetry;
    auto client = CamundaClient.fromEnv(["CAMUNDA_REST_ADDRESS": "http://127.0.0.1:1"]);
    auto cfg = JobWorkerConfig.create("t");
    cfg.leaseMarginMs = -1000;
    assertThrown!ConfigException(client.createJobWorker(cfg));
    cfg.leaseMarginMs = 0;
    assert(client.createJobWorker(cfg).config.effectiveJobCommandRetry(client.transport.config.jobCommandRetry)
        .leaseMarginMs == 0);
}

version (unittest)
{
    /// After `done`, wait (up to 5 s) for the pool to shrink back to its
    /// core, then stop the worker and relay the summary and the pool size.
    private void stopWhenIdle(Chan!string done, Chan!string relay, ThreadSafe!WorkerControl ctl, int core)
    {
        import camunda.clock : LiveClock;
        import std.format : format;
        string summary;
        done.take(summary);
        auto clock = new LiveClock;
        const deadline = clock.nowMs + 5_000;
        while (ctl.get.pool.live > core && clock.nowMs < deadline) clock.sleep(10);
        const p = ctl.get.pool;
        ctl.get.stop();
        relay.put(format("%s|%d", summary, p.live));
    }
}

// The handler pool starts at its core, grows to the maximum under load,
// never exceeds it, and retires the extra threads after idling.
unittest
{
    import std.conv : to;
    import std.format : format;
    import std.string : split;
    auto port = Chan!int.make;
    auto done = Chan!string.make;
    auto relay = Chan!string.make;
    auto quit = Chan!int.make;
    auto server = spawn(&fakeJobServer, 200, port, done, quit);
    scope (exit) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
    ]);
    auto worker = client.createJobWorker(
        JobWorkerConfig.create("t").maxJobs(8).threads(4).coreThreads(1).idleTimeoutMs(100));
    worker.config.pollIntervalMs = 10;
    assert(worker.config.effectiveCoreThreads == 1);
    auto stopper = spawn(&stopWhenIdle, done, relay, worker.control, 1);
    // Gauge takes its lock in every method.
    auto gauge = ThreadSafe!Gauge.assumeThreadSafe(new Gauge);
    worker.run(&gaugedHandler, gauge);
    stopper.join();
    string summary;
    relay.take(summary);
    const parts = summary.split("|");
    const pool = worker.pool;
    assert(pool.peak == 4, format("pool peaked at %s, want 4: %s", pool, summary));
    assert(parts[1] == "1", format("pool did not shrink to its core: %s", summary));
    assert(pool.retired >= 3 && pool.spawned == 1 + pool.retired, format("%s", pool));
    assert(gauge.get.peak <= 4, format("handler concurrency %d > 4", gauge.get.peak));
    assert(pool.live == 0, "threads still counted after run returned");
}

unittest
{
    auto cfg = JobWorkerConfig.create("t").maxJobs(32);
    assert(cfg.effectiveCoreThreads == 2 && cfg.effectiveIdleTimeoutMs == 30_000);
    assert(cfg.threads(1).effectiveCoreThreads == 1);
    assert(cfg.threads(8).coreThreads(20).effectiveCoreThreads == 8);
    assert(cfg.idleTimeoutMs(500).effectiveIdleTimeoutMs == 500);
}

version (unittest)
{
    /// Job "4" finishes at once; the others block until `gate` opens.
    private JobAction gatedHandler(Job job, Chan!int gate)
    {
        if (job.key != "4")
        {
            int g;
            gate.take(g);
            gate.put(g); // let the next blocked handler through
        }
        return JobAction.complete();
    }

    /// Wait (up to 5 s) for the pool to shrink to `want` while three jobs
    /// stay blocked, record the size, then open `gate` and stop when done.
    private void releaseWhenShrunk(Chan!string done, Chan!int gate, Chan!int relay,
        ThreadSafe!WorkerControl ctl, int want)
    {
        import camunda.clock : LiveClock;
        auto clock = new LiveClock;
        const deadline = clock.nowMs + 5_000;
        while (ctl.get.pool.peak < 4 && clock.nowMs < deadline) clock.sleep(5);
        while (ctl.get.pool.live > want && clock.nowMs < deadline) clock.sleep(10);
        relay.put(ctl.get.pool.live);
        gate.put(1);
        string summary;
        done.take(summary);
        ctl.get.stop();
    }
}

// An idle thread retires after the idle timeout even while the other
// threads stay busy and too little capacity is free to activate again.
unittest
{
    import std.conv : to;
    auto port = Chan!int.make;
    auto done = Chan!string.make;
    auto quit = Chan!int.make;
    auto gate = Chan!int.make;
    auto relay = Chan!int.make;
    auto server = spawn(&fakeJobServer, 4, port, done, quit);
    scope (exit) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
    ]);
    auto worker = client.createJobWorker(
        JobWorkerConfig.create("t").maxJobs(4).threads(4).coreThreads(1).idleTimeoutMs(100));
    worker.config.pollIntervalMs = 10;
    auto stopper = spawn(&releaseWhenShrunk, done, gate, relay, worker.control, 3);
    worker.run(&gatedHandler, gate);
    stopper.join();
    int live;
    relay.take(live);
    assert(live == 3, "idle thread did not retire under partial occupancy: " ~ live.to!string);
}

version (unittest)
{
    /// A clock that moves only when someone sleeps on it (each sleep also
    /// yields 1 ms of real time). Safe to share between threads.
    private final class SleepDrivenClock : Clock
    {
        import camunda.safeio : Lock, sleepMs;
        private Lock lock;
        private long mono;
        private immutable long wallOffset;
        /// `wallOffsetMs`: how far the wall clock is ahead of the monotonic one.
        this(long wallOffsetMs = 0) { lock = new Lock; wallOffset = wallOffsetMs; }
        long nowMs() const { return lock.run(() => mono); }
        long nowWallMs() const { return nowMs + wallOffset; }
        void sleep(long durationMs)
        {
            const d = durationMs < 0 ? 0 : durationMs;
            lock.run({ mono += d; });
            sleepMs(1);
        }
    }
}

// The idle-retirement wait under partial occupancy follows the injected
// clock: with a clock that only advances on sleep, the idle thread still
// retires while three jobs stay blocked.
unittest
{
    import camunda.transport : CamundaOptions;
    import std.conv : to;
    auto port = Chan!int.make;
    auto done = Chan!string.make;
    auto quit = Chan!int.make;
    auto gate = Chan!int.make;
    auto relay = Chan!int.make;
    auto server = spawn(&fakeJobServer, 4, port, done, quit);
    scope (exit) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    CamundaOptions o;
    o.config = [
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
    ];
    auto client = CamundaClient.create(o.withClock(new SleepDrivenClock));
    auto worker = client.createJobWorker(
        JobWorkerConfig.create("t").maxJobs(4).threads(4).coreThreads(1).idleTimeoutMs(100));
    worker.config.pollIntervalMs = 10;
    auto stopper = spawn(&releaseWhenShrunk, done, gate, relay, worker.control, 3);
    worker.run(&gatedHandler, gate);
    stopper.join();
    int live;
    relay.take(live);
    assert(live == 3, "idle thread did not retire on the injected clock: " ~ live.to!string);
}

version (unittest)
{
    /// Every 10th job's handler dies with an `Error`, the rest complete.
    private JobAction dyingHandler(Job job, int unused)
    {
        if (job.variables["boom"].boolean) throw new Error("handler thread dies");
        return JobAction.complete();
    }

    /// Stop the worker once `want` jobs are completed or aborted (or 10 s pass).
    private void stopWhenSettled(ThreadSafe!WorkerControl ctl, long want)
    {
        import camunda.safeio : sleepMs;
        foreach (_; 0 .. 2000)
        {
            const s = ctl.get.stats;
            if (s.completed + s.handlerAborts >= want) break;
            sleepMs(5);
        }
        ctl.get.stop();
    }

    /// A gate the handler waits on, and a channel it reports each run on.
    struct Gated { Chan!int gate; Chan!int ran; }

    /// Report the run on `g.ran`, block until `g.gate` opens, then leave the job.
    private JobAction countingStuckHandler(Job job, Gated g)
    {
        g.ran.put(1);
        int v;
        g.gate.take(v);
        return JobAction.leave();
    }

    /// Block until `gate` opens, then leave the job.
    private JobAction stuckHandler(Job job, Chan!int gate)
    {
        int v;
        gate.take(v);
        return JobAction.leave();
    }

    /// Stop the worker once it activated a job.
    private void stopAfter(ThreadSafe!WorkerControl ctl, long ms)
    {
        import camunda.safeio : sleepMs;
        sleepMs(ms);
        ctl.get.stop();
    }

    private JobAction slowActivationHandler(Job job) { return JobAction.complete(); }

    private void stopWhenActivated(ThreadSafe!WorkerControl ctl)
    {
        import camunda.safeio : sleepMs;
        foreach (_; 0 .. 2000)
        {
            if (ctl.get.stats.activated > 0) break;
            sleepMs(5);
        }
        ctl.get.stop();
    }
}

// A handler thread that dies with an Error holding a job does not hang
// `stop`: its slot is freed, the pool replaces the thread, and the job is
// counted as left and as a handler abort.
unittest
{
    import std.conv : to;
    import std.format : format;
    auto port = Chan!int.make;
    auto done = Chan!string.make;
    auto quit = Chan!int.make;
    auto server = spawn(&fakeJobServer, 20, port, done, quit);
    scope (exit) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
    ]);
    auto worker = client.createJobWorker(
        JobWorkerConfig.create("t").maxJobs(4).threads(2).coreThreads(2));
    worker.config.pollIntervalMs = 10;
    auto stopper = spawn(&stopWhenSettled, worker.control, 20L);
    worker.run(&dyingHandler, 0);
    stopper.join();
    const s = worker.stats;
    assert(s.completed == 18 && s.handlerAborts == 2 && s.left == 2, format("%s", s));
    assert(s.unaccounted == 0, format("%s", s));
    assert(worker.pool.live == 0, format("%s", worker.pool));
}

// Shutdown is bounded: a handler that never returns does not hang `run`
// past the shutdown timeout, and the job it holds is reported.
unittest
{
    import std.conv : to;
    import std.format : format;
    auto port = Chan!int.make;
    auto done = Chan!string.make;
    auto quit = Chan!int.make;
    auto server = spawn(&fakeJobServer, 1, port, done, quit);
    scope (exit) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
    ]);
    auto worker = client.createJobWorker(
        JobWorkerConfig.create("t").maxJobs(1).threads(1).shutdownTimeout(200));
    worker.config.pollIntervalMs = 10;
    auto gate = Chan!int.make;
    auto stopper = spawn(&stopWhenActivated, worker.control);
    worker.run(&stuckHandler, gate);
    stopper.join();
    // Let the detached handler thread end before the process does.
    gate.put(1);
    import camunda.safeio : sleepMs;
    sleepMs(200);
    const s = worker.stats;
    assert(s.activated == 1 && s.unaccounted == 1, format("%s", s));
}

// Jobs still queued behind a stuck handler when the shutdown timeout runs
// out are discarded: a late handler does not run them after `run` returned.
unittest
{
    import std.conv : to;
    import std.format : format;
    import camunda.safeio : sleepMs;
    auto port = Chan!int.make;
    auto done = Chan!string.make;
    auto quit = Chan!int.make;
    auto server = spawn(&fakeJobServer, 2, port, done, quit);
    scope (exit) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
    ]);
    auto worker = client.createJobWorker(
        JobWorkerConfig.create("t").maxJobs(2).threads(1).coreThreads(1).shutdownTimeout(200));
    worker.config.pollIntervalMs = 10;
    Gated g = Gated(Chan!int.make, Chan!int.make);
    auto stopper = spawn(&stopWhenActivated, worker.control);
    worker.run(&countingStuckHandler, g);
    stopper.join();
    g.gate.put(1);
    g.gate.put(1);
    sleepMs(200);
    int ran, v;
    while (g.ran.tryTake(v)) ran++;
    const s = worker.stats;
    assert(s.activated == 2 && s.unaccounted == 2, format("%s", s));
    assert(ran == 1, format("a queued job ran after shutdown (%s runs)", ran));
}

// Review: a job command still queued for a pool slot at the shutdown
// timeout was never sent: it counts as not applied, not as an unknown
// outcome. With one connection, the first completion is in flight (the
// engine answers late) and the second waits for the slot.
unittest
{
    import std.conv : to;
    import std.format : format;
    auto port = Chan!int.make;
    auto done = Chan!string.make;
    auto quit = Chan!int.make;
    auto server = spawn(&fakeJobServerWith, 2, 1_000L, port, done, quit);
    scope (exit) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
        "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000",
    ]);
    auto worker = client.createJobWorker(
        JobWorkerConfig.create("t").maxJobs(2).threads(2).coreThreads(2).shutdownTimeout(300));
    worker.config.pollIntervalMs = 10;
    auto stopper = spawn(&stopWhenActivated, worker.control);
    worker.run(&sleepyHandler, 0L);
    stopper.join();
    const s = worker.stats;
    assert(s.activated == 2 && s.outcomeUnknown == 1 && s.actionFailures == 1 && s.unaccounted == 0,
        format("%s", s));
}

// With several handler threads, no queued job runs after a shutdown timeout,
// even when a released handler takes the next ticket.
unittest
{
    import std.conv : to;
    import std.format : format;
    import camunda.safeio : sleepMs;
    auto port = Chan!int.make;
    auto done = Chan!string.make;
    auto quit = Chan!int.make;
    auto server = spawn(&fakeJobServer, 3, port, done, quit);
    scope (exit) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
    ]);
    auto worker = client.createJobWorker(
        JobWorkerConfig.create("t").maxJobs(3).threads(2).coreThreads(2).shutdownTimeout(200));
    worker.config.pollIntervalMs = 10;
    Gated g = Gated(Chan!int.make, Chan!int.make);
    auto stopper = spawn(&stopWhenActivated, worker.control);
    worker.run(&countingStuckHandler, g);
    stopper.join();
    foreach (_; 0 .. 3) g.gate.put(1);
    sleepMs(200);
    int ran, v;
    while (g.ran.tryTake(v)) ran++;
    const s = worker.stats;
    assert(s.activated == 3 && s.unaccounted == 3, format("%s", s));
    assert(ran <= 2, format("a queued job ran after shutdown (%s runs)", ran));
}

// A shutdown timeout that runs out during an activation long poll does not
// wait for it, and the request is counted, not silently dropped.
unittest
{
    import std.conv : to;
    import std.format : format;
    import camunda.safeio : monoNowMs;
    auto port = Chan!int.make;
    auto done = Chan!string.make;
    auto quit = Chan!int.make;
    auto server = spawn(&fakeJobServerWith, 0, 3_000L, port, done, quit);
    scope (exit) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
    ]);
    auto worker = client.createJobWorker(
        JobWorkerConfig.create("t").maxJobs(1).threads(1).shutdownTimeout(100));
    auto stopper = spawn(&stopAfter, worker.control, 200L);
    const started = monoNowMs;
    worker.run(&slowActivationHandler);
    stopper.join();
    const s = worker.stats;
    assert(monoNowMs - started < 2_500, format("run waited for the activation: %s", s));
    assert(s.activated == 0 && s.abandonedActivations == 1 && s.unaccounted == 0, format("%s", s));
}

// Review (#200): an activation still queued for a long-poll slot at the
// shutdown timeout never reached the server. It is delivered as never sent,
// clears `activating`, and is not counted as an abandoned activation. The
// only long-poll slot is held by another activation the engine answers late.
unittest
{
    import std.conv : to;
    import std.format : format;
    import camunda.http : ChanSink, HttpResult, HttpSink;
    import camunda.safeio : sleepMs;
    auto port = Chan!int.make;
    auto done = Chan!string.make;
    auto quit = Chan!int.make;
    auto server = spawn(&fakeJobServerWith, 0, 3_000L, port, done, quit);
    scope (exit) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
        "CAMUNDA_SDK_HTTP_MAX_LONG_POLLS": "1",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000",
    ]);
    scope (exit) client.close();
    auto holder = Chan!HttpResult.make;
    client.transport.submitJson("POST", "/jobs/activation",
        `{"type":"other","maxJobsToActivate":1,"timeout":30000}`,
        ThreadSafe!HttpSink.assumeThreadSafe(new ChanSink(holder)), 1, true, 40_000);
    sleepMs(100); // the holder takes the only long-poll slot
    auto worker = client.createJobWorker(
        JobWorkerConfig.create("t").maxJobs(1).threads(1).shutdownTimeout(100));
    auto stopper = spawn(&stopAfter, worker.control, 200L);
    worker.run(&slowActivationHandler);
    stopper.join();
    const s = worker.stats;
    assert(s.activated == 0 && s.abandonedActivations == 0 && s.unaccounted == 0, format("%s", s));
}

// `stop` is seen while the worker idles between activations: a long poll
// interval does not hold up shutdown.
unittest
{
    import std.conv : to;
    import std.format : format;
    import camunda.safeio : monoNowMs;
    auto port = Chan!int.make;
    auto done = Chan!string.make;
    auto quit = Chan!int.make;
    auto server = spawn(&fakeJobServer, 0, port, done, quit);
    scope (exit) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
    ]);
    auto worker = client.createJobWorker(
        JobWorkerConfig.create("t").maxJobs(1).threads(1).shutdownTimeout(200));
    worker.config.pollIntervalMs = 60_000;
    auto stopper = spawn(&stopAfter, worker.control, 300L);
    const started = monoNowMs;
    worker.run(&slowActivationHandler);
    stopper.join();
    assert(monoNowMs - started < 2_000, format("idle worker ignored stop: %s", worker.stats));
}

// After a shutdown timeout, running the worker again processes jobs: the
// abandonment belongs to the run that timed out, not to the next one.
unittest
{
    import std.conv : to;
    import std.format : format;
    import camunda.safeio : sleepMs;
    auto port = Chan!int.make;
    auto done = Chan!string.make;
    auto quit = Chan!int.make;
    auto server = spawn(&fakeJobServer, 2, port, done, quit);
    scope (exit) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
    ]);
    auto worker = client.createJobWorker(
        JobWorkerConfig.create("t").maxJobs(1).threads(1).shutdownTimeout(200));
    worker.config.pollIntervalMs = 10;
    auto gate = Chan!int.make;
    auto stopper = spawn(&stopWhenActivated, worker.control);
    worker.run(&stuckHandler, gate);
    stopper.join();
    assert(worker.control.get.abandoned);
    // The detached handler's lease stays registered until it returns, so a
    // late command of it never borrows a newer activation's token (#84).
    assert(client.transport.jobLease("1").id != 0, "lease dropped under a running handler");
    auto again = spawn(&stopWhenCompleted, worker.control);
    worker.run(&slowActivationHandler);
    again.join();
    gate.put(1);
    sleepMs(100);
    assert(client.transport.jobLease("1").id == 0, "detached handler kept its lease");
    const s = worker.stats;
    assert(!worker.control.get.abandoned, format("%s", s));
    assert(s.completed == 1, format("the restarted worker ran no job: %s", s));
}

private
{
    void stopWhenCompleted(ThreadSafe!WorkerControl ctl)
    {
        import camunda.safeio : sleepMs;
        foreach (_; 0 .. 1000)
        {
            if (ctl.get.stats.completed > 0) break;
            sleepMs(5);
        }
        ctl.get.stop();
    }
}

version (unittest)
{
    /// A fake job API that answers activations from `script`, one entry
    /// per request: "429", "503" or "401" answer with that status, a number N
    /// answers with N jobs whatever was asked for (so it can over-activate);
    /// once the script is used up, activations get no jobs. It logs each
    /// activation as "A<maxJobsToActivate>@<ms>" (or "A...!<status>" when
    /// throttled) and each completion as "C<jobKey>@<ms>". When the script
    /// is used up and `settle` completions arrived, the log goes out on
    /// `done`, entries separated by spaces (with `finalAsk` > 0, only once
    /// a later activation asked for that many jobs). It serves until `quit`.
    private void scriptedJobServer(immutable(string)[] script, int settle, int finalAsk, Chan!int port, Chan!string done, Chan!int quit)
    {
        scriptedJobServerCounted(script, settle, finalAsk, port, done, quit, Chan!int.init, false);
    }

    /// `scriptedJobServer` that, when `reportAsks` is set, reports the total number
    /// of activation requests it received once it is told to quit.
    private void scriptedJobServerCounted(immutable(string)[] script, int settle, int finalAsk, Chan!int port,
        Chan!string done, Chan!int quit, Chan!int asks, bool reportAsks)
    {
        import camunda.safeio : monoNowMs;
        import std.array : join;
        import std.conv : to;
        import std.format : format;
        import std.socket : TcpSocket, InternetAddress, Socket, SocketSet, SocketOption, SocketOptionLevel;
        import std.string : indexOf, strip, toLower;
        import std.algorithm.searching : canFind, startsWith, findSplitAfter, findSplitBefore;
        import core.time : msecs;
        auto listener = new TcpSocket();
        scope (exit) listener.close();
        listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
        listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        listener.listen(64);
        port.put((cast(InternetAddress) listener.localAddress).port);
        Socket[] conns;
        string[] pending;
        bool[] dead;
        string[] log;
        size_t next;
        int handedOut, completed, activationAsks;
        scope (exit) if (reportAsks) asks.put(activationAsks);
        bool reported, askedFinal = finalAsk == 0;
        const t0 = monoNowMs;
        auto set = new SocketSet();
        int q;
        while (!quit.tryTake(q))
        {
            set.reset();
            set.add(listener);
            foreach (c; conns) set.add(c);
            if (Socket.select(set, null, null, 20.msecs) <= 0) continue;
            if (set.isSet(listener))
            {
                conns ~= listener.accept();
                pending ~= "";
            }
            foreach (i, c; conns)
            {
                if (!set.isSet(c)) continue;
                ubyte[8192] chunk;
                const n = c.receive(chunk[]);
                if (n <= 0) continue;
                pending[i] ~= cast(const(char)[]) chunk[0 .. n];
                for (;;)
                {
                    const end = pending[i].indexOf("\r\n\r\n");
                    if (end < 0) break;
                    const head = pending[i][0 .. end + 4];
                    size_t bodyLen;
                    const cl = head.toLower.indexOf("\r\ncontent-length:");
                    if (cl >= 0)
                    {
                        auto rest = head[cl + 17 .. $];
                        bodyLen = rest[0 .. rest.indexOf("\r\n")].strip.to!size_t;
                    }
                    if (pending[i].length < head.length + bodyLen) break;
                    const body_ = pending[i][head.length .. head.length + bodyLen];
                    pending[i] = pending[i][head.length + bodyLen .. $];
                    const at = monoNowMs - t0;
                    string status = "200 OK", reply = "{}";
                    if (head.startsWith("POST /v2/jobs/activation "))
                    {
                        const want = parseJSON(body_)["maxJobsToActivate"].integer;
                        activationAsks++;
                        if (next >= script.length && want == finalAsk) askedFinal = true;
                        const step = next < script.length ? script[next++] : "0";
                        if (step == "429" || step == "503" || step == "401")
                        {
                            status = step == "429" ? "429 Too Many Requests"
                                : step == "503" ? "503 Service Unavailable" : "401 Unauthorized";
                            reply = `{"title":"throttled","status":` ~ step ~ `}`;
                            log ~= format("A%d@%d!%s", want, at, step);
                        }
                        else
                        {
                            string[] jobs;
                            foreach (_; 0 .. step.to!int)
                                jobs ~= format(`{"jobKey":"%d","type":"t","retries":3,"variables":{}}`, ++handedOut);
                            reply = `{"jobs":[` ~ jobs.join(",") ~ `]}`;
                            log ~= format("A%d@%d", want, at);
                        }
                    }
                    else if (head.canFind("/completion "))
                    {
                        completed++;
                        auto key = head.findSplitAfter("/jobs/")[1].findSplitBefore("/")[0];
                        log ~= format("C%s@%d", key, at);
                    }
                    else log ~= "X" ~ head[0 .. head.indexOf(" HTTP")].idup;
                    c.send(format("HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s",
                        status, reply.length, reply));
                    if (!reported && next >= script.length && completed >= settle && askedFinal)
                    {
                        reported = true;
                        done.put(log.join(" "));
                    }
                }
            }
        }
        foreach (c; conns) c.close();
    }

    private JobAction pausingHandler(Job job, long pauseMs)
    {
        import camunda.safeio : sleepMs;
        sleepMs(pauseMs);
        return JobAction.complete();
    }

    private void stopOnLog(Chan!string done, Chan!string relay, ThreadSafe!WorkerControl ctl)
    {
        string log;
        // Bounded: a regression that never satisfies the script must fail
        // the test, not hang `dub test`.
        if (!done.takeFor(log, 20_000)) log = "TIMEOUT";
        ctl.get.stop();
        relay.put(log);
    }

    /// Run a worker of capacity `maxJobs` against `scriptedJobServer`;
    /// return the server's log split into entries, and the worker's stats.
    private string[] scriptedRun(immutable(string)[] script, int settle, int finalAsk, int maxJobs, long pauseMs,
        out WorkerStats stats, string profile = "BALANCED", long backoffBaseMs = 50, double jitter = 0.999_999)
    {
        import std.array : split;
        import std.conv : to;
        auto port = Chan!int.make;
        auto done = Chan!string.make;
        auto relay = Chan!string.make;
        auto quit = Chan!int.make;
        auto server = spawn(&scriptedJobServer, script, settle, finalAsk, port, done, quit);
        scope (exit) { quit.put(1); server.join(); }
        int p;
        port.take(p);
        auto client = CamundaClient.fromEnv([
            "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
            "CAMUNDA_AUTH_STRATEGY": "NONE",
            "CAMUNDA_SDK_BACKPRESSURE_PROFILE": profile,
        ]);
        auto worker = client.createJobWorker(
            JobWorkerConfig.create("t").maxJobs(maxJobs).threads(maxJobs).shutdownTimeout(2_000));
        worker.config.pollIntervalMs = 1;
        // The upper end of a 50 ms-based window: the exact delays 50,
        // 100, 200, ... the assertions below measure.
        worker.testActivationBackoffBaseMs = backoffBaseMs;
        worker.fixedActivationJitter = jitter;
        auto stopper = spawn(&stopOnLog, done, relay, worker.control);
        worker.run(&pausingHandler, pauseMs);
        stopper.join();
        string log;
        relay.take(log);
        stats = worker.stats;
        assert(log != "TIMEOUT", "scripted server never completed its script");
        return log.split(" ");
    }

    /// The activation entries of a `scriptedJobServer` log: [asked, ms, status].
    private long[3][] activations(string[] log)
    {
        import std.algorithm.searching : findSplit;
        import std.conv : to;
        long[3][] r;
        foreach (e; log)
        {
            if (!e.length || e[0] != 'A') continue;
            auto a = e[1 .. $].findSplit("@");
            auto b = a[2].findSplit("!");
            r ~= [a[0].to!long, b[0].to!long, b[2].length ? b[2].to!long : 200];
        }
        return r;
    }
}

// 429/503 on activation: each sheds about 10% (at least one) of the batch
// asked for (AIMD) and backs off exponentially; healthy activations raise
// it again by a quarter of the capacity per recovery window, and a success
// resets the backoff.
unittest
{
    import std.format : format;
    immutable(string)[] script = ["429", "503", "429"];
    foreach (_; 0 .. 16) script ~= "0";
    script ~= ["429", "0"];
    WorkerStats s;
    auto log = scriptedRun(script, 0, 0, 8, 0, s);
    auto a = activations(log);
    assert(a.length >= script.length, format("%s", log));
    // Asked for: 8, one less per throttle: 7, 6, then 5.
    assert(a[0][0] == 8 && a[1][0] == 7 && a[2][0] == 6 && a[3][0] == 5, format("%s", log));
    // Exponential delays after each throttle: >= 50, 100, 200 ms.
    assert(a[1][1] - a[0][1] >= 50 && a[2][1] - a[1][1] >= 100 && a[3][1] - a[2][1] >= 200,
        format("%s", log));
    // 16 healthy activations (a[3] .. a[18]) recover the limit by
    // ceil(8 / 4) = 2.
    foreach (i; 4 .. 19) assert(a[i][0] == 5, format("%d: %s", i, log));
    assert(a[19][0] == 7, format("%s", log));
    // The throttle at a[19] lowers it again and backs off from the base
    // again: the earlier success reset the backoff (a 4th failure in a
    // row would wait 400 ms).
    assert(a[19][2] == 429 && a[20][0] == 6, format("%s", log));
    // Compared with the 200 ms step measured in the same run rather than
    // an absolute wall-clock bound: without the reset this wait would be
    // 400 ms, twice that step.
    const gap = a[20][1] - a[19][1];
    assert(gap >= 50 && gap < a[3][1] - a[2][1], format("backoff not reset (%d ms): %s", gap, log));
    assert(s.activationFailures == 4, format("%s", s));
}

// activate.error-backoff with the default base (poll.json
// errors-success-empty-polls): one transient error (503) waits in
// [1000, 2000] ms; activate.backoff-reset: the empty success between two
// errors resets the streak, so the second error waits
// in the base range again, not [2000, 4000] ms.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto log = scriptedRun(["503", "0", "503", "0"], 0, 0, 4, 0, s, "BALANCED", 0, 0);
    auto a = activations(log);
    assert(a.length >= 4, format("%s", log));
    const g1 = a[1][1] - a[0][1], g3 = a[3][1] - a[2][1];
    assert(g1 >= 1_000 && g1 < 2_000, format("first error gap %d: %s", g1, log));
    assert(g3 >= 1_000 && g3 < 2_000, format("streak not reset (%d ms): %s", g3, log));
    assert(a[2][1] - a[1][1] < 1_000, format("a success backed off: %s", log));
}

// activate.auth-backoff: a 401 on activation waits the client-wide auth
// window from the kernel (2000 ms base, no jitter), not the transient
// backoff (1000 ms with this 100 ms base would be 50-100 ms). The 503
// after it is the window's probe; the next activation waits out the rest
// of the window (one probe per window), so it comes ~2000 ms after the
// probe. The streak hold itself is replayed from poll.json
// (auth-rejection-holds-transient-streak) in contract_traces.d.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto log = scriptedRun(["503", "401", "503", "0"], 0, 0, 4, 0, s, "BALANCED", 100);
    auto a = activations(log);
    assert(a.length >= 4 && a[0][2] == 503 && a[1][2] == 401 && a[2][2] == 503, format("%s", log));
    const g1 = a[2][1] - a[1][1], g2 = a[3][1] - a[2][1];
    assert(g1 >= 2_000 && g1 < 2_200, format("401 wait not the auth window (%d ms): %s", g1, log));
    assert(g2 >= 1_900 && g2 < 2_200, format("second probe inside the auth window (%d ms): %s", g2, log));
}

// Activation backoff gates only activation: jobs already held complete
// while the worker waits out a throttle.
unittest
{
    import std.algorithm.searching : countUntil;
    import std.format : format;
    WorkerStats s;
    // Handlers pause 150 ms, so both jobs are still running when the
    // first throttle lands and settle while the worker waits out >= 750 ms
    // of activation backoff (50+100+200+400) before the last throttle.
    auto log = scriptedRun(["2", "429", "429", "429", "429", "429"], 2, 0, 4, 150, s);
    auto a = activations(log);
    assert(a.length >= 6 && a[1][2] == 429 && a[5][2] == 429, format("%s", log));
    // Log position of the n-th activation (timestamps can tie).
    long indexOf(size_t n)
    {
        foreach (i, e; log)
            if (e.length && e[0] == 'A' && n-- == 0) return i;
        return -1;
    }
    const firstThrottle = indexOf(1);
    const lastThrottle = indexOf(5);
    assert(firstThrottle > 0 && lastThrottle > firstThrottle, format("%s", log));
    foreach (key; ["C1@", "C2@"])
    {
        const at = log.countUntil!(e => e.length >= key.length && e[0 .. key.length] == key);
        assert(at > firstThrottle, format("%s settled before any backoff began: %s", key, log));
        assert(at < lastThrottle, format("%s settled only after the backoff: %s", key, log));
    }
    assert(s.completed == 2 && s.actionFailures == 0, format("%s", s));
}

// Over-activation: the engine hands out more jobs than free slots. Only
// the jobs that fit reach a handler; the excess gets no command, is
// counted in overActivated, and no slot leaks (the worker activates its
// full capacity again afterwards).
unittest
{
    import std.algorithm.searching : canFind;
    import std.format : format;
    WorkerStats s;
    auto log = scriptedRun(["6"], 4, 4, 4, 20, s);
    auto a = activations(log);
    bool settled(int k)
    {
        const key = format("C%d@", k);
        return log.canFind!(e => e.length >= key.length && e[0 .. key.length] == key);
    }
    foreach (k; 1 .. 5) assert(settled(k), format("job %d not settled: %s", k, log));
    assert(!settled(5) && !settled(6), format("excess job settled: %s", log));
    assert(!log.canFind!(e => e.length && e[0] == 'X'), format("unexpected command: %s", log));
    assert(s.activated == 6 && s.overActivated == 2 && s.completed == 4, format("%s", s));
    assert(a[$ - 1][0] == 4, format("slots leaked: %s", log));
}

// LEGACY is observe-only: throttles back off activation but never shrink
// the batch asked for.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto log = scriptedRun(["429", "503", "0"], 0, 0, 8, 0, s, "LEGACY");
    auto a = activations(log);
    assert(a.length >= 3, format("%s", log));
    foreach (x; a) assert(x[0] == 8, format("LEGACY shrank the batch: %s", log));
    assert(a[1][1] - a[0][1] >= 50, format("%s", log));
}

// #84: a handler-issued, unfenced failJob follows the worker's job-command
// retry setting, not the client's: worker within-lease over client off
// retries after a 504; worker off over client within-lease does not.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([504], 2, Act.clientFail, plainJob, s, null,
        (JobWorkerConfig c) => c.timeoutMs(60_000).jobCommandRetry(UnfencedJobCommandRetry.withinLease, 0));
    assert(summary == "2 0 0", summary);
    assert(s.left == 1, format("%s", s));
    summary = scriptedCommandRun([504], 1, Act.clientFail, plainJob, s,
        ["CAMUNDA_JOB_COMMAND_RETRY_UNFENCED": "within-lease"],
        (JobWorkerConfig c) => c.jobCommandRetry(UnfencedJobCommandRetry.off));
    assert(summary == "1 0 0", summary);
}

// #84: a transport failure after a job command was sent (the connection
// closes without an answer) leaves the outcome unknown: the command may have
// been applied. An unfenced failJob / throwError (retries off) is then not
// sent again, and no failJob follows, whoever issued the command.
unittest
{
    import std.format : format;
    foreach (act; [Act.fail, Act.error, Act.clientFail])
    {
        WorkerStats s;
        auto summary = scriptedCommandRun([0, 0, 0], 1, act, plainJob, s);
        assert(summary == "1 0 0", format("%s: %s", act, summary));
        assert(s.outcomeUnknown == 1 && s.actionFailures == 0 && s.failed == 0 && s.errored == 0
            && s.handlerExceptions == 0, format("%s: %s", act, s));
    }
}

// #84: a completeJob whose outcome is unknown after a transport failure is
// retried (with and without a token) and no failJob follows.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto summary = scriptedCommandRun([0], 2, Act.complete, plainJob, s);
    assert(summary == "2 0 0", summary);
    assert(s.completed == 1 && s.outcomeUnknown == 0 && s.failed == 0, format("%s", s));
    summary = scriptedCommandRun([0], 2, Act.complete, leasedJob, s);
    assert(summary == "2 0 2", summary);
    assert(s.completed == 1 && s.outcomeUnknown == 0 && s.failed == 0, format("%s", s));
}

// #84: the lease deadline on an injected clock. With `within-lease`, an
// unfenced failJob sent through the client after an unknown outcome is
// retried only while `deadline - margin` lies ahead: every attempt is sent
// before it, the retry that would land past it is never sent, and the
// command ends as outcome unknown (no failJob follow-up).
unittest
{
    import core.atomic : atomicStore;
    import camunda.http : sendHookMode, sendHookTestModes;
    // Both libcurl behaviours, whatever libcurl the host has.
    foreach (hookMode; sendHookTestModes)
    {
        atomicStore(sendHookMode, cast(int) hookMode);
        scope (exit) atomicStore(sendHookMode, 0);
        import camunda.clock : TestClock;
        import camunda.config : JobCommandRetryConfig;
        import camunda.generated : JobKey;
        import camunda.transport : CamundaOptions, JobLease, isUnknownJobCommandFailureFor, clearJobCommandFailures;
        import std.conv : to;
        import std.format : format, formattedRead;
        immutable(int)[] all504;
        foreach (_; 0 .. 200) all504 ~= 504;
        foreach (fenced; [false, true])
        {
            auto port = Chan!int.make;
            auto done = Chan!string.make;
            auto quit = Chan!int.make;
            auto server = spawn(&scriptedCommandServer, all504, 1_000, "failure", plainJob, port, done, quit);
            bool joined;
            scope (exit) if (!joined) { quit.put(1); server.join(); }
            int p;
            port.take(p);
            auto clock = new TestClock(10_000);
            CamundaOptions o;
            o.config = [
                "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
                "CAMUNDA_AUTH_STRATEGY": "NONE",
                "CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS": "200",
                "CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS": "100",
                "CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS": "100",
            ];
            auto client = CamundaClient.create(o.withClock(clock));
            enum deadline = 12_000, margin = 500, bound = deadline - margin;
            JobLease lease;
            if (fenced) lease.token = "tok-1";
            lease.deadlineMs = deadline;
            lease.hasCommandRetry = true;
            lease.commandRetry.unfencedFailAndError = UnfencedJobCommandRetry.withinLease;
            lease.commandRetry.leaseMarginMs = margin;
            client.transport.registerJobLease("1", lease);
            clearJobCommandFailures();
            Exception err;
            try client.failJob(JobKey.assumeExists("1"));
            catch (Exception e) err = e;
            assert(err !is null, "504s must not end as success");
            quit.put(1);
            server.join();
            joined = true;
            string summary;
            done.take(summary);
            int commands, others, tokens;
            auto rest = summary;
            rest.formattedRead!"%d %d %d"(commands, others, tokens);
            assert(others == 0, "a follow-up command was sent: " ~ summary);
            const sleeps = clock.sleeps;
            // One sleep before each retry: attempt i is sent at 10_000 + sum(sleeps[0 .. i]).
            assert(attemptsFollowSleeps(commands, sleeps.length, !fenced), format("%s %s", summary, sleeps));
            long at = 10_000;
            foreach (d; sleeps) at += d;
            if (fenced)
            {
                // A token makes the retry idempotent: it is not bounded by the
                // lease (#84 table) and runs until the attempts run out: the
                // kernel allows at most 100, whatever is configured.
                import camunda.contract : maxAttempts;
                assert(commands == maxAttempts && tokens == maxAttempts, summary);
            }
            else
            {
                assert(sendDeadlineEnforceable ? commands > 1 : commands == 1, summary);
                assert(at < bound, format("an attempt was sent at %s, at or past %s", at, bound));
                assert(clock.nowMs < bound, format("%s", clock.nowMs));
                assert(tokens == 0, summary);
                assert(isUnknownJobCommandFailureFor(err, "1"), err.msg);
            }
        }
    }
}

// Every hand-written job surface (fail, BPMN error, complete; action,
// exception and `Job` helper form) carries every property of its spec
// request schema. The property lists come from the bundled spec, so a
// property added there fails this test until the surfaces support it (#127).
unittest
{
    import std.algorithm.sorting : sort;
    import std.array : array;
    import std.exception : assertThrown;
    import std.file : readText;
    import std.format : format;

    auto spec = parseJSON(readText("external-spec/bundled/rest-api.bundle.json"));
    string[] specProps(string schema)
    {
        return spec["components"]["schemas"][schema]["properties"].objectNoRef.keys.sort.array;
    }

    auto vars = JSONValue(["k": JSONValue("v")]);
    auto result = JobResult.fromJobResultUserTask(JobResultUserTask.initEmpty().type("userTask").denied(true));
    auto bid = BusinessId.assumeExists("order-42");

    Job job;
    job.raw = ActivatedJobResult.fromJson(parseJSON(`{"jobKey":"1","retries":3,"jobLeaseToken":"lt"}`));
    assert(job.leaseToken == "lt", "test needs a leased job so jobLeaseToken is sent");

    void check(JobAction a, string schema, string surface)
    {
        auto c = command(job, a);
        auto sent = parseJSON(c.body_).objectNoRef.keys.sort.array;
        assert(sent == specProps(schema), format("%s: sent %s, %s has %s", surface, sent, schema, specProps(schema)));
    }

    // Action form.
    check(JobAction.fail("boom", 2, 1000, vars), "JobFailRequest", "JobAction.fail");
    check(JobAction.bpmnError("E1", "msg", vars), "JobErrorRequest", "JobAction.bpmnError");
    check(JobAction.completeWith(vars).withResult(result).withBusinessId(bid),
        "JobCompletionRequest", "JobAction.complete");
    {
        auto sentResult = parseJSON(command(job, JobAction.completeWith(vars).withResult(result)).body_)["result"];
        assert(sentResult["type"].str == "userTask" && sentResult["denied"].boolean,
            "complete sends the result with its type discriminator");
    }

    // Exception form (the worker's catch path).
    JobAction thrown(Exception e)
    {
        HandlerOutcome outcome;
        HandlerDecision d;
        auto asked = actionForHandlerException(e, outcome);
        return automaticAction(asked, outcome, false, 3, d);
    }
    check(thrown(new JobFailureException("boom", 2, 1000, vars)),
        "JobFailRequest", "JobFailureException");
    check(thrown(new JobBpmnErrorException("E1", "msg", vars)),
        "JobErrorRequest", "JobBpmnErrorException");
    auto dflt = thrown(new JobFailureException("boom"));
    assert(dflt.retries == 2, "JobFailureException without retries: retries - 1");
    auto plain = thrown(new Exception("x"));
    assert(plain.kind == JobAction.Kind.fail && plain.retries == 2);

    // Helper form: record the action, then stop before sending (abandoned run).
    auto ctl = new WorkerControl;
    ctl.restart();
    const gen = ctl.generation;
    ctl.abandon();
    job._control = ThreadSafe!WorkerControl.assumeThreadSafe(ctl);
    job._ledger = new CommandLedger(gen);
    assertThrown!CamundaException(job.fail("boom", 2, 1000, vars));
    check(Job.lastSettled, "JobFailRequest", "Job.fail");
    assertThrown!CamundaException(job.throwError("E1", "msg", vars));
    check(Job.lastSettled, "JobErrorRequest", "Job.throwError");
    assertThrown!CamundaException(job.complete(vars, result, bid));
    check(Job.lastSettled, "JobCompletionRequest", "Job.complete");
    assertThrown!CamundaException(job.complete(vars, result));
    assert(Job.lastSettled.hasResult && Job.lastSettled.variables == vars);
}

// A worker made with `createJobWorker` can send every property of the
// `activateJobs` request schema. The property list comes from the bundled
// spec, so a property added there fails this test until `JobWorkerConfig`
// supports it (#236).
unittest
{
    import camunda.transport : CamundaOptions;
    import std.algorithm.sorting : sort;
    import std.array : array;
    import std.file : readText;
    import std.format : format;

    auto spec = parseJSON(readText("external-spec/bundled/rest-api.bundle.json"));
    const want = spec["components"]["schemas"]["JobActivationRequest"]["properties"].objectNoRef.keys.sort.array;
    auto client = CamundaClient.create(CamundaOptions.create.withKey("CAMUNDA_AUTH_STRATEGY", "NONE"));
    auto worker = client.createJobWorker(JobWorkerConfig.create("t").name("w").variables(["v"])
        .tenants(["a"]).withTenantFilter(TenantFilterEnum.PROVIDED).lease(true));
    const sent = parseJSON(worker.activationBody(1)).objectNoRef.keys.sort.array;
    assert(sent == want, format("sent %s, JobActivationRequest has %s", sent, want));
}

// #236: the worker's tenant scope. `ASSIGNED` sends the filter and no tenant
// ids, wherever they come from; `PROVIDED` and unset keep the ids.
unittest
{
    import camunda.transport : CamundaOptions;
    import std.typecons : Nullable, nullable;

    static JSONValue activation(string envIds, string[] ids, Nullable!TenantFilterEnum filter)
    {
        auto client = CamundaClient.create(CamundaOptions.create
            .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
            .withKey("CAMUNDA_DEFAULT_TENANT_ID", "dflt")
            .withKey("CAMUNDA_TENANT_IDS", envIds));
        auto cfg = JobWorkerConfig.create("t").tenants(ids);
        if (!filter.isNull) cfg = cfg.withTenantFilter(filter.get);
        return parseJSON(client.createJobWorker(cfg).activationBody(1));
    }
    static string[] tenantsOf(JSONValue sent)
    {
        string[] r;
        foreach (e; sent["tenantIds"].arrayNoRef) r ~= e.str;
        return r;
    }

    // "," is an empty tenant list. An empty override would not do: it falls
    // back to the `CAMUNDA_TENANT_IDS` of the machine running the test.
    foreach (envIds; [",", "env-a,env-b"])
        foreach (ids; [string[].init, ["x"]])
        {
            const expected = ids.length ? ids : envIds != "," ? ["env-a", "env-b"] : ["dflt"];

            auto assigned = activation(envIds, ids, nullable(TenantFilterEnum.ASSIGNED));
            assert(assigned["tenantFilter"].str == "ASSIGNED");
            assert("tenantIds" !in assigned.objectNoRef, assigned.toString);

            auto provided = activation(envIds, ids, nullable(TenantFilterEnum.PROVIDED));
            assert(provided["tenantFilter"].str == "PROVIDED");
            assert(tenantsOf(provided) == expected, provided.toString);

            auto unset = activation(envIds, ids, Nullable!TenantFilterEnum.init);
            assert("tenantFilter" !in unset.objectNoRef, unset.toString);
            assert(tenantsOf(unset) == expected, unset.toString);
        }
}

// #94: the worker wires the run's retry cancellation into each job's lease.
// A handler's own completeJob keeps getting 503s; stop() then runs into the
// shutdown timeout, and the transport sends no retry after the abandon.
unittest
{
    import std.conv : to;
    import std.format : format, formattedRead;
    WorkerStats s;
    immutable(int)[] script;
    foreach (_; 0 .. 200) script ~= 503;
    auto summary = scriptedCommandRun(script, 3, Act.clientComplete, plainJob, s, [
        "CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS": "200",
        "CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS": "40",
        "CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS": "40",
    ], (JobWorkerConfig c) => c.timeoutMs(60_000), 200, -1, null, true);
    int commands;
    auto rest = summary;
    rest.formattedRead!"%d"(commands);
    // The backoff is fully jittered, so the count up to the abandon varies;
    // after it (the 300 ms the harness waits), at most the one attempt
    // already in flight may land. Without the cancellation the retries go
    // on (about 15 more).
    assert(commands >= 3, summary);
    assert(commands <= scriptedCommandsAtReturn + 1,
        format("%s commands at the abandon, then %s", scriptedCommandsAtReturn, summary));
    // The cancelled command's failure is not counted again once the
    // handler exits: the job is already unaccounted.
    assert(s.unaccounted == 1 && s.actionFailures == 0 && s.outcomeUnknown == 0, format("%s", s));
}

// Shutdown during the activation error backoff: a 503 opens a [1000, 2000]
// ms window (default base, jitter at the top). `stop` is sent only once the
// dispatcher waits in that backoff with the retry pending, and `run`
// returns promptly after it without sending another activation.
unittest
{
    import std.conv : to;
    import std.format : format;
    import camunda.safeio : monoNowMs;
    auto port = Chan!int.make;
    immutable(string)[] script = ["503"];
    auto done = Chan!string.make;
    auto quit = Chan!int.make;
    auto asks = Chan!int.make;
    auto server = spawn(&scriptedJobServerCounted, script, 0, 0, port, done, quit, asks, true);
    bool joined;
    scope (exit) if (!joined) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto client = CamundaClient.fromEnv([
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
    ]);
    auto worker = client.createJobWorker(
        JobWorkerConfig.create("t").maxJobs(2).threads(2).shutdownTimeout(2_000));
    worker.config.pollIntervalMs = 1;
    worker.fixedActivationJitter = 0.999_999;
    auto stoppedAt = Chan!long.make;
    auto retryAt = Chan!long.make;
    auto stopper = spawn(&stopOnActivationFailure, worker.control, stoppedAt, retryAt);
    worker.run(&pausingHandler, 0L);
    const returned = monoNowMs;
    stopper.join();
    long stopAt;
    assert(stoppedAt.takeFor(stopAt, 1_000) && stopAt > 0, "the worker never recorded the 503");
    long retryAtMs;
    assert(retryAt.takeFor(retryAtMs, 1_000), "the stopper did not report the retry deadline");
    // Enough backoff must remain at the stop that waiting it out would fail
    // the 500 ms shutdown check below.
    assert(retryAtMs - stopAt > 500, format("only %d ms of backoff left at the stop", retryAtMs - stopAt));
    quit.put(1);
    server.join();
    joined = true;
    int seen;
    assert(asks.takeFor(seen, 1_000), "server did not report its activation count");
    const s = worker.stats;
    assert(returned >= stopAt, format("run returned %d ms before the stop", stopAt - returned));
    assert(returned - stopAt < 500, format("stop waited out the error backoff (%d ms): %s", returned - stopAt, s));
    assert(seen == 1, format("server saw %d activations: %s", seen, s));
    assert(s.activationFailures == 1 && s.activated == 0 && s.unaccounted == 0, format("%s", s));
}

// Repeated transient activation errors keep backing off with a growing
// delay (no busy loop, never a zero delay), and the worker still stops on
// time while failing.
unittest
{
    import std.format : format;
    WorkerStats s;
    auto log = scriptedRun(["503", "429", "503", "503", "0"], 0, 0, 2, 0, s);
    auto a = activations(log);
    assert(a.length >= 5, format("%s", log));
    foreach (i; 1 .. 5)
    {
        // Only the lower bound: request gaps include HTTP and scheduling
        // time, so exact doubling is left to the deterministic PollState tests.
        const gap = a[i][1] - a[i - 1][1];
        assert(gap >= 50 << (i - 1), format("gap %d too short (%d ms): %s", i, gap, log));
    }
    assert(s.activationFailures == 4, format("%s", s));
}

version (unittest)
{
    /// Stop the worker once it has counted an activation failure and its
    /// dispatcher has entered a timed wait with the retry pending (after it
    /// checked `stopping`); report the stop time, or 0 on timeout.
    private void stopOnActivationFailure(ThreadSafe!WorkerControl ctl, Chan!long stoppedAt,
        Chan!long retryAt)
    {
        import camunda.safeio : monoNowMs, sleepMs;
        import core.atomic : atomicLoad;
        const deadline = monoNowMs + 20_000;
        long at;
        while (monoNowMs < deadline)
        {
            if (ctl.get.stats.activationFailures >= 1 && atomicLoad(ctl.get.backoffWaits) >= 1)
            { at = monoNowMs; break; }
            sleepMs(1);
        }
        ctl.get.stop();
        stoppedAt.put(at);
        retryAt.put(atomicLoad(ctl.get.backoffRetryAtMono));
    }
}

version (unittest)
{
    /// How `leaseHandler` breaks the lease rule.
    private enum LeaseAct { late, lateOwn, twice, extended, own, queued, queuedOwn }

    private JobAction leaseHandler(Job job, LeaseAct act)
    {
        import camunda.generated : JobChangeset, JobKey, JobUpdateRequest;
        import camunda.safeio : sleepMs;
        import std.exception : assertThrown;
        // Takes the client's only connection until it times out, long after
        // the job's lease ran out.
        void stall()
        {
            import camunda.http : ChanSink;
            job.client.transport.submitJson("GET", "/stall", null, ChanSink.of(Chan!HttpResult.make), 1, false, 1_500);
        }
        job.stopWorker(); // one job, then the run ends
        final switch (act)
        {
        case LeaseAct.late:
            sleepMs(300);
            return JobAction.complete();
        case LeaseAct.lateOwn:
            sleepMs(300);
            job.complete(); // refused: propagates, and no failJob answers it
            return JobAction.leave();
        case LeaseAct.twice:
            job.complete();
            assertThrown!CamundaException(job.fail("again"));
            return JobAction.complete();
        case LeaseAct.extended:
            job.client.updateJob(JobKey.assumeExists(job.key), JobUpdateRequest.initEmpty()
                .changeset(JobChangeset.initEmpty().timeout(60_000)));
            sleepMs(1200);
            return JobAction.complete();
        case LeaseAct.own:
            job.complete();
            return JobAction.leave();
        case LeaseAct.queued:
            stall();
            return JobAction.complete();
        case LeaseAct.queuedOwn:
            stall();
            job.complete();
            return JobAction.leave();
        }
    }
}

// The lease kernel decides whether a job is settled: never after its timeout
// (an `updateJob` timeout counts), not even when the command had to wait for
// a connection, and never twice. An activation that waited longer than the
// job's timeout before it got the job does not count against the job.
unittest
{
    import core.atomic : atomicStore;
    import std.conv : to;
    import std.format : format;
    static struct Case { LeaseAct act; long timeoutMs; string sent; long completed, failures, delayMs; }
    static immutable Case[] cases = [
        Case(LeaseAct.late, 150, "0 0 0", 0, 1),
        Case(LeaseAct.lateOwn, 150, "0 0 0", 0, 1),
        Case(LeaseAct.twice, 60_000, "1 0 0", 1, 0),
        Case(LeaseAct.extended, 1000, "1 0 0", 1, 0),
        Case(LeaseAct.queued, 500, "0 0 0", 0, 1),
        Case(LeaseAct.queuedOwn, 500, "0 0 0", 0, 1),
        Case(LeaseAct.own, 1000, "1 0 0", 1, 0, 1_500),
        Case(LeaseAct.extended, 1000, "1 0 0", 1, 0, 1_500),
    ];
    foreach (c; cases)
    {
        auto port = Chan!int.make;
        auto done = Chan!string.make;
        auto quit = Chan!int.make;
        immutable(int)[] statuses;
        atomicStore(scriptedActivationDelayMs, c.delayMs);
        scope (exit) atomicStore(scriptedActivationDelayMs, 0);
        auto server = spawn(&scriptedCommandServer, statuses, 1, "completion", plainJob, port, done, quit);
        int p;
        port.take(p);
        auto client = CamundaClient.fromEnv([
            "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
            "CAMUNDA_AUTH_STRATEGY": "NONE",
            "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
        ]);
        auto worker = client.createJobWorker(JobWorkerConfig.create("t").maxJobs(1).threads(1).timeoutMs(c.timeoutMs));
        worker.run(&leaseHandler, c.act);
        quit.put(1);
        server.join();
        string summary, last;
        while (done.tryTake(last)) summary = last;
        assert(summary == c.sent, format("%s: %s", c.act, summary));
        const s = worker.stats;
        assert(s.completed == c.completed && s.actionFailures == c.failures && s.failed == 0
            && s.handlerExceptions == 0 && s.unaccounted == 0, format("%s: %s", c.act, s));
    }
}
