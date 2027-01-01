/// HTTP: libcurl's multi interface on POSIX (`camunda.curlio`), WinHTTP on
/// Windows (`camunda.winhttp`), both behind an `HttpEngine` that runs
/// requests on its own I/O thread. Auth headers, mTLS, retries and
/// backpressure sit above this.
module camunda.http;

@safe:

import camunda.errors;
import camunda.jsonx;
import camunda.safeio : Chan, JoinHandle, Lock, ThreadSafe, cancelStopAtExit, ownText, readBytes, spawn, spawnBackground,
    stopAtExit;
import camunda.transport : hasHeaderNamed, mergeHeadersCaseInsensitive;
import std.json;
import std.string : toLower;

struct HttpRequest
{
    string method = "GET";
    string url;
    string[string] headers;
    string body_;
    const(ubyte)[] rawBody;
    /// Content-Type of the body. Only sent when there is a body; defaults to
    /// `application/json` then. Bodiless requests carry no Content-Type.
    /// Ignored when `headers` already carries a Content-Type entry (that one
    /// is sent instead).
    string contentType;
    /// Send an empty `Expect` header to suppress curl's `100-continue` round
    /// trip on requests with a body (gateways answer it inconsistently).
    /// Cleared by baseRequest when the caller set an explicit Expect header.
    bool suppressExpect = true;
    long timeoutMs = 30_000;
    // mTLS
    string certPath;
    string keyPath;
    string caPath;
    string keyPassphrase;
    /// Inline PEM (CAMUNDA_MTLS_CERT / _KEY / _CA). Never written to disk:
    /// curl gets them as blobs. At most one of `x` and `xPath` is set.
    string certPem;
    string keyPem;
    string caPem;
    /// PKCS#12 client certificate + key (CAMUNDA_TLS_KEYSTORE_PATH/_PASSWORD).
    string keystorePath;
    string keystorePassword;
    /// A long poll (job activation): see `WireRequest.longPoll`.
    bool longPoll;
    /// Send on a new connection, never a reused one: see
    /// `WireRequest.freshConnection`.
    bool freshConnection;
    /// Do not send at or after this `monoNowMs` instant: see
    /// `WireRequest.sendBeforeMonoMs`.
    long sendBeforeMonoMs = long.max;
    /// Fail when the server certificate's revocation status is unknown or
    /// offline (CAMUNDA_TLS_REVOCATION_HARD_FAIL). WinHTTP only; off by default.
    /// Last, so the public field layout only grows.
    bool revocationHardFail;
    /// Send the request bytes at most once: see `WireRequest.singleSend`.
    bool singleSend;
    /// Admitted by the transport pool: see `WireRequest.pooled`.
    bool pooled;
    /// See `WireRequest.sendBeforeBestEffort`.
    bool sendBeforeBestEffort;
}

struct HttpResponse
{
    int status;
    string body_;
    immutable(ubyte)[] bytes;
    string contentType;
    /// New connections the request opened (0: it reused a pooled one;
    /// unknown on Windows, reported as 0).
    long connects;
    /// When the request's bytes went on the wire, and when its response
    /// arrived (`monoNowMs`); 0 when unknown.
    long sentAtMs, respondedAtMs;
    /// Filled by `Transport` from the transport pool (transport.pool-overflow):
    /// admission until the bytes were on the wire, and from then until the
    /// response.
    long queuedMs, serverMs;
}

/// The active backend of libcurl's `ssl_version` string.
private string activeTlsBackend(string sslVersion)
{
    import std.string : indexOf, strip;
    // MultiSSL builds list the inactive backends in parentheses, before or
    // after the active one: `OpenSSL/3.0.8 (GnuTLS/3.7.9)` or
    // `(SecureTransport) LibreSSL/3.3.6`. Remove every parenthesized segment
    // wherever it occurs so only the active backend decides blob support.
    // An unbalanced `(` drops the rest (fail closed: unknown => unsupported).
    string ssl;
    {
        string rest = sslVersion;
        for (;;)
        {
            const open = rest.indexOf('(');
            if (open < 0) { ssl ~= rest; break; }
            ssl ~= rest[0 .. open];
            const close = rest[open .. $].indexOf(')');
            if (close < 0) break;
            rest = rest[open + close + 1 .. $];
        }
    }
    ssl = ssl.strip;
    return ssl;
}

/// mbedTLS parses PEM only when the buffer's counted length includes a
/// terminating NUL (`mbedtls_x509_crt_parse`, `mbedtls_pk_parse_key`), and
/// curl's mbedTLS backend passes cert/key blobs through as-is
/// (curl 7.78 `lib/vtls/mbedtls.c`). Include the terminator for that backend.
private string nulTerminatedFor(string sslVersion, string pem)
{
    import std.algorithm.searching : canFind;
    if (!pem.length || !activeTlsBackend(sslVersion).canFind("mbedTLS")) return pem;
    return pem[$ - 1] == '\0' ? pem : pem ~ "\0";
}

unittest
{
    assert(nulTerminatedFor("mbedTLS/3.6.0", "PEM") == "PEM\0");
    assert(nulTerminatedFor("mbedTLS/3.6.0", "PEM\0") == "PEM\0");
    assert(nulTerminatedFor("mbedTLS/3.6.0", "") == "");
    assert(nulTerminatedFor("OpenSSL/3.0.8", "PEM") == "PEM");
    assert(nulTerminatedFor("OpenSSL/3.0.8 (mbedTLS/3.6.0)", "PEM") == "PEM");
    assert(nulTerminatedFor("(OpenSSL/3.0.8) mbedTLS/3.6.0", "PEM") == "PEM\0");
}

/// The CAMUNDA_MTLS_* settings whose inline PEM a given libcurl cannot
/// consume, decided purely from the reported TLS backend and libcurl version.
/// Setting a blob option successfully is not proof of support: several
/// backends accept the option and then silently ignore the blob
/// (<https://curl.se/libcurl/c/tls-options.html>). Inline credentials that
/// never reach the TLS handshake would let a server with optional client
/// authentication accept the request without mTLS, so unsupported
/// combinations must fail closed before any request is sent.
///
/// `sslVersion` is libcurl's `ssl_version` string and `versionNum` its
/// `version_num`. Certificate, key and CA blobs are checked separately, each
/// against the backends whose curl source actually loads that (PEM) blob and
/// the first libcurl release that did so
/// (<https://curl.se/libcurl/c/CURLOPT_SSLCERT_BLOB.html>,
/// <https://curl.se/libcurl/c/CURLOPT_SSLKEY_BLOB.html>,
/// <https://curl.se/libcurl/c/CURLOPT_CAINFO_BLOB.html>):
///
/// $(UL
///   $(LI cert blob: OpenSSL family from 7.71, mbedTLS from 7.78, wolfSSL
///        from 8.10, rustls from 8.23. Schannel takes only PKCS#12 cert
///        blobs, not PEM, so it is treated as unsupported.)
///   $(LI key blob: OpenSSL family from 7.71, mbedTLS from 7.78, wolfSSL
///        from 8.10, rustls from 8.23. GnuTLS and Schannel ignore it.)
///   $(LI CA blob: OpenSSL family and Schannel from 7.77, mbedTLS from 7.81,
///        rustls from 7.82, wolfSSL from 8.2, GnuTLS from 8.18.)
/// )
private string[] missingInlinePemSupport(string sslVersion, uint versionNum,
    bool caPem, bool certPem, bool keyPem)
{
    import std.algorithm.searching : canFind;

    const ssl = activeTlsBackend(sslVersion);


    const v = versionNum;
    const opensslFamily = ssl.canFind("OpenSSL") || ssl.canFind("LibreSSL")
        || ssl.canFind("BoringSSL") || ssl.canFind("AWS-LC") || ssl.canFind("quictls");
    const gnutls = ssl.canFind("GnuTLS");
    const mbedtls = ssl.canFind("mbedTLS");
    const wolfssl = ssl.canFind("wolfSSL");
    const rustls = ssl.canFind("rustls");
    const schannel = ssl.canFind("Schannel");

    string[] missing;
    if (certPem)
    {
        const certOk = (opensslFamily && v >= 0x07_47_00) // 7.71.0
            || (mbedtls && v >= 0x07_4E_00)  // 7.78.0
            || (wolfssl && v >= 0x08_0A_00)  // 8.10.0
            || (rustls && v >= 0x08_17_00);  // 8.23.0
        if (!certOk) missing ~= "CAMUNDA_MTLS_CERT";
    }
    if (keyPem)
    {
        const keyOk = (opensslFamily && v >= 0x07_47_00) // 7.71.0
            || (mbedtls && v >= 0x07_4E_00)  // 7.78.0
            || (wolfssl && v >= 0x08_0A_00)  // 8.10.0
            || (rustls && v >= 0x08_17_00);  // 8.23.0
        if (!keyOk) missing ~= "CAMUNDA_MTLS_KEY";
    }
    if (caPem)
    {
        const caOk = (opensslFamily && v >= 0x07_4D_00) // 7.77.0
            || (schannel && v >= 0x07_4D_00) // 7.77.0
            || (rustls && v >= 0x07_52_00)   // 7.82.0
            || (mbedtls && v >= 0x07_51_00)  // 7.81.0
            || (wolfssl && v >= 0x08_02_00)  // 8.2.0
            || (gnutls && v >= 0x08_12_00);  // 8.18.0
        if (!caOk) missing ~= "CAMUNDA_MTLS_CA";
    }
    return missing;
}

/// The running libcurl's TLS backend and version number. Must run after
/// `curlGlobalInitOnce`.
version (Windows) {} else
private auto curlVersionProbe()
{
    import etc.c.curl : CURLVERSION_NOW, curl_version_info;
    import std.string : fromStringz;
    static struct Probe { string ssl; uint num; }
    // `@trusted`: `curl_version_info` returns a pointer to libcurl's own
    // static, never-freed info struct; `ssl_version` is a static
    // NUL-terminated string and `version_num` a plain integer. All read-only.
    return () @trusted {
        auto i = curl_version_info(CURLVERSION_NOW);
        return i is null ? Probe("", 0)
            : Probe(i.ssl_version is null ? "" : fromStringz(i.ssl_version).idup, i.version_num);
    }();
}

/// Test seam for the libcurl pre-send hook, so tests of both behaviours run
/// the same on every libcurl. Never set outside tests.
package enum SendHookMode : int
{
    detect = 0,    /// use the hook when the running libcurl has it (production)
    missing = 1,   /// behave like libcurl < 7.80: never send a bounded request
    emulated = 2,  /// behave like libcurl >= 7.80; where the hook is absent, the
                   /// latest send time is only checked when the transfer starts
}
package shared int sendHookMode = SendHookMode.detect;

/// The current `sendHookMode`.
package SendHookMode currentSendHookMode()
{
    import core.atomic : atomicLoad;
    return cast(SendHookMode) atomicLoad(sendHookMode);
}

