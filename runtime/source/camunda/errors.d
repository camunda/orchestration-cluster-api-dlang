/// Typed error surface, mirroring the JS / Rust / PHP SDKs.
module camunda.errors;

@safe:

import std.format : format;

/// Base of every SDK exception. Catch this to handle any Camunda failure.
class CamundaException : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__, Throwable next = null)
    {
        super(msg, file, line, next);
    }
}

class ConfigException : CamundaException
{
    this(string msg, string file = __FILE__, size_t line = __LINE__)
    {
        super("configuration error: " ~ msg, file, line);
    }
}

/// Whether a token endpoint answer with HTTP `status` is an outage
/// (worth retrying) rather than a credential rejection.
bool isTokenEndpointOutageStatus(long status) pure nothrow @nogc
{
    return status == 408 || status == 429 || (status >= 500 && status <= 599);
}

class AuthException : CamundaException
{
    /// The token request was cut short because the client is closing
    /// (#91). A safe marker: callers can name the shutdown without
    /// reading (or logging) the OAuth error text.
    bool closing;
    /// The token endpoint was unavailable (unreachable, timed out, a 5xx,
    /// 408 or 429), not a credential rejection (other 4xx such as 400/401
    /// `invalid_client` / `invalid_grant`). An outage is worth retrying
    /// with growing backoff.
    bool outage;
    /// The token endpoint answered 2xx with a body that is not a usable
    /// token response (not JSON, or no nonempty string `access_token`).
    /// Neither an outage nor a rejection: the endpoint is up and accepted
    /// the credentials, but is misconfigured or behind a proxy that
    /// rewrites the answer. Retry policy: it grows the activation backoff
    /// streak like an outage (a fix may need an operator, so polling slows
    /// down), and is never retried immediately or cached.
    bool malformed;

    this(string msg, string file = __FILE__, size_t line = __LINE__, Throwable next = null)
    {
        super("authentication error: " ~ msg, file, line, next);
    }
}

/// A request that was sent and then cut short by shutdown (the client or
/// engine was closed while it was in flight). The server may have applied
/// it: `isUnknownOutcome` reports it as such. Never retried.
class RequestAbandonedException : CamundaException
{
    this(string msg, string file = __FILE__, size_t line = __LINE__, Throwable next = null)
    {
        super(msg, file, line, next);
    }
}

/// How far a failed request got before it failed (#168): known from the
/// transport when it can tell, `unknown` otherwise (then the message decides).
enum SendStage
{
    /// Not reported: classify by the message.
    unknown,
    /// Failed before any request byte went out (DNS, connect, TLS, waiting
    /// for a pooled connection): not applied, safe to retry.
    notSent,
    /// Failed after the request was (or may have been) sent: the outcome is unknown.
    sent,
}

class NetworkException : CamundaException
{
    /// How far the request got (`SendStage.unknown` when not reported).
    SendStage stage;

    this(string msg, string file = __FILE__, size_t line = __LINE__, Throwable next = null)
    {
        super("network error: " ~ msg, file, line, next);
    }
}

/// A request was not sent because its latest send time passed first (an
/// unfenced job-command retry whose lease bound ran out while it waited
/// for authentication or a connection). No byte went out: it was not
/// applied by this attempt. Never retried.
class SendDeadlineException : CamundaException
{
    this(string msg, string file = __FILE__, size_t line = __LINE__, Throwable next = null)
    {
        super(msg, file, line, next);
    }
}

/// A non-idempotent call (`createProcessInstance`) failed in a way that
/// does not say whether the server applied it: HTTP 500, 502 or 504, or a
/// timeout or connection reset after the request was sent, or the client
/// closing while it was in flight (never resent). The resource
/// may exist: reconcile (e.g. search for it) before trying again. Not
/// retried unless `retryUnknownOutcome` is on. `next` is the underlying
/// `ApiException` or `NetworkException`.
class OutcomeUnknownException : CamundaException
{
    /// The HTTP status of the last attempt; 0 for a network failure.
    int status;
    /// Attempts sent.
    uint attempts;
    /// The failure of the final attempt when it differs from `next` (the
    /// uncertain attempt), e.g. a 503 after an earlier 504; else null.
    Exception finalFailure;

