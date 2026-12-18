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
. (Join-Path $root 'lib\job-needs.ps1')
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
    $h = @{ MemGb = 32; Threads = 16 }
    $mb = New-MachineObject 'builder' @{ Transport = 'ssh'; Alias = 'b'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 4; MemGb = 32; Threads = 16 } (Test-MachineConfig 'builder' @{ Transport = 'ssh'; Alias = 'b'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 4; MemGb = 32; Threads = 16 }) $false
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
Close-Lease $goodLease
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
CheckTry 'round 2 probe cache: Free.ProbeSeconds written as text is the default (30 s): no throw, and a fresh file is reused' {
    $d = New-Dir 'probe-ttltext'; $m = [pscustomobject]@{ Name = 'builder' }; $probeCount.N = 0
    $rkT = @{ Free = @{ ProbeSeconds = '30s' } }
    $a = Get-ProbeCached $d $m $rkT $okp; $b = Get-ProbeCached $d $m $rkT $okp
    $a.Ok -and $b.Ok -and $probeCount.N -eq 1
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
    foreach ($txt in '{"id":"a","seconds":"lots"}', '{"id":"a","seconds":-5}', '{"id":"a","seconds":1e999}', '{"id":"a"}', '{"accounts":{"a":"lots"}}', '{"accounts":{"a":-5,"b":1e999}}', '{"accounts":"x"}', '{"accounts":{}}') { [IO.File]::WriteAllText($jf, $txt); $r += ($null -eq (Read-Jumps $d 'builder')) }
    [IO.File]::WriteAllText($jf, '{"id":"a","seconds":"lots"}'); Add-Jumps $d 'builder' 'a' 40
    $good = Read-Jumps $d 'builder'
    [IO.File]::WriteAllText($jf, '{"accounts":{"a":"lots","b":30}}'); $part = Read-Jumps $d 'builder'
    @($r | Where-Object { -not $_ }).Count -eq 0 -and $good.Count -eq 1 -and $good['a'] -eq 40 -and $part.Count -eq 1 -and $part['b'] -eq 30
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
CheckTry 'round 2 numbers: ConvertTo-BoundedNumber gives a finite number within its range, else $null (text, NaN, an infinity, 1e300, a list, a flag, nothing); ConvertTo-NumberOrDefault the default for those' {
    $bad = @('x', 'NaN', '1e300', '-1e300', 3000000000, [double]::NaN, [double]::PositiveInfinity, @(1, 2), @{ a = 1 }, $true, '', $null, -5)
    $r = @(); foreach ($v in $bad) { $r += ($null -eq (ConvertTo-BoundedNumber $v 0 100)) }
    @($r | Where-Object { -not $_ }).Count -eq 0 -and (ConvertTo-BoundedNumber '42' 0 100) -eq 42 -and (ConvertTo-BoundedNumber 7.5 0 100) -eq 7.5 -and (ConvertTo-BoundedNumber 100 0 100) -eq 100 -and
        (ConvertTo-NumberOrDefault '2m' 120) -eq 120 -and (ConvertTo-NumberOrDefault 'NaN' 5) -eq 5 -and (ConvertTo-NumberOrDefault '30' 120) -eq 30 -and (ConvertTo-NumberOrDefault $null 7) -eq 7
}

# ---- round 2: wrong-typed numbers in a probe or lease file (the audit's fuzz matrix): no reader of a waiting job throws on any of them ----
$h = @{ Transport = 'ssh'; Alias = 'b'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 4; MemGb = 32; Threads = 32 }
$mbF = New-MachineObject 'builder' $h (Test-MachineConfig 'builder' $h) $false
$K0F = Import-Ranking (Join-Path $PSScriptRoot 'fixtures\ranking.psd1')
$deskF = New-DispatcherMachine $K0F 'C:\w'
$allF = @($mbF, $deskF); $KF = Expand-RankingForMachines $K0F $allF
$myStart = Get-ProcessStart $PID
$vals = [ordered]@{ big = 1e300; nbig = -1e300; sbig = '1e300'; i33 = 3000000000; neg = -5; bool = $true; arr = @(1, 2); obj = @{ a = 1 }; empty = ''; text = 'x'; nul = $null; nan = 'NaN' }
$chain = {
    param($dir)
    $now = Get-Date; $nowT = $now.ToUniversalTime().Ticks
    Set-RankingNeedStore $KF $dir
    $probeFn = { param($m) [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = '20'; CpuPct = '5'; Runners = '0'; Heavy = ''; Runs = @(); Cpus = '32'; MemTotalGb = '32' } }
    $probe = Get-ProbeCached $dir $mbF $KF $probeFn
    $held = @(Get-HeldLeases $dir 'builder'); $closed = @(Get-ClosedLeases $dir 'builder')
    $f = Get-MachineFree $probe '' $held.Count $KF $now $mbF
    [void](Test-MachineReachable $probe $nowT 180 0)
    $room = Get-MachineRoom $probe $held $mbF $KF $closed $null
    $tickets = @(Get-Tickets $dir | Where-Object { -not $_.Running })
    foreach ($t in $tickets) { [void](Get-CapableMachines $t.Class @('builder', 'desktop') $KF @($t.Exclude) "$($t.Only)" (Get-TicketPinned $t)) }
    $own = [pscustomobject]@{ Id = 'zz-own'; Time = $nowT; Pid = $PID; Start = $myStart; Worktree = 'wo'; Class = 'gate'; Group = ''; Only = ''; Pinned = @(); Exclude = @(); Running = $false; Turn = 0 }
    $tickets = @($tickets) + $own
    $st = [pscustomobject]@{ Name = 'builder'; Free = $f.Free; FreeSlots = [Math]::Max(0, [int]$room.Cap - [int]$room.Jobs); Reachable = $true; Worktrees = @(Get-SharedWorktrees $held 'builder' $KF); Machine = $mbF; Room = $room; DispatcherHold = ''; Leases = @($held); Jumps = (Read-Jumps $dir 'builder') }
    $states = @($st, [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @(); Machine = $deskF; Room = (Get-MachineRoom $null @() $deskF $KF); DispatcherHold = ''; Leases = @(); Jumps = $null })
    [void](Get-AssignmentSignature $tickets $states @('builder', 'desktop') $nowT $null)
    [void](Get-Assignments $tickets $states $KF @('builder', 'desktop') $now $null @{} '' 'zz-own')
    [void](Get-TicketOrder $tickets)
    [void](Get-StopNowAfter $dir 'builder' $nowT)
}
$fuzzFails = New-Object Collections.ArrayList; $fuzzRuns = 0
$fuzz1 = { param($label, $dir) $script:fuzzRuns++; try { & $chain $dir } catch { [void]$fuzzFails.Add("$label : $($_.Exception.Message) @ $($_.InvocationInfo.ScriptLineNumber)") } }
$baseLease = { [ordered]@{ pid = $PID; start = $myStart; slot = 1; ticket = 'tk1'; class = 'test'; memGb = 6; threads = 16; grant = 16; exclusive = $false; admitted = ([DateTime]::UtcNow.Ticks - 300e7); from = 'class'; runs = 0; run = 'run1'; worktree = 'w9' } }
foreach ($fld in 'pid', 'start', 'class', 'memGb', 'threads', 'grant', 'exclusive', 'admitted', 'from', 'runs', 'run', 'worktree', 'closed') {
    foreach ($vk in $vals.Keys) {
        foreach ($closedV in $false, $true) {
            $dd = New-Dir ('fz' + $fuzzRuns); $rec = & $baseLease
            if ($closedV) { $rec['closed'] = [DateTime]::UtcNow.Ticks - 10e7 }
            $rec[$fld] = $vals[$vk]
            [IO.File]::WriteAllText((Join-Path $dd 'lease\builder-1.lease'), ($rec | ConvertTo-Json -Compress))
            & $fuzz1 "lease$(if ($closedV) { '(closed)' }) $fld=$vk" $dd
        }
    }
}
$baseProbe = { param($age) $t = [DateTime]::UtcNow.Ticks - [long]($age * 1e7); [ordered]@{ Time = $t; ProbeStart = $t - 2e7; DownSince = 0; Ok = $true; PrevCpuPct = '5'; IdleCpuPct = '3'; IdleCpuAt = $t - 100e7; Settling = ''; SettleFrom = ''; TailSeconds = ''; Rustc = 'R'; Toolchains = @{}; ToolchainTimes = @{}; FreeGb = '100'; MemFreeGb = '20'; CpuPct = '5'; Busy = ''; Ac = ''; Runners = '1'; Heavy = ''; HeavyHeap = ''; HeavyCpu = ''; Host = 'b'; MemTotalGb = '32'; Cpus = '32'; Error = ''; CommitFreeGb = '30'; MemPressure = ''; Runs = @(@{ Id = 'run1'; MemMb = 1000; PeakMb = 2000; Cores30 = 4; RunSec = 300 }) } }
foreach ($fld in 'Time', 'ProbeStart', 'DownSince', 'Ok', 'PrevCpuPct', 'IdleCpuPct', 'IdleCpuAt', 'Settling', 'SettleFrom', 'TailSeconds', 'Rustc', 'Toolchains', 'ToolchainTimes', 'FreeGb', 'MemFreeGb', 'CpuPct', 'Busy', 'Ac', 'Runners', 'Heavy', 'HeavyHeap', 'HeavyCpu', 'MemTotalGb', 'Cpus', 'CommitFreeGb', 'MemPressure', 'Runs', 'Runs.MemMb', 'Runs.PeakMb', 'Runs.Cores30', 'Runs.RunSec', 'Runs.Id') {
    foreach ($vk in $vals.Keys) {
        foreach ($age in 1, 3600) {
            $dd = New-Dir ('fz' + $fuzzRuns); $p = & $baseProbe $age
            if ($fld -like 'Runs.*') { $p.Runs[0][$fld.Substring(5)] = $vals[$vk] } else { $p[$fld] = $vals[$vk] }
            [IO.File]::WriteAllText((Join-Path $dd 'probe-builder.json'), ($p | ConvertTo-Json -Compress -Depth 5))
            $rec = & $baseLease; [IO.File]::WriteAllText((Join-Path $dd 'lease\builder-1.lease'), ($rec | ConvertTo-Json -Compress))
            & $fuzz1 "probe(age $age) $fld=$vk" $dd
        }
    }
}
$baseTicket = { [ordered]@{ Id = 'tk2'; Pid = $PID; Start = $myStart; Time = [DateTime]::UtcNow.Ticks - 30e7; Turn = 0; Worktree = 'w2'; Class = 'test'; Group = ''; Only = ''; Pinned = @(); Exclude = @(); Running = $false; Command = @('x'); NeedKey = @{ Exact = 'e'; Family = 'f' }; Toolchain = '-'; Channel = '' } }
foreach ($fld in 'Worktree', 'Class', 'Group', 'Only', 'Pinned', 'Exclude', 'Running', 'Command', 'NeedKey', 'Toolchain', 'Channel', 'Turn', 'Time', 'SameRetries') {
    foreach ($vk in $vals.Keys) {
        $dd = New-Dir ('fz' + $fuzzRuns); $t = & $baseTicket; $t[$fld] = $vals[$vk]
        [IO.File]::WriteAllText((Join-Path $dd 'queue\tk2.json'), ($t | ConvertTo-Json -Compress -Depth 5))
        & $fuzz1 "ticket $fld=$vk" $dd
    }
}
foreach ($vk in $vals.Keys) {
    $dd = New-Dir ('fz' + $fuzzRuns); [IO.File]::WriteAllText((Join-Path $dd 'lease\builder.jumps'), (@{ id = 'tk2'; seconds = $vals[$vk] } | ConvertTo-Json -Compress)); & $fuzz1 "jumps seconds=$vk" $dd
    $dd = New-Dir ('fz' + $fuzzRuns); [IO.File]::WriteAllText((Join-Path $dd 'lease\builder.jumps'), (@{ id = $vals[$vk]; seconds = 5 } | ConvertTo-Json -Compress)); & $fuzz1 "jumps id=$vk" $dd
    $dd = New-Dir ('fz' + $fuzzRuns); New-Item -ItemType Directory -Force (Join-Path $dd 'stopnow') | Out-Null; [IO.File]::WriteAllText((Join-Path $dd 'stopnow\builder.json'), (@{ at = $vals[$vk]; reason = 'x' } | ConvertTo-Json -Compress)); & $fuzz1 "stopnow at=$vk" $dd
}
CheckTry "round 2 fuzz: $fuzzRuns rounds of wrong-typed numbers and fields in lease, closed lease, probe, ticket, jumps and stop files through the readers and the assignment: none throws ($($fuzzFails.Count) did: $(@($fuzzFails | Select-Object -First 3) -join ' | '))" { $fuzzRuns -gt 1000 -and $fuzzFails.Count -eq 0 }
CheckTry 'round 2 fuzz: a probe with a FreeGb that is no number makes no disk check; a lease with threads or memGb that is text reads as missing (the default need), CpuPct 150 is no reading' {
    $now = Get-Date
    $noDisk = Get-MachineFree ([pscustomobject]@{ Ok = $true; FreeGb = 'lots'; Busy = ''; Ac = '' }) '' 0 $KF $now $mbF
    $lowDisk = Get-MachineFree ([pscustomobject]@{ Ok = $true; FreeGb = '5'; Busy = ''; Ac = '' }) '' 0 $KF $now $mbF
    $room = Get-MachineRoom ([pscustomobject]@{ Ok = $true; CpuPct = '150'; MemFreeGb = 'x'; Runners = '1e300'; ProbeStart = [DateTime]::UtcNow.Ticks; Cpus = '32'; MemTotalGb = '32' }) @([pscustomobject]@{ memGb = 'x'; threads = '1e300'; grant = 'NaN'; class = 'test'; exclusive = $false; admitted = [DateTime]::UtcNow.Ticks; pid = $PID; start = $myStart }) $mbF $KF
    $noDisk.Free -and -not $lowDisk.Free -and $null -eq $room.CpuPct -and $null -eq $room.MemFreeGb -and $room.Orphans -eq 0
}

# ---- round 2: a machine file that is half written is not absent: its jobs wait, they do not go to the dispatcher ----
CheckTry 'round 2 placement: a machine whose file is invalid but young (Settling) stays among the placement names, one whose file is invalid for good, or which is disabled, does not; no class goes to the dispatcher meanwhile' {
    $mdir = Join-Path $td 'machines-cfg'; New-Item -ItemType Directory -Force "$mdir\machines" | Out-Null
    [IO.File]::WriteAllText("$mdir\machines\builder.psd1", "@{ Transport = 'ssh'; Alias = 'b'; Os = 'win")
    $now = Get-Date
    $cfg = Get-MachinesConfig $mdir $now 'desktop'; $bm = $cfg.Machines['builder']
    $all = @($bm, $deskF); $KP = Expand-RankingForMachines $K0F $all
    $names = @(Get-PlacementNames $all @{} $now 600)
    $nowT = $now.ToUniversalTime().Ticks
    $dState = [pscustomobject]@{ Name = 'desktop'; Free = $true; FreeSlots = 1; Reachable = $true; Worktrees = @(); Machine = $deskF; Room = (Get-MachineRoom $null @() $deskF $KP); DispatcherHold = ''; Leases = @(); Jumps = $null }
    $to = @()
    foreach ($cls in 'window', 'timing', 'stress', 'test', 'gate') {
        $tk = [pscustomobject]@{ Id = "t-$cls"; Time = $nowT - 5e7; Pid = $PID; Start = 1; Worktree = 'w1'; Class = $cls; Group = ''; Only = ''; Pinned = @(); Exclude = @(); Running = $false }
        $a = Get-Assignments @($tk) @($dState) $KP $names $now $null @{}
        $to += "$($a.Assign["t-$cls"])"
    }
    # the file settles: it is still invalid 30 s later: permanent, the machine is absent and the dispatcher takes over
    $later = $now.AddSeconds(30); (Get-Item "$mdir\machines\builder.psd1").LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-5)
    $cfg2 = Get-MachinesConfig $mdir $later 'desktop'; $bm2 = $cfg2.Machines['builder']
    $names2 = @(Get-PlacementNames @($bm2, $deskF) @{} $later 600)
    $bm.Settling -and ($names -join ',') -eq 'builder,desktop' -and (@($to | Where-Object { $_ }).Count -eq 0) -and -not $bm2.Settling -and ($names2 -join ',') -eq 'desktop'
}

