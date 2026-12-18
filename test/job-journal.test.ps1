# Test of the job journal (docs/dev/build-pipeline/job-journal.md): the writers' functions (scripts\lib\job-journal.ps1), the placement reasons
# (Get-PlacementReason), the cap and the sweep, concurrent saves by 4 processes, and `mq job -History` (scripts\lib\job-journal-history.ps1) on the shared
# fixture scripts\tests\fixtures\journal-100 against its expected.json. The queue's own hooks (attempts, waits, kinds of placement as a job runs, drops,
# the kill) are in `scripts\job.ps1 -SelfTest`. No network, no cargo, no git; about 40 s (the 4 writers).
#   powershell -NoProfile -File scripts\tests\job-journal.test.ps1
# Test of the job journal (docs/journal.md): the writers' functions (lib/job-journal.ps1), the placement reasons (Get-PlacementReason), the cap and the sweep,
# the journal calls of the queue loop, concurrent saves by 4 processes, and `mq job -History` (lib/job-journal-history.ps1) on the shared fixture
# test/fixtures/journal-100 against its expected.json (the machine monitor's tests pin the same table). The queue's own hooks (attempts, waits, kinds of placement as
# a job runs, drops, the kill) are in `mq job -SelfTest`. No network, no cargo, no git; about 40 s (the 4 writers).
#   powershell -NoProfile -File test\job-journal.test.ps1
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
. (Join-Path $repo 'lib\config.ps1')
. (Join-Path $repo 'lib\machines.ps1')
. (Join-Path $repo 'lib\remote-lib.ps1')
. (Join-Path $repo 'lib\job-lib.ps1')
. (Join-Path $repo 'lib\job-queue.ps1')
. (Join-Path $repo 'lib\job-journal.ps1')
. (Join-Path $repo 'lib\job-journal-history.ps1')
$mq = Join-Path $repo 'bin\mq.ps1'
$hostExe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$rankingFile = Join-Path $PSScriptRoot 'fixtures\ranking.psd1'
function Check([string]$what, $cond) { Assert-True ($cond -eq $true) $what }
function CheckTry([string]$what, [scriptblock]$body) { try { Check $what (& $body) } catch { Assert-True $false "$what (threw: $($_.Exception.Message))" } }
# the machines of the fixture ranking (builder: Windows, mini: macOS) and its class table, os: entries expanded
$mach = { param($name, $os, $extra = @{}) $r = @{ Transport = 'ssh'; Alias = $name; Os = $os; Root = $(if ($os -eq 'windows') { 'C:\mq' } else { '~/mq' }); MaxJobs = 4; MemGb = 32; Threads = 16 }; foreach ($k in $extra.Keys) { $r[$k] = $extra[$k] }; New-MachineObject $name $r (Test-MachineConfig $name $r) $false }
$mBuilder = & $mach 'builder' 'windows'; $mMini = & $mach 'mini' 'macos'
$ranking = Expand-RankingForMachines (Import-Ranking $rankingFile) @($mBuilder, $mMini)
$td = New-TestRoot
$env:MQ_JOURNAL_DIR = Join-Path $td 'journal'
$env:MQ_JOBS_DIR = Join-Path $td 'jobs'
$script:JournalWho = 'job'
. (Join-Path $repo 'lib\job-selftest.ps1')      # New-SelfTestRoot: the fake roots of the -FailFirst runs
$utf8 = New-Object Text.UTF8Encoding $false
function Read-Entry([string]$id) { Read-JsonFile (Join-Path (Get-JournalDir) "$id.json") }
function Reset-Journal { Remove-Item -Recurse -Force (Get-JournalDir) -ErrorAction SilentlyContinue; New-Item -ItemType Directory -Force (Get-JournalDir) | Out-Null }
# an entry file written by hand (the minimal fields the cap and the sweep read)
function Write-TestEntry([string]$id, [string]$state, [long]$ended, [long]$updated = 0, $owner = $null) {
    if (-not $updated) { $updated = $ended }
    if (-not $owner) { $owner = [ordered]@{ pid = $PID; pidStart = (Get-ProcessStartMs $PID) } }
    $e = [ordered]@{ schema = 'job-journal/1'; id = $id; parent = $null; kind = 'test'; label = 'x'; command = 'x'; class = 'c'; project = 'p'; worktree = 'w'
        origin = $owner; owner = $owner; state = $state; wait = $null; placement = $null
        times = [ordered]@{ requested = $updated; started = $updated; ended = $(if ($ended) { $ended } else { $null }) }
        attempts = @([ordered]@{ n = 1; machine = 'm1'; started = $updated; ended = $(if ($ended) { $ended } else { $null }); outcome = $(if ($state -eq 'running') { 'running' } else { 'ok' }) })
        exit = $null; outcome = $null; updated = $updated }
    [IO.File]::WriteAllText((Join-Path (Get-JournalDir) "$id.json"), (ConvertTo-Json $e -Depth 8 -Compress), $utf8)
}
# a flat "path=value" view of a parsed JSON value: two trees are the same when their views are
function Get-Flat($o, [string]$p = '') {
    if ($null -eq $o) { return @("$p=null") }
    if ($o -is [string] -or $o -is [ValueType]) { return @("$p=$o") }
    if ($o -is [Management.Automation.PSCustomObject]) { $r = @(); foreach ($x in $o.PSObject.Properties) { $r += Get-Flat $x.Value "$p.$($x.Name)" }; if (-not $r) { $r = @("$p={}") }; return $r }
    if ($o -is [Collections.IDictionary]) { $r = @(); foreach ($k in $o.Keys) { $r += Get-Flat $o[$k] "$p.$k" }; if (-not $r) { $r = @("$p={}") }; return $r }
    $r = @(); $i = 0; foreach ($x in $o) { $r += Get-Flat $x "$p[$i]"; $i++ }; if (-not $r) { $r = @("$p=[]") }; $r
}
function Start-Hidden([string[]]$a, [hashtable]$vars = @{}) {
    $psi = New-Object Diagnostics.ProcessStartInfo $hostExe, (Join-QuotedArgs $a)
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.WorkingDirectory = $repo
    foreach ($k in $vars.Keys) { $psi.EnvironmentVariables[$k] = "$($vars[$k])" }
    $p = [Diagnostics.Process]::Start($psi)
    [pscustomobject]@{ P = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
}
$started = New-Object Collections.ArrayList
try {
    # ---- placement reasons (pure) ----
    $S = { param($name, $free = $true, $slots = 1) [pscustomobject]@{ Name = $name; Free = $free; FreeSlots = $slots; Worktrees = @(); Reachable = $true } }
    $all = { param($mini = $true, $builder = $true) @((& $S 'mini' $mini), (& $S 'builder' $builder), (& $S 'desktop' $true)) }
    $p1 = Get-PlacementReason 'build' 'mini' (& $all) @{} $ranking
    Check 'placement: build on the mini with all free is `fastest`, preferred is the mini, the builder is listed as slower' ($p1.kind -eq 'fastest' -and $p1.machine -eq 'mini' -and $p1.preferred -eq 'mini' -and $p1.reason -eq 'fastest free' -and @($p1.skipped).Count -eq 1 -and $p1.skipped[0].machine -eq 'builder' -and $p1.skipped[0].why -eq 'slower')
    $p2 = Get-PlacementReason 'build' 'builder' (& $all $false) @{ mini = 'busy flag (drain)' } $ranking
    Check 'placement: the mini busy, the builder takes it: `fastest`, the reason names the preferred machine and its busy flag' ($p2.kind -eq 'fastest' -and $p2.preferred -eq 'mini' -and $p2.reason -eq 'fastest free (mini busy flag)' -and $p2.skipped[0].machine -eq 'mini' -and $p2.skipped[0].why -eq 'busy flag')
    $p3 = Get-PlacementReason 'test' 'builder' (& $all) @{} $ranking
    Check 'placement: test has the builder as its one real machine: `only`' ($p3.kind -eq 'only' -and $p3.preferred -eq 'builder' -and $p3.reason -match 'builder')
    $p4 = Get-PlacementReason 'build' 'builder' (& $all) @{} $ranking '' @('builder')
    Check 'placement: a caller who named the machine: `pinned`, the reason says -Machine' ($p4.kind -eq 'pinned' -and $p4.reason -eq '-Machine builder given' -and $p4.preferred -eq 'mini')
    $down = @{ builder = ([DateTime]::UtcNow.AddMinutes(-5).Ticks) }
    $p5 = Get-PlacementReason 'test' 'desktop' (& $all $true $false) @{ builder = 'unreachable: x' } $ranking '' @() $down
    Check 'placement: the desktop of test while the builder is unreachable: `fallback`, "builder unreachable since HH:mm:ss"' ($p5.kind -eq 'fallback' -and $p5.machine -eq 'desktop' -and $p5.preferred -eq 'builder' -and $p5.reason -match '^builder unreachable since \d\d:\d\d:\d\d$')
    $p6 = Get-PlacementReason 'test' 'desktop' (& $all $true $false) @{} $ranking
    Check 'placement: a fallback with no known start says only "unreachable"' ($p6.kind -eq 'fallback' -and $p6.reason -eq 'builder unreachable')
    $p7 = Get-PlacementReason 'test' 'desktop' (& $all) @{} $ranking 'desktop'
    Check 'placement: -Local is `owner`, whatever the class' ($p7.kind -eq 'owner' -and $p7.reason -eq 'owner asked (-Local)')
    $p8 = Get-PlacementReason 'desktop-only' 'desktop' (& $all) @{} $ranking
    Check 'placement: a class of the desktop only is `fixed`' ($p8.kind -eq 'fixed' -and $p8.preferred -eq 'desktop')
    $p9 = Get-PlacementReason 'test' 'desktop' (& $all $true $false) @{ builder = 'unreachable: x' } $ranking '' @('desktop') $down
    Check 'placement: a pin is `pinned` even when the pinned machine is the class''s Fallback entry (the pin is checked before the fallback)' ($p9.kind -eq 'pinned' -and $p9.reason -eq '-Machine desktop given')
    $p10 = Get-PlacementReason 'test' 'desktop' (& $all $true $true) @{ builder = 'full: 4 of 4 jobs'; _split = 'builder wait ~75 min > 60' } $ranking
    Check 'placement: the desktop taking a job while the builder is free but over the hour away is `split`: "builder wait ~75 min > 60: desktop", the builder preferred and skipped with its reason' ($p10.kind -eq 'split' -and $p10.machine -eq 'desktop' -and $p10.preferred -eq 'builder' -and $p10.reason -eq 'builder wait ~75 min > 60: desktop' -and $p10.skipped[0].machine -eq 'builder' -and $p10.skipped[0].why -eq 'full: 4 of 4 jobs')
    $p11 = Get-PlacementReason 'test' 'desktop' (& $all $true $true) @{ builder = 'full: 4 of 4 jobs' } $ranking
    Check 'placement: a split with no estimate text names the machines that were full ("builder full: 4 of 4 jobs"); the offline fallback keeps `fallback` and its own reason' ($p11.kind -eq 'split' -and $p11.reason -eq 'builder full: 4 of 4 jobs' -and $p5.kind -eq 'fallback')
    CheckTry 'L1 (round 3): a split admitted from the shared assignment round keeps its reason: assign.json keeps `_split` (and no other internal key), so Get-PlacementReason says "builder wait ~75 min > 60: desktop" and not the generic "builder full: ..."' {
        $d = Join-Path $td 'jobs-l1'; Initialize-JobsDir $d; $h = Get-TextHash 'l1-sig'
        Write-SharedAssignment $d $h @{ Assign = @{ s1 = 'desktop' }; Why = @{ s1 = @{ builder = 'full: 4 of 4 jobs'; _split = 'builder wait ~75 min > 60'; _jump = @{ Holder = 'x'; Seconds = 1.0 } } } } @{}
        $r = Read-SharedAssignment $d $h; $w = $r.Res.Why['s1']
        $p = Get-PlacementReason 'test' 'desktop' (& $all $true $true) $w $ranking
        $w.ContainsKey('_split') -and -not $w.ContainsKey('_jump') -and $w['builder'] -eq 'full: 4 of 4 jobs' -and $p.kind -eq 'split' -and $p.reason -match 'wait ~75 min > 60: desktop$' }
    CheckTry 'run stats (the wait estimate''s history): per class and machine, the median and p90 seconds of the last attempt of ALL finished runs (ok, failed and limit); infra, stopped, groups and live jobs count for nothing' {
        $mk = { param($cls, $m, [long]$ms, $outcome = 'ok', $kind = 'job', $state = 'done') $st = if ($state -eq 'done' -and $outcome -ne 'ok') { 'failed' } else { $state }; [pscustomobject]@{ kind = $kind; class = $cls; outcome = $outcome; state = $st; attempts = @([pscustomobject]@{ machine = 'x'; started = 1; ended = 5; outcome = 'infra' }, [pscustomobject]@{ machine = $m; started = 1000; ended = (1000 + $ms); outcome = $outcome }) } }
        $win = @(1..9 | ForEach-Object { & $mk 'test' 'builder' ($_ * 100000) }) + @((& $mk 'test' 'builder' 2000000 'limit'), (& $mk 'test' 'builder' 900000 'infra'), (& $mk 'test' 'builder' 900000 'ok' 'group'), (& $mk 'test' 'builder' 900000 'ok' 'job' 'running'), (& $mk 'gate' 'builder' 600000), (& $mk 'gate' 'builder' 1800000 'failed'), (& $mk 'gate' 'desktop' 1200000))
        $st = Get-JournalRunStats $win
        # test on the builder: 100..900 s passing and one 2000 s run that hit the limit = 10 runs: median 550 s (between 500 and 600), p90 = the 9th of 10 = 900 s
        $st['test|builder'].N -eq 10 -and $st['test|builder'].Median -eq 550 -and $st['test|builder'].P90 -eq 900 -and $st['gate|builder'].N -eq 2 -and $st['gate|builder'].Median -eq 1200 -and $st['gate|builder'].P90 -eq 1800 -and $st['gate|desktop'].Median -eq 1200 -and $st.Count -eq 3 -and (Get-JournalRunStats @()).Count -eq 0
    }
    CheckTry 'run stats by kind: with the limit rules a run whose command matches a rule also counts under "<class>|<machine>|<the rule''s Match>" (a -Full gate runs for a multiple of the plain one), the class''s own entry still holds every run, the rules are kept in "@rules", and a table made without rules has neither' {
        $mk = { param($cls, $cmd, [long]$ms) [pscustomobject]@{ kind = 'job'; class = $cls; command = $cmd; outcome = 'ok'; state = 'done'; attempts = @([pscustomobject]@{ machine = 'builder'; started = 1000; ended = (1000 + $ms); outcome = 'ok' }) } }
        $full = '(?i)(^|\s)-Full(\s|$)'
        $rules = @(Get-KindRules @{ Rules = @(@{ Class = 'gate'; Match = $full; Limit = 2700 }) })
        $win = @((& $mk 'gate' 'run.ps1' 100000), (& $mk 'gate' 'run.ps1' 120000), (& $mk 'gate' 'run.ps1' 140000), (& $mk 'gate' 'run.ps1 -Full' 2500000), (& $mk 'gate' 'run.ps1 -Full' 2700000), (& $mk 'test' 'x -Full' 30000))
        $st = Get-JournalRunStats $win $rules; $plain = Get-JournalRunStats $win
        $k = $st["gate|builder|$full"]
        # the class: 100, 120, 140, 2500, 2700 s = median 140, p90 = the 5th of 5 = 2700; the kind: 2500 and 2700 s = median 2600, p90 = the 2nd of 2 = 2700; the test class matches no rule (it is the gate's)
        $st['gate|builder'].N -eq 5 -and $st['gate|builder'].Median -eq 140 -and $st['gate|builder'].P90 -eq 2700 -and $k.N -eq 2 -and $k.Median -eq 2600 -and $k.P90 -eq 2700 -and $st['test|builder'].N -eq 1 -and @($st['@rules']).Count -eq 1 -and $st['@rules'][0].Match -eq $full -and $st.Count -eq 6 -and
            $plain.Count -eq 2 -and -not $plain.ContainsKey('@rules') -and (Get-JournalRunStats $win @()).Count -eq 2 -and (Get-JournalRunStats @() $rules).Count -eq 1
    }
    CheckTry 'M1: with the rules a run that matches none also counts under "<class>|<machine>|" (the plain runs: the class''s own entry holds the kind''s long runs too), and the estimate reads it for a command of no kind' {
        $mk = { param($cls, $cmd, [long]$ms) [pscustomobject]@{ kind = 'job'; class = $cls; command = $cmd; outcome = 'ok'; state = 'done'; attempts = @([pscustomobject]@{ machine = 'builder'; started = 1000; ended = (1000 + $ms); outcome = 'ok' }) } }
        $full = '(?i)(^|\s)-Full(\s|$)'
        $rules = @(Get-KindRules @{ Rules = @(@{ Class = 'gate'; Match = $full; Limit = 2700 }) })
        $win = @((& $mk 'gate' 'run.ps1' 100000), (& $mk 'gate' 'run.ps1' 120000), (& $mk 'gate' 'run.ps1' 140000), (& $mk 'gate' 'run.ps1 -Full' 2500000), (& $mk 'gate' 'run.ps1 -Full' 2700000))
        $st = Get-JournalRunStats $win $rules
        $p = Get-RunStats 'gate' 'builder' $ranking $st ''; $f = Get-RunStats 'gate' 'builder' $ranking $st (Get-DurationsKind $st 'gate' 'run.ps1 -Full'); $none = Get-RunStats 'gate' 'builder' $ranking (Get-JournalRunStats $win) ''
        $st['gate|builder|'].N -eq 3 -and $st['gate|builder|'].Median -eq 120 -and $st['gate|builder|'].P90 -eq 140 -and $st['gate|builder'].P90 -eq 2700 -and $p.Median -eq 120 -and $p.P90 -eq 140 -and $f.Median -eq 2600 -and $f.P90 -eq 2700 -and $none.P90 -eq 2700
    }
    CheckTry 'L2: a command cut for the entry (1,500 characters) is classified whole: a 2,000-character command with -Full at the end lands in the kind, a short one with none of the cut text''s kind has no `cmdKind`' {
        $full = '(?i)(^|\s)-Full(\s|$)'
        $rules = @(Get-KindRules @{ Rules = @(@{ Class = 'gate'; Match = $full; Limit = 2700 }) })
        $script:JournalKindRules = $rules
        try {
            [void](New-JournalEntry @{ Id = 'l2long'; Class = 'gate'; Command = @('powershell', '-File', 'run.ps1', ('x' * 2000), '-Full') })
            [void](New-JournalEntry @{ Id = 'l2plain'; Class = 'gate'; Command = @('powershell', '-File', 'run.ps1', ('x' * 2000)) })
            [void](New-JournalEntry @{ Id = 'l2short'; Class = 'gate'; Command = @('run.ps1', '-Full') })
            $es = @('l2long', 'l2plain', 'l2short' | ForEach-Object { Read-Entry $_ })
            foreach ($x in $es) { $x.state = 'done'; $x.outcome = 'ok'; $x.attempts = @([pscustomobject]@{ machine = 'builder'; started = 1000; ended = 2001000; outcome = 'ok' }) }
            $st = Get-JournalRunStats $es $rules
            $es[0].command.Length -eq 1500 -and $es[0].cmdKind -eq $full -and $es[1].cmdKind -eq '' -and -not $es[2].PSObject.Properties['cmdKind'] -and $st["gate|builder|$full"].N -eq 2 -and $st['gate|builder|'].N -eq 1 -and $st['gate|builder'].N -eq 3
        } finally { $script:JournalKindRules = @(); Remove-Item -ErrorAction SilentlyContinue (Join-Path (Get-JournalDir) 'l2*.json') }
    }
    Check 'short reasons: busy flag, unreachable, cpu, slot taken, long text cut' ((Get-ShortWhy 'busy flag (now)') -eq 'busy flag' -and (Get-ShortWhy 'unreachable: exit 255') -eq 'unreachable' -and (Get-ShortWhy 'cpu 85 % (limit 30)') -eq 'cpu 85 %' -and (Get-ShortWhy '') -eq 'slot taken' -and (Get-ShortWhy ('x' * 150)).Length -eq 100 -and (Get-ShortWhy 'full: 3 GB free, needs 6 (7 GB in use, over Free.OsIdleGb.windows 6)') -eq 'full: 3 GB free, needs 6 (7 GB in use, over Free.OsIdleGb.windows 6)')

    # ---- label, kind, outcome ----
    Check 'label: the first 6 words, and the test filter of a long cargo test' ((Get-JournalLabel @('cargo', 'test', '-p', 'core', 'state::')) -eq 'cargo test -p core state::' -and (Get-JournalLabel @('cargo', 'test', '-p', 'app-locate', '--test', 'votes', 'some_name', '--', '--nocapture')) -eq 'cargo test -p app-locate --test votes some_name')
    Check 'label: at most 200 characters' ((Get-JournalLabel @(('x' * 300))).Length -eq 200)
    Check 'kind: test, build or run, from the command and then the class' ((Get-JournalKind 'test' @('cargo', 'test')) -eq 'test' -and (Get-JournalKind 'build' @('cargo', 'xwin', 'check')) -eq 'build' -and (Get-JournalKind 'gate' @('powershell', '-File', 'scripts\checks.ps1')) -eq 'test' -and (Get-JournalKind 'desktop-only' @('x')) -eq 'run')
    $script:JournalKinds = @{ 'desktop-only' = 'test'; 'odd' = 'nonsense' }
    Check 'kind: the ranking''s Kinds table names the kind of a class whose name does not say it (a value that is no kind is ignored; the command still wins)' ((Get-JournalKind 'desktop-only' @('x')) -eq 'test' -and (Get-JournalKind 'odd' @('x')) -eq 'run' -and (Get-JournalKind 'desktop-only' @('cargo', 'build')) -eq 'build')
    $script:JournalKinds = @{}
    Check 'outcome: a hang stop (124, "hung: no CPU for N s (tree: ...)") is `limit`; a stop by hand (130, "stopped by hand ...") is `stopped`; 130 without that reason is `failed`' ((Get-JournalOutcome 124 $false 'hung: no CPU for 600 s (tree: a.exe)') -eq 'limit' -and (Get-JournalOutcome 130 $false 'stopped by hand') -eq 'stopped' -and (Get-JournalOutcome 130) -eq 'failed' -and (Get-JournalOutcome 130 $true 'stopped by hand') -eq 'infra')
    Check 'local log: the path the entry names is the one the poller writes: <jobs dir>\remote-logs\<machine>-<run id>.log' ((Get-RemoteLocalLogPath 'builder' '20261213-140220-9c1d') -eq (Join-Path (Join-Path $env:MQ_JOBS_DIR 'remote-logs') 'builder-20261213-140220-9c1d.log') -and (Get-RemoteLocalLogPath 'builder' 'x') -eq (Join-Path (Get-RemoteLogDir) 'builder-x.log'))
    Check 'outcome: 0 ok, infra, any other code failed' ((Get-JournalOutcome 0) -eq 'ok' -and (Get-JournalOutcome 3 $true) -eq 'infra' -and (Get-JournalOutcome 101) -eq 'failed' -and (Get-JournalOutcome 3) -eq 'failed')
    Check 'outcome: 124 is `limit` only when remote.ps1 names its limit ("time limit N s", "no output for N s"); a command that exits 124 itself is `failed`' ((Get-JournalOutcome 124 $false 'time limit 900 s') -eq 'limit' -and (Get-JournalOutcome 124 $false 'no output for 300 s') -eq 'limit' -and (Get-JournalOutcome 124) -eq 'failed' -and (Get-JournalOutcome 124 $false '') -eq 'failed' -and (Get-JournalOutcome 124 $false 'something else') -eq 'failed' -and (Get-JournalOutcome 124 $true 'time limit 9 s') -eq 'infra')
    Check 'label: a `cargo test` filter after the bare `--` is in the label, which never ends in a bare `--`' ((Get-JournalLabel @('cargo', 'test', '-p', 'app-core', '--lib', '--', 'state::x')) -eq 'cargo test -p app-core --lib -- state::x' -and (Get-JournalLabel @('cargo', 'test', '-p', 'app-core', '--test', 'votes', '--release', '--', '--test-threads', '2', 'exact_name')) -eq 'cargo test -p app-core --test votes -- exact_name' -and (Get-JournalLabel @('cargo', 'test', '-p', 'a', '--lib', '--', '--nocapture')) -eq 'cargo test -p a --lib' -and (Get-JournalLabel @('cargo', 'test', '-p', 'app-locate', '--test', 'votes', '--', '--nocapture')) -eq 'cargo test -p app-locate --test votes')

    # ---- one entry from queued to done ----
    Reset-Journal
    $e = New-JournalEntry @{ Id = '20261213140211123-4242-a3f'; Class = 'test'; Command = @('cargo', 'test', '-p', 'core'); Project = 'app'; Worktree = 'wt-a' }
    $f = Join-Path (Get-JournalDir) '20261213140211123-4242-a3f.json'
    CheckTry 'entry: created queued, one compact line of UTF-8 without a BOM, owner and origin are this process' {
        $b = [IO.File]::ReadAllBytes($f); $j = Read-Entry '20261213140211123-4242-a3f'
        -not ($b.Length -ge 3 -and $b[0] -eq 0xEF) -and ([Text.Encoding]::UTF8.GetString($b) -notmatch "[\r\n]") -and $j.schema -eq 'job-journal/1' -and $j.state -eq 'queued' -and $j.owner.pid -eq $PID -and $j.origin.pid -eq $PID -and $j.origin.machine -eq 'desktop' -and $j.owner.pidStart -gt 1700000000000 -and $j.parent -eq $null -and $j.times.requested -gt 1700000000000 -and $j.label -eq 'cargo test -p core' -and $j.kind -eq 'test' -and $j.class -eq 'test' -and @($j.attempts).Count -eq 0
    }
    CheckTry 'entry: origin.pidStart and owner.pidStart are epoch milliseconds (UTC), within 5 s of now minus this process''s age (not .NET ticks, not FILETIME)' {
        $j = Read-Entry $e['id']
        $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        $ageMs = ([DateTime]::UtcNow - (Get-Process -Id $PID).StartTime.ToUniversalTime()).TotalMilliseconds
        $want = $nowMs - $ageMs
        ([Math]::Abs([double]$j.origin.pidStart - $want) -lt 5000) -and ([Math]::Abs([double]$j.owner.pidStart - $want) -lt 5000) -and ((Get-ProcessStartMs $PID) -eq [long]$j.owner.pidStart) -and (Test-JournalOwnerAlive $j.owner)
    }
    Set-JournalWait $e @{ position = 2; of = 3; machines = @([ordered]@{ machine = 'builder'; why = 'busy flag' }) }
    CheckTry 'entry: a wait makes it `waiting`, with the position and the reason per machine' { $j = Read-Entry $e['id']; $j.state -eq 'waiting' -and $j.wait.position -eq 2 -and $j.wait.of -eq 3 -and $j.wait.machines[0].why -eq 'busy flag' -and $j.wait.since -gt 0 }
    Set-JournalPlacement $e (Get-PlacementReason 'test' 'builder' (& $all) @{} $ranking)
    Add-JournalAttempt $e 'builder' '20261213-140220-9c1d' 'C:\Temp\runs\builder-20261213-140220-9c1d.log' @('20261213-140220-9c1d')
    CheckTry 'entry: the first attempt clears the wait, sets times.started and the state running, with the run id as its link' {
        $j = Read-Entry $e['id']; $a = @($j.attempts)[0]
        $j.state -eq 'running' -and $null -eq $j.wait -and $j.times.started -gt 0 -and $a.n -eq 1 -and $a.machine -eq 'builder' -and $a.outcome -eq 'running' -and $a.runId -eq '20261213-140220-9c1d' -and @($a.link)[0] -eq '20261213-140220-9c1d' -and $j.placement.kind -eq 'only'
    }
    Close-JournalAttempt $e 'infra' 3 'push failed'
    Add-JournalAttempt $e 'builder' '20261213-140251-77ab' '' @('20261213-140251-77ab')
    Close-JournalAttempt $e 'ok' 0
    Complete-JournalEntry $e 0 'ok'
    CheckTry 'entry: an infra attempt and a retry leave 2 attempts; the end sets exit, outcome, state done and times.ended' {
        $j = Read-Entry $e['id']; $a = @($j.attempts)
        $a.Count -eq 2 -and $a[0].outcome -eq 'infra' -and $a[0].reason -eq 'push failed' -and $a[0].exit -eq 3 -and $a[1].outcome -eq 'ok' -and $j.state -eq 'done' -and $j.outcome -eq 'ok' -and $j.exit -eq 0 -and $j.times.ended -ge $j.times.started
    }
    $e2 = New-JournalEntry @{ Class = 'test'; Command = @('cargo', 'test') }
    Add-JournalAttempt $e2 'builder' '20261213-140300-aaaa' '' @('20261213-140300-aaaa')
    Close-JournalAttempt $e2 (Get-JournalOutcome 124 $false 'time limit 5 s') 124
    Complete-JournalEntry $e2 124 'limit'
    CheckTry 'entry: exit 124 is outcome limit and state failed' { $j = Read-Entry $e2['id']; $j.outcome -eq 'limit' -and $j.exit -eq 124 -and $j.state -eq 'failed' -and @($j.attempts)[0].outcome -eq 'limit' }
    $e3 = New-JournalEntry @{ Class = 'test'; Command = @('cargo', 'test') }
    Add-JournalAttempt $e3 'builder' '20261213-140301-bbbb' '' @('20261213-140301-bbbb')
    Complete-JournalEntry $e3 $null 'stopped'
    CheckTry 'entry: a stop ends the running attempt too, with no exit code' { $j = Read-Entry $e3['id']; $j.state -eq 'stopped' -and $j.outcome -eq 'stopped' -and $null -eq $j.exit -and @($j.attempts)[0].outcome -eq 'stopped' -and $null -ne @($j.attempts)[0].ended }
    $script:JournalOriginName = 'hub'; $eo = New-JournalEntry @{ Class = 'test'; Command = @('x') }; $script:JournalOriginName = 'desktop'
    Check 'entry: origin.machine is the controller''s name (the project''s Dispatcher.Name), desktop by default' ((Read-Entry $eo['id']).origin.machine -eq 'hub' -and (Read-Entry $e['id']).origin.machine -eq 'desktop')
    $e4 = New-JournalEntry @{ Class = 'compile'; Command = @('x'); Parent = 'g-1'; Kind = 'group' }
    Check 'entry: a parent id and a kind are kept; a group has no attempts' ((Read-Entry $e4['id']).parent -eq 'g-1' -and (Read-Entry $e4['id']).kind -eq 'group')
    $e5 = New-JournalEntry @{ Class = 'x'; Command = @('x'); Parent = 'bad id with spaces' }
    Check 'entry: a parent that is not a valid id is dropped' ($null -eq (Read-Entry $e5['id']).parent)
    CheckTry 'entry: many attempts stay under 16 KB, the first attempt and the last are kept' {
        $e6 = New-JournalEntry @{ Class = 'x'; Command = @('x') }
        for ($i = 0; $i -lt 70; $i++) { Add-JournalAttempt $e6 'builder' "20261213-140302-$('{0:x4}' -f $i)" ('C:\' + ('p' * 200) + '.log') @("20261213-140302-$('{0:x4}' -f $i)"); Close-JournalAttempt $e6 'infra' 3 ('r' * 190) }
        $fi = Get-Item (Join-Path (Get-JournalDir) "$($e6['id']).json"); $j = Read-Entry $e6['id']; $a = @($j.attempts)
        $fi.Length -le 16384 -and $a.Count -ge 2 -and $a[0].n -eq 1 -and $a[-1].n -eq 70
    }
    Check 'entry: no temp file is left behind' (@(Get-ChildItem (Get-JournalDir) -Filter '*.tmp').Count -eq 0)
    $env:MQ_JOURNAL_DIR = Join-Path $td 'afile\sub'
    [IO.File]::WriteAllText((Join-Path $td 'afile'), 'a file, not a folder', $utf8)
    $script:JournalWarned = $false
    $bad = $null; $threw = $false
    try { $bad = New-JournalEntry @{ Class = 'x'; Command = @('x') }; Save-JournalEntry $bad; Set-JournalWait $bad @{ position = 1; of = 1; machines = @() }; Complete-JournalEntry $bad 0 'ok'; Invoke-JournalPrune; [void](Invoke-JournalSweep) } catch { $threw = $true }
    Check 'errors: a journal that cannot be written never throws, and every call after the failure is still safe' (-not $threw)
    Check 'errors: the first failed save switches the journal off for this process (later saves, prune and sweep return at once)' ($script:JournalOff -eq $true)
    $env:MQ_JOURNAL_DIR = Join-Path $td 'journal'; $script:JournalWarned = $false; $script:JournalOff = $false

    # ---- the cap: 130 finished entries keep the newest 100; live ones stay ----
    Reset-Journal
    $t0 = [long]1797120000000
    for ($i = 0; $i -lt 130; $i++) { Write-TestEntry ('f{0:000}' -f $i) $(if ($i % 3 -eq 0) { 'failed' } else { 'done' }) ($t0 + $i * 1000) }
    Write-TestEntry 'live-running' 'running' 0 ($t0 - 999999); Write-TestEntry 'live-queued' 'queued' 0 ($t0 - 999999)
    Invoke-JournalPrune
    $left = @(Get-ChildItem (Get-JournalDir) -Filter '*.json' | ForEach-Object { $_.BaseName })
    Check 'cap: 130 finished entries prune to the newest 100 (by ended), the 30 oldest are gone' (@($left | Where-Object { $_ -like 'f*' }).Count -eq 100 -and ($left -notcontains 'f000') -and ($left -notcontains 'f029') -and ($left -contains 'f030') -and ($left -contains 'f129'))
    Check 'cap: a live entry is never pruned, however old' (($left -contains 'live-running') -and ($left -contains 'live-queued'))
    Invoke-JournalPrune
    Check 'cap: pruning again changes nothing' (@(Get-ChildItem (Get-JournalDir) -Filter '*.json').Count -eq 102)
    Write-TestEntry 'late' 'done' ($t0 - 5000)
    Invoke-JournalPrune 100
    Check 'cap: an entry that ended before the newest 100 is the one that goes' (-not (Test-Path (Join-Path (Get-JournalDir) 'late.json')) -and (Test-Path (Join-Path (Get-JournalDir) 'f030.json')))
    $old = Join-Path (Get-JournalDir) 'dead.json.4242.tmp'; [IO.File]::WriteAllText($old, 'x'); (Get-Item $old).LastWriteTime = (Get-Date).AddHours(-1)
    Invoke-JournalPrune
    Check 'cap: the temp file of a dead writer (over 10 minutes old) is removed' (-not (Test-Path $old))
    # The race behind "Replace: Unable to find the specified file" of concurrent writers, forced step by step: the prune lists a writer's temp file, the writer swaps it in
    # (the file is gone), the prune tests its age (a missing file's last write time is 1601: "old"), the writer saves again (the same temp name, new), the prune deletes.
    $raceTmp = Join-Path (Get-JournalDir) 'race.json.4711.tmp'
    $cut = (Get-Date).AddMinutes(-10)
    Check 'temp race: a missing file counted as old by the bare last-write-time test (the bug), and is not stale for Test-JournalStaleTemp; a fresh one and a 1-hour-old one are told apart' (([IO.File]::GetLastWriteTime($raceTmp) -lt $cut) -and -not (Test-JournalStaleTemp $raceTmp $cut) -and (& { [IO.File]::WriteAllText($raceTmp, 'x'); $r = -not (Test-JournalStaleTemp $raceTmp $cut); (Get-Item $raceTmp).LastWriteTime = (Get-Date).AddHours(-1); $r -and (Test-JournalStaleTemp $raceTmp $cut) }))
    Remove-Item $raceTmp -Force -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText($raceTmp, 'first save')
    $realList = ${function:Get-JournalFiles}; $realStale = ${function:Test-JournalStaleTemp}
    function Get-JournalFiles([string]$dir, [string]$pattern = '*.json') { $r = & $realList $dir $pattern; if ($pattern -eq '*.tmp') { Remove-Item $raceTmp -Force -ErrorAction SilentlyContinue }; $r }      # the writer swaps its file in right after the listing
    function Test-JournalStaleTemp([string]$path, [DateTime]$old) { $r = & $realStale $path $old; if ($path -eq $raceTmp) { [IO.File]::WriteAllText($raceTmp, 'second save') }; $r }      # and saves again right after the age test
    try { Invoke-JournalPrune } finally { Set-Item Function:\Get-JournalFiles $realList; Set-Item Function:\Test-JournalStaleTemp $realStale }
    Check 'temp race: the prune does not delete the writer''s next temp file (written between its age test and its delete)' ((Test-Path $raceTmp) -and [IO.File]::ReadAllText($raceTmp) -eq 'second save')
    Remove-Item $raceTmp -Force -ErrorAction SilentlyContinue
    # a file that is no entry (corrupt, another schema) counts against the cap for ever unless the prune removes it: after a day
    [IO.File]::WriteAllText((Join-Path (Get-JournalDir) 'junk-old.json'), '{"schema":"other/1","id":"x"}', $utf8); (Get-Item (Join-Path (Get-JournalDir) 'junk-old.json')).LastWriteTime = (Get-Date).AddDays(-2)
    [IO.File]::WriteAllText((Join-Path (Get-JournalDir) 'torn-old.json'), '{"schema":"job-journal/1","id":"torn","sta', $utf8); (Get-Item (Join-Path (Get-JournalDir) 'torn-old.json')).LastWriteTime = (Get-Date).AddDays(-2)
    [IO.File]::WriteAllText((Join-Path (Get-JournalDir) 'junk-new.json'), 'not json', $utf8)
    Invoke-JournalPrune
    Check 'cap: a corrupt or other-schema file older than a day is deleted; a young one stays, and so do the entries' (-not (Test-Path (Join-Path (Get-JournalDir) 'junk-old.json')) -and -not (Test-Path (Join-Path (Get-JournalDir) 'torn-old.json')) -and (Test-Path (Join-Path (Get-JournalDir) 'junk-new.json')) -and (Test-Path (Join-Path (Get-JournalDir) 'f129.json')) -and (Test-Path (Join-Path (Get-JournalDir) 'live-running.json')))
    $script:JournalOff = $true
    [IO.File]::WriteAllText((Join-Path (Get-JournalDir) 'late2.json'), '{"schema":"job-journal/1","id":"late2","state":"done","times":{"ended":1},"updated":1}', $utf8)
    Invoke-JournalPrune 10
    Check 'cap: a journal that is off (a save failed) prunes nothing and sweeps nothing' ((Test-Path (Join-Path (Get-JournalDir) 'f030.json')) -and (Invoke-JournalSweep 0) -eq 0)
    $script:JournalOff = $false

    # ---- the sweep: a live entry whose owner is gone and that was not written for a while is `stopped` ----
    Reset-Journal
    $gone = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', 'exit 0' -WindowStyle Hidden -PassThru; $gone.WaitForExit()
    $deadOwner = [ordered]@{ pid = $gone.Id; pidStart = (Get-JournalNowMs) - 3600000 }
    $nowMs = Get-JournalNowMs
    Write-TestEntry 'dead-old' 'running' 0 ($nowMs - 20 * 60000) $deadOwner
    Write-TestEntry 'dead-young' 'running' 0 ($nowMs - 60000) $deadOwner
    Write-TestEntry 'alive-old' 'running' 0 ($nowMs - 20 * 60000)
    Write-TestEntry 'reused-pid' 'running' 0 ($nowMs - 20 * 60000) ([ordered]@{ pid = $PID; pidStart = (Get-ProcessStartMs $PID) - 86400000 })
    Write-TestEntry 'queued-dead' 'queued' 0 ($nowMs - 20 * 60000) $deadOwner
    Write-TestEntry 'finished' 'done' ($nowMs - 30 * 60000) ($nowMs - 30 * 60000) $deadOwner
    $n = Invoke-JournalSweep
    Check 'sweep: the entries with a dead owner or a reused pid, not written for 10 minutes, are finished (3 swept)' ($n -eq 3)
    CheckTry 'sweep: stopped, outcome stopped, the running attempt ended at the entry''s last update with "dispatcher gone"' {
        $j = Read-Entry 'dead-old'; $a = @($j.attempts)[0]
        $j.state -eq 'stopped' -and $j.outcome -eq 'stopped' -and $null -eq $j.exit -and $a.outcome -eq 'stopped' -and $a.reason -eq 'dispatcher gone' -and $a.ended -eq ($nowMs - 20 * 60000) -and $j.times.ended -eq ($nowMs - 20 * 60000)
    }
    Check 'sweep: a young entry, one whose owner lives, and a finished one are left alone' ((Read-Entry 'dead-young').state -eq 'running' -and (Read-Entry 'alive-old').state -eq 'running' -and (Read-Entry 'finished').state -eq 'done')
    Check 'sweep: a queued entry of a dead dispatcher is stopped too, and so is the pid that was reused' ((Read-Entry 'queued-dead').state -eq 'stopped' -and (Read-Entry 'reused-pid').state -eq 'stopped')
    Check 'sweep: with an age of 0 the young one goes too (the shortened age of the self test)' ((Invoke-JournalSweep 0) -eq 1 -and (Read-Entry 'dead-young').state -eq 'stopped' -and (Read-Entry 'alive-old').state -eq 'running')
    $env:MQ_JOURNAL_SWEEP_SECONDS = '1'; Write-TestEntry 'dead-env' 'running' 0 ($nowMs - 5000) $deadOwner
    Check 'sweep: MQ_JOURNAL_SWEEP_SECONDS sets the age' ((Invoke-JournalSweep) -eq 1 -and (Read-Entry 'dead-env').state -eq 'stopped')
    Remove-Item Env:MQ_JOURNAL_SWEEP_SECONDS
    # a start a few seconds off the real one (hidden-run.js works its start out from node's uptime) is the same process; a day off is a stranger
    Write-TestEntry 'skew-10s' 'running' 0 ($nowMs - 20 * 60000) ([ordered]@{ pid = $PID; pidStart = (Get-ProcessStartMs $PID) + 10000 })
    Write-TestEntry 'skew-60s' 'running' 0 ($nowMs - 20 * 60000) ([ordered]@{ pid = $PID; pidStart = (Get-ProcessStartMs $PID) + 60000 })
    Check 'sweep: an entry whose owner pid lives with a start 10 s off is left alone (node''s own start), one 60 s off is a reused pid and is swept' ((Invoke-JournalSweep) -eq 1 -and (Read-Entry 'skew-10s').state -eq 'running' -and (Read-Entry 'skew-60s').state -eq 'stopped')
    # an entry whose owner pid is no int does not end the sweep of the entries after it
    $jd = Get-JournalDir
    [IO.File]::WriteAllText("$jd\aa-badnum.json", ('{"schema":"job-journal/1","id":"aa-badnum","state":"running","updated":' + ($nowMs - 20 * 60000) + ',"owner":{"pid":1e300,"pidStart":1},"times":{},"attempts":[]}'))
    Write-TestEntry 'zz-dead' 'running' 0 ($nowMs - 20 * 60000) $deadOwner
    $swBad = & { Invoke-JournalSweep } 6>&1
    CheckTry 'sweep: an entry whose owner pid is no int (1e300) is skipped with a warning and does not end the sweep of the entries after it' {
        @($swBad | Where-Object { $_ -is [int] })[-1] -eq 1 -and (Read-Entry 'zz-dead').state -eq 'stopped' -and (Read-Entry 'aa-badnum').state -eq 'running' -and (($swBad | Where-Object { $_ -isnot [int] } | ForEach-Object { "$_" }) -join ' ') -match 'aa-badnum.json skipped'
    }
    Remove-Item "$jd\aa-badnum.json" -Force
    # a file that is no whole JSON object is set aside by the sweep with one WARNING; a whole entry of another schema is left alone
    [IO.File]::WriteAllText("$jd\bad-cut.json", '{"schema":"job-journal/1","id":"x'); [IO.File]::WriteAllText("$jd\bad-text.json", 'not json'); [IO.File]::WriteAllText("$jd\bad-empty.json", '')
    [IO.File]::WriteAllText("$jd\other-schema.json", '{"schema":"job-journal/9","id":"y"}')
    $sw1 = & { [void](Invoke-JournalSweep) } 6>&1 | Out-String
    $sw2 = & { [void](Invoke-JournalSweep) } 6>&1 | Out-String
    Check 'sweep: a cut-off, a non-JSON and an empty entry file each give one WARNING and become <name>.bad; a second sweep is silent; an entry of another schema stays' (@([regex]::Matches($sw1, 'WARNING: journal entry')).Count -eq 3 -and @(Get-ChildItem $jd -Filter '*.bad').Count -eq 3 -and -not (Test-Path "$jd\bad-cut.json") -and (Test-Path "$jd\other-schema.json") -and -not $sw2.Trim())
    Remove-Item "$jd\*.bad", "$jd\other-schema.json" -Force
    # the entry is read again before it is overwritten: one adopted (a new owner) between the two reads is not stopped
    Write-TestEntry 'adopted-mid' 'running' 0 ($nowMs - 20 * 60000) $deadOwner
    $aliveOwner = [ordered]@{ pid = $PID; pidStart = (Get-ProcessStartMs $PID) }
    $realAlive = ${function:Test-JournalOwnerAlive}
    function Test-JournalOwnerAlive($owner, [int]$slackMs = 5000) {
        if ($owner -and [int]$owner.pid -eq [int]$deadOwner.pid) {      # the moment between the two reads: another process adopts the entry
            $t = [IO.File]::ReadAllText((Join-Path (Get-JournalDir) 'adopted-mid.json')) | ConvertFrom-Json
            $t.owner.pid = $aliveOwner.pid; $t.owner.pidStart = $aliveOwner.pidStart; $t.updated = (Get-JournalNowMs)
            [IO.File]::WriteAllText((Join-Path (Get-JournalDir) 'adopted-mid.json'), (ConvertTo-Json $t -Depth 8 -Compress), $utf8)
            return $false
        }
        & $realAlive $owner $slackMs
    }
    $nAd = Invoke-JournalSweep
    Set-Item Function:\Test-JournalOwnerAlive $realAlive
    Check 'sweep: an entry adopted between the sweep''s two reads is not overwritten with `stopped`' ($nAd -eq 0 -and (Read-Entry 'adopted-mid').state -eq 'running' -and (Read-Entry 'adopted-mid').owner.pid -eq $PID)

    # ---- adoption: -Attach of a run whose dispatcher is gone ----
    Reset-Journal
    Write-TestEntry 'adopt-me' 'running' 0 ($nowMs - 60000) $deadOwner
    $ad = Read-Entry 'adopt-me'; $txt = [IO.File]::ReadAllText((Join-Path (Get-JournalDir) 'adopt-me.json')).Replace('"outcome":"running"', '"outcome":"running","runId":"20261213-150000-ab12"')
    [IO.File]::WriteAllText((Join-Path (Get-JournalDir) 'adopt-me.json'), $txt, $utf8)
    # an entry that has moved on (its last attempt has another run id) is not adopted for the old run, and gets no second entry either
    Write-TestEntry 'moved-on' 'running' 0 ($nowMs - 60000) $deadOwner
    $txt2 = [IO.File]::ReadAllText((Join-Path (Get-JournalDir) 'moved-on.json')).Replace('"attempts":[{', '"attempts":[{"n":0,"machine":"m1","started":1,"ended":2,"outcome":"infra","runId":"20261213-150000-0ld1"},{')
    [IO.File]::WriteAllText((Join-Path (Get-JournalDir) 'moved-on.json'), $txt2, $utf8)
    $rOld = Resume-JournalEntry '20261213-150000-0ld1' 'builder'
    Check 'adopt: a run id that is only in an earlier attempt is not adopted (the entry went on with another run): nothing journaled, no new entry' ($null -eq $rOld -and (Read-Entry 'moved-on').owner.pid -eq $deadOwner.pid -and @(Get-ChildItem (Get-JournalDir) -Filter '*.json').Count -eq 2)
    $r1 = Resume-JournalEntry '20261213-150000-ab12' 'builder'
    Check 'adopt: an entry whose owner is gone and that names the run id becomes ours (owner is this pid)' ($r1 -and $r1['id'] -eq 'adopt-me' -and (Read-Entry 'adopt-me').owner.pid -eq $PID -and $r1['attempts'].Count -eq 1)
    $r2 = Resume-JournalEntry '20261213-150000-ab12' 'builder'
    Check 'adopt: an entry whose owner lives is left to its owner (nothing journaled)' ($null -eq $r2)
    $r3 = Resume-JournalEntry '20261213-150001-cd34' 'builder'
    CheckTry 'adopt: a run no entry names gets a direct entry marked adopted, with a running attempt' { $j = Read-Entry $r3['id']; $j.adopted -eq $true -and $j.placement.kind -eq 'direct' -and @($j.attempts)[0].runId -eq '20261213-150001-cd34' -and $j.state -eq 'running' }
    CheckTry 'adopt (Low 4): the entry keeps the worktree key the leases name (worktreeKey) when it is given, none when it is not (read as empty)' {
        $k1 = New-JournalEntry @{ Class = 'test'; Command = @('x'); Worktree = 'leaf'; WorktreeKey = 'leaf-1a2b3c' }; $k2 = New-JournalEntry @{ Class = 'test'; Command = @('x'); Worktree = 'leaf' }
        $e1 = Read-Entry $k1['id']; $e2 = Read-Entry $k2['id']
        $e1.worktreeKey -eq 'leaf-1a2b3c' -and $e1.worktree -eq 'leaf' -and -not $e2.PSObject.Properties['worktreeKey']
    }
    # Low 1: the check of the owner and the write that takes the entry are one step. The second attacher arrives between the first's read and write (the hook below stands for it):
    # it finds the lock held and gets nothing; without the lock it would find the owner gone as well and take the entry too.
    Reset-Journal
    Write-TestEntry 'race-me' 'running' 0 ($nowMs - 60000) $deadOwner
    $txtR = [IO.File]::ReadAllText((Join-Path (Get-JournalDir) 'race-me.json')).Replace('"outcome":"running"', '"outcome":"running","runId":"20261213-150000-ce11"')
    [IO.File]::WriteAllText((Join-Path (Get-JournalDir) 'race-me.json'), $txtR, $utf8)
    $realAlive2 = ${function:Test-JournalOwnerAlive}
    $script:inner = 'not called'
    function Test-JournalOwnerAlive($owner, [int]$slackMs = 5000) {
        if ($owner -and [int]$owner.pid -eq [int]$deadOwner.pid -and $script:inner -eq 'not called') { $script:inner = Resume-JournalEntry '20261213-150000-ce11' 'builder' 200; return $false }
        & $realAlive2 $owner $slackMs
    }
    $outer = Resume-JournalEntry '20261213-150000-ce11' 'builder'
    Set-Item Function:\Test-JournalOwnerAlive $realAlive2
    CheckTry 'adopt (Low 1): two attachers of one run: the one that is in the middle of its read-then-write keeps the entry, the other (in the gap) gets nothing; one owner, no second entry' {
        $outer -and $outer['id'] -eq 'race-me' -and $null -eq $script:inner -and (Read-Entry 'race-me').owner.pid -eq $PID -and @(Get-ChildItem (Get-JournalDir) -Filter '*.json').Count -eq 1
    }
    CheckTry 'adopt (Low 1): the lock is bounded: held by another for the whole wait, the resume gives $null (no entry) after the wait, never for ever, and frees nothing it does not own' {
        $lockF = New-Object IO.FileStream (Join-Path (Get-JournalDir) 'resume.lock'), 'OpenOrCreate', 'ReadWrite', 'None'
        try { $sw = [Diagnostics.Stopwatch]::StartNew(); $x = Resume-JournalEntry '20261213-150002-ee22' 'builder' 300; $took = $sw.ElapsedMilliseconds } finally { $lockF.Dispose() }
        $null -eq $x -and $took -ge 250 -and $took -lt 5000 -and @(Get-ChildItem (Get-JournalDir) -Filter '*.json').Count -eq 1
    }

    # ---- the outcome of a group (gate.ps1) comes from its children ----
    Reset-Journal
    function Write-Child([string]$id, [string]$parent, [string]$state, [string]$outcome, $exit) {
        $k = [ordered]@{ schema = 'job-journal/1'; id = $id; parent = $parent; kind = 'test'; state = $state; outcome = $outcome; exit = $exit; times = [ordered]@{ requested = 1; started = 1; ended = 2 }; attempts = @(); updated = 2 }
        [IO.File]::WriteAllText((Join-Path (Get-JournalDir) "$id.json"), (ConvertTo-Json $k -Depth 4 -Compress), $utf8)
    }
    Write-Child 'k1' 'grp-1' 'failed' 'limit' 124; Write-Child 'k2' 'grp-1' 'done' 'ok' 0; Write-Child 'k3' 'grp-2' 'failed' 'infra' 3; Write-Child 'k4' 'grp-2' 'failed' 'failed' 1
    Write-Child 'k5' 'grp-3' 'running' $null $null; Write-Child 'k6' 'grp-4' 'failed' 'failed' 3
    Check 'group outcome: exit 0 is ok; else the outcome of the child with that exit code (a limit stays a limit, not "failed")' ((Get-JournalGroupOutcome 'grp-1' 0) -eq 'ok' -and (Get-JournalGroupOutcome 'grp-1' 124) -eq 'limit')
    Check 'group outcome: of two failed children the one whose exit is the gate''s decides; exit 3 of a command that failed itself is `failed`, not `infra`' ((Get-JournalGroupOutcome 'grp-2' 3) -eq 'infra' -and (Get-JournalGroupOutcome 'grp-2' 1) -eq 'failed' -and (Get-JournalGroupOutcome 'grp-4' 3) -eq 'failed')
    Check 'group outcome: no finished child (running, or none at all) is `failed`, whatever the code' ((Get-JournalGroupOutcome 'grp-3' 3) -eq 'failed' -and (Get-JournalGroupOutcome 'grp-none' 3) -eq 'failed')

    # ---- a journal that fails never fails, blocks or slows a dispatched job (the hooks of Invoke-JobQueue, in this process, a fake machine) ----
    $origTicketId = ${function:New-TicketId}
    $mini = [pscustomobject]@{ Name = 'mini'; Slots = 1; Transport = 'fake'; Os = 'macos' }
    function Invoke-TestJob([string]$ticketId, $rk, [int]$code, [string]$expect = '') {
        $jd = Join-Path $td ('jobs-' + [Guid]::NewGuid().ToString('N'))
        ${function:New-TicketId} = [scriptblock]::Create("'$ticketId'")
        $ctx = @{ Dir = $jd; Worktree = 'jt'; Class = 'build'; Command = @('cargo', 'test', '-p', 'core'); Machines = @($mini); Ranking = $rk; Toolchain = 'R'
            Now = { Get-Date }; Probe = { param($m) [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 32; CpuPct = 5; Busy = 'none'; Ac = 'yes'; Runners = ''; Heavy = ''; Host = 'mini' } }
            Attempt = { param($m, $cmd, $ticket, $rid) @{ Code = $code; Abandoned = $false } }.GetNewClosure()
            Say = { param($t) }; PollMs = 20; Group = ''; Only = ''; IdleMs = 30000; Journal = $true; Parent = ''; Pinned = @(); Project = 'app'; Expect = $expect }
        $script:JournalWarned = $false; $script:JournalOff = $false; $script:JournalFailStreak = 0
        $script:JournalSaves.Clear()
        $res = @(& { Invoke-JobQueue $ctx } 6>&1)
        # mq job returns `Invoke-JobQueue $ctx` as its exit code: the output of the queue must be that one [int] and nothing else (the host lines are information records)
        $out = @($res | Where-Object { $_ -isnot [Management.Automation.InformationRecord] })
        [pscustomobject]@{ Code = @($res | Where-Object { $_ -is [int] })[-1]; OneInt = ($out.Count -eq 1 -and $out[0] -is [int]); Saves = @($script:JournalSaves.ToArray()); Warnings = @($res | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { "$_" } | Where-Object { $_ -like '*journal:*' }) }
    }
    # every journal save counted, deterministic where a wall-clock margin flakes: Write-AtomicText of a path in the journal folder, with the tries it was given
    $script:JournalSaves = New-Object Collections.ArrayList
    $realAtomic = ${function:Write-AtomicText}
    function Write-AtomicText([string]$path, [string]$text, [int]$tries = 80) {
        if ($path -like "$(Get-JournalDir)*") { [void]$script:JournalSaves.Add($tries) }
        & $realAtomic $path $text $tries
    }
    try {
        Reset-Journal
        $okRun = Invoke-TestJob 'ok-ticket-1' $ranking 7
        $okEntry = Read-Entry 'ok-ticket-1'
        Check 'dispatch: with a working journal the fake job ends with its own exit code, no warning, and its entry is failed with one attempt' ($okRun.Code -eq 7 -and $okRun.Warnings.Count -eq 0 -and $okEntry.state -eq 'failed' -and $okEntry.exit -eq 7 -and @($okEntry.attempts).Count -eq 1)
        Check 'dispatch: Invoke-JobQueue outputs exactly one [int] (mq job takes it as its exit code), with a working journal' $okRun.OneInt
        # -FailFirst (ctx Expect = 'fail'): the entry says `expect: "fail"` next to the unchanged outcome; no Expect writes no field
        CheckTry 'fail-first: an entry made without Expect has no `expect` field (the ok run above)' { $null -eq $okEntry.PSObject.Properties['expect'] }
        Reset-Journal
        [void](Invoke-TestJob 'ff-ticket-1' $ranking 1 'fail')
        $ffEntry = Read-Entry 'ff-ticket-1'
        CheckTry 'fail-first: a job with Expect fail writes `expect: "fail"`, and its outcome stays failed (no new outcome value)' { $ffEntry.expect -eq 'fail' -and $ffEntry.outcome -eq 'failed' -and $ffEntry.state -eq 'failed' -and $ffEntry.exit -eq 1 -and $ffEntry.schema -eq 'job-journal/1' }
        Reset-Journal
        [void](Invoke-TestJob 'ff-ticket-2' $ranking 1 '')
        CheckTry 'fail-first: a job with an empty Expect writes no field' { $null -eq (Read-Entry 'ff-ticket-2').PSObject.Properties['expect'] }
        Reset-Journal
        # M2 (round 3): the cause of a job that ends with no attempt running (waited too long, no machine can take it, the queue state cannot be written, an error escaped) is the entry's own `reason`
        CheckTry 'M2: Complete-JournalEntry with no attempt keeps the reason on the entry (200 characters at most); a job with an attempt has it on the entry and on the attempt; no reason, no field' {
            $e = New-JournalEntry @{ Id = 'm2-a'; Class = 'x'; Command = @('x') }; Save-JournalEntry $e
            Complete-JournalEntry $e 3 'infra' ('waited 21600 s without a turn (limit 21600 s): builder: cpu 40 % on the empty machine ' + ('x' * 300))
            $e2 = New-JournalEntry @{ Id = 'm2-b'; Class = 'x'; Command = @('x') }; Save-JournalEntry $e2; Add-JournalAttempt $e2 'builder'; Complete-JournalEntry $e2 124 'limit' 'time limit 300 s'
            $e3 = New-JournalEntry @{ Id = 'm2-c'; Class = 'x'; Command = @('x') }; Save-JournalEntry $e3; Complete-JournalEntry $e3 0 'ok'
            $a = Read-Entry 'm2-a'; $b = Read-Entry 'm2-b'; $c = Read-Entry 'm2-c'
            @($a.attempts).Count -eq 0 -and $a.outcome -eq 'infra' -and $a.reason -like 'waited 21600 s without a turn*' -and $a.reason.Length -le 200 -and $b.reason -eq 'time limit 300 s' -and $b.attempts[0].reason -eq 'time limit 300 s' -and $null -eq $c.PSObject.Properties['reason'] }
        CheckTry 'M2: Invoke-JobQueue with the real journal, the only slot taken and a 2 s max wait: exit 3, the entry has no attempt and its reason starts with "waited" and names the machine''s reason' {
            $jd = Join-Path $td 'jobs-m2'; Initialize-JobsDir $jd
            $hold = Open-Lease $jd 'mini' 1 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); admitted = [DateTime]::UtcNow.Ticks; class = 'x'; worktree = 'other'; memGb = 1; threads = 1; exclusive = $false })
            ${function:New-TicketId} = [scriptblock]::Create("'m2-ticket'")
            try {
                $ctx = @{ Dir = $jd; Worktree = 'jt'; Class = 'build'; Command = @('cargo', 'test'); Machines = @($mini); Ranking = $ranking; Toolchain = 'R'; MaxWaitSeconds = 2
                    Now = { Get-Date }; Probe = { param($m) [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 32; CpuPct = 5; Busy = 'none'; Ac = 'yes'; Runners = ''; Heavy = ''; Host = 'mini' } }
                    Attempt = { param($m, $cmd, $ticket, $rid) @{ Code = 0; Abandoned = $false } }
                    Say = { param($t) }; PollMs = 50; Group = ''; Only = ''; IdleMs = 30000; Journal = $true; Parent = ''; Pinned = @(); Project = 'app' }
                $script:JournalWarned = $false; $script:JournalOff = $false; $script:JournalFailStreak = 0
                $code = @(& { Invoke-JobQueue $ctx } 6>&1 | Where-Object { $_ -is [int] })[-1]
            } finally { ${function:New-TicketId} = $origTicketId; Close-Lease $hold }
            $m2 = Read-Entry 'm2-ticket'
            $code -eq 3 -and $m2.outcome -eq 'infra' -and @($m2.attempts).Count -eq 0 -and $m2.reason -like 'waited * s without a turn (limit 2 s)*' }
        # N1 (round 4): Ctrl+C (a PipelineStoppedException out of the loop) ends the entry `stopped` with the reason `interrupted`, not an empty reason; a throw keeps its own message
        # (a real stop: the loop runs in a runspace of its own, its attempt sleeps, and PowerShell.Stop() ends the pipeline as Ctrl+C does)
        CheckTry 'N1: the pipeline stopped under a running attempt (Ctrl+C) ends the entry stopped with the reason "interrupted", not an empty one' {
            $jd = Join-Path $td 'jobs-n1'; Initialize-JobsDir $jd; $marker = Join-Path $td 'n1-attempt.marker'
            $body = @'
param($repo, $jd, $mini, $ranking, $marker)
$ErrorActionPreference = 'Stop'
foreach ($f in 'config', 'machines', 'remote-lib', 'job-lib', 'job-queue', 'job-journal') { . (Join-Path $repo "lib\$f.ps1") }
$script:JournalWho = 'job'
function New-TicketId { 'n1-stop' }
$ctx = @{ Dir = $jd; Worktree = 'jt'; Class = 'build'; Command = @('cargo', 'test'); Machines = @($mini); Ranking = $ranking; Toolchain = 'R'; MaxWaitSeconds = 60
    Now = { Get-Date }; Probe = { param($m) [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 32; CpuPct = 5; Busy = 'none'; Ac = 'yes'; Runners = ''; Heavy = ''; Host = 'mini' } }
    Attempt = { param($m, $cmd, $ticket, $rid) [IO.File]::WriteAllText($marker, 'in the attempt'); Start-Sleep -Seconds 120; @{ Code = 0; Abandoned = $false } }
    Say = { param($t) }; PollMs = 50; Group = ''; Only = ''; IdleMs = 30000; Journal = $true; Parent = ''; Pinned = @(); Project = 'app' }
Invoke-JobQueue $ctx
'@
            $rs = [runspacefactory]::CreateRunspace(); $rs.Open(); $ps = [powershell]::Create(); $ps.Runspace = $rs
            try {
                [void]$ps.AddScript($body).AddArgument($repo).AddArgument($jd).AddArgument($mini).AddArgument($ranking).AddArgument($marker)
                $async = $ps.BeginInvoke()
                $sw = [Diagnostics.Stopwatch]::StartNew(); while (-not (Test-Path -LiteralPath $marker) -and $sw.Elapsed.TotalSeconds -lt 60 -and -not $async.IsCompleted) { Start-Sleep -Milliseconds 50 }
                $inAttempt = Test-Path -LiteralPath $marker
                $ps.Stop()
            } finally { $ps.Dispose(); $rs.Dispose() }
            $e = Read-Entry 'n1-stop'
            $inAttempt -and $e.state -eq 'stopped' -and $e.outcome -eq 'stopped' -and $e.reason -eq 'interrupted' }
        Reset-Journal
        # (2) a placement that Get-PlacementReason cannot work out (it throws: replaced here; a Run that is no number no longer does, the table reads it as the default): the job still runs
        Reset-Journal
        $origPlace = ${function:Get-PlacementReason}
        ${function:Get-PlacementReason} = { throw 'cannot sort the class table' }
        try { $badRun = Invoke-TestJob 'bad-ticket-1' $ranking 5 } finally { ${function:Get-PlacementReason} = $origPlace }
        $badEntry = Read-Entry 'bad-ticket-1'
        Check 'dispatch: a journal hook that throws (the placement cannot be worked out) leaves the job its own exit code and one `job: journal:` line' ($badRun.Code -eq 5 -and $badRun.Warnings.Count -eq 1 -and $badRun.Warnings[0] -like 'job: journal: *')
        Check 'dispatch: ... and the entry still has its attempt and its end (no placement)' ($badEntry.state -eq 'failed' -and $badEntry.exit -eq 5 -and @($badEntry.attempts).Count -eq 1 -and $null -eq $badEntry.placement)
        # (4a) the journal cannot be written at all: MQ_JOURNAL_DIR is a file
        $fileDir = Join-Path $td 'journal-is-a-file'; [IO.File]::WriteAllText($fileDir, 'x', $utf8)
        $env:MQ_JOURNAL_DIR = $fileDir
        $fileRun = Invoke-TestJob 'file-ticket-1' $ranking 9
        Check "dispatch: a journal folder that is a file (a lasting error): the job ends with its own exit code and one warning, and the journal is off after the first save ($($fileRun.Saves.Count) save)" ($fileRun.Code -eq 9 -and $fileRun.OneInt -and $fileRun.Warnings.Count -eq 1 -and $fileRun.Saves.Count -eq 1)
        # (3) the entry file is held open for the whole job (FileShare.Read: nobody may replace it): each save fails after its own 200 ms; the 3rd one in a row switches the journal off
        $heldDir = Join-Path $td 'journal-held'; New-Item -ItemType Directory -Force $heldDir | Out-Null
        $env:MQ_JOURNAL_DIR = $heldDir
        [IO.File]::WriteAllText((Join-Path $heldDir 'held-ticket-1.json'), '{"schema":"job-journal/1","id":"held-ticket-1","state":"queued"}', $utf8)
        $hold = New-Object IO.FileStream (Join-Path $heldDir 'held-ticket-1.json'), 'Open', 'Read', 'Read'
        try { $heldRun = Invoke-TestJob 'held-ticket-1' $ranking 3 } finally { $hold.Dispose() }
        Check "dispatch: an entry file held for the whole job costs it 3 saves of 8 tries (the queued, placement and attempt saves), then nothing: its own exit code, one warning, no temp file left ($($heldRun.Saves -join ','))" ($heldRun.Code -eq 3 -and $heldRun.OneInt -and $heldRun.Warnings.Count -eq 1 -and $heldRun.Saves.Count -eq 3 -and @($heldRun.Saves | Where-Object { $_ -ne $script:JournalSaveTries }).Count -eq 0 -and @(Get-ChildItem $heldDir -Filter '*.tmp').Count -eq 0)
        # (3b) a brief lock: the entry file is held for the queued and the placement save only, then let go before the attempt is journaled. Each save writes the whole entry,
        # so the entry still ends `failed` with the job's exit code and its one attempt, and the journal never switched off.
        $briefDir = Join-Path $td 'journal-brief'; New-Item -ItemType Directory -Force $briefDir | Out-Null
        $env:MQ_JOURNAL_DIR = $briefDir
        [IO.File]::WriteAllText((Join-Path $briefDir 'brief-ticket-1.json'), '{"schema":"job-journal/1","id":"brief-ticket-1","state":"queued"}', $utf8)
        $script:briefHold = New-Object IO.FileStream (Join-Path $briefDir 'brief-ticket-1.json'), 'Open', 'Read', 'Read'
        $realAdd = ${function:Add-JournalAttempt}
        function Add-JournalAttempt { if ($script:briefHold) { $script:briefHold.Dispose(); $script:briefHold = $null }; & $realAdd @args }      # the lock ends where the attempt is journaled (before the fake machine runs it)
        try { $briefRun = Invoke-TestJob 'brief-ticket-1' $ranking 4 } finally { if ($script:briefHold) { $script:briefHold.Dispose() }; Set-Item Function:\Add-JournalAttempt $realAdd }
        $briefEntry = Read-Entry 'brief-ticket-1'
        Check "dispatch: a brief lock on the entry file (2 failed saves, then free) does not switch the journal off: the entry ends failed with exit 4 and one attempt, one warning ($($briefRun.Saves.Count) saves)" ($briefRun.Code -eq 4 -and $briefRun.OneInt -and $briefRun.Warnings.Count -eq 1 -and $briefEntry.state -eq 'failed' -and $briefEntry.outcome -eq 'failed' -and $briefEntry.exit -eq 4 -and @($briefEntry.attempts).Count -eq 1 -and @($briefEntry.attempts)[0].outcome -eq 'failed' -and $null -ne $briefEntry.placement -and -not $script:JournalOff -and @(Get-ChildItem $briefDir -Filter '*.tmp').Count -eq 0)
    } finally {
        ${function:New-TicketId} = $origTicketId
        Set-Item Function:\Write-AtomicText $realAtomic
        $env:MQ_JOURNAL_DIR = Join-Path $td 'journal'; $script:JournalWarned = $false; $script:JournalOff = $false
    }

    # ---- 4 processes save at once: no torn file, every file parses ----
    Reset-Journal
    $writer = Join-Path $td 'writer.ps1'
    [IO.File]::WriteAllText($writer, @'
param([string]$Scripts, [string]$Name, [int]$Count)
$ErrorActionPreference = 'Stop'
. (Join-Path $Scripts 'lib\config.ps1'); . (Join-Path $Scripts 'lib\machines.ps1'); . (Join-Path $Scripts 'lib\job-lib.ps1'); . (Join-Path $Scripts 'lib\job-queue.ps1'); . (Join-Path $Scripts 'lib\job-journal.ps1')
for ($i = 0; $i -lt $Count; $i++) {
    $e = New-JournalEntry @{ Id = ('w{0}-{1:000}-{2}' -f $Name, $i, $PID); Class = 'compile'; Command = @('cargo', 'test', '-p', 'core'); Project = 'p'; Worktree = 'w' }
    Set-JournalWait $e @{ position = 1; of = 2; machines = @([ordered]@{ machine = 'builder'; why = 'busy flag' }) }
    Add-JournalAttempt $e 'builder' ('20261213-1400{0:00}-{1:x4}' -f ($i % 60), $PID) '' @('20261213-140000-abcd')
    Close-JournalAttempt $e 'ok' 0
    Complete-JournalEntry $e 0 'ok'
}
Write-Host "writer $Name done"
'@, $utf8)
    $procs = @(1..4 | ForEach-Object { $w = Start-Hidden @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $writer, '-Scripts', $repo, '-Name', "$_", '-Count', '35') @{ MQ_JOURNAL_DIR = (Get-JournalDir) }; [void]$started.Add($w.P); $w })
    $reads = 0; $skipped = 0; $torn = 0
    $deadline = (Get-Date).AddSeconds(300)
    while (@($procs | Where-Object { -not $_.P.HasExited }).Count -gt 0 -and (Get-Date) -lt $deadline) {
        foreach ($fi in @(Get-ChildItem (Get-JournalDir) -Filter '*.json' -ErrorAction SilentlyContinue)) {
            try { $txt = [IO.File]::ReadAllText($fi.FullName) } catch { $skipped++; continue }      # held for a moment by a swap: a reader skips it for this poll
            $reads++
            try { $j = $txt | ConvertFrom-Json; if ($j.schema -ne 'job-journal/1') { $torn++ } } catch { $torn++ }
        }
    }
    foreach ($w in $procs) { [void]$w.P.WaitForExit(30000) }
    Check "concurrent: all 4 writers ended with exit 0 and no journal warning (read $reads files while they wrote, $skipped skipped)" (@($procs | Where-Object { $_.P.ExitCode -ne 0 -or $_.Out.Result -notmatch 'done' -or ($_.Out.Result + $_.Err.Result) -match 'journal:' }).Count -eq 0)
    foreach ($w in $procs) { if ($w.P.ExitCode -ne 0 -or $w.Out.Result -notmatch 'done' -or ($w.Out.Result + $w.Err.Result) -match 'journal:') { Write-Host "     writer exit $($w.P.ExitCode): $(($w.Out.Result + $w.Err.Result).Trim())" } }
    Check "concurrent: no torn file was ever read ($torn)" ($torn -eq 0 -and $reads -gt 0)
    Check 'concurrent: no temp file is left' (@(Get-ChildItem (Get-JournalDir) -Filter '*.tmp').Count -eq 0)
    Invoke-JournalPrune
    $files = @(Get-ChildItem (Get-JournalDir) -Filter '*.json')
    Check "concurrent: 140 entries pruned (by the writers and a last prune) to the newest 100, every file parses ($($files.Count))" ($files.Count -eq 100 -and @($files | Where-Object { -not (Read-JsonFile $_.FullName) }).Count -eq 0)

    # ---- -History on the shared fixture ----
    $fix = Join-Path $PSScriptRoot 'fixtures\journal-100'
    # The fixture is shared with the machine monitor repo (test\fixtures\journal-100): both pin the same hash over every *.json (entries and
    # expected.json, READMEs excluded), files in ordinal name order, each as its name, NUL, its text with LF line endings, NUL.
    $FIXTURE_SHA256 = '0eb861bd4387bbb39f2f2608985cdae4552a604511d40f2cf351f1913c99e113'
    $fnames = @(Get-ChildItem $fix -Filter '*.json' | ForEach-Object { $_.Name }); [Array]::Sort($fnames, [StringComparer]::Ordinal)
    $hs = New-Object IO.MemoryStream
    foreach ($n in $fnames) { foreach ($s in $n, ([IO.File]::ReadAllText((Join-Path $fix $n), $utf8) -replace "`r`n", "`n")) { $b = $utf8.GetBytes($s); $hs.Write($b, 0, $b.Length); $hs.WriteByte(0) } }
    $fixHash = (([Security.Cryptography.SHA256]::Create().ComputeHash($hs.ToArray()) | ForEach-Object { $_.ToString('x2') }) -join '')
    Check 'fixture: pinned by SHA-256 (the monitor repo pins the same one)' ($fixHash -eq $FIXTURE_SHA256)
    if ($fixHash -ne $FIXTURE_SHA256) { Write-Host "     fixture changed: update the other repo and the constant (now $fixHash)" }
    $expected = Get-Content (Join-Path $fix 'expected.json') -Raw | ConvertFrom-Json
    $entries = @(Read-JournalEntries $fix)
    Check 'fixture: 103 entries (100 finished, 3 live), expected.json is not read as one' ($entries.Count -eq 103 -and @($entries | Where-Object { Test-JournalLive $_ }).Count -eq 3)
    $split = Get-JournalSplit (Select-JournalWindow $entries 100)
    $actualFlat = @(Get-Flat ($split | ConvertTo-Json -Depth 8 | ConvertFrom-Json)) | Sort-Object
    $expectFlat = @(Get-Flat $expected) | Sort-Object
    $diff = @(Compare-Object $actualFlat $expectFlat)
    Check "fixture: the counts equal expected.json, number for number ($($expectFlat.Count) values)" ($diff.Count -eq 0)
    if ($diff.Count) { $diff | Select-Object -First 12 | ForEach-Object { Write-Host "     $($_.SideIndicator) $($_.InputObject)" } }
    Check 'fixture: the spot values (gates 4, builder 44 jobs, compile 30 of 39 on mini, the median wait of gate 3 s)' ($split.window.groups -eq 4 -and $split.machines['builder'].jobs -eq 44 -and $split.classes['compile'].ranThere -eq 30 -and $split.classes['compile'].total -eq 39 -and $split.classes['gate'].medianWaitMs -eq 3000 -and $split.window.waiting -eq 1 -and $split.window.nowhere.jobs -eq 3 -and $split.window.nowhere.infra -eq 3 -and $split.classes['heavy-test'].nowhere -eq 2)
    # L3: a job placed by the desktop split (placement.kind `split`) is counted on its own: a `splits` number per machine and class, and a `split` column in the text.
    # The key exists only once one was counted (the pinned shared fixture has none, so its expected.json stays as it is).
    $mkSplit = { param($id, $kind) [pscustomobject]@{ schema = 'job-journal/1'; id = $id; kind = 'job'; class = 'test'; state = 'done'; outcome = 'ok'; exit = 0; updated = 1; placement = [pscustomobject]@{ kind = $kind; preferred = 'builder' }; times = [pscustomobject]@{ requested = 0; started = 1; ended = 5000 }; attempts = @([pscustomobject]@{ machine = 'desktop'; started = 1000; ended = 5000; outcome = 'ok' }) } }
    $spWin = @((& $mkSplit 's1' 'split'), (& $mkSplit 's2' 'split'), (& $mkSplit 's3' 'fallback'))
    $spl = Get-JournalSplit $spWin
    $splText = (Format-JournalSplit $spl) -join "`n"
    Check 'history: split placements are counted per machine and class (splits), beside the fallbacks, and shown in a `split` column; the shared fixture has no splits key' ($spl.machines['desktop'].splits -eq 2 -and $spl.machines['desktop'].fallbacks -eq 1 -and $spl.classes['test'].splits -eq 2 -and $spl.classes['test'].fallbacks -eq 1 -and $splText -match '(?m)^machine\s+jobs\s+busy\s+fallback\s+split\s+-Local' -and $splText -match '(?m)^desktop\s+3\s+\d+ s\s+1\s+2\s+0\s' -and -not $split.machines['builder'].Contains('splits') -and -not $split.classes['gate'].Contains('splits'))
    # a live job between two attempts (its last attempt ended) is on no machine: waiting, not on the machine it just left
    $between = @($entries | Where-Object { Test-JournalLive $_ } | Where-Object { (Get-JournalRanOn $_) -eq 'builder' })[0] | ConvertTo-Json -Depth 8 | ConvertFrom-Json
    $between.attempts[-1].outcome = 'infra'; $between.attempts[-1].ended = $between.attempts[-1].started + 1000
    Check 'live job: on its running attempt''s machine; with no running attempt (between two attempts) on none, counted as waiting' ((Get-JournalRanOn $between) -eq '' -and (@($entries | Where-Object { Test-JournalLive $_ } | Where-Object { Get-JournalRanOn $_ }).Count -eq 2) -and (Get-JournalSplit (Select-JournalWindow (@($entries | Where-Object { $_.id -ne $between.id }) + $between) 100)).window.waiting -eq 2)
    $extra = Join-Path $td 'fixture-plus'; New-Item -ItemType Directory $extra | Out-Null
    Copy-Item (Join-Path $fix '*.json') $extra
    for ($i = 0; $i -lt 5; $i++) { $o = Get-Content (Get-ChildItem $fix -Filter '2026*.json' | Select-Object -First 1).FullName -Raw | ConvertFrom-Json; $o.id = "old-$i"; $o.times.ended = 1000 + $i; $o.attempts[0].machine = 'ghost'; [IO.File]::WriteAllText((Join-Path $extra "old-$i.json"), (ConvertTo-Json $o -Depth 8 -Compress), $utf8) }
    $more = @(Read-JournalEntries $extra)
    $split2 = Get-JournalSplit (Select-JournalWindow $more 100)
    Check 'window: entries older than the newest 100 finished are not counted (5 more, on a machine "ghost", change nothing)' ($more.Count -eq 108 -and -not $split2.machines.Contains('ghost') -and (@(Get-Flat ($split2 | ConvertTo-Json -Depth 8 | ConvertFrom-Json) | Sort-Object) -join "`n") -eq ($actualFlat -join "`n"))
    $sm = Get-JournalSplit (Select-JournalWindow $entries 100) 'builder'
    Check 'filter: -Machine builder keeps the jobs that ran there (44), only its row, and its share of each class' (@($sm.machines.Keys).Count -eq 1 -and $sm.machines['builder'].jobs -eq 44 -and $sm.classes['compile'].total -eq 7 -and $sm.window.groups -eq 0)
    $sc = Get-JournalSplit (Select-JournalWindow $entries 100) '' 'heavy-test'
    Check 'filter: -Class heavy-test keeps that class only (28 of 31 on its preferred machine)' (@($sc.classes.Keys).Count -eq 1 -and $sc.classes['heavy-test'].ranThere -eq 28 -and $sc.classes['heavy-test'].total -eq 31)
    $hist = Start-Hidden @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mq, 'job', '-History') @{ MQ_JOURNAL_DIR = $fix }
    [void]$started.Add($hist.P); [void]$hist.P.WaitForExit(120000)
    $ho = $hist.Out.Result
    Check 'mq job -History: prints the window, one row per machine and per class, "28 of 31"' ($hist.P.ExitCode -eq 0 -and $ho -match 'the last 100 finished jobs \+ 3 live, 4 gate\(s\)' -and $ho -match '(?m)^builder\s+44\s' -and $ho -match '(?m)^heavy-test\s+builder\s+28 of 31\s+main 3' -and $ho -match '(?m)^compile\s+mini\s+30 of 39')
    $hist2 = Start-Hidden @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mq, 'job', '-History', '-Machine', 'mini', '-Class', 'compile') @{ MQ_JOURNAL_DIR = $fix }
    [void]$started.Add($hist2.P); [void]$hist2.P.WaitForExit(120000)
    Check 'mq job -History -Machine mini -Class compile: only that machine and class' ($hist2.P.ExitCode -eq 0 -and $hist2.Out.Result -match 'ran on mini, class compile' -and $hist2.Out.Result -notmatch '(?m)^builder\s' -and $hist2.Out.Result -match '(?m)^compile\s+mini\s+30 of 30')
    $empty = Join-Path $td 'empty-journal'
    $hist3 = Start-Hidden @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mq, 'job', '-History') @{ MQ_JOURNAL_DIR = $empty }
    [void]$started.Add($hist3.P); [void]$hist3.P.WaitForExit(120000)
    Check 'mq job -History: an empty journal says so' ($hist3.P.ExitCode -eq 0 -and $hist3.Out.Result -match 'no jobs recorded yet')

    # ---- dynamic jobs (dynamic-jobs.md section 5, check 10): placement.need, placement.room and attempts[].threads are optional fields of job-journal/1 ----
    Reset-Journal
    $dynMachine = [pscustomobject]@{ Name = 'builder'; MaxJobs = 4; Slots = 4; KeepFreeGb = '6'; MemGb = '32'; Threads = '16'; CargoBuildJobs = ''; TestThreads = '8'; Transport = 'fake'; Os = 'windows' }
    $script:dynNeed = $null
    $dynCtx = @{ Dir = (Join-Path $td 'jobs-dyn'); Worktree = 'dyn'; Class = 'test'; Command = @('cargo', 'test', '-p', 'core'); Machines = @($dynMachine); Ranking = $ranking; Toolchain = 'R'
        Now = { Get-Date }; Probe = { param($m) [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 28; CpuPct = 0; Busy = 'none'; Ac = 'yes'; Runners = ''; Heavy = ''; Host = 'builder' } }
        Attempt = { param($m, $cmd, $ticket, $rid, $need) $script:dynNeed = $need; @{ Code = 0; Abandoned = $false } }
        Say = { param($t) }; PollMs = 20; Group = ''; Only = ''; IdleMs = 30000; Journal = $true; Parent = ''; Pinned = @(); Project = 'app' }
    $script:JournalWarned = $false; $script:JournalOff = $false
    $dynCode = [int]@(Invoke-JobQueue $dynCtx)[-1]
    $dynFile = @(Get-ChildItem (Get-JournalDir) -Filter '*.json')
    $dynE = if ($dynFile.Count -eq 1) { Read-JsonFile $dynFile[0].FullName } else { $null }
    CheckTry 'journal need and room: a test job on a 16-thread, 32 GB builder records need 6 GB / 8 threads and the room before it (22 GB: the probe term, 16 threads, 0 of 4 jobs, 28 GB free)' {
        $dynCode -eq 0 -and $dynE.placement.need.memGb -eq 6 -and $dynE.placement.need.threads -eq 8 -and $dynE.placement.need.exclusive -eq $false -and
        $dynE.placement.room.memGb -eq 22 -and $dynE.placement.room.threads -eq 16 -and $dynE.placement.room.jobs -eq 0 -and $dynE.placement.room.cap -eq 4 -and $dynE.placement.room.memFreeGb -eq 28
    }
    CheckTry 'journal need and room: the attempt records its threads, the attempt hook got the need, and the schema is still job-journal/1' { @($dynE.attempts)[0].threads -eq 8 -and $script:dynNeed.Threads -eq 8 -and $dynE.schema -eq 'job-journal/1' }
    # the fixture with those optional fields on every entry: -History and the split are the same, number for number
    $fixPlus = Join-Path $td 'fixture-optional'; New-Item -ItemType Directory $fixPlus | Out-Null
    foreach ($ff in Get-ChildItem $fix -Filter '2026*.json') {
        $o = Get-Content $ff.FullName -Raw | ConvertFrom-Json
        if ($o.placement) { $o.placement | Add-Member need ([pscustomobject]@{ memGb = 6; threads = 8; exclusive = $false }) -Force; $o.placement | Add-Member room ([pscustomobject]@{ memGb = 18.5; threads = 16; jobs = 1; cap = 4; memFreeGb = 24.5 }) -Force }
        foreach ($at in @($o.attempts)) { $at | Add-Member threads 8 -Force }
        [IO.File]::WriteAllText((Join-Path $fixPlus $ff.Name), (ConvertTo-Json $o -Depth 8 -Compress), $utf8)
    }
    Copy-Item (Join-Path $fix 'expected.json') $fixPlus
    $plusEntries = @(Read-JournalEntries $fixPlus)
    CheckTry 'journal need and room: journal-100 with need, room and threads on its entries gives the same split as expected.json' {
        $plusEntries.Count -eq 103 -and @(Compare-Object @(Get-Flat ((Get-JournalSplit (Select-JournalWindow $plusEntries 100)) | ConvertTo-Json -Depth 8 | ConvertFrom-Json) | Sort-Object) $actualFlat).Count -eq 0
    }
    $histPlus = Start-Hidden @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mq, 'job', '-History') @{ MQ_JOURNAL_DIR = $fixPlus }
    [void]$started.Add($histPlus.P); [void]$histPlus.P.WaitForExit(120000)
    Check 'journal need and room: mq job -History prints the same table with the optional fields as without' ($histPlus.P.ExitCode -eq 0 -and $histPlus.Out.Result -eq $ho)

    # ---- D2 (dynamic-jobs.md section 9): attempts[].peakMemMb, and `mq job -History -Needs` ----
    Reset-Journal
    $pk1 = New-JournalEntry @{ Class = 'test'; Command = @('cargo', 'test') }; Save-JournalEntry $pk1
    Add-JournalAttempt $pk1 'builder' '20261213-160000-aaaa' '' @('20261213-160000-aaaa')
    Close-JournalAttempt $pk1 'infra' 3 'push failed' 99
    Add-JournalAttempt $pk1 'builder' '20261213-160001-bbbb' '' @('20261213-160001-bbbb')
    Complete-JournalEntry $pk1 0 'ok' '' 4321
    $pk2 = New-JournalEntry @{ Class = 'test'; Command = @('cargo', 'test') }; Save-JournalEntry $pk2
    Add-JournalAttempt $pk2 'builder' '20261213-160002-cccc' '' @('20261213-160002-cccc')
    Complete-JournalEntry $pk2 0 'ok'
    CheckTry 'peak: an attempt closed with a peak records peakMemMb (MB); one without keeps no field; the schema is still job-journal/1' {
        $a1 = @((Read-Entry $pk1['id']).attempts); $a2 = @((Read-Entry $pk2['id']).attempts)
        $a1[0].peakMemMb -eq 99 -and $a1[1].peakMemMb -eq 4321 -and $null -eq $a2[0].PSObject.Properties['peakMemMb'] -and (Read-Entry $pk1['id']).schema -eq 'job-journal/1'
    }
    # L1: attempts[].peakCores, avgCores and cpuSec (the runner's usage line): optional, only when measured (above 0), rounded to 2 decimals, the schema unchanged
    Reset-Journal
    $uc1 = New-JournalEntry @{ Class = 'test'; Command = @('cargo', 'test') }; Save-JournalEntry $uc1
    Add-JournalAttempt $uc1 'builder' '20261214-100000-aaaa' '' @('20261214-100000-aaaa')
    Close-JournalAttempt $uc1 'infra' 3 'push failed' 0 @{ PeakCores = 0; AvgCores = 0; CpuSec = 0 }
    Add-JournalAttempt $uc1 'builder' '20261214-100001-bbbb' '' @('20261214-100001-bbbb')
    Complete-JournalEntry $uc1 0 'ok' '' 1251 @{ PeakCores = 1.4567; AvgCores = 0.9333; CpuSec = 171.234 }
    $uc2 = New-JournalEntry @{ Class = 'test'; Command = @('cargo', 'test') }; Save-JournalEntry $uc2
    Add-JournalAttempt $uc2 'builder' '20261214-100002-cccc' '' @('20261214-100002-cccc')
    Complete-JournalEntry $uc2 0 'ok' '' 500 @{ PeakCores = 'junk'; AvgCores = -1; CpuSec = 2.5 }
    $uc3 = New-JournalEntry @{ Class = 'test'; Command = @('cargo', 'test') }; Save-JournalEntry $uc3
    Add-JournalAttempt $uc3 'builder' '20261214-100003-dddd' '' @('20261214-100003-dddd')
    Complete-JournalEntry $uc3 0 'ok' '' 500
    CheckTry 'usage fields: measured figures are fields of the attempt (rounded to 2 decimals), zero ones are absent, the schema is still job-journal/1' {
        $a1 = @((Read-Entry $uc1['id']).attempts)
        $a1[1].peakCores -eq 1.46 -and $a1[1].avgCores -eq 0.93 -and $a1[1].cpuSec -eq 171.23 -and $a1[1].peakMemMb -eq 1251 -and
            $null -eq $a1[0].PSObject.Properties['peakCores'] -and $null -eq $a1[0].PSObject.Properties['avgCores'] -and $null -eq $a1[0].PSObject.Properties['cpuSec'] -and (Read-Entry $uc1['id']).schema -eq 'job-journal/1'
    }
    CheckTry 'usage fields: a figure that is not a positive number leaves no field, the others stay; a close with no usage argument leaves none' {
        $a2 = @((Read-Entry $uc2['id']).attempts)[0]; $a3 = @((Read-Entry $uc3['id']).attempts)[0]
        $null -eq $a2.PSObject.Properties['peakCores'] -and $null -eq $a2.PSObject.Properties['avgCores'] -and $a2.cpuSec -eq 2.5 -and
            $null -eq $a3.PSObject.Properties['peakCores'] -and $null -eq $a3.PSObject.Properties['avgCores'] -and $null -eq $a3.PSObject.Properties['cpuSec']
    }
    # an entry file written by hand: one finished attempt per MB value of a class on a machine (kind test), plus noise the table must not count
    function Write-PeakEntry([string]$id, [string]$class, [string]$machine, $mb, [string]$outcome = 'ok', [string]$kind = 'test') {
        $att = [ordered]@{ n = 1; machine = $machine; started = 1000; ended = 2000; outcome = $outcome }
        if ($null -ne $mb) { $att['peakMemMb'] = $mb }
        $e = [ordered]@{ schema = 'job-journal/1'; id = $id; parent = $null; kind = $kind; label = 'x'; command = 'x'; class = $class; state = 'done'; wait = $null; placement = $null
            times = [ordered]@{ requested = 900; started = 1000; ended = 2000 }; attempts = @($att); exit = 0; outcome = 'ok'; updated = 2000 }
        [IO.File]::WriteAllText((Join-Path $needDir "$id.json"), (ConvertTo-Json $e -Depth 8 -Compress), $utf8)
    }
    $needDir = Join-Path $td 'needs-journal'; New-Item -ItemType Directory $needDir | Out-Null
    $n = 0
    foreach ($mb in 3000, 3500, 4000, 4200, 4500, 5000, 5200, 5800, 9100, 9400) { $n++; Write-PeakEntry ('w{0:00}' -f $n) 'test' 'builder' $mb }         # p90 = the 9th of 10 = 9100 MB = 8.9 GB over 6 GB: raise
    foreach ($mb in 1000, 1200, 1500, 1800, 2048) { $n++; Write-PeakEntry ('b{0:00}' -f $n) 'build' 'mini' $mb }                                          # p90 = 2.0 GB under 3 GB: ok
    Write-PeakEntry 'x-infra' 'test' 'builder' 50000 'infra'          # an infra attempt was cut short: not counted
    Write-PeakEntry 'x-nopeak' 'test' 'builder' $null                 # no peak measured (before D2): not counted
    Write-PeakEntry 'x-group' 'test' 'builder' 60000 'ok' 'group'     # a group entry is no job
    Write-PeakEntry 'x-ghost' 'portable' 'ghost' 2000                   # a machine the machines file does not know: no table value
    $rowsAll = @(Get-JournalPeakRows (Select-JournalWindow (@(Read-JournalEntries $needDir)) 100))
    $rWr = @($rowsAll | Where-Object { $_.Class -eq 'test' })[0]
    CheckTry 'needs rows: per class and machine: runs, p50, p90 (nearest rank) and max in GB; infra attempts, no-peak attempts and groups are not counted' {
        $rowsAll.Count -eq 3 -and $rWr.Runs -eq 10 -and [Math]::Abs($rWr.P90Gb - 9100 / 1024) -lt 1e-9 -and [Math]::Abs($rWr.MaxGb - 9400 / 1024) -lt 1e-9 -and [Math]::Abs($rWr.P50Gb - 4750 / 1024) -lt 1e-9
    }
    # the machines and the ranking of the needs table: builder (Windows, commit) and mini (macOS, rss), the class table of the fixture ranking
