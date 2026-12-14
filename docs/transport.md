# Transport

How `mq remote` reaches a worker and runs one command there: the calls, the agent, the runner, the run folder and the rules that keep a run
from hanging. The controller code is `lib/remote-lib.ps1` (calls and files it builds) and `lib/remote-main.ps1` (`mq remote`); the worker code
is `remote/agent.{ps1,sh}`, `remote/runner.{ps1,sh}` and `remote/watchdog.{ps1,sh}`. Names here are invented (`builder`, `mini`, project `app`).

## One call

Every call to a worker is one `ssh <alias> <command>` with a script on stdin and the answer on stdout. Nothing is installed on the worker: the
controller sends the agent (or the runner) text with every call.

- **Windows worker:** the command is a fixed bootstrap, `powershell -NoProfile -NonInteractive -OutputFormat Text -EncodedCommand <base64>`. It reads
  the script from stdin (at most 30 s; the script ends with a NUL byte so the read does not wait for the end of stdin) and runs it.
- **macOS worker:** the command is `bash -s`.
- **Exit 255** means ssh failed or the call timed out. SSH options: `BatchMode=yes`, `ServerAliveInterval=4`, `ServerAliveCountMax=3`, `ConnectTimeout=8`.
- **The watchdog** (`remote/watchdog.*`, `@@SEC@@` is the call's timeout plus 20 s) goes in front of every script and ends the call's own process tree
  when the call outlives it (Windows: exit 124, nothing written; macOS: a background subshell named `mq-watchdog`). A runner is never part of it.
- **Leftovers:** `prepare` and `probe` stop calls of an older controller that outlived their limit (10 min, 40 min for a long call), recognised by their
  exact bootstrap command line. One `<prefix>-cleanup:` line per call stopped is printed and appended to `<root>/agent-cleanup.log`.

**The bootstrap is frozen** byte for byte. A controller of an older release recognises our leftovers by it and the reverse. `test/remote.test.ps1`
pins the base64 of the four variants (short, long, unbounded legacy, the 3 s read of the tests). A change to the text needs the old text added to the
legacy list (`BootLong`) first.

## The agent

The script's first part is a **prelude**: one assignment per variable, `$Name = 'value'` (PowerShell, ints bare) or `NAME='value'` (sh; the key
`HeavyMatch` becomes `HEAVY_MATCH`, `MQ_PREFIX` stays, a value starting with `~/` becomes `"$HOME"/...`). The variables:

