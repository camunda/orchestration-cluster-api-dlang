## [10.9.4](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.9.3...v10.9.4) (2026-12-16)


### Bug Fixes

* **gen:** regenerate artifacts ([ec4b335](https://github.com/camunda/orchestration-cluster-api-dlang/commit/ec4b335608c10926cb8e2668eead85f9e0c04428))

## [10.9.3](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.9.2...v10.9.3) (2026-12-14)


### Bug Fixes

* **gen:** regenerate artifacts ([525ffea](https://github.com/camunda/orchestration-cluster-api-dlang/commit/525ffea972487c6d861dd987f076b9bcab26d82a))

## [10.9.2](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.9.1...v10.9.2) (2026-12-08)


### Bug Fixes

* **gen:** regenerate artifacts ([e62fa8f](https://github.com/camunda/orchestration-cluster-api-dlang/commit/e62fa8fab14423c2fef646a354f1ec6fd15022e4))

## [10.9.1](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.9.0...v10.9.1) (2026-12-03)


### Bug Fixes

* **gen:** regenerate artifacts ([ecf8f70](https://github.com/camunda/orchestration-cluster-api-dlang/commit/ecf8f701da1f8530c028818fccb54038638ed969))

# [10.9.0](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.8.0...v10.9.0) (2026-11-30)


### Features

* **worker:** test engine-deadline retry cutoff, warn on definite job-command failures (backport [#96](https://github.com/camunda/orchestration-cluster-api-dlang/issues/96) to stable/10) ([#109](https://github.com/camunda/orchestration-cluster-api-dlang/issues/109)) ([3167480](https://github.com/camunda/orchestration-cluster-api-dlang/commit/3167480c1011c43fa451b7ef72d47bae123394fe))

# [10.8.0](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.7.0...v10.8.0) (2026-11-30)


### Features

* replay the contract kernel and call it from the SDK ([#102](https://github.com/camunda/orchestration-cluster-api-dlang/issues/102)) ([#105](https://github.com/camunda/orchestration-cluster-api-dlang/issues/105)) ([b26f06f](https://github.com/camunda/orchestration-cluster-api-dlang/commit/b26f06f5646788488b9313d2f1fe83a40d77d52c))

# [10.7.0](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.6.1...v10.7.0) (2026-11-30)


### Features

* **worker:** adopt the SPARK-proved JobWorker contract and replay its golden traces ([#73](https://github.com/camunda/orchestration-cluster-api-dlang/issues/73)) ([#108](https://github.com/camunda/orchestration-cluster-api-dlang/issues/108)) ([756e9aa](https://github.com/camunda/orchestration-cluster-api-dlang/commit/756e9aaebfef8e1c80cbd90f4d88a21cf6293c08)), closes [#68](https://github.com/camunda/orchestration-cluster-api-dlang/issues/68)

## [10.6.1](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.6.0...v10.6.1) (2026-11-30)


### Bug Fixes

* **worker:** keep a job command UNKNOWN when its retry after a 504 cannot be sent ([#93](https://github.com/camunda/orchestration-cluster-api-dlang/issues/93)) ([#97](https://github.com/camunda/orchestration-cluster-api-dlang/issues/97)) ([1a495c3](https://github.com/camunda/orchestration-cluster-api-dlang/commit/1a495c35fe68ca72af7cae4dff4f4f97771d5490)), closes [#91](https://github.com/camunda/orchestration-cluster-api-dlang/issues/91)

# [10.6.0](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.5.0...v10.6.0) (2026-11-30)


### Features

* fence job command retries by lease token; add unfenced retry switch ([#87](https://github.com/camunda/orchestration-cluster-api-dlang/issues/87)) ([#100](https://github.com/camunda/orchestration-cluster-api-dlang/issues/100)) ([8374b3c](https://github.com/camunda/orchestration-cluster-api-dlang/commit/8374b3cb5904a7e78f933815c4dc61d9f749cd34)), closes [#84](https://github.com/camunda/orchestration-cluster-api-dlang/issues/84)

# [10.5.0](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.4.5...v10.5.0) (2026-11-30)


### Features

* **worker:** skip the automatic command when the handler settled the job ([#92](https://github.com/camunda/orchestration-cluster-api-dlang/issues/92)) ([#98](https://github.com/camunda/orchestration-cluster-api-dlang/issues/98)) ([cd7cc74](https://github.com/camunda/orchestration-cluster-api-dlang/commit/cd7cc74785f76dbc28c265d60b075d6986fd9224)), closes [#90](https://github.com/camunda/orchestration-cluster-api-dlang/issues/90)

## [10.4.5](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.4.4...v10.4.5) (2026-11-30)


### Bug Fixes

* **worker:** report each held job exactly once at a shutdown timeout (backport [#89](https://github.com/camunda/orchestration-cluster-api-dlang/issues/89) to stable/10) ([#99](https://github.com/camunda/orchestration-cluster-api-dlang/issues/99)) ([5c8351e](https://github.com/camunda/orchestration-cluster-api-dlang/commit/5c8351ec2e5b77372cf3095c02485835e1ac1645)), closes [#88](https://github.com/camunda/orchestration-cluster-api-dlang/issues/88)

## [10.4.4](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.4.3...v10.4.4) (2026-11-30)


### Bug Fixes

* **auth:** bound OAuth disk cache I/O so a hung filesystem cannot block token preparation or close ([#83](https://github.com/camunda/orchestration-cluster-api-dlang/issues/83)) ([#85](https://github.com/camunda/orchestration-cluster-api-dlang/issues/85)) ([ee4b362](https://github.com/camunda/orchestration-cluster-api-dlang/commit/ee4b36287487dad7ad6eb5f368e4149ec5924cad)), closes [#82](https://github.com/camunda/orchestration-cluster-api-dlang/issues/82)

## [10.4.3](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.4.2...v10.4.3) (2026-11-29)


### Bug Fixes

* join SDK I/O threads on close and bound shutdown tests (backport [#80](https://github.com/camunda/orchestration-cluster-api-dlang/issues/80) to stable/10) ([#81](https://github.com/camunda/orchestration-cluster-api-dlang/issues/81)) ([e86e535](https://github.com/camunda/orchestration-cluster-api-dlang/commit/e86e5356f9269995496bd668b54113c059565ce4))

## [10.4.2](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.4.1...v10.4.2) (2026-11-29)


### Bug Fixes

* **gen:** regenerate artifacts ([73a9d96](https://github.com/camunda/orchestration-cluster-api-dlang/commit/73a9d965e7d3d062e2b538373da4a35b3b191773))
* retry job commands only when not applied (429/503) (backport [#77](https://github.com/camunda/orchestration-cluster-api-dlang/issues/77) to stable/10) ([#78](https://github.com/camunda/orchestration-cluster-api-dlang/issues/78)) ([3a77204](https://github.com/camunda/orchestration-cluster-api-dlang/commit/3a77204d3d347d184e53af4948ddda0c4f9b0f6c))

## [10.4.1](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.4.0...v10.4.1) (2026-11-26)


### Bug Fixes

* account for jobs when a handler thread dies and bound worker shutdown ([#69](https://github.com/camunda/orchestration-cluster-api-dlang/issues/69)) ([e603612](https://github.com/camunda/orchestration-cluster-api-dlang/commit/e603612d39892324a88babb499201d8e93d68567)), closes [#67](https://github.com/camunda/orchestration-cluster-api-dlang/issues/67)

# [10.4.0](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.3.0...v10.4.0) (2026-11-25)


### Features

* **worker:** backport the v11 JobWorker model to stable/10 ([#65](https://github.com/camunda/orchestration-cluster-api-dlang/issues/65)) ([0a8eaf7](https://github.com/camunda/orchestration-cluster-api-dlang/commit/0a8eaf7b7ec5b737d92269dcdf5b09731df20312)), closes [#60](https://github.com/camunda/orchestration-cluster-api-dlang/issues/60)

# [10.3.0](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.2.2...v10.3.0) (2026-11-25)


### Features

* **runtime:** per-client curl-multi I/O engine (runtime-only backport of [#55](https://github.com/camunda/orchestration-cluster-api-dlang/issues/55) to stable/10) ([#57](https://github.com/camunda/orchestration-cluster-api-dlang/issues/57)) ([126a7a9](https://github.com/camunda/orchestration-cluster-api-dlang/commit/126a7a9975409fc19fbc9eb9ba747539f2fef529)), closes [#22](https://github.com/camunda/orchestration-cluster-api-dlang/issues/22) [#53](https://github.com/camunda/orchestration-cluster-api-dlang/issues/53) [#56](https://github.com/camunda/orchestration-cluster-api-dlang/issues/56) [22/#53](https://github.com/camunda/orchestration-cluster-api-dlang/issues/53) [#56](https://github.com/camunda/orchestration-cluster-api-dlang/issues/56)

## [10.2.2](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.2.1...v10.2.2) (2026-11-23)


### Bug Fixes

* do not gate job activation and job commands on backpressure ([#50](https://github.com/camunda/orchestration-cluster-api-dlang/issues/50)) ([#51](https://github.com/camunda/orchestration-cluster-api-dlang/issues/51)) ([1409736](https://github.com/camunda/orchestration-cluster-api-dlang/commit/140973686647b2716ea0fdb61e760b06d8a4b65d)), closes [#49](https://github.com/camunda/orchestration-cluster-api-dlang/issues/49) [#49](https://github.com/camunda/orchestration-cluster-api-dlang/issues/49)

## [10.2.1](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.2.0...v10.2.1) (2026-11-21)


### Bug Fixes

* **gen:** regenerate artifacts ([66f72d7](https://github.com/camunda/orchestration-cluster-api-dlang/commit/66f72d75baeea8ad89e02e35512fb1fdac4d7be8))
* send the default tenant (<default> unless configured) on tenant-scoped commands ([#39](https://github.com/camunda/orchestration-cluster-api-dlang/issues/39)) ([37c72ff](https://github.com/camunda/orchestration-cluster-api-dlang/commit/37c72ffc5732c1f02b59a1d2ffa64eae86dbb44e)), closes [#38](https://github.com/camunda/orchestration-cluster-api-dlang/issues/38)

# [10.2.0](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.1.1...v10.2.0) (2026-11-14)


### Features

* **runtime:** custom HTTP headers on every request (backport to stable/10) ([#17](https://github.com/camunda/orchestration-cluster-api-dlang/issues/17)) ([29b576d](https://github.com/camunda/orchestration-cluster-api-dlang/commit/29b576d5d28b22ddd2a434da84b7c6008d2ef393)), closes [#12](https://github.com/camunda/orchestration-cluster-api-dlang/issues/12) [#11](https://github.com/camunda/orchestration-cluster-api-dlang/issues/11)

## [10.1.1](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.1.0...v10.1.1) (2026-11-14)


### Bug Fixes

* **release:** drop the version field from dub.json ([aad111d](https://github.com/camunda/orchestration-cluster-api-dlang/commit/aad111dd272dcf1c3d92fe1ed750cead53024c50))

# [10.1.0](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v10.0.0...v10.1.0) (2026-11-13)


### Bug Fixes

* apply the default tenant to every request with an optional tenantId ([1bc5bfc](https://github.com/camunda/orchestration-cluster-api-dlang/commit/1bc5bfcc4eeaad0b116baa0eca444d98af219b05)), closes [#8](https://github.com/camunda/orchestration-cluster-api-dlang/issues/8)
* **http:** send bodies with their Content-Type; PUT/PATCH bodies; no Content-Type without a body ([1d4b3c4](https://github.com/camunda/orchestration-cluster-api-dlang/commit/1d4b3c4653c3ba70e792c6f893c3f7a8beca71d2)), closes [#5](https://github.com/camunda/orchestration-cluster-api-dlang/issues/5)
* resolve cluster-admin operations against the bare root server ([236fc77](https://github.com/camunda/orchestration-cluster-api-dlang/commit/236fc771505b4ceaf38d1bcf8e4fad25744f1da9)), closes [#6](https://github.com/camunda/orchestration-cluster-api-dlang/issues/6)


### Features

* multipart createDocument/createDocuments with a shared multipart builder ([afaece0](https://github.com/camunda/orchestration-cluster-api-dlang/commit/afaece0b85b2c1b362e19444c984e9502a6c8cb0)), closes [#7](https://github.com/camunda/orchestration-cluster-api-dlang/issues/7)
