# Machines as configuration (docs/config.md): load the machines folder or a legacy single file, validate each machine, work out its
# state (enabled, disabled, maintenance, invalid) and write the snapshot the monitor reads. The `mq machine` commands are lib/machine-commands.ps1 and the rewrite
# of a state lib/machine-state.ps1 (loaded at the end of this file).
# Dot-source this file; it defines functions only. Works in Windows PowerShell 5.1 and PowerShell 7.

. (Join-Path $PSScriptRoot 'config.ps1')

# ($script:MachineKeys, $script:MachineIdentityKeys, Test-ReservedEnvName and Get-ReservedEnvMessage are in lib/config.ps1.)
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

# ---- the memory a machine keeps free (Get-MachineKeepFree in lib/job-lib.ps1 reads it; Get-RankingWarnings and `mq machine list` / `probe` name it) ----
function Format-MemGb([double]$v) { ([Math]::Round($v, 2)).ToString($script:Invariant) }
# The reserve of a machine's OS when neither its file nor the ranking says one: macos 2, windows 6 (another OS: 6).
function Get-OsKeepFreeDefault([string]$Os) { if ($Os -eq 'macos') { 2.0 } else { 6.0 } }
# The reserve the queue reads. $Asked: the file's (or the ranking's) reserve; $Fallback: the ranking's Free.KeepFreeGb.<os>, else the OS default; $JobGb: Jobs.Default.MemGb.
# A reserve over 6 that leaves the machine ($Mem, $null = unknown) under $JobGb is replaced by $Fallback, but only when that leaves enough ($Mem - $Fallback at least $JobGb) (Under);
# otherwise the reserve stays as written and the machine is reported. One of 6 or less stays as written.
# Short: what is left after the reserve actually used is under $JobGb, so no default-size job ever fits.
# $AskedName: where $Asked is written (KeepFreeGb of the machine's file, Free.KeepFreeGb.<os>, Free.MinFreeMemGb), for the note.
function Resolve-MachineKeepFree($Mem, [double]$Asked, [double]$Fallback, [double]$JobGb, [string]$AskedName = 'KeepFreeGb', [string]$FallbackName = 'the default') {
    $under = $null -ne $Mem -and $Asked -gt 6 -and $Fallback -lt $Asked -and ([double]$Mem - $Asked) -lt $JobGb - 1e-9 -and ([double]$Mem - $Fallback) -ge $JobGb - 1e-9
    $used = if ($under) { $Fallback } else { $Asked }
    $short = $null -ne $Mem -and ([double]$Mem - $used) -lt $JobGb - 1e-9
    @{ Mem = $Mem; Asked = $Asked; AskedName = $AskedName; FallbackName = $FallbackName; Used = $used; Under = [bool]$under; Short = [bool]$short; JobGb = $JobGb }
}
# The warning for a machine whose reserve ($r: Resolve-MachineKeepFree's) is replaced or leaves under a default-size job, '' when it says nothing.
# $r.FallbackName: what the replacement is ('the default' = the OS default, else the ranking's Free.KeepFreeGb.<os>).
function Get-MemoryReserveNote($r) {
    if (-not $r.Under -and -not $r.Short) { return '' }
    $mem = Format-MemGb $r.Mem; $job = Format-MemGb $r.JobGb; $left = Format-MemGb ([Math]::Max(0.0, [double]$r.Mem - [double]$r.Used))
    if ($r.Under) {
        $an = if (Get-Field $r 'AskedName') { Get-Field $r 'AskedName' } else { 'KeepFreeGb' }
        $fn = if (Get-Field $r 'FallbackName') { Get-Field $r 'FallbackName' } else { 'the default' }
        return "$an $(Format-MemGb $r.Asked) leaves under $job GB of its $mem GB: $fn applies (reads $(Format-MemGb $r.Used) GB)"
    }
    "a reserve of $(Format-MemGb $r.Used) GB leaves $left GB of its $mem GB, under $job GB: no default-size job ($job GB) fits there, a job of that size is refused at once (lower the reserve or Jobs.Default.MemGb)"
}
# What `mq machine list` / `probe` and Get-RankingWarnings say of a machine's memory ($mem: its GB, $null = unknown; $m: the machine; $Ranking): the reserve note (Get-MemoryReserveNote)
# and, when its memory less the reserve less Free.OsUseGb is nothing, the line that every job then takes the whole machine (every need is cut to 0 and is Whole, one job at a time). A list, empty when it says nothing.
function Get-MachineMemoryNotes($mem, $m, $Ranking) {
    $kf = Get-MachineKeepFree $mem $m $Ranking
    $notes = @()
    $note = Get-MemoryReserveNote $kf
    if ($note) { $notes += $note }
    if ($null -ne $mem -and ([double]$mem - [double]$kf.Used) -gt 0 -and (Get-EmptyRoomGb @{ MemGb = $mem; KeepFreeGb = [double]$kf.Used } $Ranking) -le 0) {
        $notes += "its $(Format-MemGb $mem) GB less the reserve ($(Format-MemGb $kf.Used) GB) and Free.OsUseGb ($(Format-MemGb (Get-OsUseGb $Ranking)) GB) leave no room: every job takes the whole machine"
    }
    $notes
}

