# What the suites test\remote-local-*.test.ps1 share (dot-sourced, after `$ErrorActionPreference`): `mq remote` (lib/remote-main.ps1) and the Windows runner
# against THIS machine as its own "remote" (Transport 'local', a root of this process's own under C:\mq-test; no network, no cargo). Windows only; the macOS
# branch is covered by test/remote.test.ps1 (plan, syntax) and the test/remote-mac*.test.sh suites. The runner starts through Win32_Process.Create (session 0, no window).
# Every suite has a folder of its own (C:\mq-test\<pid>-<random>, or under MQ_TEST_ROOT) and its own packet sizes (-l) for the pings it starts: suites and
# runs at once never share a folder, and only a suite's own processes are ever found by their command line. Nothing here is a fixed shared root.
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
$remote = Join-Path $repo 'lib\remote-main.ps1'
$base = if ($env:MQ_TEST_ROOT) { $env:MQ_TEST_ROOT } else { 'C:\mq-test' }
# $mk .. $mk10 are used, one per case below.
$runTag = [Guid]::NewGuid().ToString('N').Substring(0, 6)
$root = Join-Path $base "$PID-$runTag"
# (a size that a ping of anyone else carries right now is not taken: eleven in a row, $mk .. $mk + 10; at most 50 tries, then the test stops)
$mkTries = 0
do {
    if (++$mkTries -gt 50) { throw 'no free block of 11 ping packet sizes after 50 tries (does something else flood this machine with pings?)' }
    $mk = Get-Random -Minimum 1000 -Maximum 58000
    $mkTaken = @(Get-CimInstance Win32_Process -Filter "Name='ping.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match " -l ($(($mk..($mk + 10)) -join '|')) 127\.0\.0\.1" }).Count
} while ($mkTaken -gt 0)
$mk1 = $mk + 1; $mk2 = $mk + 2; $mk3 = $mk + 3; $mk4 = $mk + 4; $mk5 = $mk + 5; $mk6 = $mk + 6; $mk7 = $mk + 7; $mk8 = $mk + 8; $mk9 = $mk + 9; $mk10 = $mk + 10
$work = New-TestRoot
. (Join-Path $repo 'lib\remote-lib.ps1')
$wtName = Get-WorktreeKey $repo        # the remote folder of this worktree: leaf name + a short hash of the path
$testStart = (Get-Date).AddSeconds(-2)
function Check([string]$what, $cond) { Add-Result ($cond -eq $true) $what }
$started = New-Object Collections.ArrayList     # Process objects this test started (a held handle keeps the pid ours): ended in the finally block
$cimStarted = New-Object Collections.ArrayList  # @{ Id; Created } of processes started through CIM: killed only when the start time still matches
$marker = "-l $mk"                           # the test's own ping processes carry this argument: only those (born after the test began) are ever killed by marker

# The folder of a run that did not clean up (older than 24 h, its owner pid gone) goes; another run's folder, alive or young, is never touched.
New-Item -ItemType Directory -Force $base | Out-Null
foreach ($d in @(Get-ChildItem $base -Directory -ErrorAction SilentlyContinue)) {
    $own = Join-Path $d.FullName '.mq-test'
    if (-not (Test-Path $own) -or ((Get-Date) - $d.CreationTime).TotalHours -lt 24) { continue }
    $ownerPid = if ((Get-Content $own -Raw -ErrorAction SilentlyContinue) -match 'pid=(\d+)') { [int]$Matches[1] } else { 0 }
    if ($ownerPid -gt 0 -and (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue)) { continue }
    Remove-Item -Recurse -Force $d.FullName -ErrorAction SilentlyContinue
}
New-Item -ItemType Directory $root | Out-Null
Set-Content "$root\.mq-test" "owned by test\remote-local-fixture.ps1`npid=$PID"
# the machines folder of this run: one machine, `local`, on this machine
$mhome = Join-Path $work 'machines-home'
Write-TestFile (Join-Path $mhome 'config.psd1') "@{ Default = 'local' }"
Write-TestFile (Join-Path $mhome 'machines\local.psd1') "@{ Alias = 'local'; Os = 'windows'; Root = '$root'; MaxJobs = 1; Transport = 'local' }"
$env:MQ_MACHINES = $mhome
$env:MQ_JOBS_DIR = Join-Path $work 'jobs'
$env:MQ_JOURNAL_DIR = Join-Path $work 'journal'      # where a run's journal entry would go (the job journal), this test's own folder
# remote.ps1 as a child with no window; output collected for the end.
$plainConfig = Join-Path $work 'plain-project.psd1'
Write-TestFile $plainConfig "@{ Name = 'machine-queue' }"      # a run from this worktree takes no class from the repository's own config (its `Checkout = 'per-run'` moves the run's folder)
function Start-Ps([string]$script, [string]$argText, [string]$cwd, [hashtable]$vars = @{}) {
    if ($cwd -eq $repo -and -not $vars.ContainsKey('MQ_PROJECT_CONFIG')) { $vars = @{ MQ_PROJECT_CONFIG = $plainConfig } + $vars }
    $psi = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', ("-NoProfile -ExecutionPolicy Bypass -File `"$script`" $argText")
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.WorkingDirectory = $cwd
    foreach ($k in $vars.Keys) { $psi.EnvironmentVariables[$k] = "$($vars[$k])" }
    $p = New-Object Diagnostics.Process; $p.StartInfo = $psi; [void]$p.Start(); [void]$started.Add($p)
    [pscustomobject]@{ P = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
}
# (cwd = this worktree unless given: remote.ps1 names the remote folder after the worktree it runs in)
function Start-Remote([string[]]$a, [string]$cwd = $repo, [hashtable]$vars = @{}) { Start-Ps $remote ('-Poll 1 ' + ($a -join ' ')) $cwd $vars }
# A process this test starts and owns (the Process object keeps its pid ours); its start in the runner's format.
function Start-Ping([int]$count = 300, [string]$extra = $marker) {
    $psi = New-Object Diagnostics.ProcessStartInfo 'ping.exe', "-n $count $extra 127.0.0.1"
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
    $p = [Diagnostics.Process]::Start($psi); [void]$started.Add($p); $p
}
# A process start as the runner and the agent write it: the FILETIME of its creation (UTC, no local conversion of our own).
function Get-StartTicks([int]$id) { [Diagnostics.Process]::GetProcessById($id).StartTime.ToFileTimeUtc() }
function Get-MarkedPings { @(Get-CimInstance Win32_Process -Filter "Name='ping.exe'" | Where-Object { $_.CommandLine -like "*$marker*" -and $_.CreationDate -ge $testStart }) }
# (shared open: the runner keeps its log open for writing)
function Read-File([string]$p) { try { $f = New-Object IO.FileStream($p, 'Open', 'Read', 'ReadWrite,Delete'); try { (New-Object IO.StreamReader($f)).ReadToEnd().Trim() } finally { $f.Dispose() } } catch { '' } }
# A bound of a minute or more only ends a hung test: beside the other suites a chain of processes takes several times its usual time, so it is at least 5 minutes.
# A shorter bound is what the check says it is.
function Get-PatientSec([int]$sec) { if ($sec -ge 60) { [Math]::Max($sec, 300) } else { $sec } }
function Wait-Remote($r, [int]$sec = 90) {
    $sec = Get-PatientSec $sec
    if (-not $r.P.WaitForExit($sec * 1000)) {
        # a hang of the test (not of the thing under test): the process is ended, and what it printed until then is kept (the reason of a hang is in it)
        try { $r.P.Kill() } catch { }
        [void]$r.P.WaitForExit(5000)
        $got = ''
        if ($r.Out.Wait(5000)) { $got += $r.Out.Result }
        if ($r.Err.Wait(1000)) { $got += $r.Err.Result }
        return @{ Code = -1; Out = "TIMEOUT after $sec s; it printed until then:`n$got" }
    }
    $r.P.WaitForExit(); @{ Code = $r.P.ExitCode; Out = $r.Out.Result + $r.Err.Result }
}
function New-RunDirWatcher { $before = @(Get-ChildItem "$root\run" -Directory -ErrorAction SilentlyContinue | ForEach-Object Name); { Get-ChildItem "$root\run" -Directory -ErrorAction SilentlyContinue | Where-Object { $before -notcontains $_.Name } | Select-Object -First 1 }.GetNewClosure() }
function Wait-Until([scriptblock]$cond, [int]$sec = 60) { $sec = Get-PatientSec $sec; $t = Get-Date; while (((Get-Date) - $t).TotalSeconds -lt $sec) { if (& $cond) { return $true }; Start-Sleep -Milliseconds 300 }; $false }
function Start-CimProcess([string]$cmdLine) {
    $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmdLine }
    [void]$cimStarted.Add(@{ Id = [int]$r.ProcessId; Created = (Get-StartTicks ([int]$r.ProcessId)) }); [int]$r.ProcessId
}
function Alive([int]$id) { [bool](Get-Process -Id $id -ErrorAction SilentlyContinue) }
function Get-Pings([string]$size) { @(Get-CimInstance Win32_Process -Filter "Name='PING.EXE'" | Where-Object { $_.CommandLine -like "*-l $size 127.0.0.1*" -and $_.CreationDate -ge $testStart }) }
# the new run's folder once its state is `running` (the process list is too slow on a busy machine to look for the ping meanwhile); '' when not in time
function Wait-Running($watch, [string]$size, [int]$sec = 90) {
    $sec = Get-PatientSec $sec; $t = Get-Date; $d = $null; $st = ''; $n = 0
    while (((Get-Date) - $t).TotalSeconds -lt $sec) {
        $d = & $watch
        if ($d) { $st = Read-File "$($d.FullName)\state"; if ($st -eq 'running') { return $d.FullName }; $n = (Get-Pings $size).Count }
        Start-Sleep -Milliseconds 300
    }
    Write-Host "     (not running in time: run folder '$($d.FullName)', state '$st', pings $n)"; ''
}

# the machine as the agent calls of the suites use it
$m = Resolve-Machine (Import-Machines $mhome) 'local'
function Get-FlagWaitCommand([string]$flag) { '"$i = 0; while (-not (Test-Path ''' + $flag + ''') -and $i -lt 6000) { Start-Sleep -Milliseconds 100; $i++ }"' }

# the prune's own words for this worktree's repository
$repoId = Get-RepoId $repo
$cloneDir = Get-CloneDir $repo
$keepB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(((Get-DesktopWorktrees $repo) -join "`n")))
function Get-PruneVars([int]$apply) { [ordered]@{ KeepB64 = $keepB64; Repo = $repoId; Clone = $cloneDir; Leased = ''; BudgetGb = 0; Apply = $apply } }
function Get-WtLine([string]$text, [string]$name) { @($text -split "`r?`n" | Where-Object { $_ -like "WT|$name|*" })[0] }
$running = { $d = & $watch; $d -and ((Get-Content "$($d.FullName)\state" -ErrorAction SilentlyContinue) -eq 'running') }      # (`$watch`: the New-RunDirWatcher of the case)

# an agent call, and a `start` with its job file, each in a process of its own
$agentCall = Join-Path $work 'agent-call.ps1'
Set-Content $agentCall (@(
    'param([string]$Action, [string]$VarsFile, [string]$OutFile, [int]$Timeout = 90)',
    '$ErrorActionPreference = ''Stop''',
    '. (Join-Path $env:MQ_TEST_REPO ''lib\remote-lib.ps1'')',
    '$m = Resolve-Machine (Import-Machines $env:MQ_MACHINES) ''local''',
    '$r = Invoke-Agent $m $Action (Import-Clixml $VarsFile) $Timeout',
    '[IO.File]::WriteAllText($OutFile, "CODE=$($r.Code)`n$($r.Out)")') -join "`n")
