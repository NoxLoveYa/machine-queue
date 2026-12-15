# Tests of what Get-RankingWarnings says about a ranking file (lib/job-lib.ps1) and about the machines against it: a key nothing reads (a typo), a machine's Classes entry the
# ranking lacks, a Jobs.Learn.Window or MaxAgeDays out of range or beyond what the needs store keeps. Temp folders only; no network.
#   powershell -NoProfile -File test\config-ranking.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'assert.ps1')
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'lib\config.ps1')
. (Join-Path $repo 'lib\machines.ps1')
. (Join-Path $repo 'lib\job-lib.ps1')
foreach ($v in 'MQ_MACHINES', 'MQ_JOBS_DIR', 'MQ_PROJECT_CONFIG') { Remove-Item -Path "Env:$v" -ErrorAction SilentlyContinue }

$builder = [pscustomobject]@{ Name = 'builder'; Os = 'windows'; Classes = @() }
$builder2 = [pscustomobject]@{ Name = 'builder2'; Os = 'windows'; Classes = @() }
$mini = [pscustomobject]@{ Name = 'mini'; Os = 'macos'; Classes = @() }
# the warnings of a ranking text (Import-Ranking of a temp file), for the given machines and an optional project config
function Get-Warn([string]$Text, [object[]]$Machines = @($builder, $mini), $Project = $null) {
    $f = Join-Path (New-TestRoot) 'ranking.psd1'
    Write-TestFile $f $Text
    , @(Get-RankingWarnings (Import-Ranking $f $Project) $Machines)      # (the comma: one warning stays a list, not a bare string)
}
function Count-Match([object[]]$Lines, [string]$Pattern) { @($Lines | Where-Object { $_ -match $Pattern }).Count }

# ---- a typo in the ranking is named (M2) ----
$w = Get-Warn "@{ Jobs = @{ HoldSecnds = 5 }; FallbackSecond = 10; Classes = @{ t = @{ desktop = @{ Fallbak = `$true; Run = 1 } } } }"
Assert-Equal $w.Count 3 'a ranking with three misspelled keys gives three warnings'
Assert-Equal (Count-Match $w 'Jobs\.HoldSecnds is not a known key') 1 'Jobs.HoldSecnds is named'
Assert-Equal (Count-Match $w 'FallbackSecond is not a known key') 1 'FallbackSecond (top level) is named'
Assert-Equal (Count-Match $w 'class t has an entry key Fallbak that is not known') 1 'a class entry key Fallbak is named'
Assert-Equal (Get-Warn '@{ Typo = 1; Classes = @{} }').Count 1 'an unknown top-level key warns'
$w = Get-Warn "@{ Free = @{ MinFreeGB = 5; Probe = 1 }; Limit = @{ Factr = 3 }; Jobs = @{ Default = @{ MemGB = 4; Thread = 2 }; Heavy = @{ Mem = 1 }; Learn = @{ Windw = 5; Window = 5 } } }"
Assert-True ((Count-Match $w 'Free\.Probe is not a known key') -eq 1 -and (Count-Match $w 'Limit\.Factr is') -eq 1 -and (Count-Match $w 'Jobs\.Default\.Thread is') -eq 1 -and (Count-Match $w 'Jobs\.Heavy\.Mem is') -eq 1 -and (Count-Match $w 'Jobs\.Learn\.Windw is') -eq 1) 'the keys of Free, Limit, Jobs.Default, Jobs.Heavy and Jobs.Learn are checked'
Assert-Equal $w.Count 5 'and a key spelled with another case (MinFreeGB, MemGB) is the same key in a hashtable: no warning'
$w = Get-Warn "@{ Needs = @{ test = @{ MemGb = 4; Shre = 0.5; Exclusive = `$false; MaxWaitSeconds = 9 } }; Classes = @{ test = @{ builder = @{ Run = 1 } } } }"
Assert-True ($w.Count -eq 1 -and $w[0] -match 'Needs\.test\.Shre is not a known key') 'a Needs entry key is checked (MemGb, Share, Threads, Exclusive, MaxWaitSeconds are known)'
$rf = Join-Path (New-TestRoot) 'ranking.psd1'
Write-TestFile $rf "@{ Classes = @{ t = @{ 'os:windows' = @{ Run = 1; Sync = 0; Cold = 1; NoProgress = 1; Lost = 1; Interactive = `$true; Checkout = 'per-run'; Env = @{ A = '1' }; MemGb = 1; Share = 0.5; Threads = 2; Typo = 1 }; desktop = @{ Run = 1; Split = `$true; Fallback = `$true } } } }"
$w = @(Get-RankingWarnings (Expand-RankingForMachines (Import-Ranking $rf) @($builder, $builder2, $mini)) @($builder, $builder2, $mini))
Assert-True ($w.Count -eq 1 -and $w[0] -match 'class t has an entry key Typo') 'every entry key of the example ranking is known; a typo in an os: entry that the expansion copies to two machines is named once'
$expanded = Expand-RankingForMachines (Import-Ranking (Join-Path $repo 'examples\ranking.example.psd1')) @($builder, $builder2, $mini)
Assert-Equal (Count-Match @(Get-RankingWarnings $expanded @($builder, $mini)) 'not a known key|entry key') 0 'examples/ranking.example.psd1 (expanded) has no unknown key'
foreach ($rf in 'test\fixtures\ranking.psd1', 'test\fixtures\parity\ranking.psd1', 'dev\ranking.psd1') {
    $r = Import-Ranking (Join-Path $repo $rf)
    Assert-Equal (Count-Match @(Get-RankingWarnings $r @($builder, $mini)) 'not a known key|entry key') 0 "$rf has no unknown key"
}

