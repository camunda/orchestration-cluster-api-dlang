/// The shared HTTP transport: config, auth, retry, backpressure, TLS.
///
/// Spec-agnostic. `CamundaClient` (the typed SDK) and generic consumers such
/// as d8ctl both send every request through here, so `CAMUNDA_*` semantics,
/// OAuth, retry and backpressure behave identically.
module camunda.transport;

@safe:

import camunda.auth;
import camunda.backpressure;
import camunda.clock;
import camunda.config;
import camunda.contract : AuthBackoffState, AuthEvent, AuthOutput, LeaseState, PermitToken, PoolCallKind,
    RetryAction, SignalClass, SignalRoute, TransportPoolState, expireLease, maySettle, poolRejectionStep, routeOf,
    settleLease = settle;
import camunda.pooladmission : AdmissionAuth, AdmissionCancelledException, AdmissionPool, newTransportPool;
import camunda.errors;
import camunda.http;
import camunda.jsonx;
import camunda.retry;
import camunda.safeio : Chan, JoinHandle, Lock, Locked, ThreadSafe, cancelStopAtExit, monoNowMs, spawnBackground, stopAtExit;
import camunda.version_ : sdkUserAgent;
import std.json;

/// Options for constructing a `Transport` (or a `CamundaClient`).
struct CamundaOptions
{
    string[string] config;
    Clock clock;
    /// Custom headers applied to every API request, on top of (and winning
    /// over) `CAMUNDA_DEFAULT_HEADERS`. A custom `Content-Type` overrides
    /// even the body's default — for a multipart body you must then preserve
    /// the boundary parameter yourself. Values may be secrets: never log
    /// them.
    string[string] headers;

    static CamundaOptions create()
    {
        CamundaOptions o;
        return o;
    }

    CamundaOptions withKey(string key, string value)
    {
        config[key] = value;
        return this;
    }

    /// Add a custom header sent with every API request (never to the OAuth
    /// token endpoint). Applied last, merged case-insensitively, so it may
    /// replace the SDK's own `Authorization` / `Accept` headers — and even
    /// `Content-Type`: for a multipart body you must then preserve the
    /// boundary parameter yourself. The name must be
    /// an HTTP token and the value free of control characters (horizontal
    /// tab allowed); anything else is a `ConfigException` whose message
    /// names the header but never the value (it may be a secret).
    CamundaOptions withHeader(string name, string value)
    {
        validateHeader(name, value);
        headers[name] = value;
        return this;
    }

    CamundaOptions withClock(Clock clock)
    {
        this.clock = clock;
        return this;
    }
}

/// Generic, spec-agnostic Camunda REST transport.

/// Which spec server an operation is resolved against. Most operations use the
/// top-level `{schema}://{host}:{port}/v2`; cluster-admin operations
/// (`/cluster/v2/...`) declare the bare root `{schema}://{host}:{port}`.
/// (camunda/orchestration-cluster-api-dlang#6)
enum ServerBase
{
    api,
    root,
}

/// `restAddress` without its trailing `/v2` (and slashes): the bare-root server.
string rootAddress(string restAddress) pure
{
    auto a = restAddress;
    while (a.length && a[$ - 1] == '/') a = a[0 .. $ - 1];
    if (a.length >= 3 && a[$ - 3 .. $] == "/v2") a = a[0 .. $ - 3];
    return a;
}

unittest
{
    assert(rootAddress("http://localhost:8080/v2") == "http://localhost:8080");
    assert(rootAddress("https://z.example/v2/") == "https://z.example");
    assert(rootAddress("https://gw.example/base") == "https://gw.example/base");
}

/// Thread-safe once configured: request methods may run on several threads
/// at once. `Authentication` and `BackpressureManager` lock their own state,
/// every request runs on the transport's own `HttpEngine` I/O thread over a
/// small pool of keep-alive connections (`CAMUNDA_SDK_HTTP_MAX_CONNECTIONS`),
/// however many threads send them, and the configuration and
/// headers are fixed at construction. Setters (`userAgent`) are
/// configuration: call them before sharing. A `TestClock` is not
/// synchronized, so don't share a transport built with one.
final class Transport
{
    private CamundaConfig _config;
    private Authentication _auth;
    private Clock _clock;
    private BackpressureManager _bp;
    // The optional cap on concurrent initiating calls.
    private InitiationLimiter _initiation;
    private HttpEngine _engine;
    private string _userAgent = sdkUserAgent;
    private string[string] _headers;
    // Requests waiting for an OAuth token (see `submitJson`).
    private Lock _prepLock;
    private Chan!Prepared _prep;
    private bool _prepRunning;
    /// Requests queued for the preparation thread and not yet dispatched
    /// or ended (under `_prepLock`), so `sweepCancelled` reaches them.
    private Prepared[] _awaitingAuth;
    /// Requests the preparation thread has claimed for dispatch and not
    /// yet handed to their pool (or ended), under `_prepLock`: in neither
    /// `_awaitingAuth` nor a pool's queue, so `sweepCancelled` waits for
    /// them (#200).
    private size_t _dispatching;
    /// Test hook, run before a claimed request is handed on. Declared in
    /// every build (only unittests set it), so the class layout does not
    /// depend on `-unittest`: the runtime library and a unittest build of
    /// its users must agree on field offsets.
    package void delegate() @safe beforeDispatchHook;
    private bool _closed;
    // The preparation thread (running, or the last one); joined by the next
    // start and by `close`.
    private JoinHandle _prepThread;
    /// The `stopAtExit` registration (0 until the preparation thread first
    /// starts, and after `close`).
    private size_t _exitStop;
    private Lock _closeLock;
    /// Set (under `_closeLock`) by the first `close`.
    private bool _closeStarted;
    /// The shutdown state (`CloseState`): later callers wait for `done`,
    /// or take over a shutdown left `pending`.
    private shared Locked!int _closedSignal;
    // Job leases registered by this client's job workers, by job key.
    private Lock _leaseLock;
    // A key holds more than one lease only while activations of the same
    // job overlap (an old handler outlives its lease); see `jobLease`.
    private JobLease[][string] _leases;
    private ulong _nextLeaseId;
    // activate.auth-backoff: one 401/403 backoff for the whole client
    // (camunda.contract.AuthBackoffState), under `_authLock`.
    private Lock _authLock;
    private AuthBackoffState _authBackoff;
    // transport.pool-overflow: every REST call is admitted by one of two
    // instances of the kernel (camunda.contract.TransportPoolState) before
    // it reaches the engine: ordinary calls (`CAMUNDA_SDK_HTTP_MAX_CONNECTIONS`)
    // and long polls (`CAMUNDA_SDK_HTTP_MAX_LONG_POLLS`), so long polls can
    // never take the slots job completions need. Creations that await
    // completion have a long-poll pool of their own (`_awaitPool`, the same
    // cap): job activation capacity they can never take, so a create
    // waiting for a job never blocks the activation of that job (#225).
    private AdmissionPool _pool, _longPool, _awaitPool;

    /// This transport as a value other threads may hold (`spawn` arguments).
    ThreadSafe!Transport threadSafe()
    {
        // Sound by the class contract above: every mutable part is locked
        // or per thread.
        return ThreadSafe!Transport.assumeThreadSafe(this);
    }

    this(CamundaOptions options)
    {
        _config = options.config is null
            ? CamundaConfig.fromEnv()
            : CamundaConfig.fromEnv(options.config);
        _clock = options.clock is null ? liveClock() : options.clock;
        _auth = new Authentication(_config, _clock);
        _bp = new BackpressureManager(_config.backpressureProfile, _clock);
        _initiation = new InitiationLimiter(_config, _clock);
        // The engine carries the ordinary pool's wire capacity, plus one
        // connection for the OAuth token request (it runs on this engine,
        // outside the pools), so an admitted call never waits in the
        // engine's queue. Long polls do not count against the engine's
        // limit; their own pool bounds them.
        _engine = new HttpEngine(newTransportPool(_config.httpMaxConnections, _config).connections + 1,
            2 * newTransportPool(_config.httpMaxLongPolls, _config).connections);
        // The extra engine slot is for unpooled requests (OAuth): the
        // ordinary pool's own cache keeps only its connections (#223).
        // Each long-poll pool's cache keeps one pool's connections, not the
        // doubled budget both long-poll pools share (#225).
        version (Windows) {} else
        {
            _engine.limitPooledSockets(newTransportPool(_config.httpMaxConnections, _config).connections);
            _engine.limitLongPollSockets(newTransportPool(_config.httpMaxLongPolls, _config).connections);
        }
        // An OAuth token may expire while a call waits for a pool slot:
        // the pools read the auth headers again after admission.
        auto admittedAuth = _config.authStrategy == AuthStrategy.oauth
            && !hasHeaderNamed(mergeHeadersCaseInsensitive(_config.defaultHeaders, options.headers), "authorization") ? new OAuthAdmission(_auth) : null;
        _pool = new AdmissionPool(_engine, _config.httpMaxConnections, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", _config,
            admittedAuth);
        _longPool = new AdmissionPool(_engine, _config.httpMaxLongPolls, "CAMUNDA_SDK_HTTP_MAX_LONG_POLLS", _config,
            admittedAuth);
        _awaitPool = new AdmissionPool(_engine, _config.httpMaxLongPolls, "CAMUNDA_SDK_HTTP_MAX_LONG_POLLS", _config,
            admittedAuth);
        // OAuth token requests run on this transport's engine, so `close`
        // ends and joins them too (never on the shared default engine).
        _auth.engine = _engine;
        _prepLock = new Lock;
        _closeLock = new Lock;
        _leaseLock = new Lock;
        _authLock = new Lock;
        _authBackoff = AuthBackoffState.make();
        _prep = Chan!Prepared.make;
        {
            import camunda.pooladmission : CloseState;
            _closedSignal = new shared Locked!int(CloseState.running);
        }
        // Programmatic headers win over CAMUNDA_DEFAULT_HEADERS on the same
        // (case-insensitive) name. Validate here too: `options.headers` is a
        // public field, so direct assignment bypasses `withHeader`; every
        // programmatic header must fail closed before reaching curl.
        foreach (k, v; options.headers)
            validateHeader(k, v);
        _headers = mergeHeadersCaseInsensitive(_config.defaultHeaders, options.headers);
        foreach (warning; tlsWarnings(_config.tls))
            jobCommandLog(_config.logLevel, LogLevel.warn, warning);
    }

    static Transport fromEnv()
    {
        return new Transport(CamundaOptions.create);
    }

    static Transport fromEnv(string[string] overrides)
    {
        CamundaOptions o;
        o.config = overrides;
        return new Transport(o);
    }

    const(CamundaConfig) config() const { return _config; }
    Clock clock() { return _clock; }
    Authentication auth() { return _auth; }
    BackpressureState backpressureState() const { return _bp.state(); }
    /// The engine that runs this transport's requests.
    HttpEngine engine() { return _engine; }

    /// Override the `User-Agent` (e.g. a CLI identifying itself).
    void userAgent(string ua) { _userAgent = ua; }
    string userAgent() const { return _userAgent; }

    /// The custom headers sent with every request (config + programmatic,
    /// already merged). Values may be secrets: never log them.
    const(string[string]) headers() const { return _headers; }

    JSONValue requestJson(string method, string path, JSONValue body_, string[string] query,
        ServerBase server = ServerBase.api)
    {
        auto res = guardedRequest(method, path, body_, query, server);
        if (!res.body_.length) return emptyObject();
        try return parseJSON(res.body_);
        catch (Exception e)
            throw new SerializationException("failed to parse JSON response: " ~ e.msg, __FILE__, __LINE__, e);
    }

    void requestVoid(string method, string path, JSONValue body_, string[string] query,
        ServerBase server = ServerBase.api)
    {
        guardedRequest(method, path, body_, query, server);
    }

    string requestText(string method, string path, JSONValue body_, string[string] query,
        ServerBase server = ServerBase.api)
    {
        return guardedRequest(method, path, body_, query, server).body_;
    }

    immutable(ubyte)[] requestBytes(string method, string path, JSONValue body_, string[string] query,
        ServerBase server = ServerBase.api)
    {
        return guardedRequest(method, path, body_, query, server).bytes;
    }

    /// Record the lease of an activated job (its job lease token, if it
    /// was activated `withLease`, and its deadline on `clock.nowMs`). Job
    /// commands sent through this client for that key then carry the token
    /// (unless the body sets one) and are retried per the lease
    /// (camunda/orchestration-cluster-api-dlang#84). Job workers register
    /// the jobs they activate and forget them once settled. Returns the
    /// lease id, which `forgetJobLease` takes.
    ulong registerJobLease(string jobKey, JobLease lease)
    {
        return _leaseLock.run({
            lease.id = ++_nextLeaseId;
            _leases[jobKey] ~= lease;
            return lease.id;
        });
    }

    /// Drop the lease `id` of `jobKey` (the id `registerJobLease` returned).
    /// Another activation's lease of the same job is kept.
    void forgetJobLease(string jobKey, ulong id)
    {
        _leaseLock.run({
            auto p = jobKey in _leases;
            if (p is null) return;
            JobLease[] kept;
            foreach (l; *p) if (l.id != id) kept ~= l;
            if (kept.length) *p = kept;
            else _leases.remove(jobKey);
        });
    }

    /// The lease registered for `jobKey`, or `JobLease.init` (no token, no
    /// known deadline). While two activations of the job are registered
    /// (an old handler still runs after its lease ran out), a command sent
    /// by key cannot tell which one it belongs to: `JobLease.init` then, so
    /// it never borrows the newer activation's token or deadline.
    JobLease jobLease(string jobKey)
    {
        return _leaseLock.run({
            if (auto p = jobKey in _leases)
            {
                if (p.length == 1) return (*p)[0];
                // Ambiguous: no token or deadline, but keep a cancellation
                // hook every activation shares (one run), so overlap does
                // not lift it (#94). Differing hooks: the handler thread's
                // own (`setThreadRetryCancellation`) applies.
                JobLease shared_;
                shared_.cancel = (*p)[0].cancel;
                foreach (l; (*p)[1 .. $])
                    if (l.cancel !is shared_.cancel) shared_.cancel = null;
                return shared_;
            }
            return JobLease.init;
        });
    }

    /// Whether lease `id` of `jobKey` may still be settled: held, with its
    /// deadline ahead on `clock.nowMs`. A lease past its deadline is lost
    /// for good (`camunda.contract.expireLease`). A forgotten lease may not
    /// be settled either; id 0 (nothing registered) always may.
    bool maySettleJobLease(string jobKey, ulong id)
    {
        if (id == 0) return true;
        const now = _clock.nowMs;
        return _leaseLock.run({
            auto l = liveLease(jobKey, id, now);
            return l !is null && maySettle(l.state);
        });
    }

    /// Settle lease `id` of `jobKey` (`camunda.contract.settle`): returns
    /// whether that was allowed, at most once per lease. Id 0 is allowed.
    bool settleJobLease(string jobKey, ulong id)
    {
        if (id == 0) return true;
        const now = _clock.nowMs;
        return _leaseLock.run({
            auto l = liveLease(jobKey, id, now);
            return l !is null && settleLease(l.state);
        });
    }

    /// The lease `id` of `jobKey`, whatever other activations of the job are
    /// registered. One that is gone has run out: nothing may be sent for it.
    package JobLease jobLeaseById(string jobKey, ulong id)
    {
        return _leaseLock.run({
            if (auto p = jobKey in _leases)
                foreach (ref l; *p) if (l.id == id) return l;
            JobLease gone;
            gone.state = LeaseState.lost;
            gone.expiresAtMs = long.min;
            return gone;
        });
    }

    /// The deadline of lease `id` of `jobKey`; `long.max` when unknown.
    long jobLeaseDeadlineMs(string jobKey, ulong id)
    {
        return _leaseLock.run({
            if (auto p = jobKey in _leases)
                foreach (ref l; *p) if (l.id == id) return l.deadlineMs;
            return long.max;
        });
    }

    /// The registered lease, expired first if its deadline passed; null
    /// when there is none. Call with `_leaseLock` held.
    private JobLease* liveLease(string jobKey, ulong id, long now)
    {
        if (auto p = jobKey in _leases)
            foreach (i; 0 .. p.length)
                if ((*p)[i].id == id)
                {
                    auto l = &(*p)[i];
                    if (now >= l.expiryMs) expireLease(l.state);
                    return l;
                }
        return null;
    }

    /// An `updateJob` whose successful attempt was sent at `sentMs` gave the
    /// job a new timeout: the deadline of the leases still held for it moves.
    private void moveJobDeadline(string jobKey, long sentMs, long timeoutMs)
    {
        const d = timeoutMs > long.max - sentMs ? long.max : sentMs + timeoutMs;
        _leaseLock.run({
            if (auto p = jobKey in _leases)
                foreach (ref l; *p)
                {
                    if (sentMs >= l.expiryMs) expireLease(l.state);
                    if (maySettle(l.state)) l.deadlineMs = l.expiresAtMs = d;
                }
        });
    }

    /// Send a pre-built raw body (e.g. multipart/form-data) with auth,
    /// retry and backpressure. Returns the 2xx response.
    HttpResponse requestRaw(string method, string path, string contentType, const(ubyte)[] rawBody,
        ServerBase server = ServerBase.api, string[string] query = null)
    {
        const class_ = signalClassOf(method, path);
        auto token = admitRequest(method, path);
        scope (exit) leave(class_, token);
        HttpResponse res;
        try
        {
            const(ubyte)[] payload = rawBody;
            bool fenced;
            const jobCommand = isJobCommand(method, path);
            // One lease snapshot for the token and the retry bound, so a
            // reactivation in between cannot mix two activations.
            auto lease = jobCommand ? jobLease(jobCommandKey(path)) : JobLease.init;
            if (jobCommand)
                payload = rawWithJobLeaseToken(contentType, rawBody, lease.token, fenced);
            HttpResponse once(long sendBeforeMs, bool bestEffort, RetryCancellation cancel)
            {
                HttpRequest req = baseRequest(method, path, query, server);
                req.contentType = contentType;
                req.rawBody = payload.dup;
                // A raw JSON create that awaits completion waits like one
                // built from a `JSONValue`: keep it off the ordinary pool.
                req.longPoll = req.longPoll || isRawLongWait(method, path, effectiveContentType(req), req.rawBody);
                req.freshConnection = needsFreshConnection(method, path, fenced);
                req.singleSend = needsSingleSend(method, path);
                applySendBefore(req, sendBeforeMs, bestEffort);
                return send(req, cancel);
            }
            HttpResponse unbounded() { return once(long.max, false, null); }
            if (jobCommand) res = jobCommandWithRetry(path, lease, fenced, long.max, &once);
            else if (isInitiatingCall(method, path))
                res = withInitiatingRetry!HttpResponse(_config.retry, _clock, &unbounded,
                    isNonIdempotentCall(method, path),
                    effectiveRetryUnknownOutcome(_config.retry.retryUnknownOutcome),
                    effectiveRetryInitiationBackpressure(_config.retry.retryInitiationBackpressure));
            else res = withRetry!HttpResponse(_config.retry, _clock, &unbounded);
        }
        catch (Exception e)
        {
            _bp.recordOutcome(class_, signalStatus(e));
            throw e;
        }
        _bp.recordOutcome(class_, signalStatus(null));
        return res;
    }

    /// Run `admit`, recording a refusal of a job command (closed client) for
    /// `isJobCommandFailureFor`, so a worker never turns it into `failJob`.
    private PermitToken admitRequest(string method, string path)
    {
        try return admit(method, path);
        catch (Exception e)
        {
            if (isJobCommand(method, path)) noteJobCommandFailure(e, jobCommandKey(path), false);
            throw e;
        }
    }

    /// Admit `method path`: an initiating call by the initiation limiter,
    /// any other by a backpressure permit unless it is exempt (see
    /// `isBackpressureExempt`). The returned token is empty when no permit
    /// was taken. Pair every return with one `leave`.
    private PermitToken admit(string method, string path)
    {
        ensureOpen();
        if (isBackpressureExempt(method, path)) return PermitToken.init;
        if (routeOf(signalClassOf(method, path)) == SignalRoute.toCaller)
        {
            _initiation.acquire(method ~ " " ~ path, () => isClosed, engineClosedError);
            return PermitToken.init;
        }
        return _bp.acquireToken(() => isClosed, engineClosedError);
    }

    /// End a call `admit` let in.
    private void leave(SignalClass class_, ref PermitToken token)
    {
        if (routeOf(class_) == SignalRoute.toCaller) _initiation.release();
        if (token.counted) _bp.release(token);
    }

    /// Throw the engine-closed `CamundaException` once `close` was called:
    /// every request entry point checks this before admission or auth.
    private void ensureOpen()
    {
        if (isClosed) throw new CamundaException(engineClosedError);
    }

    /// Send a job command for the activation whose lease is `leaseId` (0:
    /// not known, as `requestVoid`). Its first send goes out before that
    /// lease runs out or not at all (`SendDeadlineException`), however long
    /// authentication or the wait for a connection takes.
    package void requestForLease(string path, JSONValue body_, ulong leaseId)
    {
        guardedRequest("POST", path, body_, null, ServerBase.api, leaseId);
    }

    private HttpResponse guardedRequest(string method, string path, JSONValue body_, string[string] query,
        ServerBase server, ulong leaseId = 0)
    {
        const class_ = signalClassOf(method, path);
        auto token = admitRequest(method, path);
        scope (exit) leave(class_, token);
        HttpResponse res;
        long attemptMs; // when the last attempt was handed to its pool
        try
        {
            const jobCommand = isJobCommand(method, path);
            JSONValue payload = body_;
            // One lease snapshot for the token and the retry bound, so a
            // reactivation in between cannot mix two activations.
            auto lease = !jobCommand ? JobLease.init
                : leaseId ? jobLeaseById(jobCommandKey(path), leaseId) : jobLease(jobCommandKey(path));
            if (jobCommand) payload = withJobLeaseToken(payload, lease.token);
            const fenced = jobCommand && hasLeaseToken(payload);
            HttpResponse once(long sendBeforeMs, bool bestEffort, RetryCancellation cancel)
            {
                HttpRequest req = baseRequest(method, path, query, server);
                if (shouldSendJsonBody(method, payload))
                {
                    req.body_ = payload.toString;
                    req.contentType = "application/json";
                }
                req.longPoll = req.longPoll || isLongWait(method, path, req.body_);
                req.freshConnection = needsFreshConnection(method, path, fenced);
                req.singleSend = needsSingleSend(method, path);
                applySendBefore(req, sendBeforeMs, bestEffort);
                attemptMs = _clock.nowMs;
                return send(req, cancel);
            }
            HttpResponse unbounded() { return once(long.max, false, null); }
            if (jobCommand)
                res = jobCommandWithRetry(path, lease, fenced, leaseId ? lease.expiryMs : long.max, &once);
            else if (isInitiatingCall(method, path))
                res = withInitiatingRetry!HttpResponse(_config.retry, _clock, &unbounded,
                    isNonIdempotentCall(method, path),
                    effectiveRetryUnknownOutcome(_config.retry.retryUnknownOutcome),
                    effectiveRetryInitiationBackpressure(_config.retry.retryInitiationBackpressure));
            else res = withRetry!HttpResponse(_config.retry, _clock, &unbounded);
        }
        catch (Exception e)
        {
            _bp.recordOutcome(class_, signalStatus(e));
            throw e;
        }
        if (const timeout = jobTimeoutUpdate(method, path, body_))
        {
            // The engine counts the timeout from the attempt it accepted,
            // not from before authentication, the pool wait or a retry.
            import camunda.safeio : monoNowMs;
            const mono = monoNowMs;
            moveJobDeadline(jobCommandKey(path), sendClockMs(attemptMs, _clock.nowMs, mono, res.sentAtMs), timeout);
        }
        _bp.recordOutcome(class_, signalStatus(null));
        return res;
    }

