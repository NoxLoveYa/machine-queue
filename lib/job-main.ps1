# The job CLI: `mq job ...` is Invoke-JobMain (docs/scheduler.md, docs/journal.md). It picks a machine for a command, holds a slot there and runs it through
# `mq remote` (a worker) or through the dispatcher wrapper and lib/hidden-run.js (this controller).
#   mq job -- cargo test -p core                  # class from the command (the project's Classify rules, the presets, the ranking's DefaultClass)
#   mq job -Class build -- make all               # class given (ignored for a class a rule forces)
#   mq job -Local -- <command>                    # the dispatcher machine only (this controller): the way in for a wrapper that holds its own slot
#   mq job -Plan -- <command>                     # class, machines and the command per machine; nothing runs
#   mq job -Status                                # machines (state, probe, busy flag, jobs and room, a hold), the leases held, the queue
#   mq job -Prune [-Apply]                        # remote worktree folders of worktrees that are gone, and the disk budget (lists first); with -Apply also `git gc --auto` in repo.git
#                                                 #   (the automatic prune after a job, lib/job-prune.ps1, starts `-Prune -Apply -Auto -Machine <m>` detached: -Auto is that child's, not for hand use)
#   mq job -SelfTest                              # a queue with fake machines, no network (refused on the dispatcher machine without -Local; a worker runs it:
#                                                 #   mq job -Machine <worker> -- bin\mq.cmd job -SelfTest)
#   mq job -History [-Machine m] [-Class c]       # where the last 100 finished jobs ran (the job journal: jobs, busy time, fallbacks, failures per machine and class)
#   mq job -History -Needs [-Machine m] [-Class c]  # the peak memory per class and machine (p90) against the Needs table, "raise to N GB" where needed; writes nothing
#   -Machine a,b: only these machines (a job pinned to a machine that is disabled is refused, exit 1; --force runs it there anyway, with a warning line; a machine whose
#   file is invalid is refused whatever --force says).  -Group <id>: tickets of one check share a turn.  -Poll <ms>: queue poll (default 1000).
#   -Parent <id>: the journal id of the group this job belongs to.  -Worktree <name>, -Name <n>: the folder name on the workers, and the fake machines' run name.
#   -FailFirst: this run is a fail-first proof (new tests against the old code): its failure is expected. The journal entry gets `expect: "fail"`; the outcome stays as it is.
#   -Limit <s>: time limit of an attempt, counted from the command's start (default: the class's row of the limits file, else max(3 x the class median + 120 s, 2 x the cold
#   build there)). A run on the dispatcher has one too: -Limit, else the class's row of the limits file, else the formula for the dispatcher's entry, else the limits file's
#   `Dispatcher` (3600 s); past it the run's whole process tree is ended (exit 124), and so it is when its tree used no CPU for the hang rule's window (the class's `Idle`).
# Exit code: the command's; 124 = the attempt's time limit ran out or its command was hung (no CPU for the window): a failure, never retried; 130 = stopped by hand
# (mq remote -Stop), never retried; 3 = infrastructure (every capable machine dropped the job, or none exists or can ever take it, or the machine it is pinned to stayed
# unreachable for 10 minutes, or an attempt gave no result); 1 = refused or bad use; 2 = -SelfTest refused, -Seed, or an -Auto given by hand. Remote attempts report through `mq remote -ResultFile`: only an
# attempt the infrastructure ended (infra = true) moves to the next machine, a command that exits 3 itself is a result.
# (No param block: Windows PowerShell 5.1 reads `--` and a command's own `-p` as parameter names, so the arguments are parsed by hand, by Invoke-JobMain.)
#
# Dot-source this file for Invoke-JobMain (it returns the exit code and writes with Write-Host); bin/mq.ps1 does.

. (Join-Path $PSScriptRoot 'config.ps1')
. (Join-Path $PSScriptRoot 'machines.ps1')
. (Join-Path $PSScriptRoot 'remote-lib.ps1')
. (Join-Path $PSScriptRoot 'job-lib.ps1')
. (Join-Path $PSScriptRoot 'job-limits.ps1')
. (Join-Path $PSScriptRoot 'job-queue.ps1')
. (Join-Path $PSScriptRoot 'desktop.ps1')
. (Join-Path $PSScriptRoot 'gpu-load.ps1')
. (Join-Path $PSScriptRoot 'job-journal.ps1')
. (Join-Path $PSScriptRoot 'job-journal-history.ps1')
. (Join-Path $PSScriptRoot 'job-needs.ps1')
. (Join-Path $PSScriptRoot 'job-object.ps1')
. (Join-Path $PSScriptRoot 'job-prune.ps1')
. (Join-Path $PSScriptRoot 'clean.ps1')

$script:JobMainRoot = Split-Path -Parent $PSScriptRoot      # the repo folder: bin\mq.ps1 and lib\hidden-run.js are found from it
$script:JobWorktreeName = ''                                  # the name Add-JobHistory writes

function Write-JobLine([string]$text) { Write-Host $text }
function Write-JobError([string]$text) { Write-Host "job: $text" }

# ---- the arguments ----
# The switches of `mq job` as an ordered table (Error = the text of the first bad one). The switches come before `--` (or before the first word that is not a switch), the
# command after it.
function ConvertFrom-JobArgs([string[]]$a) {
    $o = [ordered]@{
        Class = ''; Local = $false; Status = $false; Prune = $false; Apply = $false; Auto = $false; SelfTest = $false; Plan = $false; History = $false; Needs = $false; FailFirst = $false; Seed = $false
        Force = $false; Parent = ''; Fake = ''; Worktree = ''; Limit = 0; Name = ''; PollMs = 1000; Group = ''; Machines = @(); Command = @(); Error = ''
    }
    $a = @($a)
    for ($i = 0; $i -lt $a.Count -and -not $o.Error; $i++) {
        $x = "$($a[$i])"
        $value = { param($what) if ($i + 1 -ge $a.Count) { $o.Error = "$what wants a value"; $null } else { "$($a[$i + 1])" } }
        switch -Regex ($x) {
            '^-Class$' { $v = & $value '-Class'; if ($null -ne $v) { $o.Class = $v; $i++ } }
            '^-Local$' { $o.Local = $true }
            '^-Status$' { $o.Status = $true }
            '^-Prune$' { $o.Prune = $true }
            '^-Apply$' { $o.Apply = $true }
            '^-Auto$' { $o.Auto = $true }
            '^-SelfTest$' { $o.SelfTest = $true }
            '^-Plan$' { $o.Plan = $true }
            '^-History$' { $o.History = $true }
            '^-Needs$' { $o.Needs = $true }
            '^-Seed$' { $o.Seed = $true }
            '^-FailFirst$' { $o.FailFirst = $true }
            '^(--force|-Force)$' { $o.Force = $true }
            '^-Parent$' { $v = & $value '-Parent'; if ($null -ne $v) { $o.Parent = $v; $i++ } }
            '^-Fake$' { $v = & $value '-Fake'; if ($null -ne $v) { $o.Fake = $v; $i++ } }
            '^-Worktree$' { $v = & $value '-Worktree'; if ($null -ne $v) { $o.Worktree = ($v -replace '[^A-Za-z0-9._-]', '_'); $i++ } }
            '^-Name$' { $v = & $value '-Name'; if ($null -ne $v) { $o.Name = $v; $i++ } }
            '^-Group$' { $v = & $value '-Group'; if ($null -ne $v) { $o.Group = $v; $i++ } }
            '^-Limit$' {
                $v = & $value '-Limit'
                if ($null -ne $v) { if ($v -match '^\d+$') { $o.Limit = [int]$v; $i++ } else { $o.Error = "-Limit wants a number of seconds, got '$v'" } }
            }
            '^-Poll$' {
                $v = & $value '-Poll'
                if ($null -ne $v) { if ($v -match '^\d+$') { $o.PollMs = [int]$v; $i++ } else { $o.Error = "-Poll wants a number of milliseconds, got '$v'" } }
            }
            '^-Machine$' { $v = & $value '-Machine'; if ($null -ne $v) { $o.Machines += @($v -split ',' | Where-Object { $_ }); $i++ } }
            '^--$' { $o.Command = @($a | Select-Object -Skip ($i + 1) | ForEach-Object { "$_" }); $i = $a.Count }
            default {
                if ($x.StartsWith('-')) { $o.Error = "unknown switch $x" }
                else { $o.Command = @($a | Select-Object -Skip $i | ForEach-Object { "$_" }); $i = $a.Count }
            }
        }
    }
    $o
}

