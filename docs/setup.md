# Setting up a controller and workers

What to install on the controller and on each worker, and how to check it. Names are invented: workers `builder`
(Windows) and `mini` (macOS), user `alice`, build roots `C:\mq` and `~/mq`. The commands of the quick start are in the
[README](../README.md#quick-start); what a call to a worker does is in [transport.md](transport.md) (the index of the transport docs).

## The controller

- Windows with Windows PowerShell 5.1 or PowerShell 7, git, the OpenSSH client (`ssh`, on by default in current Windows)
  and Node 22 (the job wrapper `lib/hidden-run.js` and the leak check).
- Add the library to your project as a submodule (`tools/machine-queue`) or clone it anywhere. `bin\mq.cmd` starts
  `bin\mq.ps1` in a process of its own with `-ExecutionPolicy Bypass`: call `tools\machine-queue\bin\mq.cmd ...`, or put `bin` on
  `PATH` and call `mq.cmd` (type `mq` in `cmd.exe`). In PowerShell `mq` alone resolves to `mq.ps1`, which Windows PowerShell 5.1's
  default policy (Restricted) refuses to run. `mq.ps1` called from a PowerShell session starts its own process too, so a
  `Set-Location` or an environment variable of a command never stays in your shell. From a session it also keeps the
   arguments as typed (`-Machine a,b` stays `a,b`, a bare `--` stays; PowerShell drops only the first bare `--` of a call, a later one
   (`mq job -- cargo test -- --nocapture`) reaches mq as it is). An array in a variable (`mq job -- cargo build $x`) is its items,
   one argument each; an empty array is none; only a comma list written on the line is joined with `,`. **A wrapper function that
   forwards its arguments (`function mq { & mq.ps1 @args }`) loses a bare `--`: PowerShell removes it again when it splats the
   array, and the line of the call (`& mq.ps1 @args`) shows nothing of it, so mq cannot tell. Write the wrapper as
   `function mq { & mq.cmd @args }` (a process keeps every argument), or call `mq.cmd` directly.** A call is refused, on stderr and with exit 1, with a hint to use
   `mq.cmd` when it has a `--` and a splatted variable (`mq job @args -- cargo test`: any number of arguments stands in front of the
   `--`), when an argument is an expression that is more than one argument, or when it cannot be told from another call on the same
   line. A call through a variable or an alias is found by its column on the line, so another call of `mq.ps1` with a `--` there
   does not matter.
- Nothing is installed or run in the background. Per-user config goes in `~/.machine-queue/`, the queue's state in the temp
  folder ([config.md](config.md#where-the-files-live)).

## Key login, on the controller

Every call is `ssh` with `BatchMode=yes`: it never asks for a password or a passphrase.

1. Make a key: `ssh-keygen -t ed25519 -f ~/.ssh/builder_key`. Use a key with no passphrase, or load it into a running
   ssh-agent, so no prompt is needed.
2. Append the public key to the worker's authorized keys (below).
3. Add one `Host` block per worker to `~/.ssh/config` (`%USERPROFILE%\.ssh\config`). Start from
   [`examples/ssh-config.example`](../examples/ssh-config.example):

   ```
   Host builder
       HostName <builder address>
       User alice
       IdentityFile ~/.ssh/builder_key
       IdentitiesOnly yes
       ServerAliveInterval 10
       ServerAliveCountMax 3
       ConnectTimeout 5
   ```

   The `Host` name is the machine file's `Alias`. Address, user and key stay here and never go into a `.psd1` file.
4. Check: `ssh -G builder` prints the settings ssh resolves; `ssh -n -o ConnectTimeout=8 builder hostname` prints the
   worker's name with no prompt.

## A Windows worker

1. **OpenSSH server.** In an administrator PowerShell:

   ```powershell
   Add-WindowsCapability -Online -Name (Get-WindowsCapability -Online -Name 'OpenSSH.Server*').Name
   Set-Service sshd -StartupType Automatic
   Start-Service sshd
   ```

2. **The public key.** For a standard user, append it to `%USERPROFILE%\.ssh\authorized_keys`. For a member of the
   Administrators group, OpenSSH reads `C:\ProgramData\ssh\administrators_authorized_keys` instead, and that file must
   be writable by Administrators and SYSTEM only.
3. **git.** Install Git for Windows; `git --version` must work in an ssh session.
4. **PowerShell 5.1.** The one Windows ships. The agent runs through
   `powershell -NoProfile -NonInteractive -EncodedCommand`.
5. **sshd limits.** Dead sessions pile up without them: add three lines to `C:\ProgramData\ssh\sshd_config`
   ([examples/sshd-windows.md](../examples/sshd-windows.md)).
6. **Tools on PATH.** A tool installed under the user profile is not on the PATH an ssh session gets. Name its folder
   in the machine file: `PathAppend = @('%USERPROFILE%\.cargo\bin')`.
7. **Window tests** (a class with `Interactive = $true`) need that user logged on to the desktop.

## A macOS worker

1. **Remote Login.** System Settings, General, Sharing, Remote Login on, for the build user.
2. **The public key.** Append it to `~/.ssh/authorized_keys` on the Mac (`chmod 700 ~/.ssh`, `chmod 600
   ~/.ssh/authorized_keys`).
3. **git.** `xcode-select --install` or a git from a package manager; `git --version` must work in an ssh session.
4. **sshd limits.** Copy [`examples/sshd-worker.conf`](../examples/sshd-worker.conf) to
   `/etc/ssh/sshd_config.d/200-machine-queue.conf`, then `sudo sshd -t`. No restart is needed.
5. **Tools on PATH.** An ssh session reads no interactive shell profile. Name the folders in the machine file:
   `PathAppend = @('/opt/tools/bin')`.
6. **Sleep.** The runner starts under `caffeinate -i`. A Mac that sleeps between jobs still has to wake for an ssh
   connection (Settings, Energy: wake for network access).
7. **Rust builds for Windows.** The default project config sends a `cargo build` to a macOS worker as a Windows build,
   and nothing checks the worker for it first: `cargo install cargo-xwin` and
   `rustup target add x86_64-pc-windows-msvc` (once per toolchain a project pins without listing the target).

## Register the workers

Per machine, one file in `~/.machine-queue/machines/`. The name is the file name; `--ssh` is the `Host` alias:

```powershell
tools\machine-queue\bin\mq.cmd machine add builder --ssh builder --os windows --root C:\mq
tools\machine-queue\bin\mq.cmd machine add mini --ssh mini --os macos --root ~/mq
tools\machine-queue\bin\mq.cmd machine list
```

(With `bin` on `PATH` these are `mq.cmd machine add ...`; the other pages write `mq ...` for the same command.)

By hand: copy [`examples/machines/builder.psd1`](../examples/machines/builder.psd1) or
[`mini.psd1`](../examples/machines/mini.psd1) to the machines folder and edit it. Every key is in
[config.md](config.md#machine-files). `--root` is the build root: the user must be able to create it, and it holds the
bare `repo.git`, one folder per worktree, run folders and state. Give it enough disk (`BudgetGb`, `MinFreeGb`).

**Disk.** Nobody has to run `mq job -Prune` by hand: after a job that ran on a worker, the queue prunes that worker in the background when its last prune is a day old, or when its free disk is
within 10 GB of `MinFreeGb` (the machine file's key, else `Free.MinFreeGb` of the ranking, default 20 GB; below it the machine takes no job, and a job that waits for it starts its prune). The prune deletes the worktree folders whose worktree is gone, then the least recently used ones past `BudgetGb`
(default 120 GB), the refs of dead runs, and runs `git gc --auto` in `repo.git`. A folder a run holds or a lease names is never touched. Set `Jobs.Prune` in the ranking to change the interval or turn it off
([config.md](config.md#the-automatic-prune)). A class that builds nothing (script and unit tests) should use `Checkout = 'per-run'`, so the runs of one checkout go in parallel, each in a folder of its
own that the prune removes with the rest ([scheduler.md](scheduler.md)).

## Check a worker

1. `mq machine list` shows each machine `enabled` and not `invalid`.
2. `mq remote -Probe -Machine builder,mini` makes one call per worker and prints what the queue sees: reachable,
   toolchain, free disk, memory, CPUs, runs, busy flag, AC power ([transport/calls.md](transport/calls.md#the-agent)). A failed call
   is an ssh failure: check key, alias and sshd first.
3. `mq machine probe` checks the config of every machine, then calls each one: ssh alias, key, sshd, the agent's shell,
   git and the toolchain, each with a `fix:` line when it fails (`--config-only` skips the calls; [machines.md](machines.md)).
4. `mq remote -DryRun -Machine builder -- <command>` builds the sync commit and prints the plan for the worker;
   nothing is sent.
5. `mq job -Plan -- <command>` shows the class the command gets and the machines that can or cannot take it.
6. A first real job: `mq job -- <command>`, then `mq job -Status`.

## Common failures

| Symptom | Cause and fix |
|---|---|
| `mq remote -Probe` says the machine is unreachable | `ssh -n -o ConnectTimeout=8 <alias> hostname` fails: address, key, sshd not running |
| a prompt for a password or passphrase | the key is not authorised on the worker, or has a passphrase and no agent |
| the first run fails creating `repo.git` or checking out | git is not on the PATH an ssh session gets: install it system-wide or add `PathAppend` |
| a job says the toolchain differs | the project's `Toolchain` is set and the worker's differs ([transport/calls.md](transport/calls.md#the-toolchain-rule)) |
| `no machine can ever take class X` | the ranking has no entry for the machine or its `os:` entry, or the machine is disabled or invalid, or its memory less its reserve is under the class's need (`not enough memory: 8 GB with 6 GB kept free leaves 2 GB, class X needs 6 GB (Jobs.Default.MemGb; ...)`: lower the reserve, or set `Needs.X.MemGb` or `Classes.X.<machine>.MemGb`) ([scheduler.md](scheduler/placement.md#jobs-that-can-never-be-placed)) |
| new connections refused after hours | dead sshd sessions: apply the sshd limits above |