/// The modes a test of a bounded job-command retry runs under, so both
/// behaviours are covered whatever libcurl the host has. WinHTTP always
/// bounds the send time, so Windows has one behaviour.
package SendHookMode[] sendHookTestModes()
{
    version (Windows) return [SendHookMode.detect];
    else return [SendHookMode.missing, SendHookMode.emulated];
}

/// Whether this HTTP backend can enforce a request's latest send time right
/// before it goes out. libcurl before 7.80 has no pre-send hook: there a
/// request with a latest send time (a bounded job-command retry) is never
/// sent and ends as `notSent` with `sendHookMissingError`, unless it sets
/// `sendBeforeBestEffort`.
bool sendDeadlineEnforceable()
{
    version (Windows) return true;
    else
    {
        import camunda.curlio : curlGlobalInitOnce;
        final switch (currentSendHookMode())
        {
            case SendHookMode.missing: return false;
            case SendHookMode.emulated: return true;
            case SendHookMode.detect:
                curlGlobalInitOnce();
                return curlVersionProbe().num >= 0x07_50_00;
        }
    }
}

/// Thin probe: read the running libcurl's backend + version and decide.
/// Must run after libcurl is initialized (`curlGlobalInitOnce`, which `toWire`
/// calls first); `curl_version_info` is not documented as
/// safe to call before that.
version (Windows) {} else
private string[] curlTlsBackendMissingBlobs(const ref HttpRequest req, out string sslVersion)
{
    import etc.c.curl : CURLVERSION_NOW, curl_version_info;
    import std.string : fromStringz;

    const probe = curlVersionProbe();
    sslVersion = probe.ssl;
    return missingInlinePemSupport(probe.ssl, probe.num,
        req.caPem.length != 0, req.certPem.length != 0, req.keyPem.length != 0);
}

unittest
{
    // cert/key blobs: OpenSSL family from 7.71.
    assert(missingInlinePemSupport("OpenSSL/3.0.8", 0x07_47_00, false, true, true).length == 0);
    assert(missingInlinePemSupport("OpenSSL/3.0.8", 0x07_46_00, false, true, true)
        == ["CAMUNDA_MTLS_CERT", "CAMUNDA_MTLS_KEY"]);
    // wolfSSL: cert and key blobs from 8.10.
    assert(missingInlinePemSupport("wolfSSL/5.7.2", 0x08_0A_00, false, true, true).length == 0);
    assert(missingInlinePemSupport("wolfSSL/5.7.2", 0x08_09_00, false, true, true)
        == ["CAMUNDA_MTLS_CERT", "CAMUNDA_MTLS_KEY"]);
    // mbedTLS: cert and key blobs from 7.78, alone or mixed with files.
    assert(missingInlinePemSupport("mbedTLS/3.6.0", 0x07_4E_00, false, true, false).length == 0);
    assert(missingInlinePemSupport("mbedTLS/3.6.0", 0x07_4E_00, false, false, true).length == 0);
    assert(missingInlinePemSupport("mbedTLS/3.6.0", 0x08_12_00, false, true, true).length == 0);
    assert(missingInlinePemSupport("mbedTLS/3.6.0", 0x07_4D_00, false, true, true)
        == ["CAMUNDA_MTLS_CERT", "CAMUNDA_MTLS_KEY"]);
    // rustls: cert and key blobs from 8.23.
    assert(missingInlinePemSupport("rustls-ffi/0.15.0/rustls/0.23", 0x08_17_00, false, true, true)
        .length == 0);
    assert(missingInlinePemSupport("rustls/1.0", 0x08_16_00, false, true, true).length == 2);
    // GnuTLS ignores client cert/key blobs; Schannel takes PKCS#12 only, no key blob.
    assert(missingInlinePemSupport("GnuTLS/3.7.9", 0x08_12_00, false, true, true).length == 2);
    assert(missingInlinePemSupport("Schannel", 0x08_00_00, false, true, true)
        == ["CAMUNDA_MTLS_CERT", "CAMUNDA_MTLS_KEY"]);

    // CA blob per-backend minimum versions.
    assert(missingInlinePemSupport("OpenSSL/3.0.8", 0x07_4D_00, true, false, false).length == 0);
    assert(missingInlinePemSupport("rustls/1.0", 0x07_52_00, true, false, false).length == 0);
    assert(missingInlinePemSupport("rustls/1.0", 0x07_51_00, true, false, false)
        == ["CAMUNDA_MTLS_CA"]);
    assert(missingInlinePemSupport("mbedTLS/3.6.0", 0x07_51_00, true, false, false).length == 0);
    assert(missingInlinePemSupport("mbedTLS/3.6.0", 0x07_50_00, true, false, false)
        == ["CAMUNDA_MTLS_CA"]);
    assert(missingInlinePemSupport("wolfSSL/5.6", 0x08_02_00, true, false, false).length == 0);
    assert(missingInlinePemSupport("wolfSSL/5.6", 0x08_01_00, true, false, false)
        == ["CAMUNDA_MTLS_CA"]);
    assert(missingInlinePemSupport("GnuTLS/3.7.9", 0x08_12_00, true, false, false).length == 0);
    assert(missingInlinePemSupport("GnuTLS/3.7.9", 0x08_11_00, true, false, false)
        == ["CAMUNDA_MTLS_CA"]);
    // Schannel takes the CA blob from 7.77.
    assert(missingInlinePemSupport("Schannel", 0x07_4D_00, true, false, false).length == 0);
    assert(missingInlinePemSupport("Schannel", 0x07_4C_00, true, false, false)
        == ["CAMUNDA_MTLS_CA"]);
    // Unknown backend: fail closed for everything.
    assert(missingInlinePemSupport("SecureTransport", 0x08_17_00, true, true, true).length == 3);

    // MultiSSL: only the active backend (before the parenthesized list) decides.
    // Active OpenSSL must not be rejected because an inactive GnuTLS is listed.
    assert(missingInlinePemSupport("OpenSSL/3.0.8 (GnuTLS/3.7.9)", 0x08_12_00, true, true, true)
        .length == 0);
    // Active GnuTLS must not be authorized by an inactive supported name.
    assert(missingInlinePemSupport("GnuTLS/3.7.9 (OpenSSL/3.0.8)", 0x08_12_00, false, true, true)
        .length == 2);
    // Inactive rustls must not authorize the CA blob for active GnuTLS < 8.18.
    assert(missingInlinePemSupport("GnuTLS/3.7.9 (rustls/1.0)", 0x08_11_00, true, false, false)
        == ["CAMUNDA_MTLS_CA"]);
    // Leading inactive backend (macOS: `(SecureTransport) LibreSSL/3.3.6`).
    assert(missingInlinePemSupport("(SecureTransport) LibreSSL/3.3.6", 0x08_07_01, true, true, true)
        .length == 0);
    // A leading inactive supported name must not authorize the active backend.
    assert(missingInlinePemSupport("(OpenSSL/3.0.8) GnuTLS/3.7.9", 0x08_12_00, false, true, false)
        == ["CAMUNDA_MTLS_CERT"]);
    // Unbalanced parenthesis: everything after `(` is ignored (fail closed).
    assert(missingInlinePemSupport("GnuTLS/3.7.9 (OpenSSL/3.0.8", 0x08_12_00, false, true, false)
        == ["CAMUNDA_MTLS_CERT"]);
}

/// A request as handed to an `HttpEngine`'s I/O thread: an immutable copy,
/// so it may cross threads.
struct WireRequest
{
    string method;
    string url;
    /// `name, value` pairs, in no particular order.
    immutable(string[2])[] headers;
    immutable(ubyte)[] body_;
    string contentType;
    bool suppressExpect;
    long timeoutMs;
    string certPath, keyPath, caPath, keyPassphrase;
    string certPem, keyPem, caPem;
    string keystorePath, keystorePassword;
    /// A long poll (job activation): it may wait on the server for a long
    /// time, so it does not count against the engine's connection limit.
    bool longPoll;
    /// Open a new connection for this request. libcurl silently re-sends a
    /// request whose reused connection closed before any answer; for a
    /// command that must not be sent twice (an unfenced `failJob` /
    /// `throwError`, #84) a fresh connection rules that out.
    bool freshConnection;
    /// The latest send time (`monoNowMs`, exclusive). Checked when the
    /// transfer would start, after any wait for a connection: a request
    /// still unsent then is delivered as `HttpResult.notSent`.
    long sendBeforeMonoMs = long.max;
    bool revocationHardFail; // last: the public field layout only grows
    /// Send the request at most once on the wire. libcurl silently re-sends
    /// a request whose reused connection closed before any answer; that
    /// hidden send is not counted by any retry loop, so a retried command
    /// would go out more often than its attempt budget allows (#176). With
    /// this set, a second send is stopped (the attempt ends as a network
    /// error after sending); without libcurl's pre-send hook (before 7.80)
    /// the request goes on a new connection instead.
    bool singleSend;
    /// Admitted by the transport pool, which counts one stream per
    /// connection: the request is kept on HTTP/1.1 so HTTP/2 never
    /// multiplexes two calls on one socket. Other requests (OAuth token
    /// fetches, standalone `perform`) keep HTTP/2 negotiation.
    bool pooled;
    /// Without libcurl's pre-send hook (before 7.80), send the request
    /// anyway when `sendBeforeMonoMs` is still ahead as the transfer starts,
    /// instead of never sending it (`sendHookMissingError`). For the first
    /// send of a job command: refusing those would stop every job.
    bool sendBeforeBestEffort;

    /// The request this was made from.
    HttpRequest toRequest() const
    {
        HttpRequest r;
        r.method = method;
        r.url = url;
        foreach (h; headers) r.headers[h[0]] = h[1];
        r.rawBody = body_;
        r.contentType = contentType;
        r.suppressExpect = suppressExpect;
        r.timeoutMs = timeoutMs;
        r.certPath = certPath;
        r.keyPath = keyPath;
        r.caPath = caPath;
        r.keyPassphrase = keyPassphrase;
        r.certPem = certPem;
        r.keyPem = keyPem;
        r.caPem = caPem;
        r.keystorePath = keystorePath;
        r.keystorePassword = keystorePassword;
        r.revocationHardFail = revocationHardFail;
        r.longPoll = longPoll;
        r.freshConnection = freshConnection;
        r.sendBeforeMonoMs = sendBeforeMonoMs;
        r.singleSend = singleSend;
        r.pooled = pooled;
        r.sendBeforeBestEffort = sendBeforeBestEffort;
        return r;
    }
}

