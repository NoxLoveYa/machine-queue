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
$w = Get-Warn "@{ Jobs = @{ Learn = @{ MaxAgeDays = 0 } } }"
Assert-True ($w.Count -eq 1 -and $w[0] -match 'Jobs\.Learn\.MaxAgeDays = ''0'' is not a valid value') 'Jobs.Learn.MaxAgeDays = 0 is named (the minimum is 1), not accepted silently'

# ---- every Free / Jobs / Limit key the code reads is a known key (a key the code reads was named as a typo once) ----
$w = Get-Warn "@{ Free = @{ ExclusiveQuietSeconds = 600; ExclusiveBackoffSeconds = 1800 } }"
Assert-Equal (Count-Match $w 'not a known key') 0 'Free.ExclusiveQuietSeconds and Free.ExclusiveBackoffSeconds (the duty cycle) are no typos'
$w = Get-Warn "@{ Free = @{ SettleSeconds = 60 } }"
Assert-Equal (Count-Match $w 'not a known key') 0 'Free.SettleSeconds (gone) is no typo: it is named as ignored'
$read = @{ Free = @(); Jobs = @(); Limit = @() }
foreach ($f in Get-ChildItem -LiteralPath (Join-Path $repo 'lib') -Filter '*.ps1') {
    foreach ($m in [regex]::Matches([IO.File]::ReadAllText($f.FullName), '\$(?:Ranking|Rank|rk|r)\.(Free|Jobs|Limit)\.(\w+)')) {
        if ($m.Groups[2].Value -notin 'ContainsKey', 'Keys', 'Count', 'Values') { $read[$m.Groups[1].Value] += $m.Groups[2].Value }
    }
}
foreach ($t in 'Free', 'Jobs', 'Limit') {
    $missing = @($read[$t] | Sort-Object -Unique | Where-Object { $script:RankingSubKeys[$t] -notcontains $_ })
    Assert-Equal ($missing -join ',') '' "every $t key the code reads is in RankingSubKeys"
}
Assert-True (@($read.Free | Where-Object { $_ -eq 'ExclusiveCpuIdle' }).Count -gt 0 -and @($read.Jobs).Count -gt 5 -and @($read.Limit).Count -ge 3) 'the scan finds the keys it should (ExclusiveCpuIdle, the Jobs keys, the Limit keys)'

# ---- the quick start's two example files work together (M2): the class a cargo command gets is in the ranking, and a worker can take it ----
$qs = New-TestRoot
New-Item -ItemType Directory -Force (Join-Path $qs '.machine-queue') | Out-Null
Copy-Item (Join-Path $repo 'examples\ranking.example.psd1') (Join-Path $qs '.machine-queue\ranking.psd1')
$pcText = @([IO.File]::ReadAllLines((Join-Path $repo 'examples\project.example.psd1')) | Where-Object { $_ -notmatch '^\s*(Hooks|Limits)\s*=' })
[IO.File]::WriteAllLines((Join-Path $qs 'machine-queue.psd1'), $pcText)
$qp = Get-ProjectConfig -Dir $qs
$qr = Import-Ranking $qp.Ranking $qp
$qb = [pscustomobject]@{ Name = 'builder'; Os = 'windows'; Classes = @(); Transport = 'ssh' }
$qd = New-DispatcherMachine $qr $qs
$qx = Expand-RankingForMachines $qr @($qb, $mini, $qd)
$qc = Get-JobClass @('cargo', 'test', '-p', 'app') $qx
Assert-True ($qx.Classes.ContainsKey($qc.Class) -and $qx.Classes[$qc.Class].ContainsKey('builder')) "quick start: cargo test -p app gets class '$($qc.Class)', which the example ranking has and the builder can take"
foreach ($cmd in @('cargo', 'build'), @('cargo', 'build', '--release'), @('cargo', 'fmt'), @('cargo')) {
    $cc = Get-JobClass $cmd $qx
    Assert-True ($qx.Classes.ContainsKey($cc.Class)) "quick start: '$($cmd -join ' ')' gets class '$($cc.Class)', which the example ranking has"
}
Assert-Equal (Count-Match @(Get-RankingWarnings $qx @($qb, $mini, $qd)) 'no Needs entry|not a known key|entry key') 0 'quick start: the two example files together raise no Needs or key warning (the class prepared has a Needs entry)'

# ---- round 4: a Needs entry or a class's machine entry that is no table is ignored with one warning; Get-JobNeed never throws on it (it threw in the poll of every waiting job) ----
$mR = & { $r = @{ Transport = 'ssh'; Alias = 'builder'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 4; MemGb = 32; Threads = 16 }; New-MachineObject 'builder' $r (Test-MachineConfig 'builder' $r) $false }
foreach ($case in @(
        @('Needs.unit = 6', "@{ Needs = @{ unit = 6 } }", 'ranking: Needs\.unit is not a table'),
        @('Needs = ''x''', "@{ Needs = 'x' }", 'ranking: Needs is not a table'),
        @('Classes.unit.builder = 5', "@{ Classes = @{ unit = @{ builder = 5 } } }", 'ranking: Classes\.unit\.builder is not a table'),
        @('Classes.unit = ''x''', "@{ Classes = @{ unit = 'x' } }", 'ranking: Classes\.unit is not a table'))) {
    $rf = Join-Path (New-TestRoot) 'ranking.psd1'; Write-TestFile $rf $case[1]
    $rr = Import-Ranking $rf; $threw = ''; $need = $null
    try { $need = Get-JobNeed 'unit' $mR (Expand-RankingForMachines $rr @($mR)) } catch { $threw = "$($_.Exception.Message)" }
    $ww = @(Get-RankingWarnings $rr @($mR))
    Assert-True ($threw -eq '' -and $need.From -eq 'default' -and $need.MemGb -eq 6 -and -not $need.Exclusive) "ranking shape ($($case[0])): the default need, no throw ($threw)"
    Assert-True ((Count-Match $ww $case[2]) -eq 1 -and (Count-Match $ww 'is not a table') -eq 1) "ranking shape ($($case[0])): one warning that names it"
}
$rf = Join-Path (New-TestRoot) 'ranking.psd1'; Write-TestFile $rf "@{ Needs = @{ unit = 6; test = @{ MemGb = 9 } }; Classes = @{ unit = @{ builder = 5; desktop = @{ MemGb = 3 } } } }"
$rr = Import-Ranking $rf
Assert-True ($rr.Needs.ContainsKey('test') -and -not $rr.Needs.ContainsKey('unit') -and $rr.Classes.unit.ContainsKey('desktop') -and -not $rr.Classes.unit.ContainsKey('builder') -and (Get-JobNeed 'test' $mR $rr).MemGb -eq 9) 'ranking shape: only the entries that are no table are dropped; the others work'
# a hand-made ranking (no Import-Ranking) with the same shapes: Get-JobNeed and Get-NeedTableEntry take them as no entry
$rh = Import-Ranking ''; $rh.Needs = @{ unit = 6 }; $rh.Classes = @{ unit = @{ builder = 5 } }
$thr = ''; try { $nh = Get-JobNeed 'unit' $mR $rh; $te = Get-NeedTableEntry 'unit' $mR $rh } catch { $thr = "$($_.Exception.Message)" }
Assert-True ($thr -eq '' -and $nh.From -eq 'default' -and $te.Default) "ranking shape: a hand-made ranking with the same shapes does not throw either ($thr)"

# ---- round 5 (M2, L3): a section or a value that should be a table and is a number: no throw anywhere, one warning, the default applies ----
$probe5 = [pscustomobject]@{ MemTotalGb = 32; Cpus = 16; MemFreeGb = 20; CpuPct = 5 }
$m5 = [pscustomobject]@{ Name = 'builder'; Os = 'windows'; Transport = 'fake'; MemGb = 32; Threads = 16; MaxJobs = 4 }
$tail5 = "; Needs = @{ unit = @{ MemGb = 4 } }; Classes = @{ unit = @{ builder = @{ Run = 60 } } } }"
foreach ($case in @(
        @('Free.KeepFreeGb = 6', '@{ Free = @{ KeepFreeGb = 6 }', 'ranking: Free\.KeepFreeGb is not a table by OS'),
        @('Free = 8', '@{ Free = 8', 'ranking: Free is not a table'),
        @('Jobs = 5', '@{ Jobs = 5', 'ranking: Jobs is not a table'),
        @('Limit = 3', '@{ Limit = 3', 'ranking: Limit is not a table'),
        @('Jobs.Default = 6', '@{ Jobs = @{ Default = 6 }', 'ranking: Jobs\.Default is not a table'),
        @('Jobs.Heavy = 8', '@{ Jobs = @{ Heavy = 8 }', 'ranking: Jobs\.Heavy is not a table'),
        @('Jobs.Learn = $false', '@{ Jobs = @{ Learn = $false }', 'ranking: Jobs\.Learn = \$false is not a table.*Learn = @\{ Enabled = \$false \}'))) {
    $rf = Join-Path (New-TestRoot) 'ranking.psd1'; Write-TestFile $rf ($case[1] + $tail5)
    $out = @(); $threw = ''
    try {
        $r5 = Import-Ranking $rf; $w5 = @(Get-RankingWarnings $r5 @($m5)); $cap5 = Get-MachineCapacity $probe5 $m5 $r5
        $x5 = Expand-RankingForMachines $r5 @($m5)
        $n5 = Get-JobNeed 'unit' $m5 $x5; $t5 = Get-TicketNeed ([pscustomobject]@{ Class = 'unit'; Command = 'cargo test -p a' }) $m5 $x5; $l5 = Get-LearnConfig $r5; $h5 = Get-HeavyReserve $r5 $null $m5
    } catch { $threw = "$($_.Exception.Message)" }
    Assert-True ($threw -eq '' -and (Count-Match $w5 $case[2]) -eq 1 -and (Count-Match $w5 'is not a table') -eq 1) "ranking shape ($($case[0])): no throw ($threw), one warning that names it"
    Assert-True ($threw -eq '' -and $cap5.KeepFreeGb -eq 6 -and $n5.MemGb -eq 4 -and $l5.Enabled -and $h5.MemGb -eq 8) "ranking shape ($($case[0])): the default applies (keep free 6 GB on Windows, the class's 4 GB, learning on, heavy 8 GB)"
}
# a hand-made ranking whose Free.KeepFreeGb is a number never throws in Get-MachineCapacity either
$rh5 = Import-Ranking ''; $rh5.Free = @{ KeepFreeGb = 6; MinFreeMemGb = 8 }
$cap5h = $null; $thr5 = ''; try { $cap5h = Get-MachineCapacity $probe5 $m5 $rh5 } catch { $thr5 = "$($_.Exception.Message)" }
Assert-True ($thr5 -eq '' -and $cap5h.KeepFreeGb -eq 8) "ranking shape: a hand-made Free.KeepFreeGb = 6 gives Free.MinFreeMemGb (8), no throw ($thr5)"
$rok = Join-Path (New-TestRoot) 'ranking.psd1'; Write-TestFile $rok '@{ Free = @{ KeepFreeGb = @{ windows = 3 } }; Jobs = @{ Learn = @{ Enabled = $false } } }'
$rr5 = Import-Ranking $rok
Assert-True ((Get-MachineCapacity $probe5 $m5 $rr5).KeepFreeGb -eq 3 -and -not (Get-LearnConfig $rr5).Enabled -and (Count-Match @(Get-RankingWarnings $rr5 @($m5)) 'is not a table') -eq 0) 'ranking shape: the right shapes (KeepFreeGb by OS, Learn = @{ Enabled = $false }) say nothing and work'

# ---- round 5: the flags accept the text true / false (any case), with a warning that names the key and says to write the boolean ----
Assert-True ((ConvertTo-RankingFlag $true) -and (ConvertTo-RankingFlag 'true') -and (ConvertTo-RankingFlag 'TRUE') -and (ConvertTo-RankingFlag ' True ') -and -not (ConvertTo-RankingFlag $false) -and -not (ConvertTo-RankingFlag 'false') -and -not (ConvertTo-RankingFlag 'no') -and -not (ConvertTo-RankingFlag 1) -and -not (ConvertTo-RankingFlag 'yes') -and -not (ConvertTo-RankingFlag $null)) 'flag: $true and the text true (any case) are true; false, no, yes, numbers and nothing are false'
$w = Get-Warn "@{ Needs = @{ a = @{ Exclusive = 'true' }; b = @{ Exclusive = 'false' }; c = @{ Exclusive = 'no' } }; Classes = @{ t = @{ builder = @{ Run = 1; Split = 'true'; Fallback = 'yes' } } } }" @($builder)
Assert-True ((Count-Match $w "Needs\.a\.Exclusive = 'true' is not \`$true or \`$false: it counts as true \(write \`$true, without quotes\)") -eq 1 -and (Count-Match $w "Needs\.b\.Exclusive = 'false' is not \`$true or \`$false: it counts as false \(write \`$false") -eq 1 -and (Count-Match $w "Needs\.c\.Exclusive = 'no' is not \`$true or \`$false: it counts as false$") -eq 1 -and (Count-Match $w "Classes\.t\.builder\.Split = 'true' .* counts as true") -eq 1 -and (Count-Match $w "Classes\.t\.builder\.Fallback = 'yes' .* counts as false") -eq 1) 'flag: each text flag gets one warning that names the key, what it counts as and (for true / false) to write the boolean'
$rt = Join-Path (New-TestRoot) 'ranking.psd1'; Write-TestFile $rt "@{ Needs = @{ unit = @{ MemGb = 4; Exclusive = 'TRUE' } }; Classes = @{ unit = @{ builder = @{ Run = 60; Split = 'true'; Interactive = 'false' } } } }"
$rtr = Import-Ranking $rt
Assert-True ((Get-JobNeed 'unit' $m5 (Expand-RankingForMachines $rtr @($m5))).Exclusive -and (Test-SplitEntry 'unit' 'builder' $rtr) -and -not (Get-AttemptInteractive 'unit' 'builder' $rtr)) 'flag: Exclusive = ''TRUE'' and Split = ''true'' act as true, Interactive = ''false'' as false'

