# Simulated hours of the duty cycle of an exclusive class (docs/scheduler.md "The CPU an exclusive job needs"): the real probe cache, room, Update-ExclusiveDuty and Get-Assignments on a
# fake clock that moves 10 s a round, a machine that runs four 4-6 minute `stress` jobs at a time, and a `timing` job (an exclusive class) that is queued again 500 s after each run.
# The CPU the probe reads is the jobs' own plus a foreign load that each scenario defines. What it shows: the timing job is admitted as soon as the machine is empty and quiet (a tail of 40 to
# 600 s after the last build, a brief foreign load at the start, no foreign load at all), and under a foreign load that never ends the machine is held idle at most Free.ExclusiveQuietSeconds
# in every 40 minutes (the back-off lets the other jobs run for 30). A real Invoke-JobQueue at the end shows the wait is bounded by the max wait, with the reason.
#
# The second half (round 4) runs the cycle among the machine's other users: a second project's process on the same jobs folder (no exclusive class, or another back-off length), short jobs that
# want to jump the hold, two exclusive classes (one cycle for both), and a Split class under a load that never ends (the dispatcher takes it at the first back-off; a Fallback-only class stays).
#   powershell -NoProfile -File test\job-duty-sim.test.ps1
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
. (Join-Path $root 'lib\config.ps1')
. (Join-Path $root 'lib\machines.ps1')
. (Join-Path $root 'lib\job-lib.ps1')
. (Join-Path $root 'lib\job-queue.ps1')
. (Join-Path $root 'lib\job-needs.ps1')
function Check([string]$what, $cond) { Assert-True ($cond -eq $true) $what }
function CheckTry([string]$what, [scriptblock]$body) { try { Check $what (& $body) } catch { Assert-True $false "$what (threw: $($_.Exception.Message))" } }
$td = New-TestRoot
$SEC = [long]1e7
$h = @{ Transport = 'ssh'; Alias = 'b'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 4; MemGb = 32; Threads = 32 }
$K = Expand-RankingForMachines (Import-Ranking (Join-Path $PSScriptRoot 'fixtures\ranking.psd1')) @((New-MachineObject 'builder' $h (Test-MachineConfig 'builder' $h) $false))
$M = [pscustomobject]@{ Name = 'builder'; MaxJobs = 4; Slots = 4; KeepFreeGb = '6'; MemGb = '32'; Threads = '32'; CargoBuildJobs = ''; TestThreads = '16'; Transport = 'ssh'; Os = 'windows' }
# the jobs' own CPU at age a seconds: a burst that goes between 16 and 4 threads every 10 s, its 30-s mean 10
$burst = { param($j, $a) $n = $(if ((([int]($a / 10)) + $j.Seed) % 2 -eq 0) { 16.0 } else { 4.0 }); @{ Now = $n; Mean = 10.0 } }

# One simulation: $foreignAt = { param($x) -> the foreign CPU % at second $x } (it may read $SIMS: Run, LastClose); $requeue = seconds from a timing run's end to its next ticket;
# $clockStep = @{ At; Delta; Every? } moves the wall clock by Delta seconds at second At, and again every Every seconds when that is given (a clock that steps). Returns the numbers the checks read.
function Invoke-DutySim([scriptblock]$foreignAt, [int]$secs, [int]$requeue = 500, $clockStep = $null) {
    $SIMS = @{ T = [DateTime]::UtcNow.Ticks - 7200 * $SEC; Run = New-Object Collections.ArrayList; FAt = $foreignAt; N = 0; LastClose = -1000; Off = [long]0 }
    $T0s = $SIMS.T; $rng = New-Object Random 7
    $simdir = Join-Path $td ('sim' + [guid]::NewGuid().ToString('N').Substring(0, 8)); Initialize-JobsDir $simdir
    $simclk = { [DateTime]::new($SIMS.T, 'Utc') }
    $simprobe = { param($mm)
        $sNow = ($SIMS.T - $T0s - $SIMS.Off) / 1e7; $busy = 0.0; $lines = @()
        foreach ($jj in $SIMS.Run) {
            $age = ($SIMS.T - $jj.StartT) / 1e7; $u = & $burst $jj $age; if ($jj.Timing) { $u = @{ Now = 1.0; Mean = 1.0 } }; $busy += $u.Now
            $lines += [pscustomobject]@{ Id = $jj.RunId; MemMb = 1000; MemMax60Mb = 1000; PeakMb = 1000; Cores30 = $(if ($age -lt 5) { 0 } else { $u.Mean }); RunSec = $age } }
        $fg = [double](& $SIMS.FAt $sNow)
        $cpu = [int][Math]::Round([Math]::Min(100.0, $fg + 100.0 * $busy / 32.0))
        [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = "$(27 - $SIMS.Run.Count)"; CpuPct = "$cpu"; Runners = "$($SIMS.Run.Count)"; Heavy = ''; Runs = @($lines | Where-Object { $_.RunSec -ge 5 }); Cpus = '32'; MemTotalGb = '32' } }
    $timingPending = $true; $timingT = $SIMS.T - 10000 * $SEC; $timingNext = $null; $waitFrom = 0
    $adm = New-Object Collections.ArrayList; $lags = New-Object Collections.ArrayList; $emptyAt = $null; $backoffs = 0; $returns = 0; $wasBackoff = $false; $maxRemain = 0.0; $whys = @{}; $idle = New-Object Collections.ArrayList
    $nextStep = $(if ($clockStep) { [int]$clockStep.At } else { [int]::MaxValue })
    for ($t = 0; $t -le $secs; $t += 10) {
        if ($t -ge $nextStep) { $SIMS.Off += [long]($clockStep.Delta * $SEC); $nextStep = $(if ($clockStep.Every) { $nextStep + [int]$clockStep.Every } else { [int]::MaxValue }) }
        $SIMS.T = $T0s + [long]$t * $SEC + $SIMS.Off
        foreach ($jj in @($SIMS.Run)) {
            if ($t -ge $jj.End) {
                $rec = [ordered]@{}; foreach ($kk in $jj.Lease.Info.Keys) { $rec[$kk] = $jj.Lease.Info[$kk] }; $rec['closed'] = [long]($SIMS.T - 1 * $SEC)
                $b = (New-Object Text.UTF8Encoding $false).GetBytes(($rec | ConvertTo-Json -Compress)); $jj.Lease.Stream.SetLength(0); $jj.Lease.Stream.Position = 0; $jj.Lease.Stream.Write($b, 0, $b.Length); $jj.Lease.Stream.Flush(); $jj.Lease.Stream.Dispose()
                [void]$SIMS.Run.Remove($jj); if (-not $jj.Timing) { $SIMS.LastClose = $t }
                if ($jj.Timing) { if ($requeue -gt 0) { $timingNext = $t + $requeue } else { $timingPending = $true; $timingT = $SIMS.T - 10000 * $SEC } }
            }
        }
        if (-not $timingPending -and $null -ne $timingNext -and $t -ge $timingNext) { $timingPending = $true; $timingT = $SIMS.T - 10000 * $SEC; $timingNext = $null; $waitFrom = $t }
        $probe = Get-ProbeCached $simdir $M $K $simprobe $simclk
        $held = @(Get-HeldLeases $simdir 'builder')
        $closed = @(Read-LeaseRecords $simdir 'builder' | Where-Object { $_.PSObject.Properties['closed'] -and (($SIMS.T - [long]$_.closed) / 1e7) -lt 120 -and (($SIMS.T - [long]$_.closed) / 1e7) -ge -60 })
        $room = Get-MachineRoom $probe $held $M $K $closed
        $st = [pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 4 - $room.Jobs; Reachable = $true; Worktrees = @(); Machine = $M; Room = $room; Leases = @($held) }
        $tks = @()
        if ($timingPending) { $tks += [pscustomobject]@{ Id = 'timing'; Time = $timingT; Worktree = 'wt'; Class = 'timing'; Group = ''; Exclude = @(); Only = ''; Pinned = @() } }
        for ($q = 1; $q -le 4; $q++) { $tks += [pscustomobject]@{ Id = "s$($SIMS.N + $q)"; Time = $SIMS.T - 10 * $SEC + $q; Worktree = "w$($SIMS.N + $q)"; Class = 'stress'; Group = ''; Exclude = @(); Only = ''; Pinned = @() } }
        $script:DutyMonoTicks = $T0s + [long]$t * $SEC      # (the simulated Stopwatch: the real time that has passed, the clock steps excluded)
        Update-ExclusiveDuty $simdir @($st) $tks $K $SIMS.T
        $a = Get-Assignments $tks @($st) $K $null ([DateTime]::new($SIMS.T, 'Utc'))
        $duty = $room.ExclusiveDuty['timing']
        $on = [bool]($duty -and [long]$duty.Until -gt 0)
        if ($on -and -not $wasBackoff) { $backoffs++ }
        if ($wasBackoff -and -not $on) { $returns++ }      # (the hold came back)
        $wasBackoff = $on
        if ($on) { $maxRemain = [Math]::Max($maxRemain, ([long]$duty.Until - $SIMS.T) / 1e7) }
        if ($timingPending -and -not $a.Assign.ContainsKey('timing')) { $w = "$($a.Why['timing']['builder'])" -replace '\d+', 'N'; $whys[$w] = 1 + [int]$whys[$w] }
        $running = @($SIMS.Run | Where-Object { -not $_.Timing }).Count; $timingRuns = @($SIMS.Run | Where-Object { $_.Timing }).Count
        [void]$idle.Add($(if ($SIMS.Run.Count -eq 0) { 10 } else { 0 }))
        if ($timingPending -and $running -eq 0 -and $timingRuns -eq 0 -and $null -eq $emptyAt) { $emptyAt = $t }
        if ($running -gt 0) { $emptyAt = $null }
        foreach ($id in @($a.Assign.Keys)) {
            $tkt = $tks | Where-Object { $_.Id -eq $id } | Select-Object -First 1
            $need = Get-TicketNeed $tkt $M $K $room.Capacity
            $SIMS.N++
            $info = [ordered]@{ grant = (Get-NeedGrant $need); pid = $PID; start = (Get-ProcessStart $PID); ticket = $id; class = "$($tkt.Class)"; memGb = $need.MemGb; threads = $need.Threads; exclusive = [bool]$need.Exclusive; admitted = [long]($SIMS.T + 1 * $SEC); from = "$($need.From)"; runs = [int]$need.Runs; run = "run$($SIMS.N)" }
            $lease = Open-Lease $simdir 'builder' 8 $info
            if (-not $lease) { continue }
            $isT = ($id -eq 'timing')
            $dur = $(if ($isT) { 120 } else { 240 + $rng.Next(0, 121) })
            [void]$SIMS.Run.Add(@{ Lease = $lease; RunId = "run$($SIMS.N)"; StartT = [long]($SIMS.T + 1 * $SEC); End = $t + $dur; Timing = $isT; Seed = $SIMS.N })
            if ($isT) { [void]$adm.Add($t); [void]$lags.Add($(if ($null -ne $emptyAt) { $t - $emptyAt } else { 0 })); $timingPending = $false; $emptyAt = $null }
        }
    }
    foreach ($jj in @($SIMS.Run)) { try { $jj.Lease.Stream.Dispose() } catch { } }
    # the most the machine stood with no job at all inside any 2400 s (the duty cycle's bound: Free.ExclusiveQuietSeconds + a probe period)
    $win = 240; $maxIdle = 0; $cur = 0; $arr = $idle.ToArray()
    for ($i = 0; $i -lt $arr.Length; $i++) { $cur += $arr[$i]; if ($i -ge $win) { $cur -= $arr[$i - $win] }; if ($cur -gt $maxIdle) { $maxIdle = $cur } }
    [pscustomobject]@{ Adm = $adm.ToArray(); Lags = $lags.ToArray(); Backoffs = $backoffs; Returns = $returns; MaxRemain = $maxRemain; Whys = $whys; MaxIdle = $maxIdle; Rounds = $arr.Length }
}
# (a scriptblock made from text, not a closure: it reads the running simulation's $SIMS by dynamic scope, as the literals below do)
$tail = { param([int]$n) [scriptblock]::Create("param(`$x) if (`$SIMS.Run.Count -eq 0 -and (`$x - `$SIMS.LastClose) -lt $n) { 50 } else { 0 }") }
$report = { param($label, $r) Write-Host "  ${label}: admitted $($r.Adm.Count)x at [$($r.Adm -join ',')], lags [$($r.Lags -join ',')], back-offs $($r.Backoffs), max idle in 2400 s $($r.MaxIdle) s, why: $((($r.Whys.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '; '))" }