$b64 = { param($t) [Convert]::ToBase64String((New-Object Text.UTF8Encoding $false).GetBytes($t)) }
function New-StartVars([string]$id, [bool]$delay, [string]$ref = 'wip/none', [string]$commit = ('0' * 40)) {
    if ($delay) { $env:MQ_REMOTE_TEST_DELAY_BEFORE_PID_MS = '5000' }
    try { $jt = New-JobFile $m ([ordered]@{ RunId = $id; Worktree = "claim-$id"; Ref = $ref; Commit = $commit; Command = @('cmd', '/c', 'exit 0'); RepoId = ''; OwnerPath = ''; Clone = '' }) }
    finally { Remove-Item Env:MQ_REMOTE_TEST_DELAY_BEFORE_PID_MS -ErrorAction SilentlyContinue }
    $f = Join-Path $work "start-vars-$id.xml"
    Export-Clixml -Path $f -InputObject ([ordered]@{ RunId = $id; JobB64 = (& $b64 $jt); RunnerB64 = (& $b64 (Get-RunnerText $m)); Interactive = 0 })
    $f
}
$agentStart = Join-Path $work 'agent-start.ps1'
Set-Content $agentStart @'
param([string]$VarsFile)
$ErrorActionPreference = 'Stop'
. (Join-Path $env:MQ_TEST_REPO 'lib\remote-lib.ps1')
$m = Resolve-Machine (Import-Machines $env:MQ_MACHINES) 'local'
$r = Invoke-Agent $m 'start' (Import-Clixml $VarsFile) 90
Write-Output ("CODE=$($r.Code) OUT=$($r.Out.Trim()) ERR=$($r.Err.Trim())")
'@

