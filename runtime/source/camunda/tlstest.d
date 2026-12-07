/// End-to-end TLS tests: custom CA, inline PEM, mTLS and revocation against
/// a real TLS server (`openssl s_server`), with throwaway certificates made
/// by the `openssl` CLI. Test-only; needs `openssl` on PATH (CI runners and
/// Git for Windows have it). The same tests run against curl (POSIX) and
/// WinHTTP (Windows).
module camunda.tlstest;

version (unittest):

@safe:

import camunda.errors;
import camunda.http;
import camunda.safeio : Chan, spawn;

/// Throwaway PKI in a temp dir: a CA; leaves signed by it (`server` for
/// 127.0.0.1, `client`, and `offline`, a server cert whose CRL URL nothing
/// answers); and an unrelated CA.
struct Pki
{
    string dir;

    string path(string name) const { import std.path : buildPath; return buildPath(dir, name); }
    string read(string name) const { import std.file : readText; return readText(path(name)); }

    static Pki make()
    {
        import std.file : tempDir, mkdirRecurse, write;
        import std.path : buildPath;
        import std.conv : to;
        import std.process : thisProcessID;
        import std.uuid : randomUUID;

        Pki p;
        p.dir = buildPath(tempDir, "camunda-tlstest-" ~ thisProcessID.to!string ~ "-" ~ randomUUID.toString[0 .. 8]);
        mkdirRecurse(p.dir);
        foreach (ca; ["ca", "other-ca"])
            p.openssl(["req", "-x509", "-newkey", "rsa:3072", "-nodes", "-keyout", p.path(ca ~ ".key"),
                "-out", p.path(ca ~ ".pem"), "-days", "2", "-subj", "/CN=camunda test " ~ ca]);
        p.leaf("server", "subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n");
        p.leaf("client", "extendedKeyUsage=clientAuth\n");
        p.serverWithCrl("offline", "http://127.0.0.1:9/offline.crl");
        // The client key again, as encrypted PKCS#8 (passphrase "s3cret").
        p.openssl(["pkcs8", "-topk8", "-in", p.path("client.key"), "-out", p.path("client-enc.key"),
            "-v2", "aes-256-cbc", "-passout", "pass:s3cret"]);
        // The client key as PKCS#1 (OpenSSL 3 needs -traditional; LibreSSL
        // writes PKCS#1 by default and has no such flag).
        if (!p.tryOpenssl(["rsa", "-in", p.path("client.key"), "-out", p.path("client-pkcs1.key"), "-traditional"]))
            p.openssl(["rsa", "-in", p.path("client.key"), "-out", p.path("client-pkcs1.key")]);
        // An EC (P-384, CNSA 1.0) client with a SEC1 key.
        p.openssl(["ecparam", "-name", "secp384r1", "-genkey", "-noout", "-out", p.path("client-ec.key")]);
        p.openssl(["req", "-new", "-key", p.path("client-ec.key"), "-out", p.path("client-ec.csr"),
            "-subj", "/CN=camunda test ec client"]);
        p.openssl(["x509", "-req", "-in", p.path("client-ec.csr"), "-CA", p.path("ca.pem"), "-CAkey", p.path("ca.key"),
            "-CAcreateserial", "-out", p.path("client-ec.pem"), "-days", "2", "-extfile", p.path("client.ext")]);
        // And both as a PKCS#12 keystore (password "s3cret").
        p.openssl(["pkcs12", "-export", "-in", p.path("client.pem"), "-inkey", p.path("client.key"),
            "-out", p.path("client.p12"), "-passout", "pass:s3cret", "-name", "camunda test client"]);
        // The same keystore with an empty password.
        p.openssl(["pkcs12", "-export", "-in", p.path("client.pem"), "-inkey", p.path("client.key"),
            "-out", p.path("client-nopass.p12"), "-passout", "pass:", "-name", "camunda test client"]);
        return p;
    }

    /// A server cert for 127.0.0.1 whose CRL distribution point is `crlUrl`.
    void serverWithCrl(string name, string crlUrl) const
    {
        leaf(name, "subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\ncrlDistributionPoints=URI:" ~ crlUrl ~ "\n");
    }

    /// Revoke leaf `name` and write the CA's CRL (DER) to `ca.crl`.
    void revoke(string name) const
    {
        import std.file : write;
        import std.array : replace;

        // openssl config values treat `\` as an escape: use `/`.
        const d = dir.replace("\\", "/");
        write(path("index.txt"), "");
        write(path("crlnumber"), "01\n");
        write(path("ca.cnf"), "[ca]\ndefault_ca = test_ca\n[test_ca]\ndatabase = " ~ d ~ "/index.txt\n"
            ~ "crlnumber = " ~ d ~ "/crlnumber\ndefault_md = sha256\ndefault_crl_days = 2\n");
        const ca = ["-config", path("ca.cnf"), "-keyfile", path("ca.key"), "-cert", path("ca.pem")];
        openssl(["ca"] ~ ca ~ ["-revoke", path(name ~ ".pem")]);
        openssl(["ca"] ~ ca ~ ["-gencrl", "-out", path("ca.crl.pem")]);
        openssl(["crl", "-in", path("ca.crl.pem"), "-outform", "DER", "-out", path("ca.crl")]);
    }

