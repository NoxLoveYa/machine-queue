# Duty-cycle simulations under a wall clock that steps (the cycle of job-duty-sim.test.ps1), the step detection by the process's own Stopwatch (Q8e) and slow probe rounds (Q9e).
#   powershell -NoProfile -File test\job-duty-clock.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'duty-sim-setup.ps1')

$stepSim = Invoke-DutySim { param($x) 40 } 7000 500 @{ At = 3000; Delta = 86400 }; & $report 'constant 40 %, the clock steps forward a day at 3000 s' $stepSim
Check 'sim: a clock that steps a day FORWARD in the middle of a back-off: no back-off is longer than its length (1800 s + the clock slack), and the cycle goes on (2 or more back-offs); the quiet time counts afresh once per clock step, so the machine stands with no job at most 1300 s (twice the quiet time and a round) in any 40 minutes' ($stepSim.MaxRemain -le 1860 -and $stepSim.Backoffs -ge 2 -and $stepSim.MaxIdle -le 1300)
$backSim = Invoke-DutySim { param($x) 40 } 7000 500 @{ At = 3000; Delta = -3600 }; & $report 'constant 40 %, the clock steps back an hour at 3000 s' $backSim
Check 'sim: a clock that steps an hour BACK in the middle of a back-off: no back-off is longer than its length (1800 s + the clock slack) either, and the cycle goes on; at most 1300 s with no job in any 40 minutes (once per clock step)' ($backSim.MaxRemain -le 1860 -and $backSim.Backoffs -ge 2 -and $backSim.MaxIdle -le 1300)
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

Complete-Tests
