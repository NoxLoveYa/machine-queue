# Git LFS objects in the sync (docs/transport/sync.md, "Git LFS"): a push sends the pointer files alone, so before a run starts the objects its sync
# commits name go to the store of the machine's repo.git, only those it lacks. The worker's part is remote/lfs.ps1 / lfs.sh.
# Dot-source this file; it defines functions only and needs remote-lib.ps1.

$script:LfsBatch = 1000      # the most object ids one call asks about (the call stays about the size of a `start` that carries the runner)

# The objects the sync commits need: oid -> @{ Path (from the worktree's top); File (in the local LFS store) }. $items = the sync's repositories (Dir, Rel, Commit).
# A repository whose .gitattributes never say filter=lfs costs one `git grep` and adds nothing. Throws when git lfs cannot list the files.
function Get-LfsObjects([object[]]$items) {
    $objects = [ordered]@{}
    foreach ($it in $items) {
        git -C $it.Dir grep -q -F -e 'filter=lfs' $it.Commit -- '*.gitattributes' 2>$null
        if ($LASTEXITCODE -ne 0) { continue }
        $where = $(if ($it.Rel) { " in submodule '$($it.Rel)'" })
        $store = @(git -C $it.Dir lfs env 2>$null) | Where-Object { "$_" -like 'LocalMediaDir=*' } | Select-Object -First 1
        if (-not $store) { throw "this repository uses Git LFS$where, and 'git lfs' does not run here: install git-lfs" }
        $store = "$store".Substring('LocalMediaDir='.Length)
        # what the committed .lfsconfig leaves out, the worker's checkout leaves as pointers: not needed there
        $list = @('-C', $it.Dir, 'lfs', 'ls-files', '-l')
        foreach ($f in @(@('-I', 'lfs.fetchinclude'), @('-X', 'lfs.fetchexclude'))) {
            $v = "$(git -C $it.Dir config --blob "$($it.Commit):.lfsconfig" $f[1] 2>$null)"
            if ($v) { $list += $f[0], $v }
        }
        $lines = @(git @list $it.Commit)
        if ($LASTEXITCODE -ne 0) { throw "git lfs ls-files failed$where" }
        foreach ($l in $lines) {
            if ("$l" -notmatch '^([0-9a-f]{64}) [*-] (.+)$') { continue }
            $oid = $Matches[1]; $path = $(if ($it.Rel) { "$($it.Rel)/$($Matches[2])" } else { $Matches[2] })
            if (-not $objects.Contains($oid)) { $objects[$oid] = @{ Path = $path; File = [IO.Path]::Combine($store, $oid.Substring(0, 2), $oid.Substring(2, 2), $oid) } }
        }
    }
    $objects
}

# One call of the worker's script: it takes in what an earlier transfer of $token left, then says which of $oids its store lacks.
# @{ Ok; Missing; HasLfs; Why }. A call that did not get through is made again (the script is idempotent).
function Invoke-LfsCall($m, [string]$token, [string[]]$oids, [int]$timeoutSec) {
    # test hook (test/remote-local-lfs.test.ps1), as Invoke-Agent's: the action `lfs` does not reach the worker
    if ($env:MQ_TEST_NET_DOWN_ACTIONS -and @($env:MQ_TEST_NET_DOWN_ACTIONS -split ',' | Where-Object { $_ -eq 'lfs' }).Count) { return @{ Ok = $false; Why = 'test hook: the network is down for this action' } }
    $win = $m.Os -eq 'windows'
    $vars = [ordered]@{ Root = $m.Root; Token = $token; Oids = ($oids -join ' ') }
    $pa = @(@($m.PathAppend) | Where-Object { $_ })
    if ($pa.Count) { $vars['PathAppend'] = $pa -join $(if ($win) { ';' } else { ':' }) }
    $text = (New-Prelude $m.Os $vars) + [IO.File]::ReadAllText((Join-Path $script:RemoteDir $(if ($win) { 'lfs.ps1' } else { 'lfs.sh' })))
    if (-not $win) { $text = $text.Replace("`r`n", "`n") + "`n# end`n" }
    for ($try = 1; ; $try++) {
        $r = Invoke-RemoteText $m $text $timeoutSec
        if ($r.Code -ne 255 -or $try -ge 3) { break }
        Start-Sleep -Seconds 3
    }
    if ($r.Code -ne 0 -or $r.Out -notmatch '(?m)^RC-OK') { return @{ Ok = $false; Why = "exit $($r.Code) $($r.Out.Trim()) $($r.Err.Trim())" } }
    @{ Ok = $true; Missing = @([regex]::Matches($r.Out, '(?m)^M\|([0-9a-f]{64})\s*$') | ForEach-Object { $_.Groups[1].Value }); HasLfs = ($r.Out -match '(?m)^LFS\|yes') }
}
function Get-LfsMissing($m, [string]$token, [string[]]$oids, [int]$timeoutSec) {
    $missing = @(); $has = $true
    for ($i = 0; $i -lt $oids.Count; $i += $script:LfsBatch) {
        $r = Invoke-LfsCall $m $token @($oids[$i..([Math]::Min($i + $script:LfsBatch, $oids.Count) - 1)]) $timeoutSec
        if (-not $r.Ok) { return $r }
        $missing += $r.Missing; $has = $has -and $r.HasLfs
    }
    @{ Ok = $true; Missing = $missing; HasLfs = $has }
}

