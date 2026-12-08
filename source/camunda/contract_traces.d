/// Golden-trace replay of `camunda.contract` against the traces generated
/// from the SPARK-proved `Camunda_Contract` package (vendored under
/// `tests/contract-traces/`, see its README). Test-only.
module camunda.contract_traces;

@safe:

version (unittest):

import camunda.contract;
import std.conv : to;
import std.json;

private JSONValue[] casesOf(string text, string machine)
{
    auto doc = parseJSON(text);
    assert(doc["schemaVersion"].integer == 1, "unknown trace schemaVersion");
    assert(doc["machine"].str == machine);
    auto cases = doc["cases"].arrayNoRef;
    assert(cases.length > 0, machine ~ ": no cases");
    return cases;
}

private long num(const JSONValue v, string key) { return v[key].integer; }
private bool flag(const JSONValue v, string key) { return v[key].boolean; }

private void expectEmpty(const JSONValue output, string where)
{
    assert(output.type == JSONType.object && output.objectNoRef.length == 0, where ~ ": expected empty output");
}

unittest // slots.json: (state, event) -> state' parity for WorkerSlotState
{
    size_t steps;
    foreach (c; casesOf(import("slots.json"), "slots"))
    {
        const name = c["name"].str;
        auto s = WorkerSlotState.make(num(c["initial"], "capacity"));
        foreach (i, evStep; c["steps"].arrayNoRef)
        {
            const where = name ~ "#" ~ i.to!string;
            auto ev = evStep["event"];
            auto output = evStep["output"];
            switch (ev["type"].str)
            {
            case "observe":
                assert(s.freeSlots == num(output, "freeSlots"), where);
                assert(s.isDrained == flag(output, "isDrained"), where);
                break;
            case "requestedBatchSize":
                assert(s.requestedBatchSize(num(ev, "permitted")) == num(output, "requestedBatchSize"), where);
                break;
            case "reserve":
                assert(s.reserveSlots(num(ev, "count")) == num(output, "taken"), where);
                break;
            case "release":
                assert(s.releaseSlots(num(ev, "count")) == flag(output, "wakePoller"), where);
                break;
            case "markStopped":
                s.markStopped();
                expectEmpty(output, where);
                break;
            default:
                assert(false, where ~ ": unknown event " ~ ev["type"].str);
            }
            auto st = evStep["state"];
            assert(s.capacity == num(st, "capacity"), where);
            assert(s.inFlight == num(st, "inFlight"), where);
            assert(s.stopped == flag(st, "stopped"), where);
            steps++;
        }
    }
    assert(steps > 0);
}

unittest // backpressure.json: AIMD parity for BackpressureState
{
    size_t steps;
    foreach (c; casesOf(import("backpressure.json"), "backpressure"))
    {
        const name = c["name"].str;
        auto init = c["initial"];
        auto b = BackpressureState.make(num(init, "minLimit"), num(init, "maxLimit"), num(init, "recoveryWindow"),
            ("observeOnly" in init) !is null && flag(init, "observeOnly"));
        foreach (i, evStep; c["steps"].arrayNoRef)
        {
            const where = name ~ "#" ~ i.to!string;
            auto ev = evStep["event"];
            switch (ev["type"].str)
            {
            case "observe": break;
            case "backpressure":
                assert(isBackpressureStatus(num(ev, "status")), where);
                b.onBackpressure();
                break;
            case "healthy": b.onHealthy(); break;
            default:
                assert(false, where ~ ": unknown event " ~ ev["type"].str);
            }
            expectEmpty(evStep["output"], where);
            auto st = evStep["state"];
            assert(b.minLimit == num(st, "minLimit"), where);
            assert(b.maxLimit == num(st, "maxLimit"), where);
            assert(b.currentLimit == num(st, "currentLimit"), where);
            assert(b.healthyStreak == num(st, "healthyStreak"), where);
            assert(b.recoveryWindow == num(st, "recoveryWindow"), where);
            assert(b.observeOnly == flag(st, "observeOnly"), where);
            steps++;
        }
    }
    assert(steps > 0);
}

