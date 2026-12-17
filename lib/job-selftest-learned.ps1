# The self test of the learned reservations (docs/scheduler.md, "Learned reservations"): nine scenarios with real `mq job -Fake` processes and a fake worker `builder`
# (16 threads, 16 GB of which 10 GB are room for jobs, MaxJobs 6; the class `test` reserves 6 GB and 8 threads). Its probe is a file the scenarios write (one probe = 1 s:
# ProbeEvery), and so are the live runs it reports (`Runs`); a run's measured use is scripted by MQ_FAKE_USAGE. It is dot-sourced by Invoke-JobSelfTest (job-selftest.ps1)
# inside its try block, in its scope: $root, $session, $until, $finish, $gate, $gateOf, $logOf, $jrn, $waitOf, $newRoot, $dynRoots, $quick and Check are its.

# The helpers the dynamic-jobs scenarios of job-selftest.ps1 define (a fake root with a capacity, the runs log, a gate command, waiting on a journal reason): the same here when this file
# runs alone (`-SelfTest -Name learned` skips those scenarios).
if (-not $newRoot) {
    $newRoot = {
        param([string]$tag, [string]$keys, [int]$memFree)
        $r = "$root-$tag"
        New-SelfTestRoot $r @{ builder = "Os = 'windows'; Root = 'C:\mq'; $keys" } '' @{ builder = ('{"Rustc":"FAKE","FreeGb":100,"CpuPct":0,"Ac":"yes","MemFreeGb":' + $memFree + '}') }
        [void]$dynRoots.Add($r)
        $r
    }
    $logOf = { param($r) if (Test-Path "$r\runs.log") { @(Get-Content "$r\runs.log") } else { @() } }
    $gateOf = { param($r, $f) @('powershell.exe', '-NoProfile', '-File', $gate, "$r\$f") }
    $waitingNow = { param($r, $wt, $pat) $e = & $jrn $wt "$r\state"; [bool]($e -and $e.state -eq 'waiting' -and @($e.wait.machines)[0].why -like $pat) }
    $waitOf = { param($r, $wt, $pat) & $until { & $waitingNow $r $wt $pat } 60 }
}
# a fake machine has no run id (its attempt reads no runner), so the lease would never match a probe line: the knob below gives it one (job-queue.ps1, Invoke-Admission)
$env:MQ_FAKE_LEASE_RUN = '1'

