# Test of the job CLI (lib/job-main.ps1): the switches, the refusals (a pinned machine that is disabled or invalid, no class, a missing wrapper), the command lines it builds
# (`mq remote` for a worker, the wrapper for the dispatcher) and its handling of a remote attempt's result file, against stubs. Whole runs of the queue with fake machines
# are `mq job -SelfTest`. No network, no waiting: the refusals happen before the queue starts.
#   powershell -NoProfile -File test\job-main.test.ps1
$ErrorActionPreference = 'Stop'
Remove-Item Env:MQ_REMOTE_RUN -ErrorAction SilentlyContinue      # (set when the suite runs under `mq job`: the auto-prune trigger does nothing there)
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
$r = Invoke-Main @('-History', '-Needs', '-Seed') $env1
Assert-True ($r.Code -eq 2 -and $r.OneInt -and $r.Text -ceq 'job: -Seed is not in this release: learned sizes come from real runs') 'job -History -Needs -Seed: not in this release, exit 2 and one line, nothing thrown'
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
Assert-True ($r.Code -eq 1 -and $r.Text -match 'job: no class for this command: .*mq init.*give -Class') 'job: a project with no ranking has no class for a command: exit 1, names mq init and -Class'
$req = Join-Path $jobs 'project-required.psd1'
Write-TestFile $req "@{ Name = 'app'; Ranking = '$($rankingFile.Replace("'", "''"))'; Dispatcher = @{ Required = `$true } }"
$r = Invoke-Main @('-Local', '-Class', 'build', '--', 'make') @{ MQ_MACHINES = $mhome; MQ_PROJECT_CONFIG = $req; MQ_JOBS_DIR = (Join-Path $jobs 'state4'); MQ_REMOTE_RUN = '' }
Assert-True ($r.Code -eq 1 -and $r.Text -match 'Dispatcher\.Required' -and $r.Text -match 'refusing the job') 'job -Local with Dispatcher.Required and no wrapper: refused at once, exit 1'
$onlyOff = New-TestRoot
Write-TestFile (Join-Path $onlyOff 'machines\mini.psd1') "@{ Alias = 'mini'; Os = 'macos'; Root = '~/mq'; Enabled = `$false; DisabledReason = 'moved to another desk' }"
Write-TestFile (Join-Path $onlyOff 'machines\broken.psd1') "@{ Alias = 'broken'; Os = 'beos'; Root = 'C:\mq' }"
$r = Invoke-Main @('-Status') @{ MQ_MACHINES = $onlyOff; MQ_PROJECT_CONFIG = $proj; MQ_JOBS_DIR = (Join-Path $jobs 'state5'); MQ_REMOTE_RUN = '' }
Assert-True ($r.Code -eq 0 -and $r.Text -match '(?m)^  mini\s+macos\s+ABSENT disabled: moved to another desk' -and $r.Text -match '(?m)^  broken\s+ABSENT invalid config: .*Os must be' -and $r.Text -match 'free, this controller is the slot' -and $r.Text -match 'dispatcher desktop, no wrapper') '-Status: a disabled machine is ABSENT with its reason, an invalid one with its errors (neither is probed), the dispatcher is free'
# Q10e N1: an old exclusive ticket holds the builder; a live back-off of the machine (the duty file) releases the hold in -Status as it does in the round
$stDuty = Join-Path $jobs 'state-duty'; Initialize-JobsDir $stDuty
$tkOld = New-Ticket $stDuty @{ Worktree = 'wt'; Class = 'timing'; Command = @('x'); Exclusive = $true; FirstChoice = 'builder'; HoldOrder = @('builder') }
$tkOld.Time = [long]([DateTime]::UtcNow.Ticks - 200 * [long]1e7); Save-Ticket $stDuty $tkOld
# (a plain job of this process runs on the builder: the exclusive ticket cannot start, so it holds the machine)
$leaseDuty = Open-Lease $stDuty 'builder' 2 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); ticket = 'plain'; worktree = 'wt2'; class = 'test'; command = 'x'; since = (Get-Date).ToString('s'); slot = 0; memGb = 1.0; threads = 1; grant = 1; exclusive = $false; admitted = [DateTime]::UtcNow.Ticks; from = 'class'; runs = 0; checkout = '' })
$probeReal = ${function:Get-JobProbe}
function Get-JobProbe($S, $m) { [pscustomobject]@{ Ok = $true; Rustc = $S.ToolchainId; FreeGb = 100; MemFreeGb = 28; CpuPct = 0; Busy = 'none'; Ac = 'yes'; Runners = 0; Heavy = ''; Host = 'h' } }
try {
    $envD = @{ MQ_MACHINES = $mhome; MQ_PROJECT_CONFIG = $proj; MQ_JOBS_DIR = $stDuty; MQ_REMOTE_RUN = '' }
    $rHeld = Invoke-Main @('-Status') $envD
    Write-ExclusiveDuty $stDuty @{ Empty = @{}; Backoff = @{ builder = @{ Until = [long]([DateTime]::UtcNow.Ticks + 1000 * [long]1e7); Cpu = 80.0; Len = 1800.0; Orphan = $false; Clamped = [long]0 } }; Gen = @{} }
    $rBack = Invoke-Main @('-Status') $envD
} finally { Set-Item function:Get-JobProbe $probeReal; Close-Lease $leaseDuty }
Assert-True ($rHeld.Code -eq 0 -and $rHeld.Text -match "(?m)^  builder\s.*held for $($tkOld.Id)") '-Status (Q10e N1): an old exclusive ticket shows "held for <id>" on the builder when the machine has no back-off'
Assert-True ($rBack.Code -eq 0 -and $rBack.Text -match '(?m)^  builder\s' -and $rBack.Text -notmatch 'held for') '-Status (Q10e N1): a live back-off of the machine in the duty file releases the hold: no "held for"'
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
Assert-True ($txt -match [regex]::Escape("-File $mq remote -Machine builder -ResultFile rf.json -Journal id1 --force -RunId 20261214-120000-ab12 -Limit 900 -IdleLimit 600 -IdleCpu 2 -Lost 200 -Threads 4 -Interactive -- make all") -and $txt -notmatch '-NoProgress') 'remote args: -Machine, -ResultFile, -Journal <id> (the queue''s entry), --force, -RunId, the limit, the hang rule, -Lost and -Interactive from the class entry, -Threads, then -- and the command; no -NoProgress while the hang rule is on'
$ra = Get-RemoteAttemptArgs $S $mb @('make') ([pscustomobject]@{ Id = 'id2'; Class = 'gate' }) '' $null 0 @{ Seconds = 0; CpuSeconds = 2 } 'rf.json'
$txt = @($ra.All) -join ' '
Assert-True ($txt -notmatch '-RunId' -and $txt -notmatch '-Limit' -and $txt -match '-IdleLimit 0 -IdleCpu 2' -and $txt -match '-NoProgress 1200' -and $txt -notmatch '-Threads') 'remote args: with no run id, limit or threads none is passed; with the hang rule off the class''s NoProgress is'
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
try {
    # H2: a run on the dispatcher ends at its limit, and at the hang rule's window
    $env:MQ_STUB_PID = Join-Path $scratch 'limit.pid'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-DispatcherRun (& $SD $rkW) @('x') 'lbl' 'why' '' 'FALLBACK' 5 @{ Seconds = 0; CpuSeconds = 2 }
    $p1 = Read-Pid $env:MQ_STUB_PID
    Assert-True ($r -is [hashtable] -and $r.Code -eq 124 -and $r.Reason -eq 'time limit 5 s' -and $sw.Elapsed.TotalSeconds -lt 40 -and $p1 -gt 0 -and -not (Alive0 $p1)) "dispatcher run: past its limit (5 s) the run's process is ended: exit 124, reason `time limit 5 s` ($([int]$sw.Elapsed.TotalSeconds) s)"
    $env:MQ_STUB_PID = Join-Path $scratch 'hang.pid'
    $sw.Restart()
    $r = Invoke-DispatcherRun (& $SD $rkW) @('x') 'lbl' 'why' '' 'FALLBACK' 120 @{ Seconds = 3; CpuSeconds = 2 }
    $p2 = Read-Pid $env:MQ_STUB_PID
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
    $p3 = Read-Pid $env:MQ_STUB_PID
    Assert-True ($r -eq 0 -and $sw.Elapsed.TotalSeconds -ge 10 -and $sw.Elapsed.TotalSeconds -lt 60) "dispatcher run (Q7F1): a wrapper that waits 10 s with no CPU under a 5 s hang rule is not killed while it waits (exit $r after $([int]$sw.Elapsed.TotalSeconds) s)"
    # a wrapper that never signals the start has only the time limit: here 6 s, long before the 600 s hang window
    $env:MQ_STUB_PID = Join-Path $scratch 'silent.pid'
    $sw.Restart()
    $r = Invoke-DispatcherRun (& $SD $rkSilent) @('x') 'lbl' 'why' '' 'FALLBACK' 6 @{ Seconds = 2; CpuSeconds = 2 }
    $p4 = Read-Pid $env:MQ_STUB_PID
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
        $px = Read-Pid $pidFile
        Assert-True ($r.Code -eq 124 -and $r.Text -match $case.Want -and $sw.Elapsed.TotalSeconds -lt 90 -and $px -gt 0 -and -not (Alive0 $px)) "mq job -Local ($($case.N)): a command that waits for ever ends with exit 124 ($($r.Code) after $([int]$sw.Elapsed.TotalSeconds) s), and its process is gone"
    }

    # M2: a `mq remote` that never ends is ended at the attempt's bound, its run is stopped, and the attempt comes back abandoned with the reason
    # (the ping's size marks it: one of this run's own, so a run beside this one is not seen)
    $mkNever = Get-Random -Minimum 1000 -Maximum 58000
    $never = Join-Path $scratch 'never.cmd'; [IO.File]::WriteAllText($never, "@echo off`r`nping -n 300 -l $mkNever 127.0.0.1 > nul`r`n")
    $S3 = $S.Clone(); $S3.Dir = $jobs; $S3.Exe = $never; $S3.RemoteBound = 3; $S3.StopBound = 3
    $sw.Restart()
    $res3 = Invoke-JobAttempt $S3 $mb @('make') ([pscustomobject]@{ Id = 'id-m2'; Class = 'test' }) '' $null $null
    $left = @(Get-CimInstance Win32_Process -Filter "Name='ping.exe'" | Where-Object { $_.CommandLine -like "*-l $mkNever *" })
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
    $kid = Read-Pid $holdPid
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
    Assert-True ($cText -match "COLD1 kind=exited active=([2-9]|\d\d+) kid=\d+ reason=''") "cold start: the first process of a fresh mq job holds both cmd and its busy child in the job object, and a 3 s hang rule does not fire while the child works ($(($cText -split "`n" | Select-Object -First 1).Trim()))"
    Assert-True ($cText -match 'COLD2 kid=\d+ gone=True') "cold start: a stop ends the cold process's busy child too ($(($cText -split "`n" | Select-Object -Skip 1 -First 1).Trim()))"
} finally {
    # A stub left over is found by this suite's scratch path, never by a pid noted earlier: a dead one's pid may be another suite's process by now (killing it ended that suite's `mq remote`
    # with -1). The cold start's busy children are in a kill-on-close job of their own and need nothing.
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -like "*$scratch*" } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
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

