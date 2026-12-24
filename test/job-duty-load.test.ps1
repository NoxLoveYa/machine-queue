# Duty-cycle simulations under a foreign load (the cycle of job-duty-sim.test.ps1): a brief one at the start, and one that never goes away.
#   powershell -NoProfile -File test\job-duty-load.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'duty-sim-setup.ps1')

$f35 = Invoke-DutySim { param($x) if ($x -lt 100) { 35 } elseif ($SIMS.Run.Count -eq 0 -and ($x - $SIMS.LastClose) -lt 150) { 50 } else { 0 } } 7200; & $report 'foreign 35 % for 100 s, then a 150 s tail' $f35
Check 'sim: a brief foreign load at the start (35 % for 100 s), then a 150 s tail after each build: the timing job is admitted every cycle (6 or more times in 7200 s; the settle rules before the duty cycle admitted it 0 times)' ($f35.Adm.Count -ge 6 -and $f35.Backoffs -eq 0)
$c40 = Invoke-DutySim { param($x) 40 } 6000; & $report 'constant foreign 40 %' $c40
Check 'sim: a constant foreign load of 40 %: the timing job is never admitted (it measures nothing there), the machine backs off (2 or more times in 6000 s: other jobs run for 30 minutes each) and stands with no job at most 700 s (10 minutes, a probe period and a round) in any 40 minutes' ($c40.Adm.Count -eq 0 -and $c40.Backoffs -ge 2 -and $c40.MaxIdle -le 700 -and $c40.MaxRemain -le 1860)
Check 'sim: ... and while it waits the reasons are the CPU (before the back-off) and the back-off text, nothing else' (@($c40.Whys.Keys | Where-Object { $_ -ne 'cpu N % (exclusive needs under N)' -and $_ -ne 'cpu N % on the empty machine for N min: other jobs run for N min, then it holds again' -and $_ -ne 'waits for the machine to empty' -and $_ -ne 'waits for a fresh probe' }).Count -eq 0 -and $c40.Whys.ContainsKey('cpu N % on the empty machine for N min: other jobs run for N min, then it holds again'))

Complete-Tests
