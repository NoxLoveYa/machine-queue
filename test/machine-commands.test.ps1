# Tests of the commands of `mq machine` (lib/machine-commands.ps1, lib/machine-state.ps1): the three-line rewrite of disable and enable, the end of a disable on a
# fake clock, the drain wait, add, list, disable, enable, remove, import, the agent probe's checks. In this process, in temp folders, with the transport and the stop of
# a run replaced by hooks: nothing reads ~/.machine-queue and nothing calls a machine.
#   powershell -NoProfile -File test\machine-commands.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'assert.ps1')
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'lib\config.ps1')
. (Join-Path $repo 'lib\machines.ps1')
. (Join-Path $repo 'lib\job-lib.ps1')
. (Join-Path $repo 'lib\job-queue.ps1')
foreach ($v in 'MQ_MACHINES', 'MQ_JOBS_DIR', 'MQ_PROJECT_CONFIG') { Remove-Item -Path "Env:$v" -ErrorAction SilentlyContinue }
# The fake clock: a Monday (2026-12-14), local wall-clock time.
$now = [datetime]'2026-12-14T10:00:00'
$isoFmt = 'yyyy-MM-ddTHH:mm:sszzz'
function At([datetime]$t) { ([DateTimeOffset]$t).ToString($isoFmt, [Globalization.CultureInfo]::InvariantCulture) }
function Get-Text([string]$p) { [IO.File]::ReadAllText($p) }

# ---- the three-line rewrite ----
$commented = "# my machine`n@{`n    Alias = 'box'   # keep me`n    Os = 'windows'; Root = 'C:\mq'`n    # Enabled = `$true  (a comment, not a key)`n    Project = @{ app = @{ Enabled = 5; DisabledReason = 'inner' } }`n}`n"
$off = Set-MachineStateText $commented $false '2030-01-31T14:00:00+01:00' "it's moved"
Assert-Match $off "(?m)^    Enabled = \`$false$" 'disable: Enabled is added after the opening brace'
Assert-Match $off "(?m)^    DisabledUntil = '2030-01-31T14:00:00\+01:00'$" 'disable: DisabledUntil is added'
Assert-Match $off "(?m)^    DisabledReason = 'it''s moved'$" "disable: DisabledReason is added, a quote doubled"
Assert-Match $off "# my machine`n@\{`n" 'the comment above the table stays'
Assert-Match $off "Alias = 'box'   # keep me`n    Os = 'windows'; Root = 'C:\\mq'`n    # Enabled = \`$true  \(a comment, not a key\)`n    Project = @\{ app = @\{ Enabled = 5; DisabledReason = 'inner' \} \}`n\}`n$" 'every other line is as it was, the nested Enabled and DisabledReason too'
$on = Set-MachineStateText $off $true '' ''
Assert-Match $on "(?m)^    Enabled = \`$true$" 'enable: the same line now says $true'
Assert-Match $on "(?m)^    DisabledUntil = ''$" 'enable: the end is cleared'
Assert-Match $on "(?m)^    DisabledReason = ''$" 'enable: the reason is cleared'
Assert-Equal ([regex]::Matches($on, 'Enabled =').Count) 3 'enable: still one Enabled of the table, one in the comment, one nested: no key is added twice'
$again = Set-MachineStateText $on $false '' 'again'
Assert-Equal ([regex]::Matches($again, '(?m)^    Enabled = ').Count) 1 'a second rewrite replaces the lines it added, it adds none'
Assert-Equal (Set-MachineStateText $on $true '' '') $on 'enable of an enabled file is a no-op on the text'

$one = Set-MachineStateText "@{ Transport = 'fake'; Os = 'macos'; Enabled = `$true; DisabledReason = 'x; y' }" $false '' 'new; reason'
Assert-Match $one "Enabled = \`$false; DisabledReason = 'new; reason' \}" 'a one-line table: existing keys are replaced in place, value only'
Assert-Match $one "(?m)^    DisabledUntil = ''$" 'a one-line table: a missing key is added on its own line'
$oneFile = Join-Path (New-TestRoot) 'x.psd1'
Write-TestFile $oneFile $one
Assert-Equal (Import-PowerShellDataFile -LiteralPath $oneFile).DisabledReason 'new; reason' 'and the result still parses, ; in the reason and all'
$crlf = Set-MachineStateText "@{`r`n    Alias = 'a'`r`n}`r`n" $false '' 'r'
Assert-True ($crlf.Contains("`r`n    Enabled = `$false`r`n") -and -not ($crlf -match "[^\r]\n")) 'a CRLF file stays CRLF, line for line'
Assert-Throws { Set-MachineStateText 'no table here' $true } 'no hashtable' 'a file without a table is refused'
$multi = Set-MachineStateText "@{`n    Alias = 'a'`n    Enabled = `$false`n    DisabledReason = 'old'`n    DisabledUntil = ''`n}`n" $true '' ''
Assert-Equal $multi "@{`n    Alias = 'a'`n    Enabled = `$true`n    DisabledReason = ''`n    DisabledUntil = ''`n}`n" 'the lines keep their place and order'

# ---- Set-MachineState: the file, the backup, the refusals ----
$root = New-TestRoot
Write-TestFile (Join-Path $root 'machines\builder.psd1') $commented
Write-TestFile (Join-Path $root 'machines\mini.psd1') "@{ Alias = 'mini'; Os = 'macos'; Root = '~/mq' }"
Assert-True (Set-MachineState $root 'builder' $false '' 'rack move') 'Set-MachineState writes'
$bf = Join-Path $root 'machines\builder.psd1'
Assert-Equal (Get-Text "$bf.bak") $commented 'the old file is kept as <name>.psd1.bak'
Assert-Equal (Import-MqDataFile $bf).DisabledReason 'rack move' 'the new file reads back'
Assert-Equal ((Import-MqDataFile $bf).Project.app.DisabledReason) 'inner' 'the nested keys are untouched'
Assert-True (-not (Get-ChildItem (Join-Path $root 'machines') -Filter '*.tmp')) 'no temp file is left'
Assert-True (-not (Set-MachineState $root 'builder' $false '' 'rack move')) 'the same state again writes nothing'
Assert-Throws { Set-MachineState $root 'builder' $false '' '  ' } 'reason is required' 'a disable needs a reason'
Assert-Throws { Set-MachineState $root 'nosuch' $true } "no machine 'nosuch'" 'an unknown machine is refused'
$legacyFile = Join-Path (New-TestRoot) 'old.psd1'
Write-TestFile $legacyFile "@{ Machines = @{ a = @{ Alias = 'a'; Os = 'windows'; Root = 'C:\mq' } } }"
Assert-Throws { Set-MachineState $legacyFile 'a' $true } "legacy single file \(read only\): run: mq machine import" 'a legacy single file is refused with the command to run'
$broken = Join-Path $root 'machines\broken.psd1'
Write-TestFile $broken "@{ Alias = 'x'`n"
Assert-True (Set-MachineState $root 'broken' $false '' 'r') 'a file that does not parse can still be disabled (the text is rewritten, nothing is checked back)'

# ---- the end of a disable, on the fake clock ----
Assert-Equal (ConvertTo-DisableEnd '2h' '' $now) (At $now.AddHours(2)) '--for 2h'
Assert-Equal (ConvertTo-DisableEnd '30m' '' $now) (At $now.AddMinutes(30)) '--for 30m'
Assert-Equal (ConvertTo-DisableEnd '1d' '' $now) (At $now.AddDays(1)) '--for 1d'
Assert-Equal (ConvertTo-DisableEnd '' '' $now) '' 'neither: until enabled'
Assert-Equal (ConvertTo-DisableEnd '' '2030-01-31T14:00:00+01:00' $now) '2030-01-31T14:00:00+01:00' '--until ISO with an offset is kept'
Assert-Equal (ConvertTo-DisableEnd '' '2030-01-31T13:00:00Z' $now) '2030-01-31T13:00:00+00:00' '--until with Z is written with an offset'
Assert-Equal (ConvertTo-DisableEnd '' '2030-01-31 14:00' $now) (At ([datetime]'2030-01-31T14:00:00')) '--until a local date and time'
Assert-Equal (ConvertTo-DisableEnd '' '14:00' $now) (At ([datetime]'2026-12-14T14:00:00')) '--until 14:00 is today when it is still ahead'
Assert-Equal (ConvertTo-DisableEnd '' '09:00' $now) (At ([datetime]'2026-12-15T09:00:00')) '--until 09:00 is tomorrow when it has passed'
Assert-Equal (ConvertTo-DisableEnd '' 'Tue 14:00' $now) (At ([datetime]'2026-12-15T14:00:00')) '--until Tue 14:00 is the next Tuesday'
Assert-Equal (ConvertTo-DisableEnd '' 'Mon 09:00' $now) (At ([datetime]'2026-12-21T09:00:00')) '--until Mon 09:00 on a Monday after 09:00 is next week'
Assert-Throws { ConvertTo-DisableEnd '2h' '14:00' $now } 'not both' '--for and --until together are refused'
Assert-Throws { ConvertTo-DisableEnd '2 weeks' '' $now } 'not a length of time' 'a bad --for is refused'
Assert-Throws { ConvertTo-DisableEnd '0h' '' $now } 'not a length of time' '--for 0h is refused'
Assert-Throws { ConvertTo-DisableEnd '' 'soon' $now } 'not a time' 'a bad --until is refused'
Assert-Throws { ConvertTo-DisableEnd '' '2020-01-01T00:00:00Z' $now } 'in the past' 'an --until in the past is refused'

