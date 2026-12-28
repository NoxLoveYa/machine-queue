# Learned reservations

What a command reserves once it has run before: the learned reservation and its store. Index: [scheduler.md](../scheduler.md).

### Learned reservations

The class table is the **first-run guess**. After a command has run on a machine its reservation comes from what it used ([needs.md](../needs.md): the key, the store, the samples).

**The estimate** (`Get-NeedEstimate`, per machine; the exact key counts with 1 usable sample, the family key with 2, else the class table):

- Memory: `est` is the **heaviest** usable peak of the window (at most 10 samples, none older than `MaxAgeDays`): a cached and a cold build share a key, and a lower figure (the p90 of ten)
  would reserve for the cached one and let the cold one run out of memory.
  `MemGb = round_up_0.1(est x (1 + MemMarginPct) + MemPlusGb)`, the margin doubled below 3 samples, at least `MemMinGb`. A heavier `ok` run raises it at once; it falls only as the heavy run leaves
  the window (10 runs, 30 days). **With a usable `ok` run, only the `ok` runs set the memory** (and count for the margin and for `Runs`): one failed run with a high peak does not size the runs that
  work. An exact key that holds only failed or limit runs falls through to the family when that has 2 `ok` runs. With no `ok` run anywhere the failed and limit ones set it; the store keeps one
  only when it raised the peak. A sample dated more than a day ahead of now (a clock that stepped
  forward), one older than `MaxAgeDays` and one with a field that is no number are skipped by readers: **the readers' clock is the only clock that decides anything**, and only what they skip.
  **The store's own write counter decides what it keeps, no clock:** every stored sample takes the next number of the store's counter (`seq`, under the lock) as its `n` and its entry as `usedN`;
  the window of an entry keeps the samples with the highest `n`, and the cut to `MaxEntries` / `MaxBytes` keeps the entries of the write first, then those with the highest `usedN`. So a writer
  whose clock is ahead, behind, steady or alternating can neither push the real samples out of a window nor keep its own entries in the store for ever, and **no entry and no sample is ever deleted
  because of its age or its date**; samples older than `MaxAgeDays` stay in the file until the counter pushes them out, and readers ignore them by the real age. [needs.md](../needs.md#the-store) has the details.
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
measured(L)   = U ? max(0, eff.mem - U.mem) : 0
unmeasured(L) = (no U, and L ramping or L has a run id) ? R.mem : 0      (a lease has a run id from its admission, its `run=` line comes once the run is going: a run that syncs or waits for a slot is still to use R)
ledger        = (MemTotal - KeepFree - OsUse - heavy) x f - sum eff.mem - the orphans' reservations
probe         = MemFree    - KeepFree - sum unseen R.mem - sum unmeasured - sum measured / f
commit        = CommitFree - KeepFree - sum unseen R.mem - sum unmeasured - sum measured / f      (Windows, when the probe has commit_free_gb)
mem room      = min(ledger, probe, commit)
f             = Jobs.MemOvercommit (below)
explained   = sum over seen leases (U ? U.cores30 : R.thr) + closed-seen threads + the orphans'      (the foreign CPU percent of the hold decision uses max(U.cores30, grant) for seen and closed-seen leases instead)
foreign     = max(0, round(CpuPct / 100 x Cpus) - explained)
thread room = floor(Cpus x ThreadOvercommit) - sum eff.thr - the orphans' threads - foreign
```

The hold's "empty machine" room uses the same `eff` values.

**Memory overcommit** (`Jobs.MemOvercommit`, `f`; 1 = off, the built-in value; the default ranking has 1.5; at most 3; a value that is no number or under 1 is 1, and `mq job -Status` warns). A job
reserves the most its command has used, so the jobs of a machine reserve far more than they use together. With `f` over 1 the jobs that share a machine may reserve more than it has:

- **What is free now, less `KeepFree`, is never multiplied.** A new job starts only when its whole need fits it, less what the jobs not yet measured may still claim.
- Only **measured** headroom is divided. A lease admitted after the probe, or with no `run=` line yet, counts in full, so a burst of starts between two probes cannot overfill the machine.
- `f` is 1 where the probe cannot vouch for the running jobs: no free-memory figure, a lease with no line that the probe term would count at nothing (no run id, or `Live = $false`, past the ramp),
  and while a job that **took the whole machine** runs (its lease has `whole = $true`, or reserves the empty machine's room or more).
- With a **fixed** page file the commit term is not divided: the commit limit is hard there.
- Not changed by it: what fits an **empty** machine (the hold, `Whole` and `Exclusive` needs, a machine that can never take a class), `KeepFreeGb`, the heavy run's reserve (taken off before the
  multiplication), the memory pressure gate and the thread room.
- The wait estimate takes `R / f` of each running job off its simulated room.

The price: if the jobs that were measured low all grow to their reservations at once, they use more than the machine has free, and it pages (or, at the commit limit, allocations fail).

**Orphans** are runs the probe lists (a `run=` line) that no lease, live or just closed, explains. Their count is the larger of the probe's runner count less the seen leases (a lease that
still syncs has no runner yet, so the count alone is too low) and the lines no lease names less the leases that have no run id (an older queue version's: their line is theirs). An orphan with a
line reserves `U.peak x 1.15` memory and `max(1, ceil(U.cores30 x 1.15))` threads, but never less than `Jobs.Default` while its run is younger than `RampSeconds` (it has not reached its peak); one with
none yet, or one of an old agent that lists no runs, reserves `Jobs.Default`. A direct run is not an orphan: it holds a lease ([Direct runs](placement.md#direct-runs-hold-a-lease)).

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
drops the commit term and the memory pressure gate. `RampSeconds`, `ThreadOvercommit` and `MemOvercommit` stay in `Jobs`.

**Rollback to the decisions before the learning briefs** (no code change):
`Jobs = @{ ...; MemOvercommit = 1.0; Learn = @{ Enabled = $false; Live = $false; ProbeTerms = $false; AdmitPerProbe = 0; CpuFullPct = 0 } }`: the class table only, no live correction, no commit term, no pressure gate, no
per-probe limit, no CPU gate. The room then equals the old formulas whatever the probe carries (`test/job.test.ps1`, the rollback checks). `Enabled = $false` alone keeps the live correction and the gates.
To get the default of a job of unknown size from before the 2-thread rule (half the machine) add `Default = @{ MemGb = 6; Share = 0.5 }` to `Jobs`: `Jobs = @{ Default = @{ MemGb = 6; Share = 0.5 }; Learn = @{ ... } }`.

`-Seed` (importing past journal runs) is not in this release: learned sizes come from real runs.

**A key with no `ok` run never lowers the table.** The estimate carries `OkRuns`, the usable samples whose outcome is `ok`. With none (a first run that failed in 3 s with 50 MB, or only
`limit` runs), `Get-JobNeed` reserves the larger of the class table's memory and the estimate's, and keeps the table's threads: a failed run says what it used, not what the next (maybe
cold) run needs.

The self test's learned scenarios run alone with `mq job -SelfTest -Name learned`; its fake machines have no run id unless `MQ_FAKE_LEASE_RUN` is set (the scenarios set it, so a scripted probe can name the run of a lease).
