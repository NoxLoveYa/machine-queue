# Tests of what the queue does with state files that parse as JSON but have the wrong thing in a field, or that are torn or empty for good (lib/job-queue.ps1, lib/job-lib.ps1):
# a well-formed ticket, lease, probe-cache, stop or jumps file with a wrong type in it (a Pid that is no number, a Time of 20 digits) must never throw in a reader, because every
# `mq job` of the jobs folder reads every file each round: one such file would stop them all. The file is skipped or set aside, and a ticket's warning names the cause.
# Also: a lease file that never parses stops no clean CPU reading for ever, an empty one costs no wait. No network, no waiting for a clock.
#   powershell -NoProfile -File test\job-state-files.test.ps1
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
. (Join-Path $root 'lib\config.ps1')
. (Join-Path $root 'lib\machines.ps1')
. (Join-Path $root 'lib\job-lib.ps1')
. (Join-Path $root 'lib\job-queue.ps1')
function Check([string]$what, $cond) { Assert-True ($cond -eq $true) $what }
function CheckTry([string]$what, [scriptblock]$body) { try { Check $what (& $body) } catch { Assert-True $false "$what (threw: $($_.Exception.Message))" } }
$sec = [long]10000000
$td = New-TestRoot
function New-Dir([string]$name) { $d = Join-Path $td $name; Initialize-JobsDir $d; $d }
$mine = { [ordered]@{ pid = $PID; start = (Get-ProcessStart $PID) } }