    /// Send a job command per the job-command retry rule (see
    /// `decideJobCommand`): retry with backoff and jitter, treat 404
    /// (and 409 when fenced) on a retry as done, and warn once when the
    /// retries run out. A failure is recorded for `isJobCommandFailureFor`
    /// before it is rethrown.
    /// `lease` is the snapshot the caller took the token from.
    /// `firstSendBefore` is the latest time of the first send (`long.max`:
    /// none); retries follow the retry rule instead.
    /// `once` sends one attempt no later than its first argument, the latest
    /// send time on `_clock`; the second says whether that is best effort
    /// (see `applySendBefore`).
    private HttpResponse jobCommandWithRetry(string path, JobLease lease, bool fenced, long firstSendBefore,
        scope HttpResponse delegate(long, bool, RetryCancellation) @safe once)
    {
        const key = jobCommandKey(path);
        const kind = jobCommandKind(path);
        const deadline = lease.deadlineMs;
        // A command its pool rejected was never sent: it may go out until
        // the lease really runs out, not only until the retry bound.
        const expiry = lease.expiryMs;
        // The calling thread's run takes precedence: it is where the
        // command originates, whatever lease lookup by key found (#94).
        if (tlsRetryCancellation !is null) lease.cancel = tlsRetryCancellation;
        const commandRetry = lease.hasCommandRetry ? lease.commandRetry : _config.jobCommandRetry;
        const budget = _config.retry.maxAttempts;
        uint attempt = 1; // the attempt being sent, from the kernel's `nextAttempt`
        bool unknownSeen; // an earlier attempt's outcome was unknown
        long poolRejections; // local transport pool rejections (nothing sent)
        PoolRejectedException lastRejection; // reported if a pool retry cannot go out in time
        Exception last;
        for (;;)
        {
            // Re-check the lease bound when the retry is due (a slow sleep
            // or clock jump must not send it late).
            if (attempt > 1 && lease.cancel !is null && lease.cancel.retryCancelled())
            {
                // The worker's shutdown deadline passed: send nothing more.
                // The outcome is what the attempts so far left.
                if (unknownSeen)
                    jobCommandLog(_config.logLevel, LogLevel.warn, unknownOutcomeMessage(key, kind, attempt - 1,
                        "retry cancelled at the job worker's shutdown deadline"));
                noteJobCommandFailure(last, key, unknownSeen);
                throw last;
            }
            if (attempt > 1 && !jobCommandRetryAllowedAt(kind, fenced, unknownSeen, commandRetry,
                    _clock.nowMs, deadline))
            {
                jobCommandLog(_config.logLevel, LogLevel.warn, unknownOutcomeMessage(key, kind, attempt - 1));
                noteJobCommandFailure(last, key, true);
                throw last;
            }
            // The lease bound again, enforced at the last moment before
            // the bytes go out: authentication and the wait for a
            // connection may take longer than the check above allowed for.
            long sendBefore = attempt > 1
                ? jobCommandSendBeforeMs(kind, fenced, unknownSeen, commandRetry, deadline)
                : firstSendBefore;
            // A retry after a local pool rejection is bounded by the lease
            // whatever the wire-attempt count: a slow sleep or slow
            // authentication must not send it after the lease expired.
            if (poolRejections > 0 && expiry < sendBefore) sendBefore = expiry;
            const firstSend = attempt == 1 && poolRejections == 0;
            // Every attempt, the first included, carries the cancellation
            // into pool admission: it may wait for a slot past the worker's
            // shutdown deadline, when no worker reads its result.
            try return once(sendBefore, firstSend, lease.cancel);
            catch (PoolRejectedException e)
            {
                // Rejected locally by a full transport pool: never sent.
                // Retry while the retry would go out before the lease
                // deadline (transport.pool-rejected-command), so a pending
                // long poll cannot fail a finished handler's command. Not a
                // wire attempt: `attempt` stays.
                const now = _clock.nowMs;
                const leaseDeadline = expiry == long.max || expiry < 0 ? 0 : expiry;
                const d = poolRejectionStep(PoolCallKind.jobCommand, ++poolRejections, now < 0 ? 0 : now,
                    leaseDeadline, _config.retry.baseDelayMs, _config.retry.maxDelayMs);
                if (d.action != RetryAction.retry || (lease.cancel !is null && lease.cancel.retryCancelled()))
                {
                    // The outcome is what the attempts so far left.
                    if (last is null)
                    {
                        noteJobCommandFailure(e, key, false);
                        throw e;
                    }
                    if (unknownSeen)
                        jobCommandLog(_config.logLevel, LogLevel.warn, unknownOutcomeMessage(key, kind, attempt - 1));
                    noteJobCommandFailure(last, key, unknownSeen);
                    throw last;
                }
                lastRejection = e;
                _clock.sleep(d.delayMs);
                continue;
            }
            catch (AdmissionCancelledException e)
            {
                // The first attempt: nothing was sent at all.
                if (last is null)
                {
                    noteJobCommandFailure(e, key, false);
                    throw e;
                }
                // Not sent: cancelled while waiting for a slot. The outcome
                // is what the attempts so far left.
                if (unknownSeen)
                    jobCommandLog(_config.logLevel, LogLevel.warn, unknownOutcomeMessage(key, kind, attempt - 1,
                        "retry cancelled at the job worker's shutdown deadline"));
                noteJobCommandFailure(last, key, unknownSeen);
                throw last;
            }
            catch (SendDeadlineException e)
            {
                // Not sent: the outcome stays what the earlier attempt left.
                if (last is null)
                {
                    // The lease ran out before the first send, or before a
                    // retry after pool rejections. Nothing was sent.
                    // A missing pre-send hook is permanent: keep its
                    // diagnostic rather than report pool exhaustion.
                    import camunda.retry : sendHookMissingReason;
                    const missing = sendHookMissingReason(e);
                    if (missing !is null)
                        jobCommandLog(_config.logLevel, LogLevel.warn, missing);
                    Exception first = missing is null && lastRejection !is null ? lastRejection : e;
                    noteJobCommandFailure(first, key, false);
                    throw first;
                }
                import camunda.retry : sendHookMissingReason;
                const hookReason = sendHookMissingReason(e);
                // Only an earlier unknown outcome makes this one unknown: a
                // retry after known failures (429/503, pool rejections) that
                // was not sent leaves the command definitely unapplied.
                if (unknownSeen)
                    jobCommandLog(_config.logLevel, LogLevel.warn, hookReason is null
                        ? unknownOutcomeMessage(key, kind, attempt - 1)
                        : unknownOutcomeMessage(key, kind, attempt - 1, hookReason));
                else if (hookReason !is null)
                    jobCommandLog(_config.logLevel, LogLevel.warn, hookReason);
                noteJobCommandFailure(last, key, unknownSeen);
                throw last;
            }
            catch (Exception e)
            {
                const delay = backoffDelayMs(_config.retry, attempt - 1);
                const d = decideJobCommand(e, attempt, budget, kind, fenced, commandRetry,
                    _clock.nowMs + delay, deadline, unknownSeen);
                if (d.action == RetryAction.done)
                {
                    logDoneOnRetry(_config.logLevel, key, kind, e);
                    if (lease.stats !is null) lease.stats.countDoneOnRetry();
                    lastDoneOnRetryJobKey = key;
                    return HttpResponse(204);
                }
                const unknownBefore = unknownSeen; // an earlier attempt's outcome was unknown
                if (isUnknownOutcome(e)) unknownSeen = true;
                if (d.action != RetryAction.retry)
                {
                    // Warn once when the command may have landed: after
                    // exhausted retries, or when the rule stops retrying.
                    const warning = jobCommandStopWarning(key, kind, attempt, e, isBudgetSpent(d, attempt, budget),
                        unknownBefore, unknownSeen);
                    if (warning.length) jobCommandLog(_config.logLevel, LogLevel.warn, warning);
                    noteJobCommandFailure(e, key, unknownSeen);
                    throw e;
                }
                // A bounded retry cannot be sent without the pre-send hook
                // (libcurl before 7.80): stop now instead of sleeping first.
                import camunda.http : sendDeadlineEnforceable;
                if (jobCommandSendBeforeMs(kind, fenced, unknownSeen, commandRetry, deadline) != long.max
                    && !sendDeadlineEnforceable)
                {
                    import camunda.retry : sendHookMissingReason;
                    import camunda.http : sendHookMissingError;
                    jobCommandLog(_config.logLevel, LogLevel.warn, unknownOutcomeMessage(key, kind, attempt,
                        sendHookMissingReason(new SendDeadlineException(sendHookMissingError))));
                    noteJobCommandFailure(e, key, true);
                    throw e;
                }
                last = e;
                if (lease.cancel !is null && lease.cancel.retryCancelled())
                {
                    if (unknownSeen)
                        jobCommandLog(_config.logLevel, LogLevel.warn, unknownOutcomeMessage(key, kind, attempt,
                            "retry cancelled at the job worker's shutdown deadline"));
                    noteJobCommandFailure(e, key, unknownSeen);
                    throw e;
                }
                _clock.sleep(delay);
                attempt = d.nextAttempt;
            }
        }
    }

    /// Base URL for `server`: the configured REST address (`…/v2`), or its
    /// root for operations whose spec declares the bare-root server.
    string baseAddress(ServerBase server = ServerBase.api) const
    {
        return server == ServerBase.root ? rootAddress(_config.restAddress) : _config.restAddress;
    }

    private HttpRequest baseRequest(string method, string path, string[string] query, ServerBase server)
    {
        return requestWith(_auth.headers(), method, path, query, server);
    }

    /// Bound `req` by `sendBeforeMs`, a latest send time on `_clock`
    /// (`long.max`: none). Call it after the auth headers are in: throws
    /// `SendDeadlineException` when the time has passed already, and
    /// otherwise hands the rest of the budget to the engine, which checks
    /// it again when a connection is free and the transfer would start.
    /// `bestEffort`: see `WireRequest.sendBeforeBestEffort`.
    private void applySendBefore(ref HttpRequest req, long sendBeforeMs, bool bestEffort)
    {
        if (sendBeforeMs == long.max) return;
        // The engine's time is read first: a delay before the clock read
        // then shortens the converted budget instead of extending it.
        const mono = monoNowMs;
        const now = _clock.nowMs;
        if (sendBeforeMs == long.min || now >= sendBeforeMs)
            throw new SendDeadlineException("not sent: the latest send time passed before the request was ready");
        req.sendBeforeMonoMs = mono + (sendBeforeMs - now);
        req.sendBeforeBestEffort = bestEffort;
    }

    private HttpRequest requestWith(string[string] authHeaders, string method, string path,
        string[string] query, ServerBase server)
    {
        version (unittest) if (afterAuthHook !is null) afterAuthHook(path);
        HttpRequest req;
        req.method = method;
        req.url = joinUrl(baseAddress(server), path, query);
        // A job activation may wait on the server for its whole request
        // timeout: it runs outside the connection limit however it is sent
        // (a JSON body may add an awaited creation: see `isLongWait`).
        req.longPoll = isJobActivation(method, path);
        req.headers = authHeaders;
        req.headers["Accept"] = "application/json, */*";
        req.headers["User-Agent"] = _userAgent;
        // Custom headers go last and merge case-insensitively, so they may
        // replace the SDK's own Authorization/Accept (matching c8ctl). They
        // never reach the OAuth token endpoint: that request is built in
        // auth.d, not here. Values may be secrets: never log them.
        req.headers = mergeHeadersCaseInsensitive(req.headers, _headers);
        // Body-related defaults are decided here, not in perform(): a custom
        // Content-Type or Expect must not be overwritten by a body default
        // added later. perform() only fills in what is still absent.
        if (hasHeaderNamed(req.headers, "content-type"))
            req.contentType = "";
        if (hasHeaderNamed(req.headers, "expect"))
            req.suppressExpect = false;
        req.certPath = _config.tls.certPath;
        req.keyPath = _config.tls.keyPath;
        req.caPath = _config.tls.caPath;
        req.keyPassphrase = _config.tls.keyPassphrase;
        req.certPem = _config.tls.cert;
        req.keyPem = _config.tls.key;
        req.caPem = _config.tls.ca;
        req.keystorePath = _config.tls.keystorePath;
        req.keystorePassword = _config.tls.keystorePassword;
        req.revocationHardFail = _config.tls.revocationHardFail;
        return req;
    }

    /// Send a JSON request without waiting, with auth and the custom
    /// headers but without retry or the backpressure gate (the caller
    /// decides; job commands are exempt from the gate anyway). The result
    /// goes to `sink` on the I/O thread, carrying `tag`; read it with
    /// `checked`, and report the final outcome with `recordOutcome`.
    /// `longPoll` marks a job activation (see `HttpRequest.longPoll`);
    /// `timeoutMs` 0 keeps the 30 s default.
    ///
    /// Never blocks on authentication: when the OAuth token must first be
    /// fetched, the request waits for it on this transport's preparation
    /// thread, and a failure to get one is delivered to `sink` like any
    /// other failed request.
    /// `sendBeforeMs` is the latest send time on the transport clock
    /// (`long.max`: none), enforced after authentication and again when a
    /// connection is free; a request not sent by then is delivered with
    /// `HttpResult.notSent` (`checked` throws `SendDeadlineException`).
    void submitJson(string method, string path, string jsonBody, ThreadSafe!HttpSink sink, long tag,
        bool longPoll = false, long timeoutMs = 0)
    {
        submitJson(method, path, jsonBody, sink, tag, longPoll, timeoutMs, long.max);
    }

    /// ditto
    void submitJson(string method, string path, string jsonBody, ThreadSafe!HttpSink sink, long tag,
        bool longPoll, long timeoutMs, long sendBeforeMs)
    {
        submitJson(method, path, jsonBody, sink, tag, longPoll, timeoutMs, sendBeforeMs, null);
    }

    /// ditto. A set `cancel` that reports cancelled before the request is
    /// sent (while it waits for its auth headers or a pool slot) drops it,
    /// delivered with `HttpResult.notSent`. It must be thread-safe.
    void submitJson(string method, string path, string jsonBody, ThreadSafe!HttpSink sink, long tag,
        bool longPoll, long timeoutMs, long sendBeforeMs, RetryCancellation cancel)
    {
        submitJson(method, path, jsonBody, sink, tag, longPoll, timeoutMs, sendBeforeMs, cancel, false);
    }

    /// ditto. `bestEffortDeadline`: a libcurl without the pre-send hook
    /// still sends the request (see `WireRequest.sendBeforeBestEffort`).
    void submitJson(string method, string path, string jsonBody, ThreadSafe!HttpSink sink, long tag,
        bool longPoll, long timeoutMs, long sendBeforeMs, RetryCancellation cancel, bool bestEffortDeadline)
    {
        ensureOpen();
        auto p = Prepared(method, path, jsonBody, sink, tag, longPoll, timeoutMs, sendBeforeMs,
            // Immutable holder; `RetryCancellation` is thread-safe by contract.
            ThreadSafe!CancelRef.assumeThreadSafe(new CancelRef(cancel)), bestEffortDeadline);
        string[string] authHeaders;
        if (_auth.tryHeaders(authHeaders))
        {
            dispatch(p, authHeaders);
            return;
        }
        const refused = _prepLock.run({
            if (_closed) return true;
            _awaitingAuth ~= p;
            _prep.put(p);
            if (!_prepRunning)
            {
                _prepRunning = true;
                // The last one gave up the loop under this lock and takes
                // no lock after that, so this only waits for it to return.
                _prepThread.join(false);
                _prepThread = spawnBackground(&prepLoop, threadSafe);
                if (_exitStop == 0)
                {
                    // Close this transport at runtime exit unless it is
                    // closed first, so its threads never outlive the
                    // runtime (see `stopAtExit`).
                    auto self = this;
                    _exitStop = stopAtExit(() nothrow @safe {
                        try self.close();
                        catch (Exception) {}
                    });
                }
            }
            return false;
        });
        if (refused) throw new CamundaException(engineClosedError);
    }

    /// Shut the transport down: refuse new requests (they throw
    /// `CamundaException`), end the queued and in-flight ones with
    /// `CamundaException` ("the HTTP engine is closed"), and join every
    /// thread the transport started. Once it returns, none of them is
    /// running. OAuth token requests run on this transport's engine, so a
    /// token request in flight is ended too. Idempotent and thread-safe.
    ///
    /// Callback contract (#200), for every result sink and callback this
    /// transport runs: (a) a callback may call `close`; there it only
    /// requests the shutdown and returns at once; (b) a callback must not
    /// wait for another thread to finish `close` (that thread may be
    /// joining the thread running the callback); (c) `close` on any other
    /// thread returns after every callback has finished.
    ///
    /// The first caller is elected under `_closeLock` and alone detaches
    /// the queued work (calling no caller code), stops the engine, joins
    /// every thread, delivers the detached results (no lock held), drops
    /// the exit registration, and only then sets the close signal. Called
    /// on a thread `close` joins (the preparation thread, a pool reaper, an
    /// engine thread), that runs on a separate thread; if that thread
    /// cannot start, the shutdown stays pending and the next `close` from
    /// another thread (or the runtime exit hook) finishes it.
    void close()
    {
        import camunda.pooladmission : AdmissionPool, CloseState;
        bool first;
        JoinHandle h;
        size_t exitStop;
        _closeLock.run({
            first = !_closeStarted;
            _closeStarted = true;
            if (!first) return;
            _prepLock.run({
                _closed = true;
                // Wake the preparation thread now (a `Prepared` with no
                // method is the stop signal).
                if (_prepRunning) _prep.put(Prepared.init);
                exitStop = _exitStop;
                _exitStop = 0;
                h = _prepThread;
                _prepThread = JoinHandle.init;
            });
        });
        if (!first)
        {
            if (onCloseThread) return;
            bool takeOver;
            _closedSignal.await((ref const int s) => s != CloseState.running, (ref int s) {
                takeOver = s == CloseState.pending;
                if (takeOver) s = CloseState.running;
            });
            if (takeOver)
            {
                auto w = _closeWork;
                finishClose(w.h, w.exitStop, w.pool, w.longPool, w.awaitPool);
            }
            return;
        }
        // Nothing here calls caller code.
        auto dp = _pool.detach();
        auto dl = _longPool.detach();
        auto da = _awaitPool.detach();
        if (onCloseThread)
        {
            _closeWork = CloseWork(h, exitStop, dp, dl, da);
            if (!finishInBackground())
                _closedSignal.update((ref int s) { s = CloseState.pending; });
            return;
        }
        finishClose(h, exitStop, dp, dl, da);
    }

    /// What the elected `close` hands to its background thread, or leaves
    /// pending for the next `close`.
    private static struct CloseWork
    {
        JoinHandle h;
        size_t exitStop;
        AdmissionPool.Detached pool, longPool, awaitPool;
    }
    private CloseWork _closeWork;
    version (unittest) private bool _failCloseSpawn;

    /// The rest of `close` on a separate thread; false when it could not
    /// start (the shutdown then stays pending).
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

    private static void finishCloseOn(ThreadSafe!Transport self)
    {
        auto t = self.get;
        auto w = t._closeWork;
        t.finishClose(w.h, w.exitStop, w.pool, w.longPool, w.awaitPool);
    }

    /// Stop and join everything, deliver the detached results, drop the
    /// exit registration, then set the close signal (in that order, also
    /// on failure). The exit hook therefore waits through delivery.
    private void finishClose(JoinHandle h, size_t exitStop, AdmissionPool.Detached dp,
        AdmissionPool.Detached dl, AdmissionPool.Detached da)
    {
        import camunda.pooladmission : CloseState, closingHere, removeOne;
        closingHere ~= cast(Object) this;
        scope (exit) closingHere = removeOne(closingHere, cast(Object) this);
        Prepared[] left;
        scope (exit) _closedSignal.update((ref int s) { s = CloseState.done; });
        // Stay registered until every result is delivered: runtime
        // shutdown must not finish while this closer still runs callbacks.
        scope (exit) cancelStopAtExit(exitStop);
        scope (exit)
        {
            dp.deliver();
            dl.deliver();
            da.deliver();
            foreach (ref q; left) refuse(q);
        }
        // Stop authentication: no new token wait, disk cache I/O or token
        // request starts, so the join below waits for none.
        _auth.close();
        // Close the engine: that ends a token request in flight (it runs
        // on this engine), so joining a pool reaper refreshing an admitted
        // call's token never waits for it.
        _engine.close();
        _pool.close();
        _longPool.close();
        _awaitPool.close();
        h.join(false);
        Prepared p;
        while (_prep.tryTake(p)) if (p.method.length && settle(p)) left ~= p;
    }

    /// Whether the calling thread is one `close` joins (the preparation
    /// thread, a pool reaper, an engine thread) or the thread running the first `close`.
    private bool onCloseThread()
    {
        import camunda.pooladmission : closingHere;
        foreach (o; closingHere) if (o is cast(Object) this) return true;
        return prepOf is cast(Object) this || _pool.onCloseThread || _longPool.onCloseThread
            || _awaitPool.onCloseThread
            || _engine.onEngineThread;
    }

    /// Claim `p` for its one terminal outcome (dispatch or a result) and
    /// stop tracking it; false when another thread already ended it.
    private bool settle(ref Prepared p, bool forDispatch = false)
    {
        // True exactly once, so a request swept while it waits for its auth
        // headers is never dispatched or delivered again when
        // authentication returns (#200).
        auto ref_ = p.cancel.get;
        return _prepLock.run({
            foreach (i, ref q; _awaitingAuth)
                if (q.cancel.get is ref_)
                {
                    _awaitingAuth = _awaitingAuth[0 .. i] ~ _awaitingAuth[i + 1 .. $];
                    break;
                }
            if (ref_.ended) return false;
            ref_.ended = true;
            // Counted until `prepLoop` has handed it on (see `_dispatching`).
            if (forDispatch) _dispatching++;
            return true;
        });
    }

    /// Whether `close` was called.
    bool isClosed() { return _prepLock.run({ return _closed; }); }

    private static void refuse(ref Prepared p)
    {
        HttpResult r;
        r.tag = p.tag;
        r.error = engineClosedError;
        r.configError = true;
        try p.sink.get.deliver(r);
        catch (Exception) {}
    }

    private void dispatch(ref Prepared p, string[string] authHeaders)
    {
        HttpRequest req = requestWith(authHeaders, p.method, p.path, null, ServerBase.api);
        if (p.jsonBody.length)
        {
            req.body_ = p.jsonBody;
            req.contentType = "application/json";
        }
        req.longPoll = req.longPoll || p.longPoll || isLongWait(p.method, p.path, req.body_);
        if (p.timeoutMs > 0) req.timeoutMs = p.timeoutMs;
                // Parse the body for a token only for a fail/error command: a
        // completion never needs a fresh connection.
        req.freshConnection = needsFreshConnection(p.method, p.path, false)
            && !jsonHasLeaseToken(p.jsonBody);
        req.singleSend = needsSingleSend(p.method, p.path);
        try applySendBefore(req, p.sendBeforeMs, p.bestEffortDeadline);
        catch (SendDeadlineException e)
        {
            // Delivered like an engine-side miss, never thrown to the caller.
            HttpResult r;
            r.tag = p.tag;
            r.notSent = true;
            r.error = e.msg;
            try p.sink.get.deliver(r);
            catch (Exception) {}
            return;
        }
        // Never blocks: over the cap the call queues in its pool, which
        // admits it when a slot frees or fails it at its deadline (#199).
        poolFor(req).submit(req, p.sink, p.tag,
            p.cancel.get is null ? null : p.cancel.get.get);
    }

    /// The preparation thread: gets the auth headers (which may fetch a
    /// token) for the requests `submitJson` could not send at once. Exits
    /// after a while without work; `submitJson` starts it again.
    private static void prepLoop(ThreadSafe!Transport self)
    {
        auto t = self.get;
        prepOf = t;
        for (;;)
        {
            Prepared p;
            const got = t._prep.takeFor(p, 5_000);
            const exit = t._prepLock.run({
                if (t._closed)
                {
                    t._prepRunning = false;
                    return true;
                }
                if (got || t._prep.tryTake(p)) return false;
                t._prepRunning = false;
                return true;
            });
            if (exit)
            {
                // Closing: hand it back, so `close` ends it after its join,
                // with no lock held (a sink here may wait for another closer).
                if (got && p.method.length) t._prep.put(p);
                return;
            }
            string[string] headers;
            Exception failure;
            try headers = t._auth.headers();
            catch (Exception e) failure = e;
            // `sweepCancelled` may have ended it while it waited. Claimed
            // for dispatch, it stays visible to the sweep until handed on.
            if (!t.settle(p, true)) continue;
            scope (exit) t._prepLock.run({ t._dispatching--; });
            if (t.beforeDispatchHook !is null) t.beforeDispatchHook();
            if (failure !is null)
            {
                auto r = authFailureResult(failure, p.tag);
                try p.sink.get.deliver(r);
                catch (Exception) {}
                continue;
            }
            try t.dispatch(p, headers);
            catch (Exception e)
            {
                auto r = authFailureResult(e, p.tag);
                try p.sink.get.deliver(r);
                catch (Exception) {}
            }
        }
    }

