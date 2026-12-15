# Test of the job CLI (lib/job-main.ps1): the switches, the refusals (a pinned machine that is disabled or invalid, no class, a missing wrapper), the command lines it builds
# (`mq remote` for a worker, the wrapper for the dispatcher) and its handling of a remote attempt's result file, against stubs. Whole runs of the queue with fake machines
# are `mq job -SelfTest`. No network, no waiting: the refusals happen before the queue starts.
#   powershell -NoProfile -File test\job-main.test.ps1
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
. (Join-Path $repo 'lib\job-main.ps1')
$rankingFile = Join-Path $PSScriptRoot 'fixtures\ranking.psd1'
$mq = Join-Path $repo 'bin\mq.ps1'

# ---- the switches ----
$a = ConvertFrom-JobArgs @('-Class', 'build', '-Local', '-Poll', '250', '-Worktree', 'a b/c', '--', 'cargo', 'test', '-p', 'core')
Assert-True ($a.Class -eq 'build' -and $a.Local -and $a.PollMs -eq 250 -and $a.Worktree -eq 'a_b_c' -and -not $a.Error) 'args: -Class, -Local, -Poll, -Worktree (made safe for a folder name)'
Assert-Equal $a.Command @('cargo', 'test', '-p', 'core') 'args: the command after -- keeps its own switches (-p)'
$a = ConvertFrom-JobArgs @('cargo', 'test', '-p', 'core')
Assert-Equal $a.Command @('cargo', 'test', '-p', 'core') 'args: the first word that is not a switch starts the command, no -- needed'
$a = ConvertFrom-JobArgs @('-Machine', 'a,b', '-Machine', 'c', '--force', '-FailFirst', '-Parent', 'g1', '-Group', 'x', '-Limit', '90', '--', 'x')
Assert-True ((@($a.Machines) -join ',') -eq 'a,b,c' -and $a.Force -and $a.FailFirst -and $a.Parent -eq 'g1' -and $a.Group -eq 'x' -and $a.Limit -eq 90) 'args: -Machine twice, --force, -FailFirst, -Parent, -Group, -Limit'
Assert-True ((ConvertFrom-JobArgs @('-Force', '--', 'x')).Force) 'args: -Force is --force'
$a = ConvertFrom-JobArgs @('-History', '-Needs', '-Machine', 'mini', '-Class', 'build')
Assert-True ($a.History -and $a.Needs -and $a.Machines[0] -eq 'mini' -and $a.Class -eq 'build' -and $a.Command.Count -eq 0) 'args: -History -Needs with its filters'
Assert-True ((ConvertFrom-JobArgs @('-History', '-Needs', '-Seed')).Seed -and -not (ConvertFrom-JobArgs @('-History', '-Needs')).Seed) 'args: -Seed (with -History -Needs) is a switch'
Assert-Match (ConvertFrom-JobArgs @('-Nope', '--', 'x')).Error '^unknown switch -Nope$' 'args: an unknown switch is an error that names it'
Assert-Match (ConvertFrom-JobArgs @('-Limit', 'abc', '--', 'x')).Error "-Limit wants a number of seconds, got 'abc'" 'args: -Limit takes a whole number'
Assert-Match (ConvertFrom-JobArgs @('-Poll')).Error '-Poll wants a value' 'args: a switch with no value at the end is an error'
Assert-True ((ConvertFrom-JobArgs @()).Command.Count -eq 0 -and -not (ConvertFrom-JobArgs @()).Error) 'args: none at all is fine (the caller says there is nothing to run)'

# ---- machines that may not take jobs ----
$mhome = New-TestRoot
Write-TestFile (Join-Path $mhome 'machines\builder.psd1') "@{ Alias = 'builder'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 2 }"
Write-TestFile (Join-Path $mhome 'machines\mini.psd1') "@{ Alias = 'mini'; Os = 'macos'; Root = '~/mq'; Enabled = `$false; DisabledReason = 'moved to another desk'; DisabledUntil = '2099-01-31T14:00:00+01:00' }"
Write-TestFile (Join-Path $mhome 'machines\ci-box.psd1') "@{ Alias = 'ci-box'; Os = 'windows'; Root = 'C:\mq'; Enabled = `$false; DisabledReason = 'out for repair' }"
Write-TestFile (Join-Path $mhome 'machines\broken.psd1') "@{ Alias = 'broken'; Os = 'beos'; Root = 'C:\mq' }"
$now = [datetime]'2026-12-14T12:00:00'
$cfg = Get-MachinesConfig -Path $mhome -Now $now
Assert-True ($null -eq (Get-MachineRefusal $cfg.Machines['builder'])) 'refusal: an enabled machine has none'
$r = Get-MachineRefusal $cfg.Machines['mini']
Assert-True ($r.Refuse -and $r.Text -match "^machine 'mini' is disabled: moved to another desk \(until 2099-01-\d\d \d\d:\d\d [+-]\d\d:\d\d\); --force runs it there anyway$") 'refusal: a disabled machine is refused with its reason, the end of the disable and --force'
$r = Get-MachineRefusal $cfg.Machines['ci-box']
Assert-True ($r.Refuse -and $r.Text -match "'ci-box' is disabled: out for repair \(until it is enabled\); --force") 'refusal: a disable with no end says "until it is enabled"'
$r = Get-MachineRefusal $cfg.Machines['mini'] $true
Assert-True (-not $r.Refuse -and $r.Text -match "^warning: machine 'mini' is disabled: moved to another desk \(until .*\); running there because of --force$") 'refusal: --force lets a disabled machine through with a warning line'
$r = Get-MachineRefusal $cfg.Machines['broken'] $true
Assert-True ($r.Refuse -and $r.Text -match "^machine 'broken' is invalid: .*Os must be") 'refusal: an invalid machine is refused, --force or not'
$disp = [pscustomobject]@{ Name = 'desktop'; Transport = 'self'; IsDispatcher = $true }
$list = @(Get-JobMachines $cfg $disp @() $false)
Assert-Equal @($list | ForEach-Object { $_.Name }) @('broken', 'builder', 'ci-box', 'mini', 'desktop') 'machines: every machine of the config, the disabled and invalid ones too, then the dispatcher'
$list = @(Get-JobMachines $cfg $disp @('mini') $true)
Assert-True ($list.Count -eq 1 -and $list[0].Name -eq 'mini' -and $list[0].State -eq 'enabled' -and $list[0].Enabled -and $cfg.Machines['mini'].State -eq 'disabled') 'machines: -Machine keeps the named ones; a disabled one that --force lets through reads as enabled, the config''s object stays disabled'
Assert-True ((Get-JobMachines $cfg $disp @('mini') $false)[0].State -eq 'disabled' -and (Get-MachineAbsence (Get-JobMachines $cfg $disp @('mini') $false)[0] $now) -and -not (Get-MachineAbsence (Get-JobMachines $cfg $disp @('mini') $true)[0] $now)) 'machines: without --force the pinned machine is absent for placement, with it it is not'

