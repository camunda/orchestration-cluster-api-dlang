/// Golden-trace replay of `camunda.contract` against the traces generated
/// from the SPARK-proved `Camunda_Contract` package (vendored under
/// `tests/contract-traces/`, see its README): every machine the trace schema
/// names, except the reviewed ones in `notApplicable`. Test-only.
module camunda.contract_traces;

@safe:

version (unittest):

import camunda.contract;
import std.conv : to;
import std.json;

/// Trace machines this SDK does not replay, each with its reason.
private immutable string[string] notApplicable;

shared static this()
{
    notApplicable = [
        "falconLink": "the Falcon transport adapter (link lifecycle, reconnect backoff, frame mapping). This SDK "
            ~ "has no Falcon transport (PORTING.md): every command and activation goes over REST, so there is no "
            ~ "link for the kernel to drive",
    ];
}

/// The machines whose trace was replayed in this run, noted by `casesOf`.
private bool[string] replayedMachines;

private JSONValue[] casesOf(string text, string machine)
{
    auto doc = parseJSON(text);
    assert(doc["schemaVersion"].integer == 1, "unknown trace schemaVersion");
    assert(doc["machine"].str == machine);
    auto cases = doc["cases"].arrayNoRef;
    assert(cases.length > 0, machine ~ ": no cases");
    replayedMachines[machine] = true;
    return cases;
}

private long num(const JSONValue v, string key) { return v[key].integer; }
private bool flag(const JSONValue v, string key) { return v[key].boolean; }

private bool optFlag(const JSONValue v, string key)
{
    if (auto p = key in v.objectNoRef) return p.boolean;
    return false;
}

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
            optFlag(init, "observeOnly"));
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
                assert(isNotAppliedStatus(status) == flag(output, "notApplied"), where);
                assert(isOutcomeUnknownStatus(status) == flag(output, "outcomeUnknown"), where);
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
                    flag(ev, "sawUnknown"), flag(ev, "withinCutoff"), flag(ev, "idempotent"),
                    flag(ev, "retryUnknownOutcome"));
                expectDecision(decision, output, where);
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

private void expectDecision(const RetryDecision decision, const JSONValue output, string where)
{
    assert(actionName(decision.action) == output["action"].str, where);
    assert(reasonName(decision.reason) == output["reason"].str, where);
    assert(decision.delayMs == num(output, "delayMs"), where);
    assert(decision.nextAttempt == num(output, "nextAttempt"), where);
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
            optFlag(init, "observeOnly"));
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
                expectToken(got.token, output["token"], where);
                break;
            case "release":
                PermitToken token;
                token.counted = flag(ev, "counted");
                token.generation = cast(int) num(ev, "generation");
                g.releasePermit(token);
                expectToken(token, output["token"], where);
                break;
            case "backpressure":
                g.onHttpBackpressure(num(ev, "nowMs"));
                expectEmpty(output, where);
                break;
            case "healthy":
                g.onHttpHealthy(num(ev, "nowMs"));
                expectEmpty(output, where);
                break;
            case "floorBackoff":
                const fb = gateFloorBackoff(g);
                assert(atFloor(g) == flag(output, "atFloor"), where);
                assert(fb.minMs == num(output, "minMs"), where);
                assert(fb.maxMs == num(output, "maxMs"), where);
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
            assert(g.windowBackpressure == num(st, "windowBackpressure"), where);
            assert(g.windowHealthy == num(st, "windowHealthy"), where);
            assert(g.lastOutcomeMs == num(st, "lastOutcomeMs"), where);
            assert(g.hasLastOutcome == flag(st, "hasLastOutcome"), where);
            steps++;
        }
    }
    assert(steps > 0);
}

private void expectToken(const PermitToken t, const JSONValue want, string where)
{
    assert(t.counted == flag(want, "counted"), where ~ ": token.counted");
    assert(t.generation == num(want, "generation"), where ~ ": token.generation");
}

private HandlerOutcome handlerOutcomeOf(string name)
{
    switch (name)
    {
    case "returned": return HandlerOutcome.returned;
    case "raised": return HandlerOutcome.raised;
    case "commandError": return HandlerOutcome.commandError;
    default: assert(false, "unknown outcome " ~ name);
    }
}