    /// The 2xx response of a submitted request; throws `NetworkException`
    /// or `ApiException` (as the blocking methods do) otherwise. Does not
    /// touch the backpressure state: a caller that retries reports only
    /// the final outcome, through `recordOutcome`.
    HttpResponse checked(const HttpResult result)
    {
        auto res = result.get;
        if (res.status < 200 || res.status >= 300) throw new ApiException(res.status, res.body_);
        return res;
    }

    /// Feed the final outcome of a submitted request to the backpressure
    /// state, as the blocking methods do after their retries: `failure` is
    /// the error the caller gave up on, or null for a success.
    /// `confirmed2xx` is false for a logical success without a 2xx answer
    /// (a job command done on retry after a 404 / fenced 409): that is
    /// healthy for backpressure but is no proof the credentials work, so it
    /// leaves the auth window alone.
    void recordOutcome(Exception failure)
    {
        recordOutcome(failure, true);
    }

    /// ditto
    void recordOutcome(Exception failure, bool confirmed2xx)
    {
        recordOutcome(failure, confirmed2xx, SignalClass.activation);
    }

    /// ditto. `class_` says who hears about the outcome (`routeOf`): only
    /// `activation` feeds the gate; job commands are `exempt`.
    void recordOutcome(Exception failure, bool confirmed2xx, SignalClass class_)
    {
        if (failure is null && confirmed2xx) authStep(AuthEvent.requestOk);
        _bp.recordOutcome(class_, signalStatus(failure));
    }

    /// Step the client-wide auth backoff (activate.auth-backoff, machine
    /// `auth`) at `clock.nowMs`: job workers report a 401/403 on
    /// activation as `rejected` and ask `probe` before activating; any
    /// successful request clears it for every worker of this client.
    AuthOutput authStep(AuthEvent event)
    {
        // The clock is read under the lock, so timestamps follow the order
        // of the state transitions (a stale, earlier sample would look like
        // a clock wrap and admit an extra probe).
        return _authLock.run({ return _authBackoff.step(event, _clock.nowMs); });
    }

    /// Whether the client-wide auth window lets a request out now (no
    /// state change): workers use it to notice a recovery early.
    bool authWindowOpen()
    {
        return _authLock.run({ return _authBackoff.windowOpen(_clock.nowMs); });
    }

    /// A snapshot of the ordinary transport pool (transport.pool-overflow):
    /// cap, connections, calls in flight, open connections and reconnects.
    TransportPoolState poolState() { return _pool.snapshot; }

    /// A snapshot of the long-poll transport pool (job activation,
    /// `awaitCompletion`; `CAMUNDA_SDK_HTTP_MAX_LONG_POLLS`).
    TransportPoolState longPollPoolState() { return _longPool.snapshot; }

    /// A snapshot of the pool of creations that await completion (its own
    /// `CAMUNDA_SDK_HTTP_MAX_LONG_POLLS` slots, apart from job activation).
    TransportPoolState awaitCompletionPoolState() { return _awaitPool.snapshot; }

    /// The pool that admits `req`: job activations and awaited creations
    /// each have a long-poll pool, everything else the ordinary one.
    private AdmissionPool poolFor(const ref HttpRequest req)
    {
        if (!req.longPoll) return _pool;
        return isActivationUrl(req.url) ? _longPool : _awaitPool;
    }

    /// Deliver, now and on this thread, every call queued for a pool slot
    /// whose cancellation reports cancelled (as not sent), instead of at
    /// the reaper's next poll. A job worker calls it at its shutdown
    /// deadline, so a command still queued counts as not applied.
    void sweepCancelled()
    {
        // Requests still waiting for their auth headers (queued, or the one
        // blocked on a token fetch) are ended here as never sent; their
        // results go through the pool's reaper like every other terminal
        // result, and the pool sweeps below wait for that delivery.
        Prepared[] waiting = _prepLock.run({ return _awaitingAuth.dup; });
        foreach (ref p; waiting)
        {
            auto c = p.cancel.get.get;
            if (c is null) continue;
            bool cancelled;
            try cancelled = c.retryCancelled();
            catch (Exception) cancelled = true;
            if (!cancelled || !settle(p)) continue;
            HttpResult r;
            r.tag = p.tag;
            r.notSent = true;
            r.error = "not sent: the call was cancelled while waiting for its auth headers";
            (!p.longPoll ? _pool : isJobActivation(p.method, p.path) ? _longPool : _awaitPool).post(p.sink, p.tag, r);
        }
        // A request claimed for dispatch is between the two: wait (briefly,
        // bounded, like the pools' hand-over wait) until it is in its pool,
        // so the pool sweeps below reach it and it gets exactly one result.
        import camunda.safeio : monoNowMs, sleepMs;
        const until = monoNowMs + 1_000;
        while (_prepLock.run({ return _dispatching; }) > 0 && monoNowMs < until) sleepMs(1);
        _pool.sweepCancelled();
        _longPool.sweepCancelled();
        _awaitPool.sweepCancelled();
    }

    /// Send `req` through its pool (see `AdmissionPool.perform`): long
    /// polls through their own, everything else through the ordinary one.
    /// The slot is released in the engine's completion sink.
    private HttpResponse admitted(ref HttpRequest req, RetryCancellation cancel)
    {
        auto r = poolFor(req).perform(req, cancel);
        return r.get;
    }

    private HttpResponse send(ref HttpRequest req, RetryCancellation cancel = null)
    {
        auto res = admitted(req, cancel);
        if (res.status >= 200 && res.status < 300)
        {
            authStep(AuthEvent.requestOk);
            return res;
        }
        throw new ApiException(res.status, res.body_);
    }
}

/// A `submitJson` request waiting for its auth headers.
/// The result delivered for a request whose auth headers could not be
/// obtained (`e` thrown while getting them).
// Per thread (module-level variables are thread-local in D): the transport
// whose preparation thread this is (see `Transport.close`).
private Object prepOf;

private HttpResult authFailureResult(Exception e, long tag)
{
    HttpResult r;
    r.tag = tag;
        r.error = e.msg;
        r.authError = (cast(AuthException) e) !is null;
        r.authClosing = r.authError && (cast(AuthException) e).closing;
        if (auto ae = cast(AuthException) e) { r.authOutage = ae.outage; r.authMalformed = ae.malformed; }
        r.abandoned = (cast(RequestAbandonedException) e) !is null;
        r.configError = !r.authError && !r.abandoned && !isRetryable(e);
    return r;
}

/// Reads the OAuth headers again for a call admitted after waiting for a
/// pool slot (see `AdmissionAuth`). Thread-safe: `Authentication` is.
private final class OAuthAdmission : AdmissionAuth
{
    private Authentication auth;
    this(Authentication auth) { this.auth = auth; }

    override bool admittedHeaders(out string[string] h, bool mayFetch)
    {
        if (auth.tryHeaders(h)) return true;
        if (!mayFetch) return false;
        h = auth.headers();
        return true;
    }

    override HttpResult authFailure(Exception e, long tag) { return authFailureResult(e, tag); }
}

private struct Prepared
{
    string method, path, jsonBody;
    ThreadSafe!HttpSink sink;
    long tag;
    bool longPoll;
    long timeoutMs;
    long sendBeforeMs = long.max; // on the transport clock; see `applySendBefore`
    ThreadSafe!CancelRef cancel;
    bool bestEffortDeadline; // see `WireRequest.sendBeforeBestEffort`
}

/// A `RetryCancellation` (an interface) as a class `ThreadSafe` can hold.
private final class CancelRef
{
    private RetryCancellation c;
    /// Set once the request is dispatched or ended (under the transport's
    /// `_prepLock`, see `Transport.settle`).
    private bool ended;
    this(RetryCancellation c) { this.c = c; }
    RetryCancellation get() { return c; }
}

/// `POST /jobs/activation` (with or without a leading slash or query): a
/// long poll that may wait on the server for its whole request timeout.
bool isJobActivation(string method, string path) pure nothrow @nogc
{
    import std.algorithm.searching : findSplitBefore;
    if (method != "POST") return false;
    auto p = path.findSplitBefore("?")[0];
    if (p.length && p[0] == '/') p = p[1 .. $];
    return p == "jobs/activation";
}

/// Whether a request must go on the wire at most once (`HttpRequest.singleSend`).
/// Job commands only: a hidden re-send is not counted by their retry
/// budget (#176). Job activations are not stopped (#195): libcurl re-sends a
/// request only when a reused connection closed before any answer, which is
/// also what an idle keep-alive connection the server closes just as the
/// worker reuses it looks like. Stopping that re-send turned the race into a
/// transport error the server never caused, and the poll loop backed off for
/// a whole error window. The re-send goes on a new connection and libcurl
/// makes it at most once, so a server that really drops the activation still
/// fails it with a network error and the worker backs off (#177).
bool needsSingleSend(string method, string path) pure nothrow @nogc
{
    return isJobCommand(method, path) || isNonIdempotentCall(method, path);
}

unittest
{
    assert(!needsSingleSend("POST", "/jobs/activation"));
    assert(!needsSingleSend("POST", "jobs/activation?x=1"));
    assert(needsSingleSend("POST", "/jobs/1/completion"));
    assert(needsSingleSend("POST", "/jobs/1/failure"));
    assert(!needsSingleSend("POST", "/process-instances/search"));
    assert(!needsSingleSend("GET", "/topology"));
    // Activations still reuse connections (no handshake per poll).
    assert(!needsFreshConnection("POST", "/jobs/activation", false));
}

/// The new job timeout an `updateJob` request asks for; 0 for any other.
private long jobTimeoutUpdate(string method, string path, JSONValue body_)
{
    import std.algorithm.searching : canFind, findSplit, startsWith;
    if (method != "PATCH") return 0;
    auto p = path.findSplit("?")[0];
    if (p.startsWith("/")) p = p[1 .. $];
    if (!p.startsWith("jobs/") || p["jobs/".length .. $].canFind('/')) return 0;
    if (body_.type != JSONType.object) return 0;
    auto c = "changeset" in body_.objectNoRef;
    if (c is null || c.type != JSONType.object) return 0;
    auto t = "timeout" in c.objectNoRef;
    if (t is null || t.type != JSONType.integer || t.integer <= 0) return 0;
    return t.integer;
}

unittest
{
    auto b = parseJSON(`{"changeset":{"timeout":5000}}`);
    assert(jobTimeoutUpdate("PATCH", "/jobs/1", b) == 5000);
    assert(jobTimeoutUpdate("PATCH", "/jobs/1/x", b) == 0);
    assert(jobTimeoutUpdate("POST", "/jobs/1", b) == 0);
    assert(jobTimeoutUpdate("PATCH", "/jobs/1", parseJSON(`{"changeset":{"timeout":null}}`)) == 0);
}

/// What a job registered with `Transport.registerJobLease` is held under.
struct JobLease
{
    /// The job lease token (`ActivatedJobResult.jobLeaseToken`); empty when
    /// the job was activated without `withLease`.
    string token;
    /// The job's deadline on the client's `Clock.nowMs`; `long.max` when
    /// unknown. It bounds retries, so it must never be later than the
    /// engine's; it may be earlier (see `expiresAtMs`).
    long deadlineMs = long.max;
    /// Whether `commandRetry` applies; when false the client's
    /// `jobCommandRetry` does.
    bool hasCommandRetry;
    /// The job-command retry settings of the worker that registered the
    /// lease (they take precedence over the client's for this job).
    JobCommandRetryConfig commandRetry;
    /// Set by `registerJobLease`: identifies this activation's lease.
    ulong id;
    /// Whether the job may still be settled (see
    /// `Transport.maySettleJobLease`).
    LeaseState state = LeaseState.held;
    /// When set, told about each command sent through the client for this
    /// lease that is treated as done on a retry (404, or 409 when fenced):
    /// a job worker's `doneOnRetry` statistic.
    JobCommandStats stats;
    /// When set, asked before each retry of a command sent for this lease
    /// (and checked after the backoff sleep): once it reports cancelled, no
    /// further attempt is sent and the last failure is rethrown. A job
    /// worker cancels at its shutdown deadline (#94).
    RetryCancellation cancel;
    /// When the lease runs out, on the client's `Clock.nowMs`: the best
    /// estimate of the engine's deadline, where `deadlineMs` is a bound
    /// that may be much earlier (a long poll that waited before it got the
    /// job). `long.max`: `deadlineMs` applies.
    long expiresAtMs = long.max;

    /// When the lease runs out: `expiresAtMs`, or `deadlineMs` without one.
    long expiryMs() const pure nothrow @nogc
    {
        return expiresAtMs != long.max ? expiresAtMs : deadlineMs;
    }
}

/// When a request went out, on the caller's clock: its send time
/// (`sentAtMono`, `monoNowMs`; 0 when the backend does not report it)
/// carried over to the clock by its age, never before `notBeforeMs` (when
/// the caller handed it over) nor after now. Falls back to `notBeforeMs`.
long sendClockMs(long notBeforeMs, long nowMs, long nowMono, long sentAtMono) pure nothrow @nogc
{
    if (sentAtMono <= 0 || sentAtMono > nowMono) return notBeforeMs;
    const age = nowMono - sentAtMono;
    const t = age > nowMs - notBeforeMs ? notBeforeMs : nowMs - age;
    return t > nowMs ? nowMs : t;
}

// The retry cancellation of the run the current thread handles jobs for.
private RetryCancellation tlsRetryCancellation;

/// Set (or clear, with `null`) the retry cancellation for job commands sent
/// from the current thread: it takes precedence over the lease's hook, so a
/// handler's command stops at its own run's shutdown deadline even when
/// overlapping activations make the lease lookup ambiguous (#94).
void setThreadRetryCancellation(RetryCancellation cancel)
{
    tlsRetryCancellation = cancel;
}

// The per-call `retryUnknownOutcome` override on the current thread:
// -1 unset, 0 off, 1 on (see `withRetryUnknownOutcome`).
private int tlsRetryUnknownOutcome = -1;

/// Run `op` with `retryUnknownOutcome` set to `on` for the non-idempotent
/// calls it makes on the current thread (#168). The override wins over the
/// client setting and `CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME`; nested calls
/// restore the outer value.
T withRetryUnknownOutcome(T)(bool on, scope T delegate() @safe op)
{
    const saved = tlsRetryUnknownOutcome;
    tlsRetryUnknownOutcome = on ? 1 : 0;
    scope (exit) tlsRetryUnknownOutcome = saved;
    return op();
}

/// The `retryUnknownOutcome` in force on this thread: the per-call override
/// when one is set, else `configured`.
bool effectiveRetryUnknownOutcome(bool configured) nothrow @nogc
{
    return tlsRetryUnknownOutcome < 0 ? configured : tlsRetryUnknownOutcome == 1;
}

// The per-call `retryInitiationBackpressure` override on the current
// thread: -1 unset, 0 off, 1 on (see `withRetryInitiationBackpressure`).
private int tlsRetryInitiationBackpressure = -1;

/// Run `op` with `retryInitiationBackpressure` set to `on` for the
/// initiating calls it makes on the current thread (#171). The override
/// wins over the client setting and
/// `CAMUNDA_SDK_INITIATION_RETRY_BACKPRESSURE`; nested calls restore the
/// outer value.
T withRetryInitiationBackpressure(T)(bool on, scope T delegate() @safe op)
{
    const saved = tlsRetryInitiationBackpressure;
    tlsRetryInitiationBackpressure = on ? 1 : 0;
    scope (exit) tlsRetryInitiationBackpressure = saved;
    return op();
}

/// The `retryInitiationBackpressure` in force on this thread: the per-call
/// override when one is set, else `configured`.
bool effectiveRetryInitiationBackpressure(bool configured) nothrow @nogc
{
    return tlsRetryInitiationBackpressure < 0 ? configured : tlsRetryInitiationBackpressure == 1;
}

/// Whether `method path` is an initiating call (#171): `POST
/// /process-instances`, `/deployments`, `/messages/publication` or
/// `/signals/broadcast`. On 429 / 503 it fails fast with
/// `BackpressureException` unless `retryInitiationBackpressure` is on.
bool isInitiatingCall(string method, string path) pure nothrow @nogc
{
    import std.algorithm.searching : findSplitBefore;
    if (method != "POST") return false;
    auto p = path.findSplitBefore("?")[0];
    if (p.length && p[0] == '/') p = p[1 .. $];
    return p == "process-instances" || p == "deployments" || p == "messages/publication"
        || p == "signals/broadcast";
}

unittest
{
    foreach (p; ["/process-instances", "deployments", "/messages/publication", "/signals/broadcast?x"])
        assert(isInitiatingCall("POST", p));
    assert(!isInitiatingCall("GET", "/deployments"));
    assert(!isInitiatingCall("POST", "/messages/correlation"));
    assert(!isInitiatingCall("POST", "/process-instances/search"));
    assert(!effectiveRetryInitiationBackpressure(false));
    withRetryInitiationBackpressure!int(true, () @safe {
        assert(effectiveRetryInitiationBackpressure(false));
        withRetryInitiationBackpressure!int(false, () @safe {
            assert(!effectiveRetryInitiationBackpressure(true));
            return 0;
        });
        assert(effectiveRetryInitiationBackpressure(false));
        return 0;
    });
    assert(!effectiveRetryInitiationBackpressure(false));
}

/// Whether `method path` is a non-idempotent call that must not be resent
/// after an unknown outcome by default (#168): `POST /process-instances`.
bool isNonIdempotentCall(string method, string path) pure nothrow @nogc
{
    import std.algorithm.searching : findSplitBefore;
    if (method != "POST") return false;
    auto p = path.findSplitBefore("?")[0];
    if (p.length && p[0] == '/') p = p[1 .. $];
    return p == "process-instances";
}

unittest
{
    assert(isNonIdempotentCall("POST", "/process-instances"));
    assert(isNonIdempotentCall("POST", "process-instances?x=1"));
    assert(!isNonIdempotentCall("POST", "/process-instances/search"));
    assert(!isNonIdempotentCall("GET", "/process-instances"));
    assert(!effectiveRetryUnknownOutcome(false) && effectiveRetryUnknownOutcome(true));
    withRetryUnknownOutcome!int(true, () @safe {
        assert(effectiveRetryUnknownOutcome(false));
        withRetryUnknownOutcome!int(false, () @safe { assert(!effectiveRetryUnknownOutcome(true)); return 0; });
        assert(effectiveRetryUnknownOutcome(false));
        return 0;
    });
    assert(!effectiveRetryUnknownOutcome(false));
}

/// A cancellation hook for retry loops (see `JobLease.cancel` and
/// `withRetry`). Called from any thread: implementations must be
/// thread-safe.
interface RetryCancellation
{
    /// Whether no further retry may be sent.
    bool retryCancelled();
}

/// Receives job-command outcomes of a registered lease (see
/// `JobLease.stats`). Called from any thread: implementations must be
/// thread-safe.
interface JobCommandStats
{
    /// A command was treated as done on a retry (404, or 409 when fenced).
    void countDoneOnRetry();
}

/// Whether a request must go on a new connection (#84): an unfenced
/// `failJob` / `throwError`. After an unknown outcome it must not be sent
/// again, and libcurl re-sends a request whose reused connection closed
/// before any answer. `completeJob` and fenced commands may be retried, so
/// they keep reusing connections: forcing a new connection per completion
/// would lift the worker's connection bound (#54). A hidden re-send of any
/// job command is stopped by `HttpRequest.singleSend` instead, so it never
/// goes out more often than the retry budget allows (#176).
bool needsFreshConnection(string method, string path, bool fenced)
{
    // A reused connection lets the HTTP library silently resend a POST when
    // the connection closes without a response: never for
    // createProcessInstance (#168). With libcurl, `singleSend` stops that
    // re-send and the call keeps reusing pooled connections (#199,
    // transport.reuse); WinHTTP has no such hook, so it takes a new one.
    version (Windows) if (isNonIdempotentCall(method, path)) return true;
    return !fenced && isJobCommand(method, path) && jobCommandKind(path) != JobCommandKind.complete;
}

unittest
{
    assert(needsFreshConnection("POST", "/jobs/1/failure", false));
    assert(needsFreshConnection("POST", "/jobs/1/error", false));
    assert(!needsFreshConnection("POST", "/jobs/1/failure", true));
    assert(!needsFreshConnection("POST", "/jobs/1/completion", false));
    assert(!needsFreshConnection("POST", "/jobs/activation", false));
    // createProcessInstance reuses connections; its hidden re-send is
    // stopped by `singleSend` instead (#199). WinHTTP has no such hook.
    version (Windows) assert(needsFreshConnection("POST", "/process-instances", false));
    else assert(!needsFreshConnection("POST", "/process-instances", false));
    assert(needsSingleSend("POST", "/process-instances"));
    assert(!needsFreshConnection("POST", "/process-instances/search", false));
    assert(jsonHasLeaseToken(`{"jobLeaseToken":"t"}`));
    assert(!jsonHasLeaseToken(`{"jobLeaseToken":""}`) && !jsonHasLeaseToken("") && !jsonHasLeaseToken("{nope"));
}

/// `hasLeaseToken` of a JSON text; false when it is not JSON.
bool jsonHasLeaseToken(string jsonBody)
{
    if (!jsonBody.length) return false;
    try return hasLeaseToken(parseJSON(jsonBody));
    catch (Exception) return false;
}

/// Whether a job command body carries a non-empty `jobLeaseToken`.
bool hasLeaseToken(const JSONValue body_)
{
    if (body_.type != JSONType.object) return false;
    if (auto p = "jobLeaseToken" in body_.objectNoRef)
        return p.type == JSONType.string && p.str.length > 0;
    return false;
}

/// `isLongWait` for a raw body: only a JSON body can await completion.
bool isRawLongWait(string method, string path, string contentType, const(ubyte)[] rawBody)
{
    return isJsonContentType(contentType) && isLongWait(method, path, cast(string) rawBody.idup);
}

unittest
{
    // Raw creates that await completion go to the long-poll pool too, so
    // they cannot fill the ordinary pool their job completions need.
    const body_ = cast(const(ubyte)[]) `{"processDefinitionId":"p","awaitCompletion":true}`;
    assert(isRawLongWait("POST", "/process-instances", "application/json", body_));
    assert(isRawLongWait("POST", "/process-instances", "application/json; charset=utf-8", body_));
    assert(!isRawLongWait("POST", "/process-instances", "multipart/form-data; boundary=x", body_));
    assert(!isRawLongWait("POST", "/process-instances", "application/json",
        cast(const(ubyte)[]) `{"awaitCompletion":false}`));
    assert(isRawLongWait("POST", "/jobs/activation", "application/json", cast(const(ubyte)[]) `{}`));
    assert(isRawLongWait("POST", "/process-instances", "application/json",
        cast(const(ubyte)[]) `{"await\u0043ompletion":true}`));
}

/// The content type the backends send `req` with: an explicit
/// `Content-Type` header (any case) wins, then `req.contentType`, then
/// JSON (both backends default a body without one to `application/json`).
string effectiveContentType(const ref HttpRequest req)
{
    import std.uni : sicmp;
    foreach (k, v; req.headers)
        if (sicmp(k, "content-type") == 0) return v;
    return req.contentType.length ? req.contentType : "application/json";
}

unittest
{
    // Review: classify a raw body with the content type actually sent.
    HttpRequest r;
    assert(effectiveContentType(r) == "application/json");
    r.contentType = "multipart/form-data; boundary=x";
    assert(effectiveContentType(r) == "multipart/form-data; boundary=x");
    r.headers["CONTENT-TYPE"] = "application/json";
    assert(effectiveContentType(r) == "application/json");
    r.contentType = null;
    r.headers = null;
    r.headers["content-type"] = "text/plain";
    assert(effectiveContentType(r) == "text/plain");
}

/// Whether `contentType` is JSON (`application/json`, any parameters).
bool isJsonContentType(string contentType)
{
    import std.string : indexOf, strip, toLower;
    auto i = contentType.indexOf(';');
    auto media = (i < 0 ? contentType : contentType[0 .. i]).strip.toLower;
    return media == "application/json";
}

unittest
{
    assert(isJsonContentType("application/json"));
    assert(isJsonContentType("Application/JSON; charset=utf-8"));
    assert(!isJsonContentType("multipart/form-data; boundary=x"));
    assert(!isJsonContentType(""));
}

/// A raw job-command body with the activation's `token` added, as
/// `withJobLeaseToken` does for JSON bodies: only a JSON object body
/// without its own token changes. `fenced` is set when the sent body
/// carries a token.
const(ubyte)[] rawWithJobLeaseToken(string contentType, const(ubyte)[] rawBody, string token,
    out bool fenced)
{
    if (!isJsonContentType(contentType)) return rawBody;
    try
    {
        auto parsed = rawBody.length ? parseJSON(cast(const(char)[]) rawBody) : JSONValue.init;
        if (hasLeaseToken(parsed)) { fenced = true; return rawBody; }
        auto withToken = withJobLeaseToken(parsed, token);
        if (!hasLeaseToken(withToken)) return rawBody;
        fenced = true;
        return cast(const(ubyte)[]) withToken.toString;
    }
    catch (Exception) return rawBody; // not JSON: sent as given
}

