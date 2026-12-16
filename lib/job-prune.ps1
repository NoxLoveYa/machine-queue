# The automatic disk cleanup of the workers (docs/scheduler.md "Disk", docs/config.md `Jobs.Prune`): a machine's remote folders are pruned (`mq job -Prune -Apply`) without anyone asking.
#   - After a `mq job` that ran on a worker, Invoke-AutoPruneAfterJob looks at that machine's stamp (`prune-<machine>.json` in the jobs folder: Last = UTC ticks, At, Result, Ok). The prune is
#     due when the last one is older than Jobs.Prune.EveryHours (default 24), or when the last probe of the machine shows free disk under MinFreeGb + 10 GB and the last prune is older than
#     10 minutes. (The stamp is in the jobs folder, not in queue\: every *.json of queue\ is read as a ticket.)
#   - It never delays or changes the job: the prune is a detached child with no window (node lib/hidden-run.js, started by Start-DetachedHidden: it holds none of this process's pipes), and a
#     trigger that fails only warns. The child is `mq job -Prune -Apply -Auto -Machine <m>`: Invoke-AutoPruneChild. It takes `prune-<m>.lock` (a file held open by the owner, with its pid and start
#     inside: the OS frees it when the owner dies, so a dead owner's lock is taken over and a live one makes the second trigger do nothing), runs the real prune (`mq job -Prune -Apply -Machine <m>`)
#     as its own held child with a cap (Get-PruneCapSeconds, 30 minutes; past it the whole tree is ended), then writes the stamp and one line of prune.log. Its output goes to `prune-<m>.out.log`.
# Dot-source it from lib/job-main.ps1 (it needs job-lib.ps1, job-queue.ps1 and job-object.ps1).
$script:PruneLowDiskMarginGb = 10        # a machine whose free disk is under MinFreeGb + this is pruned before the day is out
$script:PruneLowDiskMinutes = 10         # ... but not more often than this
function Get-PruneCapSeconds { 1800 }
# (the config, Get-PruneConfig = Jobs.Prune in the ranking, is in lib/job-lib.ps1 with the rest of the ranking)

# ---- the stamp, the lock, the log (all in the jobs folder) ----
function Get-PrunePath([string]$dir, [string]$machine, [string]$kind) { Join-Path $dir "prune-$machine.$kind" }
# The last automatic prune of a machine: @{ Last (UTC DateTime); Result; Ok } or $null (none, or a file that is not a stamp).
function Read-PruneStamp([string]$dir, [string]$machine) {
    $j = Read-JsonFile (Get-PrunePath $dir $machine 'json')
    if (-not $j -or "$($j.Last)" -notmatch '^\d{1,18}$') { return $null }
    $t = [long]"$($j.Last)"
    if ($t -le 0 -or $t -gt [DateTime]::MaxValue.Ticks) { return $null }
    @{ Last = (New-Object DateTime $t, ([DateTimeKind]::Utc)); Result = "$($j.Result)"; Ok = [bool]($j.Ok -eq $true) }
}
# Written whole or not at all (Write-AtomicText).
function Write-PruneStamp([string]$dir, [string]$machine, [string]$result, [bool]$ok, [datetime]$nowUtc = [DateTime]::UtcNow) {
    $rec = [ordered]@{ Last = $nowUtc.ToUniversalTime().Ticks; At = $nowUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); Ok = $ok; Result = (Format-MqOneLine $result) }
    Write-AtomicText (Get-PrunePath $dir $machine 'json') ($rec | ConvertTo-Json -Compress)
}
# The lock: the file is opened for writing with FileShare.Read and held for the life of the owner (the same trick as a lease), so a second opener fails while the owner lives and the OS
# drops the hold when it dies however it dies. Returns the open stream, or $null while another process holds it. The owner's pid and start (UTC ticks) are written inside.
function Enter-PruneLock([string]$dir, [string]$machine) {
    $path = Get-PrunePath $dir $machine 'lock'
    try { $fs = New-Object IO.FileStream $path, 'OpenOrCreate', 'ReadWrite', 'Read' }
    catch { if (Test-FileContention $_) { return $null }; throw }
    try {
        $bytes = (New-Object Text.UTF8Encoding $false).GetBytes((@{ pid = $PID; start = (Get-ProcessStart $PID) } | ConvertTo-Json -Compress))
        $fs.Position = 0; $fs.Write($bytes, 0, $bytes.Length); $fs.SetLength($bytes.Length); $fs.Flush()
    } catch { $fs.Dispose(); throw }
    $fs
}
function Test-PruneRunning([string]$dir, [string]$machine) { Test-LeaseFileHeld (Get-PrunePath $dir $machine 'lock') }
# One line per automatic prune in prune.log (the newest 200 are kept; best effort: a log that cannot be written is no error).
function Add-PruneLogLine([string]$dir, [string]$text, [datetime]$nowUtc = [DateTime]::UtcNow) {
    try {
        $path = Join-Path $dir 'prune.log'
        $lines = @(); if (Test-Path -LiteralPath $path) { $lines = @([IO.File]::ReadAllLines($path)) }
        $lines += "$($nowUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')) $(Format-MqOneLine $text)"
        if ($lines.Count -gt 200) { $lines = @($lines | Select-Object -Last 200) }
        Write-AtomicText $path ((@($lines) -join "`n") + "`n")
    } catch { }
}
# For -Status: "never", "2026-12-16 10:00 (3 folders, 1.2 GB freed)" or "running now (pid N)".
function Get-PruneStatusText([string]$dir, [string]$machine) {
    $st = Read-PruneStamp $dir $machine
    $last = if ($st) { "$($st.Last.ToLocalTime().ToString('yyyy-MM-dd HH:mm')) ($($st.Result))" } else { 'never' }
    if (Test-PruneRunning $dir $machine) {
        # (the owner holds the file open for writing: it is read with a share that allows that)
        $o = $null
        try { $fs = New-Object IO.FileStream (Get-PrunePath $dir $machine 'lock'), 'Open', 'Read', 'ReadWrite'; try { $o = (New-Object IO.StreamReader($fs)).ReadToEnd() | ConvertFrom-Json } finally { $fs.Dispose() } } catch { }
        return "running now$(if ($o -and $o.pid) { " (pid $($o.pid))" }); last: $last"
    }
    $last
}

