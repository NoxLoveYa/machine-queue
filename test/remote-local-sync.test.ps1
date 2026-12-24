# A lost heartbeat and the bounds of `syncing`: the sync's calls that hang, the watchdog's part, and the hang rule there.
#   powershell -NoProfile -File test\remote-local-sync.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    [void](Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"')))      # the worktree's folder, its owner marker and repo.git

    # H-A 7: a runner that lost its heartbeat thread (also its watchdog: limit, hang rule, busy flag, nobody polling) bounds nothing. The poller that sees the heartbeat go
    # stale (5 s here, 30 s in production) stops the run before it gives it up for a retry elsewhere: `stop` kills the runner by pid and its Job Object takes the command's tree
    # with it. The hook ends the heartbeat thread once the command runs.
    $rf = Join-Path $work 'res-lost-heartbeat.json'
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('-IdleLimit', '0', '-ResultFile', "`"$rf`"", '--', 'ping.exe', '-n', '120', '-l', "$mk8", '127.0.0.1') $repo @{ MQ_REMOTE_TEST_STOP_HEARTBEAT = 1; MQ_REMOTE_STALE_SECONDS = 5 }
    $lhd = Wait-Running $watch $mk8
    Check 'lost heartbeat: the command runs' ([bool]$lhd)
    [void](Wait-Until { @(Get-Pings $mk8).Count -ge 1 } 20); $pingBefore = @(Get-Pings $mk8).Count
    $r = Wait-Remote $poller 90
    $j = if (Test-Path $rf) { Get-Content $rf -Raw | ConvertFrom-Json } else { [pscustomobject]@{ infra = $false; reason = '(no result file)' } }
    Check "lost heartbeat: the poller gives the run up as infrastructure (exit 3, reason 'runner heartbeat lost') and says it stops the run (exit $($r.Code))" ($r.Code -eq 3 -and $j.infra -eq $true -and $j.reason -match 'runner heartbeat lost' -and $r.Out -match 'stopping run')
    Check "lost heartbeat: the command's ping was running before ($pingBefore) and is gone after the poller returned (the run was stopped, not left to run for 120 s)" ($pingBefore -ge 1 -and (Wait-Until { (Get-Pings $mk8).Count -eq 0 } 15))
    Check 'lost heartbeat: the run folder has the stop file and an exit' ((Test-Path "$lhd\stop") -and (Wait-Until { Test-Path "$lhd\exit" } 15))

    # H-A 8: `syncing` has no bound of its own (a hung git fetch or checkout, a hung process list in the leftover cleanup): a poller that sees the run stay in it for over the
    # sync limit (600 s; 4 s here) stops it and gives it up as infrastructure. The hook makes the runner sleep in `syncing`; the command must never start.
    $rf = Join-Path $work 'res-sync.json'
    $watch = New-RunDirWatcher
    $r = Wait-Remote (Start-Remote @('-IdleLimit', '0', '-ResultFile', "`"$rf`"", '--', 'ping.exe', '-n', '5', '-l', "$mk9", '127.0.0.1') $repo @{ MQ_REMOTE_TEST_DELAY_IN_SYNC_MS = 120000; MQ_REMOTE_SYNC_LIMIT = 4 }) 90
    $j = if (Test-Path $rf) { Get-Content $rf -Raw | ConvertFrom-Json } else { [pscustomobject]@{ infra = $false; reason = '(no result file)' } }
    $srd = & $watch
    Check "sync bound: a run that stays in syncing past the limit is stopped and given up as infrastructure (exit 3, reason names 'syncing') (exit $($r.Code))" ($r.Code -eq 3 -and $j.infra -eq $true -and $j.reason -match 'stayed in syncing' -and $r.Out -match 'syncing on .* for over 4 s')
    Check 'sync bound: the runner was stopped (a stop file, an exit file 3), no lock or slot is left and the command never ran' ($srd -and (Test-Path "$($srd.FullName)\stop") -and (Wait-Until { (Read-File "$($srd.FullName)\exit") -eq '3' } 15) -and (Wait-Until { @(Get-ChildItem "$root\lock", "$root\slot" -ErrorAction SilentlyContinue).Count -eq 0 } 15) -and (Get-Pings $mk9).Count -eq 0)

    # H-A 8, second case: the hook starts a child during the sync (a ping, run like a sync's git call, in the runner's sync job object), as a hung git would. The stop by pid ends the runner and
    # the job object takes the child with it: before, only the runner went and a hung git stayed (with its `index.lock`). (The stale index.lock such a git leaves: test\remote-local-stale-lock.test.ps1.)
    $rf = Join-Path $work 'res-sync-child.json'
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('-IdleLimit', '0', '-ResultFile', "`"$rf`"", '--', 'ping.exe', '-n', '5', '-l', "$mk9", '127.0.0.1') $repo @{ MQ_REMOTE_TEST_SYNC_CHILD = $mk10; MQ_REMOTE_SYNC_LIMIT = 8 }
    $sync1 = Wait-Until { @(Get-Pings $mk10).Count -ge 1 } 30
    $r = Wait-Remote $poller 90
    $srd = & $watch
    Check "sync child: the hook's ping ran during the sync ($sync1) and the poller gave the run up as infrastructure after the sync limit (exit $($r.Code))" ($sync1 -and $r.Code -eq 3 -and $r.Out -match 'syncing on .* for over 8 s')
    Check 'sync child: the stop took the runner AND its child: no ping of the case is left, the command never ran' ((Wait-Until { (Get-Pings $mk10).Count -eq 0 } 15) -and (Get-Pings $mk9).Count -eq 0 -and $srd -and (Test-Path "$($srd.FullName)\stop"))

    # H-A 8, third case: the sync's calls whose stdout the runner reads (ls-files, rev-parse in Sync-Submodules) run in the sync job too (MqJob.RunSyncCapture). The hook starts a hung child through the
    # same function; the stop by pid must take it with the runner.
    $rf = Join-Path $work 'res-sync-capture.json'
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('-IdleLimit', '0', '-ResultFile', "`"$rf`"", '--', 'ping.exe', '-n', '5', '-l', "$mk9", '127.0.0.1') $repo @{ MQ_REMOTE_TEST_SYNC_CAPTURE_CHILD = $mk10; MQ_REMOTE_SYNC_LIMIT = 8 }
    $cap1 = Wait-Until { @(Get-Pings $mk10).Count -ge 1 } 30
    $r = Wait-Remote $poller 90
    $srd = & $watch
    Check "sync capture: the hook's captured ping ran during the sync ($cap1) and the poller gave the run up as infrastructure after the sync limit (exit $($r.Code))" ($cap1 -and $r.Code -eq 3 -and $r.Out -match 'syncing on .* for over 8 s')
    Check 'sync capture: the stop took the runner AND the captured child (no ping of the case is left), the command never ran' ((Wait-Until { (Get-Pings $mk10).Count -eq 0 } 15) -and (Get-Pings $mk9).Count -eq 0 -and $srd -and (Test-Path "$($srd.FullName)\stop"))

    # The watchdog's own part in `syncing`: the busy flag (or a stop, or nobody polling) ends the sync's hung call at once instead of leaving it to the poller's sync limit (600 s here: the
    # run's default); the runner's next call then ends the run (exit 3, infrastructure, preempted).
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('-IdleLimit', '0', '--', 'ping.exe', '-n', '5', '-l', "$mk9", '127.0.0.1') $repo @{ MQ_REMOTE_TEST_SYNC_CHILD = $mk10 }
    $syb = Wait-Until { @(Get-Pings $mk10).Count -ge 1 } 30
    $t0 = Get-Date
    Set-Content "$root\busy" 'now'
    # (the flag goes the moment the watchdog has ended the hung call, before the runner's next look: `preempted` is sticky, a run it ended is not given back to a flag that is gone)
    $gone10 = Wait-Until { (Get-Pings $mk10).Count -eq 0 } 40
    Remove-Item "$root\busy" -ErrorAction SilentlyContinue
    $r = Wait-Remote $poller 60
    $secs = ((Get-Date) - $t0).TotalSeconds
    $srd = & $watch
    Check ("busy while syncing: the watchdog ended the hung call, the run ends with exit 3 (infrastructure, preempted) in {0:N1} s, the command never ran (hung call seen $syb, exit $($r.Code))" -f $secs) ($syb -and $r.Code -eq 3 -and $secs -lt 40 -and $srd -and (Read-File "$($srd.FullName)\infra") -match 'preempted' -and (Test-Path "$($srd.FullName)\preempted") -and (Get-Pings $mk9).Count -eq 0)
    Check 'busy while syncing: the hung call is gone' ($gone10 -and (Wait-Until { (Get-Pings $mk10).Count -eq 0 } 15))

    # M1 (round 2): the sync's own git call hangs (a `reference-transaction` hook that never ends, in the worktree's folder) and the watchdog ends it for a hand -Stop, the busy flag or nobody
    # polling. The call then fails; the run says WHY it was ended (130 stopped by hand, preempted, no poller), never "runner error: git fetch failed" (exit 3: a hand stop was retried elsewhere).
    $hz = "$(600 + (Get-Random -Maximum 300)).$PID"; $hookF = "$root\wt\$wtName\.git\hooks\reference-transaction"; $hookMark = Join-Path $work 'sync-hook-ran'; $ranMark = Join-Path $work 'sync-hook-command-ran'
    function Get-HookSleeps { @(Get-CimInstance Win32_Process -Filter "Name='sleep.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match "\b$hz\b" }) }
    function Start-HungSync([hashtable]$vars = @{}) {
        Remove-Item $hookMark, $ranMark -ErrorAction SilentlyContinue
        $w = New-RunDirWatcher
        $p = Start-Remote @('-IdleLimit', '0', '--', 'powershell', '-NoProfile', '-Command', "`"Set-Content '$ranMark' x`"") $repo $vars
        [pscustomobject]@{ P = $p; Hung = (Wait-Until { Test-Path $hookMark } 60); Dir = (& $w) }
    }
    New-Item -ItemType Directory -Force (Split-Path $hookF) | Out-Null
    [IO.File]::WriteAllText($hookF, "#!/bin/sh`ntouch '$($hookMark.Replace('\', '/'))'`nexec sleep $hz`n")
    try {
        $hs = Start-HungSync
        $st = Wait-Remote (Start-Remote @('-Stop', "$($hs.Dir.Name)")) 60
        $r = Wait-Remote $hs.P 90
        $hd = $hs.Dir.FullName
        Check "hand stop while syncing: the hook hung the fetch ($($hs.Hung)), -Stop ends the run with exit 130 (follower $($r.Code), -Stop $($st.Code)), infra 'stopped by hand', never 'runner error'" ($hs.Hung -and $r.Code -eq 130 -and $st.Code -eq 0 -and (Read-File "$hd\exit") -eq '130' -and (Read-File "$hd\infra") -match '^stopped by hand' -and (Read-File "$hd\log") -notmatch 'runner error' -and -not (Test-Path $ranMark))
        Check 'hand stop while syncing: the hung hook is gone' (Wait-Until { (Get-HookSleeps).Count -eq 0 } 15)

        $hs = Start-HungSync
        Set-Content "$root\busy" 'now'
        $gone = Wait-Until { (Get-HookSleeps).Count -eq 0 } 40
        Remove-Item "$root\busy" -ErrorAction SilentlyContinue
        $r = Wait-Remote $hs.P 90
        $hd = $hs.Dir.FullName
        Check "busy while the fetch hangs: exit $($r.Code) (3), infra 'preempted', not 'runner error: git fetch failed' (hook ended: $gone)" ($hs.Hung -and $gone -and $r.Code -eq 3 -and (Read-File "$hd\infra") -match '^preempted' -and (Read-File "$hd\log") -notmatch 'runner error' -and -not (Test-Path $ranMark))

        $hs = Start-HungSync @{ MQ_REMOTE_POLL_LIMIT = 6 }
        try { $hs.P.P.Kill() } catch { }
        [void]$hs.P.P.WaitForExit(5000)
        $hd = $hs.Dir.FullName
        $ended = Wait-Until { Test-Path "$hd\exit" } 60
        Check "no poller while the fetch hangs: the run ends (exit 3) with 'no poller', not 'runner error: git fetch failed' ($ended)" ($hs.Hung -and $ended -and (Read-File "$hd\exit") -eq '3' -and (Read-File "$hd\infra") -match '^no poller' -and (Read-File "$hd\log") -notmatch 'runner error' -and -not (Test-Path $ranMark))
        Check 'no poller while the fetch hangs: the hung hook is gone' (Wait-Until { (Get-HookSleeps).Count -eq 0 } 15)
    } finally {
        Remove-Item $hookF -Force -ErrorAction SilentlyContinue
        Remove-Item "$root\busy" -ErrorAction SilentlyContinue
    }
} finally { Remove-Fixture }
Complete-Tests