# ---- the command, in this process: the output is one int and the lines ----
function Invoke-Main([string[]]$a, [hashtable]$vars = @{}) {
    $saved = @{}; foreach ($k in $vars.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $vars[$k]) }
    try {
        $res = @(& { Invoke-JobMain $a } 6>&1)
        $ints = @($res | Where-Object { $_ -is [int] })
        @{ Code = $ints[-1]; OneInt = ($ints.Count -eq 1 -and @($res | Where-Object { $_ -isnot [Management.Automation.InformationRecord] }).Count -eq 1)
           Text = (@($res | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { "$_" }) -join "`n") }
    } finally { foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) } }
}
$cwd0 = (Get-Location).Path
$jobs = New-TestRoot
$proj = Join-Path $jobs 'project.psd1'
Write-TestFile $proj "@{ Name = 'app'; Ranking = '$($rankingFile.Replace("'", "''"))' }"
$env1 = @{ MQ_MACHINES = $mhome; MQ_PROJECT_CONFIG = $proj; MQ_JOBS_DIR = (Join-Path $jobs 'state'); MQ_REMOTE_RUN = '' }
$r = Invoke-Main @('-Machine', 'mini', '-Class', 'build', '--', 'make') $env1
Assert-True ($r.Code -eq 1 -and $r.OneInt -and $r.Text -match "job: machine 'mini' is disabled: moved to another desk \(until 2099-01-.*\); --force runs it there anyway") 'job -Machine <disabled>: refused, exit 1, the reason and the end of the disable and --force are said'
$r = Invoke-Main @('-Machine', 'broken', '--force', '-Class', 'build', '--', 'make') $env1
Assert-True ($r.Code -eq 1 -and $r.Text -match "job: machine 'broken' is invalid: .*Os must be") 'job -Machine <invalid> --force: still refused, exit 1'
$r = Invoke-Main @('-Machine', 'builder,ci-box', '-Class', 'build', '--', 'make') $env1
Assert-True ($r.Code -eq 1 -and $r.Text -match "machine 'ci-box' is disabled: out for repair \(until it is enabled\)") 'job -Machine a,b: any named machine that is disabled refuses the whole job'
$r = Invoke-Main @('-Machine', 'nosuch', '--', 'make') $env1
Assert-True ($r.Code -eq 1 -and $r.Text -match "job: no machine 'nosuch' \(have: broken, builder, ci-box, desktop, mini\)") 'job -Machine <unknown>: refused, exit 1, the names are listed'
$r = Invoke-Main @('-Plan', '-Class', 'build', '--', 'make', 'all') $env1
Assert-True ($r.Code -eq 0 -and $r.Text -match 'job: class build \(given with -Class\)' -and $r.Text -match '(?m)^  builder\s+can\s+make all\s*$' -and $r.Text -match '(?m)^  mini\s+can\s+make all\s+\(absent: disabled: moved to another desk\)$' -and $r.Text -match '(?m)^  desktop\s+can\s+make all') 'job -Plan: the class, and per machine can or cannot, the command and "absent: <reason>" for a disabled one; a disabled machine is not refused by -Plan'
$r = Invoke-Main @() $env1
Assert-True ($r.Code -eq 1 -and $r.Text -match 'job: nothing to run') 'job with no command: exit 1 and says what is accepted'
$r = Invoke-Main @('-Class', 'nosuch', '--', 'make') $env1
Assert-True ($r.Code -eq 1 -and $r.Text -match "job: unknown class 'nosuch' \(have: build, desktop-only, gate") 'job -Class <unknown>: exit 1, the classes are listed'
$r = Invoke-Main @('-Nope') $env1
Assert-True ($r.Code -eq 1 -and $r.Text -match 'job: unknown switch -Nope') 'job: an unknown switch is exit 1'
$r = Invoke-Main @('-SelfTest') $env1
Assert-True ($r.Code -eq 2 -and $r.Text -match 'job: -SelfTest .* refused on the dispatcher machine' -and $r.Text -match 'mq job -Machine <worker>' -and $r.Text -match '-Local runs it here') '-SelfTest on the dispatcher machine without -Local or MQ_REMOTE_RUN: refused (exit 2), the text says how to run it on a worker or with -Local'
$r = Invoke-Main @('-SelfTest') ($env1 + @{ MQ_CLI = 'scripts\job.ps1' })
Assert-True ($r.Code -eq 2 -and $r.Text -match 'Run it on a worker: scripts\\job\.ps1 -Machine <worker> -- powershell -NoProfile -File scripts\\job\.ps1 -SelfTest' -and $r.Text -notmatch 'bin\\mq\.ps1') '-SelfTest refusal: MQ_CLI names the project wrapper instead of bin\mq.ps1'
$noMachines = Join-Path $jobs 'no-such-machines'
$r = Invoke-Main @('-Class', 'build', '--', 'make') @{ MQ_MACHINES = $noMachines; MQ_PROJECT_CONFIG = $proj; MQ_JOBS_DIR = (Join-Path $jobs 'state2'); MQ_REMOTE_RUN = '' }
Assert-True ($r.Code -eq 3 -and $r.Text -match 'job: cannot read the machines config \(machines path .* not found' -and $r.Text -match 'nothing can run remotely') 'job: an unreadable machines config refuses a job not pinned to the dispatcher (exit 3), it does not run there'
$noClass = Join-Path $jobs 'project-noclass.psd1'
Write-TestFile $noClass "@{ Name = 'app' }"
$r = Invoke-Main @('--', 'make') @{ MQ_MACHINES = $mhome; MQ_PROJECT_CONFIG = $noClass; MQ_JOBS_DIR = (Join-Path $jobs 'state3'); MQ_REMOTE_RUN = '' }
Assert-True ($r.Code -eq 1 -and $r.Text -match 'job: no class for this command: .*give -Class') 'job: a project with no ranking has no class for a command: exit 1 and says to give -Class'
$req = Join-Path $jobs 'project-required.psd1'
Write-TestFile $req "@{ Name = 'app'; Ranking = '$($rankingFile.Replace("'", "''"))'; Dispatcher = @{ Required = `$true } }"
$r = Invoke-Main @('-Local', '-Class', 'build', '--', 'make') @{ MQ_MACHINES = $mhome; MQ_PROJECT_CONFIG = $req; MQ_JOBS_DIR = (Join-Path $jobs 'state4'); MQ_REMOTE_RUN = '' }
Assert-True ($r.Code -eq 1 -and $r.Text -match 'Dispatcher\.Required' -and $r.Text -match 'refusing the job') 'job -Local with Dispatcher.Required and no wrapper: refused at once, exit 1'
$onlyOff = New-TestRoot
Write-TestFile (Join-Path $onlyOff 'machines\mini.psd1') "@{ Alias = 'mini'; Os = 'macos'; Root = '~/mq'; Enabled = `$false; DisabledReason = 'moved to another desk' }"
Write-TestFile (Join-Path $onlyOff 'machines\broken.psd1') "@{ Alias = 'broken'; Os = 'beos'; Root = 'C:\mq' }"
$r = Invoke-Main @('-Status') @{ MQ_MACHINES = $onlyOff; MQ_PROJECT_CONFIG = $proj; MQ_JOBS_DIR = (Join-Path $jobs 'state5'); MQ_REMOTE_RUN = '' }
Assert-True ($r.Code -eq 0 -and $r.Text -match '(?m)^  mini\s+macos\s+ABSENT disabled: moved to another desk' -and $r.Text -match '(?m)^  broken\s+ABSENT invalid config: .*Os must be' -and $r.Text -match 'free, this controller is the slot' -and $r.Text -match 'dispatcher desktop, no wrapper') '-Status: a disabled machine is ABSENT with its reason, an invalid one with its errors (neither is probed), the dispatcher is free'
$r = Invoke-Main @('-History') @{ MQ_JOURNAL_DIR = (Join-Path $jobs 'empty-journal') }
Assert-True ($r.Code -eq 0 -and $r.Text -match 'no jobs recorded yet') '-History needs no worktree and no config: an empty journal says so'
Assert-Equal (Get-Location).Path $cwd0 'the working folder is put back after a job command'

