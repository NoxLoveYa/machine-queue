# Test of `mq tool` (lib/tools.ps1) with stubs in place of winget, cargo and npm, and of `mq get` (lib/get.ps1, remote/get.ps1) against real runs of
# `mq remote`, all on this machine through the `local` transport and a build root of this run's own. Windows only; the macOS worker's scripts are covered by
# test/clean.test.sh. docs/clean.md.
#   powershell -NoProfile -File test\tool-get.test.ps1
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
foreach ($lib in 'remote-lib', 'job-lib', 'job-queue', 'job-prune', 'clean', 'tools', 'get') { . (Join-Path $repo "lib\$lib.ps1") }

$work = New-TestRoot
$root = Join-Path $work 'root'
$mhome = Join-Path $work 'machines-home'
$env:MQ_MACHINES = $mhome
$env:MQ_JOBS_DIR = Join-Path $work 'jobs'
$env:MQ_JOURNAL_DIR = Join-Path $work 'journal'
Write-TestFile (Join-Path $mhome 'config.psd1') "@{ Default = 'builder' }"
Write-TestFile (Join-Path $mhome 'machines\builder.psd1') "@{ Alias = 'builder'; Transport = 'local'; Os = 'windows'; Root = '$root'; MaxJobs = 1 }"
[void](New-Item -ItemType Directory -Force $env:MQ_JOBS_DIR, $root)

# ---- the stubs: one script plays winget, cargo and npm; a package is a file in state\, its program a .cmd beside the stubs ----
$stubs = Join-Path $work 'stubs'
[void](New-Item -ItemType Directory -Force "$stubs\state")
Write-TestFile "$stubs\stub.ps1" @'
$manager = $args[0]; $rest = @($args | Select-Object -Skip 1)
[IO.File]::AppendAllText("$PSScriptRoot\calls.txt", "$manager $($rest -join ' ')`n")
$state = "$PSScriptRoot\state\$manager."
function Get-Key($n) { $state + $n.Replace('/', '~') }
$verb = $rest[0]
# (`fail-<manager>` beside the stubs: the manager cannot list, as with a broken source or no access)
if (($verb -in 'list', 'ls' -or $rest[1] -eq '--list') -and (Test-Path "$PSScriptRoot\fail-$manager")) { if ($manager -eq 'npm') { '{ "error": { "code": "EACCES" } }' }; exit 1 }
if ($verb -eq 'ls') {
    $deps = @(Get-ChildItem "$state*" | ForEach-Object { '"' + $_.Name.Substring($manager.Length + 1).Replace('~', '/') + '": { "version": "1.0.0" }' })
    [Console]::Error.WriteLine('npm warn something on stderr')
    "{ `"name`": `"lib`", `"dependencies`": { $($deps -join ', ') } }"; exit 0
}
if ($verb -eq 'install' -and $rest[1] -eq '--list') { Get-ChildItem "$state*" | ForEach-Object { "$($_.Name.Substring($manager.Length + 1)) v1.0.0:" }; exit 0 }
$name = if ($manager -eq 'winget') { $rest[[Array]::IndexOf($rest, '--id') + 1] } else { $rest[-1] }
switch ($verb) {
    'list' { exit $(if (Test-Path (Get-Key $name)) { 0 } else { -1978335212 }) }
    'install' {
        if ($name -eq 'broken') { [Console]::Error.WriteLine('no such package'); exit 1 }
        Set-Content (Get-Key $name) 'x'; Set-Content "$PSScriptRoot\$(($name -split '/')[-1])-cli.cmd" '@exit 0'
        if ($name -eq 'half') { exit 1 }
    }
    'uninstall' {
        [IO.File]::WriteAllText("$PSScriptRoot\slots.txt", "$(@(Get-ChildItem (Join-Path (Split-Path $PSScriptRoot) 'root\slot')).Count)")
        Remove-Item (Get-Key $name)
    }
}
exit 0
'@
foreach ($m in 'winget', 'cargo', 'npm') { Write-TestFile "$stubs\$m.cmd" "@powershell -NoProfile -ExecutionPolicy Bypass -File `"%~dp0stub.ps1`" $m %*`r`n" }
$env:MQ_REMOTE_TEST_CLEAN_PATH_FRONT = $stubs

function Invoke-Out([scriptblock]$command) {
    $all = @(& $command 6>&1)
    [pscustomobject]@{ Code = [int]$all[-1]; Text = (@($all | Select-Object -SkipLast 1 | ForEach-Object { "$_" }) -join "`n") }
}
function Invoke-Tool1([string[]]$a) { Invoke-Out { Invoke-ToolMain $a } }
function Set-LastUse([string]$entry, [double]$days) { (Get-Item -LiteralPath "$root\tools\$entry").LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-$days) }

