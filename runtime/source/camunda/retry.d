/// Transient-error retry with exponential backoff and full jitter.
///
/// Initiating operations that fail with a retryable signal (HTTP 429/502/503/504,
/// or a network-level error) are retried up to `RetryConfig.maxAttempts` with
/// exponentially increasing, fully-jittered delays.
module camunda.retry;

@safe:

import camunda.clock : Clock;
import camunda.config : JobCommandRetryConfig, LogLevel, RetryConfig, UnfencedJobCommandRetry;
import camunda.contract : CallClass, RetryAction, RetryCommand, initiationStep, isBackpressureStatus,
    isOutcomeUnknownStatus, isRetryableStatus, kernelOutcomeUnknown = isJobCommandOutcomeUnknown, maxDelayMsLimit,
    contractMaxAttempts = maxAttempts, retryDelayMs, step;
import camunda.errors;
import camunda.safeio : unitRandom;

/// Whether an error should trigger a retry. The status set is the kernel's;
/// a network error is status 0 (never a definite answer).
bool isRetryable(Exception err)
{
    if (cast(NetworkException) err) return isRetryableStatus(0);
    if (auto api = cast(ApiException) err) return isRetryableStatus(api.status);
    return false;
}

/// Whether a `NetworkException` message says the request was never sent:
/// the connection could not be opened (DNS, refused, TLS handshake) or the
/// request timed out while queued for a connection. A read timeout or a
/// reset after sending is not one of these: the server may have applied it.
bool isNotSentNetworkError(string msg) pure
{
    import std.algorithm.searching : canFind;
    import std.uni : toLower;
    static immutable markers = [
        // libcurl (curl_easy_strerror texts)
        "couldn't resolve host", "couldn't resolve proxy", "couldn't connect",
        "ssl connect error", "ssl peer certificate", "ssl certificate problem",
        "problem with the local ssl certificate", "problem with the ssl ca cert",
        // queued in the engine, never handed to a connection
        "queued for a connection",
        // WinHTTP (winHttpErrorName texts) and the TLS check
        "host name not resolved", "could not connect", "timed out before sending to",
        "network error: tls: ", "tls failure",
    ];
    import std.algorithm.searching : startsWith;
    const m = msg.toLower;
    // WinHTTP failures raised after WinHttpSendRequest returned: the request
    // may have reached the server whatever the error code says.
    static immutable postSend = ["no response from", "no status line from", "cannot read the response from"];
    // NetworkException prefixes "network error: ", possibly more than once
    // when re-wrapped; strip those before the stage check.
    string stage = m;
    while (stage.startsWith("network error: ")) stage = stage["network error: ".length .. $];
    foreach (prefix; postSend)
        if (stage.startsWith(prefix)) return false;
    foreach (marker; markers)
        if (m.canFind(marker)) return true;
    return false;
}

/// Whether `net` failed before the request was sent: the stage the
/// transport reported (#168: a connect or TLS timeout is not sent, a
/// response timeout is), else the message (`isNotSentNetworkError`).
bool isNotSent(const NetworkException net) pure nothrow
{
    final switch (net.stage)
    {
    case SendStage.notSent: return true;
    case SendStage.sent: return false;
    case SendStage.unknown:
        try return isNotSentNetworkError(net.msg);
        catch (Exception) return false;
    }
}

/// Retry rule for job commands (complete / fail / throw error). They are
/// not idempotent: retry only when the server says the command was not
/// applied (429, 503) or the request was never sent. Never on 504, 502,
/// 500, a read timeout or a reset after sending: the outcome is unknown,
/// and a retry of an applied command gets 404.
bool isJobCommandRetryable(Exception err)
{
    if (auto net = cast(NetworkException) err) return isNotSent(net);
    if (auto api = cast(ApiException) err) return api.status == 429 || api.status == 503;
    return false;
}

/// Whether a failed job command may have been applied anyway (the cases
/// `isJobCommandRetryable` refuses that are not plain rejections).
bool isUnknownOutcome(Exception err)
{
    if (cast(RequestAbandonedException) err) return true;
    if (isJobCommandRetryable(err)) return false;
    if (cast(NetworkException) err) return true;
    if (auto api = cast(ApiException) err) return api.status >= 500 || api.status == 408;
    return false;
}

/// A job command: what `completeJob` / `failJob` / `throwJobError` send.
enum JobCommandKind { complete, fail, throwError }

/// The retry rule for a failed job command attempt
/// (camunda/orchestration-cluster-api-dlang#84). The decision is `step`;
/// this maps the exception onto the status and sent-bit the kernel takes,
/// and turns the lease clock into `withinCutoff`.
///
/// - not applied (429, 503, never sent): always retried;
/// - unknown outcome (504, timeout, reset after sending, 408): retried for
///   `completeJob` and for any command fenced by a job lease token. An
///   unfenced `failJob` / `throwError` is retried only with
///   `UnfencedJobCommandRetry.withinLease`, and only when the retry is
///   sent before `leaseDeadlineMs - cfg.leaseMarginMs` (`long.max`: the
///   deadline is not known, so no retry);
/// - anything else (4xx, a closed client): not retried.
///
/// `retryAtMs` and `leaseDeadlineMs` are on the same (monotonic) clock.
/// The attempt bound is the caller's: this asks `step` as attempt 1 of 2.
bool shouldRetryJobCommand(Exception err, JobCommandKind kind, bool fenced,
    const ref JobCommandRetryConfig cfg, long retryAtMs, long leaseDeadlineMs, bool unknownSeen = false)
{
    long status;
    bool requestSent;
    commandFacts(err, status, requestSent);
    auto d = step(CallClass.job, 1, status, requestSent, 2, 1, 1,
        retryCommand(kind), fenced, unknownSeen, withinLeaseCutoff(cfg, retryAtMs, leaseDeadlineMs));
    return d.action == RetryAction.retry;
}

