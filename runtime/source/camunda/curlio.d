/// The POSIX I/O thread of an `HttpEngine`: one thread drives libcurl's
/// multi interface for every request of the engine, over a small pool of
/// keep-alive connections (camunda/orchestration-cluster-api-dlang#54).
///
/// Every libcurl call is here. Each easy handle belongs to the I/O thread
/// alone; other threads only queue `Submission`s and call
/// `curl_multi_wakeup`, which libcurl documents as callable from any thread.
module camunda.curlio;

@safe:

version (Windows) {} else:

import camunda.http;
import camunda.safeio : ThreadSafe, monoNowMs, ownText;
import core.stdc.config : c_long;

private alias CURL = void;
private alias CURLM = void;

// The multi calls Phobos' `etc.c.curl` binding predates. They make
// libcurl 7.68 (January 2020) the minimum the SDK links against (README,
// "Requirements").
private extern (C) @system nothrow @nogc
{
    int curl_multi_poll(CURLM* multi, void* extraFds, uint extraNfds, int timeoutMs, int* numfds);
    int curl_multi_wakeup(CURLM* multi);
    void curl_easy_reset(CURL* handle);
}

// libcurl >= 7.77 blob options (CURLOPTTYPE_BLOB + n); Phobos' CurlOption
// enum predates them.
private enum : int { curlOptSslCertBlob = 40_291, curlOptSslKeyBlob = 40_292, curlOptCaInfoBlob = 40_309 }
// CURLOPT_POSTFIELDSIZE_LARGE, CURLOPT_COPYPOSTFIELDS.
private enum : int { curlOptPostFieldSizeLarge = 30_120, curlOptCopyPostFields = 10_165 }
// libcurl >= 7.80: CURLOPT_PREREQFUNCTION, CURLOPT_PREREQDATA.
private enum : int { curlOptPrereqFunction = 20_312, curlOptPrereqData = 10_313 }

/// `struct curl_blob`; CURL_BLOB_COPY makes libcurl keep its own copy.
private struct CurlBlob
{
    const(void)* data;
    size_t len;
    uint flags;
}

private shared bool globalInitDone;

/// Run `curl_global_init` once per process, before any other libcurl call.
/// `@trusted`: the flag is only touched inside the process-wide
/// `synchronized` section; `curl_global_init` takes a plain flag word.
void curlGlobalInitOnce() @trusted
{
    import core.atomic : atomicLoad, atomicStore;
    import etc.c.curl : curl_global_init;
    if (atomicLoad(globalInitDone)) return;
    synchronized
    {
        if (atomicLoad(globalInitDone)) return;
        curl_global_init(3 /* CURL_GLOBAL_ALL */);
        atomicStore(globalInitDone, true);
    }
}

/// Wake the I/O thread blocked in `curl_multi_poll`.
/// `@trusted`: `curl_multi_wakeup` is documented thread-safe; the engine
/// calls it under its lock, while `multi` is still attached (not freed).
void multiWakeup(void* multi) @trusted
{
    curl_multi_wakeup(multi);
}

/// One request in flight on the I/O thread.
private final class Transfer
{
    Submission sub;
    CURL* easy;
    void* headers; // curl_slist*
    ubyte[] body_;
    string contentType;
    char[256] errorBuffer; // CURL_ERROR_SIZE
    /// The prereq callback stopped it: connection setup ran past the latest
    /// send time, so no request byte went out.
    bool sendDeadlineHit;
    /// No prereq hook (libcurl before 7.80): connection setup was capped to
    /// the time left before the latest send time instead.
    bool connectCapped;
}

version (unittest) private shared long prereqDelayMs; // test hook: slow connection setup
version (unittest) private shared bool forceNoPrereq; // test hook: behave like libcurl < 7.80
/// Set once libcurl rejected CURLOPT_PREREQFUNCTION (libcurl before 7.80).
private shared bool prereqUnsupported;

/// How a request is limited when libcurl has no prereq hook.
struct LegacySendCap
{
    bool reject;  /// the latest send time has passed: do not send
    bool capped;  /// the timeouts must be lowered to `limitMs`
    long limitMs; /// the overall and connect timeout to use
}