# ---- tickets: a field with the wrong type ----
$goodTicket = { param($d, $id) [IO.File]::WriteAllText((Join-Path $d "queue\$id.json"), (@{ Id = $id; Time = [DateTime]::UtcNow.Ticks; Pid = $PID; Start = (Get-ProcessStart $PID); Worktree = 'w'; Class = 'test'; Running = $false } | ConvertTo-Json -Compress)) }
$cases = [ordered]@{
    'pid-text'   = '{"Id":"pid-text","Pid":"zz","Start":1,"Time":1}'
    'pid-huge'   = '{"Id":"pid-huge","Pid":99999999999,"Start":1,"Time":1}'
    'pid-list'   = '{"Id":"pid-list","Pid":[1,2],"Start":1,"Time":1}'
    'start-text' = '{"Id":"start-text","Pid":1,"Start":"x","Time":1}'
    'time-text'  = '{"Id":"time-text","Pid":1,"Start":1,"Time":"abc","Class":"x","Worktree":"w"}'
    'time-20'    = '{"Id":"time-20","Pid":1,"Start":1,"Time":99999999999999999999,"Class":"x","Worktree":"w"}'
    'turn-text'  = '{"Id":"turn-text","Pid":1,"Start":1,"Time":1,"Turn":"x"}'
    'id-path'    = '{"Id":"a/b","Pid":1,"Start":1,"Time":1}'
    'id-object'  = '{"Id":{"a":1},"Pid":1,"Start":1,"Time":1}'
}
$dT = New-Dir 'tickets'
& $goodTicket $dT 'good'
foreach ($k in $cases.Keys) { [IO.File]::WriteAllText((Join-Path $dT "queue\$k.json"), $cases[$k]) }
$out = @(); $threw = ''
try { $out = @(Get-Tickets $dT 6>&1) } catch { $threw = $_.Exception.Message }
$got = @($out | Where-Object { $_ -isnot [string] -and $_ -isnot [Management.Automation.InformationRecord] } | ForEach-Object { "$($_.Id)" })
$text = (@($out | Where-Object { $_ -is [Management.Automation.InformationRecord] -or $_ -is [string] }) | ForEach-Object { "$_" }) -join "`n"
CheckTry "F2 tickets: Get-Tickets does not throw on a ticket whose Pid, Start, Time, Turn or Id has the wrong type (threw: '$threw')" { -not $threw }
CheckTry "F2 tickets: only the good ticket is returned ($($got -join ','))" { ($got -join ',') -eq 'good' }
CheckTry 'F2 tickets: each bad file is kept while young (its owner, if it lives, writes it again), with one warning that names the cause' {
    $r = $true
    foreach ($k in $cases.Keys) { if (-not (Test-Path (Join-Path $dT "queue\$k.json"))) { $r = $false } }
    $r -and $text -match 'pid-text\.json is corrupt \(Pid is not a number\)' -and $text -match 'start-text\.json is corrupt \(Start is not a number\)' -and $text -match 'time-text\.json is corrupt \(Time is not a number\)' -and
        $text -match 'time-20\.json is corrupt \(Time is not a number\)' -and $text -match 'turn-text\.json is corrupt \(Turn is not a number\)' -and $text -match 'id-path\.json is corrupt \(Id is not a name\)' -and $text -match 'id-object\.json is corrupt \(Id is not a name\)'
}
CheckTry 'F2 tickets: one that stays 60 s is set aside as <name>.bad (kept for a look), and a good ticket beside them is still there' {
    (Get-Item (Join-Path $dT 'queue\pid-text.json')).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-2)
    $o2 = @(Get-Tickets $dT 6>&1); $ids = @($o2 | Where-Object { $_ -isnot [Management.Automation.InformationRecord] } | ForEach-Object { "$($_.Id)" })
    (Test-Path (Join-Path $dT 'queue\pid-text.json.bad')) -and -not (Test-Path (Join-Path $dT 'queue\pid-text.json')) -and ($ids -join ',') -eq 'good'
}
CheckTry 'F2 tickets: a ticket with no Time, Turn or Start (an older version''s, a test''s) is still a ticket; a Time that arrives as a double is too' {
    $d = New-Dir 'tickets2'
    [IO.File]::WriteAllText((Join-Path $d 'queue\old.json'), (@{ Id = 'old'; Pid = $PID; Start = (Get-ProcessStart $PID); Worktree = 'w'; Class = 'test' } | ConvertTo-Json -Compress))
    [IO.File]::WriteAllText((Join-Path $d 'queue\dbl.json'), (@{ Id = 'dbl'; Pid = $PID; Start = (Get-ProcessStart $PID); Time = 6.4e17; Turn = 1.0; Worktree = 'w'; Class = 'test' } | ConvertTo-Json -Compress))
    (@(Get-Tickets $d | ForEach-Object { $_.Id } | Sort-Object) -join ',') -eq 'dbl,old'
}
CheckTry 'F2 order: Get-TicketOrder and Get-Assignments take a ticket whose Time or Turn is no number (from a caller that did not go through Get-Tickets) without throwing, and order it as time 0' {
    $mk = { param($id, $t, $turn) [pscustomobject]@{ Id = $id; Time = $t; Worktree = 'w'; Class = 'test'; Group = ''; Exclude = @(); Only = ''; Pinned = @(); Turn = $turn } }
    $ord = @(Get-TicketOrder @((& $mk 'a' 'abc' 'x'), (& $mk 'b' 5 0), (& $mk 'c' '99999999999999999999' 1)))
    $h = @{ MemGb = 32; Threads = 32 }
    $mb = New-MachineObject 'builder' @{ Transport = 'ssh'; Alias = 'b'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 4; MemGb = 32; Threads = 32 } (Test-MachineConfig 'builder' @{ Transport = 'ssh'; Alias = 'b'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 4; MemGb = 32; Threads = 32 }) $false
    $rk = Expand-RankingForMachines (Import-Ranking (Join-Path $PSScriptRoot 'fixtures\ranking.psd1')) @($mb)
    $a = Get-Assignments @((& $mk 'a' 'abc' 'x'), (& $mk 'b' 5 0)) @([pscustomobject]@{ Name = 'builder'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @() }) $rk
    $ord.Count -eq 3 -and $a.Assign.Count -eq 1
}

