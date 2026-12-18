$ErrorActionPreference = 'Stop'
$repo = $PSScriptRoot
. (Join-Path $repo 'test\assert.ps1')
. (Join-Path $repo 'lib\remote-lib.ps1')
$work = New-TestRoot
$mhome = Join-Path $work 'machines-home'
$root = Join-Path $work 'worker'
Write-TestFile (Join-Path $mhome 'machines\local.psd1') "@{ Alias = 'local'; Os = 'windows'; Root = '$root'; Transport = 'local' }"
$env:MQ_MACHINES = $mhome
$m = Resolve-Machine (Import-Machines $mhome) 'local'
New-Item -ItemType Directory -Force $root | Out-Null
"PSVersion $($PSVersionTable.PSVersion)"; [Environment]::OSVersion.VersionString
foreach ($a in 'probe', 'prepare') {
    $r = Invoke-Agent $m $a ([ordered]@{ Interactive = 0 }) 90
    "ACTION $a code=$($r.Code) secs=$($r.Secs)"
    "OUT: $($r.Out)"
    "ERR: $($r.Err)"
}
