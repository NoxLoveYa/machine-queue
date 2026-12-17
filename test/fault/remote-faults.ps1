# The Windows worker side of the fault-injection suite, against THIS machine as a real worker (Transport 'local': the real agent, the real runner, a
# build root of this run's own under C:\mq-test or MQ_TEST_ROOT; no network, no ssh). Items 1 (a real run), 2, 3, 5, 6, 7 (worker), 8 (worker) and 11 of
# docs/fault-injection.md. Dot-sourced by test/fault.test.ps1 after test/fault/fault-lib.ps1 and test/fault/queue-faults.ps1.
#
# The one test hook: MQ_TEST_NET_DOWN_CALLS_FILE (lib/remote-lib.ps1, Invoke-RemoteText). The file holds a number N: the next N calls to a worker answer 255 (what ssh does
# when the link is gone) without reaching it, each call counting the file down. An outage is a count of calls, not a time, so no test depends on a clock.

$script:WBase = if ($env:MQ_TEST_ROOT) { $env:MQ_TEST_ROOT } else { 'C:\mq-test' }
$script:Worlds = New-Object Collections.ArrayList

# One world = a fake root whose machine `builder` is a real local worker, the worker's build root and the folder of the scripts its commands run.
function New-RealWorld([string]$tag, [string]$lost = '4', [string]$maxJobs = '1') {
    $id = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $wroot = Join-Path $script:WBase "fault-$tag-$id"
    $cmd = "$wroot-cmd"
    New-Item -ItemType Directory -Force $script:WBase, $cmd | Out-Null
    $root = Join-Path (New-TestRoot) $tag
    New-FaultRoot $root @{ builder = "Os = 'windows'; Root = '$wroot'; MaxJobs = $maxJobs" } (Get-FaultRanking "'test' = @{ builder = @{ Run = 60; Sync = 3; Cold = 120; Lost = $lost } }") 'local'
    Write-TestFile "$cmd\hold.ps1" @'
param($Count, $Started, $Seconds, $Code)
Add-Content -LiteralPath $Count -Value "run $PID"
Set-Content -LiteralPath $Started -Value $PID
$t = [Diagnostics.Stopwatch]::StartNew()
while ($t.Elapsed.TotalSeconds -lt [int]$Seconds) { Start-Sleep -Milliseconds 200 }
exit ([int]$Code)
'@
    Write-TestFile "$cmd\quick.ps1" @'
param($Count)
if ($Count) { Add-Content -LiteralPath $Count -Value "run $PID" }
exit 0
'@
    $w = @{ Root = $root; WRoot = $wroot; Cmd = $cmd; Id = $id; Count = "$cmd\count.txt"
        Vars = @{ MQ_MACHINES = $root; MQ_JOBS_DIR = "$root\state"; MQ_JOURNAL_SWEEP_SECONDS = '0' } }
    [void]$script:Worlds.Add($w)
    $w
}
function Get-HoldCmd($w, [string]$name, [int]$seconds, [int]$code = 0) { @('powershell.exe', '-NoProfile', '-File', "$($w.Cmd)\hold.ps1", $w.Count, "$($w.Cmd)\started-$name", "$seconds", "$code") }
function Get-QuickCmd($w) { @('powershell.exe', '-NoProfile', '-File', "$($w.Cmd)\quick.ps1", $w.Count) }
function Get-RunCount($w) { if (Test-Path -LiteralPath $w.Count) { @(Get-Content -LiteralPath $w.Count).Count } else { 0 } }
function Get-RunDirs([string]$wroot) { @(Get-ChildItem "$wroot\run" -Directory -ErrorAction SilentlyContinue | Sort-Object Name) }
function Read-Small([string]$p) { try { $f = New-Object IO.FileStream($p, 'Open', 'Read', 'ReadWrite,Delete'); try { (New-Object IO.StreamReader($f)).ReadToEnd().Trim() } finally { $f.Dispose() } } catch { '' } }
# The run folder that appears after $before (names) and says `running`; its command has written its pid when the `started` file is there.
function Wait-RunRunning($w, [string[]]$before, [string]$name, [int]$sec = 120) {
    $ok = Wait-Until { $d = Get-RunDirs $w.WRoot | Where-Object { $before -notcontains $_.Name } | Select-Object -First 1; $d -and (Read-Small "$($d.FullName)\state") -eq 'running' -and (Test-Path "$($w.Cmd)\started-$name") -and (Test-Path "$($d.FullName)\pid") } $sec
    if (-not $ok) { return $null }
    Get-RunDirs $w.WRoot | Where-Object { $before -notcontains $_.Name } | Select-Object -First 1
}
function Get-RunnerPid([string]$rd) { [int]((Read-Small "$rd\pid") -split ' ')[0] }
function Get-CmdPid($w, [string]$name) { [int](Read-Small "$($w.Cmd)\started-$name") }
function Get-Descendants([int]$id) { foreach ($c in Get-Children $id) { $c; Get-Descendants ([int]$c.ProcessId) } }
# The agent calls of a process tree: the `powershell -EncodedCommand` children of the poller (what an ssh session is on a local worker)
function Get-AgentCalls([int]$id) { @(Get-Descendants $id | Where-Object { $_.CommandLine -match '-EncodedCommand' }) }
# The process that makes the agent calls of a tree (the poller): the parent of the first call found below $id, or 0. The walk of a tree costs one query per process, so it is made until the
# poller is found and never again: Stop-AgentCallsOf asks for that one pid's children only.
function Find-AgentCaller([int]$id) { $c = Get-AgentCalls $id | Select-Object -First 1; if ($c) { [int]$c.ParentProcessId } else { 0 } }
# Ends the agent calls (`powershell -EncodedCommand`) that the poller $poller has in flight, at once, in one query for its own children (a poll call lasts MQ_REMOTE_TEST_CALL_HOLD_MS, 3 s:
# found and ended inside that time whatever the number of processes on the machine). Returns how many were ended.
function Stop-AgentCallsOf([int]$poller) {
    $n = 0
    foreach ($c in @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$poller AND Name='powershell.exe'" -ErrorAction SilentlyContinue)) {
        if ("$($c.CommandLine)" -match '-EncodedCommand') { try { Stop-Process -Id ([int]$c.ProcessId) -Force -ErrorAction Stop; $n++ } catch { } }
    }
    $n
}
# One step of the kill loop of F03 ($kc = @{ n; caller; miss }: the count of calls ended, the poller's pid, the steps in a row that found none): at most 3 calls are ended in all.
function Step-AgentCallKill([hashtable]$kc, [int]$rootPid) {
    if ($kc.n -ge 3) { return }
    if (-not $kc.caller) { $kc.caller = Find-AgentCaller $rootPid; $kc.miss = 0 }
    if (-not $kc.caller) { return }
    $k = Stop-AgentCallsOf $kc.caller
    $kc.n += $k
    # the poller always has a call in flight (each lasts 3 s): none in 20 steps in a row means the parent found first was not the poller, and it is looked for again
    if ($k) { $kc.miss = 0 } else { $kc.miss++; if ($kc.miss -ge 20) { $kc.caller = 0 } }
}
# The next $calls calls to the worker (from any process that has the hook variable) fail; 100000 = down until Clear-NetDown.
function Set-NetDown([string]$file, [int]$calls) {
    Write-TestFile "$file.tmp" "$calls"
    Move-Item -LiteralPath "$file.tmp" -Destination $file -Force
}
function Clear-NetDown([string]$file) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
# Ends the runs of a world that are still going: `mq remote -Stop` for each folder with no exit file (the way a person closes them), then waits for their processes to end.
function Stop-WorkerRuns($w) {
    foreach ($d in Get-RunDirs $w.WRoot) {
        if (Test-Path "$($d.FullName)\exit") { continue }
        $v = @{}; foreach ($k in $w.Vars.Keys) { $v[$k] = $w.Vars[$k] }
        $r = Start-Mq 'remote' @('-Machine', 'builder', '-Stop', $d.Name, '-Internal') $v
        [void](Wait-Proc $r 90)
    }
}
function Test-ResultInfra($rf, [string]$pattern) { $j = Read-JsonFile $rf; [bool]($j -and $j.infra -eq $true -and "$($j.reason)" -match $pattern) }