# ---- the drain wait, on a fake clock and a fake sleep ----
$jobs = New-TestRoot
New-Item -ItemType Directory -Force (Join-Path $jobs 'lease') | Out-Null
$lease = Open-Lease $jobs 'builder' 2 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); ticket = 't'; worktree = 'wt'; class = 'test'; command = 'x'; since = (Get-Date).ToString('s'); slot = 0; admitted = [DateTime]::UtcNow.Ticks })
$script:fake = [datetime]'2026-12-14T10:00:00'; $script:polls = 0
$sleep = { param($ms) $script:fake = $script:fake.AddMilliseconds($ms); $script:polls++; if ($script:polls -eq 3 -and $script:lease) { Close-Lease $script:lease; $script:lease = $null } }
$clock = { $script:fake }
$d = Wait-MachineDrained $jobs 'builder' 600 $null 2000 $sleep $clock
Assert-True ($d.Drained -and $d.Leases.Count -eq 0 -and $script:polls -eq 3 -and [int]$d.Waited -eq 6) 'drain: returns when the last lease is closed (after 3 polls of 2 s on the fake clock)'
$lease2 = Open-Lease $jobs 'builder' 2 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); worktree = 'wt2'; class = 'test'; since = (Get-Date).ToString('s'); slot = 0; admitted = [DateTime]::UtcNow.Ticks })
$script:fake = [datetime]'2026-12-14T10:00:00'; $script:polls = 0
$d = Wait-MachineDrained $jobs 'builder' 10 $null 2000 { param($ms) $script:fake = $script:fake.AddMilliseconds($ms); $script:polls++ } $clock
Assert-True (-not $d.Drained -and $d.Leases.Count -eq 1 -and $d.Leases[0].worktree -eq 'wt2' -and [int]$d.Waited -ge 10 -and $script:polls -eq 5) 'drain: a lease that never ends gives up at the timeout (5 polls = 10 s) and says who holds it'
$d = Wait-MachineDrained $jobs 'builder' 0 $null 2000 { throw 'must not sleep' } $clock
Assert-True (-not $d.Drained) 'drain: a timeout of 0 looks once and does not sleep'
Close-Lease $lease2
$script:fake = [datetime]'2026-12-14T10:00:00'; $script:polls = 0; $script:runners = 2
$d = Wait-MachineDrained $jobs 'builder' 600 { param($n) $r = $script:runners; if ($script:polls -ge 2) { $script:runners = 0 }; @{ Ok = $true; Runners = "$r" } } 2000 { param($ms) $script:fake = $script:fake.AddMilliseconds($ms); $script:polls++ } $clock
Assert-True ($d.Drained -and $script:polls -eq 3 -and $d.Runners -eq 0) 'drain: no lease, but the probe still counts runs (a direct run): waits until it says 0'
$d = Wait-MachineDrained $jobs 'builder' 600 { param($n) @{ Ok = $false } } 2000 { throw 'must not sleep' } $clock $null 0
Assert-True ($d.Drained -and $null -eq $d.Runners) 'drain: a machine the probe cannot reach counts as no runs (a dead machine must be removable)'
$d = Wait-MachineDrained $jobs 'never-seen' 600 $null 2000 { throw 'must not sleep' } $clock $null 0
Assert-True $d.Drained 'drain: a machine with no lease at all is drained at once (settle time 0)'
# M1: a queue process may still hold a machine list up to 5 s old, so "drained" waits one reload period (the settle time, 5 s by default)
$script:fake = [datetime]'2026-12-14T10:00:00'; $script:polls = 0
$d = Wait-MachineDrained $jobs 'never-seen' 600 $null 2000 { param($ms) $script:fake = $script:fake.AddMilliseconds($ms); $script:polls++ } $clock
Assert-True ($d.Drained -and $script:polls -eq 3 -and [int]$d.Waited -eq 6) 'drain: an idle machine is called drained only after the 5 s settle time (3 polls of 2 s on the fake clock)'
$script:fake = [datetime]'2026-12-14T10:00:00'; $script:polls = 0
$d = Wait-MachineDrained $jobs 'never-seen' 0 $null 2000 { throw 'must not sleep' } $clock
Assert-True ($d.Drained -and $script:polls -eq 0) 'drain: a timeout shorter than the settle time ends the wait first (the caller''s cap wins)'
# L1: a held lease already says "not drained": the machine is not probed (an ssh call) while one is held, and the clock is the one given (here a fake one)
$lease3 = Open-Lease $jobs 'pp' 1 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); worktree = 'w'; class = 'test'; since = (Get-Date).ToString('s'); slot = 0; admitted = [DateTime]::UtcNow.Ticks })
$script:fake = [datetime]'2026-12-14T10:00:00'; $script:probes = 0
$d = Wait-MachineDrained $jobs 'pp' 60 { param($n) $script:probes++; @{ Ok = $true; Runners = '1' } } 5000 { param($ms) $script:fake = $script:fake.AddMilliseconds($ms) } $clock
Assert-True (-not $d.Drained -and $script:probes -eq 0 -and [int]$d.Waited -ge 60) 'drain: with a lease held for 60 s on the fake clock the machine is never probed (0 probes, not 13)'
Close-Lease $lease3
$script:fake = [datetime]'2026-12-14T10:00:00'; $script:probes = 0
$d = Wait-MachineDrained $jobs 'pp' 60 { param($n) $script:probes++; @{ Ok = $true; Runners = '0' } } 5000 { param($ms) $script:fake = $script:fake.AddMilliseconds($ms) } $clock
Assert-True ($d.Drained -and $script:probes -ge 1) 'drain: with no lease it is probed'

# ---- the commands, in this process ----
$proj = New-TestRoot
Write-TestFile (Join-Path $proj 'p.psd1') "@{ Name = 'app'; Dispatcher = @{ Name = 'desk' } }"
$mroot = Join-Path (New-TestRoot) 'mqhome'
$jobs = New-TestRoot
New-Item -ItemType Directory -Force (Join-Path $jobs 'lease') | Out-Null
$env:MQ_MACHINES = $mroot; $env:MQ_JOBS_DIR = $jobs; $env:MQ_PROJECT_CONFIG = (Join-Path $proj 'p.psd1')
function Invoke-MM([string[]]$a, [datetime]$At = $now) {
    $items = @(Invoke-MachineMain $a $proj $At 6>&1 3>&1)
    @{ Code = [int]@($items | Where-Object { $_ -is [int] })[-1]; Text = (@($items | Where-Object { $_ -isnot [int] } | ForEach-Object { "$_" }) -join "`n") }
}
$script:MachineAgentHook = { param($name) $null }
$script:DrainSettleSec = 0      # the commands below do not wait the 5 s settle time (it is tested above, on a fake clock)

# add
$r = Invoke-MM 'add', 'builder', '--ssh', 'bld', '--os', 'windows', '--root', 'C:\mq', '--max-jobs', '3', '--no-probe'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'added builder:' -and (Test-Path (Join-Path $mroot 'machines\builder.psd1'))) 'add: the folder is made, the file written, exit 0'
$bt = Get-Text (Join-Path $mroot 'machines\builder.psd1')
Assert-Match $bt "Alias\s+= 'bld'" 'add: the alias is in the file'
Assert-Match $bt '# MemGb = 16; Threads = 8' 'add: the file is the commented template (the other keys shown commented out)'
Assert-Match $bt "Enabled\s+= \`$true" 'add: enabled'
$cfg = Get-MachinesConfig -Path $mroot -Now $now
Assert-True ($cfg.Machines['builder'].State -eq 'enabled' -and $cfg.Machines['builder'].MaxJobs -eq 3 -and @($cfg.Machines['builder'].Errors).Count -eq 0 -and @($cfg.Machines['builder'].Warnings).Count -eq 0) 'add: the file loads as an enabled, valid machine with no warning'
$r = Invoke-MM 'add', 'mini', '--ssh', 'mn', '--os', 'macos', '--root', '~/mq', '--disabled', '--reason', 'not racked yet', '--no-probe'
$cfg = Get-MachinesConfig -Path $mroot -Now $now
Assert-True ($r.Code -eq 0 -and $cfg.Machines['mini'].State -eq 'disabled' -and $cfg.Machines['mini'].Why -eq 'not racked yet') 'add --disabled --reason: the machine starts disabled with its reason'
$r = Invoke-MM 'add', 'builder', '--ssh', 'other', '--os', 'windows', '--root', 'C:\x', '--no-probe'
Assert-True ($r.Code -eq 1 -and $r.Text -match "machine 'builder' exists already") 'add: an existing name is refused'
$r = Invoke-MM 'add', 'dup', '--ssh', 'BLD', '--os', 'windows', '--root', 'C:\x', '--no-probe'
Assert-True ($r.Code -eq 1 -and $r.Text -match "alias 'BLD' is already used by machine 'builder'") 'add: an alias in use is refused'
$r = Invoke-MM 'add', 'Bad_Name', '--ssh', 'z', '--os', 'windows', '--root', 'C:\x', '--no-probe'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'must be a lowercase word' -and -not (Test-Path (Join-Path $mroot 'machines\Bad_Name.psd1'))) 'add: a bad name is refused and nothing is written'
$r = Invoke-MM 'add', 'desk', '--ssh', 'z', '--os', 'windows', '--root', 'C:\x', '--no-probe'
Assert-True ($r.Code -eq 1 -and $r.Text -match "dispatcher's name") "add: the dispatcher's name (from the project config) is refused"
$r = Invoke-MM 'add', 'w', '--ssh', 'z', '--os', 'linux', '--root', 'C:\x', '--no-probe'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'Os must be windows or macos') 'add: a bad OS is refused'
$r = Invoke-MM 'add', 'w', '--ssh', 'z', '--os', 'windows', '--root', 'relative', '--no-probe'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'Root must be an absolute Windows path') 'add: a relative root is refused'
$r = Invoke-MM 'add', 'w', '--ssh', 'z', '--os', 'windows', '--root', 'C:\x', '--max-jobs', '99', '--no-probe'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'MaxJobs must be a whole number from 1 to 64') 'add: --max-jobs out of range is refused'
$r = Invoke-MM 'add', 'w', '--ssh', 'z', '--os', 'windows', '--root', 'C:\x', '--disabled', '--no-probe'
Assert-True ($r.Code -eq 1 -and $r.Text -match '--disabled needs --reason') 'add: --disabled without a reason is refused'
$r = Invoke-MM 'add', 'w', '--ssh', 'z'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'mq machine add <name> --ssh') 'add: missing options print the usage'

# add probes the new machine (the agent is a hook here) and prints each failing check with its fix
$script:MachineAgentHook = { param($name) @{ Code = 0; Out = "host=box`nrustc=abc123`nrunners=0`n"; Err = ''; GitCode = 0; GitOut = 'git version 2.50.1' } }
$r = Invoke-MM 'add', 'ok1', '--ssh', 'ok1', '--os', 'windows', '--root', 'C:\mq'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'probing ok1:' -and $r.Text -match 'ok   ssh: reached' -and $r.Text -match 'ok   git: git version 2.50.1') 'add: the probe passes, every check is listed, exit 0'
$script:MachineAgentHook = { param($name) @{ Code = 255; Out = ''; Err = 'user@bad2: Permission denied (publickey).'; GitCode = 1; GitOut = '' } }
$r = Invoke-MM 'add', 'bad2', '--ssh', 'bad2', '--os', 'windows', '--root', 'C:\mq'
Assert-True ($r.Code -eq 3 -and $r.Text -match 'FAIL ssh key:' -and $r.Text -match 'fix: add your public key' -and $r.Text -match 'bad2 is written but not ready' -and (Test-Path (Join-Path $mroot 'machines\bad2.psd1'))) 'add: a machine that refuses the key is written, the failing check and its fix are printed, exit 3'
$script:MachineAgentHook = $null
foreach ($n in 'ok1', 'bad2') { Remove-Item (Join-Path $mroot "machines\$n.psd1") }

