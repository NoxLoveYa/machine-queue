# Tests of the paths of Invoke-JobQueue (lib/job-queue.ps1) that job.test.ps1's fake-machine runs do not reach: an attempt given back (Requeue), the calls the loop
# makes to the job journal (against fakes of the journal functions, which the journal library defines), a job that is stopped, a job that can never run, and the
# give-up knob. Fake machines, fake probes, no network, no waiting for a clock.
#   powershell -NoProfile -File test\job-loop.test.ps1
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
. (Join-Path $root 'lib\config.ps1')
. (Join-Path $root 'lib\machines.ps1')
. (Join-Path $root 'lib\job-lib.ps1')
. (Join-Path $root 'lib\job-queue.ps1')
$rankingFile = Join-Path $PSScriptRoot 'fixtures\ranking.psd1'
function Check([string]$what, $cond) { Assert-True ($cond -eq $true) $what }
function CheckTry([string]$what, [scriptblock]$body) { try { Check $what (& $body) } catch { Assert-True $false "$what (threw: $($_.Exception.Message))" } }

# ---- fakes of the journal library: each call is one line in $script:jlog. The real functions never throw (they warn and go on; New-JournalEntry returns $null when it cannot
# make the entry): $script:jFail names the one that fails here (new returns $null, the others throw; newthrow and attempt are the two the real library never lets throw: the loop must cope with a replaced or broken one all the same) to show the loop copes with both ----
$script:jlog = New-Object Collections.ArrayList
$script:jFail = ''
function Add-JLine([string]$s) { [void]$script:jlog.Add($s) }
function Test-JFail([string]$what) { if ($script:jFail -eq $what) { throw 'disk full' } }
function New-JournalEntry([hashtable]$f) { if ($script:jFail -eq 'new') { return $null }; Test-JFail 'newthrow'; Add-JLine "new class=$($f.Class) project=$($f.Project) worktree=$($f.Worktree) parent=$($f.Parent)"; [pscustomobject]@{ Id = $f.Id } }
function Set-JournalPlacement($e, $p) { Test-JFail 'placement'; Add-JLine "placement kind=$($p.kind) machine=$($p.machine)" }
function Set-JournalWait($e, $w) { Add-JLine "wait position=$($w.position)" }
function Add-JournalAttempt($e, [string]$machine, [string]$runId = '', [string]$log = '', [string[]]$link = @(), [int]$threads = 0) { Test-JFail 'attempt'; Add-JLine "attempt machine=$machine threads=$threads runId=$([bool]$runId) link=$($link.Count)" }
function Close-JournalAttempt($e, [string]$outcome, $exit = $null, [string]$reason = '', [long]$peakMb = 0) { Test-JFail 'close'; Add-JLine "close outcome=$outcome exit=$(if ($null -eq $exit) { 'null' } else { $exit }) reason=$reason peak=$peakMb" }
function Complete-JournalEntry($e, $exit, [string]$outcome, [string]$reason = '', [long]$peakMb = 0) { Test-JFail 'complete'; Add-JLine "complete exit=$(if ($null -eq $exit) { 'null' } else { $exit }) outcome=$outcome reason=$reason" }
function Get-JournalOutcome($code, [bool]$infra = $false, [string]$reason = '') { if ($infra) { 'infra' } elseif ($code -eq 0) { 'ok' } else { 'failed' } }
function Write-JournalWarning([string]$m) { Add-JLine "warning $m" }
function Format-JournalError($err) { "$($err.Exception.Message)" }
function New-RunId { 'run-20261214-120000-ab' }
function Get-RemoteLocalLogPath([string]$machine, [string]$runId) { "logs\$machine-$runId.log" }
function ConvertTo-EpochMs([long]$ticks) { [long]($ticks / 10000) }

# ---- machines, ranking, the loop runner ----
$mach = { param($name, $os, $extra = @{}) $r = @{ Transport = 'ssh'; Alias = $name; Os = $os; Root = $(if ($os -eq 'windows') { 'C:\mq' } else { '~/mq' }); MaxJobs = 4; MemGb = 32; Threads = 16 }; foreach ($k in $extra.Keys) { $r[$k] = $extra[$k] }; New-MachineObject $name $r (Test-MachineConfig $name $r) $false }
$mBuilder = & $mach 'builder' 'windows'
$rk = Import-Ranking $rankingFile
$mDesk = New-DispatcherMachine $rk 'C:\work\app'
$exr = Expand-RankingForMachines $rk @($mBuilder)
$qroot = New-TestRoot
$pUp = { $n = [DateTime]::UtcNow.Ticks; [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 32; CpuPct = 5; Busy = 'none'; Ac = 'yes'; Runners = 0; Time = $n; DownSince = 0 } }
$pDown = { $n = [DateTime]::UtcNow.Ticks; [pscustomobject]@{ Ok = $false; Time = $n; DownSince = ($n - 1000 * 10000000L); Error = 'down' } }
$runLoop = {
    param([string]$name, [string]$class, $machines, [scriptblock]$probe, [scriptblock]$attempt, [hashtable]$extra = @{})
    $qd = Join-Path $qroot "q-$name"; $script:qLines = New-Object Collections.ArrayList; $script:qTurns = 0; $script:jlog.Clear()
    $say = { param($s) [void]$script:qLines.Add($s); if (++$script:qTurns -gt 400) { throw 'queue did not end' } }
    $ctx = @{ Dir = $qd; Worktree = "w-$name"; Class = $class; Command = @('x'); Machines = $machines; Ranking = $exr; Toolchain = 'R'; Now = { Get-Date }
        Probe = $probe; Attempt = $attempt; Say = $say; PollMs = 20; Group = ''; Only = ''; IdleMs = 0; RetryPauseMs = 0; Pinned = @() }
    foreach ($k in $extra.Keys) { $ctx[$k] = $extra[$k] }
    $script:qDir = $qd
    try { $res = @(Invoke-JobQueue $ctx); [int]$res[-1] } catch { Write-Host "  loop threw: $($_.Exception.Message)"; -99 }
}
# the attempt that gives the job back $times times, then runs it; it records what it saw of the ticket
$script:giveTimes = 0; $script:giveAbandoned = $true
$giveBackAttempt = { param($m, $command, $ticket, $runId, $need, $placement)
    $script:calls += $m.Name
    $script:seen += [pscustomobject]@{ Exclude = @($ticket.Exclude).Count; Retries = [bool]$ticket.PSObject.Properties['SameRetries']; Placement = "$($placement.kind)"; Threads = [int]$need.Threads }
    if ($script:calls.Count -le $script:giveTimes) { @{ Code = 3; Abandoned = $script:giveAbandoned; Requeue = $true; Reason = 'dispatcher slot taken' } } else { @{ Code = 0; Abandoned = $false; PeakMb = 412 } }
}
$giveBack = { param([int]$times, [bool]$abandoned = $true) $script:giveTimes = $times; $script:giveAbandoned = $abandoned; $script:calls = @(); $script:seen = @(); $giveBackAttempt }

# ---- an Overflow entry does not stop the give-up clock: the only worker is down and this controller stays busy ----
$exO = Expand-RankingForMachines (Import-Ranking $rankingFile) @($mBuilder)
$exO.Classes['prepared']['desktop'] = @{ Run = 60; Overflow = $true }
$env:MQ_CONTROLLER_LOAD = '99,0'
try { $script:calls = @(); $code = & $runLoop 'overflow-down' 'prepared' @($mBuilder, $mDesk) $pDown { param($m) $script:calls += $m.Name; @{ Code = 0 } } @{ Ranking = $exO; BlockedSeconds = 0 } }
finally { Remove-Item Env:MQ_CONTROLLER_LOAD }
CheckTry "give-up: with an Overflow entry too the job ends once the workers have been out for BlockedSeconds (exit $code, ran $($script:calls -join ','))" {
    $code -eq 3 -and $script:calls.Count -eq 0 -and @($script:qLines | Where-Object { $_ -match '^job: builder unreachable for 0 s: giving up' }).Count -eq 1
}

# ---- memory overcommit: the lease of a job that took the whole machine says so (nothing is overbooked beside it) ----
# 24 GB of a 25 GB empty room, on a probe that shows 22: whole by the probe, not by its size
$pOc = { $p = & $pUp; $p.MemFreeGb = 28; $p }
$seeWhole = {
    param($name, $factor)
    $oc = Expand-RankingForMachines (Import-Ranking $rankingFile) @($mBuilder)
    $oc.Needs['prepared'] = @{ MemGb = 24; Share = 0.5 }; $oc.Jobs.MemOvercommit = $factor
    $script:whole = 'no attempt'
    [void](& $runLoop $name 'prepared' @($mBuilder) $pOc { $l = @(Get-HeldLeases $script:qDir 'builder')[0]; $script:whole = "$($l.memGb)/$($l.whole)"; @{ Code = 0 } } @{ Ranking = $oc })
    $script:whole
}
CheckTry 'overcommit: a job admitted as whole-machine writes whole on its lease when the room is overbooked, and nothing new without it' {
    (& $seeWhole 'oc15' 1.5) -eq '24/True' -and (& $seeWhole 'oc10' 1.0) -eq '24/'
}

