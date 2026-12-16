# Tests of lib/machines.ps1: validation of a machine file, loading the machines folder and a legacy file, the state of a machine (disabled,
# expiry, maintenance, invalid) on a fake clock, the snapshot for the monitor, `mq machine list|probe` and the bin/mq entry.
# Temp folders only; nothing reads the real ~/.machine-queue.
#   powershell -NoProfile -File test\machines.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'assert.ps1')
. (Join-Path $PSScriptRoot '..\lib\machines.ps1')
$repo = Split-Path -Parent $PSScriptRoot
$examples = Join-Path $repo 'examples'
foreach ($v in 'MQ_MACHINES', 'MQ_JOBS_DIR', 'MQ_PROJECT_CONFIG') { Remove-Item -Path "Env:$v" -ErrorAction SilentlyContinue }
# The fake clock: a Monday (2026-12-14), local wall-clock time.
$now = [datetime]'2026-12-14T10:00:00'

function New-Raw([hashtable]$Set = @{}, [string[]]$Remove = @()) {
    $r = @{ Transport = 'ssh'; Alias = 'box'; Os = 'windows'; Root = 'C:\mq' }
    foreach ($k in $Set.Keys) { $r[$k] = $Set[$k] }
    foreach ($k in $Remove) { $r.Remove($k) }
    $r
}
function New-Folder([hashtable]$Machines = @{}, [string]$Config = '') {
    $root = New-TestRoot
    foreach ($n in $Machines.Keys) { Write-TestFile (Join-Path $root "machines\$n.psd1") $Machines[$n] }
    if ($Config) { Write-TestFile (Join-Path $root 'config.psd1') $Config }
    $root
}
$okFile = "@{ Alias = 'box'; Os = 'windows'; Root = 'C:\mq' }"

# ---- validation: one machine file ----
$t = Test-MachineConfig 'builder' (New-Raw)
Assert-True ($t.Ok -and @($t.Warnings).Count -eq 0) 'a minimal ssh machine is valid, with no warning'
$t = Test-MachineConfig 'builder' (Import-PowerShellDataFile (Join-Path $examples 'machines\builder.psd1'))
Assert-True ($t.Ok -and @($t.Warnings).Count -eq 0) 'examples/machines/builder.psd1 is valid, with no warning'

$names = @(
    @{ N = 'Builder'; Err = 'must be a lowercase word' }
    @{ N = '1box'; Err = 'must be a lowercase word' }
    @{ N = ('a' * 33); Err = 'must be a lowercase word' }
    @{ N = 'has space'; Err = 'must be a lowercase word' }
    @{ N = 'desktop'; Err = "dispatcher's name" }
)
foreach ($c in $names) { Assert-True (@((Test-MachineConfig $c.N (New-Raw)).Errors) -match $c.Err) "name refused: '$($c.N)'" }
Assert-True ((Test-MachineConfig 'a' (New-Raw)).Ok -and (Test-MachineConfig ('a' * 32) (New-Raw)).Ok -and (Test-MachineConfig 'ci-box2' (New-Raw)).Ok) 'names of 1 and 32 characters, with - and digits, are valid'
Assert-True (-not (@((Test-MachineConfig 'desk' (New-Raw) 'box').Errors) -match 'dispatcher')) "the dispatcher's name is a parameter"
Assert-True (@((Test-MachineConfig 'box' (New-Raw) 'box').Errors) -match "dispatcher's name") 'a machine named like a custom dispatcher is refused'
Assert-True (@((Test-MachineConfig 'x' 'text').Errors) -match 'must be a hashtable') 'an entry that is not a hashtable is refused'

# Each row: overrides, keys to remove, the error pattern (or $null when the file must be valid), warning pattern (optional).
$rows = @(
    @{ S = @{ Transport = 'rsh' }; Err = 'Transport must be' }
    @{ S = @{ Transport = 'local' }; R = @('Alias'); Ok = $true; Warn = "'local' runs jobs on the controller" }
    @{ S = @{ Transport = 'fake'; Os = 'macos' }; R = @('Alias', 'Root'); Ok = $true }
    @{ S = @{ Transport = 'fake' }; R = @('Alias', 'Root', 'Os'); Err = 'Os is required' }
    @{ S = @{}; R = @('Alias'); Err = 'Alias is required for ssh' }
    @{ S = @{ Alias = '-oProxyCommand=x' }; Err = 'must not start with -' }
    @{ S = @{ Alias = 'two words' }; Err = 'Alias may hold' }
    @{ S = @{ Transport = 'fake' }; Ok = $true; Warn = 'Alias is ignored' }
    @{ S = @{ Os = 'linux' }; Err = 'Os must be windows or macos' }
    @{ S = @{ Os = 'Windows' }; Ok = $true }
    @{ S = @{}; R = @('Os'); Err = 'Os is required' }
    @{ S = @{}; R = @('Root'); Err = 'Root is required' }
    @{ S = @{ Root = 'build\mq' }; Err = 'absolute Windows path' }
    @{ S = @{ Root = '/opt/mq' }; Err = 'absolute Windows path' }
    @{ S = @{ Root = 'C:\mq\..\x' }; Err = 'must not contain \.\.' }
    @{ S = @{ Root = 'C:\a|b' }; Err = 'absolute Windows path' }
    @{ S = @{ Root = 'D:/mq' }; Ok = $true }
    @{ S = @{ Os = 'macos'; Root = 'C:\mq' }; Err = 'absolute path \(/\.\.\. or ~/\.\.\.\)' }
    @{ S = @{ Os = 'macos'; Root = '~/mq' }; Ok = $true }
    @{ S = @{ Os = 'macos'; Root = '/opt/mq' }; Ok = $true }
    @{ S = @{ Os = 'macos'; Root = '~mq' }; Err = 'absolute path' }
    @{ S = @{ MaxJobs = 0 }; Err = 'MaxJobs must' }
    @{ S = @{ MaxJobs = 65 }; Err = 'MaxJobs must' }
    @{ S = @{ MaxJobs = '4' }; Err = 'MaxJobs must' }
    @{ S = @{ MaxJobs = 2.5 }; Err = 'MaxJobs must' }
    @{ S = @{ MaxJobs = 64 }; Ok = $true }
    @{ S = @{ MemGb = 0 }; Err = 'MemGb must be a number above 0' }
    @{ S = @{ MemGb = '24' }; Err = 'MemGb must be a number above 0' }
    @{ S = @{ MemGb = 24.5 }; Ok = $true }
    @{ S = @{ Threads = 0 }; Err = 'Threads must' }
    @{ S = @{ Threads = 2.5 }; Err = 'Threads must' }
    @{ S = @{ BudgetGb = -1 }; Err = 'BudgetGb must' }
    @{ S = @{ CargoBuildJobs = 0 }; Err = 'CargoBuildJobs must' }
    @{ S = @{ TestThreads = 0 }; Err = 'TestThreads must' }
    @{ S = @{ KeepFreeGb = -1 }; Err = 'KeepFreeGb must be a number, 0 or more' }
    @{ S = @{ KeepFreeGb = 0 }; Ok = $true }
    @{ S = @{ MinFreeGb = -2 }; Err = 'MinFreeGb must' }
    # (the reserve the queue reads leaves under a default-size job, 6 GB: Q10c says so, and never "the default applies" where the default still leaves too little)
    @{ S = @{ MemGb = 8; KeepFreeGb = 8 }; Ok = $true; Warn = '^a reserve of 8 GB leaves 0 GB of its 8 GB, under 6 GB: no default-size job \(6 GB\) fits there' }
    @{ S = @{ MemGb = 8; KeepFreeGb = 40 }; Ok = $true; Warn = '^a reserve of 40 GB leaves 0 GB of its 8 GB, under 6 GB: no default-size job' }
    @{ S = @{ MemGb = 32; KeepFreeGb = 28 }; Ok = $true; Warn = 'KeepFreeGb 28 leaves under 6 GB of its 32 GB: the default applies$' }
    @{ S = @{ MemGb = 8; KeepFreeGb = 3 }; Ok = $true; Warn = 'a reserve of 3 GB leaves 5 GB of its 8 GB, under 6 GB: no default-size job' }
    @{ S = @{ Classes = @('win build') }; Err = "'win build' is not a class name" }
    @{ S = @{ Classes = @(1) }; Err = 'Classes must be a list' }
    @{ S = @{ Classes = @('a', 'b.c') }; Ok = $true }
    @{ S = @{ Env = @{ 'BAD NAME' = 'x' } }; Err = 'is not a variable name' }
    @{ S = @{ Env = @{ A = @{ b = 1 } } }; Err = 'Env.A must be' }
    @{ S = @{ Env = 'x' }; Err = 'Env must be a hashtable' }
    @{ S = @{ Env = @{ A = 'x'; B = 2; C = $true } }; Ok = $true }
    @{ S = @{ PathAppend = @(1) }; Err = 'PathAppend must' }
    @{ S = @{ Heavy = @{ Match = '(' } }; Err = 'Heavy.Match must be a valid regular expression' }
    @{ S = @{ Heavy = @{ MemGb = 0 } }; Err = 'Heavy.MemGb must' }
    @{ S = @{ Heavy = @{ Threads = 0 } }; Err = 'Heavy.Threads must' }
    @{ S = @{ Heavy = @{ StateGlob = '' } }; Err = 'Heavy.StateGlob must' }
    @{ S = @{ Heavy = 'x' }; Err = 'Heavy must be a hashtable' }
    @{ S = @{ Heavy = @{ Match = 'a'; Ignore = 'b'; MemGb = 16; Threads = 6; StateGlob = '*.log'; Typo = 1 } }; Ok = $true; Warn = 'Heavy.Typo is not a known key' }
    @{ S = @{ Maintenance = @(@{ Day = 'Monday'; Time = '05:00'; Minutes = 60 }) }; Err = 'Maintenance\[0\].Day must' }
    @{ S = @{ Maintenance = @(@{ Day = 'mon'; Time = '05:00'; Minutes = 60 }) }; Err = 'Maintenance\[0\].Day must' }
    @{ S = @{ Maintenance = @(@{ Day = 'Mon'; Time = '5:00'; Minutes = 60 }) }; Err = 'Maintenance\[0\].Time must' }
    @{ S = @{ Maintenance = @(@{ Day = 'Mon'; Time = '24:00'; Minutes = 60 }) }; Err = 'Maintenance\[0\].Time must' }
    @{ S = @{ Maintenance = @(@{ Day = 'Mon'; Time = '05:00'; Minutes = 0 }) }; Err = 'Maintenance\[0\].Minutes must' }
    @{ S = @{ Maintenance = @(@{ Day = 'Mon'; Time = '05:00'; Minutes = 721 }) }; Err = 'Maintenance\[0\].Minutes must' }
    @{ S = @{ Maintenance = @(@{ Day = 'Mon'; Time = '05:00'; Minutes = 60 }, @{ Day = 'Tue'; Time = '05:00'; Minutes = 0 }) }; Err = 'Maintenance\[1\].Minutes must' }
    @{ S = @{ Maintenance = @('x') }; Err = 'Maintenance\[0\] must be a hashtable' }
    @{ S = @{ Maintenance = @(@{ Day = 'Sun'; Time = '23:59'; Minutes = 720; Reason = 'r'; Typo = 1 }) }; Ok = $true; Warn = 'Maintenance\[0\].Typo is not a known key' }
    @{ S = @{ Maintenance = @{ Day = 'Mon'; Time = '05:00'; Minutes = 60 } }; Ok = $true }
    @{ S = @{ Project = 'x' }; Err = 'Project must be a hashtable' }
    @{ S = @{ Project = @{ app = 1 } }; Err = 'Project.app must be a hashtable' }
    @{ S = @{ Project = @{ app = @{ Anything = 1 } } }; Ok = $true }
    @{ S = @{ Enabled = 'no' }; Err = 'Enabled must be' }
    @{ S = @{ Enabled = $false }; Err = 'Enabled = \$false needs a DisabledReason' }
    @{ S = @{ Enabled = $false; DisabledReason = '  ' }; Err = 'needs a DisabledReason' }
    @{ S = @{ Enabled = $false; DisabledReason = 'moved' }; Ok = $true }
    @{ S = @{ Enabled = $false; DisabledReason = 'x'; DisabledUntil = '2030-01-31 14:00' }; Err = 'DisabledUntil must be ISO 8601' }
    @{ S = @{ Enabled = $false; DisabledReason = 'x'; DisabledUntil = '2030-01-31T14:00:00' }; Err = 'DisabledUntil must be ISO 8601' }
    @{ S = @{ Enabled = $false; DisabledReason = 'x'; DisabledUntil = '2030-13-45T00:00:00Z' }; Err = 'DisabledUntil must be ISO 8601' }
    @{ S = @{ Enabled = $false; DisabledReason = 'x'; DisabledUntil = 5 }; Err = 'DisabledUntil must be a string' }
    @{ S = @{ Enabled = $false; DisabledReason = 'x'; DisabledUntil = '2030-01-31T14:00:00Z' }; Ok = $true }
    @{ S = @{ Enabled = $false; DisabledReason = 'x'; DisabledUntil = '2030-01-31T14:00+01:00' }; Ok = $true }
    @{ S = @{ Enabled = $false; DisabledReason = 'x'; DisabledUntil = '2030-01-31T14:00:00.5-05:30' }; Ok = $true }
    @{ S = @{ DisabledUntil = '2030-01-31T14:00:00Z' }; Ok = $true; Warn = 'DisabledUntil is ignored while Enabled' }
    @{ S = @{ Typo = 1 }; Ok = $true; Warn = 'Typo is not a known key' }
)
foreach ($r in $rows) {
    $remove = if ($r.R) { $r.R } else { @() }
    $t = Test-MachineConfig 'box' (New-Raw $r.S $remove)
    $label = ((@($r.S.Keys) + @($remove | ForEach-Object { "-$_" }) | ForEach-Object { "$_" }) -join ',') + ' ' + (Format-Value ($r.S.Values | Select-Object -First 1))
    if ($r.Ok) {
        Assert-True ($t.Ok) "valid: $label $(@($t.Errors) -join ';')"
        if ($r.Warn) { Assert-True (@($t.Warnings) -match $r.Warn) "warns: $label" }
    } else { Assert-True (-not $t.Ok -and (@($t.Errors) -match $r.Err)) "refused: $label" }
}
Assert-True (@((Test-MachineConfig 'box' (New-Raw @{ Classes = @('a', 'b') }) 'desktop' @('a')).Warnings) -match "no class 'b'") 'a class the ranking lacks is a warning'
Assert-Equal (@((Test-MachineConfig 'box' (New-Raw @{ Classes = @('a') }) 'desktop' @('a')).Warnings).Count) 0 'a class the ranking has is no warning'
foreach ($ok in @(@{ MemGb = 32; KeepFreeGb = 26 }, @{ MemGb = 32; KeepFreeGb = 6 }, @{ MemGb = 8; KeepFreeGb = 2 }, @{ MemGb = 16; KeepFreeGb = 0 })) {
    Assert-Equal (@((Test-MachineConfig 'box' (New-Raw $ok)).Warnings).Count) 0 "Q10c a reserve that leaves a default-size job, or is 6 or less with enough memory, says nothing (MemGb $($ok.MemGb), KeepFreeGb $($ok.KeepFreeGb))"
}

