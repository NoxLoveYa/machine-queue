# The fake machines of `mq job -Fake <dir>` and its `-SelfTest` (docs/scheduler.md). No network, no git push: a "machine" is a name, its probe is a JSON file, its run is
# a local process, a drop is a file. Layout of <dir> (the self test writes it; `-Fake <dir>` reads it):
#   machines\<name>.psd1   the workers, Transport = 'fake'         project.psd1, ranking.psd1   the project config and its class table (invented classes)
#   state\                 the jobs dir (lease, queue, journal)    probe\<m>.json (+ <m>.down = unreachable)   busy\<m> (the busy flag text)
#   drop\<m>   the next attempt there is abandoned, once          slotwait\<m>   seconds a run waits for a slot first          runs.log   name|machine|start / exit N / dropped / preempted
#   dispatcher-busy   the dispatcher's admission says no          dispatcher-busy-after-read   becomes dispatcher-busy at the next admission (once)
#   dispatcher-real   the dispatcher (named desktop here) runs through the real `self` transport and its Dispatcher.Wrapper; without the file it is a fake machine too
# The self test needs only this repo and a PowerShell: its sessions are `bin\mq.ps1 job -Fake <dir>` processes. It starts real processes and is refused on the dispatcher machine
# (Test-SelfTestAllowed): run it on a worker, `mq job -Machine <worker> -- bin\mq.cmd job -SelfTest`, or with -Local.
# Needs job-lib.ps1, job-queue.ps1 and job-journal.ps1 (loaded by job-main.ps1).

function Get-FakeProbe([string]$fake, $m) {
    if (Test-Path "$fake\probe\$($m.Name).down") { return [pscustomobject]@{ Ok = $false; Error = 'fake: down' } }
    $p = Read-JsonFile "$fake\probe\$($m.Name).json"
    $busy = 'none'; if (Test-Path "$fake\busy\$($m.Name)") { $busy = ([IO.File]::ReadAllText("$fake\busy\$($m.Name)")).Trim(); if (-not $busy) { $busy = 'drain' } }
    # MemTotalGb and Cpus: the capacity a real probe reports; ProbeStart = now, so every lease counts as seen by the probe. A file with `ProbeEvery` (seconds) probes on that clock
    # instead: ProbeStart is the start of the current period, so one "probe" holds for the period, as a real cached probe does (the per-probe admission gate counts leases after it).
    # A file with `ProbeStartTicks` is one probe that never refreshes: ProbeStart stays at that time (every lease admitted after it is "unseen", and no later probe comes to see it).
    $ps = [DateTime]::UtcNow.Ticks
    if ($p -and "$($p.ProbeEvery)" -match '^\d+(\.\d+)?$' -and [double]$p.ProbeEvery -gt 0) { $per = [long]([double]$p.ProbeEvery * 1e7); $ps = $ps - ($ps % $per) }
    if ($p -and "$($p.ProbeStartTicks)" -match '^\d{1,18}$') { $ps = [long]"$($p.ProbeStartTicks)" }
    # CommitFreeGb, MemPressure and Runs (the live runs' use: Id, MemMb, PeakMb, Cores30, RunSec) are the fields the learning briefs read: scripted by the file
    [pscustomobject]@{ Ok = $true; Rustc = "$($p.Rustc)"; FreeGb = "$($p.FreeGb)"; MemFreeGb = "$($p.MemFreeGb)"; CpuPct = "$($p.CpuPct)"; Busy = $busy; Ac = "$($p.Ac)"; Runners = "$($p.Runners)"; Heavy = "$($p.Heavy)"; HeavyHeap = "$($p.HeavyHeap)"; HeavyCpu = "$($p.HeavyCpu)"; Host = $m.Name
        MemTotalGb = "$($p.MemTotalGb)"; Cpus = "$($p.Cpus)"; PrevCpuPct = "$($p.PrevCpuPct)"; ProbeStart = $ps; CommitFreeGb = "$($p.CommitFreeGb)"; CommitLimitGb = "$($p.CommitLimitGb)"; CommitGrowable = "$($p.CommitGrowable)"; MemPressure = "$($p.MemPressure)"; Runs = @($p.Runs | Where-Object { $_ }) }
}
function Write-FakeLog([string]$fake, [string]$line) {
    for ($i = 0; $i -lt 50; $i++) { try { [IO.File]::AppendAllText("$fake\runs.log", "$line`r`n"); return } catch { Start-Sleep -Milliseconds 20 } }
}
# The attempt of a fake machine: runs the command here as a child, and plays the runner's watchdog (a `now` flag stops the child's process tree, the attempt is abandoned).
# $threadEnv: the thread variables for the child (Get-JobThreadEnv), so a test can read what the scheduler granted.
function Invoke-FakeAttempt([string]$fake, $m, [string[]]$cmd, [string]$name, [int]$limit = 0, $threadEnv = $null) {
    if (Test-Path "$fake\drop\$($m.Name)") { Remove-Item "$fake\drop\$($m.Name)"; Write-FakeLog $fake "$name|$($m.Name)|dropped"; return @{ Code = 3; Abandoned = $true; Reason = 'fake: dropped' } }
    # a run that waits for a slot first (the real runner's state waiting-slot): the time limit counts from the command's start, not from here
    $wf = "$fake\slotwait\$($m.Name)"
    if (Test-Path $wf) { $sec = [int](([IO.File]::ReadAllText($wf)).Trim()); Remove-Item $wf; Write-FakeLog $fake "$name|$($m.Name)|waiting-slot"; Start-Sleep -Seconds $sec }
    Write-FakeLog $fake "$name|$($m.Name)|start"
    $psi = New-Object Diagnostics.ProcessStartInfo $cmd[0], (Join-QuotedArgs @($cmd | Select-Object -Skip 1))
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    if ($threadEnv) { foreach ($k in $threadEnv.Keys) { $psi.EnvironmentVariables[$k] = "$($threadEnv[$k])" } }
    $p = [Diagnostics.Process]::Start($psi)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $startedAt = [DateTime]::UtcNow.Ticks
    while (-not $p.WaitForExit(100)) {
        # `mq machine disable --now` (the marker in the fake root's jobs dir): what `mq remote -Stop -Internal` does to a real run, the process tree ends and the attempt is abandoned
        if (Get-StopNowAfter "$fake\state" $m.Name $startedAt) {
            & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null
            Write-FakeLog $fake "$name|$($m.Name)|stopped"
            return @{ Code = 3; Abandoned = $true; Reason = 'fake: stopped' }
        }
        # the time limit: a failure (124), completed, never retried
        if ($limit -gt 0 -and $sw.Elapsed.TotalSeconds -ge $limit) {
            & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null
            Write-FakeLog $fake "$name|$($m.Name)|timeout"
            return @{ Code = 124; Abandoned = $false; Reason = "time limit $limit s" }     # (what `mq remote` says in its result file)
        }
        if (Test-Path "$fake\busy\$($m.Name)") {
            $b = Get-BusyState ([IO.File]::ReadAllText("$fake\busy\$($m.Name)")) (Get-Date)
            if ($b.Mode -eq 'now') {
                & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null
                Write-FakeLog $fake "$name|$($m.Name)|preempted"
                return @{ Code = 3; Abandoned = $true; Reason = 'fake: preempted by busy now' }
            }
        }
    }
    Write-FakeLog $fake "$name|$($m.Name)|exit $($p.ExitCode)"
    $r = @{ Code = $p.ExitCode; Abandoned = $false }
    # what a real runner would have measured, scripted by the session's environment: MQ_FAKE_USAGE = 'peakMb=500;avgCores=1;peakCores=1.2;cpuSec=3;runSec=3'
    foreach ($kv in @("$env:MQ_FAKE_USAGE" -split ';' | Where-Object { $_ -match '^\w+=[\d.]+$' })) {
        $k, $v = $kv -split '=', 2
        switch ($k) { 'peakMb' { $r.PeakMb = [long]$v } 'avgCores' { $r.AvgCores = [double]$v } 'peakCores' { $r.PeakCores = [double]$v } 'cpuSec' { $r.CpuSec = [double]$v } 'runSec' { $r.RunSec = [double]$v } }
    }
    $r
}

# ---- the fake roots ----
# The class table of the self test: invented classes. `build`: the macOS worker first, the Windows one as overflow, the dispatcher splits; `test` and `gate`: the Windows worker,
# the dispatcher splits (`gate` takes the whole machine); `window`: the Windows worker only, the dispatcher is its offline fallback; `portable`: macOS first;
# `desktop-only`: the dispatcher alone, and first in line.
$script:SelfTestRanking = @'
@{
    FallbackSeconds = 180
    First = @('desktop-only')
    DefaultClass = 'test'
    Needs = @{ 'build' = @{ MemGb = 4; Share = 0.5 }; 'test' = @{ MemGb = 6; Share = 0.5 }; 'portable' = @{ MemGb = 2; Share = 0.25 }; 'gate' = @{ Exclusive = $true; MemGb = 8 } }
    Classes = @{
        'build'        = @{ mini = @{ Run = 12; Sync = 3; Cold = 200 }; builder = @{ Run = 20; Sync = 3; Cold = 300 }; desktop = @{ Run = 10; Sync = 0; Split = $true } }
        'test'         = @{ builder = @{ Run = 60; Sync = 3; Cold = 400 }; desktop = @{ Run = 60; Sync = 0; Split = $true } }
        'gate'         = @{ builder = @{ Run = 1200; Sync = 3; Cold = 1500 }; desktop = @{ Run = 1200; Sync = 0; Split = $true } }
        'window'       = @{ builder = @{ Run = 180; Sync = 3; Cold = 400 }; desktop = @{ Run = 180; Sync = 0; Fallback = $true } }
        'portable'     = @{ mini = @{ Run = 6; Sync = 3; Cold = 100 }; builder = @{ Run = 20; Sync = 3; Cold = 300 }; desktop = @{ Run = 12; Sync = 0; Split = $true } }
        'desktop-only' = @{ desktop = @{ Run = 60; Sync = 0 } }
    }
}
'@
# Writes a fake root: the workers (name -> the keys of its file), their probes, the project config (`$project`: extra keys of project.psd1 as text) and the empty state folders.
function New-SelfTestRoot([string]$path, [hashtable]$workers, [string]$project = '', [hashtable]$probes = @{}) {
    foreach ($d in 'state', 'probe', 'busy', 'drop', 'slotwait', 'machines') { New-Item -ItemType Directory -Force (Join-Path $path $d) | Out-Null }
    [IO.File]::WriteAllText((Join-Path $path 'ranking.psd1'), $script:SelfTestRanking)
    [IO.File]::WriteAllText((Join-Path $path 'project.psd1'), "@{ Name = 'selftest'; Ranking = '$((Join-Path $path 'ranking.psd1').Replace("'", "''"))'; Presets = @('cargo'); $project }")
    foreach ($n in $workers.Keys) {
        [IO.File]::WriteAllText((Join-Path $path "machines\$n.psd1"), "@{ Transport = 'fake'; $($workers[$n]) }")
        $pj = if ($probes.ContainsKey($n)) { $probes[$n] } else { '{"Rustc":"FAKE","FreeGb":100,"CpuPct":5,"Ac":"yes"}' }
        [IO.File]::WriteAllText((Join-Path $path "probe\$n.json"), $pj)
    }
    [IO.File]::WriteAllText((Join-Path $path 'probe\desktop.json'), '{"Rustc":"FAKE","FreeGb":100,"CpuPct":5,"Ac":"yes"}')
}

