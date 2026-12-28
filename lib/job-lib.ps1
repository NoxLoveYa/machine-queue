# The pure parts of the queue (docs/scheduler.md): the ranking (classes, needs, limits), the class of a command, the command as one machine needs it,
# the busy flag, "is this machine free", resources (needs, room, fits), placement with the dispatcher policy (fallback, split), the short-job jumps, the
# hold, the fairness order, and the "can this job ever be placed" analysis. No network, no files, no clock of its own (the time is a parameter).
# Dot-source it after lib/config.ps1 and lib/machines.ps1; lib/job-queue.ps1 (the files and the loop) needs it. Windows PowerShell 5.1 and pwsh 7.

. (Join-Path $PSScriptRoot 'presets\cargo.ps1')

# ---- the ranking: the project's class table and the queue's numbers ----
# Keys of the ranking file (examples/ranking.example.psd1 explains each): Classes (class -> machine or os:<os> -> entry), Needs, Jobs, Free, Limit, First,
# DefaultClass, FallbackSeconds. The old keys DesktopPenalty and DesktopWaitMinutes are read when no project config gives a Dispatcher section.
# Import-Ranking returns the file's table with every missing key filled, plus what the project config adds (kept in the same table, so every function takes
# one $Ranking): Dispatcher (Name, Penalty, SplitWaitMinutes, Required, Wrapper, Env), Classify, Presets, CargoClasses, Cargo, Toolchain, Hooks, ProjectName, NeedKey.
$script:RankingTableKeys = @('Free', 'Jobs', 'Limit')
# What a ranking file may hold (Get-RankingWarnings names every other key: a typo is never silently ignored). A project's own keys go under `Project`, which the queue never reads.
$script:RankingFileKeys = @('Free', 'Jobs', 'Limit', 'Needs', 'Classes', 'First', 'Unforced', 'DefaultClass', 'FallbackSeconds', 'Kinds', 'Project', 'DesktopPenalty', 'DesktopWaitMinutes', 'Dispatcher', 'Env')
# The keys Import-Ranking adds to the table from the project config (a ranking made by hand has them too).
$script:RankingAddedKeys = @('Classify', 'Presets', 'CargoClasses', 'Cargo', 'Toolchain', 'Hooks', 'ProjectName', 'NeedKey', 'NeedStore', 'FileKeys', 'ShapeProblems', 'EntryOrigin')
$script:RankingSubKeys = @{
    'Free' = @('MinFreeGb', 'MinFreeMemGb', 'KeepFreeGb', 'OsUseGb', 'OsIdleGb', 'ExclusiveCpuIdle', 'ExclusiveQuietSeconds', 'ExclusiveBackoffSeconds', 'ProbeSeconds', 'IdleCpuTrustSeconds', 'SettleSeconds', 'CpuIdle')
    'Jobs' = @('BlockedSeconds', 'MaxWaitSeconds', 'HoldSeconds', 'ThreadOvercommit', 'MemOvercommit', 'RampSeconds', 'Default', 'ShortJobSeconds', 'JumpBudgetSeconds', 'Heavy', 'Learn', 'Prune')
    'Limit' = @('Factor', 'PlusSeconds', 'ColdFactor')
    'Jobs.Default' = @('MemGb', 'Threads', 'Share')
    'Jobs.Heavy' = @('MemGb', 'Threads')
    'Needs' = @('MemGb', 'Share', 'Threads', 'Exclusive', 'MaxWaitSeconds')
    'Classes' = @('Run', 'Sync', 'Cold', 'MemGb', 'Share', 'Threads', 'NoProgress', 'Lost', 'Interactive', 'Env', 'Checkout', 'Split', 'Fallback', 'Overflow')
}
function Get-RankingDefaults {
    @{
        Free = @{ MinFreeGb = 20; MinFreeMemGb = 8; KeepFreeGb = @{ macos = 2; windows = 6 }; OsUseGb = 1; OsIdleGb = @{ macos = 8; windows = 6 }; ExclusiveCpuIdle = 30; ExclusiveQuietSeconds = 600; ExclusiveBackoffSeconds = 1800; ProbeSeconds = 30 }
        Jobs = @{ HoldSeconds = 120; ThreadOvercommit = 1.0; MemOvercommit = 1.0; RampSeconds = 120; Default = @{ MemGb = 6; Threads = 2 }; ShortJobSeconds = 120; JumpBudgetSeconds = 300 }
        Limit = @{ Factor = 3; PlusSeconds = 120; ColdFactor = 2 }
        Needs = @{}; Classes = @{}; First = @(); Unforced = @(); DefaultClass = ''; FallbackSeconds = 180
    }
}
# $Path '' = no ranking file (every key at its default, no class). $Config = Get-ProjectConfig's result (or $null: the ranking file alone).
function Import-Ranking([string]$Path = '', $Config = $null) {
    $r = @{}
    if ($Path) {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "ranking file $Path not found" }
        $r = Import-MqDataFile $Path
    }
    $fileKeys = @($r.Keys | ForEach-Object { "$_" })      # what the file itself holds (Get-RankingWarnings names the unknown ones)
    $def = Get-RankingDefaults
    # the shape of the tables the queue reads by name: a Needs entry or a class's machine entry that is no table (`Needs = @{ unit = 6 }`) would throw in every poll of every waiting job, and a
    # Free, Jobs or Limit that is no table (`Free = 8`), a Free.KeepFreeGb that is a number (`6`: it is a table by OS), a Jobs.Default or Jobs.Heavy that is a number or a Jobs.Learn that is `$false`
    # would be ignored without a word; each is dropped here, with a warning (Get-RankingWarnings shows ShapeProblems)
    $shape = @()
    $tableHint = @{ Free = '@{ KeepFreeGb = @{ windows = 6 } }'; Jobs = '@{ HoldSeconds = 120 }'; Limit = '@{ Factor = 3 }' }
    foreach ($k in $def.Keys) {
        if (-not $r.ContainsKey($k)) { $r[$k] = $def[$k] }
        elseif ($script:RankingTableKeys -contains $k) {
            if ($r[$k] -isnot [hashtable]) { $shape += "ranking: $k is not a table ($($tableHint[$k])): ignored, the defaults apply"; $r[$k] = $def[$k]; continue }
            $tbl = $r[$k]
            if ($k -eq 'Free' -and $tbl.ContainsKey('KeepFreeGb') -and $tbl['KeepFreeGb'] -isnot [hashtable]) { $shape += "ranking: Free.KeepFreeGb is not a table by OS (@{ macos = 2; windows = 6 }): ignored, the defaults apply"; $tbl.Remove('KeepFreeGb') }
            if ($k -eq 'Free' -and $tbl.ContainsKey('OsIdleGb') -and $tbl['OsIdleGb'] -isnot [hashtable]) { $shape += "ranking: Free.OsIdleGb is not a table by OS (@{ macos = 8; windows = 6 }): ignored, the defaults apply"; $tbl.Remove('OsIdleGb') }
            if ($k -eq 'Jobs') {
                if ($tbl.ContainsKey('Default') -and $tbl['Default'] -isnot [hashtable]) { $shape += "ranking: Jobs.Default is not a table (@{ MemGb = 6; Threads = 2 }): ignored, the defaults apply"; $tbl.Remove('Default') }
                if ($tbl.ContainsKey('Heavy') -and $tbl['Heavy'] -isnot [hashtable]) { $shape += "ranking: Jobs.Heavy is not a table (@{ MemGb = 8; Threads = 4 }): ignored"; $tbl.Remove('Heavy') }
                if ($tbl.ContainsKey('Prune') -and $tbl['Prune'] -isnot [hashtable]) {
                    # `Prune = $true` is the defaults; any other value that is no table (`$false`, 'off', 0) reads as "off": the prune deletes, so a value that is not understood never leaves it on
                    if ($tbl['Prune'] -is [bool] -and $tbl['Prune']) { $tbl.Remove('Prune') }
                    else { $shape += "ranking: Jobs.Prune = '$($tbl['Prune'])' is not a table: the automatic prune is off (write ``@{ Auto = `$false }`` to say so, or ``@{ Auto = `$true }``)"; $tbl['Prune'] = @{ Auto = $false } }
                }
                if ($tbl.ContainsKey('Learn') -and $tbl['Learn'] -isnot [hashtable]) {
                    $shape += $(if ($tbl['Learn'] -is [bool]) { "ranking: Jobs.Learn = `$$($tbl['Learn'].ToString().ToLowerInvariant()) is not a table: ignored, the learning stays as it was (to turn it off use Learn = @{ Enabled = `$false })" } else { "ranking: Jobs.Learn is not a table (@{ Enabled = `$false }): ignored" })
                    $tbl.Remove('Learn')
                }
            }
            foreach ($s in $def[$k].Keys) { if (-not $tbl.ContainsKey($s)) { $tbl[$s] = $def[$k][$s] } }
            # a KeepFreeGb table that names one OS (`@{ windows = 4 }`) keeps the default of the other (a Mac reads 2, not Free.MinFreeMemGb)
            if ($k -eq 'Free' -and $tbl['KeepFreeGb'] -is [hashtable]) { foreach ($os in $def.Free.KeepFreeGb.Keys) { if (-not $tbl['KeepFreeGb'].ContainsKey($os)) { $tbl['KeepFreeGb'][$os] = $def.Free.KeepFreeGb[$os] } } }
            # an OsIdleGb table that names one OS keeps the default of the other
            if ($k -eq 'Free' -and $tbl['OsIdleGb'] -is [hashtable]) { foreach ($os in $def.Free.OsIdleGb.Keys) { if (-not $tbl['OsIdleGb'].ContainsKey($os)) { $tbl['OsIdleGb'][$os] = $def.Free.OsIdleGb[$os] } } }
        }
    }
    $r.First = @($r.First | Where-Object { $_ } | ForEach-Object { "$_" })
    $r.Unforced = @($r.Unforced | Where-Object { $_ } | ForEach-Object { "$_" })
    if ($r.Needs -isnot [hashtable]) { $shape += "ranking: Needs is not a table (@{ unit = @{ MemGb = 6 } }): ignored"; $r.Needs = @{} }
    else { foreach ($cn in @($r.Needs.Keys | Sort-Object { "$_" })) { if ($r.Needs[$cn] -isnot [hashtable]) { $shape += "ranking: Needs.$cn is not a table (@{ MemGb = 6 }): ignored"; $r.Needs.Remove($cn) } } }
    if ($r.Classes -isnot [hashtable]) { $shape += "ranking: Classes is not a table (@{ unit = @{ builder = @{ MemGb = 6 } } }): ignored"; $r.Classes = @{} }
    else {
        foreach ($cn in @($r.Classes.Keys | Sort-Object { "$_" })) {
            if ($r.Classes[$cn] -isnot [hashtable]) { $shape += "ranking: Classes.$cn is not a table (@{ builder = @{ MemGb = 6 } }): ignored"; $r.Classes[$cn] = @{}; continue }
            foreach ($mk in @($r.Classes[$cn].Keys | Sort-Object { "$_" })) { if ($r.Classes[$cn][$mk] -isnot [hashtable]) { $shape += "ranking: Classes.$cn.$mk is not a table (@{ MemGb = 6 }): ignored"; $r.Classes[$cn].Remove($mk) } }
        }
    }
    $r.ShapeProblems = $shape
    $disp = Get-DispatcherDefaults
    if ($Config) {
        foreach ($k in $Config.Dispatcher.Keys) { $disp[$k] = $Config.Dispatcher[$k] }
        # the old ranking keys still count for what the project config's Dispatcher does not set itself (a project that has its penalty and split wait in its ranking file)
        $set = @($Config.DispatcherSet)
        if ($r.ContainsKey('DesktopPenalty') -and $set -notcontains 'Penalty') { $disp.Penalty = $r.DesktopPenalty }
        if ($r.ContainsKey('DesktopWaitMinutes') -and $set -notcontains 'SplitWaitMinutes') { $disp.SplitWaitMinutes = $r.DesktopWaitMinutes }
    }
    else {
        if ($r.ContainsKey('DesktopPenalty')) { $disp.Penalty = $r.DesktopPenalty }
        if ($r.ContainsKey('DesktopWaitMinutes')) { $disp.SplitWaitMinutes = $r.DesktopWaitMinutes }
        if ($r.Dispatcher -is [hashtable]) { foreach ($k in $r.Dispatcher.Keys) { $disp[$k] = $r.Dispatcher[$k] } }
    }
    $r.Dispatcher = $disp
    $r.Classify = @(); $r.Presets = @(); $r.CargoClasses = @{}; $r.Cargo = @{}; $r.Toolchain = ''; $r.Hooks = @{}; $r.ProjectName = ''; $r.NeedKey = @{}
    if ($Config) {
        $r.Classify = @($Config.Classify); $r.Presets = @($Config.Presets); $r.CargoClasses = $Config.CargoClasses; $r.Cargo = $Config.Cargo
        if ($Config.NeedKey -is [hashtable]) { $r.NeedKey = $Config.NeedKey }
        $r.Toolchain = "$($Config.Toolchain)"; $r.ProjectName = "$($Config.Name)"
        if ($Config.Hooks) { $r.Hooks = Import-ProjectHooks $Config.Hooks }
    }
    $r.FileKeys = $fileKeys
    $r
}
# The ranking with its `os:<os>` entries turned into one entry per machine, so every function below finds an entry by the machine's name: a class entry named
# after a machine wins, else the class's `os:<that machine's Os>` entry (a copy). The dispatcher takes a class only through an entry of its own name. A machine
# whose `Classes` list does not name the class loses its entry. $Machines: the machine objects of Get-MachinesConfig (disabled and invalid ones too: they are
# only absent for placement, not for the table). Returns a copy; the argument is not changed.
function Expand-RankingForMachines($Ranking, [object[]]$Machines) {
    $out = @{}; foreach ($k in $Ranking.Keys) { $out[$k] = $Ranking[$k] }
    $disp = Get-DispatcherName $Ranking
    $classes = @{}; $origin = @{}      # $origin[class][machine] = 'os:<os>' for an entry copied from the class's os entry (the key a refusal names)
    foreach ($cn in $Ranking.Classes.Keys) {
        $tbl = $Ranking.Classes[$cn]; $new = @{}; $origin[$cn] = @{}
        if ($tbl -isnot [hashtable]) { $classes[$cn] = $new; continue }
        foreach ($k in $tbl.Keys) { if ("$k" -notlike 'os:*') { $new[$k] = $tbl[$k] } }
        foreach ($m in @($Machines | Where-Object { $_ })) {
            $n = "$($m.Name)"; $os = "$(Get-MachineProp $m 'Os')"
            if ($n -eq $disp -or -not $os -or $new.ContainsKey($n)) { continue }
            $e = $tbl["os:$os"]
            if ($e -is [hashtable]) { $new[$n] = @{} + $e; $origin[$cn][$n] = "os:$os" }
        }
        foreach ($m in @($Machines | Where-Object { $_ })) {
            $n = "$($m.Name)"; $allow = Get-MachineClassList $m
            if ($n -ne $disp -and $allow.Count -and $allow -notcontains $cn) { $new.Remove($n); $origin[$cn].Remove($n) }
        }
        $classes[$cn] = $new
    }
    $out.Classes = $classes; $out.EntryOrigin = $origin
    $out
}
# The class names a machine's Classes key allows (an empty list: every class). A hand-made machine object may have none.
function Get-MachineClassList($m) { @(Get-MachineProp $m 'Classes' | Where-Object { $_ } | ForEach-Object { "$_" }) }
# Warnings about the ranking against the machines that exist (shown by -Status): a class entry that names a machine that is not configured (it is ignored), a Jobs.Learn value that
# is no valid number or boolean (the default applies).
# A key of the ranking that nothing reads is a typo: named, once per place (the entries of an `os:` class entry are copied per machine, so a class names a misspelled entry key once).
# The top level is checked against the keys of the file (Import-Ranking records them in FileKeys), then the keys of Free, Jobs (Default, Heavy, Learn), Limit, each Needs entry and each class entry.
# `Project` is the section for a project's own keys: nothing in it is checked.
function Get-RankingKeyWarnings($Ranking) {
    $w = @()
    if ($Ranking -isnot [hashtable]) { return $w }
    $unknown = { param($keys, $known) @($keys | Where-Object { $known -notcontains "$_" } | Sort-Object { "$_" }) }
    $top = if ($Ranking.ContainsKey('FileKeys')) { @($Ranking.FileKeys) } else { @($Ranking.Keys | Where-Object { $script:RankingAddedKeys -notcontains "$_" }) }
    foreach ($k in (& $unknown $top $script:RankingFileKeys)) { $w += "ranking: $k is not a known key (a typo? a project's own keys go under Project)" }
    foreach ($s in 'Free', 'Jobs', 'Limit') {
        if ($Ranking[$s] -is [hashtable]) { foreach ($k in (& $unknown $Ranking[$s].Keys $script:RankingSubKeys[$s])) { $w += "ranking: $s.$k is not a known key (a typo?)" } }
    }
    if ($Ranking.Jobs -is [hashtable]) {
        foreach ($s in 'Default', 'Heavy') {
            if ($Ranking.Jobs[$s] -is [hashtable]) { foreach ($k in (& $unknown $Ranking.Jobs[$s].Keys $script:RankingSubKeys["Jobs.$s"])) { $w += "ranking: Jobs.$s.$k is not a known key (a typo?)" } }
        }
        if ($Ranking.Jobs.Learn -is [hashtable]) { foreach ($k in (& $unknown $Ranking.Jobs.Learn.Keys @((Read-LearnConfig $null).Config.Keys))) { $w += "ranking: Jobs.Learn.$k is not a known key (a typo?)" } }
    }
    if ($Ranking.Needs -is [hashtable]) {
        foreach ($cn in ($Ranking.Needs.Keys | Sort-Object)) {
            if ($Ranking.Needs[$cn] -is [hashtable]) { foreach ($k in (& $unknown $Ranking.Needs[$cn].Keys $script:RankingSubKeys['Needs'])) { $w += "ranking: Needs.$cn.$k is not a known key (a typo?)" } }
        }
    }
    if ($Ranking.Classes -is [hashtable]) {
        foreach ($cn in ($Ranking.Classes.Keys | Sort-Object)) {
            $tbl = $Ranking.Classes[$cn]
            if ($tbl -isnot [hashtable]) { continue }
            $seen = @{}
            foreach ($mk in ($tbl.Keys | Sort-Object)) {
                if ($tbl[$mk] -isnot [hashtable]) { continue }
                foreach ($k in (& $unknown $tbl[$mk].Keys $script:RankingSubKeys['Classes'])) { if (-not $seen.ContainsKey("$k")) { $seen["$k"] = $true; $w += "ranking: class $cn has an entry key $k that is not known (a typo? an entry takes $($script:RankingSubKeys['Classes'] -join ', '))" } }
            }
        }
    }
    $w
}
# Jobs.Learn.Window and MaxAgeDays: past a sane size they are capped (Read-LearnConfig), and the needs store keeps only NeedKey.Window runs and NeedKey.MaxAgeDays days of each key, so an
# estimate that asks for more than the store keeps never gets it. Named here; the values are read from the ranking itself (the cap is not applied to them).
function Get-LearnKnobWarnings($Ranking) {
    $w = @()
    if ($Ranking -isnot [hashtable] -or $Ranking.Jobs -isnot [hashtable] -or $Ranking.Jobs.Learn -isnot [hashtable]) { return $w }
    $l = $Ranking.Jobs.Learn
    $nk = if ($Ranking.NeedKey -is [hashtable]) { $Ranking.NeedKey } else { @{} }
    foreach ($spec in @(@('Window', 1000, 10), @('MaxAgeDays', 3650, 30))) {
        $k = $spec[0]; $v = ConvertTo-OptionalNumber $l[$k]
        if ($null -eq $v) { continue }
        if ($v -gt $spec[1]) { $w += "ranking: Jobs.Learn.$k = $($l[$k]) is over $($spec[1]): the queue reads no more than $($spec[1])" }
        $kept = ConvertTo-OptionalNumber $nk[$k]; if ($null -eq $kept) { $kept = $spec[2] }
        if ($v -le $spec[1] -and $v -gt $kept) { $w += "ranking: Jobs.Learn.$k = $($l[$k]) asks for more than the needs store keeps (NeedKey.$k = $kept in the project config): raise NeedKey.$k or lower this" }
    }
    $w
}
# A number of the ranking that is written as text or is no finite number (`'2m'`, `'6GB'`, `'x'`): the queue reads its default instead and never throws on it (ConvertTo-NumberOrDefault); the warning
# names the key, the value and the default, so the typo is found. A number written as text that parses (`'30'`) is a number. (Jobs.Learn, Threads and Share have their own warnings.)
function Get-RankingNumberWarnings($Ranking) {
    $w = @()
    if ($Ranking -isnot [hashtable]) { return $w }
    $bad = { param($path, $v, $dflt) if ($null -ne $v) { $d = ConvertTo-OptionalNumber $v; if ($null -eq $d -or [double]::IsNaN($d) -or [double]::IsInfinity($d)) { "ranking: $path = '$v' is not a number: the default ($dflt) applies" } } }
    foreach ($spec in @(@('Free', 'MinFreeGb', '20'), @('Free', 'MinFreeMemGb', '8'), @('Free', 'OsUseGb', '1'), @('Free', 'ProbeSeconds', '30'), @('Free', 'ExclusiveCpuIdle', '30'), @('Free', 'ExclusiveQuietSeconds', '600'), @('Free', 'ExclusiveBackoffSeconds', '1800'),
            @('Jobs', 'HoldSeconds', '120'), @('Jobs', 'RampSeconds', '120'), @('Jobs', 'ThreadOvercommit', '1'), @('Jobs', 'MemOvercommit', '1'), @('Jobs', 'ShortJobSeconds', '120'), @('Jobs', 'JumpBudgetSeconds', '300'), @('Jobs', 'BlockedSeconds', '1800'), @('Jobs', 'MaxWaitSeconds', '21600'),
            @('Limit', 'Factor', '3'), @('Limit', 'PlusSeconds', '120'), @('Limit', 'ColdFactor', '2'))) {
        $sec = $Ranking[$spec[0]]
        if ($sec -is [hashtable]) { $w += @(& $bad "$($spec[0]).$($spec[1])" $sec[$spec[1]] $spec[2]) }
    }
    $w += @(& $bad 'FallbackSeconds' $Ranking.FallbackSeconds '180')
    # a free-space floor below 0 is no floor (it would admit a full disk), and one over 1e9 (MinFreeMemGb: 1e6) is read as none: the default applies (Get-MachineMinFreeGb, Get-MachineCapacity)
    if ($Ranking.Free -is [hashtable]) {
        foreach ($spec in @(@('MinFreeGb', '20', 1e9, '1e9'), @('MinFreeMemGb', '8', 1e6, '1e6'))) {
            $v = ConvertTo-OptionalNumber $Ranking.Free[$spec[0]]
            if ($null -eq $v -or [double]::IsNaN($v) -or [double]::IsInfinity($v)) { continue }      # (not a number: the loop above names it)
            if ($v -lt 0) { $w += "ranking: Free.$($spec[0]) = '$($Ranking.Free[$spec[0]])' is below 0: the default ($($spec[1])) applies" }
            elseif ($v -gt $spec[2]) { $w += "ranking: Free.$($spec[0]) = '$($Ranking.Free[$spec[0]])' is over $($spec[3]): the default ($($spec[1])) applies" }
        }
        # the OS margin of an empty machine's room (Get-OsUseGb): above 0 and at most 1e3, else the default
        $v = ConvertTo-OptionalNumber $Ranking.Free.OsUseGb
        if ($null -ne $v -and -not [double]::IsNaN($v) -and -not [double]::IsInfinity($v) -and ($v -le 0 -or $v -gt 1e3)) { $w += "ranking: Free.OsUseGb = '$($Ranking.Free.OsUseGb)' is 0 or less, or over 1e3: the default (1) applies" }
    }
    # the duty cycle of an exclusive class (Get-ExclusiveQuietSeconds, Get-ExclusiveBackoffSeconds): out of range = the default; 0 for the CPU limit would make every exclusive class wait for ever
    if ($Ranking.Free -is [hashtable]) {
        $f = $Ranking.Free
        $v = ConvertTo-OptionalNumber $f.ExclusiveCpuIdle
        if ($null -ne $v -and -not [double]::IsNaN($v) -and $v -le 0) { $w += "ranking: Free.ExclusiveCpuIdle = '$($f.ExclusiveCpuIdle)' is 0 or less: no CPU reading is under it, so every exclusive class would wait for ever (the default, 30, applies; 101 or more turns the rule off)" }
        foreach ($spec in @(@('ExclusiveQuietSeconds', 30, 600), @('ExclusiveBackoffSeconds', 60, 1800))) {
            $v = ConvertTo-OptionalNumber $f[$spec[0]]
            if ($null -ne $v -and -not [double]::IsNaN($v) -and -not [double]::IsInfinity($v) -and ($v -lt $spec[1] -or $v -gt 86400)) { $w += "ranking: Free.$($spec[0]) = '$($f[$spec[0]])' is out of range ($($spec[1]) to 86400): the default ($($spec[2])) applies" }
        }
        foreach ($k in 'IdleCpuTrustSeconds', 'SettleSeconds') { if ($f.ContainsKey($k)) { $w += "ranking: Free.$k is ignored (an exclusive class holds a drained machine for Free.ExclusiveQuietSeconds, then backs off for Free.ExclusiveBackoffSeconds): remove it" } }
    }
    # the memory overcommit (Get-MemOvercommit): 1 to 3
    if ($Ranking.Jobs -is [hashtable]) {
        $v = ConvertTo-OptionalNumber $Ranking.Jobs.MemOvercommit
        if ($null -ne $v -and -not [double]::IsNaN($v) -and -not [double]::IsInfinity($v)) {
            if ($v -lt 1) { $w += "ranking: Jobs.MemOvercommit = '$($Ranking.Jobs.MemOvercommit)' is under 1: the default (1) applies" }
            elseif ($v -gt 3) { $w += "ranking: Jobs.MemOvercommit = '$($Ranking.Jobs.MemOvercommit)' is over 3: 3 applies" }
        }
    }
    # the dispatcher's numbers (Penalty and SplitWaitMinutes, or the old DesktopPenalty and DesktopWaitMinutes) and the numbers of a class entry that go to the runner
    if ($Ranking.Dispatcher -is [hashtable]) {
        foreach ($k in @(@('Penalty', 'DesktopPenalty'), @('SplitWaitMinutes', 'DesktopWaitMinutes'))) {
            # (Import-Ranking copies the old DesktopPenalty / DesktopWaitMinutes into the Dispatcher section: one warning, naming the key the file has)
            $old = $Ranking.ContainsKey($k[1]) -and "$($Ranking[$k[1]])" -eq "$($Ranking.Dispatcher[$k[0]])"
            $w += @(& $bad $(if ($old) { $k[1] } else { "Dispatcher.$($k[0])" }) $Ranking.Dispatcher[$k[0]] '60')
        }
    }
    else { foreach ($k in 'DesktopPenalty', 'DesktopWaitMinutes') { $w += @(& $bad $k $Ranking[$k] '60') } }
    if ($Ranking.Free -is [hashtable] -and $Ranking.Free.KeepFreeGb -is [hashtable]) { foreach ($os in ($Ranking.Free.KeepFreeGb.Keys | Sort-Object { "$_" })) {
        $osDef = Format-MemGb (Get-OsKeepFreeDefault "$os")      # (what Get-MachineKeepFree reads for it)
        $kv = $Ranking.Free.KeepFreeGb[$os]; $w += @(& $bad "Free.KeepFreeGb.$os" $kv $osDef)
        $d = ConvertTo-OptionalNumber $kv
        if ($null -ne $d -and -not [double]::IsNaN($d) -and -not [double]::IsInfinity($d) -and ($d -lt 0 -or $d -gt 1e6)) { $w += "ranking: Free.KeepFreeGb.$os = '$kv' is below 0, or over 1e6: the default ($osDef) applies" }
    } }
    # what an idle OS uses (Get-OsIdleGb): above 0 and at most 1e3 per OS, else the OS's default
    if ($Ranking.Free -is [hashtable] -and $Ranking.Free.OsIdleGb -is [hashtable]) { foreach ($os in ($Ranking.Free.OsIdleGb.Keys | Sort-Object { "$_" })) {
        $osDef = Format-MemGb (Get-OsIdleDefault "$os")
        $iv = $Ranking.Free.OsIdleGb[$os]; $w += @(& $bad "Free.OsIdleGb.$os" $iv $osDef)
        $d = ConvertTo-OptionalNumber $iv
        if ($null -ne $d -and -not [double]::IsNaN($d) -and -not [double]::IsInfinity($d) -and ($d -le 0 -or $d -gt 1e3)) { $w += "ranking: Free.OsIdleGb.$os = '$iv' is 0 or less, or over 1e3: the default ($osDef) applies" }
    } }
    # a memory need that is 0 or less (or over 1e6) is no need: the default applies (Get-DefaultJobGb, ConvertTo-MemNeedGb); a 0 or a negative one would let any job in
    $badGb = { param($path, $v, $dflt) $d = ConvertTo-OptionalNumber $v; if ($null -ne $d -and -not [double]::IsNaN($d) -and -not [double]::IsInfinity($d) -and ($d -le 0 -or $d -gt 1e6)) { "ranking: $path = '$v' is 0 or less, or over 1e6: the default ($dflt) applies" } }
    if ($Ranking.Jobs -is [hashtable]) {
        if ($Ranking.Jobs.Default -is [hashtable]) { $w += @(& $bad 'Jobs.Default.MemGb' $Ranking.Jobs.Default.MemGb '6'); $w += @(& $badGb 'Jobs.Default.MemGb' $Ranking.Jobs.Default.MemGb '6') }
        if ($Ranking.Jobs.Heavy -is [hashtable]) { foreach ($k in 'MemGb', 'Threads') { $w += @(& $bad "Jobs.Heavy.$k" $Ranking.Jobs.Heavy[$k] $(if ($k -eq 'MemGb') { '8' } else { '4' })) } }
    }
    if ($Ranking.Needs -is [hashtable]) {
        foreach ($cn in ($Ranking.Needs.Keys | Sort-Object { "$_" })) {
            if ($Ranking.Needs[$cn] -is [hashtable]) {
                foreach ($k in 'MemGb', 'MaxWaitSeconds') { $w += @(& $bad "Needs.$cn.$k" $Ranking.Needs[$cn][$k] $(if ($k -eq 'MemGb') { 'Jobs.Default.MemGb' } else { 'Jobs.MaxWaitSeconds' })) }
                $w += @(& $badGb "Needs.$cn.MemGb" $Ranking.Needs[$cn]['MemGb'] 'Jobs.Default.MemGb')
                if ($Ranking.Needs[$cn].ContainsKey('Exclusive')) { $fw = Get-RankingFlagWarning "Needs.$cn.Exclusive" $Ranking.Needs[$cn].Exclusive; if ($fw) { $w += $fw } }
            }
        }
    }
    if ($Ranking.Classes -is [hashtable]) {
        foreach ($cn in ($Ranking.Classes.Keys | Sort-Object { "$_" })) {
            $tbl = $Ranking.Classes[$cn]
            if ($tbl -isnot [hashtable]) { continue }
            foreach ($mk in ($tbl.Keys | Sort-Object { "$_" })) {
                if ($tbl[$mk] -isnot [hashtable]) { continue }
                foreach ($k in @(@('Run', '300'), @('Sync', '0'), @('Cold', '0'), @('MemGb', 'the class need'), @('NoProgress', '0, the runner''s 300 s'), @('Lost', '0, the runner''s 60 s'))) { $w += @(& $bad "Classes.$cn.$mk.$($k[0])" $tbl[$mk][$k[0]] $k[1]) }
                $w += @(& $badGb "Classes.$cn.$mk.MemGb" $tbl[$mk]['MemGb'] 'the class need')
                foreach ($k in 'Interactive', 'Split', 'Fallback', 'Overflow') { if ($tbl[$mk].ContainsKey($k)) { $fw = Get-RankingFlagWarning "Classes.$cn.$mk.$k" $tbl[$mk][$k]; if ($fw) { $w += $fw } } }
            }
        }
    }
    $w
}
# Jobs.Prune = @{ Auto = $true; EveryHours = 24 }: the automatic disk cleanup after a job (lib/job-prune.ps1). Auto is a ranking flag; EveryHours a number of 1 or more, else the default.
$script:PruneEveryHoursDefault = 24
function Get-PruneConfig($Ranking) {
    $p = @{}
    if ($Ranking -is [hashtable] -and $Ranking.Jobs -is [hashtable] -and $Ranking.Jobs.ContainsKey('Prune')) {
        $pv = $Ranking.Jobs.Prune
        if ($pv -is [hashtable]) { $p = $pv }
        elseif (-not ($pv -is [bool] -and $pv)) { return @{ Auto = $false; EveryHours = [double]$script:PruneEveryHoursDefault } }      # (a ranking Import-Ranking did not see: the same rule, any value that is no table and not $true is off)
    }
    $auto = if ($p.ContainsKey('Auto')) { ConvertTo-RankingFlag $p.Auto } else { $true }
    $h = ConvertTo-OptionalNumber $p.EveryHours
    if ($null -eq $h -or [double]::IsNaN($h) -or [double]::IsInfinity($h) -or $h -lt 1) { $h = $script:PruneEveryHoursDefault }
    @{ Auto = [bool]$auto; EveryHours = [double]$h }
}
# Warnings of a Jobs.Prune that is written wrong (a Jobs.Prune that is no table is in Import-Ranking's ShapeProblems).
function Get-PruneConfigWarnings($Ranking) {
    $w = @()
    if ($Ranking -isnot [hashtable] -or $Ranking.Jobs -isnot [hashtable] -or $Ranking.Jobs.Prune -isnot [hashtable]) { return $w }
    $p = $Ranking.Jobs.Prune
    foreach ($k in @($p.Keys | Where-Object { @('Auto', 'EveryHours') -notcontains "$_" } | Sort-Object { "$_" })) { $w += "ranking: Jobs.Prune.$k is not a known key (a typo? Jobs.Prune takes Auto and EveryHours)" }
    if ($p.ContainsKey('Auto')) {
        if ($null -eq $p.Auto) { $w += 'ranking: Jobs.Prune.Auto = $null counts as false: the automatic prune is off (write $true or $false)' }
        else { $fw = Get-RankingFlagWarning 'Jobs.Prune.Auto' $p.Auto; if ($fw) { $w += $fw } }
    }
    if ($p.ContainsKey('EveryHours')) {
        $h = ConvertTo-OptionalNumber $p.EveryHours
        if ($null -eq $h -or [double]::IsNaN($h) -or [double]::IsInfinity($h) -or $h -lt 1) { $w += "ranking: Jobs.Prune.EveryHours = '$($p.EveryHours)' is not a number of 1 or more: the default ($($script:PruneEveryHoursDefault)) applies" }
    }
    $w
}
function Get-RankingWarnings($Ranking, [object[]]$Machines, $Probes = $null) {      # ($Probes: the cached probe of each machine by name, for its MemTotalGb when the file has no MemGb)
    $known = @($Machines | Where-Object { $_ } | ForEach-Object { "$($_.Name)" }) + @(Get-DispatcherName $Ranking)
    $w = @((Read-LearnConfig $Ranking).Problems)
    if ($Ranking -is [hashtable] -and $Ranking.ShapeProblems) { $w += @($Ranking.ShapeProblems) }
    $w += @(Get-LearnKnobWarnings $Ranking)
    $w += @(Get-PruneConfigWarnings $Ranking)      # (lib/job-prune.ps1: Jobs.Prune)
    $w += @(Get-RankingKeyWarnings $Ranking)
    $w += @(Get-RankingNumberWarnings $Ranking)
    foreach ($mm in @($Machines | Where-Object { $_ })) {
        # (a MinFreeGb below 0 makes the machine invalid: Test-MachineConfig says so; one over 1e9 is read as none)
        $v = ConvertTo-OptionalNumber (Get-MachineProp $mm 'MinFreeGb')
        if ($null -ne $v -and -not [double]::IsNaN($v) -and -not [double]::IsInfinity($v) -and $v -gt 1e9) { $w += "machine $($mm.Name): MinFreeGb = '$(Get-MachineProp $mm 'MinFreeGb')' is over 1e9: the ranking's Free.MinFreeGb applies" }
        # a reserve over 1e6 is read as none (the OS default applies); a reserve over 6 that leaves the machine under Jobs.Default.MemGb (from the file's KeepFreeGb or Free.KeepFreeGb.<os>) is replaced by
        # Free.KeepFreeGb.<os>, else the OS default; and where the reserve actually used still leaves under Jobs.Default.MemGb, whatever its origin, no default-size job fits: said, with the refusal
        $kv = ConvertTo-OptionalNumber (Get-MachineProp $mm 'KeepFreeGb')
        if ($null -ne $kv -and -not [double]::IsNaN($kv) -and -not [double]::IsInfinity($kv) -and $kv -gt 1e6) { $w += "machine $($mm.Name): KeepFreeGb = '$(Get-MachineProp $mm 'KeepFreeGb')' is over 1e6: the default applies" }
        if (Test-NoResourceModel $mm) { continue }
        $pr = if ($Probes -is [hashtable]) { $Probes["$($mm.Name)"] } else { $null }
        $memG = Get-MachineMemGb $pr $mm
        foreach ($note in @(Get-MachineMemoryNotes $memG $mm $Ranking)) { $w += "machine $($mm.Name): $note" }      # (the reserve note, and no room left: lib/machines.ps1)
    }
    # a machine's Classes list names a class the ranking lacks (a typo takes the machine out of every class)
    if ($Ranking.Classes -is [hashtable] -and $Ranking.Classes.Count) { $w += @(Get-MachineClassWarnings $Machines @($Ranking.Classes.Keys | ForEach-Object { "$_" })) }
    # Free.CpuIdle was a gate that refused a machine whose CPU was over it while none of our jobs ran there; it is gone for jobs that share a machine (the thread room subtracts foreign load, CpuFullPct stops a saturated machine); a job that needs the whole machine has Free.ExclusiveCpuIdle
    if ($Ranking.Free -is [hashtable] -and $Ranking.Free.ContainsKey('CpuIdle')) { $w += "ranking: Free.CpuIdle is ignored (a machine's foreign load is taken off its thread room, and Jobs.Learn.CpuFullPct stops a saturated one; an exclusive job has Free.ExclusiveCpuIdle): remove it" }
    foreach ($cn in ($Ranking.Classes.Keys | Sort-Object)) {
        $tbl = $Ranking.Classes[$cn]
        if ($tbl -isnot [hashtable]) { continue }
        foreach ($k in ($tbl.Keys | Sort-Object)) { if ("$k" -notlike 'os:*' -and $known -notcontains "$k") { $w += "ranking: class $cn names the machine $k, which is not configured: ignored" } }
        # an Env name that belongs to the runner (JOB_*, MQ_*): `mq remote` refuses the run with it, so the entry cannot work
        foreach ($k in ($tbl.Keys | Sort-Object)) {
            if ($tbl[$k] -is [hashtable] -and $tbl[$k].Env -is [hashtable]) { foreach ($en in ($tbl[$k].Env.Keys | Sort-Object)) { if (Test-ReservedEnvName "$en") { $w += "ranking: class $cn, entry ${k}: Env '$en' starts with JOB_ or MQ_ (the runner's own names): every run of it is refused (rename it)" } } }
        }
    }
    # a Threads or Share that is no number (Jobs.Default, a Needs entry, a class's machine entry) is ignored by the thread setting: named here
    $places = @()
    if ($Ranking.Jobs -and $Ranking.Jobs.Default -is [hashtable]) { $places += ,@('Jobs.Default', $Ranking.Jobs.Default) }
    if ($Ranking.Needs -is [hashtable]) { foreach ($cn in ($Ranking.Needs.Keys | Sort-Object)) { if ($Ranking.Needs[$cn] -is [hashtable]) { $places += ,@("Needs.$cn", $Ranking.Needs[$cn]) } } }
    foreach ($cn in ($Ranking.Classes.Keys | Sort-Object)) { if ($Ranking.Classes[$cn] -is [hashtable]) { foreach ($k in ($Ranking.Classes[$cn].Keys | Sort-Object)) { if ($Ranking.Classes[$cn][$k] -is [hashtable]) { $places += ,@("Classes.$cn.$k", $Ranking.Classes[$cn][$k]) } } } }
    foreach ($p in $places) {
        foreach ($k in 'Threads', 'Share') {
            if ($p[1].ContainsKey($k) -and $null -ne $p[1][$k] -and $null -eq (ConvertTo-ThreadNumber $p[1][$k])) { $w += "ranking: $($p[0]).$k = '$($p[1][$k])' is not a number: ignored (the thread setting below it, else Jobs.Default, applies)" }
        }
    }
    # With the cargo preset the thread count a job reserves is also the one it is GRANTED (CARGO_BUILD_JOBS, RUST_TEST_THREADS): a class with no Needs entry (and no thread setting of its own
    # in a machine entry) gets Jobs.Default's, 2 threads unless the ranking says otherwise.
    if (Test-PresetOn $Ranking 'cargo') {
        $dt = Get-DefaultThreadSpec $Ranking
        $what = if ($null -ne $dt.Threads) { "$([int][Math]::Floor([double]$dt.Threads + 1e-9)) threads" } else { "Share $($dt.Share) of the CPUs" }
        # the machines with no resource model (the dispatcher): a job there reserves nothing and is granted nothing (Get-JobNeed gives Grant 0), so a class that lists only those has no thread count to warn about
        $noModel = @(Get-DispatcherName $Ranking) + @($Machines | Where-Object { $_ -and (Test-NoResourceModel $_) } | ForEach-Object { "$($_.Name)" })
        foreach ($cn in ($Ranking.Classes.Keys | Sort-Object)) {
            if ($Ranking.Needs -is [hashtable] -and $Ranking.Needs.ContainsKey($cn)) { continue }
            if ($Ranking.Classes[$cn] -is [hashtable] -and $Ranking.Classes[$cn].Count -gt 0 -and @($Ranking.Classes[$cn].Keys | Where-Object { $noModel -notcontains "$_" }).Count -eq 0) { continue }
            $own = $false
            if ($Ranking.Classes[$cn] -is [hashtable]) { foreach ($e in $Ranking.Classes[$cn].Values) { if ($e -is [hashtable] -and ($null -ne (ConvertTo-ThreadNumber $e.Threads) -or $null -ne (ConvertTo-ThreadNumber $e.Share))) { $own = $true } } }
            if (-not $own) { $w += "ranking: class $cn has no Needs entry: it reserves and is granted Jobs.Default ($what)" }
        }
    }
    $w
}

