# Tests of an `Overflow` class entry: when the controller takes a job from the workers, and when it does not. No machine is used; the controller's load is given.
#   powershell -NoProfile -File test\overflow.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'assert.ps1')
$repo = Split-Path -Parent $PSScriptRoot
foreach ($l in 'config', 'machines', 'job-lib', 'job-queue') { . (Join-Path $repo "lib\$l.ps1") }

$file = Join-Path (New-TestRoot) 'ranking.psd1'
Write-TestFile $file @'
@{
    Needs = @{ build = @{ MemGb = 6 } }
    Classes = @{
        build = @{ builder = @{ Run = 120 }; mini = @{ Run = 60 }; desktop = @{ Run = 120; Overflow = $true } }
        split = @{ builder = @{ Run = 120 }; desktop = @{ Run = 120; Split = $true } }
    }
}
'@
$r = Import-Ranking $file
Assert-Equal @(Get-RankingWarnings $r @() | Where-Object { $_ -match 'Overflow' }).Count 0 'Overflow is a known key of a class entry'
Assert-True ((Test-SplitEntry 'build' 'desktop' $r) -and (Test-FallbackEntry 'build' 'desktop' $r) -and -not (Test-OverflowEntry 'split' 'desktop' $r)) 'an Overflow entry is never a first choice; a Split entry is no Overflow one'
$idle = @{ CpuPct = 10; MemFreeGb = 20.0 }
function State($name, $free = $true, $slots = 1, $load = $null, $notFree = '') {
    $s = [pscustomobject]@{ Name = $name; Free = $free; FreeSlots = $slots; Reachable = $true; Worktrees = @() }
    if ($load) { $s | Add-Member -NotePropertyName Load -NotePropertyValue $load }
    if ($notFree) { $s | Add-Member -NotePropertyName NotFree -NotePropertyValue $notFree }
    $s
}
$full = { param($name) State $name $true 0 }
$wait = { param($sec) { param($machines) @{ Machine = @($machines)[0]; Seconds = $sec } }.GetNewClosure() }
function Place($states, $est = $null, $why = $null, [string]$class = 'build', [string[]]$exclude = @()) {
    Get-Placement $class $states $r $exclude -why $why -splitWait $est
}

Assert-Equal (Place @((State 'builder'), (& $full 'mini'), (State 'desktop' $true 1 $idle)) (& $wait 9000)) 'builder' 'a worker with room takes the job: the controller does not'
$why = @{}
Assert-Equal (Place @((& $full 'builder'), (& $full 'mini'), (State 'desktop' $true 1 $idle)) (& $wait 90) $why) $null 'a worker free within 2 minutes: the job waits for it'
Assert-Match $why['desktop'] 'wait ~2 min <= 2' 'and says so'
$why = @{}
Assert-Equal (Place @((& $full 'builder'), (& $full 'mini'), (State 'desktop' $true 1 $idle)) (& $wait 600) $why) 'desktop' 'none within 2 minutes: the controller takes it'
Assert-Match $why['_split'] '^builder wait ~10 min > 2$' 'with the reason'
Assert-Equal (Place @((State 'builder' $false 0 $null 'busy flag (drain)'), (State 'mini' $false 0 $null 'unreachable: x'), (State 'desktop' $true 1 $idle)) $null ($why = @{})) 'desktop' 'workers that are not free are not waited for'
Assert-Equal $why['_split'] 'builder busy flag, mini unreachable' 'the reason names why'
Assert-Equal (Place @((& $full 'builder'), (& $full 'mini'), (State 'desktop' $true 1 @{ CpuPct = 80; MemFreeGb = 20.0 })) (& $wait 600) ($why = @{})) $null 'a busy controller takes nothing'
Assert-Match $why['desktop'] 'cpu 80 % \(limit 60\)' 'and says why'
Assert-Equal (Place @((& $full 'builder'), (& $full 'mini'), (State 'desktop' $true 1 @{ CpuPct = 5; MemFreeGb = 3.0 })) (& $wait 600) ($why = @{})) $null 'nor does one without the memory the class needs'
Assert-Match $why['desktop'] '3 GB free, needs 6' 'and says why'
Assert-Equal (Place @((& $full 'builder'), (& $full 'mini'), (State 'desktop')) (& $wait 600)) $null 'nor one whose load is unknown'
Assert-Equal (Place @((State 'builder'), (State 'mini'), (State 'desktop' $true 1 $idle)) $null $null 'build' @('builder', 'mini')) 'desktop' 'workers that dropped the job are not waited for'
Assert-Equal (Place @((State 'builder' $false 0), (State 'desktop' $true 1 $idle)) (& $wait 600) $null 'split') $null 'a Split entry still waits for a worker that is not free'
Assert-Equal (Place @((& $full 'builder'), (State 'desktop' $true 1 $idle)) (& $wait 600) $null 'split') $null 'and for one that is free within its hour'

