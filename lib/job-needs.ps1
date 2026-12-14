# What a command needs, learned from what it used (docs/needs.md; docs/transport.md, "Usage"). Two parts, no decision of its own:
#   - the learning key: Get-NeedKey gives a command an exact key and a family key, so the same job run from another worktree, with another --target-dir or through a
#     wrapper script keeps one history. The rules for a tool's command line live in its preset (lib/presets/cargo.ps1: Get-CargoNeedKey).
#   - the store: <jobs dir>/needs.json (schema job-needs/1), one entry per machine, kind (exact or family) and key, each with its last samples. Add-NeedSample appends
#     one under needs.lock; Read-NeedStore reads it, cached by its write time. A sample is dropped, never a failed job.
# Dot-source it after lib/job-lib.ps1 (which loads the cargo preset). Windows PowerShell 5.1 and pwsh 7.

$script:NeedScriptPattern = '\.(ps1|sh|js|mjs|cjs|py|cmd|bat)$'
$script:NeedStoreCache = @{}      # needs.json path -> @{ Stamp; Store }
$script:NeedWarned = $false       # one warning per process for a store that could not be read
$script:NeedDefaults = @{ Window = 10; MaxAgeDays = 30; MaxEntries = 1000; MaxBytes = 1048576; LockSeconds = 2 }

function Get-NeedLeaf([string]$p) { (("$p" -replace '\\', '/').TrimEnd('/')) -replace '^.*/', '' }

