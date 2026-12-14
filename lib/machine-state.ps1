# Changing the state of a machine file (docs/machines.md): the three-line rewrite of `mq machine disable|enable`, the end of a disable (`--for`,
# `--until`), and the wait for a machine to drain. Dot-sourced by lib/machines.ps1; defines functions only. Windows PowerShell 5.1 and PowerShell 7.

$script:StateKeys = @('Enabled', 'DisabledUntil', 'DisabledReason')

# The top-level assignments of a machine file's hashtable, found without parsing it: strings, comments, here-strings and nested ( ) { } are skipped, so a
# `Enabled = ...` inside `Project = @{ ... }` is never taken. @{ Open = <index just after the first {> ; Spans = name -> @(valueStart, valueEnd) } for the
# keys in $Keys; Open is -1 when the text has no hashtable. A value ends at `;`, a line end or the closing brace of the table.
function Find-TopLevelKeys([string]$Text, [string[]]$Keys) {
    $spans = @{}; $open = -1; $depth = 0; $atStmt = $false
    $key = $null; $valStart = -1; $lastNonSpace = -1
    $n = $Text.Length; $i = 0
    $close = {
        if ($null -ne $key) { if ($Keys -contains $key -and -not $spans.ContainsKey($key)) { $spans[$key] = @($valStart, ($lastNonSpace + 1)) }; $key = $null }
    }
    while ($i -lt $n) {
        $c = $Text[$i]
        if ($c -eq '#') { while ($i -lt $n -and $Text[$i] -ne "`n") { $i++ }; continue }
        if ($c -eq '<' -and $i + 1 -lt $n -and $Text[$i + 1] -eq '#') { $e = $Text.IndexOf('#>', $i + 2); $i = if ($e -lt 0) { $n } else { $e + 2 }; continue }
        if ($c -eq '@' -and $i + 2 -lt $n -and ($Text[$i + 1] -eq "'" -or $Text[$i + 1] -eq '"') -and $Text[$i + 2] -match '[\r\n]') {
            $q = $Text[$i + 1]; $e = $Text.IndexOf("`n$q@", $i + 2); $i = if ($e -lt 0) { $n } else { $e + 3 }; $lastNonSpace = $i - 1; continue
        }
        if ($c -eq "'" -or $c -eq '"') {
            $q = $c; $i++
            while ($i -lt $n) {
                if ($Text[$i] -eq '`' -and $q -eq '"') { $i += 2; continue }
                if ($Text[$i] -eq $q) { if ($i + 1 -lt $n -and $Text[$i + 1] -eq $q) { $i += 2; continue }; break }
                $i++
            }
            $i++; $lastNonSpace = $i - 1; $atStmt = $false; continue
        }
        if ($c -eq '{' -or $c -eq '(') {
            $depth++
            if ($c -eq '{' -and $depth -eq 1) { $open = $i + 1; $atStmt = $true } else { $atStmt = $false }
            $lastNonSpace = $i; $i++; continue
        }
        if ($c -eq '}' -or $c -eq ')') {
            if ($depth -eq 1 -and $c -eq '}') { . $close }
            $depth--; $atStmt = $false; $lastNonSpace = $i; $i++
            if ($depth -le 0) { break }
            continue
        }
        if ($depth -eq 1) {
            if ($c -eq ';' -or $c -eq "`n") { . $close; $atStmt = $true; $i++; continue }
            if ($atStmt -and $null -eq $key -and $c -match '[A-Za-z_]') {
                $m = [regex]::Match($Text.Substring($i), '^([A-Za-z_]\w*)[ \t]*=[ \t]*')
                if ($m.Success) { $key = $m.Groups[1].Value; $i += $m.Length; $valStart = $i; $lastNonSpace = $i - 1; $atStmt = $false; continue }
            }
        }
        if ($c -notmatch '\s') { $lastNonSpace = $i; $atStmt = $false }
        $i++
    }
    @{ Open = $open; Spans = $spans }
}

function ConvertTo-PsdString([string]$s) { "'" + $s.Replace("'", "''") + "'" }

