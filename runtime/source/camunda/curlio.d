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
import camunda.errors : SendStage;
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
// CURLOPT_SHARE, CURLOPT_OPENSOCKETFUNCTION/DATA, CURLOPT_CLOSESOCKETFUNCTION/DATA
// (7.21.7), CURLOPT_FORBID_REUSE.
private enum : int
{
    curlOptShare = 10_100,
    curlOptOpenSocketFunction = 20_163,
    curlOptOpenSocketData = 10_164,
    curlOptCloseSocketFunction = 20_208,
    curlOptCloseSocketData = 10_209,
    curlOptForbidReuse = 75,
}
// CURLSHOPT_SHARE, CURL_LOCK_DATA_CONNECT (7.57).
private enum : int { curlShOptShare = 1, curlLockDataConnect = 5 }

/// The connection cache of one transport pool (ordinary or long-poll) on
/// the I/O thread: its own libcurl share, so a socket only ever carries the
/// requests of the pool that opened it, and the sockets it holds, counted
/// by libcurl's open and close socket callbacks (not inferred from
/// per-transfer counters).
private final class PoolSockets
{
    HttpEngine engine;
    bool longPoll;
    /// The libcurl share holding this pool's connection cache (null: this
    /// libcurl cannot share connections, the multi handle's cache is used).
    void* share;
    /// Sockets open in this pool (connecting, carrying a request, or idle
    /// in the cache).
    int live;
    /// Most sockets the pool keeps: a transfer that would open one more is
    /// not cached afterwards.
    int cap;
    /// Pooled transfers of this pool on the multi handle.
    int active;
    /// Transfers that may still open a socket the cache keeps (admitted
    /// under the cap, socket not opened yet): counted against `cap` so
    /// concurrent fresh transfers cannot all pass on the same `live`.
    int pending;
    /// Origin (scheme://host:port) of the sockets open in this pool, set by
    /// the first one; `mixedOrigins` once a socket opened for another. An
    /// idle socket only counts as reusable for a request to that origin.
    string origin;
    bool mixedOrigins;

    void changed(int delta) nothrow
    {
        live += delta;
        if (live <= 0)
        {
            origin = null;
            mixedOrigins = false;
        }
        engine.socketsChanged(longPoll, delta);
    }
}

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
    /// How often the prereq callback let the request go out.
    int sends;
    /// The prereq callback stopped a second (hidden) send of a
    /// `singleSend` request: the first one went out.
    bool resendStopped;
    /// When the transfer was added to the multi handle (`monoNowMs`).
    long startedMs;
    /// The pool whose connection cache it uses (null: an unpooled request,
    /// on the multi handle's own cache).
    PoolSockets pool;
    /// It holds one of `pool.pending` until its socket opens or it ends.
    bool pendingOpen;
    /// The request's origin (`urlOrigin`), for the pool's reuse check.
    string origin;
}

/// The scheme://authority prefix of `url` (connections are only reused
/// within one origin).
private string urlOrigin(string url) nothrow @nogc
{
    size_t i = 0;
    foreach (k; 0 .. url.length)
        if (k + 3 <= url.length && url[k .. k + 3] == "://") { i = k + 3; break; }
    while (i < url.length && url[i] != '/' && url[i] != '?' && url[i] != '#') i++;
    return url[0 .. i];
}

unittest
{
    assert(urlOrigin("http://127.0.0.1:8080/v2/x?y") == "http://127.0.0.1:8080");
    assert(urlOrigin("https://h") == "https://h");
}