/// Whether a retry of a job command that failed with a retryable error may
/// be sent at `atMs`. `unknownSeen`: some attempt's outcome was unknown.
/// Only an unfenced `failJob` / `throwError` after an unknown outcome is
/// bounded (see `shouldRetryJobCommand`); callers re-check this when the
/// retry is due, so a late dispatch is dropped. The rule is `step`'s.
bool jobCommandRetryAllowedAt(JobCommandKind kind, bool fenced, bool unknownSeen,
    const ref JobCommandRetryConfig cfg, long atMs, long leaseDeadlineMs)
{
    // A not-applied status when nothing is unknown, else an unknown one, so
    // `step` applies the lease bound only where the kernel does.
    const status = unknownSeen ? 504 : 429;
    auto d = step(CallClass.job, 1, status, true, 2, 1, 1,
        retryCommand(kind), fenced, false, withinLeaseCutoff(cfg, atMs, leaseDeadlineMs));
    return d.action == RetryAction.retry;
}

/// The latest send time (exclusive) of a job-command retry per
/// `jobCommandRetryAllowedAt`: `long.max` when it is not bounded,
/// `long.min` when it may not be sent at all. Enforced at the last moment
/// before the bytes go out (after authentication and any wait for a
/// connection), so a retry that was due in time is still not sent late.
long jobCommandSendBeforeMs(JobCommandKind kind, bool fenced, bool unknownSeen,
    const ref JobCommandRetryConfig cfg, long leaseDeadlineMs)
{
    if (!unknownSeen || kind == JobCommandKind.complete || fenced) return long.max;
    if (cfg.unfencedFailAndError != UnfencedJobCommandRetry.withinLease) return long.min;
    if (leaseDeadlineMs == long.max) return long.min;
    return leaseDeadlineMs - cfg.leaseMarginMs;
}

/// Whether a failure of a job command's retry (attempt 2 or later) means
/// the command is done: 404 (the first attempt landed, or the job is gone),
/// or 409 on a fenced command (the job was re-activated: the token is
/// stale). Neither is an error, and no `failJob` follows. `step` says done.
bool isDoneOnRetry(Exception err, uint attempt, bool fenced)
{
    if (attempt < 2) return false;
    auto api = cast(ApiException) err;
    if (api is null) return false;
    auto d = step(CallClass.job, attempt, api.status, true, attempt + 1, 1, 1,
        RetryCommand.fail, fenced);
    return d.action == RetryAction.done;
}

private RetryCommand retryCommand(JobCommandKind kind) pure nothrow @nogc
{
    final switch (kind)
    {
    case JobCommandKind.complete: return RetryCommand.complete;
    case JobCommandKind.fail: return RetryCommand.fail;
    case JobCommandKind.throwError: return RetryCommand.throwError;
    }
}

/// The lease-clock bit `step` takes as `withinCutoff`: the next send is
/// still before `deadline - margin`. False when the policy is off or the
/// deadline is unknown.
private bool withinLeaseCutoff(const ref JobCommandRetryConfig cfg, long atMs, long deadline) pure nothrow @nogc
{
    if (cfg.unfencedFailAndError != UnfencedJobCommandRetry.withinLease) return false;
    if (deadline == long.max) return false;
    return atMs < deadline - cfg.leaseMarginMs;
}

/// Map an exception onto the status and sent-bit `step` classifies.
/// 408 has no kernel status of its own; it is an unknown outcome, so it is
/// presented as 504. A closed client is a definite rejection (400).
private void commandFacts(Exception err, out long status, out bool requestSent)
{
    if (cast(RequestAbandonedException) err)
    {
        status = 400;
        requestSent = true;
        return;
    }
    if (auto net = cast(NetworkException) err)
    {
        status = 0;
        requestSent = !isNotSent(net);
        return;
    }
    if (auto api = cast(ApiException) err)
    {
        status = api.status == 408 ? 504 : api.status;
        requestSent = true;
        return;
    }
    status = 400;
    requestSent = true;
}

/// The warning when a job command's retries are exhausted.
string retriesExhaustedMessage(string jobKey, JobCommandKind kind, uint attempts)
{
    import std.conv : to;
    static immutable names = ["completeJob", "failJob", "throwError"];
    return "job " ~ jobKey ~ ": " ~ names[kind] ~ " outcome unknown after " ~ attempts.to!string
        ~ " attempts; the job will time out and be re-activated";
}

/// The warning when a command whose outcome is unknown is not retried.
/// `reason` says why (default: the job-command rule stopped it, i.e. an
/// unfenced fail/error past its lease bound, or retries off).
string unknownOutcomeMessage(string jobKey, JobCommandKind kind, uint attempts,
    string reason = "unfenced, outside the lease bound")
{
    import std.conv : to;
    static immutable names = ["completeJob", "failJob", "throwError"];
    return "job " ~ jobKey ~ ": " ~ names[kind] ~ " outcome unknown after " ~ attempts.to!string
        ~ " attempt(s) and not retried (" ~ reason ~ "); the job will time out"
        ~ " and be re-activated if it did not land";
}

