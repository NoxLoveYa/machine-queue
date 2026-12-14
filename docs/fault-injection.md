# The fault-injection suite

The release gate's stall and crash list as tests: `test/fault.test.ps1` (the controller and a Windows worker, run on a Windows machine) and `test/fault-mac.test.sh`
(a macOS worker). Every audit round runs both; both must pass before a release. One deterministic test per item, no fixed sleeps: each wait is on an event (a file, an
exit, a process) with a bound, and a fault is injected by a fake clock, a file that refuses new files, a killed pid or the one test hook below.

## KNOWN-FAIL list

A check that fails today and is not the suite's bug is listed here with one line of cause. The suite prints it as `KNOWN-FAIL <id>` apart from the passes and does not fail on it;
a listed id that passes fails the suite as `XPASS` (the list is stale: delete the line). `-Release` makes the suite exit 5 while the list is not empty. Format of a line:
`- KNOWN-FAIL <id>: <cause>`.

- KNOWN-FAIL F07b: a job whose lease folder refuses new files waits for ever ("slot taken"): `Enter-AdmitLock` swallows the error, so no failure and no reason ever come (`lib/job-queue.ps1`).
- KNOWN-FAIL F07b-reason: the same: nothing says that the lease could not be written.
- KNOWN-FAIL F07w-clean: a start refused by a full disk leaves an empty run folder with no `exit`; `prepare` only drops finished runs, so such folders pile up.
- KNOWN-FAIL F08-ticket-reason: a truncated, invalid or empty ticket file is skipped by `Get-Tickets` without a word and never removed or set aside.
- KNOWN-FAIL F08-journal-reason: a corrupt journal entry is skipped without a word and never set aside.
- KNOWN-FAIL F08-run-exit: an `exit` file that is not a number is relayed by the agent's poll; `Read-PollLine` casts it to int and `mq remote -Attach` dies with exit 1 and no result file.
- KNOWN-FAIL F08m-line-exit: macOS: the same, `agent.sh poll` relays a non-numeric `exit` file as the exit field.
- KNOWN-FAIL F09-lease-closed: `Get-ClosedLeases` has no upper bound: a closed lease stamped in the future (the clock stepped back) counts as recently closed until the clock catches up.
- KNOWN-FAIL F02m-orphan: macOS: a runner killed with SIGKILL leaves its command running; a stop of the run (runner gone) kills nothing, so the command lives until it ends by itself (Windows ends it with the job object).
- KNOWN-FAIL F07m-claim: macOS: `start` in an unwritable run folder fails its `mkdir claim`, reads that as "claimed by an earlier start", waits 45 s and gives that wrong reason.

## Running

```
powershell -NoProfile -File test\fault.test.ps1 [-Only F01,F06] [-Release]      # Windows: about 10 minutes
bash test/fault-mac.test.sh [F02 F05 ...]                                         # macOS: about 3 minutes
```

Through the queue (never by hand on the controller): `mq job -- powershell -NoProfile -File test\fault.test.ps1` and `mq job -- bash test/fault-mac.test.sh` (class `fault` /
`shell-fault` of `dev/ranking.psd1`). `test/run.ps1` and `test/run.sh` skip these two unless `-Fault` / `FAULT=1` is given: they start real processes and take minutes.

## The items

| Id | Item | Where | What it shows |
|---|---|---|---|
| F01a F01b F01c | killed dispatcher | `queue-faults.ps1`, `remote-faults.ps1` | A killed `mq job` mid-wait (its ticket is swept, the next jobs are placed, its journal entry becomes `stopped`) and mid-run (the lease goes with the process; with a real run its runner ends the run when nobody polls) |
| F02 | killed runner | `remote-faults.ps1`, Mac | The poller ends the run as infrastructure (heartbeat lost) within its bound, the lease is freed, the command is gone, the next job runs |
| F03a F03b | killed agent call / ssh session | `remote-faults.ps1`, Mac | Calls killed mid-poll: the poller asks again, one run, one runner, the command's own exit code, no lease left. Mac: a repeated `start` makes no second runner |
| F04 | killed monitor | `queue-faults.ps1` | The queue's code holds no monitor port, HTTP client or socket |
| F05 | machine reboot | `remote-faults.ps1`, Mac | A run folder whose runner and command died with the machine: the next run works, no stale slot or lock, `-Attach` ends as infrastructure, `-Stop` closes it |
| F06 F06b F06c | network drop | `remote-faults.ps1`, Mac (no poller) | The link fails: the run goes on, the poller ends as infrastructure after `-Lost`, `-Attach` gets the result; a shorter drop is ridden out; through the queue the attempt follows the same run again (no second run) |
| F07a F07b F07c F07w | full disk | `queue-faults.ps1`, `remote-faults.ps1`, Mac | A ticket, a lease, a journal write or the worker's run folder refuses a new file (a deny-write ACL, `chmod`): a failure with a reason, nothing half written, the next job runs |
| F08-* | corrupt or half-written files | `queue-faults.ps1`, `remote-faults.ps1`, Mac | Truncated, invalid and empty ticket, lease, journal, machine, probe-cache and run-folder files: read as bad, the queue goes on |
| F09-* | clock jump | `queue-faults.ps1` | A fake clock forward and back: a flag's end, a disable's end, the probe cache, closed leases |
| F10 F10-cli | no machine can take the job | `queue-faults.ps1` | Exit 3 at once with every machine's reason, no ticket left |
| F11 | machine disappears mid-job | `remote-faults.ps1` | The job ends as infrastructure within the bound, the lease is released, the next job runs once the machine is back |
| F-end | nothing left | `remote-faults.ps1` | No command, runner or agent call of the suite is left running |

The macOS suite's ids end in `m` (F02m, F03m, F05m, F06m, F07m, F08m-*) and its parts cover only the worker side (the agent and the runner driven the way the controller drives them); F-end is in both.

A `-reason` id (`F08-ticket-reason`, `F08-machine-reason`) is the "with a reason" half of an item: the bad file is removed, renamed or named in the output.

## The test hook

One hook was added to the library, one guarded line in `lib/remote-lib.ps1` (`Invoke-RemoteText`): the file named by `MQ_TEST_NET_DOWN_CALLS_FILE` holds a number N, and the next N calls to a
worker (from any process that has the variable) answer exit 255, as ssh does when the link is gone, each call counting the file down. An outage is a count of calls, not a time, so no
test depends on a clock; 100000 is "down" until the test deletes the file. Never set outside the tests. The other faults need no hook: a killed process (by pid, only processes the suite started or the runner a test's own run recorded), a deny-write ACL
(`icacls`) or `chmod a-w` for a full disk, files written by hand for corruption, and a fake `Now` in `Invoke-JobQueue` for the clock.

## What is not injected, and why

- A clock step on a worker (heartbeat in the future): the poller reads an age under 0 as "no heartbeat" for 60 s and then as lost, a bound; the real clock is not stepped on a shared machine.
- Windows only: `mq remote` with `Transport = 'local'` stands in for ssh (the same agent, runner and poller code); the ssh session itself is the `powershell -EncodedCommand` child that F03 kills.
- A killed monitor is one assertion (F04): the queue is files and processes, it reads no monitor.
