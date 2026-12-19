/// The primary entry point of the SDK.
module camunda.client;

@safe:

import camunda.auth;
import camunda.backpressure;
import camunda.clock;
import camunda.config;
import camunda.errors;
import camunda.eventual;
import camunda.generated;
import camunda.jsonx;
import camunda.http : HttpResponse;
import camunda.multipart;
import camunda.safeio : ThreadSafe, readBytes;
import camunda.transport;
import camunda.version_ : sdkUserAgent, sdkVersion;
import camunda.worker;
import std.json;
import std.path : baseName;

public import camunda.transport : CamundaOptions;

/// The Camunda 8 Orchestration Cluster SDK — synchronous client.
///
/// Mixes in the generated flat facade (`GeneratedOperations`) so every REST
/// operation is a method on this type. Curated helpers (`topology`,
/// `deployResources`, `createJobWorker`, `eventual`) sit on top.
///
/// Thread-safe once configured, like its `Transport` (its only state): one
/// client may serve every thread in a process. Hand it to another thread
/// with `threadSafe`.
final class CamundaClient
{
    mixin GeneratedOperations generatedOps;
    alias createProcessInstance = generatedOps.createProcessInstance;

    /// `createProcessInstance` with a per-call `retryUnknownOutcome` that
    /// wins over the client setting and `CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME`
    /// (#168). Off: an unknown outcome (a 5xx other than 503, a timeout or reset
    /// after sending) raises `OutcomeUnknownException` after one attempt.
    /// On: a retryable unknown outcome (502, 504, a timeout or reset after
    /// sending) is resent within the attempt budget, and the instance may then
    /// be created more than once; a 500, 501 or 505 still raises
    /// `OutcomeUnknownException` at once.
    CreateProcessInstanceResult createProcessInstance(ProcessInstanceCreationInstruction body_,
        bool retryUnknownOutcome)
    {
        return withRetryUnknownOutcome(retryUnknownOutcome, () => generatedOps.createProcessInstance(body_));
    }

    /// Run `op` with `retryUnknownOutcome` overridden for the calls it makes
    /// on this thread (see `createProcessInstance`).
    T withRetryUnknownOutcome(T)(bool on, scope T delegate() @safe op)
    {
        import camunda.transport : tlsOverride = withRetryUnknownOutcome;
        return tlsOverride!T(on, op);
    }

    /// Run `op` with `retryInitiationBackpressure` overridden for the
    /// initiating calls it makes on this thread (#171): `createProcessInstance`,
    /// `deployResources`, `publishMessage`, `broadcastSignal`. It wins over
    /// the client setting and `CAMUNDA_SDK_INITIATION_RETRY_BACKPRESSURE`.
    /// Off: the first 429 / 503 raises `BackpressureException` (earlier
    /// attempts that failed before sending still count; after an earlier
    /// unknown outcome it raises `OutcomeUnknownException` instead).
    /// On: it is retried with the `CAMUNDA_SDK_HTTP_RETRY_*` backoff and budget.
    T withRetryInitiationBackpressure(T)(bool on, scope T delegate() @safe op)
    {
        import camunda.transport : tlsOverride = withRetryInitiationBackpressure;
        return tlsOverride!T(on, op);
    }

    private Transport _t;

    this(CamundaOptions options)
    {
        _t = new Transport(options);
    }

    /// This client as a value other threads may hold (`spawn` arguments,
    /// job worker handler threads).
    ThreadSafe!CamundaClient threadSafe()
    {
        // Sound: the only state is `_t`, a thread-safe `Transport`; the
        // generated operations and helpers keep no state of their own.
        return ThreadSafe!CamundaClient.assumeThreadSafe(this);
    }

    static CamundaClient fromEnv()
    {
        return new CamundaClient(CamundaOptions.create);
    }

    static CamundaClient fromEnv(string[string] overrides)
    {
        CamundaOptions o;
        o.config = overrides;
        return new CamundaClient(o);
    }

    static CamundaClient create(CamundaOptions options)
    {
        return new CamundaClient(options);
    }

    /// Shut the client down (see `Transport.close`): requests still queued
    /// or in flight end with a `CamundaException`, later ones throw, and
    /// every I/O thread the client started has been joined when this
    /// returns. Stop the client's job workers first (`run` returns once a
    /// worker has stopped): a handler still running afterwards gets the
    /// same exception from every call. Idempotent.
    void close() { _t.close(); }