# ---- is a prune due ----
# @{ Due; Why }: why a prune of machine $m should start now ('' when none). $nowUtc is a parameter (the tests give their own clock).
function Get-PruneDue($S, $m, [datetime]$nowUtc = [DateTime]::UtcNow) {
    $no = { param($why) @{ Due = $false; Why = $why } }
    $cfg = Get-PruneConfig $S.Ranking
    if (-not $cfg.Auto) { return (& $no 'off') }
    if (Test-PruneRunning $S.Dir $m.Name) { return (& $no 'running') }
    $st = Read-PruneStamp $S.Dir $m.Name
    $nowUtc = $nowUtc.ToUniversalTime()
    # a stamp from the future (the clock stepped back by more than a few minutes) says nothing: the prune is due
    $ageMin = if ($st -and $st.Last -le $nowUtc.AddMinutes(5)) { [Math]::Max(0.0, ($nowUtc - $st.Last).TotalMinutes) } else { $null }
    if ($null -eq $ageMin) { return @{ Due = $true; Why = 'no earlier prune' } }
    if ($ageMin -ge $cfg.EveryHours * 60) { return @{ Due = $true; Why = "last prune $([int]($ageMin / 60)) h ago" } }
    if ($ageMin -ge $script:PruneLowDiskMinutes) {
        # the last probe of the machine (the file the queue keeps; read here, never asked for: a probe costs a call)
        $probe = Read-JsonFile (Join-Path $S.Dir "probe-$($m.Name).json")
        $free = if ($probe -and $probe.Ok) { ConvertTo-BoundedNumber $probe.FreeGb 0 1e9 } else { $null }
        $min = Get-MachineMinFreeGb $m $S.Ranking      # (the line admission uses: lib/job-lib.ps1)
        if ($null -ne $free -and $free -lt $min + $script:PruneLowDiskMarginGb) { return @{ Due = $true; Why = "disk: $free GB free, under $($min + $script:PruneLowDiskMarginGb) GB" } }
    }
    & $no 'not due'
}

