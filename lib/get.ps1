# `mq get <path in the project> <local folder>`: copies a file or folder out of this worktree's build folder on a worker (docs/clean.md, "Getting built
# files back"). The bytes travel in the same calls as everything else (base64, in pieces), so there is no second transport; every file is checked by size
# and SHA-256, and written under a temporary name first. The worker's part is remote/get.ps1 / get.sh.
# Dot-source this file; it defines functions only. It needs config.ps1, machines.ps1, remote-lib.ps1, job-lib.ps1 and clean.ps1.
$script:GetChunk = 8MB          # the most bytes one call brings

# The path as the worker is given it: `/`-separated, relative, inside the project. Throws for anything else.
function ConvertTo-GetPath([string]$p) {
    if ($p -match '^[\\/]' -or $p -match '^[A-Za-z]:') { throw "'$p' is an absolute path: give a path inside the project" }
    $seg = @($p -split '[\\/]' | Where-Object { $_ -and $_ -ne '.' })
    if (-not $seg.Count -or @($seg | Where-Object { $_ -match '^[. ]+$' }).Count) { throw "'$p' is not a path inside the project (no .. and not empty)" }
    $seg -join '/'
}
# A name the worker sent, as a path here: throws for one that would leave the folder or that Windows cannot hold.
function ConvertTo-LocalRel([string]$rel) {
    $bad = [IO.Path]::GetInvalidFileNameChars()
    $seg = @($rel -split '/')
    foreach ($s in $seg) {
        if (-not $s -or $s.IndexOfAny($bad) -ge 0 -or $s -match '[. ]$' -or $s -match '^(con|prn|aux|nul|com\d|lpt\d)(\.|$)') { throw "the file name '$rel' cannot be written on Windows" }
    }
    $seg -join '\'
}
# Splits the files (objects with Size) into calls of at most $chunk bytes: a list of lists of @{ Index; Offset; Length }.
function Get-GetBatches([object[]]$files, [long]$chunk = $script:GetChunk) {
    $batches = New-Object System.Collections.Generic.List[object]
    $batch = New-Object System.Collections.Generic.List[object]
    $room = $chunk
    for ($i = 0; $i -lt $files.Count; $i++) {
        for ($off = [long]0; $off -lt $files[$i].Size; ) {
            $len = [Math]::Min($room, $files[$i].Size - $off)
            $batch.Add(@{ Index = $i; Offset = $off; Length = $len })
            $off += $len; $room -= $len
            # (a batch of very many tiny files is cut too: the list travels in the call)
            if ($room -le 0 -or $batch.Count -ge 500) { $batches.Add($batch.ToArray()); $batch.Clear(); $room = $chunk }
        }
    }
    if ($batch.Count) { $batches.Add($batch.ToArray()) }
    , $batches.ToArray()
}

function Invoke-GetCall($m, [string]$action, [System.Collections.IDictionary]$vars, [int]$timeoutSec = 300) {
    $v = [ordered]@{ Action = $action; Root = $m.Root }
    foreach ($k in $vars.Keys) { $v[$k] = $vars[$k] }
    $win = $m.Os -eq 'windows'
    $text = (New-Prelude $m.Os $v) + [IO.File]::ReadAllText((Join-Path $script:RemoteDir $(if ($win) { 'get.ps1' } else { 'get.sh' })))
    if (-not $win) { $text = $text.Replace("`r`n", "`n") + "`n# end`n" }
    # (a call that did not get through is made again: every action only reads)
    for ($try = 1; ; $try++) {
        $r = Invoke-RemoteText $m $text $timeoutSec
        if ($r.Code -ne 255 -or $try -ge 3) { break }
        Start-Sleep -Seconds 3
    }
    $r
}
function Get-GetLines($r) {
    if ($r.Code -ne 0 -or $r.Out -notmatch '(?m)^RC-OK') { throw (Get-GetError $r) }
    @($r.Out -split "`r?`n")
}
function Get-GetError($r) { if ($r.Out -match '(?m)^RC-FAIL ([^\r\n]*)') { $Matches[1] } else { "the call failed: $(Get-CleanCallError $r)" } }

