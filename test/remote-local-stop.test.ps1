# `mq remote` against this machine: -Stop, the busy flag, result files, no poller, the probe, lock and run-id rules.
#   powershell -NoProfile -File test\remote-local-stop.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    [void](Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"')))      # the worktree's folder, its owner marker and repo.git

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
} finally { Remove-Fixture }
Complete-Tests