# ---- Requeue: the attempt never ran, the job goes back to the queue ----
$code = & $runLoop 'requeue' 'prepared' @($mBuilder, $mDesk) $pUp (& $giveBack 3)
$qd = $script:qDir
CheckTry "requeue: an attempt given back three times (more than the two retries of an abandoned attempt) is tried again on the same machine and then runs: exit 0 after 4 attempts (exit $code, calls $($script:calls -join ','))" {
    $code -eq 0 -and ($script:calls -join ',') -eq 'builder,builder,builder,builder'
}
CheckTry 'requeue: a given-back attempt is no abandoned one: no machine is excluded, no retry is counted, and nothing says "abandoned" or "gave up"' {
    @($script:seen | Where-Object { $_.Exclude -ne 0 -or $_.Retries }).Count -eq 0 -and @($script:qLines | Where-Object { $_ -match 'abandoned|giving up|giveup' }).Count -eq 0
}
CheckTry 'requeue: the line names the machine, the time and the reason, and says that the job waits in the queue again; it is said once per given-back attempt' {
    $l = @($script:qLines | Where-Object { $_ -match '^job: attempt on builder given back after \d+ s \(dispatcher slot taken\); the job waits in the queue again$' })
    $l.Count -eq 3 -and @($script:qLines | Where-Object { $_ -match '^job: finished on builder in \d+ s, exit 0$' }).Count -eq 1
}
CheckTry 'requeue: the lease of a given-back attempt is dropped without a record (a closed record would hide a run that never started); only the run that really ran leaves one; no lease and no ticket is left' {
    @(Get-HeldLeases $qd 'builder').Count -eq 0 -and @(Get-ClosedLeases $qd 'builder').Count -eq 1 -and @(Get-Tickets $qd).Count -eq 0
}
CheckTry 'requeue: every attempt gets the lease''s need (the thread grant) and the placement' {
    @($script:seen | Where-Object { $_.Threads -eq 8 -and $_.Placement -eq 'only' }).Count -eq 4
}
$code = & $runLoop 'requeue2' 'prepared' @($mBuilder, $mDesk) $pUp (& $giveBack 1 $false)
CheckTry "requeue: a result that has Requeue but not Abandoned is given back the same way (exit $code, calls $($script:calls -join ','))" {
    $code -eq 0 -and ($script:calls -join ',') -eq 'builder,builder' -and @($script:qLines | Where-Object { $_ -match 'given back' }).Count -eq 1 -and @(Get-HeldLeases $script:qDir 'builder').Count -eq 0
}

# ---- the calls to the job journal ----
$jx = @{ Journal = $true; Parent = 'parent-1'; Project = 'app'; Expect = 'pass'; WorktreeLabel = 'wt-label' }
$code = & $runLoop 'jrequeue' 'prepared' @($mBuilder, $mDesk) $pUp (& $giveBack 1) $jx
$jl = @($script:jlog)
CheckTry "journal: a job that is given back once and then runs writes the entry (project, worktree label, parent), the placement and the attempt for each try, 'abandoned' with no exit code and 'requeued: <why>' for the first, the outcome and peak memory of the second, and completes once (exit $code)" {
    $code -eq 0 -and $jl[0] -eq 'new class=prepared project=app worktree=wt-label parent=parent-1' -and
        ($jl[1..($jl.Count - 1)] -join "`n") -eq (@(
            'placement kind=only machine=builder', 'attempt machine=builder threads=8 runId=True link=1', 'close outcome=abandoned exit=null reason=requeued: dispatcher slot taken peak=0',
            'placement kind=only machine=builder', 'attempt machine=builder threads=8 runId=True link=1', 'close outcome=ok exit=0 reason= peak=412',
            'complete exit=0 outcome=ok reason=') -join "`n")
}
$code = & $runLoop 'jlabel' 'prepared' @($mBuilder, $mDesk) $pUp (& $giveBack 0) @{ Journal = $true }
CheckTry 'journal: without a worktree label the entry names the context''s worktree' { $script:jlog[0] -match '^new class=prepared project= worktree=w-jlabel parent=$' -and @($script:jlog | Where-Object { $_ -like 'complete*' }).Count -eq 1 }
$code = & $runLoop 'jnone' 'prepared' @($mBuilder, $mDesk) $pUp (& $giveBack 0)
CheckTry 'journal: with no Journal in the context the loop calls no journal function at all' { $code -eq 0 -and $script:jlog.Count -eq 0 }
$script:calls = @()
$code = & $runLoop 'jabandon' 'prepared' @($mBuilder, $mDesk) $pUp { param($m) $script:calls += $m.Name; @{ Code = 3; Abandoned = $true; Reason = 'lost the connection' } } $jx
CheckTry "journal: an abandoned attempt is closed with the outcome the journal gives an abandoned run, with its exit code and reason; after the first and two retries the machine has dropped the job, nothing else can take it, and the job completes as infra with every machine's reason (exit $code, calls $($script:calls.Count))" {
    $closes = @($script:jlog | Where-Object { $_ -like 'close*' })
    $code -eq 3 -and $script:calls.Count -eq 3 -and $closes.Count -eq 3 -and @($closes | Where-Object { $_ -eq 'close outcome=infra exit=3 reason=lost the connection peak=0' }).Count -eq 3 -and $script:jlog[$script:jlog.Count - 1] -match '^complete exit=3 outcome=infra reason=no machine can take class prepared: builder: dropped the job'
}
$script:calls = @()
$code = & $runLoop 'jnever' 'prepared' @($mDesk) $pUp { param($m) $script:calls += $m.Name; @{ Code = 0 } } $jx
CheckTry "journal: a job that no machine can ever take completes as infra with the reason of every machine, and no attempt is written (exit $code)" {
    $code -eq 3 -and @($script:jlog | Where-Object { $_ -like 'attempt*' }).Count -eq 0 -and $script:jlog[$script:jlog.Count - 1] -match '^complete exit=3 outcome=infra reason=no machine can take class prepared: .*desktop: class prepared is not offered here'
}
$code = & $runLoop 'jstop' 'prepared' @($mBuilder, $mDesk) $pUp { throw 'killed' } $jx
CheckTry "journal: a job that is stopped (the attempt throws: a crash) completes as stopped with no exit code and the error's text as its reason, closes no attempt, and leaves no lease and no ticket (the loop's result: $code)" {
    $code -eq -99 -and $script:jlog[$script:jlog.Count - 1] -eq 'complete exit=null outcome=stopped reason=killed' -and @($script:jlog | Where-Object { $_ -like 'close*' }).Count -eq 0 -and @(Get-HeldLeases $script:qDir 'builder').Count -eq 0 -and @(Get-Tickets $script:qDir).Count -eq 0
}
foreach ($f in 'new', 'newthrow', 'placement', 'attempt', 'close', 'complete') {
    $script:jFail = $f
    try { $code = & $runLoop "jfail-$f" 'prepared' @($mBuilder, $mDesk) $pUp (& $giveBack 0) $jx } finally { $script:jFail = '' }
    $ff = $f
    if ($ff -eq 'newthrow') {
        CheckTry "journal: New-JournalEntry that throws leaves the job without a journal: it runs, exit 0, one warning line and no other journal call (exit $code)" { $code -eq 0 -and $script:jlog.Count -eq 1 -and $script:jlog[0] -eq 'warning disk full' }
    } elseif ($ff -eq 'new') {
        CheckTry "journal: an entry that cannot be made (New-JournalEntry returns `$null) leaves the job without a journal: it runs, exit 0, no journal call (exit $code)" { $code -eq 0 -and $script:jlog.Count -eq 0 }
    } else {
        CheckTry "journal: a journal function that throws ($ff) never fails the job: it runs and exits 0, one warning line says why, and the entry still completes unless that is the one that failed (exit $code)" {
            $code -eq 0 -and @($script:jlog | Where-Object { $_ -eq 'warning disk full' }).Count -eq 1 -and (($ff -eq 'complete') -or @($script:jlog | Where-Object { $_ -like 'complete*' }).Count -eq 1)
        }
    }
}

