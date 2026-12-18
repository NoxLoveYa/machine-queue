$ErrorActionPreference = 'Stop'
"in=$([Console]::InputEncoding.CodePage) out=$([Console]::OutputEncoding.CodePage) preamble=$([Console]::InputEncoding.GetPreamble().Length)"
try { [Console]::InputEncoding = New-Object Text.UTF8Encoding $false; "set ok: in=$([Console]::InputEncoding.CodePage) preamble=$([Console]::InputEncoding.GetPreamble().Length)" } catch { "set failed: $($_.Exception.Message)" }
$psi = New-Object Diagnostics.ProcessStartInfo 'powershell', '-NoProfile -NonInteractive -Command "$s=[Console]::OpenStandardInput();$b=New-Object byte[] 100;$n=$s.Read($b,0,100);\"got $n bytes first=$($b[0])\""'
$psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
$p = [Diagnostics.Process]::Start($psi)
$p.StandardInput.BaseStream.Write([byte[]](65, 66, 0), 0, 3); $p.StandardInput.Close()
$p.StandardOutput.ReadToEnd(); [void]$p.WaitForExit(20000)