/// Without the prereq hook the latest send time is enforced before every
/// send: a request past it is rejected, and otherwise both the overall and
/// the connect timeout are clamped to the time left, so libcurl cannot run
/// past it. Pure: `nowMs` is passed in, so it is tested without libcurl.
LegacySendCap legacySendCap(long sendBeforeMs, long nowMs, long timeoutMs) pure nothrow @nogc
{
    LegacySendCap c;
    c.limitMs = timeoutMs;
    if (sendBeforeMs == long.max) return c;
    const left = sendBeforeMs - nowMs;
    if (left <= 0) { c.reject = true; c.limitMs = 0; return c; }
    if (left < timeoutMs) { c.capped = true; c.limitMs = left; }
    return c;
}

// Deterministic: driven by explicit times, no libcurl and no clock.
unittest
{
    assert(legacySendCap(1_000, 1_000, 5_000).reject);  // exactly at the cutoff
    assert(legacySendCap(1_000, 1_500, 5_000).reject);  // past it
    auto c = legacySendCap(1_000, 900, 5_000);           // 100 ms left
    assert(!c.reject && c.capped && c.limitMs == 100);
    c = legacySendCap(10_000, 0, 5_000);                 // cutoff after the timeout
    assert(!c.reject && !c.capped && c.limitMs == 5_000);
    c = legacySendCap(long.max, 0, 5_000);               // no cutoff
    assert(!c.reject && !c.capped && c.limitMs == 5_000);
    // A retry re-evaluates with the later time: once past, it is rejected.
    assert(!legacySendCap(1_000, 999, 5_000).reject);
    assert(legacySendCap(1_000, 1_001, 5_000).reject);
}

/// What `applyLegacySendCap` decided.
enum LegacyStart
{
    send,   /// send with the unchanged timeouts
    capped, /// send with both timeouts clamped to the time left
    reject, /// do not send: past the latest send time, or the clamp failed
}

/// Enforces the latest send time without the prereq hook. Reads `now`
/// once: call it right before the transfer is added to libcurl, so
/// libcurl's timer starts as close as possible to the reading. `capped`
/// means both timeouts must be clamped to `limitMs` before sending; pass
/// whether that worked to `clampOutcome`.
LegacyStart applyLegacySendCap(Now)(long sendBeforeMs, long timeoutMs, scope Now now,
    out long limitMs)
{
    const cap = legacySendCap(sendBeforeMs, now(), timeoutMs);
    limitMs = cap.limitMs;
    if (cap.reject) return LegacyStart.reject;
    return cap.capped ? LegacyStart.capped : LegacyStart.send;
}

/// Fails closed: if the clamp could not be set, libcurl could run past the
/// latest send time, so the request is not sent.
LegacyStart clampOutcome(bool clamped) pure nothrow @nogc
{
    return clamped ? LegacyStart.capped : LegacyStart.reject;
}

// Deterministic, on a fake clock: the clock is read when the cap is
// applied (not earlier), and a failing clamp is not sent.
unittest
{
    long clock = 900;
    long now() { return clock; }
    long limit;
    // Time passes between preparing the request and applying the cap: the
    // clamp uses the later reading.
    clock = 950;
    assert(applyLegacySendCap(1_000, 5_000, &now, limit) == LegacyStart.capped);
    assert(limit == 50);
    // Past the cutoff by the time the cap is applied: not sent.
    clock = 1_000;
    assert(applyLegacySendCap(1_000, 5_000, &now, limit) == LegacyStart.reject);
    // No clamp needed.
    clock = 900;
    assert(applyLegacySendCap(10_000, 5_000, &now, limit) == LegacyStart.send);
    assert(limit == 5_000);
    // The clamp fails: fail closed.
    assert(clampOutcome(false) == LegacyStart.reject);
    assert(clampOutcome(true) == LegacyStart.capped);
}