unittest
{
    import std.algorithm.searching : canFind;
    assert(unknownOutcomeMessage("1", JobCommandKind.fail, 1).canFind("unfenced, outside the lease bound"));
    auto m = unknownOutcomeMessage("1", JobCommandKind.complete, 1, "the client is closing");
    assert(m.canFind("(the client is closing)") && !m.canFind("unfenced"), m);
}

/// The reason an unknown-outcome warning gives when `e` is a retry that was
/// not sent because this libcurl cannot enforce a latest send time (before
/// 7.80), else null. The fix is a libcurl upgrade, not a larger lease window.
string sendHookMissingReason(Exception e)
{
    import camunda.http : sendHookMissingError;
    if (auto s = cast(SendDeadlineException) e)
        if (s.msg == sendHookMissingError)
            return "libcurl older than 7.80 cannot bound a retry's send time; upgrade libcurl";
    return null;
}

unittest
{
    import camunda.http : sendHookMissingError;
    import std.algorithm.searching : canFind;
    assert(sendHookMissingReason(new SendDeadlineException(sendHookMissingError)).canFind("upgrade libcurl"));
    assert(sendHookMissingReason(new SendDeadlineException("not sent: the latest send time passed")) is null);
    assert(sendHookMissingReason(null) is null);
}

/// The reason an unknown-outcome warning gives when `e` stopped a retry
/// because the client is closing (a `RequestAbandonedException`, or the
/// engine-closed `CamundaException` of a refused or queued request; #91),
/// else null. Every job-command path (blocking, worker submit, worker
/// sink) uses this, so a shutdown never reads as "unfenced".
string closingReason(Exception e)
{
    import camunda.http : engineClosedError;
    if (cast(RequestAbandonedException) e !is null) return "the client is closing";
    // The retry's OAuth token request was cut short by the close. Never
    // quote the OAuth error text: name the shutdown only.
    if (auto a = cast(AuthException) e) return a.closing ? "the client is closing" : null;
    if (e !is null && typeid(e) is typeid(CamundaException) && e.msg == engineClosedError)
        return "the client is closing: " ~ engineClosedError;
    return null;
}

unittest
{
    import camunda.http : engineClosedError;
    assert(closingReason(new RequestAbandonedException("x")) == "the client is closing");
    assert(closingReason(new CamundaException(engineClosedError)) == "the client is closing: " ~ engineClosedError);
    assert(closingReason(new CamundaException("other")) is null);
    auto a = new AuthException("token endpoint returned HTTP 500: secret");
    assert(closingReason(a) is null);
    a.closing = true;
    assert(closingReason(a) == "the client is closing");
    // Sink delivery keeps the marker through `HttpResult`.
    import std.exception : collectException;
    import camunda.http : HttpResult;
    HttpResult r;
    r.error = "authentication error: OAuth token request abandoned at close: closed";
    r.authError = true;
    r.authClosing = true;
    assert(closingReason(collectException(r.get)) == "the client is closing");
    r.authClosing = false;
    assert(closingReason(collectException(r.get)) is null);
    assert(closingReason(null) is null);
}

/// `s` with every control character (and DEL) written as `\xNN`, so a
/// logged value (e.g. a job key from the server) stays on one line.
string escapeControl(string s) pure
{
    import std.format : format;
    foreach (c; s)
        if (c < 0x20 || c == 0x7f) goto escape;
    return s;
escape:
    string r;
    foreach (char c; s)
        r ~= (c < 0x20 || c == 0x7f) ? format!"\\x%02x"(c) : [c];
    return r;
}

unittest
{
    assert(escapeControl("123") == "123");
    assert(escapeControl("1\nFAKE\r\x7f") == "1\\x0aFAKE\\x0d\\x7f");
}

/// Whether `configured` lets a message of `level` through.
bool logEnabled(LogLevel configured, LogLevel level) pure nothrow @nogc
{
    static int rank(LogLevel l) pure nothrow @nogc
    {
        final switch (l)
        {
        case LogLevel.off: return 0;
        case LogLevel.error: return 1;
        case LogLevel.warn: return 2;
        case LogLevel.info: return 3;
        case LogLevel.debug_: return 4;
        case LogLevel.trace: return 5;
        }
    }
    return level != LogLevel.off && rank(level) <= rank(configured);
}

/// Tests: when set, job-command log lines written on this thread are also
/// appended to `jobCommandLogLines` (both thread-local).
bool captureJobCommandLog;
/// ditto
string[] jobCommandLogLines;

/// Log a job-command outcome to stderr as `camunda: <LEVEL> <msg>`, when
/// `configured` lets `level` through. Never throws.
void jobCommandLog(LogLevel configured, LogLevel level, string msg) nothrow
{
    import std.uni : toUpper;
    if (!logEnabled(configured, level)) return;
    string line;
    // Escape control characters: messages carry server-supplied job keys.
    try line = "camunda: " ~ (cast(string) level).toUpper ~ " " ~ escapeControl(msg);
    catch (Exception) return;
    if (captureJobCommandLog) jobCommandLogLines ~= line;
    import camunda.safeio : stdErr;
    try stdErr.writeln(line);
    catch (Exception) {}
}

unittest
{
    assert(!logEnabled(LogLevel.error, LogLevel.warn));
    assert(logEnabled(LogLevel.warn, LogLevel.warn));
    assert(!logEnabled(LogLevel.info, LogLevel.debug_));
    assert(logEnabled(LogLevel.trace, LogLevel.debug_));
    assert(!logEnabled(LogLevel.off, LogLevel.error));
}