# the checks, one per failure
$bm = @{ Alias = 'bx'; Name = 'bx' }
$chk = { param($r, $tc = '') @(Get-MachineProbeChecks $bm $r $tc) }
$f = @(& $chk @{ Code = 255; Out = ''; Err = 'ssh: Could not resolve hostname bx: Name or service not known'; GitCode = 1; GitOut = '' })
Assert-True ($f.Count -eq 1 -and $f[0].Name -eq 'ssh alias' -and $f[0].Fix -match 'Host bx entry') 'checks: an alias ssh cannot resolve'
$f = @(& $chk @{ Code = 255; Out = ''; Err = 'ssh: connect to host x port 22: Connection refused'; GitCode = 1; GitOut = '' })
Assert-True ($f[0].Name -eq 'sshd' -and $f[0].Fix -match 'start sshd') 'checks: sshd that does not answer'
$f = @(& $chk @{ Code = 255; Out = ''; Err = 'ssh: connect to host x port 22: Connection timed out'; GitCode = 1; GitOut = '' })
Assert-True ($f[0].Name -eq 'sshd') 'checks: a timeout reads as sshd'
$f = @(& $chk @{ Code = 255; Out = ''; Err = 'rc: no script on stdin within 30 s'; GitCode = 1; GitOut = '' })
Assert-True ($f.Count -eq 1 -and $f[0].Text -match 'no script on stdin' -and $f[0].Fix -match 'likely fix: set SshPath .* MQ_SSH') 'checks: a call that sends no script names the ssh setting'
$f = @(& $chk @{ Code = 1; Out = ''; Err = 'weird failure'; GitCode = 1; GitOut = '' })
Assert-True ($f[0].Name -eq 'ssh' -and $f[0].Text -match 'exit 1\): weird failure' -and $f[0].Fix -match 'default shell') 'checks: any other failure keeps its text'
$f = @(& $chk @{ Code = 0; Out = "free_gb=10`n"; Err = ''; GitCode = 0; GitOut = 'git version 2' })
Assert-True (@($f | Where-Object { $_.Name -eq 'agent shell' -and -not $_.Ok }).Count -eq 1 -and @($f | Where-Object { $_.Name -eq 'ssh' -and $_.Ok }).Count -eq 1) 'checks: a probe with no host= line says the shell did not run the agent'
$f = @(& $chk @{ Code = 0; Out = "host=h`n"; Err = ''; GitCode = 1; GitOut = 'git: command not found' })
Assert-True (@($f | Where-Object { $_.Name -eq 'git' -and -not $_.Ok -and $_.Fix -match 'install git' }).Count -eq 1) 'checks: git missing'
$f = @(& $chk @{ Code = 0; Out = "host=h`n"; Err = ''; GitCode = 1; GitOut = ''; GitErr = "git : The term 'git' is not recognized as the name of a cmdlet" })
Assert-True (@($f | Where-Object { $_.Name -eq 'git' -and $_.Text -match 'not on the PATH' }).Count -eq 1) 'checks: git missing, as PowerShell says it'
$f = @(& $chk @{ Code = 0; Out = "host=h`n"; Err = ''; GitCode = 255; GitOut = ''; GitErr = 'Connection reset by peer' })
Assert-True (@($f | Where-Object { $_.Name -eq 'git' -and -not $_.Ok -and $_.Text -match '^could not check git \(exit 255: Connection reset by peer\)' }).Count -eq 1) 'checks: a git call that failed for another reason does not say git is missing'
$f = @(& $chk @{ Code = 0; Out = "host=h`nrustc=zzz`n"; Err = ''; GitCode = 0; GitOut = 'git version 2' } 'the toolchain differs')
Assert-True (@($f | Where-Object { $_.Name -eq 'toolchain' -and -not $_.Ok -and $_.Text -eq 'the toolchain differs' }).Count -eq 1) 'checks: a toolchain the project names and the machine lacks'
$f = @(& $chk @{ Code = 1; Out = ''; Err = "machine 'bx' is invalid: x"; Config = $true })
Assert-True ($f.Count -eq 1 -and $f[0].Name -eq 'config') 'checks: a machine whose file cannot be turned into a transport object'

# probe command with the agent hook
$script:MachineAgentHook = { param($name) @{ Code = 0; Out = "host=h-$name`nrunners=0`n"; Err = ''; GitCode = 0; GitOut = 'git version 2' } }
$r = Invoke-MM 'probe', 'builder'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'builder: config ok' -and $r.Text -match 'ok   agent shell: host h-builder') 'probe: config, then the agent checks'
$r = Invoke-MM 'probe', 'mini'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'mini: config ok') 'probe: works on a disabled machine'
$r = Invoke-MM 'probe', 'builder', '--json'
$pj = $r.Text | ConvertFrom-Json
Assert-True ($r.Code -eq 0 -and $pj.agent -eq $true -and @($pj.checks).Count -ge 3 -and $pj.checks[0].name -eq 'ssh') 'probe --json carries the checks'
$script:MachineAgentHook = { param($name) @{ Code = 255; Out = ''; Err = 'Permission denied (publickey)'; GitCode = 1; GitOut = '' } }
$r = Invoke-MM 'probe', 'builder'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'FAIL ssh key') 'probe: a failing check exits 1'
$r = Invoke-MM 'probe', 'builder', '--config-only'
Assert-True ($r.Code -eq 0 -and $r.Text -notmatch 'FAIL') 'probe --config-only never calls the machine'
# Q11c: what a reserve leaves of the memory is judged against the PROJECT's ranking, by `list` and `probe` (the machine file alone cannot): an 8 GB machine keeping 4 free leaves 4 GB
$tinyFile = Join-Path $mroot 'machines\tiny.psd1'
$bigFile = Join-Path $mroot 'machines\huge.psd1'
Write-TestFile $tinyFile "@{ Transport = 'ssh'; Alias = 'tiny'; Os = 'windows'; Root = 'C:\mq'; MemGb = 8; KeepFreeGb = 4 }"
Write-TestFile $bigFile "@{ Transport = 'ssh'; Alias = 'huge'; Os = 'windows'; Root = 'C:\mq'; MemGb = 32; KeepFreeGb = 28 }"
$r = Invoke-MM 'probe', 'tiny', '--config-only'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'tiny: config ok' -and $r.Text -match 'warning: a reserve of 4 GB leaves 4 GB of its 8 GB, under 6 GB: no default-size job \(6 GB\) fits there') 'Q11c probe: under the default ranking (Jobs.Default.MemGb 6) a reserve of 4 GB on 8 GB is named'
$rkSmall = Join-Path $proj 'ranking-small.psd1'; Write-TestFile $rkSmall '@{ Jobs = @{ Default = @{ MemGb = 3 } } }'
$projSmall = Join-Path $proj 'p-small.psd1'; Write-TestFile $projSmall "@{ Name = 'app'; Dispatcher = @{ Name = 'desk' }; Ranking = '$($rkSmall.Replace("'", "''"))' }"
$env:MQ_PROJECT_CONFIG = $projSmall
$r = Invoke-MM 'probe', 'tiny', '--config-only'
$l = (Invoke-MM 'list').Text
$env:MQ_PROJECT_CONFIG = (Join-Path $proj 'p.psd1')
Assert-True ($r.Code -eq 0 -and $r.Text -notmatch 'warning: a reserve' -and $r.Text -notmatch 'refused at once' -and $l -notmatch 'a reserve of 4 GB') 'Q11c probe and list: under a ranking whose Jobs.Default.MemGb is 3 the same machine says nothing (4 GB left, a default-size job fits)'
$l = (Invoke-MM 'list').Text
Assert-True ($l -match 'huge: KeepFreeGb 28 leaves under 6 GB of its 32 GB: the default applies \(reads 6 GB\)' -and $l -match 'tiny: a reserve of 4 GB leaves 4 GB') 'Q11c list: the replaced reserve names the figure the queue reads, and each machine is named'
$lj = ((Invoke-MM 'list', '--json').Text | ConvertFrom-Json)
Assert-True (@(@($lj.machines | Where-Object { $_.name -eq 'tiny' })[0].warnings) -match 'a reserve of 4 GB leaves 4 GB') 'Q11c list --json: the note is in the machine''s warnings'
# Q12c: `mq machine add` writes no MemGb: `probe` judges the reserve against the memory the agent reports; `list` (no agent) does not
$noMemFile = Join-Path $mroot 'machines\nomem.psd1'
Write-TestFile $noMemFile "@{ Transport = 'ssh'; Alias = 'nomem'; Os = 'windows'; Root = 'C:\mq' }"
$script:MachineAgentHook = { param($name) @{ Code = 0; Out = "host=h-$name`nmem_total_gb=8.0`nrunners=0`n"; Err = ''; GitCode = 0; GitOut = 'git version 2' } }
$r = Invoke-MM 'probe', 'nomem'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'ok   agent shell: host h-nomem' -and $r.Text -match 'warning: a reserve of 6 GB leaves 2 GB of its 8 GB, under 6 GB: no default-size job \(6 GB\) fits there') 'Q12c probe: a machine with no MemGb in its file is judged against the agent''s mem_total_gb (an 8 GB worker keeping 6 free leaves 2 GB)'
$pj = ((Invoke-MM 'probe', 'nomem', '--json').Text | ConvertFrom-Json)
Assert-True (@(@($pj)[0].warnings) -match 'a reserve of 6 GB leaves 2 GB of its 8 GB') 'Q12c probe --json: the same note is in the machine''s warnings'
$r = Invoke-MM 'probe', 'nomem', '--config-only'
Assert-True ($r.Text -notmatch 'a reserve of') 'Q12c probe --config-only: no agent, no figure, no note'
$l = (Invoke-MM 'list').Text
Assert-True ($l -notmatch 'nomem: a reserve') 'Q12c list: judges the file''s MemGb only (none here: nothing said)'
$script:MachineAgentHook = { param($name) @{ Code = 0; Out = "host=h-$name`nrunners=0`n"; Err = ''; GitCode = 0; GitOut = 'git version 2' } }
$r = Invoke-MM 'probe', 'nomem'
Assert-True ($r.Code -eq 0 -and $r.Text -notmatch 'a reserve of') 'Q12c probe: an agent that reports no memory says nothing'
# Q12c: a ranking that does not read drops the notes, and says so once
$projBad = Join-Path $proj 'p-bad.psd1'; Write-TestFile $projBad "@{ Name = 'app'; Dispatcher = @{ Name = 'desk' }; Ranking = '$((Join-Path $proj 'no-such-ranking.psd1').Replace("'", "''"))' }"
$env:MQ_PROJECT_CONFIG = $projBad
$lb = (Invoke-MM 'list').Text; $pb = (Invoke-MM 'probe', 'tiny', '--config-only').Text
$env:MQ_PROJECT_CONFIG = (Join-Path $proj 'p.psd1')
Assert-True (([regex]::Matches($lb, 'ranking not read \(.*not found.*\): the memory notes are skipped')).Count -eq 1 -and $lb -notmatch 'a reserve of' -and ([regex]::Matches($pb, 'warning: ranking not read \(')).Count -eq 1) 'Q12c list and probe: a ranking that cannot be read adds one warning saying the memory notes are skipped'
# Q13c: `probe --json` carries the warning that is not a machine's own (the ranking that is not read), in every machine's warnings; the array shape stays
$env:MQ_PROJECT_CONFIG = $projBad
$pbj = @(((Invoke-MM 'probe', '--config-only', '--json').Text | ConvertFrom-Json) | ForEach-Object { $_ })      # (Windows PowerShell 5.1 gives the array as one object: piped, it is its machines)
$env:MQ_PROJECT_CONFIG = (Join-Path $proj 'p.psd1')
Assert-True ($pbj.Count -ge 2 -and @($pbj | Where-Object { @($_.warnings | Where-Object { $_ -match 'ranking not read \(.*not found' }).Count -eq 1 }).Count -eq $pbj.Count) 'Q13c probe --json: the "ranking not read" warning is in every machine''s warnings, once'
# Q13c: every job takes the whole machine (memory less the reserve less Free.OsUseGb is nothing): `list` and `probe` say it, as `mq job -Status` does
$rkOs = Join-Path $proj 'ranking-osuse.psd1'; Write-TestFile $rkOs '@{ Free = @{ OsUseGb = 100 } }'
$projOs = Join-Path $proj 'p-osuse.psd1'; Write-TestFile $projOs "@{ Name = 'app'; Dispatcher = @{ Name = 'desk' }; Ranking = '$($rkOs.Replace("'", "''"))' }"
$env:MQ_PROJECT_CONFIG = $projOs
$lo = (Invoke-MM 'list').Text; $po = (Invoke-MM 'probe', 'tiny', '--config-only').Text; $poj = ((Invoke-MM 'probe', 'tiny', '--config-only', '--json').Text | ConvertFrom-Json)
$env:MQ_PROJECT_CONFIG = (Join-Path $proj 'p.psd1')
Assert-True ($lo -match 'tiny: its 8 GB less the reserve \(4 GB\) and Free\.OsUseGb \(100 GB\) leave no room: every job takes the whole machine' -and $po -match 'warning: its 8 GB less the reserve \(4 GB\) and Free\.OsUseGb \(100 GB\) leave no room' -and @(@($poj)[0].warnings) -match 'leave no room') 'Q13c list and probe (text and --json): a machine with no room left after the reserve and Free.OsUseGb says every job takes the whole machine'
# Q13c: the memory notes of the agent's own answer say it too (a machine whose file has no MemGb)
$script:MachineAgentHook = { param($name) @{ Code = 0; Out = "host=h-$name`nmem_total_gb=8.0`nrunners=0`n"; Err = ''; GitCode = 0; GitOut = 'git version 2' } }
$env:MQ_PROJECT_CONFIG = $projOs
$pn = (Invoke-MM 'probe', 'nomem').Text
$env:MQ_PROJECT_CONFIG = (Join-Path $proj 'p.psd1')
Assert-True ($pn -match 'warning: its 8 GB less the reserve \(6 GB\) and Free\.OsUseGb \(100 GB\) leave no room') 'Q13c probe: the agent''s mem_total_gb gives the same no-room note for a machine whose file has no MemGb'
# Q14c M1: `probe` shows what the OS uses of the memory against Free.OsIdleGb.<os> for a machine none of our runs are on; over it, a warning (also in --json); with runs there, nothing (their memory is in the figure)
foreach ($q14 in @(@('use 5 GB, idle OS 6', 16, 11, 0, '  memory: use 5 GB, idle OS 6 \(Free\.OsIdleGb\.windows\)\r?$'), @('use 12 GB: over', 16, 4, 0, '  warning: use 12 GB, idle OS 6 \(Free\.OsIdleGb\.windows\) OVER'), @('a run there', 16, 4, 1, $null))) {
    $script:MachineAgentHook = { param($name) @{ Code = 0; Out = "host=h-$name`nmem_total_gb=$($q14[1])`nmem_free_gb=$($q14[2])`nrunners=$($q14[3])`n"; Err = ''; GitCode = 0; GitOut = 'git version 2' } }.GetNewClosure()
    $q14t = (Invoke-MM 'probe', 'nomem').Text; $q14j = ((Invoke-MM 'probe', 'nomem', '--json').Text | ConvertFrom-Json)
    $q14over = @(@($q14j)[0].warnings | Where-Object { $_ -match 'OVER' }).Count
    Assert-True ($(if ($q14[4]) { $q14t -match "(?m)$($q14[4])" } else { $q14t -notmatch 'idle OS' }) -and $q14over -eq $(if ($q14[2] -eq 4 -and $q14[3] -eq 0) { 1 } else { 0 })) "Q14c probe ($($q14[0])): the OS's use against Free.OsIdleGb.windows (text '$($q14t -replace '\s+', ' ')', over in --json: $q14over)"
}
# (the agent of the tests below: no run there, so a disable --now drains at once)
$script:MachineAgentHook = { param($name) @{ Code = 0; Out = "host=h-$name`nmem_total_gb=8.0`nrunners=0`n"; Err = ''; GitCode = 0; GitOut = 'git version 2' } }
# Q13c: a project config that cannot be read must not lock the machines out: list, probe, disable, enable and remove use the defaults and warn once
$projInv = Join-Path $proj 'p-invalid.psd1'; Write-TestFile $projInv "@{ Name = 'app'; Prefix = 'BAD' }"
$env:MQ_PROJECT_CONFIG = $projInv
$tmpFile = Join-Path $mroot 'machines\tmpm.psd1'; Write-TestFile $tmpFile "@{ Transport = 'ssh'; Alias = 'tmpm'; Os = 'windows'; Root = 'C:\mq' }"
$rInv = [ordered]@{
    list = (Invoke-MM 'list'); probe = (Invoke-MM 'probe', 'tmpm', '--config-only'); probeJson = (Invoke-MM 'probe', 'tmpm', '--config-only', '--json')
    disable = (Invoke-MM 'disable', 'tmpm', '--reason', 'broken project', '--now'); enable = (Invoke-MM 'enable', 'tmpm'); remove = (Invoke-MM 'remove', 'tmpm', '--now')
}
$env:MQ_PROJECT_CONFIG = (Join-Path $proj 'p.psd1')
foreach ($k in $rInv.Keys) {
    $t = $rInv[$k].Text
    Assert-True ($rInv[$k].Code -eq 0 -and ([regex]::Matches($t, 'the project config is not read, the defaults apply')).Count -eq 1 -and $t -match 'project config p-invalid\.psd1: ') "Q13c mq machine ${k}: an invalid project config (Prefix = 'BAD') exits 0 and warns once that the defaults apply"
}
Assert-True (-not (Test-Path -LiteralPath $tmpFile)) 'Q13c remove: the machine file is moved away although the project config is invalid'
Assert-True (@(@(@(($rInv.probeJson.Text | ConvertFrom-Json) | ForEach-Object { $_ })[0].warnings) -match 'the project config is not read').Count -eq 1) 'Q13c probe --json: the project config warning is in the machine''s warnings'
Remove-Item -LiteralPath $tinyFile, $bigFile, $noMemFile -Force
$script:MachineAgentHook = $null

