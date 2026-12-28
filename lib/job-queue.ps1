# The shared state of the queue and its wait loop (docs/scheduler.md): leases (a slot is a file held open by the job's process, so the OS frees it when that process dies),
# tickets (a waiting job is a file), the probe cache, the admission under a machine's lock, and Invoke-JobQueue (wait for a turn, take a lease, run the attempt,
# retry an abandoned one elsewhere). No daemon: every waiting process reads the same files each second and computes the same assignment (Get-Assignments).
# Dot-source it after lib/job-lib.ps1 (and lib/config.ps1 for Get-JobsDir, the jobs folder).
. (Join-Path $PSScriptRoot 'controller-load.ps1')
function Initialize-JobsDir([string]$dir) {
    foreach ($d in 'lease', 'queue') { New-Item -ItemType Directory -Force (Join-Path $dir $d) | Out-Null }
    Remove-StaleTemp $dir
}
# A writer that died between its WriteAllText and its replace leaves `<file>.<pid>.tmp`: remove those older than 10 minutes (a live writer's is seconds old).
function Remove-StaleTemp([string]$dir) {
    $now = [DateTime]::UtcNow
    foreach ($d in $dir, (Join-Path $dir 'queue')) {
        Get-ChildItem -LiteralPath $d -Filter '*.tmp' -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '\.tmp$' -and (Get-AgeSeconds $now $_.LastWriteTimeUtc) -gt 600 } | Remove-Item -Force -ErrorAction SilentlyContinue
    }
    # the ticket files set aside as corrupt (Set-AsideBadTicket) are kept a week for a look
    Get-ChildItem -LiteralPath (Join-Path $dir 'queue') -Filter '*.bad' -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '\.bad$' -and (Get-AgeSeconds $now $_.LastWriteTimeUtc) -gt 604800 } | Remove-Item -Force -ErrorAction SilentlyContinue
    # the shared assignment of a ranking nobody waits with any more (a waiting process writes its file at least every 5 s; Get-SharedRound)
    Get-ChildItem -LiteralPath (Join-Path $dir 'queue') -Filter 'assign-*.json' -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^assign-[0-9A-F]{8}\.json$' -and (Get-AgeSeconds $now $_.LastWriteTimeUtc) -gt 3600 } | Remove-Item -Force -ErrorAction SilentlyContinue
}
# The age in seconds of something stamped $fileUtc (a file's LastWriteTimeUtc, a time another process wrote), at $nowUtc: both UTC, so a change of the local clock (the
# daylight-saving step, a time zone) never moves it. Local time minus local time is wrong across that step by an hour. A stamp from the future (a clock that stepped back)
# is age 0. A duration inside one process is a Stopwatch instead, never a clock difference. (remote/runner.ps1 and remote/agent.ps1 carry the same function: they ship alone.)
function Get-AgeSeconds([datetime]$nowUtc, [datetime]$fileUtc) { [Math]::Max(0.0, ($nowUtc.ToUniversalTime() - $fileUtc.ToUniversalTime()).TotalSeconds) }
# Writes the file whole or not at all: the text goes to `<path>.<pid>.tmp`, then File.Replace swaps it in (Move-Item -Force deletes first, so a
# reader could find no file). A reader that has the file open (FileShare.Read, no Delete) makes the swap fail for a moment: retried $tries times
# (default 80 x 25 ms, about 2 s; the job journal passes 8: a journal write must never hold a job up).
function Write-AtomicText([string]$path, [string]$text, [int]$tries = 80) {
    $tmp = "$path.$PID.tmp"
    [IO.File]::WriteAllText($tmp, $text, (New-Object Text.UTF8Encoding $false))
    for ($try = 0; ; $try++) {
        try {
            if (Test-Path -LiteralPath $path) { [IO.File]::Replace($tmp, $path, [NullString]::Value) } else { [IO.File]::Move($tmp, $path) }
            return
        } catch [IO.IOException], [UnauthorizedAccessException] {
            if ($try -ge $tries) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue; throw }
            Start-Sleep -Milliseconds 25
        }
    }
}
# A figure of a probe's `run=` line stored in the probe file: the number, 0 when the agent sent none (an older one) or text, NaN or a value out of range (never throws).
function ConvertTo-RunFigure($v) { $d = ConvertTo-BoundedNumber $v 0 1e7; if ($null -eq $d) { 0.0 } else { $d } }
function Read-JsonFile([string]$path) { try { [IO.File]::ReadAllText($path) | ConvertFrom-Json } catch { $null } }

# A process is "the same" when its pid lives and its start time is the recorded one (a reused pid is a stranger). The start is read from
# the process object, or when that is refused (a system or elevated process) from CIM (Win32_Process.CreationDate: the same instant).
# 0 = no such process; -1 = it lives but its start cannot be read (Get-HolderState says 'unknown': counted as alive for a while, never for ever: a lease is then judged by the
# hold on its file, a ticket by its age).
function Get-ProcessStart([int]$id) {
    # (the .NET call, not Get-Process: 40 waiting jobs ask for every ticket's holder each second, and the cmdlet costs 10 times as much)
    $p = $null; try { $p = [Diagnostics.Process]::GetProcessById($id) } catch { }
    if (-not $p) { return 0 }
    try { return $p.StartTime.ToUniversalTime().Ticks } catch { } finally { $p.Dispose() }
    # (-OperationTimeoutSec: a hung WMI call must not stall the admission lock of a machine, which reads the leases and tickets under it; a timeout counts as alive)
    try { $c = Get-CimInstance Win32_Process -Filter "ProcessId=$id" -OperationTimeoutSec 5 -ErrorAction Stop; if ($c -and $c.CreationDate) { return $c.CreationDate.ToUniversalTime().Ticks } } catch { }
    -1
}
function Test-Holder([int]$id, [long]$start) { (Get-HolderState $id $start) -ne 'gone' }
# 'alive' (the pid lives and has the recorded start), 'gone' (no such process, or another start: a stranger), 'unknown' (it lives, its start cannot be read).
function Get-HolderState([int]$id, [long]$start) {
    $now = Get-ProcessStart $id
    if ($now -eq 0) { return 'gone' }
    if ($now -lt 0) { return 'unknown' }
    if ([Math]::Abs($now - $start) -lt 20000000) { 'alive' } else { 'gone' }
}
# Is a lease file held open by its holder (Open-Lease opens it with FileShare.Read: nobody else may open it for writing)? The OS drops that hold when the holder dies, however
# it dies, so this is the answer where the process list cannot name the holder: a process that cannot be read must not keep a lease for ever. $true when it cannot be told.
function Test-LeaseFileHeld([string]$path) {
    if (-not $path) { return $true }
    try { $fs = New-Object IO.FileStream $path, 'Open', 'ReadWrite', 'None'; $fs.Dispose(); return $false }
    catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return $false }
    catch { return $true }
}
# How long a ticket whose holder cannot be told is kept (seconds since it was last written): a job gives up after its longest wait (Get-MaxWaitSeconds' default, 6 h), so a
# ticket older than that plus a margin has no waiter. Its holder was unreadable (a process of another session that the process list refuses).
function Get-UnknownHolderSeconds { 22200 }

# ---- leases ----
# A lease is a reservation (docs/scheduler.md "Leases and admission"): the JSON holds pid, start, ticket, worktree, class, command, since, slot and
# the job's memGb, threads, exclusive and admitted (UTC ticks). The slot number only names the file (1..MaxJobs); the room decides whether a job is admitted.
function Get-LeasePath([string]$dir, [string]$machine, [int]$slot) { Join-Path $dir "lease\$machine-$slot.lease" }
# The admission lock of a machine: `lease\<machine>.admit`, opened with FileShare.None (the OS frees it when its holder dies). Under it a dispatcher
# re-reads the leases, re-checks that its job fits and writes its lease, so two racing dispatchers never both take the last room. Retries every 50 ms
# for $waitMs; $null = not got (skip this round, the next poll tries again). Never held across a probe (a probe takes seconds).
function Enter-AdmitLock([string]$dir, [string]$machine, [int]$waitMs = 2000) {
    $path = Join-Path $dir "lease\$machine.admit"
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try { return (New-Object IO.FileStream $path, 'OpenOrCreate', 'ReadWrite', 'None') }
        catch { if (-not (Test-FileContention $_)) { throw (New-LeaseWriteError $_) } }
        if ($sw.ElapsedMilliseconds -ge $waitMs) { return $null }
        Start-Sleep -Milliseconds 50
    }
}
# Is this error another process holding the file (a sharing or lock violation)? That is contention: the caller waits. Anything else (access denied, no space, no such folder)
# is a failure that no wait ends.
function Test-FileContention($err) {
    $e = if ($err -is [Management.Automation.ErrorRecord]) { $err.Exception } else { $err }
    while ($e.InnerException -and $e -isnot [IO.IOException] -and $e -isnot [UnauthorizedAccessException]) { $e = $e.InnerException }
    ($e -is [IO.IOException]) -and $e -isnot [IO.FileNotFoundException] -and $e -isnot [IO.DirectoryNotFoundException] -and ((([int]$e.HResult) -band 0xFFFF) -in 32, 33)
}
# The error of a lease or admission file that cannot be written: Invoke-JobQueue ends the job on it (infrastructure, exit 3), with the cause in the text.
function New-LeaseWriteError($err) {
    $e = if ($err -is [Management.Automation.ErrorRecord]) { $err.Exception } else { $err }
    while ($e.InnerException -and $e -is [Management.Automation.MethodInvocationException]) { $e = $e.InnerException }
    New-Object IO.IOException ("cannot write the lease: " + (Format-MqOneLine $e.Message))
}
# The short-job jump accounts of a machine (R3, dynamic-jobs.md "Short jobs before a waiting gate"): `lease\<machine>.jumps` = { accounts: { <ticket id>: seconds } }: per held ticket, the
# expected run seconds of the short jobs that went first on the machine while it was held for that ticket. A holder that changes between rounds keeps its account. An older queue's file
# { id, seconds } is one account. Written only under the machine's admission lock. Returns @{ <ticket id> = seconds }, $null = none.
function Read-Jumps([string]$dir, [string]$machine) {
    $j = Read-JsonFile (Join-Path $dir "lease\$machine.jumps")
    if (-not $j) { return $null }
    $out = @{}
    # (an account whose seconds is no number is no account: that holder's jumps start over)
    $add = { param($id, $v) $s = ConvertTo-OptionalNumber $v; if ("$id" -and $null -ne $s -and -not [double]::IsNaN($s) -and -not [double]::IsInfinity($s) -and $s -ge 0) { $out["$id"] = [double]$s } }
    if ($j.PSObject.Properties['accounts'] -and $j.accounts -is [Management.Automation.PSCustomObject]) { foreach ($p in @($j.accounts.PSObject.Properties)) { & $add $p.Name $p.Value } }
    elseif ($j.PSObject.Properties['id'] -and $j.id) { & $add "$($j.id)" $j.seconds }
    if ($out.Count -eq 0) { return $null }
    $out
}
# $live (optional): the ids of the tickets that still wait; the accounts of the others are dropped (a ticket that ran or went away needs none). The asked holder always stays.
function Add-Jumps([string]$dir, [string]$machine, [string]$holder, [double]$seconds, [string[]]$live = $null) {
    $acc = Read-Jumps $dir $machine; if (-not $acc) { $acc = @{} }
    if ($null -ne $live) { foreach ($k in @($acc.Keys)) { if ($k -ne $holder -and @($live) -notcontains $k) { $acc.Remove($k) } } }
    $acc[$holder] = $seconds + $(if ($acc.ContainsKey($holder)) { [double]$acc[$holder] } else { 0.0 })
    Write-AtomicText (Join-Path $dir "lease\$machine.jumps") ((@{ accounts = $acc } | ConvertTo-Json -Compress))
}
# Takes the first free slot of the machine (from $firstSlot up to $slots): the file is opened for writing with FileShare.Read, so a second opener (even in the
# same process) fails while the first lives. Returns @{ Stream; Slot; Info } or $null. A slot whose last holder closed it less than
# Get-ClosedKeepSeconds ago is taken only when no other slot is free: its closed record (Close-Lease) still explains a runner that a cached probe saw.
function Open-Lease([string]$dir, [string]$machine, [int]$slots, $info, [int]$firstSlot = 1) {
    $keep = [long]((Get-ClosedKeepSeconds) * 1e7); $nowT = [DateTime]::UtcNow.Ticks
    foreach ($pass in 1, 2) {
        for ($n = $firstSlot; $n -le $slots; $n++) {
            try { $fs = New-Object IO.FileStream (Get-LeasePath $dir $machine $n), 'OpenOrCreate', 'ReadWrite', 'Read' }
            catch { if (Test-FileContention $_) { continue }; throw (New-LeaseWriteError $_) }
            if ($pass -eq 1 -and $fs.Length -gt 0) {
                $text = ''; try { $text = (New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8, $false, 1024, $true)).ReadToEnd() } catch { }
                $rec = $null; try { $rec = $text | ConvertFrom-Json } catch { }
                $age = if ($rec -and $rec.PSObject.Properties['closed']) { $nowT - (ConvertTo-OptionalTicks $rec.closed) } else { [long]::MaxValue }
                if ($age -lt $keep -and $age -ge -[long]((Get-ClosedSkewSeconds) * 1e7)) { $fs.Dispose(); continue }
            }
            $info.slot = $n
            $bytes = (New-Object Text.UTF8Encoding $false).GetBytes(($info | ConvertTo-Json -Compress))
            # (written over the old text, then cut: a reader never finds the file empty, which reads as a lease that was never run)
            try { $fs.Position = 0; $fs.Write($bytes, 0, $bytes.Length); $fs.SetLength($bytes.Length); $fs.Flush() }
            catch { $fs.Dispose(); throw (New-LeaseWriteError $_) }
            return @{ Stream = $fs; Slot = $n; Info = $info }
        }
    }
    $null
}
# How long (seconds) a closed lease's record is kept for the room: a cached probe is at most ProbeSeconds (30) old plus the probe itself (5), and the next
# probe sees the runner gone.
function Get-ClosedKeepSeconds { 120 }
# Gives the slot back. The file keeps the lease's JSON plus `closed` (UTC ticks): a lease file is "held" while its holder's pid lives, so a job that goes
# on to another attempt, or tries again on the same machine, would otherwise still count as holding this slot; with `closed` Get-HeldLeases skips it, and
# Get-ClosedLeases lists it for Get-MachineRoom (the cached probe may still count the finished job's runner). -Discard: the lease never ran a job (an
# admission that failed after the file was written): the file is emptied.
function Close-Lease($lease, [switch]$Discard) {
    try {
        if ($Discard -or -not $lease.Info) { $lease.Stream.SetLength(0) }
        else {
            $rec = [ordered]@{}; foreach ($k in $lease.Info.Keys) { $rec[$k] = $lease.Info[$k] }
            $rec['closed'] = [DateTime]::UtcNow.Ticks
            $bytes = (New-Object Text.UTF8Encoding $false).GetBytes(($rec | ConvertTo-Json -Compress))
            # (written over the old text, then cut: a reader never finds the file empty, the mark of a lease that never ran)
            $lease.Stream.Position = 0; $lease.Stream.Write($bytes, 0, $bytes.Length); $lease.Stream.SetLength($bytes.Length)
        }
        $lease.Stream.Flush()
    } catch { }
    $lease.Stream.Dispose()
}
# The lease files of a machine as JSON objects ($null entries left out); a file that cannot be opened or read is skipped.
function Read-LeaseRecords([string]$dir, [string]$machine) {
    $out = @()
    # (the -Filter wildcard alone would let machine `mini` pick up `mini-extra-1.lease`)
    $mine = '^' + [regex]::Escape($machine) + '-\d+\.lease$'
    foreach ($f in Get-ChildItem (Join-Path $dir 'lease') -Filter "$machine-*.lease" -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $mine }) {
        try { $fs = New-Object IO.FileStream $f.FullName, 'Open', 'Read', 'ReadWrite' } catch { continue }
        try { $text = (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        if (-not $text) { continue }
        # (parsed once per change of the text, as the tickets are: every waiting process reads the leases of every machine each second; the caller gets a copy)
        $cached = $script:LeaseParseCache[$f.FullName]
        if ($cached -and $cached.Text -ceq $text) { $rec = $cached.Rec.PSObject.Copy() }
        else {
            try { $rec = ($text | ConvertFrom-Json) } catch { continue }
            if ($rec -is [pscustomobject]) { if ($script:LeaseParseCache.Count -gt 500) { $script:LeaseParseCache = @{} }; $script:LeaseParseCache[$f.FullName] = @{ Text = $text; Rec = $rec.PSObject.Copy() } }
        }
        if ($rec) { $rec | Add-Member -NotePropertyName leaseFile -NotePropertyValue $f.FullName -Force; $out += $rec }
    }
    $out
}
$script:LeaseParseCache = @{}
# The holder of a state file's record (a lease's `pid` and `start`, a ticket's `Pid` and `Start`): @{ Pid; Start }, or $null when a field is no whole number (a file that parses but
# has a wrong type in it: every reader skips it, none may throw on it). A missing start is 0; the start of a process whose start cannot be read is -1.
function ConvertTo-OptionalLong($v) { if ($null -ne $v -and $v -isnot [bool] -and "$v" -match '^-?\d{1,18}$') { [long]"$v" } else { $null } }
function Get-RecordHolder($r) {
    $p = [long]0; if ($null -ne $r.pid -and "$($r.pid)" -ne '') { $p = ConvertTo-OptionalLong $r.pid }
    if ($null -eq $p -or $p -lt 0 -or $p -gt [int]::MaxValue) { return $null }
    $s = [long]0; if ($null -ne $r.start -and "$($r.start)" -ne '') { $s = ConvertTo-OptionalLong $r.start }
    if ($null -eq $s) { return $null }
    @{ Pid = [int]$p; Start = [long]$s }
}
# A lease record that Get-HeldLeases can judge: closed, or without a pid (no lease), or with a holder that parses.
function Test-LeaseRecordUsable($rec) { [bool]($rec.PSObject.Properties['closed'] -or -not $rec.pid -or (Get-RecordHolder $rec)) }
# The leases that are in use now (their holder's pid lives): information for -Status and for the free-slot count. The file's last
# JSON is the holder's; a file whose holder died, or one that was closed, is not listed; one whose pid or start is no number is skipped.
function Get-HeldLeases([string]$dir, [string]$machine) {
    $held = @()
    foreach ($i in (Read-LeaseRecords $dir $machine)) {
        if ($i.PSObject.Properties['closed']) { continue }
        if (-not $i.pid) { continue }
        $hd = Get-RecordHolder $i; if (-not $hd) { continue }
        $hs = Get-HolderState $hd.Pid $hd.Start
        # a holder whose start the process list will not give: the file's own hold says whether it lives (a dead one's lease must not count for ever)
        if ($hs -eq 'alive' -or ($hs -eq 'unknown' -and (Test-LeaseFileHeld "$($i.leaseFile)"))) { $held += $i }
    }
    $held
}
# The leases of the machine that were closed in the last Get-ClosedKeepSeconds (Get-MachineRoom's $closed).
function Get-ClosedLeases([string]$dir, [string]$machine) {
    $nowT = [DateTime]::UtcNow.Ticks
    $from = $nowT - [long]((Get-ClosedKeepSeconds) * 1e7)
    # a stamp in the future (the clock stepped back) is no recent close: it would reserve room until the clock caught up. A skew of a minute is allowed (two clocks' rounding).
    $to = $nowT + [long]((Get-ClosedSkewSeconds) * 1e7)
    @(Read-LeaseRecords $dir $machine | Where-Object { $_.PSObject.Properties['closed'] -and (ConvertTo-OptionalTicks $_.closed) -gt $from -and (ConvertTo-OptionalTicks $_.closed) -le $to })
}
function Get-ClosedSkewSeconds { 60 }
# Puts the run id (and the folder the job was started from) into the lease the holder still has open, so `mq machine disable --now` can stop the run. The new text is
# longer than the old (it only adds fields) and is written over it before the length is set, so a reader never sees an empty or cut file.
function Set-LeaseRun($lease, [string]$run, [string]$cwd) {
    try {
        if ("$($lease.Info['run'])" -ceq $run -and "$($lease.Info['cwd'])" -ceq $cwd) { return }      # (the admission already wrote both)
        $lease.Info['run'] = $run; $lease.Info['cwd'] = $cwd
        $bytes = (New-Object Text.UTF8Encoding $false).GetBytes(($lease.Info | ConvertTo-Json -Compress))
        $lease.Stream.Position = 0; $lease.Stream.Write($bytes, 0, $bytes.Length); $lease.Stream.SetLength($bytes.Length); $lease.Stream.Flush()
    } catch { }
}
# A direct run's lease (docs/scheduler.md, "Direct runs"). `mq remote` without -Journal (a run the queue did not place) takes the lease the queue would have written for its
# class, so the room counts it and the run is never an orphan: the memory and threads of the class's need (the learned figure when there is one), `run` = its run id, `direct` = true.
# It is not admitted (a person asked for the run, the room is not asked) but it is written under the machine's admission lock, so a dispatcher that is placing a job sees it.
# The lock is waited for $lockWaitMs (10 s: a dispatcher holds it for the milliseconds of one admission); when it is still held the lease is written without it and the returned
# record says `Unlocked` (a dispatcher placing a job at that moment may miss the lease for one round).
# The capacity comes from the machines file or, failing that, from the cached probe file as it is (a probe is never made here). Returns Open-Lease's @{ Stream; Slot; Info } for
# Close-Lease (plus Unlocked, Over), or $null (the reason in $Why.Value when $Why is a [ref]): a live lease already names this run (-Attach of a run that is followed), or every slot
# file is held. With the MaxJobs slots held, the lease takes an OVER-CAP slot (MaxJobs+1 .. 2 x MaxJobs, `over` = true in the file, `Over` in the record): the run is a person's, it
# goes on, and the room counts it (Jobs above Cap: no free slot, its memory and threads reserved) until it ends. Throws a "cannot write the lease" error when the files cannot be
# written: the caller prints it and goes on.
# $worktreePath: the worktree's path, for the learning key (a command that names it is keyed as the queue keys it: Get-TicketNeedKeys).
# $checkout: the folder mode the run uses (`mq remote -Checkout`): the lease records it (`checkout`), so the machine state's Worktrees counts the run's shared folder or not whatever its class says; '' = the class's.
function Open-DirectLease([string]$dir, $m, [string]$runId, [string]$class, $Ranking, [string[]]$command, [string]$worktree, [string]$cwd, [string]$entryId = '', [string]$worktreePath = '', $Why = $null, [int]$lockWaitMs = 10000, [string]$checkout = '') {
    Initialize-JobsDir $dir
    $lock = Enter-AdmitLock $dir $m.Name $lockWaitMs
    try {
        # (under the lock: two attachers of one run cannot both pass this check)
        if (Test-RunLeased $dir $m.Name $runId) { if ($Why) { $Why.Value = "a live lease on $($m.Name) already names run $runId" }; return $null }
        $probe = Read-JsonFile (Join-Path $dir "probe-$($m.Name).json")
        $cap = Get-MachineCapacity $probe $m $Ranking
        Set-RankingNeedStore $Ranking $dir
        $nk = $null
        if (Test-Path -LiteralPath 'function:Get-TicketNeedKeys') { try { $kc = Get-NeedKeyConfig $Ranking; $kc.Worktree = "$worktreePath"; $nk = Get-TicketNeedKeys @($command) $class $kc } catch { $nk = $null } }
        $need = Get-TicketNeed ([pscustomobject]@{ Class = $class; Command = @($command); Worktree = $worktree; NeedKey = $nk }) $m $Ranking $cap
        $info = [ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); ticket = $entryId; worktree = $worktree; class = $class; command = (@($command) -join ' '); since = (Get-Date).ToString('s'); slot = 0
            memGb = $need.MemGb; threads = $need.Threads; grant = (Get-NeedGrant $need); exclusive = [bool]$need.Exclusive; admitted = [DateTime]::UtcNow.Ticks
            from = "$($need.From)"; runs = [int]$need.Runs; run = $runId; cwd = $cwd; direct = $true
            checkout = $(if ($checkout -eq 'per-run' -or $checkout -eq 'shared') { $checkout } else { Get-ClassCheckout $class $m.Name $Ranking }) }
        $maxJobs = Get-MachineCap $m
        $lease = Open-Lease $dir $m.Name $maxJobs $info
        if ($lease) { $lease.Over = $false }
        else {
            $info['over'] = $true
            $lease = Open-Lease $dir $m.Name (2 * $maxJobs) $info ($maxJobs + 1)
            if ($lease) { $lease.Over = $true } else { $info.Remove('over'); if ($Why) { $Why.Value = "every lease slot of $($m.Name) is held (MaxJobs $maxJobs, and as many extra ones)" } }
        }
        if ($lease) { $lease.Unlocked = -not $lock }
        $lease
    } finally { if ($lock) { $lock.Dispose() } }
}
# Does a live lease of the machine already name this run (its holder follows it)? `mq remote -Attach` of such a run opens none.
function Test-RunLeased([string]$dir, [string]$machine, [string]$runId) {
    [bool](@(Get-HeldLeases $dir $machine | Where-Object { $_.PSObject.Properties['run'] -and "$($_.run)" -eq $runId }).Count)
}