# ---- leases: a pid or start with the wrong type ----
$dL = New-Dir 'leases'
$badLeases = [ordered]@{ 1 = '{"pid":"zz","start":1}'; 2 = '{"pid":1,"start":"x"}'; 3 = '{"pid":99999999999,"start":1}'; 4 = '{"pid":[1,2],"start":1}'; 5 = '{"pid":1,"start":99999999999999999999}' }
foreach ($k in $badLeases.Keys) { [IO.File]::WriteAllText((Join-Path $dL "lease\builder-$k.lease"), $badLeases[$k]) }
$goodLease = Open-Lease $dL 'builder' 8 (& $mine) 6
$threw = ''; $held = @()
try { $held = @(Get-HeldLeases $dL 'builder') } catch { $threw = $_.Exception.Message }
CheckTry "F2 leases: Get-HeldLeases does not throw on a lease whose pid or start has the wrong type (threw: '$threw'); only the live one is held" { -not $threw -and $held.Count -eq 1 -and $held[0].slot -eq 6 }
CheckTry 'F2 leases: Get-ClosedLeases, Test-RunLeased and Request-MachineStopNow read past them too' {
    @(Get-ClosedLeases $dL 'builder').Count -eq 0 -and -not (Test-RunLeased $dL 'builder' 'nosuch') -and @(Request-MachineStopNow $dL 'builder' 'test').Count -eq 1
}
CheckTry 'F2 leases: Test-LeaseFilesWhole counts such a file as torn while it is young (a writer may be finishing it)' {
    -not (Test-LeaseFilesWhole $dL 'builder' { })
}
Close-Lease $goodLease
CheckTry 'F10: a file that does not parse (or has a wrong type in it) and was last written more than 10 s ago is junk no writer is finishing: it counts as whole, so it blocks no clean reading until its slot is reused' {
    $d = New-Dir 'torn'; $f1 = Join-Path $d 'lease\builder-1.lease'; $f2 = Join-Path $d 'lease\builder-2.lease'
    [IO.File]::WriteAllText($f1, '{"pid":'); [IO.File]::WriteAllText($f2, '{"pid":"zz","start":1}')
    $young = Test-LeaseFilesWhole $d 'builder' { }
    foreach ($f in $f1, $f2) { (Get-Item $f).LastWriteTimeUtc = [DateTime]::UtcNow.AddSeconds(-30) }
    $old = Test-LeaseFilesWhole $d 'builder' { throw 'no repeat of a read for junk' }
    (Get-Item $f2).LastWriteTimeUtc = [DateTime]::UtcNow.AddSeconds(-5)      # (a file of 5 s is still young)
    $mixed = Test-LeaseFilesWhole $d 'builder' { }
    -not $young -and $old -and -not $mixed
}
CheckTry 'F10: a probe that saw none of ours stores its clean reading beside an old junk lease file, and not beside a fresh one' {
    $d = New-Dir 'cleanread'; $imx = [pscustomobject]@{ Name = 'builder' }; $rk = @{ Free = @{ ProbeSeconds = 30 } }
    $pf = { param($m) [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; CpuPct = '7'; Runners = '0'; Heavy = ''; Runs = @() } }
    $fk = @{ T = [DateTime]::UtcNow.Ticks }; $clk = { [DateTime]::new($fk.T, [DateTimeKind]::Utc) }
    $lf = Join-Path $d 'lease\builder-1.lease'; [IO.File]::WriteAllText($lf, '{"pid":')
    $a = Get-ProbeCached $d $imx $rk $pf $clk
    (Get-Item $lf).LastWriteTimeUtc = [DateTime]::UtcNow.AddSeconds(-60); $fk.T += 31 * $sec
    $b = Get-ProbeCached $d $imx $rk $pf $clk
    "$($a.IdleCpuPct)" -eq '' -and "$($b.IdleCpuPct)" -eq '7'
}
CheckTry 'F12: an empty lease file that was last written more than 2 s ago is a discarded lease at once: no repeat of the read (no 2 x 50 ms under the probe lock); a young empty one is read again' {
    $d = New-Dir 'empty'; $lf = Join-Path $d 'lease\builder-1.lease'; [IO.File]::WriteAllText($lf, '')
    $n = @{ N = 0 }; $count = { $n.N++ }.GetNewClosure()
    $young = Test-LeaseFilesWhole $d 'builder' $count; $nYoung = $n.N
    (Get-Item $lf).LastWriteTimeUtc = [DateTime]::UtcNow.AddSeconds(-5); $n.N = 0
    $old = Test-LeaseFilesWhole $d 'builder' $count
    $young -and $nYoung -eq 2 -and $old -and $n.N -eq 0
}
CheckTry 'F12: Close-Lease and Open-Lease write the new text over the old and cut the file, so a reader never finds an open lease empty; a discarded lease is emptied' {
    $d = New-Dir 'rewrite'; $l = Open-Lease $d 'builder' 2 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); admitted = 1; class = 'a-long-class-name'; command = 'x' * 200 })
    $lf = Get-LeasePath $d 'builder' 1
    $readOpen = { param($p) $s = New-Object IO.FileStream $p, 'Open', 'Read', 'ReadWrite'; try { (New-Object IO.StreamReader($s)).ReadToEnd() } finally { $s.Dispose() } }      # (a lease that is held is read as a reader does)
    Close-Lease $l
    $rec = (& $readOpen $lf) | ConvertFrom-Json
    $l2 = Open-Lease $d 'builder' 2 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); admitted = 2 }) 2
    $short = (& $readOpen (Get-LeasePath $d 'builder' 2)) | ConvertFrom-Json
    Close-Lease $l2 -Discard
    # a short record over the long closed one (the only slot: pass 2 reuses it): the file is the short record whole, nothing of the old text is left
    $l3 = Open-Lease $d 'builder' 1 ([ordered]@{ pid = $PID; start = (Get-ProcessStart $PID); admitted = 3 })
    $over = (& $readOpen $lf) | ConvertFrom-Json
    Close-Lease $l3 -Discard
    $rec.class -eq 'a-long-class-name' -and $rec.PSObject.Properties['closed'] -and $short.admitted -eq 2 -and (Get-Item (Get-LeasePath $d 'builder' 2)).Length -eq 0 -and $over.admitted -eq 3 -and -not $over.PSObject.Properties['closed'] -and -not $over.PSObject.Properties['class']
}

