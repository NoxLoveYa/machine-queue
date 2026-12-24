# Tests of lib/config.ps1: search paths, the project config (discovery, defaults, validation, relative paths), the dispatcher merge, the
# user-wide config.psd1 and the example files. Temp folders only; nothing reads the real ~/.machine-queue.
#   powershell -NoProfile -File test\config.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'assert.ps1')
. (Join-Path $PSScriptRoot '..\lib\config.ps1')
$repo = Split-Path -Parent $PSScriptRoot
foreach ($v in 'MQ_MACHINES', 'MQ_JOBS_DIR', 'MQ_PROJECT_CONFIG') { Remove-Item -Path "Env:$v" -ErrorAction SilentlyContinue }

# ---- search paths ----
Assert-Equal (Get-MachinesPath) (Join-Path $HOME '.machine-queue') 'machines path defaults to ~/.machine-queue'
$env:MQ_MACHINES = 'X:\somewhere\machines'
Assert-Equal (Get-MachinesPath) 'X:\somewhere\machines' 'MQ_MACHINES wins over the default'
Remove-Item Env:MQ_MACHINES
Assert-Equal (Split-Path -Leaf (Get-JobsDir)) 'machine-queue' 'jobs dir defaults to <temp>\machine-queue'
$env:MQ_JOBS_DIR = 'X:\jobs'
Assert-Equal (Get-JobsDir) 'X:\jobs' 'MQ_JOBS_DIR wins over the default'
Remove-Item Env:MQ_JOBS_DIR

# ---- small checks ----
Assert-True (Test-MqNumber 1.5) 'a double is a number'
Assert-True (-not (Test-MqNumber '27')) 'a string is not a number'
Assert-True (-not (Test-MqInt 2.5)) 'a double is not a whole number'
Assert-True (Test-MqStringList @('a', 'b')) 'a list of strings'
Assert-True (-not (Test-MqStringList @('a', ''))) 'an empty string is not a list item'
Assert-True (-not (Test-MqStringList @{ a = 1 })) 'a hashtable is not a list of strings'
Assert-True (-not (Test-MqRegex '(unclosed')) 'a bad regular expression is refused'

# ---- project config: discovery ----
$env:MQ_MACHINES = New-TestRoot      # (no default config of this controller's user: test/default-config.test.ps1 has that step)
$d = New-TestRoot
Assert-Equal (Get-ProjectConfigPath $d) '' 'no project config found'
$p = Get-ProjectConfig -Dir $d
Assert-Equal $p.Source '' 'no config: Source is empty'
Assert-Equal $p.Prefix 'mq' 'Prefix defaults to mq'
Assert-Equal $p.Dispatcher.Name 'desktop' 'Dispatcher.Name defaults to desktop'
Assert-Equal $p.Dispatcher.Penalty 60 'Dispatcher.Penalty defaults to 60'
Assert-Equal $p.Dispatcher.SplitWaitMinutes 60 'Dispatcher.SplitWaitMinutes defaults to 60'
Assert-Equal $p.Dispatcher.Required $false 'Dispatcher.Required defaults to false'
Assert-Equal (@($p.Dispatcher.Wrapper).Count) 0 'Dispatcher.Wrapper defaults to empty'
Assert-Equal $p.Name (Split-Path -Leaf $d) 'Name defaults to the top folder name'
Assert-Equal (@($p.Presets).Count) 0 'Presets default to empty'
Assert-Equal $p.SyncMaxMb $null 'SyncMaxMb defaults to unset'

