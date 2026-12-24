# The cost of a write of the needs store (lib/job-needs.ps1, docs/needs.md, "Limits"): the time of one write, many writers at once and a reader beside them. These are
# time limits, so test\run.ps1 runs this file alone, after the suites that run side by side. The rest of the store is in needs.test.ps1.
#   powershell -NoProfile -File test\needs-cost.test.ps1
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
. (Join-Path $root 'lib\config.ps1')
. (Join-Path $root 'lib\machines.ps1')
. (Join-Path $root 'lib\job-lib.ps1')
. (Join-Path $root 'lib\job-queue.ps1')
. (Join-Path $root 'lib\job-journal.ps1')
. (Join-Path $root 'lib\job-needs.ps1')
. (Join-Path $PSScriptRoot 'needs-setup.ps1')

# H1: the cost of a write. A store of about 1 MB (700 entries of 10 samples) is cut to the size limit by one write, in well under a second; at the limit a write costs
# about the same. The figures are printed. Two processes writing at the same time both store their sample.
function New-BigFixture([string]$d, $swept, [int]$bytes, [switch]$OldFormat) {
    # the file of a store a write has made (the counter on every sample and entry); -OldFormat: one an older version wrote (no counter: the first write upgrades it)
    $sb = New-Object Text.StringBuilder; [void]$sb.Append('{"schema":"job-needs/1"'); if ($null -ne $swept) { [void]$sb.Append(',"swept":' + $swept) }; [void]$sb.Append(',"entries":[')
    $i = 0
    while ($sb.Length -lt $bytes) {
        $i++; if ($i -gt 1) { [void]$sb.Append(',') }
        $ss = (1..10 | ForEach-Object { '{"t":' + ($t0 + $i * 1000 + $_) + ',"outcome":"ok","sec":120,"peakMemMb":1500,"avgCores":1.25,"peakCores":3.5,"cpuSec":150.5' + $(if (-not $OldFormat) { ',"n":' + ($i * 10 + $_) }) + '}' }) -join ','
        [void]$sb.Append('{"machine":"builder","kind":"exact","key":"cargo test -p crate' + $i + ' --lib probe::filters","class":"unit","used":' + ($t0 + $i * 1000) + $(if (-not $OldFormat) { ',"usedN":' + ($i * 10 + 10) }) + ',"samples":[' + $ss + ']}')
    }
    [void]$sb.Append(']'); if (-not $OldFormat) { [void]$sb.Append(',"seq":' + ($i * 10 + 10)) }; [void]$sb.Append('}'); [IO.File]::WriteAllText((Join-Path $d 'needs.json'), $sb.ToString())
    $i
}
# a time limit is the best of 3 measurements, and of up to 10 when load on the machine made all of them miss it: the limit itself stays
$costs = @()
foreach ($run in 1..10) {
    if ($run -gt 3 -and ($costs | Measure-Object -Minimum).Minimum -lt 300) { break }
    $dB = New-TestRoot; $nBig = New-BigFixture $dB ($t0 + 700000) 1048576
    $sizeBig = (Get-Item (Join-Path $dB 'needs.json')).Length
    $sw = [Diagnostics.Stopwatch]::StartNew(); $okBig = Add-NeedSample $dB (New-S @{ Now = ($t0 + 800000) }); $ms = $sw.ElapsedMilliseconds
    $costs += $ms
    if ($run -eq 1) {
        $sizeAfter = (Get-Item (Join-Path $dB 'needs.json')).Length
        $stBig = Get-Store $dB; $keys = @($stBig.entries | ForEach-Object { $_.key })
        Assert-True ($sizeBig -ge 1048576 -and $nBig -ge 600) "cost: the fixture is a store of $([int]($sizeBig / 1024)) KB, $nBig entries"
        Assert-True ($okBig -and $sizeAfter -le 262144) "cost: one write cuts it to the size limit ($([int]($sizeAfter / 1024)) KB of 256 KB)"
        Assert-True ($keys -contains 'cargo test -p core --lib' -and $keys -contains "cargo test -p crate$nBig --lib probe::filters" -and $keys -notcontains 'cargo test -p crate1 --lib probe::filters') 'cost: the new entry and the most recently used ones stay, the least recently used go'
        Assert-True (@($stBig.entries).Count -lt $nBig -and @($stBig.entries).Count -gt 100) "cost: and about 150 entries are kept (80% of the limit) ($(@($stBig.entries).Count))"
    }
}
Write-Host "info - Add-NeedSample on a 1 MB store: $($costs -join ', ') ms"
Assert-True (($costs | Measure-Object -Minimum).Minimum -lt 300) "cost: a write to a 1 MB store takes under 300 ms (best of $($costs.Count): $(($costs | Measure-Object -Minimum).Minimum) ms)"
$dB = New-TestRoot; [void](New-BigFixture $dB ($t0 + 700000) 262000)
$costs2 = @()
foreach ($run in 1..10) {
    if ($run -gt 3 -and ($costs2 | Measure-Object -Minimum).Minimum -lt 300) { break }
    $sw = [Diagnostics.Stopwatch]::StartNew(); [void](Add-NeedSample $dB (New-S @{ Now = ($t0 + 800000 + $run * 1000) })); $costs2 += $sw.ElapsedMilliseconds
}
Write-Host "info - Add-NeedSample on a store at its limit: $($costs2 -join ', ') ms"
Assert-True (($costs2 | Measure-Object -Minimum).Minimum -lt 300 -and (Get-Item (Join-Path $dB 'needs.json')).Length -le 262144) "cost: a write to a store at its size limit takes under 300 ms (best of $($costs2.Count): $(($costs2 | Measure-Object -Minimum).Minimum) ms) and keeps it under 256 KB"
$dB = New-TestRoot; [void](New-BigFixture $dB $null 1048576 -OldFormat)
$sw = [Diagnostics.Stopwatch]::StartNew(); $okOld = Add-NeedSample $dB (New-S @{ Now = ($t0 + 800000) }); $msOld = $sw.ElapsedMilliseconds
Write-Host "info - Add-NeedSample on a 1 MB store of the old format (the first write after an older version: it numbers every sample once): $msOld ms"
Assert-True ($okOld -and $msOld -lt 3000 -and (Get-Item (Join-Path $dB 'needs.json')).Length -le 262144) "cost: the first write of an older 1 MB store (it numbers every sample once) takes under 3 s ($msOld ms)"