# ---- loading the folder ----
$root = New-Folder @{} "@{ Default = 'builder' }"
[void](New-Item -ItemType Directory (Join-Path $root 'machines'))
foreach ($n in 'builder', 'mini') { Copy-Item (Join-Path $examples "machines\$n.psd1") (Join-Path $root "machines\$n.psd1") }
$cfg = Get-MachinesConfig -Path $root -Now $now
Assert-Equal $cfg.Source 'folder' 'a folder is a folder source'
Assert-Equal @($cfg.Machines.Keys) @('builder', 'mini') 'machines come back ordered by name'
Assert-Equal $cfg.Default 'builder' 'Default comes from config.psd1'
Assert-Equal (@($cfg.Warnings).Count) 0 'the examples load without a warning'
$b = $cfg.Machines['builder']
Assert-Equal $b.State 'enabled' 'builder is enabled'
Assert-Equal $b.Os 'windows' 'builder Os'
Assert-Equal $b.Root 'C:\mq' 'builder Root'
Assert-Equal $b.Transport 'ssh' 'builder Transport'
Assert-Equal $b.Alias 'builder' 'builder Alias'
Assert-Equal $b.MaxJobs 4 'builder MaxJobs'
Assert-Equal $b.MemGb 32 'builder MemGb'
Assert-Equal $b.Threads 16 'builder Threads'
Assert-Equal $b.KeepFreeGb 6 'builder KeepFreeGb'
Assert-Equal $b.CargoBuildJobs $null 'an unset number is $null'
Assert-Equal (@($b.Classes).Count) 0 'builder Classes are empty'
Assert-Equal (@($b.Maintenance).Count) 0 'builder has no maintenance window'
$mi = $cfg.Machines['mini']
Assert-Equal $mi.State 'enabled' 'mini (the example) is enabled as shipped: a copy of it takes jobs at once'
Assert-True (@($mi.Env.Keys).Count -eq 0 -and @($mi.PathAppend).Count -eq 0) 'mini sets no Env and no PathAppend as shipped (the lines are commented out)'
Assert-Equal $mi.Root '~/mq' 'mini Root keeps ~/'
# the commented lines work once uncommented, and the state keys rewrite as `mq machine disable` does
$miOn = [IO.File]::ReadAllText((Join-Path $examples 'machines\mini.psd1')) -replace '(?m)^(\s*)# (Env = |PathAppend = )', '$1$2'
$miOn = Set-MachineStateText $miOn $false '2030-01-31T14:00:00+01:00' 'moved to another desk'
$rootMi = New-Folder @{ mini = $miOn }
$mi = (Get-MachinesConfig -Path $rootMi -Now $now).Machines['mini']
Assert-Equal $mi.State 'disabled' 'mini is disabled by its file'
Assert-Equal $mi.Why 'moved to another desk' 'mini shows its reason'
Assert-Equal $mi.Until ([DateTimeOffset]::Parse('2030-01-31T14:00:00+01:00')) 'mini shows its date'
Assert-Equal $mi.Enabled $false 'mini Enabled is false'
Assert-Equal $mi.Env.BUILD_MODE 'ci' 'mini Env'
Assert-Equal @($mi.PathAppend) @('/opt/tools/bin') 'mini PathAppend'
$later = Get-MachinesConfig -Path $rootMi -Now ([datetime]'2031-01-01T00:00:00')
Assert-Equal $later.Machines['mini'].State 'enabled' 'mini reads as enabled once its date has passed'
Assert-Equal $later.Machines['mini'].Expired $true 'and says the disable expired'