Write-TestFile (Join-Path $d '.machine-queue\project.psd1') "@{ Name = 'second' }"
Assert-Equal (Get-ProjectConfigPath $d) (Join-Path $d '.machine-queue\project.psd1') 'found in .machine-queue\project.psd1'
Write-TestFile (Join-Path $d 'machine-queue.psd1') "@{ Name = 'first' }"
Assert-Equal (Get-ProjectConfigPath $d) (Join-Path $d 'machine-queue.psd1') 'machine-queue.psd1 wins over .machine-queue\project.psd1'
Assert-Equal (Get-ProjectConfig -Dir $d).Name 'first' 'the config of the winning file is read'
$other = Join-Path $d 'other.psd1'
Write-TestFile $other "@{ Name = 'third' }"
$env:MQ_PROJECT_CONFIG = $other
Assert-Equal (Get-ProjectConfigPath $d) $other 'MQ_PROJECT_CONFIG wins over both'
Assert-Equal (Get-ProjectConfig -Dir $d).Name 'third' 'the config named by MQ_PROJECT_CONFIG is read'
$env:MQ_PROJECT_CONFIG = Join-Path $d 'missing.psd1'
Assert-Throws { Get-ProjectConfig -Dir $d } 'not found' 'MQ_PROJECT_CONFIG naming a missing file throws'
Remove-Item Env:MQ_PROJECT_CONFIG

$git = Get-Command git -ErrorAction SilentlyContinue
if ($git) {
    $g = New-TestRoot
    & git -C $g init -q 2>&1 | Out-Null
    Write-TestFile (Join-Path $g 'machine-queue.psd1') "@{ Name = 'top' }"
    $sub = Join-Path $g 'deep\er'
    [void](New-Item -ItemType Directory -Path $sub -Force)
    Assert-Equal (Get-ProjectConfig -Dir $sub).Name 'top' 'a folder inside a worktree finds the config at the worktree top'
    Assert-Equal ([IO.Path]::GetFullPath((Get-ProjectConfig -Dir $sub).Top)) ([IO.Path]::GetFullPath($g)) 'Top is the worktree top'
} else { Write-Host 'skip - git not found: worktree top test' }

# ---- project config: values and paths ----
$d = New-TestRoot
Write-TestFile (Join-Path $d 'ranking.psd1') '@{}'
Write-TestFile (Join-Path $d 'machine-queue.psd1') @"
@{
    Name = 'app'; Prefix = 'app'; Ranking = 'ranking.psd1'; Hooks = 'nope.ps1'; Limits = '$d\ranking.psd1'
    Presets = @('cargo'); Toolchain = 'stable'; SyncDenyPath = @('a/*', 'b'); SyncMaxMb = 50
    CargoClasses = @{ build = 'win-build' }; MachineDefaults = @{ KeepFreeGb = 3 }
    Classify = @( @{ Match = '^x'; Class = 'quick' }, @{ Env = 'FORCE'; Class = 'forced'; Reason = 'set by caller' } )
    Typo = 1
}
"@
$p = Get-ProjectConfig -Dir $d
Assert-Equal $p.Name 'app' 'Name is read'
Assert-Equal $p.Prefix 'app' 'Prefix is read'
Assert-Equal $p.Ranking (Join-Path $d 'ranking.psd1') 'a relative Ranking path is resolved against the config file folder'
Assert-Equal $p.Limits (Join-Path $d 'ranking.psd1') 'an absolute path is kept'
Assert-Equal $p.Hooks (Join-Path $d 'nope.ps1') 'a missing Hooks file still resolves'
Assert-True (@($p.Warnings) -match 'Hooks: file nope.ps1 not found') 'a missing file is a warning'
Assert-True (@($p.Warnings) -match 'Typo is not a known key') 'an unknown key is a warning'
Assert-True (@($p.Warnings) -match "no preset 'cargo'" -or (Test-Path (Join-Path $repo 'lib\presets\cargo.ps1'))) 'a preset the repo lacks is a warning (until it exists)'
Assert-Equal @($p.Presets) @('cargo') 'Presets are read'
Assert-Equal @($p.SyncDenyPath) @('a/*', 'b') 'SyncDenyPath is read'
Assert-Equal $p.SyncMaxMb 50 'SyncMaxMb is read'
Assert-Equal $p.CargoClasses.build 'win-build' 'CargoClasses is read'
Assert-Equal $p.MachineDefaults.KeepFreeGb 3 'MachineDefaults is read'
Assert-Equal (@($p.Classify).Count) 2 'Classify keeps its rules in order'
Assert-Equal $p.Classify[1].Class 'forced' 'Classify rule 2'

