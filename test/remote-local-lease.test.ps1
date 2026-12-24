# The leases of direct `mq remote` runs, also of a start that fails (`mq machine disable --now`: test\remote-local-disable.test.ps1).
#   powershell -NoProfile -File test\remote-local-lease.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    $mqps = Join-Path $repo 'bin\mq.ps1'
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
    $script:run1 = ''
    $got = Wait-Until { $script:run1 = Get-RunOfLease; $script:run1 } 120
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
    # (this is about which lease the queue job's run has, not about load: the queue reads the real machine's CPU, which the suites beside this one keep full, and would not
    # place the job; so its ranking has more threads than the machine and no full-CPU gate)
    $lrankingQ = Join-Path $work 'lease-ranking-queue.psd1'; $lpcQ = Join-Path $work 'lease-project-queue.psd1'
    Write-TestFile $lrankingQ ([IO.File]::ReadAllText($lranking).Replace('Threads = 1 } };', 'Threads = 1 }; ThreadOvercommit = 3; Learn = @{ CpuFullPct = 0 } };'))
    Write-TestFile $lpcQ "@{ Name = 'leasetest'; Ranking = '$($lrankingQ.Replace("'", "''"))'; Dispatcher = @{ Name = 'desk' } }"
    $qv = $lv.Clone(); $qv.MQ_PROJECT_CONFIG = $lpcQ
    $qj = Start-Ps $mqps "job -Machine local -Class leasetest -Poll 300 -- ping.exe -n 300 -l $mk4 127.0.0.1" $repo $qv
    # (the run id the wait saw: a second reading can find the lease file in the middle of being replaced)
    $script:qrun = ''
    $qgot = Wait-Until { $script:qrun = Get-RunOfLease; $script:qrun } 120
    $qok = $qgot -and (Wait-Until { (Read-File "$root3\run\$qrun\state") -eq 'running' } 90)
    Check "direct lease: a queue job's run has the queue's lease only (one live lease, no direct field, run $qrun)" ($qok -and @(Get-LeaseFiles | Where-Object { -not $_.closed -and $_.run }).Count -eq 1 -and $null -eq @(Get-LeaseFiles | Where-Object { "$($_.run)" -eq $qrun })[0].direct)
    $v4 = Get-LeaseView 1
    Check 'direct lease: and the room has 0 orphans for it' ($v4.Held.Count -eq 1 -and $v4.Room.Orphans -eq 0)
    [void](Wait-Remote (Start-Remote @('-Stop', $qrun, '-Machine', 'local') $repo $lv) 120)
    $qres = Wait-Remote $qj 120
    if (-not $qok) { Write-Host "  the queue job printed:
$($qres.Out)" }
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

} finally { Remove-Fixture }
Complete-Tests
