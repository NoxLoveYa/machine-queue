# lfs.ps1 -- the part of the sync's Git LFS step that runs ON a Windows worker (PowerShell 5.1). lib/remote-lfs.ps1 sends a prelude and this text.
# Vars: Root, Token (this sync's folder under repo.git\lfs\incoming, where its transfer unpacks), Oids (space apart), PathAppend.
# First it moves every unpacked file whose SHA-256 is its name into the store (a rename: an object is there whole or not at all), then answers
# `M|<oid>` for each asked one the store lacks and `LFS|yes|no` (git-lfs runs here). An asked object that is there is stamped now: the prune drops
# the ones nobody asked for in 14 days (docs/clean.md).
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
function Out-Line([string]$s) { [Console]::Out.WriteLine($s) }
foreach ($pa in @("$PathAppend" -split ';' | Where-Object { $_ })) { $env:PATH += ';' + [Environment]::ExpandEnvironmentVariables(($pa -replace '^~(?=[\\/])', $env:USERPROFILE)) }
if ($Token -cnotmatch '^[0-9a-f]{32}\z') { Out-Line 'RC-FAIL bad token'; exit 3 }
$store = "$Root\repo.git\lfs\objects"
$in = "$Root\repo.git\lfs\incoming\$Token"
function Get-ObjectPath([string]$oid) { "$store\$($oid.Substring(0, 2))\$($oid.Substring(2, 2))\$oid" }

foreach ($f in @(Get-ChildItem -LiteralPath $in -File -Force -ErrorAction SilentlyContinue)) {
    if ($f.Name -cmatch '^[0-9a-f]{64}\z') {
        $sha = [Security.Cryptography.SHA256]::Create(); $fs = [IO.File]::OpenRead($f.FullName)
        try { $hash = ([BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '').ToLowerInvariant() } finally { $fs.Dispose(); $sha.Dispose() }
        if ($hash -ceq $f.Name) {
            $to = Get-ObjectPath $hash
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($to))
            try { [IO.File]::Move($f.FullName, $to) } catch { if (-not [IO.File]::Exists($to)) { throw } }      # another run was first: the same bytes
        }
    }
    Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue
}
$missing = $false
foreach ($oid in @("$Oids" -split ' ' | Where-Object { $_ })) {
    $p = Get-ObjectPath $oid
    try { [IO.File]::SetLastWriteTimeUtc($p, [DateTime]::UtcNow) } catch { }      # (stamped before it is looked for: what the prune took meanwhile reads as missing)
    if (-not [IO.File]::Exists($p)) { Out-Line "M|$oid"; $missing = $true }
}
if ($missing) { [void][IO.Directory]::CreateDirectory($in) } else { Remove-Item -LiteralPath $in -Recurse -Force -ErrorAction SilentlyContinue }
$ErrorActionPreference = 'Continue'
$v = @(& git lfs version 2>&1)
Out-Line "LFS|$(if ($LASTEXITCODE -eq 0) { 'yes' } else { 'no' })"
Out-Line 'RC-OK'
