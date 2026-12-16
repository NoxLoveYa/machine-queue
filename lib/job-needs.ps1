# What a command needs, learned from what it used (docs/needs.md; docs/transport/limits-and-usage.md, "Usage"). Two parts, no decision of its own:
#   - the learning key: Get-NeedKey gives a command an exact key and a family key, so the same job run from another worktree, with another --target-dir or through a
#     wrapper script keeps one history. The rules for a tool's command line live in its preset (lib/presets/cargo.ps1: Get-CargoNeedKey).
#   - the store: <jobs dir>/needs.json (schema job-needs/1), one entry per machine, kind (exact or family) and key, each with its last samples. Add-NeedSample appends
#     one under needs.lock; Read-NeedStore reads it, cached by its write time. A sample is dropped, never a failed job, and a store that cannot be read is never overwritten.
#     What the store keeps is decided by a write counter (`seq`, `n` of a sample, `usedN` of an entry), never by a clock; the clock `t` only lets a reader skip samples that are too old or from the future.
# Dot-source it after lib/job-lib.ps1 (which loads the cargo preset). Windows PowerShell 5.1 and pwsh 7.

$script:NeedScriptPattern = '\.(ps1|sh|js|mjs|cjs|py|cmd|bat)$'
$script:NeedStoreCache = @{}      # needs.json path -> @{ Stamp; Store } (Store $null: a file that is not usable, cached so a poll costs a stat)
$script:NeedWarned = $false       # one warning per process for a store that could not be read
$script:NeedDefaults = @{ Window = 10; MaxAgeDays = 30; MaxEntries = 1000; MaxBytes = 262144; LockSeconds = 2 }
$script:NeedSep = [string][char]31
$script:NeedFutureMs = 86400000L     # a sample dated further ahead than this (a clock that stepped forward) is "from the future": readers skip it (the store keeps it until the counter pushes it out)
$script:NeedWindowMax = 100          # the most samples an entry keeps (NeedKey.Window's cap in lib/config.ps1): 170 + the key's text + 130 per sample must fit the 16 KB of an entry
$script:NeedEntryBytes = 16384; $script:NeedEntryBase = 170; $script:NeedSampleBytes = 130      # (the estimate of an entry's JSON size: no serializing to cut a store)
$script:NeedLastSkips = @{}          # why Add-NeedSamples left samples out in the last call (reason -> count); Import-NeedSeed prints them
$script:NeedSampleNumbers = 't', 'sec', 'peakMemMb', 'avgCores', 'peakCores', 'cpuSec'
$script:NeedOutcomes = 'ok', 'failed', 'limit'      # the outcomes a stored sample can have (what readers count); another text is no sample
$script:NeedCounterMax = 9e15                       # a counter or time of a stored sample at or above this is renumbered / rebuilt on read (past 2^53 a double cannot count; ConvertTo-NeedCounter refuses it)
$script:NeedHook = $null          # test seam: a scriptblock called as ($name, $arg) at 'read', 'lock-wait', 'locked' and 'replace' (before each try to put the new file in place)
$script:NeedFastJson = $null      # $null = not tried yet, $true = System.Web.Extensions' serializer is used, $false = ConvertFrom-Json / ConvertTo-Json (also a test switch)
$script:NeedJs = $null
$script:NeedWarm = $false         # Initialize-NeedWriter has run in this process
$script:NeedLastWriter = ''       # which writer made the text of the last write: 'fast' (System.Web.Extensions) or 'fallback' (ConvertTo-Json); a test asserts it

function Get-NeedLeaf([string]$p) { (("$p" -replace '\\', '/').TrimEnd('/')) -replace '^.*/', '' }
function Invoke-NeedHook([string]$name, $arg = $null) { if ($script:NeedHook) { & $script:NeedHook $name $arg } }

# ---- the key ----
# One word of the command in key form: `\` is `/`, no leading `./`, a path inside the worktree is relative to it, and the worktree's own name in an ABSOLUTE path is
# `{wt}` (two worktrees of one project give one key; a relative path such as crates/core/run.sh in a worktree called `core` keeps its name). The user's home folder,
# %USERPROFILE% and $HOME are `~`, so a key does not carry the owner's name. A word that is not a path keeps its name (`-p core` stays, whatever the worktree is called).
function Format-NeedWord([string]$w, [string]$wt, [string]$wtName, [bool]$ignoreCase, [string]$homeDir = '') {
    $w = $w.Replace('\', '/')
    $opt = if ($ignoreCase) { [Text.RegularExpressions.RegexOptions]::IgnoreCase } else { [Text.RegularExpressions.RegexOptions]::None }
    if ($wt) {
        if ([string]::Equals($w, $wt, $(if ($ignoreCase) { 'OrdinalIgnoreCase' } else { 'Ordinal' }))) { $w = '.' }
        else { $w = [regex]::Replace($w, '(?<![A-Za-z0-9_])' + [regex]::Escape($wt) + '/', '', $opt) }
    }
    while ($w.StartsWith('./')) { $w = $w.Substring(2) }
    if ($homeDir) { $w = [regex]::Replace($w, '(?<![A-Za-z0-9_])' + [regex]::Escape($homeDir) + '(?=/|$)', '~', $opt) }
    $w = [regex]::Replace($w, '%USERPROFILE%', '~', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $w = [regex]::Replace($w, '\$HOME(?![A-Za-z0-9_])', '~')
    if ($wtName.Length -ge 3) {
        $v = if ($w -match '^-[^=/]*=') { $w.Substring($w.IndexOf('=') + 1) } else { $w }      # --out=E:/x/{wt}: the value is the path
        if ($v -match '^([A-Za-z]:/|/|~/)') { $w = [regex]::Replace($w, '(?<![A-Za-z0-9._-])' + [regex]::Escape($wtName) + '(?![A-Za-z0-9._-])', '{wt}', $opt) }
    }
    $w
}

# 12 hex digits of the SHA-256 of a text: what stands in a key for a command line that is only text (-EncodedCommand, -Command, bash -c).
function Get-NeedHash([string]$text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text)) | Select-Object -First 6 | ForEach-Object { '{0:x2}' -f $_ })
}

# The words of a command as its interpreter sees them: @{ Kind ('powershell', 'bash' or ''); Words (the interpreter named by its short name, its noise flags dropped);
# ScriptAt (the index in $t of the script it runs, -1 = none); Hashed (the text of -EncodedCommand, -Command or bash -c, $null = none; Words then end with its flag) }.
function Read-NeedCommand([string[]]$t) {
    $r = @{ Kind = ''; Words = @($t); ScriptAt = -1; Hashed = $null }
    if (-not $t.Count) { return $r }
    $exe = ((Get-NeedLeaf $t[0]).ToLowerInvariant()) -replace '\.exe$', ''
    if ($exe -eq 'powershell' -or $exe -eq 'pwsh') {
        $r.Kind = 'powershell'; $w = @('powershell'); $i = 1
        while ($i -lt $t.Count) {
            $f = $t[$i]; $lf = $f.ToLowerInvariant()
            $nm = $lf; $colon = $false
            if ($lf -match '^(-[a-z]+):') { $nm = $Matches[1]; $colon = $true }      # -ExecutionPolicy:Bypass
            if ($lf -in '-noprofile', '-nologo', '-noninteractive') { $i++; continue }
            # -ExecutionPolicy, -ep and every abbreviation PowerShell accepts (-ex, -exe, ...; -e is -EncodedCommand)
            if ($nm -eq '-ep' -or ($nm.Length -ge 3 -and '-executionpolicy'.StartsWith($nm))) { $i += $(if ($colon) { 1 } else { 2 }); continue }
            if ($lf.Length -ge 2 -and ('-encodedcommand'.StartsWith($lf) -or $lf -eq '-ec')) {
                if ($i + 1 -lt $t.Count) { $r.Hashed = $t[$i + 1] }
                $w += '-EncodedCommand'; $i = $t.Count; break
            }
            if ($lf.Length -ge 2 -and '-command'.StartsWith($lf) -and $i + 1 -lt $t.Count) {
                $r.Hashed = (@($t | Select-Object -Skip ($i + 1)) -join ' ')
                $w += '-Command'; $i = $t.Count; break
            }
            if (($lf -eq '-file' -or $lf -eq '-f') -and $i + 1 -lt $t.Count) { $r.ScriptAt = $i + 1; $w += '-File'; $i++; $w += @($t | Select-Object -Skip $i); $i = $t.Count; break }
            $w += $f; $i++
        }
        $r.Words = $w
        return $r
    }
    if ($exe -eq 'bash') {
        $r.Kind = 'bash'
        $r.Words = @('bash') + @($t | Select-Object -Skip 1)
        for ($i = 1; $i -lt $t.Count; $i++) {
            $a = $t[$i]
            if ($a -ceq '-o' -or $a -ceq '+o' -or $a -ceq '-O' -or $a -ceq '+O') { $i++; continue }      # an option name follows
            if ($a -cmatch '^-[A-Za-z]*c[A-Za-z]*$') {      # -c, -lc, -ec ...: the rest is the command text
                if ($i + 1 -lt $t.Count) { $r.Hashed = (@($t | Select-Object -Skip ($i + 1)) -join ' '); $r.Words = @('bash') + @($t[1..$i]) }
                break
            }
            if (-not $a.StartsWith('-')) { if ($a -match $script:NeedScriptPattern) { $r.ScriptAt = $i }; break }
        }
        return $r
    }
    if ($t[0] -match $script:NeedScriptPattern) { $r.ScriptAt = 0 }
    else { for ($i = 1; $i -lt $t.Count; $i++) { if (-not $t[$i].StartsWith('-')) { if ($t[$i] -match $script:NeedScriptPattern) { $r.ScriptAt = $i }; break } } }
    $r
}

