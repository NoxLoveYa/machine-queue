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
Assert-True ($r.Code -eq 1 -and $r.Text -match 'TOTAL files=4 passed=6 failed=1 broken=2') 'every suite of the folder runs (the gate is open now) and the totals add up'
Assert-True ($r.Text -match '(?m)^TIMES \(slowest first\)\r?$' -and $r.Text -match '(?m)^ +\d+\.\d s  good\.test\.ps1\r?$') 'the time of each suite is printed'
Assert-True ($r.Text -match '(?m)^==== failed: failing\.test\.ps1 \(exit code 1\)\r?\nFAIL - x\r?$') 'a failed suite''s output is printed again at the end'
$r = Invoke-Run @('-Dir', $dir, '-Jobs', '1')
Assert-Equal @([regex]::Matches($r.Text, '(?m)^== (\S+)') | ForEach-Object { $_.Groups[1].Value }) @('failing.test.ps1', 'good.test.ps1', 'noresult.test.ps1', 'slow.test.ps1') '-Jobs 1: one after another, in name order'
Assert-True ($r.Code -eq 1 -and $r.Text -match 'TOTAL files=4 passed=6 failed=1 broken=2' -and $r.Text -match '(?m)^RESULT passed=2 failed=0\r?$') '-Jobs 1: the same totals, no suite name before a line'
$names = @(foreach ($i in 1, 2) { $t = (Invoke-Run @('-Dir', $dir, '-Jobs', '1', '-Shard', "$i/2")).Text; [regex]::Matches($t, '(?m)^== (\S+)') | ForEach-Object { $_.Groups[1].Value } })
Assert-Equal @($names | Sort-Object) @('failing.test.ps1', 'good.test.ps1', 'noresult.test.ps1', 'slow.test.ps1') '-Shard: every suite is in exactly one part'
$r = Invoke-Run @('-Dir', $dir, '-Shard', '3/2')
Assert-True ($r.Code -ne 0 -and $r.Text -match 'i/n') '-Shard 3/2 is refused'
$r = Invoke-Run @('-Dir', (Join-Path $dir 'empty'))
Assert-True ($r.Code -ne 0) 'a folder with no suites: not a pass'
# two suites that each wait for the other to have started: they pass only when both run at once
$both = New-TestRoot
foreach ($pair in @('a', 'b'), @('b', 'a')) {
    $mine = (Join-Path $both "$($pair[0]).started").Replace("'", "''"); $other = (Join-Path $both "$($pair[1]).started").Replace("'", "''")
    Write-TestFile (Join-Path $both "$($pair[0]).test.ps1") @"
New-Item -ItemType File '$mine' | Out-Null
`$t = Get-Date
while (-not (Test-Path -LiteralPath '$other') -and ((Get-Date) - `$t).TotalSeconds -lt 120) { Start-Sleep -Milliseconds 50 }
if (Test-Path -LiteralPath '$other') { Write-Host 'RESULT passed=1 failed=0' } else { Write-Host 'RESULT passed=0 failed=1'; exit 1 }
"@
}
$p = Start-Run @('-Dir', $both, '-Jobs', '2')
$out = $p.StandardOutput.ReadToEnd(); [void]$p.WaitForExit(60000)
Assert-True ($p.ExitCode -eq 0 -and $out -match 'TOTAL files=2 passed=2 failed=0 broken=0') '-Jobs 2: the suites run at the same time'
Assert-True ($out -match '(?m)^\[a\] RESULT passed=1 failed=0\r?$' -and $out -match '(?m)^\[b\] RESULT passed=1 failed=0\r?$') '-Jobs 2: every line starts with its suite''s name'

# a suite of the `$alone list (it looks at every process of the machine) starts only when the others have ended
$solo = New-TestRoot
foreach ($n in 'a', 'remote-local-stale-lock', 'z') { Write-TestFile (Join-Path $solo "$n.test.ps1") "Write-Host 'RESULT passed=1 failed=0'" }
$r = Invoke-Run @('-Dir', $solo, '-Jobs', '3')
$order = @([regex]::Matches($r.Text, '(?m)^== (\S+)( ended)?') | ForEach-Object { $_.Groups[1].Value + $_.Groups[2].Value })
Assert-True ($r.Code -eq 0 -and $order.Count -ge 5 -and $order[-1] -eq 'remote-local-stale-lock.test.ps1' -and @($order | Where-Object { $_ -like '* ended' }).Count -eq 2) 'an alone suite runs after the others have ended'

# `-Name a,z` through `powershell -File` (one string there) picks both
$r = Invoke-Run @('-Dir', $solo, '-Name', 'a,z')
Assert-True ($r.Code -eq 0 -and $r.Text -match 'TOTAL files=2 passed=2 ') '-Name a,z picks two suites'

Complete-Tests
