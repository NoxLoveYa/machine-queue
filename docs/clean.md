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

`KeepDays` (7), `CacheGb` (10) and `BudgetGb` (120) are [machine keys](config.md#one-file-per-machine-machinesnamepsd1). Last use of a worktree folder is the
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
