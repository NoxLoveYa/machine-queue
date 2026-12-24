# The commands of `mq machine` (docs/machines.md): list, probe, add, remove, disable, enable, import. Dot-sourced by lib/machines.ps1 (the loader, the validation and
# the states live there; the rewrite of a state and the drain wait in lib/machine-state.ps1). Works in Windows PowerShell 5.1 and PowerShell 7.
# The commands that stop runs or wait for a drain need lib/job-queue.ps1 (leases) and lib/job-lib.ps1; `mq machine` loads them (bin/mq.ps1). The agent probe needs lib/remote-lib.ps1.

# ---- list ----
function Format-MachineTime($t, [datetime]$Now = (Get-Date)) {
    if ($null -eq $t) { return '' }
    $l = ([DateTimeOffset]$t).ToLocalTime()
    $fmt = if (($l - [DateTimeOffset]$Now).TotalDays -gt 6) { 'yyyy-MM-dd HH:mm' } else { 'ddd HH:mm' }
    $l.ToString($fmt, $script:Invariant)
}

function Format-MachineState($m, [datetime]$Now = (Get-Date)) {
    switch ($m.State) {
        'invalid' { return "invalid: $(@($m.Errors) -join '; ')" }
        'disabled' {
            $u = if ($m.Until) { " until $(Format-MachineTime $m.Until $Now)" } else { '' }
            return "disabled${u}: $($m.Why)"
        }
        'maintenance' { return "maintenance now (until $(Format-MachineTime $m.Until $Now)): $($m.Why)" }
    }
    if ($m.Expired) { 'enabled (disable expired)' } else { 'enabled' }
}

function Format-MachineCapacity($m) {
    $jobs = if ($null -ne $m.MaxJobs) { "$($m.MaxJobs) jobs" } else { 'jobs ?' }
    $mem = if ($null -ne $m.MemGb) { "$($m.MemGb) GB" } else { '? GB' }
    $thr = if ($null -ne $m.Threads) { "$($m.Threads) thr" } else { '? thr' }
    "$jobs, $mem, $thr"
}

# The last probe of a machine as the queue left it (<jobs dir>\probe-<name>.json): @{ Ok; Age (seconds) } or $null when there is none.
function Get-MachineLastProbe([string]$JobsDir, [string]$Name, [datetime]$Now = (Get-Date)) {
    if (-not $JobsDir) { return $null }
    $f = Join-Path $JobsDir "probe-$Name.json"
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { return $null }
    try { $p = [IO.File]::ReadAllText($f) | ConvertFrom-Json } catch { return $null }
    if (-not $p -or "$($p.Time)" -notmatch '^\d{1,19}$') { return $null }
    $age = [Math]::Max(0, (($Now.ToUniversalTime().Ticks - [long]"$($p.Time)") / 1e7))
    @{ Ok = [bool]$p.Ok; Age = [int]$age }
}
function Format-MachineAge([double]$sec) {
    if ($sec -lt 90) { return "$([int]$sec) s ago" }
    if ($sec -lt 5400) { return "$([int]($sec / 60)) min ago" }
    if ($sec -lt 129600) { return "$([int]($sec / 3600)) h ago" }
    "$([int]($sec / 86400)) d ago"
}

# One line per machine, columns padded. The probe column is the last probe the queue cached ('-' without one).
function Format-MachineList($cfg, [string]$JobsDir = '', [datetime]$Now = (Get-Date)) {
    $rows = @()
    foreach ($name in $cfg.Machines.Keys) {
        $m = $cfg.Machines[$name]
        $via = if ($m.Transport -eq 'ssh') { "ssh $($m.Alias)" } else { $m.Transport }
        $classes = if (@($m.Classes).Count) { @($m.Classes) -join ',' } else { 'all' }
        $lp = Get-MachineLastProbe $JobsDir $name $Now
        $probe = if ($lp) { "probe: $(if ($lp.Ok) { 'ok' } else { 'down' }) $(Format-MachineAge $lp.Age)" } else { 'probe: -' }
        $rows += , @($(if ($name -eq $cfg.Default) { "$name *" } else { $name }), $via, $(if ($m.Os) { $m.Os } else { '?' }), (Format-MachineCapacity $m), "classes: $classes", $probe, (Format-MachineState $m $Now))
    }
    if (-not $rows.Count) { return @('no machines (add one with mq machine add)') }
    $w = @(0) * 6
    foreach ($r in $rows) { for ($i = 0; $i -lt 6; $i++) { if ($r[$i].Length -gt $w[$i]) { $w[$i] = $r[$i].Length } } }
    foreach ($r in $rows) { ((0..5 | ForEach-Object { $r[$_].PadRight($w[$_]) }) -join '  ') + '  ' + $r[6] }
}

function ConvertTo-MachineListJson($cfg, [string]$JobsDir = '', [datetime]$Now = (Get-Date)) {
    $list = @()
    foreach ($name in $cfg.Machines.Keys) {
        $m = $cfg.Machines[$name]
        $lp = Get-MachineLastProbe $JobsDir $name $Now
        $list += [ordered]@{
            name = $m.Name; default = ($name -eq $cfg.Default); transport = $m.Transport; alias = $m.Alias; os = $m.Os; root = $m.Root
            state = $m.State; reason = $m.Why; until = $(if ($m.Until) { $m.Until.ToString('o', $script:Invariant) } else { $null }); expired = $m.Expired
            maxJobs = $m.MaxJobs; memGb = $m.MemGb; threads = $m.Threads; classes = @($m.Classes)
            errors = @($m.Errors); warnings = @($m.Warnings); probe = $(if ($lp) { [ordered]@{ ok = $lp.Ok; ageSeconds = $lp.Age } } else { $null })
        }
    }
    ConvertTo-Json -InputObject ([ordered]@{ default = $cfg.Default; machines = $list; warnings = @($cfg.Warnings) }) -Depth 6
}

# ---- the agent probe ----
# Test hook: a scriptblock (machine name -> @{ Code; Out; Err; GitCode; GitOut; GitErr }) that replaces the call to the machine.
$script:MachineAgentHook = $null

# One call of the agent's probe and a `git --version`, as @{ Code; Out; Err; GitCode; GitOut; GitErr }; $null when the transport is not part of this process (no lib/remote-lib.ps1)
# or the machine has no agent (a fake or local one). $cfg is Get-MachinesConfig's result.
function Invoke-MachineAgent($cfg, [string]$Name, [string]$Toolchain = '') {
    if ($script:MachineAgentHook) { return (& $script:MachineAgentHook $Name) }
    $m = $cfg.Machines[$Name]
    if (-not $m -or $m.Transport -ne 'ssh' -or -not (Get-Command Invoke-AgentRetry -ErrorAction SilentlyContinue)) { return $null }
    try { $rm = Resolve-Machine $cfg $Name } catch { return @{ Code = 1; Out = ''; Err = $_.Exception.Message; GitCode = 1; GitOut = ''; Config = $true } }
    $r = Invoke-Agent $rm 'probe' (Get-ProbeVars $rm $Toolchain) 90
    $g = @{ Code = 1; Out = ''; Err = '' }
    if ($r.Code -eq 0) { try { $g = Invoke-RemoteText $rm 'git --version' 30 } catch { $g = @{ Code = 1; Out = ''; Err = $_.Exception.Message } } }
    @{ Code = $r.Code; Out = "$($r.Out)"; Err = "$($r.Err)"; GitCode = $g.Code; GitOut = "$($g.Out)"; GitErr = "$($g.Err)" }
}