# a ref the runner can fetch (wip/two-starts, $seedSha): an empty commit pushed to the test machine's repository by hand, outside the run refs the runners delete
$seed = Join-Path $work 'seed'
function Initialize-Seed {
    New-Item -ItemType Directory -Force $seed | Out-Null
    & { $ErrorActionPreference = 'Continue'      # (a native command's stderr text is not an error here)
        git init -q $seed *> $null; git -C $seed -c user.name=t -c user.email=t@t commit -q --allow-empty -m seed *> $null
        if (-not (Test-Path "$root\repo.git\HEAD")) { git init --bare -q "$root\repo.git" *> $null }
        git -C $seed push -q "$root\repo.git" HEAD:refs/heads/wip/two-starts *> $null }
    $script:seedSha = (git -C $seed rev-parse HEAD).Trim()
}

# a project config of its own (prefix, sync guard) for the cases that need one
$pc = Join-Path $work 'project.psd1'
Write-TestFile $pc "@{ Name = 'tp'; Prefix = 'zz'; SyncDenyPath = @('*secret*'); SyncMaxMb = 2 }"
$pv = @{ MQ_PROJECT_CONFIG = $pc }
function Invoke-G([string]$dir, [string[]]$a) { & git -c user.name=t -c user.email=t@t -C $dir @a | Out-Null }
function New-SubParent([string]$dir) {
    # a parent `dir` with libs/sub (files s1.txt, s2.txt) holding a nested submodule `inner` (n.txt), all committed
    New-Item -ItemType Directory -Force $dir | Out-Null
    git init -q $dir; Set-Content "$dir\p.txt" 'p1'; Invoke-G $dir @('add', '-A'); Invoke-G $dir @('commit', '-q', '-m', 'init')
    $s = "$dir\libs\sub"; New-Item -ItemType Directory -Force $s | Out-Null
    git init -q $s; Set-Content "$s\s1.txt" 's1-orig'; Set-Content "$s\s2.txt" 's2-orig'; Invoke-G $s @('add', '-A'); Invoke-G $s @('commit', '-q', '-m', 'sub')
    New-Item -ItemType Directory -Force "$s\inner" | Out-Null
    git init -q "$s\inner"; Set-Content "$s\inner\n.txt" 'n-orig'; Invoke-G "$s\inner" @('add', '-A'); Invoke-G "$s\inner" @('commit', '-q', '-m', 'inner')
    Invoke-G $s @('submodule', 'add', '-q', 'https://invalid.invalid/inner.git', 'inner'); Invoke-G $s @('commit', '-q', '-m', 'add inner')
    Invoke-G $dir @('submodule', 'add', '-q', 'https://invalid.invalid/sub.git', 'libs/sub'); Invoke-G $dir @('commit', '-q', '-m', 'add sub')
}
$okRun = @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"')

