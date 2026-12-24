# Placement and the dispatcher

Where a job runs and how the dispatcher falls back or splits, the short jobs that jump a hold, the machines the queue sees, jobs that can never be placed, the lease of a direct run, the toolchain rule, and the rule that nothing waits for ever. Index: [scheduler.md](../scheduler.md).

## Placement

`Get-Placement` picks the free capable machine with the lowest `Run + Sync` (+ the dispatcher's `Penalty`), in two passes: the workers first, the Split entry of the dispatcher only if none of
them took the job. A machine that holds the same worktree is skipped (cargo's build lock). Pinned jobs (`-Machine`, `-Local`, and every job while [`mq desktop`](../config.md#commands) is on) use only their machines.

### Fallback and Split (the dispatcher policy)

A class entry of the dispatcher is plain, `Fallback`, `Split` or `Overflow`. The dispatcher is never a first choice.

- **Plain**: the dispatcher's own class; nothing else runs it.
- **`Fallback`**: the dispatcher takes the class only while every other machine of the class is unreachable for `FallbackSeconds` (180), or **absent** (below). Busy, full, held, excluded and
  "dropped a job" all still mean alive: the job waits.
- **`Split`**: the same, and also when every machine that could take the job is *full or held* (room, cap, an exclusive job's hold) and the estimated wait for them is over `SplitWaitMinutes`
  (60; `MQ_SPLIT_WAIT_MINUTES` overrides it). A machine that is busy-flagged, too busy on CPU, not yet probed, or running this worktree is not "full": the job waits.
- **`Overflow`** (the [default project config](../config.md#default-project-config)'s): the dispatcher takes the job when no other machine of the class can take it now or within
  `OverflowWaitMinutes` (2), and this controller has the room: CPU under `OverflowCpuPct` (60) and free memory for the class's `MemGb`. A machine that is not free (busy flag, disk, battery,
  unreachable) or that dropped the job is not waited for; a full one, or one running this worktree, is when its estimate is within the wait. A busy controller takes nothing: the job waits for
  whichever is free first. While the workers are out it still gives up after `BlockedSeconds` if the controller has not taken it. Everything said of a split below (estimate, admission, `kind = split`) holds for it too.
  The controller's load is read by `Get-ControllerLoad` (`lib/controller-load.ps1`).
- **The wait estimate** (`Get-MachineWaitSeconds`) simulates the machine: the running jobs end after the p90 of their kind less the time they have run (at least 60 s), the queued tickets
  ahead start in order when they fit and run for the median of their kind, an exclusive job keeps everything else out. The statistics come from the job journal (`Get-RunStats`: median, p90),
  else the entry's `Run`. The shortest wait of the full machines counts; a machine that can never fit the job gives none. A placement of this kind has `kind = split`, reason `builder wait ~75 min > 60: desktop`.
  - **A kind of command.** A limit rule of the `Limits` file (`Rules`, `Match` and `Limit` over 0: [limits](../transport/limits-and-usage.md)) says that a command runs for a multiple of its class's
    usual time (a `-Full` gate). `Get-JournalRunStats` also counts a finished run that matches such a rule under `<class>|<machine>|<the rule's Match>` and keeps the rules in the table's `@rules`
    entry; a lease and a ticket are put in the kind by their command (`Get-CommandKind`, the first rule that fires, as the limit's). A kind without history uses the class's statistics. With rules, a run that
    matches none also counts under `<class>|<machine>|` (the plain runs), and a command of no kind is judged by that entry first: the class's own entry holds every run, the kind's long ones too. A journal entry
    whose command was cut at 1,500 characters carries the kind of the whole command (`cmdKind`, [journal](../journal.md)).
  - **Past the p90.** A run that has outlived the p90 of its kind has no known end (the class's limit is a stop, not an estimate), so the time left is `max(60 s, p90 - age, a quarter of the age)`
    (`Get-RemainingSeconds`): no step at the p90, the estimate grows with the run, and a gate at 40 minutes is guessed 10 minutes from its end. It is never more than the attempt's time limit less its age
    (at least 60 s; the lease carries the limit as `limit`, 0 or none = not bounded), so an old lease or a clock step forward does not open the split alone.
- **Admission.** The hook `Test-DispatcherAdmission($Ticket, $Fresh)` says whether the dispatcher may take a job now: `$true` admits, a text is the reason it may not, anything else refuses.
  It is asked fresh, just BEFORE the dispatcher's admission lock is taken (a slow hook must not hold every other dispatcher up), and again just before the run; every hook has a time limit
  ([Nothing waits for ever](#nothing-waits-for-ever)). A refusal before the run gives the attempt back (`Requeue`, journal `abandoned`) and the
  ticket waits again. It guards only the Split path: `-Local` and the offline fallback ignore it. No hook admits.

### The hold

### Short jobs jump a held job

A ticket that fits nowhere and has waited `Jobs.HoldSeconds` (120; `MQ_HOLD_SECONDS`) **holds** its first-choice machine: later tickets are not admitted there. A non-exclusive job whose median
there is under `Jobs.ShortJobSeconds` (120; `MQ_SHORT_SECONDS`; the plain runs' median of its class; a command that matches a limit rule, a [kind](#fallback-and-split-the-dispatcher-policy), is never short, with history or none)
still goes first, before an exclusive holder and before a plain one (a gate or launcher class whose memory does not fit beside the running jobs: it waits for them to end, and the short jobs behind it
would wait too), when the machine has room, until the jumpers have added `Jobs.JumpBudgetSeconds` (300) of expected run time (their p90) to the holder's wait (`lease/<machine>.jumps` = `{ "accounts": { "<ticket id>": seconds } }`, one account per holder, so a holder that changes between rounds keeps its account; accounts of tickets that no longer wait are dropped; an older `{ id, seconds }` file reads as one account; under the
admission lock). Then the holder runs and no new short job jumps it: a holder waits at most the budget longer. An exclusive job never jumps. A hold is made only when the ticket would fit
an emptied machine. The jumps fill the **drain**: once the machine is empty (none of our jobs) no short job jumps a held job, so the quiet time of the duty cycle (above) is never restarted and the holder reaches its back-off. Tickets of the `First` classes go first; those that have waited the hold time go before younger ones.

**A holder that shares the machine** (a class that is not exclusive: a gate or launcher that runs beside other jobs) is passed by any job, short or not, that still fits the room with
the holder's need (and one more job) taken off it (`Test-JobBesideHolder`; asked first, so such a job costs no budget). The holder's room stays free, so it loses nothing. A job that would eat that room
waits (`held for <class>`) unless it is short and the holder's budget has room: then it jumps, as before an exclusive holder, and the jump is counted.

## Machines as the queue sees them

| State | Placement |
|---|---|
| `enabled` | normal |
| `maintenance` (inside a window) | normal when it answers; **unreachable counts as busy** (reason `maintenance: <why>`): the job waits and the dispatcher does not take over |
| `disabled` | **absent**: no new admission, reason `disabled: <reason>`, its classes fall back to the dispatcher at once (its `Fallback` or `Split` entry), under the dispatcher's rules |
| `invalid` (the machine file fails validation) | absent, reason `invalid config: <why>`; the rest of the queue works |
| `disabled` with `DisabledUntil` in the past | enabled (no daemon: every round reads the clock) |

Running jobs keep their leases and finish. The machine list is re-read each round when the caller gives `MachinesNow`, so `mq machine disable` is seen by a waiting job.

## Jobs that can never be placed

A job that no machine will ever take **fails at once with exit 3** and a line that names every machine's reason (`job: no machine can ever take class X: builder: ...; mini: ...`). It never waits
for ever. `Get-JobBlockers` decides, each round, before and after the probes.

**Permanent reasons** (waiting will not change them):

| Reason | Text |
|---|---|
| the job is pinned elsewhere (`-Local`, `-Machine`) | `the job is pinned to <m> (-Local)`, `not named by -Machine` |
| the machine dropped the job (an abandoned attempt) | `dropped the job` |
| the machine's `Classes` list does not name the class | `class X is not in the machine's Classes list` |
| the ranking has no entry for the machine or its `os:` entry | `class X is not offered here (the ranking has no entry for <m> or os:<os>)` |
| the machine file is invalid | `invalid config: <why>` |
| disabled with no end, or an end later than the give-up window (`Jobs.BlockedSeconds`, `MQ_BLOCKED_SECONDS`, 1800 s) | `disabled: <reason>` |
| a busy flag with no `until=` (it has no end) | `busy flag (drain, no end)` |
| the probe says the toolchain is missing or differs from the controller's (when the project sets `Toolchain`) | `toolchain missing`, `toolchain differs from the controller` |
| the machine's memory less its reserve is under what the class needs (the class's table need, unclamped: `Classes.<class>.<machine>.MemGb`, `Needs.<class>.MemGb` or `Jobs.Default.MemGb`, never a learned one; an `Exclusive` class counts the same way, its `MemGb` or else the default; an unknown memory is never refused); placement skips the machine like one that does not offer the class | `not enough memory: 8 GB with 6 GB kept free leaves 2 GB, class X needs 6 GB (Jobs.Default.MemGb; set Classes.X.<machine>.MemGb to run it there)` |

**Transient reasons** (the job waits, within the bounds below): unreachable or offline, a busy flag with an end, a CPU full in two probes (`full: CPU 97 %`), on battery, disk low, full or held (room, cap, an exclusive
job, a hold), a maintenance window, a disable that ends within the give-up window.

A machine blocked for good by its config or probe is also removed from the machines placement may use (`Get-PlacementNames`), so a class's `Fallback` or `Split` dispatcher entry takes
over at once instead of waiting for it. If every machine is blocked for good, `Placeable` is false and the job fails. A machine blocked for good is not one the job waits for, so it does not count in `BlockedSeconds` either: the job ends once the others have been blocked for a reason that is not load for that long. A job that waits only for a transient reason is bounded too:
[Nothing waits for ever](#nothing-waits-for-ever).

## Direct runs hold a lease

`mq remote -- <command>` (and `mq remote -Attach`) without `-Journal` is a direct run: nobody placed it. It still takes a lease, so the room counts it and it is never an orphan (a run with no lease at all is
a dead controller's, or one of another session's).

- **When.** Before the `start` call, on the machine that takes the job (after the prepare and the push, so a run that is refused, cannot prepare or push, or finds the machine busy opens none). The lease is
  `Open-DirectLease` (`lib/job-queue.ps1`): the memory and threads of the run's class need (`Get-TicketNeed`, the learned figure when there is one; the class is the one `mq job` would give the command, none = `Jobs.Default`), the
  grant, `run` = the run id, `cwd`, `worktree`, `direct = true`. It is not admitted: a person asked for the run, the room is not asked. It is written under the machine's admission lock, so a dispatcher that is
  placing a job reads it. The lock is waited for up to 10 s (a dispatcher holds it for one admission, milliseconds); when it is still held after that, the lease is written without it and the warning
  line says so (a job being placed at that moment may miss the lease for one round). The capacity is the machine file's `MemGb` and `Threads`, else the cached probe file as it is (a probe is never made for it); with
  neither, the need is the class's with unknown capacity. The learned figure is looked up under the same key the queue gives a ticket (`Get-TicketNeedKeys`, with the worktree's path), so a command that names the
  worktree's path finds its history.
- **Every `MaxJobs` slot held.** The run is a person's: it goes on, and its lease takes an **over-cap slot** (`MaxJobs`+1 up to 2 x `MaxJobs`, `over = true` in the file), written under the same lock. The room counts it like
  any lease (its memory and threads are reserved, `Jobs` is above `Cap`, so no free slot and no job is placed beside it until it ends) and a warning line says so. The readers (`Get-HeldLeases`, the sweep,
  `mq machine`, `mq job -Status`, `disable --now`) do not care about the slot number. Only when the over-cap slots are all held too is there no lease: the run goes on and a warning line says so (it counts as a run
  no lease explains).
- **End.** The lease is closed like a queue lease (`Close-Lease`: a record with `closed`, kept for the cached probe) on every way out of `mq remote`: the command's end, a refusal, an error, Ctrl+C. A failed start is
  closed the same way, because the start may have reached the worker (an answer that was lost): it is emptied (no record) only when the `stop` that follows says `RC-STOPPED no such run` (the machine has no folder for
  the run: nothing started). A killed controller (or `mq remote`) cannot close it, but the OS drops the hold on its file with the process: `Get-HeldLeases` lists a lease only while its holder lives, so the next
  reader counts the slot as free and the run it started, which then has no lease, is an orphan until its runner stops it (no poller for 5 minutes) or `-Attach` follows it.
- **`-Attach`.** An attach of a run nobody follows (its journal entry's owner is gone, or there is none) re-adopts it: it opens a lease of the entry's class for that run, naming the run's own worktree (the entry's
  `worktreeKey`, `''` when it has none), unless a live lease already names the run. That check is made inside `Open-DirectLease`, under the machine's lock (it returns `$null` with the reason), so two attachers
  of one run get one lease; the journal's `Resume-JournalEntry` takes the entry under a lock for the same reason. An attach of a run that someone follows, or whose entry is finished, opens none.
- **`mq machine disable --now`** stops direct runs too: their leases name the run like a queue lease does ([machines.md](../machines.md#what-happens-to-jobs)); the poller of a stopped direct run ends with exit 3.
- **The queue's runs.** `mq job` starts `mq remote` with `-Journal <ticket> --force` and its own lease; that `mq remote` opens no second lease. (A direct run with `--force` by hand, with no `-Journal`, does.)

## Toolchain per ticket

One machine state (`Free`, the room) is shared by every ticket of a round, whichever dispatcher made it. A project that names no `Toolchain` compares nothing, and one that does compares the probe's `rustc=` id with the
controller's. So the toolchain is not part of `Free`, and a ticket carries its own:

- **The ticket** stores `Toolchain`: its dispatcher's controller id, or the marker `(no toolchain rule)` when the project names none or the controller cannot resolve it. It stores `Channel` too (the project's
  `Toolchain`, the name the worker's id is read under; absent for a no-rule ticket). A ticket without `Toolchain` is an older queue version's: it is not compared per ticket; one without `Channel` is compared
  with the state's `Rustc`.
- **The state** of a worker carries the probe's ids: `Toolchains` (channel -> id, the whole map of the probe file) and `Rustc` (the id of the caller's channel; both absent for an unreachable machine, the dispatcher
  and a hand-made state: never compared). `Free` of the shared state is worked out with no toolchain check; the job's own `Get-MachineFree` answer (with the rule and its channel) still gives its reasons and its
  permanent blockers.
- **`Get-Assignments` skips a machine per ticket** (`Get-TicketToolchainRefusal`, which reads the id of the ticket's own `Channel`): a ticket with a rule skips a machine whose id differs (`toolchain differs from
  the controller`) or is missing (`toolchain missing`: an entry for the channel that is empty); a channel with no entry in the map is not compared; a no-rule ticket takes any machine. Skipped for one ticket, the
  machine stays free for the next: an older ticket whose toolchain does not fit never keeps the machine from a ticket that fits. A ticket skipped for its toolchain does not count as waiting on the machine
  (`Test-TicketLeansOn`). The list of placement names (`$names`) is built from the shared view of the machines (no toolchain rule of one dispatcher), so a worker one ticket refuses stays there for the others; for the
  refusing ticket a worker whose toolchain is missing or differs (not "not probed yet") is not reachable, so the class's Fallback or Split dispatcher entry takes over at once, the same from every dispatcher's view.
- **No rule.** The cargo preset's default `Toolchain` is the channel of `rust-toolchain.toml`, else of the legacy file `rust-toolchain` (a bare channel name, or TOML; the `.toml` wins when both exist); a project with
  neither has no rule. A probe of a project with no rule sends no `Channel`, the agents (`agent.ps1`, `agent.sh`) then run no `rustc` and print no `rustc=` line, and `mq remote -Probe` says `toolchain not checked`.
- **Two caches.** The controller's id is worked out once when `mq job` starts (a toolchain installed later is seen by the next job); a worker's ids are in the probe file `probe-<machine>.json`, shared by every
  session and project of the jobs folder and at most `Free.ProbeSeconds` old (a toolchain changed on a worker shows after that). The file keeps **one id per channel**: `Toolchains` = `{ <channel>: <id> }`
  and `ToolchainTimes` = `{ <channel>: <UTC ticks of the probe that read it> }`, merged with the previous file's maps on each write (`Get-ProbeCached`). A probe sets the entry of its caller's channel (an empty
  id when the worker lacks that toolchain); a probe with no channel (a project with no rule) or a failed one removes nothing. `Rustc` is still written (the last prober's id) for older readers. A caller
  passes its channel: a fresh file whose map has no entry for it, or one older than `Free.ProbeSeconds`, is stale for that caller, and it probes again; the returned probe's `Rustc` is the id of its channel. So
  two projects on different channels, and a project with no rule next to one with a rule, never read each other's id. A file with no `Toolchains` (an older version's) is read as it was: its `Rustc` stands for every
  caller, until the next probe rewrites it.

## Nothing waits for ever

No job, dispatcher, runner, probe, lease or wait can block for ever, and a killed process, a reboot, a dropped network, a full disk, a corrupt file or a step of the clock leaves the queue able
to place the next job within these bounds, with the cause in the job journal and in the line the job prints (infrastructure, exit 3):

| What waits | Bound | Knob |
|---|---|---|
| a job blocked only by reasons that are not load (every machine it could use unreachable, disk below `Free.MinFreeGb`, a busy flag with an end, on battery, maintenance) | 1800 s, then exit 3 naming each machine's reason; the count starts over when a machine is free or blocked by load | `Jobs.BlockedSeconds`, `MQ_BLOCKED_SECONDS` (the older `MQ_UNREACHABLE_SECONDS` is read too) |
| a job that has waited in all (not counting its attempts; checked at the top of every round, so attempts that are given back for ever do not skip it) | 21600 s, then exit 3 with every machine's reason | `Jobs.MaxWaitSeconds`, `Needs.<class>.MaxWaitSeconds`, `MQ_MAX_WAIT_SECONDS` |
| a busy flag with no `until=`, a disable with no end | no wait: the job that needs only that machine fails at once; a `Fallback` class falls back | |
| a run on the dispatcher | its limit (`-Limit`, a matching rule, the larger of the class's row of the limits file and the formula for the dispatcher's entry, else the limits file's `Dispatcher`, 3600 s), and the hang rule (no CPU in the run's job for the class's `Idle` window): exit 124 | `Limits` file: `Dispatcher`, `Classes.<c>.Limit`, `Idle` |
| the `mq remote` of an attempt | the attempt's limit (6 h when it has none) + 1800 s of waits and sync + `-Lost` + 120 s: its tree is ended, the run is stopped on the machine (`-Stop -Internal`), the attempt is abandoned | |
| `git push` of the sync | 300 s per try (three tries) | `MQ_PUSH_LIMIT_SECONDS` |
| a call to a machine | its timeout, the write of the script included | |
| a project hook (`Get-ProjectJobClass`, `Convert-ProjectCommand`, `Test-DispatcherAdmission`) | 10 s in a runspace of its own; a timeout is an error (class, command) or a refusal (admission) with the reason `timed out after 10 s`; a call that cannot be stopped stays in its runspace, and until it ends the hook's calls answer `timed out` at once (one stuck runspace per hook, not one per call) | |
| a ticket or lease whose holder cannot be read from the process list | a lease is judged by the hold on its file; a ticket lives 6 h after it was last written; a ticket file that is not valid JSON, or has a field of the wrong type (an `Id` that is no name, a `Pid`, `Start`, `Time` or `Turn` that is no number), is named in one `WARNING` line with the cause, kept 60 s, then set aside as `<name>.bad` (kept a week); deleted when it is over 10 minutes old. A lease, probe, jumps or stop file with a wrong type in it is skipped (a lease file that does not parse and was last written over 10 s ago counts as whole), never an error of every `mq job` | |
| `mq job` itself dying | the dispatcher's wrapper and the `mq remote` it started end with it (a Windows job object with `KILL_ON_JOB_CLOSE`) | |

A duration inside one process is a Stopwatch and an age across processes is UTC against UTC (`Get-AgeSeconds`), so a step of the clock, the daylight-saving change included, moves neither.
Queue state that cannot be written (the disk is full, a read-only ticket file: also at the admission, where the lease is given back first; only a sharing violation is a wait there) ends the job with `cannot write queue state: <why>`; a lease (or its `<machine>.admit` lock) that cannot be written ends it with `cannot write the lease: <why>`
(exit 3): only a sharing or lock violation, another process holding the file, is a wait. A closed lease stamped more than 60 s in the future (the clock stepped back) is no recent close. The workers' side is in [runner.md](../transport/runner.md#a-runner-that-dies).
