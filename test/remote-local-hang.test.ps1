# The hang rule, the runner's time limit, a stop by hand, a lost heartbeat and the bounds of `syncing`.
#   powershell -NoProfile -File test\remote-local-hang.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    [void](Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"')))      # the worktree's folder, its owner marker and repo.git

    # 20b. the hang rule (the runner's own watchdog, on the Job Object's CPU counter), the runner's own time limit, and a stop by hand.
    # The idle command is `ping`: it prints a line a second (so the log keeps growing: output is not progress) and uses no CPU.
    $rf = Join-Path $work 'res-hung.json'
    $watch = New-RunDirWatcher
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Wait-Remote (Start-Remote @('-IdleLimit', '6', '-IdleCpu', '1', '-ResultFile', "`"$rf`"", '--', 'ping.exe', '-n', '120', '-l', "$mk1", '127.0.0.1')) 90
    $hungSecs = $sw.Elapsed.TotalSeconds
    $j = Get-Content $rf -Raw | ConvertFrom-Json
    $hungRun = & $watch
    Check "hung: a command whose tree uses no CPU for -IdleLimit s is ended: exit 124, not infrastructure, reason 'hung: no CPU for N s (tree: ping ...)' (exit $($r.Code), $([int]$hungSecs) s)" ($r.Code -eq 124 -and $j.code -eq 124 -and $j.infra -eq $false -and $j.reason -match '^hung: no CPU for \d+ s \(tree: .*ping\.?e?x?e? \d+ ' -and $hungSecs -lt 45)
    Check 'hung: its output did not count as progress (the ping printed a line a second, and -NoProgress is ignored with the hang rule on: the CPU rule ended it)' ($r.Out -match 'Reply from 127\.0\.0\.1' -and $r.Out -match 'hung: no CPU for')
    Check 'hung: the run folder says so (a `hung` file, exit 124, the reason in `infra`, state done) and no stop was involved' ((Test-Path "$($hungRun.FullName)\hung") -and (Read-File "$($hungRun.FullName)\exit") -eq '124' -and (Read-File "$($hungRun.FullName)\infra") -match '^hung: no CPU for' -and (Read-File "$($hungRun.FullName)\state") -eq 'done' -and -not (Test-Path "$($hungRun.FullName)\stop"))
    Check 'hung: the tree was ended by pid (no ping of this case is left) and the slot and lock are free' ((Wait-Until { (Get-Pings $mk1).Count -eq 0 } 15) -and @(Get-ChildItem "$root\lock", "$root\slot" -ErrorAction SilentlyContinue).Count -eq 0)

    # a command that uses CPU is left alone, and so is a SILENT one: it spins with no output (-NoProgress 5 is given and must be ignored while the hang rule is on) until the test
    # makes the go file. The test does that only after the run has gone a whole window (5 s), two ticks (2 s each) and the 5 s of -NoProgress with the spin in it and nothing ended it.
    $go = Join-Path $work 'spin-go'; $up = Join-Path $work 'spin-up'
    $spin = Join-Path $work 'spin.ps1'
    Set-Content $spin '[IO.File]::WriteAllText($args[0], "up"); while (-not [IO.File]::Exists($args[1])) { $x = 1 + 1 }; Write-Output spun'
    $sp = Start-Remote @('-IdleLimit', '5', '-IdleCpu', '1', '-NoProgress', '5', '--', 'powershell', '-NoProfile', '-File', "`"$spin`"", "`"$up`"", "`"$go`"")
    $spinning = Wait-Until { Test-Path $up } 90
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($spinning -and $sw.Elapsed.TotalSeconds -lt 10 -and -not $sp.P.HasExited) { Start-Sleep -Milliseconds 200 }
    $stillRunning = -not $sp.P.HasExited
    Set-Content $go 'go'
    $r = Wait-Remote $sp 90
    Check "hung: a silent command that spins for a whole window, two ticks and -NoProgress 5 s is neither hung nor stopped for silence (output is not progress, and -NoProgress is ignored with the rule on): exit 0 (exit $($r.Code))" ($spinning -and $stillRunning -and $r.Code -eq 0 -and $r.Out -match 'spun' -and $r.Out -notmatch 'hung|no output')
    $r = Wait-Remote (Start-Remote @('-IdleLimit', '0', '--', 'ping.exe', '-n', '12', '-l', "$mk3", '127.0.0.1')) 90
    Check '-IdleLimit 0 turns the rule off: an idle command that ends by itself keeps its exit code 0' ($r.Code -eq 0 -and $r.Out -notmatch 'hung')
    # the runner's own time limit: the poller is killed, so nobody but the runner can end it
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('-Limit', '15', '-IdleLimit', '0', '-NoProgress', '0', '--', 'ping.exe', '-n', '120', '-l', "$mk4", '127.0.0.1')
    $lrd = Wait-Running $watch $mk4
    Check 'runner limit: the command runs' ([bool]$lrd)
    try { $poller.P.Kill() } catch { }
    Check 'runner limit: with no poller the runner ends the command itself at the limit (exit 124, reason `time limit 15 s`, no stop file)' (Wait-Until { Test-Path "$lrd\exit" } 90)
    Check "runner limit: the exit file says 124 and the infra file 'time limit 15 s'" ((Read-File "$lrd\exit") -eq '124' -and (Read-File "$lrd\infra") -eq 'time limit 15 s' -and (Test-Path "$lrd\limit") -and -not (Test-Path "$lrd\stop"))
    $rf = Join-Path $work 'res-attach-limit.json'
    $r = Wait-Remote (Start-Remote @('-Attach', (Split-Path $lrd -Leaf), '-ResultFile', "`"$rf`"")) 60
    $j = Get-Content $rf -Raw | ConvertFrom-Json
    Check 'runner limit: -Attach of that run reads 124, not infrastructure, with the reason' ($r.Code -eq 124 -and $j.infra -eq $false -and $j.reason -eq 'time limit 15 s')
    Check 'runner limit: the ping is gone' (Wait-Until { (Get-Pings $mk4).Count -eq 0 } 15)
    # a stop by hand: exit 130, not infrastructure, with its own reason; the follower says so
    $rf = Join-Path $work 'res-hand.json'
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('-ResultFile', "`"$rf`"", '--', 'ping.exe', '-n', '120', '-l', "$mk5", '127.0.0.1')
    $hrd = Wait-Running $watch $mk5
    Check 'stop by hand: the command runs' ([bool]$hrd)
    $st = Wait-Remote (Start-Remote @('-Stop', (Split-Path $hrd -Leaf))) 60
    $r = Wait-Remote $poller 60
    $j = Get-Content $rf -Raw | ConvertFrom-Json
    Check "stop by hand: remote.ps1 -Stop ends it and the follower reads exit 130, not infrastructure, reason 'stopped by hand: -Stop' (follower exit $($r.Code), -Stop exit $($st.Code))" ($st.Code -eq 0 -and $r.Code -eq 130 -and $j.code -eq 130 -and $j.infra -eq $false -and $j.reason -eq 'stopped by hand: -Stop' -and (Read-File "$hrd\stop") -eq 'hand')

    Check 'stop by hand: the ping is gone' (Wait-Until { (Get-Pings $mk5).Count -eq 0 } 15)

} finally { Remove-Fixture }
Complete-Tests
