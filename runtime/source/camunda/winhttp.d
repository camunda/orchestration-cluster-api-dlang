/// HTTP over WinHTTP, the HTTP stack built into Windows: `camunda.http.perform`
/// on Windows. TLS is Schannel, server trust is the Windows certificate
/// store, and the proxy is the system's (or `HTTPS_PROXY`/`HTTP_PROXY`/
/// `NO_PROXY` when set, as on POSIX; `NO_PROXY` applies to the system
/// proxy too). Redirects are not followed and cookies are not kept, as with
/// the curl backend. Nothing to link or ship: winhttp.dll is
/// part of Windows. (camunda/orchestration-cluster-api-dlang#28)
///
/// Not yet: a custom CA file (`caPath`) and PEM client certificates (mTLS).
/// Requests that set them fail with a clear error instead of silently
/// trusting something else.
///
/// The URL and proxy helpers are plain D and tested on every platform; only
/// `perform` is Windows-only.
module camunda.winhttp;

@safe:

import std.string : indexOf, lastIndexOf, toLower;

/// The parts of an absolute http(s) URL that WinHTTP takes separately.
struct UrlParts
{
    bool secure;
    string host; /// without brackets for IPv6
    ushort port;
    string target; /// path and query, at least "/"
}

/// Split `url` for WinHttpConnect/WinHttpOpenRequest. Throws on anything but
/// an absolute http/https URL with a host.
UrlParts splitUrl(string url) pure
{
    import std.conv : to, ConvException;

    // A fragment is client-side only; drop it before the authority is split so
    // `https://h#f` resolves `h`, as curl does.
    const hash = url.indexOf('#');
    if (hash >= 0) url = url[0 .. hash];
    UrlParts u;
    const sep = url.indexOf("://");
    if (sep <= 0) throw new Exception("not an absolute URL: " ~ redactUserinfo(url));
    const scheme = url[0 .. sep].toLower;
    if (scheme == "https") u.secure = true;
    else if (scheme != "http") throw new Exception("unsupported URL scheme '" ~ scheme ~ "': " ~ redactUserinfo(url));
    auto rest = url[sep + 3 .. $];
    auto slash = rest.indexOf('/');
    auto qmark = rest.indexOf('?');
    if (qmark >= 0 && (slash < 0 || qmark < slash)) slash = qmark;
    auto authority = slash < 0 ? rest : rest[0 .. slash];
    u.target = slash < 0 ? "/" : rest[slash .. $];
    if (u.target[0] == '?') u.target = "/" ~ u.target;
    const at = authority.indexOf('@');
    if (at >= 0) throw new Exception("credentials in the URL are not supported: " ~ redactUserinfo(url));
    string portText;
    if (authority.length && authority[0] == '[')
    {
        const close = authority.indexOf(']');
        if (close < 0) throw new Exception("unterminated IPv6 address: " ~ redactUserinfo(url));
        u.host = authority[1 .. close];
        const after = authority[close + 1 .. $];
        if (after.length)
        {
            if (after[0] != ':') throw new Exception("bad authority: " ~ redactUserinfo(url));
            portText = after[1 .. $];
        }
    }
    else
    {
        const colon = authority.indexOf(':');
        u.host = colon < 0 ? authority : authority[0 .. colon];
        if (colon >= 0) portText = authority[colon + 1 .. $];
    }
    if (!u.host.length) throw new Exception("URL has no host: " ~ redactUserinfo(url));
    if (portText.length)
    {
        try u.port = portText.to!ushort;
        catch (ConvException) throw new Exception("bad port '" ~ portText ~ "': " ~ redactUserinfo(url));
    }
    else u.port = u.secure ? 443 : 80;
    return u;
}

unittest
{
    auto a = splitUrl("http://127.0.0.1:8080/v2/things?x=a%20b");
    assert(!a.secure && a.host == "127.0.0.1" && a.port == 8080 && a.target == "/v2/things?x=a%20b");
    auto b = splitUrl("HTTPS://cluster.camunda.io");
    assert(b.secure && b.host == "cluster.camunda.io" && b.port == 443 && b.target == "/");
    auto c = splitUrl("http://[::1]:26500/v2?q=1#frag");
    assert(c.host == "::1" && c.port == 26500 && c.target == "/v2?q=1");
    auto d = splitUrl("http://h?only=query");
    assert(d.host == "h" && d.port == 80 && d.target == "/?only=query");
    import std.exception : assertThrown;
    assertThrown(splitUrl("ftp://h/"));
    assertThrown(splitUrl("/relative"));
    assertThrown(splitUrl("http://:80/"));
    assertThrown(splitUrl("http://h:99999/"));
    assertThrown(splitUrl("http://user:pw@h/"));
    auto e = splitUrl("https://cluster.camunda.io#fragment");
    assert(e.host == "cluster.camunda.io" && e.port == 443 && e.target == "/", e.host);
    auto f = splitUrl("http://h:81?q#f");
    assert(f.host == "h" && f.port == 81 && f.target == "/?q", f.target);
    import std.algorithm : canFind;
    try { splitUrl("http://user:s3cret@h/"); assert(0); }
    catch (Exception x) assert(!x.msg.canFind("s3cret"), x.msg);
}

/// `url` with any `user:password@` userinfo replaced by `***@`, so URLs can
/// go into error messages without leaking credentials.
string redactUserinfo(string url) pure
{
    const sep = url.indexOf("://");
    const start = sep >= 0 ? sep + 3 : 0;
    auto rest = url[start .. $];
    size_t end = rest.length;
    foreach (i, c; rest)
        if (c == '/' || c == '?' || c == '#') { end = i; break; }
    const at = rest[0 .. end].lastIndexOf('@');
    if (at < 0) return url;
    return url[0 .. start] ~ "***" ~ rest[at .. $];
}

unittest
{
    assert(redactUserinfo("http://u:p@h:1/x@y") == "http://***@h:1/x@y");
    assert(redactUserinfo("u:p@h:1") == "***@h:1");
    assert(redactUserinfo("http://h/a@b") == "http://h/a@b");
}

/// The proxy WinHTTP should use, from the POSIX-style `HTTPS_PROXY` /
/// `HTTP_PROXY` values passed in (empty when unset). `list` is WinHTTP's
/// per-scheme form (`http=host:port;https=host:port`); empty means no
/// variable is set, so use the system proxy. `NO_PROXY` is not folded in
/// here: WinHTTP's bypass list has different matching rules, so it is applied
/// per request with `noProxyMatches` instead.
///
/// WinHTTP talks to a proxy only in plain HTTP (CONNECT for https targets),
/// so a proxy URL with any other scheme (`https://`, `socks5://`, ...) is
/// rejected rather than silently downgraded.
struct ProxyChoice
{
    string list;
}

ProxyChoice proxyFromEnv(string httpsProxy, string httpProxy) pure
{
    import std.array : join;
    import std.string : strip;

    static string hostPort(string v)
    {
        auto s = v.strip;
        const sep = s.indexOf("://");
        if (sep >= 0)
        {
            const scheme = s[0 .. sep].toLower;
            if (scheme != "http")
                throw new Exception("unsupported proxy scheme '" ~ scheme ~ "' in " ~ redactUserinfo(v)
                    ~ ": WinHTTP supports only http:// proxies");
            s = s[sep + 3 .. $];
        }
        while (s.length && s[$ - 1] == '/') s = s[0 .. $ - 1];
        if (!s.length || s.indexOf('/') >= 0 || s.indexOf('@') >= 0)
            throw new Exception("unsupported proxy '" ~ redactUserinfo(v) ~ "': expected [http://]host[:port]");
        return s;
    }

    ProxyChoice p;
    string[] parts;
    if (httpProxy.strip.length) parts ~= "http=" ~ hostPort(httpProxy);
    if (httpsProxy.strip.length) parts ~= "https=" ~ hostPort(httpsProxy);
    p.list = parts.join(";");
    return p;
}

unittest
{
    import std.exception : assertThrown;

    assert(proxyFromEnv("", "") == ProxyChoice.init);
    auto p = proxyFromEnv("http://proxy.corp:3128/", "proxy.corp:3128");
    assert(p.list == "http=proxy.corp:3128;https=proxy.corp:3128", p.list);
    assert(proxyFromEnv("HTTP://p:1", "").list == "https=p:1");
    // Never silently downgrade a TLS or SOCKS proxy to plain HTTP.
    assertThrown(proxyFromEnv("https://proxy.corp:443", ""));
    assertThrown(proxyFromEnv("", "socks5://proxy.corp:1080"));
    assertThrown(proxyFromEnv("http://user:pw@proxy:1", ""));
    assertThrown(proxyFromEnv("http://proxy:1/path", ""));
    // Credentials never reach the error message.
    import std.algorithm : canFind;
    foreach (bad; ["http://user:s3cret@proxy:1", "https://user:s3cret@proxy:1"])
    {
        try { proxyFromEnv(bad, ""); assert(0); }
        catch (Exception x) assert(!x.msg.canFind("s3cret"), x.msg);
    }
}

