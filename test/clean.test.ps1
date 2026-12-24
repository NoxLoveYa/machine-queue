# Test of `mq clean` (lib/clean.ps1, remote/clean.ps1; docs/clean.md): the rules as pure functions, then real folders under a build root of this run's own,
# cleaned through the `local` transport. Every "never" rule has a case: what is not ours is still there afterwards. Windows only; the macOS worker's script
# is covered by test/clean.test.sh.
#   powershell -NoProfile -File test\clean.test.ps1
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
foreach ($lib in 'remote-lib', 'job-lib', 'job-queue', 'job-prune', 'clean') { . (Join-Path $repo "lib\$lib.ps1") }

# ---- the rules ----
Assert-Equal (Read-OwnerMarker "repo=a`npath=C:\src\app`nclone=x`nname=app-1`n" 'app-1').Path 'C:\src\app' 'marker: a full one gives its path'
foreach ($c in @(
        @('no path', "repo=a`nclone=x`nname=app-1"), @('another folder''s name', "repo=a`npath=C:\x`nclone=x`nname=app-2"), @('name=..\..', "repo=a`npath=C:\x`nclone=x`nname=..\.."),
        @('a relative path', "repo=a`npath=..\x`nclone=x`nname=app-1"), @('empty', ''), @('no repo', "path=C:\x`nclone=x`nname=app-1"))) {
    Assert-True ($null -eq (Read-OwnerMarker $c[1] 'app-1')) "marker: $($c[0]) makes the folder foreign"
}

