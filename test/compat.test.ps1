# Compat: the files an extraction-base controller wrote are read by this repository's transport, so old and new controllers can share a worker (and a
# jobs folder) during an update. Fixtures: test/fixtures/compat (README there). A recorded ticket and lease are read as data (and through the queue's
# readers once lib/job-queue.ps1 is in the repository); the recorded run folders are read by the agent (poll, stop, probe) on a local "worker".
#   powershell -NoProfile -File test\compat.test.ps1
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
. (Join-Path $repo 'lib\remote-lib.ps1')
$fx = Join-Path $PSScriptRoot 'fixtures\compat'
function Check([string]$what, $cond) { Add-Result ($cond -eq $true) $what }

# ---- a ticket and a lease are JSON with the fields the queue reads ----
$ticket = Get-Content (Join-Path $fx 'queue\20261213141500123-4242-a3f.json') -Raw | ConvertFrom-Json
Check 'ticket: Id, Time, Pid, Start, Worktree, Class, Group, Only, Pinned, Exclude, Running, Command and Turn are there' (
    @('Id', 'Time', 'Pid', 'Start', 'Worktree', 'Class', 'Group', 'Only', 'Pinned', 'Exclude', 'Running', 'Command', 'Turn' | Where-Object { -not $ticket.PSObject.Properties[$_] }).Count -eq 0)
Check 'ticket: the ids are numbers, the lists are lists, Running is a bool' ($ticket.Id -match '^\d{17}-\d+-[0-9a-f]{3}$' -and $ticket.Pid -is [int] -and ($ticket.Start -is [long] -or $ticket.Start -is [int64]) -and @($ticket.Pinned).Count -eq 0 -and $ticket.Running -is [bool] -and $ticket.Turn -is [int])
$held = Get-Content (Join-Path $fx 'lease\builder-1.lease') -Raw | ConvertFrom-Json
$closed = Get-Content (Join-Path $fx 'lease\builder-2.lease') -Raw | ConvertFrom-Json
Check 'lease: pid, start, ticket, worktree, class, command, since, slot, memGb, threads, exclusive and admitted are there; a given-back lease also has closed' (
    @('pid', 'start', 'ticket', 'worktree', 'class', 'command', 'since', 'slot', 'memGb', 'threads', 'exclusive', 'admitted' | Where-Object { -not $held.PSObject.Properties[$_] }).Count -eq 0 -and
    -not $held.PSObject.Properties['closed'] -and $closed.PSObject.Properties['closed'] -and $held.ticket -eq $ticket.Id)
if (Test-Path -LiteralPath (Join-Path $repo 'lib\job-queue.ps1')) {
    . (Join-Path $repo 'lib\job-queue.ps1')
    if (Get-Command Read-LeaseRecords -ErrorAction SilentlyContinue) {
        $recs = @(Read-LeaseRecords $fx 'builder')
        Check 'lease: the queue reads both recorded leases (the held one and the given-back one)' ($recs.Count -eq 2 -and @($recs | Where-Object { $_.PSObject.Properties['closed'] }).Count -eq 1)
    }
}

# ---- the recorded run folders, read by the agent of this repository on a local worker ----
$work = New-TestRoot
$mhome = Join-Path $work 'machines-home'
$root = Join-Path $work 'worker'
Write-TestFile (Join-Path $mhome 'machines\local.psd1') "@{ Alias = 'local'; Os = 'windows'; Root = '$root'; Transport = 'local' }"
$env:MQ_MACHINES = $mhome
$m = Resolve-Machine (Import-Machines $mhome) 'local'
New-Item -ItemType Directory -Force $root | Out-Null
Copy-Item (Join-Path $fx 'run') (Join-Path $root 'run') -Recurse
foreach ($id in Get-ChildItem (Join-Path $root 'run') -Directory | ForEach-Object Name) {
    foreach ($n in 'heartbeat', 'polled') { (Get-Item (Join-Path $root "run\$id\$n")).LastWriteTime = (Get-Date).AddSeconds(-5) }
}
function Get-Poll([string]$id, [long]$offset = 0) {
    $r = Invoke-Agent $m 'poll' ([ordered]@{ RunId = $id; Offset = "$offset" }) 60
    [pscustomobject]@{ Code = $r.Code; Line = (Read-PollLine (($r.Out -split "`r?`n" | Where-Object { $_ -like 'RC|*' } | Select-Object -Last 1))); Raw = $r.Out }
}
$ok = Get-Poll '20261213-141500-a1b2'
$logText = if ($ok.Line) { [Text.Encoding]::UTF8.GetString($ok.Line.Bytes) } else { '' }
Check 'poll: a finished run of the base reads as done, exit 0, its whole log, its peak (412 MB) and no infrastructure reason' (
    $ok.Code -eq 0 -and $ok.Line.State -eq 'done' -and $ok.Line.Exit -eq 0 -and $logText -eq [IO.File]::ReadAllText((Join-Path $fx 'run\20261213-141500-a1b2\log')) -and $ok.Line.Offset -eq $logText.Length -and $ok.Line.PeakMb -eq 412 -and $ok.Line.Infra -eq '' -and $ok.Line.Age -ge 0 -and $ok.Line.Age -lt 120)