// #84: requestRaw adds the lease token to JSON job commands like
// requestJson does, and keeps an explicit one.
unittest
{
    bool fenced;
    auto b = rawWithJobLeaseToken("application/json", cast(const(ubyte)[]) `{"variables":{}}`, "tok", fenced);
    assert(fenced && parseJSON(cast(const(char)[]) b)["jobLeaseToken"].str == "tok");
    b = rawWithJobLeaseToken("application/json; charset=utf-8", null, "tok", fenced);
    assert(fenced && parseJSON(cast(const(char)[]) b)["jobLeaseToken"].str == "tok");
    const own = cast(const(ubyte)[]) `{"jobLeaseToken":"mine"}`;
    assert(rawWithJobLeaseToken("application/json", own, "tok", fenced) is own && fenced);
    const plain = cast(const(ubyte)[]) `{}`;
    assert(rawWithJobLeaseToken("application/json", plain, null, fenced) is plain && !fenced);
    assert(rawWithJobLeaseToken("text/plain", plain, "tok", fenced) is plain && !fenced);
    const bad = cast(const(ubyte)[]) `{nope`;
    assert(rawWithJobLeaseToken("application/json", bad, "tok", fenced) is bad && !fenced);
}

/// `body_` with `jobLeaseToken` set to `token`, unless the body sets one
/// already or `token` is empty. Leased jobs reject commands without it.
JSONValue withJobLeaseToken(JSONValue body_, string token)
{
    if (!token.length || hasLeaseToken(body_)) return body_;
    if (body_.type == JSONType.null_) body_ = emptyObject();
    if (body_.type != JSONType.object) return body_;
    JSONValue copy = emptyObject();
    foreach (k, v; body_.objectNoRef) copy[k] = v;
    copy["jobLeaseToken"] = token;
    return copy;
}

unittest
{
    assert(hasLeaseToken(parseJSON(`{"jobLeaseToken":"t"}`)));
    assert(!hasLeaseToken(parseJSON(`{"jobLeaseToken":""}`)));
    assert(!hasLeaseToken(JSONValue.init));
    auto b = parseJSON(`{"variables":{"a":1}}`);
    auto w = withJobLeaseToken(b, "tok");
    assert(w["jobLeaseToken"].str == "tok" && w["variables"]["a"].integer == 1);
    assert("jobLeaseToken" !in b.objectNoRef, "the caller's body was changed");
    assert(withJobLeaseToken(JSONValue.init, "tok")["jobLeaseToken"].str == "tok");
    assert(withJobLeaseToken(parseJSON(`{"jobLeaseToken":"mine"}`), "tok")["jobLeaseToken"].str == "mine");
    assert(withJobLeaseToken(b, null) == b);
}

/// The job key of a job command path (see `isJobCommand`).
string jobCommandKey(string path) pure
{
    import std.algorithm.searching : findSplitBefore;
    import std.string : lastIndexOf;
    import std.uri : decodeComponent;
    auto p = path.findSplitBefore("?")[0];
    if (p.length && p[0] == '/') p = p[1 .. $];
    if (p.length > 5) p = p[5 .. $]; // "jobs/"
    const slash = p.lastIndexOf('/');
    auto key = slash >= 0 ? p[0 .. slash] : p;
    try return decodeComponent(key);
    catch (Exception) return key;
}

/// The command of a job command path (see `isJobCommand`).
JobCommandKind jobCommandKind(string path) pure
{
    import std.algorithm.searching : endsWith, findSplitBefore;
    auto p = path.findSplitBefore("?")[0];
    if (p.endsWith("/failure")) return JobCommandKind.fail;
    if (p.endsWith("/error")) return JobCommandKind.throwError;
    return JobCommandKind.complete;
}

unittest
{
    assert(jobCommandKey("/jobs/123/completion") == "123");
    assert(jobCommandKey("jobs/9/failure?x=1") == "9");
    assert(jobCommandKind("/jobs/1/failure") == JobCommandKind.fail);
    assert(jobCommandKind("/jobs/1/error") == JobCommandKind.throwError);
    assert(jobCommandKind("/jobs/1/completion") == JobCommandKind.complete);
}

/// The one warning (or "") when a blocking job command stops: after
/// exhausted retries, when the rule stops retrying an unknown outcome, when
/// the client closes during a retry after an unknown outcome
/// (`RequestAbandonedException`; #91), or for a first-attempt 404.
/// `unknownBefore`: an earlier attempt's outcome was unknown;
/// `unknownSeen`: including this attempt.
string jobCommandStopWarning(string key, JobCommandKind kind, uint attempt, Exception e,
    bool retry, bool unknownBefore, bool unknownSeen)
{
    const closing = closingReason(e);
    if (retry) return retriesExhaustedMessage(key, kind, attempt);
    if (closing !is null)
        return unknownBefore ? unknownOutcomeMessage(key, kind, attempt, closing) : null;
    if (unknownSeen) return unknownOutcomeMessage(key, kind, attempt);
    if (isFirstAttemptNotFound(e, attempt)) return jobNotFoundMessage(key, kind);
    if (isDefiniteJobCommandFailure(e)) return definiteFailureMessage(key, kind, e);
    return null;
}

unittest
{
    import std.algorithm.searching : canFind;
    import camunda.errors : RequestAbandonedException;
    auto closed = new RequestAbandonedException("closed");
    // #91: the client closes during the retry after a 504: warn.
    auto w = jobCommandStopWarning("1", JobCommandKind.complete, 2, closed, false, true, true);
    assert(w.canFind("outcome unknown") && w.canFind("the client is closing"), w);
    // A retry refused while queued when the engine closes (#91).
    import camunda.http : engineClosedError;
    w = jobCommandStopWarning("1", JobCommandKind.complete, 2, new CamundaException(engineClosedError),
        false, true, true);
    assert(w.canFind("the client is closing") && !w.canFind("unfenced"), w);
    // A first attempt abandoned by close: no command warning here.
    assert(jobCommandStopWarning("1", JobCommandKind.complete, 1, closed, false, false, true) is null);
}

/// Whether `e` is a 404 on the first attempt: the job was gone before the
/// command was sent (a 404 on a retry is "done on retry" instead).
bool isFirstAttemptNotFound(Exception e, uint attempt)
{
    auto api = cast(ApiException) e;
    return attempt == 1 && api !is null && api.status == 404;
}

/// The warning for a first-attempt 404 of a job command.
string jobNotFoundMessage(string jobKey, JobCommandKind kind)
{
    static immutable names = ["completeJob", "failJob", "throwError"];
    return "job " ~ jobKey ~ ": " ~ names[kind]
        ~ " got 404: job not found (already completed, failed or timed out)";
}

unittest
{
    import std.algorithm.searching : canFind;
    assert(isFirstAttemptNotFound(new ApiException(404, ""), 1));
    assert(!isFirstAttemptNotFound(new ApiException(404, ""), 2));
    assert(!isFirstAttemptNotFound(new ApiException(409, ""), 1));
    assert(!isFirstAttemptNotFound(new Exception("x"), 1));
    assert(jobNotFoundMessage("7", JobCommandKind.fail).canFind("job not found"));
}

// A 408 is an unknown outcome, never a definite failure.
unittest
{
    import camunda.retry : isUnknownOutcome;
    auto e = new ApiException(408, "");
    assert(isUnknownOutcome(e));
    assert(!isDefiniteJobCommandFailure(e));
    foreach (st; [404, 409, 429, 500, 504]) assert(!isDefiniteJobCommandFailure(new ApiException(st, "")));
    foreach (st; [400, 403]) assert(isDefiniteJobCommandFailure(new ApiException(st, "")));
}

/// Whether `e` is a definite job-command failure: a 4xx the engine
/// rejected the command with, other than 404 (job gone), 408 (timeout:
/// outcome unknown), 409 (conflict or stale lease) and 429 (not applied,
/// retried). The command was not
/// applied, and retrying it cannot help.
bool isDefiniteJobCommandFailure(Exception e)
{
    auto api = cast(ApiException) e;
    if (api is null) return false;
    const s = api.status;
    return s >= 400 && s < 500 && s != 404 && s != 408 && s != 409 && s != 429;
}

/// The warning for a definite job-command failure: the job key, the
/// command and the HTTP status (never the response body).
string definiteFailureMessage(string jobKey, JobCommandKind kind, Exception e)
{
    import std.conv : to;
    static immutable names = ["completeJob", "failJob", "throwError"];
    auto api = cast(ApiException) e;
    const status = api is null ? "" : " HTTP " ~ api.status.to!string;
    return "job " ~ jobKey ~ ": " ~ names[kind] ~ " rejected with" ~ status
        ~ " (not applied, not retried); the job will time out and be re-activated";
}

unittest
{
    import std.algorithm.searching : canFind;
    foreach (s; [400, 401, 403, 422])
        assert(isDefiniteJobCommandFailure(new ApiException(s, "")));
    foreach (s; [404, 409, 429, 500, 503, 504])
        assert(!isDefiniteJobCommandFailure(new ApiException(s, "")));
    assert(!isDefiniteJobCommandFailure(new Exception("x")));
    const m = definiteFailureMessage("7", JobCommandKind.fail, new ApiException(400, "secret body"));
    assert(m.canFind("job 7: failJob rejected with HTTP 400"), m);
    assert(!m.canFind("secret"), m);
}

/// Log a job command treated as done on a retry: 404 at debug, 409
/// (stale lease token: superseded) at info.
void logDoneOnRetry(LogLevel configured, string jobKey, JobCommandKind kind, Exception e)
{
    static immutable names = ["completeJob", "failJob", "throwError"];
    const api = cast(ApiException) e;
    if (api !is null && api.status == 409)
        jobCommandLog(configured, LogLevel.info, "job " ~ jobKey ~ ": " ~ names[kind]
            ~ " retry got 409: the job was re-activated (stale lease token); treated as superseded");
    else
        jobCommandLog(configured, LogLevel.debug_, "job " ~ jobKey ~ ": " ~ names[kind]
            ~ " retry got 404: the first attempt landed or the job is gone; treated as done");
}

// The job commands that failed recently on this thread (thread-local), so
// a job worker can tell a handler's own failure from an SDK job command's,
// even when the handler caught one and a later one failed too. Bounded.
private struct JobCommandFailure
{
    Exception error;
    string jobKey;
    bool unknown;
}
private JobCommandFailure[] recentJobCommandFailures;
private enum maxRecentJobCommandFailures = 32;

package void noteJobCommandFailure(Exception e, string jobKey, bool unknown)
{
    if (recentJobCommandFailures.length >= maxRecentJobCommandFailures)
        recentJobCommandFailures = recentJobCommandFailures[1 .. $].dup;
    recentJobCommandFailures ~= JobCommandFailure(e, jobKey, unknown);
}

private const(JobCommandFailure)* findJobCommandFailure(const Exception e, string jobKey)
{
    if (e is null) return null;
    foreach_reverse (ref f; recentJobCommandFailures)
        if (f.error is e && f.jobKey == jobKey) return &f;
    return null;
}

/// Whether `e` was thrown, on this thread, by a job command
/// (complete / fail / throw error) this client sent for `jobKey`. A job
/// worker never turns such an error into `failJob` for that job.
bool isJobCommandFailureFor(const Exception e, string jobKey)
{
    return findJobCommandFailure(e, jobKey) !is null;
}

/// Whether `e` is such a job command failure (see `isJobCommandFailureFor`)
/// whose outcome is unknown: some attempt may have been applied.
bool isUnknownJobCommandFailureFor(const Exception e, string jobKey)
{
    auto f = findJobCommandFailure(e, jobKey);
    return f !is null && f.unknown;
}

// The job key of this thread's last job command that ended done on retry
// (a 404, or fenced 409, after an earlier attempt): superseded, not applied.
private string lastDoneOnRetryJobKey;

/// Whether this thread's last job command for `jobKey` ended done on
/// retry (it was superseded, not applied by this call). Clears the record.
bool takeJobCommandDoneOnRetry(string jobKey)
{
    const hit = lastDoneOnRetryJobKey !is null && lastDoneOnRetryJobKey == jobKey;
    lastDoneOnRetryJobKey = null;
    return hit;
}

/// Forget this thread's recorded job command failures (a job worker calls
/// it before each job, so the record never outlives a handler).
void clearJobCommandFailures()
{
    recentJobCommandFailures = null;
    lastDoneOnRetryJobKey = null;
}

/// A job command (`POST /jobs/{key}/completion|failure|error`). Job
/// commands are not idempotent, so they retry only when the command was
/// not applied (see `isJobCommandRetryable`).
bool isJobCommand(string method, string path) pure nothrow @nogc
{
    import std.algorithm.searching : findSplitBefore, endsWith, startsWith, canFind;
    if (method != "POST") return false;
    auto p = path.findSplitBefore("?")[0];
    if (p.length && p[0] == '/') p = p[1 .. $];
    if (!p.startsWith("jobs/")) return false;
    p = p["jobs/".length .. $];
    foreach (suffix; ["/completion", "/failure", "/error"])
        if (p.endsWith(suffix))
        {
            auto key = p[0 .. $ - suffix.length];
            return key.length > 0 && !key.canFind("/");
        }
    return false;
}

unittest
{
    assert(isJobCommand("POST", "/jobs/123/completion"));
    assert(isJobCommand("POST", "jobs/123/failure"));
    assert(isJobCommand("POST", "/jobs/123/error"));
    assert(!isJobCommand("GET", "/jobs/123/completion"));
    assert(!isJobCommand("POST", "/jobs/activation"));
    assert(!isJobCommand("POST", "/jobs/a/b/completion"));
}

/// A request that may wait on the server for its whole timeout, so it
/// runs outside the connection limit and never holds a slot a job
/// completion needs: a job activation (long poll), or a process-instance
/// creation with `awaitCompletion`, which waits for jobs this same client
/// may have to complete.
bool isLongWait(string method, string path, string jsonBody)
{
    if (isJobActivation(method, path)) return true;
    if (method != "POST") return false;
    import std.algorithm.searching : findSplitBefore;
    auto p = path.findSplitBefore("?")[0];
    if (p.length && p[0] == '/') p = p[1 .. $];
    // No substring pre-filter: JSON may spell the key with escapes
    // (`"await\u0043ompletion"`), so only the parsed object decides.
    if (p != "process-instances") return false;
    try
    {
        auto v = parseJSON(jsonBody);
        if (v.type != JSONType.object) return false;
        if (auto a = "awaitCompletion" in v) return a.type == JSONType.true_;
    }
    catch (Exception) {}
    return false;
}

/// An empty JSON object is a present body (`{}`), not an absent one.
/// `JSONValue.init` / `null` still means "no body". See #1.
bool shouldSendJsonBody(string method, const JSONValue body_)
{
    if (method == "GET") return false;
    return body_.type != JSONType.null_;
}

/// Merge `over` onto `base`, matching header names case-insensitively: when
/// both carry the same name under different cases, the `over` entry replaces
/// the `base` entry (keeping the `over` spelling) instead of adding a
/// duplicate line. Both sides are first normalized to one entry per
/// case-insensitive name (deterministic: the lexicographically last
/// spelling wins a same-source collision), so case variants in `base` can
/// never survive to outrank an `over` entry later.
/// (camunda/orchestration-cluster-api-dlang#11)
string[string] mergeHeadersCaseInsensitive(const string[string] base, const string[string] over)
{
    import std.string : toLower;
    string[string] merged = dedupeHeadersCaseInsensitive(base);
    foreach (name, value; dedupeHeadersCaseInsensitive(over))
    {
        string[] stale;
        foreach (k; merged.keys)
        {
            if (k.toLower == name.toLower) stale ~= k;
        }
        foreach (k; stale) merged.remove(k);
        merged[name] = value;
    }
    return merged;
}

/// One entry per case-insensitive header name. An associative array can hold
/// `"Authorization"` and `"AUTHORIZATION"` at once; on a collision the
/// lexicographically last spelling wins, deterministically (keys are sorted
/// first, so the result never depends on iteration order).
private string[string] dedupeHeadersCaseInsensitive(const string[string] headers)
{
    import std.algorithm.sorting : sort;
    import std.string : toLower;
    string[string] result;
    string[] spellings = headers.keys;
    spellings.sort;
    string[string] byLower;
    foreach (name; spellings)
    {
        auto lower = name.toLower;
        if (auto existing = lower in byLower)
        {
            result.remove(*existing);
            result[name] = headers[name];
            *existing = name;
        }
        else
        {
            result[name] = headers[name];
            byLower[lower] = name;
        }
    }
    return result;
}

/// True when `headers` already carries `loweredName` under some case.
/// `loweredName` must already be lowercase.
bool hasHeaderNamed(const string[string] headers, string loweredName)
{
    import std.string : toLower;
    foreach (k; headers.keys)
    {
        if (k.toLower == loweredName) return true;
    }
    return false;
}

/// RFC 9110 field syntax: a nonempty token name, and a value without control
/// characters other than horizontal tab. Both custom-header sources
/// (`CAMUNDA_DEFAULT_HEADERS` and `CamundaOptions.withHeader`) go through
/// here before anything reaches the wire, so a `\r\n` in a value can never
/// inject an extra header line. The error names the header but never the
/// value — it may be a secret.
void validateHeader(string name, string value, string source = "custom header")
{
    import camunda.errors : ConfigException;
    if (!name.length)
        throw new ConfigException(source ~ " has an empty name");
    foreach (c; name)
    {
        const isTchar = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
            || (c >= '0' && c <= '9')
            || c == '!' || c == '#' || c == '$' || c == '%' || c == '&'
            || c == '\'' || c == '*' || c == '+' || c == '-' || c == '.'
            || c == '^' || c == '_' || c == '`' || c == '|' || c == '~';
        if (!isTchar)
            throw new ConfigException(
                source ~ " name '" ~ name ~ "' is not a valid HTTP field name");
    }
    foreach (c; value)
    {
        const ok = c == '\t' || c == ' ' || (c >= '!' && c <= '~') || c >= 0x80;
        if (!ok)
            throw new ConfigException(
                source ~ " '" ~ name ~ "' has a control character in its value");
    }
}

unittest
{
    import camunda.errors : ConfigException;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.string : representation;

    // Valid names and values pass.
    validateHeader("X-Api-Key", "secret");
    validateHeader("Authorization", "Bearer tok");
    validateHeader("X", "");
    validateHeader("X-Weird_`~", "v");
    validateHeader("X-Tab", "a\tb");
    validateHeader("X-Obs", "caf\u00e9");

    // Injection and malformed names are rejected, naming the header but
    // never the value.
    foreach (name; ["", "Bad Name", "Bad:Name", "Bad\rName", "Bad\nName",
        "Bad\"Name", "(Bad)", "Bad@Name", "Bad/Name"])
    {
        try
        {
            validateHeader(name, "v");
            assert(false, "expected ConfigException for name '" ~ name ~ "'");
        }
        catch (ConfigException) {}
    }
    foreach (value; ["a\rb", "a\nb", "a\r\nInjected: yes", "a\0b", "a\x7fb"])
    {
        try
        {
            validateHeader("X-Api-Key", value);
            assert(false, "expected ConfigException for value " ~ value.representation.to!string);
        }
        catch (ConfigException e)
        {
            assert(e.msg.canFind("X-Api-Key"), e.msg);
            // The value may be a secret: it must never appear in the error.
            assert(!e.msg.canFind("Injected"), e.msg);
        }
    }

    // withHeader validates too (the programmatic path).
    try
    {
        CamundaOptions.create.withHeader("X-Api-Key", "a\r\nInjected: yes");
        assert(false, "expected ConfigException from withHeader");
    }
    catch (ConfigException e)
    {
        assert(e.msg.canFind("X-Api-Key"), e.msg);
        assert(!e.msg.canFind("Injected"), e.msg);
    }
    try
    {
        CamundaOptions.create.withHeader("Bad Name", "v");
        assert(false, "expected ConfigException from withHeader");
    }
    catch (ConfigException) {}
}

unittest
{
    // Case variants on either side collapse before the merge: an environment
    // value can never survive next to a programmatic override under another
    // case (which would otherwise win the later request merge).
    auto merged = mergeHeadersCaseInsensitive(
        ["Authorization": "Bearer env1", "AUTHORIZATION": "Bearer env2"],
        ["authorization": "Bearer code"]);
    assert(merged.length == 1);
    assert(merged["authorization"] == "Bearer code");
    // Same-source collisions resolve deterministically (lexicographically
    // last spelling wins), regardless of iteration order.
    auto a = dedupeHeadersCaseInsensitive(["X-Key": "1", "x-key": "2"]);
    auto b = dedupeHeadersCaseInsensitive(["x-key": "2", "X-Key": "1"]);
    assert(a == b && a.length == 1);
    assert(a == ["x-key": "2"]);
}

unittest
{
    auto merged = mergeHeadersCaseInsensitive(
        ["Authorization": "Bearer sdk", "Accept": "application/json, */*"],
        ["authorization": "Bearer custom", "X-Api-Key": "k"]);
    assert(merged.length == 3);
    assert(merged["authorization"] == "Bearer custom");
    assert(merged["Accept"] == "application/json, */*");
    assert(merged["X-Api-Key"] == "k");
    // No case-variant duplicates.
    import std.string : toLower;
    int authCount;
    foreach (k; merged.keys) if (k.toLower == "authorization") authCount++;
    assert(authCount == 1);
}

/// The kernel's signal class of `method path`: initiating calls report
/// backpressure to their caller, job commands to nobody, and every other
/// call (job activation included) feeds the client's gate.
SignalClass signalClassOf(string method, string path) pure nothrow @nogc
{
    import std.algorithm.searching : endsWith;
    if (isInitiatingCall(method, path)) return SignalClass.initiation;
    if (isBackpressureExempt(method, path) && !path.endsWith("jobs/activation")) return SignalClass.exempt;
    return SignalClass.activation;
}

unittest
{
    foreach (p; ["/process-instances", "/deployments", "/messages/publication", "/signals/broadcast"])
        assert(signalClassOf("POST", p) == SignalClass.initiation);
    foreach (p; ["/jobs/1/completion", "/jobs/1/failure", "/jobs/1/error"])
        assert(signalClassOf("POST", p) == SignalClass.exempt);
    assert(signalClassOf("PATCH", "/jobs/1") == SignalClass.exempt);
    foreach (p; ["/jobs/activation", "jobs/activation", "/jobs/search", "/messages/correlation"])
        assert(signalClassOf("POST", p) == SignalClass.activation);
    assert(signalClassOf("GET", "/topology") == SignalClass.activation);
}

unittest // initiating calls and job commands never feed or wait on the gate; the limiter counts
{
    import camunda.clock : TestClock;
    import std.exception : collectException;
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withKey("CAMUNDA_SDK_BACKPRESSURE_PROFILE", "BALANCED")
        .withKey("CAMUNDA_SDK_INITIATION_MAX_IN_FLIGHT", "1")
        .withKey("CAMUNDA_SDK_INITIATION_OVERFLOW", "FAIL_FAST")
        .withClock(new TestClock));
    scope (exit) t.close();
    const healthy = t.backpressureState;
    foreach (_; 0 .. 5)
    {
        t.recordOutcome(new ApiException(503, ""), false, SignalClass.exempt);
        t.recordOutcome(new ApiException(429, ""), false, SignalClass.initiation);
    }
    assert(t.backpressureState == healthy);
    auto token = t.admit("POST", "/process-instances");
    assert(!token.counted);
    auto e = collectException!BackpressureException(t.admit("POST", "/deployments"));
    assert(e !is null && e.status == 0);
    // The public entry point refuses it too, before anything is sent.
    auto pub = collectException!BackpressureException(
        t.requestVoid("POST", "/signals/broadcast", JSONValue.emptyObject, null));
    assert(pub !is null && pub.status == 0 && pub.attempts == 0);
    t.leave(SignalClass.initiation, token);
    t.admit("POST", "/deployments");
}

