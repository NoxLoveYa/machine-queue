# The hang rule and usage

What bounds a run that does nothing and what a run really used. The code is `remote/runner.{ps1,sh}`, `lib/job-limits.ps1` and the poller (`Wait-Run` in `lib/remote-main.ps1`). Index: [transport.md](../transport.md).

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
The limits come from one table, the project config's `Limits` file ([`examples/limits.example.psd1`](../../examples/limits.example.psd1)): `Idle`,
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
figures as samples, [needs.md](../needs.md)). **One sampler** runs every 2 s while the state is `running`, whether the hang rule is on or not, and serves both.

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
with the exact `cpu_sec`, `run_sec` the command's own seconds (macOS: two readings of perl's `CLOCK_MONOTONIC` around the command itself, to the millisecond, so a step of the machine's clock is not in it; the wall clock to the second when perl does not answer, and a reading that fails counts 0; so the sync, the slot wait and a test hook's delay are not in it), `avg_cores = cpu_sec / run_sec` and `peak_cores` at least `avg_cores`. A run whose command never started has none; a run that was stopped while its command ran has one (macOS: written after the command was ended and reaped). On macOS the final line waits (at most 10 s) for a usage tick that began before the command ended, and a tick that wakes later writes nothing over it.
The older `peak` file stays for older controllers.

- **Poll field 9:** the final line's tokens joined by `,` (`v=1,final=1,run_sec=184,…`), sent once the run has ended. The controller keeps `peak_cores`, `avg_cores`, `cpu_sec` and `run_sec`.
- **Result file** (`-ResultFile`): `peakCores`, `avgCores`, `cpuSec` and `runSec` next to `peakMemMb`; 0 = not measured (a missing, non-numeric, negative or absurd value is 0).
- **Journal:** `attempts[].peakCores`, `avgCores`, `cpuSec`, only when above 0 ([journal.md](../journal.md)).
- **Probe:** one `run=<run id> mem_mb=… mem_max60_mb=… peak_mb=… cores30=… run_sec=…` line per live run that has a usage file; Windows adds `commit_free_gb`, `commit_limit_gb` and `commit_growable` (1 system-managed or growable page file, 0 fixed, empty unknown)
  (`FreeVirtualMemory`: the commit limit minus the commit charge, page file included, in GB), macOS `mem_pressure` (`kern.memorystatus_vm_pressure_level`: 1 normal, 2 warn, 4 critical).
  The queue's probe cache keeps them as `Runs` (`[{ Id, MemMb, MemMax60Mb, PeakMb, Cores30, RunSec }]`), `CommitFreeGb`, `CommitLimitGb`, `CommitGrowable` and `MemPressure`.
- **Not measured, by design:** a run on the controller itself (`lib/hidden-run.js` holds no Job Object and the controller runs one job).