$swAll = [Diagnostics.Stopwatch]::StartNew()
$none = Invoke-DutySim { param($x) 0 } 3600; & $report 'no foreign load' $none
Check 'sim: no foreign load: the timing job is admitted every cycle (3 or more times in an hour), each time within one probe period of the machine being empty and quiet (the lag is at most 40 s), and the duty cycle never backs off' ($none.Adm.Count -ge 3 -and @($none.Lags | Where-Object { $_ -gt 40 }).Count -eq 0 -and $none.Backoffs -eq 0)
foreach ($tl in 40, 150, 200, 600) {
    $r = Invoke-DutySim (& $tail $tl) 3600; & $report "post-build tail $tl s" $r
    $need = $(if ($tl -ge 600) { 2 } else { 3 })
    Check "sim: a post-build tail of $tl s (50 % CPU after the last job of ours ends): the timing job is admitted every cycle ($need or more times in an hour), never backs off" ($r.Adm.Count -ge $need -and $r.Backoffs -eq 0)
}
$f35 = Invoke-DutySim { param($x) if ($x -lt 100) { 35 } elseif ($SIMS.Run.Count -eq 0 -and ($x - $SIMS.LastClose) -lt 150) { 50 } else { 0 } } 7200; & $report 'foreign 35 % for 100 s, then a 150 s tail' $f35
Check 'sim: a brief foreign load at the start (35 % for 100 s), then a 150 s tail after each build: the timing job is admitted every cycle (6 or more times in 7200 s; the settle rules before the duty cycle admitted it 0 times)' ($f35.Adm.Count -ge 6 -and $f35.Backoffs -eq 0)
$c40 = Invoke-DutySim { param($x) 40 } 6000; & $report 'constant foreign 40 %' $c40
Check 'sim: a constant foreign load of 40 %: the timing job is never admitted (it measures nothing there), the machine backs off (2 or more times in 6000 s: other jobs run for 30 minutes each) and stands with no job at most 700 s (10 minutes, a probe period and a round) in any 40 minutes' ($c40.Adm.Count -eq 0 -and $c40.Backoffs -ge 2 -and $c40.MaxIdle -le 700 -and $c40.MaxRemain -le 1860)
Check 'sim: ... and while it waits the reasons are the CPU (before the back-off) and the back-off text, nothing else' (@($c40.Whys.Keys | Where-Object { $_ -ne 'cpu N % (exclusive needs under N)' -and $_ -ne 'cpu N % on the empty machine for N min: other jobs run for N min, then it holds again' -and $_ -ne 'waits for the machine to empty' -and $_ -ne 'waits for a fresh probe' }).Count -eq 0 -and $c40.Whys.ContainsKey('cpu N % on the empty machine for N min: other jobs run for N min, then it holds again'))
$stepSim = Invoke-DutySim { param($x) 40 } 7000 500 @{ At = 3000; Delta = 86400 }; & $report 'constant 40 %, the clock steps forward a day at 3000 s' $stepSim
Check 'sim: a clock that steps a day FORWARD in the middle of a back-off: no back-off is longer than its length (1800 s + the clock slack), and the cycle goes on (2 or more back-offs); the quiet time counts afresh once per clock step, so the machine stands with no job at most 1300 s (twice the quiet time and a round) in any 40 minutes' ($stepSim.MaxRemain -le 1860 -and $stepSim.Backoffs -ge 2 -and $stepSim.MaxIdle -le 1300)
$backSim = Invoke-DutySim { param($x) 40 } 7000 500 @{ At = 3000; Delta = -3600 }; & $report 'constant 40 %, the clock steps back an hour at 3000 s' $backSim
Check 'sim: a clock that steps an hour BACK in the middle of a back-off: no back-off is longer than its length (1800 s + the clock slack) either, and the cycle goes on; at most 1300 s with no job in any 40 minutes (once per clock step)' ($backSim.MaxRemain -le 1860 -and $backSim.Backoffs -ge 2 -and $backSim.MaxIdle -le 1300)
# N4 (Q6e): a clock that keeps stepping back (300 s every 900 s: it still moves forward by two thirds of a second a second): a back-off cut to its length once is not cut again at every step, so it ends and the hold comes back.
$keepStep = Invoke-DutySim { param($x) 40 } 12000 500 @{ At = 900; Delta = -300; Every = 900 }; & $report 'constant 40 %, the clock steps back 300 s every 900 s' $keepStep
Check 'sim N4: a clock that steps back 300 s every 900 s does not keep the back-off renewed: 2 or more back-offs in 12000 s and the hold comes back at the end of each (2 or more times; no back-off is longer than its length), the machine stands with no job at most 1300 s in any 40 minutes' ($keepStep.Backoffs -ge 2 -and $keepStep.Returns -ge 2 -and $keepStep.MaxRemain -le 1860 -and $keepStep.MaxIdle -le 1300)
# Q7e: a clock that steps back 300 s every 600 s (more often than the quiet time, 10 minutes): a small step moves the empty time back instead of restarting it, so the quiet time completes and the back-off begins
# (before: every step restarted it, so no back-off ever began and the hold stood until the max wait).
$often = Invoke-DutySim { param($x) 40 } 7000 500 @{ At = 600; Delta = -300; Every = 600 }; & $report 'constant 40 %, the clock steps back 300 s every 600 s' $often
Check 'sim Q7e: a clock that steps back 300 s every 600 s (a step under the quiet time) still lets the quiet time complete: 1 or more back-offs in 7000 s, and the machine stands with no job at most 1300 s in any 40 minutes' ($often.Backoffs -ge 1 -and $often.MaxIdle -le 1300)
Write-Host "  (the simulations took $([int]$swAll.Elapsed.TotalSeconds) s)"