# ---- project config: validation ----
$bad = @(
    @{ Raw = @{ Name = 'has space' }; Err = 'Name must' }
    @{ Raw = @{ Prefix = 'Rc' }; Err = 'Prefix must' }
    @{ Raw = @{ Ranking = 5 }; Err = 'Ranking must be a non-empty string' }
    @{ Raw = @{ Presets = 'cargo' }; Err = $null }   # a single string is a list of one: allowed
    @{ Raw = @{ Presets = @('../evil') }; Err = 'not a preset name' }
    @{ Raw = @{ Classify = @(@{ Match = 'x' }) }; Err = 'Class is required' }
    @{ Raw = @{ Classify = @(@{ Class = 'a' }) }; Err = 'needs one of Match, Position or Env' }
    @{ Raw = @{ Classify = @(@{ Class = 'a'; Match = '(' }) }; Err = 'valid regular expression' }
    @{ Raw = @{ Classify = @(@{ Class = 'a'; Match = 'x'; Part = 'tail' }) }; Err = "Part must be 'all' or 'head'" }
    @{ Raw = @{ Classify = @('text') }; Err = 'Classify\[0\] must be a hashtable' }
    @{ Raw = @{ SyncMaxMb = 0 }; Err = 'SyncMaxMb must' }
    @{ Raw = @{ SyncDenyPath = @(1) }; Err = 'SyncDenyPath must' }
    @{ Raw = @{ Cargo = 'x' }; Err = 'Cargo must be a hashtable' }
    @{ Raw = @{ MachineDefaults = @() }; Err = 'MachineDefaults must be a hashtable' }
    @{ Raw = @{ Dispatcher = @{ Name = 'Desk' } }; Err = 'Dispatcher.Name must' }
    @{ Raw = @{ Dispatcher = @{ Penalty = -1 } }; Err = 'Dispatcher.Penalty must' }
    @{ Raw = @{ Dispatcher = @{ SplitWaitMinutes = 'x' } }; Err = 'SplitWaitMinutes must' }
    @{ Raw = @{ Dispatcher = @{ Wrapper = @{ a = 1 } } }; Err = 'Dispatcher.Wrapper must' }
    @{ Raw = @{ Dispatcher = @{ Required = 1 } }; Err = 'Dispatcher.Required must' }
    @{ Raw = @{ Dispatcher = 'desktop' }; Err = 'Dispatcher must be a hashtable' }
)
foreach ($c in $bad) {
    $t = Test-ProjectConfig $c.Raw
    $label = ($c.Raw.Keys | Select-Object -First 1) + ' ' + (Format-Value $c.Raw[($c.Raw.Keys | Select-Object -First 1)])
    if ($null -eq $c.Err) { Assert-Equal (@($t.Errors).Count) 0 "valid: $label" }
    else { Assert-True (@($t.Errors) -match $c.Err) "refused: $label" }
}
Assert-Equal @((Test-ProjectConfig @{ Dispatcher = @{ Typo = 1 } }).Warnings) @('Dispatcher.Typo is not a known key') 'an unknown Dispatcher key is a warning'
Write-TestFile (Join-Path $d 'machine-queue.psd1') "@{ SyncMaxMb = 0 }"
Assert-Throws { Get-ProjectConfig -Dir $d } 'SyncMaxMb must' 'a project config with a bad value throws'
Write-TestFile (Join-Path $d 'machine-queue.psd1') "@{ Name = 'a' "
Assert-Throws { Get-ProjectConfig -Dir $d } 'not valid PowerShell data' 'a project config with a syntax error throws'
Write-TestFile (Join-Path $d 'machine-queue.psd1') "@{ Name = (Get-Date) }"
Assert-Throws { Get-ProjectConfig -Dir $d } 'not valid PowerShell data' 'a config may hold literals only, no commands'
try { Get-ProjectConfig -Dir $d } catch { Assert-True ($_.Exception.Message.IndexOf($d) -lt 0) 'the message names the file by its leaf, not its folder' }
Write-TestFile (Join-Path $d 'machine-queue.psd1') "@(1, 2)"
Assert-Throws { Get-ProjectConfig -Dir $d } 'must hold one hashtable|not valid PowerShell data' 'a config that is not a hashtable throws'

