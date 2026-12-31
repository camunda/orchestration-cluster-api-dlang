/// Environment-driven configuration. Mirrors the JS SDK's `CAMUNDA_*` surface.
module camunda.config;

@safe:

import camunda.errors;
import camunda.safeio : envGet;
import std.conv : to;
import std.format : format;
import std.string : split, strip, toLower, toUpper;

enum AuthStrategy
{
    none = "NONE",
    oauth = "OAUTH",
    basic = "BASIC",
    /// A static `Authorization: Bearer <token>` (no refresh), e.g. for a
    /// remote Nano (>= 0.16.0) started with `NANOBPM_API_TOKEN`.
    bearer = "BEARER",
}

enum LogLevel
{
    off = "off",
    error = "error",
    warn = "warn",
    info = "info",
    debug_ = "debug",
    trace = "trace",
}

enum BackpressureProfile
{
    balanced = "BALANCED",
    conservative = "CONSERVATIVE",
    aggressive = "AGGRESSIVE",
    legacy = "LEGACY",
}

struct RetryConfig
{
    uint maxAttempts = 3;
    long baseDelayMs = 100;
    long maxDelayMs = 2000;
    /// Whether a non-idempotent call (`createProcessInstance`) is resent,
    /// within `maxAttempts`, after an unknown outcome (a 5xx other than 503, a
    /// timeout or reset after sending). On: only a retryable one (502, 504, a
    /// timeout or reset after sending) is resent; 500, 501 and 505 still stop.
    /// Off by default: the call raises `OutcomeUnknownException` after that attempt.
    /// `CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME`.
    bool retryUnknownOutcome = false;
    /// Whether an initiating call (`createProcessInstance`, `deployResource`,
    /// `publishMessage`, `broadcastSignal`) answered 429 / 503 is retried
    /// with this backoff and `maxAttempts`. Off by default: it is sent once
    /// and raises `BackpressureException` (#171). A spent budget raises it
    /// too. Off stops at the first 429 / 503, but attempts that failed
    /// before it (e.g. before sending) still count. When an earlier attempt
    /// had an unknown outcome, the call raises `OutcomeUnknownException`
    /// instead. `CAMUNDA_SDK_INITIATION_RETRY_BACKPRESSURE`.
    bool retryInitiationBackpressure = false;
}

/// Whether job `failJob` / `throwError` commands sent without a job lease
/// token are retried after an unknown outcome (504, timeout, reset after
/// sending). `CAMUNDA_JOB_COMMAND_RETRY_UNFENCED`.
enum UnfencedJobCommandRetry
{
    /// Never: such a command may have been applied, and a late retry could
    /// act on another worker's activation of the job (the default).
    off,
    /// Until the job's deadline minus `JobCommandRetryConfig.leaseMarginMs`.
    /// This cannot guarantee exclusive ownership: without a lease token
    /// the engine does not check the activation, and a retry delayed past
    /// the deadline (network, proxy, early timeout, clock drift) can act
    /// on another worker's activation. The margin lowers that risk only.
    withinLease,
}

/// Retry of job commands (complete / fail / throw error) after an unknown
/// outcome. Commands carrying a job lease token, and `completeJob`, are
/// always retried; this governs unfenced `failJob` / `throwError`.
struct JobCommandRetryConfig
{
    /// `CAMUNDA_JOB_COMMAND_RETRY_UNFENCED` (`off` | `within-lease`).
    UnfencedJobCommandRetry unfencedFailAndError = UnfencedJobCommandRetry.off;
    /// `CAMUNDA_JOB_COMMAND_RETRY_LEASE_MARGIN_MS`: `within-lease` stops
    /// retrying this long before the job's deadline. Default 2000.
    long leaseMarginMs = 2000;
}

/// Parse an `UnfencedJobCommandRetry` setting (`off` | `within-lease`).
UnfencedJobCommandRetry parseUnfencedJobCommandRetry(string s)
{
    switch (s.toLower)
    {
    case "off": return UnfencedJobCommandRetry.off;
    case "within-lease": return UnfencedJobCommandRetry.withinLease;
    default:
        throw new ConfigException(
            format("invalid CAMUNDA_JOB_COMMAND_RETRY_UNFENCED '%s' (expected off or within-lease)", s));
    }
}

struct TlsConfig
{
    string cert;
    string key;
    string ca;
    string certPath;
    string keyPath;
    string caPath;
    string keyPassphrase;
    /// PKCS#12 file with the client certificate and key (Java's
    /// CAMUNDA_TLS_KEYSTORE_PATH); excludes the CERT/KEY settings.
    string keystorePath;
    string keystorePassword;
    /// Fail when a server certificate's revocation status is unknown or
    /// offline (CAMUNDA_TLS_REVOCATION_HARD_FAIL). Opt-in; WinHTTP only.
    bool revocationHardFail;

    bool isConfigured() const
    {
        return cert.length || key.length || ca.length
            || certPath.length || keyPath.length || caPath.length || keystorePath.length;
    }
}

struct WorkerDefaults
{
    long timeoutMs = 60_000;
    int maxConcurrentJobs = 32;
    long requestTimeoutMs = 10_000;
    string name = "d-sdk-worker";
    long startupJitterMaxSeconds = 0;
}

/// Over-cap policy of the transport pool (`CAMUNDA_SDK_HTTP_POOL_OVERFLOW`).
enum HttpPoolOverflow
{
    /// Wait in the kernel for a free slot, up to `httpPoolMaxWaitMs`.
    block,
    /// Raise `BackpressureException` (status 0, nothing sent) at once.
    failFast,
}

/// Over-cap policy of the initiation limiter (`CAMUNDA_SDK_INITIATION_OVERFLOW`).
enum InitiationOverflowPolicy
{
    /// Raise `BackpressureException` (status 0, nothing sent) at once.
    failFast,
    /// Wait for a free place, up to `initiationMaxWaitMs`.
    block,
}