# A fake root for the learning scenarios: the builder with room for 10 GB of jobs, a class `mid` (5 GB, 8 threads), and optional Jobs keys of the ranking (text).
$newLearn = {
    param([string]$tag, [string]$jobsKeys = '', [bool]$builderOnly = $false)
    $r = & $newRoot $tag 'MaxJobs = 6; KeepFreeGb = 6; MemGb = 16; Threads = 16; TestThreads = 8' 16
    $rk = [IO.File]::ReadAllText("$r\ranking.psd1")
    $rk = $rk.Replace("'portable' = @{ MemGb = 2; Share = 0.25 }", "'portable' = @{ MemGb = 2; Share = 0.25 }; 'mid' = @{ MemGb = 5; Share = 0.25 }; 'tiny' = @{ MemGb = 1; Share = 0.03 }")
    $rk = $rk.Replace("'desktop-only' = @{ desktop", "'mid' = @{ builder = @{ Run = 60; Sync = 3; Cold = 400 } }`r`n        'tiny' = @{ builder = @{ Run = 60; Sync = 3; Cold = 400 } }`r`n        'desktop-only' = @{ desktop")
    # builderOnly: class `test` loses its Split entry (the dispatcher would take a job whose wait is infinite: beside an orphan that holds the memory)
    if ($builderOnly) { $rk = $rk -replace "(?m)^(\s*'test'\s*= @\{ builder = @\{[^}]*\}); desktop = @\{[^}]*\} \}", '$1 }' }
    if ($jobsKeys) { $rk = $rk.Replace('FallbackSeconds = 180', "FallbackSeconds = 180`r`n    Jobs = @{ $jobsKeys }") }
    [IO.File]::WriteAllText("$r\ranking.psd1", $rk)
    & $setProbe $r
    $r
}
# The builder's probe: CPU %, the runs it counts (`Runners`) and the lines of the runs that have a usage file (`Runs`, text of JSON objects). Written whole, then renamed.
$setProbe = {
    param([string]$r, $cpu = 0, [int]$runners = 0, [string]$runs = '', [long]$startTicks = 0)
    # (PrevCpuPct: the CPU of the probe before; the CPU gate wants two probes in a row, and the fake probe is a file that stays the same, so both are the same figure)
    # (startTicks: one probe that never refreshes, started at that time, instead of the one-second periods)
    $j = '{"Rustc":"FAKE","FreeGb":100,"CpuPct":' + $cpu + ',"PrevCpuPct":' + $cpu + ',"Ac":"yes","MemFreeGb":16,"ProbeEvery":1,"Runners":' + $runners + $(if ($startTicks) { ',"ProbeStartTicks":' + $startTicks } else { '' }) + $(if ($runs) { ',"Runs":[' + $runs + ']' } else { '' }) + '}'
    [IO.File]::WriteAllText("$r\probe\builder.tmp", $j); Move-Item -LiteralPath "$r\probe\builder.tmp" -Destination "$r\probe\builder.json" -Force
}
$runLine = { param($id, $memMb, $peakMb, $cores, $sec = 150) '{"Id":"' + $id + '","MemMb":' + $memMb + ',"PeakMb":' + $peakMb + ',"Cores30":' + $cores + ',"RunSec":' + $sec + '}' }
$heldOf = { param($r) @(Get-HeldLeases "$r\state" 'builder') }
# the first held lease of root $r satisfies $pred (a scriptblock of the lease); on a miss the lease is printed, so a failed check says what it saw
# waits for one held lease in root $r; when none comes, says what the session of worktree $wt reported (its journal state and wait reason)
$haveLease = { param($r, $wt, [scriptblock]$more = { $true }) $ok = & $until { @(& $heldOf $r).Count -eq 1 -and (& $more) } 40; if (-not $ok) { $e = & $jrn $wt "$r\state"; Write-Host "  no lease in ${r}: held $(@(& $heldOf $r).Count); journal state $($e.state), why $(@($e.wait.machines)[0].why); runs.log: $((& $logOf $r) -join ', ')" }; $ok }
$leaseIs = { param($r, [scriptblock]$pred) $l = @(& $heldOf $r)[0]; $ok = [bool]($l -and (& $pred $l)); if (-not $ok) { Write-Host "  lease: $(if ($l) { $l | ConvertTo-Json -Compress } else { 'none' })" }; $ok }
$usage = { param($peak, $cores = 1) @{ MQ_FAKE_USAGE = "peakMb=$peak;avgCores=$cores;peakCores=$cores;cpuSec=$([int](3 * $cores));runSec=3" } }
# one finished run of $cmd (its gate file exists, so it ends at once) that uses $peak MB: the store learns it
$learnOnce = {
    param([string]$r, [string]$tag, [string]$gateName, [string]$class = 'test', $peak = 500)
    New-Item "$r\$gateName" -ItemType File -Force | Out-Null
    $s = & $session "ONCE$tag" "ONCE$tag" $class (& $gateOf $r $gateName) @() (& $usage $peak) $r
    $c = & $finish $s
    Remove-Item "$r\$gateName" -ErrorAction SilentlyContinue
    $c
}
# 1 GB: what 500 MB reserve after one run (500 / 1024 x 1.4 + 0.25 = 0.93, up to 1.0); 2 threads: ceil(1 core x 1.25)

