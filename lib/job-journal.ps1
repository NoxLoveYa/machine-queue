# The job journal, writer side (docs/journal.md): one JSON file per job in <jobs dir>\journal\<id>.json, written whole by the one process that owns the
# job (Write-AtomicText: temp file + File.Replace), so a monitor can show where every job ran and why. The schema is `job-journal/1`; a reader (the machine
# monitor) depends on it, so a field is added only as an optional one.
# Dot-sourced by job-main.ps1 and remote-main.ps1 after job-queue.ps1 (Write-AtomicText, Get-ProcessStart, New-TicketId, Read-JsonFile) and config.ps1 (Get-JobsDir).
# A journal error never fails or delays a job: every function here catches, and the first error prints one `<tool>: journal: <error>` line.
# Times are epoch milliseconds from this controller's clock only. The cap is the newest 100 finished entries; a live entry is never deleted.
# Windows PowerShell 5.1 and pwsh 7. ASCII only (5.1 reads a file without a BOM as ANSI).

$script:JournalWho = 'job'            # the tool's name in the one warning line (mq remote sets its own)
$script:JournalOriginName = 'desktop' # the controller's name in `origin.machine` (the project's Dispatcher.Name; job-main and remote-main set it)
$script:JournalKinds = @{}            # class -> kind (test, build, run) for the classes whose name does not say it (the ranking's optional `Kinds` table; job-main sets it)
$script:JournalKindRules = @()        # the limit rules (Get-KindRules) that set a kind of command apart; a command cut for the entry is classified whole (job-main sets it)
$script:JournalWarned = $false
$script:JournalOff = $false           # set by a lasting save error, or the 3rd busy one in a row: every later save, prune and sweep of this process returns at once
$script:JournalFailStreak = 0         # failed saves in a row because the file was busy (a sharing violation)
$script:JournalDirty = $false         # the last save was skipped (busy): the queue's wait hook saves again at its next turn, not only when the wait changes
$script:JournalMaxBusy = 3            # busy saves in a row that switch the journal off (a broken journal costs a job 3 x 200 ms, never more)
$script:JournalSaveTries = 8          # Write-AtomicText tries of a save (8 x 25 ms = about 200 ms)
$script:JournalBudgetMs = 2000        # the most time a prune or a sweep takes
$script:JournalEpochTicks = [long]621355968000000000     # 1970-01-01 in .NET ticks