# ---- hooks: the project's functions (lib/config.ps1 gives the file) ----
# The hook file defines any of these functions (examples/hooks.example.ps1):
#   Get-ProjectJobClass($Command)                                      -> $null (pass), or @{ Class; Reason; Warning; Force } (a Class decides; only a Warning is added to the class the rules decide)
#   Convert-ProjectCommand($Command, $Machine, $Class, $Context)     -> $null (unchanged) or the new command; $Context = @{ Owner; Fake }; runs for every machine, the dispatcher included, before the core's own changes
#   Test-DispatcherAdmission($Ticket, $Fresh)                          -> $true to admit; a reason text (or $false) to refuse; asked fresh under the dispatcher's admission lock and just before the run
$script:HookNames = @('Get-ProjectJobClass', 'Convert-ProjectCommand', 'Test-DispatcherAdmission')
$script:HookHelpers = @()     # the other functions of the hooks file, put in the script scope by Import-ProjectHooks
# The hook functions of $Path as a table name -> script block. Only a function the file itself defines counts (a function of the same name from elsewhere does not).
function Import-ProjectHooks([string]$Path) {
    $hooks = @{}
    if (-not $Path) { return $hooks }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "hooks file $Path not found" }
    $tokens = $null; $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errs)
    if ($errs -and $errs.Count) { throw "hooks file $(Split-Path -Leaf $Path) does not parse: $($errs[0].Message)" }
    $defined = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
    # a function the file defines that the core already has is an error: a helper that shares a core function's name would replace it for the core, or be replaced by it
    # later, and no hook could tell which one it calls (the helpers of an earlier hooks file in this process are ours to replace)
    foreach ($n in $defined) {
        if ((Test-Path -LiteralPath "function:$n") -and $script:HookHelpers -notcontains $n) { throw "hooks file $(Split-Path -Leaf $Path) defines $n, which machine-queue already has: rename it" }
    }
    . $Path
    foreach ($n in $script:HookNames) {
        if ($defined -notcontains $n) { continue }
        $f = Get-Item -LiteralPath "function:$n" -ErrorAction SilentlyContinue
        if ($f) { $hooks[$n] = $f.ScriptBlock }
    }
    # The file's other functions are the hooks' helpers. They were defined in this function's scope, which ends with it: a hook called later would not find them. Put them in the
    # script scope (the scope of the code that calls the hooks).
    foreach ($n in $defined) {
        $f = Get-Item -LiteralPath "function:$n" -ErrorAction SilentlyContinue
        if ($f) { Set-Item -Path "function:script:$n" -Value $f.ScriptBlock; if ($script:HookHelpers -notcontains $n) { $script:HookHelpers += $n } }
    }
    $hooks
}
function Get-ProjectHook($Ranking, [string]$Name) {
    if ($Ranking -is [hashtable] -and $Ranking.Hooks -is [hashtable] -and $Ranking.Hooks.ContainsKey($Name)) { $Ranking.Hooks[$Name] } else { $null }
}
# Calls the project's hook $Name with $HookArgs in a runspace of its own and waits at most $script:HookTimeoutSec (10) seconds: a hook that hangs (a share, a lock, a
# prompt) must not hold the queue, least of all under an admission lock. The hooks file is dot-sourced into that runspace first (its own helper functions are there; a
# runspace for a file is kept between calls, so script variables of the file keep their values; each call starts in the caller's current folder), a hook with no file (a hand-made table) runs from its text.
# A timeout throws "timed out after N s" (the callers count a throw as a refusal or an error) and the stuck runspace is dropped; an error the hook throws is thrown again.
# A call that a stop cannot end stays in its runspace (one per hook, $script:HookStuck): until it ends the hook's calls answer "timed out" at once and start no runspace.
$script:HookTimeoutSec = 10
$script:HookRunspaces = @{}
$script:HookFileDefines = @{}
$script:HookStuck = @{}     # hook key -> the timed-out call (@{ Ps; Rs; Ar }) that may still run: at most one runspace is left behind per hook
function Invoke-ProjectHook($Ranking, [string]$Name, [object[]]$HookArgs = @()) {
    $hook = Get-ProjectHook $Ranking $Name
    if (-not $hook) { return $null }
    # a hook that is a function of a hooks file: the file is what the runspace loads (a lambda of a test or a caller is no function of any file, whatever file it was written in)
    $file = ''
    try { $file = "$($hook.File)" } catch { }
    if ($file -and -not (Test-Path -LiteralPath $file -PathType Leaf)) { $file = '' }
    if ($file) {
        $key = "$file|$Name"
        if (-not $script:HookFileDefines.ContainsKey($key)) {
            $tok = $null; $err = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tok, [ref]$err)
            $script:HookFileDefines[$key] = [bool]@($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true)).Count
        }
        if (-not $script:HookFileDefines[$key]) { $file = '' }
    }
    # A call of this hook that timed out may still be stuck in its runspace (a thread that cannot be stopped): while it is, every call answers "timed out" at once with no new
    # runspace (each one would leave another stuck thread and its memory behind); once it has ended, its runspace is released and the hook runs again.
    $stuckKey = if ($file) { "$file|$Name" } else { "text|$Name|$($hook.ToString())" }
    if ($script:HookStuck.ContainsKey($stuckKey)) {
        $st = $script:HookStuck[$stuckKey]
        if (-not $st.Ar.IsCompleted) { throw "timed out after $($script:HookTimeoutSec) s (the previous call of the hook is still running)" }
        $script:HookStuck.Remove($stuckKey)
        try { $st.Ps.Dispose() } catch { }
        try { $st.Rs.Dispose() } catch { }
    }
    $rs = $null
    if ($file -and $script:HookRunspaces.ContainsKey($file)) { $rs = $script:HookRunspaces[$file] }
    if (-not $rs) {
        $rs = [runspacefactory]::CreateRunspace(); $rs.Open()
        if ($file) {
            $init = [powershell]::Create(); $init.Runspace = $rs
            # the runspace has none of the core's functions: the ones a hook may call (docs/scheduler.md "Hooks": the cargo preset, Get-LeafName, Get-JobsDir) are loaded before the file
            try { [void]$init.AddScript({ param($__mqLib, $__mqHookFile) . (Join-Path $__mqLib 'config.ps1'); . (Join-Path $__mqLib 'presets\cargo.ps1'); . $__mqHookFile; Remove-Variable __mqHookFile, __mqLib }).AddArgument($PSScriptRoot).AddArgument($file); [void]$init.Invoke() } finally { $init.Dispose() }
            $script:HookRunspaces[$file] = $rs
        }
    }
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    $done = $false
    try {
        # (the wrapper runs in a local scope with names no hooks file uses: a hosted runspace's script scope is its global scope, and a plain `$n` here would be the hooks file's `$script:n`)
        # An error is an error: with 'Stop' a command a hook cannot find (or any error it does not catch) ends the call with its message; a hook that wrote a non-terminating error
        # anyway (HadErrors, below) fails as well, instead of giving whatever it had output so far (nothing = $null = "no opinion").
        # The process folder ([Environment]::CurrentDirectory, one for the whole process) is set to the caller's for the hook; the caller's own value is put back below, whatever the hook did to it.
        [void]$ps.AddScript({ param($__mqName, $__mqText, $__mqArgs, $__mqLoc) $ErrorActionPreference = 'Stop'; try { Set-Location -LiteralPath $__mqLoc -ErrorAction Stop; [Environment]::CurrentDirectory = $__mqLoc } catch { }; if (Test-Path -LiteralPath "function:$__mqName") { & $__mqName @__mqArgs } else { & ([scriptblock]::Create($__mqText)) @__mqArgs } }, $true).AddArgument($(if ($file) { $Name } else { '-' })).AddArgument($hook.ToString()).AddArgument($HookArgs).AddArgument((Get-Location).ProviderPath)
        $savedDir = [Environment]::CurrentDirectory
        $ar = $ps.BeginInvoke()
        if (-not $ar.AsyncWaitHandle.WaitOne([int]($script:HookTimeoutSec * 1000))) {
            # stuck: stop it without waiting for it, and never use that runspace again
            if ($file) { $script:HookRunspaces.Remove($file) }
            try { [void]$ps.BeginStop($null, $null); $rs.CloseAsync() } catch { }
            # a hook that a stop reaches (Start-Sleep, a cmdlet) ends within a moment and leaves nothing; one that a stop cannot reach (a .NET call, a blocked read) is remembered
            # so that its next calls do not start a runspace each
            $ended = $false; try { $ended = $ar.AsyncWaitHandle.WaitOne(500) } catch { }
            if ($ended) { try { $ps.Dispose() } catch { }; try { $rs.Dispose() } catch { } } else { $script:HookStuck[$stuckKey] = @{ Ps = $ps; Rs = $rs; Ar = $ar } }
            $ps = $null
            throw "timed out after $($script:HookTimeoutSec) s"
        }
        try { $out = $ps.EndInvoke($ar) } catch { $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }; throw $e.Message }
        if ($ps.HadErrors -and $ps.Streams.Error.Count -gt 0) { throw "$($ps.Streams.Error[0].Exception.Message)" }
        $done = $true
        $vals = @($out | ForEach-Object { if ($_ -is [psobject] -and $null -ne $_.BaseObject) { $_.BaseObject } else { $_ } })
        if ($vals.Count -eq 0) { return $null }
        if ($vals.Count -eq 1) { return $vals[0] }
        $vals
    } finally {
        if ($null -ne $savedDir) { try { [Environment]::CurrentDirectory = $savedDir } catch { } }
        if ($ps) { $ps.Dispose() }
        if (-not $file -and $rs -and $done) { $rs.Dispose() } elseif (-not $file -and $rs) { try { $rs.CloseAsync() } catch { } }
    }
}
function Test-PresetOn($Ranking, [string]$name) { $Ranking -is [hashtable] -and @($Ranking.Presets) -contains $name }

# Arguments as one command-line string for a process started with ProcessStartInfo / Start-Process (Windows PowerShell 5.1 has no ArgumentList list).
function Join-QuotedArgs([string[]]$a) { ($a | ForEach-Object { '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' }) -join ' ' }

# ---- class of a command ----
# The class of a command: @{ Class; Reason; Warning; Force; Source }. Order: the hook Get-ProjectJobClass, then the project's Classify rules in order (first match),
# then the presets (cargo), then the ranking's DefaultClass ('' = the command has no class: the caller needs -Class). Force: the class is not replaced by -Class
# (an Env rule, or a hook that says Force). Source: hook, rule, preset, default, none. Warning: text for the caller to show (a hook's).
function Get-JobClass([string[]]$Command, $Ranking) {
    $cmd = @($Command | ForEach-Object { "$_" })
    $text = $cmd -join ' '
    $mk = { param($c, $why, $warn, $force, $src) [pscustomobject]@{ Class = "$c"; Reason = "$why"; Warning = "$warn"; Force = [bool]$force; Source = $src } }
    $warning = ''
    $hook = Get-ProjectHook $Ranking 'Get-ProjectJobClass'
    if ($hook) {
        try { $h = Invoke-ProjectHook $Ranking 'Get-ProjectJobClass' @(, $cmd) } catch { throw "hook Get-ProjectJobClass failed: $($_.Exception.Message)" }
        if ($h) {
            $hw = "$(Get-Field $h 'Warning')"; if ($hw) { $warning = $hw }
            $hc = "$(Get-Field $h 'Class')"
            if ($hc) { return (& $mk $hc $(if ("$(Get-Field $h 'Reason')") { Get-Field $h 'Reason' } else { 'decided by the project hook' }) $warning ([bool](Get-Field $h 'Force')) 'hook') }
        }
    }
    $rules = @(); if ($Ranking -is [hashtable]) { $rules = @($Ranking.Classify) }
    for ($i = 0; $i -lt $rules.Count; $i++) {
        $rule = $rules[$i]
        if ($rule -isnot [hashtable] -or -not (Test-ClassifyRule $rule $cmd $text)) { continue }
        $why = if ("$($rule.Reason)") { "$($rule.Reason)" } else { "Classify rule $($i + 1)" }
        return (& $mk $rule.Class $why $warning ($rule.ContainsKey('Env')) 'rule')
    }
    if (Test-PresetOn $Ranking 'cargo') {
        $c = Get-CargoJobClass $cmd $Ranking.Cargo $Ranking.CargoClasses
        if ($c) { return (& $mk $c.Class $c.Reason $warning $false 'preset') }
    }
    if ($Ranking -is [hashtable] -and "$($Ranking.DefaultClass)") { return (& $mk $Ranking.DefaultClass 'no rule matched: the default class' $warning $false 'default') }
    & $mk '' 'no rule matched and the ranking has no DefaultClass' $warning $false 'none'
}
# Does one Classify rule match? Every condition the rule has must hold: Match (a regular expression on the whole command, or with Part = 'head' on the words
# before the first ` -- `), Position (wildcard patterns for the first words: word 0 by its file name without .exe; a pattern never matches text inside an argument),
# Env (the name of a variable that is set and not empty in this process).
function Test-ClassifyRule($rule, [string[]]$cmd, [string]$text) {
    if ($rule.ContainsKey('Match')) {
        $subject = if ("$($rule.Part)" -eq 'head') { ($text -split ' -- ', 2)[0] } else { $text }
        if ($subject -notmatch $rule.Match) { return $false }
    }
    if ($rule.ContainsKey('Position')) {
        $pats = @($rule.Position | ForEach-Object { "$_" })
        if (-not $pats.Count -or $cmd.Count -lt $pats.Count) { return $false }
        for ($i = 0; $i -lt $pats.Count; $i++) {
            $w = "$($cmd[$i])"
            if ($i -eq 0) { $w = (Get-LeafName $w) -replace '(?i)\.exe$', '' }
            if ($w -notlike $pats[$i]) { return $false }
        }
    }
    if ($rule.ContainsKey('Env') -and -not [Environment]::GetEnvironmentVariable("$($rule.Env)")) { return $false }
    $true
}
# The class of a job as job-main starts it: the command's (Get-JobClass), replaced by -Class ($ClassArg) unless the command's class is forced (an Env rule or a hook
# said so: a timing run that must be alone on a machine keeps its class whatever -Class says), except a -Class the ranking lists in `Unforced` (the caller who names it
# knows better: a run that needs the desktop must not be moved off it by a variable).
function Resolve-JobInfo([string[]]$Command, $Ranking, [string]$ClassArg = '') {
    $info = Get-JobClass $Command $Ranking
    if (-not $ClassArg) { return $info }
    if ($info.Force -and $info.Class -ne $ClassArg -and @($Ranking.Unforced) -notcontains $ClassArg) {
        return [pscustomobject]@{ Class = $info.Class; Reason = "$($info.Reason) (forced: -Class $ClassArg is ignored)"; Warning = $info.Warning; Force = $true; Source = $info.Source }
    }
    [pscustomobject]@{ Class = $ClassArg; Reason = 'given with -Class'; Warning = $info.Warning; Force = $false; Source = 'arg' }
}

# ---- the command on a machine ----
# The command as machine $m needs it: first the project's hook Convert-ProjectCommand (it runs for every machine, the dispatcher included), then the core's own
# changes: the first word `bash` on a Windows machine becomes that machine's `Bash` key (Git's bash.exe by default: `bash` can be a WSL launcher there), then the
# presets' (cargo: the cross-compile rewrite of Cargo.Cross). $Owner: the caller asked for the dispatcher itself (job -Local); $Fake: the self test's machines.
function Convert-CommandForMachine([string[]]$Command, $m, [string]$Class, [bool]$Owner = $false, [bool]$Fake = $false, $Ranking = $null) {
    $cmd = @($Command | ForEach-Object { "$_" })
    $hook = Get-ProjectHook $Ranking 'Convert-ProjectCommand'
    if ($hook) {
        try { $h = Invoke-ProjectHook $Ranking 'Convert-ProjectCommand' (@(, $cmd) + @($m, $Class, @{ Owner = $Owner; Fake = $Fake })) } catch { throw "hook Convert-ProjectCommand failed: $($_.Exception.Message)" }
        if ($null -ne $h -and @($h).Count) { $cmd = @($h | ForEach-Object { "$_" }) }
    }
    if ("$(Get-MachineProp $m 'Os')" -eq 'windows' -and $cmd.Count -gt 0 -and $cmd[0] -eq 'bash') {
        $bash = "$(Get-MachineProp $m 'Bash')"
        if (-not $bash) { $x = Get-MachineProp $m 'Extra'; if ($x -is [hashtable] -and $x['Bash']) { $bash = "$($x['Bash'])" } }
        if (-not $bash) { $bash = 'C:\Program Files\Git\bin\bash.exe' }
        $cmd = @($bash) + @($cmd | Select-Object -Skip 1)
    }
    if (Test-PresetOn $Ranking 'cargo') { $cmd = @(Convert-CargoCommand $cmd $m $Class $Ranking.Cargo $Ranking.CargoClasses) }
    $cmd
}

# ---- the dispatcher: this controller as a machine ----
# The project's Dispatcher section (config.ps1): Name (default desktop), Penalty (added to its score), SplitWaitMinutes, Wrapper, Env, Required. A ranking without
# one (a test's hand-made table) has the defaults.
function Get-DispatcherInfo($Ranking) {
    $d = Get-DispatcherDefaults
    if ($Ranking -is [hashtable] -and $Ranking.Dispatcher -is [hashtable]) { foreach ($k in $Ranking.Dispatcher.Keys) { $d[$k] = $Ranking.Dispatcher[$k] } }
    $d
}
function Get-DispatcherName($Ranking) { "$((Get-DispatcherInfo $Ranking).Name)" }
# The machine object of the dispatcher: this controller, run through the `self` transport (no ssh), one job at a time, no resource model.
function New-DispatcherMachine($Ranking, [string]$Root = '') {
    [pscustomobject]@{
        Name = (Get-DispatcherName $Ranking); Transport = 'self'; Alias = ''; Os = 'windows'; Root = $Root; MaxJobs = 1; IsDispatcher = $true
        Classes = @(); Env = @{}; PathAppend = @(); Heavy = @{}; Maintenance = @(); Enabled = $true; State = 'enabled'; Why = ''
    }
}
# Asks the project hook Test-DispatcherAdmission whether the dispatcher may take $Ticket now: '' = yes (or the project has no such hook), else the reason it may not.
# Only a hook that returns $true admits; a text is the reason, any other answer (or an error) is a refusal with a generic text. $Fresh: the caller needs a new answer.
function Get-DispatcherRefusal($Ranking, $Ticket, [bool]$Fresh = $false) {
    $hook = Get-ProjectHook $Ranking 'Test-DispatcherAdmission'
    if (-not $hook) { return '' }
    try { $r = Invoke-ProjectHook $Ranking 'Test-DispatcherAdmission' @($Ticket, $Fresh) } catch { return "admission hook failed: $(Format-MqOneLine $_.Exception.Message)" }
    if ($r -is [bool] -and $r) { return '' }
    if ($r -is [string] -and $r.Trim()) { return $r.Trim() }
    'the dispatcher does not admit the job now'
}

# ---- machine state for placement (lib/machines.ps1 gives the states) ----
# The state of $m at $now: @{ State = enabled|maintenance|disabled|invalid; Why; Until (DateTimeOffset or $null) }. A hand-made machine object (the dispatcher, a
# test's) with none of the config fields is enabled. An expired disable reads as enabled (Get-MachineState).
function Get-PlacementState($m, [datetime]$Now = (Get-Date)) {
    if ($m -and $m.PSObject.Properties['Errors'] -and $m.PSObject.Properties['Enabled'] -and $m.PSObject.Properties['Maintenance']) { return (Get-MachineState $m $Now) }
    @{ State = 'enabled'; Why = ''; Until = $null; Expired = $false }
}
# $null when the machine may take jobs (enabled, or in a maintenance window), else @{ Reason; Permanent }: why it is absent for placement. A disabled machine
# is absent: its classes fall back to the dispatcher at once. Permanent = it will not come back by itself soon: invalid config, a disable with no end, or one that
# ends later than $GiveUpSeconds from now (the queue's give-up for an unreachable machine); else the job may wait for it.
function Get-MachineAbsence($m, [datetime]$Now = (Get-Date), [int]$GiveUpSeconds = 600) {
    $st = Get-PlacementState $m $Now
    # (an invalid file that is still young may be half written by its writer: Settling, set by Get-MachinesConfig, keeps the job waiting for the next reading)
    if ($st.State -eq 'invalid') { return @{ Reason = "$($st.Why)"; Permanent = -not [bool](Get-MachineProp $m 'Settling') } }
    if ($st.State -ne 'disabled') { return $null }
    $permanent = $true
    if ($st.Until) { $permanent = (($st.Until - [DateTimeOffset]$Now).TotalSeconds -gt $GiveUpSeconds) }
    @{ Reason = "disabled: $($st.Why)"; Permanent = $permanent; Until = $st.Until }
}

