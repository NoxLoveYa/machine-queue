# Whole-run limits and the hang rule of the queue's remote attempts, read from the project config's `Limits` file (docs/transport/limits-and-usage.md "The hang rule").
# The queue hands each attempt's numbers to `mq remote` (-Limit, -IdleLimit, -IdleCpu), whose runner on the machine enforces them.
# Separate from the ranking (placement): a class listed here overrides only the time limit; the others keep the ranking's formula,
# max(3 x median + 120 s, 2 x cold build). The class names and the numbers below are invented: measure your own (`mq job -History`).
@{
    # The hang rule of every remote run: the command's whole process tree (the Job Object on Windows, the process group on macOS) used under CpuSeconds
    # CPU-seconds in Seconds in a row. Output does not count as progress (a progress heartbeat prints for hours from a hung step). A run that waits
    # for a slot or a lock is not running yet: the clock starts with the command. Pick Seconds above the longest wait of a healthy command with an idle tree.
    Idle    = @{ Seconds = 600; CpuSeconds = 2 }
    # Dispatcher = seconds a run on the dispatcher (this controller) may last when nothing else gives it a limit: not -Limit, not a rule or a class row here, not the ranking's formula for the
    # dispatcher's entry. Every run on the dispatcher has a limit and the hang rule above; a wrapper's wait for a shared slot counts in it. Default 3600.
    Dispatcher = 3600
    # Limit = seconds the command may run (counted from its start). Set it from measured runs: about 1.5 x the longest healthy run, rounded up. A class row holds for every
    # worker (the rows are measured on the workers). On the dispatcher the class keeps the ranking's formula when that is larger than the row: it runs at fewer threads.
    # A rule's limit is what it says. For a slow variant of a class (a `-Full` run) give a rule a Limit of at least the class row: a slow run must not get less time than a plain one.
    # A class that runs a script with a watch of its own (a step runner that samples CPU every few seconds) adds a few CPU-seconds to the tree over 600 s:
    # give that class a higher CpuSeconds than the default so that its own watch is not mistaken for work.
    Classes = @{
        'check' = @{ Limit = 1800; Idle = @{ CpuSeconds = 10 } }
        # DispatcherLimit = a ceiling on the dispatcher's limit (the larger of this row and the ranking's formula); SyncLimit = seconds the run may stay in `syncing` on a machine
        # whose own SyncLimit is not set (default 600).
        'build' = @{ Limit = 2400; DispatcherLimit = 3000; SyncLimit = 900 }
    }
    # Rules set a time limit by the command itself: the first rule whose Match (a regular expression on the command, its words joined by one space) and
    # Class (optional) fit wins over the class row. This one gives a `check` command that carries -Full its own limit.
    Rules = @(
        @{ Class = 'check'; Match = '(?i)(^|\s)-Full(\s|$)'; Limit = 2700 }
    )
}