# ---- a bad file never stops the rest ----
$root = New-Folder @{
    builder = $okFile
    broken = "@{ Alias = 'x' "
    Upper = $okFile
    clash = "@{ Alias = 'BOX'; Os = 'windows'; Root = 'C:\mq' }"
    notatable = '@(1, 2)'
    desktop = "@{ Alias = 'dd'; Os = 'windows'; Root = 'C:\mq' }"
    worse = "@{ Alias = 'w'; Os = 'beos'; Root = 'C:\mq'; MaxJobs = 0 }"
}
Write-TestFile (Join-Path $root 'machines\builder.psd1.bak') $okFile
Write-TestFile (Join-Path $root 'machines\notes.txt') 'not a machine'
Write-TestFile (Join-Path $root 'machines\.removed\old-20260101-000000.psd1') $okFile
$cfg = Get-MachinesConfig -Path $root -Now $now
Assert-Equal @($cfg.Machines.Keys) @('broken', 'builder', 'clash', 'desktop', 'notatable', 'Upper', 'worse') 'only the *.psd1 files of machines\ are machines (.bak, .txt, .removed are not)'
Assert-Equal $cfg.Machines['builder'].State 'enabled' 'a valid machine stays enabled beside bad ones'
foreach ($n in 'broken', 'Upper', 'clash', 'notatable', 'desktop', 'worse') {
    $m = $cfg.Machines[$n]
    Assert-True ($m.State -eq 'invalid' -and -not $m.Enabled -and $m.DisabledReason -like 'invalid config: *') "$n reads as disabled with an invalid-config reason"
}
Assert-True ($cfg.Machines['broken'].DisabledReason -like '*not valid PowerShell data*') 'a syntax error is named'
Assert-True ($cfg.Machines['clash'].DisabledReason -like "*Alias 'BOX' is already used by machine 'builder'*") 'a second machine with the same alias is refused, case-insensitively'
Assert-True ($cfg.Machines['notatable'].DisabledReason -like '*must hold one hashtable*' -or $cfg.Machines['notatable'].DisabledReason -like '*not valid PowerShell data*') 'a file that is not a hashtable is named'
Assert-True ($cfg.Machines['desktop'].DisabledReason -like "*dispatcher's name*") 'a machine named like the dispatcher is invalid'
Assert-True ($cfg.Machines['Upper'].DisabledReason -like '*lowercase word*') 'a name with a capital is invalid'
Assert-True ($cfg.Machines['worse'].DisabledReason -like '*Os must be*' -and $cfg.Machines['worse'].DisabledReason -like '*MaxJobs must*') 'every error of a file is listed'
Assert-Equal (Get-MachinesConfig -Path $root -Now $now -DispatcherName 'box').Machines['desktop'].State 'enabled' 'with another dispatcher name desktop is a valid machine name'
Assert-True (-not ((Get-MachinesConfig -Path $root -Now $now).Machines['broken'].DisabledReason.Contains($root))) 'a reason never holds the folder path'

# ---- defaults from the project ----
$root = New-Folder @{ a = "@{ Alias = 'a1'; Os = 'windows'; Root = 'C:\mq' }"; b = "@{ Alias = 'b1'; Os = 'windows'; Root = 'C:\mq'; KeepFreeGb = 1; MemGb = 8; MaxJobs = 2 }" }
$cfg = Get-MachinesConfig -Path $root -Now $now -Defaults @{ KeepFreeGb = 3; Threads = 8; Alias = 'zzz'; Enabled = $false }
Assert-Equal $cfg.Machines['a'].KeepFreeGb 3 'a project default fills a missing key'
Assert-Equal $cfg.Machines['a'].Threads 8 'a second project default'
Assert-Equal $cfg.Machines['b'].KeepFreeGb 1 'the machine file wins over a default'
Assert-Equal $cfg.Machines['a'].Alias 'a1' 'a default never sets the Alias'
Assert-Equal $cfg.Machines['a'].State 'enabled' 'a default never disables a machine'
$cfg = Get-MachinesConfig -Path $root -Now $now -Defaults @{ MaxJobs = 99 }
Assert-Equal $cfg.Machines['b'].State 'enabled' 'a machine with its own values ignores a bad default'
Assert-Equal $cfg.Machines['a'].State 'invalid' 'a default that breaks the rules makes the machine invalid'
# L4: the defaults are checked with the machine rules, and an error that comes from one names MachineDefaults
$cfg = Get-MachinesConfig -Path $root -Now $now -Defaults @{ MaxJobs = 'two'; Root = 'C:\other' }
Assert-True ($cfg.Machines['a'].State -eq 'invalid' -and "$($cfg.Machines['a'].Errors)" -match 'MachineDefaults: MaxJobs must be') 'L4: an error that comes from a default names MachineDefaults'
Assert-True ($cfg.Machines['b'].State -eq 'enabled' -and $cfg.Machines['b'].Root -eq 'C:\mq') 'L4: a machine with its own value is fine, and an identity default (Root) sets nothing'
Assert-Equal @($cfg.Warnings | Where-Object { $_ -match '^MachineDefaults: MaxJobs must be' }).Count 1 'L4: the load warns once about the default, naming MachineDefaults'
Assert-Equal @((Get-MachinesConfig -Path $root -Now $now -Defaults @{ KeepFreeGb = 3; Threads = 8; Alias = 'zzz'; Enabled = $false }).Warnings).Count 0 'L4: good defaults (and ignored identity keys) make no warning at load'
$env:MQ_JOBS_DIR = New-TestRoot
$pe = New-TestRoot
Write-TestFile (Join-Path $pe 'machine-queue.psd1') "@{ MachineDefaults = @{ MaxJobs = 'two' } }"
$se = Get-MqSetup -Dir $pe -Now $now -MachinesPath $root -NoSnapshot
Assert-True (@($se.Machines.Warnings) -match '^MachineDefaults: MaxJobs must be') 'L4: Get-MqSetup carries the warning'
Remove-Item Env:MQ_JOBS_DIR

# ---- paths ----
Assert-Throws { Get-MachinesConfig -Path (Join-Path (New-TestRoot) 'absent') } 'not found' 'an explicit path that does not exist throws'
$env:MQ_MACHINES = Join-Path (New-TestRoot) 'absent'
Assert-Throws { Get-MachinesConfig } 'not found' 'MQ_MACHINES naming a missing path throws'
Remove-Item Env:MQ_MACHINES
$empty = New-TestRoot
Assert-Equal (@((Get-MachinesConfig -Path $empty).Machines.Keys).Count) 0 'a folder without machines\ has no machines'
$env:MQ_MACHINES = $root
Assert-Equal @((Get-MachinesConfig -Now $now).Machines.Keys) @('a', 'b') 'MQ_MACHINES is the default path'
Remove-Item Env:MQ_MACHINES
$root2 = New-Folder @{ a = $okFile } "@{ Default = 'nope' }"
Assert-True (@((Get-MachinesConfig -Path $root2).Warnings) -match "Default 'nope' names no machine") 'a Default that names no machine warns'