# ---- Jobs.Prune: the automatic prune after a job (QP, lib/job-prune.ps1) ----
function Get-PruneRanking([string]$Text) { $pf = Join-Path (New-TestRoot) 'p.psd1'; Write-TestFile $pf $Text; Import-Ranking $pf }
$pc = Get-PruneConfig (Import-Ranking)
Assert-True ($pc.Auto -and $pc.EveryHours -eq 24) 'Jobs.Prune: no table = Auto on, every 24 h'
$pc = Get-PruneConfig (Get-PruneRanking "@{ Jobs = @{ Prune = @{ Auto = `$false; EveryHours = 6 } } }")
Assert-True (-not $pc.Auto -and $pc.EveryHours -eq 6) 'Jobs.Prune: Auto = $false turns it off, EveryHours = 6 is read'
Assert-Equal (Get-Warn "@{ Jobs = @{ Prune = @{ Auto = `$true; EveryHours = 12 } } }").Count 0 'Jobs.Prune: a good table gives no warning'
# Q7c M2: a Jobs.Prune that is no table and not $true means "off" (the prune deletes: a value that is not understood never leaves it on), with one warning that says so
foreach ($bad in '$false', "'off'", '0', '5') {
    $w = Get-Warn "@{ Jobs = @{ Prune = $bad } }"
    $rp = Get-PruneRanking "@{ Jobs = @{ Prune = $bad } }"
    $pc = Get-PruneConfig $rp
    Assert-True ($w.Count -eq 1 -and $w[0] -match 'Jobs\.Prune = .* is not a table: the automatic prune is off \(write `@\{ Auto = \$false \}` to say so' -and $w[0] -match 'or `@\{ Auto = \$true \}`\)' -and -not $pc.Auto -and $pc.EveryHours -eq 24) "Jobs.Prune = $bad : one warning, the automatic prune is off"
    Assert-True (-not (Get-PruneConfig @{ Jobs = @{ Prune = $(Invoke-Expression $bad) } }).Auto) "Jobs.Prune = $bad : Get-PruneConfig of a ranking Import-Ranking did not see reads it as off too"
}
$w = Get-Warn "@{ Jobs = @{ Prune = `$true } }"
$pc = Get-PruneConfig (Get-PruneRanking "@{ Jobs = @{ Prune = `$true } }")
Assert-True ($w.Count -eq 0 -and $pc.Auto -and $pc.EveryHours -eq 24) 'Jobs.Prune = $true: the defaults (on, every 24 h), no warning'
# Q7c N1: Auto = $null counts as false, and the warning says so
$w = Get-Warn "@{ Jobs = @{ Prune = @{ Auto = `$null } } }"
Assert-True ($w.Count -eq 1 -and $w[0] -match 'Jobs\.Prune\.Auto = \$null counts as false' -and -not (Get-PruneConfig (Get-PruneRanking "@{ Jobs = @{ Prune = @{ Auto = `$null } } }")).Auto) 'Jobs.Prune.Auto = $null: off, with a warning that says it counts as false'
# Q7c N2: a free-space floor below 0 warns and the default applies; a machine's own, too
$w = Get-Warn "@{ Free = @{ MinFreeGb = -5; MinFreeMemGb = -1 } }"
Assert-True ((Count-Match $w 'Free\.MinFreeGb = .-5. is below 0: the default \(20\) applies') -eq 1 -and (Count-Match $w 'Free\.MinFreeMemGb = .-1. is below 0: the default \(8\) applies') -eq 1) 'Free.MinFreeGb and Free.MinFreeMemGb below 0 are named, with the default that applies'
$rkNeg = Get-PruneRanking "@{ Free = @{ MinFreeGb = -5; MinFreeMemGb = -1 } }"
Assert-True ((Get-MachineMinFreeGb $null $rkNeg) -eq 20 -and (Get-MachineCapacity ([pscustomobject]@{ Ok = $true }) ([pscustomobject]@{ Name = 'x'; Os = 'linux' }) $rkNeg).KeepFreeGb -eq 8) 'Free.MinFreeGb -5 reads as 20 and Free.MinFreeMemGb -1 as 8 (a negative floor would admit a full disk)'
$mNeg = [pscustomobject]@{ Name = 'neg'; Os = 'windows'; Classes = @(); MinFreeGb = -3 }
$w = Get-Warn '@{ }' @($mNeg)
Assert-True ((Count-Match $w 'MinFreeGb') -eq 0 -and (Get-MachineMinFreeGb $mNeg (Get-PruneRanking '@{ Free = @{ MinFreeGb = 7 } }')) -eq 7) 'a machine MinFreeGb below 0 is no ranking warning (the machine is invalid: Test-MachineConfig says so); the ranking''s floor applies if one reads it anyway'
$chkNeg = Test-MachineConfig 'b1' @{ Transport = 'ssh'; Alias = 'b1'; Os = 'windows'; Root = 'C:\mq'; MinFreeGb = -5 }
Assert-True (@($chkNeg.Errors | Where-Object { $_ -match 'MinFreeGb must be a number, 0 or more' }).Count -eq 1) 'a machine MinFreeGb of -5 makes the machine invalid, with that error'
# Q7c M3: one floor for admission and for the prune: the machine's own, else the ranking's, else 20
$rk20 = Get-PruneRanking '@{ Free = @{ MinFreeGb = 20 } }'
Assert-True ((Get-MachineMinFreeGb ([pscustomobject]@{ MinFreeGb = 5 }) $rk20) -eq 5 -and (Get-MachineMinFreeGb ([pscustomobject]@{ MinFreeGb = 0 }) $rk20) -eq 0 -and (Get-MachineMinFreeGb ([pscustomobject]@{ MinFreeGb = 'x' }) $rk20) -eq 20 -and (Get-MachineMinFreeGb ([pscustomobject]@{ Name = 'a' }) $rk20) -eq 20 -and (Get-MachineMinFreeGb $null @{ }) -eq 20) 'Get-MachineMinFreeGb: the machine''s own (0 too), else the ranking''s, else 20'
$probeLow = [pscustomobject]@{ Ok = $true; FreeGb = 17; Busy = ''; Ac = 'yes' }; $tNow = [DateTime]::UtcNow
Assert-True ((Get-MachineFree $probeLow '' 0 $rk20 $tNow ([pscustomobject]@{ Name = 'a'; MinFreeGb = 5 })).Free -and -not (Get-MachineFree $probeLow '' 0 $rk20 $tNow ([pscustomobject]@{ Name = 'a' })).Free) 'admission: a machine with MinFreeGb 5 takes a job at 17 GB free (the ranking says 20, the machine''s own wins)'
$probeMid = [pscustomobject]@{ Ok = $true; FreeGb = 30; Busy = ''; Ac = 'yes' }
$fMid = Get-MachineFree $probeMid '' 0 $rk20 $tNow ([pscustomobject]@{ Name = 'a'; MinFreeGb = 50 })
Assert-True (-not $fMid.Free -and $fMid.Reason -match '^disk: 30 GB free') 'admission: a machine with MinFreeGb 50 is refused at 30 GB free (the ranking says 20)'
foreach ($bad in "'x'", '0', '0.5', '-3') {
    $text = "@{ Jobs = @{ Prune = @{ EveryHours = $bad } } }"
    $w = Get-Warn $text
    Assert-True ($w.Count -eq 1 -and $w[0] -match 'Jobs\.Prune\.EveryHours = .* is not a number of 1 or more' -and (Get-PruneConfig (Get-PruneRanking $text)).EveryHours -eq 24) "Jobs.Prune: EveryHours = $bad warns and the default (24) applies"
}
Assert-True ((Get-PruneConfig (Get-PruneRanking "@{ Jobs = @{ Prune = @{ EveryHours = '36' } } }")).EveryHours -eq 36) 'Jobs.Prune: EveryHours written as the text 36 is the number 36'
$w = Get-Warn "@{ Jobs = @{ Prune = @{ Auto = 'true'; Every = 5 } } }"
Assert-True ((Count-Match $w 'Jobs\.Prune\.Auto = .true. is not \$true or \$false') -eq 1 -and (Count-Match $w 'Jobs\.Prune\.Every is not a known key') -eq 1) 'Jobs.Prune: Auto as text and a misspelled key are named'
Assert-True ((Get-PruneConfig (Get-PruneRanking "@{ Jobs = @{ Prune = @{ Auto = 'true' } } }")).Auto) 'Jobs.Prune: Auto = the text true reads as true (ConvertTo-RankingFlag)'
Assert-True (-not (Get-PruneConfig (Get-PruneRanking "@{ Jobs = @{ Prune = @{ Auto = 'no' } } }")).Auto) 'Jobs.Prune: Auto = the text no reads as false'

# ---- Q8c ----
# 3: Free.KeepFreeGb.<os> below 0 or over 1e6 is read as the default (6) with one warning: a negative keep placed a 20 GB need on a 16 GB machine, 1e300 made every need the whole machine
foreach ($v in '-6', '1e300') {
    $rf = Join-Path (New-TestRoot) 'ranking.psd1'; Write-TestFile $rf "@{ Free = @{ KeepFreeGb = @{ windows = $v } }; Needs = @{ big = @{ MemGb = 20 } } }"
    $rk = Import-Ranking $rf; $m = [pscustomobject]@{ Name = 'w1'; Transport = 'ssh'; Os = 'windows'; MemGb = 16; Threads = 8 }
    $cap = Get-MachineCapacity $null $m $rk; $need = Get-JobNeed 'big' $m $rk $cap
    $w = @(Get-RankingWarnings $rk @($m))
    Assert-True ($cap.KeepFreeGb -eq 6 -and $need.MemGb -eq 9 -and $need.Whole) "Free.KeepFreeGb.windows = $v : the default keep (6) applies: a 20 GB need on 16 GB is cut to the room (16 - 6 - 1 OS margin = 9) and whole (keep $($cap.KeepFreeGb), need $($need.MemGb))"
    Assert-True ((Count-Match $w 'KeepFreeGb') -eq 1 -and (Count-Match $w 'Free\.KeepFreeGb\.windows = .* is below 0, or over 1e6: the default \(6\) applies') -eq 1) "Free.KeepFreeGb.windows = $v : one warning that names it"
}
# 7: a MinFreeGb over 1e9 (ranking or machine) was read as 20 without a word: it warns
$w = Get-Warn '@{ Free = @{ MinFreeGb = 1e10; MinFreeMemGb = 1e7 } }'
Assert-True ((Count-Match $w 'Free\.MinFreeGb = .* is over 1e9: the default \(20\) applies') -eq 1 -and (Count-Match $w 'Free\.MinFreeMemGb = .* is over 1e6: the default \(8\) applies') -eq 1 -and (Get-MachineMinFreeGb $null (Get-PruneRanking '@{ Free = @{ MinFreeGb = 1e10 } }')) -eq 20) 'Free.MinFreeGb over 1e9 and Free.MinFreeMemGb over 1e6 are named with the default that applies'
$mBig = [pscustomobject]@{ Name = 'big'; Os = 'windows'; Classes = @(); MinFreeGb = 1e10 }
$w = Get-Warn '@{ }' @($mBig)
Assert-True ((Count-Match $w 'machine big: MinFreeGb = .* is over 1e9: the ranking''s Free\.MinFreeGb applies') -eq 1 -and (Get-MachineMinFreeGb $mBig (Get-PruneRanking '@{ Free = @{ MinFreeGb = 7 } }')) -eq 7) 'a machine MinFreeGb over 1e9 is named and the ranking''s applies'