# Fresh processes, as the ends of jobs are: each one loads the library, then writes once. A writer waits for the `go` file (no sleeps to guess a start), so they all
# start together; a reader process spins on the store. Child processes run Windows PowerShell 5.1 (the fast writer).
$dX = New-TestRoot
$childFresh = Join-Path $dX 'fresh-writer.ps1'
Write-TestFile $childFresh @'
param([string]$Lib, [string]$Dir, [string]$Sync, [string]$Me, [long]$NowAt)
. $Lib
[IO.File]::WriteAllText("$Sync\ready-$Me", 'x')
$until = [DateTime]::UtcNow.AddSeconds(120)
while (-not [IO.File]::Exists("$Sync\go") -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 2 }
$at = @{ locked = -1.0 }; $sw = [Diagnostics.Stopwatch]::StartNew()
$script:NeedHook = { param($n, $a) if ($n -eq 'locked') { $at.locked = $sw.Elapsed.TotalMilliseconds } }.GetNewClosure()
$ok = Add-NeedSample $Dir @{ Machine = 'builder'; Os = 'windows'; Class = 'unit'; Key = @{ Exact = "fresh $Me"; Family = "fresh family $Me" }; Outcome = 'ok'; Sec = 30; PeakMb = 800; AvgCores = 1; PeakCores = 1; CpuSec = 30; Now = $NowAt; LockSeconds = 90 }
$total = $sw.Elapsed.TotalMilliseconds
Write-Output ("stored=$ok writer=$script:NeedLastWriter total={0} held={1}" -f [int]$total, [int]($total - $at.locked))
'@
$childReader = Join-Path $dX 'spinning-reader.ps1'
Write-TestFile $childReader @'
param([string]$Lib, [string]$Dir, [string]$Sync)
. $Lib
$p = Join-Path $Dir 'needs.json'
$first = Read-NeedStore $Dir
$reads = 0; $nulls = 0
[IO.File]::WriteAllText("$Sync\reader-ready", $(if ($first) { 'store' } else { 'none' }))
$until = [DateTime]::UtcNow.AddSeconds(150)
while (-not [IO.File]::Exists("$Sync\stop") -and [DateTime]::UtcNow -lt $until) {
    $hit = $script:NeedStoreCache[$p]; if ($hit) { $hit.Stamp = '' }      # the file is opened every round; the last store read stays, as it does for a poll across a rename
    $reads++
    if ($null -eq (Read-NeedStore $Dir)) { $nulls++ }
}
Write-Output "reads=$reads nulls=$nulls"
'@
function Start-TestPs([string]$script, [string[]]$argv, [string]$exe = 'powershell.exe') {
    $psi = New-Object Diagnostics.ProcessStartInfo $exe, ('-NoProfile -ExecutionPolicy Bypass -File "' + $script + '" ' + (($argv | ForEach-Object { '"' + $_ + '"' }) -join ' '))
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    @{ P = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
}
function Wait-TestPs($c, [int]$ms = 180000) {      # the output of a child that ended, 'timeout' (the child is killed, by its pid) when it did not
    if (-not $c.P.WaitForExit($ms)) { try { $c.P.Kill() } catch { }; return 'timeout' }
    $c.P.WaitForExit(); ($c.Out.Result + $c.Err.Result).Trim()
}
function Wait-TestFile([string]$path, [int]$seconds = 120) {
    $until = [DateTime]::UtcNow.AddSeconds($seconds)
    while (-not [IO.File]::Exists($path) -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 5 }
    [IO.File]::Exists($path)
}
$libPath = Join-Path $root 'lib\job-needs.ps1'

# 8 writer processes at the end of their jobs, all released together onto a store at its size limit: every sample is stored, by the fast writer
$dN = New-TestRoot; $syncN = New-TestRoot
[void](New-BigFixture $dN ($t0 + 700000) 262000)
$ws = @(1..8 | ForEach-Object { Start-TestPs $childFresh @($libPath, $dN, $syncN, "$_", "$($t0 + 800000 + $_)") })
$allReady = @(1..8 | ForEach-Object { Wait-TestFile (Join-Path $syncN "ready-$_") }) -notcontains $false
[IO.File]::WriteAllText((Join-Path $syncN 'go'), 'x')
$outs = @($ws | ForEach-Object { Wait-TestPs $_ })
Assert-True $allReady 'fresh writers: all 8 processes were ready before they were released'
Assert-True (@($outs | Where-Object { $_ -match '^stored=True writer=fast ' }).Count -eq 8) "fresh writers: all 8 stored their sample with the fast writer ($(($outs | ForEach-Object { $_ -replace '\s+', ' ' }) -join ' | '))"
$keysN = @((Get-Store $dN).entries | ForEach-Object { $_.key })
Assert-True (@(1..8 | Where-Object { $keysN -contains "fresh $_" -and $keysN -contains "fresh family $_" }).Count -eq 8) 'fresh writers: the store holds the exact and the family entry of each of the 8'
Assert-True ((Get-Item (Join-Path $dN 'needs.json')).Length -le 262144 -and (Get-Bad $dN).Count -eq 0 -and @(Get-ChildItem $dN -Filter 'needs.json.*.tmp').Count -eq 0) 'fresh writers: the store is within its size limit, no .bad, no temp file left'

# one fresh process writing alone to a store at its limit with no sweep due: the cost of a job's end (the figures go to docs/needs.md, "Limits")
$freshMs = @()
foreach ($bytes in 262000, 205000) {      # (262000: over 90% of the limit, so the write also cuts the store to 80%; 205000: about what a cut leaves, the usual write)
    $runs = @(1..3 | ForEach-Object {
        $dOne = New-TestRoot; $syncOne = New-TestRoot; [void](New-BigFixture $dOne ($t0 + 700000) $bytes)
        [IO.File]::WriteAllText((Join-Path $syncOne 'go'), 'x')
        Wait-TestPs (Start-TestPs $childFresh @($libPath, $dOne, $syncOne, "$_", "$($t0 + 800000)"))
    })
    $freshMs += $runs
    Write-Host "info - one fresh process, one write to a $([int]($bytes / 1024)) KB store, no sweep due (total = from the call to its return, held = under the lock): $(($runs | ForEach-Object { $_ -replace '\s+', ' ' }) -join ' | ') ms"
}
Assert-True (@($freshMs | Where-Object { $_ -match '^stored=True writer=fast ' }).Count -eq 6) 'fresh writer: alone, six times, it stores with the fast writer'

# The cost of a write in each interpreter that can run this code: Windows PowerShell 5.1 (this run's own) and, when `pwsh` is on the PATH, PowerShell 7 (it has no fast serializer: every write used to rebuild
# every entry). A writer waits 2 s for the lock, so six that end together all store only when one write holds the lock for about a sixth of that: the time under the lock, best of 3, alone, on a 205 KB store
# (what a cut leaves), must be 330 ms or less. Then six fresh processes released together onto the store all store (a long lock wait here: the bound above is what makes the default 2 s enough).
$costExes = [ordered]@{ 'Windows PowerShell' = 'powershell.exe' }
$pw7 = Get-Command pwsh -ErrorAction SilentlyContinue
if ($pw7) { $costExes['pwsh'] = $pw7.Source } else { Write-Host 'skip - pwsh is not on the PATH: the PowerShell 7 write-cost test is skipped (the Windows PowerShell one runs)' }
foreach ($label in $costExes.Keys) {
    $exeC = $costExes[$label]
    $heldMs = @()
    foreach ($run in 1..10) {
        if ($run -gt 3 -and ($heldMs | Measure-Object -Minimum).Minimum -le 330) { break }
        $dOne = New-TestRoot; $syncOne = New-TestRoot; [void](New-BigFixture $dOne ($t0 + 700000) 205000)
        [IO.File]::WriteAllText((Join-Path $syncOne 'go'), 'x')
        $o = Wait-TestPs (Start-TestPs $childFresh @($libPath, $dOne, $syncOne, "$run", "$($t0 + 800000)") $exeC)
        $heldMs += $(if ($o -match '^stored=True .* held=(\d+)$') { [int]$Matches[1] } else { Write-Host "info - $label writer: $o"; 99999 })
    }
    Write-Host "info - $label : one fresh process, one write to a 205 KB store, time under the lock: $($heldMs -join ', ') ms"
    Assert-True (($heldMs | Measure-Object -Minimum).Minimum -le 330) "write cost ($label): a write to a 205 KB store holds the lock for 330 ms or less (best of $($heldMs.Count): $(($heldMs | Measure-Object -Minimum).Minimum) ms), so six writers fit the 2 s lock wait"
    $dSix = New-TestRoot; $syncSix = New-TestRoot; [void](New-BigFixture $dSix ($t0 + 700000) 205000)
    $six = @(1..6 | ForEach-Object { Start-TestPs $childFresh @($libPath, $dSix, $syncSix, "$_", "$($t0 + 800000 + $_)") $exeC })
    $readySix = @(1..6 | ForEach-Object { Wait-TestFile (Join-Path $syncSix "ready-$_") }) -notcontains $false
    [IO.File]::WriteAllText((Join-Path $syncSix 'go'), 'x')
    $outSix = @($six | ForEach-Object { Wait-TestPs $_ })
    $keysSix = @((Get-Store $dSix).entries | ForEach-Object { $_.key })
    Assert-True ($readySix -and @($outSix | Where-Object { $_ -match '^stored=True ' }).Count -eq 6 -and @(1..6 | Where-Object { $keysSix -contains "fresh $_" }).Count -eq 6 -and (Get-Item (Join-Path $dSix 'needs.json')).Length -le 262144) "write cost ($label): six fresh processes released together onto a 205 KB store all store their sample, the store stays within its size"
}

# a reader spinning on the store (it opens the file every round) while 100 writes happen: no write is lost to a sharing violation, and the reader never gets nothing
$dRace = New-TestRoot; $syncRace = New-TestRoot
[void](Add-NeedSample $dRace (New-S))
$rdr = Start-TestPs $childReader @($libPath, $dRace, $syncRace)
$rdrReady = Wait-TestFile (Join-Path $syncRace 'reader-ready')
$storedRace = 0
foreach ($i in 1..100) { if (Add-NeedSample $dRace (New-S @{ Now = ($t0 + $i); Key = @{ Exact = "race $i"; Family = 'race family' } })) { $storedRace++ } }
[IO.File]::WriteAllText((Join-Path $syncRace 'stop'), 'x')
$rdrOut = Wait-TestPs $rdr 60000
Write-Host "info - the spinning reader: $rdrOut"
Assert-True ($rdrReady -and $rdrOut -match '^reads=(\d+) nulls=(\d+)$' -and [int]$Matches[1] -gt 0) 'reader race: the reader process ran next to the writes'
Assert-True ($rdrOut -match 'nulls=0$') 'reader race: the reader never got nothing once the store existed'
Assert-Equal $storedRace 100 'reader race: all 100 writes were stored (a reader never makes the rename fail)'
$keysRace = @((Get-Store $dRace).entries | ForEach-Object { $_.key })
Assert-True (@(1..100 | Where-Object { $keysRace -contains "race $_" }).Count -eq 100) 'reader race: ... and all 100 entries are in the store'

Complete-Tests