/// Whether `host` is excluded from proxying by `noProxy` (the `NO_PROXY`
/// value), with curl's semantics: comma-separated, case-insensitive; `*`
/// alone matches everything; an entry matches the host itself and every
/// subdomain, with or without a leading dot (`.internal` and `internal` both
/// match `cluster.internal` and `internal`). An entry's `:port` is ignored.
/// An IP entry with a `/bits` suffix (`10.0.0.0/8`, `fd00::/8`) matches every
/// IP-literal host in that subnet; hostnames are not resolved.
bool noProxyMatches(string noProxy, string host) pure
{
    import std.algorithm : endsWith;
    import std.array : split;
    import std.string : strip;

    auto h = host.toLower;
    while (h.length && h[$ - 1] == '.') h = h[0 .. $ - 1];
    if (h.length > 1 && h[0] == '[' && h[$ - 1] == ']') h = h[1 .. $ - 1];
    foreach (raw; noProxy.split(","))
    {
        auto e = raw.strip.toLower;
        if (e == "*") return true;
        if (e.length && e[0] == '[')
        {
            const close = e.indexOf(']');
            if (close > 0)
            {
                const after = e[close + 1 .. $];
                e = e[1 .. close] ~ (after.length && after[0] == '/' ? after : "");
            }
        }
        else if (e.indexOf(':') >= 0 && e.indexOf(':') == e.lastIndexOf(':'))
            e = e[0 .. e.indexOf(':')]; // host:port; bare IPv6 has several ':'
        const slash = e.indexOf('/');
        if (slash >= 0)
        {
            if (cidrContains(e[0 .. slash], e[slash + 1 .. $], h)) return true;
            continue;
        }
        // IP literals compare as addresses, so ::1 matches 0:0:0:0:0:0:0:1.
        if (e.indexOf(':') >= 0)
        {
            if (cidrContains(e, "128", h)) return true;
            continue;
        }
        while (e.length && e[0] == '.') e = e[1 .. $];
        while (e.length && e[$ - 1] == '.') e = e[0 .. $ - 1];
        if (!e.length) continue;
        if (h == e || h.endsWith("." ~ e)) return true;
    }
    return false;
}

unittest
{
    assert(!noProxyMatches("", "h"));
    assert(noProxyMatches("*", "anything.example"));
    assert(noProxyMatches(" localhost , .internal ,", "cluster.internal"));
    assert(noProxyMatches(".internal", "internal"));
    assert(noProxyMatches("internal", "a.b.INTERNAL"));
    assert(!noProxyMatches("internal", "notinternal"));
    assert(noProxyMatches("Camunda.io:443", "x.camunda.io"));
    assert(noProxyMatches("::1", "::1"));
    assert(noProxyMatches("[::1]:8080", "::1"));
    // IPv6 compares parsed, not as text: compressed vs expanded forms.
    assert(noProxyMatches("::1", "0:0:0:0:0:0:0:1"));
    assert(noProxyMatches("[0:0:0:0:0:0:0:1]", "::1"));
    assert(noProxyMatches("FD00::0001", "fd00::1"));
    assert(!noProxyMatches("::1", "::2"));
    assert(!noProxyMatches("localhost", "example.com"));
    // CIDR exclusions, as curl supports them.
    assert(noProxyMatches("192.168.0.0/16", "192.168.1.10"));
    assert(!noProxyMatches("192.168.0.0/16", "192.169.1.10"));
    assert(noProxyMatches("x, 10.0.0.0/8", "10.255.0.1"));
    assert(noProxyMatches("0.0.0.0/0", "8.8.8.8"));
    assert(noProxyMatches("10.1.2.3/32", "10.1.2.3"));
    assert(!noProxyMatches("10.1.2.3/32", "10.1.2.4"));
    assert(!noProxyMatches("10.0.0.0/8", "10.example.com"));
    assert(!noProxyMatches("10.0.0.0/33", "10.0.0.1"));
    assert(noProxyMatches("fd00::/8", "[fd12::1]"));
    assert(!noProxyMatches("fd00::/8", "fe80::1"));
    assert(noProxyMatches("[2001:db8::]/32", "2001:db8:1::5"));
    assert(!noProxyMatches("10.0.0.0/8", "::1"));
}

/// Parse an IPv4 (4 bytes) or IPv6 (16 bytes) literal; empty on failure.
private ubyte[] parseIp(string s) pure
{
    import std.array : split;
    import std.conv : to;

    if (s.indexOf(':') < 0)
    {
        auto parts = s.split(".");
        if (parts.length != 4) return null;
        ubyte[] r;
        foreach (p; parts)
        {
            if (!p.length || p.length > 3) return null;
            uint v;
            foreach (c; p) { if (c < '0' || c > '9') return null; v = v * 10 + (c - '0'); }
            if (v > 255) return null;
            r ~= cast(ubyte) v;
        }
        return r;
    }
    static bool groups(string t, ref ushort[] outp)
    {
        if (!t.length) return true;
        foreach (g; t.split(":"))
        {
            if (!g.length || g.length > 4) return false;
            uint v;
            foreach (c; g)
            {
                uint d;
                if (c >= '0' && c <= '9') d = c - '0';
                else if (c >= 'a' && c <= 'f') d = c - 'a' + 10;
                else return false;
                v = v * 16 + d;
            }
            outp ~= cast(ushort) v;
        }
        return true;
    }
    ushort[] head, tail;
    const dbl = s.indexOf("::");
    if (dbl >= 0)
    {
        if (s[dbl + 2 .. $].indexOf("::") >= 0) return null;
        if (!groups(s[0 .. dbl], head) || !groups(s[dbl + 2 .. $], tail)) return null;
        if (head.length + tail.length > 7) return null;
    }
    else
    {
        if (!groups(s, head) || head.length != 8) return null;
    }
    ushort[] all = head;
    foreach (_; 0 .. 8 - head.length - tail.length) all ~= 0;
    all ~= tail;
    ubyte[] r;
    foreach (g; all) { r ~= cast(ubyte)(g >> 8); r ~= cast(ubyte)(g & 0xff); }
    return r;
}

/// Whether IP literal `host` lies in subnet `net`/`bitsText`.
private bool cidrContains(string net, string bitsText, string host) pure
{
    if (net.length > 1 && net[0] == '[' && net[$ - 1] == ']') net = net[1 .. $ - 1];
    auto n = parseIp(net);
    auto h = parseIp(host);
    if (!n.length || n.length != h.length || !bitsText.length || bitsText.length > 3) return false;
    uint bits;
    foreach (c; bitsText) { if (c < '0' || c > '9') return false; bits = bits * 10 + (c - '0'); }
    if (bits > n.length * 8) return false;
    foreach (i; 0 .. bits / 8) if (n[i] != h[i]) return false;
    const rem = bits % 8;
    if (rem)
    {
        const mask = cast(ubyte)(0xff << (8 - rem));
        if ((n[bits / 8] & mask) != (h[bits / 8] & mask)) return false;
    }
    return true;
}

/// The key of a thread's WinHTTP session cache entry: one session per TLS
/// configuration and per proxy route, since a host matched by `NO_PROXY`
/// needs its own session opened without a proxy (#207).
string sessionKeyFor(string tlsKey, bool direct) pure nothrow
{
    return (direct ? "direct\0" : "proxy\0") ~ tlsKey;
}

unittest
{
    assert(sessionKeyFor("a", true) != sessionKeyFor("a", false));
    assert(sessionKeyFor("a", false) != sessionKeyFor("b", false));
}

/// A readable name for the WinHTTP errors a caller can act on.
string winHttpErrorName(uint code) pure nothrow
{
    switch (code)
    {
    case 12_002: return "timed out";
    case 12_007: return "host name not resolved";
    case 12_029: return "could not connect";
    case 12_030: return "connection aborted";
    case 12_152: return "invalid server response";
    case 10_051: return "network unreachable";
    case 10_060: return "connection timed out";
    case 10_061: return "connection refused";
    case 10_065: return "host unreachable";
    case 11_001: return "host not found";
    case 11_002: return "host name lookup failed, try again";
    case 11_004: return "no address for the host name";
    case 12_175: return "TLS failure (is the server certificate trusted in the Windows certificate store, or by CAMUNDA_MTLS_CA_PATH?)";
    default: return "error";
    }
}

/// The phase of a WinHTTP request a Windows error code was reported in.
/// A failed `WinHttpSendRequest` is mapped to one of these by
/// `sendFailurePhase`, from the last send callback status.
enum WinHttpPhase
{
    /// Before any request byte went on the wire: handle and option setup,
    /// or a `WinHttpSendRequest` that failed before SENDING_REQUEST.
    setup,
    /// `WinHttpReceiveResponse` and later, or a send that may have written
    /// the request: the outcome is unknown.
    receive,
}

/// How far a request got, from the phase its error was reported in (#168).
/// Plain code so every OS builds and tests it. The error code does not
/// decide it: a connect or TLS code after REQUEST_SENT is still `sent`.
import camunda.errors : SendStage;

SendStage winHttpSendStage(uint code, WinHttpPhase phase) pure nothrow @nogc
{
    return phase == WinHttpPhase.setup ? SendStage.notSent : SendStage.sent;
}

/// WinHTTP send callback statuses the classifier knows (#168).
enum uint winHttpStatusSendingRequest = 0x10; // WINHTTP_CALLBACK_STATUS_SENDING_REQUEST
enum uint winHttpStatusRequestSent = 0x20;    // WINHTTP_CALLBACK_STATUS_REQUEST_SENT