private SettlementKind settlementKindOf(string name)
{
    switch (name)
    {
    case "complete": return SettlementKind.complete;
    case "leave": return SettlementKind.leave;
    case "fail": return SettlementKind.fail;
    case "throw": return SettlementKind.throwError;
    default: assert(false, "unknown kind " ~ name);
    }
}

private string commandName(HandlerCommand c)
{
    final switch (c)
    {
    case HandlerCommand.none: return "none";
    case HandlerCommand.complete: return "complete";
    case HandlerCommand.fail: return "fail";
    case HandlerCommand.throwError: return "throw";
    }
}

private string handlerReasonName(HandlerReason r)
{
    final switch (r)
    {
    case HandlerReason.apply: return "apply";
    case HandlerReason.leave: return "leave";
    case HandlerReason.skipLedger: return "skipLedger";
    case HandlerReason.commandError: return "commandError";
    }
}

unittest // handler.json: Decide_Handler parity for decideHandler
{
    size_t steps;
    foreach (c; casesOf(import("handler.json"), "handler"))
    {
        const name = c["name"].str;
        foreach (i, evStep; c["steps"].arrayNoRef)
        {
            const where = name ~ "#" ~ i.to!string;
            auto ev = evStep["event"];
            auto output = evStep["output"];
            assert(ev["type"].str == "decide", where ~ ": unknown event " ~ ev["type"].str);
            const d = decideHandler(handlerOutcomeOf(ev["outcome"].str), settlementKindOf(ev["kind"].str),
                flag(ev, "ledgerTerminal"), num(ev, "jobRetries"), num(ev, "askedRetries"));
            assert(commandName(d.command) == output["command"].str, where);
            assert(d.retries == num(output, "retries"), where);
            assert(handlerReasonName(d.reason) == output["reason"].str, where);
            assert(commandName(d.suppressed) == output["suppressed"].str, where);
            expectEmpty(evStep["state"], where);
            steps++;
        }
    }
    assert(steps > 0);
}

private SettleTransport transportOf(string name)
{
    switch (name)
    {
    case "rest": return SettleTransport.rest;
    case "falcon": return SettleTransport.falcon;
    default: assert(false, "unknown transport " ~ name);
    }
}

private SettleEvent settleEventOf(string name)
{
    switch (name)
    {
    case "send": return SettleEvent.send;
    case "ackOk": return SettleEvent.ackOk;
    case "ackRejected": return SettleEvent.ackRejected;
    case "ackNotApplied": return SettleEvent.ackNotApplied;
    case "errorBeforeSend": return SettleEvent.errorBeforeSend;
    case "errorAfterSend": return SettleEvent.errorAfterSend;
    case "duplicateAck": return SettleEvent.duplicateAck;
    case "ackForUnknownCommand": return SettleEvent.ackForUnknownCommand;
    case "fallbackToRest": return SettleEvent.fallbackToRest;
    case "abandon": return SettleEvent.abandon;
    case "tick": return SettleEvent.tick;
    default: assert(false, "unknown settle event " ~ name);
    }
}

private string phaseName(SettlePhase p)
{
    final switch (p)
    {
    case SettlePhase.pending: return "pending";
    case SettlePhase.sent: return "sent";
    case SettlePhase.confirmed: return "confirmed";
    case SettlePhase.rejected: return "rejected";
    case SettlePhase.unknown: return "unknown";
    }
}

unittest // settle.json: Settle_Step parity for CommandSettle
{
    size_t steps;
    foreach (c; casesOf(import("settle.json"), "settle"))
    {
        const name = c["name"].str;
        auto init = c["initial"];
        auto k = CommandSettle.make(transportOf(init["transport"].str), num(init, "ackTimeoutMs"));
        foreach (i, evStep; c["steps"].arrayNoRef)
        {
            const where = name ~ "#" ~ i.to!string;
            auto ev = evStep["event"];
            auto output = evStep["output"];
            const type = ev["type"].str;
            const o = k.step(settleEventOf(type), type == "tick" ? num(ev, "elapsedMs") : 0);
            assert(o.releaseSlot == flag(output, "releaseSlot"), where);
            assert(o.countCompleted == flag(output, "countCompleted"), where);
            assert(o.ignored == flag(output, "ignored"), where);
            assert(k.countsAsCompleted == flag(output, "countsAsCompleted"), where);
            assert(k.mayReleaseSlot == flag(output, "mayReleaseSlot"), where);
            assert(k.maySend == flag(output, "maySend"), where);
            assert(k.mayRetry == flag(output, "mayRetry"), where);
            auto st = evStep["state"];
            assert(phaseName(k.phase) == st["phase"].str, where);
            assert(k.transport == transportOf(st["transport"].str), where);
            assert(k.attempted == flag(st, "attempted"), where);
            assert(k.released == flag(st, "released"), where);
            assert(k.completed == flag(st, "completed"), where);
            steps++;
        }
    }
    assert(steps > 0);
}

