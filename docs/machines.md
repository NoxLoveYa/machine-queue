# Machines as configuration

Adding, removing, disabling or enabling a machine is a config change or one `mq machine` command, never a code change. The keys of a
machine file, the states and the validation are in [config.md](config.md); this page is the commands and what they do to jobs.

## Where the files are

```
~/.machine-queue/            (or the folder MQ_MACHINES names)
  config.psd1                Default (machine), Dispatcher overrides
  machines/
    builder.psd1             one file per machine; the file name is the machine name
    .removed/                files of removed machines, <name>-<yyyyMMdd-HHmmss>.psd1
```

One file per machine: `add` writes a new file and `remove` renames one, so no command rewrites another machine's file. `disable` and
`enable` rewrite three lines of one file. A legacy single file (`MQ_MACHINES` names a file) is read only: every command that writes
refuses it and prints `run: mq machine import <file>`.

## Commands

| Command | What it does |
|---|---|
| `mq machine list [--json]` | One line per machine: name (`*` = default), transport and alias, OS, capacity, classes, the last probe the queue cached and its age, the state (`enabled`, `enabled (disable expired)`, `disabled until Tue 14:00: <reason>`, `maintenance now ...`, `invalid: <why>`). |
| `mq machine probe [<name>...] [--json] [--config-only]` | Validates each file, then calls the machine and prints each check (`ssh`, `agent shell`, `git`, `toolchain`); a failing one prints its `fix:`. Works on a disabled machine. `--config-only` calls nothing. Exit 1 when a file is invalid or a check fails. |
| `mq machine add <name> --ssh <alias> --os windows\|macos --root <path> [--max-jobs n] [--disabled --reason <text>] [--no-probe]` | Validates, refuses an existing name or alias, writes `machines/<name>.psd1` from a commented template, then probes. A machine that fails the probe stays written: exit 3 and the failing checks. |
| `mq machine disable <name> --reason <text> [--for 2h\|--until <time>] [--now] [--wait [--timeout <s>]]` | Sets `Enabled = $false`, `DisabledUntil`, `DisabledReason`. The reason is required. `--for` takes `30m`, `2h`, `1d`; `--until` takes an ISO 8601 time (with an offset, or the controller's local time without), `yyyy-MM-dd HH:mm`, `14:00` (the next one) or `Tue 14:00`. A time in the past is refused. `--timeout` (a whole number of seconds, 0 or more) is read before anything changes. |
| `mq machine enable <name>` | Sets `Enabled = $true` and clears the other two keys. |
| `mq machine remove <name> [--now] [--timeout <s>]` | `disable` with the reason `removed`, waits for the drain (default cap 2 h; exit 124 and the machine stays disabled when it does not end), renames the file into `.removed/`, deletes the machine's probe cache. It leaves the build root and the scheduled tasks on the machine alone and prints them. |
| `mq machine import <legacy file>` | Splits a legacy single file into `machines/*.psd1` and `config.psd1` under the machines path (`MQ_MACHINES` or `~/.machine-queue`). The legacy file is kept. `Slots` becomes `MaxJobs` when `MaxJobs` is not set; the legacy `Classes` list (it named atoms the queue never read) is dropped; any other key the machine format does not know (a project's own tool path, say) goes to `Project.<name of the current project>`, joining a `Project` table the legacy machine already has (a key both name keeps the `Project` value). One line says each thing dropped or moved. Keeps `DisabledUntil`. The files are made as `<name>.psd1.import.tmp` in the target folder, read back, and renamed together at the end: nothing is written when a machine is invalid, a target file exists, an alias is already used in the target folder (or twice in the import), or a write fails. A process killed during the final renames can leave a partial import (some machines written, the rest not): run the import again after removing those files. `*.import.tmp` files older than an hour in the target folder are removed by the next import. |

Exit codes: 0 done, 1 bad use or a refusal, 3 a machine added but not ready, 124 a drain that did not end in time.

A project config that cannot be read (for example `Prefix = 'BAD'`) does not lock the machines out: `list`, `probe`, `disable`, `enable` and `remove` use the defaults and warn once
(`probe --json` puts that warning, and the one for a ranking that is not read, in every machine's `warnings`). `add` and `import` still need a readable config.

### The three-line rewrite

`disable` and `enable` replace the value of `Enabled`, `DisabledUntil` and `DisabledReason` at the top level of the file's table, where
they are. A key the file lacks is inserted on its own line after the opening `@{`. Everything else stays: comments, order, other keys, the
line ending, a `Enabled` inside `Project = @{ ... }`. The new text is parsed before it replaces the file (a rewrite that does not read back
throws and the file is unchanged); the old file is kept as `<name>.psd1.bak`. Both forms of a hand-written key are found: `'Enabled' = $true` and a value on the next line. A file that did not parse before and still does not after is rewritten all the same, with a warning. The swap is tried again for about a second when a reader holds the file; the loader reads a file again a few times before it calls it invalid (only a file that opens and does not parse is invalid). A file with no `@{` cannot be rewritten: the message says to delete `machines\<name>.psd1` by hand. A temp file (`<name>.psd1.<pid>.tmp`) that a killed command left is deleted by the next load once it is over an hour old.

Machine files are UTF-8 **with a BOM** (every command writes one): Windows PowerShell 5.1 reads a file without a BOM as the ANSI code page, which would turn an `é` of a `Root` or a reason into two wrong characters. The commands that read a file to change it (`disable`, `enable`, `remove`, and `import` for the legacy file) decode it by its BOM (UTF-8, UTF-16 or UTF-32); a file without a BOM is read as UTF-8 when it is valid UTF-8, else as the Windows ANSI code page (on Windows PowerShell 5.1 and on PowerShell 7 alike), and written back as UTF-8 with a BOM. A file that is neither (no ANSI decoder on the machine) is refused with `<name>.psd1 is neither UTF-8 nor marked by a BOM: save it as UTF-8` and left as it was. One misread is possible: an ANSI file whose bytes also happen to be valid UTF-8 (for example cp1252 `Ã©`, which is two characters) is taken as UTF-8; save such a file as UTF-8 with a BOM by hand.

### Expiry

A `DisabledUntil` in the past reads as enabled: no daemon, every command reads the clock. `list` shows `enabled (disable expired)`; the
three lines stay in the file until `enable` or the next `disable`.

## What happens to jobs

- **Disabled = absent.** A disabled machine takes no new admission. A job that waits for it shows `disabled: <reason>`. A class whose
  machines are all disabled or unreachable falls back to the dispatcher at once (its `Fallback` or `Split` entry, under the dispatcher's
  rules). A running queue sees the change within 5 s, and the admission reads the machine file again under the machine's lock, so a job is never admitted to a machine disabled since the queue read its list.
- **Maintenance = busy.** Inside a `Maintenance` window an unreachable machine counts as busy: jobs wait, no fallback.
- **Invalid file = disabled.** The machine reads as disabled with the errors; the rest of the queue keeps working. A job that only that machine can take fails as "no machine can ever take it" only once the file is more than 10 s old or was already read invalid 5 s before: while a writer may still be half way through the file the job waits for the next reading ([config.md](config.md#state)).
- **Drain.** A disable lets running jobs finish: they keep their leases, and a ticket placed before the change keeps its attempt.
- **`--now`.** The command writes a marker (`<jobs dir>/stopnow/<machine>.json`: the reason and the time), then stops every live run there
  with `mq remote -Stop <run> -Machine <m> -Internal` (the run ids come from the leases, which the queue fills in when it starts an
  attempt, with or without the journal; the stops run at the same time, in the folder the job was started from, and all end within 3 minutes, counted on a stopwatch, not the wall clock; a stop still running then is ended with the processes it started). A direct run (`mq remote`, no queue)
  holds a lease with its run id too ([Direct runs](scheduler/placement.md#direct-runs-hold-a-lease)), so `--now` stops it as well; its poller ends with exit 3 (infrastructure). The queue, seeing the marker newer than the attempt's lease, gives the job
  back to placement as a new round: the attempt is `abandoned` with the reason `machine disabled: <reason>` and no exit code, the machine
  is not excluded and no retry is counted, so the dispatcher fallback may take the job. A job that finished on its own before the stop
  keeps its result. A stop that fails is printed; the disable stands.
- **Waiting.** `remove`, and `disable --wait`, return when the drain ends: no live lease, and the machine's probe reports no run
  (a run nobody holds a lease for). A machine that cannot be reached counts as no runs, so a dead machine can be removed. The probe (an ssh call) is made only while no lease is held. "Drained" is said after the machine has looked idle for 5 s (one reload period of a queue), unless `--timeout` ends the wait first. One command, so a
  session can start it in the background.
- **Pinned jobs.** `mq job -Machine x` and `mq remote -Machine x` on a disabled machine are refused (exit 1) with the reason and the end of the
  disable; `--force` runs it there with a warning. An invalid machine is always refused ([config.md](config.md#a-machine-a-command-is-pinned-to)).
  The attempts the queue starts carry `--force`, so a machine disabled after the queue admitted a job drains it.
- **Removed machine.** Disabled until its leases end; its run folders, worktrees and ledger stay on the machine. A ranking entry that names
  it is ignored with a warning.

## The probe's checks

| Check | Fails when | Fix it prints |
|---|---|---|
| `ssh alias` | ssh cannot resolve the alias | add a `Host` entry to `~/.ssh/config` |
| `ssh key` | `Permission denied (publickey)` | add the public key to `authorized_keys` of the account (Windows administrators: `administrators_authorized_keys`) |
| `sshd` | refused, timed out, no route | start `sshd`, open the firewall |
| `ssh` | the call sent no script (`no script on stdin`) | set `SshPath` or `MQ_SSH` ([config.md](config.md#a-call-that-sends-no-script)) |
| `ssh` | any other failure of the call | `ssh -v <alias>`; the default shell must be PowerShell (Windows) or a POSIX shell with bash (macOS) |
| `agent shell` | the probe answered no `host=` line | set the machine's default ssh shell |
| `git` | `git --version` fails over ssh: `not on the PATH` when the shell does not find it, else `could not check git (exit N: ...)` | install git where an ssh login finds it, or run the command by hand over ssh to see why |
| `toolchain` | the project names a `Toolchain` the machine lacks or differs in | install it |

## The snapshot

Every `mq` command that loads the machines writes `<jobs dir>/machines.json` when its content changed (a temp file, then a
rename; a failure is a warning). The monitor reads it.

```json
{ "schema": "mq-machines/1", "at": 1797242400000,
  "machines": [ { "name": "mini", "os": "macos", "transport": "ssh", "enabled": false,
                  "disabledUntil": "2030-01-31T14:00:00+01:00", "reason": "moved to another desk",
                  "maintenance": [ { "day": "Mon", "time": "05:00", "minutes": 90, "reason": "weekly restart" } ],
                  "invalid": null } ] }
```

- No address, alias or root is in it.
- `enabled` is false for a disabled or an invalid machine and true for one in maintenance. A disable that had expired when the
  file was written reads as enabled; a `disabledUntil` still in the future is written as is, and the reader compares it with
  its own clock.
- `invalid` holds the validation errors (the `reason` then starts with `invalid config:`).
- `at` is the time of the write in epoch milliseconds. A reload with the same content does not rewrite the file.


## Tests

`test/machine-commands.test.ps1` (the rewrite and its encoding, the end of a disable on a fake clock, the drain wait, each command in a temp folder with the
transport and the stop of a run replaced by hooks), `test/job.test.ps1` and `test/job-loop.test.ps1` (the stop marker and a stopped attempt
in the queue loop), `test/remote-local-disable.test.ps1` (a real `mq job` on a `local` machine stopped by a real `mq machine disable --now`: the lease names the run, the stop is `mq remote -Stop -Internal`, the journal says `machine disabled: <reason>`), and the self test of `mq job -SelfTest` (a running job on a machine disabled meanwhile finishes; `--now` moves it to the
other machine; a class whose only machine is disabled goes to the dispatcher; an invalid file reads as disabled and the rest works;
`disable --wait`).