/// `delay = random(0, min(maxDelay, base * 2^attempt))`. Inside the
/// kernel's domain (base `1 .. maxDelay`, maxDelay at most
/// `maxDelayMsLimit`, attempt below its bound) the cap is the kernel's
/// `retryDelayMs`. Outside it (a zero base, delays above the kernel limit)
/// the accepted `RetryConfig` keeps its own arithmetic, so no configured
/// value changes meaning. The jitter is the adapter's.
long backoffDelayMs(const ref RetryConfig cfg, uint attempt)
{
    return cast(long)(backoffCapMs(cfg, attempt) * unitRandom());
}

/// The cap `backoffDelayMs` draws below.
long backoffCapMs(const ref RetryConfig cfg, uint attempt)
{
    // `attempt` is the 0-based exponent. The kernel's attempt is 1-based.
    if (cfg.baseDelayMs >= 1 && cfg.baseDelayMs <= cfg.maxDelayMs
        && cfg.maxDelayMs <= maxDelayMsLimit && attempt < contractMaxAttempts)
        return retryDelayMs(attempt + 1, cfg.baseDelayMs, cfg.maxDelayMs);
    auto shift = attempt > 32 ? 32 : attempt;
    long exp = cfg.baseDelayMs;
    if (shift > 0)
    {
        if (exp > long.max / (1L << shift)) exp = cfg.maxDelayMs;
        else exp = exp * (1L << shift);
    }
    auto capped = exp < cfg.maxDelayMs ? exp : cfg.maxDelayMs;
    return capped < 0 ? 0 : capped;
}

unittest
{
    RetryConfig cfg;
    // A zero base never grows (as before the kernel).
    cfg.baseDelayMs = 0;
    cfg.maxDelayMs = 5000;
    foreach (a; 0u .. 10u) assert(backoffCapMs(cfg, a) == 0);
    // Delays above the kernel limit are honoured, not capped at 600000.
    cfg.baseDelayMs = 900_000;
    cfg.maxDelayMs = 900_000;
    assert(backoffCapMs(cfg, 0) == 900_000);
    assert(backoffCapMs(cfg, 5) == 900_000);
    cfg.baseDelayMs = 500_000;
    cfg.maxDelayMs = 2_000_000;
    assert(backoffCapMs(cfg, 1) == 1_000_000);
    // Inside the kernel domain the kernel decides.
    cfg.baseDelayMs = 50;
    cfg.maxDelayMs = 5000;
    assert(backoffCapMs(cfg, 0) == 50);
    assert(backoffCapMs(cfg, 2) == 200);
    assert(backoffCapMs(cfg, 999) == 5000);
}

/// Run `op`, retrying on transient failures per `cfg`.
T withRetry(T)(const ref RetryConfig cfg, Clock clock, scope T delegate() @safe op)
{
    return withRetry!T(cfg, clock, op, &isRetryable);
}

/// ditto, with `retryable` deciding which failures are retried.
T withRetry(T)(const ref RetryConfig cfg, Clock clock, scope T delegate() @safe op,
    bool function(Exception) @safe retryable)
{
    return withRetry!T(cfg, clock, op, retryable, null);
}

/// ditto, with `cancelled` asked before each retry (after the backoff
/// sleep): once it returns true, the last failure is rethrown instead of
/// sending another attempt. `null` never cancels.
T withRetry(T)(const ref RetryConfig cfg, Clock clock, scope T delegate() @safe op,
    bool function(Exception) @safe retryable, scope bool delegate() @safe cancelled)
{
    const maxAttempts = cfg.maxAttempts < 1 ? 1 : cfg.maxAttempts;
    uint attempt = 0;
    while (true)
    {
        try return op();
        catch (Exception err)
        {
            attempt += 1;
            if (attempt >= maxAttempts || !retryable(err)) throw err;
            if (cancelled !is null && cancelled()) throw err;
            clock.sleep(backoffDelayMs(cfg, attempt - 1));
            if (cancelled !is null && cancelled()) throw err;
        }
    }
}

/// Whether a failed non-idempotent call (`createProcessInstance`) has an
/// unknown outcome: a 5xx other than 503, or a network failure after the
/// request was sent (the kernel's `isJobCommandOutcomeUnknown`). The
/// server may have applied it.
bool isCallOutcomeUnknown(Exception err)
{
    if (auto net = cast(NetworkException) err) return !isNotSent(net);
    if (auto api = cast(ApiException) err) return isOutcomeUnknownStatus(api.status);
    return false;
}

/// The status and sent-bit the kernel takes for a failed call, or `false`
/// when `err` is neither an HTTP answer nor a network failure.
private bool kernelInputs(Exception err, out long status, out bool requestSent)
{
    if (auto net = cast(NetworkException) err)
    {
        status = 0;
        requestSent = !isNotSent(net);
        return true;
    }
    if (auto api = cast(ApiException) err)
    {
        status = api.status;
        requestSent = true;
        return true;
    }
    return false;
}

/// Run a non-idempotent call `op` (camunda/orchestration-cluster-api-dlang#168).
/// Not-applied failures (429, 503, never sent) are retried with backoff as
/// `withRetry` does. After an unknown outcome (see `isCallOutcomeUnknown`)
/// the call is not resent unless `retryUnknownOutcome` and the status is
/// retryable (502, 504, a network failure), in which case it is resent
/// within `cfg.maxAttempts`. The decision is the kernel's `step`. Either way, a call that ends after
/// some unknown outcome raises `OutcomeUnknownException`, even when the
/// last attempt was not applied (429, 503): the most uncertain outcome
/// wins. Its `next` is the last attempt whose outcome is unknown, and its
/// `status` that of the last attempt.
T withNonIdempotentRetry(T)(const ref RetryConfig cfg, Clock clock, scope T delegate() @safe op,
    bool retryUnknownOutcome)
{
    return retryLoop!T(cfg, clock, op, true, retryUnknownOutcome, true, false);
}

