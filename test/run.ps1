# Runs every test\*.test.ps1, each in its own PowerShell process (no state shared between files), several at once, and prints the totals. A suite's output
# is printed AS IT RUNS, line by line, never held back until the suite ends: a queue that watches a run for silence (mq remote's -NoProgress, a person at
# the console) sees a long suite working. With several at once every line starts with its suite's name. At the end: the time of each suite (slowest
# first), the output of each failed suite again (without its `ok` lines), the totals.
#   powershell -NoProfile -File test\run.ps1 [-Name config,machines] [-Jobs n] [-Shard i/n] [-Dir <folder with *.test.ps1 files>]
# -Jobs: suites at once (default: half the threads, at most one per free GB of memory: a suite starts many processes, and a worker runs other jobs beside this one); 1 runs them one after another.
# -Shard 2/4: only the second of four parts of the suites, balanced by the weights below (every suite is in exactly one part).
# Exit 0 when every file passes. The node tests (node --test) are a separate entry, see CONTRIBUTING.md.
#   -Fault adds the fault-injection suite (fault.test.ps1: real processes, about 10 minutes, docs/fault-injection.md); -Name fault runs it alone. Every audit round runs it.
param([string[]]$Name = @(), [string]$Dir = '', [switch]$Fault, [int]$Jobs = 0, [string]$Shard = '')
$Name = @($Name -split ',' | Where-Object { $_ })      # `powershell -File` hands `-Name a,b` over as one string
$here = if ($Dir) { $Dir } else { $PSScriptRoot }
$exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$files = @(Get-ChildItem -LiteralPath $here -Filter '*.test.ps1' -File | Sort-Object Name | Where-Object { ($Fault -or $Name -contains 'fault' -or $_.Name -ne 'fault.test.ps1') -and (-not $Name.Count -or $Name -contains $_.Name.Replace('.test.ps1', '')) })
# Rough seconds of the slow suites: the longest start first and -Shard balances by them. A suite not listed counts 30.
$weight = @{ 'fault' = 600
    'remote-local-sync' = 220; 'remote-local-negotiation' = 210; 'remote-local-audit' = 205; 'parity' = 200; 'job-duty-recovery' = 190; 'remote-local-lease' = 180; 'remote-local-audit-stop' = 180
    'job' = 180; 'job-duty-classes' = 175; 'job-duty-shared' = 175; 'remote-local-submodule' = 170; 'remote-local-agent' = 165; 'remote-local-stop' = 165; 'job-duty-clock-repeat' = 160
    'job-duty-sim' = 150; 'job-duty-clock' = 135; 'job-main' = 130; 'job-duty-loop' = 120; 'job-state-files' = 120; 'remote-local-hang' = 120; 'job-duty-load' = 115; 'job-duty-tail' = 110
    'remote-local-prune' = 110; 'remote-local-refs' = 110; 'remote-local-runner' = 110; 'remote-local-run' = 105; 'remote-local-watchdog' = 105; 'remote-local-disable' = 90; 'job-object' = 75; 'needs' = 70; 'needs-cost' = 40; 'machines' = 65 }
# Suites that look at every process of the machine (not only their own) or check a time limit: they run after the others, one at a time.
$alone = @('needs-cost', 'remote-local-gc-bound', 'remote-local-stale-lock')
$cost = { param($f) $n = $f.Name.Replace('.test.ps1', ''); if ($weight.ContainsKey($n)) { $weight[$n] } else { 30 } }
$files = @($files | Sort-Object @{ Expression = { & $cost $_ }; Descending = $true }, Name)
if ($Shard) {
    if ($Shard -notmatch '^([1-9]\d*)/([1-9]\d*)$' -or [int]$Matches[1] -gt [int]$Matches[2]) { Write-Host "-Shard is i/n with 1 <= i <= n, not '$Shard'"; exit 1 }
    $part = [int]$Matches[1] - 1; $load = New-Object int[] ([int]$Matches[2])
    # longest first, each to the part with the least so far
    $files = @($files | Where-Object { $to = 0; for ($i = 1; $i -lt $load.Count; $i++) { if ($load[$i] -lt $load[$to]) { $to = $i } }; $load[$to] += (& $cost $_); $to -eq $part })
}
if (-not $files.Count) { Write-Host 'no test files found'; exit 1 }
if ($Jobs -lt 1) {
    $freeGb = try { (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).FreePhysicalMemory / 1MB } catch { 8 }
    $Jobs = [Math]::Max(1, [int][Math]::Min([Math]::Ceiling([Environment]::ProcessorCount / 2), [Math]::Floor($freeGb)))
}

