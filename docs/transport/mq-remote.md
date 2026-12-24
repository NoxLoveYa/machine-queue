# `mq remote`, `lib/hidden-run.js` and the environment

The controller side: `lib/remote-main.ps1` (`Invoke-RemoteMain`, the body of `mq remote`), `lib/hidden-run.js`, the environment. Index: [transport.md](../transport.md).

## `mq remote`

`mq remote [-Machine m] [--force] -- <command>`, `-Probe [-ProbeItems msvc,xwin]`, `-Attach <id>`, `-Stop <id> [-Internal]`, `-DryRun`, and the switches in the
header of `lib/remote-main.ps1`. **A run on a disabled machine is refused** (exit 1, with the machine's reason and the end of the disable); `--force` runs it there with a warning line; an invalid machine
is refused whatever `--force` says; `-Probe`, `-Attach`, `-Stop` and `-DryRun` are not refused ([config.md](../config.md#a-machine-a-command-is-pinned-to)). Exit codes: the command's, 124, 130, 3 (infrastructure: `-ResultFile` says `infra: true`), 1 (refused locally).
The sync commit is HEAD plus every uncommitted and untracked file in a temporary index; an untracked file that matches `*.exe *.dll *.node *.pdb *.run
*.idx *.dmp *.etl .env*`, the project's `SyncDenyPath`, or is over `SyncMaxMb` (20) stops the run before anything is written (`-AllowUntracked <glob>`
lets one through). The same holds in every initialised submodule ([Submodules](sync.md#submodules)). The local copy of a run's log is `<jobs dir>/remote-logs/<machine>-<run id>.log`. `lib/remote-main.ps1` runs by itself when started
as a script and exposes `Invoke-RemoteMain [string[]]` (it returns the exit code) when dot-sourced. A checkout without the queue's libraries
(`lib/job-lib.ps1`, `job-queue.ps1`, `job-journal.ps1`) runs without a journal entry. With them, a run nobody gave `-Journal <id>` writes one entry of its own (placement `direct`, the class and
preferred machine from the project's ranking; [journal.md](../journal.md)); a run given `-Journal` (the queue's) writes none.

## `lib/hidden-run.js`

Runs a command with no console window, at below-normal priority and half the threads (unless `CARGO_BUILD_JOBS` / `RUST_TEST_THREADS` are set); the
queue and a `Dispatcher.Wrapper` use it for a job on the controller. `--local "<reason>"` and `--journal <id>` in front are removed; without
`--journal` it writes a journal entry of its own, unless the command starts a script that journals itself (`mq`, `mq.ps1`, `job.ps1`, `remote.ps1`, and
the names in `MQ_JOURNALING_SCRIPTS`). Environment: `MQ_JOURNAL_DIR`, `MQ_JOBS_DIR`, `MQ_PROJECT`, `MQ_DISPATCHER`, `MQ_JOURNAL_ID` (tests).
A command that cannot be started ends with exit 127 and one line `hidden-run: cannot start <command>: <why>` (never a stack trace), and its journal entry says failed. A `.cmd` / `.bat` command (`npm.cmd`, `gradlew.bat`) is run through `cmd.exe /d /s /c` with every word in double quotes (Node refuses to spawn it directly); an argument holding a double quote, a percent sign or a line break is refused with 127, because `cmd.exe` would change it.

## Environment

| Variable | Meaning |
|---|---|
| `MQ_REMOTE_POLL_LIMIT`, `MQ_REMOTE_SLOT_LIMIT` | shorten the runner's two waits (the tests); the slot wait is capped at 43200 s (12 h), whatever the variable says: the agent's prune deletes a run's refs 24 h after its commit |
| `MQ_REMOTE_TEST_RUN_ID` | test hook: the run id of the first attempt of a direct `mq remote` (the tests make two controllers draw one id, [runner.md](runner.md#a-run-id-taken-by-another-job)) |
| `MQ_REMOTE_STALE_SECONDS` (30), `MQ_REMOTE_SYNC_LIMIT` (600) | the poller's heartbeat age and `syncing` time after which it stops the run (the tests shorten them; a whole number of 1 or more, else the default; `SyncLimit` in a machine or class row comes first) |
| `MQ_REMOTE_TEST_<NAME>` | a test hook of the agent or runner |
| `MQ_LIMITS` | the limits file when no path is given |
| `MQ_TEST_ROOT` | the base folder of the `test/remote-local-*.test.ps1` suites' per-run folders (default `C:\mq-test`) |
| `MQ_REMOTE_RUN` | set by the runner for the command: its run id |
