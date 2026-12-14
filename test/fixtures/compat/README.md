# Compat fixtures

Files in the shape the extraction base writes (the release this repository was moved from: `job-queue.ps1`, `agent.ps1`, `runner.ps1`), with invented
names. They were written from that code, field by field, not captured from a live run. `test/compat.test.ps1` reads them with this repository's code, so
old and new controllers can share one worker and one jobs folder during an update.

| Folder | What | Written by (extraction base) |
|---|---|---|
| `queue/<id>.json` | a ticket of a waiting job | `New-Ticket` |
| `lease/builder-1.lease` | a lease that is held (its holder's pid and start are named) | `Open-Lease` |
| `lease/builder-2.lease` | a lease that was given back (`closed`) | `Close-Lease` |
| `run/<id>/` | a run folder: `job.json`, `pid`, `state`, `heartbeat`, `polled`, `log`, `exit`, `infra`, `peak`, `claim` | the runner and the agent |

The four runs: `a1b2` ended with exit 0 and a peak of 412 MB; `c3d4` was ended by the hang rule (exit 124, reason `hung: no CPU for 600 s ...`);
`e5f6` was stopped by hand (exit 130); `0707` has no `exit` and its runner's pid does not exist any more (a runner that died).

The `job.json` files carry the fields of the base (`cargoBuildJobs`, `testThreads`) and no `prefix`: a job file of before the prefix existed.
