# machine-queue

> Outline only: the text is written in a later brief. Examples will use invented names only: machines `builder` and
> `mini`, project `app`, user `alice`, roots `C:\mq` and `~/mq`.

A job queue, a remote runner and a gate runner for building and testing a project on several machines from one
controller.

## Outline

1. **Pitch.** What the queue does: picks a free machine for each job, syncs the worktree, runs the command there, streams
   the log, falls back to the local machine when a worker is down.
2. **Quick start.** Add it as a submodule, copy the two examples (`machines.example.psd1`, `project.example.psd1`), run
   `bin\remote.ps1 -Status`, then `bin\job.ps1 -- <command>`.
3. **Commands and exit codes.** `job.ps1`, `remote.ps1`, `gate.ps1`; exit codes 0, 1, 3, 124.
4. **Config and search paths.** Project config, machines file, ranking file, hooks, `MQ_*` environment variables.
5. **Classes and fallback.** How a command gets a class, how the ranking places it, fairness, limits, fallback.
6. **Busy flag.** What marks a machine as taken by someone else.
7. **Journal.** The job journal writers and `mq job -History` ([docs/journal.md](docs/journal.md); the schema is also documented in machine-monitor).
8. **Gate runner.** `Invoke-GateRun`: the checks a commit has to pass on the workers.
9. **Security notes.** What is synced, what is never synced, what runs on a worker.
10. **Platforms.** Controller: Windows (PowerShell 5.1 or 7, git, OpenSSH client, Node 22). Workers: Windows or macOS.
    Linux workers are not supported.
11. **Development and leak check.** See [CONTRIBUTING.md](CONTRIBUTING.md).
12. **Continuous integration.** GitHub Actions on `windows-latest` and `macos-latest`: planned for after the first
    publication, see [docs/continuous-integration.md](docs/continuous-integration.md).
13. **Licence.** MIT, see [LICENSE](LICENSE).
