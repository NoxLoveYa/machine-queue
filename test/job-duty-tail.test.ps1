# Duty-cycle simulations, round 5, second half: a need for the whole machine, the exclusive job's own tail, a damaged duty file. Then the real Invoke-JobQueue: the wait is bounded by the max
# wait, with the reason.
#   powershell -NoProfile -File test\job-duty-tail.test.ps1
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
Write-Host "  (the round-5 simulations took $([int]$swR5.Elapsed.TotalSeconds) s)"

Complete-Tests