/// Run an initiating call `op` (`createProcessInstance`, `deployResource`,
/// `publishMessage`, `broadcastSignal`; camunda/orchestration-cluster-api-dlang#171).
/// A 429 / 503 answer is not retried unless `retryBackpressure` is on, in
/// which case it is retried with `cfg`'s backoff and `maxAttempts`; when
/// it stops on 429 / 503 it raises `BackpressureException` (its `next` is
/// the last `ApiException`), unless an earlier attempt's outcome is
/// unknown: then it raises `OutcomeUnknownException` carrying that
/// attempt. Other failures follow the call's usual rule:
/// `withNonIdempotentRetry` when `nonIdempotent` (unknown outcomes,
/// `retryUnknownOutcome`), else `isRetryable`.
T withInitiatingRetry(T)(const ref RetryConfig cfg, Clock clock, scope T delegate() @safe op,
    bool nonIdempotent, bool retryUnknownOutcome, bool retryBackpressure)
{
    return retryLoop!T(cfg, clock, op, nonIdempotent, retryUnknownOutcome, retryBackpressure, true);
}

/// The one loop behind `withNonIdempotentRetry` and `withInitiatingRetry`.
/// Each decision is the kernel's `initiationStep`; this maps the exception
/// onto its status and sent-bit and keeps `cfg.maxAttempts` as the cap.
/// `typedBackpressure`: a call that stops on 429 / 503 raises
/// `BackpressureException` instead of the raw `ApiException`.
private T retryLoop(T)(const ref RetryConfig cfg, Clock clock, scope T delegate() @safe op,
    bool nonIdempotent, bool retryUnknownOutcome, bool retryBackpressure, bool typedBackpressure)
{
    const maxAttempts = cfg.maxAttempts < 1 ? 1 : cfg.maxAttempts;
    uint attempt = 0;
    Exception lastUnknown; // the last attempt that may have been applied
    while (true)
    {
        try return op();
        catch (Exception err)
        {
            attempt += 1;
            const abandoned = nonIdempotent && cast(RequestAbandonedException) err !is null;
            long status;
            bool requestSent;
            const known = kernelInputs(err, status, requestSent);
            const sawUnknown = lastUnknown !is null;
            const unknown = nonIdempotent && (abandoned
                || (known && kernelOutcomeUnknown(status, requestSent)));
            if (unknown) lastUnknown = err;
            const backpressure = known && isBackpressureStatus(status);
            // The kernel decides on this attempt alone (cap attempt + 1);
            // cfg.maxAttempts is applied below.
            const retry = !abandoned && known
                && initiationStep(1, status, requestSent, 2, 1, 1, sawUnknown, !nonIdempotent,
                    retryUnknownOutcome, retryBackpressure).action == RetryAction.retry;
            if (!retry || attempt >= maxAttempts)
            {
                auto api = cast(ApiException) err;
                // The most uncertain outcome across all attempts wins.
                if (lastUnknown !is null)
                {
                    auto u = new OutcomeUnknownException(api is null ? 0 : api.status, attempt, lastUnknown);
                    if (lastUnknown !is err) u.finalFailure = err;
                    throw u;
                }
                if (backpressure && typedBackpressure) throw new BackpressureException(api.status, attempt, err);
                throw err;
            }
            clock.sleep(backoffDelayMs(cfg, attempt - 1));
        }
    }
}