private string pacingName(PollPacing p)
{
    final switch (p)
    {
    case PollPacing.immediate: return "immediate";
    case PollPacing.empty: return "empty";
    case PollPacing.error: return "error";
    case PollPacing.authHold: return "authHold";
    }
}

private ActivateErrorClass errorClassOf(string name)
{
    switch (name)
    {
    case "transient": return ActivateErrorClass.transient;
    case "auth": return ActivateErrorClass.auth;
    default: assert(false, "unknown error class " ~ name);
    }
}

unittest // poll.json: activation pacing parity for PollState and shouldRepoll
{
    size_t steps;
    foreach (c; casesOf(import("poll.json"), "poll"))
    {
        const name = c["name"].str;
        auto init = c["initial"];
        auto p = PollState.make(num(init, "pollIntervalMs"), num(init, "errorBaseMs"), num(init, "errorCapMs"));
        foreach (i, evStep; c["steps"].arrayNoRef)
        {
            const where = name ~ "#" ~ i.to!string;
            auto ev = evStep["event"];
            auto output = evStep["output"];
            PollOutput o;
            switch (ev["type"].str)
            {
            case "activateOk":
                o = p.step(PollEvent.activateOk, num(ev, "nJobs"));
                break;
            case "activateError":
                const cls = errorClassOf(ev["class"].str);
                assert(classifyActivateError(num(ev, "status")) == cls, where);
                o = p.step(PollEvent.activateError, 0, cls);
                break;
            case "tick":
                o = p.step(PollEvent.tick, 0, ActivateErrorClass.transient, num(ev, "elapsedMs"));
                break;
            case "shouldRepoll":
                auto s = WorkerSlotState.make(num(ev, "capacity"));
                s.reserveSlots(num(ev, "inFlight"));
                if (flag(ev, "stopped")) s.markStopped();
                assert(shouldRepoll(s) == flag(output, "shouldRepoll"), where);
                break;
            default:
                assert(false, where ~ ": unknown event " ~ ev["type"].str);
            }
            if (ev["type"].str != "shouldRepoll")
            {
                assert(o.minMs == num(output, "minMs"), where);
                assert(o.maxMs == num(output, "maxMs"), where);
                assert(pacingName(o.pacing) == output["pacing"].str, where);
                assert(o.ready == flag(output, "ready"), where);
            }
            auto st = evStep["state"];
            assert(p.pollIntervalMs == num(st, "pollIntervalMs"), where);
            assert(p.errorBaseMs == num(st, "errorBaseMs"), where);
            assert(p.errorCapMs == num(st, "errorCapMs"), where);
            assert(p.streak == num(st, "streak"), where);
            assert(p.backoffMs == num(st, "backoffMs"), where);
            assert(pacingName(p.pacing) == st["pacing"].str, where);
            assert(p.waitMinMs == num(st, "waitMinMs"), where);
            assert(p.waitMaxMs == num(st, "waitMaxMs"), where);
            steps++;
        }
    }
    assert(steps > 0);
}

private AuthEvent authEventOf(string name)
{
    switch (name)
    {
    case "rejected": return AuthEvent.rejected;
    case "requestOk": return AuthEvent.requestOk;
    case "transientError": return AuthEvent.transientError;
    case "probe": return AuthEvent.probe;
    case "tick": return AuthEvent.tick;
    default: assert(false, "unknown auth event " ~ name);
    }
}

