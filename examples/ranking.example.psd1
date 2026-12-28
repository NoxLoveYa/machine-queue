# Example of a project's ranking (project config key Ranking): which machines may run each class of job, what a job of a class needs, how long one takes.
# Machines named here are the file names of ~/.machine-queue/machines/ (builder, mini); `desktop` is the dispatcher, this controller as a machine (the Dispatcher
# section of the project config). Every key is optional. docs/scheduler.md explains the rules; the numbers below are guesses to replace with measured ones.
@{
    # Seconds the other machines of a class must have been unreachable before a Fallback or Split dispatcher entry may take a job.
    FallbackSeconds = 180

    # Classes that a forced class never replaces: a job given one of them with -Class keeps it, even when an Env rule or a hook forces another class for its command.
    Unforced = @()

    # Classes that go first in the queue (something else waits on them). A class the dispatcher alone can run is the usual case.
    First = @('desktop-only')

    # The job journal's kind (the monitor's icon: test, build or run) of a class whose name does not say it; the command's own words (test, build, check) and the names build, release, test, gate,
    # timing, window, stress, portable, check and lint decide first (docs/journal.md).
    Kinds = @{ 'prepared' = 'test' }

    # The class of a command that no rule and no preset classifies. Empty (the default): such a command needs -Class. 'other' (see Needs) is a light class: 6 GB, 2 threads.
    DefaultClass = 'other'

    # "Free" = a probe says the machine is reachable, has disk, is not flagged busy and is on AC power. There is no CPU rule for jobs that share a machine (the old `CpuIdle` key is read and ignored):
    # a load that is not ours comes off the thread room, and Jobs.Learn.CpuFullPct stops a saturated machine. ExclusiveCpuIdle (default 30; 101 = off): a job that needs the whole machine
    # (an Exclusive class) does not start while the foreign CPU (the probe's less what our own jobs use) is at or over this percent, because a foreign load would spoil what it measures.
    # KeepFreeGb = the memory left for the OS and the user, by the machine's Os; a machine file's KeepFreeGb wins. Whether one more job FITS is not part of "free".
    # OsUseGb (default 1) = what the OS itself uses on an idle machine: the room of an empty machine is its memory less KeepFreeGb less OsUseGb, and a need at or above that room waits for
    # an empty machine and then runs (it is `Whole`: no free-memory floor, which a live machine could never show). A class whose table need exceeds memory less KeepFreeGb is refused at once.
    Free = @{ MinFreeGb = 20; MinFreeMemGb = 8; KeepFreeGb = @{ macos = 2; windows = 6 }; OsUseGb = 1; ExclusiveCpuIdle = 30; ProbeSeconds = 30 }

    # MemOvercommit (1 = off, at most 3): how many times its memory the jobs that share a machine may reserve together; what is really free, less KeepFreeGb, is never overbooked (docs/scheduler/learned.md).
    # HoldSeconds: a ticket that fits nowhere and has waited that long holds its first-choice machine: later tickets are not admitted there.
    # ThreadOvercommit: the threads the jobs of a machine may reserve together = floor(logical CPUs x this). RampSeconds: a job admitted less than this before a probe
    # started has not reached its peak memory in that probe. Default: the need of a class with no entry in Needs, and of a run no lease knows (an orphan with no usage sample):
    # MemGb and Threads (an absolute count, at most the machine's CPUs; Share, a fraction of the CPUs, is the other form and Threads wins when both are given). Without either: 2 threads.
    # ShortJobSeconds, JumpBudgetSeconds: a machine held for a waiting exclusive job still takes a non-exclusive job whose median there is under ShortJobSeconds, until such
    # jobs have added JumpBudgetSeconds of expected run time to the holder's wait. Heavy: what a heavy run (a machine's `Heavy` key) reserves when neither the probe nor
    # the machine's own Heavy.MemGb / Threads say.
    # Learn (optional; every key is shown with its default): what a command used before sets what it reserves next (docs/scheduler.md, "Learned reservations"). Needs below is then the
    # first-run guess. Enabled = $false: the Needs table only. Live = $false: a running job's reservation is not corrected from the probe. Window, MaxAgeDays: the runs an estimate
    # looks at. Memory = peak x (1 + MemMarginPct %) + MemPlusGb (the margin doubled below 3 runs), at least MemMinGb; threads = the p75 of the cores used x (1 + CoresMarginPct %).
    # FirstRunFloor: a first run's reservation never drops below this share of the class value once its ramp is over. AdmitPerProbe: the most jobs of unknown size one probe admits (0 = no limit);
    # a job whose size history knows (3 runs or more) neither counts nor is held by it.
    # CpuFullPct: two probes in a row at or over this CPU % admit no job that shares the machine (0 = off). ProbeTerms = $false: the probe's commit headroom and memory pressure are not read.
    # The rollback to the decisions before learning: Learn = @{ Enabled = $false; Live = $false; ProbeTerms = $false; AdmitPerProbe = 0; CpuFullPct = 0 }
    #   Learn = @{ Enabled = $true; Live = $true; ProbeTerms = $true; Window = 10; MaxAgeDays = 30; MemMarginPct = 20; MemPlusGb = 0.25; MemMinGb = 0.5; CoresMarginPct = 25; FirstRunFloor = 0.5; AdmitPerProbe = 2; CpuFullPct = 95 }
    # BlockedSeconds: a job that waits only for reasons that are not load (every machine it could use unreachable, disk low, a busy flag with an end, on battery, maintenance)
    # gives up (exit 3, infrastructure) after that long; MaxWaitSeconds: no job waits longer in all (a class may have its own, Needs.<class>.MaxWaitSeconds). Defaults 1800 and 21600.
    Jobs = @{ BlockedSeconds = 1800; MaxWaitSeconds = 21600; HoldSeconds = 120; ThreadOvercommit = 1.0; MemOvercommit = 1.0; RampSeconds = 120; Default = @{ MemGb = 6; Threads = 2 }; ShortJobSeconds = 120; JumpBudgetSeconds = 300; Heavy = @{ MemGb = 8; Threads = 4 } }

    # What one job of a class reserves on a machine: MemGb, Share (the fraction of the machine's logical CPUs: its thread grant) or Threads (an absolute count, at most the
    # machine's CPUs; it wins over Share), Exclusive (the whole machine: nothing else runs there meanwhile, it starts on an empty machine; its MemGb, else Jobs.Default.MemGb, only decides which machines can ever take it: memory less KeepFreeGb must reach it).
    # A class entry of a machine may override MemGb, Share or Threads for that machine.
    Needs = @{
        'other'       = @{ MemGb = 6; Threads = 2 }
        'build'       = @{ MemGb = 4; Share = 0.5 }
        'test'        = @{ MemGb = 6; Share = 0.5 }
        'portable'    = @{ MemGb = 2; Share = 0.25 }
        'script-test' = @{ MemGb = 1; Share = 0.1 }
        'prepared'    = @{ MemGb = 4; Share = 0.5 }
        'gate'        = @{ Exclusive = $true }
        'timing'      = @{ Exclusive = $true }
    }

    # The time limit of one attempt on a remote machine: max(Factor x the class median there (Run) + PlusSeconds, ColdFactor x the cold build there (Cold)), counted from the
    # moment the command runs. Past it the run is stopped and the job ends with exit 124, never retried.
    Limit = @{ Factor = 3; PlusSeconds = 120; ColdFactor = 2 }

    # Class -> machine -> entry. A machine that is not listed under a class never gets it. The key is a machine's name or `os:windows` / `os:macos`: an entry named after the
    # machine wins, else its OS's os: entry (so a new worker of that OS takes the class with no edit here). The dispatcher takes a class only through an entry of its own name.
    # Entry keys: Run (median seconds), Sync (seconds to copy the work there), Cold (seconds of the first build in a fresh folder; sets the limit), MemGb / Share / Threads
    # (this machine's need), NoProgress (seconds without log output before the run is stopped), Lost (seconds without a poll answer before it is given up), Interactive (run in the
    # logged-on user's session), Env (variables for the command; {root} is the machine's root), Checkout ('shared', the default: the worktree's one build folder on the machine, so two runs of
    # one worktree there run one after the other; 'per-run': a folder of its own per run, so they run side by side: for a class that builds nothing, scripts and text tests; docs/scheduler.md "Checkout"),
    # and on the dispatcher's entry:
    #   Split    = the dispatcher takes the class only while every machine that could run it is full or held AND the estimated wait for them is over SplitWaitMinutes,
    #              or while they are all unreachable (the offline fallback);
    #   Fallback = the dispatcher takes the class only while the other machines are unreachable (never because they are busy), for classes that must stay on the workers.
    #   Overflow = the dispatcher takes the class when no other machine can take it now or within OverflowWaitMinutes (2), and its own CPU is under OverflowCpuPct (60)
    #              with free memory for the class (docs/scheduler/placement.md).
    # An entry without either (the last class below) is the dispatcher's own class: it runs nowhere else.
    Classes = @{
        'build'       = @{ mini = @{ Run = 30; Sync = 2; Cold = 180; MemGb = 2 }; builder = @{ Run = 45; Sync = 2; Cold = 240 }; desktop = @{ Run = 40; Sync = 0; Split = $true } }
        'test'        = @{ builder = @{ Run = 120; Sync = 2; Cold = 300 }; desktop = @{ Run = 120; Sync = 0; Split = $true } }
        # the DefaultClass: a command no rule classifies, light (6 GB, 2 threads) wherever it runs
        'other'       = @{ 'os:windows' = @{ Run = 30; Sync = 2; Cold = 60 }; desktop = @{ Run = 30; Sync = 0; Split = $true } }
        'portable'    = @{ mini = @{ Run = 20; Sync = 2; Cold = 90 }; builder = @{ Run = 40; Sync = 2; Cold = 150 }; desktop = @{ Run = 30; Sync = 0; Split = $true } }
        # every Windows worker takes it, with no edit here: an os: entry only; it builds nothing, so each run gets a folder of its own (Checkout)
        'script-test' = @{ 'os:windows' = @{ Run = 60; Sync = 2; Cold = 30; Checkout = 'per-run' }; desktop = @{ Run = 60; Sync = 0; Split = $true } }
        'gate'        = @{ builder = @{ Run = 600; Sync = 2; Cold = 900; NoProgress = 600; Interactive = $true; Lost = 300 }; desktop = @{ Run = 600; Sync = 0; Split = $true } }
        # alone on a machine, never split to the dispatcher: a Fallback entry
        'timing'      = @{ builder = @{ Run = 600; Sync = 2; Cold = 900; NoProgress = 600; Interactive = $true; Lost = 300 }; desktop = @{ Run = 450; Sync = 0; Fallback = $true } }
        # a class that needs a prepared machine names it and gets no os: entry, so a new worker never takes it
        'prepared'    = @{ builder = @{ Run = 90; Sync = 2; Cold = 240; Env = @{ APP_DATA = '{root}\data' } } }
        'desktop-only' = @{ desktop = @{ Run = 45; Sync = 0 } }
    }
}