foreach ($bad in '-rf', 'a b', 'a;b', 'a&b', '..', 'x\y', '@Up/x', "a`nb", '') {
    Assert-True ((Get-ToolRefusal 'windows' 'npm' $bad) -ne '') "name '$bad' is refused"
}
Assert-Equal (Get-ToolRefusal 'windows' 'npm' '@scope/pkg') '' 'a scoped npm name is accepted'
Assert-Equal (Get-ToolRefusal 'windows' 'winget' 'Vendor.App') '' 'a winget id is accepted'
Assert-True ((Get-ToolRefusal 'windows' 'brew' 'jq') -ne '') 'brew is not used on Windows'
Assert-True ((Get-ToolRefusal 'macos' 'winget' 'x') -ne '') 'winget is not used on macOS'
Assert-True ((Get-ToolRefusal 'windows' 'apt' 'x') -ne '') 'an unknown manager is refused'
Assert-Match (Invoke-Tool1 @('add', 'builder', 'npm', '--prefix=x')).Text 'is not a package name' 'add: a switch as a name is refused before any call'

Assert-Equal (Invoke-Tool1 @('add', 'builder', 'npm', '@app/alice')).Code 0 'add: installs'
Assert-True (Test-Path "$root\tools\npm.@app~alice") 'add: records it in the ledger'
Assert-Match (Get-Content "$root\tools\npm.@app~alice" -Raw) 'bin=alice-cli' 'add: with the program it brought'
Set-Content "$stubs\state\cargo.there" 'x'
Assert-Match (Invoke-Tool1 @('add', 'builder', 'cargo', 'there')).Text 'was there before mq' 'add: a tool that was there is said so'
Assert-True (-not (Test-Path "$root\tools\cargo.there")) 'add: and is not recorded'
$r = Invoke-Tool1 @('add', 'builder', 'winget', 'broken')
Assert-True ($r.Code -eq 3 -and -not (Test-Path "$root\tools\winget.broken")) 'add: a failed install is an error and leaves no record'
# a manager that cannot say is no "not installed": nothing is installed, recorded or forgotten
foreach ($m in 'winget', 'npm', 'cargo') {
    Set-Content "$stubs\fail-$m" 'x'
    $r = Invoke-Tool1 @('add', 'builder', $m, 'unsure')
    Assert-True ($r.Code -eq 3 -and $r.Text -match "$m could not say whether unsure is installed" -and -not (Test-Path "$root\tools\$m.unsure") -and -not (Test-Path "$stubs\state\$m.unsure")) "add: $m cannot list: an error, no install, no record"
    Remove-Item "$stubs\fail-$m"
}
$r = Invoke-Tool1 @('add', 'builder', 'winget', 'half')
Assert-True ($r.Code -eq 3 -and -not (Test-Path "$root\tools\winget.half")) 'add: an install that exits with an error leaves no record, even when the package is there'
$held = Enter-PruneLock $env:MQ_JOBS_DIR 'builder'
try { $r = Invoke-Tool1 @('add', 'builder', 'cargo', 'later') } finally { $held.Dispose() }
Assert-True ($r.Code -eq 3 -and $r.Text -match 'being cleaned or pruned' -and -not (Test-Path "$stubs\state\cargo.later")) 'add: not while the machine is cleaned or pruned, and says so'
Set-LastUse 'npm.@app~alice' 5
Assert-Match (Invoke-Tool1 @('add', 'builder', 'npm', '@app/alice')).Text 'renewed' 'add again: renews'
Assert-True (((Get-Date).ToUniversalTime() - (Get-Item "$root\tools\npm.@app~alice").LastWriteTimeUtc).TotalMinutes -lt 5) 'add again: the last use is now'
[void](Invoke-Tool1 @('add', 'builder', 'cargo', 'mini'))
$r = Invoke-Tool1 @('list')
Assert-Match $r.Text 'builder: npm +@app/alice +last used .*removed after 7 more' 'list: name, last use, days left'
Assert-Match $r.Text 'builder: cargo +mini ' 'list: both'
Assert-Match (Invoke-Tool1 @('remove', 'builder', 'cargo', 'there')).Text 'did not install there' 'remove: what mq did not install is not removed'
Assert-True (Test-Path "$stubs\state\cargo.there") 'remove: and stays installed'
Write-TestFile "$root\lock\app-1\pid" "$PID $((Get-Process -Id $PID).StartTime.ToFileTimeUtc())"
$r = Invoke-Tool1 @('remove', 'builder', 'cargo', 'mini')
Assert-True ($r.Code -eq 3 -and $r.Text -match 'a job runs') 'remove: not while a job runs'
Remove-Item -Recurse "$root\lock\app-1"
Set-Content "$stubs\fail-cargo" 'x'
$r = Invoke-Tool1 @('remove', 'builder', 'cargo', 'mini')
Assert-True ($r.Code -eq 3 -and $r.Text -match 'not removed: failed' -and (Test-Path "$root\tools\cargo.mini") -and (Test-Path "$stubs\state\cargo.mini")) 'remove: a manager that cannot say: failed, the record is kept'
Remove-Item "$stubs\fail-cargo"
Assert-Equal (Invoke-Tool1 @('remove', 'builder', 'cargo', 'mini')).Code 0 'remove: removes'
Assert-Equal (Get-Content "$stubs\slots.txt" -Raw) '64' 'remove: all 64 slots are held meanwhile, whatever MaxJobs says (1 here)'
Assert-True (-not (Test-Path "$stubs\state\cargo.mini") -and -not (Test-Path "$root\tools\cargo.mini")) 'remove: the package and its record'

