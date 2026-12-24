# The job journal

Every job that `mq job` or `mq remote` runs leaves one JSON file, so a monitor can show where each job ran, why, and how it ended. The writers are
`lib/job-journal.ps1`; the reader behind `mq job -History` is `lib/job-journal-history.ps1`. The schema is `job-journal/1`, and **a reader outside this repo (the
machine monitor) depends on it**: a field is only ever added as an optional one, and `test/fixtures/journal-100` (with its `expected.json`) is pinned by a hash that the
monitor's tests pin too. Names in this page are invented: machines `builder` and `mini`, the controller `desktop`, project `app`.

## Where and how

- One file per job, `<jobs dir>/journal/<id>.json` (`MQ_JOURNAL_DIR` overrides the folder). The id is the queue ticket's id (`yyyyMMddHHmmssfff-<pid>-<hex>`) and matches
  `^[A-Za-z0-9._-]{1,80}$`.
- The file is one compact line of JSON, UTF-8 without a BOM, at most 16 KB (the attempts in the middle go first when a job retried very often), written whole: a temp file,
  then `File.Replace`. A reader never sees half a file. Only the process that owns the job writes it.
- The cap is the newest 100 finished entries; a live entry is never deleted. A file that is no entry (another schema, cut off) and older than a day is deleted too.
- **A journal never fails or delays a job.** Every function catches. The first error of a process prints one line, `job: journal: <error>` (`remote: journal: ...` for
  `mq remote`). A lasting error (no folder, a file where the folder should be, no access, a full disk) switches the journal off for that process; a file that is busy
  skips one save, and the third busy save in a row switches it off (a job pays at most 3 x 200 ms). The queue loop guards its calls to the journal on top of that, so a
  replaced or broken journal function costs the job nothing.
- Times are epoch milliseconds from the controller's clock.

## The entry

```json
{
  "schema": "job-journal/1",
  "id": "20261213140211123-4242-a3f",
  "parent": null,
  "kind": "test",
  "label": "cargo test -p core state::",
  "command": "cargo test -p core state:: -- --test-threads 4",
  "class": "test",
  "project": "app",
  "worktree": "app-wt-docs",
  "origin": { "machine": "desktop", "pid": 4242, "pidStart": 1765634531000 },
  "owner": { "pid": 4242, "pidStart": 1765634531000 },
  "state": "running",
  "wait": null,
  "placement": { "kind": "fastest", "machine": "builder", "preferred": "builder",
                 "reason": "fastest free", "skipped": [{ "machine": "mini", "why": "busy flag" }] },
  "times": { "requested": 1765634531100, "started": 1765634571400, "ended": null },
  "attempts": [
    { "n": 1, "machine": "mini", "started": 1765634540000, "ended": 1765634552000, "outcome": "infra",
      "exit": 3, "reason": "push failed", "runId": "20261213-140220-9c1d", "log": "C:\\Temp\\machine-queue\\remote-logs\\mini-20261213-140220-9c1d.log",
      "link": ["20261213-140220-9c1d"] },
    { "n": 2, "machine": "builder", "started": 1765634571400, "ended": null, "outcome": "running",
      "runId": "20261213-140251-77ab", "link": ["20261213-140251-77ab"], "threads": 16 }
  ],
  "exit": null,
  "outcome": null,
  "updated": 1765634575000
}
```