# ---- `mq machine disable --now`: stop the runs of a machine and give their jobs back to placement ----
# The marker <jobs dir>\stopnow\<machine>.json ({ machine, reason, at (UTC ticks) }) says every attempt on that machine admitted before `at` is to end. The attempt
# ends because the run is stopped (`mq remote -Stop <run> -Internal`: infrastructure, exit 3; a fake machine's attempt reads the marker itself), and the queue loop,
# seeing the marker newer than its lease, gives the job back as a new round (Requeue) instead of retrying it on the same machine or excluding the machine.
function Get-StopNowPath([string]$dir, [string]$machine) { Join-Path $dir "stopnow\$machine.json" }
function Read-StopNow([string]$dir, [string]$machine) { Read-JsonFile (Get-StopNowPath $dir $machine) }
# The marker when it was written at or after $admittedTicks (the lease's `admitted`), else $null. At or after: the machine file is rewritten before the marker, so a lease admitted on
# the same clock tick as the marker was admitted before the disable took effect, and the clock's resolution must not decide.
function Get-StopNowAfter([string]$dir, [string]$machine, [long]$admittedTicks) {
    $mk = Read-StopNow $dir $machine
    $at = if ($mk) { ConvertTo-OptionalTicks $mk.at } else { [long]0 }
    if ($at -gt 0 -and $at -ge $admittedTicks) { $mk } else { $null }
}
# Writes the marker, then calls $StopRun (scriptblock machine run cwd -> @{ Ok; Text }) for each live lease of the machine that names a run. Returns one
# @{ Worktree; Run; Ok; Text } per live lease (Run is '' for a lease with no run id: a fake machine, a local run, a job not started yet; its attempt ends by the marker).
function Request-MachineStopNow([string]$dir, [string]$machine, [string]$reason, [scriptblock]$StopRun = $null) {
    New-Item -ItemType Directory -Force (Join-Path $dir 'stopnow') | Out-Null
    $rec = [ordered]@{ machine = $machine; reason = $reason; at = [DateTime]::UtcNow.Ticks }
    Write-AtomicText (Get-StopNowPath $dir $machine) ($rec | ConvertTo-Json -Compress)
    $out = @()
    foreach ($l in @(Get-HeldLeases $dir $machine)) {
        $run = if ($l.PSObject.Properties['run']) { "$($l.run)" } else { '' }
        $r = @{ Worktree = "$($l.worktree)"; Run = $run; Ok = $true; Text = '' }
        if ($run -and $StopRun) {
            try { $s = & $StopRun $machine $run $(if ($l.PSObject.Properties['cwd']) { "$($l.cwd)" } else { '' }); $r.Ok = [bool]$s.Ok; $r.Text = "$($s.Text)" }
            catch { $r.Ok = $false; $r.Text = $_.Exception.Message }
        }
        $out += $r
    }
    $out
}