# ---- a project's own keys go under Project (M2) ----
$w = Get-Warn "@{ Project = @{ Notes = 'x'; Nested = @{ Anything = 1 } }; Classes = @{} }"
Assert-Equal $w.Count 0 'keys under Project never warn'
$w = Get-Warn "@{ Notes = 'x'; Project = @{ Notes = 'x' } }"
Assert-True ($w.Count -eq 1 -and $w[0] -match 'Notes is not a known key.*Project') 'the same key beside Project warns, and the text says where project keys go'
$w = @(Get-RankingWarnings (@{ Classes = @{}; Mine = 1 }) @())
Assert-Equal (Count-Match $w 'Mine is not a known key') 1 'a hand-made ranking table (no Import-Ranking) is checked too'
$w = Get-Warn "@{ Classify = @(); Classes = @{} }"
Assert-Equal (Count-Match $w 'Classify is not a known key') 1 'a key the project config provides (Classify) is no ranking-file key'

# ---- a machine's Classes entry the ranking lacks (M1) ----
$typo = [pscustomobject]@{ Name = 'builder'; Os = 'windows'; Classes = @('tset') }
$fine = [pscustomobject]@{ Name = 'mini'; Os = 'macos'; Classes = @('test') }
$w = Get-Warn "@{ Classes = @{ test = @{ 'os:windows' = @{ Run = 1; Sync = 0 } } } }" @($typo, $fine)
Assert-True ($w.Count -eq 1 -and $w[0] -match "machine builder: Classes names 'tset'") 'Classes = @(tset) against a ranking without it warns, naming the machine and the class'
Assert-Equal (Get-Warn "@{ Classes = @{} }" @($typo)).Count 0 'a ranking with no class at all says nothing about a Classes list'
Assert-Equal @(Get-MachineClassWarnings @($typo, $fine) @('test')).Count 1 'Get-MachineClassWarnings: one warning for the one unknown class'
Assert-Equal @(Get-MachineClassWarnings @($typo) @()).Count 0 'Get-MachineClassWarnings: no known classes, no warning'

# ---- Jobs.Learn.Window and MaxAgeDays (learned sizing) ----
$w = Get-Warn "@{ Jobs = @{ Learn = @{ Window = 5000; MaxAgeDays = 4000 } } }"
Assert-True ($w.Count -eq 2 -and (Count-Match $w 'Jobs\.Learn\.Window = 5000 is over 1000') -eq 1 -and (Count-Match $w 'Jobs\.Learn\.MaxAgeDays = 4000 is over 3650') -eq 1) 'Window over 1000 and MaxAgeDays over 3650 are named (the queue caps them)'
$w = Get-Warn "@{ Jobs = @{ Learn = @{ Window = 1000; MaxAgeDays = 3650 } } }"
Assert-Equal (Count-Match $w 'is over') 0 'the limits themselves are fine (1000, 3650)'
$w = Get-Warn "@{ Jobs = @{ Learn = @{ Window = 20; MaxAgeDays = 90 } } }"
Assert-True ($w.Count -eq 2 -and (Count-Match $w 'Jobs\.Learn\.Window = 20 asks for more than the needs store keeps \(NeedKey\.Window = 10') -eq 1 -and (Count-Match $w 'MaxAgeDays = 90 asks for more than the needs store keeps \(NeedKey\.MaxAgeDays = 30') -eq 1) 'a Learn window or age over what NeedKey keeps (the defaults 10 and 30) is named'
Assert-Equal (Get-Warn "@{ Jobs = @{ Learn = @{ Window = 10; MaxAgeDays = 30 } } }").Count 0 'the defaults agree: no warning'
$pc = Join-Path (New-TestRoot) 'machine-queue.psd1'
Write-TestFile $pc "@{ NeedKey = @{ Window = 40; MaxAgeDays = 120 } }"
$proj = Get-ProjectConfig -Path $pc -Dir (Split-Path -Parent $pc)
Assert-Equal (Get-Warn "@{ Jobs = @{ Learn = @{ Window = 20; MaxAgeDays = 90 } } }" @($builder) $proj).Count 0 'a project NeedKey that keeps more (40 runs, 120 days) clears the warning'
$w = Get-Warn "@{ Jobs = @{ Learn = @{ Window = 50 } } }" @($builder) $proj
Assert-True ($w.Count -eq 1 -and $w[0] -match 'Window = 50 asks for more than the needs store keeps \(NeedKey\.Window = 40') 'and one above the project NeedKey still warns, with its value'
Assert-Equal (Get-Warn "@{ Jobs = @{ Learn = @{ Window = 'abc' } } }" @($builder)).Count 1 'a Learn value that is no number is the existing warning only (no range warning on top)'

Complete-Tests