    /// The shared transport (also usable on its own via `camunda.runtime`).
    Transport transport() { return _t; }
    const(CamundaConfig) config() const { return _t.config; }
    Clock clock() { return _t.clock; }
    Authentication auth() { return _t.auth; }
    BackpressureState backpressureState() const { return _t.backpressureState; }

    /// Fetch the cluster topology.
    TopologyResponse topology()
    {
        return getTopologyOp();
    }

    /// Deploy one or more resources (BPMN, DMN, forms) from local file paths.
    DeploymentResult deployResources(string[] paths, string tenantId = null)
    {
        if (!paths.length)
            throw new ConfigException("deployResources() requires at least one file path.");
        return createDeploymentMultipart(paths, tenantId.length ? tenantId : effectiveDefaultTenant);
    }

    /// Tenant identifier the Camunda Java client uses when none is configured.
    enum string defaultTenantIdentifier = "<default>";

    /// The configured default tenant (`CAMUNDA_DEFAULT_TENANT_ID`), or
    /// `<default>` when none is configured.
    string effectiveDefaultTenant() const
    {
        return config.defaultTenantId.length ? config.defaultTenantId : defaultTenantIdentifier;
    }

    /// `body_` with the effective default tenant as `tenantId`, unless it is
    /// already set. Applied by every generated operation whose
    /// JSON body has an optional top-level `tenantId` (derived from the spec).
    JSONValue withDefaultTenant(JSONValue body_)
    {
        const tenant = effectiveDefaultTenant;
        if (body_.type != JSONType.object) return body_;
        if (auto t = "tenantId" in body_.objectNoRef)
            if (t.type != JSONType.null_) return body_;
        JSONValue copy = emptyObject();
        foreach (k, v; body_.objectNoRef) copy[k] = v;
        copy["tenantId"] = tenant;
        return copy;
    }

    /// `withDefaultTenant` for a union body: applied only when `body_` is the
    /// tenant-bearing variant, i.e. it carries every required property of one
    /// of `variants` (e.g. suspension by `processDefinitionId`, not by key).
    JSONValue withDefaultTenantFor(JSONValue body_, const string[][] variants)
    {
        if (body_.type != JSONType.object) return body_;
        foreach (keys; variants)
        {
            bool all = true;
            foreach (k; keys)
            {
                auto v = k in body_.objectNoRef;
                if (v is null || v.type == JSONType.null_) { all = false; break; }
            }
            if (all) return withDefaultTenant(body_);
        }
        return body_;
    }

    /// `activateJobs` body with `tenantIds: [<effective default tenant>]` when
    /// `tenantFilter` is `PROVIDED` or unset and no tenant ids are given
    /// (absent, null, empty or not an array). With `ASSIGNED` the body is
    /// left alone.
    JSONValue withDefaultJobTenants(JSONValue body_)
    {
        if (body_.type != JSONType.object) return body_;
        if (auto f = "tenantFilter" in body_.objectNoRef)
            if (f.type == JSONType.string && f.str != "PROVIDED") return body_;
        if (auto t = "tenantIds" in body_.objectNoRef)
            if (t.type == JSONType.array && t.arrayNoRef.length) return body_;
        JSONValue copy = emptyObject();
        foreach (k, v; body_.objectNoRef)
            if (k != "tenantIds") copy[k] = v;
        copy["tenantIds"] = JSONValue([effectiveDefaultTenant]);
        return copy;
    }

    /// A file to upload with `createDocuments` (bytes already in memory).
    static struct DocumentUpload
    {
        string fileName;
        const(ubyte)[] bytes;
        /// MIME type; guessed from `fileName` when empty.
        string contentType;
        /// Optional per-document metadata (`metadataList[i]`).
        DocumentMetadata metadata;
    }

    /// Upload a document from a local file (`POST /documents`, multipart `file`).
    /// `contentType` is guessed from the extension when empty.
    DocumentReference createDocument(string path, string contentType = null, string storeId = null,
        string documentId = null, DocumentMetadata metadata = DocumentMetadata.init)
    {
        return createDocument(readBytes(path), baseName(path), contentType, storeId, documentId, metadata);
    }

