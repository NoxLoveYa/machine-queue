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
function New-Lock { Set-Content "$wt\.git\index.lock" 'left'; $script:logged.Clear() }
function Set-Processes([string[]]$lines) { $script:fakeGits = @($lines | ForEach-Object { [pscustomobject]@{ ProcessId = 4242; CommandLine = $_ } }) }
function Get-CimBounded([string]$class, [string]$filter = '') { , @($script:fakeGits) }      # (the runner's bounded process-list query, answered by the test)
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
)
foreach ($c in $cases) {
    New-Lock; Set-Processes $c.P
    Remove-StaleIndexLock $wt
    Assert-Equal ([IO.File]::Exists("$wt\.git\index.lock")) $c.Keep $c.N
}
New-Lock; Set-Processes @("$git commit -a"); Remove-StaleIndexLock $wt
Assert-True (($script:logged -join ' ') -match 'stays: git pid 4242: it has no -C') 'a kept lock is logged with the pid and the reason'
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
    & taskkill.exe /PID $g.Id /T /F 2>&1 | Out-Null
    [void]$g.WaitForExit(15000)
}
# the git is gone and left its lock (killed): now it is stale and goes
[IO.File]::WriteAllText("$real\.git\index.lock", 'left by a killed git')
$script:logged.Clear()
function Get-CimBounded([string]$class, [string]$filter = '') { , @() }
Remove-StaleIndexLock $real
Remove-Item Function:\Get-CimBounded
Assert-True (-not [IO.File]::Exists("$real\.git\index.lock")) 'case A, after the git was killed: the lock it left goes'

Complete-Tests
