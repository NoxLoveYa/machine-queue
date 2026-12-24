# Calls and the agent

How one call reaches a worker and what the agent does with it. The code is `lib/remote-lib.ps1` (the calls and the files it builds) and `remote/agent.{ps1,sh}`, `remote/watchdog.*`. Index: [transport.md](../transport.md). Names here are invented (`builder`, `mini`, project `app`).

## One call

Every call to a worker is one `ssh <alias> <command>` with a script on stdin and the answer on stdout. Nothing is installed on the worker: the
controller sends the agent (or the runner) text with every call.

- **Windows worker:** the command is a fixed bootstrap, `powershell -NoProfile -NonInteractive -OutputFormat Text -EncodedCommand <base64>`. It reads
  the script from stdin (at most 30 s; the script ends with a NUL byte so the read does not wait for the end of stdin) and runs it. The script travels as
  **base64 of its gzip** (`ConvertTo-CallBytes`; the bootstrap decompresses it), with the script's comments removed first (`Remove-ScriptComments`: the parser's own comment tokens, every line break kept, so an error's line number is the file's):
  a poll's stdin is about 18 KB instead of 73 KB (agent, prelude and watchdog; 30 KB with the comments), because an sshd that stalls on large stdin into a PowerShell child (seen from 20 to 60 KB up on one machine) is
  least likely to on a small one. Every call a run makes stays under 20 KB: prepare 18.1 KB, poll 16.4 KB, and a `start` that carries only the runner's hash (16.4 KB) (below; `test/remote.test.ps1` checks the three).
  The agent's `prune` branch is sent with a `prune` call only (its line breaks stay).
  The comments are removed once per process for each of our own files (`Get-ScriptFileText`: cached by path, write time and length), not per call; a script of a caller's own (`Invoke-RemoteText`) is stripped per call.
  An inline block comment with no line break leaves one space (`a<#c#>b` stays two words).
- **The runner text of a Windows `start`** (`Get-RunnerPayload`) is its file without comments (86 KB to 63 KB) as base64 of its gzip, and the SHA-256 (hex) of that text. The worker keeps the text under
  `<root>\bin\runner-<sha>.ps1` (written whole through a rename; a file that does not hash to its name is deleted and written again by the next `start` that carries the text; a hit sets its write time to now; one older than 2 days, and a `runner-*.tmp` older than 1 hour, goes when a new one is written; nothing runs from it: every run has its own copy in its folder). The first `start`
  carries `RunnerSha` only, a call the size of a poll. A worker with no copy answers `RC-NEED-RUNNER` (exit 0, before anything is made: no run folder, no claim) and the controller asks again with `RunnerB64` too
  (the one big call, 43.5 KB, once per runner version and worker; a stalled one is asked up to three times as every `start`). A text that does not hash to `RunnerSha` is refused (`RC-FAIL the runner text does not match its hash`), as a hash
  that is not 64 hex digits. An agent takes `RunnerB64` as plain base64 too (told by the gzip magic) and without `RunnerSha` (the tests do). macOS: `RunnerB64` is the file's base64, as before, in every start.