/// Whether `method path` bypasses the backpressure gate.
///
/// Job activation and job commands do; initiating operations have a limiter
/// of their own (`InitiationLimiter`). Job activation is bounded by the
/// worker's `maxJobs`, and completing, failing, throwing an error on or
/// updating a job relieves the broker: queuing those behind the gate makes
/// them miss the job timeout, so the job runs twice and the late completion
/// fails with 404 (camunda/orchestration-cluster-api-dlang#49).
bool isBackpressureExempt(string method, string path) pure nothrow @nogc
{
    import std.algorithm.searching : endsWith, startsWith;
    enum prefix = "jobs/";
    // Request methods accept slashless paths (joinUrl adds the slash).
    if (path.startsWith("/")) path = path[1 .. $];
    if (!path.startsWith(prefix)) return false;
    const rest = path[prefix.length .. $];
    if (method == "POST" && rest == "activation") return true;
    // Single-job commands: `/jobs/{jobKey}` and `/jobs/{jobKey}/<command>`.
    size_t slash = rest.length;
    foreach (i, c; rest)
        if (c == '/') { slash = i; break; }
    const key = rest[0 .. slash];
    const digits = (key.length > 0 && key[0] == '-') ? key[1 .. $] : key;
    if (digits.length == 0) return false;
    foreach (c; digits)
        if (c < '0' || c > '9') return false; // `/jobs/search`, `/jobs/batch-update`, …
    const tail = rest[slash .. $];
    if (method == "PATCH" && tail.length == 0) return true;
    if (method != "POST") return false;
    return tail == "/completion" || tail == "/failure" || tail == "/error";
}

unittest
{
    assert(isBackpressureExempt("POST", "/jobs/activation"));
    assert(isBackpressureExempt("POST", "/jobs/2251799813685249/completion"));
    assert(isBackpressureExempt("POST", "/jobs/1/failure"));
    assert(isBackpressureExempt("POST", "/jobs/1/error"));
    assert(isBackpressureExempt("PATCH", "/jobs/1"));
    // Initiating and read operations stay gated.
    assert(!isBackpressureExempt("POST", "/process-instances"));
    assert(!isBackpressureExempt("POST", "/messages/publication"));
    assert(!isBackpressureExempt("POST", "/jobs/search"));
    assert(!isBackpressureExempt("POST", "/jobs/batch-update"));
    assert(!isBackpressureExempt("GET", "/jobs/statistics/global"));
    assert(!isBackpressureExempt("POST", "/jobs//completion"));
    assert(!isBackpressureExempt("GET", "/jobs/1/completion"));
    // Slashless paths and signed keys (JobKey accepts `^-?[0-9]+$`).
    assert(isBackpressureExempt("POST", "jobs/activation"));
    assert(isBackpressureExempt("POST", "jobs/1/completion"));
    assert(isBackpressureExempt("PATCH", "jobs/1"));
    assert(isBackpressureExempt("POST", "/jobs/-1/completion"));
    assert(isBackpressureExempt("POST", "/jobs/-42/failure"));
    assert(isBackpressureExempt("POST", "jobs/-1/error"));
    assert(isBackpressureExempt("PATCH", "/jobs/-1"));
    assert(!isBackpressureExempt("POST", "/jobs/-/completion"));
    assert(!isBackpressureExempt("POST", "/jobs/--1/completion"));
    assert(!isBackpressureExempt("POST", "jobs/search"));
    assert(!isBackpressureExempt("POST", "//jobs/1/completion"));
}

unittest
{
    // #49: with the limiter at its floor and every permit held, job
    // completion is admitted without waiting.
    // Pin BALANCED: under the supported LEGACY profile `recordBackpressure`
    // is observe-only and the limiter never gates, so the fixture must not
    // inherit the developer's CAMUNDA_SDK_BACKPRESSURE_PROFILE.
    import camunda.clock : TestClock;
    auto clock = new TestClock;
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withKey("CAMUNDA_SDK_BACKPRESSURE_PROFILE", "BALANCED")
        .withClock(clock));
    foreach (_; 0 .. 10) t._bp.recordBackpressure();
    const cap = t.backpressureState.permitsMax;
    assert(!t.backpressureState.unlimited);
    foreach (_; 0 .. cap) t._bp.acquire();
    const before = clock.nowMs;
    foreach (path; ["/jobs/1/completion", "/jobs/1/failure", "/jobs/1/error", "/jobs/activation"])
        assert(!t.admit("POST", path).counted);
    assert(!t.admit("PATCH", "/jobs/1").counted);
    assert(clock.nowMs == before, "exempt job command waited on the gate");
    assert(t.backpressureState.permitsCurrent == cap);
    assert(t.backpressureState.waiters == 0);
}

unittest
{
    // Empty on either side is a copy of the other.
    assert(mergeHeadersCaseInsensitive(null, ["A": "1"]) == ["A": "1"]);
    assert(mergeHeadersCaseInsensitive(["A": "1"], null) == ["A": "1"]);
}

unittest
{
    assert(!shouldSendJsonBody("GET", parseJSON("{}")));
    assert(!shouldSendJsonBody("POST", JSONValue.init));
    assert(!shouldSendJsonBody("POST", JSONValue(null)));
    assert(shouldSendJsonBody("POST", parseJSON("{}")));
    assert(shouldSendJsonBody("PUT", parseJSON(`{"a":1}`)));
    assert(shouldSendJsonBody("PATCH", parseJSON("[]")));
    assert(parseJSON("{}").toString == "{}");
}

unittest
{
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://localhost:8080")
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE"));
    assert(t.config.restAddress == "http://localhost:8080/v2");
    assert(t.config.authStrategy == AuthStrategy.none);
    assert(t.userAgent.length > "camunda-orchestration-sdk-d/".length);
    t.userAgent = "d8ctl/1";
    assert(t.userAgent == "d8ctl/1");
}

unittest
{
    // Cluster-admin operations resolve against the bare root (#6).
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://localhost:8080")
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE"));
    assert(joinUrl(t.baseAddress(ServerBase.root), "/cluster/v2/status") == "http://localhost:8080/cluster/v2/status");
    assert(joinUrl(t.baseAddress(), "/topology") == "http://localhost:8080/v2/topology");
}

unittest
{
    // camunda/orchestration-cluster-api-dlang#11: config + programmatic
    // headers merge case-insensitively; the programmatic one wins.
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withKey("CAMUNDA_DEFAULT_HEADERS", `{"X-Api-Key":"from-env","X-Other":"env"}`)
        .withHeader("x-api-key", "from-code"));
    assert(t.headers.length == 2);
    assert(t.headers["x-api-key"] == "from-code");
    assert(t.headers["X-Other"] == "env");
}

unittest
{
    // Direct assignment to the public `headers` map must not bypass
    // validation (header injection via CR/LF).
    import std.algorithm.searching : canFind;
    foreach (bad; [["X-Api-Key", "a\r\nInjected: yes"], ["Bad Name", "v"], ["X", "a\0b"]])
    {
        auto o = CamundaOptions.create.withKey("CAMUNDA_AUTH_STRATEGY", "NONE");
        o.headers[bad[0]] = bad[1];
        try
        {
            new Transport(o);
            assert(false, "expected ConfigException for direct headers assignment");
        }
        catch (ConfigException e)
            assert(!e.msg.canFind("Injected"), e.msg);
    }
}

unittest
{
    // A job activation is a long poll however it is sent: the blocking
    // `activateJobs` must not occupy an ordinary connection slot.
    assert(isJobActivation("POST", "/jobs/activation"));
    assert(isJobActivation("POST", "jobs/activation"));
    assert(isJobActivation("POST", "/jobs/activation?x=1"));
    assert(!isJobActivation("GET", "/jobs/activation"));
    assert(!isJobActivation("POST", "/jobs/1/completion"));
    assert(!isJobActivation("POST", "/jobs/activations"));
    // Every request that may wait for its whole timeout stays outside the
    // connection limit, so it cannot starve the job completions it waits on.
    assert(isLongWait("POST", "/jobs/activation", `{}`));
    assert(isLongWait("POST", "/process-instances", `{"processDefinitionId":"p","awaitCompletion":true}`));
    assert(isLongWait("POST", "process-instances?x=1", `{"awaitCompletion": true}`));
    assert(!isLongWait("POST", "/process-instances", `{"awaitCompletion":false}`));
    assert(!isLongWait("POST", "/process-instances", `{"variables":{"awaitCompletion":true}}`));
    assert(!isLongWait("POST", "/process-instances", `{"processDefinitionId":"p"}`));
    assert(!isLongWait("POST", "/process-instances", `not json awaitCompletion`));
    assert(!isLongWait("GET", "/process-instances", `{"awaitCompletion":true}`));
    // An escaped key is the same JSON member (review: escaped awaitCompletion).
    assert(isLongWait("POST", "/process-instances", `{"await\u0043ompletion":true}`));
    assert(!isLongWait("POST", "/process-instances", `{"await\u0043ompletion":false}`));
    assert(!isLongWait("POST", "/jobs/1/completion", `{}`));
}

unittest
{
    // Checking a submitted result does not feed backpressure: a retried
    // command reports only its final outcome (as `withRetry` does).
    import camunda.clock : TestClock;
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withKey("CAMUNDA_SDK_BACKPRESSURE_PROFILE", "BALANCED")
        .withClock(new TestClock));
    const healthy = t.backpressureState;
    HttpResult busy;
    busy.response.status = 503;
    foreach (_; 0 .. 10)
    {
        Exception e;
        try t.checked(busy);
        catch (Exception x) e = x;
        assert(e !is null);
    }
    assert(t.backpressureState == healthy, "a retryable attempt reduced the permits");
    t.recordOutcome(new ApiException(503, ""));
    assert(t.backpressureState != healthy, "a final 503 was not recorded");
}

unittest
{
    // `submitJson` never blocks on authentication: with no cached OAuth
    // token (and an unreachable token endpoint), it returns at once and the
    // failure to get a token arrives through the sink.
    import camunda.clock : liveClock;
    import camunda.safeio : monoNowMs;
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:9")
        .withKey("CAMUNDA_AUTH_STRATEGY", "OAUTH")
        .withKey("CAMUNDA_CLIENT_ID", "id")
        .withKey("CAMUNDA_CLIENT_SECRET", "secret")
        .withKey("CAMUNDA_OAUTH_URL", "http://127.0.0.1:9/token")
        .withKey("CAMUNDA_OAUTH_CACHE_DIR", ""));
    auto ch = Chan!HttpResult.make;
    string[string] none;
    assert(!t.auth.tryHeaders(none));
    const start = monoNowMs;
    t.submitJson("POST", "/jobs/1/completion", "{}", ChanSink.of(ch), 42);
    assert(monoNowMs - start < 200, "submitJson waited for the token");
    HttpResult r;
    ch.take(r);
    assert(r.tag == 42 && r.error.length, "the token failure was not delivered");
    // The delivered failure keeps the type the blocking path throws, so a
    // typed `catch (AuthException)` works for both.
    Exception blocking, delivered;
    try t.auth.headers();
    catch (Exception e) blocking = e;
    try t.checked(r);
    catch (Exception e) delivered = e;
    assert(blocking !is null && delivered !is null);
    assert(typeid(blocking) == typeid(delivered),
        typeid(blocking).toString ~ " became " ~ typeid(delivered).toString);
    // curl reports how long the connect took ("after N ms"): compare the
    // messages without their numbers.
    import std.regex : regex, replaceAll;
    auto digits = regex(`[0-9]+`);
    assert(blocking.msg.replaceAll(digits, "#") == delivered.msg.replaceAll(digits, "#"),
        blocking.msg ~ " <> " ~ delivered.msg);
}

unittest
{
    // An authentication failure in a result is rethrown as `AuthException`
    // with its message intact (no doubled prefix).
    HttpResult r;
    r.error = new AuthException("token endpoint returned 401").msg;
    r.authError = true;
    try { r.get; assert(false); }
    catch (AuthException e) assert(e.msg == "authentication error: token endpoint returned 401", e.msg);
}

// After `close`, every request entry point fails at once with the
// engine-closed error, before backpressure admission or authentication:
// no OAuth token request is sent (an unreachable token endpoint would
// otherwise surface as `AuthException`). Token requests run on the
// transport's own engine, so a fetch after close is refused there too
// (camunda/orchestration-cluster-api-dlang#79).
unittest
{
    import std.exception : collectException;
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_AUTH_STRATEGY", "OAUTH")
        .withKey("CAMUNDA_OAUTH_URL", "http://127.0.0.1:1/token")
        .withKey("CAMUNDA_CLIENT_ID", "id")
        .withKey("CAMUNDA_CLIENT_SECRET", "secret")
        .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:1"));
    t.close();
    foreach (m; ["GET", "POST"])
    {
        auto e = collectException!CamundaException(t.requestJson(m, "/topology", JSONValue.init, null));
        assert(e !is null && e.msg == engineClosedError, e is null ? "no error" : e.msg);
    }
    auto raw = collectException!CamundaException(t.requestRaw("POST", "/resources", "text/plain", null));
    assert(raw !is null && raw.msg == engineClosedError);
    auto job = collectException!CamundaException(t.requestJson("POST", "/jobs/1/completion", JSONValue.init, null));
    assert(job !is null && job.msg == engineClosedError);
    // Recorded as a job-command failure, so a worker does not fail the job
    // for it (#84).
    assert(isJobCommandFailureFor(job, "1"));
    auto rawJob = collectException!CamundaException(t.requestRaw("POST", "/jobs/2/completion",
        "application/json", null));
    assert(rawJob !is null && isJobCommandFailureFor(rawJob, "2"));
    assert(!isJobCommandFailureFor(raw, "1"));
    auto sub = collectException!CamundaException(t.submitJson("POST", "/jobs/1/completion", "{}",
        ThreadSafe!HttpSink.init, 1));
    assert(sub !is null && sub.msg == engineClosedError);
    auto tok = collectException!CamundaException(t.auth.headers());
    assert(tok !is null && tok.msg == engineClosedError, tok is null ? "no error" : tok.msg);
}

// `close` is bounded while an OAuth token fetch is in flight with a disk
// cache configured: it does not wait behind the fetch slot, a thread
// waiting for that fetch gives up, and the token that arrives after close
// is not written to the cache (camunda/orchestration-cluster-api-dlang#79).
unittest
{
    import camunda.safeio : monoNowMs, spawn;
    import std.conv : to;
    import std.file : exists, mkdirRecurse, rmdirRecurse, dirEntries, SpanMode;
    import std.process : thisProcessID;
    const dir = "oauth-close-test-" ~ thisProcessID.to!string;
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:1")
        .withKey("CAMUNDA_AUTH_STRATEGY", "OAUTH")
        .withKey("CAMUNDA_CLIENT_ID", "id")
        .withKey("CAMUNDA_CLIENT_SECRET", "secret")
        .withKey("CAMUNDA_OAUTH_URL", "http://127.0.0.1:1/token")
        .withKey("CAMUNDA_OAUTH_CACHE_DIR", dir));
    auto started = Chan!int.make;
    auto idle = Chan!int.make; // never written: a sleep that needs no clock
    // The token request ends only once authentication is closed (as the
    // engine close ends a real one), then succeeds: the worst case for a
    // cache write after close.
    t.auth.tokenPerformOverride = (HttpRequest) {
        started.put(1);
        const deadline = monoNowMs + 10_000;
        while (!t.auth.isClosing && monoNowMs < deadline) { int v; idle.takeFor(v, 5); }
        HttpResponse r;
        r.status = 200;
        r.body_ = `{"access_token":"tok","expires_in":3600}`;
        return r;
    };
    auto ch = Chan!HttpResult.make;
    t.submitJson("POST", "/jobs/1/completion", "{}", ChanSink.of(ch), 7);
    int v;
    if (!started.takeFor(v, 10_000))
    {
        HttpResult early;
        ch.takeFor(early, 10);
        assert(false, "the token fetch did not start: " ~ early.error);
    }
    // A blocking caller now waits for the fetch slot.
    static void waiter(ThreadSafe!Transport tt, Chan!string res)
    {
        try { tt.get.auth.headers(); res.put("no error"); }
        catch (Exception e) res.put(e.msg);
    }
    auto res = Chan!string.make;
    auto h = spawn(&waiter, ThreadSafe!Transport.assumeThreadSafe(t), res);
    const start = monoNowMs;
    t.close();
    const took = monoNowMs - start;
    assert(took < 2_000, "close took " ~ took.to!string ~ " ms");
    string msg;
    assert(res.takeFor(msg, 2_000), "the waiting caller did not give up after close");
    h.join();
    assert(msg == engineClosedError, msg);
    HttpResult r;
    assert(ch.takeFor(r, 2_000) && r.tag == 7 && r.error.length, "the request was not ended");
    foreach (e; dirEntries(dir, SpanMode.shallow)) assert(false, "cache written after close: " ~ e.name);
}

// A hung OAuth disk cache (camunda/orchestration-cluster-api-dlang#82):
// a read or write that blocks costs token preparation at most
// `diskCacheTimeoutMs`, after which the cache is skipped and a fresh token
// is fetched; and `close` returns promptly while one is stuck mid-I/O.
version (unittest) private final class BlockingCacheIo : DiskCacheIo
{
    import core.atomic : atomicLoad, atomicOp, atomicStore;
    private shared bool blockReads, blockWrites, released;
    private shared int reads, writes;
    private Chan!int idle;
    this(bool r, bool w) { blockReads = r; blockWrites = w; idle = Chan!int.make; }
    private void hang() { while (!atomicLoad(released)) { int v; idle.takeFor(v, 5); } }
    void release() { atomicStore(released, true); }
    override string read(string path) { atomicOp!"+="(reads, 1); if (atomicLoad(blockReads)) hang(); return null; }
    override void write(string path, string text) { atomicOp!"+="(writes, 1); if (atomicLoad(blockWrites)) hang(); }
}

unittest
{
    import camunda.safeio : monoNowMs;
    import std.conv : to;
    foreach (blockRead; [true, false])
    {
        auto t = new Transport(CamundaOptions.create
            .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:1")
            .withKey("CAMUNDA_AUTH_STRATEGY", "OAUTH")
            .withKey("CAMUNDA_CLIENT_ID", "id")
            .withKey("CAMUNDA_CLIENT_SECRET", "secret")
            .withKey("CAMUNDA_OAUTH_URL", "http://127.0.0.1:1/token")
            .withKey("CAMUNDA_OAUTH_CACHE_DIR", "unused-cache-dir"));
        auto io = new BlockingCacheIo(blockRead, !blockRead);
        scope (exit) io.release();
        t.auth.diskCacheIo = io;
        t.auth.diskCacheTimeoutMs = 200;
        int fetches;
        t.auth.tokenPerformOverride = (HttpRequest) {
            ++fetches;
            HttpResponse r;
            r.status = 200;
            r.body_ = `{"access_token":"tok","expires_in":3600}`;
            return r;
        };
        // Token preparation completes within the bound despite the hang.
        auto start = monoNowMs;
        assert(t.auth.headers()["Authorization"] == "Bearer tok");
        auto took = monoNowMs - start;
        assert(took < 2_000, "token preparation took " ~ took.to!string ~ " ms");
        assert(fetches == 1);
        // The overrunning cache is skipped from now on: no second stuck thread.
        t.auth.forgetCachedToken();
        start = monoNowMs;
        t.auth.headers();
        assert(monoNowMs - start < 1_000);
        assert(fetches == 2);
        import core.atomic : atomicLoad;
        // Blocked read: one read. Blocked write: one read, one write.
        assert(atomicLoad(io.reads) + atomicLoad(io.writes) == (blockRead ? 1 : 2));
        t.close();
    }

    // `close` returns promptly while a cache read is stuck mid-I/O.
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:1")
        .withKey("CAMUNDA_AUTH_STRATEGY", "OAUTH")
        .withKey("CAMUNDA_CLIENT_ID", "id")
        .withKey("CAMUNDA_CLIENT_SECRET", "secret")
        .withKey("CAMUNDA_OAUTH_URL", "http://127.0.0.1:1/token")
        .withKey("CAMUNDA_OAUTH_CACHE_DIR", "unused-cache-dir"));
    auto io = new BlockingCacheIo(true, true);
    scope (exit) io.release();
    t.auth.diskCacheIo = io;
    t.auth.diskCacheTimeoutMs = 60_000;
    auto ch = Chan!HttpResult.make;
    t.submitJson("POST", "/jobs/1/completion", "{}", ChanSink.of(ch), 9);
    import core.atomic : atomicLoad;
    const deadline = monoNowMs + 10_000;
    while (atomicLoad(io.reads) == 0 && monoNowMs < deadline) { int v; Chan!int.make.takeFor(v, 5); }
    assert(atomicLoad(io.reads) == 1, "the cache read did not start");
    const start = monoNowMs;
    t.close();
    const took = monoNowMs - start;
    assert(took < 2_000, "close took " ~ took.to!string ~ " ms");
    HttpResult r;
    assert(ch.takeFor(r, 2_000) && r.tag == 9 && r.error.length, "the request was not ended");
}

// `close` during a blocked cache write fails the token preparation instead
// of returning the fetched token after shutdown.
unittest
{
    import camunda.safeio : monoNowMs;
    import core.atomic : atomicLoad;
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:1")
        .withKey("CAMUNDA_AUTH_STRATEGY", "OAUTH")
        .withKey("CAMUNDA_CLIENT_ID", "id")
        .withKey("CAMUNDA_CLIENT_SECRET", "secret")
        .withKey("CAMUNDA_OAUTH_URL", "http://127.0.0.1:1/token")
        .withKey("CAMUNDA_OAUTH_CACHE_DIR", "unused-cache-dir"));
    auto io = new BlockingCacheIo(false, true);
    scope (exit) io.release();
    t.auth.diskCacheIo = io;
    t.auth.diskCacheTimeoutMs = 60_000;
    t.auth.tokenPerformOverride = (HttpRequest) {
        HttpResponse r;
        r.status = 200;
        r.body_ = `{"access_token":"tok","expires_in":3600}`;
        return r;
    };
    auto ch = Chan!HttpResult.make;
    t.submitJson("POST", "/jobs/1/completion", "{}", ChanSink.of(ch), 11);
    const deadline = monoNowMs + 10_000;
    while (atomicLoad(io.writes) == 0 && monoNowMs < deadline) { int v; Chan!int.make.takeFor(v, 5); }
    assert(atomicLoad(io.writes) == 1, "the cache write did not start");
    t.close();
    HttpResult r;
    assert(ch.takeFor(r, 2_000) && r.tag == 11 && r.error.length, "the request was not ended with an error");
}

// `close` during a cache read that then returns a valid token fails the
// token preparation instead of returning the cached token after shutdown.
version (unittest) private final class ClosingReadCacheIo : DiskCacheIo
{
    Authentication auth;
    override string read(string path)
    {
        auth.close();
        return `{"access_token":"disk-tok","refresh_after_unix_ms":9999999999999}`;
    }
    override void write(string path, string text) {}
}

unittest
{
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:1")
        .withKey("CAMUNDA_AUTH_STRATEGY", "OAUTH")
        .withKey("CAMUNDA_CLIENT_ID", "id")
        .withKey("CAMUNDA_CLIENT_SECRET", "secret")
        .withKey("CAMUNDA_OAUTH_URL", "http://127.0.0.1:1/token")
        .withKey("CAMUNDA_OAUTH_CACHE_DIR", "unused-cache-dir"));
    auto io = new ClosingReadCacheIo;
    io.auth = t.auth;
    t.auth.diskCacheIo = io;
    t.auth.diskCacheTimeoutMs = 60_000;
    bool threw;
    try t.auth.headers();
    catch (CamundaException) threw = true;
    assert(threw, "a token read from disk was returned after close");
    t.close();
}

// A cache worker that cannot be launched only loses the cache: a failed
// read launch is a miss, a failed write launch still returns the token.
unittest
{
    import core.atomic : atomicLoad;
    foreach (kind; [1, 2])
    {
        auto t = new Transport(CamundaOptions.create
            .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:1")
            .withKey("CAMUNDA_AUTH_STRATEGY", "OAUTH")
            .withKey("CAMUNDA_CLIENT_ID", "id")
            .withKey("CAMUNDA_CLIENT_SECRET", "secret")
            .withKey("CAMUNDA_OAUTH_URL", "http://127.0.0.1:1/token")
            .withKey("CAMUNDA_OAUTH_CACHE_DIR", "unused-cache-dir"));
        auto io = new BlockingCacheIo(false, false);
        t.auth.diskCacheIo = io;
        t.auth.failDiskLaunch = kind;
        t.auth.tokenPerformOverride = (HttpRequest) {
            HttpResponse r;
            r.status = 200;
            r.body_ = `{"access_token":"tok","expires_in":3600}`;
            return r;
        };
        assert(t.auth.headers()["Authorization"] == "Bearer tok");
        assert(atomicLoad(io.reads) == (kind == 1 ? 0 : 1));
        assert(atomicLoad(io.writes) == 0);
        t.close();
    }
}