# 1. an unseen command reserves the class value; its next run the learned one
$rL1 = & $newLearn 'l1'
$a1 = & $session 'L1A' 'L1A' 'test' (& $gateOf $rL1 'g1') @() (& $usage 500) $rL1
Check 'learned 1: an unseen command reserves the class value (6 GB, 8 threads, from class, no runs) and the lease carries the run id' ((& $haveLease $rL1 'L1A') -and (& $leaseIs $rL1 { param($l) $l.memGb -eq 6 -and $l.threads -eq 8 -and $l.grant -eq 8 -and $l.from -eq 'class' -and $l.runs -eq 0 -and "$($l.run)" -match '^\d{8}-\d{6}-[0-9a-f]{8}$' }))
New-Item "$rL1\g1" -ItemType File | Out-Null
$c1a = & $finish $a1
$st1 = Read-NeedStore "$rL1\state"
Check 'learned 1: the run left a sample in the store (exact key, 500 MB)' ($c1a -eq 0 -and $st1 -and @($st1.entries | Where-Object { $_.kind -eq 'exact' -and @($_.samples)[0].peakMemMb -eq 500 }).Count -eq 1)
Remove-Item "$rL1\g1"
$b1 = & $session 'L1B' 'L1B' 'test' (& $gateOf $rL1 'g1') @() (& $usage 500) $rL1
Check 'learned 1: its next run reserves the learned value: 1 GB and 2 threads, from history, 1 run; the grant stays 8' ((& $haveLease $rL1 'L1B') -and (& $leaseIs $rL1 { param($l) $l.memGb -eq 1 -and $l.threads -eq 2 -and $l.grant -eq 8 -and $l.from -eq 'history' -and $l.runs -eq 1 }))
[void](& $until { $e = & $jrn 'L1B' "$rL1\state"; [bool]($e -and $e.placement -and @($e.attempts).Count -ge 1) } 30)      # (the lease comes first; the loop then writes the placement and the attempt)
$jb1 = & $jrn 'L1B' "$rL1\state"
Check 'learned 1: the journal keeps the reservation in placement.need (1 GB, 2 threads) and the grant in the attempt (8)' ($jb1.placement.need.memGb -eq 1 -and $jb1.placement.need.threads -eq 2 -and @($jb1.attempts)[0].threads -eq 8)
New-Item "$rL1\g1" -ItemType File | Out-Null
[void](& $finish $b1)