# ---- the key ----
# One word of the command in key form: `\` is `/`, no leading `./`, a path inside the worktree is relative to it, and the worktree's own name in a path is `{wt}` (two
# worktrees of one project give one key). A word that is not a path keeps its name (`-p core` stays, whatever the worktree is called).
function Format-NeedWord([string]$w, [string]$wt, [string]$wtName, [bool]$ignoreCase) {
    $w = $w.Replace('\', '/')
    $opt = if ($ignoreCase) { [Text.RegularExpressions.RegexOptions]::IgnoreCase } else { [Text.RegularExpressions.RegexOptions]::None }
    if ($wt) {
        if ([string]::Equals($w, $wt, $(if ($ignoreCase) { 'OrdinalIgnoreCase' } else { 'Ordinal' }))) { $w = '.' }
        else { $w = [regex]::Replace($w, '(?<![A-Za-z0-9_])' + [regex]::Escape($wt) + '/', '', $opt) }
    }
    while ($w.StartsWith('./')) { $w = $w.Substring(2) }
    if ($wtName.Length -ge 3 -and $w.Contains('/')) { $w = [regex]::Replace($w, '(?<![A-Za-z0-9._-])' + [regex]::Escape($wtName) + '(?![A-Za-z0-9._-])', '{wt}', $opt) }
    $w
}

# The words of a command as its interpreter sees them: @{ Kind ('powershell', 'bash' or ''); Words (the interpreter named by its short name, its noise flags dropped);
# ScriptAt (the index in $t of the script it runs, -1 = none); Encoded (the -EncodedCommand text) }.
function Read-NeedCommand([string[]]$t) {
    $r = @{ Kind = ''; Words = @($t); ScriptAt = -1; Encoded = '' }
    if (-not $t.Count) { return $r }
    $exe = ((Get-NeedLeaf $t[0]).ToLowerInvariant()) -replace '\.exe$', ''
    if ($exe -eq 'powershell' -or $exe -eq 'pwsh') {
        $r.Kind = 'powershell'; $w = @('powershell'); $i = 1
        while ($i -lt $t.Count) {
            $f = $t[$i]; $lf = $f.ToLowerInvariant()
            if ($lf -in '-noprofile', '-nologo', '-noninteractive') { $i++; continue }
            if ($lf -in '-executionpolicy', '-ep') { $i += 2; continue }
            if ($lf.Length -ge 2 -and ('-encodedcommand'.StartsWith($lf) -or $lf -eq '-ec')) {
                $r.Encoded = if ($i + 1 -lt $t.Count) { $t[$i + 1] } else { '' }
                $w += '-EncodedCommand'; $i = $t.Count; break
            }
            if (($lf -eq '-file' -or $lf -eq '-f') -and $i + 1 -lt $t.Count) { $r.ScriptAt = $i + 1; $w += '-File'; $i++; $w += @($t | Select-Object -Skip $i); $i = $t.Count; break }
            $w += $f; $i++
        }
        $r.Words = $w
        return $r
    }
    if ($exe -eq 'bash') {
        $r.Kind = 'bash'
        for ($i = 1; $i -lt $t.Count; $i++) { if (-not $t[$i].StartsWith('-')) { if ($t[$i] -match $script:NeedScriptPattern) { $r.ScriptAt = $i }; break } }
        $r.Words = @('bash') + @($t | Select-Object -Skip 1)
        return $r
    }
    if ($t[0] -match $script:NeedScriptPattern) { $r.ScriptAt = 0 }
    else { for ($i = 1; $i -lt $t.Count; $i++) { if (-not $t[$i].StartsWith('-')) { if ($t[$i] -match $script:NeedScriptPattern) { $r.ScriptAt = $i }; break } } }
    $r
}

# The keys of a command: @{ Exact; Family }. $Command: the words (a single string is split on blanks). $Class and $Machine: the machine object or its name (only its Os
# matters, for the case of script paths). $Config: @{ Wrappers (scripts that only run the rest of the line, by file name); Presets; Os (windows lowercases script paths);
# Worktree (its path) and WorktreeName }. Family '' = none (an -EncodedCommand has no readable parts). The rules are in docs/needs.md.
function Get-NeedKey($Command, [string]$Class = '', $Machine = $null, $Config = $null) {
    $cfg = if ($Config -is [hashtable]) { $Config } else { @{} }
    $words = if ($Command -is [string]) { @($Command -split '\s+' | Where-Object { $_ }) } else { @($Command | ForEach-Object { "$_" }) }
    $os = "$($cfg.Os)"
    if (-not $os -and $Machine -and $Machine -isnot [string]) { try { $os = "$(Get-MachineProp $Machine 'Os')" } catch { } }
    $win = ($os -eq 'windows')
    $wt = ("$($cfg.Worktree)").Replace('\', '/').TrimEnd('/')
    $wtName = if ($cfg.WorktreeName) { "$($cfg.WorktreeName)" } elseif ($wt) { Get-NeedLeaf $wt } else { '' }
    $t = @($words | ForEach-Object { Format-NeedWord $_ $wt $wtName $win })
    if (-not $t.Count) { return @{ Exact = ''; Family = '' } }
    # wrappers: a script of the project's list that only runs the rest of the line is not part of the key (it may be called through an interpreter, and wrap another wrapper)
    $wrappers = @($cfg.Wrappers | Where-Object { $_ } | ForEach-Object { (Get-NeedLeaf "$_").ToLowerInvariant() })
    $p = Read-NeedCommand $t
    for ($guard = 0; $guard -lt 4 -and $wrappers.Count; $guard++) {
        if ($p.ScriptAt -lt 0 -or $p.ScriptAt + 1 -ge $t.Count -or $wrappers -notcontains (Get-NeedLeaf $t[$p.ScriptAt]).ToLowerInvariant()) { break }
        $t = @($t | Select-Object -Skip ($p.ScriptAt + 1)); $p = Read-NeedCommand $t
    }
    if ($p.Kind -eq 'powershell' -and $p.Encoded) {
        $sha = [Security.Cryptography.SHA256]::Create()
        $hex = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($p.Encoded)) | Select-Object -First 6 | ForEach-Object { '{0:x2}' -f $_ })
        return @{ Exact = "powershell -EncodedCommand #$hex"; Family = '' }
    }
    # a tool's preset knows its own command line (the cargo preset: Get-CargoNeedKey)
    if ($p.Kind -eq '') {
        foreach ($pr in @($cfg.Presets | Where-Object { "$_" -cmatch '^[a-z][a-z0-9-]*$' })) {
            $fn = "Get-$(($pr -split '-' | ForEach-Object { if ($_) { $_.Substring(0, 1).ToUpperInvariant() + $_.Substring(1) } }) -join '')NeedKey"
            if ($fn -eq 'Get-NeedKey' -or -not (Get-Command $fn -CommandType Function -ErrorAction SilentlyContinue)) { continue }
            $k = & $fn @($p.Words)
            if ($k) { return @{ Exact = (($k.Exact | Where-Object { "$_" }) -join ' '); Family = "$($k.Family)" } }
        }
    }
    $w = @($p.Words)
    if ($win) { $w = @($w | ForEach-Object { if ($_ -match $script:NeedScriptPattern) { $_.ToLowerInvariant() } else { $_ } }) }
    $exact = $w -join ' '
    $scr = if ($p.ScriptAt -ge 0) { $t[$p.ScriptAt] } else { '' }
    if ($scr -and $win) { $scr = $scr.ToLowerInvariant() }
    $family = switch ($p.Kind) {
        'powershell' { if ($scr) { "powershell $scr" } else { 'powershell' } }
        'bash' { if ($scr) { "bash $scr" } else { 'bash' } }
        default {
            $exe = ((Get-NeedLeaf $t[0]).ToLowerInvariant()) -replace '\.exe$', ''
            if ($p.ScriptAt -eq 0) { $scr } elseif ($scr) { "$exe $scr" } else { $exe }
        }
    }
    @{ Exact = $exact; Family = $family }
}