# ---- 1c. a killed dispatcher with a real run: the runner ends its run when nobody polls, the next job is placed ----
function Test-KilledDispatcherRealRun {
    $w = New-RealWorld 'f01c'
    $vars = @{ MQ_REMOTE_POLL_LIMIT = '20' } + $w.Vars
    $before = @(Get-RunDirs $w.WRoot | ForEach-Object Name)
    $a = Start-FaultJob $w.Root 'A' (Get-HoldCmd $w 'A' 100) 'test' @() $vars
    $rd = Wait-RunRunning $w $before 'A'
    Check 'F01c' 'the first job runs on the real worker' ($null -ne $rd)
    if (-not $rd) { Stop-Tree $a; Stop-WorkerRuns $w; return }
    $cmdPid = Get-CmdPid $w 'A'
    $b = Start-FaultJob $w.Root 'B' (Get-QuickCmd $w) 'test' @() $vars
    Check 'F01c' 'the next job waits in the queue' (Wait-Until { Get-TicketOfPid $w.Root $b.P.Id } 60)
    Stop-Tree $a
    $rb = Wait-Proc $b 150
    Check 'F01c' "the next job is placed within the bound (the runner stops its run when nobody polls) and exits 0 (exit $($rb.Code))" ($rb.Code -eq 0)
    Check 'F01c' "the orphaned run ended by itself as infrastructure: exit file 3, reason 'no poller' (exit '$(Read-Small "$($rd.FullName)\exit")', infra '$(Read-Small "$($rd.FullName)\infra")')" ((Read-Small "$($rd.FullName)\exit") -eq '3' -and (Read-Small "$($rd.FullName)\infra") -match 'no poller')
    Check 'F01c' 'its command is gone and no lease or ticket is left' (-not (Test-Alive $cmdPid) -and (Get-LeaseCount $w.Root) -eq 0 -and (Get-TicketFiles $w.Root).Count -eq 0)
    Stop-WorkerRuns $w
}

