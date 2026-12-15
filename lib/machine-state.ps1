# Changing the state of a machine file (docs/machines.md): the three-line rewrite of `mq machine disable|enable`, the end of a disable (`--for`,
# `--until`), and the wait for a machine to drain. Dot-sourced by lib/machines.ps1; defines functions only. Windows PowerShell 5.1 and PowerShell 7.

$script:StateKeys = @('Enabled', 'DisabledUntil', 'DisabledReason')

# Every .psd1 the commands write is UTF-8 with a BOM: Windows PowerShell 5.1 reads a file without one as the ANSI code page, which turns an e-acute of a Root or a reason into two wrong characters.
$script:MachineFileEncoding = New-Object System.Text.UTF8Encoding($true)
function Write-MachineFile([string]$Path, [string]$Text) { [IO.File]::WriteAllText($Path, $Text, $script:MachineFileEncoding) }
# The Windows ANSI code page as an encoding, or $null when there is none to use (not Windows, code page 0 or UTF-8). Windows PowerShell 5.1 has every code page; PowerShell 7
# (.NET Core) needs the code-page provider, which it registers itself on Windows (registered here when it is not).
function Get-MachineAnsiEncoding {
    if ($env:OS -ne 'Windows_NT') { return $null }
    $cp = [Globalization.CultureInfo]::CurrentCulture.TextInfo.ANSICodePage
    if ($cp -le 0 -or $cp -eq 65001) { return $null }
    try { return [Text.Encoding]::GetEncoding($cp) } catch { }
    try {
        $provider = [Type]::GetType('System.Text.CodePagesEncodingProvider, System.Text.Encoding.CodePages', $false)
        if (-not $provider) { $provider = [Text.Encoding].Assembly.GetType('System.Text.CodePagesEncodingProvider') }
        if ($provider) { [Text.Encoding]::RegisterProvider($provider::Instance); return [Text.Encoding]::GetEncoding($cp) }
    } catch { }
    $null
}
# The text of the bytes of a machine file: a BOM names the encoding (UTF-8, UTF-16 either way, UTF-32 either way); without one, valid UTF-8 is UTF-8, anything else is
# the ANSI code page ($Ansi, from Get-MachineAnsiEncoding; $null: no decoder, so the file is refused). The caller writes the file back as UTF-8 with a BOM.
function ConvertFrom-MachineFileBytes([byte[]]$b, $Ansi, [string]$Name) {
    $n = $b.Length
    $dec = { param($enc, $skip) $enc.GetString($b, $skip, $n - $skip) }
    if ($n -ge 4 -and $b[0] -eq 0xFF -and $b[1] -eq 0xFE -and $b[2] -eq 0 -and $b[3] -eq 0) { return (& $dec (New-Object System.Text.UTF32Encoding($false, $false)) 4) }
    if ($n -ge 4 -and $b[0] -eq 0 -and $b[1] -eq 0 -and $b[2] -eq 0xFE -and $b[3] -eq 0xFF) { return (& $dec (New-Object System.Text.UTF32Encoding($true, $false)) 4) }
    if ($n -ge 2 -and $b[0] -eq 0xFF -and $b[1] -eq 0xFE) { return (& $dec (New-Object System.Text.UnicodeEncoding($false, $false)) 2) }
    if ($n -ge 2 -and $b[0] -eq 0xFE -and $b[1] -eq 0xFF) { return (& $dec (New-Object System.Text.UnicodeEncoding($true, $false)) 2) }
    if ($n -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { return (& $dec (New-Object System.Text.UTF8Encoding($false)) 3) }
    try { return (& $dec (New-Object System.Text.UTF8Encoding($false, $true)) 0) } catch { }
    if (-not $Ansi) { throw "$Name is neither UTF-8 nor marked by a BOM: save it as UTF-8" }
    & $dec $Ansi 0
}
function Read-MachineFileText([string]$Path) {
    ConvertFrom-MachineFileBytes ([IO.File]::ReadAllBytes($Path)) (Get-MachineAnsiEncoding) ([IO.Path]::GetFileName($Path))
}

# Test hook: runs between two tries of the swap below (a scriptblock; the tests release their handle there). Default: a short pause.
$script:FileSwapPause = { Start-Sleep -Milliseconds 50 }
# [IO.File]::Replace of $File by $Tmp (the old file kept as $Backup), tried again when a reader holds the file (IOException, about 1 s in all).
function Switch-MachineFile([string]$Tmp, [string]$File, [string]$Backup) {
    for ($try = 1; $true; $try++) {
        try { [IO.File]::Replace($Tmp, $File, $Backup); return }
        catch [IO.IOException], [UnauthorizedAccessException] { if ($try -ge 20) { throw }; & $script:FileSwapPause }
    }
}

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
        # a quoted key at the start of a statement: 'Enabled' = $true
        if ($atStmt -and $null -eq $key -and ($c -eq "'" -or $c -eq '"')) {
            $m = [regex]::Match($Text.Substring($i), '^([''"])([A-Za-z_]\w*)\1[ \t]*=\s*')
            if ($m.Success) { $key = $m.Groups[2].Value; $i += $m.Length; $valStart = $i; $lastNonSpace = $i - 1; $atStmt = $false; continue }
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
                # (the value may start on a later line: `Enabled =` and then `$true` below)
                $m = [regex]::Match($Text.Substring($i), '^([A-Za-z_]\w*)[ \t]*=\s*')
                if ($m.Success) { $key = $m.Groups[1].Value; $i += $m.Length; $valStart = $i; $lastNonSpace = $i - 1; $atStmt = $false; continue }
            }
        }
        if ($c -notmatch '\s') { $lastNonSpace = $i; $atStmt = $false }
        $i++
    }
    @{ Open = $open; Spans = $spans }
}