// #171: initiating calls on 429 / 503 fail fast unless opted in.
unittest
{
    import camunda.clock : TestClock;
    import std.exception : collectException;
    RetryConfig cfg;
    cfg.maxAttempts = 4;
    cfg.baseDelayMs = 1;
    cfg.maxDelayMs = 2;
    int calls;
    TestClock clock;
    Exception runWith(bool nonIdempotent, bool unknownOptIn, bool optIn, Exception delegate(int) @safe failure)
    {
        calls = 0;
        clock = new TestClock;
        return collectException(withInitiatingRetry!int(cfg, clock, delegate int() @safe {
            calls += 1;
            if (auto e = failure(calls)) throw e;
            return calls;
        }, nonIdempotent, unknownOptIn, optIn));
    }
    Exception run(bool nonIdempotent, bool optIn, int status, int failures)
    {
        return runWith(nonIdempotent, false, optIn,
            (n) => n <= failures ? new ApiException(status, "") : null);
    }
    foreach (ni; [true, false])
        foreach (st; [429, 503])
        {
            // Default: one attempt, typed error.
            auto e = cast(BackpressureException) run(ni, false, st, int.max);
            assert(e !is null && e.status == st && e.attempts == 1 && calls == 1);
            assert(cast(ApiException) e.next !is null);
            assert(clock.sleeps.length == 0); // fail fast: no backoff
            // Opt-in: retried with backoff, succeeds when the server recovers.
            assert(run(ni, true, st, 2) is null && calls == 3);
            assert(clock.sleeps.length == 2);
            foreach (i, d; clock.sleeps) assert(d >= 0 && d <= backoffCapMs(cfg, cast(uint) i));
            // Opt-in, budget spent: still the typed error, one sleep per retry.
            e = cast(BackpressureException) run(ni, true, st, int.max);
            assert(e !is null && e.attempts == 4 && calls == 4);
            assert(clock.sleeps.length == 3);
        }
    // Kernel classification (Ada retry.json create-* cases): any 5xx but 503
    // is an unknown outcome on a create; the opt-in resends only a
    // retryable status (502, 504), never a 500 / 501.
    foreach (st; [500, 501, 505])
        foreach (unknownOptIn; [false, true])
        {
            auto e = cast(OutcomeUnknownException) runWith(true, unknownOptIn, false,
                (n) => new ApiException(st, ""));
            assert(e !is null && e.status == st && e.attempts == 1 && calls == 1);
        }
    {
        auto e = cast(OutcomeUnknownException) runWith(true, true, false, (n) => new ApiException(502, ""));
        assert(e !is null && e.attempts == 4 && calls == 4);
    }
    // Mixed: 504 then 503 on a create with only retryUnknownOutcome on stops
    // on the 503 and still reports the unknown outcome.
    {
        auto e = cast(OutcomeUnknownException) runWith(true, true, false,
            (n) => new ApiException(n == 1 ? 504 : 503, ""));
        assert(e !is null && e.status == 503 && e.attempts == 2 && calls == 2);
        assert(clock.sleeps.length == 1);
        assert(cast(ApiException) e.next !is null && (cast(ApiException) e.next).status == 504);
        import camunda.backpressure : isBackpressureError;
        assert(isBackpressureError(e));
    }
    // Attempt 1 times out after sending, attempt 2 gets backpressure: the
    // result is the unknown outcome carrying attempt 1, never a retryable
    // BackpressureException, with or without the backpressure opt-in.
    foreach (st; [429, 503])
        foreach (optIn; [false, true])
        {
            auto e = runWith(true, true, optIn, (n) => n == 1
                ? cast(Exception) new NetworkException("Timeout was reached")
                : new ApiException(st, ""));
            auto u = cast(OutcomeUnknownException) e;
            assert(u !is null && cast(BackpressureException) e is null);
            assert(u.status == st && u.attempts == (optIn ? 4 : 2) && calls == u.attempts);
            assert(cast(NetworkException) u.next !is null);
            // Admission control still sees the final backpressure.
            auto fin = cast(ApiException) u.finalFailure;
            assert(fin !is null && fin.status == st);
            import camunda.backpressure : isBackpressureError;
            assert(isBackpressureError(u));
        }
    // Abandoned during shutdown: never resent, even with both opt-ins.
    {
        auto e = cast(OutcomeUnknownException) runWith(true, true, true,
            (n) => new RequestAbandonedException("closing"));
        assert(e !is null && e.attempts == 1 && calls == 1 && clock.sleeps.length == 0);
    }
    // Unknown outcomes keep their rule on the non-idempotent call.
    assert(cast(OutcomeUnknownException) run(true, true, 504, int.max) !is null && calls == 1);
    // Other retryable statuses keep their rule on idempotent ones.
    assert(run(false, false, 502, 1) is null && calls == 2);
    // A rejection is not retried and stays an ApiException.
    auto api = cast(ApiException) run(false, true, 400, int.max);
    assert(api !is null && calls == 1);
}

// #168: createProcessInstance after an unknown outcome.
unittest
{
    import camunda.clock : TestClock;
    import std.exception : collectException;
    RetryConfig cfg;
    cfg.maxAttempts = 4; // maxRetries: 3
    cfg.baseDelayMs = 1;
    cfg.maxDelayMs = 2;
    int calls;
    Exception run(bool optIn, Exception delegate(int) @safe failure)
    {
        calls = 0;
        auto clock = new TestClock;
        return collectException(withNonIdempotentRetry!int(cfg, clock, delegate int() @safe {
            calls += 1;
            if (auto e = failure(calls)) throw e;
            return calls;
        }, optIn));
    }
    // 504, 502, 500: one attempt, then the outcome-unknown error.
    foreach (st; [504, 502, 500])
    {
        auto e = cast(OutcomeUnknownException) run(false, (n) => new ApiException(st, ""));
        assert(e !is null && e.status == st && e.attempts == 1 && calls == 1);
        assert(cast(ApiException) e.next !is null);
    }
    // A reset after sending: the same.
    auto reset = cast(OutcomeUnknownException) run(false,
        (n) => new NetworkException("Failure when receiving data from the peer"));
    assert(reset !is null && reset.status == 0 && calls == 1);
    // Timeout after sending: the same.
    assert(cast(OutcomeUnknownException) run(false, (n) => new NetworkException("Timeout was reached")) !is null);
    assert(calls == 1);
    // 408 is not an unknown outcome: it surfaces as the plain ApiException.
    {
        auto e = run(false, (n) => new ApiException(408, ""));
        assert(cast(OutcomeUnknownException) e is null && cast(ApiException) e !is null);
        assert(!isCallOutcomeUnknown(new ApiException(408, "")));
    }
    // 429 / 503 / not sent: retried, then succeed.
    foreach (st; [429, 503])
    {
        assert(run(false, (n) => n < 3 ? new ApiException(st, "") : null) is null);
        assert(calls == 3);
        auto e = run(false, (n) => new ApiException(st, ""));
        assert(cast(ApiException) e !is null && calls == 4);
    }
    assert(run(false, (n) => n < 2 ? new NetworkException("Couldn't connect to server") : null) is null);
    assert(calls == 2);
    // Opt-in: resent to the budget, then the outcome-unknown error.
    auto opt = cast(OutcomeUnknownException) run(true, (n) => new ApiException(504, ""));
    assert(opt !is null && opt.attempts == 4 && calls == 4);
    assert(run(true, (n) => n < 2 ? new ApiException(504, "") : null) is null && calls == 2);
    // An unknown outcome followed by a not-applied one is still unknown.
    auto mixed = run(true, (n) => n == 1 ? new ApiException(504, "") : new ApiException(503, ""));
    assert(cast(OutcomeUnknownException) mixed !is null && calls == 4);
    // Abandoned while in flight: unknown outcome, never resent, even opted in.
    foreach (optIn; [false, true])
    {
        auto ab = cast(OutcomeUnknownException) run(optIn, (n) => new RequestAbandonedException("closed"));
        assert(ab !is null && ab.status == 0 && ab.attempts == 1 && calls == 1);
        assert(cast(RequestAbandonedException) ab.next !is null);
    }
    // Definite rejections pass through.
    auto bad = run(false, (n) => new ApiException(400, ""));
    assert(cast(ApiException) bad !is null && cast(OutcomeUnknownException) bad is null && calls == 1);
}