# ---- Q9c: a reserve that leaves the machine under Jobs.Default.MemGb (a stall: "full: 0 GB free, needs 6" every round) is the OS default, 6, with a warning ----
$m32 = [pscustomobject]@{ Name = 'w32'; Transport = 'ssh'; Os = 'windows'; MemGb = 32; Threads = 16; Classes = @() }
$empty32 = [pscustomobject]@{ Ok = $true; MemTotalGb = 32; MemFreeGb = 30; Cpus = 16; CpuPct = 1; Runners = 0; ProbeStart = [DateTime]::UtcNow.Ticks }
foreach ($v in '32', '31.9', '1e6') {
    $rk = Get-PruneRanking "@{ Free = @{ KeepFreeGb = @{ windows = $v } }; Needs = @{ small = @{ MemGb = 4 } } }"
    $cap = Get-MachineCapacity $empty32 $m32 $rk; $need = Get-JobNeed 'small' $m32 $rk $cap
    $w = @(Get-RankingWarnings $rk @($m32))
    Assert-True ($cap.KeepFreeGb -eq 6 -and $need.MemGb -eq 4 -and -not $need.Whole) "Q9c Free.KeepFreeGb.windows = $v on 32 GB: the default keep (6) applies, a 4 GB job needs 4 (keep $($cap.KeepFreeGb), need $($need.MemGb), whole $($need.Whole))"
    Assert-True ((Count-Match $w 'machine w32: Free\.KeepFreeGb\.windows .* leaves under 6 GB of its 32 GB: the default applies') -eq 1) "Q9c Free.KeepFreeGb.windows = $v on 32 GB: one warning that names the machine and the ranking's key (Q12c)"
}
$rkSmall = Get-PruneRanking "@{ Needs = @{ small = @{ MemGb = 4 } } }"
$rk32 = Get-PruneRanking "@{ Free = @{ KeepFreeGb = @{ windows = 32 } }; Needs = @{ small = @{ MemGb = 4 } } }"
$fit = Test-JobFits (Get-JobNeed 'small' $m32 $rk32 (Get-MachineCapacity $empty32 $m32 $rk32)) (Get-MachineRoom $empty32 @() $m32 $rk32)
Assert-True ($fit.Fits) "Q9c a 4 GB job fits an empty probe on 32 GB with the reserve 32 ($($fit.Why))"
# a reserve that leaves exactly Jobs.Default.MemGb (26 of 32), a smaller one and the default stay as they are, with no warning
foreach ($v in '26', '2', '6') {
    $rk = Get-PruneRanking "@{ Free = @{ KeepFreeGb = @{ windows = $v } } }"
    Assert-True ((Get-MachineCapacity $empty32 $m32 $rk).KeepFreeGb -eq [double]$v -and (Count-Match @(Get-RankingWarnings $rk @($m32)) 'leaves under') -eq 0) "Q9c Free.KeepFreeGb.windows = $v on 32 GB: read as it is, no warning"
}
# Jobs.Default.MemGb counts: 8 GB default needs 8 GB left
$rkD = Get-PruneRanking "@{ Free = @{ KeepFreeGb = @{ windows = 26 } }; Jobs = @{ Default = @{ MemGb = 8 } } }"
Assert-True ((Get-MachineCapacity $empty32 $m32 $rkD).KeepFreeGb -eq 6 -and (Count-Match @(Get-RankingWarnings $rkD @($m32)) 'machine w32: Free\.KeepFreeGb\.windows 26 leaves under 8 GB of its 32 GB') -eq 1) 'Q9c Jobs.Default.MemGb 8: a reserve of 26 on 32 GB leaves 6 GB, under 8: the default applies and is named'
# the machine file's own KeepFreeGb, with no MemGb: the cached probe's MemTotalGb is the memory (Get-RankingWarnings gets the probes by machine name)
$mNoMem = [pscustomobject]@{ Name = 'p1'; Transport = 'ssh'; Os = 'windows'; Threads = 16; KeepFreeGb = 40; Classes = @() }
$capP = Get-MachineCapacity $empty32 $mNoMem $rkSmall; $needP = Get-JobNeed 'small' $mNoMem $rkSmall $capP
$wP = @(Get-RankingWarnings $rkSmall @($mNoMem) @{ p1 = $empty32 })
Assert-True ($capP.KeepFreeGb -eq 6 -and $needP.MemGb -eq 4 -and (Test-JobFits $needP (Get-MachineRoom $empty32 @() $mNoMem $rkSmall)).Fits) 'Q9c a machine KeepFreeGb of 40, no MemGb, probe 32 GB: the default keep (6) applies and a 4 GB job fits an empty probe'
Assert-True ((Count-Match $wP 'machine p1: KeepFreeGb 40 leaves under 6 GB of its 32 GB: the default applies') -eq 1 -and (Count-Match @(Get-RankingWarnings $rkSmall @($mNoMem)) 'leaves under') -eq 0) 'Q9c that machine is named when the probe is given; without a probe the memory is unknown and nothing is said'
# a machine KeepFreeGb over 1e6 reads as the OS default and warns (it was silent)
$mHuge = [pscustomobject]@{ Name = 'h1'; Transport = 'ssh'; Os = 'windows'; MemGb = 32; KeepFreeGb = 2e6; Classes = @() }
$wH = @(Get-RankingWarnings $rkSmall @($mHuge))
Assert-True ((Get-MachineCapacity $empty32 $mHuge $rkSmall).KeepFreeGb -eq 6 -and (Count-Match $wH "machine h1: KeepFreeGb = '2000000' is over 1e6: the default applies") -eq 1 -and (Count-Match $wH 'leaves under') -eq 0) 'Q9c a machine KeepFreeGb of 2e6 reads as 6 and warns once'

# ---- Q10c M1: a machine whose memory less its reserve is under Jobs.Default.MemGb takes no default-size job (class x has NO Needs entry, so it needs 6 GB): it is refused, once warned, never a false "the default applies" ----
$rk0 = Get-PruneRanking '@{ }'
function New-CapMachine([string]$Name, [string]$Os, $Mem, $Keep = $null) {
    $h = [ordered]@{ Name = $Name; Transport = 'ssh'; Os = $Os; Threads = 8; Classes = @() }
    if ($null -ne $Mem) { $h.MemGb = $Mem }; if ($null -ne $Keep) { $h.KeepFreeGb = $Keep }
    [pscustomobject]$h
}
function New-CapProbe($Total) { $h = [ordered]@{ Ok = $true; MemFreeGb = $(if ($null -ne $Total) { $Total - 0.2 } else { 4 }); Cpus = 8; CpuPct = 1; Runners = 0; ProbeStart = [DateTime]::UtcNow.Ticks }; if ($null -ne $Total) { $h.MemTotalGb = $Total }; [pscustomobject]$h }
$capCases = @(
    @{ L = 'A win 8 GB, default reserve';          M = (New-CapMachine 'a' 'windows' 8);     R = '@{ }';                                                       Keep = 6; Left = 2;  Need = 6;  Warn = 'machine a: a reserve of 6 GB leaves 2 GB of its 8 GB, under 6 GB: no default-size job \(6 GB\) fits there' },
    @{ L = 'B win 8 GB, KeepFreeGb 8';             M = (New-CapMachine 'b' 'windows' 8 8);   R = '@{ }';                                                       Keep = 8; Left = 0;  Need = 6;  Warn = 'machine b: a reserve of 8 GB leaves 0 GB of its 8 GB, under 6 GB: no default-size job' },
    @{ L = 'C win 6 GB, default reserve';          M = (New-CapMachine 'c' 'windows' 6);     R = '@{ }';                                                       Keep = 6; Left = 0;  Need = 6;  Warn = 'machine c: a reserve of 6 GB leaves 0 GB of its 6 GB, under 6 GB' },
    @{ L = 'D mac 4 GB, default reserve 2';        M = (New-CapMachine 'd' 'macos' 4);       R = '@{ }';                                                       Keep = 2; Left = 2;  Need = 6;  Warn = 'machine d: a reserve of 2 GB leaves 2 GB of its 4 GB, under 6 GB' },
    @{ L = 'E win 10 GB, KeepFreeGb 8 (6 would leave 4: stays 8)';       M = (New-CapMachine 'e' 'windows' 10 8);  R = '@{ }';                                                       Keep = 8; Left = 2;  Need = 6;  Warn = 'machine e: a reserve of 8 GB leaves 2 GB of its 10 GB, under 6 GB: no default-size job' },
    @{ L = 'F win 32 GB, Jobs.Default.MemGb 30';   M = (New-CapMachine 'f' 'windows' 32);    R = '@{ Jobs = @{ Default = @{ MemGb = 30 } } }';                 Keep = 6; Left = 26; Need = 30; Warn = 'machine f: a reserve of 6 GB leaves 26 GB of its 32 GB, under 30 GB: no default-size job \(30 GB\) fits there' }
)
foreach ($c in $capCases) {
    $rk = Get-PruneRanking $c.R; $mem = $c.M.MemGb; $p = New-CapProbe $mem
    $cap = Get-MachineCapacity $p $c.M $rk; $ref = Get-MemoryRefusal 'x' $c.M $rk $cap
    $need = Get-JobNeed 'x' $c.M $rk $cap
    Assert-Equal $ref "not enough memory: $mem GB with $($c.Keep) GB kept free leaves $($c.Left) GB, class x needs $($c.Need) GB (Jobs.Default.MemGb; set Classes.x.$($c.M.Name).MemGb to run it there)" "Q10c $($c.L): the machine cannot take the class, the reason names its memory, its reserve, the need and where the need comes from"
    Assert-True ($cap.KeepFreeGb -eq $c.Keep) "Q10c $($c.L): the reserve is read as $($c.Keep) (it is $($cap.KeepFreeGb))"
    $rkC = @{} + $rk; $rkC.Classes = @{ x = @{ "$($c.M.Name)" = @{ Run = 1 } } }
    $x = Expand-RankingForMachines $rkC @($c.M)
    $bl = Get-JobBlockers 'x' @($c.M) $x @{} @() '' @() ([datetime]'2026-12-14T10:00:00') 600
    Assert-True (-not $bl.Placeable -and $bl.Text -eq "$($c.M.Name): $ref") "Q10c $($c.L): no machine can ever take the class: the job fails at once with the reason ($($bl.Text))"
    $w = @(Get-RankingWarnings $rk @($c.M))
    Assert-Equal (Count-Match $w "^machine $($c.M.Name):") 1 "Q10c $($c.L): one warning for the machine"
    Assert-True ((Count-Match $w $c.Warn) -eq 1) "Q10c $($c.L): the warning says what happens ($($w -join ' | '))"
    Assert-Equal (Count-Match $w 'the default applies') 0 "Q10c $($c.L): never 'the default applies' where the reserve still leaves too little"
    # the machines file's own check no longer judges the reserve (it does not know the project's ranking: Q11c, `mq machine list` / `probe` print the note with it)
    if ($null -ne $c.M.PSObject.Properties['KeepFreeGb']) {
        $raw = @{ Transport = 'ssh'; Alias = $c.M.Name; Os = $c.M.Os; Root = $(if ($c.M.Os -eq 'macos') { '~/mq' } else { 'C:\mq' }); MemGb = $mem; KeepFreeGb = $c.M.KeepFreeGb }
        Assert-Equal @((Test-MachineConfig $c.M.Name $raw).Warnings).Count 0 "Q11c $($c.L): Test-MachineConfig says nothing about the reserve"
    }
}
# H: the machine's 10 on 12 GB leaves 2, under 6: the ranking's own reserve for Windows (4) applies, which is enough: no refusal, the plain warning
$rkH = Get-PruneRanking '@{ Free = @{ KeepFreeGb = @{ windows = 4; macos = 2 } } }'; $mH = New-CapMachine 'h' 'windows' 12 10; $capH = Get-MachineCapacity (New-CapProbe 12) $mH $rkH
Assert-True ($capH.KeepFreeGb -eq 4 -and (Get-MemoryRefusal 'x' $mH $rkH $capH) -eq '' -and (Count-Match @(Get-RankingWarnings $rkH @($mH)) 'machine h: KeepFreeGb 10 leaves under 6 GB of its 12 GB: Free\.KeepFreeGb\.windows applies \(reads 4 GB\)$') -eq 1) 'Q10c H: a machine KeepFreeGb of 10 on 12 GB falls back to the ranking''s Free.KeepFreeGb.windows (4), not a literal 6; a default-size job fits'
# Q13c: the note names what replaces the reserve: the ranking's Free.KeepFreeGb.<os> when that is the fallback, "the default" (the OS default) when it is not
$mD = New-CapMachine 'd' 'windows' 16 10; $rkD2 = Get-PruneRanking '@{ Jobs = @{ Default = @{ MemGb = 8 } }; Free = @{ KeepFreeGb = @{ windows = 7 } } }'
$kfD = Get-MachineKeepFree 16 $mD $rkD2; $rkD3 = Get-PruneRanking '@{ Jobs = @{ Default = @{ MemGb = 8 } } }'; $kfD3 = Get-MachineKeepFree 16 $mD $rkD3
Assert-True ($kfD.Used -eq 7 -and (Get-MemoryReserveNote $kfD) -ceq 'KeepFreeGb 10 leaves under 8 GB of its 16 GB: Free.KeepFreeGb.windows applies (reads 7 GB)') 'Q13c: a file reserve replaced by the ranking''s Free.KeepFreeGb.windows says so, with the figure'
Assert-True ($kfD3.Used -eq 6 -and (Get-MemoryReserveNote $kfD3) -ceq 'KeepFreeGb 10 leaves under 8 GB of its 16 GB: the default applies (reads 6 GB)') 'Q13c: with no ranking reserve for the OS the note still says the default applies'
# the substitute reserve is used only when it leaves enough: 16 GB with Jobs.Default.MemGb 16 and KeepFreeGb 8 keeps 8 (6 would leave 10, under 16) and is warned and refused; a 16 GB Mac with KeepFreeGb 20 reads 2
$rk16 = Get-PruneRanking '@{ Jobs = @{ Default = @{ MemGb = 16 } } }'; $m16 = New-CapMachine 'm16' 'windows' 16 8; $cap16 = Get-MachineCapacity (New-CapProbe 16) $m16 $rk16
$mMac = New-CapMachine 'mac1' 'macos' 16 20; $capMac = Get-MachineCapacity (New-CapProbe 16) $mMac $rk0
Assert-True ($cap16.KeepFreeGb -eq 8 -and (Get-MemoryRefusal 'x' $m16 $rk16 $cap16) -match 'class x needs 16 GB \(Jobs\.Default\.MemGb; set Classes\.x\.m16\.MemGb to run it there\)$' -and (Count-Match @(Get-RankingWarnings $rk16 @($m16)) '^machine m16: a reserve of 8 GB leaves 8 GB of its 16 GB, under 16 GB') -eq 1 -and $capMac.KeepFreeGb -eq 2 -and (Get-MemoryRefusal 'x' $mMac $rk0 $capMac) -eq '') 'Q10c a substitute reserve that still leaves too little is not used: the machine keeps its own and is reported; one that leaves enough is used'
# a reserve that leaves enough, and one of 6 or less, stay as written; an unknown memory is never refused
foreach ($t in @(@('32 GB, reserve 26', (New-CapMachine 'i' 'windows' 32 26), 26), @('32 GB, reserve 2', (New-CapMachine 'i' 'windows' 32 2), 2), @('8 GB, reserve 3 (leaves 5: under 6, stays)', (New-CapMachine 'i' 'windows' 8 3), 3))) {
    $capI = Get-MachineCapacity (New-CapProbe $t[1].MemGb) $t[1] $rk0
    Assert-Equal $capI.KeepFreeGb $t[2] "Q10c a reserve of $($t[2]) on $($t[0]) stays as written"
}
$mG = New-CapMachine 'g' 'windows' $null; $capG = Get-MachineCapacity (New-CapProbe $null) $mG $rk0
Assert-True ($null -eq $capG.MemGb -and (Get-MemoryRefusal 'x' $mG $rk0 $capG) -eq '' -and (Count-Match @(Get-RankingWarnings $rk0 @($mG)) '^machine g:') -eq 0) 'Q10c G: a machine with no known memory is never refused and never warned about'
# J (L2): a Free.KeepFreeGb table that names one OS keeps the default of the other (a Mac reads 2, not Free.MinFreeMemGb 8)
$rkJ = Get-PruneRanking '@{ Free = @{ KeepFreeGb = @{ windows = 4 } } }'
Assert-True ($rkJ.Free.KeepFreeGb.macos -eq 2 -and $rkJ.Free.KeepFreeGb.windows -eq 4 -and (Get-MachineCapacity (New-CapProbe 16) (New-CapMachine 'j' 'macos' 16) $rkJ).KeepFreeGb -eq 2 -and (Get-MachineCapacity (New-CapProbe 16) (New-CapMachine 'j' 'windows' 16) $rkJ).KeepFreeGb -eq 4) 'Q10c L2: KeepFreeGb = @{ windows = 4 } gives a Mac its default 2'
$rkJ2 = Get-PruneRanking '@{ Free = @{ KeepFreeGb = @{ macos = 3 } } }'
Assert-True ($rkJ2.Free.KeepFreeGb.windows -eq 6 -and $rkJ2.Free.KeepFreeGb.macos -eq 3) 'Q10c L2: the same for a table that names macos only'
# K (L1): a memory need that is 0, negative or over 1e6 is no figure: the default applies, with a warning (it made the need -5 and Test-JobFits skipped the memory)
$rkK = Get-PruneRanking '@{ Jobs = @{ Default = @{ MemGb = -5 } }; Needs = @{ n1 = @{ MemGb = -1 }; n2 = @{ MemGb = 0 }; n3 = @{ MemGb = 1e7 } }; Classes = @{ n1 = @{ k = @{ Run = 1; MemGb = -2 } } } }'
$mK = New-CapMachine 'k' 'windows' 32; $pK = New-CapProbe 32; $pK.MemFreeGb = 7; $capK = Get-MachineCapacity $pK $mK $rkK
$roomK = Get-MachineRoom $pK @() $mK $rkK      # (7 GB free less the reserve 6: 1 GB of room)
Assert-True ((Get-DefaultJobGb $rkK) -eq 6 -and (Get-JobNeed 'zz' $mK $rkK $capK).MemGb -eq 6 -and -not (Test-JobFits (Get-JobNeed 'zz' $mK $rkK $capK) @{ Jobs = 0; Cap = 2; MemGb = 1.0; Threads = 8 }).Fits -and -not (Test-JobFits (Get-JobNeed 'zz' $mK $rkK $capK) $roomK).Fits -and (Get-JobNeed 'n1' $mK $rkK $capK).MemGb -eq 6 -and (Get-JobNeed 'n2' $mK $rkK $capK).MemGb -eq 6 -and (Get-JobNeed 'n3' $mK $rkK $capK).MemGb -eq 6) 'Q10c L1: Jobs.Default.MemGb -5, Needs.MemGb -1 / 0 / 1e7 and a class entry MemGb -2 read as the default 6: a 1 GB room does not fit (7 GB free of 32 is a load that is not ours: full, Q13e)'
$wK = @(Get-RankingWarnings $rkK @($mK))
Assert-True ((Count-Match $wK "ranking: Jobs\.Default\.MemGb = '-5' is 0 or less, or over 1e6: the default \(6\) applies") -eq 1 -and (Count-Match $wK "ranking: Needs\.n1\.MemGb = '-1' is 0 or less") -eq 1 -and (Count-Match $wK "ranking: Needs\.n2\.MemGb = '0' is 0 or less") -eq 1 -and (Count-Match $wK "ranking: Needs\.n3\.MemGb = '10000000' is 0 or less, or over 1e6") -eq 1 -and (Count-Match $wK "ranking: Classes\.n1\.k\.MemGb = '-2' is 0 or less") -eq 1) 'Q10c L1: each is named, once'

