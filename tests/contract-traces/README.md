# Camunda_Contract golden traces (vendored)

Copied unchanged from
https://github.com/camunda/orchestration-cluster-api-ada/tree/d9f9bb04f4169495fab79ff06b3e465b7def2b3b/spec
(`spec/traces/*.json` and `spec/schema.json`), a commit on `main`. It has
eight machines: `slots`, `backpressure`, `lease`, `rpc_gate`, `retry`,
`http_gate`, `handler` (`Decide_Handler`) and `settle` (`Settle_Step`, the
REST + Falcon job-command settle lifecycle). Do not edit the files by hand:
they are generated from the SPARK-proved `Camunda_Contract` package. To
update, copy them from a newer commit of that repository and update the link.

`source/camunda/contract_traces.d` replays every case against
`camunda.contract` in `dub test` (string imports: no file I/O, no GNAT).
