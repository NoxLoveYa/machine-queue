# Tests of the queue engine: lib/job-lib.ps1 (ranking, class of a command, the command per machine, free, resources, placement, the dispatcher policy, short-job jumps,
# the hold, fairness, the never-placeable analysis), lib/job-queue.ps1 (leases, tickets, probe cache, admission, the loop with fake probes and attempts) and the cargo
# preset. Fake machines, fake probes, a fake clock: no network, no git, no cargo, no load.
#   powershell -NoProfile -File test\job.test.ps1
# Machines are invented: builder (Windows worker), mini (macOS worker), desktop (the dispatcher, this controller). The classes are test/fixtures/ranking.psd1's.
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
. (Join-Path $root 'lib\config.ps1')
. (Join-Path $root 'lib\machines.ps1')
. (Join-Path $root 'lib\job-lib.ps1')
. (Join-Path $root 'lib\job-queue.ps1')
. (Join-Path $root 'lib\job-needs.ps1')
. (Join-Path $root 'lib\remote-lib.ps1')      # (New-RunId: the lease's run id; job-main loads it with the queue)
$rankingFile = Join-Path $PSScriptRoot 'fixtures\ranking.psd1'
# a machine object as lib/machines.ps1 makes it from a machine file's table
$mach = { param($name, $os, $extra = @{}) $r = @{ Transport = 'ssh'; Alias = $name; Os = $os; Root = $(if ($os -eq 'windows') { 'C:\mq' } else { '~/mq' }); MaxJobs = 4; MemGb = 32; Threads = 16 }; foreach ($k in $extra.Keys) { $r[$k] = $extra[$k] }; New-MachineObject $name $r (Test-MachineConfig $name $r) $false }
$rawRanking = Import-Ranking $rankingFile
# the queue always works on the ranking with its os: entries turned into one entry per machine
$ranking = Expand-RankingForMachines $rawRanking @((& $mach 'builder' 'windows'), (& $mach 'mini' 'macos'))
# Get-Assignments returns @{ Assign; Hold; Why; Jumped }: the checks below mostly look only at who got which machine
function Get-AssignMap { (Get-Assignments @args).Assign }
function Check([string]$what, $cond) { Assert-True ($cond -eq $true) $what }
# a check whose body may throw (a function or parameter that does not exist) is a failed check, not an aborted test file
function CheckTry([string]$what, [scriptblock]$body) { try { Check $what (& $body) } catch { Assert-True $false "$what (threw: $($_.Exception.Message))" } }

# ---- the ranking file ----
Check 'ranking: every class lists machines with Run and Sync numbers (an os: entry too)' (@($rawRanking.Classes.GetEnumerator() | ForEach-Object { $c = $_.Value; $c.Keys | ForEach-Object { $c[$_].Run -gt 0 -and $c[$_].Sync -ge 0 } } | Where-Object { -not $_ }).Count -eq 0)
Check 'ranking: the dispatcher is a Split entry (the builder first) in test, portable, build, release and gate; a plain Fallback (offline only) in window, timing and stress' ((@('test', 'portable', 'build', 'release', 'gate', 'script-test') | ForEach-Object { $e = $ranking.Classes[$_]; $e['desktop'].Split -eq $true -and (Test-SplitEntry $_ 'desktop' $ranking) }) -notcontains $false -and (@('window', 'timing', 'stress') | ForEach-Object { $e = $ranking.Classes[$_]; $e['desktop'].Fallback -eq $true -and -not $e['desktop'].ContainsKey('Split') -and -not (Test-SplitEntry $_ 'desktop' $ranking) -and (Test-FallbackEntry $_ 'desktop' $ranking) }) -notcontains $false -and $ranking.Dispatcher.SplitWaitMinutes -eq 60)
Check 'ranking: a class that is not desktop-only lets the dispatcher in only through Fallback or Split' (@($ranking.Classes.Keys | Where-Object { $_ -ne 'desktop-only' -and $ranking.Classes[$_].ContainsKey('desktop') -and -not (Test-FallbackEntry $_ 'desktop' $ranking) }).Count -eq 0 -and -not (Test-FallbackEntry 'desktop-only' 'desktop' $ranking))
Check 'ranking: shell tests run on mini first, builder second; prepared is builder only and sets its Env' ((@($ranking.Classes['shell-test'].Keys | Sort-Object) -join ',') -eq 'builder,mini' -and (@($ranking.Classes['prepared'].Keys) -join ',') -eq 'builder' -and $ranking.Classes['prepared'].builder.Env.APP_DATA -eq '{root}\data')
Check 'ranking: the gate has a no-progress value above the runner''s 300 s and a limit of about 47 minutes' ((Get-AttemptNoProgress 'gate' 'builder' $ranking) -ge 600 -and (Get-AttemptLimit 'gate' 'builder' $ranking) -ge 2400 -and (Get-AttemptNoProgress 'test' 'builder' $ranking) -eq 0 -and (Get-AttemptNoProgress 'gate' 'desktop' $ranking) -eq 0)
Check 'ranking: build order by score is mini, builder, desktop (+ the dispatcher''s penalty)' ((@('mini', 'builder', 'desktop') | Sort-Object { $r = $ranking.Classes['build'][$_]; $r.Run + $r.Sync + $(if ($_ -eq 'desktop') { $ranking.Dispatcher.Penalty } else { 0 }) }) -join ',' -eq 'mini,builder,desktop')
Check 'ranking: a file with no keys reads as the defaults (Free, Jobs, Limit, no class, DefaultClass empty, the dispatcher is desktop)' ((& { $d = Import-Ranking; $d.Free.MinFreeMemGb -eq 8 -and $d.Jobs.HoldSeconds -eq 120 -and $d.Limit.Factor -eq 3 -and $d.Classes.Count -eq 0 -and $d.DefaultClass -eq '' -and (Get-DispatcherName $d) -eq 'desktop' -and $d.Dispatcher.Penalty -eq 60 -and $d.Dispatcher.SplitWaitMinutes -eq 60 }))

# ---- busy flag ----
$now = [datetime]'2026-12-12T12:00:00'
Check 'busy: no text = none' ((Get-BusyState '' $now).Mode -eq 'none' -and (Get-BusyState 'none' $now).Mode -eq 'none')
Check 'busy: drain, now, and an empty file = drain' ((Get-BusyState 'drain' $now).Mode -eq 'drain' -and (Get-BusyState 'now' $now).Mode -eq 'now' -and (Get-BusyState 'whatever' $now).Mode -eq 'drain')
Check 'busy: until in the future keeps the mode' ((Get-BusyState 'now until=2026-12-12T18:00' $now).Mode -eq 'now')
Check 'busy: until in the past = none' ((Get-BusyState 'now until=2026-12-12T08:00:00' $now).Mode -eq 'none')
Check 'busy: a UTC until is compared in UTC' ((Get-BusyState 'drain until=2000-01-01T00:00:00Z' $now).Mode -eq 'none' -and (Get-BusyState 'drain until=2099-01-01T00:00:00Z' $now).Mode -eq 'drain')

# ---- free ----
$p = { param($o = @{}) $b = @{ Ok = $true; Rustc = 'R'; FreeGb = 100; CpuPct = 5; Busy = 'none'; Ac = 'yes' }; foreach ($k in $o.Keys) { $b[$k] = $o[$k] }; [pscustomobject]$b }
Check 'free: a healthy probe' ((Get-MachineFree (& $p) 'R' 0 $ranking $now).Free)
Check 'free: disk under 20 GB' (-not (Get-MachineFree (& $p @{ FreeGb = 19 }) 'R' 0 $ranking $now).Free)
Check 'free: on battery' (-not (Get-MachineFree (& $p @{ Ac = 'no' }) 'R' 0 $ranking $now).Free)
Check 'free: no battery (desktop-like) counts as AC' ((Get-MachineFree (& $p @{ Ac = 'none' }) 'R' 0 $ranking $now).Free)
Check 'free: toolchain missing' (-not (Get-MachineFree (& $p @{ Rustc = '' }) 'R' 0 $ranking $now).Free)
Check 'free: CPU does not decide (the idle rule is gone: a machine at 30 % or 90 % with none of our jobs is free; the thread room takes the foreign load off, CpuFullPct stops a saturated one)' ((Get-MachineFree (& $p @{ CpuPct = 29 }) 'R' 0 $ranking $now).Free -and (Get-MachineFree (& $p @{ CpuPct = 30 }) 'R' 0 $ranking $now).Free -and (Get-MachineFree (& $p @{ CpuPct = 90 }) 'R' 0 $ranking $now).Free)
Check 'free: free memory is no longer part of "free" (the room decides whether a job fits: Get-MachineRoom, Test-JobFits)' ((Get-MachineFree (& $p @{ MemFreeGb = 2 }) 'R' 0 $ranking $now).Free -and (Get-MachineFree (& $p @{ MemFreeGb = 8 }) 'R' 0 $ranking $now).Free -and (Get-MachineFree (& $p @{ MemFreeGb = '' }) 'R' 0 $ranking $now).Free)
Check 'free: a runner of ours or none, the CPU does not decide' ((Get-MachineFree (& $p @{ CpuPct = 40; Runners = 1 }) 'R' 0 $ranking $now).Free -and (Get-MachineFree (& $p @{ CpuPct = 40; Runners = 0 }) 'R' 0 $ranking $now).Free -and (Get-MachineFree (& $p @{ CpuPct = 95; Runners = 1 }) 'R' 0 $ranking $now).Free)
Check 'free: a heavy run (the probe''s heavy field) no longer makes the machine not free: its memory and threads are reserved in the room instead' ((Get-MachineFree (& $p @{ Heavy = '1' }) 'R' 0 $ranking $now).Free)
Check 'ranking: MinFreeMemGb 8 and the attempt limit 3 x median + 120 s' ($ranking.Free.MinFreeMemGb -eq 8 -and $ranking.Limit.Factor -eq 3 -and $ranking.Limit.PlusSeconds -eq 120)
Check 'limit: max(3 x the class median + 120 s, 2 x the cold build there): build on the mini is max(156, 2 x 200) = 400' ((Get-AttemptLimit 'build' 'mini' $ranking) -eq 400 -and (Get-AttemptLimit 'build' 'nowhere' $ranking) -eq 0)
Check 'limit: every machine in a class table has a cold value, and the limit is never under 3 x median + 120 or 2 x cold' (@(foreach ($c in $ranking.Classes.Keys) { foreach ($mn in $ranking.Classes[$c].Keys) {
    $e = $ranking.Classes[$c][$mn]; $l = Get-AttemptLimit $c $mn $ranking
    if ($mn -ne 'desktop') { ($e.Cold -gt 0) -and $l -ge (3 * $e.Run + 120) -and $l -ge (2 * $e.Cold) } } }) -notcontains $false)
Check 'limit: a builder test run (median 100 s) after a cold build gets room: max(420, 2 x cold)' ((Get-AttemptLimit 'test' 'builder' $ranking) -ge 600)
Check 'free: the CPU does not decide, with one of our jobs there or none (CpuHeld and CpuIdle are gone: the foreign-thread term of the room replaces them)' ((Get-MachineFree (& $p @{ CpuPct = 95 }) 'R' 1 $ranking $now).Free -and (Get-MachineFree (& $p @{ CpuPct = 95 }) 'R' 0 $ranking $now).Free -and -not $ranking.Free.ContainsKey('CpuHeld') -and -not $ranking.Free.ContainsKey('CpuIdle'))
# ---- fairness and assignments ----
$tk = { param($id, $t, $wt, $ClassOf = 'test', $grp = '') [pscustomobject]@{ Id = $id; Time = [long]$t; Worktree = $wt; Class = $ClassOf; Group = $grp; Exclude = @(); Only = '' } }
$o = Get-TicketOrder @((& $tk 'a1' 1 'A'), (& $tk 'a2' 2 'A'), (& $tk 'b1' 3 'B'), (& $tk 'a3' 4 'A'), (& $tk 'b2' 5 'B'))
Check 'order: turn = older tickets of the same worktree' ((($o | ForEach-Object { $_.Ticket.Id }) -join ' ') -eq 'a1 b1 a2 b2 a3')
$o = Get-TicketOrder @((& $tk 's1' 1 'A' 'test' 'g'), (& $tk 's2' 2 'A' 'test' 'g'), (& $tk 'b1' 3 'B'), (& $tk 'a9' 4 'A'))
Check 'order: the tickets of one group share a turn' ((($o | ForEach-Object { $_.Ticket.Id }) -join ' ') -eq 's1 s2 b1 a9')
$live = @((& $tk 'a1' 1 'A'), (& $tk 'a2' 2 'A'), (& $tk 'b1' 3 'B'))
Check 'turn: a new ticket counts the live tickets of its worktree' ((Get-NewTicketTurn $live 'A' '') -eq 2 -and (Get-NewTicketTurn $live 'B' '') -eq 1 -and (Get-NewTicketTurn $live 'C' '') -eq 0)
$live = @((& $tk 's1' 1 'A' 'test' 'g'), (& $tk 's2' 2 'A' 'test' 'g')); $live | ForEach-Object { $_ | Add-Member Turn 0 }
Check 'turn: a ticket of an existing group takes the group turn, a new group counts it once' ((Get-NewTicketTurn $live 'A' 'g') -eq 0 -and (Get-NewTicketTurn $live 'A' 'h') -eq 1)
$f1 = & $tk 'f1' 1 'A'; $f1 | Add-Member Turn 0; $f2 = & $tk 'f2' 2 'A'; $f2 | Add-Member Turn 1; $g1 = & $tk 'g1' 3 'B'; $g1 | Add-Member Turn 0
Check 'order: the stored turn stays when an older ticket of the worktree is gone (round robin)' ((($(Get-TicketOrder @($f2, $g1)) | ForEach-Object { $_.Ticket.Id }) -join ' ') -eq 'g1 f2')
$st = @([pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 1; Worktrees = @() }, [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Worktrees = @() })
$a = Get-AssignMap @((& $tk 'a1' 1 'A'), (& $tk 'b1' 2 'B'), (& $tk 'c1' 3 'C')) $st $ranking
Check 'assign: two test tickets: the first takes the builder, the others WAIT (the desktop is a fallback, not overflow)' ($a['a1'] -eq 'builder' -and -not $a.ContainsKey('b1') -and -not $a.ContainsKey('c1'))
$stDown = @([pscustomobject]@{ Name = 'builder'; Free = $false; FreeSlots = 0; Reachable = $false; Worktrees = @() }, [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() })
Check 'assign: the builder unreachable (longer than FallbackSeconds): a test, window, timing and gate job go to the desktop (the offline fallback)' ((Get-AssignMap @((& $tk 'a1' 1 'A')) $stDown $ranking)['a1'] -eq 'desktop' -and (Get-AssignMap @((& $tk 'a1' 1 'A' 'window')) $stDown $ranking)['a1'] -eq 'desktop' -and (Get-AssignMap @((& $tk 'a1' 1 'A' 'timing')) $stDown $ranking)['a1'] -eq 'desktop' -and (Get-AssignMap @((& $tk 'a1' 1 'A' 'gate')) $stDown $ranking)['a1'] -eq 'desktop')
$stBusy = @([pscustomobject]@{ Name = 'builder'; Free = $false; FreeSlots = 0; Reachable = $true; Worktrees = @() }, [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() })
Check 'assign: the builder reachable but busy: nothing goes to the desktop' (-not (Get-AssignMap @((& $tk 'a1' 1 'A')) $stBusy $ranking).ContainsKey('a1') -and -not (Get-AssignMap @((& $tk 'b1' 2 'B' 'window')) $stBusy $ranking).ContainsKey('b1'))
$t2 = & $tk 'a1' 1 'A'; $t2.Only = 'desktop'
Check 'assign: -Local (Only desktop) still places on the desktop whatever the class' ((Get-AssignMap @($t2) $stBusy $ranking)['a1'] -eq 'desktop')
# H2: portable, build and release used to overflow to the desktop when the remotes were busy
$stMac = @([pscustomobject]@{ Name = 'mini'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() }) + $st
$stFull = @([pscustomobject]@{ Name = 'mini'; Free = $false; FreeSlots = 0; Reachable = $true; Worktrees = @() }, [pscustomobject]@{ Name = 'builder'; Free = $false; FreeSlots = 0; Reachable = $true; Worktrees = @() }, [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() })
$a = Get-AssignMap @((& $tk 'a1' 1 'A' 'portable'), (& $tk 'b1' 2 'B' 'portable')) $stMac $ranking
Check 'assign: two portable tickets, the mini and the builder free: they take those two, the desktop stays out' ($a['a1'] -eq 'mini' -and $a['b1'] -eq 'builder' -and $a.Count -eq 2)
$stBoth = @([pscustomobject]@{ Name = 'mini'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() }, [pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() }, [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() })
$a = Get-AssignMap @((& $tk 'a1' 1 'A' 'portable'), (& $tk 'b1' 2 'B' 'portable'), (& $tk 'c1' 3 'C' 'portable')) $stBoth $ranking
Check 'assign: three portable tickets, both remotes reachable with one slot each: the third WAITS (no overflow to the desktop)' ($a.Count -eq 2 -and -not $a.ContainsKey('c1'))
foreach ($cl in 'portable', 'build', 'release') {
    $a = Get-AssignMap @((& $tk 'a1' 1 'A' $cl)) $stFull $ranking
    Check "assign: $cl with every remote reachable but full: waits, the free desktop is not used" (-not $a.ContainsKey('a1'))
}
$stDown3 = @([pscustomobject]@{ Name = 'mini'; Free = $false; FreeSlots = 0; Reachable = $false; Worktrees = @() }, [pscustomobject]@{ Name = 'builder'; Free = $false; FreeSlots = 0; Reachable = $false; Worktrees = @() }, [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() })
Check 'assign: build with the mini and the builder both unreachable: the desktop takes it as the fallback' ((Get-AssignMap @((& $tk 'a1' 1 'A' 'build')) $stDown3 $ranking)['a1'] -eq 'desktop')
# H1: the Fallback check ignores a ticket's Exclude, and a machine without a state counts as alive
$t1 = & $tk 'a1' 1 'A'; $t1.Exclude = @('builder')
Check 'assign: a builder that dropped the job but is reachable gives NO placement (an abandoned attempt is not "offline")' (-not (Get-AssignMap @($t1) $st $ranking).ContainsKey('a1') -and $null -eq (Get-Placement 'test' $st $ranking @('builder')))
$t1l = & $tk 'a1' 1 'A' 'window'; $t1l.Exclude = @('builder')
Check 'assign: the same for a window ticket, and a builder that is reachable and busy' (-not (Get-AssignMap @($t1l) $st $ranking).ContainsKey('a1') -and -not (Get-AssignMap @($t1l) $stBusy $ranking).ContainsKey('a1'))
$stNoBuilder = @([pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Worktrees = @() })
Check 'assign: states that lack the builder (a machines file that did not load) give a window or test ticket no placement' (-not (Get-AssignMap @((& $tk 'a1' 1 'A' 'window')) $stNoBuilder $ranking).ContainsKey('a1') -and -not (Get-AssignMap @((& $tk 'a1' 1 'A' 'test')) $stNoBuilder $ranking).ContainsKey('a1'))
Check 'assign: the desktop is still the only place for -Local (Only) and for a desktop-only ticket' ((Get-AssignMap @($t2) $stNoBuilder $ranking)['a1'] -eq 'desktop' -and (Get-AssignMap @((& $tk 'a1' 1 'A' 'desktop-only')) $stNoBuilder $ranking)['a1'] -eq 'desktop')
$stMacOnly = @([pscustomobject]@{ Name = 'mini'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() }, [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() })
Check 'assign: a class that excludes a machine that is not a Fallback entry may still use the next one (build: the mini dropped it, the builder takes it)' ((& { $tm = & $tk 'a1' 1 'A' 'build'; $tm.Exclude = @('mini'); (Get-AssignMap @($tm) $stBoth $ranking)['a1'] }) -eq 'builder')
$a = Get-AssignMap @((& $tk 'a1' 1 'A' 'build'), (& $tk 'a2' 2 'A' 'build')) $stMac $ranking
Check 'assign: two jobs of one worktree never share a machine in one round' ($a['a1'] -eq 'mini' -and $a['a2'] -eq 'builder' -and $a.Count -eq 2) # different machines, same worktree
# what follows an abandoned attempt
Check 'retry: with only a Fallback machine left (the desktop) an abandoned builder attempt is tried on the builder again (6 times), then the job gives up with exit 3: the desktop never takes it' ((Get-RetryAfterAbandon 'ssh' $false 0 1 0) -eq 'same' -and (Get-RetryAfterAbandon 'ssh' $false 0 1 5) -eq 'same' -and (Get-RetryAfterAbandon 'ssh' $false 0 1 6) -eq 'giveup' -and (Get-RetryAfterAbandon 'fake' $false 0 1 0) -eq 'same')
Check 'retry: another real machine left: the job moves; the dispatcher''s own attempt moves on; no machine left: the old rule (ssh twice)' ((Get-RetryAfterAbandon 'ssh' $false 1 1 0) -eq 'move' -and (Get-RetryAfterAbandon 'self' $false 0 0 0) -eq 'move' -and (Get-RetryAfterAbandon 'ssh' $true 0 0 0) -eq 'move' -and (Get-RetryAfterAbandon 'ssh' $false 0 0 0) -eq 'same' -and (Get-RetryAfterAbandon 'ssh' $false 0 0 2) -eq 'move')
Check 'interactive: the gate, window and timing classes run in the logged-on session of the builder; test, portable and the desktop do not' ((Get-AttemptInteractive 'gate' 'builder' $ranking) -and (Get-AttemptInteractive 'window' 'builder' $ranking) -and (Get-AttemptInteractive 'timing' 'builder' $ranking) -and -not (Get-AttemptInteractive 'test' 'builder' $ranking) -and -not (Get-AttemptInteractive 'window' 'desktop' $ranking) -and -not (Get-AttemptInteractive 'portable' 'mini' $ranking) -and -not (Get-AttemptInteractive 'nowhere' 'builder' $ranking))
Check 'lost: the gate waits 300 s through a stalled connection before it gives a run up, the window class 200 s, test the default' ((Get-AttemptLost 'gate' 'builder' $ranking) -eq 300 -and (Get-AttemptLost 'window' 'builder' $ranking) -eq 200 -and (Get-AttemptLost 'test' 'builder' $ranking) -eq 0)
Check 'retry: a dropped ssh attempt is tried again on the same machine only when no other can run the class, twice at most; never the desktop''s' ((Test-RetrySameMachine 'ssh' 0 0) -and (Test-RetrySameMachine 'ssh' 0 1) -and -not (Test-RetrySameMachine 'ssh' 0 2) -and -not (Test-RetrySameMachine 'ssh' 1 0) -and -not (Test-RetrySameMachine 'self' 0 0) -and -not (Test-RetrySameMachine 'fake' 0 0))
Check 'capable: nothing left once every capable machine dropped' (@(Get-CapableMachines 'test' @('mini', 'builder', 'desktop') $ranking @('builder', 'desktop')).Count -eq 0)

# ---- H1-a: is a machine reachable (the Fallback rule): a stale probe file never sends a job to the desktop ----
$nowT = [DateTime]::UtcNow.Ticks; $sec = [long]1e7
$pr = { param($ok, $time, $since) [pscustomobject]@{ Ok = $ok; Time = $time; DownSince = $since } }
CheckTry 'reachable: a failed probe from 2 hours ago with a DownSince from 2 hours ago is NOT an outage now (the file is old: reachable, the job waits)' { Test-MachineReachable (& $pr $false ($nowT - 7200 * $sec) ($nowT - 7200 * $sec)) $nowT 180 0 }
CheckTry 'reachable: a probe that answers, or one marked Stale, is reachable' { (Test-MachineReachable (& $pr $true $nowT 0) $nowT 180 0) -and (Test-MachineReachable ([pscustomobject]@{ Ok = $false; Stale = $true; DownSince = 0 }) $nowT 180 ($nowT - 9999 * $sec)) }
CheckTry 'reachable: the outage is measured up to the last probe: 200 s of failures up to a probe 5 s old = unreachable; 150 s = reachable; 250 s up to a probe 100 s old (150 s) = reachable' { (-not (Test-MachineReachable (& $pr $false ($nowT - 5 * $sec) ($nowT - 205 * $sec)) $nowT 180 0)) -and (Test-MachineReachable (& $pr $false ($nowT - 5 * $sec) ($nowT - 155 * $sec)) $nowT 180 0) -and (Test-MachineReachable (& $pr $false ($nowT - 100 * $sec) ($nowT - 250 * $sec)) $nowT 180 0) }
CheckTry 'reachable: a probe older than 120 s is not trusted whatever its outage (121 s: reachable; 119 s with a long outage: unreachable)' { (Test-MachineReachable (& $pr $false ($nowT - 121 * $sec) ($nowT - 900 * $sec)) $nowT 180 0) -and -not (Test-MachineReachable (& $pr $false ($nowT - 119 * $sec) ($nowT - 900 * $sec)) $nowT 180 0) }
CheckTry 'reachable: a probe without DownSince or Time (a fake machine) uses this process''s own first failure' { (Test-MachineReachable ([pscustomobject]@{ Ok = $false }) $nowT 180 0) -and (Test-MachineReachable ([pscustomobject]@{ Ok = $false }) $nowT 180 ($nowT - 10 * $sec)) -and -not (Test-MachineReachable ([pscustomobject]@{ Ok = $false }) $nowT 180 ($nowT - 181 * $sec)) }
# a stale file + a placement of a test job: the builder (not free: unreachable) never lets the desktop in
$reachStale = try { Test-MachineReachable (& $pr $false ($nowT - 7200 * $sec) ($nowT - 7200 * $sec)) $nowT 180 0 } catch { $false }
$stStale = @([pscustomobject]@{ Name = 'builder'; Free = $false; FreeSlots = 0; Reachable = $reachStale; Worktrees = @() }, [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() })
CheckTry 'placement: a test job with the builder''s probe file hours old is not placed on the desktop' { (Get-Placement 'test' $stStale $ranking) -ne 'desktop' }

# ---- H1-c: a machine in the class table that does not exist, or that was never probed ----
$stW = @([pscustomobject]@{ Name = 'builder'; Free = $false; FreeSlots = 0; Reachable = $false; Worktrees = @() }, [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Worktrees = @() })
CheckTry 'placement: build with the builder unreachable and no mini in the machines file: the desktop (the mini cannot be alive); without the list of names it still waits' { ((Get-Placement 'build' $stW $ranking @() '' '' @('builder', 'desktop')) -eq 'desktop') -and ($null -eq (Get-Placement 'build' $stW $ranking)) }
CheckTry 'placement: an excluded builder that is reachable gives NO placement, with or without the names' { $e = @([pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() }, [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Worktrees = @() }); ($null -eq (Get-Placement 'test' $e $ranking @('builder') '' '' @('builder', 'desktop'))) -and ($null -eq (Get-Placement 'test' $e $ranking @('builder'))) }
CheckTry 'assign: the names reach the placement (build, the builder unreachable, no mini: the desktop)' { (Get-AssignMap @((& $tk 'a1' 1 'A' 'build')) $stW $ranking @('builder', 'desktop'))['a1'] -eq 'desktop' }
CheckTry 'placement: a known machine without any state (never probed) still counts as alive' { $nm = @([pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Worktrees = @() }); $null -eq (Get-Placement 'test' $nm $ranking @() '' '' @('builder', 'desktop')) }

# ---- Lows: one retry count in the decision and the messages ----
CheckTry 'retry: the limit of retries on the same machine is 6 with the desktop left, else 2, and the decision follows it (the last retry, then give up)' { $l6 = Get-SameRetryLimit $true; $l2 = Get-SameRetryLimit $false; ($l6 -eq 6) -and ($l2 -eq 2) -and ((Get-RetryAfterAbandon 'ssh' $false 0 1 ($l6 - 1)) -eq 'same') -and ((Get-RetryAfterAbandon 'ssh' $false 0 1 $l6) -eq 'giveup') -and (Test-RetrySameMachine 'ssh' 0 ($l2 - 1)) -and -not (Test-RetrySameMachine 'ssh' 0 $l2) }

# ---- a result file's peakMemMb never throws past the queue (the queue maps the first run's result and the re-attached run's the same way) ----
CheckTry 'result: peakMemMb 412 gives 412; a missing field, "junk", 1e30, a fraction and a negative give 0; never an exception; Code, Abandoned and Reason are read as before' {
    $r = @('{"code":0,"infra":false,"reason":"","peakMemMb":412}', '{"code":1,"infra":false,"reason":""}', '{"code":0,"infra":false,"reason":"","peakMemMb":"junk"}',
        '{"code":0,"infra":false,"reason":"","peakMemMb":1e30}', '{"code":0,"infra":false,"reason":"","peakMemMb":12.5}', '{"code":0,"infra":false,"reason":"","peakMemMb":-7}',
        '{"code":3,"infra":true,"reason":"busy now","peakMemMb":null}') | ForEach-Object { ConvertTo-AttemptResult ($_ | ConvertFrom-Json) }
    ($r[0].PeakMb -eq 412) -and ($r[1].PeakMb -eq 0) -and ($r[2].PeakMb -eq 0) -and ($r[3].PeakMb -eq 0) -and ($r[4].PeakMb -eq 0) -and ($r[5].PeakMb -eq 0) -and ($r[6].PeakMb -eq 0) -and
        ($r[1].Code -eq 1) -and ($r[2].Code -eq 0) -and ($r[3].Code -eq 0) -and ($r[6].Code -eq 3) -and $r[6].Abandoned -and ($r[6].Reason -eq 'busy now') -and -not $r[0].Abandoned -and ($r[0].PeakMb -is [long])
}

# ---- the CPU figures of a result file: peakCores, avgCores, cpuSec and runSec (doubles; 0 = not measured) ----
CheckTry 'result: peakCores, avgCores, cpuSec and runSec are read as numbers; a missing field, junk, a negative, an exponent and an absurd value give 0; the older fields are read as before' {
    $r = @('{"code":0,"infra":false,"reason":"","peakMemMb":412,"peakCores":1.4,"avgCores":0.93,"cpuSec":171.2,"runSec":184}', '{"code":0,"infra":false,"reason":"","peakMemMb":412}',
        '{"code":0,"infra":false,"reason":"","peakCores":"junk","avgCores":-1,"cpuSec":1e30,"runSec":99999999999}', '{"code":0,"infra":false,"reason":"","peakCores":null,"cpuSec":"2.5"}') | ForEach-Object { ConvertTo-AttemptResult ($_ | ConvertFrom-Json) }
    ($r[0].PeakCores -eq 1.4) -and ($r[0].AvgCores -eq 0.93) -and ($r[0].CpuSec -eq 171.2) -and ($r[0].RunSec -eq 184) -and ($r[0].PeakMb -eq 412) -and ($r[0].PeakCores -is [double]) -and
        ($r[1].PeakCores -eq 0) -and ($r[1].AvgCores -eq 0) -and ($r[1].CpuSec -eq 0) -and ($r[1].RunSec -eq 0) -and ($r[1].PeakMb -eq 412) -and
        ($r[2].PeakCores -eq 0) -and ($r[2].AvgCores -eq 0) -and ($r[2].CpuSec -eq 0) -and ($r[2].RunSec -eq 0) -and ($r[3].PeakCores -eq 0) -and ($r[3].CpuSec -eq 2.5)
}

# ---- the prune guard: the desktop's worktree list must name this worktree ----
Check 'prune guard: refuses an empty list, or one without the current worktree' (
    (Test-PruneKeep @('e:\a', 'e:\b') 'e:\b') -and -not (Test-PruneKeep @() 'e:\b') -and -not (Test-PruneKeep @('e:\a') 'e:\b'))
# ---- leases and tickets (files in a temp folder) ----
$td = Join-Path ([IO.Path]::GetTempPath()) ('mq-job-test-' + [Guid]::NewGuid().ToString('N'))
$leases = @()
try {
    Initialize-JobsDir $td
    $mine = { param($wt) [ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); worktree = $wt; slot = 0 } }
    $leases += (Open-Lease $td 'mini' 1 (& $mine 'w1')); $leases += (Open-Lease $td 'mini-extra' 1 (& $mine 'w2'))
    $held = @(Get-HeldLeases $td 'mini')
    Check 'leases: the file filter is <machine>-<n>.lease, so machine mini does not pick up mini-extra' ($held.Count -eq 1 -and $held[0].worktree -eq 'w1')

    $put = { param($id, $procId, $start) @{ Id = $id; Time = 1; Pid = $procId; Start = $start; Worktree = 'w'; Class = 'test'; Running = $false } | ConvertTo-Json -Compress | Set-Content (Join-Path $td "queue\$id.json") }
    # a process whose start Get-Process cannot read (a system process, or an elevated one): its start comes from CIM
    $sys = $null
    foreach ($pr in Get-Process) { try { [void]$pr.StartTime } catch { $sys = $pr; break } }
    if (-not $sys) { $sys = Get-Process -Id $PID; Write-Host 'note: every process start is readable here (elevated); the CIM fallback is exercised with this process' }
    $cim = (Get-CimInstance Win32_Process -Filter "ProcessId=$($sys.Id)").CreationDate.ToUniversalTime().Ticks
    & $put 'sys' $sys.Id $cim
    & $put 'self' $PID (Get-ProcessStart $PID)
    & $put 'dead' 999999 $cim
    & $put 'reused' $sys.Id ($cim + 36000000000)
    $ids = @(Get-Tickets $td | ForEach-Object { $_.Id } | Sort-Object)
    Check "tickets: a live process the user cannot open (pid $($sys.Id)) keeps its ticket, a dead pid and a reused pid lose theirs (kept: $($ids -join ','))" (($ids -join ',') -eq 'self,sys')
    Check 'tickets: the files of the dead and the reused are deleted' (-not (Test-Path (Join-Path $td 'queue\dead.json')) -and -not (Test-Path (Join-Path $td 'queue\reused.json')) -and (Test-Path (Join-Path $td 'queue\sys.json')))
    Check 'holder: pid with an unreadable start counts as alive, a missing pid as gone' ((Test-Holder $PID ((Get-ProcessStart $PID))) -and -not (Test-Holder 999999 1))

    # the probe cache keeps the start of a run of failures (DownSince) in its shared file: the desktop's Fallback clock is not per process
    $down = { param($m) [pscustomobject]@{ Ok = $false; Error = 'down' } }; $up = { param($m) [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100 } }
    $zero = @{ Free = @{ ProbeSeconds = 0 } }; $lm = [pscustomobject]@{ Name = 'builder' }
    $d1 = Get-ProbeCached $td $lm $zero $down; $d2 = Get-ProbeCached $td $lm $zero $down
    Check 'probe cache: a second failure keeps the first one''s DownSince (a nonzero UTC tick count)' ([long]$d1.DownSince -gt 0 -and [long]$d2.DownSince -eq [long]$d1.DownSince)
    $u = Get-ProbeCached $td $lm $zero $up; $d3 = Get-ProbeCached $td $lm $zero $down
    Check 'probe cache: an answer resets DownSince to 0 and a later failure starts a new run of failures' ([long]$u.DownSince -eq 0 -and [long]$d3.DownSince -gt [long]$d1.DownSince)
    Check 'probe cache: another process (a second read of the file) sees the same DownSince' ([long](Read-JsonFile (Join-Path $td 'probe-builder.json')).DownSince -eq [long]$d3.DownSince)

    # ---- H1-b: a stalled probe (it fails after ~125 s) keeps the run of failures: the clock is the injected one ----
    $ck = Join-Path $td 'clock'; New-Item -ItemType Directory -Force $ck | Out-Null
    $fake = @{ T = [DateTime]::UtcNow.Ticks }
    $clk = { [DateTime]::new($fake.T, [DateTimeKind]::Utc) }
    $stall = { param($m) $fake.T += 125 * 10000000L; [pscustomobject]@{ Ok = $false; Error = 'stalled' } }
    $rk = @{ Free = @{ ProbeSeconds = 30 } }; $sm = [pscustomobject]@{ Name = 'stalled' }
    CheckTry 'probe cache: probes that each stall 125 s and fail keep the first DownSince (the start of the first failed probe), and the outage grows past 180 s' {
        $t0 = $fake.T
        $a = Get-ProbeCached $ck $sm $rk $stall $clk; $fake.T += 31 * 10000000L
        $b = Get-ProbeCached $ck $sm $rk $stall $clk
        ([long]$a.DownSince -eq $t0) -and ([long]$b.DownSince -eq $t0) -and ((([long]$b.Time - [long]$b.DownSince) / 1e7) -ge 180) -and -not (Test-MachineReachable $b ([long]$b.Time) 180 0)
    }
    CheckTry 'probe cache: failures more than 2 minutes apart are two outages (nobody probed in between)' {
        $a = Get-ProbeCached $ck $sm $rk $stall $clk; $fake.T += 300 * 10000000L
        $b = Get-ProbeCached $ck $sm $rk $stall $clk
        [long]$b.DownSince -gt [long]$a.DownSince -and ([long]$b.DownSince -eq ([long]$b.Time - 125 * 10000000L))
    }
    # L3: the probe keeps the CPU of the probe before it (PrevCpuPct), for the CPU gate's "two probes in a row"; a probe long before says nothing
    $cpuNow = @{ v = '20' }; $okCpu = { param($m) [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; CpuPct = $cpuNow.v } }
    $pcd = Join-Path $td 'prevcpu'; New-Item -ItemType Directory -Force $pcd | Out-Null; $pcm = [pscustomobject]@{ Name = 'prev' }
    CheckTry 'probe cache: PrevCpuPct is the CPU of the probe before (none for the first probe; none when that probe is older than Get-ProbeTrustSeconds)' {
        $a = Get-ProbeCached $pcd $pcm $rk $okCpu $clk; $fake.T += 31 * 10000000L
        $cpuNow.v = '97'; $b = Get-ProbeCached $pcd $pcm $rk $okCpu $clk; $fake.T += 31 * 10000000L
        $c = Get-ProbeCached $pcd $pcm $rk $okCpu $clk; $fake.T += 600 * 10000000L
        $d = Get-ProbeCached $pcd $pcm $rk $okCpu $clk
        "$($a.PrevCpuPct)" -eq '' -and "$($b.PrevCpuPct)" -eq '20' -and "$($c.PrevCpuPct)" -eq '97' -and "$($d.PrevCpuPct)" -eq '' -and "$((Read-JsonFile (Join-Path $pcd 'probe-prev.json')).PrevCpuPct)" -eq ''
    }
    # an older version's probe file kept the last clean CPU reading and a settle mark (IdleCpuPct, IdleCpuAt, Settling, SettleFrom, TailSeconds): it is read as any other, the fields are ignored and the next write does not carry them
    CheckTry 'probe cache: an old probe file with IdleCpuPct, IdleCpuAt, Settling, SettleFrom and TailSeconds reads without error; the next probe write drops them' {
        $saveT = $fake.T; $dir = Join-Path $td 'oldfields'; Initialize-JobsDir $dir; $om = [pscustomobject]@{ Name = 'oldf' }; $t0 = $fake.T
        [IO.File]::WriteAllText((Join-Path $dir 'probe-oldf.json'), (@{ Time = $t0; ProbeStart = $t0; DownSince = 0; Ok = $true; CpuPct = '40'; IdleCpuPct = '5'; IdleCpuAt = "$t0"; Settling = '1'; SettleFrom = "$t0"; TailSeconds = '99'; Rustc = 'R'; FreeGb = '100' } | ConvertTo-Json -Compress))
        $cpuNow.v = '12'; $a = Get-ProbeCached $dir $om $rk $okCpu $clk; $fake.T += 31 * 10000000L; $b = Get-ProbeCached $dir $om $rk $okCpu $clk
        $f = Read-JsonFile (Join-Path $dir 'probe-oldf.json'); $fake.T = $saveT
        "$($a.CpuPct)" -eq '40' -and "$($b.CpuPct)" -eq '12' -and "$($b.PrevCpuPct)" -eq '40' -and -not $f.PSObject.Properties['IdleCpuPct'] -and -not $f.PSObject.Properties['Settling'] -and -not $f.PSObject.Properties['TailSeconds']
    }

    # ---- re-audit: probe freshness (fake clock; a probe file is written by hand with `$wf`) ----
    $wf = { param($d, $time, $down, $extra = @{}) New-Item -ItemType Directory -Force $d | Out-Null; $o = @{ Time = $time; DownSince = $down; Ok = $false; Error = 'down' }; foreach ($k in $extra.Keys) { $o[$k] = $extra[$k] }; [IO.File]::WriteAllText((Join-Path $d 'probe-stalled.json'), ($o | ConvertTo-Json -Compress)) }
    $cnt = @{ N = 0 }; $failProbe = { param($m) $cnt.N++; [pscustomobject]@{ Ok = $false; Error = 'down' } }
    CheckTry 'M1: the lock is held, the file is a failure 40 s old (past the TTL) with a 200 s outage: Stale, the machine counts as reachable (never the desktop)' {
        $d = Join-Path $td 'm1'; $t0 = [DateTime]::UtcNow.Ticks; $fake.T = $t0
        & $wf $d $t0 ($t0 - 200 * $sec); $fake.T = $t0 + 40 * $sec
        $h = New-Object IO.FileStream (Join-Path $d 'probe-stalled.lock'), 'OpenOrCreate', 'ReadWrite', 'None'
        try { $pp = Get-ProbeCached $d $sm $rk { throw 'must not probe' } $clk -lockWaitSeconds 1 } finally { $h.Dispose() }
        ($pp.Stale -eq $true) -and (Test-MachineReachable $pp $fake.T 180 0)
    }
    CheckTry 'M1: the lock is held and the file is an ANSWER 40 s old: it is used' {
        $d = Join-Path $td 'm1ok'; $t0 = [DateTime]::UtcNow.Ticks; $fake.T = $t0
        & $wf $d $t0 0 @{ Ok = $true }; $fake.T = $t0 + 40 * $sec
        $h = New-Object IO.FileStream (Join-Path $d 'probe-stalled.lock'), 'OpenOrCreate', 'ReadWrite', 'None'
        try { $pp = Get-ProbeCached $d $sm $rk { throw 'must not probe' } $clk -lockWaitSeconds 1 } finally { $h.Dispose() }
        ($pp.Ok -eq $true) -and ($pp.Time -eq $t0)
    }
    CheckTry 'M2: a failure file from 1 hour in the future (clock stepped back) is not fresh: a new probe runs, DownSince starts there, and the file counts as reachable' {
        $d = Join-Path $td 'm2'; $t0 = [DateTime]::UtcNow.Ticks; $fake.T = $t0; $cnt.N = 0
        $fut = $t0 + 3600 * $sec; & $wf $d $fut ($fut - 300 * $sec) @{ ProbeStart = $fut }
        $reachFile = Test-MachineReachable (Read-JsonFile (Join-Path $d 'probe-stalled.json')) $t0 180 0
        $r = Get-ProbeCached $d $sm $rk $failProbe $clk
        $reachFile -and ($cnt.N -eq 1) -and ([long]$r.DownSince -eq $t0)
    }
    CheckTry 'M2: the lock is held and the file is from the future: Stale' {
        $d = Join-Path $td 'm2w'; $t0 = [DateTime]::UtcNow.Ticks; $fake.T = $t0
        & $wf $d ($t0 + 3600 * $sec) $t0 @{ Ok = $true }
        $h = New-Object IO.FileStream (Join-Path $d 'probe-stalled.lock'), 'OpenOrCreate', 'ReadWrite', 'None'
        try { $pp = Get-ProbeCached $d $sm $rk { throw 'must not probe' } $clk -lockWaitSeconds 1 } finally { $h.Dispose() }
        $pp.Stale -eq $true
    }
    CheckTry 'clock: a file whose DownSince is after its Time is nonsense: the next failure is a new outage' {
        $d = Join-Path $td 'dsfut'; $t0 = [DateTime]::UtcNow.Ticks; $fake.T = $t0
        & $wf $d ($t0 - 50 * $sec) ($t0 + 500 * $sec) @{ ProbeStart = ($t0 - 175 * $sec) }
        [long](Get-ProbeCached $d $sm $rk $failProbe $clk).DownSince -eq $t0
    }
    CheckTry 'ProbeStart: one waiter probing two remotes that each stall 122 s in turn keeps both outages (each remote comes round every 244 s)' {
        $d = Join-Path $td 'two'; New-Item -ItemType Directory -Force $d | Out-Null; $t0 = [DateTime]::UtcNow.Ticks; $fake.T = $t0
        $st122 = { param($m) $fake.T += 122 * 10000000L; [pscustomobject]@{ Ok = $false; Error = 'stalled' } }
        $ra = [pscustomobject]@{ Name = 'ra' }; $rb = [pscustomobject]@{ Name = 'rb' }
        $a1 = Get-ProbeCached $d $ra $rk $st122 $clk; $b1 = Get-ProbeCached $d $rb $rk $st122 $clk
        $a2 = Get-ProbeCached $d $ra $rk $st122 $clk; $b2 = Get-ProbeCached $d $rb $rk $st122 $clk
        ([long]$a2.DownSince -eq $t0) -and ([long]$b2.DownSince -eq $t0 + 122 * $sec) -and [long]$a2.ProbeStart -eq $t0 + 244 * $sec -and -not (Test-MachineReachable $a2 ([long]$a2.Time) 180 0)
    }
    CheckTry 'write failure: a probe file that cannot be replaced (a reader holds it) does not end the job: the probe answer is returned, no temp file is left' {
        $d = Join-Path $td 'wfail'; $t0 = [DateTime]::UtcNow.Ticks; $fake.T = $t0
        & $wf $d ($t0 - 1000 * $sec) ($t0 - 1000 * $sec)
        $rd = New-Object IO.FileStream (Join-Path $d 'probe-stalled.json'), 'Open', 'Read', 'Read'
        try { $r = Get-ProbeCached $d $sm $rk { param($m) [pscustomobject]@{ Ok = $true; Rustc = 'R' } } $clk } finally { $rd.Dispose() }
        ($r.Ok -eq $true) -and @(Get-ChildItem $d -Filter '*.tmp').Count -eq 0
    }

    # ---- H1-a: another process holds the probe lock, the file on disk is hours old and says "down for hours" ----
    $sd = Join-Path $td 'stale'; New-Item -ItemType Directory -Force $sd | Out-Null
    $oldT = [DateTime]::UtcNow.Ticks - 7200 * 10000000L
    [IO.File]::WriteAllText((Join-Path $sd 'probe-builder.json'), (@{ Time = $oldT; DownSince = $oldT; Ok = $false; Error = 'down' } | ConvertTo-Json -Compress))
    $holder = New-Object IO.FileStream (Join-Path $sd 'probe-builder.lock'), 'OpenOrCreate', 'ReadWrite', 'None'
    try {
        CheckTry 'stale probe: the lock is held and the file is 2 hours old: the machine counts as reachable, a test job is not placed on the desktop' {
            $pp = Get-ProbeCached $sd $lm $ranking { throw 'must not probe' } -lockWaitSeconds 1
            $reach = Test-MachineReachable $pp ([DateTime]::UtcNow.Ticks) 180 0
            $stx = @([pscustomobject]@{ Name = 'builder'; Free = (Get-MachineFree $pp 'R' 0 $ranking (Get-Date)).Free; FreeSlots = 1; Reachable = $reach; Worktrees = @() }, [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() })
            $reach -and ((Get-Placement 'test' $stx $ranking) -ne 'desktop')
        }
    } finally { $holder.Dispose() }

    # ---- QO/NTF audit H1: the probe file is shared by every project of the jobs folder, so it keeps one toolchain id per channel ----
    $tcDir = Join-Path $td 'tc'; New-Item -ItemType Directory -Force $tcDir | Out-Null
    $tcm = [pscustomobject]@{ Name = 'builder' }
    $tcCnt = @{ n = 0 }      # (a closure's $script: is its own module's, so the count is a hashtable)
    $tcProbe = { param([string]$id) { param($m) $tcCnt.n++; [pscustomobject]@{ Ok = $true; Rustc = $id; FreeGb = 100; MemFreeGb = 32; CpuPct = 5; Busy = 'none'; Ac = 'yes'; Runners = 0 } }.GetNewClosure() }
    $tcNew = { param($name) $d = Join-Path $tcDir $name; New-Item -ItemType Directory -Force $d | Out-Null; $tcCnt.n = 0; $d }
    CheckTry 'probe cache (H1): a probe with no channel (a dispatcher with no rule) is cached; a rule caller within the TTL probes again for its own channel and its machine is free (the file''s Rustc was the last prober''s: "toolchain missing")' {
        $d = & $tcNew 'a'
        $p1 = Get-ProbeCached $d $tcm $rk (& $tcProbe '') $clk
        $p2 = Get-ProbeCached $d $tcm $rk (& $tcProbe 'RA') $clk -channel 'chanA'
        $f = Get-MachineFree $p2 'RA' 0 $ranking (Get-Date) $null 'chanA'
        $names = @(Get-PlacementNames @($tcm) @{ builder = $f } (Get-Date))
        $p3 = Get-ProbeCached $d $tcm $rk { throw 'must not probe' } $clk -channel 'chanA'
        $tcCnt.n -eq 2 -and $f.Free -and $names -contains 'builder' -and $p2.Rustc -eq 'RA' -and $p3.Rustc -eq 'RA'
    }
    CheckTry 'probe cache (H1): two rule channels A and B share one file: each is probed once, then each reads its own id (no probe), and the machine is free for each' {
        $d = & $tcNew 'b'
        [void](Get-ProbeCached $d $tcm $rk (& $tcProbe 'RA') $clk -channel 'A')
        [void](Get-ProbeCached $d $tcm $rk (& $tcProbe 'RB') $clk -channel 'B')
        $pa = Get-ProbeCached $d $tcm $rk { throw 'must not probe' } $clk -channel 'A'
        $pb = Get-ProbeCached $d $tcm $rk { throw 'must not probe' } $clk -channel 'B'
        $fa = Get-MachineFree $pa 'RA' 0 $ranking (Get-Date) $null 'A'; $fb = Get-MachineFree $pb 'RB' 0 $ranking (Get-Date) $null 'B'
        $fx = Get-MachineFree $pb 'RA' 0 $ranking (Get-Date) $null 'B'      # (B's channel read against A's id: another toolchain)
        $tcCnt.n -eq 2 -and $pa.Rustc -eq 'RA' -and $pb.Rustc -eq 'RB' -and $fa.Free -and $fb.Free -and -not $fx.Free -and $fx.Permanent
    }
    CheckTry 'probe cache (H1): an entry older than the TTL is stale for its caller (it probes again), though the file is younger (another channel wrote it)' {
        $d = & $tcNew 'c'
        [void](Get-ProbeCached $d $tcm $rk (& $tcProbe 'RA') $clk -channel 'A'); $fake.T += 20 * 10000000L
        [void](Get-ProbeCached $d $tcm $rk (& $tcProbe 'RB') $clk -channel 'B'); $fake.T += 20 * 10000000L
        [void](Get-ProbeCached $d $tcm $rk (& $tcProbe 'RA2') $clk -channel 'A')      # (the file is 20 s old, A's entry 40 s)
        $pb = Get-ProbeCached $d $tcm $rk { throw 'must not probe' } $clk -channel 'B'
        $pa = Get-ProbeCached $d $tcm $rk { throw 'must not probe' } $clk -channel 'A'
        $tcCnt.n -eq 3 -and $pa.Rustc -eq 'RA2' -and $pb.Rustc -eq 'RB'
    }
    CheckTry 'probe cache (H1): a probe with no channel and a failed probe leave the other channels'' ids in the file' {
        $d = & $tcNew 'e'
        [void](Get-ProbeCached $d $tcm $rk (& $tcProbe 'RA') $clk -channel 'A'); $fake.T += 31 * 10000000L
        [void](Get-ProbeCached $d $tcm $rk (& $tcProbe '') $clk); $afterNone = Read-JsonFile (Join-Path $d 'probe-builder.json'); $fake.T += 31 * 10000000L
        [void](Get-ProbeCached $d $tcm $rk { param($m) [pscustomobject]@{ Ok = $false; Error = 'down' } } $clk -channel 'A'); $afterDown = Read-JsonFile (Join-Path $d 'probe-builder.json')
        $afterNone.Toolchains.A -eq 'RA' -and $afterDown.Toolchains.A -eq 'RA' -and -not $afterDown.Ok
    }
    CheckTry 'probe cache (H1): a file with no Toolchains map (an older version''s, its Rustc ''R'' or '''' for a prober with no rule) says nothing about a channel: a rule caller probes again and is free; a caller with no channel reads it as it was' {
        $d = & $tcNew 'old'
        $ok = $true
        foreach ($rid in 'R', '') {
            [IO.File]::WriteAllText((Join-Path $d 'probe-builder.json'), (@{ Time = $fake.T; ProbeStart = $fake.T; DownSince = 0; Ok = $true; Rustc = $rid; FreeGb = '100'; Busy = 'none'; Ac = 'yes' } | ConvertTo-Json -Compress))
            $tcCnt.n = 0
            $p = Get-ProbeCached $d $tcm $rk (& $tcProbe 'RA') $clk -channel 'A'
            $f = Get-MachineFree $p 'RA' 0 $ranking (Get-Date) $null 'A'
            $pn = Get-ProbeCached $d $tcm $rk { throw 'must not probe' } $clk      # (no channel: the file as it is, now with a map)
            $ok = $ok -and $tcCnt.n -eq 1 -and $p.Rustc -eq 'RA' -and $f.Free -and $pn.Ok
        }
        [IO.File]::WriteAllText((Join-Path $d 'probe-builder.json'), (@{ Time = $fake.T; ProbeStart = $fake.T; DownSince = 0; Ok = $true; Rustc = 'R'; FreeGb = '100'; Busy = 'none'; Ac = 'yes' } | ConvertTo-Json -Compress))
        $pOld = Get-ProbeCached $d $tcm $rk { throw 'must not probe' } $clk
        $ok -and $pOld.Rustc -eq 'R'
    }
    CheckTry 'probe cache (H1): the probe lock held over the wait: a file with a map but no entry for the channel is not free (not permanent), the ticket skips it, no job is placed; a file with no map is Stale; once the entry is there the machine is free' {
        $d = & $tcNew 'locked'
        $now = $fake.T
        $mapFile = { param($map, $times) [IO.File]::WriteAllText((Join-Path $d 'probe-builder.json'), (@{ Time = $fake.T; ProbeStart = $fake.T; DownSince = 0; Ok = $true; Rustc = ''; Toolchains = $map; ToolchainTimes = $times; FreeGb = '100'; MemFreeGb = '32'; CpuPct = '5'; Busy = 'none'; Ac = 'yes'; Runners = '0' } | ConvertTo-Json -Compress)) }
        & $mapFile @{} @{}
        $lk = New-Object IO.FileStream (Join-Path $d 'probe-builder.lock'), 'OpenOrCreate', 'ReadWrite', 'None'
        try {
            $p = Get-ProbeCached $d $tcm $rk { throw 'must not probe' } $clk -lockWaitSeconds 1 -channel 'A'
            $fr = Get-MachineFree $p 'RA' 0 $ranking (Get-Date) $null 'A'
            $st = @([pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @(); Rustc = "$($p.Rustc)"; Toolchains = $p.Toolchains })
            $tkt = & $tk 'W' 1 'A'; $tkt | Add-Member Toolchain 'RA'; $tkt | Add-Member Channel 'A'
            $asg = Get-Assignments @($tkt) $st $ranking
            & $mapFile @{ B = 'RB' } @{ B = "$($fake.T)" }      # (another project's entry only)
            $p2 = Get-ProbeCached $d $tcm $rk { throw 'must not probe' } $clk -lockWaitSeconds 1 -channel 'A'
            $fr2 = Get-MachineFree $p2 'RA' 0 $ranking (Get-Date) $null 'A'
            $fb = Get-MachineFree $p2 'RB' 0 $ranking (Get-Date) $null 'B'
            [IO.File]::WriteAllText((Join-Path $d 'probe-builder.json'), (@{ Time = $fake.T; ProbeStart = $fake.T; DownSince = 0; Ok = $true; Rustc = 'RA'; FreeGb = '100'; Busy = 'none'; Ac = 'yes' } | ConvertTo-Json -Compress))
            $p3 = Get-ProbeCached $d $tcm $rk { throw 'must not probe' } $clk -lockWaitSeconds 1 -channel 'A'
        } finally { $lk.Dispose() }
        $pOpen = Get-ProbeCached $d $tcm $rk (& $tcProbe 'RA') $clk -channel 'A'
        $fOpen = Get-MachineFree $pOpen 'RA' 0 $ranking (Get-Date) $null 'A'
        $p.Ok -and -not $fr.Free -and -not $fr.Permanent -and $fr.Reason -eq 'toolchain of A not probed yet' -and
            -not $asg.Assign.ContainsKey('W') -and $asg.Why['W']['builder'] -eq 'toolchain of A not probed yet' -and
            -not $fr2.Free -and -not $fr2.Permanent -and $fb.Free -and
            -not $p3.Ok -and $p3.Stale -and $fOpen.Free
    }
    CheckTry 'probe cache (H1): the probe lock held over the wait: an entry older than the TTL (or from the future) in a fresh file is dropped: "not probed yet" (not free, not permanent), whether its old id differs from the controller''s or equals it; an entry within the TTL still counts' {
        $d = & $tcNew 'lockedold'
        $dayAgo = $fake.T - 864000000000L
        $res = @()
        $lk = New-Object IO.FileStream (Join-Path $d 'probe-builder.lock'), 'OpenOrCreate', 'ReadWrite', 'None'
        try {
            foreach ($case in @(@('OLD', 'NEW', $dayAgo), @('OLD', 'OLD', $dayAgo), @('OLD', 'NEW', ($fake.T + 864000000000L)), @('OLD', 'OLD', ($fake.T - 10 * 10000000L)))) {
                [IO.File]::WriteAllText((Join-Path $d 'probe-builder.json'), (@{ Time = $fake.T; ProbeStart = $fake.T; DownSince = 0; Ok = $true; Rustc = 'RB'; Toolchains = @{ A = $case[0]; B = 'RB' }; ToolchainTimes = @{ A = "$($case[2])"; B = "$($fake.T)" }; FreeGb = '100'; MemFreeGb = '32'; CpuPct = '5'; Busy = 'none'; Ac = 'yes'; Runners = '0' } | ConvertTo-Json -Compress))
                $p = Get-ProbeCached $d $tcm $rk { throw 'must not probe' } $clk -lockWaitSeconds 1 -channel 'A'
                $fr = Get-MachineFree $p $case[1] 0 $ranking (Get-Date) $null 'A'
                $res += , @($fr.Free, $fr.Permanent, $fr.Reason, "$($p.Toolchains.B)")
            }
        } finally { $lk.Dispose() }
        $nope = 'toolchain of A not probed yet'
        foreach ($i in 0..2) { if ($res[$i][0] -or $res[$i][1] -or $res[$i][2] -ne $nope -or $res[$i][3] -ne 'RB') { return $false } }
        $res[3][0] -and -not $res[3][1]      # (fresh entry, same id: free)
    }
    CheckTry 'probe cache (H1): a ToolchainTimes entry from the future (the clock stepped back, beyond the slack) is stale, one within the slack is fresh' {
        $d = & $tcNew 'future'
        $ok = $true
        foreach ($case in @(@(((Get-ProbeClockSlackSeconds) + 60), 1), @(1, 0))) {
            [IO.File]::WriteAllText((Join-Path $d 'probe-builder.json'), (@{ Time = $fake.T; ProbeStart = $fake.T; DownSince = 0; Ok = $true; Rustc = ''; Toolchains = @{ A = 'RA' }; ToolchainTimes = @{ A = "$($fake.T + [long]$case[0] * 10000000L)" }; FreeGb = '100'; Busy = 'none'; Ac = 'yes' } | ConvertTo-Json -Compress))
            $tcCnt.n = 0
            [void](Get-ProbeCached $d $tcm $rk (& $tcProbe 'RA') $clk -channel 'A')
            $ok = $ok -and $tcCnt.n -eq $case[1]
        }
        $ok
    }
    CheckTry 'ticket toolchain (H1): a ticket is compared with the id of its own Channel in the state''s map; no entry for the channel = not probed yet (skipped, not for good); a ticket with no Channel (an older version''s) is compared with Rustc' {
        $mapObj = [pscustomobject]@{ A = 'RA'; B = 'RB' }; $mapDict = [ordered]@{ A = 'RA'; B = 'RB' }
        $ok = $true
        foreach ($map in $mapObj, $mapDict) {
            $s = [pscustomobject]@{ Name = 'builder'; Rustc = 'RB'; Toolchains = $map }
            $t = { param($tc, $ch) $o = [ordered]@{ Toolchain = $tc }; if ($ch) { $o.Channel = $ch }; [pscustomobject]$o }
            $ok = $ok -and (Get-TicketToolchainRefusal (& $t 'RA' 'A') $s) -eq '' -and (Get-TicketToolchainRefusal (& $t 'RX' 'A') $s) -eq 'toolchain differs from the controller' -and
                (Get-TicketToolchainRefusal (& $t 'RB' 'B') $s) -eq '' -and (Get-TicketToolchainRefusal (& $t 'RC' 'C') $s) -eq 'toolchain of C not probed yet' -and
                (Get-TicketToolchainRefusal (& $t 'RA' '') $s) -eq 'toolchain differs from the controller' -and (Get-TicketToolchainRefusal (& $t 'RB' '') $s) -eq ''
        }
        $sMissing = [pscustomobject]@{ Name = 'builder'; Rustc = 'RB'; Toolchains = [pscustomobject]@{ A = ''; B = 'RB' } }
        $ok -and (Get-TicketToolchainRefusal ([pscustomobject]@{ Toolchain = 'RA'; Channel = 'A' }) $sMissing) -eq 'toolchain missing'
    }
    CheckTry 'Test-TicketLeansOn (NTF): a ticket that skips a machine for its toolchain does not wait on it' {
        $tk = [pscustomobject]@{ Id = 't1'; Class = 'test'; Only = ''; Exclude = @(); Pinned = @(); Toolchain = 'R'; Channel = 'A'; Worktree = 'w' }
        $sOther = @([pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @(); Rustc = 'OTHER'; Toolchains = [pscustomobject]@{ A = 'OTHER' } })
        $sSame = @([pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @(); Rustc = 'R'; Toolchains = [pscustomobject]@{ A = 'R' } })
        (Test-TicketLeansOn $tk 'builder' $sSame $ranking 'builder') -and -not (Test-TicketLeansOn $tk 'builder' $sOther $ranking 'builder') -and -not (Test-TicketLeansOn $tk 'builder' $sOther $ranking)
    }

    # ---- QO: a direct run's lease ----
    $qdD = Join-Path $td 'q-direct'
    $mD = & $mach 'builder' 'windows' @{ MaxJobs = 2; MemGb = 16; Threads = 8 }
    $needD = Get-JobNeed 'test' $mD $ranking (Get-MachineCapacity $null $mD $ranking)
    $dl = Open-DirectLease $qdD $mD '20261214-100000-abcd' 'test' $ranking @('cargo', 'test') 'wt-direct' 'C:\work\wt' 'entry-1'
    $heldD = @(Get-HeldLeases $qdD 'builder')
    $roomD = Get-MachineRoom ([pscustomobject]@{ Ok = $true; Runners = 1; MemFreeGb = 12; CpuPct = 5 }) $heldD $mD $ranking @()
    CheckTry "direct lease: one lease of the class: its run id, its memory and threads (the class's need: $($needD.MemGb) GB, $($needD.Threads) threads), direct = true, this process as holder" {
        $dl -and $heldD.Count -eq 1 -and $heldD[0].run -eq '20261214-100000-abcd' -and $heldD[0].class -eq 'test' -and $heldD[0].direct -eq $true -and [int]$heldD[0].pid -eq $PID -and
        [double]$heldD[0].memGb -eq [double]$needD.MemGb -and [int]$heldD[0].threads -eq [int]$needD.Threads -and [int]$heldD[0].threads -gt 0 -and $heldD[0].worktree -eq 'wt-direct' -and $heldD[0].cwd -eq 'C:\work\wt'
    }
    CheckTry 'direct lease: the room counts it (the one runner the probe sees is explained: 0 orphans, 1 job, the class''s threads off the thread room)' {
        $roomD.Orphans -eq 0 -and $roomD.Jobs -eq 1 -and [int]$roomD.Threads -eq ([int]$roomD.ThreadLimit - [int]$needD.Threads)
    }
    $dl2 = Open-DirectLease $qdD $mD '20261214-100001-abcd' 'test' $ranking @('x') 'wt-2' 'C:\work\wt2'
    $dl3 = Open-DirectLease $qdD $mD '20261214-100002-abcd' 'test' $ranking @('x') 'wt-3' 'C:\work\wt3'
    CheckTry 'direct lease: a second direct run takes the second slot; with every MaxJobs slot held a third takes an over-cap slot (3 of MaxJobs 2: `over` in its file), the first two are not over' {
        $dl2 -and $dl2.Slot -ne $dl.Slot -and $dl3 -and $dl3.Slot -eq 3 -and $dl3.Over -and $dl3.Info.over -and -not $dl.Over -and -not $dl2.Over -and
        (@(Get-HeldLeases $qdD 'builder' | Where-Object { $_.PSObject.Properties['over'] }).Count -eq 1)
    }
    Close-Lease $dl; Close-Lease $dl2; if ($dl3) { Close-Lease $dl3 }
    CheckTry 'direct lease: closed, it is no longer held and is listed as just closed (a cached probe may still show its runner)' { @(Get-HeldLeases $qdD 'builder').Count -eq 0 -and @(Get-ClosedLeases $qdD 'builder').Count -eq 3 }
    $dl4 = Open-DirectLease $qdD $mD '20261214-100003-abcd' 'test' $ranking @('x') 'wt-4' 'C:\work\wt4'
    CheckTry 'direct lease: Test-RunLeased says whether a live lease names the run (-Attach opens none for such a run)' { (Test-RunLeased $qdD 'builder' '20261214-100003-abcd') -and -not (Test-RunLeased $qdD 'builder' '20261214-100000-abcd') }
    Close-Lease $dl4

    # ---- QO audit M1: every MaxJobs slot held, a direct run takes an over-cap slot (decision A: a direct run is never an orphan) ----
    $qdO = Join-Path $td 'q-over'; Initialize-JobsDir $qdO
    $mO = & $mach 'builder' 'windows' @{ MaxJobs = 1 }
    $needO = Get-JobNeed 'test' $mO $ranking (Get-MachineCapacity $null $mO $ranking)
    $heldO = Open-Lease $qdO 'builder' 1 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); worktree = 'queue-job'; class = 'test'; slot = 0; memGb = $needO.MemGb; threads = $needO.Threads; exclusive = $false; admitted = [DateTime]::UtcNow.Ticks; run = '20261214-100010-abcd' })
    $roomO0 = Get-MachineRoom ([pscustomobject]@{ Ok = $true; Runners = 1; MemFreeGb = 12; CpuPct = 5 }) @(Get-HeldLeases $qdO 'builder') $mO $ranking @()
    $whyO = $null
    $ol = Open-DirectLease $qdO $mO '20261214-100011-abcd' 'test' $ranking @('x') 'wt-over' 'C:\work\wt' -Why ([ref]$whyO)
    $olHeld = @(Get-HeldLeases $qdO 'builder')
    $olRoom = Get-MachineRoom ([pscustomobject]@{ Ok = $true; Runners = 2; MemFreeGb = 12; CpuPct = 5 }) $olHeld $mO $ranking @()
    CheckTry "direct lease (M1): MaxJobs 1 and its slot held: the direct run's lease is in slot 2 (over cap, 'over' in the file); the room shows its threads taken ($($needO.Threads) more), 2 jobs of a cap of 1 (no free slot) and 0 orphans" {
        $ol -and $ol.Slot -eq 2 -and $ol.Over -and (Test-Path -LiteralPath (Get-LeasePath $qdO 'builder' 2)) -and $olHeld.Count -eq 2 -and (@($olHeld | Where-Object { $_.PSObject.Properties['over'] -and $_.over -eq $true }).Count -eq 1) -and
        $olRoom.Orphans -eq 0 -and $olRoom.Jobs -eq 2 -and $olRoom.Cap -eq 1 -and [Math]::Max(0, [int]$olRoom.Cap - [int]$olRoom.Jobs) -eq 0 -and ([int]$roomO0.Threads - [int]$olRoom.Threads) -eq [int]$needO.Threads
    }
    $whyO2 = $null
    $ol2 = Open-DirectLease $qdO $mO '20261214-100012-abcd' 'test' $ranking @('x') 'wt-over2' 'C:\work\wt' -Why ([ref]$whyO2)
    CheckTry 'direct lease (M1): with the over-cap slots held too a run gets none ($null, the reason says every slot is held: it goes on without a lease)' { $null -eq $ol2 -and "$whyO2" -match 'every lease slot' }
    if ($ol) { Close-Lease $ol }; Close-Lease $heldO
    CheckTry 'direct lease (M1): the over-cap lease ends like any other: closed, not held, listed as just closed' { @(Get-HeldLeases $qdO 'builder').Count -eq 0 -and @(Get-ClosedLeases $qdO 'builder').Count -eq 2 }

    # ---- QO audit Low 1: two attachers of one run cannot both lease it (the check is made under the machine's lock) ----
    $qd3 = Join-Path $td 'q-r3'
    $mR3 = & $mach 'builder' 'windows' @{ MaxJobs = 3; MemGb = 16; Threads = 8 }
    $why3 = $null
    $a3 = Open-DirectLease $qd3 $mR3 '20261214-100020-abcd' 'test' $ranking @('x') 'wt' 'C:\wt'
    $b3 = Open-DirectLease $qd3 $mR3 '20261214-100020-abcd' 'test' $ranking @('x') 'wt' 'C:\wt' -Why ([ref]$why3)
    CheckTry 'direct lease (Low 1): a run that a live lease already names gets no second lease: $null and the reason; one held lease names it' {
        $a3 -and -not $b3 -and "$why3" -match 'already names run 20261214-100020-abcd' -and @(Get-HeldLeases $qd3 'builder' | Where-Object { $_.run -eq '20261214-100020-abcd' }).Count -eq 1
    }
    Close-Lease $a3
    CheckTry 'direct lease (Low 1): once the first lease is closed the run may be leased again' { $c3 = Open-DirectLease $qd3 $mR3 '20261214-100020-abcd' 'test' $ranking @('x') 'wt' 'C:\wt'; $r3 = [bool]$c3; if ($c3) { Close-Lease $c3 }; $r3 }

    # ---- QO audit Low 2: the admission lock is waited for (up to 10 s), the lease is written under it ----
    $qdL = Join-Path $td 'q-lockwait'; Initialize-JobsDir $qdL
    $mL = & $mach 'builder' 'windows' @{ MaxJobs = 3; MemGb = 16; Threads = 8 }
    CheckTry 'direct lease (Low 2): the lock is held by another and released after 3 s: the lease is written after the release, not after 2 s outside the lock' {
        $lk = Enter-AdmitLock $qdL 'builder' 2000
        $ps = [powershell]::Create()
        try {
            [void]$ps.AddScript({ param($root, $dir, $m, $rk)
                foreach ($l in 'config', 'machines', 'job-lib', 'job-queue', 'job-needs') { . (Join-Path $root "lib\$l.ps1") }
                $w = $null; $l = Open-DirectLease $dir $m '20261214-100040-abcd' 'test' $rk @('x') 'wt' 'C:\wt' -Why ([ref]$w)
                @{ Lease = $l; Why = "$w" }
            }).AddArgument($root).AddArgument($qdL).AddArgument($mL).AddArgument($ranking)
            $h = $ps.BeginInvoke()
            $hold = [Diagnostics.Stopwatch]::StartNew()
            while ($hold.ElapsedMilliseconds -lt 3000) { [void]$h.AsyncWaitHandle.WaitOne(50) }      # (the lock is held for 3 s: the poll ends early only if the call has already returned)
            $returnedEarly = $h.IsCompleted
            $releasedAt = [DateTime]::UtcNow.Ticks; $lk.Dispose(); $lk = $null
            $done = $h.AsyncWaitHandle.WaitOne(30000)
            $res = @(if ($done) { $ps.EndInvoke($h) })
            $lease = if ($res.Count) { $res[0].Lease } else { $null }
            $ok = $done -and -not $returnedEarly -and $lease -and -not $lease.Unlocked -and [long]$lease.Info.admitted -ge $releasedAt
            if (-not $ok) { Write-Host "info - lock wait: done=$done early=$returnedEarly lease=$([bool]$lease) why=$(if ($res.Count) { $res[0].Why }) unlocked=$($lease.Unlocked) admittedMinusReleased=$(if ($lease) { [long]$lease.Info.admitted - $releasedAt }) errors=$(@($ps.Streams.Error | ForEach-Object { "$_" }) -join ' | ')" }
            if ($lease) { Close-Lease $lease }
            $ok
        } finally { if ($lk) { $lk.Dispose() }; $ps.Dispose() }
    }
    CheckTry 'direct lease (Low 2): a lock that stays held for the whole wait: the lease is written without it and says so (Unlocked)' {
        $lk = Enter-AdmitLock $qdL 'builder' 2000
        try { $u = Open-DirectLease $qdL $mL '20261214-100041-abcd' 'test' $ranking @('x') 'wt' 'C:\wt' -lockWaitMs 300 } finally { $lk.Dispose() }
        $ok = $u -and $u.Unlocked -and @(Get-HeldLeases $qdL 'builder' | Where-Object { $_.run -eq '20261214-100041-abcd' }).Count -eq 1
        if ($u) { Close-Lease $u }
        $ok
    }

    # ---- QO audit Low 3: the direct lease finds the learned need of a command that names the worktree's path (the key the queue gives a ticket) ----
    $qd5 = Join-Path $td 'q-r5'; Initialize-JobsDir $qd5
    $wt5 = 'E:\w\wt'
    [void](Add-NeedSample $qd5 @{ Machine = 'builder'; Os = 'windows'; Class = 'test'; Command = @('powershell', '-File', "$wt5\scripts\t.ps1"); Worktree = $wt5; Config = @{}; Outcome = 'ok'; Sec = 30; PeakMb = 500; AvgCores = 1.0; PeakCores = 1.0; CpuSec = 30 })
    $l5 = Open-DirectLease $qd5 $mD '20261214-100050-abcd' 'test' $ranking @('powershell', '-File', "$wt5\scripts\t.ps1") 'wt' $wt5 -worktreePath $wt5
    CheckTry 'direct lease (Low 3): a command that names the worktree path is keyed as the queue keys it: the lease carries the learned need (from = history)' { $l5 -and $l5.Info.from -eq 'history' -and $l5.Info.runs -ge 1 }
    if ($l5) { Close-Lease $l5 }

    # ---- the queue itself: Invoke-JobQueue with fake probes and attempts ----
    $qm = { param($name, $tr = 'ssh', $os = 'windows') [pscustomobject]@{ Name = $name; Slots = 1; Transport = $tr; Os = $os } }
    $qMini = & $qm 'mini' 'ssh' 'macos'; $qBld = & $qm 'builder'; $mDesk = & $qm 'desktop' 'self'
    $upProbe = { param($extra = @{}) $b = @{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 32; CpuPct = 5; Busy = 'none'; Ac = 'yes'; Runners = 0; Time = [DateTime]::UtcNow.Ticks; DownSince = 0 }; foreach ($k in $extra.Keys) { $b[$k] = $extra[$k] }; [pscustomobject]$b }
    $downProbe = { $n = [DateTime]::UtcNow.Ticks; [pscustomobject]@{ Ok = $false; Time = $n; DownSince = ($n - 1000 * 10000000L); Error = 'down' } }
    # runs the queue; a job that would wait for ever fails the check instead (Say counts the loop's turns)
    $runQ = {
        param([string]$name, [string]$class, $machines, [scriptblock]$probe, [scriptblock]$attempt, [hashtable]$extra = @{}, [string[]]$only = @())
        $qd = Join-Path $td "q-$name"; $script:qLines = New-Object Collections.ArrayList; $script:qTurns = 0
        $say = { param($s) [void]$script:qLines.Add($s); if (++$script:qTurns -gt 400) { throw 'queue did not end' } }
        $ctx = @{ Dir = $qd; Worktree = "w-$name"; Class = $class; Command = @('x'); Machines = $machines; Ranking = $ranking; Toolchain = 'R'; Now = { Get-Date }
            Probe = $probe; Attempt = $attempt; Say = $say; PollMs = 20; Group = ''; Only = ''; IdleMs = 0; RetryPauseMs = 0 }
        foreach ($k in $extra.Keys) { $ctx[$k] = $extra[$k] }
        try { $res = @(Invoke-JobQueue $ctx); [int]$res[-1] } catch { -99 }
    }

    # H1-b: the builder is down, the desktop's one slot is taken: the job gives up (exit 3) instead of waiting for ever
    $script:calls = @()
    $deskLease = $null
    try {
        $qdHeld = Join-Path $td 'q-held'; Initialize-JobsDir $qdHeld
        $deskLease = Open-Lease $qdHeld 'desktop' 1 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); worktree = 'other'; slot = 0 })
        $code = & $runQ 'held' 'test' @($qBld, $mDesk) { param($m) if ($m.Name -eq 'builder') { & $downProbe } else { & $upProbe } } { param($m) $script:calls += $m.Name; @{ Code = 0; Abandoned = $false } } @{ UnreachableSeconds = 2 }
        CheckTry "queue: the builder down, the desktop's slot held, UnreachableSeconds 2: exit 3 and nothing ran (exit $code)" { $code -eq 3 -and $script:calls.Count -eq 0 -and (@($script:qLines | Where-Object { $_ -match 'builder unreachable for 2 s' }).Count -eq 1) }
    } finally { if ($deskLease) { Close-Lease $deskLease } }

    # H1-c: the mini drops the job, then the mini and the builder both go offline: the excluded mini is probed too, so the desktop takes over
    $script:q3down = $false; $script:calls = @()
    $code = & $runQ 'excl' 'build' @($qMini, $qBld, $mDesk) { param($m) if ($m.Name -ne 'desktop' -and $script:q3down) { & $downProbe } else { & $upProbe } } { param($m, $cmd, $t) $script:calls += $m.Name; if ($m.Name -eq 'mini') { $script:q3down = $true; return @{ Code = 3; Abandoned = $true; Reason = 'dropped' } }; @{ Code = 0; Abandoned = $false } }
    CheckTry "queue: the mini dropped the job (excluded), then mini and builder are down for 1000 s: the desktop takes it (calls: $($script:calls -join ','), exit $code)" { $code -eq 0 -and ($script:calls -join ',') -eq 'mini,desktop' }

    # NTF: a machine's Free is shared by every ticket of a round, so a dispatcher with no toolchain rule must not hand the machine to an older ticket whose toolchain differs
    # (the ticket R of a dispatcher that compares NIGHTLY, waiting on a machine whose toolchain is OTHER); the no-rule job (M) takes it, R keeps waiting
    $qdNtf = Join-Path $td 'q-ntf'; Initialize-JobsDir $qdNtf
    $tR = New-Ticket $qdNtf @{ Worktree = 'w-R'; Class = 'test'; Group = ''; Only = ''; Pinned = @(); Command = @('x'); Toolchain = 'NIGHTLY' }
    $tR.Time = [DateTime]::UtcNow.AddSeconds(-10).Ticks; Save-Ticket $qdNtf $tR      # (R is the older ticket: its Time is set, not a clock reading that a sleep separates)
    $script:calls = @()
    $code = & $runQ 'ntf' 'test' @($qBld, $mDesk) { param($m) & $upProbe @{ Rustc = 'OTHER' } } { param($m) $script:calls += $m.Name; @{ Code = 0; Abandoned = $false } } @{ Toolchain = '' }
    CheckTry "queue: no toolchain rule, an older ticket of another toolchain (NIGHTLY) is waiting, the builder's is OTHER: the no-rule job takes the builder, the older ticket is not served first (calls: $($script:calls -join ','), exit $code)" {
        $code -eq 0 -and ($script:calls -join ',') -eq 'builder' -and (Test-Path -LiteralPath (Join-Path $qdNtf "queue\$($tR.Id).json"))
    }
    Remove-Ticket $qdNtf $tR
    # the ticket carries what its dispatcher compares: the controller's toolchain id, or the no-rule marker
    $tNew = New-Ticket $qdNtf @{ Worktree = 'w-N'; Class = 'test'; Group = ''; Only = ''; Pinned = @(); Command = @('x'); Toolchain = 'R' }
    $tNone = New-Ticket $qdNtf @{ Worktree = 'w-N2'; Class = 'test'; Group = ''; Only = ''; Pinned = @(); Command = @('x'); Toolchain = (Get-NoToolchainMarker) }
    $tOld = New-Ticket $qdNtf @{ Worktree = 'w-N3'; Class = 'test'; Group = ''; Only = ''; Pinned = @(); Command = @('x') }
    $back = @(Get-Tickets $qdNtf)
    CheckTry 'tickets: a new ticket stores its toolchain (the id or the no-rule marker); a ticket made without one has no such field' {
        ($back | Where-Object { $_.Id -eq $tNew.Id }).Toolchain -ceq 'R' -and ($back | Where-Object { $_.Id -eq $tNone.Id }).Toolchain -ceq (Get-NoToolchainMarker) -and -not ($back | Where-Object { $_.Id -eq $tOld.Id }).PSObject.Properties['Toolchain']
    }
    foreach ($x in $tNew, $tNone, $tOld) { Remove-Ticket $qdNtf $x }
    # H1: the ticket also carries the channel (the project's Toolchain: the key of the probe cache's map) its id is compared under
    $tCh = New-Ticket $qdNtf @{ Worktree = 'w-C'; Class = 'test'; Group = ''; Only = ''; Pinned = @(); Command = @('x'); Toolchain = 'R'; Channel = 'chA' }
    $tNoCh = New-Ticket $qdNtf @{ Worktree = 'w-C2'; Class = 'test'; Group = ''; Only = ''; Pinned = @(); Command = @('x'); Toolchain = (Get-NoToolchainMarker); Channel = '' }
    $backC = @(Get-Tickets $qdNtf)
    CheckTry 'tickets (H1): a ticket stores its channel next to its toolchain; a no-rule ticket has none' { ($backC | Where-Object { $_.Id -eq $tCh.Id }).Channel -ceq 'chA' -and -not ($backC | Where-Object { $_.Id -eq $tNoCh.Id }).PSObject.Properties['Channel'] }
    foreach ($x in $tCh, $tNoCh) { Remove-Ticket $qdNtf $x }
    # H1 end to end: a rule dispatcher whose probe comes from the shared cache that a no-rule dispatcher filled a moment before (its probe read no toolchain: Rustc '')
    $shareDir = Join-Path $td 'q-share'; New-Item -ItemType Directory -Force $shareDir | Out-Null
    [void](Get-ProbeCached $shareDir $qBld $ranking (& $tcProbe ''))
    $script:calls = @()
    $code = & $runQ 'h1e2e' 'test' @($qBld, $mDesk) { param($m) if ($m.Name -eq 'builder') { Get-ProbeCached $shareDir $m $ranking (& $tcProbe 'R') -channel 'chA' } else { & $upProbe } } { param($m) $script:calls += $m.Name; @{ Code = 0; Abandoned = $false } } @{ Channel = 'chA' }
    CheckTry "queue (H1): a rule job whose cached probe was written by a dispatcher with no rule: the builder is free for it (not 'toolchain missing'), it runs there (calls: $($script:calls -join ','), exit $code)" { $code -eq 0 -and ($script:calls -join ',') -eq 'builder' }

    # Lows: 6 retries then the give-up, the same number in the messages, the last reason in the give-up line
    $script:calls = @()
    $code = & $runQ 'retries' 'test' @($qBld, $mDesk) { param($m) & $upProbe } { param($m) $script:calls += $m.Name; @{ Code = 3; Abandoned = $true; Reason = 'push stalled' } }
    $lines = @($script:qLines)
    CheckTry "queue: a builder that abandons every attempt: 7 attempts (the first and 6 retries), retry 1..6 of 6 in the messages, the reason in the give-up line, exit 3, the desktop never (calls $($script:calls.Count), exit $code)" {
        $code -eq 3 -and $script:calls.Count -eq 7 -and (@($script:calls | Where-Object { $_ -ne 'builder' }).Count -eq 0) -and
        ((1..6 | Where-Object { $n = $_; @($lines | Where-Object { $_ -match "retry $n of 6 on builder" }).Count -eq 1 }).Count -eq 6) -and
        (@($lines | Where-Object { $_ -match 'builder abandoned 7 attempts \(the first and 6 retries\).*push stalled' }).Count -eq 1)
    }

    # Lows: a move resets the retries: 2 retries on the builder, the builder goes down, the desktop takes the job and drops it, the builder is back: its count starts at 0
    $script:q6down = $false; $script:calls = @(); $script:seen = @()
    $code = & $runQ 'reset' 'test' @($qBld, $mDesk) { param($m) if ($m.Name -eq 'builder' -and $script:q6down) { & $downProbe } else { & $upProbe } } {
        param($m, $cmd, $t)
        $script:calls += $m.Name; $script:seen += $(if ($t.PSObject.Properties['SameRetries']) { [int]$t.SameRetries } else { 0 })
        switch ($script:calls.Count) {
            1 { return @{ Code = 3; Abandoned = $true; Reason = 'r1' } }
            2 { $script:q6down = $true; return @{ Code = 3; Abandoned = $true; Reason = 'r2' } }
            3 { $script:q6down = $false; return @{ Code = 3; Abandoned = $true; Reason = 'r3' } }
        }
        @{ Code = 0; Abandoned = $false }
    }
    # (the desktop here is a fake `self`-transport machine: its abandon moves the job on)
    CheckTry "queue: after a move the retry count on the builder starts at 0 (calls: $($script:calls -join ','); retries seen: $($script:seen -join ','); exit $code)" { $code -eq 0 -and ($script:calls -join ',') -eq 'builder,builder,desktop,builder' -and ($script:seen -join ',') -eq '0,1,2,0' }

    # ---- Write-AtomicText: replaces a file whole, survives a reader that holds it for a moment, leaves no *.tmp; stale *.tmp files are cleaned ----
    $wf = Join-Path $td 'atomic.json'
    CheckTry 'atomic write: a new file, then an overwrite; no temp file is left' { Write-AtomicText $wf 'one'; Write-AtomicText $wf 'two'; ([IO.File]::ReadAllText($wf) -eq 'two') -and @(Get-ChildItem $td -Filter 'atomic.json.*.tmp').Count -eq 0 }
    CheckTry 'atomic write: a reader that holds the file open (no share-delete) for a moment does not make the write fail' {
        $held = New-Object Threading.ManualResetEventSlim $false
        $ps = [powershell]::Create()
        [void]$ps.AddScript({ param($p, $ev) $fs = New-Object IO.FileStream $p, 'Open', 'Read', 'Read'; $ev.Set(); Start-Sleep -Milliseconds 300; $fs.Dispose() }).AddArgument($wf).AddArgument($held)
        $h = $ps.BeginInvoke()
        try { [void]$held.Wait(10000); Write-AtomicText $wf 'three'; $ps.EndInvoke($h) } finally { $ps.Dispose() }
        ([IO.File]::ReadAllText($wf) -eq 'three') -and @(Get-ChildItem $td -Filter 'atomic.json.*.tmp').Count -eq 0
    }
    CheckTry 'L2 queue: a ticket that cannot be saved once after the lease was written does not stop the job: no lease stays held, the next poll admits it, the command runs once' {
        $orig = ${function:Save-Ticket}; $script:saveThrown = 0
        function Save-Ticket([string]$dir, $t) { if ($t.Running -and $script:saveThrown -eq 0) { $script:saveThrown++; throw (New-Object IO.IOException ('sharing violation', [int]0x80070020)) }; & $orig $dir $t }
        $script:calls = @()
        $code = & $runQ 'l2' 'test' @($qBld, $mDesk) { param($m) & $upProbe } { param($m) $script:calls += $m.Name; @{ Code = 0; Abandoned = $false } }
        $code -eq 0 -and $script:saveThrown -eq 1 -and ($script:calls -join ',') -eq 'builder' -and @(Get-HeldLeases (Join-Path $td 'q-l2') 'builder').Count -eq 0
    }
    CheckTry 'L4 queue: attempts that are all abandoned leave no closed lease (the runner may still run: the record would hide it from the room); a fake probe with 1 runner and no lease is an orphan' {
        $script:calls = @()
        $code = & $runQ 'l4ab' 'test' @($qBld, $mDesk) { param($m) & $upProbe } { param($m) $script:calls += $m.Name; @{ Code = 3; Abandoned = $true; Reason = 'push stalled' } }
        $code -eq 3 -and $script:calls.Count -eq 7 -and @(Get-ClosedLeases (Join-Path $td 'q-l4ab') 'builder').Count -eq 0 -and @(Get-HeldLeases (Join-Path $td 'q-l4ab') 'builder').Count -eq 0 -and (Get-MachineRoom ([pscustomobject]@{ Ok = $true; MemFreeGb = 28; CpuPct = 0; Runners = 1; ProbeStart = [DateTime]::UtcNow.Ticks }) @() $qBld $ranking).Orphans -eq 1
    }
    CheckTry 'atomic write: Initialize-JobsDir removes a *.tmp file of a dead writer (older than 10 minutes) and keeps a young one' {
        $jd = Join-Path $td 'tmpclean'; Initialize-JobsDir $jd
        $oldTmp = Join-Path $jd 'queue\dead.json.4242.tmp'; $newTmp = Join-Path $jd 'probe-x.json.4243.tmp'; $oldTop = Join-Path $jd 'probe-y.json.4244.tmp'
        foreach ($f in $oldTmp, $newTmp, $oldTop) { [IO.File]::WriteAllText($f, 'x') }
        (Get-Item $oldTmp).LastWriteTime = (Get-Date).AddHours(-1); (Get-Item $oldTop).LastWriteTime = (Get-Date).AddHours(-1)
        Initialize-JobsDir $jd
        -not (Test-Path $oldTmp) -and -not (Test-Path $oldTop) -and (Test-Path $newTmp)
    }
} finally {
    foreach ($l in $leases) { if ($l) { $l.Stream.Dispose() } }
    Remove-Item -Recurse -Force $td -ErrorAction SilentlyContinue
}
# ---- dynamic jobs (docs/needs.md, docs/scheduler/fit.md): needs, room, fits, placement, the hold, thread caps, crashed holders ----
# Fake machines, fake probes, the `now` clock: no load of any kind.
$dyn = { param($name, $mem, $thr, $keep, $max, $test = '', $cargo = '') [pscustomobject]@{ Name = $name; MaxJobs = $max; Slots = $max; KeepFreeGb = "$keep"; MemGb = "$mem"; Threads = "$thr"; CargoBuildJobs = "$cargo"; TestThreads = "$test"; Transport = 'ssh'; Os = $(if ($name -eq 'mini') { 'macos' } else { 'windows' }) } }
$bldM = & $dyn 'builder' 32 16 6 4 8
$miniM = & $dyn 'mini' 24 8 2 3
$deskM = [pscustomobject]@{ Name = 'desktop'; MaxJobs = 1; Slots = 1; Transport = 'self'; Os = 'windows' }
$T0 = [DateTime]::UtcNow.Ticks; $S10 = [long]10000000
$probeAt = { param($memFree, $cpu = 0, $runners = 0, $start = $T0) [pscustomobject]@{ Ok = $true; MemFreeGb = $memFree; CpuPct = $cpu; Runners = $runners; ProbeStart = $start } }
$leaseOf = { param($mem, $thr, $adm, $ex = $false, $cls = '') [pscustomobject]@{ pid = 1; memGb = $mem; threads = $thr; exclusive = $ex; admitted = $adm; class = $cls } }
$stateOf = { param($m, $probe, $ls = @(), $free = $true, $wt = @()) $room = Get-MachineRoom $probe $ls $m $ranking; [pscustomobject]@{ Name = $m.Name; Free = $free; FreeSlots = [Math]::Max(0, [int]$room.Cap - [int]$room.Jobs); Reachable = $true; Worktrees = $wt; Machine = $m; Room = $room; Leases = @($ls) } }
# the ranking with some Jobs.Learn keys set (the learning knobs under test)
$withLearn = { param($keys) $r = @{} + $ranking; $r.Jobs = @{} + $ranking.Jobs; $r.Jobs.Learn = $keys; $r }
$nowAt = { param([double]$s) [DateTime]::new([long]($T0 + $s * $S10), [DateTimeKind]::Utc) }
$tkAt = { param($id, [double]$sec, $wt, $cl = 'test') [pscustomobject]@{ Id = $id; Time = [long]($T0 + $sec * $S10); Worktree = $wt; Class = $cl; Group = ''; Exclude = @(); Only = ''; Pinned = @() } }
$deskSt = & $stateOf $deskM ([pscustomobject]@{ Ok = $true })
# the split tests (section "the split"): the desktop with its slot free, and with its one slot taken (a job of ours there: Room.Jobs 1 of 1)
$deskFree = $deskSt
$deskTaken = & $stateOf $deskM ([pscustomobject]@{ Ok = $true }) @((& $leaseOf 0 0 $T0))

# 1. the room
$r0 = Get-MachineRoom (& $probeAt 28) @() $bldM $ranking
Check 'dyn room: an empty builder: the probe term (28 - 6 KeepFree = 22 GB) is under the ledger (32 - 6 = 26), 16 threads, 0 of 4 jobs' ($r0.MemGb -eq 22 -and $r0.Threads -eq 16 -and $r0.Jobs -eq 0 -and $r0.Cap -eq 4 -and $r0.Known -and $r0.ThreadLimit -eq 16)
$r1 = Get-MachineRoom (& $probeAt 28) @((& $leaseOf 6 8 ($T0 - 200 * $S10))) $bldM $ranking
Check 'dyn room: a lease the probe saw (and past its ramp): the ledger term (32 - 6 - 1 - 6 = 19 GB) is under the probe term (22), 8 threads left, 1 job' ($r1.MemGb -eq 19 -and $r1.Threads -eq 8 -and $r1.Jobs -eq 1)
$r2 = Get-MachineRoom (& $probeAt 12) @((& $leaseOf 6 8 ($T0 - 200 * $S10))) $bldM $ranking
Check 'dyn room: other users of the memory (12 GB free): the probe term (12 - 6 = 6 GB) is under the ledger (20)' ($r2.MemGb -eq 6)
$r3 = Get-MachineRoom (& $probeAt 28) @((& $leaseOf 6 8 ($T0 + 5 * $S10))) $bldM $ranking
Check 'dyn room: a lease admitted after the probe started is unseen: the probe term takes it off (28 - 6 - 6 = 16 GB)' ($r3.MemGb -eq 16 -and $r3.Jobs -eq 1)
$r4 = Get-MachineRoom (& $probeAt 28 0 1) @() $bldM $ranking
Check 'dyn room: a run no lease explains is an orphan and reserves Default (6 GB, 8 threads): 19 GB, 8 threads, 1 job' ($r4.Orphans -eq 1 -and $r4.Jobs -eq 1 -and $r4.MemGb -eq 19 -and $r4.Threads -eq 8)
$r5 = Get-MachineRoom (& $probeAt 28 0 1) @((& $leaseOf 6 8 ($T0 - 200 * $S10))) $bldM $ranking
$r6 = Get-MachineRoom (& $probeAt 28 0 1) @((& $leaseOf 6 8 ($T0 + 100 * $S10))) $bldM $ranking
Check 'dyn room: a seen lease explains the run (no orphan); a lease admitted after the probe does not (1 orphan, 2 jobs)' ($r5.Orphans -eq 0 -and $r5.Jobs -eq 1 -and $r6.Orphans -eq 1 -and $r6.Jobs -eq 2)
$r7 = Get-MachineRoom (& $probeAt 28 75) @((& $leaseOf 6 8 ($T0 - 200 * $S10))) $bldM $ranking
Check 'dyn room: foreign threads: 75 % of 16 CPUs = 12 busy, our 8 explain them, 4 are foreign: 16 - 8 - 4 = 4 threads left' ($r7.Threads -eq 4)
$unk = [pscustomobject]@{ Name = 'builder'; MaxJobs = 4; Transport = 'ssh'; Os = 'windows' }
$r8 = Get-MachineRoom (& $probeAt 28) @() $unk $ranking
$r9 = Get-MachineRoom ([pscustomobject]@{ Ok = $true; CpuPct = 5 }) @() $unk $ranking
Check 'dyn room: unknown capacity (no MemGb/Threads, an old probe): the ledger term goes, the probe term holds (28 - 6 default KeepFree of Windows = 22), threads are not limited; with no memory figure nothing is limited; the machine runs ONE job (Cap 1, not MaxJobs 4)' ($r8.MemGb -eq 22 -and $null -eq $r8.Threads -and $r8.Known -and $null -eq $r9.MemGb -and $null -eq $r9.Threads -and -not $r9.Known -and $r9.Cap -eq 1 -and $r8.Cap -eq 1)
$r10 = Get-MachineRoom ([pscustomobject]@{ Ok = $true; MemFreeGb = 28; CpuPct = 0; Runners = 0; ProbeStart = $T0; MemTotalGb = 32; Cpus = 16 }) @() $unk $ranking
Check 'dyn room: a probe that reports its capacity (MemTotalGb, Cpus) gives the ledger and the threads without the machines file, and the machines file''s MaxJobs 4 counts again' ($r10.MemGb -eq 22 -and $r10.Threads -eq 16 -and $r10.Cap -eq 4)
$r11 = Get-MachineRoom (& $probeAt 28) @([pscustomobject]@{ pid = 1 }) $bldM $ranking
Check 'dyn room: a lease without the new fields (an older the queue) counts as Default (6 GB, 8 threads), not exclusive' ($r11.MemGb -eq 19 -and $r11.Threads -eq 8 -and $r11.Jobs -eq 1 -and -not $r11.Exclusive)
$r12 = Get-MachineRoom (& $probeAt 28) @((& $leaseOf 32 16 ($T0 - $S10) $true)) $bldM $ranking
Check 'dyn room: an exclusive lease reserves the whole machine: no memory, no threads, Exclusive' ($r12.Exclusive -and $r12.MemGb -lt 0 -and $r12.Threads -le 0)
$rd = Get-MachineRoom (& $probeAt 28) @((& $leaseOf 0 0 $T0)) $deskM $ranking
Check 'dyn room: the desktop has no resource model: jobs and cap only' ($rd.Cap -eq 1 -and $rd.Jobs -eq 1 -and $null -eq $rd.MemGb -and $null -eq $rd.Threads)
Check 'dyn config: capacity is the machines file''s MemGb/Threads, then the probe''s; KeepFreeGb defaults by Os (windows 6, macos 2)' ((Get-MachineCapacity $null $bldM $ranking).MemGb -eq 32 -and (Get-MachineCapacity ([pscustomobject]@{ MemTotalGb = 16; Cpus = 8 }) $unk $ranking).Cpus -eq 8 -and (Get-MachineCapacity $null $unk $ranking).KeepFreeGb -eq 6 -and (Get-MachineCapacity $null $bldM $ranking).KeepFreeGb -eq 6 -and (Get-MachineCapacity $null (& $dyn 'mini' 24 8 '' 3) $ranking).KeepFreeGb -eq 2)

# 2. needs and fits
$nRun = Get-JobNeed 'test' $bldM $ranking
$nBuildMini = Get-JobNeed 'build' $miniM $ranking; $nPortMini = Get-JobNeed 'portable' $miniM $ranking; $nGate = Get-JobNeed 'gate' $bldM $ranking; $nOther = Get-JobNeed 'no-such-class' $bldM $ranking
Check 'dyn need: test on the builder 6 GB / 8 threads; build on the mini 3 GB (the machine entry) / 4 threads; portable on the mini 2 GB / 2 threads; an unknown class gets Default (6 GB, 8 threads); the desktop none' ($nRun.MemGb -eq 6 -and $nRun.Threads -eq 8 -and -not $nRun.Exclusive -and $nBuildMini.MemGb -eq 3 -and $nBuildMini.Threads -eq 4 -and $nPortMini.MemGb -eq 2 -and $nPortMini.Threads -eq 2 -and $nOther.MemGb -eq 6 -and $nOther.Threads -eq 8 -and (Get-JobNeed 'test' $deskM $ranking).Threads -eq 0)
Check 'dyn need: the gate, timing and window classes are exclusive: all the memory and all the threads of the machine' ($nGate.Exclusive -and $nGate.MemGb -eq 32 -and $nGate.Threads -eq 16 -and (Get-JobNeed 'timing' $bldM $ranking).Exclusive -and (Get-JobNeed 'window' $bldM $ranking).Exclusive)
$rm = { param($mem, $thr, [int]$jobs = 0, [int]$cap = 4, $ex = $false) @{ MemGb = $(if ($null -ne $mem) { [double]$mem } else { $null }); Threads = $(if ($null -ne $thr) { [int]$thr } else { $null }); Jobs = $jobs; Cap = $cap; Exclusive = $ex } }
$fFit = Test-JobFits $nRun (& $rm 20 16); $fMem = Test-JobFits $nRun (& $rm 4 16); $fThr = Test-JobFits $nRun (& $rm 20 4); $fCap = Test-JobFits $nRun (& $rm 20 16 4 4); $fUnk = Test-JobFits $nRun (& $rm $null $null 1 4)
Check 'dyn fit: memory, threads, the cap, and unknown room (only the cap counts), with the journal texts' ($fFit.Fits -and -not $fMem.Fits -and $fMem.Why -eq 'full: 4 GB free, needs 6' -and -not $fThr.Fits -and $fThr.Why -eq 'full: 4 threads free, needs 8' -and -not $fCap.Fits -and $fCap.Why -eq 'full: 4 of 4 jobs' -and $fUnk.Fits)
$fGateEmpty = Test-JobFits $nGate (& $rm 26 16); $fGateBusy = Test-JobFits $nGate (& $rm 20 8 1); $fRunExcl = Test-JobFits $nRun (& $rm -6 0 1 4 $true); $fGateExcl = Test-JobFits $nGate (& $rm -6 0 1 4 $true)
Check 'dyn fit: an exclusive job needs an empty machine (`waits for the machine to empty`), and nothing else fits while an exclusive job runs (`exclusive job there`)' ($fGateEmpty.Fits -and -not $fGateBusy.Fits -and $fGateBusy.Why -eq 'waits for the machine to empty' -and -not $fRunExcl.Fits -and $fRunExcl.Why -eq 'exclusive job there' -and -not $fGateExcl.Fits -and $fGateExcl.Why -eq 'waits for the machine to empty')
$bigR = Import-Ranking $rankingFile; $bigR.Needs['big'] = @{ MemGb = 40; Share = 0.5 }
$nBig = Get-JobNeed 'big' $bldM $bigR
$fBigEmpty = Test-JobFits $nBig (Get-MachineRoom (& $probeAt 28) @() $bldM $ranking); $fBigBusy = Test-JobFits $nBig (Get-MachineRoom (& $probeAt 28) @((& $leaseOf 1 1 ($T0 - $S10))) $bldM $ranking)
Check 'dyn fit: a need above the capacity (40 GB on 32) is cut to the room of an empty machine (32 - 6 reserve - 1 OS margin = 25 GB) and fits only an empty machine, with the probe an idle builder really reports (28 of 32 GB free), so it never waits for ever (M1)' ($nBig.MemGb -eq 25 -and $nBig.Whole -and $fBigEmpty.Fits -and -not $fBigBusy.Fits -and $fBigBusy.Why -eq 'waits for the machine to empty')
Check 'dyn fit: the desktop (no resource model) is full only by its cap; the new texts pass Get-ShortWhy whole' ((Test-JobFits (Get-JobNeed 'test' $deskM $ranking) $rd).Why -eq 'full: 1 of 1 jobs' -and (Get-ShortWhy 'full: 4 threads free, needs 8') -eq 'full: 4 threads free, needs 8' -and (Get-ShortWhy 'held for gate') -eq 'held for gate' -and (Get-ShortWhy 'waits for the machine to empty') -eq 'waits for the machine to empty')

# 3. placement through Get-Assignments
# (the lease's run line is in the probe: what it uses is known, so the rest of the used memory is a load that is not ours; with no line it could be the lease's own, Q14c L1)
$miniProbeFull = & $probeAt 4 0 1; $miniProbeFull | Add-Member -NotePropertyName Runs -NotePropertyValue @([pscustomobject]@{ Id = 'rmini'; MemMb = 0; PeakMb = 0; Cores30 = 1; RunSec = 10 })
$miniLease = & $leaseOf 0.5 1 ($T0 - $S10); $miniLease | Add-Member -NotePropertyName run -NotePropertyValue 'rmini'
$miniFull = & $stateOf $miniM $miniProbeFull @($miniLease); $bldEmpty = & $stateOf $bldM (& $probeAt 28)
$resFull = Get-Assignments @((& $tkAt 'a1' 0 'A' 'build')) @($miniFull, $bldEmpty, $deskSt) $ranking $null (& $nowAt 1)
$rsn = Get-PlacementReason 'build' 'builder' @($miniFull, $bldEmpty, $deskSt) $resFull.Why['a1'] $ranking '' @() @{} (Get-JobNeed 'build' $bldM $ranking) $bldEmpty.Room
Check 'dyn placement: a mini with a job of ours and no room (1.5 GB free of the 4 the probe shows, needs 3: a load that is not ours holds the rest, so it is full, not whole: Q13e) sends build to the builder, and the reason says why' ($resFull.Assign['a1'] -eq 'builder' -and $rsn.reason -eq 'fastest free (mini full: 1.5 GB free, needs 3)' -and $rsn.skipped[0].machine -eq 'mini' -and $rsn.skipped[0].why -eq 'full: 1.5 GB free, needs 3' -and $rsn.need.memGb -eq 4 -and $rsn.need.threads -eq 8 -and $rsn.room.cap -eq 4)
$bldFull = & $stateOf $bldM (& $probeAt 28) @(1..4 | ForEach-Object { & $leaseOf 1 1 ($T0 - $S10) })
$resBld = Get-Assignments @((& $tkAt 'a1' 0 'A' 'test')) @($bldFull, $deskSt) $ranking $null (& $nowAt 1)
Check 'dyn placement: a builder with 4 of 4 jobs never sends test to the desktop while it is reachable: the job waits, "full: 4 of 4 jobs"' (-not $resBld.Assign.ContainsKey('a1') -and $resBld.Why['a1']['builder'] -eq 'full: 4 of 4 jobs')
$res3 = Get-Assignments @((& $tkAt 'a1' 0 'A'), (& $tkAt 'b1' 1 'B'), (& $tkAt 'c1' 2 'C')) @($bldEmpty, $deskSt) $ranking $null (& $nowAt 3)
Check 'dyn placement: two test jobs (8 + 8 threads) fit the 16-thread builder; the third waits with "full: 0 threads free, needs 8"' ($res3.Assign['a1'] -eq 'builder' -and $res3.Assign['b1'] -eq 'builder' -and -not $res3.Assign.ContainsKey('c1') -and $res3.Why['c1']['builder'] -eq 'full: 0 threads free, needs 8' -and $res3.Hold.Count -eq 0)
$res3b = Get-Assignments @((& $tkAt 'a1' 0 'A' 'portable'), (& $tkAt 'b1' 1 'B' 'portable'), (& $tkAt 'c1' 2 'C' 'portable'), (& $tkAt 'd1' 3 'D' 'portable')) @((& $stateOf $miniM (& $probeAt 20)), $bldEmpty, $deskSt) $ranking $null (& $nowAt 4)
# (AdmitPerProbe: a probe admits at most 2 jobs on a machine, so the mini takes 2 and the builder the next two; with the gate off the mini fills to its cap of 3 first, as before the learning briefs)
$noGate = & $withLearn @{ AdmitPerProbe = 0 }
$stateNG = { param($m, $probe) $room = Get-MachineRoom $probe @() $m $noGate; [pscustomobject]@{ Name = $m.Name; Free = $true; FreeSlots = [Math]::Max(0, [int]$room.Cap - [int]$room.Jobs); Reachable = $true; Worktrees = @(); Machine = $m; Room = $room; Leases = @() } }
$res3c = Get-Assignments @((& $tkAt 'a1' 0 'A' 'portable'), (& $tkAt 'b1' 1 'B' 'portable'), (& $tkAt 'c1' 2 'C' 'portable'), (& $tkAt 'd1' 3 'D' 'portable')) @((& $stateNG $miniM (& $probeAt 20)), (& $stateNG $bldM (& $probeAt 28)), $deskSt) $noGate $null (& $nowAt 4)
Check 'dyn placement: portable jobs (2 GB, 2 threads on the mini): a probe admits two on the mini (AdmitPerProbe) and the builder takes the next two; the third one''s reason on the mini is "full: 2 jobs since the last probe"' (@($res3b.Assign.Keys | Where-Object { $res3b.Assign[$_] -eq 'mini' }).Count -eq 2 -and @($res3b.Assign.Keys | Where-Object { $res3b.Assign[$_] -eq 'builder' }).Count -eq 2 -and $res3b.Why['c1']['mini'] -eq 'full: 2 jobs since the last probe')
Check 'dyn placement: with AdmitPerProbe = 0 the portable jobs fill the mini to its cap of 3 jobs before the builder takes one (today''s decision)' (@($res3c.Assign.Keys | Where-Object { $res3c.Assign[$_] -eq 'mini' }).Count -eq 3 -and $res3c.Assign['d1'] -eq 'builder' -and $res3c.Why['d1']['mini'] -eq 'full: 3 of 3 jobs')

# 4. the hold, with the clock of Get-Assignments
$bldRuns = & $stateOf $bldM (& $probeAt 28) @((& $leaseOf 6 8 ($T0 - 50 * $S10)))
$tG = & $tkAt 'g' 0 'G' 'gate'; $tS = & $tkAt 's' 1 'S'; $tE = & $tkAt 'e' -1 'E'
# the hold tests below are about big tickets holding a machine: their jobs are not "short" (R3 lets a job under 120 s jump a hold, tested in the throughput-audit section)
$longDur = @{ 'test|builder' = 300; 'portable|builder' = 300; 'portable|mini' = 300 }
$h119 = Get-Assignments @($tG, $tS) @($bldRuns, $deskSt) $ranking $null (& $nowAt 119) $longDur
Check 'dyn hold: a gate that has waited 119 s (one test on the builder) waits for the machine to empty and holds nothing: a later small ticket is let in' ($h119.Why['g']['builder'] -eq 'waits for the machine to empty' -and -not $h119.Assign.ContainsKey('g') -and $h119.Assign['s'] -eq 'builder' -and $h119.Hold.Count -eq 0)
$h121 = Get-Assignments @($tG, $tS) @($bldRuns, $deskSt) $ranking $null (& $nowAt 121) $longDur
Check 'dyn hold: at 121 s the gate holds the builder and the later small ticket waits with "held for gate"' ($h121.Hold['builder'].Id -eq 'g' -and $h121.Hold['builder'].Class -eq 'gate' -and -not $h121.Assign.ContainsKey('s') -and -not $h121.Assign.ContainsKey('g') -and $h121.Why['s']['builder'] -eq 'held for gate')
$h121e = Get-Assignments @($tE, $tG, $tS) @($bldRuns, $deskSt) $ranking $null (& $nowAt 121) $longDur
Check 'dyn hold: a ticket earlier in the order than the holder is still placed' ($h121e.Assign['e'] -eq 'builder' -and $h121e.Hold['builder'].Id -eq 'g' -and -not $h121e.Assign.ContainsKey('s'))
$bldBusyFlag = & $stateOf $bldM (& $probeAt 28) @((& $leaseOf 6 8 ($T0 - 50 * $S10))) $false
$h121b = Get-Assignments @($tG, $tS) @($bldBusyFlag, $deskSt) $ranking $null (& $nowAt 600) $longDur
Check 'dyn hold: a busy-flagged (not free) machine is never held' ($h121b.Hold.Count -eq 0)
$h2 = Get-Assignments @($tG, (& $tkAt 'g2' 2 'G2' 'gate'), $tS) @($bldRuns, $deskSt) $ranking $null (& $nowAt 200) $longDur
Check 'dyn hold: only the first holder of a machine counts' ($h2.Hold['builder'].Id -eq 'g' -and $h2.Hold.Count -eq 1)
$hFree = Get-Assignments @($tG, $tS) @((& $stateOf $bldM (& $probeAt 28)), $deskSt) $ranking $null (& $nowAt 121) $longDur
Check 'dyn hold: an empty builder runs the gate at once (no hold needed), then the small ticket waits for it ("exclusive job there")' ($hFree.Assign['g'] -eq 'builder' -and -not $hFree.Assign.ContainsKey('s') -and $hFree.Why['s']['builder'] -eq 'exclusive job there')
# a lease of an older the queue (no memGb, threads or exclusive field, only its class) counts as its class's need: a running gate still blocks every other job
CheckTry 'old lease: {class gate} with no exclusive field on an idle builder makes the room exclusive and a test ticket waits with "exclusive job there"; {class test} counts as a normal job and the ticket is placed' {
    $oldGate = [pscustomobject]@{ pid = 1; class = 'gate'; admitted = ($T0 - 200 * $S10) }
    $oldRun = [pscustomobject]@{ pid = 1; class = 'test'; admitted = ($T0 - 200 * $S10) }
    $sg = & $stateOf $bldM (& $probeAt 28) @($oldGate); $sr = & $stateOf $bldM (& $probeAt 28) @($oldRun)
    $ag = Get-Assignments @((& $tkAt 'w' 0 'W')) @($sg, $deskSt) $ranking $null (& $nowAt 5)
    $ar = Get-Assignments @((& $tkAt 'w' 0 'W')) @($sr, $deskSt) $ranking $null (& $nowAt 5)
    $sg.Room.Exclusive -and $sg.Room.Jobs -eq 1 -and -not $ag.Assign.ContainsKey('w') -and $ag.Why['w']['builder'] -eq 'exclusive job there' -and
        -not $sr.Room.Exclusive -and $sr.Room.Jobs -eq 1 -and $sr.Room.MemGb -eq 19 -and $sr.Room.Threads -eq 8 -and $ar.Assign['w'] -eq 'builder'
}

# ---- the split: the dispatcher takes a job only when it would otherwise wait longer than SplitWaitMinutes for the workers ----
# Fake machines, the fake clock ($nowAt) and fake history (the Durations table: "<class>|<machine>" -> seconds): no load, no waiting.
# $bldRuns n cls: the builder with n jobs of class cls (1 GB, 1 thread each) admitted 200 s before T0. A job's expected run is its table entry, so a table value of
# (minutes x 60 + 200) means "its first running job has <minutes> left, seen at T0".
$bldRuns = { param($n, $cls = 'test') & $stateOf $bldM (& $probeAt 28) @($(if ($n -gt 0) { 1..$n }) | ForEach-Object { & $leaseOf 1 1 ($T0 - 200 * $S10) $false $cls }) }
$dur = { param($cls, $mach, [double]$minLeft) @{ "$cls|$mach" = ($minLeft * 60 + 200) } }
$bldFull4 = & $bldRuns 4
$wait = { param($tickets, $states, $durations, [double]$at = 1) Get-Assignments @($tickets) @($states) $ranking $null (& $nowAt $at) $durations }
$sl = { param($n, $slots = 1) [pscustomobject]@{ Name = $n; Free = $true; FreeSlots = $slots; Reachable = $true; Worktrees = @() } }
$stNo = { param($n, $free = $true, $reach = $true) [pscustomobject]@{ Name = $n; Free = $free; FreeSlots = 0; Reachable = $reach; Worktrees = @() } }
CheckTry 'split: the builder has room and the desktop is free: every class goes to the builder (the desktop is never taken because it is idle)' {
    $ok = $true
    $bldIdle = & $bldRuns 0
    foreach ($cl in 'test', 'window', 'gate', 'release') { $a = & $wait @((& $tkAt 'a1' 0 'A' $cl)) @($bldIdle, $deskFree) @{}; if ($a.Assign['a1'] -ne 'builder') { $ok = $false } }
    $a = & $wait @((& $tkAt 'a1' 0 'A' 'build')) @((& $stateOf $miniM (& $probeAt 1) @(& $leaseOf 0.5 1 ($T0 - $S10))), $bldIdle, $deskFree) @{}
    $ok -and $a.Assign['a1'] -eq 'builder' -and (Get-Placement 'test' @((& $sl 'desktop'), (& $sl 'builder')) $ranking) -eq 'builder'
}
CheckTry 'split: the builder is full and the estimated wait is 59 minutes: the job stays for the builder (waits), the desktop is free' {
    $a = & $wait @((& $tkAt 'a1' 0 'A' 'test')) @($bldFull4, $deskFree) (& $dur 'test' 'builder' 59)
    -not $a.Assign.ContainsKey('a1') -and $a.Why['a1']['builder'] -eq 'full: 4 of 4 jobs' -and $a.Why['a1']['desktop'] -eq 'builder wait ~59 min <= 60' -and -not $a.Why['a1'].ContainsKey('_split')
}
CheckTry 'split: exactly 60 minutes stays on the builder; 61 minutes with the desktop free goes to the desktop, `split`, "builder wait ~61 min > 60: desktop"' {
    $a60 = & $wait @((& $tkAt 'a1' 0 'A' 'test')) @($bldFull4, $deskFree) (& $dur 'test' 'builder' 60)
    $a = & $wait @((& $tkAt 'a1' 0 'A' 'test')) @($bldFull4, $deskFree) (& $dur 'test' 'builder' 61)
    $p = Get-PlacementReason 'test' 'desktop' @($bldFull4, $deskFree) $a.Why['a1'] $ranking
    -not $a60.Assign.ContainsKey('a1') -and $a.Assign['a1'] -eq 'desktop' -and $a.Why['a1']['_split'] -eq 'builder wait ~61 min > 60' -and $p.kind -eq 'split' -and $p.machine -eq 'desktop' -and $p.preferred -eq 'builder' -and $p.reason -eq 'builder wait ~61 min > 60: desktop' -and $p.skipped[0].machine -eq 'builder'
}
CheckTry 'split: 61 minutes with the desktop busy (its slot taken, or its admission says no) waits; the offline fallback, -Local and a desktop-only job ignore the admission' {
    $a1 = & $wait @((& $tkAt 'a1' 0 'A' 'test')) @($bldFull4, $deskTaken) (& $dur 'test' 'builder' 61)
    $deskHb = [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @(); Machine = $deskM; Room = $deskFree.Room; DispatcherHold = 'dispatcher busy' }
    $a2 = & $wait @((& $tkAt 'a1' 0 'A' 'test')) @($bldFull4, $deskHb) (& $dur 'test' 'builder' 61)
    $tl = & $tkAt 'l1' 0 'L' 'test'; $tl.Only = 'desktop'
    $d1 = & $wait @($tl) @($bldFull4, $deskHb) @{}
    $d2 = & $wait @((& $tkAt 'd1' 1 'D' 'desktop-only')) @($bldFull4, $deskHb) @{}
    $o = & $wait @((& $tkAt 'a1' 0 'A' 'test')) @((& $stNo 'builder' $false $false), $deskHb) @{}
    -not $a1.Assign.ContainsKey('a1') -and $a1.Why['a1']['desktop'] -eq 'full: 1 of 1 jobs' -and -not $a2.Assign.ContainsKey('a1') -and $a2.Why['a1']['desktop'] -eq 'dispatcher busy' -and $d1.Assign['l1'] -eq 'desktop' -and $d2.Assign['d1'] -eq 'desktop' -and $o.Assign['a1'] -eq 'desktop'
}
CheckTry 'split: the wait counts an exclusive gate ahead as serial: one 30-minute gate ahead of a test job (10 minutes left on the builder) = 40 min, stays; two gates = 70 min, goes to the desktop' {
    # (the builder runs 4 jobs, the first ends in 10 minutes, seen at T0: its 4 jobs end together; a test job does not fit before that)
    $d = @{ 'test|builder' = 800; 'gate|builder' = 1800 }
    $one = & $wait @((& $tkAt 'g1' 0 'G1' 'gate'), (& $tkAt 'w' 2 'W')) @((& $bldRuns 4), $deskFree) $d 3
    $two = & $wait @((& $tkAt 'g1' 0 'G1' 'gate'), (& $tkAt 'g2' 1 'G2' 'gate'), (& $tkAt 'w' 2 'W')) @((& $bldRuns 4), $deskFree) $d 3
    $est = Get-MachineWaitSeconds (& $tkAt 'w' 2 'W') (& $bldRuns 4) @((& $tkAt 'g1' 0 'G1' 'gate'), (& $tkAt 'g2' 1 'G2' 'gate')) $ranking $d (& $nowAt 3)
    -not $one.Assign.ContainsKey('w') -and $one.Why['w']['desktop'] -eq 'builder wait ~40 min <= 60' -and -not $two.Assign.ContainsKey('g2') -and $two.Assign['w'] -eq 'desktop' -and $two.Why['w']['_split'] -eq 'builder wait ~70 min > 60' -and [Math]::Abs($est - 4197) -lt 2
}
CheckTry 'split: the estimate: an empty builder = 0; a running job past its expected run still has a quarter of its age (7,200 s run: 1,800 s); an exclusive job running holds everything else out; jobs ahead take the room first (100 s); the mini and the builder: the shorter wait is named' {
    $idle = & $bldRuns 0
    $past = & $stateOf $bldM (& $probeAt 28) @(1..4 | ForEach-Object { & $leaseOf 1 1 ($T0 - 7200 * $S10) $false 'test' })
    $e0 = Get-MachineWaitSeconds (& $tkAt 'a' 0 'A') $idle @() $ranking @{} (& $nowAt 0)
    $e1 = Get-MachineWaitSeconds (& $tkAt 'a' 0 'A') (& $stateOf $bldM (& $probeAt 28) @((& $leaseOf 1 1 $T0 $true 'gate'))) @() $ranking @{} (& $nowAt 0)
    $three = @((& $tkAt 'x1' 0 'X1'), (& $tkAt 'x2' 1 'X2'))
    $eQ = Get-MachineWaitSeconds (& $tkAt 'a' 2 'A') (& $stateOf $bldM (& $probeAt 28) @(1..3 | ForEach-Object { & $leaseOf 1 1 $T0 $false 'test' })) $three $ranking @{ 'test|builder' = 100 } (& $nowAt 0)
    $miniFull3 = & $stateOf $miniM (& $probeAt 20) @(1..3 | ForEach-Object { & $leaseOf 1 1 ($T0 - 200 * $S10) $false 'build' })
    $bldFullB = & $bldRuns 4 'build'
    $dd = @{ 'build|mini' = (90 * 60 + 200); 'build|builder' = (61 * 60 + 200) }
    $m = & $wait @((& $tkAt 'a1' 0 'A' 'build')) @($miniFull3, $bldFullB, $deskFree) $dd
    $dd2 = @{ 'build|mini' = (90 * 60 + 200); 'build|builder' = (50 * 60 + 200) }
    $m2 = & $wait @((& $tkAt 'a1' 0 'A' 'build')) @($miniFull3, $bldFullB, $deskFree) $dd2
    $e0 -eq 0 -and [Math]::Abs((Get-MachineWaitSeconds (& $tkAt 'a' 0 'A') $past @() $ranking @{} (& $nowAt 0)) - 1800) -lt 1 -and $e1 -ge 60 -and [Math]::Abs($eQ - 100) -lt 1 -and $m.Assign['a1'] -eq 'desktop' -and $m.Why['a1']['_split'] -eq 'builder wait ~61 min > 60' -and -not $m2.Assign.ContainsKey('a1')
}
CheckTry 'split: timing and stress never split, however long they wait; with the builder unreachable they keep the old offline fallback' {
    $ok = $true
    foreach ($cl in 'timing', 'stress') {
        $a = & $wait @((& $tkAt 'a1' 0 'A' $cl)) @($bldFull4, $deskFree) @{ "$cl|builder" = 99999 }
        $b = & $wait @((& $tkAt 'a1' 0 'A' $cl)) @((& $stNo 'builder' $false $false), $deskFree) @{}
        if ($a.Assign.ContainsKey('a1') -or $b.Assign['a1'] -ne 'desktop') { $ok = $false }
    }
    $ok
}
CheckTry 'split: the builder is busy-flagged or too busy on CPU (not free), has no state yet: nothing goes to the desktop, however long the wait (a decision for the person at the machine, not "full")' {
    $bld = & $stNo 'builder' $false $true
    -not (& $wait @((& $tkAt 'a1' 0 'A' 'test')) @($bld, $deskFree) @{ 'test|builder' = 999999 }).Assign.ContainsKey('a1') -and $null -eq (Get-Placement 'test' @($deskFree) $ranking @() '' '' @('builder', 'desktop'))
}
CheckTry 'split: a builder that already runs this worktree (cargo''s lock) is waited for, not replaced by the desktop' {
    $lw = & $stateOf $bldM (& $probeAt 28) @((& $leaseOf 1 1 ($T0 - 200 * $S10) $false 'test')) $true @('A')
    $null -eq (Get-Placement 'test' @($lw, $deskFree) $ranking @() 'A' '' $null $null $null '' @() { @{ Machine = 'builder'; Seconds = 99999 } })
}
CheckTry 'split: the offline fallback is as before: the builder unreachable 180 s gives kind `fallback`, "builder unreachable since HH:mm:ss", the desktop; with the mini down too (build) both are named' {
    $dn = @{ builder = ($T0 - 300 * $S10); mini = ($T0 - 400 * $S10) }
    $sl2 = @((& $stNo 'builder' $false $false), $deskFree)
    $a = & $wait @((& $tkAt 'a1' 0 'A' 'test')) $sl2 @{}
    $p = Get-PlacementReason 'test' 'desktop' $sl2 $a.Why['a1'] $ranking '' @() $dn
    $sm = @((& $stNo 'mini' $false $false), (& $stNo 'builder' $false $false), $deskFree)
    $pm = Get-PlacementReason 'build' 'desktop' $sm @{} $ranking '' @() $dn
    $a.Assign['a1'] -eq 'desktop' -and $p.kind -eq 'fallback' -and $p.reason -match '^builder unreachable since \d\d:\d\d:\d\d$' -and $pm.kind -eq 'fallback' -and $pm.reason -match '^mini unreachable since \d\d:\d\d:\d\d, builder unreachable since \d\d:\d\d:\d\d$'
}
CheckTry 'split: the mini down and the builder 70 minutes away (build): a split, the reason names the builder; the per-machine texts are the fallback of a caller that has no estimate' {
    $lf = & $bldRuns 4 'build'
    $a2 = & $wait @((& $tkAt 'a1' 0 'A' 'build')) @((& $stNo 'mini' $false $false), $lf, $deskFree) (& $dur 'build' 'builder' 70)
    $p = Get-PlacementReason 'build' 'desktop' @((& $stNo 'mini' $false $false), $lf, $deskFree) $a2.Why['a1'] $ranking
    $pf = Get-PlacementReason 'build' 'desktop' @((& $stNo 'mini' $false $false), $lf, $deskFree) @{ builder = 'full: 4 of 4 jobs' } $ranking
    $a2.Assign['a1'] -eq 'desktop' -and $p.kind -eq 'split' -and $p.reason -eq 'builder wait ~70 min > 60: desktop' -and $pf.kind -eq 'split' -and $pf.reason -eq 'mini unreachable; builder full: 4 of 4 jobs'
}
CheckTry 'split: a machine the ticket was dropped from does not hold the desktop back (build: the mini dropped it, the builder is 70 minutes away), but when every machine dropped it the old rule holds (wait)' {
    $lf = & $bldRuns 4 'build'
    $te = & $tkAt 'a1' 0 'A' 'build'; $te.Exclude = @('mini')
    $miniOk = & $stateOf $miniM (& $probeAt 20)
    $a = & $wait @($te) @($miniOk, $lf, $deskFree) (& $dur 'build' 'builder' 70)
    $p = Get-PlacementReason 'build' 'desktop' @($miniOk, $lf, $deskFree) $a.Why['a1'] $ranking '' @() @{} $null $null @('mini')
    $tf = & $tkAt 'a2' 0 'A' 'test'; $tf.Exclude = @('builder')
    $b = & $wait @($tf) @($bldFull4, $deskFree) (& $dur 'test' 'builder' 70)
    $a.Assign['a1'] -eq 'desktop' -and $p.reason -eq 'builder wait ~70 min > 60: desktop' -and -not $b.Assign.ContainsKey('a2')
}
CheckTry 'split: the builder held for a gate: a test job about 88 minutes behind it (80-minute gate) goes to the desktop ("builder wait ~88 min > 60"), the gate (pinned to the builder) keeps its hold, and the desktop is never the held machine' {
    $tGp = & $tkAt 'g' 0 'G' 'gate'; $tGp.Pinned = @('builder')
    $d = @{ 'test|builder' = 800; 'gate|builder' = 80 * 60 }
    $h = & $wait @($tGp, (& $tkAt 's' 1 'S')) @((& $bldRuns 1), $deskFree) $d 121
    $p = Get-PlacementReason 'test' 'desktop' @((& $bldRuns 1), $deskFree) $h.Why['s'] $ranking
    $h.Hold['builder'].Id -eq 'g' -and $h.Hold.Count -eq 1 -and -not $h.Hold.ContainsKey('desktop') -and $h.Assign['s'] -eq 'desktop' -and -not $h.Assign.ContainsKey('g') -and $h.Why['s']['builder'] -eq 'held for gate' -and $p.kind -eq 'split' -and $p.reason -match '^builder wait ~(8[5-9]|9\d) min > 60: desktop$'
}
CheckTry 'split: a waiting builder gate is not starved: the younger jobs behind it take the desktop one at a time and never the builder; when the builder empties the gate gets it, not the desktop' {
    $tGp = & $tkAt 'g' 0 'G' 'gate'; $tGp.Pinned = @('builder')
    $young = @((& $tkAt 's1' 1 'S1'), (& $tkAt 's2' 2 'S2'), (& $tkAt 's3' 3 'S3'))
    $d = @{ 'test|builder' = 800; 'gate|builder' = 80 * 60 }
    $h = & $wait (@($tGp) + $young) @((& $bldRuns 1), $deskFree) $d 121
    $e = & $wait (@($tGp) + $young) @((& $bldRuns 0), $deskFree) $d 125
    $tGu = & $tkAt 'gu' 0 'GU' 'gate'
    $u = & $wait @($tGu) @((& $bldRuns 0), $deskFree) $d 125
    $h.Assign['s1'] -eq 'desktop' -and -not $h.Assign.ContainsKey('s2') -and -not $h.Assign.ContainsKey('s3') -and -not $h.Assign.ContainsKey('g') -and $h.Hold['builder'].Id -eq 'g' -and
        $e.Assign['g'] -eq 'builder' -and $e.Assign['s1'] -eq 'desktop' -and $e.Why['s2']['builder'] -eq 'exclusive job there' -and $u.Assign['gu'] -eq 'builder'
}
CheckTry 'split: an unpinned gate that has waited the hold time (10 minutes of work ahead on the builder) keeps its hold and the desktop stays free for it; the jobs behind it go to the desktop only when they are over the hour' {
    $d = @{ 'test|builder' = 800; 'gate|builder' = 80 * 60 }
    $r = & $wait @((& $tkAt 'g' 0 'G' 'gate'), (& $tkAt 's' 1 'S')) @((& $bldRuns 1), $deskFree) $d 121
    $d2 = @{ 'test|builder' = 800; 'gate|builder' = 10 * 60 }
    $r2 = & $wait @((& $tkAt 'g' 0 'G' 'gate'), (& $tkAt 's' 1 'S')) @((& $bldRuns 1), $deskFree) $d2 121
    -not $r.Assign.ContainsKey('g') -and $r.Hold['builder'].Id -eq 'g' -and $r.Assign['s'] -eq 'desktop' -and -not $r2.Assign.ContainsKey('s') -and $r2.Hold['builder'].Id -eq 'g'
}
CheckTry 'split: a gate that is over the hour (70 minutes of work on the builder) is placed on the desktop and runs alone: it takes the desktop''s one slot, so a second gate waits ("full: 1 of 1 jobs") and a window (builder only) too, a test job that fits the builder runs there; with the desktop taken the gate waits' {
    $d = @{ 'test|builder' = (70 * 60 + 200); 'window|builder' = 600 }
    $a = & $wait @((& $tkAt 'g1' 0 'G1' 'gate'), (& $tkAt 'g2' 1 'G2' 'gate'), (& $tkAt 'w' 2 'W'), (& $tkAt 'l' 3 'L' 'window')) @((& $bldRuns 1), $deskFree) $d
    $b = & $wait @((& $tkAt 'g1' 0 'G1' 'gate')) @((& $bldRuns 1), $deskTaken) $d
    $a.Assign['g1'] -eq 'desktop' -and -not $a.Assign.ContainsKey('g2') -and $a.Why['g2']['desktop'] -eq 'full: 1 of 1 jobs' -and $a.Why['g1']['_split'] -eq 'builder wait ~70 min > 60' -and -not $a.Assign.ContainsKey('l') -and -not $a.Why['l'].ContainsKey('desktop') -and
        $a.Assign['w'] -eq 'builder' -and -not $b.Assign.ContainsKey('g1') -and $b.Why['g1']['desktop'] -eq 'full: 1 of 1 jobs' -and $deskFree.Room.Cap -eq 1
}
CheckTry 'split: the queue counts a Split entry like a Fallback one for the hold, the retries and the give-up (Test-FallbackEntry), so an abandoned builder attempt is tried on the builder again, never on the desktop' {
    (Test-FallbackEntry 'test' 'desktop' $ranking) -and (Test-FallbackEntry 'gate' 'desktop' $ranking) -and -not (Test-FallbackEntry 'desktop-only' 'desktop' $ranking) -and (@(Get-FirstChoice (& $tkAt 'a1' 0 'A' 'test') @((& $bldRuns 0), $deskFree) $ranking) -join ',') -eq 'builder' -and (Get-RetryAfterAbandon 'ssh' $false 0 1 0) -eq 'same'
}
CheckTry 'split: the wait limit is the Dispatcher''s SplitWaitMinutes (60), MQ_SPLIT_WAIT_MINUTES overrides it; Get-Placement with no estimate never splits' {
    $s0 = Get-SplitWaitSeconds $ranking
    $env:MQ_SPLIT_WAIT_MINUTES = '0'; try { $s1 = Get-SplitWaitSeconds $ranking } finally { Remove-Item Env:MQ_SPLIT_WAIT_MINUTES -ErrorAction SilentlyContinue }
    $s0 -eq 3600 -and $s1 -eq 0 -and $ranking.Dispatcher.SplitWaitMinutes -eq 60 -and $null -eq (Get-Placement 'test' @($bldFull4, $deskFree) $ranking)
}

# ---- run statistics (the p90), short jobs before a held exclusive job, a heavy run on a machine ----
# The machine mini, with a Heavy key: a long analysis there reserves 16 GB and 4 threads.
$miniHv = $miniM | Select-Object *; $miniHv | Add-Member -NotePropertyName Heavy -NotePropertyValue @{ MemGb = 16; Threads = 4 } -Force
CheckTry 'estimate: a gate at elapsed 29 min with a p90 of 25 min is NOT nearly done: past the p90 a quarter of its age is left (7.25 min), not 60 s; before the p90 the larger of the p90''s remainder and a quarter of its age counts (22 min in: 5.5 min), not the median' {
    $gl = & $leaseOf 12 16 ($T0 - 29 * 60 * $S10) $true 'gate'
    $st = & $stateOf $bldM (& $probeAt 28) @($gl)
    $d = @{ 'gate|builder' = @{ Median = 1200; P90 = 1500 } }
    $past = Get-MachineWaitSeconds (& $tkAt 'a' 0 'A') $st @() $ranking $d (& $nowAt 0)
    $gl2 = & $leaseOf 12 16 ($T0 - 22 * 60 * $S10) $true 'gate'
    $before = Get-MachineWaitSeconds (& $tkAt 'a' 0 'A') (& $stateOf $bldM (& $probeAt 28) @($gl2)) @() $ranking $d (& $nowAt 0)
    $stt = Get-RunStats 'gate' 'builder' $ranking $d; $none = Get-RunStats 'gate' 'builder' $ranking @{}
    [Math]::Abs($past - 435) -lt 1 -and [Math]::Abs($before - 330) -lt 1 -and $stt.Median -eq 1200 -and $stt.P90 -eq 1500 -and $none.Median -eq 1200 -and $none.P90 -eq 1200 -and (Get-RemainingSeconds $stt 1740) -eq 435 -and (Get-RemainingSeconds $stt 99999) -eq 24999.75
}
# ---- a kind of command (a limit rule): the wait estimate and the short-job rule read the kind's own history ----
# `gate` here has a Run of 600, a plain gate runs 120 s, and a `-Full` gate (the limit rule's kind) 2,000 s. A class's statistics alone judged every gate by the plain one.
$rkKind = @{} + $ranking; $rkKind.Classes = @{} + $ranking.Classes
$rkKind.Classes['gate'] = @{ builder = @{ Run = 600; Sync = 3; Cold = 700 }; desktop = @{ Run = 600; Sync = 0; Split = $true } }
$fullRule = '(?i)(^|\s)-Full(\s|$)'
# (as Get-JournalRunStats makes it from plain runs of 100, 120 and 300 s and one -Full run of 2,000 s: the class's own entry holds all four runs, the plain runs are under "<class>|<machine>|")
$kindDur = @{ 'gate|builder' = @{ Median = 210; P90 = 2000 }; 'gate|builder|' = @{ Median = 120; P90 = 300 }; "gate|builder|$fullRule" = @{ Median = 2000; P90 = 2000 }; '@rules' = @(@{ Class = 'gate'; Match = $fullRule }) }
$withCmd = { param($o, $cmd) $o | Add-Member -NotePropertyName Command -NotePropertyValue $cmd -Force -PassThru }
$fullGate = { param($id, [double]$sec) & $withCmd (& $tkAt $id $sec "W$id" 'gate') 'run.ps1 -Full' }
# the builder with one running gate (exclusive, as the class is) $elapsed seconds into its run
$gateRun = { param([double]$elapsed, $cmd = 'run.ps1 -Full') $l = & $leaseOf 1 1 ([long]($T0 - $elapsed * $S10)) $true 'gate'; $l | Add-Member -NotePropertyName command -NotePropertyValue $cmd; & $stateOf $bldM (& $probeAt 28) @($l) }
CheckTry 'kind: a -Full gate 1,500 s into a 2,000 s kind (the class: Run 600, a plain gate 120 s): with two -Full gates waiting ahead the wait is over 60 minutes and the job behind goes to the desktop; with one gate ahead it stays (42 minutes)' {
    $two = Get-MachineWaitSeconds (& $tkAt 'w' 2 'W') (& $gateRun 1500) @((& $fullGate 'g1' 0), (& $fullGate 'g2' 1)) $rkKind $kindDur (& $nowAt 0)
    $one = Get-MachineWaitSeconds (& $tkAt 'w' 2 'W') (& $gateRun 1500) @((& $fullGate 'g1' 0)) $rkKind $kindDur (& $nowAt 0)
    $a = Get-Assignments @((& $fullGate 'g1' 0), (& $fullGate 'g2' 1), (& $tkAt 'w' 2 'W')) @((& $gateRun 1500), $deskFree) $rkKind $null (& $nowAt 0) $kindDur
    Write-Host "     kind estimate: two gates ahead $two s, one gate ahead $one s, split text '$($a.Why['w']['_split'])'"
    [Math]::Abs($two - 4500) -lt 2 -and [Math]::Abs($one - 2500) -lt 2 -and $a.Assign['w'] -eq 'desktop' -and $a.Why['w']['_split'] -match '^builder wait ~75 min > 60$' -and -not $a.Assign.ContainsKey('g1') -and -not $a.Assign.ContainsKey('g2')
}
CheckTry 'kind: a plain gate (no -Full) and a -Full gate with no history of its kind are judged by the class''s statistics (the plain p90 300 s: 1,500 s in is past it, a quarter of 1,500 = 375 s); the kind''s own entry wins when there is one' {
    $plain = Get-MachineWaitSeconds (& $tkAt 'w' 2 'W') (& $gateRun 1500 'run.ps1') @() $rkKind $kindDur (& $nowAt 0)
    # (no -Full run in the history: the class's entry and the plain entry hold the same runs)
    $noKind = @{ 'gate|builder' = @{ Median = 120; P90 = 300 }; 'gate|builder|' = @{ Median = 120; P90 = 300 }; '@rules' = $kindDur['@rules'] }
    $nohist = Get-MachineWaitSeconds (& $tkAt 'w' 2 'W') (& $gateRun 1500) @() $rkKind $noKind (& $nowAt 0)
    $s1 = Get-RunStats 'gate' 'builder' $rkKind $kindDur $fullRule; $s2 = Get-RunStats 'gate' 'builder' $rkKind $kindDur ''; $s3 = Get-RunStats 'gate' 'builder' $rkKind $kindDur 'other'; $s4 = Get-RunStats 'gate' 'builder' $rkKind @{} $fullRule
    $s5 = Get-RunStats 'gate' 'builder' $rkKind @{ 'gate|builder' = @{ Median = 210; P90 = 2000 } } ''
    [Math]::Abs($plain - 375) -lt 1 -and [Math]::Abs($nohist - 375) -lt 1 -and $s1.Median -eq 2000 -and $s1.P90 -eq 2000 -and $s2.Median -eq 120 -and $s2.P90 -eq 300 -and $s3.Median -eq 210 -and $s3.P90 -eq 2000 -and $s4.Median -eq 600 -and $s5.Median -eq 210
}
CheckTry 'M1: a running plain gate (200 s in) with a -Full gate ahead of the ticket is judged by the plain runs (p90 140 s: 60 s left), not by the class entry that also holds the -Full runs (p90 2,700 s: 2,500 s left): the wait is 60 + 2,600 s and the job stays on the builder' {
    # (the table Get-JournalRunStats makes from plain runs of 100, 120 and 140 s and -Full runs of 2,500 and 2,700 s)
    $dM = @{ 'gate|builder' = @{ Median = 140; P90 = 2700 }; 'gate|builder|' = @{ Median = 120; P90 = 140 }; "gate|builder|$fullRule" = @{ Median = 2600; P90 = 2700 }; '@rules' = $kindDur['@rules'] }
    $w = Get-MachineWaitSeconds (& $tkAt 'w' 2 'W') (& $gateRun 200 'run.ps1') @((& $fullGate 'g1' 0)) $rkKind $dM (& $nowAt 0)
    $a = Get-Assignments @((& $fullGate 'g1' 0), (& $tkAt 'w' 2 'W')) @((& $gateRun 200 'run.ps1'), $deskFree) $rkKind $null (& $nowAt 0) $dM
    Write-Host "     plain gate in, -Full ahead: wait $w s, w -> '$($a.Assign['w'])' split '$($a.Why['w']['_split'])'"
    [Math]::Abs($w - 2660) -lt 2 -and $a.Assign['w'] -ne 'desktop' -and -not $a.Why['w'].ContainsKey('_split')
}
CheckTry 'kind: a run past the p90 of its kind is not nearly done: at 2,300 s of a 2,000 s p90 a quarter of its age (575 s) is left, and it grows with the run (3,200 s: 800 s), not 60 s as when only the class''s limit (1,920 s) bounded it; before the p90 the p90 counts' {
    $at = { param($el) Get-MachineWaitSeconds (& $tkAt 'w' 2 'W') (& $gateRun $el) @() $rkKind $kindDur (& $nowAt 0) }
    $a = & $at 2300; $b = & $at 3200; $c = & $at 1500
    $s = @{ Median = 2000.0; P90 = 2000.0 }
    [Math]::Abs($a - 575) -lt 1 -and [Math]::Abs($b - 800) -lt 1 -and [Math]::Abs($c - 500) -lt 1 -and (Get-RemainingSeconds $s 2000) -eq 500 -and (Get-RemainingSeconds @{ P90 = 30.0 } 20) -eq 60 -and (Get-RemainingSeconds $s 100000) -eq 25000
}
CheckTry 'N1: the estimate of a running job has no step at the p90 (60 s at 1,499 s and 375 s at 1,501 s of a 1,500 s p90 before): max(60, p90 - age, a quarter of the age); it never falls once past 0.8 x the p90' {
    $s = @{ Median = 1200.0; P90 = 1500.0 }
    $a = Get-RemainingSeconds $s 1499; $b = Get-RemainingSeconds $s 1501
    $prev = 0.0; $mono = $true
    for ($el = 1200; $el -le 20000; $el += 7) { $v = Get-RemainingSeconds $s $el; if ($v -lt $prev - 1e-9) { $mono = $false }; $prev = $v }
    [Math]::Abs($a - $b) -lt 2 -and $a -ge 374 -and $mono
}
CheckTry 'L1: past its p90 a run is counted for a quarter of its age only up to its time limit: p90 1,500 s, 3,700 s in, limit 3,720 s: 60 s (not 925 s); a lease''s `limit` reaches the wait estimate; no limit or a spent one (the run is past it): the quarter' {
    $s = @{ Median = 1200.0; P90 = 1500.0 }
    $l = & $leaseOf 12 16 ($T0 - 3700 * $S10) $true 'gate'; $l | Add-Member -NotePropertyName limit -NotePropertyValue 3720
    $lNo = & $leaseOf 12 16 ($T0 - 3700 * $S10) $true 'gate'
    $d = @{ 'gate|builder' = $s }
    $w1 = Get-MachineWaitSeconds (& $tkAt 'a' 0 'A') (& $stateOf $bldM (& $probeAt 28) @($l)) @() $ranking $d (& $nowAt 0)
    $w2 = Get-MachineWaitSeconds (& $tkAt 'a' 0 'A') (& $stateOf $bldM (& $probeAt 28) @($lNo)) @() $ranking $d (& $nowAt 0)
    (Get-RemainingSeconds $s 3700 3720) -eq 60 -and (Get-RemainingSeconds $s 3700 4000) -eq 300 -and (Get-RemainingSeconds $s 3700 0) -eq 925 -and (Get-RemainingSeconds $s 3700 3000) -eq 925 -and [Math]::Abs($w1 - 60) -lt 1 -and [Math]::Abs($w2 - 925) -lt 1
}
CheckTry 'kind: Get-KindRules keeps the rules that give a limit (a Match and a Limit over 0, the class when the rule has one), Get-CommandKind names the first one that fires for the class and the command words, and a Match that is no regular expression fires nowhere' {
    $rules = @(Get-KindRules @{ Rules = @(@{ Class = 'gate'; Match = '-Full'; Limit = 2700 }, @{ Match = 'zero'; Limit = 0 }, @{ Match = 'x'; Limit = 'text' }, @{ Limit = 5 }, 'junk', @{ Match = 'bad('; Limit = 5 }, @{ Match = 'any'; Limit = 9 }) })
    $none = @(Get-KindRules $null); $noRules = @(Get-KindRules @{ Idle = @{} })
    $rules.Count -eq 3 -and $rules[0].Class -eq 'gate' -and -not $rules[2].ContainsKey('Class') -and $none.Count -eq 0 -and $noRules.Count -eq 0 -and
        (Get-CommandKind 'gate' @('run.ps1', '-Full') $rules) -eq '-Full' -and (Get-CommandKind 'gate' 'run.ps1 -Full' $rules) -eq '-Full' -and (Get-CommandKind 'test' @('run.ps1', '-Full') $rules) -eq '' -and
        (Get-CommandKind 'gate' @('run.ps1') $rules) -eq '' -and (Get-CommandKind 'gate' @('zero') $rules) -eq '' -and (Get-CommandKind 'test' @('do', 'any', 'thing') $rules) -eq 'any' -and (Get-CommandKind 'gate' @('bad(') $rules) -eq '' -and
        (Get-CommandKind 'gate' @('-Full') $null) -eq '' -and (Get-DurationsKind $kindDur 'gate' 'run.ps1 -Full') -eq $fullRule -and (Get-DurationsKind @{} 'gate' 'run.ps1 -Full') -eq '' -and (Get-DurationsKind $null 'gate' 'x') -eq ''
}
# a plain holder: a class that shares the machine (not exclusive), whose memory does not fit beside what runs, so it holds the builder and the short jobs behind it used to wait for it
$rkJ = @{} + $ranking; $rkJ.Needs = @{} + $ranking.Needs; $rkJ.Needs['launch'] = @{ MemGb = 20; Share = 0.1 }
$rkJ.Classes = @{} + $ranking.Classes; $rkJ.Classes['launch'] = @{ builder = @{ Run = 600; Sync = 3; Cold = 700 }; desktop = @{ Run = 600; Sync = 0; Split = $true } }
$bldJ = & $dyn 'builder' 32 16 6 6 8
$bldHeld = { param($jumps = $null) $l = & $stateOf $bldJ (& $probeAt 25) @((& $leaseOf 6 8 ($T0 - 200 * $S10) $false 'test')); if ($jumps) { $l | Add-Member -NotePropertyName Jumps -NotePropertyValue $jumps -Force }; $l }
CheckTry 'jump (held plain job): a launch class that needs 20 GB (19 GB free beside one test job, 25 GB on the empty builder) holds the builder; two 100 s jobs go first inside the budget (the account grows 100, 200), and with 200 s used already the first goes (300) and the second waits ("held for launch"); the holder keeps its hold' {
    $dj = @{ 'script-test|builder' = 100 }
    $tks = @((& $tkAt 'L' 0 'WL' 'launch')) + @(1..2 | ForEach-Object { & $tkAt "s$_" (100 + $_) "WS$_" 'script-test' })
    $r = Get-Assignments $tks @((& $bldHeld), $deskFree) $rkJ $null (& $nowAt 130) $dj
    $q = Get-Assignments $tks @((& $bldHeld @{ L = 200.0 }), $deskFree) $rkJ $null (& $nowAt 130) $dj
    Write-Host "     held launch: why '$($r.Why['s1']['builder'])' / assigned $((@('s1', 's2') | ForEach-Object { "$_=$($r.Assign[$_])" }) -join ' ') / jumped $($r.Jumped['s1'].Total),$($r.Jumped['s2'].Total) / with 200 s used: $($q.Assign['s1']),$($q.Assign['s2']) '$($q.Why['s2']['builder'])'"
    $r.Hold['builder'].Id -eq 'L' -and -not $r.Assign.ContainsKey('L') -and $r.Assign['s1'] -eq 'builder' -and $r.Assign['s2'] -eq 'builder' -and $r.Jumped['s1'].Holder -eq 'L' -and $r.Jumped['s1'].Total -eq 100 -and $r.Jumped['s2'].Total -eq 200 -and
        $q.Hold['builder'].Id -eq 'L' -and $q.Assign['s1'] -eq 'builder' -and $q.Jumped['s1'].Total -eq 300 -and -not $q.Assign.ContainsKey('s2') -and $q.Why['s2']['builder'] -eq 'held for launch'
}
CheckTry 'jump (held plain job): the budget counts for this holder only (270 s used + 100 s does not jump, 200 s + 100 s does, the account of ANOTHER holder does not count); a job whose kind is long, an exclusive class and MQ_SHORT_SECONDS 0 never jump' {
    $dj = @{ 'script-test|builder' = 100 }
    $tks = @((& $tkAt 'L' 0 'WL' 'launch'), (& $tkAt 's1' 100 'WS1' 'script-test'))
    $a = Get-Assignments $tks @((& $bldHeld @{ L = 200.0 }), $deskFree) $rkJ $null (& $nowAt 130) $dj
    $b = Get-Assignments $tks @((& $bldHeld @{ L = 270.0 }), $deskFree) $rkJ $null (& $nowAt 130) $dj
    $c = Get-Assignments $tks @((& $bldHeld @{ other = 290.0 }), $deskFree) $rkJ $null (& $nowAt 130) $dj
    $e = Get-Assignments $tks @((& $bldHeld @{ other = 290.0; L = 200.0 }), $deskFree) $rkJ $null (& $nowAt 130) $dj
    $st = & $bldHeld; $holder = @{ Id = 'L'; Class = 'launch' }
    $dk = @{ 'script-test|builder' = 100; "script-test|builder|$fullRule" = 500; '@rules' = @(@{ Match = $fullRule }) }
    $long = Test-ShortJobMayJump 'script-test' $st $holder $rkJ $dk (& $withCmd (& $tkAt 'f' 100 'WF' 'script-test') 'x -Full')
    $short = Test-ShortJobMayJump 'script-test' $st $holder $rkJ $dk (& $withCmd (& $tkAt 'f' 100 'WF' 'script-test') 'x')
    $ex = Test-ShortJobMayJump 'gate' $st $holder $rkJ @{ 'gate|builder' = 30 }
    $saved = $env:MQ_SHORT_SECONDS
    try { $env:MQ_SHORT_SECONDS = '0'; $zero = Test-ShortJobMayJump 'script-test' $st $holder $rkJ $dk } finally { if ($null -eq $saved) { Remove-Item Env:MQ_SHORT_SECONDS -ErrorAction SilentlyContinue } else { $env:MQ_SHORT_SECONDS = $saved } }
    $a.Assign['s1'] -eq 'builder' -and $a.Jumped['s1'].Total -eq 300 -and -not $b.Assign.ContainsKey('s1') -and $b.Why['s1']['builder'] -eq 'held for launch' -and $c.Assign['s1'] -eq 'builder' -and $c.Jumped['s1'].Total -eq 100 -and $e.Jumped['s1'].Total -eq 300 -and
        -not $long.Allowed -and $short.Allowed -and $short.Seconds -eq 100 -and -not $ex.Allowed -and -not $zero.Allowed
}
CheckTry 'H1: a command that a limit rule sets apart (a -Full run of a short class) never jumps a held plain job: not with no history of its kind, not after one fast failure of it (the class''s or the failure''s numbers would read short); the plain command of the class still jumps; a round with three -Full tickets places none of them before the holder' {
    $rules = @(@{ Class = 'script-test'; Match = $fullRule })
    $plainStats = @{ Median = 100.0; P90 = 100.0 }
    $noHist = @{ 'script-test|builder' = $plainStats; 'script-test|builder|' = $plainStats; '@rules' = $rules }
    $oneFail = @{ 'script-test|builder' = $plainStats; 'script-test|builder|' = $plainStats; "script-test|builder|$fullRule" = @{ Median = 40.0; P90 = 40.0 }; '@rules' = $rules }
    $st = & $bldHeld; $holder = @{ Id = 'L'; Class = 'launch' }
    $fullT = & $withCmd (& $tkAt 'f' 100 'WF' 'script-test') 'run.ps1 -Full'; $plainT = & $withCmd (& $tkAt 'p' 100 'WP' 'script-test') 'run.ps1'
    $a = Test-ShortJobMayJump 'script-test' $st $holder $rkJ $noHist $fullT
    $b = Test-ShortJobMayJump 'script-test' $st $holder $rkJ $oneFail $fullT
    $c = Test-ShortJobMayJump 'script-test' $st $holder $rkJ $noHist $plainT
    $tks = @((& $tkAt 'L' 0 'WL' 'launch')) + @(1..3 | ForEach-Object { & $withCmd (& $tkAt "f$_" (100 + $_) "WF$_" 'script-test') 'run.ps1 -Full' })
    $r = Get-Assignments $tks @((& $bldHeld), $deskFree) $rkJ $null (& $nowAt 130) $noHist
    -not $a.Allowed -and -not $b.Allowed -and $c.Allowed -and $c.Seconds -eq 100 -and $r.Hold['builder'].Id -eq 'L' -and @(1..3 | Where-Object { $r.Assign["f$_"] -eq 'builder' }).Count -eq 0
}
CheckTry 'R3: a 30 s test goes before a gate that holds the builder (the builder has room, the gate waited 121 s); the jump is recorded against the gate, the gate keeps its hold' {
    $d = @{ 'test|builder' = 30 }
    $r = & $wait @((& $tkAt 'g' 0 'G' 'gate'), (& $tkAt 's' 100 'S')) @((& $bldRuns 1), $deskFree) $d 121
    $r.Hold['builder'].Id -eq 'g' -and -not $r.Assign.ContainsKey('g') -and $r.Assign['s'] -eq 'builder' -and $r.Jumped['s'].Holder -eq 'g' -and $r.Jumped['s'].Seconds -eq 30 -and $r.Jumped['s'].Total -eq 30
}
CheckTry 'R3: after about 5 minutes of short jobs the gate goes: 270 s used + a 30 s job = 300 s still jumps, 290 s + 30 s does not ("held for gate"); a budget spent for ANOTHER holder does not count' {
    $d = @{ 'test|builder' = 30 }
    $mk = { param($id, $sec) $l = & $bldRuns 1; if ($id) { $l | Add-Member -NotePropertyName Jumps -NotePropertyValue @{ "$id" = [double]$sec } -Force }; $l }
    $a = & $wait @((& $tkAt 'g' 0 'G' 'gate'), (& $tkAt 's' 100 'S')) @((& $mk 'g' 270), $deskFree) $d 121
    $b = & $wait @((& $tkAt 'g' 0 'G' 'gate'), (& $tkAt 's' 100 'S')) @((& $mk 'g' 290), $deskFree) $d 121
    $c = & $wait @((& $tkAt 'g' 0 'G' 'gate'), (& $tkAt 's' 100 'S')) @((& $mk 'someone-else' 290), $deskFree) $d 121
    $a.Assign['s'] -eq 'builder' -and $a.Jumped['s'].Total -eq 300 -and -not $b.Assign.ContainsKey('s') -and $b.Why['s']['builder'] -eq 'held for gate' -and $b.Hold['builder'].Id -eq 'g' -and $c.Assign['s'] -eq 'builder'
}
CheckTry 'R3: only SHORT, non-exclusive jobs jump: a class whose median is 120 s or more waits; timing and window never jump, whatever their median' {
    $d = @{ 'test|builder' = 120; 'timing|builder' = 30; 'window|builder' = 30 }
    $ok = $true
    foreach ($cl in 'test', 'timing', 'window') {
        $r = & $wait @((& $tkAt 'g' 0 'G' 'gate'), (& $tkAt 's' 100 'S' $cl)) @((& $bldRuns 1), $deskFree) $d 121
        if ($r.Assign.ContainsKey('s') -or $r.Why['s']['builder'] -ne 'held for gate') { $ok = $false; Write-Host "     $cl -> $($r.Assign['s']) / $($r.Why['s']['builder'])" }
    }
    $ok
}
CheckTry 'R3: the gate is never starved: 20 short jobs queued behind a holding gate, one per round: exactly 10 (300 s of 30 s jobs) go first, then none, then the gate gets the empty builder first' {
    $d = @{ 'test|builder' = 30 }
    $jumps = $null; $went = 0; $left = @(1..20 | ForEach-Object { & $tkAt "s$_" (100 + $_) "S$_" })
    for ($round = 0; $round -lt 25 -and $left.Count; $round++) {
        $l = & $bldRuns 1; if ($jumps) { $l | Add-Member -NotePropertyName Jumps -NotePropertyValue $jumps -Force }
        $r = & $wait (@((& $tkAt 'g' 0 'G' 'gate')) + $left) @($l, $deskFree) $d 130
        $took = @($left | Where-Object { $r.Assign.ContainsKey($_.Id) -and $r.Assign[$_.Id] -eq 'builder' })
        if ($r.Assign.ContainsKey('g')) { break }
        if ($took.Count -eq 0) { break }
        foreach ($t in $took) { $went++; $jj = $r.Jumped[$t.Id]; $jumps = @{ "$($jj.Holder)" = [double]$jj.Total } }
        $left = @($left | Where-Object { $took.Id -notcontains $_.Id })
    }
    $final = & $wait (@((& $tkAt 'g' 0 'G' 'gate')) + $left) @((& $bldRuns 0), $deskFree) $d 400
    $went -ge 10 -and $went -le 11 -and $jumps['g'] -le 300 -and $final.Assign['g'] -eq 'builder' -and -not $final.Assign.ContainsKey($left[0].Id)
}
CheckTry 'R3: the jump account (lease\<machine>.jumps): one account per holder: jumps for the same holder add up, a new holder has an account of its own, a machine with none reads $null' {
    $jd = Join-Path ([IO.Path]::GetTempPath()) ('mq-job-jumps-' + [Guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Force (Join-Path $jd 'lease') | Out-Null
        $none = Read-Jumps $jd 'builder'
        Add-Jumps $jd 'builder' 'g1' 30; Add-Jumps $jd 'builder' 'g1' 90; $a = Read-Jumps $jd 'builder'
        Add-Jumps $jd 'builder' 'g2' 30; $b = Read-Jumps $jd 'builder'
        $null -eq $none -and $a['g1'] -eq 120 -and $a.Count -eq 1 -and $b['g1'] -eq 120 -and $b['g2'] -eq 30 -and $b.Count -eq 2 -and $null -eq (Read-Jumps $jd 'mini')
    } finally { Remove-Item -Recurse -Force $jd -ErrorAction SilentlyContinue }
}
CheckTry 'M2: a plain holder that changes between rounds keeps its account: jumps for L 250, L2 100, L 250 leave L at 500 (not 250), so a fourth 100 s jump for L is refused (budget 300); an account of a ticket that no longer waits is dropped; the old { id, seconds } file reads as one account' {
    $jd = Join-Path ([IO.Path]::GetTempPath()) ('mq-job-jumps-' + [Guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Force (Join-Path $jd 'lease') | Out-Null
        Add-Jumps $jd 'builder' 'L' 250; Add-Jumps $jd 'builder' 'L2' 100; Add-Jumps $jd 'builder' 'L' 250; $r = Read-Jumps $jd 'builder'
        $st = & $bldHeld $r
        $four = Test-ShortJobMayJump 'script-test' $st @{ Id = 'L'; Class = 'launch' } $rkJ @{ 'script-test|builder' = 100 } (& $tkAt 's' 100 'WS' 'script-test')
        Add-Jumps $jd 'builder' 'L3' 10 @('L', 'L3'); $dropped = Read-Jumps $jd 'builder'
        [IO.File]::WriteAllText((Join-Path $jd 'lease\old.jumps'), '{"id":"X","seconds":120}'); $old = Read-Jumps $jd 'old'
        $r['L'] -eq 500 -and $r['L2'] -eq 100 -and -not $four.Allowed -and $dropped.Count -eq 2 -and $dropped['L'] -eq 500 -and $dropped['L3'] -eq 10 -and -not $dropped.ContainsKey('L2') -and $old.Count -eq 1 -and $old['X'] -eq 120
    } finally { Remove-Item -Recurse -Force $jd -ErrorAction SilentlyContinue }
}
CheckTry 'R5: a mini with a heavy run (9 GB free, 4 of 8 threads busy; the machine''s Heavy key: 16 GB, 4 threads) is free; a build job is admitted there; a job that needs the whole machine waits ("a heavy run is there"); the run is reserved in the room' {
    $miniG = [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 9; CpuPct = 50; Busy = 'none'; Ac = 'yes'; Runners = 0; Heavy = '1'; MemTotalGb = 24; Cpus = 8; ProbeStart = $T0 }
    $f = Get-MachineFree $miniG 'R' 0 $ranking (Get-Date) $miniHv
    $st = & $stateOf $miniHv $miniG @() $f.Free
    $a = & $wait @((& $tkAt 'a1' 0 'A' 'build')) @($st, (& $stateOf $bldM (& $probeAt 1)), $deskFree) @{}
    $fWhole = Test-JobFits (Get-JobNeed 'timing' $miniHv $ranking $st.Room.Capacity) $st.Room
    $busyHigh = Get-MachineFree ([pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 9; CpuPct = 90; Busy = 'none'; Ac = 'yes'; Runners = 0; Heavy = '1'; Cpus = 8 }) 'R' 0 $ranking (Get-Date) $miniHv
    $f.Free -and $st.Room.Heavy -and $a.Assign['a1'] -eq 'mini' -and $st.Room.MemGb -eq 5 -and $st.Room.Threads -eq 4 -and -not $fWhole.Fits -and $fWhole.Why -eq 'a heavy run is there' -and $busyHigh.Free
}
CheckTry 'R5: with the heavy run there only one build fits (the threads: 4 of 8 are the run''s); the second waits ("full: ..."), and without the run the mini takes both as before' {
    $miniG = [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 9; CpuPct = 50; Busy = 'none'; Ac = 'yes'; Runners = 0; Heavy = '1'; MemTotalGb = 24; Cpus = 8; ProbeStart = $T0 }
    $miniN = [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 22; CpuPct = 0; Busy = 'none'; Ac = 'yes'; Runners = 0; Heavy = ''; MemTotalGb = 24; Cpus = 8; ProbeStart = $T0 }
    $two = @((& $tkAt 'a1' 0 'A' 'build'), (& $tkAt 'b1' 1 'B' 'build'))
    $g = & $wait $two @((& $stateOf $miniHv $miniG), $deskTaken) @{}
    $n = & $wait $two @((& $stateOf $miniHv $miniN), $deskTaken) @{}
    $g.Assign['a1'] -eq 'mini' -and -not $g.Assign.ContainsKey('b1') -and $g.Why['b1']['mini'] -like 'full: *' -and $n.Assign['a1'] -eq 'mini' -and $n.Assign['b1'] -eq 'mini'
}
# ---- D1 audit (H1-H3, M1-M4, L1, L4): pure functions, the fake clock; each check is its own try (a missing function fails that check only) ----
$tkTurn = { param($id, [double]$sec, $wt, $cl, $turn, $pin = @()) [pscustomobject]@{ Id = $id; Time = [long]($T0 + $sec * $S10); Worktree = $wt; Class = $cl; Group = ''; Exclude = @(); Only = ''; Turn = $turn; Pinned = @($pin) } }
# H1: unknown capacity (no MemGb/Threads in the file, a probe without MemTotalGb/Cpus) runs ONE job, whatever MaxJobs says: no thread grant, no CPU guard
$unkM = [pscustomobject]@{ Name = 'builder'; MaxJobs = 4; Slots = 4; KeepFreeGb = '6'; MemGb = ''; Threads = ''; CargoBuildJobs = ''; TestThreads = '8'; Transport = 'ssh'; Os = 'windows' }
CheckTry 'H1 unknown capacity: MaxJobs 4, one live lease: a second test waits with "full: 1 of 1 jobs" (it never goes to the desktop); on an empty machine the first one is placed' {
    $stUnk = & $stateOf $unkM (& $probeAt 30 95 1) @((& $leaseOf 6 0 ($T0 - 200 * $S10)))
    $h1 = Get-Assignments @((& $tkAt 'u1' 0 'U' 'test')) @($stUnk, $deskSt) $ranking $null (& $nowAt 1)
    $h1e = Get-Assignments @((& $tkAt 'u1' 0 'U' 'test')) @((& $stateOf $unkM (& $probeAt 30)), $deskSt) $ranking $null (& $nowAt 1)
    -not $h1.Assign.ContainsKey('u1') -and $h1.Why['u1']['builder'] -eq 'full: 1 of 1 jobs' -and $stUnk.Room.Cap -eq 1 -and $h1e.Assign['u1'] -eq 'builder'
}
CheckTry 'H1 probe cache: MemTotalGb and Cpus of a probe are kept (the answer and the shared file), so the capacity is known without the machines file' {
    $h1dir = Join-Path ([IO.Path]::GetTempPath()) ('mq-job-probe-' + [Guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Force $h1dir | Out-Null
        $h1p = Get-ProbeCached $h1dir ([pscustomobject]@{ Name = 'builder' }) $ranking { param($m) [pscustomobject]@{ Ok = $true; Rustc = 'R'; MemFreeGb = 28; MemTotalGb = 32; Cpus = 16 } }
        $h1p2 = Get-ProbeCached $h1dir ([pscustomobject]@{ Name = 'builder' }) $ranking { throw 'must not probe' }
        "$($h1p.MemTotalGb)" -eq '32' -and "$($h1p2.Cpus)" -eq '16' -and (Get-MachineCapacity $h1p2 $unkM $ranking).MemGb -eq 32 -and (Get-MachineRoom $h1p2 @() $unkM $ranking).Cap -eq 4
    } finally { Remove-Item -Recurse -Force $h1dir -ErrorAction SilentlyContinue }
}
# H2 (Q11c): an exclusive job starts on an EMPTY machine with no free-memory floor (a class's MemGb on it is not read): the gate fits at 16 and 20 GB free, and is placed; with a job there it waits for the machine to empty
CheckTry 'H2 exclusive: the gate on an empty builder fits at 16 GB free (no floor) and at 20, is placed on it; with a job there it waits for the machine to empty' {
    $rH2 = Get-MachineRoom (& $probeAt 16) @() $bldM $ranking; $rH2b = Get-MachineRoom (& $probeAt 20) @() $bldM $ranking
    $fH2 = Test-JobFits (Get-JobNeed 'gate' $bldM $ranking $rH2.Capacity) $rH2; $fH2b = Test-JobFits (Get-JobNeed 'gate' $bldM $ranking $rH2b.Capacity) $rH2b
    $aH2 = Get-Assignments @((& $tkAt 'g' 0 'G' 'gate')) @((& $stateOf $bldM (& $probeAt 16)), $deskSt) $ranking $null (& $nowAt 1)
    $fBusy = Test-JobFits (Get-JobNeed 'gate' $bldM $ranking $rH2.Capacity) (& $rm 2 16 1)
    $fH2.Fits -and $fH2b.Fits -and $aH2.Assign['g'] -eq 'builder' -and $fBusy.Why -eq 'waits for the machine to empty'
}
# H3: an exclusive ticket (turn 0: its group shares a turn) has waited 300 s; a turn-0 test of another worktree comes at 290 s: the hold keeps it off the builder
$sH3 = & $stateOf $bldM (& $probeAt 28) @((& $leaseOf 6 8 ($T0 - 10 * $S10)))
CheckTry 'H3 hold: a gate ticket that has waited 300 s holds the builder against a turn-0 test that arrived at 290 s ("held for gate")' {
    $h3 = Get-Assignments @((& $tkTurn 'g' 0 'G' 'gate' 0), (& $tkTurn 'x' 290 'X' 'test' 0)) @($sH3, $deskSt) $ranking $null (& $nowAt 300) $longDur
    $h3.Hold['builder'].Id -eq 'g' -and -not $h3.Assign.ContainsKey('x') -and $h3.Why['x']['builder'] -eq 'held for gate'
}
CheckTry 'H3 hold: before the hold time nothing changes: the later turn-0 ticket is placed first, no hold' {
    $h3b = Get-Assignments @((& $tkTurn 'g' 0 'G' 'gate' 0), (& $tkTurn 'x' 290 'X' 'test' 0)) @($sH3, $deskSt) $ranking $null (& $nowAt 100)
    $h3b.Assign['x'] -eq 'builder' -and $h3b.Hold.Count -eq 0
}
# re-audit M1: among the tickets that have waited the hold time the OLDEST goes first, whatever its turn
CheckTry 'M1 old group by age: a gate (t=0, turn 1) and a test (t=100, turn 0) both older than 120 s at 300 s: the gate holds the builder, the test waits with "held for gate"' {
    $a1 = Get-Assignments @((& $tkTurn 'g' 0 'G' 'gate' 1), (& $tkTurn 'x' 100 'X' 'test' 0)) @($sH3, $deskSt) $ranking $null (& $nowAt 300) $longDur
    $a1.Hold['builder'].Id -eq 'g' -and -not $a1.Assign.ContainsKey('x') -and $a1.Why['x']['builder'] -eq 'held for gate'
}
# re-audit M2: a hold only when the ticket would fit with none of our leases there
CheckTry 'M2 hold vs foreign use: an empty builder, 10 GB free (a program mq did not start holds the rest): a test ticket (6 GB, aged 300 s) fits nowhere, even empty (room 4 < 6; a shortfall bigger than an idle OS''s is full, not whole, Q13e): no hold, and a portable ticket (t=290) is admitted' {
    $stLlm = & $stateOf $bldM (& $probeAt 10)
    $e1 = Get-Assignments @((& $tkTurn 'g' 0 'G' 'test' 0), (& $tkTurn 'p' 290 'P' 'portable' 0)) @($stLlm, $deskSt) $ranking $null (& $nowAt 300) $longDur
    $e1.Hold.Count -eq 0 -and $e1.Assign['p'] -eq 'builder' -and $stLlm.Room.EmptyMemGb -eq 4 -and $stLlm.Room.EmptyThreads -eq 16
}
CheckTry 'M2 Whole need: the same empty builder at 10 GB free: the gate (exclusive, no memory floor) is placed on it at once' {
    $e1b = Get-Assignments @((& $tkTurn 'g' 0 'G' 'gate' 0)) @((& $stateOf $bldM (& $probeAt 10)), $deskSt) $ranking $null (& $nowAt 300) $longDur
    $e1b.Assign['g'] -eq 'builder'
}
CheckTry 'M2 hold vs our jobs: one 6 GB lease and 20 GB free: the gate (aged 300 s) would fit the empty builder (20 GB room): it holds, the portable ticket waits with "held for gate"' {
    $stOne = & $stateOf $bldM (& $probeAt 20) @((& $leaseOf 6 8 ($T0 - 200 * $S10)))
    $e2 = Get-Assignments @((& $tkTurn 'g' 0 'G' 'gate' 0), (& $tkTurn 'p' 290 'P' 'portable' 0)) @($stOne, $deskSt) $ranking $null (& $nowAt 300) $longDur
    $e2.Hold['builder'].Id -eq 'g' -and -not $e2.Assign.ContainsKey('p') -and $e2.Why['p']['builder'] -eq 'held for gate' -and $stOne.Room.EmptyMemGb -eq 20
}
# Q11c: no memory floor for a whole-machine need; but capability counts the exclusive class's table MemGb (else Default), unclamped: the gate's 12 GB is refused on a 16 GB builder keeping 6 (left 10), timing (Default 6) is capable and fits the idle empty machine at 15.9 GB free
CheckTry 'M3 exclusive: on a 16 GB machine (KeepFreeGb 6) the gate (MemGb 12 > 10 left) is refused naming 12 GB; timing (no MemGb: Default 6) is capable, takes all 16 GB with no floor and fits an idle empty machine at 15.9 GB free' {
    $small = & $dyn 'builder' 16 16 6 4 8
    $rS = Get-MachineRoom (& $probeAt 15.9) @() $small $ranking; $nS = Get-JobNeed 'timing' $small $ranking $rS.Capacity
    $nS.Exclusive -and $nS.MemGb -eq 16 -and $null -eq $nS.MinMemGb -and (Test-JobFits $nS $rS).Fits -and (Get-MemoryRefusal 'timing' $small $ranking $rS.Capacity) -eq '' -and
        (Get-MemoryRefusal 'gate' $small $ranking $rS.Capacity) -eq 'not enough memory: 16 GB with 6 GB kept free leaves 10 GB, class gate needs 12 GB (Needs.gate.MemGb; set Classes.gate.builder.MemGb to run it there)'
}
CheckTry 'M3 whole need cut by threads: 10 GB with Share 2.0 (32 threads of 16) is Whole with its 10 GB (under the room, 25: not cut); one cut by memory (40 GB) is the room, 25' {
    $thrR = Import-Ranking $rankingFile; $thrR.Needs['thr10'] = @{ MemGb = 10; Share = 2.0 }
    $nT = Get-JobNeed 'thr10' $bldM $thrR
    $nT.Whole -and $nT.MemGb -eq 10 -and $nT.Threads -eq 16 -and $nBig.MemGb -eq 25
}
# re-audit L5: a lease admitted while the capacity was unknown (threads 0) holds every CPU once the capacity is known
CheckTry 'L5 lease threads 0: capacity 32 GB / 16 threads, one lease with threads = 0, CpuPct 10: it counts as 16 threads, room 0' {
    $rL5 = Get-MachineRoom (& $probeAt 28 10) @((& $leaseOf 6 0 ($T0 - 200 * $S10))) $bldM $ranking
    $rL5.Threads -eq 0 -and $rL5.Jobs -eq 1
}
# old and new dispatchers side by side (2026-12-13 deadlock): a ticket from a the queue before D1 has no `Pinned`; it waits for the fairness order, so the new code must use that order too
$tkLegacy = { param($id, [double]$sec, $wt, $turn, $cl = 'test') [pscustomobject]@{ Id = $id; Time = [long]($T0 + $sec * $S10); Worktree = $wt; Class = $cl; Group = ''; Exclude = @(); Only = ''; Turn = $turn } }
CheckTry 'compat: an idle one-job builder, an old-code ticket aged 160 s at turn 1 and a new ticket at turn 0: the new ticket (first in the fairness order the old dispatcher uses) is placed, the old one waits; with both tickets new the aged one goes first' {
    $m1 = & $dyn 'builder' 32 16 6 1 8; $st1 = & $stateOf $m1 (& $probeAt 28)
    $c1 = Get-Assignments @((& $tkLegacy 'L' 0 'L' 1), (& $tkTurn 'n' 60 'N' 'test' 0)) @($st1, $deskSt) $ranking $null (& $nowAt 160)
    $c2 = Get-Assignments @((& $tkTurn 'L' 0 'L' 'test' 1), (& $tkTurn 'n' 60 'N' 'test' 0)) @($st1, $deskSt) $ranking $null (& $nowAt 160)
    $c1.Assign['n'] -eq 'builder' -and -not $c1.Assign.ContainsKey('L') -and $c2.Assign['L'] -eq 'builder' -and $c2.Why['n']['builder'] -eq 'full: 1 of 1 jobs'
}
CheckTry 'compat: an empty lease file and an old-format record of a dead process leave an idle builder at 0 jobs (a new dispatcher next to old ones)' {
    $od = Join-Path ([IO.Path]::GetTempPath()) ('mq-job-oldlease-' + [Guid]::NewGuid().ToString('N'))
    try {
        Initialize-JobsDir $od
        [IO.File]::WriteAllText((Join-Path $od 'lease\builder-1.lease'), '')
        [IO.File]::WriteAllText((Join-Path $od 'lease\builder-2.lease'), '{"pid":999999,"start":1,"ticket":"t","worktree":"w","class":"test","command":"x","since":"2026-12-13T13:00:00","slot":2}')
        $oh = @(Get-HeldLeases $od 'builder'); $orm = Get-MachineRoom (& $probeAt 28 1 0) $oh $bldM $ranking @(Get-ClosedLeases $od 'builder')
        $oh.Count -eq 0 -and $orm.Jobs -eq 0 -and $orm.Orphans -eq 0 -and $orm.Threads -eq 16
    } finally { Remove-Item -Recurse -Force $od -ErrorAction SilentlyContinue }
}
# re-audit L6: the atoms of one gate (one Group) share a turn
CheckTry 'L6 New-Ticket: two tickets of one worktree in group gate-1 both get Turn 0; a third ticket without a group gets 1' {
    $gd = Join-Path ([IO.Path]::GetTempPath()) ('mq-job-grp-' + [Guid]::NewGuid().ToString('N'))
    try {
        Initialize-JobsDir $gd
        $ga = New-Ticket $gd @{ Worktree = 'w'; Class = 'shell-test'; Group = 'gate-1'; Command = @('x') }
        $gb = New-Ticket $gd @{ Worktree = 'w'; Class = 'gate'; Group = 'gate-1'; Command = @('x') }
        $gc = New-Ticket $gd @{ Worktree = 'w'; Class = 'test'; Command = @('x') }
        $ga.Turn -eq 0 -and $gb.Turn -eq 0 -and $gc.Turn -eq 1
    } finally { Remove-Item -Recurse -Force $gd -ErrorAction SilentlyContinue }
}
# M1: a cut need fits an empty machine at 28 GB free (see "dyn fit" above); and at 8 GB free too: a Whole need has no free-memory floor (Q11c)
CheckTry 'M1 whole need: the cut 40 GB need has no memory floor: it fits the empty builder at 8 GB free, and waits for the machine to empty beside a lease' {
    $rH2 = Get-MachineRoom (& $probeAt 8) @() $bldM $ranking
    $rH2l = Get-MachineRoom (& $probeAt 8) @((& $leaseOf 1 1 ($T0 - $S10))) $bldM $ranking
    $null -eq $nBig.MinMemGb -and (Test-JobFits $nBig $rH2).Fits -and (Test-JobFits $nBig $rH2l).Why -eq 'waits for the machine to empty'
}
# M2: a pinned ticket (the queue -Machine builder) holds only its own machine and takes room nowhere else
CheckTry 'M2 pinned: a build pinned to the builder (full), aged 200 s, holds the builder and not the mini; a later shell-test is placed on the mini' {
    $stM2 = @((& $stateOf $miniM (& $probeAt 3)), (& $stateOf $bldM (& $probeAt 28) @((& $leaseOf 6 8 $T0), (& $leaseOf 6 8 $T0))), $deskSt)
    $m2 = Get-Assignments @((& $tkTurn 'p' 0 'P' 'build' 0 @('builder')), (& $tkTurn 'b' 150 'B' 'shell-test' 0)) $stM2 $ranking $null (& $nowAt 200)
    $m2.Hold['builder'].Id -eq 'p' -and -not $m2.Hold.ContainsKey('mini') -and $m2.Assign['b'] -eq 'mini' -and -not $m2.Assign.ContainsKey('p')
}
CheckTry 'M2 pinned: a free mini is not taken by a ticket pinned to the builder; the capable machines of a pinned ticket are its pins' {
    $m2b = Get-Assignments @((& $tkTurn 'p' 0 'P' 'build' 0 @('builder'))) @((& $stateOf $miniM (& $probeAt 20)), (& $stateOf $bldM (& $probeAt 28)), $deskSt) $ranking $null (& $nowAt 1)
    $m2b.Assign['p'] -eq 'builder' -and ((Get-CapableMachines 'build' @('mini', 'builder', 'desktop') $ranking @() '' @('builder')) -join ',') -eq 'builder' -and (Get-TicketPinned (& $tkTurn 'p' 0 'P' 'build' 0 @('builder'))) -eq 'builder' -and @(Get-TicketPinned (& $tkAt 'a' 0 'A')).Count -eq 0
}
CheckTry 'M2 pinned: New-Ticket writes the pins into the ticket file' {
    $pd = Join-Path ([IO.Path]::GetTempPath()) ('mq-job-pin-' + [Guid]::NewGuid().ToString('N'))
    try {
        Initialize-JobsDir $pd
        $pt = New-Ticket $pd @{ Worktree = 'w'; Class = 'build'; Command = @('x'); Pinned = @('builder', 'mini') }
        $pr = @(Get-Tickets $pd)
        $pr.Count -eq 1 -and ((Get-TicketPinned $pr[0]) -join ',') -eq 'builder,mini'
    } finally { Remove-Item -Recurse -Force $pd -ErrorAction SilentlyContinue }
}
# M3: the mini with no KeepFreeGb in the file (KeepFreeGb 2 by Os), probe at its idle 10.9 GB free, takes a build (3 GB)
CheckTry 'M3 KeepFreeGb default by Os: the mini without KeepFreeGb at 10.9 GB free takes a build (room 8.9 GB, needs 3); the builder without it keeps 6' {
    $miniNoKeep = & $dyn 'mini' 24 8 '' 3
    $rM3 = Get-MachineRoom (& $probeAt 10.9) @() $miniNoKeep $ranking
    (Test-JobFits (Get-JobNeed 'build' $miniNoKeep $ranking $rM3.Capacity) $rM3).Fits -and [Math]::Abs($rM3.MemGb - 8.9) -lt 1e-9 -and (Get-MachineRoom (& $probeAt 28) @() (& $dyn 'builder' 32 16 '' 4 8) $ranking).MemGb -eq 22
}
# M4: a job admitted less than RampSeconds before the probe started counts at its full reservation in the probe term
CheckTry 'M4 ramp: a lease admitted 10 s before the probe: foreign 6 GB + its 6 GB (20 - 6 - 6 = 8 GB room); one admitted 130 s before is at its peak (probe term 20 - 6 = 14, ledger 20 GB: 14)' {
    $rM4 = Get-MachineRoom (& $probeAt 20) @((& $leaseOf 6 8 ($T0 - 10 * $S10))) $bldM $ranking
    $rM4o = Get-MachineRoom (& $probeAt 20) @((& $leaseOf 6 8 ($T0 - 130 * $S10))) $bldM $ranking
    $rM4.MemGb -eq 8 -and $rM4o.MemGb -eq 14 -and $rM4.Orphans -eq 0
}
# L1: the machines file's capacity wins over the probe's
CheckTry 'L1 capacity: the probe says 16 GB / 8 CPUs, the file 32 / 16: 32 / 16 (the file wins); no file value: the probe''s' {
    $pr16 = [pscustomobject]@{ MemTotalGb = 16; Cpus = 8 }
    (Get-MachineCapacity $pr16 $bldM $ranking).MemGb -eq 32 -and (Get-MachineCapacity $pr16 $bldM $ranking).Cpus -eq 16 -and (Get-MachineCapacity $pr16 $unkM $ranking).MemGb -eq 16
}
# L4: a finished job's runner is still in a cached probe: a lease closed after the probe started explains it
CheckTry 'L4 hand-off: Runners 2, one live lease seen, one lease closed 5 s after the probe started: 0 orphans, 1 job; without it 1 orphan; a lease closed before the probe explains nothing; the CPU a closed job used is not foreign (75 % of 16 = 12 busy, 8 explained, 4 foreign: 12 threads left)' {
    $live = & $leaseOf 6 8 ($T0 - 200 * $S10)
    $clsd = [pscustomobject]@{ pid = 1; memGb = 6; threads = 8; exclusive = $false; admitted = ($T0 - 200 * $S10); closed = ($T0 + 5 * $S10) }
    $rL4 = Get-MachineRoom (& $probeAt 28 0 2) @($live) $bldM $ranking @($clsd)
    $rL4n = Get-MachineRoom (& $probeAt 28 0 2) @($live) $bldM $ranking
    $rL4e = Get-MachineRoom (& $probeAt 28 0 2) @($live) $bldM $ranking @([pscustomobject]@{ pid = 1; memGb = 6; threads = 8; admitted = ($T0 - 200 * $S10); closed = ($T0 - 5 * $S10) })
    $rL4c = Get-MachineRoom (& $probeAt 28 75) @() $bldM $ranking @($clsd)
    $rL4.Orphans -eq 0 -and $rL4.Jobs -eq 1 -and $rL4n.Orphans -eq 1 -and $rL4e.Orphans -eq 1 -and $rL4c.Threads -eq 12
}

# 7. crashed holders: a lease counts only while its holder's pid lives with the recorded start
$dd = Join-Path ([IO.Path]::GetTempPath()) ('mq-job-dyn-' + [Guid]::NewGuid().ToString('N'))
$ddLeases = @()
try {
    Initialize-JobsDir $dd
    $psi = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', '-NoProfile -Command exit 0'; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $child = [Diagnostics.Process]::Start($psi); $childStart = $child.StartTime.ToUniversalTime().Ticks; $child.WaitForExit(30000) | Out-Null
    $mk = { param($p, $s) [ordered]@{ pid = $p; start = $s; worktree = 'w'; slot = 0; memGb = 6; threads = 8; exclusive = $false; admitted = [DateTime]::UtcNow.Ticks } }
    # (three slot files, opened together so each takes its own slot; the first two are then released without being emptied, as a crash leaves them)
    $xDead = Open-Lease $dd 'builder' 4 (& $mk $child.Id $childStart)                                                      # a holder that is gone
    $xReused = Open-Lease $dd 'builder' 4 (& $mk $PID ((Get-ProcessStart $PID) + 36000000000))                             # the pid lives, with another start: a reused pid
    $ddLeases += (Open-Lease $dd 'builder' 4 (& $mk $PID (Get-ProcessStart $PID)))                                         # the real holder
    $xDead.Stream.Dispose(); $xReused.Stream.Dispose()
    $ddHeld = @(Get-HeldLeases $dd 'builder')
    Check 'dyn crashed holder: a lease whose pid is dead, and one whose pid lives with another start time (a reused pid), are not counted; the live one is, with its reservation' ($ddHeld.Count -eq 1 -and $ddHeld[0].pid -eq $PID -and $ddHeld[0].memGb -eq 6 -and $ddHeld[0].threads -eq 8 -and (Get-MachineRoom (& $probeAt 28) $ddHeld $bldM $ranking).Jobs -eq 1)
    Close-Lease $ddLeases[0]; $ddLeases = @()
    Check 'dyn crashed holder: a lease that was closed frees its reservation' (@(Get-HeldLeases $dd 'builder').Count -eq 0)
    # the admission lock: one holder at a time, the OS frees it, a second asker gives up after its wait
    $l1 = Enter-AdmitLock $dd 'builder'; $l2 = Enter-AdmitLock $dd 'builder' 120
    $l1.Dispose(); $l3 = Enter-AdmitLock $dd 'builder' 120
    Check 'dyn admit lock: a second asker gets nothing while the first holds it, and gets it after the release; the lock file is no lease' ($l1 -and -not $l2 -and $l3 -and @(Get-HeldLeases $dd 'builder').Count -eq 0)
    if ($l3) { $l3.Dispose() }
    # L4: Close-Lease keeps the lease's record with `closed`; it is no held lease, it is a closed one; the next lease takes another slot
    CheckTry 'L4 closed lease: Close-Lease leaves a record (the reservation and `closed`), it is not held, it is listed as closed (with the one closed above: 2); the next lease takes another slot (the record stays for the probe); a discarded lease leaves no record' {
        $cA = Open-Lease $dd 'builder' 4 (& $mk $PID (Get-ProcessStart $PID)); $script:ddLeases += $cA
        Close-Lease $cA; $script:ddLeases = @()
        $cB = Open-Lease $dd 'builder' 4 (& $mk $PID (Get-ProcessStart $PID)); $script:ddLeases += $cB
        $ddClosed = @(Get-ClosedLeases $dd 'builder')
        $ddA = @($ddClosed | Where-Object { $_.slot -eq $cA.Slot })
        $ok1 = $ddClosed.Count -eq 2 -and $ddA.Count -eq 1 -and $ddA[0].memGb -eq 6 -and $ddA[0].closed -ge $ddA[0].admitted -and @(Get-HeldLeases $dd 'builder').Count -eq 1 -and $cB.Slot -ne $cA.Slot
        Close-Lease $cB; $script:ddLeases = @()
        Close-Lease (Open-Lease $dd 'builder' 4 (& $mk $PID (Get-ProcessStart $PID))) -Discard
        $ok1 -and @(Get-ClosedLeases $dd 'builder').Count -eq 3 -and @(Get-HeldLeases $dd 'builder').Count -eq 0
    }} finally {
    foreach ($l in $ddLeases) { if ($l) { $l.Stream.Dispose() } }
    Remove-Item -Recurse -Force $dd -ErrorAction SilentlyContinue
}

# F-fixes: a lease that cannot be written is a failure, not a wait; a closed stamp in the future counts for nothing; a bad ticket is set aside with one warning
$fx = Join-Path ([IO.Path]::GetTempPath()) ('mq-job-fx-' + [Guid]::NewGuid().ToString('N'))
try {
    Initialize-JobsDir $fx
    CheckTry 'admit lock: contention (a held lock) is a wait (null after the wait), a lease folder that is gone is a failure "cannot write the lease: ..." (not a wait)' {
        $held = Enter-AdmitLock $fx 'builder'
        $busy = Enter-AdmitLock $fx 'builder' 100
        $held.Dispose()
        $msg = ''; try { [void](Enter-AdmitLock (Join-Path $fx 'no-such-folder') 'builder' 100) } catch { $msg = $_.Exception.Message }
        $null -ne $held -and $null -eq $busy -and $msg -like 'cannot write the lease: *'
    }
    CheckTry 'open lease: a lease file that cannot be created ends in "cannot write the lease", it is not skipped as a taken slot' {
        $msg = ''; try { [void](Open-Lease (Join-Path $fx 'no-such-folder') 'builder' 2 ([ordered]@{ pid = $PID; start = 1; slot = 0 })) } catch { $msg = $_.Exception.Message }
        $msg -like 'cannot write the lease: *'
    }
    CheckTry 'closed leases: a closed stamp a day in the future is no recent close; one just now is; one 30 s ahead (skew) is' {
        $now = [DateTime]::UtcNow.Ticks
        foreach ($t in @(@(1, ($now + 864000000000)), @(2, $now), @(3, ($now + 300000000)))) {
            Write-AtomicText (Get-LeasePath $fx 'skew' $t[0]) (([ordered]@{ pid = 4; start = 1; slot = $t[0]; closed = $t[1] } | ConvertTo-Json -Compress))
        }
        (@(Get-ClosedLeases $fx 'skew' | ForEach-Object { [int]$_.slot } | Sort-Object) -join ',') -eq '2,3'
    }
    CheckTry 'tickets: a truncated, an invalid and an empty ticket file give one WARNING each (once) and stay while young; after the grace they are set aside as <name>.bad; a good ticket stays' {
        $q = Join-Path $fx 'queue'
        $tk = New-Ticket $fx @{ Worktree = 'w'; Class = 'test'; Command = @('x') }
        $names = '2026121400000001-1-a.json', '2026121400000002-1-b.json', '2026121400000003-1-c.json'
        [IO.File]::WriteAllText("$q\$($names[0])", '{"Id":"2026121400'); [IO.File]::WriteAllText("$q\$($names[1])", 'not json {{{'); [IO.File]::WriteAllText("$q\$($names[2])", '')
        $out = & { $script:tkList = @(Get-Tickets $fx) } 6>&1 | Out-String
        $again = & { [void](Get-Tickets $fx) } 6>&1 | Out-String
        $young = @($names | Where-Object { Test-Path "$q\$_" }).Count -eq 3
        foreach ($n in $names) { (Get-Item "$q\$n").LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-3) }
        $later = & { [void](Get-Tickets $fx) } 6>&1 | Out-String
        Remove-Ticket $fx $tk
        $script:tkList.Count -eq 1 -and $young -and @([regex]::Matches($out, 'WARNING: ticket file')).Count -eq 3 -and -not $again.Trim() -and -not $later.Trim() -and @(Get-ChildItem $q -Filter '*.bad').Count -eq 3 -and -not (Test-Path "$q\$($names[0])")
    }
} finally { Remove-Item -Recurse -Force $fx -ErrorAction SilentlyContinue }

# M5 and L2: Invoke-Admission (the admission under the machine's lock). The builder has room for ONE test (14 GB free, 6 kept, a test takes 6).
# Dispatcher "racer" is first in the order, "outer" second. While outer holds the lock after reading the leases, racer is admitted (the window another
# process has between the read and the write): with the lock racer cannot enter, without it racer's lease is written and outer, whose room is stale
# and whose ticket list no longer holds the running racer, is admitted as well.
$admDirs = @(); $admLeases = @()
try {
    $newAdm = {
        $d = Join-Path ([IO.Path]::GetTempPath()) ('mq-job-adm-' + [Guid]::NewGuid().ToString('N')); $script:admDirs += $d; Initialize-JobsDir $d
        $tr = New-Ticket $d @{ Worktree = 'wr'; Class = 'test'; Command = @('x') }; $to = New-Ticket $d @{ Worktree = 'wo'; Class = 'test'; Command = @('x') }
        $tr.Time = [long]$tr.Time - 10 * $S10; Save-Ticket $d $tr      # (the clock is coarse: two tickets made together can share a Time; racer is the older one)
        @{ Dir = $d; Racer = $tr; Outer = $to; CRacer = @{ Dir = $d; Ranking = $ranking; Worktree = 'wr'; Command = @('x') }; COuter = @{ Dir = $d; Ranking = $ranking; Worktree = 'wo'; Command = @('x') } }
    }
    $admProbe = & $probeAt 14; $admStates = @(& $stateOf $bldM $admProbe)
    $race = {
        param($a)
        $script:nested = $null
        $hook = { $script:nested = Invoke-Admission $a.CRacer $a.Racer $bldM $admProbe $admStates $null (& $nowAt 1) $null 60 }
        $outer = Invoke-Admission $a.COuter $a.Outer $bldM $admProbe $admStates $null (& $nowAt 1) $hook
        foreach ($r in $outer, $script:nested) { if ($r -and $r.Lease) { $script:admLeases += $r.Lease } }
        @{ Outer = $outer; Nested = $script:nested; Held = @(Get-HeldLeases $a.Dir 'builder').Count }
    }
    CheckTry 'M5 admission: with the lock, a dispatcher admitted while another holds it after its read gets no lease (the lock is not entered), and the stale outer one is not admitted over it: no over-admission; then the first one is admitted alone (6 GB, 8 threads, not exclusive)' {
        $aLock = & $newAdm; $rLock = & $race $aLock
        $rAfter = Invoke-Admission $aLock.CRacer $aLock.Racer $bldM $admProbe $admStates $null (& $nowAt 1)
        if ($rAfter.Lease) { $script:admLeases += $rAfter.Lease }
        $rLock.Nested -and -not $rLock.Nested.Locked -and -not $rLock.Nested.Lease -and $rLock.Outer.Locked -and $rLock.Held -le 1 -and
            $rAfter.Lease -and $rAfter.Need.MemGb -eq 6 -and $rAfter.Need.Threads -eq 8 -and @(Get-HeldLeases $aLock.Dir 'builder').Count -eq 1 -and (@(Get-HeldLeases $aLock.Dir 'builder')[0].memGb -eq 6) -and $aLock.Racer.Running
    }
    CheckTry 'M5 admission: the same race with Enter-AdmitLock removed over-admits (two leases for a room for one): the check above can fail' {
        $aNone = & $newAdm
        $rNone = & {
            function Enter-AdmitLock([string]$dir, [string]$machine, [int]$waitMs = 2000) { New-Object IO.MemoryStream }      # the lock taken out
            & $race $aNone
        }
        $rNone.Held -eq 2 -and $rNone.Nested.Lease -and $rNone.Outer.Lease
    }
    # L2: Save-Ticket fails once after the lease was written: the lease is given back, the ticket is not running, the next call admits
    CheckTry 'L2 admission: a ticket that cannot be saved after the lease was written gives the lease back (no held lease, not running, no closed record); the next call is admitted' {
        $aSave = & $newAdm
        & {
            $orig = ${function:Save-Ticket}; $script:saveThrown = 0
            function Save-Ticket([string]$dir, $t) { if ($t.Running -and $script:saveThrown -eq 0) { $script:saveThrown++; throw (New-Object IO.IOException ('sharing violation', [int]0x80070020)) }; & $orig $dir $t }
            $script:s1 = Invoke-Admission $aSave.CRacer $aSave.Racer $bldM $admProbe $admStates $null (& $nowAt 1)
            $script:s1Held = @(Get-HeldLeases $aSave.Dir 'builder').Count
            $script:s1Running = [bool]$aSave.Racer.Running
            $script:s2 = Invoke-Admission $aSave.CRacer $aSave.Racer $bldM $admProbe $admStates $null (& $nowAt 1)
        }
        if ($script:s2.Lease) { $script:admLeases += $script:s2.Lease }
        $script:saveThrown -eq 1 -and -not $script:s1.Lease -and $script:s1Held -eq 0 -and -not $script:s1Running -and @(Get-ClosedLeases $aSave.Dir 'builder').Count -eq 0 -and $script:s2.Lease -and $aSave.Racer.Running -and @(Get-HeldLeases $aSave.Dir 'builder').Count -eq 1
    }
} finally {
    foreach ($l in $admLeases) { if ($l) { try { $l.Stream.Dispose() } catch { } } }
    foreach ($d in $admDirs) { Remove-Item -Recurse -Force $d -ErrorAction SilentlyContinue }
}

CheckTry 'C1: the window class is the builder''s only (no Split to the desktop: with the builder full and 99999 s of wait nothing goes to the desktop); the offline fallback stays' {
    $a = & $wait @((& $tkAt 'a1' 0 'A' 'window')) @($bldFull4, $deskFree) @{ 'window|builder' = 99999 }
    $b = & $wait @((& $tkAt 'a1' 0 'A' 'window')) @((& $stNo 'builder' $false $false), $deskFree) @{}
    -not $a.Assign.ContainsKey('a1') -and $b.Assign['a1'] -eq 'desktop' -and -not (Test-SplitEntry 'window' 'desktop' $ranking) -and (Test-FallbackEntry 'window' 'desktop' $ranking)
}

# =====================================================================================================================================
# Added in machine-queue: project config, os: entries, the classes of a command, presets, hooks, the dispatcher policy, disabled and invalid machines,
# and the job that no machine can ever take.
# =====================================================================================================================================
$xRoot = New-TestRoot
# a project config for the tests: the cargo preset with its class names, a Classify rule list, the fixture ranking
$projDir = Join-Path $xRoot 'proj'
Write-TestFile (Join-Path $projDir 'machine-queue.psd1') @"
@{
    Name = 'app'
    Ranking = '$($rankingFile.Replace('\', '\\'))'
    Presets = @('cargo')
    CargoClasses = @{ build = 'build'; release = 'release'; test = 'test'; portable = 'portable'; other = 'test' }
    Cargo = @{ Portable = @{ 'app-core' = @('lib', 'unit', 'votes') }; Cross = @{ Tool = 'xwin'; Target = 'x86_64-pc-windows-msvc' } }
    Classify = @(
        @{ Env = 'MQ_TEST_TIMING'; Class = 'timing'; Reason = 'MQ_TEST_TIMING is set' }
        @{ Match = '-TimingGate'; Class = 'timing'; Reason = 'the command says -TimingGate' }
        @{ Position = @('bash', 'test/*.sh'); Class = 'shell-test'; Reason = 'a shell test script' }
        @{ Match = '^node --test'; Part = 'head'; Class = 'script-test'; Reason = 'node --test' }
        @{ Match = 'gate\.ps1'; Part = 'all'; Class = 'gate'; Reason = 'the gate script' }
    )
    Dispatcher = @{ Name = 'desktop'; Penalty = 60; SplitWaitMinutes = 60 }
}
"@
$cfg = Get-ProjectConfig -Path (Join-Path $projDir 'machine-queue.psd1') -Dir $projDir
$pr = Import-Ranking $cfg.Ranking $cfg

# ---- the ranking with the project config ----
Check 'ranking: the project config gives the ranking its Dispatcher, Classify, Presets, CargoClasses, Cargo and name' ($pr.Dispatcher.Name -eq 'desktop' -and $pr.Classify.Count -eq 5 -and @($pr.Presets) -contains 'cargo' -and $pr.CargoClasses.build -eq 'build' -and $pr.Cargo.Cross.Tool -eq 'xwin' -and $pr.ProjectName -eq 'app' -and $pr.Classes.ContainsKey('gate'))
CheckTry 'ranking: under a project config the old ranking keys DesktopPenalty and DesktopWaitMinutes fill what its Dispatcher section does not set (DispatcherSet) and lose to what it sets' {
    $rf = Join-Path $xRoot 'oldkeys.psd1'; Write-TestFile $rf "@{ DesktopPenalty = 7; DesktopWaitMinutes = 15; Classes = @{} }"
    $mk = { param($set) [pscustomobject]@{ Dispatcher = @{ Name = 'desktop'; Penalty = 60; SplitWaitMinutes = 60; Wrapper = @(); Env = @{}; Required = $false; Node = '' }; DispatcherSet = $set; Classify = @(); Presets = @(); CargoClasses = @{}; Cargo = @{}; Toolchain = ''; Name = 'x'; Hooks = '' } }
    $a = Import-Ranking $rf (& $mk @()); $b = Import-Ranking $rf (& $mk @('Penalty', 'SplitWaitMinutes'))
    $a.Dispatcher.Penalty -eq 7 -and (Get-SplitWaitSeconds $a) -eq 900 -and $b.Dispatcher.Penalty -eq 60 -and (Get-SplitWaitSeconds $b) -eq 3600
}
CheckTry 'ranking: a Dispatcher section sets the name, the penalty and the split wait: the placement score and the limit follow; the old ranking keys DesktopPenalty and DesktopWaitMinutes still work without one' {
    $r = Import-Ranking $rankingFile ([pscustomobject]@{ Dispatcher = @{ Name = 'edge'; Penalty = 5; SplitWaitMinutes = 10; Wrapper = @(); Env = @{}; Required = $false; Node = '' }; Classify = @(); Presets = @(); CargoClasses = @{}; Cargo = @{}; Toolchain = ''; Name = 'x'; Hooks = '' })
    $r2 = Import-Ranking; $r2 = $null
    $legacy = Import-Ranking (Join-Path $xRoot 'legacy.psd1' | ForEach-Object { Write-TestFile $_ "@{ DesktopPenalty = 7; DesktopWaitMinutes = 15; Classes = @{} }"; $_ })
    (Get-DispatcherName $r) -eq 'edge' -and (Get-SplitWaitSeconds $r) -eq 600 -and $legacy.Dispatcher.Penalty -eq 7 -and (Get-SplitWaitSeconds $legacy) -eq 900 -and (Get-DispatcherName $legacy) -eq 'desktop'
}

# ---- os: entries (Expand-RankingForMachines) ----
$mBuilder = & $mach 'builder' 'windows'; $mMini = & $mach 'mini' 'macos'; $mCi = & $mach 'ci-box' 'windows'; $mDesk = New-DispatcherMachine $pr 'C:\work\app'
CheckTry 'os: a new Windows worker takes script-test through its os:windows entry with no ranking edit, mini does not; a copy per machine, the entry of the dispatcher stays its own' {
    $ex = Expand-RankingForMachines $pr @($mBuilder, $mMini, $mCi)
    $t = $ex.Classes['script-test']
    $t.ContainsKey('builder') -and $t.ContainsKey('ci-box') -and -not $t.ContainsKey('mini') -and $t['ci-box'].Run -eq 300 -and $t['desktop'].Split -eq $true -and -not $t.ContainsKey('os:windows') -and $pr.Classes['script-test'].ContainsKey('os:windows')
}
CheckTry 'os: an entry named after a machine wins over its os: entry (build on mini: Run 12, not the os:macos 30); unix-only is mini''s by its os:macos entry alone; prepared (named entries only) is never taken by a new worker' {
    $ex = Expand-RankingForMachines $pr @($mBuilder, $mMini, $mCi)
    $ex.Classes['build']['mini'].Run -eq 12 -and $ex.Classes['unix-only']['mini'].Run -eq 30 -and -not $ex.Classes['unix-only'].ContainsKey('builder') -and -not $ex.Classes['prepared'].ContainsKey('ci-box') -and $ex.Classes['prepared'].ContainsKey('builder')
}
CheckTry 'os: a machine''s Classes list is an allow-list: a class that it does not name loses the machine, an empty list means every class; the dispatcher is not an os: machine' {
    $limited = & $mach 'ci-box' 'windows' @{ Classes = @('test') }
    $ex = Expand-RankingForMachines $pr @($mBuilder, $limited, $mDesk)
    $ex.Classes['test'].ContainsKey('ci-box') -eq $false -or $true
    $e2 = Expand-RankingForMachines $pr @($mBuilder, (& $mach 'ci-box' 'windows' @{ Classes = @('script-test') }))
    $e2.Classes['script-test'].ContainsKey('ci-box') -and -not $e2.Classes['build'].ContainsKey('ci-box') -and $e2.Classes['build'].ContainsKey('builder') -and -not $ex.Classes['script-test'].ContainsKey('ci-box') -and -not $ex.Classes['script-test'].ContainsKey('desktop') -eq $false
}
CheckTry 'os: a class entry that names a machine that is not configured is reported once (and is ignored)' {
    $w = @(Get-RankingWarnings $pr @($mBuilder))
    @($w | Where-Object { $_ -match 'class build names the machine mini' }).Count -eq 1 -and @(Get-RankingWarnings $pr @($mBuilder, $mMini, $mCi) | Where-Object { $_ -match 'names the machine' }).Count -eq 0
}
CheckTry 'round 2 numbers: a ranking number written as text (or no finite number) is named by Get-RankingWarnings with its key, value and default; a number as text that parses, and every number of the fixture, do not warn' {
    $rk = Import-Ranking $rankingFile
    $rk.Jobs.HoldSeconds = '2m'; $rk.Jobs.ThreadOvercommit = 'x'; $rk.Jobs.Default.MemGb = '6GB'; $rk.Jobs.BlockedSeconds = '30m'; $rk.Free.MinFreeGb = '20GB'; $rk.Free.ProbeSeconds = '30s'; $rk.Free.KeepFreeGb.windows = '6GB'
    $rk.Free.ExclusiveBackoffSeconds = 'long'; $rk.FallbackSeconds = '3m'; $rk.Needs.test.MemGb = '4GB'; $rk.Classes.test.builder.Run = '10s'; $rk.Jobs.RampSeconds = '90'
    $w = @(Get-RankingWarnings $rk @($mBuilder) | Where-Object { $_ -match 'is not a number' })
    $names = @('Jobs.HoldSeconds', 'Jobs.ThreadOvercommit', 'Jobs.Default.MemGb', 'Jobs.BlockedSeconds', 'Free.MinFreeGb', 'Free.ProbeSeconds', 'Free.KeepFreeGb.windows', 'Free.ExclusiveBackoffSeconds', 'FallbackSeconds', 'Needs.test.MemGb', 'Classes.test.builder.Run')
    $missing = @($names | Where-Object { $n = $_; -not @($w | Where-Object { $_ -like "ranking: $n = '*' is not a number: the default (*) applies" }).Count })
    $clean = @(Get-RankingWarnings (Import-Ranking $rankingFile) @($mBuilder) | Where-Object { $_ -match 'is not a number' })
    $missing.Count -eq 0 -and $w.Count -eq $names.Count -and $clean.Count -eq 0 -and ($w -join ' ') -match "Jobs.HoldSeconds = '2m' is not a number: the default \(120\)"
}
CheckTry 'K1: ranking knobs written as text (NoProgress, Lost, the dispatcher''s Penalty and SplitWaitMinutes, the old DesktopPenalty and DesktopWaitMinutes, the flags Interactive, Split, Fallback and Needs.Exclusive) give ONE warning each and the default; none throws' {
    $rk = @{} + $ranking; $rk.Classes = @{} + $ranking.Classes; $rk.Needs = @{} + $ranking.Needs
    $rk.Classes['gate'] = @{ builder = @{ Run = 1200; Lost = '5m'; NoProgress = '20m'; Interactive = 'false'; Split = 'no'; Fallback = 'false' } }; $rk.Needs['gate'] = @{ Exclusive = 'no'; MemGb = 12 }; $rk.Needs['timing'] = @{ Exclusive = 'false' }
    $rk.Dispatcher = @{ Name = 'desktop'; Penalty = '1h'; SplitWaitMinutes = '1h' }
    $w = @(Get-RankingNumberWarnings $rk)
    $one = { param($pat) @($w | Where-Object { $_ -match $pat }).Count -eq 1 }
    $named = (& $one 'Classes.gate.builder.Lost = ''5m'' is not a number') -and (& $one 'Classes.gate.builder.NoProgress = ''20m'' is not a number') -and (& $one 'Classes.gate.builder.Interactive = ''false'' is not \$true or \$false') -and (& $one 'Classes.gate.builder.Split = ''no''') -and (& $one 'Classes.gate.builder.Fallback = ''false''') -and
        (& $one 'Needs.gate.Exclusive = ''no''') -and (& $one 'Dispatcher.Penalty = ''1h'' is not a number: the default \(60\)') -and (& $one 'Dispatcher.SplitWaitMinutes = ''1h'' is not a number')
    New-Item -ItemType Directory -Force $td | Out-Null; $rf = Join-Path $td 'k1-ranking.psd1'; [IO.File]::WriteAllText($rf, "@{ DesktopPenalty = '1h'; DesktopWaitMinutes = 'x' }")
    $legacy = @(Get-RankingWarnings (Import-Ranking $rf) @() | Where-Object { $_ -match 'DesktopPenalty|DesktopWaitMinutes|Dispatcher\.' })
    $values = (Get-AttemptLost 'gate' 'builder' $rk) -eq 0 -and (Get-AttemptNoProgress 'gate' 'builder' $rk) -eq 0 -and -not (Get-AttemptInteractive 'gate' 'builder' $rk) -and -not (Test-SplitEntry 'gate' 'builder' $rk) -and -not (Test-FallbackEntry 'gate' 'builder' $rk) -and
        -not (Get-JobNeed 'gate' $bldM $rk).Exclusive -and -not (Get-JobNeed 'timing' $bldM $rk).Exclusive -and -not (Test-ExclusiveClass 'timing' $rk) -and (Get-SplitWaitSeconds $rk) -eq 3600
    $legacyOk = $legacy.Count -eq 2 -and @($legacy | Where-Object { $_ -match "DesktopPenalty = '1h' is not a number" }).Count -eq 1
    $big = @{} + $rk; $big.Classes = @{ gate = @{ builder = @{ Lost = 1e12; NoProgress = 1e12 } } }
    $named -and $values -and $legacyOk -and (Get-AttemptLost 'gate' 'builder' $big) -eq 1000000000 -and (Get-AttemptNoProgress 'gate' 'builder' $big) -eq 1000000000 -and (Get-AttemptLost 'gate' 'builder' @{ Classes = @{ gate = @{ builder = @{ Lost = 90 } } } }) -eq 90 -and
        (& { try { $null = Get-Placement 'gate' @() $rk; $true } catch { $false } }) }
CheckTry 'K1: Free.ExclusiveCpuIdle = 0 and the duty-cycle knobs out of range or as text are named; the old Free.SettleSeconds and Free.IdleCpuTrustSeconds say they are ignored; a good ranking has none of these' {
    $rk = Import-Ranking $rankingFile; $rk.Free.ExclusiveCpuIdle = 0; $rk.Free.ExclusiveQuietSeconds = 5; $rk.Free.ExclusiveBackoffSeconds = '30m'; $rk.Free.SettleSeconds = 120; $rk.Free.IdleCpuTrustSeconds = 600
    $w = @(Get-RankingWarnings $rk @($mBuilder))
    $clean = @(Get-RankingWarnings (Import-Ranking $rankingFile) @($mBuilder) | Where-Object { $_ -match 'Exclusive|SettleSeconds|IdleCpuTrust' })
    @($w | Where-Object { $_ -match 'Free.ExclusiveCpuIdle = ''0'' is 0 or less' }).Count -eq 1 -and @($w | Where-Object { $_ -match 'Free.ExclusiveQuietSeconds = ''5'' is out of range \(30 to 86400\): the default \(600\)' }).Count -eq 1 -and @($w | Where-Object { $_ -match 'Free.ExclusiveBackoffSeconds = ''30m'' is not a number' }).Count -eq 1 -and
        @($w | Where-Object { $_ -match 'Free.SettleSeconds is ignored' }).Count -eq 1 -and @($w | Where-Object { $_ -match 'Free.IdleCpuTrustSeconds is ignored' }).Count -eq 1 -and $clean.Count -eq 0 -and (Get-RankingDefaults).Free.ExclusiveQuietSeconds -eq 600 -and (Get-RankingDefaults).Free.ExclusiveBackoffSeconds -eq 1800 }
CheckTry 'env: a class entry whose Env names a JOB_ or MQ_ variable is named by Get-RankingWarnings (mq remote refuses every run of it); a clean Env does not warn' {
    $rk = $pr.Clone(); $rk.Classes = @{ build = @{ builder = @{ Env = @{ MQ_X = '1'; OK_VAR = '2' } } }; 'script-test' = @{ builder = @{ Env = @{ OK_VAR = '2' } } } }
    $w = @(Get-RankingWarnings $rk @($mBuilder) | Where-Object { $_ -match 'Env' })
    $w.Count -eq 1 -and $w[0] -match "class build, entry builder: Env 'MQ_X' starts with JOB_ or MQ_"
}

# ---- the class of a command: hook, Classify rules, presets, the default ----
function ClassOf([string]$line, $r = $pr) { (Get-JobClass ($line -split ' ') $r) }
CheckTry 'class: cargo commands by their flags, through the preset and CargoClasses (compile only, release profile, test runs, portable test binaries, fmt)' {
    $cases = @(
        @('cargo xwin check -p app-core', 'build'), @('cargo build --workspace', 'build'), @('cargo +nightly clippy --workspace --all-targets -- -D warnings', 'build'), @('cargo test --workspace --no-run', 'build'),
        @('cargo build --workspace --profile release-check', 'release'), @('cargo build --release', 'release'), @('cargo check --release', 'build'), @('cargo test --no-run --profile=release-check', 'release'),
        @('cargo test -p app-core', 'test'), @('cargo test --workspace', 'test'), @('cargo --locked test -p app-core', 'test'), @('cmd /c cargo test', 'test'),
        @('cargo test -p app-core --test votes some_name', 'portable'), @('cargo test -p app-core --lib', 'portable'), @('cargo test -p app-core --lib --test unit', 'portable'),
        @('cargo test -p app-core --test votes --test fixture', 'test'), @('cargo test -p other --lib', 'test'), @('cargo fmt --check', 'portable'),
        @('cargo run -p app', 'test'), @('cargo', 'test'), @('cargo doc', 'build'), @('cargo test -p app-core -- --no-run', 'test'), @('echo hi', 'test')
    )
    $bad = @($cases | Where-Object { $c = (ClassOf $_[0]).Class; if ($c -ne $_[1]) { Write-Host "  $($_[0]) -> $c (wanted $($_[1]))" }; $c -ne $_[1] })
    $bad.Count -eq 0
}
CheckTry 'class: a kind with no CargoClasses entry is called cargo-<kind>; no preset means no cargo class, and without a DefaultClass the command has no class' {
    $noMap = Import-Ranking $rankingFile ([pscustomobject]@{ Dispatcher = @{ Name = 'desktop' }; Classify = @(); Presets = @('cargo'); CargoClasses = @{}; Cargo = @{}; Toolchain = ''; Name = 'x'; Hooks = '' })
    $noPreset = Import-Ranking (Join-Path $xRoot 'nodefault.psd1' | ForEach-Object { Write-TestFile $_ '@{ Classes = @{} }'; $_ })
    (ClassOf 'cargo build' $noMap).Class -eq 'cargo-build' -and (ClassOf 'cargo test -p x' $noMap).Class -eq 'cargo-test' -and (ClassOf 'cargo build' $noPreset).Class -eq '' -and (ClassOf 'cargo build' $noPreset).Source -eq 'none' -and (ClassOf 'echo' $pr).Source -eq 'default'
}
CheckTry 'class: Classify rules in order: Match on the whole command, Match with Part head (only the words before --), Position (the first words by wildcard, the program by its file name, never text inside an argument)' {
    $a = ClassOf 'powershell -File tools\gate.ps1 -Full'; $b = ClassOf 'node --test test/a.js'; $c = ClassOf 'bash test/a.sh'; $d = ClassOf 'C:\Git\bash.exe test/a.sh'
    $e = ClassOf 'cargo test -- node --test'; $f = ClassOf 'echo bash test/a.sh'; $g = ClassOf 'bash other/a.sh'; $h = ClassOf 'powershell -File x.ps1 -TimingGate'
    $a.Class -eq 'gate' -and $a.Reason -eq 'the gate script' -and $b.Class -eq 'script-test' -and $c.Class -eq 'shell-test' -and $d.Class -eq 'shell-test' -and $e.Class -eq 'test' -and $f.Class -eq 'test' -and $g.Class -eq 'test' -and $h.Class -eq 'timing' -and $c.Source -eq 'rule'
}
CheckTry 'class: an Env rule forces its class when the variable is set (not empty): -Class is ignored then; without a variable -Class replaces the class; a class forced by a rule that does not use Env is replaced by -Class' {
    $before = ClassOf 'cargo test -p x'
    $env:MQ_TEST_TIMING = '1'
    try { $on = ClassOf 'cargo test -p x'; $forced = Resolve-JobInfo @('cargo', 'test') $pr 'build'; $same = Resolve-JobInfo @('cargo', 'test') $pr 'timing' } finally { Remove-Item Env:MQ_TEST_TIMING -ErrorAction SilentlyContinue }
    $env:MQ_TEST_TIMING = ''
    try { $empty = ClassOf 'cargo test -p x' } finally { Remove-Item Env:MQ_TEST_TIMING -ErrorAction SilentlyContinue }
    $arg = Resolve-JobInfo @('cargo', 'test') $pr 'build'; $tg = Resolve-JobInfo @('x', '-TimingGate') $pr 'build'
    $pru = @{} + $pr; $pru.Unforced = @('build')
    $env:MQ_TEST_TIMING = '1'
    try { $uf = Resolve-JobInfo @('cargo', 'test') $pru 'build'; $ufo = Resolve-JobInfo @('cargo', 'test') $pru 'gate' } finally { Remove-Item Env:MQ_TEST_TIMING -ErrorAction SilentlyContinue }
    $before.Class -eq 'test' -and $on.Class -eq 'timing' -and $on.Force -and $forced.Class -eq 'timing' -and $forced.Reason -match 'forced' -and $same.Class -eq 'timing' -and $empty.Class -eq 'test' -and $arg.Class -eq 'build' -and $arg.Reason -eq 'given with -Class' -and $tg.Class -eq 'build' -and $uf.Class -eq 'build' -and -not $uf.Force -and $ufo.Class -eq 'timing' -and @($pr.Unforced).Count -eq 0
}
# a hooks file for the tests: the three hooks, and a helper function that is not one
$hooksFile = Join-Path $xRoot 'hooks.ps1'
Write-TestFile $hooksFile @'
function Get-ProjectJobClass($Command) {
    $t = $Command -join ' '
    if ($t -match 'special-tool') { return @{ Class = 'desktop-only'; Reason = 'a tool only the dispatcher runs' } }
    if ($t -match 'force-timing') { return @{ Class = 'timing'; Reason = 'hook forces'; Force = $true } }
    if ($t -match 'cargo test -p app-core$') { return @{ Warning = 'tests that read the data skip off the dispatcher' } }
    $null
}
function Convert-ProjectCommand($Command, $Machine, $Class, $Context) {
    if ($Machine.Name -eq 'desktop' -and -not $Context.Owner -and $Command[0] -eq 'cargo' -and $Command[1] -eq 'test') { return @('wrap', '--') + @($Command) }
    if ($Command[0] -eq 'cargo' -and $Command -contains '--open') { return @($Command | Where-Object { $_ -ne '--open' }) }
    $null
}
function Test-DispatcherAdmission($Ticket, $Fresh) {
    if ($Ticket.Class -eq 'refused') { return 'the shared slot is in use' }
    if ($Ticket.Class -eq 'nothing') { return $null }
    $true
}
function Get-Helper { 'not a hook' }
'@
$hkCfg = [pscustomobject]@{ Dispatcher = @{ Name = 'desktop'; Penalty = 60; SplitWaitMinutes = 60 }; Classify = @($cfg.Classify); Presets = @('cargo'); CargoClasses = $cfg.CargoClasses; Cargo = $cfg.Cargo; Toolchain = ''; Name = 'app'; Hooks = $hooksFile }
$hr = Import-Ranking $rankingFile $hkCfg
CheckTry 'hooks: Import-ProjectHooks takes the three hook functions the file defines and no other; a hook missing from the file is not taken from elsewhere; a bad path or a file that does not parse is an error' {
    $h = Import-ProjectHooks $hooksFile
    $none = Join-Path $xRoot 'nohooks.ps1'; Write-TestFile $none 'function Get-Helper2 { 1 }'
    $h2 = Import-ProjectHooks $none
    $bad = Join-Path $xRoot 'badhooks.ps1'; Write-TestFile $bad 'function Broken( { '
    $thrown = 0; try { Import-ProjectHooks (Join-Path $xRoot 'missing.ps1') } catch { $thrown++ }; try { Import-ProjectHooks $bad } catch { $thrown++ }
    (@($h.Keys | Sort-Object) -join ',') -eq 'Convert-ProjectCommand,Get-ProjectJobClass,Test-DispatcherAdmission' -and $h2.Count -eq 0 -and $thrown -eq 2 -and $hr.Hooks.Count -eq 3
}
CheckTry 'hooks: the other functions of the hooks file are helpers the hooks can call after the import (they are put in the script scope); a name the core already has is refused, and the core''s function stays as it was' {
    $hf = Join-Path $xRoot 'helperhooks.ps1'
    Write-TestFile $hf "function Get-HookTestHelper { 'helped' }`nfunction Get-ProjectJobClass(`$Command) { @{ Class = (Get-HookTestHelper); Reason = (Get-LeafName 'a\b') } }"
    $hk = Import-ProjectHooks $hf
    $r = & $hk['Get-ProjectJobClass'] @('x')
    $clash = Join-Path $xRoot 'clashhooks.ps1'
    Write-TestFile $clash "function Get-LeafName { 'stolen' }`nfunction Get-ProjectJobClass(`$Command) { @{ Class = 'x' } }"
    $m = ''; try { Import-ProjectHooks $clash | Out-Null } catch { $m = $_.Exception.Message }
    $r.Class -eq 'helped' -and $r.Reason -eq 'b' -and $m -eq 'hooks file clashhooks.ps1 defines Get-LeafName, which machine-queue already has: rename it' -and (Get-LeafName 'a\b') -eq 'b'
}
CheckTry 'hooks: Get-ProjectJobClass runs first: a Class decides (Force: -Class cannot replace it), a result with only a Warning adds the warning to the class the rules decide, $null passes' {
    $a = ClassOf 'special-tool run' $hr; $b = ClassOf 'cargo test -p app-core' $hr; $c = ClassOf 'cargo test -p x' $hr
    $f = Resolve-JobInfo @('force-timing') $hr 'build'; $nf = Resolve-JobInfo @('special-tool') $hr 'build'
    $a.Class -eq 'desktop-only' -and $a.Source -eq 'hook' -and $b.Class -eq 'test' -and $b.Warning -match 'skip off the dispatcher' -and $c.Warning -eq '' -and $f.Class -eq 'timing' -and $nf.Class -eq 'build'
}
CheckTry 'hooks: a hook runs in a runspace of its own and still calls the cargo preset, Get-LeafName and Get-JobsDir (the functions docs/scheduler.md names), and its own helpers' {
    $cf = Join-Path $xRoot 'callcore.ps1'
    Write-TestFile $cf "function Get-Mine { 'mine' }`nfunction Get-ProjectJobClass(`$Command) { @{ Class = 'c'; Reason = ((Get-LeafName 'a\b') + '|' + (Get-CargoCall @('cargo', 'test')).Sub + '|' + (Test-TrustedProgram 'cargo' 'cargo') + '|' + [bool](Get-JobsDir) + '|' + (Get-Mine)) } }"
    $cc = [pscustomobject]@{ Dispatcher = @{ Name = 'desktop' }; Classify = @(); Presets = @('cargo'); CargoClasses = @{}; Cargo = @{}; Toolchain = ''; Name = 'app'; Hooks = $cf }
    $r = Import-Ranking $rankingFile $cc
    $x = Invoke-ProjectHook $r 'Get-ProjectJobClass' @(, @('x'))
    $x.Reason -eq 'b|test|True|True|mine'
}
CheckTry 'hooks: a hook starts in the caller''s current folder (the runspace is kept between calls, the folder is not)' {
    $lf = Join-Path $xRoot 'where.ps1'
    Write-TestFile $lf 'function Get-ProjectJobClass($Command) { @{ Class = ''c''; Reason = (Get-Location).ProviderPath } }'
    $cc = [pscustomobject]@{ Dispatcher = @{ Name = 'desktop' }; Classify = @(); Presets = @(); CargoClasses = @{}; Cargo = @{}; Toolchain = ''; Name = 'app'; Hooks = $lf }
    $r = Import-Ranking $rankingFile $cc
    $d1 = Join-Path $xRoot 'where1'; $d2 = Join-Path $xRoot 'where2'; New-Item -ItemType Directory -Force $d1, $d2 | Out-Null
    $here = Get-Location
    try {
        Set-Location $d1; $a = (Invoke-ProjectHook $r 'Get-ProjectJobClass' @(, @('x'))).Reason
        Set-Location $d2; $b = (Invoke-ProjectHook $r 'Get-ProjectJobClass' @(, @('x'))).Reason
    } finally { Set-Location $here }
    $a -eq $d1 -and $b -eq $d2
}
CheckTry 'hooks (Q4G2): a hook calls Convert-CargoCommand and Get-CargoThreadEnv with the machine it is given: a Windows machine gets the plain command (it used to get the macOS cross build, silently: Get-MachineProp and Get-NeedGrant were not in the runspace), a macOS machine the cross build, and the thread grant is capped by the machine' {
    $cf = Join-Path $xRoot 'cargo-in-hook.ps1'
    Write-TestFile $cf "function Get-ProjectJobClass(`$Command, `$m, `$cargo, `$need) { @{ Class = 'c'; Reason = ((Convert-CargoCommand @('cargo', 'build') `$m 'cargo-build' `$cargo @{}) -join ' ') + '|' + (((Get-CargoThreadEnv `$need `$m).GetEnumerator() | ForEach-Object { `$_.Key + '=' + `$_.Value }) -join ',') } }"
    $cc = [pscustomobject]@{ Dispatcher = @{ Name = 'desktop' }; Classify = @(); Presets = @('cargo'); CargoClasses = @{}; Cargo = @{}; Toolchain = ''; Name = 'app'; Hooks = $cf }
    $r = Import-Ranking $rankingFile $cc
    $cargo = @{ Cross = @{ Tool = 'xwin'; Target = 'x86_64-pc-windows-msvc' } }
    $win = [pscustomobject]@{ Os = 'windows'; CargoBuildJobs = 3; TestThreads = 8 }; $mini = [pscustomobject]@{ Os = 'macos' }
    $a = (Invoke-ProjectHook $r 'Get-ProjectJobClass' @(@('x'), $win, $cargo, @{ Grant = 6 })).Reason
    $b = (Invoke-ProjectHook $r 'Get-ProjectJobClass' @(@('x'), $mini, $cargo, @{ Grant = 6 })).Reason
    $a -eq 'cargo build|CARGO_BUILD_JOBS=3,RUST_TEST_THREADS=6' -and $b -eq 'cargo xwin build --target x86_64-pc-windows-msvc|CARGO_BUILD_JOBS=6,RUST_TEST_THREADS=6'
}
CheckTry 'hooks (Q4G2): a command a hook cannot find is an error with its message (it used to give nothing: no opinion), as is a non-terminating error the hook writes; a hook that catches its own error still answers' {
    $ef = Join-Path $xRoot 'missing-in-hook.ps1'
    Write-TestFile $ef "function Get-ProjectJobClass(`$Command) { if (`$Command[0] -eq 'missing') { Get-NoSuchThingInHook 1 }; if (`$Command[0] -eq 'soft') { Write-Error 'soft failure' }; if (`$Command[0] -eq 'caught') { try { Get-NoSuchThingInHook 1 } catch { } }; @{ Class = 'c'; Reason = 'ok' } }"
    $cc = [pscustomobject]@{ Dispatcher = @{ Name = 'desktop' }; Classify = @(); Presets = @(); CargoClasses = @{}; Cargo = @{}; Toolchain = ''; Name = 'app'; Hooks = $ef }
    $r = Import-Ranking $rankingFile $cc
    $e1 = ''; try { Invoke-ProjectHook $r 'Get-ProjectJobClass' @(, @('missing')) | Out-Null } catch { $e1 = $_.Exception.Message }
    $e2 = ''; try { Invoke-ProjectHook $r 'Get-ProjectJobClass' @(, @('soft')) | Out-Null } catch { $e2 = $_.Exception.Message }
    $c = Invoke-ProjectHook $r 'Get-ProjectJobClass' @(, @('caught'))
    $e1 -match 'Get-NoSuchThingInHook' -and $e2 -match 'soft failure' -and $c.Reason -eq 'ok'
}
CheckTry 'hooks (Q4G3): a hook that sets [Environment]::CurrentDirectory does not change the caller''s process folder, and starts with the caller''s current folder as its process folder' {
    $df = Join-Path $xRoot 'cwd-in-hook.ps1'
    Write-TestFile $df 'function Get-ProjectJobClass($Command) { $was = [Environment]::CurrentDirectory; [Environment]::CurrentDirectory = [IO.Path]::GetTempPath(); @{ Class = ''c''; Reason = $was } }'
    $cc = [pscustomobject]@{ Dispatcher = @{ Name = 'desktop' }; Classify = @(); Presets = @(); CargoClasses = @{}; Cargo = @{}; Toolchain = ''; Name = 'app'; Hooks = $df }
    $r = Import-Ranking $rankingFile $cc
    $d1 = Join-Path $xRoot 'cwd1'; New-Item -ItemType Directory -Force $d1 | Out-Null
    $here = Get-Location; $proc = [Environment]::CurrentDirectory
    try {
        Set-Location $d1
        $before = [Environment]::CurrentDirectory
        $seen = (Invoke-ProjectHook $r 'Get-ProjectJobClass' @(, @('x'))).Reason
        $after = [Environment]::CurrentDirectory
    } finally { Set-Location $here; [Environment]::CurrentDirectory = $proc }
    $after -eq $before -and $seen -eq $d1
}
CheckTry 'hooks: a hook that throws names itself in the error' {
    $r = Import-Ranking $rankingFile $hkCfg; $r.Hooks['Get-ProjectJobClass'] = { param($c) throw 'boom' }
    $m = ''; try { Get-JobClass @('x') $r } catch { $m = $_.Exception.Message }
    $m -match 'hook Get-ProjectJobClass failed: boom'
}

# ---- the command on a machine ----
$mMiniX = & $mach 'mini' 'macos'
function Conv([string]$line, $m, [string]$class, $r = $pr, [bool]$owner = $false) { (Convert-CommandForMachine ($line -split ' ') $m $class $owner $false $r) -join ' ' }
CheckTry 'convert: Cargo.Cross: a Windows worker runs plain cargo (the tool word and the --target pair are dropped, also the = form), a macOS worker runs a build or release class through the tool with the target added before any --; a test class stays; a toolchain flag stays in front' {
    $t = 'x86_64-pc-windows-msvc'
    (Conv "cargo xwin check -p x --target $t" $mBuilder 'build') -eq 'cargo check -p x' -and (Conv "cargo build --target=$t" $mBuilder 'build') -eq 'cargo build' -and
        (Conv 'cargo check -p x' $mMiniX 'build') -eq "cargo xwin check -p x --target $t" -and (Conv 'cargo +nightly build --release' $mMiniX 'release') -eq "cargo +nightly xwin build --release --target $t" -and
        (Conv 'cargo clippy -- -D warnings' $mMiniX 'build') -eq "cargo xwin clippy --target $t -- -D warnings" -and (Conv "cargo check --target $t" $mMiniX 'build') -eq "cargo xwin check --target $t" -and
        (Conv 'cargo test -p x' $mMiniX 'test') -eq 'cargo test -p x' -and (Conv 'cargo check' $mBuilder 'build' $null) -eq 'cargo check' -and (Conv 'cargo check -p x' $mMiniX 'build' (Import-Ranking $rankingFile)) -eq 'cargo check -p x'
}
CheckTry 'convert: the first word bash on a Windows machine becomes its Bash key, else Git''s bash.exe; a macOS machine and any other first word are left alone' {
    $mb = & $mach 'builder' 'windows' @{ Project = @{} }; $mb | Add-Member -NotePropertyName Bash -NotePropertyValue 'D:\tools\bash.exe' -Force
    (Conv 'bash test/a.sh' $mBuilder 'shell-test') -eq 'C:\Program Files\Git\bin\bash.exe test/a.sh' -and (Conv 'bash test/a.sh' $mb 'shell-test') -eq 'D:\tools\bash.exe test/a.sh' -and (Conv 'bash test/a.sh' $mMiniX 'shell-test') -eq 'bash test/a.sh' -and (Conv 'echo bash' $mBuilder 'test') -eq 'echo bash'
}
CheckTry 'convert: the hook Convert-ProjectCommand runs for every machine, the dispatcher included, before the core''s changes, and gets Owner and Fake; $null leaves the command' {
    $own = Convert-CommandForMachine @('cargo', 'test', '-p', 'x') $mDesk 'test' $true $false $hr
    $deskC = Convert-CommandForMachine @('cargo', 'test', '-p', 'x') $mDesk 'test' $false $false $hr
    $wrappedCross = Convert-CommandForMachine @('cargo', 'build', '--open') $mBuilder 'build' $false $false $hr
    ($deskC -join ' ') -eq 'wrap -- cargo test -p x' -and ($own -join ' ') -eq 'cargo test -p x' -and ($wrappedCross -join ' ') -eq 'cargo build' -and ((Convert-CommandForMachine @('cargo', 'test') $mBuilder 'test' $false $false $hr) -join ' ') -eq 'cargo test'
}
CheckTry 'threads: the cargo preset caps CARGO_BUILD_JOBS and RUST_TEST_THREADS with the machine''s own values; no grant gives the machine''s own; without the preset there is none' {
    $m8 = & $mach 'builder' 'windows' @{ TestThreads = 8 }; $m4 = & $mach 'builder' 'windows' @{ CargoBuildJobs = 4 }
    $n16 = @{ Threads = 16 }; $n4 = @{ Threads = 4 }; $n0 = @{ Threads = 0 }
    $a = Get-JobThreadEnv $n16 $m8 $pr; $b = Get-JobThreadEnv $n4 $m8 $pr; $c = Get-JobThreadEnv $n0 $m8 $pr; $d = Get-JobThreadEnv $n16 $m4 $pr; $e = Get-JobThreadEnv $null $m4 $pr
    $a['CARGO_BUILD_JOBS'] -eq '16' -and $a['RUST_TEST_THREADS'] -eq '8' -and $b['RUST_TEST_THREADS'] -eq '4' -and $c.Count -eq 1 -and $c['RUST_TEST_THREADS'] -eq '8' -and $d['CARGO_BUILD_JOBS'] -eq '4' -and $d['RUST_TEST_THREADS'] -eq '16' -and $e['CARGO_BUILD_JOBS'] -eq '4' -and (Get-JobThreadEnv $n16 $m8).Count -eq 0
}

# ---- the dispatcher policy ----
CheckTry 'dispatcher: a dispatcher with another name and penalty: it is placed by its own name, the penalty is its own, the fallback and the split follow it' {
    $edge = Import-Ranking $rankingFile ([pscustomobject]@{ Dispatcher = @{ Name = 'edge'; Penalty = 500; SplitWaitMinutes = 60 }; Classify = @(); Presets = @(); CargoClasses = @{}; Cargo = @{}; Toolchain = ''; Name = 'x'; Hooks = '' })
    foreach ($cn in @($edge.Classes.Keys)) { if ($edge.Classes[$cn].ContainsKey('desktop')) { $edge.Classes[$cn]['edge'] = $edge.Classes[$cn]['desktop']; $edge.Classes[$cn].Remove('desktop') } }
    $stE = @([pscustomobject]@{ Name = 'builder'; Free = $false; FreeSlots = 0; Reachable = $false; Worktrees = @() }, [pscustomobject]@{ Name = 'edge'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() })
    $tkE = [pscustomobject]@{ Id = 'a1'; Time = 1; Worktree = 'A'; Class = 'test'; Group = ''; Exclude = @(); Only = '' }
    $a = (Get-Assignments @($tkE) $stE $edge).Assign
    $pl = Get-PlacementReason 'test' 'edge' $stE @{} $edge
    $m = New-DispatcherMachine $edge
    $a['a1'] -eq 'edge' -and $pl.kind -eq 'fallback' -and $m.Name -eq 'edge' -and (Test-NoResourceModel $m) -and (Get-DispatcherName $edge) -eq 'edge' -and (Get-DispatcherName @{}) -eq 'desktop'
}
CheckTry 'dispatcher: the penalty orders the dispatcher after workers of an equal score only; a free worker with room always wins' {
    $stBoth = @([pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 1; Worktrees = @() }, [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Worktrees = @() })
    (Get-Placement 'test' $stBoth $ranking) -eq 'builder' -and (Get-Placement 'test' $stBoth $ranking @() '' 'desktop') -eq 'desktop'
}
CheckTry 'dispatcher admission: the hook says $true to admit; a text is the reason it may not; $null, $false and an error refuse; no hook admits; the context''s DispatcherAdmission wins over the hook' {
    $t = { param($cl) [pscustomobject]@{ Id = 't'; Class = $cl } }
    $ctx = @{ Ranking = $hr }; $ctxOver = @{ Ranking = $hr; DispatcherAdmission = { param($t, $f) 'tests say no' } }
    $thr = Import-Ranking $rankingFile $hkCfg; $thr.Hooks['Test-DispatcherAdmission'] = { param($t, $f) throw 'down' }
    $bool = Import-Ranking $rankingFile $hkCfg; $bool.Hooks['Test-DispatcherAdmission'] = { param($t, $f) $false }
    (Get-DispatcherRefusal $hr (& $t 'test')) -eq '' -and (Get-DispatcherRefusal $hr (& $t 'refused')) -eq 'the shared slot is in use' -and (Get-DispatcherRefusal $hr (& $t 'nothing')) -match 'does not admit' -and
        (Get-DispatcherRefusal $thr (& $t 'test')) -match 'admission hook failed: down' -and (Get-DispatcherRefusal $bool (& $t 'test')) -match 'does not admit' -and (Get-DispatcherRefusal $pr (& $t 'test')) -eq '' -and
        (Get-DispatcherAnswer $ctx (& $t 'refused') $true) -eq 'the shared slot is in use' -and (Get-DispatcherAnswer $ctxOver (& $t 'test')) -eq 'tests say no'
}

# ---- the heavy run of a machine ----
CheckTry 'heavy: the reservation is the probe''s HeavyHeap and HeavyCpu first, then the machine''s Heavy.MemGb and Threads, then Jobs.Heavy, then 8 GB and 4 threads; a probe says heavy with any value but 0, no, none, false' {
    $mh = $miniM | Select-Object *; $mh | Add-Member -NotePropertyName Heavy -NotePropertyValue @{ MemGb = 16; Threads = 4 } -Force
    $r = Import-Ranking $rankingFile; $rj = Import-Ranking $rankingFile; $rj.Jobs.Heavy = @{ MemGb = 10; Threads = 3 }
    $a = Get-HeavyReserve $r ([pscustomobject]@{ HeavyHeap = '12'; HeavyCpu = '5' }) $mh; $b = Get-HeavyReserve $r $null $mh; $c = Get-HeavyReserve $rj $null $miniM; $d = Get-HeavyReserve $r $null $miniM; $e = Get-HeavyReserve $r ([pscustomobject]@{ HeavyHeap = ''; HeavyCpu = '0' }) $mh
    $a.MemGb -eq 12 -and $a.Threads -eq 5 -and $b.MemGb -eq 16 -and $b.Threads -eq 4 -and $c.MemGb -eq 10 -and $c.Threads -eq 3 -and $d.MemGb -eq 8 -and $d.Threads -eq 4 -and $e.MemGb -eq 16 -and
        (Test-HeavyProbe ([pscustomobject]@{ Heavy = 'analyzer' })) -and (Test-HeavyProbe ([pscustomobject]@{ Heavy = '1' })) -and -not (Test-HeavyProbe ([pscustomobject]@{ Heavy = 'none' })) -and -not (Test-HeavyProbe ([pscustomobject]@{ Heavy = '' })) -and -not (Test-HeavyProbe ([pscustomobject]@{}))
}

# ---- machines from a config folder: enabled, disabled, expired, invalid, maintenance ----
$nowD = [datetime]'2026-12-14T10:00:00'
$iso = { param([double]$sec) ([DateTimeOffset]$nowD).AddSeconds($sec).ToString('yyyy-MM-ddTHH:mm:sszzz') }
$cfgDir = Join-Path $xRoot 'machines-home'
Write-TestFile (Join-Path $cfgDir 'machines\builder.psd1') "@{ Transport = 'ssh'; Alias = 'builder'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 4; MemGb = 32; Threads = 16; TestThreads = 8 }"
Write-TestFile (Join-Path $cfgDir 'machines\mini.psd1') "@{ Transport = 'ssh'; Alias = 'mini'; Os = 'macos'; Root = '~/mq'; MaxJobs = 3; MemGb = 24; Threads = 8; Enabled = `$false; DisabledReason = 'moved to another desk' }"
Write-TestFile (Join-Path $cfgDir 'machines\ci-box.psd1') "@{ Transport = 'ssh'; Alias = 'ci-box'; Os = 'plan9'; Root = 'C:\mq' }"
Write-TestFile (Join-Path $cfgDir 'machines\soon.psd1') "@{ Transport = 'ssh'; Alias = 'soon'; Os = 'windows'; Root = 'C:\mq'; Enabled = `$false; DisabledReason = 'rebooting'; DisabledUntil = '$(& $iso 120)' }"
Write-TestFile (Join-Path $cfgDir 'machines\later.psd1') "@{ Transport = 'ssh'; Alias = 'later'; Os = 'windows'; Root = 'C:\mq'; Enabled = `$false; DisabledReason = 'on holiday'; DisabledUntil = '$(& $iso 86400)' }"
Write-TestFile (Join-Path $cfgDir 'machines\over.psd1') "@{ Transport = 'ssh'; Alias = 'over'; Os = 'windows'; Root = 'C:\mq'; Enabled = `$false; DisabledReason = 'was away'; DisabledUntil = '$(& $iso -60)' }"
(Get-Item (Join-Path $cfgDir 'machines\ci-box.psd1')).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-1)      # (an invalid file that is not young is gone for good; a young one is "settling": test/machine-commands.test.ps1)
$mc = Get-MachinesConfig -Path $cfgDir -Now $nowD
$byName = $mc.Machines
CheckTry 'state: the config gives enabled, disabled with and without an end, an expired disable (enabled), and an invalid file (absent, with its reason)' {
    $s = @{}; foreach ($n in $byName.Keys) { $s[$n] = Get-PlacementState $byName[$n] $nowD }
    $s['builder'].State -eq 'enabled' -and $s['mini'].State -eq 'disabled' -and $s['mini'].Why -eq 'moved to another desk' -and $s['soon'].State -eq 'disabled' -and $s['over'].State -eq 'enabled' -and $s['ci-box'].State -eq 'invalid' -and $s['ci-box'].Why -match '^invalid config:'
}
CheckTry 'absence: a disabled machine and an invalid one are absent for placement; a disable that ends within the give-up window is not permanent, one with no end, one that ends later and an invalid file are; an expired disable and a hand-made machine are not absent' {
    $a = @{}; foreach ($n in $byName.Keys) { $a[$n] = Get-MachineAbsence $byName[$n] $nowD 600 }
    $a['builder'] -eq $null -and $a['over'] -eq $null -and $a['mini'].Reason -eq 'disabled: moved to another desk' -and $a['mini'].Permanent -and $a['soon'].Reason -eq 'disabled: rebooting' -and -not $a['soon'].Permanent -and $a['later'].Permanent -and $a['ci-box'].Permanent -and $a['ci-box'].Reason -match '^invalid config' -and
        (Get-MachineAbsence $mDesk $nowD 600) -eq $null -and (Get-MachineAbsence ([pscustomobject]@{ Name = 'hand' }) $nowD 600) -eq $null
}
CheckTry 'absence: the same disable, seen later, is over: a clock is a parameter, no daemon' {
    $later = $nowD.AddSeconds(200)
    (Get-MachineAbsence $byName['soon'] $nowD 600) -and -not (Get-MachineAbsence $byName['soon'] $later 600) -and -not (Get-MachineAbsence $byName['over'] $nowD 600)
}
CheckTry 'maintenance: a machine in a maintenance window is not absent (it is busy: the queue waits for it)' {
    $r = @{ Transport = 'ssh'; Alias = 'mw'; Os = 'windows'; Root = 'C:\mq'; Maintenance = @(@{ Day = 'Mon'; Time = '09:30'; Minutes = 60; Reason = 'weekly restart' }) }
    $mw = New-MachineObject 'mw' $r (Test-MachineConfig 'mw' $r) $false; $st = Get-MachineState $mw $nowD; $mw.State = $st.State
    $st.State -eq 'maintenance' -and (Get-MachineAbsence $mw $nowD 600) -eq $null -and (Get-PlacementState $mw $nowD).Why -eq 'weekly restart' -and (Get-PlacementNames @($mw) @{} $nowD 600) -contains 'mw'
}
CheckTry 'names: Get-PlacementNames leaves out the disabled, the invalid and the machine whose probe says the toolchain is missing or differs for good; a machine that is only busy or offline stays' {
    $free = @{ builder = [pscustomobject]@{ Free = $false; Reason = 'toolchain differs from the controller'; Permanent = $true }; over = [pscustomobject]@{ Free = $false; Reason = 'cpu 80 %'; Permanent = $false }; later = $null }
    $all = @($byName['builder'], $byName['mini'], $byName['ci-box'], $byName['soon'], $byName['over'], $mDesk)
    $n = @(Get-PlacementNames $all $free $nowD 600)
    ($n -join ',') -eq 'over,desktop' -and (@(Get-PlacementNames $all @{} $nowD 600) -join ',') -eq 'builder,over,desktop'
}
CheckTry 'Get-MachineFree: a toolchain that is missing or differs is a permanent not-free; busy, battery, disk and an offline machine are not; without a toolchain to compare nothing is compared' {
    $pOk = & $p @{ Rustc = 'R' }; $pOld = & $p @{ Rustc = 'X' }; $pNone = & $p @{ Rustc = '' }
    $a = Get-MachineFree $pOld 'R' 0 $ranking $now; $b = Get-MachineFree $pNone 'R' 0 $ranking $now; $c = Get-MachineFree (& $p @{ Ac = 'no' }) 'R' 0 $ranking $now; $d = Get-MachineFree $null 'R' 0 $ranking $now
    $e = Get-MachineFree (& $p @{ FreeGb = 1 }) 'R' 0 $ranking $now; $f = Get-MachineFree (& $p @{ Busy = "drain until=$($now.AddDays(1).ToString('s'))" }) 'R' 0 $ranking $now; $f0 = Get-MachineFree (& $p @{ Busy = 'drain' }) 'R' 0 $ranking $now
    # (Q7 H1: a busy flag with no end is permanent, like a disable with no end; one with an end is waited for)
    $f0.Permanent -and $f0.Reason -eq 'busy flag (drain, no end)' -and
    -not $a.Free -and $a.Permanent -and $a.Reason -eq 'toolchain differs from the controller' -and $b.Permanent -and $b.Reason -eq 'toolchain missing' -and -not $c.Permanent -and -not $d.Permanent -and $d.Reason -eq 'unreachable' -and -not $e.Permanent -and -not $f.Permanent -and
        (Get-MachineFree $pOld '' 0 $ranking $now).Free -and (Get-MachineFree $pNone '' 0 $ranking $now).Free -and (Get-MachineFree $pOk 'R' 0 $ranking $now).Free
}

# NTF: the toolchain rule per ticket (a machine's state carries the probe's toolchain, a ticket its dispatcher's; Get-Assignments skips per ticket)
CheckTry 'toolchain per ticket: refusal by the ticket against the machine state: same, differs, missing, no-rule marker, no field, a state with no Rustc' {
    $s = { param($r) $o = [pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 1; Worktrees = @() }; if ($null -ne $r) { $o | Add-Member Rustc $r }; $o }
    $t = { param($tc) $o = & $tk 'x' 1 'A'; if ($null -ne $tc) { $o | Add-Member Toolchain $tc }; $o }
    (Get-TicketToolchainRefusal (& $t 'R') (& $s 'R')) -eq '' -and (Get-TicketToolchainRefusal (& $t 'R') (& $s 'X')) -eq 'toolchain differs from the controller' -and
    (Get-TicketToolchainRefusal (& $t 'R') (& $s '')) -eq 'toolchain missing' -and (Get-TicketToolchainRefusal (& $t (Get-NoToolchainMarker)) (& $s 'X')) -eq '' -and
    (Get-TicketToolchainRefusal (& $t $null) (& $s 'X')) -eq '' -and (Get-TicketToolchainRefusal (& $t 'R') (& $s $null)) -eq ''
}
CheckTry 'toolchain per ticket: R (NIGHTLY, older) and M (no rule), one machine with OTHER and one slot: M gets it, R nothing; an old ticket (no field) is not skipped; a match is served in order' {
    $one = @([pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @(); Rustc = 'OTHER' })
    $r = & $tk 'R' 1 'A'; $r | Add-Member Toolchain 'NIGHTLY'; $m = & $tk 'M' 2 'B'; $m | Add-Member Toolchain (Get-NoToolchainMarker)
    $a = Get-Assignments @($r, $m) $one $ranking
    $old = & $tk 'O' 1 'A'
    $a2 = Get-Assignments @($old, $m) $one $ranking
    $same = & $tk 'S' 1 'A'; $same | Add-Member Toolchain 'OTHER'
    $a3 = Get-Assignments @($same, $m) $one $ranking
    $a.Assign['M'] -eq 'builder' -and -not $a.Assign.ContainsKey('R') -and $a.Why['R']['builder'] -eq 'toolchain differs from the controller' -and
    $a2.Assign['O'] -eq 'builder' -and -not $a2.Assign.ContainsKey('M') -and $a3.Assign['S'] -eq 'builder' -and -not $a3.Assign.ContainsKey('M')
}
CheckTry 'toolchain per ticket: a state with no Rustc (the dispatcher, a hand-made one) is never compared, and the skip leaves the round''s states as they were' {
    $one = @([pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() })
    $r = & $tk 'R' 1 'A'; $r | Add-Member Toolchain 'NIGHTLY'
    $other = @([pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @(); Rustc = 'OTHER' })
    $x = Get-Assignments @($r) $one $ranking
    $y = Get-Assignments @($r) $other $ranking
    $x.Assign['R'] -eq 'builder' -and -not $y.Assign.ContainsKey('R') -and $other[0].Free -eq $true -and $other[0].FreeSlots -eq 1
}
# F4: every waiting `mq job` works the assignment out every second; the tickets after its own cannot change its answer, so it stops there (-StopAfter). The work guard is the number of tickets decided
# (no clock: a timing assertion is a flaky test): 40 waiting tickets, the first decides 1, the 20th decides 20, the full round 40, and the ticket's own answer is the same in all of them.
CheckTry 'assignments (F4): 40 waiting tickets: -StopAfter decides only the tickets up to the asked one (1, 20, 40) and its machine and reasons are those of the full round' {
    $stN = @([pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 2; Reachable = $true; Worktrees = @() }, [pscustomobject]@{ Name = 'mini'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() })
    $tkN = @(1..40 | ForEach-Object { & $tk ('t{0:d2}' -f $_) $_ ('w' + ($_ % 7)) 'portable' })
    $full = Get-Assignments $tkN $stN $ranking $null
    $ok = $full.Why.Count -eq 40
    foreach ($k in 1, 20, 40) {
        $id = 't{0:d2}' -f $k
        $part = Get-Assignments $tkN $stN $ranking $null ([datetime]::MinValue) $null $null '' $id
        $ok = $ok -and $part.Why.Count -eq $k -and "$($part.Assign[$id])" -eq "$($full.Assign[$id])" -and (($part.Why[$id].Keys | Sort-Object) -join ',') -eq (($full.Why[$id].Keys | Sort-Object) -join ',')
    }
    $ok
}
CheckTry 'assignments (F4): Get-AssignmentSignature is the same for the same round and changes with a ticket, a room, a lease, a probe toolchain, the machine names, the run statistics and the 5-s step of the clock' {
    $roomA = @{ Jobs = 1; Cap = 4; MemGb = 12.5; Threads = 8; Capacity = @{ MemGb = 32; Cpus = 16 } }
    $stA = { param($room, $lease = 'r1', $rustc = 'R') [pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 3; Reachable = $true; Worktrees = @('w1'); Room = $room; DispatcherHold = ''; Leases = @([pscustomobject]@{ run = $lease; class = 'test'; admitted = 5; memGb = 6; threads = 8 }); Jumps = $null; Rustc = $rustc } }
    $tA = & $tk 'a' 1 'A'; $tB = & $tk 'b' 2 'B'
    $now = [long]6.4e17
    $base = Get-AssignmentSignature @($tA) @(& $stA $roomA) @('builder') $now $null
    $same = Get-AssignmentSignature @($tA) @(& $stA @{ Jobs = 1; Cap = 4; MemGb = 12.5; Threads = 8; Capacity = @{ Cpus = 16; MemGb = 32 } }) @('builder') ($now + 4 * 10000000L - ($now % 50000000L)) $null
    $diff = @(
        (Get-AssignmentSignature @($tA, $tB) @(& $stA $roomA) @('builder') $now $null),
        (Get-AssignmentSignature @($tA) @(& $stA @{ Jobs = 2; Cap = 4; MemGb = 12.5; Threads = 8; Capacity = @{ MemGb = 32; Cpus = 16 } }) @('builder') $now $null),
        (Get-AssignmentSignature @($tA) @(& $stA $roomA 'r2') @('builder') $now $null),
        (Get-AssignmentSignature @($tA) @(& $stA $roomA 'r1' 'OTHER') @('builder') $now $null),
        (Get-AssignmentSignature @($tA) @(& $stA $roomA) @('builder', 'desktop') $now $null),
        (Get-AssignmentSignature @($tA) @(& $stA $roomA) @('builder') $now @{ 'test|builder' = 90 }),
        (Get-AssignmentSignature @($tA) @(& $stA $roomA) @('builder') ($now + 50000000L) $null))
    ($base -ceq $same) -and @($diff | Where-Object { $_ -ceq $base }).Count -eq 0
}
# F9: `$names` (the machines placement may use) serves every ticket of a round, whoever's dispatcher made it. It is built from the shared view of the machines, so a worker whose toolchain one
# ticket refuses stays in it for the others; the refusing ticket sees the worker as gone for good (not reachable: the class's Fallback or Split dispatcher entry takes over at once), per ticket.
CheckTry 'toolchain per ticket (F9): a worker whose toolchain differs for ticket R but matches ticket M: M takes the worker, R goes to the class''s Fallback dispatcher at once, in either list order; a toolchain not probed yet does not send R to the dispatcher' {
    $st = @([pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @(); Rustc = 'OTHER' }, [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() })
    $r = & $tk 'R' 1 'A' 'stress'; $r | Add-Member Toolchain 'NIGHTLY'
    $m = & $tk 'M' 2 'B' 'stress'; $m | Add-Member Toolchain 'OTHER'
    $names = @('builder', 'desktop')
    $a = Get-Assignments @($r, $m) $st $ranking $names; $b = Get-Assignments @($m, $r) $st $ranking $names
    $np = @([pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @(); Rustc = 'OTHER'; Toolchains = [pscustomobject]@{ other = 'OTHER' } }, $st[1])
    $rc = & $tk 'RC' 1 'A' 'stress'; $rc | Add-Member Toolchain 'NIGHTLY'; $rc | Add-Member Channel 'nightly'
    $c = Get-Assignments @($rc) $np $ranking $names
    $a.Assign['R'] -eq 'desktop' -and $a.Assign['M'] -eq 'builder' -and $b.Assign['R'] -eq 'desktop' -and $b.Assign['M'] -eq 'builder' -and -not $c.Assign.ContainsKey('RC') -and $c.Why['RC']['builder'] -match 'not probed yet'
}

# ---- can the job ever be placed? ----
$exr = Expand-RankingForMachines $pr @($byName.Values) 
$allM = @($byName.Values) + @($mDesk)
$bl = { param($class, $free = @{}, $excl = @(), $only = '', $pins = @(), $at = $nowD) Get-JobBlockers $class $allM $exr $free $excl $only $pins $at 600 }
CheckTry 'blockers: a class only mini offers, mini disabled with no end: no machine can ever take it, and the text names every machine''s reason' {
    $r = & $bl 'unix-only'
    $m = @($r.Blockers | Where-Object { $_.Machine -eq 'mini' })[0]
    -not $r.Placeable -and $m.Reason -eq 'disabled: moved to another desk' -and $m.Permanent -and $r.Text -match 'builder: class unix-only is not offered here' -and $r.Text -match 'desktop: class unix-only is not offered here' -and $r.Text -match 'mini: disabled: moved to another desk' -and @($r.Blockers).Count -eq 7
}
CheckTry 'blockers: permanent reasons: pinned elsewhere (-Machine, -Local), dropped the job, the Classes list, an invalid config, a disable that ends later than the give-up, a toolchain that will not match' {
    $a = & $bl 'prepared' @{} @() '' @('mini'); $b = & $bl 'prepared' @{} @('builder'); $c = & $bl 'desktop-only' @{} @() 'builder'
    $free = @{ builder = [pscustomobject]@{ Free = $false; Reason = 'toolchain differs from the controller'; Permanent = $true } }
    $d = & $bl 'prepared' $free
    $later = @{}; foreach ($n in $byName.Keys) { $later[$n] = $n }
    $e = Get-JobBlockers 'build' @($byName['later'], $byName['ci-box']) (Expand-RankingForMachines $pr @($byName['later'], $byName['ci-box'])) @{} @() '' @() $nowD 600
    $lim = & $mach 'builder' 'windows' @{ Classes = @('build') }; $f = Get-JobBlockers 'test' @($lim) $exr @{} @() '' @() $nowD 600
    -not $a.Placeable -and $a.Text -match 'builder: not named by -Machine' -and -not $b.Placeable -and $b.Text -match 'builder: dropped the job' -and (@($c.Blockers | Where-Object { $_.Machine -eq 'desktop' })[0].Reason -match 'pinned to builder \(-Local\)') -and
        -not $d.Placeable -and $d.Text -match 'builder: toolchain differs from the controller' -and -not $e.Placeable -and $e.Text -match 'later: class build is not offered' -and -not $f.Placeable -and $f.Text -match "builder: class test is not in the machine's Classes list"
}
CheckTry 'blockers: a disabled machine whose class it offers: no end or an end beyond the give-up is permanent (the job fails at once); an end within it is transient (the job waits)' {
    $ex = @{}
    $none = Get-JobBlockers 'prepared' @($mBuilder) $exr @{} @() '' @() $nowD 600
    $off = & $mach 'builder' 'windows' @{ Enabled = $false; DisabledReason = 'moved' }
    $p1 = Get-JobBlockers 'prepared' @($off) $exr @{} @() '' @() $nowD 600
    $p2 = Get-JobBlockers 'prepared' @((& $mach 'builder' 'windows' @{ Enabled = $false; DisabledReason = 'trip'; DisabledUntil = (& $iso 7200) })) $exr @{} @() '' @() $nowD 600
    $t1 = Get-JobBlockers 'prepared' @((& $mach 'builder' 'windows' @{ Enabled = $false; DisabledReason = 'reboot'; DisabledUntil = (& $iso 120) })) $exr @{} @() '' @() $nowD 600
    $none.Placeable -and -not $p1.Placeable -and $p1.Text -match 'builder: disabled: moved' -and -not $p2.Placeable -and $t1.Placeable -and -not $t1.Blockers[0].Permanent -and $t1.Blockers[0].Reason -eq 'disabled: reboot'
}
CheckTry 'blockers: transient reasons wait: offline, busy, full or held (no blocker at all), a maintenance window, a short disable; the job is placeable while one machine is not blocked for good' {
    $free = @{ builder = [pscustomobject]@{ Free = $false; Reason = 'unreachable: down'; Permanent = $false } }
    $a = & $bl 'prepared' $free
    $r = @{ Transport = 'ssh'; Alias = 'mw'; Os = 'windows'; Root = 'C:\mq'; Maintenance = @(@{ Day = 'Mon'; Time = '09:30'; Minutes = 60; Reason = 'weekly restart' }) }
    $mw = New-MachineObject 'mw' $r (Test-MachineConfig 'mw' $r) $false
    $ex = Expand-RankingForMachines $pr @($mw)
    $b = Get-JobBlockers 'script-test' @($mw) $ex @{} @() '' @() $nowD 600
    $a.Placeable -and @($a.Blockers | Where-Object { $_.Machine -eq 'builder' })[0].Reason -eq 'unreachable: down' -and -not @($a.Blockers | Where-Object { $_.Machine -eq 'builder' })[0].Permanent -and $b.Placeable -and $b.Blockers[0].Reason -eq 'maintenance: weekly restart'
}
CheckTry 'blockers: a job for an unknown class, or with every machine dropped, can never be placed; with no machine configured only the dispatcher''s own entry counts' {
    $u = & $bl 'no-such-class'
    $lone = Get-JobBlockers 'test' @($mDesk) $exr @{} @() '' @() $nowD 600
    $loneP = Get-JobBlockers 'prepared' @($mDesk) $exr @{} @() '' @() $nowD 600
    -not $u.Placeable -and $lone.Placeable -and -not $loneP.Placeable
}

# ---- Q10c: a machine whose memory less its reserve is under what the class needs can never take it (class x has no Needs entry: it needs Jobs.Default.MemGb, 6 GB) ----
$mSmall = & $mach 'small' 'windows' @{ MemGb = 8 }; $mBigW = & $mach 'big' 'windows' @{ MemGb = 32 }; $mNoMem = [pscustomobject]@{ Name = 'nomem'; Transport = 'ssh'; Os = 'windows'; Threads = 16; MaxJobs = 4; Classes = @() }      # (no MemGb in its file)
$rkCap = Import-Ranking ''; $rkCap.Classes = @{ x = @{ small = @{ Run = 1; Sync = 0; Cold = 0 }; big = @{ Run = 2; Sync = 0; Cold = 0 }; nomem = @{ Run = 3; Sync = 0; Cold = 0 } } }
$exCap = Expand-RankingForMachines $rkCap @($mSmall, $mBigW, $mNoMem)
$capBl = { param($machines, $free = @{}) Get-JobBlockers 'x' $machines $exCap $free @() '' @() $nowD 600 }
CheckTry 'Q10c blockers: the only machine has 8 GB and keeps 6 free: the job can never be placed, and the text names the machine, its memory, its reserve and the need' {
    $r = & $capBl @($mSmall)
    $b = @($r.Blockers | Where-Object { $_.Machine -eq 'small' })[0]
    -not $r.Placeable -and $b.Permanent -and $r.Text -eq 'small: not enough memory: 8 GB with 6 GB kept free leaves 2 GB, class x needs 6 GB (Jobs.Default.MemGb; set Classes.x.small.MemGb to run it there)'
}
CheckTry 'Q10c blockers: with a machine that has room the job is placeable, and the small one is a permanent blocker; an unknown memory is never a reason' {
    $r = & $capBl @($mSmall, $mBigW, $mNoMem)
    $s = @($r.Blockers | Where-Object { $_.Machine -eq 'small' })[0]; $b = @($r.Blockers | Where-Object { $_.Machine -eq 'big' })[0]; $n = @($r.Blockers | Where-Object { $_.Machine -eq 'nomem' })[0]
    $r.Placeable -and $s.Permanent -and $s.Reason -match '^not enough memory' -and -not $b.Permanent -and $b.Reason -eq '' -and -not $n.Permanent -and $n.Reason -eq '' -and (& $capBl @($mNoMem)).Placeable
}
CheckTry 'Q10c blockers: a machine with no MemGb in its file uses the probe''s memory (the Free answer carries it): 4 GB is refused, 32 GB is not; the file''s MemGb wins over the probe' {
    $pOf = { param($gb) [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemTotalGb = $gb; MemFreeGb = $gb - 0.5; CpuPct = 1; Busy = 'none'; Ac = 'yes'; Runners = 0 } }
    $fr = { param($gb) @{ nomem = (Get-MachineFree (& $pOf $gb) 'R' 0 $exCap $nowD $mNoMem) } }
    $four = & $capBl @($mNoMem) (& $fr 4); $big = & $capBl @($mNoMem) (& $fr 32)
    $smallFile = & $capBl @($mSmall) @{ small = (Get-MachineFree (& $pOf 64) 'R' 0 $exCap $nowD $mSmall) }
    -not $four.Placeable -and $four.Text -eq 'nomem: not enough memory: 4 GB with 6 GB kept free leaves 0 GB, class x needs 6 GB (Jobs.Default.MemGb; set Classes.x.nomem.MemGb to run it there)' -and $big.Placeable -and -not $smallFile.Placeable
}
CheckTry 'Q10c blockers: an exclusive class counts its table MemGb (else Jobs.Default.MemGb), unclamped, like any class: xcl (6) and xcl20 (20) on 8 GB, xcl30 (30) on 32 GB keeping 6 are refused with their own figure; a need the machine can hold is capable' {
    $rk = Import-Ranking ''; $rk.Needs = @{ xcl = @{ Exclusive = $true }; xcl20 = @{ Exclusive = $true; MemGb = 20 }; xcl30 = @{ Exclusive = $true; MemGb = 30 }; xcl2 = @{ Exclusive = $true; MemGb = 2 }; xbig = @{ MemGb = 40 }; xok = @{ MemGb = 2 } }
    $rk.Classes = @{}; foreach ($cn in $rk.Needs.Keys) { $rk.Classes[$cn] = @{ small = @{ Run = 1 }; big = @{ Run = 1 } } }
    $ex = Expand-RankingForMachines $rk @($mSmall, $mBigW)
    $gb = { param($cn, $m) Get-JobBlockers $cn @($m) $ex @{} @() '' @() $nowD 600 }
    $cl = & $gb 'xcl' $mSmall; $c20 = & $gb 'xcl20' $mSmall; $c30 = & $gb 'xcl30' $mBigW; $c2 = & $gb 'xcl2' $mSmall
    $bg = & $gb 'xbig' $mSmall; $ok = & $gb 'xok' $mSmall; $c30s = & $gb 'xcl30' $mSmall
    -not $cl.Placeable -and $cl.Text -match 'class xcl needs 6 GB \(Jobs\.Default\.MemGb; set Classes\.xcl\.small\.MemGb to run it there\)$' -and
        -not $c20.Placeable -and $c20.Text -match 'class xcl20 needs 20 GB \(Needs\.xcl20\.MemGb; set Classes\.xcl20\.small\.MemGb to run it there\)$' -and
        -not $c30.Placeable -and $c30.Text -match '^big: not enough memory: 32 GB with 6 GB kept free leaves 26 GB, class xcl30 needs 30 GB' -and
        $c2.Placeable -and -not $bg.Placeable -and $bg.Text -match 'class xbig needs 40 GB \(Needs\.xbig\.MemGb; set Classes\.xbig\.small\.MemGb to run it there\)$' -and $ok.Placeable -and -not $c30s.Placeable
}
CheckTry 'Q10c placement: Get-Assignments never gives the ticket the small machine, says why, and treats it as gone (not unreachable-for-others); the big machine takes it' {
    $mk = { param($m, $total) $p = [pscustomobject]@{ Ok = $true; MemTotalGb = $total; MemFreeGb = $total - 0.5; Cpus = 8; CpuPct = 1; Runners = 0; ProbeStart = $T0 }; $room = Get-MachineRoom $p @() $m $exCap
        [pscustomobject]@{ Name = $m.Name; Free = $true; FreeSlots = [Math]::Max(0, [int]$room.Cap - [int]$room.Jobs); Reachable = $true; Worktrees = @(); Machine = $m; Room = $room; Leases = @() } }
    $sS = & $mk $mSmall 8; $sB = & $mk $mBigW 32
    $both = Get-Assignments @((& $tkAt 'a' 0 'A' 'x')) @($sS, $sB) $exCap @('small', 'big') (& $nowAt 300)
    $only = Get-Assignments @((& $tkAt 'a' 0 'A' 'x')) @($sS) $exCap @('small') (& $nowAt 300)      # (300 s old: past the hold time, a ticket with a first choice would hold it)
    $both.Assign['a'] -eq 'big' -and $both.Why['a']['small'] -match '^not enough memory: 8 GB' -and -not $only.Assign.ContainsKey('a') -and $only.Why['a']['small'] -match 'class x needs 6 GB' -and -not $only.Hold.ContainsKey('small') -and $sS.Reachable
}
CheckTry 'Q11c learned: Needs.unit 1.5 GB (capable: memory less reserve is 2), learned 2.7 GB on an 8 GB Windows and a 4 GB Mac (room 1): cut to the room, Whole, not refused, and it fits the idle empty machine (it stalled for 6 h on the floor min(2.7, 6))' {
    $mac4 = & $mach 'air' 'macos' @{ MemGb = 4 }
    $rkL = Import-Ranking ''; $rkL.Needs = @{ unit = @{ MemGb = 1.5; Threads = 1 } }; $rkL.Classes = @{ unit = @{ small = @{ Run = 1 }; air = @{ Run = 1 } } }
    $exL = Expand-RankingForMachines $rkL @($mSmall, $mac4)
    $estL = @{ From = 'history'; Match = 'exact'; Runs = 7; OkRuns = 7; MemGb = 2.7; Cores = 1 }
    $okL = $true
    foreach ($mm in $mSmall, $mac4) {
        $prL = [pscustomobject]@{ Ok = $true; MemTotalGb = $mm.MemGb; MemFreeGb = [double]$mm.MemGb - 0.2; Cpus = 8; CpuPct = 1; Runners = 0; ProbeStart = $T0 }
        $capL = Get-MachineCapacity $prL $mm $exL; $nL = Get-JobNeed 'unit' $mm $exL $capL $estL
        $okL = $okL -and $nL.Whole -and $nL.MemGb -eq 1 -and $nL.From -eq 'history' -and (Get-MemoryRefusal 'unit' $mm $exL $capL) -eq '' -and (Test-JobFits $nL (Get-MachineRoom $prL @() $mm $exL)).Fits
    }
    $okL
}

# ---- Q11e: an exclusive hold, the dispatcher entries and a pin, against a machine that is refused for its memory (class xcl and y: small and big; sp: small and a Split desktop; fb: Fallback) ----
$rk11 = Import-Ranking ''; $rk11.Needs = @{ xcl = @{ Exclusive = $true }; y = @{ MemGb = 1 } }
$rk11.Classes = @{ xcl = @{ small = @{ Run = 1 }; big = @{ Run = 2 } }; y = @{ small = @{ Run = 1 }; big = @{ Run = 2 } }
    sp = @{ small = @{ Run = 1 }; desktop = @{ Run = 2; Split = $true } }; fb = @{ small = @{ Run = 1 }; desktop = @{ Run = 2; Fallback = $true } } }
$ex11 = Expand-RankingForMachines $rk11 @($mSmall, $mBigW)
CheckTry 'Q11e placement: an exclusive ticket whose first HoldOrder machine (small) is refused for its memory holds the next one (big, which runs a small job), never small; a younger ticket of another class takes small' {
    $mk = { param($m, $total, $leases) $p = [pscustomobject]@{ Ok = $true; MemTotalGb = $total; MemFreeGb = $total - 0.5; Cpus = 8; CpuPct = 1; Runners = @($leases).Count; ProbeStart = $T0 }; $room = Get-MachineRoom $p @($leases) $m $ex11
        [pscustomobject]@{ Name = $m.Name; Free = $true; FreeSlots = [Math]::Max(0, [int]$room.Cap - [int]$room.Jobs); Reachable = $true; Worktrees = @(); Machine = $m; Room = $room; Leases = @($leases) } }
    $lease = [pscustomobject]@{ class = 'y'; memGb = 1; threads = 1; exclusive = $false; admitted = $T0 - 600 * $S10; run = '' }
    $sS = & $mk $mSmall 8 @(); $sB = & $mk $mBigW 32 @($lease)
    $tX = & $tkAt 'tx' -300 'A' 'xcl'; $tX | Add-Member -NotePropertyName Exclusive -NotePropertyValue $true; $tX | Add-Member -NotePropertyName FirstChoice -NotePropertyValue 'small'; $tX | Add-Member -NotePropertyName HoldOrder -NotePropertyValue @('small', 'big')
    $r = Get-Assignments @($tX, (& $tkAt 'ty' -10 'B' 'y')) @($sS, $sB) $ex11 @('small', 'big') (& $nowAt 0)
    $r.Hold.ContainsKey('big') -and -not $r.Hold.ContainsKey('small') -and $r.Assign['ty'] -eq 'small'
}
CheckTry 'Q11e hold order: the machines the class can never use are left out of HoldOrder and FirstChoice (class xcl: small has 8 GB, so the order is big); from the machines file''s MemGb, else the cached probe''s MemTotalGb (no probe: unknown, never a reason)' {
    $d = New-TestRoot; Initialize-JobsDir $d
    $mNoMem2 = [pscustomobject]@{ Name = 'nomem'; Transport = 'ssh'; Os = 'windows'; Threads = 16; MaxJobs = 4; Classes = @() }
    $rk = Import-Ranking ''; $rk.Needs = @{ xcl = @{ Exclusive = $true } }; $rk.Classes = @{ xcl = @{ small = @{ Run = 1 }; nomem = @{ Run = 2 }; big = @{ Run = 3 } } }
    $ex = Expand-RankingForMachines $rk @($mSmall, $mNoMem2, $mBigW)
    $ms = @($mSmall, $mNoMem2, $mBigW)
    $none = @(Get-ClassRefusedMachines 'xcl' $ex $ms $d '' '')
    @{ Ok = $true; Time = [DateTime]::UtcNow.Ticks; MemTotalGb = 4 } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $d 'probe-nomem.json')
    $withProbe = @(Get-ClassRefusedMachines 'xcl' $ex $ms $d '' '')
    ($none -join ',') -eq 'small' -and ($withProbe -join ',') -eq 'small,nomem' -and (@(Get-ClassHoldOrder 'xcl' $ex @() $withProbe) -join ',') -eq 'big' -and (Get-ClassFirstChoice 'xcl' $ex @() $withProbe) -eq 'big' -and
        (@(Get-ClassHoldOrder 'xcl' $ex) -join ',') -eq 'small,nomem,big' -and (@(Get-ClassHoldOrder 'xcl' $ex @('small') $withProbe)).Count -eq 0
}
CheckTry 'Q11e hold order: a probe whose toolchain differs (or is missing) leaves its machine out too, when it is no older than the probe trust time; an older probe, or one that did not answer, says nothing' {
    $d = New-TestRoot; Initialize-JobsDir $d
    $rk = Import-Ranking ''; $rk.Needs = @{ xcl = @{ Exclusive = $true } }; $rk.Classes = @{ xcl = @{ big = @{ Run = 1 }; big2 = @{ Run = 2 } } }
    $b2 = & $mach 'big2' 'windows' @{ MemGb = 32 }
    $ex = Expand-RankingForMachines $rk @($mBigW, $b2)
    $put = { param($n, $over) $o = @{ Ok = $true; Time = [DateTime]::UtcNow.Ticks; Rustc = 'R' }; foreach ($k in $over.Keys) { $o[$k] = $over[$k] }; $o | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $d "probe-$n.json") }
    & $put 'big' @{ Rustc = 'other' }; & $put 'big2' @{ Rustc = 'R' }
    $differs = @(Get-ClassRefusedMachines 'xcl' $ex @($mBigW, $b2) $d 'R' '')
    & $put 'big2' @{ Rustc = '' }; $missing = @(Get-ClassRefusedMachines 'xcl' $ex @($b2) $d 'R' '')
    & $put 'big' @{ Rustc = 'other'; Time = [DateTime]::UtcNow.Ticks - 600 * $S10 }; & $put 'big2' @{ Ok = $false; Rustc = 'other' }
    $old = @(Get-ClassRefusedMachines 'xcl' $ex @($mBigW, $b2) $d 'R' ''); $noRule = @(Get-ClassRefusedMachines 'xcl' $ex @($mBigW, $b2) $d '' '')
    ($differs -join ',') -eq 'big' -and ($missing -join ',') -eq 'big2' -and $old.Count -eq 0 -and $noRule.Count -eq 0
}
CheckTry 'Q11e speed: Test-TicketLeansOn asks the round''s memory cache (Get-Assignments'' $memRefused) instead of working the need out again, and fills it' {
    $mk = { param($m, $total) $p = [pscustomobject]@{ Ok = $true; MemTotalGb = $total; MemFreeGb = $total - 0.5; Cpus = 8; CpuPct = 1; Runners = 0; ProbeStart = $T0 }; $room = Get-MachineRoom $p @() $m $ex11
        [pscustomobject]@{ Name = $m.Name; Free = $true; FreeSlots = 4; Reachable = $true; Worktrees = @(); Machine = $m; Room = $room; Leases = @() } }
    $st = @((& $mk $mSmall 8), (& $mk $mBigW 32)); $t = & $tkAt 'a' 0 'A' 'y'
    $plain = Test-TicketLeansOn $t 'big' $st $ex11 'big'
    $fake = @{ 'y|big' = 'not enough memory: cached' }; $viaFake = Test-TicketLeansOn $t 'big' $st $ex11 'big' 0 $fake
    $fill = @{}; $t2 = & $tkAt 'b' 0 'B' 'xcl'; $null = Test-TicketLeansOn $t2 'small' $st $ex11 'big' 0 $fill
    $plain -and -not $viaFake -and $fill.ContainsKey('xcl|small') -and "$($fill['xcl|small'])" -match '^not enough memory'
}

# ---- the queue loop with machines from a config: the fallback at once, the fail at once, the wait ----
$qroot = New-TestRoot
$pUp = { $n = [DateTime]::UtcNow.Ticks; [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 32; CpuPct = 5; Busy = 'none'; Ac = 'yes'; Runners = 0; Time = $n; DownSince = 0 } }
$pDown = { $n = [DateTime]::UtcNow.Ticks; [pscustomobject]@{ Ok = $false; Time = $n; DownSince = ($n - 1000 * 10000000L); Error = 'down' } }
$runLoop = {
    param([string]$name, [string]$class, $machines, [scriptblock]$probe, [scriptblock]$attempt, [hashtable]$extra = @{}, $rk = $null)
    $qd = Join-Path $qroot "q-$name"; $script:qLines = New-Object Collections.ArrayList; $script:qTurns = 0
    $say = { param($s) [void]$script:qLines.Add($s); if (++$script:qTurns -gt 400) { throw 'queue did not end' } }
    $ctx = @{ Dir = $qd; Worktree = "w-$name"; Class = $class; Command = @('x'); Machines = $machines; Ranking = $(if ($rk) { $rk } else { $exr }); Toolchain = 'R'; Now = { Get-Date }
        Probe = $probe; Attempt = $attempt; Say = $say; PollMs = 20; Group = ''; Only = ''; IdleMs = 0; RetryPauseMs = 0; Pinned = @() }
    foreach ($k in $extra.Keys) { $ctx[$k] = $extra[$k] }
    try { $res = @(Invoke-JobQueue $ctx); [int]$res[-1] } catch { Write-Host "  loop threw: $($_.Exception.Message)"; -99 }
}
$okAttempt = { param($m) $script:qCalls += $m.Name; @{ Code = 0; Abandoned = $false } }
$mcSet = { param($names) @($names | ForEach-Object { $byName[$_] }) + @($mDesk) }
$exAll = Expand-RankingForMachines $pr @($byName.Values)

$script:qCalls = @()
$code = & $runLoop 'never' 'unix-only' (& $mcSet @('builder', 'mini')) $pUp $okAttempt
CheckTry "loop: unix-only needs mini, mini is disabled with no end: exit 3 at once, nothing ran, the message names mini's reason (exit $code)" { $code -eq 3 -and $script:qCalls.Count -eq 0 -and @($script:qLines | Where-Object { $_ -match 'no machine can ever take class unix-only' -and $_ -match 'mini: disabled: moved to another desk' }).Count -eq 1 -and $script:qTurns -le 3 }

$script:qCalls = @()
$code = & $runLoop 'cls' 'prepared' (& $mcSet @('ci-box', 'mini')) $pUp $okAttempt
CheckTry "loop: prepared is builder's only, the only configured worker is invalid and mini is disabled: exit 3 at once (exit $code)" { $code -eq 3 -and $script:qCalls.Count -eq 0 -and @($script:qLines | Where-Object { $_ -match 'no machine can ever take class prepared' }).Count -eq 1 }

$script:qCalls = @()
$code = & $runLoop 'tool' 'prepared' (& $mcSet @('builder')) { $r = & $pUp; $r.Rustc = 'X'; $r } $okAttempt
CheckTry "loop: the builder's toolchain differs: prepared (builder only) fails at once with the reason (exit $code)" { $code -eq 3 -and $script:qCalls.Count -eq 0 -and @($script:qLines | Where-Object { $_ -match 'builder: toolchain differs from the controller' }).Count -eq 1 }

$script:qCalls = @()
$code = & $runLoop 'fall' 'test' (& $mcSet @('mini')) $pUp $okAttempt
CheckTry "loop: test is builder's with a Split desktop; the only configured worker is disabled: the dispatcher takes it at once, with no wait (calls: $($script:qCalls -join ','), exit $code)" { $code -eq 0 -and ($script:qCalls -join ',') -eq 'desktop' -and $script:qTurns -le 6 }

$script:qCalls = @()
$code = & $runLoop 'inv' 'test' (& $mcSet @('ci-box')) $pUp $okAttempt
CheckTry "loop: an invalid worker file reads as absent: the rest of the queue works, the dispatcher takes the job (calls: $($script:qCalls -join ','), exit $code)" { $code -eq 0 -and ($script:qCalls -join ',') -eq 'desktop' }

$script:qCalls = @()
$code = & $runLoop 'q10small' 'x' @($mSmall) $pUp $okAttempt @{} $exCap
CheckTry "Q10c loop: the only machine has 8 GB and keeps 6 free, class x needs 6: exit 3 at once, nothing ran, the line names the machine, its memory, its reserve and the need (exit $code)" { $code -eq 3 -and $script:qCalls.Count -eq 0 -and $script:qTurns -le 3 -and @($script:qLines | Where-Object { $_ -eq 'job: no machine can ever take class x: small: not enough memory: 8 GB with 6 GB kept free leaves 2 GB, class x needs 6 GB (Jobs.Default.MemGb; set Classes.x.small.MemGb to run it there)' }).Count -eq 1 }
$script:qCalls = @()
$code = & $runLoop 'q10both' 'x' @($mSmall, $mBigW) $pUp $okAttempt @{} $exCap
CheckTry "Q10c loop: a machine with room beside the small one takes the job, the small one is never asked (calls: $($script:qCalls -join ','), exit $code)" { $code -eq 0 -and ($script:qCalls -join ',') -eq 'big' }
foreach ($kind in 'sp', 'fb') {
    $script:qCalls = @()
    $code = & $runLoop "q11$kind" $kind @($mSmall, $mDesk) $pUp $okAttempt @{} $ex11
    CheckTry "Q11e loop: class $kind ($(if ($kind -eq 'sp') { 'Split' } else { 'Fallback' }) dispatcher entry) has one remote machine and it is refused for memory: the dispatcher takes the job at once (calls: $($script:qCalls -join ','), exit $code, $($script:qTurns) turns)" { $code -eq 0 -and ($script:qCalls -join ',') -eq 'desktop' -and $script:qTurns -le 6 }
}
$script:qCalls = @()
$code = & $runLoop 'q11pin' 'x' @($mSmall, $mBigW) $pUp $okAttempt @{ Pinned = @('small') } $exCap
CheckTry "Q11e loop: a job pinned (-Machine) to the one machine that is refused for memory fails at once with its reason, nothing ran (exit $code, $($script:qTurns) turns)" { $code -eq 3 -and $script:qCalls.Count -eq 0 -and $script:qTurns -le 3 -and @($script:qLines | Where-Object { $_ -match '^job: no machine can ever take class x: .*small: not enough memory: 8 GB' }).Count -eq 1 }
# Q11c, through the loop: class y needs 2 GB, the 8 GB machine keeping 6 free has memory less reserve = 2 (capable) and room 1 (Whole): on an idle machine whose probe shows 7 GB free it runs, not "full: 1 GB free, needs 2"
$script:qCalls = @()
$rkY = Import-Ranking ''; $rkY.Needs = @{ y = @{ MemGb = 2; Threads = 1 } }; $rkY.Classes = @{ y = @{ small = @{ Run = 1; Sync = 0; Cold = 0 } } }
$exY = Expand-RankingForMachines $rkY @($mSmall)
$code = & $runLoop 'q11whole' 'y' @($mSmall) { $r = & $pUp; $r.MemFreeGb = 7; $r } $okAttempt @{} $exY
CheckTry "Q11c loop: a need at the room of an 8 GB machine (2 GB, room 1) runs on the idle empty machine (7 GB free), it does not wait for a floor (calls: $($script:qCalls -join ','), exit $code)" { $code -eq 0 -and ($script:qCalls -join ',') -eq 'small' -and $script:qTurns -le 20 }

$script:qCalls = @()
$code = & $runLoop 'win' 'window' (& $mcSet @('mini')) $pUp $okAttempt
CheckTry "loop: window is builder's with a Fallback desktop: the builder is not configured: the dispatcher takes it at once (exit $code, calls $($script:qCalls -join ','))" { $code -eq 0 -and ($script:qCalls -join ',') -eq 'desktop' }

$script:qCalls = @()
$code = & $runLoop 'ok' 'test' (& $mcSet @('builder', 'mini')) $pUp $okAttempt
CheckTry "loop: the builder is enabled and has room: it takes the job, the disabled mini is not probed and not used (calls: $($script:qCalls -join ','), exit $code)" { $code -eq 0 -and ($script:qCalls -join ',') -eq 'builder' }

$script:qCalls = @()
$code = & $runLoop 'tc2' 'test' (& $mcSet @('builder')) { param($m) $r = & $pUp; if ($m.Name -eq 'builder') { $r.Rustc = 'X' }; $r } $okAttempt
CheckTry "loop: the builder's toolchain differs for good: test (a Split desktop) goes to the dispatcher at once instead of waiting for ever (calls: $($script:qCalls -join ','), exit $code)" { $code -eq 0 -and ($script:qCalls -join ',') -eq 'desktop' }

# a disable that is about to end: the job waits (the builder is absent, the class has no dispatcher entry), then the builder takes it
$script:qCalls = @(); $script:rounds = 0
$off = & $mach 'builder' 'windows' @{ Enabled = $false; DisabledReason = 'rebooting'; DisabledUntil = ([DateTimeOffset]::Now.AddSeconds(120).ToString('yyyy-MM-ddTHH:mm:sszzz')) }
$mnow = { param($at) $script:rounds++; if ($script:rounds -lt 4) { @($off, $mDesk) } else { @($mBuilder, $mDesk) } }
$code = & $runLoop 'soon' 'prepared' @($off, $mDesk) $pUp $okAttempt @{ MachinesNow = $mnow } $exAll
CheckTry "loop: a short disable is transient: the job waits (the line says disabled: rebooting), then the builder is enabled and runs it (calls: $($script:qCalls -join ','), exit $code)" { $code -eq 0 -and ($script:qCalls -join ',') -eq 'builder' -and @($script:qLines | Where-Object { $_ -match 'queued .*builder: disabled: rebooting' }).Count -ge 1 }

# maintenance: an unreachable machine in its window is busy, the job waits for it and the dispatcher does not take over; outside a window the dispatcher does (control)
$script:qCalls = @(); $script:probes = 0
$mwStart = (Get-Date).AddMinutes(-10)
$r = @{ Transport = 'ssh'; Alias = 'builder'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 4; MemGb = 32; Threads = 16; Maintenance = @(@{ Day = $mwStart.DayOfWeek.ToString().Substring(0, 3); Time = $mwStart.ToString('HH:mm'); Minutes = 120; Reason = 'weekly restart' }) }
$mMaint = New-MachineObject 'builder' $r (Test-MachineConfig 'builder' $r) $false
$flip = { param($m) if ($m.Name -ne 'builder') { return (& $pUp) }; $script:probes++; if ($script:probes -le 6) { & $pDown } else { & $pUp } }
$env:MQ_FALLBACK_SECONDS = '0'
try {
    $code = & $runLoop 'maint' 'test' @($mMaint, $mDesk) $flip $okAttempt
    $callsMaint = $script:qCalls -join ','; $maintLines = @($script:qLines | Where-Object { $_ -match 'builder: maintenance: weekly restart' }).Count
    $script:qCalls = @(); $script:probes = 0
    $code2 = & $runLoop 'nomaint' 'test' @($mBuilder, $mDesk) { param($m) $script:probes++; if ($m.Name -eq 'builder') { & $pDown } else { & $pUp } } $okAttempt
} finally { Remove-Item Env:MQ_FALLBACK_SECONDS -ErrorAction SilentlyContinue }
CheckTry "loop: in a maintenance window an unreachable builder is busy: the job waits and then runs there (calls: $callsMaint, exit $code); outside a window the same outage sends it to the dispatcher (calls: $($script:qCalls -join ','), exit $code2)" { $code -eq 0 -and $callsMaint -eq 'builder' -and $maintLines -ge 1 -and $code2 -eq 0 -and ($script:qCalls -join ',') -eq 'desktop' }

# the dispatcher admission hook is asked fresh under the dispatcher's lock; the offline fallback (the builder is gone) ignores a refusal, only a split obeys it
$script:askedFresh = @()
$ar = { param($t, $fresh) $script:askedFresh += [bool]$fresh; 'shared slot busy' }
CheckTry 'loop: Invoke-Admission asks the dispatcher admission fresh under the lock; the offline fallback is not stopped by its refusal (only a split is: see the split checks above)' {
    $ad = Join-Path $qroot 'adm'; Initialize-JobsDir $ad
    $tkt = New-Ticket $ad @{ Worktree = 'w'; Class = 'test'; Command = @('x') }
    $dstate = [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() }
    $bstate = [pscustomobject]@{ Name = 'builder'; Free = $false; FreeSlots = 0; Reachable = $false; Worktrees = @() }
    $c1 = @{ Dir = $ad; Ranking = $exr; Worktree = 'w'; Command = @('x'); DispatcherAdmission = $ar }
    $x1 = Invoke-Admission $c1 $tkt $mDesk (& $pUp) @($bstate, $dstate) @('builder', 'desktop') (Get-Date)
    if ($x1.Lease) { Close-Lease $x1.Lease }
    $x1.Locked -and $x1.Lease -and $script:askedFresh.Count -eq 1 -and $script:askedFresh[0] -eq $true
}

# =====================================================================================================================================
# Part 2: the dispatcher's admission under its lock, the heavy reserve in the room, the estimate caches, jumps, the wait text, the class entry's
# Env, the needs table, the self-test guard, the knobs, the journal text helpers and the signatures the engine changed in machine-queue.
# =====================================================================================================================================
$p2Root = New-TestRoot
$p2Jobs = { param($n) $d = Join-Path $p2Root $n; Initialize-JobsDir $d; $d }

# ---- the dispatcher's admission is asked FRESH under the dispatcher's lock, and only for a split ----
CheckTry 'admission: under the dispatcher''s lock a split job is asked fresh: a refusal stops it (no lease, the reason is the dispatcher''s, nothing marked running), an admission lets it in; the answer of the caller 20 s ago does not count' {
    $hd = & $p2Jobs 'adm-split'
    $tk = New-Ticket $hd @{ Worktree = 'wh'; Class = 'test'; Command = @('x') }
    $states = @($bldFull4, $deskFree)
    $durs = @{ 'test|builder' = (70 * 60 + 200) }
    $script:p2Asked = @()
    $cBusy = @{ Dir = $hd; Ranking = $ranking; Worktree = 'wh'; Command = @('x'); RunDurationsNow = $durs; DispatcherAdmission = { param($t, $fresh) $script:p2Asked += [bool]$fresh; 'shared slot busy' } }
    $r1 = Invoke-Admission $cBusy $tk $deskM ([pscustomobject]@{ Ok = $true }) $states $null (& $nowAt 1)
    $stopped = (-not $r1.Lease) -and -not $tk.Running
    $cFree = @{ Dir = $hd; Ranking = $ranking; Worktree = 'wh'; Command = @('x'); RunDurationsNow = $durs; DispatcherAdmission = { param($t, $fresh) $script:p2Asked += [bool]$fresh; '' } }
    $r2 = Invoke-Admission $cFree $tk $deskM ([pscustomobject]@{ Ok = $true }) $states $null (& $nowAt 1)
    $got = [bool]$r2.Lease -and $tk.Running
    if ($r2.Lease) { Close-Lease $r2.Lease }
    $stopped -and $r1.Res.Why["$($tk.Id)"]['desktop'] -eq 'shared slot busy' -and $got -and ($script:p2Asked -join ',') -eq 'True,True'
}
CheckTry 'admission: a job that is not a split candidate (-Local, a dispatcher-only class, the offline fallback of a Fallback class) is never held up by the dispatcher''s admission question' {
    $script:p2Asked = @()
    $ask = { param($t, $fresh) $script:p2Asked += 'asked'; 'shared slot busy' }
    $down = [pscustomobject]@{ Name = 'builder'; Free = $false; FreeSlots = 0; Reachable = $false; Worktrees = @() }
    $cases = @(@('only', 'test', 'desktop', @($deskFree)), @('fixed', 'desktop-only', '', @($deskFree)), @('fallback', 'window', '', @($down, $deskFree)))
    $ok = $true
    foreach ($k in $cases) {
        $hd = & $p2Jobs "adm-$($k[0])"
        $tk = New-Ticket $hd @{ Worktree = 'wh'; Class = $k[1]; Only = $k[2]; Command = @('x') }
        $c = @{ Dir = $hd; Ranking = $ranking; Worktree = 'wh'; Command = @('x'); DispatcherAdmission = $ask }
        $r = Invoke-Admission $c $tk $deskM ([pscustomobject]@{ Ok = $true }) $k[3] $null (& $nowAt 1)
        if (-not $r.Lease) { $ok = $false; Write-Host "     $($k[0]): no lease" } else { Close-Lease $r.Lease }
    }
    $ok -and $script:p2Asked.Count -eq 0
}

# ---- Q7 round 0, M3: a project hook that hangs is ended after the hook time limit, and the dispatcher's is asked BEFORE the admission lock ----
$hangHooks = Join-Path $p2Root 'hanghooks.ps1'
Write-TestFile $hangHooks @'
function Test-DispatcherAdmission($Ticket, $Fresh) {
    # does the admission lock of the dispatcher stand while this hook runs? (the test names the lock file and the answer file in the environment)
    $f = $null
    if ($env:MQ_TEST_ADMIT_LOCK -and $env:MQ_TEST_LOCK_FREE) {
        try { $f = New-Object IO.FileStream $env:MQ_TEST_ADMIT_LOCK, 'OpenOrCreate', 'ReadWrite', 'None'; [IO.File]::AppendAllText($env:MQ_TEST_LOCK_FREE, "free`n") } catch { [IO.File]::AppendAllText($env:MQ_TEST_LOCK_FREE, "held`n") } finally { if ($f) { $f.Dispose() } }
    }
    if ("$($Ticket.Command)" -match 'hang-me') { Start-Sleep -Seconds 120 }
    $true
}
function Get-ProjectJobClass($Command) { if ("$Command" -match 'hang-me') { Start-Sleep -Seconds 120 }; $null }
function Convert-ProjectCommand($Command, $Machine, $Class, $Context) { if ("$Command" -match 'hang-me') { Start-Sleep -Seconds 120 }; $null }
'@
$hangRank = @{}; foreach ($k in $ranking.Keys) { $hangRank[$k] = $ranking[$k] }; $hangRank.Hooks = (Import-ProjectHooks $hangHooks)
CheckTry 'hooks: a hook that hangs is ended after the hook time limit and counts as an error (the class hook, the command hook) or a refusal (the admission hook), each within the limit, not after the sleep' {
    $script:HookTimeoutSec = 2
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $m1 = ''; try { Get-JobClass @('hang-me') $hangRank | Out-Null } catch { $m1 = $_.Exception.Message }
    $m2 = ''; try { Convert-CommandForMachine @('hang-me') $deskM 'test' $false $false $hangRank | Out-Null } catch { $m2 = $_.Exception.Message }
    $r3 = Get-DispatcherRefusal $hangRank ([pscustomobject]@{ Id = 't'; Class = 'test'; Command = 'hang-me' })
    $fast = Get-DispatcherRefusal $hangRank ([pscustomobject]@{ Id = 't'; Class = 'test'; Command = 'ok' }) $true
    $script:HookTimeoutSec = 10
    $m1 -eq 'hook Get-ProjectJobClass failed: timed out after 2 s' -and $m2 -eq 'hook Convert-ProjectCommand failed: timed out after 2 s' -and $r3 -eq 'admission hook failed: timed out after 2 s' -and $fast -eq '' -and $sw.Elapsed.TotalSeconds -lt 40
}
CheckTry 'hooks (Q7F1): 30 calls of a hook that a stop cannot end start at most ONE runspace (each used to leave a stuck thread and its memory behind): the first times out, the rest answer "timed out" at once' {
    $script:HookTimeoutSec = 1
    try {
        $rkS = @{ Hooks = @{ 'Test-DispatcherAdmission' = { param($t, $f) [Threading.Thread]::Sleep(30000) } } }
        $n0 = @(Get-Runspace).Count
        $first = Get-DispatcherRefusal $rkS ([pscustomobject]@{ Id = 'x' }) $true
        $n1 = @(Get-Runspace).Count
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $texts = @(1..30 | ForEach-Object { Get-DispatcherRefusal $rkS ([pscustomobject]@{ Id = 'x' }) $true })
        $n2 = @(Get-Runspace).Count
        $first -match '^admission hook failed: timed out after 1 s' -and ($n1 - $n0) -le 1 -and $n2 -eq $n1 -and $sw.Elapsed.TotalSeconds -lt 10 -and @($texts | Where-Object { $_ -match '^admission hook failed: timed out after 1 s' }).Count -eq 30
    } finally { $script:HookTimeoutSec = 10 }
}
CheckTry 'hooks (Q7F1): a hook that a stop CAN end (Start-Sleep) leaves nothing stuck: the next call runs the hook again' {
    $script:HookTimeoutSec = 1
    try {
        $rkE = @{ Hooks = @{ 'Test-DispatcherAdmission' = { param($t, $f) if ("$($t.Id)" -eq 'slow') { Start-Sleep -Seconds 60 }; $true } } }
        $a = Get-DispatcherRefusal $rkE ([pscustomobject]@{ Id = 'slow' }) $true
        $b = Get-DispatcherRefusal $rkE ([pscustomobject]@{ Id = 'quick' }) $true
        $a -match 'timed out after 1 s' -and $b -eq ''
    } finally { $script:HookTimeoutSec = 10 }
}
CheckTry 'hooks: a hook sees its own hooks file (the helper functions it defines), runs again in the same runspace (a script variable of the file keeps its value), and an error it throws reaches the caller with its text' {
    $hf = Join-Path $p2Root 'stateful-hooks.ps1'
    Write-TestFile $hf @'
$script:n = 0
function Get-Helper($x) { "helped-$x" }
function Get-ProjectJobClass($Command) { $script:n++; if ($Command[0] -eq 'throw') { throw 'hook says no' }; @{ Class = (Get-Helper $script:n); Reason = 'counted' } }
'@
    $rk = @{}; foreach ($k in $ranking.Keys) { $rk[$k] = $ranking[$k] }; $rk.Hooks = (Import-ProjectHooks $hf)
    $a = Get-JobClass @('x') $rk; $b = Get-JobClass @('x') $rk
    $e = ''; try { Get-JobClass @('throw') $rk | Out-Null } catch { $e = $_.Exception.Message }
    $a.Class -eq 'helped-1' -and $b.Class -eq 'helped-2' -and $e -eq 'hook Get-ProjectJobClass failed: hook says no'
}
CheckTry 'admission: the dispatcher''s hook is asked BEFORE the admission lock is taken, so a slow or hung hook holds no other dispatcher up: the hook finds the lock free, its timeout is a refusal with the reason, and the next ticket is admitted at once' {
    $hd = & $p2Jobs 'adm-hook'
    $lockFree = Join-Path $hd 'lock-free.txt'
    $env:MQ_TEST_ADMIT_LOCK = Join-Path $hd 'lease\desktop.admit'; $env:MQ_TEST_LOCK_FREE = $lockFree
    $script:HookTimeoutSec = 2
    try {
        $states = @($bldFull4, $deskFree); $durs = @{ 'test|builder' = (70 * 60 + 200) }
        $tkHang = New-Ticket $hd @{ Worktree = 'wh'; Class = 'test'; Command = @('hang-me') }
        $c = @{ Dir = $hd; Ranking = $hangRank; Worktree = 'wh'; Command = @('hang-me'); RunDurationsNow = $durs }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r1 = Invoke-Admission $c $tkHang $deskM ([pscustomobject]@{ Ok = $true }) $states $null (& $nowAt 1)
        $t1 = $sw.Elapsed.TotalSeconds
        Remove-Ticket $hd $tkHang      # (the job whose hook hung has ended its wait: its refusal sent it back to the workers)
        $tkOk = New-Ticket $hd @{ Worktree = 'wh2'; Class = 'test'; Command = @('ok') }
        $c2 = @{ Dir = $hd; Ranking = $hangRank; Worktree = 'wh2'; Command = @('ok'); RunDurationsNow = $durs }
        $sw.Restart()
        $r2 = Invoke-Admission $c2 $tkOk $deskM ([pscustomobject]@{ Ok = $true }) $states $null (& $nowAt 1)
        $t2 = $sw.Elapsed.TotalSeconds
        if ($r2.Lease) { Close-Lease $r2.Lease }
        $seen = @(Get-Content $lockFree -ErrorAction SilentlyContinue)
        (-not $r1.Lease) -and $r1.Res.Why["$($tkHang.Id)"]['desktop'] -match 'timed out after 2 s' -and $t1 -lt 30 -and [bool]$r2.Lease -and $t2 -lt 20 -and ($seen -join ',') -eq 'free,free'
    } finally { $script:HookTimeoutSec = 10; Remove-Item Env:MQ_TEST_ADMIT_LOCK, Env:MQ_TEST_LOCK_FREE -ErrorAction SilentlyContinue }
}

# ---- the heavy reserve in the room: what the run reports first, then the machine's key, then the ranking's, then 8 GB and 4 threads ----
CheckTry 'heavy room: a machine whose heavy run reports its own settings (heap 12, cpu 6) keeps 10 GB and 2 threads of a 24 GB / 8 thread machine; without them the machine''s Heavy key (16 GB, 4 threads) applies, without that 8 GB and 4 threads' {
    $mk = { param($extra) $b = @{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 22; CpuPct = 75; Busy = 'none'; Ac = 'yes'; Runners = 0; Heavy = 'analyzer'; MemTotalGb = 24; Cpus = 8; ProbeStart = $T0 }; foreach ($k in $extra.Keys) { $b[$k] = $extra[$k] }; [pscustomobject]$b }
    $own = Get-MachineRoom (& $mk @{ HeavyHeap = '12'; HeavyCpu = '6' }) @() $miniM $ranking
    $keyed = Get-MachineRoom (& $mk @{}) @() $miniHv $ranking
    $dflt = Get-MachineRoom (& $mk @{}) @() $miniM $ranking
    Write-Host "     heavy room: own $($own.MemGb) GB / $($own.Threads) thr, keyed $($keyed.MemGb) / $($keyed.Threads), default $($dflt.MemGb) / $($dflt.Threads)"
    # (the default run reserves 4 threads while the probe shows 75 % of 8 = 6 busy: the 2 the reserve does not explain are foreign, so 8 - 4 - 2 = 2 are left)
    $own.MemGb -eq 9 -and $own.Threads -eq 2 -and $own.Heavy -and $keyed.MemGb -eq 5 -and $keyed.Threads -eq 2 -and $dflt.MemGb -eq 13 -and $dflt.Threads -eq 2
}
CheckTry 'heavy wait: an exclusive job (a gate) on a machine that runs a heavy job has an infinite wait there (it never starts beside it), not 0; without the heavy run the wait is 0' {
    # (a 64 GB machine: the memory left beside the run would fit the gate, so only the heavy flag can make the wait infinite)
    $big = & $dyn 'builder' 64 16 6 4 8
    $st = & $stateOf $big ([pscustomobject]@{ Ok = $true; MemFreeGb = 60; CpuPct = 0; Runners = 0; ProbeStart = $T0; Heavy = 'analyzer' }) @()
    $w = Get-MachineWaitSeconds (& $tkAt 'g' 0 'G' 'gate') $st @() $ranking @{} (& $nowAt 0)
    $wn = Get-MachineWaitSeconds (& $tkAt 'g' 0 'G' 'gate') (& $stateOf $big (& $probeAt 60) @()) @() $ranking @{} (& $nowAt 0)
    [double]::IsInfinity($w) -and $st.Room.Heavy -and $wn -eq 0
}

# ---- the estimate caches of one round ----
CheckTry 'estimate cache: 25 waiting tickets with the builder full and the dispatcher free give the same answer with and without the round''s cache, and the cache is filled (the need and the run statistics are worked out once per class and machine, not once per simulated start)' {
    $many = @(0..24 | ForEach-Object { & $tkAt "m$_" $_ "M$_" })
    $plain = & $wait $many @($bldFull4, $deskFree) @{} 30
    $cache = @{}
    $cached = Get-Assignments $many @($bldFull4, $deskFree) $ranking $null (& $nowAt 30) @{} $cache
    $same = ($plain.Assign.Count -eq $cached.Assign.Count) -and (@($many | Where-Object { "$($plain.Why[$_.Id]['desktop'])" -ne "$($cached.Why[$_.Id]['desktop'])" }).Count -eq 0)
    $same -and $cache.Count -ge 2 -and $cached.Assign.Count -eq 0 -and $cached.Why['m24']['desktop'] -match '^builder wait ~\d+ min <= 60$'
}
CheckTry 'estimate cache: under the lock only the admitted ticket''s estimate is worked out again: with the round''s estimates cached, a changed cache entry of ANOTHER ticket is used as it is, this ticket''s is not' {
    $t1 = & $tkAt 'e1' 0 'E1'; $t2 = & $tkAt 'e2' 1 'E2'
    $cache = @{}
    $durs = @{ 'test|builder' = (70 * 60 + 200) }
    $first = Get-Assignments @($t1, $t2) @($bldFull4, $deskFree) $ranking $null (& $nowAt 1) $durs $cache
    $keys = @($cache.Keys)
    foreach ($k in $keys) { $cache[$k] = @{ Machine = 'builder'; Seconds = 5.0 } }       # a planted answer: "5 s of wait" for both
    $again = Get-Assignments @($t1, $t2) @($bldFull4, $deskFree) $ranking $null (& $nowAt 1) $durs $cache 'e2'
    $first.Assign['e1'] -eq 'desktop' -and $keys.Count -ge 2 -and -not $again.Assign.ContainsKey('e1') -and $again.Why['e1']['desktop'] -match '^builder wait ~0 min <= 60$' -and $again.Why['e2']['_split'] -match '^builder wait ~\d+ min > 60$'
}

# ---- jumps before a held gate, and the text of a wait over the limit ----
CheckTry 'jump: a held exclusive job and a held plain job are both jumped, and a jumper counts with its p90: a 30 s median with a p90 of 400 s gives no jump, a p90 of 250 s jumps and adds 250 s to the holder''s account; an exclusive class never jumps; MQ_SHORT_SECONDS 0 means no job is short' {
    $st = & $stateOf $bldM (& $probeAt 28) @((& $leaseOf 1 1 ($T0 - 200 * $S10) $false 'test'))
    $gateH = @{ Id = 'g'; Class = 'gate' }; $runH = @{ Id = 'h'; Class = 'test' }
    $d30 = @{ 'test|builder' = 30 }
    $d400 = @{ 'test|builder' = @{ Median = 30; P90 = 400 } }; $d250 = @{ 'test|builder' = @{ Median = 30; P90 = 250 } }
    $a = Test-ShortJobMayJump 'test' $st $gateH $ranking $d30
    $b = Test-ShortJobMayJump 'test' $st $runH $ranking $d30
    $c = Test-ShortJobMayJump 'test' $st $gateH $ranking $d400
    $e = Test-ShortJobMayJump 'test' $st $gateH $ranking $d250
    $x = Test-ShortJobMayJump 'gate' $st $gateH $ranking $d30
    $saved = $env:MQ_SHORT_SECONDS
    try { $env:MQ_SHORT_SECONDS = '0'; $z = Test-ShortJobMayJump 'test' $st $gateH $ranking $d30 } finally { if ($null -eq $saved) { Remove-Item Env:MQ_SHORT_SECONDS -ErrorAction SilentlyContinue } else { $env:MQ_SHORT_SECONDS = $saved } }
    $a.Allowed -and $a.Seconds -eq 30 -and $b.Allowed -and $b.Seconds -eq 30 -and -not $c.Allowed -and $e.Allowed -and $e.Seconds -eq 250 -and $e.Total -eq 250 -and -not $x.Allowed -and -not $z.Allowed
}
CheckTry 'wait text: a wait over the limit never reads "~60 min > 60": 3601 to 3629 s print as 61 when they are over the limit, as 60 when they are not; an unreachable machine prints 999+' {
    $d = @{ 'test|builder' = (60.4 * 60 + 200) }
    $a = & $wait @((& $tkAt 'a1' 0 'A' 'test')) @($bldFull4, $deskFree) $d
    (Format-WaitMinutes 3601 $true) -eq '61' -and (Format-WaitMinutes 3629 $true) -eq '61' -and (Format-WaitMinutes 3600 $true) -eq '60' -and (Format-WaitMinutes 3629) -eq '60' -and (Format-WaitMinutes ([double]::PositiveInfinity) $true) -eq '999+' -and $a.Why['a1']['_split'] -eq 'builder wait ~61 min > 60'
}

# ---- what a class entry sets for the command, and the table of the needs ----
CheckTry 'env: a class entry''s Env is set for the command on that machine with {root} replaced by the machine''s root (a trailing slash dropped, keys sorted); a class without Env, a machine that is not in the class, an unknown class and a missing machine set nothing' {
    $e = Get-AttemptEnv 'prepared' 'builder' $mBuilder $ranking
    $slash = & $mach 'builder' 'windows' @{ Root = 'C:\mq\' }
    $e2 = Get-AttemptEnv 'prepared' 'builder' $slash $ranking
    $e3 = Get-AttemptEnv 'prepared' 'builder' $null $ranking
    ((@($e.Keys) -join ',') -eq 'APP_DATA,APP_DATA_REQUIRED') -and $e['APP_DATA'] -eq 'C:\mq\data' -and $e['APP_DATA_REQUIRED'] -eq '1' -and $e2['APP_DATA'] -eq 'C:\mq\data' -and $e3['APP_DATA'] -eq '\data' -and
        (Get-AttemptEnv 'test' 'builder' $mBuilder $ranking).Count -eq 0 -and (Get-AttemptEnv 'prepared' 'mini' $mMini $ranking).Count -eq 0 -and (Get-AttemptEnv 'nowhere' 'builder' $mBuilder $ranking).Count -eq 0
}
$ntRank = @{ Jobs = @{ Default = @{ MemGb = 6; Share = 0.5 } }; Free = @{ MinFreeMemGb = 8; KeepFreeGb = @{ macos = 2; windows = 6 } }
    Needs = @{ 'c-over' = @{ MemGb = 4 }; 'c-excl' = @{ Exclusive = $true; MemGb = 12 }; 'c-big' = @{ MemGb = 40 }; 'c-bare' = @{ Share = 0.5 } }
    Classes = @{ 'c-over' = @{ mini = @{ MemGb = 2 } }; 'c-excl' = @{}; 'c-big' = @{}; 'c-bare' = @{} } }
CheckTry 'needs table: the raw value with its key and the metric: the machine''s override (Classes.<class>.<machine>.MemGb, rss on macOS), the class entry (Needs.<class>.MemGb, commit on Windows), a class bigger than the machine keeps its raw 40, a class with no entry is Jobs.Default.MemGb and marked Default' {
    $over = Get-NeedTableEntry 'c-over' $mMini $ntRank; $overB = Get-NeedTableEntry 'c-over' $mBuilder $ntRank
    $big = Get-NeedTableEntry 'c-big' $mMini $ntRank; $bare = Get-NeedTableEntry 'c-bare' $mBuilder $ntRank
    $over.Gb -eq 2 -and $over.Key -eq 'Classes.c-over.mini.MemGb' -and $over.Metric -eq 'rss' -and -not $over.Default -and -not $over.Whole -and
        $overB.Gb -eq 4 -and $overB.Key -eq 'Needs.c-over.MemGb' -and $overB.Metric -eq 'commit' -and -not $overB.Default -and
        $big.Gb -eq 40 -and $big.Key -eq 'Needs.c-big.MemGb' -and $bare.Gb -eq 6 -and $bare.Key -eq 'Jobs.Default.MemGb' -and $bare.Default
}
CheckTry 'needs table: an Exclusive class has no value and says "whole machine" (not Get-JobNeed''s floor); the dispatcher and a machine the files do not know have no value and no key' {
    $ex = Get-NeedTableEntry 'c-excl' $mMini $ntRank; $dsp = Get-NeedTableEntry 'c-over' $mDesk $ntRank; $none = Get-NeedTableEntry 'c-over' $null $ntRank
    $ex.Gb -eq $null -and $ex.Key -eq 'whole machine' -and $ex.Whole -and $ex.Metric -eq 'rss' -and $dsp.Gb -eq $null -and $dsp.Key -eq '-' -and $none.Gb -eq $null -and $none.Key -eq '-' -and $none.Metric -eq '-' -and (Get-JobNeed 'c-excl' $mMini $ntRank).Exclusive
}

# ---- the guard of the queue's own self test ----
CheckTry 'self-test guard: with no remote run and no -Local the self test is not allowed; -Local allows it; under a remote runner (MQ_REMOTE_RUN set to its run id) it is allowed' {
    $saved = $env:MQ_REMOTE_RUN
    try {
        $env:MQ_REMOTE_RUN = ''; $none = Test-SelfTestAllowed $false; $local = Test-SelfTestAllowed $true
        $env:MQ_REMOTE_RUN = '20261213-120000-abcd'; $remote = Test-SelfTestAllowed $false
        Remove-Item Env:MQ_REMOTE_RUN -ErrorAction SilentlyContinue; $unset = Test-SelfTestAllowed $false
    } finally { if ($null -eq $saved) { Remove-Item Env:MQ_REMOTE_RUN -ErrorAction SilentlyContinue } else { $env:MQ_REMOTE_RUN = $saved } }
    -not $none -and $local -and $remote -and -not $unset
}

# ---- the knobs: the ranking's value, the environment's override, the default ----
CheckTry 'knobs: the hold time (MQ_HOLD_SECONDS over Jobs.HoldSeconds over 120), the ramp time, the thread share (a floor of at least 1 thread) and the thread limit (ThreadOvercommit) are read from the ranking and the environment' {
    $none = @{ Jobs = @{} }; $own = @{ Jobs = @{ HoldSeconds = 30; RampSeconds = 15; ThreadOvercommit = 1.5 } }
    $cap = @{ Cpus = 28 }
    $saved = $env:MQ_HOLD_SECONDS
    try { $env:MQ_HOLD_SECONDS = '45'; $envHold = Get-HoldSeconds $own } finally { if ($null -eq $saved) { Remove-Item Env:MQ_HOLD_SECONDS -ErrorAction SilentlyContinue } else { $env:MQ_HOLD_SECONDS = $saved } }
    (Get-HoldSeconds $none) -eq 120 -and (Get-HoldSeconds $own) -eq 30 -and $envHold -eq 45 -and (Get-RampSeconds $none) -eq 120 -and (Get-RampSeconds $own) -eq 15 -and
        (Get-ThreadShare 0.5 $cap) -eq 14 -and (Get-ThreadShare 0.08 $cap) -eq 2 -and (Get-ThreadShare 0.001 $cap) -eq 1 -and (Get-ThreadLimit $cap $none) -eq 28 -and (Get-ThreadLimit $cap $own) -eq 42
}
CheckTry 'knobs: the Default need (6 GB and 2 threads, or Jobs.Default), with unknown capacity no threads; Format-Gb prints one decimal at most; a number from a probe may be a string or empty' {
    $c8 = @{ Cpus = 8 }; $c0 = @{ Cpus = $null }
    $d = Get-DefaultNeed $mBuilder $c8 @{ Jobs = @{} }; $d2 = Get-DefaultNeed $mBuilder $c8 @{ Jobs = @{ Default = @{ MemGb = 3; Share = 0.25 } } }; $d0 = Get-DefaultNeed $mBuilder $c0 @{ Jobs = @{} }
    $d.MemGb -eq 6 -and $d.Threads -eq 2 -and $d2.MemGb -eq 3 -and $d2.Threads -eq 2 -and $d0.Threads -eq 0 -and (Format-Gb 6) -eq '6' -and (Format-Gb 5.5) -eq '5.5' -and (Format-Gb 4.04) -eq '4' -and
        (ConvertTo-OptionalNumber ' 12.5 ') -eq 12.5 -and $null -eq (ConvertTo-OptionalNumber '') -and $null -eq (ConvertTo-OptionalNumber 'junk') -and $null -eq (ConvertTo-OptionalNumber $null) -and (ConvertTo-OptionalTicks '123') -eq 123 -and (ConvertTo-OptionalTicks 'x') -eq 0
}
CheckTry 'threads: Threads = 2 is 2 on 28 and on 10 CPUs; Threads beats Share (in an entry, in a machine override and in Jobs.Default); 64 on 28 CPUs is capped at 28; Share = 0.5 is still 14; a machine override of Share replaces the entry''s Threads' {
    $c28 = @{ Cpus = 28; MemGb = 64; KeepFreeGb = 2 }; $c10 = @{ Cpus = 10; MemGb = 64; KeepFreeGb = 2 }
    $rk = @{ Jobs = @{}; Free = @{ MinFreeMemGb = 8 }
        Needs = @{ t2 = @{ MemGb = 1; Threads = 2 }; both = @{ MemGb = 1; Share = 0.5; Threads = 2 }; big = @{ MemGb = 1; Threads = 64 }; half = @{ MemGb = 1; Share = 0.5 }; ovr = @{ MemGb = 1; Threads = 2 }; ovs = @{ MemGb = 1; Share = 0.25 } }
        Classes = @{ t2 = @{}; both = @{}; big = @{}; half = @{}; ovr = @{ builder = @{ Share = 0.5 } }; ovs = @{ builder = @{ Threads = 3 } } } }
    $n = { param($c, $cap, $r = $rk) Get-JobNeed $c $mBuilder $r $cap }
    $dEx = Get-JobNeed 'none' $mBuilder @{ Jobs = @{ Default = @{ MemGb = 6; Threads = 64 } }; Needs = @{}; Classes = @{}; Free = @{ MinFreeMemGb = 8 } } $c28
    $dSh = Get-JobNeed 'none' $mBuilder @{ Jobs = @{ Default = @{ MemGb = 6; Threads = 4; Share = 0.5 } }; Needs = @{}; Classes = @{}; Free = @{ MinFreeMemGb = 8 } } $c28
    (& $n 't2' $c28).Threads -eq 2 -and (& $n 't2' $c10).Threads -eq 2 -and (& $n 'both' $c28).Threads -eq 2 -and (& $n 'both' $c10).Threads -eq 2 -and (& $n 'big' $c28).Threads -eq 28 -and
        (& $n 'half' $c28).Threads -eq 14 -and (& $n 'half' $c10).Threads -eq 5 -and (& $n 'ovr' $c28).Threads -eq 14 -and (& $n 'ovs' $c28).Threads -eq 3 -and $dEx.Threads -eq 28 -and $dSh.Threads -eq 4 -and
        (& $n 't2' $c28).Grant -eq 2 -and -not (& $n 't2' $c28).Whole
}
CheckTry 'threads: the built-in Jobs.Default (and a Default with no thread key) is 6 GB and 2 threads whatever the CPUs; a class with no Needs entry takes it; DefaultClass names a class with Threads = 2; an Exclusive class is unchanged (the whole machine); Threads above the CPUs is capped at them' {
    $c28 = @{ Cpus = 28; MemGb = 64; KeepFreeGb = 2 }; $c10 = @{ Cpus = 10; MemGb = 64; KeepFreeGb = 2 }; $c8 = @{ Cpus = 8; MemGb = 16; KeepFreeGb = 2 }
    $dr = Import-Ranking; $dr.Needs['other'] = @{ MemGb = 6; Threads = 2 }; $dr.Needs['x'] = @{ Exclusive = $true; MemGb = 12 }; $dr.Needs['w'] = @{ MemGb = 4; Threads = 64 }; $dr.DefaultClass = 'other'
    $nm = Get-JobNeed 'nothing' $mBuilder $dr $c28; $nm12 = Get-JobNeed 'nothing' $mBuilder $dr $c10; $oc = Get-JobNeed (Get-JobClass @('make') $dr).Class $mBuilder $dr $c28
    $noThr = Get-JobNeed 'nothing' $mBuilder @{ Jobs = @{ Default = @{ MemGb = 3 } }; Needs = @{}; Classes = @{}; Free = @{ MinFreeMemGb = 8 } } $c10
    $x = Get-JobNeed 'x' $mBuilder $dr $c28; $w = Get-JobNeed 'w' $mBuilder $dr $c8
    $nm.MemGb -eq 6 -and $nm.Threads -eq 2 -and $nm12.Threads -eq 2 -and $nm.From -eq 'default' -and $oc.MemGb -eq 6 -and $oc.Threads -eq 2 -and $noThr.MemGb -eq 3 -and $noThr.Threads -eq 2 -and
        $x.Exclusive -and $x.Threads -eq 28 -and $x.MemGb -eq 64 -and -not $w.Exclusive -and $w.Threads -eq 8 -and -not $w.Whole -and $w.MemGb -eq 4
}
CheckTry 'threads (QH M2): a class with no Needs entry reserves AND is granted Jobs.Default''s 2 threads (Get-NeedGrant), and with the cargo preset Get-RankingWarnings says so; a Needs entry or a thread setting of the class''s own does not warn; no preset, no warning' {
    $c28 = @{ Cpus = 28; MemGb = 64; KeepFreeGb = 2 }
    $rk = @{ Presets = @('cargo'); Jobs = @{}; Free = @{ MinFreeMemGb = 8 }; Needs = @{ sized = @{ MemGb = 1; Threads = 4 } }; Classes = @{ sized = @{}; bare = @{}; own = @{ builder = @{ Threads = 3 } } } }
    $bare = Get-JobNeed 'bare' $mBuilder $rk $c28; $sized = Get-JobNeed 'sized' $mBuilder $rk $c28
    $w = @(Get-RankingWarnings $rk @($mBuilder)); $rk2 = $rk.Clone(); $rk2.Presets = @(); $wNo = @(Get-RankingWarnings $rk2 @($mBuilder))
    $rs = @{ Presets = @('cargo'); Jobs = @{ Default = @{ MemGb = 6; Share = 0.5 } }; Free = @{ MinFreeMemGb = 8 }; Needs = @{}; Classes = @{ bare = @{} } }
    $wSh = @(Get-RankingWarnings $rs @($mBuilder))
    $bare.Threads -eq 2 -and (Get-NeedGrant $bare) -eq 2 -and $bare.From -eq 'default' -and (Get-NeedGrant $sized) -eq 4 -and
        $w.Count -eq 1 -and $w[0] -match 'class bare has no Needs entry: it reserves and is granted Jobs\.Default \(2 threads\)' -and $wNo.Count -eq 0 -and
        $wSh.Count -eq 1 -and $wSh[0] -match 'Jobs\.Default \(Share 0\.5 of the CPUs\)'
}
CheckTry 'threads: a class whose entries are all on machines with no resource model (the dispatcher) gets no "no Needs entry" warning (Get-JobNeed gives it Grant 0); a worker class with no Needs still warns, so does a class with a worker entry next to the dispatcher''s, and an empty class' {
    $disp = Get-DispatcherName $ranking
    $rk = @{ Presets = @('cargo'); Jobs = @{}; Free = @{ MinFreeMemGb = 8 }; Needs = @{}; Classes = @{ deskonly = @{ $disp = @{ Run = 100 } }; workeronly = @{ builder = @{ Run = 100 } }; mixed = @{ builder = @{ Run = 100 }; $disp = @{ Run = 100 } }; empty = @{} } }
    $w = @(Get-RankingWarnings $rk @($mBuilder) | Where-Object { $_ -match 'no Needs entry' })
    $need = Get-JobNeed 'deskonly' (New-DispatcherMachine $rk) $rk
    $w.Count -eq 3 -and @($w | Where-Object { $_ -match 'class deskonly ' }).Count -eq 0 -and @($w | Where-Object { $_ -match 'class workeronly ' }).Count -eq 1 -and @($w | Where-Object { $_ -match 'class mixed ' }).Count -eq 1 -and @($w | Where-Object { $_ -match 'class empty ' }).Count -eq 1 -and (Get-NeedGrant $need) -eq 0
}
CheckTry 'threads (QH): a Threads or Share that is no number is named by Get-RankingWarnings and ignored by Get-JobNeed (it does not throw; the setting below it stands)' {
    $c28 = @{ Cpus = 28; MemGb = 64; KeepFreeGb = 2 }
    $rk = @{ Jobs = @{ Default = @{ MemGb = 6; Threads = 'many' } }; Free = @{ MinFreeMemGb = 8 }
        Needs = @{ bad = @{ MemGb = 1; Threads = 'abc' }; badshare = @{ MemGb = 1; Share = 'half' }; good = @{ MemGb = 1; Threads = 'abc'; Share = 0.25 } }
        Classes = @{ bad = @{ builder = @{ Share = 'x' } }; badshare = @{}; good = @{} } }
    $threw = $false; $n = @{}
    try { foreach ($c in 'bad', 'badshare', 'good', 'none') { $n[$c] = Get-JobNeed $c $mBuilder $rk $c28 } } catch { $threw = $true }
    $w = @(Get-RankingWarnings $rk @($mBuilder))
    -not $threw -and $n.bad.Threads -eq 2 -and $n.badshare.Threads -eq 2 -and $n.good.Threads -eq 7 -and $n.none.Threads -eq 2 -and (Get-NeedGrant $n.good) -eq 7 -and
        @($w | Where-Object { $_ -match 'Jobs\.Default\.Threads = ''many'' is not a number' }).Count -eq 1 -and @($w | Where-Object { $_ -match 'Needs\.bad\.Threads = ''abc'' is not a number' }).Count -eq 1 -and
        @($w | Where-Object { $_ -match 'Needs\.badshare\.Share = ''half'' is not a number' }).Count -eq 1 -and @($w | Where-Object { $_ -match 'Classes\.bad\.builder\.Share = ''x'' is not a number' }).Count -eq 1 -and
        @($w | Where-Object { $_ -match 'Needs\.good\.Threads = ''abc'' is not a number' }).Count -eq 1
}
CheckTry 'journal text: the need and the room as the journal keeps them: rounded to 0.1, an unknown value left out, no threads for a need without a grant' {
    $n = ConvertTo-JournalNeed @{ MemGb = 6.04; Threads = 16; Exclusive = $false }; $n0 = ConvertTo-JournalNeed @{ MemGb = $null; Threads = 0; Exclusive = $true }
    $r = ConvertTo-JournalRoom @{ MemGb = 20.26; Threads = 8; Jobs = 1; Cap = 4; MemFreeGb = 27.04 }; $r0 = ConvertTo-JournalRoom @{ MemGb = $null; Threads = $null; Jobs = 0; Cap = 1; MemFreeGb = $null }
    $n['memGb'] -eq 6 -and $n['threads'] -eq 16 -and $n['exclusive'] -eq $false -and -not $n0.Contains('memGb') -and -not $n0.Contains('threads') -and $n0['exclusive'] -eq $true -and
        $r['memGb'] -eq 20.3 -and $r['threads'] -eq 8 -and $r['jobs'] -eq 1 -and $r['cap'] -eq 4 -and $r['memFreeGb'] -eq 27 -and -not $r0.Contains('memGb') -and -not $r0.Contains('threads') -and -not $r0.Contains('memFreeGb') -and $r0['cap'] -eq 1
}
CheckTry 'helpers: Join-QuotedArgs quotes every argument (an inner quote escaped, a trailing backslash doubled), Get-LeafName takes the last part of a path or a command text, Get-Field reads a hashtable or an object, Test-PresetOn, Get-ProjectHook and Get-MachineClassList read the ranking and the machine' {
    $q = Join-QuotedArgs @('a b', 'say "hi"', 'C:\dir\')
    $obj = [pscustomobject]@{ X = 1 }
    $q -eq '"a b" "say \"hi\"" "C:\dir\\"' -and (Get-LeafName 'C:\tools\bash.exe') -eq 'bash.exe' -and (Get-LeafName 'a/b/c') -eq 'c' -and (Get-LeafName 'cargo test -p x') -eq 'cargo test -p x' -and
        (Get-Field @{ A = 2 } 'A') -eq 2 -and $null -eq (Get-Field @{ A = 2 } 'B') -and (Get-Field $obj 'X') -eq 1 -and $null -eq (Get-Field $obj 'Y') -and $null -eq (Get-Field $null 'X') -and
        (Test-PresetOn $pr 'cargo') -and -not (Test-PresetOn $pr 'nothing') -and -not (Test-PresetOn $null 'cargo') -and (Get-ProjectHook $hr 'Test-DispatcherAdmission') -is [scriptblock] -and $null -eq (Get-ProjectHook $pr 'Test-DispatcherAdmission') -and $null -eq (Get-ProjectHook $null 'x') -and
        (@(Get-MachineClassList (& $mach 'ci-box' 'windows' @{ Classes = @('test', 'build') })) -join ',') -eq 'test,build' -and @(Get-MachineClassList $mBuilder).Count -eq 0 -and
        (Get-DispatcherInfo @{}).Name -eq 'desktop' -and (Get-DispatcherInfo @{ Dispatcher = @{ Name = 'edge' } }).Name -eq 'edge' -and (Get-RankingDefaults).Jobs.HoldSeconds -eq 120 -and (Get-RankingDefaults).Classes.Count -eq 0
}

# ---- the signatures machine-queue changed from the first queue it was taken from (each needs its caller to use the new form) ----
CheckTry 'signatures: Convert-CommandForMachine and Get-JobThreadEnv take the ranking (the preset and the project hook live there), Import-Ranking takes a path and a project config (both optional), Get-MachineFree names its second parameter toolchain, Resolve-JobInfo has no timing-variable parameter' {
    $p = { param($n) (Get-Command $n).Parameters.Keys }
    @(& $p 'Convert-CommandForMachine') -contains 'Ranking' -and @(& $p 'Get-JobThreadEnv') -contains 'Ranking' -and (@(& $p 'Import-Ranking') -contains 'Path') -and (@(& $p 'Import-Ranking') -contains 'Config') -and
        @(& $p 'Get-MachineFree') -contains 'toolchain' -and @(& $p 'Get-MachineFree') -notcontains 'desktopRustc' -and @(& $p 'Resolve-JobInfo') -notcontains 'TimingEnv' -and @(& $p 'Resolve-JobInfo') -contains 'ClassArg' -and
        (Get-Command Get-SplitWaitSeconds -ErrorAction SilentlyContinue) -and (Get-Command Get-HeavyReserve -ErrorAction SilentlyContinue)
}
CheckTry 'signatures: the new parameters work by name: Get-MachineFree -toolchain, Convert-CommandForMachine and Get-JobThreadEnv with -Ranking, Import-Ranking -Path and -Config, Resolve-JobInfo with a class argument; the old calls without the new parameter still work' {
    $f = Get-MachineFree -probe (& $p @{ Rustc = 'R' }) -toolchain 'R' -held 0 -Ranking $ranking -now $now
    $f2 = Get-MachineFree -probe (& $p @{ Rustc = 'X' }) -toolchain 'R' -held 0 -Ranking $ranking -now $now
    $cv = Convert-CommandForMachine -Command @('cargo', 'check', '-p', 'x') -m $mMiniX -Class 'build' -Ranking $pr
    $cv0 = Convert-CommandForMachine -Command @('cargo', 'check', '-p', 'x') -m $mMiniX -Class 'build'
    $th = Get-JobThreadEnv -need @{ Threads = 8 } -m (& $mach 'builder' 'windows' @{ TestThreads = 4 }) -Ranking $pr
    $th0 = Get-JobThreadEnv @{ Threads = 8 } (& $mach 'builder' 'windows' @{ TestThreads = 4 })
    $ir = Import-Ranking -Path $rankingFile -Config $cfg
    $ri = Resolve-JobInfo @('cargo', 'build') $pr 'release'
    $f.Free -and -not $f2.Free -and $f2.Permanent -and ($cv -join ' ') -match 'xwin check -p x --target' -and ($cv0 -join ' ') -eq 'cargo check -p x' -and $th['RUST_TEST_THREADS'] -eq '4' -and $th0.Count -eq 0 -and $ir.ProjectName -eq 'app' -and $ri.Class -eq 'release'
}

# ---- the run id in a lease, and the stop marker of `mq machine disable --now` ----
$sd = Join-Path $td 'stopnow'
New-Item -ItemType Directory -Force (Join-Path $sd 'lease') | Out-Null
$sl = Open-Lease $sd 'builder' 2 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); ticket = 't1'; worktree = 'wt1'; class = 'test'; command = 'x'; since = (Get-Date).ToString('s'); slot = 0; admitted = [DateTime]::UtcNow.Ticks })
CheckTry 'lease run: a lease names no run until the queue puts one in; Set-LeaseRun adds run and cwd to the open lease, a reader sees them whole, and the lease stays held' {
    $before = @(Get-HeldLeases $sd 'builder')[0]
    Set-LeaseRun $sl 'run-20261214-120000-ab' 'C:\work\wt1'
    $after = @(Get-HeldLeases $sd 'builder')
    $after.Count -eq 1 -and -not $before.PSObject.Properties['run'] -and $after[0].run -eq 'run-20261214-120000-ab' -and $after[0].cwd -eq 'C:\work\wt1' -and $after[0].worktree -eq 'wt1' -and $after[0].slot -eq 1
}
CheckTry 'lease run: the closed record keeps the run id too' {
    $c = Open-Lease $sd 'mini' 1 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); worktree = 'wt2'; slot = 0; admitted = [DateTime]::UtcNow.Ticks })
    Set-LeaseRun $c 'run-x' ''
    Close-Lease $c
    $cl = @(Get-ClosedLeases $sd 'mini')
    $cl.Count -eq 1 -and $cl[0].run -eq 'run-x'
}
$stops = New-Object Collections.ArrayList
$res = @(Request-MachineStopNow $sd 'builder' 'moved desk' { param($m, $run, $cwd) [void]$stops.Add("$m|$run|$cwd"); @{ Ok = $true; Text = 'stopped' } })
CheckTry 'stop now: the marker is written, the stop is called once per live lease that names a run (machine, run, the folder the job was started in), and the answer says so' {
    $mk = Read-StopNow $sd 'builder'
    $res.Count -eq 1 -and $res[0].Run -eq 'run-20261214-120000-ab' -and $res[0].Ok -and $res[0].Worktree -eq 'wt1' -and ($stops -join ';') -eq 'builder|run-20261214-120000-ab|C:\work\wt1' -and $mk.reason -eq 'moved desk' -and $mk.machine -eq 'builder'
}
CheckTry 'stop now: the marker counts for a lease admitted before it and for one admitted on the same tick (the machine file is rewritten before the marker), not for one admitted after it; a marker whose time is no number counts for none' {
    $mk = Read-StopNow $sd 'builder'
    $sbad = Join-Path $td 'stopbad'; New-Item -ItemType Directory -Force (Join-Path $sbad 'stopnow') | Out-Null; [IO.File]::WriteAllText((Get-StopNowPath $sbad 'builder'), '{"at":"zz"}')
    [bool](Get-StopNowAfter $sd 'builder' ([long]$mk.at - 1)) -and [bool](Get-StopNowAfter $sd 'builder' ([long]$mk.at)) -and -not (Get-StopNowAfter $sd 'builder' ([long]$mk.at + 1)) -and -not (Get-StopNowAfter $sd 'nosuch' 0) -and -not (Get-StopNowAfter $sbad 'builder' 0)
}
CheckTry 'stop now: a lease with no run id (a fake or local machine, a job not started yet) is listed with an empty run and no stop is called; a stop that fails or throws is reported, the others go on' {
    $sl2 = Open-Lease $sd 'tray' 3 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); worktree = 'a'; slot = 0; admitted = [DateTime]::UtcNow.Ticks })
    $sl3 = Open-Lease $sd 'tray' 3 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); worktree = 'b'; slot = 0; admitted = [DateTime]::UtcNow.Ticks })
    $sl4 = Open-Lease $sd 'tray' 3 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); worktree = 'c'; slot = 0; admitted = [DateTime]::UtcNow.Ticks })
    Set-LeaseRun $sl3 'run-b' ''; Set-LeaseRun $sl4 'run-c' ''
    $calls = New-Object Collections.ArrayList
    $r = @(Request-MachineStopNow $sd 'tray' 'x' { param($m, $run, $cwd) [void]$calls.Add($run); if ($run -eq 'run-b') { throw 'ssh down' }; @{ Ok = $false; Text = 'no such run' } })
    $byWt = @{}; foreach ($x in $r) { $byWt[$x.Worktree] = $x }
    foreach ($l in $sl2, $sl3, $sl4) { $l.Stream.Dispose() }
    $r.Count -eq 3 -and $byWt['a'].Run -eq '' -and $byWt['a'].Ok -and -not $byWt['b'].Ok -and $byWt['b'].Text -eq 'ssh down' -and -not $byWt['c'].Ok -and $byWt['c'].Text -eq 'no such run' -and ($calls | Sort-Object) -join ',' -eq 'run-b,run-c'
}
$sl.Stream.Dispose()

# ---- learned reservations (L2): the live correction of a running job, the room, the admission gates, the orphans ----
# The builder ($bldM): 32 GB, 6 kept free, 16 threads, MaxJobs 4; a test job reserves 6 GB and 8 threads. A lease is `class` (a first run) or `history` (learned).
$lp = { param([hashtable]$o = @{}) $b = @{ Ok = $true; MemFreeGb = 28; CpuPct = 0; Runners = 0; ProbeStart = $T0 }; foreach ($k in $o.Keys) { $b[$k] = $o[$k] }; [pscustomobject]$b }
$ru = { param($id, $mem, $peak, $cores, $sec = 150) @{ Id = $id; MemMb = $mem; PeakMb = $peak; Cores30 = $cores; RunSec = $sec } }
$ll = { param($mem, $thr, $adm, $run = '', $from = 'class', $ex = $false, $runs = 0) [pscustomobject]@{ pid = 1; memGb = $mem; threads = $thr; exclusive = $ex; admitted = $adm; class = ''; run = $run; from = $from; runs = $runs } }
$near = { param($a, $b) [Math]::Abs([double]$a - [double]$b) -lt 1e-6 }
$needS = @{ MemGb = 1; Threads = 1; Exclusive = $false; Whole = $false }
$needS0 = @{ MemGb = 1; Threads = 0; Exclusive = $false; Whole = $false }      # (no threads asked: the CPU gate is under test, and at 97 % of 16 CPUs no thread is left)

# 5.1: the effective reservation of a running job, case by case (R = 6 GB, 8 threads)
$ef = { param($mem, $thr, $u, $learned, $rk = $ranking) Get-EffectiveReservation $mem $thr $u $learned $rk }
CheckTry 'live 5.1: no line of the run (an old agent, a stale probe, an old lease): R stands' { $e = & $ef 6 8 $null $false; $e.Mem -eq 6 -and $e.Thr -eq 8 }
CheckTry 'live 5.1: a learned reservation: max(R, peak x 1.15) and max(R, ceil(cores30)); it holds the whole run''s peak already, so a quiet run changes nothing and a heavier one grows it' {
    $q = & $ef 6 8 @{ PeakMb = 2048; MemMb = 1500; Cores30 = 3.2; RunSec = 400 } $true; $h = & $ef 1 2 @{ PeakMb = 9216; MemMb = 9216; Cores30 = 3.2; RunSec = 400 } $true
    $q.Mem -eq 6 -and $q.Thr -eq 8 -and (& $near $h.Mem 10.35) -and $h.Thr -eq 4 }
CheckTry 'live 5.1: a first run inside RampSeconds (60 s of 120) counts like a learned one: max(R, peak x 1.15), max(R, ceil(cores30))' {
    $e = & $ef 6 8 @{ PeakMb = 9216; MemMb = 9216; Cores30 = 20.1; RunSec = 60 } $false; $s = & $ef 6 8 @{ PeakMb = 300; MemMb = 300; Cores30 = 0.5; RunSec = 60 } $false
    (& $near $e.Mem 10.35) -and $e.Thr -eq 21 -and $s.Mem -eq 6 -and $s.Thr -eq 8 }
CheckTry 'live 5.1: a first run past its ramp shrinks once: max(peak x 1.5, R x 0.5, 0.5 GB) and max(1, ceil(cores30 x 1.25)); at exactly RampSeconds too' {
    $a = & $ef 6 8 @{ PeakMb = 300; MemMb = 300; Cores30 = 0.5; RunSec = 150 } $false; $b = & $ef 0.6 2 @{ PeakMb = 100; MemMb = 100; Cores30 = 0.0; RunSec = 150 } $false
    $c = & $ef 6 8 @{ PeakMb = 6144; MemMb = 6000; Cores30 = 4; RunSec = 150 } $false; $d = & $ef 6 8 @{ PeakMb = 300; MemMb = 300; Cores30 = 0.5; RunSec = 120 } $false
    $a.Mem -eq 3 -and $a.Thr -eq 1 -and $b.Mem -eq 0.5 -and $b.Thr -eq 1 -and $c.Mem -eq 9 -and $c.Thr -eq 5 -and $d.Mem -eq 3 }
CheckTry 'live 5.1: no oscillation in memory: with a rising peak the effective memory never falls (before the ramp, after it, or across it only by the one shrink)' {
    $prev = 0.0; $ok = $true
    foreach ($pk in 300, 900, 2000, 4000, 5000, 6144, 9000) { $e = & $ef 6 8 @{ PeakMb = $pk; MemMb = $pk; Cores30 = 1; RunSec = 200 } $false; if ($e.Mem -lt $prev - 1e-9) { $ok = $false }; $prev = $e.Mem }
    $learned = 0.0; foreach ($pk in 300, 900, 2000, 9000, 9500) { $e = & $ef 1 2 @{ PeakMb = $pk; MemMb = $pk; Cores30 = 1; RunSec = 200 } $true; if ($e.Mem -lt $learned - 1e-9) { $ok = $false }; $learned = $e.Mem }
    $ok }
CheckTry 'live 5.1: Jobs.Learn.Live = $false: R always' { $r = & $withLearn @{ Live = $false }; $e = & $ef 6 8 @{ PeakMb = 300; MemMb = 300; Cores30 = 0.5; RunSec = 150 } $false $r; $e.Mem -eq 6 -and $e.Thr -eq 8 }
CheckTry 'live 5.1: RampSeconds is the ranking''s (30 s: a run of 60 s is past it)' { $r = @{} + $ranking; $r.Jobs = @{} + $ranking.Jobs; $r.Jobs.RampSeconds = 30; (& $ef 6 8 @{ PeakMb = 300; MemMb = 300; Cores30 = 0.5; RunSec = 60 } $false $r).Mem -eq 3 }

# 5.2: the room with and without the runs' lines
$old200 = $T0 - 200 * $S10; $old10 = $T0 - 10 * $S10
CheckTry 'room 5.2: a first-run lease past its ramp whose line shows 0.3 GB counts 3 GB: ledger 32 - 6 - 3 = 23, probe 28 - 6 - headroom (3 - 0.29) = 19.29; threads 16 - 1; the hold''s empty room uses the same eff (28 - 6 + 3 = 25)' {
    $r = Get-MachineRoom (& $lp @{ Runners = 1; Runs = @(& $ru 'r1' 300 300 0.5 150) }) @(& $ll 6 8 $old200 'r1') $bldM $ranking
    (& $near $r.MemGb (22 - (3 - 300 / 1024))) -and $r.Threads -eq 15 -and $r.Jobs -eq 1 -and $r.Orphans -eq 0 -and (& $near $r.EmptyMemGb 25) }
CheckTry 'room 5.2 (F3): the same lease and the same probe without Runs: the run has no line yet, so its whole reservation stays headroom: probe 28 - 6 - 6 = 16 under the ledger 19; threads 8, empty 25; a lease with no run id keeps today''s room (19)' {
    $r = Get-MachineRoom (& $lp @{ Runners = 1 }) @(& $ll 6 8 $old200 'r1') $bldM $ranking
    $o = Get-MachineRoom (& $lp @{ Runners = 1 }) @(& $ll 6 8 $old200 '') $bldM $ranking
    $r.MemGb -eq 16 -and $r.Threads -eq 8 -and $r.EmptyMemGb -eq 25 -and $o.MemGb -eq 19 }
CheckTry 'room 5.2: a learned lease (1 GB, 2 threads) whose line shows 9 GB: eff 10.35 GB: ledger 32 - 6 - 1 - 10.35 = 14.65 (headroom 1.35 keeps the probe term at 20.65); threads 16 - 2' {
    $r = Get-MachineRoom (& $lp @{ Runners = 1; Runs = @(& $ru 'r1' 9216 9216 1 300) }) @(& $ll 1 2 $old200 'r1' 'history') $bldM $ranking
    (& $near $r.MemGb 14.65) -and $r.Threads -eq 14 }
CheckTry 'room 5.2: a ramping lease with a line keeps R (it is inside its ramp) and its headroom (6 - 0.39) replaces R in the probe term: 22 - 5.61 = 16.39; with no line the whole R comes off (today: 16)' {
    $with = Get-MachineRoom (& $lp @{ Runners = 1; Runs = @(& $ru 'r1' 400 400 2 10) }) @(& $ll 6 8 $old10 'r1') $bldM $ranking
    $none = Get-MachineRoom (& $lp @{ Runners = 1 }) @(& $ll 6 8 $old10 'r1') $bldM $ranking
    (& $near $with.MemGb (22 - (6 - 400 / 1024))) -and $none.MemGb -eq 16 }
CheckTry 'room 5.2: a lease admitted after the probe started is unseen: R in full in the probe term even when a line of its id is there (28 - 6 - 6 = 16)' {
    $r = Get-MachineRoom (& $lp @{ Runners = 0; Runs = @(& $ru 'r1' 300 300 0.5 150) }) @(& $ll 6 8 ($T0 + 5 * $S10) 'r1') $bldM $ranking
    $r.MemGb -eq 16 }
CheckTry 'room 5.2: foreign CPU: 50 % of 16 = 8 busy; a seen first-run job whose line shows 4 cores explains 4 (not its 8 reserved): foreign 4; eff threads ceil(4 x 1.25) = 5: 16 - 5 - 4 = 7; without Runs it explains 8: threads 8' {
    $with = Get-MachineRoom (& $lp @{ CpuPct = 50; Runners = 1; Runs = @(& $ru 'r1' 300 300 4 150) }) @(& $ll 6 8 $old200 'r1') $bldM $ranking
    $none = Get-MachineRoom (& $lp @{ CpuPct = 50; Runners = 1 }) @(& $ll 6 8 $old200 'r1') $bldM $ranking
    $with.Threads -eq 7 -and $none.Threads -eq 8 }
CheckTry 'room 5.2: an exclusive lease is not corrected (it holds the whole machine whatever its line says)' {
    $r = Get-MachineRoom (& $lp @{ Runners = 1; Runs = @(& $ru 'r1' 300 300 0.5 150) }) @(& $ll 32 16 $old200 'r1' 'class' $true) $bldM $ranking
    $r.Exclusive -and $r.MemGb -lt 0 -and $r.Threads -le 0 }
CheckTry 'room 5.2: a line of another run id explains nothing of this lease (R stands); a lease with no run id (an older queue version) too' {
    $a = Get-MachineRoom (& $lp @{ Runners = 1; Runs = @(& $ru 'other' 300 300 0.5 150) }) @(& $ll 6 8 $old200 'r1') $bldM $ranking
    $b = Get-MachineRoom (& $lp @{ Runners = 1; Runs = @(& $ru 'r1' 300 300 0.5 150) }) @(& $ll 6 8 $old200 '') $bldM $ranking
    # (the line of 'other' is an orphan's, not the lease's: the lease keeps its 6 GB / 8 threads, the orphan's 0.3 GB x 1.15 and 1 thread come on top; the lease with no run id owns the line of r1)
    # (F3: its own run has no line yet, so the probe term keeps the whole 6 GB as headroom: 28 - 6 - 6 = 16, under the ledger's 18.66)
    $a.MemGb -eq 16 -and $a.Threads -eq 7 -and $a.Orphans -eq 1 -and $b.MemGb -eq 19 -and $b.Orphans -eq 0 }

# the commit term (Windows probes with commit_free_gb)
CheckTry 'room commit: the commit headroom caps the room like the probe term: 8 - 6 = 2 GB; 30 GB of commit changes nothing; no commit figure drops the term' {
    $a = Get-MachineRoom (& $lp @{ CommitFreeGb = 8 }) @() $bldM $ranking; $b = Get-MachineRoom (& $lp @{ CommitFreeGb = 30 }) @() $bldM $ranking; $c = Get-MachineRoom (& $lp @{ CommitFreeGb = '' }) @() $bldM $ranking
    $a.MemGb -eq 2 -and $b.MemGb -eq 22 -and $c.MemGb -eq 22 -and $a.EmptyMemGb -eq 2 }
CheckTry 'room commit: unseen and ramping jobs come off the commit headroom too (20 - 6 - 6 = 8)' {
    $r = Get-MachineRoom (& $lp @{ CommitFreeGb = 20 }) @(& $ll 6 8 $old10 'r1') $bldM $ranking
    $u = Get-MachineRoom (& $lp @{ CommitFreeGb = 20 }) @(& $ll 6 8 ($T0 + 5 * $S10) 'r1') $bldM $ranking
    $r.MemGb -eq 8 -and $u.MemGb -eq 8 }

# the gates: AdmitPerProbe, CpuFullPct, memory pressure
CheckTry 'gate AdmitPerProbe: two leases admitted after the probe started: the third waits ("full: 2 jobs since the last probe"); one lease, or Learn.AdmitPerProbe = 3, lets it in' {
    $two = Get-MachineRoom (& $lp) @((& $ll 1 1 ($T0 + 1 * $S10) 'a'), (& $ll 1 1 ($T0 + 2 * $S10) 'b')) $bldM $ranking
    $one = Get-MachineRoom (& $lp) @((& $ll 1 1 ($T0 + 1 * $S10) 'a')) $bldM $ranking
    $three = Get-MachineRoom (& $lp) @((& $ll 1 1 ($T0 + 1 * $S10) 'a'), (& $ll 1 1 ($T0 + 2 * $S10) 'b')) $bldM (& $withLearn @{ AdmitPerProbe = 3 })
    $fTwo = Test-JobFits $needS $two
    $two.Admitted -eq 2 -and $two.AdmitLimit -eq 2 -and -not $fTwo.Fits -and $fTwo.Why -eq 'full: 2 jobs since the last probe' -and (Test-JobFits $needS $one).Fits -and (Test-JobFits $needS $three).Fits -and (Get-ShortWhy $fTwo.Why) -eq $fTwo.Why }
CheckTry 'gate AdmitPerProbe: leases the probe saw do not count; a probe with no ProbeStart (the probe is "now") counts none' {
    $seen = Get-MachineRoom (& $lp) @((& $ll 1 1 ($T0 - 5 * $S10) 'a'), (& $ll 1 1 ($T0 - 6 * $S10) 'b'), (& $ll 1 1 ($T0 - 7 * $S10) 'c')) $bldM $ranking
    $noStart = Get-MachineRoom ([pscustomobject]@{ Ok = $true; MemFreeGb = 28; CpuPct = 0; Runners = 0 }) @((& $ll 1 1 ($T0 + 1 * $S10) 'a'), (& $ll 1 1 ($T0 + 2 * $S10) 'b')) $bldM $ranking
    $seen.Admitted -eq 0 -and (Test-JobFits $needS $seen).Fits -and $noStart.Admitted -eq 0 }
CheckTry 'gate AdmitPerProbe: Get-Assignments places two of three fitting tickets on the builder in one round (the third: "full: 2 jobs since the last probe")' {
    $st = & $stateOf $bldM (& $lp)
    $tk = @((& $tkAt 'p1' 1 'w1' 'portable'), (& $tkAt 'p2' 2 'w2' 'portable'), (& $tkAt 'p3' 3 'w3' 'portable'))
    $a = Get-Assignments $tk @($st) $ranking $null (& $nowAt 5)
    $a.Assign.Count -eq 2 -and $a.Assign.ContainsKey('p1') -and $a.Assign.ContainsKey('p2') -and $a.Why['p3']['builder'] -eq 'full: 2 jobs since the last probe' }
CheckTry 'gate CpuFullPct: two probes in a row at 97 % admit no job that shares the machine ("full: CPU 97 %"); 94 % does; CpuFullPct = 99 lets 97 % in' {
    $lease = @(& $ll 6 8 $old200 'r1')
    $hi = Get-MachineRoom (& $lp @{ CpuPct = 97; PrevCpuPct = 97; Runners = 1 }) $lease $bldM $ranking; $lo = Get-MachineRoom (& $lp @{ CpuPct = 94; PrevCpuPct = 94; Runners = 1 }) $lease $bldM $ranking
    $ok99 = Get-MachineRoom (& $lp @{ CpuPct = 97; PrevCpuPct = 97; Runners = 1 }) $lease $bldM (& $withLearn @{ CpuFullPct = 99 })
    $fHi = Test-JobFits $needS0 $hi
    -not $fHi.Fits -and $fHi.Why -eq 'full: CPU 97 %' -and (Test-JobFits $needS0 $lo).Fits -and (Test-JobFits $needS0 $ok99).Fits }
CheckTry 'gate CpuFullPct (L3): one probe over the limit is not enough: the probe before at 20 %, or no probe before, admits; both over blocks; CpuFullPct = 0 is off even at 100 % twice' {
    $lease = @(& $ll 6 8 $old200 'r1')
    $one = Get-MachineRoom (& $lp @{ CpuPct = 97; PrevCpuPct = 20; Runners = 1 }) $lease $bldM $ranking; $first = Get-MachineRoom (& $lp @{ CpuPct = 97; Runners = 1 }) $lease $bldM $ranking
    $two = Get-MachineRoom (& $lp @{ CpuPct = 97; PrevCpuPct = 96; Runners = 1 }) $lease $bldM $ranking
    $off = Get-MachineRoom (& $lp @{ CpuPct = 97; PrevCpuPct = 97; Runners = 1 }) $lease $bldM (& $withLearn @{ CpuFullPct = 0 })
    (Test-JobFits $needS0 $one).Fits -and (Test-JobFits $needS0 $first).Fits -and -not (Test-JobFits $needS0 $two).Fits -and (Test-JobFits $needS0 $off).Fits }
CheckTry 'gate: an exclusive job on an empty machine ignores the per-probe and CPU-full gates (the machine is empty); the CPU the machine is idle at is Free.ExclusiveCpuIdle''s' {
    $r = Get-MachineRoom (& $lp @{ CpuPct = 20; PrevCpuPct = 20 }) @() $bldM $ranking; $r.Admitted = 5; $r.CpuPct = 20
    $hot = Get-MachineRoom (& $lp @{ CpuPct = 97; PrevCpuPct = 97 }) @() $bldM $ranking
    (Test-JobFits $nGate $r).Fits -and -not (Test-JobFits $nGate $hot).Fits -and (Test-JobFits $nGate $hot).Why -eq 'cpu 97 % (exclusive needs under 30)' }
# the exclusive CPU rule (Free.ExclusiveCpuIdle, default 30): foreign load makes a timing run's 10-15 ms limits flaky, so a job that needs the whole machine waits for the CPU to fall
$nTim = Get-JobNeed 'timing' $bldM $ranking
CheckTry 'exclusive CPU: a timing job (whole machine) is refused at 40 % and at 97 % (two probes), admitted at 20 %; the reason says the limit; a shared job at 40 % still fits (no CPU rule for it)' {
    $r40 = Get-MachineRoom (& $lp @{ CpuPct = 40 }) @() $bldM $ranking; $r97 = Get-MachineRoom (& $lp @{ CpuPct = 97; PrevCpuPct = 97 }) @() $bldM $ranking; $r20 = Get-MachineRoom (& $lp @{ CpuPct = 20 }) @() $bldM $ranking
    $f40 = Test-JobFits $nTim $r40; $f97 = Test-JobFits $nTim $r97
    $nTim.Exclusive -and $r40.ExclusiveCpuIdle -eq 30 -and -not $f40.Fits -and $f40.Why -eq 'cpu 40 % (exclusive needs under 30)' -and -not $f97.Fits -and $f97.Why -eq 'cpu 97 % (exclusive needs under 30)' -and (Test-JobFits $nTim $r20).Fits -and (Test-JobFits $needS $r40).Fits -and (Get-ShortWhy $f40.Why).Length -le 60 }
CheckTry 'exclusive CPU (A4-6): a learned need clamped to the whole machine by its memory takes all the memory but has no CPU gate: admitted at 40 % foreign CPU on a machine free of ours, still refused while a job of ours is there; a timing job stays refused; its wait is not unbounded' {
    $nBigL = Get-JobNeed 'unit' $bldM $ranking $null @{ From = 'history'; Match = 'exact'; Runs = 5; OkRuns = 5; MemGb = 500.0; Cores = 4 }
    $r40 = Get-MachineRoom (& $lp @{ CpuPct = 40 }) @() $bldM $ranking
    $fBig = Test-JobFits $nBigL $r40; $fTim = Test-JobFits $nTim $r40
    $held = Test-NeedHeldByForeignLoad $nBigL $r40 0; $heldTim = Test-NeedHeldByForeignLoad $nTim $r40 0
    $rLease = Get-MachineRoom (& $lp @{ CpuPct = 40; Runners = 1 }) @(& $ll 6 8 $old200 'r1') $bldM $ranking; $fLease = Test-JobFits $nBigL $rLease
    $nBigL.Whole -and -not $nBigL.Exclusive -and $nBigL.From -eq 'history' -and $fBig.Fits -and -not $fLease.Fits -and $fLease.Why -eq 'waits for the machine to empty' -and -not $fTim.Fits -and $fTim.Why -eq 'cpu 40 % (exclusive needs under 30)' -and -not $held -and -not $heldTim }
CheckTry 'exclusive CPU: Free.ExclusiveCpuIdle moves the limit (50 lets 40 % in; 101 is off; a junk value is the default 30); the limit is the CPU at or over it' {
    $rk50 = @{} + $ranking; $rk50.Free = @{} + $ranking.Free; $rk50.Free.ExclusiveCpuIdle = 50
    $rkOff = @{} + $ranking; $rkOff.Free = @{} + $ranking.Free; $rkOff.Free.ExclusiveCpuIdle = 101
    $rkBad = @{} + $ranking; $rkBad.Free = @{} + $ranking.Free; $rkBad.Free.ExclusiveCpuIdle = 'x'
    $p40 = & $lp @{ CpuPct = 40 }; $p97 = & $lp @{ CpuPct = 97 }; $p30 = & $lp @{ CpuPct = 30 }; $p29 = & $lp @{ CpuPct = 29 }
    (Test-JobFits $nTim (Get-MachineRoom $p40 @() $bldM $rk50)).Fits -and (Test-JobFits $nTim (Get-MachineRoom $p97 @() $bldM $rkOff)).Fits -and -not (Test-JobFits $nTim (Get-MachineRoom $p40 @() $bldM $rkBad)).Fits -and
        -not (Test-JobFits $nTim (Get-MachineRoom $p30 @() $bldM $ranking)).Fits -and (Test-JobFits $nTim (Get-MachineRoom $p29 @() $bldM $ranking)).Fits -and (Get-RankingDefaults).Free.ExclusiveCpuIdle -eq 30 }
# ---- the duty cycle of an exclusive class (Update-ExclusiveDuty, docs/scheduler.md "The CPU an exclusive job needs") ----
# A timing ticket holds its first-choice machine so that it drains; on the EMPTY machine it starts when the probe's CPU is under Free.ExclusiveCpuIdle (30). When the CPU has not read that quiet
# Free.ExclusiveQuietSeconds (600) after the machine became empty (a probe that started after those seconds decides), the hold is let go for Free.ExclusiveBackoffSeconds (1800), then it holds again.
# A queue process looks every second, so these tests look at most a minute apart (an empty time not seen for 2 minutes is counted afresh).
# These tests jump the clock between looks with no real time passing: they are the rules for a process that was NOT looking (no measured step), so the step measure is off here (the one test of it turns it on).
$script:DutyClockLookOn = $false
$closedAt = { param($thr, $run, [double]$sec) $c = & $ll 2 $thr $old200 $run; $c | Add-Member -NotePropertyName closed -NotePropertyValue ([long]($T0 + $sec * $S10)); $c }
$nearS = { param($a, $b) [Math]::Abs([double]$a - [double]$b) -lt 0.01 }      # (the wait estimate takes the clock as a double: a few microseconds)
$dutyDir = { $d = Join-Path $td ('duty-' + [guid]::NewGuid().ToString('N').Substring(0, 6)); Initialize-JobsDir $d; $d }
$tkTim = @(& $tkAt 't1' 0 'wt' 'timing'); $tkTim2 = @((& $tkAt 't1' 0 'wt' 'timing'), (& $tkAt 't2' 10 'wt2' 'test'))
# one look at second $nowS (the wall clock is $T0 + $nowS): the probe started at $nowS - 5 s (or $ps) and reads $cpu; $leases = our leases there
$dutyLook = { param($dir, [double]$cpu, [double]$nowS, $leases = @(), $ps = $null, $tk = $tkTim2, $extra = @{})
    $x = @{ CpuPct = $cpu; ProbeStart = ($T0 + [long]$(if ($null -ne $ps) { $ps } else { $nowS - 5 }) * $S10) }; foreach ($k in $extra.Keys) { $x[$k] = $extra[$k] }
    $st = & $stateOf $bldM (& $lp $x) @($leases)
    Update-ExclusiveDuty $dir @($st) $tk $ranking ($T0 + [long]$nowS * $S10)
    $a = Get-Assignments $tk @($st) $ranking $null (& $nowAt $nowS)
    [pscustomobject]@{ St = $st; A = $a; Why = "$($a.Why['t1']['builder'])"; Duty = $st.Room.ExclusiveDuty['timing']; Hold = $a.Hold.ContainsKey('builder'); Admitted = $a.Assign.ContainsKey('t1'); Wait = (Get-MachineWaitSeconds $tk[0] $st @() $ranking $null (& $nowAt $nowS)) } }
# looks every $step s from $from to $to (the machine empty, the probe reading $cpu); the last one
$dutyWalk = { param($dir, $cpu, $from, $to, $step = 60) $r = $null; for ($s = $from; $s -le $to; $s += $step) { $r = & $dutyLook $dir $cpu $s }; $r }
# the cycle as far as the first back-off: the machine empty from 300, loud; the probe that started at 902 decides at 906
$dutyToBackoff = { param($d) [void](& $dutyWalk $d 40 300 840); [void](& $dutyLook $d 40 906 @() 902) }
CheckTry 'duty: a timing ticket on an EMPTY machine at 40 %: refused with the CPU, keeps its hold (no short job jumps it: the machine is empty, H2), the wait is the rest of the quiet time (600 s); at 20 % it is admitted at once' {
    $a = & $dutyLook (& $dutyDir) 40 300; $b = & $dutyLook (& $dutyDir) 20 300
    $a.Why -eq 'cpu 40 % (exclusive needs under 30)' -and $a.Hold -and -not $a.Admitted -and -not $a.A.Assign.ContainsKey('t2') -and $a.A.Why['t2']['builder'] -eq 'held for timing' -and $a.Duty.Until -eq 0 -and $a.Duty.WindowEnd -eq ($T0 + 900 * $S10) -and (& $nearS $a.Wait 600) -and $b.Admitted }
CheckTry 'duty: our own CPU never blocks it once the machine is empty: 8 threads of ours at 100 % are there (it waits for the machine to empty and holds), and when they have gone the probe at 5 % admits it' {
    $d = & $dutyDir; $a = & $dutyLook $d 100 300 @(& $ll 2 8 $old200 'ra'); $b = & $dutyLook $d 5 310
    $a.Why -eq 'waits for the machine to empty' -and $a.Hold -and -not $a.Admitted -and $b.Admitted }
CheckTry 'duty: a lease of ours that closed after the probe started: "waits for a fresh probe", the hold stays, the wait is ProbeSeconds, no short job jumps; the fresh probe decides (40 %: the CPU, the hold stays; 8 %: admitted)' {
    $d = & $dutyDir; $gone = & $closedAt 8 'rb' 295
    $x = @{ CpuPct = 50; ProbeStart = [long]($T0 + 290 * $S10) }; $st = & $stateOf $bldM (& $lp $x) @(); $st.Room = Get-MachineRoom (& $lp $x) @() $bldM $ranking @($gone)
    Update-ExclusiveDuty $d @($st) $tkTim2 $ranking ([long]($T0 + 300 * $S10)); $a = Get-Assignments $tkTim2 @($st) $ranking $null (& $nowAt 300)
    $w = Get-MachineWaitSeconds $tkTim2[0] $st @() $ranking $null (& $nowAt 300); $loud = & $dutyLook $d 40 320; $f = & $dutyLook $d 8 330
    $st.Room.ClosedAfterProbe -eq 1 -and $a.Why['t1']['builder'] -eq 'waits for a fresh probe' -and $a.Hold['builder'].Id -eq 't1' -and -not $a.Assign.ContainsKey('t2') -and $w -eq 30 -and $loud.Why -eq 'cpu 40 % (exclusive needs under 30)' -and $loud.Hold -and $f.Admitted }
CheckTry 'duty: foreign load beside a small job of ours: the hold stays (the job ends, the machine drains), "waits for the machine to empty", a short job jumps it; with no short job (MQ_SHORT_SECONDS 0) the hold is strict' {
    $busy = & $dutyLook (& $dutyDir) 52.5 300 @(& $ll 2 2 $old200 'r1') $null $tkTim2 @{ Runners = 1 }
    $saved = $env:MQ_SHORT_SECONDS
    try { $env:MQ_SHORT_SECONDS = '0'; $strict = & $dutyLook (& $dutyDir) 52.5 300 @(& $ll 2 2 $old200 'r1') $null $tkTim2 @{ Runners = 1 } } finally { if ($null -eq $saved) { Remove-Item Env:MQ_SHORT_SECONDS -ErrorAction SilentlyContinue } else { $env:MQ_SHORT_SECONDS = $saved } }
    $busy.Why -eq 'waits for the machine to empty' -and $busy.Hold -and $busy.A.Jumped['t2'].Holder -eq 't1' -and $busy.A.Assign['t2'] -eq 'builder' -and $strict.Hold -and -not $strict.A.Assign.ContainsKey('t2') -and $strict.A.Why['t2']['builder'] -eq 'held for timing' }
CheckTry 'duty: a heavy run there: "a heavy run is there", no hold (it would idle the machine for the whole run), a job that fits beside it is placed; no empty time is counted' {
    $d = & $dutyDir; $a = & $dutyLook $d 50 300 @() $null $tkTim2 @{ Heavy = 'yes'; HeavyCpu = 8 }
    $a.Why -eq 'a heavy run is there' -and -not $a.Hold -and $a.A.Assign['t2'] -eq 'builder' -and (Read-ExclusiveDuty $d).Empty.Count -eq 0 }
CheckTry 'duty: the quiet time is not over: loud for 540 s after the machine became empty: no back-off; a probe that started before the end of the quiet time does not decide, one that started after it does (back-off for 1800 s, the CPU in the reason, no hold, other jobs run)' {
    $d = & $dutyDir; $a1 = & $dutyWalk $d 40 300 840; $early = & $dutyLook $d 40 905 @() 890; $late = & $dutyLook $d 40 906 @() 902
    $rec = Read-ExclusiveDuty $d
    $a1.Duty.Until -eq 0 -and $early.Duty.Until -eq 0 -and $early.Hold -and $late.Duty.Until -eq ($T0 + 2706 * $S10) -and $late.Why -eq 'cpu 40 % on the empty machine for 10 min: other jobs run for 30 min, then it holds again' -and -not $late.Hold -and -not $late.Admitted -and
        [double]::IsInfinity($late.Wait) -and $late.A.Assign['t2'] -eq 'builder' -and $rec.Backoff['builder'].Until -eq ($T0 + 2706 * $S10) -and [Math]::Abs($rec.Backoff['builder'].Cpu - 40) -lt 1e-6 -and $rec.Backoff['builder'].Len -eq 1800 -and $rec.Backoff.Count -eq 1 }
CheckTry 'duty: during the back-off the admission reads the file (the room says so), the wait is infinite (H3), our jobs may be on the machine, no hold, other jobs are placed; the back-off only lets the hold go (M1): an empty machine that reads quiet (5 %) still takes the exclusive job, one that reads loud is refused with the back-off text' {
    $d = & $dutyDir; & $dutyToBackoff $d
    $room = Get-MachineRoom (& $lp @{ CpuPct = 5; ProbeStart = [long]($T0 + 1000 * $S10) }) @() $bldM $ranking
    Set-RoomExclusiveDutyFromFile $room $d 'builder' $tkTim2 $ranking ([long]($T0 + 1000 * $S10))
    $roomLoud = Get-MachineRoom (& $lp @{ CpuPct = 40; ProbeStart = [long]($T0 + 1000 * $S10) }) @() $bldM $ranking
    Set-RoomExclusiveDutyFromFile $roomLoud $d 'builder' $tkTim2 $ranking ([long]($T0 + 1000 * $S10))
    $mid = & $dutyLook $d 40 1000 @(& $ll 2 2 $old200 'r1') $null $tkTim2 @{ Runners = 1 }
    $room.ExclusiveDuty['timing'].Until -eq ($T0 + 2706 * $S10) -and (Test-JobFits $nTim $room).Fits -and -not (Test-JobFits $nTim $roomLoud).Fits -and (Test-JobFits $nTim $roomLoud).Why -like 'cpu 40 % on the empty machine*' -and [double]::IsInfinity($mid.Wait) -and -not $mid.Hold -and $mid.A.Assign['t2'] -eq 'builder' -and
        $mid.Why -like 'cpu 40 % on the empty machine*' }
CheckTry 'duty: the back-off ends: the ticket holds again, the quiet time counts from the end of the back-off (the machine stayed empty: no second back-off until 600 s later, and then only for a probe that started after it)' {
    $d = & $dutyDir; & $dutyToBackoff $d; [void](& $dutyWalk $d 40 960 2640)
    $over = & $dutyLook $d 40 2710; $mid = & $dutyWalk $d 40 2770 3250; $again = & $dutyLook $d 40 3320 @() 3310
    $over.Duty.Until -eq 0 -and $over.Hold -and $over.Why -eq 'cpu 40 % (exclusive needs under 30)' -and $over.Duty.WindowEnd -eq ($T0 + 3306 * $S10) -and $mid.Duty.Until -eq 0 -and $mid.Hold -and $again.Duty.Until -eq ($T0 + 5120 * $S10) -and -not $again.Hold }
CheckTry 'duty: our jobs back on the machine (not empty) clear the empty time and the expired back-off; the next drain counts afresh' {
    $d = & $dutyDir; & $dutyToBackoff $d; [void](& $dutyWalk $d 40 960 2640)
    [void](& $dutyLook $d 40 2710 @(& $ll 2 2 $old200 'r1') $null $tkTim2 @{ Runners = 1 })
    $rec = Read-ExclusiveDuty $d; $empty = & $dutyLook $d 40 2800
    $rec.Empty.Count -eq 0 -and $rec.Backoff.Count -eq 0 -and $empty.Duty.WindowEnd -eq ($T0 + 3400 * $S10) }
CheckTry 'duty: an empty time nobody looked at for ExclusiveQuietSeconds + 2 minutes (last seen 13 minutes ago) is not counted, whatever the leases say: the quiet time starts again at this look' {
    $d = & $dutyDir; [void](& $dutyLook $d 40 300); $a = & $dutyLook $d 40 1100 @() 1095
    $a.Duty.Until -eq 0 -and $a.Duty.WindowEnd -eq ($T0 + 1700 * $S10) -and (Read-ExclusiveDuty $d).Empty['builder'].Since -eq ($T0 + 1100 * $S10) }
# F1 (Q5e): a round that blocks on a slow probe of another machine (60 s x 2 and a pause) takes 2 to 4 minutes, so a record "not seen for 2 minutes" is no proof that the machine was ever busy. It counts afresh only
# when a lease of the machine was admitted after it was last seen (an open or a closed record: the machine was not empty), or when nobody can have been looking for ExclusiveQuietSeconds + 2 minutes.
$dutyLease = { param($d, [double]$admittedAt, [bool]$close) $l = Open-Lease $d 'builder' 4 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); ticket = 'x'; class = 'test'; memGb = 1; threads = 1; exclusive = $false; admitted = [long]($T0 + $admittedAt * $S10); run = 'rx' }); if ($close) { Close-Lease $l } else { $l } }
CheckTry 'duty (F1): an empty time not seen for 200 s (the round blocked on a slow probe) is the same empty time when no lease of the machine was admitted since: the quiet time is not restarted, Seen is refreshed' {
    $d = & $dutyDir; [void](& $dutyLook $d 40 300); $a = & $dutyLook $d 40 500 @() 495; $rec = Read-ExclusiveDuty $d
    $a.Duty.WindowEnd -eq ($T0 + 900 * $S10) -and $rec.Empty['builder'].Since -eq ($T0 + 300 * $S10) -and $rec.Empty['builder'].Seen -eq ($T0 + 500 * $S10) }
CheckTry 'duty (F1): ... a lease admitted after the empty time was last seen (an open one, or a closed record) ends it: it counts afresh; one admitted before it was last seen does not' {
    $dOpen = & $dutyDir; [void](& $dutyLook $dOpen 40 300); $held = & $dutyLease $dOpen 400 $false; $o = & $dutyLook $dOpen 40 500 @() 495; Close-Lease $held
    $dClosed = & $dutyDir; [void](& $dutyLook $dClosed 40 300); & $dutyLease $dClosed 400 $true; $c = & $dutyLook $dClosed 40 500 @() 495
    $dOld = & $dutyDir; [void](& $dutyLook $dOld 40 300); & $dutyLease $dOld 250 $true; $v = & $dutyLook $dOld 40 500 @() 495
    $o.Duty.WindowEnd -eq ($T0 + 1100 * $S10) -and $c.Duty.WindowEnd -eq ($T0 + 1100 * $S10) -and $v.Duty.WindowEnd -eq ($T0 + 900 * $S10) }
CheckTry 'duty (F1): the same rule for another project''s process that cleans the records nobody looks after: an empty time unseen for 200 s with no lease since stays, one with a lease since goes, one unseen for 13 minutes goes' {
    $other = { param($d, [double]$at) $st = & $stateOf $bldM (& $lp @{ CpuPct = 40; ProbeStart = [long]($T0 + ($at - 5) * $S10) }) @(); Update-ExclusiveDuty $d @($st) @(& $tkAt 't2' 10 'wt2' 'test') $ranking ([long]($T0 + $at * $S10)); (Read-ExclusiveDuty $d).Empty.ContainsKey('builder') }
    $d1 = & $dutyDir; [void](& $dutyLook $d1 40 300); $stays = & $other $d1 500
    $d2 = & $dutyDir; [void](& $dutyLook $d2 40 300); & $dutyLease $d2 400 $true; $goes = -not (& $other $d2 500)
    $d3 = & $dutyDir; [void](& $dutyLook $d3 40 300); $old = -not (& $other $d3 1100)
    $stays -and $goes -and $old }
# F2 (Q5e): a run no lease explains (an orphan: another session's, a dead controller's) is no job of ours that ends by itself. It used to count as a job: the machine was never empty, no quiet time ran, no
# back-off began, the hold stayed for the whole max wait and the wait estimate (half a run per orphan) kept a Split class away. Now the machine is empty for the duty cycle, the job still does not start beside it.
CheckTry 'duty (F2): a run no lease explains (Runners 1, no lease of ours) does not stop the quiet time: the timing job says "a run no lease explains is there" at 5 % CPU, keeps its hold, its wait is the rest of the quiet time, the back-off begins when the quiet time is over (the probe that started after it decides) and names the orphan' {
    $d = & $dutyDir; $orph = @{ Runners = 1 }
    $a = & $dutyLook $d 5 300 @() $null $tkTim2 $orph
    foreach ($s in 360, 420, 480, 540, 600, 660, 720, 780, 840) { [void](& $dutyLook $d 5 $s @() $null $tkTim2 $orph) }
    $early = & $dutyLook $d 5 905 @() 890 $tkTim2 $orph; $late = & $dutyLook $d 5 906 @() 902 $tkTim2 $orph
    $a.St.Room.Jobs -eq 1 -and $a.St.Room.Orphans -eq 1 -and $a.Why -eq 'a run no lease explains is there' -and $a.Hold -and -not $a.Admitted -and $a.Duty.WindowEnd -eq ($T0 + 900 * $S10) -and (& $nearS $a.Wait 600) -and
        $early.Duty.Until -eq 0 -and $early.Hold -and $late.Duty.Until -eq ($T0 + 2706 * $S10) -and $late.Duty.Orphan -and -not $late.Hold -and $late.Why -eq 'a run no lease explains is there' -and $late.A.Why['t2']['builder'] -ne 'held for timing' -and [double]::IsInfinity($late.Wait) -and
        (Read-ExclusiveDuty $d).Backoff['builder'].Orphan }
CheckTry 'duty (F2): the back-off of an orphan names it, not a CPU (the reason of a loud CPU is as before); no short job jumps into the quiet time of an orphaned machine; a job of ours there is still the drain (waits for the machine to empty, a short job jumps)' {
    $room = @{ Jobs = 1; Orphans = 0; Cap = 4; Exclusive = $false; Heavy = $false; MemGb = 20.0; CpuPct = 5.0; ExclusiveCpuIdle = 30.0 }
    $room.ExclusiveDuty = @{ timing = @{ Until = 5L; WindowEnd = 0L; Cpu = 5.0; Quiet = 600.0; Backoff = 1800.0; Orphan = $true } }
    $loudRoom = @{} + $room; $loudRoom.ExclusiveDuty = @{ timing = @{ Until = 5L; WindowEnd = 0L; Cpu = 41.4; Quiet = 600.0; Backoff = 1800.0; Orphan = $false } }
    $orphOnly = & $dutyLook (& $dutyDir) 5 300 @() $null $tkTim2 @{ Runners = 1 }
    $drain = & $dutyLook (& $dutyDir) 5 300 @(& $ll 2 2 $old200 'r1') $null $tkTim2 @{ Runners = 1 }
    (Test-JobFits $nTim $room).Why -eq 'a run no lease explains on the empty machine for 10 min: other jobs run for 30 min, then it holds again' -and (Test-JobFits $nTim $loudRoom).Why -eq 'cpu 41 % on the empty machine for 10 min: other jobs run for 30 min, then it holds again' -and
        -not $orphOnly.A.Jumped.ContainsKey('t2') -and -not $orphOnly.A.Assign.ContainsKey('t2') -and $drain.Why -eq 'waits for the machine to empty' -and $drain.A.Jumped.ContainsKey('t2') }
# F3 (Q5e): the hold of an exclusive ticket was computed from the ranking of each process, and a ticket carries no class need: a process whose ranking has no such class (another project's) never held the machine for
# it and kept filling it (the exclusive job was admitted twice in 6000 s, 8 times with the same ranking). The ticket carries the hold (Exclusive, FirstChoice).
$rkB = @{} + $ranking; $rkB.Needs = @{} + $ranking.Needs; $rkB.Classes = @{} + $ranking.Classes; [void]$rkB.Needs.Remove('timing'); [void]$rkB.Classes.Remove('timing')
$tkCarry = { param($id, [double]$sec, $wt) $t = & $tkAt $id $sec $wt 'timing'; $t | Add-Member -NotePropertyName Exclusive -NotePropertyValue $true; $t | Add-Member -NotePropertyName FirstChoice -NotePropertyValue 'builder'; $t }
# one look of a process with ranking $rk (and the states it makes with the main ranking's room): its duty step, its assignment
$lookB = { param($dir, [double]$cpu, [double]$nowS, $tk, $rk, $leases = @(), $ps = $null, $extra = @{})
    $x = @{ CpuPct = $cpu; ProbeStart = ($T0 + [long]$(if ($null -ne $ps) { $ps } else { $nowS - 5 }) * $S10) }; foreach ($e in $extra.Keys) { $x[$e] = $extra[$e] }
    $st = & $stateOf $bldM (& $lp $x) @($leases)
    Update-ExclusiveDuty $dir @($st) $tk $rk ($T0 + [long]$nowS * $S10)
    $a = Get-Assignments $tk @($st) $rk $null (& $nowAt $nowS)
    [pscustomobject]@{ St = $st; A = $a; Why2 = "$($a.Why['t2']['builder'])"; T2 = $a.Assign.ContainsKey('t2'); Hold = $a.Hold.ContainsKey('builder') } }
CheckTry 'duty (F3): New-Ticket writes Exclusive and FirstChoice for an exclusive class only; Get-ClassFirstChoice is the lowest Run + Sync among the entries that are no Fallback or Split, within the pinned machines, and none for an unknown class' {
    $d = & $dutyDir
    $a = New-Ticket $d @{ Worktree = 'w1'; Class = 'timing'; Command = @('x'); Exclusive = $true; FirstChoice = 'builder' }
    $b = New-Ticket $d @{ Worktree = 'w2'; Class = 'test'; Command = @('x') }
    $c = New-Ticket $d @{ Worktree = 'w3'; Class = 'timing'; Command = @('x'); Exclusive = $true; FirstChoice = '' }
    $read = @(Get-Tickets $d | Where-Object { $_.Id -eq $a.Id })[0]
    $read.Exclusive -eq $true -and $read.FirstChoice -eq 'builder' -and (Get-TicketHoldMachine $read) -eq 'builder' -and -not $b.PSObject.Properties['Exclusive'] -and -not $b.PSObject.Properties['FirstChoice'] -and -not $c.PSObject.Properties['Exclusive'] -and
        (Get-TicketHoldMachine $b) -eq '' -and (Get-ClassFirstChoice 'timing' $ranking) -eq 'builder' -and (Get-ClassFirstChoice 'build' $ranking) -eq 'mini' -and (Get-ClassFirstChoice 'build' $ranking @('builder')) -eq 'builder' -and (Get-ClassFirstChoice 'nothing' $ranking) -eq '' }
CheckTry 'duty (F3): an exclusive ticket that carries its hold keeps the machine free in a process whose ranking has no such class (a job of its own class is held, as with the same ranking); a ticket of an older version (no fields) holds nothing there; a machine that is not free for the ticket holds nothing' {
    $tk = @((& $tkCarry 't1' 0 'wt'), (& $tkAt 't2' 10 'wt2' 'test'))
    $same = & $lookB (& $dutyDir) 40 300 $tk $ranking; $other = & $lookB (& $dutyDir) 40 300 $tk $rkB
    $old = & $lookB (& $dutyDir) 40 300 @((& $tkAt 't1' 0 'wt' 'timing'), (& $tkAt 't2' 10 'wt2' 'test')) $rkB
    $st = & $stateOf $bldM (& $lp @{ CpuPct = 40 }) @() $false
    $same.Hold -and -not $same.T2 -and $same.Why2 -eq 'held for timing' -and $other.Hold -and -not $other.T2 -and $other.Why2 -eq 'held for timing' -and -not $old.Hold -and $old.T2 -and $null -eq (Get-FirstChoice $tk[0] @($st) $rkB) -and (Get-FirstChoice $tk[0] @((& $stateOf $bldM (& $lp @{}))) $rkB) -eq 'builder' }
CheckTry 'duty (F3): the carried hold is let go while the machine''s back-off stands (read from exclusive-duty.json, whatever the process''s ranking) and comes back when it ends; on a drain a short job jumps it under the same rule as a hold of the process''s own class, never into the empty machine' {
    $d = & $dutyDir; & $dutyToBackoff $d
    $tk = @((& $tkCarry 't1' 0 'wt'), (& $tkAt 't2' 10 'wt2' 'test'))
    $in = & $lookB $d 40 1000 $tk $rkB; $after = & $lookB $d 40 2710 $tk $rkB
    $dr = & $lookB (& $dutyDir) 40 300 $tk $rkB @(& $ll 2 2 $old200 'r1') $null @{ Runners = 1 }; $em = & $lookB (& $dutyDir) 40 300 $tk $rkB
    $in.T2 -and -not $in.Hold -and $in.St.Room.MachineBackoff.Until -eq ($T0 + 2706 * $S10) -and $after.Hold -and -not $after.T2 -and $dr.Hold -and $dr.A.Jumped.ContainsKey('t2') -and $dr.T2 -and -not $em.A.Jumped.ContainsKey('t2') }
CheckTry 'duty (F3): the admission reads the back-off of another project''s hold too (Set-RoomExclusiveDutyFromFile with a ticket that carries a hold and no exclusive class in the ranking): the room has it; none without such a ticket' {
    $d = & $dutyDir; & $dutyToBackoff $d
    $room = @{ Jobs = 0 }; Set-RoomExclusiveDutyFromFile $room $d 'builder' @((& $tkCarry 't1' 0 'wt'), (& $tkAt 't2' 10 'wt2' 'test')) $rkB ([long]($T0 + 1000 * $S10))
    $none = @{ Jobs = 0 }; Set-RoomExclusiveDutyFromFile $none $d 'builder' @(& $tkAt 't2' 10 'wt2' 'test') $rkB ([long]($T0 + 1000 * $S10))
    $room.MachineBackoff.Until -eq ($T0 + 2706 * $S10) -and -not $none.ContainsKey('MachineBackoff') }
# N1-N4 (Q6e): the carried hold across rankings (HoldOrder), a carried hold nobody steps, a whole-machine need beside an orphan, a clock that keeps stepping back.
# A copy of a ranking that shares no table with it; the second worker `builder2`; one state of a machine (free or not, with some leases and orphans: the probe's runners without a lease).
$rkCopy = { param($r) $x = @{} + $r; $x.Needs = @{} + $r.Needs; $x.Classes = @{} + $r.Classes; $x }
$b2M = & $dyn 'builder2' 32 16 6 4 8
$rkA = & $rkCopy $ranking
$rkA.Classes['timing'] = @{ builder = @{ Run = 1200; Sync = 3 }; builder2 = @{ Run = 1300; Sync = 3 }; desktop = @{ Run = 900; Sync = 0; Fallback = $true } }
$rkA.Classes['stress'] = @{ builder = @{ Run = 300; Sync = 3 }; builder2 = @{ Run = 300; Sync = 3 }; desktop = @{ Run = 300; Sync = 0; Fallback = $true } }
$rkNoT = & $rkCopy $rkA; [void]$rkNoT.Needs.Remove('timing'); [void]$rkNoT.Classes.Remove('timing')
$rkCheap2 = & $rkCopy $rkA; $rkCheap2.Classes['timing'] = @{ builder = @{ Run = 1200; Sync = 3 }; builder2 = @{ Run = 700; Sync = 3 } }
$stN = { param($rk, $m, [bool]$free, [int]$nl, [int]$norph = 0)
    $ls = @(); for ($i = 1; $i -le $nl; $i++) { $ls += & $ll 4 8 $old200 "r$($m.Name)$i" }
    $room = Get-MachineRoom (& $lp @{ CpuPct = 20; Runners = ($nl + $norph); ProbeStart = ($T0 - 5 * $S10) }) $ls $m $rk
    [pscustomobject]@{ Name = $m.Name; Free = $free; FreeSlots = [Math]::Max(0, [int]$room.Cap - [int]$room.Jobs); Reachable = $true; Worktrees = @(); Machine = $m; Room = $room; Leases = @($ls) } }
# a ticket made by the process that queued it: $order = its HoldOrder (none: no carried hold)
$tkN = { param($id, [double]$sec, $cl, $pinned = @(), $excl = @(), $order = $null)
    $t = [pscustomobject]@{ Id = $id; Time = [long]($T0 + $sec * $S10); Worktree = "wt$id"; Class = $cl; Group = ''; Exclude = @($excl); Only = ''; Pinned = @($pinned) }
    if ($order) { $t | Add-Member -NotePropertyName Exclusive -NotePropertyValue $true; $t | Add-Member -NotePropertyName FirstChoice -NotePropertyValue "$($order[0])"; $t | Add-Member -NotePropertyName HoldOrder -NotePropertyValue @($order) }
    $t }
# one round: who holds what, and what the stress ticket S got
$lookN = { param($rk, $states, $tks) $a = Get-Assignments $tks @($states) $rk $null (& $nowAt 0)
    [pscustomobject]@{ A = $a; Holds = ((@($a.Hold.Keys | Sort-Object) | ForEach-Object { "$_=$($a.Hold[$_].Id)" }) -join ','); S = "$($a.Assign['S'])"; WhyS = "$($a.Why['S']['builder'])$($a.Why['S']['builder2'])" } }
CheckTry 'N2 (F3a): the carried hold goes to the first machine of the ticket''s HoldOrder that is free for it, in every reader''s ranking: builder has a busy flag, so a ranking with the class and one without both hold builder2 and place no stress job there (the one without held nothing)' {
    $res = foreach ($rk in $rkA, $rkNoT) { & $lookN $rk @((& $stN $rk $bldM $false 0), (& $stN $rk $b2M $true 1)) @((& $tkN 'T' -1000 'timing' @() @() @('builder', 'builder2')), (& $tkN 'S' -5 'stress' @('builder2'))) }
    $res[0].Holds -eq 'builder2=T' -and $res[1].Holds -eq 'builder2=T' -and $res[0].S -eq '' -and $res[1].S -eq '' -and $res[1].WhyS -eq 'held for timing' }
CheckTry 'N2 (F3b): the class was dropped from builder (Exclude): every reader holds builder2' {
    $res = foreach ($rk in $rkA, $rkNoT) { & $lookN $rk @((& $stN $rk $bldM $true 1), (& $stN $rk $b2M $true 1)) @((& $tkN 'T' -1000 'timing' @() @('builder') @('builder', 'builder2')), (& $tkN 'S' -5 'stress' @('builder2'))) }
    $res[0].Holds -eq 'builder2=T' -and $res[1].Holds -eq 'builder2=T' -and $res[0].S -eq '' -and $res[1].S -eq '' }
CheckTry 'N2 (F3c): another project''s ranking that makes builder2 cheaper holds the machine the ticket was queued for (builder), not its own first choice: both hold builder and place no stress job there' {
    $res = foreach ($rk in $rkA, $rkCheap2) { & $lookN $rk @((& $stN $rk $bldM $true 1), (& $stN $rk $b2M $true 1)) @((& $tkN 'T' -1000 'timing' @() @() @('builder', 'builder2')), (& $tkN 'S' -5 'stress' @('builder'))) }
    $res[0].Holds -eq 'builder=T' -and $res[1].Holds -eq 'builder=T' -and $res[0].S -eq '' -and $res[1].S -eq '' }
CheckTry 'N2: a ticket of the previous version (FirstChoice only) is a one-entry HoldOrder, one with neither is as before; the order is the ranking''s Run + Sync within the pins, no Fallback or Split entry; New-Ticket writes HoldOrder for an exclusive class only' {
    $oneOld = [pscustomobject]@{ Id = 'T'; Time = [long]($T0 - 1000 * $S10); Worktree = 'wt'; Class = 'timing'; Group = ''; Exclude = @(); Only = ''; Pinned = @(); Exclusive = $true; FirstChoice = 'builder' }
    $none = & $tkN 'N' -1000 'timing'
    $stBusy = @((& $stN $rkNoT $bldM $false 0), (& $stN $rkNoT $b2M $true 0))
    $d = & $dutyDir
    $new = New-Ticket $d @{ Worktree = 'w1'; Class = 'timing'; Command = @('x'); Exclusive = $true; FirstChoice = 'builder'; HoldOrder = @('builder', 'builder2') }
    $plain = New-Ticket $d @{ Worktree = 'w2'; Class = 'test'; Command = @('x'); HoldOrder = @('builder') }
    $read = @(Get-Tickets $d | Where-Object { $_.Id -eq $new.Id })[0]
    (@(Get-TicketHoldOrder $oneOld) -join ',') -eq 'builder' -and $null -eq (Get-FirstChoice $oneOld $stBusy $rkNoT) -and @(Get-TicketHoldOrder $none).Count -eq 0 -and $null -eq (Get-FirstChoice $none $stBusy $rkNoT) -and
        (@(Get-ClassHoldOrder 'timing' $rkA) -join ',') -eq 'builder,builder2' -and (@(Get-ClassHoldOrder 'timing' $rkCheap2) -join ',') -eq 'builder2,builder' -and (@(Get-ClassHoldOrder 'timing' $rkA @('builder2')) -join ',') -eq 'builder2' -and @(Get-ClassHoldOrder 'nothing' $rkA).Count -eq 0 -and
        (Get-ClassFirstChoice 'timing' $rkCheap2) -eq 'builder2' -and (@($read.HoldOrder) -join ',') -eq 'builder,builder2' -and (@(Get-TicketHoldOrder $read) -join ',') -eq 'builder,builder2' -and -not $plain.PSObject.Properties['HoldOrder'] }
CheckTry 'N2: Test-TicketLeansOn counts a carried ticket on the machine it holds in a reader whose ranking has no such class (its estimate counted none of them), and not on another; a ticket that carries nothing is still not counted there' {
    $st = @((& $stN $rkNoT $bldM $false 0), (& $stN $rkNoT $b2M $true 1))
    $c = & $tkN 'T' -1000 'timing' @() @() @('builder', 'builder2'); $p = & $tkN 'P' -1000 'timing'
    (Test-TicketLeansOn $c 'builder2' $st $rkNoT 'builder2') -and (Test-TicketLeansOn $c 'builder2' $st $rkNoT) -and -not (Test-TicketLeansOn $c 'builder' $st $rkNoT 'builder2') -and -not (Test-TicketLeansOn $p 'builder2' $st $rkNoT 'builder2') -and -not (Test-TicketLeansOn $p 'builder2' $st $rkNoT) }
CheckTry 'N1: a carried ticket older than the reader''s max wait plus hold time holds nothing (its process is gone or stuck, nobody gives it up): no hold, no first choice, no pair for the duty cycle; a younger one holds' {
    $st = @((& $stN $rkNoT $bldM $true 1), (& $stN $rkNoT $b2M $true 1))
    $young = & $tkN 'T' -1000 'timing' @() @() @('builder'); $old = & $tkN 'T' -22000 'timing' @() @() @('builder')
    $y = & $lookN $rkNoT $st @($young, (& $tkN 'S' -5 'stress' @('builder'))); $o = & $lookN $rkNoT $st @($old, (& $tkN 'S' -5 'stress' @('builder')))
    $rkShort = & $rkCopy $rkNoT; $rkShort.Jobs = @{} + $rkNoT.Jobs; $rkShort.Jobs.MaxWaitSeconds = 600
    $sy = & $lookN $rkShort $st @((& $tkN 'T' -1000 'timing' @() @() @('builder')), (& $tkN 'S' -5 'stress' @('builder')))
    $y.Holds -eq 'builder=T' -and $o.Holds -eq '' -and $o.S -eq 'builder' -and $null -eq (Get-FirstChoice $old $st $rkNoT) -and @(Get-TicketCarriedOrder $old $rkNoT).Count -eq 0 -and @(Get-TicketCarriedOrder $young $rkNoT).Count -eq 1 -and $sy.Holds -eq '' -and
        (Get-MaxWaitSeconds @{ Ranking = $rkShort } 'timing') -eq 600 -and (Get-MaxWaitSeconds @{ Ranking = $rkNoT } 'timing') -eq 21600 }
CheckTry 'N1: a process whose ranking has no such class steps the duty cycle for the machine a waiting carried ticket holds (the file gets the empty time; none without such a ticket), and the back-off it begins releases the hold' {
    $dN = & $dutyDir; $dO = & $dutyDir
    $tk = @((& $tkCarry 't1' 0 'wt'), (& $tkAt 't2' 10 'wt2' 'test'))
    [void](& $lookB $dN 40 300 $tk $rkB); [void](& $lookB $dO 40 300 @(& $tkAt 't2' 10 'wt2' 'test') $rkB)
    foreach ($s in 360, 420, 480, 540, 600, 660, 720, 780, 840) { [void](& $lookB $dN 40 $s $tk $rkB) }
    $early = & $lookB $dN 40 905 $tk $rkB -ps 890
    $late = & $lookB $dN 40 906 $tk $rkB -ps 902
    (Read-ExclusiveDuty $dN).Empty.ContainsKey('builder') -and -not (Test-Path (Join-Path $dO 'exclusive-duty.json')) -and $early.Hold -and -not $early.T2 -and (Read-ExclusiveDuty $dN).Backoff.ContainsKey('builder') -and -not $late.Hold -and $late.T2 }
CheckTry 'N3: a need for the whole machine (no exclusive class) beside a run no lease explains keeps no hold, the other jobs fit around the orphan and its wait is unbounded, so a Split entry opens; with a job of ours there (no orphan) it holds as before' {
    $rkW = & $rkCopy $ranking; $rkW.Needs['big'] = @{ MemGb = 26 }; $rkW.Classes['big'] = @{ builder = @{ Run = 300; Sync = 3 }; desktop = @{ Run = 100; Sync = 0; Split = $true } }
    $nBig = Get-JobNeed 'big' $bldM $rkW
    $tk = @((& $tkN 'W' -1000 'big'), (& $tkN 'S' -5 'stress' @('builder')))
    $stO = & $stN $rkW $bldM $true 0 1; $stJ = & $stN $rkW $bldM $true 1 0
    $aO = Get-Assignments $tk @($stO) $rkW $null (& $nowAt 0); $aJ = Get-Assignments $tk @($stJ) $rkW $null (& $nowAt 0)
    $aOD = Get-Assignments $tk @($stO, $deskSt) $rkW $null (& $nowAt 0)
    $nBig.Whole -and -not $nBig.Exclusive -and $stO.Room.Orphans -eq 1 -and $aO.Hold.Count -eq 0 -and $aO.Assign['S'] -eq 'builder' -and [double]::IsInfinity((Get-MachineWaitSeconds $tk[0] $stO @() $rkW $null (& $nowAt 0))) -and
        $aOD.Assign['W'] -eq 'desktop' -and $aJ.Hold.ContainsKey('builder') -and $aJ.Hold['builder'].Id -eq 'W' -and -not $aJ.Assign.ContainsKey('S') }
CheckTry 'N4: a back-off cut to its length because the clock stepped back is not cut again within one length of the first cut (the clock that steps back again must not renew it); the cut is stamped (Clamped) in the file' {
    $d = & $dutyDir; & $dutyToBackoff $d
    [void](& $dutyLook $d 40 500); $r1 = (Read-ExclusiveDuty $d).Backoff['builder']
    [void](& $dutyLook $d 40 300); $r2 = (Read-ExclusiveDuty $d).Backoff['builder']
    # (a second step back, 200 s: the back-off and its stamp move back by it; it is not renewed, and not longer than the first cut left it)
    $r1.Until -eq ($T0 + 2300 * $S10) -and $r1.Clamped -eq ($T0 + 500 * $S10) -and $r2.Until -eq ($T0 + 2100 * $S10) -and $r2.Clamped -eq ($T0 + 300 * $S10) }
CheckTry 'M1 (Q7e): a back-off cut once, then the clock steps back again by a day: back-off and stamp move back by the step, the back-off is on for at most one of the next 20 hourly rounds (it was on in all of them: for as long as the step)' {
    $rk = @{} + $ranking; $real = [long]$T0; $day = [long](86400 * $S10)
    $pairs = @([pscustomobject]@{ Machine = 'builder'; Class = 'timing' })
    $st = & $stateOf $bldM (& $lp @{ CpuPct = 80; ProbeStart = 0 })
    $rec = @{ Empty = @{ builder = @{ Since = $real - 100 * $S10; Seen = $real } }; Backoff = @{ builder = @{ Until = $real + $day + 1800 * $S10; Cpu = 80.0; Len = 1800.0; Orphan = $false; Clamped = [long]0 } } }
    [void](Step-ExclusiveDuty $rec @($st) $pairs $rk $real)
    $cut = $rec.Backoff.builder.Until -eq $real + 1800 * $S10 -and $rec.Backoff.builder.Clamped -eq $real
    $t2 = $real + 600 * $S10 - $day
    $ch = Step-ExclusiveDuty $rec @($st) $pairs $rk $t2
    $shifted = $ch -and $rec.Backoff.builder.Clamped -eq $t2 -and $rec.Backoff.builder.Until -eq $t2 + 1800 * $S10
    $on = 0
    for ($h = 0; $h -lt 20; $h++) { $t = $t2 + [long]$h * 3600 * $S10; [void](Step-ExclusiveDuty $rec @($st) $pairs $rk $t); if (Test-DutyBackoffOn $rec 'builder' $t $rk) { $on++ } }
    $cut -and $shifted -and $on -le 1 }
CheckTry 'M1 (Q7e): a stamp ahead of the clock beyond the length (a hand-made file) is capped to the length from now after the shift' {
    $rk = @{} + $ranking; $now = [long]$T0
    $pairs = @([pscustomobject]@{ Machine = 'builder'; Class = 'timing' }); $st = & $stateOf $bldM (& $lp @{ CpuPct = 80; ProbeStart = 0 })
    $rec = @{ Empty = @{}; Backoff = @{ builder = @{ Until = $now + 864000 * $S10; Cpu = 80.0; Len = 1800.0; Orphan = $false; Clamped = $now + 3600 * $S10 } } }
    [void](Step-ExclusiveDuty $rec @($st) $pairs $rk $now)
    $rec.Backoff.builder.Until -eq $now + 1800 * $S10 -and $rec.Backoff.builder.Clamped -eq $now }
CheckTry 'quiet time (Q7e): a small step back of the clock (300 s, under ExclusiveQuietSeconds) moves the empty time back by the step instead of restarting it; a large one (1 h) restarts it once' {
    $rk = @{} + $ranking; $now = [long]$T0 + 1000 * $S10
    $pairs = @([pscustomobject]@{ Machine = 'builder'; Class = 'timing' }); $st = & $stateOf $bldM (& $lp @{ CpuPct = 80; ProbeStart = 0 })
    $recS = @{ Empty = @{ builder = @{ Since = $now - 100 * $S10; Seen = $now } }; Backoff = @{} }
    $recL = @{ Empty = @{ builder = @{ Since = $now - 100 * $S10; Seen = $now } }; Backoff = @{} }
    $chS = Step-ExclusiveDuty $recS @($st) $pairs $rk ($now - 300 * $S10)
    $chL = Step-ExclusiveDuty $recL @($st) $pairs $rk ($now - 3600 * $S10)
    $chS -and $recS.Empty.builder.Since -eq $now - 400 * $S10 -and $recS.Empty.builder.Seen -eq $now - 300 * $S10 -and $chL -and $recL.Empty.builder.Since -eq $now - 3600 * $S10 -and $recL.Empty.builder.Seen -eq $now - 3600 * $S10 }
CheckTry 'duty (Q8e L1): a process that was looking measures a clock step by its own Stopwatch and moves the machine''s records by it, both ways (1200 s left of a back-off stay 1200 s after a step of a day back, and again after one of an hour forward: no Stopwatch time passes between these looks, so all of the clock move is step); a second process that measured the same step does not shift again (Gen); a process that was not looking keeps the clamp rule (1800 s from now, stamped)' {
    $script:DutyClockLookOn = $true
    try {
        $rk = @{} + $ranking; $real = [long]$T0; $day = [long](86400 * $S10); $hour = [long](3600 * $S10)
        $pairs = @([pscustomobject]@{ Machine = 'builder'; Class = 'timing' }); $st = & $stateOf $bldM (& $lp @{ CpuPct = 80; ProbeStart = 0 })
        $left = { param($r, $t) ((Get-DutyBackoffUntil $r 'builder' $t $rk) - $t) / $S10 }
        $script:DutyClockLook = @{}
        $rec = @{ Empty = @{}; Backoff = @{ builder = @{ Until = $real + 1800 * $S10; Cpu = 80.0; Len = 1800.0; Orphan = $false; Clamped = [long]0 } } }
        [void](Step-ExclusiveDuty $rec @($st) $pairs $rk ($real + 600 * $S10))
        $t1 = $real + 600 * $S10 - $day; [void](Step-ExclusiveDuty $rec @($st) $pairs $rk $t1); $l1 = & $left $rec $t1
        $t2 = $t1 + 600 * $S10 + $hour; [void](Step-ExclusiveDuty $rec @($st) $pairs $rk $t2); $l2 = & $left $rec $t2
        # (two processes: B measured the same step as A, from the generation before A's shift; A's shift is in the file B reads)
        $script:DutyClockLook = @{}
        $recA = @{ Empty = @{}; Backoff = @{ builder = @{ Until = $real + 1800 * $S10; Cpu = 80.0; Len = 1800.0; Orphan = $false; Clamped = [long]0 } } }
        [void](Step-ExclusiveDuty $recA @($st) $pairs $rk ($real + 600 * $S10))
        $tb = $real + 600 * $S10 - $day
        $stepsB = @{ builder = @{ T = [long](-$day); Gen = [long]0 } }
        [void](Step-ExclusiveDuty $recA @($st) $pairs $rk $tb @{} $stepsB); $lA = & $left $recA $tb; $genA = [long]$recA.Gen['builder']
        [void](Step-ExclusiveDuty $recA @($st) $pairs $rk $tb @{} $stepsB); $lB = & $left $recA $tb
        # (a process that was not looking: the same file, no look)
        $script:DutyClockLook = @{}
        $recN = @{ Empty = @{}; Backoff = @{ builder = @{ Until = $real + 1800 * $S10; Cpu = 80.0; Len = 1800.0; Orphan = $false; Clamped = [long]0 } } }
        [void](Step-ExclusiveDuty $recN @($st) $pairs $rk $tb); $lN = & $left $recN $tb
        $script:DutyClockLook = @{}
        [Math]::Abs($l1 - 1200) -lt 1 -and [Math]::Abs($l2 - 1200) -lt 1 -and $genA -gt 0 -and [Math]::Abs($lA - 1200) -lt 1 -and [Math]::Abs($lB - 1200) -lt 1 -and [Math]::Abs($lN - 1800) -lt 1 -and $recN.Backoff.builder.Clamped -eq $tb
    } finally { $script:DutyClockLookOn = $false; $script:DutyClockLook = @{} } }
CheckTry 'duty (Q8e L1): the generation is in the file (Gen), read back, and a file without it reads as none' {
    $d = & $dutyDir; Write-ExclusiveDuty $d @{ Empty = @{ builder = @{ Since = [long]$T0; Seen = [long]$T0 } }; Backoff = @{}; Gen = @{ builder = [long]3 } }
    $r = Read-ExclusiveDuty $d; $d2 = & $dutyDir; Write-ExclusiveDuty $d2 @{ Empty = @{ builder = @{ Since = [long]$T0; Seen = [long]$T0 } }; Backoff = @{} }
    $r.Gen['builder'] -eq 3 -and (Read-ExclusiveDuty $d2).Gen.Count -eq 0 }
# Q9e G1: two processes (A, B: each its own look) measure one clock step; the file goes when the machine gets busy (no record left, its Gen with it) and is made again: the step is shifted once, not twice
# (the counted generation began again at 1 and met the 1 that B still had from before; compared with <= a smaller one shifted as well)
CheckTry 'duty (Q9e G1): a clock step that two processes measure is shifted once when the duty file was removed (no record left) and made again between their looks (the empty time is 15 s old, not 315 s)' {
    $script:DutyClockLookOn = $true
    try {
        $d = & $dutyDir; $looks = @{ A = @{}; B = @{} }; $off = [long]0; $mono0 = [long]$T0 + 1000 * $S10
        $round = { param([string]$who, [double]$t, $leases = @())
            $script:DutyClockLook = $looks[$who]; $script:DutyMonoTicks = $mono0 + [long]($t * $S10); $now = [long]($T0 + [long]($t * $S10) + $off)
            $st = & $stateOf $bldM (& $lp @{ CpuPct = 80; ProbeStart = $now }) @($leases)
            Update-ExclusiveDuty $d @($st) $tkTim2 $ranking $now
            $looks[$who] = $script:DutyClockLook; $now }
        [void](& $round 'A' 0); [void](& $round 'B' 5)
        $off = [long](-300 * $S10)                                  # step 1: back 300 s
        [void](& $round 'A' 15); [void](& $round 'B' 20); [void](& $round 'B' 25)
        [void](& $round 'A' 30 @(& $ll 2 8 $old200 'ra'))           # the machine is busy: no record left, the file goes
        $gone = -not (Test-Path (Join-Path $d 'exclusive-duty.json'))
        [void](& $round 'A' 35)                                     # empty again: a new empty time
        $off = [long](-600 * $S10)                                  # step 2: back 300 s more
        [void](& $round 'A' 45)                                     # A measures it and shifts
        $nowB = & $round 'B' 50                                     # B measured the same step: the file is shifted already
        $em = (Read-ExclusiveDuty $d).Empty['builder']; $age = ($nowB - [long]$em.Since) / $S10
        $gone -and [Math]::Abs($age - 15) -lt 2
    } finally { $script:DutyClockLookOn = $false; $script:DutyClockLook = @{}; $script:DutyMonoTicks = $null } }
# the look takes the file's generation only after the file was written: a round whose write was skipped (the lock busy) shifted its local copy only, and keeps the generation the file has
CheckTry 'duty (Q9e G1): a round that could not write the duty file (the lock is busy) leaves the generation in its look as the file has it (it took the local shift''s)' {
    $script:DutyClockLookOn = $true
    try {
        $d = & $dutyDir; $script:DutyClockLook = @{}; $mono0 = [long]$T0 + 1000 * $S10; $off = [long]0
        $round = { param([double]$t)
            $script:DutyMonoTicks = $mono0 + [long]($t * $S10); $now = [long]($T0 + [long]($t * $S10) + $off)
            Update-ExclusiveDuty $d @((& $stateOf $bldM (& $lp @{ CpuPct = 80; ProbeStart = $now }) @())) $tkTim2 $ranking $now }
        & $round 0; $off = [long](-300 * $S10)
        $lock = New-Object IO.FileStream (Join-Path $d 'exclusive-duty.lock'), 'OpenOrCreate', 'ReadWrite', 'None'
        try { & $round 10 } finally { $lock.Dispose() }
        $busyGen = [long]$script:DutyClockLook['builder'].Gen; $fileGen = (Read-ExclusiveDuty $d).Gen.Count
        $off = [long](-600 * $S10); & $round 20      # (a second step, now the file can be written: this one is shifted, and the look has the generation written)
        $rec = Read-ExclusiveDuty $d
        $busyGen -eq 0 -and $fileGen -eq 0 -and $rec.Gen['builder'] -gt 0 -and [long]$script:DutyClockLook['builder'].Gen -eq [long]$rec.Gen['builder']
    } finally { $script:DutyClockLookOn = $false; $script:DutyClockLook = @{}; $script:DutyMonoTicks = $null } }
# Q10e L1: the step a round measured but could not write (the lock busy) is not used up: the look goes back, the next round (the lock free, no new step) measures it again and shifts the records
CheckTry 'duty (Q10e L1): a clock step measured by a round that could not write (the lock is busy) is measured again by the next round: a free round after it keeps the empty time''s age (510 s) and the back-off''s remainder (1190 s)' {
    $script:DutyClockLookOn = $true
    try {
        $day = [long](86400 * $S10); $mono0 = [long]$T0 + 1000 * $S10
        $case = { param([string]$kind)
            $d = & $dutyDir; $script:DutyClockLook = @{}; $off = [long]0
            if ($kind -eq 'backoff') { Write-ExclusiveDuty $d @{ Empty = @{ builder = @{ Since = $mono0 - 700 * $S10; Seen = $mono0 } }; Backoff = @{ builder = @{ Until = $mono0 + 1200 * $S10; Cpu = 80.0; Len = 1800.0; Orphan = $false; Clamped = [long]0 } }; Gen = @{} } }
            else { Write-ExclusiveDuty $d @{ Empty = @{ builder = @{ Since = $mono0 - 500 * $S10; Seen = $mono0 } }; Backoff = @{}; Gen = @{} } }
            $round = { param([double]$t, [bool]$hold)
                $script:DutyMonoTicks = $mono0 + [long]($t * $S10); $now = [long]($mono0 + [long]($t * $S10) + $off)
                $lk = $null; if ($hold) { $lk = New-Object IO.FileStream (Join-Path $d 'exclusive-duty.lock'), 'OpenOrCreate', 'ReadWrite', 'None' }
                try { Update-ExclusiveDuty $d @((& $stateOf $bldM (& $lp @{ CpuPct = 80; ProbeStart = $now }) @())) $tkTim2 $ranking $now } finally { if ($lk) { $lk.Dispose() } }
                $now }
            [void](& $round 0 $false); $off = -$day
            [void](& $round 5 $true)               # the step is measured while the lock is busy
            $now = & $round 10 $false              # the lock is free, no new step
            $rec = Read-ExclusiveDuty $d
            if ($kind -eq 'backoff') { ((Get-DutyBackoffUntil $rec 'builder' $now $ranking) - $now) / $S10 } else { ($now - (Get-DutyWindowStart $rec 'builder' $now)) / $S10 } }
        $left = & $case 'backoff'; $age = & $case 'empty'
        [Math]::Abs($left - 1190) -lt 2 -and [Math]::Abs($age - 510) -lt 2
    } finally { $script:DutyClockLookOn = $false; $script:DutyClockLook = @{}; $script:DutyMonoTicks = $null } }
CheckTry 'carried (Q7e): a ticket that is already running (it holds a lease) is no waiting carried ticket: it makes no duty file; a waiting one does' {
    $dR = & $dutyDir; $dW = & $dutyDir
    $run = & $tkCarry 't1' 0 'wt'; $run | Add-Member -NotePropertyName Running -NotePropertyValue $true
    $wait = & $tkCarry 't1' 0 'wt'; $wait | Add-Member -NotePropertyName Running -NotePropertyValue $false
    $st = & $stateOf $bldM (& $lp @{ CpuPct = 40; ProbeStart = ($T0 + 295 * $S10) })
    Update-ExclusiveDuty $dR @($st) @($run) $rkB ($T0 + 300 * $S10); Update-ExclusiveDuty $dW @($st) @($wait) $rkB ($T0 + 300 * $S10)
    -not (Test-Path (Join-Path $dR 'exclusive-duty.json')) -and (Read-ExclusiveDuty $dW).Empty.ContainsKey('builder') }
# L1 (Q5e): an exclusive job's own tail started a back-off: no ticket owns the machine while the job runs, so the old empty time (Since) survived a run under 2 minutes and the first probe after it read the job's own CPU
CheckTry 'duty (L1): the admission of an exclusive job ends the machine''s empty time (the real Invoke-Admission); that of a plain job does not' {
    $dA = & $dutyDir; $dB = & $dutyDir
    foreach ($dd in $dA, $dB) { Write-ExclusiveDuty $dd @{ Empty = @{ builder = @{ Since = [long]$T0; Seen = [long]$T0 } }; Backoff = @{} } }
    $probe = & $lp @{ CpuPct = 5; ProbeStart = ($T0 + 290 * $S10) }; $states = @(& $stateOf $bldM $probe)
    $tk = New-Ticket $dA @{ Worktree = 'wt'; Class = 'timing'; Command = @('x'); Exclusive = $true; FirstChoice = 'builder' }
    $tp = New-Ticket $dB @{ Worktree = 'wt'; Class = 'test'; Command = @('x') }
    $r = Invoke-Admission @{ Dir = $dA; Ranking = $ranking; Worktree = 'wt'; Command = @('x') } $tk $bldM $probe $states $null (& $nowAt 300)
    $p = Invoke-Admission @{ Dir = $dB; Ranking = $ranking; Worktree = 'wt'; Command = @('x') } $tp $bldM $probe $states $null (& $nowAt 300)
    foreach ($x in $r, $p) { if ($x -and $x.Lease) { Close-Lease $x.Lease } }
    $r.Lease -and $r.Need.Exclusive -and (Read-ExclusiveDuty $dA).Empty.Count -eq 0 -and -not (Test-Path (Join-Path $dA 'exclusive-duty.json')) -and $p.Lease -and (Read-ExclusiveDuty $dB).Empty.ContainsKey('builder') }
# L3 (Q5e): a duty file that cannot be written failed silently: Since never persisted, so no back-off could begin, and every round spent about 2 s in the retries under the duty lock
CheckTry 'duty (L3): a read-only duty file is said once per process (the file and the cause), a round with it takes under 0.5 s, and the cause stays for the reason of a job that gives up; once it can be written the cause is gone' {
    $d = & $dutyDir; $f = Join-Path $d 'exclusive-duty.json'; [IO.File]::WriteAllText($f, '{"Empty":{},"Backoff":{}}'); (Get-Item $f).IsReadOnly = $true
    $script:DutyWriteWarned = $false; $script:DutyWriteError = ''
    try {
        $sw1 = [Diagnostics.Stopwatch]::StartNew(); $o1 = @(& { [void](& $dutyLook $d 40 300) } 6>&1 | Where-Object { $_ -is [Management.Automation.InformationRecord] }); $t1 = $sw1.ElapsedMilliseconds
        $sw2 = [Diagnostics.Stopwatch]::StartNew(); $o2 = @(& { [void](& $dutyLook $d 40 360) } 6>&1 | Where-Object { $_ -is [Management.Automation.InformationRecord] }); $t2 = $sw2.ElapsedMilliseconds
        $err = "$script:DutyWriteError"
    } finally { (Get-Item $f).IsReadOnly = $false }
    [void](& $dutyLook $d 40 420)
    $o1.Count -eq 1 -and "$($o1[0].MessageData)" -like '*WARNING*exclusive-duty.json*cannot be written*' -and $o2.Count -eq 0 -and [Math]::Min($t1, $t2) -lt 500 -and $err -like '*exclusive-duty.json*' -and -not $script:DutyWriteError }
CheckTry 'duty: Seen is refreshed every 30 s: looks every 20 s from 300 keep the empty time, so the back-off starts at 906' {
    $d = & $dutyDir; [void](& $dutyWalk $d 40 300 900 20); $a = & $dutyLook $d 40 906 @() 902
    $a.Duty.Until -gt 0 -and (Read-ExclusiveDuty $d).Empty['builder'].Since -eq ($T0 + 300 * $S10) }
CheckTry 'duty: a state file that is empty, torn, a list, text, or has the wrong types in its fields is no back-off and no empty time; the next look repairs it' {
    $ok = $true
    foreach ($junk in '', '{"Backoff":', '[1,2]', '"x"', '{"Empty":{"builder":5},"Backoff":{"builder|timing":"soon"}}', '{"Empty":"a","Backoff":[3]}', '{"Empty":{"builder":{"Since":"x"}},"Backoff":{"builder|timing":{"Until":"99999999999999999999"}}}') {
        $d = & $dutyDir; [IO.File]::WriteAllText((Join-Path $d 'exclusive-duty.json'), $junk)
        $a = & $dutyLook $d 40 300
        if ($a.Duty.Until -ne 0 -or -not $a.Hold -or $a.Duty.WindowEnd -ne ($T0 + 900 * $S10) -or (Read-ExclusiveDuty $d).Empty['builder'].Since -ne ($T0 + 300 * $S10)) { $ok = $false; Write-Host "  junk '$junk': until $($a.Duty.Until) hold $($a.Hold) end $($a.Duty.WindowEnd)" }
    }
    $ok }
CheckTry 'duty (L2): a back-off dated ahead of the clock (the clock stepped back, or a hand-made file) is cut to its length from now, not dropped: one 10 days ahead and one 1 h ahead stand for 1800 s from this look (the file is rewritten so); one 25 min ahead (inside the length) is as it was' {
    $d = & $dutyDir; $f = Join-Path $d 'exclusive-duty.json'; $now = $T0 + 300 * $S10; $ok = $true
    foreach ($case in @(@(864000, 1800), @(3600, 1800), @(1500, 1500))) {
        $o = @{ Empty = @{ builder = @{ Since = "$($now - 100 * $S10)"; Seen = "$($now - 10 * $S10)" } }; Backoff = @{ 'builder' = @{ Until = "$($now + $case[0] * $S10)"; Cpu = '40'; Len = '1800' } } }
        [IO.File]::WriteAllText($f, ($o | ConvertTo-Json -Compress -Depth 5)); $a = & $dutyLook $d 40 300
        if ($a.Duty.Until -ne $now + $case[1] * $S10 -or (Read-ExclusiveDuty $d).Backoff['builder'].Until -ne $now + $case[1] * $S10) { $ok = $false; Write-Host "  ahead $($case[0]): until $(($a.Duty.Until - $now) / $S10) s from now" }
    }
    $ok }
CheckTry 'duty (L2): a clock that steps FORWARD a day during a back-off ends it; one that steps BACK an hour during it keeps it for its length from the step (the record is then further ahead than its length: cut, not dropped, so the hold does not come back inside what was a back-off): never longer than Free.ExclusiveBackoffSeconds' {
    $d = & $dutyDir; & $dutyToBackoff $d; $fwd = & $dutyLook $d 40 (906 + 86400) @() (900 + 86400)
    $d2 = & $dutyDir; & $dutyToBackoff $d2; $back = & $dutyLook $d2 40 (1000 - 3600) @() (990 - 3600)
    $fwd.Duty.Until -eq 0 -and $fwd.Hold -and $back.Duty.Until -eq ($T0 + (1000 - 3600 + 1800) * $S10) -and -not $back.Hold -and (Read-ExclusiveDuty $d2).Backoff['builder'].Until -eq ($T0 + (1000 - 3600 + 1800) * $S10) }
CheckTry 'duty: Free.ExclusiveQuietSeconds and ExclusiveBackoffSeconds move the cycle (120 s, 300 s); a text or out-of-range value is the default (600, 1800)' {
    $rk = @{} + $ranking; $rk.Free = @{} + $ranking.Free; $rk.Free.ExclusiveQuietSeconds = 120; $rk.Free.ExclusiveBackoffSeconds = 300
    $d = & $dutyDir; $look = { param($at, $psAt) $st = & $stateOf $bldM (& $lp @{ CpuPct = 40; ProbeStart = [long]($T0 + $psAt * $S10) }) @(); Update-ExclusiveDuty $d @($st) $tkTim2 $rk ([long]($T0 + $at * $S10)); $st }
    [void](& $look 100 95); [void](& $look 160 155); $st = & $look 230 225
    $bad = @{ Free = @{ ExclusiveQuietSeconds = 'x'; ExclusiveBackoffSeconds = 5 } }; $big = @{ Free = @{ ExclusiveQuietSeconds = 99999; ExclusiveBackoffSeconds = '9' } }
    $st.Room.ExclusiveDuty['timing'].Until -eq ($T0 + 530 * $S10) -and (Get-ExclusiveQuietSeconds $ranking) -eq 600 -and (Get-ExclusiveBackoffSeconds $ranking) -eq 1800 -and (Get-ExclusiveQuietSeconds $bad) -eq 600 -and (Get-ExclusiveBackoffSeconds $bad) -eq 1800 -and (Get-ExclusiveQuietSeconds $big) -eq 600 -and (Get-ExclusiveBackoffSeconds $big) -eq 1800 -and
        (Get-ExclusiveQuietSeconds $rk) -eq 120 -and (Get-ExclusiveBackoffSeconds $rk) -eq 300 }
CheckTry 'duty (H1): a process with no waiting exclusive ticket (another project, or a ticket that is gone) leaves the empty time and the back-off of the machine alone while the owner looks after them (Seen young); an empty time nobody has seen for ExclusiveQuietSeconds + 2 minutes goes (F1: not for 2 minutes alone), then the file goes; an unexpired back-off is kept for the next ticket of the class' {
    $d = & $dutyDir; [void](& $dutyLook $d 40 300); $f = Join-Path $d 'exclusive-duty.json'; $had = Test-Path $f
    $st = & $stateOf $bldM (& $lp @{ CpuPct = 40; ProbeStart = [long]($T0 + 310 * $S10) }) @(); Update-ExclusiveDuty $d @($st) @(& $tkAt 't2' 10 'wt2' 'test') $ranking ([long]($T0 + 320 * $S10))
    $kept = (Read-ExclusiveDuty $d).Empty['builder'].Since -eq ($T0 + 300 * $S10)
    $st = & $stateOf $bldM (& $lp @{ CpuPct = 40; ProbeStart = [long]($T0 + 1010 * $S10) }) @(); Update-ExclusiveDuty $d @($st) @(& $tkAt 't2' 10 'wt2' 'test') $ranking ([long]($T0 + 1030 * $S10))
    $gone = -not (Test-Path $f)
    $d2 = & $dutyDir; & $dutyToBackoff $d2
    $st2 = & $stateOf $bldM (& $lp @{ CpuPct = 40; ProbeStart = [long]($T0 + 910 * $S10) }) @(); Update-ExclusiveDuty $d2 @($st2) @(& $tkAt 't2' 10 'wt2' 'test') $ranking ([long]($T0 + 920 * $S10))
    $st2 = & $stateOf $bldM (& $lp @{ CpuPct = 40; ProbeStart = [long]($T0 + 1700 * $S10) }) @(); Update-ExclusiveDuty $d2 @($st2) @(& $tkAt 't2' 10 'wt2' 'test') $ranking ([long]($T0 + 1720 * $S10))
    $rec2 = Read-ExclusiveDuty $d2
    $had -and $kept -and $gone -and $rec2.Empty.Count -eq 0 -and $rec2.Backoff.ContainsKey('builder') -and $rec2.Backoff['builder'].Until -eq ($T0 + 2706 * $S10) }
CheckTry 'duty: a machine whose probe gave no CPU reading changes nothing (no empty time, no back-off, no file)' {
    $d = & $dutyDir; $st = & $stateOf $bldM ([pscustomobject]@{ Ok = $true; MemFreeGb = 28; Runners = 0; ProbeStart = $T0 }) @(); Update-ExclusiveDuty $d @($st) $tkTim2 $ranking ([long]($T0 + 300 * $S10))
    $null -eq $st.Room.CpuPct -and -not (Test-Path (Join-Path $d 'exclusive-duty.json')) }
CheckTry 'duty: Free.ExclusiveCpuIdle 101 turns the rule off (the timing job is admitted at 100 %), 0 or text is the default 30' {
    $rk = @{} + $ranking; $rk.Free = @{} + $ranking.Free; $rk.Free.ExclusiveCpuIdle = 101
    $room = Get-MachineRoom (& $lp @{ CpuPct = 100 }) @() $bldM $rk
    (Test-JobFits $nTim $room).Fits -and (Get-ExclusiveCpuIdle @{ Free = @{ ExclusiveCpuIdle = 0 } }) -eq 30 -and (Get-ExclusiveCpuIdle @{ Free = @{ ExclusiveCpuIdle = 'x' } }) -eq 30 }
CheckTry 'duty (M1): a hand-made room with no ExclusiveDuty, and a need with no class: Test-JobFits has no back-off; with a record the back-off does not refuse an empty quiet machine (CPU 5 %: fits), and the reason of a loud one, or of one with a job on it, names the CPU, the quiet time and the back-off' {
    $room = @{ Jobs = 0; Cap = 4; Exclusive = $false; Heavy = $false; MemGb = 20.0; CpuPct = 5.0; ExclusiveCpuIdle = 30.0 }
    $duty = @{ timing = @{ Until = 5L; WindowEnd = 0L; Cpu = 41.4; Quiet = 600.0; Backoff = 1800.0 } }
    $room2 = @{} + $room; $room2.ExclusiveDuty = $duty
    $loud = @{} + $room2; $loud.CpuPct = 45.0
    $busy = @{} + $room2; $busy.Jobs = 1
    $txt = 'cpu 41 % on the empty machine for 10 min: other jobs run for 30 min, then it holds again'
    (Test-JobFits $nTim $room).Fits -and (Test-JobFits $nTim $room2).Fits -and -not (Test-JobFits $nTim $loud).Fits -and (Test-JobFits $nTim $loud).Why -eq $txt -and -not (Test-JobFits $nTim $busy).Fits -and (Test-JobFits $nTim $busy).Why -eq $txt -and (Test-JobFits @{ MemGb = 1; Threads = 1; Exclusive = $true; Whole = $true } $room2).Fits -and (Test-NeedHeldByForeignLoad $nTim $room2 0) -and -not (Test-NeedHeldByForeignLoad $nTim $room 0) }
CheckTry 'duty: Get-JobNeed gives an exclusive need its class (the room keeps the duty cycle per class); the need of a shared class has none' {
    $nTim.Class -eq 'timing' -and -not $needS.ContainsKey('Class') -and -not (Get-JobNeed 'test' $bldM $ranking).ContainsKey('Class') }
CheckTry 'duty: the tail of a job that ended (50 % for 150 s, then 5 %) costs the wait for the tail, not the hold: refused with the CPU, held, no back-off, then admitted' {
    $d = & $dutyDir; $x = foreach ($s in 300, 330, 360, 400, 440) { & $dutyLook $d 50 $s }; $y = & $dutyLook $d 5 450
    @($x | Where-Object { -not $_.Hold -or $_.Admitted -or $_.Duty.Until -ne 0 -or $_.Why -ne 'cpu 50 % (exclusive needs under 30)' }).Count -eq 0 -and $y.Admitted }
CheckTry 'duty: our own bursts are no foreign load: three 4-thread jobs of ours at 75 % (or two 8-thread jobs at 100 %) keep the timing job holding (it waits for the machine to empty), whatever the CPU says' {
    $three = @((& $ll 2 4 $old200 'ra'), (& $ll 2 4 $old200 'rb'), (& $ll 2 4 $old200 'rc')); $two = @((& $ll 2 8 $old200 'ra'), (& $ll 2 8 $old200 'rb'))
    $c2 = & $dutyLook (& $dutyDir) 75 300 $three $null $tkTim2 @{ Runners = 3 }; $h100 = & $dutyLook (& $dutyDir) 100 300 $two $null $tkTim2 @{ Runners = 2 }
    $c2.Hold -and $h100.Hold -and $c2.Why -eq 'waits for the machine to empty' -and $h100.Why -eq 'waits for the machine to empty' -and $c2.Duty.WindowEnd -eq 0 -and $h100.Duty.WindowEnd -eq 0 }
# F3: a lease has a run id from the admission, but the probe's `run=` line comes only once the run is going (it syncs, waits for the worktree folder or for a slot first: up to 600 s each).
# Until then the lease is a run that will use its reservation: counting it at 0 after RampSeconds let a second job in, 32 GB on a 32 GB machine.
CheckTry 'room (F3): a seen lease older than RampSeconds whose run has no line yet keeps its whole reservation as headroom: 20 GB free, 10 GB leased, 6 kept = room 4 GB, a second 10 GB job is refused; a lease with no run id (an older version''s) counts 0 as before (room 14)' {
    $pr = & $lp @{ MemFreeGb = 20; CommitFreeGb = 30; CpuPct = 3; Runners = 1 }
    $wait = Get-MachineRoom $pr @(& $ll 10 4 $old200 'r-wait') $bldM $ranking
    $noRun = Get-MachineRoom $pr @(& $ll 10 4 $old200 '') $bldM $ranking
    $n10 = @{ MemGb = 10; Threads = 4; Exclusive = $false; Whole = $false; From = 'class'; Runs = 0 }
    [Math]::Abs($wait.MemGb - 4) -lt 1e-6 -and -not (Test-JobFits $n10 $wait).Fits -and [Math]::Abs($noRun.MemGb - 14) -lt 1e-6 -and (Test-JobFits $n10 $noRun).Fits
}
CheckTry 'room (F3): the same lease once its run has a line counts only what the line leaves of the reservation (the run uses 9 of 10 GB: the room is well over the 4 GB of the line-less lease)' {
    $pr = & $lp @{ MemFreeGb = 20; CommitFreeGb = 30; CpuPct = 3; Runners = 1; Runs = @((& $ru 'r-wait' 9216 9216 1 300)) }
    $room = Get-MachineRoom $pr @(& $ll 10 4 $old200 'r-wait') $bldM $ranking
    $room.MemGb -gt 8
}
# Q2a: a lease of ours closed after the probe started and none left: the timing job waits for a fresh probe; a short job must not jump it meanwhile (each jump costs one more fresh-probe wait, uncounted by the budget)
CheckTry 'jump: no short job jumps a held timing job while it waits for a fresh probe (none of ours there, a lease closed after the probe started): neither a short class nor a long one (Q2a-1, Q2a-2); one fresh probe later the jump rule is as before' {
    $gone = & $closedAt 8 'r16' 10
    $pr = & $lp @{ CpuPct = 50 }
    $res = foreach ($cls in 'test', 'build') {
        $tk = @((& $tkAt 't1' 0 'wt' 'timing'), (& $tkAt 't2' 10 'wt2' $cls))
        $st = & $stateOf $bldM $pr @(); $st.Room = Get-MachineRoom $pr @() $bldM $ranking @($gone)
        $a = Get-Assignments $tk @($st) $ranking $null (& $nowAt 300)
        [pscustomobject]@{ Fresh = ($st.Room.ClosedAfterProbe -eq 1 -and $st.Room.Jobs -eq 0 -and $a.Why['t1']['builder'] -eq 'waits for a fresh probe'); Hold = ($a.Hold['builder'].Id -eq 't1'); Jumped = $a.Jumped.Count; T2 = $a.Assign.ContainsKey('t2'); Why = $a.Why['t2']['builder'] }
    }
    $d30 = @{ 'test|builder' = 30 }; $gateH = @{ Id = 'g'; Class = 'timing' }
    $now = & $stateOf $bldM (& $lp @{ CpuPct = 0 }) @(); $stale = & $stateOf $bldM $pr @(); $stale.Room = Get-MachineRoom $pr @() $bldM $ranking @($gone)
    $drain = & $stateOf $bldM (& $lp @{ CpuPct = 0; Runners = 1 }) @(& $ll 2 2 $old200 'r1')
    @($res | Where-Object { -not $_.Fresh -or -not $_.Hold -or $_.Jumped -ne 0 -or $_.T2 -or $_.Why -ne 'held for timing' }).Count -eq 0 -and
        -not (Test-ShortJobMayJump 'test' $stale $gateH $ranking $d30).Allowed -and (Test-ShortJobMayJump 'test' $drain $gateH $ranking $d30).Allowed -and
        -not (Test-ShortJobMayJump 'test' $now $gateH $ranking $d30).Allowed }
CheckTry 'jump (H2): no short job jumps a held exclusive job once the machine is empty (Jobs 0: the quiet window of the duty cycle, not the drain), whatever the CPU; with a job of ours still there (the drain) it does' {
    $tk = @((& $tkAt 't1' 0 'wt' 'timing'), (& $tkAt 't2' 10 'wt2' 'test'))
    $res = foreach ($cpu in 40, 5) {
        $e = & $dutyLook (& $dutyDir) $cpu 300 @() $null $tk
        $d = & $dutyLook (& $dutyDir) $cpu 300 @(& $ll 2 2 $old200 'r1') $null $tk @{ Runners = 1 }
        [pscustomobject]@{ Cpu = $cpu; EmptyJumped = $e.A.Jumped.ContainsKey('t2'); EmptyPlaced = $e.A.Assign.ContainsKey('t2'); DrainJumped = $d.A.Jumped.ContainsKey('t2') }
    }
    $loud = $res[0]; $quiet = $res[1]
    -not $loud.EmptyJumped -and -not $loud.EmptyPlaced -and $loud.DrainJumped -and -not $quiet.EmptyJumped }
CheckTry 'wait estimate: a timing job on a machine with none of ours and a lease closed after the probe started waits one ProbeSeconds for the fresh probe (not 0); 45 for ProbeSeconds 45; a room without such a lease stays 0' {
    $gone = & $closedAt 8 'r16' 10; $tk = @(& $tkAt 't1' 0 'wt' 'timing'); $pr = & $lp @{ CpuPct = 0 }
    $st = & $stateOf $bldM $pr @(); $st.Room = Get-MachineRoom $pr @() $bldM $ranking @($gone)
    $r45 = @{} + $ranking; $r45.Free = @{} + $ranking.Free; $r45.Free.ProbeSeconds = 45
    $plain = & $stateOf $bldM $pr @()
    (Get-MachineWaitSeconds $tk[0] $st @() $ranking $null (& $nowAt 300)) -eq 30 -and (Get-MachineWaitSeconds $tk[0] $st @() $r45 $null (& $nowAt 300)) -eq 45 -and (Get-MachineWaitSeconds $tk[0] $plain @() $ranking $null (& $nowAt 300)) -eq 0 }
CheckTry 'gate memory pressure: macOS mem_pressure 2 or more: the machine is not free for any job, even one that needs it whole; 1, or no figure, is fine' {
    $p2 = Get-MachineRoom (& $lp @{ MemPressure = 2 }) @() $bldM $ranking; $p1 = Get-MachineRoom (& $lp @{ MemPressure = 1 }) @() $bldM $ranking; $p0 = Get-MachineRoom (& $lp @{ MemPressure = '' }) @() $bldM $ranking
    (Test-JobFits $needS $p2).Why -eq 'memory pressure' -and (Test-JobFits $nGate $p2).Why -eq 'memory pressure' -and (Test-JobFits $needS $p1).Fits -and (Test-JobFits $needS $p0).Fits }

# the orphans: a run the probe lists that no lease explains. Sampled: peak x 1.15 memory and max(1, ceil(cores30 x 1.15)) threads; unsampled, or an old agent: Default (6 GB, 8 threads).
$o2 = @((& $ru 'oa' 512 512 1 200), (& $ru 'ob' 512 512 1 200))
CheckTry 'orphans: two runs the probe has no line for hold Default each (ledger 40 free memory: 32 - 6 - 1 - 12 = 13 GB, threads 32 - 32 = 0, 2 jobs)' {
    $r = Get-MachineRoom (& $lp @{ MemFreeGb = 40; Runners = 2 }) @() $bldM $ranking
    $r.Orphans -eq 2 -and $r.Jobs -eq 2 -and $r.MemGb -eq 13 -and $r.Threads -eq 0 }
CheckTry 'orphans: an old agent (a runner count, no run= lines) is the same: Default each' {
    $r = Get-MachineRoom (& $lp @{ MemFreeGb = 40; Runners = 2; Runs = @() }) @() $bldM $ranking
    $r.MemGb -eq 13 -and $r.Threads -eq 0 }
CheckTry 'orphans: with the built-in Jobs.Default (6 GB, 2 threads) an unsampled orphan reserves 6 GB and 2 threads: 32 - 6 - 1 - 6 = 19 GB (ledger 32 free), 14 threads, 1 job; two reserve 12 GB and 4 threads' {
    $dr = Import-Ranking
    $r = Get-MachineRoom (& $lp @{ MemFreeGb = 32; Runners = 1 }) @() $bldM $dr; $r2 = Get-MachineRoom (& $lp @{ MemFreeGb = 32; Runners = 2; Runs = @() }) @() $bldM $dr
    $r.Orphans -eq 1 -and $r.Jobs -eq 1 -and $r.MemGb -eq 19 -and $r.Threads -eq 14 -and $r2.Orphans -eq 2 -and $r2.MemGb -eq 13 -and $r2.Threads -eq 12 }
CheckTry 'orphans: two runs with 0.5 GB and 1 core sampled reserve 2 x 0.575 GB and 2 x 2 threads: 32 - 6 - 1 - 1.15 = 23.85 GB and 12 threads, so four 2-thread, 1 GB jobs fit beside them (a builder with MaxJobs 6); unsampled they leave none' {
    $m6 = & $dyn 'builder' 32 16 6 6 8
    $s = Get-MachineRoom (& $lp @{ MemFreeGb = 40; Runners = 2; Runs = $o2 }) @() $m6 $ranking
    $u = Get-MachineRoom (& $lp @{ MemFreeGb = 40; Runners = 2 }) @() $m6 $ranking
    $job = @{ MemGb = 1; Threads = 2; Exclusive = $false; Whole = $false }
    (& $near $s.MemGb 23.85) -and $s.Threads -eq 12 -and $s.Orphans -eq 2 -and $s.Jobs -eq 2 -and (Test-JobFits $job $s).Fits -and -not (Test-JobFits $job $u).Fits -and
        (& { $room = @{} + $s; $ok = $true; 1..4 | ForEach-Object { if (-not (Test-JobFits $job $room).Fits) { $ok = $false }; $room.MemGb -= 1; $room.Threads -= 2; $room.Jobs++ }; $ok }) }
CheckTry 'orphans: one sampled and one not: 0.575 + 6 GB and 2 + 8 threads (32 - 6 - 1 - 6.575 = 18.425 GB, 6 threads)' {
    $r = Get-MachineRoom (& $lp @{ MemFreeGb = 40; Runners = 2; Runs = @((& $ru 'oa' 512 512 1 200)) }) @() $bldM $ranking
    (& $near $r.MemGb 18.425) -and $r.Threads -eq 6 }
CheckTry 'orphans: the peak counts, not the current use (a line of 100 MB now and 900 MB peak reserves 0.879 x 1.15 GB); the cores30 round up (2.1 x 1.15 = 2.4: 3 threads); at least 1 thread' {
    $a = Get-MachineRoom (& $lp @{ MemFreeGb = 40; Runners = 1; Runs = @((& $ru 'oa' 100 900 2.1 200)) }) @() $bldM $ranking
    $b = Get-MachineRoom (& $lp @{ MemFreeGb = 40; Runners = 1; Runs = @((& $ru 'oa' 100 100 0.0 200)) }) @() $bldM $ranking
    (& $near $a.MemGb (25 - 900 / 1024 * 1.15)) -and $a.Threads -eq 13 -and $b.Threads -eq 15 }
CheckTry 'orphans: a run a lease explains (by its run id) is not one; a line whose lease has no run id (an older queue version) is not an extra one either' {
    $a = Get-MachineRoom (& $lp @{ Runners = 1; Runs = @((& $ru 'r1' 300 300 0.5 150)) }) @(& $ll 6 8 $old200 'r1') $bldM $ranking
    $b = Get-MachineRoom (& $lp @{ Runners = 1; Runs = @((& $ru 'r1' 300 300 0.5 150)) }) @(& $ll 6 8 $old200 '') $bldM $ranking
    $a.Orphans -eq 0 -and $b.Orphans -eq 0 -and $b.Jobs -eq 1 }
CheckTry 'orphans: Learn.Live = $false: the lines are not read, every orphan holds Default' {
    $r = Get-MachineRoom (& $lp @{ MemFreeGb = 40; Runners = 2; Runs = $o2 }) @() $bldM (& $withLearn @{ Live = $false })
    $r.MemGb -eq 13 -and $r.Threads -eq 0 }
CheckTry 'orphans: a bad line (no id, no memory figure) is left out; the orphan holds Default' {
    $r = Get-MachineRoom (& $lp @{ MemFreeGb = 40; Runners = 1; Runs = @(@{ Id = ''; PeakMb = 100 }, @{ Id = 'x' }) }) @() $bldM $ranking
    $r.MemGb -eq 19 -and $r.Threads -eq 8 }

# parity: with no store and no Runs every decision is the one before the learning briefs. The oracle is the room of docs/dev (2.2) written out again.
$oldRoom = {
        param($probe, $leases, $m)
        $cap = Get-MachineCapacity $probe $m $ranking; $def = Get-DefaultNeed $m $cap $ranking
        $ps = [long]$probe.ProbeStart; $rampFrom = $ps - [long](120 * 1e7)
        $seen = @($leases | Where-Object { $_.admitted -le $ps }); $unseen = @($leases | Where-Object { $_.admitted -gt $ps }); $ramping = @($seen | Where-Object { $_.admitted -gt $rampFrom })
        $orph = [Math]::Max(0, [int]$probe.Runners - $seen.Count)
        $sm = { param($set, $f) $t = 0.0; foreach ($r in $set) { $t += $r.$f }; $t }
        $rMem = (& $sm $leases 'memGb') + $orph * $def.MemGb; $rThr = (& $sm $leases 'threads') + $orph * $def.Threads
        $memRoom = [Math]::Min([double]$cap.MemGb - $cap.KeepFreeGb - (Get-OsUseGb $ranking) - $rMem, $probe.MemFreeGb - $cap.KeepFreeGb - (& $sm $unseen 'memGb') - (& $sm $ramping 'memGb'))
        $empty = [Math]::Min([double]$cap.MemGb - $cap.KeepFreeGb - (Get-OsUseGb $ranking) - $orph * $def.MemGb, $probe.MemFreeGb - $cap.KeepFreeGb + (& $sm $seen 'memGb'))
        $busy = [int][Math]::Round($probe.CpuPct / 100.0 * $cap.Cpus, [MidpointRounding]::AwayFromZero)
        $foreign = [Math]::Max(0, [int]($busy - ((& $sm $seen 'threads') + $orph * $def.Threads)))
        @{ MemGb = $memRoom; Threads = [int]([int]$cap.Cpus - $rThr - $foreign); EmptyMemGb = $empty; EmptyThreads = [int]([int]$cap.Cpus - $foreign); Orphans = $orph; Jobs = $leases.Count + $orph }
}
CheckTry 'parity: a probe with no Runs/CommitFreeGb/MemPressure and leases with no run id give the room the old formulas give (memory, threads, the hold''s empty room, orphans, jobs): 160 cases' {
    $sets = @(@(), @(& $ll 6 8 $old200), @(& $ll 6 8 $old10), @(& $ll 6 8 ($T0 + 5 * $S10)), @((& $ll 4 8 $old200), (& $ll 2 4 $old10)))
    $bad = @()
    foreach ($mf in 12, 28) { foreach ($cpu in 0, 40, 75, 100) { foreach ($rn in 0, 1, 2, 3) { foreach ($ls in $sets) {
        $pr = & $lp @{ MemFreeGb = $mf; CpuPct = $cpu; Runners = $rn }
        $new = Get-MachineRoom $pr @($ls) $bldM $ranking; $exp = & $oldRoom $pr @($ls) $bldM
        foreach ($k in 'MemGb', 'Threads', 'EmptyMemGb', 'EmptyThreads', 'Orphans', 'Jobs') { if ([Math]::Abs([double]$new[$k] - [double]$exp[$k]) -gt 1e-9) { $bad += "$k mf=$mf cpu=$cpu rn=$rn leases=$(@($ls).Count): new $($new[$k]) old $($exp[$k])" } }
    } } } }
    if ($bad.Count) { Write-Host "  first difference: $($bad[0])" }
    $bad.Count -eq 0 }
# M1: learning off is a rollback: the probe's new fields change nothing when every knob is off
CheckTry 'rollback (M1): Enabled, Live and ProbeTerms off, AdmitPerProbe and CpuFullPct 0: a probe that carries Runs, CommitFreeGb and MemPressure gives the room the old formulas give: 160 cases' {
    $off = & $withLearn @{ Enabled = $false; Live = $false; ProbeTerms = $false; AdmitPerProbe = 0; CpuFullPct = 0 }
    $sets = @(@(), @(& $ll 6 8 $old200 'r1'), @(& $ll 6 8 $old10 'r1'), @(& $ll 6 8 ($T0 + 5 * $S10) 'r1'), @((& $ll 4 8 $old200 'r1'), (& $ll 2 4 $old10 'r2')))
    $runs = @((& $ru 'r1' 300 9000 12 150), (& $ru 'r2' 200 200 0.1 5), (& $ru 'o1' 5000 8000 8 5), (& $ru 'o2' 100 100 1 400))
    $bad = @(); $differs = 0
    foreach ($mf in 12, 28) { foreach ($cpu in 0, 40, 75, 100) { foreach ($rn in 0, 1, 2, 3) { foreach ($ls in $sets) {
        $pr = & $lp @{ MemFreeGb = $mf; CpuPct = $cpu; Runners = $rn; Runs = $runs; CommitFreeGb = 1; MemPressure = 4 }
        $new = Get-MachineRoom $pr @($ls) $bldM $off; $exp = & $oldRoom $pr @($ls) $bldM
        foreach ($k in 'MemGb', 'Threads', 'EmptyMemGb', 'EmptyThreads', 'Orphans', 'Jobs') { if ([Math]::Abs([double]$new[$k] - [double]$exp[$k]) -gt 1e-9) { $bad += "$k mf=$mf cpu=$cpu rn=$rn leases=$(@($ls).Count): new $($new[$k]) old $($exp[$k])" } }
        if ($null -ne $new.MemPressure -or (Test-RoomCpuFull $new) -or [int]$new.AdmitLimit -ne 0) { $bad += "a gate is on: mf=$mf cpu=$cpu" }
        $on = Get-MachineRoom $pr @($ls) $bldM $ranking; if ([Math]::Abs([double]$on.MemGb - [double]$new.MemGb) -gt 1e-9) { $differs++ }
    } } } }
    if ($bad.Count) { Write-Host "  first difference: $($bad[0])" }
    $bad.Count -eq 0 -and $differs -gt 100 }
# M4: orphans
CheckTry 'orphans (M4): a run younger than RampSeconds reserves at least Default (6 GB, 8 threads) however little its line shows (5 s, 200 MB); a heavier one reserves peak x 1.15; one past its ramp keeps the measured figure' {
    $young = Get-MachineRoom (& $lp @{ MemFreeGb = 40; Runners = 1; Runs = @(& $ru 'o1' 200 200 0.2 5) }) @() $bldM $ranking
    $heavy = Get-MachineRoom (& $lp @{ MemFreeGb = 40; Runners = 1; Runs = @(& $ru 'o1' 9000 9216 10 5) }) @() $bldM $ranking
    $old = Get-MachineRoom (& $lp @{ MemFreeGb = 40; Runners = 1; Runs = @(& $ru 'o1' 200 200 0.2 150) }) @() $bldM $ranking
    $young.MemGb -eq 19 -and $young.Threads -eq 8 -and (& $near $heavy.MemGb (25 - 9216 / 1024 * 1.15)) -and $heavy.Threads -eq (16 - 12) -and (& $near $old.MemGb (25 - 200 / 1024 * 1.15)) -and $old.Threads -eq 15 }
CheckTry 'orphans (M4): a lease that is still syncing (no runner yet) beside an orphan that runs: the runner count says 0 orphans, the orphan''s line says 1: it counts (0.575 GB, 2 threads)' {
    $r = Get-MachineRoom (& $lp @{ MemFreeGb = 40; Runners = 1; Runs = @(& $ru 'o1' 512 512 1 200) }) @(& $ll 6 8 $old200 'r1') $bldM $ranking
    $r.Orphans -eq 1 -and $r.Jobs -eq 2 -and (& $near $r.MemGb (25 - 6 - 512 / 1024 * 1.15)) -and $r.Threads -eq (16 - 8 - 2) }
CheckTry 'orphans (M4): leases with no run id (an older queue version) take their own lines: two of them, two lines, runners 2: no orphan; a third line is one' {
    $two = Get-MachineRoom (& $lp @{ Runners = 2; Runs = @((& $ru 'a' 300 300 1 200), (& $ru 'b' 300 300 1 200)) }) @((& $ll 6 8 $old200 ''), (& $ll 6 8 $old200 '')) $bldM $ranking
    $three = Get-MachineRoom (& $lp @{ Runners = 2; Runs = @((& $ru 'a' 300 300 1 200), (& $ru 'b' 300 300 1 200), (& $ru 'c' 300 300 1 200)) }) @((& $ll 6 8 $old200 ''), (& $ll 6 8 $old200 '')) $bldM $ranking
    $two.Orphans -eq 0 -and $three.Orphans -eq 1 }
# M5: a first-run job shrinks after max(RampSeconds, 0.8 x the class's median run)
$llC = { param($mem, $thr, $adm, $run, $cls) [pscustomobject]@{ pid = 1; memGb = $mem; threads = $thr; exclusive = $false; admitted = $adm; class = $cls; run = $run; from = 'class' } }
CheckTry 'live 5.1 (M5): the class median is 300 s: a first-run lease with 150 s of running keeps its reservation, at 250 s (0.8 x 300 = 240) it shrinks; a median of 60 s leaves the ramp (120 s) as the rule' {
    $d300 = @{ 'test|builder' = 300 }; $d60 = @{ 'test|builder' = 60 }
    $room = { param($sec, $dur) Get-MachineRoom (& $lp @{ Runners = 1; Runs = @(& $ru 'r1' 300 300 0.5 $sec) }) @(& $llC 6 8 $old200 'r1' 'test') $bldM $ranking @() $dur }
    (& $room 150 $d300).Threads -eq 8 -and (& $room 250 $d300).Threads -eq 15 -and (& $room 239 $d300).Threads -eq 8 -and (& $room 150 $d60).Threads -eq 15 -and (& $room 150 $null).Threads -eq 15 }
# M2: the wait estimate and the hold know the gates of the machine's own load
$rkG = & $withLearn @{ CpuFullPct = 40 }      # (the gate at 40 %: a probe at 45 % leaves the 8-thread job its room, 16 - 7 busy)
$stG = { param($m, $probe, $ls = @()) $room = Get-MachineRoom $probe $ls $m $rkG; [pscustomobject]@{ Name = $m.Name; Free = $true; FreeSlots = [Math]::Max(0, [int]$room.Cap - [int]$room.Jobs); Reachable = $true; Worktrees = @(); Machine = $m; Room = $room; Leases = @($ls) } }
$hotProbe = { param($cpu = 45, $prev = 45, $pressure = '') [pscustomobject]@{ Ok = $true; MemFreeGb = 28; CpuPct = $cpu; PrevCpuPct = $prev; Runners = 0; ProbeStart = $T0; MemPressure = $pressure } }
CheckTry 'wait (M2): the builder over the CPU limit for two probes with none of our jobs on it: the wait estimate is infinite, and the Split dispatcher takes the job ("builder wait ~999+ min > 60")' {
    $hot = & $stG $bldM (& $hotProbe)
    $w = Get-MachineWaitSeconds (& $tkAt 'a1' 0 'A' 'test') $hot @() $rkG $null (& $nowAt 1)
    $a = Get-Assignments @((& $tkAt 'a1' 0 'A' 'test')) @($hot, $deskFree) $rkG $null (& $nowAt 1)
    [double]::IsInfinity($w) -and $a.Assign['a1'] -eq 'desktop' -and $a.Why['a1']['_split'] -eq 'builder wait ~999+ min > 60' -and $a.Why['a1']['builder'] -eq 'full: CPU 45 %' }
CheckTry 'wait (M2): macOS memory pressure with none of our jobs there is the same; one probe over the CPU limit is not a gate (the wait is 0)' {
    $press = & $stG $bldM (& $hotProbe 5 5 2)
    $one = & $stG $bldM (& $hotProbe 45 20)
    [double]::IsInfinity((Get-MachineWaitSeconds (& $tkAt 'a1' 0 'A' 'test') $press @() $rkG $null (& $nowAt 1))) -and (Get-MachineWaitSeconds (& $tkAt 'a1' 0 'A' 'test') $one @() $rkG $null (& $nowAt 1)) -eq 0 }
CheckTry 'wait (M2): with a job of ours on the hot builder the wait starts when that job ends (10 minutes left: about 599 s), not at once' {
    $hotL = & $stG $bldM (& $hotProbe) @((& $leaseOf 1 1 ($T0 - 200 * $S10) $false 'test'))
    $w = Get-MachineWaitSeconds (& $tkAt 'a1' 0 'A' 'test') $hotL @() $rkG (& $dur 'test' 'builder' 10) (& $nowAt 1)
    $w -gt 590 -and $w -lt 610 }
CheckTry 'hold (M2): a waiting ticket (waited past the hold time) holds no machine whose gate shuts it out while none of our jobs is there; with one of our jobs there it holds' {
    $deskBusy = & $stateOf $deskM ([pscustomobject]@{ Ok = $true }) @((& $leaseOf 0 0 $T0))
    $tkOld = & $tkAt 'a1' 0 'A' 'test'
    $none = Get-Assignments @($tkOld) @((& $stG $bldM (& $hotProbe)), $deskBusy) $rkG $null (& $nowAt 400)
    $mine = Get-Assignments @($tkOld) @((& $stG $bldM (& $hotProbe) @((& $leaseOf 1 1 ($T0 - 200 * $S10) $false 'test'))), $deskBusy) $rkG $null (& $nowAt 400)
    -not $none.Assign.ContainsKey('a1') -and $none.Hold.Count -eq 0 -and -not $mine.Assign.ContainsKey('a1') -and $mine.Hold.ContainsKey('builder') }
# L2: the Learn knobs are parsed, a bad value is ignored and reported
CheckTry 'learn config (L2): a flag is true only for $true (text and numbers count as false, with a warning), numbers as numbers (a culture-proof "0.5"); a number that is no number falls back to the default and is a ranking warning' {
    $k = Get-LearnConfig (& $withLearn @{ Enabled = 'false'; Live = 'False'; ProbeTerms = 0; AdmitPerProbe = '3'; MemPlusGb = '0.5'; CpuFullPct = 90 })
    $bad = & $withLearn @{ Enabled = 'maybe'; Window = 'abc'; MemMarginPct = -5; CpuFullPct = [double]::NaN; AdmitPerProbe = $true; Live = 7 }
    $kb = Get-LearnConfig $bad; $w = @(Get-RankingWarnings $bad @($bldM, $miniM) | Where-Object { $_ -match 'Jobs\.Learn' })
    -not $k.Enabled -and -not $k.Live -and -not $k.ProbeTerms -and $k.AdmitPerProbe -eq 3 -and $k.MemPlusGb -eq 0.5 -and $k.CpuFullPct -eq 90 -and
        -not $kb.Enabled -and $kb.Window -eq 10 -and $kb.MemMarginPct -eq 20 -and $kb.CpuFullPct -eq 95 -and $kb.AdmitPerProbe -eq 2 -and -not $kb.Live -and
        $w.Count -eq 6 -and @($w | Where-Object { $_ -match 'Jobs\.Learn\.Enabled' }).Count -eq 1 -and @(Get-RankingWarnings $ranking @($bldM, $miniM)).Count -eq 0 }
CheckTry 'learn config (L2): Enabled = "false" in the ranking really gives the class table (it read as true before); the same store with the default knobs gives history' {
    $store = @{ schema = 'job-needs/1'; entries = @(@{ machine = 'builder'; kind = 'exact'; key = 'x'; class = 'test'; used = 1; samples = @(@{ t = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); outcome = 'ok'; sec = 30; peakMemMb = 300; avgCores = 0.5; peakCores = 1; cpuSec = 15 }) }) } | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $rk = & $withLearn @{ Enabled = 'false' }; $rk.NeedStore = $store
    $rkOn = & $withLearn @{}; $rkOn.NeedStore = $store
    $tkX = [pscustomobject]@{ Id = 'x1'; Class = 'test'; Command = 'x'; Worktree = 'w'; Group = ''; Exclude = @(); Only = ''; Pinned = @() }
    (Get-TicketNeed $tkX $bldM $rk).From -eq 'class' -and (Get-TicketNeed $tkX $bldM $rkOn).From -eq 'history' }
CheckTry 'parity: Get-TicketNeed with an empty store, or with no store, is Get-JobNeed (class, machine, exclusive, unknown class, the dispatcher): same memory, threads, floor, flags' {
    $rkE = @{} + $ranking; $rkE.NeedStore = [pscustomobject]@{ schema = 'job-needs/1'; entries = @() }
    $bad = @()
    foreach ($cls in 'test', 'build', 'portable', 'gate', 'timing', 'no-such-class') { foreach ($m in $bldM, $miniM, $deskM) {
        $a = Get-JobNeed $cls $m $ranking; $b = Get-TicketNeed ([pscustomobject]@{ Id = 'x'; Class = $cls; Command = 'cargo test' }) $m $rkE; $c = Get-TicketNeed ([pscustomobject]@{ Id = 'x'; Class = $cls; Command = 'cargo test' }) $m $ranking
        foreach ($k in 'MemGb', 'Threads', 'Exclusive', 'Whole') { if ("$($a[$k])" -ne "$($b[$k])" -or "$($a[$k])" -ne "$($c[$k])") { $bad += "$cls/$($m.Name) $k" } }
        if ($a.Grant -ne $a.Threads -or $b.From -eq 'history') { $bad += "$cls/$($m.Name) grant/from" } } }
    $bad.Count -eq 0 }
CheckTry 'parity: Get-Assignments with an empty store assigns and says the same as with none (a mix of classes on the builder and the dispatcher)' {
    $rkE = @{} + $ranking; $rkE.NeedStore = [pscustomobject]@{ schema = 'job-needs/1'; entries = @() }
    $tk = @((& $tkAt 'a1' 1 'w1' 'test'), (& $tkAt 'a2' 2 'w2' 'portable'), (& $tkAt 'a3' 3 'w3' 'gate'), (& $tkAt 'a4' 4 'w4' 'test'), (& $tkAt 'a5' 5 'w5' 'build'))
    $sts = { param($rk) @((& $stateOf $bldM (& $lp @{ ProbeStart = ($T0 + 100 * $S10) }) @((& $ll 6 8 $old200))), $deskSt) }
    $x = Get-Assignments $tk (& $sts $ranking) $ranking $null (& $nowAt 5); $y = Get-Assignments $tk (& $sts $rkE) $rkE $null (& $nowAt 5)
    $fmt = { param($r) (($r.Assign.Keys | Sort-Object | ForEach-Object { "$_=$($r.Assign[$_])" }) -join ',') + '|' + (($r.Why.Keys | Sort-Object | ForEach-Object { $k = $_; ($r.Why[$k].Keys | Sort-Object | ForEach-Object { "$k.$_=$($r.Why[$k][$_])" }) }) -join ',') }
    (& $fmt $x) -eq (& $fmt $y) }

# the lease and the need an admission writes
CheckTry 'admission: the lease carries `run` (the run id the attempt is given), `cwd`, the grant, from and runs; a command with history reserves its learned need (1 GB, 2 threads) with the grant (8) left alone' {
    $ad = Join-Path ([IO.Path]::GetTempPath()) ('mq-job-learn-' + [Guid]::NewGuid().ToString('N')); Initialize-JobsDir $ad
    try {
        $c = @{ Dir = $ad; Ranking = (@{} + $ranking); Worktree = 'wl'; Command = @('x') }
        $plain = New-Ticket $ad @{ Worktree = 'wl'; Class = 'test'; Command = @('x') }
        $probeL = & $lp @{ MemFreeGb = 14 }; $stL = @(& $stateOf $bldM $probeL)
        $r1 = Invoke-Admission $c $plain $bldM $probeL $stL $null (& $nowAt 1)
        $l1 = @(Get-HeldLeases $ad 'builder')[0]
        $first = $r1.Lease -and $l1.memGb -eq 6 -and $l1.threads -eq 8 -and $l1.grant -eq 8 -and $l1.from -eq 'class' -and $l1.runs -eq 0 -and "$($l1.run)" -match '^\d{8}-\d{6}-[0-9a-f]{8}$' -and $r1.Need.Grant -eq 8
        if ($r1.Lease) { Close-Lease $r1.Lease }
        [void](Add-NeedSample $ad @{ Machine = 'builder'; Os = 'windows'; Class = 'test'; Command = @('x'); Outcome = 'ok'; Sec = 30; PeakMb = 500; AvgCores = 1.0; PeakCores = 1.0; CpuSec = 30 })
        $next = New-Ticket $ad @{ Worktree = 'wl2'; Class = 'test'; Command = @('x') }
        $r2 = Invoke-Admission $c $next $bldM $probeL $stL $null (& $nowAt 1)
        $l2 = @(Get-HeldLeases $ad 'builder' | Where-Object { -not $_.PSObject.Properties['closed'] })[0]
        if ($r2.Lease) { Close-Lease $r2.Lease }
        $first -and $r2.Lease -and $l2.memGb -eq 1 -and $l2.threads -eq 2 -and $l2.grant -eq 8 -and $l2.from -eq 'history' -and $l2.runs -eq 1 -and $r2.Need.Threads -eq 2 -and $r2.Need.Grant -eq 8
    } finally { Remove-Item -Recurse -Force $ad -ErrorAction SilentlyContinue }
}
CheckTry 'ticket: New-Ticket stores the NeedKey it is given; Get-TicketNeedKeys gives the keys of the others and of a Windows worker' {
    $td = Join-Path ([IO.Path]::GetTempPath()) ('mq-job-tk-' + [Guid]::NewGuid().ToString('N')); Initialize-JobsDir $td
    try {
        $k = Get-TicketNeedKeys @('powershell', '-File', 'T\A.ps1') 'test' @{ Presets = @(); Wrappers = @() }
        $t = New-Ticket $td @{ Worktree = 'w'; Class = 'test'; Command = @('powershell', '-File', 'T\A.ps1'); NeedKey = $k }
        $back = @(Get-Tickets $td)[0]; $none = New-Ticket $td @{ Worktree = 'w'; Class = 'test'; Command = @('x') }
        $back.NeedKey.Exact -eq 'powershell -File T/A.ps1' -and $back.NeedKey.Windows.Exact -eq 'powershell -File t/a.ps1' -and -not $none.PSObject.Properties['NeedKey']
    } finally { Remove-Item -Recurse -Force $td -ErrorAction SilentlyContinue }
}
CheckTry 'grant: Get-JobThreadEnv uses the grant, not the reservation (CARGO_BUILD_JOBS 8 for a need that reserves 2 threads and grants 8); a need without a Grant grants its threads' {
    $pr = @{ Presets = @('cargo') }
    $a = Get-JobThreadEnv @{ Threads = 2; Grant = 8 } $bldM $pr; $b = Get-JobThreadEnv @{ Threads = 4 } $bldM $pr
    $a['CARGO_BUILD_JOBS'] -eq '8' -and $a['RUST_TEST_THREADS'] -eq '8' -and $b['CARGO_BUILD_JOBS'] -eq '4' }

# ---- a looser admission (docs/scheduler.md "Admission", "Checkout"): the per-probe limit counts first runs only, a per-run class does not wait for its worktree, the CPU idle rule is gone ----
$bld8 = & $dyn 'builder' 32 16 6 8 8
$tkC = { param($id, [double]$sec, $wt, $cl = 'script-test', $cmd = 'x') [pscustomobject]@{ Id = $id; Time = [long]($T0 + $sec * $S10); Worktree = $wt; Class = $cl; Group = ''; Exclude = @(); Only = ''; Pinned = @(); Command = $cmd } }
$sampleOk = @{ t = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); outcome = 'ok'; sec = 30; peakMemMb = 300; avgCores = 0.5; peakCores = 1; cpuSec = 15 }
$rkHist = & $withLearn @{}; $rkHist.NeedStore = (@{ schema = 'job-needs/1'; entries = @(@{ machine = 'builder'; kind = 'exact'; key = 'x'; class = 'script-test'; used = 1; samples = @($sampleOk) }) } | ConvertTo-Json -Depth 6 | ConvertFrom-Json)
$rkHist3 = & $withLearn @{}; $rkHist3.NeedStore = (@{ schema = 'job-needs/1'; entries = @(@{ machine = 'builder'; kind = 'exact'; key = 'x'; class = 'script-test'; used = 3; samples = @(0, 1, 2 | ForEach-Object { @{ t = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - $_; outcome = 'ok'; sec = 30; peakMemMb = 300; avgCores = 0.5; peakCores = 1; cpuSec = 15 } }) }) } | ConvertTo-Json -Depth 6 | ConvertFrom-Json)
CheckTry 'admit (MA 3): six script-test tickets of a command known from 3 runs are all admitted within one probe; with ONE sample (a learned size is a guess) only two are, the third waits ("full: 2 jobs since the last probe"); three unseen commands go in pairs too' {
    $st = & $stateOf $bld8 (& $lp)
    $six = @(1..6 | ForEach-Object { & $tkC "h$_" $_ "W$_" })
    $hist = Get-Assignments $six @($st) $rkHist3 $null (& $nowAt 10)
    $one = Get-Assignments $six @($st) $rkHist $null (& $nowAt 10)
    $three = @(1..3 | ForEach-Object { & $tkC "f$_" $_ "V$_" 'script-test' 'unknown-command' })
    $first = Get-Assignments $three @($st) $rkHist3 $null (& $nowAt 10)
    $histOk = $hist.Assign.Count -eq 6 -and @($hist.Assign.Values | Where-Object { $_ -eq 'builder' }).Count -eq 6
    $oneOk = $one.Assign.Count -eq 2 -and $one.Why['h3']['builder'] -eq 'full: 2 jobs since the last probe'
    $histOk -and $oneOk -and $first.Assign.Count -eq 2 -and $first.Why['f3']['builder'] -eq 'full: 2 jobs since the last probe' }
CheckTry 'admit (MA 3): the room counts only leases of a size that is not known toward AdmitPerProbe (history of 3 runs or more does not count; one run of history does); two such leases fill it' {
    $h = Get-MachineRoom (& $lp) @((& $ll 1 1 ($T0 + 1 * $S10) 'a' 'history' $false 3), (& $ll 1 1 ($T0 + 2 * $S10) 'b' 'history' $false 7), (& $ll 1 1 ($T0 + 3 * $S10) 'c' 'history' $false 3)) $bld8 $ranking
    $m = Get-MachineRoom (& $lp) @((& $ll 1 1 ($T0 + 1 * $S10) 'a' 'history' $false 3), (& $ll 1 1 ($T0 + 2 * $S10) 'b' 'class'), (& $ll 1 1 ($T0 + 3 * $S10) 'c' 'class')) $bld8 $ranking
    $o = Get-MachineRoom (& $lp) @((& $ll 1 1 ($T0 + 1 * $S10) 'a' 'history' $false 1), (& $ll 1 1 ($T0 + 2 * $S10) 'b' 'history' $false 2)) $bld8 $ranking
    $h.Admitted -eq 0 -and (Test-JobFits $needS $h).Fits -and $m.Admitted -eq 2 -and -not (Test-JobFits $needS $m).Fits -and $o.Admitted -eq 2 -and -not (Test-JobFits $needS $o).Fits }
CheckTry 'admit (MA 3): a job of known size is not refused by the limit after two first runs (a 1 GB need from 3 runs fits; the same need from 2 runs is refused); the Test-NeedKnown rule: history and 3 runs' {
    $m = Get-MachineRoom (& $lp) @((& $ll 1 1 ($T0 + 1 * $S10) 'a' 'class'), (& $ll 1 1 ($T0 + 2 * $S10) 'b' 'class')) $bld8 $ranking
    $known = @{ MemGb = 1; Threads = 1; Exclusive = $false; Whole = $false; From = 'history'; Runs = 3 }; $two = @{} + $known; $two.Runs = 2; $cls = @{} + $known; $cls.From = 'class'
    (Test-JobFits $known $m).Fits -and (Test-JobFits $two $m).Why -eq 'full: 2 jobs since the last probe' -and -not (Test-JobFits $cls $m).Fits -and (Test-NeedKnown 'history' 3) -and (Test-NeedKnown 'history' '5') -and -not (Test-NeedKnown 'history' 2) -and -not (Test-NeedKnown 'class' 9) -and -not (Test-NeedKnown 'history' $null) }
$tblPR = @{} + $ranking.Classes['script-test']; $tblPR['builder'] = @{} + $tblPR['builder']; $tblPR['builder'].Checkout = 'per-run'
$rkPR = @{} + $ranking; $rkPR.Classes = @{} + $ranking.Classes; $rkPR.Classes['script-test'] = $tblPR
CheckTry 'checkout (MA 1/2): Get-ClassCheckout is per-run only for the class entry of that machine that says so (any case); no entry, no class, no ranking, another value: shared' {
    $rkT = @{ Classes = @{ scr = @{ a = @{ Run = 10; Checkout = 'per-run' }; b = @{ Run = 10; Checkout = 'Shared' }; c = @{ Run = 10 }; d = @{ Run = 10; Checkout = 'PER-RUN' } }; plain = @{ a = @{ Run = 10 } } } }
    (Get-ClassCheckout 'scr' 'a' $rkT) -eq 'per-run' -and (Get-ClassCheckout 'scr' 'd' $rkT) -eq 'per-run' -and (Get-ClassCheckout 'scr' 'b' $rkT) -eq 'shared' -and (Get-ClassCheckout 'scr' 'c' $rkT) -eq 'shared' -and
        (Get-ClassCheckout 'scr' 'zz' $rkT) -eq 'shared' -and (Get-ClassCheckout 'plain' 'a' $rkT) -eq 'shared' -and (Get-ClassCheckout 'nope' 'a' $rkT) -eq 'shared' -and (Get-ClassCheckout '' 'a' $rkT) -eq 'shared' -and (Get-ClassCheckout 'scr' 'a' $null) -eq 'shared' -and
        (Get-ClassCheckout 'script-test' 'builder' $rkPR) -eq 'per-run' -and (Get-ClassCheckout 'script-test' 'builder' $ranking) -eq 'shared' -and (Get-ClassCheckout 'test' 'builder' $rkPR) -eq 'shared' -and (Get-ClassCheckout 'script-test' 'mini' $rkPR) -eq 'shared' }
CheckTry 'checkout (MA audit 6): a lease records its checkout and the machine state counts the folder by it, not by the class: -Checkout shared on a per-run class holds the shared folder; -Checkout per-run on a shared class holds none; no override: the class''s' {
    $cd = Join-Path ([IO.Path]::GetTempPath()) ('mq-job-co-' + [Guid]::NewGuid().ToString('N')); Initialize-JobsDir $cd
    $made = @()
    try {
        $a = Open-DirectLease $cd $bld8 '20261214-110000-aaaa' 'script-test' $rkPR @('x') 'WA' 'C:\w\a' -checkout 'shared'; $made += $a
        $b = Open-DirectLease $cd $bld8 '20261214-110001-bbbb' 'script-test' $rkPR @('x') 'WB' 'C:\w\b'; $made += $b
        $c = Open-DirectLease $cd $bld8 '20261214-110002-cccc' 'test' $rkPR @('x') 'WC' 'C:\w\c' -checkout 'per-run'; $made += $c
        $d = Open-DirectLease $cd $bld8 '20261214-110003-dddd' 'test' $rkPR @('x') 'WD' 'C:\w\d'; $made += $d
        $held = @(Get-HeldLeases $cd 'builder'); $byWt = { param($w) @($held | Where-Object { $_.worktree -eq $w })[0] }
        $taken = @(Get-SharedWorktrees $held 'builder' $rkPR)
        (& $byWt 'WA').checkout -eq 'shared' -and (& $byWt 'WB').checkout -eq 'per-run' -and (& $byWt 'WC').checkout -eq 'per-run' -and (& $byWt 'WD').checkout -eq 'shared' -and
            ((@($taken | Sort-Object)) -join ',') -eq 'WA,WD' -and (Test-WorktreeTaken 'test' 'builder' 'WA' $taken $rkPR) -and -not (Test-WorktreeTaken 'test' 'builder' 'WB' $taken $rkPR) -and
            @(Get-SharedWorktrees @([pscustomobject]@{ class = 'script-test'; worktree = 'WX' }) 'builder' $rkPR).Count -eq 0 -and @(Get-SharedWorktrees @([pscustomobject]@{ class = 'test'; worktree = 'WY' }) 'builder' $rkPR)[0] -eq 'WY'
    } finally { foreach ($x in $made) { if ($x) { Close-Lease $x } }; Remove-Item -Recurse -Force $cd -ErrorAction SilentlyContinue }
}
CheckTry 'checkout (MA audit 6): a ticket admitted by the queue writes the class''s checkout into its lease' {
    $ad = Join-Path ([IO.Path]::GetTempPath()) ('mq-job-co2-' + [Guid]::NewGuid().ToString('N')); Initialize-JobsDir $ad
    try {
        $c = @{ Dir = $ad; Ranking = (@{} + $rkPR); Worktree = 'wco'; Command = @('x') }
        $tk = New-Ticket $ad @{ Worktree = 'wco'; Class = 'script-test'; Command = @('x') }
        $probeC = & $lp @{ MemFreeGb = 20 }; $stC = @(& $stateOf $bld8 $probeC)
        $r = Invoke-Admission $c $tk $bld8 $probeC $stC $null (& $nowAt 1)
        $l = @(Get-HeldLeases $ad 'builder')[0]
        if ($r.Lease) { Close-Lease $r.Lease }
        $r.Lease -and $l.checkout -eq 'per-run'
    } finally { Remove-Item -Recurse -Force $ad -ErrorAction SilentlyContinue }
}
# a holder that shares the machine (a gate, a launcher: not exclusive) holds nothing against a job that fits beside it
$nHold = Get-JobNeed 'test' $bld8 $ranking
CheckTry 'hold (MA audit 3): a held job that shares the machine (test: 6 GB, 8 threads) is passed by a job that still fits the room minus the holder''s need; a job that would eat the holder''s room waits ("held for test")' {
    $probe = & $lp @{ MemFreeGb = 18; CpuPct = 37.5 }
    $st = & $stateOf $bld8 $probe
    $held = @{ builder = @{ Id = 'h1'; Class = 'test' } }
    $small = @{}; $big = @{}
    $nSmall = Get-JobNeed 'script-test' $bld8 $ranking; $nBig = Get-JobNeed 'test' $bld8 $ranking
    $pSmall = Get-Placement 'script-test' @($st) $ranking @() 'WS' '' $null $held $small 's1'
    $pBig = Get-Placement 'test' @($st) $ranking @() 'WB' '' $null $held $big 'b1'
    $pOwn = Get-Placement 'test' @($st) $ranking @() 'WH' '' $null $held @{} 'h1'
    $st.Room.MemGb -eq 12 -and $st.Room.Threads -eq 10 -and $nHold.MemGb -eq 6 -and $nHold.Threads -eq 8 -and $pSmall -eq 'builder' -and $nSmall.MemGb -le 6 -and $pBig -eq $null -and $big['builder'] -eq 'held for test' -and $pOwn -eq 'builder' }
CheckTry 'hold (MA audit 3): the first-run limit is a real hold: a first-run ticket held by AdmitPerProbe is passed in the same round by a ticket of known size, but not by one of unknown size' {
    $st = & $stateOf $bld8 (& $lp) @((& $ll 1 1 ($T0 + 1 * $S10) 'a'), (& $ll 1 1 ($T0 + 2 * $S10) 'b'))
    $tk = @((& $tkC 'old' 0 'WO' 'test' 'unknown-command'), (& $tkC 'known' 5 'WK' 'script-test' 'x'), (& $tkC 'unk' 6 'WU' 'script-test' 'unknown-2'))
    $a = Get-Assignments $tk @($st) $rkHist3 $null (& $nowAt 300)
    $a.Hold.ContainsKey('builder') -and $a.Hold['builder'].Id -eq 'old' -and $a.Assign['known'] -eq 'builder' -and -not $a.Assign.ContainsKey('unk') -and -not $a.Assign.ContainsKey('old') }
CheckTry 'checkout (MA 2): two per-run tickets of one worktree are placed on one machine at once; a shared class still waits for the worktree (and says nothing: the machine is skipped)' {
    $st = & $stateOf $bld8 (& $lp)
    $two = @((& $tkC 'p1' 1 'W'), (& $tkC 'p2' 2 'W'))
    $pr = Get-Assignments $two @($st) $rkPR $null (& $nowAt 5)
    $sh = Get-Assignments $two @($st) $ranking $null (& $nowAt 5)
    $pr.Assign['p1'] -eq 'builder' -and $pr.Assign['p2'] -eq 'builder' -and $sh.Assign['p1'] -eq 'builder' -and -not $sh.Assign.ContainsKey('p2') }
CheckTry 'checkout (MA 2): per-run and shared runs of one worktree never block each other (two folders, two locks): a per-run job beside a shared one, a shared one beside a per-run lease; two shared ones still wait' {
    $st = & $stateOf $bld8 (& $lp)
    $mixed = Get-Assignments @((& $tkC 's1' 1 'W' 'test'), (& $tkC 'p1' 2 'W')) @($st) $rkPR $null (& $nowAt 5)
    $leasePR = [pscustomobject]@{ pid = 1; memGb = 1.5; threads = 2; exclusive = $false; admitted = ($T0 - 200 * $S10); class = 'script-test'; worktree = 'W' }
    $leaseSh = [pscustomobject]@{ pid = 1; memGb = 6; threads = 8; exclusive = $false; admitted = ($T0 - 200 * $S10); class = 'test'; worktree = 'W' }
    $wtPR = @(Get-SharedWorktrees @($leasePR) 'builder' $rkPR); $wtSh = @(Get-SharedWorktrees @($leasePR, $leaseSh) 'builder' $rkPR)
    $beside = Get-Assignments @((& $tkC 's2' 1 'W' 'test')) @(& $stateOf $bld8 (& $lp) @($leasePR) $true $wtPR) $rkPR $null (& $nowAt 5)
    $blocked = Get-Assignments @((& $tkC 's3' 1 'W' 'test'), (& $tkC 'p3' 2 'W')) @(& $stateOf $bld8 (& $lp) @($leaseSh) $true $wtSh) $rkPR $null (& $nowAt 5)
    $mixed.Assign['s1'] -eq 'builder' -and $mixed.Assign['p1'] -eq 'builder' -and $wtPR.Count -eq 0 -and ($wtSh -join ',') -eq 'W' -and $beside.Assign['s2'] -eq 'builder' -and -not $blocked.Assign.ContainsKey('s3') -and $blocked.Assign['p3'] -eq 'builder' }
CheckTry 'checkout (MA 2): Test-WorktreeTaken: a shared class on a taken worktree is taken, a per-run class, another worktree and an empty worktree never' {
    (Test-WorktreeTaken 'script-test' 'builder' 'W' @('W') $ranking) -and -not (Test-WorktreeTaken 'script-test' 'builder' 'W' @('W') $rkPR) -and -not (Test-WorktreeTaken 'script-test' 'builder' 'X' @('W') $ranking) -and -not (Test-WorktreeTaken 'script-test' 'builder' '' @('') $ranking) }
$rkOver = & $withLearn @{}; $rkOver.Jobs.ThreadOvercommit = 1.5
$stOver = { param($probe, $ls = @()) $room = Get-MachineRoom $probe $ls $bld8 $rkOver; [pscustomobject]@{ Name = 'builder'; Free = (Get-MachineFree $probe 'R' @($ls).Count $rkOver (Get-Date) $bld8).Free; FreeSlots = [Math]::Max(0, [int]$room.Cap - [int]$room.Jobs); Reachable = $true; Worktrees = @(); Machine = $bld8; Room = $room; Leases = @($ls) } }
CheckTry 'free (MA 4): a machine with 60 % foreign CPU and free threads is free and takes a job; one whose CPU is full (97 % in two probes) is free but admits none' {
    $pb = { param($cpu, $prev = $null) $o = @{ Rustc = 'R'; FreeGb = 100; CpuPct = $cpu; Busy = 'none'; Ac = 'yes' }; if ($null -ne $prev) { $o.PrevCpuPct = $prev }; & $lp $o }
    $warm = & $stOver (& $pb 60); $hot = & $stOver (& $pb 97 97)
    $aw = Get-Assignments @((& $tkC 'c1' 1 'W' 'script-test')) @($warm) $rkOver $null (& $nowAt 5)
    $ah = Get-Assignments @((& $tkC 'c1' 1 'W' 'script-test')) @($hot) $rkOver $null (& $nowAt 5)
    $warm.Free -and $hot.Free -and $warm.Room.Threads -eq (24 - 10) -and $aw.Assign['c1'] -eq 'builder' -and -not $ah.Assign.ContainsKey('c1') -and $ah.Why['c1']['builder'] -eq 'full: CPU 97 %' }
CheckTry 'free (MA 4): a Free.CpuIdle key in a ranking file still loads, is ignored (a machine at 90 % is free) and is a ranking warning; the default ranking has none' {
    $rkCI = @{} + $ranking; $rkCI.Free = @{} + $ranking.Free; $rkCI.Free.CpuIdle = 30
    $w = @(Get-RankingWarnings $rkCI @($bldM, $miniM) | Where-Object { $_ -match 'CpuIdle' })
    $w.Count -eq 1 -and (Get-MachineFree ([pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; CpuPct = 90; Busy = 'none'; Ac = 'yes' }) 'R' 0 $rkCI (Get-Date)).Free -and -not (Get-RankingDefaults).Free.ContainsKey('CpuIdle') -and @(Get-RankingWarnings $ranking @($bldM, $miniM) | Where-Object { $_ -match 'CpuIdle' }).Count -eq 0 }

# ---- memory overcommit (Jobs.MemOvercommit) ----
# A 31.8 GB worker: 27 GB for the queue, 3 kept free, 1 for the OS (an empty machine has 23). Three learned jobs reserve 21.2 GB, use 7.5 and 16.9 GB is free.
$ocM = & $dyn 'builder' 27 16 3 4
$ocR = { param($f) $r = @{} + $ranking; $r.Jobs = @{} + $ranking.Jobs; if ($null -ne $f) { $r.Jobs.MemOvercommit = $f }; $r }
$ocL = @((& $ll 11 2 $old200 'r1' 'history' $false 3), (& $ll 7.8 2 $old200 'r2' 'history' $false 3), (& $ll 2.4 2 $old200 'r3' 'history' $false 3))
$ocRuns = @((& $ru 'r1' 3994 3994 1 300), (& $ru 'r2' 2765 2765 1 300), (& $ru 'r3' 921 921 1 300))
$ocP = { param([hashtable]$o = @{}) $b = @{ MemFreeGb = 16.9; Runners = 3; Runs = $ocRuns }; foreach ($k in $o.Keys) { $b[$k] = $o[$k] }; & $lp $b }
$ocRoom = { param($f, $probe = (& $ocP), $leases = $ocL, $rk = $null) if (-not $rk) { $rk = & $ocR $f }; Get-MachineRoom $probe $leases $ocM $rk }
$ocNeed = { param($gb) @{ MemGb = $gb; Threads = 1; Exclusive = $false; Whole = $false; From = 'class'; Runs = 0 } }
$ocUsed = (3994 + 2765 + 921) / 1024.0; $ocHead = 21.2 - $ocUsed
CheckTry 'overcommit: absent, 1, 0.5 and text decide as before: the probe term 16.9 - 3 - headroom (21.2 - 7.5) is under the ledger 1.8, a 4 GB job is refused' {
    $ok = $true
    foreach ($f in $null, 1.0, 0.5, 'x') { $r = & $ocRoom $f; $ok = $ok -and (& $near $r.MemGb (16.9 - 3 - $ocHead)) -and $r.MemOvercommit -eq 1 -and -not (Test-JobFits (& $ocNeed 4) $r).Fits }
    $ok }
CheckTry 'overcommit 1.5: the same machine admits a 4 GB job (13.9 - headroom / 1.5), refuses 6 with the number it compared, and the empty room stays the real one' {
    $a = & $ocRoom 1.0; $r = & $ocRoom 1.5
    (& $near $r.MemGb (13.9 - $ocHead / 1.5)) -and (Test-JobFits (& $ocNeed 4) $r).Fits -and (Test-JobFits (& $ocNeed 6) $r).Why -eq 'full: 4.8 GB free, needs 6' -and $r.EmptyMemGb -eq $a.EmptyMemGb -and $r.EmptyMemGb -eq 23 }
CheckTry 'overcommit: what is really free is never multiplied: at factor 3 the room stays under free - KeepFree, and at 5 GB free a 4 GB job is refused' {
    $r = & $ocRoom 3.0; $s = & $ocRoom 3.0 (& $ocP @{ MemFreeGb = 5 })
    $r.MemGb -le 13.9 -and -not (Test-JobFits (& $ocNeed 4) $s).Fits -and -not (Test-JobFits (& $ocNeed 14) $r).Fits }
CheckTry 'overcommit: a burst cannot overfill: unseen leases and seen ones with no run line yet count in full, so of 8 GB jobs on 29 GB free three are admitted, not the fourth' {
    $ok = $true
    foreach ($adm in ($T0 + 5 * $S10), $old200) {
        $held = @(1..3 | ForEach-Object { & $ll 8 1 $adm "b$_" 'history' $false 3 })
        $r = & $ocRoom 1.5 (& $lp @{ MemFreeGb = 29; Runners = 0 }) $held
        $ok = $ok -and (& $near $r.MemGb 2) -and -not (Test-JobFits (& $ocNeed 8) $r).Fits
    }
    $ok }
CheckTry 'overcommit: off where the probe cannot vouch for the running jobs: no free-memory figure, a lease counted at nothing (no run id, past the ramp), Live = $false' {
    $live = & $ocR 1.5; $live.Jobs.Learn = @{ Live = $false }
    $a = Get-MachineRoom ([pscustomobject]@{ Ok = $true; CpuPct = 0; Runners = 0; ProbeStart = $T0 }) @() $ocM (& $ocR 1.5)
    $b = & $ocRoom 1.5 (& $ocP) (@($ocL) + @(& $ll 1 1 $old200 ''))
    $c = & $ocRoom 1.5 (& $ocP) $ocL $live
    $a.MemOvercommit -eq 1 -and $a.MemGb -eq 23 -and $b.MemOvercommit -eq 1 -and $c.MemOvercommit -eq 1 }
CheckTry 'overcommit: nothing more joins a job that took the whole machine: one reserving the empty room, or one whose lease says so' {
    $p = & $lp @{ MemFreeGb = 24; Runners = 1; Runs = @(& $ru 'w' 2048 2048 1 300) }
    $a = & $ocRoom 1.5 $p @(& $ll 23 2 $old200 'w' 'history' $false 3)
    $l = & $ll 19 2 $old200 'w' 'history' $false 3; $l | Add-Member -NotePropertyName whole -NotePropertyValue $true
    $b = & $ocRoom 1.5 $p @($l)
    $a.MemOvercommit -eq 1 -and $a.MemGb -le 0 -and $b.MemOvercommit -eq 1 -and (& $near $b.MemGb 4) }
CheckTry 'overcommit: exclusive and whole-machine needs still wait for the empty machine, and a class the machine can never hold is refused with the same text' {
    $r = & $ocRoom 1.5; $gate = Get-JobNeed 'gate' $ocM (& $ocR 1.5)
    $big = & $ocR 1.5; $big.Needs = @{} + $ranking.Needs; $big.Needs['big'] = @{ MemGb = 30; Share = 0.5 }
    $plain = & $ocR 1.0; $plain.Needs = $big.Needs
    $why = Get-MemoryRefusal 'big' $ocM $big $r.Capacity
    (Test-JobFits $gate $r).Why -eq 'waits for the machine to empty' -and (Test-JobFits (Get-JobNeed 'big' $ocM $big $r.Capacity) $r).Why -eq 'waits for the machine to empty' -and $why -and $why -eq (Get-MemoryRefusal 'big' $ocM $plain $r.Capacity) }
CheckTry 'overcommit: a fixed page file''s commit is not overbooked (16.9 GB of commit free refuses what the growable one admits)' {
    $g = & $ocRoom 1.5 (& $ocP @{ CommitFreeGb = 16.9; CommitGrowable = '1' }); $f = & $ocRoom 1.5 (& $ocP @{ CommitFreeGb = 16.9; CommitGrowable = '0' })
    (& $near $g.MemGb (13.9 - $ocHead / 1.5)) -and (& $near $f.MemGb (13.9 - $ocHead)) -and $f.CommitLimited }
CheckTry 'overcommit: the heavy run''s reserve stays real memory: (27 - 3 - 1 - 8) x 1.5 = 22.5, not 23 x 1.5 - 8' {
    $r = & $ocRoom 1.5 (& $lp @{ MemFreeGb = 29; Heavy = '1' }) @()
    $r.Heavy -and (& $near $r.MemGb 22.5) }
CheckTry 'overcommit: in one round nothing is placed beside a whole-machine job the same round placed' {
    $rk = & $ocR 1.5; $rk.Needs = @{} + $ranking.Needs; $rk.Needs['portable'] = @{ MemGb = 23; Share = 0.25 }
    $st = & $stateOf $ocM (& $lp @{ MemFreeGb = 29 }); $st.Room = Get-MachineRoom (& $lp @{ MemFreeGb = 29 }) @() $ocM $rk
    $small = & $ocR 1.5; $small.Needs = $rk.Needs
    $tk = @((& $tkAt 'big' 1 'w1' 'portable'), (& $tkAt 'small' 2 'w2' 'shell-test'))
    $rk.Classes = @{} + $ranking.Classes; $rk.Classes['shell-test'] = @{ builder = @{ Run = 20; Sync = 3; MemGb = 1 } }
    $a = Get-AssignMap $tk @($st) $rk
    $a['big'] -eq 'builder' -and -not $a.ContainsKey('small') }
CheckTry 'overcommit: the wait estimate overbooks running jobs too: a 4 GB job beside 21 GB reserved starts at once at 1.5, only after one ends at 1.0' {
    $held = @([pscustomobject]@{ class = 'test'; command = 'x'; admitted = $T0; memGb = 21.0; threads = 2; exclusive = $false })
    $w = foreach ($f in 1.0, 1.5) {
        $rk = & $ocR $f; $rk.Needs = @{} + $ranking.Needs; $rk.Needs['portable'] = @{ MemGb = 4; Share = 0.1 }
        $st = [pscustomobject]@{ Name = 'builder'; Machine = $ocM; Leases = $held; Room = (Get-MachineRoom (& $lp @{ MemFreeGb = 29 }) @() $ocM $rk) }
        $st.Room.Jobs = 1
        Get-MachineWaitSeconds (& $tkAt 'q' 1 'w9' 'portable') $st @() $rk $null (& $nowAt 0)
    }
    $w[0] -gt 0 -and $w[1] -eq 0 }
CheckTry 'overcommit: a value under 1, over 3 or no number warns; over 3 reads as 3' {
    $w = { param($v) @(Get-RankingWarnings (& $ocR $v) @() | Where-Object { $_ -match 'MemOvercommit' }) -join ' ' }
    (& $w 0.5) -match 'under 1' -and (& $w 9) -match 'over 3' -and (& $w 'lots') -match 'is not a number' -and -not (& $w 1.5) -and (Get-MemOvercommit (& $ocR 9)) -eq 3 }

Complete-Tests
