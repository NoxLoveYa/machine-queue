# GPU load of a Windows machine for `mq job -Status`: `gpu=<busy %>` (the busiest NVIDIA GPU), nothing when nvidia-smi is missing or says no number.
$ErrorActionPreference = 'SilentlyContinue'
$smi = Get-Command nvidia-smi -CommandType Application | Select-Object -First 1
if (-not $smi) { return }
# a child of its own, ended after 5 s: nvidia-smi can hang on a driver that does not answer
$si = New-Object Diagnostics.ProcessStartInfo $smi.Path, '--query-gpu=utilization.gpu --format=csv,noheader,nounits'
$si.UseShellExecute = $false; $si.CreateNoWindow = $true; $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true
$p = [Diagnostics.Process]::Start($si)
$said = $p.StandardOutput.ReadToEndAsync(); $null = $p.StandardError.ReadToEndAsync()
if (-not $p.WaitForExit(5000)) { $p.Kill(); return }
$n = @($said.Result -split "`n" | Where-Object { $_ -match '^\s*\d+\s*$' } | ForEach-Object { [int]$_.Trim() })
if ($n.Count) { "gpu=$(($n | Measure-Object -Maximum).Maximum)" }
