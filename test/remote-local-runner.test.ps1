# The runner's own rules: busy before the command starts, the process list that cannot be read, the prune against a live run, the job object, time limits.
#   powershell -NoProfile -File test\remote-local-runner.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    # 15. H-A: `busy now` written after the runner said "running" but before the command entered the Job Object (a pause is made right
    #     before the start): the kill is sticky, the command never runs on, and the watchdog keeps firing while the flag stands
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('--', 'ping', '-n', '30', $marker, '127.0.0.1') $repo @{ MQ_REMOTE_TEST_DELAY_BEFORE_RUN_MS = 4000 }
    Check 'busy before the start: the run says running (the command has not started yet)' (Wait-Until $running)
    $t0 = Get-Date
    Set-Content "$root\busy" 'now'
    $r = Wait-Remote $poller 45
    $secs = ((Get-Date) - $t0).TotalSeconds
    Remove-Item "$root\busy" -ErrorAction SilentlyContinue
    Check ("busy before the start: exit 3 within 10 s ({0:N1} s), not after the 30 s command" -f $secs) ($r.Code -eq 3 -and $secs -lt 10)
    Check 'busy before the start: the command never ran on' (Wait-Until { (Get-MarkedPings).Count -eq 0 } 10)

    # 16. M1: a runner that cannot read its own start time ends the run (exit 3, infrastructure) before it takes any lock; -Stop with
    #     the process list unreadable proves nothing: it writes `stop`, answers RC-FAIL and leaves locks and exit alone
    $rf = Join-Path $work 'res-unreadable.json'
    $r = Wait-Remote (Start-Remote @('-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ MQ_REMOTE_TEST_START_UNREADABLE = 1 })
    if (-not (Test-Path $rf)) { Write-Host "  no result file (exit $($r.Code)); the run printed:`n$($r.Out)" }
    $j = if (Test-Path $rf) { Get-Content $rf -Raw | ConvertFrom-Json }
    Check 'start unreadable: exit 3, infrastructure, the reason names the start time' ($r.Code -eq 3 -and $j.infra -eq $true -and $j.reason -match 'start time')
    Check 'start unreadable: no lock was taken, nothing left behind' ((@(Get-ChildItem "$root\lock", "$root\slot" -ErrorAction SilentlyContinue)).Count -eq 0)
    $victim = Start-Ping 60 "-l $mk6"
    $fake3 = '20260101-000003-abcd'
    New-Item -ItemType Directory -Force "$root\run\$fake3", "$root\slot\9" | Out-Null
    Set-Content "$root\run\$fake3\pid" "$($victim.Id) $(Get-StartTicks $victim.Id)"
    Set-Content "$root\slot\9\pid" "$($victim.Id) $(Get-StartTicks $victim.Id)"
    Set-Content "$root\run\$fake3\held" "$root\slot\9"
    $s = Wait-Remote (Start-Remote @('-Stop', $fake3) $repo @{ MQ_REMOTE_TEST_CIM_UNREADABLE = 1 })
    Check 'stop with the process list unreadable: RC-FAIL (infrastructure, exit 3), no exit file, the lock stays' ($s.Code -eq 3 -and $s.Out -match 'RC-FAIL' -and -not (Test-Path "$root\run\$fake3\exit") -and (Test-Path "$root\slot\9\pid") -and -not $victim.HasExited)
    Check 'stop with the process list unreadable: `stop` is written first (a live runner would stop itself)' (Test-Path "$root\run\$fake3\stop")
    $victim.Kill(); Remove-Item -Recurse -Force "$root\slot\9", "$root\run\$fake3" -ErrorAction SilentlyContinue

    # 17. M2: prune takes the worktree's lock before it deletes (a run that starts after the scan keeps its folder), renames the folder to
    #     .trash-* first (a folder with an open file is not touched), and clears leftover .trash-* every time
    $stale = "repo=$repoId`npath=c:\no\such\worktree`nclone=$cloneDir`nname=$wtName`n"
    [IO.File]::WriteAllText("$root\wt\$wtName\.mq-owner", $stale)
    $wf = Join-Path $work 'prune-go'; $pvars = Join-Path $work 'prune-vars.xml'; $pout = Join-Path $work 'prune-out.txt'
    Export-Clixml -Path $pvars -InputObject (Get-PruneVars 1)
    $pr = Start-Ps $agentCall "prune `"$pvars`" `"$pout`" 120" $repo @{ MQ_TEST_REPO = $repo; MQ_REMOTE_TEST_PRUNE_WAIT_FILE = $wf }
    Check 'prune lock: the scan is done and the delete waits (hook)' (Wait-Until { Test-Path "$wf.waiting" } 60)
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"Start-Sleep -Seconds 90"')
    Check 'prune lock: a run starts on that folder meanwhile' (Wait-Until $running)
    Set-Content $wf 'go'
    $pres = Wait-Remote $pr 60
    $pText = Read-File $pout
    Check 'prune lock: the folder of the run is untouched, its status is locked, nothing deleted' ($pres.Code -eq 0 -and (Test-Path "$root\wt\$wtName\.git") -and (Get-WtLine $pText $wtName) -match '\|locked\|0$')
    $id = Split-Path (& $watch).FullName -Leaf
    [void](Wait-Remote (Start-Remote @('-Stop', $id)))
    [void](Wait-Remote $poller 30)
    New-Item -ItemType Directory -Force "$root\wt\half", "$root\wt\.trash-left" | Out-Null
    Set-Content "$root\wt\half\a.txt" 'a'; Set-Content "$root\wt\half\b.txt" 'b'; Set-Content "$root\wt\.trash-left\c.txt" 'c'
    [IO.File]::WriteAllText("$root\wt\half\.mq-owner", "repo=$repoId`npath=c:\no\such\worktree`nclone=$cloneDir`nname=half`n")
    $openFile = [IO.File]::Open("$root\wt\half\a.txt", 'Open', 'Read', 'Read')
    # (rd writes to stderr for a file that is open: under the agent's 'Stop' that ended the whole prune)
    New-Item -ItemType Directory -Force "$root\wt\.trash-held" | Out-Null; Set-Content "$root\wt\.trash-held\h.txt" 'h'
    $openTrash = [IO.File]::Open("$root\wt\.trash-held\h.txt", 'Open', 'Read', 'Read')
    $pr1 = (Invoke-Agent $m 'prune' (Get-PruneVars 1) 120).Out
    Check 'prune trash: a leftover .trash-* that cannot be deleted does not end the prune (it stays, the prune ends RC-OK)' ((Test-Path "$root\wt\.trash-held\h.txt") -and $pr1 -match 'RC-OK pruned')
    Check 'prune rename: a folder with an open file inside is skipped whole (no half-deleted folder: both files stay)' ((Test-Path "$root\wt\half\a.txt") -and (Test-Path "$root\wt\half\b.txt") -and (Get-WtLine $pr1 'half') -match '\|stale\|0$')
    Check 'prune trash: a leftover .trash-* folder is removed and never listed as a worktree' (-not (Test-Path "$root\wt\.trash-left") -and $pr1 -notmatch 'trash')
    $openFile.Dispose(); $openTrash.Dispose()
    $pr2 = (Invoke-Agent $m 'prune' (Get-PruneVars 1) 120).Out
    Check 'prune rename: once nothing is open the folder goes, and no trash is left' (-not (Test-Path "$root\wt\half") -and (Get-WtLine $pr2 'half') -match '\|stale\|1$' -and @(Get-ChildItem "$root\wt" -Force -Filter '.trash-*' -ErrorAction SilentlyContinue).Count -eq 0)

    # 18. M4: the command starts INSIDE the Job Object: a child it spawns before the runner could have assigned it (a pause after the
    #     start makes the gap two seconds) is still in the job; -Stop ends both pings
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('--', 'cmd', '/c', "`"start /b ping -n 60 $marker 127.0.0.1 & ping -n 60 $marker 127.0.0.1`"") $repo @{ MQ_REMOTE_TEST_DELAY_AFTER_START_MS = 2000 }
    Check 'start gap: the run says running' (Wait-Until $running)
    Check 'start gap: both pings run (the command spawned a child at once)' (Wait-Until { (Get-MarkedPings).Count -ge 2 } 60)
    $id = Split-Path (& $watch).FullName -Leaf
    [void](Wait-Remote (Start-Remote @('-Stop', $id)))
    $r = Wait-Remote $poller 40
    Check 'start gap: after -Stop exit 130 and both pings are gone, also the one started before the runner could assign it' ($r.Code -eq 130 -and (Wait-Until { (Get-MarkedPings).Count -eq 0 } 10))
    # the fallback (suspended start, assign, resume) keeps the same promise
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('--', 'cmd', '/c', "`"start /b ping -n 60 $marker 127.0.0.1 & ping -n 60 $marker 127.0.0.1`"") $repo @{ MQ_REMOTE_TEST_FORCE_SUSPENDED = 1 }
    Check 'suspended start: the run says running' (Wait-Until $running)
    Check 'suspended start: both pings run' (Wait-Until { (Get-MarkedPings).Count -ge 2 } 60)
    $id = Split-Path (& $watch).FullName -Leaf
    [void](Wait-Remote (Start-Remote @('-Stop', $id)))
    $r = Wait-Remote $poller 40
    Check 'suspended start: after -Stop exit 130 and both pings are gone' ($r.Code -eq 130 -and (Wait-Until { (Get-MarkedPings).Count -eq 0 } 10))

    # 19. M5: the job object helper that cannot load or a job object that cannot be made is infrastructure (exit 3), not 127
    foreach ($hook in @(@('TYPE_LOAD_FAIL', 'job object helper'), @('JOB_CREATE_FAIL', 'job object'))) {
        $rf = Join-Path $work "res-$($hook[0]).json"
        $r = Wait-Remote (Start-Remote @('-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ "MQ_REMOTE_TEST_$($hook[0])" = 1 })
        $j = Get-Content $rf -Raw | ConvertFrom-Json
        Check "job object ($($hook[0])): exit 3, infrastructure, the reason says what failed" ($r.Code -eq 3 -and $j.infra -eq $true -and $j.reason -match $hook[1])
    }

    # 20. M6: the time limit starts when the command runs, not while the run waits for a slot; a run with no output for -NoProgress s stops
    $holder = Start-Ping 120 "-l $mk5"
    New-Item -ItemType Directory -Force "$root\slot\1" | Out-Null
    Set-Content "$root\slot\1\pid" "$($holder.Id)"      # a bare pid: alive as long as the process lives
    $rf = Join-Path $work 'res-wait.json'
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('-Limit', '5', '-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', '"Start-Sleep -Seconds 2; exit 0"')
    Check 'limit: the run waits for the slot' (Wait-Until { $d = & $watch; $d -and ((Get-Content "$($d.FullName)\state" -ErrorAction SilentlyContinue) -eq 'waiting-slot') })
    $tw = Get-Date
    Check 'limit: it has waited longer than the limit' (Wait-Until { ((Get-Date) - $tw).TotalSeconds -gt 7 } 30)
    Remove-Item -Recurse -Force "$root\slot\1" -ErrorAction SilentlyContinue; $holder.Kill()
    $r = Wait-Remote $poller 60
    Check 'limit: a 2 s command with -Limit 5 after 7+ s of slot wait: exit 0, not 124' ($r.Code -eq 0)
    $rf = Join-Path $work 'res-silent.json'
    $r = Wait-Remote (Start-Remote @('-NoProgress', '4', '-IdleLimit', '0', '-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', '"Write-Output hi; Start-Sleep -Seconds 60"')) 60
    $j = Get-Content $rf -Raw | ConvertFrom-Json
    Check 'no progress: with the hang rule off (-IdleLimit 0), a log that does not grow for -NoProgress s stops the run with 124 and says why' ($r.Code -eq 124 -and $j.code -eq 124 -and $j.infra -eq $false -and $j.reason -match 'no output')

    $r = Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 124"')) 60

} finally { Remove-Fixture }
Complete-Tests