# ---- the trigger: after a job ----
# The child's command line: the dispatcher's Node (default `node`) runs lib/hidden-run.js (no window ever), which runs this host's `mq job -Prune -Apply -Auto -Machine <m>`.
function Get-PruneChildLine($S, $m) {
    $d = Get-DispatcherInfo $S.Ranking
    $node = if ("$($d.Node)") { "$($d.Node)" } else { 'node' }
    $cmd = Get-Command $node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { throw "'$node' was not found (the dispatcher's Node): hidden-run.js cannot start" }
    $mq = Join-Path (Join-Path $script:JobMainRoot 'bin') 'mq.ps1'
    $inner = @($S.Exe, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mq, 'job', '-Prune', '-Apply', '-Auto', '-Machine', "$($m.Name)")
    @{ Exe = "$($cmd.Source)"; Args = (Join-QuotedArgs (@((Join-Path $PSScriptRoot 'hidden-run.js')) + $inner)); Cwd = "$($S.Top)"; Log = (Get-PrunePath $S.Dir "$($m.Name)" 'out.log') }
}
# Starts the child for machine $m; returns its pid. $S.PruneStart (a scriptblock: line -> pid) replaces the native start in the tests.
function Start-AutoPrune($S, $m) {
    $line = Get-PruneChildLine $S $m
    # the child's output file is kept small: a log older than 2 MB starts over
    try { $fi = New-Object IO.FileInfo $line.Log; if ($fi.Exists -and $fi.Length -gt 2MB) { $fi.Delete() } } catch { }
    if ($S.ContainsKey('PruneStart') -and $S.PruneStart) { return (& $S.PruneStart $line) }
    Start-DetachedHidden $line.Exe $line.Args $line.Cwd $line.Log
}
# After the job: for each worker it ran on, start the prune when it is due. Never throws and never writes to the pipeline: the job's exit code is not touched. A failure is one warning line.
function Invoke-AutoPruneAfterJob($S) {
    try {
        if ($S.Fake -or $env:MQ_REMOTE_RUN -or -not $S.Attempted) { return }
        foreach ($n in @($S.Attempted.Keys | Sort-Object { "$_" })) {
            $m = $S.Machines | Where-Object { $_.Name -eq $n } | Select-Object -First 1
            if (-not $m -or $m.Transport -notin 'ssh', 'local') { continue }      # (never the dispatcher: this controller's disk is its owner's)
            try {
                $due = Get-PruneDue $S $m
                if ($due.Due) { [void](Start-AutoPrune $S $m) }
            } catch { Write-JobLine "job: warning: the automatic prune of $n could not start ($(Format-MqOneLine $_.Exception.Message)); the job is not affected" }
        }
    } catch { try { Write-JobLine "job: warning: the automatic prune check failed ($(Format-MqOneLine $_.Exception.Message)); the job is not affected" } catch { } }
}

# While a job waits: a worker the queue refuses for its disk (`disk: N GB free`) gets no job, so no job ends there and Invoke-AutoPruneAfterJob never sees it. The wait loop calls this for it
# (through ctx.PruneDisk, set by job-main): the same due check, lock and stamp as the trigger after a job, and at most one start per $script:PruneLowDiskMinutes per machine in this process (the
# stamp and the lock keep the other processes to the same). A check that finds nothing due is not repeated for 30 s. It never throws, writes nothing to the pipeline, and costs the round
# a stat and a file read at most (the child is detached).
$script:PruneDiskNext = @{}      # machine -> the Stopwatch second before which this process does not look again
function Get-PruneClockSeconds { [Diagnostics.Stopwatch]::GetTimestamp() / [double][Diagnostics.Stopwatch]::Frequency }
function Invoke-AutoPruneOnDisk($S, $m) {
    try {
        if ($S.Fake -or $env:MQ_REMOTE_RUN -or -not $m -or $m.Transport -notin 'ssh', 'local') { return }
        $name = "$($m.Name)"; $at = Get-PruneClockSeconds
        if ($script:PruneDiskNext.ContainsKey($name) -and $at -lt [double]$script:PruneDiskNext[$name]) { return }
        $script:PruneDiskNext[$name] = $at + 30
        $due = Get-PruneDue $S $m
        if (-not $due.Due) { return }
        $script:PruneDiskNext[$name] = $at + 60 * $script:PruneLowDiskMinutes
        [void](Start-AutoPrune $S $m)
        Write-JobLine "job: $name is refused for its disk ($($due.Why)): its automatic prune is started in the background"
    } catch { try { Write-JobLine "job: warning: the automatic prune of $($m.Name) could not start ($(Format-MqOneLine $_.Exception.Message)); the job is not affected" } catch { } }
}