# Fetches what `list` named into $temp (the file itself, or the folder's tree). Throws when a file does not arrive as listed.
function Receive-GetFiles($m, $vars, [bool]$isDir, [object[]]$files, [string]$temp) {
    $local = { param($f) if ($isDir) { Join-Path $temp (ConvertTo-LocalRel $f.Rel) } else { $temp } }
    # every file is made first: an empty one has no bytes to fetch, and two names that differ only in case (macOS) collide here
    foreach ($f in $files) { $p = & $local $f; [void](New-Item -ItemType Directory -Force (Split-Path -Parent $p)); (New-Object IO.FileStream $p, 'CreateNew').Dispose() }
    foreach ($batch in (Get-GetBatches $files)) {
        $items = @($batch | ForEach-Object { "$(ConvertTo-CleanB64 $files[$_.Index].Rel)|$($_.Offset)|$($_.Length)" }) -join "`n"
        $v = @{} + $vars; $v['ItemsB64'] = ConvertTo-CleanB64 $items
        $got = 0
        foreach ($l in (Get-GetLines (Invoke-GetCall $m 'read' $v))) {
            if ($l -notmatch '^C\|(\d+)\|([A-Za-z0-9+/=]*)$') { continue }
            $piece = $batch[[int]$Matches[1]]
            $bytes = [Convert]::FromBase64String($Matches[2])
            $fs = New-Object IO.FileStream (& $local $files[$piece.Index]), 'Open', 'Write'
            try { [void]$fs.Seek($piece.Offset, 'Begin'); $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
            $got++
        }
        if ($got -ne $batch.Count) { throw "the copy is incomplete ($got of $($batch.Count) pieces of one call arrived)" }
    }
    foreach ($f in $files) {
        $p = & $local $f
        if ((Get-Item -LiteralPath $p -Force).Length -ne $f.Size -or (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash -ne $f.Sha) {
            throw "'$(if ($f.Rel) { $f.Rel } else { Split-Path $p -Leaf })' arrived different (size or SHA-256): it changed while it was copied"
        }
    }
}

# Copies $path out of the folder $folder of machine $m into $dest. Returns @{ Files; Bytes; To }.
function Copy-FromMachine($m, [string]$worktree, [string]$folder, [string]$path, [string]$dest) {
    $vars = @{ Worktree = $worktree; Folder = $folder; PathB64 = (ConvertTo-CleanB64 $path); Controller = (Get-ControllerName) }
    $isDir = $false; $files = New-Object System.Collections.Generic.List[object]; $dirs = New-Object System.Collections.Generic.List[object]
    foreach ($l in (Get-GetLines (Invoke-GetCall $m 'list' $vars $script:CleanCallSec))) {
        if ($l -eq 'KIND|dir') { $isDir = $true }
        elseif ($l -match '^D\|([A-Za-z0-9+/=]+)$') { $dirs.Add((ConvertFrom-CleanB64 $Matches[1])) }
        elseif ($l -match '^F\|([A-Za-z0-9+/=]*)\|(\d+)\|([0-9a-f]{64})$') { $files.Add([pscustomobject]@{ Rel = (ConvertFrom-CleanB64 $Matches[1]); Size = [long]$Matches[2]; Sha = $Matches[3] }) }
        elseif ($l -match '^N\|([A-Za-z0-9+/=]+)$') { Write-Host "mq get: $(ConvertFrom-CleanB64 $Matches[1])" }
    }
    if (Test-Path -LiteralPath $dest -PathType Leaf) { throw "$dest is a file, not a folder" }
    [void](New-Item -ItemType Directory -Force $dest)
    $dest = (Get-Item -LiteralPath $dest -Force).FullName
    $to = Join-Path $dest (ConvertTo-LocalRel @($path -split '/')[-1])
    if ($isDir -and (Test-Path -LiteralPath $to)) { throw "$to exists already: remove it or name another folder" }
    if (-not $isDir -and (Test-Path -LiteralPath $to -PathType Container)) { throw "$to is a folder: a file cannot replace it" }
    $temp = Join-Path $dest ('.mq-get-' + [Guid]::NewGuid().ToString('N'))
    try {
        if ($isDir) { [void](New-Item -ItemType Directory $temp); foreach ($d in $dirs) { [void](New-Item -ItemType Directory -Force (Join-Path $temp (ConvertTo-LocalRel $d))) } }
        Receive-GetFiles $m $vars $isDir $files.ToArray() $temp
        if ($isDir) { [IO.Directory]::Move($temp, $to) }
        elseif (Test-Path -LiteralPath $to) { [IO.File]::Replace($temp, $to, [NullString]::Value) }
        else { [IO.File]::Move($temp, $to) }
    } finally { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue } }
    $bytes = [long]0; foreach ($f in $files) { $bytes += $f.Size }
    @{ Files = $files.Count; Bytes = $bytes; To = $to }
}

function Invoke-GetMain([string[]]$a = @()) {
    $usage = 'usage: mq get <path in the project> <local folder> [-Machine m] [-Run id]'
    $name = ''; $run = ''; $words = @()
    for ($i = 0; $i -lt $a.Count; $i++) {
        switch -Regex ($a[$i]) {
            '^-Machine$' { $i++; $name = "$($a[$i])" }
            '^-Run$' { $i++; $run = "$($a[$i])" }
            default { if ($a[$i].StartsWith('-')) { Write-Host "mq get: unknown switch $($a[$i])`n$usage"; return 1 }; $words += $a[$i] }
        }
    }
    if ($words.Count -ne 2) { Write-Host $usage; return 1 }
    $path = ConvertTo-GetPath $words[0]
    if ($run -and $run -notmatch '^[A-Za-z0-9-]{1,64}$') { Write-Host "mq get: '$run' is not a run id"; return 1 }
    # (the local folder is the caller's: relative to where the command was started, not to the worktree's top)
    $dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($words[1])
    # (under 'Stop' anything git writes to stderr throws, a warning of a working call too)
    $was = $ErrorActionPreference
    try { $ErrorActionPreference = 'Continue'; $top = "$(git rev-parse --show-toplevel 2>$null)" } finally { $ErrorActionPreference = $was }
    if (-not $top) { Write-Host 'mq get: not inside a git worktree'; return 1 }
    $worktree = Get-WorktreeKey $top
    $setup = Get-MqSetup -Dir $top -ProjectDefaults
    $cfg = $setup.Machines
    $names = if ($name) { @($name) } else { @($cfg.Machines.Keys | Where-Object { $cfg.Machines[$_].Transport -in 'ssh', 'local' -and -not (Get-MachineAbsence $cfg.Machines[$_]) }) }
    $found = $null; $errors = @()
    foreach ($n in $names) {
        try {
            $m = Resolve-Machine $cfg $n
            $line = @(Get-GetLines (Invoke-GetCall $m 'find' @{ Worktree = $worktree; RunId = $run } 120) | Where-Object { $_ -match '^RUN\|([A-Za-z0-9-]+)\|([A-Za-z0-9+/=]+)\|([A-Za-z0-9-]*)$' })
            if (-not $line.Count) { continue }
            [void]($line[0] -match '^RUN\|([A-Za-z0-9-]+)\|([A-Za-z0-9+/=]+)\|([A-Za-z0-9-]*)$')
            # run ids start with their date and time: the newest run of all machines wins
            if (-not $found -or [string]::CompareOrdinal($Matches[1], $found.Run) -gt 0) { $found = @{ Machine = $m; Run = $Matches[1]; Folder = (ConvertFrom-CleanB64 $Matches[2]); Later = $Matches[3] } }
        } catch { $errors += "${n}: $(Format-MqOneLine $_.Exception.Message)" }
    }
    foreach ($e in $errors) { Write-Host "mq get: $e" }
    # (a machine that did not answer may hold the newest run: nothing is copied from an older one unasked)
    if ($errors.Count -and -not $name -and -not $run) {
        Write-Host 'mq get: not every machine could be asked, so the newest run is not known: name the machine with -Machine or the run with -Run'
        return 3
    }
    if (-not $found) {
        Write-Host $(if ($run) { "mq get: run $run of this worktree is not on $($names -join ', ') (its run folder was cleaned already?)" } else { "mq get: no finished run of this worktree on $($names -join ', ')" })
        return 1
    }
    if ($found.Later) { Write-Host "mq get: warning: a later run ($($found.Later)) used the same build folder: the files may be its" }
    $r = Copy-FromMachine $found.Machine $worktree $found.Folder $path $dest
    Write-Host "mq get: $($r.Files) file(s), $(Format-CleanSize $r.Bytes) from $($found.Machine.Name) run $($found.Run) to $($r.To)"
    0
}