# What an agent probe says, as checks: a list of @{ Name; Ok; Text; Fix }. Pure: $r is Invoke-MachineAgent's answer. $ToolchainRefusal is the text of a toolchain
# the machine lacks or has different ('' = fine or not asked).
function Get-MachineProbeChecks($m, $r, [string]$ToolchainRefusal = '') {
    $checks = @()
    $alias = $m.Alias
    if ($r.ContainsKey('Config')) {
        return @(@{ Name = 'config'; Ok = $false; Text = "$($r.Err)"; Fix = 'correct the machine file (mq machine list shows the errors)' })
    }
    if ($r.Code -ne 0) {
        $e = "$($r.Err)"
        if ($e -match 'no script on stdin') {
            $checks += @{ Name = 'ssh'; Ok = $false; Text = "the call to '$alias' sent no script (no script on stdin)"; Fix = $script:SshStallHint }
        } elseif ($e -match 'Could not resolve hostname|Name or service not known|no such host|nodename nor servname') {
            $checks += @{ Name = 'ssh alias'; Ok = $false; Text = "ssh cannot resolve '$alias'"; Fix = "add a Host $alias entry to ~/.ssh/config with its HostName and User (examples/ssh-config.example), or correct Alias in the machine file" }
        } elseif ($e -match 'Permission denied|publickey|Too many authentication failures') {
            $checks += @{ Name = 'ssh key'; Ok = $false; Text = "the machine refused the key for '$alias'"; Fix = 'add your public key to the account''s authorized_keys on the machine (Windows administrators: C:\ProgramData\ssh\administrators_authorized_keys) and set IdentityFile in the Host entry' }
        } elseif ($e -match 'Connection refused|timed out|No route to host|Connection reset|Connection closed|not known|unreachable') {
            $checks += @{ Name = 'sshd'; Ok = $false; Text = "nothing answers ssh at '$alias'"; Fix = 'start sshd on the machine and open its port in the firewall (examples/sshd-windows.md, examples/sshd-worker.conf); check the HostName and the machine is awake' }
        } else {
            $checks += @{ Name = 'ssh'; Ok = $false; Text = "the call to '$alias' failed (exit $($r.Code)): $((Format-MqOneLine $e))"; Fix = 'run ssh -v ' + $alias + ' to see why; the machine''s default shell must be PowerShell (Windows) or a POSIX shell with bash (macOS)' }
        }
        return $checks
    }
    $kv = Read-ProbeOutputText "$($r.Out)"
    $checks += @{ Name = 'ssh'; Ok = $true; Text = "reached '$alias'"; Fix = '' }
    if (-not $kv.ContainsKey('host')) {
        $checks += @{ Name = 'agent shell'; Ok = $false; Text = 'the probe script ran but answered no host= line'; Fix = 'the machine''s ssh shell must be PowerShell 5.1 or later (Windows) or bash (macOS): set the default shell (examples/sshd-windows.md)' }
    } else { $checks += @{ Name = 'agent shell'; Ok = $true; Text = "host $($kv['host'])"; Fix = '' } }
    if ($r.GitCode -ne 0 -or "$($r.GitOut)" -notmatch 'git version') {
        $said = "$($r.GitErr) $($r.GitOut)".Trim()
        # only the shell's own "no such command" says git is missing; a dropped or timed-out call says nothing about it
        if ($said -match '(?i)CommandNotFoundException|command not found|git: not found|''git'' is not recognized') {
            $checks += @{ Name = 'git'; Ok = $false; Text = 'git is not on the PATH of an ssh login'; Fix = 'install git on the machine (Windows: winget install Git.Git; macOS: xcode-select --install) and make sure the ssh shell finds it' }
        } else { $checks += @{ Name = 'git'; Ok = $false; Text = "could not check git (exit $($r.GitCode): $(Format-MqOneLine $said))"; Fix = "run ssh $alias git --version to see why" } }
    } else { $checks += @{ Name = 'git'; Ok = $true; Text = "$("$($r.GitOut)".Trim())"; Fix = '' } }
    if ($ToolchainRefusal) { $checks += @{ Name = 'toolchain'; Ok = $false; Text = $ToolchainRefusal; Fix = 'install the toolchain the project names on the machine (rustup toolchain install <name>)' } }
    elseif ($kv.ContainsKey('rustc')) { $checks += @{ Name = 'toolchain'; Ok = $true; Text = "rustc $($kv['rustc'])"; Fix = '' } }
    $checks
}
# (Read-ProbeOutput of lib/remote-lib.ps1, without needing it loaded)
function Read-ProbeOutputText([string]$Text) {
    $kv = @{}
    foreach ($l in ($Text -split "`r?`n")) { if ($l -match '^(\w+)=(.*)$') { $kv[$Matches[1]] = $Matches[2].Trim() } }
    $kv
}

# Probes one machine: @{ Ran; Checks } (Ran = $false: the machine has no agent here, a fake or local one, or the transport is not loaded).
function Get-MachineProbeResult($cfg, [string]$Name, [string]$Toolchain = '', [string]$ControllerId = '') {
    $m = $cfg.Machines[$Name]
    $r = Invoke-MachineAgent $cfg $Name $Toolchain
    if ($null -eq $r) { return @{ Ran = $false; Checks = @() } }
    $refusal = ''
    if ($r.Code -eq 0 -and $Toolchain -and (Get-Command Get-ToolchainRefusal -ErrorAction SilentlyContinue)) {
        $ref = Get-ToolchainRefusal $Toolchain $ControllerId (Read-ProbeOutputText "$($r.Out)")['rustc']
        if ($ref) { $refusal = "$($ref.Reason)" }
    }
    # Kv: what the agent answered (key=value lines), $null when it did not run
    @{ Ran = $true; Checks = @(Get-MachineProbeChecks $m $r $refusal); Kv = $(if ($r.Code -eq 0 -and -not $r.ContainsKey('Config')) { Read-ProbeOutputText "$($r.Out)" } else { $null }) }
}
# Prints the checks of a probe result with their fixes; returns $true when all pass.
function Write-MachineProbeResult($cfg, [string]$Name, $res) {
    if (-not $res.Ran) { Write-Host "  agent probe: none for transport '$($cfg.Machines[$Name].Transport)'"; return $true }
    $ok = $true
    foreach ($c in $res.Checks) {
        Write-Host "  $(if ($c.Ok) { 'ok  ' } else { 'FAIL' }) $($c.Name): $($c.Text)"
        if (-not $c.Ok) { $ok = $false; Write-Host "       fix: $($c.Fix)" }
    }
    $ok
}
# Probes one machine and prints each check with its fix; returns $true when all pass. $Setup (the project's, for the memory note of a machine whose file has no MemGb): the reserve note
# against the memory the agent reported follows the checks as a warning.
function Show-MachineProbe($cfg, [string]$Name, [string]$Toolchain = '', [string]$ControllerId = '', $Setup = $null) {
    $res = Get-MachineProbeResult $cfg $Name $Toolchain $ControllerId
    $ok = Write-MachineProbeResult $cfg $Name $res
    if ($Setup -and $res.Ran) {
        foreach ($note in @(Get-MachineAgentMemoryNotes $Setup $cfg.Machines[$Name] $res.Kv)) { Write-Host "  warning: $note" }
        $iu = Get-MachineProbeIdleUse $Setup $cfg.Machines[$Name] $res.Kv
        if ($iu) { Write-Host "  $(if ($iu.Over) { 'warning' } else { 'memory' }): $(Format-IdleUse $iu)" }
    }
    $ok
}