# ---- machines as the queue sees them ----
# The machines of a run: the workers (Get-MachinesConfig's objects, the disabled and invalid ones too: the queue treats them as absent), then the dispatcher. $Pinned: the
# names of -Machine; a pinned machine that is disabled and let through by --force reads as enabled (a copy: the config's object is not changed).
function Set-MachineForced($m) {
    $c = New-Object psobject
    foreach ($p in $m.PSObject.Properties) { $c | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value }
    $c.Enabled = $true; $c.State = 'enabled'; $c.Why = ''; $c.Until = $null
    $c
}
function Get-JobMachines($cfg, $dispatcher, [string[]]$only = @(), [bool]$force = $false) {
    $list = @()
    foreach ($n in @($cfg.Machines.Keys)) {
        $m = $cfg.Machines[$n]
        if ($force -and $only -contains $n -and $m.State -eq 'disabled') { $m = Set-MachineForced $m }
        $list += $m
    }
    $list += $dispatcher
    if ($only.Count) { $list = @($list | Where-Object { $only -contains $_.Name }) }
    $list
}

# ---- the measured run time per class and machine (the wait estimate of a split reads it) ----
# From the job journal's finished jobs, cached 60 s per run; never throws: no journal = an empty table, and the ranking's `Run` stands in.
function Get-JobRunDurations($S) {
    if ($S.DurSw -and $S.DurSw.Elapsed.TotalSeconds -lt 60) { return $S.DurTable }
    try { $S.DurTable = Get-JournalRunStats (Select-JournalWindow (Read-JournalEntries)) (Get-KindRules $S.Limits) } catch { $S.DurTable = @{} }
    $S.DurSw = [Diagnostics.Stopwatch]::StartNew()
    $S.DurTable
}
function Add-JobHistory([string]$d, [string]$class, [string]$machine, [double]$sec, $code, [bool]$abandoned) {
    try { Add-Content -Path (Join-Path $d 'history.csv') -Value ("{0},{1},{2},{3:N1},{4},{5},{6}" -f (Get-Date).ToString('s'), $class, $machine, $sec, $code, $abandoned, $script:JobWorktreeName) } catch { }
}

# ---- probe of one machine (cached for all sessions by Get-ProbeCached) ----
function Invoke-RealProbe($S, $m) {
    $rm = $null
    try { $rm = Resolve-Machine $S.Setup.Machines $m.Name } catch { return [pscustomobject]@{ Ok = $false; Error = $_.Exception.Message } }
    # a worker's SSH stalls now and then: the probe is tried twice before the machine counts as unreachable
    $r = Invoke-AgentRetry $rm 'probe' (Get-ProbeVars $rm $S.Toolchain) 60 2 2
    if ($r.Code -ne 0) { return [pscustomobject]@{ Ok = $false; Error = "exit $($r.Code) $($r.Err.Trim())" } }
    $kv = Read-ProbeOutput $r.Out
    [pscustomobject]@{ Ok = $true; Rustc = $kv.rustc; FreeGb = $kv.free_gb; MemFreeGb = $kv.mem_free_gb; CpuPct = $kv.cpu_pct; Busy = $kv.busy; Ac = $kv.ac; Runners = $kv.runners; Heavy = $kv.heavy; HeavyHeap = $kv.heavy_heap; HeavyCpu = $kv.heavy_cpu; Host = $kv.host; MemTotalGb = $kv.mem_total_gb; Cpus = $kv.cpus
        CommitFreeGb = $kv.commit_free_gb; CommitLimitGb = $kv.commit_limit_gb; CommitGrowable = $kv.commit_growable; MemPressure = $kv.mem_pressure; Runs = @(Read-ProbeRuns $r.Out) }
}
function Get-JobProbe($S, $m) {
    switch ($m.Transport) {
        'self' { return [pscustomobject]@{ Ok = $true; Rustc = $S.ToolchainId; FreeGb = ''; MemFreeGb = ''; CpuPct = ''; Busy = 'none'; Ac = 'yes'; Runners = ''; Heavy = ''; Host = $env:COMPUTERNAME } }
        'fake' { return (Get-FakeProbe $S.Fake $m) }
        default { return (Get-ProbeCached $S.Dir $m $S.Ranking ({ param($mm) Invoke-RealProbe $S $mm }.GetNewClosure()) -channel "$($S.Toolchain)") }
    }
}