# ---- round 2: the parse of a ticket or a lease file is kept per text, never past a change ----
CheckTry 'round 2 parse cache: Get-Tickets and Read-LeaseRecords return what the file says now (a rewritten file is parsed again, the same text is not), and a copy: changing a returned object changes the next read in no way' {
    $d = New-Dir 'parsecache'
    $mk = { param($cls) [IO.File]::WriteAllText((Join-Path $d 'queue\p1.json'), (@{ Id = 'p1'; Time = [DateTime]::UtcNow.Ticks; Pid = $PID; Start = (Get-ProcessStart $PID); Worktree = 'w'; Class = $cls; Running = $false } | ConvertTo-Json -Compress)) }
    & $mk 'test'; $a = @(Get-Tickets $d); $a[0].Class = 'mutated'; $b = @(Get-Tickets $d)
    & $mk 'gate'; $c = @(Get-Tickets $d)
    $lf = Join-Path $d 'lease\builder-1.lease'
    [IO.File]::WriteAllText($lf, '{"pid":1,"start":1,"class":"test","closed":5}'); $l1 = @(Read-LeaseRecords $d 'builder'); $l1[0].class = 'mutated'; $l2 = @(Read-LeaseRecords $d 'builder')
    [IO.File]::WriteAllText($lf, '{"pid":1,"start":1,"class":"gate","closed":5}'); $l3 = @(Read-LeaseRecords $d 'builder')
    $a[0].Class -eq 'mutated' -and $b[0].Class -eq 'test' -and $c[0].Class -eq 'gate' -and $l2[0].class -eq 'test' -and $l3[0].class -eq 'gate' -and $l2[0].leaseFile -eq $lf
}