// A healthy disk cache behaves as before: a token written by one client is
// read back by the next without a second fetch.
unittest
{
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse;
    import std.process : thisProcessID;
    const dir = "oauth-cache-healthy-" ~ thisProcessID.to!string;
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    int fetches;
    foreach (i; 0 .. 2)
    {
        auto t = new Transport(CamundaOptions.create
            .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:1")
            .withKey("CAMUNDA_AUTH_STRATEGY", "OAUTH")
            .withKey("CAMUNDA_CLIENT_ID", "id")
            .withKey("CAMUNDA_CLIENT_SECRET", "secret")
            .withKey("CAMUNDA_OAUTH_URL", "http://127.0.0.1:1/token")
            .withKey("CAMUNDA_OAUTH_CACHE_DIR", dir));
        t.auth.tokenPerformOverride = (HttpRequest) {
            ++fetches;
            HttpResponse r;
            r.status = 200;
            r.body_ = `{"access_token":"disk-tok","expires_in":3600}`;
            return r;
        };
        assert(t.auth.headers()["Authorization"] == "Bearer disk-tok");
        t.close();
    }
    assert(fetches == 1, "fetches: " ~ fetches.to!string);
}

// #84: overlapping activations of one job keep separate leases: a command
// by key borrows neither while both are registered, and forgetting one
// keeps the other.
unittest
{
    auto t = new Transport(CamundaOptions.create.withKey("CAMUNDA_AUTH_STRATEGY", "NONE"));
    scope (exit) t.close();
    JobLease a, b;
    a.token = "old";
    b.token = "new";
    const ida = t.registerJobLease("1", a);
    assert(t.jobLease("1").token == "old");
    const idb = t.registerJobLease("1", b);
    assert(t.jobLease("1").token == "" && t.jobLease("1").deadlineMs == long.max);
    t.forgetJobLease("1", ida);
    assert(t.jobLease("1").token == "new");
    t.forgetJobLease("1", ida);
    assert(t.jobLease("1").token == "new");
    t.forgetJobLease("1", idb);
    assert(t.jobLease("1").token == "");
}

// The lease kernel on the transport: settled at most once, lost at its
// deadline, moved by an `updateJob` timeout only while held.
unittest
{
    import camunda.clock : TestClock;
    auto clock = new TestClock;
    auto t = new Transport(CamundaOptions.create.withKey("CAMUNDA_AUTH_STRATEGY", "NONE").withClock(clock));
    scope (exit) t.close();
    JobLease l;
    l.deadlineMs = clock.nowMs + 100;
    const a = t.registerJobLease("1", l);
    const b = t.registerJobLease("2", l);
    const c = t.registerJobLease("3", l);
    assert(t.maySettleJobLease("1", a) && t.settleJobLease("1", a));
    assert(!t.maySettleJobLease("1", a) && !t.settleJobLease("1", a));
    t.moveJobDeadline("3", clock.nowMs, 1_000);
    assert(t.jobLeaseDeadlineMs("3", c) == clock.nowMs + 1_000);
    clock.sleep(100);
    assert(!t.maySettleJobLease("2", b) && !t.settleJobLease("2", b));
    t.moveJobDeadline("2", clock.nowMs, 1_000);
    assert(!t.maySettleJobLease("2", b), "a lost lease came back");
    assert(t.settleJobLease("3", c));
    t.forgetJobLease("3", c);
    assert(!t.settleJobLease("3", c) && t.settleJobLease("3", 0));
}

// A lease runs out at `expiresAtMs`, not at the earlier retry bound, and is
// found by id while another activation of the job is registered.
unittest
{
    import camunda.clock : TestClock;
    auto clock = new TestClock(10_000);
    auto t = new Transport(CamundaOptions.create.withKey("CAMUNDA_AUTH_STRATEGY", "NONE").withClock(clock));
    scope (exit) t.close();
    JobLease l;
    l.deadlineMs = 9_000;
    l.expiresAtMs = 11_000;
    const a = t.registerJobLease("1", l);
    l.expiresAtMs = 12_000;
    const b = t.registerJobLease("1", l);
    assert(t.maySettleJobLease("1", a) && t.jobLeaseDeadlineMs("1", a) == 9_000);
    assert(t.jobLeaseById("1", a).expiryMs == 11_000 && t.jobLeaseById("1", b).expiryMs == 12_000);
    assert(t.jobLeaseById("1", b + 1).expiryMs == long.min);
    clock.advance(1_000);
    assert(!t.settleJobLease("1", a) && t.settleJobLease("1", b));
}

unittest
{
    assert(sendClockMs(1_000, 7_000, 50_000, 49_000) == 6_000);
    assert(sendClockMs(1_000, 7_000, 50_000, 0) == 1_000);
    assert(sendClockMs(1_000, 7_000, 50_000, 40_000) == 1_000);
    assert(sendClockMs(1_000, 7_000, 50_000, 60_000) == 1_000);
}

// #94: an ambiguous lease lookup keeps a cancellation hook both
// activations share, and drops differing ones.
unittest
{
    static final class C : RetryCancellation { override bool retryCancelled() { return true; } }
    auto t = new Transport(CamundaOptions.create.withKey("CAMUNDA_AUTH_STRATEGY", "NONE"));
    scope (exit) t.close();
    auto c1 = new C, c2 = new C;
    JobLease a, b, d;
    a.token = "old"; a.cancel = c1;
    b.token = "new"; b.cancel = c1;
    d.token = "other"; d.cancel = c2;
    const ida = t.registerJobLease("1", a);
    const idb = t.registerJobLease("1", b);
    auto l = t.jobLease("1");
    assert(l.token == "" && l.cancel is c1, "same run: the hook survives overlap");
    t.registerJobLease("1", d);
    assert(t.jobLease("1").cancel is null, "differing runs: no borrowed hook");
    t.forgetJobLease("1", ida);
    t.forgetJobLease("1", idb);
}

// #84: a handler that catches one job command failure and later hits
// another still has the first recognised as an SDK command failure.
unittest
{
    clearJobCommandFailures();
    auto a = new Exception("a");
    auto b = new Exception("b");
    noteJobCommandFailure(a, "A", true);
    noteJobCommandFailure(b, "B", false);
    assert(isJobCommandFailureFor(a, "A") && isUnknownJobCommandFailureFor(a, "A"));
    assert(isJobCommandFailureFor(b, "B") && !isUnknownJobCommandFailureFor(b, "B"));
    assert(!isJobCommandFailureFor(a, "B"));
    clearJobCommandFailures();
    assert(!isJobCommandFailureFor(a, "A"));
}

version (unittest)
{
    /// Called with the path once a request has its auth headers (on the
    /// thread that built it): a test advances its fake clock here to model
    /// a slow authentication.
    package void delegate(string path) @safe afterAuthHook;

    /// Answers every request with `status` (and `Connection: close`) until
    /// `quit`, then puts how many requests it saw on `count`.
    private void statusServer(int status, Chan!int port, Chan!int count, Chan!int quit)
    {
        statusThenOkServer(status, int.max, port, count, quit);
    }

    /// Like `statusServer`, but answers `200 {}` after `failures` requests.
    private void statusThenOkServer(int status, int failures, Chan!int port, Chan!int count, Chan!int quit)
    {
        import std.conv : to;
        import std.socket : TcpSocket, InternetAddress, Socket, SocketSet, SocketOption, SocketOptionLevel;
        import std.string : indexOf;
        import core.time : msecs;
        auto listener = new TcpSocket();
        scope (exit) listener.close();
        listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
        listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        listener.listen(16);
        port.put((cast(InternetAddress) listener.localAddress).port);
        int seen, q;
        auto set = new SocketSet();
        while (!quit.tryTake(q))
        {
            set.reset();
            set.add(listener);
            if (Socket.select(set, null, null, 20.msecs) <= 0) continue;
            auto c = listener.accept();
            scope (exit) c.close();
            string got;
            ubyte[4096] chunk;
            while (got.indexOf("\r\n\r\n") < 0)
            {
                const n = c.receive(chunk[]);
                if (n <= 0) break;
                got ~= cast(const(char)[]) chunk[0 .. n];
            }
            if (got.indexOf("\r\n\r\n") < 0) continue;
            seen++;
            if (seen > failures)
                c.send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n"
                    ~ "Connection: close\r\n\r\n{}");
            else
                c.send("HTTP/1.1 " ~ status.to!string ~ " X\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        }
        count.put(seen);
    }
}

// The lease bound of an unfenced retry is enforced after authentication:
// a retry that was due in time but whose auth took it past the bound is
// not sent (blocking path, fake clock).
unittest
{
    import camunda.clock : TestClock;
    import std.algorithm.searching : canFind, endsWith;
    import std.conv : to;
    import std.format : format;
    jobCommandLogLines = null;
    captureJobCommandLog = true;
    scope (exit) captureJobCommandLog = false;
    auto port = Chan!int.make;
    auto count = Chan!int.make;
    auto quit = Chan!int.make;
    auto server = spawnBackground(&statusServer, 504, port, count, quit);
    bool joined;
    scope (exit) if (!joined) { quit.put(1); server.join(); }
    int p;
    port.take(p);
    auto clock = new TestClock(10_000);
    CamundaOptions o;
    o.config = [
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
        "CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS": "5",
        "CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS": "100",
        "CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS": "100",
    ];
    auto t = new Transport(o.withClock(clock));
    scope (exit) t.close();
    JobLease lease;
    lease.deadlineMs = 12_000;
    lease.hasCommandRetry = true;
    lease.commandRetry.unfencedFailAndError = UnfencedJobCommandRetry.withinLease;
    lease.commandRetry.leaseMarginMs = 500;
    t.registerJobLease("1", lease);
    int auths;
    // The retry is due at 10_100 (inside the 11_500 bound); its auth then
    // takes 2 s of fake time.
    afterAuthHook = (string path) { if (path.endsWith("/failure") && ++auths >= 2) clock.advance(2_000); };
    scope (exit) afterAuthHook = null;
    Exception err;
    try t.requestJson("POST", "/jobs/1/failure", JSONValue.emptyObject, null);
    catch (Exception e) err = e;
    quit.put(1);
    server.join();
    joined = true;
    int sent;
    count.take(sent);
    assert(sent == 1, format("the late retry was sent: %s requests", sent));
    auto api = cast(ApiException) err;
    assert(api !is null && api.status == 504, err is null ? "no error" : err.msg);
    assert(isJobCommandFailureFor(err, "1"));
    assert(jobCommandLogLines.length == 1 && jobCommandLogLines[0].canFind("outcome unknown after 1 attempt(s)"),
        format("%s", jobCommandLogLines));
}

// The first send of an activation's command is bounded by its lease after
// authentication, on either libcurl behaviour; in time it is always sent. A
// successful `updateJob` counts from the attempt the engine accepted.
unittest
{
    import core.atomic : atomicStore;
    import camunda.clock : TestClock;
    import camunda.http : sendHookMode, sendHookTestModes;
    import std.conv : to;
    import std.exception : collectException;
    import std.format : format;
    static struct Case { string name; int failures; long authMs; int sent; }
    static immutable Case[] cases = [
        Case("in time", 0, 0, 1),
        Case("late", 0, 2_000, 0),
        Case("update, slow auth", 0, 6_000, 1),
        Case("update, retried", 1, 0, 2),
    ];
    foreach (hookMode; sendHookTestModes)
    foreach (c; cases)
    {
        atomicStore(sendHookMode, cast(int) hookMode);
        scope (exit) atomicStore(sendHookMode, 0);
        const update = c.name[0] == 'u';
        auto port = Chan!int.make;
        auto count = Chan!int.make;
        auto quit = Chan!int.make;
        int failures = c.failures;
        auto server = spawnBackground(&statusThenOkServer, 503, failures, port, count, quit);
        bool joined;
        scope (exit) if (!joined) { quit.put(1); server.join(); }
        int p;
        port.take(p);
        auto clock = new TestClock(10_000);
        CamundaOptions o;
        o.config = [
            "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
            "CAMUNDA_AUTH_STRATEGY": "NONE",
            "CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS": "2000",
        ];
        auto t = new Transport(o.withClock(clock));
        scope (exit) t.close();
        JobLease lease;
        lease.deadlineMs = lease.expiresAtMs = update ? 20_000 : 12_000;
        const id = t.registerJobLease("1", lease);
        // A second activation makes the lookup by key ambiguous.
        if (!update) t.registerJobLease("1", JobLease.init);
        afterAuthHook = (string) { clock.advance(c.authMs); };
        scope (exit) afterAuthHook = null;
        Exception err;
        if (update)
        {
            t.requestJson("PATCH", "/jobs/1", parseJSON(`{"changeset":{"timeout":5000}}`), null);
            assert(t.jobLeaseById("1", id).expiryMs == clock.nowMs + 5_000
                && t.jobLeaseDeadlineMs("1", id) == clock.nowMs + 5_000, c.name);
            assert(t.maySettleJobLease("1", id), c.name);
        }
        else err = collectException(t.requestForLease("/jobs/1/failure", JSONValue.emptyObject, id));
        quit.put(1);
        server.join();
        joined = true;
        int sent;
        count.take(sent);
        assert(sent == c.sent, format("%s, %s: %s sent", hookMode, c.name, sent));
        assert((cast(SendDeadlineException) err !is null) == (c.sent == 0), err is null ? c.name : err.msg);
        if (err !is null)
            assert(isJobCommandFailureFor(err, "1") && !isUnknownJobCommandFailureFor(err, "1"));
    }
}

// The same bound on the submit path (what a job worker's retry uses): a
// request whose latest send time passes during authentication is
// delivered as not sent, never thrown, and never reaches the server.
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
        import std.conv : to;
        import std.exception : collectException;
        auto port = Chan!int.make;
        auto count = Chan!int.make;
        auto quit = Chan!int.make;
        auto server = spawnBackground(&statusServer, 204, port, count, quit);
        bool joined;
        scope (exit) if (!joined) { quit.put(1); server.join(); }
        int p;
        port.take(p);
        auto clock = new TestClock(10_000);
        CamundaOptions o;
        o.config = [
            "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
            "CAMUNDA_AUTH_STRATEGY": "NONE",
        ];
        auto t = new Transport(o.withClock(clock));
        scope (exit) t.close();
        afterAuthHook = (string path) { clock.advance(200); };
        scope (exit) afterAuthHook = null;
        auto ch = Chan!HttpResult.make;
        t.submitJson("POST", "/jobs/1/failure", "{}", ChanSink.of(ch), 5, false, 0, clock.nowMs + 100);
        HttpResult late;
        ch.take(late);
        assert(late.tag == 5 && late.notSent, late.error);
        assert(collectException!SendDeadlineException(t.checked(late)) !is null);
        // Within its time it is sent (where the backend can bound the send
        // time; libcurl before 7.80 never sends a bounded request).
        t.submitJson("POST", "/jobs/1/failure", "{}", ChanSink.of(ch), 6, false, 0, clock.nowMs + 300);
        HttpResult ok;
        ch.take(ok);
        import camunda.http : sendDeadlineEnforceable, sendHookMissingError;
        if (sendDeadlineEnforceable) assert(ok.tag == 6 && !ok.notSent && ok.error == "", ok.error);
        else assert(ok.tag == 6 && ok.notSent && ok.error == sendHookMissingError, ok.error);
        quit.put(1);
        server.join();
        joined = true;
        int sent;
        count.take(sent);
        assert(sent == (sendDeadlineEnforceable ? 1 : 0), "the late request reached the server");
    }
}

version (unittest)
{
    /// Answers `count` requests with 200 `{}` and puts each request's
    /// `Authorization` header value (empty when absent) on `auths`.
    private void authCaptureServer(int count, Chan!int port, Chan!string auths, Chan!int quit)
    {
        import std.socket : TcpSocket, InternetAddress, Socket, SocketSet, SocketOption, SocketOptionLevel;
        import std.string : indexOf, lineSplitter, toLower, strip;
        import std.algorithm.searching : startsWith;
        import core.time : msecs, seconds;
        auto listener = new TcpSocket();
        scope (exit) listener.close();
        listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
        listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        listener.listen(16);
        port.put((cast(InternetAddress) listener.localAddress).port);
        int served, q;
        auto set = new SocketSet();
        while (served < count && !quit.tryTake(q))
        {
            set.reset();
            set.add(listener);
            if (Socket.select(set, null, null, 20.msecs) <= 0) continue;
            auto c = listener.accept();
            scope (exit) c.close();
            // Bounded reads: an incomplete request cannot block shutdown.
            c.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 5.seconds);
            string got;
            ubyte[4096] chunk;
            while (got.indexOf("\r\n\r\n") < 0)
            {
                const n = c.receive(chunk[]);
                if (n <= 0) break;
                got ~= cast(const(char)[]) chunk[0 .. n];
            }
            if (got.indexOf("\r\n\r\n") < 0) continue;
            served++;
            string auth;
            foreach (line; got.lineSplitter)
                if (line.toLower.startsWith("authorization:"))
                    auth = line["authorization:".length .. $].strip.idup;
            auths.put(auth);
            c.send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n"
                ~ "Connection: close\r\n\r\n{}");
        }
    }
}

// BEARER sends the static token on the topology probe and on a REST
// operation, against a local server.
unittest
{
    import std.conv : to;
    auto port = Chan!int.make;
    auto auths = Chan!string.make;
    auto quit = Chan!int.make;
    auto server = spawnBackground(&authCaptureServer, 2, port, auths, quit);
    scope (exit) server.join();
    scope (exit) quit.put(1); // runs first: lets the server exit even if the test fails early
    int p;
    port.take(p);
    CamundaOptions o;
    o.config = [
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "BEARER", // independent of the process environment
        "CAMUNDA_BEARER_TOKEN": "nano-token",
    ];
    auto t = new Transport(o);
    scope (exit) t.close();
    assert(t.config.authStrategy == AuthStrategy.bearer);
    t.requestJson("GET", "/topology", JSONValue.init, null);
    t.requestJson("POST", "/process-instances/search", JSONValue.emptyObject, null);
    foreach (i; 0 .. 2)
    {
        string a;
        auths.take(a);
        assert(a == "Bearer nano-token", a);
    }
}

/// Warnings (never errors) about the TLS settings, logged once when a
/// transport is made: a client certificate key weaker than CNSA 1.0
/// recommends (EC P-256, RSA under 3072 bits), and
/// CAMUNDA_TLS_REVOCATION_HARD_FAIL where it has no effect (libcurl).
/// The connection is made exactly as without the warning.
string[] tlsWarnings(const ref TlsConfig tls) nothrow
{
    import camunda.pem : pemBlocks, weakPublicKey;
    import std.file : readText;

    string[] warnings;
    string text = tls.cert;
    string source = "CAMUNDA_MTLS_CERT";
    if (!text.length && tls.certPath.length)
    {
        source = "CAMUNDA_MTLS_CERT_PATH";
        try text = readText(tls.certPath);
        catch (Exception) text = null; // the request reports an unreadable file
    }
    if (text.length)
    {
        try
        {
            const ders = pemBlocks(text, "CERTIFICATE");
            if (ders.length)
                if (const weak = weakPublicKey(ders[0]))
                    warnings ~= "the mTLS client certificate (" ~ source ~ ") has an " ~ weak ~ " key; CNSA 1.0"
                        ~ " recommends ECDSA P-384 or RSA-3072 and up for client keys and private CAs"
                        ~ " (Chrome distrusts P-256 CA chains from 2027-03-15). The SDK still uses it.";
        }
        catch (Exception) {} // malformed PEM fails the request with the reason
    }
    bool curl = true;
    version (Windows) curl = false;
    if (curl && tls.revocationHardFail)
        warnings ~= "CAMUNDA_TLS_REVOCATION_HARD_FAIL has no effect with libcurl, which does not fetch CRLs or"
            ~ " OCSP; it applies to WinHTTP (Windows)";
    return warnings;
}

unittest
{
    TlsConfig none;
    assert(tlsWarnings(none) is null);
    TlsConfig garbage;
    garbage.cert = "not a pem";
    assert(tlsWarnings(garbage) is null);
    TlsConfig missing;
    missing.certPath = "/nonexistent/camunda-client.pem";
    assert(tlsWarnings(missing) is null);
    TlsConfig hard;
    hard.revocationHardFail = true;
    bool curl = true;
    version (Windows) curl = false;
    assert(tlsWarnings(hard).length == (curl ? 1 : 0));
}

// A job command's retry loop stops once its lease's cancellation hook
// reports cancelled (a job worker's shutdown deadline, #94): a retryable
// failure is rethrown without sending another attempt.
unittest
{
    import camunda.clock : TestClock;
    import std.conv : to;
    import std.format : format;
    import core.atomic : atomicLoad, atomicStore;
    static final class Flag : RetryCancellation
    {
        shared bool set;
        override bool retryCancelled() { return atomicLoad(set); }
    }
    foreach (cancelAt; [0, 1, 3])
    {
        auto port = Chan!int.make;
        auto count = Chan!int.make;
        auto quit = Chan!int.make;
        auto server = spawnBackground(&statusServer, 503, port, count, quit);
        bool joined;
        scope (exit) if (!joined) { quit.put(1); server.join(); }
        int p;
        port.take(p);
        auto clock = new TestClock(10_000);
        CamundaOptions o;
        o.config = [
            "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
            "CAMUNDA_AUTH_STRATEGY": "NONE",
            "CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS": "5",
            "CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS": "10",
            "CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS": "10",
        ];
        auto t = new Transport(o.withClock(clock));
        scope (exit) t.close();
        auto flag = new Flag;
        JobLease lease;
        lease.cancel = flag;
        t.registerJobLease("1", lease);
        int attempts;
        afterAuthHook = (string path) { if (++attempts >= cancelAt && cancelAt > 0) atomicStore(flag.set, true); };
        scope (exit) afterAuthHook = null;
        atomicStore(flag.set, cancelAt == 0);
        Exception err;
        try t.requestJson("POST", "/jobs/1/completion", JSONValue.emptyObject, null);
        catch (Exception e) err = e;
        quit.put(1);
        server.join();
        joined = true;
        int sent;
        count.take(sent);
        // Set during attempt `cancelAt`: every attempt carries the
        // cancellation into pool admission, so that attempt is not sent.
        // Set before or during the first (0, 1): nothing is sent at all.
        const want = cancelAt == 0 ? 0 : cancelAt - 1;
        assert(sent == want, format("cancelAt %s: %s requests, want %s", cancelAt, sent, want));
        if (cancelAt <= 1)
        {
            import camunda.pooladmission : AdmissionCancelledException;
            assert(cast(AdmissionCancelledException) err !is null, err is null ? "no error" : err.msg);
            assert(isJobCommandFailureFor(err, "1"));
            continue;
        }
        auto api = cast(ApiException) err;
        assert(api !is null && api.status == 503, err is null ? "no error" : err.msg);
        assert(isJobCommandFailureFor(err, "1"));
    }
}

// #168: `POST /process-instances` on the wire. A 504 forever is sent once
// and raises `OutcomeUnknownException`; with `retryUnknownOutcome` (config,
// env var or per-call override, which wins) it is resent to the budget.
unittest
{
    import camunda.clock : TestClock;
    import std.conv : to;
    import std.format : format;
    int attempts(int status, string[string] cfg, int perCall, out Exception err)
    {
        auto port = Chan!int.make;
        auto count = Chan!int.make;
        auto quit = Chan!int.make;
        auto server = spawnBackground(&statusServer, status, port, count, quit);
        bool joined;
        scope (exit) if (!joined) { quit.put(1); server.join(); }
        int p;
        port.take(p);
        CamundaOptions o;
        o.config = [
            "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
            "CAMUNDA_AUTH_STRATEGY": "NONE",
            "CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS": "4",
            "CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS": "1",
            "CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS": "1",
            // Pin the defaults so the environment cannot change the expectations.
            "CAMUNDA_SDK_INITIATION_RETRY_BACKPRESSURE": "false",
            "CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME": "false",
        ];
        foreach (k, v; cfg) o.config[k] = v;
        auto t = new Transport(o.withClock(new TestClock(0)));
        scope (exit) t.close();
        JSONValue call() { return t.requestJson("POST", "/process-instances", JSONValue.emptyObject, null); }
        try
        {
            if (perCall < 0) call();
            else withRetryUnknownOutcome!JSONValue(perCall == 1, &call);
        }
        catch (Exception e) err = e;
        quit.put(1);
        server.join();
        joined = true;
        int sent;
        count.take(sent);
        return sent;
    }
    Exception err;
    foreach (st; [504, 502, 500])
    {
        assert(attempts(st, null, -1, err) == 1);
        auto u = cast(OutcomeUnknownException) err;
        assert(u !is null && u.status == st, err is null ? "no error" : err.msg);
    }
    string[string] on = ["CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME": "true"];
    assert(attempts(504, on, -1, err) == 4 && cast(OutcomeUnknownException) err !is null);
    // The per-call override wins over the setting, both ways.
    assert(attempts(504, on, 0, err) == 1 && cast(OutcomeUnknownException) err !is null);
    assert(attempts(504, null, 1, err) == 4);
    // Not applied (503): fails fast by default (#171).
    assert(attempts(503, null, -1, err) == 1);
    auto bp = cast(BackpressureException) err;
    assert(bp !is null && bp.status == 503, err is null ? "no error" : err.msg);
}