# ---- Q11c: the room of an empty machine leaves the OS margin (Free.OsUseGb, default 1); a need at or above it is Whole and fits the empty machine with no free-memory floor ----
# the matrix of the round-11 audit (I5, reduced): a class the machine does not refuse fits the machine once it is empty, on an idle machine whose OS uses 4 GB (probe free = memory - 4: 28 of 32; I6 below: 8 GB on macOS)
$q11Classes = 'Needs = @{ small = @{ MemGb = 2; Threads = 1 }; big = @{ MemGb = 12; Threads = 1 }; xnomem = @{ Exclusive = $true }; xmem = @{ Exclusive = $true; MemGb = 4 }; gate12 = @{ Exclusive = $true; MemGb = 12 } }'
$q11Ranks = [ordered]@{ default = "@{ $q11Classes }"; jobs3 = "@{ Jobs = @{ Default = @{ MemGb = 3 } }; $q11Classes }"; jobs16 = "@{ Jobs = @{ Default = @{ MemGb = 16 } }; $q11Classes }"; free = "@{ Free = @{ KeepFreeGb = @{ macos = 8; windows = 10 } }; $q11Classes }" }
$q11N = 0; $q11Bad = New-Object Collections.ArrayList; $q12N = 0; $q12Bad = New-Object Collections.ArrayList
foreach ($q11Rn in $q11Ranks.Keys) {
    $q11Rk0 = Get-PruneRanking $q11Ranks[$q11Rn]
    foreach ($q11Os in 'windows', 'macos') { foreach ($q11Mem in 4, 8, 10, 16, 32) { foreach ($q11Keep in @($null, 0, 2, 6, 8, 31)) {
        $q11M = New-CapMachine 'm' $q11Os $q11Mem $q11Keep
        $q11Rk = Expand-RankingForMachines (@{} + $q11Rk0) @($q11M)
        $q11Idle = [pscustomobject]@{ Ok = $true; MemFreeGb = [Math]::Max(0.0, $q11Mem - 4); MemTotalGb = $q11Mem; Cpus = 8; CpuPct = 1; Runners = 0; ProbeStart = [DateTime]::UtcNow.Ticks }
        $q11Cap = Get-MachineCapacity $q11Idle $q11M $q11Rk; $q11Room = Get-MachineRoom $q11Idle @() $q11M $q11Rk
        foreach ($q11Cl in 'other', 'small', 'big', 'xnomem', 'xmem', 'gate12') {
            if (Get-MemoryRefusal $q11Cl $q11M $q11Rk $q11Cap) { continue }
            $q11N++
            $q11F = Test-JobFits (Get-JobNeed $q11Cl $q11M $q11Rk $q11Cap) $q11Room
            if (-not $q11F.Fits) { [void]$q11Bad.Add("$q11Rn/$q11Os/mem $q11Mem/keep $q11Keep/class ${q11Cl}: $($q11F.Why)") }
        }
        # I6 (Q12c): the same on a machine whose idle OS uses much more than Free.OsUseGb (Windows 4 GB, macOS 8 GB of the memory)
        $q12Idle = [pscustomobject]@{ Ok = $true; MemFreeGb = [Math]::Max(0.0, $q11Mem - $(if ($q11Os -eq 'windows') { 4 } else { 8 })); MemTotalGb = $q11Mem; Cpus = 8; CpuPct = 1; Runners = 0; ProbeStart = [DateTime]::UtcNow.Ticks }
        $q12Room = Get-MachineRoom $q12Idle @() $q11M $q11Rk
        foreach ($q11Cl in 'other', 'small', 'big', 'xnomem', 'xmem', 'gate12') {
            if (Get-MemoryRefusal $q11Cl $q11M $q11Rk $q11Cap) { continue }
            $q12N++
            $q12F = Test-JobFits (Get-JobNeed $q11Cl $q11M $q11Rk $q11Cap) $q12Room
            if (-not $q12F.Fits) { [void]$q12Bad.Add("$q11Rn/$q11Os/mem $q11Mem/keep $q11Keep/class ${q11Cl}: $($q12F.Why)") }
        }
    } } }
}
Assert-True ($q11N -gt 500 -and $q11Bad.Count -eq 0) "Q11c I5: every class a machine does not refuse fits it once it is empty and idle ($q11N cases, $($q11Bad.Count) stalls: $(@($q11Bad | Select-Object -First 4) -join ' | '))"
Assert-True ($q12N -gt 500 -and $q12Bad.Count -eq 0) "Q12c I6: the same on an idle machine whose OS uses 4 GB (Windows) or 8 GB (macOS): 0 accepted-but-never-fit ($q12N cases, $($q12Bad.Count) stalls: $(@($q12Bad | Select-Object -First 4) -join ' | '))"
$rkOs = Get-PruneRanking '@{ Needs = @{ n24 = @{ MemGb = 24 }; n23 = @{ MemGb = 23.9 } } }'
$mOs = New-CapMachine 'os1' 'windows' 32; $capOs = Get-MachineCapacity (New-CapProbe 32) $mOs $rkOs
Assert-True ((Get-OsUseGb $rkOs) -eq 1 -and $rkOs.Free.OsUseGb -eq 1 -and (Get-EmptyRoomGb $capOs $rkOs) -eq 25 -and (Get-JobNeed 'n24' $mOs $rkOs $capOs).MemGb -eq 24 -and -not (Get-JobNeed 'n24' $mOs $rkOs $capOs).Whole) 'Q11c: Free.OsUseGb defaults to 1: a 32 GB Windows machine keeping 6 free has room 25, a need of 24 is not Whole'
$rkOs2 = Get-PruneRanking '@{ Free = @{ OsUseGb = 2.5 }; Needs = @{ n24 = @{ MemGb = 24 } } }'
$nOs2 = Get-JobNeed 'n24' $mOs $rkOs2 $capOs
Assert-True ((Get-EmptyRoomGb $capOs $rkOs2) -eq 23.5 -and $nOs2.Whole -and $nOs2.MemGb -eq 23.5 -and (Get-JobNeed 'n24' $mOs (Get-PruneRanking '@{ Free = @{ OsUseGb = 2.5 }; Needs = @{ n24 = @{ MemGb = 23.5 } } }') $capOs).Whole) 'Q11c: Free.OsUseGb 2.5 gives room 23.5: a need of 24 is cut to it, one AT the room is Whole as well'
foreach ($v in '0', '-1', '2000', "'x'") {
    $rkB = Get-PruneRanking "@{ Free = @{ OsUseGb = $v } }"
    $wB = @(Get-RankingWarnings $rkB @())
    Assert-True ((Get-OsUseGb $rkB) -eq 1 -and ((Count-Match $wB 'Free\.OsUseGb') -eq 1)) "Q11c: Free.OsUseGb = $v reads as 1 with one warning ($($wB -join ' | '))"
}
Assert-True ((Count-Match @(Get-RankingWarnings (Get-PruneRanking '@{ Free = @{ OsUseGb = 1000 } }') @()) 'OsUseGb') -eq 0 -and (Get-OsUseGb (Get-PruneRanking '@{ Free = @{ OsUseGb = 1000 } }')) -eq 1000) 'Q11c: Free.OsUseGb 1000 is the upper bound: read as it is, no warning'
Assert-True ((Count-Match @(Get-RankingWarnings (Get-PruneRanking '@{ }') @()) 'OsUseGb|Free\.OsUseGb') -eq 0 -and (Get-OsUseGb @{}) -eq 1) 'Q11c: no Free.OsUseGb says nothing and reads as 1 (a hand-made ranking too)'
# The table need still refuses only past memory less reserve: 2 GB on an 8 GB Windows (left 2, room 1) is capable and Whole; 2.1 is refused, with the key it comes from
$rkT = Get-PruneRanking '@{ Needs = @{ y2 = @{ MemGb = 2 }; y21 = @{ MemGb = 2.1 } } }'; $m8 = New-CapMachine 'e8' 'windows' 8; $cap8 = Get-MachineCapacity (New-CapProbe 8) $m8 $rkT
Assert-True ((Get-MemoryRefusal 'y2' $m8 $rkT $cap8) -eq '' -and (Get-JobNeed 'y2' $m8 $rkT $cap8).Whole -and (Get-MemoryRefusal 'y21' $m8 $rkT $cap8) -eq 'not enough memory: 8 GB with 6 GB kept free leaves 2 GB, class y21 needs 2.1 GB (Needs.y21.MemGb; set Classes.y21.e8.MemGb to run it there)') 'Q11c: a table need up to memory less reserve is capable (Whole above the room); past it the machine is refused, naming the Needs key'
# a learned need never refuses: only the class's table need decides
$cap8L = Get-MachineCapacity (New-CapProbe 8) $m8 $rkT
Assert-True ((Get-MemoryRefusal 'y2' $m8 $rkT $cap8L) -eq '' -and (Get-JobNeed 'y2' $m8 $rkT $cap8L @{ From = 'history'; Match = 'exact'; Runs = 5; OkRuns = 5; MemGb = 40.0; Cores = 1 }).Whole) 'Q11c: a learned 40 GB need on an 8 GB machine is Whole, and the machine is not refused for it'

