/+ dub.sdl:
name "generate-config-reference"
targetPath ".dub/bin"
+/
/**
Generate / check the configuration reference table in README.md.

The table is the single source of truth for supported CAMUNDA_* variables
(kept here next to the resolver in runtime/source/camunda/config.d). Injected between
<!-- BEGIN_CONFIG_REFERENCE --> and <!-- END_CONFIG_REFERENCE -->.

Usage:
    dub run -q --single scripts/generate-config-reference.d
    dub run -q --single scripts/generate-config-reference.d -- --check
*/
module generate_config_reference;

import std.algorithm : canFind;
import std.array : join;
import std.file : readText, write;
import std.path : buildPath, dirName;
import std.stdio : stderr, writeln;
import std.string : indexOf;

enum BEGIN = "<!-- BEGIN_CONFIG_REFERENCE -->";
enum END = "<!-- END_CONFIG_REFERENCE -->";

struct Var
{
    string name, defaultValue, description;
}

// Mirrors CamundaConfig.resolve / the JS SCHEMA. Keep in lockstep with
// runtime/source/camunda/config.d — the --check gate fails the README if this table
// is not what is published.
immutable Var[] CONFIG_REFERENCE = [
    Var("CAMUNDA_REST_ADDRESS", "http://localhost:8080",
        "Cluster REST endpoint. `/v2` is appended automatically when absent."),
    Var("ZEEBE_REST_ADDRESS", "",
        "Legacy alias for `CAMUNDA_REST_ADDRESS` (used only when the latter is unset)."),
    Var("CAMUNDA_REST_ADDRESS_EXACT", "false",
        "Disable the automatic `/v2` suffix so `CAMUNDA_REST_ADDRESS` is used as the base path."),
    Var("CAMUNDA_AUTH_STRATEGY", "",
        "`NONE`, `BASIC`, `OAUTH`, or `BEARER`. Auto-detected from the supplied credentials when unset."),
    Var("CAMUNDA_CLIENT_ID", "", "OAuth client id."),
    Var("CAMUNDA_CLIENT_SECRET", "", "OAuth client secret."),
    Var("CAMUNDA_CLIENT_AUTH_CLIENTID", "", "Legacy alias for `CAMUNDA_CLIENT_ID`."),
    Var("CAMUNDA_CLIENT_AUTH_CLIENTSECRET", "", "Legacy alias for `CAMUNDA_CLIENT_SECRET`."),
    Var("CAMUNDA_OAUTH_URL", "https://login.cloud.camunda.io/oauth/token",
        "OAuth token endpoint."),
    Var("CAMUNDA_TOKEN_AUDIENCE", "zeebe.camunda.io", "OAuth token audience."),
    Var("CAMUNDA_OAUTH_SCOPE", "", "Optional OAuth scope."),
    Var("CAMUNDA_OAUTH_CACHE_DIR", "",
        "Directory for the on-disk OAuth token cache. Unset disables disk caching."),
    Var("CAMUNDA_BASIC_AUTH_USERNAME", "", "Basic-auth username."),
    Var("CAMUNDA_BASIC_AUTH_PASSWORD", "", "Basic-auth password."),
    Var("CAMUNDA_BEARER_TOKEN", "",
        "Static bearer token sent as `Authorization: Bearer <token>` (strategy `BEARER`). A secret."),
    Var("CAMUNDA_DEFAULT_TENANT_ID", "",
        "Default tenant id applied to tenant-aware operations (alias `CAMUNDA_TENANT_ID`)."),
    Var("CAMUNDA_DEFAULT_HEADERS", "",
        "Custom headers sent with every API request, as a JSON object of header name to value "
        ~ "(`{\"X-Api-Key\":\"…\"}`). Applied last, merged case-insensitively (may replace "
        ~ "`Authorization` — and even `Content-Type`; for a multipart body you must then "
        ~ "preserve the boundary parameter yourself); never "
        ~ "sent to the OAuth token endpoint. Values may be secrets."),
    Var("CAMUNDA_TENANT_ID", "", "Alias for `CAMUNDA_DEFAULT_TENANT_ID`."),
    Var("CAMUNDA_TENANT_IDS", "",
        "Comma-separated default tenant ids (e.g. for job activation)."),
    Var("CAMUNDA_SDK_BACKPRESSURE_PROFILE", "BALANCED",
        "`BALANCED`, `CONSERVATIVE`, `AGGRESSIVE`, or `LEGACY` (observe-only)."),
    Var("CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS", "3",
        "Total HTTP attempts for transient failures (429, 502, 503, 504, network)."),
    Var("CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS", "100", "Base backoff delay, in milliseconds."),
    Var("CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS", "2000", "Backoff cap, in milliseconds."),
    Var("CAMUNDA_SDK_RETRY_UNKNOWN_OUTCOME", "false",
        "`true` (also `1`, `on`, `yes`) or `false` (also anything else): whether `createProcessInstance` is resent (within the attempt budget) after an unknown "
        ~ "outcome (a 5xx other than 503, a timeout or reset after sending). Off: it raises `OutcomeUnknownException` "
        ~ "after one attempt. On: only 502, 504 and a timeout or reset after sending are resent; 500, 501 and 505 still raise it. A per-call override wins (see \"Unknown outcomes\")."),
    Var("CAMUNDA_SDK_INITIATION_RETRY_BACKPRESSURE", "false",
        "`true` (also `1`, `on`, `yes`) or `false` (also anything else): whether an initiating call (`createProcessInstance`, `deployResources`, "
        ~ "`publishMessage`, `broadcastSignal`) answered 429 or 503 is retried with the "
        ~ "`CAMUNDA_SDK_HTTP_RETRY_*` backoff and budget. Off: a 429 or 503 stops the call with no backoff and raises "
        ~ "`BackpressureException` (or `OutcomeUnknownException` if an earlier `createProcessInstance` attempt had an unknown outcome). A per-call override wins (see \"Backpressure on initiating calls\")."),
    Var("CAMUNDA_SDK_INITIATION_MAX_IN_FLIGHT", "0",
        "Most initiating calls (`createProcessInstance`, `deployResources`, `publishMessage`, `broadcastSignal`) in "
        ~ "flight at once. `0`, a negative or an unreadable value turns the limiter off."),
    Var("CAMUNDA_SDK_INITIATION_OVERFLOW", "FAIL_FAST",
        "What an initiating call does at that cap: `FAIL_FAST` raises `BackpressureException` (`status == 0`, nothing "
        ~ "sent), `BLOCK` waits for a free place. Any other value means `FAIL_FAST`."),
    Var("CAMUNDA_SDK_INITIATION_MAX_WAIT_MS", "0",
        "With `BLOCK`: how long an initiating call waits before it raises `BackpressureException`."),
    Var("CAMUNDA_SDK_HTTP_MAX_CONNECTIONS", "16",
        "Most requests a client has in flight at once (they run on its I/O thread), which bounds its "
        ~ "connections however many threads use it. Job activation long polls and process creations with `awaitCompletion` are admitted by a second pool (`CAMUNDA_SDK_HTTP_MAX_LONG_POLLS`), so they never hold back a job completion. "
        ~ "It is the transport pool's admission cap: the pool opens at most this many keep-alive connections and reuses them."),
    Var("CAMUNDA_SDK_HTTP_MAX_LONG_POLLS", "16",
        "Most job activation long polls, and separately most process creations with `awaitCompletion`, a client has in flight at once. "
        ~ "They are admitted by their own transport pool, with the same overflow policy and wait, so they never take the slots of "
        ~ "`CAMUNDA_SDK_HTTP_MAX_CONNECTIONS`. The caps bound calls in flight and the cached connections (libcurl's `CURLMOPT_MAXCONNECTS`), not every open socket: "
        ~ "an unfenced job fail/error command uses a fresh connection, so the open sockets can briefly exceed the caps. "
        ~ "Job activations and awaited creations each get this many slots in a pool of their own: a creation with `awaitCompletion` holds its slot until the process completes, and can never take the capacity job workers need to activate the jobs it waits for (https://github.com/camunda/orchestration-cluster-api-dlang/issues/225)."),
    Var("CAMUNDA_SDK_HTTP_POOL_OVERFLOW", "BLOCK",
        "`BLOCK` or `FAIL_FAST`: what a call does when its pool is full (`CAMUNDA_SDK_HTTP_MAX_CONNECTIONS` calls, or `CAMUNDA_SDK_HTTP_MAX_LONG_POLLS` long polls, already in flight). "
        ~ "`BLOCK` waits in the SDK for a free slot (up to `CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS`, its request timeout or its latest send time); an asynchronous call queues without blocking any thread. `FAIL_FAST` raises "
        ~ "`BackpressureException` (status 0, nothing sent) at once."),
    Var("CAMUNDA_SDK_HTTP_POOL_MAX_WAIT_MS", "30000",
        "With `BLOCK`: how long a call waits for a free slot before it raises `BackpressureException`, in milliseconds (0 to 600000)."),
    Var("CAMUNDA_SDK_EVENTUAL_POLL_DEFAULT_MS", "10000",
        "Default overall timeout for `eventual` polling, in milliseconds."),
    Var("CAMUNDA_SDK_LOG_LEVEL", "info",
        "`off`, `error`, `warn`, `info`, `debug`, or `trace`."),
    Var("CAMUNDA_WORKER_TIMEOUT", "60000", "Default job activation timeout, in milliseconds."),
    Var("CAMUNDA_WORKER_MAX_CONCURRENT_JOBS", "32",
        "Default most jobs a worker holds (and, unless `threads` is set, handles in parallel) at once."),
    Var("CAMUNDA_WORKER_REQUEST_TIMEOUT", "10000",
        "Default long-poll request timeout, in milliseconds."),
    Var("CAMUNDA_WORKER_NAME", "d-sdk-worker", "Default worker name reported when activating jobs."),
    Var("CAMUNDA_WORKER_STARTUP_JITTER_MAX_SECONDS", "0",
        "Maximum random startup delay before the first poll, in seconds."),
    Var("CAMUNDA_JOB_COMMAND_RETRY_UNFENCED", "off",
        "`off` or `within-lease`: whether `failJob` / `throwError` without a job lease token are retried "
        ~ "after an unknown outcome, until the job's deadline minus the margin. `within-lease` cannot guarantee exclusive "
        ~ "ownership of the job (see \"Retries for job commands\")."),
    Var("CAMUNDA_JOB_COMMAND_RETRY_LEASE_MARGIN_MS", "2000",
        "With `within-lease`, stop retrying this many milliseconds before the job's deadline."),
    Var("CAMUNDA_MTLS_CERT", "", "Inline PEM client certificate."),
    Var("CAMUNDA_MTLS_KEY", "", "Inline PEM client private key."),
    Var("CAMUNDA_MTLS_CA", "", "Inline PEM CA bundle."),
    Var("CAMUNDA_MTLS_CERT_PATH", "", "Path to the client certificate for mutual TLS."),
    Var("CAMUNDA_MTLS_KEY_PATH", "", "Path to the client private key for mutual TLS."),
    Var("CAMUNDA_MTLS_CA_PATH", "", "Path to the CA bundle used to verify the server certificate. It replaces the system trust store (as curl's CA file does)."),
    Var("CAMUNDA_MTLS_KEY_PASSPHRASE", "", "Passphrase protecting the mTLS client key, if any (encrypted PKCS#8)."),
    Var("CAMUNDA_TLS_KEYSTORE_PATH", "", "PKCS#12 (.p12/.pfx) file holding the client certificate and key; instead of CAMUNDA_MTLS_CERT/KEY."),
    Var("CAMUNDA_TLS_KEYSTORE_PASSWORD", "", "Password of CAMUNDA_TLS_KEYSTORE_PATH."),
    Var("CAMUNDA_TLS_REVOCATION_HARD_FAIL", "false", "Opt-in: refuse a server certificate whose revocation status is unknown or offline (no reachable CRL/OCSP). Default is soft-fail; a revoked certificate always fails. Applies to WinHTTP (Windows); libcurl backends do not fetch CRLs/OCSP."),
];

