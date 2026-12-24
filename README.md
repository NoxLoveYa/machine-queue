# machine-queue

[![test](https://github.com/NoxLoveYa/machine-queue/actions/workflows/test.yml/badge.svg)](https://github.com/NoxLoveYa/machine-queue/actions/workflows/test.yml)

machine-queue (`mq`) runs builds and tests on other machines over ssh. `mq job -- <command>` picks a free worker,
copies your working tree there (committed and uncommitted files only), runs the command, streams the log back and
returns the command's exit code. If no worker is free for long enough, or all are down, the controller can run the job
itself under rules you set.

- **No daemon on a worker.** The controller sends a small script with each ssh call. The queue is files in a temp
  folder that every waiting `mq` process reads.
- **Machines are configuration.** A worker is one small file. Adding, disabling or removing one is a command, not a
  code change.
- **One entry point, `mq`.** The commands are listed below.

Platforms: the controller is Windows (Windows PowerShell 5.1 or PowerShell 7, git, the OpenSSH client, Node 22). Workers
are Windows or macOS. Linux workers and a macOS controller are not supported.

## Install

Add the repository to your project (or clone it anywhere) and put its `bin` folder on `PATH`:

```powershell
git submodule add https://github.com/NoxLoveYa/machine-queue tools/machine-queue
```

Call `bin\mq.cmd`. It starts `bin\mq.ps1` in its own process, so the execution policy does not block it. In PowerShell,
type `mq.cmd` (typing `mq` finds `mq.ps1`, which the default policy of Windows PowerShell 5.1 blocks).

Each worker needs OpenSSH, git and key login, and a `Host` entry in `~/.ssh/config` (see
[examples/ssh-config.example](examples/ssh-config.example)). The steps per OS are in [docs/setup.md](docs/setup.md).

## First job

Three steps, in any git repository. The names are examples: use your own.

```powershell
# 1. Add a worker. The alias is its Host entry in ~/.ssh/config.
mq.cmd machine add builder --ssh builder --os windows --root C:\mq
mq.cmd machine probe                       # every check ok, or the fix to make

# 2. Write the default project config (only if the repository has none of its own).
mq.cmd init

# 3. Run a job. It is placed on a free worker and its log streams here.
mq.cmd job -- cargo test
```

`mq init` writes a default config to your machines folder, and it works in any git repository. To see where a command
would run before it runs, use `mq job -Plan -- <command>`. A repository can have its own config instead: see
[docs/config.md](docs/config.md#project-config).

With no worker free, the job waits. With no worker at all, the controller runs it only under the rules of the
dispatcher ([docs/scheduler/placement.md](docs/scheduler/placement.md#fallback-and-split-the-dispatcher-policy)).

## Main commands

| Command | Does |
|---|---|
| `mq job [switches] -- <command>` | run a command on a free worker (or on the controller) |
| `mq job -Plan -- <command>` | show the class, the machines and the command each would get; runs nothing |
| `mq job -Status` | the machines, their state and load, the leases, the queue |
| `mq job -History [-Needs]` | where the last 100 jobs ran; with `-Needs`, the memory each class used |
| `mq remote [switches] -- <command>` | run or follow one command on one named worker |
| `mq machine list\|probe` | list the workers, or check each one |
| `mq machine add\|disable\|enable\|remove\|import` | change the workers: `disable --for 2h --reason "..."` takes one out for a while |
| `mq desktop on\|off\|status` | while on, `mq job` in this repository runs on the controller |
| `mq init` | write the default project config for a repository that has none |
| `mq clean` | free the disks of the workers: old worktree folders, caches and run folders (dry run; `-Apply` deletes) |
| `mq tool add\|list\|remove` | install a tool on a worker for 7 days after its last use |
| `mq get <path> <folder>` | copy built files from the last run's folder back to you |

The full switch list is in [docs/scheduler/cli.md](docs/scheduler/cli.md#the-cli-mq-job). The `mq job` and `mq remote`
switches come before `--`. Anything after `--` is the command.

### Fetching results

`mq job` streams the command's log to your terminal. The built files stay on the worker until you copy them:

```powershell
mq.cmd get target\release\app.exe .\out      # from the last run of this worktree; checked by size and SHA-256
```

`mq get` only reads the folder of the last run. Run the job again if you need a fresher copy.

### Taking a worker out

```powershell
mq.cmd machine disable builder --for 2h --reason "using it"
mq.cmd machine enable builder
```

A disabled worker gets no new job. Its running jobs finish. `--now` stops its running jobs at once and gives them back
to the queue ([docs/machines.md](docs/machines.md)).

## Exit codes

`mq job` and `mq remote` return the command's own exit code when it runs. The queue adds these:

| Code | Meaning |
|---|---|
| 1 | refused or bad use (for example a disabled machine named with `-Machine`) |
| 3 | infrastructure: no machine could take the job, or a worker stayed unreachable or gave no result |
| 124 | the time limit ran out, or the command hung (no CPU for the window) |
| 130 | stopped by hand (`mq remote -Stop`) |

The full list, with the switches that exit 2, is in [docs/scheduler/cli.md](docs/scheduler/cli.md#the-cli-mq-job).

## Documentation

- [docs/setup.md](docs/setup.md): setting up the controller and the workers, and the first checks.
- [docs/config.md](docs/config.md): config files, search order, machine keys, environment variables.
- [docs/machines.md](docs/machines.md): adding, probing, disabling and removing workers.
- [docs/scheduler.md](docs/scheduler.md): classes, placement, the dispatcher and the rules for waiting.
- [docs/transport.md](docs/transport.md): how a run reaches a worker.
- [docs/clean.md](docs/clean.md): `mq clean`, `mq tool`, `mq get`.
- [docs/journal.md](docs/journal.md): the job journal and `mq job -History`.

[docs/index.md](docs/index.md) lists every page. The files to copy are in [examples/](examples/).

## Security notes

- A job runs any command you give it as the worker's ssh user. Add only machines you trust with your source tree.
- The sync sends the working tree, so it refuses likely secrets: `*.exe *.dll *.node *.pdb *.run *.idx *.dmp *.etl .env*`,
  the project's `SyncDenyPath`, and files over `SyncMaxMb`. Use `-AllowUntracked` only when you mean it
  ([docs/transport/mq-remote.md](docs/transport/mq-remote.md#mq-remote)).
- Host names, user names and key files live in `~/.ssh/config`, never in the machine files.
- Calls use `BatchMode=yes`: key login is required, and no password prompt appears.

## Development

[CONTRIBUTING.md](CONTRIBUTING.md) covers the tests, the leak check and the commit author rule. Changes are listed in
[CHANGELOG.md](CHANGELOG.md).

## Licence

MIT, see [LICENSE](LICENSE).