# 2. six tickets of a command known from three runs start at once (the per-probe limit does not hold a job of known size); with learning off the class value (6 GB of 10 GB) lets one job run
$rL2 = & $newLearn 'l2'
$rL2off = & $newLearn 'l2off' 'Learn = @{ Enabled = $false }'
foreach ($tag in 'S2a', 'S2b', 'S2c') { [void](& $learnOnce $rL2 $tag 'g2' 'test' 200) }
[void](& $learnOnce $rL2off 'S2a' 'g2' 'test' 200)
foreach ($rr in $rL2, $rL2off) { New-Item "$rr\busy\builder" -ItemType File -Force | Out-Null }
# one probe that never refreshes, started now: the six leases below are all admitted after it, so only the per-probe limit could hold any of them back
$probeAt2 = [DateTime]::UtcNow.Ticks
& $setProbe $rL2 0 0 '' $probeAt2
$s2 = @(1..6 | ForEach-Object { & $session "L2$_" "L2$_" 'test' (& $gateOf $rL2 'g2') @() @{} $rL2 })
[void](& $until { @(Get-Tickets "$rL2\state").Count -ge 6 })
Remove-Item "$rL2\busy\builder"
$all6 = & $until { @(& $heldOf $rL2).Count -eq 6 } 60
$l2 = @(& $heldOf $rL2)
# AdmitPerProbe does not count a job of known size (history of 3 runs or more, docs/scheduler.md "Admission gates"): six such leases are not held to two per probe, so all six are held at once.
# The probe is one that never refreshes (set above): at two per probe only two of the six leases could ever be held, so six held leases in this one probe period are the proof.
# (The pairs of unknown jobs are tested in test/job.test.ps1, "admit (MA 3)".)
Check "learned 2: six tickets of a command known from 3 runs (0.6 GB, 2 threads) all run in one probe period ($($l2.Count) leases)" ($all6 -and @($l2 | Where-Object { [long]$_.admitted -ge $probeAt2 }).Count -eq 6 -and @($l2 | Where-Object { $_.from -eq 'history' -and $_.runs -ge 3 -and $_.memGb -le 1 }).Count -eq 6)
New-Item "$rL2\g2" -ItemType File | Out-Null
$c2 = @($s2 | ForEach-Object { & $finish $_ })
Check 'learned 2: all six end with exit 0' (($c2 | Where-Object { $_ -ne 0 }).Count -eq 0)
$s2o = @(1..6 | ForEach-Object { & $session "L2O$_" "L2O$_" 'test' (& $gateOf $rL2off 'g2') @() @{} $rL2off })
Remove-Item "$rL2off\busy\builder"
[void](& $until { @(& $heldOf $rL2off).Count -ge 1 } 40); if (@(& $heldOf $rL2off).Count -lt 1) { $e = & $jrn 'L2O1' "$rL2off\state"; Write-Host "  no lease in $rL2off : journal state $($e.state), why $(@($e.wait.machines)[0].why)" }
# with the class value (6 GB of 10 GB of room) one job fits: the lease says what it reserved and another ticket's journal says why it waits; nothing is sampled on a clock
$lOff = @(& $heldOf $rL2off)
$whyOff = & $until { @(1..6 | Where-Object { & $waitingNow $rL2off "L2O$_" 'full: 3 GB free, needs 6' }).Count -ge 1 } 60
Check "learned 2: with Learn.Enabled = `$false the same six reserve the class value (6 GB): one job holds the room and another waits with `"full: 3 GB free, needs 6`" (leases: $($lOff.Count))" ($whyOff -and $lOff.Count -eq 1 -and $lOff[0].from -eq 'class' -and $lOff[0].memGb -eq 6)
New-Item "$rL2off\g2" -ItemType File | Out-Null
$c2o = @($s2o | ForEach-Object { & $finish $_ 120 })
Check 'learned 2: and they all end with exit 0, one after the other' (($c2o | Where-Object { $_ -ne 0 }).Count -eq 0)

# 3. live shrink: a first-run 6 GB job that reports 0.3 GB after its ramp counts as 3 GB, and a waiting 5 GB job starts at the next probe; and 5. with no `Runs` the decision is today's
$rL3 = & $newLearn 'l3'
$a3 = & $session 'L3A' 'L3A' 'test' (& $gateOf $rL3 'g3a') @() @{} $rL3
[void](& $until { @(& $heldOf $rL3).Count -eq 1 })
$id3 = "$(@(& $heldOf $rL3)[0].run)"
$b3 = & $session 'L3B' 'L3B' 'mid' (& $gateOf $rL3 'g3b') @() @{} $rL3
Check 'learned 3/5: a probe without Runs gives today''s decision: the 5 GB job waits (6 GB reserved, 3 GB free)' (& $waitOf $rL3 'L3B' 'full: 3 GB free, needs 5')
& $setProbe $rL3 0 1 (& $runLine $id3 300 300 0.5 150)
Check 'learned 3: the first-run job reports 0.3 GB after its ramp: it counts 3 GB (half its 6), and the waiting 5 GB job is admitted at the next probe' (& $until { (& $logOf $rL3) -contains 'L3B|builder|start' } 30)
New-Item "$rL3\g3a" -ItemType File | Out-Null; New-Item "$rL3\g3b" -ItemType File | Out-Null
[void](& $finish $a3); [void](& $finish $b3)

# 4. live grow: a learned 1 GB job that reports 9 GB keeps a waiting job out; 5. without Runs the same waiting job would have started
$rL4 = & $newLearn 'l4'
[void](& $learnOnce $rL4 'S4' 'g4' 'test' 500)
Remove-Item "$rL4\g4" -ErrorAction SilentlyContinue
$a4 = & $session 'L4A' 'L4A' 'test' (& $gateOf $rL4 'g4') @() (& $usage 500) $rL4
[void](& $until { @(& $heldOf $rL4).Count -eq 1 })
$la4 = @(& $heldOf $rL4)[0]; $id4 = "$($la4.run)"
$t5 = & $session 'L4T5' 'L4T5' 'test' $quick @() @{} $rL4
Check 'learned 4/5: the learned job holds 1 GB and the probe has no Runs: a 6 GB job starts beside it (today''s decision)' ($la4.from -eq 'history' -and $la4.memGb -eq 1 -and (& $finish $t5) -eq 0 -and (& $logOf $rL4) -contains 'L4T5|builder|exit 0')
& $setProbe $rL4 0 1 (& $runLine $id4 9216 9216 1 40)
$t4 = & $session 'L4T4' 'L4T4' 'test' $quick @() @{} $rL4
Check 'learned 4: the learned job reports 9 GB: it counts 10.4 GB, and the waiting 6 GB job stays queued with "full: 0 GB free, needs 6"' ((& $waitOf $rL4 'L4T4' 'full: 0 GB free, needs 6') -and (& $logOf $rL4) -notcontains 'L4T4|builder|start')
& $setProbe $rL4 0 1 (& $runLine $id4 400 500 1 60)
Check 'learned 4: the next probe sees it back at 0.5 GB peak (a running maximum is the probe''s: here the run says 0.5): the waiting job starts' (& $until { (& $logOf $rL4) -contains 'L4T4|builder|exit 0' } 30)
New-Item "$rL4\g4" -ItemType File | Out-Null
[void](& $finish $a4); [void](& $finish $t4)

# 6. a corrupt needs.json: one warning, the class table, the job runs
$rL6 = & $newLearn 'l6'
[void](& $learnOnce $rL6 'S6' 'g6' 'test' 500)
Remove-Item "$rL6\g6" -ErrorAction SilentlyContinue
[IO.File]::WriteAllText("$rL6\state\needs.json", '{ this is not json')
$a6 = & $session 'L6A' 'L6A' 'test' (& $gateOf $rL6 'g6') @() (& $usage 500) $rL6
Check 'learned 6: a corrupt needs.json: the job reserves the class table (6 GB, from class)' ((& $haveLease $rL6 'L6A') -and (& $leaseIs $rL6 { param($l) $l.memGb -eq 6 -and $l.from -eq 'class' }))
New-Item "$rL6\g6" -ItemType File | Out-Null
$c6 = & $finish $a6
$w6 = @([regex]::Matches(($a6.Out.Result + "`n" + $a6.Err.Result), 'could not be read')).Count
$ns6 = Read-NeedStore "$rL6\state"
Check "learned 6: one warning ($w6), the file kept as needs.json.bad-<time>, the job ends with exit 0, and the next sample started a new store" ($c6 -eq 0 -and $w6 -eq 1 -and @(Get-ChildItem "$rL6\state" -Filter 'needs.json.bad-*').Count -eq 1 -and $ns6 -and @($ns6.entries).Count -ge 1)