# ---- Q12c: a need between what an idle machine shows free and the Whole threshold waits for the machine to empty (it never stalled "full" for 6 h), refusals name the os: key, notes ----
# the OS of these idle machines uses 3.5 to 8 GB, not Free.OsUseGb (1): the learned or table need is under the room Get-JobNeed cut to, and over what the probe shows free less the reserve
$q12Lease = [pscustomobject]@{ class = 'lz'; admitted = ([DateTime]::UtcNow.Ticks - 600 * 10000000L); memGb = 0.5; threads = 1; exclusive = $false }
$q12Cases = @(
    @{ L = '8 GB Windows, 4.5 GB free, learned 0.5'; Os = 'windows'; Mem = 8; Free = 4.5; Table = 1.5; Learn = 0.5 },
    @{ L = '4 GB Mac, 1.6 GB free, learned 0.5'; Os = 'macos'; Mem = 4; Free = 1.6; Table = 1.5; Learn = 0.5 },
    @{ L = '24 GB Mac, 16 GB free, Needs MemGb 16'; Os = 'macos'; Mem = 24; Free = 16; Table = 16; Learn = $null }
)
foreach ($q12 in $q12Cases) {
    $q12M = New-CapMachine 'bm' $q12.Os $q12.Mem
    $q12Rk = Expand-RankingForMachines (Get-PruneRanking "@{ Needs = @{ lz = @{ MemGb = $($q12.Table); Threads = 1 } } }") @($q12M)
    $q12Est = $(if ($null -ne $q12.Learn) { @{ From = 'history'; Match = 'exact'; Runs = 5; OkRuns = 5; MemGb = [double]$q12.Learn; Cores = 1 } } else { $null })
    $q12Pr = { param($free, $runners) [pscustomobject]@{ Ok = $true; MemFreeGb = $free; MemTotalGb = $q12.Mem; Cpus = 8; CpuPct = 1; Runners = $runners; ProbeStart = [DateTime]::UtcNow.Ticks } }
    $q12Cap = Get-MachineCapacity (& $q12Pr $q12.Free 0) $q12M $q12Rk
    $q12Need = Get-JobNeed 'lz' $q12M $q12Rk $q12Cap $q12Est
    $q12Empty = Test-JobFits $q12Need (Get-MachineRoom (& $q12Pr $q12.Free 0) @() $q12M $q12Rk)
    $q12Busy = Get-MachineRoom (& $q12Pr ($q12.Free - 0.5) 1) @($q12Lease) $q12M $q12Rk
    $q12FBusy = Test-JobFits $q12Need $q12Busy
    Assert-True ((Get-MemoryRefusal 'lz' $q12M $q12Rk $q12Cap) -eq '' -and $q12Empty.Fits -and -not $q12FBusy.Fits -and $q12FBusy.Why -eq 'waits for the machine to empty') "Q12c $($q12.L): not refused, fits the empty machine, with one lease of ours it waits for the machine to empty (need $($q12Need.MemGb), whole $($q12Need.Whole), empty room $($q12Busy.EmptyMemGb): '$($q12FBusy.Why)')"
    # the wait estimate counts it as a whole-machine need: it ends when the lease does, never "999+"
    $q12Tk = [pscustomobject]@{ Id = 't1'; Class = 'lz'; Time = ([DateTime]::UtcNow.Ticks) }
    $q12St = [pscustomobject]@{ Name = 'bm'; Machine = $q12M; Room = $q12Busy; Leases = @($q12Lease) }
    $q12Wait = Get-MachineWaitSeconds $q12Tk $q12St @() $q12Rk @{} (Get-Date)
    Assert-True (-not [double]::IsInfinity($q12Wait)) "Q12c $($q12.L): the wait estimate is finite ($q12Wait s)"
}
# a need under the room the probe shows is no Whole: it still fits beside our jobs
$q12M = New-CapMachine 'bm' 'windows' 32; Add-Member -InputObject $q12M -NotePropertyName MaxJobs -NotePropertyValue 4; $q12Rk = Expand-RankingForMachines (Get-PruneRanking '@{ Needs = @{ lz = @{ MemGb = 2; Threads = 1 } } }') @($q12M)
$q12Pr32 = [pscustomobject]@{ Ok = $true; MemFreeGb = 26; MemTotalGb = 32; Cpus = 8; CpuPct = 1; Runners = 1; ProbeStart = [DateTime]::UtcNow.Ticks }
$q12R32 = Get-MachineRoom $q12Pr32 @($q12Lease) $q12M $q12Rk
Assert-True ((Test-JobFits (Get-JobNeed 'lz' $q12M $q12Rk (Get-MachineCapacity $q12Pr32 $q12M $q12Rk)) $q12R32).Fits -and -not (Test-NeedTakesWholeMachine @{ MemGb = 2; Exclusive = $false; Whole = $false } $q12R32)) 'Q12c: a 2 GB need on a 32 GB machine with room is not whole: it fits beside a lease of ours'
# ... but beside an orphan or a heavy run EmptyMemGb holds their memory by name: a need over it is "full" there, not whole
$q12N6 = @{ MemGb = 6; Exclusive = $false; Whole = $false }
# (Q13e: by the probe only when the shortfall of EmptyMemGb against the empty room is an idle OS's: here at most 3 GB, Capacity.OsIdleSlackGb)
$q13Cap = @{ EmptyRoomGb = 3.0; OsIdleSlackGb = 3.0 }
Assert-True ((Test-NeedTakesWholeMachine $q12N6 @{ EmptyMemGb = 1.0; Capacity = $q13Cap }) -and -not (Test-NeedTakesWholeMachine $q12N6 @{ EmptyMemGb = 1.0; Orphans = 1; Capacity = $q13Cap }) -and -not (Test-NeedTakesWholeMachine $q12N6 @{ EmptyMemGb = 1.0; Heavy = $true; Capacity = $q13Cap }) -and -not (Test-NeedTakesWholeMachine $q12N6 @{ EmptyMemGb = 6.0; Capacity = $q13Cap }) -and -not (Test-NeedTakesWholeMachine $q12N6 @{ MemGb = 1.0; Capacity = $q13Cap })) 'Q12c: a need over EmptyMemGb is whole; not beside an orphan or a heavy run, not at or under EmptyMemGb, not in a room that has none'
Assert-True ((Test-NeedTakesWholeMachine $q12N6 @{ EmptyMemGb = 0.0; Capacity = $q13Cap }) -and -not (Test-NeedTakesWholeMachine $q12N6 @{ EmptyMemGb = -0.5; Capacity = $q13Cap }) -and -not (Test-NeedTakesWholeMachine $q12N6 @{ EmptyMemGb = 1.0 }) -and -not (Test-NeedTakesWholeMachine $q12N6 @{ EmptyMemGb = 1.0; Capacity = @{ MemGb = 32 } }) -and -not (Test-NeedTakesWholeMachine $q12N6 @{ EmptyMemGb = 1.0; EmptyCommitGb = 1.0; Capacity = $q13Cap }) -and (Test-NeedTakesWholeMachine $q12N6 @{ EmptyMemGb = 1.0; EmptyCommitGb = 7.0; Capacity = $q13Cap })) 'Q13e: by the probe a need is whole only for an idle OS''s shortfall (3 GB of 3 yes, 3.5 no); with no Capacity, or a need over the commit room (a hard limit), it is not'
# the ledger leaves the OS margin too: its empty value is Get-EmptyRoomGb, so a 0.5 GB job beside a running lease cut to that room finds none left (it was admitted into the margin)
$q12MB = New-CapMachine 'bld' 'windows' 32; Add-Member -InputObject $q12MB -NotePropertyName MaxJobs -NotePropertyValue 4
$q12RkB = Expand-RankingForMachines (Get-PruneRanking '@{ Needs = @{ s = @{ MemGb = 0.5; Threads = 1 } } }') @($q12MB)
$q12WL = [pscustomobject]@{ class = 'big'; memGb = 25; threads = 4; grant = 4; exclusive = $false; admitted = ([DateTime]::UtcNow.Ticks - 900 * 10000000L); run = 'r1'; from = 'history'; runs = 5 }
$q12PB = [pscustomobject]@{ Ok = $true; MemFreeGb = 11.5; MemTotalGb = 32; Cpus = 16; CpuPct = 2; Runners = 1; ProbeStart = [DateTime]::UtcNow.Ticks; Runs = @([pscustomobject]@{ Id = 'r1'; MemMb = 20480; PeakMb = 20480; Cores30 = 4; RunSec = 900 }) }
$q12RB = Get-MachineRoom $q12PB @($q12WL) $q12MB $q12RkB
$q12FB = Test-JobFits (Get-JobNeed 's' $q12MB $q12RkB $q12RB.Capacity) $q12RB
$q12Idle = Get-MachineRoom ([pscustomobject]@{ Ok = $true; MemFreeGb = 31; MemTotalGb = 32; Cpus = 16; CpuPct = 2; Runners = 0; ProbeStart = [DateTime]::UtcNow.Ticks }) @() $q12MB $q12RkB
Assert-True (-not $q12FB.Fits -and $q12FB.Why -like 'full:*' -and $q12Idle.EmptyMemGb -eq (Get-EmptyRoomGb $q12RB.Capacity $q12RkB)) "Q12c: beside a running room-cut lease (25 GB on a 32 GB machine) a 0.5 GB job is full, and the ledger's empty room equals Get-EmptyRoomGb (room $($q12RB.MemGb): '$($q12FB.Why)')"
# a Whole need beside an orphan says so, not "waits for the machine to empty"
$q12RkO = Expand-RankingForMachines (Get-PruneRanking '@{ Needs = @{ w = @{ MemGb = 40 } } }') @($q12MB)
$q12RO = Get-MachineRoom ([pscustomobject]@{ Ok = $true; MemFreeGb = 20; MemTotalGb = 32; Cpus = 16; CpuPct = 2; Runners = 1; ProbeStart = [DateTime]::UtcNow.Ticks }) @() $q12MB $q12RkO
Assert-True ((Test-JobFits (Get-JobNeed 'w' $q12MB $q12RkO $q12RO.Capacity) $q12RO).Why -eq 'a run no lease explains is there') 'Q12c: a whole-machine need beside a run no lease explains: "a run no lease explains is there"'
# 2: a MemGb that comes from an os: entry is named by that key
$q12Os = New-CapMachine 'lap' 'windows' 8
$q12RkOs = Expand-RankingForMachines (Get-PruneRanking "@{ Classes = @{ t = @{ 'os:windows' = @{ MemGb = 7 } } } }") @($q12Os)
$q12Ref = Get-MemoryRefusal 't' $q12Os $q12RkOs (Get-MachineCapacity (New-CapProbe 8) $q12Os $q12RkOs)
$q12RkNm = Expand-RankingForMachines (Get-PruneRanking "@{ Classes = @{ t = @{ lap = @{ MemGb = 7 } } } }") @($q12Os)
Assert-True ($q12Ref -like '*class t needs 7 GB (Classes.t.os:windows.MemGb; lower it to run it there)' -and (Get-NeedTableMem 't' $q12Os $q12RkOs).Key -eq 'Classes.t.os:windows.MemGb' -and (Get-MemoryRefusal 't' $q12Os $q12RkNm (Get-MachineCapacity (New-CapProbe 8) $q12Os $q12RkNm)) -like '*(Classes.t.lap.MemGb; lower it to run it there)') "Q12c: a MemGb from an os: entry is named Classes.t.os:windows.MemGb, one from the machine's own entry Classes.t.lap.MemGb ($q12Ref)"
# 4: the replaced reserve names where it is written
$q12Rk4 = Get-PruneRanking '@{ Free = @{ KeepFreeGb = @{ windows = 10 } } }'
$q12W4 = @(Get-RankingWarnings $q12Rk4 @(New-CapMachine 'k4' 'windows' 12))
$q12W4f = @(Get-RankingWarnings (Get-PruneRanking '@{ }') @(New-CapMachine 'k5' 'windows' 12 10))
Assert-True ((Count-Match $q12W4 'machine k4: Free\.KeepFreeGb\.windows 10 leaves under 6 GB of its 12 GB: the default applies \(reads 6 GB\)') -eq 1 -and (Count-Match $q12W4f 'machine k5: KeepFreeGb 10 leaves under 6 GB of its 12 GB') -eq 1) 'Q12c: the replaced reserve names Free.KeepFreeGb.<os> when it comes from the ranking and KeepFreeGb when it comes from the machine file'
# 6: memory less reserve less Free.OsUseGb is nothing: every job takes the whole machine
$q12W6 = @(Get-RankingWarnings (Get-PruneRanking '@{ Free = @{ OsUseGb = 3 } }') @(New-CapMachine 'o1' 'windows' 8; New-CapMachine 'o2' 'windows' 16))
Assert-True ((Count-Match $q12W6 'machine o1: its 8 GB less the reserve \(6 GB\) and Free\.OsUseGb \(3 GB\) leave no room: every job takes the whole machine') -eq 1 -and (Count-Match $q12W6 'machine o2: .*no room') -eq 0 -and (Count-Match @(Get-RankingWarnings (Get-PruneRanking '@{ }') @(New-CapMachine 'o3' 'windows' 8)) 'no room') -eq 0) 'Q12c: a machine whose memory less reserve less Free.OsUseGb is 0 is named once; one with room, or the default OsUseGb on 8 GB, says nothing'

