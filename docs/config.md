# Configuration

What `mq` reads, where it looks, and what each key means. The examples are in [`examples/`](../examples/). Every config
file is a PowerShell data file (`.psd1`): literals only, no commands. Names in this page are invented: machines `builder`,
`mini` and `ci-box`, project `app`.

## Where the files live

| File | Where | Holds |
|---|---|---|
| Machines | `~/.machine-queue/machines/<name>.psd1`, one file per machine | what a machine is and whether it is enabled |
| User config | `~/.machine-queue/config.psd1` | `Default` machine, the dispatcher's `Wrapper` and `Node` |
| Project config | `<worktree top>/machine-queue.psd1`, else `<top>/.machine-queue/project.psd1` | how this project uses the machines |
| Default config | `~/.machine-queue/default/machine-queue.psd1` and its `ranking.psd1` | the same, for every repository without its own ([below](#default-project-config)) |
| Jobs dir | `<temp>/machine-queue/` | queue state, journal, `machines.json` (the snapshot) |

Machines and the user config are per user: every project on the controller shares them. The project config is per repository.

**Search order.**

- Machines: `$env:MQ_MACHINES` (a folder of the shape above, or a legacy single file), else `~/.machine-queue`. An explicit
  path that does not exist is an error. The default folder not existing yet is only a warning.
- Project config: `$env:MQ_PROJECT_CONFIG`, then `machine-queue.psd1` at the top of the worktree that holds the current
  folder, then `.machine-queue/project.psd1` there, then `default/machine-queue.psd1` in the machines folder. With none,
  built-in defaults apply (no classes).
- Jobs dir: `$env:MQ_JOBS_DIR`, else `machine-queue` under the temp folder.

## Machine files

The file name, without `.psd1`, is the machine name: a lowercase word of 1 to 32 letters, digits or `-`, starting with a
letter, not the dispatcher's name and not a Windows device name (`con`, `prn`, `aux`, `nul`, `com1`-`com9`, `lpt1`-`lpt9`). One file per machine means a command that changes one machine never rewrites another
machine's file or loses your comments.

| Key | Meaning |
|---|---|
| `Transport` | `ssh` (default), `local` (the controller runs it itself: tests and one-box use; warns) or `fake` (the self test) |
| `Alias` | ssh only: a `Host` of `~/.ssh/config`, unique across machines. Address, user and key live there |
| `SshPath` | ssh only: full path of the ssh program for every call and git push to this machine; `MQ_SSH` wins over it. Unset: `ssh` from `PATH`. A path that names no file is a configuration error ([a call that sends no script](#a-call-that-sends-no-script)) |
| `Os` | `windows` or `macos` (required) |
| `Root` | build root on the machine, absolute for its OS (`C:\mq`, `/opt/mq` or `~/mq`); required except for `fake`; no `..` |
| `MaxJobs` | most jobs at once, 1 to 64. The memory and threads a job reserves decide below it |
| `MemGb`, `Threads` | the machine's capacity; they win over what a probe reports. Without both the machine runs one job at a time |
| `KeepFreeGb` | memory left for the OS and the user, 0 or more (default by OS: `Free.KeepFreeGb`, macOS 2, Windows 6). A reserve of 6 or less stays as written. One over 6 that leaves the machine less than `Jobs.Default.MemGb` (6) of its memory (32 on a 32 GB machine: no job could ever fit) is replaced by `Free.KeepFreeGb.<os>`, else the OS default, with a warning, but only when that leaves a default-size job (otherwise the machine keeps its own). Where the reserve actually used leaves less than a default-size job, the machine takes no job of that size: it is refused at once (see [classes](scheduler.md)), and the warning says so. The rule: a machine takes no class whose **table** need (`Classes.<class>.<machine>.MemGb`, else `Needs.<class>.MemGb`, else `Jobs.Default.MemGb`; an `Exclusive` class counts its `MemGb` or the default too) is above its memory less its reserve; a need at or above that less `Free.OsUseGb` is `Whole` and waits for an empty machine |
| `BudgetGb`, `MinFreeGb` | disk budget of the build root (default 120 GB: the worktree folders over it are deleted, least recently used first, by the [automatic prune](#the-automatic-prune)), and the free disk below which the machine takes no job (default `Free.MinFreeGb` of the ranking, 20) |
| `KeepDays`, `CacheGb` | [`mq clean`](clean.md#mq-clean): a worktree folder not used for this many days goes (default 7, above 0), and the package caches under `Root`/`cache` are kept under this size (default 10 GB, 0 or more). `mq clean` also reads `BudgetGb` |
| `CargoBuildJobs`, `TestThreads` | caps on the thread count handed to a job |
| `SyncLimit` | seconds a run may stay in `syncing` on this machine before the poller stops it (a whole number, 1 or more; default 600; wins over a class row's `SyncLimit` and `MQ_REMOTE_SYNC_LIMIT`) |
| `Classes` | optional allow-list of class names, any project; empty means every class the project's ranking gives this machine |
| `Env`, `PathAppend` | variables the runner sets for every command (a name starting `JOB_` or `MQ_` belongs to the runner: the machine is invalid with it), and folders it adds to `PATH` |
| `Heavy` | `Match`, `Ignore` (regular expressions on a process command line), `MemGb`, `Threads`, `StateGlob`: a long analysis the queue leaves room for |
| `Maintenance` | weekly windows `@{ Day = 'Mon'; Time = '05:00'; Minutes = 90; Reason = '...' }`, in the controller's local time; `Day` is `Mon`..`Sun`, `Minutes` 1 to 720 |
| `Enabled`, `DisabledUntil`, `DisabledReason` | the state, below |
| `Project` | `@{ <project name> = @{ ... } }`: keys only one project reads. The core never reads inside it |

Numbers are numbers (`MemGb = 24`, not `'24'`). An unknown key is a warning, not an error (a guard against typos).
`Get-MachineProjectKey $m 'app' 'Key'` returns `Project.app.Key`.

### A call that sends no script

`rc: no script on stdin within 30 s`, or a machine reported unreachable with it: the ssh built into Windows (OpenSSH_for_Windows 9.5p2)
often stalls while it sends the script to a Windows worker. Set `SshPath` (or `MQ_SSH` for every machine) to Git for Windows' ssh,
`C:\Program Files\Git\usr\bin\ssh.exe`. It stalls far less, not never. It reads the same `~/.ssh/config` and key files, but cannot use
keys held only by the Windows `ssh-agent` service, which is why mq does not switch to it on its own. A scheduled task sees `MQ_SSH` only
when it is a user or system variable; `SshPath` needs nothing of the sort.

### State

| State | When |
|---|---|
| `enabled` | the default |
| `disabled` | `Enabled = $false` (needs a `DisabledReason`), until `DisabledUntil` (ISO 8601 with an offset, `'2030-01-31T14:00:00+01:00'` or `...Z`; `''` means until enabled) |
| `maintenance` | enabled, and the controller's clock is inside a `Maintenance` window. Not a disable: it only says the machine is expected to be busy |
| `invalid` | the file fails validation. The machine reads as disabled with `DisabledReason = 'invalid config: <why>'`; every other machine keeps working. A file written in the last 10 s that was not yet read invalid 5 s ago is *settling* (a writer may be half way through it): a job that only that machine can take waits for the next reading, it is not failed as "no machine can ever take it" |

A `DisabledUntil` in the past reads as enabled (`list` shows `enabled (disable expired)`); no daemon is needed. Disabled wins
over maintenance. Clock values are read once per command, so a test or a monitor can pass its own clock.

### Validation

Every load checks every machine file. A file that cannot be read or fails a rule makes only that machine `invalid`:

- the name rule above, and not the dispatcher's name; an ssh `Alias` is required, unique, made of letters, digits and `. _ @ -`,
  and does not start with `-`;
- `Os` is `windows` or `macos`; `Root` is absolute for that OS;
- numbers are positive (`KeepFreeGb`, `MinFreeGb` and `CacheGb` may be 0); `MaxJobs` 1 to 64. What a `KeepFreeGb` leaves of the machine's memory is judged against the project's ranking (`Jobs.Default.MemGb`, `Free.KeepFreeGb`), which the machine file alone does not know:
  `mq machine list` and `mq machine probe` print that note as a warning (the reserve the queue reads, and whether a default-size job fits), the file check says nothing about it. `list` judges the `MemGb` of the file only (`mq machine add` writes none); `probe` (without `--config-only`) also judges a machine whose file has no `MemGb` against the memory its agent reports (`mem_total_gb`). A ranking that cannot be read adds one warning (`ranking not read (...): the memory notes are skipped`);
- `Maintenance` entries have a valid `Day`, `Time` (`HH:mm`) and `Minutes`;
- `Enabled = $false` needs a `DisabledReason`; `DisabledUntil` parses with an offset.

Warnings (shown by `list` and `probe`, never fatal): an unknown key; `Transport = 'local'`; with a project ranking, a `Classes`
entry the ranking lacks (a typo like `Classes = @('tset')` would take the machine out of every class; `mq job -Status` and
`-Plan` name it too). The temp files a killed writer leaves (`*.psd1.<pid>.tmp`, `machines.json.<pid>.tmp`) are deleted once
they are over an hour old.

### A legacy single file

`MQ_MACHINES` may name one file `@{ Default = 'builder'; Machines = @{ builder = @{ ... } } }`. It is read, never written.
`Slots` is read as `MaxJobs`, and the old `Classes` list (it named steps the queue never read) is dropped, each with a
warning. Keys the machine format does not know stay available to code through `Extra`, and `Get-MachineProjectKey` falls back
to them for a legacy machine. `mq machine import <file>` splits the file into a folder ([machines.md](machines.md)).

## User config (`config.psd1`)

`Default` is the machine a command goes to when it names none. `Dispatcher` may set `Wrapper` and `Node` only: they name
programs installed on this controller. A wrong value is ignored with a warning; a file that cannot be read is ignored whole.

## Project config

Every key is optional; paths are absolute or relative to the config file. The repository's own `machine-queue.psd1` is an example (its tests go through its own queue).

### Default project config

`mq init` copies [`examples/default/`](../examples/default/) to `default/` in the machines folder and never overwrites a
file there. Then `mq job` works in any git repository. Its classes, and which commands get which, are written in those two
files; `-Class <name>` picks another. A repository with its own config never reads it.

Because one file serves many repositories:

- the project's name is the main worktree's folder name, so every worktree of a clone shares it (a `Name` in this file is
  ignored);
- what the queue learns ([needs.md](needs.md)) is kept per clone, so two repositories that both run `cargo test`, or
  that have the same folder name, never share a history;
- the package caches of a job on a worker are in the build root: `<root>/cache/npm`, `pip`, `go-build`, `go-mod`, `uv`
  and `bun` (the ranking's `Env`). A job on the controller uses the controller's own.

| Key | Meaning |
|---|---|
| `Name` | project name for the journal; default the top folder's name (in the default config: the repository's) |
| `Prefix` | text put in front of the names `mq` creates on a machine; default `mq` |
| `Ranking`, `Limits`, `Hooks` | paths of the class table, the limits and the hooks file |
| `Presets` | built-in presets by name (`lib/presets/<name>.ps1`) |
| `Classify` | ordered rules `@{ Match; Part = 'all'\|'head'; Position; Env; Class; Reason }`; each needs a `Class` and one of `Match`, `Position`, `Env` |
| `CargoClasses`, `Cargo` | settings of the `cargo` preset (kinds `build`, `release`, `test`, `portable`, `other`; `Cargo` has `Portable` and `Cross` = `@{ Tool; Target; Classes }`); an unknown key, or a `Cross` without `Tool` or `Target`, is a warning |
| `Toolchain` | the toolchain a worker must match. Unset: with the `cargo` preset the channel of `<top>/rust-toolchain.toml` (`channel = "..."` or `'...'`; `stable` when the file names none; a project with no such file compares nothing); without the preset not compared |
| `SyncDenyPath`, `SyncMaxMb` | paths never synced to a worker, and the size limit of a sync |
| `Dispatcher` | the controller as a machine: `Name` (default `desktop`), `Penalty` (60), `SplitWaitMinutes` (60), `OverflowWaitMinutes` (2) and `OverflowCpuPct` (60) (for an [`Overflow` entry](scheduler/placement.md#fallback-and-split-the-dispatcher-policy)), `Wrapper` (a program and its leading arguments that hold the controller's one slot; `{label}` in a word is replaced by `<prefix> job <class> <worktree>`), `Node` (the program that runs `lib/hidden-run.js`, default `node`), `Env` (variables set for a run on the dispatcher; an empty value removes the variable from that run), `Required` (no wrapper = a job that could run there is refused, exit 1). A data file holds literals only, so `%NAME%` in a `Wrapper` word or in `Node` is replaced by the environment variable (a variable that is not set stays as written: it is named in a warning, and a job the dispatcher could take is refused, exit 1, until it is set). `Env` names follow the machine rule (letters, digits, `_`; not `JOB_` or `MQ_`). The ranking file's old keys `DesktopPenalty` and `DesktopWaitMinutes` are still read for `Penalty` and `SplitWaitMinutes` when this section does not set them |
| `MachineDefaults` | keys every machine file gets when it does not set them, checked with the machine rules (a bad value is a warning naming `MachineDefaults`, and makes the machines that take it invalid with that name in the error). Never `Transport`, `Alias`, `Os`, `Root` or the state keys: a warning says they are ignored. The snapshot below is written without them |
| `NeedKey` | how the queue keys what it measures ([needs.md](needs.md)): `Wrappers` (file names of scripts that only run the rest of their line, such as `run-in-session.ps1`), and the samples kept: `Window` (10 per entry, at most 100: an entry is at most 16 KB, and 100 samples leave room for a key of about 3 KB; a larger value, valid before the cap, is a warning and 100 is used), `MaxAgeDays` (30, at most 3650), `MaxEntries` (1000, at most 100000) |

A key of the wrong type stops the command with a message that names it. An unknown key is a warning. Which of these keys a
command acts on grows with each release: this release reads and validates all of them.

**The ranking file is read leniently** (the project config above is strict). A number written as text that parses (`'30'`) is that number; other text (`'2m'`, `'6GB'`) gives the key's
default, and `mq job -Status` warns, naming the key, the value and the default. A boolean is `$true` or `$false`. The text `'true'` or `'false'` (any case) is understood as that boolean, with a warning that names the key and says to write
`$true` / `$false` without quotes; any other value (`'no'`, `'yes'`, `0`, `1`) is a warning and counts as false. This holds for every flag, `Jobs.Learn.Enabled`, `Live` and `ProbeTerms` included.
A section that is no table (`Free = 8`, `Jobs = 5`, `Limit = 3`), a `Free.KeepFreeGb` that is a number (it is a table by OS: `@{ macos = 2; windows = 6 }`), a `Jobs.Default` or `Jobs.Heavy` that is a number,
a `Jobs.Learn` that is not a table, and a `Needs` entry, a class or a class's machine entry that is no table (`Needs = @{ unit = 6 }`), are each a warning and are ignored (the defaults apply).
`Jobs = @{ Learn = $false }` does not turn the learning off (the warning says so): write `Learn = @{ Enabled = $false }`. An unknown key is a warning. None of these stops a command.
A free-space or memory floor out of range reads as its default, with a warning that names the bound: `Free.MinFreeGb` below 0 or over 1e9 (default 20), `Free.MinFreeMemGb` below 0 or over 1e6 (8),
`Free.KeepFreeGb.<os>` below 0 or over 1e6 (the OS default, macOS 2, Windows 6); `Free.OsUseGb` of 0 or less or over 1e3 (1); `Free.OsIdleGb.<os>` of 0 or less or over 1e3 (macOS 8, Windows 6), and a `Free.OsIdleGb` that is no table by OS (ignored); a memory need (`Jobs.Default.MemGb`, `Needs.<class>.MemGb`, a class entry's `MemGb`) of 0 or less or over 1e6 (`Jobs.Default.MemGb`, 6; a need reads its own default).
A `Free.KeepFreeGb` table that names one OS keeps the default of the other. A machine's own `MinFreeGb` below 0 makes that machine invalid (the machine check says so); over 1e9 it is ignored and the ranking's applies, with a warning.
A memory reserve over 6 that leaves a machine less than `Jobs.Default.MemGb` (a `Free.KeepFreeGb.<os>` or machine `KeepFreeGb` of 32 on a 32 GB machine: no job fits) is replaced by `Free.KeepFreeGb.<os>`, else the OS default (macOS 2, Windows 6), when that leaves a default-size job; otherwise, like a reserve that leaves enough and one of 6 or less, it stays as written (a 16 GB machine with `Jobs.Default.MemGb` 16 and `KeepFreeGb` 8 keeps 8 and is warned; a 16 GB Mac with 20 reads 2).
Where the reserve in use (whatever its origin: the file, the ranking or the OS default) still leaves the machine less than `Jobs.Default.MemGb` (an 8 GB Windows machine with the default 6: 2 GB), the warning says no default-size job fits there, and a job whose class needs more than the machine has room for
(memory less reserve) never goes to it: the machine is skipped like one that does not offer the class, and a job with no machine left exits 3 at once, naming each machine, its memory, its reserve, the need and the key it comes from (`Jobs.Default.MemGb`, `Needs.<class>.MemGb`, `Classes.<class>.<machine>.MemGb`), instead of waiting `Jobs.MaxWaitSeconds` for a "full" it could never leave. Only the class's table need, unclamped, refuses a machine, never what a command used before; an `Exclusive` class counts its `MemGb` (else `Jobs.Default.MemGb`) like any other (a `gate` with `MemGb 30` is refused on a 32 GB machine keeping 6 free), and once capable it starts on an empty machine with no memory floor.
`Free.OsUseGb` (default 1; above 0 and at most 1e3, else the default with a warning) is what the OS itself uses on an idle machine. The **room** of an empty machine is its memory less its reserve less `Free.OsUseGb`; a need (table or learned, any class) at or above it is cut to it and is `Whole`: it waits for an empty machine (none of our jobs, no orphan, no heavy run) and then runs, with no free-memory floor (a live machine never shows all its room free). A need that the machine could not hold even with none of our jobs (more than the probe's memory free, less the reserve, with our leases added back, live or closed after the probe started) is treated as `Whole` at the start as well, **when what is missing is what an idle OS uses** (not beside an orphan or a heavy run: their memory is counted by name, so there it is a `full`): it waits for the machine to empty (`waits for the machine to empty`, never `full`). `Free.OsIdleGb` is that: what an idle OS uses of the memory the probe shows, by OS (`@{ macos = 8; windows = 6 }`; each above 0 and at most 1e3, else the OS's default with a warning; a table that names one OS keeps the other's default; any other OS reads as windows). The need is `Whole` by the probe when the empty room (memory less reserve less `Free.OsUseGb`) less what the probe shows (its free memory less the reserve, our leases added back) is at most `Free.OsIdleGb.<os>` less `Free.OsUseGb`. A larger shortfall is memory used by a program mq did not start: the need is `full` (bounded by `Jobs.MaxWaitSeconds`, no hold), and on a machine none of our jobs run on the reason names the use and the key: `full: 3 GB free, needs 6 (7 GB in use, over Free.OsIdleGb.windows 6)`. `mq job -Status` and `mq machine probe` show the same figures for such a machine (`use 5 GB, idle OS 6 (Free.OsIdleGb.windows)`, a warning with `OVER` when it is more); raise `Free.OsIdleGb.<os>` for an OS that uses more when idle. A seen lease of ours with no `run=` line in the probe yet (it syncs, an old agent) may use more than it reserved: while one is there the shortfall is not called a load that is not ours, and the need waits for the machine to empty (and keeps its hold).
The **commit** (Windows: `CommitFreeGb`, the commit limit, RAM plus page file, less what is committed) is a hard limit, never an idle OS's use. The free commit is a snapshot: a **system-managed** page file (the Windows default) grows on demand, and a program holding commit, or a leftover run of ours, ends. So a shortfall of free commit is a **wait**, `full: 21 GB of commit free, needs 22`, bounded by `Jobs.MaxWaitSeconds`, and never a refusal. The probe reports `commit_limit_gb` (the commit limit) and `commit_growable` (1 when the page file is system managed or a setting's maximum is above what is allocated, 0 when it is fixed); a probe without the field (an older agent, a failed read) counts as growable. A commit limit that is 0, empty or below the machine's memory (a commit limit is never below the RAM) is unknown, and an unknown limit never refuses. Only a **fixed** page file refuses at once, measured from the limit and not from the free figure: a class whose table need (and below the empty room: a `Whole` or `Exclusive` need keeps starting on the empty machine with no floor) is above the commit limit less an idle OS's use (`Free.OsIdleGb.<os>`) less the reserve is refused like one the memory could never hold, `commit headroom 18 GB (fixed page file: commit limit 30 GB less an idle OS's 6 GB less the 6 GB kept free), class x needs 22 GB (...)`, and a job with no machine left exits 3 naming it. Enlarge the page file (System Properties, Performance, Advanced, Virtual memory) or lower the need. A `Free.OsUseGb` at or above memory less reserve leaves no room: every job takes the whole machine, and the ranking warning says so. A refusal that comes from an `os:<os>` entry of a class names `Classes.<class>.os:<os>.MemGb`.
`mq job -Status` names the machine, using its `MemGb` or the memory its cached probe found. A machine's `KeepFreeGb` over 1e6 reads as the default, with a warning.

### The automatic prune

`Jobs.Prune = @{ Auto = $true; EveryHours = 24 }` in the ranking file. Both keys are optional; the values shown are the defaults.

| Key | Meaning |
|---|---|
| `Auto` | `$false` turns the automatic prune off (`mq job -Prune -Apply` by hand still works). A flag: write `$true` / `$false`; `$null` counts as `$false` (a warning says so) |
| `EveryHours` | a worker is pruned when its last prune is older than this (a number, 1 or more; anything else is a warning and 24) |

The prune deletes folders, so a `Jobs.Prune` that is not understood never leaves it on: `Jobs.Prune = $true` is the defaults (on, every 24 h); any other value that is no table (`$false`, `'off'`, `0`, `5`)
turns it off, with the warning "the automatic prune is off (write `@{ Auto = $false }` to say so, or `@{ Auto = $true }`)". `Auto = $true` says "on" in the form that is read.

After an `mq job` that ran on a worker, the machine is pruned in the background when its last prune is older than `EveryHours`, or when its last probe shows free disk under `MinFreeGb` + 10 GB and its
last prune is older than 10 minutes. `MinFreeGb` is the one the queue admits by: the machine's own key, else `Free.MinFreeGb` of the ranking (default 20). A worker the queue refuses for its disk
(`disk: N GB free`) gets no job, so none ends there: a waiting `mq job` starts its prune on the same terms (the same lock and stamp; one start per 10 minutes per process and machine). The job is not delayed and its exit code is not changed: the prune is a separate process (a detached child with no window, started through
`lib/hidden-run.js`; a failure to start is one warning line). Per machine, in the jobs folder:

| File | Holds |
|---|---|
| `prune-<machine>-<key>.json` | the stamp **of one clone** on the machine, written whole when a prune ends: `Last` (UTC ticks of the last prune that ran to its end), `Tried` (UTC ticks of the last one that failed or was skipped, with no `Last` change), `At` (the same as text), `Ok`, `Result` (`3 folders, 1.2 GB freed`, or why it failed), `FreedMb` (what the last prune that ran to its end freed). `<key>` is the first 8 hex of the SHA-1 of the clone's normalised git dir (the worktree's path when git cannot say): the agent prunes one repository's and one clone's folders, and the jobs folder is shared by every project of this controller, so one project's prune never makes another's "not due". The stamp of a clone that was moved or deleted is removed by the next `mq job -Prune` once it is older than 30 days or twice `EveryHours`, whichever is longer (at most 10 years): a clone that is in use is pruned about every `EveryHours`, so its stamp is younger; a stamp that went early would make its next job prune at once |
| `prune-<machine>.lock` | held open by the running prune of the machine (its pid and start inside); a second trigger while it runs does nothing (one that meets the instant a due-check looks at the file waits it out, 2 s), a dead owner's lock is taken over |
| `prune-<machine>.out.log` | what the child printed (the listing of `-Prune`); restarted when it passes 2 MB |
| `prune.log` | one line per automatic prune of any machine, appended (cut to the newest 200 only past 400 lines); every writer holds `prune.log.lock` (2 s) around the append and the cut, so no line is lost |

A prune that fails, is cut by the cap or is skipped (the machine is not available) keeps the clone's `Last` and sets `Tried`: it is tried again after an hour, not after `EveryHours`, and the disk trigger waits 10 minutes
after a try as after a prune; after a prune that freed under 1 GB (`FreedMb`) it waits an hour, so a disk that stays low does not repeat a useless prune every 10 minutes. A child that finds, once it holds the lock, a stamp newer than its own start (another child pruned the machine meanwhile) logs "pruned meanwhile" and does nothing. The child ends the real prune (`mq job -Prune -Apply -Machine <m>`) and its whole process tree after 30 minutes; the agent's `prune` call inside it has a timeout 60 s shorter (29 minutes), so the call ends before the cap does and the stamp never says "ended after the cap" while the agent runs on. The child starts in the jobs folder, not in the job's worktree (it and its children run for up to 30 minutes, and a worktree that is a process's working folder cannot be removed on Windows): the trigger names the clone to it in `MQ_PRUNE_TOP` (the clone's main worktree; the same keep list and the same stamp key as any worktree of the clone) and gives it the `Prefix` of the job that started it in `MQ_PRUNE_PREFIX` (the child reads the config of the main worktree, whose `Prefix` can differ on another branch: every folder would read as foreign and the disk trigger would repeat a useless prune). The child and the real prune it starts (which inherits the jobs folder as its process folder and the same two variables) both move to that clone for their git calls; the clone is never the process folder of either. `-Auto` is the child's own switch (`mq job -Prune -Apply -Auto -Machine <m>`): it runs
only with `-Prune`, `-Apply` and `MQ_PRUNE_CHILD=1` in the environment, which the trigger sets for the child; otherwise it is refused (exit 2). The child starts with `CREATE_BREAKAWAY_FROM_JOB`: it does not end with the job
of whatever started it; a job that forbids breakaway gets one warning line and the child then lives as long as that job. `mq job -Status` shows each worker's last prune and result for this clone, and whether one runs now.
`-Apply` also runs `git gc --auto` in the worker's `repo.git` ([calls.md](transport/calls.md#the-agent)). The stamp is in the jobs folder, not in `queue\`: every `*.json` there is read as a ticket.

## The snapshot

Every `mq` command that loads the machines writes `<jobs dir>/machines.json` when its content changed (a temp file, then a
rename; a failure is a warning). The monitor reads it.

```json
{ "schema": "mq-machines/1", "at": 1797242400000,
  "machines": [ { "name": "mini", "os": "macos", "transport": "ssh", "enabled": false,
                  "disabledUntil": "2030-01-31T14:00:00+01:00", "reason": "moved to another desk",
                  "maintenance": [ { "day": "Mon", "time": "05:00", "minutes": 90, "reason": "weekly restart" } ],
                  "invalid": null } ] }
```

- No address, alias or root is in it.
- `enabled` is false for a disabled or an invalid machine and true for one in maintenance. A disable that had expired when the
  file was written reads as enabled; a `disabledUntil` still in the future is written as is, and the reader compares it with
  its own clock.
- `invalid` holds the validation errors (the `reason` then starts with `invalid config:`).
- `at` is the time of the write in epoch milliseconds. A reload with the same content does not rewrite the file.

## Commands

| Command | State |
|---|---|
| `mq machine list [--json]` | one line per machine: name (`*` marks the default), transport and alias, OS, capacity, classes, the last cached probe and its age, state. `--json` prints one JSON document, warnings included |
| `mq machine probe [<name>...] [--json] [--config-only]` | checks the config of each machine, then calls it (works on disabled machines); exit 1 when one is invalid, a check fails or a name is unknown |
| `mq machine add`, `disable`, `enable`, `remove`, `import` | change the machines folder without a code change: [machines.md](machines.md). A legacy single file is read only: they refuse it and name `mq machine import` |
| `mq init` | writes the [default project config](#default-project-config); files that exist are kept |
| `mq desktop on\|off\|status` | while on, `mq job` in this repository runs on this controller: e.g. `mq desktop on`. Per user and clone (`mq.desktop` in its git config), so every worktree shares it and it is never committed; `-Machine <worker>` is refused unless `--force` |
| `mq job [switches] -- <command>` | `Invoke-JobMain` in `lib/job-main.ps1`: run a command on a free machine; also `-Plan`, `-Status`, `-Prune`, `-History`, `-SelfTest` ([scheduler.md](scheduler.md)) |
| `mq remote [switches] -- <command>` | `Invoke-RemoteMain` in `lib/remote-main.ps1`: run or follow a command on one machine ([transport/mq-remote.md](transport/mq-remote.md)) |

Exit codes: 0 done, 1 bad use or failed validation, or a failure message of `mq`. `mq job` and `mq remote` add 124 (the time limit ran out or the command was hung), 130 (stopped by hand), 3 (infrastructure)
and pass the command's own exit code through.

### A machine a command is pinned to

`mq job -Machine x` and `mq remote -Machine x` (and `mq remote` with no `-Machine`, which goes to the config's `Default`) only run on a machine that may take jobs:

| The machine is | A run is | `--force` |
|---|---|---|
| enabled, or in a maintenance window | accepted | none needed |
| **disabled** | **refused, exit 1**, with the reason and the end of the disable: `machine 'mini' is disabled: moved to another desk (until 2030-01-31 14:00 +01:00); --force runs it there anyway` (`until it is enabled` when the disable has no end) | runs it there, with a warning line `warning: machine 'mini' is disabled: ...; running there because of --force` |
| **invalid** (its file fails validation) | **refused, exit 1**: `machine 'broken' is invalid: <errors>` | does not override it |

`mq job -Plan`, `-Status`, `-History`, and `mq remote -Probe`, `-Attach`, `-Stop` and `-DryRun` start nothing and are never refused: they work on a disabled machine. A job with no `-Machine` never
goes to a disabled machine at all (it is absent for placement, [scheduler.md](scheduler.md)).

## Environment variables

| Variable | Meaning |
|---|---|
| `MQ_MACHINES` | machines folder or legacy file |
| `MQ_SSH` | full path of the ssh program for every machine; wins over a machine's `SshPath` |
| `MQ_PROJECT_CONFIG` | project config file |
| `MQ_JOBS_DIR` | jobs dir |
| `MQ_CLI` | the command a project's wrapper offers in place of `mq job` (for example `scripts\job.ps1`); only the `-SelfTest` refusal text uses it |
| `MQ_BLOCKED_SECONDS` (`MQ_UNREACHABLE_SECONDS`), `MQ_MAX_WAIT_SECONDS`, `MQ_PUSH_LIMIT_SECONDS`, `MQ_FALLBACK_SECONDS`, `MQ_HOLD_SECONDS`, `MQ_SHORT_SECONDS`, `MQ_SPLIT_WAIT_MINUTES` | queue timings and bounds (seconds; the split wait in minutes): [scheduler.md](scheduler/placement.md#nothing-waits-for-ever) |
| `MQ_ADMIT_DELAY_MS`, `MQ_REMOTE_RUN` | a test hook of the admission lock; the run id the runners set (`mq job -SelfTest` is allowed on a worker because of it) |
| `MQ_JOURNAL_DIR`, `MQ_JOURNAL_SWEEP_SECONDS` | the job journal's folder and the age at which a dead dispatcher's entry is swept ([journal.md](journal.md)) |
| `MQ_JOB_START_DELAY_MS`, `MQ_SELFTEST_THROW` | test hooks of `mq job`: hold a dispatcher run before its exit code is read; make the self test throw |
| `MQ_LIMITS` | the limits file, when no project config names one |
| `MQ_REMOTE_POLL_LIMIT`, `MQ_REMOTE_SLOT_LIMIT`, `MQ_REMOTE_STALE_SECONDS`, `MQ_REMOTE_SYNC_LIMIT`, `MQ_REMOTE_TEST_<NAME>` | transport waits and test hooks ([transport/mq-remote.md](transport/mq-remote.md#environment)) |
| `MQ_TEST_ROOT` | base folder of the local-transport test's per-run folders |
| `MQ_TEST_NET_DOWN_ACTIONS`, `MQ_TEST_THROW_AFTER_LEASE` | test hooks of `mq remote`, never set in production: the named agent actions (`start`, `stop`, or `start@<machine>`, comma apart) answer 255 without reaching the worker; a direct run throws right after it took its lease (what a Ctrl+C does) |
| `MQ_PROJECT`, `MQ_DISPATCHER`, `MQ_JOURNALING_SCRIPTS` | read by `lib/hidden-run.js`: project name, the dispatcher's name, extra wrapper script names |

Platforms in this version: a Windows controller (Windows PowerShell 5.1 or PowerShell 7, git). Workers: Windows and macOS.
Linux workers and a macOS controller are not supported.