$needHome = Join-Path $td 'needs-home'
Write-TestFile (Join-Path $needHome 'machines\builder.psd1') "@{ Alias = 'builder'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 4; MemGb = 32; Threads = 16; KeepFreeGb = 6 }"
Write-TestFile (Join-Path $needHome 'machines\mini.psd1') "@{ Alias = 'mini'; Os = 'macos'; Root = '~/mq'; MemGb = 24; Threads = 8; KeepFreeGb = 2 }"
$needProject = Join-Path $td 'needs-project.psd1'; Write-TestFile $needProject "@{ Name = 'app'; Ranking = '$($rankingFile.Replace("'", "''"))' }"
$needEnv = @{ MQ_JOURNAL_DIR = $needDir; MQ_MACHINES = $needHome; MQ_PROJECT_CONFIG = $needProject; MQ_JOBS_DIR = (Join-Path $td 'jobs-needs') }
    $rankFile = $rankingFile; $rankBefore = (Get-FileHash $rankFile).Hash
    $hn = Start-Hidden @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mq, 'job', '-History', '-Needs') $needEnv
    [void]$started.Add($hn.P); [void]$hn.P.WaitForExit(120000)
    $no = $hn.Out.Result
    if ($no -notmatch '(?m)^build\s+mini\s+rss\s+5\s+1\.5\s+2\.0\s+2\.0\s+3\s+Classes\.build\.mini\.MemGb\s+ok\s*$') { Write-Host "     the table printed (exit $($hn.P.ExitCode)): $no $($hn.Err.Result)" }
    Check 'mq job -History -Needs: test on the builder: 10 runs, metric commit, max 9.2 GB over the table''s 6 GB (Needs.test.MemGb): "raise Needs.test.MemGb to 10 GB" (the suggestion follows the max, not the p90 of 8.9)' ($hn.P.ExitCode -eq 0 -and $no -match '(?m)^test\s+builder\s+commit\s+10\s+4\.6\s+8\.9\s+9\.2\s+6\s+Needs\.test\.MemGb\s+raise Needs\.test\.MemGb to 10 GB\s*$')
    Check 'mq job -History -Needs: build on the mini: metric rss, p90 2.0 GB under its 3 GB machine entry (Classes.build.mini.MemGb): ok; a machine the config does not know has no table value' ($no -match '(?m)^build\s+mini\s+rss\s+5\s+1\.5\s+2\.0\s+2\.0\s+3\s+Classes\.build\.mini\.MemGb\s+ok\s*$' -and $no -match '(?m)^portable\s+ghost\s+-\s+1\s.*-\s+-\s+machine not in the machines config: no table value\s*$')
    # the table value is the RAW one with its key: an override of the machine, a clamped class (more than the machine has), an Exclusive class (whole machine), a class with no entry
    $fxM = @{ mini = (& $mach 'mini' 'macos' @{ MemGb = 24; Threads = 8; KeepFreeGb = 2 }); builder = (& $mach 'builder' 'windows' @{ MemGb = 32; Threads = 16; KeepFreeGb = 6 }) }
    $fxRank = @{ Jobs = @{ Default = @{ MemGb = 6; Share = 0.5 } }; Free = @{ MinFreeMemGb = 8; KeepFreeGb = @{ macos = 2; windows = 6 } }
        Needs = @{ 'c-over' = @{ MemGb = 4 }; 'c-excl' = @{ Exclusive = $true; MemGb = 12 }; 'c-big' = @{ MemGb = 40 }; 'c-bare' = @{ Share = 0.5 } }
        Classes = @{ 'c-over' = @{ mini = @{ MemGb = 2 } }; 'c-excl' = @{}; 'c-big' = @{}; 'c-bare' = @{} } }
    $fxRows = @(
        [pscustomobject]@{ Class = 'c-over'; Machine = 'mini'; Runs = 5; P50Gb = 3.0; P90Gb = 4.6; MaxGb = 5.0 }
        [pscustomobject]@{ Class = 'c-over'; Machine = 'builder'; Runs = 5; P50Gb = 3.0; P90Gb = 4.5; MaxGb = 4.7 }
        [pscustomobject]@{ Class = 'c-excl'; Machine = 'mini'; Runs = 5; P50Gb = 9.0; P90Gb = 10.0; MaxGb = 11.0 }
        [pscustomobject]@{ Class = 'c-big'; Machine = 'mini'; Runs = 5; P50Gb = 9.0; P90Gb = 10.0; MaxGb = 11.0 }
        [pscustomobject]@{ Class = 'c-bare'; Machine = 'builder'; Runs = 5; P50Gb = 7.0; P90Gb = 8.2; MaxGb = 9.0 })
    $fxText = (Format-JournalNeeds $fxRows { param($c, $mn) Get-NeedTableEntry $c $fxM[$mn] $fxRank } '' '') -join "`n"
    CheckTry 'needs table: the machine override is printed with its key, the metric is rss on the mini and the suggestion names the key' {
        $fxText -match '(?m)^c-over\s+mini\s+rss\s+5\s+3\.0\s+4\.6\s+5\.0\s+2\s+Classes\.c-over\.mini\.MemGb\s+raise Classes\.c-over\.mini\.MemGb to 5 GB\s*$'
    }
    CheckTry 'needs table: the class entry on the builder (commit), under the 20 % margin: ok' { $fxText -match '(?m)^c-over\s+builder\s+commit\s+5\s+3\.0\s+4\.5\s+4\.7\s+4\s+Needs\.c-over\.MemGb\s+ok\s*$' }
    $maxRows = @([pscustomobject]@{ Class = 'c-over'; Machine = 'builder'; Runs = 5; P50Gb = 3.0; P90Gb = 4.5; MaxGb = 5.0 })      # p90 under the 20 % margin (4.8), max over it
    CheckTry 'needs table: the suggestion and its ok threshold use the max, not the p90 (p90 4.5 and max 5.0 over a 4 GB table: raise to 5 GB)' { ((Format-JournalNeeds $maxRows { param($c, $mn) Get-NeedTableEntry $c $fxM[$mn] $fxRank } '' '') -join "`n") -match '(?m)^c-over\s+builder\s+commit\s+5\s+3\.0\s+4\.5\s+5\.0\s+4\s+Needs\.c-over\.MemGb\s+raise Needs\.c-over\.MemGb to 5 GB\s*$' }
    CheckTry 'needs table: an Exclusive class prints "whole machine" and no value (not Get-JobNeed''s floor), and nothing to raise' { $fxText -match '(?m)^c-excl\s+mini\s+rss\s+5\s+9\.0\s+10\.0\s+11\.0\s+-\s+whole machine\s+whole machine: nothing to raise\s*$' }
    CheckTry 'needs table: a class bigger than the machine prints its raw value (40), not the clamped one, with its key' { $fxText -match '(?m)^c-big\s+mini\s+rss\s+5\s+9\.0\s+10\.0\s+11\.0\s+40\s+Needs\.c-big\.MemGb\s+ok\s*$' }
    CheckTry 'needs table: a class with no entry shows Jobs.Default.MemGb and is told to get a Needs entry of its own' { $fxText -match '(?m)^c-bare\s+builder\s+commit\s+5\s+7\.0\s+8\.2\s+9\.0\s+6\s+Jobs\.Default\.MemGb\s+give Needs\.c-bare MemGb 9 GB\s*$' }
    $hn4 = Start-Hidden @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mq, 'job', '-History', '-Needs') @{ MQ_JOURNAL_DIR = $needDir; MQ_MACHINES = (Join-Path $td 'no-such-machines'); MQ_PROJECT_CONFIG = $needProject; MQ_JOBS_DIR = (Join-Path $td 'jobs-needs') }
    [void]$started.Add($hn4.P); [void]$hn4.P.WaitForExit(120000)
    Check 'mq job -History -Needs: an unreadable machines config is said (a warning line), and the rows come without table values' ($hn4.P.ExitCode -eq 0 -and $hn4.Out.Result -match '(?m)^job: cannot read the config \(machines path .*not found' -and $hn4.Out.Result -match '(?m)^test\s+builder\s+-\s+10\s.*machine not in the machines config')
    Check 'mq job -History -Needs: it never writes the ranking file, and says so' ((Get-FileHash $rankFile).Hash -eq $rankBefore -and $no -match 'not changed: edit it by hand')
    $hn2 = Start-Hidden @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mq, 'job', '-History', '-Needs', '-Machine', 'mini', '-Class', 'build') $needEnv
    [void]$started.Add($hn2.P); [void]$hn2.P.WaitForExit(120000)
    Check 'mq job -History -Needs -Machine mini -Class build: only that row' ($hn2.P.ExitCode -eq 0 -and $hn2.Out.Result -match '(?m)^build\s+mini\s' -and $hn2.Out.Result -notmatch '(?m)^test\s')
    $hn3 = Start-Hidden @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mq, 'job', '-History', '-Needs') @{ MQ_JOURNAL_DIR = $fix; MQ_MACHINES = $needHome; MQ_PROJECT_CONFIG = $needProject; MQ_JOBS_DIR = (Join-Path $td 'jobs-needs') }
    [void]$started.Add($hn3.P); [void]$hn3.P.WaitForExit(120000)
    Check 'mq job -History -Needs: a journal with no measured peak (journal-100) says so' ($hn3.P.ExitCode -eq 0 -and $hn3.Out.Result -match 'no attempt with a measured peak yet')

    # ---- -FailFirst: `expect: "fail"` in the entry, and -History counts such runs apart ----
    # mq job itself, a fake dispatcher, -Local: two jobs that fail (one with the switch, one without) and one with the switch that passes
    $ffFake = Join-Path $td 'ff-fake'
    New-SelfTestRoot $ffFake @{}      # no worker: the dispatcher (a fake machine named desktop) is the only machine, and -Local says so
    $ffJournal = Join-Path $ffFake 'state\journal'
    $ffRuns = @()
    foreach ($r in @(@{ N = 'ffa'; Flag = @('-FailFirst'); Code = 1 }, @{ N = 'ffb'; Flag = @(); Code = 1 }, @{ N = 'ffc'; Flag = @('-FailFirst'); Code = 0 })) {
        $h = Start-Hidden (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mq, 'job', '-Fake', $ffFake, '-Poll', '150', '-Worktree', $r.N, '-Name', $r.N, '-Local') + $r.Flag + @('--', 'powershell.exe', '-NoProfile', '-Command', "exit $($r.Code)")) @{ MQ_JOURNAL_DIR = $ffJournal }
        [void]$started.Add($h.P); [void]$h.P.WaitForExit(120000)
        $ffRuns += [pscustomobject]@{ N = $r.N; Code = $h.P.ExitCode; Out = $h.Out.Result; Err = $h.Err.Result }
    }
    $ffEntries = @(Read-JournalEntries $ffJournal)
    if ($ffEntries.Count -ne 3) { foreach ($x in $ffRuns) { Write-Host "     $($x.N) exit $($x.Code): $($x.Out) $($x.Err)" } }
    $ffByWt = @{}; foreach ($x in $ffEntries) { $ffByWt[$x.worktree] = $x }
    Check "mq job -FailFirst: the entry of a failing run says expect fail, its outcome is still failed with the command's exit code ($(@($ffRuns | ForEach-Object { "$($_.N)=$($_.Code)" }) -join ' '))" ($ffEntries.Count -eq 3 -and $ffByWt['ffa'].expect -eq 'fail' -and $ffByWt['ffa'].outcome -eq 'failed' -and $ffByWt['ffa'].exit -eq 1 -and $ffRuns[0].Code -eq 1)
    Check 'mq job without -FailFirst: no `expect` field in the entry; -FailFirst on a run that passes keeps outcome ok' ($null -eq $ffByWt['ffb'].PSObject.Properties['expect'] -and $ffByWt['ffb'].outcome -eq 'failed' -and $ffByWt['ffc'].expect -eq 'fail' -and $ffByWt['ffc'].outcome -eq 'ok')
    $hf = Start-Hidden @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mq, 'job', '-History') @{ MQ_JOURNAL_DIR = $ffJournal }
    [void]$started.Add($hf.P); [void]$hf.P.WaitForExit(120000)
    $hfo = $hf.Out.Result
    Check 'mq job -History: the fail-first failure is "failed (expected)" and is not in the failed column; the plain failure is; the one that passed is flagged' ($hf.P.ExitCode -eq 0 -and $hfo -match '(?m)^desktop\s+3\s+.+?\s+0\s+3\s+1\s+0\s*$' -and $hfo -match 'fail-first runs: 2; failed \(expected\): 1 .*passed although fail-first: 1' -and $hfo -match '(?m)^  passed although fail-first: .* \[\S+\]: the new test does not catch the bug')
    # the journal-100 fixture has no `expect` field: its -History output has no fail-first line (the monitor-side counts stay the same)
    Check 'mq job -History on journal-100: no fail-first line, the output is the one printed above' ($ho -notmatch 'fail-first' -and $histPlus.Out.Result -notmatch 'fail-first')
    # the counting functions on hand-made entries: machine and class filters, limit and infra are not expected failures, a group is no run
    $mkFf = { param($id, $outcome, $machine, $class, $expect, $kind)
        $o = [ordered]@{ schema = 'job-journal/1'; id = $id; parent = $null; kind = $kind; label = "label $id"; command = 'x'; class = $class; state = $(if ($outcome -eq 'ok') { 'done' } else { 'failed' })
            times = [ordered]@{ requested = 1; started = 1; ended = 2 }; attempts = @([ordered]@{ n = 1; machine = $machine; started = 1; ended = 2; outcome = $outcome }); exit = $(if ($outcome -eq 'ok') { 0 } else { 1 }); outcome = $outcome; updated = 2 }
        if ($expect) { $o['expect'] = $expect }
        [pscustomobject]$o }
    $ffWin = @(
        (& $mkFf 'a1' 'failed' 'builder' 'test' 'fail' 'test'), (& $mkFf 'a2' 'failed' 'builder' 'test' 'fail' 'test'), (& $mkFf 'a3' 'ok' 'builder' 'test' 'fail' 'test'),
        (& $mkFf 'a4' 'limit' 'builder' 'test' 'fail' 'test'), (& $mkFf 'a5' 'infra' 'builder' 'test' 'fail' 'test'), (& $mkFf 'a6' 'failed' 'mini' 'portable' 'fail' 'test'),
        (& $mkFf 'a7' 'failed' 'builder' 'test' '' 'test'), (& $mkFf 'g1' 'failed' 'builder' 'gate' 'fail' 'group'))
    $ffAll = Get-JournalFailFirst $ffWin
    $ffLap = Get-JournalFailFirst $ffWin 'builder' 'test'
    $ffSplit = Get-JournalSplit $ffWin
    CheckTry 'fail-first counts: 6 runs (the group is none), 3 failed as expected, the passed one is a3; limit and infra are not expected failures' { $ffAll.runs -eq 6 -and $ffAll.expected -eq 3 -and @($ffAll.passed).Count -eq 1 -and $ffAll.passed[0].id -eq 'a3' }
    CheckTry 'fail-first counts: the machine and class filters apply' { $ffLap.runs -eq 5 -and $ffLap.expected -eq 2 -and @($ffLap.passed).Count -eq 1 }
    CheckTry 'fail-first counts: the failed columns hold the real failures only (builder: a4 limit and a7; mini: none), infra stays infra' { $ffSplit.machines['builder'].failures -eq 2 -and $ffSplit.machines['mini'].failures -eq 0 -and $ffSplit.machines['builder'].infra -eq 1 -and $ffSplit.classes['test'].failures -eq 2 }
    # a fail-first run whose command could not start (exit 127, 126) proves nothing: a real failure; exit 1 stays expected
    $ff127 = & $mkFf 'b1' 'failed' 'builder' 'test' 'fail' 'test'; $ff127.exit = 127
    $ff126 = & $mkFf 'b2' 'failed' 'builder' 'test' 'fail' 'test'; $ff126.exit = 126
    $ff1 = & $mkFf 'b3' 'failed' 'builder' 'test' 'fail' 'test'
    CheckTry 'fail-first: expect fail with exit 127 (or 126) is a real failure, exit 1 is an expected one' { (-not (Test-JournalExpectedFailure $ff127)) -and (-not (Test-JournalExpectedFailure $ff126)) -and (Test-JournalExpectedFailure $ff1) }
    CheckTry 'fail-first: the exit 127 run counts in the failed column and not as expected' { $s = Get-JournalSplit @($ff127, $ff1); $f = Get-JournalFailFirst @($ff127, $ff1); $s.machines['builder'].failures -eq 1 -and $f.runs -eq 2 -and $f.expected -eq 1 }
    Check 'fail-first text: nothing for a window with no fail-first run' (@(Format-JournalFailFirst (Get-JournalFailFirst @($ffWin | Where-Object { -not $_.expect }))).Count -eq 0)
} finally {
    foreach ($p in $started) { try { if (-not $p.HasExited) { & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null } } catch { } }
    Remove-Item Env:MQ_JOURNAL_DIR, Env:MQ_JOBS_DIR -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $td -ErrorAction SilentlyContinue
}
Complete-Tests