/// The phase a failed `WinHttpSendRequest` is classified in, from the last
/// send callback status seen (0: none yet). It is `setup` (not sent, so
/// retryable) only when the callback was installed and WinHTTP failed
/// before SENDING_REQUEST (no callback status yet). Once SENDING_REQUEST
/// fired, request bytes may be on the wire even if REQUEST_SENT never
/// follows (a timeout or reset mid-write). So after SENDING_REQUEST, after
/// REQUEST_SENT, with any other status, or when the callback was not
/// installed (stage unknown), it is `receive`: an unknown outcome whatever
/// the error code, so a create is never resent.
WinHttpPhase sendFailurePhase(bool callbackInstalled, uint lastStatus) pure nothrow @nogc
{
    if (!callbackInstalled) return WinHttpPhase.receive;
    if (lastStatus == 0) return WinHttpPhase.setup;
    return WinHttpPhase.receive;
}

unittest
{
    // #168: the send-failure classifier, for each callback status and every
    // kind of error code (connect, timeout, reset, unknown).
    // A connect error (12029) after REQUEST_SENT is sent; with no callback
    // status yet it is not sent.
    assert(winHttpSendStage(12_029, sendFailurePhase(true, winHttpStatusRequestSent)) == SendStage.sent);
    assert(winHttpSendStage(12_029, sendFailurePhase(true, 0)) == SendStage.notSent);
    foreach (code; [12_029u, 10_061u, 12_175u, 12_002u, 12_030u, 10_054u, 12_152u, 0u])
    {
        // No callback status yet: not sent.
        assert(winHttpSendStage(code, sendFailurePhase(true, 0)) == SendStage.notSent);
        // SENDING_REQUEST without REQUEST_SENT: bytes may be out, unknown outcome.
        assert(winHttpSendStage(code, sendFailurePhase(true, winHttpStatusSendingRequest)) == SendStage.sent);
        // REQUEST_SENT fired: unknown outcome.
        assert(winHttpSendStage(code, sendFailurePhase(true, winHttpStatusRequestSent)) == SendStage.sent);
        // Any other status, or no callback (unknown stage): unknown outcome.
        foreach (status; [0x1u, 0x4u, 0x40u, 0x2000u, 0x0010_0000u])
            assert(winHttpSendStage(code, sendFailurePhase(true, status)) == SendStage.sent);
        foreach (status; [0u, winHttpStatusSendingRequest, winHttpStatusRequestSent])
            assert(winHttpSendStage(code, sendFailurePhase(false, status)) == SendStage.sent);
    }
}

/// WinHTTP takes the body length as a 32-bit DWORD. Refuse a body that does
/// not fit instead of narrowing, which would silently truncate the upload.
package uint bodyLengthDword(ulong n, string url)
{
    import std.conv : to;
    if (n > uint.max)
        throw new Exception("request body too large for WinHTTP (" ~ to!string(n)
            ~ " bytes, max 4294967295): " ~ redactUserinfo(url));
    return cast(uint) n;
}

/// The chain status bits for revocation "unknown" (0x40,
/// CERT_TRUST_REVOCATION_STATUS_UNKNOWN) and "offline" (0x1000000,
/// CERT_TRUST_IS_OFFLINE_REVOCATION).
enum uint revocationUnknownBits = 0x40u | 0x1000000u;

/// The chain status bits that fail a server certificate. By default
/// (`hardFail` false) unknown and offline revocation status are tolerated
/// (soft-fail, as browsers do); CAMUNDA_TLS_REVOCATION_HARD_FAIL turns them
/// into failures. A revoked certificate (0x4) fails either way.
uint failingChainStatus(uint chainStatus, bool hardFail) pure nothrow @nogc
{
    return hardFail ? chainStatus : chainStatus & ~revocationUnknownBits;
}

/// The CERT_CHAIN_POLICY_PARA flags for the SSL policy check: soft-fail
/// ignores every "revocation unknown" policy error, hard-fail none.
uint sslPolicyFlags(bool hardFail) pure nothrow @nogc
{
    return hardFail ? 0 : 0x00000F00; // CERT_CHAIN_POLICY_IGNORE_ALL_REV_UNKNOWN_FLAGS
}

/// Why the WinHTTP send callback refuses a request before checking its
/// chain, or null to go on and check it. WinHTTP's own trust, host name
/// and date checks are switched off for HTTPS, so the callback's check is
/// the only one: an HTTPS request without a chain engine (`haveEngine`
/// false) is refused rather than sent unchecked. Plain HTTP has no
/// certificate (null, and nothing to check).
string uncheckedFailure(bool https, bool haveEngine) pure nothrow @nogc
{
    return https && !haveEngine ? "the server certificate was not checked (no certificate chain engine)" : null;
}

unittest
{
    import std.algorithm.searching : canFind;
    // Soft-fail (default): unknown / offline revocation pass, revoked fails.
    assert(failingChainStatus(0x40, false) == 0);
    assert(failingChainStatus(0x1000000, false) == 0);
    assert(failingChainStatus(0x40 | 0x4, false) == 0x4);
    assert(sslPolicyFlags(false) == 0xF00);
    // Hard-fail (opt-in): they fail.
    assert(failingChainStatus(0x40, true) == 0x40);
    assert(failingChainStatus(0x1000000, true) == 0x1000000);
    assert(sslPolicyFlags(true) == 0);
    assert(trustFailure(0, failingChainStatus(0x40, true), "h", "ca").canFind("unknown or offline"));
    assert(trustFailure(0x80092013, 0, "h", "ca").canFind("unknown or offline"));
}

// The send callback's verdict rejects on every path: an untrusted chain, a
// host name mismatch, an expired certificate, a failing check, and an
// HTTPS request with no chain engine (it must not pass unchecked).
unittest
{
    // What the chain check reports for each rejected path.
    assert(trustFailure(0x800B0109, 0x10000, "h", "the CA") == "the server certificate is not signed by the CA");
    assert(trustFailure(0x800B010A, 0x20, "h", "the CA") == "the server certificate is not signed by the CA");
    assert(trustFailure(0x800B010F, 0, "h", "the CA") == "the server certificate is not issued for h");
    assert(trustFailure(0x800B0101, 0x1, "h", "the CA") == "the server certificate has expired or is not yet valid");
    assert(trustFailure(0x800B0101, 0, "h", "the CA") == "the server certificate has expired or is not yet valid");
    // A null engine on HTTPS fails closed; plain HTTP has nothing to check.
    assert(uncheckedFailure(true, false) !is null, "a null engine must fail closed");
    assert(uncheckedFailure(true, true) is null);
    assert(uncheckedFailure(false, false) is null);
}

/// Why a server certificate was rejected, from the CertVerifyCertificateChainPolicy
/// error and the chain's TrustStatus.dwErrorStatus. `trust` names what the
/// chain was checked against ("the CA in CAMUNDA_MTLS_CA_PATH", ...).
string trustFailure(uint policyError, uint chainStatus, string host, string trust) pure
{
    // Chain status bits first: they are the most specific.
    if (chainStatus & 0x4) return "the server certificate has been revoked";
    if (chainStatus & 0x1) return "the server certificate has expired or is not yet valid";
    if (chainStatus & 0x8) return "the server certificate signature is invalid";
    if (chainStatus & 0x10) return "the server certificate is not valid for TLS server authentication";
    if (chainStatus & revocationUnknownBits)
        return "the revocation status of the server certificate is unknown or offline (CAMUNDA_TLS_REVOCATION_HARD_FAIL is set)";
    switch (policyError)
    {
    case 0x800B010F: return "the server certificate is not issued for " ~ host;
    case 0x800B0101: return "the server certificate has expired or is not yet valid";
    case 0x80092010: return "the server certificate has been revoked";
    case 0x80092012, 0x80092013:
        return "the revocation status of the server certificate is unknown or offline (CAMUNDA_TLS_REVOCATION_HARD_FAIL is set)";
    case 0x800B0110: return "the server certificate is not valid for TLS server authentication";
    case 0x800B0109, 0x800B010A: return "the server certificate is not signed by " ~ trust;
    default:
        if (chainStatus & (0x20 | 0x10000)) return "the server certificate is not signed by " ~ trust;
        import std.format : format;
        return format("the server certificate is not trusted (policy 0x%08X, chain 0x%08X)", policyError, chainStatus);
    }
}

unittest
{
    import std.exception : assertThrown;
    assert(bodyLengthDword(0, "http://h") == 0);
    assert(bodyLengthDword(uint.max, "http://h") == uint.max);
    assertThrown(bodyLengthDword(cast(ulong) uint.max + 1, "http://h"));
}

unittest
{
    const ca = "the CA in CAMUNDA_MTLS_CA_PATH";
    assert(trustFailure(0x800B0109, 0x10000, "h", ca) == "the server certificate is not signed by " ~ ca);
    assert(trustFailure(0x800B010F, 0, "zeebe.local", ca) == "the server certificate is not issued for zeebe.local");
    assert(trustFailure(0x80092010, 0x4, "h", ca) == "the server certificate has been revoked");
    assert(trustFailure(0, 0x1, "h", ca) == "the server certificate has expired or is not yet valid");
    assert(trustFailure(0x1234, 0x0, "h", ca) == "the server certificate is not trusted (policy 0x00001234, chain 0x00000000)");
}

