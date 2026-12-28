# agent.ps1 -- the part of `mq remote` that runs ON a Windows build machine (PowerShell 5.1). It is not run from a file:
# lib/remote-lib.ps1 sends a prelude (`$Action = '...'; $Root = '...'; ...`) plus this text over SSH stdin to a bootstrap that
# Invoke-Expressions it. Actions: prepare, start, poll, stop, probe, prune. Every answer is one `RC...` line (probe: key=value lines).
# The prelude's variables (docs/transport/calls.md; the macOS agent takes the same keys as upper-case names):
#   $Action, $Root                  always. $Root is the worker's folder.
#   $MQ_PREFIX                      the project's `Prefix` (default mq): the scheduled task `<prefix>-run-<id>`, the marker `.<prefix>-owner`, the `<prefix>-cleanup:` lines.
#   $PathAppend                     `;`-separated folders appended to PATH (the machine's `PathAppend`); `%VAR%` and a leading `~/` are expanded per entry.
#   $Channel                        the toolchain to report: `rustc +$Channel -Vv` gives the probe's `rustc=` line; empty = no line, nothing compared.
#   $ProbeMsvc                      non-empty = the probe also reports `msvc=`.
#   $HeavyMatch, $HeavyIgnore       the machine's `Heavy` keys: regular expressions (case-insensitive) on a process's command line.
#   $HeavyStateGlob, $HeavyName     a process that matches $HeavyMatch and not $HeavyIgnore is a heavy job; the probe says `heavy=<$HeavyName, default yes>`.
#   $RunId, $Offset, $Why, $RunnerB64, $JobB64, ...: the action's own arguments. $Test*: test hooks, never set in production.
# No native call here redirects stderr (2>&1, 2>$null): under 'Stop' PowerShell 5.1 then throws at the first stderr line, past the kill or cleanup that follows.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
# The time this call has run: a Stopwatch (monotonic), not the wall clock minus the process's start time (a step of the machine's clock would lengthen or shorten every bound of this call).
# The bootstrap's own Stopwatch ($rcT, started before it read this script from stdin, same scope through Invoke-Expression) when there is one: the caller's clock runs while the script is on its way too.
$script:CallClock = if ($rcT -is [Diagnostics.Stopwatch]) { $rcT } else { [Diagnostics.Stopwatch]::StartNew() }
if (-not $MQ_PREFIX) { $MQ_PREFIX = 'mq' }
# the prefix becomes part of file and task names: only these characters
if ($MQ_PREFIX -cnotmatch '^[A-Za-z0-9_-]+$') { [Console]::Out.WriteLine('RC-FAIL bad prefix'); exit 3 }
foreach ($pa in @("$PathAppend" -split ';')) {
    if (-not $pa) { continue }
    if ($pa -match '^~[\\/]') { $pa = $env:USERPROFILE + $pa.Substring(1) }
    $env:PATH += ';' + [Environment]::ExpandEnvironmentVariables($pa)
}
function Out-Line([string]$s) { [Console]::Out.WriteLine($s) }
# A small file another process writes or replaces (the runner's `usage`, `state`, `heartbeat`): opened with every share mode its writer needs (ReadWrite and Delete), so a read
# in flight never makes the writer's rename or rewrite fail (the runner's final `usage` Replace was refused by a poll that had the file open).
function Read-Small([string]$p) {
    try {
        $f = New-Object IO.FileStream($p, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try {
            # test hook (TestUsageHold = a path prefix): hold the usage file open, say so (`<prefix>.held`) and read only when `<prefix>.release` exists (60 s at most)
            if ($TestUsageHold -and $p.EndsWith('\usage')) {
                [IO.File]::WriteAllText("$TestUsageHold.held", 'held')
                for ($i = 0; $i -lt 600 -and -not [IO.File]::Exists("$TestUsageHold.release"); $i++) { Start-Sleep -Milliseconds 100 }
            }
            (New-Object IO.StreamReader($f)).ReadToEnd().Trim()
        } finally { $f.Dispose() }
    } catch { '' }
}

# A run id becomes a folder name: only the generated shape is accepted.
if ($Action -in 'start', 'poll', 'stop' -and $RunId -cnotmatch '^\d{8}-\d{6}-([0-9a-f]{4}|[0-9a-f]{8})\z') { Out-Line 'RC-FAIL bad run id'; exit 3 }

# A process is named by `<pid> <start>` (start = FILETIME ticks, UTC): a pid alone is reused by Windows. The start comes from the process
# object (no local-time conversion of our own), else from CIM (exact only to a microsecond: two starts are the same process when they
# differ by under 50 ticks). 0 = no such process, -1 = cannot be read.
function Get-StartTicks([int]$id) {
    $p = Get-Process -Id $id -ErrorAction SilentlyContinue
    if (-not $p) { return [long]0 }
    if ($TestCimUnreadable) { return [long]-1 }     # test hook: the process list cannot be read
    try { return [long]$p.StartTime.ToFileTimeUtc() } catch { }
    try { $c = Get-CimInstance Win32_Process -Filter "ProcessId=$id" -OperationTimeoutSec 20 -ErrorAction Stop; if ($c) { return [long]$c.CreationDate.ToUniversalTime().ToFileTimeUtc() } else { return [long]0 } } catch { return [long]-1 }
}
function Test-SameStart([long]$a, [long]$b) { [Math]::Abs($a - $b) -le 50 }
# The age in seconds of something stamped $fileUtc (a file, a process's creation), at $nowUtc: UTC against UTC, so the daylight-saving step never moves it (local time minus local
# time is an hour wrong across it). A stamp from the future is age 0. A duration inside this process is a Stopwatch. (The same text is in lib/job-queue.ps1 and runner.ps1.)
function Get-AgeSeconds([datetime]$nowUtc, [datetime]$fileUtc) { [Math]::Max(0.0, ($nowUtc.ToUniversalTime() - $fileUtc.ToUniversalTime()).TotalSeconds) }
function Get-PidInfo([string]$text) {
    $p = @("$text".Trim() -split '\s+')
    $id = 0; $st = [long]0
    try { $id = [int]$p[0] } catch { }
    if ($p.Count -gt 1) { try { $st = [long]$p[1] } catch { } }
    [pscustomobject]@{ Id = $id; Start = $st }
}
# A lock owner: the pid lives and (when a start is recorded and readable) has that start.
function Test-Alive([string]$text) {
    $i = Get-PidInfo $text
    if (-not $i.Id -or -not (Get-Process -Id $i.Id -ErrorAction SilentlyContinue)) { return $false }
    if (-not $i.Start) { return $true }
    $now = Get-StartTicks $i.Id
    $now -le 0 -or (Test-SameStart $now $i.Start)
}
# The runner of a run: same pid AND start, and its command line names the run folder. 'live' = it is the runner; 'gone' = the pid is dead,
# or belongs to a stranger (another start), or no start was recorded (not proven); 'unknown' = the pid lives and its start or command line
# cannot be read: nothing may be killed, closed or freed then.
function Get-RunnerState([string]$text, [string]$rd) {
    $i = Get-PidInfo $text
    if (-not $i.Id -or -not (Get-Process -Id $i.Id -ErrorAction SilentlyContinue)) { return 'gone' }
    if ($i.Start -le 0) { return 'gone' }
    # test hook: from the N-th reading on (while the pid lives) the process list cannot be read
    if ($TestStateUnknownFrom) { $script:StateReads++; if ($script:StateReads -ge [int]$TestStateUnknownFrom) { return 'unknown' } }
    $now = Get-StartTicks $i.Id
    if ($now -lt 0) { return 'unknown' }
    if ($now -eq 0 -or -not (Test-SameStart $now $i.Start)) { return 'gone' }
    $c = $null
    try { $c = Get-CimInstance Win32_Process -Filter "ProcessId=$($i.Id)" -OperationTimeoutSec 20 -ErrorAction Stop } catch { return 'unknown' }
    if (-not $c) { return 'gone' }
    if ("$($c.CommandLine)".IndexOf($rd, [StringComparison]::OrdinalIgnoreCase) -ge 0) { 'live' } else { 'gone' }
}
# After a kill: the pid is over when no process holds it, or the one that does started at another time (a stranger's). The process list and the start time only: no CIM call (it can
# stall 20 s). A start that cannot be read is not a proof.
function Test-RunnerGone([string]$text) {
    $i = Get-PidInfo $text
    if (-not $i.Id) { return $true }
    $p = Get-Process -Id $i.Id -ErrorAction SilentlyContinue
    if (-not $p) { return $true }
    if ($i.Start -le 0) { return $true }
    try { if ($p.HasExited) { return $true } } catch { }
    try { return -not (Test-SameStart ([long]$p.StartTime.ToFileTimeUtc()) $i.Start) } catch { return $false }
}
# A run file the runner reads or writes too (`polled`, `stop`): its reader may hold it for an instant and the share mode refuses this writer, so the write is tried again for up to 2 s.
# A run file a reader must never see empty (`stop`): -Atomic writes a per-process temp and renames it over the file (the retry covers the rename too).
# -NoReplace (with -Atomic): a file that stands stays (a plain `stop` never replaces a `hand` one; the move throws when the target exists, and that is the answer).
function Write-RunFile([string]$path, [string]$text, [switch]$Atomic, [switch]$NoReplace) {
    for ($i = 0; ; $i++) {
        try {
            if ($Atomic) {
                $tmp = "$path.$PID.tmp"; [IO.File]::WriteAllText($tmp, $text)
                if ($NoReplace) {
                    try { [IO.File]::Move($tmp, $path) } catch [IO.IOException] { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } else { throw } }
                } else { Move-Item -Force -LiteralPath $tmp -Destination $path }
            } else { [IO.File]::WriteAllText($path, $text) }
            return
        } catch [IO.IOException] { if ($i -ge 20) { throw }; Start-Sleep -Milliseconds 100 }
    }
}
# One line appended to a run's `log`, which the runner and an agent `poll` hold open too: a failed append loses the line, never the call (a bare Add-Content throws "being used by another process").
function Add-RunLog([string]$path, [string]$line) {
    # AppendData only: the OS puts every write at the end of the file whatever another writer (the runner's own log stream) has written meanwhile
    try { $f = New-Object IO.FileStream($path, 'Append', [Security.AccessControl.FileSystemRights]::AppendData, 'ReadWrite', 4096, 'None'); try { $b = (New-Object Text.UTF8Encoding $false).GetBytes("$line`n"); $f.Write($b, 0, $b.Length) } finally { $f.Dispose() } } catch { }
}
# `exit` appears whole (rename) and only once; `infra` (why the infrastructure, not the command, ended the run) comes first. Two closers of one dead run may meet here: each renames
# its own temp WITHOUT replacing (Move-Item -Force silently replaced a standing `exit`, 0 became 3), and the one that fails after the other's `exit` stands returns quietly.
function Write-Exit([string]$rd, [int]$code, [string]$infra) {
    if (Test-Path "$rd\exit") { return }
    $tmp = "$rd\exit.$PID.tmp"
    try {
        if ($infra) { Write-RunFile "$rd\infra" $infra }
        [IO.File]::WriteAllText($tmp, "$code")
        if ($TestExitFirst) { [IO.File]::WriteAllText("$rd\exit", "$TestExitFirst") }      # test hook: another closer's `exit` appears between the check above and the rename
        [IO.File]::Move($tmp, "$rd\exit")
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        if (Test-Path "$rd\exit") { return }
        throw
    }
}
# Closes a run whose runner cannot write its own `exit` (killed by pid, gone, found dead by prepare). One order, the runner's own: a stop by hand (the `stop` file says `hand`)
# is 130; else the result the runner already classified (`result` = `<code>\n<infra>`; a file that does not parse is ignored); else a standing `hung`/`limit` is 124 with that
# file's text; else 3, infrastructure, with $plainInfra. $handInfra = the reason a hand stop gives. (`result` before `limit`: the watchdog may write one after a natural exit.)
function Close-Run([string]$rd, [string]$handInfra, [string]$plainInfra) {
    # (`$hand` is the `stop` action's own: two hand stops of one run replace `stop` over each other, and the file is absent for an instant, which reads as a plain stop)
    if ($hand -or (Read-Small "$rd\stop") -eq 'hand') { Write-Exit $rd 130 $handInfra; return }
    $res = @((Read-Small "$rd\result") -split "\r?\n", 2); $n = 0
    if ($res[0] -and [int]::TryParse($res[0].Trim(), [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$n)) {
        Write-Exit $rd $n $(if ($res.Count -gt 1) { $res[1].Trim() } else { '' }); return
    }
    foreach ($f in 'hung', 'limit') { if (Test-Path "$rd\$f") { Write-Exit $rd 124 (Read-Small "$rd\$f"); return } }
    Write-Exit $rd 3 $plainInfra
}
# Locks a dead or killed runner left (its `held` file): removed only while they still carry that runner's whole name, `<pid> <start>` as the run's `pid` file ($pidText) holds it (a
# lock a stranger took over with the same pid but another start is the stranger's; the starts are the same process when they differ by under 50 ticks). A `pid` file with no start names the pid alone.
function Remove-RunLocks([string]$rd, [string]$pidText) {
    $own = Get-PidInfo $pidText
    if (-not $own.Id) { return }
    foreach ($d in @(try { [IO.File]::ReadAllLines("$rd\held") } catch { @() })) {
        if (-not $d -or -not (Test-Path $d)) { continue }
        $l = Get-PidInfo (Read-Small "$d\pid")
        if ($l.Id -eq $own.Id -and ($own.Start -le 0 -or ($l.Start -gt 0 -and (Test-SameStart $l.Start $own.Start)))) { Remove-Item -Recurse -Force $d -ErrorAction SilentlyContinue }
    }
}
# Bytes under a folder, never following a junction or symlink (Get-ChildItem -Recurse in PowerShell 5.1 may), and the free bytes of the volume a folder is on. Compiled once, on first use.
function Add-MqSize {
    if (-not ('MqSize' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
public static class MqSize {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool GetDiskFreeSpaceEx(string dir, out ulong avail, out ulong total, out ulong free);
    // the bytes free for this user on the volume $dir is on (a mounted folder reads its own volume, a UNC share its own); -1 = unreadable
    public static long Free(string dir) {
        ulong a, t, f;
        if (!dir.EndsWith(@"\")) dir += @"\";
        return GetDiskFreeSpaceEx(dir, out a, out t, out f) ? (long)a : -1;
    }
    public static long Walk(string root) {
        long total = 0;
        Stack<string> stack = new Stack<string>(); stack.Push(root);
        while (stack.Count > 0) {
            string d = stack.Pop();
            try {
                foreach (FileSystemInfo fi in new DirectoryInfo(d).EnumerateFileSystemInfos()) {
                    if ((fi.Attributes & FileAttributes.ReparsePoint) != 0) continue;
                    if ((fi.Attributes & FileAttributes.Directory) != 0) stack.Push(fi.FullName);
                    else total += ((FileInfo)fi).Length;
                }
            } catch (Exception) { }
        }
        return total;
    }
}
'@
    }
}
function Get-TreeBytes([string]$path) {
    try { Add-MqSize; return [MqSize]::Walk($path) } catch { }
    # no compile (a full or missing %TEMP%; Constrained Language Mode is not supported at all, the bootstrap refuses it): the same walk with cmdlets, slower, still never into a junction or symlink; a folder that cannot be listed counts 0
    $total = [long]0; $stack = New-Object Collections.Stack; $stack.Push($path)
    while ($stack.Count) {
        foreach ($i in @(Get-ChildItem -LiteralPath $stack.Pop() -Force -ErrorAction SilentlyContinue)) {
            if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($i.PSIsContainer) { $stack.Push($i.FullName) } else { $total += $i.Length }
        }
    }
    $total
}
# Free bytes on the volume of $path (GetDiskFreeSpaceEx: right for a mounted folder and a UNC path too); $null when it cannot be read.
# Add-Type compiles into %TEMP% (a full or missing volume refuses it): then the drive's own counter, which needs no compile. It reads the HOST drive of a drive-letter root: for a
# root inside a mounted folder (a volume mounted below C:\) it says the free space of that letter's volume, not of the mounted one (GetDiskFreeSpaceEx above is right).
function Get-FreeBytes([string]$path) {
    try { Add-MqSize; $n = [MqSize]::Free($path); if ($n -ge 0) { return $n } } catch { }
    if ($path -match '^[A-Za-z]:') { $d = Get-PSDrive -Name $path.Substring(0, 1) -ErrorAction SilentlyContinue; if ($d -and $null -ne $d.Free) { return [long]$d.Free } }
}
# A lock is a folder made atomically with its owner `<pid> <start>` inside (the same as the runner's). Taken over when its owner is gone.
$me = "$PID $(Get-StartTicks $PID)"
function Lock-Dir([string]$dir) {
    for ($try = 0; $try -lt 3; $try++) {
        try { New-Item -ItemType Directory -Path $dir -ErrorAction Stop | Out-Null; [IO.File]::WriteAllText("$dir\pid", $me); return $true } catch { }
        $text = Read-Small "$dir\pid"
        if (-not $text) {
            $made = (Get-Item $dir -ErrorAction SilentlyContinue)
            # (a negative age, the clock stepped back, is old: a grace that grew with the step would hold the folder for ever)
            if ($made) { $age = ([DateTime]::UtcNow - $made.CreationTimeUtc).TotalSeconds; if ($age -ge 0 -and $age -lt 10) { return $false } }
        } elseif (Test-Alive $text) { return $false }
        $tomb = "$dir.stale.$PID." + [Guid]::NewGuid().ToString('N').Substring(0, 6)
        try { [IO.Directory]::Move($dir, $tomb) } catch { return $false }
        if ((Read-Small "$tomb\pid") -ne $text) { try { [IO.Directory]::Move($tomb, $dir) } catch { }; return $false }
        Remove-Item -Recurse -Force $tomb -ErrorAction SilentlyContinue
    }
    $false
}
# The first 8 bytes (16 hex) of the SHA-1 of $text: the key of a worktree (of a submodule's path), as the controller and the runner compute it.
function Get-SubKey([string]$text) { (([Security.Cryptography.SHA1]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($text)) | Select-Object -First 8 | ForEach-Object { '{0:x2}' -f $_ }) -join '') }
# One git call with $text on its stdin (bytes, LF lines: a PowerShell pipe to a native program ends its lines with CR LF, and git would read the CR as part of a name), ended with what
# it started (a hook) after $ms milliseconds. Returns its exit code, -1 when it was ended.
function Invoke-GitBounded([string[]]$a, [string]$text, [int]$ms) {
    $psi = New-Object Diagnostics.ProcessStartInfo (Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source, (($a | ForEach-Object { if ($_ -match '[\s"]') { '"' + $_.Replace('"', '\"') + '"' } else { $_ } }) -join ' ')
    $psi.UseShellExecute = $false; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.CreateNoWindow = $true
    # a UTF-8 console code page would put a BOM in front of what git reads: the encoding is changed only when it has a preamble, and put back after the start (as Start-ProcessPlainStdin does)
    $u = New-Object Text.UTF8Encoding      # (no argument: no BOM)
    try { $c = [Console]::InputEncoding; if ($c.GetPreamble()) { [Console]::InputEncoding = $u; $ie = $c } } catch { }
    try { $p = [Diagnostics.Process]::Start($psi) } finally { if ($ie) { [Console]::InputEncoding = $ie } }
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    if ($text) { $bytes = $u.GetBytes($text); $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length) }
    $p.StandardInput.Close()
    if ($p.WaitForExit($ms)) { return $p.ExitCode }
    & taskkill.exe /T /F /PID $p.Id | Out-Null      # the git and what it started (a hook)
    try { $p.Kill() } catch { }
    -1
}
# The time the ref deletions of this call may take in all (`prepare` closing several dead runs, behind a hook that never ends, would wait 50 s for each): $script:RefClock / $script:RefBudgetMs
# are set by the action that wants a bound (`prepare`, ~30 s; what is left over, the prune deletes later). $ms = the time a git call would be given: the lesser of it and what is left.
$script:RefClock = $null; $script:RefBudgetMs = 0; $script:RefHung = $false
# The ms of this call that are left before its CALLER gives up on it, less 10 s: $MqCallSec (remote/watchdog.ps1: the caller's own timeout, not the watchdog's, which fires 20 s later) less the time
# since this agent started (a Stopwatch, $script:CallClock), less 10 s (the caller's clock starts before the ssh handshake, up to the 8 s ConnectTimeout; agent.sh: time_left does the same). -1 = no caller timeout known (no bound).
# A `stop`'s waits and ref deletions must not be what runs the call past its caller's timeout (the answer would be lost, the stop reported as failed though the run closed).
function Get-CallLeftMs {
    if (-not $MqCallSec) { return -1 }
    $up = 0.0; if ($script:CallClock) { $up = $script:CallClock.Elapsed.TotalSeconds }
    [int][Math]::Max(0, ([int]$MqCallSec - 10 - $up) * 1000)
}
function Get-RefMs([int]$want) { if (-not $script:RefClock) { return $want }; [int][Math]::Max(0, [Math]::Min($want, $script:RefBudgetMs - $script:RefClock.ElapsedMilliseconds)) }
# Deletes the refs $names from repo.git with `git update-ref --stdin`, one `delete <ref>` line per name, and returns how many are gone. A failure never fails the caller.
# One `update-ref --stdin` is all or nothing: one ref that cannot be locked keeps every other one. So (1) a `.lock` file older than an hour under the ref folders of the names (and
# refs\mq-base) goes first (no live git holds a ref lock that long: the one a killed `update-ref` left would stop every later prune), (2) when the batch (30 s) fails each name is
# deleted alone (20 s each; the first one that is ended stops the rest), (3) the count is what a new listing no longer shows.
function Remove-Refs([string[]]$names) {
    $names = @($names)
    try {
        if (-not $names.Count) { return 0 }
        $gd = "$Root\repo.git"; $cut = [DateTime]::UtcNow.AddHours(-1)
        if ($script:RefHung) { return 0 }      # a deletion of this call was ended already (a hook that never ends): the next ones would wait as long again, and the prune deletes later
        # (`packed-refs.lock` is in the repository's top folder: every delete of a packed ref needs it, and a killed `update-ref` leaves it)
        try { if ([IO.File]::Exists("$gd\packed-refs.lock") -and [IO.File]::GetLastWriteTimeUtc("$gd\packed-refs.lock") -lt $cut) { [IO.File]::Delete("$gd\packed-refs.lock") } } catch { }
        $under = @(@($names | ForEach-Object { $_ -replace '^(refs/(?:heads/)?[^/]+)/.*$', '$1' }) + 'refs/mq-base' | Select-Object -Unique)
        foreach ($sub in $under) {
            foreach ($f in @(Get-ChildItem "$gd\$($sub -replace '/', '\')" -Recurse -Force -File -Filter '*.lock' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTimeUtc -lt $cut })) {
                try { [IO.File]::Delete($f.FullName) } catch { }
            }
        }
        $ms = Get-RefMs 30000
        if ($ms -le 0) { return 0 }
        if ((Invoke-GitBounded @('--git-dir', $gd, 'update-ref', '--stdin') ((($names | ForEach-Object { "delete $_" }) -join "`n") + "`n") $ms) -ne 0) {
            foreach ($n in $names) {
                $ms = Get-RefMs 20000
                if ($ms -le 0) { break }
                if ((Invoke-GitBounded @('--git-dir', $gd, 'update-ref', '-d', $n) '' $ms) -eq -1) { $script:RefHung = $true; break }
            }
        }
        $left = @(& git --git-dir $gd for-each-ref '--format=%(refname)' $under)
        return @($names | Where-Object { $left -notcontains $_ }).Count
    } catch { 0 }
}
# The refs a run pushed to repo.git (wip-run/<run id>, wipsub-run/<run id>/<key>) when its runner was ended without its own cleanup (killed by pid: a `finally` does not run, or gone).
function Remove-RunRefsOf([string]$id) {
    try {
        if (-not (Test-Path "$Root\repo.git\HEAD")) { return }
        [void](Remove-Refs @(& git --git-dir "$Root\repo.git" for-each-ref '--format=%(refname)' "refs/heads/wip-run/$id" "refs/heads/wipsub-run/$id" | Where-Object { $_ }))
    } catch { }
}
# The refs a run pushed to repo.git (wip-run/<run id>, wipsub-run/<run id>/<key>) are deleted by its runner once it has checked out. The ones that stay are those of a run that died or
# never started, and the single refs of the older layout (wip/<worktree key>, wipsub/<worktree key>/<key>: one per worktree, overwritten by every run). A ref goes when its commit
# (made by the controller just before the push) is older than $maxAgeHours: a run waits at most 10 minutes (worktree) + its slot limit (600 s, capped at 12 h) + 10 minutes (per-run folder) between the push and its fetch, so a younger one may still be wanted.
# Returns how many there are (deleted when $apply). A failure never fails the prune.
function Remove-OldRunRefs([bool]$apply, [int]$maxAgeHours = 24) {
    $gd = "$Root\repo.git"; $old = @()
    try {
        if (-not (Test-Path "$gd\HEAD")) { return 0 }
        $cut = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $maxAgeHours * 3600
        foreach ($l in @(& git --git-dir $gd for-each-ref '--format=%(refname) %(committerdate:unix)' refs/heads/wip-run refs/heads/wipsub-run refs/heads/wip refs/heads/wipsub)) {
            if ("$l" -notmatch '^(refs/heads/\S+) (\d+)$' -or [long]$Matches[2] -gt $cut) { continue }
            $old += $Matches[1]
        }
        if ($apply) { return (Remove-Refs $old) }
    } catch { }
    $old.Count
}
# The negotiation refs (refs/mq-base/<key of the worktree>[-<key of a submodule>], docs/transport/sync.md) of worktrees that have no folder left under wt\ (a per-run folder
# `<key>@<n>` counts for `<key>`). Called after the folders were pruned: a worktree the prune just removed loses its base at once. Returns how many there are (deleted when $apply).
# $keepNames = the folder names that are leased or locked (a leased run whose folder is not made yet keeps its base: the run reads it at its first sync).
function Remove-OrphanBaseRefs([bool]$apply, [string[]]$keepNames = @()) {
    $gd = "$Root\repo.git"; $orphans = @()
    try {
        if (-not (Test-Path "$gd\HEAD")) { return 0 }
        $have = @{}
        foreach ($n in @($keepNames | Where-Object { $_ })) { $have[(Get-SubKey $n)] = 1; $have[(Get-SubKey ($n -replace '@\d+$', ''))] = 1 }
        foreach ($d in Get-ChildItem "$Root\wt" -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '.trash-*' }) { $have[(Get-SubKey $d.Name)] = 1; $have[(Get-SubKey ($d.Name -replace '@\d+$', ''))] = 1 }
        foreach ($l in @(& git --git-dir $gd for-each-ref '--format=%(refname)' refs/mq-base)) {
            if ("$l" -notmatch '^refs/mq-base/([0-9a-f]{16})') { continue }
            if (-not $have.ContainsKey($Matches[1])) { $orphans += "$l" }
        }
        if ($apply) { return (Remove-Refs $orphans) }
    } catch { }
    $orphans.Count
}
# The temporary files a gc (or a push, a repack) that was ended (the prune's bound, a full disk, a kill) leaves in repo.git: objects\pack\tmp_pack_*, tmp_idx_*, .tmp-*-pack* and objects\tmp_obj_*. Git removes
# them only after 2 weeks, and a pack of tens of MB stays on a disk that was full. Only the ones older than an hour: a push in flight writes its own. A failure never fails the prune.
function Remove-StaleGcTemp {
    $gd = "$Root\repo.git"; $cut = [DateTime]::UtcNow.AddHours(-1)
    # (and the lock files a gc that was killed left: a stale gc.pid.lock or commit-graph lock makes every later `gc --auto` fail with 128)
    foreach ($spec in @(@('objects\pack', 'tmp_pack_*'), @('objects\pack', 'tmp_idx_*'), @('objects\pack', '.tmp-*-pack*'), @('objects', 'tmp_obj_*'), @('.', 'gc.pid.lock'), @('objects\info', 'commit-graph.lock'), @('objects\info\commit-graphs', '*.lock'), @('objects\pack', 'multi-pack-index.lock'))) {
        try {
            foreach ($f in @(Get-ChildItem "$gd\$($spec[0])" -Force -File -Filter $spec[1] -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTimeUtc -lt $cut })) {
                try { [IO.File]::Delete($f.FullName) } catch { }
            }
        } catch { }
    }
}
# Deletes the worktree folder $name under the worktree's lock: 'deleted', 'locked' (a run holds the lock), 'failed' (not renamed: something
# inside is open, or this process cannot name itself). The folder is renamed to wt\.trash-* first and the trash deleted after the lock is
# released, so a run that starts later finds a clean place, and a half-failed delete never leaves a marker-less folder behind.
function Remove-Worktree([string]$name) {
    if ((Get-PidInfo $me).Start -le 0) { return 'failed' }
    $lock = "$Root\lock\$name"
    if (-not (Lock-Dir $lock)) { return 'locked' }
    $trash = "$Root\wt\.trash-" + [Guid]::NewGuid().ToString('N')
    $moved = $false
    try { [IO.Directory]::Move("$Root\wt\$name", $trash); $moved = $true } catch { }
    if ((Read-Small "$lock\pid") -eq $me) { Remove-Item -Recurse -Force $lock -ErrorAction SilentlyContinue }
    if (-not $moved) { return 'failed' }
    & cmd.exe /c rd /s /q "`"$trash`"" | Out-Null
    'deleted'
}

# Leftovers of older agent calls (measured 2026-12-13: a call whose client died waits for stdin or for its child forever, and sshd keeps the
# session until it ends; 600+ of them). Ours only: a powershell.exe whose command line is EXACTLY one of our bootstraps ($BootShort: the
# current one and the unbounded one of before; $BootLong: the long-call one; each as base64, `|` apart) and that is older than its limit
# ($StaleShortSec / $StaleLongSec), with its descendants and the shell that started it (`powershell -c "<the same call>"`, or cmd.exe). The age is
# wall-clock (CreationDate): a step of this machine's clock forward by more than the limit could make a live call look stale (the bounded call
# cannot outlive its limit otherwise; remote-lib.ps1 refuses a timeout that does).
# Never this call or an ancestor of it, never a runner (started through Win32_Process.Create or a scheduled task: not a descendant), never
# sshd. At most 100 calls per run (a run never lasts long on a machine with thousands of them). One `<prefix>-cleanup:` line per call stopped, also
# appended to $Root\agent-cleanup.log. A failure here never fails the action.
function Stop-StaleAgentCalls {
    try {
        $limit = @{}
        if ($TestStaleShortSec) { $StaleShortSec = [int]$TestStaleShortSec }     # test hooks
        if ($TestStaleLongSec) { $StaleLongSec = [int]$TestStaleLongSec }
        foreach ($b in @("$BootShort" -split '\|' | Where-Object { $_ })) { $limit[$b] = [int]$StaleShortSec }
        foreach ($b in @("$BootLong" -split '\|' | Where-Object { $_ })) { $limit[$b] = [int]$StaleLongSec }
        if ($limit.Count -eq 0) { return }
        $all = @(Get-CimInstance Win32_Process -OperationTimeoutSec 20 -ErrorAction Stop)
        $byId = @{}; foreach ($p in $all) { $byId[[int]$p.ProcessId] = $p }
        $safe = @{}
        for ($x = [int]$PID; $x -and $byId.ContainsKey($x) -and -not $safe.ContainsKey($x); $x = [int]$byId[$x].ParentProcessId) { $safe[$x] = $true }
        $nowUtc = [DateTime]::UtcNow; $calls = 0
        foreach ($p in $all) {
            if ($calls -ge 100) { break }
            if ($p.Name -ne 'powershell.exe' -or $safe.ContainsKey([int]$p.ProcessId)) { continue }
            $mt = [regex]::Match("$($p.CommandLine)", '^"?(?:[^"]*\\)?powershell(?:\.exe)?"? -NoProfile -NonInteractive -OutputFormat Text -EncodedCommand (\S+)\s*$')
            if (-not $mt.Success -or -not $limit.ContainsKey($mt.Groups[1].Value)) { continue }
            $age = Get-AgeSeconds $nowUtc $p.CreationDate
            if ($age -le $limit[$mt.Groups[1].Value]) { continue }
            # the call, its descendants (newer than their parent: a reused pid never counts), then the shell that started it
            $set = New-Object Collections.ArrayList; [void]$set.Add($p); $i = 0
            while ($i -lt $set.Count) { $par = $set[$i]; $i++; foreach ($c in $all) { if ($c.ParentProcessId -eq $par.ProcessId -and $c.ProcessId -ne $par.ProcessId -and $c.CreationDate -ge $par.CreationDate -and -not $safe.ContainsKey([int]$c.ProcessId) -and -not $set.Contains($c)) { [void]$set.Add($c) } } }
            $sh = $byId[[int]$p.ParentProcessId]
            if ($sh -and $sh.Name -in 'powershell.exe', 'cmd.exe' -and -not $safe.ContainsKey([int]$sh.ProcessId) -and $sh.CreationDate -le $p.CreationDate -and "$($sh.CommandLine)".Contains($mt.Groups[1].Value)) { [void]$set.Add($sh) }
            $n = 0
            for ($j = $set.Count - 1; $j -ge 0; $j--) {
                $q = $set[$j]; $gp = Get-Process -Id ([int]$q.ProcessId) -ErrorAction SilentlyContinue
                if ($gp -and [Math]::Abs(($gp.StartTime - $q.CreationDate).TotalSeconds) -lt 2) { Stop-Process -Id ([int]$q.ProcessId) -Force -ErrorAction SilentlyContinue; $n++ }
            }
            $calls++
            $line = "$MQ_PREFIX-cleanup: stopped leftover agent call pid $($p.ProcessId) (age $([int]($age / 60)) min, $n processes)"
            Out-Line $line
            try { Add-Content -Path "$Root\agent-cleanup.log" -Value "$((Get-Date).ToString('s')) $line" } catch { }
        }
    } catch { }
}

switch ($Action) {
    'prepare' {
        Stop-StaleAgentCalls
        $script:RefClock = [Diagnostics.Stopwatch]::StartNew(); $script:RefBudgetMs = 30000
        foreach ($d in 'wt', 'run', 'bin', 'slot', 'lock') { New-Item -ItemType Directory -Force "$Root\$d" | Out-Null }
        if (-not (Test-Path "$Root\repo.git\HEAD")) { git init --bare -q "$Root\repo.git" }
        # A push never runs its own `gc --auto` (unbounded, normal priority, inside the controller's push): the prune's gc is the one, bounded and at BelowNormal (idempotent).
        # (set only when it is not yet: a rewrite of `config` on every prepare is load for nothing)
        try { if ("$(git --git-dir "$Root\repo.git" config --get receive.autogc)".Trim() -ne 'false') { git --git-dir "$Root\repo.git" config receive.autogc false } } catch { }
        # A run folder with no `exit` whose runner is gone (the machine restarted, the runner was killed) and whose heartbeat is older than twice its poll limit is closed here:
        # exit 3, infrastructure. Otherwise it stays for ever, is counted by every probe and is never pruned. A runner that lives, or that cannot be told apart (`unknown`), is left alone.
        foreach ($dd in @(Get-ChildItem "$Root\run" -Directory -ErrorAction SilentlyContinue)) {
            try {
                $r2 = $dd.FullName
                if (Test-Path "$r2\exit") { continue }
                # A folder no start ever got going (a start refused by a full disk or a missing permission leaves it): no claim, no pid, no job, and not touched for 2 minutes (a
                # start makes its claim within a second of the folder). Nothing can follow it: dropped.
                if (-not (Test-Path "$r2\claim") -and -not (Test-Path "$r2\pid") -and -not (Test-Path "$r2\job.json") -and (Get-AgeSeconds ([DateTime]::UtcNow) $dd.LastWriteTimeUtc) -gt 120) {
                    Remove-Item -LiteralPath $r2 -Recurse -Force -ErrorAction SilentlyContinue; continue
                }
                $pl = 300; try { $jb = Get-Content -Raw -LiteralPath "$r2\job.json" -ErrorAction Stop | ConvertFrom-Json; if ($jb.pollLimit) { $pl = [int]$jb.pollLimit } } catch { }
                $since = if (Test-Path "$r2\heartbeat") { (Get-Item "$r2\heartbeat").LastWriteTimeUtc } else { $dd.LastWriteTimeUtc }
                if ((Get-AgeSeconds ([DateTime]::UtcNow) $since) -le 2 * $pl) { continue }
                $pt2 = Read-Small "$r2\pid"
                if ((Get-RunnerState $pt2 $r2) -ne 'gone') { continue }
                Remove-RunLocks $r2 $pt2
                Add-RunLog "$r2\log" 'remote: the runner is gone (machine restarted or runner killed); the run is closed by the next prepare'
                Close-Run $r2 'stopped by hand: -Stop (the runner is gone)' 'runner gone (machine restarted or runner killed)'
                Remove-RunRefsOf $dd.Name      # after the exit: the run is closed whatever the repository's hooks do; the deletions of this whole prepare share ~30 s (the prune deletes what is left)
            } catch { }
        }
        # Old finished runs go; a run without an exit file may still be running.
        Get-ChildItem "$Root\run" -Directory | Where-Object { Test-Path "$($_.FullName)\exit" } | Sort-Object LastWriteTime -Descending |
            Select-Object -Skip 30 | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
        # tasks of interactive runs whose run folder is gone or finished
        # (also those whose runner is gone without an `exit`, and those that never got a runner: no pid for 10 minutes after the claim)
        try {
            foreach ($tk in @(Get-ScheduledTask -TaskName "$MQ_PREFIX-run-*" -ErrorAction SilentlyContinue)) {
                $rdir = "$Root\run\" + $tk.TaskName.Substring($MQ_PREFIX.Length + 5)
                $drop = (-not (Test-Path $rdir)) -or (Test-Path "$rdir\exit")
                if (-not $drop -and (Test-Path "$rdir\pid")) { $drop = (Get-RunnerState (Read-Small "$rdir\pid") $rdir) -eq 'gone' }
                elseif (-not $drop -and (Test-Path "$rdir\claim")) { $drop = (Get-AgeSeconds ([DateTime]::UtcNow) (Get-Item "$rdir\claim").CreationTimeUtc) -gt 600 }
                if ($drop) { Unregister-ScheduledTask -TaskName $tk.TaskName -Confirm:$false -ErrorAction SilentlyContinue }
            }
        } catch { }
        # `conhost --headless` (interactive runs) exists from Windows 10 2004 (build 19041): say so here, before anything is pushed
        if ($Interactive -and [Environment]::OSVersion.Version.Build -lt 19041) { Out-Line "RC-FAIL interactive runs need Windows build 19041 or newer for conhost --headless (this machine: $([Environment]::OSVersion.Version.Build))"; exit 3 }
        $busy = Read-Small "$Root\busy"
        Out-Line ("RC-OK busy=" + $(if (Test-Path "$Root\busy") { if ($busy) { $busy -replace '\s+', ' ' } else { 'drain' } } else { 'none' }))
    }
    'start' {
        $rd = "$Root\run\$RunId"
        # The runner's pid (the first word of its `pid` file) once it has written the whole line; '' when it did not within $sec seconds, or a stop came.
        function Wait-RunnerPid([int]$sec) {
            $t0 = [Diagnostics.Stopwatch]::StartNew()
            while ($t0.Elapsed.TotalSeconds -lt $sec) {
                $w = Read-Small "$rd\pid"
                if ($w -match '^(\d+)\s+\d+') { return $Matches[1] }
                if ((Test-Path "$rd\stop") -or (Test-Path "$rd\exit")) { return '' }
                Start-Sleep -Milliseconds 300
            }
            ''
        }
        # $true when the job file in this run folder is the job this call carries (the retry of a start whose answer was lost sends the very same text), $false when it is another job's
        # (two controllers drew one run id: this start must never answer the other run's pid, or its follower would take that run's result for its own). Unreadable: $true (as before).
        function Test-JobIsOurs {
            try {
                $a = [IO.File]::ReadAllBytes("$rd\job.json"); $b = [Convert]::FromBase64String($JobB64)
                if ($a.Length -ne $b.Length) { return $false }
                for ($i = 0; $i -lt $a.Length; $i++) { if ($a[$i] -ne $b[$i]) { return $false } }
                $true
            } catch { $true }
        }
        # asked again after a stalled call (`mq remote` tries `start` up to three times with one run id): a runner that has written its pid is the answer
        if ((Test-Path "$rd\job.json") -and (Test-Path "$rd\pid")) {
            if (-not (Test-JobIsOurs)) { Out-Line 'RC-FAIL run id taken by another job'; exit 3 }
            $w = Wait-RunnerPid 5; if ($w) { Out-Line "RC-STARTED $w"; exit 0 }
        }
        # The runner's text. $RunnerB64 = its bytes in base64, or base64 of their gzip (the controller sends a Windows runner so: comments out, gzip), told by the gzip magic.
        # $RunnerSha (the SHA-256 of the text, hex) = the worker keeps it under Root\bin\runner-<sha>.ps1 (written whole by a rename; nothing runs from it: every run has a copy of its own):
        # with it and no $RunnerB64 the cached text is used, and when it is not there (or does not hash to its name) the answer is RC-NEED-RUNNER and nothing was started
        # (the controller asks again with the text). With both, the text must hash to $RunnerSha and goes into the cache. Before the run folder is made: a start that needs the text leaves nothing behind.
        $runnerBytes = $null
        function Get-Sha256Hex([byte[]]$b) { $h = [Security.Cryptography.SHA256]::Create(); try { ([BitConverter]::ToString($h.ComputeHash($b)) -replace '-', '').ToLowerInvariant() } finally { $h.Dispose() } }
        if ($RunnerSha -and "$RunnerSha" -cnotmatch '^[0-9a-f]{64}$') { Out-Line 'RC-FAIL bad runner hash'; exit 3 }
        if ($RunnerB64) {
            $runnerBytes = [Convert]::FromBase64String($RunnerB64)
            if ($runnerBytes.Length -gt 2 -and $runnerBytes[0] -eq 0x1f -and $runnerBytes[1] -eq 0x8b) {
                $gz = New-Object IO.Compression.GZipStream((New-Object IO.MemoryStream(, $runnerBytes)), [IO.Compression.CompressionMode]::Decompress)
                $gzOut = New-Object IO.MemoryStream; $gz.CopyTo($gzOut); $runnerBytes = $gzOut.ToArray()
            }
            if ($RunnerSha) {
                if ((Get-Sha256Hex $runnerBytes) -cne "$RunnerSha") { Out-Line 'RC-FAIL the runner text does not match its hash'; exit 3 }
                $cacheFile = "$Root\bin\runner-$RunnerSha.ps1"
                try {
                    # a file that stands but does not hash to its name (torn, tampered) is replaced: left, it would cost every start a second call
                    $cacheGood = $false
                    if (Test-Path -LiteralPath $cacheFile) {
                        try { $cacheGood = (Get-Sha256Hex ([IO.File]::ReadAllBytes($cacheFile))) -ceq "$RunnerSha" } catch { }
                        if ($cacheGood) { try { [IO.File]::SetLastWriteTimeUtc($cacheFile, [DateTime]::UtcNow) } catch { } }      # in use: the prune below leaves it
                        else { Remove-Item -LiteralPath $cacheFile -Force -ErrorAction SilentlyContinue }
                    }
                    if (-not $cacheGood) {
                        New-Item -ItemType Directory -Force "$Root\bin" | Out-Null
                        $cacheTmp = "$cacheFile.$PID.tmp"
                        try {
                            [IO.File]::WriteAllBytes($cacheTmp, $runnerBytes)
                            if ($TestCacheWriteFail) { throw 'test hook: the write failed after the temp file was made' }
                            try { [IO.File]::Move($cacheTmp, $cacheFile) } catch { }      # another start was first: the same bytes
                        } finally { Remove-Item -LiteralPath $cacheTmp -Force -ErrorAction SilentlyContinue }      # a temp that stands (the write failed, the rename did not happen) goes
                        # older texts (a runner of an earlier version) go after 2 days, a temp of a write that never ended after 1 hour
                        foreach ($old in @(Get-ChildItem -LiteralPath "$Root\bin" -Filter 'runner-*.ps1' -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -ne $cacheFile -and $_.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddDays(-2) })) { Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue }
                        foreach ($old in @(Get-ChildItem -LiteralPath "$Root\bin" -Filter 'runner-*.tmp' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddHours(-1) })) { Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue }
                    }
                } catch { }      # a cache that cannot be written costs the next start one more call, nothing else
            }
        } elseif ($RunnerSha) {
            try { $runnerBytes = [IO.File]::ReadAllBytes("$Root\bin\runner-$RunnerSha.ps1") } catch { }
            if (-not $runnerBytes -or (Get-Sha256Hex $runnerBytes) -cne "$RunnerSha") { Out-Line 'RC-NEED-RUNNER'; exit 0 }
            try { [IO.File]::SetLastWriteTimeUtc("$Root\bin\runner-$RunnerSha.ps1", [DateTime]::UtcNow) } catch { }      # a hit marks the text as in use: the prune (2 days) leaves it
        } else { Out-Line 'RC-FAIL no runner text'; exit 3 }
        New-Item -ItemType Directory -Force $rd | Out-Null
        # A claim an earlier start left and died after (killed, the machine went down before its job file was whole): no job file, no pid, no exit, its owner gone, and the claim older than 30 s
        # (a live start writes the job within a moment of its claim). The owner is the claiming call: the claim file holds its `<pid> <start>`; a claim whose owner still lives (a start slowed
        # down by a stalled disk, say) is never taken over, however old; an empty claim (the call died between creating and writing it, or an older agent made it) goes by age alone.
        # It goes with the half-written temp files, and this start takes the claim.
        if ((Test-Path "$rd\claim") -and -not (Test-Path "$rd\job.json") -and -not (Test-Path "$rd\pid") -and -not (Test-Path "$rd\exit") -and (($claimAge = ([DateTime]::UtcNow - (Get-Item -LiteralPath "$rd\claim").CreationTimeUtc).TotalSeconds) -gt 30 -or $claimAge -lt 0) -and -not (Test-Alive (Read-Small "$rd\claim"))) {
            foreach ($rm in "$rd\job.json.tmp", "$rd\claim") { try { Remove-Item -LiteralPath $rm -Force -ErrorAction SilentlyContinue } catch { } }
        }
        # The claim: only the call that creates this file starts a runner. A second call with the same run id (the first one's answer was lost and
        # it is still waiting for the runner's pid) must not start another one: it waits for the pid and answers with it.
        $claimed = $false
        $claimErr = ''
        try {
            $cf = [IO.File]::Open("$rd\claim", [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
            try {
                # this call is the claim's owner (`<pid> <start>`): another start takes the claim over only when this call is gone (see above). Its start that cannot be read leaves the claim empty
                # (it goes by age alone): the pid alone would read as alive for any process that holds the pid later.
                try { $os = Get-StartTicks $PID; if ($os -gt 0) { $ob = [Text.Encoding]::ASCII.GetBytes("$PID $os"); $cf.Write($ob, 0, $ob.Length) } } catch { }
            } finally { $cf.Dispose() }
            $claimed = $true
        } catch { $claimErr = $_.Exception.Message }
        # A claim that is not there after a failed create was not made by an earlier start: the folder refuses new files (no room, no permission). Nobody is to be waited for;
        # the empty folder this call made goes (a non-recursive delete only removes an empty one), and the start ends with the reason.
        if (-not $claimed -and -not (Test-Path -LiteralPath "$rd\claim")) {
            try { [IO.Directory]::Delete($rd) } catch { }
            Out-Line "RC-FAIL cannot write the run folder $rd`: $(($claimErr -replace '\s+', ' ').Trim())"; exit 3
        }
        if (-not $claimed) {
            # the first start writes the job file within a moment of its claim: waited for up to 10 s, then compared whole
            for ($i = 0; $i -lt 33 -and -not (Test-Path "$rd\job.json") -and -not (Test-Path "$rd\exit"); $i++) { Start-Sleep -Milliseconds 300 }
            if ((Test-Path "$rd\job.json") -and -not (Test-JobIsOurs)) { Out-Line 'RC-FAIL run id taken by another job'; exit 3 }
            $w = Wait-RunnerPid 45
            if ($w) { Out-Line "RC-STARTED $w"; exit 0 }
            Out-Line 'RC-FAIL this run id was claimed by an earlier start that got no runner going (stopped, or no pid within 45 s)'; exit 3
        }
        # One runner copy per run: a shared file rewritten by every start collides (a sharing violation) with another runner's powershell.exe reading it.
        $rp = "$rd\bin\runner.ps1"
        # (a write that fails here, the disk filled after the claim: the claim goes too, so a repeated start may try again, and what is empty goes with it)
        try {
            New-Item -ItemType Directory -Force "$rd\bin" | Out-Null
            [IO.File]::WriteAllBytes($rp, $runnerBytes)
            # the job file appears whole (a temp file, then a rename): a start killed in the middle of the write leaves no torn `job.json` that the retried start would compare with and the runner read
            [IO.File]::WriteAllBytes("$rd\job.json.tmp", [Convert]::FromBase64String($JobB64))
            if ($TestDieBeforeJobRename) { [Diagnostics.Process]::GetCurrentProcess().Kill() }      # test hook: this start is killed before the rename
            Move-Item -LiteralPath "$rd\job.json.tmp" -Destination "$rd\job.json" -Force
        } catch {
            $wm = ($_.Exception.Message -replace '\s+', ' ').Trim()
            foreach ($rm in $rp, "$rd\job.json.tmp", "$rd\job.json", "$rd\claim") { try { Remove-Item -LiteralPath $rm -Force -ErrorAction SilentlyContinue } catch { } }
            foreach ($rm in "$rd\bin", $rd) { try { [IO.Directory]::Delete($rm) } catch { } }
            Out-Line "RC-FAIL cannot write the run folder $rd`: $wm"; exit 3
        }
        # Win32_Process.Create: the new process belongs to the WMI service, not to this SSH session's job object, so closing the
        # session does not kill it (a Start-Process child dies with the session).
        if ($Interactive) {
            # In the logged-on user's session, as a hidden scheduled task (a command that needs an interactive desktop, such as a window test,
            # fails in the SSH session, which has none, and passes here). `conhost --headless` gives the runner no console window; the task
            # runs only while the user is logged on and never shows anything. The poll deletes the task once `exit` is written. Priority 4 =
            # normal (a task's default, 7, is below normal: timing-sensitive tests fail more under it).
            $tn = "$MQ_PREFIX-run-$RunId"
            # `conhost --headless` (no console window at all) is undocumented: it needs the Windows 10 2004 console host (build 19041) or newer.
            $build = [Environment]::OSVersion.Version.Build
            if ($build -lt 19041) { Out-Line "RC-FAIL interactive runs need Windows build 19041 or newer for conhost --headless (this machine: $build); refusing, so that no console window can show"; exit 3 }
            try {
                $act = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument "--headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$rp`" -RunDir `"$rd`"" -WorkingDirectory $Root
                $prin = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
                # IgnoreNew: a second start of the task (a retried call) never makes a second runner; the runner's own runner.lock is the second guard
                $set = New-ScheduledTaskSettingsSet -Hidden -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -Priority 4
                Register-ScheduledTask -TaskName $tn -Action $act -Principal $prin -Settings $set -Force | Out-Null
                [IO.File]::WriteAllText("$rd\task", $tn)
                Start-ScheduledTask -TaskName $tn
            } catch { Out-Line "RC-FAIL cannot start the scheduled task: $($_.Exception.Message)"; exit 3 }
            # the runner writes its own `pid` first thing
            $w = Wait-RunnerPid 40
            if (-not $w) {
                # `stop` first: a runner that starts after this (the task is only late) sees it before it does any work and ends; then the task goes
                try { Write-RunFile "$rd\stop" 'stop' -Atomic -NoReplace } catch { }
                try { Stop-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue } catch { }
                try { Unregister-ScheduledTask -TaskName $tn -Confirm:$false } catch { }
                Out-Line 'RC-FAIL the runner did not start in the logged-on session within 40 s (is the user logged on?)'; exit 3
            }
            Out-Line "RC-STARTED $w"
        } else {
            $si = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0 }
            $cl = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$rp`" -RunDir `"$rd`""
            $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -OperationTimeoutSec 30 -Arguments @{ CommandLine = $cl; CurrentDirectory = $Root; ProcessStartupInformation = $si }
            if ($r.ReturnValue -ne 0) { Out-Line "RC-FAIL create returned $($r.ReturnValue)"; exit 3 }
            Out-Line "RC-STARTED $($r.ProcessId)"
        }
    }
    'poll' {
        if ($TestCallHoldMs) { Start-Sleep -Milliseconds ([int]$TestCallHoldMs) }      # test hook: the answer comes this long after the call began (a fault test finds the call in this time)
        $rd = "$Root\run\$RunId"
        if (-not (Test-Path $rd)) { Out-Line 'RC|missing||0|0||'; exit 0 }
        # Somebody still follows this run: the runner stops a run nobody has polled for 5 minutes.
        try { Write-RunFile "$rd\polled" "$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())" } catch { }
        $hb = "$rd\heartbeat"
        $age = -1
        if (Test-Path $hb) { $age = [int](Get-AgeSeconds ([DateTime]::UtcNow) ([IO.File]::GetLastWriteTimeUtc($hb))) }
        $state = Read-Small "$rd\state"
        $exit = Read-Small "$rd\exit"       # read before the log: the runner writes `exit` after the last log byte
        # only a whole integer is relayed as the exit code: a damaged `exit` file (garbage, cut off) is an infrastructure end, exit 3, with its own reason
        $exitBad = $false; $en = 0
        if ($exit -and -not [int]::TryParse($exit, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$en)) { $exitBad = $true; $exit = '3' }
        # an interactive run's scheduled task is deleted once the run is over (it has nothing left to do after `exit`)
        if ($exit -and (Test-Path "$rd\task")) {
            try { Unregister-ScheduledTask -TaskName (Read-Small "$rd\task") -Confirm:$false -ErrorAction Stop } catch { }
            Remove-Item "$rd\task" -Force -ErrorAction SilentlyContinue
        }
        $infra = if ($exitBad) { 'runner exit file unreadable' } elseif ($exit) { (Read-Small "$rd\infra") -replace '[|\r\n]', ' ' } else { '' }
        $peak = if ($exit) { (Read-Small "$rd\peak") -replace '\D', '' } else { '' }     # the command's peak memory in MB (the runner writes it before `exit`)
        $chunk = ''; $new = [long]$Offset
        $lp = "$rd\log"
        if (Test-Path $lp) {
            $fs = [IO.File]::Open($lp, 'Open', 'Read', 'ReadWrite')
            try {
                if ($fs.Length -gt $new) {
                    $n = [int][Math]::Min($fs.Length - $new, 1048576)
                    [void]$fs.Seek($new, 'Begin')
                    $buf = New-Object byte[] $n
                    $got = $fs.Read($buf, 0, $n)
                    $chunk = [Convert]::ToBase64String($buf, 0, $got); $new += $got
                }
            } finally { $fs.Dispose() }
        }
        # the usage's final tokens (the runner writes the line before `exit`), joined by `,`: what the command's tree really used (docs/transport/limits-and-usage.md, "Usage")
        $usage = ''
        if ($exit) { $u = Read-Small "$rd\usage"; if ($u -match '(^|\s)final=1(\s|$)') { $usage = (($u -replace '[^A-Za-z0-9_.= ]', '') -split '\s+' | Where-Object { $_ }) -join ',' } }
        Out-Line "RC|$state|$exit|$age|$new|$chunk|$infra|$peak|$usage"
    }
    'stop' {
        $rd = "$Root\run\$RunId"
        if (-not (Test-Path $rd)) { Out-Line 'RC-STOPPED no such run'; exit 0 }
        if (Test-Path "$rd\exit") { Out-Line 'RC-STOPPED already finished'; exit 0 }
        $pt = Read-Small "$rd\pid"
        $rid = (Get-PidInfo $pt).Id
        # What this call has left before its caller gives up bounds the wait for the runner and the ref deletions below (no caller timeout known: as before)
        $leftMs = Get-CallLeftMs
        if ($leftMs -ge 0) { $script:RefClock = [Diagnostics.Stopwatch]::StartNew(); $script:RefBudgetMs = $leftMs }
        # `stop` first, whatever the runner turns out to be: a live runner's watchdog reads it (and keeps ending the job while it stands),
        # and nothing below can undo it.
        # `Why` = hand: a person ran `mq remote -Stop`. The run then ends with exit 130, not 3: a stop by hand is not infrastructure, the queue does
        # not retry it. The follower's own limit stop and every internal stop send no Why and stay exit 3.
        $hand = ("$Why" -eq 'hand')
        # whole at once: a runner reading in between must not see `stop` empty (a hand stop read as a plain one). A plain stop never replaces a standing one (a `hand` stays `hand`).
        if ($hand) { Write-RunFile "$rd\stop" 'hand' -Atomic } else { Write-RunFile "$rd\stop" 'stop' -Atomic -NoReplace }
        $st = Get-RunnerState $pt $rd
        if ($st -eq 'unknown') {
            # The pid lives and the process list does not tell whose it is: it may be the runner. Close nothing, kill nothing, free no lock.
            Out-Line "RC-FAIL cannot read the start time of pid $rid (CIM): -Stop proves nothing; the run is left alone, 'stop' is written"; exit 3
        }
        $notLive = ''
        if ($st -eq 'live') {
            # A live runner (same pid and start, its command line names this run): its watchdog ends the command's Job Object
            # within 2 s and the runner writes `exit` 3 itself. Only when it does not answer is it ended by pid.
            $waitMs = Get-RefMs 12000      # (12 s, or what the caller's timeout leaves)
            for ($i = 0; $i * 500 -lt $waitMs -and -not (Test-Path "$rd\exit"); $i++) { Start-Sleep -Milliseconds 500 }
            if (-not (Test-Path "$rd\exit")) {
                if ($TestExitBeforeRecheck) { [IO.File]::WriteAllText("$rd\exit", "$TestExitBeforeRecheck") }      # test hook: the runner writes `exit` after the wait ended, before the second reading
                # ONE more reading, and only a proof lets the run be closed: `unknown` (the process list did not answer under load) may be a runner that lives, and closing then frees its locks
                # for the next run while it still writes into the same folder. `gone` = it ended meanwhile: closed below as a dead runner's run.
                $st2 = Get-RunnerState $pt $rd
                if ($st2 -eq 'unknown') {
                    Out-Line "RC-FAIL cannot read the start time of pid $rid (CIM) after the wait: -Stop proves nothing; the run is left alone, 'stop' is written"; exit 3
                }
                $killed = $false
                if ($st2 -eq 'live') {
                    Stop-Process -Id $rid -Force -ErrorAction SilentlyContinue      # its job objects close with it and take the command's tree, or the sync's git calls, down
                    $killed = $true
                    # the pid must be gone (or another process's) before anything is freed: a runner that survived the kill still owns its locks. The proof is the process list and the
                    # start time only (a CIM call can stall 20 s), and it is bounded by what the caller's timeout leaves (5 s at most)
                    $proofMs = Get-RefMs 5000; $proofClock = [Diagnostics.Stopwatch]::StartNew()
                    $gone = Test-RunnerGone $pt
                    while (-not $gone -and $proofClock.ElapsedMilliseconds -lt $proofMs) { Start-Sleep -Milliseconds 100; $gone = Test-RunnerGone $pt }
                    if (-not $gone) { Out-Line "RC-FAIL the runner (pid $rid) is still there after the kill: the run is left alone, 'stop' is written"; exit 3 }
                    Start-Sleep -Seconds 1      # its job objects close with it
                }
                Remove-RunLocks $rd $pt
                if ($killed) {
                    Add-RunLog "$rd\log" 'remote: the runner did not answer -Stop; ended by pid'
                    Close-Run $rd 'stopped by hand: -Stop (the runner was ended by pid)' 'stopped by -Stop (the runner was ended by pid)'
                } elseif (Test-Path "$rd\exit") {
                    # the runner ended on its own and wrote its `exit` between the wait and the reading: its code stands, nothing is closed and nothing says it died without one
                } else {
                    # it died on its own during the wait: nothing was killed, and the log must not say so
                    Add-RunLog "$rd\log" 'remote: -Stop found no live runner for this run (it died); nothing was killed'
                    Close-Run $rd 'stopped by hand: -Stop (the runner is gone)' 'the runner is gone (died without writing an exit)'
                    $notLive = ' not a live runner'
                }
                Remove-RunRefsOf $RunId      # after the exit: a hook that never ends (up to 50 s) holds up nothing the run's end waits for
            }
            Out-Line "RC-STOPPED $rid$notLive"
        } else {
            # No such runner any more (it died, or its pid now belongs to a stranger): kill nothing, close the run as infrastructure.
            Remove-RunLocks $rd $pt
            Add-RunLog "$rd\log" 'remote: -Stop found no live runner for this run (it died); nothing was killed'
            Close-Run $rd 'stopped by hand: -Stop (the runner is gone)' 'the runner is gone (died without writing an exit)'
            Remove-RunRefsOf $RunId      # after the exit (see above)
            Out-Line "RC-STOPPED $rid not a live runner"
        }
    }
    'prune' {
        # Vars: KeepB64 (base64 of the controller's worktree paths, one per line, normalised), Repo (the repository's first commit), Clone (the
        # controller's common git dir, normalised), Leased (folder names a queue lease holds), BudgetGb, Apply (0/1), Controller
        # (<computer>/<user>; none sent = no name is judged), KeepSec and CtlNow (the controller's clock). As `mq clean` (docs/clean.md): a
        # folder whose marker names another controller is `foreign`; one that names none may be another PC's and goes by age only (`old`: not
        # used for KeepSec), is never `stale` or `lru` and does not count towards the budget. One line per worktree
        # folder: WT|name|MB|last-use unix time|status|deleted. A folder is ours only with a `.<prefix>-owner` marker of this repository AND this
        # clone AND its own folder name (the runner writes all three at checkout; a hand copy keeps another name, a second clone another
        # common dir); anything else is `foreign` and never touched nor counted. stale = ours, its controller worktree is gone; lru = over the
        # disk budget, least recently used first; locked (a live runner holds its lock, or leased, or a run took it meanwhile) is never
        # touched. A delete takes the worktree's lock first, renames the folder to wt\.trash-* (it fails when anything inside is open: the
        # folder is skipped whole) and deletes the trash; every -Apply clears leftover trash. A per-run folder `<name>@<n>` has its own lock (`lock\<name>@<n>`)
        # and is leased with its worktree `<name>`. `REFS|<n>|deleted` counts the refs of dead runs and of the older layout that -Apply deleted (Remove-OldRunRefs), `BASES|<n>|deleted` the negotiation refs of worktrees with no folder left (Remove-OrphanBaseRefs).
        # The prune runs unattended beside jobs (the controller starts it after a job): at BelowNormal priority, and the git it starts (gc) inherits that.
        try { (Get-Process -Id $PID).PriorityClass = [Diagnostics.ProcessPriorityClass]::BelowNormal } catch { }
        if ($TestPrunePriorityFile) { try { [IO.File]::WriteAllText($TestPrunePriorityFile, "$((Get-Process -Id $PID).PriorityClass)") } catch { } }      # test hook
        $keep = @([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($KeepB64)) -split "`n" | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
        if ($keep.Count -eq 0 -or -not $Repo -or -not $Clone) { Out-Line 'RC-FAIL no worktree list, repository id or clone: nothing is ours to judge'; exit 3 }
        $cloneNorm = "$Clone".Trim().ToLowerInvariant()
        $locked = @($Leased -split ',' | Where-Object { $_ })
        foreach ($d in Get-ChildItem "$Root\lock" -Directory -ErrorAction SilentlyContinue) {
            if ($d.Name -notlike '*.stale.*' -and (Test-Alive (Read-Small "$($d.FullName)\pid"))) { $locked += $d.Name }
        }
        $oldRefs = Remove-OldRunRefs ([int]$Apply -eq 1)
        if ([int]$Apply -eq 1) { foreach ($d in Get-ChildItem "$Root\wt" -Directory -Force -Filter '.trash-*' -ErrorAction SilentlyContinue) { & cmd.exe /c rd /s /q "`"$($d.FullName)`"" | Out-Null } }
        # The Git LFS store (remote/lfs.ps1 stamps every object a sync asks for): an object nobody asked for in 14 days goes (a run fetches within a day of
        # its sync, and its folder keeps the file), and so does what a transfer that never finished left a day ago.
        if ([int]$Apply -eq 1) {
            $cut = [DateTime]::UtcNow.AddDays(-14)
            foreach ($f in @(Get-ChildItem "$Root\repo.git\lfs\objects" -Recurse -Force -File -ErrorAction SilentlyContinue)) {
                try { if ([IO.File]::GetLastWriteTimeUtc($f.FullName) -lt $cut) { [IO.File]::Delete($f.FullName) } } catch { }      # (the time is read again here: a sync may have stamped it)
            }
            foreach ($d in @(Get-ChildItem "$Root\repo.git\lfs\incoming" -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddDays(-1) })) {
                Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        $names = $Controller, ("$Controller" -replace '/.*$', '')
        $aged = [long]$KeepSec -gt 0 -and [Math]::Abs([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [long]$CtlNow) -le 86400      # clocks a day apart: nothing goes by age
        $rows = @(foreach ($d in Get-ChildItem "$Root\wt" -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '.trash-*' }) {
            $mb = [long]((Get-TreeBytes $d.FullName) / 1MB)
            $idx = "$($d.FullName)\.git\index"
            $t = if (Test-Path $idx) { (Get-Item $idx).LastWriteTimeUtc } else { $d.LastWriteTimeUtc }
            $mRepo = ''; $mPath = ''; $mClone = ''; $mName = ''; $mBy = ''
            try {
                foreach ($l in [IO.File]::ReadAllLines("$($d.FullName)\.$MQ_PREFIX-owner")) {
                    if ($l -like 'repo=*') { $mRepo = $l.Substring(5).Trim() } elseif ($l -like 'path=*') { $mPath = $l.Substring(5).Trim().ToLowerInvariant() }
                    elseif ($l -like 'clone=*') { $mClone = $l.Substring(6).Trim().ToLowerInvariant() } elseif ($l -like 'name=*') { $mName = $l.Substring(5).Trim() }
                    elseif ($l -like 'controller=*') { $mBy = $l.Substring(11).Trim() }
                }
            } catch { }
            $theirs = $Controller -and $mBy -and $names -notcontains $mBy
            $unnamed = $Controller -and -not $mBy
            $st = if (-not $mRepo -or -not $mPath -or $mRepo -ne $Repo -or $mClone -ne $cloneNorm -or $mName -ne $d.Name -or $theirs) { 'foreign' } elseif ($locked -contains $d.Name -or $locked -contains ($d.Name -replace '@\d+$', '')) { 'locked' }
                  elseif ($unnamed) { if ($aged -and ([DateTime]::UtcNow - $t).TotalSeconds -gt [long]$KeepSec) { 'old' } else { 'keep' } } elseif ($keep -notcontains $mPath) { 'stale' } else { 'keep' }
            [pscustomobject]@{ Name = $d.Name; Mb = $mb; Time = [DateTimeOffset]::new($t).ToUnixTimeSeconds(); Status = $st; Unnamed = $unnamed; Deleted = 0 }
        })
        $total = ($rows | Where-Object { $_.Status -ne 'foreign' -and -not $_.Unnamed } | Measure-Object Mb -Sum).Sum
        if ([int]$BudgetGb -gt 0) {
            foreach ($r in ($rows | Where-Object { $_.Status -eq 'keep' -and -not $_.Unnamed } | Sort-Object Time)) {
                if ($total -le [int]$BudgetGb * 1024) { break }
                $r.Status = 'lru'; $total -= $r.Mb
            }
        }
        # test hook: the scan is done; wait for a file before the first delete (a run may start meanwhile)
        if ($TestPruneWaitFile) {
            [IO.File]::WriteAllText("$TestPruneWaitFile.waiting", 'waiting')
            for ($i = 0; $i -lt 600 -and -not (Test-Path $TestPruneWaitFile); $i++) { Start-Sleep -Milliseconds 100 }
        }
        foreach ($r in $rows) {
            if ([int]$Apply -eq 1 -and $r.Status -in 'stale', 'lru', 'old') {
                $res = Remove-Worktree $r.Name
                if ($res -eq 'deleted') { $r.Deleted = 1 } elseif ($res -eq 'locked') { $r.Status = 'locked' }
            }
            Out-Line "WT|$($r.Name)|$($r.Mb)|$($r.Time)|$($r.Status)|$($r.Deleted)"
        }
        $oldBases = Remove-OrphanBaseRefs ([int]$Apply -eq 1) $locked      # after the folders: a worktree this prune just removed loses its negotiation refs now
        Out-Line "BASES|$oldBases|$(if ([int]$Apply -eq 1) { 'deleted' } else { 'stale' })"
        Out-Line "REFS|$oldRefs|$(if ([int]$Apply -eq 1) { 'deleted' } else { 'stale' })"
        # -Apply: `git gc --auto` in repo.git (the pushes of every run leave loose objects; gc packs them only past git's own threshold). Bounded to 300 s or what the caller's timeout leaves, no
        # detach (a background gc would outlive the call). A failure is a line (`GC|failed|why`), never an error: the folders and refs above are already done.
        # Beside running jobs: the agent's priority is BelowNormal (set at the start of this action; git and its children inherit it) and git packs with 2 threads, not one per core. A gc that was ended
        # leaves temporary packs (Remove-StaleGcTemp: the old ones go first), and a gc rewrites the packs: it is skipped when the disk has less free than the objects' size + a 1 GB margin, or when the free space cannot be read.
        if ([int]$Apply -eq 1 -and (Test-Path "$Root\repo.git\HEAD")) {
            Remove-StaleGcTemp
            $gcMs = 300000; $left = Get-CallLeftMs; if ($left -ge 0 -and $left -lt $gcMs) { $gcMs = $left }
            $free = $null
            if ("$TestGcFreeMb" -eq 'none') { $free = $null }      # test hooks: free space that cannot be read, or a reading
            elseif ("$TestGcFreeMb") { $free = [long]$TestGcFreeMb * 1MB }
            else { $free = Get-FreeBytes $Root }
            $objBytes = 0
            if ($gcMs -gt 0 -and $null -ne $free) {
                $objBytes = Get-TreeBytes "$Root\repo.git\objects"
                if ("$TestGcWalkMs") { Start-Sleep -Milliseconds ([int]$TestGcWalkMs) }      # test hook: a slow walk
                $gcMs = 300000; $left = Get-CallLeftMs; if ($left -ge 0 -and $left -lt $gcMs) { $gcMs = $left }      # after the walk: its time is not the gc's
            }
            if ($gcMs -le 0) { Out-Line 'GC|skipped|no time left in this call' }
            elseif ($null -eq $free) { Out-Line 'GC|skipped|free space unreadable' }      # a gc rewrites the packs: not without knowing the room it has
            elseif ($free -lt $objBytes + 1GB) { Out-Line "GC|skipped|low disk ($([long]($free / 1MB)) MB free, less than the objects' $([long]($objBytes / 1MB)) MB plus a 1024 MB margin)" }
            else {
                $gcWhy = 'ok'
                try {
                    $gc = Invoke-GitBounded @('--git-dir', "$Root\repo.git", '-c', 'gc.autoDetach=false', '-c', 'pack.threads=2', 'gc', '--auto', '--quiet') '' $gcMs
                    if ($gc -eq -1) { $gcWhy = "failed|ended after $([int]($gcMs / 1000)) s" } elseif ($gc -ne 0) { $gcWhy = "failed|exit $gc" }
                } catch { $gcWhy = "failed|$(($_.Exception.Message -replace '[\r\n|]+', ' '))" }
                Out-Line "GC|$gcWhy"
            }
        }
        Out-Line 'RC-OK pruned'
    }
    'probe' {
        Stop-StaleAgentCalls
        Out-Line "host=$env:COMPUTERNAME"
        # The toolchain, only when the project names one ($Channel): `rustc=` is the commit hash of `rustc +<toolchain> -Vv`, empty when it does not
        # resolve here. No toolchain named = no line, and nothing for the controller to compare.
        if ($Channel) {
            $rc = ''; try { $rc = (& rustc "+$Channel" -Vv | Where-Object { $_ -like 'commit-hash:*' }) -replace 'commit-hash:\s*', '' } catch { }
            Out-Line "rustc=$rc"
        }
        # `msvc=`: the Visual C++ build tools are installed; only when the controller asks ($ProbeMsvc).
        if ($ProbeMsvc) {
            $vs = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
            $msvc = ''
            if (Test-Path $vs) { $msvc = (& $vs -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | Select-Object -First 1) }
            Out-Line ("msvc=" + $(if ($msvc) { 'yes' } else { 'no' }))
        }
        # (GetDiskFreeSpaceEx on the Root itself: a mounted folder reads its own volume, a UNC root is no drive letter)
        $fb = Get-FreeBytes $Root
        Out-Line ("free_gb=" + $(if ($null -ne $fb) { [int]($fb / 1GB) } else { '' }))
        # Free physical memory (KB in CIM): a machine can be idle in CPU and still out of memory (a long analysis).
        $os = Get-CimInstance Win32_OperatingSystem -OperationTimeoutSec 20 -ErrorAction SilentlyContinue
        Out-Line ("mem_free_gb=" + $(if ($os) { ([double]$os.FreePhysicalMemory / 1MB).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) } else { '' }))
        # The commit headroom: the commit limit minus the commit charge, the page file included (`FreeVirtualMemory`, KB). What the jobs' committed memory (usage `mem_mb`) is measured against.
        Out-Line ("commit_free_gb=" + $(if ($os) { ([double]$os.FreeVirtualMemory / 1MB).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) } else { '' }))
        $b = Get-CimInstance Win32_Battery -OperationTimeoutSec 20 -ErrorAction SilentlyContinue
        Out-Line ("ac=" + $(if (-not $b) { 'none' } elseif (@($b | Where-Object { $_.BatteryStatus -in 1, 4, 5 }).Count -gt 0) { 'no' } else { 'yes' }))
        $busy = Read-Small "$Root\busy"
        Out-Line ("busy=" + $(if (Test-Path "$Root\busy") { if ($busy) { $busy -replace '\s+', ' ' } else { 'drain' } } else { 'none' }))
        # Our own runs that are alive (a run folder without `exit` whose runner lives): the queue counts them as held slots.
        $runners = 0
        foreach ($rd in Get-ChildItem "$Root\run" -Directory -ErrorAction SilentlyContinue | Where-Object { -not (Test-Path "$($_.FullName)\exit") }) {
            if ((Get-RunnerState (Read-Small "$($rd.FullName)\pid") $rd.FullName) -ne 'gone') {      # unreadable counts as alive
                $runners++
                # what that run's tree uses now (its `usage` file, docs/transport/limits-and-usage.md "Usage"): one `run=` line per live run that has one
                $uk = @{}; foreach ($t in ((Read-Small "$($rd.FullName)\usage") -split '\s+')) { if ($t -match '^([a-z0-9_]+)=(\d+(\.\d+)?)$') { $uk[$Matches[1]] = $Matches[2] } }
                if ($uk.ContainsKey('mem_mb')) { Out-Line ("run=$($rd.Name) " + ((@('mem_mb', 'mem_max60_mb', 'peak_mb', 'cores30', 'run_sec') | Where-Object { $uk.ContainsKey($_) } | ForEach-Object { "$_=$($uk[$_])" }) -join ' ')) }
            }
        }
        Out-Line "runners=$runners"
        # Capacity: the machine's physical memory and logical CPUs. The queue's room uses them when the machine's config has no MemGb / Threads.
        $cs = Get-CimInstance Win32_ComputerSystem -OperationTimeoutSec 20 -ErrorAction SilentlyContinue
        Out-Line ("mem_total_gb=" + $(if ($cs) { ([double]$cs.TotalPhysicalMemory / 1GB).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) } else { '' }))
        Out-Line ("cpus=" + [Environment]::ProcessorCount)
        # The commit limit (`TotalVirtualMemorySize`, KB) and whether it can grow: a system-managed page file grows on demand, so a shortfall of free commit is not for good. `commit_growable=1` when the
        # OS manages the page file (`AutomaticManagedPagefile`, or a page file setting with a maximum of 0) or a setting's maximum is above what is allocated now; `0` for a fixed one; empty when it cannot be read.
        Out-Line ("commit_limit_gb=" + $(if ($os) { ([double]$os.TotalVirtualMemorySize / 1MB).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) } else { '' }))
        $cgrow = ''
        try {
            if ($cs -and $null -ne $cs.AutomaticManagedPagefile) {
                $pfs = @(Get-CimInstance Win32_PageFileSetting -OperationTimeoutSec 20 -ErrorAction Stop)
                $alloc = [double](@(Get-CimInstance Win32_PageFileUsage -OperationTimeoutSec 20 -ErrorAction Stop) | Measure-Object -Property AllocatedBaseSize -Sum).Sum
                $max = [double]($pfs | Measure-Object -Property MaximumSize -Sum).Sum
                $cgrow = if ([bool]$cs.AutomaticManagedPagefile -or @($pfs | Where-Object { [double]$_.MaximumSize -eq 0 }).Count -gt 0 -or $max -gt $alloc) { '1' } else { '0' }
            }
        } catch { $cgrow = '' }
        Out-Line "commit_growable=$cgrow"
        # heavy: a long job the machine's config names (`Heavy.Match`: a regular expression on a process's command line, `Heavy.Ignore`: the processes
        # of it that are not a job, such as a query server) is a busy machine. `heavy=<$HeavyName, default yes>` (any non-empty value means heavy); empty
        # when none matches or the machine names none. A process list that cannot be read is "in doubt": heavy too (a probe that cannot see must not call
        # the machine free). ($HeavyMatch, $HeavyIgnore, $HeavyName: the prelude's copies of the machine's keys; $TestHeavyUnreadable: test hook, the
        # list cannot be read.)
        $heavy = ''
        if ($HeavyMatch) {
            $heavyName = if ($HeavyName) { "$HeavyName" } else { 'yes' }
            $heavy = try {
                if ($TestHeavyUnreadable) { throw 'test hook: the process list cannot be read' }
                $hit = @(Get-CimInstance Win32_Process -Property CommandLine, ProcessId -OperationTimeoutSec 20 -ErrorAction Stop | Where-Object {
                    $cl = "$($_.CommandLine)"; [int]$_.ProcessId -ne $PID -and $cl -match $HeavyMatch -and -not ($HeavyIgnore -and $cl -match $HeavyIgnore) })
                if ($hit.Count) { $heavyName } else { '' }
            } catch { $heavyName }
        }
        Out-Line "heavy=$heavy"
        # What the job really uses, when the machine's config names a state file glob (`Heavy.StateGlob`, absolute or under the build root; several globs
        # may be separated by `;`): of every file that matches and holds the line `status=running`, the largest `heap=` (GB) and `cpu=` (threads), as
        # `heavy_heap=` and `heavy_cpu=`. A line is written only when it has a number above 0: nothing readable means no line, and the queue reserves
        # the machine's `Heavy.MemGb` / `Heavy.Threads`.
        if ($heavy -and $HeavyStateGlob) {
            $hh = 0; $hc = 0
            try {
                $files = @(foreach ($g0 in ("$HeavyStateGlob" -split ';' | Where-Object { $_.Trim() })) {
                    $g = $g0.Trim(); if (-not [IO.Path]::IsPathRooted($g)) { $g = Join-Path $Root $g }
                    Get-ChildItem -Path $g -File -ErrorAction SilentlyContinue
                })
                foreach ($sf in $files) {
                    $ln = @(try { [IO.File]::ReadAllLines($sf.FullName) } catch { @() })
                    if ($ln -notcontains 'status=running') { continue }
                    $h = ($ln | Where-Object { $_ -match '^heap=\d+\s*$' } | Select-Object -Last 1); $c = ($ln | Where-Object { $_ -match '^cpu=\d+\s*$' } | Select-Object -Last 1)
                    if ($h) { $v = [int]($h.Substring(5).Trim()); if ($v -gt $hh) { $hh = $v } }
                    if ($c) { $v = [int]($c.Substring(4).Trim()); if ($v -gt $hc) { $hc = $v } }
                }
            } catch { }
            if ($hh -gt 0) { Out-Line "heavy_heap=$hh" }
            if ($hc -gt 0) { Out-Line "heavy_cpu=$hc" }
        }
        # Two raw samples 2 s apart; locale independent. PercentProcessorTime of _Total counts idle time of one logical CPU.
        $a = Get-CimInstance Win32_PerfRawData_PerfOS_Processor -Filter "Name='_Total'" -OperationTimeoutSec 20 -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
        $c = Get-CimInstance Win32_PerfRawData_PerfOS_Processor -Filter "Name='_Total'" -OperationTimeoutSec 20 -ErrorAction SilentlyContinue
        $dt = if ($a -and $c) { [double]($c.Timestamp_Sys100NS - $a.Timestamp_Sys100NS) } else { 0.0 }
        $cpu = if ($dt -gt 0) { [int][Math]::Round(100 * (1 - ([double]($c.PercentProcessorTime - $a.PercentProcessorTime) / $dt))) } else { -1 }
        Out-Line "cpu_pct=$cpu"
    }
    default { Out-Line "RC-FAIL unknown action $Action"; exit 3 }
}
