# Test of the poller's stop rules (Wait-Run in lib/remote-main.ps1) against a STUBBED agent: no process is started, no network. The agent's answers are scripted poll lines.
#   - a stale heartbeat stops the run only when two polls at least MQ_REMOTE_STALE_SECONDS apart (the poller's own Stopwatch) both see it; one reading after a clock step, a negative age,
#     an age that is fine again: no stop
#   - the `syncing` limit comes from the machine's `SyncLimit`, else the class row's, else MQ_REMOTE_SYNC_LIMIT, else 600; a 0 in the environment is not a limit
#   powershell -NoProfile -File test\remote-poll.test.ps1       (about 30 s: the poller sleeps -Poll 1 between polls)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
. (Join-Path $repo 'lib\remote-main.ps1')
$work = New-TestRoot
function Check([string]$what, $cond) { Add-Result ($cond -eq $true) $what }

$mhome = Join-Path $work 'machines-home'
Write-TestFile (Join-Path $mhome 'config.psd1') "@{ Default = 'local' }"
Write-TestFile (Join-Path $mhome 'machines\local.psd1') "@{ Alias = 'local'; Os = 'windows'; Root = '$work\root'; MaxJobs = 1; Transport = 'local' }"
Write-TestFile (Join-Path $mhome 'machines\slow.psd1') "@{ Alias = 'slow'; Os = 'windows'; Root = '$work\root'; MaxJobs = 1; Transport = 'local'; SyncLimit = 4 }"
Write-TestFile (Join-Path $mhome 'machines\bad.psd1') "@{ Alias = 'bad'; Os = 'windows'; Root = '$work\root'; MaxJobs = 1; Transport = 'local'; SyncLimit = 0 }"
$env:MQ_MACHINES = $mhome
$env:MQ_JOBS_DIR = Join-Path $work 'jobs'
$env:MQ_JOURNAL_DIR = Join-Path $work 'journal'
$env:MQ_REMOTE_LOG_DIR = Join-Path $work 'logs'
Set-Location $repo

# The agent, scripted: `poll` answers the next entry of $script:Polls (an age in seconds as a number = a running run with that heartbeat age; 's<age>' = a run in `syncing`; 'exit' = it ended 0);
# when the script is used up the last entry repeats, except that after 25 polls the run ends (a poller that never stops fails the case, it does not hang it). `stop` is recorded.
$script:Polls = @(); $script:PollNo = 0; $script:Calls = New-Object Collections.ArrayList; $script:Clock = [Diagnostics.Stopwatch]::StartNew()
function Invoke-Agent($m, [string]$action, $vars = @{}, [int]$timeoutSec = 60) {
    [void]$script:Calls.Add(@{ Action = $action; At = $script:Clock.Elapsed.TotalSeconds })
    $out = ''
    if ($action -eq 'poll') {
        $i = $script:PollNo; $script:PollNo++
        $e = if ($i -ge 25) { 'exit' } elseif ($i -lt $script:Polls.Count) { $script:Polls[$i] } else { $script:Polls[-1] }
        $out = if ("$e" -eq 'exit') { "RC|done|0|1|0||`n" } elseif ("$e" -like 's*') { "RC|syncing||$("$e".Substring(1))|0||`n" } else { "RC|running||$e|0||`n" }
    } elseif ($action -eq 'stop') { $out = "RC-STOPPED 1`n" }
    [pscustomobject]@{ Code = 0; Out = $out; Err = ''; Secs = 0; Bytes = 0 }
}
$runNo = 0
# Follows a run (-Attach) with the scripted polls; returns @{ Code; Reason; Infra; Stops; FirstPoll; StopAt }.
function Invoke-Case([object[]]$polls, [string]$machine = 'local', [hashtable]$vars = @{}) {
    $script:Polls = $polls; $script:PollNo = 0; $script:Calls.Clear(); $script:Clock.Restart()
    foreach ($k in 'MQ_REMOTE_STALE_SECONDS', 'MQ_REMOTE_SYNC_LIMIT') { Remove-Item "Env:$k" -ErrorAction SilentlyContinue }
    foreach ($k in $vars.Keys) { Set-Item "Env:$k" "$($vars[$k])" }
    $script:runNo++
    $rf = Join-Path $work "res-$($script:runNo).json"
    $id = '20260101-{0:D6}-aaaa' -f $script:runNo
    $null = & { $script:rc = @(Invoke-RemoteMain @('-Attach', $id, '-Machine', $machine, '-Poll', '1', '-ResultFile', $rf))[-1] } *>&1
    $j = if (Test-Path $rf) { Get-Content $rf -Raw | ConvertFrom-Json } else { [pscustomobject]@{ infra = $false; reason = '(no result file)' } }
    $stops = @($script:Calls | Where-Object { $_.Action -eq 'stop' })
    @{ Code = $script:rc; Reason = "$($j.reason)"; Infra = [bool]$j.infra; Stops = $stops.Count; FirstPoll = $script:Calls[0].At; StopAt = $(if ($stops.Count) { $stops[0].At } else { -1 }); Polls = $script:PollNo }
}