# ---- a legacy single file ----
$legacy = Join-Path (New-TestRoot) 'machines.psd1'
Write-TestFile $legacy @'
@{
    Default  = 'builder'
    Machines = @{
        builder = @{ Alias = 'a1'; Os = 'windows'; Root = 'C:\mq\'; Slots = 4; TestThreads = 6; MemGb = 20; Threads = 12; Classes = @('x', 'y') }
        mini    = @{ Alias = 'a2'; Os = 'macos'; Root = '~/mq'; Slots = 2; MaxJobs = 3; Tool = $true; ToolRoot = '~/g' }
    }
}
'@
$cfg = Get-MachinesConfig -Path $legacy -Now $now
Assert-Equal $cfg.Source 'legacy' 'a file is a legacy source'
Assert-Equal $cfg.Default 'builder' 'a legacy file holds Default'
Assert-Equal @($cfg.Machines.Keys) @('builder', 'mini') 'legacy machines'
$l = $cfg.Machines['builder']
Assert-Equal $l.State 'enabled' 'a legacy machine is valid'
Assert-Equal $l.MaxJobs 4 'Slots is read as MaxJobs'
Assert-Equal $l.Root 'C:\mq' 'a trailing separator of Root is dropped'
Assert-Equal $l.TestThreads 6 'TestThreads is kept'
Assert-Equal (@($l.Classes).Count) 0 'the legacy Classes list is dropped'
Assert-True (@($l.Warnings) -match 'legacy Classes list ignored') 'and says so'
Assert-True (@($l.Warnings) -match 'legacy Slots read as MaxJobs') 'a Slots machine says so'
Assert-Equal $cfg.Machines['mini'].MaxJobs 3 'MaxJobs wins over Slots'
Assert-Equal (Get-MachineProjectKey $cfg.Machines['mini'] 'app' 'ToolRoot') '~/g' 'a legacy top-level key is found through Get-MachineProjectKey'
Assert-Equal (Get-MachineProjectKey $cfg.Machines['mini'] 'app' 'Missing' 'dflt') 'dflt' 'a missing project key gives the default'
Write-TestFile $legacy "@{ Default = 'a' }"
Assert-Throws { Get-MachinesConfig -Path $legacy } 'no Machines table' 'a legacy file without Machines throws'
Write-TestFile $legacy "@{ Default = 'a'; Machines = @{ a = 5 } }"
Assert-True ((Get-MachinesConfig -Path $legacy).Machines['a'].State -eq 'invalid') 'a legacy entry that is not a hashtable is invalid'
$f = New-Folder @{ m = "@{ Alias = 'x'; Os = 'windows'; Root = 'C:\mq'; Project = @{ app = @{ ToolRoot = '/p' } }; Tool = `$true }" }
$mm = (Get-MachinesConfig -Path $f).Machines['m']
Assert-Equal (Get-MachineProjectKey $mm 'app' 'ToolRoot') '/p' 'a project key is read from Project.<project>'
Assert-Equal (Get-MachineProjectKey $mm 'other' 'ToolRoot') $null 'another project does not see it'
Assert-Equal (Get-MachineProjectKey $mm 'app' 'Tool') $null 'a folder machine does not fall back to a top-level key'

# ---- state, on the fake clock (a Monday, 2026-12-14) ----
function New-StateMachine([hashtable]$Set) {
    $c = Get-MachinesConfig -Path (New-Folder @{ m = ('@{ Alias = ''m1''; Os = ''windows''; Root = ''C:\mq''; ' + $Set.Text + ' }') }) -Now $Set.Now
    $c.Machines['m']
}
function Get-StateAt([string]$Text, [datetime]$At) { Get-MachineState (New-StateMachine @{ Text = $Text; Now = $At }) $At }
$mon = "Maintenance = @(@{ Day = 'Mon'; Time = '05:00'; Minutes = 90; Reason = 'weekly restart' })"
$s = Get-StateAt $mon ([datetime]'2026-12-14T05:30:00')
Assert-Equal $s.State 'maintenance' 'inside the window: maintenance'
Assert-Equal $s.Why 'weekly restart' 'with its reason'
Assert-Equal ([DateTimeOffset]$s.Until).DateTime ([datetime]'2026-12-14T06:30:00') 'until the end of the window'
Assert-Equal (Get-StateAt $mon ([datetime]'2026-12-14T05:00:00')).State 'maintenance' 'the start is inside'
Assert-Equal (Get-StateAt $mon ([datetime]'2026-12-14T06:30:00')).State 'enabled' 'the end is outside'
Assert-Equal (Get-StateAt $mon ([datetime]'2026-12-14T04:59:59')).State 'enabled' 'before the window: enabled'
Assert-Equal (Get-StateAt $mon ([datetime]'2026-12-15T05:30:00')).State 'enabled' 'another day: enabled'
$wrap = "Maintenance = @(@{ Day = 'Sun'; Time = '23:30'; Minutes = 120 })"
$s = Get-StateAt $wrap ([datetime]'2026-12-14T00:20:00')
Assert-Equal $s.State 'maintenance' 'a window that began on the day before is found'
Assert-Equal $s.Why 'maintenance' 'a window without a reason says maintenance'
Assert-Equal ([DateTimeOffset]$s.Until).DateTime ([datetime]'2026-12-14T01:30:00') 'and ends after midnight'
Assert-Equal (Get-StateAt $wrap ([datetime]'2026-12-13T23:45:00')).State 'maintenance' 'the same window before midnight'
Assert-Equal (Get-StateAt $wrap ([datetime]'2026-12-14T01:30:00')).State 'enabled' 'and its end'
$two = "Maintenance = @(@{ Day = 'Tue'; Time = '01:00'; Minutes = 30 }, @{ Day = 'Mon'; Time = '10:00'; Minutes = 60; Reason = 'second' })"
Assert-Equal (Get-StateAt $two ([datetime]'2026-12-14T10:30:00')).Why 'second' 'any of several windows counts'
Assert-Equal (Get-StateAt $mon ([datetime]::SpecifyKind([datetime]'2026-12-14T05:30:00', [DateTimeKind]::Local))).State 'maintenance' 'a Local clock value works'

$off = "Enabled = `$false; DisabledReason = 'rack move'; DisabledUntil = '2026-12-16T09:00:00+00:00'"
$s = Get-StateAt $off $now
Assert-Equal $s.State 'disabled' 'disabled until a later date'
Assert-Equal $s.Why 'rack move' 'with the reason'
Assert-Equal $s.Until ([DateTimeOffset]::Parse('2026-12-16T09:00:00+00:00')) 'and the date'
Assert-Equal (Get-StateAt $off ([datetime]'2026-12-16T12:00:00')).State 'enabled' 'past the date it reads as enabled'
Assert-Equal (Get-StateAt $off ([datetime]'2026-12-16T12:00:00')).Expired $true 'and says the disable expired'
$forever = "Enabled = `$false; DisabledReason = 'retired'"
$s = Get-StateAt $forever ([datetime]'2040-01-01T00:00:00')
Assert-True ($s.State -eq 'disabled' -and $null -eq $s.Until) 'no date: disabled until enabled, never expires'
$both = "$mon; Enabled = `$false; DisabledReason = 'x'; DisabledUntil = '2030-01-01T00:00:00Z'"
Assert-Equal (Get-StateAt $both ([datetime]'2026-12-14T05:30:00')).State 'disabled' 'disabled wins over maintenance'
$bothExpired = "$mon; Enabled = `$false; DisabledReason = 'x'; DisabledUntil = '2026-12-01T00:00:00Z'"
$s = Get-StateAt $bothExpired ([datetime]'2026-12-14T05:30:00')
Assert-True ($s.State -eq 'maintenance' -and $s.Expired) 'an expired disable falls through to maintenance'
$s = Get-StateAt 'Enabled = $false' $now
Assert-True ($s.State -eq 'invalid' -and $s.Why -like 'invalid config: *DisabledReason*') 'a disable without a reason is invalid'

# ---- the snapshot ----
$jobs = New-TestRoot
$root = New-Folder @{
    builder = "@{ Alias = 'secret-alias'; Os = 'windows'; Root = 'C:\zq-root'; $mon }"
    mini = "@{ Alias = 'other-alias'; Os = 'macos'; Root = '~/zq-root'; Enabled = `$false; DisabledReason = 'moved'; DisabledUntil = '2030-01-31T14:00:00+01:00' }"
    'ci-box' = "@{ Alias = 'third-alias'; Os = 'windows'; Root = 'C:\zq-root'; Enabled = `$false; DisabledReason = 'old'; DisabledUntil = '2026-01-01T00:00:00Z' }"
    bad = "@{ Alias = 'bad-alias'; Os = 'beos'; Root = 'C:\zq-root' }"
}
$cfg = Get-MachinesConfig -Path $root -Now $now
Assert-True (Write-MachinesSnapshot $jobs $cfg $now) 'the first snapshot is written'
$file = Join-Path $jobs 'machines.json'
$text = [IO.File]::ReadAllText($file)
$j = $text | ConvertFrom-Json
Assert-Equal $j.schema 'mq-machines/1' 'schema'
Assert-Equal $j.at ([DateTimeOffset]$now).ToUnixTimeMilliseconds() 'at is epoch milliseconds of the clock'
Assert-Equal @($j.machines | ForEach-Object { $_.name }) @('bad', 'builder', 'ci-box', 'mini') 'one entry per machine, by name'
$by = @{}; foreach ($e in $j.machines) { $by[$e.name] = $e }
Assert-True ($by['builder'].enabled -and $by['builder'].reason -eq '' -and $null -eq $by['builder'].disabledUntil) 'an enabled machine'
Assert-Equal (@($by['builder'].maintenance).Count) 1 'its maintenance window is listed'
Assert-Equal ($by['builder'].maintenance[0] | ForEach-Object { "$($_.day) $($_.time) $($_.minutes) $($_.reason)" }) 'Mon 05:00 90 weekly restart' 'with day, time, minutes and reason'
Assert-True (-not $by['mini'].enabled -and $by['mini'].reason -eq 'moved' -and $by['mini'].disabledUntil -eq '2030-01-31T14:00:00+01:00') 'a disabled machine: reason and date'
Assert-True ($by['ci-box'].enabled -and $null -eq $by['ci-box'].disabledUntil) 'an expired disable reads as enabled'
Assert-True (-not $by['bad'].enabled -and $by['bad'].invalid -like '*Os must be*' -and $by['bad'].reason -like 'invalid config: *') 'an invalid machine: disabled with the reason and the errors'
Assert-True ($null -eq $by['builder'].invalid) 'a valid machine has no invalid text'
Assert-Equal $by['mini'].os 'macos' 'os'
Assert-Equal $by['mini'].transport 'ssh' 'transport'
Assert-NotMatch $text 'zq-root|secret-alias|other-alias|third-alias|bad-alias' 'no alias or root in the snapshot'
Assert-Match $text '"machines":\s*\[' 'machines is a JSON array'
Assert-True (-not (Test-Path (Join-Path $jobs 'machines.json.*.tmp'))) 'no temp file is left'
Assert-Equal (@(Get-ChildItem $jobs).Count) 1 'the jobs dir holds only machines.json'

$stamp = (Get-Item $file).LastWriteTimeUtc
Assert-True (-not (Write-MachinesSnapshot $jobs $cfg ($now.AddMinutes(5)))) 'an unchanged config writes nothing, whatever the time'
Assert-Equal (Get-Item $file).LastWriteTimeUtc $stamp 'and the file is not touched'
Assert-Equal ([IO.File]::ReadAllText($file)) $text 'with the same content'
Assert-True (-not (Write-MachinesSnapshot $jobs (Get-MachinesConfig -Path $root -Now ($now.AddMinutes(30))) ($now.AddMinutes(30)))) 'a reload at another time with the same output writes nothing'
$cfg2 = Get-MachinesConfig -Path $root -Now ([datetime]'2026-12-14T05:30:00')
Assert-True ((Write-MachinesSnapshot $jobs $cfg2 ([datetime]'2026-12-14T05:30:00')) -eq $false) 'maintenance does not change the snapshot (the windows are listed either way)'
Write-TestFile (Join-Path $root 'machines\mini.psd1') "@{ Alias = 'other-alias'; Os = 'macos'; Root = '~/zq-root' }"
$cfg3 = Get-MachinesConfig -Path $root -Now $now
Assert-True (Write-MachinesSnapshot $jobs $cfg3 ($now.AddMinutes(10))) 'enabling a machine writes the snapshot again'
$j3 = [IO.File]::ReadAllText($file) | ConvertFrom-Json
Assert-Equal $j3.at ([DateTimeOffset]($now.AddMinutes(10))).ToUnixTimeMilliseconds() 'with the new time'
Assert-True (@($j3.machines | Where-Object { $_.name -eq 'mini' })[0].enabled) 'mini is enabled in it'
$one = New-Folder @{ solo = $okFile }
$jobs2 = Join-Path (New-TestRoot) 'not\yet\there'
Assert-True (Write-MachinesSnapshot $jobs2 (Get-MachinesConfig -Path $one -Now $now) $now) 'a missing jobs dir is created'
Assert-Match ([IO.File]::ReadAllText((Join-Path $jobs2 'machines.json'))) '"machines":\s*\[\s*\{' 'one machine is still a JSON array'
$none = Get-MachinesConfig -Path (New-TestRoot) -Now $now
Assert-Match (ConvertTo-MachinesSnapshot $none $now) '"machines":\s*\[\s*\]' 'no machines is an empty JSON array'

# ---- mq machine list / probe, in this process ----
$root = New-Folder @{
    builder = "@{ Alias = 'builder'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 5; MemGb = 20; Threads = 12; Classes = @('win', 'gate') }"
    mini = "@{ Alias = 'mini'; Os = 'macos'; Root = '~/mq'; Enabled = `$false; DisabledReason = 'moved'; DisabledUntil = '2026-12-16T09:00:00+00:00' }"
    'ci-box' = "@{ Alias = 'ci-box'; Os = 'windows'; Root = 'C:\mq'; $mon }"
    bad = "@{ Alias = 'bad'; Os = 'beos'; Root = 'C:\mq' }"
} "@{ Default = 'builder' }"
$cfg = Get-MachinesConfig -Path $root -Now ([datetime]'2026-12-14T05:30:00')
$lines = @(Format-MachineList $cfg)
Assert-Equal $lines.Count 4 'one line per machine'
Assert-Match $lines[0] '^bad\s+ssh bad\s+\?\s+jobs \?, \? GB, \? thr\s+classes: all\s+probe: -\s+invalid: Os must be' 'an invalid machine: unknown values show ?'
Assert-Match $lines[1] '^builder \*\s+ssh builder\s+windows\s+5 jobs, 20 GB, 12 thr\s+classes: win,gate\s+probe: -\s+enabled$' 'the default machine is starred, capacity and classes show'
Assert-Match $lines[2] '^ci-box\s+ssh ci-box\s+windows\s+.*maintenance now \(until \w{3} 06:30\): weekly restart$' 'a machine in a maintenance window'
Assert-Match $lines[3] '^mini\s+ssh mini\s+macos\s+.*disabled until \w{3} 09:00: moved$|^mini\s+ssh mini\s+macos\s+.*disabled until \w{3} \d\d:\d\d: moved$' 'a disabled machine shows its date and reason'
Assert-Equal ((@(Format-MachineList (Get-MachinesConfig -Path (New-TestRoot))))[0]) 'no machines (add one with mq machine add)' 'no machines: a hint'
$jl = (ConvertTo-MachineListJson $cfg) | ConvertFrom-Json
Assert-Equal $jl.default 'builder' 'list --json: default'
Assert-Equal @($jl.machines | ForEach-Object { $_.name }) @('bad', 'builder', 'ci-box', 'mini') 'list --json: machines'
$jb = @($jl.machines | Where-Object { $_.name -eq 'builder' })[0]
Assert-True ($jb.alias -eq 'builder' -and $jb.root -eq 'C:\mq' -and $jb.maxJobs -eq 5 -and $jb.state -eq 'enabled' -and $jb.default) 'list --json: a machine'
Assert-Equal (@($jb.classes)) @('win', 'gate') 'list --json: classes'

# ---- the setup: user config, project config, machines ----
$jobs = New-TestRoot
$env:MQ_JOBS_DIR = $jobs
$proj = New-TestRoot
Write-TestFile (Join-Path $proj 'machine-queue.psd1') "@{ Name = 'app'; Dispatcher = @{ Name = 'box' }; MachineDefaults = @{ KeepFreeGb = 2 } }"
$root = New-Folder @{ box = $okFile; other = "@{ Alias = 'o'; Os = 'windows'; Root = 'C:\mq' }" } "@{ Default = 'other' }"
$setup = Get-MqSetup -Dir $proj -Now $now -MachinesPath $root
Assert-Equal $setup.Project.Name 'app' 'setup: the project config'
Assert-Equal $setup.Machines.Default 'other' 'setup: the user config'
Assert-Equal $setup.Machines.Machines['box'].State 'invalid' "setup: the project's dispatcher name is passed to the machines"
Assert-Equal $setup.Machines.Machines['other'].KeepFreeGb 2 "setup: the project's MachineDefaults are passed to the machines"
Assert-True (Test-Path (Join-Path $jobs 'machines.json')) 'setup: the snapshot lands in MQ_JOBS_DIR'
Remove-Item (Join-Path $jobs 'machines.json')
[void](Get-MqSetup -Dir $proj -Now $now -MachinesPath $root -NoSnapshot)
Assert-True (-not (Test-Path (Join-Path $jobs 'machines.json'))) 'setup: -NoSnapshot writes nothing'
$env:MQ_JOBS_DIR = Join-Path (Join-Path $jobs 'machines.json') 'sub'
Remove-Item (Join-Path $jobs 'machines.json') -ErrorAction SilentlyContinue
Write-TestFile (Join-Path $jobs 'machines.json') 'x'
$s2 = Get-MqSetup -Dir $proj -Now $now -MachinesPath $root
Assert-True (@($s2.Machines.Warnings) -match 'snapshot not written') 'setup: a snapshot that cannot be written is a warning, not a failure'
Remove-Item Env:MQ_JOBS_DIR

# M1: the class names of the project's ranking reach the validation of each machine (a Classes typo was silent: no loader passed them)
$pr1 = New-TestRoot
Write-TestFile (Join-Path $pr1 'ranking.psd1') "@{ DefaultClass = 'test'; Classes = @{ test = @{ 'os:windows' = @{ Run = 1; Sync = 0 } }; gate = @{ 'os:windows' = @{ Run = 1; Sync = 0 } } } }"
Write-TestFile (Join-Path $pr1 'machine-queue.psd1') "@{ Ranking = 'ranking.psd1' }"
$rootC = New-Folder @{
    typo = "@{ Alias = 'typo'; Os = 'windows'; Root = 'C:\mq'; Classes = @('tset') }"
    fine = "@{ Alias = 'fine'; Os = 'windows'; Root = 'C:\mq'; Classes = @('test', 'gate') }"
    open = "@{ Alias = 'open'; Os = 'windows'; Root = 'C:\mq' }"
}
$suC = Get-MqSetup -Dir $pr1 -Now $now -MachinesPath $rootC -NoSnapshot
Assert-True (@($suC.Machines.Machines['typo'].Warnings) -match "Classes: the project's ranking has no class 'tset'") 'M1: Classes = @(tset) warns, naming the class (mq machine list and probe print it)'
Assert-Equal (@($suC.Machines.Machines['fine'].Warnings).Count + @($suC.Machines.Machines['open'].Warnings).Count) 0 'M1: a machine whose classes the ranking has, or with no Classes, has no warning'
Assert-Equal @($suC.Machines.Machines['typo'].Errors).Count 0 'M1: the warning does not make the machine invalid'
Assert-Equal (@(Get-RankingClassNames $suC.Project) | Sort-Object) @('gate', 'test') 'M1: Get-RankingClassNames reads the class names of the ranking file'
Assert-Equal @(Get-RankingClassNames (Get-ProjectConfig -Dir (New-TestRoot))).Count 0 'M1: a project with no ranking has no class names (nothing is warned)'
$pr2 = New-TestRoot; Write-TestFile (Join-Path $pr2 'machine-queue.psd1') "@{ Ranking = 'broken.psd1' }"; Write-TestFile (Join-Path $pr2 'broken.psd1') '@{ Classes = '
Assert-Equal @(Get-RankingClassNames (Get-ProjectConfig -Dir $pr2)).Count 0 'M1: a ranking file that does not parse gives no class names (and no crash)'
Assert-Equal @(Get-MqSetup -Dir $pr2 -Now $now -MachinesPath $rootC -NoSnapshot).Count 1 'M1: setup still works then'

# L4 (R4): the snapshot is written without the project's MachineDefaults (it is one file per jobs dir, shared by every project that uses it)
$jobs4 = New-TestRoot; $env:MQ_JOBS_DIR = $jobs4
$root4 = New-Folder @{ a = $okFile }
$pA = New-TestRoot; Write-TestFile (Join-Path $pA 'machine-queue.psd1') "@{ Name = 'pa' }"
$pB = New-TestRoot; Write-TestFile (Join-Path $pB 'machine-queue.psd1') "@{ Name = 'pb'; MachineDefaults = @{ MaxJobs = 'two' } }"
[void](Get-MqSetup -Dir $pA -Now $now -MachinesPath $root4)
$snapA = [IO.File]::ReadAllText((Join-Path $jobs4 'machines.json'))
$setB = Get-MqSetup -Dir $pB -Now $now -MachinesPath $root4
Assert-Equal $setB.Machines.Machines['a'].State 'invalid' 'L4 R4: the project with a bad default sees the machine invalid'
Assert-Equal ([IO.File]::ReadAllText((Join-Path $jobs4 'machines.json'))) $snapA 'L4 R4: and the snapshot is what the machine files say (the same as project A wrote)'
Remove-Item Env:MQ_JOBS_DIR

# L1 (R5): a snapshot whose swap fails leaves no temp file; the temp file of a killed writer is deleted once it is over an hour old
$j5 = New-TestRoot
$root5 = New-Folder @{ box = $okFile }
$cfg5 = Get-MachinesConfig -Path $root5 -Now $now
[void](Write-MachinesSnapshot $j5 $cfg5 $now)
$hold5 = [IO.File]::Open((Join-Path $j5 'machines.json'), 'Open', 'Read', 'Read')
$cfg5.Machines['box'].State = 'disabled'; $cfg5.Machines['box'].Why = 'changed'
$err5 = ''
try { [void](Write-MachinesSnapshot $j5 $cfg5 $now) } catch { $err5 = $_.Exception.Message } finally { $hold5.Dispose() }
Assert-True ($err5 -and @(Get-ChildItem $j5 -Filter '*.tmp').Count -eq 0) "L1: a snapshot swap that fails (a reader holds the file) throws and leaves no temp file ($err5)"
$oldTmp = Join-Path $j5 'machines.json.4242.tmp'; $newTmp = Join-Path $j5 'machines.json.4243.tmp'; $otherTmp = Join-Path $j5 'other.tmp'
foreach ($t in $oldTmp, $newTmp, $otherTmp) { Write-TestFile $t 'x' }
foreach ($t in $oldTmp, $otherTmp) { (Get-Item $t).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-2) }
[void](Write-MachinesSnapshot $j5 $cfg5 $now)
Assert-True (-not (Test-Path $oldTmp) -and (Test-Path $newTmp) -and (Test-Path $otherTmp)) 'L1: a snapshot write deletes an old machines.json.<pid>.tmp, and keeps a young one and a file of another name'
$root5b = New-Folder @{ box = $okFile }
$mOld = Join-Path $root5b 'machines\box.psd1.4242.tmp'; $mImp = Join-Path $root5b 'machines\box.psd1.import.tmp'; $mNew = Join-Path $root5b 'machines\box.psd1.4243.tmp'
foreach ($t in $mOld, $mImp, $mNew) { Write-TestFile $t 'x' }
foreach ($t in $mOld, $mImp) { (Get-Item $t).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-90) }
$c5b = Get-MachinesConfig -Path $root5b -Now $now
Assert-True (-not (Test-Path $mOld) -and -not (Test-Path $mImp) -and (Test-Path $mNew) -and @($c5b.Machines.Keys).Count -eq 1) 'L1: loading the machines deletes the temp files of a killed writer over an hour old, keeps a young one, and they are no machines'