# 7. the exclusive gate waits for an empty machine, whatever the store holds
$rL7 = & $newLearn 'l7'
[void](& $learnOnce $rL7 'S7' 'g7g' 'gate' 200)
Remove-Item "$rL7\g7g" -ErrorAction SilentlyContinue
$a7 = & $session 'L7A' 'L7A' 'test' (& $gateOf $rL7 'g7a') @() @{} $rL7
[void](& $until { @(& $heldOf $rL7).Count -eq 1 })
$g7 = & $session 'L7G' 'L7G' 'gate' (& $gateOf $rL7 'g7g') @() @{} $rL7
Check 'learned 7: a gate with a sample of 200 MB in the store still waits for the machine to empty' (& $waitOf $rL7 'L7G' 'waits for the machine to empty')
New-Item "$rL7\g7a" -ItemType File | Out-Null
[void](& $finish $a7)
Check 'learned 7: it then runs alone with the whole machine (16 GB, 16 threads, exclusive, from class)' ((& $haveLease $rL7 'L7G' { @(& $heldOf $rL7)[0].exclusive -eq $true }) -and (& $leaseIs $rL7 { param($l) $l.memGb -eq 16 -and $l.threads -eq 16 -and $l.from -eq 'class' }))
New-Item "$rL7\g7g" -ItemType File | Out-Null
[void](& $finish $g7)

