# clean.ps1 -- the part of `mq clean` and `mq tool` that runs ON a Windows worker (PowerShell 5.1). lib/clean.ps1 sends a prelude, the functions
# of agent.ps1 named below (the locks and the worktree delete, the same as the prune's) and this text. docs/clean.md.
# agent.ps1 functions: Read-Small Get-StartTicks Test-SameStart Get-PidInfo Test-Alive Add-MqSize Get-FreeBytes Lock-Dir Remove-Worktree
#
# It decides nothing about age or size (lib/clean.ps1 does): it lists what is under the build root and deletes what it is told to, after checking every
# rule that protects a folder again. Vars: Action, Root, Leased (folder names a controller lease holds, comma apart), ItemsB64, BudgetSec,
# Manager, Name (tool-add).
#   scan / tools : `NOW|<unix s>`, `FREE|<bytes>`, one `E|kind|<b64 name>|bytes|last-use unix s|state|<b64 extra>` per thing. Changes nothing.
#   delete       : ItemsB64 = lines `kind|<b64 name>|last-use`; answers `D|kind|<b64 name>|result` per line.
#   tool-add     : installs Manager's package Name and records it in <root>\tools\<manager>.<name> (`bin=<program>` lines; its write time = last use).
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$clock = [Diagnostics.Stopwatch]::StartNew()
try { (Get-Process -Id $PID).PriorityClass = [Diagnostics.ProcessPriorityClass]::BelowNormal } catch { }
if ($TestCleanPriorityFile) { [IO.File]::WriteAllText($TestCleanPriorityFile, "$((Get-Process -Id $PID).PriorityClass)") }      # test hook
foreach ($pa in @("$PathAppend" -split ';' | Where-Object { $_ })) { $env:PATH += ';' + [Environment]::ExpandEnvironmentVariables(($pa -replace '^~(?=[\\/])', $env:USERPROFILE)) }
if ($JobTestPathFront) { $env:PATH = "$JobTestPathFront;$env:PATH" }      # test hook: stubs of winget, cargo, npm
$me = "$PID $(Get-StartTicks $PID)"

function Out-Line([string]$s) { [Console]::Out.WriteLine($s) }
function ConvertTo-B64([string]$s) { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($s)) }
function ConvertFrom-B64([string]$s) { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s)) }
function ConvertTo-Unix([datetime]$utc) { [DateTimeOffset]::new($utc).ToUnixTimeSeconds() }
function Test-Link($item) { [bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint) }

