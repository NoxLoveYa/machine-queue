# The transport without a command line: quoting, the machine object, command and job building, the calls to a machine (ssh, the bootstrap, the
# watchdog), the plan, the parse of a poll line, the owner of a remote worktree folder (Get-RepoId and Get-DesktopWorktrees read git;
# everything else is pure). The protocol, the run folder and the agent actions are in docs/transport.md (the index of docs/transport/).
# Dot-sourced by remote-main.ps1, the queue and the tests. Windows PowerShell 5.1 and pwsh 7.
# Everything that travels to a remote machine is ASCII (the test checks it).

. (Join-Path $PSScriptRoot 'machines.ps1')
$script:RemoteDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'remote'

# The project's name prefix (project config `Prefix`, default mq): the agent and the runner name the scheduled task `<prefix>-run-<id>`, the
# owner marker `.<prefix>-owner` and the `<prefix>-cleanup:` lines with it. It reaches the agent as the variable MQ_PREFIX and the runner as
# the job file's `prefix` (JOB_PREFIX on macOS). Set once by the command that has read the project config; mq when never set.
$script:MqPrefix = 'mq'
function Set-RemotePrefix([string]$prefix) {
    if ($prefix -cnotmatch '^[a-z][a-z0-9-]{0,15}$') { throw "Prefix '$prefix' must be 1-16 lowercase letters, digits or -, starting with a letter" }
    $script:MqPrefix = $prefix
}
function Get-RemotePrefix { $script:MqPrefix }
# The controller's copy of every followed run's log: <jobs dir>\remote-logs\<machine>-<run id>.log.
function Get-RemoteLogDir { Join-Path (Get-JobsDir) 'remote-logs' }

# One-quoted string for PowerShell, and for sh/bash. PowerShell reads U+2018..U+201B as single quotes too: they are doubled like '.
function Q([string]$s) { "'" + [regex]::Replace($s.Replace("'", "''"), '[\u2018-\u201B]', '$0$0') + "'" }
function QSh([string]$s) { "'" + $s.Replace("'", "'\''") + "'" }

# A run id is a date, a time and 8 random hex digits (4 before: two controllers could draw one in the same second, 1 time in 65,536). Both widths are accepted: a worker may still hold a run of an older controller.
function New-RunId { (Get-Date).ToString('yyyyMMdd-HHmmss') + '-' + (-join ((1..8) | ForEach-Object { '{0:x}' -f (Get-Random -Maximum 16) })) }
function Test-RunId([string]$id) { $id -cmatch '^\d{8}-\d{6}-([0-9a-f]{4}|[0-9a-f]{8})\z' }

