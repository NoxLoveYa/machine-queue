# Limits, the CLI and hooks

The limits, retries and state files, the `mq job` CLI and its self test, hooks, and the functions a caller uses. Index: [scheduler.md](../scheduler.md).

## Limits, retries, state files

- `Get-AttemptLimit` (`max(Factor x Run + PlusSeconds, ColdFactor x Cold)`, 0 = none), `Get-AttemptNoProgress`, `Get-AttemptLost`, `Get-AttemptInteractive`, `Get-AttemptEnv` read the class entry. The limit
  lookup is one function so a limits file can replace it later.
- <a id="checkout"></a>**Checkout.** A class entry of a machine may say `Checkout = 'per-run'` (default `'shared'`; read by `Get-ClassCheckout` in `lib/job-lib.ps1`, anything but `per-run` is shared). A **shared** class
  builds in the worktree's one folder `wt/<key>` on the machine, so two runs of one worktree there run one after the other (the second waits on the worktree's lock). A **per-run** class
  builds nothing that has to survive (scripts, text tests): each run gets a folder of its own, `wt/<key>@<n>` (the lowest free `n`, reused), so two runs of one worktree run side by side on one machine
  ([transport.md](../transport.md#folders-shared-and-per-run)). A direct `mq remote` run reads the key from its class entry; `mq remote -Checkout per-run|shared` says it by hand (the queue passes its
  class's value that way). Admission: a machine that is running a job of the same worktree is skipped for a **shared** class only (the machine's one folder is taken); for a per-run class it is not.
  The queue's own runs get the class's value too: `Get-ClassCheckout` (`lib/job-lib.ps1`) says it and `Get-RemoteAttemptArgs` passes `-Checkout per-run` (a shared class passes nothing).
  **A per-run run and a shared run of one worktree never wait for each other**: the shared run takes `lock/<key>` and `wt/<key>`, the per-run one `lock/<key>@<n>` and `wt/<key>@<n>`, and each run pushes refs of its own,
  so nothing is common to them. The machine state's `Worktrees` therefore lists only the worktrees of runs that hold their shared folder (`Get-SharedWorktrees`: a lease whose `checkout` is shared; the lease records the run's folder mode, so `mq remote -Checkout shared` on a per-run class counts and `-Checkout per-run` on a shared class does not; a lease without one is judged by its class), and a ticket
  of a per-run class never looks at it (`Test-WorktreeTaken`). The machine's `MaxJobs`, memory and threads still bound how many run side by side.
- An abandoned attempt: `Get-RetryAfterAbandon` says `same` (the machine again, up to 6 times when only a Fallback machine is left, else 2), `move` (the next capable machine) or `giveup` (exit 3).
- Files in the jobs dir: `queue/<id>.json`, `lease/<machine>-<n>.lease`, `lease/<machine>.admit` (lock), `lease/<machine>.jumps`, `probe-<machine>.json` (+ `.lock`; shared by all sessions, 30 s), `exclusive-duty.json` (+ `.lock`), `queue/assign-<hash>.json` (+ `.lock`).
- Environment: `MQ_BLOCKED_SECONDS` (`MQ_UNREACHABLE_SECONDS`, its older name), `MQ_MAX_WAIT_SECONDS`, `MQ_PUSH_LIMIT_SECONDS`, `MQ_FALLBACK_SECONDS`, `MQ_HOLD_SECONDS`, `MQ_SHORT_SECONDS`, `MQ_SPLIT_WAIT_MINUTES`, `MQ_ADMIT_DELAY_MS` (a test hook), `MQ_REMOTE_RUN` (set by the runners; the self test reads it), `MQ_JOB_START_DELAY_MS` (a test hook: holds a dispatcher run before its exit code is read), `MQ_SELFTEST_THROW` (a test hook: the self test throws, to show an error ends it as a failure).

## The CLI: `mq job`

