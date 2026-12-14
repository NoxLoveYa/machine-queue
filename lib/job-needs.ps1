# What a command needs, learned from what it used (docs/needs.md; docs/transport.md, "Usage"). Two parts, no decision of its own:
#   - the learning key: Get-NeedKey gives a command an exact key and a family key, so the same job run from another worktree, with another --target-dir or through a
#     wrapper script keeps one history. The rules for a tool's command line live in its preset (lib/presets/cargo.ps1: Get-CargoNeedKey).
#   - the store: <jobs dir>/needs.json (schema job-needs/1), one entry per machine, kind (exact or family) and key, each with its last samples. Add-NeedSample appends
#     one under needs.lock; Read-NeedStore reads it, cached by its write time. A sample is dropped, never a failed job, and a store that cannot be read is never overwritten.
# Dot-source it after lib/job-lib.ps1 (which loads the cargo preset). Windows PowerShell 5.1 and pwsh 7.

$script:NeedScriptPattern = '\.(ps1|sh|js|mjs|cjs|py|cmd|bat)$'
$script:NeedStoreCache = @{}      # needs.json path -> @{ Stamp; Store } (Store $null: a file that is not usable, cached so a poll costs a stat)
$script:NeedWarned = $false       # one warning per process for a store that could not be read
$script:NeedDefaults = @{ Window = 10; MaxAgeDays = 30; MaxEntries = 1000; MaxBytes = 262144; LockSeconds = 2 }
$script:NeedSweepMs = 3600000     # the age of samples is checked over the whole store at most this often (the `swept` stamp in the file)
$script:NeedSep = [string][char]31
$script:NeedSampleNumbers = 't', 'sec', 'peakMemMb', 'avgCores', 'peakCores', 'cpuSec'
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
    foreach ($k in 'Window', 'MaxAgeDays', 'MaxEntries') { if ($nk.ContainsKey($k)) { $c[$k] = [int]$nk[$k] } }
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
    try { $store = $text | ConvertFrom-Json; $st = Get-NeedDocState $store } catch { $st = @{ State = 'bad'; Reason = $_.Exception.Message } }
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

# A stored sample as the writer keeps it: the same object when its numbers are numbers already, else a rebuilt one; $null for a sample that cannot be used (a field
# that is no number, no time or no measured peak). One bad sample is dropped; it never stops a write.
function Repair-NeedSample($s) {
    if ($null -eq $s) { return $null }
    if ($s -is [Collections.IDictionary] -and $s['outcome'] -is [string]) {
        $ok = $true
        foreach ($f in $script:NeedSampleNumbers) { $v = $s[$f]; if (-not ($v -is [long] -or $v -is [int] -or $v -is [double] -or $v -is [decimal])) { $ok = $false; break } }
        if ($ok -and $s['t'] -gt 0 -and $s['peakMemMb'] -gt 0) { return $s }
    }
    $n = @{}
    foreach ($f in $script:NeedSampleNumbers) {
        $d = ConvertTo-NeedNumber (Get-NeedValue $s $f)
        if ($null -ne $d -and [double]::IsNaN($d)) { return $null }
        if ($null -eq $d) { if ($f -in 't', 'sec', 'peakMemMb') { return $null }; $d = 0.0 }
        $n[$f] = $d
    }
    if ($n.t -le 0 -or $n.peakMemMb -le 0) { return $null }
    ConvertTo-NeedDict ([ordered]@{ t = [long][Math]::Round($n.t); outcome = "$(Get-NeedValue $s 'outcome')"; sec = [int][Math]::Min([Math]::Max([Math]::Round($n.sec), 0), 2147483647); peakMemMb = [long][Math]::Round($n.peakMemMb)
        avgCores = [Math]::Round([Math]::Max(0.0, $n.avgCores), 2); peakCores = [Math]::Round([Math]::Max(0.0, $n.peakCores), 2); cpuSec = [Math]::Round([Math]::Max(0.0, $n.cpuSec), 2) })
}

# The samples of an entry after the age and window rules: only usable ones, none older than $oldest (ms), the newest $window, in time order.
function Select-NeedSamples($samples, [long]$oldest, [int]$window) {
    $keep = New-Object Collections.ArrayList; $sorted = $true; $prev = 0L
    foreach ($x in $samples) {
        $s = Repair-NeedSample $x
        if ($null -eq $s -or [long]$s['t'] -lt $oldest) { continue }
        if ([long]$s['t'] -lt $prev) { $sorted = $false }
        $prev = [long]$s['t']; [void]$keep.Add($s)
    }
    if (-not $sorted) { $keep = New-Object Collections.ArrayList (, @($keep | Sort-Object { [long]$_['t'] })) }
    if ($keep.Count -gt $window) { $keep.RemoveRange(0, $keep.Count - $window) }
    , $keep      # (the comma: the list itself, not its items, leaves the function)
}

