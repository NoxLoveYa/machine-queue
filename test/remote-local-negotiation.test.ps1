# The negotiation refs (what a push and a fetch send), a run id two controllers drew, submodule refs, killed runs and what the prune keeps and deletes.
#   powershell -NoProfile -File test\remote-local-negotiation.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    Initialize-Race; Initialize-Seed
    # 29. the audit of M-B (docs/transport/sync.md, "The negotiation refs", docs/transport/runner.md, "A run id taken by another job")
    # H1: a run that has run before sends and fetches only what is new. The push is measured by git's own count of the objects it packs (trace2, `write_pack_file/wrote`), the
    # fetch by the `remote: Total <n>` line of a fetch into the folder the runner left (a probe commit pushed by hand: what the next run would fetch).
    # (only the events of the push's own pack-objects, a child of the push: its `sid` has one `/`. The pack-objects of a gc that receive-pack started (the machine's repack, not the push) is deeper.)
    function Get-PackedObjects([string]$f) { $n = 0; foreach ($l in @(Get-Content -LiteralPath $f -ErrorAction SilentlyContinue)) { if ($l -match '"sid":"[^"/]*/[^"/]*"' -and $l -match '"key":"write_pack_file/wrote","value":"(\d+)"') { $n += [int]$Matches[1] } }; $n }
    function Get-ProbeFetchTotal([string]$src, [string]$folder) {
        & { $ErrorActionPreference = 'Continue'
            Set-Content "$src\probe.txt" "probe $(Get-Random)"; git -C $src add -A *> $null; git -C $src -c user.name=t -c user.email=t@t commit -q -m probe *> $null
            git -C $src push -q --force "$root\repo.git" 'HEAD:refs/heads/wip-run/probe-neg' *> $null
            $out = (git -C $folder fetch --progress --no-recurse-submodules origin '+refs/heads/wip-run/probe-neg:refs/remotes/origin/wip-run/probe-neg' 2>&1 | Out-String)
            git -C $folder update-ref -d refs/remotes/origin/wip-run/probe-neg *> $null
            git --git-dir "$root\repo.git" update-ref -d refs/heads/wip-run/probe-neg *> $null
            if ($out -match 'remote: Total (\d+)') { [int]$Matches[1] } else { -1 }
        }
    }
    $wH = Join-Path $work 'neg'; New-Item -ItemType Directory $wH | Out-Null
    & { $ErrorActionPreference = 'Continue'; git init -q $wH *> $null; 1..40 | ForEach-Object { Set-Content "$wH\f$_.txt" "file $_" }; git -C $wH add -A *> $null; git -C $wH -c user.name=t -c user.email=t@t commit -q -m init *> $null }
    $keyH = Get-WorktreeKey $wH; $baseH = Get-SubKey $keyH; $folderH = "$root\wt\$keyH"
    $negRun = { param([string]$file, [string[]]$extra, [string]$cmd, [string]$trace) Set-Content "$wH\$file" "changed $(Get-Random)"; Wait-Remote (Start-Remote (@('-Machine', 'par') + $extra + @('--', 'powershell', '-NoProfile', '-Command', "`"$cmd`"")) $wH @{ GIT_TRACE2_EVENT = $trace }) 120 }
    $h1 = & $negRun 'f1.txt' @() 'exit 0' "$work\neg1.trace"
    $h2 = & $negRun 'f2.txt' @() 'exit 0' "$work\neg2.trace"
    $nh1 = Get-PackedObjects "$work\neg1.trace"; $nh2 = Get-PackedObjects "$work\neg2.trace"
    Check "negotiation (H1): the first push of a worktree sends its history ($nh1 objects, exit $($h1.Code)), the second only what is new ($nh2 objects, exit $($h2.Code); before this fix it sent all of them again)" ($h1.Code -eq 0 -and $h2.Code -eq 0 -and $nh1 -ge 40 -and $nh2 -gt 0 -and $nh2 -lt 10)
    $baseSha = (& git --git-dir "$root\repo.git" rev-parse -q --verify "refs/mq-base/$baseH" 2>$null)
    $folderBase = (& git -C $folderH rev-parse -q --verify refs/mq/base 2>$null); $folderHead = (& git -C $folderH rev-parse HEAD 2>$null)
    Check "negotiation (H1): repo.git keeps refs/mq-base/<16 hex of the worktree key> and the folder refs/mq/base, both at the checked-out HEAD; no run ref, no tracking ref is left" ($baseSha -and $baseSha -eq $folderHead -and $folderBase -eq $folderHead -and @(& git --git-dir "$root\repo.git" for-each-ref --format='%(refname)' "refs/heads/wip-run" 2>$null | Where-Object { $_ -match $keyH }).Count -eq 0 -and @(& git -C $folderH for-each-ref --format='%(refname)' refs/remotes 2>$null).Count -eq 0)
    $ft = Get-ProbeFetchTotal $wH $folderH
    Check "negotiation (H1): the fetch of the next run into that folder receives only what is new ($ft objects; all of them are over 40)" ($ft -gt 0 -and $ft -lt 10)
    # the same in a per-run folder (<key>@1, reused by the second run): the push base is the worktree's, the fetch base the folder's; and L3: what run 1 left untracked is gone for run 2
    $h3 = & $negRun 'f3.txt' @('-Checkout', 'per-run') 'Set-Content junk.txt left; exit 0' "$work\neg3.trace"
    $h4 = & $negRun 'f4.txt' @('-Checkout', 'per-run') 'if (Test-Path junk.txt) { exit 9 } else { exit 0 }' "$work\neg4.trace"
    $nh4 = Get-PackedObjects "$work\neg4.trace"
    Check "negotiation (H1): per-run, the push of a later run is small too ($nh4 objects, exits $($h3.Code)/$($h4.Code))" ($h3.Code -eq 0 -and $nh4 -gt 0 -and $nh4 -lt 10)
    Check "per-run leftovers (L3): run 2 in the reused folder $keyH@1 does not see run 1's untracked junk.txt (exit $($h4.Code)); the owner marker is still there" ($h4.Code -eq 0 -and (Read-File "$root\wt\$keyH@1\.mq-owner") -match "(?m)^name=$([regex]::Escape($keyH))@1$" -and -not (Test-Path "$root\wt\$keyH@1\junk.txt"))
    $folderH1 = "$root\wt\$keyH@1"
    Check 'negotiation (H1): the per-run folder has its own refs/mq/base at its HEAD' ((& git -C $folderH1 rev-parse -q --verify refs/mq/base 2>$null) -and (& git -C $folderH1 rev-parse -q --verify refs/mq/base 2>$null) -eq (& git -C $folderH1 rev-parse HEAD 2>$null))
    $ft1 = Get-ProbeFetchTotal $wH $folderH1
    Check "negotiation (H1): and so does the fetch of the next run into it ($ft1 objects)" ($ft1 -gt 0 -and $ft1 -lt 10)

    # MBF2 (nice 1): a base ref with a lock that a killed `update-ref` left (older than 1 h) is updated by the next run all the same; a fresh lock is not touched
    $lockRepo = "$root\repo.git\refs\mq-base\$baseH.lock"; $lockFolder = "$folderH\.git\refs\mq\base.lock"
    $baseBefore = (& git --git-dir "$root\repo.git" rev-parse "refs/mq-base/$baseH" 2>$null)
    foreach ($l in @($lockRepo, $lockFolder)) { [IO.File]::WriteAllText($l, ''); [IO.File]::SetLastWriteTimeUtc($l, [DateTime]::UtcNow.AddHours(-2)) }
    $h5 = & $negRun 'f5.txt' @() 'exit 0' "$work\neg5.trace"
    $head5 = (& git -C $folderH rev-parse HEAD 2>$null)
    Check "stale base lock (nice 1): the run ends with exit $($h5.Code), refs/mq-base/<key> and refs/mq/base move to its HEAD ($head5, was $baseBefore), both old locks are gone" ($h5.Code -eq 0 -and $head5 -ne $baseBefore -and (& git --git-dir "$root\repo.git" rev-parse "refs/mq-base/$baseH" 2>$null) -eq $head5 -and (& git -C $folderH rev-parse refs/mq/base 2>$null) -eq $head5 -and -not (Test-Path $lockRepo) -and -not (Test-Path $lockFolder))
    [IO.File]::WriteAllText($lockRepo, '')
    $h6 = & $negRun 'f6.txt' @() 'exit 0' "$work\neg6.trace"
    Check "stale base lock (nice 1): a lock of the last minutes stays (a live git may hold it): the base keeps the earlier commit, the run ends with exit $($h6.Code) all the same" ($h6.Code -eq 0 -and (Test-Path $lockRepo) -and (& git --git-dir "$root\repo.git" rev-parse "refs/mq-base/$baseH" 2>$null) -eq $head5)
    Remove-Item -Force $lockRepo -ErrorAction SilentlyContinue

    # Q11t: a push never runs its own `gc --auto` (receive.autogc = false): git starts one when objects\17 holds more than 27 loose objects. repo.git gets 27 more (blobs whose id starts with 17) and then
    # a run pushes a changed file whose blob id starts with 17 too. The packs written below the push's own pack-objects (sid with two or more `/`) are the gc's repack: none (before the fix: 75 objects).
    $sha1 = [Security.Cryptography.SHA1]::Create()
    $findBlobs = { param([string]$prefix, [int]$want) $found = New-Object Collections.ArrayList; for ($i = 0; $found.Count -lt $want; $i++) { $t = "$prefix $i"; $b = [Text.Encoding]::UTF8.GetBytes($t); $d = $sha1.ComputeHash([Text.Encoding]::ASCII.GetBytes("blob $($b.Length)`0") + $b); if ($d[0] -eq 0x17) { [void]$found.Add($t) } }; $found }
    $fillDir = Join-Path $work 'gcfill'; New-Item -ItemType Directory $fillDir | Out-Null
    $fillTexts = & $findBlobs 'gc fill' 27; $fillPaths = New-Object Collections.ArrayList
    foreach ($ft in $fillTexts) { $fp = "$fillDir\f$($fillPaths.Count).txt"; [IO.File]::WriteAllText($fp, $ft); [void]$fillPaths.Add($fp) }
    [IO.File]::WriteAllText("$work\gcfill.lst", (($fillPaths -join "`n") + "`n"))
    & { $ErrorActionPreference = 'Continue'; cmd /c "git --git-dir `"$root\repo.git`" hash-object -w --stdin-paths < `"$work\gcfill.lst`" > nul" *> $null }
    $loose17 = @(Get-ChildItem "$root\repo.git\objects\17" -File -ErrorAction SilentlyContinue).Count
    $pushText = (& $findBlobs 'gc push' 1)[0]
    [IO.File]::WriteAllText("$wH\f7.txt", $pushText)
    $h7 = Wait-Remote (Start-Remote @('-Machine', 'par', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $wH @{ GIT_TRACE2_EVENT = "$work\neg7.trace" }) 120
    $deepWrites = 0; foreach ($l in @(Get-Content -LiteralPath "$work\neg7.trace" -ErrorAction SilentlyContinue)) { if ($l -match '"sid":"[^"/]*(/[^"/]*){2,}"' -and $l -match '"key":"write_pack_file/wrote","value":"(\d+)"') { $deepWrites += [int]$Matches[1] } }
    $autoGc = "$(& git --git-dir "$root\repo.git" config --get receive.autogc 2>$null)".Trim()
    Check "receive.autogc (Q11t): with $loose17 loose objects in objects\17 and a push of one more, the push starts no gc of its own ($deepWrites objects written below it, exit $($h7.Code)) and repo.git says receive.autogc = '$autoGc'" ($h7.Code -eq 0 -and $loose17 -ge 27 -and $deepWrites -lt 10 -and $autoGc -eq 'false')

    # Q12t: `stop` of a run whose runner died (the pid names a process that is gone), against readers and a second closer.
    function New-DeadRun([string]$id) {
        $q = "$root\run\$id"; New-Item -ItemType Directory -Force $q | Out-Null
        $v = Start-Ping 60 "-l $mk6"; $ticks = Get-StartTicks $v.Id; $v.Kill(); [void]$v.WaitForExit(10000)
        [IO.File]::WriteAllText("$q\pid", "$($v.Id) $ticks"); [IO.File]::WriteAllText("$q\log", "x`n"); $q
    }
    # (1) the run's log is held open for reading while `stop` appends to it: the append is not refused, the call does not throw before the exit file
    $q1 = New-DeadRun '20260101-000011-aa01'
    $q1Held = [IO.File]::Open("$q1\log", 'Open', 'Read', 'ReadWrite')
    try { $q1s = Invoke-Agent $m 'stop' ([ordered]@{ RunId = '20260101-000011-aa01'; Why = 'hand' }) 60 } finally { $q1Held.Dispose() }
    Check "stop with the log held open (Q12t 1): RC-STOPPED 'not a live runner', an exit file (130), the log line appended (exit $($q1s.Code): $($q1s.Out.Trim()))" ($q1s.Code -eq 0 -and $q1s.Out -match 'RC-STOPPED \d+ not a live runner' -and (Read-File "$q1\exit") -eq '130' -and (Read-File "$q1\log") -match 'found no live runner')
    # (2) two closers of one dead run, started together: both answer RC-STOPPED, one exit file, no temp file left
    $q2Bad = 0
    foreach ($n in 1..3) {
        $q2Id = "20260101-000012-bb0$n"; $q2 = New-DeadRun $q2Id
        $q2v = Join-Path $work "q12-stop-$n.xml"; Export-Clixml -Path $q2v -InputObject ([ordered]@{ RunId = $q2Id; Why = 'hand' })
        $q2a = Start-Ps $agentCall "stop `"$q2v`" `"$work\q12-stop-$n-a.txt`" 90" $repo @{ MQ_TEST_REPO = $repo }
        $q2b = Start-Ps $agentCall "stop `"$q2v`" `"$work\q12-stop-$n-b.txt`" 90" $repo @{ MQ_TEST_REPO = $repo }
        [void](Wait-Remote $q2a 120); [void](Wait-Remote $q2b 120)
        $oa = Get-Content -Raw "$work\q12-stop-$n-a.txt" -ErrorAction SilentlyContinue; $ob = Get-Content -Raw "$work\q12-stop-$n-b.txt" -ErrorAction SilentlyContinue
        if (-not ($oa -match 'CODE=0' -and $ob -match 'CODE=0' -and $oa -match 'RC-STOPPED' -and $ob -match 'RC-STOPPED' -and (Read-File "$q2\exit") -eq '130' -and @(Get-ChildItem $q2 -Filter 'exit*').Count -eq 1 -and @(Get-ChildItem $q2 -Filter '*.tmp').Count -eq 0)) { $q2Bad++; Write-Host "  (two stops, round ${n}: exit='$(Read-File "$q2\exit")' files=[$((Get-ChildItem $q2 -Force | ForEach-Object Name) -join ',')] a=$oa b=$ob)" }
    }
    Check "two stops of one dead run together (Q12t 2): both RC-STOPPED, one exit file (130), no temp file, in 3 rounds ($q2Bad bad)" ($q2Bad -eq 0)
    # (3) `stop` is written whole: a hand stop over a `stop` that stands is never seen empty by a reader polling the file meanwhile (bounded by the call)
    $q3Empty = 0; $q3Reads = 0
    foreach ($n in 1..3) {
        $q3Id = "20260101-000013-cc0$n"; $q3 = New-DeadRun $q3Id; [IO.File]::WriteAllText("$q3\stop", 'stop')
        $q3v = Join-Path $work "q12-stop3-$n.xml"; Export-Clixml -Path $q3v -InputObject ([ordered]@{ RunId = $q3Id; Why = 'hand' })
        $q3p = Start-Ps $agentCall "stop `"$q3v`" `"$work\q12-stop3-$n.txt`" 90" $repo @{ MQ_TEST_REPO = $repo }
        $q3t = Get-Date
        while (-not $q3p.P.HasExited -and ((Get-Date) - $q3t).TotalSeconds -lt 120) {
            try { $f = New-Object IO.FileStream("$q3\stop", 'Open', 'Read', 'ReadWrite,Delete'); try { $q3Reads++; if ($f.Length -eq 0) { $q3Empty++ } } finally { $f.Dispose() } } catch { }
        }
        [void](Wait-Remote $q3p 120)
    }
    Check "stop file (Q12t 3): $q3Reads reads of it while 3 hand stops rewrote it, none empty ($q3Empty), and it says hand" ($q3Reads -gt 0 -and $q3Empty -eq 0 -and (Read-File "$q3\stop") -eq 'hand')
    # (4) prepare does not rewrite repo.git\config when receive.autogc is false already; it does set it when it is not
    $cfg = "$root\repo.git\config"; $prepVars = Join-Path $work 'q12-prep.xml'; Export-Clixml -Path $prepVars -InputObject ([ordered]@{})
    $prepOut = Join-Path $work 'q12-prep.txt'
    [void](Wait-Remote (Start-Ps $agentCall "prepare `"$prepVars`" `"$prepOut`" 120" $repo @{ MQ_TEST_REPO = $repo }) 150)
    $cfgT0 = (Get-Item $cfg).LastWriteTimeUtc
    [void](Wait-Remote (Start-Ps $agentCall "prepare `"$prepVars`" `"$prepOut`" 120" $repo @{ MQ_TEST_REPO = $repo }) 150)
    $cfgT1 = (Get-Item $cfg).LastWriteTimeUtc
    & git --git-dir "$root\repo.git" config receive.autogc true
    [void](Wait-Remote (Start-Ps $agentCall "prepare `"$prepVars`" `"$prepOut`" 120" $repo @{ MQ_TEST_REPO = $repo }) 150)
    $cfgAuto = "$(& git --git-dir "$root\repo.git" config --get receive.autogc 2>$null)".Trim()
    Check "prepare (Q12t 4): a second prepare leaves repo.git\config as it is ($cfgT0 / $cfgT1), a changed receive.autogc is set to false again ('$cfgAuto')" ($cfgT1 -eq $cfgT0 -and $cfgAuto -eq 'false')

    # MBF2 (nice 2): a `reference-transaction` hook that never ends for the base refs: the command still starts, the update is ended after 20 s with the hook, the run ends with exit 0
    $hookSleep = "$(600 + (Get-Random -Maximum 300)).$PID"; $hookFile = "$root\repo.git\hooks\reference-transaction"
    New-Item -ItemType Directory -Force "$root\repo.git\hooks" | Out-Null
    [IO.File]::WriteAllText($hookFile, "#!/bin/sh`n[ `"`$1`" = prepared ] || exit 0`nif grep -q ' refs/mq-base/'; then exec sleep $hookSleep; fi`nexit 0`n")
    $ranMark = Join-Path $work 'ran-hook.txt'; Remove-Item $ranMark -ErrorAction SilentlyContinue
    try { $h7 = & $negRun 'f7.txt' @() "Set-Content '$ranMark' ran; exit 0" "$work\neg7.trace" } finally { Remove-Item $hookFile -Force -ErrorAction SilentlyContinue }
    $hookLeft = @(Get-CimInstance Win32_Process -Filter "Name='sleep.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match "\b$hookSleep\b" })
    Check "bounded base refs (nice 2): the command ran and the run ends with exit $($h7.Code) although updating the base refs hangs; the log says it was ended after 20 s" ($h7.Code -eq 0 -and (Test-Path $ranMark) -and $h7.Out -match 'updating the base refs did not end in 20 s')
    if ($h7.Code -ne 0) { Write-Host "  the run printed:`n$($h7.Out)" }
    Check "bounded base refs (nice 2): no hook process (sleep $hookSleep) is left ($($hookLeft.Count))" ($hookLeft.Count -eq 0)
    Remove-Item -Force $lockRepo, $lockFolder -ErrorAction SilentlyContinue

    # M1: a run id that two controllers drew. The agent: a second `start` of the id with ANOTHER job is refused (and never answers the first run's pid), the same job again is the same pid
    $colId = New-RunId; $colRd = "$root\run\$colId"
    # (New-StartVars writes one file per run id: each job's vars are copied away before the next is made)
    $colVarsA = New-StartVars $colId $true; Copy-Item $colVarsA "$colVarsA.a" -Force; $colVarsA = "$colVarsA.a"
    $colVarsB = New-StartVars $colId $false 'wip/none' ('1' * 40); Copy-Item $colVarsB "$colVarsB.b" -Force; $colVarsB = "$colVarsB.b"
    $ca = Start-Ps $agentStart "`"$colVarsA`"" $repo @{ MQ_TEST_REPO = $repo }
    Check 'collision (M1): the first start has taken the run id (its runner is 5 s from writing its pid)' (Wait-Until { (Test-Path "$colRd\claim") -and -not (Test-Path "$colRd\pid") } 30)
    $cb = Start-Ps $agentStart "`"$colVarsB`"" $repo @{ MQ_TEST_REPO = $repo }
    $coa = (Wait-Remote $ca 90).Out; $cob = (Wait-Remote $cb 90).Out
    Check "collision (M1): the first start answers RC-STARTED, the second (another job, one run id) RC-FAIL run id taken by another job ($($coa.Trim()) | $($cob.Trim()))" ($coa -match 'RC-STARTED \d+' -and $cob -match 'RC-FAIL run id taken by another job' -and $cob -notmatch 'RC-STARTED')
    $coPid = ((Read-File "$colRd\pid") -split '\s+')[0]
    $cc = (Wait-Remote (Start-Ps $agentStart "`"$colVarsB`"" $repo @{ MQ_TEST_REPO = $repo }) 90).Out
    $cd = (Wait-Remote (Start-Ps $agentStart "`"$colVarsA`"" $repo @{ MQ_TEST_REPO = $repo }) 90).Out
    Check "collision (M1): once the runner has its pid the other job is still refused, and the first job's own retry answers its pid ($coPid; $($cc.Trim()) | $($cd.Trim()))" ($cc -match 'RC-FAIL run id taken by another job' -and $cd -match "RC-STARTED $coPid\b" -and (Read-File "$colRd\job.json") -match ('0' * 40))
    [void](Wait-Until { Test-Path "$colRd\exit" } 60)
    # the controller: B draws A's id (the test hook), start is refused, B takes a new id and runs ITS commit; A goes on with its own and is not stopped
    $goCol = Join-Path $work 'go-collide'
    Set-Content "$w28\tree.txt" 'ONE'
    $colA = Start-Held 'colA' $goCol @('-Checkout', 'per-run')
    Check 'collision (M1): run A is in its command' (Wait-Until { Test-Path $colA.Mark } 90)
    Set-Content "$w28\tree.txt" 'TWO'
    $colB = Start-Held 'colB' $goCol @('-Checkout', 'per-run') @{ MQ_REMOTE_TEST_RUN_ID = $colA.Run }
    Check 'collision (M1): run B ends up with a run id of its own and is in its command, while A still is' ((Wait-Until { Test-Path $colB.Mark } 90) -and $colB.Run -and $colB.Run -ne $colA.Run -and (Get-RunState $colA) -eq 'running')
    Check "collision (M1): each tests its own tree and commit (marks: $(Read-File $colA.Mark) | $(Read-File $colB.Mark))" ((Read-File $colA.Mark) -eq "ONE $($colA.Job.commit)" -and (Read-File $colB.Mark) -eq "TWO $($colB.Job.commit)" -and $colA.Job.commit -ne $colB.Job.commit)
    Set-Content $goCol 'go'
    $oColA = Wait-Remote $colA.P 120; $oColB = Wait-Remote $colB.P 120
    if ($oColA.Code -ne 0 -or $oColB.Code -ne 0) { Write-Host "info - collision: A printed:`n$($oColA.Out)`nB printed:`n$($oColB.Out)" }
    Check "collision (M1): B's controller said the id was taken and tried again with a new one; A's result is its own (TREE=ONE, exit $($oColA.Code)), B's its own (TREE=TWO, exit $($oColB.Code))" ($oColB.Out -match 'run id taken by another job; trying again as \d{8}-\d{6}-[0-9a-f]{8}' -and $oColA.Code -eq 0 -and $oColA.Out -match 'TREE=ONE' -and $oColA.Out -notmatch 'TREE=TWO' -and $oColB.Code -eq 0 -and $oColB.Out -match 'TREE=TWO' -and $oColB.Out -notmatch 'TREE=ONE')
    Check "collision (M1): A's run folder still holds A's job (its commit), and A's log has no word of B" ((Read-File "$($colA.Dir)\job.json") -match $colA.Job.commit -and (Read-File "$($colA.Dir)\log") -notmatch [regex]::Escape($colB.Run))

    # M2: a submodule the job lists whose ref is overwritten while the run is held before its fetch ends the run as infrastructure (exit 3), the command never starts; and after a
    # normal run its refs are gone and the base refs of the submodules are kept
    function Start-Held-In([string]$cwd) {      # Start-Held for the worktree $cwd, a plain command, held before its fetch
        $watch = New-RunDirWatcher
        $p = Start-Remote (@('-Machine', 'par') + $okRun) $cwd $hold
        [void](Wait-Until { $d = & $watch; $d -and (Test-Path "$($d.FullName)\job.json") } 90)
        $d = & $watch
        $job = if ($d) { Read-File "$($d.FullName)\job.json" | ConvertFrom-Json } else { $null }
        [pscustomobject]@{ P = $p; Dir = "$($d.FullName)"; Run = "$($d.Name)"; Job = $job }
    }
    $parM = Join-Path $work 'smh\par'; New-SubParent $parM
    $subM = "$parM\libs\sub"; $innerM = "$subM\inner"; $keyM = Get-WorktreeKey $parM
    $zNormal = Wait-Remote (Start-Remote $okRun $parM) 120
    $zRefs = @(& git --git-dir "$root\repo.git" for-each-ref --format='%(refname)' refs/heads/wipsub-run refs/mq-base 2>$null)
    $zBases = @($zRefs | Where-Object { $_ -like 'refs/mq-base/*' })
    Check "submodules (M2): after a run the runner deleted its wipsub-run refs (Low 6) and kept the negotiation refs of the worktree and of both submodules (exit $($zNormal.Code); refs: $($zRefs -join ' '))" ($zNormal.Code -eq 0 -and @($zRefs | Where-Object { $_ -like 'refs/heads/wipsub-run/*' -and $_ -match $keyM }).Count -eq 0 -and $zRefs -contains "refs/mq-base/$(Get-SubKey $keyM)" -and $zRefs -contains "refs/mq-base/$(Get-SubKey $keyM)-$(Get-SubKey 'libs/sub')" -and $zRefs -contains "refs/mq-base/$(Get-SubKey $keyM)-$(Get-SubKey 'libs/sub/inner')")
    $zh = Start-Held-In $parM
    Check 'submodules (M2): a held run lists both submodules in its job file (subs)' ($zh.Job -and @($zh.Job.subs.PSObject.Properties).Count -eq 2 -and (Wait-Until { (Get-RunState $zh) -eq 'syncing' } 60))
    $zInnerKey = Get-SubKey 'libs/sub/inner'
    & { $ErrorActionPreference = 'Continue'; git -C $innerM push -q --force "$root\repo.git" "HEAD:refs/heads/wipsub-run/$($zh.Run)/$zInnerKey" *> $null }
    Set-Content "$($zh.Dir)\sync-go" 'go'
    $zo = Wait-Remote $zh.P 120
    Check "submodules (M2): the nested submodule's ref was overwritten before the fetch: exit 3, infrastructure, the run says which submodule and what it was given, the command never ran (exit $($zo.Code))" ($zo.Code -eq 3 -and $zo.Out -match 'infrastructure: runner error: submodule libs/sub/inner: its ref holds' -and $zo.Out -match 'the run is not given what it was sent')
    Check 'submodules (M2): and its refs are gone all the same' (@(& git --git-dir "$root\repo.git" for-each-ref --format='%(refname)' "refs/heads/wipsub-run/$($zh.Run)" "refs/heads/wip-run/$($zh.Run)" 2>$null).Count -eq 0)

    # L2 + Low 6: a runner killed (by the <pid> <start> pair, as the agent names it) before its checkout leaves its refs; `-Stop` closes the run and deletes them
    $kh = Start-Held 'killhold' $goOpen @() $hold
    Check 'killed run (L2): a held run is pushed and not yet fetched: its ref is in repo.git' ((Wait-Until { (Get-RunState $kh) -eq 'syncing' } 60) -and @(Get-RunRefs) -contains "refs/heads/$($kh.Job.ref)")
    $khRec = @((Read-File "$($kh.Dir)\pid") -split '\s+'); $khPid = [int]$khRec[0]; $khStart = if ($khRec.Count -gt 1) { [long]$khRec[1] } else { 0 }
    if ($khPid -gt 0 -and $khStart -gt 0 -and (Alive $khPid) -and [Math]::Abs((Get-StartTicks $khPid) - $khStart) -le 50) { Stop-Process -Id $khPid -Force -ErrorAction SilentlyContinue }
    Check 'killed run (L2): the runner is gone and could not delete its ref' ((Wait-Until { -not (Alive $khPid) } 30) -and @(Get-RunRefs) -contains "refs/heads/$($kh.Job.ref)")
    [void](Wait-Remote (Start-Remote @('-Stop', $kh.Run)) 60)
    [void](Wait-Remote $kh.P 60)
    Check "killed run (L2): `-Stop` (by hand) closed the run with 130 and deleted its ref ($(Read-File "$($kh.Dir)\exit"))" ((Read-File "$($kh.Dir)\exit") -eq '130' -and @(Get-RunRefs) -notcontains "refs/heads/$($kh.Job.ref)")

    # N1 / BASES: prune deletes the negotiation refs of a worktree that has no folder left (one `update-ref --stdin`), keeps those of a worktree that has one (a per-run folder `<key>@<n>` counts for `<key>`)
    # (a root of its own, `zp`: a prune -Apply of this test's main root would delete the folders of the cases above, whose worktrees are not this repository's)
    $zr = Join-Path $root 'zprune'; New-Item -ItemType Directory -Force "$zr\wt", "$zr\lock" | Out-Null
    Write-TestFile (Join-Path $mhome 'machines\zp.psd1') "@{ Alias = 'zp'; Os = 'windows'; Root = '$zr'; MaxJobs = 1; Transport = 'local' }"
    $mz = Resolve-Machine (Import-Machines $mhome) 'zp'
    & { $ErrorActionPreference = 'Continue'; git init --bare -q "$zr\repo.git" *> $null; git -C $wH push -q --force "$zr\repo.git" 'HEAD:refs/heads/seed' *> $null }
    $seedZ = (& git --git-dir "$zr\repo.git" rev-parse refs/heads/seed 2>$null)
    $goneKey = 'gone-wt-z'; $goneRefs = @("refs/mq-base/$(Get-SubKey $goneKey)", "refs/mq-base/$(Get-SubKey $goneKey)-$(Get-SubKey 'libs/sub')")
    $perKey = 'perrun-wt-z'; $perRef = "refs/mq-base/$(Get-SubKey $perKey)"
    $keptKey = 'kept-wt-z'; $keptRef = "refs/mq-base/$(Get-SubKey $keptKey)"
    New-Item -ItemType Directory -Force "$zr\wt\$perKey@1", "$zr\wt\$keptKey" | Out-Null
    [IO.File]::WriteAllText("$zr\wt\$perKey@1\.mq-owner", "repo=$repoId`npath=c:\no\such\perrun`nclone=$cloneDir`nname=$perKey@1`n")
    & { $ErrorActionPreference = 'Continue'; foreach ($rf in @($goneRefs) + @($perRef, $keptRef)) { git --git-dir "$zr\repo.git" update-ref $rf $seedZ *> $null } }
    $listZ = { @(& git --git-dir "$zr\repo.git" for-each-ref --format='%(refname)' refs/mq-base 2>$null) }
    $pb0 = (Invoke-Agent $mz 'prune' (Get-PruneVars 0) 120).Out
    $leftBefore = & $listZ
    Check 'prune bases: without -Apply the 2 orphans are counted (BASES|2|stale) and nothing is deleted' ($pb0 -match '(?m)^BASES\|2\|stale' -and @($goneRefs | Where-Object { $leftBefore -contains $_ }).Count -eq 2)
    # a per-run folder is locked by its own `@n` lock (a live owner): prune says so, and deletes nothing of it (Low 6)
    New-Item -ItemType Directory -Force "$zr\lock\$perKey@1" | Out-Null; [IO.File]::WriteAllText("$zr\lock\$perKey@1\pid", "$PID $(Get-StartTicks $PID)")
    $pb1 = (Invoke-Agent $mz 'prune' (Get-PruneVars 1) 120).Out
    $leftAfter = & $listZ
    Check "prune bases: -Apply deletes the 2 orphans (BASES|2|deleted) and keeps those of the worktrees that have a folder (a foreign one too); the per-run folder is locked by its own @1 lock and stays" ($pb1 -match '(?m)^BASES\|2\|deleted' -and @($goneRefs | Where-Object { $leftAfter -contains $_ }).Count -eq 0 -and $leftAfter -contains $perRef -and $leftAfter -contains $keptRef -and (Get-WtLine $pb1 "$perKey@1") -match '\|locked\|0$' -and (Test-Path "$zr\wt\$perKey@1"))
    Remove-Item -Recurse -Force "$zr\lock\$perKey@1" -ErrorAction SilentlyContinue
    $pb2 = (Invoke-Agent $mz 'prune' (Get-PruneVars 1) 120).Out
    $leftEnd = & $listZ
    Check 'prune bases: without the lock the per-run folder is stale and goes, and its base ref goes with it in the same prune' ((Get-WtLine $pb2 "$perKey@1") -match '\|stale\|1$' -and -not (Test-Path "$zr\wt\$perKey@1") -and $leftEnd -notcontains $perRef -and $leftEnd -contains $keptRef -and $pb2 -match '(?m)^BASES\|1\|deleted')

    # MBF2 (should fix): one ref that cannot be locked must not keep the others. A fresh `.lock` on one of two dead run refs and on one of two orphan bases: the others are deleted and the
    # report counts the refs gone (1 each, not the 2 listed); a `.lock` older than an hour (a killed `update-ref` left it) is removed and everything is deleted.
    $zg = "$zr\repo.git"; $plK1 = Get-SubKey 'pl-gone-1'; $plK2 = Get-SubKey 'pl-gone-2'; $plD1 = 'refs/heads/wip-run/20200101-000000-d1'; $plD2 = 'refs/heads/wip-run/20200101-000000-d2'
    $env:GIT_COMMITTER_DATE = '2020-01-01T00:00:00'; $env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
    try { $oldZ = (& git --git-dir $zg commit-tree -m old "$seedZ^{tree}" 2>$null) } finally { foreach ($v in 'GIT_COMMITTER_DATE', 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue } }
    $plSeed = { param([string[]]$refs) & { $ErrorActionPreference = 'Continue'; foreach ($r in $refs) { git --git-dir $zg update-ref $r $oldZ *> $null } } }
    $plLeft = { @(& git --git-dir $zg for-each-ref --format='%(refname)' refs/heads/wip-run refs/mq-base 2>$null | Where-Object { $_ -ne $keptRef }) }       # (the kept worktree's base stays all through)
    & $plSeed @($plD1, $plD2, "refs/mq-base/$plK1", "refs/mq-base/$plK2")
    $plL1 = "$zg\$($plD1 -replace '/', '\').lock"; $plL2 = "$zg\refs\mq-base\$plK1.lock"
    [IO.File]::WriteAllText($plL1, ''); [IO.File]::WriteAllText($plL2, '')
    $pl1 = (Invoke-Agent $mz 'prune' (Get-PruneVars 1) 120).Out; $plLeft1 = & $plLeft
    Check "prune locks: a fresh lock on one of two dead run refs and on one of two orphan bases: the others are deleted and the report counts them (REFS|1|deleted, BASES|1|deleted; left: $($plLeft1 -join ' '))" ($pl1 -match '(?m)^REFS\|1\|deleted' -and $pl1 -match '(?m)^BASES\|1\|deleted' -and $plLeft1.Count -eq 2 -and $plLeft1 -contains $plD1 -and $plLeft1 -contains "refs/mq-base/$plK1" -and (Test-Path $plL1))
    foreach ($l in @($plL1, $plL2)) { [IO.File]::SetLastWriteTimeUtc($l, [DateTime]::UtcNow.AddHours(-2)) }
    & $plSeed @($plD2, "refs/mq-base/$plK2")
    $pl2 = (Invoke-Agent $mz 'prune' (Get-PruneVars 1) 120).Out; $plLeft2 = & $plLeft
    Check "prune locks: a lock older than an hour is removed and all are deleted (REFS|2|deleted, BASES|2|deleted; left: $($plLeft2 -join ' '))" ($pl2 -match '(?m)^REFS\|2\|deleted' -and $pl2 -match '(?m)^BASES\|2\|deleted' -and $plLeft2.Count -eq 0 -and -not (Test-Path $plL1) -and -not (Test-Path $plL2))

    # Low 6: a job file with no commit ends as infrastructure and runs nothing (the Windows twin of the macOS case)
    $nocId = New-RunId; $nocRd = "$root\run\$nocId"
    $nocJob = (New-JobFile $m ([ordered]@{ RunId = $nocId; Worktree = "noc-$nocId"; Ref = 'wip/two-starts'; Commit = $seedSha; Command = @('cmd', '/c', 'echo SHOULD-NOT-RUN'); RepoId = ''; OwnerPath = ''; Clone = '' })) | ConvertFrom-Json
    $nocJob.PSObject.Properties.Remove('commit')
    $nocFile = Join-Path $work "start-vars-$nocId.xml"
    Export-Clixml -Path $nocFile -InputObject ([ordered]@{ RunId = $nocId; JobB64 = (& $b64 ($nocJob | ConvertTo-Json -Depth 4)); RunnerB64 = (& $b64 (Get-RunnerText $m)); Interactive = 0 })
    [void](Wait-Remote (Start-Ps $agentStart "`"$nocFile`"" $repo @{ MQ_TEST_REPO = $repo }) 90)
    [void](Wait-Until { Test-Path "$nocRd\exit" } 60)
    Check "job.json without commit: the run ends as infrastructure and runs nothing (exit $((Read-File "$nocRd\exit")), $((Read-File "$nocRd\infra")))" ((Read-File "$nocRd\exit") -eq '3' -and (Read-File "$nocRd\infra") -match 'incomplete \(no commit\)' -and (Read-File "$nocRd\log") -notmatch 'SHOULD-NOT-RUN')
} finally { Remove-Fixture }
Complete-Tests
