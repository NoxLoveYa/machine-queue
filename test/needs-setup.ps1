# What needs.test.ps1 and needs-cost.test.ps1 share: the clock of the samples, a sample with its defaults and the readers of a store folder.
$day = 86400000L; $t0 = 1797000000000L
function New-S([hashtable]$over = @{}) {
    $s = @{ Machine = 'builder'; Os = 'windows'; Class = 'unit'; Command = @('cargo', 'test', '-p', 'core', '--lib'); Config = @{ Presets = @('cargo') }; Outcome = 'ok'; Sec = 30; PeakMb = 800; AvgCores = 1.0; PeakCores = 1.5; CpuSec = 30; Now = $t0 }
    foreach ($k in $over.Keys) { $s[$k] = $over[$k] }
    $s
}
function Get-Bad([string]$d) { $l = New-Object 'Collections.Generic.List[IO.FileInfo]'; foreach ($f in @(Get-ChildItem -LiteralPath $d -Filter 'needs.json.bad*' -ErrorAction SilentlyContinue)) { $l.Add($f) }; $l.Sort({ param($a, $b) [string]::CompareOrdinal($a.Name, $b.Name) }); @($l) }      # (the stores the writer moved aside: needs.json.bad-<time>)
function Get-Store([string]$d) { $p = Join-Path $d 'needs.json'; if (Test-Path -LiteralPath $p) { [IO.File]::ReadAllText($p) | ConvertFrom-Json } else { $null } }