# ---- Q13e (H1): memory used by a program mq did not start counts: a need is Whole by the probe only for what an idle OS uses (Free.OsIdleGb), a larger shortfall is "full" ----
# (Q12c took any need above the empty machine's free memory for Whole, which starts on a machine with none of our jobs whatever is using its memory)
$q13T0 = [long][DateTime]::UtcNow.Ticks
$q13Mach = { param($name, $os, $mem, $thr, $max) $r = @{ Transport = 'ssh'; Alias = $name; Os = $os; Root = $(if ($os -eq 'macos') { '~/mq' } else { 'C:\mq' }); MaxJobs = $max; MemGb = $mem; Threads = $thr }; New-MachineObject $name $r (Test-MachineConfig $name $r) $false }
$q13Probe = { param($total, $free, $commit = $null) $p = [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemTotalGb = $total; MemFreeGb = $free; Cpus = 16; CpuPct = 2; PrevCpuPct = 2; Busy = 'none'; Ac = 'yes'; Runners = 0; ProbeStart = ($q13T0 - [long]10e7); Time = $q13T0 }; if ($null -ne $commit) { $p | Add-Member -NotePropertyName CommitFreeGb -NotePropertyValue $commit }; $p }
$q13Bld = & $q13Mach 'builder' 'windows' 32 16 4
$q13Mini = & $q13Mach 'mini' 'macos' 24 12 3
$q13Rk = Import-Ranking ''
$q13Rk.Needs = @{ s4 = @{ MemGb = 4; Threads = 2 }; s05 = @{ MemGb = 0.5; Threads = 1 }; c3 = @{ MemGb = 3; Threads = 2 }; p2 = @{ MemGb = 2; Threads = 2 } }
$q13Rk.Classes = @{ s4 = @{ builder = @{ Run = 1 } }; s05 = @{ builder = @{ Run = 1 } }; c3 = @{ mini = @{ Run = 1 }; builder = @{ Run = 2 } }; p2 = @{ builder = @{ Run = 1 } } }
$q13Ex = Expand-RankingForMachines $q13Rk @($q13Bld, $q13Mini)
# F1: a 32 GB builder (reserve 6) with 6 GB free: 4 GB does not start
$q13R1 = Get-MachineRoom (& $q13Probe 32 6) @() $q13Bld $q13Ex; $q13N1 = Get-JobNeed 's4' $q13Bld $q13Ex $q13R1.Capacity; $q13F1 = Test-JobFits $q13N1 $q13R1
Assert-True (-not $q13F1.Fits -and $q13F1.Why -like 'full:*' -and -not (Test-NeedTakesWholeMachine $q13N1 $q13R1)) "Q13e F1: 4 GB on a 32 GB builder with 6 GB free (reserve 6) is full, not whole ('$($q13F1.Why)')"
# F2: 3 GB free (under the reserve): neither a 0.5 nor a 4 GB job starts
foreach ($q13Cl in 's05', 's4') {
    $q13R2 = Get-MachineRoom (& $q13Probe 32 3) @() $q13Bld $q13Ex; $q13N2 = Get-JobNeed $q13Cl $q13Bld $q13Ex $q13R2.Capacity; $q13F2 = Test-JobFits $q13N2 $q13R2
    Assert-True (-not $q13F2.Fits -and $q13F2.Why -like 'full:*') "Q13e F2: $q13Cl with 3 GB free (reserve 6) is full ('$($q13F2.Why)')"
}
# the same machine idle (the OS uses 4 GB): both start, and a need above what that leaves free (but under the room) still does, as a whole need
$q13RI = Get-MachineRoom (& $q13Probe 32 28) @() $q13Bld $q13Ex
Assert-True ((Test-JobFits (Get-JobNeed 's05' $q13Bld $q13Ex $q13RI.Capacity) $q13RI).Fits -and (Test-JobFits (Get-JobNeed 's4' $q13Bld $q13Ex $q13RI.Capacity) $q13RI).Fits) 'Q13e: the idle builder (28 GB free) takes both'
$q13Rk24 = @{} + $q13Ex; $q13Rk24.Needs = @{ s24 = @{ MemGb = 24; Threads = 2 } }
$q13N24 = Get-JobNeed 's24' $q13Bld $q13Rk24 $q13RI.Capacity
Assert-True (-not $q13N24.Whole -and (Test-NeedTakesWholeMachine $q13N24 $q13RI) -and (Test-JobFits $q13N24 $q13RI).Fits) 'Q13e: 24 GB on the idle 32 GB builder (28 free, empty 22, room 25: an idle OS''s 3 GB short) is whole by the probe and starts on the empty machine'
$q13RF = Get-MachineRoom (& $q13Probe 32 25.9) @() $q13Bld $q13Ex
Assert-True (-not (Test-NeedTakesWholeMachine $q13N24 $q13RF) -and -not (Test-JobFits $q13N24 $q13RF).Fits) 'Q13e: 0.1 GB more used than an idle OS (Free.OsIdleGb.windows 6: 25.9 free of 32): the same 24 GB is full'
# F3: placement: the loaded mini (4.5 GB free, needs 3, reserve 2) against the idle builder (26 free): the builder
$q13St = { param($m, $p, $leases = @()) $room = Get-MachineRoom $p $leases $m $q13Ex; [pscustomobject]@{ Name = $m.Name; Free = $true; FreeSlots = [Math]::Max(0, [int]$room.Cap - [int]$room.Jobs); Reachable = $true; Worktrees = @(); Machine = $m; Room = $room; DispatcherHold = ''; Leases = @($leases); Jumps = $null } }
$q13States = @((& $q13St $q13Mini (& $q13Probe 24 4.5)), (& $q13St $q13Bld (& $q13Probe 32 26)))
$q13Tk = [pscustomobject]@{ Id = 't1'; Time = $q13T0; Worktree = 'w1'; Class = 'c3'; Group = ''; Only = ''; Pinned = @(); Exclude = @(); Running = $false; Turn = 0 }
$q13A = Get-Assignments @($q13Tk) $q13States $q13Ex $null ([datetime]::new($q13T0, 'Utc'))
Assert-True ($q13A.Assign['t1'] -eq 'builder') "Q13e F3: a 3 GB job goes to the idle builder, not the mini with 4.5 GB free (assigned to '$($q13A.Assign['t1'])')"
# F4: an old 4 GB ticket does not hold a builder where a foreign load keeps it off (6 GB free, a 2 GB lease of ours there): a fitting 0.5 GB ticket starts
$q13Ls = [pscustomobject]@{ class = 'p2'; memGb = 2; threads = 2; exclusive = $false; admitted = ($q13T0 - [long]600e7); worktree = 'wl' }
# (the lease's run line is in the probe: what it uses is known, so the rest of the memory in use is a load that is not ours; with no line it could be the lease's own, Q14c L1 below)
$q13LsR = [pscustomobject]@{ class = 'p2'; memGb = 2; threads = 2; exclusive = $false; admitted = ($q13T0 - [long]600e7); worktree = 'wl'; run = 'rl' }
$q13PF = & $q13Probe 32 6; $q13PF.Runners = 1; $q13PF | Add-Member -NotePropertyName Runs -NotePropertyValue @([pscustomobject]@{ Id = 'rl'; MemMb = 2048; PeakMb = 2048; Cores30 = 1; RunSec = 500 })
$q13SB = & $q13St $q13Bld $q13PF @($q13LsR)
$q13Old = [pscustomobject]@{ Id = 'old'; Time = ($q13T0 - [long]400e7); Worktree = 'wo'; Class = 's4'; Group = ''; Only = ''; Pinned = @(); Exclude = @(); Running = $false; Turn = 0 }
$q13Young = [pscustomobject]@{ Id = 'young'; Time = ($q13T0 - [long]10e7); Worktree = 'wy'; Class = 's05'; Group = ''; Only = ''; Pinned = @(); Exclude = @(); Running = $false; Turn = 0 }
$q13A4 = Get-Assignments @($q13Old, $q13Young) @($q13SB) $q13Ex $null ([datetime]::new($q13T0, 'Utc'))
Assert-True ($q13A4.Hold.Count -eq 0) "Q13e F4: a 4 GB ticket that the foreign load keeps off the builder (6 GB free, a 2 GB lease of ours: empty room 2) takes no hold (holds: $(@($q13A4.Hold.Keys) -join ','))"
# the same ticket with the memory free to hold it: it holds, as before
$q13SB2 = & $q13St $q13Bld (& $q13Probe 32 9) @($q13Ls)
$q13A4b = Get-Assignments @($q13Old, $q13Young) @($q13SB2) $q13Ex $null ([datetime]::new($q13T0, 'Utc'))
Assert-True ($q13A4b.Hold.ContainsKey('builder') -and $q13A4b.Hold['builder'].Id -eq 'old') 'Q13e F4: with 9 GB free (3 GB of room now, 5 once our lease ends: the 4 GB ticket fits the empty builder) the old ticket still holds'
# the audit's four configurations: a 6 GB test with the memory used by something else, on an idle-looking empty machine (no jobs, no orphan): full, never started
foreach ($q13C in @(
        @('16 GB Windows, 4 GB free', 'windows', 16, 4, $null, 2, 2),
        @('16 GB Windows, 1 GB free, CPU 99/99', 'windows', 16, 1, $null, 99, 99),
        @('32 GB Windows, CommitFreeGb 2, 20 free', 'windows', 32, 20, 2, 2, 2),
        @('24 GB Mac, 3 GB free', 'macos', 24, 3, $null, 2, 2))) {
    $q13M = & $q13Mach 'w' $q13C[1] $q13C[2] 8 4
    $q13RkA = Expand-RankingForMachines (Get-PruneRanking "@{ Needs = @{ test = @{ MemGb = 6; Share = 0.5 } }; Classes = @{ test = @{ w = @{ Run = 60 } } } }") @($q13M)
    $q13P = & $q13Probe $q13C[2] $q13C[3] $q13C[4]; $q13P.CpuPct = $q13C[5]; $q13P.PrevCpuPct = $q13C[6]
    $q13Cp = Get-MachineCapacity $q13P $q13M $q13RkA; $q13NA = Get-JobNeed 'test' $q13M $q13RkA $q13Cp; $q13FA = Test-JobFits $q13NA (Get-MachineRoom $q13P @() $q13M $q13RkA)
    Assert-True (-not $q13FA.Fits -and $q13FA.Why -like 'full*') "Q13e: $($q13C[0]), test 6 GB: not started ('$($q13FA.Why)')"
}
# the commit limit is never an idle OS's use: 6 GB, 20 free and 8 of commit free (reserve 6: 2 GB of commit room) is full though memory alone would hold it
$q13M = & $q13Mach 'w' 'windows' 32 8 4
$q13RkC = Expand-RankingForMachines (Get-PruneRanking "@{ Needs = @{ c6 = @{ MemGb = 6; Share = 0.5 } }; Classes = @{ c6 = @{ w = @{ Run = 60 } } } }") @($q13M)
$q13PC = & $q13Probe 32 30 8; $q13RC = Get-MachineRoom $q13PC @() $q13M $q13RkC
Assert-True (-not (Test-JobFits (Get-JobNeed 'c6' $q13M $q13RkC $q13RC.Capacity) $q13RC).Fits -and $q13RC.EmptyCommitGb -eq 2) 'Q13e: a commit room of 2 GB (CommitFreeGb 8, reserve 6) never turns a 6 GB need whole'
# Free.OsIdleGb: the default per OS, a table that names one OS keeps the other, a bad value is the default with a warning
$q13Rk0 = Get-PruneRanking '@{ }'
Assert-True ((Get-OsIdleGb 'windows' $q13Rk0) -eq 6 -and (Get-OsIdleGb 'macos' $q13Rk0) -eq 8 -and (Get-OsIdleGb 'linux' $q13Rk0) -eq 6 -and (Get-OsIdleGb 'windows' @{}) -eq 6 -and $q13Rk0.Free.OsIdleGb.windows -eq 6) 'Q14c M1: Free.OsIdleGb defaults to windows 6 (was 4), macos 8 (any other OS reads as windows; a hand-made ranking too)'
$q13RkW = Get-PruneRanking '@{ Free = @{ OsIdleGb = @{ windows = 10 } } }'
Assert-True ((Get-OsIdleGb 'windows' $q13RkW) -eq 10 -and (Get-OsIdleGb 'macos' $q13RkW) -eq 8 -and (Get-OsIdleSlackGb 'windows' $q13RkW) -eq 9 -and (Count-Match @(Get-RankingWarnings $q13RkW @()) 'OsIdleGb') -eq 0) 'Q13e: OsIdleGb = @{ windows = 10 } keeps the Mac''s 8, slack 9 (10 less OsUseGb 1), no warning'
foreach ($q13V in '0', '-1', '2000', "'x'") {
    $q13RkB = Get-PruneRanking "@{ Free = @{ OsIdleGb = @{ windows = $q13V; macos = 6 } } }"
    $q13WB = @(Get-RankingWarnings $q13RkB @())
    Assert-True ((Get-OsIdleGb 'windows' $q13RkB) -eq 6 -and (Get-OsIdleGb 'macos' $q13RkB) -eq 6 -and (Count-Match $q13WB 'Free\.OsIdleGb\.windows') -eq 1 -and (Count-Match $q13WB 'Free\.OsIdleGb\.macos') -eq 0) "Q13e: Free.OsIdleGb.windows = $q13V reads as 6 with one warning ($($q13WB -join ' | '))"
}
$q13RkN = Get-PruneRanking '@{ Free = @{ OsIdleGb = 5 } }'
Assert-True ((Get-OsIdleGb 'windows' $q13RkN) -eq 6 -and (Count-Match @($q13RkN.ShapeProblems) 'Free\.OsIdleGb is not a table') -eq 1) 'Q13e: Free.OsIdleGb as a number is no table by OS: ignored with a warning'
Assert-True ((Count-Match @(Get-RankingWarnings (Get-PruneRanking '@{ Free = @{ OsIdleGb = @{ windows = 6 } } }') @()) 'not a known key') -eq 0) 'Q13e: Free.OsIdleGb is a known key'
# Free.OsIdleGb raised to what a heavy OS uses: the 6 GB test of the audit's first case (16 GB, 4 free) is then whole
$q13M = & $q13Mach 'w' 'windows' 16 8 4
$q13RkO = Expand-RankingForMachines (Get-PruneRanking "@{ Free = @{ OsIdleGb = @{ windows = 14 } }; Needs = @{ test = @{ MemGb = 6; Share = 0.5 } }; Classes = @{ test = @{ w = @{ Run = 60 } } } }") @($q13M)
$q13PO = & $q13Probe 16 4; $q13RO = Get-MachineRoom $q13PO @() $q13M $q13RkO
Assert-True ((Test-JobFits (Get-JobNeed 'test' $q13M $q13RkO $q13RO.Capacity) $q13RO).Fits) 'Q13e: with Free.OsIdleGb.windows 14 the machine with 4 GB free of 16 is an idle one: the 6 GB test starts on it'
# I6 and the band at Free.OsUseGb 1, 4 and 8: an idle machine (the OS uses 4 GB on Windows, 8 on macOS) never stalls a class it does not refuse
$q13N = 0; $q13Bad = New-Object Collections.ArrayList
foreach ($q13Ou in 1, 4, 8) {
    $q13Rk0 = Get-PruneRanking "@{ Free = @{ OsUseGb = $q13Ou }; $q11Classes }"
    foreach ($q13Os in 'windows', 'macos') { foreach ($q13Mem in 4, 8, 16, 32) { foreach ($q13Keep in @($null, 0, 2, 6, 31)) {
        $q13M = New-CapMachine 'm' $q13Os $q13Mem $q13Keep
        $q13Rk = Expand-RankingForMachines (@{} + $q13Rk0) @($q13M)
        $q13Pi = [pscustomobject]@{ Ok = $true; MemFreeGb = [Math]::Max(0.0, $q13Mem - $(if ($q13Os -eq 'windows') { 4 } else { 8 })); MemTotalGb = $q13Mem; Cpus = 8; CpuPct = 1; Runners = 0; ProbeStart = [DateTime]::UtcNow.Ticks }
        $q13Cp = Get-MachineCapacity $q13Pi $q13M $q13Rk; $q13Ro = Get-MachineRoom $q13Pi @() $q13M $q13Rk
        foreach ($q13Cl in 'other', 'small', 'big', 'xnomem', 'xmem', 'gate12') {
            if (Get-MemoryRefusal $q13Cl $q13M $q13Rk $q13Cp) { continue }
            $q13N++; $q13Fi = Test-JobFits (Get-JobNeed $q13Cl $q13M $q13Rk $q13Cp) $q13Ro
            if (-not $q13Fi.Fits) { [void]$q13Bad.Add("OsUseGb $q13Ou/$q13Os/mem $q13Mem/keep $q13Keep/class ${q13Cl}: $($q13Fi.Why)") }
        }
    } } }
}
Assert-True ($q13N -gt 300 -and $q13Bad.Count -eq 0) "Q13e I6 at Free.OsUseGb 1, 4 and 8: $q13N cases, $($q13Bad.Count) stalls: $(@($q13Bad | Select-Object -First 4) -join ' | ')"
$q13N = 0; $q13Bad = New-Object Collections.ArrayList
foreach ($q13Ou in 0.5, 1, 2, 4, 6, 8) {
    foreach ($q13Bn in @(
            @('windows', 8, 4.5, 1.5, 0.5), @('macos', 4, 1.6, 1.5, 0.5), @('windows', 31.8, 27.8, 8, 21.9), @('macos', 24, 16, 16, $null))) {
        $q13M = New-CapMachine 'bm' $q13Bn[0] $q13Bn[1]
        $q13Rk = Expand-RankingForMachines (Get-PruneRanking "@{ Free = @{ OsUseGb = $q13Ou }; Needs = @{ u = @{ MemGb = $($q13Bn[3]); Threads = 1 } } }") @($q13M)
        $q13Est = $(if ($null -ne $q13Bn[4]) { @{ From = 'history'; Match = 'exact'; Runs = 5; OkRuns = 5; MemGb = [double]$q13Bn[4]; Cores = 1 } } else { $null })
        $q13Pb = [pscustomobject]@{ Ok = $true; MemFreeGb = $q13Bn[2]; MemTotalGb = $q13Bn[1]; Cpus = 8; CpuPct = 1; Runners = 0; ProbeStart = [DateTime]::UtcNow.Ticks }
        $q13Cp = Get-MachineCapacity $q13Pb $q13M $q13Rk; if (Get-MemoryRefusal 'u' $q13M $q13Rk $q13Cp) { continue }
        $q13N++; $q13Fi = Test-JobFits (Get-JobNeed 'u' $q13M $q13Rk $q13Cp $q13Est) (Get-MachineRoom $q13Pb @() $q13M $q13Rk)
        if (-not $q13Fi.Fits) { [void]$q13Bad.Add("OsUseGb $q13Ou/$($q13Bn[0]) $($q13Bn[1]) GB, $($q13Bn[2]) free: $($q13Fi.Why)") }
    }
}
Assert-True ($q13N -ge 20 -and $q13Bad.Count -eq 0) "Q13e band at Free.OsUseGb 0.5 to 8: a need between the probe's room and the empty room starts on the idle machine ($q13N cases, $($q13Bad.Count) stalls: $(@($q13Bad | Select-Object -First 4) -join ' | '))"
# L1: a lease of ours that closed after the probe started is in the probe's free memory: the empty room adds it back (12 GB lease closed, a 2 GB live: a 10 GB need is not whole, "full: 7 GB free")
$q13Rk5 = Import-Ranking ''; $q13Rk5.Needs = @{ t10 = @{ MemGb = 10; Threads = 2 }; p2 = @{ MemGb = 2; Threads = 2 } }; $q13Rk5.Classes = @{ t10 = @{ builder = @{ Run = 1 } }; p2 = @{ builder = @{ Run = 1 } } }
$q13Ex5 = Expand-RankingForMachines $q13Rk5 @($q13Bld)
$q13Live = [pscustomobject]@{ class = 'p2'; memGb = 2; threads = 2; exclusive = $false; admitted = ($q13T0 - [long]600e7) }
$q13Gone = [pscustomobject]@{ class = 'p2'; memGb = 12; threads = 2; exclusive = $false; admitted = ($q13T0 - [long]600e7); closed = ($q13T0 - [long]5e7) }
$q13R5 = Get-MachineRoom (& $q13Probe 32 13) @($q13Live) $q13Bld $q13Ex5 @($q13Gone); $q13N5 = Get-JobNeed 't10' $q13Bld $q13Ex5 $q13R5.Capacity; $q13F5 = Test-JobFits $q13N5 $q13R5
Assert-True ($q13R5.ClosedAfterProbe -eq 1 -and $q13R5.EmptyMemGb -eq 21 -and -not (Test-NeedTakesWholeMachine $q13N5 $q13R5) -and -not $q13F5.Fits -and $q13F5.Why -eq 'full: 7 GB free, needs 10') "Q13e L1: with a 12 GB lease closed after the probe the empty room is 21, the 10 GB need is full, not whole (empty $($q13R5.EmptyMemGb): '$($q13F5.Why)')"
# L2 and config 4: the wait estimate beside an orphan. A need above what the machine has with none of our jobs (the orphan's memory held by name) is full for the fit and is never estimated at "half a run"
$q13M8 = & $q13Mach 'e' 'windows' 8 8 4
$q13RkE = Expand-RankingForMachines (Get-PruneRanking "@{ Needs = @{ tiny = @{ MemGb = 0.5; Threads = 1 }; whole = @{ MemGb = 7; Threads = 1 } }; Classes = @{ tiny = @{ e = @{ Run = 60 } }; whole = @{ e = @{ Run = 60 } } } }") @($q13M8)
$q13PE = & $q13Probe 8 3; $q13PE.Runners = 1; $q13PE | Add-Member -NotePropertyName Runs -NotePropertyValue @([pscustomobject]@{ Id = 'orph'; MemMb = 600; PeakMb = 600; Cores30 = 1; RunSec = 3600 })
$q13RE = Get-MachineRoom $q13PE @() $q13M8 $q13RkE
foreach ($q13Cl in 'tiny', 'whole') {
    $q13WT = [pscustomobject]@{ Id = "t-$q13Cl"; Class = $q13Cl; Time = $q13T0 }
    $q13W = Get-MachineWaitSeconds $q13WT ([pscustomobject]@{ Name = 'e'; Machine = $q13M8; Room = $q13RE; Leases = @() }) @() $q13RkE $null ([datetime]::new($q13T0, 'Utc'))
    Assert-True ([double]::IsPositiveInfinity($q13W)) "Q13e config 4: $q13Cl beside an orphan on a machine whose empty room it exceeds: the wait estimate is infinite (is $q13W s)"
}
# F6: a 9 GB need beside an orphan (6 GB, the default) with 12 GB free of 32: full, and no estimate
$q13P6 = & $q13Probe 32 12; $q13P6.Runners = 1
$q13Rk6 = @{} + $q13Ex; $q13Rk6.Needs = @{ s4 = @{ MemGb = 9; Threads = 2 } }
$q13R6 = Get-MachineRoom $q13P6 @() $q13Bld $q13Rk6; $q13N6 = Get-JobNeed 's4' $q13Bld $q13Rk6 $q13R6.Capacity
$q13W6 = Get-MachineWaitSeconds ([pscustomobject]@{ Id = 't6'; Time = $q13T0; Class = 's4' }) ([pscustomobject]@{ Name = 'builder'; Machine = $q13Bld; Room = $q13R6; Leases = @() }) @() $q13Rk6 $null ([datetime]::new($q13T0, 'Utc'))
Assert-True (-not (Test-JobFits $q13N6 $q13R6).Fits -and [double]::IsPositiveInfinity($q13W6)) "Q13e F6: a 9 GB need beside an orphan with 12 GB free is full and its wait estimate is infinite (was 60.5 s; is $q13W6)"
# N2: a start that takes the whole machine without being an exclusive class is marked in the journal's placement
$q13Pl = Get-PlacementReason 'c3' 'builder' @() @{} $q13Ex '' @() @{} $q13N24 $q13RI
$q13Pl2 = Get-PlacementReason 'c3' 'builder' @() @{} $q13Ex '' @() @{} (Get-JobNeed 's4' $q13Bld $q13Ex $q13RI.Capacity) $q13RI
Assert-True ($q13Pl.need['whole'] -eq $true -and -not $q13Pl2.need.Contains('whole')) 'Q13e N2: placement.need.whole is true for a whole-machine start (here by the probe) and left out for one that is not'