# ---- an attempt that returns nothing usable: never read as exit 0 ----
$script:calls = @()
$code = & $runLoop 'nullres' 'prepared' @($mBuilder, $mDesk) $pUp { param($m) $script:calls += $m.Name; $null } $jx
$nl = @($script:jlog)
CheckTry "no result: an attempt that returns `$null is infrastructure, exit 3 (never 0): the line says so, the journal closes the attempt and the job as infra with the reason, and no lease or ticket is left (exit $code)" {
    $code -eq 3 -and $script:calls.Count -eq 1 -and @($script:qLines | Where-Object { $_ -eq 'job: the attempt on builder returned no result: infrastructure (exit 3)' }).Count -eq 1 -and
        @($nl | Where-Object { $_ -eq 'close outcome=infra exit=3 reason=the attempt on builder returned no result peak=0' }).Count -eq 1 -and $nl[$nl.Count - 1] -eq 'complete exit=3 outcome=infra reason=the attempt on builder returned no result' -and
        @($script:qLines | Where-Object { $_ -like 'job: finished on*' }).Count -eq 0 -and @(Get-HeldLeases $script:qDir 'builder').Count -eq 0 -and @(Get-Tickets $script:qDir).Count -eq 0
}
$code = & $runLoop 'nullres2' 'prepared' @($mBuilder, $mDesk) $pUp { param($m) }
CheckTry "no result: the same with no journal in the context, and for an attempt that outputs nothing at all (exit $code)" { $code -eq 3 -and $script:jlog.Count -eq 0 }
$code = & $runLoop 'nocode' 'prepared' @($mBuilder, $mDesk) $pUp { param($m) @{ Abandoned = $false; Reason = 'no code' } } $jx
CheckTry "no result: a result table with no exit code is no result either: exit 3, infra (exit $code)" { $code -eq 3 -and $script:jlog[$script:jlog.Count - 1] -match '^complete exit=3 outcome=infra reason=the attempt on builder returned no result' }
$code = & $runLoop 'stray' 'prepared' @($mBuilder, $mDesk) $pUp { param($m) 'a stray line a transport function printed'; 42; @{ Code = 7; Abandoned = $false } } $jx
CheckTry "no result: stray output ahead of the result is skipped: the last item with an exit code is the result (exit $code)" { $code -eq 7 -and $script:jlog[$script:jlog.Count - 1] -eq 'complete exit=7 outcome=failed reason=' }

# ---- the give-up knob of a job whose every machine is unreachable ----
$saved = $env:MQ_UNREACHABLE_SECONDS
try {
    $env:MQ_UNREACHABLE_SECONDS = '0'
    $script:calls = @()
    $code = & $runLoop 'unreach' 'prepared' @($mBuilder, $mDesk) $pDown { param($m) $script:calls += $m.Name; @{ Code = 0 } } $jx
} finally { if ($null -eq $saved) { Remove-Item Env:MQ_UNREACHABLE_SECONDS -ErrorAction SilentlyContinue } else { $env:MQ_UNREACHABLE_SECONDS = $saved } }
CheckTry "give-up: MQ_UNREACHABLE_SECONDS gives the time every machine of the job may be unreachable: 0 ends it at once with exit 3, the line and the journal say so, nothing ran (exit $code)" {
    $code -eq 3 -and $script:calls.Count -eq 0 -and @($script:qLines | Where-Object { $_ -eq 'job: builder unreachable for 0 s: giving up (infrastructure, exit 3)' }).Count -eq 1 -and $script:jlog[$script:jlog.Count - 1] -eq 'complete exit=3 outcome=infra reason=builder unreachable for 0 s'
}