# ---- is a machine free ----
# $probe: Ok, Rustc (the worker's toolchain id; with a `Toolchains` map the id of each channel is in it, see Get-ProbeToolchainIdFor), FreeGb, MemFreeGb, CpuPct, Busy, Ac, Runners (our runs alive there), Heavy (non-empty: a heavy run is there)
# ($null or Ok = $false: unreachable). $toolchain: the controller's toolchain id, '' = the toolchains are not compared; $channel: the project's `Toolchain` (the key of the probe's
# `Toolchains` map; '' = the probe's `Rustc`). $held = how many of our jobs run there by
# this controller's leases ($held is no longer read: the CPU idle rule it served is gone). "Free" is binary and says only that the machine may take jobs at all; whether one
# more job FITS (memory, threads, MaxJobs, a CPU full in two probes) is Get-MachineRoom + Test-JobFits: the load that is not ours comes off the thread room there.
# Returns @{ Free; Reason; Permanent }. Permanent: waiting will not change the answer (the toolchain is missing or differs): the queue does not wait for the machine.
# The free disk (GB) below which machine $m takes no job, and the line the automatic prune measures by (Get-PruneDue): the machine's own MinFreeGb (a number of 0 or more), else the ranking's
# Free.MinFreeGb (the same bounds), else 20. One rule for both, so a machine the queue refuses for its disk is one the prune sees as low.
function Get-MachineMinFreeGb($m, $Ranking) {
    $own = ConvertTo-BoundedNumber (Get-MachineProp $m 'MinFreeGb') 0 1e9      # (below 0 or over 1e9: the machine's is none; Get-RankingWarnings names an over-1e9 one, Test-MachineConfig a negative one)
    if ($null -ne $own) { return $own }
    $r = $null; if ($Ranking -is [hashtable] -and $Ranking.Free -is [hashtable]) { $r = ConvertTo-BoundedNumber $Ranking.Free.MinFreeGb 0 1e9 }
    if ($null -ne $r) { return $r }
    20.0
}
function Get-MachineFree($probe, [string]$toolchain, [int]$held, $Ranking, [datetime]$now, $m = $null, [string]$channel = '') {
    $t = $Ranking.Free
    # (MemTotalGb: the probe's memory figure, as the probe names it, so Get-JobBlockers can work out what an empty machine has room for without a probe of its own)
    $tot = ConvertTo-BoundedNumber (Get-MachineProp $probe 'MemTotalGb') 0 1e6
    # (CommitLimitGb and CommitGrowable likewise: the commit limit of a fixed page file is what Get-MemoryRefusal reads)
    $clg = Get-MachineProp $probe 'CommitLimitGb'; $cgr = Get-MachineProp $probe 'CommitGrowable'
    $no = { param($why, $perm = $false) [pscustomobject]@{ Free = $false; Reason = $why; Permanent = [bool]$perm; MemTotalGb = $tot; CommitLimitGb = $clg; CommitGrowable = $cgr } }
    if (-not $probe -or -not $probe.Ok) { return (& $no "unreachable$(if ($probe -and $probe.Error) { ': ' + $probe.Error })") }
    $b = Get-BusyState $probe.Busy $now
    # a flag with no `until=` has no end: like a disable with no end it is permanent (the job that needs only this machine fails at once with the reason; a Fallback takes over)
    if ($b.Active) { return (& $no "busy flag ($($b.Mode)$(if ($null -eq $b.Until) { ', no end' }))" ($null -eq $b.Until)) }
    if ($toolchain) {
        $wid = Get-ProbeToolchainIdFor $probe $channel
        # a map with no entry for the channel (the probe lock was held, the entry is not written yet): not free for now, not for good: the next probe adds it
        if ($null -eq $wid) { return (& $no "toolchain of $channel not probed yet") }
        if (-not $wid) { return (& $no 'toolchain missing' $true) }
        if ($wid -ne $toolchain) { return (& $no 'toolchain differs from the controller' $true) }
    }
    # (a FreeGb that is no number, or no plausible one, is no disk check; a MinFreeGb that is no number is the default, 20: Get-RankingWarnings names it)
    $fg = ConvertTo-BoundedNumber $probe.FreeGb 0 1e9
    if ($null -ne $fg -and [Math]::Round($fg) -lt [Math]::Round((Get-MachineMinFreeGb $m $Ranking))) { return (& $no "disk: $($probe.FreeGb) GB free") }
    # A heavy run there (the machine's `Heavy` key) does not make the machine not free: its memory and threads are RESERVED in the room (Get-MachineRoom), and
    # only a job that needs the whole machine waits for it (Test-JobFits).
    if ($probe.Ac -eq 'no') { return (& $no 'on battery') }
    # No CPU rule here: what the CPU does beyond our jobs is taken off the thread room (Get-MachineRoom, `foreign`), and a CPU full in two probes in a row admits no job (Test-RoomCpuFull).
    [pscustomobject]@{ Free = $true; Reason = ''; Permanent = $false; MemTotalGb = $tot; CommitLimitGb = $clg; CommitGrowable = $cgr }
}
# The toolchain rule per ticket (docs/scheduler.md, "Toolchain per ticket"). A machine's state is shared by every ticket of a round, whichever dispatcher made it, so its Free carries no
# toolchain check: the probe's toolchain id is on the state (`Rustc`) and a ticket carries its own dispatcher's (`Toolchain`: the controller's id, or the marker below when the project
# names none). A ticket skips a machine whose toolchain differs from its own, is missing, or is not probed yet for its channel (a skip that ends with the next probe); a no-rule
# ticket takes any; a ticket without the field (an older queue version's) and a state without `Rustc` (the dispatcher, a hand-made one) are not compared.
function Get-NoToolchainMarker { '(no toolchain rule)' }
# The worker's toolchain id the probe (or a state) holds for $channel, or $null when there is none to compare. The probe cache keeps one id per channel (`Toolchains` = @{ channel = id },
# Get-ProbeCached: the channels of several projects share one file): a probe with a `Toolchains` map and no entry for the channel has not read it yet ($null: callers with a rule wait for the next probe, they never take it as free), and an entry of
# '' says the channel's toolchain is missing on the machine. A probe with no map (an older version's file, a direct probe, a hand-made one) or a call with no channel reads `Rustc`
# as before ('' when it has none: the toolchain is missing).
function Get-ProbeToolchainIdFor($probe, [string]$channel) {
    if (-not $probe) { return $null }
    if ($channel -and $probe.PSObject.Properties['Toolchains'] -and $null -ne $probe.Toolchains) {
        $map = $probe.Toolchains
        if ($map -is [Collections.IDictionary]) { if ($map.Contains($channel)) { return "$($map[$channel])" }; return $null }
        $e = $map.PSObject.Properties[$channel]
        if ($e) { return "$($e.Value)" }
        return $null
    }
    "$($probe.Rustc)"
}
# Why ticket $t may not use machine state $s because of the toolchain ('' = it may). The id is the one of the ticket's own `Channel` (a ticket of an older version has none: the state's `Rustc`).
function Get-TicketToolchainRefusal($t, $s) {
    $tc = "$(Get-Field $t 'Toolchain')"
    if (-not $tc -or $tc -ceq (Get-NoToolchainMarker) -or -not $s.PSObject.Properties['Rustc']) { return '' }
    $id = Get-ProbeToolchainIdFor $s "$(Get-Field $t 'Channel')"
    if ($null -eq $id) { return "toolchain of $(Get-Field $t 'Channel') not probed yet" }
    if (-not $id) { return 'toolchain missing' }
    if ($id -ne $tc) { return 'toolchain differs from the controller' }
    ''
}
# The probe says a heavy run is there: its `heavy` field is not empty and not a "no".
function Test-HeavyProbe($probe) { $h = "$(Get-MachineProp $probe 'Heavy')".Trim().ToLowerInvariant(); [bool]($h -and $h -notin '0', 'no', 'none', 'false') }

# ---- busy flag ----
# `<root>\busy` holds `drain` (default for an empty file: no new job, running ones finish) or `now` (our process tree there is
# stopped within 10 s), optional `until=<yyyy-MM-ddTHH:mm[:ss][Z]>` (local time without Z); after that time the flag is ignored.
function Get-BusyState([string]$text, [datetime]$now) {
    $t = "$text".Trim()
    if (-not $t -or $t -eq 'none') { return [pscustomobject]@{ Mode = 'none'; Active = $false; Until = $null } }
    $mode = if ($t -match '^now\b') { 'now' } else { 'drain' }
    $until = $null
    if ($t -match 'until=(\S+)') {
        $u = $Matches[1]
        $s = [Globalization.DateTimeStyles]::AssumeLocal
        if ($u.EndsWith('Z')) { $s = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal }
        $d = [datetime]::MinValue
        if ([datetime]::TryParse($u, [Globalization.CultureInfo]::InvariantCulture, $s, [ref]$d)) { $until = $d }
    }
    $active = $true
    if ($until) { $cmp = if ($until.Kind -eq 'Utc') { $now.ToUniversalTime() } else { $now }; if ($cmp -ge $until) { $active = $false } }
    [pscustomobject]@{ Mode = $(if ($active) { $mode } else { 'none' }); Active = $active; Until = $until }
}

