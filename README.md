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

The public API is **synchronous** (libcurl), like the PHP SDK.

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
  Each client runs its requests on one I/O thread over a keep-alive pool of at most
  `CAMUNDA_SDK_HTTP_MAX_CONNECTIONS` connections; that thread uses `curl_multi_poll` and
  `curl_multi_wakeup`, so an older libcurl fails to load the program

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

This is the `stable/10` line: **10.x** releases for Camunda 8.10, generated from
camunda/camunda `stable/8.10`. `main` publishes `11.0.0-alpha.N` prereleases for 8.11.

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

Every release is a git tag (`vX.Y.Z`) with a
[GitHub Release](https://github.com/camunda/orchestration-cluster-api-dlang/releases);
the registry picks new tags up automatically.

To build against an unreleased commit, check the branch out and register it
locally (it then overrides the registry version for matching constraints):

```sh
git clone -b stable/10 https://github.com/camunda/orchestration-cluster-api-dlang.git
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
| `NONE`  | — (local development) |

OAuth uses the client-credentials grant. Tokens are cached in memory and
refreshed 30 seconds before expiry. Set `CAMUNDA_OAUTH_CACHE_DIR` to persist
them across process restarts.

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

<<<<<<< HEAD
=======
A worker keeps engine I/O and your code apart. The thread that calls `run`
dispatches: it sends the activation long poll and every complete, fail and
error call through the client's I/O thread without waiting on them, and
hands each job, already parsed, to a pool of handler threads. Handler
threads only run your handler and hand its `JobAction` back. `maxJobs` caps
how many jobs the worker holds at once (activated and not yet completed);
it activates more as soon as 30% of that capacity is free, asking only for
what fits. `threads` sets the most handler threads (default: 4 per CPU
core, at most `maxJobs`). That is enough for CPU-bound handlers; a handler
that blocks on I/O of its own (an HTTP call, a database) needs more, up to
one per job slot. More threads do not mean more engine connections: those
stay within the client's limit (`CAMUNDA_SDK_HTTP_MAX_CONNECTIONS`, default
16, plus one activation long poll per running worker). The pool is elastic: it
starts with `coreThreads` threads (default `min(2, threads)`), adds one whenever a job
arrives and no thread is free, and retires the extra threads once the pool
has not been fully busy for `idleTimeoutMs` (default 30 s). An idle worker
therefore holds only its core threads.
`worker.pool` reports the live, peak, spawned and retired thread counts. A handler that throws fails its job with one retry
fewer; failed activations back off from 50 ms to 5 s. `stop()` (or
`job.stopWorker()`, or `worker.control.get.stop()` from another thread) ends
`run` after the jobs in hand finish; `worker.stats` counts what happened.
To shut down, stop the workers, then call `client.close()`: it ends any
request still in flight, refuses new ones, and returns once every I/O thread
the client started has exited. A handler still running after a worker's
`shutdownTimeoutMs` is not waited for (it runs your code); its client calls
then fail with a `CamundaException`.

>>>>>>> b2f9a22 (fix: join SDK I/O threads on close and bound shutdown tests (#80))
<!-- snippet-source: examples/readme.d | regions: JobWorker -->

```d
import camunda;

auto worker = client.createJobWorker(
    JobWorkerConfig.create("payment-service")
        .maxJobs(20)
        .name("payment-worker"),
);

worker.run((Job job) {
    import std.stdio : writeln;
    writeln("handling job ", job.key);
    return JobAction.completeWith(JSONValue(["paid": JSONValue(true)]));
});
```

`run` with a delegate is the serial 10.x loop: one batch at a time, each job
handled on the calling thread. `run` with a plain function (`JobHandler`)
uses a handler thread pool: the worker holds up to `maxJobs` jobs at once,
activates more as soon as capacity frees up, sends every engine call through
the client's I/O thread, and counts its activity in `stats`.

<!-- snippet-source: examples/readme.d | regions: PooledJobWorker -->

```d
import camunda;

static JobAction handle(Job job)
{
    // Runs on a handler thread; `job.client` makes further calls.
    return JobAction.completeWith(JSONValue(["paid": JSONValue(true)]));
}

auto worker = client.createJobWorker(
    JobWorkerConfig.create("payment-service")
        .maxJobs(64)  // jobs held at once (in-flight capacity)
        .threads(16), // handler threads
);
worker.run(&handle); // until worker.stop() / worker.control.get.stop()
auto stats = worker.stats; // activated, completed, failed, activationFailures, ...
```

### Retries for job commands

Requests are retried on transient failures (429, 502, 503, 504, network
errors; see `CAMUNDA_SDK_HTTP_RETRY_*`). Job commands (`completeJob`,
`failJob`, `throwJobError`) are the exception, because they are not
idempotent: a command that was applied but whose response was lost gets
404 when it is sent again.

- A job command is retried only when the server says it was **not applied**
  (429, 503) or the request was never sent (connection refused, DNS, TLS
  handshake). This applies to direct calls and to the worker, and the
  attempts are counted in one place.
- On 504, 502, 500, a read timeout or a connection reset after sending, the
  outcome is unknown and the command is **not** retried. The worker sends no
  `failJob` after it: it logs a warning ("outcome unknown; the job may have
  completed, otherwise it will time out and be re-activated"), frees the slot
  and counts `worker.stats.outcomeUnknown`. If the command was not applied,
  the job times out and is activated again.
- A 404 on a job command is logged as "job not found (already completed,
  failed or timed out)" and counted in `worker.stats.actionFailures`.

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
| `CAMUNDA_AUTH_STRATEGY` | — | `NONE`, `BASIC`, or `OAUTH`. Auto-detected from the supplied credentials when unset. |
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
| `CAMUNDA_DEFAULT_TENANT_ID` | — | Default tenant id (alias `CAMUNDA_TENANT_ID`). When unset, `<default>` is sent. Applied as `tenantId` when omitted on createProcessInstance, publishMessage, correlateMessage, broadcastSignal, evaluateDecision, evaluateExpression, evaluateConditionals and deployments, and as `tenantIds` on activateJobs/workers when `CAMUNDA_TENANT_IDS` is unset. |
| `CAMUNDA_DEFAULT_HEADERS` | — | Custom headers sent with every API request, as a JSON object of header name to value (`{"X-Api-Key":"…"}`). Applied last, merged case-insensitively (may replace `Authorization` — and even `Content-Type`; for a multipart body you must then preserve the boundary parameter yourself); never sent to the OAuth token endpoint. Values may be secrets. |
| `CAMUNDA_TENANT_ID` | — | Alias for `CAMUNDA_DEFAULT_TENANT_ID`. |
| `CAMUNDA_TENANT_IDS` | — | Comma-separated tenant ids sent as `tenantIds` on activateJobs/workers when none are given (falls back to the default tenant). |
| `CAMUNDA_SDK_BACKPRESSURE_PROFILE` | `BALANCED` | `BALANCED`, `CONSERVATIVE`, `AGGRESSIVE`, or `LEGACY` (observe-only). |
| `CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS` | `3` | Total HTTP attempts for transient failures (429, 502, 503, 504, network). |
| `CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS` | `100` | Base backoff delay, in milliseconds. |
| `CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS` | `2000` | Backoff cap, in milliseconds. |
| `CAMUNDA_SDK_HTTP_MAX_CONNECTIONS` | `16` | Most requests a client has in flight at once (they run on its I/O thread over keep-alive connections), which bounds its connections. Job activation long polls and process creations with `awaitCompletion` come on top. |
| `CAMUNDA_SDK_EVENTUAL_POLL_DEFAULT_MS` | `10000` | Default overall timeout for `eventual` polling, in milliseconds. |
| `CAMUNDA_SDK_LOG_LEVEL` | `info` | `off`, `error`, `warn`, `info`, `debug`, or `trace`. |
| `CAMUNDA_WORKER_TIMEOUT` | `60000` | Default job activation timeout, in milliseconds. |
| `CAMUNDA_WORKER_MAX_CONCURRENT_JOBS` | `32` | Default maximum number of jobs a worker activates at once. |
| `CAMUNDA_WORKER_REQUEST_TIMEOUT` | `10000` | Default long-poll request timeout, in milliseconds. |
| `CAMUNDA_WORKER_NAME` | `d-sdk-worker` | Default worker name reported when activating jobs. |
| `CAMUNDA_WORKER_STARTUP_JITTER_MAX_SECONDS` | `0` | Maximum random startup delay before the first poll, in seconds. |
| `CAMUNDA_MTLS_CERT` | — | Inline PEM client certificate. |
| `CAMUNDA_MTLS_KEY` | — | Inline PEM client private key. |
| `CAMUNDA_MTLS_CA` | — | Inline PEM CA bundle. |
| `CAMUNDA_MTLS_CERT_PATH` | — | Path to the client certificate for mutual TLS. |
| `CAMUNDA_MTLS_KEY_PATH` | — | Path to the client private key for mutual TLS. |
| `CAMUNDA_MTLS_CA_PATH` | — | Path to the CA bundle used to verify the server certificate. |
| `CAMUNDA_MTLS_KEY_PASSPHRASE` | — | Passphrase protecting the mTLS client key, if any. |

<!-- END_CONFIG_REFERENCE -->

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
the same tool and pipeline as the JS SDK:

```sh
npm install
make generate                         # bundle from camunda/camunda main, then generate
SPEC_REF=<branch|tag|sha> make generate
make generate-local                   # regenerate from the committed bundle only
make test
```

`main` tracks camunda/camunda `main`; `stable/N` tracks `stable/8.N`. Each
release re-bundles and commits any drift as `fix(gen): regenerate artifacts`.
`source/camunda/generated/` is never hand-edited.

## License

Apache-2.0.