string buildTable()
{
    string[] lines = ["| Variable | Default | Description |", "| --- | --- | --- |"];
    foreach (v; CONFIG_REFERENCE)
    {
        const shown = v.defaultValue == "" ? "—" : "`" ~ v.defaultValue ~ "`";
        lines ~= "| `" ~ v.name ~ "` | " ~ shown ~ " | " ~ v.description ~ " |";
    }
    return lines.join("\n");
}

/// The README with the table injected, or null when the markers are missing.
string inject(string readme, string table)
{
    const begin = readme.indexOf(BEGIN);
    const end = readme.indexOf(END);
    if (begin < 0 || end < 0 || end < begin)
        return null;
    return readme[0 .. begin + BEGIN.length] ~ "\n\n" ~ table ~ "\n\n" ~ readme[end .. $];
}

int main(string[] argv)
{
    const check = argv[1 .. $].canFind("--check");
    const path = buildPath(dirName(dirName(__FILE_FULL_PATH__)), "README.md");
    const readme = readText(path);
    const updated = inject(readme, buildTable());
    if (updated is null)
    {
        stderr.writeln("ERROR: Could not find config-reference markers in README.md.\n"
            ~ "Add " ~ BEGIN ~ " and " ~ END ~ " where the table should appear.");
        return 1;
    }
    if (check)
    {
        if (readme != updated)
        {
            stderr.writeln("ERROR: Configuration reference in README.md is out of date.");
            stderr.writeln("Run: make config-reference");
            return 1;
        }
        writeln("OK: Configuration reference is up to date.");
        return 0;
    }
    if (readme == updated)
    {
        writeln("Configuration reference already up to date.");
        return 0;
    }
    write(path, updated);
    writeln("Updated configuration reference in README.md.");
    return 0;
}