# L2 (R6): a machine file that is invalid while it is young may be half written: the machine is "settling" until the file is old or was read invalid 5 s ago
$s6 = New-Folder @{}
$f6 = Join-Path $s6 'machines\half.psd1'
Write-TestFile $f6 ''
$h1 = (Get-MachinesConfig -Path $s6 -Now $now).Machines['half']
Assert-True ($h1.State -eq 'invalid' -and $h1.Settling) 'L2: an empty (just created) machine file reads invalid and settling'
Write-TestFile $f6 $okFile
$h2 = (Get-MachinesConfig -Path $s6 -Now $now).Machines['half']
Assert-True ($h2.State -eq 'enabled' -and -not $h2.Settling) 'L2: the next reading finds it complete: enabled, no longer settling'
Write-TestFile $f6 ''; (Get-Item $f6).LastWriteTimeUtc = [DateTime]::UtcNow.AddSeconds(-30)
$h3 = (Get-MachinesConfig -Path $s6 -Now $now).Machines['half']
Assert-True ($h3.State -eq 'invalid' -and -not $h3.Settling) 'L2: a file that is invalid and 30 s old is not settling (permanent)'
Write-TestFile $f6 ''
$h4 = (Get-MachinesConfig -Path $s6 -Now $now).Machines['half']
$script:MachineSettleGapSec = 0
try { $h5 = (Get-MachinesConfig -Path $s6 -Now $now).Machines['half'] } finally { $script:MachineSettleGapSec = 5 }
Assert-True ($h4.Settling -and -not $h5.Settling) 'L2: the same young file read invalid again the gap later (5 s; 0 here) is not settling'
$script:MachineSettleNow = { [DateTime]::UtcNow.AddSeconds(20) }
try { $h6 = (Get-MachinesConfig -Path $s6 -Now $now).Machines['half'] } finally { $script:MachineSettleNow = { [DateTime]::UtcNow } }
Assert-True (-not $h6.Settling) 'L2: and so is one that has become more than 10 s old'
Write-TestFile $f6 "@{ Alias = 'half'; Os = 'beos'; Root = 'C:\mq' }"
Assert-True ((Get-MachinesConfig -Path $s6 -Now $now).Machines['half'].Settling) 'L2: a young file with a validation error (not only a parse error) may be half written too'

