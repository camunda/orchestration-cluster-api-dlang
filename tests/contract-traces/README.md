# Camunda_Contract golden traces (vendored)

Copied unchanged from
https://github.com/camunda/orchestration-cluster-api-ada/tree/73f2d5999358bc5237595f630a50d010be9f26b4/spec
(`spec/traces/*.json` and `spec/schema.json`), a commit on `main`. It has
eleven machines: `slots`, `backpressure`, `lease`, `rpc_gate`, `retry`
(including the non-idempotent `idempotent` / `retryUnknownOutcome` inputs),
`http_gate` (windowed recovery and the floor backoff), `handler`
(`Decide_Handler`), `settle` (`Settle_Step`, the REST + Falcon job-command
settle lifecycle), `poll` (activation pacing), `auth` (client-scoped auth
backoff) and `initiation` (initiation limiter, `Initiation_Step` and
call-class routing). `transport_pool.json` (`transportPool`, the
transport pool of orchestration-cluster-api-ada#108, with the `rejectionStep` event of orchestration-cluster-api-ada#124) is copied unchanged from
https://github.com/camunda/orchestration-cluster-api-ada/tree/791be38b34a4cd49fa6ef042d16aac0f08cd73a2/spec/traces/transport_pool.json,
and `schema.json` from the same commit
(https://github.com/camunda/orchestration-cluster-api-ada/tree/791be38b34a4cd49fa6ef042d16aac0f08cd73a2/spec/schema.json),
whose `machine` enum allows `transportPool`.
Do not edit the files by hand:
they are generated from the SPARK-proved `Camunda_Contract` package. To
update, copy them from a newer commit of that repository and update the link.

`source/camunda/contract_traces.d` replays every case against
`camunda.contract` in `dub test` (string imports: no file I/O, no GNAT).