unittest // auth.json: client-scoped auth backoff parity for AuthBackoffState
{
    size_t steps;
    foreach (c; casesOf(import("auth.json"), "auth"))
    {
        const name = c["name"].str;
        auto init = c["initial"];
        auto a = AuthBackoffState.make(num(init, "baseMs"), num(init, "capMs"), num(init, "reminderMs"));
        foreach (i, evStep; c["steps"].arrayNoRef)
        {
            const where = name ~ "#" ~ i.to!string;
            auto ev = evStep["event"];
            auto output = evStep["output"];
            const o = a.step(authEventOf(ev["type"].str), num(ev, "nowMs"));
            assert(o.probeAllowed == flag(output, "probeAllowed"), where);
            assert(o.logRejected == flag(output, "logRejected"), where);
            assert(o.logRecovered == flag(output, "logRecovered"), where);
            assert(o.logReminder == flag(output, "logReminder"), where);
            assert(o.waitMs == num(output, "waitMs"), where);
            auto st = evStep["state"];
            assert(a.isRejected == flag(st, "isRejected"), where);
            assert(a.streak == num(st, "streak"), where);
            assert(a.windowMs == num(st, "windowMs"), where);
            assert(a.windowStartMs == num(st, "windowStartMs"), where);
            assert(a.probeTaken == flag(st, "probeTaken"), where);
            assert(a.lastLogMs == num(st, "lastLogMs"), where);
            steps++;
        }
    }
    assert(steps > 0);
}

private InitiationOverflow overflowOf(string name)
{
    switch (name)
    {
    case "failFast": return InitiationOverflow.failFast;
    case "block": return InitiationOverflow.block;
    default: assert(false, "unknown overflow " ~ name);
    }
}

private string overflowName(InitiationOverflow o)
{
    final switch (o)
    {
    case InitiationOverflow.failFast: return "failFast";
    case InitiationOverflow.block: return "block";
    }
}

private string admissionName(InitiationAdmission a)
{
    final switch (a)
    {
    case InitiationAdmission.admitted: return "admitted";
    case InitiationAdmission.wait: return "wait";
    case InitiationAdmission.rejected: return "rejected";
    }
}

private SignalClass signalClassOf(string name)
{
    switch (name)
    {
    case "activation": return SignalClass.activation;
    case "initiation": return SignalClass.initiation;
    case "exempt": return SignalClass.exempt;
    default: assert(false, "unknown signal class " ~ name);
    }
}

private string routeName(SignalRoute r)
{
    final switch (r)
    {
    case SignalRoute.toHttpGate: return "httpGate";
    case SignalRoute.toCaller: return "caller";
    case SignalRoute.nowhere: return "none";
    }
}

unittest // initiation.json: initiation limiter, initiationStep and call-class routing
{
    size_t steps;
    foreach (c; casesOf(import("initiation.json"), "initiation"))
    {
        const name = c["name"].str;
        auto init = c["initial"];
        auto l = flag(init, "enabled")
            ? InitiationLimiterState.make(num(init, "cap"), overflowOf(init["overflow"].str), num(init, "maxWaitMs"))
            : InitiationLimiterState.make();
        auto g = HttpGateState.make();
        foreach (i, evStep; c["steps"].arrayNoRef)
        {
            const where = name ~ "#" ~ i.to!string;
            auto ev = evStep["event"];
            auto output = evStep["output"];
            switch (ev["type"].str)
            {
            case "acquire":
                assert(admissionName(l.acquire(num(ev, "waitedMs"))) == output["admission"].str, where);
                break;
            case "release":
                l.release();
                expectEmpty(output, where);
                break;
            case "step":
                expectDecision(initiationStep(num(ev, "attempt"), num(ev, "status"), flag(ev, "requestSent"),
                    num(init, "maxAttempts"), num(init, "baseMs"), num(init, "maxDelayMs"), flag(ev, "sawUnknown"),
                    optFlag(ev, "idempotent"), flag(ev, "retryUnknownOutcome"), flag(ev, "retryBackpressure")),
                    output, where);
                break;
            case "outcome":
                const cls = signalClassOf(ev["class"].str);
                assert(routeName(routeOf(cls)) == output["route"].str, where);
                routeOutcome(g, cls, num(ev, "status"), num(ev, "nowMs"));
                break;
            default:
                assert(false, where ~ ": unknown event " ~ ev["type"].str);
            }
            auto st = evStep["state"];
            assert(l.enabled == flag(st, "enabled"), where);
            assert(l.cap == num(st, "cap"), where);
            assert(overflowName(l.overflow) == st["overflow"].str, where);
            assert(l.maxWaitMs == num(st, "maxWaitMs"), where);
            assert(l.inFlight == num(st, "inFlight"), where);
            auto ag = st["activationGate"];
            assert(g.unlimited == flag(ag, "unlimited"), where);
            assert(g.reportedPermitsMax == num(ag, "permitsMax"), where);
            assert(g.inFlight == num(ag, "inFlight"), where);
            assert(severityName(g.severity) == ag["severity"].str, where);
            assert(g.consecutive == num(ag, "consecutive"), where);
            steps++;
        }
    }
    assert(steps > 0);
}

