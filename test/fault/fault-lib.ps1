# Helpers of the fault-injection suite (test/fault.test.ps1, docs/fault-injection.md). Dot-sourced after test/assert.ps1 and the queue libraries.
#   - Check: a result with an id; an id on the KNOWN-FAIL list of docs/fault-injection.md is reported apart (KNOWN-FAIL), and a listed id that passes is a FAIL
#     (XPASS: the list is stale).
#   - process helpers: every process the suite starts is a Process object kept in $script:Started (its handle keeps the pid ours) and is ended by pid; nothing
#     is ever ended by name.
#   - waits: Wait-Until polls a condition every 100 ms up to a bound; no wait is a fixed sleep.
#   - fake roots: the layout `mq job -Fake <dir>` reads (lib/job-selftest.ps1's header), written with the ranking and the workers a test names.

$script:Started = New-Object Collections.ArrayList
$script:Known = @{}
$script:KnownFailCount = 0
$script:OnlyIds = @()

function Read-KnownFails([string]$docPath) {
    $script:Known = @{}
    foreach ($l in @(Get-Content -LiteralPath $docPath -ErrorAction SilentlyContinue)) {
        if ($l -match '^- KNOWN-FAIL (F\d+[A-Za-z0-9-]*): (.+)$') { $script:Known[$Matches[1]] = $Matches[2].Trim() }
    }
}
# $cond must be exactly $true to pass. $detail is printed only for a failure.
function Check([string]$id, [string]$what, $cond, [string]$detail = '') {
    $ok = ($cond -eq $true)
    if ($script:Known.ContainsKey($id)) {
        if ($ok) { Add-Result $false "$id XPASS: $what" "this check passes now: remove $id from the KNOWN-FAIL list of docs/fault-injection.md" }
        else { $script:KnownFailCount++; Write-Host "KNOWN-FAIL $id - $what ($($script:Known[$id]))$(if ($detail) { " [$detail]" })" }
        return
    }
    Add-Result $ok "$id $what" $detail
}
function CheckTry([string]$id, [string]$what, [scriptblock]$body) {
    $r = $false; $d = ''
    try { $r = (& $body) } catch { $d = "threw: $($_.Exception.Message)" }
    Check $id $what $r $d
}
function Test-Selected([string]$part) { -not $script:OnlyIds.Count -or [bool]($script:OnlyIds | Where-Object { $part -like "$_*" }) }
function Complete-FaultTests([bool]$release) {
    foreach ($r in $script:TestRoots) { Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue }
    Write-Host "KNOWN-FAIL count=$($script:KnownFailCount) (docs/fault-injection.md lists them; a release needs 0)"
    Write-Host "RESULT passed=$($script:Pass) failed=$($script:Fail)"
    $code = 0
    if ($script:Fail) { $code = 1 } elseif ($release -and $script:KnownFailCount) { $code = 5 }
    exit $code
}

