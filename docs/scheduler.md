# The queue: classes, placement, the dispatcher, reasons

How `lib/job-lib.ps1` (pure functions), `lib/job-queue.ps1` (files and the wait loop) and `lib/presets/cargo.ps1` decide where a job runs, and how the CLI that calls
them, `mq job` (`lib/job-main.ps1`), starts a job. The functions and their arguments are listed at the end. Machines are
[`docs/config.md`](config.md)'s; names here are invented: workers `builder` (Windows) and `mini` (macOS), the dispatcher `desktop`.

## The model

- A **job** is a command with a **class**. The ranking says which machines may run a class and what a run costs. A machine that the ranking does not list under a
  class never gets it.
- A **ticket** is a waiting job (a file in `<jobs dir>/queue`). A **lease** is a running job's slot on a machine (a file `<jobs dir>/lease/<machine>-<n>.lease` held
  open by the job's process: the OS frees it when the process dies). There is no daemon: every waiting process reads the same files each second and works out the
  same assignment (`Get-Assignments`), then takes its machine's admission lock and re-checks before it writes its lease (so a shared or reused answer admits nothing the room would refuse). The assignment is worked out only
  when something changed: the round's text (`Get-AssignmentSignature`: the tickets, each machine's room, leases, toolchain, the run statistics, the clock in 5-s steps) is the same as the last round's, the last result is
  reused. And it is worked out **once per round for all of them** (`Get-SharedRound`): the first process whose signature is new takes `queue/assign-<hash>.lock`, works the whole queue out and writes it, with the hash of the signature, to
  `queue/assign-<hash>.json` (`<hash>` = the first 8 characters of the hash of the process's ranking and placement env knobs: two projects on one jobs folder keep one file each, and a file nobody has written for an hour is removed; the answer per ticket, the reasons, the wait estimates the admission reuses); the others read that file and work out their own round only when their signature differs (their files changed under them).
  A process that does not get the lock polls for the file at most 5 s (`Get-SharedRoundWaitMs`), then works the round out itself: a hung holder stalls nobody, a lock that cannot be made, or an `assign-<hash>.json` that cannot be
  written, means no sharing, not a failure. A process says once when it cannot write the probe file (the probes are then not shared). With a dispatcher admission hook (its answer is per ticket) each process works its own round out, as far as its own ticket (`-StopAfter`). 20 waiting jobs cost about 10 CPU-seconds
  a second when each worked out the whole assignment each second, 40 about 4.7 cores with `-StopAfter` per process; the shared round costs one assignment per signature change.
- The **dispatcher** is this controller as a machine (`Dispatcher` in the project config: `Name`, `Penalty`, `SplitWaitMinutes`, `Wrapper`, `Required`). It has no
  resource model: one job at a time, run through the `self` transport.

## The class of a command

`Get-JobClass` returns `@{ Class; Reason; Warning; Force; Source }`, in this order:

1. The hook `Get-ProjectJobClass($Command)`. `$null` passes. `@{ Class; Reason; Force }` decides. `@{ Warning }` alone adds the warning to the class the rest decides. The warning is printed (`job: warning: ...`) once, when an attempt starts on a machine that is not the dispatcher; never for a dispatcher run or `-Plan`.
2. The project's `Classify` rules, in order, first match. A rule needs a `Class` and any of these conditions; all it has must hold:
   - `Match`: a regular expression on the whole command (words joined by a space), or with `Part = 'head'` on the words before the first ` -- `.
   - `Position`: wildcard patterns for the command's first words (`@('bash', 'test/*.sh')`); word 0 is compared by its file name without `.exe`. It never sees text inside an argument.
   - `Env`: the name of a variable that must be set and not empty in this process. A rule with `Env` **forces** its class: `-Class` does not replace it.
3. The presets the project lists (`Presets = @('cargo')`).
4. The ranking's `DefaultClass`. With none the class is `''` and the caller must give `-Class`.

`Resolve-JobInfo` applies `-Class`: it replaces the class unless the class is forced (an `Env` rule, or a hook that said `Force`). A `-Class` the ranking lists in `Unforced` wins over a forced class.

### The cargo preset

`Get-CargoJobClass` knows cargo's command line (global flags, `+toolchain`, `xwin`, `--`). Kinds: `build` (compile only), `release` (a release-profile build or
`test --no-run`), `test` (runs tests), `portable` (`cargo fmt`, or only the test binaries listed in `Cargo.Portable`), `other`. `CargoClasses` maps a kind to a class name
(`@{ build = 'build'; test = 'test'; ... }`); a kind with no entry is `cargo-<kind>`. A command with no cargo word gets no class from the preset.

`Cargo.Cross = @{ Tool = 'xwin'; Target = '...' }`: a Windows worker runs plain `cargo` (the tool word and `--target <Target>` are dropped); another OS runs a class of
`Cross.Classes` (default: the build and release classes) as `cargo <Tool> ... --target <Target>`. The preset also gives the thread variables (`CARGO_BUILD_JOBS`,
`RUST_TEST_THREADS`: the job's thread grant, at most the machine's `CargoBuildJobs` / `TestThreads`) and exports `Get-CargoCall`, `Get-CargoSubcommand`,
`Test-CargoCompileOnly` and `Test-TrustedProgram` for a project's hooks.

## The command on a machine

`Convert-CommandForMachine` applies, in order: the hook `Convert-ProjectCommand($Command, $Machine, $Class, $Context)` (for every machine, the dispatcher included;
`$Context = @{ Owner; Fake }`; `$null` leaves the command); the first word `bash` on a Windows machine becomes the machine's `Bash` key (default
`C:\Program Files\Git\bin\bash.exe`); the presets' rewrite (cargo's `Cross`).

## The ranking file

How the file's values are read (numbers written as text, booleans, unknown keys): [config.md](config.md), "The ranking file is read leniently".

`examples/ranking.example.psd1` has every key. In short: `Classes` (class -> machine -> entry), `Needs`, `Jobs`, `Free`, `Limit`, `First`, `Unforced`, `DefaultClass`, `FallbackSeconds`, and `Kinds` (class -> `test`, `build` or `run`: the journal's job kind for a class whose name does not say it, [journal.md](journal.md)), and `Project` (`@{ ... }`: a project's own keys; the queue never reads inside it). `mq job -Status` names every other key it does not know (`Jobs.HoldSecnds`, a class entry's `Fallbak`: a typo is never silently ignored), a machine's `Classes` entry the ranking lacks, and a `Jobs.Learn.Window` or `MaxAgeDays` over its cap (1000, 3650) or over what `NeedKey` keeps.
`Import-Ranking $path $projectConfig` fills the keys a file lacks and adds the project config's `Dispatcher`, `Classify`, `Presets`, `CargoClasses`, `Cargo`, `Toolchain`, `Hooks`.
The old keys `DesktopPenalty` and `DesktopWaitMinutes` are read when no project config is given.

**`os:` entries.** A class table may hold `os:windows` or `os:macos` besides machine names. `Expand-RankingForMachines` turns them into one entry per machine: an entry named after
the machine wins, else the entry of its OS (a copy), so a new worker of that OS takes the class with no ranking edit. The dispatcher takes a class only through an entry of its own
name. A machine whose `Classes` key does not name a class loses its entry for it. Run the queue on the expanded ranking; keep a class that needs a prepared machine free of `os:` entries.

### The smallest useful ranking

One class, every Windows worker, this controller as the overflow. Save it as the file the project config's `Ranking` key names
(`.machine-queue/ranking.psd1` in the [README](../README.md#quick-start)); every other key keeps its default. The numbers are
guesses: `mq job -History -Needs` and the journal replace them with measured ones ([journal.md](journal.md)).

```powershell
@{
    DefaultClass = 'test'
    Needs   = @{ 'test' = @{ MemGb = 4; Share = 0.5 } }
    Classes = @{
        'test' = @{
            'os:windows' = @{ Run = 120; Sync = 3; Cold = 300 }
            desktop      = @{ Run = 120; Sync = 0; Split = $true }
        }
    }
}
```

`mq job -Plan -- <command>` shows the class a command gets and which machines can or cannot take it, and why. A command whose class has
no entry for any enabled machine fails at once with exit 3 ([Jobs that can never be placed](#jobs-that-can-never-be-placed)).

## Is a machine free, and does the job fit

- `Get-MachineFree`: reachable, a busy flag file (`drain` or `now`, optional `until=`; a flag with no `until=` has no end and is permanent, like a disable with no end), the toolchain (when the project sets `Toolchain`, the probe's must equal the controller's), disk, AC power,
  "Free" is binary. There is **no CPU rule for jobs that share a machine**: `Free.CpuIdle` (a machine over it with none of our jobs was not free) is gone, because what the CPU does beyond our jobs is already taken off the thread
  room (`foreign` below) and a saturated machine is stopped by the CPU-full gate (`CpuFullPct`, two probes in a row). A `CpuIdle` key in an old ranking file is read without error, ignored, and `mq job -Status` warns.
  A job of an **`Exclusive` class** (the whole machine, its timings stay as measured: a timing run's limits are 10-15 ms) has one CPU rule, a **duty cycle** (below). A need that is only cut to the whole machine
  (**`Whole`**: at or above the room of an empty machine, memory less reserve less `Free.OsUseGb`, whether it comes from the table or from learning) takes all the room, waits for the machine to be empty (none of our jobs, no orphan, no heavy run), then runs: **no free-memory floor** (a live machine never shows all its room free) and **no CPU rule**: it measures nothing. A need above what the empty machine's probe shows free (less the reserve, none of our jobs counted) is `Whole` at the start too, **but only when the shortfall looks like an idle OS's**: the empty room (memory less reserve less `Free.OsUseGb`) less what the probe shows (`EmptyMemGb`) is at most `Free.OsIdleGb.<os>` (windows 6, macos 8) less `Free.OsUseGb`. A larger shortfall is a **load that is not ours** (a program mq did not start holds the memory, or the commit limit is short: `CommitFreeGb`, a hard limit, is never read as an idle OS): the need stays an ordinary one, `full: N GB free, needs M` (on a machine none of our jobs run on, with the use and the key: `(7 GB in use, over Free.OsIdleGb.windows 6)`; short of commit: `full: N GB of commit free, needs M`), with no hold (a hold would only idle the machine) and bounded by `Jobs.MaxWaitSeconds`. While a seen lease of ours has no `run=` line in the probe (`room.LeasesNoLine`: it syncs, an old agent) what it uses is unknown, so the shortfall is not called foreign: the need is `Whole` by the probe, waits for the machine to empty and keeps its hold. A need above the commit limit of a **fixed** page file (less an idle OS's use and the reserve) is refused at once (`Get-MemoryRefusal`, `commit headroom N GB`, [config.md](config.md)); with a system-managed page file, or a probe without `commit_growable`, a commit shortfall only waits. The same rule serves the fit, the hold and the wait estimate (`Test-NeedTakesWholeMachine`, with the room's `Capacity`). Such a need (it has no duty cycle to release its hold) cannot wait out a **run no lease explains**:
beside one it keeps **no hold** (`Test-NeedHeldByForeignLoad`: the other jobs fit around the orphan, instead of the machine standing idle for the 6 h max wait) and its wait estimate is infinite, so a Split entry opens; it is admitted when the machine is empty of the orphan too. The same holds for an ordinary need above `EmptyMemGb` (the orphan's memory is counted by name there: `full` beside it, and no lease of ours ends that).

  **The CPU an exclusive job needs: the duty cycle** (`Update-ExclusiveDuty`, `Test-JobFits`). Its ticket **holds its first-choice machine** (the existing hold: no new job starts there, the running ones end) so that the machine
  drains. On the **empty** machine (none of our jobs, no heavy run) the job starts as soon as the probe's CPU is under `Free.ExclusiveCpuIdle` (default 30; 101 or more = off): the whole CPU counts, whoever's it is (our own
  tail after a build, a virus scan, the owner's work); there is no estimate of how much of it is ours. While it reads 30 % or more the job says `cpu 40 % (exclusive needs under 30)` and keeps its hold. A lease that **closed after
  the probe started** may have used far less than it reserved, so its probe says nothing: `waits for a fresh probe` (at most `Free.ProbeSeconds`; the wait estimate is `ProbeSeconds`), the hold stays and no short job jumps it.
  Our own bursts never matter once the machine is empty, and while our jobs run the job says `waits for the machine to empty`. A **run no lease explains** (an orphan: another session's, a dead controller's) is no job of ours that ends by itself:
  the machine counts as **empty** for the cycle while only such runs are there (the quiet time runs, no short job jumps into it), the job still does not start beside the run (`a run no lease explains is there`), and when the quiet
  time is over a back-off begins as it does at a loud CPU (its reason says `a run no lease explains on the empty machine for 10 min: ...`), so the other jobs run and a Split class reaches the dispatcher.

  A foreign load that never ends must not idle the machine for ever, so the hold is bounded: when the empty machine's CPU has not read quiet **`Free.ExclusiveQuietSeconds` (default 600) after the machine became empty**
  (a probe that *started* after those seconds decides: the reading that ends the window is a fresh one, so a tail of 600 s is still waited out), the hold is let go for **`Free.ExclusiveBackoffSeconds` (default 1800)**: other
  jobs run there, no hold is kept, and the ticket says `cpu 40 % on the empty machine for 10 min: other jobs run for 30 min, then it holds again`; its wait estimate is **infinite** (a cycle of 30 minutes is no wait that ends: the hold may come back to a loud CPU), as a foreign load that never ends was, so a class's **Split** entry (the dispatcher) opens at the first back-off and takes the job under SplitWaitMinutes; a class that has only a Fallback entry still waits for its machine and ends at `MaxWaitSeconds` with that reason. Then it holds again (the
  quiet time counts from the end of the back-off, or from the next time the machine is empty, whichever is later). The machine therefore stands with no job at all at most `ExclusiveQuietSeconds` (plus one probe period) in
  every `ExclusiveQuietSeconds + ExclusiveBackoffSeconds` + the drain: 10 minutes in 40 with the defaults, **once per clock step a process did not measure, or damaged duty file** excepted: one of those restarts the quiet time, so then at most twice
  `ExclusiveQuietSeconds` (plus a probe period) in 40 minutes, once. A step that a looking process measures (below) restarts nothing: the sim holds the 10 minutes in 40 under a clock that steps every few minutes, both ways. Slow rounds do not restart it (below). Under a load that never ends the ticket still ends at `MaxWaitSeconds` (6 h) with exit 3 and that reason in the
  line and the journal's `reason`.

  The state is a small file in the jobs folder, **`exclusive-duty.json`** (written atomically, under `exclusive-duty.lock`, which a process that does not get it skips: it works from its own reading that round):
  `{ Empty: { <machine>: { Since, Seen } }, Backoff: { <machine>: { Until, Cpu, Len, Orphan?, Clamped? } }, Gen?: { <machine>: n } }`, per **machine** (one cycle for every exclusive class there: two classes never fall out of step), every stamp as text of UTC ticks. `Since` is when a queue process first saw the machine empty and `Seen` is refreshed every 30 s.
  A round that blocks on a slow probe of another machine takes minutes (2 x 60 s and a pause), so "not seen for 2 minutes" proves nothing: an empty time not seen for longer than that is **counted afresh only when a lease of the machine was admitted
  since it was last seen** (any lease record of the machine, open or closed: the machine was not empty), or when it was not seen for `ExclusiveQuietSeconds` + 2 minutes (every process of the queue died); the same rule for another process that cleans up. The admission of an exclusive job
  also ends the machine's empty time (a run shorter than 2 minutes would leave the old one, and its own CPU tail would read as foreign load). `Until` is the end of a back-off, `Len` its length in seconds (from the ranking of the process that began it: every reader checks the record against that length, not its own), `Cpu` the reading that caused it (for the reason), `Orphan` that it began for a run no lease explains, `Clamped` when it was first cut to its length (below). The file is shared by every project of the jobs folder: a process creates, refreshes and clears the records of a machine only while **its own ranking has a waiting exclusive ticket for it, or it holds the machine for a waiting carried ticket** (another project's process that has neither must not restart this one's quiet window); any process drops a record nobody looks after (an empty time that is stale by the rule above, an expired back-off with no empty time) and the file goes when nothing is left; an unexpired back-off stays for the next ticket. A missing, empty, torn or corrupt file, a wrong type in
  a field and a stamp ahead of the clock (the clock stepped back) are **no back-off and no empty time**; a back-off further ahead than its length is **cut to its length from now**, not dropped (the hold does not come back inside what was a back-off), so no state, and no step of the clock, makes a back-off longer than
  `ExclusiveBackoffSeconds` (a step forward ends it early). The first cut is stamped (`Clamped`) and a back-off is **not cut again within one length of that stamp**: a clock that steps back every few minutes would renew it at every step and the hold would never come back (the readers still never take more than its length from now). A clock that steps back again after the cut (the stamp is then ahead of the clock) moves the back-off and its stamp back by the step, what was left at the cut stays and the length cap applies: the back-off is on for at most one length from that step, not for as long as the step. **A process that was looking measures the step itself**: its own Stopwatch does not step, so (the wall clock's move since its last look) less (the Stopwatch's move) is the step, and when it is over the 60-s slack the machine's records (`Since`, `Seen`, `Until`, `Clamped` when set) move by it, both ways, before the rules above: what was left of a back-off stays what was left, an empty time keeps its age. A round reads its Stopwatch at the same moment as its clock, at its start, before the probes: the minutes a stalled worker's probe takes are no clock step (read after them, that time looked like one and shifted the records forward by it). A step is measured when the last look was under 2 minutes ago; a process that was not looking (it started or was blocked for longer) keeps the rules above (cut to the length from now, a large step restarts the quiet time once). Every process of the jobs folder measures the same step, so the file keeps a generation per machine (`Gen`): a process shifts only while the generation it saw at its last look is still the file's (equal) and writes a fresh one (a random number, never a count: the file goes when no record is left, and a count that began again would meet the one another process still holds), so a second process does not shift again. A process takes the file's generation into its look only after it wrote the file (a write that was skipped, the lock busy, leaves the file's generation as it was, and the look goes back to where it was before the round, so the next round measures the same step again while the last look is under 2 minutes old). A **small step back** (without a look to measure it: under `ExclusiveQuietSeconds`, over the 60-s slack) moves the empty time back by the step instead of restarting it, so a clock that steps back often still lets the quiet time complete; a **large** one restarts it once. A file that **cannot be written** (read-only, no access, a full disk) cannot keep the quiet time, so no back-off could begin: it is said once per process (`WARNING: the exclusive duty cycle's state file <path> cannot be written ...`), the write is tried 8 times (about 0.2 s) per round, and the cause is part of the reason of a job that gives up at `MaxWaitSeconds`. The knobs are read as numbers (`ExclusiveQuietSeconds` 30 to 86400, `ExclusiveBackoffSeconds` 60 to 86400; a text or a value outside is the default, 0 or less for
  `ExclusiveCpuIdle` too) and `mq job -Status` names them. The old `Free.SettleSeconds` and `Free.IdleCpuTrustSeconds` (the settle windows of earlier versions) are ignored and named; an old probe file with their fields (`IdleCpuPct`,
  `IdleCpuAt`, `Settling`, `SettleFrom`, `TailSeconds`) reads without error and its next write drops them.

  The back-off only lets the hold go: the job is still taken when the machine is empty and its probe reads quiet (the CPU, fresh-probe and empty-machine gates of `Test-JobFits` apply as always), and its reason names the back-off while it is refused. The CPU-full gate and memory pressure are held the same way only while none of our jobs is
  there (they may be ours) and keep no hold, with an unbounded wait (`Test-NeedHeldByForeignLoad`). A heavy run there gives `a heavy run is there` and no hold.

  **The ticket carries its hold.** The hold used to be worked out from the ranking of each waiting process, so another project's process (a ranking with no such class: `Get-FirstChoice` was `$null`) never kept the machine free for the exclusive ticket and
  filled it for ever (the exclusive job was admitted 2 times in 6000 s against 8 with one ranking). The ticket of an exclusive class now has `Exclusive = $true`, `FirstChoice = <machine>` and `HoldOrder = [<machine>, ...]` (`New-Ticket`: the class's machines by Run + Sync, lowest first, among the entries that are no
  Fallback or Split, within `-Machine`; none for `-Local`; a machine the class can never use is left out when the ticket is made: its memory under the class's need, known from the machines file's `MemGb` or else from the cached probe, or a toolchain that differs in a probe no older than 2 minutes). **Every** process that reads such a ticket (`Get-TicketHoldOrder`), the queuing one included, holds for it the first machine of its `HoldOrder` that is free, reachable, not dropped by the ticket, within its `-Machine` pins and not refused for its toolchain,
  whatever its own ranking says of the class (a ranking that is recomputed every round, or another project's that ranks the machines otherwise, would hold another machine and fill the one the ticket drains: all of them hold the same one; a ticket with only `FirstChoice` is a one-entry order). A reader's wait estimates count the held ticket
  on that machine too (`Test-TicketLeansOn`). The jump rules are the same (a short job may jump a drain, never the empty machine); the hold is let go while the machine's back-off stands (`MachineBackoff` of the room, read from
  `exclusive-duty.json` by every process whatever its classes, also in the admission's own look) and comes back when it ends. A ticket of an older version without the fields works as before.
  **What is promised (v0.1).** Within **one project** (one ranking, one set of waiting processes) the exclusive hold is **guaranteed**: the ticket drains its machine, starts when the machine is empty and quiet, and the duty cycle bounds the idle time as above. **Everywhere** it is **bounded**: a stale hold expires (below), and an orphan never blocks a machine (the cycle counts it as empty; a whole-machine need beside one keeps no hold). **Across projects that share one queue folder it is best effort**: each project's process reads the others' tickets with its own ranking, its own machine list and its own timing knobs. The carried `HoldOrder` is the mechanism for that best effort: it makes all of them hold the one machine the queuing process chose (the first of the order that is free for the ticket), instead of each ranking choosing its own, and it makes them step the duty cycle for that machine. A machine the reader does not know (not in its machine list) cannot be held by it, and the quiet time is each reader's own when the rankings differ (the back-off length is the one stored in the record), so the guarantee above is not made for them.

  **A carried hold never idles a machine for ever.** Every process that holds a machine for a waiting carried ticket also steps the duty cycle of that machine (`Update-ExclusiveDuty`), with its own quiet and back-off times when its ranking has no such class: the ticket's own process may stay alive and run no
  rounds (a blocked console, a suspended process) and a ticket made by hand with a live pid has none, and nobody would start the back-off. A reader no longer holds for a carried ticket older than its max wait plus the hold time (`Get-MaxWaitSeconds`, `Get-HoldSeconds`: its process gives up at its max wait).
- `Get-MachineRoom` + `Test-JobFits`: memory and threads. A job's **need** (`Get-JobNeed`) is `Needs[class]` (or `Jobs.Default`), the class entry of the machine overriding `MemGb`, `Share` or `Threads`;
  `Exclusive` takes the whole machine. The threads are `Threads` (an absolute count, at most the machine's CPUs) or `Share` (`max(1, floor(Share x CPUs))`); `Threads` wins when both are given, and a later layer
  (Default, `Needs`, the machine's entry) replaces an earlier one. A `Threads` or `Share` that is no number is ignored (the layer below it stands) and `mq job -Status` names it. The built-in `Jobs.Default` is `MemGb = 6; Threads = 2`: a class with no `Needs` entry, and an orphan with no usage sample, reserve 6 GB and 2 threads
  (L2's correction raises a heavier one at the first probe that sees it). A ranking that sets `Jobs.Default.Share` keeps its old meaning. A light `DefaultClass` is a class with `Threads = 2` in `Needs`. The room is the smaller of the ledger (capacity less KeepFree less every lease at its reservation) and the probe (what is free now, counting the jobs
  admitted after the probe started). Unknown capacity means one job at a time. `MaxJobs` caps the jobs.
- **Heavy.** A machine's `Heavy` key (`Match`, `Ignore`, `MemGb`, `Threads`, `StateGlob`) names a long run the queue leaves room for. The probe's `heavy` field says it is there (any value but empty, `0`, `no`,
  `none`, `false`); `heavy_heap` and `heavy_cpu` give what it really uses. Its memory and threads are reserved in the room (`Get-HeavyReserve`: the probe's values, then the machine's `Heavy.MemGb` /
  `Threads`, then `Jobs.Heavy`, then 8 GB and 4 threads), and only a job that needs the whole machine waits for it.

### Learned reservations

The class table is the **first-run guess**. After a command has run on a machine its reservation comes from what it used ([needs.md](needs.md): the key, the store, the samples).

**The estimate** (`Get-NeedEstimate`, per machine; the exact key counts with 1 usable sample, the family key with 2, else the class table):

- Memory: `est` is the **heaviest** usable peak of the window (at most 10 samples, none older than `MaxAgeDays`): a cached and a cold build share a key, and a lower figure (the p90 of ten)
  would reserve for the cached one and let the cold one run out of memory.
  `MemGb = round_up_0.1(est x (1 + MemMarginPct) + MemPlusGb)`, the margin doubled below 3 samples, at least `MemMinGb`. A heavier run raises it at once; it falls only as the heavy run leaves
  the window (10 runs, 30 days). A failed or limit run counts only when it raised the peak (the store keeps it only then). A sample dated more than a day ahead of now (a clock that stepped
  forward), one older than `MaxAgeDays` and one with a field that is no number are skipped by readers: **the readers' clock is the only clock that decides anything**, and only what they skip.
  **The store's own write counter decides what it keeps, no clock:** every stored sample takes the next number of the store's counter (`seq`, under the lock) as its `n` and its entry as `usedN`;
  the window of an entry keeps the samples with the highest `n`, and the cut to `MaxEntries` / `MaxBytes` keeps the entries of the write first, then those with the highest `usedN`. So a writer
  whose clock is ahead, behind, steady or alternating can neither push the real samples out of a window nor keep its own entries in the store for ever, and **no entry and no sample is ever deleted
  because of its age or its date**; samples older than `MaxAgeDays` stay in the file until the counter pushes them out, and readers ignore them by the real age. [needs.md](needs.md#the-store) has the details.
  `Learn.Window` is at most 1000 (the store keeps at most 100 per entry, `NeedKey.Window`) and `MaxAgeDays` between 1 and 3650: a larger value is cut to that and learning stays on; `0` or below is not valid (the default applies, `mq job -Status` says so).
- Threads: `ceil(p75(avgCores) x (1 + CoresMarginPct))`, at least 1, over the samples that measured cores. The **grant** (what `CARGO_BUILD_JOBS` and `RUST_TEST_THREADS` are set to) is not learned: it
  stays the class's own setting (`Share` or `Threads`; a class with no `Needs` entry has `Jobs.Default`'s: **2 threads unless the ranking says otherwise, and that count is the grant as well as the
  reservation**). With the cargo preset `mq job -Status` warns for such a class: `class X has no Needs entry: it reserves and is granted Jobs.Default (2 threads)`; a class that lists only the dispatcher (no resource model, Grant 0) does not warn; give the class a `Needs` entry to
  size it. The lease's `threads` is the reservation; `grant` is the grant (a lease without it, an older queue version's, grants its `threads`).
- A learned value may exceed the class table. A need (learned or table) at or above what an empty machine has room for (memory less reserve less `Free.OsUseGb`, default 1) is cut to that room and becomes `Whole`: it waits for an empty
  machine and then runs, with no free-memory floor (only an `Exclusive` class also waits for a CPU under `Free.ExclusiveCpuIdle`). A learned need never makes a machine incapable: only the class's table need does (below).
  An exclusive class skips all of this: the whole machine, no free-memory floor; its table `MemGb` (else `Jobs.Default.MemGb`) still decides whether a machine is capable of it.
- The ticket carries the learning key (`NeedKey`, `Get-TicketNeedKeys`), so every dispatcher that reads it looks the same history up; `Get-TicketNeed` is `Get-JobNeed` with the estimate of that key
  from `Ranking.NeedStore` (the store, read once per poll and again under the admission lock).

**The effective reservation of a running job** (`Get-EffectiveReservation`). Its lease has a `run` (the run id `mq remote -RunId` is given, made at admission); the probe's `run=` line of that run is `U`, used only
for a lease the probe started after. `R` is what the lease reserved.

| Case | memory | threads |
|---|---|---|
| no `U` (old agent, stale probe, old lease, exclusive) | `R` | `R` |
| learned (`from` = history) | `max(R, U.peak x 1.15)` | `max(R, ceil(U.cores30))` |
| first run, `run_sec < RampSeconds` | `max(R, U.peak x 1.15)` | `max(R, ceil(U.cores30))` |
| first run, `run_sec >= max(RampSeconds, 0.8 x the class's median run)` | `max(U.peak x 1.5, R x FirstRunFloor, MemMinGb)` | `max(1, ceil(U.cores30 x 1.25))` |

The class's median run is `Get-RunStats` for the lease's class on that machine (the journal's median, else the ranking's `Run`, else 300 s), so a cargo build is past its link before it shrinks;
a lease with no class waits for the ramp alone. It grows at the first probe that sees more, and shrinks only for a first-run job, once. Memory terms are running maxima (`U.peak` never falls), CPU is a 30 s average rounded up and moves
only the thread room.

**The room** (`Get-MachineRoom`; without `Runs` every term is the one of the older queue):

```
headroom(L) = U ? max(0, eff.mem - U.mem) : ((L ramping or L has a run id) ? R.mem : 0)      (a lease has a run id from its admission, its `run=` line comes once the run is going: a run that syncs or waits for a slot is still to use R)
ledger      = MemTotal   - KeepFree - sum eff.mem - the orphans' reservations
probe       = MemFree    - KeepFree - sum unseen R.mem - sum seen headroom
commit      = CommitFree - KeepFree - sum unseen R.mem - sum seen headroom      (Windows, when the probe has commit_free_gb)
mem room    = min(ledger, probe, commit)
explained   = sum over seen leases (U ? U.cores30 : R.thr) + closed-seen threads + the orphans'      (the foreign CPU percent of the hold decision uses max(U.cores30, grant) for seen and closed-seen leases instead)
foreign     = max(0, round(CpuPct / 100 x Cpus) - explained)
thread room = floor(Cpus x ThreadOvercommit) - sum eff.thr - the orphans' threads - foreign
```

The hold's "empty machine" room uses the same `eff` values.

**Orphans** are runs the probe lists (a `run=` line) that no lease, live or just closed, explains. Their count is the larger of the probe's runner count less the seen leases (a lease that
still syncs has no runner yet, so the count alone is too low) and the lines no lease names less the leases that have no run id (an older queue version's: their line is theirs). An orphan with a
line reserves `U.peak x 1.15` memory and `max(1, ceil(U.cores30 x 1.15))` threads, but never less than `Jobs.Default` while its run is younger than `RampSeconds` (it has not reached its peak); one with
none yet, or one of an old agent that lists no runs, reserves `Jobs.Default`. A direct run is not an orphan: it holds a lease ([Direct runs](#direct-runs-hold-a-lease)).

**Admission gates** (`Test-JobFits`, none for a job that needs the whole machine except the first): `memory pressure` (macOS `mem_pressure` 2 or more: the machine is not free),
`full: N jobs since the last probe` (at most `AdmitPerProbe` leases admitted after the probe started: a wrong estimate shows only when a probe sees the job; `AdmitPerProbe = 0` = no limit.
**Only jobs of unknown size count, and only they are held:** a job is *known* when its need came from history (`from = 'history'`) **and** from at least 3 runs (the lease stores `runs`, the need has `Runs`;
`Test-NeedKnown`). A known job neither counts toward the limit (so a burst of them is admitted in one round) nor is refused by it (after two first runs a known job is admitted). A figure from one or two
samples can be far off, so such a job still counts and is still held, like an unseen one: a burst of them goes in pairs),
`full: CPU 97 %` (the CPU at or over `CpuFullPct` in **two probes in a row**: one probe samples 2 s, and the probe file keeps the CPU of the probe before as `PrevCpuPct`; the first probe after a
silence blocks nothing; `CpuFullPct = 0` = off).

- **A machine that has taken its `AdmitPerProbe` jobs since its last probe does not hold the next job:** the job spills, in the same round, to the next machine that fits, as it would if the
  first machine were full. The wait for a new probe (at most `ProbeSeconds`, 30 s) is only for a job no other machine can take.
- **The wait estimate and the hold know the gates of the machine's own load** (a CPU over `CpuFullPct` in two probes, memory pressure): with none of our jobs on the machine nothing of ours can end
  the gate, so the wait there is infinite (a `Split` dispatcher then takes the job, text `builder wait ~999+ min > 60`) and no hold is kept for it; with jobs of ours there the wait starts when the
  first of them ends and a hold stays.

**Knobs** (`Jobs.Learn`, defaults in `Get-LearnConfig`): `Enabled` $true, `Live` $true, `ProbeTerms` $true, `Window` 10, `MaxAgeDays` 30, `MemMarginPct` 20, `MemPlusGb` 0.25, `MemMinGb` 0.5, `CoresMarginPct` 25,
`FirstRunFloor` 0.5, `AdmitPerProbe` 2, `CpuFullPct` 95. A number that is no number (`'abc'`, a negative one) is ignored: the default applies and `mq job -Status` warns. A flag (`Enabled`, `Live`, `ProbeTerms`)
follows the rule of every flag of the ranking: the booleans `$true` and `$false` are read as they are; the text `'true'` or `'false'` (any case) is understood too, with a warning that says to write the boolean; any other value (`'no'`, `1`, `0`) counts as false and `mq job -Status` warns. `Live = $false` stops the correction of running jobs and the reading of the probe's `run=` lines (every orphan holds `Jobs.Default`). `ProbeTerms = $false`
drops the commit term and the memory pressure gate. `RampSeconds` and `ThreadOvercommit` stay in `Jobs`.

**Rollback to the decisions before the learning briefs** (no code change):
`Jobs = @{ ...; Learn = @{ Enabled = $false; Live = $false; ProbeTerms = $false; AdmitPerProbe = 0; CpuFullPct = 0 } }`: the class table only, no live correction, no commit term, no pressure gate, no
per-probe limit, no CPU gate. The room then equals the old formulas whatever the probe carries (`test/job.test.ps1`, "rollback (M1)"). `Enabled = $false` alone keeps the live correction and the gates.
To get the default of a job of unknown size from before the 2-thread rule (half the machine) add `Default = @{ MemGb = 6; Share = 0.5 }` to `Jobs`: `Jobs = @{ Default = @{ MemGb = 6; Share = 0.5 }; Learn = @{ ... } }`.

Importing past journal runs (`-Seed`) is planned for v0.2: learned sizes come from real runs.

**A key with no `ok` run never lowers the table.** The estimate carries `OkRuns`, the usable samples whose outcome is `ok`. With none (a first run that failed in 3 s with 50 MB, or only
`limit` runs), `Get-JobNeed` reserves the larger of the class table's memory and the estimate's, and keeps the table's threads: a failed run says what it used, not what the next (maybe
cold) run needs.

The self test's learned scenarios run alone with `mq job -SelfTest -Name learned`; its fake machines have no run id unless `MQ_FAKE_LEASE_RUN` is set (the scenarios set it, so a scripted probe can name the run of a lease).

## Placement

`Get-Placement` picks the free capable machine with the lowest `Run + Sync` (+ the dispatcher's `Penalty`), in two passes: the workers first, the Split entry of the dispatcher only if none of
them took the job. A machine that holds the same worktree is skipped (cargo's build lock). Pinned jobs (`-Machine`, `-Local`) use only their machines.

### Fallback and Split (the dispatcher policy)

A class entry of the dispatcher is plain, `Fallback` or `Split`. The dispatcher is never a first choice.

- **Plain**: the dispatcher's own class; nothing else runs it.
- **`Fallback`**: the dispatcher takes the class only while every other machine of the class is unreachable for `FallbackSeconds` (180), or **absent** (below). Busy, full, held, excluded and
  "dropped a job" all still mean alive: the job waits.
- **`Split`**: the same, and also when every machine that could take the job is *full or held* (room, cap, an exclusive job's hold) and the estimated wait for them is over `SplitWaitMinutes`
  (60; `MQ_SPLIT_WAIT_MINUTES` overrides it). A machine that is busy-flagged, too busy on CPU, not yet probed, or running this worktree is not "full": the job waits.
- **The wait estimate** (`Get-MachineWaitSeconds`) simulates the machine: the running jobs end after their class's p90 less the time they have run (at least 60 s; past the p90, the class limit),
  the queued tickets ahead start in order when they fit, an exclusive job keeps everything else out. The statistics come from the job journal (`Get-RunStats`: median, p90, limit), else the
  entry's `Run`. The shortest wait of the full machines counts; a machine that can never fit the job gives none. A placement of this kind has `kind = split`, reason `builder wait ~75 min > 60: desktop`.
- **Admission.** The hook `Test-DispatcherAdmission($Ticket, $Fresh)` says whether the dispatcher may take a job now: `$true` admits, a text is the reason it may not, anything else refuses.
  It is asked fresh, just BEFORE the dispatcher's admission lock is taken (a slow hook must not hold every other dispatcher up), and again just before the run; every hook has a time limit
  ([Nothing waits for ever](#nothing-waits-for-ever)). A refusal before the run gives the attempt back (`Requeue`, journal `abandoned`) and the
  ticket waits again. It guards only the Split path: `-Local` and the offline fallback ignore it. No hook admits.

### Short jobs jump a held exclusive job

A ticket that fits nowhere and has waited `Jobs.HoldSeconds` (120; `MQ_HOLD_SECONDS`) **holds** its first-choice machine: later tickets are not admitted there. A non-exclusive job whose class median
there is under `Jobs.ShortJobSeconds` (120; `MQ_SHORT_SECONDS`) still goes first when the holder is an exclusive class and the machine has room, until the jumpers have added
`Jobs.JumpBudgetSeconds` (300) of expected run time (their p90) to the holder's wait (`lease/<machine>.jumps`, under the admission lock). A hold is made only when the ticket would fit
an emptied machine. The jumps fill the **drain**: once the machine is empty (none of our jobs) no short job jumps a held exclusive job, so the quiet time of the duty cycle (above) is never restarted and the holder reaches its back-off. Tickets of the `First` classes go first; those that have waited the hold time go before younger ones.

**A holder that shares the machine** (a class that is not exclusive: a gate or launcher that runs beside other jobs) keeps no strict hold: any job, short or not, passes it when it still fits the room with
the holder's need (and one more job) taken off it (`Test-JobBesideHolder`). The holder's room stays free, so it loses nothing; a job that would eat that room waits (`held for <class>`).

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
- **`mq machine disable --now`** stops direct runs too: their leases name the run like a queue lease does ([machines.md](machines.md#what-happens-to-jobs)); the poller of a stopped direct run ends with exit 3.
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
(exit 3): only a sharing or lock violation, another process holding the file, is a wait. A closed lease stamped more than 60 s in the future (the clock stepped back) is no recent close. The workers' side is in [transport.md](transport.md#a-runner-that-dies).

## Limits, retries, state files

- `Get-AttemptLimit` (`max(Factor x Run + PlusSeconds, ColdFactor x Cold)`, 0 = none), `Get-AttemptNoProgress`, `Get-AttemptLost`, `Get-AttemptInteractive`, `Get-AttemptEnv` read the class entry. The limit
  lookup is one function so a limits file can replace it later.
- <a id="checkout"></a>**Checkout.** A class entry of a machine may say `Checkout = 'per-run'` (default `'shared'`; read by `Get-ClassCheckout` in `lib/job-lib.ps1`, anything but `per-run` is shared). A **shared** class
  builds in the worktree's one folder `wt/<key>` on the machine, so two runs of one worktree there run one after the other (the second waits on the worktree's lock). A **per-run** class
  builds nothing that has to survive (scripts, text tests): each run gets a folder of its own, `wt/<key>@<n>` (the lowest free `n`, reused), so two runs of one worktree run side by side on one machine
  ([transport.md](transport.md#folders-shared-and-per-run)). A direct `mq remote` run reads the key from its class entry; `mq remote -Checkout per-run|shared` says it by hand (the queue passes its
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
mq job -Status                  machines (state, probe, jobs and room, a hold), the leases held, the queue
mq job -Prune [-Apply]          remote worktree folders whose worktree is gone, and the disk budget (a dry run unless -Apply); a worker is also pruned by itself after a job ([config.md](config.md#the-automatic-prune))
mq job -History [-Needs] ...    the job journal ([journal.md](journal.md))
mq job -SelfTest                a queue with fake machines (below)
```

The switches come before `--` (or before the first word that is not a switch); the command's own `-p` stays the command's. **Exit code:** the command's; 124 (the time limit ran
out or the command was hung: a failure, never retried); 130 (stopped by hand with `mq remote -Stop`, never retried); 3 (infrastructure: every capable machine dropped the job,
no machine can ever take it, every machine it could use stayed blocked for 30 minutes (or it waited 6 hours in all), or an attempt returned no usable result); 1 (refused or bad use); 2 (`-SelfTest` refused). A
command that exits 3 by itself is a result (its attempt ended with `infra = false`).

- **A job pinned to a machine** (`-Machine`, or `-Local` for the dispatcher) goes only there. Pinned to a machine that is **disabled**, it is refused with exit 1 and a line that names the
  reason and the end of the disable (`job: machine 'mini' is disabled: moved to another desk (until 2030-01-31 14:00 +01:00); --force runs it there anyway`); `--force` runs it
  there with a warning line. A machine whose file is **invalid** is refused whatever `--force` says. `-Plan`, `-Status` and `-History` are never refused. The refusal applies to
  `mq remote` the same way ([transport.md](transport.md)); the attempts the queue starts itself carry `--force`, so a machine disabled after the queue admitted a job is draining it, not refusing it.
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