# ---- the bin/mq entry, in child processes ----
$exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$mq = Join-Path $repo 'bin\mq.ps1'
$jobs = New-TestRoot
$root = New-Folder @{
    builder = "@{ Alias = 'builder'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 2 }"
    mini = "@{ Alias = 'mini'; Os = 'macos'; Root = '~/mq'; Enabled = `$false; DisabledReason = 'moved' }"
}
Write-TestFile (Join-Path $proj 'empty.psd1') '@{}'
$env:MQ_MACHINES = $root; $env:MQ_JOBS_DIR = $jobs; $env:MQ_PROJECT_CONFIG = (Join-Path $proj 'empty.psd1')
function Invoke-Mq([string[]]$MqArgs, [string]$Via = 'ps1') {
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        if ($Via -eq 'cmd') { $out = @(& cmd.exe /c (Join-Path $repo 'bin\mq.cmd') @MqArgs 2>&1 | ForEach-Object { "$_" }) }
        else { $out = @(& $exe -NoProfile -ExecutionPolicy Bypass -File $mq @MqArgs 2>&1 | ForEach-Object { "$_" }) }
        @{ Code = $LASTEXITCODE; Text = ($out -join "`n") }
    } finally { $ErrorActionPreference = $old }
}
$r = Invoke-Mq 'machine', 'list'
Assert-Equal $r.Code 0 'mq machine list exits 0'
Assert-Match $r.Text 'builder\s+ssh builder\s+windows\s+2 jobs, \? GB, \? thr' 'list shows builder'
Assert-Match $r.Text 'mini\s+ssh mini\s+macos\s+.*disabled: moved' 'list shows mini disabled with its reason'
Assert-True (Test-Path (Join-Path $jobs 'machines.json')) 'list writes the snapshot'
$r = Invoke-Mq 'machine', 'list', '--json'
Assert-Equal $r.Code 0 'mq machine list --json exits 0'
Assert-Equal (@(($r.Text | ConvertFrom-Json).machines).Count) 2 'list --json prints JSON only'
$r = Invoke-Mq 'machine', 'list', '--nope'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'unknown option --nope') 'an unknown option exits 1'
$r = Invoke-Mq 'machine', 'list', 'builder'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'takes no names') 'list takes no names'
$r = Invoke-Mq 'machine', 'probe', '--config-only'
Assert-Equal $r.Code 0 'probe --config-only exits 0 when every config is valid, and calls no machine'
Assert-Match $r.Text 'builder: config ok' 'probe: builder ok'
Assert-Match $r.Text 'mini: config ok' 'probe works on a disabled machine'
Assert-NotMatch $r.Text 'agent probe|FAIL' 'probe --config-only says nothing of the agent'
$r = Invoke-Mq 'machine', 'probe', 'builder', '--json', '--config-only'
Assert-Equal $r.Code 0 'probe builder --json exits 0'
$pj = $r.Text | ConvertFrom-Json
Assert-True (@($pj).Count -eq 1 -and $pj.name -eq 'builder' -and $pj.configOk) 'probe --json lists the named machine only'
$r = Invoke-Mq 'machine', 'probe', 'nosuch'
Assert-True ($r.Code -eq 1 -and $r.Text -match "no machine 'nosuch' \(have: builder, mini\)") 'probe of an unknown machine exits 1 and lists the names'
Write-TestFile (Join-Path $root 'machines\bad.psd1') "@{ Alias = 'bad'; Os = 'beos'; Root = 'C:\mq' }"
$r = Invoke-Mq 'machine', 'probe', '--config-only'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'bad: config INVALID' -and $r.Text -match 'error: Os must be') 'probe exits 1 and names the error of an invalid machine'
Write-TestFile (Join-Path $root 'machines\fk.psd1') "@{ Transport = 'fake'; Os = 'macos' }"
$r = Invoke-Mq 'machine', 'probe', 'fk'
Assert-True ($r.Code -eq 0 -and $r.Text -match "fk: config ok" -and $r.Text -match "agent probe: none for transport 'fake'") 'probe of a machine with no agent (a fake one) says so and exits 0'
Remove-Item (Join-Path $root 'machines\fk.psd1')
$r = Invoke-Mq 'machine', 'list'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'bad\s.*invalid: Os must be') 'list still exits 0 with an invalid machine'
$r = Invoke-Mq 'machine', 'add', 'x'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'mq machine add <name> --ssh <alias> --os windows\|macos --root <path>') 'add without --ssh, --os and --root prints its usage and exits 1'
foreach ($c in 'remove', 'disable', 'enable') {
    $r = Invoke-Mq (@('machine', $c, 'x') + $(if ($c -eq 'disable') { @('--reason', 'r') } else { @() }))
    Assert-True ($r.Code -eq 1 -and $r.Text -match "mq machine ${c}: no machine 'x' \(have: bad, builder, mini\)") "machine ${c} of an unknown machine exits 1 and lists the names"
}
$r = Invoke-Mq 'machine', 'import', 'x'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'mq machine import: x is not a file') 'import of a missing file exits 1'
$r = Invoke-Mq 'machine', 'disable'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'mq machine disable: name one machine') 'disable without a name exits 1'
$r = Invoke-Mq 'machine', 'disable', 'builder', '--frob'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'mq machine disable: unknown option --frob') 'an option the command does not know exits 1'
$r = Invoke-Mq 'machine', 'disable', 'builder', '--reason'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'mq machine disable: --reason needs a value') 'an option without its value exits 1'
$r = Invoke-Mq 'job', '--', 'x'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'job: no class for this command' -and $r.Text -notmatch 'not built yet') 'mq job is wired to lib/job-main.ps1: a command with no class and no ranking is refused with exit 1'
$r = Invoke-Mq 'remote', '--', 'x'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'remote: no machine named' -and $r.Text -notmatch 'not built yet') 'mq remote is wired to lib/remote-main.ps1: no machine and no default is refused with exit 1'
$r = Invoke-Mq @()
Assert-True ($r.Code -eq 1 -and $r.Text -match 'usage: mq') 'mq alone prints the usage and exits 1'
$r = Invoke-Mq 'help'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'usage: mq') 'mq help exits 0'
$r = Invoke-Mq 'machine'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'usage: mq machine') 'mq machine alone prints its usage'
$r = Invoke-Mq 'frob'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'usage: mq') 'an unknown command exits 1'
$env:MQ_MACHINES = Join-Path $root 'absent'
$r = Invoke-Mq 'machine', 'list'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'mq: machines path .* not found') 'a missing MQ_MACHINES path exits 1 with a message'
$env:MQ_MACHINES = $root
$r = Invoke-Mq 'machine', 'probe', 'nosuch' 'cmd'
Assert-Equal $r.Code 1 'mq.cmd passes the exit code through'
$r = Invoke-Mq 'machine', 'probe', 'builder', '--config-only' 'cmd'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'builder: config ok') 'mq.cmd runs mq.ps1 with its arguments'