unittest
{
    // Post-send WinHTTP messages are never "not sent", whatever the code name.
    assert(!isNotSentNetworkError("no response from http://h/v2/jobs/1/completion: WinHTTP 12175 TLS failure"));
    assert(!isNotSentNetworkError("no response from http://h/x: WinHTTP 12029 could not connect"));
    assert(!isNotSentNetworkError("no status line from http://h/x: WinHTTP 12175 TLS failure"));
    assert(!isNotSentNetworkError("cannot read the response from http://h/x: WinHTTP 12002 timed out"));
    assert(isNotSentNetworkError("cannot send to http://h/x: WinHTTP 12029 could not connect"));
    // Wrapped once and twice by NetworkException.
    assert(!isNotSentNetworkError("network error: no response from http://h/x: WinHTTP 12175 TLS failure"));
    assert(!isNotSentNetworkError("network error: network error: no response from http://h/x: WinHTTP 12175 TLS failure"));
    assert(!isJobCommandRetryable(new NetworkException("no response from http://h/x: WinHTTP 12175 TLS failure")));
    assert(isUnknownOutcome(new NetworkException(new NetworkException("no status line from http://h/x: WinHTTP 12029 could not connect").msg)));
    assert(isNotSentNetworkError("network error: tls: handshake failed"));
}

unittest
{
    assert(isRetryable(new ApiException(503, "")));
    assert(isRetryable(new ApiException(429, "")));
    assert(!isRetryable(new ApiException(404, "")));
    assert(!isRetryable(new ValidationException("x")));
    assert(isRetryable(new NetworkException("reset")));
}

unittest
{
    import camunda.clock : TestClock;
    auto clock = new TestClock;
    RetryConfig cfg;
    cfg.maxAttempts = 4;
    cfg.baseDelayMs = 1;
    cfg.maxDelayMs = 2;
    int calls;
    auto result = withRetry!int(cfg, clock, {
        calls += 1;
        if (calls < 3) throw new ApiException(503, "");
        return calls;
    });
    assert(result == 3);
    assert(calls == 3);
    assert(clock.sleeps.length == 2);
}

unittest
{
    import camunda.clock : TestClock;
    auto clock = new TestClock;
    RetryConfig cfg;
    cfg.maxAttempts = 4;
    cfg.baseDelayMs = 1;
    cfg.maxDelayMs = 2;
    int calls;
    bool threw;
    try
    {
        cast(void) withRetry!int(cfg, clock, {
            calls += 1;
            throw new ApiException(503, "");
            return 0;
        });
    }
    catch (ApiException) threw = true;
    assert(threw);
    assert(calls == 4);
}

unittest
{
    import camunda.clock : TestClock;
    auto clock = new TestClock;
    RetryConfig cfg;
    cfg.maxAttempts = 4;
    int calls;
    bool threw;
    try
    {
        cast(void) withRetry!int(cfg, clock, {
            calls += 1;
            throw new ValidationException("nope");
            return 0;
        });
    }
    catch (ValidationException) threw = true;
    assert(threw);
    assert(calls == 1);
    assert(clock.sleeps.length == 0);
}

unittest
{
    // Job commands: retried only when not applied.
    assert(isJobCommandRetryable(new ApiException(429, "")));
    assert(isJobCommandRetryable(new ApiException(503, "")));
    foreach (st; [500, 502, 504, 404, 400])
        assert(!isJobCommandRetryable(new ApiException(st, "")));
    assert(isJobCommandRetryable(new NetworkException("Couldn't connect to server: refused")));
    assert(isJobCommandRetryable(new NetworkException("Couldn't resolve host name")));
    assert(isJobCommandRetryable(new NetworkException("SSL connect error")));
    assert(!isJobCommandRetryable(new NetworkException("Timeout was reached: read")));
    assert(!isJobCommandRetryable(new NetworkException("Failure when receiving data from the peer")));
    assert(isUnknownOutcome(new ApiException(504, "")));
    assert(isUnknownOutcome(new NetworkException("Timeout was reached")));
    assert(!isUnknownOutcome(new ApiException(404, "")));
    assert(isUnknownOutcome(new RequestAbandonedException("closed")));
    assert(!isRetryable(new RequestAbandonedException("closed")));
    assert(!isJobCommandRetryable(new RequestAbandonedException("closed")));
    assert(!isUnknownOutcome(new ApiException(503, "")));
}

unittest
{
    import camunda.clock : TestClock;
    auto clock = new TestClock;
    RetryConfig cfg;
    cfg.maxAttempts = 4;
    int calls;
    bool threw;
    try
    {
        cast(void) withRetry!int(cfg, clock, {
            calls += 1;
            throw new ApiException(504, "");
            return 0;
        }, &isJobCommandRetryable);
    }
    catch (ApiException) threw = true;
    assert(threw && calls == 1);
}