| Variable (Windows / macOS) | Meaning |
|---|---|
| `Action`, `Root` / `ACTION`, `ROOT` | always. `Root` is the machine's build root |
| `MQ_PREFIX` | the project's `Prefix` (default `mq`): the scheduled task `<prefix>-run-<id>` (Windows interactive runs), the owner marker `.<prefix>-owner`, the `<prefix>-cleanup:` lines. Only `[A-Za-z0-9_-]`; anything else answers `RC-FAIL bad prefix`, exit 3 |
| `PathAppend` / `PATH_APPEND` | the machine's `PathAppend`, joined by `;` (Windows) or `:` (macOS), appended to PATH. `%VAR%` (Windows) and a leading `~/` are expanded per entry |
| `Channel` / `CHANNEL` | probe only: the project's `Toolchain`. Empty or absent: **no `rustc=` line is asked for** (below) |
| `ProbeMsvc` / `PROBE_XWIN` | probe only: non-empty adds `msvc=` (Windows) or `xwin=` (macOS) |
| `HeavyMatch`, `HeavyIgnore`, `HeavyStateGlob`, `HeavyName` / `HEAVY_*` | probe only: the machine's `Heavy` keys (below) |
| `RunId`, `Offset`, `Why`, `JobB64`, `RunnerB64`, `KeepB64`, `Repo`, `Clone`, `Leased`, `BudgetGb`, `Apply`, `Interactive` | the action's own arguments |
| `Test*` / `TEST_*` | test hooks, never set in production (`MQ_REMOTE_TEST_<NAME>` in the controller's environment) |

Actions and their answers (every answer is `RC...` lines; exit 3 with `RC-FAIL <why>` is a refusal):

| Action | Does | Answer |
|---|---|---|
| `prepare` | makes `wt run bin slot lock`, the bare `repo.git`, closes the run folders of runners that are gone ([A runner that dies](#a-runner-that-dies)), drops finished runs beyond 30, stops leftovers | `RC-OK busy=<none\|drain\|text>` |
| `start` | claims the run id (exclusive file), writes the job and the runner into the run folder, starts the runner detached (Windows: `Win32_Process.Create`, or a hidden scheduled task for `Interactive`; macOS: `nohup caffeinate -i bash`) | `RC-STARTED <pid>` (a repeated start of the same id answers the same pid) |
| `poll` | records that somebody follows the run, returns the new log bytes | `RC\|state\|exit\|age\|offset\|base64 chunk\|infra\|peak\|usage` |
| `stop` | writes `stop` (`hand` with `Why = hand`), waits for a live runner to end its job, else ends the command of a runner that is gone and closes the run | `RC-STOPPED ...` |
| `prune` | lists the worktree folders of this repository and clone and deletes the stale ones (`Apply = 1`), and the refs of dead runs and of the older layout ([Sync](#sync-the-refs-and-the-checked-out-commit)) | `WT\|name\|MB\|last use\|status\|deleted` lines, `REFS\|n\|deleted` (`stale` without `Apply`), `RC-OK pruned` |
| `probe` | what the queue needs to place a job | `key=value` lines |

**Poll line.** `state` is `starting`, `waiting-worktree`, `waiting-slot`, `syncing`, `running`, `done` or `missing`. `exit` is empty until the run ends.
`age` is the seconds since the heartbeat (`-1` if none; a heartbeat dated in the future, after the worker's clock stepped back, is `0`: a negative age would read as none). `infra` (7th field, may be missing) is the reason when the runner itself set the exit;
`peak` (8th, may be missing or empty) is the command's peak memory in MB; `usage` (9th, may be missing or empty) is the tokens of the final usage line
([Usage](#usage)) joined by `,`, once the run has ended. A reader ignores fields it does not know, and a worker of before sends 8 fields: nothing is measured then.

**Probe lines:** `host`, `rustc` (only with a `Channel`), `msvc` / `xwin` (only when asked), `free_gb`, `mem_free_gb`, `mem_total_gb`, `cpus`, `ac`,
`busy`, `runners` (runs alive here), `run` (one line per live run that has a usage file, [Usage](#usage)), `commit_free_gb` (Windows) and `mem_pressure` (macOS),
`heavy`, `heavy_heap`, `heavy_cpu`, `cpu_pct`. A reader must not rely on the order..

### Heavy

A machine's `Heavy` section names a long job the queue leaves room for: `Match` and `Ignore` are regular expressions matched, case-insensitively, on
each process's command line (.NET regular expressions on Windows, extended ones on macOS). A process that matches `Match` and not `Ignore` is heavy:
the probe says `heavy=<HeavyName, default yes>` (any non-empty value means heavy), else `heavy=`. No `Match`: never heavy, no look at the process list.
A process list that cannot be read counts as heavy (the safe side) on Windows when a `Match` is configured. macOS differs: an unreadable list is not heavy.

When heavy, `StateGlob` (absolute, or relative to the build root; macOS accepts several globs separated by spaces, Windows by `;`) names state files.
Of every file that has the line `status=running`, the largest `heap=` (GB) and `cpu=` (threads) are reported as `heavy_heap=` and `heavy_cpu=`;
a line is written only for a number above 0. The queue reserves those, else the machine's `Heavy.MemGb` and `Heavy.Threads`.

### The toolchain rule

The project config's `Toolchain` names what a worker must match (for a Rust project the cargo preset defaults it from `rust-toolchain.toml`). **A project that
names none is never compared**: the probe is sent no `Channel`, the worker answers no `rustc=` line, `Get-ToolchainRefusal` returns `$null`, and no job
waits for it. (A job once waited for ever because the controller read a toolchain file a non-Rust project did not have.) With a `Toolchain` the id of a
toolchain is the commit hash of `rustc +<toolchain> -Vv`: the worker's `rustc=` line against `Get-ControllerToolchainId`. `Get-ToolchainRefusal` returns
`@{ Reason; Permanent = $true }` for a worker without it (`toolchain '<name>' missing`) or with another (`toolchain '<name>' differs from the controller's`).
Another toolchain does not mend while a job waits, so the queue reports it as a **permanent** reason and does not wait for it.

## The job file and the runner

`start` carries the job file: JSON on Windows (`job.json`), a sourced sh file on macOS (`job.sh`, an array `JOB_CMD=(...)` for the command).

| Windows field / macOS variable | Meaning |
|---|---|
| `runId`, `root`, `worktree`, `ref`, `slots` / `JOB_RUN_ID`, `JOB_ROOT`, `JOB_WORKTREE`, `JOB_REF`, `JOB_SLOTS` | the run, the build root, the worktree key (its folder is `wt/<worktree key>`, or `wt/<worktree key>@<n>` for a per-run checkout), the pushed ref `wip-run/<run id>`, the slot count (the machine's `MaxJobs`) |
| `commit`, `checkout` / `JOB_COMMIT`, `JOB_CHECKOUT` | the sha the runner must find at `HEAD` after its checkout (required: a job file without one ends as infrastructure); `per-run` or `shared` (default; anything but `per-run` is shared), see [Sync](#sync-the-refs-and-the-checked-out-commit) and [Folders](#folders-shared-and-per-run) |
| `autocrlf`, `repoId`, `ownerPath`, `clonePath` / `JOB_AUTOCRLF`, `JOB_REPO_ID`, `JOB_OWNER_PATH`, `JOB_CLONE_PATH` | git setting and the data of the owner marker |
| `pollLimit`, `slotLimit` / `JOB_POLL_LIMIT`, `JOB_SLOT_LIMIT` | seconds without a poll before the run stops (infra), and waiting for a free slot before it gives up (infra) |
| `limit`, `idleSeconds`, `idleCpuSeconds` / `JOB_LIMIT`, `JOB_IDLE_SECONDS`, `JOB_IDLE_CPU` | the time limit and the hang rule (below); 0 = off |
| `env` / `JOB_ENV+=(NAME=value)` lines | the command's variables, later winning: the machine's `Env`, the thread grant (`CARGO_BUILD_JOBS`, `RUST_TEST_THREADS`, capped by the machine's `CargoBuildJobs`, `TestThreads`; a preset renames them with `ThreadEnv`), then `mq remote -Env` pairs. **macOS: they reach the command alone** (`env -- "${JOB_ENV[@]}" <command>`, run by `exec`, so the pid is the command's own; `--` keeps a first command word that starts with `-` from being read as an option of `env`); never the runner, whose `ps` start times, limits and folders a job's `TZ`, `LC_*`, `JOB_LIMIT` or `RUNDIR` would otherwise change. The controller refuses an Env name that starts with `JOB_` or `MQ_` (the runner's own) **on either system**, once and early: `mq remote -Env` ends with exit 1 and the result file before anything is prepared or pushed (`-Env NAME` is parsed first), a machine file whose `Env` holds one is invalid (the machine is refused with the reason; `mq machine list` and `-Status` show it), `-Status` warns of a class entry's `Env` that holds one, and `New-JobFile` throws as a backstop (reported as a refusal with a result file, never an uncaught exception). On Windows the runner sets `MQ_REMOTE_RUN` after the job's `env`, so a job file that names it does not win. The controller also refuses, on a macOS worker, a first command word that contains `=` (`env` would read it as a variable, `--` or not). A `PATH=` in the Env is the command's PATH alone and is built like the runner's own: Homebrew's folders in front of it, the machine's `PathAppend` at its end |
| `pathAppend` / `JOB_PATH_APPEND` | the machine's `PathAppend` (a list; a colon-separated string) |
| `prefix` / `JOB_PREFIX` | the project's `Prefix`; absent in an old job file means `mq` |
| `interactive`, `test*` / `JOB_TEST_*` | Windows interactive run; test hooks, one table (`RunnerHooks` in `lib/remote-lib.ps1`, set through `MQ_REMOTE_TEST_<NAME>`; a runner ignores the ones it has no use for): `testDelayInSyncMs` / `JOB_TEST_DELAY_IN_SYNC_MS` (the runner's sync is a call that hangs for that long, a stop or a dead runner ends it); Windows: `testSyncChild` / `testSyncCaptureChild` (a `ping` of that packet size starts during the sync as a hung git would, through the logged / the captured call; the sync job must take it); macOS only: `testDelayInTickMs` / `JOB_TEST_DELAY_IN_TICK_MS` (the first usage tick stalls while it holds the usage lock), `testDelayInSpawnMs` (a command's or sync call's own registration waits that long before it writes `<pid> <start>`), `testSamplePsFail` (the watchdog's sample cannot read the process list), `testNoPerl` (the `date` fallback of the command's seconds) |

The runner takes the worktree lock (a shared checkout) or a slot and then a folder lock (a per-run checkout), syncs (`git fetch` of the run's ref from `<root>/repo.git`, `checkout -f --detach`, `HEAD` = `commit`), writes `.<prefix>-owner`
(`repo`, `path`, `clone`, `name` = the folder's own name), then runs the command with `MQ_REMOTE_RUN=<run id>` set. Windows starts the command **inside a Job Object** (the sync's git calls in another one), macOS in
its own process group; the run's watchdog samples only that run's processes and ends only those. No tool path is hard-coded: a tool folder is a
`PathAppend` entry of the machine (for example `%USERPROFILE%\.cargo\bin`).

### Sync: the refs and the checked-out commit

A run tests exactly the code it was given. Every run pushes to refs of its own in `<root>/repo.git`: the worktree's sync commit to `refs/heads/wip-run/<run id>`, a submodule's to
`refs/heads/wipsub-run/<run id>/<key>` ([Submodules](#submodules)). The run id (not the worktree key, which may hold `..`) names them: it is unique per run, so a second run of the same
worktree, another machine's run or a retry never overwrites what a run that is pushed but not yet fetched is about to check out (before this, every run pushed `wip/<worktree key>` and
the first run could test the second one's tree). `wip-run/<id>` and `wipsub-run/<id>/<key>` are two folders of the ref tree, so no ref is a file and a folder at once, and the older
`wip/*` branches cannot clash with them.

The job file carries the sync commit's sha. After `checkout -f --detach` the runner reads `HEAD` and compares: a different one (the ref was overwritten, or it is not this run's) ends the run as
infrastructure, `runner error: the checkout is at '<sha>', not at the commit this run was given ('<sha>'; ref <ref>)`, before the command starts; the queue moves the job on. The runner
deletes the run's refs once the checkout (submodules included) has read them, and again on every way out, and deletes its own tracking ref in the folder. A run that dies leaves its refs: the
agent's `prune` (`Apply = 1`) deletes `wip-run`, `wipsub-run` and the older layout's `wip` and `wipsub` refs whose commit is more than 24 hours old (a run waits at most 10 + 10
minutes between its push and its fetch) and prints `REFS|<n>|deleted` (`stale` without `Apply`). Test hook: `testHoldSync` / `JOB_TEST_HOLD_SYNC` keeps a run pushed and started but not
fetched until `<run folder>/sync-go` exists (60 s at most).

### Folders: shared and per-run

`checkout` = `shared` (the default): the folder is `wt/<worktree key>`, the worktree's one build folder (its build output is kept between runs); a run takes `lock/<worktree key>` first, so
the runs of one worktree on one machine run one after the other (waiting longer than 10 minutes ends the run as infrastructure). `checkout` = `per-run` (the class entry's `Checkout`,
`mq remote -Checkout per-run`; [scheduler.md](scheduler.md#checkout)): the run takes a slot, then the lowest `n` whose lock `lock/<worktree key>@<n>` is free, and runs in
`wt/<worktree key>@<n>` (its own `.git`, its own owner marker `name=<folder name>`); two runs of one worktree run side by side. A run that ends frees its lock, so `n` is reused and the number of
folders is the most runs that ever ran together; a lock whose owner is gone (a killed runner) is taken over like any other lock. The folders are pruned like the shared ones (the lock of
`<worktree key>@<n>` is the folder's; a controller lease of the worktree covers its folders). A per-run folder is a full checkout: it suits a class that builds nothing (scripts, text tests), not
a class whose build output must survive between runs.

**Run folder** `<root>/run/<id>/`: `job.json|job.sh`, `bin/runner.*`, `claim`, `pid` (`<pid> <start>`), `state`, `heartbeat`, `polled`, `log`, `exit`
(written last, whole), `infra`, `peak`, `usage`, `held` (the locks the runner holds), `stop`, `hung`, `limit`, `preempted`, `nopoller`, `blind` (macOS). This layout is frozen:
controllers of different releases share workers. A new field is optional and a reader ignores what it does not know.

**Exit codes of a run.** The command's own; 124: the time limit or the hang rule ended it (reason in `infra`); 130: stopped by hand (`stop` holds
`hand`); 3: infrastructure (no slot, no poller, busy flag, preempted, runner error, runner died, stopped by the queue; `infra` says why). 124 and 130 are results,
never retried.

### A runner that dies

- **macOS.** `child` holds `<pid> <start>` of the command (the start is `ps lstart`, as in `pid`); the command writes it itself before it runs, so there is no gap between the fork and the record.
  Every start is read as `env -u TZ LC_ALL=C ps …` (the runner and `agent.sh` both): `lstart` follows the zone and the locale, and a start that reads differently in two processes makes a live run a stranger. **Limit:** with `TZ` unset `ps` falls back to the system zone, so changing the Mac's time zone while a run is in flight changes how its recorded starts read: that run's `pid`, `child` and `sync` records then no longer match their processes (they read as strangers). `TZ=UTC0` would remove the limit but breaks the records of runs already in flight, so it is not used.
  A record is written only with a start that could be read; the runner writes it itself (3 tries) when the command's own registration could not.
  A sync's git call (fetch, checkout) is the leader of a process group of its own and is recorded the same way in `sync` while it runs; the runner holds TERM/INT/HUP off from the fork until `sync` is on
  record (a stop in between would leave the call running) and the file is removed only after the call is gone, so a second caller (`stop`, `prepare`) waits for the same end before it frees a lock. The heartbeat loop of the runner (a subshell that outlives a
  `kill -9` of the runner; the runner counts as gone when its pid is dead or has another start time) sees the runner go within 2 s: when there is no `exit`, it ends the command's process group
  and tree if `child` still names that process, ends the sync's git call if `sync` still names it, frees the locks the runner held, and writes `infra`
  `runner died (killed or crashed)` plus `; its command was ended` and `; its git sync was ended` for what it really ended, and `exit` 3 (a `stop` file turns it into that stop's end: 130 for `hand`). `prepare` and `stop` do the same for a run folder whose
  runner is gone (its command from `child`, and its sync's git call from `sync`, each only while it is still the process `<pid> <start>` names) (`runner_state` says so) and whose heartbeat is older than twice its poll limit (`prepare`, `runner gone (machine restarted or runner killed)`) or at once (`stop`); a
  runner that lives, or that `ps` cannot tell apart, is left alone. A `child` whose start differs (a reused pid) ends nothing.
- **Windows.** The runner holds two Job Objects with `KILL_ON_JOB_CLOSE`: one for the command, one for the sync's calls (`git`, started through `MqJob.RunSync`, the command's
  counters stay its own). Its death, a `stop` by pid included, ends the command or a git call that hangs, with its children, so no git is left holding `index.lock`. The two sync calls whose stdout the runner reads (`ls-files`, `rev-parse` of the submodules, `MqJob.RunSyncCapture`: stdout into a pipe of its own, stderr to the log) run in it too;
  the watchdog ends the sync job's calls (`MqJob.TerminateSync`) while the state is `syncing` and a `stop` file, the busy flag or a missed poll stands, and `MqJob.EndSync` ends and closes it when the sync is over, before the command starts. A lock that
  a git killed some other way left (`<worktree>\.git\index.lock`, also in a submodule) is removed by the next sync of that worktree **only when nothing says a live git may hold it**: the runner's own git calls
  always pass `-C <absolute path>`, so a live `git.exe` that names the folder, has no `-C` at all (`git commit` waiting in its editor holds the lock and names nothing), has a relative `-C`, or has a command line
  that cannot be read keeps the lock (the log names its pid); the sync then fails as infrastructure and the job is retried. The
  worktree's own lock is held, so no other run of it exists. `prepare` closes a run folder with no `exit`, a gone runner and a heartbeat older than twice
  its poll limit, the same way.
- **macOS `stop`.** `stop` writes the `stop` file, sends TERM and waits up to 20 s for `exit`; the runner's own worst case is the command's tree 5 s (TERM, then KILL) + the usage lock 2 s +
  the git sync's tree 5 s. Only then is the runner killed by pid and the run closed by the agent. The usage tick writes `usage.tick.tmp`, the final line `usage.tmp`: they never share a file.
- **A run folder no start got going** (no `claim`, no `pid`, no job file, untouched for 2 minutes: a start refused by a full disk leaves one) is dropped by `prepare`. A `start` whose claim cannot be made
  because the folder refuses new files (not because an earlier start made it) ends at once with `RC-FAIL cannot write the run folder ...` and removes the empty folder.
- **An `exit` file that is no integer** is never relayed: `poll` answers exit 3 with the infra reason `runner exit file unreadable`, and the controller's `Read-PollLine` does the same for any non-numeric field.
- **A job file that is missing, torn or corrupt** (Windows `job.json`) ends the run at once: exit 3, `runner error: job.json ...`, before any folder is made.
- **A full disk.** Writes of the run folder never end the runner: the log and the reason are written in a `try`; when they fail the log is cleared for room and `infra` says
  `disk full on <root>: <why>`; the `exit` file is written whole through a rename, in place when there is no room for the temp file, and always. `JOB_TEST_DISK_FULL` / `testDiskFull` is the test hook.
- **Ages across processes** (the heartbeat, `polled`, a lock folder) are UTC against UTC (`Get-AgeSeconds`); a duration inside the runner is a Stopwatch: the daylight-saving step ended
  every run with `nopoller` once.

## The hang rule

The runner samples the CPU of the run's own processes (Windows: the Job Object's accounting, ever-started processes included; macOS: the command's
process group and its descendants). A command whose tree used under `idleCpuSeconds` CPU-seconds in `idleSeconds` in a row is ended: exit 124, reason
`hung: no CPU for N s (tree: <the busiest processes>)`. Output is not progress: a heartbeat that prints from a hung step does not hold the rule off.
A sample that cannot be read (macOS: `ps` fails or shows no process of the command's group) gives no figure and no verdict: the tick is skipped, the window waits for the next good one. Samples that fail one after the other for `max(5 × idleSeconds, 60)` s end the
command as infrastructure (exit 3, file `blind`, reason `watchdog: the process list cannot be read for N s`): a watchdog that cannot see must not leave the command with no bound but its own.
**macOS, a pid that was given away:** the group's members are always the command's; the leader's pid alone only while the process has the start `child` names. A tree kill (`killtree`,
`kill_tree` of `agent.sh`) walks one `ps` snapshot of `<pid>|<start>` lines and signals only a process that still has its recorded start; a process that holds the leader's pid under another
start is a stranger and is not touched.
The clock starts with the command, not with the wait for a slot. `-IdleLimit 0` turns it off; then `-NoProgress <s>` (no output) is the poller's own stop.
The limits come from one table, the project config's `Limits` file ([`examples/limits.example.psd1`](../examples/limits.example.psd1)): `Idle`,
per-class `Limit` and `Idle`, and `Rules` (`@{ Class; Match; Limit }`, a regular expression on the command). `lib/job-limits.ps1` reads it
(`Import-JobLimits <path>`, else `MQ_LIMITS`, else the defaults: 600 s under 2 CPU-seconds). A file that cannot be read or parsed gives the defaults and one
`job: WARNING: <file> could not be read (<error>); the built-in defaults apply ...` line (once per file and process), never a silent fallback. The queue hands
each attempt's numbers to `mq remote`. On the dispatcher the class row is raised to the formula for the dispatcher's entry when that is larger (`Get-DispatcherLimit`):
the row's numbers are the workers', and the dispatcher runs the same class at fewer threads. A matching rule is not raised. A class row's optional `DispatcherLimit` caps that
larger number. A `Limit` of 0 (or unreadable) in a rule or a class row is skipped on a worker too: the next source (the row, then the formula) gives the limit.

**What the poller bounds that the runner cannot.** A runner whose watchdog is gone bounds nothing, so the poller (`Wait-Run` in `lib/remote-main.ps1`) stops the run (`stop`
kills the runner by pid, and its Job Objects or process group take the command, or a sync's git call that hangs, with it) before it gives it up as infrastructure (exit 3):
- the heartbeat is older than 30 s (`MQ_REMOTE_STALE_SECONDS` shortens it in the tests) **at two polls that are at least that long apart** on the poller's own Stopwatch: `runner heartbeat lost`.
  The age is the machine's wall clock against the file's stamp, so one reading after a clock step proves nothing; a reading that is not stale (or is negative) starts the count again.
  `-1` alone means "no heartbeat file yet" (60 s of grace);
- the run has stayed in `syncing` for over 600 s (a git fetch or checkout that hangs, a process list that hangs): `stayed in syncing`. The limit is the machine file's `SyncLimit`,
  else the class row's `SyncLimit` in the limits file, else `MQ_REMOTE_SYNC_LIMIT`, else 600. A value below 1 or not a whole number is skipped (0 would stop every run at its first poll).

**The Windows runner's own watchdog health.** An error in one pass of the watchdog loop is one `WARNING: the watchdog failed (it goes on): <error>` line in the run's log
(then one in 30 passes) and the pass is tried again. A watchdog thread that ENDED anyway fails the run loudly: before the command starts, the command does not start
(`runner error: the watchdog thread stopped before the command started: <why>`); when it ended during the command, the result is not trusted (exit 3, `the watchdog thread
stopped: <why>`) and the job runs again where something watches it. Test hooks: `testWatchdogThrow`, `testWatchdogExit` (1 = before the command, 2 = during it),
`testStopHeartbeat` (the thread returns quietly once the command runs: the poller's bound above), `testDelayInSyncMs`, `testSyncChild` (a ping of that packet size, run like a sync's git call: a stop by pid must take it down).

## Usage

What a command really used: its CPU seconds, its peak memory and the memory around it. The runner measures, nothing here changes a decision (the queue keeps the
figures as samples, [needs.md](needs.md)). **One sampler** runs every 2 s while the state is `running`, whether the hang rule is on or not, and serves both.

| Figure | Windows worker (`runner.ps1`, the watchdog thread) | macOS worker (`runner.sh`, the heartbeat loop) |
|---|---|---|
| `mem_mb` now | the sum of `PrivateUsage` (committed private bytes, `GetProcessMemoryInfo`) over the Job Object's processes (`CommitMb()`) | the sum of the resident size of the command's process group and every descendant of its leader (`ps -o rss`) |
| `peak_mb` | `PeakJobMemoryUsed` of the Job Object (exact) | the largest `mem_mb` of the ticks (the older `peak` file holds the same figure) |
| live CPU | the Job Object's CPU counter, ended processes included (exact) | `ps time` deltas per pid and start (a process that lived less than one tick is missed) |
| final `cpu_sec` | the Job Object's counter at the end (it holds only this command's tree) | bash `times` (children's user + sys) after the `wait` minus before the fork: exact for every descendant reaped inside the tree, a grandchild that lived under a tick included |

The commit figure is Windows', the resident one macOS's: **they are not the same number for the same job**, so a figure is only ever compared with one of its own machine.
From the last 30 samples (60 s) the runner derives `mem_max60_mb`, `cores30` (the CPU over the last 30 s, in cores) and `peak_cores` (the largest 10 s average so far, counted from the first whole 10 s window: a run younger than 10 s says `0.00` until its final line, which takes the larger of it and the average; macOS counts it the same way).
The final line is swapped in last and tried 5 times, 50 ms apart (Windows), and the agent reads `usage` with every share mode (ReadWrite and Delete), so a probe that has the file open never makes the swap fail.

`<run>/usage` is rewritten whole through a rename every tick, one line of `key=value` tokens (a reader ignores keys it does not know, and takes a missing or garbled one as
not measured):

```
v=1 run_sec=184 mem_mb=402 mem_max60_mb=455 peak_mb=1251 cores30=1.00 peak_cores=1.40 cpu_sec=171.20
```

When the command ends the runner writes a **final line** before the exit file: `v=1 final=1 run_sec=… mem_mb=… mem_max60_mb=… peak_mb=… cores30=… peak_cores=… cpu_sec=… avg_cores=…`
with the exact `cpu_sec`, `run_sec` the command's own seconds (macOS: two clock readings around the command itself, to the millisecond where `perl` is, so the sync, the slot wait and a test hook's delay are not in it), `avg_cores = cpu_sec / run_sec` and `peak_cores` at least `avg_cores`. A run whose command never started has none; a run that was stopped while its command ran has one (macOS: written after the command was ended and reaped). On macOS the final line waits (at most 10 s) for a usage tick that began before the command ended, and a tick that wakes later writes nothing over it.
The older `peak` file stays for older controllers.

- **Poll field 9:** the final line's tokens joined by `,` (`v=1,final=1,run_sec=184,…`), sent once the run has ended. The controller keeps `peak_cores`, `avg_cores`, `cpu_sec` and `run_sec`.
- **Result file** (`-ResultFile`): `peakCores`, `avgCores`, `cpuSec` and `runSec` next to `peakMemMb`; 0 = not measured (a missing, non-numeric, negative or absurd value is 0).
- **Journal:** `attempts[].peakCores`, `avgCores`, `cpuSec`, only when above 0 ([journal.md](journal.md)).
- **Probe:** one `run=<run id> mem_mb=… mem_max60_mb=… peak_mb=… cores30=… run_sec=…` line per live run that has a usage file; Windows adds `commit_free_gb`
  (`FreeVirtualMemory`: the commit limit minus the commit charge, page file included, in GB), macOS `mem_pressure` (`kern.memorystatus_vm_pressure_level`: 1 normal, 2 warn, 4 critical).
  The queue's probe cache keeps them as `Runs` (`[{ Id, MemMb, MemMax60Mb, PeakMb, Cores30, RunSec }]`), `CommitFreeGb` and `MemPressure`.
- **Not measured, by design:** a run on the controller itself (`lib/hidden-run.js` holds no Job Object and the controller runs one job).

## `mq remote`

`mq remote [-Machine m] [--force] -- <command>`, `-Probe [-ProbeItems msvc,xwin]`, `-Attach <id>`, `-Stop <id> [-Internal]`, `-DryRun`, and the switches in the
header of `lib/remote-main.ps1`. **A run on a disabled machine is refused** (exit 1, with the machine's reason and the end of the disable); `--force` runs it there with a warning line; an invalid machine
is refused whatever `--force` says; `-Probe`, `-Attach`, `-Stop` and `-DryRun` are not refused ([config.md](config.md#a-machine-a-command-is-pinned-to)). Exit codes: the command's, 124, 130, 3 (infrastructure: `-ResultFile` says `infra: true`), 1 (refused locally).
The sync commit is HEAD plus every uncommitted and untracked file in a temporary index; an untracked file that matches `*.exe *.dll *.node *.pdb *.run
*.idx *.dmp *.etl .env*`, the project's `SyncDenyPath`, or is over `SyncMaxMb` (20) stops the run before anything is written (`-AllowUntracked <glob>`
lets one through). The same holds in every initialised submodule ([Submodules](#submodules)). The local copy of a run's log is `<jobs dir>/remote-logs/<machine>-<run id>.log`. `lib/remote-main.ps1` runs by itself when started
as a script and exposes `Invoke-RemoteMain [string[]]` (it returns the exit code) when dot-sourced. A checkout without the queue's libraries
(`lib/job-lib.ps1`, `job-queue.ps1`, `job-journal.ps1`) runs without a journal entry. With them, a run nobody gave `-Journal <id>` writes one entry of its own (placement `direct`, the class and
preferred machine from the project's ranking; [journal.md](journal.md)); a run given `-Journal` (the queue's) writes none.

## Submodules

A worktree with submodules (a project that uses `machine-queue` as a submodule, or any other) arrives whole: the worker never fetches from a URL.

- **What is sent.** Every submodule that is initialised on the controller (its folder has a `.git`), nested ones to any depth, gets a sync commit of
  its own: its HEAD plus every uncommitted and untracked file, built in a temporary index like the parent's. The commit of a submodule becomes the
  gitlink in the temporary index of its parent, so the parent's sync commit names exactly the files that were on disk. Children are built first.
- **Where it goes.** The same bare repository as the parent, `<root>/repo.git`, one ref per submodule and run: `refs/heads/wipsub-run/<run id>/<key>` ([Sync](#sync-the-refs-and-the-checked-out-commit)), where `<key>`
  is the first 8 bytes (16 hex) of the SHA-1 of the submodule's path from the worktree's top (forward slashes; `libs/sub` is `2848795fc7d0df61`, pinned
  by the tests). The runner derives the same ref from the gitlinks of the tree it checked out. One `git push` per repository, the parent's last; a failed push
  of any of them is the same retry (three tries) and failure as the parent's alone.
- **What the runner does.** After `checkout -f --detach` of the parent it reads the gitlinks of the checked-out tree (`ls-files -s`, mode 160000). For each one
  whose ref in `repo.git` holds exactly the gitlink's commit, the submodule's folder becomes a repository of its own (`git init`, origin = `repo.git`,
  `core.autocrlf` as the parent's), `fetch` of that ref and `checkout -f --detach`, then the same for the gitlinks inside it. A later run rewrites only
  the files that differ, so the rest keep their modification times. `.gitmodules` and its URLs are never read, and every fetch runs with `--no-recurse-submodules` (git otherwise fetches a changed submodule from its URL): an unreachable URL changes nothing. A fetch
  or checkout that fails ends the run as infrastructure (exit 3), naming the submodule.
- **Not initialised.** A gitlink whose folder has no `.git` on the controller is not sent. The sync says `submodule <path> has no checkout here`, and the
  folder stays empty on the worker (the runner logs `submodule <path> not synced`).
- **No commit.** An initialised submodule with no commit (an empty `git init`, or a broken repository) stops the sync with exit 1 and
  `submodule '<path>' has no commit ...`, before anything is written or sent.
- **Leak rules.** `ls-files --others --exclude-standard` runs in every submodule, so its own `.gitignore` applies. The built-in deny list, `SyncDenyPath`
  and `SyncMaxMb` apply to its untracked files; a glob matches the file's leaf, its path inside the submodule, or its path from the top
  (`libs/sub/vault/*`), and `-AllowUntracked` does the same. A refusal names the path from the top. Nothing is written for any repository when one refuses.
- **Cost.** The first run pushes each submodule's history; later runs push the new objects. `repo.git` grows by the submodules' objects like it does by the parent's.

## `lib/hidden-run.js`

Runs a command with no console window, at below-normal priority and half the threads (unless `CARGO_BUILD_JOBS` / `RUST_TEST_THREADS` are set); the
queue and a `Dispatcher.Wrapper` use it for a job on the controller. `--local "<reason>"` and `--journal <id>` in front are removed; without
`--journal` it writes a journal entry of its own, unless the command starts a script that journals itself (`mq`, `mq.ps1`, `job.ps1`, `remote.ps1`, and
the names in `MQ_JOURNALING_SCRIPTS`). Environment: `MQ_JOURNAL_DIR`, `MQ_JOBS_DIR`, `MQ_PROJECT`, `MQ_DISPATCHER`, `MQ_JOURNAL_ID` (tests).

## Environment

| Variable | Meaning |
|---|---|
| `MQ_REMOTE_POLL_LIMIT`, `MQ_REMOTE_SLOT_LIMIT` | shorten the runner's two waits (the tests) |
| `MQ_REMOTE_STALE_SECONDS` (30), `MQ_REMOTE_SYNC_LIMIT` (600) | the poller's heartbeat age and `syncing` time after which it stops the run (the tests shorten them; a whole number of 1 or more, else the default; `SyncLimit` in a machine or class row comes first) |
| `MQ_REMOTE_TEST_<NAME>` | a test hook of the agent or runner |
| `MQ_LIMITS` | the limits file when no path is given |
| `MQ_TEST_ROOT` | the base folder of `test/remote-local.test.ps1`'s per-run folders (default `C:\mq-test`) |
| `MQ_REMOTE_RUN` | set by the runner for the command: its run id |