| Field | Rule |
|---|---|
| `schema` | `"job-journal/1"`. A reader skips other values. |
| `parent` | The id of a group entry (a caller that runs several jobs) or `null`. A group entry has `kind: "group"` and no attempts of its own. |
| `kind` | `test`, `build`, `run`, `group`, or any word of at most 20 characters. From the command (`test`, `nextest`, `checks.ps1`, `.test.` give `test`; `build`, `check`, `clippy`, `fmt`, `doc` give `build`), else from the class: the ranking's optional `Kinds` table (`Kinds = @{ 'smoke' = 'test' }`), else the class name (`build` or `release` in it: `build`; `test`, `gate`, `timing`, `window`, `stress`, `portable`, `check`, `lint` in it: `test`), else `run`. |
| `label`, `command` | `label`: the first 6 words of the command plus the test filter of a `cargo test`, at most 200 characters; `command`: at most 1500. `cmdKind`: optional, set only when the command was cut: the `Match` of the limit rule the whole command fires ('' = none; the run statistics' kind, [placement](scheduler/placement.md)); a reader classifies an uncut command itself. |
| `class`, `project`, `worktree` | Free text of at most 40, 80 and 80 characters. `project` is the project config's `Name`. `worktree` is a label (the folder's name). |
| `worktreeKey` | Optional, at most 80 characters: the worktree's key (the name the leases carry as `worktree`), set by a direct run (`mq remote`) and by the queue. An adopted run has none (read as `''`). `mq remote -Attach` gives the re-adopted run's lease this key, so the lease names the run's worktree and not the attacher's. |
| `origin` | The controller's name (`Dispatcher.Name`, default `desktop`) and the dispatching process. `pidStart` is epoch ms; it lets a reader detect pid reuse. |
| `owner` | The process that writes the file now. It differs from `origin` only after adoption (`mq remote -Attach`). |
| `state` | `queued`, `waiting` (queued with a known reason in `wait`), `running`, `done`, `failed` or `stopped`. |
| `wait` | `{ since, position, of, machines: [{ machine, why, downSince? }] }`. `why` is short text: `busy flag`, `cpu 85 %`, `unreachable`, `full: 4 GB free, needs 6`, `full: 8 threads free, needs 16`, `full: 4 of 4 jobs`, `exclusive job there`, `waits for the machine to empty`, `waits for a fresh probe`, `a heavy run is there`, `a run no lease explains is there`, `held for <worktree>`, `disabled: <reason>`, `slot taken`. `downSince` is epoch ms. |
| `placement.kind` | `fastest` (the best score among the free capable machines), `only` (the class has one machine that is not a fallback), `pinned` (`-Machine`), `fallback` (a `Fallback` dispatcher entry after the others were unreachable for `FallbackSeconds`), `split` (the dispatcher's `Split` entry: the others were full or held and the estimated wait was over `SplitWaitMinutes`; the reason reads `builder wait ~75 min > 60: desktop`), `owner` (`-Local`), `direct` (a client that does no placement: `mq remote`), `fixed` (a class of the dispatcher alone). |
| `placement.preferred` | The class's first-choice machine (the lowest `Run + Sync` among the entries that are not fallbacks). |
| `placement.reason`, `skipped` | One readable line; `skipped` lists the machines passed over and why. |
| `placement.need`, `placement.room` | Optional. `need`: what the job reserved, `{ memGb, threads, exclusive, whole? }` (`whole: true` only when a need that is no exclusive class took the whole machine: cut to the room, or above what the empty machine shows free as an idle OS's shortfall; it ran with no memory floor). `room`: the chosen machine's room before this job, `{ memGb, threads, jobs, cap, memFreeGb }`. Unknown values are left out. |
| `attempts[]` | One item per try. `outcome`: `running`, `ok`, `failed`, `limit` (the time limit ran out, or the hang rule ended the command), `infra` (the infrastructure ended it: the job moves or retries), `abandoned` (the attempt was given back before the command started, `reason` `requeued: <why>`, no `exit`: no outage) or `stopped`. `link`: 0 to 4 strings of 6 to 120 characters. Optional: `threads` (the thread grant), `peakMemMb` (the command's peak memory in MB as the runner measured it), `peakCores`, `avgCores` and `cpuSec` (the largest 10 s average, the average over the run and the total CPU seconds of the command's tree, from the runner's usage line ([transport/limits-and-usage.md](transport/limits-and-usage.md#usage)); each only when measured, so never 0, rounded to 2 decimals), `reason` (200 characters), `log` (the controller's copy of the run's log). |
| `exit`, `outcome` | Set when the job ends. `outcome`: `ok`, `failed`, `limit`, `infra` (every capable machine dropped it, none can ever take it, a machine stayed unreachable, or an attempt gave no result), `stopped` (Ctrl+C, killed, swept, or stopped by hand with exit 130; an error that escaped the queue loop also ends it as `stopped`, with the error's message as the entry's `reason`). |
| `reason` | Optional, 200 characters: why the job ended, set whenever it ends with a reason, whether an attempt ran or not (a job with no attempt has no other place for it): `waited N s without a turn (limit L s): <machine>: <why>`, `no machine can take class <c>: ...`, `<machines> blocked for N s (...)`, `cannot write queue state: ...`, the message of an error that escaped the loop. The last attempt's own `reason` is separate. |
| `expect` | Optional, only ever `"fail"`: a fail-first run (`mq job -FailFirst`, new tests against the old code), so its failure is expected. `outcome` stays what it is. |
| `updated` | Epoch ms of the last write. |

**Outcome from an exit code** (`Get-JournalOutcome`): infrastructure is `infra`; 124 with the reason `time limit N s`, `no output for N s` or `hung: no CPU for N s (...)` is
`limit` (a command that exits 124 by itself is `failed`); 130 with `stopped by hand ...` is `stopped`; 0 is `ok`; the rest is `failed`.

## Who writes what

- `mq job`: one entry per job, made when the job queues (`New-JournalEntry`, state `queued`), saved when it waits (`Set-JournalWait`, at most every 5 s and when the reasons
  change), takes a slot (`Set-JournalPlacement`, `Add-JournalAttempt`), ends an attempt (`Close-JournalAttempt`) and ends (`Complete-JournalEntry`, which then prunes).
  Its `mq remote` attempts get `-Journal <id> -RunId <id>`, so the poller writes none of its own.
- `mq remote` run by hand: one entry, placement `direct`, one attempt linked to the run. `-Attach <run id>` adopts the entry of a run whose dispatcher is gone, or makes a
  `direct` entry marked `adopted`. The owner check and the write that takes the entry are one step under `resume.lock` in the journal folder (held for at most 5 s: a lock not
  got gives no entry), so two attachers of one run cannot both take it.
- `lib/hidden-run.js`: a command run through the dispatcher wrapper by hand writes a one-attempt entry (kind `run`, class = the dispatcher's name) unless it is the queue's own
  (`--journal <id>`) or starts a script that journals itself.
- **The sweep.** A live entry whose owner process is gone and that was not written for 10 minutes (`MQ_JOURNAL_SWEEP_SECONDS`) is finished as `stopped`, reason
  `dispatcher gone` on its running attempt. `mq job` and `mq remote` sweep before they start. The entry is read again just before the write, so one that was adopted or
  written meanwhile is left alone. A file that is no whole JSON object (empty, cut off, not JSON) is named in one `WARNING` line and set aside as `<name>.bad` by the sweep and by the
  `-History` reader (the prune deletes `.bad` files after a week). "Gone" means the pid is dead, or alive with a start time more than 30 s away from the recorded one (a reused pid).

## `mq job -History`

`mq job -History [-Machine m] [-Class c]` prints where the last 100 finished jobs (and every live one) ran: per machine the jobs, the busy time, how many ran as a fallback or
a split or with `-Local`, how many failed and how many ended in infrastructure; per class its preferred machine, how many ran there, where the others ran, the median wait. With
`-FailFirst` runs in the window it adds a line about them. The monitor repeats the counting rules below.

### The counting rules

- The window is the newest 100 finished entries (by `times.ended`) plus the live ones. Only leaf entries (`kind` is not `group`) count; a group entry counts as a gate.
- A finished job is on the machine of its last attempt; a live one on the machine of its running attempt. One on no machine is `nowhere` when finished (and counted, the infra
  ones among them) and `waiting` when live.
- Busy time is the sum of the durations of the attempts that have ended, infra attempts included. A failure is outcome `failed` or `limit`, except a fail-first run that
  `failed` (expected); `infra` is counted on its own.
- `medianWaitMs` is the median of `times.started - times.requested` over the entries that started.

`mq job -History -Needs [-Machine m] [-Class c]` reads `attempts[].peakMemMb` of the window (finished attempts only: `ok`, `failed`, `limit`) and prints per class and machine the
runs and the p50, p90 and maximum in GB next to the ranking's value for the class (`Needs.<class>.MemGb`, a machine entry's `MemGb`, or `Jobs.Default.MemGb`), with a suggestion
(`raise <key> to N GB`, the maximum rounded up to a whole GB) where the maximum is more than 20 % above it: the learned estimate reserves for the heaviest run, so the suggestion does too (the p90 column is for reading only). The metric is `commit` on Windows and `rss` on macOS. It writes nothing.

## Environment

| Variable | Meaning |
|---|---|
| `MQ_JOURNAL_DIR` | the journal folder (default `<jobs dir>/journal`) |
| `MQ_JOURNAL_SWEEP_SECONDS` | the age at which a live entry of a gone owner is swept (default 600) |
