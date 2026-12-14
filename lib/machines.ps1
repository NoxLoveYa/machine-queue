# Machines as configuration (docs/config.md): load the machines folder or a legacy single file, validate each machine, work out its
# state (enabled, disabled, maintenance, invalid), write the snapshot the monitor reads, and the `mq machine list|probe` commands.
# Dot-source this file; it defines functions only. Works in Windows PowerShell 5.1 and PowerShell 7.

. (Join-Path $PSScriptRoot 'config.ps1')

$script:MachineKeys = @('Transport', 'Alias', 'Os', 'Root', 'MaxJobs', 'MemGb', 'Threads', 'KeepFreeGb', 'CargoBuildJobs', 'TestThreads', 'Classes', 'Env',
    'PathAppend', 'Heavy', 'BudgetGb', 'MinFreeGb', 'Maintenance', 'Enabled', 'DisabledUntil', 'DisabledReason', 'Project')
# Keys that say which machine this is: a project's MachineDefaults never set them.
$script:MachineIdentityKeys = @('Transport', 'Alias', 'Os', 'Root', 'Enabled', 'DisabledUntil', 'DisabledReason', 'Project')
$script:HeavyKeys = @('Match', 'Ignore', 'MemGb', 'Threads', 'StateGlob')
$script:MaintenanceKeys = @('Day', 'Time', 'Minutes', 'Reason')
$script:Days = @('Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat')
$script:IsoOffset = '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:\d{2})$'
$script:Invariant = [Globalization.CultureInfo]::InvariantCulture

function ConvertTo-IsoOffset([string]$s) {
    if ($s -cnotmatch $script:IsoOffset) { return $null }
    $d = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($s, $script:Invariant, [Globalization.DateTimeStyles]::None, [ref]$d)) { $d } else { $null }
}