# expiry: `mq clean` removes what was not used for 7 days, with the manager that installed it
[void](Invoke-Tool1 @('add', 'builder', 'winget', 'Vendor.App'))
Set-LastUse 'winget.Vendor.App' 8
$r = Invoke-Out { Invoke-CleanMain @('-Apply') }
Assert-Match $r.Text 'tool/winget.Vendor.App.*tool not used for 7 days \[deleted\]' 'expiry: the unused tool is removed'
Assert-True (-not (Test-Path "$stubs\state\winget.Vendor.App") -and (Test-Path "$stubs\state\npm.@app~alice")) 'expiry: only that one'
Assert-True (Test-Path "$stubs\state\cargo.there") 'expiry: never one that was there before'

# ---- mq get ----
Assert-Equal (ConvertTo-GetPath '.\a\b c/d') 'a/b c/d' 'get path: one form'
foreach ($bad in '..\x', 'a/../../x', 'C:\x', '\x', '/etc/passwd', '.', '') { Assert-Throws { ConvertTo-GetPath $bad } 'path' "get path: '$bad' is refused" }
foreach ($bad in 'a/../b', 'a:b', 'con', 'x./y', 'a\..\..\b') { Assert-Throws { ConvertTo-LocalRel $bad } 'cannot be written' "a worker's file name '$bad' is refused" }
$batches = Get-GetBatches @([pscustomobject]@{ Size = 25 }, [pscustomobject]@{ Size = 0 }, [pscustomobject]@{ Size = 5 }) 10
Assert-Equal @($batches | ForEach-Object { @($_ | ForEach-Object { "$($_.Index):$($_.Offset)+$($_.Length)" }) -join ' ' }) @('0:0+10', '0:10+10', '0:20+5 2:0+5') 'get: large files go in pieces'