# ---- Q7 round 0, H1: no job waits for ever on a reason that is not load ----
# a probe with the fields given over the healthy answer
$probeWith = { param([hashtable]$over) $o = @{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 32; CpuPct = 5; Busy = 'none'; Ac = 'yes'; Runners = 0; DownSince = 0 }; foreach ($k in $over.Keys) { $o[$k] = $over[$k] }; $o.Time = [DateTime]::UtcNow.Ticks; [pscustomobject]$o }
$neverRuns = { param($m) $script:calls += $m.Name; @{ Code = 0 } }
$timed = { param([scriptblock]$body) $sw = [Diagnostics.Stopwatch]::StartNew(); $r = & $body; @{ Code = $r; Sec = $sw.Elapsed.TotalSeconds } }
$script:calls = @()
$t = & $timed { & $runLoop 'h1-busy-noend' 'prepared' @($mBuilder, $mDesk) ({ & $probeWith @{ Busy = 'drain' } }.GetNewClosure()) $neverRuns $jx }
CheckTry "H1: a busy flag with no `until=` has no end, like a disable with no end: the job fails at once with exit 3 and the reason, nothing ran (exit $($t.Code) after $([int]$t.Sec) s)" {
    $t.Code -eq 3 -and $t.Sec -lt 10 -and $script:calls.Count -eq 0 -and @($script:qLines | Where-Object { $_ -match '^job: no machine can ever take class prepared: builder: busy flag \(drain, no end\)' }).Count -eq 1 -and
        $script:jlog[$script:jlog.Count - 1] -match '^complete exit=3 outcome=infra reason=no machine can take class prepared: builder: busy flag \(drain, no end\)'
}
$endsIn30 = (Get-Date).AddDays(30).ToString('s')
$t = & $timed { & $runLoop 'h1-busy-end' 'prepared' @($mBuilder, $mDesk) ({ & $probeWith @{ Busy = "drain until=$endsIn30" } }.GetNewClosure()) $neverRuns ($jx + @{ BlockedSeconds = 1 }) }
CheckTry "H1: a busy flag WITH an end is waited for, but only BlockedSeconds: then exit 3 (infrastructure) says every machine's reason, nothing ran (exit $($t.Code) after $([int]$t.Sec) s)" {
    $t.Code -eq 3 -and $t.Sec -ge 1 -and $t.Sec -lt 20 -and $script:calls.Count -eq 0 -and @($script:qLines | Where-Object { $_ -match '^job: builder blocked for 1 s \(builder: busy flag \(drain\)\): giving up \(infrastructure, exit 3\)$' }).Count -eq 1 -and
        $script:jlog[$script:jlog.Count - 1] -match '^complete exit=3 outcome=infra reason=builder blocked for 1 s \(builder: busy flag \(drain\)\)$'
}
$t = & $timed { & $runLoop 'h1-disk' 'prepared' @($mBuilder, $mDesk) ({ & $probeWith @{ FreeGb = 1 } }.GetNewClosure()) $neverRuns ($jx + @{ BlockedSeconds = 1 }) }
CheckTry "H1: a disk below MinFreeGb ends the wait after BlockedSeconds too (exit $($t.Code) after $([int]$t.Sec) s)" {
    $t.Code -eq 3 -and $t.Sec -ge 1 -and $t.Sec -lt 20 -and $script:calls.Count -eq 0 -and $script:jlog[$script:jlog.Count - 1] -match '^complete exit=3 outcome=infra reason=builder blocked for 1 s \(builder: disk: 1 GB free\)$'
}
$t = & $timed { & $runLoop 'h1-battery' 'prepared' @($mBuilder, $mDesk) ({ & $probeWith @{ Ac = 'no' } }.GetNewClosure()) $neverRuns ($jx + @{ BlockedSeconds = 1 }) }
CheckTry "H1: on battery is the same (exit $($t.Code))" { $t.Code -eq 3 -and $script:jlog[$script:jlog.Count - 1] -match 'blocked for 1 s \(builder: on battery\)$' }
$t = & $timed { & $runLoop 'h1-load' 'prepared' @($mBuilder, $mDesk) ({ & $probeWith @{ CpuPct = 97; PrevCpuPct = 97 } }.GetNewClosure()) $neverRuns ($jx + @{ BlockedSeconds = 1; MaxWaitSeconds = 3 }) }
CheckTry "H1: a CPU full in two probes in a row is load, not a block: BlockedSeconds does not end it, the total cap MaxWaitSeconds does, with the machine's reason (exit $($t.Code) after $([int]$t.Sec) s)" {
    $t.Code -eq 3 -and $t.Sec -ge 3 -and $t.Sec -lt 25 -and $script:calls.Count -eq 0 -and @($script:qLines | Where-Object { $_ -match 'blocked for' }).Count -eq 0 -and
        $script:jlog[$script:jlog.Count - 1] -match '^complete exit=3 outcome=infra reason=waited \d+ s without a turn \(limit 3 s\): builder: full: '
}
# Q11e: a machine blocked for good (its memory under the class's need, a toolchain that differs) is no machine the job waits for: with the other one unreachable the job ends at
# BlockedSeconds, not at MaxWaitSeconds (60 s here: a run that waits for it takes far longer than the bound below)
$mSmallQ = & $mach 'small' 'windows' @{ MemGb = 8 }; $mBigQ = & $mach 'big' 'windows' @{ MemGb = 32 }
$rkQ = Import-Ranking $rankingFile
$rkQ.Needs = @{ x = @{ MemGb = 6 }; y = @{ MemGb = 1 }; xcl = @{ Exclusive = $true } }
$rkQ.Classes = @{ x = @{ small = @{ Run = 1 }; big = @{ Run = 2 } }; y = @{ small = @{ Run = 1 }; big = @{ Run = 2 } }; xcl = @{ small = @{ Run = 1 }; big = @{ Run = 2 } } }
$exQ = Expand-RankingForMachines $rkQ @($mSmallQ, $mBigQ)
$script:calls = @()
$t = & $timed { & $runLoop 'q11-mem' 'x' @($mSmallQ, $mBigQ) ({ param($m) if ($m.Name -eq 'big') { & $pDown } else { & $probeWith @{ MemTotalGb = 8 } } }) $neverRuns ($jx + @{ BlockedSeconds = 2; MaxWaitSeconds = 60; Ranking = $exQ }) }
CheckTry "Q11e: small is refused for its memory and big is unreachable: the job ends at BlockedSeconds with exit 3 and says big is unreachable, not at MaxWaitSeconds (exit $($t.Code) after $([int]$t.Sec) s)" {
    $t.Code -eq 3 -and $t.Sec -ge 2 -and $t.Sec -lt 30 -and $script:calls.Count -eq 0 -and @($script:qLines | Where-Object { $_ -eq 'job: big unreachable for 2 s: giving up (infrastructure, exit 3)' }).Count -eq 1 -and
        $script:jlog[$script:jlog.Count - 1] -eq 'complete exit=3 outcome=infra reason=big unreachable for 2 s'
}
$t = & $timed { & $runLoop 'q11-tc' 'y' @($mSmallQ, $mBigQ) ({ param($m) if ($m.Name -eq 'big') { & $pDown } else { & $probeWith @{ Rustc = 'other' } } }) $neverRuns ($jx + @{ BlockedSeconds = 2; MaxWaitSeconds = 60; Ranking = $exQ }) }
CheckTry "Q11e: small's toolchain differs for good and big is unreachable: the same, exit 3 at BlockedSeconds (exit $($t.Code) after $([int]$t.Sec) s)" {
    $t.Code -eq 3 -and $t.Sec -ge 2 -and $t.Sec -lt 30 -and $script:calls.Count -eq 0 -and @($script:qLines | Where-Object { $_ -eq 'job: big unreachable for 2 s: giving up (infrastructure, exit 3)' }).Count -eq 1
}
# the ticket of an exclusive class names only the machines its own job can use (another project's reader holds those): small (8 GB) cannot take class xcl, so its HoldOrder is big alone
$script:tkSeen = $null
$t = & $timed { & $runLoop 'q11-hold' 'xcl' @($mSmallQ, $mBigQ) ({ param($m) if ($null -eq $script:tkSeen) { $script:tkSeen = @(Get-Tickets $script:qDir)[0] }; & $probeWith @{} }) $neverRuns ($jx + @{ MaxWaitSeconds = 2; Ranking = $exQ }) }
CheckTry 'Q11e: an exclusive ticket for class xcl, with small (8 GB) and big, is queued with HoldOrder = big and FirstChoice = big' {
    $script:tkSeen -and $script:tkSeen.Exclusive -eq $true -and "$($script:tkSeen.FirstChoice)" -eq 'big' -and (@($script:tkSeen.HoldOrder) -join ',') -eq 'big'
}
# Q12c: a cached probe's memory refuses a machine at queue time only while it is a day old at most (the machine may have been changed since); older, only the machines file's MemGb counts
$mNoMemQ = [pscustomobject]@{ Name = 'nomem'; Transport = 'ssh'; Os = 'windows'; Threads = 16; MaxJobs = 4; Classes = @() }
$rkD = Import-Ranking $rankingFile; $rkD.Needs = @{ xcl = @{ Exclusive = $true } }; $rkD.Classes = @{ xcl = @{ nomem = @{ Run = 1 }; big = @{ Run = 2 } } }
$exD = Expand-RankingForMachines $rkD @($mNoMemQ, $mBigQ)
$dD = New-TestRoot
Write-TestFile (Join-Path $dD 'probe-nomem.json') (@{ Ok = $true; Time = ([DateTime]::UtcNow.AddHours(-1).Ticks); MemTotalGb = 4 } | ConvertTo-Json); $freshRef = @(Get-ClassRefusedMachines 'xcl' $exD @($mNoMemQ, $mBigQ) $dD '' '')
Write-TestFile (Join-Path $dD 'probe-nomem.json') (@{ Ok = $true; Time = ([DateTime]::UtcNow.AddDays(-30).Ticks); MemTotalGb = 4 } | ConvertTo-Json); $oldRef = @(Get-ClassRefusedMachines 'xcl' $exD @($mNoMemQ, $mBigQ) $dD '' '')
CheckTry "Q12c: a cached probe of 4 GB one hour old refuses the machine with no MemGb at queue time (refused: $($freshRef -join ',')); one 30 days old does not (refused: $($oldRef -join ',') )" {
    ($freshRef -join ',') -eq 'nomem' -and $oldRef.Count -eq 0 -and (@(Get-ClassHoldOrder 'xcl' $exD @() $oldRef) -join ',') -eq 'nomem,big'
}
# Q12c: an idle 32 GB builder shows 28 GB free (the OS uses 4): a need of 23 (table, or learned on a 4 GB class) never stalled "full" now: it is whole, the empty machine takes it, the loop runs it (MaxWaitSeconds 8 stands for the 6 h)
$rkA = Import-Ranking $rankingFile; $rkA.Needs = @{ c23 = @{ MemGb = 23 }; c4 = @{ MemGb = 4 } }
$rkA.Classes = @{ c23 = @{ builder = @{ Run = 1 } }; c4 = @{ builder = @{ Run = 1 } } }
$exA = Expand-RankingForMachines $rkA @($mBuilder)
$pIdle28 = & $probeWith @{ MemTotalGb = 32; MemFreeGb = 28; ProbeStart = [DateTime]::UtcNow.Ticks - 10 * 10000000L }
$roomA = Get-MachineRoom $pIdle28 @() $mBuilder $exA
$needA = Get-JobNeed 'c23' $mBuilder $exA $roomA.Capacity
$needAL = Get-JobNeed 'c4' $mBuilder $exA $roomA.Capacity ([pscustomobject]@{ From = 'history'; Match = 'exact'; Runs = 5; OkRuns = 5; MemGb = 23.0; Cores = 4 })
CheckTry "Q12c: an idle builder with 28 of 32 GB free: a table need of 23 and a learned 23 (class table 4) fit the empty machine (not `"full: 22 GB free`"); with one lease of ours they wait for it to empty" {
    $lease = [pscustomobject]@{ class = 'c4'; admitted = ([DateTime]::UtcNow.Ticks - 600 * 10000000L); memGb = 0.5; threads = 1; exclusive = $false }
    $busy = Get-MachineRoom (& $probeWith @{ MemTotalGb = 32; MemFreeGb = 27.5; Runners = 1; ProbeStart = [DateTime]::UtcNow.Ticks - 10 * 10000000L }) @($lease) $mBuilder $exA
    (Test-JobFits $needA $roomA).Fits -and (Test-JobFits $needAL $roomA).Fits -and (Test-JobFits $needA $busy).Why -eq 'waits for the machine to empty' -and (Test-JobFits $needAL $busy).Why -eq 'waits for the machine to empty'
}
$script:calls = @()
$t = & $timed { & $runLoop 'q12-band' 'c23' @($mBuilder) ({ param($m) & $probeWith @{ MemTotalGb = 32; MemFreeGb = 28 } }) $neverRuns ($jx + @{ BlockedSeconds = 2; MaxWaitSeconds = 8; Ranking = $exA }) }
CheckTry "Q12c: the loop runs the 23 GB class on the idle builder with 28 GB free: exit 0 (it was exit 3 `"full: 22 GB free, needs 23`" after the wait; exit $($t.Code) after $([int]$t.Sec) s, calls $($script:calls -join ','))" {
    $t.Code -eq 0 -and ($script:calls -join ',') -eq 'builder'
}
# Q7F1: an attempt that is given back every time (the admission hook says yes, then no just before the run) used to skip the cap: the round ended in `continue` before the check
$script:calls = @()
$giveBack = { param($m) $script:calls += $m.Name; if ($script:calls.Count -gt 300) { throw 'given back for ever: the cap never fired' }; @{ Code = 3; Abandoned = $true; Requeue = $true; Reason = 'dispatcher busy' } }
$t = @{ Code = -1; Sec = 0 }
try { $t = & $timed { & $runLoop 'q7f1-requeue' 'prepared' @($mBuilder, $mDesk) $pUp $giveBack ($jx + @{ BlockedSeconds = 600; MaxWaitSeconds = 3 }) } } catch { $t = @{ Code = -1; Sec = 0; Err = "$_" } }
CheckTry "Q7F1: an attempt given back every time still ends at MaxWaitSeconds: exit 3 (infrastructure) with the reason, not for ever (exit $($t.Code) after $([int]$t.Sec) s, $($script:calls.Count) attempts $($t.Err))" {
    $t.Code -eq 3 -and $t.Sec -ge 3 -and $t.Sec -lt 25 -and $script:calls.Count -ge 2 -and @($script:qLines | Where-Object { $_ -match 'giving up \(infrastructure, exit 3\)$' }).Count -eq 1 -and
        $script:jlog[$script:jlog.Count - 1] -match '^complete exit=3 outcome=infra reason=waited \d+ s without a turn \(limit 3 s\)'
}
$script:calls = @()
# Q7F1F: the seconds of an attempt that was GIVEN BACK are waiting, not running: a slow hook (2 s) that says no every round still ends the job near MaxWaitSeconds (3 s), not after
# 3 s of rounds that all count as "inside an attempt" (it ended only at the guard below)
$slowBack = { param($m) $script:calls += $m.Name; if ($script:calls.Count -gt 12) { throw 'given back for ever: the cap never fired' }; Start-Sleep -Seconds 2; @{ Code = 3; Abandoned = $true; Requeue = $true; Reason = 'dispatcher busy' } }
$t = @{ Code = -1; Sec = 0 }
try { $t = & $timed { & $runLoop 'q7f1f-slowback' 'prepared' @($mBuilder, $mDesk) $pUp $slowBack ($jx + @{ BlockedSeconds = 600; MaxWaitSeconds = 3 }) } } catch { $t = @{ Code = -1; Sec = 0; Err = "$_" } }
CheckTry "Q7F1F: a given-back attempt's seconds count as waiting: 2 s rounds under MaxWaitSeconds 3 end after 2 attempts, near the cap (exit $($t.Code) after $([int]$t.Sec) s, $($script:calls.Count) attempts $($t.Err))" {
    $t.Code -eq 3 -and $t.Sec -ge 3 -and $t.Sec -lt 9 -and $script:calls.Count -le 3 -and $script:jlog[$script:jlog.Count - 1] -match '^complete exit=3 outcome=infra reason=waited \d+ s without a turn \(limit 3 s\)'
}
# Q7F1F: MaxWaitSeconds 0 is "not set" (the default, 21600 s), in the loop's two checks alike: a machine busy for two rounds is waited for, a job given back twice then runs
$script:calls = @(); $script:flap = 0
$loadThenFree = { $script:flap++; if ($script:flap -ge 3) { & $probeWith @{} } else { & $probeWith @{ CpuPct = 97; PrevCpuPct = 97 } } }
$t = & $timed { & $runLoop 'q7f1f-max0-wait' 'prepared' @($mBuilder, $mDesk) $loadThenFree $neverRuns ($jx + @{ BlockedSeconds = 600; MaxWaitSeconds = 0 }) }
CheckTry "Q7F1F: MaxWaitSeconds 0 is the default, not an end at once: a machine busy for two rounds is waited for and the job runs (exit $($t.Code), calls $($script:calls -join ','))" { $t.Code -eq 0 -and ($script:calls -join ',') -eq 'builder' }
$script:calls = @()
$backTwice = { param($m) $script:calls += $m.Name; if ($script:calls.Count -le 2) { @{ Code = 3; Abandoned = $true; Requeue = $true; Reason = 'dispatcher busy' } } else { @{ Code = 0 } } }
$t = & $timed { & $runLoop 'q7f1f-max0-back' 'prepared' @($mBuilder, $mDesk) $pUp $backTwice ($jx + @{ BlockedSeconds = 600; MaxWaitSeconds = 0 }) }
CheckTry "Q7F1F: MaxWaitSeconds 0 with a job given back twice: it runs the third time (exit $($t.Code), $($script:calls.Count) attempts)" { $t.Code -eq 0 -and $script:calls.Count -eq 3 }
CheckTry 'Q7F1F: Get-MaxWaitSeconds never returns 0 or less: a 0, a negative number or text in the context, the environment, a class row or Jobs is skipped for the next source, the default 21600 last' {
    $sv = $env:MQ_MAX_WAIT_SECONDS
    try {
        Remove-Item Env:MQ_MAX_WAIT_SECONDS -ErrorAction SilentlyContinue
        $rk = @{ Jobs = @{ MaxWaitSeconds = 0 }; Needs = @{ x = @{ MaxWaitSeconds = -5 } } }
        $a = (Get-MaxWaitSeconds @{ Ranking = $rk; MaxWaitSeconds = 0 } 'x') -eq 21600
        $env:MQ_MAX_WAIT_SECONDS = '0'
        $b = (Get-MaxWaitSeconds @{ Ranking = @{ Jobs = @{ MaxWaitSeconds = 900 } }; MaxWaitSeconds = 'abc' } 'y') -eq 900
        $env:MQ_MAX_WAIT_SECONDS = '45'
        $c = (Get-MaxWaitSeconds @{ Ranking = $rk; MaxWaitSeconds = -1 } 'x') -eq 45
        $a -and $b -and $c
    } finally { if ($null -eq $sv) { Remove-Item Env:MQ_MAX_WAIT_SECONDS -ErrorAction SilentlyContinue } else { $env:MQ_MAX_WAIT_SECONDS = $sv } }
}
$script:calls = @()
# a machine that is down and up again resets the blocked count (the cap above bounds that): one healthy round between two outages
$script:flap = 0
$flapProbe = { $script:flap++; if ($script:flap -eq 3) { & $probeWith @{} } else { & $probeWith @{ FreeGb = 1 } } }
$t = & $timed { & $runLoop 'h1-flap' 'prepared' @($mBuilder, $mDesk) $flapProbe $neverRuns ($jx + @{ BlockedSeconds = 600 }) }
CheckTry "H1: a machine that comes back is free again: the job runs (exit $($t.Code), calls $($script:calls -join ','))" { $t.Code -eq 0 -and ($script:calls -join ',') -eq 'builder' }
CheckTry 'H1: the knobs: the context, then MQ_BLOCKED_SECONDS (the older MQ_UNREACHABLE_SECONDS too), then Jobs.BlockedSeconds, then 1800; the total cap: the context, MQ_MAX_WAIT_SECONDS, Needs.<class>.MaxWaitSeconds, Jobs.MaxWaitSeconds, 21600' {
    $sv = @{ B = $env:MQ_BLOCKED_SECONDS; U = $env:MQ_UNREACHABLE_SECONDS; M = $env:MQ_MAX_WAIT_SECONDS }
    try {
        Remove-Item Env:MQ_BLOCKED_SECONDS, Env:MQ_UNREACHABLE_SECONDS, Env:MQ_MAX_WAIT_SECONDS -ErrorAction SilentlyContinue
        $rk0 = @{ Jobs = @{}; Needs = @{} }
        $a = (Get-BlockedSeconds @{ Ranking = $rk0 }) -eq 1800 -and (Get-MaxWaitSeconds @{ Ranking = $rk0 } 'x') -eq 21600
        $rk1 = @{ Jobs = @{ BlockedSeconds = 90; MaxWaitSeconds = 7000 }; Needs = @{ x = @{ MaxWaitSeconds = 8000 } } }
        $b = (Get-BlockedSeconds @{ Ranking = $rk1 }) -eq 90 -and (Get-MaxWaitSeconds @{ Ranking = $rk1 } 'x') -eq 8000 -and (Get-MaxWaitSeconds @{ Ranking = $rk1 } 'y') -eq 7000
        $env:MQ_UNREACHABLE_SECONDS = '70'; $env:MQ_MAX_WAIT_SECONDS = '60'
        $c = (Get-BlockedSeconds @{ Ranking = $rk1 }) -eq 70 -and (Get-MaxWaitSeconds @{ Ranking = $rk1 } 'x') -eq 60
        $env:MQ_BLOCKED_SECONDS = '80'
        $d = (Get-BlockedSeconds @{ Ranking = $rk1 }) -eq 80 -and (Get-BlockedSeconds @{ Ranking = $rk1; BlockedSeconds = 5 }) -eq 5 -and (Get-BlockedSeconds @{ Ranking = $rk1; UnreachableSeconds = 6 }) -eq 6 -and (Get-MaxWaitSeconds @{ Ranking = $rk1; MaxWaitSeconds = 4 } 'x') -eq 4
        $a -and $b -and $c -and $d
    } finally { foreach ($p in @(@('MQ_BLOCKED_SECONDS', $sv.B), @('MQ_UNREACHABLE_SECONDS', $sv.U), @('MQ_MAX_WAIT_SECONDS', $sv.M))) { if ($null -eq $p[1]) { Remove-Item "Env:$($p[0])" -ErrorAction SilentlyContinue } else { Set-Item "Env:$($p[0])" $p[1] } } }
}