# ---- the dispatcher: this controller's one slot ----
# Why the command runs on the dispatcher (a monitor shows a job as a fallback instead of "should run on another machine" when its command line carries `--local "<reason>"`;
# hidden-run.js strips the pair). Always contains a space, never a quote.
function Get-DispatcherReason($S, [string]$class) {
    $dn = $S.DispatcherName
    if ($S.Local) { return 'owner asked (-Local)' }
    if (-not (Test-FallbackEntry $class $dn $S.Ranking)) { return "class $class runs on $dn only" }
    $parts = @()
    foreach ($n in @($S.Ranking.Classes[$class].Keys | Sort-Object)) {
        if ($n -eq $dn -or (Test-FallbackEntry $class $n $S.Ranking)) { continue }
        $when = ''
        $mm = $S.Machines | Where-Object { $_.Name -eq $n } | Select-Object -First 1
        if ($mm) {
            $p = Get-JobProbe $S $mm
            if ($p -and $p.PSObject.Properties['DownSince'] -and "$($p.DownSince)" -match '^[1-9]\d*$') { $when = ' since ' + ([DateTime]::new([long]"$($p.DownSince)", [DateTimeKind]::Utc).ToLocalTime().ToString('HH:mm:ss')) }
        }
        $parts += "$n unreachable$when"
    }
    if ($parts.Count) { $parts -join ', ' } else { 'no other machine of the class' }
}
# The command line of a run on the dispatcher: @{ Exe; Args } or $null when there is nothing to run it with. The wrapper (Dispatcher.Wrapper: a program and its leading
# arguments; `{label}` in it is replaced by $label) holds the controller's slot; what it wraps is `<Node> lib/hidden-run.js [--journal id] --local <reason> <command>`
# (Node: the program that runs hidden-run.js, default `node`). Without a wrapper hidden-run.js runs under Node alone.
function Get-DispatcherRunLine($Ranking, [string[]]$cmd, [string]$label, [string]$reason, [string]$journalId = '') {
    $d = Get-DispatcherInfo $Ranking
    $wrapper = @($d.Wrapper | Where-Object { "$_" } | ForEach-Object { "$_".Replace('{label}', $label) })
    $node = if ("$($d.Node)") { "$($d.Node)" } else { 'node' }
    $hidden = Join-Path $PSScriptRoot 'hidden-run.js'
    $jargs = @(); if ($journalId) { $jargs = @('--journal', $journalId) }
    $inner = @($node, $hidden) + $jargs + @('--local', $reason) + @($cmd)
    if ($wrapper.Count) { return @{ Exe = $wrapper[0]; Args = @($wrapper | Select-Object -Skip 1) + $inner; Wrapped = $true } }
    @{ Exe = $node; Args = @($hidden) + $jargs + @('--local', $reason) + @($cmd); Wrapped = $false }
}
# $limit: seconds the run may last (0 = none; the queue always gives one: Get-DispatcherLimit): past it the run's whole process tree is ended and the result is @{ Code = 124; Limit = $true;
# Reason } (the same exit and outcome `limit` as a remote attempt that hit its time limit). $idle (@{ Seconds; CpuSeconds }): the hang rule, the same result when the run's tree used
# less CPU than that in that many seconds in a row. The run is started inside the job object `mq job` holds, so it ends with `mq job`. Otherwise the exit code of the run, or $null
# (nothing to run it with: the attempt is abandoned).
function Invoke-DispatcherRun($S, [string[]]$cmd, [string]$label, [string]$reason, [string]$journalId = '', [string]$word = 'FALLBACK', [int]$limit = 0, $idle = $null) {
    Set-Location $S.Top
    $reason = ($reason -replace '"', "'"); if ($reason -notmatch ' ') { $reason += " ($($S.DispatcherName))" }
    $line = Get-DispatcherRunLine $S.Ranking $cmd $label $reason $journalId
    $d = Get-DispatcherInfo $S.Ranking
    if ([bool]$d.Required -and -not $line.Wrapped) {
        Write-JobLine "job: the project requires a dispatcher wrapper (Dispatcher.Required) and none is configured: the command was NOT run"
        return $null
    }
    if (-not (Get-Command $line.Exe -ErrorAction SilentlyContinue)) {
        Write-JobLine "job: '$($line.Exe)' was not found (the dispatcher's $(if ($line.Wrapped) { 'Wrapper' } else { 'Node' })): the command was NOT run"
        return $null
    }
    Write-JobLine "job: $word to $($S.DispatcherName): $reason"
    # The dispatcher's `Env` is set in this process for the run (the mixed case of a name is kept: a wrapper may delete only the exact key) and put back afterwards.
    $saved = @{}
    foreach ($k in @($d.Env.Keys)) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, "$($d.Env[$k])") }
    try {
        # quoted only where the text needs it (a space, a quote, empty), as a native call from PowerShell does: a monitor reads `--local "<reason>"` from this command line
        $argLine = (@($line.Args) | ForEach-Object { if ("$_" -eq '' -or "$_" -match '[\s"]') { '"' + ("$_" -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' } else { "$_" } }) -join ' '
        # a run held by a wrapper: hidden-run.js writes this file when the wrapper's command starts, and only then does the hang rule count (the wrapper's wait for a shared slot is no hang)
        $started = ''
        $runVars = @{ MQ_PROJECT = "$($S.Project.Name)"; MQ_DISPATCHER = "$($S.DispatcherName)" }
        if ($line.Wrapped) { $started = Join-Path ([IO.Path]::GetTempPath()) "mq-started-$PID-$([guid]::NewGuid().ToString('N')).flag"; $runVars.MQ_STARTED_FILE = $started }
        $p = Start-HeldProcess $line.Exe $argLine $runVars
        # test hook: holds the job here for N ms, so a program that ends at once has ended before anything reads its handle (the window of the old Start-Process race, widened on purpose)
        if ("$env:MQ_JOB_START_DELAY_MS" -match '^\d+$') { Start-Sleep -Milliseconds ([int]$env:MQ_JOB_START_DELAY_MS) }
        # every run is bounded: the time limit (the caller always gives one) and the hang rule (no CPU in the whole job for the idle window), both counted by a Stopwatch
        $end = Wait-HeldProcess $p $limit $idle $started
        if ($end.Kind -eq 'limit') {
            Write-JobLine "job: the run on $($S.DispatcherName) passed its time limit ($limit s): ending the wrapper's run (pid $($p.Id)) and its processes"
            Stop-JobHoldProcesses $p
            [void]$p.WaitForExit(15000)
            return @{ Code = 124; Limit = $true; Reason = "time limit $limit s" }
        }
        if ($end.Kind -eq 'hung') {
            Write-JobLine "job: the run on $($S.DispatcherName) is hung ($($end.Reason)): ending the wrapper's run (pid $($p.Id)) and its processes"
            Stop-JobHoldProcesses $p
            [void]$p.WaitForExit(15000)
            return @{ Code = 124; Limit = $true; Reason = "$($end.Reason)" }
        }
        return $p.ExitCode
    } finally {
        foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
        if ($started) { Remove-Item -LiteralPath $started -ErrorAction SilentlyContinue }
    }
}
# Starts a program for `mq job` inside the job object this process holds (lib/job-object.ps1): it ends with `mq job` however `mq job` ends. Never Start-Process -PassThru:
# Windows PowerShell 5.1 opens the handle of the Start-Process result after the start, so a program that ends at once leaves ExitCode empty (the job read as exit 3, infra, and
# was retried); the Process returned here has its handle from before the program ran. The program's output goes to this console (no window of its own).
function Start-HeldProcess([string]$exe, [string]$argLine, [hashtable]$vars = @{}) {
    # with a job object the program is started suspended, put in the job and then resumed (Start-JobHoldProcess: not even its first child is outside the job, and the job's type is
    # compiled before the first start); without one (Constrained language, no job object) it is a plain Process.Start and the callers end its tree with taskkill
    $held = Start-JobHoldProcess $exe $argLine $vars
    if ($held) { return $held }
    $psi = New-Object Diagnostics.ProcessStartInfo $exe, $argLine
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    foreach ($k in $vars.Keys) { $psi.EnvironmentVariables["$k"] = "$($vars[$k])" }
    [Diagnostics.Process]::Start($psi)
}
# Waits for $p, at most $limit seconds (0 = no limit) and, when $idle (@{ Seconds; CpuSeconds }, Seconds 0 = off) says so, until the job object's CPU has moved less than
# CpuSeconds in Seconds in a row: the hang rule of the remote runner, here for a run on this controller. Output is not progress, only CPU. Without a job object (none could be
# made) the hang rule is off and only the limit counts. Returns @{ Kind = 'exited' | 'limit' | 'hung'; Reason }. Never waits without a bound the caller did not give.
function Wait-HeldProcess([Diagnostics.Process]$p, [int]$limit = 0, $idle = $null, [string]$startedFile = '') {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $idleSec = if ($idle) { [int]$idle.Seconds } else { 0 }
    $idleMs = if ($idle) { [double]$idle.CpuSeconds * 1000 } else { 0 }
    $markT = 0.0; $markCpu = Get-JobHoldCpuMs
    # $startedFile (a run a dispatcher wrapper holds: the wrapper may wait for a shared slot with no CPU, which is no hang): the hang rule is off until that file exists (hidden-run.js
    # writes it when the wrapper's command starts), and its window starts then. A wrapper that never signals leaves only the time limit.
    $armed = -not $startedFile
    while (-not $p.WaitForExit(500)) {
        $t = $sw.Elapsed.TotalSeconds
        if ($limit -gt 0 -and $t -ge $limit) { return @{ Kind = 'limit'; Reason = "time limit $limit s" } }
        if (-not $armed) {
            if (-not (Test-Path -LiteralPath $startedFile)) { continue }
            $armed = $true; $markT = $t; $markCpu = Get-JobHoldCpuMs
        }
        if ($idleSec -gt 0 -and $markCpu -ge 0) {
            $cpu = Get-JobHoldCpuMs
            if ($cpu -lt 0) { continue }
            if ($cpu - $markCpu -ge $idleMs) { $markT = $t; $markCpu = $cpu }
            elseif ($t - $markT -ge $idleSec) { return @{ Kind = 'hung'; Reason = "hung: no CPU for $([int]($t - $markT)) s (tree: $(Get-JobHoldActive) processes)" } }
        }
    }
    @{ Kind = 'exited'; Reason = '' }
}

# ---- one attempt on one machine ----
# One `mq remote` call; its result file says whether the infrastructure ended the attempt. No result file = the call itself died. The call is a child process inside
# the job object `mq job` holds (it ends with `mq job`) and lasts at most $boundSec seconds (0 = no bound: only for a caller that has one of its own): past it the child's
# whole tree is ended and the answer is @{ TimedOut = $true; Code = 124; Res = $null }.
function Invoke-RemoteScript([string[]]$a, [string]$rf, [string]$exe = '', [int]$boundSec = 0) {
    if (-not $exe) { $exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName }
    Remove-Item -LiteralPath $rf -ErrorAction SilentlyContinue
    $p = Start-HeldProcess $exe (Join-QuotedArgs $a)
    $timedOut = $false
    if ($boundSec -gt 0) {
        if (-not $p.WaitForExit($boundSec * 1000)) { $timedOut = $true; Stop-JobHoldProcesses $p; [void]$p.WaitForExit(15000) }
    } else { $p.WaitForExit() }
    $code = if ($timedOut) { 124 } else { $p.ExitCode }
    $res = if ($timedOut) { $null } else { Read-JsonFile $rf }
    Remove-Item -LiteralPath $rf -ErrorAction SilentlyContinue
    [pscustomobject]@{ Code = $code; Res = $res; TimedOut = $timedOut }
}
# The longest an attempt's `mq remote` may last: the run's own limit (the class's, or 6 h where there is none: a limit-less run still ends), the waits before it (the
# worktree lock and a slot, 600 s each, prepare, the pushes, the start: 1800 s all told), the poll it may lose (-Lost) and a margin. `mq remote` ends itself well inside
# this; the bound is for the one that does not (a hung child, a stalled ssh the keep-alive misses). $S.RemoteBound is the tests' override.
function Get-RemoteAttemptBound($S, [int]$limit, [int]$lost) {
    if ($S.ContainsKey('RemoteBound') -and [int]$S.RemoteBound -gt 0) { return [int]$S.RemoteBound }
    $run = if ($limit -gt 0) { $limit } else { 21600 }
    $run + 1800 + $(if ($lost -gt 0) { $lost } else { 60 }) + 120
}
# An attempt whose `mq remote` outlived its bound was ended (its tree is gone): the run it started may still be on the machine, so it is stopped there too (-Stop -Internal: the
# queue's own stop, infrastructure; bounded as well), and the attempt is abandoned with the reason: the queue moves the job on or tries again, within its own limits.
function Stop-TimedOutAttempt($S, $m, $ra, [string]$rf, [string]$runId, [int]$bound) {
    Write-JobLine "job: $($m.Name): mq remote did not end within $bound s: ended it; stopping run $runId on the machine"
    $stopped = 'stopped'
    $sb = if ($S.ContainsKey('StopBound') -and [int]$S.StopBound -gt 0) { [int]$S.StopBound } else { 180 }
    try {
        $st = Invoke-RemoteScript (@($ra.Base) + @('-Stop', $runId, '-Internal')) $rf $S.Exe $sb
        if ($st.PSObject.Properties['TimedOut'] -and $st.TimedOut) { $stopped = "the stop did not end within $sb s either" } elseif ($st.Code -ne 0) { $stopped = "the stop failed (exit $($st.Code))" }
    } catch { $stopped = "the stop failed ($(Format-MqOneLine $_.Exception.Message))" }
    @{ Code = 3; Abandoned = $true; Reason = "mq remote did not end within $bound s (ended; run ${runId}: $stopped)" }
}
# The arguments of `mq remote` for one attempt (after the host program): @{ Base; Flags; All }. -Journal <id>: the job's journal entry is ours, remote writes none; -RunId: the
# run id the entry's attempt already names (it is the link). --force: the queue has placed the job (a machine disabled since is draining, not refused).
function Get-RemoteAttemptArgs($S, $m, [string[]]$cmd, $ticket, [string]$runId, $need, [int]$limit, $idle, [string]$rf) {
    $base = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path (Join-Path $script:JobMainRoot 'bin') 'mq.ps1'), 'remote', '-Machine', $m.Name, '-ResultFile', $rf, '-Journal', $ticket.Id, '--force')
    $a = @($base)
    if ($runId) { $a += '-RunId', $runId }
    $flags = @()
    if ($limit -gt 0) { $flags += '-Limit', "$limit" }
    $flags += '-IdleLimit', "$($idle.Seconds)", '-IdleCpu', ([double]$idle.CpuSeconds).ToString('0.###', [Globalization.CultureInfo]::InvariantCulture)
    # output is progress only while the hang rule is off (the poller then stops a run whose log has not grown)
    if ([int]$idle.Seconds -le 0) { $np = Get-AttemptNoProgress $ticket.Class $m.Name $S.Ranking; if ($np -gt 0) { $flags += '-NoProgress', "$np" } }
    $lost = Get-AttemptLost $ticket.Class $m.Name $S.Ranking
    if ($lost -gt 0) { $flags += '-Lost', "$lost" }
    $a += $flags
    # the GRANT (what CARGO_BUILD_JOBS and RUST_TEST_THREADS become), not the reservation: learned history may reserve fewer threads than the class grants
    if ($need -and (Get-NeedGrant $need) -gt 0) { $a += '-Threads', "$(Get-NeedGrant $need)" }
    if (Get-AttemptInteractive $ticket.Class $m.Name $S.Ranking) { $a += '-Interactive' }
    # a class that builds nothing runs in a folder of its own per run (Checkout = 'per-run', docs/scheduler.md); the runner's default is the shared one, so only per-run is passed
    if ((Get-ClassCheckout $ticket.Class $m.Name $S.Ranking) -eq 'per-run') { $a += '-Checkout', 'per-run' }
    $jobEnv = Get-AttemptEnv $ticket.Class $m.Name $m $S.Ranking
    foreach ($k in $jobEnv.Keys) { $a += '-Env', "$k=$($jobEnv[$k])" }
    $a += '--'; $a += $cmd
    @{ Base = $base; Flags = $flags; All = $a }
}
# $need: what the lease reserved (the queue's `need`): its Threads become the attempt's thread variables (`mq remote -Threads` for a remote run, the environment of the child for
# a fake run). Returns @{ Code; Abandoned; Requeue; Reason; PeakMb }.
function Invoke-JobAttempt($S, $m, [string[]]$cmd, $ticket, [string]$runId = '', $need = $null, $placement = $null) {
    if (($m.Transport -in 'ssh', 'local') -and $S.Attempted -is [hashtable]) { $S.Attempted["$($m.Name)"] = $true }      # (the workers the automatic prune looks at after the job: lib/job-prune.ps1)
    $cmd2 = @(Convert-CommandForMachine $cmd $m $ticket.Class ([bool]$S.Local) ([bool]$S.Fake) $S.Ranking)
    if (($cmd2 -join ' ') -ne ($cmd -join ' ')) { Write-JobLine "job: command on $($m.Name): $($cmd2 -join ' ')" }
    if ($S.ClassWarning -and -not [bool](Get-MachineProp $m 'IsDispatcher') -and -not $S.ClassWarningShown) { Write-JobLine "job: warning: $($S.ClassWarning)"; $S.ClassWarningShown = $true }
    # the time limit: -Limit, else the class's row of the limits file, else 3 x the class median + 120 s; the hang rule (the runner ends a command whose tree used no CPU for that long)
    $limit = if ($S.LimitArg -gt 0) { $S.LimitArg } else { Get-ClassLimit $ticket.Class $m.Name $S.Ranking $S.Limits $cmd }
    $idle = Get-ClassIdle $ticket.Class $S.Limits
    $isDispatcher = [bool](Get-MachineProp $m 'IsDispatcher')
    # a split job takes the dispatcher only while its admission hook says yes: ask it fresh, now, once more before the run. A no = the attempt is given back, not abandoned
    # (no exclude, no retry count): the ticket waits again for the workers or for the dispatcher to be free.
    $split = $placement -and "$($placement.kind)" -eq 'split'
    if ($split -and $isDispatcher) {
        $hb = ''
        try { $hb = if ($S.Admission) { "$(& $S.Admission $ticket $true)" } else { Get-DispatcherRefusal $S.Ranking $ticket $true } } catch { $hb = 'dispatcher admission failed' }
        if ($hb) { Write-JobLine "job: $hb just before the run: the split job goes back to the queue"; return @{ Code = 3; Abandoned = $true; Requeue = $true; Reason = $hb } }
    }
    # A program that could not be started INSIDE the job object (Start-JobHoldProcess: the job refused it) ends the attempt as infrastructure with that reason, never a run
    # outside the job; any other error is not ours to hide.
    try {
    switch ($m.Transport) {
        'self' {
            # a split says so with the placement's own reason; the rest keep their reasons (-Local, offline fallback, dispatcher only). The time limit of a split or fallback run
            # (and of any run with -Limit): a -Local run and a class of the dispatcher only have none unless asked.
            # EVERY run on the dispatcher has a limit (-Limit, else the class's row of the limits file, else the formula for the dispatcher's entry, else Limits.Dispatcher) and the
            # hang rule: a command that waits for ever must not hold the controller's slot for ever
            $dl = if ($S.LimitArg -gt 0) { $S.LimitArg } else { Get-DispatcherLimit $ticket.Class $m.Name $S.Ranking $S.Limits $cmd }
            $label = "$($S.Prefix) job $($ticket.Class) $($S.WorktreeName)"
            $c = Invoke-DispatcherRun $S $cmd2 $label $(if ($split) { "$($placement.reason)" } else { Get-DispatcherReason $S $ticket.Class }) $ticket.Id $(if ($split) { 'SPLIT' } else { 'FALLBACK' }) $dl $idle
            if ($null -eq $c) { return @{ Code = 3; Abandoned = $true; Reason = "the dispatcher $($S.DispatcherName) could not run the command (no wrapper or program)" } }
            if ($c -is [hashtable]) { return @{ Code = [int]$c.Code; Abandoned = $false; Reason = "$($c.Reason)" } }
            return @{ Code = [int]$c; Abandoned = $false }
        }
        'fake' { return (Invoke-FakeAttempt $S.Fake $m $cmd2 $S.Name $limit (Get-JobThreadEnv $need $m $S.Ranking)) }
        default {
            # `mq remote` says in its result file whether the INFRASTRUCTURE ended the attempt (retry elsewhere) or the command did (its exit code, 3 included, is the result).
            # No result file = it died itself: abandoned.
            $rf = Join-Path $S.Dir "result-$PID-$($m.Name).json"
            # the run has a name before `mq remote` starts, so an attempt that has to be ended from outside can be stopped on the machine too
            if (-not $runId) { $runId = New-RunId }
            $ra = Get-RemoteAttemptArgs $S $m $cmd2 $ticket $runId $need $limit $idle $rf
            $bound = Get-RemoteAttemptBound $S $limit (Get-AttemptLost $ticket.Class $m.Name $S.Ranking)
            $one = Invoke-RemoteScript $ra.All $rf $S.Exe $bound
            if ($one.PSObject.Properties['TimedOut'] -and $one.TimedOut) { return (Stop-TimedOutAttempt $S $m $ra $rf $runId $bound) }
            $code = $one.Code; $res = $one.Res
            # The poll was lost (SSH stalled for -Lost seconds) but the run goes on there, detached: follow THAT run again before any retry starts a second one (it would wait
            # for the first one's worktree lock and slot, and both would run).
            if ($res -and $res.infra -and "$($res.reason)" -match 'unreachable for' -and "$($res.runId)") {
                Write-JobLine "job: $($m.Name): the poll was lost; following run $($res.runId) again before any retry"
                $again = Invoke-RemoteScript (@($ra.Base) + @('-Attach', "$($res.runId)") + $ra.Flags) $rf $S.Exe $bound
                if ($again.PSObject.Properties['TimedOut'] -and $again.TimedOut) { return (Stop-TimedOutAttempt $S $m $ra $rf "$($res.runId)" $bound) }
                if ($again.Res -and -not $again.Res.infra) { $code = $again.Code; $res = $again.Res }     # (its result file carries peakMemMb: $res is read below)
                elseif ($again.Res -and $again.Res.infra -and "$($again.Res.reason)" -match 'unreachable for') {
                    # still lost: end that run (its runner stops itself without a poller anyway), so the retry finds the machine free
                    Write-JobLine "job: $($m.Name): run $($res.runId) still unreachable; stopping it"
                    [void](Invoke-RemoteScript (@($ra.Base) + @('-Stop', "$($res.runId)", '-Internal')) $rf $S.Exe 180)
                }
            }
            if (-not $res) { return @{ Code = $code; Abandoned = $true; Reason = "mq remote left no result file (exit $code)" } }
            if ($res.infra -and $res.reason) { Write-JobLine "job: $($m.Name): $($res.reason)" }
            elseif ([int]$res.code -eq 124 -and "$($res.reason)" -match '^(time limit|hung: no CPU for) ') { Write-JobLine "job: $($m.Name): ENDED: $($res.reason): the run was stopped and the job fails with exit 124 (it is not retried)" }
            elseif ([int]$res.code -eq 130 -and "$($res.reason)" -like 'stopped by hand*') { Write-JobLine "job: $($m.Name): $($res.reason): the job ends with exit 130 (it is not retried)" }
            return (ConvertTo-AttemptResult $res)     # (the first run's result file or, after a lost poll, the re-attached run's: one mapping)
        }
    }
    } catch {
        if ("$($_.Exception.Message)" -notmatch '^AssignProcessToJobObject failed: ') { throw }
        $why = "cannot start the command in the job object: $(Format-MqOneLine $_.Exception.Message)"
        Write-JobLine "job: $($m.Name): ${why} (infrastructure)"
        return @{ Code = 3; Abandoned = $true; Reason = $why }
    }
}

# ---- -Status ----
function Show-JobStatus($S) {
    $now = Get-Date
    $tickets = @(Get-Tickets $S.Dir)
    Set-RankingNeedStore $S.Ranking $S.Dir      # (the holds below are worked out with what each waiting command used before)
    Write-JobLine "project $($S.Project.Name)$(if ($S.Project.Source) { " ($($S.Project.Source))" }); dispatcher $($S.DispatcherName)$(if (@((Get-DispatcherInfo $S.Ranking).Wrapper).Count) { ', wrapper set' } else { ', no wrapper' })"
    # every machine: probe, leases, room (the reservations of the live leases against the capacity and the probe)
    $rows = @()
    foreach ($m in $S.Machines) {
        $abs = Get-MachineAbsence $m $now
        if ($abs) { $rows += [pscustomobject]@{ M = $m; Absent = $abs; Held = @(); P = $null; F = $null; Room = $null }; continue }
        $held = @(Get-HeldLeases $S.Dir $m.Name)
        $p = Get-JobProbe $S $m
        $f = Get-MachineFree $p $S.ToolchainId $held.Count $S.Ranking $now $m "$($S.Toolchain)"
        $room = Get-MachineRoom $p $held $m $S.Ranking @(Get-ClosedLeases $S.Dir $m.Name)
        $rows += [pscustomobject]@{ M = $m; Absent = $null; Held = $held; P = $p; F = $f; Room = $room }
    }
    $probeByName = @{}; foreach ($pRow in $rows) { if ($pRow.P) { $probeByName["$($pRow.M.Name)"] = $pRow.P } }
    foreach ($w in @(Get-RankingWarnings $S.Ranking $S.Machines $probeByName)) { Write-JobLine "job: warning: $w" }      # (after the probes: a machine's KeepFreeGb is checked against the memory the probe found)
    $live = @($rows | Where-Object { -not $_.Absent })
    # which machine a waiting ticket holds (it fits nowhere and has waited HoldSeconds)
    $nowT = $now.ToUniversalTime().Ticks
    foreach ($r in $live) { Set-RoomExclusiveDutyFromFile $r.Room $S.Dir $r.M.Name $tickets $S.Ranking $nowT }      # (read only: a machine in a back-off is not held, as in the round)
    $stStates = @($live | ForEach-Object { [pscustomobject]@{ Name = $_.M.Name; Free = $_.F.Free; FreeSlots = [Math]::Max(0, [int]$_.Room.Cap - [int]$_.Room.Jobs); Reachable = $true; Worktrees = @(Get-SharedWorktrees $_.Held $_.M.Name $S.Ranking); Machine = $_.M; Room = $_.Room } })
    $holds = (Get-Assignments @($tickets | Where-Object { -not $_.Running }) $stStates $S.Ranking @($live | ForEach-Object { $_.M.Name }) $now).Hold
    $pc = Get-PruneConfig $S.Ranking
    Write-JobLine $(if ($pc.Auto) { "automatic prune: after a job, a worker not pruned for $($pc.EveryHours) h (or with its disk near MinFreeGb) is pruned in the background (Jobs.Prune)" } else { 'automatic prune: off (Jobs.Prune.Auto = $false)' })
    Write-JobLine 'machines:'
    foreach ($r in $rows) {
        $m = $r.M
        if ($r.Absent) { Write-JobLine ("  {0,-8} {1,-7} ABSENT {2}  ({3})" -f $m.Name, $m.Os, $r.Absent.Reason, (Format-MachineState $m)); continue }
        $p = $r.P; $f = $r.F; $room = $r.Room
        $line = if ($m.Transport -eq 'self') { $l = Get-ControllerLoad; "free, this controller is the slot  cpu $(if ($null -ne $l.CpuPct) { "$($l.CpuPct) %" } else { 'n/a' })  mem $(if ($null -ne $l.MemFreeGb) { "$($l.MemFreeGb) GB" } else { 'n/a' }) free" }
        elseif ($f.Free) { "free   cpu $($p.CpuPct) %  mem $($p.MemFreeGb) GB  disk $($p.FreeGb) GB  ac $($p.Ac)  runs $($p.Runners)" } else { "NOT free: $($f.Reason)" }
        if ($m.Transport -ne 'fake' -and $p.Ok) { $line += "  gpu $(Get-MachineGpuText $S $m)" }
        $res = ''
        if ($null -ne $room.MemGb) { $res += "  mem $(Format-Gb ([Math]::Max(0.0, [double]$room.MemGb))) GB room" }
        if ($null -ne $room.Threads) { $res += "  threads $([Math]::Max(0, [int]$room.Threads))/$($room.ThreadLimit)" }
        # a machine none of our jobs run on: what its probe shows the OS using, against Free.OsIdleGb (over it, a need that no longer fits waits as full)
        if ($f.Free -and [int]$room.Jobs -eq 0 -and [int]$room.Orphans -eq 0 -and $room.Capacity) { $iu = Format-IdleUse (Get-IdleUse $m $S.Ranking $room.Capacity.MemGb $room.MemFreeGb); if ($iu) { $res += "  [$iu]" } }
        if ($holds.ContainsKey($m.Name)) { $res += "  held for $($holds[$m.Name].Id)" }
        if ($m.State -eq 'maintenance') { $res += "  [maintenance: $($m.Why)]" }
        Write-JobLine ("  {0,-8} {1,-7} jobs {2}/{3}{4}  {5}" -f $m.Name, $m.Os, $room.Jobs, $room.Cap, $res, $line)
        foreach ($h in $r.Held) { Write-JobLine ("             held: slot {0} by {1} (pid {2}), class {3}, since {4}: {5}" -f $h.slot, $h.worktree, $h.pid, $h.class, $h.since, $h.command) }
        if ($m.Transport -in 'ssh', 'local') { Write-JobLine "             prune: $(Get-PruneStatusText $S $m.Name)" }
    }
    Write-JobLine "queue ($($tickets.Count)):"
    $n = 0
    foreach ($o in (Get-TicketOrder $tickets)) {
        $n++; $t = $o.Ticket
        Write-JobLine ("  {0}. turn {1}  {2}  class {3}  {4} {5:N0} s  {6}" -f $n, $o.Turn, $t.Worktree, $t.Class, $(if ($t.Running) { 'running' } else { 'waiting' }), (([DateTime]::UtcNow.Ticks - (ConvertTo-TicketTime $t.Time)) / 1e7), $t.Command)
    }
}

# ---- -Prune ----
# What is ours to delete: a remote folder that carries this repository's owner marker (its first commit) and whose controller worktree path is not in this list. A folder without
# a marker is never touched. A list that is empty or does not name this very worktree (git failed, wrong repository) would make everything look orphaned: refuse. Returns the exit code.
function Invoke-JobPrune($S) {
    $top = $S.Top
    $keep = Get-DesktopWorktrees $top
    $repoId = Get-RepoId $top
    $cloneDir = Get-CloneDir $top
    if (-not (Test-PruneKeep @($keep) (Get-NormPath $top))) { Write-JobError "git worktree list does not name this worktree ($top): refusing to prune"; return 1 }
    if (-not $repoId) { Write-JobError 'cannot read this repository''s first commit: refusing to prune'; return 1 }
    if (-not $cloneDir) { Write-JobError 'cannot read this clone''s git dir: refusing to prune'; return 1 }
    $keepB64 = [Convert]::ToBase64String((New-Object Text.UTF8Encoding $false).GetBytes((@($keep) -join "`n")))
    $bad = 0
    # MQ_PRUNE_SUMMARY: the automatic prune's supervisor (lib/job-prune.ps1) asks for the figures of this run in a file
    $summaryFile = "$env:MQ_PRUNE_SUMMARY"
    foreach ($m in ($S.Machines | Where-Object { $_.Transport -in 'ssh', 'local' })) {     # 'local' only exists in a test machines folder (Resolve-Machine refuses it otherwise)
        if (Get-MachineAbsence $m) {
            Write-JobLine "$($m.Name): skipped ($(Format-MachineState $m))"
            if ($summaryFile) { Write-AtomicText $summaryFile (@{ skipped = "machine not available ($(Format-MachineState $m))" } | ConvertTo-Json -Compress) }
            continue
        }
        $leased = @(Get-HeldLeases $S.Dir $m.Name | ForEach-Object { $_.worktree })
        $budget = if ($m.BudgetGb) { [int]$m.BudgetGb } else { 120 }
        $keepSec = [long]($(if ($m.KeepDays) { [double]$m.KeepDays } else { 7 }) * 86400)      # (only folders with no controller name go by age)
        $rm = $null
        try { $rm = Resolve-Machine $S.Setup.Machines $m.Name } catch { Write-JobLine "$($m.Name): prune failed ($($_.Exception.Message))"; $bad++; continue }
        $r = Invoke-Agent $rm 'prune' ([ordered]@{ KeepB64 = $keepB64; Repo = $repoId; Clone = $cloneDir; Leased = ($leased -join ','); BudgetGb = $budget; Apply = $(if ($S.Apply) { 1 } else { 0 }); Controller = (Get-ControllerName); KeepSec = $keepSec; CtlNow = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }) (Get-PruneCallSeconds)
        if ($r.Code -ne 0) { Write-JobLine "$($m.Name): prune failed (exit $($r.Code)) $($r.Out.Trim()) $($r.Err.Trim())"; $bad++; continue }
        Write-JobLine "$($m.Name) (budget $budget GB, $(if ($S.Apply) { 'deleting' } else { 'dry run: -Apply deletes' })):"
        $sum = @{ folders = 0; freedMb = 0; refs = 0; bases = 0; gc = '' }
        foreach ($l in ($r.Out -split "`r?`n")) {
            if ($l -match '^WT\|([^|]*)\|(\d+)\|(\d+)\|(\w+)\|(\d)') {
                $used = [DateTimeOffset]::FromUnixTimeSeconds([long]$Matches[3]).LocalDateTime.ToString('yyyy-MM-dd HH:mm')
                Write-JobLine ("  {0,-24} {1,8:N1} GB  last used {2}  {3}{4}" -f $Matches[1], ([double]$Matches[2] / 1024), $used, $Matches[4], $(if ($Matches[5] -eq '1') { ' (deleted)' } else { '' }))
                if ($Matches[5] -eq '1') { $sum.folders++; $sum.freedMb += [long]$Matches[2] }
            } elseif ($l -match '^REFS\|(\d+)\|(deleted|stale)') {
                Write-JobLine "  refs of dead runs: $($Matches[1]) $($Matches[2])"
                if ($Matches[2] -eq 'deleted') { $sum.refs = [int]$Matches[1] }
            } elseif ($l -match '^BASES\|(\d+)\|(deleted|stale)') {
                Write-JobLine "  push bases of worktrees with no folder left: $($Matches[1]) $($Matches[2])"
                if ($Matches[2] -eq 'deleted') { $sum.bases = [int]$Matches[1] }
            } elseif ($l -match '^GC\|(ok|failed|skipped)(?:\|(.*))?$') {
                # (-Apply only: `git gc --auto` of repo.git; a failure is this line, never an error)
                $sum.gc = if ($Matches[2]) { "$($Matches[1])|$($Matches[2].Trim())" } else { $Matches[1] }
                Write-JobLine "  git gc --auto in repo.git: $($sum.gc -replace '\|', ': ')"
            }
        }
        if ($summaryFile) { Write-AtomicText $summaryFile ($sum | ConvertTo-Json -Compress) }
    }
    # housekeeping of the shared state: old probe files, and the stamps of the automatic prune (prune-<machine>-<8 hex>.json) of clones that were moved or deleted (a stamp is kept for 30 days, or twice EveryHours when that is longer: a live clone is pruned about every EveryHours, and a stamp that goes early makes the next job prune at once)
    $stampKeepHours = [Math]::Min(87600.0, [Math]::Max(720.0, 2 * (Get-PruneConfig $S.Ranking).EveryHours))      # (10 years at most: AddHours throws past the date range)
    Get-ChildItem $S.Dir -Filter 'probe-*.json' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) } | Remove-Item -Force -ErrorAction SilentlyContinue
    Get-ChildItem $S.Dir -Filter 'prune-*.json' -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^prune-.+-[0-9a-f]{8}\.json$' -and $_.LastWriteTime -lt (Get-Date).AddHours(-$stampKeepHours) } | Remove-Item -Force -ErrorAction SilentlyContinue
    if ($bad) { 3 } else { 0 }
}

