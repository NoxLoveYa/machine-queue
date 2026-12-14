# Runs every test\*.test.ps1, each in its own PowerShell process (no state shared between files), and prints the totals. A suite's output is printed
# AS IT RUNS, line by line, never held back until the suite ends: a queue that watches a run for silence (mq remote's -NoProgress, a person at the
# console) sees a long suite working.
#   powershell -NoProfile -File test\run.ps1 [-Name config,machines] [-Dir <folder with *.test.ps1 files>]
# Exit 0 when every file passes. The node tests (node --test) are a separate entry, see CONTRIBUTING.md.
#   -Fault adds the fault-injection suite (fault.test.ps1: real processes, about 10 minutes, docs/fault-injection.md); -Name fault runs it alone. Every audit round runs it.
param([string[]]$Name = @(), [string]$Dir = '', [switch]$Fault)
$here = if ($Dir) { $Dir } else { $PSScriptRoot }
$exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$files = @(Get-ChildItem -LiteralPath $here -Filter '*.test.ps1' -File | Sort-Object Name | Where-Object { ($Fault -or $Name -contains 'fault' -or $_.Name -ne 'fault.test.ps1') -and (-not $Name.Count -or $Name -contains $_.Name.Replace('.test.ps1', '')) })
if (-not $files.Count) { Write-Host 'no test files found'; exit 1 }
$passed = 0; $failed = 0; $broken = @()
foreach ($f in $files) {
    Write-Host "== $($f.Name)"
    $results = New-Object Collections.ArrayList
    # each line goes to the console the moment the suite writes it (a pipeline stage per line, not a collected array)
    & $exe -NoProfile -ExecutionPolicy Bypass -File $f.FullName 2>&1 | ForEach-Object {
        $line = "$_"
        Write-Host $line
        if ($line -match '^RESULT passed=(\d+) failed=(\d+)$') { [void]$results.Add(@([int]$Matches[1], [int]$Matches[2])) }
    }
    $code = $LASTEXITCODE
    if ($results.Count -eq 1) { $passed += $results[0][0]; $failed += $results[0][1] }
    else { $broken += $f.Name }
    if ($code -ne 0 -and $broken -notcontains $f.Name) { $broken += $f.Name }
}
Write-Host "TOTAL files=$($files.Count) passed=$passed failed=$failed broken=$($broken.Count)"
if ($broken.Count) { Write-Host "broken or failing: $($broken -join ', ')" }
exit $(if ($failed -or $broken.Count) { 1 } else { 0 })