# The entries of a parsed store as the writer's model: an ArrayList of ordered entries (machine, kind, key, class, used, samples), and the index of their identities
# (machine, kind, key; case-sensitive). Entries that are not usable (no key, another kind) and repeated identities are left out; the samples are not touched here.
function ConvertTo-NeedEntries($doc) {
    $list = New-Object Collections.ArrayList
    $index = New-Object Collections.Hashtable ([StringComparer]::Ordinal)
    foreach ($e in @(Get-NeedValue $doc 'entries')) {
        if ($null -eq $e) { continue }
        if ($e -is [Collections.Generic.Dictionary[string, object]]) {
            # what the fast serializer gives: the entry itself is the model when its fields are of the right type (no copy of 1,000 entries)
            $key = $e['key']; $kind = $e['kind']; $machine = $e['machine']; $used = $e['used']; $ss = $e['samples']
            if ($key -is [string] -and $key -and $machine -is [string] -and ($kind -ceq 'exact' -or $kind -ceq 'family') -and ($used -is [long] -or $used -is [int]) -and $e['class'] -is [string] -and ($ss -is [Collections.ArrayList] -or $ss -is [object[]])) {
                $id = $machine + $script:NeedSep + $kind + $script:NeedSep + $key
                if ($index.ContainsKey($id)) { continue }
                # (the serializer gives arrays: an entry the write does not touch keeps its array, the serializer takes it as it is; the ones it touches get a list from Select-NeedSamples)
                [void]$list.Add($e.PSObject.BaseObject); $index[$id] = $e
                continue
            }
        }
        $key = "$(Get-NeedValue $e 'key')"; $kind = "$(Get-NeedValue $e 'kind')"; $machine = "$(Get-NeedValue $e 'machine')"
        if (-not $key -or ($kind -cne 'exact' -and $kind -cne 'family')) { continue }
        $id = $machine + $script:NeedSep + $kind + $script:NeedSep + $key
        if ($index.ContainsKey($id)) { continue }
        $used = ConvertTo-NeedNumber (Get-NeedValue $e 'used')
        $ss = New-Object Collections.ArrayList
        foreach ($x in @(Get-NeedValue $e 'samples')) { if ($null -ne $x) { [void]$ss.Add($x) } }
        $entry = ConvertTo-NeedDict ([ordered]@{ machine = $machine; kind = $kind; key = $key; class = "$(Get-NeedValue $e 'class')"; used = $(if ($null -eq $used -or [double]::IsNaN($used)) { 0L } else { [long]$used }); samples = $ss })
        [void]$list.Add($entry.PSObject.BaseObject); $index[$id] = $entry
    }
    @{ List = $list; Index = $index }
}
# A lock on <dir>\needs.lock: an exclusive open, tried every 50 ms for $Seconds. Returns the stream to Dispose, or $null.
function Enter-NeedLock([string]$Dir, [double]$Seconds = 2) {
    if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Force $Dir | Out-Null }
    $until = [DateTime]::UtcNow.AddSeconds($Seconds); $waited = $false
    while ($true) {
        try { return (New-Object IO.FileStream (Join-Path $Dir 'needs.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
        catch [IO.DirectoryNotFoundException], [UnauthorizedAccessException] { return $null }      # no folder, no access: lasting, not a lock held by somebody
        catch [IO.IOException] { if (-not $waited) { $waited = $true; Invoke-NeedHook 'lock-wait' $Dir } }
        if ([DateTime]::UtcNow -ge $until) { return $null }
        Start-Sleep -Milliseconds 50
    }
}

# Cuts the entries (an ArrayList) in place to at most $maxEntries and to about $budget bytes of JSON, keeping the most recently used. The size of an entry is estimated from
# its text and its number of samples (no serializing); an entry over 16 KB (a command line of that size) is never kept. Removed entries leave $touched too.
function Limit-NeedEntries($entries, $touched, [int]$maxEntries, [long]$budget) {
    $byUse = @($entries | Sort-Object -Property @{ Expression = { $_['used'] }; Descending = $true })
    $total = 80L; $keep = New-Object 'Collections.Generic.HashSet[object]'
    foreach ($e in $byUse) {
        $b = 150 + "$($e['key'])".Length + "$($e['machine'])".Length + "$($e['class'])".Length + 115 * $e['samples'].Count
        if ($b -gt 16384 -or $keep.Count -ge $maxEntries -or $total + $b -gt $budget) { continue }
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
        $doc = ConvertFrom-NeedText '{"schema":"job-needs/1","swept":1,"entries":[{"machine":"m","kind":"exact","key":"k","class":"c","used":1,"samples":[{"t":1,"outcome":"ok","sec":2,"peakMemMb":1,"avgCores":0.5,"peakCores":1,"cpuSec":1.5}]}]}'
        [void](Get-NeedDocState $doc)
        $m = ConvertTo-NeedEntries $doc
        $t = New-Object Collections.ArrayList
        foreach ($e in @($m.List)) { [void]$t.Add($e); $e['samples'] = (Select-NeedSamples $e['samples'] 0 10).PSObject.BaseObject; [void]$e['samples'].Add($sample.PSObject.BaseObject) }
        Limit-NeedEntries $m.List $t 1000 ([long]::MaxValue)
        [void](ConvertTo-NeedText (ConvertTo-NeedDict ([ordered]@{ schema = 'job-needs/1'; swept = 1L; entries = $m.List })))
    } catch { }
}

# Adds the sample of one attempt to the entry of its exact key and to the entry of its family key (docs/needs.md). $Sample: Machine (name), Os,
# Class, Command, Worktree (the path), Config (Get-NeedKeyConfig; also Window, MaxAgeDays, MaxEntries, MaxBytes), Outcome (ok, failed, limit, infra, stopped), Sec (the
# command's seconds), PeakMb, AvgCores, PeakCores, CpuSec; optional Key (@{ Exact; Family }, else computed), Now (epoch ms), LockSeconds. Returns $true when it was stored.
# It stores only a usable sample: a measured peak, 2 s or more, and an outcome that counts: `ok` always, `failed` and `limit` only when the peak is above every one
# the entry holds (a test that fails in 6 s must not drag down the figures of the 2-minute run), `infra` and `stopped` never. It never throws: no lock in 2 s, a
# store that cannot be written cost this sample and nothing else. A file that exists but cannot be read (busy) or is of a schema this code does not know is never
# written: the sample is dropped. Only a file that is not a store at all (not JSON) is moved to needs.json.bad, and the store starts afresh.
# The cost: one read and one write of a file of at most MaxBytes (256 KB), the entries of this sample touched, and the age of every sample checked once an hour.
function Add-NeedSample([string]$Dir, [hashtable]$Sample) {
    $tmp = ''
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
        $sample = ConvertTo-NeedDict ([ordered]@{ t = $now; outcome = $outcome; sec = [int][Math]::Round($sec); peakMemMb = $peak
            avgCores = [Math]::Round([Math]::Max(0.0, [double]$s.AvgCores), 2); peakCores = [Math]::Round([Math]::Max(0.0, [double]$s.PeakCores), 2); cpuSec = [Math]::Round([Math]::Max(0.0, [double]$s.CpuSec), 2) })
        $lockSec = if ($s.LockSeconds) { [double]$s.LockSeconds } else { $lim.LockSeconds }
        Initialize-NeedWriter $sample      # (what a fresh process pays once, before the lock: the assembly and the first run of each step)
        $lock = Enter-NeedLock $Dir $lockSec
        if (-not $lock) { return $false }
        try {
            Invoke-NeedHook 'locked' $Dir
            $path = Get-NeedStorePath $Dir
            $tmp = "$path.$PID.tmp"
            # temp files of writers that died (only the holder of the lock writes one)
            foreach ($old in [IO.Directory]::GetFiles($Dir, 'needs.json.*.tmp')) { try { [IO.File]::Delete($old) } catch { } }
            $fileBytes = 0; $swept = 0L; $model = @{ List = (New-Object Collections.ArrayList); Index = (New-Object Collections.Hashtable ([StringComparer]::Ordinal)) }
            if ([IO.File]::Exists($path)) {
                try { $text = [IO.File]::ReadAllText($path) } catch { return $false }      # busy or unreadable: the file stays exactly as it is
                $fileBytes = $text.Length
                $doc = $null; $st = $null
                try { $doc = ConvertFrom-NeedText $text; $st = Get-NeedDocState $doc } catch { $st = @{ State = 'bad'; Reason = $_.Exception.Message } }
                if ($st.State -eq 'other') { Write-NeedWarning "$path has $($st.Reason), which this version does not read; it is left as it is"; return $false }
                if ($st.State -eq 'bad') {
                    # not a store at all, and we hold the lock, so nobody replaces it meanwhile: keep it as .bad and start afresh
                    try { Move-Item -LiteralPath $path -Destination "$path.bad" -Force } catch { return $false }
                    Write-NeedWarning "$path could not be read ($($st.Reason)); moved to needs.json.bad, the class table applies"
                } else {
                    $model = ConvertTo-NeedEntries $doc
                    $sw = ConvertTo-NeedNumber (Get-NeedValue $doc 'swept'); if ($null -ne $sw -and -not [double]::IsNaN($sw)) { $swept = [long]$sw }
                }
            }
            $entries = $model.List; $index = $model.Index
            $touched = New-Object Collections.ArrayList
            $added = $false
            $targets = @(, @('exact', "$($key.Exact)")); if ("$($key.Family)") { $targets += , @('family', "$($key.Family)") }
            foreach ($tg in $targets) {
                $id = "$($s.Machine)" + $script:NeedSep + $tg[0] + $script:NeedSep + $tg[1]
                $entry = $index[$id]
                if (-not $entry) { $entry = ConvertTo-NeedDict ([ordered]@{ machine = "$($s.Machine)"; kind = $tg[0]; key = $tg[1]; class = ''; used = $now; samples = (New-Object Collections.ArrayList) }); [void]$entries.Add($entry.PSObject.BaseObject); $index[$id] = $entry }
                [void]$touched.Add($entry)
                $entry['class'] = "$($s.Class)"; $entry['used'] = $now
                $entry['samples'] = (Select-NeedSamples $entry['samples'] 0 ([int]::MaxValue)).PSObject.BaseObject      # (the samples we are about to compare with must be usable ones)
                $top = 0; foreach ($x in $entry['samples']) { if ($x['peakMemMb'] -gt $top) { $top = $x['peakMemMb'] } }
                if ($outcome -ne 'ok' -and $entry['samples'].Count -gt 0 -and $peak -le $top) { continue }
                [void]$entry['samples'].Add($sample.PSObject.BaseObject); $added = $true
            }
            if (-not $added) { return $false }       # (nothing changed, nothing is written)
            # trim the entries of this sample: samples older than MaxAgeDays go, then all but the newest Window
            $oldest = $now - [long]$lim.MaxAgeDays * 86400000
            foreach ($e in $touched) { $e['samples'] = (Select-NeedSamples $e['samples'] $oldest $lim.Window).PSObject.BaseObject }
            foreach ($e in @($touched)) { if (-not $e['samples'].Count) { $entries.Remove($e); [void]$touched.Remove($e) } }
            # at most MaxEntries, and a store that was over the size already is cut before anything else is looked at: the least recently used go first
            if ($entries.Count -gt $lim.MaxEntries) { Limit-NeedEntries $entries $touched $lim.MaxEntries ([long]::MaxValue) }
            $utf8 = New-Object Text.UTF8Encoding $false
            if ($fileBytes -gt $lim.MaxBytes * 0.9) { Limit-NeedEntries $entries $touched $lim.MaxEntries ([long]($lim.MaxBytes * 0.8)) }
            # the other entries are aged out once an hour (the `swept` stamp), and every sample is checked then
            if ($swept -le 0 -or $swept -gt $now -or ($now - $swept) -ge $script:NeedSweepMs) {
                foreach ($e in @($entries)) {
                    if ($touched.Contains($e)) { continue }
                    $e['samples'] = (Select-NeedSamples $e['samples'] $oldest $lim.Window).PSObject.BaseObject
                    if (-not $e['samples'].Count) { $entries.Remove($e) }
                }
                $swept = $now
            }
            $text = ConvertTo-NeedText (ConvertTo-NeedDict ([ordered]@{ schema = 'job-needs/1'; swept = $swept; entries = $entries }))
            # over the size after all (the estimate is rough): cut to 80%, then 60% ... of the limit until it fits, so the next writes do not cut again
            for ($frac = 0.8; $utf8.GetByteCount($text) -gt $lim.MaxBytes -and $entries.Count -gt 1 -and $frac -gt 0.1; $frac -= 0.2) {
                Limit-NeedEntries $entries $touched $lim.MaxEntries ([long]($lim.MaxBytes * $frac))
                $text = ConvertTo-NeedText (ConvertTo-NeedDict ([ordered]@{ schema = 'job-needs/1'; swept = $swept; entries = $entries }))
            }
            if (-not $entries.Count) { return $false }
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
            return ($touched.Count -gt 0)
        } finally { $lock.Dispose(); if ($tmp) { try { [IO.File]::Delete($tmp) } catch { } } }
    } catch { $script:NeedLastError = "$($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"; return $false }
}
