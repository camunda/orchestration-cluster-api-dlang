# Camunda_Contract golden traces (vendored)

Copied unchanged from the `spec/` directory of
https://github.com/camunda/orchestration-cluster-api-ada (`spec/traces/*.json`
and `spec/schema.json`), pinned per file:

- `backpressure.json`, `rpc_gate.json`, `slots.json`, `retry.json`,
  `lease.json` and `schema.json`: commit
  https://github.com/camunda/orchestration-cluster-api-ada/tree/6a6d02dfdb4e98f94da21632442550f809ba86de/spec
  (https://github.com/camunda/orchestration-cluster-api-ada/pull/33, the AIMD
  tuning for Camunda 8 routine backpressure: ~10% decrease per signal,
  recovery by a quarter of capacity, activation floor `capacity / 4`,
  observe-only LEGACY).
- `http_gate.json`: commit
  https://github.com/camunda/orchestration-cluster-api-ada/tree/2d6bc92a2b73be6f884c8c555fdeb7256c4b7865/spec
  (head of https://github.com/camunda/orchestration-cluster-api-ada/pull/26),
  where every `http_gate` release event carries `counted` and `generation`;
  a port passes those fields and does not reconstruct a token. The newer
  `http_gate.json` changes HTTP gate semantics that `camunda.contract` does
  not implement yet.

Do not edit the files by hand: they are generated from the SPARK-proved
`Camunda_Contract` package. To update, copy them from a newer commit of that
repository and update the links.

`source/camunda/contract_traces.d` replays every case against
`camunda.contract` in `dub test` (string imports: no file I/O, no GNAT).