/// libcurl's prereq callback: runs once the connection is set up (new or
/// reused), right before the request is sent. Aborts a request whose latest
/// send time passed during connection setup (DNS, TCP, TLS).
/// `@trusted`: `data` is the `Transfer` registered with CURLOPT_PREREQDATA,
/// kept alive in `active` for the whole transfer; the address strings are
/// not read.
private extern (C) int onPrereq(void* data, char* primaryIp, char* localIp, int primaryPort,
    int localPort) @trusted nothrow
{
    version (unittest)
    {
        import core.atomic : atomicLoad;
        import camunda.safeio : sleepMs;
        if (const d = atomicLoad(prereqDelayMs)) try sleepMs(d); catch (Exception) {}
    }
    auto t = cast(Transfer) data;
    bool late = true; // fail closed: a clock that can't be read means "too late"
    try late = t.sub.sendDeadlinePassed(monoNowMs);
    catch (Exception) {}
    if (!late) return 0; // CURL_PREREQFUNC_OK
    t.sendDeadlineHit = true;
    return 1; // CURL_PREREQFUNC_ABORT
}

/// libcurl's write callback: append the body chunk.
/// `@trusted`: `data` is the `Transfer` the I/O thread registered and keeps
/// alive (`active`) for the whole transfer; `ptr[0 .. size * n]` is the
/// chunk libcurl owns for the duration of the call, copied here.
private extern (C) size_t onBodyChunk(const(char)* ptr, size_t size, size_t n, void* data) @trusted nothrow
{
    auto t = cast(Transfer) data;
    t.body_ ~= cast(const(ubyte)[]) ptr[0 .. size * n];
    return size * n;
}

/// libcurl's header callback: track the Content-Type of the final response.
/// `@trusted`: as for `onBodyChunk`; the line is copied before it is kept.
private extern (C) size_t onHeaderLine(const(char)* ptr, size_t size, size_t n, void* data) @trusted nothrow
{
    import std.ascii : toLower;
    import std.string : strip;
    auto t = cast(Transfer) data;
    const line = ptr[0 .. size * n];
    enum name = "content-type:";
    if (line.length >= 5 && line[0 .. 5] == "HTTP/") t.contentType = null; // a new (final or 1xx) response
    else if (line.length >= name.length)
    {
        bool match = true;
        foreach (i, c; name)
            if (toLower(line[i]) != c) { match = false; break; }
        if (match) t.contentType = line[name.length .. $].strip.idup;
    }
    return size * n;
}

/// The I/O thread of `engineRef` (started by `HttpEngine.submit`).
void ioLoop(ThreadSafe!HttpEngine engineRef)
{
    curlGlobalInitOnce();
    auto engine = engineRef.get;
    auto multi = newMulti(engine.maxConnections);
    engine.attach(multi);
    // A dying I/O thread must not leave the engine marked running.
    scope (failure) engine.crashed();
    Transfer[size_t] active; // by easy handle address
    Submission[] waiting;
    CURL*[] spare;
    int ordinary; // active transfers that count against the limit
    scope (exit)
    {
        foreach (t; active) abandon(multi, t);
        freeAll(multi, spare);
    }
    long idleSince = monoNowMs;
    for (;;)
    {
        Submission s;
        while (engine.next(s)) waiting ~= s;
        if (engine.closing)
        {
            // `close` waits for this thread: end every request now (the
            // transfers are abandoned by the `scope (exit)` above).
            foreach (t; active) deliver(t.sub, abandonedResult(t.sub));
            foreach (w; waiting) deliver(w, closedResult(w));
            engine.closedExit(); // before `scope (exit)` frees `multi`
            return;
        }
        Submission[] later;
        foreach (w; waiting)
        {
            // Checked first: a request expires while it waits for a slot.
            const left = w.remainingMs(monoNowMs);
            if (left <= 0)
            {
                engine.counted(0);
                deliver(w, queuedTimeout(w));
                continue;
            }
            if (!w.req.longPoll && ordinary >= engine.maxConnections)
            {
                later ~= w;
                continue;
            }
            // Checked last, right before the transfer starts: a request
            // that waited for a slot past its latest send time is not sent.
            if (w.sendDeadlinePassed(monoNowMs))
            {
                engine.counted(0);
                deliver(w, sendDeadlineResult(w));
                continue;
            }
            auto t = new Transfer;
            t.sub = w;
            t.sub.req.timeoutMs = left;
            HttpResult failed;
            if (!start(multi, t, spare, failed))
            {
                engine.counted(0);
                deliver(t.sub, failed);
                continue;
            }
            active[easyKey(t.easy)] = t;
            if (!w.req.longPoll) ordinary++;
        }
        waiting = later;
        if (!active.length && !waiting.length)
        {
            if (monoNowMs - idleSince >= HttpEngine.idleExitMs)
            {
                if (engine.detach()) return;
                waiting ~= engine.pendingAfterDetach;
                continue;
            }
        }
        else idleSince = monoNowMs;
        foreach (done; step(multi, active.length ? 100 : 1_000))
        {
            auto t = active[done.key];
            active.remove(done.key);
            if (!t.sub.req.longPoll) ordinary--;
            long connects;
            auto r = finish(multi, t, done.code, spare, connects);
            engine.counted(connects);
            deliver(t.sub, r);
        }
    }
}