# ---- the automatic prune (QP, lib/job-prune.ps1) ----
$pruneHost = (Get-Process -Id $PID).Path
# (machine-queue's own runner sets MQ_REMOTE_RUN, and the triggers start nothing inside a worker's runner: the trigger tests run with it cleared, and it is put back after them)
$savedRemoteRun = $env:MQ_REMOTE_RUN; Remove-Item Env:MQ_REMOTE_RUN -ErrorAction SilentlyContinue
function New-PruneState([string]$rankingBody = '') {
    $rf = Join-Path (New-TestRoot) 'r.psd1'; Write-TestFile $rf "@{ $rankingBody }"
    $rk = Import-Ranking $rf; $rk.Dispatcher.Node = $pruneHost      # (a program that exists: only the command line is looked at)
    $d = New-TestRoot
    @{ Dir = $d; Ranking = $rk; Top = $d; Exe = $pruneHost; Fake = ''; Attempted = @{}
       Machines = @([pscustomobject]@{ Name = 'ssh1'; Transport = 'ssh' }, [pscustomobject]@{ Name = 'ssh2'; Transport = 'ssh' }, [pscustomobject]@{ Name = 'desk'; Transport = 'self' }) }
}
function Write-TestProbe($S, [string]$name, $free, [bool]$ok = $true) { Write-TestFile (Join-Path $S.Dir "probe-$name.json") (@{ Ok = $ok; FreeGb = "$free"; Time = [DateTime]::UtcNow.Ticks } | ConvertTo-Json -Compress) }
$now = [DateTime]::UtcNow
$S = New-PruneState
$m1 = $S.Machines[0]
$d = Get-PruneDue $S $m1 $now
Assert-True ($d.Due -and $d.Why -match 'no earlier prune') 'prune due: a machine that was never pruned is due'
Write-PruneStamp $S 'ssh1' '3 folders, 1.0 GB freed' $true $now.AddHours(-2)
Assert-True (-not (Get-PruneDue $S $m1 $now).Due) 'prune due: a prune 2 h ago, no probe: not due'
Write-PruneStamp $S 'ssh1' 'x' $true $now.AddHours(-25)
$d = Get-PruneDue $S $m1 $now
Assert-True ($d.Due -and $d.Why -match 'last prune 25 h ago') 'prune due: the last one 25 h ago is older than 24 h: due, by age'
Write-PruneStamp $S 'ssh1' 'x' $true $now.AddHours(-23.9)
Assert-True (-not (Get-PruneDue $S $m1 $now).Due) 'prune due: 23.9 h ago: not yet'
$S48 = New-PruneState 'Jobs = @{ Prune = @{ EveryHours = 48 } }'
Write-PruneStamp $S48 'ssh1' 'x' $true $now.AddHours(-30)
Assert-True (-not (Get-PruneDue $S48 $S48.Machines[0] $now).Due) 'prune due: EveryHours = 48 and the last one 30 h ago: not due'
# low disk: free under MinFreeGb (20) + 10 and the last prune older than 10 minutes
Write-PruneStamp $S 'ssh1' 'x' $true $now.AddMinutes(-30)
Write-TestProbe $S 'ssh1' 25
$d = Get-PruneDue $S $m1 $now
Assert-True ($d.Due -and $d.Why -match 'disk: 25 GB free, under 30 GB') 'prune due: 25 GB free is under MinFreeGb + 10 (30) and the last prune is 30 min old: due, by disk'
Write-TestProbe $S 'ssh1' 31
Assert-True (-not (Get-PruneDue $S $m1 $now).Due) 'prune due: 31 GB free is over the margin: not due'
Write-TestProbe $S 'ssh1' 25 $false
Assert-True (-not (Get-PruneDue $S $m1 $now).Due) 'prune due: a probe that failed says nothing about the disk: not due'
Write-TestProbe $S 'ssh1' 25
Write-PruneStamp $S 'ssh1' 'x' $true $now.AddMinutes(-5)
Assert-True (-not (Get-PruneDue $S $m1 $now).Due) 'prune due: low disk but the last prune is only 5 min old: not due (not within 10 min)'
Write-PruneStamp $S 'ssh1' 'x' $true $now.AddMinutes(-11)
Assert-True ((Get-PruneDue $S $m1 $now).Due) 'prune due: low disk and the last prune 11 min old: due'
$mOwn = [pscustomobject]@{ Name = 'ssh1'; Transport = 'ssh'; MinFreeGb = 5 }
Assert-True (-not (Get-PruneDue $S $mOwn $now).Due) 'prune due: the machine''s own MinFreeGb (5, so 15 GB is the line) is used before the ranking''s'
Write-TestFile (Get-PruneStampPath $S 'ssh1') '{ not json'
Assert-True ((Get-PruneDue $S $m1 $now).Due -and $null -eq (Read-PruneStamp $S 'ssh1')) 'prune due: a stamp that is not JSON reads as none: due'
Write-PruneStamp $S 'ssh1' 'x' $true $now.AddDays(3)
Assert-True ((Get-PruneDue $S $m1 $now).Due) 'prune due: a stamp from the future (the clock stepped back) says nothing: due'
$SOff = New-PruneState 'Jobs = @{ Prune = @{ Auto = $false } }'
Assert-True (-not (Get-PruneDue $SOff $SOff.Machines[0] $now).Due -and (Get-PruneDue $SOff $SOff.Machines[0] $now).Why -eq 'off') 'prune due: Auto = $false: never, even when the machine was never pruned'

