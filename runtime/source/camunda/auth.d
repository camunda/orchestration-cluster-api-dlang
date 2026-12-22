/// Authentication strategies and token management.
///
/// OAUTH (client-credentials, in-memory + optional disk cache), BASIC,
/// BEARER (static token), NONE.
module camunda.auth;

@safe:

import camunda.clock : Clock;
import camunda.config : AuthStrategy, CamundaConfig;
import camunda.errors;
import camunda.http;
import camunda.jsonx;
import camunda.safeio;
import std.format : format;
import std.json;
import std.string : representation;

/// File operations of the OAuth disk cache. Each call runs on a thread of
/// its own, so a slow or hung filesystem cannot block token preparation or
/// `close` (camunda/orchestration-cluster-api-dlang#82). Implementations
/// must be callable from any thread.
package abstract class DiskCacheIo
{
    /// The file's text, or null when it does not exist. May throw.
    abstract string read(string path);
    /// Write `text` to `path` atomically. May throw.
    abstract void write(string path, string text);
}

private final class FileCacheIo : DiskCacheIo
{
    override string read(string path)
    {
        if (!pathExists(path)) return null;
        return readRawText(path);
    }

    override void write(string path, string text)
    {
        import std.path : dirName;
        makeDirRecurse(dirName(path));
        auto tmp = uniqueTempPath(path);
        // Each write has its own temp file, so one left by a failed write
        // or rename would never be reused: remove it (best effort).
        scope (failure) try removePath(tmp); catch (Exception) {}
        writeText(tmp, text);
        renamePath(tmp, path);
    }
}

private shared ulong diskWriteSeq;

/// A temporary path next to `path` that no other write uses: the PID alone
/// is not enough, because a timed-out write can outlive its client and
/// overlap a replacement client's write in the same process.
private string uniqueTempPath(string path)
{
    import core.atomic : atomicOp;
    import std.conv : to;
    return path ~ ".tmp-" ~ thisPidString() ~ "-" ~ atomicOp!"+="(diskWriteSeq, 1).to!string;
}

unittest
{
    assert(uniqueTempPath("a") != uniqueTempPath("a"));
}

// A failed rename does not leave the write's temp file behind.
unittest
{
    import std.conv : to;
    import std.file : dirEntries, mkdirRecurse, rmdirRecurse, SpanMode;
    import std.process : thisProcessID;
    const dir = "oauth-cache-tmpclean-" ~ thisProcessID.to!string;
    mkdirRecurse(dir ~ "/target/sub"); // a non-empty directory: rename onto it fails
    scope (exit) rmdirRecurse(dir);
    bool threw;
    try new FileCacheIo().write(dir ~ "/target", "{}");
    catch (Exception) threw = true;
    assert(threw, "rename onto a non-empty directory did not fail");
    import std.path : baseName;
    foreach (e; dirEntries(dir, SpanMode.shallow))
        assert(baseName(e.name) == "target", "temp file left behind: " ~ e.name);
}

private struct DiskReadResult
{
    bool ok;
    string text;
}

private void diskReadWorker(ThreadSafe!DiskCacheIo io, string path, Chan!DiskReadResult res)
{
    DiskReadResult r;
    try
    {
        r.text = io.get.read(path);
        r.ok = true;
    }
    catch (Exception) {}
    res.put(r);
}

private void diskWriteWorker(ThreadSafe!DiskCacheIo io, string path, string text, Chan!bool res)
{
    bool ok;
    try
    {
        io.get.write(path, text);
        ok = true;
    }
    catch (Exception) {}
    res.put(ok);
}

private struct CachedToken
{
    string token;
    long refreshAfterMono;
    long refreshAfterWall;
}