    /// Upload a document from memory (`POST /documents`, multipart `file`).
    DocumentReference createDocument(const(ubyte)[] bytes, string fileName, string contentType = null,
        string storeId = null, string documentId = null, DocumentMetadata metadata = DocumentMetadata.init)
    {
        auto m = Multipart.create();
        m.addFile("file", fileName, contentType.length ? contentType : mimeTypeFor(fileName), bytes);
        if (metadata.raw.type != JSONType.null_) m.addField("metadata", metadata.toJson().toString, "application/json");
        string[string] query;
        if (storeId.length) query["storeId"] = storeId;
        if (documentId.length) query["documentId"] = documentId;
        auto res = _t.requestRaw("POST", "/documents", m.contentType, m.body_, ServerBase.api, query);
        return parseMultipartResult!DocumentReference(res, "document");
    }

    /// Upload several local files in one request (`POST /documents/batch`, multipart `files`).
    DocumentCreationBatchResponse createDocuments(string[] paths, string storeId = null)
    {
        DocumentUpload[] uploads;
        foreach (p; paths) uploads ~= DocumentUpload(baseName(p), readBytes(p));
        return createDocuments(uploads, storeId);
    }

    /// Upload several documents in one request. A partial failure is a 207 with
    /// `failedDocuments` set in the response, not an exception.
    DocumentCreationBatchResponse createDocuments(DocumentUpload[] uploads, string storeId = null)
    {
        if (!uploads.length)
            throw new ConfigException("createDocuments() requires at least one document.");
        auto m = Multipart.create();
        bool anyMetadata;
        foreach (u; uploads)
        {
            m.addFile("files", u.fileName, u.contentType.length ? u.contentType : mimeTypeFor(u.fileName), u.bytes);
            anyMetadata = anyMetadata || u.metadata.raw.type != JSONType.null_;
        }
        if (anyMetadata)
        {
            JSONValue[] list;
            foreach (u; uploads) list ~= u.metadata.raw.type != JSONType.null_ ? u.metadata.toJson() : emptyObject();
            m.addField("metadataList", JSONValue(list).toString, "application/json");
        }
        string[string] query;
        if (storeId.length) query["storeId"] = storeId;
        auto res = _t.requestRaw("POST", "/documents/batch", m.contentType, m.body_, ServerBase.api, query);
        return parseMultipartResult!DocumentCreationBatchResponse(res, "document batch");
    }

    /// Poll `op` until it succeeds (retrying 404s) or the timeout elapses.
    T eventual(T)(ConsistencyOptions opts, scope T delegate() @safe op)
    {
        return poll!T(opts, config.eventualPollDefaultMs, _t.clock, op, (const T) => true);
    }

    /// Poll `op` until `predicate` is true.
    T eventual(T)(ConsistencyOptions opts, scope T delegate() @safe op,
        scope bool delegate(const T) @safe predicate)
    {
        return poll!T(opts, config.eventualPollDefaultMs, _t.clock, op, predicate);
    }

    JobWorker createJobWorker(JobWorkerConfig cfg)
    {
        cfg.applyDefaults(config.workerDefaults);
        if (!cfg.tenantIds.length && config.tenantIds.length)
            cfg.tenantIds = config.tenantIds.dup;
        return new JobWorker(this, cfg);
    }

    JobWorkerConfig workerConfig(string jobType)
    {
        return JobWorkerConfig.fromDefaults(jobType, config.workerDefaults);
    }

    // --- transport used by the generated facade --------------------------------

    JSONValue requestJson(string method, string path, JSONValue body_, string[string] query,
        ServerBase server = ServerBase.api)
    {
        return _t.requestJson(method, path, body_, query, server);
    }

    void requestVoid(string method, string path, JSONValue body_, string[string] query,
        ServerBase server = ServerBase.api)
    {
        _t.requestVoid(method, path, body_, query, server);
    }

    string requestText(string method, string path, JSONValue body_, string[string] query,
        ServerBase server = ServerBase.api)
    {
        return _t.requestText(method, path, body_, query, server);
    }

    immutable(ubyte)[] requestBytes(string method, string path, JSONValue body_, string[string] query,
        ServerBase server = ServerBase.api)
    {
        return _t.requestBytes(method, path, body_, query, server);
    }

    private DeploymentResult createDeploymentMultipart(string[] paths, string tenantId)
    {
        // Each file is a `resources` part; tenantId is a plain field.
        auto m = Multipart.create();
        foreach (p; paths) m.addFile("resources", baseName(p), "application/octet-stream", readBytes(p));
        if (tenantId.length) m.addField("tenantId", tenantId);
        auto res = _t.requestRaw("POST", "/deployments", m.contentType, m.body_);
        return parseMultipartResult!DeploymentResult(res, "deployment");
    }