    private void leaf(string name, string ext) const
    {
        import std.file : write;
        write(path(name ~ ".ext"), ext);
        openssl(["req", "-newkey", "rsa:3072", "-nodes", "-keyout", path(name ~ ".key"),
            "-out", path(name ~ ".csr"), "-subj", "/CN=camunda test " ~ name]);
        openssl(["x509", "-req", "-in", path(name ~ ".csr"), "-CA", path("ca.pem"),
            "-CAkey", path("ca.key"), "-CAcreateserial", "-out", path(name ~ ".pem"), "-days", "2",
            "-extfile", path(name ~ ".ext")]);
    }

    /// An all-ECDSA PKI on `curve` (`prime256v1` or `secp384r1`): CA
    /// `<curve>-ca`, server `<curve>-server` (127.0.0.1) and client
    /// `<curve>-client`, each with a SEC1 key.
    void ecChain(string curve) const
    {
        import std.file : write;
        const ca = curve ~ "-ca";
        openssl(["ecparam", "-name", curve, "-genkey", "-noout", "-out", path(ca ~ ".key")]);
        openssl(["req", "-x509", "-new", "-key", path(ca ~ ".key"), "-out", path(ca ~ ".pem"), "-days", "2",
            "-subj", "/CN=camunda test " ~ ca]);
        foreach (leafName, ext; ["server": "subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n",
                "client": "extendedKeyUsage=clientAuth\n"])
        {
            const n = curve ~ "-" ~ leafName;
            write(path(n ~ ".ext"), ext);
            openssl(["ecparam", "-name", curve, "-genkey", "-noout", "-out", path(n ~ ".key")]);
            openssl(["req", "-new", "-key", path(n ~ ".key"), "-out", path(n ~ ".csr"), "-subj", "/CN=camunda test " ~ n]);
            openssl(["x509", "-req", "-in", path(n ~ ".csr"), "-CA", path(ca ~ ".pem"), "-CAkey", path(ca ~ ".key"),
                "-CAcreateserial", "-out", path(n ~ ".pem"), "-days", "2", "-extfile", path(n ~ ".ext")]);
        }
    }

    /// A server certificate for 127.0.0.1, signed by the CA, that expired
    /// in 2020.
    void expiredServer(string name) const
    {
        import std.file : write;
        import std.array : replace;

        write(path(name ~ ".ext"), "subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n");
        openssl(["req", "-newkey", "rsa:3072", "-nodes", "-keyout", path(name ~ ".key"),
            "-out", path(name ~ ".csr"), "-subj", "/CN=camunda test " ~ name]);
        const d = dir.replace("\\", "/");
        write(path("expired-index.txt"), "");
        write(path("expired-serial"), "01\n");
        write(path("expired.cnf"), "[ca]\ndefault_ca = test_ca\n[test_ca]\ndatabase = " ~ d ~ "/expired-index.txt\n"
            ~ "serial = " ~ d ~ "/expired-serial\nnew_certs_dir = " ~ d ~ "\ndefault_md = sha256\npolicy = any\n"
            ~ "[any]\ncommonName = supplied\n");
        openssl(["ca", "-batch", "-config", path("expired.cnf"), "-keyfile", path("ca.key"), "-cert", path("ca.pem"),
            "-in", path(name ~ ".csr"), "-out", path(name ~ ".pem"), "-startdate", "20200101000000Z",
            "-enddate", "20200102000000Z", "-extfile", path(name ~ ".ext")]);
    }

    bool tryOpenssl(string[] args) const
    {
        import std.process : execute;
        return execute(["openssl"] ~ args).status == 0;
    }

    void openssl(string[] args) const
    {
        import std.process : execute;
        const r = execute(["openssl"] ~ args);
        assert(r.status == 0, "openssl " ~ args[0] ~ " failed: " ~ r.output);
    }

    void remove() const
    {
        import std.file : rmdirRecurse, exists;
        if (exists(dir)) rmdirRecurse(dir);
    }
}

/// How the test server behaves.
enum Mode
{
    www,  /// answers every request with 200 (`-www`)
    mtls, /// ditto, and requires a client cert signed by the test CA
    files, /// serves files from the PKI dir (`-WWW`), logging `FILE:<name>` to `access.log`
}

/// `openssl s_server` on a free local port, presenting leaf `cert`.
struct TlsServer
{
    import std.process : Pid;
    Pid pid;
    ushort port;