# ---- the probe cache: a Time or a toolchain time that is no number ----
$rk = @{ Free = @{ ProbeSeconds = 30 } }
$probeCount = @{ N = 0 }
$okp = { param($mm) $probeCount.N++; [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; CpuPct = '5'; Runners = '0'; Heavy = ''; Runs = @() } }
foreach ($case in @(@('text', '"abc"'), @('digits20', '99999999999999999999'), @('list', '[1,2]'), @('negative', '-5'))) {
    CheckTry "F2 probe cache: a file whose Time is $($case[0]) does not throw in Get-ProbeCached: it is not fresh, the next probe runs and rewrites it" {
        $d = New-Dir "probe-$($case[0])"; $m = [pscustomobject]@{ Name = 'builder' }; $probeCount.N = 0
        [IO.File]::WriteAllText((Join-Path $d 'probe-builder.json'), ('{"Ok":true,"Time":' + $case[1] + ',"CpuPct":"5"}'))
        $r = Get-ProbeCached $d $m $rk $okp
        $r.Ok -and $probeCount.N -eq 1 -and [long]((Read-JsonFile (Join-Path $d 'probe-builder.json')).Time) -gt 0
    }
}
CheckTry 'F2 probe cache: a failed probe after a file whose DownSince, ProbeStart or IdleCpuAt has 20 digits does not throw either' {
    $d = New-Dir 'probe-down'; $m = [pscustomobject]@{ Name = 'builder' }; $t0 = [DateTime]::UtcNow.Ticks
    [IO.File]::WriteAllText((Join-Path $d 'probe-builder.json'), ('{"Ok":false,"Time":' + ($t0 - 40 * $sec) + ',"DownSince":99999999999999999999,"ProbeStart":99999999999999999999,"IdleCpuPct":"5","IdleCpuAt":99999999999999999999}'))
    $r = Get-ProbeCached $d $m $rk { param($mm) [pscustomobject]@{ Ok = $false; Error = 'down' } }
    -not $r.Ok -and [long]$r.DownSince -gt 0
}
CheckTry 'F2 probe cache: a ToolchainTimes entry with 20 digits (or text) does not throw: it counts as no time, and a probe for the channel runs when the file is stale' {
    $d = New-Dir 'probe-tc'; $m = [pscustomobject]@{ Name = 'builder' }; $t0 = [DateTime]::UtcNow.Ticks; $probeCount.N = 0
    [IO.File]::WriteAllText((Join-Path $d 'probe-builder.json'), ('{"Ok":true,"Time":' + $t0 + ',"Rustc":"R","Toolchains":{"c":"R"},"ToolchainTimes":{"c":"99999999999999999999"}}'))
    $a = Get-ProbeCached $d $m $rk $okp -channel 'c'
    $h = New-Object IO.FileStream (Join-Path $d 'probe-builder.lock'), 'OpenOrCreate', 'ReadWrite', 'None'
    try { $b = Get-ProbeCached $d $m $rk { throw 'must not probe' } -clock { [DateTime]::UtcNow.AddSeconds(40) } -lockWaitSeconds 1 -channel 'c' } finally { $h.Dispose() }
    $a.Ok -and $b.Ok
}
CheckTry 'F2 reachable: Test-MachineReachable on a probe whose Time or DownSince has 20 digits (or is text) does not throw: they read as 0' {
    $now = [DateTime]::UtcNow.Ticks
    (Test-MachineReachable ([pscustomobject]@{ Ok = $false; Time = '99999999999999999999'; DownSince = '1' }) $now 180 0) -is [bool] -and (Test-MachineReachable ([pscustomobject]@{ Ok = $false; Time = 'x'; DownSince = '99999999999999999999' }) $now 180 0) -is [bool] -and
        (Test-MachineReachable ([pscustomobject]@{ Ok = $false; Time = [string]($now - 10 * $sec); DownSince = [string]($now - 500 * $sec) }) $now 180 0) -eq $false
}

