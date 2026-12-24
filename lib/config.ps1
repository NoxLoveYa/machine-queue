# Search paths and config files of machine-queue (docs/config.md): the user folder, the jobs dir, the project config, the user-wide
# config.psd1. Dot-source this file; it defines functions only.
# Works in Windows PowerShell 5.1 and PowerShell 7. Config files are PowerShell data files (Import-PowerShellDataFile): literals only.

$script:MqNamePattern = '^[a-z][a-z0-9-]{0,31}$'

# The keys of a machine file (lib/machines.ps1 validates them). They live here because the project config's MachineDefaults is checked against them.
$script:MachineKeys = @('Transport', 'Alias', 'SshPath', 'Os', 'Root', 'MaxJobs', 'MemGb', 'Threads', 'KeepFreeGb', 'CargoBuildJobs', 'TestThreads', 'SyncLimit', 'Classes', 'Env',
    'PathAppend', 'Heavy', 'BudgetGb', 'MinFreeGb', 'KeepDays', 'CacheGb', 'Maintenance', 'Enabled', 'DisabledUntil', 'DisabledReason', 'Project')
# Keys that say which machine this is: a project's MachineDefaults never set them.
$script:MachineIdentityKeys = @('Transport', 'Alias', 'SshPath', 'Os', 'Root', 'Enabled', 'DisabledUntil', 'DisabledReason', 'Project')

# The names of the runner's own variables (JOB_* in a macOS job file, MQ_* the runner's and the self test's): no variable of a job, a machine or the dispatcher may carry one, on either system.
# Refused when `-Env` is parsed, when a machine file or the Dispatcher section is validated, and (a backstop) when the job file is made.
function Test-ReservedEnvName([string]$Name) { "$Name" -cmatch '^(JOB_|MQ_)' }
function Get-ReservedEnvMessage([string]$Name, [string]$Where) { "$Where '$Name' cannot be set for a command: names starting with JOB_ or MQ_ belong to the runner (rename it)" }

# ---- small checks shared by the config loaders ----
function Test-MqNumber($v) { $v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal] }
function Test-MqInt($v) { $v -is [int] -or $v -is [long] }
function Test-MqStringList($v) {
    foreach ($i in @($v)) { if ($i -isnot [string] -or -not $i.Trim()) { return $false } }
    $true
}
function Test-MqRegex([string]$pattern) {
    try { [void](New-Object System.Text.RegularExpressions.Regex($pattern)); $true } catch { $false }
}
function Get-MqUnknownKeys($table, [string[]]$known) { @($table.Keys | Where-Object { $known -notcontains $_ } | Sort-Object) }
function Format-MqOneLine([string]$s) { ($s -replace '\s*[\r\n]+\s*', ' ').Trim() }

# ---- readers the cargo preset calls ----
# They are here, not in lib/job-lib.ps1, because the hook runspace (Invoke-ProjectHook) loads config.ps1 and the preset only: a hook that calls Convert-CargoCommand
# needs them there, and without them it would silently get the wrong answer (a Windows machine's command as the macOS cross build).
# A field of a hashtable or an object, $null when it has none.
function Get-Field($o, [string]$name) {
    if ($null -eq $o) { return $null }
    if ($o -is [System.Collections.IDictionary]) { if ($o.Contains($name)) { return $o[$name] } else { return $null } }
    if ($o.PSObject.Properties[$name]) { return $o.$name }
    $null
}
# A property of a machine object (New-MachineObject's in lib/machines.ps1, or a hand-made one in tests): any property may be missing.
function Get-MachineProp($m, [string]$name) { if ($m -and $m.PSObject.Properties[$name]) { $m.$name } else { $null } }
# The thread GRANT of a need (what CARGO_BUILD_JOBS and RUST_TEST_THREADS are set to; `Threads` is the reservation, which learned history may put below it). A need
# without a Grant (a hand-made one, an older caller) grants its Threads.
function Get-NeedGrant($need) {
    if (-not $need) { return 0 }
    $g = Get-Field $need 'Grant'
    if ($null -ne $g) { return [int]$g }
    [int](Get-Field $need 'Threads')
}

