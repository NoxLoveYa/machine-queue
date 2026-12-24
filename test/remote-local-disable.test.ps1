# `mq machine disable --now` against a real run of a job and a direct run beside it.
#   powershell -NoProfile -File test\remote-local-disable.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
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
    # (more threads than the machine and no full-CPU gate: the queue reads the real CPU, which the suites beside this one keep full)
    Write-TestFile $sranking "@{ Free = @{ MinFreeGb = 1; MinFreeMemGb = 0.2; KeepFreeGb = @{ windows = 0.2; macos = 0.2 }; CpuIdle = 101; ProbeSeconds = 30 }; Jobs = @{ Default = @{ MemGb = 0.2; Share = 0.05 }; ThreadOvercommit = 3; Learn = @{ CpuFullPct = 0 } }; Needs = @{ stoptest = @{ MemGb = 0.2; Share = 0.05 } }; DefaultClass = 'stoptest'; Classes = @{ stoptest = @{ local = @{ Run = 300; Sync = 3; Cold = 120 } } } }"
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

} finally { Remove-Fixture }
Complete-Tests
