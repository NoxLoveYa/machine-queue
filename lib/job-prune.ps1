# The automatic disk cleanup of the workers (docs/scheduler.md "Disk", docs/config.md `Jobs.Prune`): a machine's remote folders are pruned (`mq job -Prune -Apply`) without anyone asking.
#   - After a `mq job` that ran on a worker, Invoke-AutoPruneAfterJob looks at that machine's stamp for this clone (`prune-<machine>-<8 hex of the clone's git dir>.json` in the jobs
#     folder: Last = UTC ticks of the last prune that ran to its end, Tried = one that failed or was skipped, At, Result, Ok). The prune is due when the last one is older than
#     Jobs.Prune.EveryHours (default 24) (and a failed or skipped try is older than an hour), or when the last probe of the machine shows free disk under MinFreeGb + 10 GB and the last
#     prune and try are older than 10 minutes. (The stamp is in the jobs folder, not in queue\: every *.json of queue\ is read as a ticket.)
#   - It never delays or changes the job: the prune is a detached child with no window (node lib/hidden-run.js, started by Start-DetachedHidden: it holds none of this process's pipes), and a
#     trigger that fails only warns. The child is `mq job -Prune -Apply -Auto -Machine <m>`: Invoke-AutoPruneChild. It takes `prune-<m>.lock` (a file held open by the owner, with its pid and start
#     inside: the OS frees it when the owner dies, so a dead owner's lock is taken over and a live one makes the second trigger do nothing), runs the real prune (`mq job -Prune -Apply -Machine <m>`)
#     as its own held child with a cap (Get-PruneCapSeconds, 30 minutes; past it the whole tree is ended), then writes the stamp and one line of prune.log. Its output goes to `prune-<m>.out.log`.
# Dot-source it from lib/job-main.ps1 (it needs job-lib.ps1, job-queue.ps1 and job-object.ps1).
$script:PruneLowDiskMarginGb = 10        # a machine whose free disk is under MinFreeGb + this is pruned before the day is out
$script:PruneLowDiskMinutes = 10         # ... but not more often than this
$script:PruneRetryMinutes = 60           # a prune that failed or was skipped is tried again after this (not after EveryHours)
function Get-PruneCapSeconds { 1800 }
# The agent `prune` call's own timeout (Invoke-JobPrune): 60 s under the cap, so the call ends (and the agent with it) before the cap ends the tree. At the cap the stamp would say "ended after
# the cap" while the agent ran on, and the next prune (the lock is free by then) could start beside it.
function Get-PruneCallSeconds { [Math]::Max(60, (Get-PruneCapSeconds) - 60) }
# (the config, Get-PruneConfig = Jobs.Prune in the ranking, is in lib/job-lib.ps1 with the rest of the ranking)

