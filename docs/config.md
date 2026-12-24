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
| `KeepFreeGb` | memory left for the OS and you, 0 or more. Default by OS: `Free.KeepFreeGb` (macOS 2, Windows 6). A reserve of 6 or less stays as written. A larger one that leaves the machine less than `Jobs.Default.MemGb` (6) of its memory is replaced, with a warning (rules under [Project config](#project-config)). The room and the placement rules are in [fit.md](scheduler/fit.md) |
| `BudgetGb`, `MinFreeGb` | disk budget of the build root (default 120 GB: this controller's worktree folders over it are deleted, least recently used first, by the [automatic prune](#the-automatic-prune)), and the free disk below which the machine takes no job (default `Free.MinFreeGb` of the ranking, 20) |
| `KeepDays`, `CacheGb` | [`mq clean`](clean.md#mq-clean): a worktree folder not used for this many days goes (default 7, above 0), and the package caches under `Root`/`cache` are kept under this size (default 10 GB, 0 or more). `mq clean` also reads `BudgetGb`, and takes all three from the machine files only, not from `MachineDefaults` |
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
| `NeedKey` | how the queue keys what it measures ([needs.md](needs.md)): `Wrappers` (file names of scripts that only run the rest of their line, such as `run-in-session.ps1`), and the samples kept: `Window` (10 per entry, at most 100: an entry is at most 16 KB, and 100 samples leave room for a key of about 3 KB; a larger value, valid before the cap, is a warning and 100 is used), `MaxAgeDays` (30, at most 3650), `MaxEntries` (1000, at most 100000); `Scope` (text, unset: projects that run the same command share its history; the [default project config](#default-project-config) sets one per repository) |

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
`Free.OsUseGb` (default 1) is what an idle OS uses. The memory rules (the room of an empty machine, `Whole` needs, when a shortfall waits and when it refuses) are in [fit.md](scheduler/fit.md#is-a-machine-free-and-does-the-job-fit). `Free.OsIdleGb` (macOS 8, Windows 6) is the most an idle OS uses of the memory the probe shows.
The **commit** (Windows: `commit_limit_gb`, `commit_growable` from the probe) is a hard limit, not an idle OS's use. A commit limit that is 0, empty or below the machine's memory is unknown, and an unknown limit never refuses. Only a **fixed** page file (`commit_growable` 0) refuses at once; a shortfall with a system-managed one is a wait, bounded by `Jobs.MaxWaitSeconds` (see [fit.md](scheduler/fit.md#is-a-machine-free-and-does-the-job-fit)).
`mq job -Status` names the machine, using its `MemGb` or the memory its cached probe found. A machine's `KeepFreeGb` over 1e6 reads as the default, with a warning.

### The automatic prune

`Jobs.Prune = @{ Auto = $true; EveryHours = 24 }` in the ranking file. Both keys are optional; the values shown are the defaults.

| Key | Meaning |
|---|---|
| `Auto` | `$false` turns the automatic prune off (`mq job -Prune -Apply` by hand still works). A flag: write `$true` / `$false`; `$null` counts as `$false` (a warning says so) |
| `EveryHours` | a worker is pruned when its last prune is older than this (a number, 1 or more; anything else is a warning and 24) |

The prune deletes folders, so a `Jobs.Prune` that is not understood never leaves it on: `Jobs.Prune = $true` is the defaults (on, every 24 h); any other value that is no table (`$false`, `'off'`, `0`, `5`)
turns it off, with the warning "the automatic prune is off (write `@{ Auto = $false }` to say so, or `@{ Auto = $true }`)". `Auto = $true` says "on" in the form that is read.

The stamp files, what starts a prune and the order of the prunes: [clean.md](clean.md#the-automatic-prune).

The monitor's file `machines.json` (the snapshot) is described in [machines.md](machines.md#the-snapshot).

## Commands

| Command | State |
|---|---|
| `mq machine list [--json]` | one line per machine: name (`*` marks the default), transport and alias, OS, capacity, classes, the last cached probe and its age, state. `--json` prints one JSON document, warnings included |
| `mq machine probe [<name>...] [--json] [--config-only]` | checks the config of each machine, then calls it (works on disabled machines); exit 1 when one is invalid, a check fails or a name is unknown |
| `mq machine add`, `disable`, `enable`, `remove`, `import` | change the machines folder without a code change: [machines.md](machines.md). A legacy single file is read only: they refuse it and name `mq machine import` |
| `mq init` | writes the [default project config](#default-project-config); files that exist are kept |
| `mq desktop on\|off\|status` | while on, `mq job` in this repository runs on this controller: e.g. `mq desktop on`. Per user and clone (`mq.desktop` in its git config), so every worktree shares it and it is never committed; `-Machine <worker>` is refused unless `--force`. A job whose class the controller cannot run (macOS only) still goes to a worker |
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