# A ticket carries its class as its own project's ranking defines it (`Def`): another project on the same jobs folder may give the name another meaning, or none.
function Get-TicketDefinition([string]$class, $Ranking) { @{ Class = (Remove-EntryEnv $Ranking.Classes[$class]); Needs = $(if ($Ranking.Needs) { $Ranking.Needs[$class] }) } }
# A class's table without its entries' `Env`: a variable changes neither where nor when a job runs, the job's owner sets it from its own ranking, and projects that
# differ only there mean the same class. Also applied to a ticket's Def (an older queue version wrote it with Env).
function Remove-EntryEnv($classTable) {
    if ($null -eq $classTable) { return $null }
    $t = ConvertTo-Table $classTable
    $out = @{}
    foreach ($m in @($t.Keys)) {
        $e = $t[$m]
        if ($e -is [Collections.IDictionary]) { $e = @{} + $e; $e.Remove('Env') }
        $out[$m] = $e
    }
    $out
}
function ConvertTo-Table($v) {
    if ($v -is [Management.Automation.PSCustomObject]) { $h = @{}; foreach ($p in $v.PSObject.Properties) { $h[$p.Name] = ConvertTo-Table $p.Value }; return $h }
    if ($v -is [array]) { return , @($v | ForEach-Object { ConvertTo-Table $_ }) }
    $v
}
# The ranking a ticket is judged by: $Ranking, with the ticket's own class table and need where they differ (a reader with its own definition would keep a slot for a job
# its owner never places there, or never honour the hold of an old one). Get-Assignments and the wait loop use it.
function Get-TicketRanking($t, $Ranking) {
    $def = Get-Field $t 'Def'
    if (-not $def) { return $Ranking }
    $class = "$($t.Class)"
    if ((Format-SignatureValue (Get-TicketDefinition $class $Ranking)) -ceq (Format-SignatureValue @{ Class = (Remove-EntryEnv $def.Class); Needs = $def.Needs })) { return $Ranking }
    $r = $Ranking.Clone(); $r.Classes = @{} + $Ranking.Classes; $r.Needs = @{} + $Ranking.Needs
    $r.Classes[$class] = ConvertTo-Table $def.Class
    if ($def.Needs) { $r.Needs[$class] = ConvertTo-Table $def.Needs } else { $r.Needs.Remove($class) }
    $r
}
# ---- tickets ----
function New-TicketId { (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmssfff') + '-' + $PID + '-' + (-join ((1..3) | ForEach-Object { '{0:x}' -f (Get-Random -Maximum 16) })) }
function New-Ticket([string]$dir, [hashtable]$f) {
    $t = [ordered]@{
        Id = New-TicketId; Time = [DateTime]::UtcNow.Ticks; Pid = $PID; Start = (Get-ProcessStart $PID)
        Worktree = $f.Worktree; Class = $f.Class; Group = "$($f.Group)"; Only = "$($f.Only)"; Pinned = @($f.Pinned | Where-Object { $_ } | ForEach-Object { "$_" }); Exclude = @(); Running = $false; Command = ($f.Command -join ' ')
        Turn = (Get-NewTicketTurn @(Get-Tickets $dir) "$($f.Worktree)" "$($f.Group)")
    }
    # the learning key (Get-TicketNeedKeys), worked out once here so every dispatcher that reads the ticket looks the same history up; none (no key, an older caller): a reader works it out
    if ($f.NeedKey) { $t['NeedKey'] = $f.NeedKey }
    if ($f.Def) { $t['Def'] = $f.Def }      # (Get-TicketRanking: how a process of another project reads the ticket's class)
    # the toolchain the ticket's dispatcher compares (its controller's id), or the no-rule marker (Get-NoToolchainMarker): every dispatcher that reads the ticket skips a machine whose
    # toolchain differs (Get-TicketToolchainRefusal). A ticket without the field is an older queue version's: no toolchain check per ticket.
    if ($f.ContainsKey('Toolchain')) { $t['Toolchain'] = "$($f.Toolchain)" }
    # `Channel`: the project's `Toolchain` (the key of the probe cache's `Toolchains` map): the id above is compared with the worker's id of THIS channel. A ticket without it is an
    # older version's: its id is compared with the state's `Rustc`.
    if ($f.ContainsKey('Channel') -and "$($f.Channel)") { $t['Channel'] = "$($f.Channel)" }
    # An exclusive class's ticket carries its hold: `Exclusive`, `FirstChoice` (the machine it holds first, from the ranking of the process that queues it) and `HoldOrder` (the class's machines in the order
    # it holds them, Get-ClassHoldOrder). Every process that reads the ticket keeps the first of them that is free for it (Get-TicketCarriedOrder, Get-FirstChoice), even one whose own ranking has no such
    # class or ranks the machines otherwise (another project's jobs would fill the machine for ever, or another machine would be held); released while the machine's back-off stands.
    if ($f.ContainsKey('Exclusive') -and $f.Exclusive -eq $true -and $f.ContainsKey('FirstChoice') -and "$($f.FirstChoice)") {
        $t['Exclusive'] = $true; $t['FirstChoice'] = "$($f.FirstChoice)"
        if ($f.ContainsKey('HoldOrder') -and @($f.HoldOrder | Where-Object { $_ }).Count) { $t['HoldOrder'] = @($f.HoldOrder | Where-Object { $_ } | ForEach-Object { "$_" }) }
    }
    Write-AtomicText (Join-Path $dir "queue\$($t.Id).json") ($t | ConvertTo-Json -Compress -Depth 8)
    [pscustomobject]$t
}
# The needs store for this poll, where Get-TicketNeed reads it (Ranking.NeedStore; Read-NeedStore caches it by its write time, so a poll costs a stat): $null with
# Jobs.Learn.Enabled = $false, with no store, or when the file cannot be used (Read-NeedStore warns once and the class table applies).
function Set-RankingNeedStore($Ranking, [string]$dir) {
    $s = $null
    if ((Get-LearnConfig $Ranking).Enabled -and (Test-Path -LiteralPath 'function:Read-NeedStore')) { try { $s = Read-NeedStore $dir } catch { $s = $null } }
    $Ranking['NeedStore'] = $s
}
function Save-Ticket([string]$dir, $t) { Write-AtomicText (Join-Path $dir "queue\$($t.Id).json") ($t | ConvertTo-Json -Compress -Depth 8) }
function Remove-Ticket([string]$dir, $t) { Remove-Item -Force (Join-Path $dir "queue\$($t.Id).json") -ErrorAction SilentlyContinue }
# Live tickets; a ticket whose process is gone is deleted (the waiter was killed), and so is a file that is no ticket (torn or corrupt) once it is 10 minutes old (its
# waiter, if it lives, wrote it again long before: Invoke-JobQueue checks its own ticket every round). A ticket whose process lives but whose start cannot be read is kept
# for Get-UnknownHolderSeconds after it was last written, not for ever.
$script:TicketParseCache = @{}
function Get-Tickets([string]$dir) {
    $out = @()
    $nowUtc = [DateTime]::UtcNow
    if ($script:TicketParseCache.Count -gt 500) { $script:TicketParseCache = @{} }
    foreach ($f in Get-ChildItem (Join-Path $dir 'queue') -Filter '*.json' -ErrorAction SilentlyContinue) {
        if ($f.Name -match '^assign(-[0-9A-F]{8})?\.json$') { continue }      # (the shared assignment of a round, Get-SharedRound: no ticket)
        # a file that cannot be read now (its writer swaps it in) is skipped for this round, never judged bad
        $text = $null; try { $text = [IO.File]::ReadAllText($f.FullName) } catch { continue }
        # A good ticket's text is parsed once per change (a waiting process reads every ticket each second, and the parse is most of the cost: 40 waiting jobs = 40 x 40 parses a second);
        # the holder is asked every time. The caller gets a copy: it may change the object.
        $cached = $script:TicketParseCache[$f.FullName]
        if ($cached -and $cached.Text -ceq $text) { $t = $cached.Ticket.PSObject.Copy() }
        else {
            $t = $null; try { $t = $text | ConvertFrom-Json } catch { }
            $age = Get-AgeSeconds $nowUtc $f.LastWriteTimeUtc
            if (-not $t -or -not $t.Id) { Set-AsideBadTicket $f $age; continue }
            # a file that parses but has a wrong type in it (an id that is no name, a Pid, Start, Time or Turn that is no number) is no ticket either: no reader may throw on it
            $bad = Get-TicketFieldProblem $t
            if ($bad) { Set-AsideBadTicket $f $age $bad; continue }
            $script:TicketParseCache[$f.FullName] = @{ Text = $text; Ticket = $t.PSObject.Copy() }
        }
        $age = Get-AgeSeconds $nowUtc $f.LastWriteTimeUtc
        $hd = Get-RecordHolder $t
        $hs = Get-HolderState $hd.Pid $hd.Start
        if ($hs -eq 'gone' -or ($hs -eq 'unknown' -and $age -gt (Get-UnknownHolderSeconds))) { Remove-Item -Force $f.FullName -ErrorAction SilentlyContinue; continue }
        $out += $t
    }
    $out
}
# One line `<tool>: WARNING: <text>` for a state file that is bad (the tool name is the journal's: `job`, or `mq remote`'s own).
function Write-StateWarning([string]$text) { Write-Host "$(if ($script:JournalWho) { $script:JournalWho } else { 'job' }): WARNING: $text" }
# A file in the queue folder that is no ticket (empty, cut off, not JSON, no Id): one WARNING for it (once per file and process); it is kept while young, set aside as
# `<name>.bad` once it is older than Get-BadTicketGraceSeconds (kept for a look; Remove-StaleTemp deletes it after a week), and deleted when it is older than 10 minutes
# (its waiter, if it lives, wrote it again long before).
$script:BadTicketSeen = @{}
function Set-AsideBadTicket($file, [double]$age, [string]$cause = 'unreadable, not a ticket') {
    $name = $file.Name
    $how = ''
    if ($age -gt 600) { Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue; if (-not (Test-Path -LiteralPath $file.FullName)) { $how = 'removed' } }
    elseif ($age -gt (Get-BadTicketGraceSeconds)) { try { Move-Item -LiteralPath $file.FullName -Destination "$($file.FullName).bad" -Force -ErrorAction Stop; $how = "set aside as $name.bad" } catch { } }
    if (-not $how) { $how = "skipped (set aside as $name.bad if it stays $(Get-BadTicketGraceSeconds) s)" }
    if (-not $script:BadTicketSeen.ContainsKey($name)) {
        $script:BadTicketSeen[$name] = $true
        Write-StateWarning "ticket file $name is corrupt ($cause); $how"
    }
}
# The first field of a parsed ticket that has the wrong type, as text ("Pid is not a number"), or '' when every field the readers cast is fine. A field that is missing is no problem (a
# ticket of an older version, or a test's: it reads as 0 or none).
function Get-TicketFieldProblem($t) {
    if (($t.Id -isnot [string] -and $t.Id -isnot [int] -and $t.Id -isnot [long]) -or "$($t.Id)" -notmatch '^[^\\/:*?"<>|\s]{1,200}$') { return 'Id is not a name' }
    if ($null -eq (Get-RecordHolder $t)) { return $(if ($null -eq (ConvertTo-OptionalLong $t.Start) -and "$($t.Start)" -ne '') { 'Start is not a number' } else { 'Pid is not a number' }) }
    foreach ($f in @(@('Time', 9.2e18), @('Turn', 1e9))) { $v = $t.PSObject.Properties[$f[0]]; if ($v -and $null -ne $v.Value -and "$($v.Value)" -ne '' -and -not (Test-NumberWithin $v.Value $f[1])) { return "$($f[0]) is not a number" } }
    ''
}
# Is $v a number (or the text of a whole one, up to 18 digits) whose size is under $limit?
function Test-NumberWithin($v, [double]$limit) {
    if ($v -is [long] -or $v -is [int] -or $v -is [double] -or $v -is [decimal]) { $d = [double]$v; return (-not [double]::IsNaN($d) -and [Math]::Abs($d) -lt $limit) }
    "$v" -match '^-?\d{1,18}$' -and [Math]::Abs([double]"$v") -lt $limit
}
# A young bad file is kept in place (its owner, if it lives, writes it again at its next round: Test-OwnTicketIntact); one that stays this long is set aside.
function Get-BadTicketGraceSeconds { 60 }
# Is the ticket file on disk this job's own, whole ticket? (Another process deletes a ticket whose holder it cannot read; a torn or corrupt file is no ticket.)
function Test-OwnTicketIntact([string]$dir, $ticket) {
    $t = Read-JsonFile (Join-Path $dir "queue\$($ticket.Id).json")
    [bool]($t -and "$($t.Id)" -eq "$($ticket.Id)")
}

# ---- probe cache: at most one probe per machine per ProbeSeconds, shared by all sessions ----
# $probeFn: scriptblock m -> @{ Ok; Rustc; FreeGb; MemFreeGb; CpuPct; Busy; Ac; Runners; Heavy; HeavyHeap; HeavyCpu; Error }. The first process to find the cache old takes
# probe-<m>.lock and probes; the others wait for the fresh file (at most 10 s, then use what is there).
#
# $channel: the caller's project `Toolchain` ('' = none named). The file is shared by every project of the jobs folder, so it keeps one toolchain id per channel
# (`Toolchains` = @{ channel = id }, with `ToolchainTimes` = the UTC ticks of the probe that read each id), merged with the previous file's map on each write: a probe with a
# channel sets its entry, a probe with none (or a failed one) leaves the map as it was. A fresh file whose map has no entry for the caller's channel, or an entry older than
# the TTL (or from the future, beyond the clock slack), is stale for that caller: it probes again. So is a file with no `Toolchains` at all (an older version's: its `Rustc` may be '' because
# that prober had no rule) when the caller names a channel; a caller with none reads it as it was. When the lock stays held, a file with a map but no entry for the channel is still
# returned: Get-MachineFree and Get-TicketToolchainRefusal then say "not probed yet" (not free, not permanent) until the next probe writes the entry; so it is for an entry older than the TTL
# (or from the future) in a file another channel keeps young: that entry is dropped from the returned map. The
# returned probe's `Rustc` is the id of the caller's channel when the map has one.
function Get-ProbeCached([string]$dir, $m, $Ranking, [scriptblock]$probeFn, [scriptblock]$clock = { [DateTime]::UtcNow }, [int]$lockWaitSeconds = 10, [string]$channel = '') {
    $path = Join-Path $dir "probe-$($m.Name).json"
    # (a ProbeSeconds that is text is the default, 30; none at all = 0, every call probes: Get-RankingWarnings names the text)
    $ttl = 0
    if ($null -ne $Ranking.Free.ProbeSeconds) { $pv = ConvertTo-BoundedNumber $Ranking.Free.ProbeSeconds 0 86400; $ttl = $(if ($null -ne $pv) { [int]$pv } else { 30 }) }
    # the file's age in seconds; a file from the future (the clock stepped back) is neither fresh nor trusted: age < -slack
    $slack = Get-ProbeClockSlackSeconds
    # (a Time that is no number, or has too many digits, reads as 0: far in the past, so the file is not fresh and the next probe rewrites it)
    $ageOf = { param($f) (((& $clock).Ticks) - (ConvertTo-TicketTime $f.Time)) / 1e7 }
    # does the file say something about the caller's channel (a failed probe and a file with no map say what they say to every caller)?
    $knows = {
        param($f)
        if (-not $channel -or -not $f.Ok) { return $true }
        # an answer with no map is an older version's: its `Rustc` may be '' because that prober had no rule, so it says nothing about this channel (one probe after an upgrade)
        if (-not $f.PSObject.Properties['Toolchains'] -or $null -eq $f.Toolchains) { return $false }
        if ($null -eq (Get-ProbeToolchainIdFor $f $channel)) { return $false }
        $tt = $f.PSObject.Properties['ToolchainTimes']
        if ($tt -and $null -ne $tt.Value) { $e = $tt.Value.PSObject.Properties[$channel]; if ($e -and "$($e.Value)" -match '^\d{1,18}$') { $ea = (((& $clock).Ticks) - [long]$e.Value) / 1e7; return ($ea -ge -$slack -and $ea -lt $ttl) } }
        $true
    }
    # the file as this caller reads it: `Rustc` = the id of its channel
    $shape = { param($f) if ($channel -and $f.Ok -and $f.PSObject.Properties['Toolchains'] -and $null -ne $f.Toolchains) { $id = Get-ProbeToolchainIdFor $f $channel; if ($null -ne $id) { $f | Add-Member -NotePropertyName Rustc -NotePropertyValue $id -Force } }; $f }
    $fresh = { $c = Read-JsonFile $path; if ($c) { $a = & $ageOf $c; if ($a -ge -$slack -and $a -lt $ttl -and (& $knows $c)) { return (& $shape $c) } }; $null }
    $c = & $fresh; if ($c) { return $c }
    $t0 = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try { $lock = New-Object IO.FileStream (Join-Path $dir "probe-$($m.Name).lock"), 'OpenOrCreate', 'ReadWrite', 'None' } catch [IO.IOException] { $lock = $null }
        if ($lock) {
            try {
                $c = & $fresh; if ($c) { return $c }
                $probeStart = (& $clock).Ticks
                $p = & $probeFn $m
                # DownSince (UTC ticks, 0 = reachable): since when the probes have failed, kept in this shared file so every session and process
                # agrees on it (the dispatcher is a class's Fallback only after FallbackSeconds of it). It starts when the first failed probe STARTED
                # (a stalled one fails after ~2 minutes of not answering). A failure follows the failure in the file (`ProbeStart` = when that probe
                # started) when this probe started less than Get-ProbeGapSeconds after it (one waiter probing two stalling remotes in turn comes round
                # every ~250 s), no earlier than that probe ended (a clock that stepped back is a new outage) and the file's DownSince is not after
                # its Time (nonsense: a new outage); an older file says nothing about the time in between.
                $old = Read-JsonFile $path
                $ds = [long]0
                if (-not $p.Ok) {
                    $ds = $probeStart
                    if ($old -and -not $old.Ok -and "$($old.DownSince)" -match '^[1-9]\d{0,17}$' -and "$($old.Time)" -match '^[1-9]\d{0,17}$') {
                        $oldStart = if ("$($old.ProbeStart)" -match '^[1-9]\d{0,17}$') { [long]$old.ProbeStart } else { [long]$old.Time }
                        if ([long]$old.DownSince -le [long]$old.Time -and $probeStart -ge [long]$old.Time -and (($probeStart - $oldStart) / 1e7) -lt (Get-ProbeGapSeconds)) { $ds = [long]$old.DownSince }
                    }
                }
                # PrevCpuPct: the CPU the probe before this one saw (an answer, not older than Get-ProbeTrustSeconds): the CPU gate (Test-JobFits) wants two probes in a row over CpuFullPct,
                # since one sample is 2 s of a machine that may be at 100 % for a moment only
                $prevCpu = ''
                if ($old -and $old.Ok -and "$($old.Time)" -match '^[1-9]\d{0,17}$' -and "$($old.CpuPct)" -ne '' -and (($probeStart - [long]$old.Time) / 1e7) -le (Get-ProbeTrustSeconds) -and $probeStart -ge [long]$old.Time) { $prevCpu = "$($old.CpuPct)" }
                # the toolchain ids of the channels: the previous file's map, with this probe's channel set to what it read (even ''), a failed probe changes none
                $tcs = [ordered]@{}; $tts = [ordered]@{}; $wroteAt = (& $clock).Ticks
                if ($old) {
                    foreach ($pair in @(@('Toolchains', $tcs), @('ToolchainTimes', $tts))) {
                        $src = $old.PSObject.Properties[$pair[0]]
                        if ($src -and $null -ne $src.Value -and $src.Value -isnot [string]) { foreach ($e in $src.Value.PSObject.Properties) { $pair[1]["$($e.Name)"] = "$($e.Value)" } }
                    }
                }
                if ($channel -and $p.Ok) { $tcs[$channel] = "$($p.Rustc)"; $tts[$channel] = "$wroteAt" }
                # (older versions kept the last clean CPU reading here, IdleCpuPct and IdleCpuAt, and a settle mark, Settling, SettleFrom and TailSeconds: an exclusive class has a duty cycle now, Update-ExclusiveDuty; a file that still has them is read as any other: the fields are ignored and not written again)
                $o = [ordered]@{ Time = $wroteAt; ProbeStart = $probeStart; DownSince = $ds; Ok = [bool]$p.Ok; PrevCpuPct = $prevCpu; Rustc = "$($p.Rustc)"; Toolchains = $tcs; ToolchainTimes = $tts; FreeGb = "$($p.FreeGb)"; MemFreeGb = "$($p.MemFreeGb)"; CpuPct = "$($p.CpuPct)"; Busy = "$($p.Busy)"; Ac = "$($p.Ac)"; Runners = "$($p.Runners)"; Heavy = "$($p.Heavy)"; HeavyHeap = "$($p.HeavyHeap)"; HeavyCpu = "$($p.HeavyCpu)"; Host = "$($p.Host)"; MemTotalGb = "$($p.MemTotalGb)"; Cpus = "$($p.Cpus)"; Error = "$($p.Error)"
                    # what the live runs there use (the probe's `run=` lines), the Windows commit headroom, its limit and whether the page file grows (CommitLimitGb, CommitGrowable: Get-MemoryRefusal) and the macOS memory pressure
                    CommitFreeGb = "$($p.CommitFreeGb)"; CommitLimitGb = "$($p.CommitLimitGb)"; CommitGrowable = "$($p.CommitGrowable)"; MemPressure = "$($p.MemPressure)"; Runs = @($p.Runs | Where-Object { $_ } | ForEach-Object { [ordered]@{ Id = "$($_.Id)"; MemMb = (ConvertTo-RunFigure $_.MemMb); MemMax60Mb = (ConvertTo-RunFigure $_.MemMax60Mb); PeakMb = (ConvertTo-RunFigure $_.PeakMb); Cores30 = (ConvertTo-RunFigure $_.Cores30); RunSec = (ConvertTo-RunFigure $_.RunSec) } }) }
                # a write that keeps failing must not end the job: the probe answer is still good, only not shared (every waiter then probes itself): said once per process
                try { Write-AtomicText $path ($o | ConvertTo-Json -Compress) } catch {
                    if (-not $script:ProbeWriteWarned) { $script:ProbeWriteWarned = $true; try { Write-StateWarning "the probe file of $($m.Name) cannot be written, so its probes are not shared: $(Format-MqOneLine $_.Exception.Message)" } catch { } }
                }
                return [pscustomobject]$o
            } finally { $lock.Dispose() }
        }
        Start-Sleep -Milliseconds 300
        $c = & $fresh; if ($c) { return $c }
        if ($t0.Elapsed.TotalSeconds -gt $lockWaitSeconds) {
            # the lock holder is still probing: use the file only when it is an ANSWER (Ok) young enough to say something about now. A failure that
            # is older than the TTL (the lock holder's recovery probe may be about to overwrite it), one from the future, an old file, or none, is
            # returned as `Stale` (not free, and Test-MachineReachable counts it as reachable: the job waits for the next probe, it never goes to the dispatcher)
            $c = Read-JsonFile $path
            # (a file with no map says nothing about this channel: Stale. One with a map but no entry for it is returned: Get-MachineFree and Get-TicketToolchainRefusal wait for the entry)
            if ($c -and $c.Ok -and (-not $channel -or ($c.PSObject.Properties['Toolchains'] -and $null -ne $c.Toolchains))) {
                $a = & $ageOf $c
                if ($a -ge -$slack -and $a -le (Get-ProbeTrustSeconds)) {
                    # a file another channel's probe keeps fresh may carry this channel's id from long ago (or from the future): that id says nothing about now, so the entry is dropped
                    # and the caller reads "not probed yet" (not free, not permanent) until the next probe
                    if ($channel -and $null -ne $c.Toolchains.PSObject.Properties[$channel]) {
                        $tt = $c.PSObject.Properties['ToolchainTimes']
                        $e = if ($tt -and $null -ne $tt.Value) { $tt.Value.PSObject.Properties[$channel] } else { $null }
                        if ($e -and "$($e.Value)" -match '^\d{1,18}$') {
                            $ea = (((& $clock).Ticks) - [long]$e.Value) / 1e7
                            if ($ea -lt -$slack -or $ea -ge $ttl) {
                                $kept = [ordered]@{}
                                foreach ($x in $c.Toolchains.PSObject.Properties) { if ($x.Name -ne $channel) { $kept[$x.Name] = "$($x.Value)" } }
                                $c | Add-Member -NotePropertyName Toolchains -NotePropertyValue ([pscustomobject]$kept) -Force
                            }
                        }
                    }
                    return (& $shape $c)
                }
            }
            return [pscustomobject]@{ Ok = $false; Stale = $true; DownSince = 0; Error = 'probe lock held, no recent cache' }
        }
    }
}

# ---- the duty cycle of an exclusive class ----
# An exclusive class (a timing run: its limits are 10-15 ms) needs an idle CPU. Its ticket holds its first-choice machine so that the machine drains; on the EMPTY machine (none of our jobs, no heavy
# run) it starts when the probe's CPU is under Free.ExclusiveCpuIdle, whoever's the CPU is. When the CPU has not read that quiet Free.ExclusiveQuietSeconds after the machine became empty (a probe
# that STARTED after those seconds decides), the hold is let go for Free.ExclusiveBackoffSeconds: other jobs run there, then the ticket holds again. The state is a small file in the jobs folder,
# `exclusive-duty.json`, per MACHINE (one cycle for every exclusive class there: two classes in step, never one holding while the other backs off):
# { Empty: { <machine>: { Since; Seen } }, Backoff: { <machine>: { Until; Cpu; Len; Orphan?; Clamped? } } }, every stamp as text of UTC ticks. `Since` = when a queue process first saw the machine empty (`Seen` is
# refreshed every 30 s). A record not seen for 2 minutes is not dead for that alone (a round that blocks on a slow probe of another machine takes minutes): it is counted afresh only when a lease of the
# machine was admitted since it was last seen, or when it was not seen for ExclusiveQuietSeconds + 2 minutes (Step-ExclusiveDuty). `Until` = the end of a back-off, `Len` = its length in seconds (the
# ranking of the process that began it: another project's ranking may have another length, and every reader checks the record against its own), `Orphan` = it began for a run no lease explains
# (the machine counts as empty while only such runs are there), `Clamped` = when it was first cut to its length (below). A missing, torn or corrupt file is no back-off and no empty time; a stamp ahead of the clock (the clock stepped back) is no empty time,
# and a back-off further ahead than its length is cut to its length from now (Get-DutyBackoffUntil), once (a second cut within one length of the first is not made: a clock that keeps stepping back must not renew it for ever) (a step forward ends it early):
# the empty time counts afresh once per large clock step (a small one, under ExclusiveQuietSeconds, moves it back by the step) or damaged file. The window after a back-off counts from its end. The file is shared by every project of the jobs folder: a process creates,
# refreshes and clears the records of a machine only while ITS ranking has a waiting exclusive ticket for it (the machine's other users must not erase the quiet time that counts for it); any process drops
# a record nobody looks after (an empty time that is stale, an expired back-off with no empty time). The admission of an exclusive job ends the machine's empty time (Remove-ExclusiveEmptyTime). The file is
# written atomically, under `exclusive-duty.lock` (no waiting: a process that does not get it works from its own reading this round); one that cannot be written is said once (Write-DutyWriteFailure).
function Get-DutyPath([string]$dir) { Join-Path $dir 'exclusive-duty.json' }
function Get-DutySlackSeconds { 60 }
function Get-DutySeenSeconds { 30 }
function Get-DutyStaleSeconds { 120 }
# A clock step as THIS process measures it: its own Stopwatch does not step, so (the wall clock's move since the last look) less (the Stopwatch's move) is the step, and every record of the machine
# (the empty time, the back-off and its `Clamped` stamp) moves by it, both ways, before the stale and clamp rules: what was left of a back-off stays what was left, an empty time keeps its age. A process
# that was not looking (no look, or the last one 2 minutes ago or more) has no measure and keeps the rules for a record it cannot explain (a stamp ahead of the clock is cut to its length from now, a
# large step restarts the empty time once). The look is per machine: $script:DutyClockLook[machine] = @{ ClockT; MonoT; Gen }. Every process of the jobs folder measures the same step, so a record carries
# a generation per machine (`Gen` in the file): a process shifts only while the generation it saw at its last look is still the file's (equal), and gives the machine a fresh one (the process that comes second finds it moved). The look takes the file's generation only after the file was written.
# $script:DutyClockLookOn = $false turns the measure off (the tests of the rules for a process that was not looking).
$script:DutyClockLook = @{}
$script:DutyClockLookOn = $true
# ($script:DutyMonoTicks: the tests' simulated Stopwatch, in ticks; $null = the real one)
function Get-DutyMonoT { if ($null -ne $script:DutyMonoTicks) { return [long]$script:DutyMonoTicks }; [long]([Diagnostics.Stopwatch]::GetTimestamp() / [double][Diagnostics.Stopwatch]::Frequency * 1e7) }
# machine -> @{ T (the step in ticks, 0 = none or not measured); Gen (the generation seen at the last look) }; this is the look: it is refreshed for every machine named.
# $monoT: the Stopwatch as read where $nowT was (Invoke-JobQueue reads both at the round's start, before the probes); none given = read now.
function Get-DutyClockSteps([string[]]$machines, [long]$nowT, $monoT = $null) {
    $steps = @{}
    if (-not $script:DutyClockLookOn) { return $steps }
    $mono = $(if ($null -ne $monoT) { [long]$monoT } else { Get-DutyMonoT }); $slackT = [long]((Get-DutySlackSeconds) * 1e7)
    foreach ($n in @($machines)) {
        $lk = $script:DutyClockLook["$n"]; $t = [long]0; $gen = [long]0
        if ($lk) {
            $gen = [long]$lk.Gen; $el = $mono - [long]$lk.MonoT
            if ($el -ge 0 -and $el / 1e7 -lt (Get-DutyStaleSeconds)) { $s = ($nowT - [long]$lk.ClockT) - $el; if ([Math]::Abs($s) -gt $slackT) { $t = [long]$s } }
        }
        $steps["$n"] = @{ T = $t; Gen = $gen }
        $script:DutyClockLook["$n"] = @{ ClockT = $nowT; MonoT = $mono; Gen = $gen }
    }
    $steps
}
function Test-ExclusiveClass([string]$class, $Ranking) {
    [bool]($Ranking -is [hashtable] -and $Ranking.Needs -is [hashtable] -and $Ranking.Needs[$class] -is [hashtable] -and $Ranking.Needs[$class].ContainsKey('Exclusive') -and (ConvertTo-RankingFlag $Ranking.Needs[$class].Exclusive))
}
# The exclusive classes of the waiting tickets.
function Get-WaitingExclusiveClasses([object[]]$tickets, $Ranking) {
    @($tickets | Where-Object { $_ } | ForEach-Object { "$($_.Class)" } | Where-Object { $_ } | Sort-Object -Unique | Where-Object { Test-ExclusiveClass $_ $Ranking })
}
# The file as @{ Empty = @{ machine = @{ Since; Seen } }; Backoff = @{ machine = @{ Until; Cpu; Len } } } (ticks as long, Len in seconds, 0 = none stored; an entry that is no such thing is left out).
function Read-ExclusiveDuty([string]$dir) {
    $rec = @{ Empty = @{}; Backoff = @{}; Gen = @{} }
    $j = Read-JsonFile (Get-DutyPath $dir)
    if (-not $j -or $j -is [string]) { return $rec }
    try {
        $g = $j.PSObject.Properties['Gen']
        if ($g -and $null -ne $g.Value -and $g.Value -isnot [string]) {
            foreach ($p in $g.Value.PSObject.Properties) { $n = ConvertTo-OptionalTicks $p.Value; if ($n -gt 0 -and "$($p.Name)" -notmatch '\|') { $rec.Gen["$($p.Name)"] = [long]$n } }
        }
        $e = $j.PSObject.Properties['Empty']
        if ($e -and $null -ne $e.Value -and $e.Value -isnot [string]) {
            foreach ($p in $e.Value.PSObject.Properties) {
                $v = $p.Value; if ($null -eq $v -or $v -is [string] -or -not $v.PSObject.Properties['Since'] -or "$($p.Name)" -match '\|') { continue }
                $s = ConvertTo-OptionalTicks $v.Since; $n = ConvertTo-OptionalTicks $v.Seen
                if ($s -gt 0) { $rec.Empty["$($p.Name)"] = @{ Since = $s; Seen = $(if ($n -gt 0) { $n } else { $s }) } }
            }
        }
        $b = $j.PSObject.Properties['Backoff']
        if ($b -and $null -ne $b.Value -and $b.Value -isnot [string]) {
            foreach ($p in $b.Value.PSObject.Properties) {
                $v = $p.Value; if ($null -eq $v -or $v -is [string] -or -not $v.PSObject.Properties['Until'] -or "$($p.Name)" -match '\|') { continue }
                $u = ConvertTo-OptionalTicks $v.Until
                if ($u -gt 0) {
                    $cpu = ConvertTo-BoundedNumber $v.Cpu 0 100; $len = ConvertTo-BoundedNumber $v.Len 60 86400
                    $clp = $(if ($v.PSObject.Properties['Clamped']) { ConvertTo-OptionalTicks $v.Clamped } else { 0 })
                    $rec.Backoff["$($p.Name)"] = @{ Until = $u; Cpu = $(if ($null -ne $cpu) { $cpu } else { 0.0 }); Len = $(if ($null -ne $len) { $len } else { 0.0 }); Orphan = [bool]($v.PSObject.Properties['Orphan'] -and "$($v.Orphan)" -eq '1'); Clamped = [long]$clp }
                }
            }
        }
    } catch { }
    $rec
}
function Write-ExclusiveDuty([string]$dir, $rec) {
    $o = [ordered]@{ Empty = [ordered]@{}; Backoff = [ordered]@{} }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    foreach ($k in @($rec.Empty.Keys | Sort-Object { "$_" })) { $o.Empty["$k"] = [ordered]@{ Since = "$($rec.Empty[$k].Since)"; Seen = "$($rec.Empty[$k].Seen)" } }
    foreach ($k in @($rec.Backoff.Keys | Sort-Object { "$_" })) {
        $o.Backoff["$k"] = [ordered]@{ Until = "$($rec.Backoff[$k].Until)"; Cpu = ([double]$rec.Backoff[$k].Cpu).ToString('R', $inv); Len = ([double]$rec.Backoff[$k].Len).ToString('R', $inv) }
        if ($rec.Backoff[$k].Orphan) { $o.Backoff["$k"]['Orphan'] = '1' }
        if ([long]$rec.Backoff[$k].Clamped -gt 0) { $o.Backoff["$k"]['Clamped'] = "$([long]$rec.Backoff[$k].Clamped)" }
    }
    if ($rec.Gen -is [hashtable] -and $rec.Gen.Count) { $o['Gen'] = [ordered]@{}; foreach ($k in @($rec.Gen.Keys | Sort-Object { "$_" })) { $o.Gen["$k"] = "$([long]$rec.Gen[$k])" } }
    # (8 tries, about 0.2 s: a file that cannot be written must not hold the duty lock, and so every waiting process, for the 2 s of the default)
    Write-AtomicText (Get-DutyPath $dir) ($o | ConvertTo-Json -Compress -Depth 4) 8
}
# Where the quiet time on $machine counts from: since the machine became empty, or the end of its last back-off when that is later (a stamp ahead of the clock counts as now). 0 = not empty.
function Get-DutyWindowStart($rec, [string]$machine, [long]$nowT) {
    $em = $rec.Empty[$machine]; if (-not $em) { return [long]0 }
    $w = [Math]::Min([long]$em.Since, $nowT)
    $bo = $rec.Backoff[$machine]
    if ($bo -and [long]$bo.Until -le $nowT -and [long]$bo.Until -gt $w) { $w = [long]$bo.Until }
    $w
}
# The length of the back-off of $machine in seconds: the one stored in its record (the ranking of the process that began it), else this reader's.
function Get-DutyBackoffLength($bo, $Ranking) { if ($bo -and [double]$bo.Len -gt 0) { [double]$bo.Len } else { Get-ExclusiveBackoffSeconds $Ranking } }
# Is the back-off of $machine on? Its end is in the future. One further ahead than its own length is from a clock that stepped back: it stands, as a back-off of that length from now (Get-DutyBackoffUntil).
function Test-DutyBackoffOn($rec, [string]$machine, [long]$nowT, $Ranking) {
    $bo = $rec.Backoff[$machine]
    [bool]($bo -and [long]$bo.Until -gt $nowT)
}
# The end of the back-off of $machine as every reader takes it: the stored end, at most its length from now (so no clock, no file, makes a back-off longer than its length).
function Get-DutyBackoffUntil($rec, [string]$machine, [long]$nowT, $Ranking) {
    $bo = $rec.Backoff[$machine]
    [Math]::Min([long]$bo.Until, $nowT + [long]((Get-DutyBackoffLength $bo $Ranking) * 1e7))
}
# The latest `admitted` stamp of the leases of each machine whose empty time has not been seen for Get-DutyStaleSeconds (open or closed records: a slot that is used again is written over by a later
# admission, so the latest is never lost). The evidence that decides whether such an empty time is still one (Step-ExclusiveDuty): a lease admitted since it was last seen ended it.
function Get-DutyLastAdmitted([string]$dir, $rec, [long]$nowT) {
    $last = @{}
    foreach ($n in @($rec.Empty.Keys)) {
        if (($nowT - [long]$rec.Empty[$n].Seen) / 1e7 -le (Get-DutyStaleSeconds)) { continue }
        $mx = [long]0
        foreach ($l in @(Read-LeaseRecords $dir "$n")) { $a = ConvertTo-OptionalTicks (Get-MachineProp $l 'admitted'); if ($a -gt $mx) { $mx = $a } }
        $last["$n"] = $mx
    }
    $last
}
# One look at the machines: changes $rec (the empty times and the back-offs) as the probes say; $true when it changed. $pairs: @{ Machine; Class } of the waiting exclusive tickets: a machine that
# has one is this process's to keep (its empty time, its back-off); the records of any other machine are touched only when nobody looks after them. $admitted: Get-DutyLastAdmitted (machine -> the latest
# lease admission), the evidence for an empty time that was not seen for a while.
# The machine is EMPTY when none of our jobs is there and no heavy run: a run no lease explains (an orphan) is no job of ours that ends by itself and does not count (the quiet time runs; it counts as a loud CPU
# when the quiet time is over, so the hold is let go and the jobs that fit run beside it, as they would at a loud CPU).
function Step-ExclusiveDuty($rec, [object[]]$states, [object[]]$pairs, $Ranking, [long]$nowT, $admitted = @{}, $steps = $null) {
    $changed = $false; $slackT = [long]((Get-DutySlackSeconds) * 1e7)
    # the clock steps this process measured (Get-DutyClockSteps; Update-ExclusiveDuty measures once and gives the same to both of its steps): the machine's records move by the step first
    if ($null -eq $steps) { $steps = Get-DutyClockSteps @($states | ForEach-Object { "$($_.Name)" }) $nowT }
    if ($rec.Gen -isnot [hashtable]) { $rec.Gen = @{} }
    foreach ($mn in @($steps.Keys)) {
        $stp = [long]$steps[$mn].T
        if ($stp -ne 0 -and [long]$rec.Gen[$mn] -eq [long]$steps[$mn].Gen) {
            $em0 = $rec.Empty[$mn]; $bo0 = $rec.Backoff[$mn]
            if ($em0) { $em0.Since = [long]$em0.Since + $stp; $em0.Seen = [long]$em0.Seen + $stp }
            if ($bo0) { $bo0.Until = [long]$bo0.Until + $stp; if ([long]$bo0.Clamped -gt 0) { $bo0.Clamped = [long]$bo0.Clamped + $stp } }
            # (a fresh value, never a count: the file goes when no record is left and its generation with it, and a count that starts again would meet the one another process still has from before)
            if ($em0 -or $bo0) { $rec.Gen[$mn] = [long](Get-Random -Minimum 1 -Maximum 1000000000000000000); $changed = $true }
        }
        if ($script:DutyClockLook.ContainsKey("$mn")) { $script:DutyClockLook["$mn"].Gen = [long]$rec.Gen[$mn] }
    }
    $quietSec = Get-ExclusiveQuietSeconds $Ranking; $quietT = [long]($quietSec * 1e7); $backSec = Get-ExclusiveBackoffSeconds $Ranking; $backT = [long]($backSec * 1e7)
    # An empty time is counted afresh when it has no owner's record behind it: a stamp ahead of the clock (it stepped back), or a record nobody has refreshed for so long that its owners are gone. One not seen
    # for a while (a round that blocks on a slow probe of another machine takes minutes) is still the same empty time unless a lease of the machine was admitted since it was last seen (the evidence:
    # the machine was not empty); past ExclusiveQuietSeconds + 2 minutes it is dead whatever the leases say.
    $stale = { param($em, $mn)
        if (-not $em -or [long]$em.Since -gt $nowT + $slackT -or [long]$em.Seen -gt $nowT + $slackT) { return $true }
        $age = ($nowT - [long]$em.Seen) / 1e7
        if ($age -le (Get-DutyStaleSeconds)) { return $false }
        if ($age -gt $quietSec + (Get-DutyStaleSeconds)) { return $true }
        [bool]($admitted.ContainsKey("$mn") -and [long]$admitted["$mn"] -gt [long]$em.Seen)
    }
    # a back-off further ahead than its length (a clock that stepped back, a file made by hand) is cut to its length from now, never dropped: it stands, but no longer than its own length.
    # The first cut is stamped (`Clamped`) and a back-off is not cut again within one length of that stamp: a clock that steps back every few minutes would otherwise renew the back-off at every step
    # (until = now + length each time) and the hold would never come back.
    # A stamp ahead of the clock is a clock that stepped back AFTER the first cut: the back-off and its stamp move back by the step (what was left at the cut stays, nothing is renewed beyond it; the
    # length cap applies after), or the readers would take `length from now` at every round for as long as the step.
    $clamp = { param($b)
        $lenT = [long]((Get-DutyBackoffLength $b $Ranking) * 1e7)
        if ([long]$b.Clamped -gt $nowT + $slackT) {
            $b.Until = [Math]::Min([long]$b.Until - ([long]$b.Clamped - $nowT), $nowT + $lenT); $b.Clamped = $nowT
            return $true
        }
        if ([long]$b.Until -le $nowT + $lenT + $slackT) { return $false }
        if ([long]$b.Clamped -gt 0 -and $nowT -lt [long]$b.Clamped + $lenT) { return $false }
        $b.Until = $nowT + $lenT; $b.Clamped = $nowT; $true }
    $owned = @{}; foreach ($p in @($pairs)) { $owned["$($p.Machine)"] = $true }
    foreach ($s in @($states)) {
        $n = "$($s.Name)"; $room = $s.Room
        if (-not $owned.ContainsKey($n)) { continue }
        if (-not $room -or (Test-NoResourceModel $s.Machine) -or $null -eq $room.CpuPct) { continue }      # (no reading: nothing is learned, nothing changes)
        $orphans = [int]$room.Orphans
        $bo = $rec.Backoff[$n]
        if ($bo) {
            # an expired back-off is kept while the machine stays empty (the quiet time counts from its end)
            if ([long]$bo.Until -le $nowT -and [int]$room.Jobs - $orphans -gt 0) { $rec.Backoff.Remove($n); $changed = $true }
            elseif ([long]$bo.Until -gt $nowT -and (& $clamp $bo)) { $changed = $true }
        }
        $empty = ([int]$room.Jobs - $orphans -eq 0 -and -not $room.Heavy)
        if (-not $empty) { if ($rec.Empty.ContainsKey($n)) { $rec.Empty.Remove($n); $changed = $true }; continue }
        $em = $rec.Empty[$n]
        # a small step back (under the quiet time): the empty time moves back by the step and goes on, a clock that steps back often must not restart it every time; a large one restarts it once (stale)
        if ($em -and [long]$em.Seen -gt $nowT + $slackT -and [long]$em.Since -le [long]$em.Seen -and ([long]$em.Seen - $nowT) -lt $quietT) {
            $stp = [long]$em.Seen - $nowT; $em.Since = [long]$em.Since - $stp; $em.Seen = $nowT; $changed = $true
        }
        if (& $stale $em $n) { $rec.Empty[$n] = @{ Since = $nowT; Seen = $nowT }; $changed = $true }
        elseif (($nowT - [long]$em.Seen) / 1e7 -ge (Get-DutySeenSeconds)) { $em.Seen = $nowT; $changed = $true }
        if (Test-DutyBackoffOn $rec $n $nowT $Ranking) { continue }
        $w = Get-DutyWindowStart $rec $n $nowT
        $ps = [long]$room.ProbeStart
        # the quiet time is over and a probe that started after it reads a CPU that is not quiet, or a run no lease explains (a lease that closed after that probe started may be its own tail: a fresh probe decides)
        $loud = Test-RoomExclusiveCpu $room
        if ($w -gt 0 -and $nowT -ge $w + $quietT -and $ps -ge $w + $quietT -and [int](Get-Field $room 'ClosedAfterProbe') -eq 0 -and ($loud -or $orphans -gt 0)) {
            $rec.Backoff[$n] = @{ Until = $nowT + $backT; Cpu = [double]$room.CpuPct; Len = $backSec; Orphan = [bool](-not $loud) }; $changed = $true
        }
    }
    # the records nobody looks after: an empty time that nobody can vouch for (stale), and (with no empty time left) a back-off that has ended; one too far ahead is cut
    foreach ($k in @($rec.Empty.Keys)) { if (-not $owned.ContainsKey("$k") -and (& $stale $rec.Empty[$k] "$k")) { $rec.Empty.Remove($k); $changed = $true } }
    foreach ($k in @($rec.Backoff.Keys)) {
        if ($owned.ContainsKey("$k")) { continue }
        $u = [long]$rec.Backoff[$k].Until
        if ($u -le $nowT -and -not $rec.Empty.ContainsKey("$k")) { $rec.Backoff.Remove($k); $changed = $true }
        elseif ($u -gt $nowT -and (& $clamp $rec.Backoff[$k])) { $changed = $true }
    }
    $changed
}
# Puts the duty cycle of every exclusive class of $classes on $room (machine $machine): ExclusiveDuty[class] = @{ Until (0 = no back-off); WindowEnd; Cpu; Quiet; Backoff }. The machine has one cycle:
# every class gets the same back-off.
function Set-RoomExclusiveDuty($room, $rec, [string]$machine, [string[]]$classes, $Ranking, [long]$nowT) {
    if (-not $room) { return }
    $d = @{}; $quiet = Get-ExclusiveQuietSeconds $Ranking; $back = Get-ExclusiveBackoffSeconds $Ranking; $quietT = [long]($quiet * 1e7)      # (ticks stay long: a double of 6e17 has no 100-ns step)
    $until = [long]0; $cpu = 0.0; $orph = $false
    if (Test-DutyBackoffOn $rec $machine $nowT $Ranking) { $bo = $rec.Backoff[$machine]; $until = Get-DutyBackoffUntil $rec $machine $nowT $Ranking; $cpu = [double]$bo.Cpu; $back = Get-DutyBackoffLength $bo $Ranking; $orph = [bool]$bo.Orphan }
    $w = Get-DutyWindowStart $rec $machine $nowT
    foreach ($cls in @($classes)) { $d[$cls] = @{ Until = $until; WindowEnd = $(if ($w -gt 0) { $w + $quietT } else { [long]0 }); Cpu = $cpu; Quiet = $quiet; Backoff = $back; Orphan = $orph } }
    $room.ExclusiveDuty = $d
    # the machine's own back-off, for the tickets that carry their hold (Get-TicketHoldMachine): their class may be none of this ranking's
    if ($until -gt 0) { $room.MachineBackoff = @{ Until = $until; Cpu = $cpu; Quiet = $quiet; Backoff = $back; Orphan = $orph } } else { $room.Remove('MachineBackoff') }
}
# The round's look at the duty cycle (Invoke-JobQueue): steps the state file with the machines' rooms and puts the answer on each room. A process with no waiting exclusive ticket changes only the records
# nobody looks after (Step-ExclusiveDuty); the file goes when nothing is left. Never throws on a file it cannot use.
# $monoT: the Stopwatch as read with $nowT (Get-DutyClockSteps); none given = read now.
# The look keeps the generation the FILE has (Set-DutyLookGen): Step-ExclusiveDuty puts its own local one there, which stands only when the write below succeeds.
function Set-DutyLookGen($gens, $steps) {
    foreach ($mn in @($steps.Keys)) { if ($script:DutyClockLook.ContainsKey("$mn")) { $script:DutyClockLook["$mn"].Gen = [long]$gens["$mn"] } }
}
function Update-ExclusiveDuty([string]$dir, [object[]]$states, [object[]]$tickets, $Ranking, [long]$nowT, $monoT = $null) {
    $classes = @(Get-WaitingExclusiveClasses $tickets $Ranking)
    # the waiting tickets that carry their hold (Get-TicketCarriedOrder: not one older than the max wait): whatever this ranking says of their class, every process that holds a machine for them also steps
    # its duty cycle, so a ticket whose own process is stuck or gone (a blocked console, a suspended process, a ticket made by hand with a live pid) cannot hold a machine for ever with nobody to start a back-off
    $carried = @($tickets | Where-Object { $_ -and -not $_.Running -and @(Get-TicketCarriedOrder $_ $Ranking $nowT).Count })
    $path = Get-DutyPath $dir
    if (-not $classes.Count -and -not $carried.Count -and -not (Test-Path -LiteralPath $path)) { return }
    $pairs = @(); foreach ($s in @($states)) { foreach ($cls in $classes) { if ($Ranking.Classes[$cls] -is [hashtable] -and $Ranking.Classes[$cls].ContainsKey("$($s.Name)")) { $pairs += [pscustomobject]@{ Machine = "$($s.Name)"; Class = $cls } } } }
    foreach ($t in $carried) { foreach ($n in @(Get-TicketCarriedOrder $t $Ranking $nowT)) { if (@($states | Where-Object { "$($_.Name)" -eq $n }).Count) { $pairs += [pscustomobject]@{ Machine = "$n"; Class = "$($t.Class)" } } } }
    $lookBefore = @{} + $script:DutyClockLook      # (Get-DutyClockSteps puts a new entry per machine: the old ones stay here, for a round that cannot write)
    $steps = Get-DutyClockSteps @($states | ForEach-Object { "$($_.Name)" }) $nowT $monoT      # (once per round: the step is the same for the look under the lock)
    $rec = Read-ExclusiveDuty $dir
    $fileGen = @{} + $rec.Gen
    $ch = Step-ExclusiveDuty $rec $states $pairs $Ranking $nowT (Get-DutyLastAdmitted $dir $rec $nowT) $steps
    if ($ch) {
        $saved = $false
        $lock = $null
        try { $lock = New-Object IO.FileStream (Join-Path $dir 'exclusive-duty.lock'), 'OpenOrCreate', 'ReadWrite', 'None' } catch { $lock = $null }
        if ($lock) {
            try {
                # read again under the lock and step again: the other processes' changes are not lost
                $rec = Read-ExclusiveDuty $dir
                $fileGen = @{} + $rec.Gen
                [void](Step-ExclusiveDuty $rec $states $pairs $Ranking $nowT (Get-DutyLastAdmitted $dir $rec $nowT) $steps)
                try {
                    if ($rec.Empty.Count -eq 0 -and $rec.Backoff.Count -eq 0) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue; Set-DutyLookGen @{} $steps } else { Write-ExclusiveDuty $dir $rec }
                    $saved = $true
                    $script:DutyWriteError = ''
                } catch { Write-DutyWriteFailure $path $_ }
            } finally { $lock.Dispose() }
        }
        # no lock, or a write that failed: the file still has the generation it had, and the look keeps that one (not the local shift's)
        if (-not $saved) {
            Set-DutyLookGen $fileGen $steps
            # a measured step that no file has was not shifted: the look goes back to where it was (with the file's generation), so the next round measures the step again
            foreach ($mn in @($steps.Keys)) { if ([long]$steps["$mn"].T -ne 0 -and $lookBefore.ContainsKey("$mn")) { $script:DutyClockLook["$mn"] = @{ ClockT = [long]$lookBefore["$mn"].ClockT; MonoT = [long]$lookBefore["$mn"].MonoT; Gen = [long]$fileGen["$mn"] } } }
        }
    }
    foreach ($s in @($states)) { Set-RoomExclusiveDuty $s.Room $rec "$($s.Name)" $classes $Ranking $nowT }
}
# The duty file cannot be written (read-only, no access, a full disk): the empty time never persists, so no back-off could ever begin and the hold would keep the machine for the whole max wait. Said once per
# process, with the file and the cause; the cause stays in $script:DutyWriteError for the line and the journal reason of a job that gives up (Invoke-JobQueue).
function Write-DutyWriteFailure([string]$path, $err) {
    $msg = Format-MqOneLine $err.Exception.Message
    $script:DutyWriteError = "${path}: $msg"
    if (-not $script:DutyWriteWarned) {
        $script:DutyWriteWarned = $true
        try { Write-StateWarning "the exclusive duty cycle's state file $path cannot be written, so the quiet time and the back-off do not persist and an exclusive job keeps its hold until the max wait: $msg" } catch { }
    }
}
# The back-offs as the file has them now, put on the room of an admission (under the machine's lock: no write, no wait). Also for a process whose ranking has no waiting exclusive class, when a ticket
# carries a hold (Get-TicketHoldMachine): the back-off releases that hold in the admission's own look as it did in the round's.
function Set-RoomExclusiveDutyFromFile($room, [string]$dir, [string]$machine, [object[]]$tickets, $Ranking, [long]$nowT) {
    $classes = @(Get-WaitingExclusiveClasses $tickets $Ranking)
    if (-not $classes.Count -and -not @($tickets | Where-Object { Get-TicketHoldMachine $_ }).Count) { return }
    Set-RoomExclusiveDuty $room (Read-ExclusiveDuty $dir) $machine $classes $Ranking $nowT
}
# An exclusive job was admitted on $machine: the machine is not empty any more, so the empty time that was counting there goes (under the duty lock, a short wait: the admission holds the machine's lock). Without it
# a run shorter than the 2 minutes an empty time may go unseen leaves the old `Since`, and the first probe after the run reads the job's own CPU as foreign and starts a back-off at once.
function Remove-ExclusiveEmptyTime([string]$dir, [string]$machine) {
    $path = Get-DutyPath $dir
    if (-not (Test-Path -LiteralPath $path)) { return }
    $lock = $null
    for ($i = 0; $i -lt 10 -and -not $lock; $i++) {
        try { $lock = New-Object IO.FileStream (Join-Path $dir 'exclusive-duty.lock'), 'OpenOrCreate', 'ReadWrite', 'None' } catch { Start-Sleep -Milliseconds 25 }
    }
    if (-not $lock) { return }
    try {
        $rec = Read-ExclusiveDuty $dir
        if ($rec.Empty.ContainsKey($machine)) {
            [void]$rec.Empty.Remove($machine)
            if ($rec.Empty.Count -eq 0 -and $rec.Backoff.Count -eq 0) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue } else { Write-ExclusiveDuty $dir $rec }
        }
    } catch { } finally { $lock.Dispose() }
}