# ---- validation ----
# Checks the raw hashtable of one machine file. @{ Ok; Errors; Warnings }. $KnownClasses (the class names of the project's ranking) adds a
# warning for a Classes entry the ranking lacks. Nothing is read from disk or the network.
function Test-MachineConfig([string]$Name, $Raw, [string]$DispatcherName = 'desktop', [string[]]$KnownClasses = @()) {
    $err = New-Object System.Collections.Generic.List[string]
    $warn = New-Object System.Collections.Generic.List[string]
    if ($Name -cnotmatch $script:MqNamePattern) { $err.Add("name '$Name' must be a lowercase word of 1-32 letters, digits or - (it starts with a letter)") }
    elseif ($Name -eq $DispatcherName) { $err.Add("name '$Name' is the dispatcher's name") }
    if ($Raw -isnot [hashtable]) { $err.Add('the machine entry must be a hashtable'); return @{ Ok = $false; Errors = @($err); Warnings = @($warn) } }
    foreach ($k in (Get-MqUnknownKeys $Raw $script:MachineKeys)) { $warn.Add("$k is not a known key (a typo? project keys go in Project)") }

    $transport = 'ssh'
    if ($Raw.ContainsKey('Transport')) {
        if ($Raw.Transport -isnot [string] -or @('ssh', 'local', 'fake') -notcontains $Raw.Transport) { $err.Add("Transport must be ssh, local or fake") }
        else { $transport = $Raw.Transport.ToLowerInvariant() }
    }
    if ($transport -eq 'local') { $warn.Add("Transport 'local' runs jobs on the controller itself, outside the dispatcher's wrapper (tests and one-box use only)") }

    if ($transport -eq 'ssh') {
        if (-not $Raw.ContainsKey('Alias') -or $Raw.Alias -isnot [string] -or -not $Raw.Alias) { $err.Add('Alias is required for ssh (a Host of ~/.ssh/config)') }
        elseif ($Raw.Alias -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._@-]*$') { $err.Add('Alias may hold letters, digits and . _ @ - only, and must not start with -') }
    } elseif ($Raw.ContainsKey('Alias')) { $warn.Add("Alias is ignored for Transport '$transport'") }

    $os = ''
    if (-not $Raw.ContainsKey('Os')) { $err.Add('Os is required (windows or macos)') }
    elseif ($Raw.Os -isnot [string] -or @('windows', 'macos') -notcontains $Raw.Os.ToLowerInvariant()) { $err.Add('Os must be windows or macos') }
    else { $os = $Raw.Os.ToLowerInvariant() }

    if ($Raw.ContainsKey('Root') -or $transport -ne 'fake') {
        if (-not $Raw.ContainsKey('Root') -or $Raw.Root -isnot [string] -or -not $Raw.Root.Trim()) { $err.Add('Root is required (the build root on the machine)') }
        elseif ($os -eq 'windows' -and $Raw.Root -cnotmatch '^[A-Za-z]:[\\/][^<>:"|?*\x00-\x1f]*$') { $err.Add('Root must be an absolute Windows path (C:\...)') }
        elseif ($os -eq 'macos' -and $Raw.Root -cnotmatch '^(~/|/)[^\x00-\x1f]*$') { $err.Add('Root must be an absolute path (/... or ~/...)') }
        elseif (@($Raw.Root -split '[\\/]') -contains '..') { $err.Add('Root must not contain ..') }
    }

    # Numbers: positive, as numbers (not strings). KeepFreeGb and MinFreeGb may be 0.
    foreach ($k in 'MemGb', 'BudgetGb') { if ($Raw.ContainsKey($k) -and (-not (Test-MqNumber $Raw[$k]) -or $Raw[$k] -le 0)) { $err.Add("$k must be a number above 0") } }
    foreach ($k in 'KeepFreeGb', 'MinFreeGb') { if ($Raw.ContainsKey($k) -and (-not (Test-MqNumber $Raw[$k]) -or $Raw[$k] -lt 0)) { $err.Add("$k must be a number, 0 or more") } }
    foreach ($k in 'Threads', 'CargoBuildJobs', 'TestThreads') { if ($Raw.ContainsKey($k) -and (-not (Test-MqInt $Raw[$k]) -or $Raw[$k] -lt 1)) { $err.Add("$k must be a whole number, 1 or more") } }
    if ($Raw.ContainsKey('MaxJobs') -and (-not (Test-MqInt $Raw.MaxJobs) -or $Raw.MaxJobs -lt 1 -or $Raw.MaxJobs -gt 64)) { $err.Add('MaxJobs must be a whole number from 1 to 64') }
    if ((Test-MqNumber $Raw.KeepFreeGb) -and (Test-MqNumber $Raw.MemGb) -and $Raw.MemGb -gt 0 -and $Raw.KeepFreeGb -ge $Raw.MemGb) { $err.Add('KeepFreeGb must be below MemGb') }

    if ($Raw.ContainsKey('Classes')) {
        if (-not (Test-MqStringList $Raw.Classes)) { $err.Add('Classes must be a list of class names') }
        else {
            foreach ($c in @($Raw.Classes)) {
                if ($c -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { $err.Add("Classes: '$c' is not a class name") }
                elseif ($KnownClasses.Count -and $KnownClasses -notcontains $c) { $warn.Add("Classes: the project's ranking has no class '$c'") }
            }
        }
    }
    if ($Raw.ContainsKey('Env')) {
        if ($Raw.Env -isnot [hashtable]) { $err.Add('Env must be a hashtable of variable = value') }
        else {
            foreach ($k in $Raw.Env.Keys) {
                if ("$k" -cnotmatch '^[A-Za-z_][A-Za-z0-9_]*$') { $err.Add("Env: '$k' is not a variable name") }
                elseif ($Raw.Env[$k] -isnot [string] -and -not (Test-MqNumber $Raw.Env[$k]) -and $Raw.Env[$k] -isnot [bool]) { $err.Add("Env.$k must be a string or a number") }
            }
        }
    }
    if ($Raw.ContainsKey('PathAppend') -and -not (Test-MqStringList $Raw.PathAppend)) { $err.Add('PathAppend must be a list of folders') }
    if ($Raw.ContainsKey('Heavy')) {
        $h = $Raw.Heavy
        if ($h -isnot [hashtable]) { $err.Add('Heavy must be a hashtable') }
        else {
            foreach ($k in (Get-MqUnknownKeys $h $script:HeavyKeys)) { $warn.Add("Heavy.$k is not a known key") }
            foreach ($k in 'Match', 'Ignore') { if ($h.ContainsKey($k) -and ($h[$k] -isnot [string] -or -not (Test-MqRegex $h[$k]))) { $err.Add("Heavy.$k must be a valid regular expression") } }
            if ($h.ContainsKey('MemGb') -and (-not (Test-MqNumber $h.MemGb) -or $h.MemGb -le 0)) { $err.Add('Heavy.MemGb must be a number above 0') }
            if ($h.ContainsKey('Threads') -and (-not (Test-MqInt $h.Threads) -or $h.Threads -lt 1)) { $err.Add('Heavy.Threads must be a whole number, 1 or more') }
            if ($h.ContainsKey('StateGlob') -and ($h.StateGlob -isnot [string] -or -not $h.StateGlob)) { $err.Add('Heavy.StateGlob must be a non-empty string') }
        }
    }
    if ($Raw.ContainsKey('Maintenance')) {
        $i = 0
        foreach ($w in @($Raw.Maintenance)) {
            $at = "Maintenance[$i]"; $i++
            if ($w -isnot [hashtable]) { $err.Add("$at must be a hashtable (Day, Time, Minutes, Reason)"); continue }
            foreach ($k in (Get-MqUnknownKeys $w $script:MaintenanceKeys)) { $warn.Add("$at.$k is not a known key") }
            if ($w.Day -isnot [string] -or $script:Days -cnotcontains $w.Day) { $err.Add("$at.Day must be one of Mon Tue Wed Thu Fri Sat Sun") }
            if ($w.Time -isnot [string] -or $w.Time -cnotmatch '^([01]\d|2[0-3]):[0-5]\d$') { $err.Add("$at.Time must be HH:mm (24 hours, the controller's local time)") }
            if (-not (Test-MqInt $w.Minutes) -or $w.Minutes -lt 1 -or $w.Minutes -gt 720) { $err.Add("$at.Minutes must be a whole number from 1 to 720") }
            if ($w.ContainsKey('Reason') -and $w.Reason -isnot [string]) { $err.Add("$at.Reason must be a string") }
        }
    }
    if ($Raw.ContainsKey('Project')) {
        if ($Raw.Project -isnot [hashtable]) { $err.Add('Project must be a hashtable of project name = @{ keys }') }
        else { foreach ($k in $Raw.Project.Keys) { if ($Raw.Project[$k] -isnot [hashtable]) { $err.Add("Project.$k must be a hashtable") } } }
    }

    $enabled = $true
    if ($Raw.ContainsKey('Enabled')) { if ($Raw.Enabled -isnot [bool]) { $err.Add('Enabled must be $true or $false') } else { $enabled = $Raw.Enabled } }
    if ($Raw.ContainsKey('DisabledReason') -and $Raw.DisabledReason -isnot [string]) { $err.Add('DisabledReason must be a string') }
    if (-not $enabled -and (-not $Raw.ContainsKey('DisabledReason') -or "$($Raw.DisabledReason)".Trim() -eq '')) { $err.Add('Enabled = $false needs a DisabledReason') }
    if ($Raw.ContainsKey('DisabledUntil')) {
        if ($Raw.DisabledUntil -isnot [string]) { $err.Add('DisabledUntil must be a string') }
        elseif ($Raw.DisabledUntil -and $null -eq (ConvertTo-IsoOffset $Raw.DisabledUntil)) { $err.Add("DisabledUntil must be ISO 8601 with an offset (2030-01-31T14:00:00+01:00 or ...Z), or ''") }
        elseif ($Raw.DisabledUntil -and $enabled) { $warn.Add('DisabledUntil is ignored while Enabled = $true') }
    }
    @{ Ok = ($err.Count -eq 0); Errors = @($err); Warnings = @($warn) }
}

# ---- the machine object ----
function Get-RawString($raw, [string]$key, [string]$default = '') { if ($raw -is [hashtable] -and $raw[$key] -is [string]) { $raw[$key] } else { $default } }
function Get-RawNumber($raw, [string]$key) { if ($raw -is [hashtable] -and (Test-MqNumber $raw[$key])) { $raw[$key] } else { $null } }
function Get-RawList($raw, [string]$key) {
    if ($raw -is [hashtable] -and $raw.ContainsKey($key) -and (Test-MqStringList $raw[$key])) { @($raw[$key]) } else { @() }
}
function Get-RawTable($raw, [string]$key) { if ($raw -is [hashtable] -and $raw[$key] -is [hashtable]) { $raw[$key] } else { @{} } }

# What the code uses of one machine. Fields of a bad value come back as unset, so a half-valid machine can still be listed.
# Unset numbers are $null (not '').
function New-MachineObject([string]$Name, $Raw, $Check, [bool]$Legacy) {
    $maint = @()
    if ($Raw -is [hashtable] -and $Raw.ContainsKey('Maintenance')) {
        foreach ($w in @($Raw.Maintenance)) {
            if ($w -is [hashtable] -and $script:Days -ccontains $w.Day -and $w.Time -is [string] -and $w.Time -cmatch '^([01]\d|2[0-3]):[0-5]\d$' -and (Test-MqInt $w.Minutes) -and $w.Minutes -ge 1 -and $w.Minutes -le 720) {
                $maint += [pscustomobject]@{ Day = $w.Day; Time = $w.Time; Minutes = [int]$w.Minutes; Reason = $(if ($w.Reason -is [string]) { $w.Reason } else { '' }) }
            }
        }
    }
    $os = (Get-RawString $Raw 'Os').ToLowerInvariant()
    if (@('windows', 'macos') -notcontains $os) { $os = '' }
    $transport = (Get-RawString $Raw 'Transport' 'ssh').ToLowerInvariant()
    $extra = @{}
    if ($Raw -is [hashtable]) { foreach ($k in $Raw.Keys) { if ($script:MachineKeys -notcontains $k) { $extra[$k] = $Raw[$k] } } }
    $enabled = if ($Raw -is [hashtable] -and $Raw.Enabled -is [bool]) { $Raw.Enabled } else { $true }
    [pscustomobject]@{
        Name = $Name; Transport = $transport; Alias = (Get-RawString $Raw 'Alias'); Os = $os
        Root = (Get-RawString $Raw 'Root').TrimEnd('\', '/')
        MaxJobs = (Get-RawNumber $Raw 'MaxJobs'); MemGb = (Get-RawNumber $Raw 'MemGb'); Threads = (Get-RawNumber $Raw 'Threads')
        KeepFreeGb = (Get-RawNumber $Raw 'KeepFreeGb'); MinFreeGb = (Get-RawNumber $Raw 'MinFreeGb'); BudgetGb = (Get-RawNumber $Raw 'BudgetGb')
        CargoBuildJobs = (Get-RawNumber $Raw 'CargoBuildJobs'); TestThreads = (Get-RawNumber $Raw 'TestThreads')
        Classes = @(Get-RawList $Raw 'Classes'); Env = (Get-RawTable $Raw 'Env'); PathAppend = @(Get-RawList $Raw 'PathAppend')
        Heavy = (Get-RawTable $Raw 'Heavy'); Maintenance = @($maint); Project = (Get-RawTable $Raw 'Project')
        Enabled = $enabled; DisabledUntil = (Get-RawString $Raw 'DisabledUntil'); DisabledReason = (Get-RawString $Raw 'DisabledReason')
        Legacy = $Legacy; Extra = $extra
        Errors = @($Check.Errors); Warnings = @($Check.Warnings)
        State = 'enabled'; Why = ''; Until = $null; Expired = $false
    }
}

# The value of a project-specific key: Project.<project>.<key>. A machine from a legacy file may still hold the key at the top level
# (it is looked up in Extra then). The core never reads inside Project itself.
function Get-MachineProjectKey($m, [string]$Project, [string]$Key, $Default = $null) {
    $p = $m.Project[$Project]
    if ($p -is [hashtable] -and $p.ContainsKey($Key)) { return $p[$Key] }
    if ($m.Legacy -and $m.Extra.ContainsKey($Key)) { return $m.Extra[$Key] }
    $Default
}

# ---- state ----
# The maintenance window of $m that holds $Now (the controller's wall-clock time), or $null. Windows span at most 12 hours, so the
# window that began today or yesterday is the only candidate.
function Get-MaintenanceNow($m, [datetime]$Now = (Get-Date)) {
    $local = if ($Now.Kind -eq [DateTimeKind]::Utc) { $Now.ToLocalTime() } else { $Now }
    foreach ($w in @($m.Maintenance)) {
        $dow = [array]::IndexOf($script:Days, $w.Day)
        $time = [datetime]::ParseExact($w.Time, 'HH:mm', $script:Invariant).TimeOfDay
        foreach ($back in 0, 1) {
            $day = $local.Date.AddDays(-$back)
            if ([int]$day.DayOfWeek -ne $dow) { continue }
            $start = $day + $time
            $end = $start.AddMinutes($w.Minutes)
            if ($local -ge $start -and $local -lt $end) { return [pscustomobject]@{ Window = $w; Start = $start; End = $end } }
        }
    }
    $null
}

# @{ State = enabled|disabled|maintenance|invalid; Why; Until (DateTimeOffset or $null); Expired }.
# Order: invalid, then disabled (a DisabledUntil in the past reads as enabled, Expired = $true), then maintenance.
function Get-MachineState($m, [datetime]$Now = (Get-Date)) {
    if (@($m.Errors).Count) { return @{ State = 'invalid'; Why = "invalid config: $(@($m.Errors) -join '; ')"; Until = $null; Expired = $false } }
    $expired = $false
    if (-not $m.Enabled) {
        $until = if ($m.DisabledUntil) { ConvertTo-IsoOffset $m.DisabledUntil } else { $null }
        if ($until -and $until -le [DateTimeOffset]$Now) { $expired = $true }
        else { return @{ State = 'disabled'; Why = $m.DisabledReason; Until = $until; Expired = $false } }
    }
    $mt = Get-MaintenanceNow $m $Now
    if ($mt) {
        $why = if ($mt.Window.Reason) { $mt.Window.Reason } else { 'maintenance' }
        return @{ State = 'maintenance'; Why = $why; Until = [DateTimeOffset]$mt.End; Expired = $expired }
    }
    @{ State = 'enabled'; Why = ''; Until = $null; Expired = $expired }
}

# ---- loading ----
# The machines of $Path (default: MQ_MACHINES, else ~/.machine-queue): a folder (machines\<name>.psd1, one file per machine; config.psd1) or
# a legacy single file @{ Default; Machines = @{ name = @{...} } } (read only). A machine file that fails validation does not stop the load:
# that machine reads as disabled, State 'invalid', DisabledReason 'invalid config: <why>'.
#   @{ Source = 'folder'|'legacy'; Path; Default; User (config.psd1 values); Machines (ordered by name); Warnings }
# $Defaults (the project's MachineDefaults) fills keys a machine file lacks, except the identity keys. $Now is the clock of the state.
function Get-MachinesConfig([string]$Path = '', [datetime]$Now = (Get-Date), [string]$DispatcherName = 'desktop', [hashtable]$Defaults = @{}, [string[]]$KnownClasses = @()) {
    $explicit = [bool]$Path -or [bool]$env:MQ_MACHINES
    if (-not $Path) { $Path = Get-MachinesPath }
    $warn = New-Object System.Collections.Generic.List[string]
    $cfg = @{ Source = 'folder'; Path = $Path; Default = ''; User = @{}; Machines = [ordered]@{}; Warnings = @() }
    $raws = [ordered]@{}   # name -> raw hashtable, or an error string when the file is unreadable
    $legacy = $false

    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        $legacy = $true; $cfg.Source = 'legacy'
        $file = Import-MqDataFile $Path
        if ($file.Machines -isnot [hashtable]) { throw "legacy machines file $(Split-Path -Leaf $Path) has no Machines table (@{ Default = '...'; Machines = @{ name = @{ ... } } })" }
        foreach ($k in (Get-MqUnknownKeys $file @('Default', 'Machines'))) { $warn.Add("legacy file: $k is not a known key") }
        if ($file.Default -is [string]) { $cfg.Default = $file.Default }
        foreach ($name in ($file.Machines.Keys | Sort-Object)) {
            $r = $file.Machines[$name]
            $raws["$name"] = if ($r -is [hashtable]) { $r.Clone() } else { 'the machine entry must be a hashtable' }
        }
    } elseif (Test-Path -LiteralPath $Path -PathType Container) {
        $user = Get-UserConfig $Path
        $cfg.User = $user.Values
        foreach ($w in $user.Warnings) { $warn.Add($w) }
        if ($user.Values.ContainsKey('Default')) { $cfg.Default = $user.Values.Default }
        $dir = Join-Path $Path 'machines'
        if (Test-Path -LiteralPath $dir -PathType Container) {
            foreach ($f in (Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Extension -eq '.psd1' } | Sort-Object Name)) {
                try { $raws[$f.BaseName] = Import-MqDataFile $f.FullName } catch { $raws[$f.BaseName] = $_.Exception.Message }
            }
        }
    } elseif ($explicit) {
        throw "machines path $Path not found (MQ_MACHINES or -Path names a missing file or folder)"
    } else {
        $warn.Add("no machines folder at $Path yet: add one with mq machine add")
    }

    foreach ($name in $raws.Keys) {
        $raw = $raws[$name]
        $extraWarn = @()
        if ($raw -is [string]) { $check = @{ Errors = @($raw); Warnings = @(); Ok = $false }; $raw = $null }
        else {
            if ($raw -is [hashtable]) {
                foreach ($k in $Defaults.Keys) {
                    if ($script:MachineIdentityKeys -contains $k) { continue }
                    if (-not $raw.ContainsKey($k)) { $raw[$k] = $Defaults[$k] }
                }
                if ($legacy) {
                    if ($raw.ContainsKey('Classes')) { $raw.Remove('Classes'); $extraWarn += "legacy Classes list ignored (it named atoms the queue never read; use Classes only for class names)" }
                    if (-not $raw.ContainsKey('MaxJobs') -and $raw.ContainsKey('Slots')) { $raw['MaxJobs'] = $raw.Slots; $extraWarn += 'legacy Slots read as MaxJobs' }
                    [void]$raw.Remove('Slots')
                }
            }
            $check = Test-MachineConfig $name $raw $DispatcherName $KnownClasses
        }
        $m = New-MachineObject $name $raw $check $legacy
        $m.Warnings = @($m.Warnings) + $extraWarn
        $cfg.Machines[$name] = $m
    }

    # One ssh alias, one machine: the later name in sort order is the one refused.
    $seen = @{}
    foreach ($name in $cfg.Machines.Keys) {
        $m = $cfg.Machines[$name]
        if ($m.Transport -ne 'ssh' -or -not $m.Alias) { continue }
        $a = $m.Alias.ToLowerInvariant()
        if ($seen.ContainsKey($a)) { $m.Errors = @($m.Errors) + "Alias '$($m.Alias)' is already used by machine '$($seen[$a])'" } else { $seen[$a] = $name }
    }
    foreach ($name in $cfg.Machines.Keys) {
        $m = $cfg.Machines[$name]
        $s = Get-MachineState $m $Now
        $m.State = $s.State; $m.Why = $s.Why; $m.Until = $s.Until; $m.Expired = $s.Expired
        if ($s.State -eq 'invalid') { $m.Enabled = $false; $m.DisabledUntil = ''; $m.DisabledReason = $s.Why }
    }
    if ($cfg.Default -and -not $cfg.Machines.Contains($cfg.Default)) { $warn.Add("Default '$($cfg.Default)' names no machine") }
    $cfg.Warnings = @($warn)
    $cfg
}