# ---- the self test ----
# Returns the number of failed checks (0 = every check passed).
function Invoke-JobSelfTest {
    $script:ckTotal = 0; $script:ckFail = 0; $script:tick = 0; $script:taken = $null
    function Check([string]$what, $cond) { $script:ckTotal++; if ($cond -eq $true) { Write-Host "ok   $what" } else { Write-Host "FAIL $what"; $script:ckFail++ } }
    $rankFile = Join-Path ([IO.Path]::GetTempPath()) ('mq-selftest-ranking-' + [Guid]::NewGuid().ToString('N') + '.psd1')
    [IO.File]::WriteAllText($rankFile, $script:SelfTestRanking)
    $ranking = Import-Ranking $rankFile
    Remove-Item -LiteralPath $rankFile -ErrorAction SilentlyContinue
    $S = { param($name, $free = $true, $slots = 1, $wt = @(), $reach = $true) [pscustomobject]@{ Name = $name; Free = $free; FreeSlots = $slots; Worktrees = $wt; Reachable = $reach } }
    $all = { param($mini = $true, $builder = $true, $desk = $true) @((& $S 'mini' $mini), (& $S 'builder' $builder), (& $S 'desktop' $desk)) }

    # ---- placement (pure) ----
    Check 'placement: build, all free: the macOS worker' ((Get-Placement 'build' (& $all) $ranking) -eq 'mini')
    Check 'placement: build, mini busy: builder (overflow)' ((Get-Placement 'build' (& $all $false) $ranking) -eq 'builder')
    Check 'placement: build, only the dispatcher free but both workers reachable and not free (busy flag): nothing (the dispatcher does not take a job just because it is idle)' ($null -eq (Get-Placement 'build' (& $all $false $false) $ranking))
    # the split: the machines are free but full, and the dispatcher takes the job only when the estimated wait for them passes the limit (60 minutes)
    $w61 = { @{ Machine = 'builder'; Seconds = 3660 } }; $w59 = { @{ Machine = 'builder'; Seconds = 3540 } }
    $full = @((& $S 'mini' $true 0), (& $S 'builder' $true 0), (& $S 'desktop'))
    Check 'placement: build, both workers free but full (no slot): without a wait estimate nothing; with 61 minutes the dispatcher; with 59 nothing' ($null -eq (Get-Placement 'build' $full $ranking) -and (Get-Placement 'build' $full $ranking @() '' '' $null $null $null '' @() $w61) -eq 'desktop' -and $null -eq (Get-Placement 'build' $full $ranking @() '' '' $null $null $null '' @() $w59))
    Check 'placement: test, builder has a slot and the dispatcher is free: builder (even at 61 minutes); builder full and 61 minutes away: the dispatcher; window: never (its dispatcher entry is a Fallback only)' ((Get-Placement 'test' @((& $S 'builder' $true 1), (& $S 'desktop')) $ranking @() '' '' $null $null $null '' @() $w61) -eq 'builder' -and (Get-Placement 'test' @((& $S 'builder' $true 0), (& $S 'desktop')) $ranking @() '' '' $null $null $null '' @() $w61) -eq 'desktop' -and $null -eq (Get-Placement 'window' @((& $S 'builder' $true 0), (& $S 'desktop')) $ranking @() '' '' $null $null $null '' @() $w61))
    Check 'placement: build, both workers unreachable: the dispatcher (fallback)' ((Get-Placement 'build' @((& $S 'mini' $false 1 @() $false), (& $S 'builder' $false 1 @() $false), (& $S 'desktop')) $ranking) -eq 'desktop')
    Check 'placement: build, both workers dropped the job (excluded) but are reachable: nothing, not the dispatcher' ($null -eq (Get-Placement 'build' (& $all $true $true $true) $ranking @('mini', 'builder')))
    Check 'placement: build, none free: wait in the queue' ($null -eq (Get-Placement 'build' (& $all $false $false $false) $ranking))
    Check 'placement: test, all free: builder, not the dispatcher' ((Get-Placement 'test' (& $all) $ranking) -eq 'builder')
    Check 'placement: test, builder not free (busy flag): nothing (waits: the dispatcher is not "full", and mini has no entry)' ($null -eq (Get-Placement 'test' (& $all $true $false) $ranking))
    Check 'placement: test, builder unreachable: the dispatcher (split covers an absent machine), never mini' ((Get-Placement 'test' @((& $S 'mini'), (& $S 'builder' $false 1 @() $false), (& $S 'desktop')) $ranking) -eq 'desktop')
    Check 'placement: gate, builder not free (busy flag): nothing; unreachable: the dispatcher' ((Get-Placement 'gate' @((& $S 'mini'), (& $S 'builder' $false 1 @() $false), (& $S 'desktop')) $ranking) -eq 'desktop' -and $null -eq (Get-Placement 'gate' (& $all $true $false) $ranking))
    Check 'placement: portable, all free: the macOS worker' ((Get-Placement 'portable' (& $all) $ranking) -eq 'mini')
    Check 'placement: desktop-only, everything free: the dispatcher only; the dispatcher busy: nothing (waits)' ((Get-Placement 'desktop-only' (& $all) $ranking) -eq 'desktop' -and $null -eq (Get-Placement 'desktop-only' (& $all $true $true $false) $ranking))
    Check 'placement: window, all free: builder; builder busy: nothing (the dispatcher is only a fallback)' ((Get-Placement 'window' (& $all) $ranking) -eq 'builder' -and $null -eq (Get-Placement 'window' (& $all $true $false $true) $ranking))
    Check 'placement: a machine that already runs this worktree is skipped' ((Get-Placement 'build' @((& $S 'mini' $true 1 @('wt1')), (& $S 'builder')) $ranking @() 'wt1') -eq 'builder')
    Check 'placement: -Local forces the dispatcher whatever the class' ((Get-Placement 'build' (& $all) $ranking @() '' 'desktop') -eq 'desktop')

    # ---- busy flag and free (pure) ----
    $probe = { param($busy = 'none', $cpu = 5) [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; CpuPct = $cpu; Busy = $busy; Ac = 'yes' } }
    $now = Get-Date
    Check 'busy: drain = not free' (-not (Get-MachineFree (& $probe 'drain') 'R' 0 $ranking $now).Free)
    Check 'busy: now = not free' (-not (Get-MachineFree (& $probe 'now') 'R' 0 $ranking $now).Free)
    Check 'busy: an expired until= is ignored' ((Get-MachineFree (& $probe ('drain until=' + $now.AddMinutes(-5).ToString('s'))) 'R' 0 $ranking $now).Free)
    Check 'busy: a future until= still counts' (-not (Get-MachineFree (& $probe ('drain until=' + $now.AddMinutes(5).ToString('s'))) 'R' 0 $ranking $now).Free)
    Check 'free: CPU 40 % with no job of ours: free (no idle rule; the thread room takes the foreign load off)' ((Get-MachineFree (& $probe 'none' 40) 'R' 0 $ranking $now).Free)
    Check 'free: CPU 40 % with a job of ours: free' ((Get-MachineFree (& $probe 'none' 40) 'R' 1 $ranking $now).Free)
    Check 'free: another toolchain: not free' (-not (Get-MachineFree (& $probe) 'OTHER' 0 $ranking $now).Free)
    Check 'free: unreachable: not free' (-not (Get-MachineFree ([pscustomobject]@{ Ok = $false }) 'R' 0 $ranking $now).Free)

    # ---- fairness (pure): 3 worktrees, 3 tickets each, one slot: round robin ----
    $mk = { param($wt, $id, $turn) $script:tick++; [pscustomobject]@{ Id = $id; Time = [long]$script:tick; Worktree = $wt; Class = 'window'; Group = ''; Exclude = @(); Only = ''; Turn = $turn } }
    $q = @(); foreach ($w in 'A', 'B', 'C') { 1..3 | ForEach-Object { $q += (& $mk $w "$w$_" ($_ - 1)) } }
    $order = @(); $left = $q
    # (builder unreachable: the dispatcher is the Fallback that takes a window ticket; a missing state would count as alive)
    $fbStates = @((& $S 'builder' $false 1 @() $false), (& $S 'desktop'))
    while ($left.Count) {
        $a = (Get-Assignments $left $fbStates $ranking).Assign
        $win = $left | Where-Object { $a.ContainsKey($_.Id) } | Select-Object -First 1
        if (-not $win) { break }
        $order += $win.Id; $left = @($left | Where-Object { $_.Id -ne $win.Id })
    }
    Check "fairness: three sessions with three jobs each run round-robin ($($order -join ' '))" (($order -join ' ') -eq 'A1 B1 C1 A2 B2 C2 A3 B3 C3')
    $d1 = [pscustomobject]@{ Id = 'D'; Time = [long]99; Worktree = 'D'; Class = 'desktop-only'; Group = ''; Exclude = @(); Only = '' }
    $a = (Get-Assignments (@($q) + $d1) $fbStates $ranking).Assign
    Check 'fairness: a ticket of a First class takes the dispatcher slot first' ($a.ContainsKey('D') -and $a.Count -eq 1)

    # ---- real queue, real processes, fake machines ----
    $mq = Join-Path (Split-Path -Parent $PSScriptRoot) 'bin\mq.ps1'
    $hostExe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $repo = Split-Path -Parent $PSScriptRoot
    $root = Join-Path ([IO.Path]::GetTempPath()) ('mq-job-selftest-' + [Guid]::NewGuid().ToString('N'))
    $wk = "Os = 'macos'; Root = '~/mq'; MaxJobs = 1"
    $wb = "Os = 'windows'; Root = 'C:\mq'; MaxJobs = 1"
    New-SelfTestRoot $root @{ mini = $wk; builder = $wb }
    $gate = "$root\gate.ps1"
    'param($f); $t = [Diagnostics.Stopwatch]::StartNew(); while (-not (Test-Path $f) -and $t.Elapsed.TotalSeconds -lt 120) { Start-Sleep -Milliseconds 100 }' | Set-Content $gate
    $started = New-Object Collections.ArrayList
    $dynRoots = New-Object Collections.ArrayList
    $log = { if (Test-Path "$root\runs.log") { @(Get-Content "$root\runs.log") } else { @() } }
    $until = { param([scriptblock]$c, [int]$sec = 60) $t = [Diagnostics.Stopwatch]::StartNew(); while ($t.Elapsed.TotalSeconds -lt $sec) { if (& $c) { return $true }; Start-Sleep -Milliseconds 100 }; $false }
    # a session = one `mq job` process (hidden, output kept)
    $session = {
        param([string]$name, [string]$wt, [string]$class, [string[]]$cmd, [string[]]$extra = @(), [hashtable]$vars = @{}, [string]$fakeDir = '', [bool]$noFake = $false)
        $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mq, 'job')
        if (-not $noFake) { $a += '-Fake', $(if ($fakeDir) { $fakeDir } else { $root }) }
        $a += '-Poll', '150', '-Worktree', $wt, '-Name', $name
        if ($class) { $a += '-Class', $class }
        $psi = New-Object Diagnostics.ProcessStartInfo $hostExe, (Join-QuotedArgs ($a + $extra + '--' + $cmd))
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $psi.WorkingDirectory = $repo
        foreach ($k in 'MQ_JOURNAL_DIR', 'MQ_PROJECT_CONFIG', 'MQ_REMOTE_RUN') { [void]$psi.EnvironmentVariables.Remove($k) }
        foreach ($k in $vars.Keys) { $psi.EnvironmentVariables[$k] = "$($vars[$k])" }
        $p = [Diagnostics.Process]::Start($psi); [void]$started.Add($p)    # the Process object, not its pid: its handle keeps the pid ours until the cleanup
        [pscustomobject]@{ P = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
    }
    $quick = @('powershell.exe', '-NoProfile', '-Command', 'exit 0')
    $waitGate = { param($g) @('powershell.exe', '-NoProfile', '-File', $gate, "$root\$g") }
    $ticketCount = { @(Get-ChildItem "$root\state\queue" -Filter *.json -ErrorAction SilentlyContinue).Count }
    $finish = { param($s, [int]$sec = 90) if ($s.P.WaitForExit($sec * 1000)) { $s.P.ExitCode } else { -1 } }
    # the job journal of a fake root: the newest entry of the session that ran in worktree $wt, read from <state dir>\journal
    $jrn = { param($wt, [string]$base = "$root\state") $d = "$base\journal"; @(Get-ChildItem $d -Filter *.json -ErrorAction SilentlyContinue | ForEach-Object { Read-JsonFile $_.FullName } | Where-Object { $_.worktree -eq $wt } | Sort-Object { "$($_.id)" })[-1] }
    # runs a journal call of this process against the fake root's journal (the sessions' own entries go there through -Fake)
    $withJ = { param([scriptblock]$b) $env:MQ_JOURNAL_DIR = "$root\state\journal"; try { & $b } finally { Remove-Item Env:MQ_JOURNAL_DIR -ErrorAction SilentlyContinue } }
    try {
        # (the test hook of test\job.test.ps1: an error in the sections below must end the run as a failure, never as a pass)
        if ($env:MQ_SELFTEST_THROW) { throw "forced by MQ_SELFTEST_THROW: $env:MQ_SELFTEST_THROW" }
        # `mq job -SelfTest -Name learned` runs only the learned-reservation scenarios (job-selftest-learned.ps1), the part a change to them needs to repeat
        if ("$env:MQ_SELFTEST_ONLY" -eq 'learned') { . (Join-Path $PSScriptRoot 'job-selftest-learned.ps1'); Write-Host ("job self test: {0} checks, {1} failed" -f $script:ckTotal, $script:ckFail); return $script:ckFail }
        # round robin through the real queue: a blocker holds the dispatcher slot, 6 tickets queue (A1 A2 B1 B2 C1 C2), then it ends
        $z = & $session 'Z' 'Z' 'desktop-only' (& $waitGate 'go1')
        Check 'queue: the blocker holds the dispatcher slot' (& $until { (& $log) -contains 'Z|desktop|start' })
        $held = @(Get-HeldLeases "$root\state" 'desktop')
        Check 'lease: the blocker shows as the holder (pid, worktree)' ($held.Count -eq 1 -and $held[0].worktree -eq 'Z' -and $held[0].pid -eq $z.P.Id)
        $sess = @()
        $n = 0
        foreach ($j in 'A1', 'A2', 'B1', 'B2', 'C1', 'C2') {
            $sess += (& $session $j $j.Substring(0, 1) 'desktop-only' $quick); $n++
            [void](& $until { (& $ticketCount) -ge ($n + 1) } 60)
        }
        Check 'queue: six tickets wait behind the blocker' ((& $ticketCount) -eq 7)
        # journal: a queued job says why it waits (the dispatcher's slot is taken); the reason goes when it takes the slot
        # (one read of C's entry, then every check on that copy: C2's entry is written right after its ticket, as queued with no wait, so two reads can see two different entries)
        [void](& $until { @(Get-ChildItem "$root\state\journal" -Filter *.json -ErrorAction SilentlyContinue).Count -ge ($n + 1) } 60)
        $ok = & $until { $script:jcw = & $jrn 'C'; $script:jcw.state -eq 'waiting' -and $script:jcw.wait -and @($script:jcw.wait.machines).Count -gt 0 }
        $jcw = $script:jcw
        Check 'journal: a waiting job is `waiting` with its place and "full: 1 of 1 jobs" on the dispatcher' ($ok -and $jcw.wait.machines[0].machine -eq 'desktop' -and $jcw.wait.machines[0].why -eq 'full: 1 of 1 jobs' -and $jcw.wait.of -ge 1 -and $jcw.wait.position -ge 1 -and @($jcw.attempts).Count -eq 0)
        New-Item "$root\go1" -ItemType File | Out-Null
        $codes = @($sess | ForEach-Object { & $finish $_ }); [void](& $finish $z)
        $ran = @(& $log | Where-Object { $_ -match '^[ABC][12]\|desktop\|start$' } | ForEach-Object { $_.Split('|')[0] })
        Check "queue: round robin of 3 sessions ($($ran -join ' '))" (($ran -join ' ') -eq 'A1 B1 C1 A2 B2 C2')
        Check 'queue: all six finished with exit 0' (($codes | Where-Object { $_ -ne 0 }).Count -eq 0)
        Check 'queue: no ticket and no lease left behind' ((& $ticketCount) -eq 0 -and @(Get-HeldLeases "$root\state" 'desktop').Count -eq 0)
        $jc = & $jrn 'C'
        Check 'journal: the wait is cleared and the job is done on the dispatcher (class desktop-only: `fixed`, one attempt)' ($jc.state -eq 'done' -and $null -eq $jc.wait -and $jc.outcome -eq 'ok' -and $jc.exit -eq 0 -and $jc.placement.kind -eq 'fixed' -and @($jc.attempts).Count -eq 1 -and @($jc.attempts)[0].machine -eq 'desktop' -and $jc.times.started -gt $jc.times.requested -and $jc.origin.machine -eq 'desktop')

        # a test failure is never retried
        Remove-Item "$root\runs.log" -ErrorAction SilentlyContinue
        $s = & $session 'F' 'F' 'build' @('powershell.exe', '-NoProfile', '-Command', 'exit 5')
        Check 'failure: the command exit code (5) comes back' ((& $finish $s) -eq 5)
        Check 'failure: one attempt only, on mini' ((@(& $log) -join ',') -eq 'F|mini|start,F|mini|exit 5')
        $jf = & $jrn 'F'
        Check 'journal: the failure is outcome failed, exit 5, state failed; placed `fastest` on mini, its preferred machine; the project name is the config''s' ($jf.outcome -eq 'failed' -and $jf.exit -eq 5 -and $jf.state -eq 'failed' -and $jf.placement.kind -eq 'fastest' -and $jf.placement.machine -eq 'mini' -and $jf.placement.preferred -eq 'mini' -and @($jf.attempts).Count -eq 1 -and @($jf.attempts)[0].outcome -eq 'failed' -and $jf.class -eq 'build' -and $jf.project -eq 'selftest' -and $jf.origin.pid -eq $s.P.Id)

        # exit 3 of the command itself is its result: one attempt, 3 comes back (a drop is a separate signal, never the exit code)
        Remove-Item "$root\runs.log"
        $s = & $session 'T3' 'T3' 'build' @('powershell.exe', '-NoProfile', '-Command', 'exit 3')
        Check 'exit 3: a command that exits 3 itself is one attempt, its exit code 3 comes back' ((& $finish $s) -eq 3 -and (@(& $log) -join ',') -eq 'T3|mini|start,T3|mini|exit 3')
        Check 'journal: a command that exits 3 itself is outcome failed (not infra)' ((& $jrn 'T3').outcome -eq 'failed' -and (& $jrn 'T3').exit -eq 3)
        $s = & $session 'T124' 'T124' 'build' @('powershell.exe', '-NoProfile', '-Command', 'exit 124')
        Check 'journal: a command that exits 124 itself is outcome failed (only a stop at the time limit, which names it, is `limit`)' ((& $finish $s) -eq 124 -and (& $jrn 'T124').outcome -eq 'failed' -and (& $jrn 'T124').exit -eq 124)

        # the attempt's time limit (3 x the class median + 120 s from the ranking; -Limit overrides it): completed and failed, 124, never retried
        Remove-Item "$root\runs.log"
        $s = & $session 'L' 'L' 'build' @('powershell.exe', '-NoProfile', '-Command', 'Start-Sleep -Seconds 200') @('-Limit', '4')
        $t0 = [Diagnostics.Stopwatch]::StartNew()
        $code = & $finish $s 60
        Check ("limit: past its limit the job ends as a failure with 124, one attempt, no retry ({0:N0} s)" -f $t0.Elapsed.TotalSeconds) ($code -eq 124 -and (@(& $log) -join ',') -eq 'L|mini|start,L|mini|timeout')
        Check 'journal: exit 124 is outcome limit, state failed, the attempt is `limit`' ((& $jrn 'L').outcome -eq 'limit' -and (& $jrn 'L').exit -eq 124 -and (& $jrn 'L').state -eq 'failed' -and @((& $jrn 'L').attempts)[0].outcome -eq 'limit')

        # the limit counts from the command's start: a run that waits 10 s for a slot, then runs 2 s, with -Limit 5, passes
        Remove-Item "$root\runs.log" -ErrorAction SilentlyContinue; Set-Content "$root\slotwait\mini" '10'
        $s = & $session 'W' 'W' 'build' @('powershell.exe', '-NoProfile', '-Command', 'Start-Sleep -Seconds 2') @('-Limit', '5')
        Check 'limit: 10 s waiting-slot then 2 s running with -Limit 5: exit 0, one attempt (the clock starts when the command runs)' ((& $finish $s 60) -eq 0 -and (@(& $log) -join ',') -eq 'W|mini|waiting-slot,W|mini|start,W|mini|exit 0')

        # a job pinned to a machine that stays unreachable does not wait for ever
        Remove-Item "$root\runs.log"; New-Item "$root\probe\mini.down" -ItemType File | Out-Null
        $s = & $session 'U' 'U' 'build' $quick @('-Machine', 'mini') @{ MQ_UNREACHABLE_SECONDS = 3 }
        Check 'pinned: a job pinned to a machine that stays unreachable ends with exit 3' ((& $finish $s 60) -eq 3 -and (& $log).Count -eq 0)
        Remove-Item "$root\probe\mini.down"
        Check 'journal: the pinned job that no machine took is outcome infra, exit 3, no attempt' ((& $jrn 'U').outcome -eq 'infra' -and (& $jrn 'U').exit -eq 3 -and (& $jrn 'U').state -eq 'failed' -and @((& $jrn 'U').attempts).Count -eq 0)
        $s = & $session 'P' 'P' 'build' $quick @('-Machine', 'builder')
        Check 'pinned: -Machine builder runs on builder, though mini is the class''s first choice' ((& $finish $s) -eq 0 -and (@(& $log) -join ',') -eq 'P|builder|start,P|builder|exit 0')
        Check 'journal: placement `pinned` on builder, preferred mini, the reason names -Machine' ((& $jrn 'P').placement.kind -eq 'pinned' -and (& $jrn 'P').placement.machine -eq 'builder' -and (& $jrn 'P').placement.preferred -eq 'mini' -and (& $jrn 'P').placement.reason -eq '-Machine builder given')
        Remove-Item "$root\runs.log"

        # a drop moves the job
        Remove-Item "$root\runs.log" -ErrorAction SilentlyContinue; New-Item "$root\drop\mini" -ItemType File | Out-Null
        $s = & $session 'D' 'D' 'build' $quick
        Check 'drop: the job finishes (exit 0)' ((& $finish $s) -eq 0)
        Check 'drop: abandoned on mini, rerun whole on builder' ((@(& $log) -join ',') -eq 'D|mini|dropped,D|builder|start,D|builder|exit 0')
        $jd = & $jrn 'D'; $ja = @($jd.attempts)
        Check 'journal: an infra drop leaves 2 attempts (mini `infra` with its reason, then builder `ok`); the job is done' ($ja.Count -eq 2 -and $ja[0].machine -eq 'mini' -and $ja[0].outcome -eq 'infra' -and $ja[0].reason -eq 'fake: dropped' -and $ja[1].machine -eq 'builder' -and $ja[1].outcome -eq 'ok' -and $jd.outcome -eq 'ok' -and $jd.placement.machine -eq 'builder' -and $jd.placement.preferred -eq 'mini')
        # both workers drop the job: the dispatcher does NOT take it (it is a fallback for unreachable machines only): builder is tried again
        Remove-Item "$root\runs.log"; foreach ($m in 'mini', 'builder') { New-Item "$root\drop\$m" -ItemType File | Out-Null }
        $s = & $session 'E' 'E' 'build' $quick
        Check 'drop: dropped on mini and builder: builder again (the dispatcher stays out: reachable-or-not is the probe''s, not an abandoned attempt''s), exit 0' ((& $finish $s) -eq 0 -and (@(& $log) -join ',') -eq 'E|mini|dropped,E|builder|dropped,E|builder|start,E|builder|exit 0')
        Check 'journal: three attempts (two infra, then ok) for the double drop' (@((& $jrn 'E').attempts).Count -eq 3 -and (@((& $jrn 'E').attempts) | ForEach-Object { $_.outcome }) -join ',' -eq 'infra,infra,ok')
        # a `window` job whose attempt is abandoned goes to builder again, not at once to the dispatcher
        Remove-Item "$root\runs.log"; New-Item "$root\drop\builder" -ItemType File | Out-Null
        $s = & $session 'LA' 'LA' 'window' $quick
        Check 'drop: an abandoned window attempt on builder: the next attempt is on builder again, never the dispatcher' ((& $finish $s) -eq 0 -and (@(& $log) -join ',') -eq 'LA|builder|dropped,LA|builder|start,LA|builder|exit 0')
        Check 'journal: window has one real machine: placement `only` on builder' ((& $jrn 'LA').placement.kind -eq 'only' -and (& $jrn 'LA').placement.machine -eq 'builder' -and @((& $jrn 'LA').attempts).Count -eq 2)
        # every machine that may run it is a Fallback or gone (a class of the dispatcher only): an abandoned attempt there is exit 3, never an endless loop
        Remove-Item "$root\runs.log"; New-Item "$root\drop\desktop" -ItemType File | Out-Null
        $s = & $session 'E3' 'E3' 'desktop-only' $quick
        Check 'drop: dropped on the dispatcher, the only machine of its class: exit 3' ((& $finish $s) -eq 3 -and (@(& $log) -join ',') -eq 'E3|desktop|dropped')
        Check 'journal: dropped on the only machine: outcome infra, exit 3, state failed, one infra attempt' ((& $jrn 'E3').outcome -eq 'infra' -and (& $jrn 'E3').exit -eq 3 -and (& $jrn 'E3').state -eq 'failed' -and @((& $jrn 'E3').attempts).Count -eq 1 -and @((& $jrn 'E3').attempts)[0].outcome -eq 'infra')

        # the split: builder's one slot is taken, so the next `test` job goes to the dispatcher; the dispatcher runs one job at a time
        Remove-Item "$root\runs.log" -ErrorAction SilentlyContinue
        $sp1 = & $session 'SP1' 'SP1' 'test' (& $waitGate 'go-sp')
        Check 'split: the first test job takes builder (it has room, the dispatcher is free)' (& $until { (& $log) -contains 'SP1|builder|start' })
        $spv = @{ MQ_SPLIT_WAIT_MINUTES = 0 }      # the limit is 0 minutes here: any wait for builder counts, so the self test needs no hour of history
        $sp2 = & $session 'SP2' 'SP2' 'test' $quick @() $spv
        Check 'split: builder is full (1 of 1 jobs) and its wait is over the limit: the next test job runs on the dispatcher, exit 0' ((& $finish $sp2) -eq 0 -and (& $log) -contains 'SP2|desktop|start' -and (& $log) -contains 'SP2|desktop|exit 0')
        $j2 = & $jrn 'SP2'
        Check 'journal: placement `split` on the dispatcher, preferred builder, reason "builder wait ~N min > 0: desktop"' ($j2.placement.kind -eq 'split' -and $j2.placement.machine -eq 'desktop' -and $j2.placement.preferred -eq 'builder' -and $j2.placement.reason -match '^builder wait ~\d+ min > 0: desktop$' -and $j2.outcome -eq 'ok')
        # the dispatcher's slot is the admission hook's: while it says no a split waits (builder's job ends, the job goes there instead)
        New-Item "$root\dispatcher-busy" -ItemType File | Out-Null
        $sp3 = & $session 'SP3' 'SP3' 'test' $quick @() $spv
        Check 'split: the admission hook says no: the job waits and says so on the dispatcher' ((& $until { $w = (& $jrn 'SP3').wait; $w -and (@($w.machines | Where-Object { $_.machine -eq 'desktop' -and $_.why -eq 'dispatcher busy' }).Count -eq 1) }) -and -not $sp3.P.HasExited -and (& $log) -notcontains 'SP3|desktop|start')
        Remove-Item "$root\dispatcher-busy"
        Check 'split: the hook says yes again: the job takes the dispatcher' (((& $finish $sp3) -eq 0) -and (& $log) -contains 'SP3|desktop|exit 0' -and (& $jrn 'SP3').placement.kind -eq 'split')
        # the dispatcher gets another session's run AFTER the admission looked (the hook creates dispatcher-busy once, after the admission's own fresh read): the attempt's last look,
        # just before the run, gives the job back: it does not start on the dispatcher, it waits (no exclude, no retry count), then runs when the dispatcher is free
        New-Item "$root\dispatcher-busy-after-read" -ItemType File | Out-Null
        $sp5 = & $session 'SP5' 'SP5' 'test' $quick @() $spv
        Check 'split: the dispatcher got a run after the admission: the attempt is given back before it starts, and the job waits on the dispatcher ("dispatcher busy")' ((& $until { $w = (& $jrn 'SP5').wait; $w -and (@($w.machines | Where-Object { $_.machine -eq 'desktop' -and $_.why -eq 'dispatcher busy' }).Count -eq 1) }) -and -not $sp5.P.HasExited -and (& $log) -notcontains 'SP5|desktop|start' -and -not (Test-Path "$root\dispatcher-busy-after-read"))
        Remove-Item "$root\dispatcher-busy"
        Check 'split: given back, not dropped: the dispatcher free again, the same job takes it and ends 0 (placement split, one ok attempt)' (((& $finish $sp5) -eq 0) -and (& $log) -contains 'SP5|desktop|exit 0' -and (& $jrn 'SP5').placement.kind -eq 'split' -and (@(@((& $jrn 'SP5').attempts) | Where-Object { $_.outcome -eq 'ok' }).Count -eq 1))
        $a5 = @((& $jrn 'SP5').attempts)
        Check 'journal: a given-back attempt is `abandoned` with the reason "requeued: dispatcher busy" and no exit code (not infra: no outage); the second attempt is ok' ($a5.Count -eq 2 -and $a5[0].outcome -eq 'abandoned' -and $a5[0].reason -eq 'requeued: dispatcher busy' -and $null -eq $a5[0].exit -and $a5[1].outcome -eq 'ok' -and (& $jrn 'SP5').outcome -eq 'ok')
        # a gate on the dispatcher runs alone: a test job waits for it ("full: 1 of 1 jobs") and then takes the dispatcher's slot
        $spg = & $session 'SPG' 'SPG' 'gate' (& $waitGate 'go-spg') @() $spv
        Check 'split: a gate takes the dispatcher while builder is full' (& $until { (& $log) -contains 'SPG|desktop|start' })
        $sp4 = & $session 'SP4' 'SP4' 'test' $quick @() $spv
        Check 'split: a job waits while the gate holds the dispatcher ("full: 1 of 1 jobs"), nothing runs beside the gate' ((& $until { $w = (& $jrn 'SP4').wait; $w -and (@($w.machines | Where-Object { $_.machine -eq 'desktop' -and $_.why -eq 'full: 1 of 1 jobs' }).Count -eq 1) }) -and (& $log) -notcontains 'SP4|desktop|start')
        New-Item "$root\go-spg" -ItemType File | Out-Null
        Check 'split: the gate ends, then the job takes the dispatcher' (((& $finish $spg) -eq 0) -and ((& $finish $sp4) -eq 0) -and (& $log) -contains 'SP4|desktop|exit 0')
        New-Item "$root\go-sp" -ItemType File | Out-Null
        Check 'split: builder''s job ends with exit 0' ((& $finish $sp1) -eq 0)
        Check 'split: no ticket and no lease left behind' ((& $ticketCount) -eq 0 -and @(Get-HeldLeases "$root\state" 'desktop').Count -eq 0 -and @(Get-HeldLeases "$root\state" 'builder').Count -eq 0)

        # busy drain: a running job finishes; the machine takes no new job
        Remove-Item "$root\runs.log"
        $s = & $session 'R' 'R' 'build' (& $waitGate 'go2')
        [void](& $until { (& $log) -contains 'R|mini|start' })
        Set-Content "$root\busy\mini" 'drain until=2099-01-01T00:00'      # (a flag with no end is permanent: the machine is absent for placement, not waited for)
        $s2 = & $session 'R2' 'R2' 'build' $quick
        $ok = & $until { (& $log) -contains 'R2|builder|exit 0' }
        Check 'busy drain: a new job goes to builder while mini drains' $ok
        if (-not $ok) { Write-Host "     runs.log: $((& $log) -join ', ')"; Write-Host "     R2 exited $($s2.P.HasExited): $(if ($s2.P.HasExited) { $s2.Out.Result + $s2.Err.Result })" }
        Check 'busy drain: the running job is not touched' ((& $log) -notcontains 'R|mini|preempted' -and -not $s.P.HasExited)
        New-Item "$root\go2" -ItemType File | Out-Null
        Check 'busy drain: the running job finishes on mini with exit 0' ((& $finish $s) -eq 0 -and (& $log) -contains 'R|mini|exit 0')
        [void](& $finish $s2)
        Check 'journal: the job mini''s busy flag sent to builder is `fastest`, and says the preferred machine was busy' ((& $jrn 'R2').placement.kind -eq 'fastest' -and (& $jrn 'R2').placement.machine -eq 'builder' -and (& $jrn 'R2').placement.reason -eq 'fastest free (mini busy flag)' -and (& $jrn 'R2').placement.skipped[0].machine -eq 'mini' -and (& $jrn 'R2').placement.skipped[0].why -eq 'busy flag')
        Remove-Item "$root\busy\mini"

        # busy now: the process tree stops within 10 s, the job counts as dropped and moves
        Remove-Item "$root\runs.log"
        $s = & $session 'N' 'N' 'build' (& $waitGate 'go3')
        [void](& $until { (& $log) -contains 'N|mini|start' })
        $t0 = [Diagnostics.Stopwatch]::StartNew()
        Set-Content "$root\busy\mini" 'now until=2099-01-01T00:00'
        $stopped = & $until { (& $log) -contains 'N|mini|preempted' } 10
        $secs = $t0.Elapsed.TotalSeconds
        Check ("busy now: mini's job stopped within 10 s ({0:N1} s)" -f $secs) $stopped
        Check 'busy now: the job restarted whole on builder' (& $until { (& $log) -contains 'N|builder|start' })
        New-Item "$root\go3" -ItemType File | Out-Null
        Check 'busy now: it finishes there with exit 0' ((& $finish $s) -eq 0)
        Remove-Item "$root\busy\mini"
        Check 'journal: the preempted attempt on mini is `infra`, the rerun on builder `ok`' ((@((& $jrn 'N').attempts) | ForEach-Object { "$($_.machine):$($_.outcome)" }) -join ',' -eq 'mini:infra,builder:ok')

        # a job that has to wait for its only machine (window runs on builder only; its busy flag is set): the journal says why, then clears it
        Set-Content "$root\busy\builder" 'drain until=2099-01-01T00:00'
        $s = & $session 'WB' 'WB' 'window' $quick
        Check 'journal: waiting for builder''s busy flag is written (state waiting, "busy flag", place 1 of 1, no attempt yet)' ((& $until { $script:jwb = & $jrn 'WB'; $script:jwb.state -eq 'waiting' -and $script:jwb.wait }) -and @($script:jwb.wait.machines | Where-Object { $_.machine -eq 'builder' -and $_.why -eq 'busy flag' }).Count -eq 1 -and $script:jwb.wait.position -eq 1 -and $script:jwb.wait.of -eq 1 -and @($script:jwb.attempts).Count -eq 0)
        Remove-Item "$root\busy\builder"
        Check 'journal: the flag gone, the job runs on builder (`only`), the wait is cleared and the wait time shows in the times' ((& $finish $s) -eq 0 -and (& $jrn 'WB').state -eq 'done' -and $null -eq (& $jrn 'WB').wait -and (& $jrn 'WB').placement.kind -eq 'only' -and (& $jrn 'WB').times.started -gt (& $jrn 'WB').times.requested)

        # a group entry (a caller that runs several jobs makes it): the two jobs it starts carry -Parent <its id>
        $grp = & $withJ { New-JournalEntry @{ Kind = 'group'; Class = 'gate'; Command = @('gate', 'on', 'builder'); Label = 'gate on builder'; Project = 'selftest'; Worktree = 'GP' } }
        $g1 = & $session 'G1' 'GP' 'build' $quick @('-Parent', $grp['id'])
        $g2 = & $session 'G2' 'GP' 'build' $quick @('-Parent', $grp['id'])
        $gc = @((& $finish $g1), (& $finish $g2))
        & $withJ { Complete-JournalEntry $grp 0 'ok' }
        $kids = @(Get-ChildItem "$root\state\journal" -Filter *.json | ForEach-Object { Read-JsonFile $_.FullName } | Where-Object { $_.parent -eq $grp['id'] })
        $gj = Read-JsonFile "$root\state\journal\$($grp['id']).json"
        Check 'journal: a group entry has 2 children (their parent is its id); the group has kind group, no attempts, outcome ok' (($gc -join ',') -eq '0,0' -and $kids.Count -eq 2 -and $gj.kind -eq 'group' -and $gj.parent -eq $null -and @($gj.attempts).Count -eq 0 -and $gj.outcome -eq 'ok' -and $gj.state -eq 'done' -and @($kids | Where-Object { $_.kind -eq 'group' }).Count -eq 0)

        # -FailFirst: `expect: "fail"` in the entry, the outcome stays what the command did
        $s = & $session 'FF' 'FF' 'build' @('powershell.exe', '-NoProfile', '-Command', 'exit 1') @('-FailFirst')
        Check 'journal: -FailFirst: the entry says expect fail and its outcome is still failed with the command''s exit code' ((& $finish $s) -eq 1 -and (& $jrn 'FF').expect -eq 'fail' -and (& $jrn 'FF').outcome -eq 'failed' -and (& $jrn 'FF').exit -eq 1)

        # the dispatcher-only class lands on the dispatcher with all machines free
        Remove-Item "$root\runs.log"
        $s = & $session 'X' 'X' 'desktop-only' $quick
        Check 'desktop-only: lands on the dispatcher with all machines free' ((& $finish $s) -eq 0 -and (@(& $log) -join ',') -eq 'X|desktop|start,X|desktop|exit 0')

        # a lease is released when its holder is killed (by pid)
        Remove-Item "$root\runs.log"
        $s = & $session 'K' 'K' 'desktop-only' (& $waitGate 'never')
        [void](& $until { (& $log) -contains 'K|desktop|start' })
        $probeLease = Open-Lease "$root\state" 'desktop' 1 ([ordered]@{ pid = $PID; start = 0; slot = 0 })
        Check 'lease: held while the job lives (a second opener is refused)' ($null -eq $probeLease)
        if ($probeLease) { $probeLease.Stream.Dispose() }
        & taskkill.exe /PID $s.P.Id /T /F 2>&1 | Out-Null
        [void]$s.P.WaitForExit(15000)
        Check 'lease: released by the OS when the holder was killed' (& $until { $script:taken = Open-Lease "$root\state" 'desktop' 1 ([ordered]@{ pid = $PID; start = 0; slot = 0 }); [bool]$script:taken } 15)
        if ($script:taken) { $script:taken.Stream.Dispose() }
        Check 'lease: the dead holder is not listed as holding it' (@(Get-HeldLeases "$root\state" 'desktop').Count -eq 0)
        Check 'queue: the killed waiter leaves no live ticket' ((@(Get-Tickets "$root\state")).Count -eq 0)
        # journal: the killed dispatcher left a running entry; the sweep (age 0 here, 10 minutes for real) finishes it as stopped
        $jk = & $jrn 'K'
        Check 'journal: the killed job''s entry is still `running`, its owner (the killed process) is gone' ($jk.state -eq 'running' -and $jk.owner.pid -eq $s.P.Id -and -not (Test-JournalOwnerAlive $jk.owner))
        $swept = & $withJ { Invoke-JournalSweep 0 }
        $jk = & $jrn 'K'
        Check 'journal: swept to `stopped` with "dispatcher gone" on the running attempt' ($swept -ge 1 -and $jk.state -eq 'stopped' -and $jk.outcome -eq 'stopped' -and @($jk.attempts)[-1].outcome -eq 'stopped' -and @($jk.attempts)[-1].reason -eq 'dispatcher gone')

        # ---- machines that may not take jobs: disabled and invalid files (docs/config.md) ----
        New-SelfTestRoot "$root-off" @{ mini = $wk; builder = "$wb; Enabled = `$false; DisabledReason = 'moved to another desk'"; broken = "Os = 'beos'; Root = 'C:\mq'" }
        [void]$dynRoots.Add("$root-off")
        $sd = & $session 'DIS' 'DIS' 'build' $quick @('-Machine', 'builder') @{} "$root-off"
        $dOut = ''; $dCode = & $finish $sd; $dOut = $sd.Out.Result
        Check 'disabled: a job pinned to a disabled machine is refused with exit 1: it names the machine, the reason, "until it is enabled" and --force; nothing ran' ($dCode -eq 1 -and $dOut -match "job: machine 'builder' is disabled: moved to another desk \(until it is enabled\); --force runs it there anyway" -and (@(Get-Content "$root-off\runs.log" -ErrorAction SilentlyContinue)).Count -eq 0)
        $sf = & $session 'FRC' 'FRC' 'build' $quick @('-Machine', 'builder', '--force') @{} "$root-off"
        $fCode = & $finish $sf; $fOut = $sf.Out.Result
        Check 'disabled: --force runs it there with a warning line (the job finishes, exit 0)' ($fCode -eq 0 -and $fOut -match "job: warning: machine 'builder' is disabled: moved to another desk .*running there because of --force" -and (@(Get-Content "$root-off\runs.log" -ErrorAction SilentlyContinue)) -contains 'FRC|builder|exit 0')
        $sb = & $session 'INV' 'INV' 'build' $quick @('-Machine', 'broken', '--force') @{} "$root-off"
        $bCode = & $finish $sb; $bOut = $sb.Out.Result
        Check 'invalid: a machine whose file is invalid is refused whatever --force says (exit 1, the errors named)' ($bCode -eq 1 -and $bOut -match "job: machine 'broken' is invalid: .*Os must be")
        # a class whose only worker is disabled falls back to the dispatcher at once (its Split entry): `test` runs on builder only, and builder is disabled here
        $sg = & $session 'FBK' 'FBK' 'test' $quick @() @{} "$root-off"
        Check 'disabled: the only worker of a class is disabled: the job goes to the dispatcher (its Split entry) at once, exit 0' ((& $finish $sg) -eq 0 -and (@(Get-Content "$root-off\runs.log" -ErrorAction SilentlyContinue)) -contains 'FBK|desktop|exit 0')

        # ---- machines as configuration: `mq machine disable|enable` against a queue that is running (docs/machines.md) ----
        $rm = "$root-mach"
        New-SelfTestRoot $rm @{ mini = $wk; builder = $wb }
        [void]$dynRoots.Add($rm)
        $rlog = { param($d) if (Test-Path "$d\runs.log") { @(Get-Content "$d\runs.log") } else { @() } }
        $waitAt = { param($d, $g) @('powershell.exe', '-NoProfile', '-File', $gate, "$d\$g") }
        # one `mq machine ...` process against a fake root (its machines folder, its jobs dir, its project config), as a session; output kept
        $mqm = {
            param([string]$fake, [string[]]$a)
            $psi = New-Object Diagnostics.ProcessStartInfo $hostExe, (Join-QuotedArgs (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mq, 'machine') + $a))
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.WorkingDirectory = $repo
            foreach ($k in 'MQ_JOURNAL_DIR', 'MQ_REMOTE_RUN') { [void]$psi.EnvironmentVariables.Remove($k) }
            $psi.EnvironmentVariables['MQ_MACHINES'] = $fake; $psi.EnvironmentVariables['MQ_JOBS_DIR'] = "$fake\state"; $psi.EnvironmentVariables['MQ_PROJECT_CONFIG'] = "$fake\project.psd1"
            $p = [Diagnostics.Process]::Start($psi); [void]$started.Add($p)
            [pscustomobject]@{ P = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
        }
        $mqmDone = { param($fake, [string[]]$a) $x = & $mqm $fake $a; $c = & $finish $x 60; @{ Code = $c; Text = ($x.Out.Result + $x.Err.Result) } }

        # 1. a running job on a machine disabled meanwhile finishes; nothing new is admitted there
        $m1 = & $session 'MD1' 'MD1' 'build' (& $waitAt $rm 'go-md1') @() @{} $rm
        Check 'machine disable: the job runs on mini first' (& $until { (& $rlog $rm) -contains 'MD1|mini|start' })
        $dis = & $mqmDone $rm @('disable', 'mini', '--reason', 'selftest drain')
        Check 'machine disable: exit 0, the reason named, the running job counted ("1 job(s) run on mini now")' ($dis.Code -eq 0 -and $dis.Text -match 'disabled mini: selftest drain \(until it is enabled\)' -and $dis.Text -match '1 job\(s\) run on mini now')
        Check 'machine disable: only the three state lines of the file changed (the other keys stay)' ((Get-Content "$rm\machines\mini.psd1" -Raw) -match "Transport = 'fake'; Os = 'macos'; Root = '~/mq'; MaxJobs = 1" -and (Get-Content "$rm\machines\mini.psd1" -Raw) -match "DisabledReason = 'selftest drain'" -and (Test-Path "$rm\machines\mini.psd1.bak"))
        $m2 = & $session 'MD2' 'MD2' 'build' $quick @() @{} $rm
        Check 'machine disable: a new job goes to builder, nothing is admitted on the disabled mini, and the running job is not touched' ((& $finish $m2) -eq 0 -and (& $rlog $rm) -contains 'MD2|builder|exit 0' -and (& $rlog $rm) -notcontains 'MD2|mini|start' -and -not $m1.P.HasExited -and (& $rlog $rm) -notcontains 'MD1|mini|stopped')
        $lst = & $mqmDone $rm @('list')
        Check 'machine list: mini is `disabled: selftest drain`, builder `enabled`' ($lst.Code -eq 0 -and $lst.Text -match 'mini\s.*disabled: selftest drain' -and $lst.Text -match 'builder\s.*\senabled')
        New-Item "$rm\go-md1" -ItemType File | Out-Null
        Check 'machine disable: the running job finishes on mini (exit 0, one ok attempt)' ((& $finish $m1) -eq 0 -and (& $rlog $rm) -contains 'MD1|mini|exit 0' -and (@((& $jrn 'MD1' "$rm\state").attempts) | ForEach-Object { "$($_.machine):$($_.outcome)" }) -join ',' -eq 'mini:ok')
        $ena = & $mqmDone $rm @('enable', 'mini')
        $m3 = & $session 'MD3' 'MD3' 'build' $quick @() @{} $rm
        Check 'machine enable: mini takes jobs again (a build job lands on it); the file has Enabled = $true and no reason' ($ena.Code -eq 0 -and (& $finish $m3) -eq 0 -and (& $rlog $rm) -contains 'MD3|mini|exit 0' -and (Get-Content "$rm\machines\mini.psd1" -Raw) -match 'Enabled = \$true' -and (Get-Content "$rm\machines\mini.psd1" -Raw) -match "DisabledReason = ''")

        # 2. --now: the run is stopped, abandoned (not exit 130), and the job lands on the other machine as a new round
        $n1 = & $session 'MN1' 'MN1' 'build' (& $waitAt $rm 'go-mn1') @() @{} $rm
        Check 'machine disable --now: the job runs on mini first' (& $until { (& $rlog $rm) -contains 'MN1|mini|start' })
        $now1 = & $mqmDone $rm @('disable', 'mini', '--reason', 'selftest now', '--now')
        Check 'machine disable --now: exit 0, it says it stops the job' ($now1.Code -eq 0 -and $now1.Text -match '1 job\(s\) run on mini now: stopping them')
        Check 'machine disable --now: the run on mini is stopped, the same job starts again on builder' ((& $until { (& $rlog $rm) -contains 'MN1|mini|stopped' }) -and (& $until { (& $rlog $rm) -contains 'MN1|builder|start' }))
        New-Item "$rm\go-mn1" -ItemType File | Out-Null
        $mnCode = & $finish $n1
        $jn = & $jrn 'MN1' "$rm\state"
        $an = @($jn.attempts)
        Check 'machine disable --now: the job ends 0 on builder; the first attempt is `abandoned` ("machine disabled: selftest now", no exit code), the second `ok`; one job, outcome ok' ($mnCode -eq 0 -and $an.Count -eq 2 -and $an[0].machine -eq 'mini' -and $an[0].outcome -eq 'abandoned' -and $an[0].reason -eq 'machine disabled: selftest now' -and $null -eq $an[0].exit -and $an[1].machine -eq 'builder' -and $an[1].outcome -eq 'ok' -and $jn.outcome -eq 'ok')
        Check 'machine disable --now: a new round, not a retry: mini was not excluded for a retry and builder ran it once' (((& $rlog $rm) | Where-Object { $_ -like 'MN1|*|start' }).Count -eq 2 -and (@(Get-HeldLeases "$rm\state" 'mini')).Count -eq 0)

        # 3. a class whose only worker is disabled goes to the dispatcher at once (`test` runs on builder only)
        $dsb = & $mqmDone $rm @('disable', 'builder', '--reason', 'selftest fallback')
        $fb = & $session 'MF1' 'MF1' 'test' $quick @() @{} $rm
        Check 'machine disable: the only worker of the class is disabled by the command: the job goes to the dispatcher (its Split entry), exit 0' ($dsb.Code -eq 0 -and (& $finish $fb) -eq 0 -and (& $rlog $rm) -contains 'MF1|desktop|exit 0' -and (& $jrn 'MF1' "$rm\state").placement.machine -eq 'desktop')
        $wt = & $mqmDone $rm @('disable', 'mini', '--reason', 'selftest wait', '--wait', '--timeout', '30')
        Check 'machine disable --wait: nothing runs there, so it returns at once with exit 0 ("drained")' ($wt.Code -eq 0 -and $wt.Text -match 'mini is drained')
        foreach ($en in 'mini', 'builder') { [void](& $mqmDone $rm @('enable', $en)) }

        # 4. --wait returns when the drain ends
        $w1 = & $session 'MW1' 'MW1' 'build' (& $waitAt $rm 'go-mw1') @() @{} $rm
        [void](& $until { (& $rlog $rm) -contains 'MW1|mini|start' })
        $ww = & $mqm $rm @('disable', 'mini', '--reason', 'selftest wait', '--wait', '--timeout', '60')
        Check 'machine disable --wait: it does not return while the job holds mini' ((& $until { (& $mqmDone $rm @('list')).Text -match 'mini\s.*disabled: selftest wait' }) -and -not $ww.P.HasExited)
        New-Item "$rm\go-mw1" -ItemType File | Out-Null
        Check 'machine disable --wait: the job ends, then the command returns 0 saying the machine is drained' ((& $finish $w1) -eq 0 -and (& $finish $ww 90) -eq 0 -and $ww.Out.Result -match 'mini is drained')
        [void](& $mqmDone $rm @('enable', 'mini'))

        # 5. an invalid file reads as disabled; the rest of the queue works
        Set-Content "$rm\machines\broken.psd1" "@{ Transport = 'fake'; Os = 'beos'; Root = 'C:\mq' }"
        $lb = & $mqmDone $rm @('list')
        $ib = & $session 'MI1' 'MI1' 'build' $quick @() @{} $rm
        Check 'invalid: `mq machine list` still exits 0 and shows broken as invalid; a job of the rest of the queue runs on mini (exit 0)' ($lb.Code -eq 0 -and $lb.Text -match 'broken\s.*invalid: .*Os must be' -and (& $finish $ib) -eq 0 -and (& $rlog $rm) -contains 'MI1|mini|exit 0')
        $sb2 = & $session 'MI2' 'MI2' '' @() @('-Status') @{} $rm
        $sbc = & $finish $sb2
        Check 'invalid: -Status lists broken as ABSENT (invalid config) and builder and mini as machines of the queue' ($sbc -eq 0 -and $sb2.Out.Result -match 'broken\s.*ABSENT invalid config:' -and $sb2.Out.Result -match 'mini\s+macos\s+jobs' -and $sb2.Out.Result -match 'builder\s+windows\s+jobs')

        # ---- the dispatcher through its real transport: the wrapper (Dispatcher.Wrapper) and hidden-run.js's marks ----
        # a fake wrapper records its arguments and runs nothing; the dispatcher machine is real (the file dispatcher-real)
        $recorder = "$root\fake-wrapper.cmd"
        Set-Content -Encoding ASCII $recorder "@echo off`r`necho %* > `"$root\wrapper-args.txt`"`r`nexit /b 0"
        $waiter = "$root\fake-wrapper-wait.cmd"
        Set-Content -Encoding ASCII $waiter "@echo off`r`n:w`r`nif exist `"$root\go-wrap`" exit /b 0`r`nping -n 2 127.0.0.1 >nul`r`ngoto w"
        $newReal = {
            param([string]$tag, [string]$wrapperPath, [string]$dispatcherKeys = '')
            $r = "$root-$tag"
            $w = if ($wrapperPath) { "Wrapper = @('$($wrapperPath.Replace("'", "''"))', 'run', '{label}', '--'); " } else { '' }
            New-SelfTestRoot $r @{ builder = $wb } "Dispatcher = @{ Name = 'desktop'; ${w}${dispatcherKeys} }"
            [IO.File]::WriteAllText("$r\dispatcher-real", 'x')
            [void]$dynRoots.Add($r)
            $r
        }
        $localArgs = @('powershell.exe', '-NoProfile', '-Command', 'exit 0')
        $rW = & $newReal 'wrap' $recorder 'Env = @{ Mixed_Case_Var = ''1'' }; '
        Remove-Item "$root\wrapper-args.txt" -ErrorAction SilentlyContinue
        $s = & $session 'HL' 'HL' 'test' $localArgs @('-Local') @{} $rW
        $hcode = & $finish $s
        $hargs = if (Test-Path "$root\wrapper-args.txt") { [IO.File]::ReadAllText("$root\wrapper-args.txt") } else { '' }
        if ($hargs -notmatch '--local "owner asked \(-Local\)" powershell\.exe -NoProfile -Command "exit 0"\s*$') { Write-Host "  the wrapper got: $hargs" }
        Check 'dispatcher wrapper: -Local runs the wrapper with its own arguments ({label} replaced), then hidden-run.js, `--journal <id> --local "owner asked (-Local)"` and the command; the line says FALLBACK' ($hcode -eq 0 -and $hargs -match '^run \"mq job test HL\" -- node ' -and $hargs -match '--local "owner asked \(-Local\)" powershell\.exe -NoProfile -Command "exit 0"\s*$' -and $s.Out.Result -match 'job: FALLBACK to desktop: owner asked \(-Local\)')
        $jhl = & $jrn 'HL' "$rW\state"
        Check 'journal: -Local is placement `owner` on the dispatcher; the journal id is the attempt''s link and goes to hidden-run.js as --journal before --local' ($jhl.placement.kind -eq 'owner' -and $jhl.placement.machine -eq 'desktop' -and @($jhl.attempts)[0].machine -eq 'desktop' -and @(@($jhl.attempts)[0].link)[0] -eq $jhl.id -and $jhl.outcome -eq 'ok' -and $hargs -match "--journal $([regex]::Escape($jhl.id)) --local ")
        # a dispatcher run with -Limit: past it the wrapper's process tree is ended by pid, exit 124, journal outcome `limit` (the fake wrapper waits for a gate file nobody creates: the limit ends it)
        $rWW = & $newReal 'wrapwait' $waiter
        $s = & $session 'HW' 'HW' 'test' $localArgs @('-Local', '-Limit', '2') @{} $rWW
        $hwc = & $finish $s
        $jhw = & $jrn 'HW' "$rWW\state"
        Check 'dispatcher limit: a run that passes -Limit 2 is ended by pid: exit 124, "passed its time limit", journal outcome `limit`' ($hwc -eq 124 -and $s.Out.Result -match 'passed its time limit \(2 s\)' -and $jhw.outcome -eq 'limit' -and $jhw.exit -eq 124)
        # builder unreachable for FallbackSeconds: the dispatcher takes a `window` job as a fallback, and says why
        New-Item "$rW\probe\builder.down" -ItemType File | Out-Null
        Remove-Item "$root\wrapper-args.txt" -ErrorAction SilentlyContinue
        $s = & $session 'HF' 'HF' 'window' $localArgs @() @{ MQ_FALLBACK_SECONDS = 2 } $rW
        $hcode = & $finish $s
        $hargs = if (Test-Path "$root\wrapper-args.txt") { [IO.File]::ReadAllText("$root\wrapper-args.txt") } else { '' }
        Check 'dispatcher marker: a fallback (builder unreachable) passes --local "builder unreachable ..." and prints FALLBACK with the reason' ($hcode -eq 0 -and $hargs -match '--local "builder unreachable' -and $s.Out.Result -match 'job: FALLBACK to desktop: builder unreachable')
        $jhf = & $jrn 'HF' "$rW\state"
        Check 'journal: builder unreachable: placement `fallback` on the dispatcher, "builder unreachable since HH:mm:ss", builder is the preferred machine' ($jhf.placement.kind -eq 'fallback' -and $jhf.placement.machine -eq 'desktop' -and $jhf.placement.preferred -eq 'builder' -and $jhf.placement.reason -match '^builder unreachable since \d\d:\d\d:\d\d$' -and @($jhf.attempts)[0].machine -eq 'desktop')
        # a wrapper that does not exist: the attempt is abandoned, the command never runs (exit 3: nothing else is left)
        $rWN = & $newReal 'nowrap' "$root\no-such-wrapper.cmd"
        $s = & $session 'HN' 'HN' 'test' @('powershell.exe', '-NoProfile', '-Command', "New-Item -ItemType File '$root\hn-ran.txt'") @('-Local') @{} $rWN
        $hn = & $finish $s
        Check 'dispatcher wrapper missing: the attempt is abandoned (exit 3) and says why; the command never ran' ($hn -eq 3 -and $s.Out.Result -match 'no-such-wrapper\.cmd'' was not found' -and -not (Test-Path "$root\hn-ran.txt"))
        # Dispatcher.Required with no wrapper: the job is refused at once (exit 1)
        $rWR = & $newReal 'req' '' 'Required = $true; '
        $s = & $session 'HR' 'HR' 'test' $localArgs @('-Local') @{} $rWR
        Check 'dispatcher Required: no wrapper configured: the job is refused with exit 1, nothing ran' ((& $finish $s) -eq 1 -and $s.Out.Result -match 'Dispatcher\.Required')
        # no machines config readable: a job not pinned to the dispatcher is refused (exit 3, says why), it does not run there
        $nfOut = & $session 'NF' 'NF' 'test' @('powershell.exe', '-NoProfile', '-Command', "New-Item -ItemType File '$root\nf-ran.txt'") @() @{ MQ_MACHINES = "$root\no-such-machines"; MQ_JOBS_DIR = "$root\state-nf"; MQ_PROJECT_CONFIG = "$rW\project.psd1" } '' $true
        Check 'machines config unreadable: a job not pinned to the dispatcher is refused (exit 3, says why), it does not run there' ((& $finish $nfOut) -eq 3 -and $nfOut.Out.Result -match 'cannot read the machines config' -and -not (Test-Path "$root\nf-ran.txt"))

        # ---- dynamic jobs: a fake worker with a capacity; real `mq job` processes ----
        # A root = the worker (the dispatcher is implicit), its probe file (memory free, capacity from the file's MemGb/Threads) and the state folders.
        $newRoot = {
            param([string]$tag, [string]$keys, [int]$memFree)
            $r = "$root-$tag"
            New-SelfTestRoot $r @{ builder = "Os = 'windows'; Root = 'C:\mq'; $keys" } '' @{ builder = ('{"Rustc":"FAKE","FreeGb":100,"CpuPct":0,"Ac":"yes","MemFreeGb":' + $memFree + '}') }
            [void]$dynRoots.Add($r)
            $r
        }
        $logOf = { param($r) if (Test-Path "$r\runs.log") { @(Get-Content "$r\runs.log") } else { @() } }
        $gateOf = { param($r, $f) @('powershell.exe', '-NoProfile', '-File', $gate, "$r\$f") }
        $waitingNow = { param($r, $wt, $pat) $e = & $jrn $wt "$r\state"; [bool]($e -and $e.state -eq 'waiting' -and @($e.wait.machines)[0].why -like $pat) }
        $waitOf = { param($r, $wt, $pat) & $until { & $waitingNow $r $wt $pat } 60 }

        # 5. two dispatchers race for a worker with room for one job (14 GB, 6 kept free, a test job takes 6: room 7, so it is not a whole-machine need): the lock makes the second one see the first one's lease
        & $newRoot 'race' 'MaxJobs = 4; KeepFreeGb = 6; MemGb = 14; Threads = 16; TestThreads = 8' 14 | Out-Null
        $rD = "$root-race"
        $hook = @{ MQ_ADMIT_DELAY_MS = 1500 }
        $sa = & $session 'RA' 'RA' 'test' (& $gateOf $rD 'go5') @() $hook $rD
        $sb2 = & $session 'RB' 'RB' 'test' (& $gateOf $rD 'go5') @() $hook $rD
        $oneWaits = & $until { (@(& $logOf $rD | Where-Object { $_ -match '\|builder\|start$' }).Count -ge 1) -and ((& $waitingNow $rD 'RA' 'full:*') -or (& $waitingNow $rD 'RB' 'full:*')) } 90
        $startsNow = @(& $logOf $rD | Where-Object { $_ -match '\|builder\|start$' })
        $waiterEntry = @((& $jrn 'RA' "$rD\state"), (& $jrn 'RB' "$rD\state")) | Where-Object { $_ -and $_.state -eq 'waiting' } | Select-Object -First 1
        Check 'admission lock: two sessions start together for a worker with room for one: one runs, the other waits with "full: 1 GB free, needs 6" in its journal' ($oneWaits -and $startsNow.Count -eq 1 -and $waiterEntry -and @($waiterEntry.wait.machines)[0].why -eq 'full: 1 GB free, needs 6')
        New-Item "$rD\go5" -ItemType File | Out-Null
        $codes5 = @((& $finish $sa), (& $finish $sb2)); $l5 = @(& $logOf $rD)
        Check "admission lock: runs.log shows the second start after the first exit ($($l5 -join ', '))" (($codes5 -join ',') -eq '0,0' -and $l5.Count -eq 4 -and $l5[0] -match '\|builder\|start$' -and $l5[1] -match '\|builder\|exit 0$' -and $l5[2] -match '\|builder\|start$' -and $l5[3] -match '\|builder\|exit 0$' -and $l5[0].Split('|')[0] -ne $l5[2].Split('|')[0])

        # 6. exclusive drain: a gate waits for the running job, the hold (1 s here) keeps a later small job out, then the gate runs alone and the small job after it
        & $newRoot 'drain' 'MaxJobs = 4; KeepFreeGb = 6; MemGb = 32; Threads = 16; TestThreads = 8' 28 | Out-Null
        $rT = "$root-drain"
        $h1 = @{ MQ_HOLD_SECONDS = 1; MQ_SHORT_SECONDS = 0 }      # (no job is "short": the strict hold; the jump of a short job is section 6b)
        $dA = & $session 'DA' 'DA' 'test' (& $gateOf $rT 'go6a') @() $h1 $rT
        Check 'exclusive drain: the first test job runs on builder' (& $until { (& $logOf $rT) -contains 'DA|builder|start' })
        $dG = & $session 'DG' 'DG' 'gate' (& $gateOf $rT 'go6g') @() $h1 $rT
        Check 'exclusive drain: the gate waits with "waits for the machine to empty"' (& $waitOf $rT 'DG' 'waits for the machine to empty')
        [void](& $until { $tg = @(Get-Tickets "$rT\state" | Where-Object { $_.Worktree -eq 'DG' }); $tg.Count -eq 1 -and ((([DateTime]::UtcNow.Ticks - [long]$tg[0].Time) / 1e7) -ge 2.5) })      # the gate has waited past the hold
        $dS = & $session 'DS' 'DS' 'test' $quick @() $h1 $rT
        Check 'exclusive drain: a later small ticket, though it would fit, waits with "held for gate"' ((& $waitOf $rT 'DS' 'held for gate') -and @(& $logOf $rT) -notcontains 'DS|builder|start')
        New-Item "$rT\go6a" -ItemType File | Out-Null
        $gateRan = & $until { (& $logOf $rT) -contains 'DG|builder|start' }
        Check 'exclusive drain: the first job ends, the gate runs alone: the small ticket waits with "exclusive job there" and has not started' ($gateRan -and (& $waitOf $rT 'DS' 'exclusive job there') -and @(& $logOf $rT) -notcontains 'DS|builder|start')
        New-Item "$rT\go6g" -ItemType File | Out-Null
        $codes6 = @((& $finish $dA), (& $finish $dG), (& $finish $dS)); $l6 = @(& $logOf $rT)
        Check "exclusive drain: A, then the gate alone, then the small job ($($l6 -join ', '))" (($codes6 -join ',') -eq '0,0,0' -and ($l6 -join ',') -eq 'DA|builder|start,DA|builder|exit 0,DG|builder|start,DG|builder|exit 0,DS|builder|start,DS|builder|exit 0')

        # 6b. a short job goes before a held gate: the same line-up with the default short-job limit, the small job (median under 120 s) runs first, inside the gate's budget
        & $newRoot 'jump' 'MaxJobs = 4; KeepFreeGb = 6; MemGb = 32; Threads = 16; TestThreads = 8' 28 | Out-Null
        $rU = "$root-jump"
        $h2 = @{ MQ_HOLD_SECONDS = 1; MQ_SHORT_SECONDS = 100000 }      # (every job is "short" here, whatever the journal's measured times say: the jump itself is under test)
        $uA = & $session 'UA' 'UA' 'test' (& $gateOf $rU 'go6ua') @() $h2 $rU
        Check 'short jump: the first test job runs on builder' (& $until { (& $logOf $rU) -contains 'UA|builder|start' })
        $uG = & $session 'UG' 'UG' 'gate' (& $gateOf $rU 'go6ug') @() $h2 $rU
        Check 'short jump: the gate waits with "waits for the machine to empty"' (& $waitOf $rU 'UG' 'waits for the machine to empty')
        [void](& $until { $tg = @(Get-Tickets "$rU\state" | Where-Object { $_.Worktree -eq 'UG' }); $tg.Count -eq 1 -and ((([DateTime]::UtcNow.Ticks - [long]$tg[0].Time) / 1e7) -ge 2.5) })
        $uS = & $session 'US' 'US' 'test' $quick @() $h2 $rU
        Check 'short jump: the later small job runs before the held gate, beside the first job, and the jump is on the gate''s account' (((& $finish $uS) -eq 0) -and (& $logOf $rU) -contains 'US|builder|exit 0' -and (& $logOf $rU) -notcontains 'UG|builder|start' -and (@((Read-Jumps "$rU\state" 'builder').Values) | Measure-Object -Sum).Sum -gt 0)
        New-Item "$rU\go6ua" -ItemType File | Out-Null; New-Item "$rU\go6ug" -ItemType File | Out-Null
        Check 'short jump: then the first job ends and the gate runs (exit 0)' (((& $finish $uA) -eq 0) -and ((& $finish $uG) -eq 0) -and (& $logOf $rU) -contains 'UG|builder|exit 0')

        # 7. a session killed by pid mid-run frees its reservation: the waiting session starts
        & $newRoot 'kill' 'MaxJobs = 4; KeepFreeGb = 6; MemGb = 14; Threads = 16; TestThreads = 8' 14 | Out-Null
        $rK = "$root-kill"
        $kA = & $session 'KA' 'KA' 'test' (& $gateOf $rK 'never') @() @{} $rK
        Check 'killed holder: the first session runs' (& $until { (& $logOf $rK) -contains 'KA|builder|start' })
        $kB = & $session 'KB' 'KB' 'test' $quick @() @{} $rK
        Check 'killed holder: the second session waits with "full: 1 GB free, needs 6"' (& $waitOf $rK 'KB' 'full: 1 GB free, needs 6')
        & taskkill.exe /PID $kA.P.Id /T /F 2>&1 | Out-Null
        Check 'killed holder: the first session killed by pid, the OS frees its lease, the waiting session starts and ends' ((& $until { (& $logOf $rK) -contains 'KB|builder|exit 0' } 60) -and (& $finish $kB) -eq 0)

        # 8. thread caps: the attempt gets its thread share, the machine's TestThreads caps the test threads; the journal keeps the need, the room and the threads
        & $newRoot 'cap8' 'MaxJobs = 4; KeepFreeGb = 6; MemGb = 32; Threads = 16; TestThreads = 8' 28 | Out-Null
        & $newRoot 'cap4' 'MaxJobs = 4; KeepFreeGb = 6; MemGb = 32; Threads = 16; TestThreads = 4' 28 | Out-Null
        $rTc8 = "$root-cap8"; $rTc4 = "$root-cap4"
        $envCmd = { param($f) @('powershell.exe', '-NoProfile', '-Command', "[IO.File]::WriteAllText('$f', `$env:CARGO_BUILD_JOBS + '/' + `$env:RUST_TEST_THREADS)") }
        $t1 = & $session 'TH1' 'TH1' 'test' (& $envCmd "$rTc8\env1.txt") @() @{} $rTc8
        $t2 = & $session 'TH2' 'TH2' 'test' (& $envCmd "$rTc4\env2.txt") @() @{} $rTc4
        $t3 = & $session 'TH3' 'TH3' 'gate' (& $envCmd "$rTc8\env3.txt") @() @{} $rTc8
        $tc = @((& $finish $t1), (& $finish $t2), (& $finish $t3))
        $tv = @("$rTc8\env1.txt", "$rTc4\env2.txt", "$rTc8\env3.txt" | ForEach-Object { if (Test-Path $_) { ([IO.File]::ReadAllText($_)).Trim() } else { '' } })
        Check "thread caps: a test job on the 16-CPU fake worker gets CARGO_BUILD_JOBS/RUST_TEST_THREADS 8/8, with TestThreads = 4 it gets 8/4, the gate gets 16/8 ($($tv -join ' '))" (($tc -join ',') -eq '0,0,0' -and ($tv -join ' ') -eq '8/8 8/4 16/8')
        $j1 = & $jrn 'TH1' "$rTc8\state"
        Check 'journal: the job records its need (6 GB, 8 threads), the worker''s room before it (22 GB, 16 threads, 0 of 4 jobs, 28 GB free), the attempt''s threads; the schema is job-journal/1' ($j1.schema -eq 'job-journal/1' -and $j1.placement.need.memGb -eq 6 -and $j1.placement.need.threads -eq 8 -and $j1.placement.need.exclusive -eq $false -and $j1.placement.room.memGb -eq 22 -and $j1.placement.room.threads -eq 16 -and $j1.placement.room.jobs -eq 0 -and $j1.placement.room.cap -eq 4 -and $j1.placement.room.memFreeGb -eq 28 -and @($j1.attempts)[0].threads -eq 8)
        $j3 = & $jrn 'TH3' "$rTc8\state"
        Check 'journal: the gate''s need is exclusive, 16 threads' ($j3.placement.need.exclusive -eq $true -and $j3.placement.need.threads -eq 16 -and @($j3.attempts)[0].threads -eq 16)

        # 9. -Status: the machines with their states and rooms
        $st2 = & $session 'ST2' 'ST2' '' @() @('-Status') @{} $rTc8
        $stc = & $finish $st2; $so2 = $st2.Out.Result
        Check 'status: -Status prints builder with jobs 0/4, the memory and thread room' ($stc -eq 0 -and $so2 -match 'builder\s+windows\s+jobs 0/4\s+mem 22 GB room\s+threads 16/16')
        $st3 = & $session 'ST3' 'ST3' '' @() @('-Status') @{} "$root-off"
        $stc3 = & $finish $st3; $so3 = $st3.Out.Result
        Check 'status: a disabled machine is listed as ABSENT with its reason, an invalid one with its errors (and neither is probed)' ($stc3 -eq 0 -and $so3 -match 'builder\s+windows\s+ABSENT disabled: moved to another desk' -and $so3 -match 'broken\s+.*ABSENT invalid config:')

        # 10. learned reservations, live correction and the admission gates (its own file; it runs in this scope)
        . (Join-Path $PSScriptRoot 'job-selftest-learned.ps1')
    } catch {
        # a terminating error in a section (a null index in a check's expression, a missing function) ends the sections after it: that is a failure, never a pass
        Write-Host "FAIL the self test stopped on an error: $($_.Exception.Message) ($($_.InvocationInfo.ScriptName):$($_.InvocationInfo.ScriptLineNumber)); the checks after it did not run"
        $script:ckFail++; $script:ckTotal++
    } finally {
        foreach ($p in $started) { try { if (-not $p.HasExited) { & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null } } catch { } }
        Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
        foreach ($r in $dynRoots) { Remove-Item -Recurse -Force $r -ErrorAction SilentlyContinue }
    }
    Write-Host ("job self test: {0} checks, {1} failed" -f $script:ckTotal, $script:ckFail)
    $script:ckFail
}