# ---- the dispatcher merge ----
$d = New-TestRoot
Write-TestFile (Join-Path $d 'machine-queue.psd1') "@{ Dispatcher = @{ Name = 'box'; Penalty = 10; Wrapper = @('w1') } }"
$p = Get-ProjectConfig -Dir $d
Assert-Equal $p.Dispatcher.Name 'box' 'the project sets the dispatcher name'
Assert-Equal @($p.Dispatcher.Wrapper) @('w1') 'the project sets the wrapper'
Assert-Equal $p.Dispatcher.SplitWaitMinutes 60 'keys the project leaves out keep their default'
$p = Get-ProjectConfig -Dir $d -User @{ Dispatcher = @{ Wrapper = @('w2', 'x'); Node = 'n.exe' } }
Assert-Equal @($p.Dispatcher.Wrapper) @('w2', 'x') "the user's Wrapper overrides the project's"
Assert-Equal $p.Dispatcher.Node 'n.exe' "the user's Node is set"
Assert-Equal $p.Dispatcher.Name 'box' "the user's override leaves the other keys"

# ---- the user-wide config.psd1 ----
$m = New-TestRoot
Assert-Equal (@((Get-UserConfig $m).Values.Keys).Count) 0 'a folder without config.psd1 has no user config'
Assert-Equal (@((Get-UserConfig (Join-Path $m 'absent')).Values.Keys).Count) 0 'an absent folder has no user config'
Write-TestFile (Join-Path $m 'config.psd1') "@{ Default = 'builder'; Dispatcher = @{ Wrapper = @('w'); Node = 'n'; Penalty = 5 }; Typo = 1 }"
$u = Get-UserConfig $m
Assert-Equal $u.Values.Default 'builder' 'Default is read'
Assert-Equal @($u.Values.Dispatcher.Wrapper) @('w') 'Dispatcher.Wrapper is read'
Assert-Equal $u.Values.Dispatcher.Node 'n' 'Dispatcher.Node is read'
Assert-True (-not $u.Values.Dispatcher.ContainsKey('Penalty')) 'only Wrapper and Node are read from config.psd1'
Assert-True (@($u.Warnings) -match 'Dispatcher.Penalty is not read here') 'a Dispatcher key other than Wrapper and Node warns'
Assert-True (@($u.Warnings) -match 'Typo is not a known key') 'an unknown key in config.psd1 warns'
Write-TestFile (Join-Path $m 'config.psd1') "@{ Default = 'Bad Name'; Dispatcher = @{ Wrapper = 5 } }"
$u = Get-UserConfig $m
Assert-Equal (@($u.Values.Keys).Count) 0 'wrong values in config.psd1 are ignored'
Assert-Equal (@($u.Warnings).Count) 2 'each ignored value warns'
Write-TestFile (Join-Path $m 'config.psd1') "@{ Default = "
$u = Get-UserConfig $m
Assert-Equal (@($u.Values.Keys).Count) 0 'a config.psd1 with a syntax error is ignored'
Assert-True (@($u.Warnings) -match 'config.psd1 ignored: .*not valid PowerShell data') 'and says so'
$legacyFile = Join-Path $m 'legacy.psd1'
Write-TestFile $legacyFile '@{ Default = ''a''; Machines = @{} }'
Assert-Equal (@((Get-UserConfig $legacyFile).Values.Keys).Count) 0 'a legacy single file has no user config'

# ---- the examples ----
$ex = Join-Path $repo 'examples'
$m = New-TestRoot
Copy-Item (Join-Path $ex 'config.psd1') (Join-Path $m 'config.psd1')
Assert-Equal (Get-UserConfig $m).Values.Default 'builder' 'examples/config.psd1 is valid and sets Default'
Assert-Equal (@((Get-UserConfig $m).Warnings).Count) 0 'examples/config.psd1 has no warnings'
$p = Get-ProjectConfig -Path (Join-Path $ex 'project.example.psd1') -Dir $d
Assert-Equal $p.Name 'app' 'examples/project.example.psd1 is valid'
Assert-Equal $p.Dispatcher.Name 'desktop' 'the example dispatcher'
Assert-Equal $p.Classify[0].Class 'script-test' 'the example Classify rule'
Assert-Equal @($p.MachineDefaults.Keys).Count 0 'the example MachineDefaults sets no KeepFreeGb (a reserve of its own would override the per-OS default of every worker)'

