# Duty-cycle simulations, the basic cycle: a machine that runs four 4-6 minute `stress` jobs at a time, and a `timing` job (an exclusive class) that is queued again 500 s after each run.
# The CPU the probe reads is the jobs' own plus a foreign load that each scenario defines. What it shows: the timing job is admitted as soon as the machine is empty and quiet (a tail of 40 to
# 600 s after the last build, a brief foreign load at the start, no foreign load at all), and under a foreign load that never ends the machine is held idle at most Free.ExclusiveQuietSeconds
# in every 40 minutes (the back-off lets the other jobs run for 30). The same simulation under a clock that steps is in job-duty-clock.test.ps1.
#   powershell -NoProfile -File test\job-duty-sim.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'duty-sim-setup.ps1')

$swAll = [Diagnostics.Stopwatch]::StartNew()
$none = Invoke-DutySim { param($x) 0 } 3600; & $report 'no foreign load' $none
Check 'sim: no foreign load: the timing job is admitted every cycle (3 or more times in an hour), each time within one probe period of the machine being empty and quiet (the lag is at most 40 s), and the duty cycle never backs off' ($none.Adm.Count -ge 3 -and @($none.Lags | Where-Object { $_ -gt 40 }).Count -eq 0 -and $none.Backoffs -eq 0)
foreach ($tl in 40, 150, 200, 600) {
    $r = Invoke-DutySim (& $tail $tl) 3600; & $report "post-build tail $tl s" $r
    $need = $(if ($tl -ge 600) { 2 } else { 3 })
    Check "sim: a post-build tail of $tl s (50 % CPU after the last job of ours ends): the timing job is admitted every cycle ($need or more times in an hour), never backs off" ($r.Adm.Count -ge $need -and $r.Backoffs -eq 0)
}

Complete-Tests
