# The runner's watchdog thread, what the end of a command does, and -Env.
#   powershell -NoProfile -File test\remote-local-watchdog.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    # The runner's watchdog health: an error inside one pass of the watchdog loop is one WARNING line in the run's log and the thread goes on (the run is fine); a thread that
    # ENDS is not the run's good result: before the command starts the command does not start, and during it the result is given up (exit 3, infrastructure) with a loud line.
    $sleep6 = '"Start-Sleep -Seconds 6"'
    $rf = Join-Path $work 'res-wd-throw.json'
    $r = Wait-Remote (Start-Remote @('-IdleLimit', '0', '-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', $sleep6) $repo @{ MQ_REMOTE_TEST_WATCHDOG_THROW = 1 }) 90
    Check "watchdog health: an error in one pass is one WARNING in the log and the run goes on to its own exit 0 (exit $($r.Code))" ($r.Code -eq 0 -and ([regex]::Matches($r.Out, 'WARNING: the watchdog failed \(it goes on\): test hook: one error inside the watchdog loop')).Count -eq 1)
    $rf = Join-Path $work 'res-wd-during.json'
    $r = Wait-Remote (Start-Remote @('-IdleLimit', '0', '-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', $sleep6) $repo @{ MQ_REMOTE_TEST_WATCHDOG_EXIT = 2 }) 90
    $j = if (Test-Path $rf) { Get-Content $rf -Raw | ConvertFrom-Json } else { [pscustomobject]@{ infra = $false; reason = '(no result file)' } }
    Check "watchdog health: a thread that ended during the command fails the run loudly (exit 3, infrastructure, 'the watchdog thread stopped'), not exit 0 (exit $($r.Code))" ($r.Code -eq 3 -and $j.infra -eq $true -and $j.reason -match 'the watchdog thread stopped: .*test hook' -and $r.Out -match 'result is not trusted')
    $rf = Join-Path $work 'res-wd-before.json'; $wdMark = Join-Path $work 'wd-before-ran'
    Remove-Item $wdMark -ErrorAction SilentlyContinue
    $r = Wait-Remote (Start-Remote @('-IdleLimit', '0', '-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', "`"Set-Content '$wdMark' x`"") $repo @{ MQ_REMOTE_TEST_WATCHDOG_EXIT = 1 }) 90
    $j = if (Test-Path $rf) { Get-Content $rf -Raw | ConvertFrom-Json } else { [pscustomobject]@{ infra = $false; reason = '(no result file)' } }
    Check "watchdog health: a thread that ended before the command started stops the run there (exit 3, infrastructure) and the command never ran (exit $($r.Code))" ($r.Code -eq 3 -and $j.infra -eq $true -and $j.reason -match 'watchdog thread stopped before the command started' -and -not (Test-Path $wdMark))


    # 21. runner lows. The runner is held for 6 s after the command ended (hook), so what the end of the command did can be looked at.
    # a) a grandchild that does not hold the log pipe (ShellExecute does not inherit handles) is ended with the command, not at the runner's exit
    $lone = Join-Path $work 'lone-child.ps1'
    Set-Content $lone ('$i = New-Object Diagnostics.ProcessStartInfo "ping.exe", "-n 60 -l ' + $mk + ' 127.0.0.1"; $i.UseShellExecute = $true; $i.WindowStyle = "Hidden"; [void][Diagnostics.Process]::Start($i); Start-Sleep -Seconds 8; exit 0')
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('--', 'powershell', '-NoProfile', '-File', "`"$lone`"") $repo @{ MQ_REMOTE_TEST_DELAY_AFTER_RUN_MS = 6000 }
    Check 'detached grandchild: it runs while the command runs' (Wait-Until { @(Get-MarkedPings).Count -ge 1 } 60)
    $rd = (& $watch).FullName
    Check 'detached grandchild: the command ended' (Wait-Until { (Read-File "$rd\log") -match 'command took' } 60)
    Check 'detached grandchild: it is gone right after the command, while the runner still lives' (@(Get-MarkedPings).Count -eq 0 -and -not (Test-Path "$rd\exit"))
    $r = Wait-Remote $poller 60
    Check 'detached grandchild: the run still ends with the command exit code 0' ($r.Code -eq 0)
    # b) `busy now` that appears after the command ended on its own does not turn its result 0 into 3
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ MQ_REMOTE_TEST_DELAY_AFTER_RUN_MS = 6000 }
    Check 'busy after exit: the run started' (Wait-Until { $null -ne (& $watch) })
    $rd = (& $watch).FullName
    Check 'busy after exit: the command ended' (Wait-Until { (Read-File "$rd\log") -match 'command took' } 60)
    Set-Content "$root\busy" 'now'
    Check 'busy after exit: the watchdog saw the flag (preempted file)' (Wait-Until { Test-Path "$rd\preempted" } 20)
    $r = Wait-Remote $poller 60
    Remove-Item "$root\busy" -ErrorAction SilentlyContinue
    Check 'busy after exit: the finished result 0 stays (not 3)' ($r.Code -eq 0)
    # c) `busy now` while the run waits for a slot: exit 3 at once (infrastructure), the command never starts
    $holder = Start-Ping 120 "-l $mk7"
    New-Item -ItemType Directory -Force "$root\slot\1" | Out-Null
    Set-Content "$root\slot\1\pid" "$($holder.Id)"
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('--', 'ping', '-n', '30', $marker, '127.0.0.1')
    Check 'busy while waiting: the run waits for the slot' (Wait-Until { $d = & $watch; $d -and ((Get-Content "$($d.FullName)\state" -ErrorAction SilentlyContinue) -eq 'waiting-slot') })
    $t0 = Get-Date
    Set-Content "$root\busy" 'now'
    $r = Wait-Remote $poller 30
    $secs = ((Get-Date) - $t0).TotalSeconds
    Remove-Item "$root\busy" -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force "$root\slot\1" -ErrorAction SilentlyContinue; $holder.Kill()
    Check ("busy while waiting: exit 3 within 10 s ({0:N1} s), infra says preempted, no command started" -f $secs) ($r.Code -eq 3 -and $secs -lt 10 -and (Read-File "$((& $watch).FullName)\infra") -match 'preempted' -and @(Get-MarkedPings).Count -eq 0)

    # 14. -Env: the job's own variables reach the command (the runner sets them before it starts it)
    $r = Wait-Remote (Start-Remote @('-Env', 'RC_TEST_VAR=hello-env', '-Env', 'RC_TEST_TWO=a=b', '--', 'powershell', '-NoProfile', '-Command', '"Write-Output (''v1='' + $env:RC_TEST_VAR); Write-Output (''v2='' + $env:RC_TEST_TWO)"'))
    Check 'env: -Env NAME=VALUE (twice, a value with an = in it) is set for the command' ($r.Code -eq 0 -and $r.Out -match 'v1=hello-env' -and $r.Out -match 'v2=a=b')
    # JOB_* and MQ_* are the runner's own names, on both systems: refused once, early (before anything is prepared or pushed), with the result file written and exit 1 (not infrastructure)
    foreach ($bad in 'JOB_LIMIT', 'MQ_REMOTE_RUN') {
        $rf = Join-Path $work "res-env-$bad.json"
        $watch = New-RunDirWatcher
        $r = Wait-Remote (Start-Remote @('-ResultFile', "`"$rf`"", '-Env', "$bad=x", '--', 'powershell', '-NoProfile', '-Command', '"exit 0"'))
        $j = if (Test-Path $rf) { Get-Content $rf -Raw | ConvertFrom-Json } else { [pscustomobject]@{ code = -9; infra = $true; reason = '(no result file)' } }
        Check "env: -Env $bad is refused at once, exit 1, not infrastructure, with the result file and the reason; no run was made (exit $($r.Code), $($j.reason))" ($r.Code -eq 1 -and $j.code -eq 1 -and $j.infra -eq $false -and $j.reason -match "'$bad' cannot be set.*JOB_ or MQ_" -and $r.Out -match "'$bad' cannot be set" -and -not (& $watch))
    }
} finally { Remove-Fixture }
Complete-Tests
