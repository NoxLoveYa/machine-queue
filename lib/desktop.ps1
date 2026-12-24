# `mq desktop on|off|status`: while on, `mq job` in this repository runs on this controller. The switch is `mq.desktop` in the clone's git config, so every
# worktree of the clone shares it and it is never part of the repository.
function Test-DesktopSwitch([string]$Dir = '.') {
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { "$(& git -C $Dir config --local --type=bool --get mq.desktop 2>$null)" -eq 'true' } catch { $false } finally { $ErrorActionPreference = $old }
}
function Invoke-MqDesktop([string[]]$a) {
    $what = if ($a) { "$($a[0])" } else { '' }
    if (($a -and $a.Count -gt 1) -or $what -notin '', 'on', 'off', 'status') { Write-Host 'usage: mq desktop on|off|status'; return 1 }
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        & git rev-parse --git-dir 2>$null | Out-Null
        if ($LASTEXITCODE) { Write-Host 'desktop: not inside a git repository'; return 1 }
        $bad = 0
        if ($what -eq 'on') { & git config --local mq.desktop true; $bad = $LASTEXITCODE }
        elseif ($what -eq 'off' -and (Test-DesktopSwitch)) { & git config --local --unset-all mq.desktop; $bad = $LASTEXITCODE }
        if ($bad) { Write-Host 'desktop: git could not write the switch'; return 1 }
    } finally { $ErrorActionPreference = $old }
    Write-Host $(if (Test-DesktopSwitch) { 'desktop: on (mq job in this repository runs on this controller; mq desktop off uses the workers again)' } else { 'desktop: off (mq job uses the workers)' })
    0
}