# ---- Q8e L1: clock steps measured by the process's own Stopwatch. Step-ExclusiveDuty alone (no files), rounds every 30 s of the simulated real time, the wall clock offset by $off(real seconds); the machine stays
# empty and loud (CPU 80). idle = the hold is on (no back-off) on the empty machine. Reports the worst idle in any 40 simulated minutes, the longest idle stretch and the longest back-off. ----
$swQ8 = [Diagnostics.Stopwatch]::StartNew()
$q8Pairs = @([pscustomobject]@{ Machine = 'builder'; Class = 'timing' }); $q8Rk = @{ Free = @{}; Jobs = @{}; Classes = @{}; Needs = @{} }; $q8M = [pscustomobject]@{ Name = 'builder'; Transport = 'ssh'; Os = 'windows' }
$q8R0 = [DateTime]::UtcNow.Ticks
function Get-Q8State([long]$now) { [pscustomobject]@{ Name = 'builder'; Machine = $q8M; Room = @{ Jobs = 0; Orphans = 0; Heavy = ''; CpuPct = 80.0; ExclusiveCpuIdle = 30; ProbeStart = $now; ClosedAfterProbe = 0 } } }
function Invoke-StepSim([scriptblock]$off, [double]$hours, $rec = $null) {
    $script:DutyClockLook = @{}
    if (-not $rec) { $rec = @{ Empty = @{}; Backoff = @{} } }
    $n = [int]($hours * 120); $idle = New-Object 'bool[]' $n; $runI = 0; $maxI = 0; $runB = 0; $maxB = 0
    for ($k = 0; $k -lt $n; $k++) {
        $rs = $k * 30; $now = $q8R0 + [long]$rs * $SEC + [long]((& $off $rs) * $SEC)
        $script:DutyMonoTicks = $q8R0 + [long]$rs * $SEC
        [void](Step-ExclusiveDuty $rec @(Get-Q8State $now) $q8Pairs $q8Rk $now)
        $on = Test-DutyBackoffOn $rec 'builder' $now $q8Rk
        $idle[$k] = -not $on
        if ($on) { $runB += 30; $runI = 0 } else { $runI += 30; $runB = 0 }
        if ($runI -gt $maxI) { $maxI = $runI }; if ($runB -gt $maxB) { $maxB = $runB }
    }
    $worst = 0; for ($k = 0; $k + 80 -le $n; $k++) { $c = 0; for ($j = $k; $j -lt $k + 80; $j++) { if ($idle[$j]) { $c += 30 } }; if ($c -gt $worst) { $worst = $c } }
    [pscustomobject]@{ Worst = $worst; MaxIdle = $maxI; MaxBackoff = $maxB }
}
$q8Say = { param($label, $r) Write-Host "  ${label}: idle worst/40min $($r.Worst) s, longest idle $($r.MaxIdle) s, longest back-off $($r.MaxBackoff) s" }
$qA = Invoke-StepSim { param($s) 0 } 6; & $q8Say 'A  no step (6 h)' $qA
Check 'sim Q8e A: no clock step: 600 s idle in 40 minutes, a back-off of 1800 s' ($qA.Worst -le 630 -and $qA.MaxBackoff -le 1800)
# B2: a back-off of 1800 s begun at 0, 600 s in (1200 s left) the clock steps back a day: 1200 s are left after the step (the clamp rule alone made it 1800: a renewal). The look at 600 s is the process's own.
$script:DutyClockLook = @{}; $script:DutyMonoTicks = $null      # (the real Stopwatch: no time passes between the two looks, so the clock's whole move is the step)
$recB = @{ Empty = @{}; Backoff = @{ builder = @{ Until = $q8R0 + 1800 * $SEC; Cpu = 80.0; Len = 1800.0; Orphan = $false; Clamped = [long]0 } } }
$tB0 = $q8R0 + 600 * $SEC; [void](Step-ExclusiveDuty $recB @(Get-Q8State $tB0) $q8Pairs $q8Rk $tB0)
$tB1 = $tB0 - 86400 * $SEC
[void](Step-ExclusiveDuty $recB @(Get-Q8State $tB1) $q8Pairs $q8Rk $tB1); $leftB1 = ((Get-DutyBackoffUntil $recB 'builder' $tB1 $q8Rk) - $tB1) / $SEC
Write-Host "  B2 a back-off of 1800 s, 600 s in the clock steps back a day: left after the step $([int]$leftB1) s (before the fix: 1800)"
Check 'sim Q8e B2: a back-off of 1800 s whose clock steps back a day 600 s into it has 1200 s left after the step (not 1800: a renewal)' ([Math]::Abs($leftB1 - 1200) -lt 2)
$qC = Invoke-StepSim { param($s) -3600 * [Math]::Floor($s / 1200) } 6; & $q8Say 'C  back 1 h every 20 min (6 h)' $qC
Check 'sim Q8e C: a clock that steps back an hour every 20 minutes: no back-off is longer than 2400 s (it was 21000 s: the back-off stayed on for 6 h), 630 s idle in 40 minutes at most' ($qC.MaxBackoff -le 2400 -and $qC.Worst -le 700)
$qC2 = Invoke-StepSim { param($s) -900 * [Math]::Floor($s / 1200) } 6; & $q8Say 'C2 back 15 min every 20 min (6 h)' $qC2
Check 'sim Q8e C2: a clock that steps back 15 minutes every 20 minutes: no back-off is longer than 2400 s (it was 5100 s), at most 700 s idle in 40 minutes (it was 1500 s)' ($qC2.MaxBackoff -le 2400 -and $qC2.Worst -le 700)
$qD = Invoke-StepSim { param($s) 3600 * ([Math]::Floor($s / 600) % 2) } 6; & $q8Say 'D  alternating +1 h / back every 10 min (6 h)' $qD
Check 'sim Q8e D: a clock that alternates +1 h and back every 10 minutes: the quiet time completes, so the hold is let go (it was never released in 6 h) and no more than 700 s idle in 40 minutes' ($qD.MaxIdle -lt 3600 -and $qD.Worst -le 700)
$qE = Invoke-StepSim { param($s) -300 * [Math]::Floor($s / 600) } 6; & $q8Say 'E  back 300 s every 600 s (6 h)' $qE
Check 'sim Q8e E: a clock that steps back 300 s every 600 s: at most 700 s idle in 40 minutes (it was 1170 s)' ($qE.Worst -le 700)
$qE2 = Invoke-StepSim { param($s) -500 * [Math]::Floor($s / 600) } 6; & $q8Say 'E2 back 500 s every 600 s (6 h)' $qE2
Check 'sim Q8e E2: a clock that steps back 500 s every 600 s: at most 700 s idle in 40 minutes (it was 1980 s)' ($qE2.Worst -le 700)
$qF2 = Invoke-StepSim { param($s) if ($s -ge 2700) { -500 } else { 0 } } 6; & $q8Say 'F2 one step back 500 s at 2700 s, just after the first back-off ended (6 h)' $qF2
Check 'sim Q8e F2: one step back of 500 s just after a back-off ended: 600 s idle in 40 minutes (the quiet time counts on from the end of the back-off; it was 900 s)' ($qF2.Worst -le 630)
Write-Host "  (the Q8e step simulations took $([int]$swQ8.Elapsed.TotalSeconds) s)"