private void deliver(ref Submission s, HttpResult r)
{
    r.tag = s.tag;
    try s.sink.get.deliver(r);
    catch (Exception) {}
}

/// `@trusted`: the handle address only identifies the transfer; it is
/// never dereferenced through this value.
private size_t easyKey(CURL* easy) @trusted pure nothrow
{
    return cast(size_t) easy;
}

private struct Done
{
    size_t key;
    int code;
}

/// A new multi handle.
/// `@trusted`: `curl_multi_init` takes no arguments.
/// Its connection cache keeps `maxConnections` plus a few long-poll
/// connections alive: libcurl's default (four per handle currently added)
/// shrinks as transfers finish, closing pooled connections only for the
/// next burst to reopen them.
/// `@trusted`: `curl_multi_init` takes no arguments; CURLMOPT_MAXCONNECTS
/// takes a long.
private CURLM* newMulti(int maxConnections) @trusted
{
    import etc.c.curl : curl_multi_init, curl_multi_setopt, CurlMOption;
    auto m = curl_multi_init();
    if (m is null) assert(0, "curl_multi_init failed");
    curl_multi_setopt(m, CurlMOption.maxconnects, cast(c_long) (maxConnections + 8));
    return m;
}

/// Run what is ready, wait (up to `timeoutMs`, or until a wakeup) for more,
/// and return the transfers that finished.
/// `@trusted`: `multi` is this thread's live multi handle; the messages
/// libcurl returns are read before the next call into it.
private Done[] step(CURLM* multi, int timeoutMs) @trusted
{
    import etc.c.curl : CURLMsg, CurlMsg, curl_multi_info_read, curl_multi_perform;
    int running;
    curl_multi_perform(multi, &running);
    Done[] done;
    int left;
    for (CURLMsg* m = curl_multi_info_read(multi, &left); m !is null; m = curl_multi_info_read(multi, &left))
        if (m.msg == CurlMsg.done) done ~= Done(cast(size_t) m.easy_handle, m.data.result);
    if (done.length) return done;
    int fds;
    curl_multi_poll(multi, null, 0, timeoutMs, &fds);
    return null;
}

