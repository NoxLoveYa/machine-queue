# Test of test\run.ps1: a suite's output reaches the console while the suite is still running (a queue that watches a run for silence, or a person, sees a long
# suite work), the totals and the exit code are right, and a suite that prints no RESULT line is broken. The suites here are tiny files in a temp folder.
# The one that waits does so on a gate FILE the test creates once it has seen the first lines: no sleep decides anything, the poll has a generous timeout.
#   powershell -NoProfile -File test\run.test.ps1
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
$exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$run = Join-Path $PSScriptRoot 'run.ps1'
$dir = New-TestRoot
$gate = Join-Path $dir 'go'
Write-TestFile (Join-Path $dir 'slow.test.ps1') @"
Write-Host 'first line of the slow suite'
Write-Host 'second line of the slow suite'
`$t = Get-Date
while (-not (Test-Path -LiteralPath '$($gate.Replace("'", "''"))') -and ((Get-Date) - `$t).TotalSeconds -lt 120) { Start-Sleep -Milliseconds 50 }
Write-Host 'line after the gate'
Write-Host 'RESULT passed=3 failed=0'
"@
Write-TestFile (Join-Path $dir 'noresult.test.ps1') "Write-Host 'hello, and no result line'"
Write-TestFile (Join-Path $dir 'failing.test.ps1') "Write-Host 'FAIL - x'; Write-Host 'RESULT passed=1 failed=1'; exit 1"
Write-TestFile (Join-Path $dir 'good.test.ps1') "Write-Host 'RESULT passed=2 failed=0'"

function Start-Run([string[]]$a) {
    $psi = New-Object Diagnostics.ProcessStartInfo $exe, ((@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $run) + $a | ForEach-Object { '"' + $_ + '"' }) -join ' ')
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    [void]$p.StandardError.ReadToEndAsync()
    $p
}
# the next line the process prints, or $null when none came within $sec seconds
function Read-NextLine($p, [int]$sec = 60) {
    $task = $p.StandardOutput.ReadLineAsync()
    if ($task.Wait($sec * 1000)) { $task.Result } else { $null }
}

$p = Start-Run @('-Dir', $dir, '-Name', 'slow')
try {
    $seen = @()
    while ($seen.Count -lt 3) { $l = Read-NextLine $p; if ($null -eq $l) { break }; $seen += $l }
    Assert-Equal $seen @('== slow.test.ps1', 'first line of the slow suite', 'second line of the slow suite') 'streaming: the suite''s first lines arrive'
    Assert-True (-not $p.HasExited -and -not (Test-Path -LiteralPath $gate)) 'streaming: ... while the suite is still running (it waits for a gate nobody has opened): its output is not held back until it ends'
    New-Item -ItemType File $gate | Out-Null
    $rest = @()
    while ($true) { $l = Read-NextLine $p; if ($null -eq $l) { break }; $rest += $l; if ($l -like 'TOTAL *') { break } }
    Assert-True (@($rest) -contains 'line after the gate' -and @($rest) -contains 'RESULT passed=3 failed=0') 'streaming: the rest of the suite arrives after the gate'
    Assert-Equal @($rest | Where-Object { $_ -like 'TOTAL *' }) @('TOTAL files=1 passed=3 failed=0 broken=0') 'streaming: the total is printed last'
    Assert-True ($p.WaitForExit(30000) -and $p.ExitCode -eq 0) 'streaming: exit 0 when the suite passes'
} finally { if (-not $p.HasExited) { try { $p.Kill() } catch { } } }

function Invoke-Run([string[]]$a) {
    $p = Start-Run $a
    $out = $p.StandardOutput.ReadToEnd(); [void]$p.WaitForExit(60000)
    @{ Code = $p.ExitCode; Text = $out }
}
$r = Invoke-Run @('-Dir', $dir, '-Name', 'good')
Assert-True ($r.Code -eq 0 -and $r.Text -match 'TOTAL files=1 passed=2 failed=0 broken=0') 'a passing suite: exit 0 and its totals'
$r = Invoke-Run @('-Dir', $dir, '-Name', 'failing')
Assert-True ($r.Code -eq 1 -and $r.Text -match 'TOTAL files=1 passed=1 failed=1 broken=1' -and $r.Text -match 'broken or failing: failing\.test\.ps1') 'a failing suite: exit 1, counted, named'
$r = Invoke-Run @('-Dir', $dir, '-Name', 'noresult')
Assert-True ($r.Code -eq 1 -and $r.Text -match 'hello, and no result line' -and $r.Text -match 'TOTAL files=1 passed=0 failed=0 broken=1' -and $r.Text -match 'broken or failing: noresult\.test\.ps1') 'a suite that prints no RESULT line is broken: exit 1'
$r = Invoke-Run @('-Dir', $dir)
Assert-True ($r.Code -eq 1 -and $r.Text -match 'TOTAL files=4 passed=6 failed=1 broken=2') 'every suite of the folder runs, in name order (the gate is open now), and the totals add up'
$r = Invoke-Run @('-Dir', (Join-Path $dir 'empty'))
Assert-True ($r.Code -ne 0) 'a folder with no suites: not a pass'

Complete-Tests