# ---- resources: what a job needs, what a machine has room for (docs/scheduler.md "Needs, room, fits") ----
# (Get-MachineProp, Get-Field and Get-NeedGrant are in lib/config.ps1: the hook runspace loads that file, and the cargo preset calls them.)
# A number from a probe, a lease or the machines file (a string, '' = unknown): $null when it is none.
function ConvertTo-OptionalNumber($v) {
    if ($null -eq $v) { return $null }
    $s = "$v".Trim(); if (-not $s) { return $null }
    $d = 0.0
    if ([double]::TryParse($s, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $d }
    $null
}
# A number read from a file another process wrote (a probe, a lease), as a finite double within [$min, $max], else $null (text, NaN, an infinity, a number out of range, a list, a flag):
# no reader may throw on a wrong-typed field, and none may let 1e300 through to its arithmetic.
function ConvertTo-BoundedNumber($v, [double]$min, [double]$max) {
    $d = ConvertTo-OptionalNumber $v
    if ($null -eq $d -or [double]::IsNaN($d) -or [double]::IsInfinity($d) -or $d -lt $min -or $d -gt $max) { return $null }
    $d
}
# A ranking knob that is a finite number, else $default (a typo such as '2m' never throws in the queue: Get-RankingWarnings names it).
function ConvertTo-NumberOrDefault($v, [double]$default) {
    $d = ConvertTo-OptionalNumber $v
    if ($null -eq $d -or [double]::IsNaN($d) -or [double]::IsInfinity($d)) { return $default }
    $d
}
# A ranking flag (Interactive, Split, Fallback, Needs.Exclusive): true for the boolean $true and for the text 'true' (any case); the text 'false', any other text ('no', '0') or a number is false.
# Every flag written as text gets a warning that names the key and says to write $true / $false (Get-RankingFlagWarning), so a text never turns a feature on by accident (a non-empty string is $true in PowerShell).
function ConvertTo-RankingFlag($v) {
    if ($v -is [bool]) { return [bool]$v }
    if ($v -is [string] -and $v.Trim() -ieq 'true') { return $true }
    $false
}
# The warning for a flag that is not a boolean ($null: none, or a boolean). The text 'true' / 'false' is understood; the warning still says to write it as a boolean.
function Get-RankingFlagWarning([string]$path, $v) {
    if ($null -eq $v -or $v -is [bool]) { return $null }
    $reads = if (ConvertTo-RankingFlag $v) { 'true' } else { 'false' }
    $hint = if ($v -is [string] -and $v.Trim() -imatch '^(true|false)$') { " (write `$$($v.Trim().ToLowerInvariant()), without quotes)" } else { '' }
    "ranking: $path = '$v' is not `$true or `$false: it counts as $reads$hint"
}
function ConvertTo-OptionalTicks($v) { if ($null -ne $v -and "$v" -match '^\d{1,18}$') { [long]"$v" } else { [long]0 } }      # (18 digits: a 19-digit number may be over a long's range)
# A ticket's `Time` (UTC ticks): a number (a double from arithmetic with 1e7 as well as a long), or text of up to 18 digits; anything else reads as 0, so no order or age ever throws on it.
function ConvertTo-TicketTime($v) {
    if ($v -is [long] -or $v -is [int]) { return [long]$v }
    if ($v -is [double] -or $v -is [decimal]) { if ($v -gt -9.2e18 -and $v -lt 9.2e18) { return [long]$v }; return [long]0 }
    ConvertTo-OptionalTicks $v
}
function Format-Gb([double]$v) { ([Math]::Round($v, 1)).ToString('0.#', [Globalization.CultureInfo]::InvariantCulture) }
# The most jobs a machine runs at once (the machines file's MaxJobs; its older name Slots counts as MaxJobs; else 1).
function Get-MachineCap($m) {
    foreach ($k in 'MaxJobs', 'Slots') { $v = ConvertTo-BoundedNumber (Get-MachineProp $m $k) 0 1e5; if ($null -ne $v -and $v -ge 1) { return [int]$v } }
    1
}
# The dispatcher has no resource model: one job (its admission hook is the slot), Needs are ignored there.
# The queue's self test runs real processes: it is refused on the dispatcher unless a remote runner started it (the runners set MQ_REMOTE_RUN to the run id) or the
# caller asked for the dispatcher (-Local).
function Test-SelfTestAllowed([bool]$local) { $local -or [bool]"$env:MQ_REMOTE_RUN" }
function Test-NoResourceModel($m) { (-not $m) -or (Get-MachineProp $m 'Transport') -eq 'self' -or [bool](Get-MachineProp $m 'IsDispatcher') }
function Get-HoldSeconds($Ranking) {
    $e = ConvertTo-OptionalNumber $env:MQ_HOLD_SECONDS; if ($null -ne $e -and -not [double]::IsNaN($e) -and -not [double]::IsInfinity($e)) { return $e }
    if ($Ranking.Jobs) { return (ConvertTo-NumberOrDefault $Ranking.Jobs.HoldSeconds 120.0) }
    120.0
}
# The total cap of a job's wait, always more than 0 (no job waits for ever): the first source that gives a number above 0, else 21600. A 0 (or less, or text) in a source
# is skipped as "not set", as the dispatcher's limit does. $c: @{ MaxWaitSeconds; Ranking } (the queue's context; a reader that has only its ranking passes @{ Ranking = ... }).
function Get-MaxWaitSeconds([hashtable]$c, [string]$class) {
    $pick = { param($v) $n = 0; try { $n = [int]$v } catch { }; $n }
    $n = & $pick $c.MaxWaitSeconds; if ($n -gt 0) { return $n }
    $n = & $pick $env:MQ_MAX_WAIT_SECONDS; if ($n -gt 0) { return $n }
    if ($c.Ranking -is [hashtable]) {
        if ($c.Ranking.Needs -is [hashtable] -and $c.Ranking.Needs[$class] -is [hashtable]) { $n = & $pick $c.Ranking.Needs[$class].MaxWaitSeconds; if ($n -gt 0) { return $n } }
        if ($c.Ranking.Jobs -is [hashtable]) { $n = & $pick $c.Ranking.Jobs.MaxWaitSeconds; if ($n -gt 0) { return $n } }
    }
    21600
}
# Seconds a job needs to reach its peak memory: a job admitted that recently before a probe started is not yet at its reservation in that probe.
# What a running heavy run (the probe's `heavy` field is not empty) reserves on the machine: MemGb and Threads. Counted in the room like a job of ours that nobody asked
# for; the probe's free memory and CPU already show what it uses now, the reservation is what it may still grow into.
# What the run really uses comes first: the probe's HeavyHeap and HeavyCpu (the agent reads them from the newest file of the machine's Heavy.StateGlob), else the
# machine's own Heavy.MemGb / Heavy.Threads, else the ranking's Jobs.Heavy entry, else 8 GB and 4 threads.
function Get-HeavyReserve($Ranking, $probe = $null, $m = $null) {
    $mh = Get-MachineProp $m 'Heavy'; if ($mh -isnot [hashtable]) { $mh = @{} }
    $g = $null; if ($Ranking.Jobs -and $Ranking.Jobs.Heavy -is [hashtable]) { $g = $Ranking.Jobs.Heavy }
    $pick = { param($key, $dflt) if ($mh.ContainsKey($key)) { $v = ConvertTo-BoundedNumber $mh[$key] 0 1e9; if ($null -ne $v) { return $v } }; if ($g -and $g.ContainsKey($key)) { $v = ConvertTo-BoundedNumber $g[$key] 0 1e9; if ($null -ne $v) { return $v } }; [double]$dflt }
    $mem = & $pick 'MemGb' 8.0; $thr = & $pick 'Threads' 4
    $ph = ConvertTo-BoundedNumber (Get-MachineProp $probe 'HeavyHeap') 0 1e6; $pc = ConvertTo-BoundedNumber (Get-MachineProp $probe 'HeavyCpu') 0 4096
    if ($null -ne $ph -and $ph -gt 0) { $mem = [double]$ph }
    if ($null -ne $pc -and $pc -ge 1) { $thr = [double]$pc }
    @{ MemGb = $mem; Threads = [int]$thr }
}
function Get-RampSeconds($Ranking) {
    if ($Ranking.Jobs) { return (ConvertTo-NumberOrDefault $Ranking.Jobs.RampSeconds 120.0) }
    120.0
}
# The learning knobs: the ranking's Jobs.Learn over their defaults (docs/scheduler.md, "Learned reservations"). Enabled = $false: the class table only (a rollback with no code
# change); Live = $false: no correction of a running job from the probe, and the probe's `run=` lines are not read at all; ProbeTerms = $false: the probe's commit headroom and macOS memory
# pressure are not read. The full rollback to the decisions before the learning briefs: Enabled, Live and ProbeTerms $false, AdmitPerProbe 0, CpuFullPct 0 (0 = that gate is off).
# A value that is no number is ignored: the default applies and Get-RankingWarnings says so. A flag (Enabled, Live, ProbeTerms) is the boolean $true or $false; the text 'true' / 'false' (any case) is understood with a warning that says to write the boolean, any other value counts as false with the same warning. Numbers are doubles; read the counts (Window, AdmitPerProbe) with [int].
# Returns @{ Config; Problems } (Problems: the texts of the values that were ignored).
function Read-LearnConfig($Ranking) {
    $c = @{ Enabled = $true; Live = $true; ProbeTerms = $true; Window = 10.0; MaxAgeDays = 30.0; MemMarginPct = 20.0; MemPlusGb = 0.25; MemMinGb = 0.5; CoresMarginPct = 25.0; FirstRunFloor = 0.5; AdmitPerProbe = 2.0; CpuFullPct = 95.0 }
    $bad = @()
    $l = $null; if ($Ranking -is [hashtable] -and $Ranking.Jobs -is [hashtable] -and $Ranking.Jobs.Learn -is [hashtable]) { $l = $Ranking.Jobs.Learn }
    if ($l) {
        foreach ($k in @($c.Keys)) {
            if (-not $l.ContainsKey($k) -or $null -eq $l[$k]) { continue }
            $v = $l[$k]; $ok = $false
            if ($c[$k] -is [bool]) {
                # one rule for every flag of the ranking (ConvertTo-RankingFlag): $true or the text 'true' is true; any other value counts as false; a value that is not a boolean gets a warning
                $c[$k] = ConvertTo-RankingFlag $v
                if ($v -isnot [bool]) { $bad += (Get-RankingFlagWarning "Jobs.Learn.$k" $v) }
                continue
            } else {
                $d = 0.0
                if ($v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal]) { $d = [double]$v; $ok = $true }
                elseif ($v -is [string]) { $ok = [double]::TryParse($v.Trim(), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d) }
                $min = if ($k -eq 'Window' -or $k -eq 'MaxAgeDays') { 1.0 } else { 0.0 }      # (MaxAgeDays 0 would age every sample out at once: learning off without a word)
                if ($ok -and ([double]::IsNaN($d) -or [double]::IsInfinity($d) -or $d -lt $min)) { $ok = $false }
                # (a count too big for the store's arithmetic would turn the learning off silently: Window at most 1000, MaxAgeDays at most 10 years; the value is cut, learning stays on)
                if ($ok -and $k -eq 'Window') { $d = [Math]::Min($d, 1000.0) } elseif ($ok -and $k -eq 'MaxAgeDays') { $d = [Math]::Min($d, 3650.0) } elseif ($ok) { $d = [Math]::Min($d, 1e9) }      # (every count is read with [int]: 1e300 would throw)
                if ($ok) { $c[$k] = $d }
            }
            if (-not $ok) { $bad += "ranking: Jobs.Learn.$k = '$v' is not a valid value: the default ($($c[$k])) applies" }
        }
    }
    @{ Config = $c; Problems = $bad }
}
function Get-LearnConfig($Ranking) { (Read-LearnConfig $Ranking).Config }
# A job whose size is known: its need came from history and from at least 3 runs (a figure from 1 or 2 samples can be far off, so such a job is still a "first run" for AdmitPerProbe).
# A known job neither counts toward Jobs.Learn.AdmitPerProbe nor is refused by it.
function Test-NeedKnown($from, $runs) {
    $n = ConvertTo-OptionalNumber $runs
    "$from" -eq 'history' -and $null -ne $n -and [double]$n -ge 3
}
# Free.ExclusiveCpuIdle (default 30): the CPU percent at or over which a job that needs the whole machine does not start on an empty machine (its timings would be the foreign load's). A value that is no
# number, or 0 or less, is the default. 101 or more = off. Shared jobs have no CPU rule of this kind (the thread room takes the foreign load off).
function Get-ExclusiveCpuIdle($Ranking) {
    $v = $null; if ($Ranking -is [hashtable] -and $Ranking.Free -is [hashtable] -and $Ranking.Free.ContainsKey('ExclusiveCpuIdle')) { $v = ConvertTo-OptionalNumber $Ranking.Free.ExclusiveCpuIdle }
    if ($null -eq $v -or [double]::IsNaN($v) -or $v -le 0) { return 30.0 }
    [double]$v
}
# The duty cycle of an exclusive class (docs/scheduler.md "The CPU an exclusive job needs"): a ticket holds its first-choice machine until it is empty (none of our jobs, no heavy run); on the empty
# machine it starts as soon as the probe's CPU is under Free.ExclusiveCpuIdle. When the CPU has not read that quiet Free.ExclusiveQuietSeconds (default 600) after the machine became empty, the
# hold is let go for Free.ExclusiveBackoffSeconds (default 1800): other jobs run there, then the ticket holds again. A value that is no number or out of range (30 to 86400 for the quiet time, 60 to
# 86400 for the back-off) is the default (Get-RankingNumberWarnings names it).
function Get-ExclusiveDutySeconds($Ranking, [string]$key, [double]$min, [double]$default) {
    $v = $null; if ($Ranking -is [hashtable] -and $Ranking.Free -is [hashtable] -and $Ranking.Free.ContainsKey($key)) { $v = ConvertTo-OptionalNumber $Ranking.Free[$key] }
    if ($null -eq $v -or [double]::IsNaN($v) -or [double]::IsInfinity($v) -or $v -lt $min -or $v -gt 86400) { return $default }
    [double]$v
}
function Get-ExclusiveQuietSeconds($Ranking) { Get-ExclusiveDutySeconds $Ranking 'ExclusiveQuietSeconds' 30.0 600.0 }
function Get-ExclusiveBackoffSeconds($Ranking) { Get-ExclusiveDutySeconds $Ranking 'ExclusiveBackoffSeconds' 60.0 1800.0 }
# The capacity of a machine: @{ MemGb; Cpus; KeepFreeGb } (MemGb, Cpus: $null = unknown). The machines file's MemGb / Threads win over what the
# probe reports (MemTotalGb, Cpus); KeepFreeGb = the file's, else the default of the machine's OS (Free.KeepFreeGb: macos 2,
# windows 6), else Free.MinFreeMemGb.
function Get-MachineCapacity($probe, $m, $Ranking) {
    $mem = Get-MachineMemGb $probe $m
    # (the probe's figures are bounded: a text, NaN or absurd MemTotalGb or Cpus is no figure, the capacity is then unknown)
    $cpu = ConvertTo-BoundedNumber (Get-MachineProp $m 'Threads') 0 4096; if ($null -eq $cpu) { $cpu = ConvertTo-BoundedNumber (Get-MachineProp $probe 'Cpus') 0 4096 }
    if ($null -ne $cpu -and $cpu -lt 1) { $cpu = $null }
    $cap = @{ MemGb = $mem; Cpus = $(if ($null -ne $cpu) { [int]$cpu } else { $null }); KeepFreeGb = [double](Get-MachineKeepFree $mem $m $Ranking).Used }
    # what Test-NeedTakesWholeMachine reads of the empty machine (carried with the capacity, so every room built from it agrees): its room (Get-EmptyRoomGb) and how far below it an idle OS's
    # use puts the probe's free memory (Get-OsIdleSlackGb)
    $osName = "$(Get-MachineProp $m 'Os')"
    $cap.OsIdleSlackGb = Get-OsIdleSlackGb $osName $Ranking
    $cap.OsIdleGb = Get-OsIdleGb $osName $Ranking; $cap.OsIdleKey = "Free.OsIdleGb.$(if ($osName) { $osName } else { 'windows' })"
    if ($null -ne $mem) { $cap.EmptyRoomGb = Get-EmptyRoomGb $cap $Ranking }
    # Windows: what a job can have of the commit when the page file is FIXED (the probe's `commit_growable` is 0): the commit limit less an idle OS's use (Free.OsIdleGb) less the reserve. A system-managed
    # page file grows on demand, and the probe's free commit is a snapshot (foreign commit, an orphaned tree of ours), so it is never a reason to refuse (Get-MemoryRefusal); the waiting job
    # sees the shortfall as `full: N GB of commit free`. $null = not known to be fixed: a growable one, an old probe without the field, no commit limit, or the learning's probe terms off.
    $cap.CommitHeadroomGb = $null
    # A limit of 0 (a probe's `[double]$null`) or one below the memory is no figure (a commit limit is RAM plus the page file, never below RAM): unknown never refuses.
    $cl = ConvertTo-BoundedNumber (Get-MachineProp $probe 'CommitLimitGb') 0 1e6; $cg = "$(Get-MachineProp $probe 'CommitGrowable')"
    if ($null -ne $cl -and ($cl -le 0 -or ($null -ne $mem -and $cl -lt $mem))) { $cl = $null }
    if ($null -ne $cl -and $cg -in '0', 'False' -and (Get-LearnConfig $Ranking).ProbeTerms) { $cap.CommitHeadroomGb = [double]($cl - $cap.OsIdleGb - $cap.KeepFreeGb); $cap.CommitLimitGb = $cl }
    $cap
}
# What an idle machine's probe shows of the OS's use (the memory less the probe's free memory) against Free.OsIdleGb.<os>: @{ UseGb; IdleGb; Key; Over }, $null when a figure is missing.
# Only for a machine none of our jobs run on (the caller's check): a run's memory is in the probe's free memory too.
function Get-IdleUse($m, $Ranking, $mem, $memFree) {
    $mg = ConvertTo-BoundedNumber $mem 0 1e6; $fr = ConvertTo-BoundedNumber $memFree 0 1e6
    if ($null -eq $mg -or $null -eq $fr -or $mg -le 0) { return $null }
    $os = "$(Get-MachineProp $m 'Os')"; $idle = Get-OsIdleGb $os $Ranking; $use = [Math]::Max(0.0, $mg - $fr)
    @{ UseGb = $use; IdleGb = $idle; Key = "Free.OsIdleGb.$(if ($os) { $os } else { 'windows' })"; Over = ($use -gt $idle + 1e-9) }
}
# The text of Get-IdleUse for `mq job -Status` and `mq machine probe`: `use 4.1 GB of an idle OS's 6 (Free.OsIdleGb.windows)`, with `over` when it is more (a need that no longer fits waits as full).
function Format-IdleUse($u) {
    if (-not $u) { return '' }
    "use $(Format-Gb $u.UseGb) GB, idle OS $(Format-Gb $u.IdleGb) ($($u.Key))$(if ($u.Over) { ' OVER: jobs that need more than the rest wait as full; raise it if the OS idles higher' })"
}
# The memory a machine has: the machines file's MemGb, else the probe's MemTotalGb; $null = unknown.
function Get-MachineMemGb($probe, $m) {
    $mem = ConvertTo-BoundedNumber (Get-MachineProp $m 'MemGb') 0 1e6; if ($null -eq $mem) { $mem = ConvertTo-BoundedNumber (Get-MachineProp $probe 'MemTotalGb') 0 1e6 }
    if ($null -ne $mem -and $mem -le 0) { $mem = $null }
    $mem
}
# A memory figure of a need (Jobs.Default.MemGb, Needs.<class>.MemGb, a class entry's MemGb): a number above 0 and at most 1e6, else $default. A 0 or a negative one would let any
# job in (Test-JobFits skips memory for it), so it is no figure; Get-RankingNumberWarnings names it.
function ConvertTo-MemNeedGb($v, [double]$default) {
    $d = ConvertTo-BoundedNumber $v 0 1e6
    if ($null -eq $d -or $d -le 0) { return $default }
    $d
}
# Jobs.Default.MemGb: what a class with no Needs entry reserves (6 unless the ranking says otherwise).
function Get-DefaultJobGb($Ranking) {
    if ($Ranking.Jobs -and $Ranking.Jobs.Default) { return (ConvertTo-MemNeedGb $Ranking.Jobs.Default.MemGb 6.0) }
    6.0
}
# Free.OsUseGb: what the OS itself uses on an idle machine (default 1; a value that is no number, 0 or less, or over 1e3 is the default: Get-RankingNumberWarnings says so). A live machine never shows
# all its memory free, so the room of an empty machine (Get-EmptyRoomGb) leaves this margin.
function Get-OsUseGb($Ranking) {
    $v = $null; if ($Ranking -is [hashtable] -and $Ranking.Free -is [hashtable]) { $v = ConvertTo-BoundedNumber $Ranking.Free.OsUseGb 0 1e3 }
    if ($null -eq $v -or $v -le 0) { return 1.0 }
    $v
}
# Free.OsIdleGb.<os> (windows 6, macos 8; any other OS reads as windows): what an IDLE OS (with its caches, its services) uses of the memory, measured on the probe's free memory. A value that is no number,
# 0 or less, or over 1e3 is the OS's default (Get-RankingNumberWarnings says so). The probe of an idle machine shows this much less free than the memory; more than that missing is a load that is not ours.
function Get-OsIdleDefault([string]$os) { if ($os -eq 'macos') { 8.0 } else { 6.0 } }
function Get-OsIdleGb([string]$os, $Ranking) {
    $v = $null; if ($Ranking -is [hashtable] -and $Ranking.Free -is [hashtable] -and $Ranking.Free.OsIdleGb -is [hashtable] -and $os -and $Ranking.Free.OsIdleGb.ContainsKey($os)) { $v = ConvertTo-BoundedNumber $Ranking.Free.OsIdleGb[$os] 0 1e3 }
    if ($null -eq $v -or $v -le 0) { return (Get-OsIdleDefault $os) }
    $v
}
# How much less than the empty room (Get-EmptyRoomGb) the probe's free memory, less the reserve, may read on an IDLE machine: what the idle OS uses beyond the Free.OsUseGb margin, 0 at least.
function Get-OsIdleSlackGb([string]$os, $Ranking) { [Math]::Max(0.0, (Get-OsIdleGb $os $Ranking) - (Get-OsUseGb $Ranking)) }
# What an empty machine has room for: its memory less its reserve (KeepFreeGb) less the OS margin (Get-OsUseGb), 0 at most. $cap: Get-MachineCapacity's (MemGb known).
function Get-EmptyRoomGb($cap, $Ranking) { [Math]::Max(0.0, [double]$cap.MemGb - [double]$cap.KeepFreeGb - (Get-OsUseGb $Ranking)) }
# The memory a machine keeps free (Resolve-MachineKeepFree in lib/machines.ps1): @{ Mem; Asked; Used; Under; Short; JobGb }. Asked: the file's KeepFreeGb, else Free.KeepFreeGb.<os>, else
# Free.MinFreeMemGb (a value that is no number, or over 1e6, is the OS default: macos 2, windows 6). Used: Asked, except that a reserve over 6 which leaves the machine under Jobs.Default.MemGb
# (a reserve of 32 on 32 GB: no job would ever fit) is replaced by the fallback, Free.KeepFreeGb.<os> else the OS default, only when the fallback leaves enough (Under); otherwise, and for a reserve of
# 6 or less, it stays as written. Short: what the reserve actually used leaves is under Jobs.Default.MemGb: no default-size job fits the machine (Get-MemoryRefusal turns such a job away at once).
# Get-RankingWarnings and `mq machine list` / `probe` (Get-MemoryReserveNote) name it.
function Get-MachineKeepFree($mem, $m, $Ranking) {
    $os = "$(Get-MachineProp $m 'Os')"
    $byOs = $Ranking.Free.KeepFreeGb      # (a number is no table by OS: Import-Ranking drops it with a warning; a hand-made ranking is guarded here)
    $osKeep = $null; $osListed = $byOs -is [hashtable] -and $os -and $byOs.ContainsKey($os)
    if ($osListed) { $osKeep = ConvertTo-BoundedNumber $byOs[$os] 0 1e6 }
    $keep = ConvertTo-BoundedNumber (Get-MachineProp $m 'KeepFreeGb') 0 1e6
    $fromFile = $null -ne $keep
    $askedName = 'KeepFreeGb'
    if ($null -eq $keep) {
        if ($osListed) { $askedName = "Free.KeepFreeGb.$os"; $keep = if ($null -ne $osKeep) { $osKeep } else { Get-OsKeepFreeDefault $os } }
        else { $mf = ConvertTo-BoundedNumber $Ranking.Free.MinFreeMemGb 0 1e6; if ($null -ne $mf) { $askedName = 'Free.MinFreeMemGb'; $keep = $mf } else { $askedName = 'the default reserve'; $keep = 8 } }
    }
    # the ranking's reserve for the OS stands in for a machine's own that leaves too little, unless it is too big for the machine as well (or it is the reserve being replaced): then the OS default
    $jobGb = Get-DefaultJobGb $Ranking
    $fromRanking = $fromFile -and $null -ne $osKeep -and ($osKeep -le 6 -or $null -eq $mem -or ([double]$mem - $osKeep) -ge $jobGb - 1e-9)
    $fallback = if ($fromRanking) { $osKeep } else { Get-OsKeepFreeDefault $os }
    $fallbackName = if ($fromRanking -and [Math]::Abs($osKeep - (Get-OsKeepFreeDefault $os)) -gt 1e-9) { "Free.KeepFreeGb.$os" } else { 'the default' }      # (the ranking's own figure; the same figure as the OS default is just "the default")
    Resolve-MachineKeepFree $mem ([double]$keep) ([double]$fallback) $jobGb $askedName $fallbackName
}
# The threads of a need: $threads (an absolute count, at most the machine's CPUs) when given, else max(1, floor($share x the machine's CPUs)).
function Get-ThreadShare([double]$share, $cap, $threads = $null) {
    if ($null -ne $threads) { return [Math]::Min([int]$cap.Cpus, [Math]::Max(1, [int][Math]::Floor([double]$threads + 1e-9))) }
    [Math]::Max(1, [int][Math]::Floor($share * [int]$cap.Cpus + 1e-9))
}
# The thread setting of a table entry layered on $spec (@{ Share; Threads }, one of them $null): the entry's Threads (an absolute count) wins over its Share, either
# replaces what $spec held, an entry with neither leaves $spec as it was.
# A Threads or Share that is not a finite number is ignored here (the setting below it stands) and named by Get-RankingWarnings: a typo in the ranking never throws in the queue.
function ConvertTo-ThreadNumber($v) { $d = ConvertTo-OptionalNumber $v; if ($null -ne $d -and ([double]::IsNaN($d) -or [double]::IsInfinity($d))) { return $null }; if ($null -ne $d) { $d = [Math]::Max(-1e6, [Math]::Min(1e6, $d)) }; $d }
function Update-ThreadSpec($spec, $entry) {
    if (-not $entry) { return $spec }
    $t = ConvertTo-ThreadNumber $entry.Threads; $s = ConvertTo-ThreadNumber $entry.Share
    if ($null -ne $t) { return @{ Share = $null; Threads = [double]$t } }
    if ($null -ne $s) { return @{ Share = [double]$s; Threads = $null } }
    $spec
}
function Get-SpecThreads($spec, $cap) { if ($cap.Cpus) { Get-ThreadShare $(if ($null -ne $spec.Share) { $spec.Share } else { 0.0 }) $cap $spec.Threads } else { 0 } }
# Jobs.MemOvercommit (default 1 = off): how many times the memory of a machine the jobs that share it may reserve together (Get-MachineRoom). A value that is no number or under 1 is 1,
# one over 3 is 3 (Get-RankingNumberWarnings says so).
function Get-MemOvercommit($Ranking) {
    $v = $null; if ($Ranking -is [hashtable] -and $Ranking.Jobs -is [hashtable]) { $v = ConvertTo-OptionalNumber $Ranking.Jobs.MemOvercommit }
    if ($null -eq $v -or [double]::IsNaN($v) -or [double]::IsInfinity($v) -or $v -lt 1) { return 1.0 }
    [Math]::Min(3.0, [double]$v)
}
function Get-ThreadLimit($cap, $Ranking) {
    $over = 1.0; if ($Ranking.Jobs) { $over = [Math]::Min(1000.0, [Math]::Max(0.0, (ConvertTo-NumberOrDefault $Ranking.Jobs.ThreadOvercommit 1.0))) }
    [Math]::Max(1, [int][Math]::Floor([int]$cap.Cpus * $over + 1e-9))
}
# What the Default entry (a class without a Needs entry, a run no lease knows) reserves on the machine: @{ MemGb; Threads }.
function Get-DefaultNeed($m, $cap, $Ranking) {
    $spec = Get-DefaultThreadSpec $Ranking
    @{ MemGb = (Get-DefaultJobGb $Ranking); Threads = Get-SpecThreads $spec $cap }
}
# Jobs.Default's thread setting: Threads (absolute) or Share (of the CPUs); with neither, 2 threads.
function Get-DefaultThreadSpec($Ranking) {
    $spec = @{ Share = $null; Threads = 2.0 }
    if ($Ranking.Jobs -and $Ranking.Jobs.Default) { $spec = Update-ThreadSpec $spec $Ranking.Jobs.Default }
    $spec
}
# What one job of $class reserves on machine $m: @{ MemGb; Threads; Exclusive; Whole }. Needs[class] (Jobs.Default without one), the class's machine
# entry overriding MemGb, Share or Threads; Threads = the entry's Threads (absolute, at most the CPUs; it wins over Share) else max(1, floor(Share x logical CPUs)), else
# (Jobs.Default with neither) 2; 0 = unknown capacity (no thread cap). Exclusive: the whole machine
# (MemGb = its memory, Threads = its CPUs; the class's MemGb is not read). A need at or above the room of an empty machine (Get-EmptyRoomGb: memory less reserve less Free.OsUseGb) is cut to it
# and marked Whole, whatever its source (table or learned): it fits only an empty machine (Test-JobFits), with no memory floor, so it never waits for ever. A Whole or Exclusive job is not
# compared with the room (an empty machine has room for the cut need by definition).
# $cap: the machine's capacity (Get-MachineCapacity), else the machines file's.
# $Estimate (Get-NeedEstimate's: From 'history', Match, Runs, OkRuns, MemGb, Cores; Get-TicketNeed gives the ticket's): what the command used before. Its MemGb replaces the table's (then the same clamp;
# with OkRuns 0 it only raises it),
# its Cores set the thread RESERVATION (Threads, at most the grant). Also returned: Grant (the threads the job is told to use: the class's share, never learned), From (history, class: the table
# names the class or the machine; default: Jobs.Default), Runs and Match (of the estimate). An Exclusive class ignores the estimate.
function Get-JobNeed([string]$class, $m, $Ranking, $cap = $null, $Estimate = $null) {
    if (Test-NoResourceModel $m) { return @{ MemGb = 0.0; Threads = 0; Grant = 0; Exclusive = $false; Whole = $false; From = 'default'; Runs = 0; Match = '' } }
    if (-not $cap) { $cap = Get-MachineCapacity $null $m $Ranking }
    $entry = $null; if ($Ranking.Needs -is [hashtable] -and $Ranking.Needs.ContainsKey($class) -and $Ranking.Needs[$class] -is [hashtable]) { $entry = $Ranking.Needs[$class] }      # (Import-Ranking drops what is no table; a hand-made ranking may still hold one: it is no entry)
    $def = Get-DefaultNeed $m $cap $Ranking
    # Exclusive: the whole machine, before any learned branch (the gate's timing stays as measured); no memory floor, its MemGb is not read
    if ($entry -and $entry.ContainsKey('Exclusive') -and (ConvertTo-RankingFlag $entry.Exclusive)) {
        $xt = $(if ($cap.Cpus) { [int]$cap.Cpus } else { 0 })
        return @{ MemGb = $(if ($cap.MemGb) { [double]$cap.MemGb } else { 0.0 }); Threads = $xt; Grant = $xt; Exclusive = $true; Whole = $true; From = 'class'; Runs = 0; Match = ''; Class = $class }
    }
    $mem = $def.MemGb; $spec = Get-DefaultThreadSpec $Ranking; $from = if ($entry) { 'class' } else { 'default' }
    if ($entry) { if ($entry.ContainsKey('MemGb')) { $mem = ConvertTo-MemNeedGb $entry.MemGb $mem }; $spec = Update-ThreadSpec $spec $entry }
    $table = $null; if ($Ranking.Classes -is [hashtable]) { $table = $Ranking.Classes[$class] }
    $name = Get-MachineProp $m 'Name'
    if ($table -is [hashtable] -and $name -and $table.ContainsKey($name) -and $table[$name] -is [hashtable]) { $e = $table[$name]; if ($e.ContainsKey('MemGb')) { $mem = ConvertTo-MemNeedGb $e.MemGb $mem; $from = 'class' }; if ($null -ne $e.Share -or $null -ne $e.Threads) { $from = 'class' }; $spec = Update-ThreadSpec $spec $e }
    $threads = Get-SpecThreads $spec $cap
    # What the command used before (Get-NeedEstimate; the caller's, per ticket): its memory replaces the table's (it may be above it: reserving less than a job has used is how a
    # machine runs out of memory), its cores shrink the thread RESERVATION. The thread GRANT (CARGO_BUILD_JOBS, RUST_TEST_THREADS) is not learned: it stays the class's share.
    # An estimate with no `ok` run (OkRuns 0: only failed or limit runs are stored) never lowers the table: the memory and the threads are the larger of the table's and the estimate's.
    $learned = $false; $cores = 0
    if ($Estimate -and (Get-LearnConfig $Ranking).Enabled -and "$(Get-Field $Estimate 'From')" -eq 'history' -and [double](Get-Field $Estimate 'MemGb') -gt 0) {
        $okRuns = Get-Field $Estimate 'OkRuns'
        if ($null -ne $okRuns -and [int]$okRuns -eq 0) { if ([double]$Estimate.MemGb -gt $mem) { $mem = [double]$Estimate.MemGb; $learned = $true } }      # (the threads stay the table's: the learned cores never exceed the grant)
        else { $mem = [double]$Estimate.MemGb; $cores = [int](Get-Field $Estimate 'Cores'); $learned = $true }
    }
    # a need at or above the room of an empty machine (Get-EmptyRoomGb) is cut to it and is Whole: it fits an empty machine with no memory floor (a live machine never shows its whole room free)
    $whole = $false
    if ($cap.MemGb) { $room = Get-EmptyRoomGb $cap $Ranking; if ($mem -ge $room - 1e-9) { $mem = $room; $whole = $true } }
    if ($cap.Cpus) { $lim = Get-ThreadLimit $cap $Ranking; if ($threads -gt $lim) { $threads = $lim; $whole = $true } }
    $grant = $threads
    if ($learned -and $cap.Cpus -and $cores -gt 0) { $threads = [Math]::Max(1, [Math]::Min($grant, $cores)) }
    @{ MemGb = $mem; Threads = $threads; Grant = $grant; Exclusive = $false; Whole = $whole
       From = $(if ($learned) { 'history' } else { $from }); Runs = $(if ($learned) { [int](Get-Field $Estimate 'Runs') } else { 0 }); Match = $(if ($learned) { "$(Get-Field $Estimate 'Match')" } else { '' }) }
}
# What one job of ticket $t reserves on machine $m: Get-JobNeed with the estimate of the ticket's learning key from Ranking.NeedStore (the queue loop reads the store once per
# poll; Get-TicketEstimate is in lib/job-needs.ps1). Without a store, the class table: Get-JobNeed's.
function Get-TicketNeed($t, $m, $Ranking, $cap = $null) {
    $est = $null
    if ($t -and $Ranking -is [hashtable] -and $Ranking.ContainsKey('NeedStore') -and $Ranking.NeedStore -and (Test-Path -LiteralPath 'function:Get-TicketEstimate')) {
        try { $est = Get-TicketEstimate $t $m $Ranking $cap } catch { $est = $null }
    }
    Get-JobNeed "$($t.Class)" $m $Ranking $cap $est
}
# Why a machine can NEVER take a job of $class because of its memory, '' when it can (or its memory is unknown: never a reason to refuse). $cap: Get-MachineCapacity's. The machine is incapable when
# its memory less its reserve is under the class's TABLE need (Get-NeedTableEntry: Classes.<class>.<machine>.MemGb, Needs.<class>.MemGb, else Jobs.Default.MemGb); capability is a property of the class,
# so what one command used before (a learned need) never refuses. A table need between that and the room of an empty machine (Get-EmptyRoomGb, the OS margin off) is Whole: it fits an empty machine.
# An Exclusive class counts like any other (its MemGb, else Jobs.Default.MemGb, unclamped: a gate that wants 30 GB is not a job for a 32 GB machine keeping 6 free); once capable it starts on an empty machine, with no floor.
function Get-MemoryRefusal([string]$class, $m, $Ranking, $cap) {
    if ((Test-NoResourceModel $m) -or -not $cap -or -not $cap.MemGb) { return '' }
    $src = Get-NeedTableMem $class $m $Ranking
    $left = [Math]::Max(0.0, [double]$cap.MemGb - [double]$cap.KeepFreeGb)
    $mname = "$(Get-MachineProp $m 'Name')"
    $fix = if ($src.Key -like 'Classes.*') { "$($src.Key); lower it to run it there" } else { "$($src.Key); set Classes.$class.$mname.MemGb to run it there" }
    if ([double]$src.Gb -le $left + 1e-9) {
        # Windows commit with a FIXED page file: the commit limit less an idle OS's use and the reserve is what a job can ever have, and nothing that ends makes it more (it is not Whole: Test-NeedTakesWholeMachine).
        # A growable (system-managed) page file or an old probe never refuses: the shortfall is a wait. A need that is Whole (at or above the empty room) or an Exclusive class keeps its trade-off:
        # it starts on the empty machine with no memory floor.
        $ch = Get-Field $cap 'CommitHeadroomGb'; $entry = Get-NeedTableEntry $class $m $Ranking
        if ($null -ne $ch -and -not $entry.Whole -and [double]$src.Gb -lt (Get-EmptyRoomGb $cap $Ranking) - 1e-9 -and [double]$src.Gb -gt [double]$ch + 1e-9) {
            return "commit headroom $(Format-MemGb ([Math]::Max(0.0, [double]$ch))) GB (fixed page file: commit limit $(Format-MemGb ([double](Get-Field $cap 'CommitLimitGb'))) GB less an idle OS's $(Format-MemGb $cap.OsIdleGb) GB less the $(Format-MemGb $cap.KeepFreeGb) GB kept free), class $class needs $(Format-MemGb $src.Gb) GB ($fix, or enlarge the page file)"
        }
        return ''
    }
    "not enough memory: $(Format-MemGb $cap.MemGb) GB with $(Format-MemGb $cap.KeepFreeGb) GB kept free leaves $(Format-MemGb $left) GB, class $class needs $(Format-MemGb $src.Gb) GB ($fix)"
}
# The same for a waiting ticket and a placement state (Name, Machine, Room); '' for a state with no machine object or no room (a hand-made one). Cached per class and machine in $cache when given.
function Get-TicketMemoryRefusal($t, $s, $Ranking, $cache = $null) {
    if (-not $s.PSObject.Properties['Machine'] -or -not $s.Machine -or -not $s.PSObject.Properties['Room'] -or -not $s.Room -or -not $s.Room.Capacity) { return '' }
    $class = "$($t.Class)"; $tbl = $Ranking.Classes[$class]
    if (-not $tbl -or -not $tbl.ContainsKey($s.Name)) { return '' }
    $ck = "$class|$($s.Name)"
    if ($null -ne $cache -and $cache.ContainsKey($ck)) { return $cache[$ck] }
    $r = Get-MemoryRefusal $class $s.Machine $Ranking $s.Room.Capacity
    if ($null -ne $cache) { $cache[$ck] = $r }
    $r
}
# Where the memory of one job of $class on machine $m comes from, as the files say it (mq job -History -Needs prints it): @{ Gb; Key; Metric; Whole; Default }.
# Gb is the RAW table value (not Get-JobNeed's, which clamps it to the room of an empty machine and gives an Exclusive class the whole machine), Key the place to edit it:
# Classes.<class>.<machine>.MemGb (the machine's override), Needs.<class>.MemGb, else Jobs.Default.MemGb (Default true: the class has no value of its own).
# Exclusive: no value (Gb $null, Whole true, Key 'whole machine'); a machine without the resource model (the dispatcher): Gb $null, Key '-'.
# Metric is what the runner measures there: 'commit' (Windows: the job object's peak committed memory), 'rss' (macOS: the resident size of the process group).
function Get-NeedTableEntry([string]$class, $m, $Ranking) {
    $os = "$(Get-MachineProp $m 'Os')"
    $metric = if ($os -eq 'macos') { 'rss' } elseif ($os -eq 'windows') { 'commit' } else { '-' }
    if (Test-NoResourceModel $m) { return @{ Gb = $null; Key = '-'; Metric = $metric; Whole = $false; Default = $false } }
    $entry = $null; if ($Ranking.Needs -is [hashtable] -and $Ranking.Needs.ContainsKey($class) -and $Ranking.Needs[$class] -is [hashtable]) { $entry = $Ranking.Needs[$class] }
    if ($entry -and $entry.ContainsKey('Exclusive') -and (ConvertTo-RankingFlag $entry.Exclusive)) { return @{ Gb = $null; Key = 'whole machine'; Metric = $metric; Whole = $true; Default = $false } }
    $t = Get-NeedTableMem $class $m $Ranking
    @{ Gb = $t.Gb; Key = $t.Key; Metric = $metric; Whole = $false; Default = $t.Default }
}
# The key of a class entry as the file names it: the machine's name, or `os:<os>` when Expand-RankingForMachines copied the entry from the class's os entry.
function Get-EntryOriginName($Ranking, [string]$class, [string]$name) {
    $o = Get-Field (Get-Field $Ranking 'EntryOrigin') $class
    $v = Get-Field $o $name
    if ($v) { "$v" } else { $name }
}
# The memory the TABLE gives a class on machine $m, unclamped, whatever the class is (an Exclusive class too): @{ Gb; Key; Default }. Classes.<class>.<machine>.MemGb, else Needs.<class>.MemGb,
# else Jobs.Default.MemGb. Get-NeedTableEntry (the display) and Get-MemoryRefusal (capability) read it.
function Get-NeedTableMem([string]$class, $m, $Ranking) {
    $entry = $null; if ($Ranking.Needs -is [hashtable] -and $Ranking.Needs.ContainsKey($class) -and $Ranking.Needs[$class] -is [hashtable]) { $entry = $Ranking.Needs[$class] }
    $gb = Get-DefaultJobGb $Ranking
    $key = 'Jobs.Default.MemGb'; $isDefault = $true
    if ($entry -and $entry.ContainsKey('MemGb')) { $gb = ConvertTo-MemNeedGb $entry.MemGb $gb; $key = "Needs.$class.MemGb"; $isDefault = $false }
    $table = $null; if ($Ranking.Classes -is [hashtable] -and $Ranking.Classes.ContainsKey($class)) { $table = $Ranking.Classes[$class] }
    $name = Get-MachineProp $m 'Name'
    if ($table -is [hashtable] -and $name -and $table.ContainsKey($name) -and $table[$name] -is [hashtable] -and $table[$name].ContainsKey('MemGb')) { $gb = ConvertTo-MemNeedGb $table[$name].MemGb $gb; $key = "Classes.$class.$(Get-EntryOriginName $Ranking $class $name).MemGb"; $isDefault = $false }
    @{ Gb = $gb; Key = $key; Default = $isDefault }
}
# The live-run lines of a probe (L1: `Runs`, [{ Id; MemMb; MemMax60Mb; PeakMb; Cores30; RunSec }]) as plain numbers: @{ Id; MemMb; PeakMb; Cores30; RunSec }. A line with no id, or
# with no memory figure at all, is left out. PeakMb is never below MemMb (the run's peak so far holds what it uses now).
function Get-ProbeRunList($probe) {
    $out = @()
    foreach ($r in @(Get-Field $probe 'Runs')) {
        if ($null -eq $r) { continue }
        $id = "$(Get-Field $r 'Id')"; if (-not $id) { continue }
        # (a figure that is no finite number, or above 1e7 -- 10 TB, 10 million cores or seconds -- is no figure)
        $mem = ConvertTo-BoundedNumber (Get-Field $r 'MemMb') 0 1e7; $peak = ConvertTo-BoundedNumber (Get-Field $r 'PeakMb') 0 1e7
        if ($null -eq $mem -and $null -eq $peak) { continue }
        $cores = ConvertTo-BoundedNumber (Get-Field $r 'Cores30') 0 1e7; $sec = ConvertTo-BoundedNumber (Get-Field $r 'RunSec') 0 1e7
        $m1 = [Math]::Max(0.0, $(if ($null -ne $mem) { $mem } else { $peak })); $p1 = [Math]::Max($m1, $(if ($null -ne $peak) { $peak } else { 0.0 }))
        $out += @{ Id = $id; MemMb = $m1; PeakMb = $p1; Cores30 = [Math]::Max(0.0, $(if ($null -ne $cores) { $cores } else { 0.0 })); RunSec = [Math]::Max(0.0, $(if ($null -ne $sec) { $sec } else { 0.0 })) }
    }
    $out
}
# The reservation of a running job as the room counts it (docs/scheduler.md, "Learned reservations"). $mem (GB) and $thr: what its lease reserved (R); $U: the probe's line of
# its run (Get-ProbeRunList), $null = none seen (an old agent, a stale probe, an old lease): R stands. $learned: the lease's reservation came from history.
#   learned, or a first run still inside RampSeconds:  mem max(R, U.peak x 1.15), threads max(R, ceil(U.cores30))   (grows at the first probe that sees more; a running maximum)
#   a first run past its ramp:  mem max(U.peak x 1.5, R x FirstRunFloor, MemMinGb), threads max(1, ceil(U.cores30 x 1.25))   (shrinks once; U.peak never falls)
# "Past its ramp" is max(RampSeconds, $shrinkAfter): the caller gives 0.8 x the class's median run there (Get-RunStats), so a cargo build is past its link before it shrinks.
# Jobs.Learn.Live = $false: R always. Returns @{ Mem; Thr }.
function Get-EffectiveReservation([double]$mem, [int]$thr, $U, [bool]$learned, $Ranking, [double]$shrinkAfter = 0) {
    $learn = Get-LearnConfig $Ranking
    if (-not $U -or -not $learn.Live) { return @{ Mem = $mem; Thr = $thr } }
    $peakGb = [double]$U.PeakMb / 1024.0
    if ($learned -or [double]$U.RunSec -lt [Math]::Max((Get-RampSeconds $Ranking), $shrinkAfter)) { return @{ Mem = [Math]::Max($mem, $peakGb * 1.15); Thr = [Math]::Max($thr, [int][Math]::Ceiling([double]$U.Cores30 - 1e-9)) } }
    @{ Mem = [Math]::Max([Math]::Max($peakGb * 1.5, $mem * $learn.FirstRunFloor), $learn.MemMinGb); Thr = [Math]::Max(1, [int][Math]::Ceiling([double]$U.Cores30 * 1.25 - 1e-9)) }
}
# What a machine has room for now. $probe (cached): MemFreeGb, CpuPct, Runners, ProbeStart (UTC ticks; none = the probe is "now"), MemTotalGb, Cpus; from the learning briefs also
# Runs (the live runs' use), CommitFreeGb (Windows) and MemPressure (macOS).
# $leases: Get-HeldLeases (memGb, threads, exclusive, admitted (UTC ticks), run, from); a lease without them (an older queue version) counts as its class's need, Default without a class.
# Returns @{ MemGb; Threads; Jobs; Cap; Exclusive; Orphans; Known; MemFreeGb; Capacity; ThreadLimit; EmptyMemGb; EmptyThreads; Admitted; AdmitLimit; CpuPct; CpuFullPct; MemPressure } where
# MemGb and Threads are the room left ($null = not limited, the capacity is unknown); EmptyMemGb and EmptyThreads are the room with none of our leases there (what the hold may
# count on; never overbooked: a job alone on the machine has only its real memory); MemOvercommit is the factor this room was made with (1 = none, see below); Admitted is the number of leases admitted after the probe started (AdmitLimit, Jobs.Learn.AdmitPerProbe, is what one probe may admit; Test-JobFits).
# Section 5.2 of the plan, the ledger term against the probe term and the commit term:
#   headroom(L) = U ? max(0, eff.mem - U.mem) : (L ramping ? R.mem : 0)       what L may still claim beyond what the probe saw
#   ledger  = MemTotal   - KeepFree - sum eff.mem - the orphans' reservations
#   probe   = MemFree    - KeepFree - sum unseen R.mem - sum seen headroom
#   commit  = CommitFree - KeepFree - sum unseen R.mem - sum seen headroom     (Windows, when the probe has commit_free_gb)
#   mem room = min of them; thread room = floor(Cpus x ThreadOvercommit) - sum eff.thr - the orphans' threads - foreign, foreign = what the CPU does beyond the threads the
#   probe explains (a seen job: its 30 s cores, else its reservation; the orphans').
# Memory overcommit (f = Get-MemOvercommit, Jobs.MemOvercommit; 1 = the formulas above): reservations overstate what jobs use, so jobs that SHARE a machine may reserve more than it has:
#   ledger  = (MemTotal - KeepFree - OsUse - heavy) x f - sum eff.mem - the orphans' reservations
#   probe   = MemFree    - KeepFree - sum unseen R.mem - sum unmeasured headroom - sum measured headroom / f
#   commit  = likewise from CommitFree; with a fixed page file (a hard limit) measured headroom is not divided
# What is free now, less KeepFree, is never multiplied: a new job's whole need has to fit it. Only the headroom of a lease the probe shows a line of (measured) is divided: one it has no
# line of yet (unmeasured) and the unseen ones count in full, so a burst of starts cannot overfill the machine before a probe sees it. f is 1 where the probe cannot vouch for the running
# jobs: no MemFreeGb, a lease it has no line of and that counts nothing in the probe term (no run id, or Live = $false, past the ramp), and while a job that took the whole machine runs
# (its lease's `whole`, or a reservation of the empty machine's room or more): nothing joins it that would not have joined it without overcommit.
# eff = Get-EffectiveReservation: a running job's reservation corrected by what the probe measured of its run (matched by the lease's run). Without Runs, eff = R and every
# decision is the one before the learning briefs. A job admitted less than Get-RampSeconds before the probe started has not reached its peak when the probe looks: with no
# line of its run it counts as unseen in the probe term (its full reservation comes off the probe's free memory as well). Leases admitted after the probe started (unseen)
# count in full in the probe and commit terms. Orphans: the runs no lease explains. An orphan the probe has a line for reserves what that line shows (peak x 1.15 memory,
# ceil(cores30 x 1.15) threads, at least 1), the others Default. $closed: Get-ClosedLeases (jobs that ended lately, their runner may still show in a cached probe): those the
# probe saw explain the runs it counted, so a hand-off does not wait for the next probe to drop an "orphan".
# Unknown capacity (no MemGb or no Cpus, neither from the file nor the probe): no ledger term and no thread room, so nothing caps the jobs' threads: the
# machine then runs one job (Cap = min(MaxJobs, 1)), as a default, until the file or the probe gives the capacity.
function Get-MachineRoom($probe, [object[]]$leases, $m, $Ranking, [object[]]$closed = @(), $Durations = $null) {
    $leases = @($leases | Where-Object { $_ })
    $cap = Get-MachineCapacity $probe $m $Ranking
    $max = Get-MachineCap $m
    if (-not (Test-NoResourceModel $m) -and ($null -eq $cap.MemGb -or -not $cap.Cpus)) { $max = [Math]::Min($max, 1) }
    $learn = Get-LearnConfig $Ranking
    $probeStart = [long]::MaxValue; $ps = ConvertTo-OptionalTicks (Get-MachineProp $probe 'ProbeStart'); if ($ps -gt 0) { $probeStart = $ps }
    $rampFrom = if ($ps -gt 0) { $ps - [long]((Get-RampSeconds $Ranking) * 1e7) } else { [long]::MaxValue }
    $runners = ConvertTo-BoundedNumber (Get-MachineProp $probe 'Runners') 0 1e5; $runners = if ($null -ne $runners) { [int]$runners } else { 0 }
    $runList = @(Get-ProbeRunList $probe); $runById = @{}; foreach ($r in $runList) { $runById[$r.Id] = $r }
    $def = Get-DefaultNeed $m $cap $Ranking
    # a lease with threads = 0 was admitted while the capacity was unknown (no thread grant: cargo takes every CPU): with the capacity known now it holds all CPUs
    # A lease with no `exclusive` field was written by an older queue version (which dispatches jobs here beside this one): its need is derived from its class
    # (Needs: an Exclusive class holds the whole machine), the memory and threads it lacks too. Without a class: Default.
    # U (its run's line in the probe) counts only for a lease the probe started after, and never for an exclusive one (it holds the whole machine anyway).
    # (every number of a lease file is read bounded: one that is text, NaN or out of range reads as missing, never throws)
    $row = { param($l) $mem = ConvertTo-BoundedNumber (Get-MachineProp $l 'memGb') 0 1e6; $thr = ConvertTo-BoundedNumber (Get-MachineProp $l 'threads') 0 4096
        $cls = "$(Get-MachineProp $l 'class')"; $old = $null
        if ($cls -and $null -eq (Get-MachineProp $l 'exclusive') -and -not (Test-NoResourceModel $m)) { $old = Get-JobNeed $cls $m $Ranking $cap }
        if ($null -eq $mem -and $old) { $mem = $old.MemGb }
        if ($null -eq $thr -and $old) { $thr = $old.Threads }
        $thrN = if ($null -eq $thr) { $def.Threads } elseif ([int]$thr -le 0 -and $cap.Cpus -and -not (Test-NoResourceModel $m)) { [int]$cap.Cpus } else { [int]$thr }
        $memN = $(if ($null -ne $mem) { [double]$mem } else { $def.MemGb })
        $excl = $(if ($old) { [bool]$old.Exclusive } else { [bool](Get-MachineProp $l 'exclusive') })
        # the threads the job may be told to use (`grant`: a learned reservation can be below it); a lease without one, an older queue version's, grants its threads
        $gr = ConvertTo-BoundedNumber (Get-MachineProp $l 'grant') 0 4096; $grantN = if ($null -ne $gr -and $gr -gt 0) { [Math]::Max([int]$gr, $thrN) } else { $thrN }
        $adm = ConvertTo-OptionalTicks (Get-MachineProp $l 'admitted'); $rid = "$(Get-MachineProp $l 'run')"
        $u = $null; if ($learn.Live -and -not $excl -and $rid -and $adm -le $probeStart -and $runById.ContainsKey($rid)) { $u = $runById[$rid] }
        # a first run shrinks only after max(RampSeconds, 0.8 x its class's median run on this machine): the class is the lease's, none = the ramp alone
        $learnedL = ("$(Get-MachineProp $l 'from')" -eq 'history'); $after = 0.0
        if ($u -and -not $learnedL -and $cls) { $after = 0.8 * [double](Get-RunStats $cls "$(Get-MachineProp $m 'Name')" $Ranking $Durations (Get-DurationsKind $Durations $cls "$(Get-MachineProp $l 'command')")).Median }
        $eff = Get-EffectiveReservation $memN $thrN $u $learnedL $Ranking $after
        [pscustomobject]@{
            Mem = $memN; Thr = $thrN; Grant = $grantN; EffMem = $eff.Mem; EffThr = $eff.Thr; U = $u; RunId = $rid; Learned = $learnedL; Known = (Test-NeedKnown (Get-MachineProp $l 'from') (Get-MachineProp $l 'runs'))
            Excl = $excl; Adm = $adm; Closed = (ConvertTo-OptionalTicks (Get-MachineProp $l 'closed'))
            Whole = (Test-LeaseTookWholeMachine $l $memN $cap)
        } }
    $rows = @($leases | ForEach-Object { & $row $_ })
    $seen = @($rows | Where-Object { $_.Adm -le $probeStart }); $unseen = @($rows | Where-Object { $_.Adm -gt $probeStart })
    $closedRows = @(@($closed | Where-Object { $_ } | ForEach-Object { & $row $_ }))
    $closedSeen = @($closedRows | Where-Object { $_.Adm -le $probeStart -and $_.Closed -gt $probeStart })
    # the orphans: the runners the probe counts that no seen lease explains; and, with the run lines read, the lines no lease names, less the leases that have no run id (an older
    # queue version's: their line is theirs). The runner count alone is too low while a lease still syncs (no runner yet) beside an orphan that runs: the line shows the orphan.
    $named = @{}; foreach ($r in @($rows) + @($closedRows)) { if ($r.RunId) { $named[$r.RunId] = $true } }
    $unnamed = @(); if ($learn.Live) { $unnamed = @($runList | Where-Object { -not $named.ContainsKey($_.Id) }) }
    $orphans = [Math]::Max(0, $runners - $seen.Count - $closedSeen.Count)
    if ($learn.Live) { $noId = @(@($seen) + @($closedSeen) | Where-Object { -not $_.RunId }).Count; $orphans = [Math]::Max($orphans, $unnamed.Count - $noId) }
    # with ProbeTerms = $false the commit headroom and the memory pressure are not read (the rollback to the decisions before the learning briefs)
    $probeTerms = [bool]$learn.ProbeTerms
    $room = @{ MemGb = $null; Threads = $null; Jobs = ($rows.Count + $orphans); Cap = $max; Exclusive = (@($rows | Where-Object { $_.Excl }).Count -gt 0); Orphans = $orphans; Known = $false
        MemFreeGb = (ConvertTo-BoundedNumber (Get-MachineProp $probe 'MemFreeGb') 0 1e6); Capacity = $cap; ThreadLimit = $null; EmptyMemGb = $null; EmptyThreads = $null; Heavy = $false
        Admitted = @($unseen | Where-Object { -not $_.Known }).Count; AdmitLimit = [int]$learn.AdmitPerProbe; CpuPct = (ConvertTo-BoundedNumber (Get-MachineProp $probe 'CpuPct') 0 100); CpuFullPct = [double]$learn.CpuFullPct; ExclusiveCpuIdle = (Get-ExclusiveCpuIdle $Ranking)
        CpuPrevPct = (ConvertTo-BoundedNumber (Get-MachineProp $probe 'PrevCpuPct') 0 100)
        MemPressure = $(if ($probeTerms) { ConvertTo-BoundedNumber (Get-MachineProp $probe 'MemPressure') 0 100 } else { $null }) }
    # a lease that closed after the probe started: the probe's CPU still holds what it used, and its reservation (the most it could have used) is no figure of it; a job that needs
    # the whole machine waits for a probe that started after it (Test-JobFits, 'waits for a fresh probe')
    $room.ClosedAfterProbe = $closedSeen.Count
    # ProbeStart: when the probe that gave CpuPct started (ticks, 0 = unknown): the duty cycle of an exclusive class reads the CPU only from a probe that started after the machine was empty (Update-ExclusiveDuty)
    $room.ProbeStart = $(if ($ps -gt 0) { $ps } else { [long]0 })
    # ExclusiveDuty: class -> @{ Until; WindowEnd; Cpu } of an exclusive class on this machine, set by Update-ExclusiveDuty / Set-RoomExclusiveDuty (lib/job-queue.ps1: it reads a state file); none here
    $room.ExclusiveDuty = @{}
    if (Test-NoResourceModel $m) { return $room }
    # a heavy run there (the probe's `heavy` field; the machine's `Heavy` key): its memory and threads are reserved, a job that needs the whole machine waits for it (Test-JobFits), the others fit around it
    $gh = @{ MemGb = 0.0; Threads = 0 }
    if (Test-HeavyProbe $probe) { $gh = Get-HeavyReserve $Ranking $probe $m; $room.Heavy = $true }
    $sum = { param($set, $f) $t = 0.0; foreach ($r in $set) { $t += $r.$f }; $t }
    # the orphans (counted above): the runs the probe lists that no lease (live or just closed) explains, the heaviest first. An orphan with a line reserves what the line shows,
    # but never less than Default while the run is younger than RampSeconds (it has not reached its peak: the same rule as a first-run lease); an orphan with no line yet (or an
    # old agent that lists no runs) reserves Default.
    $ramp = Get-RampSeconds $Ranking
    $lines = @($unnamed | Sort-Object { -[double]$_.PeakMb } | Select-Object -First $orphans)
    $orphMem = ($orphans - $lines.Count) * $def.MemGb; $orphThr = ($orphans - $lines.Count) * $def.Threads; $orphExplained = ($orphans - $lines.Count) * $def.Threads
    foreach ($ln in $lines) {
        $lm = [double]$ln.PeakMb / 1024.0 * 1.15; $lt = [Math]::Max(1, [int][Math]::Ceiling([double]$ln.Cores30 * 1.15 - 1e-9)); $le = [double]$ln.Cores30
        if ([double]$ln.RunSec -lt $ramp) { $lm = [Math]::Max($lm, $def.MemGb); $lt = [Math]::Max($lt, $def.Threads); $le = $lt }
        $orphMem += $lm; $orphThr += $lt; $orphExplained += $le
    }
    # what each seen job may still claim beyond what the probe saw of it. A lease with no line yet counts its whole reservation while it is young (RampSeconds), and for as long as its run has
    # not started: a run id is in the lease from the admission, the probe's `run=` line comes only once the run is going (a run that syncs, waits for its folder or for a slot, up to 600 s each,
    # uses nothing yet but is going to). Only a lease with no run id (an older queue version's) is counted at 0 after the ramp.
    # (measured: what a job with a line may still claim; unmeasured: a job with none, counted in full; uncounted: one with none that counts nothing here)
    $measured = 0.0; $unmeasured = 0.0; $uncounted = 0
    foreach ($r in $seen) {
        if ($r.U) { $measured += [Math]::Max(0.0, $r.EffMem - [double]$r.U.MemMb / 1024.0) }
        elseif ($r.Adm -gt $rampFrom -or ($learn.Live -and $r.RunId)) { $unmeasured += $r.Mem }
        else { $uncounted++ }
    }
    $unseenMem = (& $sum $unseen 'Mem')
    $over = Get-MemOvercommit $Ranking
    if ($null -eq $room.MemFreeGb -or $uncounted -or @($rows | Where-Object { $_.Whole }).Count) { $over = 1.0 }
    $room.MemOvercommit = $over
    $terms = @()
    # (the ledger's room leaves the OS margin too: its empty value is Get-EmptyRoomGb, so a job beside a lease cut to that room finds none left)
    $osUse = Get-OsUseGb $Ranking
    # (the heavy run's reserve comes off before the multiplication: it stays that many GB of real memory)
    if ($null -ne $cap.MemGb) { $terms += (([double]$cap.MemGb - $cap.KeepFreeGb - $osUse - $gh.MemGb) * $over - (& $sum $rows 'EffMem') - $orphMem) }
    if ($null -ne $room.MemFreeGb) { $terms += ($room.MemFreeGb - $cap.KeepFreeGb - $unseenMem - $unmeasured - $measured / $over) }
    $commitFree = $null; if ($probeTerms) { $commitFree = ConvertTo-BoundedNumber (Get-MachineProp $probe 'CommitFreeGb') 0 1e6 }
    $commitTerm = $null; $otherTerms = @($terms)
    if ($null -ne $commitFree) {
        # a fixed page file makes the commit limit hard: what the running jobs may still claim of it is not overbooked
        $commitOver = if ("$(Get-MachineProp $probe 'CommitGrowable')" -in '0', 'False') { 1.0 } else { $over }
        $commitTerm = [double]($commitFree - $cap.KeepFreeGb - $unseenMem - $unmeasured - $measured / $commitOver); $terms += $commitTerm
    }
    if ($terms.Count) { $room.MemGb = [double]($terms | Measure-Object -Minimum).Minimum }
    # the commit term alone is the shortest: a job that does not fit is short of commit (Test-JobFits says so), not of memory
    $room.CommitLimited = ($null -ne $commitTerm) -and ($otherTerms.Count -gt 0) -and ($commitTerm -lt [double]($otherTerms | Measure-Object -Minimum).Minimum - 1e-9)
    # seen leases of ours with no `run=` line of the probe (syncing, an old agent): what they use is not known, so a shortfall of the empty room is not called a load that is not ours while one is there
    $room.LeasesNoLine = $(if ($learn.Live) { @($seen | Where-Object { -not $_.U -and -not $_.Excl }).Count } else { 0 })
    # the room the machine would have with none of OUR leases (the orphans stay): what a hold may count on, since a ticket that would not fit
    # an emptied machine (a load that is not ours holds the memory) must not hold it against jobs that do fit. The same eff values as above.
    $emptyTerms = @()
    if ($null -ne $cap.MemGb) { $emptyTerms += ([double]$cap.MemGb - $cap.KeepFreeGb - $osUse - $orphMem - $gh.MemGb) }
    # (what the probe saw of our leases: the ones live now and the ones that closed after the probe started: their runs are in its free memory all the same)
    $addBack = (& $sum $seen 'EffMem') + (& $sum $closedSeen 'EffMem')
    if ($null -ne $room.MemFreeGb) { $emptyTerms += ($room.MemFreeGb - $cap.KeepFreeGb + $addBack) }
    # the commit term (Windows) is a hard limit, not an idle OS's use: Test-NeedTakesWholeMachine reads it apart
    $room.EmptyCommitGb = $null
    if ($null -ne $commitFree) { $room.EmptyCommitGb = [double]($commitFree - $cap.KeepFreeGb + $addBack); $emptyTerms += $room.EmptyCommitGb }
    if ($emptyTerms.Count) { $room.EmptyMemGb = [double]($emptyTerms | Measure-Object -Minimum).Minimum }
    if ($cap.Cpus) {
        $foreign = 0.0
        if ($null -ne $room.CpuPct) {
            $busy = [int][Math]::Round($room.CpuPct / 100.0 * $cap.Cpus, [MidpointRounding]::AwayFromZero)
            $explained = 0.0; foreach ($r in $seen) { $explained += $(if ($r.U) { [double]$r.U.Cores30 } else { [double]$r.Thr }) }
            $explained += (& $sum $closedSeen 'Thr') + $orphExplained + $gh.Threads
            $foreign = [Math]::Max(0.0, $busy - $explained)
        }
        $room.ThreadLimit = Get-ThreadLimit $cap $Ranking
        $room.Threads = [int][Math]::Floor($room.ThreadLimit - (& $sum $rows 'EffThr') - $orphThr - $gh.Threads - $foreign + 1e-9)
        $room.EmptyThreads = [int][Math]::Floor($room.ThreadLimit - $foreign - $gh.Threads + 1e-9)
    }
    $room.Known = ($null -ne $room.MemGb) -or ($null -ne $room.Threads)
    $room
}
# Was the job of lease $l admitted as one that takes the whole machine? Its `whole` (written when the room was overbooked, Get-MachineRoom), or a reservation of $memGb that is the room of an
# empty machine or more (a need Get-JobNeed cut to it). Nothing is overbooked beside such a job.
function Test-LeaseTookWholeMachine($l, $memGb, $cap) {
    if ((Get-MachineProp $l 'whole') -eq $true) { return $true }
    $e = ConvertTo-BoundedNumber (Get-Field $cap 'EmptyRoomGb') 0 1e6
    [bool]($null -ne $e -and $null -ne $memGb -and [double]$memGb -ge $e - 1e-9)
}
# Does $need take the whole machine here? An exclusive or Whole need does. So does a need the machine could not hold even with none of our jobs ($room.EmptyMemGb, when known) when what is
# missing is what an IDLE OS uses: the probe shows the OS using more than Free.OsUseGb, so the room Get-JobNeed cut the need to is not there. The shortfall of EmptyMemGb against the empty room
# ($room.Capacity.EmptyRoomGb) must be at most Free.OsIdleGb.<os> less Free.OsUseGb ($room.Capacity.OsIdleSlackGb); a larger one is a load that is not ours (a program mq did not start holds the
# memory: the need is "full", bounded by MaxWaitSeconds, and no hold idles the machine for it), and so is a commit limit (Windows: $room.EmptyCommitGb, a hard limit, never an idle OS's use).
# A room with no Capacity says nothing of an idle OS: no need is whole by the probe there. Such a need waits for the machine to empty and runs with no memory floor, as a Whole need does.
function Test-NeedTakesWholeMachine($need, $room) {
    if (-not $need) { return $false }
    if ($need.Exclusive -or $need.Whole) { return $true }
    # not beside an orphan or a heavy run: EmptyMemGb holds their memory by name, so a need over it is a real "full" there (they end, or not, on their own)
    if ([int](Get-Field $room 'Orphans') -gt 0 -or (Get-Field $room 'Heavy')) { return $false }
    $e = ConvertTo-BoundedNumber (Get-Field $room 'EmptyMemGb') (-1e6) 1e6
    if ($null -eq $e -or [double]$need.MemGb -le 0 -or [double]$need.MemGb -le $e + 1e-9) { return $false }
    $c = ConvertTo-BoundedNumber (Get-Field $room 'EmptyCommitGb') (-1e6) 1e6
    if ($null -ne $c -and [double]$need.MemGb -gt $c + 1e-9) { return $false }
    $cap = Get-Field $room 'Capacity'
    $empty = ConvertTo-BoundedNumber (Get-Field $cap 'EmptyRoomGb') 0 1e6; $slack = ConvertTo-BoundedNumber (Get-Field $cap 'OsIdleSlackGb') 0 1e6
    if ($null -eq $empty -or $null -eq $slack) { return $false }
    # a seen lease of ours with no `run=` line yet (syncing, an old agent) may use more than it reserved: the shortfall is not known to be foreign, the need waits for the machine to empty
    if ([int](Get-Field $room 'LeasesNoLine') -gt 0) { return $true }
    ($empty - $e) -le $slack + 1e-9
}
# The text of "full: N GB free, needs M" for a need of the memory room: names the commit when that term is the short one (Windows page file), and, on a machine none of our jobs are on, the OS's use over
# Free.OsIdleGb when that is what the shortfall is (the key to raise), so the wait says why it is one.
function Get-MemoryFullWhy($need, $room) {
    $free = Format-Gb ([Math]::Max(0.0, [double]$room.MemGb)); $needTxt = Format-Gb ([double]$need.MemGb)
    if ([bool](Get-Field $room 'CommitLimited')) { return "full: $free GB of commit free, needs $needTxt" }
    $why = "full: $free GB free, needs $needTxt"
    $cap = Get-Field $room 'Capacity'
    if ([int](Get-Field $room 'Jobs') -eq 0 -and [int](Get-Field $room 'Orphans') -eq 0 -and -not (Get-Field $room 'Heavy') -and $cap) {
        $mem = ConvertTo-BoundedNumber (Get-Field $cap 'MemGb') 0 1e6; $mf = ConvertTo-BoundedNumber (Get-Field $room 'MemFreeGb') 0 1e6
        $idle = ConvertTo-BoundedNumber (Get-Field $cap 'OsIdleGb') 0 1e3; $key = "$(Get-Field $cap 'OsIdleKey')"
        if ($null -ne $mem -and $null -ne $mf -and $null -ne $idle -and $key -and ($mem - $mf) -gt $idle + 1e-9) { $why += " ($(Format-Gb ($mem - $mf)) GB in use, over $key $(Format-Gb $idle))" }
    }
    $why
}
# Does a job with $need fit the room? @{ Fits; Why } (Why: the short text of the journal's wait and skipped lists, at most 100 characters). Order: the
# machine's exclusive job, the cap, memory, threads. An exclusive (or whole-machine) job needs an empty machine (no memory floor and no comparison of its cut need with the
# room: an empty machine has room for that by definition), and no thread test.
function Test-JobFits($need, $room) {
    if (-not $room -or -not $need) { return @{ Fits = $true; Why = '' } }
    $no = { param($w) @{ Fits = $false; Why = $w } }
    $whole = Test-NeedTakesWholeMachine $need $room
    if ($whole) {
        # a job of an exclusive class measures the machine (a timing run's limits are 10-15 ms), so it starts only on an EMPTY machine (none of our jobs, no heavy run) whose probe reads a CPU under
        # Free.ExclusiveCpuIdle: no guess whose CPU it is. A need that is only whole (a size above an empty machine's room or above what the empty machine shows free, Test-NeedTakesWholeMachine) takes all its memory but measures nothing: no CPU
        # gate (the memory, the machine's emptiness and a heavy run still apply). While the duty cycle backs off (the CPU has not read quiet for Free.ExclusiveQuietSeconds on the empty machine:
        # Update-ExclusiveDuty) the back-off only lets the hold go (Test-NeedHeldByForeignLoad): the same gates apply, so an empty machine whose probe reads quiet still takes the job; the reasons name the back-off.
        $off = $need.Exclusive -and (Test-RoomExclusiveBackoff $room $need)
        # a run no lease explains (an orphan: another session's, a dead controller's) is no job of ours that ends by itself, so for an exclusive class it is not "the machine is not empty yet" (the drain):
        # the duty cycle counts the machine as empty and its quiet time runs (Step-ExclusiveDuty), but the job still does not start beside it
        $orph = [int](Get-Field $room 'Orphans')      # (a whole-machine need that is no exclusive class has no duty cycle: beside an orphan it says so, Test-NeedHeldByForeignLoad gives it no hold)
        if ([int]$room.Jobs - $orph -gt 0) { return (& $no $(if ($off) { Get-ExclusiveBackoffWhy $room $need } else { 'waits for the machine to empty' })) }
        if ($room.Heavy) { return (& $no 'a heavy run is there') }      # only a job that needs the whole machine waits for the heavy run
        # a lease of ours closed after this probe started: the CPU it shows may be its: wait for a probe that started after (at most ProbeSeconds), the hold stays
        if ([int](Get-Field $room 'ClosedAfterProbe') -gt 0) { return (& $no 'waits for a fresh probe') }
        if ($orph -gt 0) { return (& $no 'a run no lease explains is there') }
        if ($need.Exclusive -and (Test-RoomExclusiveCpu $room)) {
            if ($off) { return (& $no (Get-ExclusiveBackoffWhy $room $need)) }
            return (& $no ("cpu {0} % (exclusive needs under {1})" -f [int][Math]::Round([double](Get-Field $room 'CpuPct'), [MidpointRounding]::AwayFromZero), [int][Math]::Round([double](Get-Field $room 'ExclusiveCpuIdle'), [MidpointRounding]::AwayFromZero)))
        }
    }
    elseif ($room.Exclusive) { return (& $no 'exclusive job there') }
    # macOS memory pressure (the probe's mem_pressure, 2 = warning, 4 = critical): the machine is not free, whatever the ledger says
    if (Test-RoomMemPressure $room) { return (& $no 'memory pressure') }
    if ([int]$room.Jobs -ge [int]$room.Cap) { return (& $no ("full: {0} of {1} jobs" -f $room.Jobs, $room.Cap)) }
    # a whole-machine need fits the empty machine: no memory floor (a live machine never shows all its room free; the empty machine is the test)
    if ($whole) { return @{ Fits = $true; Why = '' } }
    if ($null -ne $room.MemGb -and [double]$need.MemGb -gt 0 -and [double]$room.MemGb + 1e-9 -lt [double]$need.MemGb) { return (& $no (Get-MemoryFullWhy $need $room)) }
    if ($null -ne $room.Threads -and [int]$need.Threads -gt 0 -and [int]$room.Threads -lt [int]$need.Threads) { return (& $no ("full: {0} threads free, needs {1}" -f [Math]::Max(0, [int]$room.Threads), [int]$need.Threads)) }
    # The gates come after the room, so a job that does not fit keeps the reason it always had. A wrong estimate shows only when a probe sees the job, so one probe must not
    # admit a whole burst: at most AdmitPerProbe leases after the probe started (0 = no limit). And two probes in a row at or over CpuFullPct (0 = off) admit no job that shares the
    # machine: ThreadOvercommit makes up for reservations that overstate use, not for a saturated CPU.
    $limit = Get-Field $room 'AdmitLimit'; $adm = Get-Field $room 'Admitted'
    # (a job of known size, Test-NeedKnown, is not held to it: its estimate is not a guess the probe has yet to check)
    if ($null -ne $limit -and [int]$limit -gt 0 -and $null -ne $adm -and [int]$adm -ge [int]$limit -and -not (Test-NeedKnown (Get-Field $need 'From') (Get-Field $need 'Runs'))) { return (& $no ("full: {0} jobs since the last probe" -f [int]$limit)) }
    if (Test-RoomCpuFull $room) { return (& $no ("full: CPU {0} %" -f [int][Math]::Round([double](Get-Field $room 'CpuPct'), [MidpointRounding]::AwayFromZero))) }
    @{ Fits = $true; Why = '' }
}
# The two gates of a room that come from what the machine does, not from our leases (the probe's figures; Get-MachineRoom): macOS memory pressure (2 = warning or worse), and a CPU at
# or over CpuFullPct in this probe AND the one before it (CpuPrevPct: one sample is 2 s of a machine that may be at 100 % for a moment; no earlier probe = no block). CpuFullPct 0 = off.
function Test-RoomMemPressure($room) {
    $p = Get-Field $room 'MemPressure'
    $null -ne $p -and [double]$p -ge 2
}
function Test-RoomCpuFull($room) {
    $full = Get-Field $room 'CpuFullPct'; $cpu = Get-Field $room 'CpuPct'; $prev = Get-Field $room 'CpuPrevPct'
    $null -ne $full -and $null -ne $cpu -and $null -ne $prev -and [double]$full -gt 0 -and [double]$cpu -ge [double]$full -and [double]$prev -ge [double]$full
}
function Test-RoomForeignGate($room) { (Test-RoomMemPressure $room) -or (Test-RoomCpuFull $room) }
# The probe's CPU at or over Free.ExclusiveCpuIdle: a job that needs the whole machine for its timings (an exclusive class, not a need that is only clamped to the whole machine) does not start on
# the empty machine. No guess whose CPU it is: the machine is empty, none of it is ours (a lease that closed after the probe started is waited out first, 'waits for a fresh probe').
function Test-RoomExclusiveCpu($room) {
    $lim = Get-Field $room 'ExclusiveCpuIdle'; $cpu = Get-Field $room 'CpuPct'
    $null -ne $lim -and $null -ne $cpu -and [double]$cpu -ge [double]$lim
}
# The duty cycle's record of $need's class on the room's machine: @{ Until; WindowEnd; Cpu; Quiet; Backoff } or $null (none: Update-ExclusiveDuty fills it from a state file in the jobs folder).
# Until > 0: the back-off is on (UTC ticks of its end; the queue sets it only while that is in the future). WindowEnd: when the quiet time on the empty machine ends (0 = not counting).
function Get-RoomExclusiveDuty($room, $need) {
    $cls = "$(Get-Field $need 'Class')"; $d = Get-Field $room 'ExclusiveDuty'
    if (-not $cls -or $d -isnot [hashtable] -or -not $d.ContainsKey($cls)) { return $null }
    $d[$cls]
}
# MachineBackoff: the machine's back-off as the file has it (@{ Until; Cpu; Quiet; Backoff; Orphan }, none = no key), whatever classes this process's ranking has waiting: a ticket of another project carries its
# hold in its own fields (Get-TicketHoldMachine) and is released by it. The cycle is the machine's, so an exclusive need of any class is in back-off while it stands.
function Test-RoomMachineBackoff($room) { $b = Get-Field $room 'MachineBackoff'; [bool]($b -and [long]$b.Until -gt 0) }
function Test-RoomExclusiveBackoff($room, $need) {
    $d = Get-RoomExclusiveDuty $room $need
    if ($d) { return [bool]([long]$d.Until -gt 0) }
    [bool]($need -and $need.Exclusive -and (Test-RoomMachineBackoff $room))
}
function Get-ExclusiveBackoffWhy($room, $need) {
    $d = Get-RoomExclusiveDuty $room $need; if (-not $d) { $d = Get-Field $room 'MachineBackoff' }
    $min = [int][Math]::Round([double]$d.Quiet / 60.0, [MidpointRounding]::AwayFromZero); $back = [int][Math]::Round([double]$d.Backoff / 60.0, [MidpointRounding]::AwayFromZero)
    if ($d.Orphan) { return ("a run no lease explains on the empty machine for {0} min: other jobs run for {1} min, then it holds again" -f $min, $back) }
    "cpu {0} % on the empty machine for {1} min: other jobs run for {2} min, then it holds again" -f [int][Math]::Round([double]$d.Cpu, [MidpointRounding]::AwayFromZero), $min, $back
}
# Is the start of $need held by a load that is not ours? $ours = how many of our leases are on the machine. A gate of the machine's own load (Test-RoomForeignGate: CPU full, memory
# pressure) may be ours while a lease of ours runs, so it counts only with none there. An exclusive class is held while its duty cycle backs off (Test-RoomExclusiveBackoff: the back-off only
# lets the hold go, Test-JobFits still takes the job when the empty machine reads quiet). Where this is true no hold is worth keeping (a hold would only idle the machine).
function Test-NeedHeldByForeignLoad($need, $room, [int]$ours) {
    if (-not $room) { return $false }
    if ($ours -eq 0 -and (Test-RoomForeignGate $room)) { return $true }
    # A need for the whole machine that is no exclusive class has no duty cycle to release its hold, and a run no lease explains (an orphan) is no job of ours that ends by itself: the need cannot
    # start beside it (Test-JobFits), so it keeps no hold and its wait is unbounded (a Split entry opens, the other jobs fit around the orphan) for as long as the orphan is there. Whether our own
    # leases are there or not does not matter: the orphan stays when they have ended.
    # (so does a need over what the machine has even with none of our jobs, EmptyMemGb, which holds the orphan's memory by name: "full" beside it, and no lease of ours ends that)
    if ($need -and -not $need.Exclusive -and [int](Get-Field $room 'Orphans') -gt 0) {
        if (Test-NeedTakesWholeMachine $need $room) { return $true }
        $e = ConvertTo-BoundedNumber (Get-Field $room 'EmptyMemGb') (-1e6) 1e6
        if ($null -ne $e -and [double]$need.MemGb -gt $e + 1e-9) { return $true }
    }
    [bool]($need -and $need.Exclusive -and (Test-RoomExclusiveBackoff $room $need))
}
# The variables that carry an attempt's thread grant, from the presets the project lists (cargo: CARGO_BUILD_JOBS and RUST_TEST_THREADS, at most the machine's own
# CargoBuildJobs / TestThreads when set). No grant (0: unknown capacity, the dispatcher): the machine's own values; none: no key. Without a ranking there are no presets.
function Get-JobThreadEnv($need, $m, $Ranking = $null) {
    $out = [ordered]@{}
    # the GRANT, not the reservation: learned history may reserve fewer threads than the class grants (parallelism changes the run time and a test's behaviour)
    if (Test-PresetOn $Ranking 'cargo') { $e = Get-CargoThreadEnv $(if ($need) { @{ Threads = (Get-NeedGrant $need) } } else { $null }) $m; foreach ($k in $e.Keys) { $out[$k] = $e[$k] } }
    $out
}
# ---- is a machine reachable (the Fallback rule) ----
# How old a probe may be (seconds) and still say something about now.
function Get-ProbeTrustSeconds { 120 }
# How far a probe file's Time may lie in the future (seconds) before it counts as a clock that stepped back: such a file is not trusted.
function Get-ProbeClockSlackSeconds { 5 }
# The longest gap (seconds) from the START of one failed probe to the start of the next that still makes them one outage: a stalled probe takes
# ~125 s and one waiter probes the remotes in turn, so each remote comes round every ~250 s.
function Get-ProbeGapSeconds { 300 }