# A config file: one hashtable of literals. The message names the file by its leaf only (it ends up in -Status and in the monitor's snapshot).
# A read that fails while the file cannot be opened (a writer swaps it: mq machine disable, or holds it) is tried again, about 4 times 50 ms; only a file that opens and does not
# parse is "not valid PowerShell data" (Import-PowerShellDataFile says the same for both). $script:ImportPause: test hook between two tries.
$script:ImportPause = { Start-Sleep -Milliseconds 50 }
function Test-MqFileBusy([string]$Path) {
    try { [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete').Dispose(); $false } catch [IO.IOException], [UnauthorizedAccessException] { $true }
}
function Import-MqDataFile([string]$Path) {
    $leaf = Split-Path -Leaf $Path
    for ($try = 1; $true; $try++) {
        try { $data = Import-PowerShellDataFile -LiteralPath $Path -ErrorAction Stop; break }
        catch {
            $msg = $_.Exception.Message
            if ($try -lt 5 -and (Test-MqFileBusy $Path)) { & $script:ImportPause; continue }
            throw "$leaf is not valid PowerShell data: $(Format-MqOneLine ($msg.Replace($Path, $leaf)))"
        }
    }
    if ($data -isnot [hashtable]) { throw "$leaf must hold one hashtable (@{ ... })" }
    $data
}

# ---- search paths ----
# The user's machines: a folder (machines\<name>.psd1, config.psd1) or a legacy single file. MQ_MACHINES wins over ~/.machine-queue.
function Get-MachinesPath { if ($env:MQ_MACHINES) { $env:MQ_MACHINES } else { Join-Path $HOME '.machine-queue' } }
# The jobs dir (queue state, journal, machines.json): MQ_JOBS_DIR, else <temp>\machine-queue.
function Get-JobsDir { if ($env:MQ_JOBS_DIR) { $env:MQ_JOBS_DIR } else { Join-Path ([IO.Path]::GetTempPath()) 'machine-queue' } }

# The top of the worktree that holds $Dir (git), else $Dir itself.
function Get-ProjectTop([string]$Dir = '.') {
    $full = [IO.Path]::GetFullPath($Dir)
    $out = $null
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & git -C $full rev-parse --show-toplevel 2>$null } catch { $out = $null } finally { $ErrorActionPreference = $old }
    $line = "$(@($out)[0])".Trim()
    if ($line -and $LASTEXITCODE -eq 0) { return [IO.Path]::GetFullPath($line) }
    $full
}

# The user's config for every repository that has none of its own (`mq init` writes it).
function Get-DefaultProjectConfigPath { Join-Path (Join-Path (Get-MachinesPath) 'default') 'machine-queue.psd1' }

# MQ_PROJECT_CONFIG, then <top>/machine-queue.psd1, then <top>/.machine-queue/project.psd1, then the user's default config; '' when there is none.
function Get-ProjectConfigPath([string]$Dir = '.') {
    if ($env:MQ_PROJECT_CONFIG) { return $env:MQ_PROJECT_CONFIG }
    $top = Get-ProjectTop $Dir
    foreach ($c in @((Join-Path $top 'machine-queue.psd1'), (Join-Path (Join-Path $top '.machine-queue') 'project.psd1'), (Get-DefaultProjectConfigPath))) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    ''
}

# The main worktree of the repository that holds $Top: one folder for all of its worktrees ($Top when git cannot say). `x\.git` and `x\.bare` are x.
function Get-MainWorktree([string]$Top) {
    $first = ''
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $first = "$(@(& git -C $Top worktree list --porcelain 2>$null)[0])" } catch { $first = '' } finally { $ErrorActionPreference = $old }
    if ($first -notlike 'worktree *') { return $Top }
    $p = [IO.Path]::GetFullPath($first.Substring(9)).TrimEnd('\', '/')
    if ((Split-Path -Leaf $p) -in '.git', '.bare') { $p = Split-Path -Parent $p }
    $p
}

# A project name from a folder path.
function Get-FolderProjectName([string]$Path) {
    $name = ((Split-Path -Leaf $Path) -replace '\.git$', '') -replace '[^A-Za-z0-9._-]', '-'
    if ($name -cnotmatch '^[A-Za-z0-9]') { $name = "p$name" }
    $name
}

# ---- the dispatcher (the controller as a machine) ----
$script:DispatcherKeys = @('Name', 'Penalty', 'SplitWaitMinutes', 'OverflowWaitMinutes', 'OverflowCpuPct', 'Wrapper', 'Node', 'Env', 'Required')
function Get-DispatcherDefaults { @{ Name = 'desktop'; Penalty = 60; SplitWaitMinutes = 60; OverflowWaitMinutes = 2; OverflowCpuPct = 60; Wrapper = @(); Node = ''; Env = @{}; Required = $false } }

function Test-DispatcherConfig($d, [string]$Where = 'Dispatcher') {
    $err = New-Object System.Collections.Generic.List[string]
    $warn = New-Object System.Collections.Generic.List[string]
    if ($d -isnot [hashtable]) { $err.Add("$Where must be a hashtable"); return @{ Errors = @($err); Warnings = @($warn) } }
    foreach ($k in (Get-MqUnknownKeys $d $script:DispatcherKeys)) { $warn.Add("$Where.$k is not a known key") }
    if ($d.ContainsKey('Name') -and ($d.Name -isnot [string] -or $d.Name -cnotmatch $script:MqNamePattern)) { $err.Add("$Where.Name must match $($script:MqNamePattern)") }
    foreach ($k in 'Penalty', 'SplitWaitMinutes', 'OverflowWaitMinutes', 'OverflowCpuPct') {
        if ($d.ContainsKey($k) -and (-not (Test-MqNumber $d[$k]) -or $d[$k] -lt 0)) { $err.Add("$Where.$k must be a number, 0 or more") }
    }
    if ($d.ContainsKey('Wrapper') -and -not (Test-MqStringList $d.Wrapper)) { $err.Add("$Where.Wrapper must be a list of non-empty strings") }
    if ($d.ContainsKey('Node') -and $d.Node -isnot [string]) { $err.Add("$Where.Node must be a string") }
    if ($d.ContainsKey('Env')) {
        if ($d.Env -isnot [hashtable]) { $err.Add("$Where.Env must be a hashtable") }
        else {
            foreach ($k in $d.Env.Keys) {
                if ("$k" -cnotmatch '^[A-Za-z_][A-Za-z0-9_]*$') { $err.Add("$Where.Env: '$k' is not a variable name") }
                elseif (Test-ReservedEnvName "$k") { $err.Add((Get-ReservedEnvMessage "$k" "$Where.Env:")) }
                elseif ($d.Env[$k] -isnot [string] -and -not (Test-MqNumber $d.Env[$k]) -and $d.Env[$k] -isnot [bool]) { $err.Add("$Where.Env.$k must be a string or a number") }
            }
        }
    }
    if ($d.ContainsKey('Required') -and $d.Required -isnot [bool]) { $err.Add("$Where.Required must be `$true or `$false") }
    @{ Errors = @($err); Warnings = @($warn) }
}

# ---- the user-wide config.psd1 (in the machines folder) ----
# Never throws: a broken file is ignored with a warning, so the queue keeps working. Keys: Default (machine name), Dispatcher (only Wrapper
# and Node are honoured: they name install paths of this controller).
function Get-UserConfig([string]$MachinesPath = '') {
    if (-not $MachinesPath) { $MachinesPath = Get-MachinesPath }
    $r = @{ Path = ''; Values = @{}; Warnings = @() }
    if (-not (Test-Path -LiteralPath $MachinesPath -PathType Container)) { return $r }
    $file = Join-Path $MachinesPath 'config.psd1'
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $r }
    $r.Path = $file
    $warn = New-Object System.Collections.Generic.List[string]
    try { $data = Import-MqDataFile $file } catch { $r.Warnings = @("config.psd1 ignored: $($_.Exception.Message)"); return $r }
    foreach ($k in (Get-MqUnknownKeys $data @('Default', 'Dispatcher'))) { $warn.Add("config.psd1: $k is not a known key") }
    if ($data.ContainsKey('Default')) {
        if ($data.Default -is [string] -and $data.Default -cmatch $script:MqNamePattern) { $r.Values.Default = $data.Default }
        else { $warn.Add("config.psd1: Default ignored (a machine name is a lowercase word, like 'builder')") }
    }
    if ($data.ContainsKey('Dispatcher')) {
        $t = Test-DispatcherConfig $data.Dispatcher 'config.psd1 Dispatcher'
        if ($t.Errors.Count) { foreach ($e in $t.Errors) { $warn.Add("config.psd1: $e (Dispatcher ignored)") } }
        else {
            $o = @{}
            foreach ($k in $data.Dispatcher.Keys) {
                if ($k -in 'Wrapper', 'Node') { $o[$k] = $data.Dispatcher[$k] }
                else { $warn.Add("config.psd1: Dispatcher.$k is not read here (only Wrapper and Node); put it in the project config") }
            }
            $r.Values.Dispatcher = $o
        }
    }
    $r.Warnings = @($warn)
    $r
}