# ---- Q14c ----
# M1 (r14 A): an idle OS that uses a little more than Free.OsIdleGb brought the band stall back. Windows' default is 6 now; a need that does not fit an idle machine says which key to raise
$q14Cls = 'n1', 'n4', 'n8', 'n12', 'n18'
$q14Ent = (($q14Cls + 'other') | ForEach-Object { "$_ = @{ w = @{ Run = 60 } }" }) -join '; '
$q14N = 0; $q14Fit = 0; $q14Named = 0; $q14Bad = New-Object Collections.ArrayList
foreach ($q14C in @(@('windows', 16), @('windows', 32), @('macos', 16), @('macos', 24))) {
    $q14M = & $q13Mach 'w' $q14C[0] $q14C[1] 16 4
    $q14Idle = $(if ($q14C[0] -eq 'macos') { 8 } else { 6 })
    $q14Rk = Expand-RankingForMachines (Get-PruneRanking "@{ Needs = @{ n1 = @{ MemGb = 1; Threads = 1 }; n4 = @{ MemGb = 4; Threads = 1 }; n8 = @{ MemGb = 8; Threads = 1 }; n12 = @{ MemGb = 12; Threads = 1 }; n18 = @{ MemGb = 18; Threads = 1 } }; Classes = @{ $q14Ent } }") @($q14M)
    foreach ($q14D in -0.5, 0, 0.1, 1, 2) {
        $q14Ro = Get-MachineRoom (& $q13Probe $q14C[1] ($q14C[1] - $q14Idle - $q14D)) @() $q14M $q14Rk
        foreach ($q14Cl in 'n1', 'n4', 'other', 'n8', 'n12', 'n18') {
            if (Get-MemoryRefusal $q14Cl $q14M $q14Rk $q14Ro.Capacity) { continue }
            $q14N++; $q14F = Test-JobFits (Get-JobNeed $q14Cl $q14M $q14Rk $q14Ro.Capacity) $q14Ro
            if ($q14F.Fits) { $q14Fit++ } elseif ($q14F.Why -like "full: * GB free, needs * (* GB in use, over Free.OsIdleGb.$($q14C[0]) $q14Idle)") { $q14Named++ } else { [void]$q14Bad.Add("$($q14C[0]) $($q14C[1]) GB, use $($q14Idle + $q14D), ${q14Cl}: '$($q14F.Why)'") }
        }
    }
}
Assert-True ($q14N -gt 90 -and $q14Fit -gt 40 -and $q14Named -gt 10 -and $q14Bad.Count -eq 0) "Q14c M1 (r14 A grid): $q14N cases, $q14Fit fit, $q14Named wait with a reason that names Free.OsIdleGb.<os>, $($q14Bad.Count) neither: $(@($q14Bad | Select-Object -First 4) -join ' | ')"
$q14M16 = & $q13Mach 'w' 'windows' 16 16 4
$q14Rk16 = Expand-RankingForMachines (Get-PruneRanking "@{ Classes = @{ other = @{ w = @{ Run = 60 } } } }") @($q14M16)
$q14R5 = Get-MachineRoom (& $q13Probe 16 11) @() $q14M16 $q14Rk16; $q14R7 = Get-MachineRoom (& $q13Probe 16 9) @() $q14M16 $q14Rk16
Assert-True ((Test-JobFits (Get-JobNeed 'other' $q14M16 $q14Rk16 $q14R5.Capacity) $q14R5).Fits -and (Test-JobFits (Get-JobNeed 'other' $q14M16 $q14Rk16 $q14R7.Capacity) $q14R7).Why -ceq 'full: 3 GB free, needs 6 (7 GB in use, over Free.OsIdleGb.windows 6)') 'Q14c M1: the default 6 GB class starts on a 16 GB Windows machine whose OS uses 5 GB; at 7 GB it is full and the reason names the key and the figures'
$q14Rk4 = Expand-RankingForMachines (Get-PruneRanking "@{ Free = @{ OsIdleGb = @{ windows = 4 } }; Classes = @{ other = @{ w = @{ Run = 60 } } } }") @($q14M16)
$q14R4 = Get-MachineRoom (& $q13Probe 16 11) @() $q14M16 $q14Rk4
Assert-True ((Test-JobFits (Get-JobNeed 'other' $q14M16 $q14Rk4 $q14R4.Capacity) $q14R4).Why -ceq 'full: 5 GB free, needs 6 (5 GB in use, over Free.OsIdleGb.windows 4)') 'Q14c M1: with Free.OsIdleGb.windows 4 the OS at 5 GB is over it and the reason says so (the old default, r14 A)'
# the note is for a machine none of our jobs run on: beside a lease the figure is not the OS's alone
$q14RL = Get-MachineRoom (& $q13Probe 16 5) @([pscustomobject]@{ class = 'other'; memGb = 1; threads = 1; exclusive = $false; admitted = ($q13T0 - [long]600e7) }) $q14M16 $q14Rk16
Assert-True ((Test-JobFits (Get-JobNeed 'other' $q14M16 $q14Rk16 $q14RL.Capacity) $q14RL).Why -notlike '*OsIdleGb*') 'Q14c M1: beside a lease of ours the reason does not blame the OS'
# the use against Free.OsIdleGb, for -Status and `mq machine probe`
$q14U1 = Get-IdleUse $q14M16 $q14Rk16 16 11; $q14U2 = Get-IdleUse $q14M16 $q14Rk16 16 4
Assert-True ((Format-IdleUse $q14U1) -ceq 'use 5 GB, idle OS 6 (Free.OsIdleGb.windows)' -and -not $q14U1.Over -and $q14U2.Over -and (Format-IdleUse $q14U2) -like 'use 12 GB, idle OS 6 (Free.OsIdleGb.windows) OVER*' -and $null -eq (Get-IdleUse $q14M16 $q14Rk16 16 '') -and $null -eq (Get-IdleUse $q14M16 $q14Rk16 '' 4)) 'Q14c M1: Get-IdleUse / Format-IdleUse give the probe''s use against Free.OsIdleGb.<os>, nothing for a missing figure'

