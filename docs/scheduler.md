# The queue: classes, placement, the dispatcher, reasons

How the queue decides where a job runs and when it waits. `lib/job-lib.ps1` holds the rules as pure functions,
`lib/job-queue.ps1` the files and the wait loop, `lib/presets/cargo.ps1` the cargo preset, and `lib/job-main.ps1` the
`mq job` command. Machines are set up in [config.md](config.md). Names in the examples are invented: workers `builder`
(Windows) and `mini` (macOS), the dispatcher `desktop`.

## Where each part is

| File | Covers |
|---|---|
| [classes.md](scheduler/classes.md) | the model, the class of a command, the cargo preset, the ranking file |
| [fit.md](scheduler/fit.md) | whether a machine is free and a job fits: the memory room, the idle OS, the CPU duty cycle of an exclusive job |
| [learned.md](scheduler/learned.md) | learned reservations: what a command reserves, from what it used before |
| [placement.md](scheduler/placement.md) | placement, the dispatcher's fallback and split, the hold, machines as the queue sees them, jobs that can never run, direct runs, toolchains, the bounds on waiting |
| [cli.md](scheduler/cli.md) | limits, state files, the `mq job` switches and exit codes, the self test, hooks, functions |

## Section names used in code and tests

Code comments and tests name the sections below. Each one is in the file it links to.

### Checkout

[cli.md, Checkout](scheduler/cli.md#checkout).

### Needs, room, fits

[fit.md](scheduler/fit.md#is-a-machine-free-and-does-the-job-fit).

### The CPU an exclusive job needs

[fit.md](scheduler/fit.md#is-a-machine-free-and-does-the-job-fit): the duty cycle of an `Exclusive` class.

### The hold

[placement.md, Short jobs jump a held job](scheduler/placement.md#short-jobs-jump-a-held-job): a ticket that waits
holds its first-choice machine.

### Permanent and transient reasons

[placement.md](scheduler/placement.md#jobs-that-can-never-be-placed).

### Limits of a run

[cli.md, The CLI](scheduler/cli.md#the-cli-mq-job).

### Disk

[clean.md, The automatic prune](clean.md#the-automatic-prune): the workers are pruned after a job.

### Leases and admission

[cli.md, Limits, retries, state files](scheduler/cli.md#limits-retries-state-files): the lease files and their locks.

### Admission

[placement.md, Fallback and Split](scheduler/placement.md#fallback-and-split-the-dispatcher-policy): the dispatcher's
admission hook.

### Admission gates

[learned.md](scheduler/learned.md#learned-reservations): the gates that admit a job to a machine.

### Direct runs

[placement.md, Direct runs hold a lease](scheduler/placement.md#direct-runs-hold-a-lease).

### Hooks

[cli.md, Hooks](scheduler/cli.md#hooks).

### Learned reservations

[learned.md](scheduler/learned.md#learned-reservations).

### Toolchain per ticket

[placement.md](scheduler/placement.md#toolchain-per-ticket).

### The cargo preset

[classes.md](scheduler/classes.md#the-cargo-preset).

### Nothing waits for ever

[placement.md](scheduler/placement.md#nothing-waits-for-ever): every wait has a bound.

### Fake machines

`mq job -Fake <dir>` runs against fake machines: no network and no git push, a machine is a name and its probe a JSON file. The switch and the self test are in [cli.md](scheduler/cli.md#the-cli-mq-job).