# The key config of a project config or of a ranking (both carry NeedKey and Presets): what Get-NeedKey and Add-NeedSample read.
function Get-NeedKeyConfig($Source) {
    $nk = if ($Source -is [hashtable] -and $Source.NeedKey -is [hashtable]) { $Source.NeedKey } else { @{} }
    $c = @{ Wrappers = @($nk.Wrappers | Where-Object { $_ }); Presets = $(if ($Source -is [hashtable]) { @($Source.Presets) } else { @() }) }
    foreach ($k in 'Window', 'MaxAgeDays', 'MaxEntries') { if ($nk.ContainsKey($k)) { $c[$k] = [int]$nk[$k] } }
    $c
}

# ---- the store ----
function Get-NeedStorePath([string]$Dir) { Join-Path $Dir 'needs.json' }
function Write-NeedWarning([string]$text) { if (-not $script:NeedWarned) { $script:NeedWarned = $true; Write-Warning "needs: $text" } }

# The store as read from disk: @{ schema; entries = [...] } (objects of ConvertFrom-Json), or $null when there is none or it cannot be used. A file that cannot be used
# (not JSON, another schema, entries that are not a list) is renamed to needs.json.bad, with one warning per process; the class table then applies, and the next
# write starts afresh. Cached by the file's write time and size, so a poll costs a stat.
function Read-NeedStore([string]$Dir) {
    $path = Get-NeedStorePath $Dir
    $fi = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
    if (-not $fi) { $script:NeedStoreCache.Remove($path); return $null }
    $stamp = "$($fi.LastWriteTimeUtc.Ticks)/$($fi.Length)"
    $hit = $script:NeedStoreCache[$path]
    if ($hit -and $hit.Stamp -eq $stamp) { return $hit.Store }
    $store = $null; $bad = ''
    try {
        $store = [IO.File]::ReadAllText($path) | ConvertFrom-Json
        if ($null -eq $store -or $store.schema -ne 'job-needs/1' -or -not $store.PSObject.Properties['entries']) { $bad = "schema $(if ($store) { $store.schema })"; $store = $null }
    } catch [IO.IOException] { return $null }       # busy right now: no figures this time, not a bad file
    catch { $bad = $_.Exception.Message; $store = $null }
    if ($bad) {
        # only a file that is still the one that was read goes: a writer may have replaced it meanwhile
        $now = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
        if ($now -and "$($now.LastWriteTimeUtc.Ticks)/$($now.Length)" -eq $stamp) { try { Move-Item -LiteralPath $path -Destination "$path.bad" -Force } catch { } }
        Write-NeedWarning "$path could not be read ($bad); moved to needs.json.bad, the class table applies"
        $script:NeedStoreCache.Remove($path)
        return $null
    }
    $script:NeedStoreCache[$path] = @{ Stamp = $stamp; Store = $store }
    $store
}