# the stamp is written whole (a temp file and a swap): no temp file is left and the file is JSON with Last (UTC ticks), At, Ok and Result
Write-PruneStamp $S 'ssh1' "2 folders, 0.5 GB freed`nmore" $true $now
$raw = [IO.File]::ReadAllText((Get-PruneStampPath $S 'ssh1')) | ConvertFrom-Json
$st = Read-PruneStamp $S 'ssh1'
Assert-True ($raw.Ok -eq $true -and "$($raw.Last)" -match '^\d{18}$' -and $raw.At -match '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$' -and $raw.Result -eq '2 folders, 0.5 GB freed more' -and $st.Last.Kind -eq 'Utc' -and [Math]::Abs(($st.Last - $now).TotalSeconds) -lt 1) 'prune stamp: Last (UTC ticks), At, Ok, Result (one line), read back as a UTC time'
Assert-Equal @(Get-ChildItem $S.Dir -Filter 'prune-ssh1-*.json*' | ForEach-Object { $_.Name }) @((Split-Path -Leaf (Get-PruneStampPath $S 'ssh1'))) 'prune stamp: no temp file is left beside it'
# the lock: a live owner holds it, a dead owner's is taken over
$S = New-PruneState
Assert-True (-not (Test-PruneRunning $S.Dir 'ssh1')) 'prune lock: none held at first'
$l1 = Enter-PruneLock $S.Dir 'ssh1'
Assert-True ($null -ne $l1 -and (Test-PruneRunning $S.Dir 'ssh1')) 'prune lock: the first owner gets it, and it reads as running'
$l2 = Enter-PruneLock $S.Dir 'ssh1'
Assert-True ($null -eq $l2) 'prune lock: a second one while the owner lives gets nothing'
Assert-Match (Get-PruneStatusText $S 'ssh1') "^running now \(pid $PID\); last: never$" 'prune status: a running prune says so with its pid, and "never" when there is no stamp'
$d = Get-PruneDue $S $S.Machines[0] $now
Assert-True (-not $d.Due -and $d.Why -eq 'running') 'prune due: while one runs, not due'
$S.Attempted['ssh1'] = $true
$calls = New-Object Collections.ArrayList
$S.PruneStart = { param($line) [void]$calls.Add($line); 4242 }.GetNewClosure()
$o = @(& { Invoke-AutoPruneAfterJob $S } 6>&1)
Assert-True ($calls.Count -eq 0 -and $o.Count -eq 0) 'prune trigger: the lock is held by a live owner: no second child, nothing written'
$l1.Dispose()
Assert-True (-not (Test-PruneRunning $S.Dir 'ssh1')) 'prune lock: the owner is gone: the lock reads as free'
[IO.File]::WriteAllText((Join-Path $S.Dir 'prune-ssh1.lock'), '{"pid":2147483000,"start":1}')
$l3 = Enter-PruneLock $S.Dir 'ssh1'
$own = (New-Object IO.StreamReader($l3, [Text.Encoding]::UTF8, $false, 1024, $true))
$l3.Position = 0; $lockText = $own.ReadToEnd()
Assert-True ($null -ne $l3 -and $lockText -match "`"pid`":$PID\b") 'prune lock: a file left by a dead owner is taken over (the new owner''s pid is written in it)'
$l3.Dispose()

# the trigger after a job
$S = New-PruneState; $S.Attempted['ssh1'] = $true; $S.Attempted['desk'] = $true
$calls = New-Object Collections.ArrayList
$S.PruneStart = { param($line) [void]$calls.Add($line); 4242 }.GetNewClosure()
$o = @(& { Invoke-AutoPruneAfterJob $S } 6>&1)
Assert-True ($calls.Count -eq 1 -and @($o | Where-Object { $_ -isnot [Management.Automation.InformationRecord] }).Count -eq 0) 'prune trigger: one worker that ran the job and was never pruned: one child; nothing in the pipeline (the job''s exit code is not touched); the dispatcher is never pruned'
$line = $calls[0]
$childArgs = $line.Args
Assert-True ($line.Exe -eq $pruneHost -and $childArgs.StartsWith('"' + (Join-Path $repo 'lib\hidden-run.js') + '"') -and $childArgs -match '"job" "-Prune" "-Apply" "-Auto" "-Machine" "ssh1"$' -and $childArgs -match '"-File" "[^"]*bin\\mq\.ps1"') 'prune trigger: the child is node lib\hidden-run.js (no window ever) running this host''s `mq job -Prune -Apply -Auto -Machine ssh1`'
Assert-True ($line.Cwd -eq $S.Dir -and $line.Top -eq $S.Top -and $line.Log -eq (Join-Path $S.Dir 'prune-ssh1.out.log')) 'prune trigger (S2): the child starts in the jobs folder (never a worktree), is told the clone''s top (here no git: the state''s own top), and writes its output to prune-<machine>.out.log in the jobs folder'
$SNo = New-PruneState; $calls2 = New-Object Collections.ArrayList
$SNo.PruneStart = { param($line) [void]$calls2.Add($line); 1 }.GetNewClosure()
[void](@(& { Invoke-AutoPruneAfterJob $SNo } 6>&1))
Assert-True ($calls2.Count -eq 0) 'prune trigger: a worker the job did not run on is not pruned'
$SNo.Attempted['ssh2'] = $true; $SNo.Fake = 'x'
[void](@(& { Invoke-AutoPruneAfterJob $SNo } 6>&1))
Assert-True ($calls2.Count -eq 0) 'prune trigger: a fake run starts none'
$SNo.Fake = ''
$old = $env:MQ_REMOTE_RUN; $env:MQ_REMOTE_RUN = '20261214-120000-ab12'
try { [void](@(& { Invoke-AutoPruneAfterJob $SNo } 6>&1)) } finally { if ($null -eq $old) { Remove-Item Env:MQ_REMOTE_RUN -ErrorAction SilentlyContinue } else { $env:MQ_REMOTE_RUN = $old } }
Assert-True ($calls2.Count -eq 0) 'prune trigger: inside a worker''s runner (MQ_REMOTE_RUN) none starts'
Write-PruneStamp $SNo 'ssh2' 'x' $true ([DateTime]::UtcNow.AddHours(-1))
[void](@(& { Invoke-AutoPruneAfterJob $SNo } 6>&1))
Assert-True ($calls2.Count -eq 0) 'prune trigger: pruned an hour ago: none'
$SOff.Attempted['ssh1'] = $true; $calls3 = New-Object Collections.ArrayList
$SOff.PruneStart = { param($line) [void]$calls3.Add($line); 1 }.GetNewClosure()
[void](@(& { Invoke-AutoPruneAfterJob $SOff } 6>&1))
Assert-True ($calls3.Count -eq 0) 'prune trigger: Auto = $false starts none'
# a child that cannot be started: a warning line, no error, no output in the pipeline: the job's result stands
$SBad = New-PruneState; $SBad.Attempted['ssh1'] = $true
$SBad.PruneStart = { param($line) throw 'no process can be made' }
$o = @(& { Invoke-AutoPruneAfterJob $SBad } 6>&1)
$txt = (@($o | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { "$_" }) -join "`n")
Assert-True ($txt -match "job: warning: the automatic prune of ssh1 could not start \(no process can be made\); the job is not affected" -and @($o | Where-Object { $_ -isnot [Management.Automation.InformationRecord] }).Count -eq 0) 'prune trigger: a child that fails to start is one warning line and nothing else'
$SNode = New-PruneState; $SNode.Attempted['ssh1'] = $true; $SNode.Ranking.Dispatcher.Node = 'no-such-node-program-qp'
$o = @(& { Invoke-AutoPruneAfterJob $SNode } 6>&1)
$txt = (@($o | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { "$_" }) -join "`n")
Assert-True ($txt -match "could not start \('no-such-node-program-qp' was not found" -and @($o | Where-Object { $_ -isnot [Management.Automation.InformationRecord] }).Count -eq 0) 'prune trigger: no Node program for hidden-run.js: a warning that names it'

# Q7c M3: admission and the prune measure a machine's disk by the same floor (the machine's own MinFreeGb, else the ranking's, else 20)
$S3 = New-PruneState 'Free = @{ MinFreeGb = 20 }'
$mLow = [pscustomobject]@{ Name = 'ssh1'; Transport = 'ssh'; MinFreeGb = 5 }; $mHigh = [pscustomobject]@{ Name = 'ssh1'; Transport = 'ssh'; MinFreeGb = 50 }
Write-PruneStamp $S3 'ssh1' 'x' $true $now.AddMinutes(-30)
Write-TestProbe $S3 'ssh1' 17
$f = Get-MachineFree ([pscustomobject]@{ Ok = $true; FreeGb = 17; Busy = ''; Ac = 'yes' }) '' 0 $S3.Ranking $now $mLow
Assert-True ($f.Free -and -not (Get-PruneDue $S3 $mLow $now).Due) 'disk floor: a machine with its own MinFreeGb 5 (ranking 20) at 17 GB free: admitted, and the prune is not due (one floor)'
Write-TestProbe $S3 'ssh1' 30
$f = Get-MachineFree ([pscustomobject]@{ Ok = $true; FreeGb = 30; Busy = ''; Ac = 'yes' }) '' 0 $S3.Ranking $now $mHigh
$d = Get-PruneDue $S3 $mHigh $now
Assert-True (-not $f.Free -and $f.Reason -match '^disk: 30 GB free' -and $d.Due -and $d.Why -match 'under 60 GB') 'disk floor: MinFreeGb 50 at 30 GB free (ranking 20): refused for its disk (the machine''s floor applies), and the prune is due by disk'
# a worker refused for its disk gets no job, so none ends there: the wait loop starts its prune (Invoke-AutoPruneOnDisk through ctx.PruneDisk), not more than once per 10 min
function New-DiskPrune($S) { $c = New-Object Collections.ArrayList; $S.PruneStart = { param($line) [void]$c.Add($line); 4242 }.GetNewClosure(); , $c }
$script:PruneDiskNext = @{}
$SD = New-PruneState; Write-TestProbe $SD 'ssh1' 5; $cD = New-DiskPrune $SD
[void](@(& { Invoke-AutoPruneOnDisk $SD $SD.Machines[0] } 6>&1))
Assert-True ($cD.Count -eq 1 -and $cD[0].Args -match '"-Machine" "ssh1"$') 'disk prune: a worker refused for its disk (5 GB free, never pruned) gets its prune started'
[void](@(& { Invoke-AutoPruneOnDisk $SD $SD.Machines[0] } 6>&1))
Assert-True ($cD.Count -eq 1) 'disk prune: the next round does not start a second one (at most one per 10 minutes per machine)'
$script:PruneDiskNext = @{}
$SD2 = New-PruneState; Write-TestProbe $SD2 'ssh1' 100; $cD2 = New-DiskPrune $SD2
Write-PruneStamp $SD2 'ssh1' 'x' $true ([DateTime]::UtcNow.AddHours(-1))
[void](@(& { Invoke-AutoPruneOnDisk $SD2 $SD2.Machines[0] } 6>&1))
Assert-True ($cD2.Count -eq 0) 'disk prune: a machine that is not due (pruned an hour ago, disk fine) starts none'
$script:PruneDiskNext = @{}
$SD3 = New-PruneState 'Jobs = @{ Prune = @{ Auto = $false } }'; Write-TestProbe $SD3 'ssh1' 5; $cD3 = New-DiskPrune $SD3
[void](@(& { Invoke-AutoPruneOnDisk $SD3 $SD3.Machines[0] } 6>&1)); [void](@(& { Invoke-AutoPruneOnDisk $SD3 $SD3.Machines[2] } 6>&1))
$SD3b = New-PruneState; Write-TestProbe $SD3b 'ssh1' 5; $SD3b.Fake = 'x'; $cD3b = New-DiskPrune $SD3b
[void](@(& { Invoke-AutoPruneOnDisk $SD3b $SD3b.Machines[0] } 6>&1)); $SD3c = New-PruneState; $cD3c = New-DiskPrune $SD3c
[void](@(& { Invoke-AutoPruneOnDisk $SD3c $SD3c.Machines[2] } 6>&1))
Assert-True ($cD3.Count -eq 0 -and $cD3b.Count -eq 0 -and $cD3c.Count -eq 0) 'disk prune: none with Auto = $false, in a fake run, or for the dispatcher'
$script:PruneDiskNext = @{}
$SD4 = New-PruneState; Write-TestProbe $SD4 'ssh1' 5; $SD4.PruneStart = { param($line) throw 'no process can be made' }
$oD4 = @(& { Invoke-AutoPruneOnDisk $SD4 $SD4.Machines[0] } 6>&1)
Assert-True (@($oD4 | Where-Object { $_ -isnot [Management.Automation.InformationRecord] }).Count -eq 0 -and "$($oD4 -join ' ')" -match 'could not start \(no process can be made\)') 'disk prune: a child that cannot start is one warning line, no error'
# the wait loop itself: a ticket for a worker whose disk is low calls ctx.PruneDisk for it (a round never waits on it)
$script:PruneDiskNext = @{}
$rkL = Import-Ranking (Join-Path $PSScriptRoot 'fixtures\ranking.psd1')
$mL = [pscustomobject]@{ Name = 'builder'; Slots = 1; Transport = 'ssh'; Os = 'windows' }
$rkL = Expand-RankingForMachines $rkL @($mL)
$qdL = Join-Path (New-TestRoot) 'q'; Initialize-JobsDir $qdL
$pruned = New-Object Collections.ArrayList
$ctxL = @{ Dir = $qdL; Worktree = 'w-disk'; Class = 'shell-test'; Command = @('x'); Machines = @($mL); Ranking = $rkL; Toolchain = 'R'; Now = { Get-Date }
    Probe = { param($m) [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 5; MemFreeGb = 32; CpuPct = 5; Busy = 'none'; Ac = 'yes'; Runners = 0; Time = [DateTime]::UtcNow.Ticks; DownSince = 0 } }
    Attempt = { param($m, $cmd, $ticket, $rid) @{ Code = 0; Abandoned = $false } }; Say = { param($s) }; PollMs = 20; Group = ''; Only = ''; IdleMs = 0; RetryPauseMs = 0; UnreachableSeconds = 2
    PruneDisk = { param($m) [void]$pruned.Add("$($m.Name)") }.GetNewClosure() }
$codeL = -99; try { $codeL = [int]@(Invoke-JobQueue $ctxL)[-1] } catch { }
Assert-True ($codeL -eq 3 -and $pruned.Count -ge 1 -and @($pruned | Where-Object { $_ -ne 'builder' }).Count -eq 0) "wait loop: a worker refused for its disk (5 GB free, floor 20) is handed to ctx.PruneDisk (exit $codeL, $($pruned.Count) call(s))"

# the detached start: no window, and none of the caller's pipes (a caller that reads this process's output to the end does not wait for the child)
. (Join-Path $repo 'lib\job-object.ps1')
$dtDir = New-TestRoot
$psText = ". '$((Join-Path $repo 'lib\job-object.ps1'))'; `$p = Start-DetachedHidden '$env:SystemRoot\System32\PING.EXE' '-n 40 127.0.0.1' '$dtDir' '$dtDir\ping.log'; Write-Output ('pid=' + `$p)"
$psi = New-Object Diagnostics.ProcessStartInfo $pruneHost, "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($psText)))"
$psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
$sw = [Diagnostics.Stopwatch]::StartNew()
$sp = [Diagnostics.Process]::Start($psi)
$errT = $sp.StandardError.ReadToEndAsync(); $outText = $sp.StandardOutput.ReadToEnd(); [void]$sp.WaitForExit(60000)
$readSec = $sw.Elapsed.TotalSeconds
$childPid = if ($outText -match 'pid=(\d+)') { [int]$Matches[1] } else { 0 }
$child = $null; try { $child = [Diagnostics.Process]::GetProcessById($childPid); [void]$child.Handle } catch { }      # (a held handle keeps the pid ours)
$alive = [bool]($childPid -gt 0 -and $child -and -not $child.HasExited)
Assert-True ($childPid -gt 0 -and $alive -and $readSec -lt 30) "detached start: the child (ping, 40 s) lives on after its starter ended, and a reader of the starter's output got its end at once ($([int]$readSec) s): the child holds none of its pipes"
if ($alive) { try { $child.Kill() } catch { } }
$winText = 'Add-Type -MemberDefinition ''[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow(); [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);'' -Name K -Namespace W; $h = [W.K]::GetConsoleWindow(); Write-Output (''win='' + $h.ToInt64() + '' visible='' + [W.K]::IsWindowVisible($h)); Write-Output ''done'''
$hLog = "$dtDir\hidden.log"
$hPid = Start-DetachedHidden $pruneHost "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($winText)))" $dtDir $hLog
$until = [DateTime]::UtcNow.AddSeconds(90)
while ([DateTime]::UtcNow -lt $until -and -not ((Test-Path $hLog) -and ((Get-Content $hLog -Raw -ErrorAction SilentlyContinue) -match 'done'))) { Start-Sleep -Milliseconds 200 }
$hText = if (Test-Path $hLog) { Get-Content $hLog -Raw } else { '' }
Assert-True ($hPid -gt 0 -and $hText -match '(?m)^win=\d+ visible=False\s*$') 'detached start: the child has no visible console window (CREATE_NO_WINDOW) and its output went to the log file'

# the child (`-Prune -Apply -Auto`): lock, the real prune as a held worker with a cap, stamp, one log line
function New-WorkerStub([string]$script) { @{ Exe = $pruneHost; Args = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script)))" } }
$S = New-PruneState; $S.Machines = @($S.Machines[0])
$S.PruneWorker = New-WorkerStub '[IO.File]::WriteAllText($env:MQ_PRUNE_SUMMARY, ''{"folders":3,"freedMb":2048,"refs":2,"bases":1,"gc":"ok"}''); exit 0'
$o = @(& { Invoke-AutoPruneChild $S } 6>&1)
$code = @($o | Where-Object { $_ -is [int] })[-1]
$st = Read-PruneStamp $S 'ssh1'
Assert-True ($code -eq 0 -and $st.Ok -and $st.Result -eq '3 folders, 2.0 GB freed') 'prune child: the worker''s summary becomes the stamp''s result (3 folders, 2.0 GB freed), exit 0'
Assert-True (-not (Test-PruneRunning $S.Dir 'ssh1') -and -not (Test-Path (Join-Path $S.Dir 'prune-ssh1.summary.json'))) 'prune child: the lock is released and the summary file is gone'
Assert-Match ([IO.File]::ReadAllText((Join-Path $S.Dir 'prune.log'))) '(?m)^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ ssh1: 3 folders, 2\.0 GB freed$' 'prune child: one line in prune.log'
$S.PruneWorker = New-WorkerStub '[IO.File]::WriteAllText($env:MQ_PRUNE_SUMMARY, ''{"folders":0,"freedMb":0,"refs":0,"bases":0,"gc":"failed|exit 128"}''); exit 0'
[void](@(& { Invoke-AutoPruneChild $S } 6>&1))
Assert-Equal (Read-PruneStamp $S 'ssh1').Result '0 folders, 0.0 GB freed; git gc failed: exit 128' 'prune child: a failed git gc is named in the result and does not fail the prune'
$S.PruneWorker = New-WorkerStub 'exit 3'
[void](@(& { Invoke-AutoPruneChild $S } 6>&1))
$st = Read-PruneStamp $S 'ssh1'
Assert-True (-not $st.Ok -and $st.Result -match '^failed \(exit 3\); see prune-ssh1\.out\.log$') 'prune child: a worker that fails is the stamp''s result (Ok false)'
# the cap: a worker that runs on is ended with its whole tree and the result says so
$S.PruneCapSeconds = 3
$mkPrune = Get-Random -Minimum 1000 -Maximum 58000
$S.PruneWorker = @{ Exe = "$env:SystemRoot\System32\PING.EXE"; Args = "-n 120 -l $mkPrune 127.0.0.1" }
$swc = [Diagnostics.Stopwatch]::StartNew()
[void](@(& { Invoke-AutoPruneChild $S } 6>&1))
$st = Read-PruneStamp $S 'ssh1'
$left = @(Get-CimInstance Win32_Process -Filter "Name = 'PING.EXE'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match "-l $mkPrune 127\.0\.0\.1" })
Assert-True (-not $st.Ok -and $st.Result -eq 'ended after the 3 s cap' -and $swc.Elapsed.TotalSeconds -lt 60 -and $left.Count -eq 0) 'prune child: a worker past the cap is ended with its tree (no process of it is left) and the stamp says "ended after the 3 s cap"'
# another prune of the machine runs: nothing to do, no stamp change
$before = Read-PruneStamp $S 'ssh1'
$lk = Enter-PruneLock $S.Dir 'ssh1'
$o = @(& { Invoke-AutoPruneChild $S } 6>&1)
$lk.Dispose()
$after = Read-PruneStamp $S 'ssh1'
Assert-True (@($o | Where-Object { $_ -is [int] })[-1] -eq 0 -and $after.Last -eq $before.Last -and (@($o | ForEach-Object { "$_" }) -join "`n") -match 'another prune of it is running') 'prune child: the lock is held by a live owner: it does nothing, exits 0, the stamp is as it was'
$SMany = New-PruneState
$o = @(& { Invoke-AutoPruneChild $SMany } 6>&1)
Assert-True (@($o | Where-Object { $_ -is [int] })[-1] -eq 1 -and (@($o | ForEach-Object { "$_" }) -join "`n") -match '-Auto prunes exactly one worker') 'prune child: more than one worker (no -Machine) is a refusal, exit 1'

# ---- Q7e: the stamp is per machine and clone (M2), the lock waits out a due-check (L1), a failed or skipped prune is tried again within the hour (L2), -Auto is the child's (L3), the log keeps its lines ----
# M2: two projects (two clones) on one jobs folder: the one's prune says nothing of the other's folders
$SA = New-PruneState; $SB = New-PruneState; $SB.Dir = $SA.Dir; $mA = $SA.Machines[0]
Write-PruneStamp $SA 'ssh1' '3 folders, 1.0 GB freed' $true $now.AddMinutes(-1)
$dA = Get-PruneDue $SA $mA $now; $dB = Get-PruneDue $SB $mA $now
Assert-True (-not $dA.Due -and $dB.Due -and $dB.Why -match 'no earlier prune') 'prune stamp (M2): project A pruned a minute ago: A is not due, project B (another clone, same jobs folder and machine) was never pruned and IS due'
Write-PruneStamp $SB 'ssh1' 'x' $true $now.AddHours(-25)
Assert-True (-not (Get-PruneDue $SA $mA $now).Due -and (Get-PruneDue $SB $mA $now).Due -and @(Get-ChildItem $SA.Dir -Filter 'prune-ssh1-*.json').Count -eq 2) 'prune stamp (M2): B pruned 25 h ago is due by age while A (a minute ago) still is not: each clone has its own stamp file'
Write-PruneStamp $SA 'ssh1' 'x' $true $now.AddMinutes(-30); Write-PruneStamp $SB 'ssh1' 'x' $true $now.AddMinutes(-2); Write-TestProbe $SA 'ssh1' 5
Assert-True ((Get-PruneDue $SA $mA $now).Due -and (Get-PruneDue $SA $mA $now).Why -match '^disk:' -and -not (Get-PruneDue $SB $mA $now).Due) 'prune stamp (M2): the disk trigger reads the same per-clone stamp: A (30 min ago) is due by disk, B (2 min ago) is not'
Assert-Match (Get-PruneStatusText $SB 'ssh1') '^\d{4}-\d\d-\d\d \d\d:\d\d \(x\)$' 'prune status (M2): the row shows this clone''s stamp'
$SC = New-PruneState; $SC.Dir = $SA.Dir; $SC.Top = $SA.Top
Assert-True ((Get-PruneStampPath $SC 'ssh1') -eq (Get-PruneStampPath $SA 'ssh1') -and (Get-PruneStampPath $SA 'ssh1') -ne (Get-PruneStampPath $SA 'ssh2')) 'prune stamp (M2): the same clone (the same top) gives the same file, another machine another file'
# L1: a due-check that holds the lock file for an instant must not make the child give up as if a prune ran
$ldir = New-TestRoot; $lpath = Get-PrunePath $ldir 'ssh1' 'lock'
$held = New-Object Threading.ManualResetEventSlim $false
$ps = [powershell]::Create().AddScript({ param($p, $ev) $f = New-Object IO.FileStream $p, 'OpenOrCreate', 'ReadWrite', 'None'; $ev.Set(); [Threading.Thread]::Sleep(400); $f.Dispose() }).AddArgument($lpath).AddArgument($held)
$h = $ps.BeginInvoke(); [void]$held.Wait(20000)
$got = Enter-PruneLock $ldir 'ssh1' 10000
[void]$ps.EndInvoke($h); $ps.Dispose()
Assert-True ($null -ne $got) 'prune lock (L1): a due-check that holds the lock file for an instant (Test-PruneRunning) is waited out: the lock is taken'
if ($got) { $got.Dispose() }
$own = Enter-PruneLock $ldir 'ssh1'; $sw = [Diagnostics.Stopwatch]::StartNew(); $none = Enter-PruneLock $ldir 'ssh1' 300
Assert-True ($null -eq $none -and $sw.ElapsedMilliseconds -ge 250) 'prune lock (L1): a live owner is still "another prune runs": nothing after the wait'
$own.Dispose()
# L2: a failed or skipped prune keeps the old Last and sets Tried: tried again after an hour (disk: 10 minutes), not after a day
$SL = New-PruneState; $mL2 = $SL.Machines[0]
Write-PruneStamp $SL 'ssh1' '1 folders, 1.0 GB freed' $true $now.AddHours(-30)
Write-PruneStamp $SL 'ssh1' 'failed (exit 3)' $false $now.AddMinutes(-5)
$stL = Read-PruneStamp $SL 'ssh1'
Assert-True ([Math]::Abs(($stL.Last - $now.AddHours(-30)).TotalSeconds) -lt 1 -and [Math]::Abs(($stL.Tried - $now.AddMinutes(-5)).TotalSeconds) -lt 1 -and -not $stL.Ok -and -not (Get-PruneDue $SL $mL2 $now).Due) 'prune stamp (L2): a failed prune keeps the old Last (30 h ago) and sets Tried (5 min ago): not due again for an hour'
Write-PruneStamp $SL 'ssh1' 'skipped: machine not available' $true $now.AddMinutes(-61) $false
$dL = Get-PruneDue $SL $mL2 $now; $stL = Read-PruneStamp $SL 'ssh1'
Assert-True ($dL.Due -and $dL.Why -match 'last prune 30 h ago' -and $stL.Ok -and $stL.Tried -and [Math]::Abs(($stL.Last - $now.AddHours(-30)).TotalSeconds) -lt 1) 'prune stamp (L2): a skipped prune (Ok, not counted) is the same: Last stays, Tried is set, and an hour later it is due by age again'
Write-PruneStamp $SL 'ssh1' 'failed (exit 3)' $false $now.AddMinutes(-5); Write-TestProbe $SL 'ssh1' 5
Assert-True (-not (Get-PruneDue $SL $mL2 $now).Due) 'prune stamp (L2): a failed try 5 min ago is not repeated by the disk trigger either (10-minute floor on Tried)'
Write-PruneStamp $SL 'ssh1' 'failed (exit 3)' $false $now.AddMinutes(-11)
Assert-True ((Get-PruneDue $SL $mL2 $now).Due -and (Get-PruneDue $SL $mL2 $now).Why -match '^disk:') 'prune stamp (L2): a failed try 11 min ago and a low disk: due by disk'
$SN = New-PruneState; Write-PruneStamp $SN 'ssh1' 'failed (exit 3)' $false $now.AddMinutes(-5)
$dN = Get-PruneDue $SN $SN.Machines[0] $now; $stN = Read-PruneStamp $SN 'ssh1'
Write-PruneStamp $SN 'ssh1' 'failed (exit 3)' $false $now.AddMinutes(-61)
Assert-True (-not $dN.Due -and $null -eq $stN.Last -and $stN.Tried -and (Get-PruneDue $SN $SN.Machines[0] $now).Due -and (Get-PruneStatusText $SN 'ssh1') -match '^tried .* \(failed \(exit 3\)\); last done: never$') 'prune stamp (L2): a first prune that failed has a Tried and no Last: not due for an hour, then due; the status row says "tried ...; last done: never"'
$SK = New-PruneState; $SK.Machines = @($SK.Machines[0])
Write-PruneStamp $SK 'ssh1' '2 folders, 0.5 GB freed' $true $now.AddHours(-30)
$SK.PruneWorker = New-WorkerStub '[IO.File]::WriteAllText($env:MQ_PRUNE_SUMMARY, ''{"skipped":"machine not available (maintenance)"}''); exit 0'
[void](@(& { Invoke-AutoPruneChild $SK } 6>&1))
$stK = Read-PruneStamp $SK 'ssh1'
Assert-True ($stK.Ok -and $stK.Result -eq 'skipped: machine not available (maintenance)' -and $stK.Tried -and [Math]::Abs(($stK.Last - $now.AddHours(-30)).TotalSeconds) -lt 1 -and -not (Get-PruneDue $SK $SK.Machines[0] $now).Due) 'prune child (L2): a skipped prune (the machine was not available) is no prune done: Last stays 30 h ago, Tried is now, not due again for an hour'
$SK.PruneWorker = New-WorkerStub 'exit 3'
[void](@(& { Invoke-AutoPruneChild $SK } 6>&1)); $stK = Read-PruneStamp $SK 'ssh1'
Assert-True (-not $stK.Ok -and $stK.Tried -and [Math]::Abs(($stK.Last - $now.AddHours(-30)).TotalSeconds) -lt 1) 'prune child (L2): a failed worker keeps Last as well'
$SK.PruneWorker = New-WorkerStub '[IO.File]::WriteAllText($env:MQ_PRUNE_SUMMARY, ''{"folders":1,"freedMb":1024,"refs":0,"bases":0,"gc":"ok"}''); exit 0'
[void](@(& { Invoke-AutoPruneChild $SK } 6>&1)); $stK = Read-PruneStamp $SK 'ssh1'
Assert-True ($stK.Ok -and -not $stK.Tried -and ([DateTime]::UtcNow - $stK.Last).TotalMinutes -lt 2) 'prune child (L2): a prune that ran to its end sets Last = now and clears Tried'
# N2 (Q8e): a child that gets the lock after another prune of the clone ended (the stamp is newer than the child's start) did what it was started for: it logs "pruned meanwhile" and does nothing
$SM = New-PruneState; $SM.Machines = @($SM.Machines[0]); $marker = Join-Path $SM.Dir 'worker-ran.txt'
$SM.PruneWorker = New-WorkerStub "[IO.File]::WriteAllText('$marker', 'x'); exit 0"
$SM.ChildStartUtc = [DateTime]::UtcNow.AddMinutes(-1)
Write-PruneStamp $SM 'ssh1' '1 folders, 1.0 GB freed' $true ([DateTime]::UtcNow.AddSeconds(-10))
$o = @(& { Invoke-AutoPruneChild $SM } 6>&1)
$ranA = Test-Path -LiteralPath $marker
Assert-True (-not $ranA -and (@($o | ForEach-Object { "$_" }) -join "`n") -match 'pruned meanwhile' -and @($o | Where-Object { $_ -is [int] })[-1] -eq 0 -and [IO.File]::ReadAllText((Join-Path $SM.Dir 'prune.log')) -match 'ssh1: pruned meanwhile' -and -not (Test-PruneRunning $SM.Dir 'ssh1')) 'prune child (N2): a stamp of the clone newer than the child''s start: "pruned meanwhile", the worker does not run, exit 0, the lock is released'
Write-PruneStamp $SM 'ssh1' 'failed (exit 3)' $false ([DateTime]::UtcNow.AddSeconds(-5))
[void](@(& { Invoke-AutoPruneChild $SM } 6>&1)); $ranB = Test-Path -LiteralPath $marker
Assert-True (-not $ranB) 'prune child (N2): a failed try (Tried) newer than the start counts as well'
Write-PruneStamp $SM 'ssh1' 'x' $true ($SM.ChildStartUtc.AddSeconds(-30))      # (from the start, not from now: a slow machine must not make it newer)
[void](@(& { Invoke-AutoPruneChild $SM } 6>&1)); $ranC = Test-Path -LiteralPath $marker
Assert-True $ranC 'prune child (N2): a stamp older than the child''s start (a prune that ended before it began) does not stop it'
Remove-Item -LiteralPath $marker -Force
Write-PruneStamp $SM 'ssh1' 'x' $true ([DateTime]::UtcNow.AddDays(3))
[void](@(& { Invoke-AutoPruneChild $SM } 6>&1)); $ranD = Test-Path -LiteralPath $marker
Assert-True $ranD 'prune child (N2): a stamp from the future (the clock stepped back) says nothing: the child runs'
# N3 (Q8e): a prune that freed under 1 GB while the disk stays low frees little again: the disk trigger waits an hour after it, not 10 minutes (the age trigger is the same)
$SF = New-PruneState; $mF = $SF.Machines[0]; Write-TestProbe $SF 'ssh1' 5
Write-PruneStamp $SF 'ssh1' '0 folders, 0.1 GB freed' $true $now.AddMinutes(-30) $true 100
$dF1 = Get-PruneDue $SF $mF $now; $stF = Read-PruneStamp $SF 'ssh1'
Write-PruneStamp $SF 'ssh1' 'failed (exit 3)' $false $now.AddMinutes(-15)
$dF2 = Get-PruneDue $SF $mF $now; $stF2 = Read-PruneStamp $SF 'ssh1'
Write-PruneStamp $SF 'ssh1' '0 folders, 0.1 GB freed' $true $now.AddMinutes(-61) $true 100
$dF3 = Get-PruneDue $SF $mF $now
Write-PruneStamp $SF 'ssh1' '2 folders, 2.0 GB freed' $true $now.AddMinutes(-30) $true 2048
$dF4 = Get-PruneDue $SF $mF $now
Write-PruneStamp $SF 'ssh1' 'old stamp' $true $now.AddMinutes(-30)
$dF5 = Get-PruneDue $SF $mF $now; $stF5 = Read-PruneStamp $SF 'ssh1'
Assert-True (-not $dF1.Due -and $stF.FreedMb -eq 100 -and -not $dF2.Due -and $stF2.FreedMb -eq 100 -and $dF3.Due -and $dF3.Why -match '^disk:' -and $dF4.Due -and $dF4.Why -match '^disk:' -and $dF5.Due -and $null -eq $stF5.FreedMb) 'prune stamp (N3): after a prune that freed 0.1 GB a low disk waits an hour (30 min: not due; a failed try after it keeps the FreedMb; 61 min: due); after one that freed 2 GB, or a stamp with no FreedMb, the 10-minute floor stays'
$SQ = New-PruneState; $SQ.Machines = @($SQ.Machines[0])
$SQ.PruneWorker = New-WorkerStub '[IO.File]::WriteAllText($env:MQ_PRUNE_SUMMARY, ''{"folders":1,"freedMb":300,"refs":0,"bases":0,"gc":"ok"}''); exit 0'
[void](@(& { Invoke-AutoPruneChild $SQ } 6>&1)); $stQ = Read-PruneStamp $SQ 'ssh1'
$SQ.PruneWorker = New-WorkerStub '[IO.File]::WriteAllText($env:MQ_PRUNE_SUMMARY, ''{"skipped":"machine not available (x)"}''); exit 0'
[void](@(& { Invoke-AutoPruneChild $SQ } 6>&1)); $stQ2 = Read-PruneStamp $SQ 'ssh1'
Assert-True ($stQ.FreedMb -eq 300 -and $stQ2.FreedMb -eq 300 -and $stQ2.Tried) 'prune child (N3): the stamp holds what the prune freed (FreedMb 300), a skipped try keeps it'
# L3: -Auto is the child's: refused by hand (it would delete without -Apply), refused without -Prune
$env3 = @{ MQ_MACHINES = $mhome; MQ_PROJECT_CONFIG = $proj; MQ_JOBS_DIR = (Join-Path $jobs 'state-l3'); MQ_REMOTE_RUN = ''; MQ_PRUNE_CHILD = '' }
$r1 = Invoke-Main @('-Prune', '-Auto', '-Machine', 'builder') $env3
$r2 = Invoke-Main @('-Prune', '-Apply', '-Auto', '-Machine', 'builder') $env3
$env3c = @{} + $env3; $env3c.MQ_PRUNE_CHILD = '1'
$r3 = Invoke-Main @('-Auto', '--', 'make') $env3c
$r4 = Invoke-Main @('-Prune', '-Apply', '-Auto', '-Machine', 'nosuch') $env3c
Assert-True ($r1.Code -eq 2 -and $r1.Text -match 'refused' -and $r2.Code -eq 2 -and $r3.Code -eq 2 -and $r4.Code -eq 1 -and $r4.Text -match "no machine 'nosuch'") 'prune -Auto (L3): without -Apply, without MQ_PRUNE_CHILD=1 or without -Prune it is refused (exit 2, nothing deleted); with all three it goes on (here to the unknown machine)'
$SE = New-PruneState; $SE.Attempted['ssh1'] = $true; $script:envSeen = $null
$SE.PruneStart = { param($line) $script:envSeen = $env:MQ_PRUNE_CHILD; 1 }
[void](@(& { Invoke-AutoPruneAfterJob $SE } 6>&1))
Assert-True ($script:envSeen -eq '1' -and -not $env:MQ_PRUNE_CHILD) 'prune -Auto (L3): the trigger sets MQ_PRUNE_CHILD=1 for the child it starts and puts the environment back'
$SE.PruneStart = { param($line) $script:topSeen = $env:MQ_PRUNE_TOP; 1 }
[void](@(& { Invoke-AutoPruneAfterJob $SE } 6>&1))
Assert-True ($script:topSeen -eq $SE.Top -and -not $env:MQ_PRUNE_TOP) 'prune child (S2): the trigger sets MQ_PRUNE_TOP (the clone) for the child it starts and puts the environment back'
# Q8c-6: the child takes the Prefix of the job that started it (the config of the clone's main worktree may have another on this branch: every folder would be foreign)
$SE.Prefix = 'branchp'; $script:prefixSeen = $null; $env:MQ_PRUNE_PREFIX = 'outer'
$SE.PruneStart = { param($line) $script:prefixSeen = $env:MQ_PRUNE_PREFIX; 1 }
[void](@(& { Invoke-AutoPruneAfterJob $SE } 6>&1))
$seenOuter = $script:prefixSeen; $prefixBack = $env:MQ_PRUNE_PREFIX; Remove-Item Env:MQ_PRUNE_PREFIX -ErrorAction SilentlyContinue
$script:prefixSeen = $null
[void](@(& { Invoke-AutoPruneAfterJob $SE } 6>&1))
Assert-True ($seenOuter -eq 'branchp' -and $prefixBack -eq 'outer' -and $script:prefixSeen -eq 'branchp' -and -not $env:MQ_PRUNE_PREFIX) 'prune child (Q8c-6): the trigger sets MQ_PRUNE_PREFIX to the job''s Prefix for the child it starts and puts the environment back (as it was, or unset)'
if ($null -ne $savedRemoteRun) { $env:MQ_REMOTE_RUN = $savedRemoteRun }
$projP = Join-Path $jobs 'project-prefix.psd1'; Write-TestFile $projP "@{ Name = 'app'; Prefix = 'mainp'; Ranking = '$($rankingFile.Replace("'", "''"))' }"
$envP = @{ MQ_MACHINES = $mhome; MQ_PROJECT_CONFIG = $projP; MQ_JOBS_DIR = (Join-Path $jobs 'state-q8c6'); MQ_REMOTE_RUN = ''; MQ_PRUNE_CHILD = '1'; MQ_PRUNE_PREFIX = '' }
$withPrefix = { param($p) $c = @{} + $envP; $c['MQ_PRUNE_PREFIX'] = $p; $c }
[void](Invoke-Main @('-Prune', '-Apply', '-Auto', '-Machine', 'nosuch') $envP); $prefixNone = Get-RemotePrefix
[void](Invoke-Main @('-Prune', '-Apply', '-Auto', '-Machine', 'nosuch') (& $withPrefix 'branchp')); $prefixSet = Get-RemotePrefix
$rBad = Invoke-Main @('-Prune', '-Apply', '-Auto', '-Machine', 'nosuch') (& $withPrefix 'Bad!')
# (by hand: no MQ_PRUNE_CHILD, the project's Prefix applies; the real prune the child starts has MQ_PRUNE_CHILD=1 and no -Auto: it names the folders, so it takes the job's Prefix too, Q8e H1)
$envHand = & $withPrefix 'branchp'; $envHand['MQ_PRUNE_CHILD'] = ''
$rHand = Invoke-Main @('-Prune', '-Apply', '-Machine', 'nosuch') $envHand; $prefixHand = Get-RemotePrefix
$rWorker = Invoke-Main @('-Prune', '-Apply', '-Machine', 'nosuch') (& $withPrefix 'branchp'); $prefixWorker = Get-RemotePrefix
Set-RemotePrefix 'mq'
Assert-True ($prefixNone -eq 'mainp' -and $prefixSet -eq 'branchp' -and $rBad.Code -eq 1 -and $rBad.Text -match "Prefix 'Bad!' must be" -and $prefixHand -eq 'mainp' -and $prefixWorker -eq 'branchp') 'prune child (Q8c-6): with MQ_PRUNE_PREFIX the -Auto child and the real prune it starts (-Prune -Apply with MQ_PRUNE_CHILD=1) use it instead of the project''s Prefix; without it, or by hand (no MQ_PRUNE_CHILD), the project''s applies; a wrong one is refused like a wrong project Prefix'

