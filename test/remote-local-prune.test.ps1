# The agent's prune (only what we made), its `git gc` (bounds, locks, free space, clocks), the console input encoding and the sync guard for untracked files.
#   powershell -NoProfile -File test\remote-local-prune.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    [void](Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"')))      # the worktree's folder, its owner marker and repo.git

    # 13. prune only what we made: a folder without our marker (bench), one of another repository, and the current worktree stay
    foreach ($n in 'bench', 'gone', 'other-repo', 'other-clone', 'copied', 'old-marker') { New-Item -ItemType Directory -Force "$root\wt\$n" | Out-Null; Set-Content "$root\wt\$n\file.txt" 'x' }
    [IO.File]::WriteAllText("$root\wt\gone\.mq-owner", "repo=$repoId`npath=c:\no\such\worktree`nclone=$cloneDir`nname=gone`n")
    [IO.File]::WriteAllText("$root\wt\other-repo\.mq-owner", "repo=0000000000000000000000000000000000000000`npath=c:\no\such\other`nclone=$cloneDir`nname=other-repo`n")
    # a second clone of the same repository (same first commit, another common git dir), a hand-copied folder (its marker names another
    # folder), and a marker of the old format (no clone, no name): none of them is ours to delete
    [IO.File]::WriteAllText("$root\wt\other-clone\.mq-owner", "repo=$repoId`npath=c:\no\such\worktree`nclone=c:\other\clone\.git`nname=other-clone`n")
    [IO.File]::WriteAllText("$root\wt\copied\.mq-owner", "repo=$repoId`npath=c:\no\such\worktree`nclone=$cloneDir`nname=gone`n")
    [IO.File]::WriteAllText("$root\wt\old-marker\.mq-owner", "repo=$repoId`npath=c:\no\such\worktree`n")
    # a junction inside a folder points at a big file elsewhere: the size walk must not follow it
    $bigDir = Join-Path $work 'big'; New-Item -ItemType Directory $bigDir | Out-Null
    $fsb = [IO.File]::Create("$bigDir\big.bin"); $fsb.SetLength(60MB); $fsb.Dispose()
    cmd /c mklink /J "$root\wt\gone\link" "$bigDir" | Out-Null
    $sz = Invoke-Agent $m 'prune' ([ordered]@{ KeepB64 = $keepB64; Repo = $repoId; Clone = $cloneDir; Leased = ''; BudgetGb = 0; Apply = 0 }) 120
    $goneMb = if ($sz.Out -match '(?m)^WT\|gone\|(\d+)\|') { [int]$Matches[1] } else { -1 }
    Check "prune: the size walk does not follow a junction (gone is $goneMb MB, not 60)" ($goneMb -ge 0 -and $goneMb -lt 5)
    Check 'prune: the current worktree has its owner marker (the runner wrote it, with the controller''s name)' ((Read-File "$root\wt\$wtName\.mq-owner") -match "repo=$repoId" -and (Read-File "$root\wt\$wtName\.mq-owner") -match "(?m)^controller=$([regex]::Escape((Get-ControllerName)))$")
    $r = Invoke-Agent $m 'prune' (Get-PruneVars 0) 120
    Check 'prune (list): gone is stale, bench and other-repo are foreign, nothing deleted' ($r.Code -eq 0 -and (Get-WtLine $r.Out 'gone') -match '\|stale\|0$' -and (Get-WtLine $r.Out 'bench') -match '\|foreign\|0$' -and (Get-WtLine $r.Out 'other-repo') -match '\|foreign\|0$' -and (Test-Path "$root\wt\gone") -and $r.Out -match 'RC-OK pruned')
    $r = Invoke-Agent $m 'prune' (Get-PruneVars 1) 120
    Check 'prune -Apply: deletes only the folder with our marker whose worktree is gone' ($r.Code -eq 0 -and -not (Test-Path "$root\wt\gone") -and (Get-WtLine $r.Out 'gone') -match '\|stale\|1$' -and (Test-Path "$root\wt\bench\file.txt") -and (Test-Path "$root\wt\other-repo\file.txt") -and (Test-Path "$root\wt\$wtName\.mq-owner"))
    Check 'prune: the junction target survived (the delete never followed the junction)' (Test-Path "$bigDir\big.bin")
    Check 'prune: a second clone of the same repository, a hand-copied folder and an old-format marker are foreign and stay' ((Test-Path "$root\wt\other-clone\file.txt") -and (Test-Path "$root\wt\copied\file.txt") -and (Test-Path "$root\wt\old-marker\file.txt") -and (Get-WtLine $r.Out 'other-clone') -match '\|foreign\|0$' -and (Get-WtLine $r.Out 'copied') -match '\|foreign\|0$' -and (Get-WtLine $r.Out 'old-marker') -match '\|foreign\|0$')
    $ownerText = Read-File "$root\wt\$wtName\.mq-owner"
    $markerOk = ($ownerText -match "(?m)^clone=$([regex]::Escape($cloneDir))$" -and $ownerText -match "(?m)^name=$([regex]::Escape($wtName))$")
    Check 'prune: the clone and the folder name are in the marker the runner writes' $markerOk
    if (-not $markerOk) { Write-Host "  marker text of $root\wt\${wtName}: [$($ownerText -replace "`r", '\r' -replace "`n", '\n')]"; Write-Host "  expected clone=[$cloneDir] name=[$wtName]" }
    Remove-Item -Recurse -Force "$root\wt\other-clone", "$root\wt\copied", "$root\wt\old-marker" -ErrorAction SilentlyContinue

    # 13d. other controllers, as `mq clean`: their folders are never touched by either rule, nor counted; an unnamed one goes by age only
    $me = Get-ControllerName
    $curPath = [regex]::Match((Read-File "$root\wt\$wtName\.mq-owner"), '(?m)^path=(.*?)\r?$').Groups[1].Value
    function New-Marked([string]$n, [string]$path, [string]$by) {
        New-Item -ItemType Directory -Force "$root\wt\$n" | Out-Null; Set-Content "$root\wt\$n\file.txt" 'x'
        [IO.File]::WriteAllText("$root\wt\$n\.mq-owner", "repo=$repoId`npath=$path`nclone=$cloneDir`nname=$n`ncontroller=$by`n")
    }
    New-Marked 'theirs' 'c:\no\such\worktree' 'OTHER-PC'
    New-Marked 'unnamed' 'c:\no\such\worktree' ''
    New-Marked 'mine' 'c:\no\such\worktree' $me.ToLowerInvariant()
    New-Marked 'mine-short' 'c:\no\such\worktree' ([Environment]::MachineName)
    New-Marked 'unnamed-old' $curPath ''
    (Get-Item "$root\wt\unnamed-old").LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-8)
    New-Marked 'theirs-big' $curPath 'OTHER-PC'
    $fsb = [IO.File]::Create("$root\wt\theirs-big\big.bin"); $fsb.SetLength(1100MB); $fsb.Dispose()      # over the budget of 1 GB alone, and the least recently used
    (Get-Item "$root\wt\theirs-big").LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-2)
    $r = Invoke-Agent $m 'prune' (Get-PruneVars 0) 120
    Check 'prune, no controller name sent (an older controller): no name is judged (theirs is stale)' ((Get-WtLine $r.Out 'theirs') -match '\|stale\|0$')
    $ctlV = Get-PruneVars 1; $ctlV['BudgetGb'] = 1; $ctlV['Controller'] = $me; $ctlV['KeepSec'] = [long]604800; $ctlV['CtlNow'] = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 2 * 86400
    $r = Invoke-Agent $m 'prune' $ctlV 120
    Check 'prune: with the two clocks days apart an unnamed folder does not go by age' ((Get-WtLine $r.Out 'unnamed-old') -match '\|keep\|0$')
    $ctlV['CtlNow'] = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    New-Marked 'mine' 'c:\no\such\worktree' $me.ToLowerInvariant()
    $r = Invoke-Agent $m 'prune' $ctlV 120
    Check "prune: another controller's folders survive the 'worktree gone' rule and the budget rule, and are not counted (the current worktree stays)" ((Get-WtLine $r.Out 'theirs') -match '\|foreign\|0$' -and (Get-WtLine $r.Out 'theirs-big') -match '\|foreign\|0$' -and (Get-WtLine $r.Out $wtName) -match '\|keep\|0$' -and (Test-Path "$root\wt\theirs\file.txt") -and (Test-Path "$root\wt\theirs-big\big.bin"))
    Check "prune: an unnamed folder is not stale though its worktree is gone; one not used for KeepSec goes" ((Get-WtLine $r.Out 'unnamed') -match '\|keep\|0$' -and (Test-Path "$root\wt\unnamed\file.txt") -and (Get-WtLine $r.Out 'unnamed-old') -match '\|old\|1$' -and -not (Test-Path "$root\wt\unnamed-old") -and -not (Test-Path "$root\wt\mine") -and -not (Test-Path "$root\wt\mine-short"))
    Remove-Item -Recurse -Force "$root\wt\theirs", "$root\wt\theirs-big", "$root\wt\unnamed" -ErrorAction SilentlyContinue

    # 13b. QP: -Apply also runs `git gc --auto` in repo.git (bounded; a failure is a line, not an error); without -Apply no gc runs. The proof that git ran it is a pre-auto-gc hook (git calls it
    # only when an auto gc is needed: gc.auto = 1 and more than one loose object in objects\17, which 3000 blobs make certain): it writes a marker and refuses the gc, so the repository stays as it was.
    $gcGit = "$root\repo.git"
    Check 'prune gc: the machine has its repo.git' (Test-Path "$gcGit\HEAD")
    $blobDir = Join-Path $work 'gcblobs'; New-Item -ItemType Directory -Force $blobDir | Out-Null
    $blobList = foreach ($bn in 1..3000) { $bp = "$blobDir\b$bn.txt"; [IO.File]::WriteAllText($bp, "gc blob $bn"); $bp }
    [IO.File]::WriteAllText("$work\gcblobs.lst", (($blobList -join "`n") + "`n"))
    & { $ErrorActionPreference = 'Continue'; cmd /c "git --git-dir `"$gcGit`" hash-object -w --stdin-paths < `"$work\gcblobs.lst`" > nul" *> $null; git --git-dir $gcGit config gc.auto 1 *> $null }
    $gcMarker = "$work\gc-ran.txt"
    New-Item -ItemType Directory -Force "$gcGit\hooks" | Out-Null
    $gcThreads = "$work\gc-threads.txt"; $gcPrio = "$work\gc-priority.txt"
    [IO.File]::WriteAllText("$gcGit\hooks\pre-auto-gc", "#!/bin/sh`necho ran > '$($gcMarker -replace '\\', '/')'`ngit config pack.threads > '$($gcThreads -replace '\\', '/')'`nexit 1`n")
    $g0 = Invoke-Agent $m 'prune' (Get-PruneVars 0) 120
    Check 'prune gc: without -Apply no git gc runs (no GC line, the hook did not run)' ($g0.Code -eq 0 -and $g0.Out -notmatch '(?m)^GC\|' -and -not (Test-Path $gcMarker) -and $g0.Out -match 'RC-OK pruned')
    $g1v = Get-PruneVars 1; $g1v['TestPrunePriorityFile'] = $gcPrio
    $g1 = Invoke-Agent $m 'prune' $g1v 120
    Check 'prune gc: -Apply runs git gc --auto in repo.git (the pre-auto-gc hook ran) and reports GC|ok' ($g1.Code -eq 0 -and (Test-Path $gcMarker) -and $g1.Out -match '(?m)^GC\|ok\r?$' -and $g1.Out -match 'RC-OK pruned')
    # Q7t S3: the unattended prune runs beside jobs: the agent is BelowNormal (git inherits it) and git packs with 2 threads (the hook reads the `-c` option through git's own environment)
    Check "prune load (Q7t S3): the agent ran at BelowNormal priority ($(Read-File $gcPrio)) and gc with pack.threads=2 (the hook saw '$(Read-File $gcThreads)')" ((Read-File $gcPrio) -eq 'BelowNormal' -and (Read-File $gcThreads) -eq '2')
    & { $ErrorActionPreference = 'Continue'; git --git-dir $gcGit config gc.auto notanumber *> $null }
    $g2 = Invoke-Agent $m 'prune' (Get-PruneVars 1) 120
    Check 'prune gc: a git gc that fails is a line (GC|failed|exit N) and the prune still ends RC-OK' ($g2.Code -eq 0 -and $g2.Out -match '(?m)^GC\|failed\|exit \d+\r?$' -and $g2.Out -match 'RC-OK pruned')
    # Q7t S1 (disk): a gc that was ended leaves objects\pack\tmp_pack_* (git removes it only after 2 weeks). Before gc the prune deletes the ones older than an hour (tmp_pack_*, tmp_idx_*, .tmp-*-pack*,
    # objects\tmp_obj_*), never a younger one (a push in flight writes its own); without -Apply nothing is deleted. A disk with less free than the objects' size + 1 GB skips the gc (the hook TestGcFreeMb is the reading).
    & { $ErrorActionPreference = 'Continue'; git --git-dir $gcGit config gc.auto 1 *> $null }
    $tmpOld = @("$gcGit\objects\pack\tmp_pack_old", "$gcGit\objects\pack\tmp_idx_old", "$gcGit\objects\pack\.tmp-1-pack-old", "$gcGit\objects\tmp_obj_old")
    $tmpNew = @("$gcGit\objects\pack\tmp_pack_new", "$gcGit\objects\tmp_obj_new")
    New-Item -ItemType Directory -Force "$gcGit\objects\pack" | Out-Null
    foreach ($f in $tmpOld + $tmpNew) { [IO.File]::WriteAllText($f, 'x') }
    foreach ($f in $tmpOld) { [IO.File]::SetLastWriteTimeUtc($f, [DateTime]::UtcNow.AddHours(-2)) }
    [void](Invoke-Agent $m 'prune' (Get-PruneVars 0) 120)
    Check 'prune temp (Q7t S1): without -Apply no temporary file is deleted' (@($tmpOld | Where-Object { -not (Test-Path -LiteralPath $_) }).Count -eq 0)
    [void](Invoke-Agent $m 'prune' (Get-PruneVars 1) 120)
    Check 'prune temp (Q7t S1): -Apply deletes the temporary packs, indexes and objects older than an hour and keeps the younger ones' (@($tmpOld | Where-Object { Test-Path -LiteralPath $_ }).Count -eq 0 -and @($tmpNew | Where-Object { -not (Test-Path -LiteralPath $_) }).Count -eq 0)
    Remove-Item -LiteralPath $gcMarker -Force -ErrorAction SilentlyContinue
    $lowV = Get-PruneVars 1; $lowV['TestGcFreeMb'] = 100
    $low = Invoke-Agent $m 'prune' $lowV 120
    Check "prune low disk (Q7t S1): 100 MB free is less than the objects + 1024 MB: GC|skipped|low disk, git gc did not run, the prune ends RC-OK ($(($low.Out -split "`r?`n" | Where-Object { $_ -like 'GC|*' }) -join ' '))" ($low.Out -match '(?m)^GC\|skipped\|low disk' -and -not (Test-Path $gcMarker) -and $low.Out -match 'RC-OK pruned')
    $freeV = Get-PruneVars 1; $freeV['TestGcFreeMb'] = 10000000
    $free = Invoke-Agent $m 'prune' $freeV 120
    Check 'prune low disk (Q7t S1): plenty free: gc runs again (GC|ok, the hook ran)' ($free.Out -match '(?m)^GC\|ok\r?$' -and (Test-Path $gcMarker))
    # (the bound of a gc that never ends, Q7t N6 and Q8t 1: test\remote-local-gc-bound.test.ps1)
    # Q8t 2: the lock files a killed gc left (gc.pid.lock, objects\info\commit-graph.lock, objects\info\commit-graphs\*.lock, objects\pack\multi-pack-index.lock) are swept when older than an hour, never a younger
    # one. The hook lets the gc go on (exit 0), so a stale gc.pid.lock would make it fail with 128 (git dies on a lock file that exists). The gc packs the 3000 blobs: this is the last case that needs them.
    $lkOld = @("$gcGit\gc.pid.lock", "$gcGit\objects\info\commit-graph.lock", "$gcGit\objects\info\commit-graphs\graph-old.lock", "$gcGit\objects\pack\multi-pack-index.lock")
    New-Item -ItemType Directory -Force "$gcGit\objects\info\commit-graphs" | Out-Null
    foreach ($f in $lkOld) { [IO.File]::WriteAllText($f, 'x'); [IO.File]::SetLastWriteTimeUtc($f, [DateTime]::UtcNow.AddHours(-2)) }
    [IO.File]::WriteAllText("$gcGit\hooks\pre-auto-gc", "#!/bin/sh`necho ran > '$($gcMarker -replace '\\', '/')'`nexit 0`n")
    Remove-Item -LiteralPath $gcMarker -Force -ErrorAction SilentlyContinue
    $lk = Invoke-Agent $m 'prune' (Get-PruneVars 1) 120
    Check "prune gc locks (Q8t 2): aged gc.pid.lock, commit-graph.lock, commit-graphs\*.lock and multi-pack-index.lock are swept, the hook ran and the gc is GC|ok ($(($lk.Out -split "`r?`n" | Where-Object { $_ -like 'GC|*' }) -join ' '))" (@($lkOld | Where-Object { Test-Path -LiteralPath $_ }).Count -eq 0 -and (Test-Path $gcMarker) -and $lk.Out -match '(?m)^GC\|ok\r?$')
    # (the gc packed the blobs: new loose ones make the next auto gc needed again)
    $blob2 = foreach ($bn in 1..3000) { $bp = "$blobDir\c$bn.txt"; [IO.File]::WriteAllText($bp, "gc blob again $bn"); $bp }
    [IO.File]::WriteAllText("$work\gcblobs2.lst", (($blob2 -join "`n") + "`n"))
    & { $ErrorActionPreference = 'Continue'; cmd /c "git --git-dir `"$gcGit`" hash-object -w --stdin-paths < `"$work\gcblobs2.lst`" > nul" *> $null }
    [IO.File]::WriteAllText("$gcGit\gc.pid.lock", 'x')
    Remove-Item -LiteralPath $gcMarker -Force -ErrorAction SilentlyContinue
    $lk2 = Invoke-Agent $m 'prune' (Get-PruneVars 1) 120
    Check "prune gc locks (Q8t 2): a young gc.pid.lock stays (git refuses the gc: GC|failed|exit N, the prune ends RC-OK) ($(($lk2.Out -split "`r?`n" | Where-Object { $_ -like 'GC|*' }) -join ' '))" ((Test-Path -LiteralPath "$gcGit\gc.pid.lock") -and $lk2.Out -match '(?m)^GC\|failed\|exit \d+\r?$' -and $lk2.Out -match 'RC-OK pruned')
    Remove-Item -LiteralPath "$gcGit\gc.pid.lock" -Force -ErrorAction SilentlyContinue
    # Q8t 4: the free space is read with GetDiskFreeSpaceEx on the Root itself (a mounted folder reads its own volume, a UNC path is no drive letter): the agent's function, compiled from its text,
    # reads what an independent GetDiskFreeSpaceEx call reads for this machine's root (within 512 MB: other processes write), and an unreachable UNC path gives nothing, never an error.
    $agentAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'remote\agent.ps1'), [ref]$null, [ref]$null)
    $agentFns = @($agentAst.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Add-MqSize', 'Get-FreeBytes' }, $true) | ForEach-Object { $_.Extent.Text })
    . ([scriptblock]::Create(($agentFns -join "`n")))
    Add-Type -Namespace MqTest -Name Disk -MemberDefinition '[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool GetDiskFreeSpaceEx(string d, out ulong a, out ulong t, out ulong f);'
    [uint64]$dfA = 0; [uint64]$dfT = 0; [uint64]$dfF = 0
    $dfOk = [MqTest.Disk]::GetDiskFreeSpaceEx("$root\", [ref]$dfA, [ref]$dfT, [ref]$dfF)
    $dfAgent = Get-FreeBytes $root
    Check "disk free (Q8t 4): the agent's reading for the test root ($dfAgent) equals GetDiskFreeSpaceEx's ($dfA) within 512 MB" ($agentFns.Count -eq 2 -and $dfOk -and $null -ne $dfAgent -and [Math]::Abs([double]$dfAgent - [double]$dfA) -lt 512MB)
    $uncThrew = $false; $uncVal = 'none'
    try { $uncVal = Get-FreeBytes '\\mq-no-such-host.invalid\share' } catch { $uncThrew = $true }
    Check 'disk free (Q8t 4): a UNC path that cannot be reached gives no reading and no error' (-not $uncThrew -and $null -eq $uncVal)
    # Q9t 3: the probe's free_gb is the same reading (GetDiskFreeSpaceEx on the Root: a mounted folder or a UNC root is no drive letter), within 1 GB of the independent one
    $pkv = @{}; foreach ($l in ((Invoke-Agent $m 'probe' @{} 90).Out -split "`r?`n")) { if ($l -match '^(\w+)=(.*)$') { $pkv[$Matches[1]] = $Matches[2].Trim() } }
    $pkGb = if ("$($pkv.free_gb)" -match '^\d+$') { [int]$pkv.free_gb } else { -1 }
    Check "probe free_gb (Q9t 3): the probe's free_gb ($($pkv.free_gb)) is GetDiskFreeSpaceEx's reading ($([int]($dfA / 1GB)) GB) within 1 GB" ($dfOk -and $pkGb -ge 0 -and [Math]::Abs($pkGb - [int]($dfA / 1GB)) -le 1)
    # Q9t 4: free space that cannot be read (the hook; a compile that is refused, a full %TEMP%) is no licence to gc unchecked: GC|skipped|free space unreadable, the hook did not run
    Remove-Item -LiteralPath $gcMarker -Force -ErrorAction SilentlyContinue
    $nonV = Get-PruneVars 1; $nonV['TestGcFreeMb'] = 'none'
    $non = Invoke-Agent $m 'prune' $nonV 120
    Check "prune free space unreadable (Q9t 4): GC|skipped|free space unreadable, git gc did not run, the prune ends RC-OK ($(($non.Out -split "`r?`n" | Where-Object { $_ -like 'GC|*' }) -join ' '))" ($non.Out -match '(?m)^GC\|skipped\|free space unreadable\r?$' -and -not (Test-Path $gcMarker) -and $non.Out -match 'RC-OK pruned')
    # Q9t 1: the call's age is a Stopwatch, not the wall clock minus the process's start: a step of Get-Date (2 h forward or back) does not move what Get-CallLeftMs says (a 60 s caller, a few seconds in: 45 to 50 s left)
    $clkFn = @($agentAst.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-CallLeftMs' }, $true) | ForEach-Object { $_.Extent.Text })
    . ([scriptblock]::Create(($clkFn -join "`n")))
    $MqCallSec = 60; $script:CallClock = [Diagnostics.Stopwatch]::StartNew()
    $clk0 = Get-CallLeftMs
    function Get-Date { [DateTime]::Now.AddHours(2) }
    $clkFwd = Get-CallLeftMs
    function Get-Date { [DateTime]::Now.AddHours(-2) }
    $clkBack = Get-CallLeftMs
    Remove-Item Function:\Get-Date; Remove-Variable MqCallSec
    Check "call clock (Q9t 1): Get-CallLeftMs ($clk0 ms) does not move with a wall clock 2 h forward ($clkFwd) or 2 h back ($clkBack)" ($clkFn.Count -eq 1 -and $clk0 -gt 45000 -and $clk0 -le 50000 -and [Math]::Abs($clkFwd - $clk0) -lt 2000 -and [Math]::Abs($clkBack - $clk0) -lt 2000)
    # Q10t M1: when Add-Type cannot compile (a full %TEMP%) the reading is the drive's own counter, not nothing: Get-FreeBytes with Add-MqSize that throws is a number within 1 GB of
    # GetDiskFreeSpaceEx's (nothing before: the probe's free_gb was empty, the admission skipped the disk check). A root that is no drive letter still reads nothing.
    function Add-MqSize { throw 'test: Add-Type refused' }
    $noAt = Get-FreeBytes $root; $noAtUnc = Get-FreeBytes '\\mq-no-such-host.invalid\share'
    . ([scriptblock]::Create(($agentFns -join "`n")))      # the real Add-MqSize again
    Check "disk free (Q10t M1): with Add-Type refused Get-FreeBytes ($noAt) is a number within 1 GB of GetDiskFreeSpaceEx's ($dfA); a UNC root reads nothing" ($dfOk -and $null -ne $noAt -and $noAt -is [long] -and [Math]::Abs([double]$noAt - [double]$dfA) -lt 1GB -and $null -eq $noAtUnc)
    # ... and end to end: TEMP and TMP point at a folder that does not exist (the compile writes there): the probe's free_gb is a number within 1 GB, and the prune (whose size walks need the compile too) still ends RC-OK
    $noDrive = [char[]]'ZYXWVUTSRQPONM' | Where-Object { -not (Test-Path -LiteralPath "${_}:\") } | Select-Object -First 1
    $keepTmp = @($env:TEMP, $env:TMP); $env:TEMP = $env:TMP = "${noDrive}:\mq-no-such-temp"
    try {
        $tkv = @{}; foreach ($l in ((Invoke-Agent $m 'probe' @{} 90).Out -split "`r?`n")) { if ($l -match '^(\w+)=(.*)$') { $tkv[$Matches[1]] = $Matches[2].Trim() } }
        Remove-Item -LiteralPath $gcMarker -Force -ErrorAction SilentlyContinue
        $tnon = Invoke-Agent $m 'prune' (Get-PruneVars 1) 120
    } finally { $env:TEMP = $keepTmp[0]; $env:TMP = $keepTmp[1] }
    $tkGb = if ("$($tkv.free_gb)" -match '^\d+$') { [int]$tkv.free_gb } else { -1 }
    Check "probe free_gb (Q10t M1): TEMP on a drive that does not exist (${noDrive}:), Add-Type cannot compile: the probe's free_gb ($($tkv.free_gb)) is a number within 1 GB of GetDiskFreeSpaceEx's ($([int]($dfA / 1GB)) GB)" ($dfOk -and $tkGb -ge 0 -and [Math]::Abs($tkGb - [int]($dfA / 1GB)) -le 1)
    Check "prune, no compile (Q10t M1): the size walks fall back to cmdlets: the prune lists its worktrees (WT lines) and ends RC-OK with a GC line (it died at the first size walk) ($(($tnon.Out -split "`r?`n" | Where-Object { $_ -like 'GC|*' }) -join ' '); code $($tnon.Code) $($tnon.Err.Trim()))" ($tnon.Out -match '(?m)^WT\|' -and $tnon.Out -match '(?m)^GC\|' -and $tnon.Out -match 'RC-OK pruned')
    # Q10t L1: the call's clock starts when the bootstrap started, not when the script arrived: the script is held back 8 s (a slow ssh handshake, a stalled link) in a 60 s caller (watchdog 80 s): Get-CallLeftMs says
    # 60 - 10 - the 8 s less the PowerShell start (at most 5 s of it), not 50
    $lateText = (Get-WatchdogText $m 80) + (Get-AgentScript $m 'probe' @{})
    $lateCut = $lateText.IndexOf('switch ($Action) {')
    $lateText = $lateText.Substring(0, $lateCut) + "`nOut-Line ('LEFT=' + (Get-CallLeftMs))`n"
    $lateCall = Get-CallArgs $m $false
    $latePsi = New-Object Diagnostics.ProcessStartInfo $lateCall.File, $lateCall.Args
    $latePsi.RedirectStandardInput = $true; $latePsi.RedirectStandardOutput = $true; $latePsi.RedirectStandardError = $true; $latePsi.UseShellExecute = $false; $latePsi.CreateNoWindow = $true
    $lateP = New-Object Diagnostics.Process; $lateP.StartInfo = $latePsi; Start-ProcessPlainStdin $lateP
    $lateOut = $lateP.StandardOutput.ReadToEndAsync(); $lateErr = $lateP.StandardError.ReadToEndAsync()
    try {
        [void]$lateP.WaitForExit(8000)      # (the process stays: it is waiting for the script)
        $lateBytes = ConvertTo-CallBytes $m $lateText
        $lateP.StandardInput.BaseStream.Write($lateBytes, 0, $lateBytes.Length); $lateP.StandardInput.Close()
        if (-not $lateP.WaitForExit(60000)) { try { $lateP.Kill() } catch { } }
    } finally { if (-not $lateP.HasExited) { try { $lateP.Kill() } catch { } } }
    $lateLeft = if ($lateOut.Wait(10000) -and $lateOut.Result -match '(?m)^LEFT=(-?\d+)') { [int]$Matches[1] } else { -1 }
    Check "call clock (Q10t L1): the script arrived 8 s late in a 60 s caller: Get-CallLeftMs ($lateLeft ms) is 30 to 47 s (about 49.7 s when the clock starts after the script arrived)" ($lateCut -gt 0 -and $lateLeft -gt 30000 -and $lateLeft -le 47000)
    Remove-Item -LiteralPath "$gcGit\hooks\pre-auto-gc" -Force -ErrorAction SilentlyContinue
    # (the 3000 blobs above are unreachable: packed away and pruned now, so that no later push finds repo.git over git's own auto-gc threshold)
    & { $ErrorActionPreference = 'Continue'; git --git-dir $gcGit config --unset gc.auto *> $null; git --git-dir $gcGit gc --prune=now --quiet *> $null }

    # 13c. A taskkill that writes to stderr (the process is gone, a child cannot be ended) under the agent's 'Stop' must not skip the Kill after it. The function stands for taskkill.exe; the
    # git call hangs in a ping of this suite's own size (30 echoes: it ends by itself too).
    $tkFn = $agentAst.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-GitBounded' }, $true) | ForEach-Object { $_.Extent.Text }
    . ([scriptblock]::Create($tkFn))
    function taskkill.exe { cmd.exe /c 'echo ERROR: test 1>&2' }
    try { $tkCode = try { Invoke-GitBounded @('-c', "alias.hang=!ping -n 30 -l $mk10 127.0.0.1", 'hang') '' 2000 } catch { "threw: $($_.Exception.Message)" } }
    finally { Remove-Item Function:\taskkill.exe; Get-Pings "$mk10" | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } }
    Check "git timeout (13c): a taskkill that writes to stderr does not throw: the git is ended and -1 comes back (got '$tkCode')" ($tkCode -eq -1)

    # 13b. A UTF-8 console input encoding (chcp 65001, a hosted CI runner's console) gives a redirected stdin a BOM unless the start is plain (Start-ProcessPlainStdin; the agent's Invoke-GitBounded
    # does the same inline). The encoding of THIS process's console is forced to UTF-8 here, so a regression shows on a normal console (437, 850, 1252) and not on CI only; it is put back in the finally.
    Add-Type -Namespace MqTest -Name Cp -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint GetConsoleCP();'
    $bomKeep = $null; $bomCanSet = $true
    try { $bomKeep = [Console]::InputEncoding; [Console]::InputEncoding = [Text.Encoding]::UTF8 } catch { $bomCanSet = $false }
    if (-not $bomCanSet) { Write-Host 'SKIP: console input encoding (13b): this process has no console whose encoding can be set' } else {
        try {
            $bomRepo = Join-Path $work 'bomrepo'; New-Item -ItemType Directory $bomRepo | Out-Null
            & { $ErrorActionPreference = 'Continue'; git -C $bomRepo init -q *> $null; git -C $bomRepo -c user.name=t -c user.email=t@t commit -q --allow-empty -m init *> $null; git -C $bomRepo update-ref refs/heads/bom1 HEAD *> $null; git -C $bomRepo update-ref refs/heads/bom2 HEAD *> $null; git -C $bomRepo update-ref refs/heads/bom3 HEAD *> $null }
            $bomText = $agentAst.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-GitBounded' }, $true) | ForEach-Object { $_.Extent.Text }
            . ([scriptblock]::Create($bomText))
            $bomRef = { param($n) & { $ErrorActionPreference = 'Continue'; "$(git -C $bomRepo rev-parse --verify -q "refs/heads/$n" 2>$null)".Trim() } }
            # a UTF-8 console: the call reaches the worker's script whole (a BOM before the base64 bootstrap ended every call with 1), the console's encoding is the one it was
            $bomR = Invoke-RemoteText $m 'Write-Output "bom-ok"' 60
            Check "console input encoding (13b): with a UTF-8 console Invoke-RemoteText gets through (code $($bomR.Code), '$($bomR.Out.Trim())' $($bomR.Err.Trim())) and the console's encoding keeps its preamble" ($bomR.Code -eq 0 -and $bomR.Out -match 'bom-ok' -and [Console]::InputEncoding.GetPreamble().Length -eq 3)
            # the agent's git call: `update-ref --stdin` with one delete line (git read a BOM as part of the command, `unknown command`)
            $bomG = Invoke-GitBounded @('-C', $bomRepo, 'update-ref', '--stdin') "delete refs/heads/bom1`n" 30000
            Check "console input encoding (13b): with a UTF-8 console Invoke-GitBounded's update-ref --stdin deletes the ref (code $bomG) and the console's encoding keeps its preamble" ($bomG -eq 0 -and -not (& $bomRef 'bom1') -and (& $bomRef 'bom2') -and [Console]::InputEncoding.GetPreamble().Length -eq 3)
            # a console without a preamble (437) is left alone: its code page is the same after the call (the agent used to set UTF-8 on every call: 437 became 65001)
            [Console]::InputEncoding = [Text.Encoding]::GetEncoding(437)
            $bomCp0 = [MqTest.Cp]::GetConsoleCP()
            $bomG2 = Invoke-GitBounded @('-C', $bomRepo, 'update-ref', '--stdin') "delete refs/heads/bom2`n" 30000
            Check "console input encoding (13b): a 437 console keeps its code page across Invoke-GitBounded ($bomCp0 before, $([MqTest.Cp]::GetConsoleCP()) after; code $bomG2)" ($bomCp0 -eq 437 -and [MqTest.Cp]::GetConsoleCP() -eq 437 -and $bomG2 -eq 0 -and -not (& $bomRef 'bom2'))
            $bomR2 = Invoke-RemoteText $m 'Write-Output "bom-ok"' 60
            Check "console input encoding (13b): a 437 console keeps its code page across Invoke-RemoteText (code $($bomR2.Code); $([MqTest.Cp]::GetConsoleCP()) after)" ($bomR2.Code -eq 0 -and $bomR2.Out -match 'bom-ok' -and [MqTest.Cp]::GetConsoleCP() -eq 437)
            # no console (the setter throws) and a UTF-8 getter: the BOM cannot be removed, so the call is not started: 255 with the reason. A getter without a preamble starts it as it is.
            $bomNo = & {
                function Get-ConsoleInputEncoding { [Text.Encoding]::UTF8 }
                function Set-ConsoleInputEncoding([Text.Encoding]$e) { throw 'test: no console' }
                Invoke-RemoteText $m 'Write-Output "bom-ok"' 60
            }
            Check "console input encoding (13b): a BOM that cannot be removed (no console) ends the call before it starts: 255 'rc: the console input encoding adds a BOM and cannot be changed (no console)' (code $($bomNo.Code); '$($bomNo.Err.Trim())')" ($bomNo.Code -eq 255 -and $bomNo.Err -eq 'rc: the console input encoding adds a BOM and cannot be changed (no console)' -and -not $bomNo.Out)
            $bomPlain = & {
                function Get-ConsoleInputEncoding { [Text.Encoding]::GetEncoding(437) }
                function Set-ConsoleInputEncoding([Text.Encoding]$e) { throw 'test: no console' }
                Invoke-RemoteText $m 'Write-Output "bom-ok"' 60
            }
            Check "console input encoding (13b): an encoding without a preamble that cannot be set is no reason to refuse (code $($bomPlain.Code))" ($bomPlain.Code -eq 0 -and $bomPlain.Out -match 'bom-ok')
        } finally { try { [Console]::InputEncoding = $bomKeep } catch { } }
    }

    # 14. the sync commit refuses files that must not travel (a scratch repository; objects counted before and after)
    $scratch = Join-Path $work 'scratch'; New-Item -ItemType Directory $scratch | Out-Null
    git -C $scratch init -q; Set-Content "$scratch\a.txt" 'a'; git -C $scratch add -A | Out-Null; git -C $scratch -c user.name=t -c user.email=t@t commit -q -m init
    Set-Content "$scratch\tool.exe" 'MZ'
    $objs = { @(Get-ChildItem "$scratch\.git\objects" -Recurse -File).Count }
    $n0 = & $objs
    $dry = @('-DryRun', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"')
    $r = Wait-Remote (Start-Remote $dry $scratch)
    Check 'untracked guard: an untracked tool.exe stops the sync (exit 1, named), no new git object' ($r.Code -eq 1 -and $r.Out -match 'tool\.exe' -and (& $objs) -eq $n0)
    $r = Wait-Remote (Start-Remote (@('-AllowUntracked', 'tool.exe') + $dry) $scratch)
    Check 'untracked guard: -AllowUntracked <glob> lets it through' ($r.Code -eq 0 -and $r.Out -match 'sync commit')
    Remove-Item "$scratch\tool.exe"
    Set-Content "$scratch\.env.local" 'k=v'
    $r = Wait-Remote (Start-Remote $dry $scratch)
    Check 'untracked guard: .env* is refused' ($r.Code -eq 1 -and $r.Out -match '\.env\.local')
    Remove-Item "$scratch\.env.local"
    $fs = [IO.File]::Create("$scratch\big.bin"); $fs.SetLength(21MB); $fs.Dispose()
    $r = Wait-Remote (Start-Remote $dry $scratch)
    Check 'untracked guard: a file over 20 MB is refused' ($r.Code -eq 1 -and $r.Out -match 'big\.bin')
    Remove-Item "$scratch\big.bin"; Set-Content "$scratch\notes.txt" 'fine'
    $r = Wait-Remote (Start-Remote $dry $scratch)
    Check 'untracked guard: an ordinary untracked file goes through' ($r.Code -eq 0)

} finally { Remove-Fixture }
Complete-Tests