// #171: initiating calls on the wire. 429 / 503 is sent once and raises
// `BackpressureException`; with `retryInitiationBackpressure` (config, env
// var or per-call override, which wins) it is retried to the budget and
// succeeds once the server recovers.
unittest
{
    import camunda.clock : TestClock;
    import std.conv : to;
    int attempts(string path, bool raw, int status, int failures, string[string] cfg, int perCall,
        out Exception err)
    {
        err = null;
        auto port = Chan!int.make;
        auto count = Chan!int.make;
        auto quit = Chan!int.make;
        auto server = spawnBackground(&statusThenOkServer, status, failures, port, count, quit);
        bool joined;
        scope (exit) if (!joined) { quit.put(1); server.join(); }
        int p;
        port.take(p);
        CamundaOptions o;
        o.config = [
            "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
            "CAMUNDA_AUTH_STRATEGY": "NONE",
            "CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS": "4",
            "CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS": "1",
            "CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS": "1",
            // Pin the defaults so the environment cannot change the expectations.
            "CAMUNDA_SDK_INITIATION_RETRY_BACKPRESSURE": "false",
            "CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME": "false",
        ];
        foreach (k, v; cfg) o.config[k] = v;
        auto t = new Transport(o.withClock(new TestClock(0)));
        scope (exit) t.close();
        int call()
        {
            if (raw) t.requestRaw("POST", path, "application/octet-stream", cast(const(ubyte)[]) "x");
            else t.requestJson("POST", path, JSONValue.emptyObject, null);
            return 0;
        }
        try
        {
            if (perCall < 0) call();
            else withRetryInitiationBackpressure!int(perCall == 1, &call);
        }
        catch (Exception e) err = e;
        quit.put(1);
        server.join();
        joined = true;
        int sent;
        count.take(sent);
        return sent;
    }
    string[string] on = ["CAMUNDA_SDK_INITIATION_RETRY_BACKPRESSURE": "true"];
    static struct Op { string path; bool raw; }
    foreach (op; [Op("/process-instances", false), Op("/deployments", true),
            Op("/messages/publication", false), Op("/signals/broadcast", false)])
        foreach (st; [429, 503])
        {
            Exception err;
            assert(attempts(op.path, op.raw, st, int.max, null, -1, err) == 1, op.path);
            auto bp = cast(BackpressureException) err;
            assert(bp !is null && bp.status == st && bp.attempts == 1, err is null ? op.path : err.msg);
            // Opt-in: retried with the call.retry backoff until the server recovers.
            assert(attempts(op.path, op.raw, st, 2, on, -1, err) == 3 && err is null, op.path);
            // Opt-in, budget spent: the typed error after maxAttempts.
            assert(attempts(op.path, op.raw, st, int.max, on, -1, err) == 4, op.path);
            bp = cast(BackpressureException) err;
            assert(bp !is null && bp.attempts == 4, op.path);
            // The per-call override wins over the setting, both ways.
            assert(attempts(op.path, op.raw, st, int.max, on, 0, err) == 1, op.path);
            assert(attempts(op.path, op.raw, st, 2, null, 1, err) == 3 && err is null, op.path);
        }
    // A non-initiating call keeps retrying 429 / 503.
    Exception err;
    assert(attempts("/messages/correlation", false, 503, 2, null, -1, err) == 3 && err is null);
}

version (Windows) {} else version (unittest)
{
    /// Drop server for #176: answers `GET` with `200 {}` on a keep-alive
    /// connection and closes the connection after reading any `POST`,
    /// without answering (but answers the first `answered` `POST`s like a
    /// `GET`). Sends its port on `port`, then, once no connection came for
    /// a second, the number of `POST`s it dropped.
    private void dropAfterSendServer(Chan!int port, Chan!int posts)
    {
        dropAfterSendServerAnswering(port, posts, 0);
    }

    /// ditto
    private void dropAfterSendServerAnswering(Chan!int port, Chan!int posts, int answered)
    {
        import core.time : dur;
        import std.algorithm.searching : startsWith;
        import std.socket : InternetAddress, Socket, SocketOption, SocketOptionLevel, SocketSet, TcpSocket;
        import std.string : indexOf;
        auto listener = new TcpSocket;
        scope (exit) listener.close();
        listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        listener.listen(8);
        port.put((cast(InternetAddress) listener.localAddress).port);
        int n;
        scope (exit) posts.put(n);
        for (;;)
        {
            auto ready = new SocketSet;
            ready.add(listener);
            // A GC pause interrupts `select` (-1): only 0 is a timeout.
            int picked;
            do
            {
                ready.reset();
                ready.add(listener);
                picked = Socket.select(ready, null, null, dur!"msecs"(1_000));
            }
            while (picked < 0);
            if (picked == 0) return;
            auto conn = listener.accept();
            scope (exit) conn.close();
            conn.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(2_000));
            string got;
            ubyte[4096] chunk;
            for (;;)
            {
                const head = got.indexOf("\r\n\r\n");
                if (head >= 0)
                {
                    // Every request here is small; a POST body (`{}` or a
                    // few bytes) comes with or right after its head.
                    const isPost = got.startsWith("POST");
                    got = null;
                    if (isPost && answered > 0) answered--;
                    else if (isPost)
                    {
                        n++;
                        break; // the connection drops after the send
                    }
                    conn.send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}");
                    continue;
                }
                const r = conn.receive(chunk[]);
                if (r <= 0) break;
                got ~= cast(const(char)[]) chunk[0 .. r];
            }
        }
    }
}

// #176: a completeJob whose connection drops after the request was sent is
// sent exactly as often as the attempt budget allows, not once more: the
// first attempt goes on the (reused) keep-alive connection, where libcurl
// would silently re-send it on a new connection.
version (Windows) {} else
unittest
{
    import std.conv : to;
    import std.exception : collectException;
    import camunda.clock : TestClock;
    import camunda.safeio : spawn;
    foreach (path; ["/jobs/2251799813690000/completion", "/jobs/2251799813690000/failure"])
    {
        auto port = Chan!int.make;
        auto posts = Chan!int.make;
        auto server = spawn(&dropAfterSendServer, port, posts);
        int p;
        port.take(p);
        auto t = new Transport(CamundaOptions.create
            .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:" ~ p.to!string)
            .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
            .withKey("CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS", "3")
            .withKey("CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS", "1")
            .withKey("CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS", "1")
            .withClock(new TestClock));
        // Warm up a keep-alive connection, so the command reuses it.
        t.requestJson("GET", "/topology", JSONValue.init, null);
        auto e = collectException(t.requestJson("POST", path, parseJSON(`{}`), null));
        t.close();
        int n;
        posts.take(n);
        server.join();
        assert(e !is null, path ~ ": the dropped command succeeded");
        // completeJob retries an unknown outcome up to the budget; an
        // unfenced failJob is not retried after it.
        const want = path[$ - 11 .. $] == "/completion" ? 3 : 1;
        assert(n == want, path ~ ": sent " ~ n.to!string ~ " times, want " ~ want.to!string);
    }
}

// #177: a job activation whose connection drops after the request was sent
// fails with a network error, so the worker's poll loop sees it and backs
// off. libcurl re-sends it once on a new connection (see #195 and
// `needsSingleSend`); when that send is dropped too, the error reaches the
// caller.
version (Windows) {} else
unittest
{
    import std.conv : to;
    import std.exception : collectException;
    import camunda.clock : TestClock;
    import camunda.safeio : spawn;
    auto port = Chan!int.make;
    auto posts = Chan!int.make;
    auto server = spawn(&dropAfterSendServerAnswering, port, posts, 1);
    int p;
    port.take(p);
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:" ~ p.to!string)
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withKey("CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS", "1")
        .withClock(new TestClock));
    // Warm up a keep-alive long-poll connection (each pool has its own
    // cache, #223), so the next activation reuses it.
    t.requestJson("POST", "/jobs/activation",
        parseJSON(`{"type":"t","maxJobsToActivate":1,"timeout":1000}`), null);
    auto e = collectException(t.requestJson("POST", "/jobs/activation",
        parseJSON(`{"type":"t","maxJobsToActivate":1,"timeout":1000}`), null));
    t.close();
    int n;
    posts.take(n);
    server.join();
    assert(e !is null, "the dropped activation succeeded");
    assert(n == 2, "activation sent " ~ n.to!string ~ " times, want 2 (one re-send on a new connection)");
}

version (Windows) {} else version (unittest)
{
    /// Stale keep-alive server for #195: answers every request with
    /// `200 {"jobs":[]}`, but closes a connection that already served a
    /// request as soon as the next request arrives on it, without reading
    /// it (the race of an idle connection the server closes just as the
    /// client reuses it). Sends its port on `port`, then, once no
    /// connection came for a second, the number of `POST`s it answered.
    private void staleReuseServer(Chan!int port, Chan!int posts)
    {
        import core.time : dur;
        import std.algorithm.searching : startsWith;
        import std.socket : InternetAddress, Socket, SocketOption, SocketOptionLevel, SocketSet, TcpSocket;
        import std.string : indexOf;
        auto listener = new TcpSocket;
        scope (exit) listener.close();
        listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        listener.listen(8);
        port.put((cast(InternetAddress) listener.localAddress).port);
        int n;
        scope (exit) posts.put(n);
        for (;;)
        {
            auto ready = new SocketSet;
            ready.add(listener);
            // A GC pause interrupts `select` (-1): only 0 is a timeout.
            int picked;
            do
            {
                ready.reset();
                ready.add(listener);
                picked = Socket.select(ready, null, null, dur!"msecs"(1_000));
            }
            while (picked < 0);
            if (picked == 0) return;
            auto conn = listener.accept();
            scope (exit) conn.close();
            conn.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(2_000));
            string got;
            ubyte[4096] chunk;
            bool served;
            for (;;)
            {
                const head = got.indexOf("\r\n\r\n");
                if (head >= 0)
                {
                    if (served) break; // reused: drop it unread
                    if (got.startsWith("POST")) n++;
                    got = null;
                    served = true;
                    enum body_ = `{"jobs":[]}`;
                    conn.send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\n\r\n" ~ body_);
                    continue;
                }
                const r = conn.receive(chunk[]);
                if (r <= 0) break;
                got ~= cast(const(char)[]) chunk[0 .. r];
            }
        }
    }
}

// #195: a job activation sent on a kept-alive connection that the server
// closed without reading the request (an idle connection closed just as
// the worker reuses it) goes out again on a new connection and succeeds.
// Failing it would show the worker a transport error the server never
// caused, and the poll loop would back off for nothing.
version (Windows) {} else
unittest
{
    import std.conv : to;
    import camunda.clock : TestClock;
    import camunda.safeio : spawn;
    auto port = Chan!int.make;
    auto posts = Chan!int.make;
    auto server = spawn(&staleReuseServer, port, posts);
    int p;
    port.take(p);
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:" ~ p.to!string)
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withKey("CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS", "1")
        .withClock(new TestClock));
    // Warm up a keep-alive long-poll connection (each pool has its own
    // cache, #223), so the activation reuses it.
    t.requestJson("POST", "/jobs/activation",
        parseJSON(`{"type":"t","maxJobsToActivate":1,"timeout":1000}`), null);
    Exception e;
    try t.requestJson("POST", "/jobs/activation",
        parseJSON(`{"type":"t","maxJobsToActivate":1,"timeout":1000}`), null);
    catch (Exception x) e = x;
    // The re-send happens inside the one admitted transfer: it holds exactly
    // one long-poll pool slot and gives it back once (#199).
    const lp = t.longPollPoolState();
    t.close();
    int n;
    posts.take(n);
    server.join();
    assert(e is null, "the activation failed on a stale connection: " ~ (e is null ? "" : e.msg));
    assert(n == 2, "activations answered " ~ n.to!string ~ " times, want 2 (warm-up and re-send)");
    assert(lp.inFlight == 0, "activation left " ~ lp.inFlight.to!string ~ " long-poll slots held");
    assert(lp.open <= 1, "activation counted " ~ lp.open.to!string ~ " open long-poll connections");
}

// activate.auth-backoff is client-scoped: one worker's 401/403 closes the
// window for every worker of the client (one probe per window), and any
// successful request clears it for all of them.
unittest
{
    import camunda.clock : TestClock;
    auto clock = new TestClock;
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withClock(clock));
    assert(t.authStep(AuthEvent.probe).probeAllowed);
    assert(t.authStep(AuthEvent.rejected).waitMs == 2_000);
    // Another worker of the same client is held for the rest of the window.
    clock.advance(500);
    const held = t.authStep(AuthEvent.probe);
    assert(!held.probeAllowed && held.waitMs == 1_500);
    // A success on any request reopens it for all.
    t.recordOutcome(null);
    assert(t.authStep(AuthEvent.probe).probeAllowed);
    // The window doubles per rejection in a row.
    t.authStep(AuthEvent.rejected);
    assert(t.authStep(AuthEvent.rejected).waitMs == 4_000);
}

// Only a confirmed 2xx clears the auth window: a logical success without
// one (a job command done on retry after a 404 / fenced 409) does not.
// `authWindowOpen` reports the window without taking the probe.
unittest
{
    import camunda.clock : TestClock;
    auto clock = new TestClock;
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withClock(clock));
    assert(t.authWindowOpen());
    t.authStep(AuthEvent.rejected);
    assert(!t.authWindowOpen());
    t.recordOutcome(null, false);
    assert(!t.authWindowOpen());
    assert(!t.authStep(AuthEvent.probe).probeAllowed);
    t.recordOutcome(null);
    assert(t.authWindowOpen());
}

version (unittest)
{
    /// A keep-alive HTTP/1.1 server on one thread: answers every request
    /// `{}` after `latencyMs`, keeps each connection open, and when `quit`
    /// has a value puts its accepted connections and peak concurrent
    /// requests on `stats` (two values).
    private void keepAliveServer(int latencyMs, Chan!int port, Chan!int stats, Chan!int quit)
    {
        import std.algorithm.searching : countUntil;
        import std.conv : to;
        import std.socket : TcpSocket, InternetAddress, SocketSet, Socket;
        import std.string : indexOf, toLower;
        import core.time : msecs;
        static struct Conn { Socket s; char[] buf; long[] due; }
        auto listener = new TcpSocket();
        scope (exit) listener.close();
        listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        listener.listen(512);
        port.put((cast(InternetAddress) listener.localAddress).port);
        Conn[] conns;
        int accepted, peak;
        auto ready = new SocketSet;
        for (;;)
        {
            int q;
            if (quit.tryTake(q)) break;
            ready.reset();
            ready.add(listener);
            foreach (ref c; conns) if (c.s !is null) ready.add(c.s);
            // An interrupted select (a GC pause signals every thread) leaves
            // the sets undefined: a stale listener bit would block in accept.
            if (Socket.select(ready, null, null, 2.msecs) < 0) continue;
            if (ready.isSet(listener))
            {
                conns ~= Conn(listener.accept());
                accepted++;
            }
            const now = monoNowMs;
            int open;
            foreach (ref c; conns)
            {
                if (c.s is null) continue;
                if (ready.isSet(c.s))
                {
                    char[8192] chunk;
                    const n = c.s.receive(chunk[]);
                    if (n <= 0) { c.s.close(); c.s = null; continue; }
                    c.buf ~= chunk[0 .. n];
                }
                for (;;) // complete requests in the buffer
                {
                    const end = c.buf.indexOf("\r\n\r\n");
                    if (end < 0) break;
                    long len;
                    foreach (line; c.buf[0 .. end].toLower.idup.splitLines)
                        if (line.length > 15 && line[0 .. 15] == "content-length:") len = line[15 .. $].strip.to!long;
                    if (c.buf.length < end + 4 + len) break;
                    c.buf = c.buf[end + 4 + len .. $].dup;
                    c.due ~= now + latencyMs;
                }
                while (c.due.length && c.due[0] <= now)
                {
                    c.s.send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}");
                    c.due = c.due[1 .. $];
                }
                open += cast(int) c.due.length;
            }
            if (open > peak) peak = open;

        }
        foreach (ref c; conns) if (c.s !is null) c.s.close();
        stats.put(accepted);
        stats.put(peak);
    }

    private string[] splitLines(string s)
    {
        import std.string : splitLines;
        return s.splitLines;
    }

    private string strip(string s)
    {
        import std.string : strip;
        return s.strip;
    }

    private void createLoop(ThreadSafe!Transport t, int calls, Chan!int done)
    {
        int ok;
        foreach (_; 0 .. calls)
        {
            try
            {
                t.get.requestJson("POST", "/process-instances", JSONValue.emptyObject, null);
                ok++;
            }
            catch (Exception) {}
        }
        done.put(ok);
    }
}

// #199 (transport.reuse / transport.capacity): concurrent createProcessInstance
// calls are admitted through the transport pool and reuse its keep-alive
// connections: never more connections than the cap, nor more calls in flight
// on the wire, and every call succeeds (BLOCK waits in the kernel).
version (Windows) {} else
unittest
{
    import std.conv : to;
    import camunda.safeio : spawn;
    auto port = Chan!int.make;
    auto stats = Chan!int.make;
    auto quit = Chan!int.make;
    auto server = spawnBackground(&keepAliveServer, 20, port, stats, quit);
    int p;
    port.take(p);
    CamundaOptions o;
    o.config = [
        "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
        "CAMUNDA_AUTH_STRATEGY": "NONE",
        "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "4",
        "CAMUNDA_SDK_HTTP_POOL_OVERFLOW": "BLOCK",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "30000",
        "CAMUNDA_SDK_BACKPRESSURE_PROFILE": "LEGACY",
    ];
    auto t = new Transport(o);
    auto done = Chan!int.make;
    enum threads = 8, each = 10;
    JoinHandle[threads] hs;
    foreach (ref h; hs) h = spawn(&createLoop, t.threadSafe, each, done);
    int ok;
    foreach (_; 0 .. threads)
    {
        int n;
        done.take(n);
        ok += n;
    }
    foreach (ref h; hs) h.join();
    const st = t.poolState;
    t.close();
    quit.put(1);
    server.join();
    int accepted, peak;
    stats.take(accepted);
    stats.take(peak);
    assert(ok == threads * each, "calls failed: " ~ ok.to!string ~ " accepted " ~ accepted.to!string ~ " peak " ~ peak.to!string ~ " " ~ st.to!string);
    assert(st.cap == 4 && st.connections == 4 && st.inFlight == 0 && st.open <= 4, st.to!string);
    assert(peak <= 4, "peak on the wire " ~ peak.to!string ~ " over the cap");
    // Reuse needs libcurl's pre-send hook (7.80+). Without it a single-send
    // create goes out on a fresh connection every time (curlio.d), so
    // there only the wire cap is checked, plus the fresh-connection fallback.
    import camunda.http : sendDeadlineEnforceable;
    if (sendDeadlineEnforceable())
        assert(accepted <= 4, accepted.to!string ~ " connections for a cap of 4: not reused");
    else
        assert(accepted == threads * each, accepted.to!string ~ " connections: expected one fresh connection per create");
}


// #199 (transport.reuse): a createProcessInstance sent on a warmed
// keep-alive connection that drops without an answer goes out once and
// ends as `OutcomeUnknownException`: libcurl never re-sends it.
version (Windows) {} else
unittest
{
    import std.conv : to;
    import std.exception : collectException;
    import camunda.errors : OutcomeUnknownException;
    auto port = Chan!int.make;
    auto posts = Chan!int.make;
    auto server = spawnBackground(&dropAfterSendServer, port, posts);
    int p;
    port.take(p);
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:" ~ p.to!string)
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withKey("CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", "1"));
    // Warm up a keep-alive connection, so the create can reuse it.
    t.requestJson("GET", "/topology", JSONValue.init, null);
    auto e = collectException!OutcomeUnknownException(
        t.requestJson("POST", "/process-instances", parseJSON(`{}`), null));
    t.close();
    int n;
    posts.take(n);
    server.join();
    assert(e !is null, "a create dropped after sending did not end as outcome unknown");
    assert(e.attempts == 1, e.attempts.to!string ~ " attempts");
    assert(n == 1, "the dropped create was sent " ~ n.to!string ~ " times");
}

// #200: a request waiting for its OAuth headers (here blocked on the token
// fetch) is ended by `sweepCancelled` as never sent, exactly once, and is
// not dispatched when authentication returns.
unittest
{
    import camunda.safeio : monoNowMs;
    import core.atomic : atomicLoad, atomicStore;
    static final class Flag : RetryCancellation
    {
        private shared bool on;
        override bool retryCancelled() { return atomicLoad(on); }
    }
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:1")
        .withKey("CAMUNDA_AUTH_STRATEGY", "OAUTH")
        .withKey("CAMUNDA_CLIENT_ID", "id")
        .withKey("CAMUNDA_CLIENT_SECRET", "secret")
        .withKey("CAMUNDA_OAUTH_URL", "http://127.0.0.1:1/token")
        .withKey("CAMUNDA_OAUTH_CACHE_DIR", ""));
    scope (exit) t.close();
    auto started = Chan!int.make;
    auto gate = Chan!int.make;
    t.auth.tokenPerformOverride = (HttpRequest) @safe {
        started.put(1);
        int v;
        gate.takeFor(v, 10_000);
        HttpResponse r;
        r.status = 200;
        r.body_ = `{"access_token":"tok","expires_in":3600}`;
        return r;
    };
    auto cancel = new Flag;
    auto ch = Chan!HttpResult.make;
    t.submitJson("POST", "/jobs/activation", "{}", ChanSink.of(ch), 5, true, 0, long.max, cancel);
    int v;
    assert(started.takeFor(v, 10_000), "the token fetch did not start");
    atomicStore(cancel.on, true);
    const start = monoNowMs;
    t.sweepCancelled();
    HttpResult r;
    assert(ch.takeFor(r, 10) && r.tag == 5 && r.notSent, "not ended by the sweep: " ~ r.error);
    assert(monoNowMs - start < 1_000);
    gate.put(1); // authentication returns
    assert(!ch.takeFor(r, 300), "ended twice, or dispatched after the sweep: " ~ r.error);
}

// #200: a request the preparation thread has claimed for dispatch but not
// yet handed to its pool is in neither the auth tracking nor a pool queue;
// `sweepCancelled` waits for that hand-off, so the cancelled request still
// ends as not sent from the sweep, exactly once.
unittest
{
    import camunda.safeio : sleepMs;
    import core.atomic : atomicLoad, atomicStore;
    static final class Flag : RetryCancellation
    {
        private shared bool on;
        override bool retryCancelled() { return atomicLoad(on); }
    }
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:1")
        .withKey("CAMUNDA_AUTH_STRATEGY", "OAUTH")
        .withKey("CAMUNDA_CLIENT_ID", "id")
        .withKey("CAMUNDA_CLIENT_SECRET", "secret")
        .withKey("CAMUNDA_OAUTH_URL", "http://127.0.0.1:1/token")
        .withKey("CAMUNDA_OAUTH_CACHE_DIR", ""));
    scope (exit) t.close();
    t.auth.tokenPerformOverride = (HttpRequest) {
        HttpResponse r;
        r.status = 200;
        r.body_ = `{"access_token":"tok","expires_in":3600}`;
        return r;
    };
    auto entered = Chan!int.make;
    auto gate = Chan!int.make;
    t.beforeDispatchHook = () {
        entered.put(1);
        int g;
        gate.takeFor(g, 10_000);
    };
    auto cancel = new Flag;
    auto ch = Chan!HttpResult.make;
    t.submitJson("POST", "/jobs/activation", "{}", ChanSink.of(ch), 6, true, 0, long.max, cancel);
    int v;
    assert(entered.takeFor(v, 10_000), "the request was not claimed for dispatch");
    atomicStore(cancel.on, true);
    static void sweeper(ThreadSafe!Transport tt, Chan!int done) { tt.get.sweepCancelled(); done.put(1); }
    auto done = Chan!int.make;
    auto h = spawnBackground(&sweeper, t.threadSafe, done);
    scope (exit) h.join(false);
    sleepMs(100);
    assert(!done.tryTake(v), "the sweep returned while the request was being handed to its pool");
    gate.put(1); // the hand-off completes
    assert(done.takeFor(v, 10_000), "the sweep did not return");
    HttpResult r;
    assert(ch.takeFor(r, 10) && r.tag == 6 && r.notSent, "not ended by the sweep: " ~ r.error);
    assert(!ch.takeFor(r, 300), "ended twice: " ~ r.error);
}

