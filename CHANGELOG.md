# [11.0.0-alpha.68](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.67...v11.0.0-alpha.68) (2027-01-01)


### Features

* **runtime:** drive the remaining decisions through the Ada kernel machines ([#235](https://github.com/camunda/orchestration-cluster-api-dlang/issues/235)) ([6c7f3e7](https://github.com/camunda/orchestration-cluster-api-dlang/commit/6c7f3e7909e1440ce0e0c443b6cc6dce4a39cc39))

# [11.0.0-alpha.67](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.66...v11.0.0-alpha.67) (2027-01-01)


### Bug Fixes

* **gen:** regenerate artifacts ([3f96b97](https://github.com/camunda/orchestration-cluster-api-dlang/commit/3f96b976e54f6c4eaaeb5e68c8e86f39d8359f3c))


### Features

* **worker:** add a tenantFilter option to JobWorkerConfig ([#237](https://github.com/camunda/orchestration-cluster-api-dlang/issues/237)) ([09894db](https://github.com/camunda/orchestration-cluster-api-dlang/commit/09894dbb491eb10b3f292bc9ee7dcd02e4774b5c)), closes [#236](https://github.com/camunda/orchestration-cluster-api-dlang/issues/236)

# [11.0.0-alpha.66](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.65...v11.0.0-alpha.66) (2026-12-25)


### Bug Fixes

* **gen:** regenerate artifacts ([406b122](https://github.com/camunda/orchestration-cluster-api-dlang/commit/406b1224f01c50be21395256b56bdec313d95e85))

# [11.0.0-alpha.65](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.64...v11.0.0-alpha.65) (2026-12-23)


### Bug Fixes

* **runtime:** one FIFO pool admission order and reserved activation capacity ([#230](https://github.com/camunda/orchestration-cluster-api-dlang/issues/230)) ([7f64d26](https://github.com/camunda/orchestration-cluster-api-dlang/commit/7f64d26a7f5cf3cd4e4a314fe9df773936c63451)), closes [#225](https://github.com/camunda/orchestration-cluster-api-dlang/issues/225)

# [11.0.0-alpha.64](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.63...v11.0.0-alpha.64) (2026-12-22)


### Bug Fixes

* **transport:** give each pool its own connection cache and count real sockets ([#228](https://github.com/camunda/orchestration-cluster-api-dlang/issues/228)) ([a3819a9](https://github.com/camunda/orchestration-cluster-api-dlang/commit/a3819a91ca14ca3ca980631d943e59357bf17ad5)), closes [#223](https://github.com/camunda/orchestration-cluster-api-dlang/issues/223) [#212](https://github.com/camunda/orchestration-cluster-api-dlang/issues/212)

# [11.0.0-alpha.63](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.62...v11.0.0-alpha.63) (2026-12-22)


### Bug Fixes

* **transport:** retry job commands a full transport pool rejects locally ([#222](https://github.com/camunda/orchestration-cluster-api-dlang/issues/222)) ([38722fb](https://github.com/camunda/orchestration-cluster-api-dlang/commit/38722fb4320fbadc7ecdd93fa803029ee8eae6e9)), closes [#214](https://github.com/camunda/orchestration-cluster-api-dlang/issues/214)

# [11.0.0-alpha.62](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.61...v11.0.0-alpha.62) (2026-12-22)


### Bug Fixes

* **transport:** admit every REST call through the transport pool kernel ([#200](https://github.com/camunda/orchestration-cluster-api-dlang/issues/200)) ([5f3b6c4](https://github.com/camunda/orchestration-cluster-api-dlang/commit/5f3b6c4c44f73d7f52ff1a361ead29995ad0324b)), closes [#199](https://github.com/camunda/orchestration-cluster-api-dlang/issues/199) [#199](https://github.com/camunda/orchestration-cluster-api-dlang/issues/199) [#199](https://github.com/camunda/orchestration-cluster-api-dlang/issues/199)

# [11.0.0-alpha.61](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.60...v11.0.0-alpha.61) (2026-12-22)


### Bug Fixes

* **http:** re-send a job activation dropped on a stale keep-alive connection ([#216](https://github.com/camunda/orchestration-cluster-api-dlang/issues/216)) ([219fe0c](https://github.com/camunda/orchestration-cluster-api-dlang/commit/219fe0cf87ef96157e3a481a5c16528f7847cefe)), closes [#177](https://github.com/camunda/orchestration-cluster-api-dlang/issues/177) [#195](https://github.com/camunda/orchestration-cluster-api-dlang/issues/195)

# [11.0.0-alpha.60](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.59...v11.0.0-alpha.60) (2026-12-22)


### Bug Fixes

* **windows:** reach NO_PROXY hosts through a direct WinHTTP session ([#208](https://github.com/camunda/orchestration-cluster-api-dlang/issues/208)) ([94d9c07](https://github.com/camunda/orchestration-cluster-api-dlang/commit/94d9c077495600b67802cff9a63bd8546d6c4710)), closes [#207](https://github.com/camunda/orchestration-cluster-api-dlang/issues/207)

# [11.0.0-alpha.59](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.58...v11.0.0-alpha.59) (2026-12-22)


### Bug Fixes

* **http:** classify malformed token responses distinctly from outages ([#202](https://github.com/camunda/orchestration-cluster-api-dlang/issues/202)) ([1b1efd6](https://github.com/camunda/orchestration-cluster-api-dlang/commit/1b1efd695ac7c1a90f4959514903c698de272362)), closes [#180](https://github.com/camunda/orchestration-cluster-api-dlang/issues/180)

# [11.0.0-alpha.58](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.57...v11.0.0-alpha.58) (2026-12-21)


### Bug Fixes

* **gen:** regenerate artifacts ([2977f14](https://github.com/camunda/orchestration-cluster-api-dlang/commit/2977f14baff98cc23f3f8815b8e5ce8cbb864027))

# [11.0.0-alpha.57](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.56...v11.0.0-alpha.57) (2026-12-21)


### Bug Fixes

* **worker:** take the 401/403 activation wait from the kernel auth/poll machines ([#194](https://github.com/camunda/orchestration-cluster-api-dlang/issues/194)) ([8a46ff6](https://github.com/camunda/orchestration-cluster-api-dlang/commit/8a46ff650b752bc213697f753be8fabde9b97889)), closes [#193](https://github.com/camunda/orchestration-cluster-api-dlang/issues/193)

# [11.0.0-alpha.56](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.55...v11.0.0-alpha.56) (2026-12-20)


### Bug Fixes

* **worker:** revert activation backpressure handling to the alpha.24 behaviour ([#190](https://github.com/camunda/orchestration-cluster-api-dlang/issues/190)) ([fbfb5ec](https://github.com/camunda/orchestration-cluster-api-dlang/commit/fbfb5ec52301f4e1e5df8259135d92f1ba161334)), closes [#188](https://github.com/camunda/orchestration-cluster-api-dlang/issues/188) [#186](https://github.com/camunda/orchestration-cluster-api-dlang/issues/186)

# [11.0.0-alpha.55](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.54...v11.0.0-alpha.55) (2026-12-20)


### Bug Fixes

* **worker:** back off activation backpressure independently (Ada 118) ([#188](https://github.com/camunda/orchestration-cluster-api-dlang/issues/188)) ([1c5a24d](https://github.com/camunda/orchestration-cluster-api-dlang/commit/1c5a24d08bb94b2a235f9b8dfd8c5c4d0c581238)), closes [#187](https://github.com/camunda/orchestration-cluster-api-dlang/issues/187)

# [11.0.0-alpha.54](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.53...v11.0.0-alpha.54) (2026-12-19)


### Bug Fixes

* **worker:** pace activation backpressure at the poll floor, not the error backoff ([#186](https://github.com/camunda/orchestration-cluster-api-dlang/issues/186)) ([a563854](https://github.com/camunda/orchestration-cluster-api-dlang/commit/a563854cc41db564f5103a76341e06a231592bd2)), closes [camunda/orchestration-cluster-api-ada#115](https://github.com/camunda/orchestration-cluster-api-ada/issues/115) [#185](https://github.com/camunda/orchestration-cluster-api-dlang/issues/185)

# [11.0.0-alpha.53](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.52...v11.0.0-alpha.53) (2026-12-19)


### Features

* re-vendor Ada contract traces and replay retry, http gate, poll, auth and initiation ([#183](https://github.com/camunda/orchestration-cluster-api-dlang/issues/183)) ([0eea441](https://github.com/camunda/orchestration-cluster-api-dlang/commit/0eea4419e8ee757e837df18871ff161516a52e54)), closes [#168](https://github.com/camunda/orchestration-cluster-api-dlang/issues/168) [#171](https://github.com/camunda/orchestration-cluster-api-dlang/issues/171) [#173](https://github.com/camunda/orchestration-cluster-api-dlang/issues/173)

# [11.0.0-alpha.52](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.51...v11.0.0-alpha.52) (2026-12-19)


### Bug Fixes

* **gen:** regenerate artifacts ([5e6ca78](https://github.com/camunda/orchestration-cluster-api-dlang/commit/5e6ca7865cd833141e0344ece727a6f3553557ee))
* **worker:** stop libcurl from silently re-sending a dropped job activation ([#184](https://github.com/camunda/orchestration-cluster-api-dlang/issues/184)) ([b45dc72](https://github.com/camunda/orchestration-cluster-api-dlang/commit/b45dc72219605b8daadcd45b9e90eb3d0a63da67)), closes [#177](https://github.com/camunda/orchestration-cluster-api-dlang/issues/177)

# [11.0.0-alpha.51](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.50...v11.0.0-alpha.51) (2026-12-18)


### Bug Fixes

* **gen:** regenerate artifacts ([a5dc5c5](https://github.com/camunda/orchestration-cluster-api-dlang/commit/a5dc5c559ed4f185121c49a44e1eb48a6d4b76c1))

# [11.0.0-alpha.50](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.49...v11.0.0-alpha.50) (2026-12-17)


### Bug Fixes

* **worker:** activation error backoff and streak reset per the poll contract ([#178](https://github.com/camunda/orchestration-cluster-api-dlang/issues/178)) ([5883821](https://github.com/camunda/orchestration-cluster-api-dlang/commit/5883821a890e61e1e04f92e2dfe13bc1b9e88aa4)), closes [#175](https://github.com/camunda/orchestration-cluster-api-dlang/issues/175)

# [11.0.0-alpha.49](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.48...v11.0.0-alpha.49) (2026-12-17)


### Bug Fixes

* stop libcurl's hidden re-send of job commands ([#179](https://github.com/camunda/orchestration-cluster-api-dlang/issues/179)) ([991de13](https://github.com/camunda/orchestration-cluster-api-dlang/commit/991de13830e0a28ef8eb7cb6666ca5c9f85003ff)), closes [#176](https://github.com/camunda/orchestration-cluster-api-dlang/issues/176)

# [11.0.0-alpha.48](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.47...v11.0.0-alpha.48) (2026-12-17)


### Bug Fixes

* **gen:** regenerate artifacts ([feed238](https://github.com/camunda/orchestration-cluster-api-dlang/commit/feed2382efd5e7eea191a71b6c4119602cf54e19))

# [11.0.0-alpha.47](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.46...v11.0.0-alpha.47) (2026-12-17)


### Features

* fail fast on 429/503 for initiating calls, opt-in retry ([#172](https://github.com/camunda/orchestration-cluster-api-dlang/issues/172)) ([5d21974](https://github.com/camunda/orchestration-cluster-api-dlang/commit/5d219745c5c07df6b2eee40448ba69cc3fbdb6bb)), closes [#171](https://github.com/camunda/orchestration-cluster-api-dlang/issues/171) [#173](https://github.com/camunda/orchestration-cluster-api-dlang/issues/173)

# [11.0.0-alpha.46](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.45...v11.0.0-alpha.46) (2026-12-16)


### Bug Fixes

* don't auto-retry createProcessInstance after an unknown outcome ([#169](https://github.com/camunda/orchestration-cluster-api-dlang/issues/169)) ([36887e6](https://github.com/camunda/orchestration-cluster-api-dlang/commit/36887e620ade82fda1407edd9d4f6f1934c9abd7)), closes [#168](https://github.com/camunda/orchestration-cluster-api-dlang/issues/168)

# [11.0.0-alpha.45](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.44...v11.0.0-alpha.45) (2026-12-16)


### Bug Fixes

* **gen:** regenerate artifacts ([65c0002](https://github.com/camunda/orchestration-cluster-api-dlang/commit/65c00028bd93f81785cbe868561f9ba0b1622b06))

# [11.0.0-alpha.44](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.43...v11.0.0-alpha.44) (2026-12-14)


### Bug Fixes

* **gen:** regenerate artifacts ([65c4e59](https://github.com/camunda/orchestration-cluster-api-dlang/commit/65c4e595328a99222b327a398c800fca0d8139bf))

# [11.0.0-alpha.43](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.42...v11.0.0-alpha.43) (2026-12-14)


### Features

* **worker:** stop transport retries of a handler-issued job command at the shutdown deadline ([#147](https://github.com/camunda/orchestration-cluster-api-dlang/issues/147)) ([2a4ff00](https://github.com/camunda/orchestration-cluster-api-dlang/commit/2a4ff006786bffa78e9642add23ab050bb682e3b)), closes [#94](https://github.com/camunda/orchestration-cluster-api-dlang/issues/94)

# [11.0.0-alpha.42](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.41...v11.0.0-alpha.42) (2026-12-14)


### Bug Fixes

* **gen:** regenerate artifacts ([a10ea2b](https://github.com/camunda/orchestration-cluster-api-dlang/commit/a10ea2be5e456f06c1d16ef30fddb92a0b2e61d4))

# [11.0.0-alpha.41](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.40...v11.0.0-alpha.41) (2026-12-14)


### Bug Fixes

* **api-compat:** key suppressions on the full overload set ([#145](https://github.com/camunda/orchestration-cluster-api-dlang/issues/145)) ([b5c4fd8](https://github.com/camunda/orchestration-cluster-api-dlang/commit/b5c4fd89532e3da8450eedb7053b4fe97c5f9d01)), closes [#72](https://github.com/camunda/orchestration-cluster-api-dlang/issues/72)

# [11.0.0-alpha.40](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.39...v11.0.0-alpha.40) (2026-12-14)


### Bug Fixes

* **test:** retry the slow test server's select/receive on EINTR ([#144](https://github.com/camunda/orchestration-cluster-api-dlang/issues/144)) ([21d9c75](https://github.com/camunda/orchestration-cluster-api-dlang/commit/21d9c75d294ec2e0dea80306c3b03d43e9c8493e))

# [11.0.0-alpha.39](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.38...v11.0.0-alpha.39) (2026-12-14)


### Bug Fixes

* **gen:** regenerate artifacts ([98230c0](https://github.com/camunda/orchestration-cluster-api-dlang/commit/98230c0806590cb5179e085617f082ec27e3e861))

# [11.0.0-alpha.38](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.37...v11.0.0-alpha.38) (2026-12-09)


### Bug Fixes

* **gen:** regenerate artifacts ([914891b](https://github.com/camunda/orchestration-cluster-api-dlang/commit/914891b95c2202b35ec38695963ae0f4e5c4da3b))

# [11.0.0-alpha.37](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.36...v11.0.0-alpha.37) (2026-12-09)


### Features

* add example coverage for searchCases ([#135](https://github.com/camunda/orchestration-cluster-api-dlang/issues/135)) ([5a2a256](https://github.com/camunda/orchestration-cluster-api-dlang/commit/5a2a256db635e67c875df4b1b412d77fb29aff4f))

# [11.0.0-alpha.36](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.35...v11.0.0-alpha.36) (2026-12-09)


### Bug Fixes

* decode absent or null keys as empty instead of "null" ([#136](https://github.com/camunda/orchestration-cluster-api-dlang/issues/136)) ([c05c75f](https://github.com/camunda/orchestration-cluster-api-dlang/commit/c05c75ff9223fad1cb0941e7f2e4ad0fac46f448))
* **gen:** regenerate artifacts ([256c03f](https://github.com/camunda/orchestration-cluster-api-dlang/commit/256c03f2e69a3db6f01de895055ef1c25b4dc62d))

# [11.0.0-alpha.35](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.34...v11.0.0-alpha.35) (2026-12-08)


### Features

* **worker:** settle job commands through the contract settle kernel ([#132](https://github.com/camunda/orchestration-cluster-api-dlang/issues/132)) ([71bb152](https://github.com/camunda/orchestration-cluster-api-dlang/commit/71bb152f1fe290992d9811c457315ae757296fd3)), closes [#131](https://github.com/camunda/orchestration-cluster-api-dlang/issues/131)

# [11.0.0-alpha.34](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.33...v11.0.0-alpha.34) (2026-12-08)


### Bug Fixes

* **gen:** regenerate artifacts ([f144df0](https://github.com/camunda/orchestration-cluster-api-dlang/commit/f144df0a05b43613c6a02cec49707f7360bb14b1))

# [11.0.0-alpha.33](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.32...v11.0.0-alpha.33) (2026-12-07)


### Bug Fixes

* **gen:** regenerate artifacts ([2ef1361](https://github.com/camunda/orchestration-cluster-api-dlang/commit/2ef1361cd409b4ce202b59a585a389c3316d665c))
* **worker:** send variables, result and businessId from job surfaces ([#128](https://github.com/camunda/orchestration-cluster-api-dlang/issues/128)) ([06aef96](https://github.com/camunda/orchestration-cluster-api-dlang/commit/06aef966ce6be60d0af876c2cd037395a90b3754)), closes [#127](https://github.com/camunda/orchestration-cluster-api-dlang/issues/127)

# [11.0.0-alpha.32](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.31...v11.0.0-alpha.32) (2026-12-07)


### Bug Fixes

* **gen:** regenerate artifacts ([d216975](https://github.com/camunda/orchestration-cluster-api-dlang/commit/d216975ecae5cdb95e4c4dc11dbaa47952bd4848))
* Windows keystore CSPRNG and TLS hardening (CNSA 1.0 guidance) ([#123](https://github.com/camunda/orchestration-cluster-api-dlang/issues/123)) ([cd22dee](https://github.com/camunda/orchestration-cluster-api-dlang/commit/cd22deee1c09ce3a8e6278a30ac6fa2bcde8b723)), closes [#122](https://github.com/camunda/orchestration-cluster-api-dlang/issues/122)


### Features

* document post-quantum TLS and guard against pinned TLS groups ([#119](https://github.com/camunda/orchestration-cluster-api-dlang/issues/119)) ([c38bf28](https://github.com/camunda/orchestration-cluster-api-dlang/commit/c38bf28cca0a31dad5dbc07dfc44c488e364334d)), closes [#118](https://github.com/camunda/orchestration-cluster-api-dlang/issues/118)
* static bearer token auth (CAMUNDA_AUTH_STRATEGY=BEARER) ([#121](https://github.com/camunda/orchestration-cluster-api-dlang/issues/121)) ([487397c](https://github.com/camunda/orchestration-cluster-api-dlang/commit/487397cec80fd398715ddc8b529d3be1de0ed3e9)), closes [#120](https://github.com/camunda/orchestration-cluster-api-dlang/issues/120)

# [11.0.0-alpha.31](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.30...v11.0.0-alpha.31) (2026-12-03)


### Bug Fixes

* **gen:** regenerate artifacts ([2e9a864](https://github.com/camunda/orchestration-cluster-api-dlang/commit/2e9a86454305315400c6a407c416e62470643b89))

# [11.0.0-alpha.30](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.29...v11.0.0-alpha.30) (2026-11-30)


### Features

* **worker:** test engine-deadline retry cutoff, warn on definite job-command failures ([#96](https://github.com/camunda/orchestration-cluster-api-dlang/issues/96)) ([a4ca60f](https://github.com/camunda/orchestration-cluster-api-dlang/commit/a4ca60fa859e1b2b276ca88e6821ea29c3611387)), closes [#95](https://github.com/camunda/orchestration-cluster-api-dlang/issues/95)

# [11.0.0-alpha.29](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.28...v11.0.0-alpha.29) (2026-11-30)


### Bug Fixes

* **gen:** regenerate artifacts ([f8cf167](https://github.com/camunda/orchestration-cluster-api-dlang/commit/f8cf167e10e9ce4527522215c6a6965dce19f885))


### Features

* replay the contract kernel and call it from the SDK ([#102](https://github.com/camunda/orchestration-cluster-api-dlang/issues/102)) ([19521a9](https://github.com/camunda/orchestration-cluster-api-dlang/commit/19521a99d142a6816783602a585233a32437e325))

# [11.0.0-alpha.28](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.27...v11.0.0-alpha.28) (2026-11-30)


### Bug Fixes

* **worker:** keep a job command UNKNOWN when its retry after a 504 cannot be sent ([#93](https://github.com/camunda/orchestration-cluster-api-dlang/issues/93)) ([c436fd2](https://github.com/camunda/orchestration-cluster-api-dlang/commit/c436fd20891fec0d680fd61999b1f772030cf93a)), closes [#91](https://github.com/camunda/orchestration-cluster-api-dlang/issues/91)

# [11.0.0-alpha.27](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.26...v11.0.0-alpha.27) (2026-11-30)


### Features

* fence job command retries by lease token; add unfenced retry switch ([#87](https://github.com/camunda/orchestration-cluster-api-dlang/issues/87)) ([3611788](https://github.com/camunda/orchestration-cluster-api-dlang/commit/36117883f9e558789d024a9086654fdbd9e521ab)), closes [#84](https://github.com/camunda/orchestration-cluster-api-dlang/issues/84)

# [11.0.0-alpha.26](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.25...v11.0.0-alpha.26) (2026-11-30)


### Features

* **worker:** skip the automatic command when the handler settled the job ([#92](https://github.com/camunda/orchestration-cluster-api-dlang/issues/92)) ([f25bb89](https://github.com/camunda/orchestration-cluster-api-dlang/commit/f25bb8955e013cb0f47e98ae4f42197958605889)), closes [#90](https://github.com/camunda/orchestration-cluster-api-dlang/issues/90)

# [11.0.0-alpha.25](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.24...v11.0.0-alpha.25) (2026-11-30)


### Bug Fixes

* **worker:** report each held job exactly once at a shutdown timeout ([#89](https://github.com/camunda/orchestration-cluster-api-dlang/issues/89)) ([c91fea3](https://github.com/camunda/orchestration-cluster-api-dlang/commit/c91fea3d5fc552eff71c01d0db69d569b9aab7bf)), closes [#88](https://github.com/camunda/orchestration-cluster-api-dlang/issues/88)

# [11.0.0-alpha.24](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.23...v11.0.0-alpha.24) (2026-11-29)


### Bug Fixes

* **auth:** bound OAuth disk cache I/O so a hung filesystem cannot block token preparation or close ([#83](https://github.com/camunda/orchestration-cluster-api-dlang/issues/83)) ([ac24442](https://github.com/camunda/orchestration-cluster-api-dlang/commit/ac244427febc4660de710e47dec52e355d6643e8)), closes [#82](https://github.com/camunda/orchestration-cluster-api-dlang/issues/82)
* join SDK I/O threads on close and bound shutdown tests ([#80](https://github.com/camunda/orchestration-cluster-api-dlang/issues/80)) ([b2f9a22](https://github.com/camunda/orchestration-cluster-api-dlang/commit/b2f9a2292d875e3d608b8936d6936fb1e9471158)), closes [#79](https://github.com/camunda/orchestration-cluster-api-dlang/issues/79)
* retry job commands only when not applied (429/503) ([#77](https://github.com/camunda/orchestration-cluster-api-dlang/issues/77)) ([7f1c822](https://github.com/camunda/orchestration-cluster-api-dlang/commit/7f1c8223d4a77ad956477cd56b9156e42245f021)), closes [#76](https://github.com/camunda/orchestration-cluster-api-dlang/issues/76)

# [11.0.0-alpha.23](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.22...v11.0.0-alpha.23) (2026-11-26)


### Bug Fixes

* **scripts:** make test-repair-release.sh fail closed outside its fixture ([#75](https://github.com/camunda/orchestration-cluster-api-dlang/issues/75)) ([39ab6d4](https://github.com/camunda/orchestration-cluster-api-dlang/commit/39ab6d4475a352ac03514bbf8d7e9345f9e74f92)), closes [#74](https://github.com/camunda/orchestration-cluster-api-dlang/issues/74)

# [11.0.0-alpha.22](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.21...v11.0.0-alpha.22) (2026-11-26)


### Features

* **worker:** adopt the SPARK-proved JobWorker contract and replay its golden traces ([#73](https://github.com/camunda/orchestration-cluster-api-dlang/issues/73)) ([42d9d1f](https://github.com/camunda/orchestration-cluster-api-dlang/commit/42d9d1fec6a1a8810bcfe7c5c2482444f0f618b4)), closes [#68](https://github.com/camunda/orchestration-cluster-api-dlang/issues/68)

# [11.0.0-alpha.21](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.20...v11.0.0-alpha.21) (2026-11-26)


### Bug Fixes

* **gen:** regenerate artifacts ([0ce2585](https://github.com/camunda/orchestration-cluster-api-dlang/commit/0ce258545099a80e901dd674e30ac7bed928dca9))


### Features

* something after the tag ([6ec091f](https://github.com/camunda/orchestration-cluster-api-dlang/commit/6ec091fe87e52c49cd0d76dfc87464ac5d3dcaf6))
* work after the tag ([9e5dafe](https://github.com/camunda/orchestration-cluster-api-dlang/commit/9e5dafe011be0dd165b58d36be37d6f4e21009b0))

# [11.0.0-alpha.20](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.19...v11.0.0-alpha.20) (2026-11-26)


### Bug Fixes

* account for jobs when a handler thread dies and bound worker shutdown ([#67](https://github.com/camunda/orchestration-cluster-api-dlang/issues/67)) ([e54030c](https://github.com/camunda/orchestration-cluster-api-dlang/commit/e54030ce0f1f116ef8f2e5203f01097c71130bc6)), closes [#66](https://github.com/camunda/orchestration-cluster-api-dlang/issues/66)
* **gen:** regenerate artifacts ([f666e94](https://github.com/camunda/orchestration-cluster-api-dlang/commit/f666e9487aa0a740d2f09d5965f5107f94603c89))

# [11.0.0-alpha.19](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.18...v11.0.0-alpha.19) (2026-11-25)


### Bug Fixes

* **runtime:** join ended daemon threads so I/O-thread restarts don't leak ([#62](https://github.com/camunda/orchestration-cluster-api-dlang/issues/62)) ([a6d725a](https://github.com/camunda/orchestration-cluster-api-dlang/commit/a6d725a27a01aa71ee3c7ad1a0fe8e29ca941140)), closes [#61](https://github.com/camunda/orchestration-cluster-api-dlang/issues/61)

# [11.0.0-alpha.18](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.17...v11.0.0-alpha.18) (2026-11-25)


### Bug Fixes

* **runtime:** per-backend, version-gated checks for inline mTLS cert/key/CA blobs ([#59](https://github.com/camunda/orchestration-cluster-api-dlang/issues/59)) ([2955b29](https://github.com/camunda/orchestration-cluster-api-dlang/commit/2955b294082672c91fa00e2d4a7584849ed8a750)), closes [#58](https://github.com/camunda/orchestration-cluster-api-dlang/issues/58)

# [11.0.0-alpha.17](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.16...v11.0.0-alpha.17) (2026-11-24)


### Bug Fixes

* **gen:** regenerate artifacts ([743c31d](https://github.com/camunda/orchestration-cluster-api-dlang/commit/743c31d1ac5cf18f03ff491b431cb02abb194dae))


### Features

* **worker:** run engine I/O on a per-client curl-multi I/O thread ([#55](https://github.com/camunda/orchestration-cluster-api-dlang/issues/55)) ([031bfe4](https://github.com/camunda/orchestration-cluster-api-dlang/commit/031bfe4288394f3de7210621592e7c5f5821fcda)), closes [#54](https://github.com/camunda/orchestration-cluster-api-dlang/issues/54)

# [11.0.0-alpha.16](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.15...v11.0.0-alpha.16) (2026-11-24)


### Bug Fixes

* **gen:** regenerate artifacts ([546d5cc](https://github.com/camunda/orchestration-cluster-api-dlang/commit/546d5ccb543b06ebb1d69c694476b93d711f0368))


### Features

* elastic JobWorker handler pool and GC tuning guidance ([#53](https://github.com/camunda/orchestration-cluster-api-dlang/issues/53)) ([9db920c](https://github.com/camunda/orchestration-cluster-api-dlang/commit/9db920ca48de0f6b3c37db9d25f81d9202b8ed92)), closes [#52](https://github.com/camunda/orchestration-cluster-api-dlang/issues/52)

# [11.0.0-alpha.15](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.14...v11.0.0-alpha.15) (2026-11-23)


### Bug Fixes

* do not gate job activation and job commands on backpressure ([#50](https://github.com/camunda/orchestration-cluster-api-dlang/issues/50)) ([2cd8c69](https://github.com/camunda/orchestration-cluster-api-dlang/commit/2cd8c693a7a84e51cea17d8545e2109e6fdafb9c)), closes [#49](https://github.com/camunda/orchestration-cluster-api-dlang/issues/49) [#49](https://github.com/camunda/orchestration-cluster-api-dlang/issues/49)

# [11.0.0-alpha.14](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.13...v11.0.0-alpha.14) (2026-11-22)


### Features

* **gen:** honour optionalTenantIdInBody from bundler 2.5.1 metadata ([#48](https://github.com/camunda/orchestration-cluster-api-dlang/issues/48)) ([10628b0](https://github.com/camunda/orchestration-cluster-api-dlang/commit/10628b08b33e07a0b734baf9c8dacf25660b748f)), closes [#40](https://github.com/camunda/orchestration-cluster-api-dlang/issues/40)

# [11.0.0-alpha.13](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.12...v11.0.0-alpha.13) (2026-11-21)


### Bug Fixes

* **gen:** derive default-tenant injection from the body shape ([#37](https://github.com/camunda/orchestration-cluster-api-dlang/issues/37)) ([e1228e7](https://github.com/camunda/orchestration-cluster-api-dlang/commit/e1228e797e18791df185d101ba351ce5d3b5bbab)), closes [#36](https://github.com/camunda/orchestration-cluster-api-dlang/issues/36)
* **gen:** regenerate artifacts ([a336a37](https://github.com/camunda/orchestration-cluster-api-dlang/commit/a336a373a40f5fb2fbf73a7b4d959dcb419d2c87))

# [11.0.0-alpha.12](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.11...v11.0.0-alpha.12) (2026-11-20)


### Bug Fixes

* **runtime:** keep PKCS[#12](https://github.com/camunda/orchestration-cluster-api-dlang/issues/12) keys in SDK-owned containers on Windows ([#35](https://github.com/camunda/orchestration-cluster-api-dlang/issues/35)) ([6b5544d](https://github.com/camunda/orchestration-cluster-api-dlang/commit/6b5544dce6de132ec9b1532dac0d632be7799eee)), closes [#32](https://github.com/camunda/orchestration-cluster-api-dlang/issues/32) [PKCS#8](https://github.com/PKCS/issues/8) [#34](https://github.com/camunda/orchestration-cluster-api-dlang/issues/34)

# [11.0.0-alpha.11](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.10...v11.0.0-alpha.11) (2026-11-20)


### Bug Fixes

* **gen:** regenerate artifacts ([1da6bb8](https://github.com/camunda/orchestration-cluster-api-dlang/commit/1da6bb82b0b03f21b08a67f67db6aec224b09f77))

# [11.0.0-alpha.10](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.9...v11.0.0-alpha.10) (2026-11-19)


### Features

* **runtime:** custom CA, revocation and mTLS on WinHTTP ([#28](https://github.com/camunda/orchestration-cluster-api-dlang/issues/28) phase 3) ([#32](https://github.com/camunda/orchestration-cluster-api-dlang/issues/32)) ([e77d470](https://github.com/camunda/orchestration-cluster-api-dlang/commit/e77d470da3b6a17b317d3fe4c3d7806a13134d1f)), closes [PKCS#8](https://github.com/PKCS/issues/8) [PKCS#12](https://github.com/PKCS/issues/12) [PKCS#12](https://github.com/PKCS/issues/12) [PKCS#1](https://github.com/PKCS/issues/1) [PKCS#8](https://github.com/PKCS/issues/8) [PKCS#1](https://github.com/PKCS/issues/1) [PKCS#1](https://github.com/PKCS/issues/1) [PKCS#12](https://github.com/PKCS/issues/12) [PKCS#12](https://github.com/PKCS/issues/12) [PKCS#12](https://github.com/PKCS/issues/12) [PKCS#8](https://github.com/PKCS/issues/8) [PKCS#12](https://github.com/PKCS/issues/12) [PKCS#12](https://github.com/PKCS/issues/12)

# [11.0.0-alpha.9](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.8...v11.0.0-alpha.9) (2026-11-19)


### Bug Fixes

* **runtime:** honour inline mTLS PEM (CAMUNDA_MTLS_CA/CERT/KEY) ([#31](https://github.com/camunda/orchestration-cluster-api-dlang/issues/31)) ([ce8ba2b](https://github.com/camunda/orchestration-cluster-api-dlang/commit/ce8ba2bb9b0be16fc01d404a53f90ae6b55b905d)), closes [#28](https://github.com/camunda/orchestration-cluster-api-dlang/issues/28)

# [11.0.0-alpha.8](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.7...v11.0.0-alpha.8) (2026-11-19)


### Features

* **runtime:** native WinHTTP backend on Windows ([#29](https://github.com/camunda/orchestration-cluster-api-dlang/issues/29)) ([5567097](https://github.com/camunda/orchestration-cluster-api-dlang/commit/55670970acd197b3e8494203fcc8f47a9f82ff4a))

# [11.0.0-alpha.7](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.6...v11.0.0-alpha.7) (2026-11-19)


### Bug Fixes

* **gen:** regenerate artifacts ([4f156e5](https://github.com/camunda/orchestration-cluster-api-dlang/commit/4f156e5b12379614706c276c455bfcf5f9e618a5))
* **runtime:** link libcurl on POSIX only; test on Windows ([#27](https://github.com/camunda/orchestration-cluster-api-dlang/issues/27)) ([cc9e087](https://github.com/camunda/orchestration-cluster-api-dlang/commit/cc9e0873fb564f1af6ef66be0c7e4e8cebd98413))

# [11.0.0-alpha.6](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.5...v11.0.0-alpha.6) (2026-11-16)


* feat!: concurrent job worker, thread-safe client, keep-alive HTTP ([#22](https://github.com/camunda/orchestration-cluster-api-dlang/issues/22)) ([8810347](https://github.com/camunda/orchestration-cluster-api-dlang/commit/88103473093a033d0793d71ca378e5c515b1fbc1))


### BREAKING CHANGES

* JobWorkerConfig.maxJobsToActivate is renamed
maxJobsActive and now caps jobs in flight; JobWorker.pollOnce is removed;
run takes a `JobAction function(Job)` (or function plus sendable context)
instead of a delegate, and runs it on several threads at once;
JobWorkerConfig numeric/name fields default to 0/null (unset) and are
resolved when the worker is created.

* docs: per-thread file descriptors and the macOS select() limit

# [11.0.0-alpha.5](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.4...v11.0.0-alpha.5) (2026-11-15)


### Bug Fixes

* send the default tenant (<default> unless configured) on tenant-scoped commands ([#16](https://github.com/camunda/orchestration-cluster-api-dlang/issues/16)) ([9f9e44f](https://github.com/camunda/orchestration-cluster-api-dlang/commit/9f9e44fa4190c044e3b6afdfdfb5e99212258ad4)), closes [#14](https://github.com/camunda/orchestration-cluster-api-dlang/issues/14) [#10](https://github.com/camunda/orchestration-cluster-api-dlang/issues/10)

# [11.0.0-alpha.4](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.3...v11.0.0-alpha.4) (2026-11-14)


### Features

* **openapi:** add :openapi subpackage, a hardened OpenAPI reader ([#19](https://github.com/camunda/orchestration-cluster-api-dlang/issues/19)) ([b2946ef](https://github.com/camunda/orchestration-cluster-api-dlang/commit/b2946ef4aeecd36b422a4c82d73827d23447e0bb)), closes [#15](https://github.com/camunda/orchestration-cluster-api-dlang/issues/15)

# [11.0.0-alpha.3](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.2...v11.0.0-alpha.3) (2026-11-14)


### Features

* **runtime:** custom HTTP headers on every request ([#12](https://github.com/camunda/orchestration-cluster-api-dlang/issues/12)) ([8d57e09](https://github.com/camunda/orchestration-cluster-api-dlang/commit/8d57e09b1c0be18811068aa5aeb63c35b538ef95)), closes [#11](https://github.com/camunda/orchestration-cluster-api-dlang/issues/11)

# [11.0.0-alpha.2](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.1...v11.0.0-alpha.2) (2026-11-14)


### Bug Fixes

* **release:** drop the version field from dub.json ([a6cef14](https://github.com/camunda/orchestration-cluster-api-dlang/commit/a6cef14d524f4909a9a3258b697bf23d5a0a4544))

# [11.0.0-alpha.1](https://github.com/camunda/orchestration-cluster-api-dlang/compare/v11.0.0-alpha.0...v11.0.0-alpha.1) (2026-11-13)


### Bug Fixes

* apply the default tenant to every request with an optional tenantId ([0c3a6e9](https://github.com/camunda/orchestration-cluster-api-dlang/commit/0c3a6e908a60ad0d3a6bffc5ce68bb94188ac5eb)), closes [#8](https://github.com/camunda/orchestration-cluster-api-dlang/issues/8)
* **http:** send bodies with their Content-Type; PUT/PATCH bodies; no Content-Type without a body ([cd54283](https://github.com/camunda/orchestration-cluster-api-dlang/commit/cd54283ddfb1f502590d8842f4fb520dd45a1e5a)), closes [#5](https://github.com/camunda/orchestration-cluster-api-dlang/issues/5)
* resolve cluster-admin operations against the bare root server ([63ff834](https://github.com/camunda/orchestration-cluster-api-dlang/commit/63ff834fdbf9e8cd9a33c4d73d4162d4b92345ff)), closes [#6](https://github.com/camunda/orchestration-cluster-api-dlang/issues/6)


### Features

* multipart createDocument/createDocuments with a shared multipart builder ([b5ddb1d](https://github.com/camunda/orchestration-cluster-api-dlang/commit/b5ddb1d0309fc97f603ade70936128ce268eff76)), closes [#7](https://github.com/camunda/orchestration-cluster-api-dlang/issues/7)
