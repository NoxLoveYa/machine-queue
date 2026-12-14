# The fixture project of the parity corpus (test/parity.test.ps1): an invented project `app` with two workers (builder: Windows, mini: macOS) and the dispatcher
# (desktop: this controller). Paths are relative to this file. docs/config.md lists every key.
@{
    Name    = 'app'
    Prefix  = 'app'
    Ranking = 'ranking.psd1'
    Limits  = 'limits.psd1'
    Presets = @('cargo')
    CargoClasses = @{ build = 'build'; release = 'release'; test = 'test'; portable = 'portable'; other = 'test' }
    Cargo = @{
        Portable = @{ 'app-core' = @('lib', 'unit') }
        Cross    = @{ Tool = 'xwin'; Target = 'x86_64-pc-windows-msvc'; Classes = @('build', 'release') }
    }
    Classify = @(
        @{ Match = '(?i)^\s*bash\s+test/'; Part = 'head'; Class = 'shell-test'; Reason = 'a shell test script' }
        @{ Match = '(?i)\.test\.ps1(\s|$)'; Class = 'script-test'; Reason = 'a PowerShell test script' }
        @{ Match = '(?i)check-all\.ps1'; Part = 'head'; Class = 'gate'; Reason = 'the full check' }
        @{ Position = @('app-window', '*'); Class = 'window'; Reason = 'a window test' }
        @{ Position = @('app-timing', '*'); Class = 'timing'; Reason = 'a timing run' }
        @{ Match = '(?i)\bstress\b'; Class = 'stress'; Reason = 'a stress run' }
    )
    SyncDenyPath = @('secrets/*')
    Dispatcher = @{ Name = 'desktop'; Penalty = 60; SplitWaitMinutes = 60; Required = $false }
    MachineDefaults = @{ KeepFreeGb = 4 }
}
