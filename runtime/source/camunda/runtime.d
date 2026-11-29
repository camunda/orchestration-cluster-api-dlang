/// Entry point of `camunda-orchestration-sdk:runtime`: the spec-agnostic
/// transport (config, auth, HTTP, retry, backpressure, eventual consistency).
///
/// Use this when you call the REST API generically (e.g. a CLI driven by a
/// catalog). For typed operations import `camunda` instead.
module camunda.runtime;

@safe:

public import camunda.auth : Authentication;
public import camunda.backpressure : BackpressureManager, BackpressureSeverity, BackpressureState;
public import camunda.clock : Clock, LiveClock, TestClock, liveClock;
public import camunda.config : AuthStrategy, BackpressureProfile, CamundaConfig, JobCommandRetryConfig, LogLevel, RetryConfig, TlsConfig,
    UnfencedJobCommandRetry, WorkerDefaults;
public import camunda.errors;
public import camunda.eventual : ConsistencyOptions;
public import camunda.multipart : Multipart, mimeTypeFor;
public import camunda.transport : CamundaOptions, ServerBase, Transport, rootAddress, shouldSendJsonBody;
public import camunda.safeio : Chan, JoinHandle, Lock, ThreadSafe, spawn;
public import camunda.version_ : sdkUserAgent, sdkVersion;