# ---- Q7 round 0, M4: the bounds are monotonic time, whatever the clock says ----
# the context's clock steps an hour forward and an hour back on every call (a daylight-saving change, a clock set by hand): the wait still ends at BlockedSeconds of real time
$script:fk = 0
$steppingNow = { $script:fk++; (Get-Date).AddHours($(if ($script:fk % 2) { 1 } else { -1 })) }
$t = & $timed { & $runLoop 'm4-clock' 'prepared' @($mBuilder, $mDesk) ({ & $probeWith @{ FreeGb = 1 } }.GetNewClosure()) $neverRuns ($jx + @{ BlockedSeconds = 2; Now = $steppingNow }) }
CheckTry "M4: with a clock that steps an hour each way on every read the give-up comes at exactly the bound of monotonic time, not at once and not never (exit $($t.Code) after $([Math]::Round($t.Sec, 1)) s)" {
    $t.Code -eq 3 -and $t.Sec -ge 1.9 -and $t.Sec -lt 20 -and $script:fk -gt 5 -and $script:jlog[$script:jlog.Count - 1] -match 'blocked for 2 s'
}
CheckTry 'M4: Get-AgeSeconds is UTC against UTC: 3 s across the instant the clocks of Europe go forward (01:00 UTC on 2027-03-28), a stamp from the future is 0, local-kind times give the same' {
    $w = [DateTime]::new(2027, 3, 28, 0, 59, 58, [DateTimeKind]::Utc); $n = [DateTime]::new(2027, 3, 28, 1, 0, 1, [DateTimeKind]::Utc)
    $tz = [TimeZoneInfo]::FindSystemTimeZoneById('W. Europe Standard Time')
    $lw = [DateTime]::SpecifyKind([TimeZoneInfo]::ConvertTimeFromUtc($w, $tz), [DateTimeKind]::Local); $ln = [DateTime]::SpecifyKind([TimeZoneInfo]::ConvertTimeFromUtc($n, $tz), [DateTimeKind]::Local)
    $wrongLocalMinusLocal = ([TimeZoneInfo]::ConvertTimeFromUtc($n, $tz) - [TimeZoneInfo]::ConvertTimeFromUtc($w, $tz)).TotalSeconds     # what `local - local` gives there: an hour too many
    (Get-AgeSeconds $n $w) -eq 3 -and (Get-AgeSeconds $w $n) -eq 0 -and $wrongLocalMinusLocal -eq 3603 -and (Get-AgeSeconds $n.ToLocalTime() $w.ToLocalTime()) -eq 3
}
CheckTry 'M4: the three copies of Get-AgeSeconds (the queue, the Windows runner, the Windows agent: they ship alone) are one text' {
    $all = @(); $each = @()
    foreach ($f in 'lib\job-queue.ps1', 'remote\runner.ps1', 'remote\agent.ps1') {
        $tok = $null; $err = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root $f), [ref]$tok, [ref]$err)
        $fn = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-AgeSeconds' }, $true))     # (the runner has one more inside its watchdog's script block)
        $each += $fn.Count; foreach ($x in $fn) { $all += $x.Extent.Text }
    }
    @($each | Where-Object { $_ -lt 1 }).Count -eq 0 -and @($all | Select-Object -Unique).Count -eq 1
}