/// Resolves and applies authentication to outgoing requests.
///
/// Thread-safe: one thread at a time holds the fetch slot to refresh the
/// token, so when a token expires one thread fetches it and the others wait
/// for it. After `close` no wait for the slot, disk cache read or write, or
/// token request starts, and a waiter gives up within `fetchWaitPollMs`.
final class Authentication
{
    import camunda.safeio : Lock;
    // The token fetch slot (one item when free): taken with a timed wait,
    // so a waiter notices `close` instead of blocking behind a slow fetch.
    private Chan!int fetchSlot;
    private shared bool closing;
    private Lock cacheLock;  // guards `cached`/`hasCached`, held only briefly
    private AuthStrategy strategy;
    private string oauthUrl;
    private string clientId;
    private string clientSecret;
    private string audience;
    private string oauthScope;
    private string basicUsername;
    private string basicPassword;
    private string bearerToken;
    private string oauthCacheDir;
    // Set once a cache operation overran `diskCacheTimeoutMs`: the cache is
    // then skipped for the life of this instance, so a hung filesystem
    // costs one bounded wait (and one stuck thread), not one per refresh.
    private shared bool diskCacheDisabled;
    /// How long a disk cache read or write may take before the cache is
    /// treated as absent. Tests lower it.
    package long diskCacheTimeoutMs = 2_000;
    // Tests only: replaces the file operations of the disk cache.
    package DiskCacheIo diskCacheIo;
    // Tests only: makes cache worker launches fail (1: reads, 2: writes).
    package int failDiskLaunch;
    private Clock clock;
    private CachedToken cached;
    private bool hasCached;
    // The engine token requests run on; null means `defaultEngine`. A
    // `Transport` sets its own so that closing it also joins OAuth I/O.
    private HttpEngine tokenEngine;
    // CAMUNDA_TLS_REVOCATION_HARD_FAIL: the token request carries the client
    // secret, so it gets the same revocation policy as API requests.
    private bool revocationHardFail;
    // Tests only: replaces the token request.
    package HttpResponse delegate(HttpRequest) @safe tokenPerformOverride;

    this(const ref CamundaConfig config, Clock clock)
    {
        this.strategy = config.authStrategy;
        this.oauthUrl = config.oauthUrl;
        this.clientId = config.clientId;
        this.clientSecret = config.clientSecret;
        this.audience = config.tokenAudience;
        this.oauthScope = config.oauthScope;
        this.basicUsername = config.basicAuthUsername;
        this.basicPassword = config.basicAuthPassword;
        this.bearerToken = config.bearerToken;
        this.oauthCacheDir = config.oauthCacheDir;
        this.revocationHardFail = config.tls.revocationHardFail;
        this.clock = clock;
        this.fetchSlot = Chan!int.make;
        this.fetchSlot.put(1);
        this.cacheLock = new Lock;
        this.diskCacheIo = new FileCacheIo;
    }

    // Tests only: drop the in-memory token so the next request refreshes.
    package void forgetCachedToken()
    {
        cacheLock.run({ hasCached = false; });
    }

    AuthStrategy authStrategy() const { return strategy; }

    /// Run token requests on `engine` (null: the process-wide default).
    /// Configuration: set it before the instance is shared.
    void engine(HttpEngine engine) { tokenEngine = engine; }

    /// Stop authenticating: from now on a token that is not cached in
    /// memory is not read from disk, fetched, or written to disk, and
    /// `headers` throws `CamundaException` (`engineClosedError`) instead.
    /// Threads waiting for another's fetch give up. Idempotent.
    void close()
    {
        import core.atomic : atomicStore;
        atomicStore(closing, true);
    }

    package bool isClosing() const
    {
        import core.atomic : atomicLoad;
        return atomicLoad(closing);
    }

    private void ensureNotClosing() const
    {
        if (isClosing) throw new CamundaException(engineClosedError);
    }

    /// How often a thread waiting for the fetch slot checks for `close`.
    enum long fetchWaitPollMs = 50;

    private string withFetchSlot(scope string delegate() @safe f)
    {
        int v;
        for (;;)
        {
            ensureNotClosing();
            if (fetchSlot.takeFor(v, fetchWaitPollMs)) break;
        }
        scope (exit) fetchSlot.put(1);
        return f();
    }

