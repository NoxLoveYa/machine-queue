# The class table of machine-queue's own tests (format: examples/ranking.example.psd1). Windows and macOS workers take the classes by their os: entry; the
# dispatcher (this controller) is the Split machine of the PowerShell tests, so a job never waits for ever for a busy worker.
@{
    DefaultClass = 'test'
    Needs = @{
        'test'       = @{ MemGb = 5; Share = 0.5 }
        'shell-test' = @{ MemGb = 1; Share = 0.25 }
        # the fault-injection suite (docs/fault-injection.md) starts real runners and kills processes: it has a worker to itself, never the dispatcher
        'fault'       = @{ Exclusive = $true; MemGb = 4 }
        'shell-fault' = @{ Exclusive = $true; MemGb = 2 }
    }
    Classes = @{
        # `test` and `shell-test` build nothing: a folder per run, so several runs of one worktree go side by side (docs/scheduler/cli.md, "Checkout")
        'test'       = @{ 'os:windows' = @{ Run = 400; Sync = 3; Cold = 400; Checkout = 'per-run' }; desktop = @{ Run = 400; Sync = 0; Split = $true } }
        'shell-test' = @{ 'os:macos' = @{ Run = 180; Sync = 3; Cold = 180; Checkout = 'per-run' } }
        'fault'       = @{ 'os:windows' = @{ Run = 700; Sync = 3; Cold = 700 } }
        'shell-fault' = @{ 'os:macos' = @{ Run = 200; Sync = 3; Cold = 200 } }
    }
}