# ---- 2. a killed runner: the poller ends the run as infrastructure, the lease is freed, no process is left ----
function Test-KilledRunner {
    $w = New-RealWorld 'f02'
    $before = @(Get-RunDirs $w.WRoot | ForEach-Object Name)
    $a = Start-FaultJob $w.Root 'A' (Get-HoldCmd $w 'A' 100) 'test' @() $w.Vars
    $rd = Wait-RunRunning $w $before 'A'
    Check 'F02' 'the first job runs on the real worker' ($null -ne $rd)
    if (-not $rd) { Stop-Tree $a; Stop-WorkerRuns $w; return }
    $cmdPid = Get-CmdPid $w 'A'; $runnerPid = Get-RunnerPid $rd.FullName
    $b = Start-FaultJob $w.Root 'B' (Get-QuickCmd $w) 'test' @() $w.Vars
    Check 'F02' 'the next job waits' (Wait-Until { Get-TicketOfPid $w.Root $b.P.Id } 60)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Stop-Process -Id $runnerPid -Force
    $ra = Wait-Proc $a 150
    Check 'F02' "the poller ends the run as infrastructure (exit 3) within the bound ($([int]$sw.Elapsed.TotalSeconds) s, exit $($ra.Code))" ($ra.Code -eq 3 -and $ra.Out -match 'heartbeat lost|runner is gone|infrastructure')
    Check 'F02' 'the output says why (the runner heartbeat was lost)' ($ra.Out -match 'heartbeat lost')
    $jr = Get-JournalOfWorktree $w.Root 'w-A'
    Check 'F02' "the journal closes the job as infra with the reason (outcome '$($jr.outcome)', reason '$(@($jr.attempts)[-1].reason)')" ($jr -and $jr.outcome -eq 'infra' -and "$(@($jr.attempts)[-1].reason)")
    $rb = Wait-Proc $b 150
    Check 'F02' "the lease is freed and the next job is placed and exits 0 (exit $($rb.Code))" ($rb.Code -eq 0)
    Check 'F02' 'its command (the run''s process tree) is gone, and no lease or ticket is left' (-not (Test-Alive $cmdPid) -and (Get-LeaseCount $w.Root) -eq 0 -and (Get-TicketFiles $w.Root).Count -eq 0)
    Stop-WorkerRuns $w
}