# A ustar header (512 bytes) of a plain file.
function New-TarHeader([string]$name, [long]$size) {
    if ($size -ge 8GB) { throw "the LFS object $name is 8 GB or more: too large to send" }
    $h = New-Object byte[] 512
    $put = { param([string]$text, [int]$at) [void][Text.Encoding]::ASCII.GetBytes($text, 0, $text.Length, $h, $at) }
    & $put $name 0; & $put '0000644' 100; & $put '0000000' 108; & $put '0000000' 116
    & $put ([Convert]::ToString($size, 8).PadLeft(11, '0')) 124
    & $put ([Convert]::ToString([DateTimeOffset]::UtcNow.ToUnixTimeSeconds(), 8).PadLeft(11, '0')) 136
    & $put '        ' 148; & $put '0' 156; & $put "ustar`0" 257; & $put '00' 263
    $sum = 0; foreach ($b in $h) { $sum += $b }
    & $put ([Convert]::ToString($sum, 8).PadLeft(6, '0') + "`0 ") 148
    , $h
}

# Streams the files as one tar into `tar -xf -` in $dir on the machine, over the same ssh program and options as the push (a native program on both ends:
# no shell or PowerShell touches the bytes). $files = @{ Oid; File }. The whole transfer ends after $timeoutSec. @{ Code; Err }.
function Send-LfsTar($m, [string]$dir, [object[]]$files, [int]$timeoutSec) {
    if ($m.Transport -eq 'local') { $exe = "$env:SystemRoot\System32\tar.exe"; $line = "-xf - -C `"$dir`"" }
    else {
        $exe = $(if ($m.Ssh) { $m.Ssh } else { 'ssh' })
        if ($m.Os -eq 'windows') {
            $d = $dir.Replace('\', '/'); if ($d -notmatch '^[A-Za-z0-9_./:~-]+$') { $d = "\`"$d\`"" }
        } else {
            $d = $(if ($dir.StartsWith('~/')) { $dir.Substring(2) } else { $dir }); if ($d -notmatch '^[A-Za-z0-9_./-]+$') { $d = QSh $d }
        }
        $line = "$script:SshOptions $($m.Alias) `"tar -xf - -C $d`""
    }
    $psi = New-Object Diagnostics.ProcessStartInfo $exe, $line
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = New-Object Diagnostics.Process; $p.StartInfo = $psi
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { Start-ProcessPlainStdin $p -Strict } catch { return @{ Code = 255; Err = $_.Exception.Message } }
    $outTask = $p.StandardOutput.ReadToEndAsync(); $errTask = $p.StandardError.ReadToEndAsync()
    $left = { [int][Math]::Max(0, $timeoutSec * 1000 - $sw.ElapsedMilliseconds) }
    $why = ''
    try {
        $to = $p.StandardInput.BaseStream
        $write = { param([byte[]]$b, [int]$n) if (-not $to.WriteAsync($b, 0, $n).Wait((& $left))) { throw "timed out after $timeoutSec s" } }
        $buf = New-Object byte[] 1MB; $zero = New-Object byte[] 1024
        foreach ($f in $files) {
            $fs = [IO.File]::OpenRead($f.File)
            try {
                & $write (New-TarHeader $f.Oid $fs.Length) 512
                while (($n = $fs.Read($buf, 0, $buf.Length)) -gt 0) { & $write $buf $n }
                & $write $zero ([int]((512 - $fs.Length % 512) % 512))
            } finally { $fs.Dispose() }
        }
        & $write $zero 1024      # the end of the archive
        $p.StandardInput.Close()
    } catch { $why = $_.Exception.GetBaseException().Message }
    if ($why -like 'timed out*' -or -not $p.WaitForExit((& $left))) {
        try { & taskkill.exe /PID $p.Id /T /F | Out-Null } catch { }
        try { $p.Kill() } catch { }
        return @{ Code = 124; Err = "timed out after $timeoutSec s" }
    }
    $err = ''; try { if ($errTask.Wait(5000)) { $err = ($errTask.Result -replace '(?m)^\*\*.*$', '').Trim() }; [void]$outTask.Wait(1000) } catch { }
    $code = $p.ExitCode
    if ($why -and -not $code) { $code = 255 }
    @{ Code = $code; Err = $(if ($err) { $err } else { $why }) }
}

