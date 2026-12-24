# Tests of several projects on one jobs folder and the same workers: each waiting process works out the whole queue with its own ranking, so a ticket of another
# project is judged by its owner's definition of the class. Also two clones of one repository. Fake machines and probes, temp folders only.
#   powershell -NoProfile -File test\multi-project.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'assert.ps1')
$repo = Split-Path -Parent $PSScriptRoot
foreach ($l in 'config', 'machines', 'remote-lib', 'job-lib', 'job-queue') { . (Join-Path $repo "lib\$l.ps1") }
$work = New-TestRoot

# The `app` project has its own classes; `tool` is on the default ones. Both say `build` and mean different machines.
$appFile = Join-Path $work 'app.psd1'
Write-TestFile $appFile @'
@{
    Needs = @{ unit = @{ MemGb = 20 } }
    Classes = @{
        build = @{ mini = @{ Run = 60 } }
        unit = @{ builder = @{ Run = 600 } }
        native = @{ builder = @{ Run = 60; Env = @{ A = 'x' } }; mini = @{ Run = 90 } }
    }
}
'@
$toolFile = Join-Path $work 'tool.psd1'
Write-TestFile $toolFile @'
@{
    Classes = @{
        build = @{ mini = @{ Run = 60 }; builder = @{ Run = 90 } }
        test = @{ builder = @{ Run = 120 } }
    }
}
'@
$app = Import-Ranking $appFile
$tool = Import-Ranking $toolFile

# A ticket as Invoke-JobQueue writes it (with its class's definition), read back from the queue folder.
function New-Queued([string]$dir, $ranking, [string]$class, [string]$worktree, [int]$ageSeconds = 0) {
    Initialize-JobsDir $dir
    $t = New-Ticket $dir @{ Worktree = $worktree; Class = $class; Command = @('x'); Def = (Get-TicketDefinition $class $ranking) }
    $f = Join-Path $dir "queue\$($t.Id).json"
    $j = [IO.File]::ReadAllText($f) | ConvertFrom-Json
    $j.Time = [DateTime]::UtcNow.Ticks - $ageSeconds * 10000000L
    Save-Ticket $dir $j
    $t.Id
}
function State([string]$name, [int]$slots, [int]$jobs = 0, [double]$memGb = 32) {
    $cap = @{ MemGb = 32.0; KeepFreeGb = 4.0; Threads = 16; OsUseGb = 2.0; OsIdleGb = 6.0 }
    [pscustomobject]@{ Name = $name; Free = $true; FreeSlots = $slots; Reachable = $true; Worktrees = @(); Machine = [pscustomobject]@{ Name = $name; Transport = 'ssh'; Os = 'windows' }
        Room = @{ Jobs = $jobs; Cap = $jobs + $slots; Exclusive = $false; Heavy = ''; Orphans = 0; MemGb = $memGb - 6; EmptyMemGb = 26.0; Threads = 16; EmptyThreads = 16; Capacity = $cap }; Leases = @() }
}
function Round([string]$dir, $reader, [object[]]$states) { Get-Assignments @(Get-Tickets $dir) $states $reader $null (Get-Date) }

# ---- one class name, two meanings ----
$q = Join-Path $work 'q1'
$a = New-Queued $q $app 'build' 'app-1' 60
$b = New-Queued $q $tool 'build' 'tool-1'
$busyMini = State 'mini' 0
$r = Round $q $tool @((State 'builder' 1), $busyMini)
Assert-Equal $r.Assign[$b] 'builder' 'the other project''s older `build` job cannot use the builder: no slot is kept for it there'
Assert-True (-not $r.Assign.ContainsKey($a)) 'and it is not placed on a machine its project never uses'
$r = Round $q $app @((State 'builder' 1), (State 'mini' 1))
Assert-Equal "$($r.Assign[$a])+$($r.Assign[$b])" 'mini+builder' 'the owner''s round agrees'