# ---- in a whole round ----
function Ticket($id, $worktree) { [pscustomobject]@{ Id = $id; Time = [DateTime]::UtcNow.Ticks; Class = 'build'; Worktree = $worktree; Group = ''; Only = ''; Pinned = @(); Exclude = @(); Command = @('cargo', 'build'); Turn = 0 } }
$lease = [pscustomobject]@{ class = 'build'; command = 'cargo build'; admitted = [DateTime]::UtcNow.Ticks; worktree = 'other' }
$busy = State 'builder' $true 0; $busy | Add-Member -NotePropertyName Leases -NotePropertyValue @($lease)
$mini = State 'mini' $false 0 $null 'busy flag'
$res = Get-Assignments @((Ticket 'a' 'one'), (Ticket 'b' 'two')) @($busy, $mini, (State 'desktop' $true 1 @{ CpuPct = 10; MemFreeGb = 20.0 })) $r $null (Get-Date) @{ 'build|builder' = 900 }
Assert-Equal @($res.Assign.Values) @('desktop') 'one job at a time overflows to the controller'
$held = State 'builder' $true 1; $held.Worktrees = @('one'); $own = $lease.PSObject.Copy(); $own.worktree = 'one'
$held | Add-Member -NotePropertyName Leases -NotePropertyValue @($own)
$states = @($held, $mini, (State 'desktop' $true 1 @{ CpuPct = 10; MemFreeGb = 20.0 }))
Assert-Equal (Get-Assignments @((Ticket 'c' 'one')) $states $r $null (Get-Date) @{ 'build|builder' = 900 }).Assign['c'] 'desktop' 'the worker holds the worktree for a long run: the controller takes the job'
Assert-Equal (Get-Assignments @((Ticket 'c' 'one')) $states $r $null (Get-Date) @{ 'build|builder' = 30 }).Assign['c'] $null 'for a short one: the job waits'

# ---- the controller's load ----
$env:MQ_CONTROLLER_LOAD = '42,7.5'
$l = Get-ControllerLoad
Assert-True ($l.CpuPct -eq 42 -and $l.MemFreeGb -eq 7.5) 'MQ_CONTROLLER_LOAD replaces the reading'
Remove-Item Env:MQ_CONTROLLER_LOAD
$l = Get-ControllerLoad
Assert-True ($l.CpuPct -ge 0 -and $l.CpuPct -le 100 -and $l.MemFreeGb -gt 0) "the real reading has a CPU share and free memory ($($l.CpuPct) %, $($l.MemFreeGb) GB)"
$jobs = New-TestRoot; $file = Join-Path $jobs 'load.json'
Write-TestFile $file '{"CpuPct":7,"MemFreeGb":1234.5}'
$l = Get-ControllerLoad $jobs
Assert-True ($l.CpuPct -eq 7 -and $l.MemFreeGb -eq 1234.5) 'a fresh reading of another process on the jobs folder is used, so the waiting jobs see one and the same'
[IO.File]::SetLastWriteTimeUtc($file, [DateTime]::UtcNow.AddMinutes(-1))
$l = Get-ControllerLoad $jobs
Assert-True ($l.MemFreeGb -ne 1234.5 -and (Get-ControllerLoad $jobs).MemFreeGb -eq $l.MemFreeGb -and [IO.File]::ReadAllText($file) -notmatch '1234') "an old one is taken again and written for the others ($($l.MemFreeGb) GB)"

Complete-Tests