# ---- the snapshot for the monitor ----
# <jobs dir>\machines.json, schema mq-machines/1: { schema, at (epoch ms), machines: [ { name, os, transport, enabled, disabledUntil, reason,
# maintenance: [ { day, time, minutes, reason } ], invalid } ] }. No addresses, aliases or roots. `enabled` is false for a disabled or
# invalid machine (a maintenance window is not a disable); a disable that has expired reads as enabled. A DisabledUntil still in the
# future is written as is: the monitor compares it with its own clock.
function ConvertTo-MachinesSnapshot($cfg, [datetime]$Now = (Get-Date)) {
    $list = @()
    foreach ($name in $cfg.Machines.Keys) {
        $m = $cfg.Machines[$name]
        $off = $m.State -in 'disabled', 'invalid'
        $list += [ordered]@{
            name = $m.Name; os = $m.Os; transport = $m.Transport; enabled = (-not $off)
            disabledUntil = $(if ($m.State -eq 'disabled' -and $m.Until) { $m.Until.ToString('yyyy-MM-ddTHH:mm:sszzz', $script:Invariant) } else { $null })
            reason = $(if ($off) { $m.Why } else { '' })
            maintenance = @($m.Maintenance | ForEach-Object { [ordered]@{ day = $_.Day; time = $_.Time; minutes = $_.Minutes; reason = $_.Reason } })
            invalid = $(if ($m.State -eq 'invalid') { @($m.Errors) -join '; ' } else { $null })
        }
    }
    $at = ([DateTimeOffset]$Now).ToUnixTimeMilliseconds()
    ConvertTo-Json -InputObject ([ordered]@{ schema = 'mq-machines/1'; at = $at; machines = $list }) -Depth 6
}