/// Copy `req` for the I/O thread. Throws a `CamundaException` for what can
/// never be sent (an unsupported method, inline PEM this libcurl would
/// drop) before anything reaches the network.
WireRequest toWire(const ref HttpRequest req)
{
    switch (req.method)
    {
    case "GET", "POST", "PUT", "PATCH", "DELETE": break;
    default: throw new CamundaException("unsupported HTTP method: " ~ req.method);
    }
    string sslVersion;
    version (Windows) {}
    else
    {
        import camunda.curlio : curlGlobalInitOnce;
        // `curl_version_info` is only documented as safe after global init.
        curlGlobalInitOnce();
        // Fail closed when this libcurl's TLS backend would silently drop
        // the inline PEM (curl.se support table).
        if (const missing = curlTlsBackendMissingBlobs(req, sslVersion))
        {
            import std.array : join;
            throw new CamundaException("inline PEM (" ~ missing.join(", ") ~ ") is not supported by"
                ~ " this libcurl's TLS backend; set the matching *_PATH file settings instead");
        }
    }
    WireRequest w;
    w.method = req.method;
    w.url = req.url;
    foreach (k, v; req.headers) w.headers ~= [k, v];
    if (req.rawBody.length) w.body_ = req.rawBody.idup;
    else if (req.body_.length) w.body_ = cast(immutable(ubyte)[]) req.body_;
    w.contentType = req.contentType;
    w.suppressExpect = req.suppressExpect;
    w.timeoutMs = req.timeoutMs > 0 ? req.timeoutMs : 30_000;
    w.certPath = req.certPath;
    w.keyPath = req.keyPath;
    w.caPath = req.caPath;
    w.keyPassphrase = req.keyPassphrase;
    w.certPem = nulTerminatedFor(sslVersion, req.certPem);
    w.keyPem = nulTerminatedFor(sslVersion, req.keyPem);
    w.caPem = req.caPem;
    w.keystorePath = req.keystorePath;
    w.keystorePassword = req.keystorePassword;
    w.revocationHardFail = req.revocationHardFail;
    w.longPoll = req.longPoll;
    w.freshConnection = req.freshConnection;
    w.sendBeforeMonoMs = req.sendBeforeMonoMs;
    w.singleSend = req.singleSend;
    w.pooled = req.pooled;
    w.sendBeforeBestEffort = req.sendBeforeBestEffort;
    return w;
}

/// The outcome of a submitted request.
struct HttpResult
{
    /// The caller's tag, passed through.
    long tag;
    /// The response (any HTTP status) when `error` is empty.
    HttpResponse response;
    /// Why no response arrived (connection refused, timeout, ...).
    string error;
    /// `error` is a configuration problem (a TLS setting libcurl refused),
    /// not a network one.
    bool configError;
    /// `error` is an authentication failure (the token request failed):
    /// `get` throws `AuthException`, as the blocking transport does.
    bool authError;
    /// With `authError`: the token request was cut short because the
    /// client is closing (`AuthException.closing`; #91).
    bool authClosing;
    /// `error` ends a request that was in flight when the engine closed:
    /// `get` throws `RequestAbandonedException` (the outcome is unknown).
    bool abandoned;
    /// The request was never sent: its latest send time passed while it
    /// waited (`get` throws `SendDeadlineException`).
    bool notSent;
    /// With a network `error`: how far the request got before it failed.
    SendStage stage;
    /// With `authError`: the token endpoint was unavailable, not a
    /// credential rejection (`AuthException.outage`). Appended last so
    /// positional `HttpResult` literals keep their meaning.
    bool authOutage;
    /// With `authError`: the token endpoint answered 2xx with an unusable
    /// body (`AuthException.malformed`). Appended last, as `authOutage`.
    bool authMalformed;
    /// The transport pool refused the call before sending it: `get` throws a
    /// status-0 `BackpressureException`, as the blocking path does.
    bool poolRejected;
    /// New connections the backend opened for this call, whatever its
    /// outcome; -1 when the backend cannot tell (WinHTTP). The transport
    /// pool reconciles its count of open connections from this and
    /// `connectionGone`, and rolls back a reservation the call never used.
    long connectionsOpened = -1;
    /// Whether the connection the call last used was closed when it ended
    /// (`Connection: close`, a dropped or refused socket): 1 closed, 0 still
    /// open, -1 unknown (WinHTTP, or a libcurl without CURLINFO_ACTIVESOCKET).
    int connectionGone = -1;
    /// Sockets open in the call's pool connection cache right after the
    /// call was done with its connection; -1 when the backend cannot tell
    /// (WinHTTP, an unpooled call). `socketSeq` orders these snapshots
    /// (0: none): the transport pool reconciles its count of open
    /// connections from the newest one once no call is in flight.
    long poolSockets = -1;
    /// ditto
    long socketSeq;

    /// Whether the call certainly never went on the wire: a send deadline,
    /// a pool refusal, a configuration or authentication failure, or a
    /// network error before any request byte was sent.
    bool neverSent() const pure nothrow @nogc
    {
        return notSent || poolRejected || configError || authError
            || (error.length > 0 && stage == SendStage.notSent);
    }

    /// The response; throws `AuthException` for an authentication
    /// failure, `CamundaException` for a configuration problem, or
    /// `NetworkException` when there is none.
    HttpResponse get() const
    {
        import std.algorithm.searching : startsWith;
        enum authPrefix = "authentication error: ";
        if (authError)
        {
            auto a = new AuthException(error.startsWith(authPrefix) ? error[authPrefix.length .. $] : error);
            a.closing = authClosing;
            a.outage = authOutage;
            a.malformed = authMalformed;
            throw a;
        }
        if (abandoned) throw new RequestAbandonedException(error);
        if (poolRejected) throw new PoolRejectedException(error);
        if (notSent) throw new SendDeadlineException(error);
        if (configError) throw new CamundaException(error);
        if (error.length)
        {
            auto n = new NetworkException(error);
            n.stage = stage;
            throw n;
        }
        return cast(HttpResponse) response;
    }
}

/// Where an `HttpEngine` delivers results. `deliver` runs on the I/O
/// thread: it must be quick, must not throw, and must be thread-safe.
///
/// Shutdown contract (#200): `deliver` may call the owner's `close`
/// (`Transport.close`, `AdmissionPool.close`); there `close` only requests
/// the shutdown and returns at once. `deliver` must not wait for another
/// thread to finish `close`: that thread may be joining the one running
/// `deliver`. A `close` on any other thread returns after every `deliver`
/// it ended has finished.
abstract class HttpSink
{
    abstract void deliver(HttpResult result) @safe;
}

/// An `HttpSink` that puts every result on a channel.
final class ChanSink : HttpSink
{
    private Chan!HttpResult ch;
    this(Chan!HttpResult ch) { this.ch = ch; }
    override void deliver(HttpResult result) { ch.put(result); }

    /// A sink for `ch`, as other threads may hold it.
    static ThreadSafe!HttpSink of(Chan!HttpResult ch)
    {
        // `ch` is the only state, and a channel is thread-safe.
        return ThreadSafe!HttpSink.assumeThreadSafe(new ChanSink(ch));
    }
}

/// A submitted request, queued for the I/O thread.
struct Submission
{
    WireRequest req;
    ThreadSafe!HttpSink sink;
    long tag;
    /// When it was submitted (`monoNowMs`): its timeout runs from here, so
    /// time spent queued for a connection counts against it.
    long submittedMs;
    /// Identifies a queued ordinary request on Windows, where a request may
    /// expire in the queue before any pool thread takes it.
    long id;

    /// What is left of the request's timeout; 0 or less when it expired
    /// while queued.
    long remainingMs(long nowMs) const
    {
        return req.timeoutMs - (nowMs - submittedMs);
    }

    /// Whether its latest send time has passed at `nowMs`.
    bool sendDeadlinePassed(long nowMs) const
    {
        return nowMs >= req.sendBeforeMonoMs;
    }
}

/// The result for a submission whose latest send time passed before it
/// was sent.
HttpResult sendDeadlineResult(ref const Submission s)
{
    HttpResult r;
    r.tag = s.tag;
    r.notSent = true;
    r.error = "not sent: the latest send time passed before a connection was free";
    return r;
}

/// The error of a bounded request that this libcurl cannot send safely.
enum sendHookMissingError = "not sent: this libcurl has no pre-send hook (7.80 or later is needed),"
    ~ " so a request with a latest send time is never sent; upgrade libcurl to retry job commands";

/// The result for a bounded submission not sent because libcurl lacks the
/// pre-send hook (see `sendDeadlineEnforceable`).
HttpResult sendHookMissingResult(ref const Submission s)
{
    HttpResult r;
    r.tag = s.tag;
    r.notSent = true;
    r.error = sendHookMissingError;
    return r;
}

/// The result for a submission whose timeout ran out before it was sent.
HttpResult queuedTimeout(ref const Submission s)
{
    HttpResult r;
    r.tag = s.tag;
    import std.conv : to;
    r.stage = SendStage.notSent;
    r.error = "Timeout was reached: queued for a connection for longer than the "
        ~ s.req.timeoutMs.to!string ~ " ms timeout";
    return r;
}

/// The message of a request refused or cut short by `HttpEngine.close`.
enum string engineClosedError = "the HTTP engine is closed";

/// The result for a submission the closed engine will not send (or sent
/// and abandoned): a configuration error, so it is never retried.
HttpResult closedResult(ref const Submission s)
{
    HttpResult r;
    r.tag = s.tag;
    r.error = engineClosedError;
    r.configError = true;
    return r;
}

/// The result for a queued submission that was never sent because the
/// I/O thread failed to start.
HttpResult startFailedResult(ref const Submission s, string why)
{
    HttpResult r;
    r.tag = s.tag;
    // A configuration error, not a send deadline: nothing was attempted, so
    // there is no earlier error to rethrow and no retry would help.
    r.configError = true;
    r.error = "not sent: the HTTP I/O thread failed to start: " ~ why;
    return r;
}

/// The result for a request in flight when the engine closed: it was sent,
/// so the server may have applied it. Not retried, and reported as an
/// unknown outcome rather than a configuration error.
HttpResult abandonedResult(ref const Submission s)
{
    HttpResult r;
    r.tag = s.tag;
    r.error = engineClosedError;
    r.abandoned = true;
    return r;
}

/// Runs HTTP requests on its own I/O thread over a small pool of keep-alive
/// connections, for any number of calling threads.
///
/// On POSIX one thread drives libcurl's multi interface: every request of
/// every caller runs there, and at most `maxConnections` ordinary requests
/// are in flight at once (more wait in a queue), so the number of
/// connections and file descriptors does not grow with the number of
/// threads that send requests. Long polls (`HttpRequest.longPoll`, job
/// activation) do not count against the limit, so a waiting activation
/// never holds back a completion. On Windows a pool of at most
/// `maxConnections` threads (plus one per long poll) runs WinHTTP.
///
/// The I/O thread starts with the first request and exits after a few
/// seconds without work (closing its connections); the next request starts
/// it again. `close` stops and joins every thread the engine started.
/// The engine whose thread this is (I/O, pool or reaper thread); see
/// `HttpEngine.onEngineThread`.
package Object engineThreadOf;

