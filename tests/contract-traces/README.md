# Camunda_Contract golden traces (vendored)

Copied unchanged from
https://github.com/camunda/orchestration-cluster-api-ada/tree/2d6bc92a2b73be6f884c8c555fdeb7256c4b7865/spec
(`spec/traces/*.json` and `spec/schema.json`). That commit is the head of
https://github.com/camunda/orchestration-cluster-api-ada/pull/26, which is
not on `main` yet. It is pinned rather than `main` because every `http_gate`
release event there carries `counted` and `generation`; a port passes those
fields and does not reconstruct a token. Do not edit the files by hand: they
are generated from the SPARK-proved `Camunda_Contract` package. To update,
copy them from a newer commit of that repository and update the link.

`source/camunda/contract_traces.d` replays every case against
`camunda.contract` in `dub test` (string imports: no file I/O, no GNAT).