# ---- who owns a remote worktree folder ----
# Folder of a worktree on a machine: <leaf>-<8 hex of sha1 of the full path>, so two clones that share a leaf name never share a folder.
function Get-NormPath([string]$p) { [IO.Path]::GetFullPath($p.Replace('/', '\')).TrimEnd('\').ToLowerInvariant() }
function Get-WorktreeKey([string]$path) {
    $leaf = (Split-Path $path.TrimEnd('\', '/') -Leaf) -replace '[^A-Za-z0-9._-]', '_'
    $sha = [Security.Cryptography.SHA1]::Create()
    $hash = ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes((Get-NormPath $path))) | Select-Object -First 4 | ForEach-Object { '{0:x2}' -f $_ }) -join ''
    "$leaf-$hash"
}
# The repository's identity: its first commit (git, so not pure). Empty when git cannot say: then nothing counts as ours.
function Get-RepoId([string]$dir = '.') { "$(@(git -C $dir rev-list --max-parents=0 HEAD 2>$null | Sort-Object) | Select-Object -First 1)".Trim() }
# The clone a worktree belongs to: its common git dir, normalised (every worktree of one clone has the same; a second clone of the
# same repository has another). Empty when git cannot say: then nothing counts as ours.
function Get-CloneDir([string]$dir = '.') {
    $c = "$(git -C $dir rev-parse --git-common-dir 2>$null)".Trim()
    if (-not $c) { return '' }
    $c = $c.Replace('/', '\')
    if (-not [IO.Path]::IsPathRooted($c)) { $c = Join-Path (Resolve-Path $dir).Path $c }
    Get-NormPath $c
}
# The controller's (the dispatcher machine's) worktrees (git worktree list), normalised; $null when git failed.
function Get-DesktopWorktrees([string]$dir = '.') {
    $l = @(git -C $dir worktree list --porcelain 2>$null)
    if ($LASTEXITCODE -ne 0) { return $null }
    @($l | Where-Object { $_ -like 'worktree *' } | ForEach-Object { Get-NormPath $_.Substring(9) })
}

# ---- machines ----
# The machines come from lib/machines.ps1 (Get-MachinesConfig: a folder of machine files, or a legacy single file). Import-Machines is that load;
# Resolve-Machine turns one entry into the object the transport uses. It takes the load's result, or a hand-made
#   @{ Default = 'a'; Machines = @{ a = @{ Alias; Os; Root; MaxJobs (older: Slots); KeepFreeGb; MemGb; Threads; CargoBuildJobs; TestThreads; Transport; Env; PathAppend; Heavy } } }
# (the tests and the self test). A machine whose file failed validation is refused here: it has no usable Os or Root.
function Import-Machines([string]$path = '') {
    if ($path -and -not (Test-Path -LiteralPath $path)) { throw "machines file $path not found" }
    Get-MachinesConfig $path
}
# Transport 'local' runs the "remote" scripts on THIS machine (the tests). The real machines folder never may name it: a typo there would
# run builds on the controller outside its wrapper. Allowed only when MQ_MACHINES points at another place (the tests, the self test).
function Test-LocalTransportAllowed {
    $real = Join-Path $HOME '.machine-queue'
    [bool]$env:MQ_MACHINES -and ([IO.Path]::GetFullPath($env:MQ_MACHINES).TrimEnd('\', '/') -ne [IO.Path]::GetFullPath($real).TrimEnd('\', '/'))
}
function Get-MachineField($m, [string]$key) { if ($m -is [System.Collections.IDictionary]) { $m[$key] } else { $m.$key } }
function Resolve-Machine($cfg, [string]$name) {
    if (-not $name) { $name = $cfg.Default }
    $m = $cfg.Machines[$name]
    if (-not $m) { throw "no machine '$name' in the machines config (have: $(@($cfg.Machines.Keys) -join ', '))" }
    $f = { param($k) Get-MachineField $m $k }
    if (-not ($m -is [System.Collections.IDictionary]) -and $m.PSObject.Properties['Errors'] -and @($m.Errors).Count) { throw "machine '$name' is invalid: $(@($m.Errors) -join '; ')" }
    if ("$(& $f 'Transport')" -eq 'local' -and -not (Test-LocalTransportAllowed)) { throw "machine '$name': Transport 'local' is for the tests only (MQ_MACHINES must name a test folder or file)" }
    $os = "$(& $f 'Os')".ToLowerInvariant()
    if ($os -notin 'windows', 'macos') { throw "machine '$name': Os must be windows or macos" }
    # MaxJobs (the most jobs at once; the room decides below it), else the older name Slots, else 1. `Slots` stays on the object as the same number,
    # `SlotsLegacy` says the file still uses the old key (the queue's status prints a line).
    $maxJobs = 1; $legacy = $false
    if (& $f 'MaxJobs') { $maxJobs = [int](& $f 'MaxJobs') } elseif (& $f 'Slots') { $maxJobs = [int](& $f 'Slots'); $legacy = $true }
    $num = { param($v) if ($null -ne $v -and "$v" -ne '') { "$v" } else { '' } }
    $pos = { param($v) if ($v) { "$v" } else { '' } }
    $envMap = [ordered]@{}; $e = & $f 'Env'; if ($e -is [System.Collections.IDictionary]) { foreach ($k in ($e.Keys | Sort-Object)) { $envMap["$k"] = "$($e[$k])" } }
    $heavy = & $f 'Heavy'; if ($heavy -isnot [System.Collections.IDictionary]) { $heavy = @{} }
    $transport = "$(& $f 'Transport')"
    # Ssh = the ssh program of this machine's calls: MQ_SSH, else the file's SshPath, else '' (`ssh` from PATH)
    $ssh = ''
    if ($transport -in '', 'ssh') {
        $from = 'MQ_SSH'; $ssh = "$env:MQ_SSH"
        if (-not $ssh) { $from = "machine '$name': SshPath"; $ssh = "$(& $f 'SshPath')" }
        if ($ssh) {
            if (-not (Test-Path -LiteralPath $ssh -PathType Leaf)) { throw "$from names no file: $ssh" }
            $ssh = (Get-Item -LiteralPath $ssh -Force).FullName
        }
    }
    $r = [pscustomobject]@{
        Name = $name; Alias = "$(& $f 'Alias')"; Ssh = $ssh; Os = $os; Root = "$(& $f 'Root')".TrimEnd('\', '/')
        MaxJobs = $maxJobs; Slots = $maxJobs; SlotsLegacy = $legacy
        KeepFreeGb = (& $num (& $f 'KeepFreeGb'))
        MemGb = (& $pos (& $f 'MemGb')); Threads = (& $pos (& $f 'Threads'))
        CargoBuildJobs = (& $pos (& $f 'CargoBuildJobs'))
        TestThreads = (& $pos (& $f 'TestThreads')); SyncLimit = (& $pos (& $f 'SyncLimit'))
        Classes = @(& $f 'Classes' | Where-Object { $_ }); Transport = $(if ($transport) { $transport } else { 'ssh' })
        Autocrlf = $(if ($os -eq 'windows') { 'true' } else { 'input' })
        Env = $envMap; PathAppend = @(@(& $f 'PathAppend') | Where-Object { $_ }); Heavy = $heavy
        State = $(if ($m -is [System.Collections.IDictionary]) { 'enabled' } else { "$($m.State)" })
    }
    $r
}
# Path on the machine (display and Windows scripts). A Unix root keeps its `~/`.
function Join-RemotePath($m, [string[]]$parts) {
    $sep = if ($m.Os -eq 'windows') { '\' } else { '/' }
    $m.Root + $sep + ($parts -join $sep)
}
# git push candidates for the bare repo, in the order to try.
function Get-PushUrls($m) {
    $repo = Join-RemotePath $m 'repo.git'
    if ($m.Transport -eq 'local') { return @($repo) }
    # `host:C:/mq/repo.git` reaches git on a Windows machine (OpenSSH, cmd.exe shell); `ssh://host/C:/mq/repo.git` sends `/C:/mq/repo.git`,
    # which git refuses (measured 2026-12-12 with ls-remote).
    if ($m.Os -eq 'windows') { return @("$($m.Alias):$($repo.Replace('\', '/'))") }
    $rel = if ($repo.StartsWith('~/')) { $repo.Substring(2) } else { $repo }
    @("$($m.Alias):$rel")
}

# ---- what goes to the machine ----
# `NAME = 'value'` (PowerShell) or `NAME='value'` (sh) lines in front of an agent script. A Unix value starting with `~/` expands
# to "$HOME" on the machine. Int and bool values are written bare.
function New-Prelude([string]$os, [System.Collections.IDictionary]$vars) {
    $lines = foreach ($k in $vars.Keys) {
        $v = $vars[$k]
        if ($os -eq 'windows') {
            $lit = if ($v -is [int] -or $v -is [long]) { "$v" } else { Q "$v" }
            "`$$k = $lit"
        } else {
            $name = ($k -creplace '([a-z])([A-Z])', '$1_$2').ToUpperInvariant()
            $lit = if ($v -is [int] -or $v -is [long]) { "$v" } elseif ("$v".StartsWith('~/')) { '"$HOME"' + (QSh "$v".Substring(1)) } else { QSh "$v" }
            "$name=$lit"
        }
    }
    ($lines -join "`n") + "`n"
}
# Test hooks: MQ_REMOTE_TEST_<SUFFIX> in the environment of `mq remote` / the queue reaches the agent (a variable) or the runner (a
# field of the job file). Never set outside the tests.
$script:AgentHooks = [ordered]@{
    TestCimUnreadable = 'CIM_UNREADABLE'; TestPruneWaitFile = 'PRUNE_WAIT_FILE'; TestStaleShortSec = 'STALE_SHORT_SEC'; TestStaleLongSec = 'STALE_LONG_SEC'; TestBootCmd = 'BOOT_CMD'
    TestHeavyUnreadable = 'HEAVY_UNREADABLE'; TestUsageHold = 'USAGE_HOLD'; TestDieBeforeJobRename = 'DIE_BEFORE_JOB_RENAME'; TestCallHoldMs = 'CALL_HOLD_MS'
}
$script:RunnerHooks = [ordered]@{
    testDelayBeforeRunMs = 'DELAY_BEFORE_RUN_MS'; testDelayAfterStartMs = 'DELAY_AFTER_START_MS'; testStartUnreadable = 'START_UNREADABLE'
    testDelayAfterRunMs = 'DELAY_AFTER_RUN_MS'; testTypeLoadFail = 'TYPE_LOAD_FAIL'; testJobCreateFail = 'JOB_CREATE_FAIL'; testForceSuspended = 'FORCE_SUSPENDED'
    testDelayBeforePidMs = 'DELAY_BEFORE_PID_MS'; testDiskFull = 'DISK_FULL'
    testDelayInSyncMs = 'DELAY_IN_SYNC_MS'; testStopHeartbeat = 'STOP_HEARTBEAT'; testWatchdogThrow = 'WATCHDOG_THROW'; testWatchdogExit = 'WATCHDOG_EXIT'
    testHoldTick = 'HOLD_TICK'; testHoldFinalUsage = 'HOLD_FINAL_USAGE'; testUsageReplaceFails = 'USAGE_REPLACE_FAILS'
    testSyncChild = 'SYNC_CHILD'; testSyncCaptureChild = 'SYNC_CAPTURE_CHILD'; testCimHang = 'CIM_HANG'
    testHoldAfterResultMs = 'HOLD_AFTER_RESULT_MS'; testHoldSync = 'HOLD_SYNC'; testDelayInTickMs = 'DELAY_IN_TICK_MS'; testDelayInSpawnMs = 'DELAY_IN_SPAWN_MS'; testSamplePsFail = 'SAMPLE_PS_FAIL'; testNoPerl = 'NO_PERL'
}
function Get-TestHook([string]$suffix) { [Environment]::GetEnvironmentVariable("MQ_REMOTE_TEST_$suffix") }
function Get-AgentScript($m, [string]$action, [System.Collections.IDictionary]$vars) {
    $v = [ordered]@{ Action = $action; Root = $m.Root; MQ_PREFIX = (Get-RemotePrefix) }
    foreach ($k in $vars.Keys) { $v[$k] = $vars[$k] }
    # The machine's own keys the agent reads (docs/transport/calls.md): PathAppend (the folders joined by the OS's path separator), and for a probe the
    # machine's Heavy keys (Match and Ignore are regular expressions on a process's command line; StateGlob is a path glob of state files).
    $pa = @(@($m.PathAppend) | Where-Object { $_ })
    if ($pa.Count) { $v['PathAppend'] = $pa -join $(if ($m.Os -eq 'windows') { ';' } else { ':' }) }
    if ($action -eq 'probe' -and $m.Heavy -is [System.Collections.IDictionary]) {
        foreach ($k in 'Match', 'Ignore', 'StateGlob') { if ($m.Heavy[$k]) { $v["Heavy$k"] = "$($m.Heavy[$k])" } }
    }
    # prepare and probe (the first calls of a run) stop the leftovers of older calls: the bootstrap command lines to recognise, and when each is stale.
    # The unbounded bootstrap of before 2026-12-13 is judged by the LONG limit: a session still on the old code runs a long call (a prune of
    # 1800 s) with it, and a healthy call of that code must not be stopped by a new session.
    if ($m.Os -eq 'windows' -and $action -in 'prepare', 'probe') {
        $v['BootShort'] = Get-BootB64 $false
        # (the plain bootstraps of before the gzip one, short and long, are judged by the long limit too, for the same reason: a session on the older code still makes them)
        $v['BootLong'] = (Get-BootB64 $true), (Get-BootB64 $true $script:BootReadMs $false $true), (Get-BootB64 $false $script:BootReadMs $false $true), (Get-BootB64 $false $script:BootReadMs $true) -join '|'
        $v['StaleShortSec'] = $script:StaleShortSec; $v['StaleLongSec'] = $script:StaleLongSec
        # test hooks: bootstraps of the test's own (a production call never matches them), so that a test never stops another session's call
        $tb = Get-TestHook 'BOOT_B64'; if ($tb) { $v['BootShort'] = $tb; $v['BootLong'] = '' }
        $tl = Get-TestHook 'BOOT_LONG_B64'; if ($tl) { $v['BootLong'] = $tl }
    }
    # macOS: every call is `bash -s mq-call` (nothing tells a short call from a long one), so all are judged by the long limit; the agent knows the exact command line itself
    # (UNREG_CMD: a call that never reached its script, so is not on record, is ended by it too), a user's own `bash -s` is neither
    if ($m.Os -eq 'macos' -and $action -in 'prepare', 'probe') { $v['BootCmd'] = $script:MacCallCommand; $v['StaleLongSec'] = $script:StaleLongSec }
    foreach ($k in $script:AgentHooks.Keys) { $h = Get-TestHook $script:AgentHooks[$k]; if ($h) { $v[$k] = $h } }
    $file = Join-Path $script:RemoteDir $(if ($m.Os -eq 'windows') { 'agent.ps1' } else { 'agent.sh' })
    # Windows: the file without its comments (Get-ScriptFileText: stripped once per process); the prelude has none. The `prune` branch goes with a prune alone, so every other call stays
    # under 20,000 bytes on the wire (docs/transport/calls.md); its line breaks stay, so an error's line number is still the file's.
    if ($m.Os -eq 'windows') {
        $text = Get-ScriptFileText $file
        if ($action -ne 'prune') {
            $from = $text.IndexOf("`n    'prune' {"); $to = $text.IndexOf("`n    'probe' {")
            if ($from -ge 0 -and $to -gt $from) { $text = $text.Remove($from, $to - $from).Insert($from, ($text.Substring($from, $to - $from) -replace '[^\n]')) }
        }
        return (New-Prelude $m.Os $v) + $text
    }
    ((New-Prelude $m.Os $v) + [IO.File]::ReadAllText($file)).Replace("`r`n", "`n") + "`n# end`n"
}
function Get-RunnerText($m) {
    $file = Join-Path $script:RemoteDir $(if ($m.Os -eq 'windows') { 'runner.ps1' } else { 'runner.sh' })
    $t = [IO.File]::ReadAllText($file)
    if ($m.Os -eq 'windows') { $t } else { $t.Replace("`r`n", "`n") }
}
# The runner as `start` sends it. Windows: its text without comments (the same file the cache of the call text holds), as base64 of its gzip (86 KB to about 17 KB; every line break stays, so an error's line
# number is the file's), and the SHA-256 (hex) of that text: the worker keeps the text under Root\bin\runner-<sha>.ps1, and a start that carries only the hash is a call the size of a poll
# (docs/transport/calls.md). Other systems: Sha = '' and B64 = the file's base64, as before.
function Get-RunnerPayload($m) {
    $utf8 = New-Object Text.UTF8Encoding $false
    if ($m.Os -ne 'windows') { return [pscustomobject]@{ Sha = ''; B64 = [Convert]::ToBase64String($utf8.GetBytes((Get-RunnerText $m))) } }
    $bytes = $utf8.GetBytes((Get-ScriptFileText (Join-Path $script:RemoteDir 'runner.ps1')))
    $h = [Security.Cryptography.SHA256]::Create(); try { $sha = ([BitConverter]::ToString($h.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant() } finally { $h.Dispose() }
    $ms = New-Object IO.MemoryStream
    $gz = New-Object IO.Compression.GZipStream($ms, [IO.Compression.CompressionLevel]::Optimal)
    try { $gz.Write($bytes, 0, $bytes.Length) } finally { $gz.Dispose() }
    [pscustomobject]@{ Sha = $sha; B64 = [Convert]::ToBase64String($ms.ToArray()) }
}
# The CARGO_BUILD_JOBS and RUST_TEST_THREADS of a run: the threads the queue granted the job ($grant, 0 = none: a direct run), at most the machine's own
# CargoBuildJobs / TestThreads when set (a cap that keeps timing-sensitive tests from starting too many hosts at once). Strings, '' = leave the variable alone.
function Get-ThreadCaps($m, [int]$grant) {
    $cap = { param($own) $o = "$own"; $n = 0; $set = [int]::TryParse($o, [ref]$n) -and $n -gt 0
        if ($grant -gt 0 -and $set) { "$([Math]::Min($grant, $n))" } elseif ($grant -gt 0) { "$grant" } elseif ($set) { "$n" } else { '' } }
    @{ CargoBuildJobs = (& $cap $m.CargoBuildJobs); TestThreads = (& $cap $m.TestThreads) }
}
# Job file the runner reads: JSON on Windows, a sourced sh file on Unix (bash has no JSON parser). $j.Threads (optional): the queue's thread grant
# (`mq remote -Threads`): cargoBuildJobs and testThreads carry it, capped by the machine's own values (Get-ThreadCaps); `slots` is MaxJobs.
# Every variable of the command travels as `env` (Windows JSON) or `JOB_ENV+=(NAME=value)` lines (macOS: applied to the command alone), later winning: the machine's `Env`, then the
# thread grant (CARGO_BUILD_JOBS and RUST_TEST_THREADS, or the names of $j.ThreadEnv = @{ Build = '...'; Test = '...' }), then the job's own `-Env` pairs.
# The machine's `PathAppend` goes into `pathAppend` / JOB_PATH_APPEND; the project's prefix into `prefix` / JOB_PREFIX (docs/transport/runner.md).
function New-JobFile($m, [System.Collections.IDictionary]$j) {
    # RepoId and OwnerPath go into the folder's `.<prefix>-owner` marker (prune deletes only folders that carry one). The limits are the
    # runner's: no poll for PollLimit s and the run stops (exit 3, infra); no free slot for SlotLimit s and it gives up (exit 3, infra).
    # The environment shortens them for the tests.
    $pollLimit = if ($env:MQ_REMOTE_POLL_LIMIT) { [int]$env:MQ_REMOTE_POLL_LIMIT } elseif ($j.PollLimit) { [int]$j.PollLimit } else { 300 }
    # (capped at 12 h: the agent's prune deletes the refs of a run 24 h after its commit, and a run waits for a slot between its push and its fetch)
    $slotLimit = [Math]::Min(43200, $(if ($env:MQ_REMOTE_SLOT_LIMIT) { [int]$env:MQ_REMOTE_SLOT_LIMIT } else { 600 }))
    $caps = Get-ThreadCaps $m $(if ($j.Contains('Threads') -and $j.Threads) { [int]$j.Threads } else { 0 })
    # The runner's own watch of the running command (docs/transport/limits-and-usage.md "The hang rule"): Limit = seconds the command may run
    # (0 = none), IdleSeconds and IdleCpu = the hang rule (the command's tree used under IdleCpu CPU-seconds in IdleSeconds in a row; 0 = off).
    $limit = if ($j.Contains('Limit') -and $j.Limit) { [int]$j.Limit } else { 0 }
    $idleSec = if ($j.Contains('IdleSeconds') -and $j.IdleSeconds) { [int]$j.IdleSeconds } else { 0 }
    $idleCpu = if ($j.Contains('IdleCpu') -and $j.IdleCpu) { [double]$j.IdleCpu } else { 2.0 }
    $idleCpuText = $idleCpu.ToString('0.###', [Globalization.CultureInfo]::InvariantCulture)
    $maxJobs = if ($m.MaxJobs) { [int]$m.MaxJobs } else { 1 }
    # Commit = the sha the runner must find at HEAD after its checkout (the pushed ref is the run's own, but a ref is only a name); Checkout = 'per-run' (a folder of the run's own,
    # wt/<worktree key>@<n>) or 'shared' (the worktree's one build folder).
    $commit = if ($j.Contains('Commit') -and $j.Commit) { "$($j.Commit)".Trim().ToLowerInvariant() } else { '' }
    $checkout = if ($j.Contains('Checkout') -and "$($j.Checkout)" -eq 'per-run') { 'per-run' } else { 'shared' }
    # Subs = the submodules pushed for this run, key (Get-SubKey of the path) -> sha: the runner ends the run as infrastructure when a listed one is not there as sent (docs/transport/sync.md)
    $subs = [ordered]@{}
    if ($j.Contains('Subs') -and $j.Subs) { foreach ($k in $j.Subs.Keys) { $subs["$k"] = "$($j.Subs[$k])".Trim().ToLowerInvariant() } }
    $autocrlf = if ($m.PSObject.Properties['Autocrlf']) { "$($m.Autocrlf)" } elseif ($m.Os -eq 'windows') { 'true' } else { 'input' }
    # the command's environment: the machine's `Env`, then the thread grant, then the job's own pairs (they win)
    $envMap = [ordered]@{}
    if ($m.Env -is [System.Collections.IDictionary]) { foreach ($k in $m.Env.Keys) { $envMap["$k"] = "$($m.Env[$k])" } }
    $te = if ($j.Contains('ThreadEnv') -and $j.ThreadEnv) { $j.ThreadEnv } else { @{ Build = 'CARGO_BUILD_JOBS'; Test = 'RUST_TEST_THREADS' } }
    if ($caps.CargoBuildJobs) { $envMap["$($te.Build)"] = "$($caps.CargoBuildJobs)" }
    if ($caps.TestThreads) { $envMap["$($te.Test)"] = "$($caps.TestThreads)" }
    if ($j.Contains('Env') -and $j.Env) { foreach ($k in $j.Env.Keys) { $envMap["$k"] = "$($j.Env[$k])" } }
    $pathAppend = @(@($m.PathAppend) | Where-Object { $_ } | ForEach-Object { "$_" })
    # (a backstop: `mq remote -Env` and the machine files refuse these names long before, with a result file)
    foreach ($k in $envMap.Keys) { if (Test-ReservedEnvName "$k") { throw ('remote: ' + (Get-ReservedEnvMessage "$k" 'the variable')) } }
    if ($m.Os -eq 'windows') {
        $o = [ordered]@{
            runId = $j.RunId; root = $m.Root; worktree = $j.Worktree; ref = $j.Ref; commit = $commit; checkout = $checkout; slots = $maxJobs
            interactive = [bool]$j.Interactive; autocrlf = $autocrlf; repoId = "$($j.RepoId)"; ownerPath = "$($j.OwnerPath)"
            clonePath = "$($j.Clone)"; controller = (Get-ControllerName); pollLimit = $pollLimit; slotLimit = $slotLimit; limit = $limit; idleSeconds = $idleSec; idleCpuSeconds = $idleCpu
            command = @($j.Command | ForEach-Object { "$_" })
        }
        # the command's own environment: the runner sets each variable before it starts the command
        if ($envMap.Count) { $o['env'] = $envMap }
        if ($subs.Count) { $o['subs'] = $subs }
        if ($j.Contains('Lfs') -and $j.Lfs) { $o['lfs'] = $true }
        if ($pathAppend.Count) { $o['pathAppend'] = $pathAppend }
        $o['prefix'] = Get-RemotePrefix
        foreach ($k in $script:RunnerHooks.Keys) { $h = Get-TestHook $script:RunnerHooks[$k]; if ($h) { $o[$k] = [int]$h } }
        return (ConvertTo-Json $o -Depth 4)
    }
    $root = if ($m.Root.StartsWith('~/')) { '"$HOME"' + (QSh $m.Root.Substring(1)) } else { QSh $m.Root }
    $lines = @(
        "JOB_RUN_ID=$(QSh $j.RunId)", "JOB_ROOT=$root", "JOB_WORKTREE=$(QSh $j.Worktree)", "JOB_REF=$(QSh $j.Ref)", "JOB_COMMIT=$(QSh $commit)", "JOB_CHECKOUT=$(QSh $checkout)",
        "JOB_SLOTS=$maxJobs", "JOB_AUTOCRLF=$(QSh $autocrlf)",
        "JOB_REPO_ID=$(QSh "$($j.RepoId)")", "JOB_OWNER_PATH=$(QSh "$($j.OwnerPath)")", "JOB_CLONE_PATH=$(QSh "$($j.Clone)")", "JOB_CONTROLLER=$(QSh (Get-ControllerName))",
        "JOB_POLL_LIMIT=$pollLimit", "JOB_SLOT_LIMIT=$slotLimit", "JOB_LIMIT=$limit", "JOB_IDLE_SECONDS=$idleSec", "JOB_IDLE_CPU=$idleCpuText", "JOB_PREFIX=$(QSh (Get-RemotePrefix))"
    )
    if ($pathAppend.Count) { $lines += "JOB_PATH_APPEND=$(QSh ($pathAppend -join ':'))" }
    if ($j.Contains('Lfs') -and $j.Lfs) { $lines += 'JOB_LFS=1' }
    foreach ($k in $subs.Keys) { if ("$k" -cmatch '^[0-9a-f]{16}$' -and "$($subs[$k])" -cmatch '^[0-9a-f]{40}$') { $lines += "JOB_SUBS+=($k=$($subs[$k]))" } }
    foreach ($k in $script:RunnerHooks.Keys) { $h = Get-TestHook $script:RunnerHooks[$k]; if ($h) { $lines += ('JOB_' + ($k -creplace '([a-z])([A-Z])', '$1_$2').ToUpperInvariant() + '=' + [int]$h) } }
    # macOS: the variables are `JOB_ENV+=(NAME=value)` lines, which the runner hands to `env` for the command alone (an `export` line would also change the runner's own
    # `ps` start times, limits and folders: TZ, LC_ALL, JOB_LIMIT, RUNDIR ...). JOB_* and MQ_* (the runner's own names) were refused above, on both systems.
    foreach ($k in $envMap.Keys) {
        # A value is passed as written, but for a job's own leading `{root}` (left by Get-AttemptEnv under a `~/` root): that is under the worker's home, as Root is (a tool like go
        # refuses a path it cannot read as absolute)
        $v = "$($envMap[$k])"
        $q = QSh $v
        if ($v.StartsWith('{root}') -and $j.Contains('Env') -and $j.Env -and $j.Env.Contains($k)) {
            $at = "$($m.Root)".TrimEnd('/') + $v.Substring(6)
            $q = if ($at.StartsWith('~/')) { '"$HOME"' + (QSh $at.Substring(1)) } else { QSh $at }
        }
        if ("$k" -cmatch '^[A-Za-z_][A-Za-z0-9_]*$') { $lines += "JOB_ENV+=($k=$q)" }
    }
    # The runner starts the command through `env -- ...`: a first word with `=` would be read as a variable (`FOO=1 make` runs make with FOO), not run as a program. Refused with the way out.
    $firstWord = "$(@($j.Command)[0])"
    if ($firstWord.Contains('=')) { throw "remote: the command's first word '$firstWord' contains '=': a macOS worker would read it as a variable, not a program (give the variable with -Env NAME=value, or start the command with env or bash -c)" }
    $lines += "JOB_CMD=($(($j.Command | ForEach-Object { QSh "$_" }) -join ' '))"
    ($lines -join "`n") + "`n"
}

# The controller's name, written into the owner marker of a worktree folder: `mq clean` judges only its own controller's folders.
function Get-ControllerName { "$([Environment]::MachineName)/$([Environment]::UserName)" }

# ---- ssh ----
# Every call ends itself on the machine (measured 2026-12-13, on a Windows worker: a call whose client died, killed by our own timeout or by the keep-alive,
# was never ended there: sshd keeps a session until its child exits, and the child waited for stdin or for its own child forever; 1,024 sshd and
# 609 powershell processes in 11 h, then MaxStartups reset every new connection). So: (1) the bootstrap reads stdin for at most BootReadMs, (2)
# a watchdog sent in front of every script ends the call's own process tree after the caller's timeout plus a margin (Get-WatchdogText), (3)
# prepare and probe stop leftovers of older calls (Stop-StaleAgentCalls in agent.ps1, matched by the exact bootstrap command line).
$script:BootReadMs = 30000       # the script (at most a few hundred KB) must have arrived by then; the client gives up after 12 s of silence anyway
$script:WatchdogMarginSec = 20   # the watchdog fires this long after the caller's own timeout, so the caller's answer wins
$script:LongCallSec = 480        # a call with a longer timeout uses the long bootstrap: its leftovers are judged by StaleLongSec
$script:StaleShortSec = 600      # a leftover of a call of up to LongCallSec s: stale after 10 minutes
$script:StaleLongSec = 2400      # a leftover of a long call (prune: 1800 s + margin): stale after 40 minutes
# The Windows bootstrap: reads the real script from stdin (no length limit: cmd.exe stops at 8191 characters; no quoting). The text is a
# constant per kind (the cleanup recognises a leftover by it); `long` only differs by a trailing comment. Legacy = the unbounded read of
# before 2026-12-13: old leftovers carry it, and sessions that still run the old code make more.
function Get-BootText([bool]$long = $false, [int]$readMs = $script:BootReadMs, [bool]$legacy = $false, [bool]$plain = $false) {
    if ($legacy) { return '$ProgressPreference=''SilentlyContinue'';$ErrorActionPreference=''Stop'';Invoke-Expression ([Console]::In.ReadToEnd())' }
    # The script ends with a NUL byte (Invoke-RemoteText): the read stops there and does not wait for the end of stdin, which a stalled sshd
    # session has been seen not to deliver (2026-12-13: a call 33 s in the read although the client had written everything and closed).
    $head = '$ProgressPreference=''SilentlyContinue'';$ErrorActionPreference=''Stop'';$rcS=[Console]::OpenStandardInput();$rcM=New-Object IO.MemoryStream;$rcB=New-Object byte[] 65536;$rcT=[Diagnostics.Stopwatch]::StartNew();' +
    "while(`$true){`$rcR=`$rcS.ReadAsync(`$rcB,0,65536);`$rcW=$readMs-[int]`$rcT.ElapsedMilliseconds;if(`$rcW -lt 1 -or -not `$rcR.Wait(`$rcW)){[Console]::Error.WriteLine('rc: no script on stdin within $($readMs / 1000) s');[Environment]::Exit(255)};`$rcN=`$rcR.Result;if(`$rcN -lt 1){break};`$rcM.Write(`$rcB,0,`$rcN);if(`$rcB[`$rcN-1] -eq 0){break}};" +
    '$rcA=$rcM.ToArray();$rcL=$rcA.Length;if($rcL -gt 0 -and $rcA[$rcL-1] -eq 0){$rcL--};'
    $tail = $(if ($long) { ';#long' } else { '' })
    # plain = the bootstrap of before 2026-12-17: the script itself on stdin (~70 KB a call, which a laptop's sshd stalled on). Kept for the leftover list only (Get-AgentScript).
    if ($plain) { return $head + 'Invoke-Expression ([Text.Encoding]::UTF8.GetString($rcA,0,$rcL))' + $tail }
    # The script travels as base64 of its gzip (ConvertTo-CallBytes): about a quarter of the bytes.
    $head + '$rcZ=New-Object IO.Compression.GZipStream((New-Object IO.MemoryStream(,[Convert]::FromBase64String([Text.Encoding]::ASCII.GetString($rcA,0,$rcL)))),[IO.Compression.CompressionMode]::Decompress);$rcO=New-Object IO.MemoryStream;$rcZ.CopyTo($rcO);' +
    'Invoke-Expression ([Text.Encoding]::UTF8.GetString($rcO.ToArray()))' + $tail
}
function Get-BootB64([bool]$long = $false, [int]$readMs = $script:BootReadMs, [bool]$legacy = $false, [bool]$plain = $false) { [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes((Get-BootText $long $readMs $legacy $plain))) }
# The text of a PowerShell script without its comments (the parser's own Comment tokens: a `#` inside a string or here-string stays). Every line break stays, so the line numbers of an
# error on the worker are the file's. A text that does not parse comes back as it was.
function Remove-ScriptComments([string]$text) {
    $script:StripParses++
    $tok = $null; $err = $null
    [void][Management.Automation.Language.Parser]::ParseInput($text, [ref]$tok, [ref]$err)
    if ($err.Count) { return $text }
    $sb = New-Object Text.StringBuilder $text
    # the tokens come in source order: the last comment first, so that an earlier offset stays valid
    for ($i = $tok.Count - 1; $i -ge 0; $i--) {
        if ($tok[$i].Kind -ne 'Comment') { continue }
        $e = $tok[$i].Extent; $t = $e.Text
        # a block comment keeps its line breaks, and with none it leaves one space (`a<#c#>b` is two words, not `ab`); a line comment has none
        $nl = 0; foreach ($ch in $t.ToCharArray()) { if ($ch -eq [char]10) { $nl++ } }
        $fill = if ($nl) { [string]::new([char]10, $nl) } elseif ($t.StartsWith('<#')) { ' ' } else { '' }
        [void]$sb.Remove($e.StartOffset, $e.EndOffset - $e.StartOffset).Insert($e.StartOffset, $fill)
    }
    $sb.ToString()
}
$script:StripParses = 0     # how many scripts Remove-ScriptComments parsed in this process (the tests look at it: a file is stripped once)
$script:StripCache = @{}
# The text of one of our own script files for a Windows machine, comments removed, read and stripped once per process (the parse is 70 to 170 ms on a laptop, and every call sends it):
# the cache key is the file's path, write time and length. Other systems get the file as it is.
function Get-ScriptFileText([string]$file, [bool]$strip = $true, [System.Collections.IDictionary]$subst = @{}) {
    $text = $null
    # $subst = placeholders of the file (`@@SEC@@`: not PowerShell, the parser would refuse the file) and their values, put in before the strip, and part of the cache key
    $fi = New-Object IO.FileInfo $file
    $stamp = "$($fi.LastWriteTimeUtc.Ticks)|$($fi.Length)"
    $key = "$file|$(($subst.Keys | ForEach-Object { "$_=$($subst[$_])" }) -join ',')"
    $hit = $script:StripCache[$key]
    if ($strip -and $hit -and $hit.Stamp -ceq $stamp) { return $hit.Text }
    $text = [IO.File]::ReadAllText($file)
    foreach ($k in $subst.Keys) { $text = $text.Replace("$k", "$($subst[$k])") }
    if (-not $strip) { return $text }
    $text = Remove-ScriptComments $text
    $script:StripCache[$key] = @{ Stamp = $stamp; Text = $text }
    $text
}
# What goes on a call's stdin. Windows: base64 of the gzip of the UTF-8 script (its comments are removed before: Get-AgentScript, Get-WatchdogText and Invoke-RemoteText do it; they are about half
# of the agent's text and a third of what is sent), then the NUL end mark (the bootstrap's read stops there). Other systems: the script's UTF-8 bytes.
function ConvertTo-CallBytes($m, [string]$text) {
    $utf8 = New-Object Text.UTF8Encoding $false
    $raw = $utf8.GetBytes($text)
    if ($m.Os -ne 'windows') { return , $raw }
    $ms = New-Object IO.MemoryStream
    $gz = New-Object IO.Compression.GZipStream($ms, [IO.Compression.CompressionLevel]::Optimal)
    try { $gz.Write($raw, 0, $raw.Length) } finally { $gz.Dispose() }
    $b = [Text.Encoding]::ASCII.GetBytes([Convert]::ToBase64String($ms.ToArray())) + [byte]0
    , $b
}
# The macOS call's command line: `mq-call` (the script's first argument, which nothing reads) makes it recognisable by its command line alone, before its script arrived
$script:MacCallCommand = 'bash -s mq-call'
function Get-RemoteCommand($m, [bool]$long = $false) {
    if ($m.Os -ne 'windows') { return $script:MacCallCommand }
    'powershell -NoProfile -NonInteractive -OutputFormat Text -EncodedCommand ' + (Get-BootB64 $long)
}
$script:SshOptions = '-o BatchMode=yes -o ServerAliveInterval=4 -o ServerAliveCountMax=3 -o ConnectTimeout=8'
# GIT_SSH_COMMAND of a push to a machine: git hands it to a shell, so a path of our own is quoted for it.
function Get-GitSshCommand($m) {
    $ssh = if ($m.Ssh) { "'" + $m.Ssh.Replace('\', '/').Replace("'", "'\''") + "'" } else { 'ssh' }
    "$ssh $script:SshOptions"
}
# Program and argument string of one call to a machine. Transport 'local' runs the Windows bootstrap on this machine (tests).
function Get-CallArgs($m, [bool]$long = $false) {
    $rc = Get-RemoteCommand $m $long
    if ($m.Transport -eq 'local') { $i = $rc.IndexOf(' '); return @{ File = $rc.Substring(0, $i); Args = $rc.Substring($i + 1) } }
    # SSH to a machine on Wi-Fi stalls now and then (a call in four or five, measured 2026-12-13: no answer for 30 s or more): a stalled call
    # is found in 12 s (keep-alive every 4 s, three missed) instead of the config's 30 s, and the caller tries again.
    @{ File = $(if ($m.Ssh) { $m.Ssh } else { 'ssh' }); Args = "$script:SshOptions $($m.Alias) `"$rc`"" }
}
# The watchdog that goes in front of every script: ends the call's OWN process tree $sec seconds after it started, however the script blocks
# (a child it waits for, a read, a lock), and exits with 124 (Windows; nothing is written to stderr: see remote/watchdog.ps1). Only
# descendants of the call that are newer than it (a reused pid never counts); a runner is never one: it starts through Win32_Process.Create / a
# scheduled task (parent: the WMI service / the scheduler) or, on macOS, is skipped by name. Windows: a second runspace (no Add-Type, no helper
# process) whose exit is bounded (the walk of the tree is waited for 25 s at most); macOS: a background subshell, first line of the script,
# so it also covers a script that never finished arriving; it kills only a process with the start time it saw at the beginning (pid reuse).
function Get-WatchdogText($m, [int]$sec) {
    $file = Join-Path $script:RemoteDir $(if ($m.Os -eq 'windows') { 'watchdog.ps1' } else { 'watchdog.sh' })
    # @@CALL@@ (watchdog.sh) = the caller's own timeout: the limit less the margin
    (Get-ScriptFileText $file ($m.Os -eq 'windows') ([ordered]@{ '@@SEC@@' = "$sec"; '@@CALL@@' = "$($sec - $script:WatchdogMarginSec)" })).Replace("`r`n", "`n")
}
# One call to a machine: the agent script on stdin, the answer on stdout. Code 255 = SSH failed or timed out. Lines the agent starts with
# `<prefix>-cleanup:` (the leftovers it stopped) are shown.
function Invoke-Agent($m, [string]$action, [System.Collections.IDictionary]$vars = @{}, [int]$timeoutSec = 60) {
    # test hook (test/remote-local-lease.test.ps1): MQ_TEST_NET_DOWN_ACTIONS = actions (`start`, or `start@<machine>`, comma apart) that answer 255 without reaching the worker, what a dead link does to one call
    if ($env:MQ_TEST_NET_DOWN_ACTIONS -and @($env:MQ_TEST_NET_DOWN_ACTIONS -split ',' | Where-Object { $_ -eq $action -or $_ -eq "$action@$($m.Name)" }).Count) { return [pscustomobject]@{ Code = 255; Out = ''; Err = 'test hook: the network is down for this action'; Secs = 0; Bytes = 0 } }
    $r = Invoke-RemoteText $m (Get-AgentScript $m $action $vars) $timeoutSec $true
    foreach ($l in ($r.Out -split "`r?`n" | Where-Object { $_ -like "$(Get-RemotePrefix)-cleanup:*" })) { Write-Host "remote: $($m.Name): $l" }
    $r
}
# An idempotent action (prepare) again when the SSH call itself failed (exit 255: a timeout or a dropped Wi-Fi): up to $tries
# calls, $pauseSec apart. Any other answer is final.
function Invoke-AgentRetry($m, [string]$action, [System.Collections.IDictionary]$vars = @{}, [int]$timeoutSec = 60, [int]$tries = 5, [int]$pauseSec = 3) {
    for ($i = 1; ; $i++) {
        $r = Invoke-Agent $m $action $vars $timeoutSec
        if ($r.Code -ne 255 -or $i -ge $tries) { return $r }
        Write-Host "remote: $($m.Name): $action ($($r.Bytes) bytes sent) did not get through after $($r.Secs) s ($($r.Err.Trim())); again in $pauseSec s ($i of $tries)"
        Start-Sleep -Seconds $pauseSec
    }
}
# The same for any script text (ASCII; a prelude of variables in front, see New-Prelude): a project script that runs its own code on a machine uses it.
# Secs = how long the call lasted (says whether the keep-alive, 12 s, or the timeout ended it).
function Invoke-RemoteText($m, [string]$text, [int]$timeoutSec = 60, [bool]$commentFree = $false) {
    $utf8 = New-Object Text.UTF8Encoding $false
    # a Windows script of the caller's own goes without its comments; the agent's text comes so already (Get-AgentScript: the file is stripped once per process)
    if ($m.Os -eq 'windows' -and -not $commentFree) { $text = Remove-ScriptComments $text }
    if ($text.Contains([string][char]0)) { throw 'Invoke-RemoteText: the script holds a NUL character (it is the end mark of the bootstrap: the call would end before the script does)' }
    if ($env:MQ_TEST_NET_DOWN_CALLS_FILE -and (Test-Path -LiteralPath $env:MQ_TEST_NET_DOWN_CALLS_FILE) -and ($mqDown = [int](Get-Content -LiteralPath $env:MQ_TEST_NET_DOWN_CALLS_FILE -Raw -ErrorAction SilentlyContinue)) -gt 0) { Set-Content -LiteralPath $env:MQ_TEST_NET_DOWN_CALLS_FILE -Value ($mqDown - 1) -ErrorAction SilentlyContinue; return [pscustomobject]@{ Code = 255; Out = ''; Err = 'test hook: the network is down'; Secs = 0; Bytes = 0 } }     # test hook (test/fault): the next N calls (N = the number in that file, counted down) fail as a dead link does
    $long = $timeoutSec -gt $script:LongCallSec
    # The call must be over (its timeout, the watchdog's margin and the bootstrap's read) before the cleanup of a new session counts it a leftover.
    # (Age is wall-clock: a forward step of the machine's clock of more than the limit could make a live call look stale.)
    $limit = if ($long -or $m.Os -ne 'windows') { $script:StaleLongSec } else { $script:StaleShortSec }
    if ($timeoutSec + $script:WatchdogMarginSec + $script:BootReadMs / 1000 -ge $limit) { throw "Invoke-RemoteText: a timeout of $timeoutSec s outlives the stale limit of $limit s (the leftover cleanup would stop a live call)" }
    $call = Get-CallArgs $m $long
    $text = (Get-WatchdogText $m ($timeoutSec + $script:WatchdogMarginSec)) + $text
    $psi = New-Object Diagnostics.ProcessStartInfo $call.File, $call.Args
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = $utf8; $psi.StandardErrorEncoding = $utf8
    $p = New-Object Diagnostics.Process; $p.StartInfo = $psi
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $bytes = ConvertTo-CallBytes $m $text
    try { Start-ProcessPlainStdin $p -Strict } catch { return [pscustomobject]@{ Code = 255; Out = ''; Err = $_.Exception.Message; Secs = 0; Bytes = $bytes.Length } }
    $outTask = $p.StandardOutput.ReadToEndAsync(); $errTask = $p.StandardError.ReadToEndAsync()
    # The write of the script is inside the timeout too: a child that never reads its stdin (a stalled ssh, a full pipe) would block a synchronous write for ever. The write is
    # asynchronous; the write and the child's exit share one deadline, and a child still there at it is ended.
    $timedOut = { try { $p.Kill() } catch { }; [pscustomobject]@{ Code = 255; Out = ''; Err = "timed out after $timeoutSec s"; Secs = [int]$sw.Elapsed.TotalSeconds; Bytes = $bytes.Length } }
    $writeTask = $null
    try { $writeTask = $p.StandardInput.BaseStream.WriteAsync($bytes, 0, $bytes.Length) } catch { }
    if ($writeTask) {
        $wrote = $false
        try { $wrote = $writeTask.Wait([Math]::Max(0, [int]($timeoutSec * 1000 - $sw.ElapsedMilliseconds))) } catch { $wrote = $true }     # a write that failed (the child ended) is over, not stuck
        if (-not $wrote) { $r = & $timedOut; try { [void]$writeTask.Exception } catch { }; return $r }
        try { $p.StandardInput.Close() } catch { }
    }
    if (-not $p.WaitForExit([Math]::Max(0, [int]($timeoutSec * 1000 - $sw.ElapsedMilliseconds)))) { return (& $timedOut) }
    # The child ended, but a grandchild that inherited its pipes (an ssh ProxyCommand or ProxyJump) may hold them open: neither the end of the streams nor the exit event is waited for
    # for ever (5 s each, as Invoke-BoundedProcess does); what was read until then is the answer.
    [void]$p.WaitForExit(5000)
    $err = ''; $out = ''; $open = $false
    try { if ($errTask.Wait(5000)) { $err = $errTask.Result } else { $open = $true } } catch { }
    try { if ($outTask.Wait(5000)) { $out = $outTask.Result } else { $open = $true } } catch { }
    # a stream still open: the answer cannot be read whole, so the call counts as one that did not get through (255: the callers retry or fail it as they do any lost call)
    if ($open) { return [pscustomobject]@{ Code = 255; Out = ''; Err = 'the output of the call stayed open 5 s after it ended (a process it started holds the pipe)'; Secs = [int]$sw.Elapsed.TotalSeconds; Bytes = $bytes.Length } }
    # the watchdog writes nothing (a stderr write could block its exit): its exit code says it
    if ($p.ExitCode -eq 124 -and -not $err.Trim()) { $err = 'rc: this call was ended by its watchdog (exit 124)' }
    if ($err -match 'no script on stdin') { $err = "$($err.TrimEnd())`nrc: $script:SshStallHint" }
    [pscustomobject]@{ Code = $p.ExitCode; Out = $out; Err = $err; Secs = [int]$sw.Elapsed.TotalSeconds; Bytes = $bytes.Length }
}

# Starts a process whose stdin is redirected. With a UTF-8 console input code page (chcp 65001, the system-wide UTF-8 setting) .NET gives that pipe's writer an encoding with a
# preamble, and Start writes a UTF-8 BOM into the pipe before the first byte of ours (the bootstrap's base64 would not decode). The code page is set to UTF-8 without a BOM around
# the start, and put back after; a console whose encoding has no preamble is not touched. With a preamble that cannot be removed (no console attached, a system code page of 65001) the
# bootstrap would still get the BOM: -Strict (the transport's calls) then throws and does not start the process; the other callers (stdin closed at once) start it as it is.
# Not thread-safe: the console input encoding is process-wide.
function Get-ConsoleInputEncoding { [Console]::InputEncoding }
function Set-ConsoleInputEncoding([Text.Encoding]$e) { [Console]::InputEncoding = $e }
function Start-ProcessPlainStdin([Diagnostics.Process]$p, [switch]$Strict) {
    $old = $null; $bom = $false
    try { $cur = Get-ConsoleInputEncoding; $bom = [bool]$cur.GetPreamble().Length } catch { }
    if ($bom) {
        try { Set-ConsoleInputEncoding (New-Object Text.UTF8Encoding $false); $old = $cur }
        catch { if ($Strict) { throw 'rc: the console input encoding adds a BOM and cannot be changed (no console)' } }
    }
    try { [void]$p.Start() } finally { if ($old) { try { Set-ConsoleInputEncoding $old } catch { } } }
}

# Runs a program with stdin closed and stdout and stderr captured, and waits at most $timeoutSec seconds: past it the program and everything it started is ended (taskkill /T:
# a `git push` has an ssh below it) and the answer is @{ TimedOut = $true; Code = 124 }. @{ Code; Out; Err; TimedOut }. Nothing waits for ever on the program's own idea of when to end.
function Invoke-BoundedProcess([string]$file, [string[]]$arguments, [int]$timeoutSec, [string]$workDir = '') {
    $line = ($arguments | ForEach-Object { '"' + ("$_" -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' }) -join ' '
    $psi = New-Object Diagnostics.ProcessStartInfo $file, $line
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    if ($workDir) { $psi.WorkingDirectory = $workDir }
    $p = New-Object Diagnostics.Process; $p.StartInfo = $psi
    try { Start-ProcessPlainStdin $p } catch { return @{ Code = 127; Out = ''; Err = $_.Exception.Message; TimedOut = $false } }
    $outTask = $p.StandardOutput.ReadToEndAsync(); $errTask = $p.StandardError.ReadToEndAsync()
    try { $p.StandardInput.Close() } catch { }
    $timedOut = $false
    if (-not $p.WaitForExit($timeoutSec * 1000)) {
        $timedOut = $true
        try { & taskkill.exe /PID $p.Id /T /F | Out-Null } catch { }      # (no 2>&1: for a caller under 'Stop' the first stderr line would throw out of taskkill's pipeline)
        try { $p.Kill() } catch { }
        [void]$p.WaitForExit(15000)
    } else { $p.WaitForExit() }
    $out = ''; $err = ''
    try { if ($outTask.Wait(5000)) { $out = $outTask.Result }; if ($errTask.Wait(5000)) { $err = $errTask.Result } } catch { }
    @{ Code = $(if ($timedOut) { 124 } else { $p.ExitCode }); Out = $out; Err = $err; TimedOut = $timedOut }
}

# ---- poll line: RC|state|exit|age|offset|base64|infra|peak|usage ----
# infra (7th field, may be missing): the reason when the RUNNER set exit 3 itself (runner error, stopped, preempted, no poller);
# empty = the exit code is the command's own. peak (8th, may be missing or empty): the command's peak memory in MB, once it has ended.
# usage (9th, may be missing or empty): the final tokens of the runner's usage line joined by `,` (`final=1,run_sec=184,peak_mb=1251,peak_cores=1.4,cpu_sec=171.2,...`;
# docs/transport/limits-and-usage.md, "Usage"), once the command has ended. A worker of before has no 9th field: nothing was measured.
# Usage: the tokens that are numbers, by name; the four figures the queue keeps are 0 when absent, garbled or negative (0 = not measured).
function ConvertFrom-UsageText([string]$text) {
    $u = @{}
    foreach ($t in ("$text" -split '[,\s]+')) {
        if ($t -match '^([a-z][a-z0-9_]{0,30})=(\d{1,12}(\.\d{1,6})?)$') { $u[$Matches[1]] = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture) }
    }
    $u
}
function Get-UsageFigure($usage, [string]$key) { if ($usage -is [hashtable] -and $usage.ContainsKey($key) -and $usage[$key] -gt 0) { [double]$usage[$key] } else { [double]0 } }
function Read-PollLine([string]$line) {
    $p = $line.TrimEnd().Split('|')
    if ($p.Count -lt 6 -or $p[0] -ne 'RC') { return $null }
    $usage = if ($p.Count -ge 9) { ConvertFrom-UsageText $p[8] } else { @{} }
    $peak = $(if ($p.Count -ge 8 -and $p[7].Trim() -match '^\d{1,12}$') { [long]$p[7].Trim() } else { 0 })
    # the exit field is the runner's `exit` file as the agent read it: a number, or (a damaged file, an older agent) anything. A value that is no integer is no exit code:
    # the run ends as infrastructure (exit 3) with that reason, never as a crash of the poller.
    $exit = $null; $infra = $(if ($p.Count -ge 7) { $p[6].Trim() } else { '' })
    if ($p[2].Trim() -ne '') {
        $n = 0
        if ([int]::TryParse($p[2].Trim(), [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$n)) { $exit = $n }
        else { $exit = 3; $infra = 'runner exit file unreadable' }
    }
    [pscustomobject]@{
        State = $p[1]; Exit = $exit; Age = [int]$p[3]; Offset = [long]$p[4]
        Bytes = $(if ($p[5]) { [Convert]::FromBase64String($p[5]) } else { [byte[]]@() })
        Infra = $infra
        PeakMb = $peak
        Usage = $usage
        PeakCores = (Get-UsageFigure $usage 'peak_cores'); AvgCores = (Get-UsageFigure $usage 'avg_cores'); CpuSec = (Get-UsageFigure $usage 'cpu_sec'); RunSec = (Get-UsageFigure $usage 'run_sec')
    }
}

# The run was ended by this poller's own limit (time or no progress) only when it asked for the stop AND the runner says it was stopped
# by -Stop. A command that ended on its own meanwhile keeps its exit code; a preempted or otherwise infrastructure-ended run keeps its infra.
function Test-StoppedByLimit([bool]$limited, [string]$infra) { $limited -and "$infra" -like 'stopped by -Stop*' }

# How a finished run ends for its follower, from the poll's exit code and infra field. Returns $null (keep the old reading: the exit code is the
# command's, or exit 3 with an infra reason is the infrastructure's) or @{ Code; Reason }, a result that is NOT infrastructure, so the queue never retries it:
#  - 124 with `time limit N s` or `hung: no CPU for N s (tree: ...)`: the runner's own watchdog ended the command (journal outcome `limit`);
#  - 130 with `stopped by hand`: a person ran `mq remote -Stop` (journal outcome `stopped`).
function Get-RunnerEnd($exit, [string]$infra) {
    if ($null -eq $exit) { return $null }
    if ([int]$exit -eq 124 -and "$infra" -match '^(time limit|hung: no CPU for) \d+ s') { return @{ Code = 124; Reason = "$infra" } }
    if ([int]$exit -eq 130 -and "$infra" -like 'stopped by hand*') { return @{ Code = 130; Reason = "$infra" } }
    $null
}

# ---- the sync commit, submodules included (docs/transport/sync.md, "Submodules") ----
# A submodule's files travel as a sync commit of its own (its HEAD + every change, in a temporary index), pushed to the machine's repo.git as
# refs/heads/wipsub-run/<run id>/<key of its path>, and the parent's commit names it as the gitlink: the machine never reads the submodule's URL.
# Key: the first 8 bytes (16 hex) of the SHA-1 of the path from the worktree's top, forward slashes; remote/runner.* compute the same.
function Get-SubKey([string]$rel) { (([Security.Cryptography.SHA1]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($rel)) | Select-Object -First 8 | ForEach-Object { '{0:x2}' -f $_ }) -join '') }
# The refs of ONE run (docs/transport/sync.md, "Sync"): the worktree's commit goes to refs/heads/wip-run/<run id>, a submodule's to refs/heads/wipsub-run/<run id>/<key>. The run id
# (never the worktree's name: it may hold `..`) is unique per run, so two runs of one worktree never share a ref; `wip-run/<id>` and `wipsub-run/<id>/<key>` are different
# folders of the ref tree, so a file/folder clash is not possible. The runner deletes them after its checkout; the agent's prune deletes the leftovers of a run that died.
function Get-RunRef([string]$runId) { "wip-run/$runId" }
function Get-SubRef([string]$runId, [string]$rel) { "wipsub-run/$runId/$(Get-SubKey $rel)" }
# (Get-ClassCheckout, the folder mode of a class on a machine, is in lib/job-lib.ps1: the queue's decisions use it without this library.)

# The repositories one sync covers: the worktree's top and, below it, every initialised submodule (nested ones too). @{ Dir; Rel; Subs; Skipped }:
# Rel is the path from the top ('' for the top), each sub is @{ Path (from its parent); Repo }, Skipped the gitlinks of this repository with no
# checkout here (they are not sent, and stay empty folders on the machine). Throws when an initialised submodule has no commit.
function Get-SyncRepo([string]$dir, [string]$rel) {
    $subs = @(); $skipped = @()
    $listed = (@(git -c core.quotepath=false -C $dir ls-files -s -z) -join '')
    if ($LASTEXITCODE -ne 0) { throw "git ls-files failed in '$dir': cannot list the submodules" }
    foreach ($entry in ($listed -split "`0" | Where-Object { $_ })) {
        if (-not ($entry -cmatch '^160000 [0-9a-f]{40} \d\t(.+)$')) { continue }
        $path = $Matches[1]; $full = $(if ($rel) { "$rel/$path" } else { $path })
        $sd = Join-Path $dir $path
        if (-not (Test-Path -LiteralPath (Join-Path $sd '.git'))) { $skipped += $full; continue }
        git -C $sd rev-parse --verify -q 'HEAD^{commit}' 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "submodule '$full' has no commit (or is not a usable repository): commit in it ('git -C $full commit'), or leave it uninitialised ('git submodule deinit $full')" }
        $subs += [pscustomobject]@{ Path = $path; Repo = (Get-SyncRepo $sd $full) }
    }
    [pscustomobject]@{ Dir = $dir; Rel = $rel; Subs = $subs; Skipped = $skipped }
}
function Get-SkippedSubmodules($repo) { @($repo.Skipped) + @($repo.Subs | ForEach-Object { Get-SkippedSubmodules $_.Repo }) }
# Untracked files that must not travel, in this repository and every submodule below it: @("  <path from the top> (<why>)", ...). A deny or allow glob
# matches the file's leaf, its path inside its own repository or its path from the top. `ls-files --others --exclude-standard` runs in each repository, so a
# submodule's own .gitignore applies.
function Get-SyncRefusals($repo, [string[]]$deny, [int]$maxMb, [string[]]$allow) {
    $raw = (@(git -c core.quotepath=false -C $repo.Dir ls-files --others --exclude-standard -z) -join '')
    if ($LASTEXITCODE -ne 0) { throw "git ls-files failed$(if ($repo.Rel) { " in submodule '$($repo.Rel)'" }): cannot list the untracked files" }
    $refused = @()
    foreach ($f in ($raw -split "`0" | Where-Object { $_ })) {
        $full = $(if ($repo.Rel) { "$($repo.Rel)/$f" } else { $f })
        $leaf = Split-Path $f -Leaf
        if (@($allow | Where-Object { $f -like $_ -or $full -like $_ -or $leaf -like $_ }).Count) { continue }
        $why = ''
        foreach ($p in $deny) { if ($leaf -like $p -or $f -like $p -or $full -like $p) { $why = "matches $p"; break } }
        if (-not $why) { try { $len = (Get-Item -LiteralPath (Join-Path $repo.Dir $f) -Force -ErrorAction Stop).Length; if ($len -gt ($maxMb * 1MB)) { $why = "$([int]($len / 1MB)) MB, over $maxMb MB" } } catch { } }
        if ($why) { $refused += "  $full ($why)" }
    }
    foreach ($s in $repo.Subs) { $refused += @(Get-SyncRefusals $s.Repo $deny $maxMb $allow) }
    $refused
}
# One repository's sync commit (HEAD + every uncommitted and untracked, not ignored, file, built in a temporary index: the real index, files and branch stay
# untouched), the submodules' first: each one's commit becomes the gitlink in this temporary index. $acc (an ArrayList) receives @{ Dir; Rel; Commit } for every
# repository, children before parents, the top last. Returns this repository's commit. Throws with a message when git cannot make it.
function New-SyncCommit($repo, [string]$name, $acc) {
    $kids = @{}
    foreach ($s in $repo.Subs) { $kids[$s.Path] = New-SyncCommit $s.Repo $name $acc }
    $dir = $repo.Dir
    $what = $(if ($repo.Rel) { "submodule '$($repo.Rel)'" } else { 'the worktree' })
    $index = Join-Path ([IO.Path]::GetTempPath()) ("mq-remote-index-" + [Guid]::NewGuid().ToString('N'))
    # The temporary index starts as a copy of the real one: its stat cache lets `git add -A` skip hashing every unchanged file.
    # (Starting from `read-tree HEAD` loses that and rehashes the whole tree; it is the fallback when the copy cannot be written.)
    $realIndex = (git -C $dir rev-parse --git-path index)
    if ($realIndex -and -not [IO.Path]::IsPathRooted($realIndex)) { $realIndex = Join-Path $dir $realIndex }
    $commit = $null
    foreach ($attempt in 'copy', 'read-tree') {
        $env:GIT_INDEX_FILE = $index
        try {
            Remove-Item $index -ErrorAction SilentlyContinue
            if ($attempt -eq 'copy') {
                if (-not ($realIndex -and (Test-Path $realIndex))) { continue }
                Copy-Item $realIndex $index
            } else {
                git -C $dir read-tree HEAD
                if ($LASTEXITCODE -ne 0) { throw "git read-tree HEAD failed in $what" }
            }
            $addOut = git -C $dir add -A 2>&1
            if ($LASTEXITCODE -ne 0) { if ($attempt -eq 'copy') { continue }; throw "git add -A failed in ${what}: $($addOut | Out-String)" }
            $badKid = ''
            foreach ($k in $kids.Keys) {
                git -C $dir update-index --add --cacheinfo "160000,$($kids[$k]),$k" 2>&1 | Out-Null
                if ($LASTEXITCODE -ne 0) { $badKid = $k; break }
            }
            if ($badKid) { if ($attempt -eq 'copy') { continue }; throw "git update-index failed for the submodule '$badKid' of $what" }
            $tree = (git -C $dir write-tree)
            if ($LASTEXITCODE -ne 0 -or -not $tree) { if ($attempt -eq 'copy') { continue }; throw "git write-tree failed in $what" }
            $commit = (git -C $dir -c user.name=mq-remote -c user.email=remote@localhost commit-tree $tree -p HEAD -m "remote sync of $name")
            if ($LASTEXITCODE -ne 0) { $commit = $null; if ($attempt -eq 'copy') { continue } }
            break
        } finally {
            Remove-Item Env:GIT_INDEX_FILE -ErrorAction SilentlyContinue
            Remove-Item $index -ErrorAction SilentlyContinue
        }
    }
    if (-not $commit) { throw "could not make the sync commit of $what" }
    [void]$acc.Add([pscustomobject]@{ Dir = $dir; Rel = $repo.Rel; Commit = "$commit".Trim() })
    "$commit".Trim()
}

# ---- plan (-DryRun) ----
function Format-Plan($m, [string]$worktree, [string]$commit, [string]$runId, [string[]]$command, [string]$repoId = '', [string]$owner = '', [string]$clone = '', [string]$checkout = 'shared') {
    $ref = Get-RunRef $runId
    $job = New-JobFile $m ([ordered]@{ RunId = $runId; Worktree = $worktree; Ref = $ref; Commit = $commit; Checkout = $checkout; Command = $command; RepoId = $repoId; OwnerPath = $owner; Clone = $clone })
    $start = Get-AgentScript $m 'start' ([ordered]@{ RunId = $runId; JobB64 = '<job file>'; RunnerB64 = '<runner script>' })
    $lines = @(
        "plan for machine '$($m.Name)' ($($m.Os), transport $($m.Transport), alias $($m.Alias), max jobs $($m.MaxJobs)):",
        "  1. prepare   : $(Join-RemotePath $m 'repo.git') (bare), wt, run, bin, slot, lock; reads the busy flag $(Join-RemotePath $m 'busy')",
        "  2. push      : $($commit.Substring(0, 10)) -> refs/heads/$ref via $((Get-PushUrls $m) -join '  or  ')",
        "  3. start     : run id $runId, runner detached ($(if ($m.Os -eq 'windows') { 'Win32_Process.Create' } else { 'nohup caffeinate -i bash' })), $(($start -split "`n").Count) script lines",
        "     the runner: waits for slot 1..$($m.MaxJobs), stops leftover processes under $(Join-RemotePath $m 'wt', $(if ($checkout -eq 'per-run') { "$worktree@<n>" } else { $worktree })), fetch + checkout -f ($($m.Autocrlf) autocrlf), runs the command",
        "  4. poll      : every 5 s, $(Join-RemotePath $m 'run', $runId, 'log|exit|heartbeat'); exit 3 = infrastructure",
        "  ssh call     : $((Get-CallArgs $m).File) $((Get-CallArgs $m).Args)",
        "  job file:"
    )
    $lines + ($job -split "`r?`n" | ForEach-Object { "    $_" })
}

# ---- the probe and the toolchain rule ----
# The probe's answer (`key=value` lines, docs/transport/calls.md) as a hashtable of trimmed strings.
function Read-ProbeOutput([string]$out) {
    $kv = @{}
    foreach ($l in ($out -split "`r?`n")) { if ($l -match '^(\w+)=(.*)$') { $kv[$Matches[1]] = $Matches[2].Trim() } }
    $kv
}
# The probe's `run=<run id> mem_mb=... mem_max60_mb=... peak_mb=... cores30=... run_sec=...` lines (one per live run that has a usage file) as
# @{ Id; MemMb; MemMax60Mb; PeakMb; Cores30; RunSec } (a figure that is missing or not a number is 0). Read-ProbeOutput keeps only the last such line.
function Read-ProbeRuns([string]$out) {
    @(foreach ($l in ("$out" -split "`r?`n")) {
        if ($l -notmatch '^run=(\S+)\s*(.*)$') { continue }
        $u = ConvertFrom-UsageText $Matches[2]
        [pscustomobject]@{ Id = $Matches[1]; MemMb = (Get-UsageFigure $u 'mem_mb'); MemMax60Mb = (Get-UsageFigure $u 'mem_max60_mb'); PeakMb = (Get-UsageFigure $u 'peak_mb'); Cores30 = (Get-UsageFigure $u 'cores30'); RunSec = (Get-UsageFigure $u 'run_sec') }
    })
}
# The variables of a probe call: Channel = the project's `Toolchain` (no `Channel` at all when it names none: the agent then reports no `rustc=` line and
# the controller compares nothing), and the extra items the caller asks for (`-ProbeItems msvc,xwin`: msvc is Windows', xwin macOS's; the other OS's is skipped).
function Get-ProbeVars($m, [string]$toolchain = '', [string]$items = '') {
    $v = [ordered]@{}
    if ($toolchain) { $v['Channel'] = $toolchain }
    $want = @($items -split ',' | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
    if ($m.Os -eq 'windows' -and $want -contains 'msvc') { $v['ProbeMsvc'] = 1 }
    if ($m.Os -eq 'macos' -and $want -contains 'xwin') { $v['ProbeXwin'] = 1 }
    $v
}
# The toolchain a worker must match is the project config's `Toolchain` (the cargo preset defaults it from rust-toolchain.toml). A project that
# names none is never compared: no probe line is asked for, no machine is refused for it, and no job waits on it (a job once waited for ever
# because the controller read a toolchain file a non-Rust project did not have). The id of a toolchain is the commit hash of
# `rustc +<toolchain> -Vv`: the probe's `rustc=` line on a worker, this function on the controller. '' = none named, or it does not resolve here.
function Get-ControllerToolchainId([string]$Toolchain) {
    if (-not $Toolchain) { return '' }
    $ErrorActionPreference = 'Continue'      # (a rustup warning on stderr is not a failure: `mq machine` calls this under 'Stop')
    try { "$((& rustc "+$Toolchain" -Vv 2>$null | Where-Object { $_ -like 'commit-hash:*' }) -replace 'commit-hash:\s*', '')".Trim() } catch { '' }
}
# Why a probed machine may not take a job of this project, or $null when it may. $Toolchain is the project's `Toolchain` ('' = none named: $null
# always), $ControllerId the controller's id of it, $WorkerId the probe's `rustc=` value ($null or '' = the worker has none).
# A refusal is @{ Reason; Permanent = $true }: another toolchain or none does not mend while a job waits, so the queue reports it and never waits
# for it (the queue's permanent reasons). A controller that cannot resolve the toolchain has nothing to compare: the missing one on the worker
# is still refused, a difference is not judged.
function Get-ToolchainRefusal([string]$Toolchain, [string]$ControllerId, $WorkerId) {
    if (-not $Toolchain) { return $null }
    if (-not "$WorkerId") { return @{ Reason = "toolchain '$Toolchain' missing"; Permanent = $true } }
    if ($ControllerId -and "$WorkerId" -ne $ControllerId) { return @{ Reason = "toolchain '$Toolchain' differs from the controller's"; Permanent = $true } }
    $null
}