/// Set up `t` on a (reused) easy handle and add it to `multi`. On a
/// setting libcurl refuses, returns false with the result to deliver.
/// `@trusted`: every pointer handed to libcurl outlives the transfer: the
/// strings are copied by libcurl (CURLOPT string options and
/// CURLOPT_COPYPOSTFIELDS copy), blobs use CURL_BLOB_COPY, and `t` (the
/// callback data, the error buffer and the header list) stays in `active`
/// until `finish` removes the handle.
private bool start(CURLM* multi, Transfer t, ref CURL*[] spare, out HttpResult failed) @trusted
{
    import etc.c.curl : CurlOption, curl_easy_init, curl_easy_setopt, curl_multi_add_handle,
        curl_slist, curl_slist_append, curl_slist_free_all;
    import std.string : toStringz;
    import std.uni : toLower;
    const req = &t.sub.req;
    if (spare.length)
    {
        t.easy = spare[$ - 1];
        spare = spare[0 .. $ - 1];
        curl_easy_reset(t.easy);
    }
    else t.easy = curl_easy_init();
    if (t.easy is null)
    {
        failed.error = "curl_easy_init failed";
        return false;
    }
    auto e = t.easy;
    void str(CurlOption o, string v) { curl_easy_setopt(e, o, v.toStringz); }
    bool fail(string msg)
    {
        failed.error = msg;
        failed.configError = true;
        spare ~= e;
        t.easy = null;
        return false;
    }
    bool blob(int option, string pem, string setting)
    {
        if (!pem.length) return true;
        auto b = CurlBlob(pem.ptr, pem.length, 1 /* CURL_BLOB_COPY */);
        const rc = curl_easy_setopt(e, cast(CurlOption) option, &b);
        if (rc == 0) return true;
        import std.string : fromStringz;
        import etc.c.curl : curl_easy_strerror;
        return fail(setting ~ " (inline PEM) needs libcurl 7.77 or later with an"
            ~ " OpenSSL-compatible TLS backend; set " ~ setting ~ "_PATH to a file instead ("
            ~ fromStringz(curl_easy_strerror(rc)).idup ~ ")");
    }

    curl_easy_setopt(e, CurlOption.nosignal, cast(c_long) 1);
    str(CurlOption.url, req.url);
    curl_easy_setopt(e, CurlOption.errorbuffer, t.errorBuffer.ptr);
    curl_easy_setopt(e, CurlOption.writefunction, &onBodyChunk);
    curl_easy_setopt(e, CurlOption.file, cast(void*) t);
    curl_easy_setopt(e, CurlOption.headerfunction, &onHeaderLine);
    curl_easy_setopt(e, CurlOption.writeheader, cast(void*) t);
    curl_easy_setopt(e, CurlOption.timeout_ms, cast(c_long) req.timeoutMs);
    curl_easy_setopt(e, CurlOption.connecttimeout_ms, cast(c_long) req.timeoutMs);
    // No silent re-send on a reused connection (see `WireRequest.freshConnection`).
    if (req.freshConnection) curl_easy_setopt(e, CurlOption.fresh_connect, cast(c_long) 1);
    // The latest send time is checked again once the connection is set up,
    // right before the request goes out. libcurl before 7.80 lacks that
    // hook: there connection setup (DNS, TCP, TLS) is capped to the time
    // left, so it cannot run past the latest send time (fail closed).
    bool legacyCap;
    if (req.sendBeforeMonoMs != long.max)
    {
        bool hooked;
        version (unittest) { import core.atomic : atomicLoad; const skipHook = atomicLoad(forceNoPrereq); }
        else enum skipHook = false;
        if (!skipHook
            && curl_easy_setopt(e, cast(CurlOption) curlOptPrereqFunction, &onPrereq) == 0)
            hooked = curl_easy_setopt(e, cast(CurlOption) curlOptPrereqData, cast(void*) t) == 0;
        if (!hooked)
        {
            if (!skipHook)
            {
                curl_easy_setopt(e, cast(CurlOption) curlOptPrereqFunction, null);
                import core.atomic : atomicStore;
                atomicStore(prereqUnsupported, true);
            }
            legacyCap = true; // applied right before the handle is added
        }
    }

    // TLS.
    if (req.caPath.length) str(CurlOption.cainfo, req.caPath);
    // A custom CA replaces system trust: also clear libcurl's default CA
    // directory, or a server signed by an unrelated system-trusted CA would
    // still be accepted via CURLOPT_CAPATH. Backends without a CA directory
    // (e.g. rustls) answer CURLE_NOT_BUILT_IN or CURLE_UNKNOWN_OPTION:
    // nothing to clear then.
    if (req.caPath.length || req.caPem.length)
    {
        const rc = curl_easy_setopt(e, CurlOption.capath, null);
        if (rc != 0 && rc != 4 && rc != 48)
            return fail("clearing CURLOPT_CAPATH failed: error " ~ rcText(rc));
    }
    // Certificate and key are set independently: a mixed-source pair
    // (inline certificate + key file, or the reverse) is valid.
    if (req.certPath.length) str(CurlOption.sslcert, req.certPath);
    if (req.keyPath.length) str(CurlOption.sslkey, req.keyPath);
    if (req.keyPassphrase.length) str(CurlOption.keypasswd, req.keyPassphrase);
    if (req.keystorePath.length)
    {
        str(CurlOption.sslcert, req.keystorePath);
        str(CurlOption.sslcerttype, "P12");
        // The keystore password always wins, even when empty: a PKCS#12
        // with an empty password must not be opened with the unrelated
        // CAMUNDA_MTLS_KEY_PASSPHRASE (which is for the PEM key).
        str(CurlOption.keypasswd, req.keystorePassword);
    }
    if (!blob(curlOptCaInfoBlob, req.caPem, "CAMUNDA_MTLS_CA")) return false;
    if (!blob(curlOptSslCertBlob, req.certPem, "CAMUNDA_MTLS_CERT")) return false;
    if (!blob(curlOptSslKeyBlob, req.keyPem, "CAMUNDA_MTLS_KEY")) return false;

    // Method, body and headers. A request with a body is a POST with the
    // real Content-Type, its verb overridden for PUT/PATCH/DELETE; a
    // bodiless write is an empty POST (Content-Length: 0) without libcurl's
    // default form Content-Type. Content-Type and Expect defaults are only
    // added when the caller's headers do not carry the name: an explicit
    // custom header always wins (camunda/orchestration-cluster-api-dlang#5,
    // #12).
    bool customContentType, customExpect;
    foreach (h; req.headers)
    {
        const n = h[0].toLower;
        if (n == "content-type") customContentType = true;
        if (n == "expect") customExpect = true;
    }
    string[] lines;
    foreach (h; req.headers) lines ~= h[0] ~ ": " ~ h[1];
    const hasBody = req.body_.length > 0 && req.method != "GET";
    if (hasBody)
    {
        curl_easy_setopt(e, CurlOption.post, cast(c_long) 1);
        curl_easy_setopt(e, cast(CurlOption) curlOptPostFieldSizeLarge, cast(long) req.body_.length);
        curl_easy_setopt(e, cast(CurlOption) curlOptCopyPostFields, req.body_.ptr);
        if (!customContentType)
            lines ~= "Content-Type: " ~ (req.contentType.length ? req.contentType : "application/json");
        if (req.suppressExpect && !customExpect) lines ~= "Expect:";
        if (req.method != "POST") str(CurlOption.customrequest, req.method);
    }
    else switch (req.method)
    {
    case "GET":
        curl_easy_setopt(e, CurlOption.httpget, cast(c_long) 1);
        break;
    case "DELETE":
        str(CurlOption.customrequest, "DELETE");
        break;
    default: // POST, PUT, PATCH without a body
        curl_easy_setopt(e, CurlOption.post, cast(c_long) 1);
        curl_easy_setopt(e, cast(CurlOption) curlOptPostFieldSizeLarge, cast(long) 0);
        curl_easy_setopt(e, cast(CurlOption) curlOptCopyPostFields, "".ptr);
        if (!customContentType) lines ~= "Content-Type:";
        if (req.method != "POST") str(CurlOption.customrequest, req.method);
        break;
    }
    curl_slist* list;
    foreach (l; lines) list = curl_slist_append(list, l.toStringz);
    t.headers = list;
    curl_easy_setopt(e, CurlOption.httpheader, list);
    if (legacyCap)
    {
        // The clock is read here, right before the handle is added, so the
        // time spent on the settings above is not given to libcurl.
        long limit;
        auto step = applyLegacySendCap(req.sendBeforeMonoMs, req.timeoutMs, () => monoNowMs, limit);
        if (step == LegacyStart.capped)
            step = clampOutcome(curl_easy_setopt(e, CurlOption.timeout_ms, cast(c_long) limit) == 0
                && curl_easy_setopt(e, CurlOption.connecttimeout_ms, cast(c_long) limit) == 0);
        if (step == LegacyStart.reject)
        {
            failed = sendDeadlineResult(t.sub);
            curl_slist_free_all(list);
            t.headers = null;
            spare ~= e;
            t.easy = null;
            return false;
        }
        t.connectCapped = step == LegacyStart.capped;
    }
    curl_multi_add_handle(multi, e);
    return true;
}