final class HttpEngine
{
    private Lock lock;
    private Lock closeLock;
    /// Test hook, under `lock` right before the I/O thread starts: true
    /// fails the start.
    version (unittest) private bool delegate() @safe _failSpawn;
    /// Set by `close`: no request is accepted, the threads exit.
    private bool closed;
    private Chan!Submission queue;
    private int maxConns;
    /// Long polls the connection cache keeps room for (outside `maxConns`).
    private int longPollConns = 8;
    private shared long opened, sent;
    version (Windows) {} else
    {
        /// Numbers each queued submission, so a failed I/O thread start can
        /// tell the submission whose `submit` throws from the others.
        private long nextSubmitId;
    }
    version (Windows)
    {
        /// Threads serving ordinary requests (at most `maxConns`), and the
        /// idle ones among them. Each keeps its own WinHTTP session.
        private int threads, idle, waiting;
        /// Long polls wait on their own threads (one per concurrent poll),
        /// so they never take an ordinary thread's place or its connection.
        private Chan!Submission pollQueue;
        private int pollThreads, pollIdle, pollWaiting;
        /// Ordinary requests no pool thread has taken yet, and their ids: the
        /// reaper thread delivers the timeout of one that expires in the
        /// queue, and whichever of it and a pool thread removes the id from
        /// `live` first owns the result, so it is delivered exactly once.
        private Submission[] pending;
        private bool[long] live;
        private long nextId;
        private bool reaping;
        /// Every pool and reaper thread started and not yet joined.
        private JoinHandle[] started;
        // `waiting` counts queued requests no thread has taken yet: an idle
        // thread may already hold one it has not reported, so a new request
        // starts a thread unless there are more idle threads than waiting ones.
    }
    else
    {
        private bool running;
        /// The I/O thread (running, or the last one, which has exited or
        /// is exiting); joined before the next starts and by `close`.
        private JoinHandle io;
        /// The I/O thread's multi handle while it runs (only for wakeups).
        private void* multi;
    }

    /// The `stopAtExit` registration made when the first thread started
    /// (0 before that, and after `close`).
    private size_t exitStop;

    /// Idle time after which the I/O thread exits.
    enum long idleExitMs = 5_000;

    /// An engine for at most `maxConnections` ordinary requests at once
    /// (and the default 8 long-poll connections).
    this(int maxConnections = 16)
    {
        this(maxConnections, 8);
    }

    /// `longPolls`: connections the long-poll pool may hold on this engine,
    /// so the shared connection cache keeps them alive too.
    this(int maxConnections, int longPolls)
    {
        longPollConns = longPolls > 0 ? longPolls : 8;
        lock = new Lock;
        closeLock = new Lock;
        queue = Chan!Submission.make;
        version (Windows) pollQueue = Chan!Submission.make;
        maxConns = maxConnections > 0 ? maxConnections : 16;
    }

    /// This engine as other threads may hold it.
    ThreadSafe!HttpEngine threadSafe()
    {
        // Every mutable member is behind `lock`, atomic, or a channel.
        return ThreadSafe!HttpEngine.assumeThreadSafe(this);
    }

    /// Most ordinary requests in flight at once.
    int maxConnections() const { return maxConns; }

    /// Long-poll connections the connection cache is sized for.
    int longPollConnections() const { return longPollConns; }

    /// Connections opened so far (libcurl's count of new connections).
    long connectionsOpened() const
    {
        import core.atomic : atomicLoad;
        return atomicLoad(opened);
    }

    /// Requests finished so far.
    long requestsSent() const
    {
        import core.atomic : atomicLoad;
        return atomicLoad(sent);
    }

    /// Send `req` and wait for the response. Connection failures throw
    /// `NetworkException`; HTTP error statuses are returned, not thrown.
    HttpResponse perform(const ref HttpRequest req)
    {
        auto ch = Chan!HttpResult.make;
        submit(req, ChanSink.of(ch), 0);
        HttpResult r;
        ch.take(r);
        return r.get;
    }

    /// Queue `req` and return at once; the result goes to `sink` (on the
    /// I/O thread) carrying `tag`. Throws only for a request that can never
    /// be sent (see `toWire`).
    void submit(const ref HttpRequest req, ThreadSafe!HttpSink sink, long tag)
    {
        import camunda.safeio : monoNowMs;
        auto s = Submission(toWire(req), sink, tag, monoNowMs);
        bool refused;
        scope (success) if (refused) throw new CamundaException(engineClosedError);
        version (Windows)
        {
            lock.run({
                if (closed)
                {
                    refused = true;
                    return;
                }
                // Start any thread before the request is published: if a
                // start throws, nothing is queued, so no thread can still
                // send the request (and release its pool slot) after the
                // caller has been told it failed (#199). The threads take
                // `lock` before they look at the queue, so none misses it.
                if (s.req.longPoll)
                {
                    if (pollWaiting + 1 > pollIdle)
                    {
                        pollThreads++;
                        try startThread(&poolLoop, true);
                        catch (Exception e)
                        {
                            pollThreads--;
                            throw e;
                        }
                    }
                    pollWaiting++;
                    pollQueue.put(s);
                }
                else
                {
                    if (!reaping)
                    {
                        reaping = true;
                        try startThread(&reapLoop);
                        catch (Exception e)
                        {
                            reaping = false;
                            throw e;
                        }
                    }
                    if (waiting + 1 > idle && threads < maxConns)
                    {
                        threads++;
                        try startThread(&poolLoop, false);
                        catch (Exception e)
                        {
                            threads--;
                            throw e;
                        }
                    }
                    s.id = ++nextId;
                    live[s.id] = true;
                    pending ~= s;
                    waiting++;
                    queue.put(s);
                }
            });
        }
        else
        {
            // The last I/O thread may still be retiring (`detach` or
            // `crashed`): it notifies the cache-dropped callbacks, which
            // take `lock`, after giving up the engine. Its notification
            // must land before a replacement thread opens (and reports)
            // new connections, or it would count those closed (#199). So
            // the replacement is started only after the retiring thread is
            // joined, outside `lock`, under `closeLock`: `close` holds it
            // too, so it never misses (or double-joins) a retiring thread.
            bool start;
            lock.run({
                if (closed)
                {
                    refused = true;
                    return;
                }
                s.id = ++nextSubmitId;
                queue.put(s);
                if (!running)
                {
                    // Claim the start; later submits only queue (no
                    // `multi` to wake) until the new thread attaches.
                    running = true;
                    start = true;
                }
                else if (multi !is null)
                {
                    import camunda.curlio : multiWakeup;
                    multiWakeup(multi);
                }
            });
            if (start) startIoThread(s.id);
        }
    }

    version (Windows) {} else
    {
        /// Join the retiring I/O thread, then start its replacement (or,
        /// once closed, end what is queued). Called by the `submit` that
        /// claimed the start.
        private void startIoThread(long ownId)
        {
            // Results are delivered only after `closeLock` is released: a
            // sink is caller code and may wait for a lock held by a thread
            // in `close`, which waits for `closeLock` (#200).
            Submission[] ended;
            HttpResult[] results;
            Exception failure;
            scope (exit)
                foreach (i, ref q; ended) deliverQuietly(q, results[i]);
            closeLock.run({
                auto retired = lock.run({ auto h = io; io = JoinHandle.init; return h; });
                retired.join(false);
                const spawned = lock.run({
                    if (closed) return false;
                    import camunda.curlio : ioLoop;
                    try
                    {
                        version (unittest)
                            if (_failSpawn !is null && _failSpawn()) throw new Exception("injected thread start failure");
                        io = spawnBackground(&ioLoop, threadSafe);
                    }
                    catch (Exception e)
                    {
                        // No thread owns the queue: take back everything
                        // queued for this start (#199). The caller's own
                        // submission fails by the exception `submit`
                        // rethrows; every other one gets a not-sent result,
                        // so each is ended exactly once and a later start
                        // never sends one whose slot was released.
                        failure = e;
                        running = false;
                        Submission q;
                        while (queue.tryTake(q))
                            if (q.id != ownId)
                            {
                                ended ~= q;
                                results ~= startFailedResult(q, e.msg);
                            }
                        return false;
                    }
                    stopThreadsAtExit();
                    return true;
                });
                if (spawned || failure !is null) return;
                // `close` ran first (it drains under `closeLock` too) or is
                // waiting for us: end anything queued meanwhile.
                Submission q;
                while (queue.tryTake(q))
                {
                    ended ~= q;
                    results ~= closedResult(q);
                }
            });
            if (failure !is null) throw failure;
        }
    }

    /// Whether the calling thread is one this engine started (its I/O
    /// thread, or a Windows pool or reaper thread): `close` joins it.
    bool onEngineThread() const { return engineThreadOf is cast(const Object) this; }

    /// Stop the engine: refuse new requests (`submit` throws), end the
    /// queued ones (and on POSIX the ones in flight) with a
    /// `CamundaException` ("the HTTP engine is closed", never retried),
    /// and wait for every thread the
    /// engine started to return. Once it returns, no engine thread is
    /// running. Bounded: the POSIX I/O thread abandons its transfers at
    /// once; a Windows pool thread finishes the request it is in (within
    /// that request's timeout) first. Idempotent and thread-safe; a second
    /// call also waits for the threads.
    void close()
    {
        // Ended requests are delivered after `closeLock` is released (see
        // `startIoThread`).
        Submission[] ended;
        HttpResult[] results;
        scope (exit)
            foreach (i, ref q; ended) deliverQuietly(q, results[i]);
        closeLock.run({
            // Take the registration and mark closed together, so no thread
            // started after this point can register a new one. Cancel it
            // only once every thread is joined and the queues are drained
            // (as `Transport.close` does), so a runtime exit racing this
            // close still waits for the engine threads.
            const exitId = lock.run({ const id = exitStop; exitStop = 0; closed = true; return id; });
            scope (exit) cancelStopAtExit(exitId);
            version (Windows)
            {
                JoinHandle[] hs;
                lock.run({
                    closed = true;
                    hs = started;
                    started = null;
                    // Wake every idle pool thread now rather than after
                    // its idle timeout: a stop signal each.
                    Submission stop;
                    stop.id = stopSignal;
                    foreach (_; 0 .. threads) queue.put(stop);
                    foreach (_; 0 .. pollThreads) pollQueue.put(stop);
                });
                foreach (ref h; hs) h.join(false);
                // A request no thread took (they all exited): end it.
                Submission s;
                while (queue.tryTake(s))
                    if (s.id != stopSignal && lock.run({ return live.remove(s.id); }))
                    {
                        ended ~= s;
                        results ~= closedResult(s);
                    }
                while (pollQueue.tryTake(s))
                    if (s.id != stopSignal)
                    {
                        ended ~= s;
                        results ~= closedResult(s);
                    }
            }
            else
            {
                JoinHandle h;
                lock.run({
                    closed = true;
                    h = io;
                    io = JoinHandle.init;
                    if (multi !is null)
                    {
                        import camunda.curlio : multiWakeup;
                        multiWakeup(multi);
                    }
                });
                h.join(false);
                // Nothing is queued without a running I/O thread, but end
                // anything left rather than drop it silently.
                Submission s;
                while (queue.tryTake(s))
                {
                    ended ~= s;
                    results ~= closedResult(s);
                }
            }
        });
    }

    /// Whether `close` was called.
    bool isClosed() { return lock.run({ return closed; }); }