/// `BLOCK` or `FAIL_FAST`, in any case; anything else is the default, as in
/// the kernel's reference configuration (`defaults.json`).
private InitiationOverflowPolicy parseInitiationOverflow(string v)
{
    return v.toUpper == "BLOCK" ? InitiationOverflowPolicy.block : InitiationOverflowPolicy.failFast;
}

/// A number from 0, capped at `last`; one that is missing, negative or not a
/// number is 0 (`defaults.json`).
private int parseNatural(string s, int last)
{
    import std.algorithm.searching : all;
    import std.ascii : isDigit;
    if (!s.length || !s.all!isDigit) return 0;
    try
    {
        const v = s.to!long;
        return v > last ? last : cast(int) v;
    }
    catch (Exception) return last; // digits only, so too large
}

unittest
{
    assert(parseNatural(null, 10) == 0 && parseNatural("x", 10) == 0 && parseNatural("-3", 10) == 0);
    assert(parseNatural("7", 10) == 7 && parseNatural("11", 10) == 10);
    assert(parseNatural("99999999999999999999999", 10) == 10);
}

private HttpPoolOverflow parsePoolOverflow(string v)
{
    switch (v.strip.toUpper)
    {
    case "", "BLOCK": return HttpPoolOverflow.block;
    case "FAIL_FAST": return HttpPoolOverflow.failFast;
    default:
        throw new ConfigException("CAMUNDA_SDK_HTTP_POOL_OVERFLOW must be BLOCK or FAIL_FAST, got '" ~ v ~ "'");
    }
}

