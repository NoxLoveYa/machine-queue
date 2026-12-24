# A stale index.lock in the worktree's folder: the next sync removes it, also while a git with no `-C` that started after the lock's write lives (as on a worker that other projects use).
# The lock is written an hour back, so the gits of suites that run beside this one are all younger than it.
#   powershell -NoProfile -File test\remote-local-stale-lock.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    [void](Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"')))      # the worktree's folder, its owner marker and repo.git
    $stale = "$root\wt\$wtName\.git\index.lock"
    Set-Content $stale 'left by a killed git'
    [IO.File]::SetLastWriteTimeUtc($stale, [DateTime]::UtcNow.AddHours(-1))
    # another project's git: no `-C`, alive through the whole run (it waits on its stdin); every case of the rule is in test\runner-index-lock.test.ps1
    $psi = New-Object Diagnostics.ProcessStartInfo 'git.exe', 'cat-file --batch'
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.WorkingDirectory = $repo
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true
    $other = [Diagnostics.Process]::Start($psi); [void]$started.Add($other)
    $r = Wait-Remote (Start-Remote @('-IdleLimit', '0', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"'))
    Check "stale index.lock: the next sync of the worktree removes it and the run goes through beside a later git with no -C (exit $($r.Code))" ($r.Code -eq 0 -and -not (Test-Path $stale) -and -not $other.HasExited)
    if ($r.Code -ne 0) { Write-Host $r.Out }
    $other.StandardInput.Close(); [void]$other.WaitForExit(15000)
} finally { Remove-Fixture }
Complete-Tests
