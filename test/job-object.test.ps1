# Test of the job object `mq job` holds (lib/job-object.ps1): a process the job REFUSES is ended and the start throws, and a started process inherits only the standard
# handles. Each scenario runs in a process of its own (the job object is one per process, and a scenario swaps its handle), with its stdout read here.
#   powershell -NoProfile -File test\job-object.test.ps1
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
$hostExe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$scratch = New-TestRoot

# Runs $text as a script in a new PowerShell with its stdout and stderr read here; at most $cap seconds (then its tree is ended). Returns @{ Out; Err; Code }.
function Invoke-Scenario([string]$name, [string]$text, [hashtable]$vars = @{}, [int]$cap = 120) {
    $f = Join-Path $scratch "$name.ps1"; Write-TestFile $f $text.Replace('@@REPO@@', $repo)
    $psi = New-Object Diagnostics.ProcessStartInfo $hostExe, "-NoProfile -ExecutionPolicy Bypass -File `"$f`""
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    foreach ($k in $vars.Keys) { $psi.EnvironmentVariables[$k] = "$($vars[$k])" }
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($cap * 1000)) { & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null; [void]$p.WaitForExit(15000) }
    @{ Out = "$($o.Result)"; Err = "$($e.Result)"; Code = $p.ExitCode }
}
# the processes whose command line holds $marker (a scenario's busy children): ended here, whatever the scenario left
function Stop-MarkedProcesses([string]$marker) {
    foreach ($c in @(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine -like "*$marker*" })) { Stop-Process -Id ([int]$c.ProcessId) -Force -ErrorAction SilentlyContinue }
}

# ---- a refused assignment: the process is ended, the start throws with the Win32 error, nothing runs unheld ----
# (the held job's handle is swapped for a duplicate with JOB_OBJECT_QUERY only: AssignProcessToJobObject is refused with access denied, as a parent job that does not nest would)
$marker = 'MQREFUSED' + [guid]::NewGuid().ToString('N').Substring(0, 10)
$refused = @'
. '@@REPO@@\lib\job-main.ps1'
[void](Initialize-JobHold)
Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class AuDup { [DllImport("kernel32.dll", SetLastError=true)] public static extern bool DuplicateHandle(IntPtr sp, IntPtr s, IntPtr tp, out IntPtr t, uint acc, bool inh, uint opt); [DllImport("kernel32.dll")] public static extern IntPtr GetCurrentProcess(); }'
$f = [MqJobHold].GetField('job', [Reflection.BindingFlags]'NonPublic,Static')
$q = [IntPtr]::Zero
[void][AuDup]::DuplicateHandle([AuDup]::GetCurrentProcess(), [IntPtr]$f.GetValue($null), [AuDup]::GetCurrentProcess(), [ref]$q, 0x4, $false, 0)
$f.SetValue($null, $q)
$m = $env:MQ_TEST_MARKER
$p = $null
try { $p = Start-HeldProcess 'cmd.exe' "/c echo ${m}X & ping -n 40 127.0.0.1 > nul"; Write-Output "STARTED pid $($p.Id)" } catch { Write-Output "REFUSED: $($_.Exception.Message)" }
$left = -1
# (TerminateProcess does not wait for the process to be gone: poll until none is left, 10 s at most)
for ($i = 0; $i -lt 100; $i++) {
    $left = @(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -like "*${m}X*" }).Count
    if ($left -eq 0) { break }
    Start-Sleep -Milliseconds 100
}
Write-Output "LEFT $left"
if ($p) { Stop-JobHoldProcesses $p }
'@
try {
    $r = Invoke-Scenario 'refused' $refused @{ MQ_TEST_MARKER = $marker }
    Assert-True ($r.Out -match '(?m)^REFUSED: AssignProcessToJobObject failed: 5\s*$') "refused assignment: the start throws 'AssignProcessToJobObject failed: <Win32 error>' (access denied, 5), the process is not run unheld ($(($r.Out -split "`n" | Select-Object -First 1).Trim()) $($r.Err.Trim()))"
    Assert-True ($r.Out -match '(?m)^LEFT 0\s*$') 'refused assignment: the suspended process was ended: no process of it is left'
} finally { Stop-MarkedProcesses $marker }