# the machine `par` (this suite's root, room for 4 runs), a scratch worktree $w28 and the runs that are held in their command or before their fetch
function Initialize-Race {
    Write-TestFile (Join-Path $mhome 'machines\par.psd1') "@{ Alias = 'par'; Os = 'windows'; Root = '$root'; MaxJobs = 4; Transport = 'local' }"
    $script:w28 = Join-Path $work 'race'; New-Item -ItemType Directory $w28 | Out-Null
    & { $ErrorActionPreference = 'Continue'; git init -q $w28 *> $null; Set-Content "$w28\a.txt" 'a'; git -C $w28 add -A *> $null; git -C $w28 -c user.name=t -c user.email=t@t commit -q -m init *> $null }
    $script:key28 = Get-WorktreeKey $w28
}
$holdScript = Join-Path $work 'hold-run.ps1'
Set-Content $holdScript @'
param([string]$Mark, [string]$Go)
$tree = (Get-Content tree.txt -Raw).Trim(); $head = (git rev-parse HEAD)
Set-Content $Mark "$tree $head"
for ($i = 0; $i -lt 1200 -and -not (Test-Path $Go); $i++) { Start-Sleep -Milliseconds 100 }
Write-Output "TREE=$tree"; Write-Output "HEAD=$head"; Write-Output ("DIR=" + (Get-Location).Path)
'@
$goOpen = Join-Path $work 'go-open'; Set-Content $goOpen 'go'
# A run started by the controller on `par` (cwd = $w28): the run folder it makes, its job file's commit and ref, and what to wait on
function Start-Held([string]$tag, [string]$go, [string[]]$extra = @(), [hashtable]$vars = @{}) {
    $mark = Join-Path $work "$tag.mark"
    $watch = New-RunDirWatcher
    $p = Start-Remote (@('-Machine', 'par') + $extra + @('--', 'powershell', '-NoProfile', '-File', "`"$holdScript`"", "`"$mark`"", "`"$go`"")) $w28 $vars
    [void](Wait-Until { $d = & $watch; $d -and (Test-Path "$($d.FullName)\job.json") } 90)
    $d = & $watch
    $job = if ($d) { Read-File "$($d.FullName)\job.json" | ConvertFrom-Json } else { $null }
    [pscustomobject]@{ P = $p; Dir = "$($d.FullName)"; Run = "$($d.Name)"; Mark = $mark; Job = $job }
}
function Get-RunState($h) { Read-File "$($h.Dir)\state" }
function Get-RunRefs { @(& git --git-dir "$root\repo.git" for-each-ref --format='%(refname)' refs/heads/wip-run refs/heads/wipsub-run 2>$null) }
$hold = @{ MQ_REMOTE_TEST_HOLD_SYNC = 1 }

