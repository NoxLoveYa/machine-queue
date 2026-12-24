# get.ps1 -- the part of `mq get` that runs ON a Windows worker (PowerShell 5.1). Reads only. docs/clean.md "Getting built files back".
# Vars: Action, Root, Worktree (the controller worktree's folder key), RunId ('' = the last finished run), Folder, PathB64, ItemsB64, Controller (`<computer>/<user>`).
#   find : `RUN|<id>|<b64 folder>|<id of a later run in the same folder, or ''>`
#   list : `KIND|file` or `KIND|dir`, `D|<b64 rel>`, `F|<b64 rel>|bytes|sha256`, `N|<b64 note>` (rel '' = the path itself, a file)
#   read : ItemsB64 = lines `<b64 rel>|offset|length`; answers `C|<line number>|<base64>`
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
function Out-Line([string]$s) { [Console]::Out.WriteLine($s) }
function ConvertTo-B64([string]$s) { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($s)) }
function ConvertFrom-B64([string]$s) { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s)) }
function Fail([string]$why) { Out-Line "RC-FAIL $why"; exit 3 }
function Test-Link($item) { [bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint) }

# The physical path: every junction and symlink on the way followed; $null when it cannot be (a broken one, or a loop).
function Resolve-Real([string]$path, [int]$depth = 0) {
    if ($depth -gt 32) { return $null }
    $cur = [IO.Path]::GetPathRoot($path)
    foreach ($seg in @($path.Substring($cur.Length) -split '\\' | Where-Object { $_ })) {
        $cur = [IO.Path]::Combine($cur, $seg)
        $i = Get-Item -LiteralPath $cur -Force -ErrorAction SilentlyContinue
        if (-not $i) { return $null }
        if (Test-Link $i) {
            $t = "$(@($i.Target)[0])"
            if (-not $t) { return $null }
            if (-not [IO.Path]::IsPathRooted($t)) { $t = [IO.Path]::Combine([IO.Path]::GetDirectoryName($cur), $t) }
            $cur = Resolve-Real ([IO.Path]::GetFullPath($t)) ($depth + 1)
            if (-not $cur) { return $null }
        }
    }
    $cur
}
function Test-Inside([string]$path) { "$path\".StartsWith("$script:base\", [StringComparison]::OrdinalIgnoreCase) }
# The real path of <folder>\<rel>, refused when it leaves the folder.
function Get-Inside([string]$rel) {
    $p = if ($rel) { [IO.Path]::Combine($script:base, $rel.Replace('/', '\')) } else { $script:base }
    if (@($rel -split '[\\/]' | Where-Object { $_ -match '^[. ]+$' }).Count -or $rel -match '^[\\/]|:') { Fail "'$rel' is not a path inside the build folder" }
    $real = Resolve-Real $p
    if (-not $real) { return $null }
    if (-not (Test-Inside $real)) { Fail "'$rel' is a link that leaves the build folder: nothing is copied" }
    $real
}
function Open-Shared([string]$file) { New-Object IO.FileStream $file, 'Open', 'Read', 'ReadWrite, Delete' }
function Out-File-Entry([string]$rel, [string]$real) {
    $fs = Open-Shared $real
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $n = $fs.Length; $hash = ([BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '').ToLowerInvariant() } finally { $sha.Dispose(); $fs.Dispose() }
    Out-Line "F|$(ConvertTo-B64 $rel)|$n|$hash"
}
function Out-Tree([string]$dir, [string]$rel) {
    foreach ($c in @(Get-ChildItem -LiteralPath $dir -Force)) {
        $r = if ($rel) { "$rel/$($c.Name)" } else { $c.Name }
        if (Test-Link $c) {
            $real = Resolve-Real $c.FullName
            if (-not $real) { Out-Line "N|$(ConvertTo-B64 "skipped $r (a broken link)")" }
            elseif (-not (Test-Inside $real)) { Fail "'$r' is a link that leaves the build folder: nothing is copied" }
            elseif (Test-Path -LiteralPath $real -PathType Container) { Out-Line "N|$(ConvertTo-B64 "not followed: $r (a link to a folder of the build folder)")" }
            else { Out-File-Entry $r $real }
        } elseif ($c.PSIsContainer) { Out-Line "D|$(ConvertTo-B64 $r)"; Out-Tree $c.FullName $r }
        else { Out-File-Entry $r $c.FullName }
    }
}

# run\<id> of this worktree: the folder it ran in, '' when it never got one
function Get-RunFolder($dir) {
    try { $j = Get-Content -Raw -LiteralPath "$($dir.FullName)\job.json" | ConvertFrom-Json } catch { return '' }
    if ("$($j.worktree)" -cne $Worktree) { return '' }
    if ("$($j.checkout)" -ne 'per-run') { return $Worktree }
    $hit = Select-String -LiteralPath "$($dir.FullName)\log" -Pattern '^remote: per-run folder (.+@\d+)\s*$' -List -ErrorAction SilentlyContinue
    if ($hit) { $hit.Matches[0].Groups[1].Value } else { '' }
}

switch ($Action) {
    'find' {
        $runs = @(Get-ChildItem -LiteralPath "$Root\run" -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
        $newer = @()
        foreach ($d in $runs) {
            $folder = Get-RunFolder $d
            $done = Test-Path -LiteralPath "$($d.FullName)\exit"
            # (-RunId names the run; else the newest that ended on its own, not by the infrastructure)
            $take = if ($RunId) { $d.Name -ceq $RunId } else { $done -and -not (Test-Path -LiteralPath "$($d.FullName)\infra") }
            if ($take) {
                if ($RunId -and -not $done) { Fail "run $RunId has not finished" }
                if (-not $folder) { if ($RunId) { Fail "run $RunId is not a run of this worktree that had a build folder" } else { continue } }
                $later = @($newer | Where-Object { $_.Folder -eq $folder } | Select-Object -Last 1)
                Out-Line "RUN|$($d.Name)|$(ConvertTo-B64 $folder)|$(if ($later.Count) { $later[0].Id })"
                break
            }
            if ($folder) { $newer += @{ Id = $d.Name; Folder = $folder } }
        }
    }
    { $_ -in 'list', 'read' } {
        if (($Folder -cne $Worktree -and $Folder -notmatch ('^' + [regex]::Escape($Worktree) + '@\d+$')) -or $Folder -match '[\\/]' -or $Folder -match '^[. ]+$') { Fail "'$Folder' is not a folder of this worktree" }
        $wt = Get-Item -LiteralPath "$Root\wt\$Folder" -Force -ErrorAction SilentlyContinue
        if (-not $wt -or -not $wt.PSIsContainer -or (Test-Link $wt)) { Fail 'the build folder was cleaned already' }
        $script:base = Resolve-Real $wt.FullName
        if (-not $script:base) { Fail 'the build folder cannot be read' }
        # another controller with the same worktree path shares the folder's name: its files are not this one's (a marker with only a computer name is ours)
        $mark = @(Get-ChildItem -LiteralPath $script:base -Force -File -Filter '.*-owner' | Sort-Object LastWriteTimeUtc | Select-Object -Last 1)
        $who = ''
        if ($mark.Count) { foreach ($l in @(Get-Content -LiteralPath $mark[0].FullName)) { if ($l -match '^controller=(.*)$') { $who = $Matches[1].Trim() } } }
        if ($who -and $who -ne $Controller -and $who -ne ($Controller -split '/')[0]) { Fail "the build folder $Folder was last used by another controller ($who): if your run is on another machine, name it with -Machine" }
        $path = ConvertFrom-B64 $PathB64
        if ($Action -eq 'list') {
            $real = Get-Inside $path
            if (-not $real) { Fail "'$path' is not in the build folder $Folder" }
            if (Test-Path -LiteralPath $real -PathType Container) { Out-Line 'KIND|dir'; Out-Tree $real '' }
            else { Out-Line 'KIND|file'; Out-File-Entry '' $real }
        } else {
            $n = 0
            foreach ($line in @((ConvertFrom-B64 $ItemsB64) -split "`n" | Where-Object { $_ })) {
                $rb, $offset, $length = $line -split '\|'
                $rel = ConvertFrom-B64 $rb
                $real = Get-Inside $(if ($rel) { "$path/$rel" } else { $path })
                if (-not $real) { Fail "'$rel' is gone: it changed while it was copied" }
                $buf = New-Object byte[] ([int]$length); $got = 0
                $fs = Open-Shared $real
                try {
                    [void]$fs.Seek([long]$offset, 'Begin')
                    while ($got -lt $buf.Length) { $r = $fs.Read($buf, $got, $buf.Length - $got); if ($r -le 0) { break }; $got += $r }
                } finally { $fs.Dispose() }
                Out-Line "C|$n|$([Convert]::ToBase64String($buf, 0, $got))"
                $n++
            }
        }
    }
    default { Fail "unknown action '$Action'" }
}
Out-Line 'RC-OK'