# ---- the dispatcher's program words: %NAME% is the environment variable ----
$d = New-TestRoot
$env:MQ_TEST_PROGRAM = 'C:\tools\helper.exe'
Write-TestFile (Join-Path $d 'machine-queue.psd1') "@{ Dispatcher = @{ Wrapper = @('%MQ_TEST_PROGRAM%', '--label', '{label}', '--'); Node = '%MQ_TEST_PROGRAM%'; Penalty = 9 } }"
$p = Get-ProjectConfig -Dir $d
Assert-Equal @($p.Dispatcher.Wrapper) @('C:\tools\helper.exe', '--label', '{label}', '--') 'Dispatcher.Wrapper expands %NAME% and keeps {label}'
Assert-Equal $p.Dispatcher.Node 'C:\tools\helper.exe' 'Dispatcher.Node expands %NAME%'
Assert-Equal $p.DispatcherProblem '' 'a set variable leaves no problem'
Remove-Item Env:MQ_TEST_PROGRAM
$p = Get-ProjectConfig -Dir $d
Assert-Equal $p.Dispatcher.Node '%MQ_TEST_PROGRAM%' 'a variable that is not set stays as written (the program is then not found, and the job says so)'
Assert-Match $p.DispatcherProblem '%MQ_TEST_PROGRAM%.*not set' 'L9: a word that still holds %NAME% after the expansion is named (lib/job-main.ps1 refuses a job the dispatcher could take)'
Assert-Equal @($p.DispatcherProblem -split '%MQ_TEST_PROGRAM%').Count 2 'L9: the variable is named once, though two words hold it'
Assert-True (@($p.Warnings) -match 'MQ_TEST_PROGRAM') 'L9: and a warning says so'
Assert-Equal (Get-ProjectConfig -Dir (New-TestRoot)).DispatcherProblem '' 'L9: with no Dispatcher section there is no problem'
$d9 = New-TestRoot
Write-TestFile (Join-Path $d9 'machine-queue.psd1') "@{ Dispatcher = @{ Wrapper = @('C:\100%\x.exe', '--') } }"
Assert-Equal (Get-ProjectConfig -Dir $d9).DispatcherProblem '' 'L9: a lone % in a path is no variable'
Assert-Equal @($p.DispatcherSet | Sort-Object) @('Node', 'Penalty', 'Wrapper') 'DispatcherSet lists the Dispatcher keys the project set itself'
Assert-Equal @((Get-ProjectConfig -Dir (New-TestRoot)).DispatcherSet).Count 0 'with no config nothing is set'

