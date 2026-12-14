# The ranking the job tests use: invented classes, three machines (builder: Windows, mini: macOS, desktop: the dispatcher). See examples/ranking.example.psd1.
@{
    FallbackSeconds = 180
    First = @('desktop-only')
    DefaultClass = 'test'
    Free = @{ MinFreeGb = 20; MinFreeMemGb = 8; KeepFreeGb = @{ macos = 2; windows = 6 }; CpuIdle = 30; ProbeSeconds = 30 }
    Jobs = @{ HoldSeconds = 120; ThreadOvercommit = 1.0; RampSeconds = 120; Default = @{ MemGb = 6; Share = 0.5 }; ShortJobSeconds = 120; JumpBudgetSeconds = 300 }
    Needs = @{
        'build'       = @{ MemGb = 4; Share = 0.5 }
        'release'     = @{ MemGb = 6; Share = 0.5 }
        'test'        = @{ MemGb = 6; Share = 0.5 }
        'prepared'    = @{ MemGb = 6; Share = 0.5 }
        'stress'      = @{ MemGb = 4; Share = 0.5 }
        'portable'    = @{ MemGb = 2; Share = 0.25 }
        'shell-test'  = @{ MemGb = 1; Share = 0.25 }
        'script-test' = @{ MemGb = 1.5; Share = 0.07 }
        'gate'        = @{ Exclusive = $true; MemGb = 12 }
        'timing'      = @{ Exclusive = $true }
        'window'      = @{ Exclusive = $true }
    }
    Limit = @{ Factor = 3; PlusSeconds = 120; ColdFactor = 2 }
    Classes = @{
        # a machine's own entry wins over the os: entry of its OS
        'build'       = @{ mini = @{ Run = 10; Sync = 3; Cold = 240; MemGb = 3 }; builder = @{ Run = 16; Sync = 3; Cold = 280 }; 'os:macos' = @{ Run = 30; Sync = 3; Cold = 300 }; desktop = @{ Run = 12; Sync = 0; Split = $true } }
        'release'     = @{ builder = @{ Run = 15; Sync = 3; Cold = 280 }; desktop = @{ Run = 11; Sync = 0; Split = $true } }
        'test'        = @{ builder = @{ Run = 100; Sync = 3; Cold = 360 }; desktop = @{ Run = 100; Sync = 0; Split = $true } }
        # the most sensitive class: the builder only; the dispatcher is the offline fallback
        'window'      = @{ builder = @{ Run = 120; Sync = 3; Cold = 360; Interactive = $true; Lost = 300 }; desktop = @{ Run = 120; Sync = 0; Fallback = $true } }
        'gate'        = @{ builder = @{ Run = 900; Sync = 3; Cold = 1200; NoProgress = 900; Interactive = $true; Lost = 600 }; desktop = @{ Run = 900; Sync = 0; Split = $true } }
        # every Windows worker takes it without a ranking edit: an os: entry only
        'script-test' = @{ 'os:windows' = @{ Run = 200; Sync = 3; Cold = 120 }; desktop = @{ Run = 200; Sync = 0; Split = $true } }
        'shell-test'  = @{ mini = @{ Run = 360; Sync = 3; Cold = 60; NoProgress = 600 }; builder = @{ Run = 420; Sync = 3; Cold = 60; NoProgress = 600 } }
        'timing'      = @{ builder = @{ Run = 900; Sync = 3; Cold = 1200; NoProgress = 900; Interactive = $true; Lost = 600 }; desktop = @{ Run = 600; Sync = 0; Fallback = $true } }
        'stress'      = @{ builder = @{ Run = 300; Sync = 3; Cold = 360; NoProgress = 600 }; desktop = @{ Run = 300; Sync = 0; Fallback = $true } }
        'portable'    = @{ mini = @{ Run = 5; Sync = 3; Cold = 120 }; builder = @{ Run = 15; Sync = 3; Cold = 280 }; desktop = @{ Run = 10; Sync = 0; Split = $true } }
        # a class that names its machine (a prepared folder there) and gets no os: entry, so a new worker never takes it; {root} is the machine's root
        'prepared'    = @{ builder = @{ Run = 60; Sync = 3; Cold = 360; Env = @{ APP_DATA = '{root}\data'; APP_DATA_REQUIRED = '1' } } }
        # a macOS-only class by its os: entry
        'unix-only'   = @{ 'os:macos' = @{ Run = 20; Sync = 3; Cold = 60 } }
        'desktop-only' = @{ desktop = @{ Run = 60; Sync = 0 } }
    }
}