# ---- 3. a killed agent call (the ssh session of one poll): the poller asks again, the run is not started twice, no lease is left ----
function Test-KilledAgentCalls {
    $w = New-RealWorld 'f03'
    $rf = "$($w.Root)\result.json"
    $before = @(Get-RunDirs $w.WRoot | ForEach-Object Name)
    # (the agent's poll answers 3 s after the call began, so a call is in flight when the test looks for one: see Stop-AgentCallsOf)
    $holdVars = $w.Vars + @{ MQ_REMOTE_TEST_CALL_HOLD_MS = '3000' }
    $pl = Start-Mq 'remote' (@('-Machine', 'builder', '-Poll', '1', '-Lost', '60', '-ResultFile', $rf, '--') + (Get-HoldCmd $w 'P' 20 4)) $holdVars
    $rd = Wait-RunRunning $w $before 'P'
    Check 'F03a' 'the run is running' ($null -ne $rd)
    if (-not $rd) { Stop-Tree $pl; Stop-WorkerRuns $w; return }
    $runner0 = Get-RunnerPid $rd.FullName
    $kc = @{ n = 0; caller = 0; miss = 0 }     # (state the wait's script block can change: a plain variable would be a copy in its scope)
    $ok = Wait-Until { Step-AgentCallKill $kc $pl.P.Id; $pl.P.HasExited } 60
    $killed = $kc.n
    $r = Wait-Proc $pl 90
    Check 'F03a' "agent calls were killed mid-poll ($killed) and the poller went on: the command's exit code 4 comes back (exit $($r.Code))" ($killed -ge 1 -and $r.Code -eq 4) (($r.Out -split "`n" | Select-Object -Last 4) -join ' / ')
    Check 'F03a' 'the command ran once, in one run folder, under the same runner' ((Get-RunCount $w) -eq 1 -and (@(Get-RunDirs $w.WRoot | Where-Object { $before -notcontains $_.Name }).Count -eq 1) -and (Get-RunnerPid $rd.FullName) -eq $runner0)

    # b. the same through the queue: a killed call of a running job is no failure, no second run, no lease left
    $w = New-RealWorld 'f03b' '30'
    $before = @(Get-RunDirs $w.WRoot | ForEach-Object Name)
    $a = Start-FaultJob $w.Root 'A' (Get-HoldCmd $w 'A' 20 6) 'test' @() ($w.Vars + @{ MQ_REMOTE_TEST_CALL_HOLD_MS = '3000' })
    $rd = Wait-RunRunning $w $before 'A'
    Check 'F03b' 'the job runs' ($null -ne $rd)
    if (-not $rd) { Stop-Tree $a; Stop-WorkerRuns $w; return }
    $kc = @{ n = 0; caller = 0; miss = 0 }
    [void](Wait-Until { Step-AgentCallKill $kc $a.P.Id; $a.P.HasExited } 60)
    $killed = $kc.n
    $r = Wait-Proc $a 150
    Check 'F03b' "after $killed killed calls the job ends with the command's exit code 6 (exit $($r.Code))" ($killed -ge 1 -and $r.Code -eq 6) (($r.Out -split "`n" | Select-Object -Last 4) -join ' / ')
    Check 'F03b' 'the command ran once; no lease, no ticket' ((Get-RunCount $w) -eq 1 -and (Get-LeaseCount $w.Root) -eq 0 -and (Get-TicketFiles $w.Root).Count -eq 0)
    Stop-WorkerRuns $w
}

