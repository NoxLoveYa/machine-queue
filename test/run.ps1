# Runs every test\*.test.ps1, each in its own PowerShell process (no state shared between files), and prints the totals.
#   powershell -NoProfile -File test\run.ps1 [-Name config,machines]
# Exit 0 when every file passes. The node tests (node --test) are a separate entry, see CONTRIBUTING.md.
param([string[]]$Name = @())
$here = $PSScriptRoot
$exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$files = @(Get-ChildItem -LiteralPath $here -Filter '*.test.ps1' -File | Sort-Object Name | Where-Object { -not $Name.Count -or $Name -contains $_.Name.Replace('.test.ps1', '') })
if (-not $files.Count) { Write-Host 'no test files found'; exit 1 }
$passed = 0; $failed = 0; $broken = @()
foreach ($f in $files) {
    Write-Host "== $($f.Name)"
    $lines = @(& $exe -NoProfile -ExecutionPolicy Bypass -File $f.FullName 2>&1 | ForEach-Object { "$_" })
    $code = $LASTEXITCODE
    foreach ($l in $lines) { Write-Host $l }
    $res = @($lines | Where-Object { $_ -match '^RESULT passed=(\d+) failed=(\d+)$' })
    if ($res.Count -eq 1 -and $res[0] -match '^RESULT passed=(\d+) failed=(\d+)$') { $passed += [int]$Matches[1]; $failed += [int]$Matches[2] }
    else { $broken += $f.Name }
    if ($code -ne 0 -and $broken -notcontains $f.Name) { $broken += $f.Name }
}
Write-Host "TOTAL files=$($files.Count) passed=$passed failed=$failed broken=$($broken.Count)"
if ($broken.Count) { Write-Host "broken or failing: $($broken -join ', ')" }
exit $(if ($failed -or $broken.Count) { 1 } else { 0 })