# $Text with Enabled, DisabledUntil and DisabledReason set. A key the file has keeps its place and its `key =` text, only the value changes; a key it lacks is
# inserted on its own line after the opening `@{`. Everything else (comments, order, other keys) is untouched, and the line ending of the file is kept.
function Set-MachineStateText([string]$Text, [bool]$Enabled, [string]$Until = '', [string]$Reason = '') {
    $found = Find-TopLevelKeys $Text $script:StateKeys
    if ($found.Open -lt 0) { throw 'the file has no hashtable (@{ ... })' }
    $nl = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $vals = [ordered]@{
        Enabled = $(if ($Enabled) { '$true' } else { '$false' })
        DisabledUntil = (ConvertTo-PsdString $Until)
        DisabledReason = (ConvertTo-PsdString ((Format-MqOneLine $Reason)))
    }
    $edits = @(); $insert = @()
    foreach ($k in $vals.Keys) {
        if ($found.Spans.ContainsKey($k)) { $edits += , @($found.Spans[$k][0], $found.Spans[$k][1], $vals[$k]) } else { $insert += "    $k = $($vals[$k])" }
    }
    $out = $Text
    foreach ($e in ($edits | Sort-Object { $_[0] } -Descending)) { $out = $out.Substring(0, $e[0]) + $e[2] + $out.Substring($e[1]) }
    if ($insert.Count) {
        # (the edits above all lie after Open, so Open is still the right index)
        $rest = $out.Substring($found.Open)
        $block = $nl + ($insert -join $nl)
        if ($rest -notmatch '^[ \t]*\r?\n') { $block += $nl }
        $out = $out.Substring(0, $found.Open) + $block + $rest
    }
    $out
}

# Writes the new state into <Path>\machines\<Name>.psd1 (Path = the machines folder). Refuses a legacy single file. The result is parsed before it replaces
# the file (a rewrite that would break the file throws and leaves it as it was); the old file is kept as <Name>.psd1.bak. Returns $true when it wrote.
function Set-MachineState([string]$Path, [string]$Name, [bool]$Enabled, [string]$Until = '', [string]$Reason = '') {
    if (Test-Path -LiteralPath $Path -PathType Leaf) { throw "$Path is a legacy single file (read only): run: mq machine import $Path" }
    $file = Join-Path (Join-Path $Path 'machines') "$Name.psd1"
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "no machine '$Name' (no file $Name.psd1 in the machines folder)" }
    if (-not $Enabled -and -not "$Reason".Trim()) { throw 'a reason is required to disable a machine' }
    $old = [IO.File]::ReadAllText($file)
    $parsed = $true; try { [void](Import-MqDataFile $file) } catch { $parsed = $false }
    $new = Set-MachineStateText $old $Enabled $Until $(if ($Enabled) { '' } else { $Reason })
    if ($new -ceq $old) { return $false }
    $tmp = "$file.$PID.tmp"
    [IO.File]::WriteAllText($tmp, $new, (New-Object System.Text.UTF8Encoding($false)))
    try {
        if ($parsed) {
            $t = Import-MqDataFile $tmp
            $okEnabled = ($t.Enabled -is [bool] -and $t.Enabled -eq $Enabled)
            $okReason = $Enabled -or ($t.DisabledReason -ceq (Format-MqOneLine $Reason))
            if (-not ($okEnabled -and $okReason)) { throw 'the rewritten file does not read back as asked' }
        }
        [IO.File]::Replace($tmp, $file, "$file.bak")
    } catch { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue; throw "could not rewrite $Name.psd1 (it is unchanged): $($_.Exception.Message)" }
    $true
}