# Writes the snapshot when its content (everything but `at`) changed; temp file, then rename. Returns $true when it wrote.
function Write-MachinesSnapshot([string]$JobsDir, $cfg, [datetime]$Now = (Get-Date)) {
    $file = Join-Path $JobsDir 'machines.json'
    $text = ConvertTo-MachinesSnapshot $cfg $Now
    $strip = { param($t) [regex]::Replace($t, '"at":\s*\d+', '"at": 0') }
    if (Test-Path -LiteralPath $file -PathType Leaf) {
        $old = [IO.File]::ReadAllText($file)
        if ((& $strip $old) -eq (& $strip $text)) { return $false }
    }
    if (-not (Test-Path -LiteralPath $JobsDir -PathType Container)) { [void](New-Item -ItemType Directory -Path $JobsDir -Force) }
    $tmp = "$file.$PID.tmp"
    [IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $file) { [IO.File]::Replace($tmp, $file, [NullString]::Value) } else { [IO.File]::Move($tmp, $file) }
    $true
}

# Everything a command needs of the configuration, in the order the keys depend on each other: the user's config.psd1, then the project
# config, then the machines (which take the dispatcher's name and the project's MachineDefaults). Writes the snapshot, best effort.
function Get-MqSetup([string]$Dir = '.', [datetime]$Now = (Get-Date), [string]$MachinesPath = '', [switch]$NoSnapshot) {
    $mp = if ($MachinesPath) { $MachinesPath } else { Get-MachinesPath }
    $user = Get-UserConfig $mp
    $project = Get-ProjectConfig -Dir $Dir -User $user.Values
    $machines = Get-MachinesConfig -Path $mp -Now $Now -DispatcherName $project.Dispatcher.Name -Defaults $project.MachineDefaults
    $machines.Warnings = @($project.Warnings) + @($machines.Warnings)
    if (-not $NoSnapshot) {
        try { [void](Write-MachinesSnapshot (Get-JobsDir) $machines $Now) } catch { $machines.Warnings += "snapshot not written: $($_.Exception.Message)" }
    }
    @{ Project = $project; Machines = $machines }
}

