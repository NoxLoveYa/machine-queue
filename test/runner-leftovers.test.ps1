# Test of the Windows runner's leftover cleanup (remote/runner.ps1, Stop-Leftovers) against a fake process list: the path from Get-Process when the list has none, the second try of a
# failed list, and that a pid whose start time is not the listed one is left alone. The real run is in test\remote-local-run.test.ps1.
#   powershell -NoProfile -File test\runner-leftovers.test.ps1
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
$scratch = New-TestRoot

# the function of the runner, taken from its text (the runner is one script that cannot be dot-sourced)
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'remote\runner.ps1'), [ref]$null, [ref]$null)
$fn = $ast.Find({ param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq 'Stop-Leftovers' }, $true)
. ([scriptblock]::Create($fn.Extent.Text))
$script:logged = New-Object Collections.Generic.List[string]
function Log([string]$m) { $script:logged.Add($m) }
function Get-CimBounded([string]$class) { $script:asked++; if ($script:asked -le $script:failures) { return $null }; , @($script:list) }

$wt = Join-Path $scratch 'wt'
New-Item -ItemType Directory -Force $wt | Out-Null
Copy-Item "$env:SystemRoot\System32\PING.EXE" "$wt\leftover.exe"
function Start-Leftover {
    $psi = New-Object Diagnostics.ProcessStartInfo "$wt\leftover.exe", '-n 600 127.0.0.1'
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
    [Diagnostics.Process]::Start($psi)
}
function Invoke-Leftovers($p, [DateTime]$born, [int]$failures = 0) {
    $script:logged.Clear(); $script:asked = 0; $script:failures = $failures
    $script:list = @([pscustomobject]@{ ProcessId = $p.Id; ExecutablePath = $null; CreationDate = $born })
    Stop-Leftovers
}

$p = Start-Leftover
try {
    Invoke-Leftovers $p $p.StartTime.AddMinutes(-5)
    Assert-True (-not $p.HasExited -and -not $script:logged.Count) 'a pid with another start time than the listed one is left alone'
    Invoke-Leftovers $p $p.StartTime 2
    Assert-True (-not $p.HasExited -and ($script:logged -join ' ') -match 'were not looked for' -and $script:asked -eq 2) 'a list that fails twice: nothing is ended, and it is logged'
    Invoke-Leftovers $p $p.StartTime 1
    Assert-True ($p.HasExited -and ($script:logged -join ' ') -match "stopping leftover pid $($p.Id) .*leftover\.exe" -and ($script:logged -join ' ') -notmatch 'not stopped') 'no path in the list, one failed try: found by its own path, ended and gone when the call returns'
} finally { if (-not $p.HasExited) { $p.Kill() } }
Complete-Tests
