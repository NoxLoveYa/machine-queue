# A damaged duty file in the simulation of job-duty-tail.test.ps1, and the real loop (Invoke-JobQueue) under a foreign load.
#   powershell -NoProfile -File test\job-duty-loop.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'duty-sim-setup.ps1')

$K.Needs['timing2'] = @{ Exclusive = $true }; $K.Classes['timing2'] = @{} + $K.Classes['timing']
$one = @(@{ Id = 'timing'; Class = 'timing'; From = 0 })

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
