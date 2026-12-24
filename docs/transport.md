# Transport

How `mq remote` reaches a worker and runs one command there: the calls, the agent, the runner, the run folder and the
rules that keep a run from hanging. Controller code: `lib/remote-lib.ps1` (the calls and the files they build) and
`lib/remote-main.ps1` (`mq remote`). Worker code: `remote/agent.{ps1,sh}`, `remote/runner.{ps1,sh}` and
`remote/watchdog.{ps1,sh}`. Names in these docs are invented (`builder`, `mini`, project `app`).

| File | Covers |
|---|---|
| [transport/calls.md](transport/calls.md) | one call and its bootstrap, the agent and its actions, the prefix, heavy processes, the toolchain rule |
| [transport/runner.md](transport/runner.md) | the job file and the runner's fields, a run id taken by another job, the run folder and its exit codes, a runner that dies |
| [transport/sync.md](transport/sync.md) | the refs and the checked-out commit, the negotiation refs, shared and per-run folders, submodules |
| [transport/limits-and-usage.md](transport/limits-and-usage.md) | the hang rule and what a run used |
| [transport/mq-remote.md](transport/mq-remote.md) | the `mq remote` switches, `lib/hidden-run.js`, the environment |

## Folders: shared and per-run

[sync.md, Folders: shared and per-run](transport/sync.md#folders-shared-and-per-run).

## A runner that dies

[runner.md, A runner that dies](transport/runner.md#a-runner-that-dies).