/// The pool's reuse key of `req`: its origin plus a digest of its TLS
/// settings. libcurl reuses a connection only for the same origin with the
/// same TLS options, so a request that differs in any of them is treated as
/// another origin. Only a SHA-256 digest of the settings is kept: key
/// material and passwords never appear in the key (nor in logs or errors).
private string reuseKey(R)(const ref R req)
{
    import std.digest.sha : SHA256;
    import std.digest : toHexString;
    const origin = urlOrigin(req.url);
    if (!origin.length) return origin;
    SHA256 h;
    h.start();
    void field(scope const(char)[] v)
    {
        ulong n = v.length;
        ubyte[8] len;
        foreach (i; 0 .. 8) len[i] = cast(ubyte)(n >> (8 * i));
        h.put(len[]);
        h.put(cast(const(ubyte)[]) v);
    }
    foreach (v; [req.caPath, req.caPem, req.certPath, req.certPem, req.keyPath,
            req.keyPem, req.keyPassphrase, req.keystorePath, req.keystorePassword])
        field(v);
    field(req.revocationHardFail ? "1" : "0");
    auto d = h.finish();
    return origin ~ "#" ~ toHexString(d).idup;
}

unittest
{
    HttpRequest x, y;
    x.url = y.url = "https://h:1/v2/a";
    x.caPath = "/ca-x.pem";
    y.caPath = "/ca-y.pem";
    assert(reuseKey(x) == reuseKey(x));
    assert(reuseKey(x) != reuseKey(y));
    // Field boundaries count: moving bytes between fields changes the key.
    HttpRequest a, b;
    a.url = b.url = x.url;
    a.certPath = "ab"; b.certPath = "a"; b.keyPath = "b";
    assert(reuseKey(a) != reuseKey(b));
    // The key never carries secret material.
    HttpRequest k;
    k.url = x.url;
    k.keyPem = "SECRET-KEY";
    k.keystorePassword = "SECRET-PW";
    import std.algorithm.searching : canFind;
    assert(!reuseKey(k).canFind("SECRET"));
}

/// Give back `t`'s pending-open reservation, if it holds one.
private void dropPending(Transfer t) nothrow @nogc
{
    if (t.pendingOpen && t.pool !is null)
    {
        t.pendingOpen = false;
        t.pool.pending--;
    }
}

/// Whether a transfer that may open a socket must not cache it: the
/// sockets open plus those other transfers may still open reach `cap`.
/// Otherwise it reserves one of those (`pending`). `start` acts on the
/// answer for a fresh connection; `openOverCap` enforces the cap for every
/// socket libcurl really opens.
private bool mustForbidReuse(PoolSockets pool, Transfer t, bool fresh) nothrow @nogc
{
    // An idle socket is only reusable for a request to the same origin; with
    // sockets to several origins the idle one may be for another (fail closed).
    if (!fresh && pool.live - pool.active > 0 && !pool.mixedOrigins
        && pool.origin.length && pool.origin == t.origin)
        return false;
    if (pool.live + pool.pending >= pool.cap) return true;
    pool.pending++;
    t.pendingOpen = true;
    return false;
}

unittest
{
    // Cap 2, one warm socket: of two concurrent fresh transfers only the
    // first may keep its socket.
    auto pool = new PoolSockets;
    pool.cap = 2;
    pool.live = 1;
    auto a = new Transfer, b = new Transfer;
    a.pool = b.pool = pool;
    assert(!mustForbidReuse(pool, a, true));
    pool.active++;
    assert(mustForbidReuse(pool, b, true));
    // Its socket opened: the reservation becomes a live socket.
    dropPending(a);
    pool.live++;
    assert(pool.pending == 0 && pool.live == 2);
    // No idle socket and the cap reached: forbidden.
    auto c = new Transfer;
    c.pool = pool;
    pool.active = 2;
    assert(mustForbidReuse(pool, c, false));
}

unittest
{
    // Cap 1, one idle socket to origin A: a non-fresh request to origin B
    // cannot reuse it, so it must not cache the socket it opens.
    auto pool = new PoolSockets;
    pool.cap = 1;
    pool.live = 1;
    pool.origin = "http://127.0.0.1:1";
    auto a = new Transfer, b = new Transfer;
    a.pool = b.pool = pool;
    a.origin = "http://127.0.0.1:1";
    b.origin = "http://127.0.0.1:2";
    assert(!mustForbidReuse(pool, a, false)); // same origin: reuse
    assert(mustForbidReuse(pool, b, false));  // other origin: cap reached
    // Sockets to several origins: no idle socket is assumed reusable.
    pool.mixedOrigins = true;
    assert(mustForbidReuse(pool, a, false));
}