# ---- Q9e P1: the time the probes of a round take is no clock step. A round reads the clock at its start, probes (a worker whose ssh stalls takes up to 2 x 60 s), then updates the duty cycle:
# the Stopwatch is read where the clock is (the start), so the probes' minutes are in neither. No clock step at all; every $every-th round is slow by $slowSecs; the machine is empty and loud (CPU 80). ----
function Invoke-LagSim([double]$slowSecs, [int]$every, [double]$hours = 6) {
    $script:DutyClockLook = @{}; $rec = @{ Empty = @{}; Backoff = @{}; Gen = @{} }
    $t = 0.0; $end = $hours * 3600; $k = 0; $buckets = New-Object 'System.Collections.Generic.List[int]'; $maxB = 0.0; $runB = 0.0; $shifts = 0
    while ($t -lt $end) {
        $d = $(if ($k % $every -eq 0) { $slowSecs } else { 0.5 })
        $now = $q8R0 + [long]($t * $SEC)
        $monoStart = $q8R0 + [long]($t * $SEC)
        $script:DutyMonoTicks = $q8R0 + [long](($t + $d) * $SEC)      # (the probes are done: the Stopwatch moved by their time)
        $steps = Get-DutyClockSteps @('builder') $now $monoStart
        $g0 = [long]$rec.Gen['builder']
        [void](Step-ExclusiveDuty $rec @(Get-Q8State $now) $q8Pairs $q8Rk $now @{} $steps)
        if ([long]$rec.Gen['builder'] -ne $g0) { $shifts++ }
        $on = Test-DutyBackoffOn $rec 'builder' $now $q8Rk
        $dur = $d + 5      # (the round, then 5 s to the next)
        for ($i = 0; $i -lt [int][Math]::Round($dur); $i++) { $buckets.Add($(if ($on) { 0 } else { 1 })) }
        if ($on) { $runB += $dur; if ($runB -gt $maxB) { $maxB = $runB } } else { $runB = 0 }
        $t += $dur; $k++
    }
    $a = $buckets.ToArray(); $worst = 0; $cur = 0
    for ($i = 0; $i -lt $a.Length; $i++) { $cur += $a[$i]; if ($i -ge 2400) { $cur -= $a[$i - 2400] }; if ($cur -gt $worst) { $worst = $cur } }
    $script:DutyMonoTicks = $null; $script:DutyClockLook = @{}
    [pscustomobject]@{ Worst = $worst; MaxBackoff = [int]$maxB; Shifts = $shifts }
}
$lagCtl = Invoke-LagSim 0.5 7; Write-Host "  P1 control, no slow round (6 h): idle worst/40min $($lagCtl.Worst) s, longest back-off $($lagCtl.MaxBackoff) s, shifts $($lagCtl.Shifts)"
$lag125 = Invoke-LagSim 125 7; Write-Host "  P1 one round in 7 takes 125 s (6 h): idle worst/40min $($lag125.Worst) s, longest back-off $($lag125.MaxBackoff) s, shifts $($lag125.Shifts)"
$lag90 = Invoke-LagSim 90 3; Write-Host "  P1 one round in 3 takes 90 s (6 h): idle worst/40min $($lag90.Worst) s, longest back-off $($lag90.MaxBackoff) s, shifts $($lag90.Shifts)"
Check 'sim Q9e P1: no clock step and every 7th round slowed 125 s by the probe of a stalled worker: no shift (no Gen), at most 700 s idle in any 40 minutes (it was 2400 s), no back-off longer than 1860 s (it was 7656 s)' ($lagCtl.Shifts -eq 0 -and $lag125.Shifts -eq 0 -and $lag125.Worst -le 700 -and $lag125.MaxBackoff -le 1860)
Check 'sim Q9e P1: every 3rd round slowed 90 s: the same' ($lag90.Shifts -eq 0 -and $lag90.Worst -le 700 -and $lag90.MaxBackoff -le 1860)

