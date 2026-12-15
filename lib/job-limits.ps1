# The time limit and the hang rule of a queue attempt: one table for every run, read from the project config's `Limits` file (examples/limits.example.psd1,
# docs/transport/limits-and-usage.md "The hang rule"). Dot-sourced after job-lib.ps1 (Get-AttemptLimit). Nothing here touches placement.
#
# The file is a data file:
#   @{
#       Idle    = @{ Seconds = 600; CpuSeconds = 2 }                                 # the hang rule of every run (Seconds 0 = off)
#       Dispatcher = 3600                                                            # the limit of a run on this controller when nothing else gives one
#       Classes = @{ 'build' = @{ Limit = 1800; Idle = @{ CpuSeconds = 10 } } }      # per class: its own time limit, its own hang rule, an optional DispatcherLimit (a ceiling on
#                                                                                    # the dispatcher's larger-of-row-and-formula) and an optional SyncLimit (seconds in `syncing`)
#       Rules   = @( @{ Class = 'build'; Match = '(?i)(^|\s)-Full(\s|$)'; Limit = 2700 } )   # a time limit for commands that match, first rule wins
#   }
# A rule's `Match` is a regular expression on the command (its words joined by one space); `Class` is optional (omitted: any class).

# The limits table: the file at $Path, else $env:MQ_LIMITS, else the defaults (the hang rule at 600 s and 2 CPU-seconds, no class rows, no rules).
# A file that cannot be read or parsed gives the defaults, and one WARNING line (per file and process) names the file and the error: a silent fallback would run every
# class on the formula without anyone knowing the table was ignored.
$script:LimitsWarned = @{}
function Import-JobLimits([string]$Path = '') {
    $file = if ($Path) { $Path } elseif ($env:MQ_LIMITS) { $env:MQ_LIMITS } else { '' }
    $t = $null
    if ($file) {
        try { $t = Import-PowerShellDataFile -LiteralPath $file } catch {
            if (-not $script:LimitsWarned.ContainsKey($file)) {
                $script:LimitsWarned[$file] = $true
                Write-Host "$(if ($script:JournalWho) { $script:JournalWho } else { 'job' }): WARNING: $file could not be read ($($_.Exception.Message -replace '\s+', ' ')); the built-in defaults apply (the ranking's formula for every limit, no rules, hang rule 600 s under 2 CPU-seconds)"
            }
        }
    }
    if (-not $t) { $t = @{} }
    if (-not $t.ContainsKey('Idle')) { $t.Idle = @{ Seconds = 600; CpuSeconds = 2 } }
    if (-not $t.ContainsKey('Dispatcher')) { $t.Dispatcher = 3600 }
    if (-not $t.ContainsKey('Classes')) { $t.Classes = @{} }
    $t.Rules = @($(if ($t.ContainsKey('Rules')) { $t.Rules } else { @() }) | Where-Object { $_ -is [hashtable] })
    $t
}

# Seconds a command of $class may run on $machine: the first rule that matches the command (and the class), else the class's own Limit when the table
# lists one, else the ranking's formula (Get-AttemptLimit). 0 = none (the machine is not in the class table: the dispatcher's wrapper has no limit
# of its own).
function Get-ClassLimit([string]$class, [string]$machine, $Ranking, $Limits = $null, [string[]]$Command = @()) {
    $base = Get-AttemptLimit $class $machine $Ranking
    if ($base -le 0) { return 0 }
    if (-not $Limits) { $Limits = Import-JobLimits }
    $text = (@($Command) | ForEach-Object { "$_" }) -join ' '
    foreach ($r in @($Limits.Rules)) {
        if (-not $r.ContainsKey('Limit') -or -not $r.ContainsKey('Match')) { continue }
        if ($r.ContainsKey('Class') -and "$($r.Class)" -ne $class) { continue }
        if ($text -match "$($r.Match)") { $rl = 0; try { $rl = [int]$r.Limit } catch { }; if ($rl -gt 0) { return $rl } }     # a Limit of 0 (or unreadable) falls through, as on the dispatcher
    }
    $cl = 0; if ($Limits.Classes.ContainsKey($class) -and $Limits.Classes[$class].ContainsKey('Limit')) { try { $cl = [int]$Limits.Classes[$class].Limit } catch { } }
    if ($cl -gt 0) { return $cl }
    $base
}

# Seconds a run on the dispatcher (this controller) may last: every run has a limit, none waits for ever. The first rule that matches the command (and the class), else the
# LARGER of the class's own row (`Limit`) and the ranking's formula for the dispatcher's entry in the class table (Get-AttemptLimit), else the file's `Dispatcher` (default 3600).
# The row's numbers are measured on the workers; the dispatcher runs the same class at fewer threads (a split or fallback run shares the controller with its owner), so it keeps
# the formula's limit where that is the larger. A `Limit` of 0 (or less) in a rule or a class row is skipped, not "no limit": a run on the dispatcher always gets one (so it is on a
# worker: Get-ClassLimit skips it too and gives the next source). A class row's optional `DispatcherLimit` is a ceiling on that larger number (a class whose formula grows past what
# the controller may spend); a rule is not capped.
# The wrapper's own wait for a shared slot counts: raise `Dispatcher` (or the class's `Limit`) where a run may wait longer than that.
function Get-DispatcherLimit([string]$class, [string]$machine, $Ranking, $Limits = $null, [string[]]$Command = @()) {
    if (-not $Limits) { $Limits = Import-JobLimits }
    $text = (@($Command) | ForEach-Object { "$_" }) -join ' '
    foreach ($r in @($Limits.Rules)) {
        if (-not $r.ContainsKey('Limit') -or -not $r.ContainsKey('Match')) { continue }
        if ($r.ContainsKey('Class') -and "$($r.Class)" -ne $class) { continue }
        if ($text -match "$($r.Match)") { $rl = 0; try { $rl = [int]$r.Limit } catch { }; if ($rl -gt 0) { return $rl } }     # a Limit of 0 (or unreadable) is no limit: the next source gives one
    }
    $cl = 0; if ($Limits.Classes.ContainsKey($class) -and $Limits.Classes[$class].ContainsKey('Limit')) { try { $cl = [int]$Limits.Classes[$class].Limit } catch { } }
    $base = [int](Get-AttemptLimit $class $machine $Ranking)
    if ($cl -gt 0 -or $base -gt 0) {
        $m = [Math]::Max($cl, $base)
        $cap = 0; if ($Limits.Classes.ContainsKey($class) -and $Limits.Classes[$class].ContainsKey('DispatcherLimit')) { try { $cap = [int]$Limits.Classes[$class].DispatcherLimit } catch { } }
        if ($cap -gt 0 -and $m -gt $cap) { return $cap }
        return $m
    }
    $d = 0; try { $d = [int]$Limits.Dispatcher } catch { }
    if ($d -gt 0) { $d } else { 3600 }
}

# @{ Seconds; CpuSeconds }: the hang rule of a class (Seconds 0 = off). A class row may carry its own Idle.
function Get-ClassIdle([string]$class, $Limits = $null) {
    if (-not $Limits) { $Limits = Import-JobLimits }
    $d = $Limits.Idle
    $o = if ($Limits.Classes.ContainsKey($class) -and $Limits.Classes[$class].ContainsKey('Idle')) { $Limits.Classes[$class].Idle } else { @{} }
    @{ Seconds = $(if ($o.ContainsKey('Seconds')) { [int]$o.Seconds } else { [int]$d.Seconds }); CpuSeconds = $(if ($o.ContainsKey('CpuSeconds')) { [double]$o.CpuSeconds } else { [double]$d.CpuSeconds }) }
}