version (Windows)
{
    import camunda.errors : CamundaException, ConfigException, NetworkException, SendDeadlineException;
    import camunda.http : HttpRequest, HttpResponse;
    import camunda.safeio : ownText;
    import camunda.transport : hasHeaderNamed;
    import core.sys.windows.winhttp;
    import core.sys.windows.windef : DWORD;
    import core.sys.windows.wincrypt;
    import camunda.wincrypt;

    /// This thread's WinHTTP sessions, one per TLS configuration. WinHTTP
    /// pools keep-alive connections per session, so sequential requests
    /// reuse a connection, but never one authenticated with another client
    /// certificate (as curl keeps one handle per TLS configuration). Module
    /// variables are thread-local in D, so no other thread sees them.
    private HINTERNET[string] sessions;

    /// This thread's chain engines, by trust source: "" is the Windows
    /// certificate store, "pem:<text>" / "path:<file>" a custom CA (which
    /// replaces the store, as curl's CAINFO does). `caStores` keeps each
    /// custom engine's exclusive-root store open for the engine's lifetime.
    private HCERTCHAINENGINE[string] engines;
    private HCERTSTORE[string] caStores;

    /// This thread's client certificates (each carrying a CERT_KEY_PROV_INFO
    /// that names its CNG key), by certificate + key material.
    private PCCERT_CONTEXT[string] clientCerts;

    // `@trusted`: frees the handles this thread created (thread-local, so
    // nothing else can be using them once the thread ends).
    static ~this() @trusted
    {
        foreach (s; sessions) WinHttpCloseHandle(s);
        foreach (e; engines) CertFreeCertificateChainEngine(e);
        foreach (st; caStores) CertCloseStore(st, 0);
        foreach (c; clientCerts) CertFreeCertificateContext(c);
    }

    import camunda.safeio : Locked;

    /// Names of the CNG keys this process created; deleted at exit. Schannel
    /// only uses a persisted (named) key, so a client key has to be stored
    /// for as long as the process runs (spike in #28).
    private shared Locked!(immutable(string)[]) importedKeys;

    /// Serialises creating a persisted key across threads (see persistKey).
    import core.sync.mutex : Mutex;
    private shared Mutex keyLock;

    shared static this()
    {
        import core.atomic : atomicStore;
        atomicStore(importedKeys, new shared Locked!(immutable(string)[]));
        atomicStore(keyLock, new shared Mutex);
    }

    // `@trusted`: opens the CNG software provider and deletes the named
    // keys; NCryptDeleteKey also frees the handle NCryptOpenKey returned.
    // Called with keys this process created (at exit, or a stale key left
    // by a crashed process that had taken this process's PID-scoped name).
    private void deleteCngKeys(scope const(char[])[] names...) @trusted
    {
        import std.utf : toUTF16z;
        if (!names.length) return;
        NCRYPT_HANDLE provider;
        if (NCryptOpenStorageProvider(&provider, MS_KEY_STORAGE_PROVIDER.ptr, 0) != 0) return;
        scope (exit) NCryptFreeObject(provider);
        foreach (name; names)
        {
            NCRYPT_HANDLE key;
            if (NCryptOpenKey(provider, &key, name.toUTF16z, 0, 0) == 0) NCryptDeleteKey(key, 0);
        }
    }

    // `@trusted`: runs once, after every thread has ended (so no handshake
    // can still be using a key), and deletes only the keys this process
    // created. This module imports `camunda.safeio`, so this destructor runs
    // before safeio's: stop the `stopAtExit` background threads here first,
    // or one could persist a key after the snapshot below.
    shared static ~this() @trusted
    {
        import core.atomic : atomicLoad;
        import camunda.safeio : runStopsAtExit;
        runStopsAtExit();
        deleteCngKeys(atomicLoad(importedKeys).get);
    }

    /// What the send callback checks one request against: the server
    /// certificate (HTTPS, `engine` set) and the latest send time. Its
    /// address is the request's WinHTTP context value; winHttpPerform keeps
    /// it alive.
    private final class TlsCheck
    {
        HCERTCHAINENGINE engine; // the chain engine for HTTPS; never null then
        bool https;              // the server certificate must be checked
        bool revocationHardFail; // CAMUNDA_TLS_REVOCATION_HARD_FAIL
        long sendBeforeMonoMs = long.max; // see `HttpRequest.sendBeforeMonoMs`
        bool sendDeadlineHit;    // the callback stopped a send that was too late
        uint lastSendStatus;     // last send callback status seen (0: none), see sendFailurePhase
        const(wchar)* host; // NUL-terminated, for the SSL policy
        string hostName;
        string trust;       // what the chain must end in, for messages
        string failure;     // set when the callback rejected the server
        bool closed;        // the callback closed the request handle
        long remainingMs;   // request budget left when the send began; bounds
                            // the revocation check's CRL/OCSP retrieval
    }

    // `@trusted`: WinHTTP calls this synchronously from inside
    // WinHttpSendRequest on the sending thread, after the TLS handshake and
    // before any request byte is written, with `context` set to the TlsCheck
    // that winHttpPerform holds on its stack for the whole send. It frees the
    // certificate and chain it is handed, and on a failed check closes the
    // request handle (once; winHttpPerform then skips its own close).
    private extern (Windows) int tlsCheckCallback(HINTERNET h, size_t context, DWORD status, void* info,
        DWORD infoLength) nothrow @trusted
    {
        import core.sys.windows.wincrypt;
        import camunda.wincrypt;

        if (context == 0) return 0;
        auto check = cast(TlsCheck) cast(void*) context;
        check.lastSendStatus = status;
        if (status != winHttpStatusSendingRequest || check.closed) return 0;

        string verify()
        {
            import core.sys.windows.winbase : GetLastError;
            import std.format : format;

            PCCERT_CONTEXT cert;
            DWORD size = cert.sizeof;
            if (!WinHttpQueryOption(h, 78 /* WINHTTP_OPTION_SERVER_CERT_CONTEXT */, &cert, &size) || cert is null)
                return "WinHTTP did not provide the server certificate";
            scope (exit) CertFreeCertificateContext(cert);

            static immutable char[] serverAuth = "1.3.6.1.5.5.7.3.1\0";
            char*[1] usage = [cast(char*) serverAuth.ptr];
            CERT_CHAIN_PARA para;
            para.cbSize = CERT_CHAIN_PARA.sizeof;
            para.RequestedUsage.dwType = 0; // USAGE_MATCH_TYPE_AND
            para.RequestedUsage.Usage.cUsageIdentifier = 1;
            para.RequestedUsage.Usage.rgpszUsageIdentifier = usage.ptr;
            PCCERT_CHAIN_CONTEXT chain;
            // Bound the revocation check's CRL/OCSP retrieval to the
            // request's remaining budget: the engine's default accumulative
            // timeout is 20 s, which can outlive the caller's deadline.
            para.dwUrlRetrievalTimeout = cast(DWORD)(check.remainingMs > 0
                ? (check.remainingMs > DWORD.max ? DWORD.max : check.remainingMs) : 1);
            if (!CertGetCertificateChain(check.engine, cert, null, cast(HCERTSTORE) cert.hCertStore, &para,
                    CERT_CHAIN_REVOCATION_CHECK_CHAIN_EXCLUDE_ROOT | CERT_CHAIN_REVOCATION_ACCUMULATIVE_TIMEOUT,
                    null, &chain))
                return format("cannot build the server certificate chain (Windows error %s)", GetLastError());
            scope (exit) CertFreeCertificateChain(chain);

            SSL_EXTRA_CERT_CHAIN_POLICY_PARA ssl;
            ssl.cbStruct = SSL_EXTRA_CERT_CHAIN_POLICY_PARA.sizeof;
            ssl.dwAuthType = 2; // AUTHTYPE_SERVER
            ssl.pwszServerName = cast(wchar*) check.host;
            CERT_CHAIN_POLICY_PARA policy;
            policy.cbSize = CERT_CHAIN_POLICY_PARA.sizeof;
            // Revocation soft-fail by default: "unknown" / "offline" pass,
            // revoked fails. CAMUNDA_TLS_REVOCATION_HARD_FAIL fails them too.
            policy.dwFlags = sslPolicyFlags(check.revocationHardFail);
            policy.pvExtraPolicyPara = &ssl;
            CERT_CHAIN_POLICY_STATUS result;
            result.cbSize = CERT_CHAIN_POLICY_STATUS.sizeof;
            if (!CertVerifyCertificateChainPolicy(CERT_CHAIN_POLICY_SSL, chain, &policy, &result))
                return format("cannot check the server certificate (Windows error %s)", GetLastError());
            // Unknown and offline revocation status are tolerated unless
            // hard-fail is on.
            const chainStatus = failingChainStatus(chain.TrustStatus.dwErrorStatus, check.revocationHardFail);
            if (result.dwError == 0 && !(chainStatus & (0x4 | revocationUnknownBits))) return null;
            return trustFailure(result.dwError, chainStatus, check.hostName, check.trust);
        }

        // Fails closed: an HTTPS request without a chain engine is refused.
        check.failure = uncheckedFailure(check.https, check.engine !is null);
        if (check.https && !check.failure.length)
        {
            try check.failure = verify();
            catch (Exception e) check.failure = e.msg.length ? e.msg : "the server certificate check failed";
        }
        // Checked last, after connection setup and certificate validation,
        // right before the first request byte is written.
        import camunda.safeio : monoNowMs;
        bool late = check.sendBeforeMonoMs != long.max;
        if (late)
        {
            try late = monoNowMs >= check.sendBeforeMonoMs;
            catch (Exception) {} // fail closed: an unreadable clock means "too late"
        }
        if (!check.failure.length && late)
        {
            check.sendDeadlineHit = true;
            check.failure = "not sent: the latest send time passed while the connection was set up";
        }
        if (check.failure.length)
        {
            check.closed = true;
            WinHttpCloseHandle(h);
        }
        return 0;
    }

    /// `@trusted`: WinHTTP is a C API. This hands it NUL-terminated UTF-16
    /// copies of the request strings and the request's own body (which
    /// outlives the synchronous send), reads into a bounds-checked GC
    /// buffer, and closes every handle it opens on the way out.
    HttpResponse winHttpPerform(const ref HttpRequest req) @trusted
    {
        import std.utf : toUTF16z, toUTF8;
        import core.time : MonoTime, msecs;

        // Nested, so they share this function's @trusted boundary (their
        // attributes are inferred; both call into the C API).
        NetworkException lastError(string what, string url, WinHttpPhase phase = WinHttpPhase.setup)
        {
            import core.sys.windows.winbase : GetLastError;
            import std.format : format;

            const code = GetLastError();
            auto e = new NetworkException(format("%s %s: WinHTTP %s %s", what, url, code, winHttpErrorName(code)));
            e.stage = winHttpSendStage(code, phase);
            return e;
        }

        // A local setup call that failed (a session or request handle, or an
        // option WinHTTP refused): nothing went to the network and doing it
        // again fails the same way, so it is not a `NetworkException` and is
        // never retried (#207).
        CamundaException setupError(string what, string url)
        {
            import core.sys.windows.winbase : GetLastError;
            import std.format : format;

            const code = GetLastError();
            return new CamundaException(format("%s %s: WinHTTP %s %s", what, url, code, winHttpErrorName(code)));
        }

        HINTERNET openSession(bool direct)
        {
            import std.process : environment;
            import std.utf : toUTF16z;

            ProxyChoice p;
            try p = proxyFromEnv(environment.get("HTTPS_PROXY", environment.get("https_proxy", "")),
                environment.get("HTTP_PROXY", environment.get("http_proxy", "")));
            catch (Exception e) throw new ConfigException(e.msg);
            HINTERNET s;
            if (direct)
                // A host matched by NO_PROXY. WinHTTP refuses a per-request
                // proxy override on an automatic-proxy session (12011,
                // #207), so bypassed hosts get a session with no proxy.
                s = WinHttpOpen("camunda-orchestration-sdk-d"w.ptr, WINHTTP_ACCESS_TYPE_NO_PROXY,
                    WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
            else if (p.list.length)
                s = WinHttpOpen("camunda-orchestration-sdk-d"w.ptr, WINHTTP_ACCESS_TYPE_NAMED_PROXY,
                    p.list.toUTF16z, WINHTTP_NO_PROXY_BYPASS, 0);
            else
            {
                // The system proxy (including PAC); Windows 8.1+.
                s = WinHttpOpen("camunda-orchestration-sdk-d"w.ptr, WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
                    WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
                if (s is null) // older Windows: the WinHTTP-configured proxy
                    s = WinHttpOpen("camunda-orchestration-sdk-d"w.ptr, WINHTTP_ACCESS_TYPE_DEFAULT_PROXY,
                        WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
            }
            if (s is null) throw setupError("cannot open a WinHTTP session for", "");
            return s;
        }

        string readFileFor(string path, string what)
        {
            import std.file : readText;
            try return readText(path);
            catch (Exception e) throw new CamundaException("cannot read the " ~ what ~ " " ~ path ~ ": " ~ e.msg);
        }

        // Persists a PKCS#8 key (encrypted when `wsecret` is given) as the
        // named CNG key Schannel needs, once per process. The name is
        // process-scoped and derived from the key, so every thread that
        // wants it wants the same key: under `keyLock`, a name this process
        // already recorded is reused as is (another thread made it — never
        // deleted under a live handshake), and a name that exists without
        // being recorded was left by a crashed process that had this PID,
        // so that stale copy is reclaimed (#28: at most one copy per key).
        void persistKey(string name, const(wchar)[] wname, const(ubyte)[] der, const(wchar)[] wsecret,
            lazy string failure)
        {
            import core.atomic : atomicLoad;
            import std.algorithm : canFind;
            import std.format : format;

            auto lock = cast() atomicLoad(keyLock);
            lock.lock();
            scope (exit) lock.unlock();
            if (atomicLoad(importedKeys).get.canFind(name)) return;

            NCryptBuffer[2] params;
            params[0] = NCryptBuffer(cast(uint)(wname.length * wchar.sizeof), NCRYPTBUFFER_PKCS_KEY_NAME, wname.ptr);
            if (wsecret.length)
                params[1] = NCryptBuffer(cast(uint)(wsecret.length * wchar.sizeof), NCRYPTBUFFER_PKCS_SECRET, wsecret.ptr);
            auto desc = NCryptBufferDesc(0, wsecret.length ? 2 : 1, params.ptr);

            NCRYPT_HANDLE provider;
            int status = NCryptOpenStorageProvider(&provider, MS_KEY_STORAGE_PROVIDER.ptr, 0);
            if (status != 0) throw new CamundaException(format("cannot open the CNG key storage provider (0x%08X)", status));
            scope (exit) NCryptFreeObject(provider);
            enum NTE_EXISTS = 0x8009000F;
            NCRYPT_HANDLE handle;
            status = NCryptImportKey(provider, 0, "PKCS8_PRIVATEKEY"w.ptr, &desc, &handle, der.ptr,
                cast(DWORD) der.length, NCRYPT_DO_NOT_FINALIZE_FLAG);
            if (cast(uint) status == NTE_EXISTS)
            {
                deleteCngKeys(name);
                status = NCryptImportKey(provider, 0, "PKCS8_PRIVATEKEY"w.ptr, &desc, &handle, der.ptr,
                    cast(DWORD) der.length, NCRYPT_DO_NOT_FINALIZE_FLAG);
            }
            if (status == 0)
            {
                status = NCryptFinalizeKey(handle, 0);
                NCryptFreeObject(handle);
            }
            if (status != 0) throw new CamundaException(format("%s (NCrypt 0x%08X)", failure, status));
            atomicLoad(importedKeys).update((ref immutable(string)[] names) { names ~= name; });
        }

        // A leaf certificate (certs[0], with any intermediates in the same
        // store so the chain can be sent) whose CERT_KEY_PROV_INFO names
        // the persisted CNG key `wname`. The leaf keeps the store alive.
        PCCERT_CONTEXT leafWithKey(const(ubyte[])[] certs, const(wchar)[] wname, string certFrom)
        {
            import core.sys.windows.winbase : GetLastError;
            import std.format : format;

            auto store = CertOpenStore(cast(const(char)*) 2 /* CERT_STORE_PROV_MEMORY */, 0, 0, 0, null);
            if (store is null) throw new CamundaException(format("cannot create a certificate store (Windows error %s)", GetLastError()));
            scope (exit) CertCloseStore(store, 0);
            PCCERT_CONTEXT leaf;
            foreach (i, der; certs)
            {
                auto ctx = CertCreateCertificateContext(X509_ASN_ENCODING | PKCS_7_ASN_ENCODING, der.ptr, cast(DWORD) der.length);
                if (ctx is null) throw new CamundaException(format("%s: a certificate is not valid (Windows error %s)", certFrom, GetLastError()));
                scope (exit) CertFreeCertificateContext(ctx);
                if (!CertAddCertificateContextToStore(store, ctx, CERT_STORE_ADD_REPLACE_EXISTING, i == 0 ? &leaf : null))
                    throw new CamundaException(format("cannot store the client certificate (Windows error %s)", GetLastError()));
            }
            CryptKeyProvInfo info;
            info.pwszContainerName = wname.ptr;
            info.pwszProvName = MS_KEY_STORAGE_PROVIDER.ptr;
            if (!CertSetCertificateContextProperty(leaf, CERT_KEY_PROV_INFO_PROP_ID, 0, &info))
            {
                CertFreeCertificateContext(leaf);
                throw new CamundaException(format("cannot attach the client key (Windows error %s)", GetLastError()));
            }
            return leaf;
        }

        // The client certificate, made once per thread: its key imported
        // into a named CNG key (Schannel refuses ephemeral keys; spike in
        // #28) that the certificate's CERT_KEY_PROV_INFO points at.
        PCCERT_CONTEXT clientCertFor()
        {
            import camunda.pem : parsePem, pemBlocks, PemBlock;
            import camunda.tlskeys : cngKeyName;
            import std.process : thisProcessID;
            import std.utf : toUTF16;

            const certFrom = req.certPem.length ? "CAMUNDA_MTLS_CERT" : req.certPath;
            const keyFrom = req.keyPem.length ? "CAMUNDA_MTLS_KEY" : req.keyPath;
            const certText = req.certPem.length ? req.certPem : readFileFor(req.certPath, "client certificate");
            const keyText = req.keyPem.length ? req.keyPem : readFileFor(req.keyPath, "client key");
            const cacheKey = certText ~ "\0" ~ keyText ~ "\0" ~ req.keyPassphrase;
            if (auto c = cacheKey in clientCerts) return *c;

            immutable(ubyte)[][] certs;
            PemBlock[] keys;
            try
            {
                certs = pemBlocks(certText, "CERTIFICATE");
                keys = parsePem(keyText);
            }
            catch (Exception e) throw new CamundaException("client certificate or key: " ~ e.msg);
            if (!certs.length) throw new CamundaException(certFrom ~ " contains no PEM certificate");
            PemBlock key;
            foreach (k; keys)
                if (k.label.length >= 11 && k.label[$ - 11 .. $] == "PRIVATE KEY") { key = k; break; }
            bool encrypted;
            switch (key.label)
            {
            case "PRIVATE KEY": break;
            case "ENCRYPTED PRIVATE KEY":
                if (!req.keyPassphrase.length)
                    throw new CamundaException(keyFrom ~ " is encrypted; set CAMUNDA_MTLS_KEY_PASSPHRASE");
                encrypted = true;
                break;
            case "RSA PRIVATE KEY", "EC PRIVATE KEY":
                // CNG imports PKCS#8 only: wrap PKCS#1 / SEC1 (lossless).
                import camunda.pem : toPkcs8;
                try key.der = toPkcs8(key);
                catch (Exception e) throw new CamundaException(keyFrom ~ ": " ~ e.msg);
                break;
            case null:
                throw new CamundaException(keyFrom ~ " contains no PEM private key");
            default:
                throw new CamundaException(keyFrom ~ ": unsupported key type " ~ key.label);
            }

            // Same name, same key: a hash of the key and its passphrase,
            // scoped to this process (another process may use the same key
            // and delete its own copy at exit). The passphrase is part of the
            // name so that a wrong one can't reuse a key that the right one
            // already imported: it gets its own name, and its import fails.
            const name = cngKeyName(thisProcessID, key.der, req.keyPassphrase);
            const wname = toUTF16(name) ~ "\0"w;
            persistKey(name, wname, key.der, encrypted ? toUTF16(req.keyPassphrase) ~ "\0"w : null,
                "cannot import the client key from " ~ keyFrom
                ~ (encrypted ? " (is CAMUNDA_MTLS_KEY_PASSPHRASE right?)" : ""));
            auto leaf = leafWithKey(certs, wname, certFrom);
            clientCerts[cacheKey] = leaf;
            return leaf;
        }

        // The client certificate from a PKCS#12 keystore, made once per
        // thread (#34). The PFX is opened without persisting anything
        // (PKCS12_NO_PERSIST_KEY): a container name it carries can neither
        // collide with nor name a key the user already has, and keys other
        // than the leaf's are never written to disk. The leaf's key is
        // exported (PKCS#8, encrypted under a one-off secret) and persisted
        // under an SDK-owned, process-scoped name exactly like a PEM key, and
        // the certificates are rebuilt to point at it.
        PCCERT_CONTEXT keystoreCertFor()
        {
            import camunda.tlskeys : cngKeyName, pkcs12PbeParams;
            import core.sys.windows.winbase : GetLastError;
            import std.file : read;
            import std.format : format;
            import std.process : thisProcessID;
            import std.utf : toUTF16;

            const cacheKey = "p12:" ~ req.keystorePath ~ "\0" ~ req.keystorePassword;
            if (auto c = cacheKey in clientCerts) return *c;
            const(ubyte)[] pfx;
            try pfx = cast(const(ubyte)[]) read(req.keystorePath);
            catch (Exception e) throw new CamundaException("cannot read the keystore " ~ req.keystorePath ~ ": " ~ e.msg);
            CRYPT_DATA_BLOB blob;
            blob.cbData = cast(DWORD) pfx.length;
            blob.pbData = cast(ubyte*) pfx.ptr;
            const wpass = toUTF16(req.keystorePassword) ~ "\0"w;
            auto store = PFXImportCertStore(&blob, wpass.ptr, CRYPT_EXPORTABLE | PKCS12_NO_PERSIST_KEY | PKCS12_ALWAYS_CNG_KSP);
            if (store is null)
            {
                const code = GetLastError();
                throw new CamundaException(code == 86 /* ERROR_INVALID_PASSWORD */
                    ? "cannot open the keystore " ~ req.keystorePath ~ ": wrong CAMUNDA_TLS_KEYSTORE_PASSWORD"
                    : format("cannot open the keystore %s (Windows error %s)", req.keystorePath, code));
            }
            scope (exit) CertCloseStore(store, 0);

            // The leaf is the first certificate with a private key; the
            // others travel with it as the chain. An unpersisted key hangs
            // off its certificate as CERT_NCRYPT_KEY_HANDLE_PROP_ID, owned by
            // the context; CryptAcquireCertificatePrivateKey is the fallback.
            enum CERT_NCRYPT_KEY_HANDLE_PROP_ID = 78;
            const(ubyte)[] leafDer;
            const(ubyte)[][] others;
            NCRYPT_HANDLE key;
            bool freeKey;
            scope (exit) if (freeKey) NCryptFreeObject(key);
            for (PCCERT_CONTEXT c = CertEnumCertificatesInStore(store, null); c !is null;
                    c = CertEnumCertificatesInStore(store, c))
            {
                const der = c.pbCertEncoded[0 .. c.cbCertEncoded].idup;
                if (leafDer is null)
                {
                    NCRYPT_HANDLE k;
                    DWORD hsize = NCRYPT_HANDLE.sizeof;
                    DWORD spec;
                    int callerFrees;
                    if (CertGetCertificateContextProperty(c, CERT_NCRYPT_KEY_HANDLE_PROP_ID, &k, &hsize))
                    {
                        leafDer = der;
                        key = k;
                        continue;
                    }
                    if (CryptAcquireCertificatePrivateKey(c, CRYPT_ACQUIRE_SILENT_FLAG | CRYPT_ACQUIRE_ONLY_NCRYPT_KEY_FLAG,
                            null, &k, &spec, &callerFrees))
                    {
                        leafDer = der;
                        key = k;
                        freeKey = callerFrees != 0;
                        continue;
                    }
                }
                others ~= der;
            }
            if (leafDer is null)
                throw new CamundaException(format("the keystore %s holds no certificate with a private key (Windows error %s)",
                    req.keystorePath, GetLastError()));

            // Encrypted PKCS#8 is the only export CRYPT_EXPORTABLE allows,
            // under a one-off secret that only lives (in memory) until
            // persistKey has imported the key again. The salt and secret come
            // from CNG's CSPRNG (#122). The wrap stays PBE-SHA1-3DES:
            // NCryptExportKey documents only the PKCS#12 PBE schemes for
            // PKCS8_PRIVATEKEY, not PBES2 (.NET's CngPkcs8 hits the same
            // limit and re-encrypts in managed code). The wrap is transient:
            // neither it nor its secret is written to disk or leaves the
            // process; it only spans the export and the re-import below.
            ubyte[8 + 32] random;
            const rngStatus = BCryptGenRandom(null, random.ptr, cast(uint) random.length,
                BCRYPT_USE_SYSTEM_PREFERRED_RNG);
            if (rngStatus != 0)
                throw new CamundaException(format("cannot generate random bytes (BCryptGenRandom 0x%08X)", rngStatus));
            const salt = random[0 .. 8];
            import std.digest : toHexString, LetterCase;
            const wsecret = toUTF16(toHexString!(LetterCase.lower)(random[8 .. $])) ~ "\0"w;
            scope (exit) random[] = 0;
            auto pbe = pkcs12PbeParams(2000, salt[]);
            static immutable char[] oid = "1.2.840.113549.1.12.1.3\0";
            NCryptBuffer[3] params;
            params[0] = NCryptBuffer(cast(uint)(wsecret.length * wchar.sizeof), NCRYPTBUFFER_PKCS_SECRET, wsecret.ptr);
            params[1] = NCryptBuffer(cast(uint) oid.length, NCRYPTBUFFER_PKCS_ALG_OID, oid.ptr);
            params[2] = NCryptBuffer(cast(uint) pbe.length, NCRYPTBUFFER_PKCS_ALG_PARAM, pbe.ptr);
            auto desc = NCryptBufferDesc(0, 3, params.ptr);
            DWORD size;
            int status = NCryptExportKey(key, 0, "PKCS8_PRIVATEKEY"w.ptr, &desc, null, 0, &size, 0);
            ubyte[] exported;
            if (status == 0)
            {
                exported = new ubyte[size];
                status = NCryptExportKey(key, 0, "PKCS8_PRIVATEKEY"w.ptr, &desc, exported.ptr, size, &size, 0);
            }
            if (status != 0)
                throw new CamundaException(format("cannot read the key from the keystore %s (NCrypt 0x%08X)",
                    req.keystorePath, status));

            // Same keystore and password, same key (see cngKeyName).
            const name = cngKeyName(thisProcessID, pfx, req.keystorePassword, "p12");
            const wname = toUTF16(name) ~ "\0"w;
            persistKey(name, wname, exported[0 .. size], wsecret,
                "cannot store the key from the keystore " ~ req.keystorePath);
            auto leaf = leafWithKey([leafDer] ~ others, wname, req.keystorePath);
            clientCerts[cacheKey] = leaf;
            return leaf;
        }

        // The chain engine for this request's trust source, made once per
        // thread. A custom CA is an exclusive root: only it is trusted.
        HCERTCHAINENGINE engineFor(string key, lazy string caText, string trust)
        {
            import core.sys.windows.winbase : GetLastError;
            import std.format : format;
            import camunda.pem : pemBlocks;

            if (auto e = key in engines) return *e;
            CertChainEngineConfig config;
            config.cbSize = CertChainEngineConfig.sizeof;
            config.dwUrlRetrievalTimeout = 5_000; // CRL/OCSP fetches, per chain
            if (key.length)
            {
                immutable(ubyte)[][] ders;
                try ders = pemBlocks(caText, "CERTIFICATE");
                catch (Exception e) throw new CamundaException(trust ~ ": " ~ e.msg);
                if (!ders.length) throw new CamundaException(trust ~ " contains no PEM certificate");
                auto store = CertOpenStore(cast(const(char)*) 2 /* CERT_STORE_PROV_MEMORY */, 0, 0, 0, null);
                if (store is null) throw new CamundaException(format("cannot create a certificate store (Windows error %s)", GetLastError()));
                caStores[key] = store;
                foreach (der; ders)
                {
                    auto ctx = CertCreateCertificateContext(X509_ASN_ENCODING | PKCS_7_ASN_ENCODING, der.ptr, cast(DWORD) der.length);
                    if (ctx is null) throw new CamundaException(format("%s: a certificate is not valid (Windows error %s)", trust, GetLastError()));
                    CertAddCertificateContextToStore(store, ctx, CERT_STORE_ADD_REPLACE_EXISTING, null);
                    CertFreeCertificateContext(ctx);
                }
                config.hExclusiveRoot = store;
                // An intermediate CA in the file is a trust anchor too, as
                // curl (OpenSSL's partial-chain mode) treats it.
                config.dwExclusiveFlags = CERT_CHAIN_EXCLUSIVE_ENABLE_CA_FLAG;
            }
            HCERTCHAINENGINE engine;
            if (!CertCreateCertificateChainEngine(&config, &engine))
                throw new CamundaException(format("cannot create a certificate chain engine (Windows error %s)", GetLastError()));
            engines[key] = engine;
            return engine;
        }

        UrlParts u;
        try u = splitUrl(req.url);
        catch (Exception e) throw new CamundaException(e.msg);

        const tlsKey = req.caPath ~ "\0" ~ req.certPath ~ "\0" ~ req.keyPath ~ "\0" ~ req.keyPassphrase
            ~ "\0" ~ req.caPem ~ "\0" ~ req.certPem ~ "\0" ~ req.keyPem
            ~ "\0" ~ req.keystorePath ~ "\0" ~ req.keystorePassword;
        // NO_PROXY, with curl's matching, for an explicit and a system proxy:
        // a matched host goes through its own direct session.
        import std.process : environment;
        const direct = noProxyMatches(environment.get("NO_PROXY", environment.get("no_proxy", "")), u.host);
        const sessionKey = sessionKeyFor(tlsKey, direct);
        HINTERNET session;
        if (auto found = sessionKey in sessions) session = *found;
        else sessions[sessionKey] = session = openSession(direct);

        auto conn = WinHttpConnect(session, u.host.toUTF16z, u.port, 0);
        if (conn is null) throw lastError("cannot connect to", req.url);
        scope (exit) WinHttpCloseHandle(conn);

        switch (req.method)
        {
        case "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE": break;
        default: throw new CamundaException("unsupported HTTP method: " ~ req.method);
        }
        // ESCAPE_DISABLE: send the target exactly as built (joinUrl already
        // percent-encodes), as curl does.
        TlsCheck check;
        auto h = WinHttpOpenRequest(conn, req.method.toUTF16z, u.target.toUTF16z, null,
            WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES,
            (u.secure ? WINHTTP_FLAG_SECURE : 0) | WINHTTP_FLAG_ESCAPE_DISABLE);
        if (h is null) throw setupError("cannot open a request to", req.url);
        scope (exit) if (check is null || !check.closed) WinHttpCloseHandle(h);

        // Always installed: besides the TLS and send-time checks, the
        // callback records the last send status (#168), so a send-phase
        // failure before it (a timeout while connecting) is `notSent`.
        check = new TlsCheck;
        check.sendBeforeMonoMs = req.sendBeforeMonoMs;
        if (u.secure)
        {
            // Every HTTPS request is checked in the send callback, before any
            // byte goes out: against the custom CA if one is set, else
            // against the Windows store, with revocation soft-fail either
            // way (#28).
            check.https = true;
            check.revocationHardFail = req.revocationHardFail;
            check.host = u.host.toUTF16z;
            check.hostName = u.host;
            string key;
            if (req.caPem.length)
            {
                key = "pem:" ~ req.caPem;
                check.trust = "the CA in CAMUNDA_MTLS_CA";
                check.engine = engineFor(key, req.caPem, check.trust);
            }
            else if (req.caPath.length)
            {
                key = "path:" ~ req.caPath;
                check.trust = "the CA in " ~ req.caPath;
                check.engine = engineFor(key, readFileFor(req.caPath, "CA file"), check.trust);
            }
            else
            {
                check.trust = "a CA in the Windows certificate store";
                check.engine = engineFor("", null, check.trust);
            }
            // The callback checks trust, host name and dates on every HTTPS
            // request (setup fails if it can't be registered), so WinHTTP's
            // own copies of those checks are off: they would reject first,
            // with a generic 12175 instead of the reason.
            DWORD flags;
            DWORD flagsSize = flags.sizeof;
            WinHttpQueryOption(h, WINHTTP_OPTION_SECURITY_FLAGS, &flags, &flagsSize);
            flags |= SECURITY_FLAG_IGNORE_UNKNOWN_CA | SECURITY_FLAG_IGNORE_CERT_CN_INVALID
                | SECURITY_FLAG_IGNORE_CERT_DATE_INVALID;
            if (!WinHttpSetOption(h, WINHTTP_OPTION_SECURITY_FLAGS, &flags, flags.sizeof))
                throw setupError("cannot set the TLS options for", req.url);
            if (req.certPath.length || req.certPem.length || req.keystorePath.length)
            {
                auto cert = req.keystorePath.length ? keystoreCertFor() : clientCertFor();
                if (!WinHttpSetOption(h, WINHTTP_OPTION_CLIENT_CERT_CONTEXT, cast(void*) cert, CERT_CONTEXT.sizeof))
                    throw setupError("cannot set the client certificate for", req.url);
            }
        }
        if (check !is null)
        {
            size_t contextValue = cast(size_t) cast(void*) check;
            if (!WinHttpSetOption(h, WINHTTP_OPTION_CONTEXT_VALUE, &contextValue, contextValue.sizeof))
                throw setupError("cannot set the TLS check for", req.url);
            if (WinHttpSetStatusCallback(h, &tlsCheckCallback, 0x30 /* WINHTTP_CALLBACK_FLAG_SEND_REQUEST */, 0)
                    == WINHTTP_INVALID_STATUS_CALLBACK)
                throw setupError("cannot set the TLS check for", req.url);
        }

        // The session is shared by every client on this thread: no cookie
        // jar (one client's cookies must not reach another), and no
        // automatic redirects (WinHTTP would replay caller headers such as
        // credentials to the new host), and no automatic authentication
        // (WinHTTP's auto-logon would answer NTLM/Negotiate challenges with
        // the caller's Windows identity, even under AuthStrategy.none):
        // authentication comes only from the SDK's own headers. Same
        // behaviour as the curl backend.
        DWORD features = WINHTTP_DISABLE_COOKIES | WINHTTP_DISABLE_REDIRECTS
            | WINHTTP_DISABLE_AUTHENTICATION;
        // No silent re-send on a reused connection (see
        // `WireRequest.freshConnection`): no keep-alive, so the request does
        // not take a pooled connection. Same as curl's CURLOPT_FRESH_CONNECT.
        if (req.freshConnection) features |= WINHTTP_DISABLE_KEEP_ALIVE;
        if (!WinHttpSetOption(h, WINHTTP_OPTION_DISABLE_FEATURE, &features, DWORD.sizeof))
            throw setupError("cannot configure the request to", req.url);

        // One deadline for the whole request: every blocking step gets only
        // the time that is left. The TLS check's revocation retrieval is
        // bounded by the same budget (its callback runs inside the send).
        const timeout = cast(long)(req.timeoutMs > 0 ? req.timeoutMs : 30_000);
        const deadline = MonoTime.currTime + timeout.msecs;
        if (check !is null)
        {
            const left = (deadline - MonoTime.currTime).total!"msecs";
            check.remainingMs = left > 0 ? left : 1;
        }
        void armTimeouts(string stage)
        {
            const left = (deadline - MonoTime.currTime).total!"msecs";
            if (left <= 0)
                throw new NetworkException("timed out " ~ stage ~ " " ~ req.url);
            const ms = cast(int)(left > int.max ? int.max : left);
            WinHttpSetTimeouts(h, ms, ms, ms, ms);
        }
        armTimeouts("before sending to");

        const(ubyte)[] payload;
        if (req.rawBody.length) payload = req.rawBody;
        else if (req.body_.length) payload = cast(const(ubyte)[]) req.body_;
        const hasBody = payload.length > 0 && req.method != "GET" && req.method != "HEAD";
        if (!hasBody) payload = null;

        // Headers: the caller's always win. An empty value means "don't
        // send this header" (curl's convention, used for Expect). WinHTTP
        // never sends Expect on its own, so suppressExpect needs nothing.
        string headers;
        foreach (k, v; req.headers)
            if (v.length) headers ~= k ~ ": " ~ v ~ "\r\n";
        if (hasBody && !hasHeaderNamed(req.headers, "content-type"))
            headers ~= "Content-Type: " ~ (req.contentType.length ? req.contentType : "application/json") ~ "\r\n";
        else if (!hasBody && (req.method == "POST" || req.method == "PUT" || req.method == "PATCH"))
            headers ~= "Content-Length: 0\r\n";
        auto wideHeaders = headers.length ? headers.toUTF16z : WINHTTP_NO_ADDITIONAL_HEADERS;

        const len = bodyLengthDword(payload.length, req.url);
        if (!WinHttpSendRequest(h, wideHeaders, headers.length ? cast(DWORD) -1 : 0,
                cast(void*) payload.ptr, len, len, 0))
        {
            if (check !is null && check.sendDeadlineHit)
                throw new SendDeadlineException(check.failure);
            if (check !is null && check.failure.length)
                throw new NetworkException("TLS: " ~ check.failure ~ " (" ~ redactUserinfo(req.url) ~ ")");
            throw lastError("cannot send to", req.url, sendFailurePhase(check !is null, check is null ? 0 : check.lastSendStatus));
        }
        armTimeouts("waiting for a response from");
        if (!WinHttpReceiveResponse(h, null))
            throw lastError("no response from", req.url, WinHttpPhase.receive);

        HttpResponse res;
        DWORD status, size = DWORD.sizeof;
        if (!WinHttpQueryHeaders(h, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                WINHTTP_HEADER_NAME_BY_INDEX, &status, &size, WINHTTP_NO_HEADER_INDEX))
            throw lastError("no status line from", req.url, WinHttpPhase.receive);
        res.status = cast(int) status;

        wchar[512] ct;
        DWORD ctSize = ct.sizeof;
        if (WinHttpQueryHeaders(h, WINHTTP_QUERY_CONTENT_TYPE, WINHTTP_HEADER_NAME_BY_INDEX,
                ct.ptr, &ctSize, WINHTTP_NO_HEADER_INDEX))
            res.contentType = toUTF8(ct[0 .. ctSize / wchar.sizeof]);

        ubyte[] buf;
        ubyte[16 * 1024] chunk;
        for (;;)
        {
            armTimeouts("reading the response from");
            DWORD got;
            if (!WinHttpReadData(h, chunk.ptr, cast(DWORD) chunk.length, &got))
                throw lastError("cannot read the response from", req.url, WinHttpPhase.receive);
            if (MonoTime.currTime > deadline)
                throw new NetworkException("timed out reading the response from " ~ req.url);
            if (got == 0) break;
            buf ~= chunk[0 .. got];
        }
        res.bytes = buf.idup;
        res.body_ = ownText(buf);
        return res;
    }
}

version (Windows) unittest
{
    import std.algorithm.searching : canFind;
    import std.exception : collectException;

    // A client certificate that can't be read fails before connecting.
    HttpRequest tls;
    tls.url = "https://127.0.0.1:9/v2/topology";
    tls.certPath = "no-such-client.pem";
    tls.keyPath = "no-such-client.key";
    auto e = collectException!CamundaException(winHttpPerform(tls));
    assert(e !is null && e.msg.canFind("cannot read the client certificate"), e is null ? "no exception" : e.msg);

    // A legacy encrypted PEM key gets a conversion hint, not an NCrypt code.
    HttpRequest pkcs1;
    pkcs1.url = "https://127.0.0.1:9/v2/topology";
    pkcs1.certPem = "-----BEGIN CERTIFICATE-----\nAQ==\n-----END CERTIFICATE-----\n";
    pkcs1.keyPem = "-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,00\n\nAQ==\n-----END RSA PRIVATE KEY-----\n";
    e = collectException!CamundaException(winHttpPerform(pkcs1));
    assert(e !is null && e.msg.canFind("openssl pkcs8 -topk8"), e is null ? "no exception" : e.msg);

    // A refused connection is a NetworkException that says so.
    HttpRequest closed;
    closed.url = "http://127.0.0.1:9/v2/topology";
    closed.timeoutMs = 5_000;
    auto n = collectException!NetworkException(winHttpPerform(closed));
    assert(n !is null && n.msg.canFind("could not connect"), n is null ? "no exception" : n.msg);
}

// A latest send time that passes before the request goes out (here: by the
// time the connection is set up) stops it in the send callback: no byte is
// written and the error is `SendDeadlineException`, not a network error.
version (Windows) unittest
{
    import std.conv : to;
    import std.exception : collectException;
    import std.socket : InternetAddress, Socket, SocketOption, SocketOptionLevel, TcpSocket;
    import core.time : dur;
    import camunda.safeio : monoNowMs;

    auto listener = new TcpSocket;
    scope (exit) listener.close();
    listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
    listener.listen(1);
    const port = (cast(InternetAddress) listener.localAddress).port;

    HttpRequest late;
    late.method = "POST";
    late.url = "http://127.0.0.1:" ~ port.to!string ~ "/v2/jobs/1/completion";
    late.body_ = "{}";
    late.timeoutMs = 5_000;
    late.sendBeforeMonoMs = monoNowMs; // already passed when the connection is up
    auto e = collectException!SendDeadlineException(winHttpPerform(late));
    assert(e !is null, "a late request was not stopped before sending");

    Socket conn = listener.accept();
    scope (exit) conn.close();
    conn.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(500));
    ubyte[64] buf;
    assert(conn.receive(buf[]) <= 0, "a request byte was sent after the latest send time");
}

version (Windows)
{
    import camunda.safeio : Chan;

    /// Answers `count` requests with `200 {}`, one per connection, and
    /// sends each request line on `lines`. Sends its port on `port` first.
    private void requestLineServer(Chan!int port, Chan!string lines, int count)
    {
        import core.time : dur;
        import std.socket : InternetAddress, Socket, SocketOption, SocketOptionLevel, SocketSet, TcpSocket;
        import std.string : indexOf;
        auto listener = new TcpSocket;
        scope (exit) listener.close();
        listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        listener.listen(8);
        port.put((cast(InternetAddress) listener.localAddress).port);
        foreach (_; 0 .. count)
        {
            auto ready = new SocketSet;
            ready.add(listener);
            if (Socket.select(ready, null, null, dur!"msecs"(10_000)) <= 0) return;
            auto conn = listener.accept();
            scope (exit) conn.close();
            conn.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(5_000));
            string got;
            ubyte[4096] chunk;
            while (got.indexOf("\r\n\r\n") < 0)
            {
                const r = conn.receive(chunk[]);
                if (r <= 0) break;
                got ~= cast(const(char)[]) chunk[0 .. r];
            }
            const eol = got.indexOf("\r\n");
            lines.put(eol >= 0 ? got[0 .. eol] : got);
            conn.send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
        }
    }

    /// Sends one GET to `url` on a new thread (so with new sessions, which
    /// read the proxy variables) and sends "ok" or the error on `result`.
    private void getOnNewThread(string url, Chan!string result)
    {
        HttpRequest r;
        r.url = url;
        r.timeoutMs = 5_000;
        try
        {
            const res = winHttpPerform(r);
            result.put(res.status == 200 ? "ok" : "status");
        }
        catch (Exception e) result.put(e.msg);
    }
}

// #207: a host matched by NO_PROXY is reached directly, both with the system
// proxy (no proxy variable set) and with an explicit proxy; a host not
// matched still goes through the explicit proxy.
version (Windows) unittest
{
    import std.algorithm.searching : startsWith;
    import std.conv : to;
    import std.process : environment;
    import camunda.safeio : spawn;

    string[string] saved;
    foreach (k; ["HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "NO_PROXY", "no_proxy"])
    {
        if (auto v = environment.get(k, null)) saved[k] = v;
        environment.remove(k);
    }
    scope (exit) foreach (k; ["HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY"])
    {
        environment.remove(k);
        if (auto v = k in saved) environment[k] = *v;
    }

    auto port = Chan!int.make;
    auto lines = Chan!string.make;
    auto server = spawn(&requestLineServer, port, lines, 3);
    int p;
    port.take(p);
    const url = "http://127.0.0.1:" ~ p.to!string ~ "/v2/topology";

    string get(string url)
    {
        auto result = Chan!string.make;
        auto h = spawn(&getOnNewThread, url, result);
        string r;
        result.take(r);
        h.join();
        return r;
    }

    string line;
    // The system proxy (automatic-proxy session): bypassed, sent directly.
    environment["NO_PROXY"] = "127.0.0.1";
    auto r = get(url);
    assert(r == "ok", "NO_PROXY with the system proxy: " ~ r);
    lines.take(line);
    assert(line.startsWith("GET /v2/topology "), line);

    // An explicit proxy (here the same server): still bypassed.
    environment["HTTP_PROXY"] = "http://127.0.0.1:" ~ p.to!string;
    r = get(url);
    assert(r == "ok", "NO_PROXY with an explicit proxy: " ~ r);
    lines.take(line);
    assert(line.startsWith("GET /v2/topology "), line);

    // Not matched: the request goes to the proxy, in absolute form. (WinHTTP
    // never proxies a loopback address, so the host is a name only the
    // proxy sees; it is not resolved here.)
    environment["NO_PROXY"] = "example.com";
    r = get("http://proxied.invalid:" ~ p.to!string ~ "/v2/topology");
    assert(r == "ok", "through the explicit proxy: " ~ r);
    lines.take(line);
    assert(line.startsWith("GET http://proxied.invalid:"), line);
    server.join();
}