function Get-JournalDir { if ($env:MQ_JOURNAL_DIR) { $env:MQ_JOURNAL_DIR } else { Join-Path (Get-JobsDir) 'journal' } }
function Get-JournalNowMs { [long][DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
# The start of a process of this controller as epoch ms (0 = unknown: a reader then never folds or trusts it as the same process).
function Get-ProcessStartMs([int]$id) { $t = Get-ProcessStart $id; if ($t -gt 0) { [long](($t - $script:JournalEpochTicks) / 10000) } else { [long]0 } }
function ConvertTo-EpochMs([long]$utcTicks) { [long](($utcTicks - $script:JournalEpochTicks) / 10000) }
# "<exception type>: <message>" of an ErrorRecord, for the one warning line
function Format-JournalError($err) { "$($err.Exception.GetType().Name): $($err.Exception.Message)" }
function Write-JournalWarning([string]$text) { if ($script:JournalWarned) { return }; $script:JournalWarned = $true; Write-Host "$($script:JournalWho): journal: $text" }
# The entry files (or $pattern) of the journal folder as full paths. Directory.GetFiles lists names only: Get-ChildItem stats each file and throws "An object at the specified
# path does not exist" when another process swaps that file (File.Replace) between the listing and the stat.
function Get-JournalFiles([string]$dir, [string]$pattern = '*.json') { try { @([IO.Directory]::GetFiles($dir, $pattern)) } catch [IO.DirectoryNotFoundException] { @() } }
function Limit-JournalText([string]$s, [int]$max) { $s = "$s"; if ($s.Length -gt $max) { $s.Substring(0, $max) } else { $s } }

# The local log `mq remote` keeps for a run (Wait-Run in remote-main.ps1 writes it): known before the run starts. The same folder as Get-RemoteLogDir.
function Get-RemoteLocalLogPath([string]$machine, [string]$runId) { Join-Path (Join-Path (Get-JobsDir) 'remote-logs') "$machine-$runId.log" }

# The first 6 words of the command plus the test filter of a `cargo test`: the first plain argument after `test`, else the first one after the bare `--` (the
# test binary's own arguments; the harness flags that take a value are skipped), when it is past the 6 words. A label never ends in a bare `--`.
function Get-JournalLabel([string[]]$command) {
    $w = @($command | Where-Object { "$_" -ne '' } | ForEach-Object { "$_" })
    $label = @($w | Select-Object -First 6)
    if ($w.Count -gt 6 -and $w[0] -eq 'cargo') {
        $t = [Array]::IndexOf($w, 'test')
        if ($t -ge 1 -and $t -le 2) {
            $valued = @('-p', '--package', '--test', '--bin', '--features', '-F', '--target', '-j', '--jobs', '--profile', '--manifest-path', '--exclude', '--example', '--bench', '--target-dir')
            $harness = @('--test-threads', '--skip', '--format', '--color', '--logfile', '--shuffle-seed', '--report-time', '--ensure-time', '-Z')
            $afterDash = $false
            for ($i = $t + 1; $i -lt $w.Count; $i++) {
                if ($w[$i] -eq '--') { if ($afterDash) { break }; $afterDash = $true; continue }
                if ($valued -contains $w[$i] -and -not $afterDash) { $i++; continue }
                if ($harness -contains $w[$i] -and $afterDash) { $i++; continue }
                if ($w[$i].StartsWith('-')) { continue }
                if ($i -ge 6) {
                    if ($afterDash -and $label -notcontains '--') { $label += '--' }
                    $label += $w[$i]
                }
                break
            }
        }
    }
    while ($label.Count -gt 1 -and $label[-1] -eq '--') { $label = @($label | Select-Object -First ($label.Count - 1)) }
    Limit-JournalText ($label -join ' ') 200
}
# The monitor's job kind (icon): from the command, else from the class: the ranking's `Kinds` table (class -> test|build|run) first, else the class's name
# (build or release in it: build; test, gate, timing, window, stress, portable, check or lint in it: test), else run.
function Get-JournalKind([string]$class, [string[]]$command) {
    $text = " $(@($command) -join ' ') "
    if ($text -match '\s(test|nextest)\s|checks\.ps1|\.test\.') { return 'test' }
    if ($text -match '\s(build|check|clippy|fmt|doc)\s') { return 'build' }
    if ($class -and $script:JournalKinds -is [hashtable] -and $script:JournalKinds.ContainsKey($class) -and "$($script:JournalKinds[$class])" -in 'test', 'build', 'run') { return "$($script:JournalKinds[$class])" }
    if ($class -match 'build|release') { return 'build' }
    if ($class -match 'test|gate|timing|window|stress|portable|check|lint') { return 'test' }
    'run'
}
# `mq remote`'s / the queue's result as the journal's outcome: ok, failed, limit (the poller or the runner stopped the run at its limit or as hung: exit 124
# and a $reason that names it, "time limit N s", "no output for N s" or "hung: no CPU for N s (tree: ...)"; a command that exits 124 itself is `failed`),
# stopped (a person ran `mq remote -Stop`: exit 130, "stopped by hand ...") or infra (the infrastructure ended it).
function Get-JournalOutcome($code, [bool]$infra = $false, [string]$reason = '') {
    if ($infra) { return 'infra' }
    if ($null -ne $code -and [int]$code -eq 124 -and "$reason" -match '^(time limit|no output for|hung: no CPU for) \d+ s') { return 'limit' }
    if ($null -ne $code -and [int]$code -eq 130 -and "$reason" -like 'stopped by hand*') { return 'stopped' }
    if ($null -ne $code -and [int]$code -eq 0) { return 'ok' }
    'failed'
}

# The entry as one compact JSON line, at most 16 KB (the attempts in the middle go first when a job retried very often).
function ConvertTo-JournalJson($e) {
    $text = ConvertTo-Json $e -Depth 8 -Compress
    while ([Text.Encoding]::UTF8.GetByteCount($text) -gt 15500 -and $e['attempts'].Count -gt 2) { $e['attempts'].RemoveAt(1); $text = ConvertTo-Json $e -Depth 8 -Compress }
    $text
}

# $f: Id (default a new ticket-style id), Parent, Kind, Label, Command (string[]), Class, Project, Worktree, WorktreeKey, Adopted, Expect ('fail' = a fail-first run). Returns the entry (an ordered
# dictionary; the other functions mutate and save it) or $null when it could not be made. Writes the file: state `queued`.
function New-JournalEntry([hashtable]$f) {
    try {
        $now = Get-JournalNowMs
        $cmd = @($f.Command | ForEach-Object { "$_" })
        $id = if ($f.Id) { "$($f.Id)" } else { New-TicketId }
        if ($id -notmatch '^[A-Za-z0-9._-]{1,80}$') { return $null }
        $start = Get-ProcessStartMs $PID
        $e = [ordered]@{
            schema = 'job-journal/1'; id = $id; parent = $(if ($f.Parent -and "$($f.Parent)" -match '^[A-Za-z0-9._-]{1,80}$') { "$($f.Parent)" } else { $null })
            kind = Limit-JournalText $(if ($f.Kind) { $f.Kind } else { Get-JournalKind "$($f.Class)" $cmd }) 20
            label = $(if ($f.Label) { Limit-JournalText $f.Label 200 } else { Get-JournalLabel $cmd })
            command = Limit-JournalText ($cmd -join ' ') 1500
            class = Limit-JournalText "$($f.Class)" 40; project = Limit-JournalText "$($f.Project)" 80; worktree = Limit-JournalText "$($f.Worktree)" 80
            origin = [ordered]@{ machine = $script:JournalOriginName; pid = $PID; pidStart = $start }
            owner = [ordered]@{ pid = $PID; pidStart = $start }
            state = 'queued'; wait = $null; placement = $null
            times = [ordered]@{ requested = $now; started = $null; ended = $null }
            attempts = (New-Object Collections.ArrayList)
            exit = $null; outcome = $null; updated = $now
        }
        # the worktree's key (the one the leases name, Get-WorktreeKey): `worktree` is only a label. Left out when unknown (an adopted run), read as ''.
        if ("$($f.WorktreeKey)") { $e['worktreeKey'] = Limit-JournalText "$($f.WorktreeKey)" 80 }
        # the command is cut for the entry, a limit rule may match past the cut: the kind (the rule's Match, '' = none) is read off the whole command, only for a cut one (the reader classifies the rest)
        if (($cmd -join ' ').Length -gt 1500 -and @($script:JournalKindRules).Count) { try { $e['cmdKind'] = "$(Get-CommandKind "$($f.Class)" ($cmd -join ' ') $script:JournalKindRules)" } catch { } }
        if ($f.Adopted) { $e['adopted'] = $true }
        if ("$($f.Expect)" -eq 'fail') { $e['expect'] = 'fail' }
        Save-JournalEntry $e
        return $e
    } catch { Write-JournalWarning (Format-JournalError $_); return $null }
}
# A short lock on the entry file (a reader that does not share delete, Defender scanning a fresh file, another job's sweep): a sharing violation (0x80070020) or
# a lock violation (0x80070021) of the swap. Anything else (no folder, a file where the folder should be, no access, a full disk) is lasting.
function Test-JournalBusy($err) {
    $x = $err.Exception
    while ($x.InnerException -and $x -isnot [IO.IOException]) { $x = $x.InnerException }      # a .NET call wraps its IOException in a MethodInvocationException
    if ($x -isnot [IO.IOException] -or $x -is [IO.DirectoryNotFoundException] -or $x -is [IO.FileNotFoundException] -or $x -is [IO.PathTooLongException]) { return $false }
    $code = $x.HResult -band 0xFFFF
    $code -eq 32 -or $code -eq 33
}
# Writes the whole in-memory entry, so a save that was skipped is made good by the next one. A lasting error switches the journal off for this process at once; a
# busy file only skips this save, and the third one in a row switches it off (a job waits 3 x 200 ms at the most; the sweep finishes the entry later).
function Save-JournalEntry($e) {
    if ($null -eq $e -or $script:JournalOff) { return }
    try {
        $dir = Get-JournalDir
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
        $e['updated'] = Get-JournalNowMs
        Write-AtomicText (Join-Path $dir "$($e['id']).json") (ConvertTo-JournalJson $e) $script:JournalSaveTries
        $script:JournalFailStreak = 0; $script:JournalDirty = $false
    } catch {
        $script:JournalDirty = $true
        if (Test-JournalBusy $_) { $script:JournalFailStreak++; if ($script:JournalFailStreak -ge $script:JournalMaxBusy) { $script:JournalOff = $true } }
        else { $script:JournalOff = $true }
        if ($script:JournalOff) { $script:JournalDirty = $false }
        Write-JournalWarning (Format-JournalError $_)
    }
}
# (The readers below open entries with ReadAllText, FileShare.Read: a swap that meets one fails before it moves anything, and the save retries. Opening with
# FileShare.Delete was tried: 1 run in 3 of job-journal.test's 4 concurrent writers then failed with "Replace: Unable to find the specified file", the retry
# of a swap that had already moved the temp file.)
# A group entry (no attempts of its own, a caller that runs several jobs) starts running now.
function Set-JournalRunning($e) {
    if ($null -eq $e) { return }
    try { $e['times']['started'] = Get-JournalNowMs; $e['state'] = 'running'; Save-JournalEntry $e } catch { Write-JournalWarning (Format-JournalError $_) }
}
# placement: the ordered dictionary of Get-PlacementReason (or $null).
function Set-JournalPlacement($e, $placement) {
    if ($null -eq $e) { return }
    try { $e['placement'] = $placement; Save-JournalEntry $e } catch { Write-JournalWarning (Format-JournalError $_) }
}
# wait: @{ position; of; machines = @(@{ machine; why; downSince? }) } while the job queues; $null clears it. `since` is kept from the first save.
function Set-JournalWait($e, $wait) {
    if ($null -eq $e) { return }
    try {
        if ($null -eq $wait) { $e['wait'] = $null; if ($e['state'] -eq 'waiting') { $e['state'] = 'queued' } }
        else {
            $since = if ($e['wait'] -and $e['wait']['since']) { $e['wait']['since'] } else { Get-JournalNowMs }
            $e['wait'] = [ordered]@{ since = $since; position = [int]$wait.position; of = [int]$wait.of; machines = @($wait.machines) }
            $e['state'] = 'waiting'
        }
        Save-JournalEntry $e
    } catch { Write-JournalWarning (Format-JournalError $_) }
}
# A new running attempt on $machine (a remote one: its run id, local log and link strings). The first one sets times.started and clears the wait.
function Add-JournalAttempt($e, [string]$machine, [string]$runId = '', [string]$log = '', [string[]]$link = @(), [int]$threads = 0) {
    if ($null -eq $e) { return }
    try {
        $now = Get-JournalNowMs
        $cnt = $e['attempts'].Count
        $a = [ordered]@{ n = $(if ($cnt) { [int]$e['attempts'][$cnt - 1]['n'] + 1 } else { 1 }); machine = $machine; started = $now; ended = $null; outcome = 'running' }
        if ($runId) { $a['runId'] = $runId }
        if ($log) { $a['log'] = Limit-JournalText $log 300 }
        $l = @($link | Where-Object { $_ -and "$_".Length -ge 6 -and "$_".Length -le 120 } | Select-Object -First 4)
        if ($l.Count) { $a['link'] = $l }
        if ($threads -gt 0) { $a['threads'] = $threads }      # the thread grant of the scheduler (optional field)
        [void]$e['attempts'].Add($a)
        if ($null -eq $e['times']['started']) { $e['times']['started'] = $now }
        $e['wait'] = $null; $e['state'] = 'running'
        Save-JournalEntry $e
    } catch { Write-JournalWarning (Format-JournalError $_) }
}
# Ends the running attempt (the last one) with its outcome (Get-JournalOutcome), exit code and the reason of an infra end. $peakMb: the
# command's peak memory in MB as the runner measured it (0 = not measured: no field). $usage: @{ PeakCores; AvgCores; CpuSec } of the same measurement
# (docs/transport/limits-and-usage.md, "Usage"); each is a field of the attempt only when above 0, rounded to 2 decimals.
function Close-JournalAttempt($e, [string]$outcome, $exit = $null, [string]$reason = '', [long]$peakMb = 0, $usage = $null) {
    if ($null -eq $e) { return }
    try {
        $n = $e['attempts'].Count
        if ($n -eq 0) { return }
        $a = $e['attempts'][$n - 1]
        if ($a['outcome'] -ne 'running') { return }
        $a['ended'] = Get-JournalNowMs; $a['outcome'] = $outcome
        if ($null -ne $exit) { $a['exit'] = [int]$exit }
        if ($reason) { $a['reason'] = Limit-JournalText $reason 200 }
        if ($peakMb -gt 0) { $a['peakMemMb'] = $peakMb }      # optional field: what -History -Needs reads
        if ($usage -is [System.Collections.IDictionary]) {
            foreach ($k in 'PeakCores', 'AvgCores', 'CpuSec') {
                $v = 0.0; if ($usage.Contains($k) -and [double]::TryParse("$($usage[$k])", [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$v) -and $v -gt 0 -and $v -le 1e7) { $a[$k.Substring(0, 1).ToLowerInvariant() + $k.Substring(1)] = [Math]::Round($v, 2) }
            }
        }
        if ($e['state'] -eq 'running') { $e['state'] = 'queued' }      # between attempts (a retry); the end of the job sets its own state
        Save-JournalEntry $e
    } catch { Write-JournalWarning (Format-JournalError $_) }
}
# The job is over: ended, exit ($null for stopped), outcome (ok failed limit infra stopped) and state; a still running attempt ends with it; then the prune.
function Complete-JournalEntry($e, $exit, [string]$outcome, [string]$reason = '', [long]$peakMb = 0, $usage = $null) {
    if ($null -eq $e) { return }
    try {
        $n = $e['attempts'].Count
        if ($n -gt 0 -and $e['attempts'][$n - 1]['outcome'] -eq 'running') { Close-JournalAttempt $e $outcome $exit $reason $peakMb $usage }
        $e['times']['ended'] = Get-JournalNowMs
        $e['exit'] = $(if ($null -ne $exit) { [int]$exit } else { $null })
        $e['outcome'] = $outcome
        # the cause of a job that ended with no attempt running (no machine can take it, it waited too long, the queue state cannot be written, an error escaped the loop) is the entry's own
        if ($reason) { $e['reason'] = Limit-JournalText $reason 200 }
        $e['state'] = switch ($outcome) { 'ok' { 'done' } 'stopped' { 'stopped' } default { 'failed' } }
        $e['wait'] = $null
        Save-JournalEntry $e
        Invoke-JournalPrune
    } catch { Write-JournalWarning (Format-JournalError $_) }
}

# The outcome of a group entry from its children, the entries whose `parent` is $groupId: ok when the group's exit is 0, else the outcome of the child
# that ended with that exit code (the one that decided it), else of the first child that did not end ok, else `failed`. Never throws.
function Get-JournalGroupOutcome([string]$groupId, $exit) {
    try {
        if ($null -ne $exit -and [int]$exit -eq 0) { return 'ok' }
        $dir = Get-JournalDir
        $needle = '"parent":"' + $groupId + '"'
        $bad = @()
        if (Test-Path -LiteralPath $dir) {
            foreach ($f in (Get-JournalFiles $dir)) {
                $s = Read-JournalSummary $f
                if (-not $s -or -not $s.Text.Contains($needle) -or $s.State -notin 'done', 'failed', 'stopped') { continue }
                $k = $s.Text | ConvertFrom-Json
                if ($k.parent -eq $groupId -and $k.outcome -and $k.outcome -ne 'ok') { $bad += $k }
            }
        }
        $pick = @($bad | Where-Object { $null -ne $_.exit -and $null -ne $exit -and [int]$_.exit -eq [int]$exit }) | Select-Object -First 1
        if (-not $pick) { $pick = $bad | Select-Object -First 1 }
        if ($pick -and "$($pick.outcome)" -in 'failed', 'limit', 'infra', 'stopped') { return "$($pick.outcome)" }
    } catch { Write-JournalWarning (Format-JournalError $_) }
    'failed'
}

# ---- adoption: `mq remote -Attach <run id>` follows a run its dispatcher can no longer follow ----
function ConvertTo-JournalDict($o) {
    if ($null -eq $o) { return $null }
    if ($o -is [string] -or $o -is [ValueType]) { return $o }
    if ($o -is [Management.Automation.PSCustomObject]) { $d = [ordered]@{}; foreach ($p in $o.PSObject.Properties) { $d[$p.Name] = ConvertTo-JournalDict $p.Value }; return $d }
    $l = New-Object Collections.ArrayList; foreach ($i in $o) { [void]$l.Add((ConvertTo-JournalDict $i)) }
    , $l
}
# The entry whose LAST attempt names this run id, as a live entry object, once its owner is gone (it becomes ours); a finished entry, one whose owner lives,
# or one that has moved on to another attempt since (this run is an abandoned one) is left alone ($null: the caller journals nothing). No entry at all: a new
# `direct` entry marked adopted, with a running attempt on $machine.
#
# The check of the owner and the write that takes the entry run under one lock (`resume.lock` in the journal folder, FileShare.None, the OS frees it when its holder dies), so two
# attachers of one run cannot both find the owner gone and both take it: the second one finds the first's pid alive and gets $null. A lock that is not got in 5 s gives $null as well
# (the run is followed with no entry): never two owners, never a wait without end.
function Resume-JournalEntry([string]$runId, [string]$machine, [int]$lockWaitMs = 5000) {
    $lock = $null
    try {
        $dir = Get-JournalDir
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while (-not $lock) {
            try { $lock = New-Object IO.FileStream (Join-Path $dir 'resume.lock'), 'OpenOrCreate', 'ReadWrite', 'None' }
            catch { if ($sw.ElapsedMilliseconds -ge $lockWaitMs) { return $null }; Start-Sleep -Milliseconds 50 }      # (a lock that cannot be had for whatever reason: the same bounded wait)
        }
        return (Resume-JournalEntryLocked $runId $machine)
    } catch { Write-JournalWarning (Format-JournalError $_); return $null }
    finally { if ($lock) { $lock.Dispose() } }
}
function Resume-JournalEntryLocked([string]$runId, [string]$machine) {
    try {
        $dir = Get-JournalDir
        $needle = '"runId":"' + $runId + '"'
        if (Test-Path -LiteralPath $dir) {
            foreach ($f in (Get-JournalFiles $dir)) {
                $s = Read-JournalSummary $f
                if (-not $s -or -not $s.Text.Contains($needle)) { continue }
                if ($s.State -notin 'queued', 'waiting', 'running') { return $null }
                $j = $s.Text | ConvertFrom-Json
                $att = @($j.attempts)
                if ($att.Count -eq 0 -or "$($att[-1].runId)" -ne $runId) { return $null }
                if (Test-JournalOwnerAlive $j.owner 30000) { return $null }
                $e = ConvertTo-JournalDict $j
                $e['owner'] = [ordered]@{ pid = $PID; pidStart = (Get-ProcessStartMs $PID) }
                Save-JournalEntry $e
                return $e
            }
        }
        $e = New-JournalEntry @{ Kind = 'run'; Label = "attached run $runId"; Command = @("mq remote -Attach $runId"); Adopted = $true; Worktree = '' }
        if ($e) { $e['placement'] = [ordered]@{ kind = 'direct'; machine = $machine; preferred = $machine; reason = "-Attach $runId"; skipped = @() }; Add-JournalAttempt $e $machine $runId (Get-RemoteLocalLogPath $machine $runId) @($runId) }
        return $e
    } catch { Write-JournalWarning (Format-JournalError $_); return $null }
}

# ---- the cap and the sweep ----
# A journal file that is not a whole JSON object (empty, cut off, not JSON) is no entry and never will be (a writer swaps a whole file in): it is set aside as `<name>.bad`
# with one WARNING line, so the folder does not keep it for ever and the reader does not skip it in silence. A schema it does not know is not bad. A file that cannot be read
# (a writer holds it) or moved is left alone; the warning is printed once per file and process. Returns $true when the file was bad.
$script:JournalBadSeen = @{}
function Set-AsideBadJournalFile([string]$path) {
    try {
        $t = ''
        try { $t = [IO.File]::ReadAllText($path).Trim() } catch { return $false }
        $why = ''
        if (-not $t) { $why = 'empty' }
        elseif (-not $t.StartsWith('{') -or -not $t.EndsWith('}')) { $why = 'cut off (not a whole JSON object)' }
        else { try { [void]($t | ConvertFrom-Json) } catch { $why = 'not valid JSON' } }
        if (-not $why) { return $false }
        $moved = $false
        try { if (Test-Path -LiteralPath "$path.bad") { [IO.File]::Delete("$path.bad") }; [IO.File]::Move($path, "$path.bad"); $moved = $true } catch { }
        if ($moved -or -not $script:JournalBadSeen.ContainsKey($path)) {
            $script:JournalBadSeen[$path] = $true
            Write-StateWarning "journal entry $([IO.Path]::GetFileName($path)) is corrupt: $why$(if ($moved) { '; set aside as ' + [IO.Path]::GetFileName($path) + '.bad' } else { '; skipped' })"
        }
        $true
    } catch { $false }
}
# The state and the end time of an entry file without parsing it (a prune reads 100 files; ConvertFrom-Json is slow). Our writers print compact JSON.
function Read-JournalSummary([string]$path) {
    try {
        $t = [IO.File]::ReadAllText($path)
        if ($t -notmatch '"schema"\s*:\s*"job-journal/1"' -or -not $t.TrimEnd().EndsWith('}')) { return $null }      # (not an entry: another schema, or cut off)
        $st = if ($t -match '"state"\s*:\s*"(\w+)"') { $Matches[1] } else { '' }
        $end = if ($t -match '"times"\s*:\s*\{[^}]*"ended"\s*:\s*(\d+)') { [long]$Matches[1] } elseif ($t -match '"updated"\s*:\s*(\d+)') { [long]$Matches[1] } else { [long]0 }
        [pscustomobject]@{ Path = $path; State = $st; End = $end; Text = $t }
    } catch { $null }
}
# Is the temp file of a writer there and last written before $old (a dead writer's: a live one's is seconds old). A file that is already gone is NOT stale:
# GetLastWriteTime of a missing file is the year 1601, so "older than $old" alone would be true for a temp file its writer has just swapped in, and the
# pruner would then delete the NEXT temp file of that writer (same name `<entry>.json.<pid>.tmp`) written between this test and the delete: that writer's
# File.Replace then fails with "Unable to find the specified file" on every retry (seen in job-journal.test's 4 concurrent writers, about 1 run in 3).
function Test-JournalStaleTemp([string]$path, [DateTime]$old) { $fi = New-Object IO.FileInfo $path; $fi.Exists -and $fi.LastWriteTime -lt $old }
# Keeps the newest $keep finished entries (by `ended`); a live entry is never deleted. Also removes the temp files of dead writers.
# A file that is not an entry (no schema `job-journal/1`, or not a whole JSON object) and was last written more than a day ago is deleted too: it would count
# against the cap for ever. Bounded to $script:JournalBudgetMs, and a no-op once a save has failed (the journal is off).
function Invoke-JournalPrune([int]$keep = 100) {
    try {
        if ($script:JournalOff) { return }
        $dir = Get-JournalDir
        if (-not (Test-Path -LiteralPath $dir)) { return }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $old = (Get-Date).AddMinutes(-10)
        $oldDay = (Get-Date).AddDays(-1)
        foreach ($tmp in (Get-JournalFiles $dir '*.tmp')) { try { if (Test-JournalStaleTemp $tmp $old) { [IO.File]::Delete($tmp) } } catch { } }
        # the files set aside as corrupt (Set-AsideBadJournalFile) are kept a week for a look, then go
        foreach ($bad in (Get-JournalFiles $dir '*.bad')) { try { if (Test-JournalStaleTemp $bad (Get-Date).AddDays(-7)) { [IO.File]::Delete($bad) } } catch { } }
        $files = @(Get-JournalFiles $dir)
        if ($files.Count -le $keep) { return }
        $fin = @()
        foreach ($f in $files) {
            if ($clock.ElapsedMilliseconds -gt $script:JournalBudgetMs) { return }
            $s = Read-JournalSummary $f
            if ($s -and $s.State -in 'done', 'failed', 'stopped') { $fin += $s }
            elseif (-not $s) {
                try {
                    if ([IO.File]::GetLastWriteTime($f) -lt $oldDay) {
                        $t = [IO.File]::ReadAllText($f).Trim()      # a file that cannot be read (held) throws: kept
                        if ($t -notmatch '"schema"\s*:\s*"job-journal/1"' -or -not $t.StartsWith('{') -or -not $t.EndsWith('}')) { [IO.File]::Delete($f) }
                    }
                } catch { }
            }
        }
        foreach ($d in @($fin | Sort-Object @{ Expression = { $_.End }; Descending = $true }, @{ Expression = { $_.Path }; Descending = $true } | Select-Object -Skip $keep)) {
            try { [IO.File]::Delete($d.Path) } catch { }      # not Remove-Item: two pruners deleting one file make it throw "An object at the specified path does not exist"
        }
    } catch { Write-JournalWarning (Format-JournalError $_) }
}
# Is the process of an `owner` / `origin` object ($pid, $pidStart ms) alive: its pid lives and its start is the recorded one (a reused pid is a stranger).
# $slackMs: how far the recorded start may be from the real one. hidden-run.js (node) works its start out from process.uptime(), which is the start of node, not
# of the process: the sweep and the adoption accept 30 s (a stranger that took the pid has a start that is far from it, minutes or days), the monitor 5 s.
function Test-JournalOwnerAlive($owner, [int]$slackMs = 5000) {
    if (-not $owner -or -not $owner.pid) { return $false }
    $t = Get-ProcessStart ([int]$owner.pid)
    if ($t -eq 0) { return $false }
    if ($t -lt 0 -or -not $owner.pidStart -or [long]$owner.pidStart -le 0) { return $true }
    [Math]::Abs([long](($t - $script:JournalEpochTicks) / 10000) - [long]$owner.pidStart) -lt $slackMs
}
# An entry that is still live, whose owner is gone and that has not been written for $ageSeconds (default 10 minutes, env MQ_JOURNAL_SWEEP_SECONDS)
# is finished as `stopped`, reason "dispatcher gone". A remote attempt's `ended` is the entry's last `updated`. Returns the number of entries swept.
# Bounded to $script:JournalBudgetMs; a no-op once a save has failed; a write that fails ends the sweep (one write try of a few ms, like a save). The entry is read
# again just before the write: one that was written or adopted since (another owner, a newer `updated`) is left alone.
function Invoke-JournalSweep([int]$ageSeconds = -1) {
    $swept = 0
    try {
        if ($script:JournalOff) { return 0 }
        if ($ageSeconds -lt 0) { $ageSeconds = if ($env:MQ_JOURNAL_SWEEP_SECONDS -match '^\d+$') { [int]$env:MQ_JOURNAL_SWEEP_SECONDS } else { 600 } }
        $dir = Get-JournalDir
        if (-not (Test-Path -LiteralPath $dir)) { return 0 }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $nowMs = Get-JournalNowMs
        foreach ($f in @(Get-JournalFiles $dir)) {
            if ($clock.ElapsedMilliseconds -gt $script:JournalBudgetMs) { break }
            $s = Read-JournalSummary $f
            if (-not $s) { [void](Set-AsideBadJournalFile $f); continue }
            if ($s.State -notin 'queued', 'waiting', 'running') { continue }
            $j = $null; try { $j = $s.Text | ConvertFrom-Json } catch { continue }
            # (an entry whose `updated`, `owner.pid` or `pidStart` is no number must not end the sweep of every entry after it: it is skipped, with the warning)
            try {
                if (-not $j.updated -or ($nowMs - [long]$j.updated) -lt ($ageSeconds * 1000)) { continue }
                if (Test-JournalOwnerAlive $j.owner 30000) { continue }
                # again, now: the owner may have changed (an adoption) or the entry been written since the first read
                $s2 = Read-JournalSummary $f
                if (-not $s2 -or $s2.State -notin 'queued', 'waiting', 'running') { continue }
                $j2 = $null; try { $j2 = $s2.Text | ConvertFrom-Json } catch { continue }
                if ([long]$j2.updated -ne [long]$j.updated -or [int]$j2.owner.pid -ne [int]$j.owner.pid -or [long]$j2.owner.pidStart -ne [long]$j.owner.pidStart) { continue }
                $j = $j2
                $upd = [long]$j.updated
                $att = @($j.attempts)
                if ($att.Count -gt 0 -and $att[-1].outcome -eq 'running') {
                    $att[-1].outcome = 'stopped'; $att[-1].ended = $upd
                    if ($att[-1].PSObject.Properties['reason']) { $att[-1].reason = 'dispatcher gone' } else { $att[-1] | Add-Member -NotePropertyName reason -NotePropertyValue 'dispatcher gone' }
                }
                $j.state = 'stopped'; $j.outcome = 'stopped'; $j.wait = $null; $j.times.ended = $upd; $j.updated = $nowMs
                try { Write-AtomicText $f (ConvertTo-Json $j -Depth 8 -Compress) $script:JournalSaveTries } catch { Write-JournalWarning (Format-JournalError $_); break }
                $swept++
            } catch { Write-JournalWarning "journal sweep: $(Split-Path -Leaf $f) skipped: $(Format-JournalError $_)" }
        }
    } catch { Write-JournalWarning (Format-JournalError $_) }
    $swept
}