    static TlsServer start(const ref Pki pki, Mode mode, string cert = "server", string ca = "ca")
    {
        import std.process : spawnProcess, Config;
        import std.socket : TcpSocket, InternetAddress;
        import std.stdio : File;
        import std.conv : to;
        import core.thread : Thread;
        import core.time : msecs;

        TlsServer s;
        s.port = freePort();
        auto args = ["openssl", "s_server", "-accept", s.port.to!string,
            "-cert", pki.path(cert ~ ".pem"), "-key", pki.path(cert ~ ".key")];
        final switch (mode)
        {
        case Mode.www: args ~= "-www"; break;
        case Mode.mtls: args ~= ["-www", "-Verify", "1", "-CAfile", pki.path(ca ~ ".pem")]; break;
        // OpenSSL and LibreSSL both print FILE:<name> to stderr for each
        // file they serve.
        case Mode.files: args ~= "-WWW"; break;
        }
        // macOS system libcurl uses LibreSSL 3.3.6, which fails to decode a
        // TLS 1.3 CertificateRequest from current OpenSSL (`tlsv1 alert
        // decode error`). Test-server interop quirk only: pin TLS 1.2 there.
        version (OSX) if (mode == Mode.mtls) args ~= "-no_tls1_3";
        version (Windows) enum devnull = "NUL"; else enum devnull = "/dev/null";
        auto nul = File(devnull, "w");
        auto stderr = mode == Mode.files ? File(pki.path("access.log"), "w") : nul;
        s.pid = spawnProcess(args, File(devnull, "r"), nul, stderr, null, Config.none, pki.dir);
        foreach (_; 0 .. 100) // up to 10 s for the server to listen
        {
            auto c = new TcpSocket();
            scope (exit) c.close();
            try { c.connect(new InternetAddress("127.0.0.1", s.port)); return s; }
            catch (Exception) Thread.sleep(100.msecs);
        }
        s.stop();
        assert(false, "openssl s_server did not start");
    }

    string url(string host = "127.0.0.1", string path = "/") const
    {
        import std.conv : to;
        return "https://" ~ host ~ ":" ~ port.to!string ~ path;
    }

    void stop()
    {
        import std.process : kill, wait;
        // `@trusted`: kills the child this struct spawned (std.process.kill is
        // @system only because a reused pid could name another process; we
        // wait on ours below, so it cannot have been reaped and reused yet).
        () @trusted { kill(pid); }();
        wait(pid);
    }
}

private ushort freePort()
{
    import std.socket : TcpSocket, InternetAddress;
    auto probe = new TcpSocket();
    scope (exit) probe.close();
    probe.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
    return (cast(InternetAddress) probe.localAddress).port;
}

private HttpRequest get(const ref TlsServer s, string path = "/")
{
    HttpRequest r;
    r.url = s.url("127.0.0.1", path);
    r.timeoutMs = 10_000;
    return r;
}

/// The message of the NetworkException `r` fails with, or null if it succeeds.
private string failure(HttpRequest r)
{
    try { perform(r); return null; }
    catch (NetworkException e) return e.msg.length ? e.msg : "(no message)";
}

/// Plain-HTTP CRL server for the revocation test: sends its port on `port`,
/// takes the CRL file path from `crlFile`, then answers every request with
/// that file until one asks for `/stop`. Waits at most 30 s for the path:
/// when the test's PKI setup fails before `crlFile.put`, the server must
/// still answer `/stop` so the test's `join` cannot hang.
private void crlServer(Chan!int port, Chan!string crlFile)
{
    import std.socket : TcpSocket, InternetAddress;
    import std.file : read;
    import std.conv : to;
    import std.algorithm.searching : canFind;
    import core.thread : Thread;
    import core.time : MonoTime, msecs;

    auto listener = new TcpSocket();
    scope (exit) listener.close();
    listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
    listener.listen(8);
    port.put((cast(InternetAddress) listener.localAddress).port);
    string file;
    const giveUp = MonoTime.currTime + 30_000.msecs;
    for (;;)
    {
        if (crlFile.tryTake(file)) break;
        if (MonoTime.currTime >= giveUp) return;
        Thread.sleep(10.msecs);
    }
    for (;;)
    {
        auto conn = listener.accept();
        scope (exit) conn.close();
        char[4096] buf;
        string head;
        while (!head.canFind("\r\n\r\n"))
        {
            const n = conn.receive(buf[]);
            if (n <= 0) break;
            head ~= buf[0 .. n].idup;
        }
        if (head.canFind("GET /stop ")) return;
        const crl = cast(const(ubyte)[]) read(file);
        conn.send("HTTP/1.1 200 OK\r\nContent-Type: application/pkix-crl\r\nContent-Length: "
            ~ crl.length.to!string ~ "\r\nConnection: close\r\n\r\n");
        conn.send(crl);
    }
}