unittest // transport.pool-overflow settings
{
    auto d = CamundaConfig.fromMap(null);
    assert(d.httpPoolOverflow == HttpPoolOverflow.block && d.httpPoolMaxWaitMs == 30_000);
    assert(d.httpMaxLongPolls == 16);
    assert(CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_MAX_LONG_POLLS": "3"]).httpMaxLongPolls == 3);
    // Both caps share one parser: no wrap on narrowing, the kernel's bound.
    import std.exception : assertThrown;
    foreach (name; ["CAMUNDA_SDK_HTTP_MAX_LONG_POLLS", "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS"])
    {
        assertThrown!ConfigException(CamundaConfig.fromMap([name: "4294967297"]));
        assertThrown!ConfigException(CamundaConfig.fromMap([name: "10001"]));
        assertThrown!ConfigException(CamundaConfig.fromMap([name: "0"]));
        CamundaConfig.fromMap([name: "10000"]);
    }
    auto f = CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_POOL_OVERFLOW": "fail_fast",
        "CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "50"]);
    assert(f.httpPoolOverflow == HttpPoolOverflow.failFast && f.httpPoolMaxWaitMs == 50);
    import std.exception : assertThrown;
    assertThrown!ConfigException(CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_POOL_OVERFLOW": "queue"]));
    assertThrown!ConfigException(CamundaConfig.fromMap(["CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS": "-1"]));
}

/// Fully-resolved SDK configuration. Produced by `CamundaConfig.resolve`.
struct CamundaConfig
{
    string restAddress = "http://localhost:8080/v2";
    AuthStrategy authStrategy = AuthStrategy.none;
    string clientId;
    string clientSecret;
    string oauthUrl = "https://login.cloud.camunda.io/oauth/token";
    string tokenAudience = "zeebe.camunda.io";
    string oauthScope;
    string oauthCacheDir;
    string basicAuthUsername;
    string basicAuthPassword;
    string defaultTenantId;
    string[] tenantIds;
    BackpressureProfile backpressureProfile = BackpressureProfile.balanced;
    LogLevel logLevel = LogLevel.info;
    /// Custom headers applied to every API request (never to the OAuth token
    /// endpoint). Parsed from `CAMUNDA_DEFAULT_HEADERS`. Values may be
    /// secrets: never log them.
    string[string] defaultHeaders;
    long eventualPollDefaultMs = 10_000;
    RetryConfig retry;
    /// Most ordinary requests a client has in flight at once, which bounds
    /// its connections (`CAMUNDA_SDK_HTTP_MAX_CONNECTIONS`). Job activation
    /// long polls and process creations with `awaitCompletion` come on top,
    /// so they never hold back a job completion.
    int httpMaxConnections = 16;
    TlsConfig tls;
    WorkerDefaults workerDefaults;
    bool restAddressExact;
    /// Retry of job commands after an unknown outcome (see
    /// `JobCommandRetryConfig`).
    JobCommandRetryConfig jobCommandRetry;
    /// Appended after the v11.0.0 fields to keep the layout compatible.
    /// Static bearer token for `AuthStrategy.bearer`
    /// (`CAMUNDA_BEARER_TOKEN`). A secret: never log it.
    string bearerToken;
    /// What a call does when the transport pool (transport.pool-overflow)
    /// has `httpMaxConnections` calls in flight: `block` waits in the
    /// kernel up to `httpPoolMaxWaitMs`, `failFast` raises
    /// `BackpressureException` (status 0) at once
    /// (`CAMUNDA_SDK_HTTP_POOL_OVERFLOW`, `BLOCK` or `FAIL_FAST`).
    HttpPoolOverflow httpPoolOverflow = HttpPoolOverflow.block;
    /// With `block`: how long a call waits for a pool slot before it raises
    /// `BackpressureException` (`CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS`).
    long httpPoolMaxWaitMs = 30_000;
    /// Most long polls (job activation, process creation with
    /// `awaitCompletion`) a client has in flight at once
    /// (`CAMUNDA_SDK_HTTP_MAX_LONG_POLLS`). They are admitted by their own
    /// transport pool, with the same overflow policy and wait, so they can
    /// never take the slots of `httpMaxConnections`: a client opens at most
    /// `httpMaxConnections + 2 * httpMaxLongPolls` sockets for its calls.
    /// Job activations and process creations with `awaitCompletion` each
    /// get this many slots in a pool of their own: an awaited creation
    /// holds its slot until the process completes, and can never take the
    /// capacity job workers need to activate the jobs it waits for
    /// (https://github.com/camunda/orchestration-cluster-api-dlang/issues/225).
    int httpMaxLongPolls = 16;
    /// Most initiating calls (`createProcessInstance`, `deployResources`,
    /// `publishMessage`, `broadcastSignal`) a client has in flight at once;
    /// 0 (the default) turns the limiter off
    /// (`CAMUNDA_SDK_INITIATION_MAX_IN_FLIGHT`).
    int initiationMaxInFlight = 0;
    /// What an initiating call does when the limiter is full
    /// (`CAMUNDA_SDK_INITIATION_OVERFLOW`, `FAIL_FAST` or `BLOCK`).
    InitiationOverflowPolicy initiationOverflow = InitiationOverflowPolicy.failFast;
    /// With `block`: how long an initiating call waits before it raises
    /// `BackpressureException` (`CAMUNDA_SDK_INITIATION_MAX_WAIT_MS`).
    int initiationMaxWaitMs = 0;

    /// Resolve from the process environment.
    static CamundaConfig fromEnv()
    {
        return resolve(null, &envGet);
    }

    /// Resolve from the process environment, with `overrides` winning.
    static CamundaConfig fromEnv(string[string] overrides)
    {
        return resolve(overrides, &envGet);
    }

    /// Resolve using only `overrides` (no process environment). Used by tests.
    static CamundaConfig fromMap(string[string] overrides)
    {
        return resolve(overrides, function string(string) { return null; });
    }

    private static CamundaConfig resolve(string[string] overrides, string function(string) @safe lookup)
    {
        string get(string key)
        {
            if (overrides !is null)
            {
                if (auto p = key in overrides)
                {
                    auto v = (*p).strip;
                    if (v.length) return v;
                }
            }
            auto v = lookup(key);
            return v is null ? null : v.strip;
        }

        string first(string[] keys)
        {
            foreach (k; keys)
            {
                auto v = get(k);
                if (v.length) return v;
            }
            return null;
        }

        CamundaConfig c;
        c.restAddressExact = parseBool(get("CAMUNDA_REST_ADDRESS_EXACT"), false);
        auto rawAddress = first(["CAMUNDA_REST_ADDRESS", "ZEEBE_REST_ADDRESS"]);
        if (rawAddress is null) rawAddress = "http://localhost:8080";
        c.restAddress = normalizeRestAddress(rawAddress, c.restAddressExact);

        c.clientId = first(["CAMUNDA_CLIENT_ID", "CAMUNDA_CLIENT_AUTH_CLIENTID"]);
        c.clientSecret = first(["CAMUNDA_CLIENT_SECRET", "CAMUNDA_CLIENT_AUTH_CLIENTSECRET"]);
        auto oauthUrl = get("CAMUNDA_OAUTH_URL");
        if (oauthUrl.length) c.oauthUrl = oauthUrl;
        auto audience = get("CAMUNDA_TOKEN_AUDIENCE");
        if (audience.length) c.tokenAudience = audience;
        c.oauthScope = get("CAMUNDA_OAUTH_SCOPE");
        c.oauthCacheDir = get("CAMUNDA_OAUTH_CACHE_DIR");
        c.basicAuthUsername = get("CAMUNDA_BASIC_AUTH_USERNAME");
        c.basicAuthPassword = get("CAMUNDA_BASIC_AUTH_PASSWORD");
        c.bearerToken = get("CAMUNDA_BEARER_TOKEN");

        auto explicit = get("CAMUNDA_AUTH_STRATEGY");
        c.authStrategy = resolveStrategy(explicit, c.clientId, c.clientSecret,
            c.basicAuthUsername, c.basicAuthPassword, c.bearerToken);

        c.defaultTenantId = first(["CAMUNDA_DEFAULT_TENANT_ID", "CAMUNDA_TENANT_ID"]);
        c.tenantIds = parseTenantIds(get("CAMUNDA_TENANT_IDS"), c.defaultTenantId);
        c.defaultHeaders = parseDefaultHeaders(get("CAMUNDA_DEFAULT_HEADERS"));

        auto profile = get("CAMUNDA_SDK_BACKPRESSURE_PROFILE");
        if (profile.length) c.backpressureProfile = parseProfile(profile);

        auto level = get("CAMUNDA_SDK_LOG_LEVEL");
        if (level.length) c.logLevel = parseLogLevel(level);

        c.eventualPollDefaultMs = parseLong(get("CAMUNDA_SDK_EVENTUAL_POLL_DEFAULT_MS"), 10_000);
        c.retry.maxAttempts = cast(uint) parseLong(get("CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS"), 3);
        c.retry.baseDelayMs = parseLong(get("CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS"), 100);
        c.retry.maxDelayMs = parseLong(get("CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS"), 2000);
        c.retry.retryUnknownOutcome = parseBool(get("CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME"), false);
        c.retry.retryInitiationBackpressure = parseBool(get("CAMUNDA_SDK_INITIATION_RETRY_BACKPRESSURE"), false);
        {
            import camunda.contract : maxSlots, pollMsLast;
            c.initiationMaxInFlight = parseNatural(get("CAMUNDA_SDK_INITIATION_MAX_IN_FLIGHT"), maxSlots);
            c.initiationOverflow = parseInitiationOverflow(get("CAMUNDA_SDK_INITIATION_OVERFLOW"));
            c.initiationMaxWaitMs = parseNatural(get("CAMUNDA_SDK_INITIATION_MAX_WAIT_MS"), pollMsLast);
        }
        c.httpMaxConnections = parsePoolCap(get("CAMUNDA_SDK_HTTP_MAX_CONNECTIONS"), "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", 16);
        c.httpPoolOverflow = parsePoolOverflow(get("CAMUNDA_SDK_HTTP_POOL_OVERFLOW"));
        c.httpPoolMaxWaitMs = parseLong(get("CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS"), 30_000);
        c.httpMaxLongPolls = parsePoolCap(get("CAMUNDA_SDK_HTTP_MAX_LONG_POLLS"), "CAMUNDA_SDK_HTTP_MAX_LONG_POLLS", 16);

        c.tls.cert = get("CAMUNDA_MTLS_CERT");
        c.tls.key = get("CAMUNDA_MTLS_KEY");
        c.tls.ca = get("CAMUNDA_MTLS_CA");
        c.tls.certPath = get("CAMUNDA_MTLS_CERT_PATH");
        c.tls.keyPath = get("CAMUNDA_MTLS_KEY_PATH");
        c.tls.caPath = get("CAMUNDA_MTLS_CA_PATH");
        c.tls.keyPassphrase = get("CAMUNDA_MTLS_KEY_PASSPHRASE");
        c.tls.keystorePath = get("CAMUNDA_TLS_KEYSTORE_PATH");
        c.tls.keystorePassword = get("CAMUNDA_TLS_KEYSTORE_PASSWORD");
        c.tls.revocationHardFail = parseBool(get("CAMUNDA_TLS_REVOCATION_HARD_FAIL"), false);

        c.workerDefaults.timeoutMs = parseLong(get("CAMUNDA_WORKER_TIMEOUT"), 60_000);
        c.workerDefaults.maxConcurrentJobs = cast(int) parseLong(get("CAMUNDA_WORKER_MAX_CONCURRENT_JOBS"), 32);
        c.workerDefaults.requestTimeoutMs = parseLong(get("CAMUNDA_WORKER_REQUEST_TIMEOUT"), 10_000);
        auto wname = get("CAMUNDA_WORKER_NAME");
        if (wname.length) c.workerDefaults.name = wname;
        c.workerDefaults.startupJitterMaxSeconds =
            parseLong(get("CAMUNDA_WORKER_STARTUP_JITTER_MAX_SECONDS"), 0);

        auto unfenced = get("CAMUNDA_JOB_COMMAND_RETRY_UNFENCED");
        if (unfenced.length) c.jobCommandRetry.unfencedFailAndError = parseUnfencedJobCommandRetry(unfenced);
        c.jobCommandRetry.leaseMarginMs = parseLong(get("CAMUNDA_JOB_COMMAND_RETRY_LEASE_MARGIN_MS"), 2000);

        c.validate();
        return c;
    }

    /// The range check shared by both pool caps: the kernel's bounds, so a
    /// value the kernel would clamp is rejected rather than silently changed.
    private static void checkPoolCap(long v, string name)
    {
        import camunda.contract : poolConnectionsLast;
        if (v < 1 || v > poolConnectionsLast)
            throw new ConfigException(format("%s must be between 1 and %d", name, poolConnectionsLast));
    }

    /// Parse a pool cap, range-checked before it is narrowed to `int`.
    private static int parsePoolCap(string raw, string name, int def)
    {
        const v = parseLong(raw, def);
        checkPoolCap(v, name);
        return cast(int) v;
    }

    private void validate() const
    {
        if (jobCommandRetry.leaseMarginMs < 0)
            throw new ConfigException("CAMUNDA_JOB_COMMAND_RETRY_LEASE_MARGIN_MS must not be negative");
        checkPoolCap(httpMaxConnections, "CAMUNDA_SDK_HTTP_MAX_CONNECTIONS");
        checkPoolCap(httpMaxLongPolls, "CAMUNDA_SDK_HTTP_MAX_LONG_POLLS");
        if (httpPoolMaxWaitMs < 0 || httpPoolMaxWaitMs > 600_000)
            throw new ConfigException("CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS must be between 0 and 600000");
        if (authStrategy == AuthStrategy.oauth)
        {
            if (!clientId.length || !clientSecret.length || !oauthUrl.length)
                throw new ConfigException(
                    "OAUTH strategy requires CAMUNDA_CLIENT_ID, CAMUNDA_CLIENT_SECRET and CAMUNDA_OAUTH_URL");
        }
        if (authStrategy == AuthStrategy.basic)
        {
            if (!basicAuthUsername.length || !basicAuthPassword.length)
                throw new ConfigException(
                    "BASIC strategy requires CAMUNDA_BASIC_AUTH_USERNAME and CAMUNDA_BASIC_AUTH_PASSWORD");
        }
        if (authStrategy == AuthStrategy.bearer && !bearerToken.length)
            throw new ConfigException("BEARER strategy requires CAMUNDA_BEARER_TOKEN");
        if (authStrategy == AuthStrategy.bearer)
        {
            // The token goes verbatim into the Authorization header: reject
            // control characters (CRLF injection) without echoing the secret.
            import camunda.transport : validateHeader;
            validateHeader("Authorization", "Bearer " ~ bearerToken, "CAMUNDA_BEARER_TOKEN");
        }
        // Pairing is about presence, never length: a PEM certificate and its
        // private key are different documents, so their lengths differ.
        // Each side may come inline or from a file (mixed-source pairs are
        // valid, e.g. an inline certificate with a key file).
        if ((tls.cert.length != 0 || tls.certPath.length != 0) ^ (tls.key.length != 0 || tls.keyPath.length != 0))
            throw new ConfigException(
                "mutual TLS requires both a certificate (CAMUNDA_MTLS_CERT or CAMUNDA_MTLS_CERT_PATH)"
                ~ " and a key (CAMUNDA_MTLS_KEY or CAMUNDA_MTLS_KEY_PATH)");
        foreach (pair; [["CAMUNDA_MTLS_CA", tls.ca, tls.caPath], ["CAMUNDA_MTLS_CERT", tls.cert, tls.certPath],
                ["CAMUNDA_MTLS_KEY", tls.key, tls.keyPath]])
            if (pair[1].length && pair[2].length)
                throw new ConfigException("set " ~ pair[0] ~ " or " ~ pair[0] ~ "_PATH, not both");
        if (tls.keystorePath.length && (tls.cert.length || tls.certPath.length || tls.key.length || tls.keyPath.length))
            throw new ConfigException("set CAMUNDA_TLS_KEYSTORE_PATH or the CAMUNDA_MTLS_CERT/KEY settings, not both");
        if (tls.keystorePassword.length && !tls.keystorePath.length)
            throw new ConfigException("CAMUNDA_TLS_KEYSTORE_PASSWORD is set without CAMUNDA_TLS_KEYSTORE_PATH");
    }
}

string normalizeRestAddress(string raw, bool exact = false)
{
    auto trimmed = raw;
    while (trimmed.length && trimmed[$ - 1] == '/') trimmed = trimmed[0 .. $ - 1];
    if (exact) return trimmed;
    if (trimmed.length >= 3 && trimmed[$ - 3 .. $] == "/v2") return trimmed;
    // also accept /vN
    import std.regex : matchFirst, regex;
    if (!matchFirst(trimmed, regex(`/v\d+$`)).empty) return trimmed;
    return trimmed ~ "/v2";
}

private AuthStrategy resolveStrategy(string explicit, string clientId, string clientSecret,
    string basicUser, string basicPass, string bearerToken)
{
    if (explicit.length)
    {
        switch (explicit.toUpper)
        {
        case "OAUTH": return AuthStrategy.oauth;
        case "BASIC": return AuthStrategy.basic;
        case "BEARER": return AuthStrategy.bearer;
        case "NONE": return AuthStrategy.none;
        default:
            throw new ConfigException(
                format("unknown CAMUNDA_AUTH_STRATEGY %s (expected OAUTH, BASIC, BEARER or NONE)", explicit));
        }
    }
    const hasOauth = clientId.length && clientSecret.length;
    const hasBasic = basicUser.length && basicPass.length;
    if (hasOauth && hasBasic)
        throw new ConfigException(
            "Both OAuth and Basic credentials are set, but CAMUNDA_AUTH_STRATEGY is not configured");
    if (hasOauth) return AuthStrategy.oauth;
    if (hasBasic) return AuthStrategy.basic;
    // Only after OAuth and Basic, so their detection is unchanged.
    if (bearerToken.length) return AuthStrategy.bearer;
    return AuthStrategy.none;
}

private BackpressureProfile parseProfile(string s)
{
    switch (s.toUpper)
    {
    case "BALANCED": return BackpressureProfile.balanced;
    case "CONSERVATIVE": return BackpressureProfile.conservative;
    case "AGGRESSIVE": return BackpressureProfile.aggressive;
    case "LEGACY": return BackpressureProfile.legacy;
    default:
        throw new ConfigException(
            format("invalid CAMUNDA_SDK_BACKPRESSURE_PROFILE '%s' (expected BALANCED, CONSERVATIVE, AGGRESSIVE or LEGACY)", s));
    }
}

private LogLevel parseLogLevel(string s)
{
    switch (s.toLower)
    {
    case "off", "none", "silent": return LogLevel.off;
    case "error": return LogLevel.error;
    case "warn", "warning": return LogLevel.warn;
    case "info", "": return LogLevel.info;
    case "debug": return LogLevel.debug_;
    case "trace", "silly", "verbose": return LogLevel.trace;
    default:
        throw new ConfigException(
            format("unknown CAMUNDA_SDK_LOG_LEVEL %s (expected off/error/warn/info/debug/trace)", s));
    }
}

private long parseLong(string s, long fallback)
{
    if (s is null || !s.length) return fallback;
    try return s.to!long;
    catch (Exception)
        throw new ConfigException(format("must be an integer, got %s", s));
}

private bool parseBool(string s, bool fallback)
{
    if (s is null || !s.length) return fallback;
    switch (s.toLower)
    {
    case "1", "true", "yes", "on": return true;
    case "0", "false", "no", "off": return false;
    default: return fallback;
    }
}

private string[] parseTenantIds(string list, string single)
{
    string[] ids;
    if (list.length)
    {
        foreach (part; list.split(','))
        {
            auto t = part.strip;
            if (t.length) ids ~= t;
        }
        return ids;
    }
    if (single.length) return [single];
    return null;
}

/// Parse `CAMUNDA_DEFAULT_HEADERS`: a JSON object mapping header names to
/// string values (`{"X-Api-Key":"…"}`). Anything else is a config error that
/// names the key. Header values may be secrets — the error message never
/// includes them (in particular the JSON parser's own diagnostic, which can
/// quote offending input, is not forwarded).
private string[string] parseDefaultHeaders(string raw)
{
    string[string] headers;
    if (raw is null || !raw.length) return headers;
    import camunda.transport : validateHeader;
    import std.json : JSONType, JSONValue, parseJSON;
    JSONValue j;
    try j = parseJSON(raw);
    catch (Exception)
        throw new ConfigException(
            "CAMUNDA_DEFAULT_HEADERS must be a JSON object of header name to value");
    if (j.type != JSONType.object)
        throw new ConfigException(
            "CAMUNDA_DEFAULT_HEADERS must be a JSON object of header name to value");
    foreach (name, value; j.objectNoRef)
    {
        if (value.type != JSONType.string)
            throw new ConfigException(
                "CAMUNDA_DEFAULT_HEADERS header '" ~ name ~ "' must have a string value");
        validateHeader(name, value.str, "CAMUNDA_DEFAULT_HEADERS header");
        headers[name] = value.str;
    }
    return headers;
}

unittest
{
    auto c = CamundaConfig.fromMap(null);
    assert(c.restAddress == "http://localhost:8080/v2");
    assert(c.authStrategy == AuthStrategy.none);
}

unittest
{
    assert(normalizeRestAddress("https://x.io") == "https://x.io/v2");
    assert(normalizeRestAddress("https://x.io/") == "https://x.io/v2");
    assert(normalizeRestAddress("https://x.io/v2") == "https://x.io/v2");
    assert(normalizeRestAddress("https://x.io/v2/") == "https://x.io/v2");
    assert(normalizeRestAddress("https://gw/api", true) == "https://gw/api");
}

unittest
{
    auto c = CamundaConfig.fromMap(["ZEEBE_REST_ADDRESS": "https://z.example"]);
    assert(c.restAddress == "https://z.example/v2");
}

unittest
{
    auto c = CamundaConfig.fromMap([
        "CAMUNDA_OAUTH_URL": "https://login/oauth/token",
        "CAMUNDA_CLIENT_ID": "id",
        "CAMUNDA_CLIENT_SECRET": "secret",
    ]);
    assert(c.authStrategy == AuthStrategy.oauth);
}

unittest
{
    bool threw;
    try CamundaConfig.fromMap(["CAMUNDA_AUTH_STRATEGY": "OAUTH"]);
    catch (ConfigException) threw = true;
    assert(threw);
}

unittest
{
    bool threw;
    try CamundaConfig.fromMap(["CAMUNDA_AUTH_STRATEGY": "BASIC"]);
    catch (ConfigException) threw = true;
    assert(threw);
    auto ok = CamundaConfig.fromMap([
        "CAMUNDA_AUTH_STRATEGY": "BASIC",
        "CAMUNDA_BASIC_AUTH_USERNAME": "demo",
        "CAMUNDA_BASIC_AUTH_PASSWORD": "demo",
    ]);
    assert(ok.authStrategy == AuthStrategy.basic);
}

unittest
{
    auto c = CamundaConfig.fromMap([
        "CAMUNDA_BASIC_AUTH_USERNAME": "demo",
        "CAMUNDA_BASIC_AUTH_PASSWORD": "demo",
    ]);
    assert(c.authStrategy == AuthStrategy.basic);
}

unittest
{
    auto c = CamundaConfig.fromMap([
        "CAMUNDA_AUTH_STRATEGY": "NONE",
        "CAMUNDA_CLIENT_ID": "id",
        "CAMUNDA_CLIENT_SECRET": "secret",
    ]);
    assert(c.authStrategy == AuthStrategy.none);
}

unittest
{
    auto c = CamundaConfig.fromMap(["CAMUNDA_TENANT_IDS": "acme, globex ,initech"]);
    assert(c.tenantIds == ["acme", "globex", "initech"]);
}

unittest
{
    bool threw;
    try CamundaConfig.fromMap(["CAMUNDA_AUTH_STRATEGY": "KERBEROS"]);
    catch (ConfigException) threw = true;
    assert(threw);
}

unittest
{
    auto c = CamundaConfig.fromMap([
        "CAMUNDA_DEFAULT_HEADERS": `{"X-Api-Key":"abc123","X-Correlation-Id":"req-1"}`,
    ]);
    assert(c.defaultHeaders == ["X-Api-Key": "abc123", "X-Correlation-Id": "req-1"]);
}

unittest
{
    // Unset and empty both mean "no custom headers".
    assert(CamundaConfig.fromMap(null).defaultHeaders.length == 0);
    assert(CamundaConfig.fromMap(["CAMUNDA_DEFAULT_HEADERS": ""]).defaultHeaders.length == 0);
    assert(CamundaConfig.fromMap(["CAMUNDA_DEFAULT_HEADERS": "{}"]).defaultHeaders.length == 0);
}

unittest
{
    // Malformed values are config errors that name the key (never the values).
    foreach (bad; ["not json", `["X-Api-Key"]`, `"X-Api-Key"`, `42`,
        `{"X-Api-Key":42}`, `{"X-Api-Key":{"nested":true}}`, `{"":"v"}`])
    {
        try
        {
            CamundaConfig.fromMap(["CAMUNDA_DEFAULT_HEADERS": bad]);
            assert(false, "expected ConfigException for " ~ bad);
        }
        catch (ConfigException e)
        {
            import std.algorithm.searching : canFind;
            assert(e.msg.canFind("CAMUNDA_DEFAULT_HEADERS"), e.msg);
        }
    }
}

unittest
{
    // The JSON parser's diagnostic can quote offending input — including
    // characters inside a malformed secret value — so it is never forwarded.
    import std.algorithm.searching : canFind;
    const secret = "hunter2";
    foreach (bad; [`{"X-Api-Key":"` ~ secret ~ "\x01\"}", `{"X-Api-Key":"` ~ secret ~ `\x"}`,
        `{"X-Api-Key":"` ~ secret ~ `", "B`])
    {
        try
        {
            CamundaConfig.fromMap(["CAMUNDA_DEFAULT_HEADERS": bad]);
            assert(false, "expected ConfigException");
        }
        catch (ConfigException e)
        {
            assert(e.msg.canFind("CAMUNDA_DEFAULT_HEADERS"), e.msg);
            assert(!e.msg.canFind(secret), e.msg);
        }
    }
}

unittest
{
    // Header syntax is validated on this path too: an escaped \r\n in a
    // value must not be able to inject an extra wire header.
    import std.algorithm.searching : canFind;
    try
    {
        CamundaConfig.fromMap(["CAMUNDA_DEFAULT_HEADERS": `{"X-Api-Key":"a\r\nInjected: yes"}`]);
        assert(false, "expected ConfigException");
    }
    catch (ConfigException e)
    {
        assert(e.msg.canFind("CAMUNDA_DEFAULT_HEADERS"), e.msg);
        assert(e.msg.canFind("X-Api-Key"), e.msg);
        assert(!e.msg.canFind("Injected"), e.msg);
    }
    try
    {
        CamundaConfig.fromMap(["CAMUNDA_DEFAULT_HEADERS": `{"Bad Name":"v"}`]);
        assert(false, "expected ConfigException");
    }
    catch (ConfigException) {}
}

// #30: an mTLS item comes inline or from a file, never both.
unittest
{
    import std.algorithm.searching : canFind;
    foreach (name; ["CAMUNDA_MTLS_CA", "CAMUNDA_MTLS_CERT", "CAMUNDA_MTLS_KEY"])
    {
        string[string] m = [name: "-----BEGIN X-----", name ~ "_PATH": "x.pem"];
        // Cert and key must come as a pair, so their test sets the other one
        // both ways too; whichever is checked first is reported.
        if (name != "CAMUNDA_MTLS_CA")
        {
            const other = name == "CAMUNDA_MTLS_CERT" ? "CAMUNDA_MTLS_KEY" : "CAMUNDA_MTLS_CERT";
            m[other] = "-----BEGIN Y-----";
            m[other ~ "_PATH"] = "y.pem";
        }
        string msg;
        try CamundaConfig.fromMap(m);
        catch (ConfigException e) msg = e.msg;
        assert(msg.canFind("_PATH, not both"), name ~ ": " ~ msg);
    }
    auto ok = CamundaConfig.fromMap(["CAMUNDA_MTLS_CA": "-----BEGIN X-----"]);
    assert(ok.tls.ca.length);
}

// #31: pairing compares presence, not length — a PEM certificate and its
// private key are different documents, so their lengths differ. Both the
// inline and the path form must accept such a pair.
unittest
{
    const cert = "-----BEGIN CERTIFICATE-----\n-----END CERTIFICATE-----"; // 53
    const key = "-----BEGIN RSA PRIVATE KEY-----\nMIIE...\n-----END RSA PRIVATE KEY-----\n";
    assert(cert.length != key.length);
    auto inline = CamundaConfig.fromMap(["CAMUNDA_MTLS_CERT": cert, "CAMUNDA_MTLS_KEY": key]);
    assert(inline.tls.cert == cert && inline.tls.key == key.strip);
    auto byPath = CamundaConfig.fromMap(
        ["CAMUNDA_MTLS_CERT_PATH": "/p/client-cert.pem", "CAMUNDA_MTLS_KEY_PATH": "/p/k.pem"]);
    assert(byPath.tls.certPath.length && byPath.tls.keyPath.length);
    // Mixed-source pairs are valid both ways (#58).
    auto mixed1 = CamundaConfig.fromMap(["CAMUNDA_MTLS_CERT": cert, "CAMUNDA_MTLS_KEY_PATH": "/p/k.pem"]);
    assert(mixed1.tls.cert == cert && mixed1.tls.keyPath == "/p/k.pem");
    auto mixed2 = CamundaConfig.fromMap(["CAMUNDA_MTLS_CERT_PATH": "/p/c.pem", "CAMUNDA_MTLS_KEY": key]);
    assert(mixed2.tls.certPath == "/p/c.pem" && mixed2.tls.key == key.strip);
    // And a genuinely missing half is still rejected, each way.
    string[string][] unpaired;
    unpaired ~= ["CAMUNDA_MTLS_CERT": cert];
    unpaired ~= ["CAMUNDA_MTLS_KEY": key];
    unpaired ~= ["CAMUNDA_MTLS_CERT_PATH": "/p/c.pem"];
    unpaired ~= ["CAMUNDA_MTLS_KEY_PATH": "/p/k.pem"];
    foreach (m; unpaired)
    {
        try
        {
            CamundaConfig.fromMap(m);
            assert(false, "expected ConfigException for an unpaired mTLS item");
        }
        catch (ConfigException) {}
    }
}

// #28: a PKCS#12 keystore is the client certificate; it can't be combined
// with the PEM ones, and a password needs a keystore.
unittest
{
    import std.algorithm.searching : canFind;
    string fails(string[string] m)
    {
        try { CamundaConfig.fromMap(m); return null; }
        catch (ConfigException e) return e.msg;
    }
    assert(fails(["CAMUNDA_TLS_KEYSTORE_PATH": "c.p12", "CAMUNDA_MTLS_CERT_PATH": "c.pem",
        "CAMUNDA_MTLS_KEY_PATH": "c.key"]).canFind("not both"));
    assert(fails(["CAMUNDA_TLS_KEYSTORE_PASSWORD": "pw"]).canFind("without CAMUNDA_TLS_KEYSTORE_PATH"));
    auto ok = CamundaConfig.fromMap(["CAMUNDA_TLS_KEYSTORE_PATH": "c.p12", "CAMUNDA_TLS_KEYSTORE_PASSWORD": "pw",
        "CAMUNDA_MTLS_CA_PATH": "ca.pem"]);
    assert(ok.tls.keystorePath == "c.p12" && ok.tls.keystorePassword == "pw" && ok.tls.isConfigured);
}

// #84: the unfenced job-command retry switch. Explicit config (overrides)
// wins over the environment, which wins over the default `off`.
unittest
{
    auto d = CamundaConfig.fromMap(null);
    assert(d.jobCommandRetry.unfencedFailAndError == UnfencedJobCommandRetry.off);
    assert(d.jobCommandRetry.leaseMarginMs == 2000);
    auto c = CamundaConfig.fromMap(["CAMUNDA_JOB_COMMAND_RETRY_UNFENCED": "within-lease",
        "CAMUNDA_JOB_COMMAND_RETRY_LEASE_MARGIN_MS": "500"]);
    assert(c.jobCommandRetry.unfencedFailAndError == UnfencedJobCommandRetry.withinLease);
    assert(c.jobCommandRetry.leaseMarginMs == 500);
    auto env = function string(string k) @safe {
        return k == "CAMUNDA_JOB_COMMAND_RETRY_UNFENCED" ? "within-lease" : null;
    };
    assert(CamundaConfig.resolve(null, env).jobCommandRetry.unfencedFailAndError
        == UnfencedJobCommandRetry.withinLease);
    assert(CamundaConfig.resolve(["CAMUNDA_JOB_COMMAND_RETRY_UNFENCED": "off"], env)
        .jobCommandRetry.unfencedFailAndError == UnfencedJobCommandRetry.off);
    foreach (bad; ["always", "on", "within_lease"])
    {
        try
        {
            CamundaConfig.fromMap(["CAMUNDA_JOB_COMMAND_RETRY_UNFENCED": bad]);
            assert(false, bad);
        }
        catch (ConfigException) {}
    }
    try
    {
        CamundaConfig.fromMap(["CAMUNDA_JOB_COMMAND_RETRY_LEASE_MARGIN_MS": "-1"]);
        assert(false);
    }
    catch (ConfigException) {}
}

// BEARER: a token with a control character (CR, LF, NUL, DEL) is rejected
// at construction and the error does not leak the token.
unittest
{
    import std.algorithm.searching : canFind;
    foreach (bad; ["tok\r\nX-Injected: yes", "tok\nx", "tok\rx", "tok\0x", "tok\x7fx"])
    {
        try
        {
            CamundaConfig.fromMap(["CAMUNDA_AUTH_STRATEGY": "BEARER", "CAMUNDA_BEARER_TOKEN": bad]);
            assert(false, "control character accepted");
        }
        catch (ConfigException e)
        {
            assert(e.msg.canFind("CAMUNDA_BEARER_TOKEN"), e.msg);
            assert(!e.msg.canFind("tok"), e.msg);
        }
    }
}

// BEARER: explicit, implicit (only the token set), and missing token.
unittest
{
    import std.algorithm.searching : canFind;
    auto explicit = CamundaConfig.fromMap([
        "CAMUNDA_AUTH_STRATEGY": "bearer",
        "CAMUNDA_BEARER_TOKEN": "tok",
    ]);
    assert(explicit.authStrategy == AuthStrategy.bearer);
    assert(explicit.bearerToken == "tok");

    auto implicit = CamundaConfig.fromMap(["CAMUNDA_BEARER_TOKEN": "tok"]);
    assert(implicit.authStrategy == AuthStrategy.bearer);

    // Existing detection keeps precedence over a bearer token.
    auto basic = CamundaConfig.fromMap([
        "CAMUNDA_BEARER_TOKEN": "tok",
        "CAMUNDA_BASIC_AUTH_USERNAME": "demo",
        "CAMUNDA_BASIC_AUTH_PASSWORD": "demo",
    ]);
    assert(basic.authStrategy == AuthStrategy.basic);
    auto oauth = CamundaConfig.fromMap([
        "CAMUNDA_BEARER_TOKEN": "tok",
        "CAMUNDA_CLIENT_ID": "id",
        "CAMUNDA_CLIENT_SECRET": "secret",
    ]);
    assert(oauth.authStrategy == AuthStrategy.oauth);

    bool threw;
    try CamundaConfig.fromMap(["CAMUNDA_AUTH_STRATEGY": "BEARER"]);
    catch (ConfigException e)
    {
        threw = true;
        assert(e.msg.canFind("CAMUNDA_BEARER_TOKEN"), e.msg);
    }
    assert(threw);
}

// camunda/orchestration-cluster-api-dlang#122: revocation hard-fail is
// opt-in; the default stays soft-fail.
unittest
{
    assert(!CamundaConfig.fromMap(null).tls.revocationHardFail);
    assert(CamundaConfig.fromMap(["CAMUNDA_TLS_REVOCATION_HARD_FAIL": "true"]).tls.revocationHardFail);
    assert(!CamundaConfig.fromMap(["CAMUNDA_TLS_REVOCATION_HARD_FAIL": "false"]).tls.revocationHardFail);
}

// #171: the `CAMUNDA_SDK_INITIATION_RETRY_BACKPRESSURE` setting.
unittest
{
    enum k = "CAMUNDA_SDK_INITIATION_RETRY_BACKPRESSURE";
    assert(!CamundaConfig.fromMap(null).retry.retryInitiationBackpressure);
    assert(CamundaConfig.fromMap([k: "true"]).retry.retryInitiationBackpressure);
    assert(!CamundaConfig.fromMap([k: "false"]).retry.retryInitiationBackpressure);
    assert(CamundaConfig.fromMap([k: "on"]).retry.retryInitiationBackpressure);
    assert(!CamundaConfig.fromMap([k: "maybe"]).retry.retryInitiationBackpressure);
}

// #168: the `CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME` setting.
unittest
{
    assert(!CamundaConfig.fromMap(null).retry.retryUnknownOutcome);
    assert(CamundaConfig.fromMap(["CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME": "true"]).retry.retryUnknownOutcome);
    assert(!CamundaConfig.fromMap(["CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME": "FALSE"]).retry.retryUnknownOutcome);
    auto env = function string(string k) @safe {
        return k == "CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME" ? "true" : null;
    };
    assert(CamundaConfig.resolve(null, env).retry.retryUnknownOutcome);
    assert(!CamundaConfig.resolve(["CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME": "false"], env).retry.retryUnknownOutcome);
    assert(CamundaConfig.fromMap(["CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME": "on"]).retry.retryUnknownOutcome);
    assert(!CamundaConfig.fromMap(["CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME": "maybe"]).retry.retryUnknownOutcome);
}
