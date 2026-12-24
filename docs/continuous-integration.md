# Continuous integration

One GitHub Actions workflow, `.github/workflows/test.yml`, runs on every push to `main` and every pull request (a branch
without a pull request is not tested; a new push to the same ref cancels the run still going). Its jobs run side by
side on GitHub's hosted runners; the Node version is the `engines` one of `package.json` (22).

| Job | Runner | Steps | Time limit |
|---|---|---|---|
| `windows` (1 to 4) | `windows-latest` | `powershell -NoProfile -File test\run.ps1 -Shard <i>/4 -Jobs 4` (full history checked out) | 45 min |
| `node` | `windows-latest` | `node --test` | 15 min |
| `leakcheck` | `windows-latest` | `node dev/leakcheck.mjs --history` (full history checked out) | 15 min |
| `macos` | `macos-latest` | `bash test/run.sh`, `node --test` (a macOS runner can wait in the queue first) | 45 min |

The four `windows` jobs are one check: `test\run.ps1 -Shard` gives each suite to exactly one of them, balanced by the
weights in `test\run.ps1`, and `fail-fast` is off.
## Rules

- `permissions: contents: read`; every action is pinned by commit SHA (a version comment says which release), and the
  checkout does not keep its token.
- One failing check does not hide the others: each is a job of its own, and the `node --test` step of `macos` runs even when
  the suites failed (`if: ${{ !cancelled() }}`).
- No secrets, no self-hosted runners, nothing that reaches a private machine. Every test uses fake or local workers.
- The leak step uses the built-in patterns only: `.leakcheck.local` is never committed, so CI cannot read your private
  words. Run the full check before you push ([CONTRIBUTING.md](../CONTRIBUTING.md#the-leak-check)).
- The fault-injection suites (`-Fault`, `FAULT=1`) are not part of CI: they take minutes each and are run by hand before a
  release ([fault-injection.md](fault-injection.md)).

## What a hosted runner does differently

Each of these made a test fail on the runner and not on the maintainer's machines. The first is a bug in the code.

- **A UTF-8 console code page** (the runner's console is code page 65001): .NET starts a redirected stdin with a BOM
  when the input encoding has a preamble, so every call's bootstrap began with `EF BB BF`. `Start-ProcessPlainStdin`
  (`lib/remote-lib.ps1`) sets a no-BOM input encoding around `Process.Start` (only when the console's has a preamble, and
  puts it back; with a BOM that cannot be removed the call is not started: exit 255); `Invoke-GitBounded` in
  `remote/agent.ps1` does the same for the worker's git calls. Everything that starts a process with a redirected stdin uses
  the function. `test/remote-local-prune.test.ps1` forces a UTF-8 console input encoding, so the check does not wait for CI.
- **The time zone is UTC.** The parity corpus holds `unreachable since HH:mm:ss` as UTC (`ConvertTo-MqUtcTimes` in
  `test/parity.test.ps1`); the code still shows local time to a person.
- **A runner's jobs start at nice -10.** `renice -n 10` adds to the starting value, so the prune-nice test wants
  that start plus 10 (at most 20).
- **Homebrew's git comes first in PATH** (the macOS runner runs `brew shellenv`), so the test's git stub would never run:
  the L2 checks of `test/remote-mac-round2.test.sh` set the test hook `JOB_TEST_PATH_FRONT` (the stub folder, put in front of
  PATH after `brew shellenv` in `runner.sh` and `agent.sh`).

## Skips

A test that cannot run on a hosted runner prints a line that starts with `SKIP` and names the reason. These are known:

| Where | Skipped | Reason |
|---|---|---|
| `test/run.sh` (not macOS) | the whole shell suite | the worker's scripts use macOS `ps`, `stat` and `vm_stat` |
| `test/parity.test.ps1` (PowerShell 7) | the parity corpus | recorded with Windows PowerShell 5.1; the steps use 5.1 |

A new skip needs its reason in the output and a line in this table.

## Checking the leak step

The leak step is proved by a branch with a fake private IPv4 address in one file: its run fails at `Leak check (full
history, built-in patterns)`, and `node --test` fails too (`test/leakcheck.test.mjs` scans the files). Make such a branch from your change, push it with `--no-verify` (the local
hook would stop it), open a draft PR, read the run, then close the PR and delete the branch.