# ---- round 4: the cycle among other users of the machine (docs/scheduler.md "The CPU an exclusive job needs"): another project's process on the same jobs folder, short jobs that jump the hold,
# two exclusive classes, and a Split class under a load that never ends. The same fake clock and machine; several ticket kinds in one sim. ----
$K.Needs['timing2'] = @{ Exclusive = $true }; $K.Classes['timing2'] = @{} + $K.Classes['timing']
# $ex: @(@{ Id; Class; From }) exclusive tickets (pending from second From, never admitted under the loads used here, queued again 500 s after a run); $after: scriptblock run after Update-ExclusiveDuty each round
# (param $dir, $states, $tickets, $nowT: another project's process); $shortEvery: a `portable` ticket (15 s run) every that many seconds (0 = none); $desk: add the dispatcher state `desktop`.
function Invoke-MultiSim([scriptblock]$foreignAt, [int]$secs, $ex, [scriptblock]$after = $null, [int]$shortEvery = 0, [bool]$desk = $false) {
    $SIMS = @{ T = [DateTime]::UtcNow.Ticks - 20000 * $SEC; Run = New-Object Collections.ArrayList; FAt = $foreignAt; N = 0 }
    $T0s = $SIMS.T; $rng = New-Object Random 7
    $simdir = Join-Path $td ('msim' + [guid]::NewGuid().ToString('N').Substring(0, 8)); Initialize-JobsDir $simdir
    $simclk = { [DateTime]::new($SIMS.T, 'Utc') }
    $simprobe = { param($mm)
        $sNow = ($SIMS.T - $T0s) / 1e7; $busy = 0.0; $lines = @()
        foreach ($jj in $SIMS.Run) { $age = ($SIMS.T - $jj.StartT) / 1e7; $u = & $burst $jj $age; if ($jj.Short) { $u = @{ Now = 2.0; Mean = 2.0 } }; $busy += $u.Now
            $lines += [pscustomobject]@{ Id = $jj.RunId; MemMb = 1000; MemMax60Mb = 1000; PeakMb = 1000; Cores30 = $(if ($age -lt 5) { 0 } else { $u.Mean }); RunSec = $age } }
        $cpu = [int][Math]::Round([Math]::Min(100.0, [double](& $SIMS.FAt $sNow) + 100.0 * $busy / 32.0))
        [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = "$(27 - $SIMS.Run.Count)"; CpuPct = "$cpu"; Runners = "$($SIMS.Run.Count)"; Heavy = ''; Runs = @($lines | Where-Object { $_.RunSec -ge 5 }); Cpus = '32'; MemTotalGb = '32' } }
    $pend = @{}; foreach ($e in $ex) { $pend[$e.Id] = @{ Class = $e.Class; From = [int]$e.From; Time = $SIMS.T - 10000 * $SEC + $e.From * $SEC } }
    $nextShort = $(if ($shortEvery -gt 0) { $shortEvery } else { [int]::MaxValue }); $shortPending = $null
    $idle = New-Object Collections.ArrayList; $bo = @{}; $was = @{}; $adm = @{}; $jumps = 0; $deskAsg = 0; $firstDesk = -1; $firstBackoff = -1; $whyDesk = @{}
    for ($t = 0; $t -le $secs; $t += 10) {
        $SIMS.T = $T0s + [long]$t * $SEC
        foreach ($jj in @($SIMS.Run)) {
            if ($t -ge $jj.End) {
                $rec = [ordered]@{}; foreach ($kk in $jj.Lease.Info.Keys) { $rec[$kk] = $jj.Lease.Info[$kk] }; $rec['closed'] = [long]($SIMS.T - 1 * $SEC)
                $b = (New-Object Text.UTF8Encoding $false).GetBytes(($rec | ConvertTo-Json -Compress)); $jj.Lease.Stream.SetLength(0); $jj.Lease.Stream.Position = 0; $jj.Lease.Stream.Write($b, 0, $b.Length); $jj.Lease.Stream.Flush(); $jj.Lease.Stream.Dispose()
                [void]$SIMS.Run.Remove($jj)
            }
        }
        if ($t -ge $nextShort -and -not $shortPending) { $shortPending = @{ Id = "p$t"; Time = $SIMS.T }; $nextShort = $t + $shortEvery }
        $probe = Get-ProbeCached $simdir $M $K $simprobe $simclk
        $held = @(Get-HeldLeases $simdir 'builder')
        $closed = @(Read-LeaseRecords $simdir 'builder' | Where-Object { $_.PSObject.Properties['closed'] -and (($SIMS.T - [long]$_.closed) / 1e7) -lt 120 -and (($SIMS.T - [long]$_.closed) / 1e7) -ge -60 })
        $room = Get-MachineRoom $probe $held $M $K $closed
        $st = [pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 4 - $room.Jobs; Reachable = $true; Worktrees = @(); Machine = $M; Room = $room; Leases = @($held); Jumps = (Read-Jumps $simdir 'builder') }
        $states = @($st); if ($desk) { $states += [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @(); Leases = @() } }
        $tks = @()
        foreach ($id in @($pend.Keys | Sort-Object)) { if ($t -ge $pend[$id].From) { $tks += [pscustomobject]@{ Id = $id; Time = $pend[$id].Time; Worktree = "wt-$id"; Class = $pend[$id].Class; Group = ''; Exclude = @(); Only = ''; Pinned = @() } } }
        if ($shortPending) { $tks += [pscustomobject]@{ Id = $shortPending.Id; Time = $shortPending.Time; Worktree = 'wsh'; Class = 'portable'; Group = ''; Exclude = @(); Only = ''; Pinned = @() } }
        for ($q = 1; $q -le 4; $q++) { $tks += [pscustomobject]@{ Id = "s$($SIMS.N + $q)"; Time = $SIMS.T - 10 * $SEC + $q; Worktree = "w$($SIMS.N + $q)"; Class = 'stress'; Group = ''; Exclude = @(); Only = ''; Pinned = @() } }
        $script:DutyMonoTicks = $T0s + [long]$t * $SEC
        Update-ExclusiveDuty $simdir $states $tks $K $SIMS.T
        if ($after) { & $after $simdir $states $tks $SIMS.T }      # (the other project's process: the same jobs folder, the same machine, its own ranking)
        $a = Get-Assignments $tks $states $K $null ([DateTime]::new($SIMS.T, 'Utc'))
        foreach ($e in $ex) { $d = $room.ExclusiveDuty[$e.Class]; $on = [bool]($d -and [long]$d.Until -gt 0); if ($on -and -not $was[$e.Class]) { $bo[$e.Class] = 1 + [int]$bo[$e.Class]; if ($firstBackoff -lt 0) { $firstBackoff = $t } }; $was[$e.Class] = $on }
        if ($desk) { foreach ($e in $ex) { $w = $a.Why[$e.Id]; if ($w -and $w.ContainsKey('desktop')) { $k2 = "$($w['desktop'])" -replace '\d+', 'N'; $whyDesk[$k2] = 1 + [int]$whyDesk[$k2] } } }
        [void]$idle.Add($(if ($SIMS.Run.Count -eq 0) { 10 } else { 0 }))
        foreach ($id in @($a.Assign.Keys)) {
            $mn = $a.Assign[$id]
            if ($mn -eq 'desktop') { $deskAsg++; if ($firstDesk -lt 0) { $firstDesk = $t }; continue }
            $tkt = $tks | Where-Object { $_.Id -eq $id } | Select-Object -First 1
            $need = Get-TicketNeed $tkt $M $K $room.Capacity
            $SIMS.N++
            $info = [ordered]@{ grant = (Get-NeedGrant $need); pid = $PID; start = (Get-ProcessStart $PID); ticket = $id; class = "$($tkt.Class)"; memGb = $need.MemGb; threads = $need.Threads; exclusive = [bool]$need.Exclusive; admitted = [long]($SIMS.T + 1 * $SEC); from = "$($need.From)"; runs = [int]$need.Runs; run = "run$($SIMS.N)" }
            $lease = Open-Lease $simdir 'builder' 8 $info
            if (-not $lease) { continue }
            if ($a.Jumped.ContainsKey($id)) { $jp = $a.Jumped[$id]; Add-Jumps $simdir 'builder' "$($jp.Holder)" ([double]$jp.Seconds); $jumps++ }
            $isShort = ("$($tkt.Class)" -eq 'portable'); $isEx = $pend.ContainsKey($id)
            $dur = $(if ($isShort) { 15 } elseif ($isEx) { 120 } else { 240 + $rng.Next(0, 121) })
            [void]$SIMS.Run.Add(@{ Lease = $lease; RunId = "run$($SIMS.N)"; StartT = [long]($SIMS.T + 1 * $SEC); End = $t + $dur; Short = $isShort; Seed = $SIMS.N })
            if ($isShort) { $shortPending = $null }
            if ($isEx) { $adm[$id] = 1 + [int]$adm[$id]; $pend[$id].From = $t + $dur + 500; $pend[$id].Time = $SIMS.T + ($dur + 500 - 10000) * $SEC }
        }
    }
    foreach ($jj in @($SIMS.Run)) { try { $jj.Lease.Stream.Dispose() } catch { } }
    $win = 240; $maxIdle = 0; $cur = 0; $arr = $idle.ToArray()
    for ($i = 0; $i -lt $arr.Length; $i++) { $cur += $arr[$i]; if ($i -ge $win) { $cur -= $arr[$i - $win] }; if ($cur -gt $maxIdle) { $maxIdle = $cur } }
    [pscustomobject]@{ Backoffs = $bo; Adm = $adm; Jumps = $jumps; MaxIdle = $maxIdle; Secs = $secs; DeskAsg = $deskAsg; FirstDesk = $firstDesk; FirstBackoff = $firstBackoff; WhyDesk = $whyDesk }
}
$say = { param($label, $r) Write-Host "  ${label}: back-offs $((($r.Backoffs.GetEnumerator() | Sort-Object Key | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ')), admitted $((($r.Adm.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ')), jumps $($r.Jumps), max idle in 2400 s $($r.MaxIdle) s$(if ($r.DeskAsg -or $r.WhyDesk.Count) { ", desktop assigned $($r.DeskAsg)x (first at $($r.FirstDesk) s, first back-off at $($r.FirstBackoff) s), why: $((($r.WhyDesk.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 3 | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '; '))" })" }
$one = @(@{ Id = 'timing'; Class = 'timing'; From = 0 })
$swR4 = [Diagnostics.Stopwatch]::StartNew()
# H1: another project's waiting process on the same jobs folder runs the same Update-ExclusiveDuty every round: it has no exclusive class (or has one with another back-off length); it must not erase the empty time
$K2 = @{} + $K; $K2.Needs = @{} + $K.Needs; foreach ($nm in 'timing', 'timing2', 'gate', 'window') { [void]$K2.Needs.Remove($nm) }
# (the other process has its own states and rooms: a copy, so what it puts on its rooms is not this process's)
$ownStates = { param($sts) @($sts | ForEach-Object { $c = $_.PSObject.Copy(); if ($c.Room) { $c.Room = @{} + $c.Room }; $c }) }
$other2 = { param($sd, $sts, $tk, $nt) Update-ExclusiveDuty $sd (& $ownStates $sts) $tk $K2 $nt }
$K3 = @{} + $K; $K3.Free = @{} + $K.Free; $K3.Free.ExclusiveBackoffSeconds = 600
$other3 = { param($sd, $sts, $tk, $nt) Update-ExclusiveDuty $sd (& $ownStates $sts) $tk $K3 $nt }
$tp1 = Invoke-MultiSim { param($x) 40 } 4800 $one $other2; & $say 'H1 constant 40 %, a second project with no exclusive class waits too' $tp1
Check 'sim H1: another project''s process with no exclusive class on the same jobs folder does not restart the quiet window every round: 2 or more back-offs in 4800 s, the machine stands with no job at most 700 s in any 40 minutes (it was 6010 of 6000 s)' ($tp1.Backoffs['timing'] -ge 2 -and $tp1.MaxIdle -le 700)
$tp2 = Invoke-MultiSim { param($x) 40 } 4800 $one $other3; & $say 'H1 constant 40 %, the second project has ExclusiveBackoffSeconds 600' $tp2
Check 'sim H1: a second project whose ranking has another back-off length (600 s) does not cut this one''s 1800 s back-off short (the record carries its length): 2 or more back-offs, at most 700 s idle in 40 minutes' ($tp2.Backoffs['timing'] -ge 2 -and $tp2.MaxIdle -le 700)
# H2: a short job jumps a held exclusive job only while the machine drains, never into its quiet window
$j1 = Invoke-MultiSim { param($x) 40 } 5400 $one $null 550; & $say 'H2 constant 40 %, a 15-s short job every 550 s' $j1
$j2 = Invoke-MultiSim { param($x) 40 } 4800 $one $null 300; & $say 'H2 constant 40 %, a 15-s short job every 300 s' $j2
Check 'sim H2: short jobs (one every 550 s, one every 300 s) do not restart the quiet window: 2 or more back-offs in 4800 to 5400 s, at most 700 s idle in any 40 minutes (13 jumps, 0 back-offs, 7080 of 7200 s idle before)' ($j1.Backoffs['timing'] -ge 2 -and $j1.MaxIdle -le 700 -and $j2.Backoffs['timing'] -ge 2 -and $j2.MaxIdle -le 700)
# M2: two exclusive classes share one cycle on the machine
$c1 = Invoke-MultiSim { param($x) 40 } 4800 @(@{ Id = 'timing'; Class = 'timing'; From = 0 }, @{ Id = 'timing2'; Class = 'timing2'; From = 0 }); & $say 'M2 constant 40 %, two classes from 0' $c1
$c2 = Invoke-MultiSim { param($x) 40 } 6000 @(@{ Id = 'timing'; Class = 'timing'; From = 0 }, @{ Id = 'timing2'; Class = 'timing2'; From = 1500 }); & $say 'M2 constant 40 %, the second class from 1500 s (inside the first back-off)' $c2
Check 'sim M2: two exclusive classes (together, and the second one queued inside the first one''s back-off) keep one cycle: 2 or more back-offs, at most 700 s idle in any 40 minutes (1270 s staggered before)' ($c1.Backoffs['timing'] -ge 2 -and $c1.MaxIdle -le 700 -and $c2.Backoffs['timing'] -ge 2 -and $c2.MaxIdle -le 700)
# H3: a Split class (the dispatcher takes it when the wait for the machine is over SplitWaitMinutes): under a load that never ends the dispatcher is assigned within the first back-off (the wait is infinite, not 30 minutes);
# a class with a Fallback entry only (timing) stays on the machine
$sp = Invoke-MultiSim { param($x) 40 } 3600 @(@{ Id = 'gate'; Class = 'gate'; From = 0 }) $null 0 $true; & $say 'H3 constant 40 %, a Split class (gate)' $sp
Check 'sim H3: a Split exclusive class under a foreign load that never ends reaches the dispatcher at the first back-off (assigned within 60 s of it; before: never in 3 hours)' ($sp.FirstBackoff -ge 0 -and $sp.FirstDesk -ge 0 -and $sp.FirstDesk -le $sp.FirstBackoff + 60 -and $sp.FirstDesk -le 1500)
$fb = Invoke-MultiSim { param($x) 40 } 4800 $one $null 0 $true; & $say 'H3 constant 40 %, a Fallback-only class (timing) with the dispatcher present' $fb
Check 'sim H3: a class whose dispatcher entry is only a Fallback never goes there while its machine is reachable (it waits, the machine backs off and holds again), 2 or more back-offs' ($fb.DeskAsg -eq 0 -and $fb.Backoffs['timing'] -ge 2 -and $fb.MaxIdle -le 700)
Write-Host "  (the round-4 simulations took $([int]$swR4.Elapsed.TotalSeconds) s)"

# ---- round 5 (Q5e): slow rounds, a run no lease explains, a project whose ranking has no such class, the job's own tail, a damaged duty file. The same fake clock and machine, one or more queue processes. ----
# $procs: @(@{ Rk = <ranking>; Runs = { param($t) $true when the process runs a round at second $t }; Admits = { param($ticket) $true for the tickets it admits }) }: the processes of the jobs folder, each with its own ranking;
# $ex: @(@{ Id; Class; From }) the exclusive tickets (they carry their hold, as New-Ticket writes it); $o: @{ Stress (four `stress` jobs always waiting); ExDur; Requeue; Orphan (a run no lease explains stays on
# the machine, 2 cores); Hook = { param($t, $dir, $SIMS) } run at the start of each second }. The foreign CPU is $foreignAt, which may read $SIMS.ExClose (when the last exclusive run closed).
function Invoke-R5Sim([scriptblock]$foreignAt, [int]$secs, $ex, $procs, $o = @{}) {
    $SIMS = @{ T = [DateTime]::UtcNow.Ticks - 20000 * $SEC; Run = New-Object Collections.ArrayList; FAt = $foreignAt; N = 0; ExClose = -1 }
    $T0s = $SIMS.T; $rng = New-Object Random 7
    $simdir = Join-Path $td ('r5sim' + [guid]::NewGuid().ToString('N').Substring(0, 8)); Initialize-JobsDir $simdir
    $simclk = { [DateTime]::new($SIMS.T, 'Utc') }
    $simprobe = { param($mm)
        $sNow = ($SIMS.T - $T0s) / 1e7; $busy = 0.0; $lines = @()
        foreach ($jj in $SIMS.Run) { $age = ($SIMS.T - $jj.StartT) / 1e7; $u = & $burst $jj $age; if ($jj.Ex) { $u = @{ Now = 1.0; Mean = 1.0 } }; $busy += $u.Now
            $lines += [pscustomobject]@{ Id = $jj.RunId; MemMb = 1000; MemMax60Mb = 1000; PeakMb = 1000; Cores30 = $(if ($age -lt 5) { 0 } else { $u.Mean }); RunSec = $age } }
        $nr = $SIMS.Run.Count
        if ($o.Orphan) { $nr++; $lines += [pscustomobject]@{ Id = 'orphan-run'; MemMb = 1000; MemMax60Mb = 1000; PeakMb = 1000; Cores30 = 2.0; RunSec = 99999 }; $busy += 2.0 }
        $cpu = [int][Math]::Round([Math]::Min(100.0, [double](& $SIMS.FAt $sNow) + 100.0 * $busy / 32.0))
        [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = "$(27 - $nr)"; CpuPct = "$cpu"; Runners = "$nr"; Heavy = ''; Runs = @($lines | Where-Object { $_.RunSec -ge 5 }); Cpus = '32'; MemTotalGb = '32' } }
    $pend = @{}; foreach ($e in $ex) { $pend[$e.Id] = @{ Class = $e.Class; From = [int]$e.From; Time = $SIMS.T - 10000 * $SEC + $e.From * $SEC } }
    $boStarts = New-Object Collections.ArrayList; $was = $false; $exAdm = New-Object Collections.ArrayList; $stressAdm = 0; $idle = New-Object Collections.ArrayList
    $exDur = $(if ($o.ExDur) { [int]$o.ExDur } else { 120 }); $requeue = $(if ($null -ne $o.Requeue) { [int]$o.Requeue } else { 500 })
    for ($t = 0; $t -le $secs; $t += 10) {
        $SIMS.T = $T0s + [long]$t * $SEC
        foreach ($jj in @($SIMS.Run)) {
            if ($t -ge $jj.End) {
                $rec = [ordered]@{}; foreach ($kk in $jj.Lease.Info.Keys) { $rec[$kk] = $jj.Lease.Info[$kk] }; $rec['closed'] = [long]($SIMS.T - 1 * $SEC)
                $b = (New-Object Text.UTF8Encoding $false).GetBytes(($rec | ConvertTo-Json -Compress)); $jj.Lease.Stream.SetLength(0); $jj.Lease.Stream.Position = 0; $jj.Lease.Stream.Write($b, 0, $b.Length); $jj.Lease.Stream.Flush(); $jj.Lease.Stream.Dispose()
                [void]$SIMS.Run.Remove($jj); if ($jj.Ex) { $SIMS.ExClose = $t }
            }
        }
        if ($o.Hook) { & $o.Hook $t $simdir $SIMS }
        $tks = @()
        foreach ($id in @($pend.Keys | Sort-Object)) { if ($t -ge $pend[$id].From) { $tks += [pscustomobject]@{ Id = $id; Time = $pend[$id].Time; Worktree = "wt-$id"; Class = $pend[$id].Class; Group = ''; Exclude = @(); Only = ''; Pinned = @() }; if (Test-ExclusiveClass $pend[$id].Class $K) { $tks[-1] | Add-Member -NotePropertyName Exclusive -NotePropertyValue $true; $tks[-1] | Add-Member -NotePropertyName FirstChoice -NotePropertyValue 'builder' } } }
        if ($o.Stress) { for ($q = 1; $q -le 4; $q++) { $tks += [pscustomobject]@{ Id = "s$($SIMS.N + $q)"; Time = $SIMS.T - 10 * $SEC + $q; Worktree = "w$($SIMS.N + $q)"; Class = 'stress'; Group = ''; Exclude = @(); Only = ''; Pinned = @() } } }
        foreach ($pr in $procs) {
            if (-not (& $pr.Runs $t)) { continue }
            $rk = $pr.Rk
            $probe = Get-ProbeCached $simdir $M $rk $simprobe $simclk
            $held = @(Get-HeldLeases $simdir 'builder')
            $closed = @(Read-LeaseRecords $simdir 'builder' | Where-Object { $_.PSObject.Properties['closed'] -and (($SIMS.T - [long]$_.closed) / 1e7) -lt 120 -and (($SIMS.T - [long]$_.closed) / 1e7) -ge -60 })
            $room = Get-MachineRoom $probe $held $M $rk $closed
            $st = [pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 4 - $room.Jobs; Reachable = $true; Worktrees = @(); Machine = $M; Room = $room; Leases = @($held); Jumps = (Read-Jumps $simdir 'builder') }
            $script:DutyMonoTicks = $T0s + [long]$t * $SEC
            Update-ExclusiveDuty $simdir @($st) $tks $rk $SIMS.T
            $a = Get-Assignments $tks @($st) $rk $null ([DateTime]::new($SIMS.T, 'Utc'))
            foreach ($id in @($a.Assign.Keys)) {
                $tkt = $tks | Where-Object { $_.Id -eq $id } | Select-Object -First 1
                if (-not $tkt -or -not (& $pr.Admits $tkt)) { continue }
                $need = Get-TicketNeed $tkt $M $rk $room.Capacity
                $SIMS.N++
                $info = [ordered]@{ grant = (Get-NeedGrant $need); pid = $PID; start = (Get-ProcessStart $PID); ticket = $id; class = "$($tkt.Class)"; memGb = $need.MemGb; threads = $need.Threads; exclusive = [bool]$need.Exclusive; admitted = [long]($SIMS.T + 1 * $SEC); from = "$($need.From)"; runs = [int]$need.Runs; run = "run$($SIMS.N)" }
                $lease = Open-Lease $simdir 'builder' 8 $info
                if (-not $lease) { continue }
                $isEx = $pend.ContainsKey($id)
                if ($need.Exclusive) { Remove-ExclusiveEmptyTime $simdir 'builder' }      # (what Invoke-Admission does after the lease is written)
                $dur = $(if ($isEx) { $exDur } else { 240 + $rng.Next(0, 121) })
                [void]$SIMS.Run.Add(@{ Lease = $lease; RunId = "run$($SIMS.N)"; StartT = [long]($SIMS.T + 1 * $SEC); End = $t + $dur; Ex = $isEx; Seed = $SIMS.N })
                if ($isEx) { [void]$exAdm.Add($t); $pend[$id].From = $t + $dur + $requeue; $pend[$id].Time = $SIMS.T + ($dur + $requeue - 10000) * $SEC } else { $stressAdm++ }
            }
        }
        $on = Test-DutyBackoffOn (Read-ExclusiveDuty $simdir) 'builder' $SIMS.T $K
        if ($on -and -not $was) { [void]$boStarts.Add($t) }; $was = $on
        [void]$idle.Add($(if ($SIMS.Run.Count -eq 0) { 10 } else { 0 }))
    }
    foreach ($jj in @($SIMS.Run)) { try { $jj.Lease.Stream.Dispose() } catch { } }
    $win = 240; $maxIdle = 0; $cur = 0; $arr = $idle.ToArray()
    for ($i = 0; $i -lt $arr.Length; $i++) { $cur += $arr[$i]; if ($i -ge $win) { $cur -= $arr[$i - $win] }; if ($cur -gt $maxIdle) { $maxIdle = $cur } }
    [pscustomobject]@{ BoStarts = $boStarts.ToArray(); ExAdm = $exAdm.ToArray(); StressAdm = $stressAdm; MaxIdle = $maxIdle; Secs = $secs }
}
$say5 = { param($label, $r) Write-Host "  ${label}: back-offs at [$($r.BoStarts -join ',')], exclusive admitted $($r.ExAdm.Count)x at [$($r.ExAdm -join ',')], other jobs admitted $($r.StressAdm)x, max idle in 2400 s $($r.MaxIdle) s" }
$swR5 = [Diagnostics.Stopwatch]::StartNew()
$allT = { param($t) $true }; $mine = { param($tk) $true }; $f40 = { param($x) 40 }
# F1: the only process with the waiting class runs a round only in the first 30 s of every 155 s (the rest is one round blocked in a 2 x 60 s stalled probe of another wanted machine): its empty time is "not
# seen for 2 minutes" at every round, and was counted afresh each time, so the back-off never came (0 in 6000 s, the hold kept the machine up to the 6 h max wait and a Split class never opened)
$slow = Invoke-R5Sim $f40 6000 $one @(@{ Rk = $K; Runs = { param($t) ($t % 155) -lt 30 }; Admits = $mine }) @{ Stress = $false }; & $say5 'F1 constant 40 %, rounds stall 125 s of every 155 s' $slow
Check 'sim F1: rounds that stall 125 s of every 155 s (a slow probe of another machine) still give 2 or more back-offs in 6000 s (the empty time is not counted afresh while no lease was admitted; it was 0)' ($slow.BoStarts.Count -ge 2 -and $slow.ExAdm.Count -eq 0)
# F2: a run no lease explains stays on the machine (2 cores): it was counted as a job, so the machine was never empty (no quiet time, no back-off, 0 other jobs admitted in 6000 s)
$orph = Invoke-R5Sim { param($x) 0 } 4000 $one @(@{ Rk = $K; Runs = $allT; Admits = $mine }) @{ Stress = $true; Orphan = $true }; & $say5 'F2 no foreign load, a run no lease explains stays on the machine' $orph
Check 'sim F2: a run no lease explains does not hold the cycle: 2 or more back-offs in 4000 s, the other jobs run (they were never admitted), the exclusive job never starts beside the orphan, and the machine stands with no job of ours at most 700 s in 40 minutes' ($orph.BoStarts.Count -ge 2 -and $orph.StressAdm -ge 4 -and $orph.ExAdm.Count -eq 0 -and $orph.MaxIdle -le 700)
# F3: project A (the exclusive class) and project B (stress jobs; its ranking has no such class); no foreign load at all
$KB = @{} + $K; $KB.Needs = @{} + $K.Needs; $KB.Classes = @{} + $K.Classes; [void]$KB.Needs.Remove('timing'); [void]$KB.Classes.Remove('timing')
$onlyEx = { param($tk) "$($tk.Class)" -eq 'timing' }; $onlyOther = { param($tk) "$($tk.Class)" -ne 'timing' }
$crossSame = Invoke-R5Sim { param($x) 0 } 3600 $one @(@{ Rk = $K; Runs = $allT; Admits = $onlyEx }, @{ Rk = $K; Runs = $allT; Admits = $onlyOther }) @{ Stress = $true }; & $say5 'F3 control: B has the same ranking as A' $crossSame
$crossOther = Invoke-R5Sim { param($x) 0 } 3600 $one @(@{ Rk = $K; Runs = $allT; Admits = $onlyEx }, @{ Rk = $KB; Runs = $allT; Admits = $onlyOther }) @{ Stress = $true }; & $say5 'F3 B has a ranking with no timing class' $crossOther
Check 'sim F3: another project whose ranking has no such class keeps the machine free for the exclusive ticket as one with the same ranking does: the exclusive job is admitted as often (3 or more times in an hour, the counts differ by at most 1; it was 2 against 8 in 6000 s)' ($crossSame.ExAdm.Count -ge 3 -and [Math]::Abs($crossOther.ExAdm.Count - $crossSame.ExAdm.Count) -le 1 -and $crossOther.StressAdm -ge 4)
# N1 (Q6e): the process that queued the exclusive ticket (A) stays alive but runs no rounds after its first 20 s (a blocked console, a suspended process): nobody stepped the duty cycle for the machine the
# ticket holds, so no back-off ever began and the machine stood idle (0 back-offs, 0 other jobs, 6010 of 6000 s). A process that holds the machine for the carried ticket steps the cycle too.
$stuck = Invoke-R5Sim $f40 6000 $one @(@{ Rk = $K; Runs = { param($t) $t -lt 20 }; Admits = $onlyEx }, @{ Rk = $KB; Runs = $allT; Admits = $onlyOther }) @{ Stress = $true }; & $say5 'N1 constant 40 %, the process that queued the exclusive ticket runs rounds only in its first 20 s' $stuck
Check 'sim N1: the exclusive ticket''s own process is stuck after 20 s and another project''s process (a ranking without the class) holds the machine for it: 2 or more back-offs in 6000 s, the other jobs run, and the machine stands with no job at most 700 s in any 40 minutes (0 back-offs and 6010 of 6000 s idle before)' ($stuck.BoStarts.Count -ge 2 -and $stuck.StressAdm -ge 4 -and $stuck.ExAdm.Count -eq 0 -and $stuck.MaxIdle -le 700)
# N3 (Q6e): a need for the whole machine that is no exclusive class (here 26 GB on a 32 GB machine keeping 6: cut to its room) beside a run no lease explains: it waited "for the machine to empty" for ever and kept its hold (no duty cycle to release it):
# 0 other jobs in 6000 s. Without an orphan it is admitted every cycle.
$KW = @{} + $K; $KW.Needs = @{} + $K.Needs; $KW.Classes = @{} + $K.Classes; $KW.Needs['big'] = @{ MemGb = 26 }; $KW.Classes['big'] = @{ builder = @{ Run = 300; Sync = 3 } }
Check 'sim N3: the whole-machine class (26 GB on the 32 GB builder keeping 6: not refused, cut to the room 25) is capable and whole' ((Get-MemoryRefusal 'big' $M $KW (Get-MachineCapacity $null $M $KW)) -eq '' -and (Get-JobNeed 'big' $M $KW (Get-MachineCapacity $null $M $KW)).Whole)
$big = @(@{ Id = 'big1'; Class = 'big'; From = 0 })
$wholeCtl = Invoke-R5Sim { param($x) 0 } 6000 $big @(@{ Rk = $KW; Runs = $allT; Admits = $mine }) @{ Stress = $true }; & $say5 'N3 control: a whole-machine need, no orphan' $wholeCtl
$wholeOrph = Invoke-R5Sim { param($x) 0 } 6000 $big @(@{ Rk = $KW; Runs = $allT; Admits = $mine }) @{ Stress = $true; Orphan = $true }; & $say5 'N3 a whole-machine need, one run no lease explains stays' $wholeOrph
Check 'sim N3: a whole-machine need (no exclusive class) is admitted every cycle on a machine with no orphan (3 or more times in 6000 s), and beside an orphan it keeps no hold: the other jobs run (4 or more; it was 0), the need is not admitted beside the orphan, and the machine stands with no job at most 700 s in any 40 minutes (6010 of 6000 s idle before)' ($wholeCtl.ExAdm.Count -ge 3 -and $wholeOrph.StressAdm -ge 4 -and $wholeOrph.ExAdm.Count -eq 0 -and $wholeOrph.MaxIdle -le 700)
# L1: the exclusive job (60 s, queued again at once) has a loud tail of 40 s after each run (its own CPU), quiet otherwise after the first 560 s: the old empty time survived a run under 2 minutes and the first probe after it
# read the tail as foreign: a back-off at 630 s
$fx = { param($x) if ($x -lt 560) { 40 } elseif ($SIMS.ExClose -lt 0) { 0 } elseif ($x -lt $SIMS.ExClose + 40) { 40 } else { 0 } }
$own = Invoke-R5Sim $fx 1500 $one @(@{ Rk = $K; Runs = $allT; Admits = $mine }) @{ Stress = $false; ExDur = 60; Requeue = 0 }; & $say5 'L1 the exclusive job''s own 40-s tail after each run' $own
Check 'sim L1: the loud tail of the exclusive job''s own run is no reason for a back-off (the admission ends the empty time): no back-off, the job is admitted again after its tail (2 or more times in 1500 s)' ($own.BoStarts.Count -eq 0 -and $own.ExAdm.Count -ge 2)
# L2: a damaged duty file (torn at 500 s) or one dated a day ahead (a clock that stepped back) costs one quiet time, once; the clock steps above cost the same (a step forward or back restarts the quiet time once)
$corrupt = { param($t, $dir, $S) if ($t -eq 500) { [IO.File]::WriteAllText((Join-Path $dir 'exclusive-duty.json'), '{"Empty":{"builder":{"Since":"12') } }
$bad = Invoke-R5Sim $f40 4500 $one @(@{ Rk = $K; Runs = $allT; Admits = $mine }) @{ Stress = $true; Hook = $corrupt }; & $say5 'L2 constant 40 %, the duty file is torn at 500 s' $bad
Check 'sim L2: a duty file that is torn at 500 s restarts the quiet time once ("once per clock step or damaged file": the first back-off by 500 + 600 s + one round), the cycle goes on (2 or more back-offs), and the machine stands with no job at most 1300 s (twice the quiet time and a round) in any 40 minutes' ($bad.BoStarts.Count -ge 2 -and $bad.BoStarts[0] -le 1160 -and $bad.MaxIdle -le 1300)
$future = { param($t, $dir, $S) if ($t -eq 500) { $f = "$($S.T + 86400 * $SEC)"; [IO.File]::WriteAllText((Join-Path $dir 'exclusive-duty.json'), "{`"Empty`":{`"builder`":{`"Since`":`"$f`",`"Seen`":`"$f`"}},`"Backoff`":{`"builder`":{`"Until`":`"$f`",`"Cpu`":`"40`",`"Len`":`"1800`"}}}") } }
$fut = Invoke-R5Sim $f40 4500 $one @(@{ Rk = $K; Runs = $allT; Admits = $mine }) @{ Stress = $true; Hook = $future }; & $say5 'L2 constant 40 %, a duty file dated a day ahead at 500 s' $fut
Check 'sim L2: a duty file whose stamps and back-off are a day ahead (a clock that stepped back) is cut to its length, not dropped: the cycle goes on (2 or more back-offs), at most 1300 s with no job in any 40 minutes' ($fut.BoStarts.Count -ge 2 -and $fut.MaxIdle -le 1300)
Write-Host "  (the round-5 simulations took $([int]$swR5.Elapsed.TotalSeconds) s)"

# ---- the real loop: a foreign load that never ends: the wait ends at the max wait with the reason (exit 3), after the back-off began ----
CheckTry 'loop: Invoke-JobQueue with a CPU that stays at 40 % (quiet time 30 s, back-off 60 s, max wait 36 s): exit 3, "waited ... without a turn", and the machine''s reason is the back-off text (the wait was bounded, with its cause)' {
    $jd = Join-Path $td 'loop-jobs'; Initialize-JobsDir $jd
    $rk = @{} + $K; $rk.Free = @{} + $K.Free; $rk.Free.ProbeSeconds = 1; $rk.Free.ExclusiveQuietSeconds = 30; $rk.Free.ExclusiveBackoffSeconds = 60
    $fm = [pscustomobject]@{ Name = 'builder'; MaxJobs = 4; Slots = 4; KeepFreeGb = '6'; MemGb = '32'; Threads = '32'; Transport = 'fake'; Os = 'windows' }
    $probeFn = { param($m) [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = '28'; CpuPct = '40'; Runners = '0'; Heavy = ''; Runs = @(); Cpus = '32'; MemTotalGb = '32' } }
    $said = New-Object Collections.ArrayList
    $ctx = @{ Dir = $jd; Worktree = 'wt'; Class = 'timing'; Command = @('x'); Machines = @($fm); Ranking = $rk; Toolchain = 'R'; MaxWaitSeconds = 36; Now = { Get-Date }
        Probe = { param($m) Get-ProbeCached $jd $m $rk $probeFn }; Attempt = { param($m) @{ Code = 0; Abandoned = $false } }
        Say = { param($t) [void]$said.Add("$t") }; PollMs = 200; Group = ''; Only = ''; IdleMs = 600000; Journal = $false; Pinned = @(); Project = 'app' }
    $code = @(Invoke-JobQueue $ctx | Where-Object { $_ -is [int] })[-1]
    $give = @($said | Where-Object { $_ -like 'job: waited * s without a turn (limit 36 s)*giving up (infrastructure, exit 3)' })
    $code -eq 3 -and $give.Count -eq 1 -and $give[0] -match 'builder: cpu 40 % on the empty machine for 1 min: other jobs run for 1 min, then it holds again' -and @(Get-Tickets $jd).Count -eq 0 }
# Q9e P1 through the real loop: a probe that takes minutes (a stalled worker; the clock and the Stopwatch both move while it runs) is no clock step. Every 4th probe takes 125 s of simulated time (the clock
# of the round is read before it, the Stopwatch beside it): the duty file is never shifted, so it carries no generation.
CheckTry 'loop (Q9e P1): Invoke-JobQueue rounds with a probe that takes 125 s every 4th round (clock and Stopwatch both move, no clock step): the duty cycle shifts nothing (no Gen in the file) while it counts the quiet time and begins a back-off' {
    $jd = Join-Path $td 'loop-slow-probe'; Initialize-JobsDir $jd
    $rk = @{} + $K; $rk.Free = @{} + $K.Free
    $fm = [pscustomobject]@{ Name = 'builder'; MaxJobs = 4; Slots = 4; KeepFreeGb = '6'; MemGb = '32'; Threads = '32'; Transport = 'fake'; Os = 'windows' }
    $sim = @{ Clock0 = [DateTime]::UtcNow.Ticks; Mono0 = [DateTime]::UtcNow.Ticks; Off = [long]0; N = 0 }
    $script:DutyClockLook = @{}; $script:DutyMonoTicks = $sim.Mono0
    $probeFn = { param($m) $sim.N++; $sim.Off += [long]$(if ($sim.N % 4 -eq 0) { 125 } else { 1 }) * $SEC; $script:DutyMonoTicks = $sim.Mono0 + $sim.Off
        [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = '28'; CpuPct = '40'; Runners = '0'; Heavy = ''; Runs = @(); Cpus = '32'; MemTotalGb = '32'; Time = [long]($sim.Clock0 + $sim.Off) } }
    try {
        $ctx = @{ Dir = $jd; Worktree = 'wt'; Class = 'timing'; Command = @('x'); Machines = @($fm); Ranking = $rk; Toolchain = 'R'; MaxWaitSeconds = 3; Now = { [DateTime]::new([long]($sim.Clock0 + $sim.Off), 'Utc') }
            Probe = { param($m) & $probeFn $m }; Attempt = { param($m) @{ Code = 0; Abandoned = $false } }
            Say = { param($t) }; PollMs = 20; Group = ''; Only = ''; IdleMs = 600000; Journal = $false; Pinned = @(); Project = 'app' }
        $code = @(Invoke-JobQueue $ctx | Where-Object { $_ -is [int] })[-1]
        $rec = Read-ExclusiveDuty $jd
        $code -eq 3 -and $sim.N -ge 8 -and $rec.Empty.ContainsKey('builder') -and $rec.Gen.Count -eq 0
    } finally { $script:DutyMonoTicks = $null; $script:DutyClockLook = @{} } }
# F3: the ticket Invoke-JobQueue makes for an exclusive class carries the hold; one for another class does not; -Local holds nothing
CheckTry 'loop (F3): the ticket of an exclusive class carries Exclusive and FirstChoice (the class''s first-choice machine, from the ranking alone); a plain class''s ticket and a -Local one carry none' {
    $fm = [pscustomobject]@{ Name = 'builder'; MaxJobs = 4; Slots = 4; KeepFreeGb = '6'; MemGb = '32'; Threads = '32'; Transport = 'fake'; Os = 'windows' }
    $probeFn = { param($m) [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = '28'; CpuPct = '5'; Runners = '0'; Heavy = ''; Runs = @(); Cpus = '32'; MemTotalGb = '32' } }
    $got = @{}
    foreach ($case in @(@('timing', ''), @('stress', ''), @('timing', 'builder'))) {
        $jd = Join-Path $td ('loop-ticket-' + [guid]::NewGuid().ToString('N').Substring(0, 6)); Initialize-JobsDir $jd
        $rk = @{} + $K; $rk.Free = @{} + $K.Free; $rk.Free.ProbeSeconds = 1
        $script:seen = $null
        $ctx = @{ Dir = $jd; Worktree = 'wt'; Class = $case[0]; Command = @('x'); Machines = @($fm); Ranking = $rk; Toolchain = 'R'; MaxWaitSeconds = 30; Now = { Get-Date }
            Probe = { param($m) Get-ProbeCached $jd $m $rk $probeFn }; Attempt = { param($m, $cmd, $tk) $script:seen = $tk; @{ Code = 0; Abandoned = $false } }
            Say = { param($t) }; PollMs = 100; Group = ''; Only = "$($case[1])"; IdleMs = 600000; Journal = $false; Pinned = @(); Project = 'app' }
        $code = @(Invoke-JobQueue $ctx | Where-Object { $_ -is [int] })[-1]
        $got["$($case[0])|$($case[1])"] = @{ Code = $code; Tk = $script:seen }
    }
    $a = $got['timing|']; $b = $got['stress|']; $c = $got['timing|builder']
    $a.Code -eq 0 -and $a.Tk.Exclusive -eq $true -and $a.Tk.FirstChoice -eq 'builder' -and (@($a.Tk.HoldOrder) -join ',') -eq 'builder' -and $b.Code -eq 0 -and -not $b.Tk.PSObject.Properties['Exclusive'] -and -not $b.Tk.PSObject.Properties['HoldOrder'] -and $c.Code -eq 0 -and -not $c.Tk.PSObject.Properties['FirstChoice'] -and -not $c.Tk.PSObject.Properties['HoldOrder'] }

Complete-Tests