# M3: bin\mq.ps1 called from a PowerShell session starts a process of its own, so the caller's folder and variables stay as they were. (`mq job -Fake <dir> -Status` set
# MQ_MACHINES and MQ_JOBS_DIR in the caller's session and moved it to the top of the worktree.)
$fakeDir = New-TestRoot
$where = Join-Path $repo 'test'
$keep = (Get-Location).Path
$names = 'MQ_MACHINES', 'MQ_JOBS_DIR', 'MQ_PROJECT_CONFIG', 'MQ_SELFTEST_ONLY', 'MQ_LAUNCHED'
$before = @{}; foreach ($n in $names) { $before[$n] = [Environment]::GetEnvironmentVariable($n) }
Set-Location $where
$old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
try { $out = @(& $mq job -Fake $fakeDir -Status 2>&1 | ForEach-Object { "$_" }); $code = $LASTEXITCODE } finally { $ErrorActionPreference = $old }
$after = (Get-Location).Path
Set-Location $keep
$changed = @($names | Where-Object { [Environment]::GetEnvironmentVariable($_) -ne $before[$_] })
Assert-True ($out.Count -gt 0 -and $code -is [int]) "M3: the command ran (exit $code, $($out.Count) lines)"
Assert-Equal $after $where 'M3: mq.ps1 called from a session leaves the caller in its folder'
Assert-Equal ($changed -join ',') '' 'M3: and leaves its environment variables as they were (MQ_MACHINES, MQ_JOBS_DIR, MQ_SELFTEST_ONLY, MQ_LAUNCHED)'
$r = Invoke-Mq 'machine', 'help'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'usage: mq machine') 'M3: a process started with -File on mq.ps1 (what mq.cmd and the queue do) runs it as it is (no second process needed)'
foreach ($v in 'MQ_MACHINES', 'MQ_JOBS_DIR', 'MQ_PROJECT_CONFIG') { Remove-Item -Path "Env:$v" -ErrorAction SilentlyContinue }

# Low 3 and 4: the relaunch hands the arguments over as they are (an embedded double quote, an empty argument, a space), the child clears MQ_LAUNCHED and MQ_ARGV, and a redirected stderr
# holds no `#< CLIXML`. A copy of bin\mq.ps1 beside a stub `mq job` (it writes what it got), so the arguments and the environment the child saw are visible.
$stubRoot = New-TestRoot
foreach ($sub in 'bin', 'lib') { New-Item -ItemType Directory -Force (Join-Path $stubRoot $sub) | Out-Null }
Copy-Item -LiteralPath $mq -Destination (Join-Path $stubRoot 'bin\mq.ps1')
foreach ($l in 'config', 'machines', 'machine-state', 'machine-commands', 'mq-argv') { Copy-Item -LiteralPath (Join-Path $repo "lib\$l.ps1") -Destination (Join-Path $stubRoot "lib\$l.ps1") }
Write-TestFile (Join-Path $stubRoot 'lib\job-main.ps1') @'
function Invoke-JobMain([string[]]$a) {
    Write-Progress -Activity 'stub' -Status 'working'
    Write-Host ('ENV:[' + $env:MQ_LAUNCHED + '][' + $env:MQ_ARGV + ']')
    Write-Host ('ARGS:' + (ConvertTo-Json -InputObject @($a) -Compress))
    Write-Host ('CODES:' + ((@($a) | ForEach-Object { (($_.ToCharArray() | ForEach-Object { [int]$_ }) -join '.') }) -join '|'))
    [Console]::Error.WriteLine('stub-stderr')
    0
}
'@
$stubMq = Join-Path $stubRoot 'bin\mq.ps1'
function Invoke-Session([string]$Script) {
    # a child process that runs $Script in its session (as a person at a prompt would), its stdout and stderr read apart; ended by its pid past 120 s
    $psi = New-Object Diagnostics.ProcessStartInfo $exe, ('-NoProfile -ExecutionPolicy Bypass -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Script)))
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.RedirectStandardInput = $true
    foreach ($k in @($psi.EnvironmentVariables.Keys)) { if ("$k" -like 'MQ_*') { $psi.EnvironmentVariables.Remove($k) } }
    $p = [Diagnostics.Process]::Start($psi); $p.StandardInput.Close()
    $so = $p.StandardOutput.ReadToEndAsync(); $se = $p.StandardError.ReadToEndAsync()
    $done = $p.WaitForExit(120000)
    if (-not $done) { & taskkill.exe /PID $p.Id /T /F | Out-Null; [void]$p.WaitForExit(10000) }
    @{ Done = $done; Code = $(if ($done) { $p.ExitCode } else { -1 }); Out = $(if ($so.Wait(5000)) { $so.Result } else { '' }); Err = $(if ($se.Wait(5000)) { $se.Result } else { '' }) }
}
$sr = Invoke-Session "& '$stubMq' job 'two words' '' 'say `"hi`" now' -p x; exit `$LASTEXITCODE"
Add-Result ([bool]($sr.Done -and $sr.Code -eq 0)) 'relaunch: the stub command ran through the second process (exit 0)' "done=$($sr.Done) code=$($sr.Code) out=[$($sr.Out)] err=[$($sr.Err)]"
Assert-Match $sr.Out 'ARGS:\["two words","","say \\"hi\\" now","-p","x"\]' 'relaunch: an embedded double quote, an empty argument and a space reach the command as they were typed'
Assert-Match $sr.Out 'ENV:\[\]\[\]' 'relaunch: the child clears MQ_LAUNCHED and MQ_ARGV (the processes it starts do not see them)'
Assert-NotMatch ($sr.Out + $sr.Err) '#< CLIXML' 'relaunch: no #< CLIXML on a redirected stream'
$sr2 = Invoke-Session "& '$stubMq' job `"caf$([char]0xE9)$([char]0x2603)`"; exit `$LASTEXITCODE"
Assert-Match $sr2.Out 'CODES:99\.97\.102\.233\.9731\r?\n' 'relaunch: a non-ASCII argument (an e-acute, a snowman) arrives whole'
# a process started with -File on mq.ps1 (what mq.cmd and the queue do) takes its arguments from its own command line, and an MQ_ARGV left in its environment is not read
$fr = Invoke-Session "`$env:MQ_ARGV = 'bm90IGpzb24='; & '$exe' -NoProfile -File '$stubMq' job one two; exit `$LASTEXITCODE"
Assert-Match $fr.Out 'ARGS:\["one","two"\]' 'a -File run reads its own arguments, not a stray MQ_ARGV'

# Low 3 (round 3): a process that inherits MQ_LAUNCHED and MQ_ARGV while a relaunch waits (a sibling thread; bin\mq.cmd with its own arguments) must run its own arguments. MQ_ARGV is read
# only when the process's one argument is the nonce in MQ_LAUNCHED.
. (Join-Path $repo 'lib\mq-argv.ps1')
$stalePack = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('["stale","args"]'))      # (the pack of the older version too: a stale variable must not be read in any format)
$sl = Invoke-Session "`$env:MQ_LAUNCHED = '1'; `$env:MQ_ARGV = '$stalePack'; & '$exe' -NoProfile -File '$stubMq' job one two; exit `$LASTEXITCODE"
Assert-Match $sl.Out 'ARGS:\["one","two"\]' 'stale MQ_LAUNCHED + MQ_ARGV: a -File run with its own arguments runs them, not the stale ones'
Assert-Match $sl.Out 'ENV:\[\]\[\]' 'stale MQ_LAUNCHED + MQ_ARGV: ... and both variables are gone for the processes it starts'
$sl2 = Invoke-Session "`$env:MQ_LAUNCHED = 'abc123'; `$env:MQ_ARGV = '$(ConvertTo-MqArgvPack @('job', 'x', 'two words'))'; & '$exe' -NoProfile -File '$stubMq' abc123; exit `$LASTEXITCODE"
Assert-Match $sl2.Out 'ARGS:\["x","two words"\]' 'MQ_LAUNCHED + MQ_ARGV with the nonce as the only argument: the packed arguments run (what the relaunch does)'
$sl3 = Invoke-Session "`$env:MQ_LAUNCHED = 'abc123'; `$env:MQ_ARGV = '$(ConvertTo-MqArgvPack @('job', 'x'))'; & '$exe' -NoProfile -File '$stubMq' job abc123; exit `$LASTEXITCODE"
Assert-Match $sl3.Out 'ARGS:\["abc123"\]' 'MQ_LAUNCHED + MQ_ARGV with the nonce as one of two arguments: the packed arguments do not run'