# ---- a machine file from the template ----
function ConvertTo-PsdValue($v, [int]$Indent = 0) {
    if ($v -is [bool]) { return $(if ($v) { '$true' } else { '$false' }) }
    if ($v -is [string]) { return (ConvertTo-PsdString $v) }
    if (Test-MqNumber $v) { return ([string]::Format($script:Invariant, '{0}', $v)) }
    if ($v -is [System.Collections.IDictionary]) {
        if ($v.Count -eq 0) { return '@{}' }
        $pad = ' ' * ($Indent + 4)
        $lines = foreach ($k in ($v.Keys | Sort-Object)) { "$pad$(if ("$k" -cmatch '^[A-Za-z_]\w*$') { $k } else { ConvertTo-PsdString "$k" }) = $(ConvertTo-PsdValue $v[$k] ($Indent + 4))" }
        return "@{`n$($lines -join "`n")`n$(' ' * $Indent)}"
    }
    if ($v -is [System.Collections.IEnumerable]) {
        $items = @($v | ForEach-Object { ConvertTo-PsdValue $_ ($Indent + 4) })
        if (-not $items.Count) { return '@()' }
        if ($items | Where-Object { $_ -match "`n" }) { return "@(`n$((($items | ForEach-Object { (' ' * ($Indent + 4)) + $_ }) -join "`n"))`n$(' ' * $Indent))" }
        return "@($($items -join ', '))"
    }
    ConvertTo-PsdString "$v"
}

