# Fixture journal-100

A job journal (`job-journal/1`, [docs/journal.md](../../../docs/journal.md)) with invented names: machines
`builder`, `mini` and `main` (the origin), classes `compile`, `heavy-test`, `portable-test`, `gate`, `bash-test`.
100 finished entries (96 jobs, 4 `gate` group entries) and 3 live ones (2 running, 1 waiting). Every entry is one
`<id>.json` file as the writers print it.

`expected.json` is the table of counts the counting rules of [docs/journal.md](../../../docs/journal.md) give for it. Two tests
assert it: `test/job-journal.test.ps1` (`mq job -History`'s code) and the machine monitor's journal-model test, so the two
implementations cannot drift. Keep both stable: change an entry only with `expected.json`, and tell the other repo.

Rules the table follows (the header of `lib/job-journal-history.ps1` has them in full):

- The window is the newest 100 finished entries plus the live ones; only leaf entries count (a `group` entry is a gate).
- A finished leaf is on the machine of its last attempt; a live one on the machine of its running attempt (outcome `running`, no end time).
  One on no machine is `nowhere` when finished (3 entries: infra, no machine left; `window.nowhere`, and `nowhere` per class) and
  `waiting` when live (`window.waiting`: 1).
- The monitor repo keeps the same folder; both pin its SHA-256 (`FIXTURE_SHA256` in `job-journal.test.ps1`: every `*.json`, ordinal name
  order, each as name, NUL, LF text, NUL; READMEs excluded). `expected.json` is the monitor's copy.
- Busy time sums the attempts that have ended, infra attempts included (`infraMs` is their part); a live attempt adds none.
- `fallbacks` is `placement.kind` `fallback`, `owner` is `-Local`; `failures` is outcome `failed` or `limit`, `infra` is outcome `infra`.
- By class: `total` = entries that ran somewhere, `ranThere` = those that ran on the class's `preferred` machine,
  `elsewhere` = the others by machine, `medianWaitMs` = median of `times.started - times.requested` (two middle values: the mean, rounded down).