# 8. a probe at 97 % CPU blocks a job that fits. (The room must have a free thread at 97 %, else the thread room refuses the job first, "full: 0 threads free": on a 16-thread builder 97 % is 16 busy
# threads, nothing is left of the thread limit. ThreadOvercommit 2 makes the room 32 threads: the job fits the room, and only the CPU gate says no.)
$rL8 = & $newLearn 'l8' 'ThreadOvercommit = 2.0'
$a8 = & $session 'L8A' 'L8A' 'test' (& $gateOf $rL8 'g8a') @() @{} $rL8
[void](& $until { @(& $heldOf $rL8).Count -eq 1 })
& $setProbe $rL8 97 1
$b8 = & $session 'L8B' 'L8B' 'tiny' $quick @() @{} $rL8
Check 'learned 8: CPU at 97 % admits no job: the 1-thread job that fits waits with "full: CPU 97 %"' ((& $waitOf $rL8 'L8B' 'full: CPU 97 %') -and (& $logOf $rL8) -notcontains 'L8B|builder|start')
& $setProbe $rL8 20 1
Check 'learned 8: at 20 % it starts' ((& $until { (& $logOf $rL8) -contains 'L8B|builder|exit 0' } 30) -and (& $finish $b8) -eq 0)
New-Item "$rL8\g8a" -ItemType File | Out-Null
[void](& $finish $a8)

# 9. two orphan runs (past their ramp) the probe has lines for (0.5 GB, 1 core each) leave room for four 2-thread jobs; unsampled they hold Default (6 GB, 8 threads each)
# (class `test` has no Split entry here: with the orphans holding the memory the wait is unbounded and a Split dispatcher would take the jobs at once, which is not what this scenario looks at)
$rL9 = & $newLearn 'l9' '' $true
[void](& $learnOnce $rL9 'S9' 'g9' 'test' 500)
Remove-Item "$rL9\g9" -ErrorAction SilentlyContinue
& $setProbe $rL9 0 2
$s9 = @(1..4 | ForEach-Object { & $session "L9$_" "L9$_" 'test' (& $gateOf $rL9 'g9') @() @{} $rL9 })
Check 'learned 9: two orphan runs with no sample yet hold Default (2 x 6 GB, 2 x 8 threads): the four learned jobs wait with "full: 0 GB free, needs 1"' (& $waitOf $rL9 'L91' 'full: 0 GB free, needs 1')
& $setProbe $rL9 0 2 ((& $runLine 'orphan-a' 512 512 1 200) + ',' + (& $runLine 'orphan-b' 512 512 1 200))
$all9 = & $until { @(& $heldOf $rL9).Count -eq 4 } 60
Check 'learned 9: once the probe has a line for each orphan (peak x 1.15 = 0.6 GB, ceil(1 core x 1.15) = 2 threads) all four 2-thread jobs run beside them' ($all9 -and @(& $heldOf $rL9 | Where-Object { $_.from -eq 'history' -and $_.threads -eq 2 }).Count -eq 4)
New-Item "$rL9\g9" -ItemType File | Out-Null
$c9 = @($s9 | ForEach-Object { & $finish $_ })
Check 'learned 9: and they end with exit 0' (($c9 | Where-Object { $_ -ne 0 }).Count -eq 0)
