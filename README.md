# machine-queue

[![test](https://github.com/NoxLoveYa/machine-queue/actions/workflows/test.yml/badge.svg)](https://github.com/NoxLoveYa/machine-queue/actions/workflows/test.yml)

A job queue, a remote runner and a gate runner for building and testing a project on several machines from one
controller. `mq job -- <command>` picks a free worker for the command, copies your working tree there (committed and
uncommitted files, nothing else), runs the command, streams the log back and returns its exit code. When no worker is
free for too long, or all are down, the controller can run the job itself under rules you set.

- **No daemon, nothing installed on a worker.** The controller sends a small script with every ssh call; the queue is
  files in a temp folder that every waiting `mq` process reads.
- **Machines are configuration.** Adding, removing or disabling a worker (for a while, with a reason) is one command or a
  small file, never a code change.
- **One entry, `mq`:** `mq job` (the queue), `mq remote` (one command on one worker), `mq machine` (the workers).

Platforms: the controller is Windows (Windows PowerShell 5.1 or PowerShell 7, git, the OpenSSH client, Node 22). Workers
are Windows or macOS. Linux workers and a macOS controller are not supported.

## Quick start

For one controller and one or two workers. Names here are invented; use your own.

```powershell
# 1. In your project (Windows, PowerShell 5.1 or 7, git, the OpenSSH client, Node 22)
git submodule add https://github.com/NoxLoveYa/machine-queue tools/machine-queue
Copy-Item tools/machine-queue/examples/project.example.psd1 machine-queue.psd1   # name, classes, ranking
New-Item -ItemType Directory .machine-queue | Out-Null
Copy-Item tools/machine-queue/examples/ranking.example.psd1 .machine-queue/ranking.psd1
# In machine-queue.psd1 delete the Hooks and Limits lines (or copy examples/hooks.example.ps1 and
# examples/limits.example.psd1 into .machine-queue the same way); a Hooks path that does not exist is an error.
# In ranking.psd1 change the class table to your classes and machines (docs/scheduler.md); the CargoClasses
# in machine-queue.psd1 name the class each cargo command gets, so every one must exist in ranking.psd1.

# 2. Each worker: OpenSSH server, git, key login; a Host entry per worker in ~/.ssh/config (examples/ssh-config.example)
#    The steps per OS are in docs/setup.md.
tools\machine-queue\bin\mq.cmd machine add builder --ssh builder --os windows --root C:\mq
tools\machine-queue\bin\mq.cmd machine add mini --ssh mini --os macos --root ~/mq
tools\machine-queue\bin\mq.cmd machine probe              # every check ok, or the fix to make

# 3. Run jobs
tools\machine-queue\bin\mq.cmd job -- cargo test -p app   # placed on a free worker; the log streams here
tools\machine-queue\bin\mq.cmd job -Status
tools\machine-queue\bin\mq.cmd job -History

# Taking a worker out for a while
tools\machine-queue\bin\mq.cmd machine disable builder --for 2h --reason "using it"
```

Call `bin\mq.cmd` (it starts `bin\mq.ps1` in a process of its own, whatever the execution policy). Put `tools\machine-queue\bin`
on `PATH` and type `mq` (a shell resolves `mq` to `mq.cmd`; in PowerShell type `mq.cmd`, because `mq` alone finds `mq.ps1`,
which the default execution policy of Windows PowerShell 5.1 blocks). The `mq machine add` commands write
`~/.machine-queue/machines/builder.psd1` and `mini.psd1`; copying and editing `examples/machines/*.psd1` there does the
same by hand. `mq machine probe` checks each worker and prints the fix for any failed check ([docs/setup.md](docs/setup.md#check-a-worker)).

With no worker the jobs run on the controller, under the dispatcher's rules
([docs/scheduler/placement.md](docs/scheduler/placement.md#fallback-and-split-the-dispatcher-policy)).

## Commands and exit codes

| Command | Does |
|---|---|
| `mq job [switches] -- <command>` | run a command on a free machine of the queue; `-Plan`, `-Status`, `-Prune`, `-History`, `-SelfTest` ([docs/scheduler/cli.md](docs/scheduler/cli.md#the-cli-mq-job)) |
| `mq remote [switches] -- <command>` | run or follow one command on one named machine; `-Probe`, `-Attach`, `-Stop`, `-DryRun` ([docs/transport/mq-remote.md](docs/transport/mq-remote.md#mq-remote)) |
| `mq desktop on\|off\|status` | while on, `mq job` in this repository runs on the controller |
| `mq init` | write the default project config, for repositories without one ([docs/config.md](docs/config.md#default-project-config)) |
| `mq machine list\|probe` and `add\|remove\|disable\|enable\|import` | the workers ([docs/machines.md](docs/machines.md)) |
| `mq clean`, `mq tool`, `mq get` | free the workers' disks, install a tool there for a while, copy built files back ([docs/clean.md](docs/clean.md)) |

Exit codes: 0 done; the command's own code when it fails; 1 bad use or a refusal; 3 infrastructure (no machine can take
the job, a worker stayed unreachable, a run gave no result); 124 the time limit ran out or the command hung; 130 stopped by
hand. `mq job` adds 2 when it refuses a switch: `-SelfTest` (refused here), `-Seed` (not in v0.1) and `-Auto` (only the automatic prune's own child uses it).

## Documentation

[docs/index.md](docs/index.md) lists every page: [setup of a worker](docs/setup.md), [configuration and search
paths](docs/config.md), [classes and the dispatcher](docs/scheduler.md), [how a run reaches a worker](docs/transport.md),
[the job journal](docs/journal.md), [continuous integration](docs/continuous-integration.md). The files to copy are in
[examples/](examples/).

## Security notes

- A job runs any command you give it as the worker's ssh user. Only add machines you trust with your source tree.
- The sync sends the working tree, so it refuses untracked secrets: `*.exe *.dll *.node *.pdb *.run *.idx *.dmp *.etl
  .env*`, the project's `SyncDenyPath` and files over `SyncMaxMb`. Details and `-AllowUntracked`:
  [docs/transport/mq-remote.md](docs/transport/mq-remote.md#mq-remote).
- Addresses, user names and key files live in `~/.ssh/config` only, never in the machine files.
- Calls use `BatchMode=yes`: key login is required, a password prompt never appears.

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md): running the tests, the leak check, the commit author rule.
Changes are listed in [CHANGELOG.md](CHANGELOG.md).

## Licence

MIT, see [LICENSE](LICENSE).
