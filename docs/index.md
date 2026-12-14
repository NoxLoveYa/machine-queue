# machine-queue docs

Pages are added as the code arrives. Planned: `machines.md`, `security.md`.

| Page | Topic |
|---|---|
| [transport.md](transport.md) | How `mq remote` reaches a worker: calls, agent, runner, run folder, prefix, heavy, toolchain rule, hang rule |
| [config.md](config.md) | Config files, search order, machine keys and state, the snapshot, `mq machine` |
| [scheduler.md](scheduler.md) | Classes, placement, the dispatcher (fallback, split), the hold, hooks, permanent and transient reasons, the `mq job` CLI and its self test |
| [journal.md](journal.md) | The job journal: the `job-journal/1` entry, who writes it, the sweep, `mq job -History` and its counting rules |
| [continuous-integration.md](continuous-integration.md) | The planned GitHub Actions workflow |
| [history.md](history.md) | Superseded designs |