# ---- the dispatcher's command line ----
$hidden = Join-Path (Join-Path $repo 'lib') 'hidden-run.js'
$rk = @{ Dispatcher = @{ Name = 'desktop'; Wrapper = @('wrap.exe', 'run', '{label}', '--'); Node = 'node-x' } }
$l = Get-DispatcherRunLine $rk @('make', 'all') 'mq job build wt' 'owner asked (-Local)' 'id-1'
Assert-True ($l.Wrapped -and $l.Exe -eq 'wrap.exe' -and (@($l.Args) -join '|') -eq "run|mq job build wt|--|node-x|$hidden|--journal|id-1|--local|owner asked (-Local)|make|all") 'dispatcher line: the wrapper and its arguments ({label} replaced), then Node, hidden-run.js, --journal <id> --local <reason> and the command'
$l = Get-DispatcherRunLine @{ Dispatcher = @{ Name = 'desktop' } } @('make') 'l' 'why now' ''
Assert-True (-not $l.Wrapped -and $l.Exe -eq 'node' -and (@($l.Args) -join '|') -eq "$hidden|--local|why now|make") 'dispatcher line: with no wrapper hidden-run.js runs under node alone, with no --journal when there is no id'

# ---- the arguments of `mq remote` for one attempt ----
$mb = New-MachineObject 'builder' @{ Alias = 'builder'; Os = 'windows'; Root = 'C:\mq' } (Test-MachineConfig 'builder' @{ Alias = 'builder'; Os = 'windows'; Root = 'C:\mq' }) $false
$rank = Import-Ranking $rankingFile
$S = @{ Ranking = $rank; Dir = (Join-Path $jobs 'qd'); Limits = (Import-JobLimits ''); LimitArg = 0; Local = $false; Fake = ''; Exe = 'host.exe'; Setup = $null }
$tk = [pscustomobject]@{ Id = 'id1'; Class = 'window' }
$ra = Get-RemoteAttemptArgs $S $mb @('make', 'all') $tk '20261214-120000-ab12' @{ Threads = 4 } 900 @{ Seconds = 600; CpuSeconds = 2 } 'rf.json'
$txt = @($ra.All) -join ' '
Assert-True ($txt -match [regex]::Escape("-File $mq remote -Machine builder -ResultFile rf.json -Journal id1 --force -RunId 20261214-120000-ab12 -Limit 900 -IdleLimit 600 -IdleCpu 2 -Lost 300 -Threads 4 -Interactive -- make all") -and $txt -notmatch '-NoProgress') 'remote args: -Machine, -ResultFile, -Journal <id> (the queue''s entry), --force, -RunId, the limit, the hang rule, -Lost and -Interactive from the class entry, -Threads, then -- and the command; no -NoProgress while the hang rule is on'
$ra = Get-RemoteAttemptArgs $S $mb @('make') ([pscustomobject]@{ Id = 'id2'; Class = 'gate' }) '' $null 0 @{ Seconds = 0; CpuSeconds = 2 } 'rf.json'
$txt = @($ra.All) -join ' '
Assert-True ($txt -notmatch '-RunId' -and $txt -notmatch '-Limit' -and $txt -match '-IdleLimit 0 -IdleCpu 2' -and $txt -match '-NoProgress 900' -and $txt -notmatch '-Threads') 'remote args: with no run id, limit or threads none is passed; with the hang rule off the class''s NoProgress is'
$ra = Get-RemoteAttemptArgs $S $mb @('make') ([pscustomobject]@{ Id = 'id3'; Class = 'prepared' }) '' $null 0 @{ Seconds = 600; CpuSeconds = 0.5 } 'rf.json'
Assert-True ((@($ra.All) -join ' ') -match '-IdleCpu 0\.5 ' -and (@($ra.All) -join ' ') -match '-Env APP_DATA=C:\\mq\\data -Env APP_DATA_REQUIRED=1') 'remote args: a class entry''s Env goes as -Env NAME=VALUE with {root} replaced by the machine''s root; the idle CPU keeps its decimals'
$rankPR = Import-Ranking $rankingFile; $rankPR.Classes['prepared'].builder.Checkout = 'per-run'
$S2 = @{} + $S; $S2.Ranking = $rankPR
$raPR = Get-RemoteAttemptArgs $S2 $mb @('make') ([pscustomobject]@{ Id = 'id4'; Class = 'prepared' }) '20261214-120000-ab12' $null 0 @{ Seconds = 600; CpuSeconds = 2 } 'rf.json'
$raSh = Get-RemoteAttemptArgs $S $mb @('make') ([pscustomobject]@{ Id = 'id5'; Class = 'prepared' }) '20261214-120000-ab12' $null 0 @{ Seconds = 600; CpuSeconds = 2 } 'rf.json'
Assert-True ((@($raPR.All) -join ' ') -match ' -Checkout per-run -Env ' -and (@($raPR.All) -join ' ') -notmatch '-Checkout shared' -and (@($raSh.All) -join ' ') -notmatch '-Checkout') 'remote args: a class entry with Checkout = per-run passes -Checkout per-run (the folder per run); a shared class passes nothing (the runner''s default)'

