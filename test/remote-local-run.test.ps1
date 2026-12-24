# `mq remote` against this machine: the run's files and exit code, the journal entry, disabled and busy machines, leftover cleanup, detach and a dropped
# poller, -Stop, the busy flag, result files, the probe, lock and run-id rules.
#   powershell -NoProfile -File test\remote-local-run.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    # 1. a plain run: the command's exit code, its stdout and stderr in the log, the files of the run
    $r = Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"Write-Output out-line; Write-Output (''RRUN='' + $env:MQ_REMOTE_RUN); [Console]::Error.WriteLine(''err-line''); exit 7"'))
    Check 'a plain run: exit code 7 comes back' ($r.Code -eq 7)
    Check 'a plain run: stdout and stderr reach the poller' ($r.Out -match 'out-line' -and $r.Out -match 'err-line')
    $run = Get-ChildItem "$root\run" -Directory | Sort-Object CreationTime | Select-Object -Last 1
    Check "a plain run: the command sees MQ_REMOTE_RUN = its own run id, the run folder's name $($run.Name) (the self test refuses to run elsewhere without -Local)" ($r.Out -match "(?m)^RRUN=$([regex]::Escape($run.Name))\s*$")
    Check 'a plain run: log, exit, heartbeat, state, pid files' ((@('log', 'exit', 'heartbeat', 'state', 'pid') | Where-Object { -not (Test-Path "$($run.FullName)\$_") }).Count -eq 0)
    # Q14t 1: the first start of this runner text on this worker asked for it (RC-NEED-RUNNER) and the worker cached it under its hash; the run's own copy is the same bytes
    $cacheSha = (Get-RunnerPayload (Resolve-Machine (Import-Machines $mhome) 'local')).Sha
    $cacheFile = "$root\bin\runner-$cacheSha.ps1"
    Check 'a plain run (Q14t 1): the worker keeps the runner text under bin\runner-<sha>.ps1, and the run''s own copy (bin\runner.ps1 in its folder) is the same bytes' (
        (Test-Path $cacheFile) -and (Test-Path "$($run.FullName)\bin\runner.ps1") -and [IO.File]::ReadAllText($cacheFile) -ceq [IO.File]::ReadAllText("$($run.FullName)\bin\runner.ps1") -and
        -not (Test-Path "$root\bin\runner.ps1") -and @(Get-ChildItem "$root\bin" -Filter 'runner-*.tmp' -ErrorAction SilentlyContinue).Count -eq 0)
    Check 'a plain run: exit file holds 7, state done' ((Get-Content "$($run.FullName)\exit").Trim() -eq '7' -and (Get-Content "$($run.FullName)\state").Trim() -eq 'done')
    Check 'a plain run: the sync commit was checked out (lib\remote-main.ps1 is there)' (Test-Path "$root\wt\$wtName\lib\remote-main.ps1")
    Check 'a plain run: no lock left behind' ((@(Get-ChildItem "$root\lock", "$root\slot" -ErrorAction SilentlyContinue)).Count -eq 0)
    # the job journal (docs/journal.md): a run nobody gave a -Journal id owns its entry: one file, job-journal/1, closed with the command's exit, its one attempt linked to the run
    $jfiles = @(Get-ChildItem $env:MQ_JOURNAL_DIR -Filter '*.json' -ErrorAction SilentlyContinue)
    $jent = if ($jfiles.Count -eq 1) { [IO.File]::ReadAllText($jfiles[0].FullName) | ConvertFrom-Json } else { $null }
    Check 'journal: a direct run writes one entry: schema job-journal/1, state failed with exit 7, placement direct on the machine, one attempt that carries the run id and its local log' ($jent -and $jent.schema -eq 'job-journal/1' -and $jent.state -eq 'failed' -and $jent.outcome -eq 'failed' -and $jent.exit -eq 7 -and $jent.placement.kind -eq 'direct' -and $jent.placement.machine -eq 'local' -and @($jent.attempts).Count -eq 1 -and @($jent.attempts)[0].runId -eq $run.Name -and @($jent.attempts)[0].outcome -eq 'failed' -and "$(@($jent.attempts)[0].log)" -like "*local-$($run.Name).log" -and $jent.origin.machine -eq 'desktop' -and $jent.owner.pid -gt 0)

    # The runner reads PeakJobMemoryUsed of its job object into <run>\peak (MB) before it writes `exit`; the poll carries it (the queue puts it in the journal).
    # The command is a small powershell that exits at once (a normal process, a few tens of MB), not a memory hog.
    $peakFile = "$($run.FullName)\peak"
    Check "peak: the run folder has a peak file with a positive whole number of MB, and it is not absurd for a small command ($(Read-File $peakFile) MB)" ((Read-File $peakFile) -match '^\d+$' -and [long](Read-File $peakFile) -gt 0 -and [long](Read-File $peakFile) -lt 2048)

    $r = Wait-Remote (Start-Remote @('-Journal', '20261213140211123-4242-a3f', '-RunId', '20261213-120000-abcd', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"'))
    Check 'run id: -Journal <id> -RunId <id> (the queue''s way in) uses that run id' ($r.Code -eq 0 -and (Test-Path "$root\run\20261213-120000-abcd"))
    Check 'journal: a run given a -Journal id (the queue''s) writes no entry of its own' (@(Get-ChildItem $env:MQ_JOURNAL_DIR -Filter '*.json' -ErrorAction SilentlyContinue).Count -eq 1)
    $r = Wait-Remote (Start-Remote @('-RunId', 'not-a-run-id', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"'))
    Check 'run id: a -RunId that is not a run id is refused (exit 1)' ($r.Code -eq 1 -and $r.Out -match 'not a run id')

    # a machine that may not take jobs (docs/config.md): a disabled one is refused with its reason and the end of the disable; --force runs it there with a warning
    # line; an invalid one is refused whatever --force says; -DryRun, which starts nothing, still works on a disabled one
    Write-TestFile (Join-Path $mhome 'machines\off.psd1') "@{ Alias = 'off'; Os = 'windows'; Root = '$root'; MaxJobs = 1; Transport = 'local'; Enabled = `$false; DisabledReason = 'out for the test'; DisabledUntil = '2099-01-31T14:00:00+01:00' }"
    Write-TestFile (Join-Path $mhome 'machines\bad.psd1') "@{ Alias = 'bad'; Os = 'beos'; Root = '$root'; Transport = 'local' }"
    $runsBefore = @(Get-ChildItem "$root\run" -Directory -ErrorAction SilentlyContinue).Count
    $r = Wait-Remote (Start-Remote @('-Machine', 'off', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"'))
    Check 'disabled machine: a run is refused (exit 1) with the reason, the end of the disable and --force; nothing was started' ($r.Code -eq 1 -and $r.Out -match "remote: machine 'off' is disabled: out for the test \(until 2099-01-\d\d \d\d:\d\d [+-]\d\d:\d\d\); --force runs it there anyway" -and @(Get-ChildItem "$root\run" -Directory -ErrorAction SilentlyContinue).Count -eq $runsBefore)
    $r = Wait-Remote (Start-Remote @('-Machine', 'off', '--force', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"'))
    Check 'disabled machine: --force runs it there (exit 0), with a warning line' ($r.Code -eq 0 -and $r.Out -match "remote: warning: machine 'off' is disabled: out for the test .*running there because of --force")
    $r = Wait-Remote (Start-Remote @('-Machine', 'bad', '--force', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"'))
    Check 'invalid machine: refused (exit 1) even with --force, the machine named as invalid' ($r.Code -eq 1 -and $r.Out -match "remote: machine 'bad' is invalid")
    $r = Wait-Remote (Start-Remote @('-DryRun', '-Machine', 'off', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"'))
    Check '-DryRun on a disabled machine: the plan, exit 0 (nothing is started, so nothing is refused)' ($r.Code -eq 0 -and $r.Out -notmatch 'disabled')
    Remove-Item (Join-Path $mhome 'machines\off.psd1'), (Join-Path $mhome 'machines\bad.psd1') -ErrorAction SilentlyContinue

    # 2. infrastructure: a command that cannot start is 127, a missing worktree commit never happens; busy flag refuses, -IgnoreBusy overrides
    Set-Content "$root\busy" 'drain'
    $r = Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"'))
    Check 'busy flag: exit 3 and the reason is printed' ($r.Code -eq 3 -and $r.Out -match 'flagged busy')
    $r = Wait-Remote (Start-Remote @('-IgnoreBusy', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"'))
    Check 'busy flag: -IgnoreBusy runs' ($r.Code -eq 0)
    Remove-Item "$root\busy"
    $r = Wait-Remote (Start-Remote @('--', 'no-such-program-rc'))
    Check 'a command that cannot start: exit 127 (not 3: not infrastructure)' ($r.Code -eq 127)
    $r = Wait-Remote (Start-Remote @('--', '"no|such"'))
    Check "a first word that is no file name: exit 127, not a runner error (exit $($r.Code))" ($r.Code -eq 127 -and $r.Out -match 'cannot run no\|such')

    # 3. leftover cleanup: an image under the worktree folder goes, one outside stays
    # The decoy sits under target\<run id>\ (the id of the run this test is in, set by both runners; `no-run` when run without a runner): the owner's machine
    # monitor links a process to a job by the job's run id as a whole token in its command line, so the decoy shows with its job, not as a stray one.
    $decoyRun = if ("$env:MQ_REMOTE_RUN") { "$env:MQ_REMOTE_RUN" } else { 'no-run' }
    $decoyDir = "$root\wt\$wtName\target\$decoyRun"
    New-Item -ItemType Directory -Force $decoyDir, "$root\other" | Out-Null
    Copy-Item "$env:SystemRoot\System32\PING.EXE" "$decoyDir\leftover.exe"
    Copy-Item "$env:SystemRoot\System32\PING.EXE" "$root\other\keep.exe"
    $left = Start-CimProcess "`"$decoyDir\leftover.exe`" -n 300 127.0.0.1"
    $keep = Start-CimProcess "`"$root\other\keep.exe`" -n 300 127.0.0.1"
    Check 'leftover: both test processes run before the job' ((Alive $left) -and (Alive $keep))
    $leftP = Get-Process -Id $left -ErrorAction SilentlyContinue; if ($leftP) { [void]$leftP.Handle }      # (a held handle: the pid cannot go to another process while the run lasts, and the exit code can be read)
    if ("$env:MQ_REMOTE_RUN") {
        $leftCmd = "$((Get-CimInstance Win32_Process -Filter "ProcessId = $left" -ErrorAction SilentlyContinue).CommandLine)"
        Check 'leftover: the decoy''s command line carries the run id as a whole token (the monitor links it to this job)' ($leftCmd -match "(?<![\w-])$([regex]::Escape($env:MQ_REMOTE_RUN))(?![\w-])")
    }
    $r = Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"'))
    Check 'leftover: the job ran' ($r.Code -eq 0)
    $leftStopped = $leftP -and $leftP.HasExited -and $r.Out -match "stopping leftover pid $left "
    if (-not $leftStopped) { Write-Host "info - leftover: decoy pid $left ended: $($leftP.HasExited), exit code $(if ($leftP.HasExited) { $leftP.ExitCode }); the run printed:`n$($r.Out)" }
    Check 'leftover: the image under the worktree was stopped, by pid, and logged' $leftStopped
    Check 'leftover: the image outside the worktree was left alone' (Alive $keep)

    # 4. detach, heartbeat, simulated drop: kill the poller mid-run, the run goes on, -Attach gets the same result
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"Write-Output begin; Start-Sleep -Seconds 12; Write-Output finish; exit 5"')
    Check 'drop: the run directory and a running state appear' (Wait-Until { $d = & $watch; $d -and (Test-Path "$($d.FullName)\state") -and ((Get-Content "$($d.FullName)\state" -ErrorAction SilentlyContinue) -eq 'running') })
    $dir = (& $watch).FullName; $id = Split-Path $dir -Leaf
    $hb1 = (Get-Content "$dir\heartbeat" -ErrorAction SilentlyContinue)
    Check 'drop: the first log line is there' (Wait-Until { (Get-Content "$dir\log" -Raw -ErrorAction SilentlyContinue) -match 'begin' })
    $poller.P.Kill(); [void]$poller.P.WaitForExit(5000)
    Check 'drop: the poller is dead' $poller.P.HasExited
    Check 'drop: the heartbeat keeps moving without a poller' (Wait-Until { (Get-Content "$dir\heartbeat" -ErrorAction SilentlyContinue) -ne $hb1 } 10)
    Check 'drop: no exit file yet (the run is still going)' (-not (Test-Path "$dir\exit"))
    $r = Wait-Remote (Start-Remote @('-Attach', $id))
    Check 'drop: -Attach returns the same exit code (5)' ($r.Code -eq 5)
    Check 'drop: -Attach shows the whole log, start and end' ($r.Out -match 'begin' -and $r.Out -match 'finish')
    Check 'drop: the exit file says 5, written after the log' ((Get-Content "$dir\exit").Trim() -eq '5' -and (Get-Content "$dir\log" -Raw) -match 'finish')

} finally { Remove-Fixture }
Complete-Tests