# two real runs, one in the shared folder and one in a per-run folder: each writes files of its own
$remote = Join-Path $repo 'lib\remote-main.ps1'
# (no class from the repository's own config: its `Checkout = 'per-run'` would give the first run, the shared folder's, the per-run folder of the second, which then removes its files)
$plainConfig = Join-Path $work 'plain-project.psd1'; Write-TestFile $plainConfig "@{ Name = 'machine-queue' }"
$ledger = "$root\tools\npm.shell"
Write-TestFile $ledger "bin=powershell`n"; Set-LastUse 'npm.shell' 5
function Invoke-Run([string]$script, [string]$extra = '') {
    $b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes("`$ProgressPreference = 'SilentlyContinue'; $script"))
    $psi = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', "-NoProfile -ExecutionPolicy Bypass -File `"$remote`" -Poll 1 -Machine builder $extra -- powershell -NoProfile -EncodedCommand $b64"
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.WorkingDirectory = $repo
    $psi.EnvironmentVariables['MQ_PROJECT_CONFIG'] = $plainConfig
    $p = [Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(180000)) { $p.Kill(); throw 'the run did not end' }
    $text = $out.Result + $err.Result
    if ($p.ExitCode -ne 0 -or $text -notmatch 'remote: run (\S+) on') { throw "the run failed: $text" }
    $Matches[1]
}
$build = @'
$d = (New-Item -ItemType Directory -Force 'out dir\sub').FullName
$b = New-Object byte[] 300000; (New-Object Random 7).NextBytes($b)
[IO.File]::WriteAllBytes((Join-Path (Split-Path $d) 'app.bin'), $b)
[IO.File]::WriteAllText((Join-Path $d 'b c.txt'), 'shared run')
[IO.File]::WriteAllText((Join-Path $d 'empty.txt'), '')
'@
$run1 = Invoke-Run $build
Assert-True (((Get-Date).ToUniversalTime() - (Get-Item $ledger).LastWriteTimeUtc).TotalMinutes -lt 5) 'a job whose command starts a recorded program renews its tool'
$run2 = Invoke-Run '$null = New-Item -ItemType Directory -Force ''out dir''; [IO.File]::WriteAllText("$pwd\out dir\per.txt", ''per run'')' '-Checkout per-run'

Set-Location $repo
$dest = Join-Path $work 'got here'
function Invoke-Get([string[]]$a) { try { Invoke-Out { Invoke-GetMain $a } } catch { [pscustomobject]@{ Code = 1; Text = $_.Exception.Message } } }
$r = Invoke-Get @('out dir/per.txt', $dest)
Assert-Match $r.Text "1 file\(s\).*run $run2" 'get: a file of the last finished run, here a per-run folder'
Assert-Equal (Get-Content "$dest\per.txt" -Raw) 'per run' 'get: its content'
$script:GetChunk = 70000
$r = Invoke-Get @('out dir', $dest, '-Run', $run1)
Assert-Match $r.Text '3 file\(s\)' 'get: a folder of a named run, in pieces'
$b = New-Object byte[] 300000; (New-Object Random 7).NextBytes($b)
Assert-Equal ([Convert]::ToBase64String([IO.File]::ReadAllBytes("$dest\out dir\app.bin"))) ([Convert]::ToBase64String($b)) 'get: the bytes arrive as written'
Assert-True ((Get-Content "$dest\out dir\sub\b c.txt" -Raw) -eq 'shared run' -and (Get-Item "$dest\out dir\sub\empty.txt").Length -eq 0) 'get: names with spaces and empty files'
Assert-Match (Invoke-Get @('out dir', $dest, '-Run', $run1)).Text 'exists already' 'get: a folder that is there is not overwritten'
Assert-Equal (Invoke-Get @('out dir/sub/b c.txt', $dest, '-Run', $run1)).Code 0 'get: a file into a folder'
Assert-Equal (Invoke-Get @('out dir/sub/b c.txt', $dest, '-Run', $run1)).Code 0 'get: a file is replaced'
Assert-True (-not (Get-ChildItem $dest -Force -Filter '.mq-get-*')) 'get: no temporary file is left'
Assert-Match (Invoke-Get @('..\secret', $dest)).Text 'not a path inside' 'get: .. is refused'
Set-Location $work
Assert-Match (Invoke-Get @('out dir', $dest)).Text 'not inside a git worktree' 'get: outside a git worktree says so, not git''s own fatal line'
Set-Location $repo
Assert-Match (Invoke-Get @('C:\Windows\win.ini', $dest)).Text 'absolute path' 'get: an absolute path is refused'
Assert-Match (Invoke-Get @('no such file', $dest)).Text 'is not in the build folder' 'get: a missing file'
Assert-Match (Invoke-Get @('out dir', $dest, '-Run', '20000101-000000-0000')).Text 'is not on builder' 'get: a run that is not there'

# another controller's build folder (the same worktree path there) is not copied from; a marker with only this computer's name is ours
$mark = "$root\wt\$(Get-WorktreeKey $repo)\.mq-owner"
$mine = Get-Content -LiteralPath $mark -Raw
Write-TestFile $mark ($mine -replace '(?m)^controller=[^\r\n]*', 'controller=OTHERPC/someone')
$r = Invoke-Get @('out dir/sub/b c.txt', (Join-Path $work 'theirs'), '-Run', $run1)
Assert-True ($r.Code -ne 0 -and $r.Text -match 'another controller \(OTHERPC/someone\).*-Machine' -and -not (Test-Path (Join-Path $work 'theirs'))) "get: another controller's build folder is refused"
Write-TestFile $mark ($mine -replace '(?m)^controller=[^\r\n]*', "controller=$([Environment]::MachineName.ToLowerInvariant())")
Assert-Equal (Invoke-Get @('out dir/sub/b c.txt', $dest, '-Run', $run1)).Code 0 "get: a marker with only this computer's name is ours"
Write-TestFile $mark $mine