# Why nothing under $root may be touched, '' when it may.
function Get-RootRefusal([string]$root) {
    if (-not "$root".Trim()) { return 'it is empty' }
    if ($root -notmatch '^([A-Za-z]:[\\/]|\\\\)') { return 'it is not an absolute path' }
    try { $r = [IO.Path]::GetFullPath($root).TrimEnd('\') } catch { return 'it is not a path' }
    if ($r -match '^[A-Za-z]:$' -or $r -match '^\\\\[^\\]+(\\[^\\]+)?$') { return 'it is a drive or share root' }
    if ("$env:USERPROFILE\".StartsWith("$r\", [StringComparison]::OrdinalIgnoreCase)) { return 'it is a home folder or holds one' }
    if ([IO.Path]::GetDirectoryName($r) -eq [IO.Path]::GetDirectoryName($env:USERPROFILE)) { return 'it is a folder directly under the users folder' }
    foreach ($s in $env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData) {
        if ($s -and "$r\".StartsWith($s.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { return 'it is a system folder' }
    }
    $i = Get-Item -LiteralPath $r -Force -ErrorAction SilentlyContinue
    if ($i -and (Test-Link $i)) { return 'it is a junction or symlink' }
    ''
}

# @(bytes, newest write time in unix s) of a file or a folder tree, never through a junction or symlink (their targets are not ours).
function Measure-Entry([string]$path) {
    if (-not ('MqScan' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
public static class MqScan {
    static long Unix(DateTime t) { return (long)(t - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalSeconds; }
    public static long[] Walk(string root) {
        FileInfo f = new FileInfo(root);
        if (f.Exists) return new long[] { f.Length, Unix(f.LastWriteTimeUtc) };
        long bytes = 0; DateTime newest = Directory.GetLastWriteTimeUtc(root);
        Stack<string> stack = new Stack<string>(); stack.Push(root);
        while (stack.Count > 0) {
            try {
                foreach (FileSystemInfo fi in new DirectoryInfo(stack.Pop()).EnumerateFileSystemInfos()) {
                    if ((fi.Attributes & FileAttributes.ReparsePoint) != 0) continue;
                    if (fi.LastWriteTimeUtc > newest) newest = fi.LastWriteTimeUtc;
                    if ((fi.Attributes & FileAttributes.Directory) != 0) stack.Push(fi.FullName);
                    else bytes += ((FileInfo)fi).Length;
                }
            } catch (Exception) { }
        }
        return new long[] { bytes, Unix(newest) };
    }
}
'@
    }
    , [MqScan]::Walk($path)
}

# The entries of <root>\<sub>; none when <sub> itself is a junction or symlink.
function Get-Entries([string]$sub) {
    $d = Get-Item -LiteralPath "$Root\$sub" -Force -ErrorAction SilentlyContinue
    if (-not $d -or (Test-Link $d)) { return @() }
    @(Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue)
}

# tmp\ and cache\ are only cleaned where a run made this a build root (its repo.git): a `Root` set to some other folder keeps them.
function Test-BuildRoot { Test-Path -LiteralPath "$Root\repo.git\HEAD" -PathType Leaf }
# The folder names a live lock or a controller lease holds (a per-run folder `<name>@<n>` is held with `<name>` too: see Test-Locked).
function Get-LockedNames {
    $l = @{}
    foreach ($n in @("$Leased" -split ',' | Where-Object { $_ })) { $l[$n] = 1 }
    foreach ($d in Get-Entries 'lock') { if ($d.Name -notlike '*.stale.*' -and (Test-Alive (Read-Small "$($d.FullName)\pid"))) { $l[$d.Name] = 1 } }
    $l
}
function Test-Locked([hashtable]$locked, [string]$name) { $locked.ContainsKey($name) -or $locked.ContainsKey(($name -replace '@\d+$', '')) }

function Get-LastUse($dir) {
    $idx = "$($dir.FullName)\.git\index"
    if (Test-Path -LiteralPath $idx) { ConvertTo-Unix (Get-Item -LiteralPath $idx -Force).LastWriteTimeUtc } else { ConvertTo-Unix $dir.LastWriteTimeUtc }
}

function Write-Entry([string]$kind, [string]$name, [long]$bytes, [long]$used, [string]$state = '', [string]$extra = '') {
    Out-Line "E|$kind|$(ConvertTo-B64 $name)|$bytes|$used|$state|$(ConvertTo-B64 $extra)"
}
function Write-ToolEntries { foreach ($f in Get-Entries 'tools') { if (-not $f.PSIsContainer -and $f.Name -match '^(brew|winget|cargo|npm)\.') { Write-Entry 'tool' $f.Name 0 (ConvertTo-Unix $f.LastWriteTimeUtc) } } }

function Invoke-Scan {
    $locked = Get-LockedNames
    foreach ($d in Get-Entries 'wt') {
        if ($d.Name -like '.trash-*') { Write-Entry 'trash' $d.Name (Measure-Entry $d.FullName)[0] 0; continue }
        if (-not $d.PSIsContainer) { continue }
        if (Test-Link $d) { Write-Entry 'wt' $d.Name 0 (ConvertTo-Unix $d.LastWriteTimeUtc) 'link'; continue }
        # the owner marker of whatever prefix (the newest: the runner writes it after every checkout)
        $mk = Get-ChildItem -LiteralPath $d.FullName -File -Force -Filter '.*-owner' -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
        $text = if ($mk) { Read-Small $mk.FullName } else { '' }
        Write-Entry 'wt' $d.Name (Measure-Entry $d.FullName)[0] (Get-LastUse $d) $(if (Test-Locked $locked $d.Name) { 'locked' }) $text
    }
    $ours = Test-BuildRoot
    foreach ($sub in @(if ($ours) { 'tmp' }) + 'run') {
        foreach ($d in Get-Entries $sub) {
            if (Test-Link $d) { Write-Entry $sub $d.Name 0 (ConvertTo-Unix $d.LastWriteTimeUtc) 'link'; continue }
            $m = Measure-Entry $d.FullName
            Write-Entry $sub $d.Name $m[0] $m[1] $(if ($sub -eq 'run' -and (Test-Alive (Read-Small "$($d.FullName)\pid"))) { 'locked' })
        }
    }
    foreach ($d in @(if ($ours) { Get-Entries 'cache' })) {
        if ($d.Name -notin 'npm', 'pip', 'go-build', 'go-mod', 'uv', 'bun' -or -not $d.PSIsContainer) { continue }
        if (Test-Link $d) { Write-Entry 'cache' $d.Name 0 (ConvertTo-Unix $d.LastWriteTimeUtc) 'link'; continue }
        $m = Measure-Entry $d.FullName
        Write-Entry 'cache' $d.Name $m[0] $m[1]
    }
    Write-ToolEntries
}

# Deletes a folder or file of ours: renamed into wt\.trash-* first (it fails when something inside is open: skipped whole), then removed.
# `rd /s` removes a junction inside it without going through it.
function Move-ToTrash([string]$path) {
    New-Item -ItemType Directory -Force "$Root\wt" | Out-Null
    $trash = "$Root\wt\.trash-" + [Guid]::NewGuid().ToString('N')
    try { [IO.Directory]::Move($path, $trash) } catch { return $null }
    $trash
}
function Remove-Trash([string]$trash) {
    if (Test-Path -LiteralPath $trash -PathType Leaf) { Remove-Item -LiteralPath $trash -Force -ErrorAction SilentlyContinue }
    else { & cmd.exe /c rd /s /q "`"$trash`"" | Out-Null }      # (no 2>&1: under 'Stop' its first error line throws and ends rd there)
    if (Test-Path -LiteralPath $trash) { throw "not all of it could be deleted: $trash" }      # (rd exits 0 whatever it left)
}

# Runs $work while every slot of the machine is held, so no job runs and none starts: 'busy' when one runs or a lease is held.
function Invoke-WhileIdle([scriptblock]$work) {
    if ("$Leased") { return 'busy' }
    New-Item -ItemType Directory -Force "$Root\slot", "$Root\lock" | Out-Null
    $held = @()
    try {
        # (all 64 whatever MaxJobs this controller has: a controller with more must not start a job meanwhile)
        for ($i = 1; $i -le 64; $i++) { if (Lock-Dir "$Root\slot\$i") { $held += "$Root\slot\$i" } else { return 'busy' } }
        foreach ($d in @(Get-Entries 'lock') + @(Get-Entries 'slot')) {
            if ($held -notcontains $d.FullName -and $d.Name -notlike '*.stale.*' -and (Test-Alive (Read-Small "$($d.FullName)\pid"))) { return 'busy' }
        }
        & $work
    } finally { foreach ($h in $held) { if ((Read-Small "$h\pid") -eq $me) { Remove-Item -Recurse -Force $h -ErrorAction SilentlyContinue } } }
}

# ---- tools ----
function Invoke-Tool([string]$exe, [string[]]$a) {
    $ErrorActionPreference = 'Continue'      # (a tool that writes to stderr is not an error)
    $out = @(& $exe @a 2>&1)
    @{ Code = $LASTEXITCODE; Out = @($out | ForEach-Object { "$_" }); StdOut = @($out | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) }
}
function Get-ManagerPath([string]$manager) {
    if ($manager -notin 'winget', 'cargo', 'npm') { throw "$manager does not run on Windows" }
    $c = Get-Command $manager -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $c) { throw "$manager was not found on this machine" }
    $c.Source
}
# $true or $false; throws when the manager cannot say: an error read as "not installed" would record, or forget, a tool of the user's.
function Test-Installed([string]$manager, [string]$exe, [string]$name) {
    if ($manager -eq 'winget') {
        $r = Invoke-Tool $exe @('list', '--exact', '--id', $name, '--accept-source-agreements', '--disable-interactivity')
        if ($r.Code -eq 0) { return $true }
        if ($r.Code -eq -1978335212) { return $false }      # 0x8A150014: no package found
    } elseif ($manager -eq 'npm') {
        $r = Invoke-Tool $exe @('ls', '-g', '--depth=0', '--json')
        $j = $null; try { $j = ($r.StdOut -join "`n") | ConvertFrom-Json } catch { }
        if ($j -and -not $j.error) { return [bool]($j.dependencies -and $j.dependencies.PSObject.Properties[$name]) }
    } else {
        $r = Invoke-Tool $exe @('install', '--list')
        if ($r.Code -eq 0) { return [bool](@($r.Out) -match "^$([regex]::Escape($name)) v") }
    }
    throw "$manager could not say whether $name is installed (exit $($r.Code))"
}
# The program names on PATH (the machine's and the user's as they are now: an installer changes them, not this process's).
function Get-Programs {
    $dirs = @($env:PATH, [Environment]::GetEnvironmentVariable('PATH', 'Machine'), [Environment]::GetEnvironmentVariable('PATH', 'User')) -join ';' -split ';' | Where-Object { $_ } | Select-Object -Unique
    foreach ($d in $dirs) { Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in '.exe', '.cmd', '.bat' } | ForEach-Object { $_.BaseName } }
}
function Add-Tool([string]$manager, [string]$name) {
    $exe = Get-ManagerPath $manager
    $file = "$Root\tools\$manager.$($name.Replace('/', '~'))"
    if (Test-Installed $manager $exe $name) {
        if (-not (Test-Path -LiteralPath $file)) { Out-Line 'RC-OK present'; return }
        (Get-Item -LiteralPath $file).LastWriteTimeUtc = [DateTime]::UtcNow
        Out-Line 'RC-OK renewed'; return
    }
    $before = @(Get-Programs)
    $a = switch ($manager) {
        'winget' { @('install', '--exact', '--id', $name, '--silent', '--disable-interactivity', '--accept-package-agreements', '--accept-source-agreements') }
        'cargo' { @('install', $name) }
        'npm' { @('install', '-g', $name) }
    }
    $r = Invoke-Tool $exe $a
    if ($r.Code -ne 0 -or -not (Test-Installed $manager $exe $name)) { Out-Line "RC-FAIL $manager could not install $name (exit $($r.Code)): $(@($r.Out | Where-Object { $_.Trim() } | Select-Object -Last 3) -join ' / ')"; exit 3 }
    $bins = @(Get-Programs | Where-Object { $before -notcontains $_ } | Select-Object -Unique)
    if (-not $bins.Count) { $bins = @(($name -split '[./]')[-1]) }
    New-Item -ItemType Directory -Force "$Root\tools" | Out-Null
    [IO.File]::WriteAllLines($file, [string[]]@($bins | ForEach-Object { "bin=$_" }))
    Out-Line 'RC-OK installed'
}
# 'deleted', 'gone' (not installed any more: only the record goes) or 'failed'. winget, cargo and npm handle what they installed for a package themselves.
function Remove-Tool([string]$file) {
    $leaf = Split-Path $file -Leaf
    $manager, $name = $leaf -split '\.', 2
    $name = "$name".Replace('~', '/')
    if ($name -notmatch '^(@[a-z0-9][a-z0-9._-]*/[a-z0-9][a-z0-9._-]*|[A-Za-z0-9][A-Za-z0-9._+@-]{0,127})\z') { return 'refused' }
    $exe = Get-ManagerPath $manager
    $res = 'gone'
    if (Test-Installed $manager $exe $name) {
        $a = switch ($manager) {
            'winget' { @('uninstall', '--exact', '--id', $name, '--silent', '--disable-interactivity', '--accept-source-agreements') }
            'cargo' { @('uninstall', $name) }
            'npm' { @('uninstall', '-g', $name) }
        }
        [void](Invoke-Tool $exe $a)
        if (Test-Installed $manager $exe $name) { return 'failed' }
        $res = 'deleted'
    }
    Remove-Item -LiteralPath $file -Force
    $res
}

# ---- delete ----
# Deletes one listed thing after checking again what protects it: 'deleted', 'gone', 'locked', 'busy', 'changed' (used since the scan), 'refused' or 'failed'.
function Remove-Listed([string]$kind, [string]$name, [long]$seen) {
    if (-not $name -or $name -in '.', '..' -or $name -match '[\\/:]') { return 'refused' }
    $sub = @{ wt = 'wt'; trash = 'wt'; tmp = 'tmp'; run = 'run'; cache = 'cache'; tool = 'tools' }[$kind]
    if (-not $sub) { return 'refused' }
    if ($kind -in 'tmp', 'cache' -and -not (Test-BuildRoot)) { return 'refused' }
    if ($kind -eq 'run' -and $name -cnotmatch '^\d{8}-\d{6}-([0-9a-f]{4}|[0-9a-f]{8})\z') { return 'refused' }
    $item = @(Get-Entries $sub | Where-Object { $_.Name -ceq $name })[0]
    if (-not $item) { return 'gone' }
    if (Test-Link $item) { return 'refused' }
    $path = $item.FullName
    switch ($kind) {
        'trash' { if ($name -notlike '.trash-*') { return 'refused' }; Remove-Trash $path; return 'deleted' }
        'wt' {
            if (Test-Locked (Get-LockedNames) $name) { return 'locked' }
            if (-not (Get-ChildItem -LiteralPath $path -File -Force -Filter '.*-owner' -ErrorAction SilentlyContinue)) { return 'refused' }
            if ((Get-LastUse $item) -ne $seen) { return 'changed' }
            return (Remove-Worktree $name)
        }
        'tool' {
            if ((ConvertTo-Unix $item.LastWriteTimeUtc) -ne $seen) { return 'changed' }
            return (Invoke-WhileIdle { Remove-Tool $path })
        }
        'run' { if (Test-Alive (Read-Small "$path\pid")) { return 'locked' } }
        'cache' {
            if ($name -notin 'npm', 'pip', 'go-build', 'go-mod', 'uv', 'bun') { return 'refused' }
            # (renamed while every slot is held, deleted after: a job that starts then finds no cache and makes a new one)
            $script:trash = $null
            $res = Invoke-WhileIdle { $script:trash = Move-ToTrash $path; if ($script:trash) { 'deleted' } else { 'failed' } }
            if ($script:trash) { Remove-Trash $script:trash }
            return $res
        }
    }
    if ((Measure-Entry $path)[1] -gt $seen) { return 'changed' }
    $t = Move-ToTrash $path
    if (-not $t) { return 'failed' }
    Remove-Trash $t
    'deleted'
}

$why = Get-RootRefusal $Root
if ($why) { Out-Line "RC-FAIL build root '$Root' is refused: $why"; exit 3 }
$Root = [IO.Path]::GetFullPath($Root).TrimEnd('\')
switch ($Action) {
    { $_ -in 'scan', 'tools' } {
        Out-Line "NOW|$(ConvertTo-Unix ([DateTime]::UtcNow))"
        Out-Line "FREE|$(Get-FreeBytes $Root)"
        if ($Action -eq 'scan') { Invoke-Scan } else { Write-ToolEntries }
    }
    'delete' {
        # test hook: wait for a file before the first delete (a run may start meanwhile)
        if ($TestCleanWaitFile) {
            [IO.File]::WriteAllText("$TestCleanWaitFile.waiting", 'waiting')
            for ($i = 0; $i -lt 600 -and -not (Test-Path $TestCleanWaitFile); $i++) { Start-Sleep -Milliseconds 100 }
        }
        foreach ($line in @((ConvertFrom-B64 $ItemsB64) -split "`n" | Where-Object { $_ })) {
            $kind, $nb, $seen = $line -split '\|'
            # (no new delete once the time of this call is used up: the next run takes the rest)
            $res = if ($clock.Elapsed.TotalSeconds -ge [int]$BudgetSec) { 'later' } else { try { @(Remove-Listed $kind (ConvertFrom-B64 $nb) ([long]$seen))[-1] } catch { "failed: $($_.Exception.Message -replace '[\r\n|]+', ' ')" } }
            Out-Line "D|$kind|$nb|$res"
        }
        Out-Line "FREE|$(Get-FreeBytes $Root)"
    }
    'tool-add' { try { Add-Tool $Manager $Name } catch { Out-Line "RC-FAIL $($_.Exception.Message -replace '[\r\n]+', ' ')"; exit 3 }; return }
    default { Out-Line "RC-FAIL unknown action '$Action'"; exit 3 }
}
Out-Line 'RC-OK'
