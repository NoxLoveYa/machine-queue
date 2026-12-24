# Classes and the ranking

What a command is classed by, what the ranking file holds, and the smallest ranking that runs. Index: [scheduler.md](../scheduler.md).

## The model

- A **job** is a command with a **class**. The ranking says which machines may run a class and what a run costs. A machine that the ranking does not list under a
  class never gets it.
- A **ticket** is a waiting job (a file in `<jobs dir>/queue`). A **lease** is a running job's slot on a machine (a file `<jobs dir>/lease/<machine>-<n>.lease` held
  open by the job's process: the OS frees it when the process dies). There is no daemon: every waiting process reads the same files each second and works out the
  same assignment (`Get-Assignments`), then takes its machine's admission lock and re-checks before it writes its lease (so a shared or reused answer admits nothing the room would refuse). The assignment is worked out only
  when something changed: the round's text (`Get-AssignmentSignature`: the tickets, each machine's room, leases, toolchain, the run statistics, the clock in 5-s steps) is the same as the last round's, the last result is
  reused. And it is worked out **once per round for all of them** (`Get-SharedRound`): the first process whose signature is new takes `queue/assign-<hash>.lock`, works the whole queue out and writes it, with the hash of the signature, to
  `queue/assign-<hash>.json` (`<hash>` = the first 8 characters of the hash of the process's ranking and placement env knobs: two projects on one jobs folder keep one file each, and a file nobody has written for an hour is removed; the answer per ticket, the reasons, the wait estimates the admission reuses); the others read that file and work out their own round only when their signature differs (their files changed under them).
  A process that does not get the lock polls for the file at most 5 s (`Get-SharedRoundWaitMs`), then works the round out itself: a hung holder stalls nobody, a lock that cannot be made, or an `assign-<hash>.json` that cannot be
  written, means no sharing, not a failure. A process says once when it cannot write the probe file (the probes are then not shared). With a dispatcher admission hook (its answer is per ticket) each process works its own round out, as far as its own ticket (`-StopAfter`). 20 waiting jobs cost about 10 CPU-seconds
  a second when each worked out the whole assignment each second, 40 about 4.7 cores with `-StopAfter` per process; the shared round costs one assignment per signature change.
- The **dispatcher** is this controller as a machine (`Dispatcher` in the project config: `Name`, `Penalty`, `SplitWaitMinutes`, `Wrapper`, `Required`). It has no
  resource model: one job at a time, run through the `self` transport.
- **Several projects** can share a jobs folder and its workers. A ticket carries its class as its own project's ranking defines it (`Def`: the class table without its entries' `Env`, and its `Needs` entry), and every process judges that ticket by
  it (`Get-TicketRanking`): where it may run, what it reserves and when it holds a machine, even if the reader's ranking gives the name another meaning or none. The rest of a ranking (timing knobs, `Jobs`, `Free`) stays the reader's own.

## The class of a command

`Get-JobClass` returns `@{ Class; Reason; Warning; Force; Source }`, in this order:

1. The hook `Get-ProjectJobClass($Command)`. `$null` passes. `@{ Class; Reason; Force }` decides. `@{ Warning }` alone adds the warning to the class the rest decides. The warning is printed (`job: warning: ...`) once, when an attempt starts on a machine that is not the dispatcher; never for a dispatcher run or `-Plan`.
2. The project's `Classify` rules, in order, first match. A rule needs a `Class` and any of these conditions; all it has must hold:
   - `Match`: a regular expression on the whole command (words joined by a space), or with `Part = 'head'` on the words before the first ` -- `.
   - `Position`: wildcard patterns for the command's first words (`@('bash', 'test/*.sh')`); word 0 is compared by its file name without `.exe`. It never sees text inside an argument.
   - `Env`: the name of a variable that must be set and not empty in this process. A rule with `Env` **forces** its class: `-Class` does not replace it.
3. The presets the project lists (`Presets = @('cargo')`).
4. The ranking's `DefaultClass`. With none the class is `''` and the caller must give `-Class`.

`Resolve-JobInfo` applies `-Class`: it replaces the class unless the class is forced (an `Env` rule, or a hook that said `Force`). A `-Class` the ranking lists in `Unforced` wins over a forced class.

### The cargo preset

`Get-CargoJobClass` knows cargo's command line (global flags, `+toolchain`, `xwin`, `--`). Kinds: `build` (compile only), `release` (a release-profile build or
`test --no-run`), `test` (runs tests), `portable` (`cargo fmt`, or only the test binaries listed in `Cargo.Portable`), `other`. `CargoClasses` maps a kind to a class name
(`@{ build = 'build'; test = 'test'; ... }`); a kind with no entry is `cargo-<kind>`. A command with no cargo word gets no class from the preset.

`Cargo.Cross = @{ Tool = 'xwin'; Target = '...' }`: a Windows worker runs plain `cargo` (the tool word and `--target <Target>` are dropped); another OS runs a class of
`Cross.Classes` (default: the build and release classes) as `cargo <Tool> ... --target <Target>`. The preset also gives the thread variables (`CARGO_BUILD_JOBS`,
`RUST_TEST_THREADS`: the job's thread grant, at most the machine's `CargoBuildJobs` / `TestThreads`) and exports `Get-CargoCall`, `Get-CargoSubcommand`,
`Test-CargoCompileOnly` and `Test-TrustedProgram` for a project's hooks.

## The command on a machine

`Convert-CommandForMachine` applies, in order: the hook `Convert-ProjectCommand($Command, $Machine, $Class, $Context)` (for every machine, the dispatcher included;
`$Context = @{ Owner; Fake }`; `$null` leaves the command); the first word `bash` on a Windows machine becomes the machine's `Bash` key (default
`C:\Program Files\Git\bin\bash.exe`); the presets' rewrite (cargo's `Cross`).

## The ranking file

How the file's values are read (numbers written as text, booleans, unknown keys): [config.md](../config.md), "The ranking file is read leniently".

`examples/ranking.example.psd1` has every key (the classes of the [default project config](../config.md#default-project-config): `examples/default/ranking.psd1`). In short: `Env` (variables for every job on a worker, never on the dispatcher; a class entry's `Env` wins; `{root}` is the machine's `Root`, at the start of a value under the home folder when a macOS `Root` starts with `~/`; a value written with `~/` is passed as written), `Classes` (class -> machine -> entry), `Needs`, `Jobs`, `Free`, `Limit`, `First`, `Unforced`, `DefaultClass`, `FallbackSeconds`, and `Kinds` (class -> `test`, `build` or `run`: the journal's job kind for a class whose name does not say it, [journal.md](../journal.md)), and `Project` (`@{ ... }`: a project's own keys; the queue never reads inside it). `mq job -Status` names every other key it does not know (`Jobs.HoldSecnds`, a class entry's `Fallbak`: a typo is never silently ignored), a machine's `Classes` entry the ranking lacks, and a `Jobs.Learn.Window` or `MaxAgeDays` over its cap (1000, 3650) or over what `NeedKey` keeps.
`Import-Ranking $path $projectConfig` fills the keys a file lacks and adds the project config's `Dispatcher`, `Classify`, `Presets`, `CargoClasses`, `Cargo`, `Toolchain`, `Hooks`.
The old keys `DesktopPenalty` and `DesktopWaitMinutes` are read when no project config is given.

**`os:` entries.** A class table may hold `os:windows` or `os:macos` besides machine names. `Expand-RankingForMachines` turns them into one entry per machine: an entry named after
the machine wins, else the entry of its OS (a copy), so a new worker of that OS takes the class with no ranking edit. The dispatcher takes a class only through an entry of its own
name. A machine whose `Classes` key does not name a class loses its entry for it. Run the queue on the expanded ranking; keep a class that needs a prepared machine free of `os:` entries.

### The smallest useful ranking

One class, every Windows worker, this controller as the overflow. Save it as the file the project config's `Ranking` key names
(`.machine-queue/ranking.psd1` in the [README](../../README.md#first-job)); every other key keeps its default. The numbers are
guesses: `mq job -History -Needs` and the journal replace them with measured ones ([journal.md](../journal.md)).

```powershell
@{
    DefaultClass = 'test'
    Needs   = @{ 'test' = @{ MemGb = 4; Share = 0.5 } }
    Classes = @{
        'test' = @{
            'os:windows' = @{ Run = 120; Sync = 3; Cold = 300 }
            desktop      = @{ Run = 120; Sync = 0; Split = $true }
        }
    }
}
```

`mq job -Plan -- <command>` shows the class a command gets and which machines can or cannot take it, and why. A command whose class has
no entry for any enabled machine fails at once with exit 3 ([Jobs that can never be placed](placement.md#jobs-that-can-never-be-placed)).