# ---- round 2: the shared assignment of a round (queue\assign.json) ----
CheckTry 'round 2 shared round: the first process works the round out and writes it; a second with the same signature reads it (no work) and gets the same assignment, reasons and estimates (an infinite one and a missing one too)' {
    $d = New-Dir 'shared1'; $n = @{ N = 0 }
    $compute = { param($est) $n.N++; $est['t1|builder'] = @{ Machine = 'builder'; Seconds = [double]::PositiveInfinity }; $est['t2|builder,desktop'] = $null; $est['t3|desktop'] = @{ Machine = 'desktop'; Seconds = 12.5 }
        @{ Assign = @{ t1 = 'builder' }; Why = @{ t1 = @{}; t2 = @{ builder = 'full: 2 of 2 jobs'; desktop = "waits for it's turn" } }; Hold = @{ builder = @{ Id = 't2' } }; Jumped = @{} } }.GetNewClosure()
    $a = Get-SharedRound $d 'sig-one' $compute
    $b = Get-SharedRound $d 'sig-one' $compute
    $c = Get-SharedRound $d 'sig-two' $compute
    $n.N -eq 2 -and -not $a.Shared -and $b.Shared -and $c.Shared -eq $false -and $b.Res.Assign['t1'] -eq 'builder' -and $b.Res.Why['t2']['builder'] -eq 'full: 2 of 2 jobs' -and $b.Res.Why['t2']['desktop'] -eq "waits for it's turn" -and $b.Res.Why.ContainsKey('t1') -and
        [double]::IsInfinity([double]$b.Est['t1|builder'].Seconds) -and $b.Est.ContainsKey('t2|builder,desktop') -and $null -eq $b.Est['t2|builder,desktop'] -and $b.Est['t3|desktop'].Seconds -eq 12.5 -and $b.Est['t3|desktop'].Machine -eq 'desktop'
}
CheckTry 'round 2 shared round: a torn, empty or wrong-typed assign.json is no answer (the round is worked out and the file written again); the file is no ticket (Get-Tickets reads past it, no warning)' {
    $d = New-Dir 'shared2'; $n = @{ N = 0 }; $compute = { param($est) $n.N++; @{ Assign = @{ t1 = 'builder' }; Why = @{}; Hold = @{}; Jumped = @{} } }.GetNewClosure()
    $f = Join-Path $d 'queue\assign.json'; $r = $true
    foreach ($txt in '{"Sig":', '', 'null', '[1,2]', '{"Sig":"another round","Assign":[{"Id":"t1","Machine":"mini"}],"Why":[],"Est":[]}') {
        [IO.File]::WriteAllText($f, $txt); $before = $n.N
        $x = Get-SharedRound $d 'sig-x' $compute
        if ($n.N -ne $before + 1 -or $x.Res.Assign['t1'] -ne 'builder') { $r = $false }
    }
    $out = @(Get-Tickets $d 6>&1)
    $r -and $out.Count -eq 0 -and (Test-Path $f)
}
CheckTry 'round 2 shared round: a process that cannot get the lock (another works the round out) waits for the file at most Get-SharedRoundWaitMs, then works it out itself; with the lock held, a file that has its round is used at once' {
    $d = New-Dir 'shared3'; $n = @{ N = 0 }; $compute = { param($est) $n.N++; @{ Assign = @{ t1 = 'builder' }; Why = @{}; Hold = @{}; Jumps = @{} } }.GetNewClosure()
    $realWait = ${function:Get-SharedRoundWaitMs}; Set-Item function:Get-SharedRoundWaitMs { 400 }
    $held = New-Object IO.FileStream (Join-Path $d 'queue\assign.lock'), 'OpenOrCreate', 'ReadWrite', 'None'
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew(); $a = Get-SharedRound $d 'sig-w' $compute; $took = $sw.ElapsedMilliseconds
        # the holder writes its answer while a second waiter polls: that one reads it and works nothing out
        Write-SharedAssignment $d (Get-TextHash 'sig-w2') @{ Assign = @{ t9 = 'mini' }; Why = @{} } @{}
        $b = Get-SharedRound $d 'sig-w2' $compute
    } finally { $held.Dispose(); Set-Item function:Get-SharedRoundWaitMs $realWait }
    $n.N -eq 1 -and -not $a.Shared -and $took -ge 350 -and $b.Shared -and $b.Res.Assign['t9'] -eq 'mini'
}
CheckTry 'round 2 shared round: an assign.json that cannot be written (a folder in its place) is no failure: the round is worked out and returned' {
    $d = New-Dir 'shared4'; New-Item -ItemType Directory (Join-Path $d 'queue\assign.json') | Out-Null; $n = @{ N = 0 }
    $x = Get-SharedRound $d 'sig-y' ({ param($est) $n.N++; @{ Assign = @{ t1 = 'builder' }; Why = @{}; Hold = @{}; Jumped = @{} } }.GetNewClosure())
    $x.Res.Assign['t1'] -eq 'builder' -and $n.N -eq 1
}
CheckTry 'M1 (round 3): the shared round is keyed by the ranking too: two rankings (two projects, two branches) with the same files have different signatures, so B works its own round out instead of reading A''s answer; the same ranking, the needs store the loop attaches and a copy of the ranking sign alike' {
    $fx = Join-Path $PSScriptRoot 'fixtures\ranking.psd1'
    $ka = Import-Ranking $fx; $kb = Import-Ranking $fx; $kb.Classes['bonly'] = @{ builder = @{ Run = 60; Sync = 3 } }; $kb.Needs['bonly'] = @{ MemGb = 2; Share = 0.25 }
    $kc = Import-Ranking $fx; $kc.Free.MinFreeGb = 33
    $sa = Get-RankingSignature $ka; $sb = Get-RankingSignature $kb; $sc = Get-RankingSignature $kc
    $nowT = [DateTime]::UtcNow.Ticks; $names = @('builder', 'desktop')
    $gA = Get-AssignmentSignature @() @() $names $nowT $null $sa; $gB = Get-AssignmentSignature @() @() $names $nowT $null $sb
    $ka2 = Import-Ranking $fx; $ka2.NeedStore = @{ Anything = 1 }; $ka2.Hooks = @{ X = { 1 } }
    $d = New-Dir 'm1'; $n = @{ A = 0; B = 0 }
    $ra = Get-SharedRound $d $gA ({ param($est) $n.A++; @{ Assign = @{ a1 = 'builder' }; Why = @{}; Hold = @{}; Jumped = @{} } }.GetNewClosure())
    $rb = Get-SharedRound $d $gB ({ param($est) $n.B++; @{ Assign = @{ b1 = 'builder' }; Why = @{}; Hold = @{}; Jumped = @{} } }.GetNewClosure())
    $rb2 = Get-SharedRound $d $gB ({ param($est) throw 'B computed twice' })
    $saved = $env:MQ_HOLD_SECONDS
    try { $env:MQ_HOLD_SECONDS = '5'; $sEnv = Get-RankingSignature $ka } finally { if ($null -eq $saved) { Remove-Item Env:MQ_HOLD_SECONDS -ErrorAction SilentlyContinue } else { $env:MQ_HOLD_SECONDS = $saved } }
    $sa -ne $sb -and $sa -ne $sc -and $gA -ne $gB -and (Get-RankingSignature (Import-Ranking $fx)) -eq $sa -and (Get-RankingSignature $ka2) -eq $sa -and $sEnv -ne $sa -and
        -not $ra.Shared -and -not $rb.Shared -and $n.A -eq 1 -and $n.B -eq 1 -and $rb.Res.Assign.ContainsKey('b1') -and -not $rb.Res.Assign.ContainsKey('a1') -and $rb2.Shared -and $rb2.Res.Assign.ContainsKey('b1') }
