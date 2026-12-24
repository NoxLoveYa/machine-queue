# Duty-cycle simulations among the machine's other users (the sim of job-duty-shared.test.ps1): two exclusive classes (one cycle for both), and a Split class
# under a load that never ends (the dispatcher takes it at the first back-off; a Fallback-only class stays).
#   powershell -NoProfile -File test\job-duty-classes.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'duty-sim-setup.ps1')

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

Complete-Tests
