# The ranking the job tests use: invented classes, three machines (builder: Windows, mini: macOS, desktop: the dispatcher). See examples/ranking.example.psd1.
# Every figure here is invented (round numbers); the tests read the relations between them (which machine is faster, which entry wins), not the values.
@{
    FallbackSeconds = 180
    First = @('desktop-only')
    DefaultClass = 'test'
    Free = @{ MinFreeGb = 20; MinFreeMemGb = 8; KeepFreeGb = @{ macos = 2; windows = 6 }; ProbeSeconds = 30 }
    Jobs = @{ HoldSeconds = 120; ThreadOvercommit = 1.0; RampSeconds = 120; Default = @{ MemGb = 6; Share = 0.5 }; ShortJobSeconds = 120; JumpBudgetSeconds = 300 }
    Needs = @{
        'build'       = @{ MemGb = 4; Share = 0.5 }
        'release'     = @{ MemGb = 6; Share = 0.5 }
        'test'        = @{ MemGb = 6; Share = 0.5 }
        'prepared'    = @{ MemGb = 6; Share = 0.5 }
        'stress'      = @{ MemGb = 4; Share = 0.5 }
        'portable'    = @{ MemGb = 2; Share = 0.25 }
        'shell-test'  = @{ MemGb = 1; Share = 0.25 }
        'script-test' = @{ MemGb = 1; Share = 0.1 }
        'gate'        = @{ Exclusive = $true; MemGb = 12 }
        'timing'      = @{ Exclusive = $true }
        'window'      = @{ Exclusive = $true }
    }
    Limit = @{ Factor = 3; PlusSeconds = 120; ColdFactor = 2 }
    Classes = @{
        # a machine's own entry wins over the os: entry of its OS
        'build'       = @{ mini = @{ Run = 12; Sync = 3; Cold = 200; MemGb = 3 }; builder = @{ Run = 20; Sync = 3; Cold = 300 }; 'os:macos' = @{ Run = 30; Sync = 3; Cold = 300 }; desktop = @{ Run = 10; Sync = 0; Split = $true } }
        'release'     = @{ builder = @{ Run = 30; Sync = 3; Cold = 300 }; desktop = @{ Run = 20; Sync = 0; Split = $true } }
        'test'        = @{ builder = @{ Run = 60; Sync = 3; Cold = 400 }; desktop = @{ Run = 60; Sync = 0; Split = $true } }
        # the most sensitive class: the builder only; the dispatcher is the offline fallback
        'window'      = @{ builder = @{ Run = 180; Sync = 3; Cold = 400; Interactive = $true; Lost = 200 }; desktop = @{ Run = 180; Sync = 0; Fallback = $true } }
        'gate'        = @{ builder = @{ Run = 1200; Sync = 3; Cold = 1500; NoProgress = 1200; Interactive = $true; Lost = 300 }; desktop = @{ Run = 1200; Sync = 0; Split = $true } }
        # every Windows worker takes it without a ranking edit: an os: entry only
        'script-test' = @{ 'os:windows' = @{ Run = 300; Sync = 3; Cold = 100 }; desktop = @{ Run = 300; Sync = 0; Split = $true } }
        'shell-test'  = @{ mini = @{ Run = 400; Sync = 3; Cold = 100; NoProgress = 900 }; builder = @{ Run = 500; Sync = 3; Cold = 100; NoProgress = 900 } }
        'timing'      = @{ builder = @{ Run = 1500; Sync = 3; Cold = 1800; NoProgress = 1200; Interactive = $true; Lost = 300 }; desktop = @{ Run = 900; Sync = 0; Fallback = $true } }
        'stress'      = @{ builder = @{ Run = 400; Sync = 3; Cold = 500; NoProgress = 900 }; desktop = @{ Run = 400; Sync = 0; Fallback = $true } }
        'portable'    = @{ mini = @{ Run = 6; Sync = 3; Cold = 100 }; builder = @{ Run = 20; Sync = 3; Cold = 300 }; desktop = @{ Run = 12; Sync = 0; Split = $true } }
        # a class that names its machine (a prepared folder there) and gets no os: entry, so a new worker never takes it; {root} is the machine's root
        'prepared'    = @{ builder = @{ Run = 90; Sync = 3; Cold = 400; Env = @{ APP_DATA = '{root}\data'; APP_DATA_REQUIRED = '1' } } }
        # a macOS-only class by its os: entry
        'unix-only'   = @{ 'os:macos' = @{ Run = 30; Sync = 3; Cold = 100 } }
        'desktop-only' = @{ desktop = @{ Run = 60; Sync = 0 } }
    }
}
