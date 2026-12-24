# The release audit of the transport, continued (remote-local-audit.test.ps1): stops that race the result, the runner cache, what a dead run leaves.
#   powershell -NoProfile -File test\remote-local-audit-stop.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    Initialize-Seed
    $wH = Join-Path $work 'neg'; New-Item -ItemType Directory $wH | Out-Null
    & { $ErrorActionPreference = 'Continue'; git init -q $wH *> $null; 1..40 | ForEach-Object { Set-Content "$wH\f$_.txt" "file $_" }; git -C $wH add -A *> $null; git -C $wH -c user.name=t -c user.email=t@t commit -q -m init *> $null }
    $zr = Join-Path $root 'zprune'; New-Item -ItemType Directory -Force "$zr\wt", "$zr\lock" | Out-Null
    Write-TestFile (Join-Path $mhome 'machines\zp.psd1') "@{ Alias = 'zp'; Os = 'windows'; Root = '$zr'; MaxJobs = 1; Transport = 'local' }"
    $mz = Resolve-Machine (Import-Machines $mhome) 'zp'
    & { $ErrorActionPreference = 'Continue'; git init --bare -q "$zr\repo.git" *> $null; git -C $wH push -q --force "$zr\repo.git" 'HEAD:refs/heads/seed' *> $null }
    $seedZ = (& git --git-dir "$zr\repo.git" rev-parse refs/heads/seed 2>$null)
    $keptKey = 'kept-wt-z'; $keptRef = "refs/mq-base/$(Get-SubKey $keptKey)"      # a worktree with a folder: its base stays all through
    New-Item -ItemType Directory -Force "$zr\wt\$keptKey" | Out-Null
    & { $ErrorActionPreference = 'Continue'; git --git-dir "$zr\repo.git" update-ref $keptRef $seedZ *> $null }
    $zg = "$zr\repo.git"; $plD1 = 'refs/heads/wip-run/20200101-000000-d1'; $plD2 = 'refs/heads/wip-run/20200101-000000-d2'
    $env:GIT_COMMITTER_DATE = '2020-01-01T00:00:00'; $env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
    try { $oldZ = (& git --git-dir $zg commit-tree -m old "$seedZ^{tree}" 2>$null) } finally { foreach ($v in 'GIT_COMMITTER_DATE', 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue } }
    $plSeed = { param([string[]]$refs) & { $ErrorActionPreference = 'Continue'; foreach ($r in $refs) { git --git-dir $zg update-ref $r $oldZ *> $null } } }
    $plLeft = { @(& git --git-dir $zg for-each-ref --format='%(refname)' refs/heads/wip-run refs/mq-base 2>$null | Where-Object { $_ -ne $keptRef }) }       # (the kept worktree's base stays all through)


    $old2h = [DateTime]::UtcNow.AddHours(-2)
    function New-DeadRun([string]$rootDir, [string]$id) {      # a run folder whose runner is gone: a pid no process has (Windows pids are multiples of 4), no exit
        $d = "$rootDir\run\$id"; New-Item -ItemType Directory -Force $d | Out-Null
        [IO.File]::WriteAllText("$d\pid", '999999 123456789'); [IO.File]::WriteAllText("$d\claim", ''); [IO.File]::WriteAllText("$d\log", '')
        $d
    }
    # 10g. (Q5T L1) a stop that is not by hand (no `Why`) reaches a runner that is still busy after its command (Stop-Leftovers, Remove-RunRefs: the hook holds it 40 s after its result): the agent waits
    # 12 s, ends it by pid and closes the run with the runner's own result, not a fixed 3: a command that hit its limit stays 124 'time limit 4 s' (never run again), one that exited 0 stays 0.
    foreach ($case in @(
            @{ Name = 'a command that hit its limit'; Args = @('-Limit', '4', '-IdleLimit', '0', '-NoProgress', '0', '--', 'ping', '-n', '60', $marker, '127.0.0.1'); Code = '124'; Infra = 'time limit 4 s' }
            @{ Name = 'a command that exited 0'; Args = @('-IdleLimit', '0', '-NoProgress', '0', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"'); Code = '0'; Infra = '' })) {
        $watch = New-RunDirWatcher
        $poller = Start-Remote $case.Args $repo @{ MQ_REMOTE_TEST_HOLD_AFTER_RESULT_MS = 40000 }
        Check "runner busy after its result (Q5T L1, $($case.Name)): the run starts" (Wait-Until { & $watch } 60)
        $hgRd = (& $watch).FullName
        try { $poller.P.Kill() } catch { }
        Check "runner busy after its result (Q5T L1, $($case.Name)): the runner wrote result '$($case.Code)' and no exit yet" (Wait-Until { (Read-File "$hgRd\result") -match "^$($case.Code)(\r?\n|$)" -and -not (Test-Path "$hgRd\exit") } 60)
        $hgOut = Invoke-Agent $m 'stop' @{ RunId = (Split-Path $hgRd -Leaf) } 60
        Check "runner busy after its result (Q5T L1, $($case.Name)): a stop that is not by hand ends the runner by pid and closes the run with its result: exit $($case.Code), not 3 (exit $(Read-File "$hgRd\exit"), infra: $(Read-File "$hgRd\infra"))" ($hgOut.Out -match 'RC-STOPPED' -and (Read-File "$hgRd\log") -match 'did not answer -Stop' -and (Read-File "$hgRd\exit") -eq $case.Code -and (Read-File "$hgRd\infra") -eq $case.Infra)
    }
    # 10h. (Q6T nice) a hand stop that lands after the command ended on its own (exit 0; the runner is held 25 s after it) is 130 on both OSes, not the command's 0
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ MQ_REMOTE_TEST_DELAY_AFTER_RUN_MS = 25000 }
    Check 'hand stop after a natural exit (Q6T): the run starts' (Wait-Until { & $watch } 60)
    $hnRd = (& $watch).FullName
    try { $poller.P.Kill() } catch { }
    Check 'hand stop after a natural exit (Q6T): the command ended on its own and the runner is held (no exit yet)' (Wait-Until { (Read-File "$hnRd\log") -match 'command took' -and -not (Test-Path "$hnRd\exit") } 60)
    [void](Invoke-Agent $m 'stop' @{ RunId = (Split-Path $hnRd -Leaf); Why = 'hand' } 60)
    Check 'hand stop after a natural exit (Q6T): the run ends' (Wait-Until { Test-Path "$hnRd\exit" } 60)
    Check "hand stop after a natural exit (Q6T): 130 'stopped by hand', not the command's 0 (exit $(Read-File "$hnRd\exit"), infra: $(Read-File "$hnRd\infra"))" ((Read-File "$hnRd\exit") -eq '130' -and (Read-File "$hnRd\infra") -match 'stopped by hand')

    # 10i. (Q7t N4) a hand stop that lands after the result was written (the runner is held 6 s after it, as Stop-Leftovers and Remove-RunRefs can hold it) is 130, as on macOS, not the command's 0: the runner
    # checks for a hand stop again before its exit and rewrites `result`. (6 s: shorter than the agent's 12 s wait for the exit file, so the runner is not ended by pid.)
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ MQ_REMOTE_TEST_HOLD_AFTER_RESULT_MS = 6000 }
    Check 'hand stop after the result (Q7t N4): the run starts' (Wait-Until { & $watch } 60)
    $hrRd = (& $watch).FullName
    try { $poller.P.Kill() } catch { }
    Check 'hand stop after the result (Q7t N4): the runner wrote result 0 and no exit yet' (Wait-Until { (Read-File "$hrRd\result") -match '^0(\r?\n|$)' -and -not (Test-Path "$hrRd\exit") } 60)
    [void](Invoke-Agent $m 'stop' @{ RunId = (Split-Path $hrRd -Leaf); Why = 'hand' } 60)
    Check 'hand stop after the result (Q7t N4): the run ends' (Wait-Until { Test-Path "$hrRd\exit" } 60)
    Check "hand stop after the result (Q7t N4): exit 130 'stopped by hand', result rewritten, the runner was not ended by pid (exit $(Read-File "$hrRd\exit"), result: $((Read-File "$hrRd\result") -replace '\s+', ' '), infra: $(Read-File "$hrRd\infra"))" ((Read-File "$hrRd\exit") -eq '130' -and (Read-File "$hrRd\result") -match '^130(\r?\n|$)' -and (Read-File "$hrRd\infra") -match 'stopped by hand' -and (Read-File "$hrRd\log") -notmatch 'did not answer -Stop')

    # 10j. (Q13t 1) a stop whose second reading of the runner's state is `unknown` (the process list did not answer under load): the runner may live, so nothing is closed, killed or freed. The runner is busy
    # after its result (held 40 s), the agent waits its 12 s, reads again (the hook: the second reading and every later one is unknown) and answers RC-FAIL: no `exit`, the locks stand, the runner lives.
    $watch = New-RunDirWatcher
    $poller = Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ MQ_REMOTE_TEST_HOLD_AFTER_RESULT_MS = 40000 }
    Check 'stop, state unknown after the wait (Q13t 1): the run starts' (Wait-Until { & $watch } 60)
    $ukRd = (& $watch).FullName; $ukId = Split-Path $ukRd -Leaf
    try { $poller.P.Kill() } catch { }
    Check 'stop, state unknown after the wait (Q13t 1): the runner wrote result 0 and no exit yet' (Wait-Until { (Read-File "$ukRd\result") -match '^0(\r?\n|$)' -and -not (Test-Path "$ukRd\exit") } 60)
    $ukPid = [int]((Read-File "$ukRd\pid") -split '\s+')[0]
    $ukHeldAll = @(); try { $ukHeldAll = [IO.File]::ReadAllLines("$ukRd\held") } catch { }
    $ukHeld = @($ukHeldAll | Where-Object { $_ })
    $ukOut = Invoke-Agent $m 'stop' @{ RunId = $ukId; TestStateUnknownFrom = 2 } 60
    $ukLocksLeft = @($ukHeld | Where-Object { Test-Path $_ })
    Check "stop, state unknown after the wait (Q13t 1): RC-FAIL and exit 3, no exit file, none of the $($ukHeld.Count) locks the run holds was freed ($($ukLocksLeft.Count) left), the runner (pid $ukPid) still lives, the run's refs stand (answer: $($ukOut.Out.Trim()))" ($ukOut.Code -eq 3 -and $ukOut.Out -match '(?m)^RC-FAIL ' -and $ukOut.Out -notmatch 'RC-STOPPED' -and -not (Test-Path "$ukRd\exit") -and $ukHeld.Count -gt 0 -and $ukLocksLeft.Count -eq $ukHeld.Count -and (Get-Process -Id $ukPid -ErrorAction SilentlyContinue) -and (Read-File "$ukRd\log") -notmatch 'did not answer -Stop')
    # the same run, stopped again with a readable process list, is ended and closed as before
    $ukOut2 = Invoke-Agent $m 'stop' @{ RunId = $ukId } 60
    Check "stop, state unknown after the wait (Q13t 1): a second stop that can read the state ends the runner by pid and closes the run (exit $(Read-File "$ukRd\exit"))" ($ukOut2.Out -match 'RC-STOPPED' -and (Wait-Until { Test-Path "$ukRd\exit" } 30) -and -not (Get-Process -Id $ukPid -ErrorAction SilentlyContinue))

    # A runner that dies on its own during the -Stop wait (Q14t 2): nothing was killed, so the log and the answer say the runner was gone, not that it was ended by pid.
    # The fake runner (a script whose command line names the run folder) lives about 6 s: live at the first reading, gone at the second one, 12 s later.
    $fdId = '20261215-130060-ff20'; $fdRd = "$root\run\$fdId"
    New-Item -ItemType Directory -Force $fdRd | Out-Null
    $fdScript = Join-Path $work 'fake-runner-dies.ps1'; Set-Content $fdScript 'param([string]$RunDir); Start-Sleep -Seconds 6'
    $fdPid = Start-CimProcess "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$fdScript`" -RunDir `"$fdRd`""
    [IO.File]::WriteAllText("$fdRd\pid", "$fdPid $(Get-StartTicks $fdPid)")
    $fdOut = Invoke-Agent $m 'stop' @{ RunId = $fdId } 60
    Check "stop, the runner dies during the wait (Q14t 2): RC-STOPPED, the log says it was gone and nothing was killed, not 'ended by pid'; the run is closed as infrastructure, exit 3 (answer: $($fdOut.Out.Trim()); log: $((Read-File "$fdRd\log") -replace '\s+', ' '); exit $(Read-File "$fdRd\exit"))" ($fdOut.Out -match "RC-STOPPED $fdPid not a live runner" -and (Read-File "$fdRd\log") -match 'found no live runner' -and (Read-File "$fdRd\log") -notmatch 'ended by pid' -and (Read-File "$fdRd\exit") -eq '3' -and -not (Alive $fdPid))

    # `start` and the runner's text (Q14t 1): the hash alone starts nothing the worker has no copy of (RC-NEED-RUNNER, no run folder); a text that is not the hash's is refused; a bad hash is refused;
    # the text (gzip) with its hash is cached under bin\runner-<sha>.ps1, and then the hash alone is enough
    $rnId = '20261215-130061-ff21'; $rnRd = "$root\run\$rnId"
    $rnp = Get-RunnerPayload $m
    $rnJob = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{}'))
    $rnBad = Invoke-Agent $m 'start' ([ordered]@{ RunId = $rnId; JobB64 = $rnJob; Interactive = 0; RunnerSha = 'xyz' }) 60
    # (a hash of a text nobody sent: the real runner's own is cached by the first run of this suite, a start with it would start a runner)
    $rnNeed = Invoke-Agent $m 'start' ([ordered]@{ RunId = $rnId; JobB64 = $rnJob; Interactive = 0; RunnerSha = ('1' * 64) }) 60
    $rnWrong = Invoke-Agent $m 'start' ([ordered]@{ RunId = $rnId; JobB64 = $rnJob; Interactive = 0; RunnerSha = ('0' * 64); RunnerB64 = $rnp.B64 }) 60
    Check "start (Q14t 1): a bad hash is refused ($($rnBad.Out.Trim())), a hash the worker has no copy of is RC-NEED-RUNNER with exit 0 ($($rnNeed.Out.Trim())), a text that is not the hash's is refused ($($rnWrong.Out.Trim())); none left a run folder or a cached text" (
        $rnBad.Code -eq 3 -and $rnBad.Out -match 'RC-FAIL bad runner hash' -and $rnNeed.Code -eq 0 -and $rnNeed.Out -match '(?m)^RC-NEED-RUNNER\s*$' -and $rnWrong.Code -eq 3 -and $rnWrong.Out -match 'does not match its hash' -and
        -not (Test-Path $rnRd) -and -not (Test-Path "$root\bin\runner-$('0' * 64).ps1") -and -not (Test-Path "$root\bin\runner-$('1' * 64).ps1"))
    # The runner's cache on the worker (Q15t 1, 3, 4). A fake runner (a script that ends at once) with its own text and hash, so nothing real is started; each start's run folder goes when its fake ends.
    function New-FakeRunner([string]$tag) {
        $b = [Text.Encoding]::UTF8.GetBytes("param([string]`$RunDir)`n# fake runner $tag`nexit 0`n"); $h = [Security.Cryptography.SHA256]::Create()
        @{ B64 = [Convert]::ToBase64String($b); Sha = ([BitConverter]::ToString($h.ComputeHash($b)) -replace '-', '').ToLowerInvariant() }
    }
    function Get-FileSha([string]$p) { $h = [Security.Cryptography.SHA256]::Create(); ([BitConverter]::ToString($h.ComputeHash([IO.File]::ReadAllBytes($p))) -replace '-', '').ToLowerInvariant() }
    function Start-Fake($fk, [string]$id, [bool]$withText, [hashtable]$extra = @{}) {
        $v = [ordered]@{ RunId = $id; JobB64 = $rnJob; Interactive = 0; RunnerSha = $fk.Sha }
        if ($withText) { $v.RunnerB64 = $fk.B64 }
        foreach ($k in $extra.Keys) { $v[$k] = $extra[$k] }
        $o = Invoke-Agent $m 'start' $v 60
        if ($o.Out -match 'RC-STARTED (\d+)') { $sp = [int]$Matches[1]; [void](Wait-Until { -not (Alive $sp) } 30); Remove-Item -LiteralPath "$root\run\$id" -Recurse -Force -ErrorAction SilentlyContinue }
        $o
    }
    $fk1 = New-FakeRunner 'repair'; $fk1File = "$root\bin\runner-$($fk1.Sha).ps1"
    $fs1 = Start-Fake $fk1 '20261215-130070-ff30' $true
    $fkOk1 = (Test-Path $fk1File) -and (Get-FileSha $fk1File) -ceq $fk1.Sha
    [IO.File]::WriteAllText($fk1File, 'torn')
    $fs2 = Start-Fake $fk1 '20261215-130071-ff31' $false
    $fs3 = Start-Fake $fk1 '20261215-130072-ff32' $true
    $fkOk3 = (Get-FileSha $fk1File) -ceq $fk1.Sha
    $fs4 = Start-Fake $fk1 '20261215-130073-ff33' $false
    Check "cache (Q15t 1): a cached text that does not hash to its name is not used (hash only: RC-NEED-RUNNER), the start with the text replaces it, and the next start sends the hash only and is started ($($fs2.Out.Trim()) / $($fs3.Out.Trim()) / $($fs4.Out.Trim()))" (
        $fkOk1 -and $fs1.Out -match 'RC-STARTED' -and $fs2.Out -match '(?m)^RC-NEED-RUNNER\s*$' -and $fs3.Out -match 'RC-STARTED' -and $fkOk3 -and $fs4.Out -match 'RC-STARTED')
    # a hit marks the text as in use (Q15t 4): a file a day old is touched by a start with the hash only
    (Get-Item $fk1File).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-1)
    $fs5 = Start-Fake $fk1 '20261215-130074-ff34' $false
    $fk1Age = ([DateTime]::UtcNow - (Get-Item $fk1File).LastWriteTimeUtc).TotalMinutes
    Check "cache (Q15t 4): a start that finds the text cached sets its write time to now (age $([int]$fk1Age) min, was 1 day)" ($fs5.Out -match 'RC-STARTED' -and $fk1Age -lt 60)
    # temp files (Q15t 3): one older than 1 h goes when a text is cached, a younger one stays; a write that fails after the temp was made leaves none and does not stop the start
    $tmpOld = "$root\bin\runner-$('a' * 64).ps1.111.tmp"; $tmpNew = "$root\bin\runner-$('b' * 64).ps1.222.tmp"
    [IO.File]::WriteAllText($tmpOld, 'x'); [IO.File]::WriteAllText($tmpNew, 'x'); (Get-Item $tmpOld).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-2)
    $fk2 = New-FakeRunner 'prune'; $fk3 = New-FakeRunner 'writefail'
    $fs6 = Start-Fake $fk2 '20261215-130075-ff35' $true
    $pruneOk = -not (Test-Path $tmpOld) -and (Test-Path $tmpNew)
    Remove-Item -LiteralPath $tmpNew -Force -ErrorAction SilentlyContinue
    $fs7 = Start-Fake $fk3 '20261215-130076-ff36' $true @{ TestCacheWriteFail = 1 }
    Check "cache (Q15t 3): the prune removes a runner temp over 1 h old and keeps a younger one ($pruneOk); a failed cache write leaves no temp and no cache file, and the start goes on ($($fs7.Out.Trim()))" (
        $fs6.Out -match 'RC-STARTED' -and $pruneOk -and $fs7.Out -match 'RC-STARTED' -and @(Get-ChildItem "$root\bin" -Filter 'runner-*.tmp' -ErrorAction SilentlyContinue).Count -eq 0 -and -not (Test-Path "$root\bin\runner-$($fk3.Sha).ps1"))
    foreach ($fk in $fk1, $fk2) { Remove-Item -LiteralPath "$root\bin\runner-$($fk.Sha).ps1" -Force -ErrorAction SilentlyContinue }

    # -Stop (Q15t 5): the runner (a fake that lives about 6 s) writes `exit` after the wait ended and before the second reading (the hook writes it there): its code stands and nothing says it died without one
    $f5Id = '20261215-130077-ff37'; $f5Rd = "$root\run\$f5Id"
    New-Item -ItemType Directory -Force $f5Rd | Out-Null
    $f5Pid = Start-CimProcess "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$fdScript`" -RunDir `"$f5Rd`""
    [IO.File]::WriteAllText("$f5Rd\pid", "$f5Pid $(Get-StartTicks $f5Pid)")
    $f5Out = Invoke-Agent $m 'stop' @{ RunId = $f5Id; TestExitBeforeRecheck = '0' } 60
    Check "stop (Q15t 5): an exit written between the wait and the second reading stays (exit $(Read-File "$f5Rd\exit")), the answer is a plain RC-STOPPED, and the log does not say the runner died without one (answer: $($f5Out.Out.Trim()); log: $((Read-File "$f5Rd\log") -replace '\s+', ' '))" (
        $f5Out.Out -match "RC-STOPPED $f5Pid\s*$" -and (Read-File "$f5Rd\exit") -eq '0' -and (Read-File "$f5Rd\log") -notmatch 'found no live runner|ended by pid' -and -not (Alive $f5Pid))
    $dr = @{}
    $drIds = [ordered]@{ rl = '20261215-130040-ff01'; rh = '20261215-130041-ff02'; rn = '20261215-130042-ff03'; rt = '20261215-130043-ff04'; pr = '20261215-130044-ff05'; ph = '20261215-130045-ff06' }
    foreach ($n in $drIds.Keys) { $dr[$n] = New-DeadRun $zr $drIds[$n] }
    [IO.File]::WriteAllText("$($dr.rl)\result", "0`n"); [IO.File]::WriteAllText("$($dr.rl)\limit", 'time limit 4 s')
    [IO.File]::WriteAllText("$($dr.rh)\result", "0`n")
    [IO.File]::WriteAllText("$($dr.rt)\result", 'tor'); [IO.File]::WriteAllText("$($dr.rt)\limit", 'time limit 4 s')
    foreach ($n in 'pr', 'ph') { [IO.File]::WriteAllText("$($dr[$n])\heartbeat", '1'); [IO.File]::SetLastWriteTimeUtc("$($dr[$n])\heartbeat", $old2h) }
    [IO.File]::WriteAllText("$($dr.pr)\result", "7`nit said so"); [IO.File]::WriteAllText("$($dr.ph)\hung", 'no output for 9 s')
    foreach ($n in 'rl', 'rn', 'rt') { [void](Invoke-Agent $mz 'stop' @{ RunId = (Split-Path $dr[$n] -Leaf) } 60) }
    [void](Invoke-Agent $mz 'stop' @{ RunId = (Split-Path $dr.rh -Leaf); Why = 'hand' } 60)
    Check "closer (Q5T L1): a stop (not by hand) of a dead run with result 0 and a standing limit: exit 0, the result wins (not 3, not 124)" ((Read-File "$($dr.rl)\exit") -eq '0')
    Check "closer (Q5T L1): a hand stop of a dead run: 130, whatever its result says (infra: $(Read-File "$($dr.rh)\infra"))" ((Read-File "$($dr.rh)\exit") -eq '130' -and (Read-File "$($dr.rh)\infra") -match 'stopped by hand' -and (Read-File "$($dr.rh)\stop") -eq 'hand')
    Check 'closer (Q5T L1): a stop of a dead run with no result and no limit: exit 3, as before' ((Read-File "$($dr.rn)\exit") -eq '3' -and (Read-File "$($dr.rn)\infra") -match 'the runner is gone')
    Check 'closer (Q5T L1): a torn result is ignored: the standing limit decides (124 with its text)' ((Read-File "$($dr.rt)\exit") -eq '124' -and (Read-File "$($dr.rt)\infra") -eq 'time limit 4 s')
    [void](Invoke-Agent $mz 'prepare' ([ordered]@{ Interactive = 0 }) 120)
    Check 'closer (Q5T L1): prepare closes a dead run by its result (7, its reason) and one with only a hung file by 124' ((Read-File "$($dr.pr)\exit") -eq '7' -and (Read-File "$($dr.pr)\infra") -eq 'it said so' -and (Read-File "$($dr.ph)\exit") -eq '124' -and (Read-File "$($dr.ph)\infra") -eq 'no output for 9 s')

    # Q13t 3/4 through the agent: a plain stop over a `stop` that says hand leaves hand (the run ends 130, not 3); a closer whose `exit` was beaten by another's (hook) leaves the first code
    $ch = New-DeadRun $zr '20261217-090001-ee01'; [IO.File]::WriteAllText("$ch\stop", 'hand')
    [void](Invoke-Agent $mz 'stop' @{ RunId = '20261217-090001-ee01' } 60)
    Check "stop file (Q13t 4): a plain stop of a run whose stop file says hand leaves hand and the run ends 130, stopped by hand (stop: $(Read-File "$ch\stop"), exit $(Read-File "$ch\exit"))" ((Read-File "$ch\stop") -eq 'hand' -and (Read-File "$ch\exit") -eq '130' -and (Read-File "$ch\infra") -match 'stopped by hand')
    $cf = New-DeadRun $zr '20261217-090002-ee02'
    [void](Invoke-Agent $mz 'stop' @{ RunId = '20261217-090002-ee02'; TestExitFirst = '0' } 60)
    Check "exit file (Q13t 3): a closer whose rename meets another closer's exit 0 leaves it (exit $(Read-File "$cf\exit"), not 3) and no temp" ((Read-File "$cf\exit") -eq '0' -and @(Get-ChildItem $cf -Filter 'exit.*.tmp').Count -eq 0)

    # 12. a lock folder with no pid file dated in the future (the clock stepped back) is old: the grace of 10 s does not grow with the step, prune takes it over and deletes the stale folder
    New-Item -ItemType Directory -Force "$zr\wt\lg-stale", "$zr\lock\lg-stale" | Out-Null
    [IO.File]::WriteAllText("$zr\wt\lg-stale\.mq-owner", "repo=$repoId`npath=c:\no\such\lgstale`nclone=$cloneDir`nname=lg-stale`n")
    (Get-Item "$zr\lock\lg-stale").CreationTimeUtc = [DateTime]::UtcNow.AddHours(3)
    $lg = (Invoke-Agent $mz 'prune' (Get-PruneVars 1) 120).Out
    Check 'clock step back (Q7T 12): a pid-less lock folder dated 3 h ahead does not hold the stale worktree: it is deleted' ((Get-WtLine $lg 'lg-stale') -match '\|stale\|1$' -and -not (Test-Path "$zr\wt\lg-stale"))

    # Q7t N2: a run that holds a lease whose worktree folder is not made yet keeps its negotiation ref (refs/mq-base/<key>); without the lease the ref goes
    $leasedKey = 'leased-wt-q7t'; $leasedRef = "refs/mq-base/$(Get-SubKey $leasedKey)"
    & { $ErrorActionPreference = 'Continue'; git --git-dir $zg update-ref $leasedRef $seedZ *> $null }
    $n2v = Get-PruneVars 1; $n2v['Leased'] = $leasedKey
    $n2a = (Invoke-Agent $mz 'prune' $n2v 120).Out
    Check "prune bases (Q7t N2): Leased names a worktree with no folder: its base stays (BASES|0|deleted)" ($n2a -match '(?m)^BASES\|0\|deleted' -and [bool](& git --git-dir $zg rev-parse -q --verify $leasedRef 2>$null))
    $n2b = (Invoke-Agent $mz 'prune' (Get-PruneVars 1) 120).Out
    Check "prune bases (Q7t N2): without the lease the base goes (BASES|1|deleted)" ($n2b -match '(?m)^BASES\|1\|deleted' -and -not (& git --git-dir $zg rev-parse -q --verify $leasedRef 2>$null))
} finally { Remove-Fixture }
Complete-Tests