    /// Headers to attach to an API request. Refreshes the OAuth token if needed.
    string[string] headers()
    {
        string[string] h;
        final switch (strategy)
        {
        case AuthStrategy.none:
            break;
        case AuthStrategy.basic:
            h["Authorization"] = "Basic " ~ basicToken(basicUsername, basicPassword);
            break;
        case AuthStrategy.bearer:
            h["Authorization"] = "Bearer " ~ bearerToken;
            break;
        case AuthStrategy.oauth:
            h["Authorization"] = "Bearer " ~ withFetchSlot(&accessToken);
            break;
        }
        return h;
    }

    /// The headers when they are ready without blocking: always for `none`
    /// `basic` and `bearer`, and for OAuth while a valid token is cached in memory.
    /// Returns false when getting them would fetch (or read) a token; call
    /// `headers` off any latency-sensitive thread then.
    bool tryHeaders(out string[string] h)
    {
        if (strategy != AuthStrategy.oauth)
        {
            h = headers();
            return true;
        }
        string token;
        const now = clock.nowMs();
        cacheLock.run({
            if (hasCached && now < cached.refreshAfterMono) token = cached.token;
        });
        if (!token.length) return false;
        h["Authorization"] = "Bearer " ~ token;
        return true;
    }

    private string accessToken()
    {
        const now = clock.nowMs();
        string token;
        cacheLock.run({
            if (hasCached && now < cached.refreshAfterMono) token = cached.token;
        });
        if (token.length) return token;
        ensureNotClosing();
        auto disk = readDiskToken();
        // Closed while the read was in flight: fail like an interrupted read.
        ensureNotClosing();
        if (disk.token.length && clock.nowMs() < disk.refreshAfterMono)
        {
            cacheLock.run({ cached = disk; hasCached = true; });
            return disk.token;
        }
        ensureNotClosing();
        auto fetched = fetchToken();
        // Closed while the request was in flight: drop the token rather
        // than start a disk write that `close` would wait for.
        ensureNotClosing();
        writeDiskToken(fetched);
        // Closed while the write was blocked: fail like an interrupted read.
        ensureNotClosing();
        cacheLock.run({ cached = fetched; hasCached = true; });
        return fetched.token;
    }

    private string cacheFilePath() const
    {
        if (!oauthCacheDir.length) return null;
        import std.digest.crc : crc32Of, crcHexString;
        auto key = oauthUrl ~ "\0" ~ clientId ~ "\0" ~ audience;
        auto hex = crcHexString(crc32Of(key));
        return oauthCacheDir ~ "/camunda-oauth-" ~ hex ~ ".json";
    }

    /// Wait for a cache operation's result on `res`, at most
    /// `diskCacheTimeoutMs`, giving up early at `close`. On a timeout the
    /// disk cache is disabled; the operation's thread is left to finish (a
    /// blocked syscall cannot be cancelled) and its result is dropped.
    private bool awaitDisk(T)(Chan!T res, out T v)
    {
        import core.atomic : atomicStore;
        const deadline = monoNowMs() + diskCacheTimeoutMs;
        for (;;)
        {
            if (isClosing) return false;
            const left = deadline - monoNowMs();
            if (left <= 0)
            {
                atomicStore(diskCacheDisabled, true);
                return false;
            }
            if (res.takeFor(v, left < fetchWaitPollMs ? left : fetchWaitPollMs)) return true;
        }
    }

    /// Start a cache worker. The cache is optional, so a launch failure
    /// (e.g. no threads left) disables it instead of failing authentication.
    private bool launchDisk(int kind, scope void delegate() @safe spawn)
    {
        import core.atomic : atomicStore;
        try
        {
            if (failDiskLaunch & kind) throw new Exception("test: launch failed");
            spawn();
            return true;
        }
        catch (Exception)
        {
            atomicStore(diskCacheDisabled, true);
            return false;
        }
    }

    private bool diskCacheUsable() const
    {
        import core.atomic : atomicLoad;
        return !atomicLoad(diskCacheDisabled) && cacheFilePath() !is null;
    }

