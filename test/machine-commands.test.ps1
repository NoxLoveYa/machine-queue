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
$d = Wait-MachineDrained $jobs 'builder' 600 { param($n) @{ Ok = $false } } 2000 { throw 'must not sleep' } $clock
Assert-True ($d.Drained -and $null -eq $d.Runners) 'drain: a machine the probe cannot reach counts as no runs (a dead machine must be removable)'
$d = Wait-MachineDrained $jobs 'never-seen' 600 $null 2000 { throw 'must not sleep' } $clock
Assert-True $d.Drained 'drain: a machine with no lease at all is drained at once'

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
$f = @(& $chk @{ Code = 1; Out = ''; Err = 'weird failure'; GitCode = 1; GitOut = '' })
Assert-True ($f[0].Name -eq 'ssh' -and $f[0].Text -match 'exit 1\): weird failure' -and $f[0].Fix -match 'default shell') 'checks: any other failure keeps its text'
$f = @(& $chk @{ Code = 0; Out = "free_gb=10`n"; Err = ''; GitCode = 0; GitOut = 'git version 2' })
Assert-True (@($f | Where-Object { $_.Name -eq 'agent shell' -and -not $_.Ok }).Count -eq 1 -and @($f | Where-Object { $_.Name -eq 'ssh' -and $_.Ok }).Count -eq 1) 'checks: a probe with no host= line says the shell did not run the agent'
$f = @(& $chk @{ Code = 0; Out = "host=h`n"; Err = ''; GitCode = 1; GitOut = 'git: command not found' })
Assert-True (@($f | Where-Object { $_.Name -eq 'git' -and -not $_.Ok -and $_.Fix -match 'install git' }).Count -eq 1) 'checks: git missing'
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
    Default  = 'laptop'
    Machines = @{
        laptop = @{
            Alias = 'lap'; Os = 'windows'; Root = 'C:\mq'; Slots = 1; TestThreads = 16
            MaxJobs = 6; KeepFreeGb = 3; MemGb = 27; Threads = 32; BudgetGb = 250
            Classes = @('win-run', 'win')
        }
        'mac-1' = @{
            Alias = 'mac'; Os = 'macos'; Root = '~/mq'; Slots = 2; Tool = `$true; ToolRoot = '~/dev'
            KeepFreeGb = 2; MemGb = 18; Threads = 12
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
Assert-Equal (@(Get-ChildItem (Join-Path $mroot2 'machines') -File | ForEach-Object { $_.Name } | Sort-Object)) @('laptop.psd1', 'mac-1.psd1') 'import: one file per machine'
Assert-Equal (Get-Text $src) $srcBefore 'import: the legacy file is kept as it was'
Assert-Match (Get-Text (Join-Path $mroot2 'config.psd1')) "Default = 'laptop'" 'import: the Default goes to config.psd1'
$ic = Get-MachinesConfig -Path $mroot2 -Now $now -DispatcherName 'desk'
$lp = $ic.Machines['laptop']; $mc = $ic.Machines['mac-1']
Assert-True ($ic.Default -eq 'laptop' -and $lp.MaxJobs -eq 6 -and $lp.MemGb -eq 27 -and $lp.Threads -eq 32 -and $lp.TestThreads -eq 16 -and $lp.BudgetGb -eq 250 -and @($lp.Errors).Count -eq 0) 'import: the laptop keeps its values (MaxJobs wins over Slots)'
Assert-True ($mc.MaxJobs -eq 2 -and $mc.Os -eq 'macos' -and $mc.Alias -eq 'mac' -and @($mc.Errors).Count -eq 0) 'import: Slots becomes MaxJobs where MaxJobs is not set'
Assert-True (@($lp.Classes).Count -eq 0 -and @($mc.Classes).Count -eq 0) 'import: the legacy Classes list is dropped'
Assert-True ((Get-MachineProjectKey $mc 'app' 'ToolRoot') -eq '~/dev' -and (Get-MachineProjectKey $mc 'app' 'Tool') -eq $true) 'import: Tool and ToolRoot (keys the format does not know) go under Project.<the current project> (read with Get-MachineProjectKey)'
Assert-True ($r.Text -match 'laptop: the legacy Classes list \(win-run, win\) dropped' -and $r.Text -match 'laptop: Slots dropped \(MaxJobs is set\)' -and $r.Text -match 'mac-1: Slots = 2 became MaxJobs' -and $r.Text -match 'mac-1: Tool moved to Project.app' -and $r.Text -match 'mac-1: the legacy Classes list \(xcheck\) dropped') 'import: one line for each thing it dropped or moved'
$r = Invoke-MM 'import', $src
Assert-True ($r.Code -eq 1 -and $r.Text -match 'laptop.psd1 exists already; nothing was written') 'import: an existing machine file is refused, nothing is written'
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
Assert-True ($r.Code -eq 0 -and (Get-Text (Join-Path $mroot4 'config.psd1')) -eq "@{ Default = 'mine' }" -and $r.Text -match "config.psd1 exists: Default 'laptop' not written") 'import: an existing config.psd1 is not overwritten (and says so)'

foreach ($v in 'MQ_MACHINES', 'MQ_JOBS_DIR', 'MQ_PROJECT_CONFIG') { Remove-Item -Path "Env:$v" -ErrorAction SilentlyContinue }
Complete-Tests