# list: the last probe the queue cached, and its age
$l = (Invoke-MM 'list').Text
Assert-Match $l 'builder\s+ssh bld\s+windows\s+3 jobs.*probe: -\s+enabled' 'list: no cached probe shows -'
Write-TestFile (Join-Path $jobs 'probe-builder.json') (@{ Time = ($now.ToUniversalTime().Ticks - 120 * 10000000L); Ok = $true } | ConvertTo-Json -Compress)
Write-TestFile (Join-Path $jobs 'probe-mini.json') (@{ Time = ($now.ToUniversalTime().Ticks - 7200 * 10000000L); Ok = $false } | ConvertTo-Json -Compress)
$l = (Invoke-MM 'list').Text
Assert-True ($l -match 'builder\s.*probe: ok 2 min ago' -and $l -match 'mini\s.*probe: down 2 h ago') 'list: the last probe and its age (the clock is the command''s)'
$lj = ((Invoke-MM 'list', '--json').Text | ConvertFrom-Json)
Assert-True ((@($lj.machines | Where-Object { $_.name -eq 'builder' })[0].probe.ok -eq $true) -and (@($lj.machines | Where-Object { $_.name -eq 'builder' })[0].probe.ageSeconds -eq 120)) 'list --json: the probe and its age'

# disable
$r = Invoke-MM 'disable', 'builder'
Assert-True ($r.Code -eq 1 -and $r.Text -match '--reason <text> is required') 'disable: a reason is required'
$r = Invoke-MM 'disable', 'builder', '--reason', 'rack move', '--for', '2h'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'disabled builder: rack move \(until ') 'disable --for 2h: exit 0, the reason and the end are printed'
$bf = Join-Path $mroot 'machines\builder.psd1'
$bi = Import-MqDataFile $bf
Assert-True ($bi.Enabled -eq $false -and $bi.DisabledReason -eq 'rack move' -and $bi.DisabledUntil -eq (At $now.AddHours(2))) 'disable: the file says Enabled = $false, the reason and the end (the fake clock + 2 h)'
Assert-Match (Get-Text $bf) '# MemGb = 16; Threads = 8' 'disable: the comments of the template are still there'
Assert-Equal (@((Get-Text $bf) -split "`n" | Where-Object { $_ -match '^\s*(Enabled|DisabledUntil|DisabledReason)\s*=' }).Count) 3 'disable: the three state lines, once each'
$snap = (Get-Text (Join-Path $jobs 'machines.json')) | ConvertFrom-Json
$sb = @($snap.machines | Where-Object { $_.name -eq 'builder' })[0]
Assert-True ($sb.enabled -eq $false -and $sb.reason -eq 'rack move') 'disable: the snapshot of the monitor is rewritten at once'
$l = (Invoke-MM 'list' $now.AddHours(1)).Text
Assert-Match $l 'builder\s.*disabled until .*: rack move' 'list: inside the disable'
$l = (Invoke-MM 'list' $now.AddHours(3)).Text
Assert-Match $l 'builder\s.*enabled \(disable expired\)' 'list: three hours later, on the fake clock, the disable has expired'
$r = Invoke-MM 'disable', 'builder', '--reason', 'second', '--until', '2030-01-31T14:00:00+01:00'
Assert-True ($r.Code -eq 0 -and (Import-MqDataFile $bf).DisabledUntil -eq '2030-01-31T14:00:00+01:00' -and (Import-MqDataFile $bf).DisabledReason -eq 'second') 'disable --until: the new reason and end replace the old ones'
$r = Invoke-MM 'disable', 'builder', '--reason', 'x', '--for', '2h', '--until', '14:00'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'not both') 'disable: --for and --until together exit 1'
$r = Invoke-MM 'disable', 'builder', '--reason', 'x', '--until', '2020-01-01T00:00:00Z'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'in the past' -and (Import-MqDataFile $bf).DisabledReason -eq 'second') 'disable: a time in the past exits 1 and changes nothing'

# a job on the machine: the drain
$held = Open-Lease $jobs 'builder' 2 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); ticket = 't9'; worktree = 'wt9'; class = 'test'; command = 'x'; since = (Get-Date).ToString('s'); slot = 0; admitted = [DateTime]::UtcNow.Ticks })
Set-LeaseRun $held 'run-20261214-100000-aa' 'C:\work\wt9'
$r = Invoke-MM 'disable', 'builder', '--reason', 'drain me'
Assert-Equal $r.Code 0 'disable of a machine with a running job exits 0'
Assert-Match $r.Text '1 job\(s\) run on builder now: they finish' 'disable: a running job is counted and left alone (it drains)'
Assert-True (-not (Read-StopNow $jobs 'builder')) 'disable: no stop marker without --now'
$r = Invoke-MM 'disable', 'builder', '--reason', 'drain me', '--wait', '--timeout', '0'
Assert-True ($r.Code -eq 124 -and $r.Text -match 'builder is NOT drained after 0 s: 1 lease\(s\)' -and $r.Text -match 'holds a slot: wt9') 'disable --wait: it returns 124 at the timeout and names who holds a slot'
$script:stopCalls = New-Object Collections.ArrayList
$script:MachineStopHook = { param($m, $run, $cwd) [void]$script:stopCalls.Add("$m|$run|$cwd"); @{ Ok = $true; Text = 'stopped' } }
$r = Invoke-MM 'disable', 'builder', '--reason', 'stop it', '--now'
Assert-Match $r.Text 'stopping them' 'disable --now: says it stops the jobs'
Assert-Match $r.Text 'stopping run run-20261214-100000-aa of wt9: asked' 'disable --now: names each run it stops'
Assert-Equal ($script:stopCalls -join ';') 'builder|run-20261214-100000-aa|C:\work\wt9' 'disable --now: the run of each lease is stopped (machine, run, the folder the job came from)'
$mk = Read-StopNow $jobs 'builder'
Assert-True ($mk.reason -eq 'stop it' -and $mk.machine -eq 'builder') 'disable --now: the marker holds the reason (the queue reads it)'
$script:MachineStopHook = { param($m, $run, $cwd) @{ Ok = $false; Text = 'no such run' } }
$r = Invoke-MM 'disable', 'builder', '--reason', 'stop it', '--now'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'FAILED: no such run') 'disable --now: a stop that fails is printed, the disable stands'
$script:MachineStopHook = $null
Close-Lease $held
$r = Invoke-MM 'disable', 'builder', '--reason', 'idle', '--now'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'no job runs on builder now') 'disable --now on an idle machine says so'
$r = Invoke-MM 'disable', 'builder', '--reason', 'idle', '--wait'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'builder is drained') 'disable --wait on an idle machine returns 0 at once'