unittest // retry.json: status classification and backoff parity
{
    size_t steps;
    foreach (c; casesOf(import("retry.json"), "retry"))
    {
        const name = c["name"].str;
        auto init = c["initial"];
        foreach (i, evStep; c["steps"].arrayNoRef)
        {
            const where = name ~ "#" ~ i.to!string;
            auto ev = evStep["event"];
            auto output = evStep["output"];
            switch (ev["type"].str)
            {
            case "classifyStatus":
                const status = num(ev, "status");
                assert(isRetryableStatus(status) == flag(output, "isRetryable"), where);
                assert(isBackpressureStatus(status) == flag(output, "isBackpressure"), where);
                break;
            case "retryDelay":
                assert(retryDelayMs(num(ev, "attempt"), num(init, "baseMs"), num(init, "maxDelayMs"))
                    == num(output, "delayMs"), where);
                break;
            case "classifyJobCommand":
                const status = num(ev, "status");
                const sent = flag(ev, "requestSent");
                assert(isJobCommandRetryable(status, sent) == flag(output, "retryable"), where);
                assert(isJobCommandOutcomeUnknown(status, sent) == flag(output, "outcomeUnknown"), where);
                break;
            case "step":
                auto decision = step(callClass(init), num(ev, "attempt"), num(ev, "status"),
                    flag(ev, "requestSent"), num(init, "maxAttempts"), num(init, "baseMs"),
                    num(init, "maxDelayMs"), retryCommand(ev), flag(ev, "fenced"),
                    flag(ev, "sawUnknown"), flag(ev, "withinCutoff"));
                assert(actionName(decision.action) == output["action"].str, where);
                assert(reasonName(decision.reason) == output["reason"].str, where);
                assert(decision.delayMs == num(output, "delayMs"), where);
                assert(decision.nextAttempt == num(output, "nextAttempt"), where);
                break;
            default:
                assert(false, where ~ ": unknown event " ~ ev["type"].str);
            }
            expectEmpty(evStep["state"], where);
            steps++;
        }
    }
    assert(steps > 0);
}

private CallClass callClass(const JSONValue init)
{
    if ("class" !in init) return CallClass.ordinary;
    const name = init["class"].str;
    if (name == "ordinary") return CallClass.ordinary;
    if (name == "jobCommand") return CallClass.job;
    assert(false, "unknown call class " ~ name);
}

private RetryCommand retryCommand(const JSONValue ev)
{
    if ("command" !in ev) return RetryCommand.complete;
    switch (ev["command"].str)
    {
    case "complete": return RetryCommand.complete;
    case "fail": return RetryCommand.fail;
    case "throw": return RetryCommand.throwError;
    default: assert(false, "unknown command " ~ ev["command"].str);
    }
}

private string actionName(RetryAction a)
{
    final switch (a)
    {
    case RetryAction.done: return "done";
    case RetryAction.retry: return "retry";
    case RetryAction.giveUp: return "giveUp";
    }
}

private string reasonName(GiveUpReason r)
{
    final switch (r)
    {
    case GiveUpReason.none: return "none";
    case GiveUpReason.exhausted: return "exhausted";
    case GiveUpReason.outcomeUnknown: return "outcomeUnknown";
    case GiveUpReason.notFound: return "notFound";
    case GiveUpReason.terminal: return "terminal";
    }
}

private LeaseState leaseOf(string name)
{
    switch (name)
    {
    case "none": return LeaseState.none;
    case "held": return LeaseState.held;
    case "lost": return LeaseState.lost;
    case "settled": return LeaseState.settled;
    default: assert(false, "unknown lease " ~ name);
    }
}

private RpcKind rpcOf(string name)
{
    switch (name)
    {
    case "activate": return RpcKind.activate;
    case "complete": return RpcKind.complete;
    case "fail": return RpcKind.fail;
    case "throw": return RpcKind.throwError;
    default: assert(false, "unknown rpc " ~ name);
    }
}

private string severityName(GateSeverity s)
{
    final switch (s)
    {
    case GateSeverity.healthy: return "healthy";
    case GateSeverity.soft: return "soft";
    case GateSeverity.severe: return "severe";
    }
}

unittest // lease.json
{
    size_t steps;
    foreach (c; casesOf(import("lease.json"), "lease"))
    {
        const name = c["name"].str;
        auto lease = LeaseState.held;
        foreach (i, evStep; c["steps"].arrayNoRef)
        {
            const where = name ~ "#" ~ i.to!string;
            auto ev = evStep["event"];
            auto output = evStep["output"];
            switch (ev["type"].str)
            {
            case "observe":
                assert(maySettle(lease) == flag(output, "maySettle"), where);
                break;
            case "settle":
                assert(settle(lease) == flag(output, "permitted"), where);
                break;
            case "expire":
                expireLease(lease);
                expectEmpty(output, where);
                break;
            default:
                assert(false, where ~ ": unknown event " ~ ev["type"].str);
            }
            assert(lease == leaseOf(evStep["state"]["lease"].str), where);
            steps++;
        }
    }
    assert(steps > 0);
}