# Makes the machine's store hold $objects (Get-LfsObjects), before anything is started there. Returns @{ Refusal = '...' } (objects that are on neither
# computer: this command's own fault), @{ Why = '...' } (this machine does not take the job) or @{} (all there).
function Sync-LfsObjects($m, [System.Collections.IDictionary]$objects) {
    $token = [Guid]::NewGuid().ToString('N')
    $r = Get-LfsMissing $m $token @($objects.Keys) 120
    if (-not $r.Ok) { return @{ Why = "cannot ask which Git LFS objects it has ($($r.Why))" } }
    if (-not $r.HasLfs) { return @{ Why = 'git-lfs is not installed there, and this repository needs it' } }
    $missing = @($r.Missing)
    if (-not $missing.Count) { return @{} }
    $gone = @($missing | Where-Object { -not [IO.File]::Exists($objects[$_].File) })
    if ($gone.Count) {
        $names = @($gone | Select-Object -First 5 | ForEach-Object { "  $($objects[$_].Path)" })
        if ($gone.Count -gt 5) { $names += "  and $($gone.Count - 5) more" }
        return @{ Refusal = "not syncing: $($gone.Count) Git LFS object(s) are neither on this computer (never pulled) nor on $($m.Name):`n$($names -join "`n")`n  run 'git lfs pull' (in a submodule too, when the path is in one), then run again" }
    }
    $repo = Join-RemotePath $m 'repo.git'
    $dir = $repo + $(if ($m.Os -eq 'windows') { "\lfs\incoming\$token" } else { "/lfs/incoming/$token" })
    $base = if ("$env:MQ_PUSH_LIMIT_SECONDS" -match '^\d+$') { [int]$env:MQ_PUSH_LIMIT_SECONDS } else { 300 }
    for ($try = 1; $try -le 3; $try++) {
        $files = @($missing | ForEach-Object { @{ Oid = $_; File = $objects[$_].File } })
        $bytes = [long]0; foreach ($f in $files) { $bytes += (New-Object IO.FileInfo $f.File).Length }
        Write-Host ("remote: {0}: sending {1} Git LFS object(s), {2:N1} MB" -f $m.Name, $files.Count, ($bytes / 1MB))
        # (the push's bound, and a second for every MB on top: a large asset on a slow link is not cut off)
        $s = Send-LfsTar $m $dir $files ($base + [int]($bytes / 1MB))
        if ($s.Code -ne 0) { Write-Host "remote: sending Git LFS objects to $($m.Name) failed (exit $($s.Code); try $try of 3) $($s.Err)" }
        # (also after a failed transfer: the objects that arrived whole are kept, the next try sends the rest)
        $r = Get-LfsMissing $m $token $missing ([Math]::Min(1800, 120 + [int]($bytes / 20MB)))
        if ($r.Ok) { $missing = @($r.Missing); if (-not $missing.Count) { return @{} } }
        if ($try -lt 3) { Start-Sleep -Seconds 3 }
    }
    @{ Why = "$($missing.Count) Git LFS object(s) did not arrive whole" }
}
