# Duty-cycle simulations under a wall clock that keeps stepping back (the cycle of job-duty-sim.test.ps1).
#   powershell -NoProfile -File test\job-duty-clock-repeat.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'duty-sim-setup.ps1')

# N4 (Q6e): a clock that keeps stepping back (300 s every 900 s: it still moves forward by two thirds of a second a second): a back-off cut to its length once is not cut again at every step, so it ends and the hold comes back.
$keepStep = Invoke-DutySim { param($x) 40 } 12000 500 @{ At = 900; Delta = -300; Every = 900 }; & $report 'constant 40 %, the clock steps back 300 s every 900 s' $keepStep
Check 'sim N4: a clock that steps back 300 s every 900 s does not keep the back-off renewed: 2 or more back-offs in 12000 s and the hold comes back at the end of each (2 or more times; no back-off is longer than its length), the machine stands with no job at most 1300 s in any 40 minutes' ($keepStep.Backoffs -ge 2 -and $keepStep.Returns -ge 2 -and $keepStep.MaxRemain -le 1860 -and $keepStep.MaxIdle -le 1300)
# Q7e: a clock that steps back 300 s every 600 s (more often than the quiet time, 10 minutes): a small step moves the empty time back instead of restarting it, so the quiet time completes and the back-off begins
# (before: every step restarted it, so no back-off ever began and the hold stood until the max wait).
$often = Invoke-DutySim { param($x) 40 } 7000 500 @{ At = 600; Delta = -300; Every = 600 }; & $report 'constant 40 %, the clock steps back 300 s every 600 s' $often
Check 'sim Q7e: a clock that steps back 300 s every 600 s (a step under the quiet time) still lets the quiet time complete: 1 or more back-offs in 7000 s, and the machine stands with no job at most 1300 s in any 40 minutes' ($often.Backoffs -ge 1 -and $often.MaxIdle -le 1300)

Complete-Tests