# ---- admission ----
# Admission of $ticket on machine $m under the machine's lock: the leases are read again, the room and the fit (and the hold) are worked out again with the
# probe the caller holds ($states: the caller's states, the machine's replaced here), and only then the lease is written, so racing dispatchers serialise and
# the second one sees the first one's lease. The probe itself is never taken under the lock. $afterRead (test hook, with the env hook
# MQ_ADMIT_DELAY_MS): runs between the read of the leases and the write, to open the window another dispatcher would use.
# Returns @{ Lease; Need; Room; Res; Locked }: Lease = $null when the job was not admitted (no lock, no longer assigned, no free file, the ticket could not
# be saved: the next poll tries again); Res = the second look's Get-Assignments (its reasons); Room = the room it saw.
function Invoke-Admission([hashtable]$c, $ticket, $m, $probe, [object[]]$states, $names, [datetime]$now, [scriptblock]$afterRead = $null, [int]$lockWaitMs = 2000) {
    $dir = $c.Dir
    $out = @{ Lease = $null; Need = $null; Room = $null; Res = $null; Locked = $false; Stale = $false }
    # The dispatcher's slot may be shared with other sessions and projects (the project's Test-DispatcherAdmission hook): a split takes it only while the hook admits.
    # Asked fresh here (the caller's answer may be 20 s old), BEFORE the lock is taken: a project's hook can be slow, and a slow hook under the machine's admission lock would
    # hold every other dispatcher up (the hook has its own time limit as well, Invoke-ProjectHook). The attempt asks once more just before it runs.
    $hb = $null
    if ($m.Name -eq (Get-DispatcherName $c.Ranking) -and ($c.DispatcherAdmission -or (Get-ProjectHook $c.Ranking 'Test-DispatcherAdmission')) -and -not "$($ticket.Only)" -and (Test-SplitEntry "$($ticket.Class)" $m.Name $c.Ranking)) { try { $hb = "$(Get-DispatcherAnswer $c $ticket $true)" } catch { $hb = 'dispatcher admission failed' } }
    $lock = Enter-AdmitLock $dir $m.Name $lockWaitMs
    if (-not $lock) { return $out }
    $out.Locked = $true
    try {
        # The machine as it is now, read again (MachinesNow's $true: no cache): the caller's list may be 5 s old, and `mq machine disable|remove` waits for the leases it sees.
        # A machine that is disabled or invalid by now takes no job; Stale tells the caller to read its list again.
        if ($c.MachinesNow) {
            $fresh = @(@(& $c.MachinesNow $now $true) | Where-Object { "$($_.Name)" -eq "$($m.Name)" }) | Select-Object -First 1
            if ($fresh -and (Get-MachineAbsence $fresh $now)) { $out.Stale = $true; return $out }
        }
        # a sample written since this round began (another dispatcher's job ended) is caught here: the store is read again under the lock (cached by its write time)
        Set-RankingNeedStore $c.Ranking $dir
        $held2 = @(Get-HeldLeases $dir $m.Name)
        $room2 = Get-MachineRoom $probe $held2 $m $c.Ranking @(Get-ClosedLeases $dir $m.Name) $c.RunDurationsNow
        $out.Room = $room2
        if ($env:MQ_ADMIT_DELAY_MS) { Start-Sleep -Milliseconds ([int]$env:MQ_ADMIT_DELAY_MS) }      # test hook: widens the window between the read and the write
        if ($afterRead) { & $afterRead }
        $tickets2 = @(Get-Tickets $dir | Where-Object { -not $_.Running })
        Set-RoomExclusiveDutyFromFile $room2 $dir $m.Name $tickets2 $c.Ranking $now.ToUniversalTime().Ticks      # (the back-off of an exclusive class, as the file has it now)
        $states2 = @($states | ForEach-Object { if ($_.Name -eq $m.Name) { $s2 = [pscustomobject]@{ Name = $_.Name; Free = $_.Free; FreeSlots = [Math]::Max(0, [int]$room2.Cap - [int]$room2.Jobs); Reachable = $_.Reachable; Worktrees = @(Get-SharedWorktrees $held2 $m.Name $c.Ranking); Machine = $m; Room = $room2; DispatcherHold = $(if ($null -ne $hb) { $hb } elseif ($_.PSObject.Properties['DispatcherHold']) { "$($_.DispatcherHold)" } else { '' }); Leases = @($held2); Jumps = (Read-Jumps $dir $m.Name) }
                if ($_.PSObject.Properties['Rustc']) { $s2 | Add-Member -NotePropertyName Rustc -NotePropertyValue "$($_.Rustc)" }
                if ($_.PSObject.Properties['Toolchains']) { $s2 | Add-Member -NotePropertyName Toolchains -NotePropertyValue $_.Toolchains }
                if ($_.PSObject.Properties['NotFree']) { $s2 | Add-Member -NotePropertyName NotFree -NotePropertyValue $_.NotFree }
                if ($_.PSObject.Properties['Load']) { $s2 | Add-Member -NotePropertyName Load -NotePropertyValue $_.Load }
                $s2 } else { $_ } })
        # (the estimates of this round, worked out outside the lock, are reused: only this ticket's is worked out again here)
        $res2 = Get-Assignments $tickets2 $states2 $c.Ranking $names $now $c.RunDurationsNow $c.EstCache "$($ticket.Id)" "$($ticket.Id)"
        $out.Res = $res2
        if ($res2.Assign["$($ticket.Id)"] -eq $m.Name) {
            $need = Get-TicketNeed $ticket $m $c.Ranking $room2.Capacity
            # `threads` is the reservation (what the room counts), `grant` the threads the job is told to use (a lease without it, an older queue version's, grants its `threads`);
            # `run` is the run id the attempt is given (`mq remote -RunId`): the probe's `run=` line of the run is matched to the lease by it, and `mq machine disable --now` stops the run by it
            # (every transport but self and fake gets one, journal or not); `cwd` the folder the job was started from; `from` and `runs` say where the reservation came from (history, class or default; how many runs)
            # `limit`: the attempt's time limit in seconds (the one Invoke-JobAttempt gives it), 0 = not known: the wait estimate stops counting a run past it (Get-RemainingSeconds)
            $limit = 0
            try {
                if ([int]$c.LimitArg -gt 0) { $limit = [int]$c.LimitArg }
                elseif ($c.Limits -and $m.Transport -eq 'self') { $limit = [int](Get-DispatcherLimit "$($ticket.Class)" $m.Name $c.Ranking $c.Limits @($c.Command)) }
                elseif ($c.Limits) { $limit = [int](Get-ClassLimit "$($ticket.Class)" $m.Name $c.Ranking $c.Limits @($c.Command)) }
            } catch { $limit = 0 }
            $info = [ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); ticket = $ticket.Id; worktree = $c.Worktree; class = $ticket.Class; command = ($c.Command -join ' '); since = (Get-Date).ToString('s'); slot = 0; limit = $limit
                memGb = $need.MemGb; threads = $need.Threads; grant = (Get-NeedGrant $need); exclusive = [bool]$need.Exclusive; admitted = [DateTime]::UtcNow.Ticks
                from = "$($need.From)"; runs = [int]$need.Runs; checkout = (Get-ClassCheckout "$($ticket.Class)" $m.Name $c.Ranking) }
            # (the self test's fake machines have none, but MQ_FAKE_LEASE_RUN gives them one so that a scripted probe can name the run of a lease)
            $rid0 = ''; try { if ($m.Transport -notin 'self', 'fake' -or ($m.Transport -eq 'fake' -and $env:MQ_FAKE_LEASE_RUN)) { $rid0 = New-RunId } } catch { $rid0 = '' }
            if ($rid0) { $info['run'] = $rid0; $info['cwd'] = "$($c.Top)" }
            # a job that takes the whole machine says so in an overbooked room: nothing is overbooked beside it (Get-MachineRoom)
            if ([double](Get-Field $room2 'MemOvercommit') -gt 1 -and (Test-NeedTakesWholeMachine $need $room2)) { $info['whole'] = $true }
            $lease = Open-Lease $dir $m.Name (Get-MachineCap $m) $info
            # (still under the lock: the next dispatcher must not count this job as waiting as well as holding). A ticket that cannot be saved gives the lease
            # back (an open lease with no running job would hold the room for ever). When another process holds the ticket file for a moment (contention) the next poll tries again;
            # any other failure (a read-only file, a full disk) is no wait's to end: it is thrown for Invoke-JobQueue to end the job as infrastructure, with the cause.
            if ($lease) {
                try { $ticket.Running = $true; Save-Ticket $dir $ticket }
                catch {
                    $saveErr = $_; $ticket.Running = $false; Close-Lease $lease -Discard; $lease = $null
                    if (-not (Test-FileContention $saveErr)) {
                        $e0 = if ($saveErr -is [Management.Automation.ErrorRecord]) { $saveErr.Exception } else { $saveErr }
                        while ($e0.InnerException -and $e0 -is [Management.Automation.MethodInvocationException]) { $e0 = $e0.InnerException }
                        throw (New-Object IO.IOException ("cannot write queue state: " + (Format-MqOneLine $e0.Message)))
                    }
                }
            }
            # a short job that went first on a machine held for a gate adds its expected run to that gate's wait account (still under the lock)
            if ($lease) { $jp = $res2.Jumped["$($ticket.Id)"]; if ($jp) { try { Add-Jumps $dir $m.Name "$($jp.Holder)" ([double]$jp.Seconds) @($tickets2 | ForEach-Object { "$($_.Id)" }) } catch { } } }
            # an exclusive job on the machine ends its empty time (the duty cycle counts afresh from the end of the run: its own tail is no foreign load)
            if ($lease -and $need.Exclusive) { try { Remove-ExclusiveEmptyTime $dir $m.Name } catch { } }
            $out.Lease = $lease; $out.Need = $need
        }
    } finally { $lock.Dispose() }
    $out
}