# Whether a machine counts as reachable for a class's Fallback (the dispatcher takes the job only when it does not): $probe is the cached answer
# (Ok, Time, DownSince, Stale), $nowT the time in UTC ticks, $fb the seconds of outage the Fallback needs, $downAt this process's own first
# failure (UTC ticks, 0 = none) for a probe that carries no DownSince (fake machines). The outage is measured up to the LAST PROBE (`Time`),
# not up to now: a probe file that stopped being written (another process held the lock, nobody polled) says nothing about the time since.
# A probe older than Get-ProbeTrustSeconds, or one marked `Stale`, is not trusted: the machine counts as reachable and the job waits.
function Test-MachineReachable($probe, [long]$nowT, [int]$fb, [long]$downAt = 0) {
    if ($probe -and $probe.Ok) { return $true }
    $num = { param($n) if ($probe -and $probe.PSObject.Properties[$n] -and "$($probe.$n)" -match '^\d{1,18}$') { [long]"$($probe.$n)" } else { [long]0 } }
    if ($probe -and $probe.PSObject.Properties['Stale'] -and $probe.Stale) { return $true }
    $time = & $num 'Time'; $since = & $num 'DownSince'
    if ($time -gt 0 -and (($nowT - $time) / 1e7) -gt (Get-ProbeTrustSeconds)) { return $true }
    if ($time -gt 0 -and (($nowT - $time) / 1e7) -lt -(Get-ProbeClockSlackSeconds)) { return $true }     # from the future: the clock stepped back
    if ($since -gt 0) {
        $end = if ($time -gt 0) { $time } else { $nowT }
        return ((($end - $since) / 1e7) -lt $fb)
    }
    if ($downAt -le 0) { return $true }
    (($nowT - $downAt) / 1e7) -lt $fb
}

