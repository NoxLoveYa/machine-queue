# The GPU load of a machine for `mq job -Status`: a small call of its own (remote/gpu.ps1, remote/gpu.sh), never part of the placement probe.
# Dot-source after lib/remote-lib.ps1. 'n/a' when it cannot be read.
function Get-MachineGpuText($S, $m) {
    $out = ''
    try {
        if ($m.Transport -eq 'self') { $out = "$(& (Join-Path $script:RemoteDir 'gpu.ps1'))" }
        elseif ($m.Transport -in 'ssh', 'local') {
            $rm = Resolve-Machine $S.Setup.Machines $m.Name
            $windows = $rm.Os -eq 'windows'
            $text = Get-ScriptFileText (Join-Path $script:RemoteDir $(if ($windows) { 'gpu.ps1' } else { 'gpu.sh' })) $windows
            $out = "$((Invoke-RemoteText $rm $text.Replace("`r`n", "`n") 20).Out)"
        }
    } catch { }
    if ($out -match '(?m)^gpu=(\d+)\s*$') { "$($Matches[1]) %" } else { 'n/a' }
}