# ---- a class the reader does not have ----
$q = Join-Path $work 'q2'
$a = New-Queued $q $app 'unit' 'app-1' 600
$b = New-Queued $q $tool 'test' 'tool-1'
$half = State 'builder' 3 1 16      # one job running: 10 GB of room, the old job needs 20
$r = Round $q $tool @($half)
Assert-Equal $r.Hold['builder'].Id $a 'an old job of a class only its own project has still holds the machine'
Assert-True (-not $r.Assign.ContainsKey($b)) 'so a younger job of another project does not keep it waiting for ever'
Assert-Equal (Round $q $tool @((State 'builder' 2))).Assign[$a] 'builder' 'and with room it is placed first'

# ---- a definition that survives the queue file ----
$q = Join-Path $work 'q3'
$a = New-Queued $q $app 'native' 'app-1'
$t = @(Get-Tickets $q)[0]
$seen = Get-TicketRanking $t $tool
Assert-True ($seen.Classes['native']['builder'].Run -eq 60 -and -not $seen.Classes['native']['builder'].ContainsKey('Env')) 'the definition holds each entry without its Env'
$otherEnv = Import-Ranking $appFile; $otherEnv.Classes['native']['builder'].Env = @{ A = 'y' }
Assert-True ([object]::ReferenceEquals((Get-TicketRanking $t $otherEnv), $otherEnv)) 'a reader that differs only in an Env reads its own ranking'
$old = $t.PSObject.Copy(); $old.Def = [pscustomobject]@{ Class = ($app.Classes['native'] | ConvertTo-Json -Depth 5 | ConvertFrom-Json); Needs = $t.Def.Needs }
Assert-True ([object]::ReferenceEquals((Get-TicketRanking $old $otherEnv), $otherEnv)) 'and so does the reader of a ticket whose definition still has the Env'
Assert-True (-not $tool.Classes.ContainsKey('native')) 'the reader''s own ranking is not changed'
Assert-True ([object]::ReferenceEquals((Get-TicketRanking $t $app), $app)) 'the owner reads its own ranking'
Save-Ticket $q $t
Assert-Equal (Get-TicketRanking @(Get-Tickets $q)[0] $tool).Classes['native']['mini'].Run 90 'a ticket written again keeps it'

# ---- the wait loop: a second project''s process probes the machines of the first one''s waiting job ----
$mach = { param($name, $os) $raw = @{ Transport = 'ssh'; Alias = $name; Os = $os; Root = $(if ($os -eq 'windows') { 'C:\mq' } else { '~/mq' }); MaxJobs = 1; MemGb = 32; Threads = 16 }; New-MachineObject $name $raw (Test-MachineConfig $name $raw) $false }
$machines = @((& $mach 'builder' 'windows'), (& $mach 'mini' 'macos'))
$q = Join-Path $work 'q4'
[void](New-Queued $q $app 'unit' 'app-1' 600)
$script:probed = @(); $script:ran = @()
$ctx = @{ Dir = $q; Worktree = 'tool-1'; Class = 'build'; Command = @('x'); Machines = $machines; Ranking = $tool; Toolchain = ''; Now = { Get-Date }
    Probe = { param($m) $script:probed += $m.Name; [pscustomobject]@{ Ok = $true; FreeGb = 100; MemFreeGb = 30; CpuPct = 5; Busy = 'none'; Ac = 'yes'; Runners = 0; Time = [DateTime]::UtcNow.Ticks; DownSince = 0 } }
    Attempt = { param($m) $script:ran += $m.Name; @{ Code = 0; Abandoned = $false } }; Say = { param($s) }; PollMs = 20; Group = ''; Only = ''; IdleMs = 0; RetryPauseMs = 0; Pinned = @() }
$code = @(Invoke-JobQueue $ctx)[-1]
Assert-True ($code -eq 0 -and "$($script:ran)" -eq 'mini') "the older job of the other project keeps the builder: this one runs on mini (exit $code, ran $($script:ran))"
Assert-True ($script:probed -contains 'builder') 'the other job''s machine was probed'
Assert-Equal @(Get-Tickets $q).Count 1 'the other project''s ticket is left in place'