# ---- 5. a machine reboot: the run folder keeps a pid that lives no more; the next call works and the stale locks are gone ----
function New-RebootedWorld([string]$tag) {
    $w = New-RealWorld $tag
    $before = @(Get-RunDirs $w.WRoot | ForEach-Object Name)
    $rf = "$($w.Root)\first.json"
    $pl = Start-Mq 'remote' (@('-Machine', 'builder', '-Poll', '1', '-ResultFile', $rf, '--') + (Get-HoldCmd $w 'R' 100)) $w.Vars
    $rd = Wait-RunRunning $w $before 'R'
    if (-not $rd) { Stop-Tree $pl; return $null }
    # the power goes: the poller, the runner and the command end at the same instant
    $cmdPid = Get-CmdPid $w 'R'; $runnerPid = Get-RunnerPid $rd.FullName
    Stop-Tree $pl
    # The runner goes first: its job object (KILL_ON_JOB_CLOSE) takes the command with it at once, and the dead runner closes nothing. (The command first would let a live runner see it end
    # and close the run itself: no slot or lock left, no reboot.) Then the wait is for both to be gone.
    Stop-Process -Id $runnerPid -Force -ErrorAction SilentlyContinue
    [void](Wait-Until { -not (Test-Alive $runnerPid) } 30)
    [void](Wait-Until { -not (Test-Alive $cmdPid) } 30)
    Stop-Process -Id $cmdPid -Force -ErrorAction SilentlyContinue
    [void](Wait-Until { -not (Test-Alive $cmdPid) -and -not (Test-Alive $runnerPid) } 30)
    $w.Dead = $rd; $w.RunId = $rd.Name; $w.RunnerPid = $runnerPid; $w.CmdPid = $cmdPid
    $w
}
function Test-MachineReboot {
    $w = New-RebootedWorld 'f05'
    Check 'F05' 'a run was started and then killed with its machine (runner and command gone, folder still says running)' ($w -and -not (Test-Alive $w.RunnerPid) -and -not (Test-Alive $w.CmdPid) -and (Read-Small "$($w.Dead.FullName)\state") -eq 'running' -and -not (Test-Path "$($w.Dead.FullName)\exit"))
    if (-not $w) { return }
    # the probe sees no live runner, and the next run is not blocked by what the dead one left (its slot, its lock)
    $leftBefore = @(Get-ChildItem "$($w.WRoot)\slot", "$($w.WRoot)\lock" -ErrorAction SilentlyContinue)
    Check 'F05' "the dead runner left its slot and lock behind ($($leftBefore.Count): $(($leftBefore | ForEach-Object Name) -join ' '))" ($leftBefore.Count -gt 0)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $n = Start-Mq 'remote' (@('-Machine', 'builder', '-Poll', '1', '--') + (Get-QuickCmd $w)) $w.Vars
    $rn = Wait-Proc $n 120
    Check 'F05' "the next run after the reboot starts and ends with exit 0 ($([int]$sw.Elapsed.TotalSeconds) s, exit $($rn.Code))" ($rn.Code -eq 0) (($rn.Out -split "`n" | Select-Object -Last 6) -join ' / ')
    $leftAfter = @(Get-ChildItem "$($w.WRoot)\slot", "$($w.WRoot)\lock" -ErrorAction SilentlyContinue)
    Check 'F05' "no slot or lock of the dead runner is left once the next run has ended ($($leftBefore.Count) before, $($leftAfter.Count) after)" ($leftAfter.Count -eq 0) (($rn.Out -split "`n" | Select-Object -Last 6) -join ' / ')
    # the old run: following it ends within the bound as infrastructure (nobody is there), and a stop closes it
    $rf = "$($w.Root)\attach.json"
    $at = Start-Mq 'remote' @('-Machine', 'builder', '-Poll', '1', '-Attach', $w.RunId, '-ResultFile', $rf) $w.Vars
    $ra = Wait-Proc $at 90
    Check 'F05' "-Attach of the run that died with the machine ends within the bound as infrastructure, not a hang (exit $($ra.Code))" ($ra.Done -and $ra.Code -eq 3 -and (Test-ResultInfra $rf 'heartbeat lost|runner is gone|not found')) (($ra.Out -split "`n" | Select-Object -Last 6) -join ' / ')
    $st = Start-Mq 'remote' @('-Machine', 'builder', '-Stop', $w.RunId, '-Internal') $w.Vars
    [void](Wait-Proc $st 90)
    Check 'F05' "-Stop closes it: an exit file 3 with the reason that the runner is gone (exit '$(Read-Small "$($w.Dead.FullName)\exit")')" ((Read-Small "$($w.Dead.FullName)\exit") -eq '3' -and (Read-Small "$($w.Dead.FullName)\infra") -match 'runner is gone')
    $pr = Start-Mq 'remote' @('-Machine', 'builder', '-Probe') $w.Vars
    $rp = Wait-Proc $pr 90
    Check 'F05' 'a probe counts no runner alive' ($rp.Out -match 'runners=0|runners\s*0' -or $rp.Out -notmatch 'runners=[1-9]')
}