# ---- the child: `mq job -Prune -Apply -Auto -Machine <m>` ----
# What the real prune reports for the stamp: "N folders, X GB freed" (+ the git gc line when it failed), or why it did not run.
function Format-PruneResult($sum) {
    if (-not $sum) { return 'done (no summary)' }
    if ("$($sum.skipped)") { return "skipped: $($sum.skipped)" }
    $t = "$([int]$sum.folders) folders, $(([double]$sum.freedMb / 1024).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture)) GB freed"
    if ("$($sum.gc)" -like 'failed*' -or "$($sum.gc)" -like 'skipped*') { $t += "; git gc $("$($sum.gc)" -replace '\|', ': ')" }
    $t
}
# The real prune as a held child (it ends with this process) with the overall cap: past it the whole tree is ended. $S.PruneWorker (@{ Exe; Args }) replaces the command in the tests.
# Returns @{ Code; TimedOut; Summary }.
function Invoke-PruneWorker($S, [string]$machine, [int]$capSec) {
    $summary = Join-Path $S.Dir "prune-$machine.summary.json"
    Remove-Item -LiteralPath $summary -Force -ErrorAction SilentlyContinue
    $line = if ($S.ContainsKey('PruneWorker') -and $S.PruneWorker) { $S.PruneWorker }
            else { @{ Exe = $S.Exe; Args = (Join-QuotedArgs @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path (Join-Path $script:JobMainRoot 'bin') 'mq.ps1'), 'job', '-Prune', '-Apply', '-Machine', $machine)) } }
    $p = Start-HeldProcess $line.Exe $line.Args @{ MQ_PRUNE_SUMMARY = $summary }
    $timedOut = $false
    if (-not $p.WaitForExit($capSec * 1000)) { $timedOut = $true; Stop-JobHoldProcesses $p; [void]$p.WaitForExit(15000) }
    $sum = Read-JsonFile $summary
    Remove-Item -LiteralPath $summary -Force -ErrorAction SilentlyContinue
    @{ Code = $(if ($timedOut) { 124 } else { $p.ExitCode }); TimedOut = $timedOut; Summary = $sum }
}
# Runs in the detached child. One machine only. Returns the exit code: 0 also when another prune of the machine runs (nothing to do), 1 for a bad call; a prune that fails is the
# stamp's Result, not an exit code (nobody reads it).
function Invoke-AutoPruneChild($S) {
    $ms = @($S.Machines | Where-Object { $_.Transport -in 'ssh', 'local' })
    if ($ms.Count -ne 1) { Write-JobError '-Auto prunes exactly one worker: give -Machine <worker>'; return 1 }
    $name = "$($ms[0].Name)"
    $lock = Enter-PruneLock $S.Dir $name
    if (-not $lock) { Write-JobLine "prune: ${name}: another prune of it is running; nothing to do"; return 0 }
    $cap = if ($S.ContainsKey('PruneCapSeconds') -and [int]$S.PruneCapSeconds -gt 0) { [int]$S.PruneCapSeconds } else { Get-PruneCapSeconds }
    $before = Read-PruneStamp $S.Dir $name
    $ok = $false; $result = ''
    try {
        Write-JobLine "prune: ${name}: started $((Get-Date).ToString('s')), cap $cap s"
        $w = Invoke-PruneWorker $S $name $cap
        if ($w.TimedOut) { $result = "ended after the $cap s cap" }
        elseif ($w.Code -ne 0) { $result = "failed (exit $($w.Code)); see $(Split-Path -Leaf (Get-PrunePath $S.Dir $name 'out.log'))" }
        else { $result = Format-PruneResult $w.Summary; $ok = $true }
    } catch { $result = "failed ($(Format-MqOneLine $_.Exception.Message))" }
    finally {
        try { Write-PruneStamp $S.Dir $name $result $ok } catch { Write-JobLine "prune: ${name}: cannot write the stamp ($(Format-MqOneLine $_.Exception.Message))" }
        Add-PruneLogLine $S.Dir "$name`: $result$(if ($before) { " (the one before: $($before.Last.ToString('yyyy-MM-ddTHH:mm:ssZ')))" })"
        $lock.Dispose()
    }
    Write-JobLine "prune: ${name}: $result"
    0
}
