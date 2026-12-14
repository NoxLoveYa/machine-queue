# The controller side of the fault-injection suite: fake machines and real `mq job -Fake` processes, plus in-process runs of Invoke-JobQueue with a fake
# clock. Items 1, 4, 7 (queue), 8 (queue), 9 and 10 of docs/fault-injection.md. Dot-sourced by test/fault.test.ps1 after test/fault/fault-lib.ps1.

$script:Quick = @('powershell.exe', '-NoProfile', '-Command', 'exit 0')
$script:SweepNow = @{ MQ_JOURNAL_SWEEP_SECONDS = '0' }
function Get-GateCmd([string]$root, [string]$name) { @('powershell.exe', '-NoProfile', '-File', "$root\gate.ps1", "$root\go-$name", "$root\started-$name") }
function Open-Gate([string]$root, [string]$name) { Write-TestFile "$root\go-$name" 'go' }
function New-QueueRoot([string]$tag, [string]$maxJobs = '1', [string]$ranking = '', [hashtable]$extraWorkers = @{}) {
    $root = Join-Path (New-TestRoot) $tag
    $w = @{ builder = "Os = 'windows'; Root = 'C:\mq'; MaxJobs = $maxJobs" }
    foreach ($k in $extraWorkers.Keys) { $w[$k] = $extraWorkers[$k] }
    New-FaultRoot $root $w $ranking
    New-GateScript "$root\gate.ps1"
    $root
}
function Get-LeaseCount([string]$root, [string]$machine = 'builder') { @(Get-HeldLeases "$root\state" $machine).Count }

# ---- 1. a killed dispatcher (the `mq job` process and what it started) ----
function Test-KilledDispatcher {
    # a. killed while it waits behind another job: its ticket goes with its process, the next job is placed, and its journal entry ends as stopped
    $root = New-QueueRoot 'f01a'
    $a = Start-FaultJob $root 'A' (Get-GateCmd $root 'A') 'test' @() $script:SweepNow
    Check 'F01a' 'the first job runs on builder (it holds the only slot)' (Wait-Until { (Get-RunsLog $root) -contains 'A|builder|start' } 90)
    $b = Start-FaultJob $root 'B' (Get-GateCmd $root 'B') 'test' @() $script:SweepNow
    $c = Start-FaultJob $root 'C' $script:Quick 'test' @() $script:SweepNow
    Check 'F01a' 'jobs B and C wait in the queue (a ticket each)' (Wait-Until { (Get-TicketOfPid $root $b.P.Id) -and (Get-TicketOfPid $root $c.P.Id) } 60)
    $bTicket = (Get-TicketOfPid $root $b.P.Id).Id
    Stop-Tree $b
    $d = Start-FaultJob $root 'D' $script:Quick 'test' @() $script:SweepNow
    Open-Gate $root 'A'
    $ra = Wait-Proc $a 90; $rc = Wait-Proc $c 90; $rd = Wait-Proc $d 90
    Check 'F01a' "the jobs after the killed one are placed and exit 0 within the bound (A $($ra.Code), C $($rc.Code), D $($rd.Code))" ($ra.Code -eq 0 -and $rc.Code -eq 0 -and $rd.Code -eq 0)
    Check 'F01a' 'the killed job never ran' (@((Get-RunsLog $root) | Where-Object { $_ -like 'B|*' }).Count -eq 0)
    Check 'F01a' 'its ticket is swept (no ticket file left), and no lease is held' (-not (Test-Path "$root\state\queue\$bTicket.json") -and (Get-TicketFiles $root).Count -eq 0 -and (Get-LeaseCount $root) -eq 0)
    $jb = Get-JournalOfWorktree $root 'w-B'
    Check 'F01a' "its journal entry is closed by the next dispatcher's sweep as stopped (state '$($jb.state)')" ($jb -and $jb.state -eq 'stopped')
    Stop-Tree $a

    # b. killed while its command runs: the lease goes with the process, the next job takes the slot
    $root = New-QueueRoot 'f01b'
    $a = Start-FaultJob $root 'A' (Get-GateCmd $root 'A') 'test' @() $script:SweepNow
    Check 'F01b' 'the first job runs' (Wait-Until { (Get-RunsLog $root) -contains 'A|builder|start' -and (Test-Path "$root\started-A") } 90)
    $gatePid = [int](Get-Content "$root\started-A" -Raw)
    Check 'F01b' 'it holds the lease (one held lease of its pid)' ((Get-LeaseCount $root) -eq 1 -and @(Get-HeldLeases "$root\state" 'builder')[0].pid -eq $a.P.Id)
    $b = Start-FaultJob $root 'B' $script:Quick 'test' @() $script:SweepNow
    Check 'F01b' 'the next job waits for the slot' (Wait-Until { Get-TicketOfPid $root $b.P.Id } 60)
    Stop-Tree $a
    $rb = Wait-Proc $b 60
    Check 'F01b' "the next job is placed within the bound and exits 0 (exit $($rb.Code))" ($rb.Code -eq 0)
    Check 'F01b' 'the killed job left no lease, no ticket and no process of its command' ((Get-LeaseCount $root) -eq 0 -and (Get-TicketFiles $root).Count -eq 0 -and -not (Test-Alive $gatePid))
    $c = Start-FaultJob $root 'C' $script:Quick 'test' @() $script:SweepNow
    [void](Wait-Proc $c 60)
    $ja = Get-JournalOfWorktree $root 'w-A'
    Check 'F01b' "the killed job's journal entry is closed as stopped by the next dispatcher (state '$($ja.state)')" ($ja -and $ja.state -eq 'stopped')
}

