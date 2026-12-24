# The parity corpus of machine-queue itself: what the queue decides for an invented project, recorded from this code and re-run on every call. A change that moves a
# decision (a class, a placement, a limit, a command on a machine, a file format, a line the queue prints) shows as a diff against test/fixtures/parity/*.txt. A change
# that is meant to move one re-records the files (-Record) and the commit says why, per diff.
#   powershell -NoProfile -File test\parity.test.ps1                       # compare every section with the recorded files
#   powershell -NoProfile -File test\parity.test.ps1 -Only plan,scenes     # some sections (plan decisions scenes formats remote runs)
#   powershell -NoProfile -File test\parity.test.ps1 -Mutate               # the fail proof: one ranking value changed in a temp copy; the diff must name build commands and scenes
#   powershell -NoProfile -File test\parity.test.ps1 -Record               # write the recorded files again
# The fixture project is test/fixtures/parity/: project.psd1, ranking.psd1, limits.psd1, commands.psd1 and the machines folder (builder: Windows, mini: macOS; desktop is the
# dispatcher). Nothing comes from a real machine: probes are numbers in this file, every machine is fake or a dry run. No network, no admin.
# Windows only (the transport scripts it runs are PowerShell for Windows); recorded with Windows PowerShell 5.1 (the JSON text differs in 7: PowerShell 7 skips the run).
#   powershell -NoProfile -File test\parity.test.ps1 -Extract <log>        # write the recorded files from the MQPARITY lines of a saved -Record run (a run on a worker)
param([string[]]$Only = @(), [switch]$Record, [switch]$Mutate, [string]$FixtureDir = '', [string]$Extract = '')
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if (-not $FixtureDir) { $FixtureDir = Join-Path $PSScriptRoot 'fixtures\parity' }
$utf8 = New-Object Text.UTF8Encoding $false
if ($Extract) {
    $name = ''; $b64 = New-Object Text.StringBuilder; $n = 0
    foreach ($l in [IO.File]::ReadAllLines($Extract)) {
        if ($l -match '^MQPARITY-FILE (\S+)\s*$') { $name = $Matches[1]; [void]$b64.Clear() }
        elseif ($l -match '^MQPARITY-DATA (\S+)\s*$') { [void]$b64.Append($Matches[1]) }
        elseif ($l -match '^MQPARITY-END\s*$' -and $name) {
            New-Item -ItemType Directory -Force $FixtureDir | Out-Null
            [IO.File]::WriteAllBytes((Join-Path $FixtureDir $name), [Convert]::FromBase64String($b64.ToString())); $n++; $name = ''
        }
    }
    Write-Host "parity: $n recorded files written to $FixtureDir"
    exit $(if ($n) { 0 } else { 1 })
}
if ($PSVersionTable.PSVersion.Major -ne 5) { Write-Host "skip - the parity corpus is recorded with Windows PowerShell 5.1 (this is $($PSVersionTable.PSVersion))"; Write-Host 'RESULT passed=0 failed=0'; exit 0 }
if ([Environment]::OSVersion.Platform -ne 'Win32NT') { Write-Host 'skip - the parity corpus runs on Windows'; Write-Host 'RESULT passed=0 failed=0'; exit 0 }
$allSections = 'plan', 'decisions', 'scenes', 'formats', 'remote', 'runs'
$sections = if ($Only.Count) { @($Only | ForEach-Object { $_ -split ',' } | Where-Object { $_ }) } elseif ($Mutate) { @('plan', 'decisions', 'scenes') } else { $allSections }
foreach ($s in $sections) { if ($allSections -notcontains $s) { Write-Host "parity: unknown section '$s' (have: $($allSections -join ' '))"; exit 1 } }
$files = [ordered]@{ plan = 'plan.txt'; decisions = 'decisions.txt'; scenes = 'scenes.txt'; formats = 'formats.txt'; remote = 'remote-dryrun.txt'; runs = 'runs.txt' }

# ---- the environment of the code under test: nothing of this machine's own ----
foreach ($e in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'MQ_*' -or $_.Name -like 'GIT_*' })) { Remove-Item "Env:\$($e.Name)" }
Remove-Item Env:CARGO_BUILD_JOBS, Env:RUST_TEST_THREADS -ErrorAction SilentlyContinue
$failures = 0; $checks = 0
function Check([string]$what, $cond) { $script:checks++; if ($cond -eq $true) { Write-Host "ok   $what" } else { Write-Host "FAIL $what"; $script:failures++ } }