# ---- waits and processes ----
function Wait-Until([scriptblock]$cond, [int]$sec = 60) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $sec) { if (& $cond) { return $true }; Start-Sleep -Milliseconds 100 }
    $false
}
function Test-Alive([int]$id) { [bool](Get-Process -Id $id -ErrorAction SilentlyContinue) }
# A process of this suite, started hidden with its output collected. Returns @{ P; Out; Err }.
function Start-Proc([string]$exe, [string]$argLine, [hashtable]$vars = @{}, [string]$cwd = '', [string[]]$unset = @('MQ_JOURNAL_DIR', 'MQ_PROJECT_CONFIG', 'MQ_REMOTE_RUN')) {
    $psi = New-Object Diagnostics.ProcessStartInfo $exe, $argLine
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    if ($cwd) { $psi.WorkingDirectory = $cwd }
    foreach ($k in $unset) { [void]$psi.EnvironmentVariables.Remove($k) }
    foreach ($k in $vars.Keys) { $psi.EnvironmentVariables[$k] = "$($vars[$k])" }
    $p = [Diagnostics.Process]::Start($psi); [void]$script:Started.Add($p)
    [pscustomobject]@{ P = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
}
function Start-Ps([string[]]$psArgs, [hashtable]$vars = @{}, [string]$cwd = '') {
    Start-Proc 'powershell.exe' (Join-QuotedArgs (@('-NoProfile', '-ExecutionPolicy', 'Bypass') + $psArgs)) $vars $cwd
}
# `mq <verb> ...` as a child process (bin/mq.ps1)
function Start-Mq([string]$verb, [string[]]$mqArgs, [hashtable]$vars = @{}, [string]$cwd = '') {
    Start-Ps (@('-File', (Join-Path $script:Repo 'bin\mq.ps1'), $verb) + $mqArgs) $vars $(if ($cwd) { $cwd } else { $script:Repo })
}
function Wait-Proc($r, [int]$sec = 90) {
    if (-not $r.P.WaitForExit($sec * 1000)) { return @{ Code = -1; Out = 'TIMEOUT'; Done = $false } }
    $r.P.WaitForExit()
    @{ Code = $r.P.ExitCode; Out = ($r.Out.Result + $r.Err.Result); Done = $true }
}
# The text a running process has written so far (stdout and stderr), without waiting for its end.
function Get-OutSoFar($r) { if ($r.Out.IsCompleted) { $r.Out.Result + $r.Err.Result } else { '' } }
# Ends a process this suite started and everything below it, by pid (taskkill /T on a pid we hold).
function Stop-Tree($r) {
    $id = $r.P.Id
    $ErrorActionPreference = 'Continue'
    & taskkill.exe /PID $id /T /F 2>&1 | Out-Null
    [void]$r.P.WaitForExit(10000)
}
function Get-Children([int]$id) { @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$id" -ErrorAction SilentlyContinue) }
function Stop-AllStarted {
    $ErrorActionPreference = 'Continue'
    foreach ($p in $script:Started) { try { if (-not $p.HasExited) { & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null } } catch { } }
}
# A command a job runs: waits until <flag> exists (bounded 120 s), writes its pid to <started> first. Returns the argument list for powershell.
function New-GateScript([string]$path) {
    Write-TestFile $path @'
param($Flag, $Started = '', $Exit = 0)
if ($Started) { [IO.File]::WriteAllText($Started, "$PID") }
$t = [Diagnostics.Stopwatch]::StartNew()
while (-not (Test-Path -LiteralPath $Flag) -and $t.Elapsed.TotalSeconds -lt 120) { Start-Sleep -Milliseconds 100 }
exit ([int]$Exit)
'@
}

# ---- fake roots ----
# The ranking of the fault roots: one class `test` on `builder` (and `mini` for `any`), the dispatcher `desktop` has no entry (it takes nothing). Free = never busy on CPU.
function Get-FaultRanking([string]$classes = '', [string]$extra = '') {
    if (-not $classes) { $classes = "'test' = @{ builder = @{ Run = 60; Sync = 3; Cold = 120 } }" }
    @"
@{
    FallbackSeconds = 180
    DefaultClass = 'test'
    Free = @{ MinFreeGb = 1; MinFreeMemGb = 0; KeepFreeGb = @{ windows = 0; macos = 0 }; CpuIdle = 101; ProbeSeconds = 2 }
    Needs = @{ 'test' = @{ MemGb = 0.1; Share = 0.05 } }
    Classes = @{ $classes }
    $extra
}
"@
}
# $workers: name -> the keys of its machine file (text), after `Transport = ...;`. $transport: 'fake' (a name, a probe file, a child process) or 'local' (a real agent and runner here).
function New-FaultRoot([string]$path, [hashtable]$workers, [string]$ranking = '', [string]$transport = 'fake', [string]$project = '') {
    foreach ($d in 'state', 'probe', 'busy', 'drop', 'slotwait', 'machines') { [void](New-Item -ItemType Directory -Force (Join-Path $path $d)) }
    if (-not $ranking) { $ranking = Get-FaultRanking }
    Write-TestFile (Join-Path $path 'ranking.psd1') $ranking
    Write-TestFile (Join-Path $path 'project.psd1') "@{ Name = 'faulttest'; Ranking = '$((Join-Path $path 'ranking.psd1').Replace("'", "''"))'; $project }"
    foreach ($n in $workers.Keys) {
        Write-TestFile (Join-Path $path "machines\$n.psd1") "@{ Transport = '$transport'; $($workers[$n]) }"
        Write-TestFile (Join-Path $path "probe\$n.json") '{"Rustc":"FAKE","FreeGb":100,"CpuPct":5,"Ac":"yes"}'
    }
    Write-TestFile (Join-Path $path 'probe\desktop.json') '{"Rustc":"FAKE","FreeGb":100,"CpuPct":5,"Ac":"yes"}'
}
# A session = one `mq job -Fake <root>` process (hidden). -Name is the label runs.log uses for the fake attempt.
function Start-FaultJob([string]$root, [string]$name, [string[]]$cmd, [string]$class = 'test', [string[]]$extra = @(), [hashtable]$vars = @{}) {
    $a = @('-Fake', $root, '-Poll', '150', '-Worktree', "w-$name", '-Name', $name)
    if ($class) { $a += '-Class', $class }
    Start-Mq 'job' ($a + $extra + '--' + $cmd) $vars
}
function Get-RunsLog([string]$root) { if (Test-Path -LiteralPath "$root\runs.log") { @(Get-Content -LiteralPath "$root\runs.log") } else { @() } }
function Get-TicketFiles([string]$root) { @(Get-ChildItem "$root\state\queue" -Filter '*.json' -ErrorAction SilentlyContinue) }
# The ticket file of the job whose controller process has this pid (the ticket's Pid): $null until it exists.
function Get-TicketOfPid([string]$root, [int]$id) {
    foreach ($f in Get-TicketFiles $root) { $t = Read-JsonFile $f.FullName; if ($t -and [int]$t.Pid -eq $id) { return $t } }
    $null
}
function Get-JournalOfWorktree([string]$root, [string]$wt) {
    $d = "$root\state\journal"
    @(Get-ChildItem $d -Filter *.json -ErrorAction SilentlyContinue | ForEach-Object { Read-JsonFile $_.FullName } | Where-Object { $_ -and $_.worktree -eq $wt } | Sort-Object { "$($_.id)" })[-1]
}

# A deny-write ACE on a folder (the "disk is full" of a test: creating a file there fails, nothing is filled): removed by Restore-Writable.
# Our own files stay readable and deletable. Returns nothing.
function Set-ReadOnlyDir([string]$dir) { $ErrorActionPreference = 'Continue'; & icacls.exe $dir /deny "$($env:USERNAME):(OI)(CI)(WD,AD)" 2>&1 | Out-Null; if ($LASTEXITCODE -ne 0) { throw "icacls deny failed on $dir" } }
function Restore-Writable([string]$dir) { $ErrorActionPreference = 'Continue'; & icacls.exe $dir /remove:d $env:USERNAME 2>&1 | Out-Null }
