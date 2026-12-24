# The prune's `git gc` against a hook that never ends: it is ended after what the call has left, and nothing of it stays. Run alone (test\run.ps1 `$alone): under the load of the
# other suites the agent's `taskkill` of the gc's process tree can lose a race with a child that is ending, and the prune then reports the kill's error instead of the bound.
#   powershell -NoProfile -File test\remote-local-gc-bound.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    [void](Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"')))      # the worktree's folder, its owner marker and repo.git
    # an auto gc is needed (gc.auto = 1, 3000 loose blobs), so git calls the pre-auto-gc hook
    $gcGit = "$root\repo.git"
    $blobDir = Join-Path $work 'gcblobs'; New-Item -ItemType Directory -Force $blobDir | Out-Null
    $blobList = foreach ($bn in 1..3000) { $bp = "$blobDir\b$bn.txt"; [IO.File]::WriteAllText($bp, "gc blob $bn"); $bp }
    [IO.File]::WriteAllText("$work\gcblobs.lst", (($blobList -join "`n") + "`n"))
    & { $ErrorActionPreference = 'Continue'; cmd /c "git --git-dir `"$gcGit`" hash-object -w --stdin-paths < `"$work\gcblobs.lst`" > nul" *> $null; git --git-dir $gcGit config gc.auto 1 *> $null }
    New-Item -ItemType Directory -Force "$gcGit\hooks" | Out-Null
    # Q7t N6 (gc bound): a pre-auto-gc hook that never ends and a caller that waits 30 s: the gc is ended after what the call has left (30 - 10 - the call's age), `GC|failed|ended after N s`, the hook's process
    # is gone; a caller of 10 s has nothing left (10 - 10 - age < 0): `GC|skipped|no time left in this call`.
    $hzg = "$(700 + (Get-Random -Maximum 200)).$PID"
    [IO.File]::WriteAllText("$gcGit\hooks\pre-auto-gc", "#!/bin/sh`nexec sleep $hzg`n")
    $gb = Invoke-Agent $m 'prune' (Get-PruneVars 1) 30
    Check "prune gc bound (Q7t N6): a hook that never ends and a 30 s caller: GC|failed|ended after N s, the prune ends RC-OK ($(($gb.Out -split "`r?`n" | Where-Object { $_ -like 'GC|*' }) -join ' '))" ($gb.Code -eq 0 -and $gb.Out -match '(?m)^GC\|failed\|ended after \d+ s\r?$' -and $gb.Out -match 'RC-OK pruned')
    Check "prune gc bound (Q7t N6): no hook process (sleep $hzg) is left" (Wait-Until { @(Get-CimInstance Win32_Process -Filter "Name='sleep.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match "sleep(\.exe)?""?\s+$hzg" }).Count -eq 0 } 30)
    $gs = Invoke-Agent $m 'prune' (Get-PruneVars 1) 10
    Check 'prune gc bound (Q7t N6): a 10 s caller leaves nothing for the gc: GC|skipped|no time left in this call' ($gs.Out -match '(?m)^GC\|skipped\|no time left in this call\r?$' -and $gs.Out -match 'RC-OK pruned')
    # Q8t 1: the size walk's time is not the gc's: the walk is delayed 8 s (TestGcWalkMs) in a 30 s call (20 s less the call's age at the walk), so the gc bound is what is left after it, at most 12 s.
    $wv = Get-PruneVars 1; $wv['TestGcWalkMs'] = 8000
    $gw = Invoke-Agent $m 'prune' $wv 30
    $gwN = if ($gw.Out -match '(?m)^GC\|failed\|ended after (\d+) s\r?$') { [int]$Matches[1] } else { -1 }
    Check "prune gc bound (Q8t 1): the gc's bound is computed after the size walk (a walk of 8 s in a 30 s call: ended after $gwN s, 0 to 12)" ($gwN -ge 0 -and $gwN -le 12 -and $gw.Out -match 'RC-OK pruned')
    Check "prune gc bound (Q8t 1): no hook process (sleep $hzg) is left after the walk case" (Wait-Until { @(Get-CimInstance Win32_Process -Filter "Name='sleep.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match "sleep(\.exe)?""?\s+$hzg" }).Count -eq 0 } 30)
} finally { Remove-Fixture }
Complete-Tests