    this(int status, uint attempts, Throwable cause, string file = __FILE__, size_t line = __LINE__)
    {
        this.status = status;
        this.attempts = attempts;
        super(format("outcome unknown after %s attempt(s): %s", attempts, cause is null ? "" : cause.msg),
            file, line, cause);
    }
}

class SerializationException : CamundaException
{
    this(string msg, string file = __FILE__, size_t line = __LINE__, Throwable next = null)
    {
        super("serialization error: " ~ msg, file, line, next);
    }
}

class ValidationException : CamundaException
{
    this(string msg, string file = __FILE__, size_t line = __LINE__)
    {
        super("validation error: " ~ msg, file, line);
    }
}

/// The cluster is under backpressure. Raised when the SDK's own waiter
/// queue is full, and by an initiating call (`createProcessInstance`,
/// `deployResource`, `publishMessage`, `broadcastSignal`) answered 429 or
/// 503: such a call is not retried unless `retryInitiationBackpressure` is
/// on, and raises this once it stops (#171). A 429 / 503 says only that the
/// rejected (last) attempt was not applied; resending is safe only when no
/// earlier attempt may have taken effect (`attempts == 1`). A local queue
/// refusal (`status == 0`) sent nothing. `next` is the last `ApiException`.
class BackpressureException : CamundaException
{
    /// The HTTP status of the last attempt (429 or 503); 0 when the SDK's
    /// own queue refused the call.
    int status;
    /// Attempts sent; 0 when the SDK's own queue refused the call.
    uint attempts;

    this(string msg, string file = __FILE__, size_t line = __LINE__)
    {
        super("backpressure error: " ~ msg, file, line);
    }

    this(int status, uint attempts, Throwable cause, string file = __FILE__, size_t line = __LINE__)
    {
        this.status = status;
        this.attempts = attempts;
        super(format("backpressure error: HTTP %s after %s attempt(s): %s", status, attempts,
            cause is null ? "" : cause.msg), file, line, cause);
    }
}

/// The transport pool rejected the call locally (full, `failFast`, or past
/// its maximum wait): nothing was sent (status 0, no attempts). A terminal
/// job command rejected this way is retried while the retry would be sent
/// before the job's lease deadline (transport.pool-rejected-command); an
/// ordinary request gets this exception at once.
class PoolRejectedException : BackpressureException
{
    this(string msg, string file = __FILE__, size_t line = __LINE__)
    {
        super(msg, file, line);
    }
}

/// The server returned a non-success HTTP status (often an RFC 7807 problem).
class ApiException : CamundaException
{
    int status;
    string body_;

    this(int status, string body_, string file = __FILE__, size_t line = __LINE__)
    {
        this.status = status;
        this.body_ = body_;
        auto shown = body_.length > 400 ? body_[0 .. 400] ~ "…" : body_;
        super(format("API error: HTTP %s%s", status, shown.length ? " — " ~ shown : ""), file, line);
    }
}

class EventualConsistencyTimeout : CamundaException
{
    long elapsedMs;
    this(long elapsedMs, string file = __FILE__, size_t line = __LINE__)
    {
        this.elapsedMs = elapsedMs;
        super(format("eventual consistency timeout: condition not met after %sms", elapsedMs), file, line);
    }
}

/// A worker asked for a lease and the server returned a job without a token.
class LeaseNotHonored : CamundaException
{
    string jobKey;
    string requestFlag;
    this(string jobKey, string requestFlag, string file = __FILE__, size_t line = __LINE__)
    {
        this.jobKey = jobKey;
        this.requestFlag = requestFlag;
        super(format(
            "lease not honored: activation for job %s set `%s` but the server returned no lease token",
            jobKey, requestFlag), file, line);
    }
}

unittest
{
    auto e = new ApiException(404, `{"title":"not found"}`);
    assert(e.status == 404);
    assert(cast(CamundaException) e !is null);
}
