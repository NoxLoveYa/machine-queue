# Submodules in the sync, and the usage of a run (usage file, probe, poll, result file, journal).
#   powershell -NoProfile -File test\remote-local-submodule.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    # 23. submodules in the sync (docs/transport/sync.md, "Submodules"): a parent with a submodule that has a nested one, uncommitted and untracked files at both levels, and
    #     URLs nothing can reach (the machine must be sent what the controller has, never fetch). Plain git repositories at the submodule paths,
    #     `git submodule add <url> <path>` on an existing repository records them without a clone.
    Check 'submodule key: the keys of libs/sub and libs/sub/inner are the ones remote/runner.* compute (pinned)' ((Get-SubKey 'libs/sub') -eq '2848795fc7d0df61' -and (Get-SubKey 'libs/sub/inner') -eq '4f4cb1834023d0f6')
    $par = Join-Path $work 'sm\par'; New-SubParent $par
    $sub = "$par\libs\sub"; $inner = "$sub\inner"
    Check 'submodule setup: the parent has the gitlink and the URL is one nothing reaches' ((git -C $par ls-files -s libs/sub) -match '^160000 ' -and (Get-Content "$par\.gitmodules" -Raw) -match 'invalid\.invalid')
    Set-Content "$sub\s1.txt" 's1-changed'; Set-Content "$sub\new.txt" 'new-untracked'; Set-Content "$inner\n.txt" 'n-changed'; Set-Content "$inner\nn.txt" 'nn-untracked'; Set-Content "$par\p.txt" 'p2'
    $subHeadBefore = git -C $sub rev-parse HEAD; $subStatusBefore = (git -C $sub status --porcelain) -join '|'
    $parKey = Get-WorktreeKey $par; $w = "$root\wt\$parKey"
    $r = Wait-Remote (Start-Remote $okRun $par) 120
    Check "submodules: the run ends with exit 0 (exit $($r.Code))" ($r.Code -eq 0)
    if ($r.Code -ne 0) { Write-Host $r.Out }
    Check 'submodules: the submodule and the nested one arrive with their uncommitted changes and untracked files' ((Read-File "$w\libs\sub\s1.txt") -eq 's1-changed' -and (Read-File "$w\libs\sub\s2.txt") -eq 's2-orig' -and (Read-File "$w\libs\sub\new.txt") -eq 'new-untracked' -and (Read-File "$w\libs\sub\inner\n.txt") -eq 'n-changed' -and (Read-File "$w\libs\sub\inner\nn.txt") -eq 'nn-untracked' -and (Read-File "$w\p.txt") -eq 'p2')
    Check 'submodules: the worker never needed the URL (.gitmodules still names the unreachable one) and each submodule is a repository on its own commit' ((Read-File "$w\.gitmodules") -match 'invalid\.invalid' -and (git -C "$w\libs\sub" rev-parse HEAD) -eq ((git -C $w ls-files -s libs/sub) -replace '^160000 ([0-9a-f]{40}) .*', '$1') -and (git -C "$w\libs\sub\inner" rev-parse HEAD) -eq ((git -C "$w\libs\sub" ls-files -s inner) -replace '^160000 ([0-9a-f]{40}) .*', '$1'))
    Check 'submodules: the run log names both (the nested one by its path from the top)' ($r.Out -match 'submodule libs/sub at ' -and $r.Out -match 'submodule libs/sub/inner at ' -and $r.Out -match 'submodules synced with it: libs/sub/inner \(.*\), libs/sub \(')
    Check 'submodules: the controller''s own submodules are untouched (same HEAD, same dirty state)' ((git -C $sub rev-parse HEAD) -eq $subHeadBefore -and ((git -C $sub status --porcelain) -join '|') -eq $subStatusBefore)
    # a second run: only s1.txt changed, so only that file is rewritten (the others keep their modification time)
    $mt = { $h = @{}; foreach ($f in @(Get-ChildItem $w -Recurse -File -Force | Where-Object { $_.FullName -notmatch '\\\.git(\\|$)' -and $_.Name -ne '.zz-owner' -and $_.Name -ne '.mq-owner' })) { $h[$f.FullName.Substring($w.Length)] = $f.LastWriteTimeUtc.Ticks }; $h }
    $mt1 = & $mt
    Set-Content "$sub\s1.txt" 's1-second'
    $r = Wait-Remote (Start-Remote $okRun $par) 120
    $mt2 = & $mt
    if ($r.Code -ne 0) { Write-Host $r.Out }
    $same = @($mt1.Keys | Where-Object { $_ -ne '\libs\sub\s1.txt' -and $mt2[$_] -ne $mt1[$_] })
    Check "submodules: a second run brings the changed file (exit $($r.Code))" ($r.Code -eq 0 -and (Read-File "$w\libs\sub\s1.txt") -eq 's1-second')
    Check "submodules: and rewrites only that file: $($mt1.Count - 1) others keep their mtime$(if ($same) { " (changed: $($same -join ', '))" })" ($mt1.Count -ge 6 -and $mt2['\libs\sub\s1.txt'] -ne $mt1['\libs\sub\s1.txt'] -and -not $same -and $mt2.Count -eq $mt1.Count)

    # the leak rules reach into the submodules (their own .gitignore too); nothing is written before the refusal (object counts of both submodules)
    $objs = { @(Get-ChildItem "$sub\.git\objects", "$inner\.git\objects" -Recurse -File).Count }
    $n0 = & $objs
    $dryP = @('-DryRun', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"')
    Set-Content "$inner\.env.local" 'k=v'
    $r = Wait-Remote (Start-Remote $dryP $par)
    Check 'submodule guard: an untracked .env.local in the nested submodule stops the sync (exit 1, named by its path from the top), no new object' ($r.Code -eq 1 -and $r.Out -match 'libs/sub/inner/\.env\.local' -and (& $objs) -eq $n0)
    $r = Wait-Remote (Start-Remote (@('-AllowUntracked', '.env*') + $dryP) $par)
    Check 'submodule guard: -AllowUntracked <glob> lets it through' ($r.Code -eq 0 -and $r.Out -match 'sync commit')
    Remove-Item "$inner\.env.local"
    Set-Content "$inner\my-secret.txt" 'k'
    $r = Wait-Remote (Start-Remote $dryP $par $pv)
    Check "submodule guard: the project's SyncDenyPath (*secret*) refuses a file inside the nested submodule" ($r.Code -eq 1 -and $r.Out -match 'libs/sub/inner/my-secret\.txt' -and $r.Out -match 'matches \*secret\*')
    Remove-Item "$inner\my-secret.txt"
    $fs = [IO.File]::Create("$sub\three.bin"); $fs.SetLength(3MB); $fs.Dispose()
    $r = Wait-Remote (Start-Remote $dryP $par $pv)
    Check "submodule guard: SyncMaxMb (2) is the limit inside a submodule too" ($r.Code -eq 1 -and $r.Out -match 'libs/sub/three\.bin' -and $r.Out -match 'over 2 MB')
    Remove-Item "$sub\three.bin"
    Write-TestFile (Join-Path $work 'sm-deny.psd1') "@{ Name = 'tp'; SyncDenyPath = @('libs/sub/vault/*') }"
    New-Item -ItemType Directory "$sub\vault" | Out-Null; Set-Content "$sub\vault\k.txt" 'k'
    $r = Wait-Remote (Start-Remote $dryP $par @{ MQ_PROJECT_CONFIG = (Join-Path $work 'sm-deny.psd1') })
    Check 'submodule guard: a SyncDenyPath written from the top (libs/sub/vault/*) matches inside the submodule' ($r.Code -eq 1 -and $r.Out -match 'libs/sub/vault/k\.txt' -and $r.Out -match 'matches libs/sub/vault/\*')
    Remove-Item -Recurse -Force "$sub\vault"
    Set-Content "$sub\.gitignore" 'ignored.exe'; Set-Content "$sub\ignored.exe" 'MZ'
    $r = Wait-Remote (Start-Remote $dryP $par)
    Check 'submodule guard: a file the submodule''s own .gitignore ignores is not refused (and does not travel)' ($r.Code -eq 0 -and $r.Out -match 'sync commit')

    # a submodule with no commit fails the sync (exit 1, named), before anything is written or sent
    $par2 = Join-Path $work 'sm\par2'; New-SubParent $par2
    Remove-Item -Recurse -Force "$par2\libs\sub"; git init -q "$par2\libs\sub"
    $key2 = Get-WorktreeKey $par2
    $r = Wait-Remote (Start-Remote $okRun $par2)
    Check "submodule without a commit: exit 1 and the message names it (exit $($r.Code))" ($r.Code -eq 1 -and $r.Out -match "submodule 'libs/sub' has no commit" -and -not (Test-Path "$root\wt\$key2"))
    # the same for a nested one
    $par3 = Join-Path $work 'sm\par3'; New-SubParent $par3
    Remove-Item -Recurse -Force "$par3\libs\sub\inner"; git init -q "$par3\libs\sub\inner"
    $r = Wait-Remote (Start-Remote $dryP $par3)
    Check 'submodule without a commit: a nested one too (exit 1, named by its path from the top)' ($r.Code -eq 1 -and $r.Out -match "submodule 'libs/sub/inner' has no commit")

    # a submodule that is not initialised here (an empty folder) is not sent: the run goes on and its folder stays empty
    $par4 = Join-Path $work 'sm\par4'; New-SubParent $par4
    Remove-Item -Recurse -Force "$par4\libs\sub"; New-Item -ItemType Directory "$par4\libs\sub" | Out-Null
    $key4 = Get-WorktreeKey $par4
    $r = Wait-Remote (Start-Remote $okRun $par4) 120
    Check "uninitialised submodule: not synced, said so, and the run is fine (exit $($r.Code))" ($r.Code -eq 0 -and $r.Out -match 'submodule libs/sub has no checkout here' -and (Test-Path "$root\wt\$key4\libs\sub") -and -not (Test-Path "$root\wt\$key4\libs\sub\.git") -and (Read-File "$root\wt\$key4\p.txt") -eq 'p1')

    # 24. the usage of a run (docs/transport/limits-and-usage.md, "Usage"). The stub commits 200 MB and burns 4 CPU-seconds of its own (its process time, not 4 s of the clock: on a loaded machine
    # it takes longer than 4 s and still burns the same CPU), and given a go file goes on until it exists.
    # `<run>\usage` is rewritten every tick; its final line (cpu_sec exact, peak_mb, avg_cores) is written before `exit`; the poll carries it as the 9th field, the result file
    # as peakCores, avgCores, cpuSec and runSec, the journal entry as attempts[].peakCores, avgCores, cpuSec; the probe has a `run=` line while it runs and `commit_free_gb`.
    $burn = Join-Path $work 'burn.ps1'
    Set-Content $burn '$b = New-Object byte[] (200MB); for ($i = 0; $i -lt $b.Length; $i += 4096) { $b[$i] = 1 }; [IO.File]::WriteAllText($args[0], "up"); $me = [Diagnostics.Process]::GetCurrentProcess(); $n = 0; while ($true) { $x = 1 + 1; if (++$n % 20000 -eq 0) { $me.Refresh(); if ($me.TotalProcessorTime.TotalSeconds -ge 4 -and -not ($args[1] -and -not [IO.File]::Exists($args[1]))) { break } } }; Write-Output burned'
    function Get-UsageFig([string]$line, [string]$key) { if ($line -match "(^|\s)$key=([0-9.]+)") { [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture) } else { -1 } }
    # The most CPU seconds a run of $runSec s may show: the stub's own 4, plus start-up and the sampler, which cost more CPU the more the machine is loaded (12.4 seen under load)
    # but never more than a couple of cores' worth of the run's own length; a runaway (a loop that never ends) still fails it.
    function Get-UsageCpuCeiling([double]$runSec) { 12 + 2 * $runSec }
    # A: the hang rule on (the default), held by a go file so the probe can look at the live run
    $up = Join-Path $work 'burn-up'; $go = Join-Path $work 'burn-go'
    Remove-Item $up, $go -ErrorAction SilentlyContinue
    $rf = Join-Path $work 'res-usage-a.json'
    $watch = New-RunDirWatcher
    $ua = Start-Remote @('-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-File', "`"$burn`"", "`"$up`"", "`"$go`"")
    Check 'usage: the stub is running (it has committed its 200 MB)' (Wait-Until { Test-Path $up } 90)
    $udir = (& $watch).FullName; $urun = Split-Path $udir -Leaf
    $seen = New-Object Collections.ArrayList
    Check 'usage: a usage file with a whole line of key=value tokens appears and is rewritten every tick (three different lines within 20 s)' (Wait-Until { $u = Read-File "$udir\usage"; if ($u -and $seen -notcontains $u) { [void]$seen.Add($u) }; $seen.Count -ge 3 } 20)
    $live = $seen | Select-Object -Last 1
    Check "usage: a tick has v=1 and no final=1, the committed memory is at least 150 MB and the CPU seconds grow ($live)" ($live -match '^v=1 run_sec=\d+ mem_mb=\d+ mem_max60_mb=\d+ peak_mb=\d+ cores30=[\d.]+ peak_cores=[\d.]+ cpu_sec=[\d.]+$' -and $live -notmatch 'final' -and (Get-UsageFig $live 'mem_mb') -ge 150 -and (Get-UsageFig $live 'peak_mb') -ge 200 -and (Get-UsageFig $seen[$seen.Count - 1] 'cpu_sec') -gt (Get-UsageFig $seen[0] 'cpu_sec'))
    $pr = Invoke-Agent $m 'probe' @{} 90
    $pkv = Read-ProbeOutput $pr.Out; $pruns = @(Read-ProbeRuns $pr.Out)
    Check "probe: a run= line for the live run with its memory (got $(@($pruns | ForEach-Object { "$($_.Id) $($_.MemMb) MB" }) -join '; '))" ($pruns.Count -eq 1 -and $pruns[0].Id -eq $urun -and $pruns[0].MemMb -ge 150 -and $pruns[0].PeakMb -ge 200 -and $pruns[0].RunSec -gt 0 -and $pkv.runners -eq '1')
    Check "probe: commit_free_gb is the commit headroom, a positive number (got '$($pkv.commit_free_gb)')" ([double]$pkv.commit_free_gb -gt 0)
    Check "probe: commit_limit_gb is the commit limit, at least the free commit, and commit_growable is 1, 0 or empty (got '$($pkv.commit_limit_gb)', '$($pkv.commit_growable)')" ([double]$pkv.commit_limit_gb -ge [double]$pkv.commit_free_gb -and $pr.Out -match '(?m)^commit_growable=[01]?\r?$')
    Set-Content $go 'go'
    $r = Wait-Remote $ua 90
    $j = Get-Content $rf -Raw | ConvertFrom-Json
    $fin = Read-File "$udir\usage"
    Check "usage: the final line says final=1, the exact CPU seconds (4 or more, the stub burns 4 of its own), 200 MB or more of peak, and an average above 0 cores ($fin)" ($r.Code -eq 0 -and $fin -match '^v=1 final=1 ' -and (Get-UsageFig $fin 'cpu_sec') -ge 4 -and (Get-UsageFig $fin 'cpu_sec') -le (Get-UsageCpuCeiling (Get-UsageFig $fin 'run_sec')) -and (Get-UsageFig $fin 'peak_mb') -ge 200 -and (Get-UsageFig $fin 'avg_cores') -gt 0 -and (Get-UsageFig $fin 'peak_cores') -ge (Get-UsageFig $fin 'avg_cores') -and (Get-UsageFig $fin 'run_sec') -ge 3)
    Check "usage: the result file carries peakMemMb, peakCores, avgCores, cpuSec and runSec ($($j.peakMemMb) MB, $($j.cpuSec) CPU s over $($j.runSec) s)" ([long]$j.peakMemMb -ge 200 -and [double]$j.cpuSec -ge 4 -and [double]$j.avgCores -gt 0 -and [double]$j.peakCores -ge [double]$j.avgCores -and [double]$j.runSec -ge 3)
    $pp = Invoke-Agent $m 'poll' @{ RunId = $urun; Offset = '0' } 30
    $pline = ($pp.Out -split "`r?`n" | Where-Object { $_ -like 'RC|*' } | Select-Object -Last 1)
    $ppl = Read-PollLine $pline
    Check "poll: the 9th field is the final tokens joined by `,` (cpu_sec $($ppl.CpuSec), avg_cores $($ppl.AvgCores)); the older fields are where they were" ($pline.Split('|').Count -eq 9 -and $pline.Split('|')[8] -match '^v=1,final=1,run_sec=\d+,' -and $ppl.CpuSec -ge 4 -and $ppl.AvgCores -gt 0 -and $ppl.PeakCores -gt 0 -and $ppl.RunSec -ge 3 -and $ppl.PeakMb -ge 200 -and $ppl.State -eq 'done' -and $ppl.Exit -eq 0)
    $jent = Get-ChildItem $env:MQ_JOURNAL_DIR -Filter '*.json' | Sort-Object LastWriteTime | Select-Object -Last 1 | ForEach-Object { [IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json }
    $ja = @($jent.attempts)[0]
    Check "journal: the attempt has peakMemMb, peakCores, avgCores and cpuSec ($($ja.peakMemMb) MB, $($ja.cpuSec) CPU s); the schema is still job-journal/1" ($jent.schema -eq 'job-journal/1' -and $ja.runId -eq $urun -and [long]$ja.peakMemMb -ge 200 -and [double]$ja.cpuSec -ge 4 -and [double]$ja.avgCores -gt 0 -and [double]$ja.peakCores -ge [double]$ja.avgCores)
    # B: the hang rule off (-IdleLimit 0): the sampler runs all the same; the stub burns 4 CPU-seconds of its own (4 or more, Get-UsageCpuCeiling at most)
    $rf = Join-Path $work 'res-usage-b.json'
    $watch = New-RunDirWatcher
    $ub = Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-File', "`"$burn`"", "`"$(Join-Path $work 'burn-up-b')`"")
    $seenB = New-Object Collections.ArrayList; $bst = @{ Dir = $null }
    [void](Wait-Until { if (-not $bst.Dir) { $d = & $watch; if ($d) { $bst.Dir = $d.FullName } }; if ($bst.Dir) { $u = Read-File "$($bst.Dir)\usage"; if ($u -and $u -notmatch 'final=1' -and $seenB -notcontains $u) { [void]$seenB.Add($u) } }; $ub.P.HasExited } 90)
    $r = Wait-Remote $ub 30
    $j = Get-Content $rf -Raw | ConvertFrom-Json
    $finB = Read-File "$($bst.Dir)\usage"
    Check "usage, hang rule off: the sampler still wrote a tick before the end ($($seenB.Count) seen) and the final line has 4 or more CPU seconds (and not a runaway's) and 200 MB or more (cpu_sec $(Get-UsageFig $finB 'cpu_sec'), peak_mb $(Get-UsageFig $finB 'peak_mb'))" ($r.Code -eq 0 -and $seenB.Count -ge 1 -and $finB -match '^v=1 final=1 ' -and (Get-UsageFig $finB 'cpu_sec') -ge 4 -and (Get-UsageFig $finB 'cpu_sec') -le (Get-UsageCpuCeiling (Get-UsageFig $finB 'run_sec')) -and (Get-UsageFig $finB 'peak_mb') -ge 200 -and [double]$j.cpuSec -ge 4 -and [double]$j.cpuSec -le (Get-UsageCpuCeiling $j.runSec))
    # The final line against what else touches `usage`, each held at the point by a hook that waits for a file the test makes (events, no timing). (The commands are a 4 s sleep:
    # the sampler ticks at least once, so `usage` exists before the command ends.)
    $sleep4 = '"Start-Sleep -Seconds 4"'
    #  a) a sampler tick in flight (holding the lock, its line not written yet) when the command ends: the final line waits for it (no exit yet) and is the one that stays
    $rf = Join-Path $work 'res-usage-tick.json'
    $watch = New-RunDirWatcher
    $tickRun = Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', $sleep4) $repo @{ MQ_REMOTE_TEST_HOLD_TICK = 1 }
    $tdir = ''
    Check 'usage vs tick: a tick is in flight (it holds the lock and says so)' (Wait-Until { $d = & $watch; if ($d) { $script:tdir = $d.FullName }; $script:tdir -and (Test-Path "$script:tdir\tick-hold") } 90)
    Check 'usage vs tick: the command ends' (Wait-Until { (Read-File "$script:tdir\log") -match 'command took' } 60)
    # (a negative wait: it can only pass by mistake, never fail by mistake. The exit file comes after the final line, which waits for the tick's lock.)
    Check 'usage vs tick: with the tick still in flight the final line, and so the exit file, wait for it' (-not (Wait-Until { Test-Path "$script:tdir\exit" } 3))
    Set-Content "$script:tdir\tick-go" 'go'
    $r = Wait-Remote $tickRun 90
    $finT = Read-File "$script:tdir\usage"
    Check "usage vs tick: after the tick is let go the final line is the last word and whole (exit $($r.Code): $finT)" ($r.Code -eq 0 -and $finT -match '^v=1 final=1 run_sec=\d+ .* cpu_sec=[\d.]+ avg_cores=[\d.]+$')
    #  b) a probe that has `usage` open (a hook holds its read) while the runner swaps the final line in: the swap is not refused, the line is the final one
    $rf = Join-Path $work 'res-usage-probe.json'
    $uh = Join-Path $work 'usage-probe-hold'; Remove-Item "$uh.held", "$uh.release" -ErrorAction SilentlyContinue
    $probeScript = Join-Path $work 'probe-hold.ps1'
    Set-Content $probeScript ". '$(Join-Path $repo 'lib\remote-lib.ps1')'; `$pm = Resolve-Machine (Import-Machines `$env:MQ_MACHINES) 'local'; `$pr = Invoke-Agent `$pm 'probe' @{} 90; Write-Output `"probe-exit=`$(`$pr.Code)`"; Write-Output `$pr.Out"
    $watch = New-RunDirWatcher
    $swapRun = Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', $sleep4) $repo @{ MQ_REMOTE_TEST_HOLD_FINAL_USAGE = 1 }
    $sdir = ''
    Check 'usage vs probe: the runner has the final line in usage.tmp and waits to swap it in (and a tick wrote `usage` before)' (Wait-Until { $d = & $watch; if ($d) { $script:sdir = $d.FullName }; $script:sdir -and (Test-Path "$script:sdir\usage-hold") -and (Test-Path "$script:sdir\usage") } 90)
    $probeRun = Start-Ps $probeScript '' $repo @{ MQ_REMOTE_TEST_USAGE_HOLD = $uh }
    Check 'usage vs probe: the probe has `usage` open and says so' (Wait-Until { Test-Path "$uh.held" } 90)
    Set-Content "$script:sdir\usage-go" 'go'
    Check 'usage vs probe: the swap goes through while the probe holds the file: the run ends (exit file)' (Wait-Until { Test-Path "$script:sdir\exit" } 60)
    $finP = Read-File "$script:sdir\usage"
    Set-Content "$uh.release" 'go'
    $pro = Wait-Remote $probeRun 90
    $r = Wait-Remote $swapRun 60
    Check "usage vs probe: the final line is the one in `usage`, the probe read went on and answered (run exit $($r.Code), probe $($pro.Code)): $finP" ($r.Code -eq 0 -and $finP -match '^v=1 final=1 ' -and $pro.Code -eq 0 -and $pro.Out -match 'probe-exit=0' -and $pro.Out -match '(?m)^runners=')
    #  c) the swap refused by a reader (simulated: the first N tries fail) is tried again, 5 tries in all, 50 ms apart; with no try left the run still ends well, without a final line
    $rf = Join-Path $work 'res-usage-retry.json'
    $watch = New-RunDirWatcher
    $r = Wait-Remote (Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '-ResultFile', "`"$rf`"", '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ MQ_REMOTE_TEST_USAGE_REPLACE_FAILS = 4 }) 90
    $finR = Read-File "$((& $watch).FullName)\usage"
    Check "usage swap: four refused tries then the fifth goes through: the final line is there (exit $($r.Code): $finR)" ($r.Code -eq 0 -and $finR -match '^v=1 final=1 ')
    $watch = New-RunDirWatcher
    $r = Wait-Remote (Start-Remote @('-IdleLimit', '0', '-NoProgress', '0', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"') $repo @{ MQ_REMOTE_TEST_USAGE_REPLACE_FAILS = 5 }) 90
    $finR5 = Read-File "$((& $watch).FullName)\usage"
    Check "usage swap: five refused tries: no final line, and the run is still its own good result (exit $($r.Code))" ($r.Code -eq 0 -and $finR5 -notmatch 'final=1')
    #  d) peak_cores counts only from a whole 10 s window: no line of a run younger than 10 s has a peak yet (seen above in case A)
    Check "usage: peak_cores counts from a whole 10 s window only: every tick of the first 10 s says 0.00 ($(@($seen | Where-Object { (Get-UsageFig $_ 'run_sec') -lt 10 }).Count) of $($seen.Count) ticks were that young)" (@($seen | Where-Object { (Get-UsageFig $_ 'run_sec') -lt 10 -and (Get-UsageFig $_ 'peak_cores') -gt 0 }).Count -eq 0)
    # a command that never started (cannot be found) has no usage line, and a worker's answer without the 9th field leaves the figures 0
    $rf = Join-Path $work 'res-usage-c.json'
    $r = Wait-Remote (Start-Remote @('-ResultFile', "`"$rf`"", '--', 'mq-no-such-program-here'))
    $j = Get-Content $rf -Raw | ConvertFrom-Json
    Check 'usage: a command that cannot be started leaves no final line and the result file says 0' ($r.Code -eq 127 -and [double]$j.cpuSec -eq 0 -and [double]$j.avgCores -eq 0 -and [double]$j.peakCores -eq 0 -and -not ((Get-ChildItem "$root\run" -Directory | Sort-Object CreationTime | Select-Object -Last 1 | ForEach-Object { Read-File "$($_.FullName)\usage" }) -match 'final=1'))
} finally { Remove-Fixture }
Complete-Tests