# ---- the work area: the fixture project, and a throw-away git repository for the transport's dry run ----
Add-Type -Namespace MqParity -Name Win -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)] public static extern int GetLongPathName(string s, System.Text.StringBuilder b, int n);'
function Get-MqLongPath([string]$p) { $b = New-Object Text.StringBuilder 1024; if ([MqParity.Win]::GetLongPathName($p, $b, 1024) -gt 0) { $b.ToString() } else { $p } }
function Get-MqPathRegex([string]$p) { '(?i)' + ((($p -split '[\\/]+') | Where-Object { $_ } | ForEach-Object { [regex]::Escape($_) }) -join '[\\/]+') }
$work = Join-Path (Get-MqLongPath ([IO.Path]::GetTempPath())) ('mq-parity-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory $work | Out-Null
$proj = Join-Path $work 'proj'
New-Item -ItemType Directory $proj | Out-Null
foreach ($f in 'project.psd1', 'ranking.psd1', 'limits.psd1', 'config.psd1') { Copy-Item (Join-Path $FixtureDir $f) $proj }
Copy-Item (Join-Path $FixtureDir 'machines') $proj -Recurse
$mutation = ''
$rp = Join-Path $proj 'ranking.psd1'
if ($Mutate) {
    # one ranking value: the mini's median for build 12 -> 100 s, so the builder (20 + 3) is the fastest free machine for it
    $txt = [IO.File]::ReadAllText($rp); $new = $txt.Replace("'build'       = @{ mini = @{ Run = 12;", "'build'       = @{ mini = @{ Run = 100;")
    if ($new -eq $txt) { Write-Host 'parity: -Mutate: the ranking line to change was not found'; exit 1 }
    [IO.File]::WriteAllText($rp, $new, $utf8); $mutation = 'ranking.psd1: Classes.build.mini.Run 12 -> 100'
}
$stateDir = Join-Path $work 'state'
$env:MQ_PROJECT_CONFIG = Join-Path $proj 'project.psd1'; $env:MQ_MACHINES = $proj; $env:MQ_JOBS_DIR = $stateDir
$app = Join-Path $work 'app'
New-Item -ItemType Directory $app | Out-Null
$git = { param([string[]]$a) $o = & git -c core.autocrlf=false -c user.name=t -c user.email=t@t -c init.defaultBranch=main -C $app @a 2>&1; if ($LASTEXITCODE -ne 0) { throw "git $($a -join ' ') failed: $o" }; $o }
[IO.File]::WriteAllText((Join-Path $app 'README.txt'), "the fixture app`n", $utf8)
$env:GIT_AUTHOR_DATE = '2026-01-01T00:00:00Z'; $env:GIT_COMMITTER_DATE = '2026-01-01T00:00:00Z'
[void](& $git @('init', '-q')); [void](& $git @('symbolic-ref', 'HEAD', 'refs/heads/main'))
[void](& $git @('add', '-A')); [void](& $git @('commit', '-q', '-m', 'the app'))
Remove-Item Env:GIT_AUTHOR_DATE, Env:GIT_COMMITTER_DATE
$top = "$(& git -C $app rev-parse --show-toplevel)".Trim()
$pathRes = @(
    @{ Re = (Get-MqPathRegex $app); To = '<app>' }, @{ Re = (Get-MqPathRegex $top); To = '<app>' }, @{ Re = (Get-MqPathRegex $work); To = '<work>' },
    @{ Re = (Get-MqPathRegex $root); To = '<mq>' },
    @{ Re = (Get-MqPathRegex ([IO.Path]::GetTempPath().TrimEnd('\'))); To = '<temp>' }, @{ Re = (Get-MqPathRegex (Get-MqLongPath ([IO.Path]::GetTempPath().TrimEnd('\')))); To = '<temp>' }
)
# Normalising: line ends and trailing blanks; the temp paths; the folder key of the worktree (leaf + hash of its path); every 40-hex hash; what a sync commit and its plan print
# (the commit is made now, its hash changes every call); the length of the agent script (comments change it, the decisions do not); the times a run prints.
function Format-MqText([string]$t) {
    $t = $t -replace "`r`n", "`n" -replace "`r", "`n"
    foreach ($p in $pathRes) { $t = [regex]::Replace($t, $p.Re, $p.To) }
    $t = [regex]::Replace($t, '\bapp-[0-9a-f]{8}\b', 'app-<key>')
    $t = [regex]::Replace($t, '("controller":  "|JOB_CONTROLLER='')[^"''\r\n]*', '$1<controller>')
    $t = [regex]::Replace($t, '\b[0-9a-f]{40}\b', '<sha40>')
    $t = [regex]::Replace($t, 'sync commit [0-9a-f]{10}', 'sync commit <sync10>')
    $t = [regex]::Replace($t, 'push      : [0-9a-f]{10}', 'push      : <sync10>')
    $t = [regex]::Replace($t, '\(HEAD [0-9a-f]{7,12} \+', '(HEAD <head> +')
    $t = [regex]::Replace($t, '\d+ script lines', '<n> script lines')
    $t = [regex]::Replace($t, 'synced in [\d.,]+ s, runner pid \d+', 'synced in <n> s, runner pid <pid>')
    $t = [regex]::Replace($t, '(run \d{8}-\d{6}-[0-9a-f]{4,8} on) \S+, worktree', '$1 <host>, worktree')
    $t = [regex]::Replace($t, 'command took [\d.,]+ s', 'command took <n> s')
    $t = [regex]::Replace($t, 'waited \d+ s', 'waited <n> s')
    $t = [regex]::Replace($t, ' in \d+ s, exit', ' in <n> s, exit')
    $t = [regex]::Replace($t, 'since \d\d:\d\d:\d\d', 'since <HH:mm:ss>')
    (($t -split "`n" | ForEach-Object { $_.TrimEnd() }) -join "`n").Trim("`n")
}
function ConvertTo-MqArgText([string[]]$a) { ($a | ForEach-Object { '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' }) -join ' ' }
$children = New-Object Collections.ArrayList     # Process objects started here: a held handle keeps the pid ours (killed by pid on a timeout only)
function Invoke-MqChild([string[]]$a, [string]$cwd = $app, [int]$timeoutSec = 180) {
    $psi = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', (ConvertTo-MqArgText (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $root 'bin\mq.ps1')) + $a))
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.WorkingDirectory = $cwd
    $p = [Diagnostics.Process]::Start($psi); [void]$children.Add($p)
    $so = $p.StandardOutput.ReadToEndAsync(); $se = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($timeoutSec * 1000)) { & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null; return [pscustomobject]@{ Code = -1; Out = (Format-MqText ("TIMEOUT after $timeoutSec s`n" + $so.Result)) } }
    $p.WaitForExit()
    $out = Format-MqText $so.Result
    $err = Format-MqText $se.Result
    [pscustomobject]@{ Code = $p.ExitCode; Out = $(if ($err) { "$out`nstderr: $err" } else { $out }) }
}
$sb = @{}     # file -> StringBuilder
function Add-MqSection([string]$file, [string]$id, [string[]]$lines) {
    if (-not $sb.ContainsKey($file)) { $sb[$file] = New-Object Text.StringBuilder }
    [void]$sb[$file].Append("== $id ==`n"); foreach ($l in $lines) { [void]$sb[$file].Append("$l`n") }
}
$commands = @((Import-PowerShellDataFile (Join-Path $FixtureDir 'commands.psd1')).Commands)

try {
    # ---- plan: `mq job -Plan` for every command (the class, the machines that can take it, the command as each needs it) ----
    if ($sections -contains 'plan') {
        foreach ($c in $commands) {
            $a = @('job', '-Plan') + @($c.Flags) + @('--') + @($c.Cmd)
            $r = Invoke-MqChild $a
            Add-MqSection $files.plan $c.Id (@("args: $((@($c.Flags) + @('--') + @($c.Cmd)) -join ' ')") + @($r.Out -split "`n") + @("exit: $($r.Code)"))
        }
    }

    # ---- remote: `mq remote -DryRun`: the sync commit's plan per machine (the job file, the ssh call, the paths), and the untracked-file guard ----
    if ($sections -contains 'remote') {
        $rid = '20260101-000000-0000'
        $remoteCases = @(
            @{ Id = 'cargo-test'; Pre = @(); A = @('-Machine', 'builder,mini', '--', 'cargo', 'test', '-p', 'app-core') },
            @{ Id = 'builder-only'; Pre = @(); A = @('-Machine', 'builder', '--', 'cargo', 'test', '-p', 'app-core') },
            @{ Id = 'mini-only'; Pre = @(); A = @('-Machine', 'mini', '--', 'cargo', 'xwin', 'check', '-p', 'app-core', '--target', 'x86_64-pc-windows-msvc') },
            @{ Id = 'default-machine'; Pre = @(); A = @('--', 'cargo', 'build') },
            @{ Id = 'script-test'; Pre = @(); A = @('-Machine', 'builder,mini', '--', 'powershell', '-NoProfile', '-File', 'scripts\tests\config.test.ps1') },
            @{ Id = 'shell-test'; Pre = @(); A = @('-Machine', 'builder,mini', '--', 'bash', 'test/run.sh') },
            @{ Id = 'quoting'; Pre = @(); A = @('-Machine', 'builder,mini', '--', 'powershell', '-NoProfile', '-Command', "Write-Host 'it''s a `"test`"'; exit 0") },
            @{ Id = 'switches-before-dash'; Pre = @(); A = @('-Machine', 'builder', '-Interactive', '-Limit', '60', '-Threads', '8', '-Env', 'A=1', '-Env', 'B=two words', '--', 'cargo', 'test') },
            @{ Id = 'no-command'; Pre = @(); A = @('-Machine', 'builder') },
            @{ Id = 'unknown-machine'; Pre = @(); A = @('-Machine', 'nope', '--', 'cargo', 'test') },
            @{ Id = 'bad-run-id'; Pre = @(); A = @('-Machine', 'builder', '-RunId', 'not-a-run-id', '--', 'cargo', 'test') },
            @{ Id = 'untracked-ok'; Pre = @('notes.txt'); A = @('-Machine', 'builder', '--', 'cargo', 'test') },
            @{ Id = 'untracked-deny-folder'; Pre = @('secrets\key.txt'); A = @('-Machine', 'builder', '--', 'cargo', 'test') },
            @{ Id = 'untracked-exe'; Pre = @('tool.exe', 'lib.dll', 'a.node', 'b.pdb', 'c.run', 'd.idx', 'e.dmp', 'f.etl', '.env.local'); A = @('-Machine', 'builder', '--', 'cargo', 'test') },
            @{ Id = 'untracked-allowed'; Pre = @('tool.exe'); A = @('-Machine', 'builder', '-AllowUntracked', '*.exe', '--', 'cargo', 'test') }
        )
        foreach ($rc in $remoteCases) {
            foreach ($f in $rc.Pre) { $fp = Join-Path $app $f; New-Item -ItemType Directory -Force (Split-Path $fp) | Out-Null; [IO.File]::WriteAllText($fp, 'x') }
            $r = Invoke-MqChild (@('remote', '-DryRun', '-RunId', $rid) + $rc.A)
            foreach ($f in $rc.Pre) { Remove-Item -Recurse -Force (Join-Path $app (($f -split '[\\/]')[0])) -ErrorAction SilentlyContinue }
            Add-MqSection $files.remote $rc.Id (@("args: -DryRun -RunId $rid $($rc.A -join ' ')") + @($r.Out -split "`n") + @("exit: $($r.Code)"))
        }
    }

    # the libraries of the code under test, for the sections that call its functions
    $needLibs = @($sections | Where-Object { $_ -in 'decisions', 'scenes', 'formats' }).Count -gt 0
    if ($needLibs) {
        foreach ($l in 'config', 'machines', 'remote-lib', 'job-lib', 'job-limits', 'job-queue', 'job-journal') { . (Join-Path $root "lib\$l.ps1") }
        # the project config and the ranking the way `mq job` reads them; the machines with the project's MachineDefaults
        $project = Get-ProjectConfig -Path (Join-Path $proj 'project.psd1') -Dir $app
        $ranking0 = Import-Ranking $project.Ranking $project
        $mcfg = Get-MachinesConfig $proj -Defaults $project.MachineDefaults
        $script:MqNow = [datetime]::SpecifyKind([datetime]'2026-06-01T12:00:00', [DateTimeKind]::Utc)
        $nowT = $script:MqNow.Ticks
        $script:MqMachines = @((Resolve-Machine $mcfg 'builder'), (Resolve-Machine $mcfg 'mini'), (New-DispatcherMachine $ranking0 $app))
        $ranking = Expand-RankingForMachines $ranking0 $script:MqMachines
        $limits = Import-JobLimits $project.Limits
    }

    # ---- the fake machines of a scene: probes with fixed numbers, leases with fixed reservations, tickets with a fixed age ----
    function New-MqProbe([string]$name, [hashtable]$o) {
        $p = [ordered]@{ Ok = $true; Rustc = 'R'; FreeGb = '100'; MemFreeGb = $(if ($name -eq 'builder') { '26' } else { '20' }); CpuPct = '5'; Busy = 'none'; Ac = 'yes'; Runners = ''; Heavy = ''; Host = $name; MemTotalGb = ''; Cpus = ''; ProbeStart = ($nowT - 50000000L) }
        foreach ($k in $o.Keys) { $p[$k] = $o[$k] }
        if (-not $p.Ok -and -not $o.ContainsKey('Error')) { $p['Error'] = 'fake: down' }
        [pscustomobject]$p
    }
    function New-MqLease([string]$class, [string]$wt, $mem, $thr, [bool]$excl, [int]$agoSec = 600) { [pscustomobject]@{ memGb = $mem; threads = $thr; exclusive = $excl; admitted = ($nowT - [long]($agoSec * 10000000)); class = $class; worktree = $wt } }
    function New-MqDown([int]$secs) { @{ Ok = $false; Time = ($nowT - 50000000L); DownSince = ($nowT - [long]($secs * 10000000)) } }
    function New-MqTicket([string]$id, [string]$class, [string]$wt, [int]$waitSec, [string]$only = '', [string[]]$pinned = @(), [string[]]$exclude = @()) {
        [pscustomobject]@{ Id = $id; Time = ($nowT - [long]($waitSec * 10000000)); Worktree = $wt; Class = $class; Group = ''; Only = $only; Pinned = @($pinned); Exclude = @($exclude); Running = $false; Turn = 0 }
    }
    if ($needLibs) {
        $smallLeases = { 1..4 | ForEach-Object { New-MqLease 'portable' "wt$_" 1 1 $false } }
        $scenes = @(
            @{ Name = 'idle' },
            @{ Name = 'mini-drain'; Probe = @{ mini = @{ Busy = 'drain' } } },
            @{ Name = 'busy-until-expired'; Probe = @{ mini = @{ Busy = 'now until=2026-06-01T11:00:00Z' } } },
            @{ Name = 'busy-until-future'; Probe = @{ mini = @{ Busy = 'drain until=2026-06-01T13:00:00Z' } } },
            @{ Name = 'cpu-busy'; Probe = @{ mini = @{ CpuPct = '85' }; builder = @{ CpuPct = '40' } } },
            @{ Name = 'mini-heavy-run'; Probe = @{ mini = @{ Heavy = '1' } } },
            @{ Name = 'builder-battery-toolchain'; Probe = @{ builder = @{ Ac = 'no' }; mini = @{ Rustc = 'OTHER' } } },
            @{ Name = 'mini-disk-low'; Probe = @{ mini = @{ FreeGb = '10' } } },
            @{ Name = 'mini-mem-tight'; Probe = @{ mini = @{ MemFreeGb = '4.5' } } },
            @{ Name = 'builder-mem-tight'; Probe = @{ builder = @{ MemFreeGb = '10' } } },
            @{ Name = 'builder-foreign-load'; Probe = @{ builder = @{ MemFreeGb = '8' } } },
            @{ Name = 'thread-tight'; Leases = @{ builder = @((New-MqLease 'test' 'wt1' 6 16 $false), (New-MqLease 'test' 'wt2' 6 15 $false)) } },
            @{ Name = 'max-jobs'; Leases = @{ builder = @(& $smallLeases) }; Probe = @{ builder = @{ MemFreeGb = '28' } } },
            @{ Name = 'one-small-lease'; Leases = @{ builder = @((New-MqLease 'portable' 'wt1' 2 8 $false)) }; Probe = @{ builder = @{ MemFreeGb = '24' } } },
            @{ Name = 'exclusive-lease'; Leases = @{ builder = @((New-MqLease 'gate' 'wt1' 32 32 $true)) }; Probe = @{ builder = @{ MemFreeGb = '2' } } },
            @{ Name = 'ramping'; Leases = @{ builder = @((New-MqLease 'test' 'wt1' 6 16 $false 30)) }; Probe = @{ builder = @{ MemFreeGb = '26' } } },
            @{ Name = 'old-leases'; Leases = @{ builder = @(([pscustomobject]@{ class = 'gate'; worktree = 'wt1'; admitted = ($nowT - 6000000000L) })); mini = @(([pscustomobject]@{ class = 'build'; worktree = 'wt2'; admitted = ($nowT - 6000000000L) })) } },
            @{ Name = 'orphan-runs'; Probe = @{ builder = @{ Runners = '2'; CpuPct = '50' } } },
            @{ Name = 'foreign-cpu'; Leases = @{ builder = @((New-MqLease 'build' 'wt1' 4 16 $false)) }; Probe = @{ builder = @{ CpuPct = '90'; MemFreeGb = '24' } } },
            @{ Name = 'same-worktree'; Leases = @{ mini = @((New-MqLease 'build' 'wtA' 3 6 $false)) } },
            @{ Name = 'hold'; Leases = @{ builder = @((New-MqLease 'portable' 'wt1' 2 8 $false)) }; Probe = @{ builder = @{ MemFreeGb = '24' } }; Tickets = @((New-MqTicket 'older-gate' 'gate' 'wtG' 300)) },
            @{ Name = 'hold-too-young'; Leases = @{ builder = @((New-MqLease 'portable' 'wt1' 2 8 $false)) }; Probe = @{ builder = @{ MemFreeGb = '24' } }; Tickets = @((New-MqTicket 'young-gate' 'gate' 'wtG' 60)) },
            @{ Name = 'hold-never-fits'; Leases = @{ builder = @((New-MqLease 'portable' 'wt1' 2 8 $false)) }; Probe = @{ builder = @{ MemFreeGb = '8' } }; Tickets = @((New-MqTicket 'older-gate' 'gate' 'wtG' 300)) },
            @{ Name = 'hold-three-tickets'; Leases = @{ builder = @((New-MqLease 'portable' 'wt1' 2 8 $false)) }; Probe = @{ builder = @{ MemFreeGb = '24' } }; Tickets = @((New-MqTicket 'older-gate' 'gate' 'wtG' 300), (New-MqTicket 'older-timing' 'timing' 'wtT' 200), (New-MqTicket 'older-window' 'window' 'wtD' 400)) },
            @{ Name = 'down-long'; Probe = @{ builder = (New-MqDown 300); mini = (New-MqDown 300) } },
            @{ Name = 'down-short'; Probe = @{ builder = (New-MqDown 60); mini = (New-MqDown 60) } },
            @{ Name = 'down-mini-only'; Probe = @{ mini = (New-MqDown 300) } },
            @{ Name = 'only-desktop'; Only = 'desktop' },
            @{ Name = 'pinned-mini'; Pinned = @('mini') },
            @{ Name = 'pinned-builder-and-mini'; Pinned = @('builder', 'mini') },
            @{ Name = 'excluded-mini'; Exclude = @('mini') },
            @{ Name = 'excluded-builder-mini'; Exclude = @('builder', 'mini') },
            @{ Name = 'unknown-capacity'; Machine = @{ builder = @{ Alias = 'builder'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 4; KeepFreeGb = 6; TestThreads = 16 }; mini = @{ Alias = 'mini'; Os = 'macos'; Root = '~/mq'; MaxJobs = 3 } } },
            @{ Name = 'capacity-from-probe'; Machine = @{ builder = @{ Alias = 'builder'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 4; TestThreads = 16 }; mini = @{ Alias = 'mini'; Os = 'macos'; Root = '~/mq'; MaxJobs = 3 } }; Probe = @{ builder = @{ MemTotalGb = '64'; Cpus = '16' }; mini = @{ MemTotalGb = '16'; Cpus = '8' } } }
        )
    }
    # JSON of one value on one line: null is `null`; Windows PowerShell 5.1 escapes the characters < > & ' (as a backslash, u and four hex digits): shown as themselves
    function ConvertTo-MqJson($o) {
        if ($null -eq $o) { return 'null' }
        $j = ConvertTo-Json $o -Compress -Depth 8
        foreach ($e in @(@('003c', '<'), @('003e', '>'), @('0026', '&'), @('0027', "'"))) { $j = $j.Replace(('\' + 'u' + $e[0]), $e[1]) }
        $j
    }
    function Format-MqNum($v) { if ($null -eq $v) { '-' } else { Format-Gb ([double]$v) } }
    function Format-MqRoom($r) { "jobs=$($r.Jobs)/$($r.Cap) mem=$(Format-MqNum $r.MemGb) threads=$(if ($null -eq $r.Threads) { '-' } else { "$($r.Threads)/$($r.ThreadLimit)" }) exclusive=$($r.Exclusive) orphans=$($r.Orphans) known=$($r.Known) memFree=$(Format-MqNum $r.MemFreeGb) emptyMem=$(Format-MqNum $r.EmptyMemGb) emptyThreads=$(if ($null -eq $r.EmptyThreads) { '-' } else { $r.EmptyThreads })" }
    # The state of every machine of a scene as the queue loop works it out (lib/job-queue.ps1 Invoke-JobQueue): free, room, reachable, worktrees.
    function Get-MqSceneStates($scene) {
        $fb = [int]$ranking.FallbackSeconds
        $rows = @()
        foreach ($m in $script:MqMachines) {
            $name = $m.Name; $mm = $m
            if ($scene.Machine -and $scene.Machine.ContainsKey($name)) { $mm = Resolve-Machine @{ Default = $name; Machines = @{ $name = $scene.Machine[$name] } } $name }
            $leases = @(); if ($scene.Leases -and $scene.Leases.ContainsKey($name)) { $leases = @($scene.Leases[$name]) }
            $po = @{}; if ($scene.Probe -and $scene.Probe.ContainsKey($name)) { $po = $scene.Probe[$name] }
            $probe = if ($name -eq 'desktop') { [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = ''; MemFreeGb = ''; CpuPct = ''; Busy = 'none'; Ac = 'yes'; Runners = ''; Heavy = ''; Host = 'desktop' } } else { New-MqProbe $name $po }
            $f = Get-MachineFree $probe 'R' $leases.Count $ranking $script:MqNow
            $room = Get-MachineRoom $probe $leases $mm $ranking @()
            $reach = Test-MachineReachable $probe $nowT $fb 0
            $down = if (-not $probe.Ok) { [long]$probe.DownSince } else { [long]0 }
            $rows += [pscustomobject]@{ Name = $name; Free = $f.Free; FreeReason = $f.Reason; FreeSlots = [Math]::Max(0, [int]$room.Cap - [int]$room.Jobs); Reachable = $reach; Worktrees = @($leases | ForEach-Object { $_.worktree }); Machine = $mm; Room = $room; Probe = $probe; Down = $down }
        }
        $rows
    }
    # What the queue decides for one ticket of $class in the scene: assignment, why it waits, the holds, then the journal's placement and the attempt's parameters.
    function Get-MqDecision($scene, [string]$class, $rows, [string[]]$cmd = @()) {
        $names = @($rows | ForEach-Object { $_.Name })
        $pin = @($scene.Pinned | Where-Object { $_ }); $exc = @($scene.Exclude | Where-Object { $_ })
        $t = New-MqTicket 'ticket-under-test' $class 'wtA' 0 "$($scene.Only)" $pin $exc
        $tickets = @(@($scene.Tickets) | Where-Object { $_ }) + @($t)
        $states = @($rows | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Free = $_.Free; FreeSlots = $_.FreeSlots; Reachable = $_.Reachable; Worktrees = $_.Worktrees; Machine = $_.Machine; Room = $_.Room } })
        $why = @{}; foreach ($r in $rows) { $why[$r.Name] = $r.FreeReason }
        $down = @{}; foreach ($r in $rows) { if ($r.Down -gt 0) { $down[$r.Name] = $r.Down } }
        $res = Get-Assignments $tickets $states $ranking $names $script:MqNow
        # F4: the same round worked out only as far as this ticket (-StopAfter) answers the same for it: its machine, its reasons, and the holds that are its own or an earlier ticket's
        $stop = Get-Assignments $tickets $states $ranking $names $script:MqNow $null $null '' 'ticket-under-test'
        $sameStop = ("$($stop.Assign['ticket-under-test'])" -eq "$($res.Assign['ticket-under-test'])") -and ((ConvertTo-MqJson $stop.Why['ticket-under-test']) -eq (ConvertTo-MqJson $res.Why['ticket-under-test']))
        foreach ($k in @($stop.Hold.Keys)) { if (-not $res.Hold.ContainsKey($k) -or "$($res.Hold[$k].Id)" -ne "$($stop.Hold[$k].Id)") { $sameStop = $false } }
        foreach ($k in @($res.Hold.Keys)) { if ("$($res.Hold[$k].Id)" -eq 'ticket-under-test' -and (-not $stop.Hold.ContainsKey($k) -or "$($stop.Hold[$k].Id)" -ne 'ticket-under-test')) { $sameStop = $false } }
        $script:StopRounds++; if (-not $sameStop) { $script:StopDiff += "$($scene.Name)/$class" }
        $mine = $res.Assign['ticket-under-test']
        $why2 = @{}; foreach ($k in $why.Keys) { $why2[$k] = $why[$k] }
        $mw = $res.Why['ticket-under-test']; if ($mw) { foreach ($k in $mw.Keys) { if (-not "$($why2[$k])") { $why2[$k] = $mw[$k] } } }
        $capable = @(Get-CapableMachines $class $names $ranking $exc "$($scene.Only)" $pin)
        $lines = @("capable: $($capable -join ',')")
        $others = @($res.Assign.Keys | Where-Object { $_ -ne 'ticket-under-test' } | Sort-Object | ForEach-Object { "$_=$($res.Assign[$_])" })
        if ($others.Count) { $lines += "other tickets assigned: $($others -join ' ')" }
        $holds = @($res.Hold.Keys | Sort-Object | ForEach-Object { "$_ held for $($res.Hold[$_].Id) ($($res.Hold[$_].Class))" })
        if ($holds.Count) { $lines += "holds: $($holds -join '; ')" }
        if (-not $mine) {
            $lines += 'assign: none (waits)'
            $lines += 'why: ' + ((@($why2.Keys | Where-Object { $capable -contains $_ } | Sort-Object | ForEach-Object { "$_=$(Get-ShortWhy $why2[$_])" })) -join '; ')
            return $lines
        }
        $row = $rows | Where-Object { $_.Name -eq $mine }
        $need = Get-JobNeed $class $row.Machine $ranking $row.Room.Capacity
        $p = Get-PlacementReason $class $mine $states $why2 $ranking "$($scene.Only)" $pin $down $need $row.Room
        $lines += "assign: $mine"
        $lines += 'placement: ' + (ConvertTo-MqJson $p)
        $te = Get-JobThreadEnv $need $row.Machine $ranking
        $env2 = Get-AttemptEnv $class $mine $row.Machine $ranking
        # a run on the dispatcher gets Get-DispatcherLimit (the larger of the class row and the ranking's formula), a worker's run Get-ClassLimit (Invoke-JobAttempt of lib\job-main.ps1)
$lim = if ([bool](Get-MachineProp $row.Machine 'IsDispatcher')) { Get-DispatcherLimit $class $mine $ranking $limits $cmd } else { Get-ClassLimit $class $mine $ranking $limits $cmd }
$lines += "attempt: limit=$lim lost=$(Get-AttemptLost $class $mine $ranking) interactive=$(Get-AttemptInteractive $class $mine $ranking) fallback=$(Test-FallbackEntry $class $mine $ranking)"
        $lines += "threads: $(@($te.Keys | ForEach-Object { "$_=$($te[$_])" }) -join ' ') env: $(@($env2.Keys | ForEach-Object { "$_=$($env2[$_])" }) -join ' ')"
        $lines
    }

    $classNames = if ($needLibs) { @($ranking.Classes.Keys | Sort-Object) } else { @() }
    $script:StopRounds = 0; $script:StopDiff = @()
    # ---- scenes: every class in every scene ----
    if ($sections -contains 'scenes') {
        foreach ($s in $scenes) {
            $rows = Get-MqSceneStates $s
            Add-MqSection $files.scenes "$($s.Name)/machines" @($rows | ForEach-Object { "$($_.Name): free=$($_.Free) reason=[$($_.FreeReason)] reachable=$($_.Reachable) worktrees=$(@($_.Worktrees) -join ',') room: $(Format-MqRoom $_.Room)" })
            foreach ($c in $classNames) { Add-MqSection $files.scenes "$($s.Name)/$c" (Get-MqDecision $s $c $rows) }
        }
    }

    # ---- decisions: the class of every command, and where it goes with every machine free ----
    if ($sections -contains 'decisions') {
        $idle = Get-MqSceneStates @{ Name = 'idle' }
        foreach ($c in $commands) {
            $cmd = @($c.Cmd | ForEach-Object { "$_" }); $flags = @($c.Flags)
            $lines = @()
            try {
                $ci = [Array]::IndexOf($flags, '-Class')
                $info = Resolve-JobInfo $cmd $ranking $(if ($ci -ge 0) { $flags[$ci + 1] } else { '' })
                $class = $info.Class
                if (-not $class) { Add-MqSection $files.decisions $c.Id @("args: $((@($flags) + @('--') + @($cmd)) -join ' ')", 'class: none (-Class needed)'); continue }
                if (-not $ranking.Classes.ContainsKey($class)) { Add-MqSection $files.decisions $c.Id @("args: $((@($flags) + @('--') + @($cmd)) -join ' ')", "class: $class (unknown: mq job stops here)"); continue }
                $mi = [Array]::IndexOf($flags, '-Machine')
                $scene = @{ Name = 'idle'; Only = $(if ($flags -contains '-Local') { 'desktop' } else { '' }); Pinned = @($(if ($mi -ge 0) { $flags[$mi + 1] -split ',' })) }
                $lines += "class: $class ($($info.Reason)) source=$($info.Source) force=$($info.Force)"
                $d = @(Get-MqDecision $scene $class $idle $cmd)
                $lines += $d
                $m = ($d | Where-Object { $_ -like 'assign: *' } | Select-Object -First 1)
                if ($m -and $m -ne 'assign: none (waits)') {
                    $mn = $m.Substring(8); $row = $idle | Where-Object { $_.Name -eq $mn }
                    $lines += "command on ${mn}: $((Convert-CommandForMachine $cmd $row.Machine $class $false $false $ranking) -join ' ')"
                }
            } catch { $lines += "ERROR: $($_.Exception.Message)" }
            Add-MqSection $files.decisions $c.Id (@("args: $((@($flags) + @('--') + @($cmd)) -join ' ')") + $lines)
        }
    }
    # F4: every round above was also worked out with -StopAfter the ticket under test: the same answer for that ticket
    if ($script:StopRounds -gt 0) { Check "stop-after: Get-Assignments -StopAfter gives the ticket the same machine, reasons and holds as the full round in all $($script:StopRounds) scene and decision rounds$(if ($script:StopDiff.Count) { ' (differs: ' + (($script:StopDiff | Select-Object -First 5) -join ', ') + ')' })" ($script:StopDiff.Count -eq 0) }

    # ---- formats: the files the queue writes: ticket, lease (held and closed), probe cache, journal entry ----
    # (looked up by the lower-cased key name: a hashtable's keys are not case-sensitive, a ticket says `Id` and a journal entry `id`)
    $stableKeys = @{ id = '<id>'; ticket = '<id>'; parent = '<id>'; pid = '<pid>'; pidstart = '<ms>'; requested = '<ms>'; started = '<ms>'; ended = '<ms>'; updated = '<ms>'; time = '<ticks>'; start = '<ticks>'; admitted = '<ticks>'; closed = '<ticks>'; since = '<time>'; downsince = '<ticks>'; probestart = '<ticks>'; peakmemmb = '<mb>' }
    function ConvertTo-MqStable($o) {
        if ($null -eq $o) { return $null }
        if ($o -is [pscustomobject] -or $o -is [Collections.IDictionary]) {
            $r = [ordered]@{}
            $props = if ($o -is [Collections.IDictionary]) { @($o.Keys | ForEach-Object { [pscustomobject]@{ Name = $_; Value = $o[$_] } }) } else { @($o.PSObject.Properties) }
            foreach ($p in $props) {
                if ($stableKeys.ContainsKey($p.Name.ToLowerInvariant()) -and $null -ne $p.Value -and "$($p.Value)" -ne '' -and "$($p.Value)" -ne '0') { $r[$p.Name] = $stableKeys[$p.Name.ToLowerInvariant()] }
                else { $r[$p.Name] = ConvertTo-MqStable $p.Value }
            }
            return $r
        }
        if ($o -is [Collections.IEnumerable] -and $o -isnot [string]) { $l = New-Object Collections.ArrayList; foreach ($x in $o) { [void]$l.Add((ConvertTo-MqStable $x)) }; return ,$l }
        $o
    }
    function Format-MqEntry($e) {
        $s = ConvertTo-MqStable $e
        @($s.Keys | ForEach-Object { "  $($_): $(ConvertTo-MqJson $s[$_])" })
    }
    if ($sections -contains 'formats') {
        $fdir = Join-Path $work 'formats-state'; Initialize-JobsDir $fdir
        $env:MQ_JOURNAL_DIR = Join-Path $work 'formats-journal'
        $t1 = New-Ticket $fdir @{ Worktree = 'wtA'; Class = 'test'; Group = ''; Only = ''; Pinned = @('builder'); Command = @('cargo', 'test', '-p', 'app-core') }
        $t2 = New-Ticket $fdir @{ Worktree = 'wtA'; Class = 'gate'; Group = 'gate-1'; Only = 'desktop'; Pinned = @(); Command = @('powershell', '-File', 'scripts\check-all.ps1') }
        Add-MqSection $files.formats 'ticket' @('queue\<id>.json, keys in file order, volatile values replaced:', "  first : $(ConvertTo-MqJson (ConvertTo-MqStable (Get-Content (Join-Path $fdir "queue\$($t1.Id).json") -Raw | ConvertFrom-Json)))", "  second: $(ConvertTo-MqJson (ConvertTo-MqStable (Get-Content (Join-Path $fdir "queue\$($t2.Id).json") -Raw | ConvertFrom-Json)))")
        $info = [ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); ticket = $t1.Id; worktree = 'wtA'; class = 'test'; command = 'cargo test -p app-core'; since = (Get-Date).ToString('s'); slot = 0; memGb = 6.0; threads = 16; exclusive = $false; admitted = [DateTime]::UtcNow.Ticks }
        $lease = Open-Lease $fdir 'builder' 4 $info
        $lp = Get-LeasePath $fdir 'builder' 1
        $held = (New-Object IO.StreamReader((New-Object IO.FileStream $lp, 'Open', 'Read', 'ReadWrite'))).ReadToEnd()
        $heldNames = (Get-ChildItem (Join-Path $fdir 'lease') | ForEach-Object Name | Sort-Object) -join ' '
        Close-Lease $lease
        $closed = [IO.File]::ReadAllText($lp)
        Add-MqSection $files.formats 'lease' @("lease\<machine>-<slot>.lease while held: $(ConvertTo-MqJson (ConvertTo-MqStable ($held | ConvertFrom-Json)))", "after Close-Lease (adds closed): $(ConvertTo-MqJson (ConvertTo-MqStable ($closed | ConvertFrom-Json)))", "files in lease\: $heldNames")
        $clock = { [DateTime]::SpecifyKind([datetime]'2026-06-01T12:00:00', [DateTimeKind]::Utc) }
        $okFn = { param($m) [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = '100'; MemFreeGb = '26'; CpuPct = '5'; Busy = 'none'; Ac = 'yes'; Runners = '1'; Heavy = ''; Host = 'builder'; MemTotalGb = '32'; Cpus = '32' } }
        $downFn = { param($m) [pscustomobject]@{ Ok = $false; Error = 'exit 255 timed out' } }
        $pm = $script:MqMachines[0]
        [void](Get-ProbeCached $fdir $pm $ranking $okFn $clock)
        $probeFile = { @(Get-ChildItem $fdir -Filter 'probe-builder*.json' | Where-Object { $_.Name -match '^probe-builder(-[0-9a-f]{8})?\.json$' })[0].FullName }     # (probe-<m>-<8 hex>.json)
        $okText = [IO.File]::ReadAllText((& $probeFile))
        Remove-Item (& $probeFile)
        [void](Get-ProbeCached $fdir $pm $ranking $downFn $clock)
        $downText = [IO.File]::ReadAllText((& $probeFile))
        Add-MqSection $files.formats 'probe-cache' @('probe-<machine>.json with a fixed clock (2026-06-01T12:00:00Z), verbatim:', "  reachable: $okText", "  failed   : $downText")
        # the journal entry of one job as the queue's hooks write it (a fail-first run that was placed on the builder and failed)
        $je = New-JournalEntry @{ Id = 'ticket-1'; Class = 'test'; Command = @('cargo', 'test'); Project = 'app'; Worktree = 'app'; Expect = 'fail' }
        $queued = Format-MqEntry (Get-Content (Join-Path $env:MQ_JOURNAL_DIR 'ticket-1.json') -Raw | ConvertFrom-Json)
        Set-JournalWait $je ([ordered]@{ position = 1; of = 2; machines = @([ordered]@{ machine = 'builder'; why = 'busy flag' }) })
        $waiting = Format-MqEntry (Get-Content (Join-Path $env:MQ_JOURNAL_DIR 'ticket-1.json') -Raw | ConvertFrom-Json)
        Set-JournalPlacement $je ([ordered]@{ kind = 'fastest'; machine = 'builder'; preferred = 'builder'; reason = 'fastest free'; skipped = @() })
        Add-JournalAttempt $je 'builder' '20260101-000000-0000' 'C:\t\builder-20260101-000000-0000.log' @('20260101-000000-0000') 16
        Complete-JournalEntry $je 1 'failed' '' 512
        $done = Format-MqEntry (Get-Content (Join-Path $env:MQ_JOURNAL_DIR 'ticket-1.json') -Raw | ConvertFrom-Json)
        Add-MqSection $files.formats 'journal-entry' (@('queued (New-JournalEntry, Expect fail):') + $queued + @('waiting (Set-JournalWait):') + $waiting + @('finished (placement, attempt with run id and threads, exit 1, peak 512 MB):') + $done)
        Remove-Item Env:MQ_JOURNAL_DIR
    }

    # ---- runs: the real queue loop with fake machines (`mq job -Fake <dir>`): the lines it prints, the journal entry it writes, the threads the child got ----
    if ($sections -contains 'runs') {
        $fakeWorkers = [ordered]@{
            builder = "@{ Transport = 'fake'; Alias = 'fake'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 4; KeepFreeGb = 6; TestThreads = 16; MemGb = 32; Threads = 32 }"
            mini    = "@{ Transport = 'fake'; Alias = 'fake'; Os = 'macos'; Root = '~/mq'; MaxJobs = 3; KeepFreeGb = 2; MemGb = 24; Threads = 12 }"
        }
        $base = @{ Rustc = 'FAKE'; FreeGb = 100; MemFreeGb = 26; CpuPct = 5; Ac = 'yes'; MemTotalGb = 32; Cpus = 32 }
        $runCases = @(
            @{ Id = 'build-idle'; Flags = @('-Class', 'build') },
            @{ Id = 'build-mini-drain'; Flags = @('-Class', 'build'); Busy = @{ mini = 'drain' } },
            @{ Id = 'build-mini-mem-tight'; Flags = @('-Class', 'build'); Probe = @{ mini = @{ MemFreeGb = 4.5 } } },
            @{ Id = 'test-idle'; Flags = @('-Class', 'test') },
            @{ Id = 'portable-idle'; Flags = @('-Class', 'portable') },
            @{ Id = 'shell-test-idle'; Flags = @('-Class', 'shell-test') },
            @{ Id = 'gate-idle'; Flags = @('-Class', 'gate') },
            @{ Id = 'timing-idle'; Flags = @('-Class', 'timing') },
            @{ Id = 'pinned-builder'; Flags = @('-Class', 'build', '-Machine', 'builder') },
            @{ Id = 'owner-local'; Flags = @('-Class', 'test', '-Local') },
            @{ Id = 'desktop-only-first'; Flags = @('-Class', 'desktop-only') },
            @{ Id = 'fail-first-fails'; Flags = @('-Class', 'test', '-FailFirst'); Exit = 1 },
            @{ Id = 'fail-first-passes'; Flags = @('-Class', 'test', '-FailFirst'); Exit = 0 },
            @{ Id = 'plain-failure'; Flags = @('-Class', 'test'); Exit = 1 },
            @{ Id = 'exit-3-is-a-result'; Flags = @('-Class', 'test'); Exit = 3 },
            @{ Id = 'time-limit'; Flags = @('-Class', 'test', '-Limit', '1'); Exit = 0; Sleep = 30 }
        )
        foreach ($rc in $runCases) {
            $fake = Join-Path $work "fake-$($rc.Id)"
            foreach ($d in 'state', 'probe', 'busy', 'drop', 'slotwait', 'machines') { New-Item -ItemType Directory -Force (Join-Path $fake $d) | Out-Null }
            # the fake root of `mq job -Fake` (the header of lib\job-selftest.ps1): one machine file per worker, and the fixture project (its paths are relative to project.psd1)
            foreach ($fm in $fakeWorkers.Keys) { [IO.File]::WriteAllText((Join-Path $fake "machines\$fm.psd1"), $fakeWorkers[$fm], $utf8) }
            foreach ($f in 'project.psd1', 'ranking.psd1', 'limits.psd1') { Copy-Item (Join-Path $proj $f) $fake }
            foreach ($m in 'builder', 'mini', 'desktop') {
                $p = [ordered]@{}; foreach ($k in $base.Keys) { $p[$k] = $base[$k] }
                if ($rc.Probe -and $rc.Probe.ContainsKey($m)) { foreach ($k in $rc.Probe[$m].Keys) { $p[$k] = $rc.Probe[$m][$k] } }
                [IO.File]::WriteAllText((Join-Path $fake "probe\$m.json"), (ConvertTo-Json $p -Compress))
            }
            if ($rc.Busy) { foreach ($m in $rc.Busy.Keys) { [IO.File]::WriteAllText((Join-Path $fake "busy\$m"), $rc.Busy[$m]) } }
            [IO.File]::WriteAllText((Join-Path $fake 'child.ps1'), "param([int]`$code = 0, [int]`$sleep = 0)`n[IO.File]::WriteAllText((Join-Path `$PSScriptRoot 'child.txt'), ('CARGO_BUILD_JOBS=' + `$env:CARGO_BUILD_JOBS + ' RUST_TEST_THREADS=' + `$env:RUST_TEST_THREADS))`nif (`$sleep) { Start-Sleep -Seconds `$sleep }`nexit `$code`n")
            $exit = if ($null -ne $rc.Exit) { [int]$rc.Exit } else { 0 }
            $sleep = if ($rc.Sleep) { [int]$rc.Sleep } else { 0 }
            $a = @('job', '-Fake', $fake, '-Poll', '150', '-Worktree', $rc.Id, '-Name', $rc.Id) + @($rc.Flags) + @('--', 'powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $fake 'child.ps1'), "$exit", "$sleep")
            $r = Invoke-MqChild $a $app 120
            $childTxt = if (Test-Path (Join-Path $fake 'child.txt')) { [IO.File]::ReadAllText((Join-Path $fake 'child.txt')) } else { '(the command did not run)' }
            $runsLog = if (Test-Path (Join-Path $fake 'runs.log')) { @((Get-Content (Join-Path $fake 'runs.log')) | ForEach-Object { Format-MqText $_ }) } else { @() }
            $jf = @(Get-ChildItem (Join-Path $fake 'state\journal') -Filter '*.json' -ErrorAction SilentlyContinue)
            $entry = @(); if ($jf.Count -eq 1) { $entry = Format-MqEntry (Get-Content $jf[0].FullName -Raw | ConvertFrom-Json) | ForEach-Object { Format-MqText $_ } } else { $entry = @("  (journal entries: $($jf.Count))") }
            Add-MqSection $files.runs $rc.Id (@("args: $($rc.Flags -join ' ')", "exit: $($r.Code)", 'stdout:') + @($r.Out -split "`n" | ForEach-Object { "  $_" }) + @("child env: $childTxt", 'runs.log:') + @($runsLog | ForEach-Object { "  $_" }) + @('journal entry (volatile values replaced):') + $entry)
        }
    }

    # ---- compare (or record) ----
    function Split-MqSections([string]$text) {
        $o = [ordered]@{}; $id = $null; $buf = New-Object Collections.ArrayList
        foreach ($l in ($text -replace "`r`n", "`n" -split "`n")) {
            if ($l -match '^== (.+) ==$') { if ($null -ne $id) { $o[$id] = ($buf -join "`n") }; $id = $Matches[1]; $buf = New-Object Collections.ArrayList }
            elseif ($null -ne $id) { [void]$buf.Add($l) }
        }
        if ($null -ne $id) { $o[$id] = ($buf -join "`n") }
        $o
    }
    # The sections that differ: @{ Changed = ids; Missing = ids only in the recorded file; New = ids only in the output; Detail = the first differing line of each changed one }
    function Compare-MqCorpus([string]$expected, [string]$actual) {
        $e = Split-MqSections $expected; $a = Split-MqSections $actual
        $r = @{ Changed = @(); Missing = @(); New = @(); Detail = @() }
        foreach ($k in $e.Keys) {
            if (-not $a.Contains($k)) { $r.Missing += $k; continue }
            if ($e[$k].TrimEnd() -cne $a[$k].TrimEnd()) {
                $r.Changed += $k
                $el = @($e[$k] -split "`n"); $al = @($a[$k] -split "`n")
                for ($i = 0; $i -lt [Math]::Max($el.Count, $al.Count); $i++) { if ($el[$i] -cne $al[$i]) { $r.Detail += "    [$k] line $($i + 1)`n      recorded: $($el[$i])`n      now     : $($al[$i])"; break } }
            }
        }
        foreach ($k in $a.Keys) { if (-not $e.Contains($k)) { $r.New += $k } }
        $r
    }
    function Test-MqSame($d) { $d.Changed.Count -eq 0 -and $d.Missing.Count -eq 0 -and $d.New.Count -eq 0 }

    # the diff itself: it names the section that changed, the one that went missing and the new one
    if (-not $Record -and -not $Mutate) {
        $x = "== a ==`none`ntwo`n== b ==`nsame`n== c ==`ngone`n"; $y = "== a ==`none`nTWO`n== b ==`nsame`n== d ==`nnew`n"
        $d = Compare-MqCorpus $x $y
        Check 'diff engine: a changed section, a missing one and a new one are each named, the equal one is not' ((($d.Changed -join ',') -eq 'a') -and (($d.Missing -join ',') -eq 'c') -and (($d.New -join ',') -eq 'd') -and ($d.Detail[0] -match 'recorded: two' -and $d.Detail[0] -match 'now     : TWO'))
        Check 'diff engine: equal text, CRLF against LF and trailing blank lines are the same' (Test-MqSame (Compare-MqCorpus "== a ==`none`n" "== a ==`r`none`r`n`r`n"))
    }
    # The code shows "since HH:mm:ss" in the machine's own time zone (it is read by a person). The recorded files hold that time as UTC, so they are the same wherever they are run.
    function ConvertTo-MqUtcTimes([string]$t) {
        $off = [TimeZoneInfo]::Local.GetUtcOffset($script:MqNow)
        [regex]::Replace($t, '(?<=since )(\d\d:\d\d:\d\d)', { param($m) ([datetime]::ParseExact($m.Value, 'HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) - $off).ToString('HH:mm:ss') })
    }
    foreach ($s in $sections) {
        $file = $files[$s]
        $text = if ($sb.ContainsKey($file)) { ConvertTo-MqUtcTimes $sb[$file].ToString() } else { '' }
        if ($text -match '[^\x00-\x7F]') { Check "$s ($file): the output is ASCII" $false; continue }
        if ($text -match '(?i)[a-z]:\\users\\|\\appdata\\') { Check "$s ($file): the output holds no user path" $false; continue }
        if ($Record) {
            New-Item -ItemType Directory -Force $FixtureDir | Out-Null
            [IO.File]::WriteAllText((Join-Path $FixtureDir $file), $text, $utf8)
            # also printed, so a run on a worker (whose copy of the files is lost) can be brought back with -Extract <the run's log>
            Write-Host "MQPARITY-FILE $file"
            $b64 = [Convert]::ToBase64String($utf8.GetBytes($text))
            for ($i = 0; $i -lt $b64.Length; $i += 100) { Write-Host "MQPARITY-DATA $($b64.Substring($i, [Math]::Min(100, $b64.Length - $i)))" }
            Write-Host 'MQPARITY-END'
            Write-Host "recorded $file ($((Split-MqSections $text).Count) sections, $($text.Length) chars)"
            continue
        }
        $fp = Join-Path $FixtureDir $file
        if (-not (Test-Path $fp)) { Check "$s ($file): the recorded file exists (record it: -Record)" $false; continue }
        $d = Compare-MqCorpus ([IO.File]::ReadAllText($fp)) $text
        $n = (Split-MqSections $text).Count
        Check "$s ($file): the code decides what the recorded file says ($n sections)" (Test-MqSame $d)
        if (-not (Test-MqSame $d)) {
            if ($Mutate) { Write-Host "  mutation: $mutation" }
            if ($d.Changed.Count) { Write-Host "  changed ($($d.Changed.Count)): $($d.Changed -join ', ')" }
            if ($d.Missing.Count) { Write-Host "  recorded, not produced ($($d.Missing.Count)): $($d.Missing -join ', ')" }
            if ($d.New.Count) { Write-Host "  produced, not recorded ($($d.New.Count)): $($d.New -join ', ')" }
            $d.Detail | Select-Object -First 6 | ForEach-Object { Write-Host $_ }
        }
    }
} finally {
    foreach ($p in $children) { try { if (-not $p.HasExited) { & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null } } catch { } }
    Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
    if (Test-Path $work) { & cmd.exe /c "attrib -r `"$work\*`" /s /d >nul 2>&1 & rd /s /q `"$work`" >nul 2>&1" }
}
if ($Record) { Write-Host 'parity: recorded'; exit 0 }
Write-Host "RESULT passed=$($checks - $failures) failed=$failures"
exit $(if ($failures) { 1 } else { 0 })
