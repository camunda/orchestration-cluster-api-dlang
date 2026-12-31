# Camunda_Contract golden traces (vendored)

Copied unchanged from
https://github.com/camunda/orchestration-cluster-api-ada/tree/791be38b34a4cd49fa6ef042d16aac0f08cd73a2/spec
(`spec/traces/*.json` and `spec/schema.json`), a commit on `main`. Do not edit
the files by hand: they are generated from the SPARK-proved `Camunda_Contract`
package. To update, copy them all from a newer commit of that repository and
update the link.

`source/camunda/contract_traces.d` replays every case against
`camunda.contract` in `dub test` (string imports: no file I/O, no GNAT):

| Trace | Replayed against |
| --- | --- |
| `slots`, `backpressure`, `lease`, `rpc_gate`, `retry`, `http_gate`, `handler`, `settle`, `poll`, `auth`, `initiation`, `transport_pool` | the machine of that name in `camunda.contract` |
| `defaults` | the resolved `CamundaConfig` and `JobWorkerConfig`, without and with the environment variable each case sets |
| `falcon_link` | not replayed: this SDK has no Falcon transport (see `PORTING.md`), so there is no link to drive. The `falcon.*` keys of `defaults` are skipped for the same reason |

The last test in that module fails when `schema.json` names a machine that is
neither replayed nor listed with a reason in `notApplicable`.
