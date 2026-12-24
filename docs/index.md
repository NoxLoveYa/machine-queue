# machine-queue docs

Start with the [README](../README.md) (what it is, the quick start) and [setup.md](setup.md) (controller and workers).

| Page | Topic |
|---|---|
| [setup.md](setup.md) | Installing and checking a controller and Windows or macOS workers: OpenSSH, git, key login, the `Host` entry, sshd limits, first checks |
| [config.md](config.md) | Config files, search order, machine keys and state, the snapshot, `mq machine`, environment variables |
| [machines.md](machines.md) | Adding, probing, disabling, enabling, removing and importing workers (`mq machine`); what happens to their jobs |
| [scheduler.md](scheduler.md) | Classes, the ranking, placement, the dispatcher (fallback, split), the hold, hooks, permanent and transient reasons, the `mq job` CLI and its self test, split by topic in [scheduler/](scheduler/): [classes and the ranking](scheduler/classes.md), [fit](scheduler/fit.md) (is a machine free, does the job fit), [learned reservations](scheduler/learned.md), [placement and the dispatcher](scheduler/placement.md), [limits, the CLI and hooks](scheduler/cli.md) |
| [transport.md](transport.md) | How `mq remote` reaches a worker, split by topic in [transport/](transport/): [calls and the agent](transport/calls.md) (bootstrap, prefix, heavy, toolchain rule), [the job file, the runner and the run folder](transport/runner.md), [sync: refs, folders, submodules](transport/sync.md), [the hang rule and usage](transport/limits-and-usage.md), [`mq remote` and its environment](transport/mq-remote.md) |
| [clean.md](clean.md) | `mq clean` (old folders, caches and tools on the workers, its schedule and status), `mq tool` (tools installed for a while), `mq get` (built files back) |
| [journal.md](journal.md) | The job journal: the `job-journal/1` entry, who writes it, the sweep, `mq job -History` and its counting rules |
| [fault-injection.md](fault-injection.md) | The fault-injection suite (the release gate): one test per stall or crash item, how to run it (`-Fault`, `-Release`), and the KNOWN-FAIL work list |
| [needs.md](needs.md) | Measured job use: the learning key (exact and family), the `job-needs/1` store, its limits and writers |
| [continuous-integration.md](continuous-integration.md) | The GitHub Actions workflow: its jobs, rules and skips |
| [history.md](history.md) | Superseded designs |
| [dev/build-pipeline/job-journal.md](dev/build-pipeline/job-journal.md) | Pointer: what the job journal tests cover |
| [dev/build-pipeline/dynamic-jobs.md](dev/build-pipeline/dynamic-jobs.md) | Pointer: what the dynamic-jobs tests cover |

Outside `docs/`: [CONTRIBUTING.md](../CONTRIBUTING.md) (tests, leak check, authorship), [CHANGELOG.md](../CHANGELOG.md),
and the files to copy in [examples/](../examples/): [project](../examples/project.example.psd1),
[ranking](../examples/ranking.example.psd1), [limits](../examples/limits.example.psd1),
[hooks](../examples/hooks.example.ps1), [user config](../examples/config.psd1), [machines](../examples/machines/),
[ssh hosts](../examples/ssh-config.example), [sshd on Windows](../examples/sshd-windows.md),
[sshd on macOS](../examples/sshd-worker.conf).
