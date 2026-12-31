/+ dub.sdl:
name "readme-snippets"
dependency "camunda-orchestration-sdk" path=".."
+/
/// Compilable usage examples that appear in `README.md`.
///
/// Region tags use `// region <Name>` ... `// endregion <Name>`.
module readme;

import camunda;
import std.json;

void quickStart()
{
    // region QuickStart
    import camunda;

    // Reads CAMUNDA_REST_ADDRESS, CAMUNDA_AUTH_STRATEGY, CAMUNDA_CLIENT_ID, ... from the env.
    auto client = CamundaClient.fromEnv();

    auto topology = client.topology();
    import std.stdio : writeln;
    writeln("Gateway version: ", topology.gatewayVersion);
    // endregion QuickStart
    cast(void) client;
    cast(void) topology;
}

void runtimeOnly()
{
    // region RuntimeOnly
    import camunda.runtime;
    import std.json;

    auto t = Transport.fromEnv();
    JSONValue topo = t.requestJson("GET", "/topology", JSONValue.init, null);
    // endregion RuntimeOnly
    cast(void) topo;
}

void programmaticOverrides()
{
    // region Overrides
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
    // endregion Overrides
    cast(void) client;
}

void jobWorker()
{
    auto client = CamundaClient.fromEnv();
    // region JobWorker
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
    // endregion JobWorker
}

void jobWorkerWithContext()
{
    auto client = CamundaClient.fromEnv();
    // region JobWorkerContext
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
    // endregion JobWorkerContext
}

void jobWorkerOutcomes()
{
    auto client = CamundaClient.fromEnv();
    // region JobWorkerOutcomes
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
    // endregion JobWorkerOutcomes
}

void jobWorkerTenants()
{
    auto client = CamundaClient.fromEnv();
    // region JobWorkerTenants
    import camunda;

    // Jobs of these tenants only.
    auto twoTenants = client.createJobWorker(
        JobWorkerConfig.create("payment-service").tenants(["tenant-a", "tenant-b"]));

    // Jobs of every tenant assigned to the authenticated principal.
    auto allAssigned = client.createJobWorker(
        JobWorkerConfig.create("payment-service").withTenantFilter(TenantFilterEnum.ASSIGNED));
    // endregion JobWorkerTenants
    cast(void) twoTenants;
    cast(void) allAssigned;
}

void eventualConsistency()
{
    auto client = CamundaClient.fromEnv();
    // region EventualConsistency
    import camunda;

    auto key = ProcessInstanceKey.assumeExists("2251799813685249");
    auto instance = client.eventual(ConsistencyOptions.init, {
        return client.getProcessInstance(key);
    });
    // endregion EventualConsistency
    cast(void) instance;
}

void semanticKeys()
{
    // region SemanticKeys
    import camunda;

    auto key = JobKey.tryNew("2251799813653498"); // validates pattern & length
    assert(key.value == "2251799813653498");
    // Side-load without validation:
    auto loose = JobKey.assumeExists("123");
    // endregion SemanticKeys
    cast(void) loose;
}

void customHeaders()
{
    // region CustomHeaders
    import camunda;

    // Env: CAMUNDA_DEFAULT_HEADERS='{"X-Api-Key":"…"}' — or programmatically:
    auto client = CamundaClient.create(
        CamundaOptions.create
            .withHeader("X-Api-Key", "my-gateway-key")
            .withHeader("X-Correlation-Id", "req-42"),
    );
    // endregion CustomHeaders
    cast(void) client;
}

void main()
{
    // Type-check only. Do not run against a live cluster from this file.
    semanticKeys();
}