# enable
$r = Invoke-MM 'enable', 'builder'
$bi = Import-MqDataFile $bf
Assert-True ($r.Code -eq 0 -and $r.Text -match 'enabled builder$' -and $bi.Enabled -eq $true -and $bi.DisabledUntil -eq '' -and $bi.DisabledReason -eq '') 'enable: the state keys are back to enabled and empty'
$r = Invoke-MM 'enable', 'builder'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'it already was') 'enable of an enabled machine says it already was'
Write-TestFile (Join-Path $mroot 'machines\bad.psd1') "@{ Alias = 'bad'; Os = 'beos'; Root = 'C:\mq' }"
$r = Invoke-MM 'enable', 'bad'
Assert-True ($r.Code -eq 0 -and $r.Text -match "note: bad's file is still invalid: Os must be") 'enable of an invalid machine tells that the file is still invalid'
Remove-Item (Join-Path $mroot 'machines\bad.psd1*')

# remove
Write-TestFile (Join-Path $jobs 'probe-mini.json') '{"Time":1,"Ok":true}'
$held = Open-Lease $jobs 'mini' 1 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); worktree = 'wt7'; class = 'test'; since = (Get-Date).ToString('s'); slot = 0; admitted = [DateTime]::UtcNow.Ticks })
$r = Invoke-MM 'remove', 'mini', '--timeout', '0'
$mi = Import-MqDataFile (Join-Path $mroot 'machines\mini.psd1')
Assert-True ($r.Code -eq 124 -and $mi.Enabled -eq $false -and $mi.DisabledReason -eq 'removed' -and $r.Text -match 'mini stays disabled \(reason: removed\)') 'remove: a machine that does not drain stays in place, disabled with the reason `removed`, exit 124'
Close-Lease $held
$r = Invoke-MM 'remove', 'mini'
$gone = @(Get-ChildItem (Join-Path $mroot 'machines\.removed') -Filter 'mini-*.psd1')
Assert-True ($r.Code -eq 0 -and $gone.Count -eq 1 -and $gone[0].Name -match '^mini-20261214-100000\.psd1$' -and -not (Test-Path (Join-Path $mroot 'machines\mini.psd1')) -and -not (Test-Path (Join-Path $mroot 'machines\mini.psd1.bak'))) 'remove: once drained, the file is renamed into .removed as <name>-<yyyyMMdd-HHmmss>.psd1 (the fake clock) and its backup goes'
Assert-True (-not (Test-Path (Join-Path $jobs 'probe-mini.json'))) 'remove: the probe cache of the machine is deleted'
Assert-True ($r.Text -match 'left alone on mn: the build root ~/mq' -and $r.Text -match 'delete them there by hand') 'remove: the machine''s root and tasks are named and left alone'
Assert-Equal (@((Get-MachinesConfig -Path $mroot -Now $now).Machines.Keys)) @('builder') 'remove: the machine is gone from the config'
$mi2 = Get-Text $gone[0].FullName
Assert-Match $mi2 "DisabledReason\s*=\s*'removed'" 'remove: the renamed file keeps its reason'

# a legacy single file is read only: every writing command refuses it and names the way out
$legacy = Join-Path (New-TestRoot) 'legacy.psd1'
Write-TestFile $legacy "@{ Default = 'a'; Machines = @{ a = @{ Alias = 'a'; Os = 'windows'; Root = 'C:\mq'; Slots = 2 } } }"
$env:MQ_MACHINES = $legacy
foreach ($c in @(@('disable', 'a', '--reason', 'x'), @('enable', 'a'), @('remove', 'a'), @('add', 'b', '--ssh', 'b', '--os', 'windows', '--root', 'C:\mq', '--no-probe'))) {
    $r = Invoke-MM $c
    Assert-True ($r.Code -eq 1 -and $r.Text -match 'is a legacy single file \(read only\): run: mq machine import ') "legacy file: $($c[0]) is refused with the import command"
}
Assert-True ((Invoke-MM 'list').Code -eq 0) 'legacy file: list still works'
Assert-Equal (Get-Text $legacy) "@{ Default = 'a'; Machines = @{ a = @{ Alias = 'a'; Os = 'windows'; Root = 'C:\mq'; Slots = 2 } } }" 'legacy file: not touched'