# ---- only the three standard handles are inherited ----
# an inheritable pipe is made in the scenario (as another thread's start of a process would while a build starts); the child writes to it by its handle VALUE, which works only
# when the child inherited it (that value may also name the child's own standard handle, so what the child prints about the write proves nothing). The pipe's server end reads:
# 0 bytes (GOT 0) is the only proof of no leak. The child's exit code and its first stdout line (CHILD start) are checked as well.
$inherit = @'
. '@@REPO@@\lib\job-main.ps1'
$srv = New-Object IO.Pipes.AnonymousPipeServerStream ([IO.Pipes.PipeDirection]::In), ([IO.HandleInheritability]::Inheritable)
$h = $srv.ClientSafePipeHandle.DangerousGetHandle().ToInt64()
$child = '"CHILD start"; $w = [Text.Encoding]::ASCII.GetBytes("PING"); try { $c = New-Object IO.Pipes.AnonymousPipeClientStream ([IO.Pipes.PipeDirection]::Out), "' + $h + '"; $c.Write($w, 0, 4); $c.Flush(); "CHILD wrote" } catch { "CHILD no handle" }; exit 7'
$enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($child))
$p = Start-HeldProcess ([Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) "-NoProfile -NonInteractive -EncodedCommand $enc"
$srv.DisposeLocalCopyOfClientHandle()
$buf = New-Object byte[] 8
$t = $srv.ReadAsync($buf, 0, 8)
$ended = $p.WaitForExit(90000)
$got = if ($t.Wait(20000)) { $t.Result } else { -1 }
Write-Output "EXIT $($p.ExitCode) ended=$ended"
Write-Output "GOT $got"
# a standard handle that is NOT inheritable (the flag cleared) is passed on as an inheritable duplicate: the child's output still arrives
Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class AuStd { [DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n); [DllImport("kernel32.dll")] public static extern bool SetHandleInformation(IntPtr h, uint mask, uint flags); }'
$so = [AuStd]::GetStdHandle(-11)
[void][AuStd]::SetHandleInformation($so, 1, 0)
try { $p2 = Start-HeldProcess 'cmd.exe' '/c echo NONINHERITABLE-STDOUT-ARRIVED'; [void]$p2.WaitForExit(60000) } finally { [void][AuStd]::SetHandleInformation($so, 1, 1) }
Write-Output "EXIT2 $($p2.ExitCode)"
'@
$r = Invoke-Scenario 'inherit' $inherit
Assert-True ($r.Out -match '(?m)^EXIT 7 ended=True\s*$') "inheritance: the child ends with its own exit code (7) ($($r.Out.Trim() -replace '\s+', ' ') $($r.Err.Trim()))"
Assert-True ($r.Out -match '(?m)^GOT 0\s*$') 'inheritance: an inheritable handle another thread created is NOT inherited by the child (the pipe reads 0 bytes), only the standard handles are'
Assert-True ($r.Out -match '(?m)^CHILD start\s*$') 'inheritance: the child''s stdout reaches this process''s stdout (the standard handle is inherited)'
Assert-True ($r.Out -match '(?m)^NONINHERITABLE-STDOUT-ARRIVED\s*$' -and $r.Out -match '(?m)^EXIT2 0\s*$') 'inheritance: a standard handle that is not inheritable is passed on as a duplicate: the child''s output arrives'

# ---- a job that was ended is closed: the next start has a fresh one (a terminated job can refuse an assignment, error 5, for ~100 ms) ----
$marker = 'MQRENEW' + [guid]::NewGuid().ToString('N').Substring(0, 10)
$renew = @'
. '@@REPO@@\lib\job-main.ps1'
[void](Initialize-JobHold)
$f = [MqJobHold].GetField('job', [Reflection.BindingFlags]'NonPublic,Static')
$m = $env:MQ_TEST_MARKER
$p = Start-HeldProcess 'cmd.exe' "/c echo ${m}A & ping -n 60 127.0.0.1 > nul"
Write-Output "BEFORE handle $($f.GetValue($null).ToInt64() -ne 0) active $((Get-JobHoldActive) -ge 1)"
Stop-JobHoldProcesses $p
[void]$p.WaitForExit(15000)
Write-Output "AFTER_STOP handle $($f.GetValue($null).ToInt64())"
$q = $null
try { $q = Start-HeldProcess 'cmd.exe' "/c echo ${m}B & ping -n 60 127.0.0.1 > nul"; Write-Output 'START2 ok' } catch { Write-Output "START2 REFUSED: $($_.Exception.Message)" }
Write-Output "AFTER_START handle $($f.GetValue($null).ToInt64() -ne 0) active $((Get-JobHoldActive) -ge 1)"
if ($q) { Stop-JobHoldProcesses $q }
'@
try {
    $r = Invoke-Scenario 'renew' $renew @{ MQ_TEST_MARKER = $marker }
    Assert-True ($r.Out -match '(?m)^BEFORE handle True active True\s*$') "fresh job: the first start made a job that holds the process ($($r.Out.Trim() -replace '\s+', ' ') $($r.Err.Trim()))"
    Assert-True ($r.Out -match '(?m)^AFTER_STOP handle 0\s*$') 'fresh job: Stop-JobHoldProcesses closed the terminated job (no handle is held)'
    Assert-True ($r.Out -match '(?m)^START2 ok\s*$' -and $r.Out -match '(?m)^AFTER_START handle True active True\s*$') 'fresh job: the next start made a new job and was taken by it'
} finally { Stop-MarkedProcesses $marker }

# ---- a refusal with error 5 is retried: the start succeeds, the retries equal the refusals, no refused (suspended) process is left ----
# (MqJobHold.TestRefuseNext = N: the next N assignments are refused with error 5, as a job that was just terminated does)
$marker = 'MQRETRY' + [guid]::NewGuid().ToString('N').Substring(0, 10)
$retry = @'
. '@@REPO@@\lib\job-main.ps1'
[void](Initialize-JobHold)
$m = $env:MQ_TEST_MARKER
[MqJobHold]::TestRefuseNext = 3
$p = $null
try { $p = Start-HeldProcess 'cmd.exe' "/c echo ${m}R & ping -n 60 127.0.0.1 > nul"; Write-Output "START ok pid $($p.Id)" } catch { Write-Output "START REFUSED: $($_.Exception.Message)" }
Write-Output "RETRIES $script:JobHoldRetries"
# (TerminateProcess does not wait for the process to be gone: poll until at most the started one is left, 10 s at most)
$n = -1
for ($i = 0; $i -lt 100; $i++) {
    $n = @(Get-CimInstance Win32_Process -Filter "Name='cmd.exe'" | Where-Object { $_.CommandLine -like "*${m}R*" }).Count
    if ($n -le 1) { break }
    Start-Sleep -Milliseconds 100
}
Write-Output "MARKED $n"
Write-Output "REFUSE_LEFT $([MqJobHold]::TestRefuseNext)"
if ($p) { Stop-JobHoldProcesses $p }
'@
try {
    $r = Invoke-Scenario 'retry' $retry @{ MQ_TEST_MARKER = $marker }
    Assert-True ($r.Out -match '(?m)^START ok pid \d+\s*$') "refused 3 times with error 5: the start succeeds ($($r.Out.Trim() -replace '\s+', ' ') $($r.Err.Trim()))"
    Assert-True ($r.Out -match '(?m)^RETRIES 3\s*$' -and $r.Out -match '(?m)^REFUSE_LEFT 0\s*$') 'refused 3 times with error 5: the start was retried 3 times, no more'
    Assert-True ($r.Out -match '(?m)^MARKED 1\s*$') 'refused 3 times with error 5: no refused (suspended) process is left, only the one that started'
} finally { Stop-MarkedProcesses $marker }

# ---- a start after Stop-JobHoldProcesses is never refused (the audit's loop: 2 in about 840 cycles got error 5 for ~100 ms with one job for the whole process) ----
# 300 cycles of start, wait for the tree, Stop-JobHoldProcesses; every start after a stop counts. A refusal that Start-JobHoldProcess had to retry is counted too (reported, not failed).
$marker = 'MQSTRESS' + [guid]::NewGuid().ToString('N').Substring(0, 10)
$psize = Get-Random -Minimum 20000 -Maximum 60000
$stress = @'
. '@@REPO@@\lib\job-main.ps1'
[void](Initialize-JobHold)
$m = $env:MQ_TEST_MARKER; $sz = $env:MQ_TEST_PSIZE
$cap = [Diagnostics.Stopwatch]::StartNew(); $refused = 0; $cycles = 0; $msg = ''
for ($i = 0; $i -lt 300 -and $cap.Elapsed.TotalSeconds -lt 420; $i++) {
    $p = $null
    try { $p = Start-HeldProcess 'cmd.exe' "/c echo ${m}>nul & ping -n 300 -l $sz 127.0.0.1 > nul" } catch { $refused++; $msg = $_.Exception.Message }
    if ($p) {
        $w = [Diagnostics.Stopwatch]::StartNew()
        while ((Get-JobHoldActive) -lt 2 -and $w.ElapsedMilliseconds -lt 10000) { [Threading.Thread]::Sleep(10) }
        Stop-JobHoldProcesses $p
        [void]$p.WaitForExit(15000)
    }
    $cycles++
}
Write-Output "STRESS cycles $cycles refused $refused retries $script:JobHoldRetries $msg"
'@
try {
    $r = Invoke-Scenario 'stress' $stress @{ MQ_TEST_MARKER = $marker; MQ_TEST_PSIZE = $psize } 480
    Assert-True ($r.Out -match '(?m)^STRESS cycles 300 refused 0 retries \d+') "stress: 300 start/stop cycles, no start refused ($($r.Out.Trim() -replace '\s+', ' ') $($r.Err.Trim()))"
} finally { Stop-MarkedProcesses $marker; Stop-MarkedProcesses "-l $psize 127.0.0.1" }

# ---- the detached start (Start-DetachedHidden, the automatic prune's child) leaves the job of its starter (Q7e M3) ----
# The starter runs in a job object made HERE (kill-on-close; with or without JOB_OBJECT_LIMIT_BREAKAWAY_OK, 0x800): closing it ends the starter, as a harness's job does when its command
# ends. A child started with CREATE_BREAKAWAY_FROM_JOB outlives it; where the job forbids breakaway (error 5) the start is retried without it, says so once, and the child ends with the job.
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class AuJob {
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr CreateJobObject(IntPtr a, string n);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetInformationJobObject(IntPtr j, int c, IntPtr i, uint l);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr j, IntPtr p);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    public static IntPtr Make(uint flags) {
        IntPtr j = CreateJobObject(IntPtr.Zero, null); int size = IntPtr.Size == 8 ? 144 : 112; IntPtr mem = Marshal.AllocHGlobal(size);
        try { for (int i = 0; i < size; i++) Marshal.WriteByte(mem, i, 0); Marshal.WriteInt32(mem, 16, (int)flags); if (!SetInformationJobObject(j, 9, mem, (uint)size)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error()); }
        finally { Marshal.FreeHGlobal(mem); }
        return j;
    }
    public static bool Assign(IntPtr j, IntPtr p) { return AssignProcessToJobObject(j, p); }
    public static void Close(IntPtr j) { CloseHandle(j); }
}
'@
$pingExe = "$env:SystemRoot\System32\PING.EXE"
function Invoke-JobbedStarter([string]$name, [uint32]$flags) {
    $dir = Join-Path $scratch $name; New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $go = Join-Path $dir 'go'; $pids = Join-Path $dir 'pids'; $out = Join-Path $dir 'out.txt'
    $text = @"
. '$repo\lib\job-object.ps1'
`$i = 0; while (-not (Test-Path '$go') -and `$i -lt 600) { Start-Sleep -Milliseconds 50; `$i++ }
& { `$a = Start-DetachedHidden '$pingExe' '-n 120 127.0.0.1' '$dir' '$dir\c1.log'; `$b = Start-DetachedHidden '$pingExe' '-n 120 127.0.0.1' '$dir' '$dir\c2.log'; [IO.File]::WriteAllText('$pids', "`$a `$b") } *> '$out'
`$i = 0; while (`$i -lt 1200) { Start-Sleep -Milliseconds 50; `$i++ }
"@
    $f = Join-Path $dir 'starter.ps1'; [IO.File]::WriteAllText($f, $text)
    $job = [AuJob]::Make($flags)
    $psi = New-Object Diagnostics.ProcessStartInfo $hostExe, "-NoProfile -ExecutionPolicy Bypass -File `"$f`""
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $sp = [Diagnostics.Process]::Start($psi)
    if (-not [AuJob]::Assign($job, $sp.Handle)) { throw 'cannot put the starter in the test job' }
    [IO.File]::WriteAllText($go, 'go')
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path $pids) -and $sw.Elapsed.TotalSeconds -lt 90) { Start-Sleep -Milliseconds 100 }
    $cp = if (Test-Path $pids) { @((Get-Content $pids -Raw).Trim() -split ' ' | ForEach-Object { [int]$_ }) } else { @() }
    $own = @(foreach ($c in $cp) { try { $o = [Diagnostics.Process]::GetProcessById($c); [void]$o.Handle; $o } catch { } })      # (taken while the job holds them alive: a held handle keeps the pid ours)
    [AuJob]::Close($job)      # the job closes: the starter, and a child that did not break away, end
    [void]$sp.WaitForExit(20000)
    # a child that broke away lives on: it is looked at for a few seconds (it ends early when it did not break away)
    $sw = [Diagnostics.Stopwatch]::StartNew(); $dead = $false
    while ($cp.Count -and $sw.Elapsed.TotalSeconds -lt 6 -and -not $dead) {
        $dead = -not $own.Count -or $own[0].HasExited
        if (-not $dead) { Start-Sleep -Milliseconds 100 }
    }
    foreach ($o in $own) { try { $o.Kill() } catch { } }      # (our own children)
    @{ Pids = $cp; ChildDied = $dead; Out = $(if (Test-Path $out) { Get-Content $out -Raw } else { '' }) }
}
$brk = Invoke-JobbedStarter 'breakaway' 0x2800          # KILL_ON_JOB_CLOSE | BREAKAWAY_OK
Assert-True ($brk.Pids.Count -eq 2 -and -not $brk.ChildDied -and "$($brk.Out)" -notmatch 'warning') 'detached start: in a kill-on-close job that allows breakaway the child survives the job (CREATE_BREAKAWAY_FROM_JOB), and nothing is warned'
$nobrk = Invoke-JobbedStarter 'nobreakaway' 0x2000      # KILL_ON_JOB_CLOSE only: breakaway is refused with error 5
$warns = @([regex]::Matches("$($nobrk.Out)", 'job: warning: the job object this process runs in does not allow a child to break away')).Count
Assert-True ($nobrk.Pids.Count -eq 2 -and $nobrk.ChildDied -and $warns -eq 1) "detached start: in a job that forbids breakaway the start is retried without it (a child is made), it is warned ONCE for two starts ($warns), and the child ends with the job"

Complete-Tests