```
mq job [-Class c] [-Local] [-Machine a,b] [--force] [-Limit s] [-Group g] [-Parent id] [-FailFirst] [-Poll ms] -- <command>
mq job -Plan -- <command>       class, machines (can / cannot, absent and why) and the command each would get; nothing runs
mq job -Status                  machines (state, probe, jobs and room, a hold), the leases held, the queue; the controller's CPU and free memory, and each
                                machine's GPU load (NVIDIA: nvidia-smi; Apple: ioreg, no root; `n/a` when unreadable; a call of its own, remote/gpu.*)
mq job -Prune [-Apply]          remote worktree folders whose worktree is gone, and the disk budget (a dry run unless -Apply); a worker is also pruned by itself after a job ([config.md](../config.md#the-automatic-prune))
mq job -History [-Needs] ...    the job journal ([journal.md](../journal.md))
mq job -SelfTest                a queue with fake machines (below)
```

The switches come before `--` (or before the first word that is not a switch); the command's own `-p` stays the command's. **Exit code:** the command's; 124 (the time limit ran
out or the command was hung: a failure, never retried); 130 (stopped by hand with `mq remote -Stop`, never retried); 3 (infrastructure: every capable machine dropped the job,
no machine can ever take it, every machine it could use stayed blocked for 30 minutes (or it waited 6 hours in all), or an attempt returned no usable result); 1 (refused or bad use); 2 (`-SelfTest` refused). A
command that exits 3 by itself is a result (its attempt ended with `infra = false`).

- **A job pinned to a machine** (`-Machine`, or `-Local` for the dispatcher) goes only there. Pinned to a machine that is **disabled**, it is refused with exit 1 and a line that names the
  reason and the end of the disable (`job: machine 'mini' is disabled: moved to another desk (until 2030-01-31 14:00 +01:00); --force runs it there anyway`); `--force` runs it
  there with a warning line. A machine whose file is **invalid** is refused whatever `--force` says. `-Plan`, `-Status` and `-History` are never refused. The refusal applies to
  `mq remote` the same way ([transport.md](../transport.md)); the attempts the queue starts itself carry `--force`, so a machine disabled after the queue admitted a job is draining it, not refusing it.
- **The machines list is re-read** every 5 s while a job waits (`MachinesNow`), so `mq machine disable` is seen. The job sees the dispatcher as the last machine.
- **Limits.** `-Limit`, else the class's row of the project's limits file (`Limits`), else `max(3 x the class median + 120 s, 2 x the cold build)` from the ranking; the hang rule
  (`Idle`) goes to every remote attempt as `-IdleLimit` / `-IdleCpu`, and `-NoProgress` only while that rule is off. A run on the dispatcher has one too (`-Limit`, a matching rule, the larger of the class's row and the formula for the dispatcher's
  entry, else the limits file's `Dispatcher`, 3600 s; a `Limit` of 0 in a rule or class row is skipped, not "no limit") and the hang rule: its tree used no CPU for the class's `Idle`
  window (exit 124, `hung: no CPU for N s`). Under a dispatcher **wrapper** the hang rule is off until the wrapper's command starts: `mq job` sets `MQ_STARTED_FILE` and `lib/hidden-run.js`
  writes that file when the wrapper has given it its turn, so the wrapper's wait for a shared slot is no hang. A wrapper that does not pass the environment on (or does not run
  `hidden-run.js`) never signals: such a run has only its time limit. The wait for a slot counts against that limit: raise `Dispatcher` or the class's `Limit` where a run may wait longer.