# S2: the detached child and its children run for up to 30 minutes: their working folder is the jobs folder, so the worktree the job ran in can be removed at once
$s2Root = New-TestRoot; $s2Main = Join-Path $s2Root 'clone'; $s2Wt = Join-Path $s2Root 'job-wt'; $s2Ctl = Join-Path $s2Root 'control-wt'
git init -q $s2Main 2>$null | Out-Null
git -C $s2Main -c user.name=t -c user.useConfigOnly=false -c "user.email=t" commit -q --allow-empty -m first 2>$null | Out-Null
git -C $s2Main worktree add -q --detach $s2Wt 2>$null | Out-Null
git -C $s2Main worktree add -q --detach $s2Ctl 2>$null | Out-Null
$S2 = New-PruneState; $S2.Top = $s2Wt
$l2 = Get-PruneChildLine $S2 $S2.Machines[0]
Assert-True ($l2.Cwd -eq $S2.Dir -and (Test-Path -LiteralPath (Join-Path $l2.Top '.git') -PathType Container) -and $l2.Top -ne $s2Wt) 'prune child (S2): started from a linked worktree, the child starts in the jobs folder and is told the clone''s main worktree (not the job''s)'
$k1 = Get-PruneCloneKey @{ Top = $s2Wt }; $k2 = Get-PruneCloneKey @{ Top = $l2.Top }
Assert-True ($k1 -match '^[0-9a-f]{8}$' -and $k1 -eq $k2) 'prune child (S2): the stamp key the child computes (from the main worktree) is the key the starting process computes (from its linked worktree)'
$s2Log = Join-Path $S2.Dir 'stub.log'; $ping = "$env:SystemRoot\System32\PING.EXE"
$pidOk = Start-DetachedHidden $ping '-n 60 127.0.0.1' $l2.Cwd $s2Log          # the child's way: started in the jobs folder, runs on
$s2CtlLog = Join-Path $S2.Dir 'stub-ctl.log'
$pidCtl = Start-DetachedHidden $ping '-n 60 127.0.0.1' $s2Ctl $s2CtlLog       # control: started in a worktree
$s2Own = @(foreach ($id in $pidOk, $pidCtl) { try { $o = [Diagnostics.Process]::GetProcessById($id); [void]$o.Handle; $o } catch { } })
# a process takes its working folder while it starts, not at once: both pings have printed before a folder is removed
$s2Up = Wait-Until { (Get-Content -LiteralPath $s2Log -ErrorAction SilentlyContinue) -and (Get-Content -LiteralPath $s2CtlLog -ErrorAction SilentlyContinue) } 60
try {
    $ctlFailed = $false; try { Remove-Item -LiteralPath $s2Ctl -Recurse -Force -ErrorAction Stop } catch { $ctlFailed = $true }
    # (tried until it works: on a loaded machine a scanner or a late git holds the folder for a moment; the child's ping would hold it for its whole 59 s)
    $script:s2Why = ''; $okFailed = -not (Wait-Until { try { if (Test-Path -LiteralPath $s2Wt) { Remove-Item -LiteralPath $s2Wt -Recurse -Force -ErrorAction Stop }; $true } catch { $script:s2Why = "$_"; $false } } 20)
    if (-not $ctlFailed -or $okFailed) { Write-Host "  control removal failed: $ctlFailed; worktree left: $(Test-Path -LiteralPath $s2Wt); last error: $script:s2Why; pings alive: $(@(Get-Process -Id $pidOk, $pidCtl -ErrorAction SilentlyContinue).Count)" }
    Assert-True ($s2Up -and $ctlFailed -and -not $okFailed -and -not (Test-Path -LiteralPath $s2Wt)) 'prune child (S2): the worktree the job ran in is removed while the child runs on (a process started in a worktree holds it: the control fails to remove its own)'
} finally {
    foreach ($p in $s2Own) { try { $p.Kill() } catch { } }
}
# in the child, MQ_PRUNE_TOP is what makes the prune run from the clone: with it a jobs folder is no "not inside a git worktree"
$s2Away = New-TestRoot
$env2 = @{ MQ_MACHINES = $mhome; MQ_PROJECT_CONFIG = $proj; MQ_JOBS_DIR = (Join-Path $jobs 'state-s2'); MQ_REMOTE_RUN = ''; MQ_PRUNE_CHILD = '1'; MQ_PRUNE_TOP = '' }
Set-Location $s2Away
try {
    $rA = Invoke-Main @('-Prune', '-Apply', '-Auto', '-Machine', 'nosuch') $env2
    $env2.MQ_PRUNE_TOP = $s2Main
    $rB = Invoke-Main @('-Prune', '-Apply', '-Auto', '-Machine', 'nosuch') $env2
    $stayed = ((Get-Location).Path -eq $s2Away)
} finally { Set-Location $cwd0 }
Assert-True ($rA.Code -eq 1 -and $rA.Text -match 'not inside a git worktree' -and $rB.Code -eq 1 -and $rB.Text -match "no machine 'nosuch'" -and $stayed) 'prune child (S2): started in a folder that is no worktree, -Auto with MQ_PRUNE_TOP works from the clone it names (and the working folder is put back)'
git -C $s2Main worktree prune 2>$null | Out-Null
# ---- Q8e H1: the child, end to end with no stub. The child runs from the jobs folder (no git there) with MQ_PRUNE_TOP naming the clone; the real prune it starts (`-Prune -Apply`, no -Auto)
# inherits the jobs folder as its process folder, so it too must move to the clone: before, every automatic prune ended "failed (exit 1)" with "job: not inside a git worktree". ----
$h1Mh = New-TestRoot
Write-TestFile (Join-Path $h1Mh 'machines\ssh1.psd1') "@{ Alias = 'ssh1'; Os = 'windows'; Root = 'C:\mq'; Enabled = `$false; DisabledReason = 'h1 test' }"
function Get-PruneStampResult([string]$dir) { $f = @(Get-ChildItem -LiteralPath $dir -Filter 'prune-ssh1-*.json' -ErrorAction SilentlyContinue)[0]; if ($f) { "$((Read-JsonFile $f.FullName).Result)" } else { '(no stamp)' } }
function Read-PruneOutLog([string]$dir) { $f = Join-Path $dir 'prune-ssh1.out.log'; if (Test-Path -LiteralPath $f) { (Get-Content -LiteralPath $f -Raw) } else { '' } }
$h1Dir = New-TestRoot; $h1Jobs = Join-Path $h1Dir 'jobs'; New-Item -ItemType Directory -Path $h1Jobs -Force | Out-Null
$psi = New-Object Diagnostics.ProcessStartInfo $pruneHost, "-NoProfile -ExecutionPolicy Bypass -File `"$mq`" job -Prune -Apply -Auto -Machine ssh1"
$psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.WorkingDirectory = $h1Jobs
foreach ($kv in @{ MQ_PRUNE_CHILD = '1'; MQ_PRUNE_TOP = $s2Main; MQ_PRUNE_PREFIX = 'branchp'; MQ_MACHINES = $h1Mh; MQ_PROJECT_CONFIG = $proj; MQ_JOBS_DIR = $h1Jobs }.GetEnumerator()) { $psi.EnvironmentVariables[$kv.Key] = $kv.Value }
[void]$psi.EnvironmentVariables.Remove('MQ_REMOTE_RUN')
$h1p = [Diagnostics.Process]::Start($psi)
$h1Err = $h1p.StandardError.ReadToEndAsync(); $h1Out = $h1p.StandardOutput.ReadToEndAsync()
if (-not $h1p.WaitForExit(180000)) { & taskkill.exe /PID $h1p.Id /T /F | Out-Null; [void]$h1p.WaitForExit(15000) }
$h1Result = Get-PruneStampResult $h1Jobs
Assert-True ($h1Result -match '^skipped: machine not available' -and $h1p.ExitCode -eq 0) "prune child (H1): the real child and the real worker (no stub), started in a folder that is no git worktree with MQ_PRUNE_TOP naming a clone: the worker finds the clone and the stamp says 'skipped: machine not available' (got '$h1Result'; $((Read-PruneOutLog $h1Jobs) -replace '\s+', ' '))"
# the same through the trigger's own start (Start-AutoPrune: node lib\hidden-run.js, no window), bounded; the child's environment is the starter's
$h1Node = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$SH = New-PruneState; $SH.Top = $s2Main; $SH.Machines = @($SH.Machines[0]); $SH.Ranking.Dispatcher.Node = 'node'
$envSave = @{}; foreach ($k in 'MQ_MACHINES', 'MQ_PROJECT_CONFIG', 'MQ_JOBS_DIR', 'MQ_REMOTE_RUN') { $envSave[$k] = [Environment]::GetEnvironmentVariable($k) }
$shPid = 0; $shProc = $null; $shResult = '(not started)'
try {
    $env:MQ_MACHINES = $h1Mh; $env:MQ_PROJECT_CONFIG = $proj; $env:MQ_JOBS_DIR = $SH.Dir; Remove-Item Env:MQ_REMOTE_RUN -ErrorAction SilentlyContinue
    if ($h1Node) {
        $shPid = [int](Start-AutoPrune $SH $SH.Machines[0])
        try { $shProc = [Diagnostics.Process]::GetProcessById($shPid); [void]$shProc.Handle } catch { }
        $until = [DateTime]::UtcNow.AddSeconds(180)
        # (until there is a result: a read that meets the writer's swap of the file gives an empty one)
        while ([DateTime]::UtcNow -lt $until -and ($shResult = Get-PruneStampResult $SH.Dir) -in '(no stamp)', '') { Start-Sleep -Milliseconds 250 }
    }
} finally {
    foreach ($k in $envSave.Keys) { [Environment]::SetEnvironmentVariable($k, $envSave[$k]) }
    if ($shProc -and -not $shProc.HasExited) { & taskkill.exe /PID $shPid /T /F | Out-Null }
}
Assert-True ($null -ne $h1Node -and $shResult -match '^skipped: machine not available') "prune child (H1): Start-AutoPrune itself (node, hidden-run.js, the detached child, the worker) ends in the stamp 'skipped: machine not available' (got '$shResult'; $((Read-PruneOutLog $SH.Dir) -replace '\s+', ' '))"

# the log: two children that end together keep both lines; the cut to 200 lines happens only past 400
$logDir = New-TestRoot
$fnText = (@('Add-PruneLogLine', 'Test-FileContention', 'Format-MqOneLine', 'Write-AtomicText') | ForEach-Object { "function $_ { $((Get-Command $_).ScriptBlock.ToString()) }" }) -join "`n"
$spawn = { param($tag) [powershell]::Create().AddScript("param(`$d, `$t)`n$fnText`nfor (`$i = 0; `$i -lt 120; `$i++) { Add-PruneLogLine `$d ('m' + `$t + ' line ' + `$i) }").AddArgument($logDir).AddArgument($tag) }
$w1 = & $spawn 'a'; $w2 = & $spawn 'b'
$i1 = $w1.BeginInvoke(); $i2 = $w2.BeginInvoke(); [void]$w1.EndInvoke($i1); [void]$w2.EndInvoke($i2); $w1.Dispose(); $w2.Dispose()
$logLines = @([IO.File]::ReadAllLines((Join-Path $logDir 'prune.log')))
Assert-True ($logLines.Count -eq 240 -and @($logLines | Where-Object { $_ -match ' ma line ' }).Count -eq 120 -and @($logLines | Where-Object { $_ -match ' mb line ' }).Count -eq 120) "prune.log (nice): two writers that append together lose no line ($($logLines.Count) of 240)"
$logDir2 = New-TestRoot
for ($i = 0; $i -lt 450; $i++) { Add-PruneLogLine $logDir2 "n line $i" }
$logLines2 = @([IO.File]::ReadAllLines((Join-Path $logDir2 'prune.log')))
Assert-True ($logLines2.Count -ge 200 -and $logLines2.Count -le 400 -and $logLines2[-1] -match ' n line 449$' -and $logLines2[0] -notmatch ' n line 0$') "prune.log (nice): cut to the newest 200 only past 400 lines (450 written, $($logLines2.Count) kept, the newest last)"
# N1 (Q8e): the cut rewrites what it read before the lock and the appenders took no lock: a line appended during a cut was lost. Every writer takes prune.log.lock around append and cut:
# 390 lines there, two writers of 300 lines across the cut at 400: of what each writer wrote, the lines from its first kept one on are all there (none lost inside the kept range).
$logDir3 = New-TestRoot
[IO.File]::WriteAllText((Join-Path $logDir3 'prune.log'), ((0..389 | ForEach-Object { "2026-01-01T00:00:00Z seed $_" }) -join "`n") + "`n")
$spawn3 = { param($tag) [powershell]::Create().AddScript("param(`$d, `$t)`n$fnText`nfor (`$i = 0; `$i -lt 300; `$i++) { Add-PruneLogLine `$d ('m' + `$t + ' line ' + `$i) }").AddArgument($logDir3).AddArgument($tag) }
$w1 = & $spawn3 'a'; $w2 = & $spawn3 'b'
$i1 = $w1.BeginInvoke(); $i2 = $w2.BeginInvoke(); [void]$w1.EndInvoke($i1); [void]$w2.EndInvoke($i2); $w1.Dispose(); $w2.Dispose()
$ll3 = @([IO.File]::ReadAllLines((Join-Path $logDir3 'prune.log')))
$holes3 = 0
foreach ($t in 'a', 'b') {
    $nums = @($ll3 | Where-Object { $_ -match " m$t line (\d+)$" } | ForEach-Object { [int]($_ -replace '.* line ', '') })
    if ($nums.Count) { $lo = ($nums | Measure-Object -Minimum).Minimum; $holes3 += (299 - $lo + 1) - $nums.Count } else { $holes3 += 1000 }
}
Assert-True ($holes3 -eq 0 -and $ll3.Count -ge 200 -and $ll3.Count -le 400) "prune.log (N1): two writers of 300 lines across the cut at 400 lose no line inside the kept range ($holes3 lost, $($ll3.Count) kept)"