# ---- the stamp, the lock, the log (all in the jobs folder) ----
function Get-PrunePath([string]$dir, [string]$machine, [string]$kind) { Join-Path $dir "prune-$machine.$kind" }
# The stamp is per machine AND clone: the agent's prune handles one repository and clone's folders on the machine, and the jobs folder is shared by every project on this controller, so project A's
# prune says nothing of B's folders. The key is the first 8 hex of the SHA-1 of the clone's normalised git dir (the worktree's path when git cannot say), cached per worktree path.
$script:PruneCloneKeys = @{}
function Get-PruneCloneKey($S) {
    $top = "$($S.Top)"
    if ($script:PruneCloneKeys.ContainsKey($top)) { return $script:PruneCloneKeys[$top] }
    $c = ''; try { $c = "$(Get-CloneDir $top)" } catch { $c = '' }
    if (-not $c) { $c = Get-NormPath $top }
    $sha = [Security.Cryptography.SHA1]::Create()
    $key = (($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($c)) | Select-Object -First 4 | ForEach-Object { '{0:x2}' -f $_ }) -join '')
    $script:PruneCloneKeys[$top] = $key
    $key
}
function Get-PruneStampPath($S, [string]$machine) { Join-Path $S.Dir "prune-$machine-$(Get-PruneCloneKey $S).json" }
function ConvertTo-PruneTime($v) {
    if ("$v" -notmatch '^\d{1,18}$') { return $null }
    $t = [long]"$v"
    if ($t -le 0 -or $t -gt [DateTime]::MaxValue.Ticks) { return $null }
    New-Object DateTime $t, ([DateTimeKind]::Utc)
}
# The last automatic prune of a machine for this clone: @{ Last (UTC DateTime: the last prune that ran to its end, $null = none); Tried (UTC DateTime: the last one that failed or was skipped,
# $null = none); Result; Ok } or $null (no file, or one that is not a stamp: neither time).
function Read-PruneStamp($S, [string]$machine) {
    $j = Read-JsonFile (Get-PruneStampPath $S $machine)
    if (-not $j) { return $null }
    $last = ConvertTo-PruneTime $j.Last; $tried = ConvertTo-PruneTime $j.Tried
    if (-not $last -and -not $tried) { return $null }
    $freed = $null; if ($j.PSObject.Properties['FreedMb']) { $freed = ConvertTo-BoundedNumber $j.FreedMb 0 1e12 }
    @{ Last = $last; Tried = $tried; Result = "$($j.Result)"; Ok = [bool]($j.Ok -eq $true); FreedMb = $freed }
}
# Written whole or not at all (Write-AtomicText). $counted: the prune ran to its end (Last = now); one that failed or was skipped (the machine was not available) keeps the old Last and
# sets Tried = now, so the next trigger tries again after an hour and not after a day (Get-PruneDue). Default: $ok.
# $freedMb: what the prune that ran to its end freed (the disk trigger waits an hour after one that freed under 1 GB, Get-PruneDue); a failed or skipped try keeps the one stored with the old Last.
function Write-PruneStamp($S, [string]$machine, [string]$result, [bool]$ok, [datetime]$nowUtc = [DateTime]::UtcNow, $counted = $null, $freedMb = $null) {
    if ($null -eq $counted) { $counted = $ok }
    $now = $nowUtc.ToUniversalTime()
    $rec = [ordered]@{ At = $now.ToString('yyyy-MM-ddTHH:mm:ssZ'); Ok = $ok; Result = (Format-MqOneLine $result) }
    if ($counted) { $rec.Last = $now.Ticks; if ($null -ne $freedMb) { $rec.FreedMb = [Math]::Round([double]$freedMb, 1) } }
    else {
        $old = Read-PruneStamp $S $machine
        if ($old -and $old.Last) { $rec.Last = $old.Last.Ticks; if ($null -ne $old.FreedMb) { $rec.FreedMb = $old.FreedMb } }
        $rec.Tried = $now.Ticks
    }
    Write-AtomicText (Get-PruneStampPath $S $machine) ($rec | ConvertTo-Json -Compress)
}
# The lock (per machine: two clones' prunes of one machine run one after the other): the file is opened for writing with FileShare.Read and held for the life of the owner (the same trick as a
# lease), so a second opener fails while the owner lives and the OS drops the hold when it dies however it dies. Returns the open stream, or $null while another process holds it. The owner's
# pid and start (UTC ticks) are written inside. A contention is waited out for $waitMs (every 50 ms, as Enter-AdmitLock): Test-PruneRunning opens the file for an instant, and a child that
# met that must not give up as if a prune ran.
function Enter-PruneLock([string]$dir, [string]$machine, [int]$waitMs = 2000) {
    $path = Get-PrunePath $dir $machine 'lock'
    $sw = [Diagnostics.Stopwatch]::StartNew(); $fs = $null
    while (-not $fs) {
        try { $fs = New-Object IO.FileStream $path, 'OpenOrCreate', 'ReadWrite', 'Read' }
        catch { if (-not (Test-FileContention $_)) { throw }; if ($sw.ElapsedMilliseconds -ge $waitMs) { return $null }; Start-Sleep -Milliseconds 50 }
    }
    try {
        $bytes = (New-Object Text.UTF8Encoding $false).GetBytes((@{ pid = $PID; start = (Get-ProcessStart $PID) } | ConvertTo-Json -Compress))
        $fs.Position = 0; $fs.Write($bytes, 0, $bytes.Length); $fs.SetLength($bytes.Length); $fs.Flush()
    } catch { $fs.Dispose(); throw }
    $fs
}
function Test-PruneRunning([string]$dir, [string]$machine) { Test-LeaseFileHeld (Get-PrunePath $dir $machine 'lock') }
# One line per automatic prune in prune.log (best effort: a log that cannot be written is no error). EVERY writer takes `prune.log.lock` (2 s, 25-ms steps) around the append and the cut: the cut
# reads the lines under the lock, so a line appended meanwhile is never lost (a writer that does not get the lock in 2 s drops its line). Only past 400 lines the file is cut to the newest 200, written
# whole (Write-AtomicText).
function Add-PruneLogLine([string]$dir, [string]$text, [datetime]$nowUtc = [DateTime]::UtcNow, [string]$file = 'prune.log') {
    try {
        $path = Join-Path $dir $file
        $bytes = (New-Object Text.UTF8Encoding $false).GetBytes("$($nowUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')) $(Format-MqOneLine $text)`n")
        $lock = $null; $sw = [Diagnostics.Stopwatch]::StartNew()
        while (-not $lock) {
            try { $lock = New-Object IO.FileStream "$path.lock", 'OpenOrCreate', 'ReadWrite', 'None' }
            catch { if (-not (Test-FileContention $_) -or $sw.ElapsedMilliseconds -ge 2000) { throw }; Start-Sleep -Milliseconds 25 }
        }
        try {
            $fs = New-Object IO.FileStream $path, ([IO.FileMode]::Append), ([Security.AccessControl.FileSystemRights]::AppendData), ([IO.FileShare]::ReadWrite), 4096, ([IO.FileOptions]::None)
            try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
            $lines = @(); $rd = New-Object IO.FileStream $path, 'Open', 'Read', 'ReadWrite'
            try { $lines = @((New-Object IO.StreamReader($rd, [Text.Encoding]::UTF8)).ReadToEnd() -split "`n" | Where-Object { $_ }) } finally { $rd.Dispose() }
            if ($lines.Count -gt 400) { Write-AtomicText $path ((@($lines | Select-Object -Last 200) -join "`n") + "`n") }
        } finally { $lock.Dispose() }
    } catch { }
}
# For -Status: "never", "2026-12-16 10:00 (3 folders, 1.2 GB freed)", "tried 2026-12-16 10:00 (failed ...); last done: never" or "running now (pid N)": this clone's stamp.
function Get-PruneStatusText($S, [string]$machine) {
    $dir = $S.Dir
    $st = Read-PruneStamp $S $machine
    $fmt = { param($t) $t.ToLocalTime().ToString('yyyy-MM-dd HH:mm') }
    $last = if (-not $st) { 'never' }
            elseif (-not $st.Tried) { "$(& $fmt $st.Last) ($($st.Result))" }
            else { "tried $(& $fmt $st.Tried) ($($st.Result)); last done: $(if ($st.Last) { & $fmt $st.Last } else { 'never' })" }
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
    $st = Read-PruneStamp $S $m.Name
    $nowUtc = $nowUtc.ToUniversalTime()
    # a stamp from the future (the clock stepped back by more than a few minutes) says nothing: the prune is due
    $age = { param($t) if ($t -and $t -le $nowUtc.AddMinutes(5)) { [Math]::Max(0.0, ($nowUtc - $t).TotalMinutes) } else { $null } }
    $ageMin = & $age $(if ($st) { $st.Last } else { $null }); $triedMin = & $age $(if ($st) { $st.Tried } else { $null })
    # a prune that failed or was skipped (Tried) is tried again after an hour (the day-long wait is for one that ran), and not within 10 minutes whatever the disk says
    if (($null -eq $ageMin -or $ageMin -ge $cfg.EveryHours * 60) -and ($null -eq $triedMin -or $triedMin -ge $script:PruneRetryMinutes)) {
        return @{ Due = $true; Why = $(if ($null -eq $ageMin) { 'no earlier prune' } else { "last prune $([int]($ageMin / 60)) h ago" }) }
    }
    # a prune that freed under 1 GB while the disk stays low frees little again: the disk trigger waits the retry floor (an hour) after it, not 10 minutes
    $diskMin = if ($st -and $null -ne $st.FreedMb -and [double]$st.FreedMb -lt 1024) { $script:PruneRetryMinutes } else { $script:PruneLowDiskMinutes }
    if (($null -eq $ageMin -or $ageMin -ge $diskMin) -and ($null -eq $triedMin -or $triedMin -ge $script:PruneLowDiskMinutes)) {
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
# The clone's main worktree (the first of `git worktree list`, which is never removed), or $S.Top when git cannot say, the clone is bare or the folder is gone. The child names the clone by it
# (MQ_PRUNE_TOP) and starts in the jobs folder: the job's own worktree, which its owner may `git worktree remove` at once, is never the working folder of a process that runs for 30 minutes.
function Get-PruneCloneTop($S) {
    try {
        $block = @(); foreach ($l in @(git -C "$($S.Top)" worktree list --porcelain 2>$null)) { if ("$l".Trim() -eq '') { if ($block.Count) { break } } else { $block += "$l" } }
        $first = @($block | Where-Object { $_ -like 'worktree *' })[0]
        if ($first -and -not ($block -contains 'bare')) {
            $p = [IO.Path]::GetFullPath("$first".Substring(9).Trim())
            if (Test-Path -LiteralPath $p -PathType Container) { return $p }
        }
    } catch { }
    "$($S.Top)"
}
function Get-PruneChildLine($S, $m) {
    $d = Get-DispatcherInfo $S.Ranking
    $node = if ("$($d.Node)") { "$($d.Node)" } else { 'node' }
    $cmd = Get-Command $node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { throw "'$node' was not found (the dispatcher's Node): hidden-run.js cannot start" }
    $mq = Join-Path (Join-Path $script:JobMainRoot 'bin') 'mq.ps1'
    $inner = @($S.Exe, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mq, 'job', '-Prune', '-Apply', '-Auto', '-Machine', "$($m.Name)")
    @{ Exe = "$($cmd.Source)"; Args = (Join-QuotedArgs (@((Join-Path $PSScriptRoot 'hidden-run.js')) + $inner)); Cwd = "$($S.Dir)"; Top = (Get-PruneCloneTop $S); Prefix = "$($S.Prefix)"; Log = (Get-PrunePath $S.Dir "$($m.Name)" 'out.log') }
}
# Starts the child for machine $m; returns its pid. $S.PruneStart (a scriptblock: line -> pid) replaces the native start in the tests.
function Start-AutoPrune($S, $m) {
    $line = Get-PruneChildLine $S $m
    # the child's output file is kept small: a log older than 2 MB starts over
    try { $fi = New-Object IO.FileInfo $line.Log; if ($fi.Exists -and $fi.Length -gt 2MB) { $fi.Delete() } } catch { }
    # MQ_PRUNE_CHILD=1 in the child's environment is what lets `mq job -Prune -Apply -Auto` run (Invoke-Main refuses -Auto otherwise: by hand it would delete with no listing and no -Apply asked)
    # MQ_PRUNE_TOP: the clone the child prunes for (it starts in the jobs folder, see Get-PruneCloneTop)
    # MQ_PRUNE_PREFIX: the Prefix of the job that starts it (the child reads the config of the clone's main worktree, whose Prefix may differ on another branch: every folder would be `foreign`)
    $old = $env:MQ_PRUNE_CHILD; $env:MQ_PRUNE_CHILD = '1'
    $oldTop = $env:MQ_PRUNE_TOP; $env:MQ_PRUNE_TOP = $line.Top
    $oldPrefix = $env:MQ_PRUNE_PREFIX; if ($line.Prefix) { $env:MQ_PRUNE_PREFIX = $line.Prefix } else { Remove-Item Env:MQ_PRUNE_PREFIX -ErrorAction SilentlyContinue }
    try {
        if ($S.ContainsKey('PruneStart') -and $S.PruneStart) { return (& $S.PruneStart $line) }
        Start-DetachedHidden $line.Exe $line.Args $line.Cwd $line.Log
    } finally {
        if ($null -eq $old) { Remove-Item Env:MQ_PRUNE_CHILD -ErrorAction SilentlyContinue } else { $env:MQ_PRUNE_CHILD = $old }
        if ($null -eq $oldTop) { Remove-Item Env:MQ_PRUNE_TOP -ErrorAction SilentlyContinue } else { $env:MQ_PRUNE_TOP = $oldTop }
        if ($null -eq $oldPrefix) { Remove-Item Env:MQ_PRUNE_PREFIX -ErrorAction SilentlyContinue } else { $env:MQ_PRUNE_PREFIX = $oldPrefix }
    }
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
    $before = Read-PruneStamp $S $name
    # A prune of this machine and clone that ended after this child started (it held the lock first) did what this one was started for: nothing to do. The child's own start is the process's
    # (MQ_PRUNE_CHILD=1 is set only for the child the trigger starts); a caller in a test gives $S.ChildStartUtc; any other has none.
    $startUtc = if ($S.ContainsKey('ChildStartUtc') -and $S.ChildStartUtc) { ([datetime]$S.ChildStartUtc).ToUniversalTime() }
                elseif ("$env:MQ_PRUNE_CHILD" -eq '1') { [Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime() } else { $null }
    $newer = { param($t) [bool]($t -and $t -gt $startUtc -and $t -le [DateTime]::UtcNow.AddMinutes(5)) }      # (a stamp from the future says nothing, as in Get-PruneDue)
    if ($startUtc -and $before -and ((& $newer $before.Last) -or (& $newer $before.Tried))) {
        $lock.Dispose()
        Write-JobLine "prune: ${name}: pruned meanwhile (the stamp is newer than this child); nothing to do"
        Add-PruneLogLine $S.Dir "$name`: pruned meanwhile; nothing to do"
        return 0
    }
    $ok = $false; $counted = $false; $result = ''; $freed = $null
    try {
        Write-JobLine "prune: ${name}: started $((Get-Date).ToString('s')), cap $cap s"
        $w = Invoke-PruneWorker $S $name $cap
        if ($w.TimedOut) { $result = "ended after the $cap s cap" }
        elseif ($w.Code -ne 0) { $result = "failed (exit $($w.Code)); see $(Split-Path -Leaf (Get-PrunePath $S.Dir $name 'out.log'))" }
        else { $result = Format-PruneResult $w.Summary; $ok = $true; $counted = -not "$($w.Summary.skipped)"; if ($counted -and $w.Summary) { $freed = ConvertTo-BoundedNumber $w.Summary.freedMb 0 1e12 } }      # (a skipped prune, the machine not available, did nothing: it is tried again within the hour)
    } catch { $result = "failed ($(Format-MqOneLine $_.Exception.Message))" }
    finally {
        try { Write-PruneStamp $S $name $result $ok ([DateTime]::UtcNow) $counted $freed } catch { Write-JobLine "prune: ${name}: cannot write the stamp ($(Format-MqOneLine $_.Exception.Message))" }
        Add-PruneLogLine $S.Dir "$name`: $result$(if ($before -and $before.Last) { " (the one before: $($before.Last.ToString('yyyy-MM-ddTHH:mm:ssZ')))" })"
        $lock.Dispose()
    }
    Write-JobLine "prune: ${name}: $result"
    0
}
