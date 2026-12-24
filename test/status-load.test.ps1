# Tests of the load `mq job -Status` shows: the controller's CPU and free memory, and the GPU reading of remote/gpu.ps1 and remote/gpu.sh with stand-in
# nvidia-smi and ioreg programs. Temp folders only; no machine is reached.
#   powershell -NoProfile -File test\status-load.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'assert.ps1')
$repo = Split-Path -Parent $PSScriptRoot
foreach ($v in 'MQ_PROJECT_CONFIG', 'MQ_REMOTE_PREFIX') { Remove-Item -Path "Env:$v" -ErrorAction SilentlyContinue }

# ---- remote/gpu.ps1 ----
$bin = New-TestRoot
$smi = Join-Path $bin 'nvidia-smi.cmd'
$gpu = Join-Path $repo 'remote\gpu.ps1'
$path = $env:PATH; $env:PATH = "$bin;$path"
Write-TestFile $smi "@echo 12`r`n@echo 37"
Assert-Equal "$(& $gpu)" 'gpu=37' 'gpu.ps1: the busiest NVIDIA GPU'
Write-TestFile $smi "@echo [N/A]"
Assert-Equal "$(& $gpu)" '' 'gpu.ps1: nothing when nvidia-smi gives no number'
Write-TestFile $smi "@`"$env:SystemRoot\System32\PING.EXE`" -n 20 127.0.0.1 >nul`r`n@echo 99"
Assert-Equal "$(& $gpu)" '' 'gpu.ps1: an nvidia-smi that does not answer is given up'
$env:PATH = $bin; Remove-Item $smi
Assert-Equal "$(& $gpu)" '' 'gpu.ps1: nothing without nvidia-smi'
$env:PATH = "$bin;$path"

# ---- remote/gpu.sh (Git's bash; the Mac runs the same text) ----
$bash = Join-Path $env:ProgramFiles 'Git\bin\bash.exe'
if (Test-Path -LiteralPath $bash) {
    $sh = (Join-Path $repo 'remote\gpu.sh').Replace('\', '/')
    $stand = $bin.Replace('\', '/')
    function Gpu([string]$stats) {
        Write-TestFile (Join-Path $bin 'ioreg.sh') "ioreg() { printf '%s\n' '$stats'; }`n. '$sh'"
        "$(& $bash "$stand/ioreg.sh")"
    }
    Assert-Equal (Gpu '"PerformanceStatistics" = {"Device Utilization %"=8,"Alloc system memory"=1}') 'gpu=8' 'gpu.sh: the accelerator''s utilization'
    Assert-Equal (Gpu 'no statistics') '' 'gpu.sh: nothing when there is none'
}

# ---- mq job -Status ----
$machines = New-TestRoot; $env:MQ_MACHINES = $machines
$env:MQ_JOBS_DIR = New-TestRoot
[void](New-Item -ItemType Directory -Path (Join-Path $machines 'default') -Force)
Copy-Item (Join-Path $repo 'examples\default\*.psd1') (Join-Path $machines 'default')
$app = Join-Path (New-TestRoot) 'app'; [void](New-Item -ItemType Directory -Path $app)
& git -C $app init -q 2>&1 | Out-Null
Write-TestFile $smi "@echo 41"
$env:MQ_CONTROLLER_LOAD = '23,9.5'
Push-Location $app
try { $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'bin\mq.ps1') job -Status | ForEach-Object { "$_" }) -join "`n" }
finally { Pop-Location; $env:PATH = $path; Remove-Item Env:MQ_CONTROLLER_LOAD }
Assert-Match $text '(?m)^  desktop .*this controller is the slot  cpu 23 %  mem 9\.5 GB free  gpu 41 %' '-Status: the controller''s CPU, free memory and GPU'

Complete-Tests