# ---- Q7 round 0, M5: queue state that cannot be written ends the job as infrastructure, with the reason ----
$realSave = ${function:Save-Ticket}
function Save-Ticket([string]$dir, $t) { if ($script:failSave -and -not $t.Running) { throw 'There is not enough space on the disk.' }; & $realSave $dir $t }
$script:failSave = $false; $script:calls = @()
$code = & $runLoop 'm5-save' 'prepared' @($mBuilder, $mDesk) $pUp { param($m) $script:calls += $m.Name; $script:failSave = $true; @{ Code = 3; Abandoned = $true; Reason = 'lost the connection' } } $jx
$script:failSave = $false
CheckTry "M5: a ticket that cannot be saved after an attempt ends the job: exit 3, the line and the journal say `cannot write queue state: <why>`, no lease and no ticket is left (exit $code)" {
    $code -eq 3 -and $script:calls.Count -eq 1 -and @($script:qLines | Where-Object { $_ -eq 'job: cannot write queue state: There is not enough space on the disk. (infrastructure, exit 3)' }).Count -eq 1 -and
        $script:jlog[$script:jlog.Count - 1] -eq 'complete exit=3 outcome=infra reason=cannot write queue state: There is not enough space on the disk.' -and @(Get-HeldLeases $script:qDir 'builder').Count -eq 0 -and @(Get-Tickets $script:qDir).Count -eq 0
}
Remove-Item Function:\Save-Ticket; Set-Item Function:\Save-Ticket $realSave

# ---- F8: the admission cannot save the ticket (a read-only file, a full disk): no wait ends that, so the job ends as infrastructure in the same round, not after 6 h of "slot taken" ----
function Save-Ticket([string]$dir, $t) {
    if ($t.Running -and $script:admitSave -eq 'fail') { throw 'Access to the path is denied.' }
    if ($t.Running -and $script:admitSave -eq 'busy' -and -not $script:busyOnce) { $script:busyOnce = $true; throw (New-Object IO.IOException ('sharing violation', [int]0x80070020)) }
    & $realSave $dir $t
}
$script:admitSave = 'fail'; $script:calls = @()
$f8 = [Diagnostics.Stopwatch]::StartNew()
$code = & $runLoop 'f8-fail' 'prepared' @($mBuilder, $mDesk) $pUp { param($m) $script:calls += $m.Name; @{ Code = 0; Abandoned = $false } } $jx
$f8s = $f8.Elapsed.TotalSeconds
CheckTry "F8: a ticket that cannot be saved at the admission ends the job at once: exit 3, the line and the journal say `cannot write queue state: <why>`, the attempt never ran, no lease and no ticket is left (exit $code, $($script:qTurns) lines, $([int]$f8s) s)" {
    $code -eq 3 -and $script:calls.Count -eq 0 -and $script:qTurns -lt 20 -and @($script:qLines | Where-Object { $_ -eq 'job: cannot write queue state: Access to the path is denied. (infrastructure, exit 3)' }).Count -eq 1 -and
        $script:jlog[$script:jlog.Count - 1] -eq 'complete exit=3 outcome=infra reason=cannot write queue state: Access to the path is denied.' -and @(Get-HeldLeases $script:qDir 'builder').Count -eq 0 -and @(Get-Tickets $script:qDir).Count -eq 0
}
# a sharing violation (another process holds the ticket file for a moment) is contention: the lease is given back and the next poll tries again
$script:admitSave = 'busy'; $script:busyOnce = $false; $script:calls = @()
$code = & $runLoop 'f8-busy' 'prepared' @($mBuilder, $mDesk) $pUp { param($m) $script:calls += $m.Name; @{ Code = 0; Abandoned = $false } } $jx
CheckTry "F8: a sharing violation on the ticket at the admission is no failure: the lease is given back, the next round admits it and the job runs (exit $code, calls $($script:calls -join ','))" {
    $script:busyOnce -and $code -eq 0 -and ($script:calls -join ',') -eq 'builder' -and @($script:qLines | Where-Object { $_ -match 'cannot write' }).Count -eq 0
}
$script:admitSave = ''
Remove-Item Function:\Save-Ticket; Set-Item Function:\Save-Ticket $realSave