# ---- a remote attempt against a stub of `mq remote` ----
$realRemoteScript = ${function:Invoke-RemoteScript}
$script:calls = @(); $script:answers = @()
function Invoke-RemoteScript([string[]]$a, [string]$rf, [string]$exe = '') {
    $script:calls += , @($a)
    $n = $script:calls.Count
    if ($n -le $script:answers.Count) { $script:answers[$n - 1] } else { [pscustomobject]@{ Code = 0; Res = $null } }
}
$S2 = $S.Clone(); $S2.Dir = $jobs
$tk = [pscustomobject]@{ Id = 'id4'; Class = 'test' }
$script:answers = @([pscustomobject]@{ Code = 0; Res = ([pscustomobject]@{ code = 0; infra = $false; reason = ''; runId = 'r1'; peakMemMb = 512 }) })
$res = Invoke-JobAttempt $S2 $mb @('make') $tk '' @{ Threads = 2 } $null
Assert-True ($res.Code -eq 0 -and -not $res.Abandoned -and $res.PeakMb -eq 512 -and $script:calls.Count -eq 1) 'remote attempt: a result file with code 0 is the attempt''s result, with its peak memory'
$script:calls = @(); $script:answers = @([pscustomobject]@{ Code = 7; Res = $null })
$res = Invoke-JobAttempt $S2 $mb @('make') $tk '' $null $null
Assert-True ($res.Abandoned -and $res.Code -eq 7 -and $res.Reason -match 'left no result file \(exit 7\)') 'remote attempt: no result file means `mq remote` died: the attempt is abandoned with its exit code and says so'
$script:calls = @()
$script:answers = @([pscustomobject]@{ Code = 3; Res = ([pscustomobject]@{ code = 3; infra = $true; reason = 'builder unreachable for 60 s'; runId = '20261214-120000-ab12' }) }, [pscustomobject]@{ Code = 5; Res = ([pscustomobject]@{ code = 5; infra = $false; reason = ''; runId = '20261214-120000-ab12' }) })
$res = Invoke-JobAttempt $S2 $mb @('make') $tk '' $null $null
Assert-True ($script:calls.Count -eq 2 -and (@($script:calls[1]) -join ' ') -match '-Attach 20261214-120000-ab12' -and $res.Code -eq 5 -and -not $res.Abandoned) 'remote attempt: a lost poll follows the same run again (-Attach <run id>) before any retry; the re-attached run''s result is the attempt''s'
$script:calls = @()
$script:answers = @([pscustomobject]@{ Code = 3; Res = ([pscustomobject]@{ code = 3; infra = $true; reason = 'builder unreachable for 60 s'; runId = '20261214-120000-ab12' }) }, [pscustomobject]@{ Code = 3; Res = ([pscustomobject]@{ code = 3; infra = $true; reason = 'builder unreachable for 60 s'; runId = '20261214-120000-ab12' }) }, [pscustomobject]@{ Code = 0; Res = ([pscustomobject]@{ code = 0; infra = $false }) })
$res = Invoke-JobAttempt $S2 $mb @('make') $tk '' $null $null
Assert-True ($script:calls.Count -eq 3 -and (@($script:calls[2]) -join ' ') -match '-Stop 20261214-120000-ab12 -Internal' -and $res.Abandoned -and $res.Code -eq 3) 'remote attempt: still lost after the -Attach: the run is stopped (-Stop <id> -Internal, the queue''s own stop: infrastructure) and the attempt is abandoned'
$script:calls = @()
$script:answers = @([pscustomobject]@{ Code = 124; Res = ([pscustomobject]@{ code = 124; infra = $false; reason = 'hung: no CPU for 600 s (tree: a.exe)'; runId = 'r' }) })
$out = @(& { Invoke-JobAttempt $S2 $mb @('make') $tk '' $null $null } 6>&1)
$res = @($out | Where-Object { $_ -is [hashtable] })[0]
Assert-True ($res.Code -eq 124 -and -not $res.Abandoned -and (@($out | ForEach-Object { "$_" }) -join "`n") -match 'ENDED: hung: no CPU for 600 s .*exit 124 \(it is not retried\)') 'remote attempt: a hang stop is exit 124, a result and not infrastructure, and the line says it is not retried'
Remove-Item Function:\Invoke-RemoteScript; Set-Item Function:\Invoke-RemoteScript $realRemoteScript