# The keys of a command: @{ Exact; Family }. $Command: the words (a single string is split on blanks). $Class and $Machine: the machine object or its name (only its Os
# matters, for the case of script paths). $Config: @{ Wrappers (scripts that only run the rest of the line, by file name); Presets; Os (windows lowercases script paths);
# Worktree (its path) and WorktreeName; Home (the home folder shown as `~`, default $HOME) }. Family '' = none (a command line that is only text has no readable parts).
# The rules are in docs/needs.md.
function Get-NeedKey($Command, [string]$Class = '', $Machine = $null, $Config = $null) {
    $cfg = if ($Config -is [hashtable]) { $Config } else { @{} }
    $words = if ($Command -is [string]) { @($Command -split '\s+' | Where-Object { $_ }) } else { @($Command | ForEach-Object { "$_" }) }
    $os = "$($cfg.Os)"
    if (-not $os -and $Machine -and $Machine -isnot [string]) { try { $os = "$(Get-MachineProp $Machine 'Os')" } catch { } }
    $win = ($os -eq 'windows')
    $wt = ("$($cfg.Worktree)").Replace('\', '/').TrimEnd('/')
    $wtName = if ($cfg.WorktreeName) { "$($cfg.WorktreeName)" } elseif ($wt) { Get-NeedLeaf $wt } else { '' }
    $homeRaw = if ($cfg.ContainsKey('Home')) { "$($cfg.Home)" } else { "$HOME" }
    $homeDir = $homeRaw.Replace('\', '/').TrimEnd('/')
    if ($homeDir.Length -lt 3) { $homeDir = '' }
    $t = @($words | ForEach-Object { Format-NeedWord $_ $wt $wtName $win $homeDir })
    if (-not $t.Count) { return @{ Exact = ''; Family = '' } }
    # wrappers: a script of the project's list that only runs the rest of the line is not part of the key (it may be called through an interpreter, and wrap another wrapper)
    $wrappers = @($cfg.Wrappers | Where-Object { $_ } | ForEach-Object { (Get-NeedLeaf "$_").ToLowerInvariant() })
    $p = Read-NeedCommand $t
    for ($guard = 0; $guard -lt 4 -and $wrappers.Count; $guard++) {
        if ($p.ScriptAt -lt 0 -or $p.ScriptAt + 1 -ge $t.Count -or $wrappers -notcontains (Get-NeedLeaf $t[$p.ScriptAt]).ToLowerInvariant()) { break }
        $t = @($t | Select-Object -Skip ($p.ScriptAt + 1)); $p = Read-NeedCommand $t
    }
    # a command line that is only text (-EncodedCommand, -Command, bash -c) is a hash of that text: the key keeps no command text, and it has no family
    if ($null -ne $p.Hashed) { return @{ Exact = ((@($p.Words) + "#$(Get-NeedHash $p.Hashed)") -join ' '); Family = '' } }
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
    foreach ($k in 'Window', 'MaxAgeDays', 'MaxEntries') { if ($nk.ContainsKey($k)) { try { $c[$k] = [int]$nk[$k] } catch { } } }      # (a value past Int32 is left out: the default stands; Test-ProjectConfig names it)
    $c
}

# ---- the store ----
function Get-NeedStorePath([string]$Dir) { Join-Path $Dir 'needs.json' }
function Write-NeedWarning([string]$text) { if (-not $script:NeedWarned) { $script:NeedWarned = $true; Write-Warning "needs: $text" } }

# JSON text <-> objects. The fast path is System.Web.Extensions' serializer (Windows PowerShell 5.1 only, `PSEdition` Desktop): about ten times quicker than
# ConvertFrom-Json on a store of this size, and it gives dictionaries, where ConvertFrom-Json gives objects; Get-NeedValue reads both. pwsh 7 has no such assembly
# and uses ConvertFrom-Json / ConvertTo-Json. Loading the assembly costs about 100 ms in a fresh process, so Add-NeedSample calls this before it takes the lock.
function Get-NeedSerializer {
    if ($script:NeedFastJson -eq $false) { return $null }
    if (-not $script:NeedJs) {
        if ($PSVersionTable.PSEdition -ne 'Desktop') { $script:NeedFastJson = $false; return $null }
        try {
            Add-Type -AssemblyName System.Web.Extensions -ErrorAction Stop
            $js = New-Object System.Web.Script.Serialization.JavaScriptSerializer
            $js.MaxJsonLength = [int]::MaxValue; $js.RecursionLimit = 32
            $script:NeedJs = $js; $script:NeedFastJson = $true
        } catch { $script:NeedFastJson = $false; return $null }
    }
    $script:NeedJs
}
function ConvertFrom-NeedText([string]$text) {
    $js = Get-NeedSerializer
    if ($js) { return $js.DeserializeObject($text) }
    # PowerShell 7 gives hashtables, the shape of the serializer's dictionaries, so the writer keeps a file's entries and samples as they are there too (no rebuild of every one). A file with keys that
    # differ only in case cannot be a hashtable: it throws here and is read as objects, as before.
    if ($PSVersionTable.PSVersion.Major -ge 6) { try { return (ConvertFrom-Json -InputObject $text -AsHashtable) } catch { } }
    $text | ConvertFrom-Json
}
# a plain Dictionary[string,object] of an ordered table: what the serializer takes without wrapping (the model is built of these). A value that PowerShell wrapped
# in a PSObject (what comes out of a function or a variable) is stored as the object itself: the serializer throws "circular reference ... PSParameterizedProperty"
# on a wrapper, and every write then went through the slower ConvertTo-Json.
function ConvertTo-NeedDict($o) {
    $d = New-Object 'Collections.Generic.Dictionary[string,object]'
    foreach ($k in @($o.Keys)) { $v = $o[$k]; if ($null -ne $v) { $v = $v.PSObject.BaseObject }; $d[[string]$k] = $v }
    $d
}
function ConvertTo-NeedText($o) {
    $js = Get-NeedSerializer
    if ($js) { try { $t = $js.Serialize($o); $script:NeedLastWriter = 'fast'; return $t } catch { } }      # (a value it cannot take: the slower writer below)
    $script:NeedLastWriter = 'fallback'
    ConvertTo-Json -InputObject $o -Depth 8 -Compress
}
function Get-NeedValue($o, [string]$name, [switch]$Whole) {
    # a value, or $null. A list comes out as its items (an empty list as nothing, a list of one as that one item): wrap the call in @(). -Whole keeps the list as one object.
    $v = $null
    if ($o -is [Collections.Generic.Dictionary[string, object]]) { [void]$o.TryGetValue($name, [ref]$v) }
    elseif ($o -is [Collections.IDictionary]) { if ($o.Contains($name)) { $v = $o[$name] } }
    elseif ($null -ne $o) { $p = $o.PSObject.Properties[$name]; if ($p) { $v = $p.Value } }
    if ($Whole) { return , $v }
    $v
}
# What a parsed file is: @{ State = 'ok' | 'other' | 'bad'; Reason }. 'other' is a schema of this family that this code does not know (job-needs/2 from a newer controller
# sharing the folder): it is read-only here, never renamed and never written. 'bad' is not a store at all.
function Get-NeedDocState($doc) {
    if ($null -eq $doc -or ($doc -isnot [Collections.IDictionary] -and $doc -isnot [pscustomobject])) { return @{ State = 'bad'; Reason = 'not a JSON object' } }
    $schema = "$(Get-NeedValue $doc 'schema')"
    if ($schema -cmatch '^job-needs/\d+$' -and $schema -cne 'job-needs/1') { return @{ State = 'other'; Reason = "schema $schema" } }
    if ($schema -cne 'job-needs/1') { return @{ State = 'bad'; Reason = "schema '$schema'" } }
    $e = Get-NeedValue $doc 'entries' -Whole
    if ($null -eq $e -or $e -is [string] -or $e -is [Collections.IDictionary] -or $e -isnot [Collections.IEnumerable]) { return @{ State = 'bad'; Reason = 'entries is not a list' } }
    @{ State = 'ok'; Reason = '' }
}

# The text of a file for a reader, or $null when it stays busy or missing through 4 tries 20 ms apart. It is opened with every share (Read, Write and Delete), so a reader
# never makes the writer's rename fail with a sharing violation; what it can still meet is the instant of the rename itself.
function Read-NeedFile([string]$path) {
    for ($try = 0; $try -lt 4; $try++) {
        if ($try) { Start-Sleep -Milliseconds 20 }
        try {
            $fs = New-Object IO.FileStream $path, 'Open', 'Read', 'ReadWrite, Delete'
            try { return (New-Object IO.StreamReader $fs, (New-Object Text.UTF8Encoding $false), $true).ReadToEnd() } finally { $fs.Dispose() }
        } catch [IO.IOException], [UnauthorizedAccessException] { }
    }
    $null
}

# The store as read from disk: @{ schema; entries = [...] } (objects of ConvertFrom-Json), or $null when there is none or it cannot be used (busy right now, not JSON,
# a schema this code does not know). Reading never changes a file, whatever it finds, and never takes the lock: a file that is not a store is moved to needs.json.bad
# only by the next write, which holds the lock (Add-NeedSample). One warning per process. Cached by the file's write time and size, so a poll costs a stat. A file that
# is busy or missing while a writer renames the new one in (a store this process read before) answers with the last store it read, never $null; a store it never read
# is $null then (the class table applies this time).
function Read-NeedStore([string]$Dir) {
    $path = Get-NeedStorePath $Dir
    $hit = $script:NeedStoreCache[$path]
    $fi = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
    # a store this process read that is not there: a rename may be passing through, so look again before it counts as gone (a folder that never had one costs a stat)
    for ($try = 0; -not $fi -and $hit -and $try -lt 3; $try++) { Start-Sleep -Milliseconds 20; $fi = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue }
    if (-not $fi) { $script:NeedStoreCache.Remove($path); return $null }
    $stamp = "$($fi.LastWriteTimeUtc.Ticks)/$($fi.Length)"
    if ($hit -and $hit.Stamp -eq $stamp) { return $hit.Store }
    $text = Read-NeedFile $path
    if ($null -eq $text) { if ($hit) { return $hit.Store }; return $null }      # busy right now: the last store read, or no figures this time; nothing new is cached
    Invoke-NeedHook 'read' $path
    $store = $null; $st = $null
    try { $store = ConvertFrom-NeedText $text; $st = Get-NeedDocState $store } catch { $st = @{ State = 'bad'; Reason = $_.Exception.Message } }      # (the writer's parse: a file one accepts is a file the other accepts)
    if ($st.State -ne 'ok') {
        $store = $null
        if ($st.State -eq 'other') { Write-NeedWarning "$path has $($st.Reason), which this version does not read; it is left as it is, the class table applies" }
        else { Write-NeedWarning "$path could not be read ($($st.Reason)); the class table applies, and the next write moves it to needs.json.bad" }
    }
    $script:NeedStoreCache[$path] = @{ Stamp = $stamp; Store = $store }
    $store
}

# A number of a stored sample: $null when absent, NaN when it is no usable number (a string such as "abc", infinity, past 9e15).
function ConvertTo-NeedNumber($v) {
    if ($null -eq $v) { return $null }
    $d = 0.0
    if ($v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal]) { $d = [double]$v }
    elseif ($v -is [string]) { if (-not [double]::TryParse($v, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return [double]::NaN } }
    else { return [double]::NaN }
    if ([double]::IsNaN($d) -or [double]::IsInfinity($d) -or [Math]::Abs($d) -ge 9e15) { return [double]::NaN }
    $d
}

# A stored counter (n, usedN, seq): a whole number from 0 to 9e15, else $null.
function ConvertTo-NeedCounter($v) {
    $d = ConvertTo-NeedNumber $v
    if ($null -eq $d -or [double]::IsNaN($d) -or $d -lt 0) { return $null }
    [long][Math]::Floor($d)
}

# A stored sample as the writer keeps it: the same object when its numbers are numbers already and it holds only the known keys, else a rebuilt one (only the known keys; its `n` kept when it is
# a counter); $null for a sample that cannot be used (a field that is no number, no time, no measured peak, or an outcome no reader counts: not ok, failed or limit). One bad sample is dropped; it never stops a write.
function Repair-NeedSample($s) {
    if ($null -eq $s) { return $null }
    if ($s -is [Collections.IDictionary] -and $s['outcome'] -is [string] -and $script:NeedOutcomes -ccontains $s['outcome']) {
        # (every number is a number below 9e15, `n` too: a counter past that is renumbered below, so the write counter never overflows)
        $ok = $true
        foreach ($f in $script:NeedSampleNumbers) { $v = $s[$f]; if (-not (($v -is [long] -or $v -is [int] -or $v -is [double] -or $v -is [decimal]) -and $v -gt -9e15 -and $v -lt 9e15)) { $ok = $false; break } }
        if ($ok -and $s['t'] -gt 0 -and $s['peakMemMb'] -gt 0) {
            $nv = $s['n']
            if ($null -eq $nv -and $s.Count -eq 7) { return $s }
            if (($nv -is [long] -or $nv -is [int]) -and $nv -ge 0 -and $nv -lt 9e15 -and $s.Count -eq 8) { return $s }
        }
    }
    $n = @{}
    foreach ($f in $script:NeedSampleNumbers) {
        $d = ConvertTo-NeedNumber (Get-NeedValue $s $f)
        if ($null -ne $d -and [double]::IsNaN($d)) { return $null }
        if ($null -eq $d) { if ($f -in 't', 'sec', 'peakMemMb') { return $null }; $d = 0.0 }
        $n[$f] = $d
    }
    if ($n.t -le 0 -or $n.peakMemMb -le 0) { return $null }
    $oc = Get-NeedValue $s 'outcome'; if ($oc -isnot [string] -or $oc -notin $script:NeedOutcomes) { return $null }      # (no reader counts another outcome, and its text could be any length)
    $o = [ordered]@{ t = [long][Math]::Round($n.t); outcome = $oc; sec = [int][Math]::Min([Math]::Max([Math]::Round($n.sec), 0), 2147483647); peakMemMb = [long][Math]::Round($n.peakMemMb)
        avgCores = [Math]::Round([Math]::Max(0.0, $n.avgCores), 2); peakCores = [Math]::Round([Math]::Max(0.0, $n.peakCores), 2); cpuSec = [Math]::Round([Math]::Max(0.0, $n.cpuSec), 2) }
    $c = ConvertTo-NeedCounter (Get-NeedValue $s 'n'); if ($null -ne $c) { $o['n'] = $c }
    ConvertTo-NeedDict $o
}

# The usable samples of an entry as the writer keeps them (Repair-NeedSample), the newest $window by `n` (the write counter), in the order of n (a sample with no n counts as the oldest).
# No clock is looked at: a sample is never dropped for its date, only pushed out by newer writes.
function Select-NeedSamples($samples, [int]$window = [int]::MaxValue) {
    $keep = New-Object Collections.ArrayList; $sorted = $true; $prev = -1L
    foreach ($x in $samples) {
        $s = Repair-NeedSample $x
        if ($null -eq $s) { continue }
        $c = $s['n']; $nn = if ($null -eq $c) { 0L } else { [long]$c }
        if ($nn -lt $prev) { $sorted = $false }
        $prev = $nn; [void]$keep.Add($s)
    }
    if (-not $sorted) {
        $i = 0; $rows = New-Object Collections.ArrayList
        foreach ($s in $keep) { $c = $s['n']; [void]$rows.Add([pscustomobject]@{ N = $(if ($null -eq $c) { 0L } else { [long]$c }); I = $i++; S = $s }) }
        $keep = New-Object Collections.ArrayList (, @($rows | Sort-Object N, I | ForEach-Object { $_.S }))
    }
    if ($keep.Count -gt $window) { $keep.RemoveRange(0, $keep.Count - $window) }
    , $keep      # (the comma: the list itself, not its items, leaves the function)
}

# The entries of a parsed store as the writer's model: an ArrayList of entries (machine, kind, key, class, used, usedN, samples), the index of their identities (machine, kind, key;
# case-sensitive) and Seq, the store's write counter. Entries that are not usable (no key, another kind) and repeated identities are left out. An entry the file holds in its
# own form (the known keys only, a counter on the entry and on every sample) is the model itself, with no copy; any other is rebuilt as a fresh dictionary of the known keys.
# The counter of a file an older version wrote (no `seq`, no `n`, no `usedN`) is made here, once: its samples get `n` in their stored order and its entries `usedN` in the order of
# their `used`, above every counter the file holds already; `seq` is at least the largest counter present, so a counter that was cut by hand never goes back.
function ConvertTo-NeedEntries($doc) {
    $list = New-Object Collections.ArrayList
    $index = New-Object Collections.Hashtable ([StringComparer]::Ordinal)
    $seq = ConvertTo-NeedCounter (Get-NeedValue $doc 'seq'); if ($null -eq $seq) { $seq = 0L }
    $needN = New-Object Collections.ArrayList      # the samples with no counter yet, in stored order
    $needUsed = New-Object Collections.ArrayList   # the entries with no counter yet
    foreach ($e in @(Get-NeedValue $doc 'entries')) {
        if ($null -eq $e) { continue }
        $entry = $null
        if ($e -is [Collections.IDictionary]) {
            # what the parsers give (the fast serializer's dictionaries; PowerShell 7's -AsHashtable): the entry itself is the model when it holds only its known fields and they are of the right type (no copy of 1,000 entries).
            # A counter or time at or above 9e15 is not taken as it is: the entry is rebuilt, and a counter it loses is numbered again below.
            $key = $e['key']; $kind = $e['kind']; $machine = $e['machine']; $used = $e['used']; $ss = $e['samples']; $un = $e['usedN']
            if ($key -is [string] -and $key -and $machine -is [string] -and ($kind -ceq 'exact' -or $kind -ceq 'family') -and ($used -is [long] -or $used -is [int]) -and $used -gt -9e15 -and $used -lt 9e15 -and $e['class'] -is [string] -and ($ss -is [Collections.ArrayList] -or $ss -is [object[]]) -and
                ($e.Count -eq 6 -or ($e.Count -eq 7 -and ($un -is [long] -or $un -is [int]) -and $un -ge 0 -and $un -lt 9e15))) { $entry = $e }
        }
        if ($entry) { $id = $entry['machine'] + $script:NeedSep + $entry['kind'] + $script:NeedSep + $entry['key']; if ($index.ContainsKey($id)) { continue } }
        else {
            $key = "$(Get-NeedValue $e 'key')"; $kind = "$(Get-NeedValue $e 'kind')"; $machine = "$(Get-NeedValue $e 'machine')"
            if (-not $key -or ($kind -cne 'exact' -and $kind -cne 'family')) { continue }
            $id = $machine + $script:NeedSep + $kind + $script:NeedSep + $key
            if ($index.ContainsKey($id)) { continue }
            $used = ConvertTo-NeedNumber (Get-NeedValue $e 'used')
            $ss = New-Object Collections.ArrayList
            foreach ($x in @(Get-NeedValue $e 'samples')) { if ($null -ne $x) { [void]$ss.Add($x) } }
            $entry = ConvertTo-NeedDict ([ordered]@{ machine = $machine; kind = $kind; key = $key; class = "$(Get-NeedValue $e 'class')"; used = $(if ($null -eq $used -or [double]::IsNaN($used)) { 0L } else { [long]$used }); samples = $ss })
            $un = ConvertTo-NeedCounter (Get-NeedValue $e 'usedN'); if ($null -ne $un) { $entry['usedN'] = $un }
        }
        [void]$list.Add($entry.PSObject.BaseObject); $index[$id] = $entry
        $un = $entry['usedN']; if ($null -eq $un) { [void]$needUsed.Add($entry) } elseif ([long]$un -gt $seq) { $seq = [long]$un }
        # the samples: one that is exactly the writer's shape (Repair-NeedSample: the known keys only, each a number below 9e15, a known outcome, a counter) stays as it is; any other is rebuilt when it is usable,
        # and gets its counter below. An unusable one (no number, no known outcome ...) is kept as it is until its entry is written (readers skip it), unless it is oversized (a text over 64
        # characters, a nested value): it is dropped here, so junk cannot hold a store over its size and cut good entries
        $ss = $entry['samples']; $unusable = $false
        for ($i = 0; $i -lt $ss.Count; $i++) {
            $x = $ss[$i]
            if ($x -is [Collections.IDictionary] -and $x.Count -eq 8) {
                # the writer's own shape, checked inline (a call per sample costs 100 ms on a 256 KB store): all eight known keys (so no unknown one stands in the place of one), each a number below 9e15, a known outcome
                $nv = $x['n']; $oc = $x['outcome']; $t = $x['t']; $pk = $x['peakMemMb']; $sc = $x['sec']; $a1 = $x['avgCores']; $a2 = $x['peakCores']; $a3 = $x['cpuSec']
                if (($nv -is [long] -or $nv -is [int]) -and $nv -ge 0 -and $nv -lt 9e15 -and ($oc -ceq 'ok' -or $oc -ceq 'failed' -or $oc -ceq 'limit') -and
                    ($t -is [long] -or $t -is [int]) -and $t -gt 0 -and $t -lt 9e15 -and ($pk -is [long] -or $pk -is [int]) -and $pk -gt 0 -and $pk -lt 9e15 -and ($sc -is [long] -or $sc -is [int]) -and $sc -gt -9e15 -and $sc -lt 9e15 -and
                    ($a1 -is [double] -or $a1 -is [long] -or $a1 -is [int] -or $a1 -is [decimal]) -and $a1 -gt -9e15 -and $a1 -lt 9e15 -and ($a2 -is [double] -or $a2 -is [long] -or $a2 -is [int] -or $a2 -is [decimal]) -and $a2 -gt -9e15 -and $a2 -lt 9e15 -and
                    ($a3 -is [double] -or $a3 -is [long] -or $a3 -is [int] -or $a3 -is [decimal]) -and $a3 -gt -9e15 -and $a3 -lt 9e15) { if ([long]$nv -gt $seq) { $seq = [long]$nv }; continue }
            }
            $r = if ($null -eq $x) { $null } else { Repair-NeedSample $x }
            if ($null -eq $r) {
                if ($x -is [Collections.IDictionary]) { foreach ($v in $x.Values) { if (($v -is [string] -and $v.Length -gt 64) -or ($null -ne $v -and $v -isnot [string] -and -not $v.GetType().IsPrimitive -and $v -isnot [decimal])) { $ss[$i] = $null; $unusable = $true; break } } }
                elseif ($null -ne $x -and $x -isnot [string] -and -not $x.GetType().IsPrimitive) { $props = @($x.PSObject.Properties); foreach ($p in $props) { $v = $p.Value; if (($v -is [string] -and $v.Length -gt 64) -or ($null -ne $v -and $v -isnot [string] -and -not $v.GetType().IsPrimitive -and $v -isnot [decimal])) { $ss[$i] = $null; $unusable = $true; break } } }
                continue
            }
            if (-not [object]::ReferenceEquals($r, $x)) { $ss[$i] = $r }
            $nv = $r['n']; if ($null -eq $nv) { [void]$needN.Add($r) } elseif ([long]$nv -gt $seq) { $seq = [long]$nv }
        }
        if ($unusable) { $kept = New-Object Collections.ArrayList; foreach ($x in $ss) { if ($null -ne $x) { [void]$kept.Add($x) } }; $entry['samples'] = $kept }
    }
    foreach ($s in $needN) { $seq++; $s['n'] = $seq }
    if ($needUsed.Count) {
        $i = 0; $rows = foreach ($en in $needUsed) { [pscustomobject]@{ U = [long]$en['used']; I = $i++; E = $en } }
        foreach ($r in @($rows | Sort-Object U, I)) { $seq++; $r.E['usedN'] = $seq }
    }
    @{ List = $list; Index = $index; Seq = $seq }
}
# Numbers every sample and entry of the model again from 1, keeping their order (the samples by `n`, then by their place; the entries by `usedN`), and returns the new `seq`. The writer calls it when the
# counter is near 9e15: a file whose counter was edited that high would otherwise get samples that no reader accepts as a counter (they would be read by their clock).
function Reset-NeedCounters($entries) {
    $rows = New-Object Collections.ArrayList; $i = 0
    foreach ($e in $entries) {
        foreach ($s in $e['samples']) {
            if ($s -isnot [Collections.IDictionary]) { continue }
            # only a sample a reader can use is numbered; an unusable one that ConvertTo-NeedEntries kept (readers skip it, its entry's next write drops it) loses a `n` that is no counter ("zz", 1e19):
            # a cast of it would throw here, and with the counter this high every later write would throw the same, for good
            if ($null -eq (Repair-NeedSample $s)) { if ($null -ne $s['n'] -and $null -eq (ConvertTo-NeedCounter $s['n'])) { [void]$s.Remove('n') }; continue }
            $c = ConvertTo-NeedCounter $s['n']
            if ($null -ne $c) { [void]$rows.Add([pscustomobject]@{ N = $c; I = $i++; S = $s }) }
        }
    }
    $seq = 0L
    foreach ($r in @($rows | Sort-Object N, I)) { $seq++; $r.S['n'] = $seq }
    $i = 0; $rows = foreach ($e in $entries) { [pscustomobject]@{ U = [long]$(if ($null -eq (ConvertTo-NeedCounter $e['usedN'])) { 0 } else { ConvertTo-NeedCounter $e['usedN'] }); I = $i++; E = $e } }
    foreach ($r in @($rows | Sort-Object U, I)) { $seq++; $r.E['usedN'] = $seq }
    $seq
}
# A lock on <dir>\needs.lock: an exclusive open, tried every 50 ms for $Seconds. Returns the stream to Dispose, or $null.
function Enter-NeedLock([string]$Dir, [double]$Seconds = 2) {
    if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Force $Dir | Out-Null }
    $clock = [Diagnostics.Stopwatch]::StartNew(); $waited = $false      # (a stopwatch, not the wall clock: a clock that steps must not cut the wait short or stretch it)
    while ($true) {
        try { return (New-Object IO.FileStream (Join-Path $Dir 'needs.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
        catch [IO.DirectoryNotFoundException], [UnauthorizedAccessException] { Write-NeedWarning "cannot open $(Join-Path $Dir 'needs.lock') ($($_.Exception.Message)): the sample is dropped, learning stops until it can"; return $null }      # no folder, no access: lasting, not a lock held by somebody
        catch [IO.IOException] { if (-not $waited) { $waited = $true; Invoke-NeedHook 'lock-wait' $Dir } }
        if ($clock.Elapsed.TotalSeconds -ge $Seconds) { Write-NeedWarning "$(Join-Path $Dir 'needs.lock') busy for $Seconds s (a process that hangs holds it?): the sample is dropped, learning stops until it is free"; return $null }
        Start-Sleep -Milliseconds 50
    }
}

# Cuts the entries (an ArrayList) in place to at most $maxEntries and to about $budget bytes of JSON, keeping the most recently used. The size of an entry is estimated from
# its text and its number of samples (no serializing). The order is the entries of this write first (a writer must not lose its own new key to a full store), then by `usedN`,
# the write counter of an entry's last write: no clock decides it, so a writer whose clock is wrong can neither pin entries nor get its own evicted. The 16 KB limit of an entry is
# for its text (the key, machine and class: an entry whose text alone is that long is never kept); an entry whose samples make it longer keeps its newest samples (by `n`)
# that fit instead of being dropped. Removed entries leave $touched too.
# $first (default $touched): the entries that rank first, the ones this write's live samples went to; $last: entries that rank below every other one (the ones a seed made: they never push out an
# entry learned live), each group by `usedN`.
function Limit-NeedEntries($entries, $touched, [int]$maxEntries, [long]$budget, $first = $null, $last = $null) {
    if ($null -eq $first) { $first = $touched }
    $byUse = @($entries | Sort-Object -Property @{ Expression = { if ($first.Contains($_)) { 2 } elseif ($last -and $last.Contains($_)) { 0 } else { 1 } }; Descending = $true }, @{ Expression = { [long]$_['usedN'] }; Descending = $true })
    $total = 80L; $keep = New-Object 'Collections.Generic.HashSet[object]'
    foreach ($e in $byUse) {
        $base = $script:NeedEntryBase + "$($e['key'])".Length + "$($e['machine'])".Length + "$($e['class'])".Length
        $room = [int][Math]::Floor(($script:NeedEntryBytes - $base) / [double]$script:NeedSampleBytes)
        if ($room -lt 1) { continue }      # (the text alone fills the entry: nothing of it can be stored)
        if ($e['samples'].Count -gt $room) { $e['samples'] = (Select-NeedSamples $e['samples'] $room).PSObject.BaseObject }
        $b = $base + $script:NeedSampleBytes * $e['samples'].Count
        if ($keep.Count -ge $maxEntries -or $total + $b -gt $budget) { continue }
        $total += $b; [void]$keep.Add($e)
    }
    foreach ($e in $byUse) { if (-not $keep.Contains($e)) { $entries.Remove($e); [void]$touched.Remove($e) } }
}
# The first run of each step of a write costs tens of milliseconds in a fresh process (loading System.Web.Extensions, compiling the functions, the serializer's first look
# at a type). A job's end is a fresh process, and several end together, so every step runs once here on a tiny store, before the lock: the writer that holds the lock
# then only pays for the work itself. Once per process; it never throws and leaves nothing behind.
function Initialize-NeedWriter($sample) {
    if ($script:NeedWarm) { return }
    $script:NeedWarm = $true
    try {
        [void](Get-NeedSerializer)
        $doc = ConvertFrom-NeedText '{"schema":"job-needs/1","seq":1,"entries":[{"machine":"m","kind":"exact","key":"k","class":"c","used":1,"usedN":1,"samples":[{"t":1,"outcome":"ok","sec":2,"peakMemMb":1,"avgCores":0.5,"peakCores":1,"cpuSec":1.5,"n":1}]}]}'
        [void](Get-NeedDocState $doc)
        $m = ConvertTo-NeedEntries $doc
        $t = New-Object 'Collections.Generic.HashSet[object]'
        foreach ($e in @($m.List)) { [void]$t.Add($e); $e['samples'] = (Select-NeedSamples $e['samples'] 10).PSObject.BaseObject; [void]$e['samples'].Add($sample.PSObject.BaseObject) }
        Limit-NeedEntries $m.List $t 1000 ([long]::MaxValue)
        [void](ConvertTo-NeedText (ConvertTo-NeedDict ([ordered]@{ schema = 'job-needs/1'; seq = $m.Seq; entries = $m.List })))
    } catch { }
}

# Adds the sample of one attempt to the entry of its exact key and to the entry of its family key (docs/needs.md). $Sample: Machine (name), Os,
# Class, Command, Worktree (the path), Config (Get-NeedKeyConfig; also Window, MaxAgeDays, MaxEntries, MaxBytes), Outcome (ok, failed, limit, infra, stopped), Sec (the
# command's seconds), PeakMb, AvgCores, PeakCores, CpuSec; optional Key (@{ Exact; Family }, else computed), Now (epoch ms: the sample's time), Clock (the writer's clock for the age rules, default Now; the seed sets the real one), LockSeconds, MemGb (the machine's memory: a peak
# above 2 x MemGb is dropped with one warning, it is a measuring error; SkipIfNotNewer: a seeded attempt, dropped when the entry already holds a run that ended at or after it, checked under the lock). Returns $true when it was stored.
# It stores only a usable sample: a measured peak, 2 s or more, and an outcome that counts: `ok` always, `failed` and `limit` only when the peak is above every one
# the entry holds (a test that fails in 6 s must not drag down the figures of the 2-minute run), `infra` and `stopped` never. It never throws: no lock in 2 s, a
# store that cannot be written cost this sample and nothing else. A file that exists but cannot be read (busy) or is of a schema this code does not know is never
# written: the sample is dropped. Only a file that is not a store at all (not JSON) is moved to needs.json.bad, and the store starts afresh.
# The cost: one read and one write of a file of at most MaxBytes (256 KB), the entries of this sample touched. No entry and no sample is deleted for its age or its date: the write counter
# (`seq`, incremented under the lock for every stored sample; the sample's `n`; the entry's `usedN`) decides what the window and the cut keep, so a clock that is wrong either way cannot push
# real samples out or pin entries. The one rule of age left is the seed's: an attempt older than MaxAgeDays by the writer's own clock (Clock) is no sample, because no reader would count it.
function Add-NeedSample([string]$Dir, [hashtable]$Sample) { (Add-NeedSamples $Dir @($Sample)) -gt 0 }
# Many samples in one locked read-modify-write (Import-NeedSeed: one lock and one write for the whole journal, not one per attempt). Each is as Add-NeedSample's $Sample; the limits
# (Config, LockSeconds) are the first usable one's. Returns how many were stored. The rules of Add-NeedSample hold for each.
function Add-NeedSamples([string]$Dir, [hashtable[]]$Samples) {
    $tmp = ''
    $script:NeedLastSkips = @{}
    $skip = { param($why) $script:NeedLastSkips[$why] = 1 + [int]$script:NeedLastSkips[$why] }
    try {
        $items = New-Object Collections.ArrayList; $lim = $null; $lockSec = 0.0; $absurd = 0; $absurdTop = 0L; $absurdCap = 0.0
        foreach ($s in $Samples) {
            $cfg = if ($s.Config -is [hashtable]) { $s.Config } else { @{} }
            $outcome = "$($s.Outcome)"; $peak = [long]$s.PeakMb; $sec = [double]$s.Sec
            if ($peak -le 0 -or $sec -lt 2 -or $outcome -notin 'ok', 'failed', 'limit') { & $skip 'no measured peak, under 2 s, or an outcome that does not count'; continue }
            # a peak above twice the machine's memory is a measuring error (a junk 64 GB would make the command wait for an empty machine for 10 runs, or 30 days when later runs only fail)
            $cap = ConvertTo-NeedNumber $s.MemGb
            if ($null -ne $cap -and -not [double]::IsNaN($cap) -and $cap -gt 0 -and $peak -gt 2.0 * $cap * 1024) { $absurd++; if ($peak -gt $absurdTop) { $absurdTop = $peak; $absurdCap = $cap }; & $skip 'a peak above 2 x the machine''s memory'; continue }
            $kc = @{} + $cfg; if ($s.Os) { $kc.Os = "$($s.Os)" }; if ($s.Worktree) { $kc.Worktree = "$($s.Worktree)" }
            $key = if ($s.Key) { $s.Key } else { Get-NeedKey $s.Command "$($s.Class)" $null $kc }
            if (-not "$($key.Exact)") { & $skip 'no key (no command)'; continue }
            if (-not $lim) {
                $lim = @{}; foreach ($k in $script:NeedDefaults.Keys) { $lim[$k] = if ($cfg.ContainsKey($k) -and [int]$cfg[$k] -gt 0) { [int]$cfg[$k] } else { $script:NeedDefaults[$k] } }
                $lim.Window = [Math]::Min($lim.Window, $script:NeedWindowMax)      # (an entry of more samples than that cannot keep 16 KB: NeedKey.Window is capped at it)
                $lockSec = if ($s.LockSeconds) { [double]$s.LockSeconds } else { $lim.LockSeconds }
            }
            # (the text of an entry is limited to 16 KB: a command line that long cannot be learned, and the cut below would drop its entry unseen)
            if ("$($key.Exact)".Length + "$($s.Machine)".Length + "$($s.Class)".Length + $script:NeedEntryBase -ge $script:NeedEntryBytes - $script:NeedSampleBytes) { & $skip 'a command line over 16 KB'; Write-NeedWarning "a command line over 16 KB is not learned (the key of an entry is limited to that)"; continue }
            $now = if ($s.Now) { [long]$s.Now } else { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
            $clock = if ($s.Clock) { [long]$s.Clock } else { $now }      # (the writer's clock, apart from the sample's time: a seeded attempt is old, the clock is not)
            if ($now -lt $clock - [long]$lim.MaxAgeDays * 86400000) { & $skip "older than MaxAgeDays ($($lim.MaxAgeDays) days) by this clock: no reader would count it"; continue }      # (a sample no reader would count is not added; nothing already stored is touched)
            $sample = ConvertTo-NeedDict ([ordered]@{ t = $now; outcome = $outcome; sec = [int][Math]::Round($sec); peakMemMb = $peak
                avgCores = [Math]::Round([Math]::Max(0.0, [double]$s.AvgCores), 2); peakCores = [Math]::Round([Math]::Max(0.0, [double]$s.PeakCores), 2); cpuSec = [Math]::Round([Math]::Max(0.0, [double]$s.CpuSec), 2) })
            [void]$items.Add(@{ Machine = "$($s.Machine)"; Class = "$($s.Class)"; Key = $key; Now = $now; Clock = $clock; Outcome = $outcome; Peak = $peak; Sample = $sample; Seed = [bool]$s.SkipIfNotNewer })
        }
        if ($absurd) { Write-Warning "needs: dropped $absurd sample(s) with a peak above 2 x the machine's memory (the largest: $absurdTop MB on a machine with $absurdCap GB)" }
        if (-not $items.Count) { return 0 }
        $now = [long]($items | ForEach-Object { $_.Clock } | Measure-Object -Maximum).Maximum      # (the clock of the age rules below: the writer's, else the newest sample's)
        Initialize-NeedWriter $items[0].Sample      # (what a fresh process pays once, before the lock: the assembly and the first run of each step)
        $lock = Enter-NeedLock $Dir $lockSec
        if (-not $lock) { return 0 }
        try {
            Invoke-NeedHook 'locked' $Dir
            $path = Get-NeedStorePath $Dir
            $tmp = "$path.$PID.tmp"
            # temp files of writers that died (only the holder of the lock writes one)
            foreach ($old in [IO.Directory]::GetFiles($Dir, 'needs.json.*.tmp')) { try { [IO.File]::Delete($old) } catch { } }
            $fileBytes = 0; $model = @{ List = (New-Object Collections.ArrayList); Index = (New-Object Collections.Hashtable ([StringComparer]::Ordinal)); Seq = 0L }
            if ([IO.File]::Exists($path)) {
                try { $text = [IO.File]::ReadAllText($path) }
                catch { Write-NeedWarning "$path is held by another program ($($_.Exception.Message)): the sample is dropped, the file stays as it is"; return 0 }      # busy or unreadable: the file stays exactly as it is
                $fileBytes = $text.Length
                $doc = $null; $st = $null
                try { $doc = ConvertFrom-NeedText $text; $st = Get-NeedDocState $doc } catch { $st = @{ State = 'bad'; Reason = $_.Exception.Message } }
                if ($st.State -eq 'other') { Write-NeedWarning "$path has $($st.Reason), which this version does not read; it is left as it is"; return 0 }
                if ($st.State -eq 'bad') {
                    # not a store at all, and we hold the lock, so nobody replaces it meanwhile: keep it as .bad and start afresh
                    try { Move-Item -LiteralPath $path -Destination "$path.bad" -Force -ErrorAction Stop }
                    catch { Write-NeedWarning "$path could not be read ($($st.Reason)) and cannot be moved to needs.json.bad ($($_.Exception.Message)): the sample is dropped, learning stops until it can"; return 0 }
                    Write-NeedWarning "$path could not be read ($($st.Reason)); moved to needs.json.bad, the class table applies"
                } else {
                    $model = ConvertTo-NeedEntries $doc      # (a `swept` / `sweptAt` of a store an older version wrote is not read: the next write leaves it out)
                }
            }
            $entries = $model.List; $index = $model.Index; $seq = [long]$model.Seq
            if ($seq + $items.Count -ge $script:NeedCounterMax) { $seq = [long](Reset-NeedCounters $entries) }      # (a counter hand-edited that high: number the store again, so the new samples stay readable by `n`)
            $touched = New-Object 'Collections.Generic.HashSet[object]'
            $seedNew = New-Object 'Collections.Generic.HashSet[object]'; $liveTouched = New-Object 'Collections.Generic.HashSet[object]'
            # a seeded sample (SkipIfNotNewer) is checked against the store HERE, under the lock, so a live sample written since the seed read the store is seen: the newest `t` of the exact entry as the
            # store holds it before this batch, not counting one dated more than a day after the later of the newest seeded attempt and the seeding clock (a store sample from a clock that stepped forward).
            # The attempt is a reference too, so a seeding clock that is behind (2 days) does not make a live run of the same day look like one from the future
            $seedNewest = @{}; $seedCeil = 0L; foreach ($it in $items) { if ($it.Seed) { foreach ($r in [long]$it.Now, [long]$it.Clock) { if ($r -gt $seedCeil) { $seedCeil = $r } } } }
            $seedCeil += $script:NeedFutureMs
            $stored = 0
            $newest = $now + $script:NeedFutureMs      # (the writer's day ahead: a failed attempt is compared with the peaks a reader of this clock can see, not with ones from a clock that stepped forward)
            # No clock decides what the store keeps. Every stored sample takes the next number of the store's counter (`seq`, under the lock) as its `n`, and the entry it goes to takes it as `usedN`;
            # the window keeps the samples with the highest n and the cut keeps the entries with the highest usedN. A clock that is wrong (ahead or behind, steady or alternating) changes the `t`
            # of its samples and nothing else; readers skip the ones that are older than MaxAgeDays or from the future by their own clock.
            foreach ($it in $items) {
                $key = $it.Key; $outcome = $it.Outcome; $peak = $it.Peak; $itAdded = $false; $n = $seq + 1
                if ($it.Seed) {
                    $exId = $it.Machine + $script:NeedSep + 'exact' + $script:NeedSep + "$($key.Exact)"
                    if (-not $seedNewest.ContainsKey($exId)) {
                        $nw = 0.0; $ex = $index[$exId]
                        if ($ex) { foreach ($x in @($ex['samples'])) { $tt = ConvertTo-NeedNumber (Get-NeedValue $x 't'); if ($null -ne $tt -and -not [double]::IsNaN($tt) -and $tt -gt $nw -and $tt -le $seedCeil) { $nw = $tt } } }
                        $seedNewest[$exId] = $nw
                    }
                    if ($seedNewest[$exId] -ge [double]$it.Now) { & $skip 'the store has newer runs of this command'; continue }
                }
                $targets = @(, @('exact', "$($key.Exact)")); if ("$($key.Family)") { $targets += , @('family', "$($key.Family)") }
                foreach ($tg in $targets) {
                    $id = $it.Machine + $script:NeedSep + $tg[0] + $script:NeedSep + $tg[1]
                    $entry = $index[$id]
                    $isNew = -not $entry
                    if ($isNew) { $entry = ConvertTo-NeedDict ([ordered]@{ machine = $it.Machine; kind = $tg[0]; key = $tg[1]; class = ''; used = $it.Now; usedN = $n; samples = (New-Object Collections.ArrayList) }); [void]$entries.Add($entry.PSObject.BaseObject); $index[$id] = $entry }
                    [void]$touched.Add($entry)
                    # a live sample puts its entry first in the cut; a seeded one does not (an old attempt must not push out what was learned live): a seed leaves the use of an entry that is there as it is,
                    # and an entry it makes ranks last
                    if (-not $it.Seed) { [void]$liveTouched.Add($entry) } elseif ($isNew) { [void]$seedNew.Add($entry) }
                    $entry['samples'] = (Select-NeedSamples $entry['samples']).PSObject.BaseObject      # (the samples we are about to compare with must be usable ones)
                    $top = 0; foreach ($x in $entry['samples']) { if ($x['t'] -le $newest -and $x['peakMemMb'] -gt $top) { $top = $x['peakMemMb'] } }      # (the heaviest peak a reader can see: not one from the future)
                    if ($outcome -ne 'ok' -and $entry['samples'].Count -gt 0 -and $peak -le $top) { continue }
                    if ($isNew -or -not $it.Seed) { $entry['class'] = $it.Class; $entry['used'] = $it.Now; $entry['usedN'] = $n }
                    $it.Sample['n'] = $n
                    [void]$entry['samples'].Add($it.Sample.PSObject.BaseObject); $itAdded = $true
                }
                if ($itAdded) { $stored++; $seq = $n }
            }
            if (-not $stored) { return 0 }       # (nothing changed, nothing is written)
            # the window: the entries of these samples keep the newest `Window` by n
            foreach ($e in $touched) { $e['samples'] = (Select-NeedSamples $e['samples'] $lim.Window).PSObject.BaseObject }
            # at most MaxEntries, and a store that was over the size already is cut before anything else is looked at: the least recently used (the lowest usedN) go first
            if ($entries.Count -gt $lim.MaxEntries) { Limit-NeedEntries $entries $touched $lim.MaxEntries ([long]::MaxValue) $liveTouched $seedNew }
            $utf8 = New-Object Text.UTF8Encoding $false
            if ($fileBytes -gt $lim.MaxBytes * 0.9) { Limit-NeedEntries $entries $touched $lim.MaxEntries ([long]($lim.MaxBytes * 0.8)) $liveTouched $seedNew }
            $text = ConvertTo-NeedText (ConvertTo-NeedDict ([ordered]@{ schema = 'job-needs/1'; seq = $seq; entries = $entries }))
            # over the size after all (the estimate is rough): cut to 80%, then 60% ... of the limit until it fits, so the next writes do not cut again
            for ($frac = 0.8; $utf8.GetByteCount($text) -gt $lim.MaxBytes -and $entries.Count -gt 1 -and $frac -gt 0.1; $frac -= 0.2) {
                Limit-NeedEntries $entries $touched $lim.MaxEntries ([long]($lim.MaxBytes * $frac)) $liveTouched $seedNew
                $text = ConvertTo-NeedText (ConvertTo-NeedDict ([ordered]@{ schema = 'job-needs/1'; seq = $seq; entries = $entries }))
            }
            if (-not $entries.Count) { return 0 }
            [IO.File]::WriteAllText($tmp, $text, $utf8)
            if ([IO.File]::Exists($path)) {
                # a reader that holds the file without sharing Delete (an older controller, a scan) makes the rename fail for a moment: try 3 times, 20 ms apart, under the lock
                for ($try = 1; ; $try++) {
                    Invoke-NeedHook 'replace' $try
                    try { [IO.File]::Replace($tmp, $path, [NullString]::Value); break }
                    catch [IO.IOException], [UnauthorizedAccessException] { if ($try -ge 3) { throw }; Start-Sleep -Milliseconds 20 }
                }
            } else { [IO.File]::Move($tmp, $path) }
            $hit = $script:NeedStoreCache[$path]; if ($hit) { $hit.Stamp = '' }      # (read again next time; the last store stays for a reader that finds the file busy)
            return $(if ($touched.Count -gt 0) { $stored } else { 0 })
        } finally { $lock.Dispose(); if ($tmp) { try { [IO.File]::Delete($tmp) } catch { } } }
    } catch {
        $script:NeedLastError = "$($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
        try { Write-NeedWarning "a sample could not be stored ($($_.Exception.Message)): learning is off until it can" } catch { }      # (never throws, but never silent: a full disk or a lock that cannot be made stops the learning)
        return 0
    }
}

# ---- the estimate: what a command will reserve, from what it used before (docs/scheduler.md, "Learned reservations") ----
# The key pair a new ticket stores (`NeedKey`), so every dispatcher that reads the ticket looks the same history up: the keys as a worker of another OS than windows writes them
# (Exact, Family) and as a Windows worker does (Windows: script paths in lower case). $Config: Get-NeedKeyConfig's, plus Worktree (the path) and WorktreeName.
function Get-TicketNeedKeys($Command, [string]$Class, $Config) {
    $cfg = if ($Config -is [hashtable]) { @{} + $Config } else { @{} }
    $cfg.Os = ''; $plain = Get-NeedKey $Command $Class $null $cfg
    $cfg.Os = 'windows'; $win = Get-NeedKey $Command $Class $null $cfg
    @{ Exact = "$($plain.Exact)"; Family = "$($plain.Family)"; Windows = @{ Exact = "$($win.Exact)"; Family = "$($win.Family)" } }
}
# The key of ticket $t on machine $m: its stored NeedKey (the Windows variant for a Windows worker), else (a ticket from older code) worked out from its Command.
function Get-TicketNeedKey($t, $m, $Ranking) {
    $win = ("$(Get-MachineProp $m 'Os')" -eq 'windows')
    $nk = Get-Field $t 'NeedKey'
    if ($nk -and "$(Get-Field $nk 'Exact')") {
        $w = Get-Field $nk 'Windows'
        if ($win -and $w -and "$(Get-Field $w 'Exact')") { return @{ Exact = "$(Get-Field $w 'Exact')"; Family = "$(Get-Field $w 'Family')" } }
        return @{ Exact = "$(Get-Field $nk 'Exact')"; Family = "$(Get-Field $nk 'Family')" }
    }
    $cfg = Get-NeedKeyConfig $Ranking; $cfg.Os = $(if ($win) { 'windows' } else { '' })
    $k = Get-NeedKey @("$(Get-Field $t 'Command')" -split '\s+' | Where-Object { $_ }) "$(Get-Field $t 'Class')" $null $cfg
    @{ Exact = "$($k.Exact)"; Family = "$($k.Family)" }
}
# the usable samples of a store entry, oldest first, as plain numbers (t, peakMemMb, sec, avgCores, peakCores, cpuSec): a measured peak and 2 s or more, an outcome that counts,
# none older than MaxAgeDays before $Now (epoch ms) and none dated more than a day after it (a clock that stepped forward), the newest Window of them. "Newest" is by the write counter `n`
# when every sample holds one (the order the writes happened in, whatever clock each writer had), else (a file an older version wrote) by `t`. A sample with a field that is
# no number (a hand-edited file, "abc") is skipped alone; the rest of the entry counts. The clock is used here and only here: to skip what no estimate should count.
function Get-NeedSamples($entry, $Learn, [long]$Now) {
    if (-not $entry) { return @() }
    $oldest = $Now - [long]([double]$Learn.MaxAgeDays * 86400000); $newest = $Now + $script:NeedFutureMs
    $keep = New-Object Collections.ArrayList; $allN = $true
    foreach ($x in @($entry.samples)) {
        if ($null -eq $x) { continue }
        $t = ConvertTo-NeedNumber (Get-NeedValue $x 't'); $peak = ConvertTo-NeedNumber (Get-NeedValue $x 'peakMemMb'); $sec = ConvertTo-NeedNumber (Get-NeedValue $x 'sec')
        $avg = ConvertTo-NeedNumber (Get-NeedValue $x 'avgCores'); $pk = ConvertTo-NeedNumber (Get-NeedValue $x 'peakCores'); $cpu = ConvertTo-NeedNumber (Get-NeedValue $x 'cpuSec')
        if ($null -eq $t -or $null -eq $peak -or $null -eq $sec) { continue }
        $junk = $false; foreach ($d in $t, $peak, $sec, $avg, $pk, $cpu) { if ($null -ne $d -and [double]::IsNaN($d)) { $junk = $true } }
        if ($junk -or $peak -le 0 -or $sec -lt 2 -or "$(Get-NeedValue $x 'outcome')" -notin 'ok', 'failed', 'limit' -or $t -lt $oldest -or $t -gt $newest) { continue }
        $nn = ConvertTo-NeedCounter (Get-NeedValue $x 'n'); if ($null -eq $nn) { $allN = $false; $nn = 0L }
        [void]$keep.Add([pscustomobject]@{ t = [long]$t; n = $nn; outcome = "$(Get-NeedValue $x 'outcome')"; peakMemMb = [double]$peak; sec = [double]$sec
            avgCores = $(if ($null -ne $avg) { [Math]::Max(0.0, $avg) } else { 0.0 }); peakCores = $(if ($null -ne $pk) { [Math]::Max(0.0, $pk) } else { 0.0 }); cpuSec = $(if ($null -ne $cpu) { [Math]::Max(0.0, $cpu) } else { 0.0 }) })
    }
    if ($allN) { @($keep | Sort-Object { $_.n } | Select-Object -Last ([int]$Learn.Window)) }
    else { @($keep | Sort-Object { $_.t } | Select-Object -Last ([int]$Learn.Window)) }
}
# The entries of a store by identity (machine, kind, key; case-sensitive), built once per store object: the store changes only when its file does (Read-NeedStore), so a poll of many
# tickets and machines looks each entry up in one hash lookup instead of scanning every entry (a 1,000-entry store costs ~20 ms a scan). The first entry of an identity wins.
$script:NeedIndexStore = $null; $script:NeedIndex = $null; $script:NeedIndexBuilds = 0      # (Builds: how many indexes this process has made; the tests count them)
function Get-NeedStoreIndex($Store) {
    if (-not [object]::ReferenceEquals($Store, $script:NeedIndexStore) -or $null -eq $script:NeedIndex) {
        $script:NeedIndexBuilds++
        $idx = New-Object Collections.Hashtable ([StringComparer]::Ordinal)
        foreach ($e in @($Store.entries)) {
            if ($null -eq $e) { continue }
            $id = "$($e.machine)" + $script:NeedSep + "$($e.kind)" + $script:NeedSep + "$($e.key)"
            if (-not $idx.ContainsKey($id)) { $idx[$id] = $e }
        }
        $script:NeedIndex = $idx; $script:NeedIndexStore = $Store
    }
    $script:NeedIndex
}
# nearest rank: the ceil(p x n)-th of the sorted values (the 9th of 10 for p90)
function Get-NeedPercentile([double[]]$values, [double]$p) {
    $v = @($values | Sort-Object)
    if (-not $v.Count) { return 0.0 }
    $rank = [Math]::Max(1, [int][Math]::Ceiling($p * $v.Count - 1e-9))
    [double]$v[[Math]::Min($rank, $v.Count) - 1]
}
# The estimate of one command on one machine, from the store (the file as Read-NeedStore returns it). $Key: @{ Exact; Family }. It is per machine (a Windows commit and a macOS
# resident size are different measures). The exact key counts with 1 usable sample, the family key with 2; none of them: $null, the class table applies.
#   memory: est = the heaviest peak of the usable samples (at most Window, none older than MaxAgeDays): a cached and a cold run share a key, and a lower figure (the p90 of ten)
#           would reserve for the cached one and let the cold one run out of memory; it lowers only as the heavy run leaves the window.
#           MemGb = round_up_0.1(est x (1 + MemMarginPct, doubled below 3 samples) + MemPlusGb), at least MemMinGb.
#   cores: ceil(p75 of avgCores x (1 + CoresMarginPct)), at least 1, over the samples that measured cores; 0 = none did (the grant stands).
# The cap (a need above an empty machine becomes Whole) and the grant are Get-JobNeed's. Returns @{ From = 'history'; Match; Runs; OkRuns; MemGb; Cores; PeakMb } or $null.
# OkRuns = the usable samples whose outcome is `ok`: with none (only a failed or limit run is stored), Get-JobNeed never reserves below the class table (a test that fails in 3 s
# says nothing of the build that follows).
function Get-NeedEstimate($Store, [string]$Machine, $Key, $Learn = $null, [long]$Now = 0) {
    if (-not $Store -or -not $Key) { return $null }
    if (-not $Learn) { $Learn = Get-LearnConfig $null }
    if ($Now -le 0) { $Now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
    $index = Get-NeedStoreIndex $Store
    $pick = {
        param($kind, $k, $min)
        if (-not "$k") { return $null }
        $e = $index[$Machine + $script:NeedSep + $kind + $script:NeedSep + "$k"]
        $s = @(Get-NeedSamples $e $Learn $Now)
        if ($s.Count -ge $min) { return @{ Match = $kind; Samples = $s } }
        $null
    }
    $hit = & $pick 'exact' (Get-Field $Key 'Exact') 1
    if (-not $hit) { $hit = & $pick 'family' (Get-Field $Key 'Family') 2 }
    if (-not $hit) { return $null }
    $s = @($hit.Samples); $n = $s.Count
    $est = [double]($s | ForEach-Object { $_.peakMemMb } | Measure-Object -Maximum).Maximum
    $margin = [double]$Learn.MemMarginPct / 100.0; if ($n -lt 3) { $margin *= 2 }
    $gb = $est / 1024.0 * (1.0 + $margin) + [double]$Learn.MemPlusGb
    $gb = [Math]::Max([Math]::Ceiling($gb * 10 - 1e-9) / 10.0, [double]$Learn.MemMinGb)
    $measured = @($s | Where-Object { [double]$_.avgCores -gt 0 -or [double]$_.peakCores -gt 0 -or [double]$_.cpuSec -gt 0 })
    $cores = 0
    if ($measured.Count) { $cores = [Math]::Max(1, [int][Math]::Ceiling((Get-NeedPercentile @($measured | ForEach-Object { [double]$_.avgCores }) 0.75) * (1.0 + [double]$Learn.CoresMarginPct / 100.0) - 1e-9)) }
    $okRuns = @($s | Where-Object { $_.outcome -ceq 'ok' }).Count
    @{ From = 'history'; Match = $hit.Match; Runs = $n; OkRuns = $okRuns; MemGb = $gb; Cores = $cores; PeakMb = $est }
}
# The memory (GB) the seed's absurd-peak guard measures a machine by: what the scheduler sees (Get-MachineCapacity: the machine file's MemGb, else the cached probe's MemTotalGb), or $null.
function Get-SeedMemGb([string]$Dir, [string]$Name, $m) {
    $probe = $null
    try { $probe = Read-JsonFile (Join-Path $Dir "probe-$Name.json") } catch { }      # (Read-JsonFile, lib/job-queue.ps1: a missing or torn file is $null, as everywhere the probe cache is read)
    try { (Get-MachineCapacity $probe $m @{ Free = @{ MinFreeMemGb = 0; KeepFreeGb = @{} } }).MemGb } catch { Get-MachineProp $m 'MemGb' }
}
# `mq job -History -Needs -Seed`: imports the peaks of the job journal's finished attempts as samples (memory only: no cores, so a seeded command keeps the class's thread reservation
# until it has run once), so history counts on day one. $Entries: the journal's entries (Read-JournalEntries); $Machines: name -> machine object (a machine that is not there, or the
# dispatcher, is not measured); $Config: Get-NeedKeyConfig's. The key is the command's (the journal keeps the command as one text and the worktree's name, not its path). Running it twice
# adds nothing the second time, and it never pushes out what the store learned live. An attempt the runner measured (it carries cpuSec / avgCores) was sampled live when it ended, so it is not
# imported; any other is skipped when its exact entry in the STORE holds a sample that ended at or after it (the store has newer runs of the command: the window is by write order, so an older
# attempt written now would count as the newest; Add-NeedSamples decides it under the lock, SkipIfNotNewer, and a store sample more than a day after the later of the newest attempt of the journal and the seeding clock is from a
# clock that stepped, it does not count; an entry a seed makes ranks below every other in the cut, and a seed leaves the use of an entry that is there as it is), or a sample with the same peak that ended within 5 s of it (a live one whose clock differs a little from the journal's). Of the attempts left
# the newest `Window` of each command are imported, the oldest first, so they number in time order (a journal longer than the window does not come back a few attempts at a time). Attempts of
# the same batch never count against each other: two runs with the same peak minutes apart are two runs. All the samples are written in one locked batch. Returns the number of samples added.
function Import-NeedSeed([string]$Dir, [object[]]$Entries, $Machines, $Config, [long]$Now = 0) {
    $clock = if ($Now -gt 0) { $Now } else { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }      # (the writer's clock for the age rules; $Now: the tests' fixed one)
    $window = $script:NeedDefaults.Window
    if ($Config -is [hashtable] -and $Config.ContainsKey('Window')) { try { if ([int]$Config.Window -gt 0) { $window = [int]$Config.Window } } catch { } }
    $window = [Math]::Min($window, $script:NeedWindowMax)      # (the writer's: Add-NeedSamples)
    $have = @{}      # machine, exact key -> the samples (t, peak) the store holds
    # ("the store has newer runs" is not decided here: Add-NeedSamples checks it under the lock for every seeded sample, SkipIfNotNewer, so a live sample written meanwhile counts)
    $note = { param($id, $t, $p) if (-not $have.ContainsKey($id)) { $have[$id] = New-Object Collections.ArrayList }; [void]$have[$id].Add(@($t, $p)) }
    $store = Read-NeedStore $Dir
    if ($store) {
        foreach ($e in @($store.entries)) {
            if ("$($e.kind)" -cne 'exact') { continue }
            foreach ($s in @($e.samples)) {
                $t = ConvertTo-NeedNumber (Get-NeedValue $s 't'); $p = ConvertTo-NeedNumber (Get-NeedValue $s 'peakMemMb')
                if ($null -ne $t -and $null -ne $p -and -not [double]::IsNaN($t) -and -not [double]::IsNaN($p)) { & $note ("$($e.machine)" + $script:NeedSep + "$($e.key)") $t $p }
            }
        }
    }
    $batch = New-Object Collections.ArrayList; $memGb = @{}
    $skipped = [ordered]@{}      # why an attempt was left out -> how many (printed once at the end: `0 sample(s) imported` alone says nothing)
    $skip = { param($why) $skipped[$why] = 1 + [int]$skipped[$why] }
    foreach ($e in @($Entries | Where-Object { $_ -and "$($_.kind)" -ne 'group' })) {
        $words = @("$($e.command)" -split '\s+' | Where-Object { $_ })
        if (-not $words.Count) { foreach ($a in @($e.attempts)) { & $skip 'the entry has no command' }; continue }
        foreach ($a in @($e.attempts)) {
            # (one attempt with a field that is no number, a hand-edited journal, is skipped alone: the rest of the seed counts)
            $ended = ConvertTo-NeedNumber (Get-NeedValue $a 'ended'); $started = ConvertTo-NeedNumber (Get-NeedValue $a 'started'); $peakMb = ConvertTo-NeedNumber (Get-NeedValue $a 'peakMemMb')
            if (-not $ended -or -not $started -or -not $peakMb -or [double]::IsNaN($ended) -or [double]::IsNaN($started) -or [double]::IsNaN($peakMb) -or [long]$peakMb -le 0 -or "$(Get-NeedValue $a 'outcome')" -notin 'ok', 'failed', 'limit') { & $skip 'no measured peak, no usable time, or an outcome that does not count'; continue }
            if ($null -ne (Get-NeedValue $a 'cpuSec') -or $null -ne (Get-NeedValue $a 'avgCores')) { & $skip 'measured by the runner (it was sampled live when it ended)'; continue }      # (measured: Add-NeedSample took it when the attempt ended)
            $mn = "$(Get-NeedValue $a 'machine')"
            $m = $null; if ($Machines -and $Machines.ContainsKey($mn)) { $m = $Machines[$mn] }
            if (-not $m -or "$(Get-MachineProp $m 'Transport')" -eq 'self') { & $skip 'a machine that is not measured (not in the machines file, or the dispatcher)'; continue }
            $kc = @{}; if ($Config -is [hashtable]) { $kc = @{} + $Config }; $kc.Os = "$(Get-MachineProp $m 'Os')"
            $key = Get-NeedKey $words "$($e.class)" $null $kc
            if (-not "$($key.Exact)") { & $skip 'no key'; continue }
            $id = $mn + $script:NeedSep + "$($key.Exact)"
            $dup = $false
            if ($have.ContainsKey($id)) { foreach ($h in $have[$id]) { if ([Math]::Abs([double]$h[0] - [double][long]$ended) -le 5000 -and [double]$h[1] -eq [double][long]$peakMb) { $dup = $true; break } } }
            if ($dup) { & $skip 'already in the store'; continue }
            if (-not $memGb.ContainsKey($mn)) { $memGb[$mn] = Get-SeedMemGb $Dir $mn $m }
            [void]$batch.Add(@{ Id = $id; Machine = $mn; Os = $kc.Os; Class = "$($e.class)"; Command = $words; Config = $Config; Key = $key; Outcome = "$(Get-NeedValue $a 'outcome')"; MemGb = $memGb[$mn]
                Sec = ([long]$ended - [long]$started) / 1000.0; PeakMb = [long]$peakMb; AvgCores = 0.0; PeakCores = 0.0; CpuSec = 0.0; Now = [long]$ended; Clock = $clock; SkipIfNotNewer = $true })
            # (the batch is not noted: two runs of one command with the same peak a few minutes apart are two runs; only what the store held before can be the same attempt)
        }
    }
    if ($batch.Count) {
        # the newest `Window` attempts of each command, the oldest of them first (the write counter numbers them in that order); an older one would be cut by the window at once
        $rows = @(); $i = 0; foreach ($b in $batch) { $rows += [pscustomobject]@{ B = $b; T = [long]$b.Now; I = $i++ } }
        $keep = @{}; foreach ($grp in ($rows | Group-Object { $_.B.Id })) { foreach ($r in @($grp.Group | Sort-Object @{ Expression = { $_.T }; Descending = $true }, @{ Expression = { $_.I }; Descending = $true } | Select-Object -First $window)) { $keep[$r.I] = $true } }
        $cut = $rows.Count - $keep.Count
        for ($k = 0; $k -lt $cut; $k++) { & $skip "older than the newest $window attempts of the command (the window keeps no more)" }
        $batch = New-Object Collections.ArrayList (, @($rows | Where-Object { $keep.ContainsKey($_.I) } | Sort-Object T, I | ForEach-Object { $_.B }))
    }
    $added = 0
    if ($batch.Count) {
        $added = Add-NeedSamples $Dir @($batch.ToArray())
        foreach ($why in @($script:NeedLastSkips.Keys | Sort-Object)) { $skipped[$why] = [int]$script:NeedLastSkips[$why] + [int]$skipped[$why] }
        $lost = $batch.Count - $added - [int](@($script:NeedLastSkips.Values | Measure-Object -Sum).Sum)
        if ($lost -gt 0) { $skipped['not stored (the store could not be written, or the sample of the same key did not raise the peak: see the warning above)'] = $lost }
    }
    if ($skipped.Count) { Write-Host ("needs: skipped $((@($skipped.Values) | Measure-Object -Sum).Sum) attempt(s): " + ((@($skipped.Keys) | ForEach-Object { "$($skipped[$_]) $_" }) -join '; ')) }
    $added
}
# The estimate of ticket $t on machine $m (Get-TicketNeed's): its learning key against Ranking.NeedStore, nothing for a machine that is not measured (the dispatcher), for an exclusive
# class (the whole machine, the gate's timing stays as measured) or with Jobs.Learn.Enabled = $false. Cached per store, machine, key and class: the store object changes only
# when the file does (Read-NeedStore), so a round of Get-Assignments asks once.
$script:NeedEstCache = @{}; $script:NeedEstStore = $null
function Get-TicketEstimate($t, $m, $Ranking, $cap = $null) {
    $store = $Ranking.NeedStore
    if (-not $store -or (Test-NoResourceModel $m)) { return $null }
    $learn = Get-LearnConfig $Ranking
    if (-not $learn.Enabled) { return $null }
    $class = "$(Get-Field $t 'Class')"
    $en = $null; if ($Ranking.Needs -is [hashtable] -and $Ranking.Needs.ContainsKey($class)) { $en = $Ranking.Needs[$class] }
    if ($en -is [hashtable] -and $en.ContainsKey('Exclusive') -and (ConvertTo-RankingFlag $en.Exclusive)) { return $null }
    $key = Get-TicketNeedKey $t $m $Ranking
    if (-not "$($key.Exact)") { return $null }
    if (-not [object]::ReferenceEquals($store, $script:NeedEstStore)) { $script:NeedEstCache = @{}; $script:NeedEstStore = $store }
    # (the knobs the estimate reads are part of the key: a ranking reloaded with other margins must not be answered from the cache)
    $ck = "$(Get-MachineProp $m 'Name')|$($key.Exact)|$($key.Family)|$class|$($learn.Window)|$($learn.MaxAgeDays)|$($learn.MemMarginPct)|$($learn.MemPlusGb)|$($learn.MemMinGb)|$($learn.CoresMarginPct)"
    if ($script:NeedEstCache.ContainsKey($ck)) { return $script:NeedEstCache[$ck] }
    $est = Get-NeedEstimate $store "$(Get-MachineProp $m 'Name')" $key $learn
    $script:NeedEstCache[$ck] = $est
    $est
}