    /// Under `lock`, once a thread has started: have the runtime `close`
    /// this engine at exit unless it is closed first, so no engine thread
    /// outlives the runtime (see `stopAtExit`).
    private void stopThreadsAtExit()
    {
        if (exitStop != 0) return;
        auto self = this;
        exitStop = stopAtExit(() nothrow @safe {
            try self.close();
            catch (Exception) {}
        });
    }

    /// Engine threads alive now (for tests and diagnostics).
    int threadsAlive()
    {
        return lock.run({
            int n;
            version (Windows) { foreach (ref h; started) if (h.running) n++; }
            else { if (io.running) n++; }
            return n;
        });
    }

    private static void deliverQuietly(ref Submission s, HttpResult r)
    {
        try s.sink.get.deliver(r);
        catch (Exception) {}
    }

    /// Register `f`, called (on the engine's I/O thread, with no engine
    /// lock held) each time the engine drops its connection cache: every
    /// idle pooled connection is closed then (e.g. the idle I/O thread
    /// exits). Admission pools use it to forget those sockets.
    ///
    /// Internal bookkeeping only (`package`, #200): `f` runs on the retiring
    /// I/O thread after `detach` has marked the engine stopped, so it must
    /// never call `submit` (that would restart the engine and join the very
    /// thread it runs on) or any caller code.
    package void onCacheDropped(void delegate() @safe nothrow f)
    {
        lock.run({ cacheDropped ~= f; });
    }

    private void delegate() @safe nothrow[] cacheDropped;

    // #200: the cache-drop notification is not a public callback; caller
    // code reaching it could resubmit from the retiring I/O thread.
    unittest
    {
        static assert(__traits(getVisibility, HttpEngine.onCacheDropped) == "package");
    }

    private void notifyCacheDropped()
    {
        auto fs = lock.run(() => cacheDropped.dup);
        foreach (f; fs) f();
    }

    version (Windows) {} else
    {
        /// Sockets open in the ordinary and long-poll pool caches (#223).
        private shared int ordinarySockets, longPollSockets;
        /// Most sockets the ordinary pool cache keeps (0: `maxConns`).
        private shared int ordinarySocketCap;
        private shared int longPollSocketCap;
        private shared long socketSeq;

        /// Sockets open in the ordinary (or long-poll) pool's connection
        /// cache: connecting, carrying a request, or idle.
        int pooledSocketsOpen(bool longPoll) const
        {
            import core.atomic : atomicLoad;
            return longPoll ? atomicLoad(longPollSockets) : atomicLoad(ordinarySockets);
        }

        /// Keep at most `cap` sockets in the ordinary pool's cache (the
        /// transport pool's connections; `maxConnections` also covers
        /// unpooled requests). Takes effect for the next I/O thread.
        package void limitPooledSockets(int cap)
        {
            import core.atomic : atomicStore;
            atomicStore(ordinarySocketCap, cap > 0 ? cap : 0);
        }

        /// Keep at most `cap` sockets in each long-poll pool's cache (one
        /// pool's admission cap; `longPollConnections` is the budget of all
        /// long-poll pools together). Takes effect for the next I/O thread.
        package void limitLongPollSockets(int cap)
        {
            import core.atomic : atomicStore;
            atomicStore(longPollSocketCap, cap > 0 ? cap : 0);
        }

        /// Most sockets one ordinary (or long-poll) pool cache keeps.
        package int pooledSocketCap(bool longPoll) const
        {
            import core.atomic : atomicLoad;
            if (longPoll)
            {
                const l = atomicLoad(longPollSocketCap);
                return l > 0 && l < longPollConns ? l : longPollConns;
            }
            const c = atomicLoad(ordinarySocketCap);
            return c > 0 && c < maxConns ? c : maxConns;
        }

        /// A pool cache opened (`delta` 1) or closed (-1) a socket.
        package void socketsChanged(bool longPoll, int delta) nothrow @nogc
        {
            import core.atomic : atomicOp;
            if (longPoll) atomicOp!"+="(longPollSockets, delta);
            else atomicOp!"+="(ordinarySockets, delta);
        }

        /// The next socket snapshot number (from 1).
        package long nextSocketSeq() nothrow @nogc
        {
            import core.atomic : atomicOp;
            return atomicOp!"+="(socketSeq, 1);
        }
    }

    package void counted(long newConnections)
    {
        import core.atomic : atomicOp;
        atomicOp!"+="(opened, newConnections);
        atomicOp!"+="(sent, 1);
    }

    package bool next(out Submission s) { return queue.tryTake(s); }

    version (Windows) {} else
    {
        /// The I/O thread started with multi handle `m`.
        package void attach(void* m) { lock.run({ multi = m; }); }

        /// The idle I/O thread asks to exit: true (and the engine is
        /// stopped) unless a request arrived meanwhile.
        package bool detach()
        {
            const gone = lock.run({
                if (queue.tryTake(pendingAfterDetach)) return false;
                running = false;
                multi = null;
                return true;
            });
            // The multi handle and its connection cache go with the thread.
            if (gone) notifyCacheDropped();
            return gone;
        }

        /// Whether `close` was called (the I/O thread then ends everything
        /// it holds and returns).
        package bool closing() { return lock.run({ return closed; }); }

        /// The I/O thread returns after `close`: forget its multi handle
        /// before it is freed, so a later `close` never wakes a freed one.
        package void closedExit() { crashed(); }

        /// A request `detach` found, for the I/O thread to pick up.
        package Submission pendingAfterDetach;

        /// The I/O thread is dying: the next request starts a new one.
        package void crashed()
        {
            lock.run({
                running = false;
                multi = null;
            });
            notifyCacheDropped();
        }
    }

    version (Windows)
    {
        /// `Submission.id` of the signal `close` sends each pool thread.
        private enum long stopSignal = -1;

        /// Start a pool or reaper thread (under `lock`), keeping its handle
        /// for `close`; threads that have returned are joined first.
        private void startThread(Args...)(void function(ThreadSafe!HttpEngine, Args) @safe fn, Args args)
        {
            JoinHandle[] keep;
            foreach (ref h; started)
                if (h.running) keep ~= h;
                else h.join(false);
            started = keep;
            started ~= spawnBackground(fn, threadSafe, args);
            stopThreadsAtExit();
        }

        private static void poolLoop(ThreadSafe!HttpEngine self, bool polls)
        {
            auto e = self.get;
            engineThreadOf = e;
            auto q = polls ? e.pollQueue : e.queue;
            for (;;)
            {
                Submission s;
                e.lock.run({ if (polls) e.pollIdle++; else e.idle++; });
                const got = q.takeFor(s, idleExitMs);
                const exit = e.lock.run({
                    if (polls) e.pollIdle--; else e.idle--;
                    if (e.closed) return true;
                    if (got || q.tryTake(s))
                    {
                        if (polls) e.pollWaiting--; else e.waiting--;
                        return false;
                    }
                    if (polls) e.pollThreads--; else e.threads--;
                    return true;
                });
                if (exit)
                {
                    // Closing: end the request taken (if any) and leave the
                    // rest to `close`.
                    if (got && s.id != stopSignal && (polls || e.lock.run({ return e.live.remove(s.id); })))
                        deliverQuietly(s, closedResult(s));
                    return;
                }
                // The reaper may already have timed it out in the queue.
                if (!polls && !e.lock.run({ return e.live.remove(s.id); })) continue;
                import camunda.safeio : monoNowMs;
                const left = s.remainingMs(monoNowMs);
                HttpResult r;
                r.tag = s.tag;
                if (left <= 0) r = queuedTimeout(s);
                else if (s.sendDeadlinePassed(monoNowMs)) r = sendDeadlineResult(s);
                else try
                {
                    import camunda.winhttp : winHttpPerform;
                    auto req = s.req.toRequest;
                    req.timeoutMs = left;
                    r.response = winHttpPerform(req);
                    // WinHTTP does not say when the request went out
                    // (connection setup and certificate checks happen
                    // inside the call), so `sentAtMs` stays 0 and the pool
                    // leaves the queued / server split unset (#199).
                    r.response.respondedAtMs = monoNowMs;
                }
                catch (SendDeadlineException ex) r = sendDeadlineResult(s);
                catch (NetworkException ex)
                {
                    r.error = ex.msg;
                    r.stage = ex.stage;
                }
                catch (Exception ex)
                {
                    r.error = ex.msg;
                    r.configError = true;
                }
                // Without keep-alive (`freshConnection`) the call opens
                // its own connection and WinHTTP closes it afterwards;
                // otherwise WinHTTP's pool does not say (-1: unknown).
                if (s.req.freshConnection && !r.notSent && !r.configError && r.stage != SendStage.notSent)
                {
                    r.connectionsOpened = 1;
                    r.connectionGone = 1;
                }
                e.counted(0);
                try s.sink.get.deliver(r);
                catch (Exception) {}
            }
        }

        /// Delivers the timeout of every ordinary request that expires while
        /// queued, without waiting for a pool thread to free up (a busy one
        /// may hold its connection for a whole 30 s request). Exits when no
        /// request is queued; `submit` starts it again.
        private static void reapLoop(ThreadSafe!HttpEngine self)
        {
            import camunda.safeio : monoNowMs, sleepMs;
            auto e = self.get;
            engineThreadOf = e;
            for (;;)
            {
                Submission[] expired;
                long wait = 50;
                const stop = e.lock.run({
                    if (e.closed)
                    {
                        foreach (ref s; e.pending)
                            if (e.live.remove(s.id)) expired ~= s;
                        e.pending = null;
                        e.reaping = false;
                        return true;
                    }
                    const now = monoNowMs;
                    Submission[] keep;
                    foreach (ref s; e.pending)
                    {
                        if (s.id !in e.live) continue; // a pool thread took it
                        const left = s.remainingMs(now);
                        if (left <= 0)
                        {
                            e.live.remove(s.id);
                            expired ~= s;
                        }
                        else
                        {
                            keep ~= s;
                            if (left < wait) wait = left;
                        }
                    }
                    e.pending = keep;
                    if (keep.length) return false;
                    e.reaping = false;
                    return true;
                });
                const closing = stop && e.lock.run({ return e.closed; });
                foreach (ref s; expired)
                {
                    try s.sink.get.deliver(closing ? closedResult(s) : queuedTimeout(s));
                    catch (Exception) {}
                }
                if (stop) return;
                sleepMs(wait);
            }
        }
    }
}

/// Send `req` and return the response, on the process-wide default engine
/// (`defaultEngine`). Connection failures throw `NetworkException`; HTTP
/// error statuses are returned, not thrown.
HttpResponse perform(const ref HttpRequest req)
{
    return defaultEngine().perform(req);
}

/// The engine `perform` uses: requests sent outside a `Transport` (the
/// OAuth token fetch, tests). Each `Transport` has its own.
HttpEngine defaultEngine()
{
    import camunda.safeio : liveSingleton;
    return liveSingleton!HttpEngine;
}