$again = Get-Poll '20261213-141500-a1b2' $ok.Line.Offset
Check 'poll: asked from the end of the log it gives no bytes and the same offset' ($again.Line.Bytes.Length -eq 0 -and $again.Line.Offset -eq $ok.Line.Offset -and $again.Line.Exit -eq 0)
$hung = Get-Poll '20261213-141600-c3d4'; $hand = Get-Poll '20261213-141700-e5f6'
$eh = Get-RunnerEnd $hung.Line.Exit $hung.Line.Infra; $ed = Get-RunnerEnd $hand.Line.Exit $hand.Line.Infra
Check 'poll: a run ended by the base''s hang rule is exit 124 with its reason, a result and not infrastructure' ($hung.Line.Exit -eq 124 -and $eh.Code -eq 124 -and $eh.Reason -like 'hung: no CPU for 600 s (tree: cl.exe 4120*' -and $hung.Line.PeakMb -eq 88)
Check 'poll: a run stopped by hand in the base is exit 130 with its reason, a result and not infrastructure' ($hand.Line.Exit -eq 130 -and $ed.Code -eq 130 -and $ed.Reason -eq 'stopped by hand: -Stop')
$run = Get-Poll '20261213-141800-0707'
Check 'poll: a run with no exit file is running, no exit yet, and its heartbeat age is read' ($run.Line.State -eq 'running' -and $null -eq $run.Line.Exit -and $run.Line.Age -ge 0 -and $run.Line.Age -lt 120)
$missing = Get-Poll '20261213-141900-ffff'
Check 'poll: a run folder that is not there answers state missing' ($missing.Line.State -eq 'missing')
$st1 = Invoke-Agent $m 'stop' ([ordered]@{ RunId = '20261213-141500-a1b2'; Why = 'hand' }) 60
Check 'stop: a finished run of the base is left alone' ($st1.Out -match 'RC-STOPPED already finished' -and (Get-Content (Join-Path $root 'run\20261213-141500-a1b2\exit') -Raw).Trim() -eq '0')
$st2 = Invoke-Agent $m 'stop' ([ordered]@{ RunId = '20261213-141800-0707' }) 60
Check 'stop: the run whose runner died (a pid that does not exist) is closed as infrastructure, nothing is killed' ($st2.Out -match 'RC-STOPPED .* not a live runner' -and (Get-Content (Join-Path $root 'run\20261213-141800-0707\exit') -Raw).Trim() -eq '3' -and (Get-Content (Join-Path $root 'run\20261213-141800-0707\infra') -Raw) -match 'runner is gone')
$pre = Invoke-Agent $m 'prepare' ([ordered]@{ Interactive = 0 }) 90
Check 'prepare: it keeps the base''s finished run folders (there are far fewer than the 30 it keeps) and says the machine is not busy' ($pre.Out -match 'RC-OK busy=none' -and (Get-ChildItem (Join-Path $root 'run') -Directory).Count -eq 4)
$pr = Invoke-Agent $m 'probe' ([ordered]@{}) 90
$kv = Read-ProbeOutput $pr.Out
Check 'probe: no run of the base counts as alive (three ended, one whose runner died); the answer has no rustc line without a Toolchain' ($kv.runners -eq '0' -and -not $kv.ContainsKey('rustc') -and $kv.ContainsKey('free_gb') -and $kv.ContainsKey('busy'))

Complete-Tests