    private CachedToken readDiskToken()
    {
        CachedToken none;
        if (!diskCacheUsable) return none;
        auto res = Chan!DiskReadResult.make;
        if (!launchDisk(1, { spawnDaemon(&diskReadWorker,
                ThreadSafe!DiskCacheIo.assumeThreadSafe(diskCacheIo), cacheFilePath(), res); }))
            return none;
        DiskReadResult r;
        if (!awaitDisk(res, r) || !r.ok || r.text is null) return none;
        try
        {
            auto j = parseJSON(r.text);
            CachedToken t;
            auto tv = jsonGet(j, "access_token");
            if (tv.type != JSONType.string || !tv.str.length) return none;
            t.token = tv.str;
            auto refreshWall = jsonGetLong(j, "refresh_after_unix_ms");
            auto nowWall = clock.nowWallMs();
            auto now = clock.nowMs();
            t.refreshAfterWall = refreshWall;
            t.refreshAfterMono = refreshWall > nowWall ? now + (refreshWall - nowWall) : now;
            return t;
        }
        catch (Exception)
        {
            return none;
        }
    }

    private void writeDiskToken(const ref CachedToken token)
    {
        if (!diskCacheUsable) return;
        auto obj = emptyObject();
        jsonSet(obj, "access_token", JSONValue(token.token));
        jsonSet(obj, "refresh_after_unix_ms", JSONValue(token.refreshAfterWall));
        auto res = Chan!bool.make;
        // Best-effort: a failed or overrunning write only loses the cache.
        if (!launchDisk(2, { spawnDaemon(&diskWriteWorker,
                ThreadSafe!DiskCacheIo.assumeThreadSafe(diskCacheIo), cacheFilePath(), obj.toString, res); }))
            return;
        bool ok;
        awaitDisk(res, ok);
    }

    private CachedToken fetchToken()
    {
        if (!oauthUrl.length) throw new ConfigException("CAMUNDA_OAUTH_URL is required for OAUTH");
        if (!clientId.length) throw new ConfigException("CAMUNDA_CLIENT_ID is required for OAUTH");
        if (!clientSecret.length) throw new ConfigException("CAMUNDA_CLIENT_SECRET is required for OAUTH");

        import std.uri : encodeComponent;
        string form = "grant_type=client_credentials"
            ~ "&client_id=" ~ encodeComponent(clientId)
            ~ "&client_secret=" ~ encodeComponent(clientSecret);
        if (audience.length) form ~= "&audience=" ~ encodeComponent(audience);
        if (oauthScope.length) form ~= "&scope=" ~ encodeComponent(oauthScope);

        HttpRequest req;
        req.method = "POST";
        req.url = oauthUrl;
        req.body_ = form;
        req.contentType = "application/x-www-form-urlencoded";
        req.headers["Accept"] = "application/json";
        req.revocationHardFail = revocationHardFail;
        auto engine = tokenEngine is null ? defaultEngine() : tokenEngine;
        auto res = performTokenRequest(() => tokenPerformOverride !is null
            ? tokenPerformOverride(req) : engine.perform(req));

        if (res.status < 200 || res.status >= 300)
        {
            auto a = new AuthException(format("token endpoint returned HTTP %s: %s", res.status, res.body_));
            a.outage = isTokenEndpointOutageStatus(res.status);
            throw a;
        }

        JSONValue payload;
        try payload = parseJSON(res.body_);
        catch (Exception e)
        {
            auto a = new AuthException("failed to parse token response: " ~ e.msg, __FILE__, __LINE__, e);
            a.malformed = true;
            throw a;
        }

        // Only a nonempty JSON string is a token: `jsonGetString` would
        // stringify a number or object, and caching that sends a bearer the
        // server can only reject.
        const tokenValue = jsonGet(payload, "access_token");
        const token = tokenValue.type == JSONType.string ? tokenValue.str : null;
        if (!token.length)
        {
            auto a = new AuthException("OAuth token response did not contain an access_token.");
            a.malformed = true;
            throw a;
        }
        auto expiresIn = jsonGetLong(payload, "expires_in");
        if (expiresIn <= 0) expiresIn = 60;
        auto lead = expiresIn > 30 ? expiresIn - 30 : 1;
        CachedToken c;
        c.token = token;
        c.refreshAfterMono = clock.nowMs() + lead * 1000;
        c.refreshAfterWall = clock.nowWallMs() + lead * 1000;
        return c;
    }
}