- **A job on the dispatcher** runs `<Wrapper...> <Node> lib/hidden-run.js [--journal <id>] --local "<reason>" <command>`; the wrapper's words may hold `{label}` (`<prefix> job <class>
  <worktree>`); without a wrapper it is `<Node> lib/hidden-run.js ...`. `Dispatcher.Env` is set for the run (the name's case kept) and put back after it. A wrapper or program that is
  not found abandons the attempt (exit 3 when no machine is left); with `Dispatcher.Required` and no wrapper the job is refused at once (exit 1). A run that is ended at its limit
  has its whole process tree ended (it runs in a job object `mq job` holds: it ends with `mq job`, however `mq job` ends). A program of `mq job` is started suspended, put in the
  job object and then resumed, so nothing it forks is ever outside the job (also the very first start of a process, which compiles the job object's type); a stop runs `taskkill /T` on
  its tree first and ends the job object after.
- **A split job** takes the dispatcher only while the admission hook says yes, asked fresh just before the run; a no gives the attempt back (journal `abandoned`, `requeued: <why>`).
- **The queue never fails on its journal and never reads an unreadable result as success.** Every journal call of the loop is guarded; an attempt that returns nothing, a table
  with no exit code, or an exception is infrastructure: exit 3, the attempt and the job closed as `infra` with the reason `the attempt on <machine> returned no result`. Stray
  output ahead of a result is skipped.

### The self test and fake machines

`mq job -SelfTest` builds a fake root (workers `builder` and `mini` with `Transport = 'fake'`, the dispatcher `desktop`, invented classes `build`, `test`, `gate`, `window`, `portable`,
`desktop-only`), then runs real `mq job -Fake <root>` processes against it: placement, fairness, drops, busy flags, leases, the split and its admission, the dispatcher wrapper, disabled and
invalid machines, the admission lock, exclusive drains, short-job jumps, thread caps, the journal entries. It starts real processes, so it is **refused on the dispatcher machine** (exit 2) unless
`-Local` is given or a runner set `MQ_REMOTE_RUN` (the run id every runner exports): run it on a worker with `mq job -Machine <worker> -- bin\mq.cmd job -SelfTest`. It prints
`job self test: N checks, M failed` and exits with M. `-Fake <dir>` alone runs one job against such a root (the layout is in the header of `lib/job-selftest.ps1`).

## Hooks

`Import-ProjectHooks` dot-sources the project's hooks file and keeps the three functions it defines (`Get-ProjectJobClass`, `Convert-ProjectCommand`, `Test-DispatcherAdmission`); a function of the
same name from elsewhere is not taken. A hooks file that defines a function machine-queue already has is refused (`hooks file X defines Y, which machine-queue already has: rename it`). An error in a hook names the hook. A hook runs in a runspace of its own that has loaded the hooks file (its helper functions are there, and so are the ones a hook may call: the cargo preset's, `Get-LeafName` and `Get-JobsDir`; script
variables of the file keep their values between calls) and ends after 10 s (`timed out after 10 s`). An error in a hook is an error: a command it cannot find, or a `Write-Error`, makes the call fail with that message (never an empty answer). The process folder (`[Environment]::CurrentDirectory`) is the caller's for the hook and is put back afterwards. `examples/hooks.example.ps1`.

## Functions a caller uses

```
Import-Ranking [path] [projectConfig]            Expand-RankingForMachines ranking machines        Get-RankingWarnings ranking machines
Import-ProjectHooks path                         Get-JobClass command ranking                      Resolve-JobInfo command ranking [classArg]
Convert-CommandForMachine command m class [owner] [fake] [ranking]                                 Get-JobThreadEnv need m [ranking]
Get-DispatcherName ranking                       New-DispatcherMachine ranking [root]              Get-DispatcherRefusal ranking ticket [fresh]
Get-MachineFree probe toolchain held ranking now [m]                                               Get-MachineRoom probe leases m ranking [closed]
Get-JobNeed class m ranking [cap]                Test-JobFits need room                            Get-Placement class states ranking [exclude worktree only names held why ticketId pinned splitWait durations]
Get-Assignments tickets states ranking [names now durations estCache freshFor stopAfter]                     Get-PlacementReason class chosen states why ranking [only pinned down need room exclude]
Get-PlacementNames machines [free now giveUp]    Get-JobBlockers class machines ranking [free exclude only pinned now giveUp]                    Get-MachineAbsence m [now giveUp]
Get-AttemptLimit | NoProgress | Lost | Interactive | Env class machine ranking                       Get-RetryAfterAbandon transport isFallback realLeft fallbackLeft retriesDone
Invoke-JobMain args                              Invoke-JobQueue ctx                              Invoke-Admission ctx ticket m probe states names now [afterRead lockWaitMs]
Initialize-JobsDir dir   New-Ticket dir fields   Get-Tickets dir   Open-Lease dir machine slots info   Close-Lease lease   Get-HeldLeases dir machine   Get-ProbeCached dir m ranking probeFn
```

`Invoke-JobQueue`'s context table is described above the function in `lib/job-queue.ps1` (`Machines`, `MachinesNow`, `Ranking`, `Toolchain`, `Probe`, `Attempt`, `DispatcherAdmission`, `Durations`, ...).