// #84: the job-command retry table.
unittest
{
    JobCommandRetryConfig off;
    JobCommandRetryConfig within;
    within.unfencedFailAndError = UnfencedJobCommandRetry.withinLease;
    auto unknown = new ApiException(504, "");
    auto timeout = new NetworkException("Timeout was reached");
    auto notApplied = new ApiException(503, "");
    with (JobCommandKind)
    {
        // complete: unknown retried with and without a token.
        foreach (fenced; [false, true])
        {
            assert(shouldRetryJobCommand(unknown, complete, fenced, off, 0, long.max));
            assert(shouldRetryJobCommand(timeout, complete, fenced, off, 0, long.max));
        }
        foreach (k; [fail, throwError])
        {
            // Not applied: always.
            assert(shouldRetryJobCommand(notApplied, k, false, off, 0, long.max));
            // Fenced: unknown retried.
            assert(shouldRetryJobCommand(unknown, k, true, off, 0, long.max));
            // Unfenced, off: not retried.
            assert(!shouldRetryJobCommand(unknown, k, false, off, 0, 60_000));
            // within-lease: retried until deadline - margin.
            assert(shouldRetryJobCommand(unknown, k, false, within, 57_999, 60_000));
            assert(!shouldRetryJobCommand(unknown, k, false, within, 58_000, 60_000));
            assert(!shouldRetryJobCommand(unknown, k, false, within, 0, long.max));
            // Not applied after an earlier unknown outcome: still bounded.
            assert(shouldRetryJobCommand(notApplied, k, false, within, 57_999, 60_000, true));
            assert(!shouldRetryJobCommand(notApplied, k, false, within, 58_000, 60_000, true));
            assert(!shouldRetryJobCommand(notApplied, k, false, off, 0, 60_000, true));
            assert(shouldRetryJobCommand(notApplied, k, true, off, 0, 60_000, true));
            // Re-checked at dispatch.
            assert(!jobCommandRetryAllowedAt(k, false, true, within, 58_000, 60_000));
            assert(jobCommandRetryAllowedAt(k, false, false, within, 99_000, 60_000));
        }
        assert(shouldRetryJobCommand(notApplied, complete, false, off, 0, 60_000, true));
        assert(!shouldRetryJobCommand(new ApiException(400, ""), complete, true, within, 0, 60_000));
        assert(!shouldRetryJobCommand(new RequestAbandonedException("closed"), complete, true, off, 0, long.max));
    }
    assert(isDoneOnRetry(new ApiException(404, ""), 2, false));
    assert(!isDoneOnRetry(new ApiException(404, ""), 1, false));
    assert(isDoneOnRetry(new ApiException(409, ""), 2, true));
    assert(!isDoneOnRetry(new ApiException(409, ""), 2, false));
    assert(retriesExhaustedMessage("7", JobCommandKind.fail, 3)
        == "job 7: failJob outcome unknown after 3 attempts; the job will time out and be re-activated");
}

unittest
{
    // `withRetry` with a cancellation hook stops retrying once it fires.
    import camunda.clock : TestClock;
    import camunda.errors : ApiException;
    RetryConfig cfg;
    cfg.maxAttempts = 10;
    cfg.baseDelayMs = 1;
    cfg.maxDelayMs = 1;
    auto clock = new TestClock;
    int calls;
    bool cancelled() @safe { return calls >= 3; }
    Exception err;
    try cast(void) withRetry!int(cfg, clock, delegate int() @safe { calls++; throw new ApiException(503, ""); },
        &isRetryable, &cancelled);
    catch (Exception e) err = e;
    assert(err !is null && calls == 3);
    calls = 0;
    try cast(void) withRetry!int(cfg, clock, delegate int() @safe { calls++; throw new ApiException(503, ""); },
        &isRetryable, null);
    catch (Exception e) {}
    assert(calls == 10);
}

// #168: the transport's stage wins over the message. The same libcurl
// "Timeout was reached" is not sent at connect and unknown after sending.
unittest
{
    import camunda.clock : TestClock;
    import std.exception : collectException;
    NetworkException timeout(SendStage s)
    {
        auto n = new NetworkException("Timeout was reached");
        n.stage = s;
        return n;
    }
    assert(isNotSent(timeout(SendStage.notSent)) && isJobCommandRetryable(timeout(SendStage.notSent)));
    assert(!isNotSent(timeout(SendStage.sent)) && isCallOutcomeUnknown(timeout(SendStage.sent)));
    assert(!isNotSent(timeout(SendStage.unknown)));
    // A message marker cannot override a reported `sent`.
    auto refused = new NetworkException("Couldn't connect to server");
    refused.stage = SendStage.sent;
    assert(!isNotSent(refused));
    RetryConfig cfg;
    cfg.maxAttempts = 4;
    cfg.baseDelayMs = 1;
    cfg.maxDelayMs = 1;
    int calls;
    // Connect timeout on createProcessInstance: retried, then succeeds.
    assert(collectException(withNonIdempotentRetry!int(cfg, new TestClock, () @safe {
        if (++calls < 3) throw timeout(SendStage.notSent);
        return calls;
    }, false)) is null && calls == 3);
    // Response timeout: unknown, not retried.
    calls = 0;
    auto e = cast(OutcomeUnknownException) collectException(withNonIdempotentRetry!int(cfg, new TestClock, delegate int() @safe {
        ++calls;
        throw timeout(SendStage.sent);
    }, false));
    assert(e !is null && calls == 1);
}
