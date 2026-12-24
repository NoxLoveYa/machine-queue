# Test of `mq remote` (lib/remote-main.ps1) and the Windows runner against THIS machine as its own "remote" (Transport 'local', a root of this run's
# own under C:\mq-test; no network, no cargo): detach, heartbeat, exit file and code, leftover cleanup, the busy flag, the hang rule, and a simulated drop
# (the poller is killed mid-run, `-Attach` follows the same run). The runner starts through Win32_Process.Create (session 0, no
# window). Takes about 1 minute. Windows only; the macOS branch is covered by test/remote.test.ps1 (plan, syntax) and test/remote-mac.test.sh.
#   powershell -NoProfile -File test\remote-local.test.ps1
# Every run has a folder of its own (C:\mq-test\<pid>-<random>, or under MQ_TEST_ROOT) and its own packet sizes (-l) for the pings it starts: two runs at
# once never share a folder, and only this run's processes are ever found by their command line. Nothing here is a fixed shared root.
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
$remote = Join-Path $repo 'lib\remote-main.ps1'
$base = if ($env:MQ_TEST_ROOT) { $env:MQ_TEST_ROOT } else { 'C:\mq-test' }
# $mk .. $mk10 are used, one per case below.
$runTag = [Guid]::NewGuid().ToString('N').Substring(0, 6)
$root = Join-Path $base "$PID-$runTag"
# (a size that a ping of anyone else carries right now is not taken: eleven in a row, $mk .. $mk + 10; at most 50 tries, then the test stops)
$mkTries = 0
do {
    if (++$mkTries -gt 50) { throw 'no free block of 11 ping packet sizes after 50 tries (does something else flood this machine with pings?)' }
    $mk = Get-Random -Minimum 1000 -Maximum 58000
    $mkTaken = @(Get-CimInstance Win32_Process -Filter "Name='ping.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match " -l ($(($mk..($mk + 10)) -join '|')) 127\.0\.0\.1" }).Count
} while ($mkTaken -gt 0)
$mk1 = $mk + 1; $mk2 = $mk + 2; $mk3 = $mk + 3; $mk4 = $mk + 4; $mk5 = $mk + 5; $mk6 = $mk + 6; $mk7 = $mk + 7; $mk8 = $mk + 8; $mk9 = $mk + 9; $mk10 = $mk + 10
$work = New-TestRoot
. (Join-Path $repo 'lib\remote-lib.ps1')
$wtName = Get-WorktreeKey $repo        # the remote folder of this worktree: leaf name + a short hash of the path
$testStart = (Get-Date).AddSeconds(-2)
function Check([string]$what, $cond) { Add-Result ($cond -eq $true) $what }
$started = New-Object Collections.ArrayList     # Process objects this test started (a held handle keeps the pid ours): ended in the finally block
$cimStarted = New-Object Collections.ArrayList  # @{ Id; Created } of processes started through CIM: killed only when the start time still matches
$marker = "-l $mk"                           # the test's own ping processes carry this argument: only those (born after the test began) are ever killed by marker

# The folder of a run that did not clean up (older than 24 h, its owner pid gone) goes; another run's folder, alive or young, is never touched.
New-Item -ItemType Directory -Force $base | Out-Null
foreach ($d in @(Get-ChildItem $base -Directory -ErrorAction SilentlyContinue)) {
    $own = Join-Path $d.FullName '.mq-test'
    if (-not (Test-Path $own) -or ((Get-Date) - $d.CreationTime).TotalHours -lt 24) { continue }
    $ownerPid = if ((Get-Content $own -Raw -ErrorAction SilentlyContinue) -match 'pid=(\d+)') { [int]$Matches[1] } else { 0 }
    if ($ownerPid -gt 0 -and (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue)) { continue }
    Remove-Item -Recurse -Force $d.FullName -ErrorAction SilentlyContinue
}
New-Item -ItemType Directory $root | Out-Null
Set-Content "$root\.mq-test" "owned by test\remote-local.test.ps1`npid=$PID"
# the machines folder of this run: one machine, `local`, on this machine
$mhome = Join-Path $work 'machines-home'
Write-TestFile (Join-Path $mhome 'config.psd1') "@{ Default = 'local' }"
Write-TestFile (Join-Path $mhome 'machines\local.psd1') "@{ Alias = 'local'; Os = 'windows'; Root = '$root'; MaxJobs = 1; Transport = 'local' }"
$env:MQ_MACHINES = $mhome
$env:MQ_JOBS_DIR = Join-Path $work 'jobs'
$env:MQ_JOURNAL_DIR = Join-Path $work 'journal'      # where a run's journal entry would go (the job journal), this test's own folder
# remote.ps1 as a child with no window; output collected for the end.
function Start-Ps([string]$script, [string]$argText, [string]$cwd, [hashtable]$vars = @{}) {
    $psi = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', ("-NoProfile -ExecutionPolicy Bypass -File `"$script`" $argText")
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.WorkingDirectory = $cwd
    foreach ($k in $vars.Keys) { $psi.EnvironmentVariables[$k] = "$($vars[$k])" }
    $p = New-Object Diagnostics.Process; $p.StartInfo = $psi; [void]$p.Start(); [void]$started.Add($p)
    [pscustomobject]@{ P = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
}
# (cwd = this worktree unless given: remote.ps1 names the remote folder after the worktree it runs in)
function Start-Remote([string[]]$a, [string]$cwd = $repo, [hashtable]$vars = @{}) { Start-Ps $remote ('-Poll 1 ' + ($a -join ' ')) $cwd $vars }
# A process this test starts and owns (the Process object keeps its pid ours); its start in the runner's format.
function Start-Ping([int]$count = 300, [string]$extra = $marker) {
    $psi = New-Object Diagnostics.ProcessStartInfo 'ping.exe', "-n $count $extra 127.0.0.1"
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
    $p = [Diagnostics.Process]::Start($psi); [void]$started.Add($p); $p
}
# A process start as the runner and the agent write it: the FILETIME of its creation (UTC, no local conversion of our own).
function Get-StartTicks([int]$id) { [Diagnostics.Process]::GetProcessById($id).StartTime.ToFileTimeUtc() }
function Get-MarkedPings { @(Get-CimInstance Win32_Process -Filter "Name='ping.exe'" | Where-Object { $_.CommandLine -like "*$marker*" -and $_.CreationDate -ge $testStart }) }
# (shared open: the runner keeps its log open for writing)
function Read-File([string]$p) { try { $f = New-Object IO.FileStream($p, 'Open', 'Read', 'ReadWrite,Delete'); try { (New-Object IO.StreamReader($f)).ReadToEnd().Trim() } finally { $f.Dispose() } } catch { '' } }
function Wait-Remote($r, [int]$sec = 90) {
    if (-not $r.P.WaitForExit($sec * 1000)) {
        # a hang of the test (not of the thing under test): the process is ended, and what it printed until then is kept (the reason of a hang is in it)
        try { $r.P.Kill() } catch { }
        [void]$r.P.WaitForExit(5000)
        $got = ''
        if ($r.Out.Wait(5000)) { $got += $r.Out.Result }
        if ($r.Err.Wait(1000)) { $got += $r.Err.Result }
        return @{ Code = -1; Out = "TIMEOUT after $sec s; it printed until then:`n$got" }
    }
    $r.P.WaitForExit(); @{ Code = $r.P.ExitCode; Out = $r.Out.Result + $r.Err.Result }
}
function New-RunDirWatcher { $before = @(Get-ChildItem "$root\run" -Directory -ErrorAction SilentlyContinue | ForEach-Object Name); { Get-ChildItem "$root\run" -Directory | Where-Object { $before -notcontains $_.Name } | Select-Object -First 1 }.GetNewClosure() }
function Wait-Until([scriptblock]$cond, [int]$sec = 60) { $t = Get-Date; while (((Get-Date) - $t).TotalSeconds -lt $sec) { if (& $cond) { return $true }; Start-Sleep -Milliseconds 300 }; $false }
function Start-CimProcess([string]$cmdLine) {
    $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmdLine }
    [void]$cimStarted.Add(@{ Id = [int]$r.ProcessId; Created = (Get-StartTicks ([int]$r.ProcessId)) }); [int]$r.ProcessId
}
function Alive([int]$id) { [bool](Get-Process -Id $id -ErrorAction SilentlyContinue) }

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
    if ("$env:MQ_REMOTE_RUN") {
        $leftCmd = "$((Get-CimInstance Win32_Process -Filter "ProcessId = $left" -ErrorAction SilentlyContinue).CommandLine)"
        Check 'leftover: the decoy''s command line carries the run id as a whole token (the monitor links it to this job)' ($leftCmd -match "(?<![\w-])$([regex]::Escape($env:MQ_REMOTE_RUN))(?![\w-])")
    }
    $r = Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"'))
    Check 'leftover: the job ran' ($r.Code -eq 0)
    Check 'leftover: the image under the worktree was stopped, by pid, and logged' (-not (Alive $left) -and $r.Out -match "stopping leftover pid $left ")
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

    # 5. -Stop by hand ends a run with 130 (it was 3, infrastructure, which the queue retried: it is a result now)
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"Start-Sleep -Seconds 60"')
    Check 'stop: the run is running' (Wait-Until { $d = & $watch; $d -and ((Get-Content "$($d.FullName)\state" -ErrorAction SilentlyContinue) -eq 'running') })
    $id = Split-Path (& $watch).FullName -Leaf
    $s = Wait-Remote (Start-Remote @('-Stop', $id))
    $r = Wait-Remote $poller 30
    Check 'stop: the poller sees exit 130 (a stop by hand is not infrastructure)' ($r.Code -eq 130)

    # 6. busy `now` (written while the job runs) stops the command's process tree within 10 s: exit 3, a log line, a child gone
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"Start-Sleep -Seconds 90"')
    Check 'busy now: the run is running' (Wait-Until { $d = & $watch; $d -and ((Get-Content "$($d.FullName)\state" -ErrorAction SilentlyContinue) -eq 'running') })
    $dir = (& $watch).FullName
    $runner = [int]((Get-Content "$dir\pid") -split ' ')[0]      # the pid file holds "<pid> <start>"
    $child = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$runner" | Where-Object { $_.Name -eq 'powershell.exe' } | ForEach-Object ProcessId)
    Check 'busy now: the command is a child of the runner' ($child.Count -eq 1)
    $pidText = (Get-Content "$dir\pid") -split ' '
    Check 'start time: the pid file holds the runner''s FILETIME start (UTC, as GetProcessTimes gives it)' ([Math]::Abs([long]$pidText[1] - (Get-StartTicks $runner)) -lt 50)
    $t0 = Get-Date
    Set-Content "$root\busy" 'now'
    $r = Wait-Remote $poller 30
    $secs = ((Get-Date) - $t0).TotalSeconds
    Remove-Item "$root\busy" -ErrorAction SilentlyContinue
    Check ("busy now: the poller sees exit 3 within 10 s ({0:N1} s)" -f $secs) ($r.Code -eq 3 -and $secs -lt 10)
    Check 'busy now: the log says why, the command process is gone, the runner finished' ($r.Out -match 'busy flag' -and -not (Alive $child[0]) -and (Test-Path "$dir\exit"))
    Check 'busy now: the runner says it is infrastructure (infra file)' ((Read-File "$dir\infra") -match 'busy')

    # 7. a command that keeps starting children (each holds the stdout pipe): `busy now` ends every one of them, also those born after
    #    the flag (a Job Object, not a snapshot of the process tree), and the run ends with 3 instead of hanging on the open pipe
    $flood = '"$i = New-Object Diagnostics.ProcessStartInfo ''ping.exe'', ''-n 300 -l ' + $mk + ' 127.0.0.1''; $i.UseShellExecute = $false; $i.CreateNoWindow = $true; while ($true) { [void][Diagnostics.Process]::Start($i); Start-Sleep -Milliseconds 200 }"'
    $poller = Start-Remote @('--', 'powershell', '-NoProfile', '-Command', $flood)
    $floodOk = Wait-Until { (Get-MarkedPings).Count -ge 3 } 60
    Check 'flood: the command keeps starting children' $floodOk
    $t0 = Get-Date
    Set-Content "$root\busy" 'now'
    $r = Wait-Remote $poller 40
    $secs = ((Get-Date) - $t0).TotalSeconds
    Remove-Item "$root\busy" -ErrorAction SilentlyContinue
    if (-not $floodOk) { Write-Host '     --- the flood run''s output:'; ($r.Out -split "`r?`n" | Select-Object -Last 12) | ForEach-Object { Write-Host "     $_" } }
    Check ("flood: busy now ends the run with exit 3 within 10 s ({0:N1} s)" -f $secs) ($r.Code -eq 3 -and $secs -lt 10)
    Check 'flood: no child of the command is left, also none born after the flag' (Wait-Until { (Get-MarkedPings).Count -eq 0 } 10)

    # 8. -Stop of a run whose runner is dead: the pid in the file now belongs to a stranger (a ping this test owns): nothing is killed
    $victim = Start-Ping 60 "-l $mk1"
    $fake = '20260101-000000-abcd'
    New-Item -ItemType Directory -Force "$root\run\$fake" | Out-Null
    Set-Content "$root\run\$fake\pid" "$($victim.Id) $(Get-StartTicks $victim.Id)"
    Set-Content "$root\run\$fake\state" 'running'
    $s = Wait-Remote (Start-Remote @('-Stop', $fake))
    Check 'dead runner: -Stop kills nothing (the process with that pid is not the runner)' (-not $victim.HasExited)
    # (`mq remote -Stop` is a stop by hand: 130 with its reason, Q5T L1; a stop that is not by hand is 3, see 10g)
    Check 'dead runner: exit 130 (stopped by hand) and a reason are written' ((Read-File "$root\run\$fake\exit") -eq '130' -and (Read-File "$root\run\$fake\infra") -ne '')
    Check 'dead runner: the message gives no kill advice' ($s.Out -notmatch '(?i)try -Stop')
    # the same with a pid file in the old format (the pid alone): no start recorded means it is not proven to be the runner
    $fake2 = '20260101-000001-abcd'
    New-Item -ItemType Directory -Force "$root\run\$fake2" | Out-Null
    Set-Content "$root\run\$fake2\pid" "$($victim.Id)"
    $s = Wait-Remote (Start-Remote @('-Stop', $fake2))
    Check 'dead runner: a bare pid (no start time) is not killed either, exit 130 (by hand) written' (-not $victim.HasExited -and (Read-File "$root\run\$fake2\exit") -eq '130')
    $victim.Kill()

    # 9. exit 3 of the command against exit 3 of the infrastructure: -ResultFile says which
    $rf = Join-Path $work 'res-cmd.json'
    $r = Wait-Remote (Start-Remote @('-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', '"exit 3"'))
    $j = Get-Content $rf -Raw | ConvertFrom-Json
    Check 'result file: the command exits 3 itself: code 3, infra false' ($r.Code -eq 3 -and $j.code -eq 3 -and $j.infra -eq $false -and $j.machine -eq 'local' -and $j.runId -match '^\d{8}-\d{6}-[0-9a-f]{8}$')
    $rf = Join-Path $work 'res-busy.json'
    Set-Content "$root\busy" 'drain'
    $r = Wait-Remote (Start-Remote @('-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', '"exit 0"'))
    Remove-Item "$root\busy"
    $j = Get-Content $rf -Raw | ConvertFrom-Json
    Check 'result file: a busy machine is infrastructure (infra true, a reason), no command ran: peakMemMb 0' ($r.Code -eq 3 -and $j.infra -eq $true -and $j.reason -and $j.peakMemMb -eq 0)
    $rf = Join-Path $work 'res-7.json'
    $r = Wait-Remote (Start-Remote @('-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', '"exit 7"'))
    $j = Get-Content $rf -Raw | ConvertFrom-Json
    Check 'result file: exit 7 is code 7, infra false' ($r.Code -eq 7 -and $j.code -eq 7 -and $j.infra -eq $false)
    Check "result file: peakMemMb is the command's peak in MB, above 0 and under 2048 for a small command (got $($j.peakMemMb))" ([long]$j.peakMemMb -gt 0 -and [long]$j.peakMemMb -lt 2048)
    $rf = Join-Path $work 'res-attach.json'
    $r = Wait-Remote (Start-Remote @('-ResultFile', "`"$rf`"", '-Attach', '20260101-000000-ffff'))
    $j = Get-Content $rf -Raw | ConvertFrom-Json
    Check 'result file: a run that is not there is infrastructure' ($r.Code -eq 3 -and $j.infra -eq $true)

    # 10. nobody polls: the runner stops its own run (limit shortened to 6 s through the job file); the probe sees the runner and the memory
    $watch = New-RunDirWatcher
    # (the command waits on a flag file this test never makes, 600 s at most: a fixed sleep of 120 s could end by itself under load, before the runner stopped it, and the case then read an exit that was the command's)
    function Get-FlagWaitCommand([string]$flag) { '"$i = 0; while (-not (Test-Path ''' + $flag + ''') -and $i -lt 6000) { Start-Sleep -Milliseconds 100; $i++ }"' }
    $poller = Start-Remote @('--', 'powershell', '-NoProfile', '-Command', (Get-FlagWaitCommand (Join-Path $work 'go-nopoller'))) $repo @{ MQ_REMOTE_POLL_LIMIT = 6 }
    Check 'no poller: the run is running' (Wait-Until { $d = & $watch; $d -and ((Get-Content "$($d.FullName)\state" -ErrorAction SilentlyContinue) -eq 'running') })
    $dir = (& $watch).FullName
    $runner = [int]((Get-Content "$dir\pid") -split ' ')[0]
    # `running` is written BEFORE the runner starts the command: on a loaded machine the command's process does not exist yet when the state shows. Wait for it (an event), not for a time.
    $child = @()
    [void](Wait-Until { $script:child = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$runner" | Where-Object { $_.Name -eq 'powershell.exe' } | ForEach-Object ProcessId); $script:child.Count -ge 1 } 60)
    $child = @($script:child)
    $m = Resolve-Machine (Import-Machines $mhome) 'local'
    $pr = Invoke-Agent $m 'probe' @{ Channel = 'stable' } 90
    $kv = @{}; foreach ($l in ($pr.Out -split "`r?`n")) { if ($l -match '^(\w+)=(.*)$') { $kv[$Matches[1]] = $Matches[2].Trim() } }
    Check "probe: memory and runners are reported (mem_free_gb $($kv.mem_free_gb), runners $($kv.runners))" ([double]$kv.mem_free_gb -gt 0 -and $kv.runners -eq '1' -and $kv.ContainsKey('heavy'))
    Check "probe: the capacity is reported (mem_total_gb $($kv.mem_total_gb), cpus $($kv.cpus)): the memory above what is free, the CPUs the logical ones" ([double]$kv.mem_total_gb -gt 0 -and [double]$kv.mem_total_gb -ge [double]$kv.mem_free_gb -and [int]$kv.cpus -gt 0 -and [int]$kv.cpus -eq [Environment]::ProcessorCount)
    # The machine's Heavy section: a process whose command line matches Heavy.Match and not Heavy.Ignore is a long job and a busy machine: `heavy=yes`
    # (the machine's own name for it is HeavyName). The stubs are copies of cmd.exe under a name of this test's own, each a pid we hold, ended by pid below.
    $stubExe = Join-Path $work 'mq-test-heavy.exe'; Copy-Item "$env:SystemRoot\System32\cmd.exe" $stubExe
    # (the marker carries this run's tag: another session's run of this test has stubs of its own, and a shared marker made its `-import` stub heavy here)
    $heavyMark = "mq-test-heavy-job-$runTag"
    $hv = @{ Match = $heavyMark; Ignore = '--serve'; StateGlob = 'projects\*.state' }
    $mh = Resolve-Machine @{ Default = 'local'; Machines = @{ local = @{ Alias = 'local'; Os = 'windows'; Root = $root; Transport = 'local'; Heavy = $hv } } } 'local'
    function Start-Stub([string]$tail) {
        $psi = New-Object Diagnostics.ProcessStartInfo $stubExe, "/c `"ping -n 30 -l $mk 127.0.0.1 >nul & rem $heavyMark $tail`""
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $sp = [Diagnostics.Process]::Start($psi); [void]$started.Add($sp); $sp
    }
    function Stop-Stub($sp) { & { $ErrorActionPreference = 'Continue'; & taskkill.exe /F /T /PID $sp.Id *> $null }; [void]$sp.WaitForExit(5000) }      # the stub and its ping child, by pid (a taskkill that finds nothing to end must not throw under Stop)
    function Get-HeavyProbe($machine, $vars = @{}) { Read-ProbeOutput (Invoke-Agent $machine 'probe' $vars 90).Out }
    $stubServe = Start-Stub '-process x --serve'
    $heavyServe = (Get-HeavyProbe $mh).heavy
    Check "probe: a job that matches Heavy.Match and Heavy.Ignore (a query server) is not heavy: heavy= (empty), got '$heavyServe'" ($null -ne $heavyServe -and $heavyServe -eq '')
    Stop-Stub $stubServe
    $stubImport = Start-Stub '-import x.bin'
    $hk = Get-HeavyProbe $mh
    Check "probe: a job that matches Heavy.Match only is heavy: heavy=yes, got '$($hk.heavy)'" ($hk.heavy -eq 'yes')
    Check "probe: HeavyName is the value of heavy= (any non-empty value means heavy)" ((Get-HeavyProbe $mh @{ HeavyName = 'lab' }).heavy -eq 'lab')
    # What the job really uses: the largest heap= and cpu= of the state files that say status=running (a relative glob is read from the build root)
    New-Item -ItemType Directory -Force "$root\projects" | Out-Null
    Set-Content "$root\projects\run.state" "status=running`nheap=12`ncpu=6"; Set-Content "$root\projects\old.state" "status=failed`nheap=30`ncpu=9"
    $hs = Get-HeavyProbe $mh
    Check "probe: heavy_heap and heavy_cpu come from the running state file (12, 6), a failed one's are ignored (got $($hs.heavy_heap), $($hs.heavy_cpu))" ($hs.heavy_heap -eq '12' -and $hs.heavy_cpu -eq '6')
    Remove-Item "$root\projects\run.state"
    $hn = Get-HeavyProbe $mh
    Check 'probe: a heavy job with no running state file gives heavy=yes and no heavy_heap or heavy_cpu line (the machine''s Heavy.MemGb is used)' ($hn.heavy -eq 'yes' -and -not $hn.ContainsKey('heavy_heap') -and -not $hn.ContainsKey('heavy_cpu'))
    $env:MQ_REMOTE_TEST_HEAVY_UNREADABLE = '1'
    try { $unreadable = Get-HeavyProbe $mh; $unreadableNone = Get-HeavyProbe $m } finally { Remove-Item Env:MQ_REMOTE_TEST_HEAVY_UNREADABLE -ErrorAction SilentlyContinue }
    Check 'probe: a process list that cannot be read is in doubt and says heavy (the safe side) when the machine names a Heavy.Match, and says nothing when it names none' ($unreadable.heavy -eq 'yes' -and $unreadableNone.heavy -eq '')
    Stop-Stub $stubImport
    Remove-Item -Recurse -Force "$root\projects" -ErrorAction SilentlyContinue
    Check 'probe: with the stub gone it gives heavy= again; a machine with no Heavy section never looks' ((Get-HeavyProbe $mh).heavy -eq '' -and (Get-HeavyProbe $m).heavy -eq '')
    $poller.P.Kill(); [void]$poller.P.WaitForExit(5000)
    Check 'no poller: the run ends by itself with exit 3' (Wait-Until { Test-Path "$dir\exit" } 40)
    Check 'no poller: the reason is written (infra file, log), the command is gone' ((Read-File "$dir\exit") -eq '3' -and (Read-File "$dir\infra") -match 'no poller' -and (Get-Content "$dir\log" -Raw) -match 'no poller' -and $child.Count -eq 1 -and -not (Alive $child[0]))

    # 11. locks: a slot held by a live owner past the limit is infrastructure (exit 3); a slot whose pid lives with ANOTHER start is stale
    $holder = Start-Ping 120 "-l $mk3"
    New-Item -ItemType Directory -Force "$root\slot\1" | Out-Null
    Set-Content "$root\slot\1\pid" "$($holder.Id) $(Get-StartTicks $holder.Id)"
    $r = Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ MQ_REMOTE_SLOT_LIMIT = 6 }) 60
    Check 'slot wait: a live owner for longer than the limit: exit 3 (infrastructure), the owner untouched' ($r.Code -eq 3 -and $r.Out -match 'slot' -and -not $holder.HasExited -and (Test-Path "$root\slot\1"))
    New-Item -ItemType Directory -Force "$root\slot\1" | Out-Null; Set-Content "$root\slot\1\pid" "$($holder.Id) $((Get-StartTicks $holder.Id) + 12345)"
    $r = Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ MQ_REMOTE_SLOT_LIMIT = 6 }) 60
    Check 'lock: a slot whose pid lives with another start time is a stranger: taken at once, no waiting' ($r.Code -eq 0 -and $r.Out -notmatch 'waiting for a free slot')
    Check 'lock: the stranger process was not touched, and no lock or tombstone is left' (-not $holder.HasExited -and (@(Get-ChildItem "$root\lock", "$root\slot" -ErrorAction SilentlyContinue)).Count -eq 0)
    $holder.Kill()

    # 12. run ids: an agent action never builds a path from a bad id
    $bad = Invoke-Agent $m 'poll' ([ordered]@{ RunId = '..\..\x'; Offset = '0' })
    Check 'run id: an id that is not of the generated shape is refused' ($bad.Out -match 'RC-FAIL' -and $bad.Code -ne 0)

    # 13. prune only what we made: a folder without our marker (bench), one of another repository, and the current worktree stay
    $repoId = Get-RepoId $repo
    $cloneDir = Get-CloneDir $repo
    foreach ($n in 'bench', 'gone', 'other-repo', 'other-clone', 'copied', 'old-marker') { New-Item -ItemType Directory -Force "$root\wt\$n" | Out-Null; Set-Content "$root\wt\$n\file.txt" 'x' }
    [IO.File]::WriteAllText("$root\wt\gone\.mq-owner", "repo=$repoId`npath=c:\no\such\worktree`nclone=$cloneDir`nname=gone`n")
    [IO.File]::WriteAllText("$root\wt\other-repo\.mq-owner", "repo=0000000000000000000000000000000000000000`npath=c:\no\such\other`nclone=$cloneDir`nname=other-repo`n")
    # a second clone of the same repository (same first commit, another common git dir), a hand-copied folder (its marker names another
    # folder), and a marker of the old format (no clone, no name): none of them is ours to delete
    [IO.File]::WriteAllText("$root\wt\other-clone\.mq-owner", "repo=$repoId`npath=c:\no\such\worktree`nclone=c:\other\clone\.git`nname=other-clone`n")
    [IO.File]::WriteAllText("$root\wt\copied\.mq-owner", "repo=$repoId`npath=c:\no\such\worktree`nclone=$cloneDir`nname=gone`n")
    [IO.File]::WriteAllText("$root\wt\old-marker\.mq-owner", "repo=$repoId`npath=c:\no\such\worktree`n")
    # a junction inside a folder points at a big file elsewhere: the size walk must not follow it
    $bigDir = Join-Path $work 'big'; New-Item -ItemType Directory $bigDir | Out-Null
    $fsb = [IO.File]::Create("$bigDir\big.bin"); $fsb.SetLength(60MB); $fsb.Dispose()
    cmd /c mklink /J "$root\wt\gone\link" "$bigDir" | Out-Null
    $keepB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(((Get-DesktopWorktrees $repo) -join "`n")))
    $sz = Invoke-Agent $m 'prune' ([ordered]@{ KeepB64 = $keepB64; Repo = $repoId; Clone = $cloneDir; Leased = ''; BudgetGb = 0; Apply = 0 }) 120
    $goneMb = if ($sz.Out -match '(?m)^WT\|gone\|(\d+)\|') { [int]$Matches[1] } else { -1 }
    Check "prune: the size walk does not follow a junction (gone is $goneMb MB, not 60)" ($goneMb -ge 0 -and $goneMb -lt 5)
    Check 'prune: the current worktree has its owner marker (the runner wrote it, with the controller''s name)' ((Read-File "$root\wt\$wtName\.mq-owner") -match "repo=$repoId" -and (Read-File "$root\wt\$wtName\.mq-owner") -match "(?m)^controller=$([regex]::Escape([Environment]::MachineName))$")
    function Get-PruneVars([int]$apply) { [ordered]@{ KeepB64 = $keepB64; Repo = $repoId; Clone = $cloneDir; Leased = ''; BudgetGb = 0; Apply = $apply } }
    function Get-WtLine([string]$text, [string]$name) { @($text -split "`r?`n" | Where-Object { $_ -like "WT|$name|*" })[0] }
    $r = Invoke-Agent $m 'prune' (Get-PruneVars 0) 120
    Check 'prune (list): gone is stale, bench and other-repo are foreign, nothing deleted' ($r.Code -eq 0 -and (Get-WtLine $r.Out 'gone') -match '\|stale\|0$' -and (Get-WtLine $r.Out 'bench') -match '\|foreign\|0$' -and (Get-WtLine $r.Out 'other-repo') -match '\|foreign\|0$' -and (Test-Path "$root\wt\gone") -and $r.Out -match 'RC-OK pruned')
    $r = Invoke-Agent $m 'prune' (Get-PruneVars 1) 120
    Check 'prune -Apply: deletes only the folder with our marker whose worktree is gone' ($r.Code -eq 0 -and -not (Test-Path "$root\wt\gone") -and (Get-WtLine $r.Out 'gone') -match '\|stale\|1$' -and (Test-Path "$root\wt\bench\file.txt") -and (Test-Path "$root\wt\other-repo\file.txt") -and (Test-Path "$root\wt\$wtName\.mq-owner"))
    Check 'prune: the junction target survived (the delete never followed the junction)' (Test-Path "$bigDir\big.bin")
    Check 'prune: a second clone of the same repository, a hand-copied folder and an old-format marker are foreign and stay' ((Test-Path "$root\wt\other-clone\file.txt") -and (Test-Path "$root\wt\copied\file.txt") -and (Test-Path "$root\wt\old-marker\file.txt") -and (Get-WtLine $r.Out 'other-clone') -match '\|foreign\|0$' -and (Get-WtLine $r.Out 'copied') -match '\|foreign\|0$' -and (Get-WtLine $r.Out 'old-marker') -match '\|foreign\|0$')
    $ownerText = Read-File "$root\wt\$wtName\.mq-owner"
    $markerOk = ($ownerText -match "(?m)^clone=$([regex]::Escape($cloneDir))$" -and $ownerText -match "(?m)^name=$([regex]::Escape($wtName))$")
    Check 'prune: the clone and the folder name are in the marker the runner writes' $markerOk
    if (-not $markerOk) { Write-Host "  marker text of $root\wt\${wtName}: [$($ownerText -replace "`r", '\r' -replace "`n", '\n')]"; Write-Host "  expected clone=[$cloneDir] name=[$wtName]" }
    Remove-Item -Recurse -Force "$root\wt\other-clone", "$root\wt\copied", "$root\wt\old-marker" -ErrorAction SilentlyContinue

    # 13b. QP: -Apply also runs `git gc --auto` in repo.git (bounded; a failure is a line, not an error); without -Apply no gc runs. The proof that git ran it is a pre-auto-gc hook (git calls it
    # only when an auto gc is needed: gc.auto = 1 and more than one loose object in objects\17, which 3000 blobs make certain): it writes a marker and refuses the gc, so the repository stays as it was.
    $gcGit = "$root\repo.git"
    Check 'prune gc: the machine has its repo.git' (Test-Path "$gcGit\HEAD")
    $blobDir = Join-Path $work 'gcblobs'; New-Item -ItemType Directory -Force $blobDir | Out-Null
    $blobList = foreach ($bn in 1..3000) { $bp = "$blobDir\b$bn.txt"; [IO.File]::WriteAllText($bp, "gc blob $bn"); $bp }
    [IO.File]::WriteAllText("$work\gcblobs.lst", (($blobList -join "`n") + "`n"))
    & { $ErrorActionPreference = 'Continue'; cmd /c "git --git-dir `"$gcGit`" hash-object -w --stdin-paths < `"$work\gcblobs.lst`" > nul" *> $null; git --git-dir $gcGit config gc.auto 1 *> $null }
    $gcMarker = "$work\gc-ran.txt"
    New-Item -ItemType Directory -Force "$gcGit\hooks" | Out-Null
    $gcThreads = "$work\gc-threads.txt"; $gcPrio = "$work\gc-priority.txt"
    [IO.File]::WriteAllText("$gcGit\hooks\pre-auto-gc", "#!/bin/sh`necho ran > '$($gcMarker -replace '\\', '/')'`ngit config pack.threads > '$($gcThreads -replace '\\', '/')'`nexit 1`n")
    $g0 = Invoke-Agent $m 'prune' (Get-PruneVars 0) 120
    Check 'prune gc: without -Apply no git gc runs (no GC line, the hook did not run)' ($g0.Code -eq 0 -and $g0.Out -notmatch '(?m)^GC\|' -and -not (Test-Path $gcMarker) -and $g0.Out -match 'RC-OK pruned')
    $g1v = Get-PruneVars 1; $g1v['TestPrunePriorityFile'] = $gcPrio
    $g1 = Invoke-Agent $m 'prune' $g1v 120
    Check 'prune gc: -Apply runs git gc --auto in repo.git (the pre-auto-gc hook ran) and reports GC|ok' ($g1.Code -eq 0 -and (Test-Path $gcMarker) -and $g1.Out -match '(?m)^GC\|ok\r?$' -and $g1.Out -match 'RC-OK pruned')
    # Q7t S3: the unattended prune runs beside jobs: the agent is BelowNormal (git inherits it) and git packs with 2 threads (the hook reads the `-c` option through git's own environment)
    Check "prune load (Q7t S3): the agent ran at BelowNormal priority ($(Read-File $gcPrio)) and gc with pack.threads=2 (the hook saw '$(Read-File $gcThreads)')" ((Read-File $gcPrio) -eq 'BelowNormal' -and (Read-File $gcThreads) -eq '2')
    & { $ErrorActionPreference = 'Continue'; git --git-dir $gcGit config gc.auto notanumber *> $null }
    $g2 = Invoke-Agent $m 'prune' (Get-PruneVars 1) 120
    Check 'prune gc: a git gc that fails is a line (GC|failed|exit N) and the prune still ends RC-OK' ($g2.Code -eq 0 -and $g2.Out -match '(?m)^GC\|failed\|exit \d+\r?$' -and $g2.Out -match 'RC-OK pruned')
    # Q7t S1 (disk): a gc that was ended leaves objects\pack\tmp_pack_* (git removes it only after 2 weeks). Before gc the prune deletes the ones older than an hour (tmp_pack_*, tmp_idx_*, .tmp-*-pack*,
    # objects\tmp_obj_*), never a younger one (a push in flight writes its own); without -Apply nothing is deleted. A disk with less free than the objects' size + 1 GB skips the gc (the hook TestGcFreeMb is the reading).
    & { $ErrorActionPreference = 'Continue'; git --git-dir $gcGit config gc.auto 1 *> $null }
    $tmpOld = @("$gcGit\objects\pack\tmp_pack_old", "$gcGit\objects\pack\tmp_idx_old", "$gcGit\objects\pack\.tmp-1-pack-old", "$gcGit\objects\tmp_obj_old")
    $tmpNew = @("$gcGit\objects\pack\tmp_pack_new", "$gcGit\objects\tmp_obj_new")
    New-Item -ItemType Directory -Force "$gcGit\objects\pack" | Out-Null
    foreach ($f in $tmpOld + $tmpNew) { [IO.File]::WriteAllText($f, 'x') }
    foreach ($f in $tmpOld) { [IO.File]::SetLastWriteTimeUtc($f, [DateTime]::UtcNow.AddHours(-2)) }
    [void](Invoke-Agent $m 'prune' (Get-PruneVars 0) 120)
    Check 'prune temp (Q7t S1): without -Apply no temporary file is deleted' (@($tmpOld | Where-Object { -not (Test-Path -LiteralPath $_) }).Count -eq 0)
    [void](Invoke-Agent $m 'prune' (Get-PruneVars 1) 120)
    Check 'prune temp (Q7t S1): -Apply deletes the temporary packs, indexes and objects older than an hour and keeps the younger ones' (@($tmpOld | Where-Object { Test-Path -LiteralPath $_ }).Count -eq 0 -and @($tmpNew | Where-Object { -not (Test-Path -LiteralPath $_) }).Count -eq 0)
    Remove-Item -LiteralPath $gcMarker -Force -ErrorAction SilentlyContinue
    $lowV = Get-PruneVars 1; $lowV['TestGcFreeMb'] = 100
    $low = Invoke-Agent $m 'prune' $lowV 120
    Check "prune low disk (Q7t S1): 100 MB free is less than the objects + 1024 MB: GC|skipped|low disk, git gc did not run, the prune ends RC-OK ($(($low.Out -split "`r?`n" | Where-Object { $_ -like 'GC|*' }) -join ' '))" ($low.Out -match '(?m)^GC\|skipped\|low disk' -and -not (Test-Path $gcMarker) -and $low.Out -match 'RC-OK pruned')
    $freeV = Get-PruneVars 1; $freeV['TestGcFreeMb'] = 10000000
    $free = Invoke-Agent $m 'prune' $freeV 120
    Check 'prune low disk (Q7t S1): plenty free: gc runs again (GC|ok, the hook ran)' ($free.Out -match '(?m)^GC\|ok\r?$' -and (Test-Path $gcMarker))
    # Q7t N6 (gc bound): a pre-auto-gc hook that never ends and a caller that waits 30 s: the gc is ended after what the call has left (30 - 10 - the call's age), `GC|failed|ended after N s`, the hook's process
    # is gone; a caller of 10 s has nothing left (10 - 10 - age < 0): `GC|skipped|no time left in this call`.
    $hzg = 700 + (Get-Random -Maximum 200)
    [IO.File]::WriteAllText("$gcGit\hooks\pre-auto-gc", "#!/bin/sh`nexec sleep $hzg`n")
    $gb = Invoke-Agent $m 'prune' (Get-PruneVars 1) 30
    Check "prune gc bound (Q7t N6): a hook that never ends and a 30 s caller: GC|failed|ended after N s, the prune ends RC-OK ($(($gb.Out -split "`r?`n" | Where-Object { $_ -like 'GC|*' }) -join ' '))" ($gb.Code -eq 0 -and $gb.Out -match '(?m)^GC\|failed\|ended after \d+ s\r?$' -and $gb.Out -match 'RC-OK pruned')
    Check "prune gc bound (Q7t N6): no hook process (sleep $hzg) is left" (Wait-Until { @(Get-CimInstance Win32_Process -Filter "Name='sleep.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match "sleep(\.exe)?""?\s+$hzg" }).Count -eq 0 } 30)
    $gs = Invoke-Agent $m 'prune' (Get-PruneVars 1) 10
    Check 'prune gc bound (Q7t N6): a 10 s caller leaves nothing for the gc: GC|skipped|no time left in this call' ($gs.Out -match '(?m)^GC\|skipped\|no time left in this call\r?$' -and $gs.Out -match 'RC-OK pruned')
    # Q8t 1: the size walk's time is not the gc's: the walk is delayed 8 s (TestGcWalkMs) in a 30 s call (20 s less the call's age at the walk), so the gc bound is what is left after it, at most 12 s.
    $wv = Get-PruneVars 1; $wv['TestGcWalkMs'] = 8000
    $gw = Invoke-Agent $m 'prune' $wv 30
    $gwN = if ($gw.Out -match '(?m)^GC\|failed\|ended after (\d+) s\r?$') { [int]$Matches[1] } else { -1 }
    Check "prune gc bound (Q8t 1): the gc's bound is computed after the size walk (a walk of 8 s in a 30 s call: ended after $gwN s, 0 to 12)" ($gwN -ge 0 -and $gwN -le 12 -and $gw.Out -match 'RC-OK pruned')
    Check "prune gc bound (Q8t 1): no hook process (sleep $hzg) is left after the walk case" (Wait-Until { @(Get-CimInstance Win32_Process -Filter "Name='sleep.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match "sleep(\.exe)?""?\s+$hzg" }).Count -eq 0 } 30)
    # Q8t 2: the lock files a killed gc left (gc.pid.lock, objects\info\commit-graph.lock, objects\info\commit-graphs\*.lock, objects\pack\multi-pack-index.lock) are swept when older than an hour, never a younger
    # one. The hook lets the gc go on (exit 0), so a stale gc.pid.lock would make it fail with 128 (git dies on a lock file that exists). The gc packs the 3000 blobs: this is the last case that needs them.
    $lkOld = @("$gcGit\gc.pid.lock", "$gcGit\objects\info\commit-graph.lock", "$gcGit\objects\info\commit-graphs\graph-old.lock", "$gcGit\objects\pack\multi-pack-index.lock")
    New-Item -ItemType Directory -Force "$gcGit\objects\info\commit-graphs" | Out-Null
    foreach ($f in $lkOld) { [IO.File]::WriteAllText($f, 'x'); [IO.File]::SetLastWriteTimeUtc($f, [DateTime]::UtcNow.AddHours(-2)) }
    [IO.File]::WriteAllText("$gcGit\hooks\pre-auto-gc", "#!/bin/sh`necho ran > '$($gcMarker -replace '\\', '/')'`nexit 0`n")
    Remove-Item -LiteralPath $gcMarker -Force -ErrorAction SilentlyContinue
    $lk = Invoke-Agent $m 'prune' (Get-PruneVars 1) 120
    Check "prune gc locks (Q8t 2): aged gc.pid.lock, commit-graph.lock, commit-graphs\*.lock and multi-pack-index.lock are swept, the hook ran and the gc is GC|ok ($(($lk.Out -split "`r?`n" | Where-Object { $_ -like 'GC|*' }) -join ' '))" (@($lkOld | Where-Object { Test-Path -LiteralPath $_ }).Count -eq 0 -and (Test-Path $gcMarker) -and $lk.Out -match '(?m)^GC\|ok\r?$')
    # (the gc packed the blobs: new loose ones make the next auto gc needed again)
    $blob2 = foreach ($bn in 1..3000) { $bp = "$blobDir\c$bn.txt"; [IO.File]::WriteAllText($bp, "gc blob again $bn"); $bp }
    [IO.File]::WriteAllText("$work\gcblobs2.lst", (($blob2 -join "`n") + "`n"))
    & { $ErrorActionPreference = 'Continue'; cmd /c "git --git-dir `"$gcGit`" hash-object -w --stdin-paths < `"$work\gcblobs2.lst`" > nul" *> $null }
    [IO.File]::WriteAllText("$gcGit\gc.pid.lock", 'x')
    Remove-Item -LiteralPath $gcMarker -Force -ErrorAction SilentlyContinue
    $lk2 = Invoke-Agent $m 'prune' (Get-PruneVars 1) 120
    Check "prune gc locks (Q8t 2): a young gc.pid.lock stays (git refuses the gc: GC|failed|exit N, the prune ends RC-OK) ($(($lk2.Out -split "`r?`n" | Where-Object { $_ -like 'GC|*' }) -join ' '))" ((Test-Path -LiteralPath "$gcGit\gc.pid.lock") -and $lk2.Out -match '(?m)^GC\|failed\|exit \d+\r?$' -and $lk2.Out -match 'RC-OK pruned')
    Remove-Item -LiteralPath "$gcGit\gc.pid.lock" -Force -ErrorAction SilentlyContinue
    # Q8t 4: the free space is read with GetDiskFreeSpaceEx on the Root itself (a mounted folder reads its own volume, a UNC path is no drive letter): the agent's function, compiled from its text,
    # reads what an independent GetDiskFreeSpaceEx call reads for this machine's root (within 512 MB: other processes write), and an unreachable UNC path gives nothing, never an error.
    $agentAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'remote\agent.ps1'), [ref]$null, [ref]$null)
    $agentFns = @($agentAst.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Add-MqSize', 'Get-FreeBytes' }, $true) | ForEach-Object { $_.Extent.Text })
    . ([scriptblock]::Create(($agentFns -join "`n")))
    Add-Type -Namespace MqTest -Name Disk -MemberDefinition '[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool GetDiskFreeSpaceEx(string d, out ulong a, out ulong t, out ulong f);'
    [uint64]$dfA = 0; [uint64]$dfT = 0; [uint64]$dfF = 0
    $dfOk = [MqTest.Disk]::GetDiskFreeSpaceEx("$root\", [ref]$dfA, [ref]$dfT, [ref]$dfF)
    $dfAgent = Get-FreeBytes $root
    Check "disk free (Q8t 4): the agent's reading for the test root ($dfAgent) equals GetDiskFreeSpaceEx's ($dfA) within 512 MB" ($agentFns.Count -eq 2 -and $dfOk -and $null -ne $dfAgent -and [Math]::Abs([double]$dfAgent - [double]$dfA) -lt 512MB)
    $uncThrew = $false; $uncVal = 'none'
    try { $uncVal = Get-FreeBytes '\\mq-no-such-host.invalid\share' } catch { $uncThrew = $true }
    Check 'disk free (Q8t 4): a UNC path that cannot be reached gives no reading and no error' (-not $uncThrew -and $null -eq $uncVal)
    # Q9t 3: the probe's free_gb is the same reading (GetDiskFreeSpaceEx on the Root: a mounted folder or a UNC root is no drive letter), within 1 GB of the independent one
    $pkv = @{}; foreach ($l in ((Invoke-Agent $m 'probe' @{} 90).Out -split "`r?`n")) { if ($l -match '^(\w+)=(.*)$') { $pkv[$Matches[1]] = $Matches[2].Trim() } }
    $pkGb = if ("$($pkv.free_gb)" -match '^\d+$') { [int]$pkv.free_gb } else { -1 }
    Check "probe free_gb (Q9t 3): the probe's free_gb ($($pkv.free_gb)) is GetDiskFreeSpaceEx's reading ($([int]($dfA / 1GB)) GB) within 1 GB" ($dfOk -and $pkGb -ge 0 -and [Math]::Abs($pkGb - [int]($dfA / 1GB)) -le 1)
    # Q9t 4: free space that cannot be read (the hook; a compile that is refused, a full %TEMP%) is no licence to gc unchecked: GC|skipped|free space unreadable, the hook did not run
    Remove-Item -LiteralPath $gcMarker -Force -ErrorAction SilentlyContinue
    $nonV = Get-PruneVars 1; $nonV['TestGcFreeMb'] = 'none'
    $non = Invoke-Agent $m 'prune' $nonV 120
    Check "prune free space unreadable (Q9t 4): GC|skipped|free space unreadable, git gc did not run, the prune ends RC-OK ($(($non.Out -split "`r?`n" | Where-Object { $_ -like 'GC|*' }) -join ' '))" ($non.Out -match '(?m)^GC\|skipped\|free space unreadable\r?$' -and -not (Test-Path $gcMarker) -and $non.Out -match 'RC-OK pruned')
    # Q9t 1: the call's age is a Stopwatch, not the wall clock minus the process's start: a step of Get-Date (2 h forward or back) does not move what Get-CallLeftMs says (a 60 s caller, a few seconds in: 45 to 50 s left)
    $clkFn = @($agentAst.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-CallLeftMs' }, $true) | ForEach-Object { $_.Extent.Text })
    . ([scriptblock]::Create(($clkFn -join "`n")))
    $MqCallSec = 60; $script:CallClock = [Diagnostics.Stopwatch]::StartNew()
    $clk0 = Get-CallLeftMs
    function Get-Date { [DateTime]::Now.AddHours(2) }
    $clkFwd = Get-CallLeftMs
    function Get-Date { [DateTime]::Now.AddHours(-2) }
    $clkBack = Get-CallLeftMs
    Remove-Item Function:\Get-Date; Remove-Variable MqCallSec
    Check "call clock (Q9t 1): Get-CallLeftMs ($clk0 ms) does not move with a wall clock 2 h forward ($clkFwd) or 2 h back ($clkBack)" ($clkFn.Count -eq 1 -and $clk0 -gt 45000 -and $clk0 -le 50000 -and [Math]::Abs($clkFwd - $clk0) -lt 2000 -and [Math]::Abs($clkBack - $clk0) -lt 2000)
    # Q10t M1: when Add-Type cannot compile (a full %TEMP%) the reading is the drive's own counter, not nothing: Get-FreeBytes with Add-MqSize that throws is a number within 1 GB of
    # GetDiskFreeSpaceEx's (nothing before: the probe's free_gb was empty, the admission skipped the disk check). A root that is no drive letter still reads nothing.
    function Add-MqSize { throw 'test: Add-Type refused' }
    $noAt = Get-FreeBytes $root; $noAtUnc = Get-FreeBytes '\\mq-no-such-host.invalid\share'
    . ([scriptblock]::Create(($agentFns -join "`n")))      # the real Add-MqSize again
    Check "disk free (Q10t M1): with Add-Type refused Get-FreeBytes ($noAt) is a number within 1 GB of GetDiskFreeSpaceEx's ($dfA); a UNC root reads nothing" ($dfOk -and $null -ne $noAt -and $noAt -is [long] -and [Math]::Abs([double]$noAt - [double]$dfA) -lt 1GB -and $null -eq $noAtUnc)
    # ... and end to end: TEMP and TMP point at a folder that does not exist (the compile writes there): the probe's free_gb is a number within 1 GB, and the prune (whose size walks need the compile too) still ends RC-OK
    $noDrive = [char[]]'ZYXWVUTSRQPONM' | Where-Object { -not (Test-Path -LiteralPath "${_}:\") } | Select-Object -First 1
    $keepTmp = @($env:TEMP, $env:TMP); $env:TEMP = $env:TMP = "${noDrive}:\mq-no-such-temp"
    try {
        $tkv = @{}; foreach ($l in ((Invoke-Agent $m 'probe' @{} 90).Out -split "`r?`n")) { if ($l -match '^(\w+)=(.*)$') { $tkv[$Matches[1]] = $Matches[2].Trim() } }
        Remove-Item -LiteralPath $gcMarker -Force -ErrorAction SilentlyContinue
        $tnon = Invoke-Agent $m 'prune' (Get-PruneVars 1) 120
    } finally { $env:TEMP = $keepTmp[0]; $env:TMP = $keepTmp[1] }
    $tkGb = if ("$($tkv.free_gb)" -match '^\d+$') { [int]$tkv.free_gb } else { -1 }
    Check "probe free_gb (Q10t M1): TEMP on a drive that does not exist (${noDrive}:), Add-Type cannot compile: the probe's free_gb ($($tkv.free_gb)) is a number within 1 GB of GetDiskFreeSpaceEx's ($([int]($dfA / 1GB)) GB)" ($dfOk -and $tkGb -ge 0 -and [Math]::Abs($tkGb - [int]($dfA / 1GB)) -le 1)
    Check "prune, no compile (Q10t M1): the size walks fall back to cmdlets: the prune lists its worktrees (WT lines) and ends RC-OK with a GC line (it died at the first size walk) ($(($tnon.Out -split "`r?`n" | Where-Object { $_ -like 'GC|*' }) -join ' '); code $($tnon.Code) $($tnon.Err.Trim()))" ($tnon.Out -match '(?m)^WT\|' -and $tnon.Out -match '(?m)^GC\|' -and $tnon.Out -match 'RC-OK pruned')
    # Q10t L1: the call's clock starts when the bootstrap started, not when the script arrived: the script is held back 8 s (a slow ssh handshake, a stalled link) in a 60 s caller (watchdog 80 s): Get-CallLeftMs says
    # 60 - 10 - the 8 s less the PowerShell start (at most 5 s of it), not 50
    $lateText = (Get-WatchdogText $m 80) + (Get-AgentScript $m 'probe' @{})
    $lateCut = $lateText.IndexOf('switch ($Action) {')
    $lateText = $lateText.Substring(0, $lateCut) + "`nOut-Line ('LEFT=' + (Get-CallLeftMs))`n"
    $lateCall = Get-CallArgs $m $false
    $latePsi = New-Object Diagnostics.ProcessStartInfo $lateCall.File, $lateCall.Args
    $latePsi.RedirectStandardInput = $true; $latePsi.RedirectStandardOutput = $true; $latePsi.RedirectStandardError = $true; $latePsi.UseShellExecute = $false; $latePsi.CreateNoWindow = $true
    $lateP = New-Object Diagnostics.Process; $lateP.StartInfo = $latePsi; Start-ProcessPlainStdin $lateP
    $lateOut = $lateP.StandardOutput.ReadToEndAsync(); $lateErr = $lateP.StandardError.ReadToEndAsync()
    try {
        [void]$lateP.WaitForExit(8000)      # (the process stays: it is waiting for the script)
        $lateBytes = ConvertTo-CallBytes $m $lateText
        $lateP.StandardInput.BaseStream.Write($lateBytes, 0, $lateBytes.Length); $lateP.StandardInput.Close()
        if (-not $lateP.WaitForExit(60000)) { try { $lateP.Kill() } catch { } }
    } finally { if (-not $lateP.HasExited) { try { $lateP.Kill() } catch { } } }
    $lateLeft = if ($lateOut.Wait(10000) -and $lateOut.Result -match '(?m)^LEFT=(-?\d+)') { [int]$Matches[1] } else { -1 }
    Check "call clock (Q10t L1): the script arrived 8 s late in a 60 s caller: Get-CallLeftMs ($lateLeft ms) is 30 to 47 s (about 49.7 s when the clock starts after the script arrived)" ($lateCut -gt 0 -and $lateLeft -gt 30000 -and $lateLeft -le 47000)
    Remove-Item -LiteralPath "$gcGit\hooks\pre-auto-gc" -Force -ErrorAction SilentlyContinue
    # (the 3000 blobs above are unreachable: packed away and pruned now, so that no later push finds repo.git over git's own auto-gc threshold)
    & { $ErrorActionPreference = 'Continue'; git --git-dir $gcGit config --unset gc.auto *> $null; git --git-dir $gcGit gc --prune=now --quiet *> $null }

    # 13b. A UTF-8 console input encoding (chcp 65001, a hosted CI runner's console) gives a redirected stdin a BOM unless the start is plain (Start-ProcessPlainStdin; the agent's Invoke-GitBounded
    # does the same inline). The encoding of THIS process's console is forced to UTF-8 here, so a regression shows on a normal console (437, 850, 1252) and not on CI only; it is put back in the finally.
    Add-Type -Namespace MqTest -Name Cp -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint GetConsoleCP();'
    $bomKeep = $null; $bomCanSet = $true
    try { $bomKeep = [Console]::InputEncoding; [Console]::InputEncoding = [Text.Encoding]::UTF8 } catch { $bomCanSet = $false }
    if (-not $bomCanSet) { Write-Host 'SKIP: console input encoding (13b): this process has no console whose encoding can be set' } else {
        try {
            $bomRepo = Join-Path $work 'bomrepo'; New-Item -ItemType Directory $bomRepo | Out-Null
            & { $ErrorActionPreference = 'Continue'; git -C $bomRepo init -q *> $null; git -C $bomRepo -c user.name=t -c user.email=t@t commit -q --allow-empty -m init *> $null; git -C $bomRepo update-ref refs/heads/bom1 HEAD *> $null; git -C $bomRepo update-ref refs/heads/bom2 HEAD *> $null; git -C $bomRepo update-ref refs/heads/bom3 HEAD *> $null }
            $bomText = $agentAst.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-GitBounded' }, $true) | ForEach-Object { $_.Extent.Text }
            . ([scriptblock]::Create($bomText))
            $bomRef = { param($n) & { $ErrorActionPreference = 'Continue'; "$(git -C $bomRepo rev-parse --verify -q "refs/heads/$n" 2>$null)".Trim() } }
            # a UTF-8 console: the call reaches the worker's script whole (a BOM before the base64 bootstrap ended every call with 1), the console's encoding is the one it was
            $bomR = Invoke-RemoteText $m 'Write-Output "bom-ok"' 60
            Check "console input encoding (13b): with a UTF-8 console Invoke-RemoteText gets through (code $($bomR.Code), '$($bomR.Out.Trim())' $($bomR.Err.Trim())) and the console's encoding keeps its preamble" ($bomR.Code -eq 0 -and $bomR.Out -match 'bom-ok' -and [Console]::InputEncoding.GetPreamble().Length -eq 3)
            # the agent's git call: `update-ref --stdin` with one delete line (git read a BOM as part of the command, `unknown command`)
            $bomG = Invoke-GitBounded @('-C', $bomRepo, 'update-ref', '--stdin') "delete refs/heads/bom1`n" 30000
            Check "console input encoding (13b): with a UTF-8 console Invoke-GitBounded's update-ref --stdin deletes the ref (code $bomG) and the console's encoding keeps its preamble" ($bomG -eq 0 -and -not (& $bomRef 'bom1') -and (& $bomRef 'bom2') -and [Console]::InputEncoding.GetPreamble().Length -eq 3)
            # a console without a preamble (437) is left alone: its code page is the same after the call (the agent used to set UTF-8 on every call: 437 became 65001)
            [Console]::InputEncoding = [Text.Encoding]::GetEncoding(437)
            $bomCp0 = [MqTest.Cp]::GetConsoleCP()
            $bomG2 = Invoke-GitBounded @('-C', $bomRepo, 'update-ref', '--stdin') "delete refs/heads/bom2`n" 30000
            Check "console input encoding (13b): a 437 console keeps its code page across Invoke-GitBounded ($bomCp0 before, $([MqTest.Cp]::GetConsoleCP()) after; code $bomG2)" ($bomCp0 -eq 437 -and [MqTest.Cp]::GetConsoleCP() -eq 437 -and $bomG2 -eq 0 -and -not (& $bomRef 'bom2'))
            $bomR2 = Invoke-RemoteText $m 'Write-Output "bom-ok"' 60
            Check "console input encoding (13b): a 437 console keeps its code page across Invoke-RemoteText (code $($bomR2.Code); $([MqTest.Cp]::GetConsoleCP()) after)" ($bomR2.Code -eq 0 -and $bomR2.Out -match 'bom-ok' -and [MqTest.Cp]::GetConsoleCP() -eq 437)
            # no console (the setter throws) and a UTF-8 getter: the BOM cannot be removed, so the call is not started: 255 with the reason. A getter without a preamble starts it as it is.
            $bomNo = & {
                function Get-ConsoleInputEncoding { [Text.Encoding]::UTF8 }
                function Set-ConsoleInputEncoding([Text.Encoding]$e) { throw 'test: no console' }
                Invoke-RemoteText $m 'Write-Output "bom-ok"' 60
            }
            Check "console input encoding (13b): a BOM that cannot be removed (no console) ends the call before it starts: 255 'rc: the console input encoding adds a BOM and cannot be changed (no console)' (code $($bomNo.Code); '$($bomNo.Err.Trim())')" ($bomNo.Code -eq 255 -and $bomNo.Err -eq 'rc: the console input encoding adds a BOM and cannot be changed (no console)' -and -not $bomNo.Out)
            $bomPlain = & {
                function Get-ConsoleInputEncoding { [Text.Encoding]::GetEncoding(437) }
                function Set-ConsoleInputEncoding([Text.Encoding]$e) { throw 'test: no console' }
                Invoke-RemoteText $m 'Write-Output "bom-ok"' 60
            }
            Check "console input encoding (13b): an encoding without a preamble that cannot be set is no reason to refuse (code $($bomPlain.Code))" ($bomPlain.Code -eq 0 -and $bomPlain.Out -match 'bom-ok')
        } finally { try { [Console]::InputEncoding = $bomKeep } catch { } }
    }

    # 14. the sync commit refuses files that must not travel (a scratch repository; objects counted before and after)
    $scratch = Join-Path $work 'scratch'; New-Item -ItemType Directory $scratch | Out-Null
    git -C $scratch init -q; Set-Content "$scratch\a.txt" 'a'; git -C $scratch add -A | Out-Null; git -C $scratch -c user.name=t -c user.email=t@t commit -q -m init
    Set-Content "$scratch\tool.exe" 'MZ'
    $objs = { @(Get-ChildItem "$scratch\.git\objects" -Recurse -File).Count }
    $n0 = & $objs
    $dry = @('-DryRun', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"')
    $r = Wait-Remote (Start-Remote $dry $scratch)
    Check 'untracked guard: an untracked tool.exe stops the sync (exit 1, named), no new git object' ($r.Code -eq 1 -and $r.Out -match 'tool\.exe' -and (& $objs) -eq $n0)
    $r = Wait-Remote (Start-Remote (@('-AllowUntracked', 'tool.exe') + $dry) $scratch)
    Check 'untracked guard: -AllowUntracked <glob> lets it through' ($r.Code -eq 0 -and $r.Out -match 'sync commit')
    Remove-Item "$scratch\tool.exe"
    Set-Content "$scratch\.env.local" 'k=v'
    $r = Wait-Remote (Start-Remote $dry $scratch)
    Check 'untracked guard: .env* is refused' ($r.Code -eq 1 -and $r.Out -match '\.env\.local')
    Remove-Item "$scratch\.env.local"
    $fs = [IO.File]::Create("$scratch\big.bin"); $fs.SetLength(21MB); $fs.Dispose()
    $r = Wait-Remote (Start-Remote $dry $scratch)
    Check 'untracked guard: a file over 20 MB is refused' ($r.Code -eq 1 -and $r.Out -match 'big\.bin')
    Remove-Item "$scratch\big.bin"; Set-Content "$scratch\notes.txt" 'fine'
    $r = Wait-Remote (Start-Remote $dry $scratch)
    Check 'untracked guard: an ordinary untracked file goes through' ($r.Code -eq 0)

    $running = { $d = & $watch; $d -and ((Get-Content "$($d.FullName)\state" -ErrorAction SilentlyContinue) -eq 'running') }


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
    $j = Get-Content $rf -Raw | ConvertFrom-Json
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
    $agentCall = Join-Path $work 'agent-call.ps1'
    Set-Content $agentCall (@(
        'param([string]$Action, [string]$VarsFile, [string]$OutFile, [int]$Timeout = 90)',
        '$ErrorActionPreference = ''Stop''',
        '. (Join-Path $env:MQ_TEST_REPO ''lib\remote-lib.ps1'')',
        '$m = Resolve-Machine (Import-Machines $env:MQ_MACHINES) ''local''',
        '$r = Invoke-Agent $m $Action (Import-Clixml $VarsFile) $Timeout',
        '[IO.File]::WriteAllText($OutFile, "CODE=$($r.Code)`n$($r.Out)")') -join "`n")
    function Get-PruneVars([int]$apply) { [ordered]@{ KeepB64 = $keepB64; Repo = $repoId; Clone = $cloneDir; Leased = ''; BudgetGb = 0; Apply = $apply } }
    function Get-WtLine([string]$text, [string]$name) { @($text -split "`r?`n" | Where-Object { $_ -like "WT|$name|*" })[0] }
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
    $pr1 = (Invoke-Agent $m 'prune' (Get-PruneVars 1) 120).Out
    Check 'prune rename: a folder with an open file inside is skipped whole (no half-deleted folder: both files stay)' ((Test-Path "$root\wt\half\a.txt") -and (Test-Path "$root\wt\half\b.txt") -and (Get-WtLine $pr1 'half') -match '\|stale\|0$')
    Check 'prune trash: a leftover .trash-* folder is removed and never listed as a worktree' (-not (Test-Path "$root\wt\.trash-left") -and $pr1 -notmatch 'trash')
    $openFile.Dispose()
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


    # 20b. the hang rule (the runner's own watchdog, on the Job Object's CPU counter), the runner's own time limit, and a stop by hand.
    # The idle command is `ping`: it prints a line a second (so the log keeps growing: output is not progress) and uses no CPU.
    function Get-Pings([string]$size) { @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE'" | Where-Object { $_.CommandLine -like "*-l $size 127.0.0.1*" -and $_.CreationDate -ge $testStart }) }
    # the new run's folder once its state is `running` (the process list is too slow on a busy machine to look for the ping meanwhile); '' when not in time
    function Wait-Running($watch, [string]$size, [int]$sec = 90) {
        $t = Get-Date; $d = $null; $st = ''; $n = 0
        while (((Get-Date) - $t).TotalSeconds -lt $sec) {
            $d = & $watch
            if ($d) { $st = Read-File "$($d.FullName)\state"; if ($st -eq 'running') { return $d.FullName }; $n = (Get-Pings $size).Count }
            Start-Sleep -Milliseconds 300
        }
        Write-Host "     (not running in time: run folder '$($d.FullName)', state '$st', pings $n)"; ''
    }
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
    # the job object takes the child with it: before, only the runner went and a hung git stayed (with its `index.lock`). Then the next run of the worktree removes a stale index.lock.
    $rf = Join-Path $work 'res-sync-child.json'
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('-IdleLimit', '0', '-ResultFile', "`"$rf`"", '--', 'ping.exe', '-n', '5', '-l', "$mk9", '127.0.0.1') $repo @{ MQ_REMOTE_TEST_SYNC_CHILD = $mk10; MQ_REMOTE_SYNC_LIMIT = 8 }
    $sync1 = Wait-Until { @(Get-Pings $mk10).Count -ge 1 } 30
    $r = Wait-Remote $poller 90
    $srd = & $watch
    Check "sync child: the hook's ping ran during the sync ($sync1) and the poller gave the run up as infrastructure after the sync limit (exit $($r.Code))" ($sync1 -and $r.Code -eq 3 -and $r.Out -match 'syncing on .* for over 8 s')
    Check 'sync child: the stop took the runner AND its child: no ping of the case is left, the command never ran' ((Wait-Until { (Get-Pings $mk10).Count -eq 0 } 15) -and (Get-Pings $mk9).Count -eq 0 -and $srd -and (Test-Path "$($srd.FullName)\stop"))
    # A lock that a live git MAY hold stays (any live git.exe with no `-C`, whose working folder is unknown, keeps it: test\runner-index-lock.test.ps1 has every case); the sync then fails as
    # infrastructure and is retried. Here a git of anyone else on this machine can be alive for a moment, so the run is repeated (6 at most) until the lock is gone.
    $stale = "$root\wt\$wtName\.git\index.lock"
    Set-Content $stale 'left by a killed git'
    $staleTries = 0
    do { $staleTries++; $r = Wait-Remote (Start-Remote @('-IdleLimit', '0', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"')) } while (($r.Code -ne 0 -or (Test-Path $stale)) -and $staleTries -lt 6)
    Check "stale index.lock: the next sync of the worktree removes it and the run goes through (exit $($r.Code), $staleTries run(s))" ($r.Code -eq 0 -and -not (Test-Path $stale))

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
    $hz = 600 + (Get-Random -Maximum 300); $hookF = "$root\wt\$wtName\.git\hooks\reference-transaction"; $hookMark = Join-Path $work 'sync-hook-ran'; $ranMark = Join-Path $work 'sync-hook-command-ran'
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

    # 15. a retried `start` (its first call is still waiting for the runner's pid; a test hook delays that pid by 5 s): one runner, one pid for both
    # answers (the agent claims the run id with an exclusive file, and the runner holds runner.lock for its life)
    $b64 = { param($t) [Convert]::ToBase64String((New-Object Text.UTF8Encoding $false).GetBytes($t)) }
    function New-StartVars([string]$id, [bool]$delay, [string]$ref = 'wip/none', [string]$commit = ('0' * 40)) {
        if ($delay) { $env:MQ_REMOTE_TEST_DELAY_BEFORE_PID_MS = '5000' }
        try { $jt = New-JobFile $m ([ordered]@{ RunId = $id; Worktree = "claim-$id"; Ref = $ref; Commit = $commit; Command = @('cmd', '/c', 'exit 0'); RepoId = ''; OwnerPath = ''; Clone = '' }) }
        finally { Remove-Item Env:MQ_REMOTE_TEST_DELAY_BEFORE_PID_MS -ErrorAction SilentlyContinue }
        $f = Join-Path $work "start-vars-$id.xml"
        Export-Clixml -Path $f -InputObject ([ordered]@{ RunId = $id; JobB64 = (& $b64 $jt); RunnerB64 = (& $b64 (Get-RunnerText $m)); Interactive = 0 })
        $f
    }
    $agentStart = Join-Path $work 'agent-start.ps1'
    Set-Content $agentStart @'
param([string]$VarsFile)
$ErrorActionPreference = 'Stop'
. (Join-Path $env:MQ_TEST_REPO 'lib\remote-lib.ps1')
$m = Resolve-Machine (Import-Machines $env:MQ_MACHINES) 'local'
$r = Invoke-Agent $m 'start' (Import-Clixml $VarsFile) 90
Write-Output ("CODE=$($r.Code) OUT=$($r.Out.Trim()) ERR=$($r.Err.Trim())")
'@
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
    # (a ref the runner can fetch: an empty commit pushed to the test machine's repository by hand, outside the run refs the runners delete; the runs below use worktrees of their own)
    $seed = Join-Path $work 'seed'; New-Item -ItemType Directory -Force $seed | Out-Null
    & { $ErrorActionPreference = 'Continue'      # (a native command's stderr text is not an error here)
        git init -q $seed *> $null; git -C $seed -c user.name=t -c user.email=t@t commit -q --allow-empty -m seed *> $null
        if (-not (Test-Path "$root\repo.git\HEAD")) { git init --bare -q "$root\repo.git" *> $null }
        git -C $seed push -q "$root\repo.git" HEAD:refs/heads/wip/two-starts *> $null }
    $seedSha = (git -C $seed rev-parse HEAD).Trim()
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
    $pc = Join-Path $work 'project.psd1'
    Write-TestFile $pc "@{ Name = 'tp'; Prefix = 'zz'; SyncDenyPath = @('*secret*'); SyncMaxMb = 2 }"
    Write-TestFile (Join-Path $mhome 'machines\local.psd1') "@{ Alias = 'local'; Os = 'windows'; Root = '$root'; MaxJobs = 1; Transport = 'local'; Env = @{ RC_MACHINE_VAR = 'from-machine'; RC_BOTH = 'machine' }; PathAppend = @('%TEMP%\mq-path-test') }"
    $pv = @{ MQ_PROJECT_CONFIG = $pc }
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

    # 23. submodules in the sync (docs/transport/sync.md, "Submodules"): a parent with a submodule that has a nested one, uncommitted and untracked files at both levels, and
    #     URLs nothing can reach (the machine must be sent what the controller has, never fetch). Plain git repositories at the submodule paths,
    #     `git submodule add <url> <path>` on an existing repository records them without a clone.
    function Invoke-G([string]$dir, [string[]]$a) { & git -c user.name=t -c user.email=t@t -C $dir @a | Out-Null }
    function New-SubParent([string]$dir) {
        # a parent `dir` with libs/sub (files s1.txt, s2.txt) holding a nested submodule `inner` (n.txt), all committed
        New-Item -ItemType Directory -Force $dir | Out-Null
        git init -q $dir; Set-Content "$dir\p.txt" 'p1'; Invoke-G $dir @('add', '-A'); Invoke-G $dir @('commit', '-q', '-m', 'init')
        $s = "$dir\libs\sub"; New-Item -ItemType Directory -Force $s | Out-Null
        git init -q $s; Set-Content "$s\s1.txt" 's1-orig'; Set-Content "$s\s2.txt" 's2-orig'; Invoke-G $s @('add', '-A'); Invoke-G $s @('commit', '-q', '-m', 'sub')
        New-Item -ItemType Directory -Force "$s\inner" | Out-Null
        git init -q "$s\inner"; Set-Content "$s\inner\n.txt" 'n-orig'; Invoke-G "$s\inner" @('add', '-A'); Invoke-G "$s\inner" @('commit', '-q', '-m', 'inner')
        Invoke-G $s @('submodule', 'add', '-q', 'https://invalid.invalid/inner.git', 'inner'); Invoke-G $s @('commit', '-q', '-m', 'add inner')
        Invoke-G $dir @('submodule', 'add', '-q', 'https://invalid.invalid/sub.git', 'libs/sub'); Invoke-G $dir @('commit', '-q', '-m', 'add sub')
    }
    $okRun = @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"')
    Check 'submodule key: the keys of libs/sub and libs/sub/inner are the ones remote/runner.* compute (pinned)' ((Get-SubKey 'libs/sub') -eq '2848795fc7d0df61' -and (Get-SubKey 'libs/sub/inner') -eq '4f4cb1834023d0f6')
    $par = Join-Path $work 'sm\par'; New-SubParent $par
    $sub = "$par\libs\sub"; $inner = "$sub\inner"
    Check 'submodule setup: the parent has the gitlink and the URL is one nothing reaches' ((git -C $par ls-files -s libs/sub) -match '^160000 ' -and (Get-Content "$par\.gitmodules" -Raw) -match 'invalid\.invalid')
    Set-Content "$sub\s1.txt" 's1-changed'; Set-Content "$sub\new.txt" 'new-untracked'; Set-Content "$inner\n.txt" 'n-changed'; Set-Content "$inner\nn.txt" 'nn-untracked'; Set-Content "$par\p.txt" 'p2'
    $subHeadBefore = git -C $sub rev-parse HEAD; $subStatusBefore = (git -C $sub status --porcelain) -join '|'
    $parKey = Get-WorktreeKey $par; $w = "$root\wt\$parKey"
    $r = Wait-Remote (Start-Remote $okRun $par) 120
    Check "submodules: the run ends with exit 0 (exit $($r.Code))" ($r.Code -eq 0)
    if ($r.Code -ne 0) { Write-Host $r.Out }
    Check 'submodules: the submodule and the nested one arrive with their uncommitted changes and untracked files' ((Read-File "$w\libs\sub\s1.txt") -eq 's1-changed' -and (Read-File "$w\libs\sub\s2.txt") -eq 's2-orig' -and (Read-File "$w\libs\sub\new.txt") -eq 'new-untracked' -and (Read-File "$w\libs\sub\inner\n.txt") -eq 'n-changed' -and (Read-File "$w\libs\sub\inner\nn.txt") -eq 'nn-untracked' -and (Read-File "$w\p.txt") -eq 'p2')
    Check 'submodules: the worker never needed the URL (.gitmodules still names the unreachable one) and each submodule is a repository on its own commit' ((Read-File "$w\.gitmodules") -match 'invalid\.invalid' -and (git -C "$w\libs\sub" rev-parse HEAD) -eq ((git -C $w ls-files -s libs/sub) -replace '^160000 ([0-9a-f]{40}) .*', '$1') -and (git -C "$w\libs\sub\inner" rev-parse HEAD) -eq ((git -C "$w\libs\sub" ls-files -s inner) -replace '^160000 ([0-9a-f]{40}) .*', '$1'))
    Check 'submodules: the run log names both (the nested one by its path from the top)' ($r.Out -match 'submodule libs/sub at ' -and $r.Out -match 'submodule libs/sub/inner at ' -and $r.Out -match 'submodules synced with it: libs/sub/inner \(.*\), libs/sub \(')
    Check 'submodules: the controller''s own submodules are untouched (same HEAD, same dirty state)' ((git -C $sub rev-parse HEAD) -eq $subHeadBefore -and ((git -C $sub status --porcelain) -join '|') -eq $subStatusBefore)
    # a second run: only s1.txt changed, so only that file is rewritten (the others keep their modification time)
    $mt = { $h = @{}; foreach ($f in @(Get-ChildItem $w -Recurse -File -Force | Where-Object { $_.FullName -notmatch '\\\.git(\\|$)' -and $_.Name -ne '.zz-owner' -and $_.Name -ne '.mq-owner' })) { $h[$f.FullName.Substring($w.Length)] = $f.LastWriteTimeUtc.Ticks }; $h }
    $mt1 = & $mt
    Set-Content "$sub\s1.txt" 's1-second'
    $r = Wait-Remote (Start-Remote $okRun $par) 120
    $mt2 = & $mt
    if ($r.Code -ne 0) { Write-Host $r.Out }
    $same = @($mt1.Keys | Where-Object { $_ -ne '\libs\sub\s1.txt' -and $mt2[$_] -ne $mt1[$_] })
    Check "submodules: a second run brings the changed file (exit $($r.Code))" ($r.Code -eq 0 -and (Read-File "$w\libs\sub\s1.txt") -eq 's1-second')
    Check "submodules: and rewrites only that file: $($mt1.Count - 1) others keep their mtime$(if ($same) { " (changed: $($same -join ', '))" })" ($mt1.Count -ge 6 -and $mt2['\libs\sub\s1.txt'] -ne $mt1['\libs\sub\s1.txt'] -and -not $same -and $mt2.Count -eq $mt1.Count)

    # the leak rules reach into the submodules (their own .gitignore too); nothing is written before the refusal (object counts of both submodules)
    $objs = { @(Get-ChildItem "$sub\.git\objects", "$inner\.git\objects" -Recurse -File).Count }
    $n0 = & $objs
    $dryP = @('-DryRun', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"')
    Set-Content "$inner\.env.local" 'k=v'
    $r = Wait-Remote (Start-Remote $dryP $par)
    Check 'submodule guard: an untracked .env.local in the nested submodule stops the sync (exit 1, named by its path from the top), no new object' ($r.Code -eq 1 -and $r.Out -match 'libs/sub/inner/\.env\.local' -and (& $objs) -eq $n0)
    $r = Wait-Remote (Start-Remote (@('-AllowUntracked', '.env*') + $dryP) $par)
    Check 'submodule guard: -AllowUntracked <glob> lets it through' ($r.Code -eq 0 -and $r.Out -match 'sync commit')
    Remove-Item "$inner\.env.local"
    Set-Content "$inner\my-secret.txt" 'k'
    $r = Wait-Remote (Start-Remote $dryP $par $pv)
    Check "submodule guard: the project's SyncDenyPath (*secret*) refuses a file inside the nested submodule" ($r.Code -eq 1 -and $r.Out -match 'libs/sub/inner/my-secret\.txt' -and $r.Out -match 'matches \*secret\*')
    Remove-Item "$inner\my-secret.txt"
    $fs = [IO.File]::Create("$sub\three.bin"); $fs.SetLength(3MB); $fs.Dispose()
    $r = Wait-Remote (Start-Remote $dryP $par $pv)
    Check "submodule guard: SyncMaxMb (2) is the limit inside a submodule too" ($r.Code -eq 1 -and $r.Out -match 'libs/sub/three\.bin' -and $r.Out -match 'over 2 MB')
    Remove-Item "$sub\three.bin"
    Write-TestFile (Join-Path $work 'sm-deny.psd1') "@{ Name = 'tp'; SyncDenyPath = @('libs/sub/vault/*') }"
    New-Item -ItemType Directory "$sub\vault" | Out-Null; Set-Content "$sub\vault\k.txt" 'k'
    $r = Wait-Remote (Start-Remote $dryP $par @{ MQ_PROJECT_CONFIG = (Join-Path $work 'sm-deny.psd1') })
    Check 'submodule guard: a SyncDenyPath written from the top (libs/sub/vault/*) matches inside the submodule' ($r.Code -eq 1 -and $r.Out -match 'libs/sub/vault/k\.txt' -and $r.Out -match 'matches libs/sub/vault/\*')
    Remove-Item -Recurse -Force "$sub\vault"
    Set-Content "$sub\.gitignore" 'ignored.exe'; Set-Content "$sub\ignored.exe" 'MZ'
    $r = Wait-Remote (Start-Remote $dryP $par)
    Check 'submodule guard: a file the submodule''s own .gitignore ignores is not refused (and does not travel)' ($r.Code -eq 0 -and $r.Out -match 'sync commit')

    # a submodule with no commit fails the sync (exit 1, named), before anything is written or sent
    $par2 = Join-Path $work 'sm\par2'; New-SubParent $par2
    Remove-Item -Recurse -Force "$par2\libs\sub"; git init -q "$par2\libs\sub"
    $key2 = Get-WorktreeKey $par2
    $r = Wait-Remote (Start-Remote $okRun $par2)
    Check "submodule without a commit: exit 1 and the message names it (exit $($r.Code))" ($r.Code -eq 1 -and $r.Out -match "submodule 'libs/sub' has no commit" -and -not (Test-Path "$root\wt\$key2"))
    # the same for a nested one
    $par3 = Join-Path $work 'sm\par3'; New-SubParent $par3
    Remove-Item -Recurse -Force "$par3\libs\sub\inner"; git init -q "$par3\libs\sub\inner"
    $r = Wait-Remote (Start-Remote $dryP $par3)
    Check 'submodule without a commit: a nested one too (exit 1, named by its path from the top)' ($r.Code -eq 1 -and $r.Out -match "submodule 'libs/sub/inner' has no commit")

    # a submodule that is not initialised here (an empty folder) is not sent: the run goes on and its folder stays empty
    $par4 = Join-Path $work 'sm\par4'; New-SubParent $par4
    Remove-Item -Recurse -Force "$par4\libs\sub"; New-Item -ItemType Directory "$par4\libs\sub" | Out-Null
    $key4 = Get-WorktreeKey $par4
    $r = Wait-Remote (Start-Remote $okRun $par4) 120
    Check "uninitialised submodule: not synced, said so, and the run is fine (exit $($r.Code))" ($r.Code -eq 0 -and $r.Out -match 'submodule libs/sub has no checkout here' -and (Test-Path "$root\wt\$key4\libs\sub") -and -not (Test-Path "$root\wt\$key4\libs\sub\.git") -and (Read-File "$root\wt\$key4\p.txt") -eq 'p1')

    # 24. the usage of a run (docs/transport/limits-and-usage.md, "Usage"). The stub commits 200 MB and burns 4 CPU-seconds of its own (its process time, not 4 s of the clock: on a loaded machine
    # it takes longer than 4 s and still burns the same CPU), and given a go file goes on until it exists.
    # `<run>\usage` is rewritten every tick; its final line (cpu_sec exact, peak_mb, avg_cores) is written before `exit`; the poll carries it as the 9th field, the result file
    # as peakCores, avgCores, cpuSec and runSec, the journal entry as attempts[].peakCores, avgCores, cpuSec; the probe has a `run=` line while it runs and `commit_free_gb`.
    $burn = Join-Path $work 'burn.ps1'
    Set-Content $burn '$b = New-Object byte[] (200MB); for ($i = 0; $i -lt $b.Length; $i += 4096) { $b[$i] = 1 }; [IO.File]::WriteAllText($args[0], "up"); $me = [Diagnostics.Process]::GetCurrentProcess(); $n = 0; while ($true) { $x = 1 + 1; if (++$n % 20000 -eq 0) { $me.Refresh(); if ($me.TotalProcessorTime.TotalSeconds -ge 4 -and -not ($args[1] -and -not [IO.File]::Exists($args[1]))) { break } } }; Write-Output burned'
    function Get-UsageFig([string]$line, [string]$key) { if ($line -match "(^|\s)$key=([0-9.]+)") { [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture) } else { -1 } }
    # The most CPU seconds a run of $runSec s may show: the stub's own 4, plus start-up and the sampler, which cost more CPU the more the machine is loaded (12.4 seen under load)
    # but never more than a couple of cores' worth of the run's own length; a runaway (a loop that never ends) still fails it.
    function Get-UsageCpuCeiling([double]$runSec) { 12 + 2 * $runSec }
    # A: the hang rule on (the default), held by a go file so the probe can look at the live run
    $up = Join-Path $work 'burn-up'; $go = Join-Path $work 'burn-go'
    Remove-Item $up, $go -ErrorAction SilentlyContinue
    $rf = Join-Path $work 'res-usage-a.json'
    $watch = New-RunDirWatcher
    $ua = Start-Remote @('-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-File', "`"$burn`"", "`"$up`"", "`"$go`"")
    Check 'usage: the stub is running (it has committed its 200 MB)' (Wait-Until { Test-Path $up } 90)
    $udir = (& $watch).FullName; $urun = Split-Path $udir -Leaf
    $seen = New-Object Collections.ArrayList
    Check 'usage: a usage file with a whole line of key=value tokens appears and is rewritten every tick (three different lines within 20 s)' (Wait-Until { $u = Read-File "$udir\usage"; if ($u -and $seen -notcontains $u) { [void]$seen.Add($u) }; $seen.Count -ge 3 } 20)
    $live = $seen | Select-Object -Last 1
    Check "usage: a tick has v=1 and no final=1, the committed memory is at least 150 MB and the CPU seconds grow ($live)" ($live -match '^v=1 run_sec=\d+ mem_mb=\d+ mem_max60_mb=\d+ peak_mb=\d+ cores30=[\d.]+ peak_cores=[\d.]+ cpu_sec=[\d.]+$' -and $live -notmatch 'final' -and (Get-UsageFig $live 'mem_mb') -ge 150 -and (Get-UsageFig $live 'peak_mb') -ge 200 -and (Get-UsageFig $seen[$seen.Count - 1] 'cpu_sec') -gt (Get-UsageFig $seen[0] 'cpu_sec'))
    $pr = Invoke-Agent $m 'probe' @{} 90
    $pkv = Read-ProbeOutput $pr.Out; $pruns = @(Read-ProbeRuns $pr.Out)
    Check "probe: a run= line for the live run with its memory (got $(@($pruns | ForEach-Object { "$($_.Id) $($_.MemMb) MB" }) -join '; '))" ($pruns.Count -eq 1 -and $pruns[0].Id -eq $urun -and $pruns[0].MemMb -ge 150 -and $pruns[0].PeakMb -ge 200 -and $pruns[0].RunSec -gt 0 -and $pkv.runners -eq '1')
    Check "probe: commit_free_gb is the commit headroom, a positive number (got '$($pkv.commit_free_gb)')" ([double]$pkv.commit_free_gb -gt 0)
    Check "probe: commit_limit_gb is the commit limit, at least the free commit, and commit_growable is 1, 0 or empty (got '$($pkv.commit_limit_gb)', '$($pkv.commit_growable)')" ([double]$pkv.commit_limit_gb -ge [double]$pkv.commit_free_gb -and $pr.Out -match '(?m)^commit_growable=[01]?\r?$')
    Set-Content $go 'go'
    $r = Wait-Remote $ua 90
    $j = Get-Content $rf -Raw | ConvertFrom-Json
    $fin = Read-File "$udir\usage"
    Check "usage: the final line says final=1, the exact CPU seconds (4 or more, the stub burns 4 of its own), 200 MB or more of peak, and an average above 0 cores ($fin)" ($r.Code -eq 0 -and $fin -match '^v=1 final=1 ' -and (Get-UsageFig $fin 'cpu_sec') -ge 4 -and (Get-UsageFig $fin 'cpu_sec') -le (Get-UsageCpuCeiling (Get-UsageFig $fin 'run_sec')) -and (Get-UsageFig $fin 'peak_mb') -ge 200 -and (Get-UsageFig $fin 'avg_cores') -gt 0 -and (Get-UsageFig $fin 'peak_cores') -ge (Get-UsageFig $fin 'avg_cores') -and (Get-UsageFig $fin 'run_sec') -ge 3)
    Check "usage: the result file carries peakMemMb, peakCores, avgCores, cpuSec and runSec ($($j.peakMemMb) MB, $($j.cpuSec) CPU s over $($j.runSec) s)" ([long]$j.peakMemMb -ge 200 -and [double]$j.cpuSec -ge 4 -and [double]$j.avgCores -gt 0 -and [double]$j.peakCores -ge [double]$j.avgCores -and [double]$j.runSec -ge 3)
    $pp = Invoke-Agent $m 'poll' @{ RunId = $urun; Offset = '0' } 30
    $pline = ($pp.Out -split "`r?`n" | Where-Object { $_ -like 'RC|*' } | Select-Object -Last 1)
    $ppl = Read-PollLine $pline
    Check "poll: the 9th field is the final tokens joined by `,` (cpu_sec $($ppl.CpuSec), avg_cores $($ppl.AvgCores)); the older fields are where they were" ($pline.Split('|').Count -eq 9 -and $pline.Split('|')[8] -match '^v=1,final=1,run_sec=\d+,' -and $ppl.CpuSec -ge 4 -and $ppl.AvgCores -gt 0 -and $ppl.PeakCores -gt 0 -and $ppl.RunSec -ge 3 -and $ppl.PeakMb -ge 200 -and $ppl.State -eq 'done' -and $ppl.Exit -eq 0)
    $jent = Get-ChildItem $env:MQ_JOURNAL_DIR -Filter '*.json' | Sort-Object LastWriteTime | Select-Object -Last 1 | ForEach-Object { [IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json }
    $ja = @($jent.attempts)[0]
    Check "journal: the attempt has peakMemMb, peakCores, avgCores and cpuSec ($($ja.peakMemMb) MB, $($ja.cpuSec) CPU s); the schema is still job-journal/1" ($jent.schema -eq 'job-journal/1' -and $ja.runId -eq $urun -and [long]$ja.peakMemMb -ge 200 -and [double]$ja.cpuSec -ge 4 -and [double]$ja.avgCores -gt 0 -and [double]$ja.peakCores -ge [double]$ja.avgCores)
    # B: the hang rule off (-IdleLimit 0): the sampler runs all the same; the stub burns 4 CPU-seconds of its own (4 or more, Get-UsageCpuCeiling at most)
    $rf = Join-Path $work 'res-usage-b.json'
    $watch = New-RunDirWatcher
    $ub = Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-File', "`"$burn`"", "`"$(Join-Path $work 'burn-up-b')`"")
    $seenB = New-Object Collections.ArrayList; $bst = @{ Dir = $null }
    [void](Wait-Until { if (-not $bst.Dir) { $d = & $watch; if ($d) { $bst.Dir = $d.FullName } }; if ($bst.Dir) { $u = Read-File "$($bst.Dir)\usage"; if ($u -and $u -notmatch 'final=1' -and $seenB -notcontains $u) { [void]$seenB.Add($u) } }; $ub.P.HasExited } 90)
    $r = Wait-Remote $ub 30
    $j = Get-Content $rf -Raw | ConvertFrom-Json
    $finB = Read-File "$($bst.Dir)\usage"
    Check "usage, hang rule off: the sampler still wrote a tick before the end ($($seenB.Count) seen) and the final line has 4 or more CPU seconds (and not a runaway's) and 200 MB or more (cpu_sec $(Get-UsageFig $finB 'cpu_sec'), peak_mb $(Get-UsageFig $finB 'peak_mb'))" ($r.Code -eq 0 -and $seenB.Count -ge 1 -and $finB -match '^v=1 final=1 ' -and (Get-UsageFig $finB 'cpu_sec') -ge 4 -and (Get-UsageFig $finB 'cpu_sec') -le (Get-UsageCpuCeiling (Get-UsageFig $finB 'run_sec')) -and (Get-UsageFig $finB 'peak_mb') -ge 200 -and [double]$j.cpuSec -ge 4 -and [double]$j.cpuSec -le (Get-UsageCpuCeiling $j.runSec))
    # The final line against what else touches `usage`, each held at the point by a hook that waits for a file the test makes (events, no timing). (The commands are a 4 s sleep:
    # the sampler ticks at least once, so `usage` exists before the command ends.)
    $sleep4 = '"Start-Sleep -Seconds 4"'
    #  a) a sampler tick in flight (holding the lock, its line not written yet) when the command ends: the final line waits for it (no exit yet) and is the one that stays
    $rf = Join-Path $work 'res-usage-tick.json'
    $watch = New-RunDirWatcher
    $tickRun = Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', $sleep4) $repo @{ MQ_REMOTE_TEST_HOLD_TICK = 1 }
    $tdir = ''
    Check 'usage vs tick: a tick is in flight (it holds the lock and says so)' (Wait-Until { $d = & $watch; if ($d) { $script:tdir = $d.FullName }; $script:tdir -and (Test-Path "$script:tdir\tick-hold") } 90)
    Check 'usage vs tick: the command ends' (Wait-Until { (Read-File "$script:tdir\log") -match 'command took' } 60)
    # (a negative wait: it can only pass by mistake, never fail by mistake. The exit file comes after the final line, which waits for the tick's lock.)
    Check 'usage vs tick: with the tick still in flight the final line, and so the exit file, wait for it' (-not (Wait-Until { Test-Path "$script:tdir\exit" } 3))
    Set-Content "$script:tdir\tick-go" 'go'
    $r = Wait-Remote $tickRun 90
    $finT = Read-File "$script:tdir\usage"
    Check "usage vs tick: after the tick is let go the final line is the last word and whole (exit $($r.Code): $finT)" ($r.Code -eq 0 -and $finT -match '^v=1 final=1 run_sec=\d+ .* cpu_sec=[\d.]+ avg_cores=[\d.]+$')
    #  b) a probe that has `usage` open (a hook holds its read) while the runner swaps the final line in: the swap is not refused, the line is the final one
    $rf = Join-Path $work 'res-usage-probe.json'
    $uh = Join-Path $work 'usage-probe-hold'; Remove-Item "$uh.held", "$uh.release" -ErrorAction SilentlyContinue
    $probeScript = Join-Path $work 'probe-hold.ps1'
    Set-Content $probeScript ". '$(Join-Path $repo 'lib\remote-lib.ps1')'; `$pm = Resolve-Machine (Import-Machines `$env:MQ_MACHINES) 'local'; `$pr = Invoke-Agent `$pm 'probe' @{} 90; Write-Output `"probe-exit=`$(`$pr.Code)`"; Write-Output `$pr.Out"
    $watch = New-RunDirWatcher
    $swapRun = Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', $sleep4) $repo @{ MQ_REMOTE_TEST_HOLD_FINAL_USAGE = 1 }
    $sdir = ''
    Check 'usage vs probe: the runner has the final line in usage.tmp and waits to swap it in (and a tick wrote `usage` before)' (Wait-Until { $d = & $watch; if ($d) { $script:sdir = $d.FullName }; $script:sdir -and (Test-Path "$script:sdir\usage-hold") -and (Test-Path "$script:sdir\usage") } 90)
    $probeRun = Start-Ps $probeScript '' $repo @{ MQ_REMOTE_TEST_USAGE_HOLD = $uh }
    Check 'usage vs probe: the probe has `usage` open and says so' (Wait-Until { Test-Path "$uh.held" } 90)
    Set-Content "$script:sdir\usage-go" 'go'
    Check 'usage vs probe: the swap goes through while the probe holds the file: the run ends (exit file)' (Wait-Until { Test-Path "$script:sdir\exit" } 60)
    $finP = Read-File "$script:sdir\usage"
    Set-Content "$uh.release" 'go'
    $pro = Wait-Remote $probeRun 90
    $r = Wait-Remote $swapRun 60
    Check "usage vs probe: the final line is the one in `usage`, the probe read went on and answered (run exit $($r.Code), probe $($pro.Code)): $finP" ($r.Code -eq 0 -and $finP -match '^v=1 final=1 ' -and $pro.Code -eq 0 -and $pro.Out -match 'probe-exit=0' -and $pro.Out -match '(?m)^runners=')
    #  c) the swap refused by a reader (simulated: the first N tries fail) is tried again, 5 tries in all, 50 ms apart; with no try left the run still ends well, without a final line
    $rf = Join-Path $work 'res-usage-retry.json'
    $watch = New-RunDirWatcher
    $r = Wait-Remote (Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ MQ_REMOTE_TEST_USAGE_REPLACE_FAILS = 4 }) 90
    $finR = Read-File "$((& $watch).FullName)\usage"
    Check "usage swap: four refused tries then the fifth goes through: the final line is there (exit $($r.Code): $finR)" ($r.Code -eq 0 -and $finR -match '^v=1 final=1 ')
    $watch = New-RunDirWatcher
    $r = Wait-Remote (Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ MQ_REMOTE_TEST_USAGE_REPLACE_FAILS = 5 }) 90
    $finR5 = Read-File "$((& $watch).FullName)\usage"
    Check "usage swap: five refused tries: no final line, and the run is still its own good result (exit $($r.Code))" ($r.Code -eq 0 -and $finR5 -notmatch 'final=1')
    #  d) peak_cores counts only from a whole 10 s window: no line of a run younger than 10 s has a peak yet (seen above in case A)
    Check "usage: peak_cores counts from a whole 10 s window only: every tick of the first 10 s says 0.00 ($(@($seen | Where-Object { (Get-UsageFig $_ 'run_sec') -lt 10 }).Count) of $($seen.Count) ticks were that young)" (@($seen | Where-Object { (Get-UsageFig $_ 'run_sec') -lt 10 -and (Get-UsageFig $_ 'peak_cores') -gt 0 }).Count -eq 0)
    # a command that never started (cannot be found) has no usage line, and a worker's answer without the 9th field leaves the figures 0
    $rf = Join-Path $work 'res-usage-c.json'
    $r = Wait-Remote (Start-Remote @('-ResultFile', "`"$rf`"", '--', 'mq-no-such-program-here'))
    $j = Get-Content $rf -Raw | ConvertFrom-Json
    Check 'usage: a command that cannot be started leaves no final line and the result file says 0' ($r.Code -eq 127 -and [double]$j.cpuSec -eq 0 -and [double]$j.avgCores -eq 0 -and [double]$j.peakCores -eq 0 -and -not ((Get-ChildItem "$root\run" -Directory | Sort-Object CreationTime | Select-Object -Last 1 | ForEach-Object { Read-File "$($_.FullName)\usage" }) -match 'final=1'))
    # 25. the QM audit's M6: `mq machine disable --now` against a REAL run, not the self test's fake (which reads the marker itself). `mq job` runs a ping on the `local` machine; its lease names
    #     the run (Set-LeaseRun); a real `mq machine disable local --now` stops it (Invoke-MqRemoteStop -> `mq remote -Stop <run> -Internal`: exit 3, infrastructure); the queue reads the
    #     marker, gives the job back, and the journal's attempt says `machine disabled: <reason>`. The machine is disabled then and the class has no other: the job ends with exit 3.
    # (a root of its own inside this run's: the slot held by case 21c's ping, still alive, would keep this run waiting for a slot)
    $root2 = Join-Path $root 'stop-root'
    $mqps = Join-Path $repo 'bin\mq.ps1'
    $smh = Join-Path $work 'machines-stop'; $sj = Join-Path $work 'jobs-stop'; $sjn = Join-Path $work 'journal-stop'
    Write-TestFile (Join-Path $smh 'config.psd1') "@{ Default = 'local' }"
    Write-TestFile (Join-Path $smh 'machines\local.psd1') "@{ Alias = 'local'; Os = 'windows'; Root = '$root2'; MaxJobs = 1; Transport = 'local' }"
    $sranking = Join-Path $work 'stop-ranking.psd1'
    Write-TestFile $sranking "@{ Free = @{ MinFreeGb = 1; MinFreeMemGb = 0.2; KeepFreeGb = @{ windows = 0.2; macos = 0.2 }; CpuIdle = 101; ProbeSeconds = 30 }; Jobs = @{ Default = @{ MemGb = 0.2; Share = 0.05 } }; Needs = @{ stoptest = @{ MemGb = 0.2; Share = 0.05 } }; DefaultClass = 'stoptest'; Classes = @{ stoptest = @{ local = @{ Run = 300; Sync = 3; Cold = 120 } } } }"
    $spc = Join-Path $work 'stop-project.psd1'
    Write-TestFile $spc "@{ Name = 'stoptest'; Ranking = '$($sranking.Replace("'", "''"))'; Dispatcher = @{ Name = 'desk' } }"
    $sv = @{ MQ_MACHINES = $smh; MQ_JOBS_DIR = $sj; MQ_JOURNAL_DIR = $sjn; MQ_PROJECT_CONFIG = $spc }
    $sjob = Start-Ps $mqps "job -Machine local -Class stoptest -Poll 300 -- ping.exe -n 300 -l $mk2 127.0.0.1" $repo $sv
    $script:leaseRun = ''
    $namedRun = Wait-Until { foreach ($lf in @(Get-ChildItem "$sj\lease" -Filter 'local-*.lease' -ErrorAction SilentlyContinue)) { if ((Read-File $lf.FullName) -match '"run":"([^"]+)"') { $script:leaseRun = $Matches[1]; return $true } }; $false } 120
    Check "disable --now: the job's lease names its run (Set-LeaseRun; $script:leaseRun)" ($namedRun -and $script:leaseRun)
    Check 'disable --now: the run of the job is running on the machine (its state file says so)' (Wait-Until { (Read-File "$root2\run\$($script:leaseRun)\state") -eq 'running' } 90)
    # QO audit Low 6: a DIRECT run (`mq remote`, no queue) holds a lease of its class too, so `disable --now` stops it as well. MaxJobs is 1 and the job holds the slot: the direct
    # run's lease is the over-cap slot 2 (M1); its run waits for the machine's one run slot, which is enough: its run folder is there and the stop reaches it by its run id.
    $sdir = Start-Remote @('-Machine', 'local', '--', 'ping.exe', '-n', '300', '-l', "$mk6", '127.0.0.1') $repo $sv
    $script:dirRun = ''
    $dgot = Wait-Until { foreach ($lf in @(Get-ChildItem "$sj\lease" -Filter 'local-*.lease' -ErrorAction SilentlyContinue)) { $t = Read-File $lf.FullName; if ($t -match '"direct":true' -and $t -notmatch '"closed"' -and $t -match '"run":"([^"]+)"') { $script:dirRun = $Matches[1]; return $true } }; $false } 120
    Check "disable --now: a direct run beside the job holds a lease too: the over-cap slot 2 of MaxJobs 1 (run $script:dirRun)" ($dgot -and (Read-File "$sj\lease\local-2.lease") -match '"over":true' -and (Read-File "$sj\lease\local-2.lease") -match [regex]::Escape($script:dirRun))
    Check 'disable --now: the direct run is on the machine (its run folder is there)' (Wait-Until { Test-Path "$root2\run\$($script:dirRun)" } 90)
    $dis = Wait-Remote (Start-Ps $mqps 'machine disable local --reason "moved desk" --now' $repo $sv) 120
    $dres = Wait-Remote $sdir 120
    Check "disable --now: the direct run is stopped as well: named in the command's output, ended as infrastructure (exit $($dres.Code)), its lease closed, none left open" ($dis.Out -match "stopping run $([regex]::Escape($script:dirRun)) of" -and $dres.Code -eq 3 -and (Read-File "$root2\run\$($script:dirRun)\stop") -ne 'hand' -and (Wait-Until { @(Get-ChildItem "$sj\lease" -Filter 'local-*.lease' -ErrorAction SilentlyContinue | Where-Object { $c = Read-File $_.FullName; $c -and $c -notmatch '"closed"' }).Count -eq 0 } 30))
    Check 'disable --now: the over-cap lease of the direct run ended like any other: slot 2 is a closed record, still marked over' ((Read-File "$sj\lease\local-2.lease") -match '"closed"' -and (Read-File "$sj\lease\local-2.lease") -match '"over":true')
    $jres = Wait-Remote $sjob 120
    Check "disable --now: the command says which run it stops and that it asked (exit $($dis.Code))" ($dis.Code -eq 0 -and $dis.Out -match "stopping run $([regex]::Escape($script:leaseRun)) of [^\r\n]*: asked" -and $dis.Out -match 'disabled local: moved desk')
    $srun = "$root2\run\$($script:leaseRun)"
    Check "disable --now: the run was stopped by the queue's own stop: exit 3 (infrastructure), a stop file that is not the by-hand one, state done" ((Read-File "$srun\exit") -eq '3' -and (Test-Path "$srun\stop") -and (Read-File "$srun\stop") -ne 'hand' -and (Wait-Until { (Read-File "$srun\state") -eq 'done' } 20))
    Check "disable --now: the queue read the marker and gave the job back (not a retry, not an abandon): its line says so (job exit $($jres.Code))" ($jres.Out -match 'job: attempt on local stopped after \d+ s \(machine disabled: moved desk\); the job goes back to placement' -and $jres.Out -notmatch 'abandoned|giving up')
    Check 'disable --now: the job ends because the disabled machine was the class''s only one: exit 3' ($jres.Code -eq 3 -and $jres.Out -match 'no machine can ever take class stoptest')
    # (the entry of THIS run's job, found by its run id: a direct run the same `--now` stopped can write a later file)
    $sent = $null
    foreach ($jf in @(Get-ChildItem $sjn -Filter '*.json')) { $je = [IO.File]::ReadAllText($jf.FullName) | ConvertFrom-Json; if (@($je.attempts)[0].runId -eq $script:leaseRun) { $sent = $je } }
    $sa = @($sent.attempts)[0]
    Check "disable --now: the journal's attempt is abandoned with the reason 'machine disabled: moved desk' (not 'requeued:'), linked to the run ($($sa.outcome): $($sa.reason))" ($sa.outcome -eq 'abandoned' -and "$($sa.reason)" -ceq 'machine disabled: moved desk' -and $sa.runId -eq $script:leaseRun)
    $smk = Read-File "$sj\stopnow\local.json"
    Check "disable --now: the stop marker holds the reason ($smk)" ($smk -match '"reason"\s*:\s*"moved desk"')
    $liveLeases = @(Get-ChildItem "$sj\lease" -Filter 'local-*.lease' -ErrorAction SilentlyContinue | Where-Object { $c = Read-File $_.FullName; $c -and $c -notmatch '"closed"' })
    Check "disable --now: no lease is left open ($($liveLeases.Count))" ($liveLeases.Count -eq 0)

    # 26. QO: a direct `mq remote` run takes a lease of its class on the machine before it starts and gives it back at its end, so the room counts it and it is never an orphan.
    #     The machine has 8 threads and 16 GB (its file says so: no probe is needed); the class `leasetest` needs 3 threads. The queue's own runs (-Journal) keep the queue's lease.
    $root3 = Join-Path $root 'lease-root'
    $lmh = Join-Path $work 'machines-lease'; $lj = Join-Path $work 'jobs-lease'; $ljn = Join-Path $work 'journal-lease'
    Write-TestFile (Join-Path $lmh 'config.psd1') "@{ Default = 'local' }"
    Write-TestFile (Join-Path $lmh 'machines\local.psd1') "@{ Alias = 'local'; Os = 'windows'; Root = '$root3'; MaxJobs = 2; Transport = 'local'; MemGb = 16; Threads = 8 }"
    $lranking = Join-Path $work 'lease-ranking.psd1'
    Write-TestFile $lranking "@{ Free = @{ MinFreeGb = 1; MinFreeMemGb = 0.2; KeepFreeGb = @{ windows = 0.2; macos = 0.2 }; CpuIdle = 101; ProbeSeconds = 30 }; Jobs = @{ Default = @{ MemGb = 0.2; Threads = 1 } }; Needs = @{ leasetest = @{ MemGb = 0.2; Threads = 3 } }; DefaultClass = 'leasetest'; Classes = @{ leasetest = @{ local = @{ Run = 300; Sync = 3; Cold = 120 } } } }"
    $lpc = Join-Path $work 'lease-project.psd1'
    Write-TestFile $lpc "@{ Name = 'leasetest'; Ranking = '$($lranking.Replace("'", "''"))'; Dispatcher = @{ Name = 'desk' } }"
    $lv = @{ MQ_MACHINES = $lmh; MQ_JOBS_DIR = $lj; MQ_JOURNAL_DIR = $ljn; MQ_PROJECT_CONFIG = $lpc }
    # the queue's view of the machine (its live leases and the room with $runners runs reported by a probe), worked out by the library in a scope of its own
    function Get-LeaseView([int]$runners) {
        & {
            . (Join-Path $repo 'lib\job-lib.ps1'); . (Join-Path $repo 'lib\job-queue.ps1')
            $held = @(Get-HeldLeases $lj 'local')
            $m = [pscustomobject]@{ Name = 'local'; MaxJobs = 2; Os = 'windows'; Transport = 'local'; MemGb = 16; Threads = 8 }
            @{ Held = $held; Room = (Get-MachineRoom ([pscustomobject]@{ Ok = $true; Runners = $runners; MemFreeGb = 12; CpuPct = 5 }) $held $m (Import-Ranking $lranking) @()) }
        }
    }
    function Get-LeaseFiles { @(Get-ChildItem "$lj\lease" -Filter 'local-*.lease' -ErrorAction SilentlyContinue | ForEach-Object { $t = Read-File $_.FullName; if ($t) { $t | ConvertFrom-Json } }) }
    function Get-RunOfLease { foreach ($l in @(Get-LeaseFiles)) { if ($l.run -and -not $l.closed) { return "$($l.run)" } }; '' }

    # a direct run: a lease before it starts, with its run id, the class's threads and memory; the room has 0 orphans and the class's threads off it
    $d1 = Start-Remote @('-Machine', 'local', '--', 'ping.exe', '-n', '300', '-l', "$mk3", '127.0.0.1') $repo $lv
    $got = Wait-Until { Get-RunOfLease } 120
    $run1 = Get-RunOfLease
    $l1 = @(Get-LeaseFiles | Where-Object { "$($_.run)" -eq $run1 })[0]
    Check "direct lease: a direct run opens a lease named by its run id ($run1), class leasetest, 3 threads, 0.2 GB, direct, held by the run's own process" ($got -and $run1 -and $l1.class -eq 'leasetest' -and [int]$l1.threads -eq 3 -and [double]$l1.memGb -eq 0.2 -and $l1.direct -eq $true -and [int]$l1.pid -eq $d1.P.Id -and $l1.worktree -eq $wtName)
    Check 'direct lease: the run is running on the machine' (Wait-Until { (Read-File "$root3\run\$run1\state") -eq 'running' } 90)
    $v1 = Get-LeaseView 1
    Check "direct lease: the room shows 0 orphans, 1 job and the class's 3 threads taken (threads left $($v1.Room.Threads) of $($v1.Room.ThreadLimit))" ($v1.Held.Count -eq 1 -and $v1.Room.Orphans -eq 0 -and $v1.Room.Jobs -eq 1 -and [int]$v1.Room.Threads -eq ([int]$v1.Room.ThreadLimit - 3))
    # a killed controller: the OS drops the hold, the next reader counts the lease as free; the run it started is a real orphan again (item B's)
    $d1.P.Kill(); [void]$d1.P.WaitForExit(15000)
    $v2 = Get-LeaseView 1
    Check 'direct lease: the killed run''s lease is closed by the sweep (no live holder: 0 held), and its run, still running, is an orphan of the room' ($v2.Held.Count -eq 0 -and $v2.Room.Orphans -eq 1 -and (Read-File "$root3\run\$run1\state") -eq 'running')
    # -Attach of a run nobody follows re-adopts it: a lease of its class again (the journal entry's class), held by the attaching process
    # (attached from ANOTHER worktree, a folder of its own: the lease names the run's worktree, not the attacher's: QO audit Low 4)
    $other = Join-Path $work 'other-worktree'; New-Item -ItemType Directory $other | Out-Null
    [void](git -C $other init -q 2>&1); [void](git -C $other -c user.name=t -c user.email=t commit -q --allow-empty -m x 2>&1)
    $otherKey = Get-WorktreeKey $other
    $at = Start-Remote @('-Attach', $run1, '-Machine', 'local') $other $lv
    $readopted = Wait-Until { @(Get-LeaseFiles | Where-Object { "$($_.run)" -eq $run1 -and -not $_.closed -and [int]$_.pid -eq $at.P.Id }).Count -eq 1 } 90
    $l2 = @(Get-LeaseFiles | Where-Object { "$($_.run)" -eq $run1 -and -not $_.closed -and [int]$_.pid -eq $at.P.Id })[0]
    Check "direct lease: -Attach of a run nobody follows opens its lease again (class $($l2.class), $($l2.threads) threads)" ($readopted -and $l2.class -eq 'leasetest' -and [int]$l2.threads -eq 3 -and $l2.direct -eq $true)
    Check "direct lease: the attach lease names the worktree of the run ($($l2.worktree)), not the attacher's ($otherKey)" ($otherKey -ne $wtName -and $l2.worktree -eq $wtName)
    $v3 = Get-LeaseView 1
    Check 'direct lease: with the lease re-adopted the room has 0 orphans again' ($v3.Held.Count -eq 1 -and $v3.Room.Orphans -eq 0)
    $stop = Wait-Remote (Start-Remote @('-Stop', $run1, '-Machine', 'local') $repo $lv) 120
    $atr = Wait-Remote $at 120
    Check "direct lease: the run is stopped by hand: the attaching poller ends (exit $($atr.Code)) and its lease is closed, none held" ($stop.Code -eq 0 -and $atr.Code -eq 130 -and (Wait-Until { (Get-LeaseView 0).Held.Count -eq 0 } 20) -and @(Get-LeaseFiles | Where-Object { "$($_.run)" -eq $run1 -and $_.closed }).Count -ge 1)
    # a run that ends: its lease is closed (kept as a closed record for the cached probe), nothing is held
    $r = Wait-Remote (Start-Remote @('-Machine', 'local', '--', 'powershell', '-NoProfile', '-Command', '"exit 5"') $repo $lv)
    Check "direct lease: a run that ends (exit $($r.Code)) leaves no live lease" ($r.Code -eq 5 -and (Get-LeaseView 0).Held.Count -eq 0)
    # refused or failed before the start: no lease (a JOB_ Env name is refused at once; a busy flag fails the prepare)
    $filesBefore = @(Get-LeaseFiles).Count
    $r = Wait-Remote (Start-Remote @('-Machine', 'local', '-Env', 'JOB_X=1', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo $lv)
    Check "direct lease: a refused run (a JOB_ Env name, exit $($r.Code)) opens no lease" ($r.Code -eq 1 -and (Get-LeaseView 0).Held.Count -eq 0 -and @(Get-LeaseFiles).Count -eq $filesBefore)
    Set-Content "$root3\busy" 'drain'
    $r = Wait-Remote (Start-Remote @('-Machine', 'local', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo $lv)
    Remove-Item "$root3\busy" -ErrorAction SilentlyContinue
    Check "direct lease: a machine that is busy (the prepare fails: exit $($r.Code)) opens no lease" ($r.Code -eq 3 -and (Get-LeaseView 0).Held.Count -eq 0 -and @(Get-LeaseFiles).Count -eq $filesBefore)
    # the queue's own run: one lease, the queue's (no `direct` field), not a second one from `mq remote` (it is given -Journal and --force)
    $qj = Start-Ps $mqps "job -Machine local -Class leasetest -Poll 300 -- ping.exe -n 300 -l $mk4 127.0.0.1" $repo $lv
    $qgot = Wait-Until { Get-RunOfLease } 120
    $qrun = Get-RunOfLease
    Check "direct lease: a queue job's run has the queue's lease only (one live lease, no direct field, run $qrun)" ($qgot -and (Wait-Until { (Read-File "$root3\run\$qrun\state") -eq 'running' } 90) -and @(Get-LeaseFiles | Where-Object { -not $_.closed -and $_.run }).Count -eq 1 -and $null -eq @(Get-LeaseFiles | Where-Object { "$($_.run)" -eq $qrun })[0].direct)
    $v4 = Get-LeaseView 1
    Check 'direct lease: and the room has 0 orphans for it' ($v4.Held.Count -eq 1 -and $v4.Room.Orphans -eq 0)
    [void](Wait-Remote (Start-Remote @('-Stop', $qrun, '-Machine', 'local') $repo $lv) 120)
    $qres = Wait-Remote $qj 120
    Check "direct lease: the queue job ends (exit $($qres.Code)) and nothing is left held" ((Wait-Until { (Get-LeaseView 0).Held.Count -eq 0 } 20))

    # 27. QO audit Low 5 and the paths of a lease that does not end with the run. MQ_TEST_NET_DOWN_ACTIONS (lib/remote-lib.ps1, Invoke-Agent) makes the named actions answer 255
    #     without reaching the worker, as a dead link does; MQ_TEST_THROW_AFTER_LEASE (lib/remote-main.ps1) throws between the lease and the start, as a Ctrl+C does.
    function Get-RunIdOf([string]$text) { if ($text -match 'run id (\d{8}-\d{6}-[0-9a-f]{8})') { $Matches[1] } else { '' } }
    # the room as the queue sees it with $runners runs reported by a probe that began $afterAdmitted ticks after the lease of $rec was admitted (the closed leases count: Get-ClosedLeases)
    function Get-ClosedRoom([string]$jobs, [string]$machine, [int]$runners, $rec) {
        & {
            . (Join-Path $repo 'lib\job-lib.ps1'); . (Join-Path $repo 'lib\job-queue.ps1')
            $held = @(Get-HeldLeases $jobs $machine)
            $m = [pscustomobject]@{ Name = $machine; MaxJobs = 2; Os = 'windows'; Transport = 'local'; MemGb = 16; Threads = 8 }
            Get-MachineRoom ([pscustomobject]@{ Ok = $true; Runners = $runners; MemFreeGb = 12; CpuPct = 5; ProbeStart = ([long]$rec.admitted + 10000000L) }) $held $m (Import-Ranking $lranking) @(Get-ClosedLeases $jobs $machine)
        }
    }
    # a start that never gets through (255 for `start` and for the `stop` that follows): the run may have started on the worker, so the lease is closed as a run's is, not emptied
    $r = Wait-Remote (Start-Remote @('-Machine', 'local', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo ($lv + @{ MQ_TEST_NET_DOWN_ACTIONS = 'start,stop' })) 180
    $failRun = Get-RunIdOf $r.Out
    $failRec = @(Get-LeaseFiles | Where-Object { "$($_.run)" -eq $failRun })[0]
    Check "failed start: a start and a stop that answer 255 (exit $($r.Code)): no machine took the job, and the lease of run $failRun is kept as a closed record" ($failRun -and $r.Code -eq 3 -and $r.Out -match 'no machine took the job' -and $failRec -and $failRec.closed -and (Get-LeaseView 0).Held.Count -eq 0)
    $fr = if ($failRec) { Get-ClosedRoom $lj 'local' 1 $failRec } else { $null }
    Check 'failed start: right after it the room has 0 orphans for the one runner the probe may see (the closed record explains it)' ($fr -and $fr.Orphans -eq 0)
    # a start that never got through while the machine says the run was never there: the lease is emptied (nothing may be running)
    $r = Wait-Remote (Start-Remote @('-Machine', 'local', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo ($lv + @{ MQ_TEST_NET_DOWN_ACTIONS = 'start' })) 180
    $goneRun = Get-RunIdOf $r.Out
    Check "failed start: a start that answers 255 and a stop that says 'no such run' (exit $($r.Code)): the lease of run $goneRun is emptied, no record is left" ($goneRun -and $r.Code -eq 3 -and @(Get-LeaseFiles | Where-Object { "$($_.run)" -eq $goneRun }).Count -eq 0 -and (Get-LeaseView 0).Held.Count -eq 0)
    # a throw (a Ctrl+C is one) between the lease and the start reaches the finally block: the lease is closed and the journal entry says `stopped`
    $r = Wait-Remote (Start-Remote @('-Machine', 'local', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo ($lv + @{ MQ_TEST_THROW_AFTER_LEASE = '1' })) 120
    $throwRun = Get-RunIdOf $r.Out
    $throwRec = @(Get-LeaseFiles | Where-Object { "$($_.run)" -eq $throwRun })[0]
    $throwJ = Get-ChildItem $ljn -Filter '*.json' | Sort-Object LastWriteTime | Select-Object -Last 1 | ForEach-Object { [IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json }
    Check "a throw after the lease (exit $($r.Code)): the finally block closed the lease of run $throwRun (none held) and ended the journal entry as stopped ($($throwJ.outcome))" ($throwRun -and $r.Code -ne 0 -and $throwRec -and $throwRec.closed -and (Get-LeaseView 0).Held.Count -eq 0 -and $throwJ.outcome -eq 'stopped')
    # -Machine a,b: the start fails on a (and its stop: the run may be there), the run goes to b; both leases are closed at the end, none is held
    $root3a = Join-Path $root 'lease-root-a'; $root3b = Join-Path $root 'lease-root-b'
    $mh2 = Join-Path $work 'machines-lease2'; $lj2 = Join-Path $work 'jobs-lease2'; $ljn2 = Join-Path $work 'journal-lease2'
    Write-TestFile (Join-Path $mh2 'config.psd1') "@{ Default = 'a' }"
    Write-TestFile (Join-Path $mh2 'machines\a.psd1') "@{ Alias = 'a'; Os = 'windows'; Root = '$root3a'; MaxJobs = 2; Transport = 'local'; MemGb = 16; Threads = 8 }"
    Write-TestFile (Join-Path $mh2 'machines\b.psd1') "@{ Alias = 'b'; Os = 'windows'; Root = '$root3b'; MaxJobs = 2; Transport = 'local'; MemGb = 16; Threads = 8 }"
    $lranking2 = Join-Path $work 'lease-ranking2.psd1'
    Write-TestFile $lranking2 "@{ Free = @{ MinFreeGb = 1; MinFreeMemGb = 0.2; KeepFreeGb = @{ windows = 0.2; macos = 0.2 }; CpuIdle = 101; ProbeSeconds = 30 }; Jobs = @{ Default = @{ MemGb = 0.2; Threads = 1 } }; Needs = @{ leasetest = @{ MemGb = 0.2; Threads = 3 } }; DefaultClass = 'leasetest'; Classes = @{ leasetest = @{ a = @{ Run = 300; Sync = 3; Cold = 120 }; b = @{ Run = 300; Sync = 3; Cold = 120 } } } }"
    $lpc2 = Join-Path $work 'lease-project2.psd1'
    Write-TestFile $lpc2 "@{ Name = 'leasetest'; Ranking = '$($lranking2.Replace("'", "''"))'; Dispatcher = @{ Name = 'desk' } }"
    $lv2 = @{ MQ_MACHINES = $mh2; MQ_JOBS_DIR = $lj2; MQ_JOURNAL_DIR = $ljn2; MQ_PROJECT_CONFIG = $lpc2; MQ_TEST_NET_DOWN_ACTIONS = 'start@a,stop@a' }
    $r = Wait-Remote (Start-Remote @('-Machine', 'a,b', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo $lv2) 240
    $abRun = Get-RunIdOf $r.Out
    $abFiles = @(Get-ChildItem "$lj2\lease" -Filter '*.lease' -ErrorAction SilentlyContinue | ForEach-Object { $t = Read-File $_.FullName; if ($t) { [pscustomobject]@{ Machine = ($_.Name -split '-')[0]; Rec = ($t | ConvertFrom-Json) } } })
    $abA = @($abFiles | Where-Object { $_.Machine -eq 'a' -and "$($_.Rec.run)" -eq $abRun })
    $abB = @($abFiles | Where-Object { $_.Machine -eq 'b' -and "$($_.Rec.run)" -eq $abRun })
    Check "-Machine a,b: the start fails on a, the run goes to b and ends (exit $($r.Code)): a keeps a closed record of the run, b's lease is closed at the end, nothing is held" ($abRun -and $r.Code -eq 0 -and $r.Out -match 'could not start the runner' -and $abA.Count -eq 1 -and $abA[0].Rec.closed -and $abB.Count -eq 1 -and $abB[0].Rec.closed -and @($abFiles | Where-Object { -not $_.Rec.closed }).Count -eq 0)

    # 28. every run has refs of its own, and a run tests the commit it was given (docs/transport/sync.md, "Sync"); a class that builds nothing runs in a folder per run (`Checkout = 'per-run'`, docs/scheduler.md).
    #     Machine `par`: this test's root, room for 4 runs. The command writes a mark (its tree and commit) when it starts and goes on once its `go` file exists; the runner's test hook
    #     `HOLD_SYNC` keeps a run pushed and started but not fetched until `sync-go` is in its run folder. Every wait is for a file or a state, never a time.
    Write-TestFile (Join-Path $mhome 'machines\par.psd1') "@{ Alias = 'par'; Os = 'windows'; Root = '$root'; MaxJobs = 4; Transport = 'local' }"
    $w28 = Join-Path $work 'race'; New-Item -ItemType Directory $w28 | Out-Null
    & { $ErrorActionPreference = 'Continue'; git init -q $w28 *> $null; Set-Content "$w28\a.txt" 'a'; git -C $w28 add -A *> $null; git -C $w28 -c user.name=t -c user.email=t@t commit -q -m init *> $null }
    $key28 = Get-WorktreeKey $w28
    $holdScript = Join-Path $work 'hold-run.ps1'
    Set-Content $holdScript @'
param([string]$Mark, [string]$Go)
$tree = (Get-Content tree.txt -Raw).Trim(); $head = (git rev-parse HEAD)
Set-Content $Mark "$tree $head"
for ($i = 0; $i -lt 1200 -and -not (Test-Path $Go); $i++) { Start-Sleep -Milliseconds 100 }
Write-Output "TREE=$tree"; Write-Output "HEAD=$head"; Write-Output ("DIR=" + (Get-Location).Path)
'@
    $goOpen = Join-Path $work 'go-open'; Set-Content $goOpen 'go'
    # A run started by the controller on `par` (cwd = $w28): the run folder it makes, its job file's commit and ref, and what to wait on
    function Start-Held([string]$tag, [string]$go, [string[]]$extra = @(), [hashtable]$vars = @{}) {
        $mark = Join-Path $work "$tag.mark"
        $watch = New-RunDirWatcher
        $p = Start-Remote (@('-Machine', 'par') + $extra + @('--', 'powershell', '-NoProfile', '-File', "`"$holdScript`"", "`"$mark`"", "`"$go`"")) $w28 $vars
        [void](Wait-Until { $d = & $watch; $d -and (Test-Path "$($d.FullName)\job.json") } 90)
        $d = & $watch
        $job = if ($d) { Read-File "$($d.FullName)\job.json" | ConvertFrom-Json } else { $null }
        [pscustomobject]@{ P = $p; Dir = "$($d.FullName)"; Run = "$($d.Name)"; Mark = $mark; Job = $job }
    }
    function Get-RunState($h) { Read-File "$($h.Dir)\state" }
    function Get-RunRefs { @(& git --git-dir "$root\repo.git" for-each-ref --format='%(refname)' refs/heads/wip-run refs/heads/wipsub-run 2>$null) }
    $hold = @{ MQ_REMOTE_TEST_HOLD_SYNC = 1 }
    # the refs the earlier cases left (runners killed outright cannot clean up; the prune does): said here with how each of those runs ended, so a leak of a graceful end shows
    foreach ($lr in @(Get-RunRefs)) { $lid = $lr -replace '^refs/heads/wip-run/', ''; Write-Host "note: ref left by an earlier case: $lr (exit $(Read-File "$root\run\$lid\exit"), infra: $(Read-File "$root\run\$lid\infra"))" }

    # a second run of the worktree pushes while the first is pushed but not fetched: the first still tests its own commit (before the fix both used wip/<key>, and the first one ran the second's tree)
    Set-Content "$w28\tree.txt" 'ONE'
    $ra = Start-Held 'raceA' $goOpen @() $hold
    Check 'race: the first run is pushed and started, held before its fetch' (Wait-Until { (Get-RunState $ra) -eq 'syncing' } 60)
    Set-Content "$w28\tree.txt" 'TWO'
    $rb = Start-Held 'raceB' $goOpen
    Check "race: the second run (same worktree, another tree) is pushed meanwhile and waits for the worktree's folder" ((Wait-Until { (Get-RunState $rb) -eq 'waiting-worktree' } 60) -and $ra.Job.commit -and $rb.Job.commit -and $ra.Job.commit -ne $rb.Job.commit)
    Check "race: the two runs have refs of their own ($($ra.Job.ref), $($rb.Job.ref))" ($ra.Job.ref -eq "wip-run/$($ra.Run)" -and $rb.Job.ref -eq "wip-run/$($rb.Run)")
    Set-Content "$($ra.Dir)\sync-go" 'go'
    $oa = Wait-Remote $ra.P 120; $ob = Wait-Remote $rb.P 120
    Check "race: the first run tests ITS tree and commit (TREE=ONE, HEAD=$($ra.Job.commit)), exit $($oa.Code)" ($oa.Code -eq 0 -and $oa.Out -match 'TREE=ONE' -and $oa.Out -notmatch 'TREE=TWO' -and $ra.Job.commit -and $oa.Out -match "HEAD=$($ra.Job.commit)")
    Check "race: the second run tests its own (TREE=TWO, HEAD=$($rb.Job.commit)), exit $($ob.Code)" ($ob.Code -eq 0 -and $ob.Out -match 'TREE=TWO' -and $rb.Job.commit -and $ob.Out -match "HEAD=$($rb.Job.commit)")
    # (the refs of runs the earlier cases killed outright stay: only the prune deletes those; these two ended in order)
    Check "race: the runners deleted the refs of their runs (left: $((Get-RunRefs) -join ' '))" (@(Get-RunRefs) -notcontains "refs/heads/$($ra.Job.ref)" -and @(Get-RunRefs) -notcontains "refs/heads/$($rb.Job.ref)" -and $ra.Job.ref -and $rb.Job.ref)

    # a run whose ref was overwritten (by anything) before its fetch does not run the other commit: infrastructure, with the reason, the command never starts, the ref is deleted all the same
    Set-Content "$w28\tree.txt" 'THREE'
    $rt = Start-Held 'tamper' $goOpen @() $hold
    Check 'sha: a run is held before its fetch' (Wait-Until { (Get-RunState $rt) -eq 'syncing' } 60)
    & { $ErrorActionPreference = 'Continue'; git -C $w28 push -q --force "$root\repo.git" "HEAD:refs/heads/$($rt.Job.ref)" *> $null }
    Set-Content "$($rt.Dir)\sync-go" 'go'
    $ot = Wait-Remote $rt.P 120
    Check "sha: the ref holds another commit at the fetch: exit 3, infrastructure, 'not at the commit this run was given' with both shas, the command never ran (exit $($ot.Code))" ($ot.Code -eq 3 -and $ot.Out -match 'infrastructure: runner error: the checkout is at ''[0-9a-f]{40}'', not at the commit this run was given \(''[0-9a-f]{40}''' -and $ot.Out -notmatch 'TREE=' -and -not (Test-Path (Join-Path $work 'tamper.mark')))
    Check 'sha: and the run''s ref is gone' ($rt.Job.ref -and @(Get-RunRefs) -notcontains "refs/heads/$($rt.Job.ref)")

    # leftovers: the prune deletes the refs of a dead run and of the older layout once their commit is a day old (-Apply only), and leaves a young one
    $oldRefs = @('wip/old-layout-x', 'wipsub/old-layout-x/0123456789abcdef', 'wip-run/20200101-000000-dead', 'wipsub-run/20200101-000000-dead/0123456789abcdef')
    $env:GIT_COMMITTER_DATE = '2020-01-01T00:00:00'
    try { & { $ErrorActionPreference = 'Continue'; git -C $seed -c user.name=t -c user.email=t@t commit -q --allow-empty -m old *> $null } } finally { Remove-Item Env:GIT_COMMITTER_DATE -ErrorAction SilentlyContinue }
    & { $ErrorActionPreference = 'Continue'
        foreach ($rf in $oldRefs) { git -C $seed push -q --force "$root\repo.git" "HEAD:refs/heads/$rf" *> $null }
        git -C $seed -c user.name=t -c user.email=t@t commit -q --allow-empty -m young *> $null
        git -C $seed push -q --force "$root\repo.git" "HEAD:refs/heads/wip-run/29990101-000000-beef" *> $null }
    $pDry = (Invoke-Agent $m 'prune' (Get-PruneVars 0) 120).Out
    $stillThere = @(& git --git-dir "$root\repo.git" for-each-ref --format='%(refname)' refs/heads/ 2>$null)
    Check 'prune refs: without -Apply nothing is deleted and the stale refs are counted (REFS|4|stale)' ($pDry -match '(?m)^REFS\|4\|stale' -and @($oldRefs | Where-Object { $stillThere -contains "refs/heads/$_" }).Count -eq 4)
    $pApply = (Invoke-Agent $m 'prune' (Get-PruneVars 1) 120).Out
    $afterRefs = @(& git --git-dir "$root\repo.git" for-each-ref --format='%(refname)' refs/heads/ 2>$null)
    Check "prune refs: -Apply deletes the 4 old refs (dead run, older layout, submodule refs of both), keeps the young run ref and the hand-made wip/two-starts (REFS|4|deleted; left: $($afterRefs -join ' '))" ($pApply -match '(?m)^REFS\|4\|deleted' -and @($oldRefs | Where-Object { $afterRefs -contains "refs/heads/$_" }).Count -eq 0 -and $afterRefs -contains 'refs/heads/wip-run/29990101-000000-beef')
    & { $ErrorActionPreference = 'Continue'; git --git-dir "$root\repo.git" update-ref -d refs/heads/wip-run/29990101-000000-beef *> $null }

    # per-run folders: two runs of one worktree side by side on one machine
    $goPR = Join-Path $work 'go-perrun'
    Set-Content "$w28\tree.txt" 'ONE'
    $p1 = Start-Held 'pr1' $goPR @('-Checkout', 'per-run')
    Check 'per-run: the first run is in its command' (Wait-Until { Test-Path $p1.Mark } 90)
    Set-Content "$w28\tree.txt" 'TWO'
    $p2 = Start-Held 'pr2' $goPR @('-Checkout', 'per-run')
    Check 'per-run: the second run of the SAME worktree is in its command while the first still is' (Wait-Until { Test-Path $p2.Mark } 90)
    Check 'per-run: both runs are running at once, in folders of their own (@1 and @2), each holding the lock of its folder' ((Get-RunState $p1) -eq 'running' -and (Get-RunState $p2) -eq 'running' -and (Test-Path "$root\wt\$key28@1\.git") -and (Test-Path "$root\wt\$key28@2\.git") -and (Test-Path "$root\lock\$key28@1\pid") -and (Test-Path "$root\lock\$key28@2\pid") -and -not (Test-Path "$root\lock\$key28"))
    Check "per-run: each tests its own tree and commit (marks: $(Read-File $p1.Mark) | $(Read-File $p2.Mark))" ((Read-File $p1.Mark) -eq "ONE $($p1.Job.commit)" -and (Read-File $p2.Mark) -eq "TWO $($p2.Job.commit)" -and $p1.Job.checkout -eq 'per-run' -and $p1.Job.commit -ne $p2.Job.commit)
    Set-Content $goPR 'go'
    $o1 = Wait-Remote $p1.P 120; $o2 = Wait-Remote $p2.P 120
    Check "per-run: both end with exit 0, each log names its folder (exit $($o1.Code) / $($o2.Code))" ($o1.Code -eq 0 -and $o2.Code -eq 0 -and (Read-File "$($p1.Dir)\log") -match "per-run folder $([regex]::Escape($key28))@1" -and (Read-File "$($p2.Dir)\log") -match "per-run folder $([regex]::Escape($key28))@2" -and $o1.Out -match "DIR=.*@1" -and $o2.Out -match "DIR=.*@2")
    Check 'per-run: the folder locks are released at the end' (@(Get-ChildItem "$root\lock" -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$key28*" }).Count -eq 0)
    # the number is reused: a third run, alone, takes @1 again, and the folders stay two
    $p3 = Start-Held 'pr3' $goPR @('-Checkout', 'per-run')
    $o3 = Wait-Remote $p3.P 120
    Check "per-run: a later run reuses @1 and the number of folders stays 2 (exit $($o3.Code))" ($o3.Code -eq 0 -and (Read-File "$($p3.Dir)\log") -match "per-run folder $([regex]::Escape($key28))@1" -and @(Get-ChildItem "$root\wt" -Directory | Where-Object { $_.Name -like "$key28@*" }).Count -eq 2)
    Check 'per-run: the owner marker of a folder names the folder (prune compares it)' ((Read-File "$root\wt\$key28@2\.mq-owner") -match "(?m)^name=$([regex]::Escape($key28))@2$")
    Check 'per-run: the folders keep no tracking ref of any run' (@(& git -C "$root\wt\$key28@1" for-each-ref --format='%(refname)' refs/remotes 2>$null).Count -eq 0)

    # a shared class (the default) still waits for the worktree's one folder
    $goSh = Join-Path $work 'go-shared'
    $s1 = Start-Held 'sh1' $goSh
    Check 'shared: the first run is in its command' (Wait-Until { Test-Path $s1.Mark } 90)
    $s2 = Start-Held 'sh2' $goSh
    Check 'shared: the second run waits for the worktree (state waiting-worktree), its command has not started' ((Wait-Until { (Get-RunState $s2) -eq 'waiting-worktree' } 60) -and -not (Test-Path $s2.Mark))
    # a third one is stopped by hand while it waits (before its fetch): its runner ends gracefully and still deletes the run's ref
    $s3 = Start-Held 'sh3' $goSh
    Check 'shared: a third run waits too' (Wait-Until { (Get-RunState $s3) -eq 'waiting-worktree' } 60)
    Check 'shared: before it is stopped its ref is in repo.git' (@(Get-RunRefs) -contains "refs/heads/$($s3.Job.ref)")
    [void](Wait-Remote (Start-Remote @('-Stop', $s3.Run)) 60)
    $os3 = Wait-Remote $s3.P 120
    Check "shared: stopped by hand while it waited: exit 130, the command never ran, its ref is deleted (exit $($os3.Code))" ($os3.Code -eq 130 -and -not (Test-Path $s3.Mark) -and @(Get-RunRefs) -notcontains "refs/heads/$($s3.Job.ref)")
    Set-Content $goSh 'go'
    $os1 = Wait-Remote $s1.P 120; $os2 = Wait-Remote $s2.P 120
    Check "shared: both end with exit 0, in the one folder wt\$key28 (exit $($os1.Code) / $($os2.Code))" ($os1.Code -eq 0 -and $os2.Code -eq 0 -and $os1.Out -match [regex]::Escape("DIR=$root\wt\$key28") -and $os2.Out -match [regex]::Escape("DIR=$root\wt\$key28") -and (Read-File "$($s1.Dir)\log") -notmatch 'per-run folder')

    # a killed run: its folder lock is released (taken over: its owner is gone), and the number is the next run's
    Remove-Item $goPR -ErrorAction SilentlyContinue
    $k1 = Start-Held 'kill1' $goPR @('-Checkout', 'per-run')
    Check 'killed run: the run is in its command, holding the lock of @1' ((Wait-Until { Test-Path $k1.Mark } 90) -and (Test-Path "$root\lock\$key28@1\pid"))
    # killed by the `<pid> <start>` pair the runner wrote (never by the bare pid: a number can be reused)
    $kRec = @((Read-File "$($k1.Dir)\pid") -split '\s+'); $kPid = [int]$kRec[0]; $kStart = if ($kRec.Count -gt 1) { [long]$kRec[1] } else { 0 }
    try { $k1.P.Kill() } catch { }
    if ($kPid -gt 0 -and $kStart -gt 0 -and (Alive $kPid) -and [Math]::Abs((Get-StartTicks $kPid) - $kStart) -le 50) { Stop-Process -Id $kPid -Force -ErrorAction SilentlyContinue }
    Check 'killed run: the runner is gone (the lock of @1 is left behind with its dead owner), and its ref was deleted at the checkout' ((Wait-Until { -not (Alive $kPid) } 30) -and (Test-Path "$root\lock\$key28@1\pid") -and @(Get-RunRefs) -notcontains "refs/heads/$($k1.Job.ref)")
    Set-Content $goPR 'go'
    $k2 = Start-Held 'kill2' $goPR @('-Checkout', 'per-run')
    $ok2 = Wait-Remote $k2.P 120
    Check "killed run: the next run takes @1 over and ends with exit 0 (exit $($ok2.Code))" ($ok2.Code -eq 0 -and (Read-File "$($k2.Dir)\log") -match "per-run folder $([regex]::Escape($key28))@1" -and @(Get-ChildItem "$root\lock" -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$key28*" }).Count -eq 0)
    [void](Wait-Remote (Start-Remote @('-Stop', $k1.Run)) 60)

    # the class's own `Checkout` reaches a direct run: the plan of the class entry that says per-run has the folder `<key>@<n>` and "checkout": "per-run", one that says nothing the shared folder
    $rkBody = { param([string]$extra) "@{ Free = @{ MinFreeGb = 1; MinFreeMemGb = 0.2; KeepFreeGb = @{ windows = 0.2; macos = 0.2 }; CpuIdle = 101; ProbeSeconds = 30 }; Jobs = @{ Default = @{ MemGb = 0.2; Threads = 1 } }; Needs = @{ prtest = @{ MemGb = 0.2; Threads = 1 } }; DefaultClass = 'prtest'; Classes = @{ prtest = @{ par = @{ Run = 60; Sync = 1; Cold = 1$extra } } } }" }
    foreach ($case in @(@{ N = 'per-run'; Extra = '; Checkout = ''per-run''' }, @{ N = 'shared'; Extra = '' })) {
        $rk = Join-Path $work "ranking-$($case.N).psd1"; Write-TestFile $rk (& $rkBody $case.Extra)
        $pcf = Join-Path $work "project-$($case.N).psd1"; Write-TestFile $pcf "@{ Name = 'prtest'; Ranking = '$($rk.Replace("'", "''"))'; Dispatcher = @{ Name = 'desk' } }"
        $rd = Wait-Remote (Start-Remote @('-DryRun', '-Machine', 'par', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $w28 @{ MQ_PROJECT_CONFIG = $pcf }) 90
        if ($case.N -eq 'per-run') { Check "class entry: Checkout = 'per-run' puts `"checkout`": `"per-run`" in the job file and <key>@<n> in the plan (exit $($rd.Code))" ($rd.Code -eq 0 -and $rd.Out -match '"checkout":\s+"per-run"' -and $rd.Out -match [regex]::Escape("$key28@<n>")) }
        else { Check "class entry: no Checkout is the shared folder (exit $($rd.Code))" ($rd.Code -eq 0 -and $rd.Out -match '"checkout":\s+"shared"' -and $rd.Out -notmatch '@<n>') }
    }

    # 29. the audit of M-B (docs/transport/sync.md, "The negotiation refs", docs/transport/runner.md, "A run id taken by another job")
    # H1: a run that has run before sends and fetches only what is new. The push is measured by git's own count of the objects it packs (trace2, `write_pack_file/wrote`), the
    # fetch by the `remote: Total <n>` line of a fetch into the folder the runner left (a probe commit pushed by hand: what the next run would fetch).
    # (only the events of the push's own pack-objects, a child of the push: its `sid` has one `/`. The pack-objects of a gc that receive-pack started (the machine's repack, not the push) is deeper.)
    function Get-PackedObjects([string]$f) { $n = 0; foreach ($l in @(Get-Content -LiteralPath $f -ErrorAction SilentlyContinue)) { if ($l -match '"sid":"[^"/]*/[^"/]*"' -and $l -match '"key":"write_pack_file/wrote","value":"(\d+)"') { $n += [int]$Matches[1] } }; $n }
    function Get-ProbeFetchTotal([string]$src, [string]$folder) {
        & { $ErrorActionPreference = 'Continue'
            Set-Content "$src\probe.txt" "probe $(Get-Random)"; git -C $src add -A *> $null; git -C $src -c user.name=t -c user.email=t@t commit -q -m probe *> $null
            git -C $src push -q --force "$root\repo.git" 'HEAD:refs/heads/wip-run/probe-neg' *> $null
            $out = (git -C $folder fetch --progress --no-recurse-submodules origin '+refs/heads/wip-run/probe-neg:refs/remotes/origin/wip-run/probe-neg' 2>&1 | Out-String)
            git -C $folder update-ref -d refs/remotes/origin/wip-run/probe-neg *> $null
            git --git-dir "$root\repo.git" update-ref -d refs/heads/wip-run/probe-neg *> $null
            if ($out -match 'remote: Total (\d+)') { [int]$Matches[1] } else { -1 }
        }
    }
    $wH = Join-Path $work 'neg'; New-Item -ItemType Directory $wH | Out-Null
    & { $ErrorActionPreference = 'Continue'; git init -q $wH *> $null; 1..40 | ForEach-Object { Set-Content "$wH\f$_.txt" "file $_" }; git -C $wH add -A *> $null; git -C $wH -c user.name=t -c user.email=t@t commit -q -m init *> $null }
    $keyH = Get-WorktreeKey $wH; $baseH = Get-SubKey $keyH; $folderH = "$root\wt\$keyH"
    $negRun = { param([string]$file, [string[]]$extra, [string]$cmd, [string]$trace) Set-Content "$wH\$file" "changed $(Get-Random)"; Wait-Remote (Start-Remote (@('-Machine', 'par') + $extra + @('--', 'powershell', '-NoProfile', '-Command', "`"$cmd`"")) $wH @{ GIT_TRACE2_EVENT = $trace }) 120 }
    $h1 = & $negRun 'f1.txt' @() 'exit 0' "$work\neg1.trace"
    $h2 = & $negRun 'f2.txt' @() 'exit 0' "$work\neg2.trace"
    $nh1 = Get-PackedObjects "$work\neg1.trace"; $nh2 = Get-PackedObjects "$work\neg2.trace"
    Check "negotiation (H1): the first push of a worktree sends its history ($nh1 objects, exit $($h1.Code)), the second only what is new ($nh2 objects, exit $($h2.Code); before this fix it sent all of them again)" ($h1.Code -eq 0 -and $h2.Code -eq 0 -and $nh1 -ge 40 -and $nh2 -gt 0 -and $nh2 -lt 10)
    $baseSha = (& git --git-dir "$root\repo.git" rev-parse -q --verify "refs/mq-base/$baseH" 2>$null)
    $folderBase = (& git -C $folderH rev-parse -q --verify refs/mq/base 2>$null); $folderHead = (& git -C $folderH rev-parse HEAD 2>$null)
    Check "negotiation (H1): repo.git keeps refs/mq-base/<16 hex of the worktree key> and the folder refs/mq/base, both at the checked-out HEAD; no run ref, no tracking ref is left" ($baseSha -and $baseSha -eq $folderHead -and $folderBase -eq $folderHead -and @(& git --git-dir "$root\repo.git" for-each-ref --format='%(refname)' "refs/heads/wip-run" 2>$null | Where-Object { $_ -match $keyH }).Count -eq 0 -and @(& git -C $folderH for-each-ref --format='%(refname)' refs/remotes 2>$null).Count -eq 0)
    $ft = Get-ProbeFetchTotal $wH $folderH
    Check "negotiation (H1): the fetch of the next run into that folder receives only what is new ($ft objects; all of them are over 40)" ($ft -gt 0 -and $ft -lt 10)
    # the same in a per-run folder (<key>@1, reused by the second run): the push base is the worktree's, the fetch base the folder's; and L3: what run 1 left untracked is gone for run 2
    $h3 = & $negRun 'f3.txt' @('-Checkout', 'per-run') 'Set-Content junk.txt left; exit 0' "$work\neg3.trace"
    $h4 = & $negRun 'f4.txt' @('-Checkout', 'per-run') 'if (Test-Path junk.txt) { exit 9 } else { exit 0 }' "$work\neg4.trace"
    $nh4 = Get-PackedObjects "$work\neg4.trace"
    Check "negotiation (H1): per-run, the push of a later run is small too ($nh4 objects, exits $($h3.Code)/$($h4.Code))" ($h3.Code -eq 0 -and $nh4 -gt 0 -and $nh4 -lt 10)
    Check "per-run leftovers (L3): run 2 in the reused folder $keyH@1 does not see run 1's untracked junk.txt (exit $($h4.Code)); the owner marker is still there" ($h4.Code -eq 0 -and (Read-File "$root\wt\$keyH@1\.mq-owner") -match "(?m)^name=$([regex]::Escape($keyH))@1$" -and -not (Test-Path "$root\wt\$keyH@1\junk.txt"))
    $folderH1 = "$root\wt\$keyH@1"
    Check 'negotiation (H1): the per-run folder has its own refs/mq/base at its HEAD' ((& git -C $folderH1 rev-parse -q --verify refs/mq/base 2>$null) -and (& git -C $folderH1 rev-parse -q --verify refs/mq/base 2>$null) -eq (& git -C $folderH1 rev-parse HEAD 2>$null))
    $ft1 = Get-ProbeFetchTotal $wH $folderH1
    Check "negotiation (H1): and so does the fetch of the next run into it ($ft1 objects)" ($ft1 -gt 0 -and $ft1 -lt 10)

    # MBF2 (nice 1): a base ref with a lock that a killed `update-ref` left (older than 1 h) is updated by the next run all the same; a fresh lock is not touched
    $lockRepo = "$root\repo.git\refs\mq-base\$baseH.lock"; $lockFolder = "$folderH\.git\refs\mq\base.lock"
    $baseBefore = (& git --git-dir "$root\repo.git" rev-parse "refs/mq-base/$baseH" 2>$null)
    foreach ($l in @($lockRepo, $lockFolder)) { [IO.File]::WriteAllText($l, ''); [IO.File]::SetLastWriteTimeUtc($l, [DateTime]::UtcNow.AddHours(-2)) }
    $h5 = & $negRun 'f5.txt' @() 'exit 0' "$work\neg5.trace"
    $head5 = (& git -C $folderH rev-parse HEAD 2>$null)
    Check "stale base lock (nice 1): the run ends with exit $($h5.Code), refs/mq-base/<key> and refs/mq/base move to its HEAD ($head5, was $baseBefore), both old locks are gone" ($h5.Code -eq 0 -and $head5 -ne $baseBefore -and (& git --git-dir "$root\repo.git" rev-parse "refs/mq-base/$baseH" 2>$null) -eq $head5 -and (& git -C $folderH rev-parse refs/mq/base 2>$null) -eq $head5 -and -not (Test-Path $lockRepo) -and -not (Test-Path $lockFolder))
    [IO.File]::WriteAllText($lockRepo, '')
    $h6 = & $negRun 'f6.txt' @() 'exit 0' "$work\neg6.trace"
    Check "stale base lock (nice 1): a lock of the last minutes stays (a live git may hold it): the base keeps the earlier commit, the run ends with exit $($h6.Code) all the same" ($h6.Code -eq 0 -and (Test-Path $lockRepo) -and (& git --git-dir "$root\repo.git" rev-parse "refs/mq-base/$baseH" 2>$null) -eq $head5)
    Remove-Item -Force $lockRepo -ErrorAction SilentlyContinue

    # Q11t: a push never runs its own `gc --auto` (receive.autogc = false): git starts one when objects\17 holds more than 27 loose objects. repo.git gets 27 more (blobs whose id starts with 17) and then
    # a run pushes a changed file whose blob id starts with 17 too. The packs written below the push's own pack-objects (sid with two or more `/`) are the gc's repack: none (before the fix: 75 objects).
    $sha1 = [Security.Cryptography.SHA1]::Create()
    $findBlobs = { param([string]$prefix, [int]$want) $found = New-Object Collections.ArrayList; for ($i = 0; $found.Count -lt $want; $i++) { $t = "$prefix $i"; $b = [Text.Encoding]::UTF8.GetBytes($t); $d = $sha1.ComputeHash([Text.Encoding]::ASCII.GetBytes("blob $($b.Length)`0") + $b); if ($d[0] -eq 0x17) { [void]$found.Add($t) } }; $found }
    $fillDir = Join-Path $work 'gcfill'; New-Item -ItemType Directory $fillDir | Out-Null
    $fillTexts = & $findBlobs 'gc fill' 27; $fillPaths = New-Object Collections.ArrayList
    foreach ($ft in $fillTexts) { $fp = "$fillDir\f$($fillPaths.Count).txt"; [IO.File]::WriteAllText($fp, $ft); [void]$fillPaths.Add($fp) }
    [IO.File]::WriteAllText("$work\gcfill.lst", (($fillPaths -join "`n") + "`n"))
    & { $ErrorActionPreference = 'Continue'; cmd /c "git --git-dir `"$root\repo.git`" hash-object -w --stdin-paths < `"$work\gcfill.lst`" > nul" *> $null }
    $loose17 = @(Get-ChildItem "$root\repo.git\objects\17" -File -ErrorAction SilentlyContinue).Count
    $pushText = (& $findBlobs 'gc push' 1)[0]
    [IO.File]::WriteAllText("$wH\f7.txt", $pushText)
    $h7 = Wait-Remote (Start-Remote @('-Machine', 'par', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $wH @{ GIT_TRACE2_EVENT = "$work\neg7.trace" }) 120
    $deepWrites = 0; foreach ($l in @(Get-Content -LiteralPath "$work\neg7.trace" -ErrorAction SilentlyContinue)) { if ($l -match '"sid":"[^"/]*(/[^"/]*){2,}"' -and $l -match '"key":"write_pack_file/wrote","value":"(\d+)"') { $deepWrites += [int]$Matches[1] } }
    $autoGc = "$(& git --git-dir "$root\repo.git" config --get receive.autogc 2>$null)".Trim()
    Check "receive.autogc (Q11t): with $loose17 loose objects in objects\17 and a push of one more, the push starts no gc of its own ($deepWrites objects written below it, exit $($h7.Code)) and repo.git says receive.autogc = '$autoGc'" ($h7.Code -eq 0 -and $loose17 -ge 27 -and $deepWrites -lt 10 -and $autoGc -eq 'false')

    # Q12t: `stop` of a run whose runner died (the pid names a process that is gone), against readers and a second closer.
    function New-DeadRun([string]$id) {
        $q = "$root\run\$id"; New-Item -ItemType Directory -Force $q | Out-Null
        $v = Start-Ping 60 "-l $mk6"; $ticks = Get-StartTicks $v.Id; $v.Kill(); [void]$v.WaitForExit(10000)
        [IO.File]::WriteAllText("$q\pid", "$($v.Id) $ticks"); [IO.File]::WriteAllText("$q\log", "x`n"); $q
    }
    # (1) the run's log is held open for reading while `stop` appends to it: the append is not refused, the call does not throw before the exit file
    $q1 = New-DeadRun '20260101-000011-aa01'
    $q1Held = [IO.File]::Open("$q1\log", 'Open', 'Read', 'ReadWrite')
    try { $q1s = Invoke-Agent $m 'stop' ([ordered]@{ RunId = '20260101-000011-aa01'; Why = 'hand' }) 60 } finally { $q1Held.Dispose() }
    Check "stop with the log held open (Q12t 1): RC-STOPPED 'not a live runner', an exit file (130), the log line appended (exit $($q1s.Code): $($q1s.Out.Trim()))" ($q1s.Code -eq 0 -and $q1s.Out -match 'RC-STOPPED \d+ not a live runner' -and (Read-File "$q1\exit") -eq '130' -and (Read-File "$q1\log") -match 'found no live runner')
    # (2) two closers of one dead run, started together: both answer RC-STOPPED, one exit file, no temp file left
    $q2Bad = 0
    foreach ($n in 1..3) {
        $q2Id = "20260101-000012-bb0$n"; $q2 = New-DeadRun $q2Id
        $q2v = Join-Path $work "q12-stop-$n.xml"; Export-Clixml -Path $q2v -InputObject ([ordered]@{ RunId = $q2Id; Why = 'hand' })
        $q2a = Start-Ps $agentCall "stop `"$q2v`" `"$work\q12-stop-$n-a.txt`" 90" $repo @{ MQ_TEST_REPO = $repo }
        $q2b = Start-Ps $agentCall "stop `"$q2v`" `"$work\q12-stop-$n-b.txt`" 90" $repo @{ MQ_TEST_REPO = $repo }
        [void](Wait-Remote $q2a 120); [void](Wait-Remote $q2b 120)
        $oa = Get-Content -Raw "$work\q12-stop-$n-a.txt" -ErrorAction SilentlyContinue; $ob = Get-Content -Raw "$work\q12-stop-$n-b.txt" -ErrorAction SilentlyContinue
        if (-not ($oa -match 'CODE=0' -and $ob -match 'CODE=0' -and $oa -match 'RC-STOPPED' -and $ob -match 'RC-STOPPED' -and (Read-File "$q2\exit") -eq '130' -and @(Get-ChildItem $q2 -Filter 'exit*').Count -eq 1 -and @(Get-ChildItem $q2 -Filter '*.tmp').Count -eq 0)) { $q2Bad++; Write-Host "  (two stops, round ${n}: exit='$(Read-File "$q2\exit")' files=[$((Get-ChildItem $q2 -Force | ForEach-Object Name) -join ',')] a=$oa b=$ob)" }
    }
    Check "two stops of one dead run together (Q12t 2): both RC-STOPPED, one exit file (130), no temp file, in 3 rounds ($q2Bad bad)" ($q2Bad -eq 0)
    # (3) `stop` is written whole: a hand stop over a `stop` that stands is never seen empty by a reader polling the file meanwhile (bounded by the call)
    $q3Empty = 0; $q3Reads = 0
    foreach ($n in 1..3) {
        $q3Id = "20260101-000013-cc0$n"; $q3 = New-DeadRun $q3Id; [IO.File]::WriteAllText("$q3\stop", 'stop')
        $q3v = Join-Path $work "q12-stop3-$n.xml"; Export-Clixml -Path $q3v -InputObject ([ordered]@{ RunId = $q3Id; Why = 'hand' })
        $q3p = Start-Ps $agentCall "stop `"$q3v`" `"$work\q12-stop3-$n.txt`" 90" $repo @{ MQ_TEST_REPO = $repo }
        $q3t = Get-Date
        while (-not $q3p.P.HasExited -and ((Get-Date) - $q3t).TotalSeconds -lt 120) {
            try { $f = New-Object IO.FileStream("$q3\stop", 'Open', 'Read', 'ReadWrite,Delete'); try { $q3Reads++; if ($f.Length -eq 0) { $q3Empty++ } } finally { $f.Dispose() } } catch { }
        }
        [void](Wait-Remote $q3p 120)
    }
    Check "stop file (Q12t 3): $q3Reads reads of it while 3 hand stops rewrote it, none empty ($q3Empty), and it says hand" ($q3Reads -gt 0 -and $q3Empty -eq 0 -and (Read-File "$q3\stop") -eq 'hand')
    # (4) prepare does not rewrite repo.git\config when receive.autogc is false already; it does set it when it is not
    $cfg = "$root\repo.git\config"; $prepVars = Join-Path $work 'q12-prep.xml'; Export-Clixml -Path $prepVars -InputObject ([ordered]@{})
    $prepOut = Join-Path $work 'q12-prep.txt'
    [void](Wait-Remote (Start-Ps $agentCall "prepare `"$prepVars`" `"$prepOut`" 120" $repo @{ MQ_TEST_REPO = $repo }) 150)
    $cfgT0 = (Get-Item $cfg).LastWriteTimeUtc
    [void](Wait-Remote (Start-Ps $agentCall "prepare `"$prepVars`" `"$prepOut`" 120" $repo @{ MQ_TEST_REPO = $repo }) 150)
    $cfgT1 = (Get-Item $cfg).LastWriteTimeUtc
    & git --git-dir "$root\repo.git" config receive.autogc true
    [void](Wait-Remote (Start-Ps $agentCall "prepare `"$prepVars`" `"$prepOut`" 120" $repo @{ MQ_TEST_REPO = $repo }) 150)
    $cfgAuto = "$(& git --git-dir "$root\repo.git" config --get receive.autogc 2>$null)".Trim()
    Check "prepare (Q12t 4): a second prepare leaves repo.git\config as it is ($cfgT0 / $cfgT1), a changed receive.autogc is set to false again ('$cfgAuto')" ($cfgT1 -eq $cfgT0 -and $cfgAuto -eq 'false')

    # MBF2 (nice 2): a `reference-transaction` hook that never ends for the base refs: the command still starts, the update is ended after 20 s with the hook, the run ends with exit 0
    $hookSleep = 600 + (Get-Random -Maximum 300); $hookFile = "$root\repo.git\hooks\reference-transaction"
    New-Item -ItemType Directory -Force "$root\repo.git\hooks" | Out-Null
    [IO.File]::WriteAllText($hookFile, "#!/bin/sh`n[ `"`$1`" = prepared ] || exit 0`nif grep -q ' refs/mq-base/'; then exec sleep $hookSleep; fi`nexit 0`n")
    $ranMark = Join-Path $work 'ran-hook.txt'; Remove-Item $ranMark -ErrorAction SilentlyContinue
    try { $h7 = & $negRun 'f7.txt' @() "Set-Content '$ranMark' ran; exit 0" "$work\neg7.trace" } finally { Remove-Item $hookFile -Force -ErrorAction SilentlyContinue }
    $hookLeft = @(Get-CimInstance Win32_Process -Filter "Name='sleep.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match "\b$hookSleep\b" })
    Check "bounded base refs (nice 2): the command ran and the run ends with exit $($h7.Code) although updating the base refs hangs; the log says it was ended after 20 s" ($h7.Code -eq 0 -and (Test-Path $ranMark) -and $h7.Out -match 'updating the base refs did not end in 20 s')
    Check "bounded base refs (nice 2): no hook process (sleep $hookSleep) is left ($($hookLeft.Count))" ($hookLeft.Count -eq 0)
    Remove-Item -Force $lockRepo, $lockFolder -ErrorAction SilentlyContinue

    # M1: a run id that two controllers drew. The agent: a second `start` of the id with ANOTHER job is refused (and never answers the first run's pid), the same job again is the same pid
    $colId = New-RunId; $colRd = "$root\run\$colId"
    # (New-StartVars writes one file per run id: each job's vars are copied away before the next is made)
    $colVarsA = New-StartVars $colId $true; Copy-Item $colVarsA "$colVarsA.a" -Force; $colVarsA = "$colVarsA.a"
    $colVarsB = New-StartVars $colId $false 'wip/none' ('1' * 40); Copy-Item $colVarsB "$colVarsB.b" -Force; $colVarsB = "$colVarsB.b"
    $ca = Start-Ps $agentStart "`"$colVarsA`"" $repo @{ MQ_TEST_REPO = $repo }
    Check 'collision (M1): the first start has taken the run id (its runner is 5 s from writing its pid)' (Wait-Until { (Test-Path "$colRd\claim") -and -not (Test-Path "$colRd\pid") } 30)
    $cb = Start-Ps $agentStart "`"$colVarsB`"" $repo @{ MQ_TEST_REPO = $repo }
    $coa = (Wait-Remote $ca 90).Out; $cob = (Wait-Remote $cb 90).Out
    Check "collision (M1): the first start answers RC-STARTED, the second (another job, one run id) RC-FAIL run id taken by another job ($($coa.Trim()) | $($cob.Trim()))" ($coa -match 'RC-STARTED \d+' -and $cob -match 'RC-FAIL run id taken by another job' -and $cob -notmatch 'RC-STARTED')
    $coPid = ((Read-File "$colRd\pid") -split '\s+')[0]
    $cc = (Wait-Remote (Start-Ps $agentStart "`"$colVarsB`"" $repo @{ MQ_TEST_REPO = $repo }) 90).Out
    $cd = (Wait-Remote (Start-Ps $agentStart "`"$colVarsA`"" $repo @{ MQ_TEST_REPO = $repo }) 90).Out
    Check "collision (M1): once the runner has its pid the other job is still refused, and the first job's own retry answers its pid ($coPid; $($cc.Trim()) | $($cd.Trim()))" ($cc -match 'RC-FAIL run id taken by another job' -and $cd -match "RC-STARTED $coPid\b" -and (Read-File "$colRd\job.json") -match ('0' * 40))
    [void](Wait-Until { Test-Path "$colRd\exit" } 60)
    # the controller: B draws A's id (the test hook), start is refused, B takes a new id and runs ITS commit; A goes on with its own and is not stopped
    $goCol = Join-Path $work 'go-collide'
    Set-Content "$w28\tree.txt" 'ONE'
    $colA = Start-Held 'colA' $goCol @('-Checkout', 'per-run')
    Check 'collision (M1): run A is in its command' (Wait-Until { Test-Path $colA.Mark } 90)
    Set-Content "$w28\tree.txt" 'TWO'
    $colB = Start-Held 'colB' $goCol @('-Checkout', 'per-run') @{ MQ_REMOTE_TEST_RUN_ID = $colA.Run }
    Check 'collision (M1): run B ends up with a run id of its own and is in its command, while A still is' ((Wait-Until { Test-Path $colB.Mark } 90) -and $colB.Run -and $colB.Run -ne $colA.Run -and (Get-RunState $colA) -eq 'running')
    Check "collision (M1): each tests its own tree and commit (marks: $(Read-File $colA.Mark) | $(Read-File $colB.Mark))" ((Read-File $colA.Mark) -eq "ONE $($colA.Job.commit)" -and (Read-File $colB.Mark) -eq "TWO $($colB.Job.commit)" -and $colA.Job.commit -ne $colB.Job.commit)
    Set-Content $goCol 'go'
    $oColA = Wait-Remote $colA.P 120; $oColB = Wait-Remote $colB.P 120
    Check "collision (M1): B's controller said the id was taken and tried again with a new one; A's result is its own (TREE=ONE, exit $($oColA.Code)), B's its own (TREE=TWO, exit $($oColB.Code))" ($oColB.Out -match 'run id taken by another job; trying again as \d{8}-\d{6}-[0-9a-f]{8}' -and $oColA.Code -eq 0 -and $oColA.Out -match 'TREE=ONE' -and $oColA.Out -notmatch 'TREE=TWO' -and $oColB.Code -eq 0 -and $oColB.Out -match 'TREE=TWO' -and $oColB.Out -notmatch 'TREE=ONE')
    Check "collision (M1): A's run folder still holds A's job (its commit), and A's log has no word of B" ((Read-File "$($colA.Dir)\job.json") -match $colA.Job.commit -and (Read-File "$($colA.Dir)\log") -notmatch [regex]::Escape($colB.Run))

    # M2: a submodule the job lists whose ref is overwritten while the run is held before its fetch ends the run as infrastructure (exit 3), the command never starts; and after a
    # normal run its refs are gone and the base refs of the submodules are kept
    function Start-Held-In([string]$cwd) {      # Start-Held for the worktree $cwd, a plain command, held before its fetch
        $watch = New-RunDirWatcher
        $p = Start-Remote (@('-Machine', 'par') + $okRun) $cwd $hold
        [void](Wait-Until { $d = & $watch; $d -and (Test-Path "$($d.FullName)\job.json") } 90)
        $d = & $watch
        $job = if ($d) { Read-File "$($d.FullName)\job.json" | ConvertFrom-Json } else { $null }
        [pscustomobject]@{ P = $p; Dir = "$($d.FullName)"; Run = "$($d.Name)"; Job = $job }
    }
    $parM = Join-Path $work 'smh\par'; New-SubParent $parM
    $subM = "$parM\libs\sub"; $innerM = "$subM\inner"; $keyM = Get-WorktreeKey $parM
    $zNormal = Wait-Remote (Start-Remote $okRun $parM) 120
    $zRefs = @(& git --git-dir "$root\repo.git" for-each-ref --format='%(refname)' refs/heads/wipsub-run refs/mq-base 2>$null)
    $zBases = @($zRefs | Where-Object { $_ -like 'refs/mq-base/*' })
    Check "submodules (M2): after a run the runner deleted its wipsub-run refs (Low 6) and kept the negotiation refs of the worktree and of both submodules (exit $($zNormal.Code); refs: $($zRefs -join ' '))" ($zNormal.Code -eq 0 -and @($zRefs | Where-Object { $_ -like 'refs/heads/wipsub-run/*' -and $_ -match $keyM }).Count -eq 0 -and $zRefs -contains "refs/mq-base/$(Get-SubKey $keyM)" -and $zRefs -contains "refs/mq-base/$(Get-SubKey $keyM)-$(Get-SubKey 'libs/sub')" -and $zRefs -contains "refs/mq-base/$(Get-SubKey $keyM)-$(Get-SubKey 'libs/sub/inner')")
    $zh = Start-Held-In $parM
    Check 'submodules (M2): a held run lists both submodules in its job file (subs)' ($zh.Job -and @($zh.Job.subs.PSObject.Properties).Count -eq 2 -and (Wait-Until { (Get-RunState $zh) -eq 'syncing' } 60))
    $zInnerKey = Get-SubKey 'libs/sub/inner'
    & { $ErrorActionPreference = 'Continue'; git -C $innerM push -q --force "$root\repo.git" "HEAD:refs/heads/wipsub-run/$($zh.Run)/$zInnerKey" *> $null }
    Set-Content "$($zh.Dir)\sync-go" 'go'
    $zo = Wait-Remote $zh.P 120
    Check "submodules (M2): the nested submodule's ref was overwritten before the fetch: exit 3, infrastructure, the run says which submodule and what it was given, the command never ran (exit $($zo.Code))" ($zo.Code -eq 3 -and $zo.Out -match 'infrastructure: runner error: submodule libs/sub/inner: its ref holds' -and $zo.Out -match 'the run is not given what it was sent')
    Check 'submodules (M2): and its refs are gone all the same' (@(& git --git-dir "$root\repo.git" for-each-ref --format='%(refname)' "refs/heads/wipsub-run/$($zh.Run)" "refs/heads/wip-run/$($zh.Run)" 2>$null).Count -eq 0)

    # L2 + Low 6: a runner killed (by the <pid> <start> pair, as the agent names it) before its checkout leaves its refs; `-Stop` closes the run and deletes them
    $kh = Start-Held 'killhold' $goOpen @() $hold
    Check 'killed run (L2): a held run is pushed and not yet fetched: its ref is in repo.git' ((Wait-Until { (Get-RunState $kh) -eq 'syncing' } 60) -and @(Get-RunRefs) -contains "refs/heads/$($kh.Job.ref)")
    $khRec = @((Read-File "$($kh.Dir)\pid") -split '\s+'); $khPid = [int]$khRec[0]; $khStart = if ($khRec.Count -gt 1) { [long]$khRec[1] } else { 0 }
    if ($khPid -gt 0 -and $khStart -gt 0 -and (Alive $khPid) -and [Math]::Abs((Get-StartTicks $khPid) - $khStart) -le 50) { Stop-Process -Id $khPid -Force -ErrorAction SilentlyContinue }
    Check 'killed run (L2): the runner is gone and could not delete its ref' ((Wait-Until { -not (Alive $khPid) } 30) -and @(Get-RunRefs) -contains "refs/heads/$($kh.Job.ref)")
    [void](Wait-Remote (Start-Remote @('-Stop', $kh.Run)) 60)
    [void](Wait-Remote $kh.P 60)
    Check "killed run (L2): `-Stop` (by hand) closed the run with 130 and deleted its ref ($(Read-File "$($kh.Dir)\exit"))" ((Read-File "$($kh.Dir)\exit") -eq '130' -and @(Get-RunRefs) -notcontains "refs/heads/$($kh.Job.ref)")

    # N1 / BASES: prune deletes the negotiation refs of a worktree that has no folder left (one `update-ref --stdin`), keeps those of a worktree that has one (a per-run folder `<key>@<n>` counts for `<key>`)
    # (a root of its own, `zp`: a prune -Apply of this test's main root would delete the folders of the cases above, whose worktrees are not this repository's)
    $zr = Join-Path $root 'zprune'; New-Item -ItemType Directory -Force "$zr\wt", "$zr\lock" | Out-Null
    Write-TestFile (Join-Path $mhome 'machines\zp.psd1') "@{ Alias = 'zp'; Os = 'windows'; Root = '$zr'; MaxJobs = 1; Transport = 'local' }"
    $mz = Resolve-Machine (Import-Machines $mhome) 'zp'
    & { $ErrorActionPreference = 'Continue'; git init --bare -q "$zr\repo.git" *> $null; git -C $wH push -q --force "$zr\repo.git" 'HEAD:refs/heads/seed' *> $null }
    $seedZ = (& git --git-dir "$zr\repo.git" rev-parse refs/heads/seed 2>$null)
    $goneKey = 'gone-wt-z'; $goneRefs = @("refs/mq-base/$(Get-SubKey $goneKey)", "refs/mq-base/$(Get-SubKey $goneKey)-$(Get-SubKey 'libs/sub')")
    $perKey = 'perrun-wt-z'; $perRef = "refs/mq-base/$(Get-SubKey $perKey)"
    $keptKey = 'kept-wt-z'; $keptRef = "refs/mq-base/$(Get-SubKey $keptKey)"
    New-Item -ItemType Directory -Force "$zr\wt\$perKey@1", "$zr\wt\$keptKey" | Out-Null
    [IO.File]::WriteAllText("$zr\wt\$perKey@1\.mq-owner", "repo=$repoId`npath=c:\no\such\perrun`nclone=$cloneDir`nname=$perKey@1`n")
    & { $ErrorActionPreference = 'Continue'; foreach ($rf in @($goneRefs) + @($perRef, $keptRef)) { git --git-dir "$zr\repo.git" update-ref $rf $seedZ *> $null } }
    $listZ = { @(& git --git-dir "$zr\repo.git" for-each-ref --format='%(refname)' refs/mq-base 2>$null) }
    $pb0 = (Invoke-Agent $mz 'prune' (Get-PruneVars 0) 120).Out
    $leftBefore = & $listZ
    Check 'prune bases: without -Apply the 2 orphans are counted (BASES|2|stale) and nothing is deleted' ($pb0 -match '(?m)^BASES\|2\|stale' -and @($goneRefs | Where-Object { $leftBefore -contains $_ }).Count -eq 2)
    # a per-run folder is locked by its own `@n` lock (a live owner): prune says so, and deletes nothing of it (Low 6)
    New-Item -ItemType Directory -Force "$zr\lock\$perKey@1" | Out-Null; [IO.File]::WriteAllText("$zr\lock\$perKey@1\pid", "$PID $(Get-StartTicks $PID)")
    $pb1 = (Invoke-Agent $mz 'prune' (Get-PruneVars 1) 120).Out
    $leftAfter = & $listZ
    Check "prune bases: -Apply deletes the 2 orphans (BASES|2|deleted) and keeps those of the worktrees that have a folder (a foreign one too); the per-run folder is locked by its own @1 lock and stays" ($pb1 -match '(?m)^BASES\|2\|deleted' -and @($goneRefs | Where-Object { $leftAfter -contains $_ }).Count -eq 0 -and $leftAfter -contains $perRef -and $leftAfter -contains $keptRef -and (Get-WtLine $pb1 "$perKey@1") -match '\|locked\|0$' -and (Test-Path "$zr\wt\$perKey@1"))
    Remove-Item -Recurse -Force "$zr\lock\$perKey@1" -ErrorAction SilentlyContinue
    $pb2 = (Invoke-Agent $mz 'prune' (Get-PruneVars 1) 120).Out
    $leftEnd = & $listZ
    Check 'prune bases: without the lock the per-run folder is stale and goes, and its base ref goes with it in the same prune' ((Get-WtLine $pb2 "$perKey@1") -match '\|stale\|1$' -and -not (Test-Path "$zr\wt\$perKey@1") -and $leftEnd -notcontains $perRef -and $leftEnd -contains $keptRef -and $pb2 -match '(?m)^BASES\|1\|deleted')

    # MBF2 (should fix): one ref that cannot be locked must not keep the others. A fresh `.lock` on one of two dead run refs and on one of two orphan bases: the others are deleted and the
    # report counts the refs gone (1 each, not the 2 listed); a `.lock` older than an hour (a killed `update-ref` left it) is removed and everything is deleted.
    $zg = "$zr\repo.git"; $plK1 = Get-SubKey 'pl-gone-1'; $plK2 = Get-SubKey 'pl-gone-2'; $plD1 = 'refs/heads/wip-run/20200101-000000-d1'; $plD2 = 'refs/heads/wip-run/20200101-000000-d2'
    $env:GIT_COMMITTER_DATE = '2020-01-01T00:00:00'; $env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
    try { $oldZ = (& git --git-dir $zg commit-tree -m old "$seedZ^{tree}" 2>$null) } finally { foreach ($v in 'GIT_COMMITTER_DATE', 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue } }
    $plSeed = { param([string[]]$refs) & { $ErrorActionPreference = 'Continue'; foreach ($r in $refs) { git --git-dir $zg update-ref $r $oldZ *> $null } } }
    $plLeft = { @(& git --git-dir $zg for-each-ref --format='%(refname)' refs/heads/wip-run refs/mq-base 2>$null | Where-Object { $_ -ne $keptRef }) }       # (the kept worktree's base stays all through)
    & $plSeed @($plD1, $plD2, "refs/mq-base/$plK1", "refs/mq-base/$plK2")
    $plL1 = "$zg\$($plD1 -replace '/', '\').lock"; $plL2 = "$zg\refs\mq-base\$plK1.lock"
    [IO.File]::WriteAllText($plL1, ''); [IO.File]::WriteAllText($plL2, '')
    $pl1 = (Invoke-Agent $mz 'prune' (Get-PruneVars 1) 120).Out; $plLeft1 = & $plLeft
    Check "prune locks: a fresh lock on one of two dead run refs and on one of two orphan bases: the others are deleted and the report counts them (REFS|1|deleted, BASES|1|deleted; left: $($plLeft1 -join ' '))" ($pl1 -match '(?m)^REFS\|1\|deleted' -and $pl1 -match '(?m)^BASES\|1\|deleted' -and $plLeft1.Count -eq 2 -and $plLeft1 -contains $plD1 -and $plLeft1 -contains "refs/mq-base/$plK1" -and (Test-Path $plL1))
    foreach ($l in @($plL1, $plL2)) { [IO.File]::SetLastWriteTimeUtc($l, [DateTime]::UtcNow.AddHours(-2)) }
    & $plSeed @($plD2, "refs/mq-base/$plK2")
    $pl2 = (Invoke-Agent $mz 'prune' (Get-PruneVars 1) 120).Out; $plLeft2 = & $plLeft
    Check "prune locks: a lock older than an hour is removed and all are deleted (REFS|2|deleted, BASES|2|deleted; left: $($plLeft2 -join ' '))" ($pl2 -match '(?m)^REFS\|2\|deleted' -and $pl2 -match '(?m)^BASES\|2\|deleted' -and $plLeft2.Count -eq 0 -and -not (Test-Path $plL1) -and -not (Test-Path $plL2))

    # Low 6: a job file with no commit ends as infrastructure and runs nothing (the Windows twin of the macOS case)
    $nocId = New-RunId; $nocRd = "$root\run\$nocId"
    $nocJob = (New-JobFile $m ([ordered]@{ RunId = $nocId; Worktree = "noc-$nocId"; Ref = 'wip/two-starts'; Commit = $seedSha; Command = @('cmd', '/c', 'echo SHOULD-NOT-RUN'); RepoId = ''; OwnerPath = ''; Clone = '' })) | ConvertFrom-Json
    $nocJob.PSObject.Properties.Remove('commit')
    $nocFile = Join-Path $work "start-vars-$nocId.xml"
    Export-Clixml -Path $nocFile -InputObject ([ordered]@{ RunId = $nocId; JobB64 = (& $b64 ($nocJob | ConvertTo-Json -Depth 4)); RunnerB64 = (& $b64 (Get-RunnerText $m)); Interactive = 0 })
    [void](Wait-Remote (Start-Ps $agentStart "`"$nocFile`"" $repo @{ MQ_TEST_REPO = $repo }) 90)
    [void](Wait-Until { Test-Path "$nocRd\exit" } 60)
    Check "job.json without commit: the run ends as infrastructure and runs nothing (exit $((Read-File "$nocRd\exit")), $((Read-File "$nocRd\infra")))" ((Read-File "$nocRd\exit") -eq '3' -and (Read-File "$nocRd\infra") -match 'incomplete \(no commit\)' -and (Read-File "$nocRd\log") -notmatch 'SHOULD-NOT-RUN')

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
    $hz = 700 + (Get-Random -Maximum 200)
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
    Check "claim owner (Q2T 3): the killed start's claim holds the call's pid and start ($((Read-File "$tornRd\claim")))" ((Read-File "$tornRd\claim") -match '^\d+ \d+$' -and -not (Alive ([int]((Read-File "$tornRd\claim") -split ' ')[0])))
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

    # 10g. (Q5T L1) a stop that is not by hand (no `Why`) reaches a runner that is still busy after its command (Stop-Leftovers, Remove-RunRefs: the hook holds it 40 s after its result): the agent waits
    # 12 s, ends it by pid and closes the run with the runner's own result, not a fixed 3: a command that hit its limit stays 124 'time limit 4 s' (never run again), one that exited 0 stays 0.
    foreach ($case in @(
            @{ Name = 'a command that hit its limit'; Args = @('-Limit', '4', '-IdleLimit', '0', '-NoProgress', '0', '--', 'ping', '-n', '60', $marker, '127.0.0.1'); Code = '124'; Infra = 'time limit 4 s' }
            @{ Name = 'a command that exited 0'; Args = @('-IdleLimit', '0', '-NoProgress', '0', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"'); Code = '0'; Infra = '' })) {
        $watch = New-RunDirWatcher
        $poller = Start-Remote $case.Args $repo @{ MQ_REMOTE_TEST_HOLD_AFTER_RESULT_MS = 40000 }
        Check "runner busy after its result (Q5T L1, $($case.Name)): the run starts" (Wait-Until { & $watch } 60)
        $hgRd = (& $watch).FullName
        try { $poller.P.Kill() } catch { }
        Check "runner busy after its result (Q5T L1, $($case.Name)): the runner wrote result '$($case.Code)' and no exit yet" (Wait-Until { (Read-File "$hgRd\result") -match "^$($case.Code)(\r?\n|$)" -and -not (Test-Path "$hgRd\exit") } 60)
        $hgOut = Invoke-Agent $m 'stop' @{ RunId = (Split-Path $hgRd -Leaf) } 60
        Check "runner busy after its result (Q5T L1, $($case.Name)): a stop that is not by hand ends the runner by pid and closes the run with its result: exit $($case.Code), not 3 (exit $(Read-File "$hgRd\exit"), infra: $(Read-File "$hgRd\infra"))" ($hgOut.Out -match 'RC-STOPPED' -and (Read-File "$hgRd\log") -match 'did not answer -Stop' -and (Read-File "$hgRd\exit") -eq $case.Code -and (Read-File "$hgRd\infra") -eq $case.Infra)
    }
    # 10h. (Q6T nice) a hand stop that lands after the command ended on its own (exit 0; the runner is held 25 s after it) is 130 on both OSes, not the command's 0
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ MQ_REMOTE_TEST_DELAY_AFTER_RUN_MS = 25000 }
    Check 'hand stop after a natural exit (Q6T): the run starts' (Wait-Until { & $watch } 60)
    $hnRd = (& $watch).FullName
    try { $poller.P.Kill() } catch { }
    Check 'hand stop after a natural exit (Q6T): the command ended on its own and the runner is held (no exit yet)' (Wait-Until { (Read-File "$hnRd\log") -match 'command took' -and -not (Test-Path "$hnRd\exit") } 60)
    [void](Invoke-Agent $m 'stop' @{ RunId = (Split-Path $hnRd -Leaf); Why = 'hand' } 60)
    Check 'hand stop after a natural exit (Q6T): the run ends' (Wait-Until { Test-Path "$hnRd\exit" } 60)
    Check "hand stop after a natural exit (Q6T): 130 'stopped by hand', not the command's 0 (exit $(Read-File "$hnRd\exit"), infra: $(Read-File "$hnRd\infra"))" ((Read-File "$hnRd\exit") -eq '130' -and (Read-File "$hnRd\infra") -match 'stopped by hand')

    # 10i. (Q7t N4) a hand stop that lands after the result was written (the runner is held 6 s after it, as Stop-Leftovers and Remove-RunRefs can hold it) is 130, as on macOS, not the command's 0: the runner
    # checks for a hand stop again before its exit and rewrites `result`. (6 s: shorter than the agent's 12 s wait for the exit file, so the runner is not ended by pid.)
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ MQ_REMOTE_TEST_HOLD_AFTER_RESULT_MS = 6000 }
    Check 'hand stop after the result (Q7t N4): the run starts' (Wait-Until { & $watch } 60)
    $hrRd = (& $watch).FullName
    try { $poller.P.Kill() } catch { }
    Check 'hand stop after the result (Q7t N4): the runner wrote result 0 and no exit yet' (Wait-Until { (Read-File "$hrRd\result") -match '^0(\r?\n|$)' -and -not (Test-Path "$hrRd\exit") } 60)
    [void](Invoke-Agent $m 'stop' @{ RunId = (Split-Path $hrRd -Leaf); Why = 'hand' } 60)
    Check 'hand stop after the result (Q7t N4): the run ends' (Wait-Until { Test-Path "$hrRd\exit" } 60)
    Check "hand stop after the result (Q7t N4): exit 130 'stopped by hand', result rewritten, the runner was not ended by pid (exit $(Read-File "$hrRd\exit"), result: $((Read-File "$hrRd\result") -replace '\s+', ' '), infra: $(Read-File "$hrRd\infra"))" ((Read-File "$hrRd\exit") -eq '130' -and (Read-File "$hrRd\result") -match '^130(\r?\n|$)' -and (Read-File "$hrRd\infra") -match 'stopped by hand' -and (Read-File "$hrRd\log") -notmatch 'did not answer -Stop')

    # 10j. (Q13t 1) a stop whose second reading of the runner's state is `unknown` (the process list did not answer under load): the runner may live, so nothing is closed, killed or freed. The runner is busy
    # after its result (held 40 s), the agent waits its 12 s, reads again (the hook: the second reading and every later one is unknown) and answers RC-FAIL: no `exit`, the locks stand, the runner lives.
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ MQ_REMOTE_TEST_HOLD_AFTER_RESULT_MS = 40000 }
    Check 'stop, state unknown after the wait (Q13t 1): the run starts' (Wait-Until { & $watch } 60)
    $ukRd = (& $watch).FullName; $ukId = Split-Path $ukRd -Leaf
    try { $poller.P.Kill() } catch { }
    Check 'stop, state unknown after the wait (Q13t 1): the runner wrote result 0 and no exit yet' (Wait-Until { (Read-File "$ukRd\result") -match '^0(\r?\n|$)' -and -not (Test-Path "$ukRd\exit") } 60)
    $ukPid = [int]((Read-File "$ukRd\pid") -split '\s+')[0]
    $ukHeldAll = @(); try { $ukHeldAll = [IO.File]::ReadAllLines("$ukRd\held") } catch { }
    $ukHeld = @($ukHeldAll | Where-Object { $_ })
    $ukOut = Invoke-Agent $m 'stop' @{ RunId = $ukId; TestStateUnknownFrom = 2 } 60
    $ukLocksLeft = @($ukHeld | Where-Object { Test-Path $_ })
    Check "stop, state unknown after the wait (Q13t 1): RC-FAIL and exit 3, no exit file, none of the $($ukHeld.Count) locks the run holds was freed ($($ukLocksLeft.Count) left), the runner (pid $ukPid) still lives, the run's refs stand (answer: $($ukOut.Out.Trim()))" ($ukOut.Code -eq 3 -and $ukOut.Out -match '(?m)^RC-FAIL ' -and $ukOut.Out -notmatch 'RC-STOPPED' -and -not (Test-Path "$ukRd\exit") -and $ukHeld.Count -gt 0 -and $ukLocksLeft.Count -eq $ukHeld.Count -and (Get-Process -Id $ukPid -ErrorAction SilentlyContinue) -and (Read-File "$ukRd\log") -notmatch 'did not answer -Stop')
    # the same run, stopped again with a readable process list, is ended and closed as before
    $ukOut2 = Invoke-Agent $m 'stop' @{ RunId = $ukId } 60
    Check "stop, state unknown after the wait (Q13t 1): a second stop that can read the state ends the runner by pid and closes the run (exit $(Read-File "$ukRd\exit"))" ($ukOut2.Out -match 'RC-STOPPED' -and (Wait-Until { Test-Path "$ukRd\exit" } 30) -and -not (Get-Process -Id $ukPid -ErrorAction SilentlyContinue))

    # A runner that dies on its own during the -Stop wait (Q14t 2): nothing was killed, so the log and the answer say the runner was gone, not that it was ended by pid.
    # The fake runner (a script whose command line names the run folder) lives about 6 s: live at the first reading, gone at the second one, 12 s later.
    $fdId = '20261215-130060-ff20'; $fdRd = "$root\run\$fdId"
    New-Item -ItemType Directory -Force $fdRd | Out-Null
    $fdScript = Join-Path $work 'fake-runner-dies.ps1'; Set-Content $fdScript 'param([string]$RunDir); Start-Sleep -Seconds 6'
    $fdPid = Start-CimProcess "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$fdScript`" -RunDir `"$fdRd`""
    [IO.File]::WriteAllText("$fdRd\pid", "$fdPid $(Get-StartTicks $fdPid)")
    $fdOut = Invoke-Agent $m 'stop' @{ RunId = $fdId } 60
    Check "stop, the runner dies during the wait (Q14t 2): RC-STOPPED, the log says it was gone and nothing was killed, not 'ended by pid'; the run is closed as infrastructure, exit 3 (answer: $($fdOut.Out.Trim()); log: $((Read-File "$fdRd\log") -replace '\s+', ' '); exit $(Read-File "$fdRd\exit"))" ($fdOut.Out -match "RC-STOPPED $fdPid not a live runner" -and (Read-File "$fdRd\log") -match 'found no live runner' -and (Read-File "$fdRd\log") -notmatch 'ended by pid' -and (Read-File "$fdRd\exit") -eq '3' -and -not (Alive $fdPid))

    # `start` and the runner's text (Q14t 1): the hash alone starts nothing the worker has no copy of (RC-NEED-RUNNER, no run folder); a text that is not the hash's is refused; a bad hash is refused;
    # the text (gzip) with its hash is cached under bin\runner-<sha>.ps1, and then the hash alone is enough
    $rnId = '20261215-130061-ff21'; $rnRd = "$root\run\$rnId"
    $rnp = Get-RunnerPayload $m
    $rnJob = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{}'))
    $rnBad = Invoke-Agent $m 'start' ([ordered]@{ RunId = $rnId; JobB64 = $rnJob; Interactive = 0; RunnerSha = 'xyz' }) 60
    # (a hash of a text nobody sent: the real runner's own is cached by the first run of this suite, a start with it would start a runner)
    $rnNeed = Invoke-Agent $m 'start' ([ordered]@{ RunId = $rnId; JobB64 = $rnJob; Interactive = 0; RunnerSha = ('1' * 64) }) 60
    $rnWrong = Invoke-Agent $m 'start' ([ordered]@{ RunId = $rnId; JobB64 = $rnJob; Interactive = 0; RunnerSha = ('0' * 64); RunnerB64 = $rnp.B64 }) 60
    Check "start (Q14t 1): a bad hash is refused ($($rnBad.Out.Trim())), a hash the worker has no copy of is RC-NEED-RUNNER with exit 0 ($($rnNeed.Out.Trim())), a text that is not the hash's is refused ($($rnWrong.Out.Trim())); none left a run folder or a cached text" (
        $rnBad.Code -eq 3 -and $rnBad.Out -match 'RC-FAIL bad runner hash' -and $rnNeed.Code -eq 0 -and $rnNeed.Out -match '(?m)^RC-NEED-RUNNER\s*$' -and $rnWrong.Code -eq 3 -and $rnWrong.Out -match 'does not match its hash' -and
        -not (Test-Path $rnRd) -and -not (Test-Path "$root\bin\runner-$('0' * 64).ps1") -and -not (Test-Path "$root\bin\runner-$('1' * 64).ps1"))
    # The runner's cache on the worker (Q15t 1, 3, 4). A fake runner (a script that ends at once) with its own text and hash, so nothing real is started; each start's run folder goes when its fake ends.
    function New-FakeRunner([string]$tag) {
        $b = [Text.Encoding]::UTF8.GetBytes("param([string]`$RunDir)`n# fake runner $tag`nexit 0`n"); $h = [Security.Cryptography.SHA256]::Create()
        @{ B64 = [Convert]::ToBase64String($b); Sha = ([BitConverter]::ToString($h.ComputeHash($b)) -replace '-', '').ToLowerInvariant() }
    }
    function Get-FileSha([string]$p) { $h = [Security.Cryptography.SHA256]::Create(); ([BitConverter]::ToString($h.ComputeHash([IO.File]::ReadAllBytes($p))) -replace '-', '').ToLowerInvariant() }
    function Start-Fake($fk, [string]$id, [bool]$withText, [hashtable]$extra = @{}) {
        $v = [ordered]@{ RunId = $id; JobB64 = $rnJob; Interactive = 0; RunnerSha = $fk.Sha }
        if ($withText) { $v.RunnerB64 = $fk.B64 }
        foreach ($k in $extra.Keys) { $v[$k] = $extra[$k] }
        $o = Invoke-Agent $m 'start' $v 60
        if ($o.Out -match 'RC-STARTED (\d+)') { $sp = [int]$Matches[1]; [void](Wait-Until { -not (Alive $sp) } 30); Remove-Item -LiteralPath "$root\run\$id" -Recurse -Force -ErrorAction SilentlyContinue }
        $o
    }
    $fk1 = New-FakeRunner 'repair'; $fk1File = "$root\bin\runner-$($fk1.Sha).ps1"
    $fs1 = Start-Fake $fk1 '20261215-130070-ff30' $true
    $fkOk1 = (Test-Path $fk1File) -and (Get-FileSha $fk1File) -ceq $fk1.Sha
    [IO.File]::WriteAllText($fk1File, 'torn')
    $fs2 = Start-Fake $fk1 '20261215-130071-ff31' $false
    $fs3 = Start-Fake $fk1 '20261215-130072-ff32' $true
    $fkOk3 = (Get-FileSha $fk1File) -ceq $fk1.Sha
    $fs4 = Start-Fake $fk1 '20261215-130073-ff33' $false
    Check "cache (Q15t 1): a cached text that does not hash to its name is not used (hash only: RC-NEED-RUNNER), the start with the text replaces it, and the next start sends the hash only and is started ($($fs2.Out.Trim()) / $($fs3.Out.Trim()) / $($fs4.Out.Trim()))" (
        $fkOk1 -and $fs1.Out -match 'RC-STARTED' -and $fs2.Out -match '(?m)^RC-NEED-RUNNER\s*$' -and $fs3.Out -match 'RC-STARTED' -and $fkOk3 -and $fs4.Out -match 'RC-STARTED')
    # a hit marks the text as in use (Q15t 4): a file a day old is touched by a start with the hash only
    (Get-Item $fk1File).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-1)
    $fs5 = Start-Fake $fk1 '20261215-130074-ff34' $false
    $fk1Age = ([DateTime]::UtcNow - (Get-Item $fk1File).LastWriteTimeUtc).TotalMinutes
    Check "cache (Q15t 4): a start that finds the text cached sets its write time to now (age $([int]$fk1Age) min, was 1 day)" ($fs5.Out -match 'RC-STARTED' -and $fk1Age -lt 60)
    # temp files (Q15t 3): one older than 1 h goes when a text is cached, a younger one stays; a write that fails after the temp was made leaves none and does not stop the start
    $tmpOld = "$root\bin\runner-$('a' * 64).ps1.111.tmp"; $tmpNew = "$root\bin\runner-$('b' * 64).ps1.222.tmp"
    [IO.File]::WriteAllText($tmpOld, 'x'); [IO.File]::WriteAllText($tmpNew, 'x'); (Get-Item $tmpOld).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-2)
    $fk2 = New-FakeRunner 'prune'; $fk3 = New-FakeRunner 'writefail'
    $fs6 = Start-Fake $fk2 '20261215-130075-ff35' $true
    $pruneOk = -not (Test-Path $tmpOld) -and (Test-Path $tmpNew)
    Remove-Item -LiteralPath $tmpNew -Force -ErrorAction SilentlyContinue
    $fs7 = Start-Fake $fk3 '20261215-130076-ff36' $true @{ TestCacheWriteFail = 1 }
    Check "cache (Q15t 3): the prune removes a runner temp over 1 h old and keeps a younger one ($pruneOk); a failed cache write leaves no temp and no cache file, and the start goes on ($($fs7.Out.Trim()))" (
        $fs6.Out -match 'RC-STARTED' -and $pruneOk -and $fs7.Out -match 'RC-STARTED' -and @(Get-ChildItem "$root\bin" -Filter 'runner-*.tmp' -ErrorAction SilentlyContinue).Count -eq 0 -and -not (Test-Path "$root\bin\runner-$($fk3.Sha).ps1"))
    foreach ($fk in $fk1, $fk2) { Remove-Item -LiteralPath "$root\bin\runner-$($fk.Sha).ps1" -Force -ErrorAction SilentlyContinue }

    # -Stop (Q15t 5): the runner (a fake that lives about 6 s) writes `exit` after the wait ended and before the second reading (the hook writes it there): its code stands and nothing says it died without one
    $f5Id = '20261215-130077-ff37'; $f5Rd = "$root\run\$f5Id"
    New-Item -ItemType Directory -Force $f5Rd | Out-Null
    $f5Pid = Start-CimProcess "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$fdScript`" -RunDir `"$f5Rd`""
    [IO.File]::WriteAllText("$f5Rd\pid", "$f5Pid $(Get-StartTicks $f5Pid)")
    $f5Out = Invoke-Agent $m 'stop' @{ RunId = $f5Id; TestExitBeforeRecheck = '0' } 60
    Check "stop (Q15t 5): an exit written between the wait and the second reading stays (exit $(Read-File "$f5Rd\exit")), the answer is a plain RC-STOPPED, and the log does not say the runner died without one (answer: $($f5Out.Out.Trim()); log: $((Read-File "$f5Rd\log") -replace '\s+', ' '))" (
        $f5Out.Out -match "RC-STOPPED $f5Pid\s*$" -and (Read-File "$f5Rd\exit") -eq '0' -and (Read-File "$f5Rd\log") -notmatch 'found no live runner|ended by pid' -and -not (Alive $f5Pid))
    $dr = @{}
    $drIds = [ordered]@{ rl = '20261215-130040-ff01'; rh = '20261215-130041-ff02'; rn = '20261215-130042-ff03'; rt = '20261215-130043-ff04'; pr = '20261215-130044-ff05'; ph = '20261215-130045-ff06' }
    foreach ($n in $drIds.Keys) { $dr[$n] = New-DeadRun $zr $drIds[$n] }
    [IO.File]::WriteAllText("$($dr.rl)\result", "0`n"); [IO.File]::WriteAllText("$($dr.rl)\limit", 'time limit 4 s')
    [IO.File]::WriteAllText("$($dr.rh)\result", "0`n")
    [IO.File]::WriteAllText("$($dr.rt)\result", 'tor'); [IO.File]::WriteAllText("$($dr.rt)\limit", 'time limit 4 s')
    foreach ($n in 'pr', 'ph') { [IO.File]::WriteAllText("$($dr[$n])\heartbeat", '1'); [IO.File]::SetLastWriteTimeUtc("$($dr[$n])\heartbeat", $old2h) }
    [IO.File]::WriteAllText("$($dr.pr)\result", "7`nit said so"); [IO.File]::WriteAllText("$($dr.ph)\hung", 'no output for 9 s')
    foreach ($n in 'rl', 'rn', 'rt') { [void](Invoke-Agent $mz 'stop' @{ RunId = (Split-Path $dr[$n] -Leaf) } 60) }
    [void](Invoke-Agent $mz 'stop' @{ RunId = (Split-Path $dr.rh -Leaf); Why = 'hand' } 60)
    Check "closer (Q5T L1): a stop (not by hand) of a dead run with result 0 and a standing limit: exit 0, the result wins (not 3, not 124)" ((Read-File "$($dr.rl)\exit") -eq '0')
    Check "closer (Q5T L1): a hand stop of a dead run: 130, whatever its result says (infra: $(Read-File "$($dr.rh)\infra"))" ((Read-File "$($dr.rh)\exit") -eq '130' -and (Read-File "$($dr.rh)\infra") -match 'stopped by hand' -and (Read-File "$($dr.rh)\stop") -eq 'hand')
    Check 'closer (Q5T L1): a stop of a dead run with no result and no limit: exit 3, as before' ((Read-File "$($dr.rn)\exit") -eq '3' -and (Read-File "$($dr.rn)\infra") -match 'the runner is gone')
    Check 'closer (Q5T L1): a torn result is ignored: the standing limit decides (124 with its text)' ((Read-File "$($dr.rt)\exit") -eq '124' -and (Read-File "$($dr.rt)\infra") -eq 'time limit 4 s')
    [void](Invoke-Agent $mz 'prepare' ([ordered]@{ Interactive = 0 }) 120)
    Check 'closer (Q5T L1): prepare closes a dead run by its result (7, its reason) and one with only a hung file by 124' ((Read-File "$($dr.pr)\exit") -eq '7' -and (Read-File "$($dr.pr)\infra") -eq 'it said so' -and (Read-File "$($dr.ph)\exit") -eq '124' -and (Read-File "$($dr.ph)\infra") -eq 'no output for 9 s')

    # Q13t 3/4 through the agent: a plain stop over a `stop` that says hand leaves hand (the run ends 130, not 3); a closer whose `exit` was beaten by another's (hook) leaves the first code
    $ch = New-DeadRun $zr '20261217-090001-ee01'; [IO.File]::WriteAllText("$ch\stop", 'hand')
    [void](Invoke-Agent $mz 'stop' @{ RunId = '20261217-090001-ee01' } 60)
    Check "stop file (Q13t 4): a plain stop of a run whose stop file says hand leaves hand and the run ends 130, stopped by hand (stop: $(Read-File "$ch\stop"), exit $(Read-File "$ch\exit"))" ((Read-File "$ch\stop") -eq 'hand' -and (Read-File "$ch\exit") -eq '130' -and (Read-File "$ch\infra") -match 'stopped by hand')
    $cf = New-DeadRun $zr '20261217-090002-ee02'
    [void](Invoke-Agent $mz 'stop' @{ RunId = '20261217-090002-ee02'; TestExitFirst = '0' } 60)
    Check "exit file (Q13t 3): a closer whose rename meets another closer's exit 0 leaves it (exit $(Read-File "$cf\exit"), not 3) and no temp" ((Read-File "$cf\exit") -eq '0' -and @(Get-ChildItem $cf -Filter 'exit.*.tmp').Count -eq 0)

    # 12. a lock folder with no pid file dated in the future (the clock stepped back) is old: the grace of 10 s does not grow with the step, prune takes it over and deletes the stale folder
    New-Item -ItemType Directory -Force "$zr\wt\lg-stale", "$zr\lock\lg-stale" | Out-Null
    [IO.File]::WriteAllText("$zr\wt\lg-stale\.mq-owner", "repo=$repoId`npath=c:\no\such\lgstale`nclone=$cloneDir`nname=lg-stale`n")
    (Get-Item "$zr\lock\lg-stale").CreationTimeUtc = [DateTime]::UtcNow.AddHours(3)
    $lg = (Invoke-Agent $mz 'prune' (Get-PruneVars 1) 120).Out
    Check 'clock step back (Q7T 12): a pid-less lock folder dated 3 h ahead does not hold the stale worktree: it is deleted' ((Get-WtLine $lg 'lg-stale') -match '\|stale\|1$' -and -not (Test-Path "$zr\wt\lg-stale"))

    # Q7t N2: a run that holds a lease whose worktree folder is not made yet keeps its negotiation ref (refs/mq-base/<key>); without the lease the ref goes
    $leasedKey = 'leased-wt-q7t'; $leasedRef = "refs/mq-base/$(Get-SubKey $leasedKey)"
    & { $ErrorActionPreference = 'Continue'; git --git-dir $zg update-ref $leasedRef $seedZ *> $null }
    $n2v = Get-PruneVars 1; $n2v['Leased'] = $leasedKey
    $n2a = (Invoke-Agent $mz 'prune' $n2v 120).Out
    Check "prune bases (Q7t N2): Leased names a worktree with no folder: its base stays (BASES|0|deleted)" ($n2a -match '(?m)^BASES\|0\|deleted' -and [bool](& git --git-dir $zg rev-parse -q --verify $leasedRef 2>$null))
    $n2b = (Invoke-Agent $mz 'prune' (Get-PruneVars 1) 120).Out
    Check "prune bases (Q7t N2): without the lease the base goes (BASES|1|deleted)" ($n2b -match '(?m)^BASES\|1\|deleted' -and -not (& git --git-dir $zg rev-parse -q --verify $leasedRef 2>$null))
} finally {
    foreach ($p in $started) { try { if (-not $p.HasExited) { $p.Kill() } } catch { } }     # only Process objects this test started
    foreach ($c in $cimStarted) { try { if ((Get-Process -Id $c.Id -ErrorAction SilentlyContinue) -and (Get-StartTicks $c.Id) -eq $c.Created) { Stop-Process -Id $c.Id -Force } } catch { } }
    # Detached runners (their command line is exactly what agent.ps1 builds, with this test's own root) and the marked pings the flood
    # command started, both created after the test began. Never matched by a substring anywhere in a command line: that would hit
    # whatever shell runs this test.
    $sizes = ' -l (' + (($mk..($mk + 10)) -join '|') + ') 127\.0\.0\.1'
    $runnerLine = '^powershell\.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + [regex]::Escape("$root\run\") + '[0-9a-f-]+' + [regex]::Escape('\bin\runner.ps1') + '" -RunDir "'
    foreach ($c in @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='ping.exe'" -ErrorAction SilentlyContinue)) {
        if ($c.CreationDate -lt $testStart) { continue }
        if (($c.Name -eq 'powershell.exe' -and $c.CommandLine -match $runnerLine) -or ($c.Name -eq 'ping.exe' -and $c.CommandLine -match $sizes)) { Stop-Process -Id $c.ProcessId -Force -ErrorAction SilentlyContinue }
    }
    [void](Wait-Until { -not (@(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match $runnerLine }).Count) } 20)
    if ((Test-Path "$root\.mq-test") -and (Split-Path $root -Parent) -eq $base) { Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue }
}
Complete-Tests
