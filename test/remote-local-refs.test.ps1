# Every run has refs of its own and tests the commit it was given; per-run and shared worktree folders.
#   powershell -NoProfile -File test\remote-local-refs.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    Initialize-Race; Initialize-Seed
    # 28. every run has refs of its own, and a run tests the commit it was given (docs/transport/sync.md, "Sync"); a class that builds nothing runs in a folder per run (`Checkout = 'per-run'`, docs/scheduler.md).
    #     Machine `par`: this test's root, room for 4 runs. The command writes a mark (its tree and commit) when it starts and goes on once its `go` file exists; the runner's test hook
    #     `HOLD_SYNC` keeps a run pushed and started but not fetched until `sync-go` is in its run folder. Every wait is for a file or a state, never a time.
    # the refs the earlier cases left (runners killed outright cannot clean up; the prune does): said here with how each of those runs ended, so a leak of a graceful end shows
    foreach ($lr in @(Get-RunRefs)) { $lid = $lr -replace '^refs/heads/wip-run/', ''; Write-Host "note: ref left by an earlier case: $lr (exit $(Read-File "$root\run\$lid\exit"), infra: $(Read-File "$root\run\$lid\infra"))" }

    # a second run of the worktree pushes while the first is pushed but not fetched: the first still tests its own commit (before the fix both used wip/<key>, and the first one ran the second's tree)
    Set-Content "$w28\tree.txt" 'ONE'
    $ra = Start-Held 'raceA' $goOpen @() $hold
    Check 'race: the first run is pushed and started, held before its fetch' (Wait-Until { (Get-RunState $ra) -eq 'syncing' } 60)
    Set-Content "$w28\tree.txt" 'TWO'
    $rb = Start-Held 'raceB' $goOpen
    Check "race: the second run (same worktree, another tree) is pushed meanwhile and waits for the worktree's folder" ((Wait-Until { (Get-RunState $rb) -eq 'waiting-worktree' } 60) -and $ra.Job.commit -and $rb.Job.commit -and $ra.Job.commit -ne $rb.Job.commit)
    Check "race: the two runs have refs of their own ($($ra.Job.ref), $($rb.Job.ref))" ($ra.Job.ref -eq "wip-run/$($ra.Run)" -and $rb.Job.ref -eq "wip-run/$($rb.Run)")
    Set-Content "$($ra.Dir)\sync-go" 'go'
    $oa = Wait-Remote $ra.P 120; $ob = Wait-Remote $rb.P 120
    Check "race: the first run tests ITS tree and commit (TREE=ONE, HEAD=$($ra.Job.commit)), exit $($oa.Code)" ($oa.Code -eq 0 -and $oa.Out -match 'TREE=ONE' -and $oa.Out -notmatch 'TREE=TWO' -and $ra.Job.commit -and $oa.Out -match "HEAD=$($ra.Job.commit)")
    Check "race: the second run tests its own (TREE=TWO, HEAD=$($rb.Job.commit)), exit $($ob.Code)" ($ob.Code -eq 0 -and $ob.Out -match 'TREE=TWO' -and $rb.Job.commit -and $ob.Out -match "HEAD=$($rb.Job.commit)")
    # (the refs of runs the earlier cases killed outright stay: only the prune deletes those; these two ended in order)
    Check "race: the runners deleted the refs of their runs (left: $((Get-RunRefs) -join ' '))" (@(Get-RunRefs) -notcontains "refs/heads/$($ra.Job.ref)" -and @(Get-RunRefs) -notcontains "refs/heads/$($rb.Job.ref)" -and $ra.Job.ref -and $rb.Job.ref)

    # a run whose ref was overwritten (by anything) before its fetch does not run the other commit: infrastructure, with the reason, the command never starts, the ref is deleted all the same
    Set-Content "$w28\tree.txt" 'THREE'
    $rt = Start-Held 'tamper' $goOpen @() $hold
    Check 'sha: a run is held before its fetch' (Wait-Until { (Get-RunState $rt) -eq 'syncing' } 60)
    & { $ErrorActionPreference = 'Continue'; git -C $w28 push -q --force "$root\repo.git" "HEAD:refs/heads/$($rt.Job.ref)" *> $null }
    $marker = "$root\wt\$($rt.Job.worktree)\.mq-owner"
    Remove-Item -LiteralPath $marker -ErrorAction SilentlyContinue
    Set-Content "$($rt.Dir)\sync-go" 'go'
    $ot = Wait-Remote $rt.P 120
    Check "sha: the ref holds another commit at the fetch: exit 3, infrastructure, 'not at the commit this run was given' with both shas, the command never ran (exit $($ot.Code))" ($ot.Code -eq 3 -and $ot.Out -match 'infrastructure: runner error: the checkout is at ''[0-9a-f]{40}'', not at the commit this run was given \(''[0-9a-f]{40}''' -and $ot.Out -notmatch 'TREE=' -and -not (Test-Path (Join-Path $work 'tamper.mark')))
    Check 'sha: a run that fails right after its checkout still leaves the owner marker' ($rt.Job.worktree -and (Read-File $marker) -match '(?m)^controller=.')
    Check 'sha: and the run''s ref is gone' ($rt.Job.ref -and @(Get-RunRefs) -notcontains "refs/heads/$($rt.Job.ref)")

    # leftovers: the prune deletes the refs of a dead run and of the older layout once their commit is a day old (-Apply only), and leaves a young one
    $oldRefs = @('wip/old-layout-x', 'wipsub/old-layout-x/0123456789abcdef', 'wip-run/20200101-000000-dead', 'wipsub-run/20200101-000000-dead/0123456789abcdef')
    $env:GIT_COMMITTER_DATE = '2020-01-01T00:00:00'
    try { & { $ErrorActionPreference = 'Continue'; git -C $seed -c user.name=t -c user.email=t@t commit -q --allow-empty -m old *> $null } } finally { Remove-Item Env:GIT_COMMITTER_DATE -ErrorAction SilentlyContinue }
    & { $ErrorActionPreference = 'Continue'
        foreach ($rf in $oldRefs) { git -C $seed push -q --force "$root\repo.git" "HEAD:refs/heads/$rf" *> $null }
        git -C $seed -c user.name=t -c user.email=t@t commit -q --allow-empty -m young *> $null
        git -C $seed push -q --force "$root\repo.git" "HEAD:refs/heads/wip-run/29990101-000000-beef" *> $null }
    # (a ref git cannot read makes for-each-ref warn on stderr, which under the agent's 'Stop' skipped the whole deletion; the file is there for the prune only)
    $brokenDir = "$root\repo.git\refs\heads\wip-run\broken"
    $setBroken = { New-Item -ItemType Directory -Force $brokenDir | Out-Null; Set-Content "$brokenDir\x" 'not a sha' }
    & $setBroken
    $pDry = (Invoke-Agent $m 'prune' (Get-PruneVars 0) 120).Out
    Remove-Item -Recurse -Force $brokenDir
    $stillThere = @(& git --git-dir "$root\repo.git" for-each-ref --format='%(refname)' refs/heads/ 2>$null)
    Check 'prune refs: without -Apply nothing is deleted and the stale refs are counted (REFS|4|stale)' ($pDry -match '(?m)^REFS\|4\|stale' -and @($oldRefs | Where-Object { $stillThere -contains "refs/heads/$_" }).Count -eq 4)
    & $setBroken
    $pApply = (Invoke-Agent $m 'prune' (Get-PruneVars 1) 120).Out
    Remove-Item -Recurse -Force $brokenDir -ErrorAction SilentlyContinue
    $afterRefs = @(& git --git-dir "$root\repo.git" for-each-ref --format='%(refname)' refs/heads/ 2>$null)
    Check "prune refs: -Apply deletes the 4 old refs (dead run, older layout, submodule refs of both), keeps the young run ref and the hand-made wip/two-starts (REFS|4|deleted; left: $($afterRefs -join ' '))" ($pApply -match '(?m)^REFS\|4\|deleted' -and @($oldRefs | Where-Object { $afterRefs -contains "refs/heads/$_" }).Count -eq 0 -and $afterRefs -contains 'refs/heads/wip-run/29990101-000000-beef')
    & { $ErrorActionPreference = 'Continue'; git --git-dir "$root\repo.git" update-ref -d refs/heads/wip-run/29990101-000000-beef *> $null }

    # per-run folders: two runs of one worktree side by side on one machine
    $goPR = Join-Path $work 'go-perrun'
    Set-Content "$w28\tree.txt" 'ONE'
    $p1 = Start-Held 'pr1' $goPR @('-Checkout', 'per-run')
    Check 'per-run: the first run is in its command' (Wait-Until { Test-Path $p1.Mark } 90)
    Set-Content "$w28\tree.txt" 'TWO'
    $p2 = Start-Held 'pr2' $goPR @('-Checkout', 'per-run')
    Check 'per-run: the second run of the SAME worktree is in its command while the first still is' (Wait-Until { Test-Path $p2.Mark } 90)
    Check 'per-run: both runs are running at once, in folders of their own (@1 and @2), each holding the lock of its folder' ((Get-RunState $p1) -eq 'running' -and (Get-RunState $p2) -eq 'running' -and (Test-Path "$root\wt\$key28@1\.git") -and (Test-Path "$root\wt\$key28@2\.git") -and (Test-Path "$root\lock\$key28@1\pid") -and (Test-Path "$root\lock\$key28@2\pid") -and -not (Test-Path "$root\lock\$key28"))
    Check "per-run: each tests its own tree and commit (marks: $(Read-File $p1.Mark) | $(Read-File $p2.Mark))" ((Read-File $p1.Mark) -eq "ONE $($p1.Job.commit)" -and (Read-File $p2.Mark) -eq "TWO $($p2.Job.commit)" -and $p1.Job.checkout -eq 'per-run' -and $p1.Job.commit -ne $p2.Job.commit)
    Set-Content $goPR 'go'
    $o1 = Wait-Remote $p1.P 120; $o2 = Wait-Remote $p2.P 120
    Check "per-run: both end with exit 0, each log names its folder (exit $($o1.Code) / $($o2.Code))" ($o1.Code -eq 0 -and $o2.Code -eq 0 -and (Read-File "$($p1.Dir)\log") -match "per-run folder $([regex]::Escape($key28))@1" -and (Read-File "$($p2.Dir)\log") -match "per-run folder $([regex]::Escape($key28))@2" -and $o1.Out -match "DIR=.*@1" -and $o2.Out -match "DIR=.*@2")
    Check 'per-run: the folder locks are released at the end' (@(Get-ChildItem "$root\lock" -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$key28*" }).Count -eq 0)
    # the number is reused: a third run, alone, takes @1 again, and the folders stay two
    $p3 = Start-Held 'pr3' $goPR @('-Checkout', 'per-run')
    $o3 = Wait-Remote $p3.P 120
    Check "per-run: a later run reuses @1 and the number of folders stays 2 (exit $($o3.Code))" ($o3.Code -eq 0 -and (Read-File "$($p3.Dir)\log") -match "per-run folder $([regex]::Escape($key28))@1" -and @(Get-ChildItem "$root\wt" -Directory | Where-Object { $_.Name -like "$key28@*" }).Count -eq 2)
    Check 'per-run: the owner marker of a folder names the folder (prune compares it)' ((Read-File "$root\wt\$key28@2\.mq-owner") -match "(?m)^name=$([regex]::Escape($key28))@2$")
    Check 'per-run: the folders keep no tracking ref of any run' (@(& git -C "$root\wt\$key28@1" for-each-ref --format='%(refname)' refs/remotes 2>$null).Count -eq 0)

    # a shared class (the default) still waits for the worktree's one folder
    $goSh = Join-Path $work 'go-shared'
    $s1 = Start-Held 'sh1' $goSh
    Check 'shared: the first run is in its command' (Wait-Until { Test-Path $s1.Mark } 90)
    $s2 = Start-Held 'sh2' $goSh
    Check 'shared: the second run waits for the worktree (state waiting-worktree), its command has not started' ((Wait-Until { (Get-RunState $s2) -eq 'waiting-worktree' } 60) -and -not (Test-Path $s2.Mark))
    # a third one is stopped by hand while it waits (before its fetch): its runner ends gracefully and still deletes the run's ref
    $s3 = Start-Held 'sh3' $goSh
    Check 'shared: a third run waits too' (Wait-Until { (Get-RunState $s3) -eq 'waiting-worktree' } 60)
    Check 'shared: before it is stopped its ref is in repo.git' (@(Get-RunRefs) -contains "refs/heads/$($s3.Job.ref)")
    [void](Wait-Remote (Start-Remote @('-Stop', $s3.Run)) 60)
    $os3 = Wait-Remote $s3.P 120
    Check "shared: stopped by hand while it waited: exit 130, the command never ran, its ref is deleted (exit $($os3.Code))" ($os3.Code -eq 130 -and -not (Test-Path $s3.Mark) -and @(Get-RunRefs) -notcontains "refs/heads/$($s3.Job.ref)")
    Set-Content $goSh 'go'
    $os1 = Wait-Remote $s1.P 120; $os2 = Wait-Remote $s2.P 120
    Check "shared: both end with exit 0, in the one folder wt\$key28 (exit $($os1.Code) / $($os2.Code))" ($os1.Code -eq 0 -and $os2.Code -eq 0 -and $os1.Out -match [regex]::Escape("DIR=$root\wt\$key28") -and $os2.Out -match [regex]::Escape("DIR=$root\wt\$key28") -and (Read-File "$($s1.Dir)\log") -notmatch 'per-run folder')

    # a killed run: its folder lock is released (taken over: its owner is gone), and the number is the next run's
    Remove-Item $goPR -ErrorAction SilentlyContinue
    $k1 = Start-Held 'kill1' $goPR @('-Checkout', 'per-run')
    Check 'killed run: the run is in its command, holding the lock of @1' ((Wait-Until { Test-Path $k1.Mark } 90) -and (Test-Path "$root\lock\$key28@1\pid"))
    # killed by the `<pid> <start>` pair the runner wrote (never by the bare pid: a number can be reused)
    $kRec = @((Read-File "$($k1.Dir)\pid") -split '\s+'); $kPid = [int]$kRec[0]; $kStart = if ($kRec.Count -gt 1) { [long]$kRec[1] } else { 0 }
    try { $k1.P.Kill() } catch { }
    if ($kPid -gt 0 -and $kStart -gt 0 -and (Alive $kPid) -and [Math]::Abs((Get-StartTicks $kPid) - $kStart) -le 50) { Stop-Process -Id $kPid -Force -ErrorAction SilentlyContinue }
    Check 'killed run: the runner is gone (the lock of @1 is left behind with its dead owner), and its ref was deleted at the checkout' ((Wait-Until { -not (Alive $kPid) } 30) -and (Test-Path "$root\lock\$key28@1\pid") -and @(Get-RunRefs) -notcontains "refs/heads/$($k1.Job.ref)")
    Set-Content $goPR 'go'
    $k2 = Start-Held 'kill2' $goPR @('-Checkout', 'per-run')
    $ok2 = Wait-Remote $k2.P 120
    Check "killed run: the next run takes @1 over and ends with exit 0 (exit $($ok2.Code))" ($ok2.Code -eq 0 -and (Read-File "$($k2.Dir)\log") -match "per-run folder $([regex]::Escape($key28))@1" -and @(Get-ChildItem "$root\lock" -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$key28*" }).Count -eq 0)
    [void](Wait-Remote (Start-Remote @('-Stop', $k1.Run)) 60)

    # the class's own `Checkout` reaches a direct run: the plan of the class entry that says per-run has the folder `<key>@<n>` and "checkout": "per-run", one that says nothing the shared folder
    $rkBody = { param([string]$extra) "@{ Free = @{ MinFreeGb = 1; MinFreeMemGb = 0.2; KeepFreeGb = @{ windows = 0.2; macos = 0.2 }; CpuIdle = 101; ProbeSeconds = 30 }; Jobs = @{ Default = @{ MemGb = 0.2; Threads = 1 } }; Needs = @{ prtest = @{ MemGb = 0.2; Threads = 1 } }; DefaultClass = 'prtest'; Classes = @{ prtest = @{ par = @{ Run = 60; Sync = 1; Cold = 1$extra } } } }" }
    foreach ($case in @(@{ N = 'per-run'; Extra = '; Checkout = ''per-run''' }, @{ N = 'shared'; Extra = '' })) {
        $rk = Join-Path $work "ranking-$($case.N).psd1"; Write-TestFile $rk (& $rkBody $case.Extra)
        $pcf = Join-Path $work "project-$($case.N).psd1"; Write-TestFile $pcf "@{ Name = 'prtest'; Ranking = '$($rk.Replace("'", "''"))'; Dispatcher = @{ Name = 'desk' } }"
        $rd = Wait-Remote (Start-Remote @('-DryRun', '-Machine', 'par', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $w28 @{ MQ_PROJECT_CONFIG = $pcf }) 90
        if ($case.N -eq 'per-run') { Check "class entry: Checkout = 'per-run' puts `"checkout`": `"per-run`" in the job file and <key>@<n> in the plan (exit $($rd.Code))" ($rd.Code -eq 0 -and $rd.Out -match '"checkout":\s+"per-run"' -and $rd.Out -match [regex]::Escape("$key28@<n>")) }
        else { Check "class entry: no Checkout is the shared folder (exit $($rd.Code))" ($rd.Code -eq 0 -and $rd.Out -match '"checkout":\s+"shared"' -and $rd.Out -notmatch '@<n>') }
    }
} finally { Remove-Fixture }
Complete-Tests