# M2 (round 3): the arguments travel as plain text, no JSON: PowerShell 7's ConvertFrom-Json turns "2030-01-31T14:00:00+01:00" into a DateTime, and the command got another text.
# Pure string work, so Windows PowerShell 5.1 (the only one on this machine) runs the same code as 7; the structural check below holds on either.
$argvCases = @(
    @('machine', 'disable', 'builder', '--until', '2030-01-31T14:00:00+01:00'),
    @('job', '--', 'tool', '2030-01-31T14:00:00', '2030-01-31', '12:30', '1e3', '0x10', 'null', 'true', '[1,2]', '{"a":1}'),
    @('one', '', 'three'),
    @(''),
    @('', ''),
    @("say `"hi`" now", "it's", 'back\slash\', 'a,b', 'a:b', '=', '  spaced  '),
    @("caf$([char]0xE9)", ([string][char]0x2603), ([char]::ConvertFromUtf32(0x1F600))),
    @('line1' + [char]10 + 'line2'),
    @('x' * 5000)
)
foreach ($c in $argvCases) {
    $pk = ConvertTo-MqArgvPack ([string[]]$c); $back = @(ConvertFrom-MqArgvPack $pk)
    Assert-True (($back.Count -eq $c.Count) -and (@(0..($c.Count - 1) | Where-Object { $back[$_] -cne $c[$_] }).Count -eq 0) -and $pk -notmatch '[\[\]{}" ]' ) "argv pack: $($c.Count) argument(s) starting '$("$($c[0])".Substring(0, [Math]::Min(12, "$($c[0])".Length)))' come back as they went in, as plain text"
}
$noArgs = ConvertTo-MqArgvPack ([string[]]@())
Assert-True (@(ConvertFrom-MqArgvPack $noArgs).Count -eq 0 -and $noArgs -eq '0:') 'argv pack: no arguments is the marker 0:, and comes back as none'
Assert-True ((ConvertTo-MqArgvPack ([string[]]@(''))) -eq '1:' -and @(ConvertFrom-MqArgvPack '1:').Count -eq 1 -and @(ConvertFrom-MqArgvPack '1:')[0] -ceq '') 'argv pack: one empty argument is not "no arguments"'
Assert-True (@(ConvertFrom-MqArgvPack (ConvertTo-MqArgvPack ([string[]]@('2030-01-31T14:00:00+01:00'))))[0] -is [string]) 'argv pack: a date-like argument is a string, not a DateTime'
foreach ($bad in '', 'abc', '-1:', '2:YQ==', '1:@@@@', 'x:YQ==') {
    $threw = $false; try { [void]@(ConvertFrom-MqArgvPack $bad) } catch { $threw = $true }
    Assert-True $threw "argv pack: the damaged text '$bad' is refused, never read as arguments"
}
$mqAst = [Management.Automation.Language.Parser]::ParseFile($mq, [ref]$null, [ref]$null)
Assert-True (-not $mqAst.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and "$($n.GetCommandName())" -match '^(ConvertFrom|ConvertTo)-Json$' }, $true).Count) 'argv pack: bin\mq.ps1 does no JSON on its arguments (PowerShell 7 turns date-like strings into DateTime)'
$fx = Invoke-Session "& '$stubMq' job '2030-01-31T14:00:00+01:00' 2030-01-31 '12:30'; exit `$LASTEXITCODE"
Assert-Match $fx.Out 'ARGS:\["2030-01-31T14:00:00\+01:00","2030-01-31","12:30"\]' 'relaunch: date-like arguments reach the command unchanged'

# round 4: called from a session, `a,b` is one array argument and a bare `--` is gone from $args. The command must get what a -File run gives (mq remote -Probe -Machine builder,mini is in the setup guide)
function Get-ArgsLine($r) { if ($r.Out -match '(?m)^ARGS:(.*)$') { $Matches[1].Trim() } else { "no ARGS line: out=[$($r.Out)] err=[$($r.Err)]" } }
$sessWant = '["-Machine","mini,builder","--","cargo","test","-p","a,b","two words"]'
$sf = Invoke-Session "& '$exe' -NoProfile -File '$stubMq' job -Machine 'mini,builder' '--' cargo test -p 'a,b' 'two words'; exit `$LASTEXITCODE"
$ss = Invoke-Session "& '$stubMq' job -Machine mini,builder -- cargo test -p a,b 'two words'; exit `$LASTEXITCODE"
Assert-Equal (Get-ArgsLine $sf) $sessWant 'session args: a -File run gives the command line as typed (the reference)'
Assert-Equal (Get-ArgsLine $ss) (Get-ArgsLine $sf) 'session args: a call from a session gives the same arguments as the -File run (an array is "mini,builder", the -- stays)'
$ss2 = Invoke-Session "Write-Host before; & '$stubMq' job -x a,b -- tool; Write-Host after; exit `$LASTEXITCODE"
Assert-Equal (Get-ArgsLine $ss2) '["-x","a,b","--","tool"]' 'session args: ... also when the call is one statement of a longer line'
$ss3 = Invoke-Session "& '$stubMq' job -Machine mini,builder cargo; exit `$LASTEXITCODE"
Assert-Equal (Get-ArgsLine $ss3) '["-Machine","mini,builder","cargo"]' 'session args: with no -- on the line only the arrays change'
$ss4 = Invoke-Session "`$mq = '$stubMq'; & `$mq job -Machine mini,builder -- cargo; exit `$LASTEXITCODE"
Assert-Equal (Get-ArgsLine $ss4) '["-Machine","mini,builder","--","cargo"]' 'session args: ... and a call through a variable'
$ss5 = Invoke-Session "`$extra = @('x', 'y'); & '$stubMq' job @extra -- cargo; exit `$LASTEXITCODE"
Assert-True ($ss5.Code -eq 1 -and $ss5.Out -notmatch 'ARGS:' -and $ss5.Err -match 'mq\.cmd' -and $ss5.Out -notmatch 'mq\.cmd' -and $ss5.Err -notmatch 'CLIXML') 'session args: a -- whose place cannot be told (a splat on the line) is refused with a hint to use mq.cmd on stderr (plain text, no CLIXML), nothing is run'
function Get-ArgsLines($r) { @([regex]::Matches($r.Out, '(?m)^ARGS:(.*)$') | ForEach-Object { $_.Groups[1].Value.Trim() }) }
# round 5 (L1): the call is the one at the column PowerShell reports; another call or another command with a -- on the line must not decide it
$a1 = Invoke-Session "function other { }; `$mq = '$stubMq'; other -- x; & `$mq job -Status; exit `$LASTEXITCODE"
Assert-True ($a1.Code -eq 0 -and (Get-ArgsLines $a1) -join '|' -eq '["-Status"]') 'session args (A1): a call through a variable on a line where ANOTHER command has a -- runs (it was refused)'
$a2 = Invoke-Session "`$mq = '$stubMq'; & `$mq job -Status; & '$stubMq' job -- a; exit `$LASTEXITCODE"
Assert-True ((Get-ArgsLines $a2) -join '|' -eq '["-Status"]|["--","a"]') 'session args (A2): a call through a variable, then a named call with a -- on the same line: each gets its own arguments (the first ran as `["--","-Status"]`)'
$a3 = Invoke-Session "Set-Alias mqa '$stubMq'; mqa job -Status; & '$stubMq' job -- a; exit `$LASTEXITCODE"
Assert-True ((Get-ArgsLines $a3) -join '|' -eq '["-Status"]|["--","a"]') 'session args (A3): the same through an alias'
$a10 = Invoke-Session "`$two = @('a', 'b'); `$none = @(); & '$stubMq' job @two -- @none x; exit `$LASTEXITCODE"
Assert-True ($a10.Code -eq 1 -and $a10.Out -notmatch 'ARGS:' -and $a10.Err -match 'mq\.cmd') 'session args (A10): a call with splatted variables and a -- is refused (it ran as ["a","--","b","x"]: the -- in the wrong place)'
# L2: PowerShell removes only the first bare --; a second one is an argument already
$a4 = Invoke-Session "& '$stubMq' job -- cargo test -- --nocapture; exit `$LASTEXITCODE"
Assert-Equal ((Get-ArgsLines $a4) -join '|') '["--","cargo","test","--","--nocapture"]' 'session args (A4): only the first -- is put back (cargo test -- --nocapture keeps both)'
$a4b = Invoke-Session "& '$stubMq' job -x a,b -- cargo test -- --nocapture; exit `$LASTEXITCODE"
Assert-Equal ((Get-ArgsLines $a4b) -join '|') '["-x","a,b","--","cargo","test","--","--nocapture"]' 'session args (A4): ... with an array argument before them too'
$ss6 = Invoke-Session "& '$stubMq' job echo '--' 'a,b'; exit `$LASTEXITCODE"
Assert-Equal (Get-ArgsLine $ss6) '["echo","--","a,b"]' 'session args: a quoted "--" is an ordinary argument, nothing is lost and no hint'
# round 6 (L4): an array in a VARIABLE or an expression is its items, one argument each (it ran as "--release,-p,x"); only a comma list written on the line is joined with ","; an empty array is no argument
$b1 = Invoke-Session "`$x = @('--release', '-p', 'x'); & '$stubMq' job -- cargo build `$x; exit `$LASTEXITCODE"
Assert-Equal (Get-ArgsLine $b1) '["--","cargo","build","--release","-p","x"]' 'session args (L4): an array variable after -- is passed item by item (what mq.cmd passes: three arguments, not one "--release,-p,x")'
$b2 = Invoke-Session "`$x = @('--release', '-p', 'x'); & '$stubMq' job cargo build `$x; exit `$LASTEXITCODE"
Assert-Equal (Get-ArgsLine $b2) '["cargo","build","--release","-p","x"]' 'session args (L4): ... also with no -- on the line'
$b3 = Invoke-Session "& '$stubMq' job -Machine a,b -- x; exit `$LASTEXITCODE"
Assert-Equal (Get-ArgsLine $b3) '["-Machine","a,b","--","x"]' 'session args (L4): a comma list written on the line is still the text a,b'
$b4 = Invoke-Session "`$m = 'a','b'; & '$stubMq' job -Machine (`$m -join ',') -- x `$m; exit `$LASTEXITCODE"
Assert-Equal (Get-ArgsLine $b4) '["-Machine","a,b","--","x","a","b"]' 'session args (L4): a variable holding a list is its items, a string joined by the caller stays one argument'
$b5 = Invoke-Session "& '$stubMq' job -- -x @(); exit `$LASTEXITCODE"
Assert-Equal (Get-ArgsLine $b5) '["--","-x"]' 'session args (L4): an empty array @() is no argument (it added an empty one)'
$b6 = Invoke-Session "`$none = @(); & '$stubMq' job cargo `$none test; exit `$LASTEXITCODE"
Assert-Equal (Get-ArgsLine $b6) '["cargo","test"]' 'session args (L4): an empty array variable is no argument either'
$b7 = Invoke-Session "`$x = @('p', 'q'); & '$stubMq' job -Machine a,b cargo `$x; exit `$LASTEXITCODE"
Assert-Equal (Get-ArgsLine $b7) '["-Machine","a,b","cargo","p","q"]' 'session args (L4): a comma list and an array variable on one line each get their own rule'

Complete-Tests