# ---- two clones of one repository, and one folder name in two parents ----
function New-Repo([string]$path) {
    [void](New-Item -ItemType Directory -Path $path -Force)
    & git -C $path init -q 2>&1 | Out-Null
    & git -C $path -c user.name=alice -c "user.email=$('alice' + [char]64 + 'test.invalid')" commit -q --allow-empty -m first 2>&1 | Out-Null
    $path
}
$one = New-Repo (Join-Path $work 'one\app')
& git clone -q $one (Join-Path $work 'two\app') 2>&1 | Out-Null
$two = Join-Path $work 'two\app'
Assert-True ((Get-WorktreeKey $one) -ne (Get-WorktreeKey $two)) 'two clones: a folder of its own on the workers'
Assert-Equal (Get-RepoId $one) (Get-RepoId $two) 'two clones: one repository'
Assert-True ((Get-CloneDir $one) -ne (Get-CloneDir $two)) 'two clones: a prune of one tells the other''s folders apart'

# ---- two repositories on the default config, at once on this controller: one slot between them, and each journal entry names its project ----
foreach ($v in 'MQ_PROJECT_CONFIG', 'MQ_JOURNAL_DIR', 'MQ_REMOTE_PREFIX') { Remove-Item -Path "Env:$v" -ErrorAction SilentlyContinue }
$env:MQ_MACHINES = New-TestRoot; $env:MQ_JOBS_DIR = New-TestRoot
$env:MQ_CONTROLLER_LOAD = '10,20'      # (an Overflow entry: this machine's real load must not decide the test)
[void](New-Item -ItemType Directory -Path (Join-Path $env:MQ_MACHINES 'default') -Force)
Copy-Item (Join-Path $repo 'examples\default\*.psd1') (Join-Path $env:MQ_MACHINES 'default')
$alpha = New-Repo (Join-Path $work 'alpha'); $beta = New-Repo (Join-Path $work 'beta')
$go = Join-Path $work 'go'
$hold = Join-Path $work 'hold.ps1'
Write-TestFile $hold "param(`$mark, `$go)`nSet-Content `$mark started`nfor (`$i = 0; `$i -lt 1200 -and -not (Test-Path `$go); `$i++) { Start-Sleep -Milliseconds 100 }"
function Start-Mq([string]$dir, [string]$mark, [string]$out) {
    Start-Process powershell.exe -PassThru -WindowStyle Hidden -WorkingDirectory $dir -RedirectStandardOutput $out -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $repo 'bin\mq.ps1')`"", 'job', '-Class', 'script', '--', 'powershell', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$hold`"", "`"$mark`"", "`"$go`"")
}
function Wait-For([scriptblock]$what) { for ($i = 0; $i -lt 1200; $i++) { if (& $what) { return $true }; Start-Sleep -Milliseconds 100 }; $false }
$m1 = Join-Path $work 'm1'; $m2 = Join-Path $work 'm2'
$p1 = Start-Mq $alpha $m1 (Join-Path $work 'o1'); $null = $p1.Handle
try {
    Assert-True (Wait-For { (Test-Path $m1) -or $p1.HasExited }) 'the first project''s job starts'
    Assert-True (Test-Path $m1) "the first project's job runs: $(Get-Content (Join-Path $work 'o1') -Raw)"
    $p2 = Start-Mq $beta $m2 (Join-Path $work 'o2'); $null = $p2.Handle
    Assert-True (Wait-For { @(Get-Tickets $env:MQ_JOBS_DIR | Where-Object { -not $_.Running }).Count -eq 1 }) 'the second project''s job queues'
    $held = @(Get-HeldLeases $env:MQ_JOBS_DIR 'desktop')
    Assert-True ($held.Count -eq 1 -and -not (Test-Path $m2)) 'the controller''s one slot is shared: the second project''s job does not start beside the first'
} finally { Set-Content $go go; foreach ($p in $p1, $p2) { if ($p -and -not $p.WaitForExit(120000)) { $p.Kill() } } }
Assert-Equal "$($p1.ExitCode) $($p2.ExitCode)" '0 0' 'both jobs finish'
Assert-True (Test-Path $m2) 'the second one ran after the first'
$entries = @(Get-ChildItem (Join-Path $env:MQ_JOBS_DIR 'journal') -Filter '*.json' | ForEach-Object { [IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json })
Assert-Equal (@($entries.project | Sort-Object) -join ',') 'alpha,beta' 'each journal entry names its own project'
Complete-Tests