/// libcurl's text for `rc`.
/// `@trusted`: `curl_easy_strerror` returns a static NUL-terminated string.
private string rcText(int rc) @trusted
{
    import etc.c.curl : curl_easy_strerror;
    import std.string : fromStringz;
    return fromStringz(curl_easy_strerror(rc)).idup;
}

/// Take finished `t` off `multi` and read its result; its handle goes back
/// to `spare`. `connects` is how many new connections it opened.
/// `@trusted`: `t.easy` is a live handle of this thread that `start` added
/// to `multi`; the header list is freed only after the handle is removed.
private HttpResult finish(CURLM* multi, Transfer t, int code, ref CURL*[] spare,
    out long connects) @trusted
{
    import etc.c.curl : CurlInfo, curl_easy_getinfo, curl_multi_remove_handle, curl_slist,
        curl_slist_free_all;
    import std.string : fromStringz;
    HttpResult r;
    c_long status, opened;
    curl_easy_getinfo(t.easy, CurlInfo.response_code, &status);
    curl_easy_getinfo(t.easy, CurlInfo.num_connects, &opened);
    // Capped connection setup timed out before any request byte was sent.
    // Both timeouts are capped to the latest send time, so a timeout before the transfer
    // started is the cap. Decided from libcurl's own state, not by re-reading
    // the clock: libcurl's timer and monoNowMs may disagree by a millisecond.
    if (code == 28 /* CURLE_OPERATION_TIMEDOUT */ && t.connectCapped)
    {
        double pretransfer = 0;
        curl_easy_getinfo(t.easy, CurlInfo.pretransfer_time, &pretransfer);
        if (pretransfer <= 0) t.sendDeadlineHit = true;
    }
    connects = opened;
    curl_multi_remove_handle(multi, t.easy);
    curl_slist_free_all(cast(curl_slist*) t.headers);
    t.headers = null;
    recycle(spare, t.easy);
    t.easy = null;
    if (code != 0 && t.sendDeadlineHit)
        return sendDeadlineResult(t.sub);
    if (code != 0)
    {
        const detail = fromStringz(t.errorBuffer.ptr);
        r.error = rcText(code) ~ (detail.length ? ": " ~ detail.idup : "");
        return r;
    }
    r.response.status = cast(int) status;
    r.response.contentType = t.contentType;
    r.response.bytes = t.body_.idup;
    r.response.body_ = ownText(t.body_);
    t.body_ = null;
    return r;
}

