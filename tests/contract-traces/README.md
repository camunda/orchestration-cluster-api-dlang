# Camunda_Contract golden traces (vendored)

Copied unchanged from
https://github.com/camunda/orchestration-cluster-api-ada/tree/125f390820014c7b681b5f74013007faefdde4cc/spec
(`spec/traces/*.json`, `spec/schema.json` and `spec/decisions.json`), the
commit of the Ada `v11.0.0-alpha.25` release, except `traces/poll.json` and
`decisions.json`, which come from
https://github.com/camunda/orchestration-cluster-api-ada/tree/b70f64e/spec
(https://github.com/camunda/orchestration-cluster-api-ada/pull/118, the
independent activation backpressure backoff; `schema.json` is unchanged there). It has
eleven machines: `slots`, `backpressure`, `lease`, `rpc_gate`, `retry`
(including the non-idempotent `idempotent` / `retryUnknownOutcome` inputs),
`http_gate` (windowed recovery and the floor backoff), `handler`
(`Decide_Handler`), `settle` (`Settle_Step`, the REST + Falcon job-command
settle lifecycle), `poll` (activation pacing, including the backpressure hold), `auth` (client-scoped auth
backoff) and `initiation` (initiation limiter, `Initiation_Step` and
call-class routing). That release's `falcon_link`, `transport_pool` and
`defaults` traces cover machines this SDK does not have and are not
vendored. Do not edit the files by hand:
they are generated from the SPARK-proved `Camunda_Contract` package. To
update, copy them from a newer commit of that repository and update the link.

`source/camunda/contract_traces.d` replays every case against
`camunda.contract` in `dub test` (string imports: no file I/O, no GNAT).
