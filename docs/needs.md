# Measured needs

What the queue measures about each job, and the store it keeps it in. **This only records.** No decision (the room, the admission, the placement) reads the store
yet: `Get-JobNeed` and `Get-MachineRoom` use the class table as before. The code is `lib/job-needs.ps1` (the key and the store) and `lib/presets/cargo.ps1`
(`Get-CargoNeedKey`); what a runner measures is in [transport.md](transport.md#usage). Names here are invented.

## The learning key

`Get-NeedKey($Command, $Class, $Machine, $Config)` gives `@{ Exact; Family }`. The same job started from another worktree, with another `--target-dir` or through a
wrapper script keeps one history.

**Exact key**, in this order:

1. **Wrappers.** A script of the project's `NeedKey.Wrappers` (matched by file name, any case, also behind an interpreter, also one inside another) only runs the rest
   of the line: the key is the inner command. A wrapper with nothing after it stays in the key.
2. **Interpreter.** `powershell`, `powershell.exe` and `pwsh` are `powershell`; `-NoProfile`, `-NoLogo`, `-NonInteractive` and `-ExecutionPolicy <v>` are dropped.
   `bash`, `/bin/bash` and Git's `bash.exe` are `bash`. `-EncodedCommand <text>` (also `-enc`, `-e`) becomes `-EncodedCommand #<12 hex of the SHA-256 of the text>` and has no family.
3. **Paths.** `\` is `/`; a leading `./` goes; a path inside the worktree is relative to it; the worktree's name inside a path (a word with a `/`) is `{wt}`. A word that
   is not a path keeps its name (`-p core` stays in a worktree called `core`). On a Windows worker a script path (`.ps1 .sh .js .mjs .cjs .py .cmd .bat`) is lowercased.
4. **Presets.** The cargo preset drops `--target-dir`, `--color`, `--message-format`, `-q`, `-v` (and the long forms), `-j`/`--jobs` and `--no-fail-fast`, before a `--` only
   (after it they are the test binary's). It keeps the profile, `--features`, the target selectors and the filters. Without the preset in the project's `Presets`
   nothing is dropped.
5. The words joined by single spaces.

**Family key:** a cargo command is `cargo [+toolchain] [xwin] <sub> <-p packages sorted | --workspace> <selectors> <profile>`: the selectors are
`--lib --bins --bin <n> --test <n> --tests --doc --benches --bench <n> --examples --example <n> --all-targets --no-run` (names sorted), the profile `--release` or
`--profile <p>`; no features, no filters, nothing after a `--`. Any other command is the interpreter plus its first script path, or the bare executable.

A test filter changes the exact key only (`cargo test -p core --lib probe::` and `... --lib` differ by minutes and gigabytes); `--release` changes both.

| Command | Exact | Family |
|---|---|---|
| `powershell -NoProfile -ExecutionPolicy Bypass -File test\Queue.test.ps1` | `powershell -File test/queue.test.ps1` | `powershell test/queue.test.ps1` |
| `cargo test -p core --lib --no-fail-fast probe::` | `cargo test -p core --lib probe::` | `cargo test -p core --lib` |
| `cargo clippy --workspace --tests --target-dir target\dev` | `cargo clippy --workspace --tests` | same |
| `run-in-session.ps1 cargo test -p ui --test window` (a configured wrapper) | `cargo test -p ui --test window` | same |

**Fallback chain (for the estimate that comes later; it is per machine, never across machines: a Windows commit and a macOS resident size are different measures):**
the exact key with 1 usable sample, then the family with 2, then the class table.

## The store

`<jobs dir>/needs.json`, schema `job-needs/1`:

```json
{ "schema": "job-needs/1", "entries": [ { "machine": "builder", "kind": "exact", "key": "cargo test -p core --lib", "class": "unit",
  "used": 1797202655758, "samples": [ { "t": 1797202655758, "outcome": "ok", "sec": 113, "peakMemMb": 1251, "avgCores": 1.0, "peakCores": 1.4, "cpuSec": 113.0 } ] } ] }
```

- **Who writes it.** `Add-NeedSample`, at the end of each attempt: in the queue loop (`Invoke-JobQueue`), and in `mq remote` for a direct run that has a class. One sample goes to
  the exact entry and one to the family entry of the machine the attempt ran on. A run on the controller itself is not measured.
- **Which samples count.** A measured peak, `sec` (the command's own seconds from the runner, else the attempt's) of 2 or more, and an outcome that counts: `ok` always;
  `failed` and `limit` only when their peak is above every one the entry holds (a test that fails in 6 s must not drag the figures of the 2-minute run down);
  `infra` and `stopped` never.
- **Limits.** An entry keeps at most `Window` (10) samples, none older than `MaxAgeDays` (30); an entry with none left goes. The store keeps at most `MaxEntries` (1000)
  entries, the least recently used first out (`used` is the last sample written to the entry), and stays under 1 MB.
- **Writing.** Under `needs.lock` (an exclusive open, tried every 50 ms for 2 s), through a temp file and a rename. No lock in time: the sample is dropped, never a failed job.
  Nothing in it throws.
- **Reading.** `Read-NeedStore <dir>`, cached by the file's write time and size, so a poll costs a stat. A file that cannot be used (not JSON, another schema) is renamed
  `needs.json.bad` with one warning per process; the class table applies, and the next write starts afresh.