# import
$src = Join-Path (New-TestRoot) 'old.psd1'
Write-TestFile $src @"
# legacy
@{
    Default  = 'builder'
    Machines = @{
        builder = @{
            Alias = 'bld'; SshPath = 'C:\Program Files\Git\usr\bin\ssh.exe'; Os = 'windows'; Root = 'C:\mq'; Slots = 1; TestThreads = 6; SyncLimit = 900
            MaxJobs = 5; KeepFreeGb = 3; MemGb = 20; Threads = 12; BudgetGb = 120
            Classes = @('win-run', 'win')
        }
        'mini-1' = @{
            Alias = 'mini'; Os = 'macos'; Root = '~/mq'; Slots = 2; Tool = `$true; ToolRoot = '~/dev'
            KeepFreeGb = 2; MemGb = 14; Threads = 8
            Classes = @('xcheck')
        }
    }
}
"@
$srcBefore = Get-Text $src
$mroot2 = Join-Path (New-TestRoot) 'new'
$env:MQ_MACHINES = $mroot2
$r = Invoke-MM 'import', $src
Assert-True ($r.Code -eq 0 -and $r.Text -match 'imported 2 machine\(s\)') 'import: exit 0, two machines'
Assert-Equal (@(Get-ChildItem (Join-Path $mroot2 'machines') -File | ForEach-Object { $_.Name } | Sort-Object)) @('builder.psd1', 'mini-1.psd1') 'import: one file per machine'
Assert-Equal (Get-Text $src) $srcBefore 'import: the legacy file is kept as it was'
Assert-Match (Get-Text (Join-Path $mroot2 'config.psd1')) "Default = 'builder'" 'import: the Default goes to config.psd1'
$ic = Get-MachinesConfig -Path $mroot2 -Now $now -DispatcherName 'desk'
$lp = $ic.Machines['builder']; $mc = $ic.Machines['mini-1']
Assert-True ($ic.Default -eq 'builder' -and $lp.MaxJobs -eq 5 -and $lp.MemGb -eq 20 -and $lp.Threads -eq 12 -and $lp.TestThreads -eq 6 -and $lp.BudgetGb -eq 120 -and @($lp.Errors).Count -eq 0) 'import: the builder keeps its values (MaxJobs wins over Slots)'
Assert-Equal $lp.SshPath 'C:\Program Files\Git\usr\bin\ssh.exe' 'import: SshPath is kept'
Assert-Equal $lp.SyncLimit 900 'import: SyncLimit is kept (a key of the format the writer order list did not name)'
Assert-True ($mc.MaxJobs -eq 2 -and $mc.Os -eq 'macos' -and $mc.Alias -eq 'mini' -and @($mc.Errors).Count -eq 0) 'import: Slots becomes MaxJobs where MaxJobs is not set'
Assert-True (@($lp.Classes).Count -eq 0 -and @($mc.Classes).Count -eq 0) 'import: the legacy Classes list is dropped'
Assert-True ((Get-MachineProjectKey $mc 'app' 'ToolRoot') -eq '~/dev' -and (Get-MachineProjectKey $mc 'app' 'Tool') -eq $true) 'import: Tool and ToolRoot (keys the format does not know) go under Project.<the current project> (read with Get-MachineProjectKey)'
Assert-True ($r.Text -match 'builder: the legacy Classes list \(win-run, win\) dropped' -and $r.Text -match 'builder: Slots dropped \(MaxJobs is set\)' -and $r.Text -match 'mini-1: Slots = 2 became MaxJobs' -and $r.Text -match 'mini-1: Tool moved to Project.app' -and $r.Text -match 'mini-1: the legacy Classes list \(xcheck\) dropped') 'import: one line for each thing it dropped or moved'
$r = Invoke-MM 'import', $src
Assert-True ($r.Code -eq 1 -and $r.Text -match 'builder.psd1 exists already; nothing was written') 'import: an existing machine file is refused, nothing is written'
$mroot3 = Join-Path (New-TestRoot) 'bad'
$env:MQ_MACHINES = $mroot3
$bsrc = Join-Path (New-TestRoot) 'bad.psd1'
Write-TestFile $bsrc "@{ Machines = @{ good = @{ Alias = 'g'; Os = 'windows'; Root = 'C:\mq' }; bad = @{ Alias = 'b'; Os = 'beos'; Root = 'C:\mq' } } }"
$r = Invoke-MM 'import', $bsrc
Assert-True ($r.Code -eq 1 -and $r.Text -match 'bad: Os must be' -and -not (Test-Path (Join-Path $mroot3 'machines'))) 'import: one invalid machine stops the import before any file is written'
$r = Invoke-MM 'import', (Join-Path (New-TestRoot) 'nothing.psd1')
Assert-True ($r.Code -eq 1 -and $r.Text -match 'is not a file') 'import: a missing file exits 1'
$nm = Join-Path (New-TestRoot) 'nomachines.psd1'; Write-TestFile $nm "@{ Default = 'x' }"
$r = Invoke-MM 'import', $nm
Assert-True ($r.Code -eq 1 -and $r.Text -match 'has no Machines table') 'import: a file with no Machines table exits 1'
$env:MQ_MACHINES = $src
$r = Invoke-MM 'import', $src
Assert-True ($r.Code -eq 1 -and $r.Text -match 'is a file; set MQ_MACHINES to a folder') 'import: when the machines path is a file it says so'
# a Default already in config.psd1 is kept
$mroot4 = Join-Path (New-TestRoot) 'keep'
Write-TestFile (Join-Path $mroot4 'config.psd1') "@{ Default = 'mine' }"
$env:MQ_MACHINES = $mroot4
$r = Invoke-MM 'import', $src
Assert-True ($r.Code -eq 0 -and (Get-Text (Join-Path $mroot4 'config.psd1')) -eq "@{ Default = 'mine' }" -and $r.Text -match "config.psd1 exists: Default 'builder' not written") 'import: an existing config.psd1 is not overwritten (and says so)'

# ================= the QM audit's findings =================
$e = [string][char]0xE9; $ag = [string][char]0xE0
$utf8Bom = New-Object System.Text.UTF8Encoding($true)
function Write-BomFile([string]$Path, [string]$Text) {
    $d = Split-Path -Parent $Path; if (-not (Test-Path -LiteralPath $d)) { [void](New-Item -ItemType Directory -Path $d -Force) }
    [IO.File]::WriteAllText($Path, $Text, $utf8Bom)
}
function Read-Safe([string]$Path) { try { Import-MqDataFile $Path } catch { @{ Error = $_.Exception.Message } } }
function Test-Bom([string]$Path) { $b = [IO.File]::ReadAllBytes($Path); $b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF }
$quotes = @("'", [string][char]0x2018, [string][char]0x2019, [string][char]0x201A, [string][char]0x201B)

# H1: the files are UTF-8 with a BOM, so Windows PowerShell 5.1 reads an e-acute of a Root or a reason as an e-acute (compared with -ceq after the loader)
$hm = Join-Path (New-TestRoot) 'home'; $env:MQ_MACHINES = $hm
$hroot = "D:\Bu${e}ild\mq"
$r = Invoke-MM 'add', 'acc', '--ssh', 'acc', '--os', 'windows', '--root', $hroot, '--no-probe'
$hf = Join-Path $hm 'machines\acc.psd1'
Assert-True ($r.Code -eq 0 -and (Test-Bom $hf) -and (Get-MachinesConfig -Path $hm -Now $now).Machines['acc'].Root -ceq $hroot) 'H1 add: a Root with an e-acute is written with a BOM and loads back as it was'
$r = Invoke-MM 'disable', 'acc', '--reason', "mise $ag jour"
$hm1 = (Get-MachinesConfig -Path $hm -Now $now).Machines['acc']
Assert-True ($r.Code -eq 0 -and $hm1.Root -ceq $hroot -and $hm1.Why -ceq "mise $ag jour" -and (Test-Bom $hf)) 'H1 disable: the Root keeps its e-acute and the reason "mise a-grave jour" is accepted and read back (BOM kept)'
$r = Invoke-MM 'enable', 'acc'
$hm2 = (Get-MachinesConfig -Path $hm -Now $now).Machines['acc']
Assert-True ($r.Code -eq 0 -and $hm2.Root -ceq $hroot -and $hm2.State -eq 'enabled' -and (Test-Bom $hf)) 'H1 enable: the Root still has its e-acute'
$nb = Join-Path $hm 'machines\nobom.psd1'
Write-TestFile $nb "@{ Alias = 'nb'; Os = 'windows'; Root = 'D:\Bu${e}ild'; Enabled = `$true }"      # UTF-8 without a BOM, as an older version or an editor wrote it
[void](Invoke-MM 'disable', 'nobom', '--reason', 'x')
Assert-True ((Test-Bom $nb) -and (Get-MachinesConfig -Path $hm -Now $now).Machines['nobom'].Root -ceq "D:\Bu${e}ild") 'H1 disable: a UTF-8 file with no BOM is rewritten with one and reads back with its e-acute'
$ihe = Join-Path (New-TestRoot) 'imp-e'; $env:MQ_MACHINES = $ihe
$leg = Join-Path (New-TestRoot) 'leg-e.psd1'
Write-BomFile $leg "@{ Default = 'bld'; Machines = @{ bld = @{ Alias = 'bld'; Os = 'windows'; Root = '$hroot'; Slots = 2; Enabled = `$false; DisabledUntil = '2030-01-31T14:00:00+01:00'; DisabledReason = 'owner$($quotes[2])$($quotes[2])s trip'; Env = @{ NOTE = 'it$($quotes[1])$($quotes[1])s' } } } }"
$r = Invoke-MM 'import', $leg
$lp = (Get-MachinesConfig -Path $ihe -Now $now -DispatcherName 'desk').Machines['bld']
Assert-True ($r.Code -eq 0 -and $lp.Root -ceq $hroot -and (Test-Bom (Join-Path $ihe 'machines\bld.psd1')) -and (Test-Bom (Join-Path $ihe 'config.psd1'))) 'H1 import: a Root with an e-acute survives the import (the files have a BOM)'
Assert-True ($lp.Why -ceq "owner$($quotes[2])s trip" -and $lp.Env['NOTE'] -ceq "it$($quotes[1])s") 'H1 import: a reason and an Env value with typographic quotes survive'
# M5: the end of a disable is kept by import
Assert-True ($lp.State -eq 'disabled' -and $lp.DisabledUntil -ceq '2030-01-31T14:00:00+01:00' -and $lp.Until -eq [DateTimeOffset]::Parse('2030-01-31T14:00:00+01:00')) 'M5 import: DisabledUntil of the legacy machine is written (the machine is disabled until then)'
Assert-True (@(Get-ChildItem ([IO.Path]::GetTempPath()) -Filter "mq-import-$PID-*" -ErrorAction SilentlyContinue).Count -eq 0) 'L5 import: no read-back file with the alias and root is left in %TEMP%'
$env:MQ_MACHINES = $hm

# M4: each single quote PowerShell accepts (' and U+2018 to U+201B) round-trips in a reason and in an Env value
foreach ($q in $quotes) {
    $cp = 'U+{0:X4}' -f [int][char]$q
    $why = "owner${q}s ${q}${q}desk${q}"
    $f = Join-Path (New-TestRoot) 'q.psd1'
    Write-BomFile $f (Set-MachineStateText "@{ Alias = 'q' }" $false '' $why)
    $back = try { (Import-MqDataFile $f).DisabledReason } catch { "THREW: $($_.Exception.Message)" }
    Assert-True ($back -ceq $why) "M4 $cp : a reason with the quote round-trips (Set-MachineStateText): $back"
    Write-BomFile $f "@{ Env = $(ConvertTo-PsdValue @{ K = "p${q}q" }) }"
    $back = try { (Import-MqDataFile $f).Env.K } catch { "THREW: $($_.Exception.Message)" }
    Assert-True ($back -ceq "p${q}q") "M4 $cp : an Env value with the quote round-trips (ConvertTo-PsdValue): $back"
}
$r = Invoke-MM 'disable', 'acc', '--reason', "owner$($quotes[2])s desk"
Assert-True ($r.Code -eq 0 -and (Get-MachinesConfig -Path $hm -Now $now).Machines['acc'].Why -ceq "owner$($quotes[2])s desk") 'M4 disable: --reason "ownertypographic-quotes desk" is accepted'

# M3: a reader that holds the file while it is swapped only delays the write; the loader tries again before it calls a file invalid
$sw = New-TestRoot
Write-TestFile (Join-Path $sw 'machines\sw.psd1') "@{ Alias = 'sw'; Os = 'windows'; Root = 'C:\mq' }"
$swf = Join-Path $sw 'machines\sw.psd1'
$script:swapHold = [IO.File]::Open($swf, 'Open', 'Read', 'Read'); $script:swapPauses = 0
$script:FileSwapPause = { $script:swapPauses++; if ($script:swapHold) { $script:swapHold.Dispose(); $script:swapHold = $null } }
$swOk = $false; $swErr = ''
try { $swOk = [bool](Set-MachineState $sw 'sw' $false '' 'swap') } catch { $swErr = $_.Exception.Message } finally { if ($script:swapHold) { $script:swapHold.Dispose() } }
$script:FileSwapPause = { Start-Sleep -Milliseconds 50 }
Assert-True ($swOk -and $script:swapPauses -ge 1 -and (Import-MqDataFile $swf).Enabled -eq $false -and -not (Get-ChildItem (Join-Path $sw 'machines') -Filter '*.tmp')) "M3 write: a reader holding the file (FileShare.Read) is waited for, then the write succeeds ($swErr)"
$script:swapHold = [IO.File]::Open($swf, 'Open', 'Read', 'Read'); $script:swapPauses = 0
$script:FileSwapPause = { $script:swapPauses++ }
$swErr = ''
try { [void](Set-MachineState $sw 'sw' $true '' '') } catch { $swErr = $_.Exception.Message } finally { $script:swapHold.Dispose(); $script:swapHold = $null }
$script:FileSwapPause = { Start-Sleep -Milliseconds 50 }
Assert-True ($swErr -match 'could not rewrite sw\.psd1 \(it is unchanged\)' -and $script:swapPauses -eq 19 -and (Import-MqDataFile $swf).Enabled -eq $false -and -not (Get-ChildItem (Join-Path $sw 'machines') -Filter '*.tmp')) 'M3 write: a reader that never lets go ends in 20 tries with "could not rewrite", the file unchanged and no temp file left'
$script:ldHold = [IO.File]::Open($swf, 'Open', 'Read', 'None'); $script:ldPauses = 0
$script:ImportPause = { $script:ldPauses++; if ($script:ldHold) { $script:ldHold.Dispose(); $script:ldHold = $null } }
try { $swm = (Get-MachinesConfig -Path $sw -Now $now).Machines['sw'] } finally { if ($script:ldHold) { $script:ldHold.Dispose() }; $script:ImportPause = { Start-Sleep -Milliseconds 50 } }
Assert-True ($script:ldPauses -ge 1 -and $swm.State -eq 'disabled' -and @($swm.Errors).Count -eq 0) 'M3 load: a file that cannot be read for a moment (held by a writer) is read again, not marked invalid'
Write-TestFile (Join-Path $sw 'machines\torn.psd1') "@{ Alias = 'torn'; Os = "
$script:ldPauses = 0; $script:ImportPause = { $script:ldPauses++ }
try { $tm1 = (Get-MachinesConfig -Path $sw -Now $now).Machines['torn'] } finally { $script:ImportPause = { Start-Sleep -Milliseconds 50 } }
Assert-True ($tm1.State -eq 'invalid' -and $script:ldPauses -eq 0 -and "$($tm1.Errors)" -match 'is not valid PowerShell data') 'M3 load: a file that opens and does not parse is invalid at once (no retry)'

# L3: a quoted key and a value on the next line are rewritten; an error of the rewrite is the "could not rewrite" message
$f3 = Join-Path (New-TestRoot) 'k.psd1'
$t = Set-MachineStateText "@{ 'Enabled' = `$true; Alias = 'f'; Os = 'windows'; Root = 'C:\mq' }" $false '' 'x'
Write-TestFile $f3 $t
$k = Read-Safe $f3
Assert-True ($k.Enabled -eq $false -and $k.DisabledReason -ceq 'x' -and ([regex]::Matches($t, 'Enabled')).Count -eq 1) 'L3: a quoted key ''Enabled'' = $true is replaced in place (no second Enabled)'
$t = Set-MachineStateText "@{ `"Enabled`"=`$false; `"DisabledReason`" = 'old'; Alias = 'f' }" $true '' ''
Write-TestFile $f3 $t
$k = Read-Safe $f3
Assert-True ($k.Enabled -eq $true -and $k.DisabledReason -ceq '') 'L3: double-quoted keys too, and back to enabled'
$t = Set-MachineStateText "@{`n    Alias = 'h'; Os = 'windows'; Root = 'C:\mq'`n    Enabled =`n        `$true`n}`n" $false '' 'x'
Write-TestFile $f3 $t
$k = Read-Safe $f3
Assert-True ($k.Enabled -eq $false -and $k.DisabledReason -ceq 'x' -and $t -match "Enabled =\n        \`$false\n") 'L3: `Enabled =` with the value on the next line keeps its layout and gets the new value'
$nt = Join-Path $sw 'machines\notable.psd1'; Write-TestFile $nt 'just text'
Assert-Throws { Set-MachineState $sw 'notable' $true } 'could not rewrite notable\.psd1 \(it is unchanged\): the file has no hashtable' 'L3: an error of the text rewrite is wrapped in the "could not rewrite" message'
$bk = Join-Path $sw 'machines\broken2.psd1'; Write-TestFile $bk "@{ Alias = 'x'`n"
$wr = @(Set-MachineState $sw 'broken2' $false '' 'r' 3>&1 | Where-Object { $_ -is [Management.Automation.WarningRecord] })
Assert-True ($wr.Count -eq 1 -and "$($wr[0])" -match 'broken2\.psd1 does not parse, before or after the rewrite') 'nice: a file that does not parse before and after the rewrite says so (a warning)'

# L4: the Windows device names are no machine names
foreach ($dev in 'con', 'prn', 'aux', 'nul', 'com1', 'com9', 'lpt1', 'lpt9') {
    $c = Test-MachineConfig $dev @{ Alias = 'x'; Os = 'windows'; Root = 'C:\mq' } 'desk'
    Assert-True (-not $c.Ok -and "$($c.Errors)" -match 'reserved Windows device name') "L4: '$dev' is refused as a machine name"
}
Assert-True ((Test-MachineConfig 'console' @{ Alias = 'x'; Os = 'windows'; Root = 'C:\mq' } 'desk').Ok -and (Test-MachineConfig 'com10' @{ Alias = 'x'; Os = 'windows'; Root = 'C:\mq' } 'desk').Ok) 'L4: names that only start like a device name are fine'
$r = Invoke-MM 'add', 'nul', '--ssh', 'nulbox', '--os', 'windows', '--root', 'C:\mq', '--no-probe'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'reserved Windows device name' -and -not (Test-Path (Join-Path $hm 'machines\nul.psd1'))) 'L4 add: mq machine add nul is refused and writes nothing'

# L2: --timeout is read before anything is changed
$tm = Join-Path (New-TestRoot) 'home'; $env:MQ_MACHINES = $tm
[void](Invoke-MM 'add', 'tm', '--ssh', 'tmx', '--os', 'windows', '--root', 'C:\mq', '--no-probe')
$tf = Join-Path $tm 'machines\tm.psd1'; $tbefore = Get-Text $tf
foreach ($bad in 'abc', '-1', '1.5', '99999999999') {
    foreach ($cmdLine in @(@('disable', 'tm', '--reason', 'x', '--now', '--timeout', $bad), @('disable', 'tm', '--reason', 'x', '--wait', '--timeout', $bad), @('remove', 'tm', '--timeout', $bad))) {
        $r = Invoke-MM $cmdLine
        Assert-True ($r.Code -eq 1 -and $r.Text -match '--timeout must be a whole number of seconds' -and (Get-Text $tf) -ceq $tbefore -and -not (Test-Path "$tf.bak") -and -not (Read-StopNow $jobs 'tm') -and -not (Test-Path (Join-Path $tm 'machines\.removed'))) "L2: $($cmdLine[0]) --timeout $bad exits 1 and changes nothing (file, backup, stop marker)"
    }
}
$r = Invoke-MM 'disable', 'tm', '--reason', 'x', '--wait', '--timeout', '0'
Assert-True ($r.Code -eq 0 -and $r.Text -match 'tm is drained') 'L2: --timeout 0 is a good value'

# L5: import writes its files as one: a failure leaves no machine file; an alias already in use is refused
$l2 = Join-Path (New-TestRoot) 'two.psd1'
Write-TestFile $l2 "@{ Default = 'aa'; Machines = @{ aa = @{ Alias = 'aa'; Os = 'windows'; Root = 'C:\mq' }; bb = @{ Alias = 'bb'; Os = 'macos'; Root = '~/mq' } } }"
foreach ($stage in 'write', 'rename') {
    $ih2 = Join-Path (New-TestRoot) 'imp2'; $env:MQ_MACHINES = $ih2
    $script:ihCount = 0; $stg = $stage
    $script:MachineImportHook = { param($s, $n) if ($s -eq $stg -and ++$script:ihCount -eq 2) { throw 'disk full' } }.GetNewClosure()
    try { $r = Invoke-MM 'import', $l2 } finally { $script:MachineImportHook = $null }
    Assert-True ($r.Code -eq 1 -and $r.Text -match 'disk full' -and $r.Text -match 'nothing was written' -and @(Get-ChildItem $ih2 -Recurse -File -ErrorAction SilentlyContinue).Count -eq 0 -and -not (Test-Path (Join-Path $ih2 'machines'))) "L5 import: a failure at the second $stage leaves no .psd1, no .tmp and no config.psd1 (and no folder it made)"
}
$ih3 = Join-Path (New-TestRoot) 'imp3'; $env:MQ_MACHINES = $ih3
$r = Invoke-MM 'import', $l2
Assert-True ($r.Code -eq 0 -and @(Get-ChildItem (Join-Path $ih3 'machines') -File | ForEach-Object { $_.Name } | Sort-Object).Count -eq 2 -and -not (Get-ChildItem $ih3 -Recurse -Filter '*.tmp')) 'L5 import: the same import without a failure writes both files and leaves no .tmp'
$env:MQ_MACHINES = $mroot
$lal = Join-Path (New-TestRoot) 'alias.psd1'
Write-TestFile $lal "@{ Machines = @{ zz = @{ Alias = 'BLD'; Os = 'windows'; Root = 'C:\mq' } } }"
$r = Invoke-MM 'import', $lal
Assert-True ($r.Code -eq 1 -and $r.Text -match "zz: alias 'BLD' is already used by machine 'builder'" -and -not (Test-Path (Join-Path $mroot 'machines\zz.psd1')) -and -not (Get-ChildItem (Join-Path $mroot 'machines') -Filter '*.tmp')) 'L5 import: an alias the target folder already uses is refused, nothing written'
$lal2 = Join-Path (New-TestRoot) 'alias2.psd1'
Write-TestFile $lal2 "@{ Machines = @{ m1 = @{ Alias = 'same'; Os = 'windows'; Root = 'C:\mq' }; m2 = @{ Alias = 'SAME'; Os = 'windows'; Root = 'C:\mq2' } } }"
$r = Invoke-MM 'import', $lal2
Assert-True ($r.Code -eq 1 -and $r.Text -match "m2: alias 'SAME' is already used by machine 'm1'" -and -not (Test-Path (Join-Path $mroot 'machines\m1.psd1'))) 'L5 import: two machines of the import with one alias are refused'

# B2.13: a legacy machine that already has a Project table keeps it: the moved keys join Project.<project>, a key both have keeps the Project value
$lpj = Join-Path (New-TestRoot) 'project.psd1'
Write-TestFile $lpj "@{ Machines = @{ old1 = @{ Alias = 'old1'; Os = 'windows'; Root = 'C:\mq'; ToolPath = 'C:\t'; Both = 'top'; Project = @{ other = @{ K = 1 }; app = @{ Both = 'table'; Own = 2 } } } } }"
$ihp = Join-Path (New-TestRoot) 'imp-project'; $env:MQ_MACHINES = $ihp
$r = Invoke-MM 'import', $lpj
$lpm = (Get-MachinesConfig -Path $ihp).Machines['old1']
Assert-True ($r.Code -eq 0 -and @($lpm.Errors).Count -eq 0) 'B2.13 import: a legacy machine with a Project table and unknown top-level keys imports'
Assert-True ((Get-MachineProjectKey $lpm 'other' 'K') -eq 1 -and (Get-MachineProjectKey $lpm 'app' 'Own') -eq 2) 'B2.13 import: the legacy Project table is kept (another project''s key, and the keys of Project.<this project>)'
Assert-True ((Get-MachineProjectKey $lpm 'app' 'ToolPath') -eq 'C:\t' -and (Get-MachineProjectKey $lpm 'app' 'Both') -ceq 'table') 'B2.13 import: the moved key joins Project.app; a key both name keeps the Project value'
Assert-True ($r.Text -match 'old1: ToolPath moved to Project\.app' -and $r.Text -match 'old1: Both is also in Project\.app') 'B2.13 import: the notes say what moved and what conflicted'
$env:MQ_MACHINES = $mroot

# N1: *.import.tmp files an import killed long ago left behind go; a young one (another import may be running) stays
$ihn = Join-Path (New-TestRoot) 'imp-sweep'; New-Item -ItemType Directory -Force (Join-Path $ihn 'machines') | Out-Null
$oldTmp = Join-Path $ihn 'machines\zz.psd1.import.tmp'; $oldTmp2 = Join-Path $ihn 'config.psd1.import.tmp'; $youngTmp = Join-Path $ihn 'machines\yy.psd1.import.tmp'
foreach ($f in $oldTmp, $oldTmp2, $youngTmp) { [IO.File]::WriteAllText($f, 'x') }
foreach ($f in $oldTmp, $oldTmp2) { [IO.File]::SetLastWriteTimeUtc($f, [datetime]::UtcNow.AddHours(-3)) }
$env:MQ_MACHINES = $ihn
$r = Invoke-MM 'import', $l2
Assert-True ($r.Code -eq 0 -and -not (Test-Path $oldTmp) -and -not (Test-Path $oldTmp2) -and (Test-Path $youngTmp)) 'N1 import: an import.tmp older than an hour is removed (machines folder and root), a young one stays'
$env:MQ_MACHINES = $mroot

# nice to have: the time of a disable is read against the caller's clock; a stop with a bad run id is refused before a process starts
$far = [datetime]'2030-01-01T10:00:00'
Assert-True ((Format-MachineTime ([DateTimeOffset]$far.AddDays(2)) $far) -match '^[A-Z][a-z]{2} \d\d:\d\d$' -and (Format-MachineTime ([DateTimeOffset]$far.AddDays(20)) $far) -match '^2030-01-21 \d\d:\d\d$') 'nice: Format-MachineTime counts "this week" from the $Now it is given, not the real clock'
$sr = Wait-MqRemoteStop (Start-MqRemoteStop 'builder' 'run; evil' '')
Assert-True (-not $sr.Ok -and $sr.Text -match 'not a run id') 'nice: Start-MqRemoteStop refuses a run id that is not a plain name'

# ================= the QMF re-audit's findings: a machine file is decoded by its BOM, else UTF-8, else the ANSI code page, on both editions =================
$cafe = "D:\Caf${e}"
$qm = Join-Path (New-TestRoot) 'qm'; $env:MQ_MACHINES = $qm
function New-QmFile([string]$Name, [byte[]]$Bytes) { $p = Join-Path $qm "machines\$Name.psd1"; [void](New-Item -ItemType Directory -Force (Split-Path -Parent $p)); [IO.File]::WriteAllBytes($p, $Bytes); $p }
$qmText = "@{`r`n    Alias = 'qm'; Os = 'windows'; Root = '$cafe'`r`n}`r`n"
$ansi = Get-MachineAnsiEncoding
$cp1252 = [Text.Encoding]::GetEncoding(1252)

# the decode function, by bytes (the same on both editions: the ANSI decoder is an argument)
$nbBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($qmText)
Assert-True ((ConvertFrom-MachineFileBytes $nbBytes $null 'x.psd1') -ceq $qmText) 'QMF decode: UTF-8 without a BOM is UTF-8 (no ANSI decoder needed)'
Assert-True ((ConvertFrom-MachineFileBytes ([byte[]]((New-Object System.Text.UTF8Encoding($true)).GetPreamble() + $nbBytes)) $null 'x.psd1') -ceq $qmText) 'QMF decode: a UTF-8 BOM is dropped'
foreach ($enc in @([Text.Encoding]::Unicode, [Text.Encoding]::BigEndianUnicode, [Text.Encoding]::UTF32, (New-Object System.Text.UTF32Encoding($true, $true)))) {
    Assert-True ((ConvertFrom-MachineFileBytes ([byte[]]($enc.GetPreamble() + $enc.GetBytes($qmText))) $null 'x.psd1') -ceq $qmText) "QMF decode: $($enc.WebName) with its BOM"
}
$ansiBytes = $cp1252.GetBytes($qmText)
Assert-True ((ConvertFrom-MachineFileBytes $ansiBytes $cp1252 'x.psd1') -ceq $qmText) 'QMF decode: cp1252 bytes are the ANSI code page when the decoder is given (the branch PowerShell 7 takes, whatever the edition running this)'
Assert-Throws { ConvertFrom-MachineFileBytes $ansiBytes $null 'x.psd1' } 'x\.psd1 is neither UTF-8 nor marked by a BOM: save it as UTF-8' 'QMF decode: no ANSI decoder: the file is refused with the sentence'
Assert-True ($null -ne $ansi -or $env:OS -ne 'Windows_NT') 'QMF: on Windows the ANSI code page has a decoder (PowerShell 7 included)'

# F1: a cp1252 file without a BOM: the e-acute survives disable (the file gets a BOM)
if ($ansi -and $ansi.GetString($ansi.GetBytes($cafe)) -ceq $cafe) {
    $p = New-QmFile 'ansi' ($ansi.GetBytes($qmText))
    $r = Invoke-MM 'disable', 'ansi', '--reason', 'x'
    Assert-True ($r.Code -eq 0 -and (Test-Bom $p) -and (Import-MqDataFile $p).Root -ceq $cafe) "QMF F1 [$($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion)]: an ANSI file (code page $($ansi.CodePage)) keeps its e-acute through disable and is written with a BOM"
} else { Write-Host "SKIP QMF F1: this machine's ANSI code page cannot hold an e-acute" }

# F2: UTF-16LE with a BOM (what Windows PowerShell 5.1's Out-File writes): disable, then remove
$p = New-QmFile 'wide' ([byte[]]([Text.Encoding]::Unicode.GetPreamble() + [Text.Encoding]::Unicode.GetBytes($qmText)))
$r = Invoke-MM 'disable', 'wide', '--reason', 'moving'
Assert-True ($r.Code -eq 0 -and (Test-Bom $p) -and (Import-MqDataFile $p).Root -ceq $cafe -and (Import-MqDataFile $p).Enabled -eq $false) "QMF F2: a UTF-16LE file can be disabled: the Root keeps its e-acute and the file is UTF-8 with a BOM ($($r.Text))"
$p = New-QmFile 'wide2' ([byte[]]([Text.Encoding]::Unicode.GetPreamble() + [Text.Encoding]::Unicode.GetBytes($qmText)))
$r = Invoke-MM 'remove', 'wide2'
Assert-True ($r.Code -eq 0 -and -not (Test-Path -LiteralPath $p)) "QMF F2: a UTF-16LE file can be removed ($($r.Text))"
$p = New-QmFile 'wide3' ([byte[]]([Text.Encoding]::BigEndianUnicode.GetPreamble() + [Text.Encoding]::BigEndianUnicode.GetBytes($qmText)))
[void](Invoke-MM 'disable', 'wide3', '--reason', 'moving')
Assert-True ((Test-Bom $p) -and (Import-MqDataFile $p).Root -ceq $cafe) 'QMF F2: a UTF-16BE file can be disabled too'

# F3: import of a legacy file without a BOM, UTF-8: the Root keeps its e-acute (Windows PowerShell 5.1 alone would read it as the ANSI code page)
$qi = Join-Path (New-TestRoot) 'qi'; $env:MQ_MACHINES = $qi
$legQ = Join-Path (New-TestRoot) 'leg-nobom.psd1'
[IO.File]::WriteAllBytes($legQ, (New-Object System.Text.UTF8Encoding($false)).GetBytes("@{ Default = 'bld'; Machines = @{ bld = @{ Alias = 'bld'; Os = 'windows'; Root = '$cafe' } } }"))
$r = Invoke-MM 'import', $legQ
$qlp = Join-Path $qi 'machines\bld.psd1'
Assert-True ($r.Code -eq 0 -and (Test-Path -LiteralPath $qlp) -and (Import-MqDataFile $qlp).Root -ceq $cafe -and (Test-Bom $qlp)) "QMF F3: import of a UTF-8 legacy file without a BOM keeps the e-acute ($($r.Text))"
Assert-True (-not (Get-ChildItem $qi -Recurse -Filter '*.tmp')) 'QMF F3: import leaves no .tmp (the BOM copy of the legacy file is gone)'
$qi2 = Join-Path (New-TestRoot) 'qi2'; $env:MQ_MACHINES = $qi2
$legW = Join-Path (New-TestRoot) 'leg-wide.psd1'
[IO.File]::WriteAllBytes($legW, [byte[]]([Text.Encoding]::Unicode.GetPreamble() + [Text.Encoding]::Unicode.GetBytes("@{ Machines = @{ bld = @{ Alias = 'bld'; Os = 'windows'; Root = '$cafe' } } }")))
$r = Invoke-MM 'import', $legW
Assert-True ($r.Code -eq 0 -and (Import-MqDataFile (Join-Path $qi2 'machines\bld.psd1')).Root -ceq $cafe) 'QMF F3: import of a UTF-16 legacy file keeps the e-acute'
$qi3 = Join-Path (New-TestRoot) 'qi3'; $env:MQ_MACHINES = $qi3
$legBad = Join-Path (New-TestRoot) 'leg-bad.psd1'
Write-TestFile $legBad '@{ Machines = '
$r = Invoke-MM 'import', $legBad
Assert-True ($r.Code -eq 1 -and $r.Text -match 'leg-bad\.psd1 is not valid PowerShell data' -and $r.Text -notmatch 'legacy\.psd1\.import' -and -not (Test-Path $qi3)) 'QMF F3: a legacy file that does not parse is named by its own name, and no folder is left'

# ================= the Q7C audit's findings (config and machines) =================
# L2: a machine file that is half written for a moment is no machine gone for good: the job that only it can take waits for the next reading
$st = Join-Path (New-TestRoot) 'settle'
$stf = Join-Path $st 'machines\half.psd1'
Write-TestFile $stf ''
$s1 = (Get-MachinesConfig -Path $st -Now $now).Machines['half']
$a1 = Get-MachineAbsence $s1 $now
Assert-True ($s1.State -eq 'invalid' -and $a1 -and -not $a1.Permanent) 'L2: an empty (half written) machine file is absent, not permanently: a waiting job survives the reading'
Write-TestFile $stf "@{ Alias = 'half'; Os = 'windows'; Root = 'C:\mq' }"
$s2 = (Get-MachinesConfig -Path $st -Now $now).Machines['half']
Assert-True ($null -eq (Get-MachineAbsence $s2 $now)) 'L2: the next reading finds the complete file: the machine takes jobs'
Write-TestFile $stf ''; (Get-Item $stf).LastWriteTimeUtc = [DateTime]::UtcNow.AddSeconds(-30)
$s3 = (Get-MachinesConfig -Path $st -Now $now).Machines['half']
Assert-True ((Get-MachineAbsence $s3 $now).Permanent) 'L2: an invalid file that is 30 s old is permanently absent (as before)'
Assert-True ((Get-MachineAbsence ([pscustomobject]@{ Name = 'x'; Errors = @('e'); Enabled = $false; Maintenance = @(); Why = 'e' }) $now).Permanent) 'L2: a hand-made invalid machine (no Settling field) is permanently absent (as before)'

# L5: a drain wait counts a Stopwatch, not the wall clock (a stepped clock stands for the Stopwatch)
$script:el = [TimeSpan]::Zero
$mono = New-MonotonicClock { $script:el }
$m0 = & $mono; $script:el = [TimeSpan]::FromSeconds(7); $m1 = & $mono
Assert-Equal (($m1 - $m0).TotalSeconds) 7 'L5: New-MonotonicClock reads start + elapsed: 7 s on the stepped source are 7 s on the clock, whatever the wall clock does'
$lease5 = Open-Lease $jobs 'steady' 1 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); worktree = 'w5'; class = 'test'; since = (Get-Date).ToString('s'); slot = 0; admitted = [DateTime]::UtcNow.Ticks })
$script:el = [TimeSpan]::Zero; $script:polls = 0
$d = Wait-MachineDrained $jobs 'steady' 10 $null 2000 { param($ms) $script:el += [TimeSpan]::FromMilliseconds($ms); $script:polls++ } (New-MonotonicClock { $script:el })
Assert-True (-not $d.Drained -and $script:polls -eq 5 -and [int]$d.Waited -eq 10) 'L5: the drain wait on the monotonic clock gives up after its 10 s (5 polls of 2 s on the stepped source)'
$d = Wait-MachineDrained $jobs 'steady' 1 $null 200
Assert-True (-not $d.Drained -and $d.Waited -ge 1 -and $d.Waited -lt 30 -and @($d.Leases).Count -eq 1) 'L5: with no clock given the wait uses the monotonic one and ends at its timeout (1 s)'
Close-Lease $lease5

