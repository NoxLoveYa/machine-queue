# Test of the Windows runner's `index.lock` rule (remote/runner.ps1, Remove-StaleIndexLock): a lock a killed git left behind goes, a lock a LIVE git may hold stays.
# The runner's own git calls always pass `-C <absolute path>`; a live git.exe that names the folder, has no -C (its working folder is unknown), has a relative -C or has a command line
# that cannot be read keeps the lock. Case A is the audit's repro: `git commit -a` waiting in its editor, started in the folder with no -C, holds the lock and names nothing.
#   powershell -NoProfile -File test\runner-index-lock.test.ps1
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
$scratch = New-TestRoot

# the two functions of the runner, taken from its text (the runner is one script that cannot be dot-sourced)
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'remote\runner.ps1'), [ref]$null, [ref]$null)
foreach ($n in 'Test-GitMayHoldLock', 'Remove-StaleIndexLock', 'Get-CimBounded') {
    $fn = $ast.Find({ param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $n }, $true)
    if ($fn) { . ([scriptblock]::Create($fn.Extent.Text)) } elseif ($n -eq 'Remove-StaleIndexLock') { throw "remote\runner.ps1 has no $n" }
    if ($n -eq 'Get-CimBounded' -and $fn) { $realCimBounded = $fn.Extent.Text }
}
$script:cimHung = $false
$script:logged = New-Object Collections.ArrayList
function Log([string]$m) { [void]$script:logged.Add($m) }