# ---- the queue loop ----
# The answer of the dispatcher's admission for $ticket: '' = it may take the job now, else the reason it may not. $c.DispatcherAdmission (a script block ticket, fresh -> '' or a
# reason; the tests' hook) wins; else the project's hook Test-DispatcherAdmission (Get-DispatcherRefusal); a project with neither admits.
function Get-DispatcherAnswer([hashtable]$c, $ticket, [bool]$fresh = $false) {
    if ($c.DispatcherAdmission) { return "$(& $c.DispatcherAdmission $ticket $fresh)" }
    Get-DispatcherRefusal $c.Ranking $ticket $fresh
}
# $c: Dir, Worktree, Class, Command, Machines (every machine object: Get-MachinesConfig's, the disabled and invalid ones too, and the dispatcher, New-DispatcherMachine),
#     MachinesNow (optional scriptblock now -> the machine list again: a `mq machine disable` while the job waits is seen), Ranking (expanded: Expand-RankingForMachines),
#     Toolchain (the controller's toolchain id, '' = not compared), Now (scriptblock),
#     Probe (scriptblock m -> probe, cached by the caller), Attempt (scriptblock m command ticket runId need placement -> @{ Code; Abandoned; Requeue; Reason; PeakMb }; `need` =
#     what the lease reserved: MemGb, Threads (the thread grant, 0 = unknown capacity), Exclusive; `placement` = Get-PlacementReason's: kind, reason),
#     DispatcherAdmission (optional scriptblock ticket fresh -> '' when the dispatcher may take the job, else the reason; replaces the project's hook; asked only when a ticket
#     is about to get the dispatcher, and fresh (no cache) under the dispatcher's lock in Invoke-Admission), AfterRead (optional scriptblock: Invoke-Admission's test hook),
#     Durations (optional scriptblock -> hashtable "<class>|<machine>" -> median seconds of the finished jobs, the job journal's; without it the ranking's `Run`),
#     Say (scriptblock string), PollMs, Group, Only (machine name forced, -Local), Pinned (machine names, -Machine), IdleMs (status line interval),
#     BlockedSeconds (default 1800; env MQ_BLOCKED_SECONDS; Ranking Jobs.BlockedSeconds; the older UnreachableSeconds / MQ_UNREACHABLE_SECONDS are read too), MaxWaitSeconds
#     (default 21600; env MQ_MAX_WAIT_SECONDS; Ranking Jobs.MaxWaitSeconds, Needs.<class>.MaxWaitSeconds), Journal, Parent, Project, Expect, WorktreeLabel (the job journal's, job-journal.ps1).
# Returns the exit code of the accepted attempt; 3 when no machine can ever take the job (Get-JobBlockers: each machine's reason is in the message; a busy flag with no end is one), or
# every machine the job could use has been blocked only by reasons that are not load (unreachable, disk low, a busy flag with an end, on battery, maintenance) for BlockedSeconds,
# or the job has waited MaxWaitSeconds in all without a turn: no job waits for ever (infrastructure, every machine's reason in the journal). Load (CPU, memory, a full machine,
# held for a gate) is waited for: it ends by itself, up to MaxWaitSeconds.
function Get-BlockedSeconds([hashtable]$c) {
    if ($null -ne $c.BlockedSeconds) { return [int]$c.BlockedSeconds }
    if ($null -ne $c.UnreachableSeconds) { return [int]$c.UnreachableSeconds }
    if ("$env:MQ_BLOCKED_SECONDS" -match '^\d+$') { return [int]$env:MQ_BLOCKED_SECONDS }
    if ("$env:MQ_UNREACHABLE_SECONDS" -match '^\d+$') { return [int]$env:MQ_UNREACHABLE_SECONDS }
    # (a BlockedSeconds that is text, as '30m', is the default: Get-RankingWarnings names it)
    if ($c.Ranking -is [hashtable] -and $c.Ranking.Jobs -is [hashtable]) { $bn = ConvertTo-BoundedNumber $c.Ranking.Jobs.BlockedSeconds 0 1e9; if ($null -ne $bn) { return [int]$bn } }
    1800
}
# A value as text for Get-AssignmentSignature: scalars as they are, hashtables and lists in a fixed order (a nested object is its scalar properties).
function Format-SignatureValue($v, [int]$depth = 0) {
    if ($null -eq $v) { return '' }
    if ($v -is [string] -or $v -is [ValueType]) { return "$v" }
    if ($depth -gt 8) { return '...' }
    if ($v -is [Collections.IDictionary]) { return '{' + ((@($v.Keys) | Sort-Object { "$_" } | ForEach-Object { "$_=" + (Format-SignatureValue $v[$_] ($depth + 1)) }) -join ',') + '}' }
    if ($v -is [Collections.IEnumerable]) { return '[' + ((@($v) | ForEach-Object { Format-SignatureValue $_ ($depth + 1) }) -join ',') + ']' }
    '{' + ((@($v.PSObject.Properties | Where-Object { $_.MemberType -in 'NoteProperty', 'Property' } | Sort-Object Name | ForEach-Object { "$($_.Name)=" + (Format-SignatureValue $_.Value ($depth + 1)) })) -join ',') + '}'
}
# What the assignment of a round depends on, as one text: the waiting tickets (every field the placement reads), each state (its room, its leases, its probe's toolchain, its shared worktrees,
# its jump account), the machine names, the run statistics, and the wall clock in 5-second steps (a ticket's age and a lease's elapsed time move with it, so a result is reused for at most 5 s).
# Two rounds with the same text get the same assignment: Invoke-JobQueue reuses the first one.
function Get-AssignmentSignature([object[]]$tickets, [object[]]$states, $names, [long]$nowT, $durs, [string]$extra = '') {
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append([long][Math]::Floor($nowT / 5e7)).Append('|').Append((@($names) -join ',')).Append('|').Append($extra).Append('|')
    foreach ($t in @($tickets)) {
        [void]$sb.Append("$($t.Id);$($t.Time);$($t.Class);$($t.Worktree);$($t.Group);$($t.Only);$($t.Turn);$($t.Running);$(@($t.Pinned) -join ',');$(@($t.Exclude) -join ',');$($t.Toolchain);$($t.Channel);$($t.Exclusive);$($t.FirstChoice);$(@($t.HoldOrder) -join ',');")
        [void]$sb.Append((Format-SignatureValue $t.NeedKey)).Append('/')
    }
    [void]$sb.Append('|')
    foreach ($s in @($states)) {
        [void]$sb.Append("$($s.Name);$($s.Free);$($s.FreeSlots);$($s.Reachable);$($s.DispatcherHold);$(if ($s.PSObject.Properties['Rustc']) { $s.Rustc });")
        if ($s.PSObject.Properties['Load']) { [void]$sb.Append((Format-SignatureValue $s.Load)).Append(';') }
        if ($s.PSObject.Properties['Toolchains']) { [void]$sb.Append((Format-SignatureValue $s.Toolchains)) }
        [void]$sb.Append((Format-SignatureValue $s.Room)).Append(';').Append((@($s.Worktrees) -join ',')).Append(';').Append((Format-SignatureValue $s.Jumps)).Append(';')
        foreach ($l in @($s.Leases)) { [void]$sb.Append("$($l.run):$($l.class):$($l.admitted):$($l.memGb):$($l.threads):$($l.grant):$($l.exclusive):$($l.from):$($l.runs),") }
        [void]$sb.Append('/')
    }
    [void]$sb.Append('|').Append((Format-SignatureValue $durs))
    $sb.ToString()
}
# ---- the shared assignment of a round ----
# Every waiting process works out the same assignment from the same files, so with N waiting jobs the work was done N times (40 waiting jobs cost about 4.7 cores). One process works the
# round out and writes it, with the hash of its signature (Get-AssignmentSignature), to `queue\assign.json` (the whole queue's answer: Assign, Why, and the estimates the admission reuses);
# the others read it and recompute only when their signature differs (the files changed under them). The file is written under `queue\assign.lock` (FileShare None: the OS frees it when
# its holder dies, however it dies), taken once per round with no wait: a process that does not get it polls for the file at most Get-SharedRoundWaitMs (5 s), then works the round out itself
# as before, so a hung holder stalls nobody. Nothing here decides admission: Invoke-Admission re-checks the room under the machine's lock, so a shared answer that is a round old admits nothing
# the room would refuse.
function Get-SharedRoundWaitMs { 5000 }
# What the placement reads that is not in the files of the round: the process's ranking (the jobs folder is per user, the ranking per worktree: two projects or two branches on one controller have
# different classes, needs and limits, and must not read each other's assign.json) and the env knobs of the placement. Hashed once per process; the volatile parts of the ranking (the needs store
# the loop attaches, the hook scripts) are left out.
function Get-RankingSignature($Ranking) {
    $rc = @{}; if ($Ranking -is [hashtable]) { foreach ($k in $Ranking.Keys) { if ("$k" -notin 'NeedStore', 'Hooks') { $rc[$k] = $Ranking[$k] } } }
    $env0 = (@('MQ_SHORT_SECONDS', 'MQ_HOLD_SECONDS', 'MQ_SPLIT_WAIT_MINUTES', 'MQ_FALLBACK_SECONDS') | ForEach-Object { "$_=$([Environment]::GetEnvironmentVariable($_))" }) -join ';'
    Get-TextHash ((Format-SignatureValue $rc) + '|' + $env0)
}
# The file of the shared round of one ranking: `queue\assign-<first 8 characters of the ranking's hash>.json` (and `.lock`): two projects on one jobs folder have different rankings, and one file
# for both made each overwrite the other's answer every round. No ranking hash (a caller that has none, the tests): `queue\assign.json`.
function Get-SharedAssignmentPath([string]$dir, [string]$rankHash = '', [string]$ext = 'json') {
    $k = if ($rankHash -match '^[0-9A-Fa-f]{8}') { '-' + $rankHash.Substring(0, 8).ToUpperInvariant() } else { '' }
    Join-Path $dir "queue\assign$k.$ext"
}
function Get-TextHash([string]$text) { $sha = [Security.Cryptography.SHA1]::Create(); try { [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-', '') } finally { $sha.Dispose() } }
# The shared answer for the round whose signature hash is $hash, or $null (no file, a torn or corrupt one, another round's): @{ Res = @{ Assign; Why; Hold; Jumped }; Est }.
function Read-SharedAssignment([string]$dir, [string]$hash, [string]$rankHash = '') {
    $j = Read-JsonFile (Get-SharedAssignmentPath $dir $rankHash)
    if (-not $j -or "$($j.Sig)" -ne $hash) { return $null }
    try {
        $assign = @{}; foreach ($e in @($j.Assign)) { if ($e -and "$($e.Id)" -and "$($e.Machine)") { $assign["$($e.Id)"] = "$($e.Machine)" } }
        $why = @{}; foreach ($e in @($j.Why)) { if ($e -and "$($e.Id)") { if (-not $why.ContainsKey("$($e.Id)")) { $why["$($e.Id)"] = @{} }; if ("$($e.Machine)") { $why["$($e.Id)"]["$($e.Machine)"] = "$($e.Text)" } } }
        $est = @{}
        foreach ($e in @($j.Est)) {
            if (-not $e -or -not "$($e.Key)") { continue }
            if (-not "$($e.Machine)") { $est["$($e.Key)"] = $null; continue }
            $sec = 0.0; if (-not [double]::TryParse("$($e.Seconds)", [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$sec)) { return $null }
            $est["$($e.Key)"] = @{ Machine = "$($e.Machine)"; Seconds = $sec }
        }
        @{ Res = @{ Assign = $assign; Why = $why; Hold = @{}; Jumped = @{} }; Est = $est }
    } catch { $null }
}
function Write-SharedAssignment([string]$dir, [string]$hash, $res, $est, [string]$rankHash = '') {
    $o = [ordered]@{ Sig = $hash; At = [DateTime]::UtcNow.Ticks; By = $PID
        Assign = @($res.Assign.Keys | Sort-Object | ForEach-Object { [ordered]@{ Id = "$_"; Machine = "$($res.Assign[$_])" } })
        Why = @($res.Why.Keys | Sort-Object | ForEach-Object { $id = $_; $w = $res.Why[$id]; $any = $false; foreach ($mn in @($w.Keys | Where-Object { "$_" -notlike '_*' -or "$_" -eq '_split' } | Sort-Object)) { $any = $true; [ordered]@{ Id = "$id"; Machine = "$mn"; Text = "$($w[$mn])" } }; if (-not $any) { [ordered]@{ Id = "$id"; Machine = ''; Text = '' } } })
        Est = @($est.Keys | Sort-Object | ForEach-Object { $v = $est[$_]; if ($v) { [ordered]@{ Key = "$_"; Machine = "$($v.Machine)"; Seconds = ([double]$v.Seconds).ToString('R', [Globalization.CultureInfo]::InvariantCulture) } } else { [ordered]@{ Key = "$_"; Machine = ''; Seconds = '' } } }) }
    Write-AtomicText (Get-SharedAssignmentPath $dir $rankHash) ($o | ConvertTo-Json -Compress -Depth 4)
}
# The assignment of the round with signature $sig: the shared one when its file has it, else worked out by $compute (scriptblock $est -> the whole queue's Get-Assignments result, $est
# filled with the estimates) and shared. Returns @{ Res; Est; Shared }. Never waits more than Get-SharedRoundWaitMs; a lock or file that cannot be used means the round is worked out here.
function Get-SharedRound([string]$dir, [string]$sig, [scriptblock]$compute, [string]$rankHash = '') {
    $hash = Get-TextHash $sig
    $path = Get-SharedAssignmentPath $dir $rankHash
    $r = Read-SharedAssignment $dir $hash $rankHash
    if ($r) { return @{ Res = $r.Res; Est = $r.Est; Shared = $true } }
    $sw = [Diagnostics.Stopwatch]::StartNew(); $stamp0 = [IO.File]::GetLastWriteTimeUtc($path).Ticks
    while ($true) {
        $lock = $null
        try { $lock = New-Object IO.FileStream (Get-SharedAssignmentPath $dir $rankHash 'lock'), 'OpenOrCreate', 'ReadWrite', 'None' }
        catch { if (-not (Test-FileContention $_)) { break } }      # (a lock that cannot be made at all: no sharing, the round is worked out here)
        if ($lock) {
            try {
                $r = Read-SharedAssignment $dir $hash $rankHash; if ($r) { return @{ Res = $r.Res; Est = $r.Est; Shared = $true } }
                $est = @{}; $res = & $compute $est
                try { Write-SharedAssignment $dir $hash $res $est $rankHash } catch { }      # (not shared when it cannot be written: the answer is still ours)
                return @{ Res = $res; Est = $est; Shared = $false }
            } finally { $lock.Dispose() }
        }
        # another process works the round out: wait for its file (a stat per poll, the file is read only when it changed), no longer than the bound
        if ($sw.ElapsedMilliseconds -ge (Get-SharedRoundWaitMs)) { break }
        Start-Sleep -Milliseconds 100
        $stamp = [IO.File]::GetLastWriteTimeUtc($path).Ticks
        if ($stamp -ne $stamp0) { $stamp0 = $stamp; $r = Read-SharedAssignment $dir $hash $rankHash; if ($r) { return @{ Res = $r.Res; Est = $r.Est; Shared = $true } } }
    }
    $est = @{}; $res = & $compute $est
    @{ Res = $res; Est = $est; Shared = $false }
}
# A not-free reason (Get-MachineFree's text) that is not load: the machine is out of reach, short of disk, flagged busy for a while, on battery or in maintenance. Load (a busy
# CPU, a full machine) is not: it ends when the other jobs do.
function Test-NonLoadReason([string]$why) { "$why" -match '^(unreachable|disk:|busy flag|on battery|maintenance:)' }
# The machines of $class's table that this job can never use, known when it queues (no probe is made: the machines file's MemGb, else the cached probe's MemTotalGb if it is a day old at most; the toolchain of a probe
# not older than Get-ProbeTrustSeconds): memory under the class's need (Get-MemoryRefusal) or a toolchain that differs or is missing. A ticket's hold leaves them out (Get-ClassHoldOrder).
function Get-ClassRefusedMachines([string]$class, $Ranking, [object[]]$Machines, [string]$dir, [string]$toolchain, [string]$channel) {
    $table = $Ranking.Classes[$class]
    if (-not $table) { return @() }
    $nowT = [DateTime]::UtcNow.Ticks
    @(foreach ($m in @($Machines | Where-Object { $_ })) {
        $n = "$($m.Name)"
        if (-not $table.ContainsKey($n) -or (Test-NoResourceModel $m)) { continue }
        $probe = Read-JsonFile (Join-Path $dir "probe-$n.json")
        # the cached probe's memory counts only within a day (the machine may have been changed since); older, only the machines file's MemGb
        # (one dated in the future, past Get-ProbeClockSlackSeconds, is a clock that stepped: no age to trust)
        $memProbe = if ($probe -and "$($probe.Time)" -match '^[1-9]\d{0,17}$' -and (($nowT - [long]$probe.Time) / 1e7) -le 86400 -and (($nowT - [long]$probe.Time) / 1e7) -ge -(Get-ProbeClockSlackSeconds)) { $probe } else { $null }
        if (Get-MemoryRefusal $class $m $Ranking (Get-MachineCapacity $memProbe $m $Ranking)) { $n; continue }
        if ($toolchain -and $probe -and $probe.Ok -and "$($probe.Time)" -match '^[1-9]\d{0,17}$' -and (($nowT - [long]$probe.Time) / 1e7) -le (Get-ProbeTrustSeconds)) {
            $id = Get-ProbeToolchainIdFor $probe $channel
            if ($null -ne $id -and $id -ne $toolchain) { $n }
        }
    })
}
function Invoke-JobQueue([hashtable]$c) {
    $dir = $c.Dir; Initialize-JobsDir $dir
    $say = $c.Say
    $unreach = Get-BlockedSeconds $c
    $maxWait = Get-MaxWaitSeconds $c "$($c.Class)"
    $dn = Get-DispatcherName $c.Ranking
    # the learning key of the command, in the ticket (job-needs.ps1; a ticket without one is keyed by whoever reads it)
    $nk = $null
    if (Test-Path -LiteralPath 'function:Get-TicketNeedKeys') { try { $kc = Get-NeedKeyConfig $c.Ranking; $kc.Worktree = "$($c.WorktreePath)"; $nk = Get-TicketNeedKeys $c.Command "$($c.Class)" $kc } catch { $nk = $null } }
    $tf = @{ Worktree = $c.Worktree; Class = $c.Class; Group = $c.Group; Only = $c.Only; Pinned = @($c.Pinned); Command = $c.Command; NeedKey = $nk; Toolchain = $(if ("$($c.Toolchain)") { "$($c.Toolchain)" } else { Get-NoToolchainMarker }); Channel = "$($c.Channel)" }
    # an exclusive class's ticket carries the machine it holds (a -Local ticket holds none)
    # (not one this job can never use: another project's reader would hold it empty for a ticket that never runs there)
    if (-not "$($c.Only)" -and (Test-ExclusiveClass "$($c.Class)" $c.Ranking)) {
        $never = @(); try { $never = @(Get-ClassRefusedMachines "$($c.Class)" $c.Ranking $(if (@($c.Machines).Count) { @($c.Machines) } elseif ($c.MachinesNow) { @(& $c.MachinesNow (& $c.Now) $false) } else { @() }) $dir "$($c.Toolchain)" "$($c.Channel)") } catch { $never = @() }
        $tf['Exclusive'] = $true; $tf['FirstChoice'] = Get-ClassFirstChoice "$($c.Class)" $c.Ranking @($c.Pinned) $never; $tf['HoldOrder'] = @(Get-ClassHoldOrder "$($c.Class)" $c.Ranking @($c.Pinned) $never)
    }
    if ($c.Ranking.Classes["$($c.Class)"]) { $tf['Def'] = Get-TicketDefinition "$($c.Class)" $c.Ranking }
    $ticket = New-Ticket $dir $tf
    # every duration inside this process is a Stopwatch (monotonic: a step of the clock, an hour at the daylight-saving change, moves none of them); $c.Now is only the wall
    # clock the placement reads (maintenance windows, a busy flag's end)
    $queuedAt = [Diagnostics.Stopwatch]::StartNew(); $saySw = $null; $downSw = $null; $downAt = @{}; $inAttempt = 0.0
    # The job journal (job-journal.ps1; only with Journal = $true, so the unit tests of the queue write none): one entry with the ticket's id, saved
    # when the job queues, waits (the reasons, at most every 5 s), takes a slot (placement + attempt), ends an attempt and ends. It never fails the job.
    $jr = @{ Entry = $null; Done = $false }
    # Every journal call of this function is guarded (the library's own functions catch, and a replaced or broken one must not matter either): a journal error prints
    # one line and the job goes on without it. A journal that cannot make the entry leaves the job with no journal at all.
    $jWarn = { param($err) try { Write-JournalWarning (Format-JournalError $err) } catch { } }
    if ($c.Journal) {
        try { $jr.Entry = New-JournalEntry @{ Id = $ticket.Id; Parent = $c.Parent; Class = $c.Class; Command = $c.Command; Project = $c.Project; Worktree = $(if ($c.WorktreeLabel) { $c.WorktreeLabel } else { $c.Worktree }); Expect = $c.Expect } }
        catch { $jr.Entry = $null; & $jWarn $_ }
    }
    $j = $jr.Entry
    # $outcome '' = from the exit code and the reason (Get-JournalOutcome).
    $jEnd = { param($code, $outcome, $reason = '') try { if ($jr.Entry -and -not $jr.Done) { $jr.Done = $true; if (-not $outcome) { $outcome = Get-JournalOutcome $code $false $reason }; Complete-JournalEntry $jr.Entry $code $outcome $reason } } catch { & $jWarn $_ } }
    $jWaitSig = ''; $jWaitSw = $null; $downTicks = @{}
    $freeMap = @{}; $reloadNow = $false; $dutyWarned = $false
    $asg = @{ Sig = ''; Res = $null; Est = $null }      # the last round's assignment (Get-AssignmentSignature)
    # queue state that cannot be written (the disk is full, the folder is gone): the job ends as infrastructure, with the reason in the line and the journal
    $stateFail = { param($err) $m = "cannot write queue state: $(Format-MqOneLine $err.Exception.Message)"; & $say "job: ${m} (infrastructure, exit 3)"; & $jEnd 3 'infra' $m }
    # The max wait ends the job as infrastructure (exit 3), each machine's last reason said ($shown and $why2 are those of the last round that looked).
    $why2 = @{}; $shown = @()
    $giveUpWaiting = {
        $waitedAll = $queuedAt.Elapsed.TotalSeconds - $inAttempt
        $allWhy = (($shown | ForEach-Object { "${_}: $(if ($why2.ContainsKey($_) -and $why2[$_]) { $why2[$_] } else { 'slot taken' })" }) -join '; ')
        $giveMsg = "waited $([int]$waitedAll) s without a turn (limit $maxWait s)$(if ($allWhy) { ": $allWhy" })"
        # an exclusive job whose duty file could not be written never reached a back-off: the cause is part of the reason (the journal's `reason` too)
        if ($script:DutyWriteError -and (Test-ExclusiveClass "$($c.Class)" $c.Ranking)) { $giveMsg += "; the exclusive duty cycle's state file cannot be written, so no back-off could begin ($script:DutyWriteError)" }
        & $say "job: ${giveMsg}: giving up (infrastructure, exit 3)"; & $jEnd 3 'infra' $giveMsg
    }
    $rankSig = ''; try { $rankSig = Get-RankingSignature $c.Ranking } catch { }
    try {
        while ($true) {
            # The whole wait is bounded at the top of every round, so a round that ends in `continue` (an attempt given back, a retry) cannot skip it: a job whose attempts are
            # given back for ever (an admission hook that says yes, then no) still ends at the max wait. Time inside attempts does not count.
            if ($queuedAt.Elapsed.TotalSeconds - $inAttempt -ge $maxWait) { & $giveUpWaiting; return 3 }
            # another process deleted our ticket (it could not read our start time), or the file is torn or corrupt: it is ours, write it again
            if (-not (Test-OwnTicketIntact $dir $ticket)) {
                try { Save-Ticket $dir $ticket } catch { & $stateFail $_; return 3 }
            }
            $now = & $c.Now
            $monoNow = Get-DutyMonoT      # (the Stopwatch beside the clock: the probes below take minutes when a worker stalls, and that time is no clock step: Get-DutyClockSteps)
            # the machines as they are now: a disabled or invalid machine is absent (its classes fall back to the dispatcher at once), a disable that ran out is over
            $all = if ($c.MachinesNow) { @(& $c.MachinesNow $now $reloadNow) } else { @($c.Machines) }
            $reloadNow = $false
            $usable = @($all | Where-Object { -not (Get-MachineAbsence $_ $now $unreach) })
            $usableNames = @($usable | ForEach-Object { "$($_.Name)" })
            $pins = Get-TicketPinned $ticket
            # a job that no machine will ever take ends at once with each machine's reason (the config says so, before any probe)
            $blk = Get-JobBlockers $ticket.Class $all $c.Ranking $freeMap @($ticket.Exclude) "$($ticket.Only)" $pins $now $unreach
            if (-not $blk.Placeable) {
                & $say "job: no machine can ever take class $($ticket.Class): $($blk.Text)"
                & $jEnd 3 'infra' "no machine can take class $($ticket.Class): $($blk.Text)"; return 3
            }
            $capable = @(Get-CapableMachines $ticket.Class $usableNames $c.Ranking @($ticket.Exclude) "$($ticket.Only)" $pins)
            $tickets = @(Get-Tickets $dir)
            # machines that any waiting ticket could use: probe those only
            $want = @{}
            $tickets = @($tickets | Where-Object { -not $_.Running })    # a ticket that holds a lease is not waiting for a machine
            foreach ($t in $tickets) {
                $pin = Get-TicketPinned $t
                $tr = Get-TicketRanking $t $c.Ranking
                foreach ($n in (Get-CapableMachines $t.Class $usableNames $tr @($t.Exclude) "$($t.Only)" $pin)) { $want[$n] = $true }
                # a machine that dropped the job is still probed: the class's Fallback (the dispatcher) may take it only when that machine is offline, and
                # a machine with no state counts as alive for ever
                if (-not "$($t.Only)") { foreach ($n in (Get-CapableMachines $t.Class $usableNames $tr @() '' $pin)) { if (-not (Test-FallbackEntry $t.Class $n $tr)) { $want[$n] = $true } } }
            }
            # the measured run time per class and machine (the job journal's medians; the ranking's `Run` where there is none): the wait estimate of a split reads it, and so does the room
            # (a first-run job shrinks only after 0.8 x its class's median run)
            $durs = $null; if ($c.Durations) { try { $durs = & $c.Durations } catch { $durs = $null } }
            $c.RunDurationsNow = $durs
            $states = @(); $why = @{}; $probes = @{}; $freeMap = @{}; $freeShared = @{}
            Set-RankingNeedStore $c.Ranking $dir      # (what each waiting command used before: Get-TicketNeed reads it from the ranking)
            # (the env shortens it for the self test; a FallbackSeconds that is text is the default, 180: Get-RankingWarnings names it)
            $fb = 180
            $fbn = ConvertTo-BoundedNumber $env:MQ_FALLBACK_SECONDS 0 1e9; if ($null -eq $fbn -and $c.Ranking.ContainsKey('FallbackSeconds')) { $fbn = ConvertTo-BoundedNumber $c.Ranking.FallbackSeconds 0 1e9 }
            if ($null -ne $fbn) { $fb = [int]$fbn }
            $nowT = $now.ToUniversalTime().Ticks
            foreach ($m in $usable) {
                if (-not $want[$m.Name]) { continue }
                $held = @(Get-HeldLeases $dir $m.Name)
                $probe = & $c.Probe $m
                $f = Get-MachineFree $probe $c.Toolchain $held.Count $c.Ranking $now $m "$($c.Channel)"
                # The machine's state is shared by every ticket of the round, whoever's dispatcher this is: its Free carries no toolchain check (this dispatcher's own rule would
                # hide the machine from a ticket of a dispatcher that has none, and the lack of one would hand it to a ticket whose toolchain differs). The probe's toolchain goes
                # on the state instead, and Get-Assignments skips the machine per ticket (Get-TicketToolchainRefusal). $f stays this job's own view (reasons, blockers).
                $fs = if ($c.Toolchain) { Get-MachineFree $probe '' $held.Count $c.Ranking $now $m } else { $f }      # (no toolchain: no channel to read either)
                # inside a maintenance window an unreachable machine is busy, not gone: the job waits and the dispatcher does not take over
                $inMaint = $false
                if (-not $probe.Ok) { $pst = Get-PlacementState $m $now; if ($pst.State -eq 'maintenance') { $inMaint = $true; $f = [pscustomobject]@{ Free = $false; Reason = "maintenance: $($pst.Why)"; Permanent = $false }; $fs = $f } }
                $why[$m.Name] = $f.Reason
                if ($c.PruneDisk -and "$($f.Reason)" -like 'disk:*') { try { & $c.PruneDisk $m } catch { } }      # (a worker refused for its disk gets no job, so none ends there to prune it: lib/job-prune.ps1)
                $freeMap[$m.Name] = $f
                $freeShared[$m.Name] = $fs
                $probes[$m.Name] = $probe
                # the room: capacity less the reservations of the live leases (and of the runs the machine reports that no lease explains: other
                # sessions', a drained job), corrected by what the probe saw (Get-MachineRoom)
                $room = Get-MachineRoom $probe $held $m $c.Ranking @(Get-ClosedLeases $dir $m.Name) $durs
                # Reachable (for a class's Fallback machine, the dispatcher): the probe answers, or its failures have lasted less than FallbackSeconds (a
                # dropped Wi-Fi must not send a worker's tests to the controller). Test-MachineReachable reads the probe file's `DownSince`
                # (shared by all processes), up to the last probe, and trusts no probe older than 2 minutes; a probe without a DownSince (fake
                # machines) falls back to this process's own clock.
                if ($probe.Ok) { $downAt.Remove($m.Name) } elseif (-not $downAt.ContainsKey($m.Name)) { $downAt[$m.Name] = $nowT }
                # since when the machine has been unreachable (the journal's "unreachable since"): the shared probe file's DownSince, else this process's own first failure
                if ($probe.Ok -or $inMaint) { $downTicks.Remove($m.Name) } else {
                    $dt = if ($probe.PSObject.Properties['DownSince'] -and "$($probe.DownSince)" -match '^[1-9]\d{0,17}$') { [long]$probe.DownSince } else { [long]$downAt[$m.Name] }
                    if ($dt -gt 0) { $downTicks[$m.Name] = $dt }
                }
                $reach = if ($inMaint) { $true } else { Test-MachineReachable $probe $nowT $fb ([long]$downAt[$m.Name]) }
                $mstate = [pscustomobject]@{ Name = $m.Name; Free = $fs.Free; FreeSlots = [Math]::Max(0, [int]$room.Cap - [int]$room.Jobs); Reachable = $reach; Worktrees = @(Get-SharedWorktrees $held $m.Name $c.Ranking); Machine = $m; Room = $room; DispatcherHold = ''; Leases = @($held); Jumps = (Read-Jumps $dir $m.Name) }
                # what an Overflow entry reads: why a machine is not free, and this controller's load (measured only while some waiting job could overflow to it)
                if (-not $fs.Free) { $mstate | Add-Member -NotePropertyName NotFree -NotePropertyValue "$($fs.Reason)" }
                if ($m.Name -eq $dn -and @($tickets | Where-Object { Test-OverflowEntry "$($_.Class)" $dn (Get-TicketRanking $_ $c.Ranking) }).Count) { $mstate | Add-Member -NotePropertyName Load -NotePropertyValue (Get-ControllerLoad $dir) }
                # (the dispatcher is this controller, whatever the probe says; an unreachable machine has no toolchain to compare)
                if ($probe.Ok -and -not (Test-NoResourceModel $m)) {
                    $mstate | Add-Member -NotePropertyName Rustc -NotePropertyValue "$($probe.Rustc)"
                    if ($probe.PSObject.Properties['Toolchains']) { $mstate | Add-Member -NotePropertyName Toolchains -NotePropertyValue $probe.Toolchains }
                }
                $states += $mstate
            }
            # the duty cycle of an exclusive class (Update-ExclusiveDuty): the empty times and the back-offs of the machines, put on their rooms. A state file it cannot use is no back-off: the hold stays, which the max wait bounds.
            try { Update-ExclusiveDuty $dir $states $tickets $c.Ranking $nowT $monoNow }
            catch { if (-not $dutyWarned) { $dutyWarned = $true; Write-StateWarning "the exclusive duty cycle's state file cannot be used: $(Format-MqOneLine $_.Exception.Message)" } }
            # the machines placement may use this round: enabled, and not blocked for good by their probe (a busy flag with no end): the others are absent, so a class's Fallback or Split
            # dispatcher entry takes over at once. From the SHARED view ($fs, no toolchain rule of this dispatcher's): `$names` serves every ticket of the round, and the tickets of other
            # dispatchers (other toolchains) would see a machine this dispatcher's own toolchain refuses as absent. A ticket's own toolchain is judged per ticket (Get-Assignments).
            $names = @(Get-PlacementNames $all $freeShared $now $unreach)
            # the same question again, now that the probes are in: a machine whose toolchain will not match is a permanent reason too
            $blk = Get-JobBlockers $ticket.Class $all $c.Ranking $freeMap @($ticket.Exclude) "$($ticket.Only)" $pins $now $unreach
            if (-not $blk.Placeable) {
                & $say "job: no machine can ever take class $($ticket.Class): $($blk.Text)"
                & $jEnd 3 'infra' "no machine can take class $($ticket.Class): $($blk.Text)"; return 3
            }
            # every machine this job could use blocked for $unreach s by reasons that are not load (unreachable, disk low, a busy flag with an end, on battery, maintenance):
            # infrastructure (exit 3), not a wait without end. The class's Fallback entry (the dispatcher: always reachable) does not count: it is not a machine the job waits
            # for, it only takes over from the others. The seconds are a Stopwatch's; they start over when any machine is blocked by load or is free (a machine that
            # comes and goes is no outage: MaxWaitSeconds bounds that).
            $core = @($capable | Where-Object { -not (Test-FallbackEntry $ticket.Class $_ $c.Ranking) })
            if ($core.Count -eq 0) { $core = $capable }
            # a machine blocked for good (its memory under the class's need, its toolchain differing) is no machine the job waits for: only the others count, or one of them
            # unreachable would hold the job to MaxWaitSeconds instead of BlockedSeconds
            $perm = @($blk.Blockers | Where-Object { $_.Permanent } | ForEach-Object { $_.Machine })
            $core = @($core | Where-Object { $perm -notcontains $_ })
            $blockedNow = @($core | Where-Object { $why.ContainsKey($_) -and (Test-NonLoadReason "$($why[$_])") })
            # (an Overflow entry does not stop the clock: the job can still overflow meanwhile, but a controller that stays busy must not hold it for MaxWaitSeconds)
            if ($core.Count -gt 0 -and $blockedNow.Count -eq $core.Count) {
                if (-not $downSw) { $downSw = [Diagnostics.Stopwatch]::StartNew() }
                if ($downSw.Elapsed.TotalSeconds -ge $unreach) {
                    if (@($core | Where-Object { "$($why[$_])" -like 'unreachable*' }).Count -eq $core.Count) { $giveMsg = "$($core -join ', ') unreachable for $unreach s" }
                    else { $giveMsg = "$($core -join ', ') blocked for $unreach s ($(($core | ForEach-Object { "${_}: $($why[$_])" }) -join '; '))" }
                    & $say "job: ${giveMsg}: giving up (infrastructure, exit 3)"; & $jEnd 3 'infra' $giveMsg; return 3
                }
            } else { $downSw = $null }
            # The assignment is worked out only as far as this job's own ticket (-StopAfter: what the tickets after it get cannot change its answer), and only when something changed since
            # the last round: every waiting process asks every second, and a round costs far more than the reading of the files (20 waiting jobs cost 10 CPU-seconds a second). Unchanged =
            # the same tickets, probes, leases and rooms (Get-AssignmentSignature) in the same 5 s of the wall clock; a round where the dispatcher's admission hook was asked is never reused
            # (its answer is the hook's, not the files').
            $sig = Get-AssignmentSignature $tickets $states $names $nowT $durs $rankSig
            # With no dispatcher admission hook the round is the same for every waiting process: one works the whole queue out and shares it (Get-SharedRound), the others read it. With a hook
            # the answer is the hook's too (asked per ticket, never shared), so each process works out its own as far as its own ticket.
            $hooked = [bool]($c.DispatcherAdmission -or (Get-ProjectHook $c.Ranking 'Test-DispatcherAdmission'))
            if ($asg.Res -and $asg.Sig -eq $sig) { $res = $asg.Res; $c.EstCache = $asg.Est }
            elseif (-not $hooked) {
                $sh = Get-SharedRound $dir $sig { param($est) Get-Assignments $tickets $states $c.Ranking $names $now $durs $est } $rankSig
                $res = $sh.Res; $c.EstCache = $sh.Est
                $asg = @{ Sig = $sig; Res = $res; Est = $c.EstCache }
            }
            else {
                $c.EstCache = @{}
                $res = Get-Assignments $tickets $states $c.Ranking $names $now $durs $c.EstCache '' "$($ticket.Id)"
                $asked = $false
                # The dispatcher's slot may be shared with other sessions and projects (the project's Test-DispatcherAdmission hook, or the caller's DispatcherAdmission). A SPLIT
                # placement (the workers' wait is over the limit) must not queue behind a run that is not ours: when some ticket got the dispatcher, ask (cached by the hook) and
                # work the assignment out again with the answer. Only Get-Placement's split path reads it: -Local and the offline fallback still go.
                if ((@($res.Assign.Values) -contains $dn) -and ($c.DispatcherAdmission -or (Get-ProjectHook $c.Ranking 'Test-DispatcherAdmission'))) {
                    $asked = $true
                    $ds = @($states | Where-Object { $_.Name -eq $dn }) | Select-Object -First 1
                    if ($ds) {
                        $tid = if ($res.Assign["$($ticket.Id)"] -eq $dn) { "$($ticket.Id)" } else { @($res.Assign.Keys | Where-Object { $res.Assign[$_] -eq $dn }) | Select-Object -First 1 }
                        $tk = @($tickets | Where-Object { "$($_.Id)" -eq "$tid" }) | Select-Object -First 1
                        $hb = ''; try { $hb = "$(Get-DispatcherAnswer $c $tk $false)" } catch { $hb = 'dispatcher admission failed' }
                        if ($hb) { $ds.DispatcherHold = $hb; $res = Get-Assignments $tickets $states $c.Ranking $names $now $durs $c.EstCache '' "$($ticket.Id)" }
                    }
                }
                $asg = if ($asked) { @{ Sig = ''; Res = $null; Est = $null } } else { @{ Sig = $sig; Res = $res; Est = $c.EstCache } }
            }
            $mine = $res.Assign["$($ticket.Id)"]
            # why this ticket waits, per machine: Get-MachineFree's reason (not free), else the text of Test-JobFits or of the hold (free but full)
            $why2 = @{}; foreach ($k in $why.Keys) { $why2[$k] = $why[$k] }
            $mineWhy = $res.Why["$($ticket.Id)"]
            if ($mineWhy) { foreach ($k in $mineWhy.Keys) { if (-not "$($why2[$k])") { $why2[$k] = $mineWhy[$k] } } }
            # the machines the class has an entry for but that are absent: `disabled: <reason>`, `invalid config: <why>`
            $table = $c.Ranking.Classes["$($ticket.Class)"]
            $absent = @()
            foreach ($am in $all) {
                $an = "$($am.Name)"
                if ($usableNames -contains $an -or -not ($table -and $table.ContainsKey($an)) -or @($ticket.Exclude) -contains $an) { continue }
                if ($pins.Count -and $pins -notcontains $an) { continue }
                $ab = Get-MachineAbsence $am $now $unreach
                if ($ab) { $absent += $an; if (-not "$($why2[$an])") { $why2[$an] = "$($ab.Reason)" } }
            }
            if ($mine) {
                $m = $c.Machines | Where-Object { $_.Name -eq $mine } | Select-Object -First 1
                if (-not $m) { $m = $all | Where-Object { $_.Name -eq $mine } | Select-Object -First 1 }
                # a lease (or its admission lock) that cannot be written is no contention, no wait ends it: infrastructure, exit 3 (any other error is not ours)
                try { $adm = Invoke-Admission $c $ticket $m $probes[$m.Name] $states $names $now $c.AfterRead }
                catch {
                    # (the ticket file that cannot be written under the admission lock is the same kind of failure: Invoke-Admission says "cannot write queue state: <cause>")
                    if ("$($_.Exception.Message)" -notlike 'cannot write the lease:*' -and "$($_.Exception.Message)" -notlike 'cannot write queue state:*') { throw }
                    $lm = "$($_.Exception.Message)"
                    & $say "job: ${lm} (infrastructure, exit 3)"; & $jEnd 3 'infra' $lm; return 3
                }
                $lease = $adm.Lease; $need = $adm.Need; $room2 = $adm.Room; $res2 = $adm.Res
                if ($adm.Stale) { $reloadNow = $true }     # the machine was disabled after the list was read (the admission saw it under the lock): read the list again
                # the second look under the lock is the newer one: when it found no room (another dispatcher took it), that is the reason the job waits
                if ($res2 -and -not $lease) { $mw = $res2.Why["$($ticket.Id)"]; if ($mw) { foreach ($k in $mw.Keys) { if (-not "$($why2[$k])") { $why2[$k] = $mw[$k] } } } }
                if ($lease) {
                    $waited = $queuedAt.Elapsed.TotalSeconds - $inAttempt
                    & $say ("job: class {0} -> {1} (slot {2}), waited {3:N0} s" -f $ticket.Class, $m.Name, $lease.Slot, $waited)
                    $sw = [Diagnostics.Stopwatch]::StartNew()
                    # the placement and the attempt, written before it starts; a remote attempt gets its run id now (mq remote -RunId), so the monitor can
                    # link the runner's processes to it, and the dispatcher's attempt is linked by the journal id in hidden-run.js's command line
                    # (each part in a try of its own: a placement that cannot be worked out still leaves the attempt; a failed run id leaves '' and remote names its own)
                    # (the run id was made at the admission and is in the lease: the probe's line of the run is matched to the lease by it, journal or not)
                    $rid = "$($lease.Info.run)"
                    # why it runs here (kind owner, split, fallback, ...): the journal keeps it, and the attempt gets it (the dispatcher's `--local "<reason>"` for the monitor)
                    $plc = $null
                    try { $plc = Get-PlacementReason $ticket.Class $m.Name $states $why2 $c.Ranking "$($ticket.Only)" @($c.Pinned | Where-Object { $_ }) $downTicks $need $room2 @($ticket.Exclude) } catch { if ($j) { Write-JournalWarning (Format-JournalError $_) } }
                    # (a group runner reads this line to put the same placement on its group entry)
                    if ($plc -and "$($plc.kind)" -in 'split', 'fallback') { & $say "job: placement $($plc.kind): $($plc.reason)" }
                    # (made with or without a journal: the lease needs it below, so `mq machine disable --now` can stop the run)
                    try { if (-not $rid -and $m.Transport -notin 'self', 'fake') { $rid = New-RunId } } catch { $rid = ''; if ($j) { Write-JournalWarning (Format-JournalError $_) } }
                    if ($j) {
                        try { if ($plc) { Set-JournalPlacement $j $plc } } catch { Write-JournalWarning (Format-JournalError $_) }
                        $jLog = ''; $jLink = @()
                        try {
                            if ($rid) { $jLog = Get-RemoteLocalLogPath $m.Name $rid; $jLink = @($rid) }
                            elseif ($m.Transport -eq 'self') { $jLink = @($ticket.Id) }
                        } catch { $rid = ''; $jLog = ''; $jLink = @(); Write-JournalWarning (Format-JournalError $_) }
                        try { Add-JournalAttempt $j $m.Name $rid $jLog $jLink (Get-NeedGrant $need) } catch { & $jWarn $_ }
                    }
                    # the lease names the run, so `mq machine disable --now` can stop it
                    if ($rid) { Set-LeaseRun $lease $rid "$($c.Top)" }
                    # (an abandoned attempt's runner may still be running: no closed record, which would hide it from the room until the probe sees it)
                    $r = $null
                    # (time inside an attempt is not waiting; an attempt that was GIVEN BACK never ran, its seconds were waiting: a hook that is slow and then says no, every round, must not
                    # push the max wait out to several times its limit. A stop by `machine disable --now` did run.)
                    try { $r = & $c.Attempt $m $c.Command $ticket $rid $need $plc } finally { if (-not ($r -and $r -isnot [array] -and $r.Requeue -and -not $r.Disabled)) { $inAttempt += $sw.Elapsed.TotalSeconds }; if ($r -and $r.Abandoned) { Close-Lease $lease -Discard } else { Close-Lease $lease } }
                    # A result the loop cannot read (nothing returned, or stray output before it, or no exit code): never an exit 0. Stray output ahead of the result
                    # is skipped (the last item that has a `Code` is the result); without any, the attempt is infrastructure (exit 3) and the journal says why.
                    if ($r -is [array]) { $r = @($r | Where-Object { $null -ne $_ -and $null -ne $_.Code })[-1] }
                    if ($null -eq $r -or ($null -eq $r.Code -and -not $r.Requeue)) {
                        $noRes = "the attempt on $($m.Name) returned no result"
                        & $say "job: ${noRes}: infrastructure (exit 3)"
                        if ($j) { try { Close-JournalAttempt $j 'infra' 3 $noRes } catch { & $jWarn $_ } }
                        & $jEnd 3 'infra' $noRes
                        return 3
                    }
                    # `mq machine disable --now` stopped this attempt (its marker is newer than the lease): the job goes back to placement as a new round, as a given-back
                    # attempt does, not as a retry after an abandon (which would exclude the machine, or stay on it): the dispatcher fallback may take it
                    if ($r.Abandoned -and -not $r.Requeue -and $lease -and $lease.Info) {
                        $sn = $null; try { $sn = Get-StopNowAfter $dir $m.Name ([long]$lease.Info.admitted) } catch { }
                        if ($sn) { $r = @{ Code = 3; Abandoned = $true; Requeue = $true; Disabled = $true; Reason = "machine disabled: $($sn.reason)"; PeakMb = [long]$r.PeakMb } }
                    }
                    # a given-back attempt (Requeue) never ran: attempt outcome `abandoned`, no exit code, reason `requeued: <why>` (a stop by `mq machine disable --now`: `machine disabled: <reason>` as it is); not `infra`, which reads like an outage
                    # the figures the runner measured (peak cores, average cores, CPU seconds): journal fields only when measured, and (only then) one more argument, so a
                    # replaced journal function that takes the older five still works
                    if ($j) {
                        try {
                            if ($r.Requeue) { Close-JournalAttempt $j 'abandoned' $null $(if ($r.Disabled) { "$($r.Reason)" } else { "requeued: $($r.Reason)" }) }
                            else {
                                $ca = @($j, (Get-JournalOutcome $r.Code ([bool]$r.Abandoned) "$($r.Reason)"), $r.Code, "$($r.Reason)", ([long]$r.PeakMb))
                                if ([double]$r.PeakCores -gt 0 -or [double]$r.AvgCores -gt 0 -or [double]$r.CpuSec -gt 0) { $ca += @{ PeakCores = [double]$r.PeakCores; AvgCores = [double]$r.AvgCores; CpuSec = [double]$r.CpuSec } }
                                Close-JournalAttempt @ca
                            }
                        } catch { Write-JournalWarning (Format-JournalError $_) }
                    }
                    # the learning key's sample (job-needs.ps1): what this attempt used, under the key of its command, on this machine. Never fails or delays the job. Only with
                    # the runner's own seconds (RunSec): an older worker has none, and the attempt's stopwatch includes the sync and the wait for a slot.
                    if (-not $r.Requeue -and [double]$r.RunSec -gt 0 -and (Get-Command Add-NeedSample -CommandType Function -ErrorAction SilentlyContinue)) {
                        try {
                            [void](Add-NeedSample $dir @{ Machine = $m.Name; Os = "$(Get-MachineProp $m 'Os')"; MemGb = (Get-MachineCapacity $probes[$m.Name] $m $c.Ranking).MemGb; Class = $ticket.Class; Command = $c.Command; Worktree = "$($c.WorktreePath)"; Config = (Get-NeedKeyConfig $c.Ranking)
                                Outcome = (Get-JournalOutcome $r.Code ([bool]$r.Abandoned) "$($r.Reason)"); Sec = [double]$r.RunSec; PeakMb = [long]$r.PeakMb
                                PeakCores = [double]$r.PeakCores; AvgCores = [double]$r.AvgCores; CpuSec = [double]$r.CpuSec })
                        } catch { & $jWarn $_ }
                    }
                    if ($r.Requeue) {
                        # given back, not abandoned: the split's dispatcher slot was taken between the admission and the start. No exclude and no retry
                        # count: the ticket waits again for the workers or for a free slot (the estimate decides again)
                        if ($r.Disabled) { $reloadNow = $true; & $say ("job: attempt on {0} stopped after {1:N0} s ({2}); the job goes back to placement" -f $m.Name, $sw.Elapsed.TotalSeconds, "$($r.Reason)") }
                        else { & $say ("job: attempt on {0} given back after {1:N0} s ({2}); the job waits in the queue again" -f $m.Name, $sw.Elapsed.TotalSeconds, "$($r.Reason)") }
                        $ticket.Running = $false
                        try { Save-Ticket $dir $ticket } catch { & $stateFail $_; return 3 }
                        Start-Sleep -Milliseconds ([Math]::Max([int]$c.PollMs, 100))
                        continue
                    }
                    if ($r.Abandoned) {
                        # no other machine can run the class (an exclusive class with one worker), or only a Fallback one (the dispatcher of the test classes): the
                        # job stays on its machine, a bounded number of times. The dispatcher takes over only when the machine is UNREACHABLE for
                        # FallbackSeconds (the placement's rule), never because one attempt there was abandoned.
                        $left = @(Get-CapableMachines $ticket.Class $usableNames $c.Ranking (@($ticket.Exclude) + $m.Name) "$($ticket.Only)" (Get-TicketPinned $ticket))
                        $fbLeft = @($left | Where-Object { Test-FallbackEntry $ticket.Class $_ $c.Ranking })
                        $again = if ($ticket.PSObject.Properties['SameRetries']) { [int]$ticket.SameRetries } else { 0 }
                        $next = Get-RetryAfterAbandon $m.Transport (Test-FallbackEntry $ticket.Class $m.Name $c.Ranking) ($left.Count - $fbLeft.Count) $fbLeft.Count $again
                        $lastWhy = "$($r.Reason)"; if (-not $lastWhy) { $lastWhy = 'no reason reported' }
                        $retryMax = Get-SameRetryLimit ($fbLeft.Count -gt 0)
                        if ($next -eq 'same') {
                            $ticket | Add-Member -NotePropertyName SameRetries -NotePropertyValue ($again + 1) -Force
                            & $say ("job: attempt on {0} abandoned after {1:N0} s (exit {2}: {5}); no other machine may run it now: retry {3} of {4} on {0}" -f $m.Name, $sw.Elapsed.TotalSeconds, $r.Code, ($again + 1), $retryMax, $lastWhy)
                            $ticket.Running = $false
                            try { Save-Ticket $dir $ticket } catch { & $stateFail $_; return 3 }
                            if (Get-Command Add-JobHistory -ErrorAction SilentlyContinue) { Add-JobHistory $dir $ticket.Class $m.Name $sw.Elapsed.TotalSeconds $r.Code $true }
                            $pause = if ($null -ne $c.RetryPauseMs) { [int]$c.RetryPauseMs } else { [Math]::Max([int]$c.PollMs, 1000) * 5 }
                            Start-Sleep -Milliseconds $pause
                            continue
                        }
                        if ($next -eq 'giveup') {
                            & $say ("job: {0} abandoned {1} attempts (the first and {2} retries); the {3} runs this class only while {0} is unreachable (infrastructure, exit 3). Last attempt: exit {4}, {5}" -f $m.Name, ($again + 1), $again, (($fbLeft | ForEach-Object { $_ }) -join ', '), $r.Code, $lastWhy)
                            if (Get-Command Add-JobHistory -ErrorAction SilentlyContinue) { Add-JobHistory $dir $ticket.Class $m.Name $sw.Elapsed.TotalSeconds $r.Code $true }
                            & $jEnd 3 'infra' $lastWhy
                            return 3
                        }
                        & $say ("job: attempt on {0} abandoned after {1:N0} s (exit {2}: {3}); the whole job moves to another machine" -f $m.Name, $sw.Elapsed.TotalSeconds, $r.Code, $lastWhy)
                        # the retries on the machine the job leaves are used up with it: the next machine (or this one, after the dispatcher's turn) counts afresh
                        $ticket | Add-Member -NotePropertyName SameRetries -NotePropertyValue 0 -Force
                        $ticket.Exclude = @($ticket.Exclude) + $m.Name; $ticket.Running = $false
                        try { Save-Ticket $dir $ticket } catch { & $stateFail $_; return 3 }
                        if (Get-Command Add-JobHistory -ErrorAction SilentlyContinue) { Add-JobHistory $dir $ticket.Class $m.Name $sw.Elapsed.TotalSeconds $r.Code $true }
                        continue
                    }
                    & $say ("job: finished on {0} in {1:N0} s, exit {2}" -f $m.Name, $sw.Elapsed.TotalSeconds, $r.Code)
                    if (Get-Command Add-JobHistory -ErrorAction SilentlyContinue) { Add-JobHistory $dir $ticket.Class $m.Name $sw.Elapsed.TotalSeconds $r.Code $false }
                    if ($j) { & $jEnd $r.Code '' "$($r.Reason)" }
                    return [int]$r.Code
                }
            }
            # the machines of the line the job shows: the ones it could use, and the absent ones the class has an entry for
            $shown = @($usableNames | Where-Object { $capable -contains $_ }) + $absent
            # the whole wait is bounded as well: a job that has waited $maxWait s (not counting its attempts) without a turn ends as infrastructure, each machine's reason said
            if ($queuedAt.Elapsed.TotalSeconds - $inAttempt -ge $maxWait) { & $giveUpWaiting; return 3 }
            # why the job still waits, for the journal: its place in the line and, per machine it could use, the short reason (saved when they change, at most every 5 s)
            if ($j -and (-not $jWaitSw -or $jWaitSw.Elapsed.TotalSeconds -ge 5)) {
                try {
                    $ahead1 = @(Get-TicketOrder $tickets | ForEach-Object { $_.Ticket.Id })
                    $pos1 = [Array]::IndexOf($ahead1, $ticket.Id)
                    $wm = @($shown | ForEach-Object {
                        $w1 = [ordered]@{ machine = $_; why = (Get-ShortWhy "$($why2[$_])") }
                        if ($downTicks.ContainsKey($_) -and "$($why[$_])" -like 'unreachable*') { $w1['downSince'] = (ConvertTo-EpochMs ([long]$downTicks[$_])) }
                        $w1
                    })
                    $sig = "$($pos1 + 1)/$($tickets.Count)|" + (($wm | ForEach-Object { "$($_.machine):$($_.why)" }) -join ',')
                    if ($sig -ne $jWaitSig -or $script:JournalDirty) { $jWaitSig = $sig; $jWaitSw = [Diagnostics.Stopwatch]::StartNew(); Set-JournalWait $j @{ position = ($pos1 + 1); of = $tickets.Count; machines = $wm } }
                } catch { $jWaitSw = [Diagnostics.Stopwatch]::StartNew(); Write-JournalWarning (Format-JournalError $_) }
            }
            if (-not $saySw -or $saySw.Elapsed.TotalMilliseconds -gt $c.IdleMs) {
                $ahead = @(Get-TicketOrder $tickets | ForEach-Object { $_.Ticket.Id })
                $pos = [Array]::IndexOf($ahead, $ticket.Id)
                $reasons = ($shown | ForEach-Object { if ($why2.ContainsKey($_) -and $why2[$_]) { "${_}: $($why2[$_])" } else { "${_}: slot taken" } }) -join '; '
                & $say ("job: queued ({0} of {1}), class {2}, waiting {3:N0} s [{4}]" -f ($pos + 1), $tickets.Count, $ticket.Class, $queuedAt.Elapsed.TotalSeconds, $reasons)
                $saySw = [Diagnostics.Stopwatch]::StartNew()
            }
            Start-Sleep -Milliseconds ([int]$c.PollMs)
        }
    } catch {
        # a throw out of the loop (a bug, a state file nobody foresaw): the journal keeps its cause, not an empty reason; the error goes on to the caller as before. Ctrl+C is no error.
        if ($_.Exception -isnot [Management.Automation.PipelineStoppedException]) { try { $jr.Err = "$(Format-MqOneLine $_.Exception.Message)" } catch { } }
        throw
    } finally {
        # no result (Ctrl+C, a throw): the journal says stopped, with the error's text when there was one; a normal end has written its own
        if ($jr.Entry -and -not $jr.Done) { & $jEnd $null 'stopped' $(if ($jr.Err) { "$($jr.Err)" } else { 'interrupted' }) }
        Remove-Ticket $dir $ticket
    }
}