# ---- MachineDefaults and Dispatcher.Env are checked with the machine rules (L4) ----
$t8 = Test-ProjectConfig @{ MachineDefaults = @{ Root = 'C:\other'; Alias = 'x'; MaxJobs = 2; Typo = 1 } }
Assert-True ($t8.Errors.Count -eq 0 -and @($t8.Warnings).Count -eq 3) 'L4 MachineDefaults: an identity key (Root, Alias) and an unknown key each warn, nothing else does'
Assert-True (@($t8.Warnings) -match 'MachineDefaults\.Root is ignored' -and @($t8.Warnings) -match 'MachineDefaults\.Alias is ignored' -and @($t8.Warnings) -match 'MachineDefaults\.Typo is not a known machine key') 'L4 MachineDefaults: the warnings name the key'
Assert-Equal @((Test-ProjectConfig @{ MachineDefaults = @{ MaxJobs = 2; KeepFreeGb = 3; Env = @{ A = '1' } } }).Warnings).Count 0 'L4 MachineDefaults: machine keys are fine'
$t9 = Test-ProjectConfig @{ Dispatcher = @{ Env = @{ MQ_JOBS_DIR = 'C:\x'; JOB_X = 1; 'bad name' = 1; GOOD = 'ok'; N = 3; B = $true; T = @{} } } }
Assert-Equal @($t9.Errors).Count 4 'L4 Dispatcher.Env: a runner name (MQ_, JOB_), a bad variable name and a value that is a table are errors; a string, a number and a boolean are fine'
Assert-True (@($t9.Errors) -match 'Dispatcher\.Env: .MQ_JOBS_DIR. cannot be set' -and @($t9.Errors) -match 'JOB_X' -and @($t9.Errors) -match 'bad name. is not a variable name' -and @($t9.Errors) -match 'Env\.T must be a string or a number') 'L4 Dispatcher.Env: each error names the variable'
Assert-Equal @((Test-ProjectConfig @{ Dispatcher = @{ Env = @{ PATH_X = ''; Other = 'v' } } }).Errors).Count 0 'L4 Dispatcher.Env: an empty value (it removes the variable) and plain names are fine'
$d8 = New-TestRoot
Write-TestFile (Join-Path $d8 'machine-queue.psd1') "@{ Dispatcher = @{ Env = @{ MQ_JOBS_DIR = 'C:\x' } } }"
Assert-Throws { Get-ProjectConfig -Dir $d8 } 'MQ_JOBS_DIR' 'L4 Dispatcher.Env: a project config with a runner name stops the command with a message that names it'

# ---- the cargo preset's tables: a typo is named, never a silent "off" (M3) ----
$cargoOk = Test-ProjectConfig @{ CargoClasses = @{ build = 'b'; release = 'b'; test = 't'; portable = 'p'; other = 'o' }; Cargo = @{ Portable = @{ app = @('lib') }; Cross = @{ Tool = 'xwin'; Target = 'x86_64-pc-windows-msvc'; Classes = @('b') } } }
Assert-True (@($cargoOk.Errors).Count -eq 0 -and @($cargoOk.Warnings).Count -eq 0) 'M3: the documented CargoClasses, Cargo.Portable and Cargo.Cross keys give no warning'
$m3a = Test-ProjectConfig @{ CargoClasses = @{ tset = 'x'; build = 'b' } }
Assert-True (@($m3a.Warnings).Count -eq 1 -and "$($m3a.Warnings)" -match 'CargoClasses\.tset is not a known kind') 'M3: a CargoClasses key that is no kind (tset) is named'
$m3b = Test-ProjectConfig @{ Cargo = @{ Crross = @{ Tool = 'x'; Target = 't' } } }
Assert-True (@($m3b.Warnings).Count -eq 1 -and "$($m3b.Warnings)" -match 'Cargo\.Crross is not a known key') 'M3: a Cargo key that is neither Portable nor Cross (Crross) is named'
$m3c = Test-ProjectConfig @{ Cargo = @{ Cross = @{ Tool = 'xwin'; Taget = 'x86_64-pc-windows-msvc' } } }
Assert-True (@($m3c.Warnings).Count -eq 2 -and "$($m3c.Warnings)" -match 'Cargo\.Cross\.Taget is not a known key' -and "$($m3c.Warnings)" -match 'Cargo\.Cross has no Target: cross-compiling is off') 'M3: Cross = @{ Tool; Taget } names the typo and says cross-compiling is off'
$m3d = Test-ProjectConfig @{ Cargo = @{ Cross = @{ Target = 'x86_64-pc-windows-msvc' } } }
Assert-True (@($m3d.Warnings).Count -eq 1 -and "$($m3d.Warnings)" -match 'Cargo\.Cross has no Tool') 'M3: a Cross without Tool warns'
$m3e = Test-ProjectConfig @{ Cargo = @{ Cross = 'xwin' } }
Assert-True (@($m3e.Warnings).Count -eq 1 -and "$($m3e.Warnings)" -match 'Cargo\.Cross must be a hashtable') 'M3: a Cross that is no table warns'