# ---- the rule, against a process list the test controls ----
$wt = Join-Path $scratch 'wt'
New-Item -ItemType Directory -Force "$wt\.git" | Out-Null
# (written an hour back: a git that "started after it" below started in the past, as a real one)
function New-Lock { Set-Content "$wt\.git\index.lock" 'left'; [IO.File]::SetLastWriteTimeUtc("$wt\.git\index.lock", [DateTime]::UtcNow.AddHours(-1)); $script:logged.Clear() }
# $age: seconds from the lock's write to the git's start (negative: it started before); $null: a start time that cannot be read
function Set-Processes([string[]]$lines, $age = -60) {
    $born = if ($null -ne $age) { [IO.File]::GetLastWriteTime("$wt\.git\index.lock").AddSeconds($age) }
    $script:fakeGits = @($lines | ForEach-Object { [pscustomobject]@{ ProcessId = 4242; CommandLine = $_; CreationDate = $born } })
}
function Get-CimBounded([string]$class, [string]$filter = '') { , @($script:fakeGits); if ($script:rewrite) { [IO.File]::SetLastWriteTimeUtc("$wt\.git\index.lock", [DateTime]::UtcNow.AddSeconds(30)) } }      # (the runner's bounded process-list query, answered by the test)
$script:rewrite = $false
$git = '"C:\Program Files\Git\cmd\git.exe"'
$cases = @(
    @{ N = 'no git runs: the lock goes'; P = @(); Keep = $false }
    @{ N = 'a git with -C of another absolute folder: the lock goes'; P = @("$git -C `"C:\other\repo`" status"); Keep = $false }
    @{ N = 'a git with -C naming this folder: the lock stays'; P = @("$git -C $wt status"); Keep = $true }
    @{ N = 'a git in the per-run folder <folder>@1 (the folder''s name only starts with this one''s): the lock goes'; P = @("$git -C $wt@1 status"); Keep = $false }
    @{ N = 'a git in a folder below the per-run folder <folder>@1: the lock goes'; P = @("$git -C `"$wt@1\sub`" status"); Keep = $false }
    @{ N = 'a git in a folder below this one: the lock stays'; P = @("$git -C `"$wt\sub`" status"); Keep = $true }
    @{ N = 'a git with this folder in quotes (and one more -C): the lock stays'; P = @("$git -C `"$wt`" -C `"C:\other`" status"); Keep = $true }
    @{ N = 'a git with no -C at all (case A: its working folder may be this one): the lock stays'; P = @("$git commit -a"); Keep = $true }
    @{ N = 'a git with a relative -C: the lock stays'; P = @("$git -C ..\wt status"); Keep = $true }
    @{ N = 'a git whose command line cannot be read: the lock stays'; P = @(''); Keep = $true }
    @{ N = 'one harmless git and one with no -C: the lock stays'; P = @("$git -C `"C:\other\repo`" status", "$git log"); Keep = $true }
    @{ N = 'the fsmonitor daemon (no -C): the lock goes'; P = @("$git fsmonitor--daemon run --detach --ipc-threads=8"); Keep = $false }
    @{ N = 'the fsmonitor daemon after global options: the lock goes'; P = @("$git -c core.x=y --git-dir=`"C:\a b\.git`" fsmonitor--daemon run"); Keep = $false }
    @{ N = 'the credential cache daemon: the lock goes'; P = @("$git credential-cache--daemon C:\s\sock"); Keep = $false }
    @{ N = 'a git whose argument only names a daemon: the lock stays'; P = @("$git commit -m fsmonitor--daemon"); Keep = $true }
)
foreach ($c in $cases) {
    New-Lock; Set-Processes $c.P
    Remove-StaleIndexLock $wt
    Assert-Equal ([IO.File]::Exists("$wt\.git\index.lock")) $c.Keep $c.N
}
New-Lock; Set-Processes @("$git commit -a"); Remove-StaleIndexLock $wt
Assert-True (($script:logged -join ' ') -match 'stays: git pid 4242: it has no -C') 'a kept lock is logged with the pid and the reason'
# the start time: a git that started after the lock was written cannot hold it, whatever its command line says
$times = @(
    @{ N = 'a git with no -C that started after the lock was written: the lock goes'; C = "$git commit -a"; Age = 10; Keep = $false }
    @{ N = 'a git that names this folder and started after the lock was written: the lock goes'; C = "$git -C $wt status"; Age = 10; Keep = $false }
    @{ N = 'a git with no command line that started after the lock was written: the lock goes'; C = ''; Age = 10; Keep = $false }
    @{ N = 'a git with no -C that started before the lock was written: the lock stays'; C = "$git commit -a"; Age = -10; Keep = $true }
    @{ N = 'a git that started within the clock margin after the write: the lock stays'; C = "$git commit -a"; Age = 1; Keep = $true }
    @{ N = 'a git whose start time cannot be read: the lock stays'; C = "$git commit -a"; Age = $null; Keep = $true }
)
foreach ($c in $times) {
    New-Lock; Set-Processes @($c.C) $c.Age
    Remove-StaleIndexLock $wt
    Assert-Equal ([IO.File]::Exists("$wt\.git\index.lock")) $c.Keep $c.N
}
# a clock that was set back: a lock or a start dated in the future keeps the lock
New-Lock; [IO.File]::SetLastWriteTimeUtc("$wt\.git\index.lock", [DateTime]::UtcNow.AddHours(1)); Set-Processes @(); Remove-StaleIndexLock $wt
Assert-True ([IO.File]::Exists("$wt\.git\index.lock") -and ($script:logged -join ' ') -match 'dated in the future') 'a lock dated in the future stays'
New-Lock; Set-Processes @("$git -C `"C:\other\repo`" status") 7200; Remove-StaleIndexLock $wt
Assert-True ([IO.File]::Exists("$wt\.git\index.lock") -and ($script:logged -join ' ') -match 'dated in the future') 'a git that started in the future: the lock stays'
New-Lock; Set-Processes @(); $script:rewrite = $true; Remove-StaleIndexLock $wt; $script:rewrite = $false
Assert-True ([IO.File]::Exists("$wt\.git\index.lock") -and ($script:logged -join ' ') -match 'stays: it changed') 'a lock written again while the processes were listed stays'
# the repeated hour at the end of summer time (only in a time zone that has one): such a start time does not count
$hour = (Get-Date).Date.AddDays(-366)
for ($i = 0; $i -lt 8808 -and -not [TimeZoneInfo]::Local.IsAmbiguousTime($hour); $i++) { $hour = $hour.AddHours(1) }
if ([TimeZoneInfo]::Local.IsAmbiguousTime($hour)) {
    New-Lock; [IO.File]::SetLastWriteTime("$wt\.git\index.lock", $hour.AddDays(-1))
    $script:fakeGits = @([pscustomobject]@{ ProcessId = 4242; CommandLine = "$git commit -a"; CreationDate = $hour })
    Remove-StaleIndexLock $wt
    Assert-True ([IO.File]::Exists("$wt\.git\index.lock")) 'a git that started in the repeated hour: its start time does not count, the lock stays'
}
Remove-Item Function:\Get-CimBounded
if ($realCimBounded) { . ([scriptblock]::Create($realCimBounded)) }
# the rule on its own: `wt\k` is not named by a git working in `wt\k@1` (L1 of the audit of M-B)
Assert-True (-not (Test-GitMayHoldLock 'C:\r\wt\k' '"C:\Program Files\Git\cmd\git.exe" -C C:\r\wt\k@1 status')) 'Test-GitMayHoldLock: wt\k is not matched by -C C:\r\wt\k@1'
Assert-True ([bool](Test-GitMayHoldLock 'C:\r\wt\k' 'git -C C:\r\wt\k status') -and [bool](Test-GitMayHoldLock 'C:\r\wt\k' 'git -C C:\r\wt\k') -and [bool](Test-GitMayHoldLock 'C:\r\wt\k' 'git -C "C:\r\WT\K\lib" status')) 'Test-GitMayHoldLock: wt\k is matched by -C C:\r\wt\k (followed by a space, the end, a quote or a backslash; any case)'

# ---- case A for real: a live `git commit -a` in its editor, started in the folder with no -C ----
$real = Join-Path $scratch 'real'
New-Item -ItemType Directory -Force $real | Out-Null
& git init -q $real; & git -C $real config user.email ($('t' + [char]64 + 'test.invalid')); & git -C $real config user.name t
Set-Content "$real\f.txt" 'x'; & git -C $real add f.txt; & git -C $real commit -qm init; Set-Content "$real\f.txt" 'y'
$psi = New-Object Diagnostics.ProcessStartInfo 'git.exe', 'commit -a'
$psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.WorkingDirectory = $real
$psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
$psi.EnvironmentVariables['GIT_EDITOR'] = 'sleep 60 #'
$g = [Diagnostics.Process]::Start($psi); [void]$g.StandardOutput.ReadToEndAsync(); [void]$g.StandardError.ReadToEndAsync()
try {
    $lock = "$real\.git\index.lock"
    $w = [Diagnostics.Stopwatch]::StartNew()
    while (-not [IO.File]::Exists($lock) -and $w.Elapsed.TotalSeconds -lt 30 -and -not $g.HasExited) { [Threading.Thread]::Sleep(50) }
    Assert-True ([IO.File]::Exists($lock) -and -not $g.HasExited) 'case A: the live git holds index.lock (it waits in its editor)'
    $script:logged.Clear()
    Remove-StaleIndexLock $real
    Assert-True ([IO.File]::Exists($lock)) "case A: Remove-StaleIndexLock keeps the lock of a live git that has no -C ($(($script:logged -join ' ')))"
} finally {
    # the editor's `sleep` is a child of git: the whole tree ends, by the pid this test started
    & { $ErrorActionPreference = 'Continue'; & taskkill.exe /PID $g.Id /T /F *> $null }      # (a child that is already ending is a line on stderr: it must not throw under Stop)
    [void]$g.WaitForExit(15000)
}
# the git is gone and left its lock (killed): now it is stale and goes
[IO.File]::WriteAllText("$real\.git\index.lock", 'left by a killed git')
$script:logged.Clear()
function Get-CimBounded([string]$class, [string]$filter = '') { , @() }
Remove-StaleIndexLock $real
Remove-Item Function:\Get-CimBounded
Assert-True (-not [IO.File]::Exists("$real\.git\index.lock")) 'case A, after the git was killed: the lock it left goes'

# ---- the start time as the real query gives it: a live git with no -C that started after the lock was written does not keep it ----
[IO.File]::WriteAllText("$real\.git\index.lock", 'left by a killed git')
[IO.File]::SetLastWriteTimeUtc("$real\.git\index.lock", [DateTime]::UtcNow.AddHours(-1))
$psi = New-Object Diagnostics.ProcessStartInfo 'git.exe', 'cat-file --batch'      # (waits on its stdin: it lives until that is closed)
$psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.WorkingDirectory = $real
$psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true
$late = [Diagnostics.Process]::Start($psi)
try {
    # the real query, cut to this git: others of the machine are not this test's
    $realQuery = [scriptblock]::Create((($realCimBounded -replace '^function Get-CimBounded', 'function Get-CimReal')))
    . $realQuery
    $script:seen = @()
    function Get-CimBounded([string]$class, [string]$filter = '') { $script:seen = @((Get-CimReal $class $filter) | Where-Object { $_.ProcessId -eq $late.Id }); , $script:seen }
    Remove-StaleIndexLock $real
    Assert-True ($script:seen.Count -eq 1 -and $script:seen[0].CreationDate -is [datetime]) 'the runner''s process query gives the git''s start time'
    Assert-True (-not $late.HasExited -and -not [IO.File]::Exists("$real\.git\index.lock")) "a live git with no -C that started after the lock's write does not keep it ($(($script:logged -join ' ')))"
} finally {
    $late.StandardInput.Close()
    if (-not $late.WaitForExit(15000)) { & taskkill.exe /PID $late.Id /T /F | Out-Null }
    Remove-Item Function:\Get-CimBounded -ErrorAction SilentlyContinue
}

Complete-Tests
