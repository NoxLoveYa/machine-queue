# Changelog

A change to the agent/runner protocol (the run folder files, the poll line, the bootstrap text) is marked **PROTOCOL**,
because old and new controllers share workers during an update.

## Unreleased

- Queue engine tests, part 2: `test/job.test.ps1` gains the dispatcher's admission under its lock, the heavy reserve in the room, the estimate caches, jumps, the wait text, `Get-AttemptEnv`, `Get-NeedTableEntry`, `Test-SelfTestAllowed`, the knobs and the changed signatures; `test/job-loop.test.ps1` covers an attempt given back (`Requeue`), the loop's calls to the job journal (against fakes), a stopped job and the give-up knob.
- Queue engine: `lib/job-lib.ps1` (ranking with `os:` entries, class of a command, hooks, the dispatcher policy with `Fallback` and `Split`, `Heavy`, the hold and short-job jumps, disabled and invalid machines, jobs that no machine can ever take), `lib/job-queue.ps1` (leases, tickets, admission, the wait loop), `lib/presets/cargo.ps1`, `examples/ranking.example.psd1`, `examples/hooks.example.ps1`, `test/job.test.ps1`, `docs/scheduler.md`.
- Config core: `lib/config.ps1` (search paths, project config, user config), `lib/machines.ps1` (machine files, legacy file, validation, state, the `machines.json` snapshot), `bin/mq` with `mq machine list` and `probe`, examples, tests, `docs/config.md`.
- Repository skeleton: licence, leak check (`dev/leakcheck.mjs`), pre-push hook, README and CONTRIBUTING outlines.