string encodeQuery(string[string] query)
{
    if (query is null) return "";
    import std.uri : encodeComponent;
    string out_;
    foreach (k, v; query)
    {
        if (v is null) continue;
        if (out_.length) out_ ~= "&";
        out_ ~= encodeComponent(k) ~ "=" ~ encodeComponent(v);
    }
    return out_;
}

string joinUrl(string base, string path, string[string] query = null)
{
    auto b = base;
    while (b.length && b[$ - 1] == '/') b = b[0 .. $ - 1];
    auto p = path;
    if (!p.length || p[0] != '/') p = "/" ~ p;
    auto url = b ~ p;
    auto q = encodeQuery(query);
    if (q.length) url ~= "?" ~ q;
    return url;
}

unittest
{
    assert(joinUrl("http://localhost:8080/v2", "/topology") == "http://localhost:8080/v2/topology");
    assert(joinUrl("http://localhost:8080/v2/", "topology") == "http://localhost:8080/v2/topology");
    auto q = ["a": "b c"];
    assert(joinUrl("http://x", "/p", q) == "http://x/p?a=b%20c");
}

version (unittest)
{
    /// One-shot server for `captureRequest`: sends its port on `port`, reads
    /// one whole request (head, then a Content-Length body), sends it on
    /// `seen`, and answers `200 {}`.
    private void captureServer(Chan!int port, Chan!string seen)
    {
        import std.socket : TcpSocket, InternetAddress;
        import std.conv : to;
        import std.string : indexOf, strip, toLower;
        auto listener = new TcpSocket();
        scope (exit) listener.close();
        listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        listener.listen(4);
        port.put((cast(InternetAddress) listener.localAddress).port);
        auto conn = listener.accept();
        scope (exit) conn.close();
        string got;
        ubyte[4096] chunk;
        for (;;)
        {
            const end = got.indexOf("\r\n\r\n");
            if (end >= 0)
            {
                size_t bodyLen;
                const head = got[0 .. end + 4];
                const cl = head.toLower.indexOf("\r\ncontent-length:");
                if (cl >= 0)
                {
                    auto rest = head[cl + 17 .. $];
                    bodyLen = rest[0 .. rest.indexOf("\r\n")].strip.to!size_t;
                }
                // `Expect: 100-continue`: say continue, or the body waits.
                if (got.length == head.length && bodyLen && head.toLower.indexOf("\r\nexpect: 100-continue") >= 0)
                    conn.send("HTTP/1.1 100 Continue\r\n\r\n");
                if (got.length >= head.length + bodyLen) break;
            }
            const n = conn.receive(chunk[]);
            if (n <= 0) break;
            got ~= cast(const(char)[]) chunk[0 .. n];
        }
        seen.put(got);
        conn.send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
    }

    /// Send `req` to a one-shot local server and return the raw request it
    /// received. Works the same for every backend (curl, WinHTTP), because
    /// the server reads on its own thread while the client sends.
    private string captureRequest(HttpRequest req)
    {
        import std.conv : to;
        auto port = Chan!int.make;
        auto seen = Chan!string.make;
        auto server = spawn(&captureServer, port, seen);
        int p;
        port.take(p);
        req.url = "http://127.0.0.1:" ~ p.to!string ~ "/v2/things";
        req.timeoutMs = 10_000;
        auto res = perform(req);
        assert(res.status == 200, "capture server answered " ~ res.status.to!string);
        string got;
        seen.take(got);
        server.join();
        return got;
    }

    private bool hasHeader(string raw, string line)
    {
        import std.algorithm.searching : canFind;
        import std.uni : toLower;
        return raw.toLower.canFind("\r\n" ~ line.toLower ~ "\r\n");
    }

    private string bodyOf(string raw)
    {
        import std.string : indexOf;
        const i = raw.indexOf("\r\n\r\n");
        return i < 0 ? null : raw[i + 4 .. $];
    }
}

// camunda/orchestration-cluster-api-dlang#5: method, Content-Type and body on the wire.
unittest
{
    import std.algorithm.searching : startsWith, canFind;
    import std.uni : toLower;
    foreach (m; ["POST", "PUT", "PATCH", "DELETE"])
    {
        HttpRequest req;
        req.method = m;
        req.body_ = `{"name":"n"}`;
        req.contentType = "application/json";
        auto raw = captureRequest(req);
        assert(raw.startsWith(m ~ " /v2/things HTTP/1.1\r\n"), raw);
        assert(hasHeader(raw, "content-type: application/json"), raw);
        import std.algorithm.searching : count;
        assert(raw.toLower.count("content-type:") == 1, raw); // no octet-stream duplicate
        assert(hasHeader(raw, "content-length: 12"), raw);
        assert(!raw.toLower.canFind("transfer-encoding"), raw);
        assert(!raw.toLower.canFind("expect:"), raw);
        assert(bodyOf(raw) == `{"name":"n"}`, raw);
    }
}

unittest
{
    // Multipart keeps its boundary; JSON is the default for an untyped body.
    import std.algorithm.searching : startsWith;
    HttpRequest mp;
    mp.method = "POST";
    mp.contentType = "multipart/form-data; boundary=XyZ";
    mp.rawBody = cast(const(ubyte)[]) "--XyZ\r\n\r\nhi\r\n--XyZ--\r\n";
    auto raw = captureRequest(mp);
    assert(hasHeader(raw, "content-type: multipart/form-data; boundary=XyZ"), raw);
    assert(bodyOf(raw) == "--XyZ\r\n\r\nhi\r\n--XyZ--\r\n", raw);

    HttpRequest untyped;
    untyped.method = "POST";
    untyped.body_ = "{}";
    assert(hasHeader(captureRequest(untyped), "content-type: application/json"));
}

unittest
{
    // Bodiless requests carry no Content-Type; bodiless writes send Content-Length: 0.
    import std.algorithm.searching : startsWith, canFind;
    import std.uni : toLower;
    foreach (m; ["GET", "DELETE", "POST", "PUT"])
    {
        HttpRequest req;
        req.method = m;
        auto raw = captureRequest(req);
        assert(raw.startsWith(m ~ " /v2/things HTTP/1.1\r\n"), raw);
        assert(!raw.toLower.canFind("content-type"), raw);
        if (m == "POST" || m == "PUT") assert(hasHeader(raw, "content-length: 0"), raw);
    }
}

// camunda/orchestration-cluster-api-dlang#11: custom headers on the wire.
unittest
{
    import std.algorithm.searching : canFind, count, startsWith;
    import std.uni : toLower;

    // JSON body: custom headers ride along; an Authorization entry under a
    // different case replaces the SDK one (no duplicate line).
    HttpRequest json;
    json.method = "POST";
    json.body_ = `{"name":"n"}`;
    json.contentType = "application/json";
    json.headers["Authorization"] = "Bearer sdk-token";
    json.headers["Accept"] = "application/json, */*";
    json.headers = mergeHeadersCaseInsensitive(json.headers,
        ["X-Api-Key": "secret-key", "authorization": "Bearer gateway-token"]);
    auto rawJson = captureRequest(json);
    assert(hasHeader(rawJson, "x-api-key: secret-key"), rawJson);
    assert(hasHeader(rawJson, "authorization: Bearer gateway-token"), rawJson);
    assert(!rawJson.toLower.canFind("sdk-token"), rawJson);
    assert(rawJson.toLower.count("authorization:") == 1, rawJson);
    assert(hasHeader(rawJson, "content-type: application/json"), rawJson);
    assert(bodyOf(rawJson) == `{"name":"n"}`, rawJson);

    // Multipart: the boundary Content-Type survives and custom headers are sent.
    HttpRequest mp;
    mp.method = "POST";
    mp.contentType = "multipart/form-data; boundary=XyZ";
    mp.rawBody = cast(const(ubyte)[]) "--XyZ\r\n\r\nhi\r\n--XyZ--\r\n";
    mp.headers = mergeHeadersCaseInsensitive(mp.headers, ["X-Api-Key": "secret-key"]);
    auto rawMp = captureRequest(mp);
    assert(hasHeader(rawMp, "x-api-key: secret-key"), rawMp);
    assert(hasHeader(rawMp, "content-type: multipart/form-data; boundary=XyZ"), rawMp);
    assert(bodyOf(rawMp) == "--XyZ\r\n\r\nhi\r\n--XyZ--\r\n", rawMp);

    // Bodiless: custom headers are sent, still no Content-Type.
    HttpRequest get;
    get.method = "GET";
    get.headers = mergeHeadersCaseInsensitive(get.headers, ["X-Api-Key": "secret-key"]);
    auto rawGet = captureRequest(get);
    assert(rawGet.startsWith("GET /v2/things HTTP/1.1\r\n"), rawGet);
    assert(hasHeader(rawGet, "x-api-key: secret-key"), rawGet);
    assert(!rawGet.toLower.canFind("content-type"), rawGet);
}

// camunda/orchestration-cluster-api-dlang#12: a custom Content-Type or Expect
// wins over the body-related defaults perform() would otherwise add later.
unittest
{
    import std.algorithm.searching : canFind, count, startsWith;
    import std.uni : toLower;

    // JSON body: the custom Content-Type is the only one on the wire.
    HttpRequest json;
    json.method = "POST";
    json.body_ = `{"name":"n"}`;
    json.contentType = "application/json";
    json.headers["content-type"] = "application/vnd.custom+json";
    auto rawJson = captureRequest(json);
    assert(hasHeader(rawJson, "content-type: application/vnd.custom+json"), rawJson);
    assert(rawJson.toLower.count("content-type:") == 1, rawJson);
    assert(!rawJson.canFind("application/json"), rawJson);
    assert(bodyOf(rawJson) == `{"name":"n"}`, rawJson);

    // Multipart: same, with a raw body.
    HttpRequest mp;
    mp.method = "POST";
    mp.contentType = "multipart/form-data; boundary=XyZ";
    mp.rawBody = cast(const(ubyte)[]) "--XyZ\r\n\r\nhi\r\n--XyZ--\r\n";
    mp.headers["Content-Type"] = "multipart/related; boundary=XyZ";
    auto rawMp = captureRequest(mp);
    assert(hasHeader(rawMp, "content-type: multipart/related; boundary=XyZ"), rawMp);
    assert(rawMp.toLower.count("content-type:") == 1, rawMp);
    assert(bodyOf(rawMp) == "--XyZ\r\n\r\nhi\r\n--XyZ--\r\n", rawMp);

    // Bodiless write: the custom Content-Type replaces the empty suppression
    // header, it is not overwritten by it.
    HttpRequest put;
    put.method = "PUT";
    put.headers["Content-Type"] = "application/vnd.empty";
    auto rawPut = captureRequest(put);
    assert(rawPut.startsWith("PUT /v2/things HTTP/1.1\r\n"), rawPut);
    assert(hasHeader(rawPut, "content-type: application/vnd.empty"), rawPut);
    assert(rawPut.toLower.count("content-type:") == 1, rawPut);

    // A custom Expect replaces the 100-continue suppression default.
    HttpRequest exp;
    exp.method = "POST";
    exp.body_ = "{}";
    exp.headers["Expect"] = "100-continue";
    auto rawExp = captureRequest(exp);
    assert(hasHeader(rawExp, "expect: 100-continue"), rawExp);
    assert(rawExp.toLower.count("expect:") == 1, rawExp);
}