# ---- 6. a dropped network: the run goes on, the poller ends with infrastructure after its bound, nothing hangs, a re-attach gets the result ----
function Test-NetworkDrop {
    $w = New-RealWorld 'f06'
    $nd = "$($w.Root)\netdown"
    $vars = @{ MQ_TEST_NET_DOWN_CALLS_FILE = $nd } + $w.Vars
    $rf = "$($w.Root)\result.json"
    $before = @(Get-RunDirs $w.WRoot | ForEach-Object Name)
    $pl = Start-Mq 'remote' (@('-Machine', 'builder', '-Poll', '1', '-Lost', '5', '-ResultFile', $rf, '--') + (Get-HoldCmd $w 'P' 45 9)) $vars
    $rd = Wait-RunRunning $w $before 'P'
    Check 'F06' 'the run is running' ($null -ne $rd)
    if (-not $rd) { Stop-Tree $pl; Stop-WorkerRuns $w; return }
    $cmdPid = Get-CmdPid $w 'P'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Set-NetDown $nd 100000
    $r = Wait-Proc $pl 60
    Check 'F06' "the poller ends within the bound (-Lost 5) as infrastructure, naming the machine and the run: exit 3 after $([int]$sw.Elapsed.TotalSeconds) s" ($r.Done -and $r.Code -eq 3 -and $sw.Elapsed.TotalSeconds -lt 40 -and $r.Out -match 'unreachable for 5 s' -and (Test-ResultInfra $rf 'unreachable for 5 s'))
    Check 'F06' 'the run goes on without its poller (the command lives, no exit file)' ((Test-Alive $cmdPid) -and -not (Test-Path "$($rd.FullName)\exit"))
    Clear-NetDown $nd
    $at = Start-Mq 'remote' @('-Machine', 'builder', '-Poll', '1', '-Attach', $rd.Name) $w.Vars
    $ra = Wait-Proc $at 120
    Check 'F06' "when the network is back -Attach follows the same run to its result: exit 9, one run (exit $($ra.Code), runs $(Get-RunCount $w))" ($ra.Code -eq 9 -and (Get-RunCount $w) -eq 1)

    # a drop shorter than -Lost is ridden out by the poller itself
    $w = New-RealWorld 'f06b'
    $nd = "$($w.Root)\netdown"
    $vars = @{ MQ_TEST_NET_DOWN_CALLS_FILE = $nd } + $w.Vars
    $before = @(Get-RunDirs $w.WRoot | ForEach-Object Name)
    $pl = Start-Mq 'remote' (@('-Machine', 'builder', '-Poll', '1', '-Lost', '30', '--') + (Get-HoldCmd $w 'P' 20 9)) $vars
    $rd = Wait-RunRunning $w $before 'P'
    if ($rd) { Set-NetDown $nd 3 }
    $r = Wait-Proc $pl 120
    Check 'F06b' "a drop of 3 calls with -Lost 30: the poller rides it out and returns the command's exit code 9, one run (exit $($r.Code))" ($rd -and $r.Code -eq 9 -and (Get-RunCount $w) -eq 1)
    Stop-WorkerRuns $w

    # c. through the queue, a drop longer than -Lost: the attempt follows the SAME run again before any retry (a retry would start a second one), and the job gets the command's exit code
    $w = New-RealWorld 'f06c' '4'
    $nd = "$($w.Root)\netdown"
    $vars = @{ MQ_TEST_NET_DOWN_CALLS_FILE = $nd } + $w.Vars
    $before = @(Get-RunDirs $w.WRoot | ForEach-Object Name)
    $a = Start-FaultJob $w.Root 'A' (Get-HoldCmd $w 'A' 40 7) 'test' @() $vars
    $rd = Wait-RunRunning $w $before 'A'
    if ($rd) { Set-NetDown $nd 2 }
    $r = Wait-Proc $a 200
    Check 'F06c' "a poll lost for longer than -Lost 4 and then back: the job follows the same run again and ends with the command's exit code 7, one run (exit $($r.Code), runs $(Get-RunCount $w))" ($rd -and $r.Code -eq 7 -and (Get-RunCount $w) -eq 1 -and $r.Out -match 'following run') ((($r.Out -split "`n") | Select-Object -Last 5) -join ' / ')
    Check 'F06c' 'no lease and no ticket is left' ((Get-LeaseCount $w.Root) -eq 0 -and @(Get-Tickets "$($w.Root)\state").Count -eq 0)
    Stop-WorkerRuns $w
}