// camunda/orchestration-cluster-api-dlang#30 and #28: the CA, as a file or
// inline, decides trust (it replaces the system store); an unrelated CA, the
// system store and a certificate for another host all fail.
unittest
{
    import std.algorithm.searching : canFind;

    auto pki = Pki.make();
    scope (exit) pki.remove();
    auto srv = TlsServer.start(pki, Mode.www);
    scope (exit) srv.stop();

    auto byPath = get(srv);
    byPath.caPath = pki.path("ca.pem");
    assert(perform(byPath).status == 200);

    auto inline = get(srv);
    inline.caPem = pki.read("ca.pem");
    assert(perform(inline).status == 200);

    auto wrong = get(srv);
    wrong.caPem = pki.read("other-ca.pem");
    const w = failure(wrong);
    assert(w !is null, "an unrelated inline CA must not be trusted");
    version (Windows) assert(w.canFind("not signed by the CA in CAMUNDA_MTLS_CA"), w);

    auto system = get(srv);
    assert(failure(system) !is null, "the system store must not trust the test CA");

    // The certificate is for 127.0.0.1 only.
    auto otherHost = get(srv);
    otherHost.url = srv.url("localhost");
    otherHost.caPath = pki.path("ca.pem");
    const h = failure(otherHost);
    assert(h !is null, "a certificate for another host must be refused");
    version (Windows) assert(h.canFind("not issued for localhost"), h);
}

// #28 security: a server the client does not trust receives no request
// (WinHTTP checks in the send callback, before writing; curl checks in the
// handshake). The server logs each file requested; a trusted control
// request proves the log works.
unittest
{
    import std.algorithm.searching : canFind;
    import core.thread : Thread;
    import core.time : msecs;

    auto pki = Pki.make();
    scope (exit) pki.remove();
    import std.file : write;
    write(pki.path("control-arrives"), "ok");
    write(pki.path("must-not-arrive"), "secret");
    auto srv = TlsServer.start(pki, Mode.files);
    scope (exit) srv.stop();

    auto untrusted = get(srv, "/must-not-arrive");
    untrusted.caPem = pki.read("other-ca.pem");
    untrusted.headers["Authorization"] = "Bearer must-not-leak";
    assert(failure(untrusted) !is null);

    auto control = get(srv, "/control-arrives");
    control.caPem = pki.read("ca.pem");
    assert(perform(control).status == 200);

    Thread.sleep(300.msecs);
    const log = pki.read("access.log");
    assert(log.canFind("FILE:control-arrives"), "the server logged no request; log: " ~ log);
    assert(!log.canFind("must-not-arrive"), "an untrusted server received the request: " ~ log);
}

// #28 revocation soft-fail: a CRL that cannot be fetched does not fail the
// request (curl does not check CRLs at all; WinHTTP checks and tolerates
// "offline").
unittest
{
    auto pki = Pki.make();
    scope (exit) pki.remove();
    auto srv = TlsServer.start(pki, Mode.www, "offline");
    scope (exit) srv.stop();

    auto r = get(srv);
    r.caPath = pki.path("ca.pem");
    assert(perform(r).status == 200);
}

// #28 revocation on Windows: a server certificate on its CA's CRL is
// refused. (curl does not fetch CRLs, so this is WinHTTP only.)
version (Windows) unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.socket : TcpSocket, InternetAddress;

    auto port = Chan!int.make;
    auto crlFile = Chan!string.make;
    auto crl = spawn(&crlServer, port, crlFile);
    int p;
    port.take(p);
    scope (exit)
    {
        auto c = new TcpSocket(new InternetAddress("127.0.0.1", cast(ushort) p));
        c.send("GET /stop HTTP/1.1\r\n\r\n");
        c.close();
        // Unblock the server if PKI setup failed before `crlFile.put`: it
        // is still waiting for the path and would never see `/stop`.
        crlFile.close();
        crl.join();
    }

    auto pki = Pki.make();
    scope (exit) pki.remove();
    pki.serverWithCrl("revoked", "http://127.0.0.1:" ~ p.to!string ~ "/ca.crl");
    pki.revoke("revoked");
    crlFile.put(pki.path("ca.crl"));

    auto srv = TlsServer.start(pki, Mode.www, "revoked");
    scope (exit) srv.stop();
    auto r = get(srv);
    r.caPath = pki.path("ca.pem");
    const msg = failure(r);
    assert(msg !is null && msg.canFind("revoked"), msg is null ? "a revoked certificate was accepted" : msg);
}

