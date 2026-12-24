# The agent's calls: a retried `start`, run folders, corrupt job files, a full disk, prepare, the cleanup of leftover calls, the project config on the machine.
#   powershell -NoProfile -File test\remote-local-agent.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    [void](Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"')))      # the worktree's folder, its owner marker and repo.git

    Initialize-Seed
    # 15. a retried `start` (its first call is still waiting for the runner's pid; a test hook delays that pid by 5 s): one runner, one pid for both
    # answers (the agent claims the run id with an exclusive file, and the runner holds runner.lock for its life)
    $claimId = New-RunId; $claimRd = "$root\run\$claimId"
    $claimVars = New-StartVars $claimId $true
    $c1 = Start-Ps $agentStart "`"$claimVars`"" $repo @{ MQ_TEST_REPO = $repo }
    Check 'claim: the first start has taken the run id (its runner is still 5 s from writing its pid)' (Wait-Until { (Test-Path "$claimRd\claim") -and -not (Test-Path "$claimRd\pid") } 30)
    $c2 = Start-Ps $agentStart "`"$claimVars`"" $repo @{ MQ_TEST_REPO = $repo }
    $o1 = (Wait-Remote $c1 90).Out; $o2 = (Wait-Remote $c2 90).Out
    $p1 = if ($o1 -match 'RC-STARTED (\d+)') { $Matches[1] } else { '' }; $p2 = if ($o2 -match 'RC-STARTED (\d+)') { $Matches[1] } else { '' }
    $filePid = ((Read-File "$claimRd\pid") -split '\s+')[0]
    Check "claim: both starts answer with the same runner pid ($p1, $p2; the pid file says $filePid)" ($p1 -and $p1 -eq $p2 -and $p1 -eq $filePid)
    [void](Wait-Until { Test-Path "$claimRd\exit" } 60)
    $runLines = @((Read-File "$claimRd\log") -split "`n" | Where-Object { $_ -match "^remote: run $claimId on " })
    Check "claim: one runner only for the run id (log lines `"run $claimId on`": $($runLines.Count))" ($runLines.Count -eq 1)
    # MQ_REMOTE_RUN is the runner's own: a job file whose `env` names it (an old controller, a hand-made file; the controller refuses the name now) does not overwrite it. The ref is one the earlier runs pushed.
    $envRunId = New-RunId; $envRd = "$root\run\$envRunId"
    $realRef = 'wip/two-starts'
    $jt = New-JobFile $m ([ordered]@{ RunId = $envRunId; Worktree = "envrun-$envRunId"; Ref = $realRef; Commit = $seedSha; Command = @('powershell', '-NoProfile', '-Command', 'Write-Output ("RRUN=" + $env:MQ_REMOTE_RUN)'); RepoId = ''; OwnerPath = ''; Clone = '' })
    $jo = $jt | ConvertFrom-Json
    $jo | Add-Member -NotePropertyName env -NotePropertyValue ([pscustomobject]@{ MQ_REMOTE_RUN = 'not-the-run-id' }) -Force
    $envVars = Join-Path $work "start-vars-$envRunId.xml"
    Export-Clixml -Path $envVars -InputObject ([ordered]@{ RunId = $envRunId; JobB64 = (& $b64 ($jo | ConvertTo-Json -Depth 4)); RunnerB64 = (& $b64 (Get-RunnerText $m)); Interactive = 0 })
    $o3 = (Wait-Remote (Start-Ps $agentStart "`"$envVars`"" $repo @{ MQ_TEST_REPO = $repo }) 90).Out
    $envEnded = Wait-Until { Test-Path "$envRd\exit" } 90
    Check "MQ_REMOTE_RUN: a job file's env that names it does not win: the command sees its own run id (ref $realRef, ended $envEnded, start: $($o3.Trim()))" ($envEnded -and (Read-File "$envRd\log") -match "(?m)^RRUN=$([regex]::Escape($envRunId))\s*$" -and (Read-File "$envRd\log") -notmatch 'not-the-run-id')
    # Q11t: `polled` is written by the runner (at its start) and by the agent's `poll`; a collision ("being used by another process") ended the run as a runner error (exit 3, infrastructure)
    # before any lock. The runner is held 3 s before its pid; meanwhile this test opens `polled` for writing without sharing it, and keeps it open until 0.5 s after the pid appears: the runner's write is refused
    # for that long and must be tried again (Write-RunFile), the run ends with exit 0.
    $pollWatch = New-RunDirWatcher
    $pollRun = Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ MQ_REMOTE_TEST_DELAY_BEFORE_PID_MS = '3000' }
    $pollDir = $null; [void](Wait-Until { $script:pollDir = & $pollWatch; [bool]$script:pollDir } 60)
    $pollHeld = $null; $pollSawPid = $false
    if ($pollDir) {
        $pollHeld = New-Object IO.FileStream("$($pollDir.FullName)\polled", 'OpenOrCreate', 'Write', 'Read')
        try { $pollSawPid = Wait-Until { Test-Path "$($pollDir.FullName)\pid" } 30; Start-Sleep -Milliseconds 500 } finally { $pollHeld.Dispose() }
    }
    $pr = Wait-Remote $pollRun 90
    Check "polled (Q11t): the runner's write of polled is refused for 0.5 s after its pid (the file held open without sharing): the run still ends with exit 0, no `"cannot write the run folder`" (pid seen $pollSawPid, exit $($pr.Code))" ($pollDir -and $pollSawPid -and $pr.Code -eq 0 -and $pr.Out -notmatch 'cannot write the run folder')
    # two runs started close together, the first one's runner 5 s from writing its pid: each has its own copy of runner.ps1 (a shared file that every
    # start rewrites meets a sharing violation while another runner's powershell.exe reads it), and both runs end with exit 0
    $twoA = New-RunId; $twoB = New-RunId; $twoRdA = "$root\run\$twoA"; $twoRdB = "$root\run\$twoB"
    $twoVarsA = New-StartVars $twoA $true 'wip/two-starts' $seedSha; $twoVarsB = New-StartVars $twoB $false 'wip/two-starts' $seedSha
    $twoPA = Start-Ps $agentStart "`"$twoVarsA`"" $repo @{ MQ_TEST_REPO = $repo }
    $twoPB = Start-Ps $agentStart "`"$twoVarsB`"" $repo @{ MQ_TEST_REPO = $repo }
    $twoOA = (Wait-Remote $twoPA 90).Out; $twoOB = (Wait-Remote $twoPB 90).Out
    [void](Wait-Until { (Test-Path "$twoRdA\exit") -and (Test-Path "$twoRdB\exit") } 60)
    Check "two starts: both answered RC-STARTED ($($twoOA.Trim()) | $($twoOB.Trim()))" ($twoOA -match 'RC-STARTED \d+' -and $twoOB -match 'RC-STARTED \d+')
    Check 'two starts: each run has its own runner copy under its run folder, none is shared in bin' ((Test-Path "$twoRdA\bin\runner.ps1") -and (Test-Path "$twoRdB\bin\runner.ps1") -and -not (Test-Path "$root\bin\runner.ps1"))
    Check "two starts: both runs end with exit 0 (A $((Read-File "$twoRdA\exit")), B $((Read-File "$twoRdB\exit")))" ((Read-File "$twoRdA\exit") -eq '0' -and (Read-File "$twoRdB\exit") -eq '0')

    # Q7 round 0, L2: a job.json that is torn or corrupt ends the run as infrastructure at once and makes no folder at the drive root (`\lock`)
    $rootLockBefore = Test-Path ([IO.Path]::GetPathRoot($root) + 'lock')
    foreach ($bad in @(@{ N = 'torn'; Json = '{"root": "C:\\mq-test", "worktree": ' }, @{ N = 'empty-fields'; Json = '{"runId":"x","command":["cmd"]}' }, @{ N = 'bad-worktree'; Json = '{"runId":"x","root":"C:\\mq-test-none","worktree":"..","ref":"wip/x","command":["cmd"]}' })) {
        $badId2 = New-RunId; $badRd2 = "$root\run\$badId2"
        $badFile = Join-Path $work "start-vars-$badId2.xml"
        Export-Clixml -Path $badFile -InputObject ([ordered]@{ RunId = $badId2; JobB64 = (& $b64 $bad.Json); RunnerB64 = (& $b64 (Get-RunnerText $m)); Interactive = 0 })
        [void](Wait-Remote (Start-Ps $agentStart "`"$badFile`"" $repo @{ MQ_TEST_REPO = $repo }) 90)
        [void](Wait-Until { Test-Path "$badRd2\exit" } 60)
        Check "corrupt job.json ($($bad.N)): the run ends at once with exit 3 and `runner error: job.json ...` (infrastructure), no lock is taken ($((Read-File "$badRd2\infra")))" ((Read-File "$badRd2\exit") -eq '3' -and (Read-File "$badRd2\infra") -match '^runner error: job\.json ' -and -not (Test-Path "$badRd2\held"))
    }
    Check 'corrupt job.json: no `lock` folder appeared at the root of the drive' ((Test-Path ([IO.Path]::GetPathRoot($root) + 'lock')) -eq $rootLockBefore)

    # Q7 round 0, M5: the run folder cannot be written (the test hook makes every write of a run file and of the log fail with "not enough space on the disk"):
    # the runner still ends the run: the reason says `disk full on <root>`, the exit file is there, it is 3
    $env:MQ_REMOTE_TEST_DISK_FULL = '1'
    try { $fullId = New-RunId; $fullJob = New-JobFile $m ([ordered]@{ RunId = $fullId; Worktree = "claim-$fullId"; Ref = 'wip/none'; Commit = ('0' * 40); Command = @('cmd', '/c', 'exit 0'); RepoId = ''; OwnerPath = ''; Clone = '' }) }
    finally { Remove-Item Env:MQ_REMOTE_TEST_DISK_FULL -ErrorAction SilentlyContinue }
    $fullFile = Join-Path $work "start-vars-$fullId.xml"; $fullRd = "$root\run\$fullId"
    Export-Clixml -Path $fullFile -InputObject ([ordered]@{ RunId = $fullId; JobB64 = (& $b64 $fullJob); RunnerB64 = (& $b64 (Get-RunnerText $m)); Interactive = 0 })
    [void](Wait-Remote (Start-Ps $agentStart "`"$fullFile`"" $repo @{ MQ_TEST_REPO = $repo }) 90)
    [void](Wait-Until { Test-Path "$fullRd\exit" } 60)
    Check "disk full: a runner that cannot write its run folder still writes the exit file (3) and the reason: `disk full on $root` ($((Read-File "$fullRd\infra")))" ((Read-File "$fullRd\exit") -eq '3' -and (Read-File "$fullRd\infra") -like "disk full on $root*")
    Check 'disk full: the log was cleared to make room (the one big file of a run), and the state says done' ((Read-File "$fullRd\state") -eq 'done')

    # Q7 round 0, M6: prepare closes the run folder of a runner that is gone (no `exit`, a dead pid, a heartbeat older than twice the poll limit), and leaves alone a
    # young one and one whose runner lives
    New-Item -ItemType Directory -Force "$root\run" | Out-Null
    $deadPid = 61000; while (Alive $deadPid) { $deadPid++ }
    $mkRun = {
        param([string]$id, [string]$pidText, [int]$hbAgeSec)
        $d = "$root\run\$id"; New-Item -ItemType Directory -Force $d | Out-Null
        Set-Content "$d\pid" $pidText; Set-Content "$d\job.json" '{"pollLimit":300}'; Set-Content "$d\log" 'x'; Set-Content "$d\heartbeat" '1'
        (Get-Item "$d\heartbeat").LastWriteTimeUtc = [DateTime]::UtcNow.AddSeconds(-$hbAgeSec); $d
    }
    $fxDead = & $mkRun '20260101-000001-aaaa' "$deadPid 123" 2000
    $fxYoung = & $mkRun '20260101-000002-aaaa' "$deadPid 123" 100
    $sleeper = Join-Path $work 'sleeper.ps1'; Set-Content $sleeper 'param([string]$RunDir); Start-Sleep -Seconds 120'
    $fxLiveDir = "$root\run\20260101-000003-aaaa"
    $livePs = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', "-NoProfile -File `"$sleeper`" -RunDir `"$fxLiveDir`""
    $livePs.UseShellExecute = $false; $livePs.CreateNoWindow = $true
    $liveP = [Diagnostics.Process]::Start($livePs); [void]$started.Add($liveP)
    $fxLive = & $mkRun '20260101-000003-aaaa' "$($liveP.Id) $(Get-StartTicks $liveP.Id)" 2000
    $r6 = Invoke-Agent $m 'prepare' ([ordered]@{ Interactive = 0 }) 120
    Check "prepare (M6): the run of a runner that is gone and silent for twice the poll limit is closed: exit 3, `runner gone`, its log says so ($((Read-File "$fxDead\infra")))" ($r6.Code -eq 0 -and (Read-File "$fxDead\exit") -eq '3' -and (Read-File "$fxDead\infra") -eq 'runner gone (machine restarted or runner killed)' -and (Read-File "$fxDead\log") -match 'runner is gone')
    Check 'prepare (M6): a run with a young heartbeat is left alone (its runner may be starting), and so is one whose runner lives, whatever its heartbeat says' (-not (Test-Path "$fxYoung\exit") -and -not (Test-Path "$fxLive\exit"))
    try { $liveP.Kill() } catch { }
    # a `stop` that stands before the runner begins: it ends at once with exit 3 and does no work
    $preId = New-RunId; $preRd = "$root\run\$preId"
    New-Item -ItemType Directory -Force $preRd | Out-Null; Set-Content "$preRd\stop" 'stop'
    $pre = Start-Ps $agentStart "`"$(New-StartVars $preId $false)`"" $repo @{ MQ_TEST_REPO = $repo }
    [void](Wait-Remote $pre 90); [void](Wait-Until { Test-Path "$preRd\exit" } 60)
    Check 'stop before the runner begins: exit 3, infra says stopped, no lock taken, the command never ran' ((Read-File "$preRd\exit") -eq '3' -and (Read-File "$preRd\infra") -match 'stopped by -Stop' -and -not ((Read-File "$preRd\log") -match "run $preId on") -and -not (Test-Path "$preRd\held"))

    # 16. an agent call ends itself (a Windows worker leaked about 10 sshd + powershell pairs a minute, 2026-12-13: a client that died left its call
    #     waiting for stdin or for its child, and sshd keeps a session until its child exits). The bootstrap process stands for the call there.
    function Start-Boot([string]$b64, [switch]$NoRead) {     # -NoRead: nobody reads its output (a pipe that fills up)
        $psi = New-Object Diagnostics.ProcessStartInfo 'powershell', "-NoProfile -NonInteractive -OutputFormat Text -EncodedCommand $b64"
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $p = New-Object Diagnostics.Process; $p.StartInfo = $psi; Start-ProcessPlainStdin $p; [void]$started.Add($p)
        if ($NoRead) { return [pscustomobject]@{ P = $p; Out = $null; Err = $null } }
        [pscustomobject]@{ P = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
    }
    function Send-Boot($b, [string]$text) { $bytes = ConvertTo-CallBytes $m $text; $b.P.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length); $b.P.StandardInput.Close() }     # the script as a call sends it (gzip, base64, end mark), then the end of stdin
    # a) the client died while it wrote (stdin never closes): the bootstrap gives up after its read limit (3 s here) and exits 255; the old one waits for ever
    $new = Start-Boot (Get-BootB64 $false 3000)
    $old = Start-Boot (Get-BootB64 $false 3000 $true)
    foreach ($b in $new, $old) { $b.P.StandardInput.Write('Start-Sleep -Seconds 1; '); $b.P.StandardInput.Flush() }
    Check 'client died mid-write: the bounded bootstrap ends by itself within its limit, exit 255, and says why' ($new.P.WaitForExit(60000) -and $new.P.ExitCode -eq 255 -and $new.Err.Result -match 'no script on stdin within 3 s')
    Check 'client died mid-write (control): the old unbounded bootstrap is still waiting at that moment' (-not $old.P.HasExited)
    $old.P.Kill()
    # a2) the whole script arrived with its end mark but the end of stdin never does (seen on a Windows worker): the call runs at once
    $mark = Start-Boot (Get-BootB64 $false)
    $mb = ConvertTo-CallBytes $m 'Write-Output marked-ok'
    $mark.P.StandardInput.BaseStream.Write($mb, 0, $mb.Length); $mark.P.StandardInput.Flush()
    Check 'end mark: a script that ends with a NUL byte runs without the end of stdin, and exits' ($mark.P.WaitForExit(60000) -and $mark.P.ExitCode -eq 0 -and $mark.Out.Result -match 'marked-ok')
    # b) the client died while the agent script blocks on a child (a watchdog of 4 s is sent in front): the call and its child go, exit 124; a
    #    process the script started detached (a runner starts through Win32_Process.Create) is not touched
    $blocker = @'
$i = New-Object Diagnostics.ProcessStartInfo 'ping.exe', '-n 300 -l @@MK@@ 127.0.0.1'; $i.UseShellExecute = $false; $i.CreateNoWindow = $true
$kid = [Diagnostics.Process]::Start($i)
$r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = 'ping.exe -n 300 -l @@MK@@ 127.0.0.1' }
Write-Output "kid=$($kid.Id) detached=$($r.ProcessId)"; [Console]::Out.Flush()
$kid.WaitForExit()
'@.Replace('@@MK@@', "$mk")
    $wd = Start-Boot (Get-BootB64 $false)
    Send-Boot $wd ((Get-WatchdogText $m 4) + $blocker)
    $ended = $wd.P.WaitForExit(90000)
    $kidId = 0; $detId = 0
    if ($wd.Out.Result -match 'kid=(\d+) detached=(\d+)') { $kidId = [int]$Matches[1]; $detId = [int]$Matches[2] }
    if ($detId) { [void]$cimStarted.Add(@{ Id = $detId; Created = (Get-StartTicks $detId) }) }
    Check 'client died while the agent blocks: the watchdog ended the call (exit 124) within its limit' ($ended -and $wd.P.ExitCode -eq 124)
    Check 'client died while the agent blocks: the call''s child process is gone' ($kidId -gt 0 -and -not (Alive $kidId))
    Check 'client died while the agent blocks: a process started detached (as a runner is) is untouched' ($detId -gt 0 -and (Alive $detId))
    # b2) the walk of the tree cannot hold the exit back: a CIM call that hangs (a hook of the watchdog puts a 300 s sleep in its place) is given up after 25 s
    $env:MQ_TEST_DOG_CIM_HANG = '300'
    try { $hang = Start-Boot (Get-BootB64 $false) } finally { Remove-Item Env:MQ_TEST_DOG_CIM_HANG -ErrorAction SilentlyContinue }
    $hsw = [Diagnostics.Stopwatch]::StartNew()
    Send-Boot $hang ((Get-WatchdogText $m 3) + 'Start-Sleep -Seconds 600')
    $hended = $hang.P.WaitForExit(90000)
    Check "watchdog: a hanging CIM call does not hold the exit back (exit 124 after $([int]$hsw.Elapsed.TotalSeconds) s: the limit and at most 25 s)" ($hended -and $hang.P.ExitCode -eq 124 -and $hsw.Elapsed.TotalSeconds -lt 45)
    # b3) the exit does not wait for a writer either: the script fills stderr (1 MB into a pipe nobody reads) and blocks in the write
    $full = Start-Boot (Get-BootB64 $false) -NoRead
    $fsw = [Diagnostics.Stopwatch]::StartNew()
    Send-Boot $full ((Get-WatchdogText $m 3) + '[Console]::Error.Write(''x'' * 1048576); Start-Sleep -Seconds 600')
    $fended = $full.P.WaitForExit(90000)
    Check "watchdog: a call blocked writing to a full stderr pipe is ended (exit 124 after $([int]$fsw.Elapsed.TotalSeconds) s)" ($fended -and $full.P.ExitCode -eq 124 -and $fsw.Elapsed.TotalSeconds -lt 45)
    # c) a call that ends on its own is not held back by its watchdog (the second runspace must not keep the process alive)
    $quick = Start-Boot (Get-BootB64 $false)
    Send-Boot $quick ((Get-WatchdogText $m 600) + 'Write-Output quick')
    Check 'a call that finishes: ends at once (the watchdog of 600 s does not hold it), exit 0, its answer' ($quick.P.WaitForExit(60000) -and $quick.P.ExitCode -eq 0 -and $quick.Out.Result -match 'quick')
    # d) prepare and probe stop our own old leftovers and nothing else. A bootstrap of the test's own (a hook) stands for ours, so that no other
    #    session's live call on this machine can match; a leftover is a process with exactly that command line, in the real shape of a call:
    #    `powershell -c "powershell -NoProfile -NonInteractive -OutputFormat Text -EncodedCommand <b64>"`, the script on stdin.
    function New-TestBoot { [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes((Get-BootText $false 120000) + ";#test-$([Guid]::NewGuid().ToString('N'))")) }
    function Start-Leftover([string]$b64, [string]$script) {
        $psi = New-Object Diagnostics.ProcessStartInfo 'powershell', "-NoProfile -c `"powershell -NoProfile -NonInteractive -OutputFormat Text -EncodedCommand $b64`""
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $p = New-Object Diagnostics.Process; $p.StartInfo = $psi; Start-ProcessPlainStdin $p; [void]$started.Add($p)
        [void]$p.StandardOutput.ReadToEndAsync(); [void]$p.StandardError.ReadToEndAsync()
        $bytes = ConvertTo-CallBytes $m $script
        $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length); $p.StandardInput.Flush()
        $p
    }
    $pidFile = Join-Path $work 'leftover-pids.txt'
    $ubA = New-TestBoot; $ubB = New-TestBoot
    # A: starts a ping child (Process.Start: it is a descendant, must die with the call) and one through Win32_Process.Create (parent: the WMI
    #    service, as a runner's is: must live), then blocks. B: only blocks; the test lists it as a LONG call.
    $leftA = Start-Leftover $ubA (@'
$i = New-Object Diagnostics.ProcessStartInfo 'ping.exe', '-n 300 -l @@MK@@ 127.0.0.1'; $i.UseShellExecute = $false; $i.CreateNoWindow = $true
$kid = [Diagnostics.Process]::Start($i)
$r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = 'ping.exe -n 300 -l @@MK@@ 127.0.0.1' }
[IO.File]::WriteAllText('@@F@@', "$($kid.Id) $($r.ProcessId) $PID")
Start-Sleep -Seconds 600
'@.Replace('@@F@@', $pidFile).Replace('@@MK@@', "$mk"))
    $pidFileB = Join-Path $work 'leftover-b-pid.txt'
    $leftB = Start-Leftover $ubB ('[IO.File]::WriteAllText(''' + $pidFileB + ''', "$PID"); Start-Sleep -Seconds 600')
    $decoy = Start-Boot ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Start-Sleep -Seconds 120')))        # the shape of a call, another script
    Set-Content (Join-Path $work 'runner.ps1') 'param([string]$RunDir); Start-Sleep -Seconds 120'
    $fakeRunner = Start-CimProcess "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$(Join-Path $work 'runner.ps1')`" -RunDir `"$work\run1`""
    Check 'leftover cleanup (setup): the test''s leftovers run in the shape of a call, A has started its two pings' ((Wait-Until { Test-Path $pidFile } 60) -and (Wait-Until { Test-Path $pidFileB } 60) -and -not $leftA.HasExited -and -not $leftB.HasExited)
    # the shell (what Start-Leftover returns) is the parent; the bootstrap, which the cleanup names, is the powershell inside it
    $kidId = 0; $detId = 0; $bootA = 0; $bootB = [int](Read-File $pidFileB)
    if ((Read-File $pidFile) -match '^(\d+) (\d+) (\d+)$') { $kidId = [int]$Matches[1]; $detId = [int]$Matches[2]; $bootA = [int]$Matches[3] }
    if ($detId) { [void]$cimStarted.Add(@{ Id = $detId; Created = (Get-StartTicks $detId) }) }
    $env:MQ_REMOTE_TEST_BOOT_B64 = $ubA; $env:MQ_REMOTE_TEST_BOOT_LONG_B64 = $ubB
    try {
        $r = Invoke-Agent $m 'prepare' ([ordered]@{ Interactive = 0 }) 90
        Check 'leftover cleanup: a call younger than its limit (10 min short, 40 min long) is left alone' ($r.Code -eq 0 -and $r.Out -notmatch 'mq-cleanup' -and -not $leftA.HasExited -and -not $leftB.HasExited)
        # both are older than 2 s; the short limit is 1 s, the long one far away: only the short call (A) goes
        $env:MQ_REMOTE_TEST_STALE_SHORT_SEC = '1'; $env:MQ_REMOTE_TEST_STALE_LONG_SEC = '100000'
        [void](Wait-Until { ((Get-Date) - (Get-Process -Id $bootB).StartTime).TotalSeconds -gt 2 } 30)
        $r = Invoke-Agent $m 'prepare' ([ordered]@{ Interactive = 0 }) 90
        $logLine = (Read-File "$root\agent-cleanup.log") -split "`n" | Where-Object { $_ -match "pid $bootA " } | Select-Object -First 1
        Check "leftover cleanup: the old short call is stopped and logged (bootstrap pid $bootA); the call listed LONG is not (its limit is 100000 s)" ($r.Code -eq 0 -and $leftA.WaitForExit(20000) -and -not (Alive $bootA) -and $r.Out -match "mq-cleanup: stopped leftover agent call pid $bootA " -and $logLine -and -not $leftB.HasExited -and (Alive $bootB) -and $r.Out -notmatch "pid $bootB ")
        $nProc = if ("$logLine" -match '(\d+) processes\)') { [int]$Matches[1] } else { 0 }
        Check "leftover cleanup: it stopped the call, its ping and the shell that started it ($nProc processes; a conhost may count)" ($nProc -ge 3 -and $nProc -le 5)
        Check 'leftover cleanup: the ping the call started is gone' ($kidId -gt 0 -and -not (Alive $kidId))
        Check 'leftover cleanup: the ping started through Win32_Process.Create (as a runner is), a fake runner and a powershell of the same shape with another script are spared' ($detId -gt 0 -and (Alive $detId) -and (Alive $fakeRunner) -and -not $decoy.P.HasExited -and $r.Out -match 'RC-OK busy=')
        # a long call goes by its own limit; probe runs the cleanup too
        $env:MQ_REMOTE_TEST_STALE_LONG_SEC = '1'
        $r = Invoke-Agent $m 'probe' @{ Channel = 'stable' } 90
        Check 'leftover cleanup: probe stops the old long call by the long limit, and still spares the runner and the decoy' ($r.Code -eq 0 -and $leftB.WaitForExit(20000) -and -not (Alive $bootB) -and $r.Out -match "mq-cleanup: stopped leftover agent call pid $bootB " -and (Alive $detId) -and (Alive $fakeRunner) -and -not $decoy.P.HasExited)
        $r = Invoke-Agent $m 'probe' @{ Channel = 'stable' } 90
        Check 'leftover cleanup: and then finds nothing more to stop' ($r.Code -eq 0 -and $r.Out -notmatch 'mq-cleanup')
    } finally {
        Remove-Item Env:MQ_REMOTE_TEST_BOOT_B64, Env:MQ_REMOTE_TEST_BOOT_LONG_B64, Env:MQ_REMOTE_TEST_STALE_SHORT_SEC, Env:MQ_REMOTE_TEST_STALE_LONG_SEC -ErrorAction SilentlyContinue
    }
    # 22. the project config reaches the transport: `Prefix` names the owner marker, the machine's `Env` and `PathAppend` reach the command (the job's own
    #     -Env wins), `SyncDenyPath` and `SyncMaxMb` extend the sync guard
    Write-TestFile (Join-Path $mhome 'machines\local.psd1') "@{ Alias = 'local'; Os = 'windows'; Root = '$root'; MaxJobs = 1; Transport = 'local'; Env = @{ RC_MACHINE_VAR = 'from-machine'; RC_BOTH = 'machine' }; PathAppend = @('%TEMP%\mq-path-test') }"
    $r = Wait-Remote (Start-Remote @('-Env', 'RC_BOTH=job', '--', 'powershell', '-NoProfile', '-Command', '"Write-Output (''mv='' + $env:RC_MACHINE_VAR); Write-Output (''both='' + $env:RC_BOTH); Write-Output (''path='' + ($env:PATH -split '';'' | Select-Object -Last 1))"') $repo $pv)
    Check "machine config: the machine's Env reaches the command, the job's own -Env wins over it (got: $($r.Out -replace "`r?`n", ' / '))" ($r.Code -eq 0 -and $r.Out -match 'mv=from-machine' -and $r.Out -match 'both=job')
    Check 'machine config: PathAppend is appended to PATH on the machine, %TEMP% expanded there' ($r.Out -match [regex]::Escape("path=$env:TEMP\mq-path-test"))
    Check 'prefix: the project''s Prefix names the owner marker the runner writes (.zz-owner)' ((Read-File "$root\wt\$wtName\.zz-owner") -match "repo=$repoId" -and (Read-File "$root\wt\$wtName\.zz-owner") -match "(?m)^name=$([regex]::Escape($wtName))$")
    # a bad prefix is refused by the agent (RC-FAIL, exit 3) and by the runner (infrastructure, before any lock); the controller refuses it first
    $bp = Invoke-Agent $m 'poll' ([ordered]@{ RunId = '20260101-000009-abcd'; Offset = '0'; MQ_PREFIX = 'a b' })
    Check 'prefix: the agent refuses a prefix with a character outside letters, digits, _ and - (RC-FAIL bad prefix, exit 3)' ($bp.Code -eq 3 -and $bp.Out -match 'RC-FAIL bad prefix')
    $badId = New-RunId; $badRd = "$root\run\$badId"
    $jbad = (New-JobFile $m ([ordered]@{ RunId = $badId; Worktree = "claim-$badId"; Ref = 'wip/none'; Commit = ('0' * 40); Command = @('cmd', '/c', 'exit 0'); RepoId = ''; OwnerPath = ''; Clone = '' })) | ConvertFrom-Json
    $jbad.prefix = 'a b'
    $badVars = Join-Path $work "start-vars-$badId.xml"
    Export-Clixml -Path $badVars -InputObject ([ordered]@{ RunId = $badId; JobB64 = (& $b64 ($jbad | ConvertTo-Json -Depth 4)); RunnerB64 = (& $b64 (Get-RunnerText $m)); Interactive = 0 })
    [void](Wait-Remote (Start-Ps $agentStart "`"$badVars`"" $repo @{ MQ_TEST_REPO = $repo }) 90)
    [void](Wait-Until { Test-Path "$badRd\exit" } 60)
    Check 'prefix: a runner given a bad prefix ends the run at once with exit 3 and says why (infrastructure), no lock taken' ((Read-File "$badRd\exit") -eq '3' -and (Read-File "$badRd\infra") -match 'bad prefix' -and -not (Test-Path "$badRd\held"))
    $scratch = Join-Path $work 'scratch'; New-Item -ItemType Directory $scratch | Out-Null
    git -C $scratch init -q; Set-Content "$scratch\a.txt" 'a'; git -C $scratch add -A | Out-Null; git -C $scratch -c user.name=t -c user.email=t@t commit -q -m init
    $dry = @('-DryRun', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"')
    $secretFile = Join-Path $scratch 'my-secret.txt'
    Set-Content $secretFile 'k'
    $r = Wait-Remote (Start-Remote $dry $scratch $pv)
    Check "sync guard: the project's SyncDenyPath (*secret*) refuses an untracked file, exit 1, named" ($r.Code -eq 1 -and $r.Out -match 'my-secret\.txt' -and $r.Out -match 'matches \*secret\*')
    $r = Wait-Remote (Start-Remote (@('-AllowUntracked', '*secret*') + $dry) $scratch $pv)
    Check 'sync guard: -AllowUntracked still lets it through' ($r.Code -eq 0 -and $r.Out -match 'sync commit')
    Remove-Item $secretFile
    $fs = [IO.File]::Create("$scratch\three.bin"); $fs.SetLength(3MB); $fs.Dispose()
    $r = Wait-Remote (Start-Remote $dry $scratch $pv)
    Check 'sync guard: the project''s SyncMaxMb (2) is the size limit, not 20' ($r.Code -eq 1 -and $r.Out -match 'three\.bin' -and $r.Out -match 'over 2 MB')
    Remove-Item "$scratch\three.bin"
    # the probe through the command: no Toolchain named = no toolchain compared; a Toolchain no worker has is refused (permanent) in the printed line
    $r = Wait-Remote (Start-Remote @('-Probe', '-ProbeItems', 'msvc') $repo @{}) 120
    Check "probe: with no Toolchain in the project config nothing is compared and no rustc line is asked for (exit $($r.Code))" ($r.Code -eq 0 -and $r.Out -match '(?m)^local\s+ok ' -and $r.Out -match 'toolchain not checked' -and $r.Out -match 'msvc (yes|no)')
    Write-TestFile (Join-Path $work 'tc.psd1') "@{ Name = 'tp'; Toolchain = 'no-such-toolchain-xyz' }"
    $r = Wait-Remote (Start-Remote @('-Probe') $repo @{ MQ_PROJECT_CONFIG = (Join-Path $work 'tc.psd1') }) 120
    Check "probe: a Toolchain the worker does not have is reported as missing (exit $($r.Code))" ($r.Code -eq 0 -and $r.Out -match "toolchain 'no-such-toolchain-xyz' missing")

} finally { Remove-Fixture }
Complete-Tests
