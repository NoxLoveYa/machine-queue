# Transport

How `mq remote` reaches a worker and runs one command there: the calls, the agent, the runner, the run folder and the rules that keep a run
from hanging. The controller code is `lib/remote-lib.ps1` (calls and files it builds) and `lib/remote-main.ps1` (`mq remote`); the worker code
is `remote/agent.{ps1,sh}`, `remote/runner.{ps1,sh}` and `remote/watchdog.{ps1,sh}`. Names in these docs are invented (`builder`, `mini`, project `app`).

The text is split by topic, one file each (this page is the index; every section of the old single page keeps its anchor here and points to its file):

| File | Sections |
|---|---|
| [transport/calls.md](transport/calls.md) | One call (the bootstrap, the watchdog, leftovers), The agent (the prelude, the prefix, the actions, the poll line, the probe lines), Heavy, The toolchain rule |
| [transport/runner.md](transport/runner.md) | The job file and the runner (every field), A run id taken by another job, Run folder (files, exit codes), A runner that dies |
| [transport/sync.md](transport/sync.md) | Sync (the refs, the checked-out commit), The negotiation refs, Folders (shared and per-run), Submodules |
| [transport/limits-and-usage.md](transport/limits-and-usage.md) | The hang rule (what the poller bounds, the watchdog's health), Usage (what a run used) |
| [transport/mq-remote.md](transport/mq-remote.md) | `mq remote`, `lib/hidden-run.js`, Environment |

Anchors of the old page (a link to `transport.md#<anchor>` lands on its line here, which links on):

- <a id="one-call"></a>[One call](transport/calls.md#one-call) · <a id="the-bootstrap"></a>[The bootstrap](transport/calls.md#the-bootstrap) · <a id="the-agent"></a>[The agent](transport/calls.md#the-agent) · <a id="the-prefix"></a>[The prefix](transport/calls.md#the-prefix) · <a id="heavy"></a>[Heavy](transport/calls.md#heavy) · <a id="the-toolchain-rule"></a>[The toolchain rule](transport/calls.md#the-toolchain-rule)
- <a id="the-job-file-and-the-runner"></a>[The job file and the runner](transport/runner.md#the-job-file-and-the-runner) · <a id="a-run-id-taken-by-another-job"></a>[A run id taken by another job](transport/runner.md#a-run-id-taken-by-another-job) · <a id="run-folder"></a>[Run folder](transport/runner.md#run-folder) · <a id="a-runner-that-dies"></a>[A runner that dies](transport/runner.md#a-runner-that-dies)
- <a id="sync-the-refs-and-the-checked-out-commit"></a>[Sync: the refs and the checked-out commit](transport/sync.md#sync-the-refs-and-the-checked-out-commit) · <a id="the-negotiation-refs"></a>[The negotiation refs](transport/sync.md#the-negotiation-refs) · <a id="folders-shared-and-per-run"></a>[Folders: shared and per-run](transport/sync.md#folders-shared-and-per-run) · <a id="submodules"></a>[Submodules](transport/sync.md#submodules)
- <a id="the-hang-rule"></a>[The hang rule](transport/limits-and-usage.md#the-hang-rule) · <a id="usage"></a>[Usage](transport/limits-and-usage.md#usage)
- <a id="mq-remote"></a>[`mq remote`](transport/mq-remote.md#mq-remote) · <a id="libhidden-runjs"></a>[`lib/hidden-run.js`](transport/mq-remote.md#libhidden-runjs) · <a id="environment"></a>[Environment](transport/mq-remote.md#environment)