CheckTry 'N2 (round 4): two rankings on one jobs folder keep their own shared answers: queue\assign-<hash8>.json per ranking, each read back by its own (a second look is shared), neither overwritten by the other; Get-Tickets reads past them; the file of a ranking nobody waits with for an hour goes' {
    $fx = Join-Path $PSScriptRoot 'fixtures\ranking.psd1'
    $ka = Import-Ranking $fx; $kb = Import-Ranking $fx; $kb.Free.MinFreeGb = 33
    $ha = Get-RankingSignature $ka; $hb = Get-RankingSignature $kb
    $d = New-Dir 'n2'; $n = @{ A = 0; B = 0 }
    $ca = { param($est) $n.A++; @{ Assign = @{ a1 = 'builder' }; Why = @{}; Hold = @{}; Jumped = @{} } }.GetNewClosure()
    $cb = { param($est) $n.B++; @{ Assign = @{ b1 = 'builder' }; Why = @{}; Hold = @{}; Jumped = @{} } }.GetNewClosure()
    $a1 = Get-SharedRound $d 'same-sig' $ca $ha; $b1 = Get-SharedRound $d 'same-sig' $cb $hb
    $a2 = Get-SharedRound $d 'same-sig' $ca $ha; $b2 = Get-SharedRound $d 'same-sig' $cb $hb
    $files = @(Get-ChildItem (Join-Path $d 'queue') -Filter 'assign-*.json' | ForEach-Object { $_.Name })
    $out = @(Get-Tickets $d 6>&1)
    $old = Join-Path $d "queue\assign-$($hb.Substring(0, 8)).json"; (Get-Item $old).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-2)
    $keep = Join-Path $d 'queue\assign.json'; [IO.File]::WriteAllText($keep, '{}'); (Get-Item $keep).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-2)
    Remove-StaleTemp $d
    $ha.Substring(0, 8) -ne $hb.Substring(0, 8) -and $files.Count -eq 2 -and $files -contains "assign-$($ha.Substring(0, 8)).json" -and $files -contains "assign-$($hb.Substring(0, 8)).json" -and
        $n.A -eq 1 -and $n.B -eq 1 -and -not $a1.Shared -and -not $b1.Shared -and $a2.Shared -and $b2.Shared -and $a2.Res.Assign.ContainsKey('a1') -and $b2.Res.Assign.ContainsKey('b1') -and -not $b2.Res.Assign.ContainsKey('a1') -and
        $out.Count -eq 0 -and -not (Test-Path $old) -and (Test-Path (Join-Path $d "queue\assign-$($ha.Substring(0, 8)).json")) -and (Test-Path $keep) }