unittest
{
    // Cap 1, one idle socket to origin A with TLS config X: a non-fresh
    // request to A with TLS config Y cannot reuse it (libcurl will not), so
    // it must not cache its socket; with config X it reuses the idle one.
    HttpRequest rx, ry;
    rx.url = ry.url = "https://127.0.0.1:1/v2/topology";
    rx.caPath = "/x/ca.pem";
    ry.caPath = "/y/ca.pem";
    ry.certPem = "cert";
    auto pool = new PoolSockets;
    pool.cap = 1;
    pool.live = 1;
    pool.origin = reuseKey(rx);
    auto x = new Transfer, y = new Transfer;
    x.pool = y.pool = pool;
    x.origin = reuseKey(rx);
    y.origin = reuseKey(ry);
    assert(mustForbidReuse(pool, y, false));  // other TLS config: forbidden
    assert(!mustForbidReuse(pool, x, false)); // same TLS config: reuse
}

/// Whether a socket opened now must not stay in the pool's cache: the
/// pool already holds `cap` sockets. Decided when libcurl really opens one
/// (the I/O thread opens them one at a time, so `live` is exact), not when
/// the transfer starts: a transfer may expect an idle socket and still get
/// a new one, or expect none and find one (forbidding reuse then would
/// close a good cached socket).
private bool openOverCap(PoolSockets pool) nothrow @nogc
{
    return pool.live >= pool.cap;
}

unittest
{
    // Cap 1: the first socket stays cached; one more opened while it is
    // open (whatever the transfer expected) is closed after its transfer.
    auto pool = new PoolSockets;
    pool.cap = 1;
    assert(!openOverCap(pool));
    pool.live = 1;
    assert(openOverCap(pool));
    pool.cap = 2;
    assert(!openOverCap(pool));
}

/// `struct curl_sockaddr`: the address libcurl wants a socket for.
private struct CurlSockAddr
{
    int family;
    int socktype;
    int protocol;
    uint addrlen;
}

/// libcurl's open-socket callback for pooled transfers: opens the socket
/// libcurl asked for and counts it in the transfer's pool.
/// `@trusted`: `data` is the `Transfer` registered with
/// CURLOPT_OPENSOCKETDATA, alive in `active` while libcurl dials for it;
/// `address` is libcurl's, read for its three plain integer fields.
/// CURLOPT_FORBID_REUSE takes a long and is read when the transfer is done
/// with its connection, so setting it on `t.easy` (the handle dialling) here
/// still applies to the socket being opened.
private extern (C) int onOpenSocket(void* data, int purpose, CurlSockAddr* address) @trusted nothrow
{
    import core.sys.posix.sys.socket : socket;
    import etc.c.curl : CurlOption, curl_easy_setopt;
    auto t = cast(Transfer) data;
    const fd = socket(address.family, address.socktype, address.protocol);
    if (fd >= 0 && t.pool !is null)
    {
        // At the cap, the socket must not stay in the cache.
        if (openOverCap(t.pool))
            try curl_easy_setopt(t.easy, cast(CurlOption) curlOptForbidReuse, cast(c_long) 1); catch (Exception) {}
        dropPending(t);
        t.pool.changed(1);
        if (!t.pool.origin.length) t.pool.origin = t.origin;
        else if (t.pool.origin != t.origin) t.pool.mixedOrigins = true;
    }
    return fd; // -1 is CURL_SOCKET_BAD: libcurl reports the failure
}

/// libcurl's close-socket callback for sockets `onOpenSocket` opened.
/// `@trusted`: `data` is the `PoolSockets` registered with
/// CURLOPT_CLOSESOCKETDATA; the I/O thread keeps it alive until its share
/// (and so every connection that names it) is cleaned up.
private extern (C) int onCloseSocket(void* data, int fd) @trusted nothrow
{
    import core.sys.posix.unistd : close;
    auto p = cast(PoolSockets) data;
    p.changed(-1);
    return close(fd);
}