# ---- a call whose script never arrived ----
# The bootstrap answers `no script on stdin` when ssh stalls: the failed call and the probe name the setting in this sentence.
$script:SshStallHint = "likely fix: set SshPath in the machine's file, or MQ_SSH, to Git for Windows' ssh.exe (docs/config.md, ""A call that sends no script"")."

# ---- validation ----
# Checks the raw hashtable of one machine file. @{ Ok; Errors; Warnings }. $KnownClasses (the class names of the project's ranking) adds a
# warning for a Classes entry the ranking lacks. Nothing is read from disk or the network.
function Test-MachineConfig([string]$Name, $Raw, [string]$DispatcherName = 'desktop', [string[]]$KnownClasses = @()) {
    $err = New-Object System.Collections.Generic.List[string]
    $warn = New-Object System.Collections.Generic.List[string]
    if ($Name -cnotmatch $script:MqNamePattern) { $err.Add("name '$Name' must be a lowercase word of 1-32 letters, digits or - (it starts with a letter)") }
    elseif ($Name -eq $DispatcherName) { $err.Add("name '$Name' is the dispatcher's name") }
    # the name is a file name (<name>.psd1) and a folder name on the controller: Windows refuses these for ever
    elseif ($Name -cmatch '^(con|prn|aux|nul|com[1-9]|lpt[1-9])$') { $err.Add("name '$Name' is a reserved Windows device name (pick another)") }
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
    if ($Raw.ContainsKey('SshPath') -and ($Raw.SshPath -isnot [string] -or $Raw.SshPath -notmatch '^([A-Za-z]:[\\/]|\\\\)')) { $err.Add('SshPath must be the full path of an ssh program (C:\...\ssh.exe)') }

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
    foreach ($k in 'MemGb', 'BudgetGb', 'KeepDays') { if ($Raw.ContainsKey($k) -and (-not (Test-MqNumber $Raw[$k]) -or $Raw[$k] -le 0)) { $err.Add("$k must be a number above 0") } }
    foreach ($k in 'KeepFreeGb', 'MinFreeGb', 'CacheGb') { if ($Raw.ContainsKey($k) -and (-not (Test-MqNumber $Raw[$k]) -or $Raw[$k] -lt 0)) { $err.Add("$k must be a number, 0 or more") } }
    foreach ($k in 'Threads', 'CargoBuildJobs', 'TestThreads', 'SyncLimit') { if ($Raw.ContainsKey($k) -and (-not (Test-MqInt $Raw[$k]) -or $Raw[$k] -lt 1)) { $err.Add("$k must be a whole number, 1 or more") } }
    if ($Raw.ContainsKey('MaxJobs') -and (-not (Test-MqInt $Raw.MaxJobs) -or $Raw.MaxJobs -lt 1 -or $Raw.MaxJobs -gt 64)) { $err.Add('MaxJobs must be a whole number from 1 to 64') }
    # (what a reserve leaves is judged against the project's ranking, which is not known here: `mq machine list` and `probe` print Get-MemoryReserveNote with it, Get-RankingWarnings names it for the queue)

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
                elseif (Test-ReservedEnvName "$k") { $err.Add((Get-ReservedEnvMessage "$k" 'Env:')) }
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
        Name = $Name; Transport = $transport; Alias = (Get-RawString $Raw 'Alias'); SshPath = (Get-RawString $Raw 'SshPath'); Os = $os
        Root = (Get-RawString $Raw 'Root').TrimEnd('\', '/')
        MaxJobs = (Get-RawNumber $Raw 'MaxJobs'); MemGb = (Get-RawNumber $Raw 'MemGb'); Threads = (Get-RawNumber $Raw 'Threads')
        KeepFreeGb = (Get-RawNumber $Raw 'KeepFreeGb'); MinFreeGb = (Get-RawNumber $Raw 'MinFreeGb'); BudgetGb = (Get-RawNumber $Raw 'BudgetGb')
        KeepDays = (Get-RawNumber $Raw 'KeepDays'); CacheGb = (Get-RawNumber $Raw 'CacheGb')
        CargoBuildJobs = (Get-RawNumber $Raw 'CargoBuildJobs'); TestThreads = (Get-RawNumber $Raw 'TestThreads'); SyncLimit = (Get-RawNumber $Raw 'SyncLimit')
        Classes = @(Get-RawList $Raw 'Classes'); Env = (Get-RawTable $Raw 'Env'); PathAppend = @(Get-RawList $Raw 'PathAppend')
        Heavy = (Get-RawTable $Raw 'Heavy'); Maintenance = @($maint); Project = (Get-RawTable $Raw 'Project')
        Enabled = $enabled; DisabledUntil = (Get-RawString $Raw 'DisabledUntil'); DisabledReason = (Get-RawString $Raw 'DisabledReason')
        Legacy = $Legacy; Extra = $extra
        Errors = @($Check.Errors); Warnings = @($Check.Warnings)
        State = 'enabled'; Why = ''; Until = $null; Expired = $false; Settling = $false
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
# A machine whose file is invalid is "settling" while the file is young: a writer (an editor, a copy, mq machine) may be half way through it, and a job that only that
# machine can take must wait for the next reading, not fail at once as if the machine were gone for good. Settling ends when the file is older than $script:MachineSettleAgeSec
# or when it was already read invalid $script:MachineSettleGapSec ago (the queue reads the machines every 5 s). $script:MachineSettleNow: test hook, the clock of the file's age.
$script:MachineSettleAgeSec = 10
$script:MachineSettleGapSec = 5
$script:MachineSettleNow = { [DateTime]::UtcNow }
$script:MachineInvalidSeen = @{}      # full path of an invalid file -> @{ Mtime (ticks); Sw (since the first invalid reading) }
function Test-MachineSettling([string]$FilePath, [datetime]$MtimeUtc) {
    $seen = $script:MachineInvalidSeen[$FilePath]
    $first = $false
    if (-not $seen -or $seen.Mtime -ne $MtimeUtc.Ticks) { $first = $true; $seen = @{ Mtime = $MtimeUtc.Ticks; Sw = [Diagnostics.Stopwatch]::StartNew() }; $script:MachineInvalidSeen[$FilePath] = $seen }
    $age = ((& $script:MachineSettleNow) - $MtimeUtc).TotalSeconds
    $age -le $script:MachineSettleAgeSec -and ($first -or $seen.Sw.Elapsed.TotalSeconds -lt $script:MachineSettleGapSec)
}

# Deletes the *.tmp files of $Files (FileInfo objects) that match $Pattern and are older than $MaxAgeMinutes: what a killed writer left behind (a writer's own tmp lives for milliseconds).
function Remove-StaleTmpFiles([object[]]$Files, [string]$Pattern, [int]$MaxAgeMinutes = 60, [datetime]$NowUtc = [DateTime]::UtcNow) {
    foreach ($f in @($Files | Where-Object { $_ })) {
        if ($f.Name -like $Pattern -and ($NowUtc - $f.LastWriteTimeUtc).TotalMinutes -gt $MaxAgeMinutes) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
    }
}

# Validates the project's MachineDefaults with the machine rules, on a machine that has nothing else: the problems, each as a warning text that names MachineDefaults.
function Get-MachineDefaultsProblems([hashtable]$Defaults, [string[]]$KnownClasses = @()) {
    if (-not $Defaults -or -not $Defaults.Count) { return @() }
    $probe = @{ Transport = 'fake'; Os = 'windows' }
    foreach ($k in $Defaults.Keys) { if ($script:MachineIdentityKeys -notcontains $k) { $probe[$k] = $Defaults[$k] } }
    @((Test-MachineConfig 'defaults' $probe '' $KnownClasses).Errors | ForEach-Object { "MachineDefaults: $_ (every machine that does not set it itself is invalid)" })
}

function Get-MachinesConfig([string]$Path = '', [datetime]$Now = (Get-Date), [string]$DispatcherName = 'desktop', [hashtable]$Defaults = @{}, [string[]]$KnownClasses = @()) {
    $explicit = [bool]$Path -or [bool]$env:MQ_MACHINES
    if (-not $Path) { $Path = Get-MachinesPath }
    $warn = New-Object System.Collections.Generic.List[string]
    $cfg = @{ Source = 'folder'; Path = $Path; Default = ''; User = @{}; Machines = [ordered]@{}; Warnings = @() }
    $raws = [ordered]@{}   # name -> raw hashtable, or an error string when the file is unreadable
    $files = @{}           # name -> the FileInfo of its file (a folder source only)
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
            $all = @(Get-ChildItem -LiteralPath $dir -File)
            foreach ($f in ($all | Where-Object { $_.Extension -eq '.psd1' } | Sort-Object Name)) {
                $files[$f.BaseName] = $f
                try { $raws[$f.BaseName] = Import-MqDataFile $f.FullName } catch { $raws[$f.BaseName] = $_.Exception.Message }
            }
            Remove-StaleTmpFiles $all '*.psd1.*.tmp'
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
            $applied = @()      # the keys this machine takes from the project's MachineDefaults (an error about one names MachineDefaults)
            if ($raw -is [hashtable]) {
                foreach ($k in $Defaults.Keys) {
                    if ($script:MachineIdentityKeys -contains $k) { continue }
                    if (-not $raw.ContainsKey($k)) { $raw[$k] = $Defaults[$k]; $applied += "$k" }
                }
                if ($legacy) {
                    if ($raw.ContainsKey('Classes')) { $raw.Remove('Classes'); $extraWarn += "legacy Classes list ignored (it named atoms the queue never read; use Classes only for class names)" }
                    if (-not $raw.ContainsKey('MaxJobs') -and $raw.ContainsKey('Slots')) { $raw['MaxJobs'] = $raw.Slots; $extraWarn += 'legacy Slots read as MaxJobs' }
                    [void]$raw.Remove('Slots')
                }
            }
            $check = Test-MachineConfig $name $raw $DispatcherName $KnownClasses
            if ($applied.Count) {
                $re = '^(' + (($applied | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')\b'
                $check.Errors = @($check.Errors | ForEach-Object { if ($_ -match $re) { "MachineDefaults: $_" } else { $_ } })
            }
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
        # a young invalid file may be half written: Get-MachineAbsence does not call its machine gone for good yet (Settling)
        if ($s.State -eq 'invalid' -and $files.ContainsKey($name)) { $m.Settling = [bool](Test-MachineSettling $files[$name].FullName $files[$name].LastWriteTimeUtc) }
        elseif ($files.ContainsKey($name)) { [void]$script:MachineInvalidSeen.Remove($files[$name].FullName) }
    }
    foreach ($p in (Get-MachineDefaultsProblems $Defaults $KnownClasses)) { $warn.Add($p) }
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
    # a snapshot writer that was killed leaves its tmp file: the ones over an hour old go
    if (Test-Path -LiteralPath $JobsDir -PathType Container) { Remove-StaleTmpFiles @(Get-ChildItem -LiteralPath $JobsDir -File -Filter 'machines.json.*.tmp' -ErrorAction SilentlyContinue) 'machines.json.*.tmp' }
    if (Test-Path -LiteralPath $file -PathType Leaf) {
        $old = [IO.File]::ReadAllText($file)
        if ((& $strip $old) -eq (& $strip $text)) { return $false }
    }
    if (-not (Test-Path -LiteralPath $JobsDir -PathType Container)) { [void](New-Item -ItemType Directory -Path $JobsDir -Force) }
    $tmp = "$file.$PID.tmp"
    $swapped = $false
    try {
        [IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $file) { [IO.File]::Replace($tmp, $file, [NullString]::Value) } else { [IO.File]::Move($tmp, $file) }
        $swapped = $true
    } finally {
        # (a swap that fails, a reader holding the old file, leaves nothing behind)
        if (-not $swapped) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
    $true
}

# The class names of the project's ranking file: what a machine's `Classes` list is checked against. @() when the project has no ranking or it cannot be read (nothing is warned then).
function Get-RankingClassNames($Project) {
    if (-not $Project -or -not "$($Project.Ranking)") { return @() }
    try { $r = Import-MqDataFile "$($Project.Ranking)"; if ($r.Classes -is [hashtable]) { return @($r.Classes.Keys | ForEach-Object { "$_" }) } } catch { }
    @()
}
# Warnings for the `Classes` entries of $Machines that $KnownClasses (the ranking's class names) lacks: a typo there takes the machine out of every class. Nothing when no class is known.
function Get-MachineClassWarnings([object[]]$Machines, [string[]]$KnownClasses) {
    if (-not $KnownClasses -or -not $KnownClasses.Count) { return @() }
    foreach ($m in @($Machines | Where-Object { $_ })) {
        foreach ($c in @(Get-MachineProp $m 'Classes' | Where-Object { $_ } | ForEach-Object { "$_" })) {
            if ($KnownClasses -notcontains $c) { "machine $($m.Name): Classes names '$c', which the project's ranking has no class of (a typo? the machine takes no class by that name)" }
        }
    }
}

# Everything a command needs of the configuration, in the order the keys depend on each other: the user's config.psd1, then the project
# config, then the machines (which take the dispatcher's name and the project's MachineDefaults). Writes the snapshot, best effort.
# A project config that cannot be read throws, except with -ProjectDefaults: the defaults apply, one warning says why (it is also the first of the machines' warnings, and ProjectError of the result).
function Get-MqSetup([string]$Dir = '.', [datetime]$Now = (Get-Date), [string]$MachinesPath = '', [switch]$NoSnapshot, [switch]$ProjectDefaults) {
    $mp = if ($MachinesPath) { $MachinesPath } else { Get-MachinesPath }
    $user = Get-UserConfig $mp
    $projectError = ''
    try { $project = Get-ProjectConfig -Dir $Dir -User $user.Values }
    catch {
        if (-not $ProjectDefaults) { throw }
        $projectError = "$(Format-MqOneLine $_.Exception.Message): the project config is not read, the defaults apply"
        $project = Get-ProjectConfig -Dir $Dir -User $user.Values -NoFile
        $project.Warnings = @($projectError) + @($project.Warnings)
    }
    $known = @(Get-RankingClassNames $project)
    $machines = Get-MachinesConfig -Path $mp -Now $Now -DispatcherName $project.Dispatcher.Name -Defaults $project.MachineDefaults -KnownClasses $known
    $machines.Warnings = @($project.Warnings) + @($machines.Warnings)
    if (-not $NoSnapshot) {
        # the snapshot is one file per jobs dir, shared by every project that uses it: it shows the machines as their files say, not as one project's MachineDefaults turn them
        try {
            $snap = if ($project.MachineDefaults.Count) { Get-MachinesConfig -Path $mp -Now $Now -DispatcherName $project.Dispatcher.Name } else { $machines }
            [void](Write-MachinesSnapshot (Get-JobsDir) $snap $Now)
        } catch { $machines.Warnings += "snapshot not written: $($_.Exception.Message)" }
    }
    @{ Project = $project; Machines = $machines; ProjectError = $projectError }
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

# The commands of `mq machine` and the rewrite of a state load last: they use the functions above.
. (Join-Path $PSScriptRoot 'machine-state.ps1')
. (Join-Path $PSScriptRoot 'machine-commands.ps1')