// #30 / #28: client certificates, as files or inline, plain or encrypted
// PKCS#8, or a PKCS#12 keystore.
unittest
{
    import std.exception : collectException;

    auto pki = Pki.make();
    scope (exit) pki.remove();
    auto srv = TlsServer.start(pki, Mode.mtls);
    scope (exit) srv.stop();

    auto byPath = get(srv);
    byPath.caPath = pki.path("ca.pem");
    byPath.certPath = pki.path("client.pem");
    byPath.keyPath = pki.path("client.key");
    assert(perform(byPath).status == 200);

    auto inline = get(srv);
    inline.caPem = pki.read("ca.pem");
    inline.certPem = pki.read("client.pem");
    inline.keyPem = pki.read("client.key");
    assert(perform(inline).status == 200);

    auto encrypted = get(srv);
    encrypted.caPem = pki.read("ca.pem");
    encrypted.certPem = pki.read("client.pem");
    encrypted.keyPem = pki.read("client-enc.key");
    encrypted.keyPassphrase = "s3cret";
    assert(perform(encrypted).status == 200);

    auto wrongPass = encrypted;
    wrongPass.keyPassphrase = "wrong";
    assert(collectException(perform(wrongPass)) !is null, "a wrong passphrase must fail");

    // PKCS#1 (RSA) and SEC1 (EC) keys; Windows wraps them as PKCS#8.
    auto pkcs1 = get(srv);
    pkcs1.caPem = pki.read("ca.pem");
    pkcs1.certPem = pki.read("client.pem");
    pkcs1.keyPem = pki.read("client-pkcs1.key");
    assert(perform(pkcs1).status == 200);

    auto ec = get(srv);
    ec.caPem = pki.read("ca.pem");
    ec.certPath = pki.path("client-ec.pem");
    ec.keyPath = pki.path("client-ec.key");
    assert(perform(ec).status == 200);

    auto keystore = get(srv);
    keystore.caPath = pki.path("ca.pem");
    keystore.keystorePath = pki.path("client.p12");
    keystore.keystorePassword = "s3cret";
    assert(perform(keystore).status == 200);

    auto wrongKeystorePass = keystore;
    wrongKeystorePass.keystorePassword = "wrong";
    assert(collectException(perform(wrongKeystorePass)) !is null, "a wrong keystore password must fail");

    // A keystore with an empty password opens even when the PEM key
    // passphrase is also set: the keystore password wins, so curl is not
    // handed the unrelated PEM passphrase (review finding: the empty
    // password left the earlier keypasswd active and the open failed).
    auto emptyPass = get(srv);
    emptyPass.caPath = pki.path("ca.pem");
    emptyPass.keystorePath = pki.path("client-nopass.p12");
    emptyPass.keystorePassword = "";
    emptyPass.keyPassphrase = "s3cret";
    assert(perform(emptyPass).status == 200);

    auto none = get(srv);
    none.caPem = pki.read("ca.pem");
    assert(failure(none) !is null, "the server requires a client certificate");
}

/// One thread's first use of a client key (PEM, then PKCS#12) for the
/// concurrent mTLS test: puts "" on success, else what failed.
private void firstUseClient(ushort port, string dir, Chan!string results)
{
    import std.conv : to;
    import std.path : buildPath;

    string outcome;
    try
    {
        HttpRequest r;
        r.url = "https://127.0.0.1:" ~ port.to!string ~ "/";
        r.timeoutMs = 30_000;
        r.caPath = buildPath(dir, "ca.pem");
        auto pem = r;
        pem.certPath = buildPath(dir, "client.pem");
        pem.keyPath = buildPath(dir, "client.key");
        if (perform(pem).status != 200) outcome = "PEM key: not 200";
        auto p12 = r;
        p12.keystorePath = buildPath(dir, "client.p12");
        p12.keystorePassword = "s3cret";
        if (!outcome.length && perform(p12).status != 200) outcome = "keystore: not 200";
    }
    catch (Exception e) outcome = e.msg.length ? e.msg : "(no message)";
    results.put(outcome);
}

// #28: threads making the same client key at the same time share one
// persisted copy; none deletes it under another's handshake.
unittest
{
    import std.algorithm.searching : canFind;

    auto pki = Pki.make();
    scope (exit) pki.remove();
    auto srv = TlsServer.start(pki, Mode.mtls);
    scope (exit) srv.stop();

    enum n = 4;
    auto results = Chan!string.make;
    typeof(spawn(&firstUseClient, srv.port, pki.dir, results))[n] threads;
    foreach (ref t; threads) t = spawn(&firstUseClient, srv.port, pki.dir, results);
    string[] failures;
    foreach (i; 0 .. n)
    {
        string outcome;
        results.take(outcome);
        if (outcome.length) failures ~= outcome;
    }
    foreach (ref t; threads) t.join();
    assert(!failures.length, "concurrent first use failed: " ~ failures[0]);
}

// camunda.pem.toPkcs8 wraps a PKCS#1 key exactly as OpenSSL does.
unittest
{
    import camunda.pem : parsePem, toPkcs8;

    auto pki = Pki.make();
    scope (exit) pki.remove();
    assert(parsePem(pki.read("client-pkcs1.key"))[0].label == "RSA PRIVATE KEY");
    pki.openssl(["pkcs8", "-topk8", "-nocrypt", "-in", pki.path("client-pkcs1.key"), "-out", pki.path("client-p8.key")]);
    auto pkcs1 = parsePem(pki.read("client-pkcs1.key"))[0];
    assert(toPkcs8(pkcs1) == parsePem(pki.read("client-p8.key"))[0].der);
}

// #31: a `Transport` built from CAMUNDA_MTLS_CA/CERT/KEY forwards the inline
// PEMs to the HTTP layer; the direct `HttpRequest` tests above cannot see a
// break in that wiring. The server requires a client certificate signed by
// the test CA, so it answers 200 only when the inline CA and the inline
// client credentials all reached the TLS handshake.
unittest
{
    import camunda.transport : CamundaOptions, Transport;
    import std.json : JSONValue;

    auto pki = Pki.make();
    scope (exit) pki.remove();
    auto srv = TlsServer.start(pki, Mode.mtls);
    scope (exit) srv.stop();

    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withKey("CAMUNDA_REST_ADDRESS", srv.url)
        .withKey("CAMUNDA_MTLS_CA", pki.read("ca.pem"))
        .withKey("CAMUNDA_MTLS_CERT", pki.read("client.pem"))
        .withKey("CAMUNDA_MTLS_KEY", pki.read("client.key")));
    t.requestVoid("GET", "/topology", JSONValue.init, null);
}

