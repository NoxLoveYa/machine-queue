# The setup the duty-cycle simulation suites share (job-duty-*.test.ps1 dot-source it): the libs, the machine, the ranking and the jobs' CPU. Not a suite itself.
# Simulated hours of the duty cycle of an exclusive class (docs/scheduler.md "The CPU an exclusive job needs"): the real probe cache, room, Update-ExclusiveDuty and Get-Assignments on a
# fake clock that moves 10 s a round. The suites are split by scenario group, each in a process of its own, so run.ps1 runs them side by side.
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
