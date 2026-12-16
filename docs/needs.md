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

**Fallback chain (used by `Get-NeedEstimate`; the store deletes nothing for its age, so the estimate skips every sample older than `MaxAgeDays` itself; it is per machine, never across machines: a Windows commit and a macOS resident size are different measures):**
the exact key with 1 usable sample, then the family with 2, then the class table.

## The store

`<jobs dir>/needs.json`, schema `job-needs/1`:

```json
{ "schema": "job-needs/1", "seq": 42, "entries": [ { "machine": "builder", "kind": "exact", "key": "cargo test -p core --lib", "class": "unit",
  "used": 1797202655758, "usedN": 42, "samples": [ { "t": 1797202655758, "outcome": "ok", "sec": 113, "peakMemMb": 1251, "avgCores": 1.0, "peakCores": 1.4, "cpuSec": 113.0, "n": 42 } ] } ] }
```

`seq` is the store's **write counter**: every stored sample takes the next number under the lock, as its `n`, and the entry it goes to takes it as `usedN`. `t` and `used` are
clock times (epoch ms) kept for people and for readers; **the store decides nothing by them** (see Limits).

- **Who writes it.** `Add-NeedSample`, at the end of each attempt: in the queue loop (`Invoke-JobQueue`), and in `mq remote` for a direct run that has a class. One sample goes to
  the exact entry and one to the family entry of the machine the attempt ran on. A run on the controller itself is not measured.
- **Which samples count.** A measured peak, `sec` (the command's own seconds from the runner: a result with none, from an older worker, leaves no sample, because the
  attempt's stopwatch includes the sync and the wait for a slot) of 2 or more, and an outcome that counts: `ok` always;
  `failed` and `limit` only when their peak is above every one the entry holds (a test that fails in 6 s must not drag the figures of the 2-minute run down);
  `infra` and `stopped` never. A peak above **2 x the machine's memory** (the machines file's `MemGb`, else the probe's `MemTotalGb`: the queue, `mq remote` and the seed (`-Seed`, from the cached `probe-<name>.json`) pass `Get-MachineCapacity`'s) is a measuring error and is dropped with one warning
  line, so a junk 64 GB cannot make a command wait for an empty machine. A stored sample whose fields are not numbers (`"peakMemMb":"abc"`) or that has no time or no peak is dropped when its entry is written; it never stops a write.
- **Limits.** An entry keeps at most `Window` (10; at most 100, `NeedKey.Window`) samples. The store keeps at most `MaxEntries` (1000)
  entries, the least recently used first out (the lowest `usedN`: the entry whose last write is the oldest), and **at most `MaxBytes` (256 KB)**: a write that would pass it measures each
  entry once and keeps the most recently used ones down to 80% of the limit (so the next writes do not measure again). About 150 entries of 10 samples fill it; a store of short jobs holds
  the full 1000. **An entry is at most 16 KB:** that limit is for its text (the key, which is the command line, with the machine and class names): a key of about 16 KB or more cannot be learned
  (the sample is dropped with one warning). An entry whose samples make it longer (a store written with a larger `Window` by an older version) keeps its newest samples that fit, never nothing;
  `Window` 100 fits with a key up to about 3 KB, a longer key keeps fewer samples.
  **The write counter, not a clock, decides what the store keeps.** The window of an entry keeps the `Window` samples with the highest `n`; the cut to `MaxEntries` or to the size keeps
  the entries of the write first (a writer does not lose its own new key to a full store), then those with the highest `usedN`. A writer's clock can be wrong (a step forward or back, steady
  or alternating, a machine with a bad date); it changes the `t` of its samples and nothing else, so it can neither push real samples out of the window (ten writes a year ahead are the ten
  newest by `n`, and the ten after the correction push them out in turn) nor pin entries in the store (400 entries written a year ahead are older by `usedN` than any newer write). Nothing is
  deleted because of its age or its date. **Readers use the clock, and only to skip:** a sample older than `MaxAgeDays` (30) by the reader's own clock, or dated more than a day ahead of it,
  is not counted, so the estimate only ever counts samples of the last `MaxAgeDays` by the real age, whatever the file holds; such samples stay in the file until the counter pushes them out.
  The one age rule left is the seed's: an attempt older than `MaxAgeDays`, or more than a day ahead, by the writer's own clock is not imported (no reader would count it), and `-Seed` says how many attempts it left out and why.
  **A seed fills only commands and families the store has never learned; it never touches an entry that has runs.** For each seeded attempt and each of its targets (its exact entry, its family entry)
  the sample is added only when that entry is not in the store or holds no usable sample; otherwise it is skipped with "the store already has runs of this command" (exact) or "... of this family".
  An attempt counts as imported when any target took it. The check is made **under the lock** (`Add-NeedSamples`), so a live sample written while the seed waits for the lock counts. No date of a
  stored sample is compared with anything, so a clock that stepped can neither hide a live run nor let an old attempt over it, and a second import adds nothing. An attempt dated more than a day ahead
  of the seeding clock ("from the future by this clock: no reader would count it": it would take the window and be skipped by every reader) and one older than `MaxAgeDays` are not imported.
  Within one import each entry takes the newest `Window` attempts by their end, numbered oldest first. An entry a seed makes ranks below every other in the cut to `MaxEntries` or to the size.
  The count `-Seed` prints is of the samples whose entry survived that cut.
  **A counter at or above 9e15** (a hand edit: `usedN` 9223372036854775807, `n` 2^53+1) is not trusted: the write numbers the store again from 1 in the same order, so `seq` never overflows and readers keep ordering by `n`.
  Only the samples a reader can use are numbered; an unusable one that is kept (see below) loses a `n` that is no counter, and the renumber never throws on it.
  A sample that is not exactly the writer's shape (an unknown key in the place of a known one, a number at 9e15 or more, an outcome other than `ok`, `failed` or `limit`) is rebuilt when usable. An unusable one
  (no number, no time, no known outcome) is dropped when it is oversized (a text over 64 characters, a nested value) and otherwise when its own entry is written (readers skip it meanwhile).
  **The counter of an old file.** A file with no `seq` (an older version wrote it) is upgraded by the next write, once and with no loss: its samples get `n` in the order they are stored (oldest
  first), its entries get `usedN` in the order of their `used`, above every counter the file holds, and `seq` is at least the largest counter present (a counter edited down never goes back).
  A file an older version wrote may hold `swept` and `sweptAt` fields: they are ignored and the next write leaves them out.
  A lock that cannot be opened (no access) and any other failure of a write are warned once too: the sample is lost, the queue goes on. So is a `needs.lock` that stays held for the whole wait
  (`needs.lock busy for 2 s`: a process that hangs holds it): the sample is dropped, and learning waits until the lock is free. A `needs.json` another program holds open without sharing is warned too
  (`held by another program: the sample is dropped`); the file is left as it is.
