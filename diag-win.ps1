$ErrorActionPreference = 'Stop'
$repo = $PSScriptRoot
. (Join-Path $repo 'test\assert.ps1')
. (Join-Path $repo 'lib\remote-lib.ps1')
"PSVersion $($PSVersionTable.PSVersion)"; [Environment]::OSVersion.VersionString
$m = [pscustomobject]@{ Os = 'windows'; Transport = 'local'; Alias = 'local'; Name = 'local' }
$boot = Get-BootText $false $script:BootReadMs
$cut = $boot.IndexOf('$rcZ=')
$dbg = $boot.Substring(0, $cut) + '$rcT2=[Text.Encoding]::ASCII.GetString($rcA,0,$rcL);Write-Output ("len="+$rcA.Length+" rcL="+$rcL+" head="+$rcT2.Substring(0,[Math]::Min(40,$rcT2.Length))+" tail="+$rcT2.Substring([Math]::Max(0,$rcT2.Length-20)));$bad=0;foreach($b in $rcA){if(-not(($b -ge 43 -and $b -le 57) -or ($b -ge 65 -and $b -le 90) -or ($b -ge 97 -and $b -le 122) -or $b -eq 61 -or $b -eq 0)){$bad++}};Write-Output ("bad="+$bad)'
$b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($dbg))
$bytes = (ConvertTo-CallBytes $m 'Write-Output hello-from-script')[0]
"sent bytes: $($bytes.Length), last=$($bytes[$bytes.Length-1])"
foreach ($mode in 'async', 'sync') {
    $psi = New-Object Diagnostics.ProcessStartInfo 'powershell', "-NoProfile -NonInteractive -OutputFormat Text -EncodedCommand $b64"
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $p = New-Object Diagnostics.Process; $p.StartInfo = $psi
    [void]$p.Start()
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    if ($mode -eq 'async') { $w = $p.StandardInput.BaseStream.WriteAsync($bytes, 0, $bytes.Length); [void]$w.Wait(20000) }
    else { $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length); $p.StandardInput.BaseStream.Flush() }
    $p.StandardInput.Close()
    [void]$p.WaitForExit(30000)
    "MODE $mode exit=$($p.ExitCode)"; "OUT: $($o.Result)"; "ERR: $($e.Result)"
}