$done = New-Object Collections.ArrayList     # one @{ Name; Seconds; Code; Results; Lines } per finished suite
function New-Suite($f) { @{ Name = $f.Name; Clock = [Diagnostics.Stopwatch]::StartNew(); Results = (New-Object Collections.ArrayList); Lines = (New-Object Collections.ArrayList) } }
function Add-Line($suite, [string]$line, [string]$prefix) {
    Write-Host "$prefix$line"
    [void]$suite.Lines.Add($line)
    if ($line -match '^RESULT passed=(\d+) failed=(\d+)$') { [void]$suite.Results.Add(@([int]$Matches[1], [int]$Matches[2])) }
}
function Complete-Suite($suite, [int]$code) { $suite.Seconds = $suite.Clock.Elapsed.TotalSeconds; $suite.Code = $code; [void]$done.Add($suite) }

# one at a time: every suite with -Jobs 1, else the `$alone ones at the end
function Invoke-InOrder($list) {
    foreach ($f in $list) {
        Write-Host "== $($f.Name)"
        $suite = New-Suite $f
        # each line goes to the console the moment the suite writes it (a pipeline stage per line, not a collected array)
        & $exe -NoProfile -ExecutionPolicy Bypass -File $f.FullName 2>&1 | ForEach-Object { Add-Line $suite "$_" '' }
        Complete-Suite $suite $LASTEXITCODE
    }
}

if ($Jobs -eq 1 -or $files.Count -eq 1) {
    Invoke-InOrder $files
} else {
    $last = @($files | Where-Object { $alone -contains $_.Name.Replace('.test.ps1', '') })
    $together = @($files | Where-Object { $last -notcontains $_ })
    Write-Host "running $($together.Count) suites, $Jobs at once$(if ($last.Count) { ", then $($last.Count) alone" })"
    $running = New-Object Collections.ArrayList
    $next = 0
    try {
        while ($next -lt $together.Count -or $running.Count) {
            while ($next -lt $together.Count -and $running.Count -lt $Jobs) {
                $f = $together[$next++]
                $psi = New-Object Diagnostics.ProcessStartInfo $exe, "-NoProfile -ExecutionPolicy Bypass -File `"$($f.FullName)`""
                $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
                $psi.WorkingDirectory = (Get-Location).ProviderPath
                Write-Host "== $($f.Name)"
                $suite = New-Suite $f
                $suite.Process = [Diagnostics.Process]::Start($psi)
                $suite.Out = $suite.Process.StandardOutput.ReadLineAsync(); $suite.Err = $suite.Process.StandardError.ReadLineAsync()
                [void]$running.Add($suite)
            }
            $reads = @($running | ForEach-Object { $_.Out; $_.Err } | Where-Object { $_ })
            if ($reads.Count) { [void][Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]$reads, 500) } else { Start-Sleep -Milliseconds 50 }
            foreach ($suite in @($running)) {
                $prefix = "[$($suite.Name.Replace('.test.ps1', ''))] "
                foreach ($k in 'Out', 'Err') {
                    while ($suite[$k] -and $suite[$k].IsCompleted) {
                        $line = $suite[$k].Result
                        if ($null -eq $line) { $suite[$k] = $null; break }
                        Add-Line $suite $line $prefix
                        $suite[$k] = if ($k -eq 'Out') { $suite.Process.StandardOutput.ReadLineAsync() } else { $suite.Process.StandardError.ReadLineAsync() }
                    }
                }
                if (-not $suite.Out -and -not $suite.Err -and $suite.Process.HasExited) {
                    Complete-Suite $suite $suite.Process.ExitCode
                    Write-Host "== $($suite.Name) ended after $([int]$suite.Seconds) s ($($done.Count) of $($files.Count))"
                    $running.Remove($suite)
                }
            }
        }
    } finally {
        # only after an interrupt: the children have no window of their own to take the Ctrl+C
        foreach ($suite in $running) { if (-not $suite.Process.HasExited) { & taskkill.exe /T /F /PID $suite.Process.Id *> $null } }
    }
    Invoke-InOrder $last
}

$passed = 0; $failed = 0; $broken = @()
foreach ($s in @($done | Sort-Object { $_.Name })) {
    if ($s.Results.Count -eq 1) { $passed += $s.Results[0][0]; $failed += $s.Results[0][1] }
    if ($s.Results.Count -ne 1 -or $s.Code -ne 0) { $broken += $s.Name }
}
Write-Host 'TIMES (slowest first)'
foreach ($s in @($done | Sort-Object { $_.Seconds } -Descending)) { Write-Host ('{0,8:0.0} s  {1}' -f $s.Seconds, $s.Name) }
foreach ($s in @($done | Where-Object { $broken -contains $_.Name } | Sort-Object { $_.Name })) {
    Write-Host "==== failed: $($s.Name) (exit code $($s.Code))"
    foreach ($line in $s.Lines) { if ($line -notmatch '^ok   - ') { Write-Host $line } }
}
Write-Host "TOTAL files=$($files.Count) passed=$passed failed=$failed broken=$($broken.Count)"
if ($broken.Count) { Write-Host "broken or failing: $($broken -join ', ')" }
exit $(if ($failed -or $broken.Count) { 1 } else { 0 })
