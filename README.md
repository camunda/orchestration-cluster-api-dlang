# Camunda Orchestration Cluster API — D SDK (Technical Preview)

[![License](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)

Ergonomic D SDK for the [Camunda 8 Orchestration Cluster REST API](https://docs.camunda.io/docs/apis-tools/orchestration-cluster-api-rest/orchestration-cluster-api-rest-overview/).

This SDK follows the same architecture as the official
[JavaScript](https://github.com/camunda/orchestration-cluster-api-js),
[Python](https://github.com/camunda/orchestration-cluster-api-python),
[C#](https://github.com/camunda/orchestration-cluster-api-csharp),
[Rust](https://github.com/camunda/orchestration-cluster-api-rust),
[Go](https://github.com/camunda/orchestration-cluster-api-go), and
[PHP](https://github.com/camunda/orchestration-cluster-api-php) SDKs:

- A **generated client** produced from the upstream OpenAPI spec.
- A **hand-written runtime** on top: environment-driven configuration,
  authentication, typed errors, retry, backpressure, and **job workers**.
- The **Camunda Domain Type System**: semantic keys such as `JobKey` and
  `ProcessInstanceKey` are distinct types with validation, not bare strings.

The public API is **synchronous** (libcurl on Linux and macOS, WinHTTP on Windows), like the PHP SDK.

Target API version: **8.11**.

## Support status

This is a **Technical Preview** of the D client for the Camunda 8 Orchestration Cluster
API, provided for evaluation and feedback. It gives you a stable foundation to build on
now, with a clear path to full support: we do not intend to make breaking changes to the
application integration surface, but we do not guarantee that we will not. The SDK will
become fully supported with an SLA in a future release.

We don't anticipate major changes — and
[your feedback](https://github.com/camunda/orchestration-cluster-api-dlang/issues) is what
helps close that gap.

> As a Technical Preview, the API surface may still evolve before it is declared fully
> supported. Pin a specific version if you need stability.

## Requirements

- [LDC](https://github.com/ldc-developers/ldc) 1.43 or later, and dub
- libcurl 7.68 or later (ships with macOS; on Linux install `libcurl4` / `libcurl-devel`).
  The I/O thread uses `curl_multi_poll` and `curl_multi_wakeup`, so an older
  libcurl fails to load the program; every supported distribution ships a newer one
- Windows: nothing extra. HTTP goes through WinHTTP, the HTTP stack built into
  Windows, so binaries need no libcurl. The proxy is the system's (or `HTTPS_PROXY` /
  `HTTP_PROXY` / `NO_PROXY` when set). TLS settings behave as with curl:
  - trust is the Windows certificate store, unless `CAMUNDA_MTLS_CA[_PATH]` is set,
    which replaces it;
  - revocation is checked, but soft-fails when the CRL/OCSP server can't be reached;
    set `CAMUNDA_TLS_REVOCATION_HARD_FAIL=true` to refuse such a server instead (opt-in;
    libcurl does not fetch CRLs or OCSP, so the setting only applies here);
  - client certificates take PKCS#8, PKCS#1 or SEC1 PEM keys, or a PKCS#12 keystore
    (`CAMUNDA_TLS_KEYSTORE_PATH`). Schannel needs a persisted key, so the key is
    imported into a CNG key named `camunda-sdk-<pid>-…` for the life of the
    process. From a keystore, only the client certificate's key is persisted,
    under that SDK name; container names stored in the PFX are ignored, so
    they never collide with or touch your own keys. Two limitations to weigh (#28): the persisted copy is protected by
    the Windows user's login (DPAPI), not by the original PEM/PFX passphrase;
    and deletion at exit is best effort — a crash can leave the copy on disk
    (a later run with the same PID reclaims it).

On macOS: `brew install ldc dub`. Elsewhere, see the
[LDC releases](https://github.com/ldc-developers/ldc/releases).

DMD and GDC are rejected: the build requires LDC's DIP1000 / nosharedaccess
support.

## Install

The SDK is published on the D package registry as
[`camunda-orchestration-sdk`](https://code.dlang.org/packages/camunda-orchestration-sdk).
Add it to your project with dub:

```sh
dub add camunda-orchestration-sdk
```

This adds the latest stable release (for example `"camunda-orchestration-sdk": "~>10.1.1"`)
to your `dub.json`. dub picks stable releases over prereleases, so the 11.x
alphas are not selected unless you ask for them.

Pick the release line that matches your Camunda version (SDK major = Camunda minor):

| Camunda | SDK line | Branch | Spec source (camunda/camunda) | `dub.json` constraint |
| --- | --- | --- | --- | --- |
| 8.10 | `10.x` (stable) | `stable/10` | `stable/8.10` | `"~>10.1"` |
| 8.11 (in development) | `11.0.0-alpha.N` (prerelease) | `main` | `main` | `"~>11.0.0-alpha.2"` |

```json
{
  "dependencies": {
    "camunda-orchestration-sdk": "~>10.1"
  }
}
```

To try the 8.11 prerelease line: `dub add 'camunda-orchestration-sdk@~>11.0.0-alpha.2'`.
Alphas can change between releases; pin an exact version (`"==11.0.0-alpha.2"`)
if you need repeatable builds, and commit `dub.selections.json`.

Every release is a git tag (`vX.Y.Z`) with a
[GitHub Release](https://github.com/camunda/orchestration-cluster-api-dlang/releases);
the registry picks new tags up automatically.

To build against an unreleased commit, check the repo out and register it
locally (it then overrides the registry version for matching constraints):

```sh
git clone https://github.com/camunda/orchestration-cluster-api-dlang.git
dub add-local orchestration-cluster-api-dlang   # undo: dub remove-local …
```

### Transport only: `camunda-orchestration-sdk:runtime`

If you call the REST API generically (a CLI, a proxy, a catalog-driven tool)
and do not need the typed operations, depend on the runtime sub-package. It
has the same `CAMUNDA_*` configuration, auth (NONE / BASIC / OAuth), retry,
backpressure and TLS as the full SDK, without compiling the generated models.

```json
{
  "dependencies": {
    "camunda-orchestration-sdk:runtime": "~>10.1"
  }
}
```

<!-- snippet-source: examples/readme.d | regions: RuntimeOnly -->
```d
import camunda.runtime;
import std.json;

auto t = Transport.fromEnv();
JSONValue topo = t.requestJson("GET", "/topology", JSONValue.init, null);
```

The full SDK depends on `:runtime`; `CamundaClient.transport` exposes the same
object.

## Quick start

<!-- snippet-source: examples/readme.d | regions: QuickStart -->

```d
import camunda;

// Reads CAMUNDA_REST_ADDRESS, CAMUNDA_AUTH_STRATEGY, CAMUNDA_CLIENT_ID, ... from the env.
auto client = CamundaClient.fromEnv();

auto topology = client.topology();
import std.stdio : writeln;
writeln("Gateway version: ", topology.gatewayVersion);
```

Programmatic configuration overrides take precedence over the environment:

<!-- snippet-source: examples/readme.d | regions: Overrides -->

```d
import camunda;

auto client = CamundaClient.create(
    CamundaOptions.create
        .withKey("CAMUNDA_REST_ADDRESS", "https://my-cluster.camunda.io")
        .withKey("CAMUNDA_AUTH_STRATEGY", "OAUTH")
        .withKey("CAMUNDA_CLIENT_ID", "my-client-id")
        .withKey("CAMUNDA_CLIENT_SECRET", "my-secret")
        .withKey("CAMUNDA_OAUTH_URL", "https://login.cloud.camunda.io/oauth/token")
        .withKey("CAMUNDA_TOKEN_AUDIENCE", "zeebe.camunda.io"),
);
```

## Authentication

The strategy is chosen by `CAMUNDA_AUTH_STRATEGY` (or inferred from the
credentials that are present):

| Strategy | Required configuration |
| --- | --- |
| `OAUTH` | `CAMUNDA_CLIENT_ID`, `CAMUNDA_CLIENT_SECRET`, `CAMUNDA_OAUTH_URL`, optional `CAMUNDA_TOKEN_AUDIENCE`, `CAMUNDA_OAUTH_SCOPE` |
| `BASIC` | `CAMUNDA_BASIC_AUTH_USERNAME`, `CAMUNDA_BASIC_AUTH_PASSWORD` |
| `BEARER` | `CAMUNDA_BEARER_TOKEN` (static, never refreshed) |
| `NONE`  | — (local development) |

OAuth uses the client-credentials grant. Tokens are cached in memory and
refreshed 30 seconds before expiry. Set `CAMUNDA_OAUTH_CACHE_DIR` to persist
them across process restarts.

When `CAMUNDA_AUTH_STRATEGY` is unset, `BEARER` is chosen only if
`CAMUNDA_BEARER_TOKEN` is the sole credential; OAuth and Basic credentials
take precedence. `BEARER` without a token is a `ConfigException` when the
client is created.

### Connecting to a remote Nano (>= 0.16.0)

Nano 0.16.0 and later listen on loopback only unless started with
`NANOBPM_API_TOKEN`; remote peers must then send that token as a bearer
token on every request (REST and the `/v2/topology` probe):

```bash
# server
# start Nano with NANOBPM_API_TOKEN=s3cret in its environment
# client
export CAMUNDA_REST_ADDRESS=https://nano.example.com:8080
export CAMUNDA_AUTH_STRATEGY=BEARER   # optional: inferred from the token
export CAMUNDA_BEARER_TOKEN=s3cret
```

## Custom HTTP headers

Attach custom headers to every API request — for example an API-gateway key
or a correlation ID — either from the environment
(`CAMUNDA_DEFAULT_HEADERS='{"X-Api-Key":"…"}'`) or programmatically:

<!-- snippet-source: examples/readme.d | regions: CustomHeaders -->

```d
import camunda;

// Env: CAMUNDA_DEFAULT_HEADERS='{"X-Api-Key":"…"}' — or programmatically:
auto client = CamundaClient.create(
    CamundaOptions.create
        .withHeader("X-Api-Key", "my-gateway-key")
        .withHeader("X-Correlation-Id", "req-42"),
);
```

Custom headers are applied **last** and merged case-insensitively (no
duplicate header lines), so they may replace the SDK's own `Authorization`
header — matching c8ctl. A custom `Content-Type` overrides even the request
body's default: for a multipart body you must then preserve the boundary
parameter yourself. They are **not** sent to the OAuth token endpoint.
Header values may be secrets: the SDK never logs them.

## Semantic keys

Identifiers are distinct types. `tryNew` validates the spec constraints;
`assumeExists` side-loads a value received out of band.

<!-- snippet-source: examples/readme.d | regions: SemanticKeys -->

```d
import camunda;

auto key = JobKey.tryNew("2251799813653498"); // validates pattern & length
assert(key.value == "2251799813653498");
// Side-load without validation:
auto loose = JobKey.assumeExists("123");
```

## Job workers

A worker keeps engine I/O and your code apart. The thread that calls `run`
dispatches: it sends the activation long poll and every complete, fail and
error call through the client's I/O thread without waiting on them, and
hands each job, already parsed, to a pool of handler threads. Handler
threads only run your handler and hand its `JobAction` back. `maxJobs` caps
how many jobs the worker holds at once (activated and not yet completed);
it activates more as soon as 25% of that capacity is free, asking only for
what fits. `threads` sets the most handler threads (default: 4 per CPU
core, at most `maxJobs`). That is enough for CPU-bound handlers; a handler
that blocks on I/O of its own (an HTTP call, a database) needs more, up to
one per job slot. More threads do not mean more engine connections: those
stay within the client's limit (`CAMUNDA_SDK_HTTP_MAX_CONNECTIONS`, default
16, plus its long polls, at most `CAMUNDA_SDK_HTTP_MAX_LONG_POLLS`, default 16). The pool is elastic: it
starts with `coreThreads` threads (default `min(2, threads)`), adds one whenever a job
arrives and no thread is free, and retires the extra threads once the pool
has not been fully busy for `idleTimeoutMs` (default 30 s). An idle worker
therefore holds only its core threads.
`worker.pool` reports the live, peak, spawned and retired thread counts. A handler that throws fails its job with one retry
fewer; a failed activation backs off: the first transient failure waits 1–2 s by default, later ones double up to a 60 s cap, and the poll interval is a floor. `stop()` (or
`job.stopWorker()`, or `worker.control.get.stop()` from another thread) ends
`run` after the jobs in hand finish; `worker.stats` counts what happened.
To shut down, stop the workers, then call `client.close()`: it ends any
request still in flight, refuses new ones, and returns once every I/O thread
the client started has exited. A program that returns from `main` without
calling `close` is covered too: the runtime's module destructor closes every
open client and joins its I/O thread (even one idling after its last request)
before druntime and libc tear the process down. A handler still running after a worker's
`shutdownTimeoutMs` is not waited for (it runs your code); its client calls
then fail with a `CamundaException`. At that timeout each job still held is
reported once in `worker.stats`: a command sent without an answer counts as
`outcomeUnknown`, a command waiting for a retry as `actionFailures`, and a
job still with its handler as `unaccounted`. No `failJob` follows any of them.

**Settling a job from inside the handler (behaviour change).** A handler can
send the job's terminal command itself with `job.complete(vars)`,
`job.complete(vars, result, businessId)`,
`job.fail(message, retries, backoffMs, vars)`, `job.throwError(code, message, vars)` or
`job.settle(action)`. Each records the command in the job's per-activation
command ledger before sending it. When the ledger holds a terminal command,
whatever its outcome (applied, rejected or unknown), the worker sends **no**
automatic command for that job: no complete when the handler returns, and no
`failJob` when it then throws. The skip is logged at debug level. Previously
the worker also sent the handler's returned action. Calls made directly
through `job.client` are not recorded. The worker counts the handler's
command in `worker.stats` when the handler finishes (also when its thread dies
with an `Error`); if the shutdown timeout runs out first, the job counts once,
as `unaccounted`, and a command the handler tries to send after that throws a
`CamundaException` without being sent. A command already in flight then is not
stopped: the transport may still retry it within its retry policy.

**A job is settled at most once, and never after its timeout.** Once a
command has settled the job (or may have), or the job's timeout has passed
(the engine may have given it to another worker), nothing more is sent for
it: `job.complete` and the others throw a `CamundaException`, and the
worker's own command is dropped with a warning and counted as
`actionFailures`. A handler that needs longer extends the timeout with
`updateJob` through `job.client`; the worker follows the new deadline. The
timeout is checked again right before the command's first send, after
authentication and any wait for a connection (with libcurl before 7.80, when
the transfer starts).

<!-- snippet-source: examples/readme.d | regions: JobWorker -->

```d
import camunda;

// Holds up to 20 jobs at once; handles them on up to 4 x cores threads
// (at most 20), while completions go out on the client's I/O thread.
auto worker = client.createJobWorker(
    JobWorkerConfig.create("payment-service")
        .maxJobs(20)
        .name("payment-worker"),
);

// The handler runs on the worker's threads: a function, not a closure.
worker.run((Job job) {
    import std.stdio : writeln;
    writeln("handling job ", job.key);
    return JobAction.completeWith(JSONValue(["paid": JSONValue(true)]));
});
```

Every job command carries the full request: `failJob` takes variables
(`JobAction.fail(message, retries, backoffMs, vars)`, `job.fail(...)`, or
throw `JobFailureException(message, retries, backoffMs, vars)`), a BPMN error
takes variables (`JobAction.bpmnError(code, message, vars)`,
`job.throwError(...)`, or throw `JobBpmnErrorException(code, message, vars)`),
and a completion takes a job result and a business id
(`.withResult(JobResult)`, `.withBusinessId(BusinessId)`). The worker only adds
the `jobLeaseToken`. Any other exception fails the job with its message and
`retries - 1`, and so does a returned `JobAction.fail(message)` that names no
retries.

<!-- snippet-source: examples/readme.d | regions: JobWorkerOutcomes -->

```d
import camunda;

auto worker = client.createJobWorker(JobWorkerConfig.create("payment-service"));
worker.run((Job job) {
    const amount = job.variables["amount"].integer;
    if (amount < 0) // a BPMN error, with variables for the catching event
        throw new JobBpmnErrorException("INVALID_AMOUNT", "negative amount",
            JSONValue(["rejectedAmount": JSONValue(amount)]));
    if (amount > 10_000) // fail with explicit retries, backoff and variables
        return JobAction.fail("limit exceeded", 0, 0, JSONValue(["needsReview": JSONValue(true)]));
    return JobAction.completeWith(JSONValue(["paid": JSONValue(true)]))
        .withBusinessId(BusinessId.assumeExists("payment-" ~ job.key));
});
```

Handlers can't capture local state (it would be shared across threads
unchecked). Pass it as a context argument instead; the compiler only accepts
sendable types:

<!-- snippet-source: examples/readme.d | regions: JobWorkerContext -->

```d
import camunda;

// Shared state goes in through a sendable context argument: immutable
// data, a `Chan`, or a `ThreadSafe` reference.
static immutable string[string] prices = ["basic": "10", "pro": "50"];
auto worker = client.createJobWorker(
    JobWorkerConfig.create("price-lookup").maxJobs(64).threads(8));
auto log = Chan!string.make;

worker.run((Job job, Chan!string log) {
    const plan = job.variables["plan"].str;
    log.put("priced " ~ job.key);
    if (plan == "stop") job.stopWorker(); // run returns once in-flight jobs finish
    return JobAction.completeWith(JSONValue(["price": JSONValue(prices.get(plan, "0"))]));
}, log);
```

A worker activates jobs for the tenants in `tenants(...)`; when none are
given, for those in `CAMUNDA_TENANT_IDS`, and else for the default tenant
(`CAMUNDA_DEFAULT_TENANT_ID`, or `<default>`). Set
`withTenantFilter(TenantFilterEnum.ASSIGNED)` to activate jobs for all
tenants assigned to the authenticated principal instead; no tenant ids are
sent then, even if some are configured. The filter needs Camunda 8.9 or later.

<!-- snippet-source: examples/readme.d | regions: JobWorkerTenants -->

```d
import camunda;

// Jobs of these tenants only.
auto twoTenants = client.createJobWorker(
    JobWorkerConfig.create("payment-service").tenants(["tenant-a", "tenant-b"]));

// Jobs of every tenant assigned to the authenticated principal.
auto allAssigned = client.createJobWorker(
    JobWorkerConfig.create("payment-service").withTenantFilter(TenantFilterEnum.ASSIGNED));
```

One `CamundaClient` is safe to use from many threads: authentication and
backpressure state are locked, and every request runs on the client's own
I/O thread, which drives libcurl's multi interface over a small pool of
keep-alive connections (at most `CAMUNDA_SDK_HTTP_MAX_CONNECTIONS`
requests in flight, default 16). Every request is admitted through the
transport pool (the contract's `transportPool` machine, as in the Ada SDK).
Long polls (job activation, process creation with `awaitCompletion`) go
through a second pool of the same machine with its own cap
(`CAMUNDA_SDK_HTTP_MAX_LONG_POLLS`, default 16), so they can never take the
slots job completions need. The caps bound calls in flight and the cached
connections (libcurl's `CURLMOPT_MAXCONNECTS`), not every open socket: an
unfenced job fail/error command uses a fresh connection, so the open sockets
can briefly exceed the caps. Job activations and process creations with
`awaitCompletion` each get `CAMUNDA_SDK_HTTP_MAX_LONG_POLLS` slots in a pool
of their own: an awaited creation holds its slot until the process completes,
and can never take the capacity job workers need to activate the jobs it waits
for (https://github.com/camunda/orchestration-cluster-api-dlang/issues/225). Over its cap a call waits in the SDK
(`CAMUNDA_SDK_HTTP_POOL_OVERFLOW=BLOCK`, up to
`CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS`, its request timeout or its latest send
time) or raises `BackpressureException` at once (`FAIL_FAST`), never in
libcurl's own queue. A synchronous call waits on its own thread; an
asynchronous one (`submitJson`, the worker) queues without blocking any
thread and is admitted when a slot frees. A new connection opens only when
every open one is busy; the rest are reused. The pool counts the
connections the HTTP backend actually opened and closed. Each `HttpResponse`
reports `queuedMs` (admission until its bytes are on the wire) and
`serverMs` (from then until the response), from libcurl's transfer timings.
Connection reuse for process creation and the timing split cover libcurl
only: on Windows (WinHTTP) a create always opens a new connection, and
`queuedMs` / `serverMs` stay 0. Reusing a connection for a create also
needs libcurl 7.80 or later (its pre-send hook rules out a hidden
re-send). With libcurl 7.68 to 7.79 every create opens a new HTTP/1.1
connection; the pool's cap still bounds them, but they are not reused. The connections and
file descriptors a client uses therefore do not grow with the number of
threads that send requests, and a slow engine link does not hold up
threads that are not waiting for a response. Hand the client to threads you
`spawn` yourself with `client.threadSafe`. The I/O thread starts with the
first request and exits after 5 s without one.

### Retries for job commands

Requests are retried on transient failures (429, 502, 503, 504, network
errors; see `CAMUNDA_SDK_HTTP_RETRY_*`). Job commands (`completeJob`,
`failJob`, `throwJobError`) follow their own rule, the same in every Camunda
SDK. It sorts a failed attempt into one of three classes:

- **not applied**: 429, 503, or the request was never sent (connection
  refused, DNS, TLS handshake);
- **unknown**: 504, 502, 500, a timeout, or a connection reset after the
  request was sent. The command may have been applied;
- **not found**: 404.

Whether a command is retried depends on whether it is **fenced by a job
lease token**. A job activated with a lease (`JobWorkerConfig.lease(true)`,
`withLease` on the activation) carries a `jobLeaseToken`; the SDK sends it
with that job's complete, fail and throw-error commands, from the worker and
from your own `client.completeJob(key)` / `failJob` / `throwJobError` calls
for a job the client's worker holds (leased jobs reject commands without
it). The engine applies a command only with the current token, so a retried
fenced command can never act on another worker's activation of the job.

| Command | Lease token present | No lease token |
|---|---|---|
| `completeJob` | Retry not applied and unknown | Retry not applied and unknown |
| `failJob` | Retry not applied and unknown | Retry not applied only (default); unknown per the switch below |
| `throwJobError` (BPMN error) | Retry not applied and unknown | Same as `failJob` |

`completeJob` is always safe to retry: the handler's work is done and the
command only reports it. If a retry lands after another worker re-activated
the job, it completes the job early and that worker gets 404, which is
ordinary at-least-once behaviour. An unfenced `failJob` or `throwJobError`
is different: once the lease has expired another worker may hold the job,
and a late retry would fail or error-throw *its* activation.

Retries back off with jitter and use the `CAMUNDA_SDK_HTTP_RETRY_*` attempt
limit. Their outcome:

- **404 on a retry** (any command): the first attempt landed, or the job is
  gone. Treated as done and logged at debug; counted in
  `worker.stats.doneOnRetry`.
- **409 on a retry of a fenced command**: the job was re-activated (the
  token is stale). Treated as done (superseded) and logged at info; counted
  in `worker.stats.doneOnRetry`.
- **Retries exhausted**: no `failJob` is sent (the engine is unreachable, so
  it would fail the same way). One warning is logged: "job <key>: <command>
  outcome unknown after N attempts; the job will time out and be
  re-activated".
- An unknown outcome that is not retried logs a warning ("outcome unknown;
  the job may have completed, otherwise it will time out and be
  re-activated") and counts `worker.stats.outcomeUnknown`. A 404 on a first
  attempt is logged as "job not found" and counted in
  `worker.stats.actionFailures`.
- **A definite failure** (a 4xx other than 404, 408, 409 and 429, such as 400 or
  403): the engine rejected the command, so it is not retried and no
  `failJob` follows. One warning is logged with the job key, the command
  and the status ("job <key>: <command> rejected with HTTP <status> (not
  applied, not retried); the job will time out and be re-activated"), and
  `worker.stats.actionFailures` is counted.

`failJob` is only for errors thrown by **your handler's own code**. When a
job command the SDK sends for the handler's job fails (including one the
handler sends itself through `job.client`), the worker never answers it with
`failJob` for that job; it leaves the job. A failing command for a
*different* job is an ordinary handler error.

**The switch: unfenced `failJob` / `throwJobError` after an unknown
outcome.** `CAMUNDA_JOB_COMMAND_RETRY_UNFENCED` (or
`JobWorkerConfig.jobCommandRetry(mode, marginMs)` per worker) takes:

- `off` (default): not retried. Jobs activated without `withLease` are
  unfenced, so by default their `failJob` behaviour is unchanged.
- `within-lease`: retried, but only up to the job's deadline minus
  `CAMUNDA_JOB_COMMAND_RETRY_LEASE_MARGIN_MS` (default 2000). The deadline
  is the earlier of the engine's `deadline` and activation sent + job
  timeout. Direct client calls retry this way only for a job the client's
  worker activated (its deadline is known). The latest send time is
  checked again right before the request goes out, using libcurl's
  pre-request hook (libcurl 7.80 or later). With an older libcurl these
  retries are not sent at all: the command ends as not sent.

**`within-lease` cannot guarantee exclusive ownership of the job.** Without
a lease token the engine does not check which activation a command belongs
to, so nothing stops an unfenced retry from landing on another worker's
activation. The deadline and margin are a local estimate only: the request
can sit in a proxy or the network past the deadline, the engine can time
the job out early or a clock can drift, and then the retry fails or
error-throws a job another worker now holds. The margin makes this less
likely; it does not rule it out. If you need that guarantee, activate
with `withLease` (fenced commands are rejected with 409 once the job is
re-activated) or keep the switch `off`.

The trade-off: `within-lease` gets a failed job (and its retry count and
backoff, or its BPMN error) to the engine sooner after a transient outage,
at the risk above; `off` never takes that risk, and leaves the job to time
out instead. Precedence: the worker's own setting, then the
client's explicit configuration (`CamundaOptions` / `fromEnv(overrides)`),
then the environment, then `off`.

**Handlers must be idempotent.** Under at-least-once delivery a handler can
run again for the same job: whenever a command's outcome stays unknown, the
job times out and is activated again.

### Memory tuning

Each handler thread costs about 0.25 MB of RSS, which the elastic pool only
pays under load. The D garbage collector's default heap growth adds more. A
library can't set the runtime's GC options for your program, so set them in
the application, either in code:

<!-- snippet-exempt: defines the program-wide rt_options symbol -->
```d
extern (C) __gshared string[] rt_options = [
    "gcopt=heapSizeFactor:1.1 minPoolSize:1 incPoolSize:1",
];
```

or on the command line with
`"--DRT-gcopt=heapSizeFactor:1.1 minPoolSize:1 incPoolSize:1"` (requires
`rt_cmdline_enabled`). In the SDK performance benchmarks (5 workers × 32
slots) this cut worker RSS from 60 MB to 47 MB with no measurable throughput
cost. `MALLOC_ARENA_MAX=2` and `gc:precise` made no difference.

## Unknown outcomes

`createProcessInstance` is not idempotent. When it fails with an HTTP 5xx
other than 503 (500, 502, 504, …), or a timeout or connection reset after the request was sent, the
instance may already exist, so the SDK does **not** resend it. The call
raises `OutcomeUnknownException` (a `CamundaException`, not an
`ApiException`; `status` is the HTTP status, or 0 for a network failure,
and `next` is the underlying error). Reconcile before you try again, for
example by searching for the instance. Failures before the request was
sent are still retried with backoff; 429 and 503 fail fast (see
"Backpressure on initiating calls").

To resend after an unknown outcome anyway (within the normal attempt
budget, `CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS`), turn on
`retryUnknownOutcome`. It resends only a retryable failure (502, 504, a
timeout or reset after sending); a 500 or other 5xx still raises
`OutcomeUnknownException`. A duplicate instance can then be created.

- the client setting `CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME` (`true` / `false`,
  default `false`), from `CamundaOptions.create.withKey` or the environment;
- per call, which wins over both:
  `client.createProcessInstance(instruction, true)`, or
  `client.withRetryUnknownOutcome(true, () => ...)` for the calls a delegate makes.

## Backpressure on initiating calls

Initiating calls are `createProcessInstance`, `deployResources`,
`publishMessage` and `broadcastSignal`. Each failed attempt is handled by
the kind of failure:

- **429 or 503, option off (the default):** the SDK stops at once, with no
  backoff and no further attempt. This is the only case where the SDK skips
  the retry backoff.
- **429 or 503, option on:** the SDK waits the normal backoff and tries
  again, up to the attempt budget (`CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS`).
- **Any other failure** follows the call's usual retry rule whatever the
  option says (for example a connection error before sending is retried
  with backoff; for `createProcessInstance` an unknown outcome follows
  `CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME`).

When the call stops, what it raises depends only on the attempts made:

- if any attempt of `createProcessInstance` had an unknown outcome, it
  raises `OutcomeUnknownException`, even when the last attempt was a 429
  or 503;
- otherwise, if the last attempt was answered 429 or 503 (the option is
  off, or the budget ran out on a 429 or 503), it raises
  `BackpressureException`;
- otherwise (the budget ran out on another failure) it raises that
  failure, usually an `ApiException`.

`BackpressureException` is a `CamundaException`, not an `ApiException`.
`status` is 429 or 503 from the last attempt, `attempts` the attempts made
(including any that failed before the request was sent), and `next` the
underlying `ApiException`. `status == 0` means the SDK's own queue refused
the call and nothing was sent. The 429 / 503 says only that the last
attempt was not applied: libcurl can resend a POST on a reused connection
within one SDK attempt, and earlier attempts may have ended otherwise, so
resending can duplicate the effect (for example a published message).
Your application decides when to resend.

Initiating calls are outside the client's adaptive admission control
(`CAMUNDA_SDK_BACKPRESSURE_PROFILE`): they never wait for one of its permits,
and their 429 / 503 answers do not lower its limit. To cap them, set
`CAMUNDA_SDK_INITIATION_MAX_IN_FLIGHT` (default `0`: no cap). A call over the
cap raises `BackpressureException` with `status == 0`, or, with
`CAMUNDA_SDK_INITIATION_OVERFLOW=BLOCK`, first waits up to
`CAMUNDA_SDK_INITIATION_MAX_WAIT_MS` for another one to finish.

To have the SDK retry 429 / 503 with the normal backoff and budget
(`CAMUNDA_SDK_HTTP_RETRY_*`), turn on `retryInitiationBackpressure`:

- the client setting `CAMUNDA_SDK_INITIATION_RETRY_BACKPRESSURE`
  (`true` / `false`, default `false`), from `CamundaOptions.create.withKey`
  or the environment;
- per call, which wins over both:
  `client.withRetryInitiationBackpressure(true, () => ...)` for the calls a
  delegate makes.

Other calls, job commands and job activation keep their retry rules, and
unknown outcomes of `createProcessInstance` keep theirs (see "Unknown outcomes").

## Eventual consistency

Reads against secondary storage may lag a write. `eventual` polls until the
read succeeds (retrying 404s) or the timeout elapses.

<!-- snippet-source: examples/readme.d | regions: EventualConsistency -->

```d
import camunda;

auto key = ProcessInstanceKey.assumeExists("2251799813685249");
auto instance = client.eventual(ConsistencyOptions.init, {
    return client.getProcessInstance(key);
});
```

## Configuration reference

<!-- BEGIN_CONFIG_REFERENCE -->

| Variable | Default | Description |
| --- | --- | --- |
| `CAMUNDA_REST_ADDRESS` | `http://localhost:8080` | Cluster REST endpoint. `/v2` is appended automatically when absent. |
| `ZEEBE_REST_ADDRESS` | — | Legacy alias for `CAMUNDA_REST_ADDRESS` (used only when the latter is unset). |
| `CAMUNDA_REST_ADDRESS_EXACT` | `false` | Disable the automatic `/v2` suffix so `CAMUNDA_REST_ADDRESS` is used as the base path. |
| `CAMUNDA_AUTH_STRATEGY` | — | `NONE`, `BASIC`, `OAUTH`, or `BEARER`. Auto-detected from the supplied credentials when unset. |
| `CAMUNDA_CLIENT_ID` | — | OAuth client id. |
| `CAMUNDA_CLIENT_SECRET` | — | OAuth client secret. |
| `CAMUNDA_CLIENT_AUTH_CLIENTID` | — | Legacy alias for `CAMUNDA_CLIENT_ID`. |
| `CAMUNDA_CLIENT_AUTH_CLIENTSECRET` | — | Legacy alias for `CAMUNDA_CLIENT_SECRET`. |
| `CAMUNDA_OAUTH_URL` | `https://login.cloud.camunda.io/oauth/token` | OAuth token endpoint. |
| `CAMUNDA_TOKEN_AUDIENCE` | `zeebe.camunda.io` | OAuth token audience. |
| `CAMUNDA_OAUTH_SCOPE` | — | Optional OAuth scope. |
| `CAMUNDA_OAUTH_CACHE_DIR` | — | Directory for the on-disk OAuth token cache. Unset disables disk caching. |
| `CAMUNDA_BASIC_AUTH_USERNAME` | — | Basic-auth username. |
| `CAMUNDA_BASIC_AUTH_PASSWORD` | — | Basic-auth password. |
| `CAMUNDA_BEARER_TOKEN` | — | Static bearer token sent as `Authorization: Bearer <token>` (strategy `BEARER`). A secret. |
| `CAMUNDA_DEFAULT_TENANT_ID` | — | Default tenant id applied to tenant-aware operations (alias `CAMUNDA_TENANT_ID`). |
| `CAMUNDA_DEFAULT_HEADERS` | — | Custom headers sent with every API request, as a JSON object of header name to value (`{"X-Api-Key":"…"}`). Applied last, merged case-insensitively (may replace `Authorization` — and even `Content-Type`; for a multipart body you must then preserve the boundary parameter yourself); never sent to the OAuth token endpoint. Values may be secrets. |
| `CAMUNDA_TENANT_ID` | — | Alias for `CAMUNDA_DEFAULT_TENANT_ID`. |
| `CAMUNDA_TENANT_IDS` | — | Comma-separated default tenant ids (e.g. for job activation). |
| `CAMUNDA_SDK_BACKPRESSURE_PROFILE` | `BALANCED` | `BALANCED`, `CONSERVATIVE`, `AGGRESSIVE`, or `LEGACY` (observe-only). |
| `CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS` | `3` | Total HTTP attempts for transient failures (429, 502, 503, 504, network). |
| `CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS` | `100` | Base backoff delay, in milliseconds. |
| `CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS` | `2000` | Backoff cap, in milliseconds. |
| `CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME` | `false` | `true` (also `1`, `on`, `yes`) or `false` (also anything else): whether `createProcessInstance` is resent (within the attempt budget) after an unknown outcome (a 5xx other than 503, a timeout or reset after sending). Off: it raises `OutcomeUnknownException` after one attempt. On: only 502, 504 and a timeout or reset after sending are resent; 500, 501 and 505 still raise it. A per-call override wins (see "Unknown outcomes"). |
| `CAMUNDA_SDK_INITIATION_RETRY_BACKPRESSURE` | `false` | `true` (also `1`, `on`, `yes`) or `false` (also anything else): whether an initiating call (`createProcessInstance`, `deployResources`, `publishMessage`, `broadcastSignal`) answered 429 or 503 is retried with the `CAMUNDA_SDK_HTTP_RETRY_*` backoff and budget. Off: a 429 or 503 stops the call with no backoff and raises `BackpressureException` (or `OutcomeUnknownException` if an earlier `createProcessInstance` attempt had an unknown outcome). A per-call override wins (see "Backpressure on initiating calls"). |
| `CAMUNDA_SDK_INITIATION_MAX_IN_FLIGHT` | `0` | Most initiating calls (`createProcessInstance`, `deployResources`, `publishMessage`, `broadcastSignal`) in flight at once. `0`, a negative or an unreadable value turns the limiter off. |
| `CAMUNDA_SDK_INITIATION_OVERFLOW` | `FAIL_FAST` | What an initiating call does at that cap: `FAIL_FAST` raises `BackpressureException` (`status == 0`, nothing sent), `BLOCK` waits for a free place. Any other value means `FAIL_FAST`. |
| `CAMUNDA_SDK_INITIATION_MAX_WAIT_MS` | `0` | With `BLOCK`: how long an initiating call waits before it raises `BackpressureException`. |
| `CAMUNDA_SDK_HTTP_MAX_CONNECTIONS` | `16` | Most requests a client has in flight at once (they run on its I/O thread), which bounds its connections however many threads use it. Job activation long polls and process creations with `awaitCompletion` are admitted by a second pool (`CAMUNDA_SDK_HTTP_MAX_LONG_POLLS`), so they never hold back a job completion. It is the transport pool's admission cap: the pool opens at most this many keep-alive connections and reuses them. |
| `CAMUNDA_SDK_HTTP_MAX_LONG_POLLS` | `16` | Most job activation long polls, and separately most process creations with `awaitCompletion`, a client has in flight at once. They are admitted by their own transport pool, with the same overflow policy and wait, so they never take the slots of `CAMUNDA_SDK_HTTP_MAX_CONNECTIONS`. The caps bound calls in flight and the cached connections (libcurl's `CURLMOPT_MAXCONNECTS`), not every open socket: an unfenced job fail/error command uses a fresh connection, so the open sockets can briefly exceed the caps. Job activations and awaited creations each get this many slots in a pool of their own: a creation with `awaitCompletion` holds its slot until the process completes, and can never take the capacity job workers need to activate the jobs it waits for (https://github.com/camunda/orchestration-cluster-api-dlang/issues/225). |
| `CAMUNDA_SDK_HTTP_POOL_OVERFLOW` | `BLOCK` | `BLOCK` or `FAIL_FAST`: what a call does when its pool is full (`CAMUNDA_SDK_HTTP_MAX_CONNECTIONS` calls, or `CAMUNDA_SDK_HTTP_MAX_LONG_POLLS` long polls, already in flight). `BLOCK` waits in the SDK for a free slot (up to `CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS`, its request timeout or its latest send time); an asynchronous call queues without blocking any thread. `FAIL_FAST` raises `BackpressureException` (status 0, nothing sent) at once. |
| `CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS` | `30000` | With `BLOCK`: how long a call waits for a free slot before it raises `BackpressureException`, in milliseconds (0 to 600000). |
| `CAMUNDA_SDK_EVENTUAL_POLL_DEFAULT_MS` | `10000` | Default overall timeout for `eventual` polling, in milliseconds. |
| `CAMUNDA_SDK_LOG_LEVEL` | `info` | `off`, `error`, `warn`, `info`, `debug`, or `trace`. |
| `CAMUNDA_WORKER_TIMEOUT` | `60000` | Default job activation timeout, in milliseconds. |
| `CAMUNDA_WORKER_MAX_CONCURRENT_JOBS` | `32` | Default most jobs a worker holds (and, unless `threads` is set, handles in parallel) at once. |
| `CAMUNDA_WORKER_REQUEST_TIMEOUT` | `10000` | Default long-poll request timeout, in milliseconds. |
| `CAMUNDA_WORKER_NAME` | `d-sdk-worker` | Default worker name reported when activating jobs. |
| `CAMUNDA_WORKER_STARTUP_JITTER_MAX_SECONDS` | `0` | Maximum random startup delay before the first poll, in seconds. |
| `CAMUNDA_JOB_COMMAND_RETRY_UNFENCED` | `off` | `off` or `within-lease`: whether `failJob` / `throwError` without a job lease token are retried after an unknown outcome, until the job's deadline minus the margin. `within-lease` cannot guarantee exclusive ownership of the job (see "Retries for job commands"). |
| `CAMUNDA_JOB_COMMAND_RETRY_LEASE_MARGIN_MS` | `2000` | With `within-lease`, stop retrying this many milliseconds before the job's deadline. |
| `CAMUNDA_MTLS_CERT` | — | Inline PEM client certificate. |
| `CAMUNDA_MTLS_KEY` | — | Inline PEM client private key. |
| `CAMUNDA_MTLS_CA` | — | Inline PEM CA bundle. |
| `CAMUNDA_MTLS_CERT_PATH` | — | Path to the client certificate for mutual TLS. |
| `CAMUNDA_MTLS_KEY_PATH` | — | Path to the client private key for mutual TLS. |
| `CAMUNDA_MTLS_CA_PATH` | — | Path to the CA bundle used to verify the server certificate. It replaces the system trust store (as curl's CA file does). |
| `CAMUNDA_MTLS_KEY_PASSPHRASE` | — | Passphrase protecting the mTLS client key, if any (encrypted PKCS#8). |
| `CAMUNDA_TLS_KEYSTORE_PATH` | — | PKCS#12 (.p12/.pfx) file holding the client certificate and key; instead of CAMUNDA_MTLS_CERT/KEY. |
| `CAMUNDA_TLS_KEYSTORE_PASSWORD` | — | Password of CAMUNDA_TLS_KEYSTORE_PATH. |
| `CAMUNDA_TLS_REVOCATION_HARD_FAIL` | `false` | Opt-in: refuse a server certificate whose revocation status is unknown or offline (no reachable CRL/OCSP). Default is soft-fail; a revoked certificate always fails. Applies to WinHTTP (Windows); libcurl backends do not fetch CRLs/OCSP. |

<!-- END_CONFIG_REFERENCE -->

## Post-quantum TLS

The SDK sets no TLS version, key-exchange group, curve or cipher suite: the
platform's TLS library picks them. So whether a connection uses the hybrid
post-quantum key exchange `X25519MLKEM768` depends on that library, and on the
server offering it.

| Platform | TLS stack | Hybrid `X25519MLKEM768` |
| --- | --- | --- |
| Linux, BSD | libcurl + OpenSSL | OpenSSL 3.5 or later (on by default) |
| Linux, BSD | libcurl + GnuTLS | GnuTLS 3.8.9 or later, built with ML-KEM support (leancrypto or liboqs); a version check alone does not prove it |
| Linux, BSD | libcurl + other backends (wolfSSL, mbedTLS, rustls) | depends on the backend's version and defaults |
| macOS, system `/usr/bin/curl` libcurl | LibreSSL (3.3.x on current macOS) | not supported: that LibreSSL has no ML-KEM. Link a libcurl built on OpenSSL 3.5+ (e.g. Homebrew `curl`) |
| Windows | WinHTTP / SChannel | only on Windows releases whose SChannel offers ML-KEM hybrids; older releases negotiate classical X25519/ECDHE |

To check what your runtime uses:

- libcurl backend: `curl -V` (the TLS library and version are on the first
  line) for the libcurl the program loads.
- Server support: `openssl s_client -connect <host>:443 -groups X25519MLKEM768`
  (OpenSSL 3.5+) shows `Negotiated TLS1.3 group: X25519MLKEM768` when the
  server supports it. This is a separate client, so it does not prove what the
  SDK's own connection negotiates.
- SDK connection: capture the SDK's handshake (Wireshark, or `SSLKEYLOGFILE`
  where your TLS library honours it) and look at the `key_share` extension of
  the **ServerHello** (the group the server selected; the ClientHello only
  lists what was offered). This is the only check that covers your libcurl's
  build-time options and defaults.

`scripts/check-safe.sh` fails the build if SDK code pins TLS versions, groups,
curves or cipher suites, since a pinned list would silently disable the hybrid.
If you configure TLS yourself (for example a custom OpenSSL configuration file
with `Groups` / `CipherSuites`, a libcurl built with restricted defaults, or a
Windows TLS cipher-suite / curve policy), a pinned list can disable post-quantum
key exchange the same way; keep `X25519MLKEM768` in any group list you set.

### Key and CA recommendations (CNSA 1.0)

For mTLS client keys and for private CAs, use **ECDSA P-384 or RSA-3072 and up**
(CNSA 1.0). Google Chrome stops trusting TLS chains with an ECDSA P-256 CA key
from 2027-03-15, and P-256 is best treated as near end of life. To make one:

```bash
# ECDSA P-384:
openssl ecparam -name secp384r1 -genkey -noout -out client.key
# or, instead, RSA-3072:
# openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out client.key
```

The SDK enforces none of this, so it keeps connecting to every Camunda 8
cluster (SaaS and Self-Managed) whatever chain the server presents, P-256
included:

- it pins no TLS version, key-exchange group, signature algorithm or cipher
  suite (see above), so the hybrid post-quantum key exchange `X25519MLKEM768`
  can be negotiated when both ends support it (the peers' group preferences
  still decide; check the negotiated group as described above);
- when the mTLS client certificate (`CAMUNDA_MTLS_CERT[_PATH]`) has an EC P-256
  key or an RSA key under 3072 bits, it logs one warning naming the key type
  and uses the certificate anyway. A PKCS#12 keystore is not inspected.

## Safety

Every module is `@safe`. Escapes live in `runtime/source/camunda/safeio.d` (and three
libcurl / JSON / Base64 wrappers) and are budgeted by `scripts/check-safe.sh`.
The build uses `-preview=dip1000` and `-preview=nosharedaccess` and keeps
bounds checks on in release.

See `AGENTS.md` for the contributor contract.

## API reference

Generated from the bundled spec (do not edit by hand):

- [API reference](docs/api-reference.md) — every REST operation on `CamundaClient`
- [Semantic types](docs/semantic-types.md) — every domain key and its constraints

## Regenerating the client

The spec comes from [camunda/camunda](https://github.com/camunda/camunda)
(`zeebe/gateway-protocol/src/main/proto/v2`), fetched and bundled by
[camunda-schema-bundler](https://www.npmjs.com/package/camunda-schema-bundler),
the same tool and pipeline as the JS SDK. The bundled spec is committed, so
only fetching a new spec needs Node.js. The generator and every repository
check are D programs in `scripts/`, run by dub with the toolchain above:

```sh
npm install                           # Node.js: only for make generate / bundle-spec
make generate                         # bundle from camunda/camunda main, then generate
SPEC_REF=<branch|tag|sha> make generate
make generate-local                   # regenerate from the committed bundle only
make test
```

`main` tracks camunda/camunda `main`; `stable/N` tracks `stable/8.N`. Each
release re-bundles and commits any drift as `fix(gen): regenerate artifacts`.
`source/camunda/generated/` is never hand-edited.

## API compatibility

`stable/N` branches publish `N.x` releases, and a release must not break code
that compiled against an earlier `N.x`. `main` publishes `-alpha` prereleases
and makes no compatibility promise.

`scripts/api-compat.d` extracts the public API of the `camunda` packages
(root, `:runtime`, `:openapi`) with `ldc2 -X` and compares it with a baseline.
These count as breaks:

- a public, protected or export symbol removed, renamed or made less visible
  (modules, structs, classes, interfaces, functions, variables, aliases,
  enums, enum members, templates)
- a changed function signature: parameter types or order, return type,
  `ref`/`scope`/`return`, or a removed default argument
- dropped function attributes (`@safe`, `pure`, `nothrow`, `@nogc`)
- a changed enum member value or enum base type, field or variable type, or
  alias target
- reordered or removed public struct fields (appending is fine), a changed
  template parameter list, specialisation or constraint, or a dropped base
  class or interface
- a class made `final` or `abstract`, or a new abstract (required) member on
  an existing interface or abstract class
- a public import that no longer re-exports a name, or a removed `mixin`
  invocation (its members disappear from the aggregate)

The API is compared for the host target and for Windows
(`x86_64-windows-msvc`), so `version (Windows)` declarations are covered.
Additions, and added attributes or default arguments (including template
parameter defaults), are not breaks.

- **Pull requests to `main` and `stable/**`**
  (`.github/workflows/api-compat.yml`) re-bundle the spec from upstream,
  regenerate, and compare the result with the newest published `vN.x.y`
  release of the major, so upstream spec drift is caught as well as the PR's
  own changes. A major with no `N.x` release yet (`main` during alphas, a
  freshly cut `stable/N`) passes with a notice.
- **Releases** from `stable/**` compare the commit about to be tagged,
  including regenerated code, with the last `N.x.y` release
  (`.github/workflows/publish.yml`).
- **Intended breaks:** copy the `<baseline tag> BREAK ...` lines into
  `api-compat-suppressions.txt` (without the ` [<target>]` suffix the entry
  covers every target; the tag limits the approval to that baseline release,
  and a changed or narrowed overload names the symbol's full new overload
  set, so any later change to that set, such as an added or narrowed
  overload, needs a new entry). Both the PR check and the release gate skip listed
  breaks and print them as `APPROVED`. A PR that changes the file needs the
  `breaking-change-approved` label. As a last resort, run the Publish
  workflow manually with `api_break_approved`.

Run it locally against any git ref (exit 1 means breaking changes):

```sh
make api-compat                      # against origin/main
make api-compat BASE=v11.0.0         # against a release
make api-compat BASE=origin/stable/11
```

## License

Apache-2.0.
