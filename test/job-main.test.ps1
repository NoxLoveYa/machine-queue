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

# ---- a remote attempt against a stub of `mq remote` ----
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
Remove-Item Function:\Invoke-RemoteScript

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