# L6: a stop that does not end within the cap is ended with everything it started; a stop that ended is read with a bound (a grandchild that holds the pipe cannot hold the command)
if ($env:OS -eq 'Windows_NT') {
    $exeP = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $tdir = New-TestRoot
    $startTree = {
        param([string]$PidFile, [bool]$ParentWaits)
        $script6 = "`$c = Start-Process -FilePath '$exeP' -ArgumentList '-NoProfile','-Command','Start-Sleep -Seconds 120' -NoNewWindow -PassThru; Set-Content -LiteralPath '$PidFile' -Value `$c.Id; $(if ($ParentWaits) { 'Start-Sleep -Seconds 120' } else { 'exit 0' })"
        $psi = New-Object Diagnostics.ProcessStartInfo $exeP, "-NoProfile -NonInteractive -EncodedCommand $([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script6)))"
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.RedirectStandardInput = $true
        $p = New-Object Diagnostics.Process; $p.StartInfo = $psi; [void]$p.Start(); $p.StandardInput.Close()
        $h = New-MqStopHandle $p
        $wsw = [Diagnostics.Stopwatch]::StartNew()
        $cp = 0
        while ($wsw.Elapsed.TotalSeconds -lt 90) {
            $txt = if (Test-Path -LiteralPath $PidFile) { "$(Get-Content -LiteralPath $PidFile -Raw -ErrorAction SilentlyContinue)".Trim() } else { '' }
            if ($txt -match '^\d+$') { $cp = [int]$txt; break }
            Start-Sleep -Milliseconds 100
        }
        $own = @(foreach ($id in $p.Id, $cp) { if ($id -gt 0) { try { $o = [Diagnostics.Process]::GetProcessById($id); [void]$o.Handle; $o } catch { } } })      # (held handles: the pids stay ours until the cleanup)
        @{ Handle = $h; Parent = $p.Id; Child = $cp; Own = $own }
    }
    $waitGone = { param([int]$ProcId) $sw = [Diagnostics.Stopwatch]::StartNew(); while ((Get-Process -Id $ProcId -ErrorAction SilentlyContinue) -and $sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 100 }; -not (Get-Process -Id $ProcId -ErrorAction SilentlyContinue) }
    $script:MqRemoteStopCapSec = 1
    $t6 = & $startTree (Join-Path $tdir 'child1.pid') $true
    try {
        $res6 = Wait-MqRemoteStop $t6.Handle
        Assert-True ($t6.Child -gt 0 -and -not $res6.Ok -and $res6.Text -match 'did not end in 1 s') 'L6: a stop that outlives the cap says so (Ok = $false)'
        Assert-True ((& $waitGone $t6.Parent) -and (& $waitGone $t6.Child)) 'L6: and the stop and the process it started are both ended (the whole tree, not the parent only)'
    } finally { foreach ($x in $t6.Own) { if (-not $x.HasExited) { & taskkill.exe /PID $x.Id /T /F 2>&1 | Out-Null } } }
    $script:MqRemoteStopCapSec = 180
    $t7 = & $startTree (Join-Path $tdir 'child2.pid') $false
    try {
        $sw7 = [Diagnostics.Stopwatch]::StartNew()
        $res7 = Wait-MqRemoteStop $t7.Handle
        Assert-True ($t7.Child -gt 0 -and $res7.Ok -and $sw7.Elapsed.TotalSeconds -lt 60) 'L6: a stop that exited 0 returns its result at once even while a process it started still holds its output pipe (the read is bounded)'
    } finally { foreach ($x in $t7.Own) { if (-not $x.HasExited) { & taskkill.exe /PID $x.Id /T /F 2>&1 | Out-Null } } }
} else { Write-Host 'SKIP L6: the process tree test needs Windows' }

# N3: a file with no `@{` cannot be rewritten: the error says what to do
$nt3 = Join-Path $sw 'machines\notable3.psd1'; Write-TestFile $nt3 'just text'
Assert-Throws { Set-MachineState $sw 'notable3' $true } 'delete machines\\notable3\.psd1 by hand' 'N3: a file with no hashtable: the message says to delete machines\<name>.psd1 by hand'

foreach ($v in 'MQ_MACHINES', 'MQ_JOBS_DIR', 'MQ_PROJECT_CONFIG') { Remove-Item -Path "Env:$v" -ErrorAction SilentlyContinue }
Complete-Tests