# ---- NeedKey caps: a value past them (or past Int32) is an error, not a throw later (Low 7) ----
# (Window 100, round 5: an entry of more samples than that cannot keep the 16 KB the store allows it)
foreach ($cap in @(@('Window', 100), @('MaxAgeDays', 3650), @('MaxEntries', 100000))) {
    $k = $cap[0]; $max = [int]$cap[1]
    Assert-Equal @((Test-ProjectConfig @{ NeedKey = @{ $k = $max } }).Errors).Count 0 "NeedKey.$k = $max (the cap) is fine"
    foreach ($bad in ($max + 1), 3000000000) {
        $e = @((Test-ProjectConfig @{ NeedKey = @{ $k = $bad } }).Errors)
        if ($k -eq 'Window') { Assert-True ($e.Count -eq 0 -and @((Test-ProjectConfig @{ NeedKey = @{ $k = $bad } }).Warnings).Count -eq 1) "NeedKey.$k = $bad is a warning (the cap is used), not an error (round 6)"; continue }
        Assert-True ($e.Count -eq 1 -and "$e" -match "NeedKey\.$k must be a whole number, 1 to $max") "NeedKey.$k = $bad is an error naming the range"
    }
}

# round 6 (L3): NeedKey.Window above its cap (200 was valid before round 5) is a warning and the cap, never a project config that stops every command
$w3 = Test-ProjectConfig @{ NeedKey = @{ Window = 200 } }
Assert-True (@($w3.Errors).Count -eq 0 -and @($w3.Warnings).Count -eq 1 -and "$($w3.Warnings)" -match 'NeedKey\.Window = 200 is over 100.*100 is used') 'L3: NeedKey.Window = 200 is a warning that names the cap, not an error'
$d3 = New-TestRoot
Write-TestFile (Join-Path $d3 'machine-queue.psd1') "@{ NeedKey = @{ Window = 200; MaxAgeDays = 7 } }"
$pc3 = $null; try { $pc3 = Get-ProjectConfig -Dir $d3 } catch { }
Assert-True ($null -ne $pc3 -and $pc3.NeedKey.Window -eq 100 -and $pc3.NeedKey.MaxAgeDays -eq 7 -and @($pc3.Warnings | Where-Object { "$_" -match 'NeedKey\.Window = 200' }).Count -eq 1) 'L3: Get-ProjectConfig with NeedKey.Window = 200 loads, warns once and gives Window 100 (it threw)'
Assert-True (@((Test-ProjectConfig @{ NeedKey = @{ Window = 0 } }).Errors).Count -eq 1 -and @((Test-ProjectConfig @{ NeedKey = @{ Window = 'x' } }).Errors).Count -eq 1) 'L3: a Window below 1 or no number is still an error'
$sc = Test-ProjectConfig @{ NeedKey = @{ Scope = 'mine' } }
Assert-True (@($sc.Errors).Count -eq 0 -and @($sc.Warnings).Count -eq 0 -and @((Test-ProjectConfig @{ NeedKey = @{ Scope = 1 } }).Errors).Count -eq 1) 'NeedKey.Scope is a known key and text'