/// Run a token request, mapping its transport failures to `AuthException`.
/// The API request that needed the token was never sent, so neither a
/// network error nor an abandonment at close may escape as such: a
/// `RequestAbandonedException` would report an unknown outcome, and a
/// `NetworkException` would be retried as if the API call had failed.
private HttpResponse performTokenRequest(scope HttpResponse delegate() @safe op)
{
    import camunda.http : engineClosedError;
    try return op();
    catch (RequestAbandonedException e)
    {
        auto a = new AuthException("OAuth token request abandoned at close: " ~ e.msg, __FILE__, __LINE__, e);
        a.closing = true;
        throw a;
    }
    catch (NetworkException e)
    {
        auto a = new AuthException("Failed to reach the OAuth token endpoint: " ~ e.msg, __FILE__, __LINE__, e);
        a.outage = true;
        throw a;
    }
    catch (CamundaException e)
    {
        // A refused or queued token request on a closed engine.
        if (typeid(e) !is typeid(CamundaException) || e.msg != engineClosedError) throw e;
        auto a = new AuthException("OAuth token request refused at close: " ~ e.msg, __FILE__, __LINE__, e);
        a.closing = true;
        throw a;
    }
}

unittest
{
    import std.exception : collectException;
    import camunda.retry : isJobCommandRetryable, isRetryable, isUnknownOutcome;
    Exception[] causes = [new RequestAbandonedException("closed"), new NetworkException("connection refused")];
    foreach (cause; causes)
    {
        auto e = collectException(performTokenRequest(delegate HttpResponse() { throw cause; }));
        assert(cast(AuthException) e !is null);
        assert(!isUnknownOutcome(e));
        assert(!isRetryable(e));
        assert(!isJobCommandRetryable(e));
        assert((cast(AuthException) e).closing == (cast(RequestAbandonedException) cause !is null));
    }
    import camunda.http : engineClosedError;
    auto closed = collectException(performTokenRequest(delegate HttpResponse() {
        throw new CamundaException(engineClosedError); }));
    assert(cast(AuthException) closed !is null && (cast(AuthException) closed).closing);
}

/// `@trusted`: `std.base64.encode` takes/returns `ubyte[]`/`char[]`; we copy
/// the result into an owned string.
string basicToken(string user, string pass) @trusted
{
    import std.base64 : Base64;
    auto raw = (user ~ ":" ~ pass).representation;
    return Base64.encode(raw).idup;
}

unittest
{
    assert(basicToken("demo", "demo") == "ZGVtbzpkZW1v");
}

unittest
{
    import camunda.clock : TestClock;
    CamundaConfig cfg;
    cfg.authStrategy = AuthStrategy.none;
    auto auth = new Authentication(cfg, new TestClock);
    assert(auth.headers().length == 0);
}

unittest
{
    import camunda.clock : TestClock;
    CamundaConfig cfg;
    cfg.authStrategy = AuthStrategy.basic;
    cfg.basicAuthUsername = "demo";
    cfg.basicAuthPassword = "demo";
    auto auth = new Authentication(cfg, new TestClock);
    assert(auth.headers()["Authorization"] == "Basic ZGVtbzpkZW1v");
}

unittest
{
    import camunda.clock : TestClock;
    CamundaConfig cfg;
    cfg.authStrategy = AuthStrategy.bearer;
    cfg.bearerToken = "static-tok";
    auto auth = new Authentication(cfg, new TestClock);
    assert(auth.headers()["Authorization"] == "Bearer static-tok");
    string[string] h;
    assert(auth.tryHeaders(h) && h["Authorization"] == "Bearer static-tok");
}