unittest // transport_pool.json: Transport_Pool_State parity (transport.pool-overflow)
{
    size_t steps;
    size_t rejectionSteps;
    foreach (c; casesOf(import("transport_pool.json"), "transportPool"))
    {
        const name = c["name"].str;
        auto init = c["initial"];
        const ov = overflowOf(init["overflow"].str);
        TransportPoolState p;
        switch (init["sizing"].str)
        {
        case "fromCap":
            p = TransportPoolState.make(num(init, "cap"), num(init, "streamsPerConnection"), ov, num(init, "maxWaitMs"));
            break;
        case "boundedToPool":
            p = TransportPoolState.makeBounded(num(init, "connections"), num(init, "streamsPerConnection"),
                num(init, "cap"), ov, num(init, "maxWaitMs"));
            break;
        default:
            assert(false, name ~ ": unknown sizing " ~ init["sizing"].str);
        }
        foreach (i, evStep; c["steps"].arrayNoRef)
        {
            const where = name ~ "#" ~ i.to!string;
            auto ev = evStep["event"];
            auto output = evStep["output"];
            switch (ev["type"].str)
            {
            case "acquire":
                const r = p.acquire(num(ev, "waitedMs"));
                assert(admissionName(r.admission) == output["admission"].str, where);
                assert(r.newConnection == flag(output, "newConnection"), where);
                break;
            case "release":
                p.release(flag(ev, "onClosedConnection"));
                expectEmpty(output, where);
                break;
            case "connectionClosed":
                p.connectionClosed(num(ev, "callsOnConnection"));
                expectEmpty(output, where);
                break;
            case "timing":
                const t = splitTiming(num(ev, "admittedAtMs"), num(ev, "sentAtMs"), num(ev, "respondedAtMs"));
                assert(t.queuedMs == num(output, "queuedMs"), where);
                assert(t.serverMs == num(output, "serverMs"), where);
                break;
            case "rejectionStep":
                const kindName = ev["kind"].str;
                assert(kindName == "jobCommand" || kindName == "ordinary", where ~ ": unknown kind " ~ kindName);
                const kind = kindName == "jobCommand" ? PoolCallKind.jobCommand : PoolCallKind.ordinary;
                expectDecision(poolRejectionStep(kind, num(ev, "attempt"), num(ev, "nowMs"),
                    num(ev, "deadlineMs"), num(ev, "baseMs"), num(ev, "maxDelayMs")), output, where);
                rejectionSteps++;
                break;
            default:
                assert(false, where ~ ": unknown event " ~ ev["type"].str);
            }
            auto st = evStep["state"];
            assert(p.connections == num(st, "connections"), where);
            assert(p.streams == num(st, "streamsPerConnection"), where);
            assert(p.wire == num(st, "wireCapacity"), where);
            assert(p.cap == num(st, "cap"), where);
            assert(p.overflow == overflowOf(st["overflow"].str), where);
            assert(p.maxWaitMs == num(st, "maxWaitMs"), where);
            assert(p.inFlight == num(st, "inFlight"), where);
            assert(p.open == num(st, "openConnections"), where);
            assert(p.lost == num(st, "lostConnections"), where);
            assert(p.orphaned == num(st, "orphanedCalls"), where);
            assert(p.idleStreams == num(st, "idleStreams"), where);
            assert(p.reconnects == num(st, "reconnects"), where);
            steps++;
        }
    }
    assert(steps > 0);
    assert(rejectionSteps > 0);
}