    private static T parseMultipartResult(T)(HttpResponse res, string what)
    {
        try return T.fromJson(res.body_.length ? parseJSON(res.body_) : emptyObject());
        catch (Exception e)
            throw new SerializationException("failed to parse " ~ what ~ " response: " ~ e.msg, __FILE__, __LINE__, e);
    }
}

// The SDK test binary fails at exit if a thread outlives the exit stops
// (see `camunda.safeio.checkThreadsAtExit`, #86).
unittest
{
    import core.atomic : atomicStore;
    import camunda.safeio : checkThreadsAtExit;
    atomicStore(checkThreadsAtExit, true);
}

unittest
{
    auto c = CamundaClient.create(CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "http://localhost:8080")
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE"));
    assert(c.config.restAddress == "http://localhost:8080/v2");
    assert(c.config.authStrategy == AuthStrategy.none);
    assert(sdkVersion.length > 0);
    assert(sdkUserAgent.length > "camunda-orchestration-sdk-d/".length);
}

unittest
{
    // The generated facade covers the bundled spec (per-operation coverage is
    // gated by scripts/check-example-coverage.py; the count moves with upstream).
    assert(generatedOperationCount > 200);
    assert(generatedSpecHash.length > 0);
}

unittest
{
    auto key = JobKey.tryNew("2251799813653498");
    assert(key.value == "2251799813653498");
    assert(JobKey.isValid("2251799813653498"));
    assert(!JobKey.isValid("not-a-key"));
    bool threw;
    try JobKey.tryNew("nope");
    catch (CamundaKeyError) threw = true;
    assert(threw);
    auto loose = JobKey.assumeExists("anything");
    assert(loose.value == "anything");
}

version (unittest)
{
    /// Run `dg` with tenant env vars cleared so fixtures do not inherit them.
    private void withoutTenantEnv(scope void delegate() @safe dg)
    {
        import std.process : environment;
        static immutable keys = ["CAMUNDA_DEFAULT_TENANT_ID", "CAMUNDA_TENANT_ID"];
        string[2] saved;
        foreach (i, k; keys) { saved[i] = environment.get(k); environment.remove(k); }
        scope (exit) foreach (i, k; keys) if (saved[i] !is null) environment[k] = saved[i];
        dg();
    }
}

unittest
{
    // #8: the default tenant fills an unset tenantId, never overrides one.
    withoutTenantEnv(() {
    auto c = CamundaClient.create(CamundaOptions.create
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withKey("CAMUNDA_DEFAULT_TENANT_ID", "t1"));
    JSONValue b = parseJSON(`{"name":"m"}`);
    assert(c.withDefaultTenant(b)["tenantId"].str == "t1");
    assert("tenantId" !in b.objectNoRef); // caller's value untouched
    assert(c.withDefaultTenant(parseJSON(`{"tenantId":"mine"}`))["tenantId"].str == "mine");
    assert(c.withDefaultTenant(parseJSON(`{"tenantId":null}`))["tenantId"].str == "t1");
    // #14: with nothing configured, `<default>` is sent (Java client rule).
    auto none = CamundaClient.create(CamundaOptions.create.withKey("CAMUNDA_AUTH_STRATEGY", "NONE"));
    assert(none.withDefaultTenant(parseJSON(`{"a":1}`))["tenantId"].str == "<default>");
    assert(none.withDefaultTenant(parseJSON(`{"tenantId":"mine"}`))["tenantId"].str == "mine");
    });
}

unittest
{
    // #36: suspend/resume by id get the default tenant; by key get none.
    withoutTenantEnv(() {
    auto t1 = CamundaClient.create(CamundaOptions.create
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withKey("CAMUNDA_DEFAULT_TENANT_ID", "t1"));
    auto none = CamundaClient.create(CamundaOptions.create.withKey("CAMUNDA_AUTH_STRATEGY", "NONE"));
    const string[][] byId = [["processDefinitionId"]];
    assert(t1.withDefaultTenantFor(parseJSON(`{"processDefinitionId":"p"}`), byId)["tenantId"].str == "t1");
    assert(none.withDefaultTenantFor(parseJSON(`{"processDefinitionId":"p"}`), byId)["tenantId"].str == "<default>");
    assert(t1.withDefaultTenantFor(parseJSON(`{"processDefinitionId":"p","tenantId":"x"}`), byId)["tenantId"].str == "x");
    assert("tenantId" !in t1.withDefaultTenantFor(parseJSON(`{"processDefinitionKey":"1"}`), byId).objectNoRef);
    });
}

