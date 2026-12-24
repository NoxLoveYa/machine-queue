# A stale index.lock in the worktree's folder: the next sync removes it. Run alone (test\run.ps1 `$alone): any git.exe on the machine with no `-C` keeps the lock,
# so beside other suites (which have such gits alive all the time) the check could never be sure to pass.
#   powershell -NoProfile -File test\remote-local-stale-lock.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

try {
    [void](Wait-Remote (Start-Remote @('--', 'powershell', '-NoProfile', '-Command', '"exit 0"')))      # the worktree's folder, its owner marker and repo.git
    # A lock that a live git MAY hold stays (any live git.exe with no `-C`, whose working folder is unknown, keeps it: test\runner-index-lock.test.ps1 has every case); the sync then fails as
    # infrastructure and is retried. Here a git of anyone else on this machine can be alive for a moment, so the run is repeated (6 at most) until the lock is gone.
    $stale = "$root\wt\$wtName\.git\index.lock"
    Set-Content $stale 'left by a killed git'
    $staleTries = 0
    do { $staleTries++; $r = Wait-Remote (Start-Remote @('-IdleLimit', '0', '--', 'powershell', '-NoProfile', '-Command', '"exit 0"')) } while (($r.Code -ne 0 -or (Test-Path $stale)) -and $staleTries -lt 6)
    Check "stale index.lock: the next sync of the worktree removes it and the run goes through (exit $($r.Code), $staleTries run(s))" ($r.Code -eq 0 -and -not (Test-Path $stale))
} finally { Remove-Fixture }
Complete-Tests