# ---- the command ----
function Invoke-JobMain([string[]]$ArgList = @()) {
    $ErrorActionPreference = 'Continue'
    $o = ConvertFrom-JobArgs $ArgList
    if ($o.Error) { Write-JobError $o.Error; return 1 }
    if ($o.Seed) { Write-JobError '-Seed is not in this release: learned sizes come from real runs'; return 2 }      # (the switch is parsed only to say so)
    # -Auto is the automatic prune's own child (lib/job-prune.ps1 sets MQ_PRUNE_CHILD): by hand, `-Prune -Auto` would delete without -Apply, and a job with -Auto is no job
    if ($o.Auto -and -not ($o.Prune -and $o.Apply -and "$env:MQ_PRUNE_CHILD" -eq '1')) { Write-JobError '-Auto is only for the automatic prune''s own child (mq job -Prune -Apply -Auto -Machine <m>, started by mq job itself): refused'; return 2 }
    $names = 'MQ_JOBS_DIR', 'MQ_MACHINES', 'MQ_PROJECT_CONFIG'
    $envBefore = @{}; foreach ($n in $names) { $envBefore[$n] = [Environment]::GetEnvironmentVariable($n) }
    $where = (Get-Location).Path
    try {
        $res = @(Invoke-JobMainCore $o)
        return [int]$res[-1]
    } finally {
        foreach ($n in $names) { [Environment]::SetEnvironmentVariable($n, $envBefore[$n]) }
        try { Set-Location -LiteralPath $where } catch { }
    }
}