# ---- F4: a waiting job does not work the whole assignment out again every second ----
# The loop passes its own ticket id (the later tickets cannot change its answer), and reuses the last round's assignment while nothing it depends on changed (the tickets, the machines' rooms and leases,
# the toolchains, the run statistics, the same 5 s of the clock): 10 rounds of a machine that is busy cost one or two assignments (two when the 5-s step of the clock falls inside them), not ten.
$realAsg = ${function:Get-Assignments}
function Get-Assignments { $script:asgCalls++; $script:asgStop += "$($args[8])"; & $realAsg @args }
$script:probeRounds = 0; $script:asgCalls = 0; $script:asgStop = @(); $script:calls = @()
$pBusyThenUp = { $script:probeRounds++; $r = & $pUp; if ($script:probeRounds -le 10) { $r.Busy = 'drain until=2099-01-01T00:00' }; $r }
$code = & $runLoop 'f4-cache' 'prepared' @($mBuilder, $mDesk) $pBusyThenUp { param($m) $script:calls += $m.Name; @{ Code = 0; Abandoned = $false } } @{ PollMs = 5 }
CheckTry "F4: ten rounds of a busy machine cost at most 2 assignments (not one per round), the round that sees it free works it out again and the job runs; the round is worked out for the whole queue and shared in queue\assign-<hash>.json (exit $code, $($script:probeRounds) rounds, $($script:asgCalls) assignments)" {
    $code -eq 0 -and ($script:calls -join ',') -eq 'builder' -and $script:probeRounds -ge 11 -and $script:asgCalls -le 5 -and $script:asgCalls -ge 2 -and @($script:asgStop | Where-Object { -not $_ }).Count -ge 2 -and @($script:asgStop | Where-Object { $_ }).Count -le 1 -and @(Get-ChildItem (Join-Path $script:qDir 'queue') -Filter 'assign-*.json').Count -eq 1
}
Remove-Item Function:\Get-Assignments; Set-Item Function:\Get-Assignments $realAsg

# ---- Q7 round 0, M7: a ticket that is torn or corrupt ----
$script:corrupted = $false
$pCorrupt = { if (-not $script:corrupted) { $script:corrupted = $true; $f = @(Get-ChildItem (Join-Path $script:qDir 'queue') -Filter '*.json' | Where-Object { $_.Name -notlike 'assign*.json' })[0]; [IO.File]::WriteAllText($f.FullName, '{"Id":') }; & $pUp }
$script:calls = @()
$code = & $runLoop 'm7-own' 'prepared' @($mBuilder, $mDesk) $pCorrupt $neverRuns $jx
CheckTry "M7: the job's own ticket turning unreadable is written again at the next round: the job is placed and runs (exit $code, calls $($script:calls -join ','), $($script:qTurns) lines)" {
    $script:corrupted -and $code -eq 0 -and ($script:calls -join ',') -eq 'builder' -and $script:qTurns -lt 50
}
$cq = Join-Path $qroot 'q-corrupt'; Initialize-JobsDir $cq
$oldT = Join-Path $cq 'queue\20260101000000000-1-abc.json'; $newT = Join-Path $cq 'queue\20260101000000000-2-abc.json'
[IO.File]::WriteAllText($oldT, 'garbage'); [IO.File]::WriteAllText($newT, 'garbage')
(Get-Item $oldT).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-11)
[void](Get-Tickets $cq)
CheckTry 'M7: Get-Tickets deletes a file that is no ticket once it is 10 minutes old, and keeps a young one (a write in progress, or its owner about to write it again)' { -not (Test-Path $oldT) -and (Test-Path $newT) }

# ---- Q7 round 0, L1: a holder whose start the process list will not give ----
$realStart = ${function:Get-ProcessStart}
function Get-ProcessStart([int]$id) { if ($script:unreadable -contains $id) { return -1 }; & $realStart $id }
$script:unreadable = @($PID)
$lq = Join-Path $qroot 'q-unknown'; Initialize-JobsDir $lq
$tk = [ordered]@{ Id = 'zz-1'; Time = [DateTime]::UtcNow.Ticks; Pid = $PID; Start = 5; Worktree = 'w'; Class = 'prepared'; Running = $false }
$tf = Join-Path $lq 'queue\zz-1.json'
[IO.File]::WriteAllText($tf, ($tk | ConvertTo-Json -Compress))
CheckTry 'L1: a ticket whose holder lives but cannot be read is kept while it is young' { @(Get-Tickets $lq).Count -eq 1 }
(Get-Item $tf).LastWriteTimeUtc = [DateTime]::UtcNow.AddSeconds(-(Get-UnknownHolderSeconds) - 60)
CheckTry 'L1: ... and goes after Get-UnknownHolderSeconds (about 6 h): it does not stay for ever' { @(Get-Tickets $lq).Count -eq 0 -and -not (Test-Path $tf) }
$lf = Join-Path $lq 'lease\builder-1.lease'
[IO.File]::WriteAllText($lf, ([ordered]@{ pid = $PID; start = -1; ticket = 'zz-2'; worktree = 'w'; class = 'prepared'; slot = 1 } | ConvertTo-Json -Compress))
CheckTry 'L1: a lease whose holder cannot be read and whose file nobody holds open is not held (its holder died: the OS dropped the hold)' { @(Get-HeldLeases $lq 'builder').Count -eq 0 }
Remove-Item $lf -Force
$ls = Open-Lease $lq 'builder' 4 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); ticket = 'zz-3'; worktree = 'w'; slot = 0 })
CheckTry 'L1: ... while one whose file is held open is, whatever the process list says' { @(Get-HeldLeases $lq 'builder').Count -eq 1 }
Close-Lease $ls -Discard
$script:unreadable = @()
Remove-Item Function:\Get-ProcessStart; Set-Item Function:\Get-ProcessStart $realStart

# ---- `mq machine disable --now`: the stopped attempt goes back to placement as a new round ----
# The attempt writes the marker (what the command does before it stops the runs), is "stopped" (abandoned, as `mq remote -Stop -Internal` leaves it), and the machine
# list the loop reads next has builder disabled (the command rewrites the file before the marker).
$mBuilderOff = & $mach 'builder' 'windows' @{ Enabled = $false; DisabledReason = 'moved desk' }
$script:offNow = $false; $script:reloads = @()
$machinesNowT = { param($now, $force = $false) $script:reloads += [bool]$force; if ($script:offNow) { @($mBuilderOff, $mDesk) } else { @($mBuilder, $mDesk) } }
$stopNowAttempt = { param($m, $command, $ticket, $runId, $need, $placement)
    $script:calls += $m.Name; $script:seen += [pscustomobject]@{ Exclude = @($ticket.Exclude).Count; Retries = [bool]$ticket.PSObject.Properties['SameRetries'] }
    if ($m.Name -eq 'builder' -and $script:calls.Count -eq 1) {
        # The marker counts when it is written at or after the lease's `admitted` (Get-StopNowAfter): on a clock whose tick is 15 ms an attempt that stops at once writes the very tick of the
        # admission, and that is a stop, not an ordinary abandon. No wait on the clock here.
        $script:offNow = $true
        [void](Request-MachineStopNow $script:qDir 'builder' 'moved desk')
        return @{ Code = 3; Abandoned = $true; Reason = 'stopped by the queue' }
    }
    @{ Code = 0; Abandoned = $false; PeakMb = 7 }
}
$script:calls = @(); $script:seen = @()
$code = & $runLoop 'stopnow' 'test' @($mBuilder, $mDesk) $pUp $stopNowAttempt (@{ MachinesNow = $machinesNowT } + $jx)
$jl = @($script:jlog)
CheckTry "stop now: a stopped attempt is not a retry: the job is placed again on the dispatcher (builder is disabled, `test` splits there), exit 0 (exit $code, calls $($script:calls -join ','))" {
    $code -eq 0 -and ($script:calls -join ',') -eq 'builder,desktop' -and @($script:seen | Where-Object { $_.Exclude -ne 0 -or $_.Retries }).Count -eq 0
}
CheckTry 'stop now: the line says the attempt was stopped with the reason and that the job goes back to placement; nothing says abandoned, retry or gave up' {
    @($script:qLines | Where-Object { $_ -match '^job: attempt on builder stopped after \d+ s \(machine disabled: moved desk\); the job goes back to placement$' }).Count -eq 1 -and @($script:qLines | Where-Object { $_ -match 'abandoned|retry|giving up|given back' }).Count -eq 0
}
CheckTry 'stop now: the journal has the first attempt `abandoned`, no exit code, reason `machine disabled: moved desk` (not prefixed `requeued:`), then the dispatcher''s ok attempt' {
    ($jl -join "`n") -match 'close outcome=abandoned exit=null reason=machine disabled: moved desk peak=0' -and ($jl -join "`n") -match 'close outcome=ok exit=0 reason= peak=7' -and ($jl -join "`n") -notmatch 'requeued:'
}
CheckTry 'stop now: the machine list is read again at once after the stop (the 5 s cache is skipped)' { $script:reloads -contains $true }
CheckTry 'stop now: the lease is dropped, no lease and no ticket left' { @(Get-HeldLeases $script:qDir 'builder').Count -eq 0 -and @(Get-Tickets $script:qDir).Count -eq 0 }
# a marker older than the lease does not touch a later attempt: the job finishes normally and an abandoned attempt of a newer lease is a plain abandon
$script:offNow = $false; $script:calls = @(); $script:seen = @()
$qdOld = Join-Path $qroot 'q-stalemark'
New-Item -ItemType Directory -Force (Join-Path $qdOld 'stopnow') | Out-Null
[IO.File]::WriteAllText((Get-StopNowPath $qdOld 'builder'), (@{ machine = 'builder'; reason = 'long ago'; at = ([DateTime]::UtcNow.AddHours(-1).Ticks) } | ConvertTo-Json -Compress))
$dropOnce = { param($m, $command, $ticket, $runId, $need, $placement) $script:calls += $m.Name; if ($script:calls.Count -eq 1) { @{ Code = 3; Abandoned = $true; Reason = 'push failed' } } else { @{ Code = 0; Abandoned = $false } } }
$code = & $runLoop 'stalemark' 'prepared' @($mBuilder, $mDesk) $pUp $dropOnce @{ MachinesNow = $machinesNowT }
CheckTry "stop now: a marker from before the lease is ignored: an attempt abandoned for another reason is retried the usual way (exit $code, calls $($script:calls -join ','))" {
    $code -eq 0 -and @($script:qLines | Where-Object { $_ -match 'abandoned after' }).Count -eq 1 -and @($script:qLines | Where-Object { $_ -match 'machine disabled' }).Count -eq 0
}