# ---- 11. a machine that disappears mid-job: the job ends within the bound, its lease is released, the next job is not held up ----
function Test-MachineDisappears {
    $w = New-RealWorld 'f11' '4'
    $nd = "$($w.Root)\netdown"
    $vars = @{ MQ_TEST_NET_DOWN_CALLS_FILE = $nd; MQ_UNREACHABLE_SECONDS = '20' } + $w.Vars
    $before = @(Get-RunDirs $w.WRoot | ForEach-Object Name)
    $a = Start-FaultJob $w.Root 'A' (Get-HoldCmd $w 'A' 60) 'test' @() $vars
    $rd = Wait-RunRunning $w $before 'A'
    Check 'F11' 'the job runs on the worker' ($null -ne $rd)
    if (-not $rd) { Stop-Tree $a; Stop-WorkerRuns $w; return }
    Check 'F11' 'it holds the lease of the machine' ((Get-LeaseCount $w.Root) -eq 1)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Set-NetDown $nd 100000
    $r = Wait-Proc $a 200
    Check 'F11' "the job ends within the bound with infrastructure (exit 3) after $([int]$sw.Elapsed.TotalSeconds) s, naming the machine (exit $($r.Code))" ($r.Done -and $r.Code -eq 3 -and $r.Out -match 'builder')
    Check 'F11' 'its lease is released and its ticket is gone' ((Get-LeaseCount $w.Root) -eq 0 -and (Get-TicketFiles $w.Root).Count -eq 0)
    $j = Get-JournalOfWorktree $w.Root 'w-A'
    Check 'F11' "the journal says infra with a reason (outcome '$($j.outcome)', reason '$(@($j.attempts)[-1].reason)')" ($j -and $j.outcome -eq 'infra' -and "$(@($j.attempts)[-1].reason)")
    # the machine is back: the next job is placed at once, and the run that was left is closed by a stop
    Clear-NetDown $nd
    $v2 = @{}; foreach ($k in $w.Vars.Keys) { $v2[$k] = $w.Vars[$k] }
    Stop-WorkerRuns $w
    $b = Start-FaultJob $w.Root 'B' (Get-QuickCmd $w) 'test' @() $v2
    $rb = Wait-Proc $b 150
    Check 'F11' "the next job runs once the machine is back (exit $($rb.Code))" ($rb.Code -eq 0)
}

# ---- 7. a full disk on the worker: the run is refused with a reason, nothing half-written is left, the next run works ----
function Test-FullDiskWorker {
    $w = New-RealWorld 'f07w'
    $first = Start-Mq 'remote' (@('-Machine', 'builder', '-Poll', '1', '--') + (Get-QuickCmd $w)) $w.Vars
    $r0 = Wait-Proc $first 120
    Check 'F07w' "a first run makes the worker's folders (exit $($r0.Code))" ($r0.Code -eq 0)
    $runs0 = @(Get-RunDirs $w.WRoot).Count
    Set-ReadOnlyDir "$($w.WRoot)\run"
    try {
        $j = Start-Mq 'remote' (@('-Machine', 'builder', '-Poll', '1', '--') + (Get-QuickCmd $w)) $w.Vars
        $r = Wait-Proc $j 120
        if (-not $r.Done) { Stop-Tree $j }
        Check 'F07w' "a run that cannot write its folder ends within 120 s with infrastructure (exit 3) and a reason (exit $($r.Code))" ($r.Done -and $r.Code -eq 3 -and $r.Out -match 'denied|space|write|cannot|RC-FAIL|failed')
        $halfs = @(Get-RunDirs $w.WRoot | Where-Object { -not (Test-Path "$($_.FullName)\exit") })
        Check 'F07w-clean' "no run folder is left that has no result: a refused start leaves nothing a poller could follow ($($halfs.Count) left: $(($halfs | ForEach-Object { $d = $_; "$($d.Name)[$((Get-ChildItem $d.FullName -Name) -join ',')]" }) -join '; '))" ($halfs.Count -eq 0)
    } finally { Restore-Writable "$($w.WRoot)\run" }
    $j = Start-Mq 'remote' (@('-Machine', 'builder', '-Poll', '1', '--') + (Get-QuickCmd $w)) $w.Vars
    $r = Wait-Proc $j 120
    Check 'F07w' "the next run works once there is room again (exit $($r.Code))" ($r.Code -eq 0)
}