unittest
{
    // #14: activateJobs gets [effective default] for PROVIDED/unset filter
    // with no ids; explicit ids and ASSIGNED are left alone.
    withoutTenantEnv(() {
    auto none = CamundaClient.create(CamundaOptions.create.withKey("CAMUNDA_AUTH_STRATEGY", "NONE"));
    auto t1 = CamundaClient.create(CamundaOptions.create
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withKey("CAMUNDA_DEFAULT_TENANT_ID", "t1"));
    auto ids(JSONValue v) { string[] r; foreach (e; v["tenantIds"].arrayNoRef) r ~= e.str; return r; }
    assert(ids(none.withDefaultJobTenants(parseJSON(`{"type":"x"}`))) == ["<default>"]);
    assert(ids(none.withDefaultJobTenants(parseJSON(`{"type":"x","tenantIds":[]}`))) == ["<default>"]);
    assert(ids(none.withDefaultJobTenants(parseJSON(`{"type":"x","tenantIds":null}`))) == ["<default>"]);
    assert(ids(none.withDefaultJobTenants(parseJSON(`{"tenantFilter":"PROVIDED"}`))) == ["<default>"]);
    assert(ids(t1.withDefaultJobTenants(parseJSON(`{"type":"x"}`))) == ["t1"]);
    assert(ids(t1.withDefaultJobTenants(parseJSON(`{"tenantIds":["a","b"]}`))) == ["a", "b"]);
    assert("tenantIds" !in none.withDefaultJobTenants(parseJSON(`{"tenantFilter":"ASSIGNED"}`)).objectNoRef);
    assert(t1.effectiveDefaultTenant == "t1");
    assert(none.effectiveDefaultTenant == "<default>");
    });
}

unittest
{
    // An absent or null key or string-model field decodes as empty, not "null".
    auto root = ProcessInstanceResult.fromJson(parseJSON(
        `{"processInstanceKey":"1","businessId":null}`));
    assert(root.parentProcessInstanceKey.isEmpty);
    assert(root.parentProcessInstanceKey.value is null);
    assert(root.businessId.isEmpty);
    assert(ProcessInstanceKey.fromJson(JSONValue(null)).isEmpty);
    assert(ProcessInstanceKey.fromJson(JSONValue("7")).value == "7");
    assert(BackupIdPrefix.fromJson(JSONValue(null)).value is null);
    assert(BackupIdPrefix.fromJson(JSONValue("nightly")).value == "nightly");
}

// #168: the per-call `retryUnknownOutcome` overload sits beside the generated one.
unittest
{
    static assert(__traits(compiles, (CamundaClient c) =>
        c.createProcessInstance(ProcessInstanceCreationInstruction.init, true)));
    static assert(__traits(compiles, (CamundaClient c) =>
        c.createProcessInstance(ProcessInstanceCreationInstruction.init)));
    static assert(__traits(compiles, (CamundaClient c) =>
        c.withRetryUnknownOutcome(false, () => c.createProcessInstance())));
    static assert(__traits(compiles, (CamundaClient c) =>
        c.withRetryInitiationBackpressure(true, () => c.createProcessInstance())));
}

// #171 / #168: the public client overrides reach the transport at runtime,
// each way and against the opposite configured value.
unittest
{
    import camunda.transport : effectiveRetryInitiationBackpressure, effectiveRetryUnknownOutcome;
    foreach (configured; [false, true])
    {
        auto c = CamundaClient.create(CamundaOptions.create
            .withKey("CAMUNDA_REST_ADDRESS", "http://localhost:8080")
            .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
            .withKey("CAMUNDA_SDK_INITIATION_RETRY_BACKPRESSURE", configured ? "true" : "false")
            .withKey("CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME", configured ? "true" : "false"));
        scope (exit) c.close();
        assert(c.withRetryInitiationBackpressure!bool(!configured,
            () @safe => effectiveRetryInitiationBackpressure(configured)) == !configured);
        assert(c.withRetryUnknownOutcome!bool(!configured,
            () @safe => effectiveRetryUnknownOutcome(configured)) == !configured);
        assert(effectiveRetryInitiationBackpressure(configured) == configured);
        assert(effectiveRetryUnknownOutcome(configured) == configured);
    }
}
