# Cleaning workers, installing tools for a while, copying files back

`mq clean`, `mq tool` and `mq get`. Code: `lib/clean.ps1`, `lib/tools.ps1`, `lib/get.ps1` (controller) and `remote/clean.*`, `remote/get.*` (worker).

## `mq clean`

```
mq clean [-Machine a,b] [-Apply]          # one table per machine; without -Apply nothing is deleted
mq clean schedule [-EveryHours 6]         # a scheduled task that runs `mq clean -Apply`
mq clean unschedule
mq clean -Status                          # last run, what it freed, free disk, warnings
```

It works on every project and prefix in the machine's build root (`Root`). The [automatic prune](config.md#the-automatic-prune) judges only the folders of the
clone that ran a job, and counts the disk budget per clone; `mq clean` judges all of them, and its budget is one total.

| Under `Root` | Goes when |
|---|---|
| `wt/<folder>` with an owner marker | this controller's only ([below](#one-build-root-several-controllers)): the worktree named in the marker is gone; or it was not used for `KeepDays`; or the marked folders together are over `BudgetGb` (least recently used first) |
| `wt/.trash-*` | always: what an interrupted delete left |
| `tmp/*` | older than 1 day |
| `run/*` | older than 14 days |
| `cache/{npm,pip,go-build,go-mod,uv,bun}` | the six together are over `CacheGb`: whole cache folders, least recently used first |
| a tool `mq tool add` installed | not used for 7 days |

`KeepDays` (7), `CacheGb` (10) and `BudgetGb` (120) are [machine keys](config.md#machine-files). Last use of a worktree folder is the
write time of its git index, as for the prune. Ages are by the worker's own clock; when it is more than a day off the controller's, nothing goes because of its
age.

**"Gone" is strict.** Only a path that the file system says is not there counts. A drive that is not plugged in, a share that does not answer, a junction
whose target is missing, or no access is `unknown`: such a folder goes only by age or budget.

**Never touched:** a folder without a valid owner marker (listed as `foreign`: no marker, a relative path, or a marker naming another folder), a folder a run
or a lease holds, a junction or symlink and what is behind it, anything outside `Root`, and any machine that is disabled or unreachable (it is named with the
reason). A cache or a tool is removed only while no job runs on the machine. A `Root` that is empty, a drive or share root, a home folder or above one, or a
system folder is refused. Every rule that protects a folder is checked again on the worker at the moment of the delete: a run that started since the scan
keeps its folder (`[locked]`, `[changed]`, `[busy]`).

The worker runs it at low priority (Windows: below normal; macOS: `nice` and background I/O). No new delete starts after 25 minutes: the next run takes the
rest (`[later]`). A folder is renamed to `.trash-*` before it is deleted, so it is never left half there; a folder with an open file stays whole (`[failed]`).

### One build root, several controllers

A marker names the controller that ran the folder's last job (its computer name). `mq clean` deletes a worktree folder only when the marker
names this controller. Another controller's folder is kept and listed as `belongs to controller <name>`; it still counts towards `BudgetGb`, so
this controller's folders make room for it. A marker without a name (written by an older `mq`) is judged as this controller's, unless another
controller's marker is in the same build root: then it is kept until a job runs in that folder again. The dry run says how many there are.
A second controller that has only unnamed markers cannot be seen: update both before you rely on this. After a controller is renamed, its old
folders count as another controller's; delete them by hand.

The [automatic prune](config.md#the-automatic-prune) (and `mq job -Prune`) reads the name the same way: another controller's folder, and an unnamed one while another
controller's marker is in the build root, is `foreign` to it and is never deleted. It does not count such a folder towards `BudgetGb`, which `mq clean` does. The
prune of a controller on an older `mq` sends no name and judges none: update both.

Scratch, run folders, caches and tools have no marker and go by their own rules whoever made them.

### The schedule

`mq clean schedule` makes a per-user Windows scheduled task (`machine-queue clean`) from the folder `mq` runs from, without a console window
(`conhost --headless`). It runs when you are logged on, catches up after a missed run, also runs on battery, never twice at once, and takes
`MQ_MACHINES` and `MQ_JOBS_DIR` of the shell that made it. Run `schedule` again after you move the checkout.

Each `-Apply` writes one line per machine to `clean.log` in the jobs folder (cut like `prune.log`) and a stamp `clean-<machine>.json`. `-Status` warns when a
machine was not cleaned for 3 days or has less free disk than its `MinFreeGb`; once a machine has a stamp, `mq job` ends with the same warning in one line.

## Tools

```
mq tool add builder winget Vendor.App     # brew (macOS), winget (Windows), cargo, npm (both)
mq tool list [-Machine a,b]
mq tool remove builder winget Vendor.App
```

`add` installs without prompts and without `sudo`, and records the tool in `<Root>/tools` on the machine. A tool that was there before is not recorded and is
never removed. A recorded tool expires 7 days after its last use: `add` again renews it, and so does a job whose command starts with a program the install
brought. `mq clean -Apply` removes expired tools with the same package manager. Of what Homebrew installed with a tool, only what mq recorded and
`brew autoremove --dry-run` now calls unneeded is removed. `winget`, `cargo` and `npm` handle their own dependencies.

The name is checked (letters, digits and `. _ + @ -`, or `@scope/name` for npm; never a leading `-`) and passed as one argument.

## Getting built files back

```
mq get target/release/app.exe C:\out                 # from this worktree's last finished run, on whichever machine
mq get dist C:\out -Machine builder -Run <run id>
```

The path is relative to the project's top: no absolute path, no `..`, and no link that leaves the build folder. The file or folder arrives under a temporary
name in the local folder and is renamed when size and SHA-256 of every file match. A folder that is there already is not overwritten; a file is replaced.
Links to folders inside the build folder are named and not followed. A later run in the same build folder can have changed the files (you are warned); a
folder that was cleaned is an error. It travels in the same calls as everything else, 8 MB at a time: it is meant for build results, not for gigabytes.

## The automatic prune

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