# the store file as the writer's own model: a list of ordered entries, each with a list of ordered samples
function ConvertTo-NeedModel($store) {
    $list = New-Object Collections.ArrayList
    foreach ($e in @($store.entries)) {
        if (-not $e -or -not "$($e.key)" -or "$($e.kind)" -notin 'exact', 'family') { continue }
        $ss = New-Object Collections.ArrayList
        foreach ($s in @($e.samples)) {
            if (-not $s -or $null -eq $s.t) { continue }
            [void]$ss.Add([ordered]@{ t = [long]$s.t; outcome = "$($s.outcome)"; sec = [int]$s.sec; peakMemMb = [long]$s.peakMemMb; avgCores = [double]$s.avgCores; peakCores = [double]$s.peakCores; cpuSec = [double]$s.cpuSec })
        }
        [void]$list.Add([ordered]@{ machine = "$($e.machine)"; kind = "$($e.kind)"; key = "$($e.key)"; class = "$($e.class)"; used = [long]$e.used; samples = $ss })
    }
    , $list      # (the comma: the list itself, not its items, leaves the function)
}
function ConvertTo-NeedJson($model) {
    $entries = @(foreach ($e in $model) { [ordered]@{ machine = $e.machine; kind = $e.kind; key = $e.key; class = $e.class; used = $e.used; samples = @($e.samples.ToArray()) } })
    ConvertTo-Json -InputObject ([ordered]@{ schema = 'job-needs/1'; entries = $entries }) -Depth 6 -Compress
}