# ---- the project config ----
$script:ProjectKeys = @('Name', 'Ranking', 'Limits', 'Hooks', 'Presets', 'Classify', 'CargoClasses', 'Cargo', 'Toolchain', 'SyncDenyPath', 'SyncMaxMb', 'Prefix', 'Dispatcher', 'MachineDefaults', 'NeedKey')
$script:NeedKeyKeys = @('Wrappers', 'Window', 'MaxAgeDays', 'MaxEntries', 'Scope')
# (a value past these would only make the store too big to keep; past Int32 it threw. Window 100: an entry (its key, 170 bytes and about 130 per sample) must fit the 16 KB the store allows one,
# and 100 samples leave room for a key of about 3 KB; a longer key keeps fewer samples)
$script:NeedKeyCaps = @{ Window = 100; MaxAgeDays = 3650; MaxEntries = 100000 }
$script:CargoClassKinds = @('build', 'release', 'test', 'portable', 'other')
$script:ClassifyKeys = @('Match', 'Part', 'Position', 'Env', 'Class', 'Reason')

# Validates a raw project config. A key of the wrong type is an error; an unknown key is a warning (typo guard).
function Test-ProjectConfig($Raw) {
    $err = New-Object System.Collections.Generic.List[string]
    $warn = New-Object System.Collections.Generic.List[string]
    foreach ($k in (Get-MqUnknownKeys $Raw $script:ProjectKeys)) { $warn.Add("$k is not a known key") }
    if ($Raw.ContainsKey('Name') -and ($Raw.Name -isnot [string] -or $Raw.Name -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')) { $err.Add('Name must be 1-64 letters, digits, ., _ or -') }
    foreach ($k in 'Ranking', 'Limits', 'Hooks', 'Toolchain') {
        if ($Raw.ContainsKey($k) -and ($Raw[$k] -isnot [string] -or -not $Raw[$k].Trim())) { $err.Add("$k must be a non-empty string") }
    }
    if ($Raw.ContainsKey('Prefix') -and ($Raw.Prefix -isnot [string] -or $Raw.Prefix -cnotmatch '^[a-z][a-z0-9-]{0,15}$')) { $err.Add('Prefix must be 1-16 lowercase letters, digits or -, starting with a letter') }
    if ($Raw.ContainsKey('Presets')) {
        if (-not (Test-MqStringList $Raw.Presets)) { $err.Add('Presets must be a list of preset names') }
        else {
            foreach ($p in @($Raw.Presets)) {
                if ($p -cnotmatch '^[a-z][a-z0-9-]*$') { $err.Add("Presets: '$p' is not a preset name (lowercase letters, digits, -)") }
                elseif (-not (Test-Path -LiteralPath (Join-Path (Join-Path $PSScriptRoot 'presets') "$p.ps1") -PathType Leaf)) { $warn.Add("Presets: no preset '$p' in lib/presets") }
            }
        }
    }
    if ($Raw.ContainsKey('Classify')) {
        $rules = @($Raw.Classify)
        for ($i = 0; $i -lt $rules.Count; $i++) {
            $r = $rules[$i]; $w = "Classify[$i]"
            if ($r -isnot [hashtable]) { $err.Add("$w must be a hashtable"); continue }
            foreach ($k in (Get-MqUnknownKeys $r $script:ClassifyKeys)) { $warn.Add("$w.$k is not a known key") }
            if ($r.ContainsKey('Class') -eq $false -or $r.Class -isnot [string] -or -not $r.Class.Trim()) { $err.Add("$w.Class is required (a class name)") }
            if (-not ($r.ContainsKey('Match') -or $r.ContainsKey('Position') -or $r.ContainsKey('Env'))) { $err.Add("$w needs one of Match, Position or Env") }
            if ($r.ContainsKey('Match') -and ($r.Match -isnot [string] -or -not (Test-MqRegex $r.Match))) { $err.Add("$w.Match must be a valid regular expression") }
            if ($r.ContainsKey('Part') -and ($r.Part -isnot [string] -or @('all', 'head') -notcontains $r.Part)) { $err.Add("$w.Part must be 'all' or 'head'") }
            if ($r.ContainsKey('Reason') -and $r.Reason -isnot [string]) { $err.Add("$w.Reason must be a string") }
        }
    }
    foreach ($k in 'CargoClasses', 'Cargo', 'MachineDefaults') {
        if ($Raw.ContainsKey($k) -and $Raw[$k] -isnot [hashtable]) { $err.Add("$k must be a hashtable") }
    }
    # the cargo preset's tables: a typo in a key name turns the setting off without a word (Cross = @{ Tool; Taget } is no cross-compiling), so an unknown key is named
    if ($Raw.ContainsKey('CargoClasses') -and $Raw.CargoClasses -is [hashtable]) {
        foreach ($k in (Get-MqUnknownKeys $Raw.CargoClasses $script:CargoClassKinds)) { $warn.Add("CargoClasses.$k is not a known kind (one of $($script:CargoClassKinds -join ', '))") }
    }
    if ($Raw.ContainsKey('Cargo') -and $Raw.Cargo -is [hashtable]) {
        foreach ($k in (Get-MqUnknownKeys $Raw.Cargo @('Portable', 'Cross'))) { $warn.Add("Cargo.$k is not a known key (Portable, Cross)") }
        if ($Raw.Cargo.ContainsKey('Cross')) {
            $x = $Raw.Cargo.Cross
            if ($x -isnot [hashtable]) { $warn.Add('Cargo.Cross must be a hashtable (Tool, Target, Classes): it is ignored') }
            else {
                foreach ($k in (Get-MqUnknownKeys $x @('Tool', 'Target', 'Classes'))) { $warn.Add("Cargo.Cross.$k is not a known key (Tool, Target, Classes)") }
                foreach ($k in 'Tool', 'Target') { if (-not $x.ContainsKey($k) -or "$($x[$k])" -notmatch '\S') { $warn.Add("Cargo.Cross has no ${k}: cross-compiling is off") } }
            }
        }
    }
    # MachineDefaults fills the keys a machine file lacks (the values are checked with the machine rules when the machines load; a bad one names MachineDefaults there)
    if ($Raw.ContainsKey('MachineDefaults') -and $Raw.MachineDefaults -is [hashtable]) {
        foreach ($k in ($Raw.MachineDefaults.Keys | Sort-Object)) {
            if ($script:MachineIdentityKeys -contains $k) { $warn.Add("MachineDefaults.$k is ignored: it says which machine this is (set it in the machine file)") }
            elseif ($script:MachineKeys -notcontains $k) { $warn.Add("MachineDefaults.$k is not a known machine key (a typo?)") }
        }
    }
    if ($Raw.ContainsKey('SyncDenyPath') -and -not (Test-MqStringList $Raw.SyncDenyPath)) { $err.Add('SyncDenyPath must be a list of non-empty strings') }
    if ($Raw.ContainsKey('SyncMaxMb') -and (-not (Test-MqInt $Raw.SyncMaxMb) -or $Raw.SyncMaxMb -lt 1)) { $err.Add('SyncMaxMb must be a whole number, 1 or more') }
    # NeedKey: how the queue learns what a command needs (docs/needs.md): the scripts that only run the rest of their line, the samples kept per key
    if ($Raw.ContainsKey('NeedKey')) {
        if ($Raw.NeedKey -isnot [hashtable]) { $err.Add('NeedKey must be a hashtable') }
        else {
            foreach ($k in (Get-MqUnknownKeys $Raw.NeedKey $script:NeedKeyKeys)) { $warn.Add("NeedKey.$k is not a known key") }
            if ($Raw.NeedKey.ContainsKey('Wrappers') -and -not (Test-MqStringList $Raw.NeedKey.Wrappers)) { $err.Add('NeedKey.Wrappers must be a list of script names') }
            if ($Raw.NeedKey.ContainsKey('Scope') -and $Raw.NeedKey.Scope -isnot [string]) { $err.Add('NeedKey.Scope must be text') }
            foreach ($k in 'Window', 'MaxAgeDays', 'MaxEntries') {
                $cap = $script:NeedKeyCaps[$k]
                if (-not $Raw.NeedKey.ContainsKey($k)) { continue }
                $v = $Raw.NeedKey[$k]
                # Window above its cap was valid before the cap (200): a warning and the cap, never a command that fails (Get-ProjectConfig clamps it; the writer does too)
                if ($k -eq 'Window' -and (Test-MqInt $v) -and $v -gt $cap) { $warn.Add("NeedKey.Window = $v is over $cap, the most samples a store entry keeps: $cap is used"); continue }
                if (-not (Test-MqInt $v) -or $v -lt 1 -or $v -gt $cap) { $err.Add("NeedKey.$k must be a whole number, 1 to $cap") }
            }
        }
    }
    if ($Raw.ContainsKey('Dispatcher')) {
        $t = Test-DispatcherConfig $Raw.Dispatcher
        foreach ($e in $t.Errors) { $err.Add($e) }
        foreach ($w in $t.Warnings) { $warn.Add($w) }
    }
    @{ Errors = @($err); Warnings = @($warn) }
}

# The default `Toolchain` of a project with the cargo preset: the channel of <top>/rust-toolchain.toml, else of the legacy file <top>/rust-toolchain (rustup reads both; the .toml
# wins; the legacy file is the bare channel name on its first line, or TOML like the other). 'stable' when the file names none, '' when the project has neither file (no
# toolchain rule: nothing is compared).
function Get-CargoToolchainDefault([string]$Top) {
    $f = Join-Path $Top 'rust-toolchain.toml'
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { $f = Join-Path $Top 'rust-toolchain' }
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { return '' }
    try { $t = [IO.File]::ReadAllText($f) } catch { return '' }
    if ($t -match '(?m)^\s*channel\s*=\s*["'']([^"'']+)["'']') { return $Matches[1] }
    if ($t -notmatch '(?m)^\s*\[') { $first = @($t -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') }) | Select-Object -First 1; if ($first) { return "$first" } }
    'stable'
}

# The project config of the worktree holding $Dir (or of $Path), with defaults filled in:
#   @{ Source; Top; Dir; Name; Ranking; Limits; Hooks; Presets; Classify; CargoClasses; Cargo; Toolchain; SyncDenyPath; SyncMaxMb; Prefix;
#      Dispatcher; DispatcherSet (the Dispatcher keys the project or the user config set itself); DispatcherProblem ('' or the text of a Wrapper or Node word that names an unset %VAR%);
#      MachineDefaults; NeedKey; Warnings }
# No config file is not an error (Source = ''): the defaults apply. A file that is unreadable or has a key of the wrong type throws.
# Ranking, Limits and Hooks are paths, absolute or relative to the folder of the config file; they come back absolute ('' when unset).
# $User is the Values table of Get-UserConfig: its Dispatcher.Wrapper and .Node override the project's.
function Get-ProjectConfig([string]$Path = '', [string]$Dir = '.', [hashtable]$User = @{}, [switch]$NoFile) {
    $top = Get-ProjectTop $Dir
    $warn = New-Object System.Collections.Generic.List[string]
    if (-not $Path -and -not $NoFile) { $Path = Get-ProjectConfigPath $Dir }      # ($NoFile: no config file is looked for, the defaults: what `mq machine` falls back on when the file cannot be read)
    $raw = @{}
    $cfgDir = $top
    if ($Path) {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "project config $Path not found (MQ_PROJECT_CONFIG or -Path names a missing file)" }
        $Path = [IO.Path]::GetFullPath($Path)
        $cfgDir = Split-Path -Parent $Path
        $raw = Import-MqDataFile $Path
        $t = Test-ProjectConfig $raw
        if ($t.Errors.Count) { throw "project config $(Split-Path -Leaf $Path): $($t.Errors -join '; ')" }
        foreach ($w in $t.Warnings) { $warn.Add($w) }
    }
    $get = { param($k, $d) if ($raw.ContainsKey($k)) { $raw[$k] } else { $d } }
    $nk = { $n = & $get 'NeedKey' @{}; if ($n -is [hashtable] -and $n.ContainsKey('Window') -and (Test-MqInt $n.Window) -and $n.Window -gt $script:NeedKeyCaps.Window) { $n = @{} + $n; $n.Window = $script:NeedKeyCaps.Window }; $n }      # (Window past its cap: the cap, Test-ProjectConfig warned)
    $abs = {
        param($k)
        if (-not $raw.ContainsKey($k)) { return '' }
        $p = $raw[$k]
        $full = if ([IO.Path]::IsPathRooted($p)) { $p } else { Join-Path $cfgDir $p }
        $full = [IO.Path]::GetFullPath($full)
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { $warn.Add("$k`: file $p not found") }
        $full
    }
    $disp = Get-DispatcherDefaults
    $dispSet = @()      # the Dispatcher keys the project or the user config sets itself (the ranking file's old DesktopPenalty and DesktopWaitMinutes fill the others)
    if ($raw.ContainsKey('Dispatcher')) { foreach ($k in $raw.Dispatcher.Keys) { if ($script:DispatcherKeys -contains $k) { $disp[$k] = $raw.Dispatcher[$k]; $dispSet += $k } } }
    if ($User.ContainsKey('Dispatcher')) { foreach ($k in $User.Dispatcher.Keys) { $disp[$k] = $User.Dispatcher[$k]; $dispSet += $k } }
    # A data file holds literals only, but a program's place differs per controller: `%NAME%` in a Wrapper word or in Node is replaced by the environment variable.
    $disp.Wrapper = @(@($disp.Wrapper) | ForEach-Object { [Environment]::ExpandEnvironmentVariables("$_") })
    if ("$($disp.Node)") { $disp.Node = [Environment]::ExpandEnvironmentVariables("$($disp.Node)") }
    # A %NAME% whose variable is not set stays as written: a word that still holds one names a program that cannot run. It is refused (a job that could use the dispatcher, lib/job-main.ps1) and named here.
    $unset = @()
    foreach ($word in (@($disp.Wrapper) + @("$($disp.Node)"))) { foreach ($mm in [regex]::Matches("$word", '%([A-Za-z_][A-Za-z0-9_().-]*)%')) { $unset += "%$($mm.Groups[1].Value)%" } }
    $dispProblem = ''
    if ($unset.Count) {
        $dispProblem = "Dispatcher.Wrapper or Node names $(@($unset | Select-Object -Unique) -join ', '), an environment variable that is not set on this controller"
        $warn.Add($dispProblem)
    }
    $presets = @(& $get 'Presets' @())
    $toolchain = & $get 'Toolchain' ''
    if (-not $toolchain -and $presets -contains 'cargo') { $toolchain = Get-CargoToolchainDefault $top }
    $name = & $get 'Name' ''
    $needKey = & $nk
    # The default config serves many repositories: its name comes from the repository, and what the queue learns is kept per repository (two may have the same folder name).
    if ($Path -and $Path -ieq [IO.Path]::GetFullPath((Get-DefaultProjectConfigPath))) {
        if ($name) { $warn.Add('Name is ignored in the default config: it comes from the repository') }
        $repo = Get-MainWorktree $top
        $name = Get-FolderProjectName $repo
        $sha = [Security.Cryptography.SHA1]::Create()
        $hash = ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($repo.Replace('/', '\').TrimEnd('\').ToLowerInvariant())) | Select-Object -First 4 | ForEach-Object { '{0:x2}' -f $_ }) -join ''
        $needKey = @{} + $needKey; $needKey.Scope = "$name-$hash"
    }
    if (-not $name) { $name = Get-FolderProjectName $top }
    @{
        Source = $Path; Top = $top; Dir = $cfgDir; Name = $name
        Ranking = (& $abs 'Ranking'); Limits = (& $abs 'Limits'); Hooks = (& $abs 'Hooks')
        Presets = $presets; Classify = @(& $get 'Classify' @())
        CargoClasses = (& $get 'CargoClasses' @{}); Cargo = (& $get 'Cargo' @{}); Toolchain = $toolchain
        SyncDenyPath = @(& $get 'SyncDenyPath' @()); SyncMaxMb = (& $get 'SyncMaxMb' $null); Prefix = (& $get 'Prefix' 'mq')
        Dispatcher = $disp; DispatcherSet = @($dispSet); DispatcherProblem = $dispProblem; MachineDefaults = (& $get 'MachineDefaults' @{}); NeedKey = $needKey; Warnings = @($warn)
    }
}