/// Keep a few handles for reuse; free the rest.
private void recycle(ref CURL*[] spare, CURL* easy) @trusted
{
    // `easy` was just removed from its multi handle; it is freed at most
    // once (here or in `freeAll`).
    import etc.c.curl : curl_easy_cleanup;
    if (spare.length < 16) spare ~= easy;
    else curl_easy_cleanup(easy);
}

/// Drop a transfer still in flight when the loop ends.
/// `@trusted`: as for `finish`.
private void abandon(CURLM* multi, Transfer t) @trusted
{
    import etc.c.curl : curl_easy_cleanup, curl_multi_remove_handle, curl_slist, curl_slist_free_all;
    if (t.easy is null) return;
    curl_multi_remove_handle(multi, t.easy);
    curl_easy_cleanup(t.easy);
    curl_slist_free_all(cast(curl_slist*) t.headers);
}

/// Free the spare handles and the multi handle (closing its connections).
/// `@trusted`: every handle in `spare` is off `multi` and freed once; the
/// engine detached `multi` before this runs, so no thread wakes it.
private void freeAll(CURLM* multi, CURL*[] spare) @trusted
{
    import etc.c.curl : curl_easy_cleanup, curl_multi_cleanup;
    foreach (e; spare) curl_easy_cleanup(e);
    curl_multi_cleanup(multi);
}