# ---- commands: mq machine list | probe ----
function Format-MachineTime($t) {
    if ($null -eq $t) { return '' }
    $l = ([DateTimeOffset]$t).ToLocalTime()
    $fmt = if (($l - [DateTimeOffset]::Now).TotalDays -gt 6) { 'yyyy-MM-dd HH:mm' } else { 'ddd HH:mm' }
    $l.ToString($fmt, $script:Invariant)
}

function Format-MachineState($m) {
    switch ($m.State) {
        'invalid' { return "invalid: $(@($m.Errors) -join '; ')" }
        'disabled' {
            $u = if ($m.Until) { " until $(Format-MachineTime $m.Until)" } else { '' }
            return "disabled${u}: $($m.Why)"
        }
        'maintenance' { return "maintenance now (until $(Format-MachineTime $m.Until)): $($m.Why)" }
    }
    if ($m.Expired) { 'enabled (disable expired)' } else { 'enabled' }
}

function Format-MachineCapacity($m) {
    $jobs = if ($null -ne $m.MaxJobs) { "$($m.MaxJobs) jobs" } else { 'jobs ?' }
    $mem = if ($null -ne $m.MemGb) { "$($m.MemGb) GB" } else { '? GB' }
    $thr = if ($null -ne $m.Threads) { "$($m.Threads) thr" } else { '? thr' }
    "$jobs, $mem, $thr"
}