// camunda/orchestration-cluster-api-dlang#122 compatibility: the default
// TLS settings (no pinned groups, curves or signature algorithms) still
// connect to a server whose whole chain is ECDSA P-256, as some Camunda 8
// clusters present, as well as to a CNSA 1.0 (P-384) one; mTLS with a
// client key on the same curve works too. P-256 is never rejected.
unittest
{
    auto pki = Pki.make();
    scope (exit) pki.remove();
    foreach (curve; ["prime256v1", "secp384r1"])
    {
        pki.ecChain(curve);
        {
            auto srv = TlsServer.start(pki, Mode.www, curve ~ "-server");
            scope (exit) srv.stop();
            auto r = get(srv);
            r.caPath = pki.path(curve ~ "-ca.pem");
            assert(perform(r).status == 200, curve ~ ": the default configuration must connect");
        }
        {
            auto srv = TlsServer.start(pki, Mode.mtls, curve ~ "-server", curve ~ "-ca");
            scope (exit) srv.stop();
            auto r = get(srv);
            r.caPem = pki.read(curve ~ "-ca.pem");
            r.certPath = pki.path(curve ~ "-client.pem");
            r.keyPath = pki.path(curve ~ "-client.key");
            assert(perform(r).status == 200, curve ~ ": mTLS with an EC client key must connect");
        }
    }
}

// camunda/orchestration-cluster-api-dlang#122: an expired server
// certificate is refused (WinHTTP ignores dates itself and relies on the
// send callback, which must reject).
unittest
{
    import std.algorithm.searching : canFind;

    auto pki = Pki.make();
    scope (exit) pki.remove();
    pki.expiredServer("expired");
    auto srv = TlsServer.start(pki, Mode.www, "expired");
    scope (exit) srv.stop();
    auto r = get(srv);
    r.caPath = pki.path("ca.pem");
    const msg = failure(r);
    assert(msg !is null, "an expired certificate was accepted");
    version (Windows) assert(msg.canFind("expired"), msg);
}

// camunda/orchestration-cluster-api-dlang#122: CAMUNDA_TLS_REVOCATION_HARD_FAIL
// (opt-in) refuses a server whose CRL cannot be fetched; WinHTTP only, as
// curl does not fetch CRLs. The soft-fail default is tested above.
version (Windows) unittest
{
    import std.algorithm.searching : canFind;

    auto pki = Pki.make();
    scope (exit) pki.remove();
    auto srv = TlsServer.start(pki, Mode.www, "offline");
    scope (exit) srv.stop();

    auto r = get(srv);
    r.caPath = pki.path("ca.pem");
    r.revocationHardFail = true;
    const msg = failure(r);
    assert(msg !is null, "hard-fail accepted a certificate whose revocation status is offline");
    assert(msg.canFind("unknown or offline"), msg);
}

// camunda/orchestration-cluster-api-dlang#122: the WinHTTP certificate check
// fails closed. A verification error (here: revocation status offline under
// hard-fail) aborts the request before any byte of it is written: the server
// never sees it, nor its credentials. A soft-fail control request to the same
// server proves the log works.
version (Windows) unittest
{
    import std.algorithm.searching : canFind;
    import core.thread : Thread;
    import core.time : msecs;
    import std.file : write;

    auto pki = Pki.make();
    scope (exit) pki.remove();
    write(pki.path("control-arrives"), "ok");
    write(pki.path("must-not-arrive"), "secret");
    auto srv = TlsServer.start(pki, Mode.files, "offline");
    scope (exit) srv.stop();

    auto refused = get(srv, "/must-not-arrive");
    refused.caPath = pki.path("ca.pem");
    refused.revocationHardFail = true;
    refused.headers["Authorization"] = "Bearer must-not-leak";
    const msg = failure(refused);
    assert(msg !is null, "a failed certificate check let the request through");
    assert(msg.canFind("unknown or offline"), msg);

    auto control = get(srv, "/control-arrives");
    control.caPath = pki.path("ca.pem");
    assert(perform(control).status == 200);

    Thread.sleep(300.msecs);
    const log = pki.read("access.log");
    assert(log.canFind("FILE:control-arrives"), "the server logged no request; log: " ~ log);
    assert(!log.canFind("must-not-arrive"), "the request was sent despite a failed certificate check: " ~ log);
}

