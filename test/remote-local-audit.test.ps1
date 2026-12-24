# The release audit of the transport: no stall, no crash path (stale locks, hung hooks and process lists, clock steps, torn writes, stops that race the result).
#   powershell -NoProfile -File test\remote-local-audit.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    Initialize-Seed
    $wH = Join-Path $work 'neg'; New-Item -ItemType Directory $wH | Out-Null
    & { $ErrorActionPreference = 'Continue'; git init -q $wH *> $null; 1..40 | ForEach-Object { Set-Content "$wH\f$_.txt" "file $_" }; git -C $wH add -A *> $null; git -C $wH -c user.name=t -c user.email=t@t commit -q -m init *> $null }
    $zr = Join-Path $root 'zprune'; New-Item -ItemType Directory -Force "$zr\wt", "$zr\lock" | Out-Null
    Write-TestFile (Join-Path $mhome 'machines\zp.psd1') "@{ Alias = 'zp'; Os = 'windows'; Root = '$zr'; MaxJobs = 1; Transport = 'local' }"
    $mz = Resolve-Machine (Import-Machines $mhome) 'zp'
    & { $ErrorActionPreference = 'Continue'; git init --bare -q "$zr\repo.git" *> $null; git -C $wH push -q --force "$zr\repo.git" 'HEAD:refs/heads/seed' *> $null }
    $seedZ = (& git --git-dir "$zr\repo.git" rev-parse refs/heads/seed 2>$null)
    $keptKey = 'kept-wt-z'; $keptRef = "refs/mq-base/$(Get-SubKey $keptKey)"      # a worktree with a folder: its base stays all through
    New-Item -ItemType Directory -Force "$zr\wt\$keptKey" | Out-Null
    & { $ErrorActionPreference = 'Continue'; git --git-dir "$zr\repo.git" update-ref $keptRef $seedZ *> $null }
    $zg = "$zr\repo.git"; $plD1 = 'refs/heads/wip-run/20200101-000000-d1'; $plD2 = 'refs/heads/wip-run/20200101-000000-d2'
    $env:GIT_COMMITTER_DATE = '2020-01-01T00:00:00'; $env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
    try { $oldZ = (& git --git-dir $zg commit-tree -m old "$seedZ^{tree}" 2>$null) } finally { foreach ($v in 'GIT_COMMITTER_DATE', 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue } }
    $plSeed = { param([string[]]$refs) & { $ErrorActionPreference = 'Continue'; foreach ($r in $refs) { git --git-dir $zg update-ref $r $oldZ *> $null } } }
    $plLeft = { @(& git --git-dir $zg for-each-ref --format='%(refname)' refs/heads/wip-run refs/mq-base 2>$null | Where-Object { $_ -ne $keptRef }) }       # (the kept worktree's base stays all through)

    # ---- Q7T: the final release audit of the transport (area 1): no stall, no crash path ----
    $old2h = [DateTime]::UtcNow.AddHours(-2)
    function New-DeadRun([string]$rootDir, [string]$id) {      # a run folder whose runner is gone: a pid no process has (Windows pids are multiples of 4), no exit
        $d = "$rootDir\run\$id"; New-Item -ItemType Directory -Force $d | Out-Null
        [IO.File]::WriteAllText("$d\pid", '999999 123456789'); [IO.File]::WriteAllText("$d\claim", ''); [IO.File]::WriteAllText("$d\log", '')
        $d
    }
    # 2. a `packed-refs.lock` that a killed git left (an hour old or more) stopped every delete of a ref for ever: the prune and the stop clear it; a fresh one stays
    & $plSeed @($plD1, $plD2)
    $pkL = "$zg\packed-refs.lock"; [IO.File]::WriteAllText($pkL, ''); [IO.File]::SetLastWriteTimeUtc($pkL, $old2h)
    $q1 = (Invoke-Agent $mz 'prune' (Get-PruneVars 1) 120).Out; $q1Left = & $plLeft
    Check "packed-refs.lock (Q7T 2): two refs older than 24 h and a 2 h old lock: prune deletes both (REFS|2|deleted) and the lock is gone (left: $($q1Left -join ' '))" ($q1 -match '(?m)^REFS\|2\|deleted' -and -not (Test-Path $pkL) -and $q1Left.Count -eq 0)
    & $plSeed @($plD1, $plD2)
    [IO.File]::WriteAllText($pkL, '')
    $q2 = (Invoke-Agent $mz 'prune' (Get-PruneVars 1) 120).Out; $q2Left = & $plLeft
    Check "packed-refs.lock (Q7T 2): a fresh lock stays (a live git may hold it): nothing is deleted (REFS|0|deleted), the refs are still there (left: $($q2Left -join ' '))" ($q2 -match '(?m)^REFS\|0\|deleted' -and (Test-Path $pkL) -and $q2Left.Count -eq 2)
    [IO.File]::SetLastWriteTimeUtc($pkL, $old2h)
    $kz = '20261215-120002-ee03'; $dkz = New-DeadRun $zr $kz
    & $plSeed @("refs/heads/wip-run/$kz")
    [void](Invoke-Agent $mz 'stop' @{ RunId = $kz } 120)
    Check "packed-refs.lock (Q7T 2): stop of a dead run with a 2 h old lock: closed (exit 3), its ref deleted, the lock gone" ((Read-File "$dkz\exit") -eq '3' -and -not (& git --git-dir $zg rev-parse -q --verify "refs/heads/wip-run/$kz" 2>$null) -and -not (Test-Path $pkL))
    [void](Invoke-Agent $mz 'prune' (Get-PruneVars 1) 120)      # (the two refs of the fresh-lock case go now)

    # 3. a `reference-transaction` hook that never ends for the delete of a run ref: the stop of a dead run, and the prepare that closes an old dead one, end within the bound and write the exit
    $hz = "$(700 + (Get-Random -Maximum 200)).$PID"
    $hr = Join-Path $root 'zhook'; $hrg = "$hr\repo.git"; New-Item -ItemType Directory -Force "$hr\run" | Out-Null
    Write-TestFile (Join-Path $mhome 'machines\zh.psd1') "@{ Alias = 'zh'; Os = 'windows'; Root = '$hr'; MaxJobs = 1; Transport = 'local' }"
    $mh = Resolve-Machine (Import-Machines $mhome) 'zh'
    & { $ErrorActionPreference = 'Continue'; git init --bare -q $hrg *> $null; git -C $wH push -q --force $hrg 'HEAD:refs/heads/seed' *> $null }
    $seedH = (& git --git-dir $hrg rev-parse refs/heads/seed 2>$null)
    New-Item -ItemType Directory -Force "$hrg\hooks" | Out-Null
    [IO.File]::WriteAllText("$hrg\hooks\reference-transaction", "#!/bin/sh`n[ `"`$1`" = prepared ] || exit 0`nif grep -q ' 0000000000000000000000000000000000000000 refs/heads/wip-run/'; then exec sleep $hz; fi`nexit 0`n")
    $hs = '20261215-120003-ee04'; $hp = '20261215-120004-ee05'
    & { $ErrorActionPreference = 'Continue'; foreach ($r in $hs, $hp) { git --git-dir $hrg update-ref "refs/heads/wip-run/$r" $seedH *> $null } }
    $dhs = New-DeadRun $hr $hs; $dhp = New-DeadRun $hr $hp
    [IO.File]::WriteAllText("$dhp\heartbeat", '1'); [IO.File]::SetLastWriteTimeUtc("$dhp\heartbeat", $old2h)
    $swS = [Diagnostics.Stopwatch]::StartNew()
    $hsOut = (Invoke-Agent $mh 'stop' @{ RunId = $hs } 150).Out
    $hsSec = [int]$swS.Elapsed.TotalSeconds
    Check "hung ref hook (Q7T 3): the stop of a dead run answers RC-STOPPED within the bound ($hsSec s) and has written its exit (3)" ($hsOut -match 'RC-STOPPED' -and (Read-File "$dhs\exit") -eq '3' -and $hsSec -lt 75)
    $swP = [Diagnostics.Stopwatch]::StartNew()
    $hpOut = (Invoke-Agent $mh 'prepare' @{ Interactive = 0 } 150).Out
    $hpSec = [int]$swP.Elapsed.TotalSeconds
    Check "hung ref hook (Q7T 3): the prepare closes the old dead run within the bound ($hpSec s): exit 3, RC-OK" ($hpOut -match 'RC-OK' -and (Read-File "$dhp\exit") -eq '3' -and $hpSec -lt 75)
    # Q4T L2: the ref deletion of a `stop` has only the time its call has left before the CALLER gives up ($MqCallSec, less 10 s and the time since the call started), not before its watchdog (20 s
    # later): without it the batch alone would wait 30 s. The caller waits 20 s here: the answer comes within them, the run is closed (exit 3), the hook is ended with its git call.
    $hb = '20261215-120005-ee06'
    & { $ErrorActionPreference = 'Continue'; git --git-dir $hrg update-ref "refs/heads/wip-run/$hb" $seedH *> $null }
    $dhb = New-DeadRun $hr $hb
    $swB = [Diagnostics.Stopwatch]::StartNew()
    $hbR = Invoke-Agent $mh 'stop' @{ RunId = $hb } 20
    $hbSec = [int]$swB.Elapsed.TotalSeconds
    Check "stop budget (Q4T L2): a stop whose caller waits 20 s answers RC-STOPPED within them ($hbSec s, code $($hbR.Code)) although the ref deletion hangs, and has written its exit (3)" ($hbR.Code -eq 0 -and $hbR.Out -match 'RC-STOPPED' -and (Read-File "$dhb\exit") -eq '3' -and $hbSec -lt 20)
    Check "hung ref hook (Q7T 3): no hook process (sleep $hz) is left" (Wait-Until { @(Get-CimInstance Win32_Process -Filter "Name='sleep.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match "sleep(\.exe)?""?\s+$hz" }).Count -eq 0 } 30)
    Remove-Item "$hrg\hooks\reference-transaction" -Force -ErrorAction SilentlyContinue

    # 4. a process list (CIM) that never answers: the runner asks it in a runspace of its own and waits 25 s at most; the run ends with the command's own exit code, and says so
    $watchC = New-RunDirWatcher
    $swC = [Diagnostics.Stopwatch]::StartNew()
    $rC = Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 5"') $repo @{ MQ_REMOTE_TEST_CIM_HANG = 300 }) 170
    $dC = & $watchC; $cSec = [int]$swC.Elapsed.TotalSeconds
    Check "CIM hang (Q7T 4): the run ends with the command's exit code 5 within the bound ($cSec s) and its log says the process list did not answer" ($rC.Code -eq 5 -and $cSec -lt 150 -and $dC -and (Read-File "$($dC.FullName)\log") -match 'did not answer in 25 s' -and (Read-File "$($dC.FullName)\exit") -eq '5')

    # 6. a dead run's locks go only while they carry the runner's whole name (pid AND start): the same pid with another start is another process's lock
    $kl = '20261215-120005-ee06'; $dkl = New-DeadRun $zr $kl
    New-Item -ItemType Directory -Force "$zr\lock\zk-a", "$zr\lock\zk-b" | Out-Null
    [IO.File]::WriteAllText("$zr\lock\zk-a\pid", '999999 123456789'); [IO.File]::WriteAllText("$zr\lock\zk-b\pid", '999999 987654321')
    [IO.File]::WriteAllLines("$dkl\held", @("$zr\lock\zk-a", "$zr\lock\zk-b"))
    [void](Invoke-Agent $mz 'stop' @{ RunId = $kl } 120)
    Check 'locks of a dead run (Q7T 6): the lock with the runner''s pid and start is freed, the one with the same pid and another start is kept (exit 3)' ((Read-File "$dkl\exit") -eq '3' -and -not (Test-Path "$zr\lock\zk-a") -and (Test-Path "$zr\lock\zk-b"))
    Remove-Item -Recurse -Force "$zr\lock\zk-b" -ErrorAction SilentlyContinue

    # 9. a step of the machine's clock is not "nobody polls": the runner reads the age of the poll stamp on its own clock, from the moment the stamp changed. The poller is ended, the stamp is set 2 hours
    # back (what a clock that stepped forward looks like to the file): that is a change, so the run lives on until the limit (8 s) has passed without another one (the old age, 2 h, ended it within a loop)
    $watch9 = New-RunDirWatcher
    $p9 = Start-Remote @('--', 'powershell', '-NoProfile', '-Command', (Get-FlagWaitCommand (Join-Path $work 'go-clockstep'))) $repo @{ MQ_REMOTE_POLL_LIMIT = 8 }
    Check 'clock step (Q7T 9): the run is running' (Wait-Until { $d = & $watch9; $d -and ((Read-File "$($d.FullName)\state") -eq 'running') } 90)
    $d9 = (& $watch9).FullName
    $p9.P.Kill(); [void]$p9.P.WaitForExit(5000)
    [IO.File]::SetLastWriteTimeUtc("$d9\polled", [DateTime]::UtcNow.AddHours(-2)); $sw9 = [Diagnostics.Stopwatch]::StartNew()
    $ended9 = Wait-Until { Test-Path "$d9\exit" } 90; $e9 = $sw9.Elapsed.TotalSeconds
    Check "clock step (Q7T 9): a poll stamp that jumped 2 h back is a poll: the run is ended for no poller only after the limit, not within one loop ($([int]$e9) s)" ($ended9 -and (Read-File "$d9\exit") -eq '3' -and (Read-File "$d9\infra") -match 'no poller' -and $e9 -ge 5)

    # 10. a `start` killed in the middle of the write of the job file leaves no torn job.json (a temp file and a rename), and the retried start, once the dead start's claim is older than 30 s, starts the run
    $tornId = New-RunId; $tornRd = "$root\run\$tornId"
    $tornVars = New-StartVars $tornId $false 'wip/two-starts' $seedSha
    $tornOut = (Wait-Remote (Start-Ps $agentStart "`"$tornVars`"" $repo @{ MQ_TEST_REPO = $repo; MQ_REMOTE_TEST_DIE_BEFORE_JOB_RENAME = '1' }) 90).Out
    Check "torn job file (Q7T 10): the killed start left no job.json, only the temp file, and its claim ($($tornOut.Trim()))" (-not (Test-Path "$tornRd\job.json") -and (Test-Path "$tornRd\job.json.tmp") -and (Test-Path "$tornRd\claim"))
    (Get-Item "$tornRd\claim").CreationTimeUtc = [DateTime]::UtcNow.AddMinutes(-2)
    $tornOut2 = (Wait-Remote (Start-Ps $agentStart "`"$tornVars`"" $repo @{ MQ_TEST_REPO = $repo }) 90).Out
    $tornEnded = Wait-Until { Test-Path "$tornRd\exit" } 90
    Check "torn job file (Q7T 10): the retried start answers RC-STARTED, writes the whole job file (no temp left) and the run ends with exit 0 ($($tornOut2.Trim()))" ($tornOut2 -match 'RC-STARTED \d+' -and (Test-Path "$tornRd\job.json") -and -not (Test-Path "$tornRd\job.json.tmp") -and $tornEnded -and (Read-File "$tornRd\exit") -eq '0')

    # 10b. (Q2T 3) the claim names its owner, the claiming call (`<pid> <start>`): the killed start's claim holds a pid that is gone, and a claim whose owner LIVES is not taken over however old it is
    # (a start slowed down by a stalled disk is not a dead one). The `stop` file ends the refused start's wait at once.
    $claim = Read-File "$tornRd\claim"; $claimPid, $claimStart = $claim -split ' '
    # (the start too: Windows gives a free pid to another process)
    Check "claim owner (Q2T 3): the killed start's claim holds the call's pid and start ($claim)" ($claim -match '^\d+ \d+$' -and -not ((Alive ([int]$claimPid)) -and "$(Get-StartTicks ([int]$claimPid))" -eq $claimStart))
    $ownHolder = Start-Ping 120 "-l $mk8"
    $liveId = New-RunId; $liveRd = "$root\run\$liveId"
    New-Item -ItemType Directory -Force $liveRd | Out-Null
    [IO.File]::WriteAllText("$liveRd\claim", "$($ownHolder.Id) $(Get-StartTicks $ownHolder.Id)"); [IO.File]::WriteAllText("$liveRd\stop", 'stop')
    (Get-Item "$liveRd\claim").CreationTimeUtc = [DateTime]::UtcNow.AddMinutes(-2)
    $liveVars = New-StartVars $liveId $false 'wip/two-starts' $seedSha
    $liveOut = (Wait-Remote (Start-Ps $agentStart "`"$liveVars`"" $repo @{ MQ_TEST_REPO = $repo }) 90).Out
    Check "claim owner (Q2T 3): a claim over 30 s old whose owner lives is not taken over: RC-FAIL 'claimed by an earlier start', no job file, the claim as it was ($($liveOut.Trim()))" ($liveOut -match 'RC-FAIL this run id was claimed' -and $liveOut -notmatch 'RC-STARTED' -and -not (Test-Path "$liveRd\job.json") -and (Read-File "$liveRd\claim") -eq "$($ownHolder.Id) $(Get-StartTicks $ownHolder.Id)")
    $ownHolder.Kill(); [void]$ownHolder.WaitForExit(5000)

    # 10c. (Q3T 5) a claim whose time lies in the future (the clock stepped back since it was made) with a dead owner is old: the start takes it over at once, it does not wait for the clock to catch up
    $futId = New-RunId; $futRd = "$root\run\$futId"
    New-Item -ItemType Directory -Force $futRd | Out-Null
    [IO.File]::WriteAllText("$futRd\claim", '999999 123456789')
    (Get-Item "$futRd\claim").CreationTimeUtc = [DateTime]::UtcNow.AddHours(3)
    $futOut = (Wait-Remote (Start-Ps $agentStart "`"$(New-StartVars $futId $false 'wip/two-starts' $seedSha)`"" $repo @{ MQ_TEST_REPO = $repo }) 90).Out
    $futEnded = Wait-Until { Test-Path "$futRd\exit" } 90
    Check "claim age (Q3T 5): a claim dated 3 h ahead whose owner is dead is taken over: RC-STARTED, the job file is written, the run ends ($($futOut.Trim()))" ($futOut -match 'RC-STARTED \d+' -and (Test-Path "$futRd\job.json") -and $futEnded)
    # 10d. (Q3T 6) a start whose own start time cannot be read writes an EMPTY claim (the age rule applies), not its pid alone (any process that holds the pid later would read as the owner)
    $unId = New-RunId; $unRd = "$root\run\$unId"
    [void](Wait-Remote (Start-Ps $agentStart "`"$(New-StartVars $unId $false 'wip/two-starts' $seedSha)`"" $repo @{ MQ_TEST_REPO = $repo; MQ_REMOTE_TEST_DIE_BEFORE_JOB_RENAME = '1'; MQ_REMOTE_TEST_CIM_UNREADABLE = '1' }) 90)
    Check 'claim owner (Q3T 6): the killed start whose start time was unreadable left a claim with no text at all (no pid alone)' ((Test-Path "$unRd\claim") -and (Get-Item "$unRd\claim").Length -eq 0 -and -not (Test-Path "$unRd\job.json"))

    # 10e. (Q3T 7) a hand -Stop that comes with the busy flag: the run was ended by the flag (`preempted`), and the stop comes while the runner is held after the command: 130 (not run again), not 3 (moved to
    # another machine). The runner is held for 8 s after the command (hook), so the stop lands between the command's end and the result.
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('--', 'ping', '-n', '60', $marker, '127.0.0.1') $repo @{ MQ_REMOTE_TEST_DELAY_AFTER_RUN_MS = 8000 }
    Check 'stop with busy (Q3T 7): the run is running' (Wait-Until { $d = & $watch; $d -and ((Get-Content "$($d.FullName)\state" -ErrorAction SilentlyContinue) -eq 'running') })
    $sbRd = (& $watch).FullName
    Set-Content "$root\busy" 'now'
    Check 'stop with busy (Q3T 7): the watchdog saw the flag and ended the command (preempted file, command took)' (Wait-Until { (Test-Path "$sbRd\preempted") -and (Read-File "$sbRd\log") -match 'command took' } 30)
    Remove-Item "$root\busy" -ErrorAction SilentlyContinue
    [void](Wait-Remote (Start-Remote @('-Stop', (Split-Path $sbRd -Leaf))) 60)
    $r = Wait-Remote $poller 60
    Check "stop with busy (Q3T 7): the run ends with 130 (stopped by hand), not 3 (preempted) (exit $($r.Code), infra: $(Read-File "$sbRd\infra"))" ($r.Code -eq 130 -and (Read-File "$sbRd\infra") -match 'stopped by hand')

    # 10f. (Q4T L1) a stop that is NOT by hand lands while the run's own `limit` stands (the runner is held 25 s after the command): the run ends with 124 'time limit 4 s' (a job that hit its limit is never
    # run again), not 3 (a requeue). Nobody follows (the poller is killed): the runner's own limit ended the command, and the stop file is written by this test.
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('-Limit', '4', '-IdleLimit', '0', '-NoProgress', '0', '--', 'ping', '-n', '60', $marker, '127.0.0.1') $repo @{ MQ_REMOTE_TEST_DELAY_AFTER_RUN_MS = 25000 }
    Check 'limit then stop (Q4T L1): the run is running' (Wait-Until { $d = & $watch; $d -and ((Get-Content "$($d.FullName)\state" -ErrorAction SilentlyContinue) -eq 'running') })
    $slRd = (& $watch).FullName
    try { $poller.P.Kill() } catch { }
    Check 'limit then stop (Q4T L1): the runner ended the command at its limit (limit file) and is held' (Wait-Until { (Test-Path "$slRd\limit") -and (Read-File "$slRd\log") -match 'command took' } 60)
    [IO.File]::WriteAllText("$slRd\stop", 'stop')
    Check 'limit then stop (Q4T L1): the run ends' (Wait-Until { Test-Path "$slRd\exit" } 60)
    Check "limit then stop (Q4T L1): a stop that is not by hand while limit stands: exit 124 'time limit 4 s', not 3 (exit $(Read-File "$slRd\exit"), infra: $(Read-File "$slRd\infra"))" ((Read-File "$slRd\exit") -eq '124' -and (Read-File "$slRd\infra") -eq 'time limit 4 s')

} finally { Remove-Fixture }
Complete-Tests
