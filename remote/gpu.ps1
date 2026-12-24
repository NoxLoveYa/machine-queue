# GPU load of a Windows machine for `mq job -Status`: `gpu=<busy %>` (the busiest NVIDIA GPU), nothing when nvidia-smi is missing or says no number.
$ErrorActionPreference = 'SilentlyContinue'
$n = @(nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>$null | Where-Object { "$_" -match '^\s*\d+\s*$' } | ForEach-Object { [int]"$_".Trim() })
if ($n.Count) { "gpu=$(($n | Measure-Object -Maximum).Maximum)" }