# The commented file `mq machine add` writes. $Set holds the keys given (Alias, Os, Root, MaxJobs, Enabled, DisabledReason ...); every other key is shown commented out
# with its default, so the file says what can be set. The newline is "`n" (the file is written as it is).
function New-MachineFileText([string]$Name, [hashtable]$Set) {
    $o = [System.Text.StringBuilder]::new()
    $nl = "`n"
    [void]$o.Append("# Machine '$Name' of machine-queue (docs/machines.md, docs/config.md). The file name is the machine name.$nl")
    [void]$o.Append("# mq machine disable|enable rewrite the three state lines at the bottom and nothing else: comments here stay.$nl@{$nl")
    $line = { param($k, $v, $c) [void]$o.Append("    $($k.PadRight(14)) = $(ConvertTo-PsdValue $v 4)$(if ($c) { "    # $c" })$nl") }
    & $line 'Transport' 'ssh' 'ssh | local | fake'
    & $line 'Alias' $Set.Alias 'a Host of ~/.ssh/config: address, user and key live there'
    [void]$o.Append("    # SshPath       = 'C:\Program Files\Git\usr\bin\ssh.exe'    # the ssh program (MQ_SSH wins); unset: ssh from PATH$nl")
    & $line 'Os' $Set.Os 'windows | macos'
    & $line 'Root' $Set.Root 'build root on the machine: repo.git, wt\, run\, scratch\'
    [void]$o.Append("$nl    # Capacity. MemGb and Threads win over what the probe reports; without both the machine runs one job at a time.$nl")
    if ($Set.ContainsKey('MaxJobs')) { & $line 'MaxJobs' $Set.MaxJobs 'most jobs at once, 1 to 64' } else { [void]$o.Append("    # MaxJobs       = 2$nl") }
    [void]$o.Append("    # MemGb = 16; Threads = 8; KeepFreeGb = 2$nl")
    [void]$o.Append("    # BudgetGb = 100; MinFreeGb = 20            # disk budget of the build root; free disk below which the machine takes no job$nl")
    [void]$o.Append("$nl    # Classes    = @()                          # allow-list of class names; empty = every class the project's ranking gives this machine$nl")
    [void]$o.Append("    # Env        = @{}                          # variables the runner sets for every command$nl")
    [void]$o.Append("    # PathAppend = @()                          # folders added to PATH$nl")
    [void]$o.Append("    # Heavy      = @{}                          # Match, Ignore, MemGb, Threads, StateGlob$nl")
    [void]$o.Append("    # Maintenance = @(@{ Day = 'Mon'; Time = '05:00'; Minutes = 90; Reason = 'weekly restart' })   # controller's local time$nl")
    [void]$o.Append("    # Project    = @{}                          # keys only one project reads$nl")
    [void]$o.Append("$nl    # State: written by mq machine disable|enable, or by hand. DisabledUntil is ISO 8601 with an offset, '' = until enabled.$nl")
    [void]$o.Append("    Enabled        = $(if ($Set.ContainsKey('Enabled') -and -not $Set.Enabled) { '$false' } else { '$true' })$nl")
    [void]$o.Append("    DisabledUntil  = ''$nl")
    [void]$o.Append("    DisabledReason = $(ConvertTo-PsdString "$($Set.DisabledReason)")$nl}$nl")
    $o.ToString()
}

# ---- argument parsing ----
# @{ Names; Opt (name without -- -> value or $true); Error }. $WithValue: options that take the next argument; $Flags: options that stand alone.
function Read-MachineOptions([string[]]$ArgList, [string[]]$WithValue = @(), [string[]]$Flags = @()) {
    $r = @{ Names = @(); Opt = @{}; Error = '' }
    for ($i = 0; $i -lt $ArgList.Count; $i++) {
        $a = $ArgList[$i]
        if ($a -like '--*') {
            $k = $a.Substring(2)
            if ($WithValue -contains $k) {
                if ($i + 1 -ge $ArgList.Count -or "$($ArgList[$i + 1])" -like '--*') { $r.Error = "$a needs a value"; return $r }
                $i++; $r.Opt[$k] = $ArgList[$i]
            } elseif ($Flags -contains $k) { $r.Opt[$k] = $true }
            else { $r.Error = "unknown option $a"; return $r }
        } elseif ($a.StartsWith('-')) { $r.Error = "unknown option $a"; return $r }
        else { $r.Names += $a }
    }
    $r
}

# ---- the machines folder a write goes to ----
# The root folder of the machines when it can be written, else throws the sentence a person needs (a legacy file is read only).
function Get-MachinesWriteRoot($cfg) {
    if ($cfg.Source -eq 'legacy') { throw "$($cfg.Path) is a legacy single file (read only): run: mq machine import $($cfg.Path)" }
    $cfg.Path
}
# Adds to each machine's warnings what its reserve leaves of the memory (Get-MemoryReserveNote), judged against the PROJECT's ranking (Jobs.Default.MemGb, Free.KeepFreeGb): the machine file
# alone cannot say it (Test-MachineConfig). Only the memory the file states counts (no probe is read here); a project whose ranking cannot be read adds nothing.
# A ranking that cannot be read adds one warning to the machines' own (the notes are skipped, and the person is told why).
function Add-MachineMemoryNotes($setup) {
    try { $rk = Import-Ranking "$($setup.Project.Ranking)" $setup.Project }
    catch { $setup.Machines.Warnings = @($setup.Machines.Warnings) + "ranking not read ($(Format-MqOneLine $_.Exception.Message)): the memory notes are skipped"; return }
    foreach ($n in @($setup.Machines.Machines.Keys)) {
        $m = $setup.Machines.Machines[$n]
        if (Test-NoResourceModel $m) { continue }
        $mem = Get-MachineMemGb $null $m
        if ($null -eq $mem) { continue }
        $m.Warnings = @($m.Warnings) + @(Get-MachineMemoryNotes $mem $m $rk)
    }
}
# The memory notes (Get-MachineMemoryNotes) of a machine whose file states no MemGb, judged against the memory its agent reported (mem_total_gb of the probe answer $kv): `mq machine add` writes no MemGb,
# so the file alone says nothing of a worker that has too little memory for the project's classes. An empty list when the file has a MemGb (Add-MachineMemoryNotes), the agent gave none, or the ranking cannot be read.
function Get-MachineAgentMemoryNotes($setup, $m, $kv) {
    if ($null -eq $kv -or (Test-NoResourceModel $m) -or $null -ne (Get-MachineMemGb $null $m)) { return @() }
    $mem = Get-MachineMemGb ([pscustomobject]@{ MemTotalGb = $kv['mem_total_gb'] }) $m
    if ($null -eq $mem) { return @() }
    try { $rk = Import-Ranking "$($setup.Project.Ranking)" $setup.Project } catch { return @() }
    @(Get-MachineMemoryNotes $mem $m $rk)
}
# What the agent's probe shows the OS using (the memory less mem_free_gb) against Free.OsIdleGb.<os>, for a machine none of our runs are on (runners=0): Get-IdleUse's, $null when the project's ranking cannot
# be read or a figure is missing. Over it, a need that no longer fits the rest waits as full (Test-JobFits names the key).
function Get-MachineProbeIdleUse($setup, $m, $kv) {
    if ($null -eq $kv -or $null -eq $setup -or (Test-NoResourceModel $m)) { return $null }
    $rn = ConvertTo-BoundedNumber $kv['runners'] 0 1e5
    if ($null -eq $rn -or $rn -ne 0) { return $null }
    try { $rk = Import-Ranking "$($setup.Project.Ranking)" $setup.Project } catch { return $null }
    $mem = Get-MachineMemGb ([pscustomobject]@{ MemTotalGb = $kv['mem_total_gb'] }) $m
    Get-IdleUse $m $rk $mem $kv['mem_free_gb']
}
function Show-MachineWarnings($cfg) {
    foreach ($w in $cfg.Warnings) { Write-Warning $w }
    foreach ($n in $cfg.Machines.Keys) { foreach ($w in @($cfg.Machines[$n].Warnings)) { Write-Warning "${n}: $w" } }
}
# Rewrites the snapshot the monitor reads after a change; never fails the command.
function Update-MachinesSnapshot([string]$Dir, [datetime]$Now) { try { [void](Get-MqSetup -Dir $Dir -Now $Now) } catch { } }

# The default way to stop a run: `mq remote -Stop <run> -Machine <m> -Internal` from the folder the job was started in (the project's prefix is read there).
function Invoke-MqRemoteStop([string]$Machine, [string]$Run, [string]$Cwd) { Wait-MqRemoteStop (Start-MqRemoteStop $Machine $Run $Cwd) }
# The same in two steps, so several runs are stopped at once: Start-MqRemoteStop starts the process (its output read in the background), Wait-MqRemoteStop waits for it.
# $script:MqRemoteStopCapSec: all the stops of a disable together end by then (the process of a stop that is still running is ended by its pid).
$script:MqRemoteStopCapSec = 180
function Start-MqRemoteStop([string]$Machine, [string]$Run, [string]$Cwd) {
    if ($Run -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$' -or $Machine -cnotmatch $script:MqNamePattern) { return @{ Process = $null; Fail = "not a run id or machine name: '$Run' on '$Machine'" } }
    $repo = Split-Path -Parent $PSScriptRoot
    $wd = if ($Cwd -and (Test-Path -LiteralPath $Cwd -PathType Container)) { $Cwd } else { $repo }
    $exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $mq = Join-Path (Join-Path $repo 'bin') 'mq.ps1'
    $psi = New-Object Diagnostics.ProcessStartInfo $exe, "-NoProfile -ExecutionPolicy Bypass -File `"$mq`" remote -Stop $Run -Machine $Machine -Internal"
    $psi.WorkingDirectory = $wd; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.RedirectStandardInput = $true
    try {
        $p = New-Object Diagnostics.Process; $p.StartInfo = $psi
        if (Get-Command Start-ProcessPlainStdin -ErrorAction SilentlyContinue) { Start-ProcessPlainStdin $p } else { [void]$p.Start() }      # (lib/remote-lib.ps1 is not loaded in every process that loads this file)
        $p.StandardInput.Close()
        New-MqStopHandle $p
    } catch { @{ Process = $null; Fail = $_.Exception.Message } }
}
# The handle of a started stop: the process, its output read in the background, and a Stopwatch (the cap is counted on it, not on the wall clock).
function New-MqStopHandle([Diagnostics.Process]$p) {
    @{ Process = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync(); Started = [Diagnostics.Stopwatch]::StartNew(); Fail = '' }
}
# Ends $p and every process it started (the stop is an `mq` that calls ssh; a Kill of the parent alone would leave those running).
function Stop-MqProcessTree([Diagnostics.Process]$p) {
    if ($env:OS -eq 'Windows_NT') {
        try {
            $psi = New-Object Diagnostics.ProcessStartInfo 'taskkill.exe', "/PID $($p.Id) /T /F"
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
            $tk = [Diagnostics.Process]::Start($psi)
            [void]$tk.StandardOutput.ReadToEndAsync(); [void]$tk.StandardError.ReadToEndAsync()
            if (-not $tk.WaitForExit(20000)) { try { $tk.Kill() } catch { } }
            $tk.Dispose()
        } catch { }
    } else { try { $p.Kill($true) } catch { } }
    try { if (-not $p.HasExited) { $p.Kill() } } catch { }
}
# The text of a background read, or '' when it has not ended within $Ms (a grandchild that kept the pipe open must not hold the command).
function Get-BoundedText($task, [int]$Ms = 2000) { try { if ($task.Wait($Ms)) { "$($task.Result)" } else { '' } } catch { '' } }
function Wait-MqRemoteStop($h) {
    if (-not $h.Process) { return @{ Ok = $false; Text = "$($h.Fail)" } }
    $left = [int][Math]::Max(1000, ($script:MqRemoteStopCapSec * 1000) - $h.Started.ElapsedMilliseconds)
    try {
        if (-not $h.Process.WaitForExit($left)) {
            Stop-MqProcessTree $h.Process
            [void]$h.Process.WaitForExit(5000)
            return @{ Ok = $false; Text = "the stop did not end in $($script:MqRemoteStopCapSec) s (it and what it started were ended)" }
        }
        @{ Ok = ($h.Process.ExitCode -eq 0); Text = ((("$(Get-BoundedText $h.Out) $(Get-BoundedText $h.Err)") -replace '\s+', ' ').Trim()) }
    } finally { $h.Process.Dispose() }
}
# Test hook: replaces the stop of a run (machine run cwd -> @{ Ok; Text }).
$script:MachineStopHook = $null
# The probe `Wait-MachineDrained` asks for the runs nobody holds a lease for ($null when the machine has no agent here).
function Get-MachineDrainProbe($cfg, [string]$Toolchain = '') {
    if ($script:MachineAgentHook -or (Get-Command Invoke-AgentRetry -ErrorAction SilentlyContinue)) {
        return { param($name) $r = Invoke-MachineAgent $cfg $name $Toolchain; if ($r -and $r.Code -eq 0) { $kv = Read-ProbeOutputText "$($r.Out)"; @{ Ok = $true; Runners = $kv['runners'] } } else { @{ Ok = $false } } }.GetNewClosure()
    }
    $null
}

# ---- disable, remove: stop (--now) and drain ----
# Prints what a drain is waiting for and, with $StopNow, stops the live runs of $Name. Returns nothing.
function Invoke-MachineStopNow([string]$JobsDir, [string]$Name, [string]$Reason) {
    if (-not (Get-Command Request-MachineStopNow -ErrorAction SilentlyContinue)) { Write-Host "mq machine: --now needs lib/job-queue.ps1 (not loaded)"; return }
    $stop = $script:MachineStopHook
    if (-not $stop) {
        # Request-MachineStopNow calls this once per lease, after it wrote the marker. The first call starts the stops of every lease that names a run (they run at the same time),
        # each call waits for its own.
        $started = @{}
        $stop = {
            param($m, $run, $cwd)
            if (-not $started.Count) {
                foreach ($l in @(Get-HeldLeases $JobsDir $m)) {
                    $lr = if ($l.PSObject.Properties['run']) { "$($l.run)" } else { '' }
                    if ($lr -and -not $started.ContainsKey($lr)) { $started[$lr] = Start-MqRemoteStop $m $lr $(if ($l.PSObject.Properties['cwd']) { "$($l.cwd)" } else { '' }) }
                }
            }
            if (-not $started.ContainsKey($run)) { $started[$run] = Start-MqRemoteStop $m $run $cwd }
            Wait-MqRemoteStop $started[$run]
        }.GetNewClosure()
    }
    $res = @(Request-MachineStopNow $JobsDir $Name "$Reason" $stop)
    if (-not $res.Count) { Write-Host "no job runs on $Name now" }
    foreach ($r in $res) {
        $what = if ($r.Run) { "run $($r.Run)" } else { 'a job with no run id yet (it ends with the marker)' }
        Write-Host "stopping $what of $($r.Worktree): $(if ($r.Ok) { 'asked' } else { "FAILED: $($r.Text)" })"
    }
}

# How long a machine must look drained before it is called drained: a queue process may still hold a machine list up to 5 s old (Wait-MachineDrained). A test hook.
$script:DrainSettleSec = 5
function Write-MachineDrainResult($d, [string]$Name) {
    if ($d.Drained) { Write-Host "$Name is drained (waited $([int]$d.Waited) s)"; return }
    Write-Host "$Name is NOT drained after $([int]$d.Waited) s: $(@($d.Leases).Count) lease(s)$(if ($d.Runners) { ", $($d.Runners) run(s) on the machine" })"
    foreach ($l in @($d.Leases)) { Write-Host "  holds a slot: $($l.worktree), class $($l.class), pid $($l.pid), since $($l.since)" }
}

# ---- the commands ----
function Invoke-MachineDisable($cfg, $o, [string]$Dir, [datetime]$Now, [bool]$ForRemove = $false) {
    $n = $o.Names[0]; $reason = if ($ForRemove) { 'removed' } else { "$($o.Opt['reason'])".Trim() }
    if (-not $reason) { Write-Host 'mq machine disable: --reason <text> is required (it is shown wherever the machine is listed)'; return 1 }
    $root = Get-MachinesWriteRoot $cfg
    $end = ''
    if (-not $ForRemove) { try { $end = ConvertTo-DisableEnd "$($o.Opt['for'])" "$($o.Opt['until'])" $Now } catch { Write-Host "mq machine disable: $($_.Exception.Message)"; return 1 } }
    # (every option is read before the first change: a bad --timeout must not leave a disabled machine behind)
    $timeout = 7200
    if ($o.Opt.ContainsKey('timeout')) {
        if ("$($o.Opt['timeout'])" -cnotmatch '^\d{1,9}$') { Write-Host "mq machine $(if ($ForRemove) { 'remove' } else { 'disable' }): --timeout must be a whole number of seconds, 0 or more"; return 1 }
        $timeout = [int]$o.Opt['timeout']
    }
    $changed = Set-MachineState $root $n $false $end $reason
    Update-MachinesSnapshot $Dir $Now
    $until = if ($end) { "until $(Format-MachineTime ([DateTimeOffset]::Parse($end, $script:Invariant)) $Now)" } else { 'until it is enabled' }
    if (-not $ForRemove) { Write-Host "disabled ${n}: $reason ($until)$(if (-not $changed) { ' (it already was)' })" }
    $jobs = Get-JobsDir
    $held = @(if (Get-Command Get-HeldLeases -ErrorAction SilentlyContinue) { Get-HeldLeases $jobs $n })
    if ($held.Count) { Write-Host "$($held.Count) job(s) run on $n now: $(if ($o.Opt['now']) { 'stopping them' } else { 'they finish (a disable drains); --now stops them and gives them back to the queue' })" }
    if ($o.Opt['now']) { Invoke-MachineStopNow $jobs $n $reason }
    $drained = $true
    if ($o.Opt['wait'] -or $ForRemove) {
        $d = Wait-MachineDrained $jobs $n $timeout (Get-MachineDrainProbe $cfg) 5000 { param($ms) Start-Sleep -Milliseconds $ms } (New-MonotonicClock) { param($t) Write-Host $t } $script:DrainSettleSec
        Write-MachineDrainResult $d $n
        $drained = $d.Drained
    }
    if ($drained) { 0 } else { 124 }
}

function Invoke-MachineEnable($cfg, $o, [string]$Dir, [datetime]$Now) {
    $n = $o.Names[0]
    $root = Get-MachinesWriteRoot $cfg
    $m = $cfg.Machines[$n]
    $was = if ($m.State -eq 'invalid') { 'invalid' } elseif (-not $m.Enabled -or $m.State -eq 'disabled') { 'disabled' } else { 'enabled' }
    $changed = Set-MachineState $root $n $true '' ''
    Update-MachinesSnapshot $Dir $Now
    Write-Host "enabled $n$(if (-not $changed -and $was -ne 'disabled') { ' (it already was)' })"
    if ($was -eq 'invalid') { Write-Host "note: $n's file is still invalid: $(@($m.Errors) -join '; ')" }
    0
}

function Invoke-MachineRemove($cfg, $o, [string]$Dir, [datetime]$Now) {
    $n = $o.Names[0]
    $root = Get-MachinesWriteRoot $cfg
    $m = $cfg.Machines[$n]
    $code = Invoke-MachineDisable $cfg $o $Dir $Now $true
    if ($code -ne 0) { Write-Host "$n stays disabled (reason: removed); run mq machine remove $n again when it is drained"; return $code }
    $file = Join-Path (Join-Path $root 'machines') "$n.psd1"
    $gone = Join-Path (Join-Path $root 'machines') '.removed'
    [void](New-Item -ItemType Directory -Force $gone)
    $dest = Join-Path $gone "$n-$($Now.ToString('yyyyMMdd-HHmmss', $script:Invariant)).psd1"
    Move-Item -LiteralPath $file -Destination $dest
    Remove-Item -LiteralPath "$file.bak" -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path (Get-JobsDir) "probe-$n.json") -ErrorAction SilentlyContinue
    Update-MachinesSnapshot $Dir $Now
    Write-Host "removed ${n}: its file is now $dest"
    if ($m.Transport -eq 'ssh') {
        Write-Host "left alone on $($m.Alias): the build root $($m.Root) (repo.git, wt, run, scratch, ledger, state) and any scheduled tasks named *-run-* or *-cleanup*; delete them there by hand"
    }
    0
}

function Invoke-MachineAdd($cfg, $o, [string]$Dir, [datetime]$Now) {
    $n = $o.Names[0]
    $root = if ($cfg.Source -eq 'legacy') { Get-MachinesWriteRoot $cfg } else { $cfg.Path }
    $alias = "$($o.Opt['ssh'])"; $os = "$($o.Opt['os'])".ToLowerInvariant(); $mroot = "$($o.Opt['root'])"
    if (-not $alias -or -not $os -or -not $mroot) { Write-Host 'mq machine add <name> --ssh <alias> --os windows|macos --root <path> [--max-jobs n] [--disabled --reason <text>] [--no-probe]'; return 1 }
    $set = @{ Alias = $alias; Os = $os; Root = $mroot }
    if ($o.Opt['max-jobs']) { $mj = 0; if (-not [int]::TryParse("$($o.Opt['max-jobs'])", [ref]$mj)) { Write-Host 'mq machine add: --max-jobs must be a whole number'; return 1 }; $set.MaxJobs = $mj }
    if ($o.Opt['disabled']) {
        $why = "$($o.Opt['reason'])".Trim()
        if (-not $why) { Write-Host 'mq machine add: --disabled needs --reason <text>'; return 1 }
        $set.Enabled = $false; $set.DisabledReason = $why
    }
    $dn = (Get-MqSetup -Dir $Dir -Now $Now -NoSnapshot).Project.Dispatcher.Name
    $raw = @{ Transport = 'ssh'; Alias = $alias; Os = $os; Root = $mroot; Enabled = [bool](-not $set.ContainsKey('Enabled')) }
    if ($set.ContainsKey('MaxJobs')) { $raw.MaxJobs = $set.MaxJobs }
    if ($set.ContainsKey('DisabledReason')) { $raw.DisabledReason = $set.DisabledReason }
    $chk = Test-MachineConfig $n $raw $dn
    if (-not $chk.Ok) { foreach ($e in $chk.Errors) { Write-Host "mq machine add: $e" }; return 1 }
    $file = Join-Path (Join-Path $root 'machines') "$n.psd1"
    if (Test-Path -LiteralPath $file) { Write-Host "mq machine add: machine '$n' exists already ($file)"; return 1 }
    foreach ($other in $cfg.Machines.Values) { if ($other.Transport -eq 'ssh' -and $other.Alias -and $other.Alias -ieq $alias) { Write-Host "mq machine add: alias '$alias' is already used by machine '$($other.Name)'"; return 1 } }
    $text = New-MachineFileText $n $set
    [void](New-Item -ItemType Directory -Force (Split-Path -Parent $file))
    $tmp = "$file.$PID.tmp"
    try {
        Write-MachineFile $tmp $text
        [IO.File]::Move($tmp, $file)     # (throws when a file of that name appeared since the check above)
    } catch {
        Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $file) { Write-Host "mq machine add: machine '$n' exists already ($file)"; return 1 }
        throw
    }
    Update-MachinesSnapshot $Dir $Now
    Write-Host "added ${n}: $file"
    foreach ($w in $chk.Warnings) { Write-Warning "${n}: $w" }
    if ($o.Opt['no-probe']) { return 0 }
    $cfg2 = (Get-MqSetup -Dir $Dir -Now $Now -NoSnapshot)
    $tc = "$($cfg2.Project.Toolchain)"
    $ctl = if ($tc -and (Get-Command Get-ControllerToolchainId -ErrorAction SilentlyContinue)) { Get-ControllerToolchainId $tc } else { '' }
    Write-Host "probing ${n}:"
    if (Show-MachineProbe $cfg2.Machines $n $tc $ctl) { return 0 }
    Write-Host "$n is written but not ready: fix the checks above, then run mq machine probe $n"
    3
}

# Test hook: a scriptblock (stage name) called before each tmp file of an import is written ('write') and before each is renamed to its final name ('rename'); a throw is a failed write.
$script:MachineImportHook = $null
# mq machine import <legacy file>: splits it into machines\*.psd1 and config.psd1 under the machines path. Never touches the legacy file; refuses when a target exists.
function Invoke-MachineImport($o, [string]$Dir, [datetime]$Now) {
    $src = $o.Names[0]
    if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { Write-Host "mq machine import: $src is not a file"; return 1 }
    $dest = Get-MachinesPath
    if (Test-Path -LiteralPath $dest -PathType Leaf) { Write-Host "mq machine import: the machines path $dest is a file; set MQ_MACHINES to a folder (or remove the variable) first"; return 1 }
    # the legacy file is decoded as the rewrite decodes a machine file (a BOM, else UTF-8, else the ANSI code page) and read back from a BOM copy in the target folder: Windows
    # PowerShell 5.1 would read a file without a BOM as the ANSI code page and keep a mangled Root or reason
    $srcText = Read-MachineFileText $src
    $legacyTmp = Join-Path $dest 'legacy.psd1.import.tmp'
    $destNew = -not (Test-Path -LiteralPath $dest)
    try {
        [void](New-Item -ItemType Directory -Force $dest)
        # the *.import.tmp files an import that was killed left behind (an hour old at least: another import may be running)
        foreach ($sweepDir in $dest, (Join-Path $dest 'machines')) {
            if (Test-Path -LiteralPath $sweepDir -PathType Container) {
                foreach ($old in @(Get-ChildItem -LiteralPath $sweepDir -Filter '*.import.tmp' -File -Force -ErrorAction SilentlyContinue)) { if ($old.LastWriteTimeUtc -lt [datetime]::UtcNow.AddHours(-1)) { Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue } }
            }
        }
        Write-MachineFile $legacyTmp $srcText
        try { $raw = Import-MqDataFile $legacyTmp } catch { throw $_.Exception.Message.Replace('legacy.psd1.import.tmp', (Split-Path -Leaf $src)) }
    } finally {
        Remove-Item -LiteralPath $legacyTmp -Force -ErrorAction SilentlyContinue
        if ($destNew -and (Test-Path -LiteralPath $dest) -and -not @(Get-ChildItem -LiteralPath $dest -Force).Count) { Remove-Item -LiteralPath $dest -ErrorAction SilentlyContinue }
    }
    if ($raw.Machines -isnot [hashtable] -or -not $raw.Machines.Count) { Write-Host "mq machine import: $src has no Machines table (@{ Default = '...'; Machines = @{ name = @{ ... } } })"; return 1 }
    $pc = Get-ProjectConfig -Dir $Dir -User (Get-UserConfig $dest).Values
    $project = "$($pc.Name)"; $dn = "$($pc.Dispatcher.Name)"
    $mdir = Join-Path $dest 'machines'
    # nothing is written unless every machine is fine and no file is in the way; the files are made as <name>.psd1.import.tmp in the target folder (the text is read back from there)
    # and renamed all at the end, so a failure leaves no machine file (the tmp files, and the folder when this import made it, are removed)
    $texts = [ordered]@{}; $notes = @(); $tmps = [ordered]@{}; $moved = @(); $cfgTmp = ''
    $mdirNew = -not (Test-Path -LiteralPath $mdir)
    $undo = {
        foreach ($f in @($moved) + @($tmps.Values) + @($cfgTmp)) { if ($f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } }
        if ($mdirNew -and (Test-Path -LiteralPath $mdir) -and -not @(Get-ChildItem -LiteralPath $mdir -Force).Count) { Remove-Item -LiteralPath $mdir -ErrorAction SilentlyContinue }
    }
    # one ssh alias, one machine: the aliases the target folder uses already, and those of this import
    $used = @{}
    try { foreach ($em in (Get-MachinesConfig -Path $dest -Now $Now -DispatcherName $dn).Machines.Values) { if ($em.Transport -eq 'ssh' -and $em.Alias) { $used[$em.Alias.ToLowerInvariant()] = $em.Name } } } catch { }
    foreach ($name in ($raw.Machines.Keys | Sort-Object)) {
        $legacy = $raw.Machines[$name]
        if ($legacy -isnot [hashtable]) { Write-Host "mq machine import: machine '$name' is not a hashtable"; return 1 }
        $m = @{}; $proj = @{}
        foreach ($k in $legacy.Keys) {
            switch -CaseSensitive ($k) {
                'Slots' { if (-not $legacy.ContainsKey('MaxJobs')) { $m['MaxJobs'] = $legacy[$k]; $notes += "${name}: Slots = $($legacy[$k]) became MaxJobs" } else { $notes += "${name}: Slots dropped (MaxJobs is set)" }; continue }
                'Classes' { $notes += "${name}: the legacy Classes list ($(@($legacy[$k]) -join ', ')) dropped: it named atoms the queue never read"; continue }
                { $_ -in $script:MachineKeys } { $m[$k] = $legacy[$k]; continue }
                default { $proj[$k] = $legacy[$k]; $notes += "${name}: $k moved to Project.$project" }
            }
        }
        # a legacy Project table stays: the moved keys join Project.<project> (a copy, the parsed table is not changed); a key both have keeps the Project value, and the note says so
        if ($proj.Count -and (-not $m.ContainsKey('Project') -or ($m['Project'] -is [hashtable] -and ($m['Project'][$project] -is [hashtable] -or -not $m['Project'].ContainsKey($project))))) {      # (anything else is no table: Test-MachineConfig below refuses it)
            $pt = @{}; if ($m['Project'] -is [hashtable]) { foreach ($pk in $m['Project'].Keys) { $pt[$pk] = $m['Project'][$pk] } }
            $pp = @{}; if ($pt[$project] -is [hashtable]) { foreach ($pk in $pt[$project].Keys) { $pp[$pk] = $pt[$project][$pk] } }
            foreach ($pk in ($proj.Keys | Sort-Object)) {
                if ($pp.ContainsKey($pk)) { $notes += "${name}: $pk is also in Project.${project}: the Project value is kept, the top-level one dropped" } else { $pp[$pk] = $proj[$pk] }
            }
            $pt[$project] = $pp; $m['Project'] = $pt
        }
        $chk = Test-MachineConfig $name $m $dn
        if (-not $chk.Ok) { foreach ($e in $chk.Errors) { Write-Host "mq machine import: ${name}: $e" }; return 1 }
        foreach ($w in $chk.Warnings) { $notes += "${name}: warning: $w" }
        $file = Join-Path $mdir "$name.psd1"
        if (Test-Path -LiteralPath $file) { Write-Host "mq machine import: $file exists already; nothing was written"; return 1 }
        $isSsh = (-not $m.ContainsKey('Transport')) -or "$($m['Transport'])".ToLowerInvariant() -eq 'ssh'
        if ($isSsh -and $m['Alias']) {
            $al = "$($m['Alias'])".ToLowerInvariant()
            if ($used.ContainsKey($al)) { Write-Host "mq machine import: ${name}: alias '$($m['Alias'])' is already used by machine '$($used[$al])'; nothing was written"; return 1 }
            $used[$al] = $name
        }
        $texts[$name] = New-ImportedMachineText $name $m
    }
    # every text must read back as the machine it came from, or nothing is written
    foreach ($name in $texts.Keys) {
        try {
            [void](New-Item -ItemType Directory -Force $mdir)
            $tmp = Join-Path $mdir "$name.psd1.import.tmp"
            if ($script:MachineImportHook) { & $script:MachineImportHook 'write' $name }
            $tmps[$name] = $tmp
            Write-MachineFile $tmp $texts[$name]
            $back = Import-MqDataFile $tmp
            if (-not (Test-MachineConfig $name $back $dn).Ok) { throw 'it fails validation' }
        } catch { & $undo; Write-Host "mq machine import: ${name}: the file it would write does not read back ($($_.Exception.Message)); nothing was written"; return 1 }
    }
    $cfgFile = Join-Path $dest 'config.psd1'
    $defaultText = $null
    if ($raw.Default -is [string] -and $raw.Default) {
        if (Test-Path -LiteralPath $cfgFile) { $notes += "config.psd1 exists: Default '$($raw.Default)' not written (set it by hand)" }
        else { $defaultText = "# User-wide settings of machine-queue (docs/config.md).`n@{`n    Default = $(ConvertTo-PsdString $raw.Default)`n}`n" }
    }
    try {
        if ($defaultText) { $cfgTmp = "$cfgFile.import.tmp"; Write-MachineFile $cfgTmp $defaultText }
        foreach ($name in $texts.Keys) {
            if ($script:MachineImportHook) { & $script:MachineImportHook 'rename' $name }
            $final = Join-Path $mdir "$name.psd1"
            [IO.File]::Move($tmps[$name], $final); $moved += $final; $tmps.Remove($name)
        }
        if ($defaultText) { [IO.File]::Move($cfgTmp, $cfgFile); $moved += $cfgFile; $cfgTmp = '' }
    } catch { & $undo; Write-Host "mq machine import: could not write the machine files ($($_.Exception.Message)); nothing was written"; return 1 }
    foreach ($f in $moved) { Write-Host "wrote $f" }
    foreach ($t in $notes) { Write-Host "  $t" }
    Write-Host "imported $($texts.Count) machine(s) from $src (kept as it was)"
    0
}
function New-ImportedMachineText([string]$Name, [hashtable]$M) {
    $o = [System.Text.StringBuilder]::new()
    [void]$o.Append("# Machine '$Name', imported from a legacy machines file (docs/machines.md). The file name is the machine name.`n@{`n")
    $order = @('Transport', 'Alias', 'SshPath', 'Os', 'Root', 'MaxJobs', 'MemGb', 'Threads', 'KeepFreeGb', 'BudgetGb', 'MinFreeGb', 'CargoBuildJobs', 'TestThreads', 'SyncLimit', 'Classes', 'Env', 'PathAppend', 'Heavy', 'Maintenance', 'Project')
    foreach ($k in $order) { if ($M.ContainsKey($k)) { [void]$o.Append("    $($k.PadRight(14)) = $(ConvertTo-PsdValue $M[$k] 4)`n") } }
    # every other key of the format the order list does not name (the three state keys have their own block below): none is dropped
    foreach ($k in @($M.Keys | Where-Object { $script:MachineKeys -contains $_ -and $order -notcontains $_ -and $script:StateKeys -notcontains $_ } | Sort-Object)) {
        [void]$o.Append("    $("$k".PadRight(14)) = $(ConvertTo-PsdValue $M[$k] 4)`n")
    }
    [void]$o.Append("`n    # State: written by mq machine disable|enable, or by hand.`n    Enabled        = $(if ($M.ContainsKey('Enabled') -and -not $M.Enabled) { '$false' } else { '$true' })`n    DisabledUntil  = $(if ($M.DisabledUntil -is [string]) { ConvertTo-PsdString $M.DisabledUntil } else { "''" })`n    DisabledReason = $(ConvertTo-PsdString "$($M.DisabledReason)")`n}`n")
    $o.ToString()
}

# ---- the entry ----
$script:MachineUsage = @'
usage: mq machine <command>
  list [--json]                the machines, their state, capacity and last probe
  probe [<name>...] [--json] [--config-only]
                               check the config of each machine, then call it (works on disabled machines)
  add <name> --ssh <alias> --os windows|macos --root <path> [--max-jobs n] [--disabled --reason <text>] [--no-probe]
  disable <name> --reason <text> [--for 2h | --until <time>] [--now] [--wait [--timeout <s>]]
  enable <name>
  remove <name> [--now] [--timeout <s>]
  import <legacy file>         split a legacy single machines file into the machines folder
'@

# mq machine <args>. Returns the exit code: 0 done, 1 bad use or a config that failed validation, 3 a machine added but not ready, 124 a drain that did not end in time.
function Invoke-MachineMain([string[]]$ArgList = @(), [string]$Dir = '.', [datetime]$Now = (Get-Date)) {
    $cmd = if ($ArgList.Count) { $ArgList[0] } else { '' }
    $rest = if ($ArgList.Count -gt 1) { @($ArgList[1..($ArgList.Count - 1)]) } else { @() }
    $spec = switch ($cmd) {
        'list' { @{ V = @(); F = @('json') } }
        'probe' { @{ V = @(); F = @('json', 'config-only') } }
        'add' { @{ V = @('ssh', 'os', 'root', 'max-jobs', 'reason'); F = @('disabled', 'no-probe') } }
        'disable' { @{ V = @('reason', 'for', 'until', 'timeout'); F = @('now', 'wait') } }
        'enable' { @{ V = @(); F = @() } }
        'remove' { @{ V = @('timeout'); F = @('now') } }
        'import' { @{ V = @(); F = @() } }
        default { $null }
    }
    if (-not $spec) {
        Write-Host $script:MachineUsage
        return $(if ($cmd -in '', 'help', '--help', '-h') { 0 } else { 1 })
    }
    $o = Read-MachineOptions $rest $spec.V $spec.F
    if ($o.Error) { Write-Host "mq machine ${cmd}: $($o.Error)"; return 1 }
    $json = [bool]$o.Opt['json']
    $one = $cmd -in 'add', 'disable', 'enable', 'remove', 'import'
    if ($one -and $o.Names.Count -ne 1) { Write-Host "mq machine ${cmd}: $(if ($cmd -eq 'import') { 'name the legacy file' } else { 'name one machine' }) (mq machine help)"; return 1 }
    try {
        if ($cmd -eq 'import') { return (Invoke-MachineImport $o $Dir $Now) }
        if ($cmd -eq 'add') {
            # a machines folder that does not exist yet is made by the first add
            $mp = Get-MachinesPath
            if (-not (Test-Path -LiteralPath $mp)) { [void](New-Item -ItemType Directory -Force $mp) }
        }
        # a project config that cannot be read must not lock the machines out (`disable --now` is how a person stops a worker): these commands use the defaults and warn once
        $setup = Get-MqSetup -Dir $Dir -Now $Now -ProjectDefaults:($cmd -in 'list', 'probe', 'disable', 'enable', 'remove')
        $cfg = $setup.Machines
        if ($cmd -eq 'add') { return (Invoke-MachineAdd $cfg $o $Dir $Now) }
        if ($setup.ProjectError -and $cmd -notin 'list', 'probe') { Write-Warning $setup.ProjectError }      # (list shows it with the machines' warnings, probe with its own)
        $nWarn = @($cfg.Warnings).Count
        if ($cmd -in 'list', 'probe') { Add-MachineMemoryNotes $setup }
        if ($one) {
            $n = $o.Names[0]
            if (-not $cfg.Machines.Contains($n)) { Write-Host "mq machine ${cmd}: no machine '$n' (have: $(@($cfg.Machines.Keys) -join ', '))"; return 1 }
            switch ($cmd) {
                'disable' { return (Invoke-MachineDisable $cfg $o $Dir $Now) }
                'enable' { return (Invoke-MachineEnable $cfg $o $Dir $Now) }
                'remove' { return (Invoke-MachineRemove $cfg $o $Dir $Now) }
            }
        }
        switch ($cmd) {
            'list' {
                if ($o.Names.Count) { Write-Host 'mq machine list takes no names'; return 1 }
                # Warnings go into the JSON (a warning line would break it); in text they follow the table.
                if ($json) { Write-Host (ConvertTo-MachineListJson $cfg (Get-JobsDir) $Now); return 0 }
                foreach ($l in (Format-MachineList $cfg (Get-JobsDir) $Now)) { Write-Host $l }
                Show-MachineWarnings $cfg
                return 0
            }
            'probe' {
                foreach ($n in $o.Names) { if (-not $cfg.Machines.Contains($n)) { Write-Host "mq machine probe: no machine '$n' (have: $(@($cfg.Machines.Keys) -join ', '))"; return 1 } }
                $pick = if ($o.Names.Count) { $o.Names } else { @($cfg.Machines.Keys) }
                $tc = "$($setup.Project.Toolchain)"
                $ctl = if ($tc -and -not $o.Opt['config-only'] -and (Get-Command Get-ControllerToolchainId -ErrorAction SilentlyContinue)) { Get-ControllerToolchainId $tc } else { '' }
                $bad = 0; $out = @()
                # the warnings of the whole run, not of one machine: a project config that is not read, and what Add-MachineMemoryNotes added (a ranking that is not read);
                # in text they come first, in the JSON each machine's `warnings` ends with them
                $topWarns = @(@($setup.ProjectError | Where-Object { $_ }) + @(@($cfg.Warnings) | Select-Object -Skip $nWarn))
                if (-not $json) { foreach ($w in $topWarns) { Write-Host "warning: $w" } }
                foreach ($n in $pick) {
                    $m = $cfg.Machines[$n]
                    $ok = (@($m.Errors).Count -eq 0)
                    $agentOk = $null; $checks = @()
                    if (-not $ok) { $bad++ }
                    if (-not $json) {
                        Write-Host "${n}: config $(if ($ok) { 'ok' } else { 'INVALID' })"
                        foreach ($e in @($m.Errors)) { Write-Host "  error: $e" }
                        foreach ($w in @($m.Warnings)) { Write-Host "  warning: $w" }
                    }
                    $warns = @($m.Warnings)
                    if ($ok -and -not $o.Opt['config-only']) {
                        if ($json) {
                            $res = Get-MachineProbeResult $cfg $n $tc $ctl
                            if ($res.Ran) {
                                $checks = @($res.Checks | ForEach-Object { [ordered]@{ name = $_.Name; ok = $_.Ok; text = $_.Text; fix = $_.Fix } }); $agentOk = -not @($res.Checks | Where-Object { -not $_.Ok }).Count
                                $warns += @(Get-MachineAgentMemoryNotes $setup $m $res.Kv)
                                $iu = Get-MachineProbeIdleUse $setup $m $res.Kv; if ($iu -and $iu.Over) { $warns += (Format-IdleUse $iu) }
                            }
                        } else { $agentOk = Show-MachineProbe $cfg $n $tc $ctl $setup }
                        if ($agentOk -eq $false) { $bad++ }
                    }
                    if ($json) { $warns += $topWarns }
                    $out += [ordered]@{ name = $n; configOk = $ok; errors = @($m.Errors); warnings = @($warns); agent = $agentOk; checks = $checks }
                }
                if ($json) { Write-Host (ConvertTo-Json -InputObject $out -Depth 5) }
                return $(if ($bad) { 1 } else { 0 })
            }
        }
    } catch {
        # a machines path that does not exist: bin/mq.ps1 prints it as `mq: ...`
        if ($_.Exception.Message -match '^(machines path|legacy machines file)') { throw }
        Write-Host "mq machine ${cmd}: $($_.Exception.Message)"
        return 1
    }
}