- **macOS worker, not compressed:** the command `bash -s mq-call` reads the script as bash's own program text (about 55 KB, no stall seen). Compressing it would need another command line
  (`base64 -D | gunzip | bash`), which the recognition by `bash -s mq-call` (UNREG_CMD, the watchdog that is the script's first line, the leftover cleanup) depends on; not worth the risk for a size that works.
- **macOS worker:** the command is `bash -s mq-call` (`mq-call` is an argument nothing reads: it makes our calls recognisable by their command line alone).
- **Exit 255** means ssh failed or the call timed out. SSH options: `BatchMode=yes`, `ServerAliveInterval=4`, `ServerAliveCountMax=3`, `ConnectTimeout=8`.
- **The watchdog** (`remote/watchdog.*`, `@@SEC@@` is the call's timeout plus 20 s; `@@CALL@@` is the call's own timeout: `MQ_CALL_SEC` on macOS, `$MqCallSec` on Windows) goes in front of every script and ends the call's own process tree
  when the call outlives it (Windows: exit 124, nothing written; macOS: a background subshell named `mq-watchdog`). A runner is never part of it.
- **Leftovers:** `prepare` and `probe` stop calls of an older controller that outlived their limit (10 min, 40 min for a long call), recognised by their
  exact bootstrap command line. One `<prefix>-cleanup:` line per call stopped is printed and appended to `<root>/agent-cleanup.log`. On macOS a call is stopped only when it is
  on record (`<root>/calls/<pid>` = `<pid> <start>`, written at its start, removed when it ends), or has the exact command line `bash -s mq-call` and is older than the limit (a call stuck before its script arrived is on no record): a user's own `ssh host bash -s` is never ours.
- **A `start` is whole or absent.** The job file is written to a temp file and renamed; a retried `start` whose earlier call died after its claim (no job file, no pid, the claim older than 30 s **and its owner gone**) takes the claim over. The owner is the claiming call: Windows writes its `<pid> <start>` into the `claim` file, macOS into `claim/owner` (the claim is a folder there); a claim whose owner lives is never taken over, however old, and a claim with no owner text (an older agent's, or a call that died between creating it and writing it) goes by its age alone.

### The bootstrap

**The bootstrap is frozen** byte for byte. A controller of an older release recognises our leftovers by it and the reverse. `test/remote.test.ps1`
pins the base64 of the four variants of the plain (no gzip) bootstrap (short, long, unbounded legacy, the 3 s read of the tests). A change to the text needs the old text added to the
legacy list (`BootLong`) first. The current bootstrap (gzip, 2026-12-17, `Get-BootText`) is `BootShort`; `BootLong` is its long variant, then the plain long and short ones and the unbounded legacy one
(a session still on older code makes them, and a healthy call of it lasts long). An older controller does not recognise the gzip bootstrap: a stale call of a newer controller is stopped by a newer one only.

## The agent

The script's first part is a **prelude**: one assignment per variable, `$Name = 'value'` (PowerShell, ints bare) or `NAME='value'` (sh; the key
`HeavyMatch` becomes `HEAVY_MATCH`, `MQ_PREFIX` stays, a value starting with `~/` becomes `"$HOME"/...`). The variables:

| Variable (Windows / macOS) | Meaning |
|---|---|
| `Action`, `Root` / `ACTION`, `ROOT` | always. `Root` is the machine's build root |
| `MQ_PREFIX` | the project's `Prefix` (default `mq`): the scheduled task `<prefix>-run-<id>` (Windows interactive runs), the owner marker `.<prefix>-owner`, the `<prefix>-cleanup:` lines. Only `[A-Za-z0-9_-]`; anything else answers `RC-FAIL bad prefix`, exit 3 |
| `PathAppend` / `PATH_APPEND` | the machine's `PathAppend`, joined by `;` (Windows) or `:` (macOS), appended to PATH. `%VAR%` (Windows) and a leading `~/` are expanded per entry |
| `Channel` / `CHANNEL` | probe only: the project's `Toolchain`. Empty or absent: **no `rustc=` line is asked for** (below) |
| `ProbeMsvc` / `PROBE_XWIN` | probe only: non-empty adds `msvc=` (Windows) or `xwin=` (macOS) |
| `HeavyMatch`, `HeavyIgnore`, `HeavyStateGlob`, `HeavyName` / `HEAVY_*` | probe only: the machine's `Heavy` keys (below) |
| `RunId`, `Offset`, `Why`, `JobB64`, `RunnerB64`, `RunnerSha` (Windows), `KeepB64`, `Repo`, `Clone`, `Leased`, `BudgetGb`, `Apply`, `Interactive` | the action's own arguments |
| `Test*` / `TEST_*` | test hooks, never set in production (`MQ_REMOTE_TEST_<NAME>` in the controller's environment) |

### The prefix

The project's `Prefix` (default `mq`; `Set-RemotePrefix`, `Get-RemotePrefix` in `lib/remote-lib.ps1`) names what this project leaves on a worker, so two projects never share a name: the owner marker
`.<prefix>-owner` in every folder (prune deletes only folders that carry the marker of this repository and clone), the scheduled task `<prefix>-run-<id>` of an interactive Windows run, and the
`<prefix>-cleanup:` lines of the stale-call cleanup. It travels in the prelude (`MQ_PREFIX`) and in the job file (`prefix` / `JOB_PREFIX`; absent means `mq`). Only `[A-Za-z0-9_-]`: the agent and the
runner answer anything else with `RC-FAIL bad prefix` / `runner error: bad prefix` (exit 3).

Actions and their answers (every answer is `RC...` lines; exit 3 with `RC-FAIL <why>` is a refusal):

| Action | Does | Answer |
|---|---|---|
| `prepare` | makes `wt run bin slot lock`, the bare `repo.git` (with `receive.autogc = false`, set by a prepare that finds it otherwise: a push never runs a gc of its own, unbounded and at normal priority inside the controller's push; the prune's gc below is the one), closes the run folders of runners that are gone ([A runner that dies](runner.md#a-runner-that-dies); their refs are deleted), drops finished runs beyond 30, stops leftovers | `RC-OK busy=<none\|drain\|text>` |
| `start` | claims the run id (exclusive file), writes the job and the runner into the run folder, starts the runner detached (Windows: `Win32_Process.Create`, or a hidden scheduled task for `Interactive`; macOS: `nohup caffeinate -i bash`) | `RC-STARTED <pid>` (a repeated start of the same id **and the same job** answers the same pid); `RC-FAIL run id taken by another job` when the claim is another job's ([runner.md](runner.md#a-run-id-taken-by-another-job)) |
| `poll` | records that somebody follows the run (rewrites `polled`; the runner writes it at its start too, so both sides write it again for up to 2 s when the other holds it), returns the new log bytes | `RC\|state\|exit\|age\|offset\|base64 chunk\|infra\|peak\|usage` |
| `stop` | writes `stop` whole (a temp of the call's own, then a rename: a reader never sees it empty; `hand` with `Why = hand`; a plain stop never replaces a standing `stop`, so `hand` stays), waits for a live runner to end its job, else ends the command of a runner that is gone, deletes its refs and closes the run. A runner that did not answer in time is read **once more**: only a proven `live` is ended by pid, and only a pid that is then gone lets the locks be freed and the run closed; an unreadable state (before or after the wait) or a runner that survives the kill answers `RC-FAIL` (exit 3), closes nothing, frees nothing (`stop` stays written, the queue retries). The proof that the pid is gone is the process list and the start time only (Windows: `Test-RunnerGone`, no CIM call, at most `Get-RefMs 5000` of the call's budget); a runner that **died on its own** during the wait (the second reading says gone) was not killed: the log and the answer say so (`RC-STOPPED <pid> not a live runner`, as for a runner that was gone at the first reading; macOS also ends its command, if it still lives); `exit` is read once more at that point: a runner that wrote its own between the wait and the second reading keeps its code, and the answer is a plain `RC-STOPPED <pid>` | `RC-STOPPED ...` or `RC-FAIL ...` |
| `prune` | lists the worktree folders of this repository and clone and deletes the stale ones (`Apply = 1`), the negotiation refs of worktrees with no folder left, and the refs of dead runs and of the older layout ([Sync](sync.md#sync-the-refs-and-the-checked-out-commit)); a folder of another `Controller`, and an unnamed one while the build root shows another, is `foreign` ([clean.md](../clean.md#one-build-root-several-controllers)); with `Apply = 1` it deletes the temporary packs a gc that was ended left (`objects/pack/tmp_pack_*`, `tmp_idx_*`, `.tmp-*-pack*`, `objects/tmp_obj_*`, and the lock files a killed gc left: `gc.pid.lock`, `objects/info/commit-graph.lock`, `objects/info/commit-graphs/*.lock`, `objects/pack/multi-pack-index.lock`; all older than an hour) and ends with `git -c pack.threads=2 gc --auto` in `repo.git` (300 s at most, or what the caller's timeout leaves, as wall time and after the size walk; no background gc; skipped, `GC\|skipped\|low disk`, when the disk has less free than the objects' size plus 1 GB, and `GC\|skipped\|free space unreadable` when the free space cannot be read; the bound is a timer of its own (macOS `sleep`), not a reading of the wall clock; Windows reads the free space of `Root` itself with `GetDiskFreeSpaceEx`, a mounted folder and a UNC path included). The prune runs beside jobs, so the agent runs at low priority (Windows: BelowNormal; macOS: `nice` +10, and `taskpolicy -b` when present; git inherits it) | `WT\|name\|MB\|last use\|status\|deleted` lines, `BASES\|n\|deleted`, `REFS\|n\|deleted` (`stale` without `Apply`), with `Apply` `GC\|ok`, `GC\|failed\|why` or `GC\|skipped\|why` (a failed gc is this line, not an error), `RC-OK pruned` |
| `probe` | what the queue needs to place a job | `key=value` lines |

**Poll line.** `state` is `starting`, `waiting-worktree`, `waiting-slot`, `syncing`, `running`, `ending` (Windows runner, while it deletes the run's refs), `done` or `missing`. `exit` is empty until the run ends.
`age` is the seconds since the heartbeat (`-1` if none; a heartbeat dated in the future, after the worker's clock stepped back, is `0`: a negative age would read as none). `infra` (7th field, may be missing) is the reason when the runner itself set the exit;
`peak` (8th, may be missing or empty) is the command's peak memory in MB; `usage` (9th, may be missing or empty) is the tokens of the final usage line
([Usage](limits-and-usage.md#usage)) joined by `,`, once the run has ended. A reader ignores fields it does not know, and a worker of before sends 8 fields: nothing is measured then.

**Probe lines:** `host`, `rustc` (only with a `Channel`), `msvc` / `xwin` (only when asked), `free_gb` (the free space of `Root` itself; Windows: `GetDiskFreeSpaceEx`, a mounted folder and a UNC root included; when `Add-Type` cannot compile it (a full or missing `%TEMP%`) the drive's `Get-PSDrive` counter of a drive-letter `Root`, so the line is not empty and the admission and the prune's disk check still see the disk; that fallback reads the host drive, so a `Root` inside a mounted folder reports the volume of its letter, not the mounted one; the prune's folder-size walks fall back to a cmdlet walk too. Constrained Language Mode is not supported: the bootstrap itself (`[Console]::OpenStandardInput()`, `New-Object IO.MemoryStream`, the Stopwatch) is refused there, and the runner refuses it by name), `mem_free_gb`, `mem_total_gb`, `cpus`, `ac`,
`busy`, `runners` (runs alive here), `run` (one line per live run that has a usage file, [Usage](limits-and-usage.md#usage)), `commit_free_gb`, `commit_limit_gb` and `commit_growable` (Windows) and `mem_pressure` (macOS),
`heavy`, `heavy_heap`, `heavy_cpu`, `cpu_pct`. A reader must not rely on the order..

### Heavy

A machine's `Heavy` section names a long job the queue leaves room for: `Match` and `Ignore` are regular expressions matched, case-insensitively, on
each process's command line (.NET regular expressions on Windows, extended ones on macOS). A process that matches `Match` and not `Ignore` is heavy:
the probe says `heavy=<HeavyName, default yes>` (any non-empty value means heavy), else `heavy=`. No `Match`: never heavy, no look at the process list.
A process list that cannot be read counts as heavy (the safe side) on Windows when a `Match` is configured. macOS differs: an unreadable list is not heavy.

When heavy, `StateGlob` (absolute, or relative to the build root; macOS accepts several globs separated by spaces, Windows by `;`) names state files.
Of every file that has the line `status=running`, the largest `heap=` (GB) and `cpu=` (threads) are reported as `heavy_heap=` and `heavy_cpu=`;
a line is written only for a number above 0. The queue reserves those, else the machine's `Heavy.MemGb` and `Heavy.Threads`.

### The toolchain rule

The project config's `Toolchain` names what a worker must match (for a Rust project the cargo preset defaults it from `rust-toolchain.toml`). **A project that
names none is never compared**: the probe is sent no `Channel`, the worker answers no `rustc=` line, `Get-ToolchainRefusal` returns `$null`, and no job
waits for it. (A job once waited for ever because the controller read a toolchain file a non-Rust project did not have.) With a `Toolchain` the id of a
toolchain is the commit hash of `rustc +<toolchain> -Vv`: the worker's `rustc=` line against `Get-ControllerToolchainId`. `Get-ToolchainRefusal` returns
`@{ Reason; Permanent = $true }` for a worker without it (`toolchain '<name>' missing`) or with another (`toolchain '<name>' differs from the controller's`).
Another toolchain does not mend while a job waits, so the queue reports it as a **permanent** reason and does not wait for it.