# ---- the jumps and the stop marker ----
CheckTry 'F2 jumps: a jumps file whose seconds is no number (or negative) is no account (the jumps start over); a good one is read; Add-Jumps over a bad one starts at the new seconds' {
    $d = New-Dir 'jumps'; $jf = Join-Path $d 'lease\builder.jumps'
    $r = @()
    foreach ($txt in '{"id":"a","seconds":"lots"}', '{"id":"a","seconds":-5}', '{"id":"a","seconds":1e999}', '{"id":"a"}') { [IO.File]::WriteAllText($jf, $txt); $r += ($null -eq (Read-Jumps $d 'builder')) }
    [IO.File]::WriteAllText($jf, '{"id":"a","seconds":"lots"}'); Add-Jumps $d 'builder' 'a' 40
    $good = Read-Jumps $d 'builder'
    @($r | Where-Object { -not $_ }).Count -eq 0 -and $good.Id -eq 'a' -and $good.Seconds -eq 40
}
CheckTry 'F2 stop marker: a marker whose time is text or has 20 digits is no stop (the lease keeps its normal end)' {
    $d = New-Dir 'stopbad'; New-Item -ItemType Directory -Force (Join-Path $d 'stopnow') | Out-Null
    $r = @()
    foreach ($txt in '{"at":"zz"}', '{"at":99999999999999999999}', '{"at":[1]}', 'null') { [IO.File]::WriteAllText((Get-StopNowPath $d 'builder'), $txt); $r += [bool](Get-StopNowAfter $d 'builder' 5) }
    @($r | Where-Object { $_ }).Count -eq 0
}
CheckTry 'F2 numbers: ConvertTo-OptionalTicks reads 18 digits at most (a 19-digit text may be over a long); ConvertTo-TicketTime keeps a double and a long' {
    (ConvertTo-OptionalTicks '999999999999999999') -eq 999999999999999999 -and (ConvertTo-OptionalTicks '9999999999999999999') -eq 0 -and (ConvertTo-OptionalTicks 'x') -eq 0 -and (ConvertTo-TicketTime 6.4e17) -eq 640000000000000000 -and (ConvertTo-TicketTime 5L) -eq 5 -and (ConvertTo-TicketTime 'abc') -eq 0
}

Complete-Tests