# ---- time limit of an attempt ----
# max(3 x the class median on that machine + 120 s, 2 x the cold build there) (ranking Limit and Cold); 0 = none (the machine is not in the
# class table). the remote runner counts it from the moment the command runs. A hang past it is a completed, failed attempt (exit 124): never retried.
function Get-AttemptLimit([string]$class, [string]$machine, $Ranking) {
    $table = $Ranking.Classes[$class]
    if (-not $table -or -not $table.ContainsKey($machine)) { return 0 }
    $e = $table[$machine]
    $limit = (ConvertTo-NumberOrDefault $Ranking.Limit.Factor 3) * (ConvertTo-NumberOrDefault $e.Run 300) + (ConvertTo-NumberOrDefault $Ranking.Limit.PlusSeconds 120)
    if ($e.ContainsKey('Cold')) { $limit = [Math]::Max($limit, (ConvertTo-NumberOrDefault $Ranking.Limit.ColdFactor 2) * (ConvertTo-NumberOrDefault $e.Cold 0)) }
    [int][Math]::Min($limit, 1e9)
}
# A class table entry's expected seconds on a machine: Run + Sync (a Run or Sync that is no number is the default, 300 and 0: Get-RankingWarnings names it).
function Get-ClassRunScore($e) { (ConvertTo-NumberOrDefault $e.Run 300.0) + (ConvertTo-NumberOrDefault $e.Sync 0.0) }

# Seconds without any new log output after which a remote run is stopped (remote -NoProgress): the class entry's NoProgress (a long step prints
# output when the step ends, and a cold compile is silent for minutes); 0 = the remote runner's default (300 s).
function Get-AttemptNoProgress([string]$class, [string]$machine, $Ranking) {
    $table = $Ranking.Classes[$class]
    if (-not $table -or -not $table.ContainsKey($machine) -or -not $table[$machine].ContainsKey('NoProgress')) { return 0 }
    [int][Math]::Min([Math]::Max(0.0, (ConvertTo-NumberOrDefault $table[$machine].NoProgress 0)), 1e9)
}

# How many times an abandoned attempt is tried again on the same machine (the attempts are one more): 6 when the class's Fallback machine (the
# dispatcher) is left and the job waits for the real machine, else 2. The queue's messages and the decisions below use this one number.
function Get-SameRetryLimit([bool]$fallbackLeft) { if ($fallbackLeft) { 6 } else { 2 } }

# An abandoned attempt is tried again on the same machine (twice at most) only when it was a remote one (`ssh`: a dropped or stalled
# connection) and no other machine can run the class (an exclusive class with one worker). Never the dispatcher's (a missing admission stays missing).
function Test-RetrySameMachine([string]$transport, [int]$othersLeft, [int]$retriesDone) {
    $transport -eq 'ssh' -and $othersLeft -eq 0 -and $retriesDone -lt (Get-SameRetryLimit $false)
}

# Seconds without a poll answer after which a remote run is given up (remote -Lost): the class entry's `Lost`, else 60. A long run
# keeps going on the machine through a stalled SSH connection (its runner is detached), so it waits longer there.
function Get-AttemptLost([string]$class, [string]$machine, $Ranking) {
    $table = $Ranking.Classes[$class]
    if (-not $table -or -not $table.ContainsKey($machine) -or -not $table[$machine].ContainsKey('Lost')) { return 0 }
    [int][Math]::Min([Math]::Max(0.0, (ConvertTo-NumberOrDefault $table[$machine].Lost 0)), 1e9)
}

# Whether the class runs in the logged-on user's session of that machine (mq remote -Interactive: a hidden scheduled task): the class
# entry's `Interactive`. A class that opens windows (window tests, an exclusive timing run) fails in the SSH session and passes there.
function Get-AttemptInteractive([string]$class, [string]$machine, $Ranking) {
    $table = $Ranking.Classes[$class]
    [bool]($table -and $table.ContainsKey($machine) -and $table[$machine].ContainsKey('Interactive') -and (ConvertTo-RankingFlag $table[$machine].Interactive))
}