# ---- M1: a machine disabled after the loop read its list takes no job (the list is up to 5 s old) ----
# The marker and the file are written (by the probe, after the loop read its list and before the admission) while MachinesNow still answers from its cache, as job-main's does:
# only the call with $force = $true reads the machines again. The admission makes that call under the machine's lock.
$script:truthOff = $false; $script:cacheList = $null; $script:mnCalls = @()
$cachedNow = { param($now, $force = $false)
    $script:mnCalls += [bool]$force
    if ($force -or -not $script:cacheList) { $script:cacheList = if ($script:truthOff) { @($mBuilderOff, $mDesk) } else { @($mBuilder, $mDesk) } }
    $script:cacheList
}
$pDisableOnce = { if (-not $script:truthOff) { $script:truthOff = $true; [void](Request-MachineStopNow $script:qDir 'builder' 'moved desk') }; & $pUp }
$script:calls = @()
$code = & $runLoop 'stale' 'test' @($mBuilder, $mDesk) $pDisableOnce { param($m) $script:calls += $m.Name; @{ Code = 0; Abandoned = $false } } @{ MachinesNow = $cachedNow }
CheckTry "stale list: a machine disabled after the loop read its list (the cache is 5 s old) is not admitted: the job runs on the dispatcher only (exit $code, calls $($script:calls -join ','))" {
    $code -eq 0 -and ($script:calls -join ',') -eq 'desktop'
}
CheckTry 'stale list: the admission read the machines again (force), and the loop did as well on its next round' { @($script:mnCalls | Where-Object { $_ }).Count -ge 2 -and @(Get-HeldLeases $script:qDir 'builder').Count -eq 0 -and @(Get-Tickets $script:qDir).Count -eq 0 }
$script:truthOff = $false; $script:cacheList = $null; $script:calls = @()
$code = & $runLoop 'fresh' 'test' @($mBuilder, $mDesk) $pUp { param($m) $script:calls += $m.Name; @{ Code = 0; Abandoned = $false } } @{ MachinesNow = $cachedNow }
CheckTry "stale list: a machine that is still enabled is admitted as before (exit $code, calls $($script:calls -join ','))" { $code -eq 0 -and ($script:calls -join ',') -eq 'builder' }

# ---- M2: the lease names the run with no journal as well (`mq machine disable --now` stops what the lease names) ----
$script:leaseSeen = $null
$leaseAttempt = { param($m, $command, $ticket, $runId, $need, $placement)
    $l = @(Get-HeldLeases $script:qDir $m.Name)[0]
    $script:leaseSeen = [pscustomobject]@{ Run = $(if ($l -and $l.PSObject.Properties['run']) { "$($l.run)" } else { '' }); Cwd = $(if ($l -and $l.PSObject.Properties['cwd']) { "$($l.cwd)" } else { '' }); RunIdArg = "$runId" }
    @{ Code = 0; Abandoned = $false }
}
$code = & $runLoop 'leaserun' 'prepared' @($mBuilder, $mDesk) $pUp $leaseAttempt @{ Top = 'C:\work\app'; Journal = $false }
CheckTry "lease run: with Journal = `$false and an ssh machine the lease names the run (the id the attempt gets) and the folder (exit $code)" {
    $code -eq 0 -and $script:leaseSeen.Run -eq 'run-20261214-120000-ab' -and $script:leaseSeen.RunIdArg -eq 'run-20261214-120000-ab' -and $script:leaseSeen.Cwd -eq 'C:\work\app'
}
$code = & $runLoop 'leaserun2' 'prepared' @($mBuilder, $mDesk) $pUp $leaseAttempt (@{ Top = 'C:\work\app' } + $jx)
CheckTry "lease run: the same with the journal on (the journal's attempt has the same run id) (exit $code)" { $code -eq 0 -and $script:leaseSeen.Run -eq 'run-20261214-120000-ab' -and @($script:jlog | Where-Object { $_ -eq 'attempt machine=builder threads=8 runId=True link=1' }).Count -eq 1 }
$mBuilderFake = & $mach 'builder' 'windows' @{ Transport = 'fake' }
$code = & $runLoop 'leaserun3' 'prepared' @($mBuilderFake, $mDesk) $pUp $leaseAttempt @{ Top = 'C:\work\app' }
CheckTry "lease run: a fake machine has no run to stop: no run id, no run in the lease (exit $code)" { $code -eq 0 -and $script:leaseSeen.Run -eq '' -and $script:leaseSeen.RunIdArg -eq '' }

# ---- round 2: a ranking number written as text (`'2m'`, `'6GB'`) never throws in the queue: the knob is ignored (the default applies), the job runs and ends with its code ----
$knobs = [ordered]@{
    'Jobs.HoldSeconds'      = { param($k) $k.Jobs.HoldSeconds = '2m' }
    'Jobs.RampSeconds'      = { param($k) $k.Jobs.RampSeconds = '2m' }
    'Jobs.ThreadOvercommit' = { param($k) $k.Jobs.ThreadOvercommit = 'x' }
    'Jobs.Default.MemGb'    = { param($k) $k.Jobs.Default.MemGb = '6GB' }
    'Jobs.ShortJobSeconds'  = { param($k) $k.Jobs.ShortJobSeconds = '2m' }
    'Jobs.JumpBudgetSeconds' = { param($k) $k.Jobs.JumpBudgetSeconds = '5m' }
    'Jobs.BlockedSeconds'   = { param($k) $k.Jobs.BlockedSeconds = '30m' }
    'Free.MinFreeGb'        = { param($k) $k.Free.MinFreeGb = '20GB' }
    'Free.MinFreeMemGb'     = { param($k) $k.Free.MinFreeMemGb = '8GB' }
    'Free.KeepFreeGb.windows' = { param($k) $k.Free.KeepFreeGb.windows = '6GB' }
    'Free.ProbeSeconds'     = { param($k) $k.Free.ProbeSeconds = '30s' }
    'FallbackSeconds'       = { param($k) $k.FallbackSeconds = '3m' }
    'Limit.Factor'          = { param($k) $k.Limit.Factor = 'x3' }
    'Classes.test.builder.Run'   = { param($k) $k.Classes.test.builder.Run = '100s' }
    'Classes.test.builder.Sync'  = { param($k) $k.Classes.test.builder.Sync = '3s' }
    'Classes.test.builder.MemGb' = { param($k) $k.Classes.test.builder.MemGb = '4GB' }
    'Needs.test.MemGb'      = { param($k) $k.Needs.test.MemGb = '6GB' }
}
$kn = 0
foreach ($name in $knobs.Keys) {
    $kn++
    $kr = Import-Ranking $rankingFile; & $knobs[$name] $kr
    $krx = Expand-RankingForMachines $kr @($mBuilder)
    $script:calls = @()
    $code = & $runLoop "knob$kn" 'test' @($mBuilder, $mDesk) $pUp { param($m) $script:calls += $m.Name; @{ Code = 0; Abandoned = $false } } @{ Ranking = $krx; Journal = $true; MaxWaitSeconds = 20 }
    $reason = (@($script:jlog | Where-Object { $_ -like 'complete *' }) -join ' ')
    CheckTry "round 2: $name is text: the job runs on builder and ends with its code, no throw (exit $code, $reason)" { $code -eq 0 -and ($script:calls -join ',') -eq 'builder' }
}

Complete-Tests