# ---- Q7 round 0: nothing `mq job` starts or waits for can run for ever ----
$hostExe0 = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$scratch = New-TestRoot
function Wait-Until([scriptblock]$cond, [int]$sec = 30) { $sw = [Diagnostics.Stopwatch]::StartNew(); while ($sw.Elapsed.TotalSeconds -lt $sec) { if (& $cond) { return $true }; Start-Sleep -Milliseconds 100 }; $false }
function Alive0([int]$id) { [bool](Get-Process -Id $id -ErrorAction SilentlyContinue) }
function Read-Pid([string]$f) { try { [int]((Get-Content -LiteralPath $f -ErrorAction Stop | Select-Object -First 1).Trim()) } catch { 0 } }
# the dispatcher's "wrapper": a program that says its pid and then waits for ever (300 s at most, so a leak ends); another that ends at once
# (stub-sleep signals the start of its command as lib/hidden-run.js does, MQ_STARTED_FILE: the hang rule of a wrapped run only counts from then on)
$stubSleep = Join-Path $scratch 'stub-sleep.ps1'; Write-TestFile $stubSleep 'Set-Content -LiteralPath $env:MQ_STUB_PID -Value $PID; if ($env:MQ_STARTED_FILE) { Set-Content -LiteralPath $env:MQ_STARTED_FILE -Value 1 }; Start-Sleep -Seconds 300'
$stubExit = Join-Path $scratch 'stub-exit.ps1'; Write-TestFile $stubExit 'exit 7'
# a wrapper that waits 10 s for its shared slot with no CPU, then starts its command (the signal), which ends at once; another that never signals and sleeps
$stubWait = Join-Path $scratch 'stub-wait.ps1'; Write-TestFile $stubWait 'Set-Content -LiteralPath $env:MQ_STUB_PID -Value $PID; Start-Sleep -Seconds 10; if ($env:MQ_STARTED_FILE) { Set-Content -LiteralPath $env:MQ_STARTED_FILE -Value 1 }; exit 0'
$stubSilent = Join-Path $scratch 'stub-silent.ps1'; Write-TestFile $stubSilent 'Set-Content -LiteralPath $env:MQ_STUB_PID -Value $PID; Start-Sleep -Seconds 300'
$rkWait = @{ Dispatcher = @{ Name = 'desktop'; Wrapper = @($hostExe0, '-NoProfile', '-File', $stubWait) } }
$rkSilent = @{ Dispatcher = @{ Name = 'desktop'; Wrapper = @($hostExe0, '-NoProfile', '-File', $stubSilent) } }
$rkW = @{ Dispatcher = @{ Name = 'desktop'; Wrapper = @($hostExe0, '-NoProfile', '-File', $stubSleep) } }
$rkX = @{ Dispatcher = @{ Name = 'desktop'; Wrapper = @($hostExe0, '-NoProfile', '-File', $stubExit) } }
$SD = { param($rk) @{ Top = $repo; Ranking = $rk; Project = @{ Name = 't' }; DispatcherName = 'desktop'; Local = $true } }
$stubPids = New-Object Collections.ArrayList
try {
    # H2: a run on the dispatcher ends at its limit, and at the hang rule's window
    $env:MQ_STUB_PID = Join-Path $scratch 'limit.pid'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-DispatcherRun (& $SD $rkW) @('x') 'lbl' 'why' '' 'FALLBACK' 5 @{ Seconds = 0; CpuSeconds = 2 }
    $p1 = Read-Pid $env:MQ_STUB_PID; if ($p1) { [void]$stubPids.Add($p1) }
    Assert-True ($r -is [hashtable] -and $r.Code -eq 124 -and $r.Reason -eq 'time limit 5 s' -and $sw.Elapsed.TotalSeconds -lt 40 -and $p1 -gt 0 -and -not (Alive0 $p1)) "dispatcher run: past its limit (5 s) the run's process is ended: exit 124, reason `time limit 5 s` ($([int]$sw.Elapsed.TotalSeconds) s)"
    $env:MQ_STUB_PID = Join-Path $scratch 'hang.pid'
    $sw.Restart()
    $r = Invoke-DispatcherRun (& $SD $rkW) @('x') 'lbl' 'why' '' 'FALLBACK' 120 @{ Seconds = 3; CpuSeconds = 2 }
    $p2 = Read-Pid $env:MQ_STUB_PID; if ($p2) { [void]$stubPids.Add($p2) }
    Assert-True ($r -is [hashtable] -and $r.Code -eq 124 -and $r.Reason -match '^hung: no CPU for \d+ s' -and $sw.Elapsed.TotalSeconds -lt 60 -and $p2 -gt 0 -and -not (Alive0 $p2)) "dispatcher run: the hang rule (no CPU in the job for 3 s) ends a run that only waits, long before its 120 s limit: exit 124, `hung: no CPU for N s` ($([int]$sw.Elapsed.TotalSeconds) s, $($r.Reason))"
    $r = Invoke-DispatcherRun (& $SD $rkX) @('x') 'lbl' 'why' '' 'FALLBACK' 30 @{ Seconds = 600; CpuSeconds = 2 }
    Assert-True ($r -eq 7) 'dispatcher run: a run that ends by itself gives its own exit code back'
    # a wrapper that exits at once with 7: the exit code is its own, 20 times in a row (Windows PowerShell 5.1's Start-Process -PassThru leaves ExitCode empty when the process
    # ended before its handle was opened, which read as exit 3). Run 1 holds the job for 1.5 s after the start (MQ_JOB_START_DELAY_MS): the wrapper has ended long before anything
    # reads its handle, every time, not by chance.
    $badExit = @()
    for ($n = 1; $n -le 20; $n++) {
        if ($n -eq 1) { $env:MQ_JOB_START_DELAY_MS = '1500' } else { Remove-Item Env:MQ_JOB_START_DELAY_MS -ErrorAction SilentlyContinue }
        try { $rx = Invoke-DispatcherRun (& $SD $rkX) @('x') 'lbl' 'why' '' 'FALLBACK' 30 @{ Seconds = 600; CpuSeconds = 2 } } finally { Remove-Item Env:MQ_JOB_START_DELAY_MS -ErrorAction SilentlyContinue }
        if ($rx -ne 7) { $badExit += "run ${n}: $rx" }
    }
    Assert-True ($badExit.Count -eq 0) "dispatcher run: a wrapper that exits at once with 7 gives exit 7, 20 times in a row (no empty ExitCode read as exit 3)$(if ($badExit.Count) { ': ' + ($badExit -join '; ') })"
    # Q7F1: a wrapper waits 10 s for a shared slot with no CPU (no signal yet): the hang rule (5 s) does not count that wait; it counts once the command has started
    $env:MQ_STUB_PID = Join-Path $scratch 'wait.pid'
    $sw.Restart()
    $r = Invoke-DispatcherRun (& $SD $rkWait) @('x') 'lbl' 'why' '' 'FALLBACK' 120 @{ Seconds = 5; CpuSeconds = 2 }
    $p3 = Read-Pid $env:MQ_STUB_PID; if ($p3) { [void]$stubPids.Add($p3) }
    Assert-True ($r -eq 0 -and $sw.Elapsed.TotalSeconds -ge 10 -and $sw.Elapsed.TotalSeconds -lt 60) "dispatcher run (Q7F1): a wrapper that waits 10 s with no CPU under a 5 s hang rule is not killed while it waits (exit $r after $([int]$sw.Elapsed.TotalSeconds) s)"
    # a wrapper that never signals the start has only the time limit: here 6 s, long before the 600 s hang window
    $env:MQ_STUB_PID = Join-Path $scratch 'silent.pid'
    $sw.Restart()
    $r = Invoke-DispatcherRun (& $SD $rkSilent) @('x') 'lbl' 'why' '' 'FALLBACK' 6 @{ Seconds = 2; CpuSeconds = 2 }
    $p4 = Read-Pid $env:MQ_STUB_PID; if ($p4) { [void]$stubPids.Add($p4) }
    Assert-True ($r -is [hashtable] -and $r.Code -eq 124 -and $r.Reason -eq 'time limit 6 s' -and $p4 -gt 0 -and -not (Alive0 $p4)) "dispatcher run (Q7F1): a wrapper that never signals its start is held by the time limit only ($($r.Reason))"

    # H2: every run on the dispatcher gets a limit, also a -Local one and a class of the dispatcher only (it used to get none)
    $realDR = ${function:Invoke-DispatcherRun}
    function Invoke-DispatcherRun($S, [string[]]$cmd, [string]$label, [string]$reason, [string]$journalId = '', [string]$word = 'FALLBACK', [int]$limit = 0, $idle = $null) { $script:dLimit = $limit; $script:dIdle = $idle; 0 }
    $disp5 = [pscustomobject]@{ Name = 'desktop'; Transport = 'self'; IsDispatcher = $true }
    $S5 = @{ Ranking = $rank; Dir = $jobs; Limits = (Import-JobLimits ''); LimitArg = 0; Local = $true; Fake = ''; Exe = 'host.exe'; Setup = $null; DispatcherName = 'desktop'; Prefix = 'mq'; WorktreeName = 'wt'; Admission = $null }
    $null = Invoke-JobAttempt $S5 $disp5 @('make') ([pscustomobject]@{ Id = 'i5'; Class = 'desktop-only' }) '' $null $null
    $want5 = Get-DispatcherLimit 'desktop-only' 'desktop' $rank $S5.Limits @('make')
    Assert-True ($script:dLimit -gt 0 -and $script:dLimit -eq $want5 -and $script:dIdle.Seconds -eq 600 -and [double]$script:dIdle.CpuSeconds -eq 2) "dispatcher attempt: a -Local run of a class of the dispatcher only has a limit ($($script:dLimit) s: the formula for its entry) and the hang rule, it had none"
    $null = Invoke-JobAttempt $S5 $disp5 @('make') ([pscustomobject]@{ Id = 'i6'; Class = 'nosuch' }) '' $null $null
    Assert-True ($script:dLimit -eq 3600) 'dispatcher attempt: a class with no entry and no row has the limits file''s Dispatcher, 3600 s by default'
    $S5.Limits = Import-JobLimits ''; $S5.Limits.Dispatcher = 77; $S5.Limits.Classes = @{ rowed = @{ Limit = 55 } }; $S5.Limits.Rules = @(@{ Match = 'special'; Limit = 44 })
    $null = Invoke-JobAttempt $S5 $disp5 @('make') ([pscustomobject]@{ Id = 'i7'; Class = 'nosuch' }) '' $null $null; $a7 = $script:dLimit
    $null = Invoke-JobAttempt $S5 $disp5 @('make') ([pscustomobject]@{ Id = 'i8'; Class = 'rowed' }) '' $null $null; $a8 = $script:dLimit
    $null = Invoke-JobAttempt $S5 $disp5 @('make', 'special') ([pscustomobject]@{ Id = 'i9'; Class = 'rowed' }) '' $null $null; $a9 = $script:dLimit
    $S5.LimitArg = 90
    $null = Invoke-JobAttempt $S5 $disp5 @('make') ([pscustomobject]@{ Id = 'i10'; Class = 'rowed' }) '' $null $null; $a10 = $script:dLimit
    Assert-True ($a7 -eq 77 -and $a8 -eq 55 -and $a9 -eq 44 -and $a10 -eq 90) "dispatcher limit: the first matching rule, then the class's row, then the dispatcher entry's formula, then Dispatcher (here 77): got $a7, $a8, $a9, and -Limit 90 wins: $a10"
    # the class's warning is said when an attempt starts on a machine that is not the dispatcher, once; never for the dispatcher's own run
    $S5.ClassWarning = 'tests SKIP off the desktop'
    $outW1 = @(& { Invoke-JobAttempt $S5 $disp5 @('make') ([pscustomobject]@{ Id = 'iw1'; Class = 'desktop-only' }) '' $null $null } 6>&1 | ForEach-Object { "$_" })
    $dummyWorker = [pscustomobject]@{ Name = 'w1'; Transport = 'self'; IsDispatcher = $false }
    $outW2 = @(& { try { Invoke-JobAttempt $S5 $dummyWorker @('make') ([pscustomobject]@{ Id = 'iw2'; Class = 'desktop-only' }) '' $null $null } catch { } } 6>&1 | ForEach-Object { "$_" })
    $outW3 = @(& { try { Invoke-JobAttempt $S5 $dummyWorker @('make') ([pscustomobject]@{ Id = 'iw3'; Class = 'desktop-only' }) '' $null $null } catch { } } 6>&1 | ForEach-Object { "$_" })
    Assert-True (@($outW1 | Where-Object { $_ -like 'job: warning:*' }).Count -eq 0 -and @($outW2 | Where-Object { $_ -eq 'job: warning: tests SKIP off the desktop' }).Count -eq 1 -and @($outW3 | Where-Object { $_ -like 'job: warning:*' }).Count -eq 0) 'class warning: not said when the attempt runs on the dispatcher; said once when it starts on another machine'
    $S5.ClassWarning = ''
    # Q7F1F: a run the job object refused (Start-JobHoldProcess threw) ends the attempt as infrastructure with the reason: abandoned, exit 3, a `job:` line; any other error is not hidden
    function Invoke-DispatcherRun($S, [string[]]$cmd, [string]$label, [string]$reason, [string]$journalId = '', [string]$word = 'FALLBACK', [int]$limit = 0, $idle = $null) { throw (New-Object ComponentModel.Win32Exception 5, 'AssignProcessToJobObject failed: 5') }
    $out11 = @(& { Invoke-JobAttempt $S5 $disp5 @('make') ([pscustomobject]@{ Id = 'i11'; Class = 'desktop-only' }) '' $null $null } 6>&1)
    $res11 = @($out11 | Where-Object { $_ -is [hashtable] })[-1]
    Assert-True ($res11.Abandoned -and $res11.Code -eq 3 -and $res11.Reason -eq 'cannot start the command in the job object: AssignProcessToJobObject failed: 5' -and (@($out11 | Where-Object { "$_" -match '^job: desktop: cannot start the command in the job object: AssignProcessToJobObject failed: 5 \(infrastructure\)$' }).Count -eq 1)) "dispatcher attempt (Q7F1F): a run the job object refused is an abandoned attempt (exit 3) with the reason ($($res11.Reason))"
    function Invoke-DispatcherRun($S, [string[]]$cmd, [string]$label, [string]$reason, [string]$journalId = '', [string]$word = 'FALLBACK', [int]$limit = 0, $idle = $null) { throw 'boom' }
    Assert-Throws { Invoke-JobAttempt $S5 $disp5 @('make') ([pscustomobject]@{ Id = 'i12'; Class = 'desktop-only' }) '' $null $null } '^boom$' 'dispatcher attempt (Q7F1F): an error that is not the job object''s refusal is thrown on, not turned into an attempt result'
    Remove-Item Function:\Invoke-DispatcherRun; Set-Item Function:\Invoke-DispatcherRun $realDR

    # H2, whole: `mq job -Local` on a command that waits for ever ends with exit 124 at the class's limit (5 s) or at the hang rule (3 s), and nothing of it is left
    $h2 = New-TestRoot
    Write-TestFile (Join-Path $h2 'config.psd1') "@{ Dispatcher = @{ Wrapper = @('$($hostExe0.Replace("'", "''"))', '-NoProfile', '-File', '$($stubSleep.Replace("'", "''"))') } }"
    # (the 5 s is a RULE: on the dispatcher a class row is raised to the ranking's formula when that is larger, a rule is not)
    foreach ($case in @(@{ N = 'limit'; Idle = 0; Limit = 5; Want = 'passed its time limit \(5 s\)' }, @{ N = 'hang'; Idle = 3; Limit = 120; Want = 'hung: no CPU for \d+ s' })) {
        $lim = Join-Path $h2 "limits-$($case.N).psd1"; Write-TestFile $lim "@{ Idle = @{ Seconds = $($case.Idle); CpuSeconds = 2 }; Classes = @{ 'desktop-only' = @{ Limit = $($case.Limit) } }; Rules = @(@{ Class = 'desktop-only'; Match = '.'; Limit = $($case.Limit) }) }"
        $pj = Join-Path $h2 "project-$($case.N).psd1"; Write-TestFile $pj "@{ Name = 'app'; Ranking = '$($rankingFile.Replace("'", "''"))'; Limits = '$($lim.Replace("'", "''"))' }"
        $pidFile = Join-Path $h2 "stub-$($case.N).pid"
        $sw.Restart()
        $r = Invoke-Main @('-Local', '-Class', 'desktop-only', '--', 'x') @{ MQ_MACHINES = $h2; MQ_PROJECT_CONFIG = $pj; MQ_JOBS_DIR = (Join-Path $h2 "state-$($case.N)"); MQ_JOURNAL_DIR = (Join-Path $h2 "journal-$($case.N)"); MQ_REMOTE_RUN = ''; MQ_STUB_PID = $pidFile }
        $px = Read-Pid $pidFile; if ($px) { [void]$stubPids.Add($px) }
        Assert-True ($r.Code -eq 124 -and $r.Text -match $case.Want -and $sw.Elapsed.TotalSeconds -lt 90 -and $px -gt 0 -and -not (Alive0 $px)) "mq job -Local ($($case.N)): a command that waits for ever ends with exit 124 ($($r.Code) after $([int]$sw.Elapsed.TotalSeconds) s), and its process is gone"
    }

    # M2: a `mq remote` that never ends is ended at the attempt's bound, its run is stopped, and the attempt comes back abandoned with the reason
    $never = Join-Path $scratch 'never.cmd'; [IO.File]::WriteAllText($never, "@echo off`r`nping -n 300 -l 31337 127.0.0.1 > nul`r`n")
    $S3 = $S.Clone(); $S3.Dir = $jobs; $S3.Exe = $never; $S3.RemoteBound = 3; $S3.StopBound = 3
    $sw.Restart()
    $res3 = Invoke-JobAttempt $S3 $mb @('make') ([pscustomobject]@{ Id = 'id-m2'; Class = 'test' }) '' $null $null
    $left = @(Get-CimInstance Win32_Process -Filter "Name='ping.exe'" | Where-Object { $_.CommandLine -like '*-l 31337*' })
    Assert-True ($res3.Abandoned -and $res3.Code -eq 3 -and $res3.Reason -match '^mq remote did not end within 3 s \(ended; run \d{8}-\d{6}-[0-9a-f]{8}: (stopped|the stop did not end within 3 s either)\)$' -and $sw.Elapsed.TotalSeconds -lt 60) "remote attempt: a `mq remote` that never ends is ended at the bound and the attempt is abandoned with the reason ($($res3.Reason); $([int]$sw.Elapsed.TotalSeconds) s)"
    Assert-True ($left.Count -eq 0) 'remote attempt: the processes of the ended `mq remote` (and of the stop that followed) are gone, not left running'
    $b0 = Get-RemoteAttemptBound @{} 100 60
    Assert-True ($b0 -eq 100 + 1800 + 60 + 120 -and (Get-RemoteAttemptBound @{} 0 0) -eq 21600 + 1800 + 60 + 120 -and (Get-RemoteAttemptBound @{ RemoteBound = 9 } 100 60) -eq 9) 'remote attempt: the bound is the limit (6 h when there is none) + 1800 s of waits and sync + the poll it may lose + 120 s'

    # M8: when `mq job` is killed, what it started goes with it (the job object has KILL_ON_JOB_CLOSE)
    $holder = Join-Path $scratch 'holder.ps1'
    Write-TestFile $holder (@'
$ErrorActionPreference = 'Stop'
. '@@REPO@@\lib\job-main.ps1'
$S = @{ Top = '@@REPO@@'; Ranking = @{ Dispatcher = @{ Name = 'desktop'; Wrapper = @('@@HOST@@', '-NoProfile', '-File', '@@STUB@@') } }; Project = @{ Name = 't' }; DispatcherName = 'desktop'; Local = $true }
[void](Invoke-DispatcherRun $S @('x') 'lbl' 'why' '' 'FALLBACK' 0)
'@).Replace('@@REPO@@', $repo).Replace('@@HOST@@', $hostExe0).Replace('@@STUB@@', $stubSleep)
    $holdPid = Join-Path $scratch 'holder.pid'
    $psi = New-Object Diagnostics.ProcessStartInfo $hostExe0, "-NoProfile -ExecutionPolicy Bypass -File `"$holder`""
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.EnvironmentVariables['MQ_STUB_PID'] = $holdPid
    $hp = [Diagnostics.Process]::Start($psi)
    $started = Wait-Until { (Read-Pid $holdPid) -gt 0 } 90
    $kid = Read-Pid $holdPid; if ($kid) { [void]$stubPids.Add($kid) }
    $aliveBefore = $kid -gt 0 -and (Alive0 $kid)
    try { $hp.Kill() } catch { }; [void]$hp.WaitForExit(15000)
    $gone = Wait-Until { -not (Alive0 $kid) } 5
    Assert-True ($started -and $aliveBefore -and $gone) 'mq job killed: the dispatcher''s wrapper it started is gone within 5 s of its death (a job object with KILL_ON_JOB_CLOSE), not left running'

    # Q7F1: the FIRST process a fresh `mq job` starts (the job object's type is not compiled yet) is in the job from its first instruction: its busy child is counted by the
    # hang rule (a 3 s window does not fire while the child works) and a stop ends the child too. A process of its own: this one has compiled the type already.
    $cold = Join-Path $scratch 'cold.ps1'
    Write-TestFile $cold (@'
. '@@REPO@@\lib\job-main.ps1'
$busy = { param($sec) "/c powershell -NoProfile -Command `"`$e=[DateTime]::UtcNow.AddSeconds($sec); while([DateTime]::UtcNow -lt `$e){}`"" }
function Find-Kid([int]$parent) { $sw = [Diagnostics.Stopwatch]::StartNew(); while ($sw.Elapsed.TotalSeconds -lt 30) { $k = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$parent AND Name='powershell.exe'" | ForEach-Object { [int]$_.ProcessId }); if ($k.Count) { return $k[0] }; Start-Sleep -Milliseconds 200 }; 0 }
$p = Start-HeldProcess 'cmd.exe' (& $busy 9)
$kid = Find-Kid $p.Id
$active = Get-JobHoldActive
$e = Wait-HeldProcess $p 90 @{ Seconds = 3; CpuSeconds = 1 }
Write-Output "COLD1 kind=$($e.Kind) active=$active kid=$kid reason='$($e.Reason)'"
$p2 = Start-HeldProcess 'cmd.exe' (& $busy 120)
$kid2 = Find-Kid $p2.Id
Stop-JobHoldProcesses $p2; [void]$p2.WaitForExit(15000)
$sw = [Diagnostics.Stopwatch]::StartNew(); $gone = $false
while ($sw.Elapsed.TotalSeconds -lt 10) { if (-not (Get-Process -Id $kid2 -ErrorAction SilentlyContinue)) { $gone = $true; break }; Start-Sleep -Milliseconds 100 }
Write-Output "COLD2 kid=$kid2 gone=$gone"
if (-not $gone -and $kid2) { Stop-Process -Id $kid2 -Force -ErrorAction SilentlyContinue }
'@).Replace('@@REPO@@', $repo)
    $psi = New-Object Diagnostics.ProcessStartInfo $hostExe0, "-NoProfile -ExecutionPolicy Bypass -File `"$cold`""
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $cp = [Diagnostics.Process]::Start($psi)
    $cErr = $cp.StandardError.ReadToEndAsync(); $cOut = $cp.StandardOutput.ReadToEndAsync()
    if (-not $cp.WaitForExit(150000)) { try { $cp.Kill() } catch { } }
    $cText = "$($cOut.Result)"
    foreach ($m in [regex]::Matches($cText, 'kid2?=(\d+)')) { [void]$stubPids.Add([int]$m.Groups[1].Value) }
    Assert-True ($cText -match "COLD1 kind=exited active=([2-9]|\d\d+) kid=\d+ reason=''") "cold start: the first process of a fresh mq job holds both cmd and its busy child in the job object, and a 3 s hang rule does not fire while the child works ($(($cText -split "`n" | Select-Object -First 1).Trim()))"
    Assert-True ($cText -match 'COLD2 kid=\d+ gone=True') "cold start: a stop ends the cold process's busy child too ($(($cText -split "`n" | Select-Object -Skip 1 -First 1).Trim()))"
} finally {
    foreach ($sp in $stubPids) { if ($sp -gt 0 -and (Alive0 $sp)) { Stop-Process -Id $sp -Force -ErrorAction SilentlyContinue } }
    Remove-Item Env:MQ_STUB_PID -ErrorAction SilentlyContinue
}

# ---- the self test: an error inside it ends it as a failure, never as a pass (the hook throws after the pure checks, before any session starts) ----
$hostExe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$psi = New-Object Diagnostics.ProcessStartInfo $hostExe, "-NoProfile -ExecutionPolicy Bypass -File `"$mq`" job -SelfTest -Local"
$psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.WorkingDirectory = $repo
$psi.EnvironmentVariables['MQ_SELFTEST_THROW'] = 'boom'
$sp = [Diagnostics.Process]::Start($psi)
$spErr = $sp.StandardError.ReadToEndAsync(); $spOut = $sp.StandardOutput.ReadToEnd(); [void]$sp.WaitForExit(120000)
Assert-True ($sp.ExitCode -eq 1 -and $spOut -match 'FAIL the self test stopped on an error: forced by MQ_SELFTEST_THROW: boom' -and $spOut -match 'job self test: \d+ checks, 1 failed' -and $spOut -match '(?m)^ok   placement: build, all free: the macOS worker') 'self test: an error inside it is one failed check and exit 1; the checks before it ran'
Assert-True ($spOut -notmatch '(?m)^FAIL(?! the self test stopped)') 'self test: ... and no other check failed'
# a runner's MQ_REMOTE_RUN allows it with no -Local; with neither it is refused (exit 2, above)
$psi = New-Object Diagnostics.ProcessStartInfo $hostExe, "-NoProfile -ExecutionPolicy Bypass -File `"$mq`" job -SelfTest"
$psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.WorkingDirectory = $repo
$psi.EnvironmentVariables['MQ_SELFTEST_THROW'] = 'boom'; $psi.EnvironmentVariables['MQ_REMOTE_RUN'] = '20261214-120000-ab12'
$sp = [Diagnostics.Process]::Start($psi)
$spErr = $sp.StandardError.ReadToEndAsync(); $spOut = $sp.StandardOutput.ReadToEnd(); [void]$sp.WaitForExit(120000)
Assert-True ($sp.ExitCode -eq 1 -and $spOut -match 'job self test: \d+ checks, 1 failed' -and $spOut -notmatch 'refused') 'self test: with MQ_REMOTE_RUN set (a worker''s runner) it is allowed without -Local'

Complete-Tests