# A single-quoted PowerShell literal. PowerShell takes the typographic single quotes (U+2018 to U+201B) as quotes too, so each is doubled like the plain one (the class is built from code points: the file stays ASCII).
$script:SingleQuoteChars = '[' + "'" + [string][char]0x2018 + [string][char]0x2019 + [string][char]0x201A + [string][char]0x201B + ']'
function ConvertTo-PsdString([string]$s) { "'" + ($s -replace $script:SingleQuoteChars, '$0$0') + "'" }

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
    # (a list, not the pipeline: with ONE edit the pipeline hands out its three items, not the edit)
    foreach ($e in [object[]]@($edits | Sort-Object { $_[0] } -Descending)) { $out = $out.Substring(0, $e[0]) + $e[2] + $out.Substring($e[1]) }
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
    $old = Read-MachineFileText $file
    $parsed = $true; try { [void](Import-MqDataFile $file) } catch { $parsed = $false }
    try { $new = Set-MachineStateText $old $Enabled $Until $(if ($Enabled) { '' } else { $Reason }) }
    catch {
        $why = $_.Exception.Message
        # a file with no `@{` cannot be rewritten (and is no machine): the person has to remove or restore it
        if ($why -like '*no hashtable*') { $why += "; delete machines\$Name.psd1 by hand (or write the machine again with mq machine add)" }
        throw "could not rewrite $Name.psd1 (it is unchanged): $why"
    }
    if ($new -ceq $old) { return $false }
    $tmp = "$file.$PID.tmp"
    $swapped = $false
    try {
        Write-MachineFile $tmp $new
        if ($parsed) {
            $t = Import-MqDataFile $tmp
            $okEnabled = ($t.Enabled -is [bool] -and $t.Enabled -eq $Enabled)
            $okReason = $Enabled -or ($t.DisabledReason -ceq (Format-MqOneLine $Reason))
            if (-not ($okEnabled -and $okReason)) { throw 'the rewritten file does not read back as asked' }
        } else {
            # the file did not parse before, and the rewrite is made anyway (a broken machine can still be disabled): say so when it still does not
            try { [void](Import-MqDataFile $tmp) } catch { Write-Warning "$Name.psd1 does not parse, before or after the rewrite ($($_.Exception.Message)): the machine reads as invalid until the file is corrected" }
        }
        Switch-MachineFile $tmp $file "$file.bak"
        $swapped = $true
    } catch { throw "could not rewrite $Name.psd1 (it is unchanged): $($_.Exception.Message)" }
    finally { if (-not $swapped) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }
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
# A clock for a wait that must end: its readings are a start time plus a Stopwatch's elapsed time, so a change of the wall clock (a manual change, a sync, a sleep)
# neither shortens nor lengthens the wait. $Elapsed (a test hook) returns the TimeSpan since the start; the default is a running Stopwatch's.
function New-MonotonicClock([scriptblock]$Elapsed = $null) {
    $base = [DateTime]::UtcNow
    if (-not $Elapsed) { $sw = [Diagnostics.Stopwatch]::StartNew(); $Elapsed = { $sw.Elapsed }.GetNewClosure() }
    { $base + (& $Elapsed) }.GetNewClosure()
}
# Returns when the machine has no live lease (a job of any session on this jobs dir) and the probe's `runners` is 0 (a run nobody holds a lease for), or after
# $TimeoutSec. The probe is optional: $Probe = scriptblock name -> @{ Ok; Runners }; none, or one that cannot reach the machine, counts as no runners (a dead
# machine must be removable). The probe (an ssh call) is made only when no lease is held: a held lease already says "not drained". $Sleep and $Clock are for the
# tests (a fake clock; the default is New-MonotonicClock: a Stopwatch, which a change of the wall clock does not move). Needs Get-HeldLeases (lib/job-queue.ps1).
# $SettleSec: a queue process that read the machines up to 5 s ago may still admit a job (the admission rechecks the machine under its lock, but the answer "drained"
# must not depend on that alone), so "drained" is said only after that long (the TimeoutSec still ends the wait first).
# @{ Drained; Leases (the live ones, the last look); Runners ($null = unknown); Waited (seconds) }
function Wait-MachineDrained([string]$JobsDir, [string]$Name, [int]$TimeoutSec = 7200, [scriptblock]$Probe = $null, [int]$PollMs = 2000,
    [scriptblock]$Sleep = { param($ms) Start-Sleep -Milliseconds $ms }, [scriptblock]$Clock = $null, [scriptblock]$Say = $null, [int]$SettleSec = 5) {
    if (-not $Clock) { $Clock = New-MonotonicClock }
    $t0 = & $Clock; $lastSaid = ''
    while ($true) {
        $held = @(Get-HeldLeases $JobsDir $Name)
        $runners = $null
        if ($Probe -and $held.Count -eq 0) { $p = & $Probe $Name; if ($p -and $p.Ok -and "$($p.Runners)" -match '^\d+$') { $runners = [int]$p.Runners } }
        $waited = ((& $Clock) - $t0).TotalSeconds
        $clear = ($held.Count -eq 0 -and (-not $runners))
        $r = @{ Drained = ($clear -and ($waited -ge $SettleSec -or $waited -ge $TimeoutSec)); Leases = $held; Runners = $runners; Waited = $waited }
        if ($r.Drained -or $waited -ge $TimeoutSec) { return $r }
        $said = "$($held.Count)/$runners"
        if ($Say -and $said -ne $lastSaid) { $lastSaid = $said; & $Say "waiting for $Name to drain: $($held.Count) job(s) hold a lease$(if ($null -ne $runners) { ", $runners run(s) there" })" }
        & $Sleep $PollMs
    }
}