unittest // rpc_gate.json: activation is the only RPC the AIMD gate can refuse
{
    size_t steps;
    foreach (c; casesOf(import("rpc_gate.json"), "rpcGate"))
    {
        const name = c["name"].str;
        auto init = c["initial"];
        auto b = BackpressureState.make(num(init, "minLimit"), num(init, "maxLimit"), num(init, "recoveryWindow"),
            ("observeOnly" in init) !is null && flag(init, "observeOnly"));
        foreach (i, evStep; c["steps"].arrayNoRef)
        {
            const where = name ~ "#" ~ i.to!string;
            auto ev = evStep["event"];
            auto output = evStep["output"];
            switch (ev["type"].str)
            {
            case "observe":
                expectEmpty(output, where);
                break;
            case "backpressure":
                assert(isBackpressureStatus(num(ev, "status")), where);
                b.onBackpressure();
                expectEmpty(output, where);
                break;
            case "healthy":
                b.onHealthy();
                expectEmpty(output, where);
                break;
            case "admits":
                const rpc = rpcOf(ev["rpc"].str);
                assert(usesBackpressureGate(rpc) == flag(output, "usesBackpressureGate"), where);
                assert(admitsRpc(b, rpc, num(ev, "outstanding")) == flag(output, "admitted"), where);
                break;
            default:
                assert(false, where ~ ": unknown event " ~ ev["type"].str);
            }
            auto st = evStep["state"];
            assert(b.minLimit == num(st, "minLimit"), where);
            assert(b.maxLimit == num(st, "maxLimit"), where);
            assert(b.currentLimit == num(st, "currentLimit"), where);
            assert(b.healthyStreak == num(st, "healthyStreak"), where);
            assert(b.recoveryWindow == num(st, "recoveryWindow"), where);
            assert(b.observeOnly == flag(st, "observeOnly"), where);
            steps++;
        }
    }
    assert(steps > 0);
}

unittest // http_gate.json: permit acquire/release, including generation-tagged release
{
    size_t steps;
    foreach (c; casesOf(import("http_gate.json"), "httpGate"))
    {
        const name = c["name"].str;
        auto g = HttpGateState.make(flag(c["initial"], "observeOnly"));
        foreach (i, evStep; c["steps"].arrayNoRef)
        {
            const where = name ~ "#" ~ i.to!string;
            auto ev = evStep["event"];
            auto output = evStep["output"];
            switch (ev["type"].str)
            {
            case "observe":
                assert(g.unlimited == flag(output, "unlimited"), where);
                assert(g.reportedPermitsMax == num(output, "permitsMax"), where);
                assert(g.inFlight == num(output, "inFlight"), where);
                assert(severityName(g.severity) == output["severity"].str, where);
                assert(g.consecutive == num(output, "consecutive"), where);
                break;
            case "acquire":
                auto got = g.acquirePermit();
                assert(got.acquired == flag(output, "acquired"), where);
                break;
            case "release":
                PermitToken token;
                token.counted = flag(ev, "counted");
                token.generation = cast(int) num(ev, "generation");
                g.releasePermit(token);
                expectEmpty(output, where);
                break;
            case "backpressure":
                g.onHttpBackpressure(num(ev, "nowMs"));
                expectEmpty(output, where);
                break;
            case "healthy":
                g.onHttpHealthy(num(ev, "nowMs"));
                expectEmpty(output, where);
                break;
            default:
                assert(false, where ~ ": unknown event " ~ ev["type"].str);
            }
            auto st = evStep["state"];
            assert(g.observeOnly == flag(st, "observeOnly"), where);
            assert(g.unlimited == flag(st, "unlimited"), where);
            assert(g.permitsMax == num(st, "permitsMax"), where);
            assert(g.inFlight == num(st, "inFlight"), where);
            assert(g.carried == num(st, "carried"), where);
            assert(g.floor == num(st, "floor"), where);
            assert(g.bootstrap == num(st, "bootstrap"), where);
            assert(severityName(g.severity) == st["severity"].str, where);
            assert(g.consecutive == num(st, "consecutive"), where);
            assert(g.lastEventMs == num(st, "lastEventMs"), where);
            assert(g.lastRecoverMs == num(st, "lastRecoverMs"), where);
            assert(g.healthySinceMs == num(st, "healthySinceMs"), where);
            assert(g.hasHealthySince == flag(st, "hasHealthySince"), where);
            assert(g.generation == num(st, "generation"), where);
            steps++;
        }
    }
    assert(steps > 0);
}
