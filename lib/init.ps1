# `mq init`: copies the default project config (examples/default) to <machines folder>/default, never over a file that is there. Needs lib/config.ps1.
function Invoke-MqInit([string[]]$a) {
    if (@($a).Count) { Write-Host 'usage: mq init'; return 1 }
    $machines = Get-MachinesPath
    if (Test-Path -LiteralPath $machines -PathType Leaf) { Write-Host "init: $machines is a file; set MQ_MACHINES to a folder"; return 1 }
    $to = Split-Path -Parent (Get-DefaultProjectConfigPath)
    New-Item -ItemType Directory -Force $to | Out-Null
    foreach ($f in Get-ChildItem -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'examples\default') -File) {
        $dest = Join-Path $to $f.Name
        if (Test-Path -LiteralPath $dest) { Write-Host "init: kept $dest" }
        else { Copy-Item -LiteralPath $f.FullName -Destination $dest; Write-Host "init: wrote $dest" }
    }
    0
}