# M3 (round 4): the brief's suspected cause (a swap that meets readers) did not hold up: with 40 waiters the probe file was written in 15 ms on average, never failing. A write that does fail is said once.
CheckTry 'M3: a probe file that cannot be written (Write-AtomicText throws) still returns the probe answer, and says so once per process (a warning line naming the machine and the cause), not at every probe' {
    $d = New-Dir 'm3c'; $rk = @{ Free = @{ ProbeSeconds = 0 } }; $mm = [pscustomobject]@{ Name = 'builder' }
    $probeFn = { param($m) [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = '28'; CpuPct = '5'; Runners = '0'; Heavy = ''; Runs = @(); Cpus = '32'; MemTotalGb = '32' } }
    $realAtomic = ${function:Write-AtomicText}; $script:ProbeWriteWarned = $false
    ${function:Write-AtomicText} = { param([string]$path, [string]$text, [int]$tries = 80) throw (New-Object IO.IOException 'The process cannot access the file because it is being used by another process.') }
    try { $all = @(& { 1..3 | ForEach-Object { Get-ProbeCached $d $mm $rk $probeFn } } 6>&1) } finally { ${function:Write-AtomicText} = $realAtomic }
    $says = @($all | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { "$_" })
    $probes = @($all | Where-Object { $_ -isnot [Management.Automation.InformationRecord] })
    $probes.Count -eq 3 -and $probes[0].Ok -and $probes[2].CpuPct -eq '5' -and $says.Count -eq 1 -and $says[0] -like '*WARNING*probe file of builder cannot be written*not shared*being used by another process*' }

Complete-Tests