version (unittest)
{
    /// A keep-alive HTTP/1.1 server on its own thread: answers `requests`
    /// requests with `{}`, sending each raw request (head and body, framed
    /// by Content-Length) on `seen`. The port goes out first on `out_`, the
    /// number of TCP connections it accepted last.
    private void countingServer(int requests, Chan!int out_, Chan!string seen)
    {
        import std.socket : TcpSocket, InternetAddress, Socket, SocketSet, SocketOption, SocketOptionLevel;
        import std.conv : to;
        import std.string : indexOf, toLower;
        auto listener = new TcpSocket();
        scope (exit) listener.close();
        listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
        listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        listener.listen(16);
        out_.put((cast(InternetAddress) listener.localAddress).port);
        Socket[] conns;
        string[] pending;
        int accepted, answered;
        auto set = new SocketSet();
        while (answered < requests)
        {
            set.reset();
            set.add(listener);
            foreach (c; conns) set.add(c);
            if (Socket.select(set, null, null) <= 0) continue;
            if (set.isSet(listener))
            {
                conns ~= listener.accept();
                pending ~= "";
                accepted++;
            }
            foreach (i, c; conns)
            {
                if (!set.isSet(c)) continue;
                ubyte[4096] chunk;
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
                        import std.string : strip;
                        bodyLen = rest[0 .. rest.indexOf("\r\n")].strip.to!size_t;
                    }
                    if (pending[i].length < head.length + bodyLen) break;
                    seen.put(pending[i][0 .. head.length + bodyLen]);
                    pending[i] = pending[i][head.length + bodyLen .. $];
                    c.send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}");
                    answered++;
                }
            }
        }
        foreach (c; conns) c.close();
        out_.put(accepted);
        seen.close();
    }
}

// Sequential requests on one thread reuse one connection (keep-alive)
// instead of opening a TCP connection per request, and nothing one request
// set on the reused handle (verb override, body, Content-Type) leaks into
// the next.
unittest
{
    import std.algorithm.searching : canFind, startsWith;
    import std.conv : to;
    import std.uni : toLower;
    auto ch = Chan!int.make;
    auto seen = Chan!string.make;
    auto server = spawn(&countingServer, 6, ch, seen);
    int port;
    ch.take(port);
    const base = "http://127.0.0.1:" ~ port.to!string;
    void send(string method, string body_ = null)
    {
        HttpRequest req;
        req.method = method;
        req.body_ = body_;
        req.url = base ~ "/v2/things";
        auto res = perform(req);
        assert(res.status == 200 && res.body_ == "{}", res.body_);
    }
    send("POST", `{"a":1}`);
    send("PATCH", `{"b":2}`);
    send("DELETE");
    send("GET");
    send("PUT");
    send("GET");
    string[] raw;
    string r;
    while (seen.take(r)) raw ~= r;
    int accepted;
    ch.take(accepted);
    server.join();
    assert(accepted == 1, "expected 1 connection for 6 requests, got " ~ accepted.to!string);
    assert(raw.length == 6);
    assert(raw[0].startsWith("POST /v2/things ") && bodyOf(raw[0]) == `{"a":1}`, raw[0]);
    assert(raw[1].startsWith("PATCH /v2/things ") && bodyOf(raw[1]) == `{"b":2}`, raw[1]);
    foreach (i, want; ["DELETE", "GET"])
    {
        auto req = raw[2 + i];
        assert(req.startsWith(want ~ " /v2/things "), req);
        assert(!req.toLower.canFind("content-type:"), req);
        assert(!req.toLower.canFind("content-length:") || hasHeader(req, "content-length: 0"), req);
        assert(bodyOf(req) == "", req);
    }
    assert(raw[4].startsWith("PUT /v2/things ") && hasHeader(raw[4], "content-length: 0"), raw[4]);
    assert(raw[5].startsWith("GET /v2/things ") && bodyOf(raw[5]) == "", raw[5]);
}

version (unittest)
{
    /// Answers its first request slowly: the head after `delayMs`, then the
    /// body after another `delayMs`. Puts 1 on `received` once it has the
    /// request. Every wait is bounded (10 s), so a client that never
    /// connects cannot hang the test's teardown.
    private void slowServer(Chan!int port, Chan!int received, int delayMs)
    {
        import core.thread : Thread;
        import core.time : msecs, seconds;
        import std.socket : TcpSocket, InternetAddress, SocketSet, Socket,
            SocketOptionLevel, SocketOption;
        auto listener = new TcpSocket();
        scope (exit) listener.close();
        listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        listener.listen(4);
        port.put((cast(InternetAddress) listener.localAddress).port);
        import camunda.safeio : monoNowMs;
        // A signal (the GC stopping the world for a collection on another
        // thread) interrupts `select` and `receive` with EINTR, which they
        // report as -1: retry until the deadline instead of giving up, or
        // the test waiting on `received` fails.
        const deadline = monoNowMs + 10_000;
        auto ready = new SocketSet;
        for (;;)
        {
            if (monoNowMs >= deadline) return;
            ready.reset();
            ready.add(listener);
            if (Socket.select(ready, null, null, 1.seconds) > 0) break;
        }
        auto conn = listener.accept();
        scope (exit) conn.close();
        conn.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 1.seconds);
        ubyte[4096] chunk;
        for (;;)
        {
            const n = conn.receive(chunk[]);
            if (n > 0) break;
            if (n == 0 || monoNowMs >= deadline) return;
        }
        received.put(1);
        Thread.sleep(delayMs.msecs);
        conn.send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n");
        Thread.sleep(delayMs.msecs);
        conn.send("{}");
    }
}

// `close` ends a request in flight at once (it is not retried), refuses
// later ones, and returns only after the I/O thread has exited
// (camunda/orchestration-cluster-api-dlang#79).
unittest
{
    import std.conv : to;
    import std.exception : collectException;
    import camunda.safeio : monoNowMs, sleepMs;

    auto port = Chan!int.make;
    auto received = Chan!int.make;
    auto server = spawn(&slowServer, port, received, 1_500);
    scope (exit) server.join();
    int p;
    port.take(p);
    auto engine = new HttpEngine;
    HttpRequest req;
    req.method = "GET";
    req.url = "http://127.0.0.1:" ~ p.to!string ~ "/v2/slow";
    req.timeoutMs = 10_000;
    auto results = Chan!HttpResult.make;
    engine.submit(req, ChanSink.of(results), 7);
    // Close only once the server has the request, so the transfer is in
    // flight (not merely queued) when `close` runs.
    int got;
    assert(received.takeFor(got, 10_000), "the server never received the request");
    // On Windows the pool thread and the queue reaper may both be alive.
    version (Windows) assert(engine.threadsAlive >= 1); else assert(engine.threadsAlive == 1);
    const start = monoNowMs;
    engine.close();
    // On Windows a pool thread finishes the request it is in (the slow
    // server's 3 s exchange); on POSIX the transfer is abandoned at once.
    version (Windows) enum long bound = 5_000; else enum long bound = 1_000;
    assert(monoNowMs - start < bound, "close waited too long for the request");
    assert(engine.threadsAlive == 0, "an I/O thread outlived close");
    // The freed multi handle is forgotten, so a second close never wakes it.
    version (Windows) {} else assert(engine.lock.run({ return engine.multi is null; }), "close left a dangling multi handle");
    HttpResult r;
    assert(results.takeFor(r, 1_000), "the request in flight was never ended");
    assert(r.tag == 7);
    version (Windows) {} else
    {
        assert(r.error == engineClosedError && r.abandoned && !r.configError);
        auto ab = collectException!RequestAbandonedException(r.get);
        assert(ab !is null, "an abandoned request must not read as a configuration error");
        import camunda.retry : isUnknownOutcome, isRetryable;
        assert(isUnknownOutcome(ab) && !isRetryable(ab));
    }
    auto e = collectException!CamundaException(engine.submit(req, ChanSink.of(results), 8));
    assert(e !is null && e.msg == engineClosedError);
    engine.close(); // idempotent
}

// The request timeout bounds the whole exchange, not each step: a head that
// arrives just in time followed by a slow body still times out.
unittest
{
    import std.conv : to;
    import std.exception : collectException;
    import camunda.errors : NetworkException;

    auto port = Chan!int.make;
    auto server = spawn(&slowServer, port, Chan!int.make, 700);
    int p;
    port.take(p);
    HttpRequest req;
    req.method = "GET";
    req.url = "http://127.0.0.1:" ~ p.to!string ~ "/v2/slow";
    req.timeoutMs = 1_000;
    auto e = collectException!NetworkException(perform(req));
    server.join();
    assert(e !is null, "a 1400 ms exchange finished inside a 1000 ms timeout");
}

// A request queued behind a busy connection limit times out from when it
// was submitted, not from when a connection frees up: its time in the
// queue counts against its timeout.
unittest
{
    import std.conv : to;
    import std.algorithm.searching : canFind;
    import camunda.safeio : monoNowMs;

    auto port = Chan!int.make;
    auto server = spawn(&slowServer, port, Chan!int.make, 600);
    int p;
    port.take(p);
    auto engine = new HttpEngine(1);
    auto results = Chan!HttpResult.make;
    HttpRequest slow;
    slow.method = "GET";
    slow.url = "http://127.0.0.1:" ~ p.to!string ~ "/v2/slow";
    slow.timeoutMs = 5_000;
    engine.submit(slow, ChanSink.of(results), 1);
    HttpRequest queued = slow;
    queued.timeoutMs = 200;
    const start = monoNowMs;
    engine.submit(queued, ChanSink.of(results), 2);
    HttpResult first;
    results.take(first);
    const waited = monoNowMs - start;
    HttpResult second;
    results.take(second);
    server.join();
    assert(first.tag == 2, "the queued request outlived its timeout: it waited for the busy slot");
    assert(first.error.canFind("queued"), first.error);
    assert(waited < 1_000, "queued timeout fired only after " ~ waited.to!string ~ " ms");
    assert(second.tag == 1 && second.error == "", second.error);
}

// A request that waits for a busy connection slot past its latest send
// time is not sent when the slot frees up: it is delivered as not sent
// (`SendDeadlineException`), while its timeout has not run out.
unittest
{
    import std.conv : to;
    import std.exception : collectException;
    import camunda.safeio : monoNowMs;

    auto port = Chan!int.make;
    auto received = Chan!int.make;
    auto server = spawn(&slowServer, port, received, 300);
    int p;
    port.take(p);
    auto engine = new HttpEngine(1);
    auto results = Chan!HttpResult.make;
    HttpRequest slow;
    slow.method = "GET";
    slow.url = "http://127.0.0.1:" ~ p.to!string ~ "/v2/slow";
    slow.timeoutMs = 5_000;
    engine.submit(slow, ChanSink.of(results), 1);
    int got;
    received.take(got); // the slot is taken
    HttpRequest queued = slow;
    queued.sendBeforeMonoMs = monoNowMs + 100;
    engine.submit(queued, ChanSink.of(results), 2);
    HttpResult first, second;
    results.take(first);
    results.take(second);
    server.join();
    if (first.tag == 2) { auto x = first; first = second; second = x; }
    assert(first.tag == 1 && first.error == "", first.error);
    assert(second.tag == 2 && second.notSent, second.error);
    assert(collectException!SendDeadlineException(second.get) !is null);
}