// camunda/orchestration-cluster-api-dlang#122: the OAuth token request carries
// the client secret, so it follows CAMUNDA_TLS_REVOCATION_HARD_FAIL too.
unittest
{
    import camunda.clock : TestClock;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.conv : to;
    foreach (hard; [false, true])
    {
        const dir = buildPath(tempDir, "camunda-auth-revocation-" ~ thisProcessID.to!string ~ "-" ~ hard.to!string);
        mkdirRecurse(dir);
        scope (exit) rmdirRecurse(dir);
        auto cfg = CamundaConfig.fromMap([
            "CAMUNDA_AUTH_STRATEGY": "OAUTH", "CAMUNDA_OAUTH_URL": "https://idp.example/token",
            "CAMUNDA_CLIENT_ID": "id", "CAMUNDA_CLIENT_SECRET": "secret",
            "CAMUNDA_OAUTH_CACHE_DIR": dir,
            "CAMUNDA_TLS_REVOCATION_HARD_FAIL": hard ? "true" : "false"]);
        auto auth = new Authentication(cfg, new TestClock);
        bool seen;
        auth.tokenPerformOverride = (HttpRequest req) {
            seen = req.revocationHardFail;
            HttpResponse r;
            r.status = 200;
            r.body_ = `{"access_token":"tok","expires_in":3600}`;
            return r;
        };
        auth.headers();
        assert(seen == hard);
    }
}

// Token endpoint failures by class: an outage (connection error, timeout,
// 5xx, 408/429) is marked `outage`; an unusable 2xx (not JSON, no string
// token) is marked `malformed`, not `outage`; a credential rejection
// (400/401/403) is neither.
unittest
{
    import camunda.clock : TestClock;
    import std.exception : collectException;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.conv : to;
    static struct Case { string name; int status; string body_; bool network; bool timeout; bool outage; bool malformed; }
    static immutable Case[] cases = [
        Case("connection error", 0, "", true, false, true),
        Case("timeout", 0, "", false, true, true),
        Case("HTTP 500", 500, "oops", false, false, true),
        Case("HTTP 502", 502, "", false, false, true),
        Case("HTTP 503", 503, "", false, false, true),
        Case("HTTP 408", 408, "", false, false, true),
        Case("HTTP 429", 429, "", false, false, true),
        Case("2xx not JSON", 200, "<html>", false, false, false, true),
        Case("2xx no token", 200, `{}`, false, false, false, true),
        Case("2xx numeric token", 200, `{"access_token":12345}`, false, false, false, true),
        Case("2xx object token", 200, `{"access_token":{"a":1}}`, false, false, false, true),
        Case("2xx empty token", 200, `{"access_token":""}`, false, false, false, true),
        Case("HTTP 400 invalid_grant", 400, `{"error":"invalid_grant"}`, false, false, false),
        Case("HTTP 401 invalid_client", 401, `{"error":"invalid_client"}`, false, false, false),
        Case("HTTP 403", 403, "", false, false, false),
    ];
    const dir = buildPath(tempDir, "camunda-auth-outage-" ~ thisProcessID.to!string);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    foreach (c; cases)
    {
        auto cfg = CamundaConfig.fromMap([
            "CAMUNDA_AUTH_STRATEGY": "OAUTH", "CAMUNDA_OAUTH_URL": "https://idp.example/token",
            "CAMUNDA_CLIENT_ID": "id", "CAMUNDA_CLIENT_SECRET": "secret",
            "CAMUNDA_OAUTH_CACHE_DIR": dir]);
        auto auth = new Authentication(cfg, new TestClock);
        auth.tokenPerformOverride = (HttpRequest req) {
            if (c.network) throw new NetworkException("connection refused");
            if (c.timeout) throw new NetworkException("operation timed out");
            HttpResponse r;
            r.status = c.status;
            r.body_ = c.body_;
            return r;
        };
        auto e = cast(AuthException) collectException(auth.headers());
        assert(e !is null, c.name);
        assert(e.outage == c.outage, c.name);
        assert(e.malformed == c.malformed, c.name);
        assert(!e.closing, c.name);
    }
}