# ---- the end of a disable ----
# `--for 2h` (m, h, d) or `--until <time>`: an ISO 8601 time (with an offset, or the controller's local time without), `yyyy-MM-dd HH:mm`, `HH:mm` (the next one) or
# `Tue 14:00` (the next Tuesday at 14:00). Returns the ISO 8601 text with an offset that goes into DisabledUntil, '' when neither is given. Throws on a bad or past time.
function ConvertTo-DisableEnd([string]$For = '', [string]$Until = '', [datetime]$Now = (Get-Date)) {
    if ($For -and $Until) { throw 'give --for or --until, not both' }
    $fmt = 'yyyy-MM-ddTHH:mm:sszzz'
    $nowO = [DateTimeOffset]$Now
    if ($For) {
        $m = [regex]::Match($For, '^(\d{1,4})\s*(m|min|h|d)$')
        if (-not $m.Success) { throw "--for '$For' is not a length of time (30m, 2h, 1d)" }
        $v = [int]$m.Groups[1].Value
        if ($v -lt 1) { throw "--for '$For' is not a length of time (30m, 2h, 1d)" }
        $end = switch ($m.Groups[2].Value) { 'd' { $nowO.AddDays($v) } 'h' { $nowO.AddHours($v) } default { $nowO.AddMinutes($v) } }
        return $end.ToString($fmt, $script:Invariant)
    }
    if (-not $Until) { return '' }
    $t = $Until.Trim()
    $iso = ConvertTo-IsoOffset $t
    if ($iso) { $end = $iso }
    else {
        $local = $Now; if ($local.Kind -eq [DateTimeKind]::Utc) { $local = $local.ToLocalTime() }
        $d = [datetime]::MinValue
        if ($t -match '^(Mon|Tue|Wed|Thu|Fri|Sat|Sun)\s+([01]?\d|2[0-3]):([0-5]\d)$') {
            $want = [array]::IndexOf($script:Days, $Matches[1]); $tod = [datetime]::ParseExact(('{0:00}:{1}' -f [int]$Matches[2], $Matches[3]), 'HH:mm', $script:Invariant).TimeOfDay
            $cand = $local.Date + $tod
            $add = (($want - [int]$local.DayOfWeek) + 7) % 7
            $cand = $cand.AddDays($add); if ($cand -le $local) { $cand = $cand.AddDays(7) }
            $d = $cand
        }
        elseif ($t -match '^([01]?\d|2[0-3]):([0-5]\d)$') {
            $cand = $local.Date + [datetime]::ParseExact(('{0:00}:{1}' -f [int]$Matches[1], $Matches[2]), 'HH:mm', $script:Invariant).TimeOfDay
            if ($cand -le $local) { $cand = $cand.AddDays(1) }
            $d = $cand
        }
        elseif (-not [datetime]::TryParseExact($t, [string[]]@('yyyy-MM-dd HH:mm', 'yyyy-MM-ddTHH:mm', 'yyyy-MM-dd HH:mm:ss', 'yyyy-MM-ddTHH:mm:ss'), $script:Invariant, [Globalization.DateTimeStyles]::None, [ref]$d)) {
            throw "--until '$Until' is not a time (2030-01-31T14:00:00+01:00, 2030-01-31 14:00, 14:00 or Tue 14:00)"
        }
        $end = [DateTimeOffset]::new([datetime]::SpecifyKind($d, [DateTimeKind]::Unspecified), [TimeZoneInfo]::Local.GetUtcOffset($d))
    }
    if ($end -le $nowO) { throw "--until '$Until' is in the past" }
    $end.ToString($fmt, $script:Invariant)
}

# ---- waiting for a drain ----
# Returns when the machine has no live lease (a job of any session on this jobs dir) and the probe's `runners` is 0 (a run nobody holds a lease for), or after
# $TimeoutSec. The probe is optional: $Probe = scriptblock name -> @{ Ok; Runners }; none, or one that cannot reach the machine, counts as no runners (a dead
# machine must be removable). $Sleep and $Clock are for the tests (a fake clock). Needs Get-HeldLeases (lib/job-queue.ps1).
# @{ Drained; Leases (the live ones, the last look); Runners ($null = unknown); Waited (seconds) }
function Wait-MachineDrained([string]$JobsDir, [string]$Name, [int]$TimeoutSec = 7200, [scriptblock]$Probe = $null, [int]$PollMs = 2000,
    [scriptblock]$Sleep = { param($ms) Start-Sleep -Milliseconds $ms }, [scriptblock]$Clock = { Get-Date }, [scriptblock]$Say = $null) {
    $t0 = & $Clock; $lastSaid = ''
    while ($true) {
        $held = @(Get-HeldLeases $JobsDir $Name)
        $runners = $null
        if ($Probe) { $p = & $Probe $Name; if ($p -and $p.Ok -and "$($p.Runners)" -match '^\d+$') { $runners = [int]$p.Runners } }
        $waited = ((& $Clock) - $t0).TotalSeconds
        $r = @{ Drained = ($held.Count -eq 0 -and (-not $runners)); Leases = $held; Runners = $runners; Waited = $waited }
        if ($r.Drained -or $waited -ge $TimeoutSec) { return $r }
        $said = "$($held.Count)/$runners"
        if ($Say -and $said -ne $lastSaid) { $lastSaid = $said; & $Say "waiting for $Name to drain: $($held.Count) job(s) hold a lease$(if ($null -ne $runners) { ", $runners run(s) there" })" }
        & $Sleep $PollMs
    }
}