// An engine the program never closes: its threads are daemons, so they do
// not keep the process alive, and one still running at runtime teardown
// touched the unmapped GC heap (SIGSEGV after "N modules passed
// unittests"). Starting a thread registers the engine with the runtime's
// exit stops, which close it (joining every thread); a closed engine is
// unregistered.
unittest
{
    import std.conv : to;
    import camunda.safeio : runStopAtExit;

    auto port = Chan!int.make;
    auto received = Chan!int.make;
    auto server = spawn(&slowServer, port, received, 1_500);
    scope (exit) server.join();
    int p;
    port.take(p);
    auto engine = new HttpEngine;
    assert(engine.lock.run({ return engine.exitStop == 0; }), "an engine without threads is registered");
    HttpRequest req;
    req.method = "GET";
    req.url = "http://127.0.0.1:" ~ p.to!string ~ "/v2/slow";
    req.timeoutMs = 10_000;
    auto results = Chan!HttpResult.make;
    engine.submit(req, ChanSink.of(results), 7);
    int got;
    assert(received.takeFor(got, 10_000), "the server never received the request");
    assert(engine.lock.run({ return engine.exitStop != 0; }), "a running engine is not stopped at exit");
    // Only this engine's registration: running every one would also close
    // the process-wide `defaultEngine` the other tests use.
    assert(runStopAtExit(engine.lock.run({ return engine.exitStop; })));
    assert(engine.isClosed, "the exit stops did not close the engine");
    assert(engine.threadsAlive == 0, "an engine thread outlived the exit stops");
    HttpResult r;
    assert(results.takeFor(r, 1_000), "the request in flight was never ended");

    auto closed = new HttpEngine;
    closed.submit(req, ChanSink.of(results), 8);
    closed.close();
    assert(closed.lock.run({ return closed.exitStop == 0; }), "a closed engine is still registered");
}

// camunda/orchestration-cluster-api-dlang#209: after its last request the
// I/O thread idles (in `curl_multi_poll` on POSIX) for up to `idleExitMs`.
// A program returning from `main` in that window must not leave it alive
// under druntime teardown and libc `atexit` handlers (`OPENSSL_cleanup`):
// the exit stops wake it, and it returns and is joined well before its
// idle timeout would have ended it.
unittest
{
    import std.conv : to;
    import camunda.safeio : monoNowMs, runStopAtExit, sleepMs;

    auto port = Chan!int.make;
    auto server = spawn(&slowServer, port, Chan!int.make, 0);
    scope (exit) server.join();
    int p;
    port.take(p);
    auto engine = new HttpEngine;
    HttpRequest req;
    req.method = "GET";
    req.url = "http://127.0.0.1:" ~ p.to!string ~ "/v2/idle";
    req.timeoutMs = 10_000;
    auto results = Chan!HttpResult.make;
    engine.submit(req, ChanSink.of(results), 9);
    HttpResult r;
    assert(results.takeFor(r, 10_000), "the request never finished");
    // The request is done: the engine thread is now idle, not yet exited.
    assert(engine.threadsAlive >= 1, "the engine thread exited before idling");
    const exitId = engine.lock.run({ return engine.exitStop; });
    assert(exitId != 0, "an idle engine is not stopped at exit");
    // Let the thread enter its idle `curl_multi_poll` (1,000 ms timeout)
    // after delivering the result. Unwoken, it would notice `closing` only
    // when that poll times out, ~900 ms from here: well past the bound below,
    // so a missing wakeup fails this test.
    sleepMs(100);
    const start = monoNowMs;
    assert(runStopAtExit(exitId));
    assert(monoNowMs - start < 400,
        "the exit stops waited for the idle timeout instead of waking the I/O thread");
    assert(engine.threadsAlive == 0, "an idle engine thread outlived the exit stops");
}

// #168: a timeout is classed by stage. Against a listener that never
// answers, a TLS handshake timeout is not sent (a create is retried), and
// a timeout waiting for the response after the request went out is an
// unknown outcome (a create is not resent).
version (Windows) {} else
unittest
{
    import std.conv : to;
    import std.exception : collectException;
    import std.socket : InternetAddress, TcpSocket;
    import camunda.clock : TestClock;
    import camunda.config : RetryConfig;
    import camunda.errors : NetworkException, OutcomeUnknownException, SendStage;
    import camunda.retry : isNotSent, withNonIdempotentRetry;

    // Accepts nothing: the kernel completes the TCP handshake and buffers
    // the request bytes; no byte ever comes back.
    auto listener = new TcpSocket;
    scope (exit) listener.close();
    listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
    listener.listen(16);
    const port = (cast(InternetAddress) listener.localAddress).port.to!string;
    RetryConfig cfg;
    cfg.maxAttempts = 3;
    cfg.baseDelayMs = 1;
    cfg.maxDelayMs = 1;
    Exception create(string scheme, out int calls)
    {
        HttpRequest req;
        req.method = "POST";
        req.url = scheme ~ "://127.0.0.1:" ~ port ~ "/v2/process-instances";
        req.body_ = "{}";
        req.contentType = "application/json";
        req.timeoutMs = 300;
        req.freshConnection = true;
        int n;
        auto e = collectException(withNonIdempotentRetry!HttpResponse(cfg, new TestClock, () @safe {
            n += 1;
            return perform(req);
        }, false));
        calls = n;
        return e;
    }
    int calls;
    // TLS handshake timeout: before the request was sent, retried to the budget.
    auto tls = cast(NetworkException) create("https", calls);
    assert(tls !is null && tls.stage == SendStage.notSent && isNotSent(tls), tls is null ? "no error" : tls.msg);
    assert(calls == 3);
    // Response timeout: sent, an unknown outcome, sent once.
    auto u = cast(OutcomeUnknownException) create("http", calls);
    assert(u !is null && calls == 1, u is null ? "not an unknown outcome" : u.msg);
    auto net = cast(NetworkException) u.next;
    assert(net !is null && net.stage == SendStage.sent && !isNotSent(net));
}

unittest
{
    // A pool rejection is backpressure, never a retryable network error.
    HttpResult r;
    r.error = "transport pool full";
    r.stage = SendStage.notSent;
    r.poolRejected = true;
    bool bp;
    try r.get;
    catch (BackpressureException e) bp = e.status == 0;
    assert(bp);
}

// Only pool-admitted requests are pinned to HTTP/1.1 (curlio.d): the flag
// must survive the copy to the I/O thread and back, and default to off so
// OAuth token fetches and standalone calls keep HTTP/2 negotiation.
unittest
{
    HttpRequest req;
    req.method = "GET";
    req.url = "http://localhost/";
    assert(!toWire(req).pooled);
    req.pooled = true;
    const w = toWire(req);
    assert(w.pooled && w.toRequest().pooled);
}

@("HttpResult.neverSent covers every never-sent shape")
unittest
{
    HttpResult r;
    assert(!r.neverSent);
    r.notSent = true; assert(r.neverSent);
    r = HttpResult.init; r.poolRejected = true; assert(r.neverSent);
    r = HttpResult.init; r.configError = true; assert(r.neverSent);
    r = HttpResult.init; r.authError = true; assert(r.neverSent);
    r = HttpResult.init; r.error = "x"; r.stage = SendStage.notSent; assert(r.neverSent);
    r = HttpResult.init; r.error = "x"; r.stage = SendStage.sent; assert(!r.neverSent);
    r = HttpResult.init; r.stage = SendStage.notSent; assert(!r.neverSent);
}

@("an I/O thread start failure is a configuration error, not a send deadline")
unittest
{
    import std.exception : collectException;
    Submission s;
    s.tag = 3;
    auto r = startFailedResult(s, "boom");
    assert(r.tag == 3 && r.configError && !r.notSent && r.neverSent);
    auto e = collectException!CamundaException(r.get());
    assert(e !is null && cast(SendDeadlineException) e is null, e is null ? "none" : e.msg);
}

version (Windows) {} else
@("a failed I/O thread start ends the other queued requests outside closeLock (#200)")
unittest
{
    import camunda.safeio : spawn;
    // The orphan's sink waits for a concurrent `close`; it must be able to
    // finish, so the orphan is delivered with `closeLock` released.
    static final class WaitsForClose : HttpSink
    {
        ThreadSafe!HttpEngine engine;
        Chan!bool closed;
        Chan!HttpResult got;
        this(ThreadSafe!HttpEngine e, Chan!bool c, Chan!HttpResult g) { engine = e; closed = c; got = g; }
        static void closer(ThreadSafe!HttpEngine e, Chan!bool c) { e.get.close(); c.put(true); }
        override void deliver(HttpResult r)
        {
            spawn(&closer, engine, closed);
            bool done;
            const finished = closed.takeFor(done, 2_000) && done;
            if (finished) got.put(r);
            else got.put(HttpResult.init); // tag 0: delivered under closeLock
        }
    }
    auto engine = new HttpEngine(1);
    scope (exit) engine.close();
    auto closed = Chan!bool.make;
    auto got = Chan!HttpResult.make;
    // A channel is thread-safe, and the engine locks its own state.
    auto sink = ThreadSafe!HttpSink.assumeThreadSafe(
        new WaitsForClose(engine.threadSafe, closed, got));
    engine._failSpawn = () @safe {
        Submission orphan;
        orphan.sink = sink;
        orphan.tag = 7;
        orphan.id = -1;
        engine.queue.put(orphan);
        return true;
    };
    HttpRequest req;
    req.method = "GET";
    req.url = "http://127.0.0.1:9/";
    import std.exception : collectException;
    assert(collectException(engine.submit(req, ChanSink.of(Chan!HttpResult.make), 1)) !is null);
    HttpResult r;
    assert(got.takeFor(r, 10_000), "orphan not ended");
    assert(r.tag == 7 && r.configError, "the orphan was delivered under closeLock");
}

/// Whether `url` (a full request URL) is `/jobs/activation`, with or without a query.
bool isActivationUrl(string url) pure nothrow @nogc
{
    import std.algorithm.searching : endsWith, findSplitBefore;
    return url.findSplitBefore("?")[0].endsWith("/jobs/activation");
}

unittest
{
    assert(isActivationUrl("http://localhost:8080/v2/jobs/activation"));
    assert(isActivationUrl("http://localhost:8080/v2/jobs/activation?x=1"));
    assert(!isActivationUrl("http://localhost:8080/v2/process-instances"));
}