# One line per machine, columns padded. The probe column stays '-' until the transport (agent probe) is part of this repo.
function Format-MachineList($cfg) {
    $rows = @()
    foreach ($name in $cfg.Machines.Keys) {
        $m = $cfg.Machines[$name]
        $via = if ($m.Transport -eq 'ssh') { "ssh $($m.Alias)" } else { $m.Transport }
        $classes = if (@($m.Classes).Count) { @($m.Classes) -join ',' } else { 'all' }
        $rows += , @($(if ($name -eq $cfg.Default) { "$name *" } else { $name }), $via, $(if ($m.Os) { $m.Os } else { '?' }), (Format-MachineCapacity $m), "classes: $classes", 'probe: -', (Format-MachineState $m))
    }
    if (-not $rows.Count) { return @('no machines (add one with mq machine add)') }
    $w = @(0) * 6
    foreach ($r in $rows) { for ($i = 0; $i -lt 6; $i++) { if ($r[$i].Length -gt $w[$i]) { $w[$i] = $r[$i].Length } } }
    foreach ($r in $rows) { ((0..5 | ForEach-Object { $r[$_].PadRight($w[$_]) }) -join '  ') + '  ' + $r[6] }
}

function ConvertTo-MachineListJson($cfg) {
    $list = @()
    foreach ($name in $cfg.Machines.Keys) {
        $m = $cfg.Machines[$name]
        $list += [ordered]@{
            name = $m.Name; default = ($name -eq $cfg.Default); transport = $m.Transport; alias = $m.Alias; os = $m.Os; root = $m.Root
            state = $m.State; reason = $m.Why; until = $(if ($m.Until) { $m.Until.ToString('o', $script:Invariant) } else { $null }); expired = $m.Expired
            maxJobs = $m.MaxJobs; memGb = $m.MemGb; threads = $m.Threads; classes = @($m.Classes)
            errors = @($m.Errors); warnings = @($m.Warnings); probe = $null
        }
    }
    ConvertTo-Json -InputObject ([ordered]@{ default = $cfg.Default; machines = $list; warnings = @($cfg.Warnings) }) -Depth 6
}