# ---- the heartbeat rule (stale = 2 s here, 30 s in production) ----
$r = Invoke-Case @(45, 1, 'exit') 'local' @{ MQ_REMOTE_STALE_SECONDS = 2 }
Check "heartbeat: one stale reading (age 45) followed by a fresh one (1) does not stop the run (exit $($r.Code), $($r.Stops) stops)" ($r.Code -eq 0 -and $r.Stops -eq 0)
$r = Invoke-Case @(-5, -5, -5, -5, 'exit') 'local' @{ MQ_REMOTE_STALE_SECONDS = 2 }
Check "heartbeat: a negative age (a clock set back, -5) never stops the run, however often (exit $($r.Code), $($r.Stops) stops)" ($r.Code -eq 0 -and $r.Stops -eq 0 -and $r.Polls -ge 5)
$r = Invoke-Case @(45, 45, 1, 45, 45, 1, 'exit') 'local' @{ MQ_REMOTE_STALE_SECONDS = 3 }
Check "heartbeat: two stale readings less than the limit apart (1 s, 3 s limit), and the count that starts again after a fresh one, stop nothing (exit $($r.Code), $($r.Stops) stops)" ($r.Code -eq 0 -and $r.Stops -eq 0)
$r = Invoke-Case @(45) 'local' @{ MQ_REMOTE_STALE_SECONDS = 2 }
Check "heartbeat: stale at two polls at least the limit apart stops the run: one stop, exit 3, infrastructure 'runner heartbeat lost' (exit $($r.Code), $($r.Stops) stops, '$($r.Reason)')" ($r.Code -eq 3 -and $r.Infra -and $r.Reason -match 'runner heartbeat lost' -and $r.Stops -eq 1)
Check "heartbeat: that stop came at least 2 s after the first stale reading, not at it ($([Math]::Round($r.StopAt - $r.FirstPoll, 1)) s)" ($r.Stops -eq 1 -and ($r.StopAt - $r.FirstPoll) -ge 1.5)
# -1 = "no heartbeat file yet": 60 s of grace from the poller's own start, so none of these short cases stops on it
$r = Invoke-Case @(-1, -1, -1, 'exit') 'local' @{ MQ_REMOTE_STALE_SECONDS = 2 }
Check "heartbeat: -1 (no file yet) is not stale inside its 60 s of grace (exit $($r.Code), $($r.Stops) stops)" ($r.Code -eq 0 -and $r.Stops -eq 0)
# L1: a limit of 0 in the environment is no limit (0 would stop every run at its first poll): the default (30 s) applies
$r = Invoke-Case @(45, 45, 45, 'exit') 'local' @{ MQ_REMOTE_STALE_SECONDS = 0 }
Check "heartbeat (L1): MQ_REMOTE_STALE_SECONDS=0 falls back to 30 s: three stale readings 1 s apart stop nothing (exit $($r.Code), $($r.Stops) stops)" ($r.Code -eq 0 -and $r.Stops -eq 0)