# The environment the runner sets for the command (mq remote -Env, the job file's `env`): the class entry's `Env`, `{root}` replaced by the
# machine's root: a class entry's `Env` is how a project points a job at a prepared folder on that machine (`{root}\data`) and says the job needs it.
# The runner sets the variables for the command only. The ranking's own `Env` is for every class on every worker (never the dispatcher: it has no
# build root); a class entry's wins.
function Get-AttemptEnv([string]$class, [string]$machine, $m, $Ranking) {
    $table = $Ranking.Classes[$class]
    $out = [ordered]@{}
    if (-not $table -or -not $table.ContainsKey($machine)) { return $out }
    $root = if ($m -and $m.PSObject.Properties['Root']) { "$($m.Root)".TrimEnd('\', '/') } else { '' }
    $all = if ($machine -ne (Get-DispatcherName $Ranking)) { $Ranking.Env } else { $null }
    $inHome = $m -and $m.PSObject.Properties['Os'] -and $m.Os -eq 'macos' -and $root.StartsWith('~/')
    foreach ($e in @($all, $table[$machine].Env)) {
        if ($e -isnot [hashtable]) { continue }
        foreach ($k in @($e.Keys | Sort-Object)) {
            $v = "$($e[$k])"
            # under a `~/` root a leading `{root}` stays for the job file (New-JobFile): the worker's home is not known here
            $keep = if ($inHome -and $v.StartsWith('{root}')) { 6 } else { 0 }
            $out[$k] = $v.Substring(0, $keep) + $v.Substring($keep).Replace('{root}', $root)
        }
    }
    $out
}

# The folder mode of the class on the machine, 'shared' (the worktree's one build folder) or 'per-run' (a folder of its own per run: `Checkout = 'per-run'` in the class entry,
# docs/scheduler.md "Checkout"). $Ranking is the class table (Import-Ranking). Anything but `per-run` is 'shared'. (Lived in lib/remote-lib.ps1 until the queue's decisions needed it alone.)
function Get-ClassCheckout([string]$class, [string]$machine, $Ranking) {
    $table = if ($Ranking -and $class -and $Ranking.Classes) { $Ranking.Classes[$class] } else { $null }
    if ($table -and $table.ContainsKey($machine) -and $table[$machine] -is [System.Collections.IDictionary] -and $table[$machine].ContainsKey('Checkout') -and "$($table[$machine].Checkout)".Trim().ToLowerInvariant() -eq 'per-run') { return 'per-run' }
    'shared'
}
# The folder mode a lease holds: the `checkout` its writer recorded (a direct run may be told `-Checkout shared` or `per-run` against its class entry), else its class's.
function Get-LeaseCheckout($lease, [string]$machine, $Ranking) {
    $c = "$(Get-Field $lease 'checkout')"
    if ($c -eq 'per-run' -or $c -eq 'shared') { return $c }
    Get-ClassCheckout "$(Get-Field $lease 'class')" $machine $Ranking
}
# Does a run of $worktree of $class on $machine have to wait for a run that holds the worktree's folder? Only a SHARED class takes the worktree's one folder (and its lock) there: a
# per-run class runs in `wt/<key>@<n>` under `lock/<key>@<n>`, so it neither waits for a shared run nor blocks one (docs/transport.md "Folders: shared and per-run"). $taken: the
# machine state's Worktrees, the worktrees of the runs that hold their shared folder there (Get-SharedWorktrees).
function Test-WorktreeTaken([string]$class, [string]$machine, [string]$worktree, $taken, $Ranking) {
    [bool]($worktree -and @($taken) -contains $worktree -and (Get-ClassCheckout $class $machine $Ranking) -eq 'shared')
}
# The worktrees of the leases that hold their worktree's shared folder on $machine (a lease of a per-run class holds none): what a machine state's `Worktrees` carries.
function Get-SharedWorktrees([object[]]$leases, [string]$machine, $Ranking) {
    @($leases | Where-Object { $_ } | Where-Object { (Get-LeaseCheckout $_ $machine $Ranking) -eq 'shared' } | ForEach-Object { $_.worktree })
}
# A class entry marked `Split`: the dispatcher of the classes that build or test. It takes the class only when every machine that
# could take the job is full or held (Test-SplitOpen), or, like a Fallback entry, while they are all unreachable.
function Test-SplitEntry([string]$class, [string]$machine, $Ranking) {
    $table = $Ranking.Classes[$class]
    if (Test-OverflowEntry $class $machine $Ranking) { return $true }      # (it differs only in when it opens)
    [bool]($table -and $table.ContainsKey($machine) -and $table[$machine].ContainsKey('Split') -and (ConvertTo-RankingFlag $table[$machine].Split))
}
# A class entry marked `Overflow`: the dispatcher takes the class when no other machine of it can take the job now or soon, and this controller has the room (Test-OverflowOpen).
function Test-OverflowEntry([string]$class, [string]$machine, $Ranking) {
    $table = $Ranking.Classes[$class]
    [bool]($table -and $table.ContainsKey($machine) -and $table[$machine].ContainsKey('Overflow') -and (ConvertTo-RankingFlag $table[$machine].Overflow))
}
# A class entry marked `Fallback` (the dispatcher of a class that stays on the workers) or `Split`: never a first choice, never the answer to an abandoned attempt (the
# retry rules below and the hold count it as "the dispatcher"); a plain Fallback entry runs the class only while every other machine of the class is unreachable or absent.
function Test-FallbackEntry([string]$class, [string]$machine, $Ranking) {
    $table = $Ranking.Classes[$class]
    if (Test-SplitEntry $class $machine $Ranking) { return $true }
    [bool]($table -and $table.ContainsKey($machine) -and $table[$machine].ContainsKey('Fallback') -and (ConvertTo-RankingFlag $table[$machine].Fallback))
}

# What follows an abandoned attempt: 'same' (the machine again), 'move' (the machine is excluded, the next capable one takes the job) or
# 'giveup' (exit 3). $realLeft = capable machines that are not Fallback entries, $fallbackLeft = the Fallback ones (the dispatcher).
# A Fallback machine runs a class only while the others are UNREACHABLE for FallbackSeconds, not because one attempt there was abandoned
# (busy now, a stalled push, nobody logged on, a 600 s slot wait, a lost poll): so with only Fallback machines left the job stays on its
# machine, a bounded number of times, and the offline rule decides when the dispatcher may take it.
function Get-RetryAfterAbandon([string]$transport, [bool]$isFallback, [int]$realLeft, [int]$fallbackLeft, [int]$retriesDone) {
    if ($transport -eq 'self' -or $isFallback -or $realLeft -gt 0) { return 'move' }
    if ($fallbackLeft -gt 0) { if ($retriesDone -lt (Get-SameRetryLimit $true)) { return 'same' } else { return 'giveup' } }
    if (Test-RetrySameMachine $transport 0 $retriesDone) { 'same' } else { 'move' }
}

# A remote result file ({code, infra, reason, peakMemMb, peakCores, avgCores, cpuSec, runSec, ...}) as an attempt's outcome. PeakMb is 0 (not measured) for
# a missing, non-numeric, fractional, out-of-range or negative `peakMemMb`; PeakCores, AvgCores, CpuSec and RunSec (doubles) are 0 for a missing, non-numeric,
# negative or absurd (over 10 million) value: the queue's journal write must never fail on a result it cannot read.
function ConvertTo-AttemptResult($res) {
    $peak = [long]0
    $raw = if ($res -and $res.PSObject.Properties['peakMemMb']) { $res.peakMemMb } else { $null }
    if ($null -ne $raw) {
        $v = [long]0
        if ([long]::TryParse("$raw", [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { $peak = [Math]::Max([long]0, $v) }
    }
    $fig = {
        param($name)
        $raw = if ($res -and $res.PSObject.Properties[$name]) { $res.$name } else { $null }
        $d = [double]0
        if ($null -ne $raw -and "$raw" -notmatch '[eE]' -and [double]::TryParse("$raw", [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d) -and $d -gt 0 -and $d -le 1e7) { $d } else { [double]0 }
    }
    @{ Code = [int]$res.code; Abandoned = [bool]$res.infra; Reason = "$($res.reason)"; PeakMb = $peak
       PeakCores = (& $fig 'peakCores'); AvgCores = (& $fig 'avgCores'); CpuSec = (& $fig 'cpuSec'); RunSec = (& $fig 'runSec') }
}

# ---- prune guard ----
# The controller's worktree list (normalised paths) must name the current worktree; an empty or wrong list would make every remote folder
# look orphaned.
function Test-PruneKeep([string[]]$keep, [string]$current) {
    @($keep | Where-Object { $_ }).Count -gt 0 -and (@($keep) -contains $current)
}
# ---- placement ----
# $states: Name, Free, FreeSlots, Worktrees (worktrees running or assigned there), and optionally Machine and Room (Get-MachineRoom: the job must
# FIT it, Test-JobFits; a state without a Room is full when FreeSlots < 1). The best free capable machine for the class:
# lowest Run + Sync (+ the dispatcher's penalty). A machine that holds the same worktree is skipped (cargo's build lock would serialise
# them). $only forces one machine whatever the class (job -Local). Returns $null when none: wait in the queue.
# $names (optional): the machines that may take jobs (the enabled ones + the dispatcher). A machine of the class table that is not among them cannot be
# alive (it is not configured, or disabled, or invalid); without $names every machine of the table counts as possibly alive.
# $held (optional): machine -> @{ Id; Class } of the ticket that holds it (Get-Assignments); a machine held by another ticket is skipped. $why
# (optional hashtable, filled): machine -> the short text of why the job does not fit or is held there. $ticketId: the caller's own ticket.
# $pinned (optional): the machines the caller named (mq job -Machine a,b; kept in the ticket, so every dispatcher sees the pin): no other machine takes the job.
# $splitWait (optional scriptblock machines -> @{ Machine; Seconds }): the wait for the machines that are full (Get-Assignments makes it from the queue's state); a Split
# entry (the dispatcher) takes a job from them only when that wait is over SplitWaitMinutes (60). Without it nothing splits.
# `$why['_split']` gets the reason text ("builder wait ~75 min > 60") of a job that went to the dispatcher that way.
function Get-Placement([string]$class, [object[]]$states, $Ranking, [string[]]$exclude = @(), [string]$worktree = '', [string]$only = '', $names = $null, $held = $null, $why = $null, [string]$ticketId = '', [string[]]$pinned = @(), [scriptblock]$splitWait = $null, $Durations = $null, $ticket = $null) {
    $table = $Ranking.Classes[$class]
    $pinned = @($pinned | Where-Object { $_ })
    # $ticket (optional): its learning key gives the need its history (Get-TicketNeed); without it, the class's need
    $needOn = { param($mach, $cap) if ($ticket) { Get-TicketNeed $ticket $mach $Ranking $cap } else { Get-JobNeed $class $mach $Ranking $cap } }
    $best = $null; $bestScore = [double]::MaxValue
    $jumps = @{}
    # Two passes: the machines that are not a `Split` entry first; the Split entry (the dispatcher) only when none of them took the job, and then only
    # when Test-SplitOpen says every machine that could take it is full, held or gone, and (for full ones) the wait for them is over the limit. So a dispatcher
    # that is free never takes a job while a worker has room, or will have it within the hour.
    foreach ($pass in 1, 2) {
        if ($pass -eq 2 -and $best) { break }
        foreach ($s in $states) {
            $splitText = ''
            $isSplit = (-not $only) -and (Test-SplitEntry $class $s.Name $Ranking)
            if (($pass -eq 2) -ne $isSplit) { continue }
            if (-not $s.Free) { continue }
            $room = if ($s.PSObject.Properties['Room']) { $s.Room } else { $null }
            if (-not $room -and $s.FreeSlots -lt 1) { continue }
            if ($exclude -contains $s.Name) { continue }
            if ($pinned.Count -and $pinned -notcontains $s.Name) { continue }
            if ($only) { if ($s.Name -ne $only) { continue } }
            elseif (-not ($table -and $table.ContainsKey($s.Name))) { continue }
            if (Test-WorktreeTaken $class $s.Name $worktree $s.Worktrees $Ranking) { continue }
            if ($isSplit) {
                if (Test-OverflowEntry $class $s.Name $Ranking) {
                    $open = Test-OverflowOpen $class $s $states $Ranking $exclude $names $pinned $splitWait
                    if (-not $open.Open) { if ($why -is [hashtable]) { $why[$s.Name] = "$($open.Why)" }; continue }
                    $splitText = "$($open.Text)"
                }
                else { $open = Test-SplitOpen $class $states $Ranking $exclude $worktree $names $pinned }
                if (-not $open.Open) { continue }
                if ($open.Split -and -not $splitText) {
                    $w = $null; if ($splitWait) { $w = & $splitWait @($open.Machines) }
                    if ($null -eq $w) { continue }
                    $limit = Get-SplitWaitSeconds $Ranking
                    $lim = Format-WaitMinutes $limit
                    if ([double]$w.Seconds -le $limit) {
                        if ($why -is [hashtable]) { $why[$s.Name] = "$($w.Machine) wait ~$(Format-WaitMinutes ([double]$w.Seconds)) min <= $lim" }
                        continue
                    }
                    $splitText = "$($w.Machine) wait ~$(Format-WaitMinutes ([double]$w.Seconds) $true) min > $lim"
                }
                # the dispatcher's slot is shared (its admission hook, DispatcherHold): a split job does not queue behind a run
                # that is not ours (the state's DispatcherHold is the reason text, '' = free); the offline fallback does not look at it (nothing else can run the job)
                if ($open.Split -and $s.PSObject.Properties['DispatcherHold'] -and "$($s.DispatcherHold)") {
                    if ($why -is [hashtable]) { $why[$s.Name] = "$($s.DispatcherHold)" }
                    continue
                }
            }
            # A class entry marked `Fallback` (the dispatcher of a class that must stay on the workers): the machine runs it only while every other machine of the class is
            # unreachable or absent (a state's `Reachable` = $false; a state without one is reachable, and a machine of the class that exists ($names) but has no
            # state at all, a machine nobody probed, counts as alive). Busy, excluded, "dropped a job" or without a slot all still mean ALIVE: the job
            # waits, it does not run on the dispatcher (remote by default; the dispatcher only when the workers are gone). A disabled or invalid machine is not in $names: gone.
            elseif (-not $only -and (Test-FallbackEntry $class $s.Name $Ranking)) {
                $alive = @($table.Keys | Where-Object {
                    $n = $_
                    if ($n -eq $s.Name -or (Test-FallbackEntry $class $n $Ranking)) { return $false }
                    if ($null -ne $names -and @($names) -notcontains $n) { return $false }
                    $st = @($states | Where-Object { $_.Name -eq $n }) | Select-Object -First 1
                    (-not $st) -or ($null -eq $st.PSObject.Properties['Reachable']) -or [bool]$st.Reachable
                })
                if ($alive.Count -gt 0) { continue }
            }
            # a machine held for an earlier ticket (it has waited too long and fits nowhere) takes no later one, except a job that still fits the room with the holder's need taken off it,
            # and a SHORT job inside the holder's jump budget (Test-ShortJobMayJump; the caller records the jump, `$why['_jump']`)
            if ($held -and $held.ContainsKey($s.Name) -and "$($held[$s.Name].Id)" -ne $ticketId) {
                # a holder that shares the machine (a gate, a launcher: not exclusive) loses nothing to a job that fits beside it: it passes (no jump to count: the holder's room stays free),
                # whatever its length; asked first, so a short job that fits beside the holder does not use up the holder's budget
                if (-not ($room -and (Test-JobBesideHolder (& $needOn $s.Machine $room.Capacity) $room $held[$s.Name] $s.Machine $Ranking))) {
                    $jump = Test-ShortJobMayJump $class $s $held[$s.Name] $Ranking $Durations $ticket
                    if ($jump.Allowed) {
                        $jumps[$s.Name] = @{ Holder = "$($held[$s.Name].Id)"; Seconds = [double]$jump.Seconds; Total = [double]$jump.Total; Machine = $s.Name }
                    } else {
                        if ($why -is [hashtable]) { $why[$s.Name] = "held for $($held[$s.Name].Class)" }
                        continue
                    }
                }
            }
            if ($room) {
                $fit = Test-JobFits (& $needOn $s.Machine $room.Capacity) $room
                if (-not $fit.Fits) { if ($why -is [hashtable]) { $why[$s.Name] = $fit.Why }; continue }
            }
            if ($splitText -and $why -is [hashtable]) { $why['_split'] = $splitText }
            $score = 0.0
            if ($table -and $table.ContainsKey($s.Name)) { $score = Get-ClassRunScore $table[$s.Name] }
            if ($s.Name -eq (Get-DispatcherName $Ranking)) { $score += (ConvertTo-NumberOrDefault (Get-DispatcherInfo $Ranking).Penalty 60.0) }
            if ($score -lt $bestScore -or ($score -eq $bestScore -and $best -and $s.Name -lt $best.Name)) { $best = $s; $bestScore = $score }
        }
    }
    if ($best -and $jumps.ContainsKey($best.Name) -and $why -is [hashtable]) { $why['_jump'] = $jumps[$best.Name] }
    if ($best) { $best.Name } else { $null }
}
# Does a job with $need fit beside the holder of a machine without taking the holder's room? The holder (@{ Id; Class; Ticket }) shares the machine (neither exclusive nor whole): the job
# must fit the room with the holder's need, and one more job, taken off it (Test-JobFits). A holder that needs the whole machine is not passed this way (Test-ShortJobMayJump).
function Test-JobBesideHolder($need, $room, $holder, $m, $Ranking) {
    if (-not $room -or -not $holder) { return $false }
    if ((Get-Field $holder 'Exclusive') -eq $true) { return $false }      # (a hold carried in its ticket is an exclusive class's, whatever this ranking says of the class)
    $ht = Get-Field $holder 'Ticket'
    $hr = Get-Field $holder 'Ranking'; if (-not $hr) { $hr = $Ranking }      # (the holder's own class table)
    $hn = if ($ht) { Get-TicketNeed $ht $m $hr $room.Capacity } else { Get-JobNeed "$(Get-Field $holder 'Class')" $m $hr $room.Capacity }
    if (Test-NeedTakesWholeMachine $hn $room) { return $false }
    $left = @{} + $room
    $left.Jobs = [int]$room.Jobs + 1
    if ($null -ne $room.MemGb) { $left.MemGb = [double]$room.MemGb - [double]$hn.MemGb }
    if ($null -ne $room.Threads) { $left.Threads = [int]$room.Threads - [int]$hn.Threads }
    if ($left.ContainsKey('Admitted') -and -not (Test-NeedKnown $hn.From $hn.Runs)) { $left.Admitted = [int]$room.Admitted + 1 }
    (Test-JobFits $need $left).Fits
}
# May a SHORT job go onto machine state $s although it is held for $holder (@{ Id; Class })? A job that has waited holds a machine, and with several
# jobs queued the holds chain, so a 30 s job waited behind all of them (behind exclusive gates, and behind a plain gate whose memory does not fit beside the running ones). So when the
# machine has room (the caller's fit test follows), a non-exclusive job whose median there is under Jobs.ShortJobSeconds (120; a command that matches a limit rule is never short: a `-Full` run
# is no short job of a short class, with history or none) goes first, never an exclusive class, before a holder of either kind, only while a job of ours is still on the machine
# (the drain: never into its empty quiet time), and only while the jumpers have added less than Jobs.JumpBudgetSeconds (300) of expected run time (their p90, not the
# median) to the holder's wait (`$s.Jumps` = @{ <holder id> = seconds }, the queue's lease\<machine>.jumps file, counted for this holder only): then the holder runs and no new
# short job jumps it, so a holder waits at most the budget longer. Pure.
# @{ Allowed; Seconds (this job's p90: what it adds to the holder's wait); Total (the holder's jump seconds with this job) }.
function Test-ShortJobMayJump([string]$class, $s, $holder, $Ranking, $Durations = $null, $ticket = $null) {
    $no = @{ Allowed = $false; Seconds = 0.0; Total = 0.0 }
    if ($Ranking.Needs -and $Ranking.Needs.ContainsKey($class) -and $Ranking.Needs[$class].ContainsKey('Exclusive') -and (ConvertTo-RankingFlag $Ranking.Needs[$class].Exclusive)) { return $no }
    $room = if ($s.PSObject.Properties['Room']) { $s.Room } else { $null }
    $m = if ($s.PSObject.Properties['Machine']) { $s.Machine } else { $null }
    $cap1 = $(if ($room) { $room.Capacity } else { $null })
    $need = if ($ticket) { Get-TicketNeed $ticket $m $Ranking $cap1 } else { Get-JobNeed $class $m $Ranking $cap1 }
    if (Test-NeedTakesWholeMachine $need $room) { return $no }
    # the machine is already empty (nothing of ours there; the holder waits for a fresh probe, for the CPU to read quiet, or for the back-off): jumps fill the DRAIN, not the quiet time. A jump now would
    # put a job there that ends the empty time (the quiet window of the duty cycle starts over, and the holder never reaches its back-off) or that a fresh probe has to see leave again, and the
    # budget does not count that: the holder goes first once it fits, and a back-off lets every job run
    # (a run no lease explains is no job of ours that a jump would wait behind: it does not make the machine "not empty")
    if ($room -and $null -ne (Get-Field $room 'Jobs') -and [int](Get-Field $room 'Jobs') - [int](Get-Field $room 'Orphans') -le 0) { return $no }
    $short = 120.0; $budget = 300.0
    if ($Ranking.Jobs) { $short = ConvertTo-NumberOrDefault $Ranking.Jobs.ShortJobSeconds 120.0 }
    if ("$env:MQ_SHORT_SECONDS" -match '^\d+(\.\d+)?$') { $short = [double]$env:MQ_SHORT_SECONDS }      # (the self test's knob: 0 = no job is short, the strict hold)
    if ($Ranking.Jobs) { $budget = ConvertTo-NumberOrDefault $Ranking.Jobs.JumpBudgetSeconds 300.0 }
    # a command that a limit rule sets apart (a `-Full` run of a short class) is a long job whatever its history says: with none, or one fast failure, the class's or the failure's numbers
    # would read short, and every such run would delay the holder by a whole run
    if (Get-DurationsKind $Durations $class (Get-Field $ticket 'Command')) { return $no }
    $stats = Get-RunStats $class "$($s.Name)" $Ranking $Durations
    if ([double]$stats.Median -ge $short) { return $no }
    # the budget counts the jumper's p90 (a slow run of a usually short job delays the holder by that, not by its median)
    $cost = [double]$stats.P90
    $used = 0.0
    if ($s.PSObject.Properties['Jumps'] -and $s.Jumps -is [Collections.IDictionary] -and $s.Jumps.Contains("$($holder.Id)")) { $used = [double]$s.Jumps["$($holder.Id)"] }
    if ($used + $cost -gt $budget + 1e-9) { return $no }
    @{ Allowed = $true; Seconds = $cost; Total = ($used + $cost) }
}
# May the Split entry (the dispatcher) of $class take a job now? @{ Open; Split }. Called only when no other machine could place the job. The machines that
# could ever run it (the class's other entries, the ones that exist, those the caller pinned) are looked at one by one:
#   unreachable for FallbackSeconds (a state's `Reachable` = $false)   -> gone: the dispatcher may take the job (the offline fallback; Split = $false)
#   no state (never probed), or not free (busy flag, CPU, battery, disk)  -> the job waits: somebody's call or an unknown, never "full"
#   free but running this worktree (cargo's lock would serialise)        -> the job waits for it
#   free but it did not take the job (no room, at its cap, held for an exclusive job) -> FULL: the dispatcher may take it (Split = $true)
# A machine the ticket was dropped from (exclude) is not looked at, unless every machine of the class is in that case: then an abandoned attempt
# is not "full" and the old rule holds (alive means wait). Pure.
function Test-SplitOpen([string]$class, [object[]]$states, $Ranking, [string[]]$exclude = @(), [string]$worktree = '', $names = $null, [string[]]$pinned = @()) {
    $table = $Ranking.Classes[$class]
    $pinned = @($pinned | Where-Object { $_ })
    $real = @($table.Keys | Where-Object { -not (Test-FallbackEntry $class $_ $Ranking) -and ($null -eq $names -or @($names) -contains $_) -and (-not $pinned.Count -or $pinned -contains $_) })
    $stateOf = { param($n) @($states | Where-Object { $_.Name -eq $n }) | Select-Object -First 1 }
    $alive = { param($n) $st = & $stateOf $n; (-not $st) -or ($null -eq $st.PSObject.Properties['Reachable']) -or [bool]$st.Reachable }
    $live = @($real | Where-Object { $exclude -notcontains $_ })
    if ($live.Count -eq 0) { return @{ Open = (@($real | Where-Object { & $alive $_ }).Count -eq 0); Split = $false; Machines = @() } }
    $full = @()
    foreach ($n in $live) {
        if (-not (& $alive $n)) { continue }
        $st = & $stateOf $n
        if (-not $st -or -not $st.Free) { return @{ Open = $false; Split = $false; Machines = @() } }
        if (Test-WorktreeTaken $class $n $worktree $st.Worktrees $Ranking) { return @{ Open = $false; Split = $false; Machines = @() } }
        $full += $n
    }
    @{ Open = $true; Split = ($full.Count -gt 0); Machines = $full }
}
# May the Overflow entry (the dispatcher, state $d) of $class take a job now? @{ Open; Split; Text (the placement's reason) } or @{ Open = $false; Why }. Unlike a Split entry it does not
# wait for a machine that is not free (busy flag, disk, battery, unreachable) or that dropped the job: only for one that is expected to take the job within OverflowWaitMinutes
# ($splitWait's estimate). The controller itself must have the room: CPU under OverflowCpuPct and free memory for the class ($d.Load, Get-ControllerLoad's; no reading = no room).
function Test-OverflowOpen([string]$class, $d, [object[]]$states, $Ranking, [string[]]$exclude = @(), $names = $null, [string[]]$pinned = @(), [scriptblock]$splitWait = $null) {
    $table = $Ranking.Classes[$class]
    $pinned = @($pinned | Where-Object { $_ })
    $real = @($table.Keys | Where-Object { -not (Test-FallbackEntry $class $_ $Ranking) -and ($null -eq $names -or @($names) -contains $_) -and (-not $pinned.Count -or $pinned -contains $_) } | Sort-Object)
    $ask = @(); $gone = @()
    foreach ($n in $real) {
        if ($exclude -contains $n) { $gone += "$n dropped the job"; continue }
        $st = @($states | Where-Object { $_.Name -eq $n }) | Select-Object -First 1
        if (-not $st) { return @{ Open = $false; Why = "waits for the probe of $n" } }
        if ($st.Free) { $ask += $n }
        else { $gone += "$n $(if ($st.PSObject.Properties['NotFree'] -and "$($st.NotFree)") { Get-ShortWhy "$($st.NotFree)" } else { 'not free' })" }
    }
    $info = Get-DispatcherInfo $Ranking
    $text = if ($gone.Count) { $gone -join ', ' } else { 'no other machine of the class' }
    if ($ask.Count) {
        $limit = [Math]::Max(0.0, (ConvertTo-NumberOrDefault $info.OverflowWaitMinutes 2.0) * 60.0)
        $w = $null; if ($splitWait) { $w = & $splitWait $ask }
        if ($null -eq $w) { return @{ Open = $false; Why = 'no wait estimate' } }
        if ([double]$w.Seconds -le $limit) { return @{ Open = $false; Why = "$($w.Machine) wait ~$(Format-WaitMinutes ([double]$w.Seconds)) min <= $(Format-WaitMinutes $limit)" } }
        $text = "$($w.Machine) wait ~$(Format-WaitMinutes ([double]$w.Seconds) $true) min > $(Format-WaitMinutes $limit)"
    }
    $load = if ($d.PSObject.Properties['Load']) { $d.Load } else { $null }
    if (-not $load -or $null -eq $load.CpuPct -or $null -eq $load.MemFreeGb) { return @{ Open = $false; Why = "the controller's load is unknown" } }
    $maxCpu = ConvertTo-NumberOrDefault $info.OverflowCpuPct 60.0
    if ([double]$load.CpuPct -ge $maxCpu) { return @{ Open = $false; Why = "controller busy: cpu $($load.CpuPct) % (limit $maxCpu)" } }
    # (the dispatcher has no resource model: the class's need is read as for a worker of no known size)
    $need = [double](Get-JobNeed $class ([pscustomobject]@{ Name = $d.Name }) $Ranking).MemGb
    if ([double]$load.MemFreeGb -lt $need) { return @{ Open = $false; Why = "controller busy: $(Format-Gb $load.MemFreeGb) GB free, needs $(Format-Gb $need)" } }
    @{ Open = $true; Split = $true; Text = $text }
}
# ---- the wait for the other machines (the dispatcher takes a job only when it would otherwise wait longer than SplitWaitMinutes) ----
# The Dispatcher's SplitWaitMinutes (60), in seconds; MQ_SPLIT_WAIT_MINUTES overrides it (0 = any wait).
function Get-SplitWaitSeconds($Ranking) {
    if ("$env:MQ_SPLIT_WAIT_MINUTES" -match '^\d+(\.\d+)?$') { return [double]$env:MQ_SPLIT_WAIT_MINUTES * 60.0 }
    # (a SplitWaitMinutes that is text, as '1h', is the default, 60: Get-RankingNumberWarnings names it)
    [Math]::Min((ConvertTo-NumberOrDefault (Get-DispatcherInfo $Ranking).SplitWaitMinutes 60.0) * 60.0, 1e9)
}
# The seconds one job of $class is expected to run on $machine: the measured median ($Durations: "<class>|<machine>" -> seconds, from the job journal's
# finished jobs, Get-JournalRunStats), else the ranking's `Run`, else 300. Pure.
function Get-ExpectedRunSeconds([string]$class, [string]$machine, $Ranking, $Durations = $null) { (Get-RunStats $class $machine $Ranking $Durations).Median }
# @{ Median; P90 } in seconds for one job of $class on $machine. $Durations: "<class>|<machine>" -> @{ Median; P90 } (Get-JournalRunStats: ALL the finished runs of
# the class there, the ones that failed or hit the time limit as well as the passing ones: a failure is a run too, and a slow gate that fails is still a gate that took
# its time) or a plain number (the median and the p90 both: tests). $kind (Get-CommandKind: the limit rule a command matches, '' = none): the table's "<class>|<machine>|<kind>"
# entry first, so a command that a limit rule sets apart (a `-Full` gate) is not judged by the class's usual, much shorter run; no entry of the kind: the class's.
# A command of no kind ('') in a table made with rules is judged by "<class>|<machine>|" first (the runs that matched no rule: the class's own entry also holds the kind's long runs), then the class's.
# No history: the ranking's `Run` for both, else 300.
function Get-RunStats([string]$class, [string]$machine, $Ranking, $Durations = $null, [string]$kind = '') {
    $med = $null; $p90 = $null
    if ($Durations) {
        $first = if ($kind) { "$class|$machine|$kind" } elseif ($Durations.ContainsKey('@rules')) { "$class|$machine|" } else { $null }
        foreach ($k in @($first, "$class|$machine")) {
            if (-not $k -or -not $Durations.ContainsKey($k)) { continue }
            $v = $Durations[$k]
            if ($v -is [Collections.IDictionary]) { $med = ConvertTo-OptionalNumber $v['Median']; $p90 = ConvertTo-OptionalNumber $v['P90'] } else { $med = ConvertTo-OptionalNumber $v; $p90 = $med }
            if ($null -ne $med -and $med -gt 0) { break }
        }
    }
    if ($null -eq $med -or $med -le 0) {
        $t = $Ranking.Classes[$class]
        $med = if ($t -and $t.ContainsKey($machine) -and $t[$machine].ContainsKey('Run')) { ConvertTo-NumberOrDefault $t[$machine].Run 300.0 } else { 300.0 }
        $p90 = $med
    }
    if ($null -eq $p90 -or $p90 -lt $med) { $p90 = $med }
    @{ Median = [double]$med; P90 = [double]$p90 }
}
# The limit rules (Limits.Rules, job-limits.ps1) that set a kind of command apart: those with a Match and a Limit over 0, in order, as @{ Class (when the rule has one); Match }.
function Get-KindRules($Limits) {
    foreach ($r in @($Limits.Rules)) {
        if ($r -isnot [hashtable] -or -not $r.ContainsKey('Match') -or -not $r.ContainsKey('Limit')) { continue }
        $rl = 0; try { $rl = [int]$r.Limit } catch { }
        if ($rl -le 0) { continue }
        $k = @{ Match = "$($r.Match)" }; if ($r.ContainsKey('Class')) { $k.Class = "$($r.Class)" }
        $k      # (one rule per output item: the caller makes the array)
    }
}
# The kind of a command: the Match text of the first of $Rules (Get-KindRules) that fires for its class and its words (joined by one space, as Get-ClassLimit reads them), else ''.
# A rule that gives a command its own time limit says the command is a different job (a `-Full` gate runs for a multiple of the plain one), so its run statistics are kept apart.
function Get-CommandKind([string]$class, $Command, $Rules) {
    $text = (@($Command) | ForEach-Object { "$_" }) -join ' '
    foreach ($r in @($Rules | Where-Object { $_ })) {
        if ($r.ContainsKey('Class') -and "$($r.Class)" -ne $class) { continue }
        $hit = $false; try { $hit = ($text -match "$($r.Match)") } catch { }      # (a Match that is no regular expression fires nowhere, as it has no limit either)
        if ($hit) { return "$($r.Match)" }
    }
    ''
}
# The kind of a command by the rules the duration table carries (its '@rules' entry, Get-JournalRunStats), '' when it carries none.
function Get-DurationsKind($Durations, [string]$class, $Command) {
    if (-not $Durations -or -not $Durations.ContainsKey('@rules')) { return '' }
    Get-CommandKind $class $Command $Durations['@rules']
}
# Seconds a RUNNING job still has: max(60, p90 - elapsed, a quarter of the time it has run). Past its p90 it is slower than nine in ten of its kind and nothing says when it
# ends, so a quarter of the time it has run is left: the estimate grows with the run and never reads "almost over" (and it has no step at the p90: the p90's remainder and the quarter meet
# there). $limit (the attempt's time limit, a lease's `limit`; 0 = not known): the run stops at it, so no more than `limit - elapsed` is left (at least 60 s), else a run far past its p90
# near its limit would be counted for a quarter of its age, and an old lease or a clock step would read as hours.
function Get-RemainingSeconds($stats, [double]$elapsed, [double]$limit = 0) {
    $left = [Math]::Max([double]$stats.P90 - $elapsed, 0.25 * $elapsed)
    if ($limit -gt $elapsed) { $left = [Math]::Min($left, $limit - $elapsed) }
    [Math]::Max(60.0, $left)
}
# Seconds until $ticket could be admitted on machine state $s: a small simulation of the machine. Running: its leases ($s.Leases: class, command, admitted), each with its
# remaining time (Get-RemainingSeconds: the p90 of its KIND there (the class's, when the command matches no limit rule or the kind has no history) less the time it has run, at
# least 60 s; past the p90 a quarter of the time it has run, within the lease's time limit); a room that shows jobs no lease explains (other sessions') counts them as half a run of the ticket's class. A waiting
# ticket that starts runs for the median of its kind. Queue: the tickets $ahead (the waiting ones
# before it that would take this machine) in order, then $ticket. Only QUEUED tickets count: a gate nobody has started yet is invisible to the estimate.
# Each start needs the job to FIT the room that is left (Test-JobFits: memory, threads, cap, and the exclusive classes need the empty machine and keep everything
# else out while they run: gates are serial); a normal job that does not fit lets the later ones try (list scheduling), an exclusive or whole-machine one that
# does not fit stops the line (the hold). [double]::PositiveInfinity = it can never start here. Pure: $now is a parameter.
# $Cache (optional hashtable, shared by the calls of one round of Get-Assignments): the need and the run statistics of a class on this machine do not change within the
# round, so they are worked out once per class and machine, not once per simulated start.
function Get-MachineWaitSeconds($ticket, $s, [object[]]$ahead, $Ranking, $Durations, [datetime]$now, $Cache = $null) {
    $name = "$($s.Name)"; $nowT = $now.ToUniversalTime().Ticks
    $room = if ($s.PSObject.Properties['Room']) { $s.Room } else { $null }
    $m = if ($s.PSObject.Properties['Machine']) { $s.Machine } else { $null }
    $cap = if ($room) { $room.Capacity } else { $null }
    # $tk (optional): a waiting ticket, whose learning key gives its need its history (Get-TicketNeed); without it, the class's need
    $needOf = { param($cls, $tk = $null)
        $k = "n|$name|$cls$(if ($tk) { '|' + $tk.Id })"
        if ($null -ne $Cache -and $Cache.ContainsKey($k)) { return $Cache[$k] }
        $v = if ($tk) { Get-TicketNeed $tk $m $Ranking $cap } else { Get-JobNeed "$cls" $m $Ranking $cap }
        if ($null -ne $Cache) { $Cache[$k] = $v }
        $v }
    # $cmd (optional): the command of a lease or a ticket; the kind it falls in (Get-DurationsKind) gives its statistics, else the class's
    $statsOf = { param($cls, $cmd = '')
        $kind = Get-DurationsKind $Durations "$cls" $cmd
        $k = "s|$name|$cls|$kind"
        if ($null -ne $Cache -and $Cache.ContainsKey($k)) { return $Cache[$k] }
        $v = Get-RunStats "$cls" $name $Ranking $Durations $kind
        if ($null -ne $Cache) { $Cache[$k] = $v }
        $v }
    $run = New-Object Collections.ArrayList
    $leases = @(); if ($s.PSObject.Properties['Leases'] -and $s.Leases) { $leases = @($s.Leases) }
    foreach ($l in $leases) {
        $cls = "$(Get-MachineProp $l 'class')"; $adm = ConvertTo-OptionalTicks (Get-MachineProp $l 'admitted')
        $el = if ($adm -gt 0) { [Math]::Max(0.0, ($nowT - $adm) / 1e7) } else { 0.0 }
        # what the lease reserved (memGb, threads, exclusive), else its class's need
        $ln = & $needOf $cls
        $lm = ConvertTo-BoundedNumber (Get-MachineProp $l 'memGb') 0 1e6; $lt = ConvertTo-BoundedNumber (Get-MachineProp $l 'threads') 0 4096; $lx = Get-MachineProp $l 'exclusive'
        $need = @{ MemGb = $(if ($null -ne $lm) { $lm } else { $ln.MemGb }); Threads = $(if ($null -ne $lt) { [int]$lt } else { $ln.Threads }); Exclusive = $(if ($null -ne $lx) { [bool]$lx } else { [bool]$ln.Exclusive }); Whole = [bool]$ln.Whole }
        if (Test-LeaseTookWholeMachine $l $need.MemGb $cap) { $need.Whole = $true }
        $ll = ConvertTo-BoundedNumber (Get-MachineProp $l 'limit') 0 1e9
        [void]$run.Add(@{ End = (Get-RemainingSeconds (& $statsOf $cls "$(Get-MachineProp $l 'command')") $el $(if ($null -ne $ll) { [double]$ll } else { 0.0 })); Need = $need })
    }
    # A gate that comes from what the machine does (a CPU over CpuFullPct in two probes, macOS memory pressure; Test-RoomForeignGate) holds every start while it lasts. With none of
    # our leases there nothing of ours can end it: the wait is infinite (the dispatcher may take the job). With ours, the CPU or the pressure may be theirs, so the clock starts
    # when the first of them ends.
    $gate = [bool]($room -and (Test-RoomForeignGate $room))
    if ($gate -and $leases.Count -eq 0) { return [double]::PositiveInfinity }
    # an exclusive class whose duty cycle backs off (Test-RoomExclusiveBackoff): the empty machine read loud for a whole quiet time, so the machine goes to other jobs and the wait for it is no wait
    # that a cycle of 30 minutes ends (the hold may come back to a CPU that is loud again): infinite, as a foreign load that never ends was (the dispatcher may take the job); the Split entry opens
    # at the first back-off. On the empty machine whose CPU is not quiet yet, the rest of the quiet time (then the back-off starts: the wait is longer, but that is not known yet)
    $tn = & $needOf "$($ticket.Class)" $ticket
    if ($room -and $tn.Exclusive) {
        $dty = Get-RoomExclusiveDuty $room $tn
        if ($dty -and [long]$dty.Until -gt 0) { return [double]::PositiveInfinity }
        # (a run no lease explains counts as the loud CPU does: it ends the quiet time with a back-off, never an estimate of "half a run" that a Split entry would wait out)
        $orph = [int](Get-Field $room 'Orphans')
        if ($leases.Count -eq 0 -and [int]$room.Jobs - $orph -eq 0 -and -not $room.Heavy -and [int](Get-Field $room 'ClosedAfterProbe') -eq 0 -and ((Test-RoomExclusiveCpu $room) -or $orph -gt 0)) {
            if ($dty -and [long]$dty.WindowEnd -gt 0) { return [Math]::Max(0.0, ([long]$dty.WindowEnd - $nowT) / 1e7) }
            return (Get-ExclusiveQuietSeconds $Ranking)      # (no duty record: the whole quiet time)
        }
    }
    if ($room -and (Test-NeedHeldByForeignLoad $tn $room $leases.Count)) { return [double]::PositiveInfinity }
    $gateUntil = 0.0; if ($gate) { $gateUntil = [double]($run | ForEach-Object { $_.End } | Measure-Object -Minimum).Minimum }
    # (the stand-ins are the orphans: Orphan marks them, the simulated room counts those still there)
    if ($room) { for ($i = $leases.Count; $i -lt [int]$room.Jobs; $i++) { [void]$run.Add(@{ End = 60.0 + 0.5 * [double](& $statsOf "$($ticket.Class)").Median; Need = (& $needOf ''); Orphan = $true }) } }
    $cap1 = if ($room) { [int]$room.Cap } else { 1 }
    # (memory overcommit: a running job takes 1/f of its reservation off the simulated room, as the probe term counts a measured job; none while one that took the whole machine runs)
    $over = if ($room -and $null -ne (Get-Field $room 'MemFreeGb')) { Get-MemOvercommit $Ranking } else { 1.0 }
    $roomAt = {
        $mem = $null; $thr = $null; $ex = $false
        if ($room -and $null -ne $room.EmptyMemGb) { $mem = [double]$room.EmptyMemGb }
        if ($room -and $null -ne $room.EmptyThreads) { $thr = [int]$room.EmptyThreads }
        $f = $over; foreach ($r in $run) { if ($r.Need.Whole) { $f = 1.0 } }
        foreach ($r in $run) { if ($null -ne $mem) { $mem -= [double]$r.Need.MemGb / $f }; if ($null -ne $thr) { $thr -= [int]$r.Need.Threads }; if ($r.Need.Exclusive) { $ex = $true } }
        @{ Jobs = $run.Count; Cap = $cap1; Exclusive = $ex; MemGb = $mem; EmptyMemGb = $(if ($room) { $room.EmptyMemGb } else { $null }); EmptyCommitGb = $(if ($room) { Get-Field $room 'EmptyCommitGb' } else { $null }); LeasesNoLine = $(if ($room) { Get-Field $room 'LeasesNoLine' } else { $null }); Capacity = $cap; Orphans = @($run | Where-Object { $_.Orphan }).Count; Threads = $thr; Heavy = [bool]($room -and $room.Heavy) }      # (Capacity, EmptyCommitGb and Orphans: the room the fit reads, as the real one; EmptyMemGb: a need above it waits for the machine to empty, Test-NeedTakesWholeMachine; a running heavy job stays: an exclusive job never starts beside it, so its wait there is infinite)
    }
    $queue = @(@($ahead | Where-Object { $_ }) + @($ticket))
    $t = 0.0
    for ($guard = 0; $guard -lt 1000; $guard++) {
        $left = @(); $stop = $false
        $blocked = $gate -and ($t + 1e-9 -lt $gateUntil)
        foreach ($q in $queue) {
            if ($stop -or $blocked) { $left += $q; continue }
            $need = & $needOf "$($q.Class)" $q
            $ra = & $roomAt; $qWhole = Test-NeedTakesWholeMachine $need $ra
            if ((Test-JobFits $need $ra).Fits) {
                if ("$($q.Id)" -eq "$($ticket.Id)") {
                    # a job that needs the whole machine waits for a probe that started after a lease of ours closed (Test-JobFits, 'waits for a fresh probe'): at most ProbeSeconds
                    if ($qWhole -and $room -and [int](Get-Field $room 'ClosedAfterProbe') -gt 0) { $pw = 30.0; if ($Ranking.Free -is [hashtable] -and $null -ne (ConvertTo-OptionalNumber $Ranking.Free.ProbeSeconds)) { $pw = [double](ConvertTo-OptionalNumber $Ranking.Free.ProbeSeconds) }; return [Math]::Max($t, $pw) }
                    return $t
                }
                if ($qWhole) { $need = @{} + $need; $need.Whole = $true }      # (a copy: the need is cached)
                [void]$run.Add(@{ End = $t + [double](& $statsOf "$($q.Class)" "$(Get-Field $q 'Command')").Median; Need = $need })
            } else { $left += $q; if ($qWhole) { $stop = $true } }
        }
        $queue = $left
        if ($run.Count -eq 0) { return [double]::PositiveInfinity }
        $t = [double](($run | ForEach-Object { $_.End } | Measure-Object -Minimum).Minimum)
        $done = @($run | Where-Object { $_.End -le $t + 1e-9 }); foreach ($d in $done) { [void]$run.Remove($d) }
    }
    [double]::PositiveInfinity
}
# Minutes as the reasons print them ("~75"), "999+" for a machine that can never take the job.
# $up: round up (the text of a wait OVER the limit: 3601 to 3629 s must never read "~60 min > 60").
function Format-WaitMinutes([double]$seconds, [bool]$up = $false) {
    if ([double]::IsInfinity($seconds) -or $seconds -ge 59940) { return '999+' }
    if ($up) { return [string][int][Math]::Ceiling($seconds / 60.0 - 1e-9) }
    [string][int][Math]::Round($seconds / 60.0, [MidpointRounding]::AwayFromZero)
}
# Does ticket $a count toward the queue of machine $n? Its class can run there, it was not dropped there or pinned away, it is no -Local ticket, and $n is its first
# choice among the machines that are free now (a build ticket is the first machine's, the next only when the first is not an option).
# $FirstChoice: the ticket's first choice when the caller has worked it out already (Get-Assignments: once per ticket and round); '?' = work it out here. $NowT: the clock for Get-FirstChoice.
# A ticket that carries its hold (Get-TicketCarriedOrder) leans on the machine it holds whatever this ranking says of its class: the table is the queuing process's, and a reader without the class
# must count the held ticket in its estimates all the same.
function Test-TicketLeansOn($a, [string]$n, [object[]]$states, $Ranking, [string]$FirstChoice = '?', [long]$NowT = 0, $MemCache = $null) {
    if ("$($a.Only)") { return $false }
    if (@(Get-TicketCarriedOrder $a $Ranking $NowT).Count -eq 0) {
        $tb = $Ranking.Classes["$($a.Class)"]
        if (-not $tb -or -not $tb.ContainsKey($n)) { return $false }
    }
    if (@($a.Exclude) -contains $n) { return $false }
    $pin = @(Get-TicketPinned $a); if ($pin.Count -and $pin -notcontains $n) { return $false }
    # a ticket that skips the machine for its toolchain does not wait on it (Get-TicketToolchainRefusal)
    $ns = @($states | Where-Object { $_.Name -eq $n }) | Select-Object -First 1
    if ($ns -and (Get-TicketToolchainRefusal $a $ns)) { return $false }
    if ($ns -and (Get-TicketMemoryRefusal $a $ns $Ranking $MemCache)) { return $false }      # (nor one whose memory could never hold its class; $MemCache: the round's, Get-Assignments')
    $fc = if ($FirstChoice -eq '?') { Get-FirstChoice $a $states $Ranking $NowT } else { $FirstChoice }
    "$fc" -eq $n
}
# Machines that could ever run the class (not excluded): zero means the job can never be placed.
function Get-CapableMachines([string]$class, [string[]]$machineNames, $Ranking, [string[]]$exclude = @(), [string]$only = '', [string[]]$pinned = @()) {
    $pinned = @($pinned | Where-Object { $_ })
    if ($only) { return @($machineNames | Where-Object { $_ -eq $only -and $exclude -notcontains $_ }) }
    $table = $Ranking.Classes[$class]
    if (-not $table) { return @() }
    @($machineNames | Where-Object { $table.ContainsKey($_) -and $exclude -notcontains $_ -and (-not $pinned.Count -or $pinned -contains $_) })
}
# The macOS machines that cannot start this command: Windows PowerShell, cmd or a .exe, .cmd, .bat or .ps1 file as machine $m gets it ($CommandOn: the project's hook may have changed it).
# None when no other machine of the class is left: the job then goes where it was sent.
function Get-WindowsOnlyRefused([string]$class, [object[]]$Machines, $Ranking, [scriptblock]$CommandOn) {
    $table = $Ranking.Classes[$class]
    if (-not $table) { return @() }
    $mine = @($Machines | Where-Object { $_ -and $table.ContainsKey("$($_.Name)") })
    $bad = @($mine | Where-Object { $_.Os -eq 'macos' -and "$(@(& $CommandOn $_)[0])" -match '(^|[\\/])(powershell|cmd)$|\.(exe|cmd|bat|ps1)$' } | ForEach-Object { "$($_.Name)" })
    if ($bad.Count -lt $mine.Count) { $bad } else { @() }
}
# The machines a ticket is pinned to (mq job -Machine a,b): the ticket's `Pinned`; none for a ticket without one (an older queue version, tests).
function Get-TicketPinned($t) { if ($t -and $t.PSObject.Properties['Pinned'] -and $null -ne $t.Pinned) { @(@($t.Pinned) | Where-Object { $_ } | ForEach-Object { "$_" }) } else { @() } }

# ---- fairness ----
# Tickets: Id, Time (UTC ticks), Worktree, Class, Group, Exclude, Only, Turn. Turn = how many older tickets of the same worktree
# were alive (waiting or running) when this one was made (the atoms of one `-Spread` check share a Group and count as one); it is
# fixed in the ticket, so a worktree's second job still waits for the other worktrees' first jobs after its first one ended
# (round robin). A ticket without Turn (tests) gets it from the older tickets that are in the list. Order = (turn, time, id).
function Get-NewTicketTurn([object[]]$live, [string]$worktree, [string]$group) {
    $mine = @($live | Where-Object { "$($_.Worktree)" -eq $worktree })
    if ($group) { $g = $mine | Where-Object { "$($_.Group)" -eq $group } | Select-Object -First 1; $gt = if ($g) { ConvertTo-OptionalNumber $g.Turn } else { $null }; if ($null -ne $gt -and -not [double]::IsNaN($gt) -and [Math]::Abs($gt) -lt 1e9) { return [int]$gt } }
    @($mine | ForEach-Object { if ($_.Group) { "g:$($_.Group)" } else { "t:$($_.Id)" } } | Select-Object -Unique).Count
}
function Get-TicketOrder([object[]]$tickets) {
    # (a Time or Turn that is no number, from a state file with a wrong type in it, reads as 0 / unset: the order never throws on it)
    $sorted = @($tickets | Sort-Object { ConvertTo-TicketTime $_.Time }, { "$($_.Id)" })
    $seen = @{}; $out = @()
    foreach ($t in $sorted) {
        $key = if ($t.Group) { "g:$($t.Group)" } else { "t:$($t.Id)" }
        $wt = "$($t.Worktree)"
        if (-not $seen.ContainsKey($wt)) { $seen[$wt] = New-Object Collections.ArrayList }
        if ($seen[$wt] -notcontains $key) { [void]$seen[$wt].Add($key) }
        $tn = if ($null -ne $t.PSObject.Properties['Turn']) { ConvertTo-OptionalNumber $t.Turn } else { $null }
        $turn = if ($null -ne $tn -and -not [double]::IsNaN($tn)) { [int][Math]::Max(-1e9, [Math]::Min(1e9, [Math]::Truncate($tn))) } else { $seen[$wt].IndexOf($key) }
        $out += [pscustomobject]@{ Ticket = $t; Turn = $turn }
    }
    @($out | Sort-Object { $_.Turn }, { ConvertTo-TicketTime $_.Ticket.Time }, { "$($_.Ticket.Id)" })
}
# Who gets which machine now: the tickets in fairness order take their best free machine from a copy of the states, the classes of Ranking.First
# tickets first (something else waits on them: a class that only the dispatcher can run). Every waiting process computes the same answer: the states come
# from the shared probe cache, whose `DownSince` (not a per-process clock) decides each state's `Reachable`.
# A state carries Machine and Room (Get-MachineRoom) when the caller knows the resources: each placement then takes the job's need from the room of the
# working copy, so the next ticket sees what is left. A state without a Room counts slots (FreeSlots), as before.
# The hold (docs/scheduler.md "The hold"): a ticket that fits nowhere and has waited Get-HoldSeconds holds its first-choice machine (the lowest score among
# the machines that are free, reachable and not a Fallback entry, where only room, cap or exclusivity stop it); the tickets after it in the order are not
# placed there. Only the first holder of a machine counts. The order: the Ranking.First classes, then those that have waited the hold time, then the younger ones (a
# holder must come before every ticket it holds against), each in fairness order. A ticket's `Pinned` machines are the only ones it uses or holds. $now is the clock (UTC ticks of the ticket's Time are compared with it).
# Returns @{ Assign = ticket id -> machine name (absent = keeps waiting); Hold = machine -> @{ Id; Class }; Why = ticket id -> (machine -> short text) }.
#
# Cost: the wait estimate of the split is the one expensive step. Per round, each waiting ticket's first choice is worked out once and the needs and run statistics once
# per class and machine ($round). $EstCache (optional hashtable ticket id|machines -> the estimate, filled here) and $FreshFor (a ticket id): the admission under the
# machine's lock passes the estimates of the round outside the lock and the id of the ticket it admits, so under the lock only that ticket's estimate is computed again.
#
# $StopAfter (a ticket id): the loop ends once that ticket is decided. A ticket's answer depends on the tickets before it in the order only (they take machines and rooms from the working
# copy, and set holds, first), never on those after it, so a waiting process that wants its own answer stops there: the result then has no entry for the later tickets (their Assign, Why, Hold).
# Every waiting process asks every second, so the later half of the queue's work is not done N times.
function Get-Assignments([object[]]$tickets, [object[]]$states, $Ranking, $names = $null, [datetime]$now = [datetime]::MinValue, $Durations = $null, $EstCache = $null, [string]$FreshFor = '', [string]$StopAfter = '') {
    if ($now -eq [datetime]::MinValue) { $now = Get-Date }
    $round = @{}; $fcOf = @{}; $memRefused = @{}
    $copy = @($states | ForEach-Object {
        $room = $null
        if ($_.PSObject.Properties['Room'] -and $_.Room) { $room = @{} + $_.Room }
        $cs = [pscustomobject]@{ Name = $_.Name; Free = $_.Free; FreeSlots = [int]$_.FreeSlots; Reachable = $(if ($null -eq $_.PSObject.Properties['Reachable']) { $true } else { [bool]$_.Reachable })
            Machine = $(if ($_.PSObject.Properties['Machine']) { $_.Machine } else { $null }); Room = $room; Worktrees = New-Object Collections.ArrayList(, @($_.Worktrees))
            DispatcherHold = $(if ($_.PSObject.Properties['DispatcherHold']) { "$($_.DispatcherHold)" } else { '' })
            Jumps = $(if ($_.PSObject.Properties['Jumps'] -and $_.Jumps -is [Collections.IDictionary]) { $jc = @{}; foreach ($jk in $_.Jumps.Keys) { $jc["$jk"] = [double]$_.Jumps[$jk] }; $jc } else { $null })
            Leases = New-Object Collections.ArrayList(, @($(if ($_.PSObject.Properties['Leases'] -and $_.Leases) { @($_.Leases) } else { @() }))) }
        if ($_.PSObject.Properties['Rustc']) { $cs | Add-Member -NotePropertyName Rustc -NotePropertyValue "$($_.Rustc)" }      # (the probe's toolchain: Get-TicketToolchainRefusal)
        if ($_.PSObject.Properties['Toolchains']) { $cs | Add-Member -NotePropertyName Toolchains -NotePropertyValue $_.Toolchains }
        if ($_.PSObject.Properties['NotFree']) { $cs | Add-Member -NotePropertyName NotFree -NotePropertyValue $_.NotFree }      # (Test-OverflowOpen: why a machine is not free, and the controller's load)
        if ($_.PSObject.Properties['Load']) { $cs | Add-Member -NotePropertyName Load -NotePropertyValue $_.Load }
        $cs })
    $ordered = @(Get-TicketOrder $tickets)
    $nowT = $now.ToUniversalTime().Ticks; $holdSec = Get-HoldSeconds $Ranking
    $isOld = { param($o) (($nowT - (ConvertTo-TicketTime $o.Ticket.Time)) / 1e7) -ge $holdSec }
    # the classes of Ranking.First first; then the tickets that have waited the hold time (they may hold a machine, so every younger ticket must come after them: an
    # exclusive job's turn is usually 1, behind the first jobs of other worktrees, and would never hold a machine against them); each group in fairness order
    $first = @($ordered | Where-Object { @($Ranking.First) -contains "$($_.Ticket.Class)" }); $rest = @($ordered | Where-Object { @($Ranking.First) -notcontains "$($_.Ticket.Class)" })
    # the old group goes by age (time, id), not by turn: the oldest waiter is the one that is owed the machine, and a turn-0 ticket that is only a little
    # older than the hold time must not pass a holding gate; the young group keeps the fairness order
    # A waiting ticket without `Pinned` was made by an older queue version (New-Ticket always writes it). Its dispatcher knows only the fairness order, so it
    # waits for the tickets before it in that order. If this process put an older ticket first, each would wait for the other for ever and the machine would idle
    # (seen 2026-12-13 with old and new dispatchers side by side). While such a ticket waits, the fairness order is the only order.
    $legacy = @($tickets | Where-Object { $null -eq $_.PSObject.Properties['Pinned'] }).Count -gt 0
    if (-not $legacy) {
        $old = @($rest | Where-Object { & $isOld $_ } | Sort-Object { ConvertTo-TicketTime $_.Ticket.Time }, { "$($_.Ticket.Id)" })
        $rest = @($old + @($rest | Where-Object { -not (& $isOld $_) }))
    }
    $out = @{}; $holds = @{}; $whys = @{}; $jumped = @{}
    $rankOf = @{}      # (per ticket: Get-TicketRanking, another project's ticket is judged by its own class table)
    $waitingAhead = @()      # the tickets before this one that got no machine: the queue the wait estimate counts
    $stopNext = $false
    foreach ($o in ($first + $rest)) {
        if ($stopNext) { break }      # (the ticket the caller asked for was decided in the last turn)
        $t = $o.Ticket
        $rank = if ($t.PSObject.Properties['Def']) { Get-TicketRanking $t $Ranking } else { $Ranking }
        $rankOf["$($t.Id)"] = $rank
        $own = [object]::ReferenceEquals($rank, $Ranking)      # (the memory refusals are cached per class and machine: only for the reader's own definition)
        if ($StopAfter -and "$($t.Id)" -eq $StopAfter) { $stopNext = $true }
        $w = @{}
        # the machines this ticket may not use for its toolchain are not free for it (a copy of their state: the round's own is shared by the other tickets)
        # ... nor a machine whose memory could never hold the ticket's class (an empty machine has less room than the class needs: Get-MemoryRefusal), for good like a toolchain that differs
        $skip = @{}; foreach ($ss in $copy) { $why0 = Get-TicketToolchainRefusal $t $ss; if (-not $why0) { $why0 = Get-TicketMemoryRefusal $t $ss $rank $(if ($own) { $memRefused }) }; if ($why0) { $skip[$ss.Name] = $why0 } }
        $view = $copy
        # A machine the ticket's toolchain refuses for good (missing, or differs: the id does not change by itself) is gone for this ticket as the placement names have it (Get-PlacementNames drops
        # a machine blocked for good by the probe), so the class's Fallback and Split dispatcher entries take over at once: not unreachable for the machine's other tickets, only for this one.
        # Not so a machine whose toolchain is not probed yet (the next probe says).
        if ($skip.Count) { $view = @($copy | ForEach-Object { if ($skip.ContainsKey($_.Name)) { $v = $_.PSObject.Copy(); $v.Free = $false; $v.FreeSlots = 0; if ("$($skip[$_.Name])" -match '^(toolchain (missing|differs)|not enough memory)') { $v.Reachable = $false }; $v } else { $_ } }) }
        # the wait for the machines that are full, for a Split entry (the dispatcher): Get-MachineWaitSeconds on each of them, the shortest counts. The queue before the
        # ticket is the waiting tickets ahead that lean on the machine (Test-TicketLeansOn), the leases are the running jobs plus the ones placed in this round.
        $est = { param($machines)
            $ck = "$($t.Id)|$(@($machines) -join ',')"
            if ($null -ne $EstCache -and "$($t.Id)" -ne $FreshFor -and $EstCache.ContainsKey($ck)) { return $EstCache[$ck] }
            $bestW = $null
            foreach ($mn in @($machines)) {
                if ($skip.ContainsKey("$mn")) { continue }
                $ms = $copy | Where-Object { $_.Name -eq $mn } | Select-Object -First 1
                if (-not $ms) { continue }
                $ahead = @($waitingAhead | Where-Object { $ar = $rankOf["$($_.Id)"]; Test-TicketLeansOn $_ $mn $copy $ar $fcOf["$($_.Id)"] $nowT $(if ([object]::ReferenceEquals($ar, $Ranking)) { $memRefused }) })
                $sec = Get-MachineWaitSeconds $t $ms $ahead $rank $Durations $now $round
                # the worktree's shared folder is taken there: the job also waits for that run (only an Overflow entry asks then; Test-SplitOpen waits without an estimate)
                if (Test-WorktreeTaken "$($t.Class)" $mn "$($t.Worktree)" $ms.Worktrees $rank) {
                    foreach ($l in @($ms.Leases | Where-Object { "$(Get-Field $_ 'worktree')" -eq "$($t.Worktree)" })) {
                        $adm = ConvertTo-OptionalTicks (Get-Field $l 'admitted'); $ll = ConvertTo-BoundedNumber (Get-Field $l 'limit') 0 1e9
                        $left = Get-RemainingSeconds (Get-RunStats "$(Get-Field $l 'class')" $mn $Ranking $Durations) $(if ($adm -gt 0) { [Math]::Max(0.0, ($nowT - $adm) / 1e7) } else { 0.0 }) $(if ($null -ne $ll) { [double]$ll } else { 0.0 })
                        $sec = [Math]::Max($sec, $left)
                    }
                }
                # a machine the job cannot fit even empty (a load that is not ours holds the memory) gives no estimate: that load passes, the job waits for it
                # (except a machine a gate of its own load shuts and none of our jobs is on: nothing of ours can end that, so it is an unbounded wait, not "the load will pass")
                if ([double]::IsInfinity($sec)) {
                    if ($null -eq $bestW -and $ms.Room -and (Test-NeedHeldByForeignLoad (Get-TicketNeed $t $ms.Machine $rank $ms.Room.Capacity) $ms.Room @($ms.Leases).Count)) { $bestW = @{ Machine = $mn; Seconds = [double]::PositiveInfinity } }
                    continue
                }
                if ($null -eq $bestW -or [double]::IsInfinity([double]$bestW.Seconds) -or $sec -lt $bestW.Seconds) { $bestW = @{ Machine = $mn; Seconds = $sec } }
            }
            if ($null -ne $EstCache) { $EstCache[$ck] = $bestW }
            $bestW
        }      # (no GetNewClosure: a closure cannot see the functions the script dot-sourced; it is called from Get-Placement, inside this function's dynamic scope)
        $name = Get-Placement $t.Class $view $rank @($t.Exclude) "$($t.Worktree)" "$($t.Only)" $names $holds $w "$($t.Id)" (Get-TicketPinned $t) $est $Durations $t
        foreach ($sk in $skip.Keys) { if (-not "$($w[$sk])") { $w[$sk] = $skip[$sk] } }
        $whys["$($t.Id)"] = $w
        if (-not $name) { $waitingAhead += $t; $fcOf["$($t.Id)"] = [string](Get-FirstChoice $t $view $rank $nowT) }
        if ($name) {
            $s = $copy | Where-Object { $_.Name -eq $name }
            # a short job that went first on a machine held for a gate: the jump counts against the holder's budget (the next ticket of this round sees it)
            if ($w.ContainsKey('_jump')) { $jp = $w['_jump']; $jumped["$($t.Id)"] = $jp; if ($s.Jumps -isnot [Collections.IDictionary]) { $s.Jumps = @{} }; $s.Jumps["$($jp.Holder)"] = [double]$jp.Total }
            $s.FreeSlots--
            # the worktree's shared folder is taken by a shared class only: a per-run job has a folder of its own (Test-WorktreeTaken)
            if ((Get-ClassCheckout "$($t.Class)" $s.Name $rank) -eq 'shared') { [void]$s.Worktrees.Add("$($t.Worktree)") }
            [void]$s.Leases.Add([pscustomobject]@{ class = "$($t.Class)"; command = "$(Get-Field $t 'Command')"; admitted = $nowT; worktree = "$($t.Worktree)" })
            if ($s.Room) {
                $need = Get-TicketNeed $t $s.Machine $rank $s.Room.Capacity
                $s.Room.Jobs = [int]$s.Room.Jobs + 1
                if ($s.Room.ContainsKey('Admitted') -and -not (Test-NeedKnown $need.From $need.Runs)) { $s.Room.Admitted = [int]$s.Room.Admitted + 1 }      # (one more lease of a size not yet known after the probe: AdmitPerProbe counts it in this round; a job of known size, history of 3 runs or more, does not)
                if ($null -ne $s.Room.MemGb) {
                    $left = [double]$s.Room.MemGb - [double]$need.MemGb
                    # (an overbooked room: nothing more joins a job that took the whole machine than would without overcommit)
                    if ([double](Get-Field $s.Room 'MemOvercommit') -gt 1 -and (Test-NeedTakesWholeMachine $need $s.Room)) { $left = [Math]::Min($left, [Math]::Max(0.0, [double]$s.Room.Capacity.EmptyRoomGb - [double]$need.MemGb)) }
                    $s.Room.MemGb = $left
                }
                if ($null -ne $s.Room.Threads) { $s.Room.Threads = [int]$s.Room.Threads - [int]$need.Threads }
                if ($need.Exclusive) { $s.Room.Exclusive = $true }
            }
            $out["$($t.Id)"] = $name
            continue
        }
        if ((($nowT - (ConvertTo-TicketTime $t.Time)) / 1e7) -ge $holdSec) {
            $fc = $fcOf["$($t.Id)"]
            if ($fc -and -not $holds.ContainsKey($fc)) {
                # a hold keeps the machine free for the ticket: only worth it when the ticket would fit with none of our jobs there; when what stops it is
                # foreign use (a load on the machine that is not ours) a hold would only idle the machine
                $could = $true
                $carried = [bool](@(Get-TicketCarriedOrder $t $rank $nowT).Count)      # an exclusive ticket carries its hold (Get-TicketCarriedOrder): another project's ranking has no such class, and the hold must stand all the same
                $fs = $copy | Where-Object { $_.Name -eq $fc } | Select-Object -First 1
                if ($fs -and $fs.Room) {
                    # (a class or a machine this ranking has no entry for: the need is the ticket's own, the whole machine, whatever this ranking says of the class: a Default-sized need would let a hold stand against a heavy run)
                    $tbl = $rank.Classes["$($t.Class)"]
                    $need = $(if ($carried -and -not ($tbl -and $tbl.ContainsKey($fc))) { @{ MemGb = 0.0; Threads = 0; Grant = 0; Exclusive = $true; Whole = $true; From = 'class'; Runs = 0; Match = ''; Class = "$($t.Class)" } } else { Get-TicketNeed $t $fs.Machine $rank $fs.Room.Capacity })
                    $could = (Test-JobFits $need @{ Jobs = 0; Cap = $fs.Room.Cap; Exclusive = $false; Heavy = $fs.Room.Heavy; Orphans = $(if ($need.Exclusive) { 0 } else { $fs.Room.Orphans }); MemGb = $fs.Room.EmptyMemGb; EmptyMemGb = $fs.Room.EmptyMemGb; EmptyCommitGb = (Get-Field $fs.Room 'EmptyCommitGb'); LeasesNoLine = (Get-Field $fs.Room 'LeasesNoLine'); Capacity = $fs.Room.Capacity; Threads = $fs.Room.EmptyThreads }).Fits
                    # a gate of the machine's own load (CPU over CpuFullPct in two probes, memory pressure) with none of our leases there, or the back-off of an exclusive class's duty cycle: a hold would
                    # only idle the machine
                    if ($could -and (Test-NeedHeldByForeignLoad $need $fs.Room @($fs.Leases).Count)) { $could = $false }
                    if ($could -and $carried -and (Test-RoomMachineBackoff $fs.Room)) { $could = $false }
                }
                if ($could) { $holds[$fc] = @{ Id = "$($t.Id)"; Class = "$($t.Class)"; Ticket = $t; Exclusive = $carried; Ranking = $rank } }
            }
        }
    }
    @{ Assign = $out; Hold = $holds; Why = $whys; Jumped = $jumped }
}
# The machine a waiting ticket holds: the lowest score among the machines of its class that are free, reachable, not a Fallback entry, not excluded and not
# running the ticket's worktree (a ticket pinned with -Local holds nothing: the dispatcher is its only machine). $null = none.
function Get-FirstChoice($t, [object[]]$states, $Ranking, [long]$NowT = 0) {
    if ("$($t.Only)") { return $null }
    $table = $Ranking.Classes["$($t.Class)"]
    $pinned = @(Get-TicketPinned $t)
    # An exclusive ticket carries its hold (Get-TicketCarriedOrder: the class's machines in the order of the process that queued it): EVERY reader, whatever its own ranking says of the class (the
    # queuing process's too, whose ranking is recomputed every round), takes the first of them that is there for the ticket (free, reachable, not dropped by it, within its pins, not refused for its
    # toolchain: $states are the ticket's own view), so all of them hold the one machine. None of them there: no hold.
    $order = @(Get-TicketCarriedOrder $t $Ranking $NowT)
    if ($order.Count) {
        foreach ($n in $order) {
            $cs = @($states | Where-Object { $_.Name -eq $n }) | Select-Object -First 1
            if ($cs -and $cs.Free -and ($null -eq $cs.PSObject.Properties['Reachable'] -or $cs.Reachable) -and @($t.Exclude) -notcontains $n -and (-not $pinned.Count -or $pinned -contains $n)) { return $n }
        }
        return $null
    }
    if (-not $table) { return $null }
    $best = $null; $bestScore = [double]::MaxValue
    foreach ($s in $states) {
        if (-not $s.Free -or -not $s.Reachable -or -not $table.ContainsKey($s.Name)) { continue }
        if ($pinned.Count -and $pinned -notcontains $s.Name) { continue }
        if (@($t.Exclude) -contains $s.Name -or (Test-FallbackEntry "$($t.Class)" $s.Name $Ranking)) { continue }
        if (Test-WorktreeTaken "$($t.Class)" $s.Name "$($t.Worktree)" $s.Worktrees $Ranking) { continue }
        $score = Get-ClassRunScore $table[$s.Name]
        if ($score -lt $bestScore -or ($score -eq $bestScore -and $best -and $s.Name -lt $best)) { $best = $s.Name; $bestScore = $score }
    }
    $best
}
# The machines an exclusive ticket carries as its hold, in the order it takes them: its `HoldOrder` (New-Ticket writes it from the ranking of the process that queued it, Get-ClassHoldOrder), else the
# one machine of an older ticket's `FirstChoice`. Empty = none: a ticket of an older queue version without either, a class that is not exclusive, or a -Local ticket. The hold is read from the ticket, not
# from the ranking of whoever reads it: another project's ranking may have no such class, or rank its machines otherwise, and its jobs must still leave the machine to drain (Get-FirstChoice, Get-Assignments).
function Get-TicketHoldOrder($t) {
    if (-not $t -or -not $t.PSObject.Properties['Exclusive'] -or $t.Exclusive -ne $true) { return @() }
    if ($t.PSObject.Properties['HoldOrder'] -and $null -ne $t.HoldOrder -and $t.HoldOrder -isnot [string]) {
        $o = @(@($t.HoldOrder) | Where-Object { $_ -is [string] -and $_ })
        if ($o.Count) { return $o }
    }
    if ($t.PSObject.Properties['FirstChoice'] -and "$($t.FirstChoice)") { return @("$($t.FirstChoice)") }
    @()
}
# The first machine of the ticket's hold order ('' = none): what the ticket was queued to hold. The state of the machines (busy flag, a dropped machine) is Get-FirstChoice's.
function Get-TicketHoldMachine($t) { $o = @(Get-TicketHoldOrder $t); if ($o.Count) { $o[0] } else { '' } }
# The hold order a reader goes by: Get-TicketHoldOrder, but none once the ticket is older than the reader's max wait plus the hold time. A ticket that old has no waiter that is alive and not stuck
# (its own process gives up at its max wait); a carried hold that nobody steps (its process is stuck, or its ticket was made by hand) would keep the machine idle for ever otherwise. $NowT = 0: the clock.
function Get-TicketCarriedOrder($t, $Ranking, [long]$NowT = 0) {
    $order = @(Get-TicketHoldOrder $t)
    if (-not $order.Count) { return @() }
    if ($NowT -le 0) { $NowT = [DateTime]::UtcNow.Ticks }
    $age = ($NowT - (ConvertTo-TicketTime $t.Time)) / 1e7
    if ($age -ge (Get-MaxWaitSeconds @{ Ranking = $Ranking } "$($t.Class)") + (Get-HoldSeconds $Ranking)) { return @() }
    $order
}
# The class's machines in the order a ticket of it holds them, from the ranking alone (no states): by Run + Sync, lowest first (a tie by name), the entries that are not Fallback or Split only, within
# the machines in $pinned when there are any, without those in $refused (machines the class can never use: Get-ClassRefusedMachines). Empty = none. What a ticket writes as its `HoldOrder`.
function Get-ClassHoldOrder([string]$class, $Ranking, [string[]]$pinned = @(), [string[]]$refused = @()) {
    $table = $Ranking.Classes[$class]
    if (-not $table) { return @() }
    $pinned = @($pinned | Where-Object { $_ })
    $rows = @(foreach ($n in @($table.Keys | Sort-Object { "$_" })) {
        if ($pinned.Count -and $pinned -notcontains $n) { continue }
        if ($refused -contains "$n") { continue }
        if (Test-FallbackEntry $class "$n" $Ranking) { continue }
        [pscustomobject]@{ Name = "$n"; Score = [double](Get-ClassRunScore $table[$n]) }
    })
    @($rows | Sort-Object { $_.Score }, { $_.Name } | ForEach-Object { $_.Name })
}
# The class's first-choice machine from the ranking alone: the first of Get-ClassHoldOrder. '' = none. What a ticket writes as its `FirstChoice`.
function Get-ClassFirstChoice([string]$class, $Ranking, [string[]]$pinned = @(), [string[]]$refused = @()) {
    $o = @(Get-ClassHoldOrder $class $Ranking $pinned $refused)
    if ($o.Count) { $o[0] } else { '' }
}

# ---- why a job runs where it runs (the job journal's `placement`, docs/journal.md) ----
# A not-free reason (Get-MachineFree's text) as the short words the journal's `wait` and `skipped` carry: "busy flag", "cpu 85 %", "unreachable".
function Get-ShortWhy([string]$reason) {
    $r = "$reason".Trim()
    if (-not $r) { return 'slot taken' }
    if ($r -match '^busy flag') { return 'busy flag' }
    if ($r -match '^unreachable') { return 'unreachable' }
    if ($r -match '^cpu (\d+) %') { return "cpu $($Matches[1]) %" }
    # (the texts of Test-JobFits and the hold pass as they are: `full: 4 GB free, needs 6`, `full: 8 threads free, needs 16`, `full: 4 of 4 jobs`,
    # `exclusive job there`, `waits for the machine to empty`, `held for gate`; the longest, a memory shortfall that names the key to raise, `full: 5 GB free, needs 6 (11 GB in use, over Free.OsIdleGb.windows 6)`,
    # is under 100 characters)
    if ($r.Length -gt 100) { $r = $r.Substring(0, 100) }
    $r
}
# The need and the room as the journal keeps them (placement.need, placement.room): numbers rounded to 0.1, a value that is unknown left out.
function ConvertTo-JournalNeed($need) {
    $o = [ordered]@{}
    if ($null -ne $need.MemGb) { $o['memGb'] = [Math]::Round([double]$need.MemGb, 1) }
    if ([int]$need.Threads -gt 0) { $o['threads'] = [int]$need.Threads }
    $o['exclusive'] = [bool]$need.Exclusive
    $o
}
function ConvertTo-JournalRoom($room) {
    $o = [ordered]@{}
    if ($null -ne $room.MemGb) { $o['memGb'] = [Math]::Round([double]$room.MemGb, 1) }
    if ($null -ne $room.Threads) { $o['threads'] = [int]$room.Threads }
    $o['jobs'] = [int]$room.Jobs; $o['cap'] = [int]$room.Cap
    if ($null -ne $room.MemFreeGb) { $o['memFreeGb'] = [Math]::Round([double]$room.MemFreeGb, 1) }
    $o
}
# Pure. The placement of the machine $chosen: @{ kind; machine; preferred; reason; skipped }. kind: owner (-Local: $only), split (the class's Split entry,
# the dispatcher, took it because the other machines were full or held: reason `builder full: <why>`), fallback (the class's Fallback or Split entry took it:
# the others were unreachable or absent), fixed (a dispatcher-only class), pinned (the caller named machines: -Machine), only (the class has
# one machine that is not a Fallback), fastest (the best score among the free capable machines). $states: Name, Free, FreeSlots; $why: machine ->
# the not-free reason of Get-MachineFree; $down: machine -> UTC ticks since when it has been unreachable (for the fallback's "since HH:mm:ss").
# `preferred` is the class's first-choice machine (lowest Run + Sync among the entries that are not Fallback); `skipped` lists the capable machines that were
# passed over, with the short reason.
# $need / $room (optional): what the job reserves and the chosen machine's room before it (Get-JobNeed, Get-MachineRoom): the entry's `need` and `room`.
# $why also carries the texts of a machine that is free but full (Test-JobFits), so the reason reads `fastest free (mini full: 3 GB free, needs 4)`.
function Get-PlacementReason([string]$class, [string]$chosen, [object[]]$states, $why, $Ranking, [string]$only = '', [string[]]$pinned = @(), $down = @{}, $need = $null, $room = $null, [string[]]$exclude = @()) {
    $table = $Ranking.Classes[$class]
    $pinned = @($pinned | Where-Object { $_ })
    $real = @(); if ($table) { $real = @($table.Keys | Where-Object { -not (Test-FallbackEntry $class $_ $Ranking) } | Sort-Object { Get-ClassRunScore $table[$_] }, { "$_" }) }
    $preferred = if ($real.Count) { "$($real[0])" } else { $chosen }
    $skipped = @()
    foreach ($n in $real) {
        if ($n -eq $chosen) { continue }
        $st = @($states | Where-Object { $_.Name -eq $n }) | Select-Object -First 1
        if (-not $st) { continue }
        $w = if ($why -and $why.ContainsKey($n) -and "$($why[$n])") { Get-ShortWhy "$($why[$n])" } elseif ($st.Free -and [int]$st.FreeSlots -lt 1) { 'slot taken' } elseif (-not $st.Free) { 'busy' } else { 'slower' }
        $skipped += [ordered]@{ machine = $n; why = $w }
        if ($skipped.Count -ge 8) { break }
    }
    $kind = 'fastest'; $reason = 'fastest free'
    if ($only) { $kind = 'owner'; $reason = 'owner asked (-Local)' }
    elseif ($pinned.Count) { $kind = 'pinned'; $reason = "-Machine $($pinned -join ',') given" }       # the caller named the machine: not the scheduler's fallback, whatever the class's table says
    elseif (Test-FallbackEntry $class $chosen $Ranking) {
        $kind = 'fallback'
        $parts = @()
        # a Split entry (the dispatcher) that took the job while some capable machine was free but could not take it is a `split`: "builder full: 4 of 4 jobs"
        # (the machines that are gone, if any, are named too); with no such machine the others were unreachable: the old fallback
        $freeReal = @($real | Where-Object { $n = $_; $st = @($states | Where-Object { $_.Name -eq $n }) | Select-Object -First 1; $st -and $st.Free -and (@($exclude) -notcontains $n) })
        $split = (Test-SplitEntry $class $chosen $Ranking) -and ($freeReal.Count -gt 0 -or (Test-OverflowEntry $class $chosen $Ranking))
        foreach ($n in $real) {
            if ($split -and $freeReal -contains $n) {
                $w = if ($why -and $why.ContainsKey($n) -and "$($why[$n])") { "$($why[$n])" -replace '^full: ', '' } else { 'no slot' }
                $parts += "$n full: $w"
                continue
            }
            if ($split -and @($exclude) -contains $n) { $parts += "$n dropped the job"; continue }
            $since = ''
            if ($down -and $down.ContainsKey($n) -and "$($down[$n])" -match '^[1-9]\d*$') { $since = ' since ' + ([DateTime]::new([long]"$($down[$n])", [DateTimeKind]::Utc).ToLocalTime().ToString('HH:mm:ss')) }
            $parts += "$n unreachable$since"
        }
        if ($split) { $kind = 'split' }
        $reason = if ($parts.Count) { $parts -join $(if ($split) { '; ' } else { ', ' }) } else { 'no other machine of the class' }
        # the placement's own text, from the wait estimate: `builder wait ~75 min > 60: desktop` (the per-machine parts above are the fallback when a caller has none)
        if ($split -and $why -and $why.ContainsKey('_split') -and "$($why['_split'])") { $reason = "$($why['_split']): $(Get-DispatcherName $Ranking)" }
    }
    elseif ($real.Count -eq 1 -and $real[0] -eq (Get-DispatcherName $Ranking)) { $kind = 'fixed'; $reason = "class $class runs on the dispatcher ($($real[0])) only" }
    elseif ($real.Count -le 1) { $kind = 'only'; $reason = "class $class has one machine: $preferred" }
    elseif ($chosen -ne $preferred) {
        $why1 = @($skipped | Where-Object { $_.machine -eq $preferred }) | Select-Object -First 1
        $reason = if ($why1) { "fastest free ($preferred $($why1.why))" } else { 'fastest free' }
    }
    $p = [ordered]@{ kind = $kind; machine = $chosen; preferred = $preferred; reason = $reason; skipped = $skipped }
    if ($need) {
        $p['need'] = ConvertTo-JournalNeed $need
        # a start that takes the whole machine without being an exclusive class (cut to the room, or above what the empty machine shows free): it ran with no memory floor
        if (-not $need.Exclusive -and (Test-NeedTakesWholeMachine $need $room)) { $p['need']['whole'] = $true }
    }
    if ($room) { $p['room'] = ConvertTo-JournalRoom $room }
    $p
}

# ---- can this job ever be placed? (docs/scheduler.md "Permanent and transient reasons") ----
# Why machine $m cannot take jobs at all now, or $null: @{ Reason; Permanent }. $free: the machine's Get-MachineFree answer, or $null (not probed). Machine level only: a
# disabled or invalid machine (Get-MachineAbsence), or a probe that says the toolchain is missing or differs. Not permanent: busy, offline, battery, disk, CPU.
function Get-MachineBlock($m, $free = $null, [datetime]$Now = (Get-Date), [int]$GiveUpSeconds = 600) {
    $abs = Get-MachineAbsence $m $Now $GiveUpSeconds
    if ($abs) { return $abs }
    # (the dispatcher is this controller: its toolchain is the controller's by definition, no probe blocks it)
    if ($free -and -not $free.Free -and "$($free.Reason)" -and -not (Test-NoResourceModel $m)) { return @{ Reason = "$($free.Reason)"; Permanent = [bool]$free.Permanent } }
    $null
}
# The names of the machines that may take jobs now: enabled (or in a maintenance window), and not blocked for good by their probe. These are the `$names` of
# Get-Placement and Get-Assignments: a machine that is not among them is absent, so a class's Fallback or Split dispatcher entry takes over at once. $Free: machine name ->
# Get-MachineFree answer (a machine not probed has none). The dispatcher machine is never blocked by a probe.
function Get-PlacementNames([object[]]$Machines, [hashtable]$Free = @{}, [datetime]$Now = (Get-Date), [int]$GiveUpSeconds = 600) {
    $names = @()
    foreach ($m in @($Machines | Where-Object { $_ })) {
        $n = "$($m.Name)"
        # a machine whose file is invalid only because it may be half written (Settling, set by Get-MachinesConfig; Get-MachineAbsence is then not permanent) stays: the job waits for
        # the next reading of the file (no state: the Fallback waits, Test-SplitOpen says "no state: wait"), it does not go to the dispatcher. A disable (even a short one) is absent.
        $ab = Get-MachineAbsence $m $Now $GiveUpSeconds
        if ($ab -and -not (-not $ab.Permanent -and [bool](Get-MachineProp $m 'Settling'))) { continue }
        $fr = if ($Free.ContainsKey($n)) { $Free[$n] } else { $null }
        if ($fr -and -not $fr.Free -and $fr.Permanent -and -not (Test-NoResourceModel $m)) { continue }
        $names += $n
    }
    $names
}
# Can the job of $class ever get a machine? The reason each machine cannot take it, and whether that reason is permanent (waiting will not change it):
#   permanent: the job is pinned elsewhere (-Local, -Machine), the machine dropped the job, the machine's Classes list or the ranking does not offer the class there,
#              the config is invalid, the machine is disabled with no end (or one later than $GiveUpSeconds from now), the toolchain is missing or differs,
#              the machine's memory less its reserve is under what the class needs (Get-MemoryRefusal: it names the memory, the reserve and the need);
#   transient: the machine is offline, busy, full, held, on battery, in a maintenance window, or disabled for less than $GiveUpSeconds. The job waits for those.
# $Ranking is the expanded one (Expand-RankingForMachines). $Machines: every machine, disabled and invalid ones and the dispatcher included. $Free: name -> Get-MachineFree
# answer. Returns @{ Placeable (some machine is not blocked for good); Blockers = @( @{ Machine; Reason; Permanent } ); Text (every reason, "name: reason; ...") }.
function Get-JobBlockers([string]$class, [object[]]$Machines, $Ranking, [hashtable]$Free = @{}, [string[]]$exclude = @(), [string]$only = '', [string[]]$pinned = @(), [datetime]$Now = (Get-Date), [int]$GiveUpSeconds = 600) {
    $table = $Ranking.Classes[$class]
    $pinned = @($pinned | Where-Object { $_ })
    $list = @()
    foreach ($m in @($Machines | Where-Object { $_ } | Sort-Object { "$($_.Name)" })) {
        $n = "$($m.Name)"
        $b = $null
        $allow = Get-MachineClassList $m
        if ($only -and $n -ne $only) { $b = @{ Reason = "the job is pinned to $only (-Local)"; Permanent = $true } }
        elseif ($pinned.Count -and $pinned -notcontains $n) { $b = @{ Reason = 'not named by -Machine'; Permanent = $true } }
        elseif ($exclude -contains $n) { $b = @{ Reason = 'dropped the job'; Permanent = $true } }
        elseif (-not $only -and $allow.Count -and $allow -notcontains $class) { $b = @{ Reason = "class $class is not in the machine's Classes list"; Permanent = $true } }
        elseif (-not $only -and -not ($table -and $table.ContainsKey($n))) {
            $os = "$(Get-MachineProp $m 'Os')"
            $b = @{ Reason = "class $class is not offered here (the ranking has no entry for $n$(if ($os) { " or os:$os" }))"; Permanent = $true }
        }
        else {
            $fr = if ($Free.ContainsKey($n)) { $Free[$n] } else { $null }
            $blk = Get-MachineBlock $m $fr $Now $GiveUpSeconds
            # a machine whose memory could never hold the class (empty room under the need): for good, like a class the machine does not offer ($fr carries the probe's MemTotalGb; the file's MemGb wins)
            $memWhy = Get-MemoryRefusal $class $m $Ranking (Get-MachineCapacity $fr $m $Ranking)
            if ($memWhy) { $b = @{ Reason = $memWhy; Permanent = $true } }
            elseif ($blk) { $b = @{ Reason = "$($blk.Reason)"; Permanent = [bool]$blk.Permanent } }
            else {
                $st = Get-PlacementState $m $Now
                $why = if ($st.State -eq 'maintenance') { "maintenance: $($st.Why)" } else { '' }
                $b = @{ Reason = $why; Permanent = $false }
            }
        }
        if ($null -eq $b) { $b = @{ Reason = ''; Permanent = $false } }
        $list += [pscustomobject]@{ Machine = $n; Reason = "$($b.Reason)"; Permanent = [bool]$b.Permanent }
    }
    $text = (@($list | Where-Object { $_.Reason } | ForEach-Object { "$($_.Machine): $($_.Reason)" })) -join '; '
    [pscustomobject]@{ Placeable = (@($list | Where-Object { -not $_.Permanent }).Count -gt 0); Blockers = $list; Text = $text }
}
