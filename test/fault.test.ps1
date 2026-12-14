# The fault-injection suite (docs/fault-injection.md): the release gate's stall and crash list, one deterministic test per item, on a Windows worker.
# Killed dispatcher, runner, agent call; killed monitor; machine reboot; network drop; full disk; corrupt files; clock jump; a job no machine can take; a machine that
# disappears mid-job. Fake machines, fake clocks, a hook for the network and files that refuse to be written; no fixed sleeps (every wait is on an event, with a bound).
# It starts real processes (mq job, mq remote, a real runner on this machine as its own worker) and takes about 10 minutes, so test/run.ps1 skips it unless asked.
#   powershell -NoProfile -File test\fault.test.ps1 [-Only F01,F06] [-Release]
# -Only: ids or id prefixes. -Release: exit 5 when the KNOWN-FAIL list is not empty (what a release needs). The macOS worker side: test/fault-mac.test.sh.
param([string[]]$Only = @(), [switch]$Release)
$ErrorActionPreference = 'Stop'
$script:Repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
foreach ($f in 'config', 'machines', 'job-lib', 'job-queue') { . (Join-Path $script:Repo "lib\$f.ps1") }
. (Join-Path $PSScriptRoot 'fault\fault-lib.ps1')
. (Join-Path $PSScriptRoot 'fault\queue-faults.ps1')
. (Join-Path $PSScriptRoot 'fault\remote-faults.ps1')
$script:OnlyIds = @($Only | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
Read-KnownFails (Join-Path $script:Repo 'docs\fault-injection.md')

# (name of the part, the ids it holds, the function): a part runs when -Only names one of its ids (or none is named)
function New-Part([string]$name, [string]$ids, [scriptblock]$run) { [pscustomobject]@{ Name = $name; Ids = @($ids -split ' '); Run = $run } }
$parts = @(
    (New-Part 'F01' 'F01 F01a F01b' { Test-KilledDispatcher })
    (New-Part 'F04' 'F04' { Test-MonitorIndependence })
    (New-Part 'F07' 'F07 F07a F07b F07c' { Test-FullDiskQueue })
    (New-Part 'F08' 'F08 F08-ticket F08-lease F08-journal F08-machine F08-state' { Test-CorruptFilesQueue; Test-CorruptProbeCache })
    (New-Part 'F09' 'F09' { Test-ClockJump })
    (New-Part 'F10' 'F10' { Test-NeverPlaceable })
    (New-Part 'F01c' 'F01 F01c' { Test-KilledDispatcherRealRun })
    (New-Part 'F02' 'F02' { Test-KilledRunner })
    (New-Part 'F03' 'F03 F03a F03b' { Test-KilledAgentCalls })
    (New-Part 'F05' 'F05' { Test-MachineReboot })
    (New-Part 'F06' 'F06 F06b F06c' { Test-NetworkDrop })
    (New-Part 'F11' 'F11' { Test-MachineDisappears })
    (New-Part 'F07w' 'F07 F07w' { Test-FullDiskWorker })
    (New-Part 'F08w' 'F08 F08-run' { Test-CorruptRunFiles })
)
try {
    foreach ($p in $parts) {
        $wanted = -not $script:OnlyIds.Count -or [bool]($script:OnlyIds | Where-Object { $id = $_; $p.Ids | Where-Object { $_ -like "$id*" -or $id -like "$_*" } })
        if (-not $wanted) { continue }
        Write-Host "== $($p.Name)"
        try { & $p.Run } catch { Add-Result $false "$($p.Name) ran to its end" "threw: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)" }
    }
    if (-not $script:OnlyIds.Count) { Test-NothingLeft }
} finally { Stop-AllStarted }
Complete-FaultTests ([bool]$Release)