# A lock on <dir>\needs.lock: an exclusive open, tried every 50 ms for $Seconds. Returns the stream to Dispose, or $null.
function Enter-NeedLock([string]$Dir, [double]$Seconds = 2) {
    if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Force $Dir | Out-Null }
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    while ($true) {
        try { return (New-Object IO.FileStream (Join-Path $Dir 'needs.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
        catch [IO.DirectoryNotFoundException], [UnauthorizedAccessException] { return $null }      # no folder, no access: lasting, not a lock held by somebody
        catch [IO.IOException] { }
        if ([DateTime]::UtcNow -ge $until) { return $null }
        Start-Sleep -Milliseconds 50
    }
}

# Adds the sample of one attempt to the entry of its exact key and to the entry of its family key (docs/needs.md). $Sample: Machine (name), Os,
# Class, Command, Worktree (the path), Config (Get-NeedKeyConfig; also Window, MaxAgeDays, MaxEntries), Outcome (ok, failed, limit, infra, stopped), Sec (the command's
# seconds), PeakMb, AvgCores, PeakCores, CpuSec; optional Key (@{ Exact; Family }, else computed), Now (epoch ms), LockSeconds. Returns $true when it was stored.
# It stores only a usable sample: a measured peak, 2 s or more, and an outcome that counts: `ok` always, `failed` and `limit` only when the peak is above every one
# the entry holds (a test that fails in 6 s must not drag down the figures of the 2-minute run), `infra` and `stopped` never. It never throws: no lock in 2 s, a
# store that cannot be written, a corrupt one (it starts afresh) cost this sample and nothing else.
function Add-NeedSample([string]$Dir, [hashtable]$Sample) {
    try {
        $s = $Sample
        $cfg = if ($s.Config -is [hashtable]) { $s.Config } else { @{} }
        $lim = @{}; foreach ($k in $script:NeedDefaults.Keys) { $lim[$k] = if ($cfg.ContainsKey($k) -and [int]$cfg[$k] -gt 0) { [int]$cfg[$k] } else { $script:NeedDefaults[$k] } }
        $outcome = "$($s.Outcome)"; $peak = [long]$s.PeakMb; $sec = [double]$s.Sec
        if ($peak -le 0 -or $sec -lt 2 -or $outcome -notin 'ok', 'failed', 'limit') { return $false }
        $kc = @{} + $cfg; if ($s.Os) { $kc.Os = "$($s.Os)" }; if ($s.Worktree) { $kc.Worktree = "$($s.Worktree)" }
        $key = if ($s.Key) { $s.Key } else { Get-NeedKey $s.Command "$($s.Class)" $null $kc }
        if (-not "$($key.Exact)") { return $false }
        $now = if ($s.Now) { [long]$s.Now } else { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
        $sample = [ordered]@{ t = $now; outcome = $outcome; sec = [int][Math]::Round($sec); peakMemMb = $peak
            avgCores = [Math]::Round([Math]::Max(0.0, [double]$s.AvgCores), 2); peakCores = [Math]::Round([Math]::Max(0.0, [double]$s.PeakCores), 2); cpuSec = [Math]::Round([Math]::Max(0.0, [double]$s.CpuSec), 2) }
        $lockSec = if ($s.LockSeconds) { [double]$s.LockSeconds } else { $lim.LockSeconds }
        $lock = Enter-NeedLock $Dir $lockSec
        if (-not $lock) { return $false }
        try {
            $path = Get-NeedStorePath $Dir
            $model = New-Object Collections.ArrayList
            if (Test-Path -LiteralPath $path) {
                $script:NeedStoreCache.Remove($path)
                $read = Read-NeedStore $Dir      # (a corrupt file is moved aside here: the model stays empty)
                if ($read) { $model = ConvertTo-NeedModel $read }
            }
            $targets = New-Object Collections.ArrayList
            [void]$targets.Add(@('exact', "$($key.Exact)"))
            if ("$($key.Family)") { [void]$targets.Add(@('family', "$($key.Family)")) }
            $added = $false
            foreach ($tg in $targets) {
                $entry = $model | Where-Object { $_.machine -ceq "$($s.Machine)" -and $_.kind -ceq $tg[0] -and $_.key -ceq $tg[1] } | Select-Object -First 1
                if (-not $entry) { $entry = [ordered]@{ machine = "$($s.Machine)"; kind = $tg[0]; key = $tg[1]; class = ''; used = $now; samples = (New-Object Collections.ArrayList) }; [void]$model.Add($entry) }
                $entry.class = "$($s.Class)"; $entry.used = $now
                $top = 0; foreach ($x in $entry.samples) { if ($x.peakMemMb -gt $top) { $top = $x.peakMemMb } }
                if ($outcome -ne 'ok' -and $entry.samples.Count -gt 0 -and $peak -le $top) { continue }
                [void]$entry.samples.Add($sample); $added = $true
            }
            if (-not $added) { return $false }       # (nothing changed, nothing is written)
            # trim: samples older than MaxAgeDays go, then all but the newest Window; an entry with none left goes; then the least recently used entries until at most
            # MaxEntries remain and the file is under MaxBytes
            $oldest = $now - [long]$lim.MaxAgeDays * 86400000
            foreach ($e in @($model)) {
                $keep = @($e.samples | Where-Object { $_.t -ge $oldest } | Sort-Object { $_.t } | Select-Object -Last $lim.Window)
                $e.samples = New-Object Collections.ArrayList; foreach ($x in $keep) { [void]$e.samples.Add($x) }
                if ($e.samples.Count -eq 0) { $model.Remove($e) }
            }
            $order = @($model | Sort-Object { $_.used } -Descending)
            while ($order.Count -gt $lim.MaxEntries) { $model.Remove($order[-1]); $order = @($order | Select-Object -First ($order.Count - 1)) }
            $text = ConvertTo-NeedJson $model
            while ([Text.Encoding]::UTF8.GetByteCount($text) -gt $lim.MaxBytes -and $order.Count -gt 1) { $model.Remove($order[-1]); $order = @($order | Select-Object -First ($order.Count - 1)); $text = ConvertTo-NeedJson $model }
            $tmp = "$path.$PID.tmp"
            [IO.File]::WriteAllText($tmp, $text, (New-Object Text.UTF8Encoding $false))
            if (Test-Path -LiteralPath $path) { [IO.File]::Replace($tmp, $path, [NullString]::Value) } else { [IO.File]::Move($tmp, $path) }
            $script:NeedStoreCache.Remove($path)
        } finally { $lock.Dispose() }
        return $true
    } catch { return $false }
}