// camunda/orchestration-cluster-api-dlang#122: a client certificate with an
// EC P-256 or RSA-2048 key logs one warning naming the key type and still
// connects; P-384 and RSA-3072 log none.
unittest
{
    import camunda.config : TlsConfig;
    import camunda.pem : pemBlocks, weakPublicKey;
    import camunda.retry : captureJobCommandLog, jobCommandLogLines;
    import camunda.transport : CamundaOptions, Transport, tlsWarnings;
    import std.algorithm.searching : canFind;
    import std.json : JSONValue;

    auto pki = Pki.make();
    scope (exit) pki.remove();
    pki.ecChain("prime256v1");
    pki.ecChain("secp384r1");
    pki.openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", pki.path("rsa2048.key"),
        "-out", pki.path("rsa2048.pem"), "-days", "2", "-subj", "/CN=camunda test rsa2048"]);
    // Fixed RSA-PSS certificates: macOS system LibreSSL cannot generate
    // RSA-PSS keys (`-newkey rsa-pss`), so the fixtures are embedded.
    enum pss2048 = `
-----BEGIN CERTIFICATE-----
MIIDhzCCAjugAwIBAgIURgXhOlRjS4jBPVi/fVNYCk4LJQ8wQQYJKoZIhvcNAQEK
MDSgDzANBglghkgBZQMEAgEFAKEcMBoGCSqGSIb3DQEBCDANBglghkgBZQMEAgEF
AKIDAgEgMB8xHTAbBgNVBAMMFGNhbXVuZGEtdGVzdC1wc3MyMDQ4MCAXDTI2MTIw
NzAwMTExMFoYDzIxMjYxMTEzMDAxMTEwWjAfMR0wGwYDVQQDDBRjYW11bmRhLXRl
c3QtcHNzMjA0ODCCASAwCwYJKoZIhvcNAQEKA4IBDwAwggEKAoIBAQClpo1tfC1v
EUnkniuM99UYpoBv6gnmMOPCuHTwyu9GUwTosYvPv1dqy6vtYfFlf4se7H87a1iw
PtuJ5Uq3i77efdcLQpMS1kIPYvkKZA61W77RL7f54+deb/oy/qwmQ1Ct40R71buu
Rc/E+atzVhWYY7v5XYg71926jar8KlZvffyY5i8e1CdsVGYDwiYmTc0D7lpJT+3W
wBj+zuYcojwEjR8Ablz4rZJpy4EA51iAYnb/OjbpPku6HNcP3ZgHqhzHo08QvQjG
vsrAtNSrB65LK6z/JeygdKKXkEvk2ptYE/0Lxj2Iwd6ip4IOV16zV2w2Muji62/p
DlePyXkjNxMDAgMBAAGjUzBRMB0GA1UdDgQWBBQiVRlbpqFoYQS/0KHPPFwegomO
PTAfBgNVHSMEGDAWgBQiVRlbpqFoYQS/0KHPPFwegomOPTAPBgNVHRMBAf8EBTAD
AQH/MEEGCSqGSIb3DQEBCjA0oA8wDQYJYIZIAWUDBAIBBQChHDAaBgkqhkiG9w0B
AQgwDQYJYIZIAWUDBAIBBQCiAwIBIAOCAQEAJ3IcTJMxhWV/JbBuIQsE7tWDLTQ9
5ovApDmXWjlfvM6n4lU4W832Me4yjdWtlFy6vBPwV/CqLTYTBan+rgSediHFCS/H
UHmndx75GP3ygrCOw3bdE0nk6DCuQLe7v0jQOvYD8TYjWKU7g+KYvkldCNWwkRgw
sqvhz1KkUAlHa4fCSXosSifhu/5jtO1uUhbCZW07caVjfeljXd+UmL75zx0dy1Dy
PDBj+1qDat7iS53yxWfHJ6LPcUvDTs36ul9yc+no/MET5sL9nITPKz3kvGX1uas0
SxDk7YLFRjnXspfGyMQTTPOJszTIVt6mYyw6EPHzauRYmUQ+plyqc7mTTw==
-----END CERTIFICATE-----
`;
    enum pss3072 = `
-----BEGIN CERTIFICATE-----
MIIEhzCCArugAwIBAgIUIzWfAAbnsYn4sjVCRrVw073CKOEwQQYJKoZIhvcNAQEK
MDSgDzANBglghkgBZQMEAgEFAKEcMBoGCSqGSIb3DQEBCDANBglghkgBZQMEAgEF
AKIDAgEgMB8xHTAbBgNVBAMMFGNhbXVuZGEtdGVzdC1wc3MzMDcyMCAXDTI2MTIw
NzAwMTExMFoYDzIxMjYxMTEzMDAxMTEwWjAfMR0wGwYDVQQDDBRjYW11bmRhLXRl
c3QtcHNzMzA3MjCCAaAwCwYJKoZIhvcNAQEKA4IBjwAwggGKAoIBgQCLUmMS2RyX
AIJRMUKGhYVqiqcgpfdKx+ID+3RIy1CQo83zUmdPsYp4dAo5TmWyuOEZ589QGf6b
0+/d/ZbHG9oNnQLsHk8oq5L6l++G5cRkWHKIFNO0HOJwgRFHZ8l6Qj1wL6d1cLNI
tcTJfGji/27bWzShu6h8t2O3/ICKpprD5NfQJK5uEQ+kYV2wJbPSLKDs3we2HvCS
P2J9OrKfupk5YHxm0HcmHGprt+v/3boJ2oPpwJzuc/KvMGDdUwgvruNEIe9pqdN1
svBcMPiRyQcmU6cjtw5jr3kY8EP5ZJo14lc9yWXwsGvoLQ49Q8GWVOR3zSG725Cr
wn2dqEHxSMiFsa9BVdekwoPouZPRKxP1i00D0XR3ne67IfTqsSeI7qvg4TaeKAja
ClMv+9eUCR4UgKNGQwyihXoImTr4i2SjV4Q5yRiQ1fq0sb212/ei1OJbc7MYwlnL
EHD01aYCJ6g0S+MzUJcej5no/uNidDgZbxAOJzCm2SboLxoemUUqcZcCAwEAAaNT
MFEwHQYDVR0OBBYEFPIj7ItAGgwF9Io4vQgeqMnTkb5HMB8GA1UdIwQYMBaAFPIj
7ItAGgwF9Io4vQgeqMnTkb5HMA8GA1UdEwEB/wQFMAMBAf8wQQYJKoZIhvcNAQEK
MDSgDzANBglghkgBZQMEAgEFAKEcMBoGCSqGSIb3DQEBCDANBglghkgBZQMEAgEF
AKIDAgEgA4IBgQBudyRgK8iHCaq7NkoYBoeOT9istbJFd5iqITxJPwabzmrDpb24
wUVEbSYJ2cND42zPkul3UjCA0muqWIJZKwm6L0SBfabDbQDyJxzaqeelt3+eLtrW
mwlHiLvTz/CPkBI9limTYB5jSU07YMM09BKjT9TydrpCVofR1iW/5Xc3tpSy+NC6
+HVhUnXg6gmVSbRVO8Ksk2vX8nlwa79bidqrv7haYN2nrkgkb6BsRGjiM5sOzrQz
ncSrMuDfmoPrPjeXkA/V/9TcEg3bLsU3rDwlhUL5rjIjNfsSCbVowaX+cBFRLpq/
J89B+uakZN4lBi7Cxg/SFzTqGU8uAKl/zesksKnrYNvCf4N7VMVe/koYDgnio87w
WUkYFVVB7lLZ3JYusAM2JVyS+2FPJww9iHGust5hwKhI/cpfVgcAWGh/9uopQ7Z6
hm1NohFjl8bJasjlv6J9MqiBB6C3EgMhUx0k/gffFWAMmZTnJ9CfW2uslk/ilW4C
CHTn5ltXOLrwDR0=
-----END CERTIFICATE-----
`;

    string weak(string pem) { return weakPublicKey(pemBlocks(pki.read(pem), "CERTIFICATE")[0]); }
    assert(weak("prime256v1-client.pem") == "EC P-256");
    assert(weak("rsa2048.pem") == "RSA-2048");
    assert(weakPublicKey(pemBlocks(pss2048, "CERTIFICATE")[0]) == "RSA-2048", "RSA-PSS keys are RSA keys");
    assert(weakPublicKey(pemBlocks(pss3072, "CERTIFICATE")[0]) is null);
    assert(weak("secp384r1-client.pem") is null);
    assert(weak("client.pem") is null, "RSA-3072 is not weak");

    TlsConfig byPath;
    byPath.certPath = pki.path("prime256v1-client.pem");
    const w = tlsWarnings(byPath);
    assert(w.length == 1 && w[0].canFind("EC P-256") && w[0].canFind("CAMUNDA_MTLS_CERT_PATH"));
    TlsConfig inline;
    inline.cert = pki.read("rsa2048.pem");
    assert(tlsWarnings(inline).length == 1 && tlsWarnings(inline)[0].canFind("RSA-2048"));
    TlsConfig strong;
    strong.cert = pki.read("secp384r1-client.pem");
    assert(tlsWarnings(strong) is null);

    // End to end: the transport warns once and still connects.
    auto srv = TlsServer.start(pki, Mode.mtls, "prime256v1-server", "prime256v1-ca");
    scope (exit) srv.stop();
    captureJobCommandLog = true;
    jobCommandLogLines = null;
    scope (exit) { captureJobCommandLog = false; jobCommandLogLines = null; }
    auto t = new Transport(CamundaOptions.create
        .withKey("CAMUNDA_AUTH_STRATEGY", "NONE")
        .withKey("CAMUNDA_REST_ADDRESS", srv.url)
        .withKey("CAMUNDA_MTLS_CA", pki.read("prime256v1-ca.pem"))
        .withKey("CAMUNDA_MTLS_CERT", pki.read("prime256v1-client.pem"))
        .withKey("CAMUNDA_MTLS_KEY", pki.read("prime256v1-client.key")));
    t.requestVoid("GET", "/topology", JSONValue.init, null);
    assert(jobCommandLogLines.length == 1 && jobCommandLogLines[0].canFind("WARN")
        && jobCommandLogLines[0].canFind("EC P-256"), jobCommandLogLines.length ? jobCommandLogLines[0] : "no warning");
}
