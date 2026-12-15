# Measured needs

What the queue measures about each job, and the store it keeps it in. The store feeds the estimate of what a job reserves next ([scheduler.md](scheduler.md#learned-reservations): `Get-NeedEstimate`,
`Get-TicketNeed`); with no samples, or `Jobs.Learn.Enabled = $false`, the class table decides as before. The code is `lib/job-needs.ps1` (the key, the store, the estimate) and `lib/presets/cargo.ps1`
(`Get-CargoNeedKey`); what a runner measures is in [transport/limits-and-usage.md](transport/limits-and-usage.md#usage). Names here are invented.

## The learning key

`Get-NeedKey($Command, $Class, $Machine, $Config)` gives `@{ Exact; Family }`. The same job started from another worktree, with another `--target-dir` or through a
wrapper script keeps one history.

**Exact key**, in this order:

1. **Wrappers.** A script of the project's `NeedKey.Wrappers` (matched by file name, any case, also behind an interpreter, also one inside another) only runs the rest
   of the line: the key is the inner command. A wrapper with nothing after it stays in the key.
2. **Interpreter.** `powershell`, `powershell.exe` and `pwsh` are `powershell`; `-NoProfile`, `-NoLogo`, `-NonInteractive` and `-ExecutionPolicy <v>` are dropped, also
   as `-ep`, any abbreviation of at least 3 characters (`-ex`, `-exe`, ...) and the `-ExecutionPolicy:<v>` form. `bash`, `/bin/bash` and Git's `bash.exe` are `bash`.
   **A command line that is only text keeps no text:** `-EncodedCommand <text>` (also `-enc`, `-e`), `-Command <text>` (also `-c`, `-co`, ...) and `bash -c <text>` (also
   `-lc`, `-o pipefail -c`) become `<flag> #<12 hex of the SHA-256 of the text>` (`powershell -Command #1a2b3c4d5e6f`, `bash -c #...`), and have no family: two such commands
   are different work, and the text may hold anything.
3. **Paths.** `\` is `/`; a leading `./` goes; a path inside the worktree is relative to it; the worktree's name inside an *absolute* path (`E:/o/app-wt-a/r`, `/o/app-wt-a/r`,
   `~/app-wt-a/r`, also after `--opt=`) is `{wt}`; a relative path keeps its name (`crates/core/run.sh` in a worktree called `core`). A word that is not a path keeps its
   name (`-p core` stays). The home folder (`$HOME` of the controller, or the project's `NeedKey` config's `Home`), `%USERPROFILE%` and `$HOME` are `~`, so the key does not
   carry the owner's name. On a Windows worker a script path (`.ps1 .sh .js .mjs .cjs .py .cmd .bat`) is lowercased.
4. **Presets.** The cargo preset drops `--target-dir`, `--color`, `--message-format`, `-q`, `-v` (and the long forms), `-j`/`--jobs` and `--no-fail-fast`, before a `--` only
   (after it they are the test binary's), and writes `-r` as `--release`. It keeps the profile, `--features`, `--manifest-path`, `--target`, `--exclude`, the target selectors and
   the filters. Without the preset in the project's `Presets` nothing is dropped.
5. The words joined by single spaces.

**Family key:** a cargo command is `cargo [+toolchain] [xwin] <sub> [<word>] <-p packages sorted | --workspace> [--exclude names sorted] <selectors> [--manifest-path <p>]
[--target <t>] <profile>`: the selectors are `--lib --bins --bin <n> --test <n> --tests --doc --benches --bench <n> --examples --example <n> --all-targets --no-run`
(names sorted), the profile `--release` or `--profile <p>`; no features, no filters, nothing after a `--`. `<word>` is only for a subcommand that is not one of cargo's own
(`nextest`, `xtask`, `miri`, ...): the first word after it that is not a flag, so `cargo nextest run` and `cargo nextest list` are two families. Names sort by ordinal
comparison, so `-p Foo` and `-p foo` are different. Any other command is the interpreter plus its first script path, or the bare executable.

A test filter changes the exact key only (`cargo test -p core --lib probe::` and `... --lib` differ by minutes and gigabytes); `--release` (or `-r`), `--target`,
`--manifest-path` and `--exclude` change both.

**What a key still holds:** the words of the command, so an absolute path outside the worktree and the home folder (`node d:/private/tool.js`) and any argument of a script
are in it as written. The store is a file in the jobs folder and is never sent anywhere; do not publish it.

| Command | Exact | Family |
|---|---|---|
| `powershell -NoProfile -ExecutionPolicy Bypass -File test\Queue.test.ps1` | `powershell -File test/queue.test.ps1` | `powershell test/queue.test.ps1` |
| `cargo test -p core --lib --no-fail-fast probe::` | `cargo test -p core --lib probe::` | `cargo test -p core --lib` |
| `cargo clippy --workspace --tests --target-dir target\dev` | `cargo clippy --workspace --tests` | same |
| `run-in-session.ps1 cargo test -p ui --test window` (a configured wrapper) | `cargo test -p ui --test window` | same |
| `cargo build -r --manifest-path crates\a\Cargo.toml` | `cargo build --release --manifest-path crates/a/Cargo.toml` | `cargo build --manifest-path crates/a/Cargo.toml --release` |
| `cargo nextest run -p core` | `cargo nextest run -p core` | same (`nextest list` is another family) |
| `bash -c "make all"` | `bash -c #<12 hex>` | none |

**Fallback chain (used by `Get-NeedEstimate`; the store's own age-out runs hourly and only on a write, so the estimate drops every sample older than `MaxAgeDays` itself; it is per machine, never across machines: a Windows commit and a macOS resident size are different measures):**
the exact key with 1 usable sample, then the family with 2, then the class table.

## The store

`<jobs dir>/needs.json`, schema `job-needs/1`:

```json
{ "schema": "job-needs/1", "entries": [ { "machine": "builder", "kind": "exact", "key": "cargo test -p core --lib", "class": "unit",
  "used": 1797202655758, "samples": [ { "t": 1797202655758, "outcome": "ok", "sec": 113, "peakMemMb": 1251, "avgCores": 1.0, "peakCores": 1.4, "cpuSec": 113.0 } ] } ] }
```

- **Who writes it.** `Add-NeedSample`, at the end of each attempt: in the queue loop (`Invoke-JobQueue`), and in `mq remote` for a direct run that has a class. One sample goes to
  the exact entry and one to the family entry of the machine the attempt ran on. A run on the controller itself is not measured.
- **Which samples count.** A measured peak, `sec` (the command's own seconds from the runner: a result with none, from an older worker, leaves no sample, because the
  attempt's stopwatch includes the sync and the wait for a slot) of 2 or more, and an outcome that counts: `ok` always;
  `failed` and `limit` only when their peak is above every one the entry holds (a test that fails in 6 s must not drag the figures of the 2-minute run down);
  `infra` and `stopped` never. A peak above **2 x the machine's memory** (the machines file's `MemGb`, else the probe's `MemTotalGb`: the queue, `mq remote` and the seed (`-Seed`, from the cached `probe-<name>.json`) pass `Get-MachineCapacity`'s) is a measuring error and is dropped with one warning
  line, so a junk 64 GB cannot make a command wait for an empty machine. A stored sample whose fields are not numbers (`"peakMemMb":"abc"`) or that has no time or no peak is dropped when its entry is written or
  swept; it never stops a write.
- **Limits.** An entry keeps at most `Window` (10) samples, none older than `MaxAgeDays` (30); an entry with none left goes. The store keeps at most `MaxEntries` (1000)
  entries, the least recently used first out (`used` is the last sample written to the entry), and **at most `MaxBytes` (256 KB)**: a write that would pass it measures each
  entry once and keeps the most recently used ones down to 80% of the limit (so the next writes do not measure again). An entry over 16 KB (a command line of that size) is
  never stored. About 150 entries of 10 samples fill it; a store of short jobs holds the full 1000.
  The age rules and the sweep run on the **writer's clock**, not the sample's time (`Clock` of the sample; the seed, whose attempts are old, passes the real one): an old seeded attempt cannot age
  out newer samples. A writer whose clock is more than a day behind the store (a sample of an entry it writes, or the `swept` stamp, is further ahead) never sweeps the store for it: in the entries it writes it drops the samples dated past its day
  (one warning names them and the clock), stores its new sample, and leaves every other entry as it is, so a key that a forward step of the clock poisoned heals when it is written and the loss is that one key's
  history. The `swept` stamp is brought down to the writer's clock when it is more than a day ahead; the sweep (once an hour) drops samples by age and window only, never for their date.
  A key written while the clock was more than `MaxAgeDays` **behind** keeps its new sample only until the clock is corrected: that sample is then older than `MaxAgeDays` and ages out, so
  the key loses its history (the warning `the clock is behind the store` says so).
  **The store has an age clock of its own: the `swept` stamp, which moves at most one day per sweep.** The age rules use `min(writer's clock, stamp + 1 day)` as "now", and a sweep (due once an hour
  of the writer's clock; the file's `sweptAt` is the writer's clock at the last one) leaves that value as the stamp. So a clock that jumped ahead, by 25 days or by 40, ages the store one day
  per hour of writes, never all at once, and a store idle for weeks catches up the same way; a stamp that is more than `MaxAgeDays` behind the writer's clock warns once (`the store is N days behind this clock`).
  No sample is dropped for its age until its real age says so, and readers filter by the real age anyway; the cost of a wrong clock that stays wrong for days is that old samples stay in the file that long.
  A `used` stamp past the writer's day (written under such a clock) counts as now when the entries are cut to `MaxEntries`, and the sweep brings it down to now; in that cut the entries of the write
  come first, whatever their `used`, so a writer whose clock is a little behind does not lose its own new key to a full store.
  A lock that cannot be opened (no access) and any other failure of a write are warned once too: the sample is lost, the queue goes on. So is a `needs.lock` that stays held for the whole wait
  (`needs.lock busy for 2 s`: a process that hangs holds it): the sample is dropped, and learning waits until the lock is free.
  **The age limit is not a promise to readers.** The age of samples is checked for the entries a write touches, and over the whole store only once an hour (the sweep
  runs on a write, never on a read), so the file may hold samples older than `MaxAgeDays` (an entry nobody ran for weeks, until the next sweep): **a reader filters by
  age itself.**
- **Cost.** One write reads and writes at most 256 KB (JSON through `System.Web.Extensions`' serializer on Windows PowerShell 5.1, `ConvertFrom-Json` elsewhere), trims
  only the entries of its sample, and checks the age of every other entry once an hour (the `swept` and `sweptAt` stamps, epoch ms, in the file; a file without them is swept at its next
  write). **Measured in a fresh process per write, as a job's end runs it** (a Windows worker like `builder`, PS 5.1; `test/needs.test.ps1` prints them), 256 KB store, no sweep due: **87-108 ms
  under the lock** (200 KB: 87-90 ms; 256 KB, which also cuts the store to 80%: 98-108 ms), and 340-390 ms from the call to its return, because the first run of every
  step (loading the serializer's assembly, compiling the functions) is paid once per process, **before** the lock (`Initialize-NeedWriter`). Eight such processes released
  together on a 256 KB store all store their sample (the last one returns after 1.2 s, the lock wait 2 s is not reached). Before this fix every write threw in the fast
  serializer (a PSObject wrapper in the model) and fell back to `ConvertTo-Json`: 200-460 ms under the lock in a fresh process, and samples lost with about 8 writers.
  In one process that writes again and again (the tests): 30-55 ms at the size limit, 90-150 ms for the one write that cuts a 1 MB store to the limit, about 200-240 ms
  for the first write of an older store that has no stamp. The store stays one file (not one append-only file per key): one read, one rename, and a cut that sees every entry.
- **Writing.** Under `needs.lock` (an exclusive open, tried every 50 ms for 2 s), through a temp file and a rename (3 tries, 20 ms apart, when a holder that shares no Delete
  blocks it); the stale `needs.json.<pid>.tmp` of a dead writer are deleted under the lock. The serializer's assembly is loaded **before** the lock is taken. The fast
  writer is used on Windows PowerShell 5.1 only (`PSEdition` Desktop); `$script:NeedLastWriter` says which one made the last text (`fast` or `fallback`), and the tests assert
  `fast` there. No lock in time: the sample is dropped, never a failed job. Nothing in it throws. **A store that exists but cannot be read (held open, no access)
  is never written**: the sample is dropped and the file stays as it is. Only a file that is not a store at all (not JSON, no `schema`, `entries` not a list) is moved to
  `needs.json.bad` (an older `.bad` is replaced), by the holder of the lock, and the store starts afresh.
- **Reading.** `Read-NeedStore <dir>`, cached by the file's write time and size, so a poll costs a stat. A reader takes no lock and **never changes a file**. It opens the
  file with every share (Read, Write, Delete), so it never makes a writer's rename fail. A file that is busy or missing at the instant of a rename (4 tries, 20 ms apart; a
  store this process read before is looked for 3 times before it counts as gone) answers with **the last store this process read**; a store it never read is `$null`.
  It answers `$null` (the class table applies), with one warning per process, for a file that is not JSON or of a schema it does not know. **A schema `job-needs/<n>` other
  than 1 (a newer controller sharing the folder) is read-only for this code: not renamed, not written, its samples dropped.**
- **Where the jobs folder is.** `Get-JobsDir`: `MQ_JOBS_DIR`, else `machine-queue` under the temp folder (`%TEMP%` on Windows). Disk cleaners and `Storage Sense` may clear
  it, and the store with it; the store is a cache of what was measured, so it starts again, but set `MQ_JOBS_DIR` to a folder that is kept (for example under
  `%LOCALAPPDATA%`) to keep the history across cleanups. The default is not moved here: the queue's tickets live in the same folder.