$script:MachineUsage = @'
usage: mq machine <command>
  list [--json]               the machines, their state and capacity
  probe [<name>...] [--json]  check the config of each machine (works on disabled machines)
not built yet: add, remove, disable, enable, import
'@

# mq machine <args>. Returns the exit code: 0 done, 1 bad use or a config that failed validation.
function Invoke-MachineMain([string[]]$ArgList = @(), [string]$Dir = '.', [datetime]$Now = (Get-Date)) {
    $cmd = if ($ArgList.Count) { $ArgList[0] } else { '' }
    $rest = if ($ArgList.Count -gt 1) { @($ArgList[1..($ArgList.Count - 1)]) } else { @() }
    if ($cmd -in 'add', 'remove', 'disable', 'enable', 'import') { Write-Host "mq machine ${cmd}: not built yet in this version"; return 1 }
    $json = $false; $names = @()
    foreach ($a in $rest) {
        if ($a -eq '--json') { $json = $true }
        elseif ($a.StartsWith('-')) { Write-Host "mq machine ${cmd}: unknown option $a"; return 1 }
        else { $names += $a }
    }
    switch ($cmd) {
        'list' {
            if ($names.Count) { Write-Host 'mq machine list takes no names'; return 1 }
            $cfg = (Get-MqSetup -Dir $Dir -Now $Now).Machines
            # Warnings go into the JSON (a warning line would break it); in text they follow the table.
            if ($json) { Write-Host (ConvertTo-MachineListJson $cfg); return 0 }
            foreach ($l in (Format-MachineList $cfg)) { Write-Host $l }
            foreach ($w in $cfg.Warnings) { Write-Warning $w }
            foreach ($n in $cfg.Machines.Keys) { foreach ($w in @($cfg.Machines[$n].Warnings)) { Write-Warning "${n}: $w" } }
            return 0
        }
        'probe' {
            $cfg = (Get-MqSetup -Dir $Dir -Now $Now).Machines
            foreach ($n in $names) { if (-not $cfg.Machines.Contains($n)) { Write-Host "mq machine probe: no machine '$n' (have: $(@($cfg.Machines.Keys) -join ', '))"; return 1 } }
            $pick = if ($names.Count) { $names } else { @($cfg.Machines.Keys) }
            $bad = 0; $out = @()
            foreach ($n in $pick) {
                $m = $cfg.Machines[$n]
                $ok = (@($m.Errors).Count -eq 0)
                if (-not $ok) { $bad++ }
                $out += [ordered]@{ name = $n; configOk = $ok; errors = @($m.Errors); warnings = @($m.Warnings); agent = $null }
                if (-not $json) {
                    Write-Host "${n}: config $(if ($ok) { 'ok' } else { 'INVALID' })"
                    foreach ($e in @($m.Errors)) { Write-Host "  error: $e" }
                    foreach ($w in @($m.Warnings)) { Write-Host "  warning: $w" }
                    Write-Host '  agent probe: not available in this version (the transport is not part of this repo yet)'
                }
            }
            if ($json) { Write-Host (ConvertTo-Json -InputObject $out -Depth 5) }
            return $(if ($bad) { 1 } else { 0 })
        }
        default {
            Write-Host $script:MachineUsage
            return $(if ($cmd -in '', 'help', '--help', '-h') { 0 } else { 1 })
        }
    }
}

# ---- a machine a command is pinned to (mq job -Machine x, mq remote -Machine x) ----
# $null when the machine may be used. Otherwise @{ Refuse; Text }: a machine of an invalid file is always refused (`--force` does not override that);
# a disabled one is refused with its reason and the end of the disable, unless $Force: then Refuse is $false and Text is the warning line to print.
# $m is a machine object of Get-MachinesConfig (its State, Why and Until).
function Get-MachineRefusal($m, [bool]$Force = $false) {
    if ($m.State -eq 'invalid') { return @{ Refuse = $true; Text = "machine '$($m.Name)' is invalid: $(@($m.Errors) -join '; ')" } }
    if ($m.State -ne 'disabled') { return $null }
    $until = if ($m.Until) { "until $(([DateTimeOffset]$m.Until).ToLocalTime().ToString('yyyy-MM-dd HH:mm zzz', $script:Invariant))" } else { 'until it is enabled' }
    $what = "machine '$($m.Name)' is disabled: $($m.Why) ($until)"
    if ($Force) { return @{ Refuse = $false; Text = "warning: $what; running there because of --force" } }
    @{ Refuse = $true; Text = "$what; --force runs it there anyway" }
}