# the end of a suite: every process it started and every runner of its root is ended, its folder removed
function Remove-Fixture {
    foreach ($p in $started) { try { if (-not $p.HasExited) { $p.Kill() } } catch { } }     # only Process objects this test started
    foreach ($c in $cimStarted) { try { if ((Get-Process -Id $c.Id -ErrorAction SilentlyContinue) -and (Get-StartTicks $c.Id) -eq $c.Created) { Stop-Process -Id $c.Id -Force } } catch { } }
    # Detached runners (their command line is exactly what agent.ps1 builds, with this test's own root) and the marked pings the flood
    # command started, both created after the test began. Never matched by a substring anywhere in a command line: that would hit
    # whatever shell runs this test.
    $sizes = ' -l (' + (($mk..($mk + 10)) -join '|') + ') 127\.0\.0\.1'
    $runnerLine = '^powershell\.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + [regex]::Escape("$root\run\") + '[0-9a-f-]+' + [regex]::Escape('\bin\runner.ps1') + '" -RunDir "'
    foreach ($c in @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='ping.exe'" -ErrorAction SilentlyContinue)) {
        if ($c.CreationDate -lt $testStart) { continue }
        if (($c.Name -eq 'powershell.exe' -and $c.CommandLine -match $runnerLine) -or ($c.Name -eq 'ping.exe' -and $c.CommandLine -match $sizes)) { Stop-Process -Id $c.ProcessId -Force -ErrorAction SilentlyContinue }
    }
    [void](Wait-Until { -not (@(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match $runnerLine }).Count) } 20)
    if ((Test-Path "$root\.mq-test") -and (Split-Path $root -Parent) -eq $base) { Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue }
}