version (unittest) private shared long prereqDelayMs; // test hook: slow connection setup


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
    if (t.sub.req.singleSend && t.sends > 0)
    {
        // libcurl is re-sending on a new connection after the reused one
        // closed without an answer: not counted by any retry loop (#176).
        t.resendStopped = true;
        return 1; // CURL_PREREQFUNC_ABORT
    }
    bool late = true; // fail closed: a clock that can't be read means "too late"
    try late = t.sub.sendDeadlinePassed(monoNowMs);
    catch (Exception) {}
    if (!late)
    {
        t.sends++;
        return 0; // CURL_PREREQFUNC_OK
    }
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
    import camunda.http : engineThreadOf;
    engineThreadOf = engine;
    void*[3] shares;
    auto multi = newMulti(engine.maxConnections + engine.longPollConnections, shares);
    engine.attach(multi);
    // One connection cache per pool (#223): created after `multi`, freed
    // before it (`scope (exit)` runs in reverse).
    // Job activations and awaited creations are admitted by two pools, so
    // each has its own cache: a pool's socket count never includes the
    // other's sockets (#225).
    auto pools = [newPoolSockets(engine, false, shares[0]), newPoolSockets(engine, true, shares[1]),
        newPoolSockets(engine, true, shares[2])];
    // A dying I/O thread must not leave the engine marked running.
    scope (failure) engine.crashed();
    Transfer[size_t] active; // by easy handle address
    Submission[] waiting;
    CURL*[] spare;
    int ordinary; // active transfers that count against the limit
    scope (exit)
    {
        foreach (t; active) abandon(multi, t);
        freeAll(multi, spare, pools);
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
            if (w.req.pooled) t.pool = pools[poolIndex(w.req)];
            t.origin = reuseKey(w.req);
            HttpResult failed;
            if (!start(multi, t, spare, failed))
            {
                dropPending(t);
                engine.counted(0);
                deliver(t.sub, failed);
                continue;
            }
            t.startedMs = monoNowMs;
            active[easyKey(t.easy)] = t;
            if (!w.req.longPoll) ordinary++;
            if (t.pool !is null) t.pool.active++;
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
            if (t.pool !is null) t.pool.active--;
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

/// A new multi handle, and in `shares` one libcurl share of connections
/// per transport pool (ordinary, job activation, awaited creation).
/// `@trusted`: `curl_multi_init` takes no arguments.
/// Its connection cache keeps `maxConnections` (ordinary and long-poll
/// connections together) alive: libcurl's default (four per handle currently added)
/// shrinks as transfers finish, closing pooled connections only for the
/// next burst to reopen them.
/// `@trusted`: `curl_multi_init` takes no arguments; CURLMOPT_MAXCONNECTS
/// takes a long; `curl_share_setopt` takes an option and one int.
/// Each share is cleaned up once, by `freeAll` (or here on failure).
private CURLM* newMulti(int maxConnections, out void*[3] shares) @trusted
{
    import etc.c.curl : curl_multi_init, curl_multi_setopt, CurlMOption, curl_share_cleanup,
        curl_share_init, curl_share_setopt, CurlShOption;
    auto m = curl_multi_init();
    if (m is null) assert(0, "curl_multi_init failed");
    curl_multi_setopt(m, CurlMOption.maxconnects, cast(c_long) maxConnections);
    // One share of connections per pool (null when this libcurl cannot
    // share them); `freeAll` cleans each up once.
    foreach (ref sh; shares)
    {
        sh = curl_share_init();
        if (sh !is null && curl_share_setopt(sh, cast(CurlShOption) curlShOptShare, curlLockDataConnect) != 0)
        {
            curl_share_cleanup(sh);
            sh = null;
        }
    }
    return m;
}

/// Which pool cache a pooled request uses: 0 ordinary, 1 job activation,
/// 2 awaited creation (the other long polls), as the transport admits them.
private size_t poolIndex(const ref WireRequest req) pure nothrow @nogc
{
    if (!req.longPoll) return 0;
    return isActivationUrl(req.url) ? 1 : 2;
}

unittest
{
    WireRequest r;
    r.url = "http://localhost:8080/v2/jobs/activation";
    assert(poolIndex(r) == 0);
    r.longPoll = true;
    assert(poolIndex(r) == 1);
    r.url = "http://localhost:8080/v2/process-instances";
    assert(poolIndex(r) == 2, "an awaited creation shares the activation cache");
}

/// The connection cache of `engine`'s ordinary or long-poll pool: a libcurl
/// share of connections. On a libcurl that cannot share connections the
/// share is null and the pool's transfers use the multi handle's cache.
private PoolSockets newPoolSockets(HttpEngine engine, bool longPoll, void* share)
{
    auto p = new PoolSockets;
    p.engine = engine;
    p.longPoll = longPoll;
    p.cap = engine.pooledSocketCap(longPoll);
    p.share = share;
    return p;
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
        curl_slist, curl_slist_append;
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
    bool fresh = req.freshConnection;
    if (fresh) curl_easy_setopt(e, CurlOption.fresh_connect, cast(c_long) 1);
    // The latest send time is checked again once the connection is set up,
    // right before the request goes out. libcurl before 7.80 lacks that
    // hook, and no relative timeout is an absolute pre-send guard there, so
    // a bounded request is not sent at all (fail closed): the job-command
    // retry ends as `notSent`. A best-effort bound (a first send) was checked
    // when the transfer started and settles for that there.
    import camunda.http : sendDeadlineEnforceable;
    if (req.sendBeforeMonoMs != long.max && (!req.sendBeforeBestEffort || sendDeadlineEnforceable()))
    {
        bool hooked;
        import camunda.http : currentSendHookMode, SendHookMode;
        const mode = currentSendHookMode();
        const skipHook = mode == SendHookMode.missing;
        if (!skipHook
            && curl_easy_setopt(e, cast(CurlOption) curlOptPrereqFunction, &onPrereq) == 0)
            hooked = curl_easy_setopt(e, cast(CurlOption) curlOptPrereqData, cast(void*) t) == 0;
        if (!hooked && mode == SendHookMode.emulated)
        {
            // Test-only emulation: the start-time check above already ran.
            if (!skipHook) curl_easy_setopt(e, cast(CurlOption) curlOptPrereqFunction, null);
        }
        else if (!hooked)
        {
            if (!skipHook) curl_easy_setopt(e, cast(CurlOption) curlOptPrereqFunction, null);
            failed = sendHookMissingResult(t.sub);
            spare ~= e;
            t.easy = null;
            return false;
        }
    }
    else if (req.singleSend)
    {
        // At most one send (see `WireRequest.singleSend`). A fresh
        // connection alone does not rule out a hidden re-send: libcurl also
        // re-sends a POST on a new HTTP/2 connection after REFUSED_STREAM or
        // HTTP_1_1_REQUIRED. So the prereq hook is installed whatever the
        // connection policy; without it (libcurl before 7.80) the request
        // goes over a new HTTP/1.1 connection, where libcurl has no re-send
        // path at all.
        import camunda.http : currentSendHookMode, SendHookMode;
        bool hooked;
        if (currentSendHookMode() != SendHookMode.missing
            && curl_easy_setopt(e, cast(CurlOption) curlOptPrereqFunction, &onPrereq) == 0)
            hooked = curl_easy_setopt(e, cast(CurlOption) curlOptPrereqData, cast(void*) t) == 0;
        if (!hooked)
        {
            curl_easy_setopt(e, cast(CurlOption) curlOptPrereqFunction, null);
            curl_easy_setopt(e, CurlOption.fresh_connect, cast(c_long) 1);
            fresh = true;
            if (curl_easy_setopt(e, CurlOption.http_version,
                    cast(c_long) 2 /* CURL_HTTP_VERSION_1_1 */) != 0)
                return fail("single-send request: cannot force HTTP/1.1 on a libcurl"
                    ~ " without the pre-send hook (7.80 or later is needed)");
        }
    }

    // The transport pool counts one stream per connection: keep every
    // pooled request on HTTP/1.1 so HTTP/2 never multiplexes two calls on
    // one socket behind the kernel's back. libcurl does not reuse an HTTP/2
    // connection for an HTTP/1.1 request, so unpooled HTTP/2 traffic keeps
    // its own connections.
    if (req.pooled && curl_easy_setopt(e, CurlOption.http_version, cast(c_long) 2 /* CURL_HTTP_VERSION_1_1 */) != 0)
        return fail("cannot force HTTP/1.1 on this libcurl");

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

    // Connection cache (#223). A recycled handle keeps the share it was
    // last given, so it is set (or cleared) on every transfer.
    auto pool = t.pool;
    curl_easy_setopt(e, cast(CurlOption) curlOptShare, pool is null ? null : pool.share);
    if (pool !is null)
    {
        curl_easy_setopt(e, cast(CurlOption) curlOptOpenSocketFunction, &onOpenSocket);
        curl_easy_setopt(e, cast(CurlOption) curlOptOpenSocketData, cast(void*) t);
        curl_easy_setopt(e, cast(CurlOption) curlOptCloseSocketFunction, &onCloseSocket);
        curl_easy_setopt(e, cast(CurlOption) curlOptCloseSocketData, cast(void*) pool);
        // The pool keeps at most `cap` sockets. A transfer that opens one
        // more (a fresh connection, or none idle) when the pool is full
        // closes it afterwards instead of leaving it in the cache.
        // Only a fresh connection certainly opens a socket: forbid its reuse
        // now. Any other transfer may still find an idle socket (forbidding
        // reuse then would close a good cached one): `onOpenSocket` forbids
        // it only if it does open one past the cap.
        if (mustForbidReuse(pool, t, fresh) && fresh)
            curl_easy_setopt(e, cast(CurlOption) curlOptForbidReuse, cast(c_long) 1);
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
/// to `multi`; the header list is freed only after the handle is removed;
/// each `curl_easy_getinfo` writes one value of the type its info names
/// (CURLINFO_ACTIVESOCKET: one `curl_socket_t`) to the address given.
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
    // Read before the handle is recycled: used for the stage of a failure.
    double pretransfer = 0;
    c_long requestSize = 0;
    curl_easy_getinfo(t.easy, CurlInfo.pretransfer_time, &pretransfer);
    curl_easy_getinfo(t.easy, CurlInfo.request_size, &requestSize);
    // Whether a TLS handshake completed (0: none, or a plain connection).
    double appConnect = 0;
    curl_easy_getinfo(t.easy, CurlInfo.appconnect_time, &appConnect);
    // Transfer start until the last byte arrived (#199: `serverMs`). Read
    // here, not on delivery: `step` may return several transfers at once,
    // and copying an earlier one's body must not count toward this one.
    double total = 0;
    curl_easy_getinfo(t.easy, CurlInfo.total_time, &total);
    // Whether the connection this transfer used is still in the cache:
    // libcurl drops it on `Connection: close` or a failed socket.
    // libcurl before 7.45 has no CURLINFO_ACTIVESOCKET: -1, unknown.
    int gone = -1;
    {
        version (Windows) alias Sock = size_t; // SOCKET
        else alias Sock = int;
        enum activeSocket = cast(CurlInfo) (0x500000 + 44); // CURLINFO_SOCKET + 44
        Sock sock = cast(Sock) -1;
        if (curl_easy_getinfo(t.easy, activeSocket, &sock) == 0) gone = sock == cast(Sock) -1 ? 1 : 0;
    }
    // No connection was ever acquired (a refused or failed dial, a DNS
    // failure): no socket of the pool closed, whatever ACTIVESOCKET says
    // (#223).
    if (gone == 1 && opened == 0 && sendStageOf(pretransfer, requestSize, code) == SendStage.notSent) gone = 0;
    connects = opened;
    dropPending(t);
    curl_multi_remove_handle(multi, t.easy);
    // The pool's sockets once this transfer is done with its connection
    // (cached, or closed on `Connection: close` or FORBID_REUSE).
    const sockets = t.pool is null || t.pool.share is null ? -1L : t.pool.live;
    const seq = t.pool is null ? 0L : t.pool.engine.nextSocketSeq();
    r.poolSockets = sockets;
    r.socketSeq = seq;
    curl_slist_free_all(cast(curl_slist*) t.headers);
    t.headers = null;
    recycle(spare, t.easy);
    t.easy = null;
    r.connectionsOpened = opened;
    r.connectionGone = gone;
    if (code != 0 && t.sendDeadlineHit)
    {
        auto d = sendDeadlineResult(t.sub);
        d.connectionsOpened = opened;
        d.connectionGone = gone;
        d.poolSockets = sockets;
        d.socketSeq = seq;
        return d;
    }
    if (code != 0 && t.resendStopped)
    {
        // The request went out once; the connection closed before any answer.
        r.error = "connection closed after the request was sent, before any response";
        r.stage = SendStage.sent;
        return r;
    }
    if (code != 0)
    {
        const detail = fromStringz(t.errorBuffer.ptr);
        r.error = rcText(code) ~ (detail.length ? ": " ~ detail.idup : "");
        // Stage (#168): no pretransfer and no request byte means the failure
        // (a timeout included) hit during DNS, connect or TLS: not sent.
        r.stage = sendStageOf(pretransfer, requestSize, code, opened > 0
            && appConnect <= 0 && isHttps(t.sub.req.url));
        return r;
    }
    r.response.status = cast(int) status;
    r.response.connects = opened;
    // Both from libcurl's own timings of this transfer, on the same start:
    // pretransfer is when the request is about to go out (after DNS,
    // connect and TLS, or at once on a reused connection), total when the
    // response was complete.
    const now = monoNowMs;
    const respondedAt = t.startedMs + cast(long) (total * 1000);
    r.response.respondedAtMs = total > 0 && respondedAt < now ? respondedAt : now;
    const sentAt = t.startedMs + cast(long) (pretransfer * 1000);
    r.response.sentAtMs = sentAt < r.response.respondedAtMs ? sentAt : r.response.respondedAtMs;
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
    dropPending(t);
    if (t.easy is null) return;
    curl_multi_remove_handle(multi, t.easy);
    curl_easy_cleanup(t.easy);
    curl_slist_free_all(cast(curl_slist*) t.headers);
}

/// Free the spare handles, the pools' shares and the multi handle (closing
/// their connections).
/// `@trusted`: every handle in `spare` is off `multi` and freed once, so no
/// easy handle uses a share when it is cleaned up; the engine detached
/// `multi` before this runs, so no thread wakes it.
private void freeAll(CURLM* multi, CURL*[] spare, PoolSockets[] pools) @trusted
{
    import etc.c.curl : curl_easy_cleanup, curl_multi_cleanup, curl_share_cleanup;
    foreach (e; spare) curl_easy_cleanup(e);
    foreach (p; pools)
        if (p.share !is null)
        {
            curl_share_cleanup(p.share);
            p.share = null;
        }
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
    // With the prereq hook the callback stops it; without it (libcurl
    // before 7.80) the bounded request is never started. Both are `notSent`.
    assert(r.tag == 7 && r.notSent, r.error);
    assert(collectException!SendDeadlineException(r.get) !is null);

    // The connection was made (unless the I/O thread already saw the
    // deadline pass before starting), but nothing was written to it.
    // Bounded wait: a request rejected before connecting opens no connection.
    import std.socket : SocketSet;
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
    Socket conn = listener.accept();
    scope (exit) conn.close();
    conn.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(500));
    ubyte[64] buf;
    assert(conn.receive(buf[]) <= 0, "a request byte was sent after the latest send time");
}

// Without the prereq hook (libcurl before 7.80) a request with a latest send
// time is never started, whatever time is left: no request byte goes out
// and it ends as `notSent`.
unittest
{
    import core.atomic : atomicStore;
    import std.conv : to;
    import std.exception : collectException;
    import std.socket : InternetAddress, TcpSocket;
    import camunda.errors : SendDeadlineException;
    import camunda.http : ChanSink, HttpEngine, HttpRequest, HttpResult, sendDeadlineEnforceable,
        sendHookMissingError, sendHookMode, SendHookMode;
    import camunda.safeio : Chan;

    auto listener = new TcpSocket; // accepts TCP, never answers the TLS handshake
    scope (exit) listener.close();
    listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
    listener.listen(1);
    const port = (cast(InternetAddress) listener.localAddress).port;

    atomicStore(sendHookMode, cast(int) SendHookMode.missing);
    scope (exit) atomicStore(sendHookMode, cast(int) SendHookMode.detect);
    auto engine = new HttpEngine(1);
    auto results = Chan!HttpResult.make;
    HttpRequest req;
    req.method = "POST";
    req.url = "https://127.0.0.1:" ~ port.to!string ~ "/v2/jobs/1/completion";
    req.body_ = "{}";
    req.timeoutMs = 5_000;
    foreach (i, offset; [60_000L, 200L, -1L])
    {
        req.sendBeforeMonoMs = monoNowMs + offset;
        engine.submit(req, ChanSink.of(results), cast(long) i);
        HttpResult r;
        results.take(r);
        assert(r.tag == i && r.notSent, r.error);
        // The reason names the missing hook, not a passed send time.
        // (Already past when the I/O thread starts it: that reason wins.)
        assert(offset < 0 || r.error == sendHookMissingError, r.error);
        assert(collectException!SendDeadlineException(r.get) !is null);
    }
    assert(!sendDeadlineEnforceable());
}

/// The stage of a failed libcurl transfer (#168): before `pretransfer`
/// (DNS, connect, TLS) and with no request byte written, it was not sent;
/// otherwise the request may have reached the server.
/// Newer libcurl (8.x) also reports a pretransfer time for a transfer
/// that failed before it: so with no request byte written, a failed
/// resolve or connect (`code` 5, 6, 7) or a TLS handshake that never
/// completed on the transfer's new connection (`tlsUnfinished`) is not
/// sent either, whatever the pretransfer time says.
SendStage sendStageOf(double pretransferSeconds, long requestSize, int code = 0,
    bool tlsUnfinished = false) pure nothrow @nogc
{
    if (requestSize > 0) return SendStage.sent;
    if (code == 5 || code == 6 || code == 7 || tlsUnfinished) return SendStage.notSent;
    return pretransferSeconds > 0 ? SendStage.sent : SendStage.notSent;
}

private bool isHttps(string url) pure nothrow @nogc
{
    return url.length >= 8 && (url[0 .. 8] == "https://" || url[0 .. 8] == "HTTPS://");
}

unittest
{
    // libcurl 8.x: a refused dial or an unfinished TLS handshake reports a
    // pretransfer time, but nothing was sent.
    assert(sendStageOf(0.0002, 0, 7) == SendStage.notSent);
    assert(sendStageOf(0.3, 0, 28, true) == SendStage.notSent);
    assert(sendStageOf(0.3, 0, 28, false) == SendStage.sent);
    assert(sendStageOf(0.3, 61, 28, true) == SendStage.sent);
    assert(isHttps("https://h") && !isHttps("http://h"));
}

unittest
{
    assert(sendStageOf(0, 0) == SendStage.notSent);
    assert(sendStageOf(0.001, 0) == SendStage.sent);
    assert(sendStageOf(0, 120) == SendStage.sent);
}