version (unittest)
{
    /// Calls `close` on the delivering thread and records that it returned.
    private final class CloseCallingSink : HttpSink
    {
        import core.atomic : atomicStore;
        private Transport t;
        shared bool returned;
        shared string error;
        this(Transport t) { this.t = t; }
        override void deliver(HttpResult result)
        {
            atomicStore(error, result.error);
            t.close();
            atomicStore(returned, true);
        }
    }

    private Transport unreachableOAuthTransport()
    {
        return new Transport(CamundaOptions.create
            .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:1")
            .withKey("CAMUNDA_AUTH_STRATEGY", "OAUTH")
            .withKey("CAMUNDA_CLIENT_ID", "id")
            .withKey("CAMUNDA_CLIENT_SECRET", "secret")
            .withKey("CAMUNDA_OAUTH_URL", "http://127.0.0.1:1/token")
            .withKey("CAMUNDA_OAUTH_CACHE_DIR", "unused-cache-dir"));
    }

    private void closeOn(ThreadSafe!Transport t, Chan!int done)
    {
        t.get.close();
        done.put(1);
    }
}

// A rejection callback that calls `close` while a close is in progress (on
// the closing thread) returns at once, and the first close completes: no
// close holds `_closeLock` while it runs a callback.
unittest
{
    import camunda.safeio : monoNowMs;
    import core.atomic : atomicLoad;
    auto t = unreachableOAuthTransport();
    auto io = new BlockingCacheIo(true, true);
    scope (exit) io.release();
    t.auth.diskCacheIo = io;
    // The first request holds the preparation thread in a cache read; the
    // second stays queued behind it and is rejected by `close`.
    auto ch = Chan!HttpResult.make;
    t.submitJson("POST", "/jobs/1/completion", "{}", ChanSink.of(ch), 1);
    const deadline = monoNowMs + 10_000;
    while (atomicLoad(io.reads) == 0 && monoNowMs < deadline) { int v; Chan!int.make.takeFor(v, 5); }
    assert(atomicLoad(io.reads) == 1, "the cache read did not start");
    auto sink = new CloseCallingSink(t);
    t.submitJson("POST", "/jobs/2/completion", "{}", ThreadSafe!HttpSink.assumeThreadSafe(sink), 2);
    auto done = Chan!int.make;
    auto h = spawnBackground(&closeOn, ThreadSafe!Transport.assumeThreadSafe(t), done);
    int v;
    assert(done.takeFor(v, 10_000), "close deadlocked on a rejection callback that calls close");
    h.join(false);
    assert(atomicLoad(sink.returned), "the nested close did not return");
    assert(atomicLoad(sink.error) == engineClosedError, "not rejected: " ~ atomicLoad(sink.error));
}

// An OAuth failure callback (on the preparation thread, which close joins)
// that calls `close` while a close is in progress returns at once, and the
// first close completes.
unittest
{
    import core.atomic : atomicLoad;
    auto t = unreachableOAuthTransport();
    auto entered = Chan!int.make;
    auto gate = Chan!int.make;
    t.beforeDispatchHook = () {
        entered.put(1);
        int g;
        gate.takeFor(g, 10_000);
    };
    auto sink = new CloseCallingSink(t);
    t.submitJson("POST", "/jobs/1/completion", "{}", ThreadSafe!HttpSink.assumeThreadSafe(sink), 1);
    int v;
    assert(entered.takeFor(v, 30_000), "the token request did not fail");
    auto done = Chan!int.make;
    auto h = spawnBackground(&closeOn, ThreadSafe!Transport.assumeThreadSafe(t), done);
    import camunda.safeio : sleepMs;
    while (!t.isClosed()) sleepMs(1); // the close is in progress
    gate.put(1); // deliver the OAuth failure; its callback calls close
    assert(done.takeFor(v, 10_000), "close deadlocked on an OAuth failure callback that calls close");
    h.join(false);
    assert(atomicLoad(sink.returned), "the nested close did not return");
    assert(atomicLoad(sink.error).length && atomicLoad(sink.error) != engineClosedError,
        "not an OAuth failure: " ~ atomicLoad(sink.error));
}

// Review (#200): `close` called first from a result callback on a pool
// reaper (a call rejected while it waited for a slot) must not join the
// reaper it runs on: it hands the shutdown to another thread and returns,
// and a `close` elsewhere then returns once everything has stopped.
unittest
{
    import camunda.safeio : Chan;
    import core.atomic : atomicLoad, atomicStore;
    static final class CloseOnReject : HttpSink
    {
        ThreadSafe!Transport t;
        Chan!bool returned;
        this(ThreadSafe!Transport t, Chan!bool c) { this.t = t; returned = c; }
        override void deliver(HttpResult r)
        {
            import camunda.pooladmission : reaperOfAny = onSomeReaper;
            assert(reaperOfAny, "not delivered on a pool reaper");
            t.get.close();
            returned.put(true);
        }
    }
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:9")
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withKey("CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", "1")
        .withKey("CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS", "30000"));
    const held = t._pool.admit(); // the queued call waits for this slot
    auto ch = Chan!bool.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new CloseOnReject(t.threadSafe, ch)); // fields fixed
    t.submitJson("POST", "/x", "{}", sink, 1, false, 100); // expires on the reaper
    bool ok;
    assert(ch.takeFor(ok, 10_000) && ok, "close on the reaper did not return");
    t.close(); // waits for the handed-off shutdown
    assert(t.isClosed);
}

// Review (#200): if the shutdown thread cannot start when a callback on a
// pool reaper calls `close`, the callback still returns at once (it never
// joins its own thread inline); the shutdown stays pending and the next
// `close` from another thread finishes it, after the callback has ended.
unittest
{
    import camunda.safeio : Chan;
    static final class CloseOnReject : HttpSink
    {
        ThreadSafe!Transport t;
        Chan!bool returned;
        this(ThreadSafe!Transport t, Chan!bool c) { this.t = t; returned = c; }
        override void deliver(HttpResult r)
        {
            t.get.close();
            returned.put(true);
        }
    }
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:9")
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withKey("CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", "1")
        .withKey("CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS", "30000"));
    t._failCloseSpawn = true;
    const held = t._pool.admit();
    auto ch = Chan!bool.make;
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(new CloseOnReject(t.threadSafe, ch)); // fields fixed
    t.submitJson("POST", "/x", "{}", sink, 1, false, 100); // expires on the reaper
    bool ok;
    assert(ch.takeFor(ok, 10_000) && ok, "close on the reaper did not return with no shutdown thread");
    t.close(); // takes over the pending shutdown
    assert(t.isClosed);
}

version (unittest)
{
    private void activateOnce(ThreadSafe!Transport t, Chan!int done)
    {
        int ok;
        try
        {
            t.get.requestJson("POST", "/jobs/activation",
                parseJSON(`{"type":"t","maxJobsToActivate":1,"timeout":1000}`), null);
            ok = 1;
        }
        catch (Exception) {}
        done.put(ok);
    }

    private Transport keepAliveTransport(int port, string maxConnections = "4")
    {
        import std.conv : to;
        CamundaOptions o;
        o.config = [
            "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ port.to!string,
            "CAMUNDA_AUTH_STRATEGY": "NONE",
            "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": maxConnections,
            "CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS": "1",
            "CAMUNDA_SDK_BACKPRESSURE_PROFILE": "LEGACY",
        ];
        return new Transport(o);
    }
}

// #223: each pool has its own connection cache. An ordinary call made while
// a long poll holds a socket reuses the ordinary pool's idle socket: no
// reconnect is counted, and the long poll never takes the ordinary socket.
version (Windows) {} else
unittest
{
    import std.conv : to;
    import camunda.safeio : sleepMs, spawn;
    auto port = Chan!int.make;
    auto stats = Chan!int.make;
    auto quit = Chan!int.make;
    auto server = spawnBackground(&keepAliveServer, 400, port, stats, quit);
    int p;
    port.take(p);
    auto t = keepAliveTransport(p);
    t.requestJson("GET", "/topology", JSONValue.init, null); // ordinary socket, now idle
    auto done = Chan!int.make;
    auto poll = spawn(&activateOnce, t.threadSafe, done);
    // Wait until the long poll holds its socket (the server holds the answer
    // 400 ms), so the ordinary call below overlaps it.
    foreach (_; 0 .. 500)
    {
        if (t._engine.pooledSocketsOpen(true) == 1) break;
        sleepMs(10);
    }
    const longPollSockets = t._engine.pooledSocketsOpen(true);
    t.requestJson("GET", "/topology", JSONValue.init, null);
    int ok;
    done.take(ok);
    poll.join();
    const st = t.poolState, lp = t.longPollPoolState;
    const ordinarySockets = t._engine.pooledSocketsOpen(false);
    t.close();
    quit.put(1);
    server.join();
    int accepted, peak;
    stats.take(accepted);
    stats.take(peak);
    assert(ok == 1, "the activation failed");
    assert(longPollSockets == 1, longPollSockets.to!string ~ " long-poll sockets during the poll");
    assert(ordinarySockets == 1, ordinarySockets.to!string ~ " ordinary sockets");
    assert(st.reconnects == 0 && st.open == 1 && st.lost == 0, "ordinary pool " ~ st.to!string);
    assert(lp.reconnects == 0 && lp.open == 1, "long-poll pool " ~ lp.to!string);
    assert(accepted == 2, accepted.to!string ~ " connections, want one per pool");
}

// #223: the socket limit holds per pool, also for fresh-connection
// transfers (libcurl caches those afterwards): with a cap of one,
// sequential fresh-connection requests leave at most one cached socket.
version (Windows) {} else
unittest
{
    import std.conv : to;
    auto port = Chan!int.make;
    auto stats = Chan!int.make;
    auto quit = Chan!int.make;
    auto server = spawnBackground(&keepAliveServer, 0, port, stats, quit);
    int p;
    port.take(p);
    auto engine = new HttpEngine(1, 1);
    scope (exit) engine.close();
    HttpRequest req;
    req.method = "POST";
    req.url = "http://127.0.0.1:" ~ p.to!string ~ "/v2/jobs/1/failure";
    req.body_ = "{}";
    req.timeoutMs = 5_000;
    req.pooled = true;
    req.freshConnection = true;
    foreach (i; 0 .. 4)
    {
        const r = engine.perform(req);
        assert(r.status == 200);
        const n = engine.pooledSocketsOpen(false);
        assert(n <= 1, "request " ~ i.to!string ~ " left " ~ n.to!string ~ " cached sockets for a cap of 1");
    }
    engine.close();
    quit.put(1);
    server.join();
    int accepted, peak;
    stats.take(accepted);
    stats.take(peak);
    assert(accepted == 4, accepted.to!string ~ " connections: fresh-connection requests reused one");
}

// #225: the long-poll budget covers two pools, but each pool's cache keeps
// only one pool's connections: with a per-pool cap of one and a budget of
// two, sequential fresh-connection long polls leave at most one socket.
version (Windows) {} else
unittest
{
    import std.conv : to;
    auto port = Chan!int.make;
    auto stats = Chan!int.make;
    auto quit = Chan!int.make;
    auto server = spawnBackground(&keepAliveServer, 0, port, stats, quit);
    int p;
    port.take(p);
    auto engine = new HttpEngine(1, 2);
    engine.limitLongPollSockets(1);
    scope (exit) engine.close();
    HttpRequest req;
    req.method = "POST";
    req.url = "http://127.0.0.1:" ~ p.to!string ~ "/v2/jobs/1/failure";
    req.body_ = "{}";
    req.timeoutMs = 5_000;
    req.pooled = true;
    req.longPoll = true;
    req.freshConnection = true;
    foreach (i; 0 .. 4)
    {
        const r = engine.perform(req);
        assert(r.status == 200);
        const n = engine.pooledSocketsOpen(true);
        assert(n <= 1, "long poll " ~ i.to!string ~ " left " ~ n.to!string ~ " cached sockets for a per-pool cap of 1");
    }
    engine.close();
    quit.put(1);
    server.join();
    int accepted, peak;
    stats.take(accepted);
    stats.take(peak);
    assert(accepted == 4, accepted.to!string ~ " connections: fresh-connection long polls reused one");
}

// #223: a refused dial acquires no socket: it reports no closed connection,
// and the pool's count of open connections stays what the cache holds.
version (Windows) {} else
unittest
{
    import std.conv : to;
    import std.socket : InternetAddress, TcpSocket;
    auto probe = new TcpSocket;
    probe.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
    const closedPort = (cast(InternetAddress) probe.localAddress).port;
    probe.close(); // nothing listens there now
    auto engine = new HttpEngine(2, 1);
    scope (exit) engine.close();
    auto results = Chan!HttpResult.make;
    HttpRequest req;
    req.url = "http://127.0.0.1:" ~ closedPort.to!string ~ "/v2/topology";
    req.timeoutMs = 5_000;
    req.pooled = true;
    engine.submit(req, ChanSink.of(results), 1);
    HttpResult r;
    results.take(r);
    assert(r.error.length && r.neverSent, r.error);
    assert(r.connectionGone == 0, "a refused dial reported a closed connection");
    assert(r.connectionsOpened == 0 && r.poolSockets <= 0, r.to!string);
    assert(engine.pooledSocketsOpen(false) == 0);
}

// #223: when the idle I/O thread retires it closes both pools' connection
// caches, and both pools report no idle connections afterwards.
version (Windows) {} else
unittest
{
    import std.conv : to;
    import camunda.safeio : sleepMs, spawn;
    auto port = Chan!int.make;
    auto stats = Chan!int.make;
    auto quit = Chan!int.make;
    auto server = spawnBackground(&keepAliveServer, 0, port, stats, quit);
    int p;
    port.take(p);
    auto t = keepAliveTransport(p);
    t.requestJson("GET", "/topology", JSONValue.init, null);
    auto done = Chan!int.make;
    auto poll = spawn(&activateOnce, t.threadSafe, done);
    int ok;
    done.take(ok);
    poll.join();
    assert(ok == 1);
    assert(t.poolState.open == 1 && t.longPollPoolState.open == 1);
    sleepMs(HttpEngine.idleExitMs + 1_500);
    const st = t.poolState, lp = t.longPollPoolState;
    const sockets = t._engine.pooledSocketsOpen(false) + t._engine.pooledSocketsOpen(true);
    t.close();
    quit.put(1);
    server.join();
    assert(st.open == 0 && st.idleStreams == 0, "ordinary pool after retire " ~ st.to!string);
    assert(lp.open == 0 && lp.idleStreams == 0, "long-poll pool after retire " ~ lp.to!string);
    assert(sockets == 0, sockets.to!string ~ " sockets left open after retire");
}

// transport.pool-rejected-command: a job command the full transport pool
// rejects locally (nothing sent) is retried with the contract backoff while
// the retry is sent before the lease deadline; an ordinary request fails at
// once (fake clock, FAIL_FAST pool of one).
unittest
{
    import camunda.clock : TestClock;
    import std.conv : to;
    import std.exception : collectException;
    import std.format : format;
    import camunda.http : sendHookMode, SendHookMode;
    import core.atomic : atomicLoad, atomicStore;
    foreach (scenario; ["admitted", "deadline", "ordinary", "late", "missing"])
    {
        // WinHTTP ignores the libcurl-only hook mode and always honours a
        // send deadline, so the missing-hook scenario does not apply there.
        version (Windows) if (scenario == "missing") continue;
        // The admitted retry has a latest send time: emulate the pre-send
        // hook so it goes out on libcurl 7.68-7.79 too.
        const savedHookMode = atomicLoad(sendHookMode);
        if (scenario == "admitted") atomicStore(sendHookMode, cast(int) SendHookMode.emulated);
        // libcurl < 7.80 without emulation: no pre-send hook at all.
        if (scenario == "missing") atomicStore(sendHookMode, cast(int) SendHookMode.missing);
        scope (exit) atomicStore(sendHookMode, savedHookMode);
        auto port = Chan!int.make;
        auto count = Chan!int.make;
        auto quit = Chan!int.make;
        auto server = spawnBackground(&statusThenOkServer, 500, 0, port, count, quit);
        bool joined;
        scope (exit) if (!joined) { quit.put(1); server.join(); }
        int p;
        port.take(p);
        auto clock = new TestClock(10_000);
        CamundaOptions o;
        o.config = [
            "CAMUNDA_REST_ADDRESS": "http://127.0.0.1:" ~ p.to!string,
            "CAMUNDA_AUTH_STRATEGY": "NONE",
            "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS": "1",
            "CAMUNDA_SDK_HTTP_POOL_OVERFLOW": "FAIL_FAST",
            "CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS": "100",
            "CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS": "2000",
        ];
        auto t = new Transport(o.withClock(clock));
        scope (exit) t.close();
        JobLease lease;
        lease.deadlineMs = 11_000;
        t.registerJobLease("1", lease);
        // The pool is full (a pending long poll) until the third try.
        t._pool.holdSlotForTest(true);
        int tries;
        afterAuthHook = (string) {
            if (++tries == 3 && scenario == "admitted") t._pool.holdSlotForTest(false);
            if (tries == 2 && scenario == "missing") t._pool.holdSlotForTest(false);
            // Slow authentication carries the pool retry past the lease.
            if (tries == 2 && scenario == "late")
            {
                t._pool.holdSlotForTest(false);
                clock.advance(1_000);
            }
        };
        scope (exit) afterAuthHook = null;
        Exception err;
        if (scenario == "ordinary")
            err = collectException(t.requestJson("POST", "/process-instances", JSONValue.emptyObject, null));
        else
            err = collectException(t.requestJson("POST", "/jobs/1/completion", JSONValue.emptyObject, null));
        quit.put(1);
        server.join();
        joined = true;
        int sent;
        count.take(sent);
        final switch (scenario)
        {
        case "admitted":
            assert(err is null, err is null ? "" : err.msg);
            assert(tries == 3 && sent == 1, format("%s tries, %s sent", tries, sent));
            assert(clock.nowMs == 10_300, clock.nowMs.to!string); // 100 + 200 ms backoff
            break;
        case "deadline":
            // Retries at 10_100, 10_300, 10_700; the next (800 ms) would land
            // past the 11_000 deadline.
            assert(cast(PoolRejectedException) err !is null, err is null ? "no error" : err.msg);
            assert(isJobCommandFailureFor(err, "1"));
            assert(tries == 4 && sent == 0, format("%s tries, %s sent", tries, sent));
            assert(clock.nowMs == 10_700, clock.nowMs.to!string);
            break;
        case "late":
            // The retry is not sent after the lease deadline; the
            // rejection is what is reported.
            assert(cast(PoolRejectedException) err !is null, err is null ? "no error" : err.msg);
            assert(isJobCommandFailureFor(err, "1"));
            assert(tries == 2 && sent == 0, format("%s tries, %s sent", tries, sent));
            break;
        case "missing":
            // The retry cannot carry its send deadline without the hook:
            // the missing-hook error, not the pool rejection, is reported.
            {
                import camunda.retry : sendHookMissingReason;
                auto sde = cast(SendDeadlineException) err;
                assert(sde !is null, err is null ? "no error" : typeid(err).name ~ ": " ~ err.msg);
                assert(sendHookMissingReason(sde) !is null, sde.msg);
                assert(isJobCommandFailureFor(err, "1"));
                assert(tries == 2 && sent == 0, format("%s tries, %s sent", tries, sent));
            }
            break;
        case "ordinary":
            assert(cast(PoolRejectedException) err !is null, err is null ? "no error" : err.msg);
            assert(tries == 1 && sent == 0 && clock.nowMs == 10_000, format("%s tries, %s sent", tries, sent));
            break;
        }
    }
}

// #225: creations that await completion never take job activation
// capacity. With one long-poll slot, a create waiting for its process to
// complete leaves the activation of the job that process waits for (and
// that job's completion) free to go out.
version (Windows) {} else
version (unittest)
{
    /// Holds every awaited create until a job completion arrives; answers
    /// activations and completions at once.
    private void awaitingCreateServer(Chan!int port, Chan!int done)
    {
        import core.time : dur;
        import std.algorithm.searching : canFind, startsWith;
        import std.conv : to;
        import std.socket : InternetAddress, Socket, SocketSet, TcpSocket;
        import std.string : indexOf, toLower;
        auto listener = new TcpSocket;
        scope (exit) listener.close();
        listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        listener.listen(8);
        port.put((cast(InternetAddress) listener.localAddress).port);
        static struct Conn { Socket s; string buf; }
        Conn[] conns;
        Socket[] held; // creates waiting for the completion
        bool completed;
        scope (exit) foreach (ref c; conns) c.s.close();
        const until = monoNowMs + 20_000;
        while (monoNowMs < until)
        {
            auto ready = new SocketSet;
            ready.add(listener);
            foreach (ref c; conns) ready.add(c.s);
            if (Socket.select(ready, null, null, dur!"msecs"(100)) <= 0) continue;
            if (ready.isSet(listener)) conns ~= Conn(listener.accept());
            foreach (ref c; conns)
            {
                if (!ready.isSet(c.s)) continue;
                ubyte[4096] chunk;
                const r = c.s.receive(chunk[]);
                if (r <= 0) continue;
                c.buf ~= cast(const(char)[]) chunk[0 .. r];
                for (;;)
                {
                    const head = c.buf.indexOf("\r\n\r\n");
                    if (head < 0) break;
                    long len;
                    const lower = c.buf[0 .. head].toLower;
                    const at = lower.indexOf("content-length:");
                    if (at >= 0)
                    {
                        auto rest = lower[at + 15 .. $];
                        const end = rest.indexOf("\r\n");
                        import std.string : strip;
                        len = (end < 0 ? rest : rest[0 .. end]).strip.to!long;
                    }
                    if (c.buf.length < head + 4 + len) break;
                    const req = c.buf[0 .. head];
                    c.buf = c.buf[head + 4 + len .. $];
                    if (req.startsWith("POST") && req.canFind("/process-instances"))
                    {
                        if (completed) c.s.send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}");
                        else held ~= c.s;
                    }
                    else if (req.canFind("/jobs/activation"))
                        c.s.send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\n\r\n{\"jobs\":[]}");
                    else
                    {
                        completed = true;
                        c.s.send("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n");
                        foreach (h; held)
                            h.send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}");
                        held = null;
                    }
                }
            }
            int x;
            if (done.tryTake(x)) return;
        }
    }

    private void awaitedCreator(ThreadSafe!Transport t, Chan!string out_)
    {
        try
        {
            t.get.requestJson("POST", "/process-instances",
                parseJSON(`{"processDefinitionId":"p","awaitCompletion":true}`), null);
            out_.put("completed");
        }
        catch (Exception e) out_.put(e.msg);
    }
}

version (Windows) {} else
unittest
{
    import std.conv : to;
    import camunda.clock : TestClock;
    import camunda.safeio : sleepMs, spawn;
    auto port = Chan!int.make;
    auto done = Chan!int.make;
    auto server = spawn(&awaitingCreateServer, port, done);
    scope (exit) server.join();
    scope (exit) done.put(1);
    int p;
    port.take(p);
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://127.0.0.1:" ~ p.to!string)
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withKey("CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS", "1")
        .withKey("CAMUNDA_SDK_HTTP_MAX_LONG_POLLS", "1")
        .withKey("CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS", "2000")
        .withClock(new TestClock));
    scope (exit) t.close();
    auto res = Chan!string.make;
    auto creator = spawn(&awaitedCreator, t.threadSafe, res);
    scope (exit) creator.join();
    const until = monoNowMs + 5_000;
    while (t.awaitCompletionPoolState.inFlight == 0 && monoNowMs < until) sleepMs(1);
    assert(t.awaitCompletionPoolState.inFlight == 1, "the awaited create is not in flight");
    // The create holds its slot; the worker still activates and completes.
    t.requestJson("POST", "/jobs/activation",
        parseJSON(`{"type":"t","maxJobsToActivate":1,"timeout":1000}`), null);
    t.requestJson("POST", "/jobs/1/completion", parseJSON(`{}`), null);
    string msg;
    res.take(msg);
    assert(msg == "completed", msg);
}
