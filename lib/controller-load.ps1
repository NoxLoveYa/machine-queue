# This controller's own load, for an Overflow entry (docs/scheduler/placement.md) and `mq job -Status`. Windows PowerShell 5.1 and pwsh 7.
# @{ CpuPct; MemFreeGb }, a value $null when it cannot be read. CPU is the busy share between two raw samples (locale independent, as the worker probe): the last
# one when it is 60 s old at most, else one taken a second before. A reading is reused for 5 s, with $Dir (the jobs folder) also by the other processes on it (load.json): a
# reading of each one's own would differ, and no two waiting jobs would then share a round (Get-SharedRound). MQ_CONTROLLER_LOAD = "<cpu %>,<free GB>" replaces it (tests).
$script:CtlCpu = $null; $script:CtlLoad = $null; $script:CtlSw = $null
function Get-CpuSample { try { Get-CimInstance Win32_PerfRawData_PerfOS_Processor -Filter "Name='_Total'" -OperationTimeoutSec 10 -ErrorAction Stop } catch { $null } }
function Get-ControllerLoad([string]$Dir = '') {
    if ("$env:MQ_CONTROLLER_LOAD" -match '^\s*([\d.]+)\s*,\s*([\d.]+)\s*$') { return @{ CpuPct = [int][double]$Matches[1]; MemFreeGb = [double]$Matches[2] } }
    $file = if ($Dir) { Join-Path $Dir 'load.json' } else { '' }
    if ($file -and (Test-Path -LiteralPath $file)) {
        # (a file dated well ahead is from a clock that stepped back: it is not fresh)
        $age = ([DateTime]::UtcNow - [IO.File]::GetLastWriteTimeUtc($file)).TotalSeconds
        $j = if ($age -gt -1 -and $age -lt 5) { Read-JsonFile $file }
        if ($j) { return @{ CpuPct = $(if ($null -ne $j.CpuPct) { [int]$j.CpuPct }); MemFreeGb = $(if ($null -ne $j.MemFreeGb) { [double]$j.MemFreeGb }) } }
    } elseif ($script:CtlSw -and $script:CtlSw.Elapsed.TotalSeconds -lt 5) { return $script:CtlLoad }
    $a = $script:CtlCpu
    if (-not $a -or $script:CtlSw.Elapsed.TotalSeconds -gt 60) { $a = Get-CpuSample; Start-Sleep -Seconds 1 }
    $c = Get-CpuSample
    $cpu = $null
    if ($a -and $c) {
        $dt = [double]($c.Timestamp_Sys100NS - $a.Timestamp_Sys100NS)
        if ($dt -gt 0) { $cpu = [int][Math]::Max(0, [Math]::Min(100, [Math]::Round(100 * (1 - ([double]($c.PercentProcessorTime - $a.PercentProcessorTime) / $dt))))) }
    }
    $mem = $null
    try { $mem = [Math]::Round([double](Get-CimInstance Win32_OperatingSystem -OperationTimeoutSec 10 -ErrorAction Stop).FreePhysicalMemory / 1MB, 1) } catch { }
    $script:CtlCpu = $c; $script:CtlLoad = @{ CpuPct = $cpu; MemFreeGb = $mem }; $script:CtlSw = [Diagnostics.Stopwatch]::StartNew()
    if ($file) { try { Write-AtomicText $file ($script:CtlLoad | ConvertTo-Json -Compress) 8 } catch { } }
    $script:CtlLoad
}
