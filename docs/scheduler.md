# The queue: classes, placement, the dispatcher, reasons

How `lib/job-lib.ps1` (pure functions), `lib/job-queue.ps1` (files and the wait loop) and `lib/presets/cargo.ps1` decide where a job runs, and how the CLI that calls
them, `mq job` (`lib/job-main.ps1`), starts a job. The functions and their arguments are listed in [cli.md](scheduler/cli.md#functions-a-caller-uses). Machines are
[`docs/config.md`](config.md)'s; names here are invented: workers `builder` (Windows) and `mini` (macOS), the dispatcher `desktop`.

The text is split by topic, one file each (this page is the index; every section of the old single page keeps its anchor here and points to its file):

| File | Sections |
|---|---|
| [scheduler/classes.md](scheduler/classes.md) | The model, The class of a command, The cargo preset, The command on a machine, The ranking file, The smallest useful ranking |
| [scheduler/fit.md](scheduler/fit.md) | Is a machine free, and does the job fit |
| [scheduler/learned.md](scheduler/learned.md) | Learned reservations |
| [scheduler/placement.md](scheduler/placement.md) | Placement, Fallback and Split (the dispatcher policy), Short jobs jump a held job, Machines as the queue sees them, Jobs that can never be placed, Direct runs hold a lease, Toolchain per ticket, Nothing waits for ever |
| [scheduler/cli.md](scheduler/cli.md) | Limits, retries, state files, The CLI: `mq job`, The self test and fake machines, Hooks, Functions a caller uses |

Anchors of the old page (a link to `scheduler.md#<anchor>` lands on its line here, which links on):

- <a id="the-model"></a>[The model](scheduler/classes.md#the-model) · <a id="the-class-of-a-command"></a>[The class of a command](scheduler/classes.md#the-class-of-a-command) · <a id="the-cargo-preset"></a>[The cargo preset](scheduler/classes.md#the-cargo-preset) · <a id="the-command-on-a-machine"></a>[The command on a machine](scheduler/classes.md#the-command-on-a-machine) · <a id="the-ranking-file"></a>[The ranking file](scheduler/classes.md#the-ranking-file) · <a id="the-smallest-useful-ranking"></a>[The smallest useful ranking](scheduler/classes.md#the-smallest-useful-ranking)
- <a id="is-a-machine-free-and-does-the-job-fit"></a>[Is a machine free, and does the job fit](scheduler/fit.md#is-a-machine-free-and-does-the-job-fit)
- <a id="learned-reservations"></a>[Learned reservations](scheduler/learned.md#learned-reservations)
- <a id="placement"></a>[Placement](scheduler/placement.md#placement) · <a id="fallback-and-split-the-dispatcher-policy"></a>[Fallback and Split (the dispatcher policy)](scheduler/placement.md#fallback-and-split-the-dispatcher-policy) · <a id="short-jobs-jump-a-held-exclusive-job"></a><a id="short-jobs-jump-a-held-job"></a>[Short jobs jump a held job](scheduler/placement.md#short-jobs-jump-a-held-job) · <a id="machines-as-the-queue-sees-them"></a>[Machines as the queue sees them](scheduler/placement.md#machines-as-the-queue-sees-them) · <a id="jobs-that-can-never-be-placed"></a>[Jobs that can never be placed](scheduler/placement.md#jobs-that-can-never-be-placed) · <a id="direct-runs-hold-a-lease"></a>[Direct runs hold a lease](scheduler/placement.md#direct-runs-hold-a-lease) · <a id="toolchain-per-ticket"></a>[Toolchain per ticket](scheduler/placement.md#toolchain-per-ticket) · <a id="nothing-waits-for-ever"></a>[Nothing waits for ever](scheduler/placement.md#nothing-waits-for-ever)
- <a id="limits-retries-state-files"></a>[Limits, retries, state files](scheduler/cli.md#limits-retries-state-files) · <a id="the-cli-mq-job"></a>[The CLI: `mq job`](scheduler/cli.md#the-cli-mq-job) · <a id="the-self-test-and-fake-machines"></a>[The self test and fake machines](scheduler/cli.md#the-self-test-and-fake-machines) · <a id="hooks"></a>[Hooks](scheduler/cli.md#hooks) · <a id="functions-a-caller-uses"></a>[Functions a caller uses](scheduler/cli.md#functions-a-caller-uses)
- <a id="checkout"></a>[Checkout](scheduler/cli.md#checkout) (an anchor in the text, not a heading)