function Invoke-JobMainCore($o) {
    $Local = [bool]$o.Local
    if ($o.SelfTest -and -not (Test-SelfTestAllowed $Local)) {
        # MQ_CLI: the command a project's wrapper gives for `mq job` (for example scripts\job.ps1); without it the repo's own bin\mq.ps1 job
        $cli = if ($env:MQ_CLI) { $env:MQ_CLI } else { 'mq job' }
        $selfCmd = if ($env:MQ_CLI) { $env:MQ_CLI } else { 'bin\mq.ps1 job' }
        # (the repo's own bin\mq.ps1 is a script file: a worker's default execution policy may block it, so its command line says -ExecutionPolicy Bypass; a project's wrapper is its own business)
        $policy = if ($env:MQ_CLI) { '' } else { ' -ExecutionPolicy Bypass' }
        Write-JobError ('-SelfTest runs a queue with real processes, and is refused on the dispatcher machine (this controller). Run it on a worker: ' + $cli + ' -Machine <worker> -- powershell -NoProfile' + $policy + ' -File ' + $selfCmd + ' -SelfTest' + "`n" + '      (-Local runs it here)')
        return 2
    }
    if ($o.Fake -or $o.SelfTest) { . (Join-Path $PSScriptRoot 'job-selftest.ps1') }
    if ($o.Fake) {
        $env:MQ_JOBS_DIR = Join-Path $o.Fake 'state'; $env:MQ_MACHINES = $o.Fake
        $fp = Join-Path $o.Fake 'project.psd1'; if (Test-Path -LiteralPath $fp) { $env:MQ_PROJECT_CONFIG = $fp }
    }
    $script:JournalWho = 'job'
    if ($o.SelfTest) { if ($o.Name) { $env:MQ_SELFTEST_ONLY = $o.Name }; return [int]@(Invoke-JobSelfTest)[-1] }

    # -History: where the last 100 finished jobs ran (the job journal, docs/journal.md); -Machine m / -Class c filter it. It needs no worktree.
    $mFilter = "$($o.Machines | Select-Object -First 1)"
    if ($o.History -and $o.Needs) {
        # -Needs: peak memory per class and machine against the Needs table; it prints suggestions and never writes the ranking file
        $needRanking = $null; $needMachines = @{}
        try {
            $ns = Get-MqSetup -Dir (Get-ProjectTop '.') -NoSnapshot
            $needRanking = Import-Ranking $ns.Project.Ranking $ns.Project
            foreach ($n in $ns.Machines.Machines.Keys) { $needMachines[$n] = $ns.Machines.Machines[$n] }
        } catch { Write-JobError "cannot read the config ($($_.Exception.Message)): the machines it names show no table value below" }
        Show-JournalNeeds { param($c, $mn)
            if (-not $needRanking -or -not $needMachines.ContainsKey($mn)) { return $null }
            Get-NeedTableEntry $c $needMachines[$mn] $needRanking
        } $mFilter $o.Class
        return 0
    }
    if ($o.History) { Show-JournalHistory $mFilter $o.Class; return 0 }

    # The automatic prune's child starts in the jobs folder, not in a job's worktree (a process that runs for up to 30 minutes with a worktree as its working folder makes `git worktree remove`
    # fail on Windows): the clone is named by MQ_PRUNE_TOP (lib/job-prune.ps1, Get-PruneCloneTop). Any worktree of the clone gives the same keep list and the same stamp key.
    # The worker the child starts (`-Prune -Apply`, no -Auto) inherits the child's process folder (the jobs folder) and the same two variables, so it moves to the clone as well.
    $pruneChild = [bool]($o.Auto -or ($o.Prune -and "$env:MQ_PRUNE_CHILD" -eq '1'))      # (the child, or the real prune it starts: both inherit MQ_PRUNE_CHILD, MQ_PRUNE_TOP and MQ_PRUNE_PREFIX)
    if ($pruneChild -and "$env:MQ_PRUNE_TOP" -and (Test-Path -LiteralPath $env:MQ_PRUNE_TOP -PathType Container)) { Set-Location -LiteralPath $env:MQ_PRUNE_TOP }
    $gitTop = $null
    try { $gitOut = & git rev-parse --show-toplevel 2>$null; if ($LASTEXITCODE -eq 0 -and $gitOut) { $gitTop = "$(@($gitOut)[0])" } } catch { $gitTop = $null }
    $needsWorktree = (-not $o.Status -and -not $o.Plan) -or $o.Prune
    if ($needsWorktree -and -not $gitTop -and -not $o.Fake) { Write-JobError 'not inside a git worktree'; return 1 }
    $top = if ($gitTop) { [IO.Path]::GetFullPath("$gitTop") } else { (Get-Location).Path }
    Set-Location $top

    # ---- the configuration: project, machines, ranking ----
    $cfgError = ''
    $setup = $null
    try { $setup = Get-MqSetup -Dir $top }
    catch {
        $msg = $_.Exception.Message
        if ($msg -match '^(machines path|legacy machines file)') {
            $cfgError = $msg
            try { $setup = @{ Project = (Get-ProjectConfig -Dir $top); Machines = @{ Source = 'folder'; Path = ''; Default = ''; User = @{}; Machines = [ordered]@{}; Warnings = @() } } }
            catch { Write-JobError $_.Exception.Message; return 1 }
        } else { Write-JobError $msg; return 1 }
    }
    if ($cfgError -and -not $Local -and -not $o.Plan) { Write-JobError "cannot read the machines config ($cfgError): nothing can run remotely, and the dispatcher runs a job only as a fallback while the workers are unreachable or with -Local"; return 3 }
    $project = $setup.Project; $cfg = $setup.Machines
    # the prune child, and the real prune it starts (the one that names the folders), take the Prefix of the job that started them (MQ_PRUNE_PREFIX, lib/job-prune.ps1), not the one of the clone's main worktree
    if ($pruneChild -and "$env:MQ_PRUNE_PREFIX") { $project.Prefix = "$env:MQ_PRUNE_PREFIX" }
    try { Set-RemotePrefix $project.Prefix } catch { Write-JobError $_.Exception.Message; return 1 }
    foreach ($w in @($cfg.Warnings)) { if ($w -notlike 'no machines folder*') { Write-JobLine "job: warning: $w" } }
    $ranking0 = $null
    try { $ranking0 = Import-Ranking $project.Ranking $project } catch { Write-JobError $_.Exception.Message; return 1 }
    $dn = Get-DispatcherName $ranking0
    $script:JournalOriginName = $dn
    $script:JournalKinds = if ($ranking0.Kinds -is [hashtable]) { $ranking0.Kinds } else { @{} }
    $dispatcher = New-DispatcherMachine $ranking0 $top
    # a fake run: the dispatcher is a fake machine too, unless the fake root asks for the real one (the file dispatcher-real: the self test of the wrapper)
    if ($o.Fake -and -not (Test-Path -LiteralPath (Join-Path $o.Fake 'dispatcher-real'))) { $dispatcher.Transport = 'fake' }
    $all = @(@($cfg.Machines.Keys | ForEach-Object { $cfg.Machines[$_] }) + $dispatcher)
    $ranking = Expand-RankingForMachines $ranking0 $all

    # ---- -Machine: only these machines; the dispatcher's own name is -Local ----
    $only = @($o.Machines)
    if ($only.Count -eq 1 -and $only[0] -eq $dn) { $Local = $true }     # -Machine <dispatcher> is -Local: a Fallback entry never places on its own
    # `mq desktop on`: this repository's jobs run here; naming another machine needs --force. A job whose class cannot run here (macOS only) still goes to a worker.
    if (-not $Local -and $gitTop -and -not $o.Status -and -not $o.Prune -and (Test-DesktopSwitch $top)) {
        $cls = if ($o.Command.Count) { "$((Resolve-JobInfo $o.Command $ranking $o.Class).Class)" } else { '' }
        if ($cls -and $ranking.Classes.ContainsKey($cls) -and -not $ranking.Classes[$cls].ContainsKey($dn)) { Write-JobLine "job: mq desktop is on for this repository, but class $cls cannot run on ${dn}: using the workers" }
        elseif (-not $only.Count) { $Local = $true; Write-JobLine "job: mq desktop is on for this repository: running on $dn (mq desktop off uses the workers)" }
        elseif (-not $o.Force) { Write-JobError "mq desktop is on for this repository: -Machine $($only -join ',') is refused (mq desktop off, or --force)"; return 1 }
    }
    if ($Local) { $only = @($dn) }
    foreach ($n in $only) {
        if (-not (@($all | ForEach-Object { $_.Name }) -contains $n)) { Write-JobError "no machine '$n' (have: $(@($all | ForEach-Object { $_.Name } | Sort-Object) -join ', '))"; return 1 }
        $cm = $cfg.Machines[$n]
        # a job pinned to a machine that may not take jobs is refused with the reason and the end of the disable; --force lets a disabled one through (an invalid one never)
        if ($cm -and -not $o.Status -and -not $o.Plan -and -not $o.Prune) {
            $ref = Get-MachineRefusal $cm ([bool]$o.Force)
            if ($ref -and $ref.Refuse) { Write-JobError $ref.Text; return 1 }
            if ($ref) { Write-JobLine "job: $($ref.Text)" }
        }
    }
    $machines = @(Get-JobMachines $cfg $dispatcher $only ([bool]$o.Force))

    $dir = Get-JobsDir; Initialize-JobsDir $dir
    $worktreeName = if ($o.Worktree) { $o.Worktree } elseif ($gitTop) { Get-WorktreeKey $top } else { 'job' }
    $script:JobWorktreeName = $worktreeName
    $toolchain = "$($project.Toolchain)"
    $toolchainId = if ($o.Fake) { '' } elseif ($toolchain) { Get-ControllerToolchainId $toolchain } else { '' }
    $limits = Import-JobLimits $project.Limits
    $script:JournalKindRules = @(Get-KindRules $limits)      # (a journal entry of a long command is classified before its text is cut: New-JournalEntry)
    $S = @{
        Dir = $dir; Top = $top; Setup = $setup; Project = $project; Ranking = $ranking; Machines = $machines; DispatcherName = $dn; Local = $Local; Fake = "$($o.Fake)"; Name = "$($o.Name)"
        Toolchain = $toolchain; ToolchainId = $toolchainId; Limits = $limits; LimitArg = [int]$o.Limit; WorktreeName = $worktreeName; Prefix = "$($project.Prefix)"; Apply = [bool]$o.Apply
        Exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName; DurSw = $null; DurTable = @{}; Admission = $null; Attempted = @{}
    }
    # the self test's admission hook: the file <fake dir>\dispatcher-busy says the dispatcher may not take a job now
    if ($o.Fake) { $fk = $o.Fake; $S.Admission = { param($ticket, $fresh) if (Test-Path -LiteralPath (Join-Path $fk 'dispatcher-busy')) { 'dispatcher busy' } else { '' } }.GetNewClosure() }

    if ($o.Status) { Show-JobStatus $S; return 0 }
    if ($o.Prune -and $o.Auto) { return (Invoke-AutoPruneChild $S) }
    if ($o.Prune) { return (Invoke-JobPrune $S) }

    # ---- a job ----
    if ($o.Command.Count -eq 0) { Write-JobError 'nothing to run: mq job -- <command>, -Status, -Prune, -History or -SelfTest'; return 1 }
    if ($o.Class -and -not $ranking.Classes.ContainsKey($o.Class)) { Write-JobError "unknown class '$($o.Class)' (have: $(@($ranking.Classes.Keys | Sort-Object) -join ', '))"; return 1 }
    $info = Resolve-JobInfo $o.Command $ranking $o.Class
    if (-not $info.Class -and -not $ranking.Classes.Count) { Write-JobError 'no class for this command: this repository has no project config with a ranking. `mq init` writes the default one, or give -Class <name> in a project that has classes'; return 1 }
    if (-not $info.Class) { Write-JobError "no class for this command: the project's rules and ranking name none (give -Class <name>; have: $(@($ranking.Classes.Keys | Sort-Object) -join ', '))"; return 1 }
    Write-JobLine "job: class $($info.Class) ($($info.Reason))"
    # a Windows-only command never goes to a macOS worker while another machine of the class can take it (the ticket carries the class table, so every dispatcher sees the same; a fake machine runs its command here)
    if (-not $o.Fake) { foreach ($n in @(Get-WindowsOnlyRefused $info.Class $machines $ranking { param($m) Convert-CommandForMachine $o.Command $m $info.Class $Local ([bool]$o.Fake) $ranking })) { $ranking.Classes[$info.Class].Remove($n) } }
    # The class's warning (a hook's: what goes wrong when the job runs off the dispatcher) is said when an attempt starts on a machine that is not the dispatcher
    # (Invoke-JobAttempt), once; a -Plan has no placement and says nothing.
    $S.ClassWarning = "$($info.Warning)"
    if ($o.Plan) {
        $now = Get-Date
        # a machine's Classes list that names a class the ranking lacks (the machine then takes no class: "cannot" below)
        foreach ($cw in @(Get-MachineClassWarnings $machines @($ranking.Classes.Keys | ForEach-Object { "$_" }))) { Write-JobLine "job: warning: $cw" }
        foreach ($m in $machines) {
            $cap = (Get-CapableMachines $info.Class @($m.Name) $ranking @() $(if ($Local) { $dn } else { '' })).Count -gt 0
            $abs = Get-MachineAbsence $m $now
            Write-JobLine ("  {0,-8} {1}  {2}{3}" -f $m.Name, $(if ($cap) { 'can' } else { 'cannot' }), ((Convert-CommandForMachine $o.Command $m $info.Class $Local ([bool]$o.Fake) $ranking) -join ' '), $(if ($abs) { "  (absent: $($abs.Reason))" } else { '' }))
        }
        return 0
    }
    $disp = Get-DispatcherInfo $ranking
    # a Wrapper or Node word that names an environment variable that is not set cannot start: a job the dispatcher could take is refused, naming it
    if ("$($project.DispatcherProblem)" -and ($Local -or ($ranking.Classes[$info.Class] -and $ranking.Classes[$info.Class].ContainsKey($dn)))) {
        Write-JobError "$($project.DispatcherProblem) (set it, or correct the Dispatcher section): refusing a job the dispatcher could take"
        return 1
    }
    if ([bool]$disp.Required -and -not @($disp.Wrapper).Count -and ($Local -or ($ranking.Classes[$info.Class] -and $ranking.Classes[$info.Class].ContainsKey($dn)))) {
        Write-JobError 'the project requires a dispatcher wrapper (Dispatcher.Required) and none is configured (the user config sets Dispatcher.Wrapper): refusing the job'
        return 1
    }
    [void](Invoke-JournalSweep)      # finishes the entries of dispatchers that died (the journal's `stopped`)
    $reload = @{ Sw = $null; List = $machines }
    $machinesNow = {
        param($now, $force = $false)
        # the machines again, at most every 5 s (a Stopwatch's seconds; at once when the queue asks: a run was just stopped by `mq machine disable --now`): a disable while the job waits is seen
        if ($force -or -not $reload.Sw -or $reload.Sw.Elapsed.TotalSeconds -ge 5) {
            try {
                $c2 = Get-MachinesConfig -Now ([datetime]$now) -DispatcherName $dn -Defaults $project.MachineDefaults
                $reload.List = @(Get-JobMachines $c2 $dispatcher $only ([bool]$o.Force))
            } catch { }
            $reload.Sw = [Diagnostics.Stopwatch]::StartNew()
        }
        $reload.List
    }.GetNewClosure()
    $ctx = @{
        Dir = $dir; Top = $top; Worktree = $worktreeName; WorktreePath = "$top"; Class = $info.Class; Command = $o.Command; Machines = $machines; Ranking = $ranking
        Limits = $S.Limits; LimitArg = $S.LimitArg; Toolchain = $toolchainId; Channel = $toolchain; Now = { Get-Date }; Probe = { param($m) Get-JobProbe $S $m }.GetNewClosure()
        Attempt = { param($m, $cmd, $ticket, $runId, $need, $placement) Invoke-JobAttempt $S $m $cmd $ticket $runId $need $placement }.GetNewClosure()
        Say = { param($t) Write-JobLine $t }; PollMs = $o.PollMs; Group = $o.Group; Only = $(if ($Local) { $dn } else { '' }); IdleMs = 30000
        Durations = { Get-JobRunDurations $S }.GetNewClosure()
        Journal = $true; Parent = $o.Parent; Pinned = @($o.Machines); Project = "$($project.Name)"; Expect = $(if ($o.FailFirst) { 'fail' } else { '' })
        WorktreeLabel = $(if ($o.Worktree) { $o.Worktree } elseif ($gitTop) { Split-Path $top -Leaf } else { $worktreeName })
    }
    $ctx.MachinesNow = $machinesNow
    $ctx.PruneDisk = { param($m) Invoke-AutoPruneOnDisk $S $m }.GetNewClosure()      # (the wait loop, for a worker refused for its disk: lib/job-prune.ps1)
    if ($o.Fake) {
        $ctx.DispatcherAdmission = $S.Admission
        # (the self test's hook, once: while the file <fake dir>\dispatcher-busy-after-read exists, the admission deletes it and creates <fake dir>\dispatcher-busy: another session
        # takes the dispatcher between its admission and the attempt)
        $fk2 = $o.Fake
        $ctx.AfterRead = { $hook = Join-Path $fk2 'dispatcher-busy-after-read'; if (Test-Path -LiteralPath $hook) { Remove-Item -LiteralPath $hook -ErrorAction SilentlyContinue; New-Item -ItemType File (Join-Path $fk2 'dispatcher-busy') -Force | Out-Null } }.GetNewClosure()
    }
    $res = @(Invoke-JobQueue $ctx)
    # the result is decided: a worker that ran the job may be due for its automatic prune (a detached child; it never changes the exit code, lib/job-prune.ps1)
    $code = [int]$res[-1]
    [void](Invoke-AutoPruneAfterJob $S)
    if (-not $o.Fake) { Write-CleanWarning $S.Dir $S.Machines $S.Ranking }
    $code
}
