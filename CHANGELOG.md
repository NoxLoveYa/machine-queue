# Changelog

A change to the agent/runner protocol (the run folder files, the poll line, the bootstrap text) is marked **PROTOCOL**,
because old and new controllers share workers during an update.

## Unreleased

- Transport, controller and Windows worker: `lib/remote-lib.ps1`, `lib/remote-main.ps1` (`Invoke-RemoteMain`, the body of `mq remote`), `lib/job-limits.ps1`, `lib/hidden-run.js`, `remote/{agent,runner,watchdog}.ps1`, `examples/{ssh-config.example,sshd-windows.md,limits.example.psd1}`, `test/{remote,remote-local,compat}.test.ps1`, `test/hidden-run.test.mjs`, `docs/transport.md`. The Windows bootstrap text is unchanged from the extraction base (pinned by a test).
- **PROTOCOL** (additions; an older reader ignores them): the agent prelude variables `MQ_PREFIX` (default `mq`; names the owner marker `.<prefix>-owner`, the interactive task `<prefix>-run-<id>` and the `<prefix>-cleanup:` lines), `PathAppend` / `PATH_APPEND`, `HeavyMatch`, `HeavyIgnore`, `HeavyStateGlob`, `HeavyName` (`HEAVY_*`; `heavy=<name>` replaces `heavy=java`), `Channel` / `CHANNEL` (no `rustc=` line without it) and `ProbeMsvc` / `PROBE_XWIN`; the job file fields `prefix` / `JOB_PREFIX` and `pathAppend` / `JOB_PATH_APPEND`; the runner's variable `MQ_REMOTE_RUN` (was a project-specific name). The thread grant and the machine's `Env` now travel as the job file's `env` / `export` lines; `cargoBuildJobs` and `testThreads` are no longer read.
- The toolchain match applies only when the project config names a `Toolchain`; a mismatch is a permanent refusal (`Get-ToolchainRefusal`).
- The limits file gains `Rules` (`@{ Class; Match; Limit }`); it replaces the per-class `FullLimit`.
- Config core: `lib/config.ps1` (search paths, project config, user config), `lib/machines.ps1` (machine files, legacy file, validation, state, the `machines.json` snapshot), `bin/mq` with `mq machine list` and `probe`, examples, tests, `docs/config.md`.
- Repository skeleton: licence, leak check (`dev/leakcheck.mjs`), pre-push hook, README and CONTRIBUTING outlines.
