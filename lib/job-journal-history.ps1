# The job journal, reader side (docs/journal.md "The counting rules"): reads <jobs dir>\journal\*.json and counts
# where the jobs ran. `mq job -History` prints it; test\job-journal.test.ps1 checks the counts on the shared fixture
# test\fixtures\journal-100 against its expected.json, and the machine monitor's tests check the same table.
# Needs job-journal.ps1 (Get-JournalDir, Get-JournalFiles) and job-queue.ps1 (Read-JsonFile). Windows PowerShell 5.1 and pwsh 7. ASCII only.
#
# The rules: the window is the newest 100 finished entries (by times.ended) plus the live ones. Only leaf entries (kind is not `group`) count toward jobs,
# busy time and the class figures; a group entry counts as a gate. A finished leaf entry is "on" the machine of its last attempt; a live one on the machine
# of its running attempt (outcome `running`, no end time). One on no machine is `nowhere` when finished (the window counts them, and the infra ones
# among them) and `waiting` when live. Busy time is the sum of the durations of the attempts that have ended, on each attempt's machine, infra
# attempts included (infraMs is their part). A fallback is placement.kind `fallback`, -Local is `owner`. A failure is outcome `failed` or `limit`, an
# infra failure is outcome `infra`; both are counted on the machine of the last attempt. A class's `preferred` is the most common placement.preferred
# (ties: the first name), `ranThere` the entries that ran on it, `elsewhere` the others by machine, `total` the entries of the class that ran
# somewhere (`nowhere`: the finished ones that ran nowhere). medianWaitMs is the median of times.started - times.requested over the entries that started (two middle values: their mean, rounded down).