# ---- 8. corrupt or half-written files of a run folder ----
function Test-CorruptRunFiles {
    $w = New-RebootedWorld 'f08w'
    if (-not $w) { Check 'F08-run' 'a run folder to corrupt could not be made' $false; return }
    $dead = $w.Dead.FullName
    # one copy of the dead run's folder per corruption: the id is the folder's name, so the copies get ids of their own
    $kinds = [ordered]@{
        'exit-garbage'    = @{ File = 'exit'; Text = 'garbage' }
        'exit-truncated'  = @{ File = 'exit'; Text = '1x' }
        'state-garbage'   = @{ File = 'state'; Text = '%%%%' }
        'state-empty'     = @{ File = 'state'; Text = '' }
        'heartbeat-bad'   = @{ File = 'heartbeat'; Text = 'not a time' }
        'pid-garbage'     = @{ File = 'pid'; Text = 'zzz qqq' }
        'pid-empty'       = @{ File = 'pid'; Text = '' }
        'infra-binary'    = @{ File = 'infra'; Text = "bad`0|reason`r`n|||" }
    }
    $n = 0
    foreach ($k in $kinds.Keys) {
        $n++
        $id = "20261214-12000$n-ca$n$n"
        $dst = "$($w.WRoot)\run\$id"
        Copy-Item -LiteralPath $dead -Destination $dst -Recurse -Force
        (Get-Item -LiteralPath "$dst\heartbeat").LastWriteTime = (Get-Date).AddHours(-1)
        [IO.File]::WriteAllText("$dst\$($kinds[$k].File)", $kinds[$k].Text)
        $rf = "$($w.Root)\corrupt-$k.json"
        $at = Start-Mq 'remote' @('-Machine', 'builder', '-Poll', '1', '-Lost', '10', '-Attach', $id, '-ResultFile', $rf) $w.Vars
        $r = Wait-Proc $at 90
        if (-not $r.Done) { Stop-Tree $at }
        $j = Read-JsonFile $rf
        Check $(if ($k -like 'exit-*') { 'F08-run-exit' } else { 'F08-run' }) "$k`: -Attach ends within the bound with a result file and a reason, not a hang or a crash (exit $($r.Code), reason '$($j.reason)')" ($r.Done -and $j -and "$($j.reason)" -ne '' -and $r.Out -notmatch 'at <ScriptBlock>|Exception|Cannot convert')
    }
    Stop-WorkerRuns $w
}

# ---- the end: nothing of the suite is left running ----
function Test-NothingLeft {
    Stop-AllStarted
    foreach ($w in $script:Worlds) { Stop-WorkerRuns $w }
    # only this suite's own worlds (the random id in each folder name): another fault suite running at the same time on this machine has folders of its own, and its processes are not ours to wait for
    $roots = @($script:Worlds | ForEach-Object { $_.WRoot })
    $mine = { @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $cl = "$($_.CommandLine)"; $_.ProcessId -ne $PID -and @($roots | Where-Object { $cl.IndexOf($_, [StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count -gt 0 }) }
    $ok = Wait-Until { (& $mine).Count -eq 0 } 60
    $left = @(& $mine | ForEach-Object { "$($_.ProcessId) $($_.Name)" })
    Check 'F-end' "no command, runner or agent call of the suite is left running ($($left -join '; '))" $ok
    foreach ($w in $script:Worlds) {
        Restore-Writable "$($w.WRoot)\run"
        Remove-Item -LiteralPath $w.WRoot, $w.Cmd -Recurse -Force -ErrorAction SilentlyContinue
    }
}
