# Duty-cycle simulations, round 5 (Q5e), first half: slow rounds, a run no lease explains, a project whose ranking has no such class. One or more queue processes on one jobs folder.
#   powershell -NoProfile -File test\job-duty-recovery.test.ps1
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

Complete-Tests