function Read-JournalEntries([string]$dir = (Get-JournalDir)) {
    $out = @()
    if (-not (Test-Path -LiteralPath $dir)) { return $out }
    foreach ($f in (Get-JournalFiles $dir)) {
        $j = Read-JsonFile $f
        if ($j -and $j.schema -eq 'job-journal/1' -and $j.id) { $out += $j }
        elseif (-not $j) { [void](Set-AsideBadJournalFile $f) }      # unreadable as JSON: set aside with a warning (a file merely held is left alone)
    }
    $out
}
function Test-JournalLive($e) { "$($e.state)" -in 'queued', 'waiting', 'running' }
# The newest $keep finished entries plus every live one.
function Select-JournalWindow($entries, [int]$keep = 100) {
    $live = @($entries | Where-Object { Test-JournalLive $_ })
    $fin = @($entries | Where-Object { -not (Test-JournalLive $_) } | Sort-Object @{ Expression = { if ($_.times -and $_.times.ended) { [long]$_.times.ended } else { [long]$_.updated } }; Descending = $true }, @{ Expression = { "$($_.id)" }; Descending = $true } | Select-Object -First $keep)
    @($fin) + @($live)
}
# The machine a job is on: a finished job, the machine of its last attempt; a live one, the machine of its running attempt (outcome running, no end time),
# none while it waits (queued, or between two attempts). '' = on no machine.
function Get-JournalRanOn($e) {
    $a = @($e.attempts)
    if (Test-JournalLive $e) { $r = @($a | Where-Object { "$($_.outcome)" -eq 'running' -and -not $_.ended }); if ($r.Count) { return "$($r[-1].machine)" }; return '' }
    if ($a.Count) { "$($a[-1].machine)" } else { '' }
}
# A fail-first run (`expect: "fail"`, mq job -FailFirst) whose outcome is `failed` failed as expected: it is no failure in the counts below. One that ended `ok` passed although
# fail-first (the new test does not catch the bug); `limit` and `infra` stay what they are. Exit 126 and 127 (the command could not start) prove nothing: a real failure.
function Test-JournalExpectedFailure($e) { "$($e.expect)" -eq 'fail' -and "$($e.outcome)" -eq 'failed' -and "$($e.exit)" -notin '126', '127' }
function Test-JournalFailFirstPassed($e) { "$($e.expect)" -eq 'fail' -and "$($e.outcome)" -eq 'ok' }
function Get-JournalMedian([long[]]$v) {
    $s = @($v | Sort-Object)
    if ($s.Count -eq 0) { return [long]0 }
    if ($s.Count % 2 -eq 1) { return [long]$s[($s.Count - 1) / 2] }
    [long][Math]::Floor(([long]$s[$s.Count / 2 - 1] + [long]$s[$s.Count / 2]) / 2)
}
# The counts of the window as ordered dictionaries (machines and classes sorted by name), filtered by machine (where the entry ran) and class when given.
function Get-JournalSplit($window, [string]$machine = '', [string]$class = '') {
    $leaf = @($window | Where-Object { "$($_.kind)" -ne 'group' })
    if ($machine) { $leaf = @($leaf | Where-Object { (Get-JournalRanOn $_) -eq $machine }) }
    if ($class) { $leaf = @($leaf | Where-Object { "$($_.class)" -eq $class }) }
    $machines = @{}; $classes = @{}
    $mrow = { param($n) if (-not $machines.ContainsKey($n)) { $machines[$n] = [ordered]@{ jobs = 0; busyMs = [long]0; infraMs = [long]0; fallbacks = 0; owner = 0; failures = 0; infra = 0 } }; $machines[$n] }
    foreach ($e in $leaf) {
        foreach ($a in @($e.attempts)) {
            if ($a.ended -and $a.started) {
                $r = & $mrow "$($a.machine)"; $d = [long]$a.ended - [long]$a.started
                $r.busyMs += $d; if ("$($a.outcome)" -eq 'infra') { $r.infraMs += $d }
            }
        }
        $ran = Get-JournalRanOn $e
        if (-not $ran) { continue }
        $r = & $mrow $ran
        $r.jobs++
        $kind = if ($e.placement) { "$($e.placement.kind)" } else { '' }
        if ($kind -eq 'fallback') { $r.fallbacks++ }
        if ($kind -eq 'split') { $r.splits = [int]$r.splits + 1 }      # (the key exists only once a split was counted: the pinned shared fixture has none)
        if ($kind -eq 'owner') { $r.owner++ }
        if ("$($e.outcome)" -in 'failed', 'limit' -and -not (Test-JournalExpectedFailure $e)) { $r.failures++ }
        if ("$($e.outcome)" -eq 'infra') { $r.infra++ }
    }
    $byClass = @{}
    foreach ($e in $leaf) { $c = "$($e.class)"; if (-not $byClass.ContainsKey($c)) { $byClass[$c] = @() }; $byClass[$c] += $e }
    foreach ($c in ($byClass.Keys | Sort-Object)) {
        $es = @($byClass[$c]); $ranE = @($es | Where-Object { Get-JournalRanOn $_ })
        $pref = @($ranE | Where-Object { $_.placement -and $_.placement.preferred } | Group-Object { "$($_.placement.preferred)" } | Sort-Object @{ Expression = { $_.Count }; Descending = $true }, @{ Expression = { $_.Name } })
        $preferred = if ($pref.Count) { $pref[0].Name } else { '' }
        $elsewhere = @{}; $there = 0; $fb = 0; $fail = 0; $spl = 0
        foreach ($e in $ranE) {
            $ran = Get-JournalRanOn $e
            if ($ran -eq $preferred) { $there++ } else { if (-not $elsewhere.ContainsKey($ran)) { $elsewhere[$ran] = 0 }; $elsewhere[$ran]++ }
            if ($e.placement -and "$($e.placement.kind)" -eq 'fallback') { $fb++ }
            if ($e.placement -and "$($e.placement.kind)" -eq 'split') { $spl++ }
            if ("$($e.outcome)" -in 'failed', 'limit' -and -not (Test-JournalExpectedFailure $e)) { $fail++ }
        }
        $el = [ordered]@{}; foreach ($k in ($elsewhere.Keys | Sort-Object)) { $el[$k] = $elsewhere[$k] }
        $waits = @($es | Where-Object { $_.times -and $_.times.started } | ForEach-Object { [long]$_.times.started - [long]$_.times.requested })
        $nw = @($es | Where-Object { -not (Test-JournalLive $_) -and -not (Get-JournalRanOn $_) }).Count
        $classes[$c] = [ordered]@{ preferred = $preferred; total = $ranE.Count; ranThere = $there; elsewhere = $el; fallbacks = $fb; failures = $fail; nowhere = $nw; medianWaitMs = (Get-JournalMedian $waits) }
        if ($spl -gt 0) { $classes[$c]['splits'] = $spl }
    }
    $ms = [ordered]@{}; foreach ($k in ($machines.Keys | Sort-Object)) { if (-not $machine -or $k -eq $machine) { $ms[$k] = $machines[$k] } }
    $cs = [ordered]@{}; foreach ($k in ($classes.Keys | Sort-Object)) { $cs[$k] = $classes[$k] }
    $filtered = [bool]($machine -or $class)
    [ordered]@{
        window = [ordered]@{
            finished = @($window | Where-Object { -not (Test-JournalLive $_) }).Count
            live = @($window | Where-Object { Test-JournalLive $_ }).Count
            groups = $(if ($filtered) { 0 } else { @($window | Where-Object { "$($_.kind)" -eq 'group' }).Count })
            waiting = @($leaf | Where-Object { (Test-JournalLive $_) -and -not (Get-JournalRanOn $_) }).Count
            nowhere = [ordered]@{
                jobs = @($leaf | Where-Object { -not (Test-JournalLive $_) -and -not (Get-JournalRanOn $_) }).Count
                infra = @($leaf | Where-Object { -not (Test-JournalLive $_) -and -not (Get-JournalRanOn $_) -and "$($_.outcome)" -eq 'infra' }).Count
            }
        }
        machines = $ms; classes = $cs
    }
}
# The run time the queue expects of a job, measured: per "<class>|<machine>" @{ Median; P90; N } in seconds over the seconds the last attempt (attempts[-1].ended -
# started; the wait is not in it) of every FINISHED leaf entry of the window ran, whatever its outcome among ok, failed and limit: a failed or timed-out run is a run
# too (a hung gate that hits the limit is exactly the one a "nearly done" guess must not hide). Infra (a drop, a preemption), stopped entries, groups and live
# entries count for nothing: they ran no full job. P90 = the nearest rank, as -History -Needs. The wait estimate of the dispatcher's split (job-lib.ps1
# Get-MachineWaitSeconds) reads it; a key without samples falls back to the ranking's `Run`.
# $Rules (optional; job-lib.ps1 Get-KindRules of the project's limit rules): a run whose command matches a rule also counts under "<class>|<machine>|<the rule's Match>" (its kind: a
# `-Full` gate that runs for a multiple of the class's usual time), a run that matches none under "<class>|<machine>|" (the plain runs: the class's own entry holds all of them, the
# kind's long ones too), and the rules are kept in the table's '@rules' entry, so the estimate puts a running or waiting command in its kind. An entry's `cmdKind` (the kind of a command
# the entry's text cut short, New-JournalEntry) is the kind when present.
function Get-JournalRunStats($window, $Rules = $null) {
    $by = @{}
    $rules = @($Rules | Where-Object { $_ })
    foreach ($e in @($window | Where-Object { "$($_.kind)" -ne 'group' -and "$($_.state)" -in 'done', 'failed' -and "$($_.outcome)" -in 'ok', 'failed', 'limit' })) {
        $a = @($e.attempts); if (-not $a.Count) { continue }
        $l = $a[-1]
        if (-not $l.started -or -not $l.ended -or [long]$l.ended -le [long]$l.started -or "$($l.outcome)" -notin 'ok', 'failed', 'limit') { continue }
        $keys = @("$($e.class)|$($l.machine)")
        if ($rules.Count) {
            # the kind: the entry's own (New-JournalEntry classifies the whole command, the stored text is cut), else the rules' reading of the command; a run of no kind counts under "<class>|<machine>|"
            $kind = if ($e.PSObject.Properties['cmdKind']) { "$($e.cmdKind)" } else { Get-CommandKind "$($e.class)" "$($e.command)" $rules }
            $keys += "$($e.class)|$($l.machine)|$kind"
        }
        foreach ($k in $keys) {
            if (-not $by.ContainsKey($k)) { $by[$k] = @() }
            $by[$k] += [long]([long]$l.ended - [long]$l.started)
        }
    }
    $out = @{}
    foreach ($k in $by.Keys) {
        $s = @($by[$k] | Sort-Object)
        $rank = [Math]::Max(1, [int][Math]::Ceiling(0.9 * $s.Count))
        $out[$k] = @{ Median = ([double](Get-JournalMedian ([long[]]$s)) / 1000.0); P90 = ([double]$s[$rank - 1] / 1000.0); N = $s.Count }
    }
    if ($rules.Count) { $out['@rules'] = $rules }
    $out
}
function Format-JournalDuration([long]$ms) {
    $s = [long][Math]::Floor($ms / 1000)
    if ($s -ge 3600) { return ('{0}h {1:00}m' -f [Math]::Floor($s / 3600), [Math]::Floor(($s % 3600) / 60)) }
    if ($s -ge 60) { return ('{0}m {1:00}s' -f [Math]::Floor($s / 60), ($s % 60)) }
    "$s s"
}
# The text `mq job -History` prints.
function Format-JournalSplit($split, [string]$machine = '', [string]$class = '') {
    $w = $split.window
    $lines = @()
    $lines += "job history: the last $($w.finished) finished jobs + $($w.live) live$(if ($machine) { ", ran on $machine" })$(if ($class) { ", class $class" })$(if (-not $machine -and -not $class) { ", $($w.groups) gate(s)" })"
    $lines += "waiting (live, on no machine): $($w.waiting); ended on no machine: $($w.nowhere.jobs) ($($w.nowhere.infra) infra)"
    $lines += ('{0,-10} {1,5} {2,9} {3,8} {4,6} {5,7} {6,7} {7,6}' -f 'machine', 'jobs', 'busy', 'fallback', 'split', '-Local', 'failed', 'infra')
    foreach ($k in $split.machines.Keys) {
        $r = $split.machines[$k]
        $lines += ('{0,-10} {1,5} {2,9} {3,8} {4,6} {5,7} {6,7} {7,6}' -f $k, $r.jobs, (Format-JournalDuration $r.busyMs), $r.fallbacks, [int]$r.splits, $r.owner, $r.failures, $r.infra)
    }
    $lines += ''
    $lines += ('{0,-14} {1,-9} {2,10} {3,-22} {4,8} {5,6} {6,6} {7,12}' -f 'class', 'preferred', 'ran there', 'elsewhere', 'fallback', 'split', 'failed', 'median wait')
    foreach ($k in $split.classes.Keys) {
        $r = $split.classes[$k]
        $el = if ($r.elsewhere.Count) { (@($r.elsewhere.Keys | ForEach-Object { "$_ $($r.elsewhere[$_])" }) -join ', ') } else { '-' }
        $lines += ('{0,-14} {1,-9} {2,10} {3,-22} {4,8} {5,6} {6,6} {7,12}' -f $k, $(if ($r.preferred) { $r.preferred } else { '-' }), "$($r.ranThere) of $($r.total)", $el, $r.fallbacks, [int]$r.splits, $r.failures, (Format-JournalDuration $r.medianWaitMs))
    }
    $lines
}
# ---- -History -Needs: peak memory per class and machine against the Needs table ----
# The peaks are attempts[].peakMemMb (MB, written by the runners) of the window's leaf entries: only attempts that ended (outcome ok, failed or limit; an
# infra attempt was cut short, its peak says little). Rows per class and machine: runs, p50, p90 (nearest rank: the value at ceil(0.9 n)) and max, in GB.
function Get-JournalPeakRows($window, [string]$machine = '', [string]$class = '') {
    $by = @{}
    foreach ($e in @($window | Where-Object { "$($_.kind)" -ne 'group' })) {
        if ($class -and "$($e.class)" -ne $class) { continue }
        foreach ($a in @($e.attempts)) {
            if (-not $a.ended -or -not $a.peakMemMb -or [long]$a.peakMemMb -le 0 -or "$($a.outcome)" -notin 'ok', 'failed', 'limit') { continue }
            if ($machine -and "$($a.machine)" -ne $machine) { continue }
            $k = "$($e.class)|$($a.machine)"
            if (-not $by.ContainsKey($k)) { $by[$k] = @() }
            $by[$k] += [long]$a.peakMemMb
        }
    }
    $rows = @()
    foreach ($k in ($by.Keys | Sort-Object)) {
        $v = @($by[$k] | Sort-Object); $c, $m = $k -split '\|', 2
        $rank = [int][Math]::Ceiling(0.9 * $v.Count); if ($rank -lt 1) { $rank = 1 }
        $rows += [pscustomobject]@{ Class = $c; Machine = $m; Runs = $v.Count; P50Gb = ([double](Get-JournalMedian $v) / 1024); P90Gb = ([double]$v[$rank - 1] / 1024); MaxGb = ([double]$v[-1] / 1024) }
    }
    $rows
}
# The text: per row the table's RAW value and the key it comes from (`$table`: scriptblock class machine -> Get-NeedTableEntry's hashtable, or $null for a machine the
# machines file does not know), and "raise <key> to N GB" (the max rounded up to a whole GB) when the max is more than 20 % over the value (the learned estimate also reserves for the heaviest run). The metric column says what the
# peak is: `commit` (Windows, committed memory of the job object) or `rss` (macOS, resident size): the two are not the same number for the same job. An Exclusive class
# has no value (it takes the whole machine); a class without a value of its own is told to get one. A value is only a suggestion: nothing here writes the ranking file.
function Format-JournalNeeds($rows, [scriptblock]$table, [string]$machine = '', [string]$class = '') {
    $f = [Globalization.CultureInfo]::InvariantCulture
    $fmt = '{0,-14} {1,-9} {2,-6} {3,5} {4,8} {5,8} {6,8} {7,8}  {8,-30} {9}'
    $lines = @()
    $lines += "job needs: peak memory of the finished attempts in the window$(if ($machine) { ", on $machine" })$(if ($class) { ", class $class" }) (the suggestion follows the max: the heaviest run, which a reservation must hold)"
    $lines += ($fmt -f 'class', 'machine', 'metric', 'runs', 'p50 GB', 'p90 GB', 'max GB', 'table GB', 'table key', 'suggestion')
    foreach ($r in @($rows)) {
        $t = & $table $r.Class $r.Machine
        $raise = ([Math]::Ceiling($r.MaxGb - 1e-9)).ToString($f)
        if ($null -eq $t) { $metric = '-'; $tt = '-'; $key = '-'; $s = 'machine not in the machines config: no table value' }
        else {
            $metric = "$($t.Metric)"; $key = "$($t.Key)"
            if ($t.Whole) { $tt = '-'; $s = 'whole machine: nothing to raise' }
            elseif ($null -eq $t.Gb) { $tt = '-'; $s = 'no resource model here' }
            else {
                $tt = ([double]$t.Gb).ToString('0.#', $f)
                $s = if ($r.MaxGb -le ([double]$t.Gb) * 1.2) { 'ok' } elseif ($t.Default) { "give Needs.$($r.Class) MemGb $raise GB" } else { "raise $key to $raise GB" }
            }
        }
        $lines += ($fmt -f $r.Class, $r.Machine, $metric, $r.Runs, $r.P50Gb.ToString('0.0', $f), $r.P90Gb.ToString('0.0', $f), $r.MaxGb.ToString('0.0', $f), $tt, $key, $s)
    }
    $lines += 'The ranking file is not changed: edit it by hand.'
    $lines
}
function Show-JournalNeeds([scriptblock]$table, [string]$machine = '', [string]$class = '') {
    $dir = Get-JournalDir
    $entries = @(Read-JournalEntries $dir)
    $rows = @(Get-JournalPeakRows (Select-JournalWindow $entries 100) $machine $class)
    if ($rows.Count -eq 0) { Write-Host "job needs: no attempt with a measured peak yet ($dir): the runners record it"; return }
    foreach ($l in (Format-JournalNeeds $rows $table $machine $class)) { Write-Host $l }
}
# The fail-first runs of the window (leaf entries, filtered like the split): how many failed as expected and which passed although fail-first. Kept out of the split on
# purpose: the shared fixture's expected.json is the split. Prints nothing when the window has no fail-first run.
function Get-JournalFailFirst($window, [string]$machine = '', [string]$class = '') {
    $leaf = @($window | Where-Object { "$($_.kind)" -ne 'group' -and "$($_.expect)" -eq 'fail' })
    if ($machine) { $leaf = @($leaf | Where-Object { (Get-JournalRanOn $_) -eq $machine }) }
    if ($class) { $leaf = @($leaf | Where-Object { "$($_.class)" -eq $class }) }
    [ordered]@{
        runs = $leaf.Count
        expected = @($leaf | Where-Object { Test-JournalExpectedFailure $_ }).Count
        passed = @($leaf | Where-Object { Test-JournalFailFirstPassed $_ })
    }
}
function Format-JournalFailFirst($ff) {
    if ($ff.runs -eq 0) { return @() }
    $lines = @('')
    $lines += "fail-first runs: $($ff.runs); failed (expected): $($ff.expected) (not in the failed columns above); passed although fail-first: $(@($ff.passed).Count)"
    foreach ($p in @($ff.passed)) { $lines += "  passed although fail-first: $($p.label) [$($p.id)]: the new test does not catch the bug" }
    $lines
}
function Show-JournalHistory([string]$machine = '', [string]$class = '') {
    $dir = Get-JournalDir
    $entries = @(Read-JournalEntries $dir)
    if ($entries.Count -eq 0) { Write-Host "job history: no jobs recorded yet ($dir)"; return }
    $window = Select-JournalWindow $entries 100
    $split = Get-JournalSplit $window $machine $class
    foreach ($l in (Format-JournalSplit $split $machine $class)) { Write-Host $l }
    foreach ($l in (Format-JournalFailFirst (Get-JournalFailFirst $window $machine $class))) { Write-Host $l }
}