# ---- the `syncing` limit ----
$r = Invoke-Case @('s1', 's1', 's1', 'exit') 'local' @{ MQ_REMOTE_SYNC_LIMIT = 0 }
Check "sync limit (L1): MQ_REMOTE_SYNC_LIMIT=0 falls back to 600 s: a run in syncing for 3 s is not stopped (exit $($r.Code), $($r.Stops) stops)" ($r.Code -eq 0 -and $r.Stops -eq 0)
$r = Invoke-Case @('s1') 'local' @{ MQ_REMOTE_SYNC_LIMIT = 2 }
Check "sync limit: MQ_REMOTE_SYNC_LIMIT=2 stops a run that stays in syncing (exit $($r.Code), $($r.Stops) stops, '$($r.Reason)')" ($r.Code -eq 3 -and $r.Infra -and $r.Reason -match 'stayed in syncing' -and $r.Stops -eq 1)
# L2: the machine's SyncLimit (4 s) comes before the environment (1 s): the run in syncing for about 3 s goes on
$r = Invoke-Case @('s1', 's1', 's1', 'exit') 'slow' @{ MQ_REMOTE_SYNC_LIMIT = 1 }
Check "sync limit (L2): the machine's SyncLimit (4) wins over MQ_REMOTE_SYNC_LIMIT (1): a run that syncs for about 3 s is not stopped (exit $($r.Code), $($r.Stops) stops)" ($r.Code -eq 0 -and $r.Stops -eq 0)
$r = Invoke-Case @('s1') 'slow' @{ MQ_REMOTE_SYNC_LIMIT = 600 }
Check "sync limit (L2): the machine's SyncLimit (4) stops a run that stays in syncing though the environment says 600 (exit $($r.Code), $($r.Stops) stops, '$($r.Reason)')" ($r.Code -eq 3 -and $r.Reason -match 'for over 4 s' -and $r.Stops -eq 1)

# Get-SyncLimitSeconds: machine, class row, environment, default
$mach = [pscustomobject]@{ SyncLimit = '120' }; $none = [pscustomobject]@{ SyncLimit = '' }
$lim = @{ Classes = @{ build = @{ SyncLimit = 900 }; zero = @{ SyncLimit = 0 } } }
foreach ($k in 'MQ_REMOTE_SYNC_LIMIT') { Remove-Item "Env:$k" -ErrorAction SilentlyContinue }
Check 'Get-SyncLimitSeconds: the default is 600' ((Get-SyncLimitSeconds $none) -eq 600)
Check 'Get-SyncLimitSeconds: the machine key wins over the class row' ((Get-SyncLimitSeconds $mach 'build' $lim) -eq 120)
Check 'Get-SyncLimitSeconds: the class row (900) when the machine has none, over the environment' ($(try { $env:MQ_REMOTE_SYNC_LIMIT = '30'; (Get-SyncLimitSeconds $none 'build' $lim) } finally { Remove-Item Env:MQ_REMOTE_SYNC_LIMIT }) -eq 900)
Check 'Get-SyncLimitSeconds: the environment (30) when neither has one; a class without a row, a row of 0 and an environment of 0 are skipped' ($(try { $env:MQ_REMOTE_SYNC_LIMIT = '30'; (Get-SyncLimitSeconds $none 'other' $lim) } finally { Remove-Item Env:MQ_REMOTE_SYNC_LIMIT }) -eq 30 -and (Get-SyncLimitSeconds $none 'zero' $lim) -eq 600 -and $(try { $env:MQ_REMOTE_SYNC_LIMIT = '0'; (Get-SyncLimitSeconds $none) } finally { Remove-Item Env:MQ_REMOTE_SYNC_LIMIT }) -eq 600)
# the machine file: SyncLimit is a known key, a whole number of 1 or more
$ms = Import-Machines $mhome
Check 'machine file: SyncLimit = 4 is read; SyncLimit = 0 makes the machine invalid' ($ms.Machines['slow'].SyncLimit -eq 4 -and [bool](@($ms.Machines['bad'].Errors) -match 'SyncLimit must be a whole number'))

Complete-Tests