# a git warning is not "not inside a git worktree"
$env:GIT_TRACE = '1'
try { Assert-Equal (Invoke-Get @('out dir/sub/b c.txt', $dest, '-Run', $run1)).Code 0 'get: git writing to stderr does not stop it' } finally { Remove-Item Env:GIT_TRACE }

# a machine that cannot be asked: nothing is copied unless the machine or the run is named
$realCall = ${function:Invoke-GetCall}
Write-TestFile (Join-Path $mhome 'machines\silent.psd1') "@{ Alias = 'silent'; Transport = 'local'; Os = 'windows'; Root = '$work\silent'; MaxJobs = 1 }"
function Invoke-GetCall($m, [string]$action, [System.Collections.IDictionary]$vars, [int]$timeoutSec = 300) {
    if ($m.Name -eq 'silent') { return [pscustomobject]@{ Code = 255; Out = ''; Err = 'no answer' } }
    & $realCall $m $action $vars $timeoutSec
}
try {
    $r = Invoke-Get @('out dir/sub/b c.txt', (Join-Path $work 'half'))
    Assert-True ($r.Code -eq 3 -and $r.Text -match 'silent:' -and $r.Text -match '-Machine or the run with -Run' -and -not (Test-Path (Join-Path $work 'half'))) "get: a machine that could not be asked: exit 3, both switches named ($($r.Code): $($r.Text))"
    Assert-Equal (Invoke-Get @('out dir/sub/b c.txt', $dest, '-Run', $run1)).Code 0 'get: with -Run the run that was found is copied'
    Assert-Equal (Invoke-Get @('out dir/sub/b c.txt', $dest, '-Machine', 'builder', '-Run', $run1)).Code 0 'get: with -Machine only that one is asked'
} finally { ${function:Invoke-GetCall} = $realCall; Remove-Item (Join-Path $mhome 'machines\silent.psd1') }

# links: one that leaves the build folder is refused, whatever the way in; one inside it is not followed
$wt = "$root\wt\$(Get-WorktreeKey $repo)"
$outside = Join-Path $work 'outside'
Write-TestFile "$outside\secret.txt" 'secret'
[void](cmd /c mklink /J "$wt\out dir\away" "$outside")
[void](cmd /c mklink /J "$wt\out dir\inner" "$wt\out dir\sub")
foreach ($p in 'out dir/away/secret.txt', 'out dir/away', 'out dir') { Assert-Match (Invoke-Get @($p, (Join-Path $work 'links'), '-Run', $run1)).Text 'link that leaves the build folder' "get: '$p' with a link out is refused" }
Assert-True (-not (Test-Path (Join-Path $work 'links\out dir')) -and -not (Test-Path (Join-Path $work 'links\secret.txt'))) 'get: and nothing is left behind'
[IO.Directory]::Delete("$wt\out dir\away")
$r = Invoke-Get @('out dir', (Join-Path $work 'links'), '-Run', $run1)
Assert-Match $r.Text 'not followed: inner' 'get: a link inside the folder is named, not followed'
[IO.Directory]::Delete("$wt\out dir\inner")

$m = Resolve-Machine (Get-MqSetup -Dir $repo -ProjectDefaults).Machines 'builder'
$vars = @{ Worktree = (Get-WorktreeKey $repo); Folder = (Get-WorktreeKey $repo); PathB64 = (ConvertTo-CleanB64 'out dir/sub/b c.txt'); Controller = (Get-ControllerName) }
Assert-Throws { Receive-GetFiles $m $vars $false @([pscustomobject]@{ Rel = ''; Size = [long]10; Sha = ('0' * 64) }) (Join-Path $work 'bad.tmp') } 'arrived different' 'get: a file that does not match its SHA-256 is an error'

Remove-Item -Recurse -Force $wt
Assert-Match (Invoke-Get @('out dir', (Join-Path $work 'late'), '-Run', $run1)).Text 'build folder was cleaned already' 'get: one clear error when the folder was cleaned'
Complete-Tests