# M2 (r14 G): a commit shortfall is never Whole, so a need between the commit room and the empty room never fitted the idle machine and waited. With none of our runs there it is refused at once
$q14M32 = & $q13Mach 'w' 'windows' 32 16 4
$q14RkG = Expand-RankingForMachines (Get-PruneRanking "@{ Needs = @{ n20 = @{ MemGb = 20; Threads = 2 }; n22 = @{ MemGb = 22; Threads = 2 }; n24 = @{ MemGb = 24; Threads = 2 }; n26 = @{ MemGb = 26; Threads = 2 } }; Classes = @{ n20 = @{ w = @{ Run = 60 } }; n22 = @{ w = @{ Run = 60 } }; n24 = @{ w = @{ Run = 60 } }; n26 = @{ w = @{ Run = 60 } } } }") @($q14M32)
$q14Now = [datetime]::new($q13T0, 'Utc'); $q14Bad = New-Object Collections.ArrayList
foreach ($q14G in @(@(34, 28, @()), @(27, 21, @('n22', 'n24')), @(26, 20, @('n22', 'n24')))) {
    $q14P = & $q13Probe 32 28 $q14G[0]; $q14P | Add-Member -NotePropertyName CommitLimitGb -NotePropertyValue ($q14G[0] + 6); $q14P | Add-Member -NotePropertyName CommitGrowable -NotePropertyValue '0'; $q14Ro = Get-MachineRoom $q14P @() $q14M32 $q14RkG; $q14Fr = Get-MachineFree $q14P '' 0 $q14RkG $q14Now $q14M32
    foreach ($q14Cl in 'n20', 'n22', 'n24', 'n26') {
        $q14Ref = Get-MemoryRefusal $q14Cl $q14M32 $q14RkG $q14Ro.Capacity; $q14Bl = Get-JobBlockers $q14Cl @($q14M32) $q14RkG @{ w = $q14Fr } @() '' @() $q14Now 600
        $q14Want = $q14G[2] -contains $q14Cl
        if ($q14Want) { if ($q14Ref -notmatch "^commit headroom $($q14G[1]) GB " -or $q14Bl.Placeable -or $q14Bl.Text -notmatch "commit headroom $($q14G[1]) GB") { [void]$q14Bad.Add("commit $($q14G[0]) $q14Cl refused: '$q14Ref' / '$($q14Bl.Text)'") } }
        elseif ($q14Ref -or -not $q14Bl.Placeable) { [void]$q14Bad.Add("commit $($q14G[0]) ${q14Cl}: refused '$q14Ref'") }
        elseif ($q14Cl -ne 'n26' -and -not (Test-JobFits (Get-JobNeed $q14Cl $q14M32 $q14RkG $q14Ro.Capacity) $q14Ro).Fits) { [void]$q14Bad.Add("commit $($q14G[0]) ${q14Cl}: neither refused nor fits '$((Test-JobFits (Get-JobNeed $q14Cl $q14M32 $q14RkG $q14Ro.Capacity) $q14Ro).Why)'") }
    }
}
Assert-True ($q14Bad.Count -eq 0) "Q14c M2 (r14 G, Q15c: a fixed page file, limit = free + 6 charged): 28 GB free of 32, CommitFreeGb 34 / 27 / 26: a need above the commit headroom is refused at once and named, the others start (the table-Whole 26 GB keeps its trade-off): $(@($q14Bad | Select-Object -First 4) -join ' | ')"
# a run of ours there: the commit headroom is not a limit of the machine alone (the run's commit is in it): not refused, and the reason names the commit
$q14PC = & $q13Probe 32 28 27; $q14PC.Runners = 1; $q14PC | Add-Member -NotePropertyName Runs -NotePropertyValue @([pscustomobject]@{ Id = 'rc'; MemMb = 2048; PeakMb = 2048; Cores30 = 1; RunSec = 500 })
$q14LC = [pscustomobject]@{ class = 'n20'; memGb = 2; threads = 2; exclusive = $false; admitted = ($q13T0 - [long]600e7); run = 'rc' }
$q14RC = Get-MachineRoom $q14PC @($q14LC) $q14M32 $q14RkG
$q14FC = Test-JobFits (Get-JobNeed 'n22' $q14M32 $q14RkG $q14RC.Capacity) $q14RC
Assert-True ((Get-MemoryRefusal 'n22' $q14M32 $q14RkG $q14RC.Capacity) -eq '' -and -not $q14FC.Fits -and $q14FC.Why -like 'full: * GB of commit free, needs 22') "Q14c M2: with a run of ours there a 22 GB need is not refused and its reason names the commit ('$($q14FC.Why)')"

# M1 (r15 Q15c): the commit figure is a snapshot. A growable (system-managed) page file, foreign commit or an orphan we cannot see make the free commit small on a machine that would run the job: only a
# FIXED page file refuses at once, measured from the commit limit less an idle OS's use (Free.OsIdleGb) and the reserve, never from the current free figure; an old probe without the field never refuses
$q15Pr = { param($free, $limit, $growable) $p = & $q13Probe 32 28 $free; if ($null -ne $limit) { $p | Add-Member -NotePropertyName CommitLimitGb -NotePropertyValue $limit }; if ($null -ne $growable) { $p | Add-Member -NotePropertyName CommitGrowable -NotePropertyValue $growable }; $p }
$q15Bad = New-Object Collections.ArrayList
# (name, free commit, limit, growable, class, refused (a limit of 32, the memory, less an idle OS's 6 and the reserve 6 leaves 20 GB), fits now)
# (a limit of 0, an empty one or one below the 32 GB memory is no figure: never refused)
foreach ($q15 in @(
        @('growable, almost no commit free', 3, 40, '1', 'n22', $false, $false),
        @('growable, foreign commit on a 40 GB limit', 10, 40, '1', 'n22', $false, $false),
        @('growable, commit free enough', 34, 40, '1', 'n22', $false, $true),
        @('fixed, limit too small', 10, 32, '0', 'n22', $true, $false),
        @('fixed, limit too small, a 24 GB need', 10, 32, '0', 'n24', $true, $false),
        @('fixed, limit 0', 3, 0, '0', 'n22', $false, $false),
        @('fixed, empty limit', 3, '', '0', 'n22', $false, $false),
        @('fixed, limit below the memory', 3, 20, '0', 'n22', $false, $false),
        @('fixed, limit big enough, foreign commit now', 3, 40, '0', 'n22', $false, $false),
        @('fixed, limit exactly the need', 30, 34, '0', 'n22', $false, $true),
        @('probe without the field', 3, $null, $null, 'n22', $false, $false),
        @('growable unreadable (empty)', 3, 40, '', 'n22', $false, $false))) {
    $q15P = & $q15Pr $q15[1] $q15[2] $q15[3]; $q15Ro = Get-MachineRoom $q15P @() $q14M32 $q14RkG; $q15Fr = Get-MachineFree $q15P '' 0 $q14RkG $q14Now $q14M32
    $q15Ref = Get-MemoryRefusal $q15[4] $q14M32 $q14RkG $q15Ro.Capacity; $q15Bl = Get-JobBlockers $q15[4] @($q14M32) $q14RkG @{ w = $q15Fr } @() '' @() $q14Now 600
    $q15Fit = Test-JobFits (Get-JobNeed $q15[4] $q14M32 $q14RkG $q15Ro.Capacity) $q15Ro
    if ([bool]$q15Ref -ne $q15[5] -or $q15Bl.Placeable -eq $q15[5] -or $q15Fit.Fits -ne $q15[6]) { [void]$q15Bad.Add("$($q15[0]): refused '$q15Ref', placeable $($q15Bl.Placeable), fits $($q15Fit.Fits) '$($q15Fit.Why)'") }
    elseif ($q15[5] -and $q15Ref -notmatch '^commit headroom 20 GB \(fixed page file: commit limit 32 GB less an idle OS''s 6 GB less the 6 GB kept free\)') { [void]$q15Bad.Add("$($q15[0]): text '$q15Ref'") }
    elseif (-not $q15[5] -and -not $q15[6] -and $q15Fit.Why -notlike 'full: * GB of commit free, needs *') { [void]$q15Bad.Add("$($q15[0]): the wait does not name the commit '$($q15Fit.Why)'") }
}
Assert-True ($q15Bad.Count -eq 0) "Q15c M1: a growable page file, foreign commit or an old probe is never refused (the wait names the commit); a fixed one is refused from its limit less an idle OS and the reserve: $(@($q15Bad | Select-Object -First 4) -join ' | ')"

# L3 (r15 Q15c): the note that blames Free.OsIdleGb is for a machine with none of our jobs AND no orphan (a leftover run of ours is what uses the memory)
$q15Cap = @{ MemGb = 16; OsIdleGb = 6; OsIdleKey = 'Free.OsIdleGb.windows' }
$q15W = { param($orphans) Get-MemoryFullWhy @{ MemGb = 6 } @{ MemGb = 3; MemFreeGb = 4; Jobs = 0; Orphans = $orphans; Heavy = $false; Capacity = $q15Cap } }
Assert-True ((& $q15W 0) -ceq 'full: 3 GB free, needs 6 (12 GB in use, over Free.OsIdleGb.windows 6)' -and (& $q15W 1) -ceq 'full: 3 GB free, needs 6') 'Q15c L3: with an orphan on the machine the reason does not blame Free.OsIdleGb (none: it does)'

# L1 (r14 F): a lease of ours with no run line yet (it syncs, an old agent) may use more than it reserved: the shortfall is not called a load that is not ours, the ticket holds and its wait is finite
$q14RkL = Expand-RankingForMachines (Get-PruneRanking "@{ Needs = @{ n24 = @{ MemGb = 24; Threads = 2 }; p2 = @{ MemGb = 2; Threads = 2 }; s05 = @{ MemGb = 0.5; Threads = 1 } }; Classes = @{ n24 = @{ builder = @{ Run = 600 } }; p2 = @{ builder = @{ Run = 300 } }; s05 = @{ builder = @{ Run = 60 } } } }") @($q13Bld)
$q14Ls = [pscustomobject]@{ class = 'p2'; memGb = 6; threads = 2; exclusive = $false; admitted = ($q13T0 - [long]600e7); worktree = 'wl' }
$q14SL = $(& { $room = Get-MachineRoom (& $q13Probe 32 17) @($q14Ls) $q13Bld $q14RkL; [pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = [Math]::Max(0, [int]$room.Cap - [int]$room.Jobs); Reachable = $true; Worktrees = @(); Machine = $q13Bld; Room = $room; DispatcherHold = ''; Leases = @($q14Ls); Jumps = $null } })
$q14Big = [pscustomobject]@{ Id = 'big'; Time = ($q13T0 - [long]400e7); Worktree = 'wb'; Class = 'n24'; Group = ''; Only = ''; Pinned = @(); Exclude = @(); Running = $false; Turn = 0 }
$q14Small = [pscustomobject]@{ Id = 'small'; Time = ($q13T0 - [long]10e7); Worktree = 'ws'; Class = 's05'; Group = ''; Only = ''; Pinned = @(); Exclude = @(); Running = $false; Turn = 0 }
$q14AL = Get-Assignments @($q14Big, $q14Small) @($q14SL) $q14RkL $null $q14Now
$q14WL = Get-MachineWaitSeconds $q14Big $q14SL @() $q14RkL $null $q14Now
Assert-True ($q14SL.Room.LeasesNoLine -eq 1 -and $q14AL.Hold.ContainsKey('builder') -and $q14AL.Hold['builder'].Id -eq 'big' -and -not [double]::IsPositiveInfinity($q14WL)) "Q14c L1: a lease that reserves 6 and uses 9 with no run line: the 24 GB ticket holds the builder and its wait is finite (hold $(@($q14AL.Hold.Keys) -join ','), wait $q14WL)"

Complete-Tests