$work = New-TestRoot
$free = @([char[]](71..89) | Where-Object { -not (Test-Path "${_}:\") })[0]
Assert-Equal (Get-ControllerPathState $work) 'there' 'path state: a folder that is there'
Assert-Equal (Get-ControllerPathState (Join-Path $work 'not\here')) 'gone' 'path state: a folder that is not there'
Assert-Equal (Get-ControllerPathState "${free}:\src\app") 'unknown' 'path state: a drive that is not there is unknown'
Assert-Equal (Get-ControllerPathState '\\localhost\mq-no-such-share\app') 'unknown' 'path state: a share that is not there is unknown'
[void](New-Item -ItemType Directory "$work\target")
[void](cmd /c mklink /J "$work\junction" "$work\target")
Remove-Item -LiteralPath "$work\target" -Recurse -Force
Assert-Equal (Get-ControllerPathState "$work\junction\app") 'unknown' 'path state: behind a junction whose target is gone is unknown'
[IO.Directory]::Delete("$work\junction")

$now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$ctlName = Get-ControllerName
function New-Item1([string]$kind, [string]$name, [double]$ageDays = 0, [long]$bytes = 100, [string]$state = '', [string]$path = 'C:\src\there', [string]$by = $ctlName) {
    [pscustomobject]@{ Kind = $kind; Name = $name; Bytes = $bytes; Used = [long]($now - $ageDays * 86400); State = $state
        Extra = $(if ($kind -eq 'wt') { "repo=r`npath=$path`nclone=c`nname=$name`ncontroller=$by" }); Why = ''; Note = '' }
}
$states = { param($p) switch -Wildcard ($p) { '*gone*' { 'gone' } '*unknown*' { 'unknown' } default { 'there' } } }
function Get-Plan([object[]]$items, [hashtable]$limit = @{ KeepDays = 7; CacheGb = 10; BudgetGb = 120 }, [long]$workerNow = $now) {
    $scan = @{ Now = $workerNow; Free = 0; Items = $items }
    Set-CleanPlan $scan $limit $now $states
    @($items | Where-Object { $_.Why } | ForEach-Object { $_.Name }) -join ' '
}
Assert-Equal (Get-Plan @((New-Item1 wt g 0 -path 'C:\gone'), (New-Item1 wt u 0 -path 'C:\unknown'), (New-Item1 wt t 0))) 'g' 'rules: only the folder whose worktree is gone'
Assert-Equal (Get-Plan @((New-Item1 wt old 8), (New-Item1 wt young 6), (New-Item1 wt uo 8 -path 'C:\unknown'))) 'old uo' 'rules: not used for KeepDays, an unknown path too'
Assert-Equal (Get-Plan @((New-Item1 wt old 8)) @{ KeepDays = 30; CacheGb = 10; BudgetGb = 120 }) '' 'rules: KeepDays of the machine'
Assert-Equal (Get-Plan @((New-Item1 wt l 30 -state locked -path 'C:\gone'), (New-Item1 wt k 30 -state link -path 'C:\gone'), (New-Item1 run '20260101-000000-aaaa' 30 -state locked), (New-Item1 run 'my notes' 30))) '' 'rules: locked, links and a folder of run\ that is no run id stay'
$foreign = New-Item1 wt f 30; $foreign.Extra = ''
Assert-Equal (Get-Plan @($foreign)) '' 'rules: a folder without a marker stays'
Assert-Equal $foreign.Note 'foreign' 'rules: and is named foreign'
$gb = [long]1GB
Assert-Equal (Get-Plan @((New-Item1 wt c 1 $gb), (New-Item1 wt a 3 $gb), (New-Item1 wt b 2 $gb)) @{ KeepDays = 7; CacheGb = 10; BudgetGb = 1.5 }) 'a b' 'rules: over the budget the least recently used go'
Assert-Equal (Get-Plan @((New-Item1 wt a 3 $gb locked), (New-Item1 wt b 2 $gb)) @{ KeepDays = 7; CacheGb = 10; BudgetGb = 1.5 }) 'b' 'rules: a locked folder counts in the budget and stays'
Assert-Equal (Get-Plan @((New-Item1 cache npm 1 $gb), (New-Item1 cache pip 5 $gb), (New-Item1 cache uv 2 $gb)) @{ KeepDays = 7; CacheGb = 2; BudgetGb = 1 }) 'pip' 'rules: caches over their cap, least recently used first, not in the budget'
Assert-Equal (Get-Plan @((New-Item1 tmp t1 0.5), (New-Item1 tmp t2 1.1), (New-Item1 run '20260101-000000-aaaa' 13), (New-Item1 run '20260102-000000-bbbbbbbb' 15), (New-Item1 tool 'npm.a' 6), (New-Item1 tool 'npm.b' 8), (New-Item1 trash '.trash-1' 0))) 't2 20260102-000000-bbbbbbbb npm.b .trash-1' 'rules: scratch, run folders, tools and trash'
Assert-Equal (Get-Plan @((New-Item1 wt future -5), (New-Item1 tmp ft -5))) '' 'rules: a write time in the future counts as just used'
Assert-Equal (Get-Plan @((New-Item1 wt old 30), (New-Item1 wt g 30 -path 'C:\gone'), (New-Item1 tmp t 30)) -workerNow ($now + 3 * 86400)) 'g' 'rules: clocks days apart: nothing goes because of its age'

# ---- the controller a marker names ----
function New-Item2([string]$name, [string]$controller, [double]$ageDays = 0, [long]$bytes = 100, [string]$path = 'C:\gone') {
    New-Item1 wt $name $ageDays $bytes -path $path -by $controller
}
Assert-Equal $ctlName "$([Environment]::MachineName)/$([Environment]::UserName)" 'controller: named by computer and user'
$theirs = New-Item2 theirs 'other-box' 30
Assert-Equal (Get-Plan @((New-Item2 mine $ctlName.ToLowerInvariant()), (New-Item2 computer-only ([Environment]::MachineName)), $theirs, (New-Item2 other-user "$([Environment]::MachineName)/someone-else"), (New-Item2 theirs-old 'other-box' 30 -path 'C:\src\there'))) 'mine computer-only' 'controller: another one''s folder is not gone here and does not age out'
Assert-Equal $theirs.Note 'belongs to controller other-box' 'controller: and is named as that one''s'
Assert-Equal (Get-Plan @((New-Item2 theirs 'other-box' 3 $gb), (New-Item2 unnamed '' 3 $gb), (New-Item2 mine $ctlName 1 $gb -path 'C:\src\there')) @{ KeepDays = 7; CacheGb = 10; BudgetGb = 1.5 }) '' 'controller: only our own folders count towards the budget, and an unnamed one never goes for it'
$u = New-Item2 unnamed ''
Assert-Equal (Get-Plan @($u, (New-Item2 unnamed-old '' 30 -path 'C:\src\there'), (New-Item2 mine $ctlName))) 'unnamed-old mine' 'controller: a marker without a name goes by age only, never because its path is gone'
Assert-Equal $u.Note 'no controller name' 'controller: and says why'
$off = @{ Now = $now; Free = 0; Items = @((New-Item2 named $ctlName -path "${free}:\src\app"), (New-Item2 unnamed '' -path "${free}:\src\app")) }
Set-CleanPlan $off @{ KeepDays = 7; CacheGb = 10; BudgetGb = 120 } $now
Assert-Equal (@($off.Items | ForEach-Object { "$($_.Why)|$($_.Note)" }) -join ';') '|unknown path;|no controller name' 'controller: nothing is gone while the drive of its path is not mounted'

# ---- real folders ----
$tag = [Guid]::NewGuid().ToString('N').Substring(0, 6)
$root = Join-Path $work "build root $tag"
$ctl = Join-Path $work 'controller side'
$outside = Join-Path $work 'outside'
$mhome = Join-Path $work 'machines-home'
$env:MQ_MACHINES = $mhome
$env:MQ_JOBS_DIR = Join-Path $work 'jobs'
[void](New-Item -ItemType Directory -Force $env:MQ_JOBS_DIR, $ctl, $outside, "$root\wt")
[IO.File]::WriteAllText("$outside\precious.txt", 'keep me')
Write-TestFile "$root\repo.git\HEAD" 'ref: refs/heads/main'      # (a build root of ours: only there are tmp\ and cache\ cleaned)
function Set-Machine([string]$name, [string]$text) { Write-TestFile (Join-Path $mhome "machines\$name.psd1") $text }
Write-TestFile (Join-Path $mhome 'config.psd1') "@{ Default = 'builder' }"
Set-Machine 'builder' "@{ Transport = 'local'; Os = 'windows'; Root = '$root'; CacheGb = 0 }"
Set-Machine 'resting' "@{ Transport = 'local'; Os = 'windows'; Root = '$root'; Enabled = `$false; DisabledReason = 'on holiday' }"
Set-Machine 'away' "@{ Transport = 'ssh'; Alias = 'mq-test-no-such-host.invalid'; Os = 'windows'; Root = 'C:\mq' }"

function Set-Age([string]$path, [double]$days) {
    $t = (Get-Date).AddDays(-$days)
    foreach ($i in @(Get-ChildItem -LiteralPath $path -Recurse -Force -Attributes !ReparsePoint) + (Get-Item -LiteralPath $path -Force)) { $i.LastWriteTime = $t }
}
# A worktree folder as the runner leaves it; $ctlPath '' = no marker.
function New-Wt([string]$name, [string]$ctlPath, [double]$days = 0, [string]$by = $ctlName) {
    $d = "$root\wt\$name"
    Write-TestFile "$d\.git\index" 'i'
    Write-TestFile "$d\out dir\build.bin" ('x' * 2000)
    if ($ctlPath) { Write-TestFile "$d\.mq-owner" "repo=abc`npath=$ctlPath`nclone=$ctl`nname=$name`ncontroller=$by`n" }
    Set-Age $d $days
    $d
}
function Invoke-Clean([string[]]$a) {
    $all = @(Invoke-CleanMain $a 6>&1)
    [pscustomobject]@{ Code = [int]$all[-1]; Text = (@($all | Select-Object -SkipLast 1 | ForEach-Object { "$_" }) -join "`n") }
}
$mine = Join-Path $ctl 'my app'
[void](New-Item -ItemType Directory -Force $mine)
$gone = New-Wt 'gone one-11111111' (Join-Path $ctl 'was removed')
[void](cmd /c mklink /J "$gone\out dir\to outside" "$outside")
$noName = New-Wt 'noname-12121212' (Join-Path $ctl 'was removed') 0 -by ''
$noNameOld = New-Wt 'noname-old-13131313' $mine 30 -by ''
$fresh = New-Wt 'fresh-22222222' $mine
$old = New-Wt 'old-33333333' $mine 8
$foreign = New-Wt 'foreign-44444444' '' 30
$hostile = New-Wt 'hostile-55555555' '' 30
Write-TestFile "$hostile\.mq-owner" "repo=abc`npath=C:\`nclone=c`nname=..\..`n"
$locked = New-Wt 'locked-66666666' (Join-Path $ctl 'was removed') 30
Write-TestFile "$root\lock\locked-66666666\pid" "$PID $((Get-Process -Id $PID).StartTime.ToFileTimeUtc())"
$leased = New-Wt 'leased-77777777' (Join-Path $ctl 'was removed') 30
Write-TestFile "$env:MQ_JOBS_DIR\lease\builder-1.lease" (ConvertTo-Json @{ pid = $PID; start = (Get-ProcessStart $PID); worktree = 'leased-77777777' } -Compress)
[void](cmd /c mklink /J "$root\wt\linked-88888888" "$outside")
$inUse = New-Wt 'open-99999999' (Join-Path $ctl 'was removed')
Write-TestFile "$root\wt\.trash-0000\left.txt" 'from an interrupted clean'
Write-TestFile "$root\tmp\old job\a b.txt" 'x'; Set-Age "$root\tmp\old job" 2
Write-TestFile "$root\tmp\new job\a.txt" 'x'
Write-TestFile "$root\run\20260101-000000-aaaa\log" 'x'; Set-Age "$root\run\20260101-000000-aaaa" 20
Write-TestFile "$root\run\20260102-000000-bbbb\log" 'x'; Set-Age "$root\run\20260102-000000-bbbb" 2
Write-TestFile "$root\cache\pip\f" ('x' * 2000)
Write-TestFile "$root\cache\other\f" 'not a cache of ours'
[void](cmd /c mklink /J "$root\cache\npm" "$outside")
Write-TestFile "$root\keep.txt" 'not in a folder we clean'

$held = New-Object IO.FileStream "$inUse\out dir\build.bin", 'Open', 'Read', 'Read'
$r = Invoke-Clean @('-Machine', 'builder')
Assert-Equal $r.Code 0 'dry run: exit 0'
Assert-Match $r.Text 'gone one-11111111.*worktree gone' 'dry run: says why the gone worktree goes'
Assert-Match $r.Text 'old-33333333.*not used for 8 days' 'dry run: says why the old folder goes'
Assert-Match $r.Text 'foreign-44444444.*foreign' 'dry run: lists the foreign folder'
Assert-Match $r.Text 'linked-88888888.*junction' 'dry run: lists the junction'
Assert-Match $r.Text '2 folder\(s\) with no controller name .*: they go by age only' 'dry run: says that markers have no name'
Assert-Match $r.Text 'not counted in the budget \(other controllers'' and unnamed folders\): \d+ MB' 'dry run: the total of the folders that are not ours'
# the limits come from the machine files, never the current project's MachineDefaults
$proj = New-TestRoot; Write-TestFile "$proj\machine-queue.psd1" "@{ Name = 'p'; MachineDefaults = @{ KeepDays = 1000; BudgetGb = 999; CacheGb = 999 } }"
$was = $env:MQ_PROJECT_CONFIG; $env:MQ_PROJECT_CONFIG = "$proj\machine-queue.psd1"
try { $pr = Invoke-Clean @('-Machine', 'builder') } finally { $env:MQ_PROJECT_CONFIG = $was }
Assert-Match $pr.Text 'keep 7 d, budget 120 GB, caches 0 GB' 'limits: the current project''s MachineDefaults do not reach mq clean'
Assert-True ((Test-Path $gone) -and (Test-Path $old) -and (Test-Path "$root\wt\.trash-0000") -and (Test-Path "$root\cache\pip")) 'dry run: deletes nothing'
Assert-True (-not (Test-Path "$env:MQ_JOBS_DIR\clean.log")) 'dry run: writes no log line'

$env:MQ_REMOTE_TEST_CLEAN_PRIORITY_FILE = Join-Path $work 'priority'
# (a leftover trash folder with a file rd cannot delete: rd goes on with the rest, and the delete counts as failed. Under the worker script's 'Stop' a redirected stderr ended rd at
# its first error line, with the rest still there; many files after the held one, so rd cannot be through them before it would be ended)
Write-TestFile "$root\wt\.trash-1111\a\held.txt" 'x'
[void](New-Item -ItemType Directory -Force "$root\wt\.trash-1111\z"); foreach ($n in 1..2000) { [IO.File]::WriteAllText("$root\wt\.trash-1111\z\f$n", 'x') }
$heldTrash = New-Object IO.FileStream "$root\wt\.trash-1111\a\held.txt", 'Open', 'Read', 'Read'
$r = Invoke-Clean @('-Apply', '-Machine', 'builder')
$env:MQ_REMOTE_TEST_CLEAN_PRIORITY_FILE = $null
$held.Dispose(); $heldTrash.Dispose()
Assert-Equal (Get-Content (Join-Path $work 'priority') -Raw).Trim() 'BelowNormal' 'apply: the worker runs below normal priority'
Assert-Match $r.Text 'cache/pip.*\[busy\]' 'apply: a held lease means a job runs: no cache is removed'
Assert-True ((Test-Path $noName) -and -not (Test-Path $noNameOld)) 'apply: a folder with no controller name goes by age, not because its worktree is gone'
foreach ($p in $gone, $old, "$root\wt\.trash-0000", "$root\tmp\old job", "$root\run\20260101-000000-aaaa") { Assert-True (-not (Test-Path -LiteralPath $p)) "apply: deleted $($p.Substring($root.Length + 1))" }
foreach ($p in $fresh, $foreign, $hostile, $locked, $leased, "$root\wt\linked-88888888", "$root\tmp\new job", "$root\run\20260102-000000-bbbb", "$root\cache\other", "$root\cache\npm", "$root\keep.txt") {
    Assert-True (Test-Path -LiteralPath $p) "apply: kept $($p.Substring($root.Length + 1))"
}
Assert-True ((Test-Path "$inUse\out dir\build.bin") -and (Test-Path "$inUse\.mq-owner")) 'apply: a folder with an open file stays whole'
Assert-Equal (Get-Content "$outside\precious.txt" -Raw) 'keep me' 'apply: nothing behind a junction is touched'
Assert-Equal $r.Code 3 'apply: exit 3 when a delete failed'
Assert-Match (Get-Content "$env:MQ_JOBS_DIR\clean.log" -Raw) 'builder: \d+ of \d+ deleted, .* 2 failed, .* free' 'apply: one log line with the result (the folder in use and the held trash)'
Assert-True (-not (Test-Path "$root\wt\.trash-1111\z")) 'apply: a trash folder with a held file still loses everything else'
# the jobs end: no lease, no lock
Remove-Item -Recurse "$env:MQ_JOBS_DIR\lease\builder-1.lease", "$root\lock\locked-66666666"
$r = Invoke-Clean @('-Apply', '-Machine', 'builder')
Assert-True (-not (Test-Path $inUse)) 'apply: the next run takes what was open'
Assert-True (-not (Test-Path $leased) -and -not (Test-Path $locked) -and -not (Test-Path "$root\cache\pip")) 'apply: and, the jobs over, their folders and the cache'
Assert-Equal $r.Code 0 'apply: exit 0'

# ---- a time-limited run resumes ----
$a = New-Wt 'late-11111111' (Join-Path $ctl 'was removed')
$saved = $script:CleanDeleteSec; $script:CleanDeleteSec = 0
$r = Invoke-Clean @('-Apply', '-Machine', 'builder')
$script:CleanDeleteSec = $saved
Assert-True ((Test-Path $a) -and $r.Code -eq 0) 'time limit: no delete is started after it, and it is no failure'
Assert-Match $r.Text 'late-11111111.*\[later\]' 'time limit: says so'
[void](Invoke-Clean @('-Apply', '-Machine', 'builder'))
Assert-True (-not (Test-Path $a)) 'time limit: the next run deletes it'

# ---- a run starts between the scan and the delete ----
$starts = New-Wt 'starts-11111111' (Join-Path $ctl 'was removed')
$used = New-Wt 'used-22222222' (Join-Path $ctl 'was removed')
Write-TestFile "$root\cache\uv\f" 'x'
$flag = Join-Path $work 'go'
$env:MQ_REMOTE_TEST_CLEAN_WAIT_FILE = $flag
$psi = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', "-NoProfile -ExecutionPolicy Bypass -File `"$repo\bin\mq.ps1`" clean -Apply -Machine builder"
$psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
$child = [Diagnostics.Process]::Start($psi)
$env:MQ_REMOTE_TEST_CLEAN_WAIT_FILE = $null
$out = $child.StandardOutput.ReadToEndAsync()
for ($i = 0; $i -lt 1200 -and -not (Test-Path "$flag.waiting") -and -not $child.HasExited; $i++) { Start-Sleep -Milliseconds 100 }
# the run: it locks its folder, holds the machine's one slot, and another folder is used again
$me = "$PID $((Get-Process -Id $PID).StartTime.ToFileTimeUtc())"
Write-TestFile "$root\lock\starts-11111111\pid" $me
Write-TestFile "$root\slot\1\pid" $me
(Get-Item "$used\.git\index" -Force).LastWriteTime = Get-Date
New-Item -ItemType File -Force $flag | Out-Null
if (-not $child.WaitForExit(120000)) { $child.Kill() }
$text = if ($out.Wait(5000)) { $out.Result } else { '' }
Assert-Match $text 'starts-11111111.*\[locked\]' 'race: a folder a run locked since the scan is not deleted'
Assert-Match $text 'used-22222222.*\[changed\]' 'race: a folder used since the scan is not deleted'
Assert-Match $text 'cache/uv.*\[busy\]' 'race: a cache is not removed while a job runs'
Assert-True ((Test-Path $starts) -and (Test-Path $used) -and (Test-Path "$root\cache\uv\f")) 'race: all three are still there'
Remove-Item -Recurse -Force "$root\lock\starts-11111111", "$root\slot\1"

# ---- a second controller on the same build root ----
$other = New-Wt 'other-11111111' (Join-Path $ctl 'was removed') 30 -by 'other-box'
$named = New-Wt 'named-22222222' (Join-Path $ctl 'was removed')
$unnamed = New-Wt 'unnamed-33333333' (Join-Path $ctl 'was removed') -by ''
$r = Invoke-Clean @('-Apply', '-Machine', 'builder')
Assert-Match $r.Text 'other-11111111.*kept: belongs to controller other-box' 'second controller: its folder is listed as its own'
Assert-Match $r.Text 'unnamed-33333333.*kept: no controller name' 'second controller: an unnamed marker is kept and listed'
Assert-True ((Test-Path $other) -and (Test-Path $unnamed) -and -not (Test-Path $named)) 'second controller: only the folder that names this one is deleted'
Remove-Item -Recurse -Force $other, $unnamed, $noName

# ---- a delete call that does not end ----
$cut = New-Wt 'cut-11111111' (Join-Path $ctl 'was removed')
$before = (Read-JsonFile (Get-CleanStampPath $env:MQ_JOBS_DIR 'builder')).At
$realCall = ${function:Invoke-CleanCall}
function Invoke-CleanCall($m, [string]$action, [System.Collections.IDictionary]$vars = @{}, [int]$timeoutSec = 1800) {
    $res = & $realCall $m $action $vars $timeoutSec
    if ($action -eq 'delete') { $res.Out = $res.Out -replace '(?m)^RC-OK\r?$', ''; $res.Code = 255 }
    $res
}
try { $r = Invoke-Clean @('-Apply', '-Machine', 'builder') } finally { ${function:Invoke-CleanCall} = $realCall }
$stamp = Read-JsonFile (Get-CleanStampPath $env:MQ_JOBS_DIR 'builder')
Assert-True ($r.Code -eq 3 -and $stamp.At -eq $before -and $stamp.Result -match 'the delete did not end') 'a delete that does not end: exit 3, said, and no stamp of a clean'

# ---- machines that are skipped ----
$spared = New-Wt 'spared-11111111' (Join-Path $ctl 'was removed')
$r = Invoke-Clean @('-Apply', '-Machine', 'resting,away')
Assert-Match $r.Text 'resting: skipped \(disabled: on holiday\)' 'skip: a disabled machine, with its reason'
Assert-Match $r.Text 'away: skipped \(unreachable' 'skip: an unreachable machine, with its reason'
Assert-True (Test-Path $spared) 'skip: the disabled machine''s root was not touched'
Assert-Match (Invoke-Clean @('-Machine', 'nobody')).Text "no machine 'nobody'" 'an unknown machine name is refused'

# ---- roots that are refused (scan only: it changes nothing) ----
foreach ($bad in @(@('empty', ''), @('a relative path', 'mq-build'), @('a folder directly under the users folder', (Join-Path (Split-Path $env:USERPROFILE) 'Public')), @('a drive root', 'C:\'), @('the home folder', $env:USERPROFILE), @('above the home folder', (Split-Path $env:USERPROFILE)), @('a system folder', "$env:SystemRoot\Temp"), @('a junction', "$root\cache\npm"))) {
    $m = [pscustomobject]@{ Name = 'x'; Transport = 'local'; Os = 'windows'; Root = $bad[1]; PathAppend = @() }
    $res = Invoke-CleanCall $m 'scan' @{} 60
    Assert-Match $res.Out 'RC-FAIL build root .* is refused' "refused root: $($bad[0])"
}

# a root no run ever made into a build root (no repo.git): its tmp\ and cache\ are somebody else's
$plain = Join-Path $work 'plain root'
foreach ($f in 'tmp\theirs\a', 'cache\pip\a', 'run\notes\a') { Write-TestFile "$plain\$f" 'x' }
$m = [pscustomobject]@{ Name = 'x'; Transport = 'local'; Os = 'windows'; Root = $plain; PathAppend = @() }
$listed = @((ConvertFrom-CleanScan (Invoke-CleanCall $m 'scan' @{} 60).Out).Items | ForEach-Object { "$($_.Kind)/$($_.Name)" })
Assert-Equal ($listed -join ' ') 'run/notes' 'a root without repo.git: tmp and cache are not listed'
$items = @('tmp|theirs', 'cache|pip', 'run|notes' | ForEach-Object { $k, $n = $_ -split '\|'; "$k|$(ConvertTo-CleanB64 $n)|9999999999" }) -join "`n"
$d = Invoke-CleanCall $m 'delete' @{ Leased = ''; ItemsB64 = (ConvertTo-CleanB64 $items); BudgetSec = 60 } 60
Assert-True (@([regex]::Matches($d.Out, '(?m)^D\|[^|]+\|[^|]+\|refused\r?$')).Count -eq 3 -and (Test-Path "$plain\tmp\theirs\a") -and (Test-Path "$plain\cache\pip\a") -and (Test-Path "$plain\run\notes\a")) 'a root without repo.git, a run folder that is no run id: the worker refuses to delete them'

# ---- status, warnings and the machine keys ----
$r = Invoke-Clean @('-Status', '-Machine', 'builder,away')
Assert-Match $r.Text 'builder: cleaned .* freed; .* free' 'status: the last run, what it freed, free disk'
Assert-Match $r.Text 'WARNING: away was never cleaned' 'status: warns about a machine that was never cleaned'
$setup = Get-MqSetup -ProjectDefaults
$ms = @($setup.Machines.Machines['builder'])
Assert-Equal @(Get-CleanWarnings $env:MQ_JOBS_DIR $ms $null) @() 'warnings: none right after a clean'
Assert-Match (@(Get-CleanWarnings $env:MQ_JOBS_DIR $ms $null ([DateTime]::UtcNow.AddDays(3.1))) -join ';') 'builder not cleaned for 3 days' 'warnings: not cleaned for 3 days'
$w = @(Write-CleanWarning $env:MQ_JOBS_DIR @($setup.Machines.Machines['away']) $null 6>&1) -join "`n"
Assert-Match $w 'job: warning: disk cleanup: away was never cleaned' 'warnings: the line `mq job` prints'
Set-Machine 'full' "@{ Transport = 'local'; Os = 'windows'; Root = '$root'; MinFreeGb = 1000000 }"
Write-CleanStamp $env:MQ_JOBS_DIR 'full' @{ Result = 'ok'; Ran = $true; Freed = 0; Free = 5GB }
Assert-Match (@(Get-CleanWarnings $env:MQ_JOBS_DIR @((Get-MqSetup -ProjectDefaults).Machines.Machines['full']) $null) -join ';') 'full has 5 GB free \(MinFreeGb 1000000\)' 'warnings: little free disk'
foreach ($k in "KeepDays = 0", "KeepDays = 'x'", "CacheGb = -1") {
    Assert-True (@(Test-MachineConfig @{ Alias = 'a'; Os = 'windows'; Root = 'C:\mq'; $k.Split()[0] = $(if ($k -match "'") { 'x' } else { [int]$k.Split()[-1] }) }).Count -gt 0) "machine keys: $k is refused"
}

# ---- the scheduled task (a name of this run's own, removed at the end) ----
$env:MQ_CLEAN_TASK = "mq-test-clean-$tag"
$late = New-Wt 'task-11111111' (Join-Path $ctl 'was removed')
try {
    $sshWas = $env:MQ_SSH; $env:MQ_SSH = "$work\no such ssh.exe"
    try { $r = Invoke-Clean @('schedule', '-EveryHours', '12') } finally { $env:MQ_SSH = $sshWas }
    $t = Get-ScheduledTask -TaskName $env:MQ_CLEAN_TASK
    Assert-Match "$($t.Actions[0].Arguments)" '-Ssh ".*no such ssh\.exe"' 'schedule: MQ_SSH travels on the command line'
    Assert-Equal "$($t.Triggers[0].Repetition.Interval)" 'PT12H' 'schedule: every 12 hours'
    Assert-True ($t.Settings.StartWhenAvailable -and -not $t.Settings.DisallowStartIfOnBatteries -and -not $t.Settings.StopIfGoingOnBatteries) 'schedule: catches up, also on battery'
    Assert-Equal "$($t.Settings.MultipleInstances)" 'IgnoreNew' 'schedule: never two at once'
    Assert-Match "$($t.Actions[0].Execute) $($t.Actions[0].Arguments)" 'conhost\.exe --headless powershell' 'schedule: no console window'
    Assert-Match (Invoke-Clean @('-Status', '-Machine', 'builder')).Text 'schedule: every 12h, next run' 'status: the schedule'
    # it runs as written: the folders of this shell travel on its command line
    Start-ScheduledTask -TaskName $env:MQ_CLEAN_TASK
    for ($i = 0; $i -lt 1800 -and (Test-Path $late); $i++) { Start-Sleep -Milliseconds 100 }
    Assert-True (-not (Test-Path $late)) 'schedule: the task cleans the machines of this folder'
    for ($i = 0; $i -lt 1200 -and (Get-ScheduledTask -TaskName $env:MQ_CLEAN_TASK).State -eq 'Running'; $i++) { Start-Sleep -Milliseconds 100 }
    [void](Invoke-Clean @('unschedule'))
    Assert-True ($null -eq (Get-ScheduledTask -TaskName $env:MQ_CLEAN_TASK -ErrorAction SilentlyContinue)) 'unschedule: the task is gone'
    Assert-Match (Invoke-Clean @('unschedule')).Text 'no scheduled task' 'unschedule twice is no error'
} finally {
    Unregister-ScheduledTask -TaskName $env:MQ_CLEAN_TASK -Confirm:$false -ErrorAction SilentlyContinue
    $env:MQ_CLEAN_TASK = $null
    # (junctions first: a recursive delete of PowerShell 5.1 would go through them)
    foreach ($j in "$root\wt\linked-88888888", "$root\cache\npm") { if (Test-Path -LiteralPath $j) { [IO.Directory]::Delete($j) } }
}
Complete-Tests