# the switches
$a = ConvertFrom-JobArgs @('-Prune', '-Apply', '-Auto', '-Machine', 'mac')
Assert-True ($a.Prune -and $a.Apply -and $a.Auto -and $a.Machines[0] -eq 'mac' -and -not $a.Error) 'args: -Prune -Apply -Auto -Machine m'
Assert-True (-not (ConvertFrom-JobArgs @('-Prune', '-Apply')).Auto) 'args: -Auto is off unless given'

# -Prune against a faked agent: the GC line, the summary file the child reads, the folders and the freed size counted from the deleted rows
function Resolve-Machine($cfg, $name) { [pscustomobject]@{ Name = $name; Transport = 'ssh' } }
function Invoke-Agent($m, [string]$action, $vars = @{}, [int]$timeoutSec = 60) {
    $script:AgentVars = $vars; $script:AgentTimeout = $timeoutSec
    $out = @('WT|old-a|2048|1700000000|stale|1', 'WT|old-b|1024|1700000000|stale|1', 'WT|keep-c|500|1700000000|keep|0', 'WT|busy-d|100|1700000000|locked|0', 'BASES|2|deleted', 'REFS|4|deleted', 'GC|failed|exit 1', 'RC-OK pruned') -join "`n"
    [pscustomobject]@{ Code = 0; Out = $out; Err = ''; Secs = 0; Bytes = 0 }
}
$PSt = New-PruneState; $PSt.Apply = $true; $PSt.Setup = @{ Machines = @{} }; $PSt.Top = $repo
$PSt.Machines = @([pscustomobject]@{ Name = 'ssh1'; Transport = 'ssh'; BudgetGb = 0 })
$sumFile = Join-Path $PSt.Dir 'sum.json'
# N4 (Q8e): the stamps of clones that were moved or deleted go after 30 days (housekeeping of every prune); a younger stamp, the logs and the lock stay
$agedFiles = @{ 'prune-ssh1-0123abcd.json' = 31; 'prune-old-mac-mini-89abcdef.json' = 40; 'prune-ssh1-4567abcd.json' = 29; 'prune-ssh1.out.log' = 40; 'prune-ssh1.summary.json' = 40 }
foreach ($kv in $agedFiles.GetEnumerator()) { $af = Join-Path $PSt.Dir $kv.Key; Write-TestFile $af '{}'; (Get-Item -LiteralPath $af).LastWriteTime = (Get-Date).AddDays(-$kv.Value) }
$oldSum = $env:MQ_PRUNE_SUMMARY; $env:MQ_PRUNE_SUMMARY = $sumFile
try { $o = @(& { Invoke-JobPrune $PSt } 6>&1) } finally { if ($null -eq $oldSum) { Remove-Item Env:MQ_PRUNE_SUMMARY -ErrorAction SilentlyContinue } else { $env:MQ_PRUNE_SUMMARY = $oldSum } }
$txt = (@($o | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { "$_" }) -join "`n")
$sum = Read-JsonFile $sumFile
Assert-True ($txt -match 'git gc --auto in repo\.git: failed: exit 1' -and $txt -match 'old-a .*\(deleted\)') 'prune: the agent''s GC line is printed (a failure is a line), the deleted rows are marked'
Assert-True ($sum.folders -eq 2 -and $sum.freedMb -eq 3072 -and $sum.refs -eq 4 -and $sum.bases -eq 2 -and $sum.gc -eq 'failed|exit 1') 'prune: the summary file holds the deleted folders (2), the MB freed (3072), the refs, the bases and the gc line'
Assert-True (-not (Test-Path -LiteralPath (Join-Path $PSt.Dir 'prune-ssh1-0123abcd.json')) -and -not (Test-Path -LiteralPath (Join-Path $PSt.Dir 'prune-old-mac-mini-89abcdef.json')) -and (Test-Path -LiteralPath (Join-Path $PSt.Dir 'prune-ssh1-4567abcd.json')) -and (Test-Path -LiteralPath (Join-Path $PSt.Dir 'prune-ssh1.out.log')) -and (Test-Path -LiteralPath (Join-Path $PSt.Dir 'prune-ssh1.summary.json'))) 'prune (N4): housekeeping removes the stamp of a clone not pruned for 30 days (machine names with a dash too) and keeps a younger one, the out log and files that are no stamp'
Assert-True ($script:AgentVars.Apply -eq 1 -and $script:AgentVars.BudgetGb -eq 120) 'prune: -Apply goes to the agent as Apply = 1, the budget defaults to 120 GB'
Assert-True ($script:AgentVars.Controller -ceq (Get-ControllerName) -and $script:AgentVars.KeepSec -eq 604800 -and $script:AgentVars.CtlNow -gt 0) 'prune: the agent gets this controller''s name (it judges only our folders), KeepDays in seconds (7 by default) and our clock'
# Q9e: a stamp is kept for 30 days or twice EveryHours when that is longer (a stamp that went early made the next job prune at once); an EveryHours too big for a date is capped at 10 years, not an error
$stampKeep = {
    param([string]$rankingBody, $ages)
    $SE = New-PruneState $rankingBody; $SE.Apply = $true; $SE.Setup = @{ Machines = @{} }; $SE.Top = $repo; $SE.Machines = @([pscustomobject]@{ Name = 'ssh1'; Transport = 'ssh'; BudgetGb = 0 })
    foreach ($kv in $ages.GetEnumerator()) { $af = Join-Path $SE.Dir "prune-ssh1-$($kv.Key).json"; Write-TestFile $af '{}'; (Get-Item -LiteralPath $af).LastWriteTime = (Get-Date).AddDays(-$kv.Value) }
    $res = @(& { Invoke-JobPrune $SE } 6>&1); $code = @($res | Where-Object { $_ -is [int] })[-1]
    $left = @{}; foreach ($kv in $ages.GetEnumerator()) { $left[$kv.Key] = [bool](Test-Path -LiteralPath (Join-Path $SE.Dir "prune-ssh1-$($kv.Key).json")) }
    [pscustomobject]@{ Code = $code; Left = $left }
}
$sk24 = & $stampKeep '' @{ '00000031' = 31; '00000061' = 61 }
$sk2000 = & $stampKeep 'Jobs = @{ Prune = @{ EveryHours = 2000 } }' @{ '00000031' = 31; '00000100' = 100; '00000200' = 200 }
$skHuge = & $stampKeep 'Jobs = @{ Prune = @{ EveryHours = 1e300 } }' @{ '00000031' = 31; '00000400' = 400; '00004000' = 4000 }
Assert-True (-not $sk24.Left['00000031'] -and -not $sk24.Left['00000061']) 'prune (Q9e): with the default EveryHours (24) a stamp is kept 30 days: one of 31 and one of 61 days are removed'
Assert-True ($sk2000.Left['00000031'] -and $sk2000.Left['00000100'] -and -not $sk2000.Left['00000200']) 'prune (Q9e): EveryHours 2000 keeps a stamp for 4000 h (167 days): 31 and 100 days stay (the stamp of a live clone was removed after 30 days, and its next job pruned at once), 200 days goes'
Assert-True ($skHuge.Code -eq 0 -and $skHuge.Left['00000031'] -and $skHuge.Left['00000400'] -and -not $skHuge.Left['00004000']) 'prune (Q9e): an EveryHours no date can hold (1e300) keeps stamps for 10 years at most: 400 days stays, 4000 days goes, no error'

# N3: the agent's prune call ends before the child's cap does (else the stamp says "ended after the cap" while the agent runs on and a second prune starts beside it)
Assert-True ($script:AgentTimeout -eq ((Get-PruneCapSeconds) - 60) -and $script:AgentTimeout -eq (Get-PruneCallSeconds) -and $script:AgentTimeout -gt 0) "prune (N3): the agent call's timeout ($($script:AgentTimeout) s) is the cap ($(Get-PruneCapSeconds) s) less 60 s"

Complete-Tests