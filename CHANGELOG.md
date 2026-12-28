# Changelog

**PROTOCOL** marks a change to the agent or runner protocol (the run folder files, the poll line, the bootstrap text).
Old and new controllers share workers during an update, so such a change is written to work both ways.

## Unreleased

### Fixed

- **PROTOCOL: Git LFS files reach the worker.** The objects a job needs are sent before it starts, only those the worker
  lacks. An object that was never pulled refuses the job at once (`git lfs pull`), instead of a failed checkout retried
  three times. The job file has one new optional field (`lfs`, `JOB_LFS`). The automatic prune drops objects no job asked
  for in 14 days.
- Scripts started through `env NAME=value ...` or `nice` no longer share one learned memory figure: each has the history
  of the program it starts, so a light script does not wait for the room of the heaviest one.

### Changed

- Memory nobody uses no longer refuses jobs: the jobs that share a machine may reserve more than it has (`Jobs.MemOvercommit`, 1.5 in the default ranking, off without it), while a new job still has to fit
  what is really free. A command with an `ok` run is no longer sized by its failed or time-limited runs. An installed copy (`~/.machine-queue/default`) keeps its values: add the key by hand.
- The default ranking lets the jobs of a machine reserve 1.5 times its threads (`Jobs.ThreadOvercommit`), and prefers a
  macOS worker for the `script` class. An installed copy (`~/.machine-queue/default`) keeps its values: edit it by hand.
- A command that only starts on Windows (`powershell`, `cmd`, a `.exe`, `.cmd`, `.bat` or `.ps1` file) no longer goes to a
  macOS worker while another machine of its class can take it.

## 0.2.0 (2026-12-24)

Changes from 0.1.0, as a user of 0.1.0 meets them.

### Added

- `mq clean` deletes old worktree folders, scratch, run folders, package caches and installed tools on every worker, for
  every project. It is a dry run unless `-Apply`. `mq clean schedule` makes a scheduled task, `mq clean -Status` shows
  the state, and `mq job` prints a one-line warning after a job.
- `mq tool add|list|remove` installs a tool on a worker for 7 days after its last use.
- `mq get` copies built files out of the last run's folder back to your machine, checked by size and SHA-256.
- `mq desktop on|off|status` makes `mq job` run on the controller in one repository (per user and clone).
- `mq init` writes a default project config for a repository that has none. `mq job` then works in any git repository.
- `Overflow = $true` in a class entry: the controller takes a job when no worker can take it within 2 minutes and the
  controller has room (CPU under 60 %, free memory for the class).
- `mq job -Status` shows the controller's CPU and free memory, and the GPU load of each machine.
- Machine key `SshPath` and variable `MQ_SSH` name another ssh program (Git for Windows' `ssh.exe` stalls less than the
  one built into Windows).
- Ranking key `Env`: variables for every job on a worker. On a macOS worker whose `Root` starts with `~/`, a value that starts with `{root}` is under the home folder; a value written with `~/` is passed as written.
- Project key `NeedKey.Scope`: keeps the learned needs of projects that run the same command apart.
- For contributors: a GitHub Actions workflow runs the test suites, the leak check and `node --test` on every push and
  pull request.

### Changed

- **PROTOCOL: the automatic prune and `mq clean` judge only their own controller's worktree folders.** A worker shared
  by two controllers no longer loses the other controller's folders. The controller (`<computer>/<user>`) travels in the
  job file (`JOB_CONTROLLER`) and in the owner marker. A folder that 0.1.0 marked has no name: it goes only when unused
  for `KeepDays`, and no longer because its worktree is gone or the disk budget is full.
- The disk budget (`BudgetGb`) counts only this controller's marked folders.
- A ticket carries its class definition. Several projects on one jobs folder each judge a job by their own ranking.
- A short job (median under `Jobs.ShortJobSeconds`, 120 s) now goes ahead of a held plain job too, within
  `Jobs.JumpBudgetSeconds` (300 s). Exclusive classes and jobs that match a limit rule never jump.
- The wait estimate for a split reads the time of a command's kind (a `-Full` gate, a limit rule in `Limits`), not only
  its class.
- `mq job` in a repository with no ranking now says to run `mq init`.
- `mq job -Seed` is still refused (exit 2): learned sizes come from real runs only.

### Fixed

- Leftover processes of an earlier run are found and ended more reliably on a Windows worker, and a sync that fails
  leaves a folder the prune knows.
- `mq machine add` and `probe` said git was missing when the call for it had failed.
- A leftover `index.lock` blocked a worktree while other projects used git on the worker. Windows and macOS workers
  now remove a stale one, by the same rule.
- A line on stderr from a native program ended what was under way (Windows PowerShell 5.1 with `ErrorActionPreference`
  `Stop`): a hung git was not killed, dead runs' refs were not deleted, and `mq clean` stopped at a trash folder with an
  open file. `mq get` outside a git worktree says so instead of printing git's error.
- Several projects on one jobs folder placed and held each other's jobs by the wrong ranking.
- The split's wait estimate ignored how long a gate runs, so a gate looked short.
- A UTF-8 console code page put a byte order mark in front of every call, and every call exited 1. A console that cannot
  drop the mark now refuses the call with exit 255 and the reason.
- Two hand stops of one run could close it with exit 3 instead of 130.
- `mq clean`: a read-only folder left in the trash is finished; `-Status` after a skipped machine is right.
- A macOS worker that builds Rust for Windows needs `cargo-xwin` and the Windows target ([setup](docs/setup.md)).

### What to do when you update

- Update every controller that shares a worker. Until then an old controller still judges folders by the old rule.
- Worktree folders from 0.1.0 whose worktree you deleted stay until `KeepDays` have passed.
  Workers need nothing installed: the agent scripts are sent with each call.
- Optional: `mq init` for each repository that has no `machine-queue.psd1`.
- Optional: `SshPath` (or `MQ_SSH`) when the Windows ssh stalls on a call that sends a script.
- Projects that use the default config get `Overflow` on the classes that name it. Your own ranking is unchanged until you add it.

## 0.1.0 (2026-12-17)

First release.

- Machines are configuration: one file per worker, `mq machine list|probe|add|disable|enable|remove|import`.
- `mq job -- <command>` runs a command on a free worker, streams its log back and returns its exit code.
- `mq job -Plan`, `-Status`, `-Prune`, `-History`, `-History -Needs` and `-SelfTest`.
- `mq remote` runs or follows one command on one worker: `-Probe`, `-Attach`, `-Stop`, `-DryRun`.
- Workers are Windows or macOS. No daemon runs on a worker: the controller sends a small script with each ssh call.
- The working tree (committed and uncommitted files) is sent to the worker through git refs of the run.
- Classes and a ranking per project; the `cargo` preset; project hooks; a limits file with per-class time limits.
- Memory and disk admission: a job waits or moves when a worker is full, and a job that no worker can ever take fails
  with exit 3 at once.
- Learned sizes: a command's measured memory and threads, kept per repository, reserve what the next run needs.
- Exclusive jobs (timing runs) hold a machine until it is quiet, with a duty cycle so the queue cannot idle a machine.
- Fallback and split: the controller runs a job when its workers are unreachable or full for long enough.
- The toolchain rule reads `rust-toolchain.toml`; a worker without that toolchain is skipped.
- The workers' disks are pruned in the background after a job, once a day or when they run low.
- The job journal (`job-journal/1`) records every job; `mq job -History` counts it.
- Exit codes: 0 done, the command's own code, 1 refused or bad use, 3 infrastructure, 124 time limit or hang, 130 stopped by hand.