# ---- the cargo preset's default Toolchain: the channel of rust-toolchain.toml ----
$d = New-TestRoot
Write-TestFile (Join-Path $d 'machine-queue.psd1') "@{ Presets = @('cargo') }"
Assert-Equal (Get-ProjectConfig -Dir $d).Toolchain '' 'cargo preset, no rust-toolchain.toml: no toolchain rule (nothing is compared)'
Write-TestFile (Join-Path $d 'rust-toolchain.toml') "[toolchain]`nchannel = `"nightly-2026-01-01`"`ncomponents = [`"rustfmt`"]"
Assert-Equal (Get-ProjectConfig -Dir $d).Toolchain 'nightly-2026-01-01' 'cargo preset: the channel of rust-toolchain.toml'
Write-TestFile (Join-Path $d 'rust-toolchain.toml') "[toolchain]`nchannel = 'nightly-2026-02-02'"
Assert-Equal (Get-ProjectConfig -Dir $d).Toolchain 'nightly-2026-02-02' 'cargo preset: a channel in single quotes (a TOML literal string) counts too'
Write-TestFile (Join-Path $d 'rust-toolchain.toml') "[toolchain]`ncomponents = [`"rustfmt`"]"
Assert-Equal (Get-ProjectConfig -Dir $d).Toolchain 'stable' 'cargo preset: a rust-toolchain.toml with no channel is stable'
Write-TestFile (Join-Path $d 'machine-queue.psd1') "@{ Presets = @('cargo'); Toolchain = 'beta' }"
Assert-Equal (Get-ProjectConfig -Dir $d).Toolchain 'beta' 'a Toolchain in the project config wins over the file'
Write-TestFile (Join-Path $d 'machine-queue.psd1') "@{ }"
Assert-Equal (Get-ProjectConfig -Dir $d).Toolchain '' 'without the cargo preset the file is not read'
# the legacy file `rust-toolchain` (no .toml) is a rule too: a bare channel name, or TOML; the .toml wins when both exist
$d = New-TestRoot
Write-TestFile (Join-Path $d 'machine-queue.psd1') "@{ Presets = @('cargo') }"
Write-TestFile (Join-Path $d 'rust-toolchain') "nightly-2026-03-03`n"
Assert-Equal (Get-ProjectConfig -Dir $d).Toolchain 'nightly-2026-03-03' 'cargo preset: a legacy rust-toolchain file with a bare channel is a rule'
Write-TestFile (Join-Path $d 'rust-toolchain') "# pinned`r`n`r`n1.80.0`r`n"
Assert-Equal (Get-ProjectConfig -Dir $d).Toolchain '1.80.0' 'cargo preset: a legacy file skips comment and empty lines'
Write-TestFile (Join-Path $d 'rust-toolchain') "[toolchain]`nchannel = `"beta`""
Assert-Equal (Get-ProjectConfig -Dir $d).Toolchain 'beta' 'cargo preset: a legacy file may hold TOML'
Write-TestFile (Join-Path $d 'rust-toolchain') "[toolchain]`ncomponents = [`"rustfmt`"]"
Assert-Equal (Get-ProjectConfig -Dir $d).Toolchain 'stable' 'cargo preset: a legacy TOML file with no channel is stable'
Write-TestFile (Join-Path $d 'rust-toolchain.toml') "[toolchain]`nchannel = `"nightly-2026-04-04`""
Assert-Equal (Get-ProjectConfig -Dir $d).Toolchain 'nightly-2026-04-04' 'cargo preset: with both files the .toml wins'

# ---- the smallest useful ranking of docs/scheduler.md works as written ----
. (Join-Path $repo 'lib\machines.ps1')
. (Join-Path $repo 'lib\job-lib.ps1')
$doc = [IO.File]::ReadAllText((Join-Path $repo 'docs\scheduler\classes.md'))
$block = [regex]::Match($doc, '(?s)### The smallest useful ranking.*?```powershell\r?\n(.*?)```')
Assert-True $block.Success 'the smallest useful ranking: the block is found in docs/scheduler/classes.md'
$sr = New-TestRoot
Write-TestFile (Join-Path $sr 'ranking.psd1') $block.Groups[1].Value
Write-TestFile (Join-Path $sr 'machine-queue.psd1') "@{ Ranking = 'ranking.psd1' }"
$sp = Get-ProjectConfig -Dir $sr
$r0 = Import-Ranking $sp.Ranking $sp
$bw = [pscustomobject]@{ Name = 'builder'; Os = 'windows'; Classes = @(); Transport = 'ssh' }
$mm = [pscustomobject]@{ Name = 'mini'; Os = 'macos'; Classes = @(); Transport = 'ssh' }
$dd = New-DispatcherMachine $r0 $sr
$rx = Expand-RankingForMachines $r0 @($bw, $mm, $dd)
Assert-Equal (Get-JobClass @('cargo', 'test') $rx).Class 'test' 'the smallest ranking: a command with no rule gets the DefaultClass'
Assert-Equal @($rx.Classes['test'].Keys | Sort-Object) @('builder', 'desktop') 'the smallest ranking: the Windows worker and the dispatcher take the class; the macOS worker (no os:macos entry) does not'
Assert-Equal @(Get-RankingWarnings $rx @($bw, $mm, $dd)).Count 0 'the smallest ranking: no warning'

Complete-Tests