// A request whose latest send time passes during connection setup (after
// it was admitted to libcurl) is not sent: no byte reaches the server, and
// the result is `notSent`, not a network error.
unittest
{
    import core.atomic : atomicStore;
    import core.time : dur;
    import std.conv : to;
    import std.exception : collectException;
    import std.socket : InternetAddress, Socket, SocketOptionLevel, SocketOption, TcpSocket;
    import camunda.errors : SendDeadlineException;
    import camunda.http : ChanSink, HttpEngine, HttpRequest, HttpResult;
    import camunda.safeio : Chan;

    auto listener = new TcpSocket;
    scope (exit) listener.close();
    listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
    listener.listen(1);
    const port = (cast(InternetAddress) listener.localAddress).port;

    atomicStore(prereqDelayMs, 300L);
    scope (exit) atomicStore(prereqDelayMs, 0L);
    auto engine = new HttpEngine(1);
    auto results = Chan!HttpResult.make;
    HttpRequest req;
    req.method = "POST";
    req.url = "http://127.0.0.1:" ~ port.to!string ~ "/v2/jobs/1/completion";
    req.body_ = "{}";
    req.timeoutMs = 5_000;
    req.sendBeforeMonoMs = monoNowMs + 100;
    engine.submit(req, ChanSink.of(results), 7);
    HttpResult r;
    results.take(r);
    // This path needs libcurl's prereq hook (7.80+); without it the legacy
    // cap applies, which `legacySendCap`'s unittest covers deterministically.
    import core.atomic : atomicLoad;
    if (atomicLoad(prereqUnsupported)) return;
    assert(r.tag == 7 && r.notSent, r.error);
    assert(collectException!SendDeadlineException(r.get) !is null);

    // The connection was made (unless the I/O thread already saw the
    // deadline pass before starting), but nothing was written to it.
    // Bounded wait: a request rejected before connecting opens no connection.
    import std.socket : SocketSet;
    auto ready = new SocketSet;
    ready.add(listener);
    if (Socket.select(ready, null, null, dur!"msecs"(1_000)) <= 0) return;
    Socket conn = listener.accept();
    scope (exit) conn.close();
    conn.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(500));
    ubyte[64] buf;
    assert(conn.receive(buf[]) <= 0, "a request byte was sent after the latest send time");
}

// Without the prereq hook (libcurl before 7.80), connection setup is capped
// to the time left before the latest send time: a TLS handshake that never
// completes ends as `notSent`, not as a network error after the cutoff.
unittest
{
    import core.atomic : atomicStore;
    import std.conv : to;
    import std.exception : collectException;
    import std.socket : InternetAddress, TcpSocket;
    import camunda.errors : SendDeadlineException;
    import camunda.http : ChanSink, HttpEngine, HttpRequest, HttpResult;
    import camunda.safeio : Chan;

    auto listener = new TcpSocket; // accepts TCP, never answers the TLS handshake
    scope (exit) listener.close();
    listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
    listener.listen(1);
    const port = (cast(InternetAddress) listener.localAddress).port;

    atomicStore(forceNoPrereq, true);
    scope (exit) atomicStore(forceNoPrereq, false);
    auto engine = new HttpEngine(1);
    auto results = Chan!HttpResult.make;
    HttpRequest req;
    req.method = "POST";
    req.url = "https://127.0.0.1:" ~ port.to!string ~ "/v2/jobs/1/completion";
    req.body_ = "{}";
    req.timeoutMs = 5_000;
    // The outcome does not depend on elapsed time: the server never answers,
    // so no request byte can go out, and the only ways the request ends are
    // the connect cap (pretransfer never reached) or, if the I/O thread
    // starts after the cutoff, the check before the transfer starts. Both
    // are `notSent`; the 5 s overall timeout is never reached first because
    // the cap is below it. Past and future cutoffs cover both paths.
    foreach (i, offset; [200L, -1L])
    {
        req.sendBeforeMonoMs = monoNowMs + offset;
        engine.submit(req, ChanSink.of(results), cast(long) i);
        HttpResult r;
        results.take(r);
        assert(r.tag == i && r.notSent, r.error);
        assert(collectException!SendDeadlineException(r.get) !is null);
    }
}
