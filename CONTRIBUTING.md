# Contributing

Thanks for helping. This page says how to run the tests, how this repository runs its own tests on workers, and the
two rules that keep private values out of the history: the author address and the leak check.

## Layout

| Folder | Holds |
|---|---|
| `bin/` | `mq.ps1`, `mq.cmd`: the one entry |
| `lib/` | the controller: config, machines, queue, journal, transport calls (`lib/hidden-run.js` runs a job on the controller) |
| `remote/` | what runs on a worker: `agent`, `runner`, `watchdog`, as `.ps1` (Windows) and `.sh` (macOS) |
| `examples/` | files to copy: project, ranking, machines, ssh and sshd settings |
| `docs/` | the documentation, indexed in [docs/index.md](docs/index.md) |
| `test/` | PowerShell suites (`*.test.ps1`), shell suites (`*.test.sh`), node tests (`*.test.mjs`), fixtures |
| `dev/` | `leakcheck.mjs` and the class table of this repository's own tests |

## Tests

| Command | Runs |
|---|---|
| `node --test` | the node tests, the leak check included (Node 22) |
| `powershell -NoProfile -File test\run.ps1` | every `test\*.test.ps1`, each in its own process, several at once; `-Name config,machines` picks suites, `-Jobs 1` runs one after another |
| `bash test/run.sh` | every `test/*.test.sh` (the macOS worker's scripts, `remote/*.sh`), side by side (`JOBS=1`: one after another); on another system it prints `SKIP` and exits 0 |
| `mq job -SelfTest -Local` | the queue against fake machines ([docs/scheduler/cli.md](docs/scheduler/cli.md#the-self-test-and-fake-machines)); a controller refuses `-SelfTest` without `-Local`; `-Name learned` runs one section |

**The parity corpus** (`test/parity.test.ps1`, Windows PowerShell 5.1; PowerShell 7 skips it) records what the queue decides for an invented project (`test/fixtures/parity/`: workers `builder` and
`mini`, the dispatcher `desktop`): the class and the command per machine for every command, every class in 34 scenes of probes, leases and tickets, the files the queue writes, the transport's dry
run and 16 runs of the queue loop with fake machines. A change that moves a recorded line fails with the sections that differ. A change meant to move one re-records with `-Record` (on a worker:
`-Record` prints the files, `-Extract <log>` writes them back) and its commit says why, diff by diff. `-Mutate` is the fail proof: one ranking value changes in a temp copy and the diff must name the
build commands and scenes.

No network and no admin rights are needed. A few suites start real processes (the local transport) and use folders
under `.mq-test/` or `MQ_TEST_ROOT`; they never reach another machine. A test that waits waits on an event with a long
timeout, never on a fixed sleep. Add a test with every change that has a branch, a loop, parsing or a limit, in the style
of the suite next to it.

**Suites run side by side**, so each has its own temp folder, jobs folder, names and process markers (a suite of
`remote-local-*` starts from `test\remote-local-fixture.ps1`, a macOS one from `test/mac-fixture.sh`). The longest suites
start first: give a slow new one its seconds in `$weight` of `test\run.ps1`, and split a suite that takes much longer
than the others. A check that looks at every process of the machine, or that fails under load by design, goes in a
suite named in `$alone` of `test\run.ps1`: it runs after the others.

**How the maintainer's runs reach workers.** This repository has its own project config,
[`machine-queue.psd1`](machine-queue.psd1), and class table, [`dev/ranking.psd1`](dev/ranking.psd1). With two
workers set up ([docs/setup.md](docs/setup.md)), the suites go through the queue instead of the machine in front of you:

```powershell
mq.cmd job -- powershell -NoProfile -File test\run.ps1    # class test: any Windows worker, else this controller
mq.cmd job -- bash test/run.sh                             # class shell-test: a macOS worker
```

`mq job -Plan -- <command>` shows where a command would go. Either way the run copies your working tree (uncommitted
files included) to the worker; see [docs/transport/mq-remote.md](docs/transport/mq-remote.md#mq-remote).

## Authorship

- Every commit uses a GitHub noreply address, never a real one. Set it for this clone only:
  `git config user.name "<your GitHub name>"` and
  `git config user.email "<id>+<your GitHub name>@users.noreply.github.com"`.
- The history scan of the leak check rejects any commit author or committer address that is not a noreply address.
- Commit messages describe the generic change. Use invented values (`builder`, `mini`, `app`, `alice`, `C:\mq`, `~/mq`)
  in code, tests, docs and messages; never a real host name, account, path or address.

## The leak check

`dev/leakcheck.mjs` scans for values that must not be published:

- built in: IPv4 addresses (except `127.0.0.1`, `0.0.0.0`), e-mail addresses that are not noreply, Windows, macOS and
  Linux home folders (the user name `alice` is allowed);
- yours: every word or phrase of an untracked `.leakcheck.local` at the repository root (one case-insensitive entry per
  line, `#` starts a comment). Put your host names, SSH aliases, account names and private paths there. `.gitignore`
  lists it; never commit it. A hit prints the entry number, never the word.

```
node dev/leakcheck.mjs              # the files of the working tree
node dev/leakcheck.mjs --history    # every file version and commit message in git history
```

Exit code 1 on a hit. It also runs in `node --test` (`test/leakcheck.test.mjs`) and in CI with the built-in patterns only
([docs/continuous-integration.md](docs/continuous-integration.md)).

**The pre-push hook.** Enable it once per clone: `git config core.hooksPath .githooks`. `.githooks/pre-push` runs
`node dev/leakcheck.mjs --history` and refuses the push on any hit, in the files or anywhere in the history.

## Before a pull request

- `node --test`, `test\run.ps1` (Windows) or `test/run.sh` (macOS) pass, and `node dev/leakcheck.mjs --history` is clean.
- A new command, switch or key is in the doc that owns it ([docs/index.md](docs/index.md)): one fact lives in one place,
  the rest link to it. Every relative link and heading anchor in the `.md` files must resolve.
- [CHANGELOG.md](CHANGELOG.md) lists the change under Unreleased. A change to the agent/runner protocol (the run folder
  files, the poll line, the bootstrap text) is marked **PROTOCOL**, because old and new controllers share workers during
  an update. The ssh bootstrap is frozen byte for byte ([docs/transport/calls.md](docs/transport/calls.md#the-bootstrap)).
- The `job-journal/1` schema only gains optional fields ([docs/journal.md](docs/journal.md)).