# ---- 4. a killed monitor ----
function Test-MonitorIndependence {
    # The queue never opens a connection and names no monitor: nothing it does can wait on one. (A dead monitor is then no event for it; the runs of items 1 and 7 ran with
    # none of it.) Comment lines are skipped.
    $files = @(Get-ChildItem (Join-Path $script:Repo 'lib'), (Join-Path $script:Repo 'bin'), (Join-Path $script:Repo 'remote') -File -Include *.ps1, *.sh, *.js, *.cmd -Recurse)
    $hits = @()
    foreach ($f in $files) {
        $n = 0
        foreach ($l in [IO.File]::ReadAllLines($f.FullName)) {
            $n++
            if ($l -match '^\s*(#|//)') { continue }
            if ($l -match '8787|machine-monitor|Invoke-WebRequest|Invoke-RestMethod|Net\.Http|WebClient|TcpClient|require\(.https?.\)|\bcurl\b') { $hits += "$($f.Name):$n" }
        }
    }
    Check 'F04' "the queue, the remote layer and the runners hold no monitor port, HTTP client or socket ($($hits -join ', '))" ($hits.Count -eq 0)
}

# ---- 7. a full disk (a folder that refuses new files) ----
function Test-FullDiskQueue {
    # a. the ticket cannot be written: the job fails with a reason (not a hang, no half file), and the next job runs
    $root = New-QueueRoot 'f07a'
    New-Item -ItemType Directory -Force "$root\state\queue", "$root\state\lease" | Out-Null
    Set-ReadOnlyDir "$root\state\queue"
    try {
        $j = Start-FaultJob $root 'T1' $script:Quick 'test' @() $script:SweepNow
        $r = Wait-Proc $j 60
        if (-not $r.Done) { Stop-Tree $j }
        Check 'F07a' "a job that cannot write its ticket ends within 60 s with an error, not a hang (exit $($r.Code))" ($r.Done -and $r.Code -ne 0)
        Check 'F07a' "the failure names the cause ($(($r.Out -split "`n" | Where-Object { $_ -match 'denied|space|write|access' } | Select-Object -First 1)))" ($r.Out -match 'denied|space|write|access|cannot')
        Check 'F07a' 'no half-written ticket or temp file is left' (@(Get-ChildItem "$root\state\queue" -Force -ErrorAction SilentlyContinue).Count -eq 0)
    } finally { Restore-Writable "$root\state\queue" }
    $j = Start-FaultJob $root 'T2' $script:Quick 'test' @() $script:SweepNow
    $r = Wait-Proc $j 60
    Check 'F07a' "the next job runs once the folder is writable again (exit $($r.Code))" ($r.Code -eq 0)

    # b. the lease cannot be written: a clear failure within the bound (a job that waits for ever on a lease it can never take is a stall)
    $root = New-QueueRoot 'f07b'
    New-Item -ItemType Directory -Force "$root\state\queue", "$root\state\lease" | Out-Null
    Set-ReadOnlyDir "$root\state\lease"
    try {
        $j = Start-FaultJob $root 'L1' $script:Quick 'test' @() $script:SweepNow
        $r = Wait-Proc $j 40
        $stalled = -not $r.Done
        if ($stalled) { Stop-Tree $j }
        Check 'F07b' "a job that cannot take a lease ends within 40 s with a failure ($(if ($stalled) { 'it was still waiting' } else { "exit $($r.Code)" }))" (-not $stalled -and $r.Code -ne 0)
        Check 'F07b-reason' 'the failure names the cause (a write that failed), not only "slot taken"' ($r.Done -and $r.Out -match 'denied|space|write|cannot')
    } finally { Restore-Writable "$root\state\lease" }
    Check 'F07b-clean' 'no ticket and no lease is left behind' (@(Get-Tickets "$root\state").Count -eq 0 -and (Get-LeaseCount $root) -eq 0)
    $j = Start-FaultJob $root 'L2' $script:Quick 'test' @() $script:SweepNow
    $r = Wait-Proc $j 60
    Check 'F07b-next' "the next job runs once the folder is writable again (exit $($r.Code))" ($r.Code -eq 0)

    # c. the journal cannot be written: the job runs and ends with the command's exit code, a warning says the journal is off, no half entry is left
    $root = New-QueueRoot 'f07c'
    New-Item -ItemType Directory -Force "$root\state\journal" | Out-Null
    Set-ReadOnlyDir "$root\state\journal"
    try {
        $j = Start-FaultJob $root 'J1' @('powershell.exe', '-NoProfile', '-Command', 'exit 5') 'test' @() $script:SweepNow
        $r = Wait-Proc $j 60
        Check 'F07c' "a journal that cannot be written never fails the job: the command's exit code 5 comes back (exit $($r.Code))" ($r.Code -eq 5)
        Check 'F07c' 'a line says the journal could not be written' ($r.Out -match 'journal')
        Check 'F07c' 'no half-written or temp journal file is left' (@(Get-ChildItem "$root\state\journal" -Force -ErrorAction SilentlyContinue).Count -eq 0)
    } finally { Restore-Writable "$root\state\journal" }
    $j = Start-FaultJob $root 'J2' $script:Quick 'test' @() $script:SweepNow
    $r = Wait-Proc $j 60
    Check 'F07c' "the next job runs, and its journal entry is written again (exit $($r.Code))" ($r.Code -eq 0 -and (Get-JournalOfWorktree $root 'w-J2'))
}

# ---- 8. corrupt or half-written files ----
$script:Corruptions = [ordered]@{ truncated = '{"Id":"2026121400000000'; invalid = 'this is not json {{{ ]]'; empty = '' }
function Test-CorruptFilesQueue {
    # ticket files in the queue folder: three bad ones sit there, a job still runs; the bad ones are set aside or reported
    $root = New-QueueRoot 'f08t'
    New-Item -ItemType Directory -Force "$root\state\queue" | Out-Null
    $n = 0; foreach ($k in $script:Corruptions.Keys) { $n++; Write-TestFile "$root\state\queue\2026121400000000$n-1-bad.json" $script:Corruptions[$k] }
    $j = Start-FaultJob $root 'T1' $script:Quick 'test' @() $script:SweepNow
    $r = Wait-Proc $j 60
    Check 'F08-ticket' "a truncated, an invalid and an empty ticket file do not stop the queue: the job runs (exit $($r.Code))" ($r.Code -eq 0 -and (Get-RunsLog $root) -contains 'T1|builder|exit 0')
    $left = @(Get-ChildItem "$root\state\queue" -File -ErrorAction SilentlyContinue)
    $aside = @($left | Where-Object { $_.Name -notmatch '^2026121400000000\d-1-bad\.json$' })
    Check 'F08-ticket-reason' "the bad ticket files are removed, set aside (renamed) or named in the output ($($left.Count) left)" ($left.Count -eq 0 -or $aside.Count -gt 0 -or $r.Out -match 'ticket.*(corrupt|unreadable|invalid)|bad ticket')

    # lease files: a lease file that is truncated, invalid or empty and has no holder is a free slot
    $root = New-QueueRoot 'f08l'
    New-Item -ItemType Directory -Force "$root\state\lease" | Out-Null
    foreach ($k in $script:Corruptions.Keys) {
        Write-TestFile "$root\state\lease\builder-1.lease" $script:Corruptions[$k]
        $j = Start-FaultJob $root "L-$k" $script:Quick 'test' @() $script:SweepNow
        $r = Wait-Proc $j 60
        Check 'F08-lease' "a $k lease file with no holder is a free slot: the job takes it and exits 0 (exit $($r.Code))" ($r.Code -eq 0 -and (Get-RunsLog $root) -contains "L-$k|builder|exit 0")
    }
    $held = @(Get-HeldLeases "$root\state" 'builder')
    Check 'F08-lease' 'a corrupt lease file is never read as a held lease' ($held.Count -eq 0)

    # journal entries
    $root = New-QueueRoot 'f08j'
    $j = Start-FaultJob $root 'G' $script:Quick 'test' @() $script:SweepNow
    [void](Wait-Proc $j 60)
    $n = 0; foreach ($k in $script:Corruptions.Keys) { $n++; Write-TestFile "$root\state\journal\2026121400000000$n-1-bad.json" $script:Corruptions[$k] }
    $j = Start-FaultJob $root 'J1' $script:Quick 'test' @() $script:SweepNow
    $r = Wait-Proc $j 60
    Check 'F08-journal' "three bad journal entries do not stop a job (exit $($r.Code))" ($r.Code -eq 0)
    $h = Start-FaultJob $root 'H' @() '' @('-History') $script:SweepNow
    $hr = Wait-Proc $h 60
    Check 'F08-journal' "-History reads past them and still lists the good entries (exit $($hr.Code))" ($hr.Code -eq 0 -and $hr.Out -match 'test')
    $jl = Get-JournalOfWorktree $root 'w-J1'
    Check 'F08-journal' 'the new job has its own whole journal entry' ($jl -and $jl.state -eq 'done')
    $badLeft = @(Get-ChildItem "$root\state\journal" -File | Where-Object { $_.Name -like '*-bad.json' })
    $asideJ = @(Get-ChildItem "$root\state\journal" -File | Where-Object { $_.Name -notmatch '\.json$' -or $_.Name -match 'bad|corrupt' -and $_.Name -notlike '*-1-bad.json' })
    Check 'F08-journal-reason' "a bad journal entry is set aside or named in the output ($($badLeft.Count) left in place)" ($badLeft.Count -eq 0 -or $asideJ.Count -gt 0 -or $r.Out -match 'journal.*(corrupt|unreadable|invalid)|bad entry|skipp')

    # machine files: a bad file makes that machine absent with a reason; the other machine takes the job; a class that only it offered fails at once
    foreach ($k in $script:Corruptions.Keys) {
        $root = New-QueueRoot "f08m-$k" '1' (Get-FaultRanking "'test' = @{ builder = @{ Run = 60; Sync = 3; Cold = 120 }; mini = @{ Run = 30; Sync = 3; Cold = 120 } }; 'minionly' = @{ mini = @{ Run = 30; Sync = 3; Cold = 120 } }") @{ mini = "Os = 'macos'; Root = '~/mq'; MaxJobs = 1" }
        $text = switch ($k) { 'truncated' { "@{ Transport = 'fake'; Os = 'macos'; Root = '~/mq'; MaxJobs = " } 'invalid' { 'this is not a data file {{{' } default { '' } }
        Write-TestFile "$root\machines\mini.psd1" $text
        $j = Start-FaultJob $root "M-$k" $script:Quick 'test' @() $script:SweepNow
        $r = Wait-Proc $j 60
        Check 'F08-machine' "a $k machine file: the other machine takes the job (exit $($r.Code))" ($r.Code -eq 0 -and (Get-RunsLog $root) -contains "M-$k|builder|exit 0")
        $pj = Start-FaultJob $root "P-$k" $script:Quick 'test' @('-Plan') $script:SweepNow; $pr = Wait-Proc $pj 60
        Check 'F08-machine-reason' "a $k machine file: -Plan names the machine as absent and says why" ($pr.Out -match 'mini.*absent.*invalid')
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $j = Start-FaultJob $root "O-$k" $script:Quick 'minionly' @() $script:SweepNow
        $r = Wait-Proc $j 60
        Check 'F08-machine' "a $k machine file that is the only machine of a class: the job fails at once with exit 3 and a reason ($([int]$sw.Elapsed.TotalSeconds) s, exit $($r.Code))" ($r.Code -eq 3 -and $r.Out -match 'mini')
    }
}

# the in-process cases: the queue's libraries are loaded by test/fault.test.ps1
function New-FaultMachine([string]$name, [string]$os = 'windows', [hashtable]$extra = @{}) {
    $r = @{ Transport = 'ssh'; Alias = $name; Os = $os; Root = $(if ($os -eq 'windows') { 'C:\mq' } else { '~/mq' }); MaxJobs = 2; MemGb = 32; Threads = 32 }
    foreach ($k in $extra.Keys) { $r[$k] = $extra[$k] }
    New-MachineObject $name $r (Test-MachineConfig $name $r) $false
}
function Import-FaultRanking([string]$text) { $p = Join-Path (New-TestRoot) 'ranking.psd1'; Write-TestFile $p $text; Import-Ranking $p }
function Get-UpProbe([string]$busy = 'none') { $n = [DateTime]::UtcNow.Ticks; [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 32; CpuPct = 5; Busy = $busy; Ac = 'yes'; Runners = 0; Time = $n; DownSince = 0 } }
# Runs Invoke-JobQueue in this process. $probe, $attempt: scriptblocks; $extra: more keys of the context. Returns @{ Code; Lines; Secs; Dir; Threw }.
function Invoke-FaultLoop([string]$tag, [string]$class, $machines, $ranking, [scriptblock]$probe, [scriptblock]$attempt, [hashtable]$extra = @{}) {
    $qd = Join-Path (New-TestRoot) "q-$tag"
    $lines = New-Object Collections.ArrayList
    $turns = 0
    $say = { param($s) [void]$lines.Add($s); $script:LoopTurns++; if ($script:LoopTurns -gt 3000) { throw 'queue did not end' } }
    $script:LoopTurns = 0
    $ctx = @{ Dir = $qd; Worktree = "w-$tag"; Class = $class; Command = @('x'); Machines = $machines; Ranking = $ranking; Toolchain = 'R'; Now = { Get-Date }
        Probe = $probe; Attempt = $attempt; Say = $say; PollMs = 20; Group = ''; Only = ''; IdleMs = 0; RetryPauseMs = 0; Pinned = @() }
    foreach ($k in $extra.Keys) { $ctx[$k] = $extra[$k] }
    $sw = [Diagnostics.Stopwatch]::StartNew(); $code = -99; $threw = ''
    try { $res = @(Invoke-JobQueue $ctx); $code = [int]$res[-1] } catch { $threw = $_.Exception.Message }
    @{ Code = $code; Lines = @($lines); Secs = $sw.Elapsed.TotalSeconds; Dir = $qd; Threw = $threw }
}

# ---- 8 (state): the probe cache file ----
function Test-CorruptProbeCache {
    $rk = Import-FaultRanking (Get-FaultRanking)
    $m = New-FaultMachine 'builder'
    foreach ($k in $script:Corruptions.Keys) {
        $dir = Join-Path (New-TestRoot) "pc-$k"; New-Item -ItemType Directory -Force $dir | Out-Null
        Write-TestFile "$dir\probe-builder.json" $script:Corruptions[$k]
        $calls = 0
        $p = Get-ProbeCached $dir $m $rk { param($mm) $script:ProbeCalls++; [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = '100'; Busy = 'none' } }
        $again = Read-JsonFile "$dir\probe-builder.json"
        Check 'F08-state' "a $k probe cache file counts as no cache: the machine is probed and the file is replaced by a whole one" ($p.Ok -eq $true -and $again -and $again.Ok -eq $true)
    }
}

# ---- 9. a clock jump (a fake clock for the queue; stamps written by another clock for the files) ----
function Test-ClockJump {
    $rk = Import-FaultRanking (Get-FaultRanking)
    $m = New-FaultMachine 'builder'
    $exr = Expand-RankingForMachines $rk @($m)
    $mDesk = New-DispatcherMachine $rk 'C:\work\app'
    $t0 = Get-Date
    # a. the busy flag's `until=` is read against the queue's clock: a jump forward ends it, a jump back keeps it, a jump forward again ends it
    $script:Skew = 0; $script:Attempts = 0
    $until = $t0.AddMinutes(60).ToString('s')
    $probe = { Get-UpProbe "drain until=$until" }
    $attempt = { param($mm) $script:Attempts++; @{ Code = 0; Abandoned = $false } }
    $now = { (Get-Date).AddSeconds($script:Skew) }
    $script:Phase = 0
    $say = $null
    $r = Invoke-FaultLoop 'clock-a' 'test' @($m, $mDesk) $exr $probe $attempt @{ Now = $now; Say = { param($s) $script:LoopTurns++
        if ($s -like 'job: queued*') { $script:Phase++; if ($script:Phase -eq 3) { $script:Skew = -86400 }; if ($script:Phase -eq 6) { $script:Skew = 7200 } }
        if ($script:LoopTurns -gt 3000) { throw 'queue did not end' } } }
    Check 'F09-expiry' "a flag that ends at +60 min stays while the clock jumps back a day and ends when it jumps forward 2 h: the job waits, then runs once (exit $($r.Code), attempts $script:Attempts, $([int]$r.Secs) s)" ($r.Code -eq 0 -and $script:Attempts -eq 1)
    # b. a jump forward of a year does not end the wait of a job whose machine is flagged busy until a date beyond the jump (a flag with no end fails the job at once: F10), and does not give the job up
    $script:Skew = 0; $script:Attempts = 0; $script:Phase = 0; $script:BusyText = "drain until=$($t0.AddYears(2).ToString('s'))"
    $probe2 = { Get-UpProbe $script:BusyText }
    $r = Invoke-FaultLoop 'clock-b' 'test' @($m, $mDesk) $exr $probe2 $attempt @{ Now = $now; Say = { param($s) $script:LoopTurns++
        if ($s -like 'job: queued*') { $script:Phase++; if ($script:Phase -eq 2) { $script:Skew = 365 * 86400 }; if ($script:Phase -eq 40) { $script:BusyText = 'none' } }
        if ($script:LoopTurns -gt 3000) { throw 'queue did not end' } } }
    Check 'F09-forward' "a jump forward of a year while the machine is flagged busy neither ends the wait nor runs the job early: it runs once after the flag is lifted (exit $($r.Code), attempts $script:Attempts, queued lines $($script:Phase))" ($r.Code -eq 0 -and $script:Attempts -eq 1 -and $script:Phase -ge 40)
    # c. a disable with an end: ends when the (fake) clock passes it, in both directions of the jump
    $dis = New-FaultMachine 'off' 'windows' @{ Enabled = $false; DisabledReason = 'moved'; DisabledUntil = $t0.AddHours(2).ToString('o') }
    $absent0 = Get-MachineAbsence $dis ([datetime]$t0)
    $absentLater = Get-MachineAbsence $dis ([datetime]$t0.AddHours(3))
    $absentBack = Get-MachineAbsence $dis ([datetime]$t0.AddDays(-1))
    Check 'F09-disable' 'a disable until +2 h: absent now, enabled after the clock passes it, absent again when the clock goes back (no daemon: each round reads the clock)' ($absent0 -and -not $absentLater -and $absentBack)
    # d. closed lease records and the clock
    $dir = Join-Path (New-TestRoot) 'lease-clock'; Initialize-JobsDir $dir
    $closedFuture = [ordered]@{ pid = 4; start = 1; ticket = 'x'; worktree = 'w'; class = 'test'; command = 'x'; since = '2026-01-01T00:00:00'; slot = 1; memGb = 1; threads = 1; exclusive = $false; admitted = ([DateTime]::UtcNow.AddDays(1).Ticks - 100); closed = [DateTime]::UtcNow.AddDays(1).Ticks }
    Write-TestFile "$dir\lease\builder-1.lease" ($closedFuture | ConvertTo-Json -Compress)
    $lease = Open-Lease $dir 'builder' 1 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); ticket = 't'; worktree = 'w'; class = 'test'; command = 'x'; since = 'x'; slot = 0; memGb = 1; threads = 1; exclusive = $false; admitted = [DateTime]::UtcNow.Ticks })
    Check 'F09-lease' 'a slot whose closed record is stamped a day in the future (the clock stepped back) is still taken when it is the only one' ($null -ne $lease)
    if ($lease) { $lease.Stream.Dispose() }
    Write-TestFile "$dir\lease\builder-2.lease" ($closedFuture | ConvertTo-Json -Compress)
    Check 'F09-lease-closed' 'a closed lease stamped in the future does not count as a recently closed one (it would reserve room until the clock catches up)' (@(Get-ClosedLeases $dir 'builder' | Where-Object { [long]$_.closed -gt [DateTime]::UtcNow.Ticks }).Count -eq 0)
    # e. the probe cache against jumps of its own clock
    $pdir = Join-Path (New-TestRoot) 'probe-clock'; New-Item -ItemType Directory -Force $pdir | Out-Null
    $script:ProbeCalls = 0; $script:ClockNow = [DateTime]::UtcNow
    $clk = { $script:ClockNow }
    $pf = { param($mm) $script:ProbeCalls++; [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = '100'; Busy = 'none' } }
    [void](Get-ProbeCached $pdir $m $exr $pf $clk); [void](Get-ProbeCached $pdir $m $exr $pf $clk)
    $same = $script:ProbeCalls -eq 1
    $script:ClockNow = $script:ClockNow.AddHours(1); [void](Get-ProbeCached $pdir $m $exr $pf $clk); $fwd = $script:ProbeCalls -eq 2
    $script:ClockNow = $script:ClockNow.AddHours(-3); [void](Get-ProbeCached $pdir $m $exr $pf $clk); $back = $script:ProbeCalls -eq 3
    Check 'F09-probe' 'a probe answer is shared while fresh, probed again after a jump forward of an hour and after a jump back of two (a file from the future is not trusted)' ($same -and $fwd -and $back)
    $reach = Test-MachineReachable ([pscustomobject]@{ Ok = $false; Time = ([DateTime]::UtcNow.AddHours(5).Ticks); DownSince = ([DateTime]::UtcNow.AddHours(5).Ticks - 9000000000) }) ([DateTime]::UtcNow.Ticks) 180
    Check 'F09-probe' 'a failed probe stamped in the future counts as reachable (the job waits, the dispatcher does not take over by a wrong clock)' ($reach -eq $true)
}

# ---- 10. no machine can ever take the job ----
function Test-NeverPlaceable {
    $rk = Import-FaultRanking (Get-FaultRanking "'test' = @{ builder = @{ Run = 60; Sync = 3; Cold = 120 } }; 'other' = @{ ghost = @{ Run = 1; Sync = 1; Cold = 1 } }")
    $mDesk = New-DispatcherMachine $rk 'C:\work\app'
    $off = New-FaultMachine 'builder' 'windows' @{ Enabled = $false; DisabledReason = 'retired' }
    $bad = New-FaultMachine 'builder' 'beos'
    $cases = [ordered]@{
        'every machine disabled with no end' = @{ M = @($off, $mDesk); Class = 'test'; Why = 'disabled: retired' }
        'the only machine is invalid'        = @{ M = @($bad, $mDesk); Class = 'test'; Why = 'invalid' }
        'no machine of the class is configured' = @{ M = @((New-FaultMachine 'builder'), $mDesk); Class = 'other'; Why = 'not offered|no entry|not in' }
    }
    foreach ($k in $cases.Keys) {
        $c = $cases[$k]
        $exr = Expand-RankingForMachines $rk $c.M
        $script:Attempts = 0
        $r = Invoke-FaultLoop 'never' $c.Class $c.M $exr { Get-UpProbe } { param($mm) $script:Attempts++; @{ Code = 0 } }
        Check 'F10' "$k`: the job fails at once with exit 3 (exit $($r.Code), $([math]::Round($r.Secs, 1)) s)" ($r.Code -eq 3 -and $r.Secs -lt 10 -and $script:Attempts -eq 0)
        Check 'F10' "$k`: the line names the machine and the reason" (@($r.Lines | Where-Object { $_ -match 'no machine can ever take class' -and $_ -match $c.Why }).Count -ge 1)
        Check 'F10' "$k`: no ticket and no lease is left" (@(Get-Tickets $r.Dir).Count -eq 0 -and @(Get-HeldLeases $r.Dir 'builder').Count -eq 0)
    }
    # a busy flag with no `until=` has no end either (the clock-jump test F09-forward gives its flag an end): exit 3 at once with the reason, nothing ran
    $ex1 = Expand-RankingForMachines $rk @((New-FaultMachine 'builder'), $mDesk)
    $script:Attempts = 0
    $r = Invoke-FaultLoop 'noend' 'test' @((New-FaultMachine 'builder'), $mDesk) $ex1 { Get-UpProbe 'drain' } { param($mm) $script:Attempts++; @{ Code = 0 } }
    Check 'F10-busy' "a busy flag with no end: the job fails at once with exit 3 and the reason, nothing ran (exit $($r.Code), $([math]::Round($r.Secs, 1)) s)" ($r.Code -eq 3 -and $r.Secs -lt 10 -and $script:Attempts -eq 0 -and @($r.Lines | Where-Object { $_ -match 'no machine can ever take class' -and $_ -match 'busy flag' }).Count -ge 1)
    # the same through the CLI: exit 3 within a few seconds of a real process, the reason on its output
    $root = New-QueueRoot 'f10' '1' (Get-FaultRanking "'test' = @{ builder = @{ Run = 60; Sync = 3; Cold = 120 } }") 
    Write-TestFile "$root\machines\builder.psd1" "@{ Transport = 'fake'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 1; Enabled = `$false; DisabledReason = 'retired' }"
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $j = Start-FaultJob $root 'N1' $script:Quick 'test' @() $script:SweepNow
    $r = Wait-Proc $j 60
    Check 'F10-cli' "mq job with every machine disabled with no end: exit 3 with the reason, no wait ($([int]$sw.Elapsed.TotalSeconds) s, exit $($r.Code))" ($r.Code -eq 3 -and $r.Out -match 'retired' -and (Get-TicketFiles $root).Count -eq 0)
    $jn = Get-JournalOfWorktree $root 'w-N1'
    Check 'F10-cli' "its journal entry says infra with the reason (outcome '$($jn.outcome)')" ($jn -and $jn.outcome -eq 'infra')
}