- **Cost.** One write reads and writes at most 256 KB (JSON through `System.Web.Extensions`' serializer on Windows PowerShell 5.1, `ConvertFrom-Json` elsewhere) and trims
  only the entries of its sample; no other entry is looked at. **Measured in a fresh process per write, as a job's end runs it** (a Windows worker like `builder`, PS 5.1; `test/needs.test.ps1` prints them), 256 KB store: **87-108 ms
  under the lock** (200 KB: 87-90 ms; 256 KB, which also cuts the store to 80%: 98-108 ms), and 340-390 ms from the call to its return, because the first run of every
  step (loading the serializer's assembly, compiling the functions) is paid once per process, **before** the lock (`Initialize-NeedWriter`). Eight such processes released
  together on a 256 KB store all store their sample (the last one returns after 1.2 s, the lock wait 2 s is not reached). PowerShell 7 reads the file with `ConvertFrom-Json -AsHashtable`
  (the same shapes as the serializer's), so an entry and a sample of the writer's own shape are kept as they are there too; `test/needs.test.ps1` checks the time under the lock (330 ms or less for a
  205 KB store, so six writers fit the 2 s wait) and six writers at once under each interpreter it finds (`pwsh` when it is on the PATH, else it says it skipped it). History: [history.md](history.md#the-needs-writers-fallback-before-round-4).
  In one process that writes again and again (the tests): 30-55 ms at the size limit, 90-150 ms for the one write that cuts a 1 MB store to the limit, about 200-240 ms
  for a write that checks nothing but its own entries. The store stays one file (not one append-only file per key): one read, one rename, and a cut that sees every entry.
- **Writing.** Under `needs.lock` (an exclusive open, tried every 50 ms for 2 s), through a temp file and a rename (3 tries, 20 ms apart, when a holder that shares no Delete
  blocks it); the stale `needs.json.<pid>.tmp` of a dead writer are deleted under the lock. The serializer's assembly is loaded **before** the lock is taken. The fast
  writer is used on Windows PowerShell 5.1 only (`PSEdition` Desktop); `$script:NeedLastWriter` says which one made the last text (`fast` or `fallback`), and the tests assert
  `fast` there. No lock in time: the sample is dropped, never a failed job. Nothing in it throws. **A store that exists but cannot be read (held open, no access)
  is never written**: the sample is dropped and the file stays as it is. Only a file that is not a store at all (not JSON, no `schema`, `entries` not a list) is moved to
  `needs.json.bad` (an older `.bad` is replaced), by the holder of the lock, and the store starts afresh; when the move itself fails (the `.bad` is held open, no access) the sample is
  dropped with a warning that names the error, and the next write tries again. **The writer and the reader parse the file the same way** (on Windows PowerShell 5.1 the
  `System.Web.Extensions` serializer, elsewhere `ConvertFrom-Json`), so a file one accepts the other accepts: a key that differs only in case (`"class"` and `"Class"`) is read, and the
  write keeps only the known keys of every entry and sample it rebuilds.
- **Reading.** `Read-NeedStore <dir>`, cached by the file's write time and size, so a poll costs a stat. The newest `Window` samples of a reader are by `n` when every sample has one, else by `t`. A reader takes no lock and **never changes a file**. It opens the
  file with every share (Read, Write, Delete), so it never makes a writer's rename fail. A file that is busy or missing at the instant of a rename (4 tries, 20 ms apart; a
  store this process read before is looked for 3 times before it counts as gone) answers with **the last store this process read**; a store it never read is `$null`.
  It answers `$null` (the class table applies), with one warning per process, for a file that is not JSON or of a schema it does not know. **A schema `job-needs/<n>` other
  than 1 (a newer controller sharing the folder) is read-only for this code: not renamed, not written, its samples dropped.**
- **Where the jobs folder is.** `Get-JobsDir`: `MQ_JOBS_DIR`, else `machine-queue` under the temp folder (`%TEMP%` on Windows). Disk cleaners and `Storage Sense` may clear
  it, and the store with it; the store is a cache of what was measured, so it starts again, but set `MQ_JOBS_DIR` to a folder that is kept (for example under
  `%LOCALAPPDATA%`) to keep the history across cleanups. The default is not moved here: the queue's tickets live in the same folder.
