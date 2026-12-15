# The job file, the runner and the run folder

What `start` carries, what the runner does with it, the files of a run and how a run ends when its runner dies. The code is `lib/remote-lib.ps1` (`New-JobFile`) and `remote/runner.{ps1,sh}`. Index: [transport.md](../transport.md).

## The job file and the runner

`start` carries the job file: JSON on Windows (`job.json`), a sourced sh file on macOS (`job.sh`, an array `JOB_CMD=(...)` for the command).

| Windows field / macOS variable | Meaning |
|---|---|
| `runId`, `root`, `worktree`, `ref`, `slots` / `JOB_RUN_ID`, `JOB_ROOT`, `JOB_WORKTREE`, `JOB_REF`, `JOB_SLOTS` | the run (`yyyyMMdd-HHmmss-` and 8 hex digits; the 4 of older controllers are accepted), the build root, the worktree key (its folder is `wt/<worktree key>`, or `wt/<worktree key>@<n>` for a per-run checkout), the pushed ref `wip-run/<run id>`, the slot count (the machine's `MaxJobs`) |
| `commit`, `checkout` / `JOB_COMMIT`, `JOB_CHECKOUT` | the sha the runner must find at `HEAD` after its checkout (required: a job file without one ends as infrastructure); `per-run` or `shared` (default; anything but `per-run` is shared), see [Sync](sync.md#sync-the-refs-and-the-checked-out-commit) and [Folders](sync.md#folders-shared-and-per-run) |
| `subs` / `JOB_SUBS+=(key=sha)` | the submodules pushed for this run, key (16 hex of the SHA-1 of the path) → sha; one the runner does not find as sent ends the run as infrastructure ([Submodules](sync.md#submodules)). Absent from an older controller's job |
| `autocrlf`, `repoId`, `ownerPath`, `clonePath` / `JOB_AUTOCRLF`, `JOB_REPO_ID`, `JOB_OWNER_PATH`, `JOB_CLONE_PATH` | git setting and the data of the owner marker |
| `pollLimit`, `slotLimit` / `JOB_POLL_LIMIT`, `JOB_SLOT_LIMIT` | seconds without a poll before the run stops (infra), and waiting for a free slot before it gives up (infra; the controller caps it at 43200, 12 h) |
| `limit`, `idleSeconds`, `idleCpuSeconds` / `JOB_LIMIT`, `JOB_IDLE_SECONDS`, `JOB_IDLE_CPU` | the time limit and the hang rule ([limits-and-usage.md](limits-and-usage.md#the-hang-rule)); 0 = off |
| `env` / `JOB_ENV+=(NAME=value)` lines | the command's variables, later winning: the machine's `Env`, the thread grant (`CARGO_BUILD_JOBS`, `RUST_TEST_THREADS`, capped by the machine's `CargoBuildJobs`, `TestThreads`; a preset renames them with `ThreadEnv`), then `mq remote -Env` pairs. **macOS: they reach the command alone** (`env -- "${JOB_ENV[@]}" <command>`, run by `exec`, so the pid is the command's own; `--` keeps a first command word that starts with `-` from being read as an option of `env`); never the runner, whose `ps` start times, limits and folders a job's `TZ`, `LC_*`, `JOB_LIMIT` or `RUNDIR` would otherwise change. The controller refuses an Env name that starts with `JOB_` or `MQ_` (the runner's own) **on either system**, once and early: `mq remote -Env` ends with exit 1 and the result file before anything is prepared or pushed (`-Env NAME` is parsed first), a machine file whose `Env` holds one is invalid (the machine is refused with the reason; `mq machine list` and `-Status` show it), `-Status` warns of a class entry's `Env` that holds one, and `New-JobFile` throws as a backstop (reported as a refusal with a result file, never an uncaught exception). On Windows the runner sets `MQ_REMOTE_RUN` after the job's `env`, so a job file that names it does not win. The controller also refuses, on a macOS worker, a first command word that contains `=` (`env` would read it as a variable, `--` or not). A `PATH=` in the Env is the command's PATH alone and is built like the runner's own: Homebrew's folders in front of it, the machine's `PathAppend` at its end |
| `pathAppend` / `JOB_PATH_APPEND` | the machine's `PathAppend` (a list; a colon-separated string) |
| `prefix` / `JOB_PREFIX` | the project's `Prefix`; absent in an old job file means `mq` |
| `interactive`, `test*` / `JOB_TEST_*` | Windows interactive run; test hooks, one table (`RunnerHooks` in `lib/remote-lib.ps1`, set through `MQ_REMOTE_TEST_<NAME>`; a runner ignores the ones it has no use for): `testDelayInSyncMs` / `JOB_TEST_DELAY_IN_SYNC_MS` (the runner's sync is a call that hangs for that long, a stop, a missed poll, the busy flag or a dead runner ends it); Windows: `testCimHang` (the process-list query sleeps that many seconds); agent hook `TestDieBeforeJobRename` (a `start` is killed after it wrote the job file's temp copy, before the rename); `testSyncChild` / `testSyncCaptureChild` (a `ping` of that packet size starts during the sync as a hung git would, through the logged / the captured call; the sync job must take it); macOS only: `testDelayInTickMs` / `JOB_TEST_DELAY_IN_TICK_MS` (the first usage tick stalls while it holds the usage lock), `testDelayInSpawnMs` (a command's or sync call's own registration waits that long before it writes `<pid> <start>`), `testSamplePsFail` (the watchdog's sample cannot read the process list), `testNoPerl` (the `date` fallback of the command's seconds) |

The runner takes the worktree lock (a shared checkout) or a slot and then a folder lock (a per-run checkout), syncs (`git fetch` of the run's ref from `<root>/repo.git`, `checkout -f --detach`, `HEAD` = `commit`, then the
negotiation refs and, for a per-run folder, the clean: [sync.md](sync.md)), writes `.<prefix>-owner`
(`repo`, `path`, `clone`, `name` = the folder's own name), then runs the command with `MQ_REMOTE_RUN=<run id>` set. Windows starts the command **inside a Job Object** (the sync's git calls in another one), macOS in
its own process group; the run's watchdog samples only that run's processes and ends only those. No tool path is hard-coded: a tool folder is a
`PathAppend` entry of the machine (for example `%USERPROFILE%\.cargo\bin`).

## A run id taken by another job

A run id is `yyyyMMdd-HHmmss-` and 8 random hex digits (4 before: two controllers drew one in the same second 1 time in 65,536, and the second one followed the first one's run and got its result for
code it never ran). The run id names the run folder, the claim and the refs. `start` is asked again with the same id when its answer is lost, so a claim that exists is not an error: the agent
compares the **job file** (the whole text) in the run folder with the one it was just sent. The same: the retry, answered `RC-STARTED <pid>` as before. A different one: another job drew this id,
answered `RC-FAIL run id taken by another job` (exit 3), and nothing of the run is touched. The first start writes its job file within a moment of its claim; a second one waits for it up to 10 s.

`mq remote` then does **not** stop the run (a `stop` would end the other job's run), gives its lease back and starts the attempt again with a new id: its refs, its job file and its push are made for the new
id, up to 4 tries; an id the caller gave (`-RunId`, the queue's) cannot be replaced and the machine counts as one that did not take the job. A push under the taken id has overwritten that
id's ref already: the other run either fetched it (its ref is then the leftover of the second controller's push, which the agent's `prune` deletes after a day) or has not and ends as
infrastructure at its `HEAD` check, never testing the wrong code. Test hook: `MQ_REMOTE_TEST_RUN_ID` is the run id of the first attempt of a direct `mq remote`.

## Run folder

**Run folder** `<root>/run/<id>/`: `job.json|job.sh`, `bin/runner.*`, `claim`, `pid` (`<pid> <start>`), `state`, `heartbeat`, `polled`, `log`, `exit`
(written last, whole), `infra`, `peak`, `usage`, `held` (the locks the runner holds), `stop`, `hung`, `limit`, `preempted`, `nopoller`, `blind` (macOS). This layout is frozen:
controllers of different releases share workers. A new field is optional and a reader ignores what it does not know.

**Exit codes of a run.** The command's own; 124: the time limit or the hang rule ended it (reason in `infra`); 130: stopped by hand (`stop` holds
`hand`); 3: infrastructure (no slot, no poller, busy flag, preempted, runner error, runner died, stopped by the queue; `infra` says why). 124 and 130 are results,
never retried.

## A runner that dies

- **macOS.** `child` holds `<pid> <start>` of the command (the start is `ps lstart`, as in `pid`); the command writes it itself before it runs, so there is no gap between the fork and the record.
  Every start is read as `env -u TZ LC_ALL=C ps …` (the runner and `agent.sh` both): `lstart` follows the zone and the locale, and a start that reads differently in two processes makes a live run a stranger. **Limit:** with `TZ` unset `ps` falls back to the system zone, so changing the Mac's time zone while a run is in flight changes how its recorded starts read: that run's `pid`, `child` and `sync` records then no longer match their processes (they read as strangers). `TZ=UTC0` would remove the limit but breaks the records of runs already in flight, so it is not used.
  A record is written only with a start that could be read; the runner writes it itself (3 tries) when the command's own registration could not.
  A sync's git call (fetch, checkout) is the leader of a process group of its own and is recorded the same way in `sync` while it runs; the runner holds TERM/INT/HUP off from the fork until `sync` is on
  record (a stop in between would leave the call running) and the file is removed only after the call is gone, so a second caller (`stop`, `prepare`) waits for the same end before it frees a lock. The heartbeat loop of the runner (a subshell that outlives a
  `kill -9` of the runner; the runner counts as gone when its pid is dead or has another start time) sees the runner go within 2 s: when there is no `exit`, it ends the command's process group
  and tree if `child` still names that process, ends the sync's git call if `sync` still names it, frees the locks the runner held, deletes the run's refs in `repo.git` (one git call, ended after 20 s), and writes `infra`
  `runner died (killed or crashed)` plus `; its command was ended` and `; its git sync was ended` for what it really ended, and `exit` 3 (a `stop` file turns it into that stop's end: 130 for `hand`). `prepare` and `stop` do the same for a run folder whose
  runner is gone (its command from `child`, and its sync's git call from `sync`, each only while it is still the process `<pid> <start>` names) (`runner_state` says so) and whose heartbeat is older than twice its poll limit (`prepare`, `runner gone (machine restarted or runner killed)`) or at once (`stop`); a
  runner that lives, or that `ps` cannot tell apart, is left alone. A `child` whose start differs (a reused pid) ends nothing.
- **Windows.** The runner holds two Job Objects with `KILL_ON_JOB_CLOSE`: one for the command, one for the sync's calls (`git`, started through `MqJob.RunSync`, the command's
  counters stay its own). Its death, a `stop` by pid included, ends the command or a git call that hangs, with its children, so no git is left holding `index.lock`. The two sync calls whose stdout the runner reads (`ls-files`, `rev-parse` of the submodules, `MqJob.RunSyncCapture`: stdout into a pipe of its own, stderr to the log) run in it too;
  the watchdog ends the sync job's calls (`MqJob.TerminateSync`) while the state is `syncing` and a `stop` file, the busy flag or a missed poll stands, and `MqJob.EndSync` ends and closes it when the sync is over, before the command starts. A lock that
  a git killed some other way left (`<worktree>\.git\index.lock`, also in a submodule) is removed by the next sync of that worktree **only when nothing says a live git may hold it**: the runner's own git calls
  always pass `-C <absolute path>`, so a live `git.exe` that names the folder (the whole folder name: followed by a separator, a quote, a space or the end, so `wt\k` is not named by a git working in the per-run folder `wt\k@1`), has no `-C` at all (`git commit` waiting in its editor holds the lock and names nothing), has a relative `-C`, or has a command line
  that cannot be read keeps the lock (the log names its pid); the sync then fails as infrastructure and the job is retried. The
  worktree's own lock is held, so no other run of it exists. `prepare` closes a run folder with no `exit`, a gone runner and a heartbeat older than twice
  its poll limit, the same way. A runner ended by pid does not run its `finally` block, so the refs it pushed stay: the agent's `stop` and `prepare` delete them when they close such a run (the macOS watcher does it itself).
- **macOS `stop`.** `stop` writes the `stop` file, sends TERM and waits up to 40 s for `exit`; the runner's own worst case is the command's tree 5 s (TERM, then KILL) + the usage lock 2 s +
  the git sync's tree 5 s + the run's refs 20 s (`remove_run_refs`, a hook that never ends) = 32 s. Only then is the runner killed by pid and the run closed by the agent (its `exit` first, the refs after it). The usage tick writes `usage.tick.tmp`, the final line `usage.tmp`: they never share a file.
- **`syncing` is watched too.** The heartbeat loop of the macOS runner ends the sync's git call (`sync` names it, the same pid-and-start guard as the runner's own end) when a `stop` file, the busy flag or a missed poll stands, as it ends the command; the main flow then
  reads the reason (`check_poller`: `no poller`, `preempted`, a stop) instead of `git fetch failed`. The Windows watchdog does the same through `MqJob.TerminateSync`. A run that waits in a lock, a slot or the sync therefore never holds them for a poller that is gone.
- **The poll age is read on the runner's own clock.** The agent's `poll` rewrites `polled`; what counts is that its stamp changed, and the time since it did is a Stopwatch (Windows) / `perl` `CLOCK_MONOTONIC` (macOS, the wall clock when perl does not answer): a step of the
  machine's clock, forward by more than the poll limit, does not end live runs as "no poller". The age of a lock folder that has no `pid` file is read the other way round: a negative age (the clock stepped back) is old, so the 10 s grace never grows with the step.
- **The process list (CIM) of the Windows runner is bounded.** Every query (leftover processes under the worktree, a `git.exe` holding `index.lock`) runs in a runspace of its own with `-OperationTimeoutSec 20` and is waited for 25 s at most (`Get-CimBounded`); one that does
  not answer is logged and not asked again in this run, and the run ends with the command's own exit code. Test hook: `testCimHang` / `MQ_REMOTE_TEST_CIM_HANG` (seconds the query sleeps).
- **Calls are on record (macOS).** Every agent call writes `<root>/calls/<pid>` = `<pid> <start>` and removes it when it ends; the stale-call cleanup of `prepare` and `probe` ends only a recorded call that still has that start and is older than the long limit (a user's own `ssh host bash -s` is never touched). A record of a dead process is dropped.
- **A run folder no start got going** (no `claim`, no `pid`, no job file, untouched for 2 minutes: a start refused by a full disk leaves one) is dropped by `prepare`. A `start` whose claim cannot be made
  because the folder refuses new files (not because an earlier start made it) ends at once with `RC-FAIL cannot write the run folder ...` and removes the empty folder.
- **An `exit` file that is no integer** is never relayed: `poll` answers exit 3 with the infra reason `runner exit file unreadable`, and the controller's `Read-PollLine` does the same for any non-numeric field.
- **A job file that is missing, torn or corrupt** (Windows `job.json`) ends the run at once: exit 3, `runner error: job.json ...`, before any folder is made.
- **A full disk.** Writes of the run folder never end the runner: the log and the reason are written in a `try`; when they fail the log is cleared for room and `infra` says
  `disk full on <root>: <why>`; the `exit` file is written whole through a rename, in place when there is no room for the temp file, and always. `JOB_TEST_DISK_FULL` / `testDiskFull` is the test hook.
- **Ages across processes** (the heartbeat, a lock folder; `polled` is read by its changes, above) are UTC against UTC (`Get-AgeSeconds`); a duration inside the runner is a Stopwatch: the daylight-saving step ended
  every run with `nopoller` once.