/// The setting the real client and worker configuration resolve for a
/// `spec/defaults.json` key, as JSON, given the environment `env`.
private JSONValue resolvedDefault(string key, string[string] env)
{
    import camunda.config : CamundaConfig, InitiationOverflowPolicy, UnfencedJobCommandRetry;
    import camunda.worker : JobWorkerConfig;
    const cfg = CamundaConfig.fromMap(env);
    const worker = JobWorkerConfig.fromDefaults("t", cfg.workerDefaults);
    switch (key)
    {
    case "worker.pollIntervalMs": return JSONValue(worker.pollIntervalMs);
    case "worker.pollErrorBaseMs": return JSONValue(activationBackoffBaseMs);
    case "worker.pollErrorCapMs": return JSONValue(activationBackoffCapMs);
    case "worker.maxJobsActive": return JSONValue(worker.maxJobsActive);
    case "worker.commandAckTimeoutMs": return JSONValue(CommandSettle.make(SettleTransport.rest).ackTimeoutMs);
    case "auth.backoffBaseMs": return JSONValue(AuthBackoffState.make().baseMs);
    case "auth.backoffCapMs": return JSONValue(AuthBackoffState.make().capMs);
    case "jobCommandRetry.unfencedFailAndError":
        final switch (cfg.jobCommandRetry.unfencedFailAndError)
        {
        case UnfencedJobCommandRetry.off: return JSONValue("Off");
        case UnfencedJobCommandRetry.withinLease: return JSONValue("Within_Lease");
        }
    case "jobCommandRetry.leaseMarginMs": return JSONValue(cfg.jobCommandRetry.leaseMarginMs);
    case "call.maxAttempts": return JSONValue(cfg.retry.maxAttempts);
    case "call.retryBaseMs": return JSONValue(cfg.retry.baseDelayMs);
    case "call.retryMaxMs": return JSONValue(cfg.retry.maxDelayMs);
    case "call.retryUnknownOutcome": return JSONValue(cfg.retry.retryUnknownOutcome);
    case "gate.floorBackoffBaseMs": return JSONValue(floorBackoffBaseMs);
    case "gate.floorBackoffCapMs": return JSONValue(floorBackoffCapMs);
    case "initiation.retryBackpressure": return JSONValue(cfg.retry.retryInitiationBackpressure);
    case "initiation.maxInFlight": return JSONValue(cfg.initiationMaxInFlight);
    case "initiation.overflow":
        final switch (cfg.initiationOverflow)
        {
        case InitiationOverflowPolicy.failFast: return JSONValue("Fail_Fast");
        case InitiationOverflowPolicy.block: return JSONValue("Block");
        }
    case "initiation.maxWaitMs": return JSONValue(cfg.initiationMaxWaitMs);
    default: assert(false, "defaults key " ~ key ~ " is not mapped in this replay");
    }
}

unittest // defaults.json: the resolved client configuration, clean and with one variable set
{
    import camunda.errors : ConfigException;
    import std.algorithm.searching : startsWith;
    size_t replayed;
    foreach (c; casesOf(import("defaults.json"), "defaults"))
    {
        const name = c["name"].str;
        const key = c["key"].str;
        // Settings of the Falcon link: see `notApplicable`.
        if (key.startsWith("falcon.")) continue;
        string[string] env;
        if (c["env"].type != JSONType.null_) env[c["env"]["name"].str] = c["env"]["value"].str;
        const wantError = optFlag(c["expect"], "error");
        JSONValue got;
        bool failed;
        try got = resolvedDefault(key, env);
        catch (ConfigException) failed = true;
        assert(failed == wantError, name ~ (failed ? ": resolution failed" : ": expected an error"));
        // Compared as text: a D `uint` and a JSON integer differ in type only.
        if (!failed) assert(got.toString == c["expect"]["value"].toString, name ~ ": resolved " ~ got.toString);
        replayed++;
    }
    assert(replayed > 0);
}

unittest // Keep last. Every machine of the vendored schema is replayed above or a reviewed exception.
{
    auto schema = parseJSON(import("schema.json"));
    bool[string] named;
    foreach (m; schema["properties"]["machine"]["enum"].arrayNoRef)
    {
        named[m.str] = true;
        const replayed = (m.str in replayedMachines) !is null;
        const excepted = (m.str in notApplicable) !is null;
        assert(replayed || excepted, m.str ~ ": trace neither replayed nor listed in notApplicable");
        assert(!(replayed && excepted), m.str ~ ": replayed and listed in notApplicable");
    }
    foreach (m, reason; notApplicable)
        assert(m in named && reason.length, m ~ ": exception for a machine the schema does not name");
    // The exempted trace is vendored too, so an update brings its changes into review.
    assert(parseJSON(import("falcon_link.json"))["machine"].str == "falconLink");
}
