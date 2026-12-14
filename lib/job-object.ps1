# The job object `mq job` holds (docs/scheduler.md, "Limits of a run"): one Windows job object with KILL_ON_JOB_CLOSE, made on first use. The processes `mq job` starts
# (the dispatcher's wrapper, the `mq remote` of an attempt) are put in it, so
#   - when `mq job` dies, however it dies (a taskkill, a closed console, a crash), the OS closes the handle and ends every process in it: a command it started never outlives it;
#   - the CPU the processes of the run used is one number (CpuMs), which the hang rule of a dispatcher run reads;
#   - ending a run's whole tree is one call (Stop-JobHoldProcesses), also a grandchild that left its parent.
# A process is started SUSPENDED, put in the job and only then resumed (Start-JobHoldProcess): nothing it forks is ever outside, and the type is compiled before the first process
# starts. Its children are inside (membership is inherited). The same Win32 calls as MqJob in remote/runner.ps1, which cannot share its text: the runner ships to the worker as one file.
# Where the type cannot be compiled (Constrained PowerShell) or a job object cannot be made, nothing is held: the callers end a tree with taskkill /T instead.
# Dot-source it from lib/job-main.ps1.
$script:JobHoldReady = $null
function Initialize-JobHold {
    if ($null -ne $script:JobHoldReady) { return $script:JobHoldReady }
    $script:JobHoldReady = $false
    if ($env:MQ_JOBHOLD_OFF) { return $false }     # test hook: no job object (the taskkill fallback)
    try {
        if (-not ('MqJobHold' -as [type])) {
            Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class MqJobHold {
    [StructLayout(LayoutKind.Sequential)] struct BASIC { public long PerProcessUserTimeLimit; public long PerJobUserTimeLimit; public uint LimitFlags; public UIntPtr MinimumWorkingSetSize; public UIntPtr MaximumWorkingSetSize; public uint ActiveProcessLimit; public UIntPtr Affinity; public uint PriorityClass; public uint SchedulingClass; }
    [StructLayout(LayoutKind.Sequential)] struct IOC { public ulong A; public ulong B; public ulong C; public ulong D; public ulong E; public ulong F; }
    [StructLayout(LayoutKind.Sequential)] struct EXT { public BASIC Basic; public IOC Io; public UIntPtr ProcessMemoryLimit; public UIntPtr JobMemoryLimit; public UIntPtr PeakProcessMemoryUsed; public UIntPtr PeakJobMemoryUsed; }
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr CreateJobObject(IntPtr attrs, string name);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetInformationJobObject(IntPtr job, int cls, IntPtr info, uint len);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool QueryInformationJobObject(IntPtr job, int cls, IntPtr info, uint len, IntPtr returned);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateJobObject(IntPtr job, uint code);

    static IntPtr job = IntPtr.Zero;
    static readonly object lk = new object();

    // One job object for this process's life; KILL_ON_JOB_CLOSE (0x2000): when this process ends, so does everything in it.
    public static bool Create() {
        lock (lk) {
            if (job != IntPtr.Zero) return true;
            IntPtr j = CreateJobObject(IntPtr.Zero, null);
            if (j == IntPtr.Zero) return false;
            EXT ext = new EXT();
            ext.Basic.LimitFlags = 0x2000;
            int size = Marshal.SizeOf(typeof(EXT));
            IntPtr mem = Marshal.AllocHGlobal(size);
            try {
                Marshal.StructureToPtr(ext, mem, false);
                if (!SetInformationJobObject(j, 9, mem, (uint)size)) return false;
            } finally { Marshal.FreeHGlobal(mem); }
            job = j;
            return true;
        }
    }
    public static bool Assign(IntPtr process) { lock (lk) { return job != IntPtr.Zero && AssignProcessToJobObject(job, process); } }
    // CPU time (user + kernel, ms) of every process that was ever in the job, ended ones too; -1 when it cannot be read.
    public static long CpuMs() {
        lock (lk) {
            if (job == IntPtr.Zero) return -1;
            IntPtr mem = Marshal.AllocHGlobal(64);
            try {
                if (!QueryInformationJobObject(job, 1, mem, 48, IntPtr.Zero)) return -1;
                return (Marshal.ReadInt64(mem, 0) + Marshal.ReadInt64(mem, 8)) / 10000;
            } finally { Marshal.FreeHGlobal(mem); }
        }
    }
    // The processes in the job now (ActiveProcesses of JobObjectBasicAccountingInformation); -1 when it cannot be read.
    public static int Active() {
        lock (lk) {
            if (job == IntPtr.Zero) return -1;
            IntPtr mem = Marshal.AllocHGlobal(64);
            try {
                if (!QueryInformationJobObject(job, 1, mem, 48, IntPtr.Zero)) return -1;
                return Marshal.ReadInt32(mem, 40);
            } finally { Marshal.FreeHGlobal(mem); }
        }
    }
    public static void Terminate() { lock (lk) { if (job != IntPtr.Zero) TerminateJobObject(job, 3); } }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct STARTUPINFO { public int cb; public string lpReserved; public string lpDesktop; public string lpTitle; public int dwX; public int dwY; public int dwXSize; public int dwYSize; public int dwXCountChars; public int dwYCountChars; public int dwFillAttribute; public int dwFlags; public short wShowWindow; public short cbReserved2; public IntPtr lpReserved2; public IntPtr hStdInput; public IntPtr hStdOutput; public IntPtr hStdError; }
    [StructLayout(LayoutKind.Sequential)] struct PROCESS_INFORMATION { public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId; }
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool CreateProcessW(string app, System.Text.StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string cwd, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll", SetLastError = true)] static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateProcess(IntPtr process, uint code);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr h);

    // Starts a process SUSPENDED (no instruction of it has run) and puts it in the job before anything can fork: its whole tree is in the job from the first child on. It stays
    // suspended until Resume. $cmdLine: the whole command line; $envBlock: the environment as NAME=value NUL entries (null = this process's); no window of its own, the console and
    // the standard handles are inherited (what Process.Start does without redirection). Returns the pid; hProcess and hThread belong to the caller (Resume or Abort).
    // inJob is false when the job could not take it (no job, or the process is in a job that does not nest): the caller ends its tree with taskkill instead.
    public static int StartSuspended(string cmdLine, string envBlock, out IntPtr hProcess, out IntPtr hThread, out bool inJob) {
        STARTUPINFO si = new STARTUPINFO(); si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
        PROCESS_INFORMATION pi;
        IntPtr env = IntPtr.Zero;
        try {
            if (envBlock != null) env = Marshal.StringToHGlobalUni(envBlock);     // (the marshaller adds the final NUL: the block ends with two)
            // CREATE_SUSPENDED 0x4 | CREATE_UNICODE_ENVIRONMENT 0x400 | CREATE_NO_WINDOW 0x08000000
            if (!CreateProcessW(null, new System.Text.StringBuilder(cmdLine), IntPtr.Zero, IntPtr.Zero, true, 0x08000404u, env, null, ref si, out pi))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        } finally { if (env != IntPtr.Zero) Marshal.FreeHGlobal(env); }
        hProcess = pi.hProcess; hThread = pi.hThread;
        inJob = Assign(pi.hProcess);
        return pi.dwProcessId;
    }
    // Lets a suspended process run and closes our two handles (the caller holds its own Process object by then).
    public static void Resume(IntPtr hProcess, IntPtr hThread) {
        uint r = ResumeThread(hThread);
        int err = Marshal.GetLastWin32Error();
        if (r == 0xFFFFFFFFu) { TerminateProcess(hProcess, 3); CloseHandle(hThread); CloseHandle(hProcess); throw new System.ComponentModel.Win32Exception(err); }
        CloseHandle(hThread); CloseHandle(hProcess);
    }
    // A suspended process that will not be resumed (its Process object could not be made): ended, handles closed.
    public static void Abort(IntPtr hProcess, IntPtr hThread) { TerminateProcess(hProcess, 3); CloseHandle(hThread); CloseHandle(hProcess); }
}
'@
        }
        $script:JobHoldReady = [bool][MqJobHold]::Create()
    } catch { $script:JobHoldReady = $false }
    $script:JobHoldReady
}
# Starts a program INSIDE the held job: created suspended, put in the job, then resumed, so not even its first child is outside (Process.Start then assigning would leave the
# first moments of the process, and a cold start's whole Add-Type compile, outside: its children escaped). $vars: environment variables set for it on top of this process's
# (names keep their case). Returns the Process, or $null when nothing is held (no job object: the caller starts it with Process.Start and ends its tree with taskkill).
# A program that cannot be started throws (Win32Exception), as Process.Start does. Its output goes to this console / these handles; no window of its own.
function Start-JobHoldProcess([string]$exe, [string]$argLine, [hashtable]$vars = @{}) {
    if (-not (Initialize-JobHold)) { return $null }
    $envMap = New-Object 'System.Collections.Generic.SortedDictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($e in [Environment]::GetEnvironmentVariables().GetEnumerator()) { $envMap["$($e.Key)"] = "$($e.Value)" }
    foreach ($k in $vars.Keys) { $envMap["$k"] = "$($vars[$k])" }
    $block = ((@($envMap.Keys | ForEach-Object { "$_=$($envMap[$_])" }) -join "`0") + "`0")
    $name = if ($exe.StartsWith('"')) { $exe } else { '"' + $exe + '"' }
    $hp = [IntPtr]::Zero; $ht = [IntPtr]::Zero; $inJob = $false
    $procId = [MqJobHold]::StartSuspended("$name $argLine", $block, [ref]$hp, [ref]$ht, [ref]$inJob)
    # (.NET opens a Process's handle on first use, not in GetProcessById: `.Handle` opens it NOW, while the process still exists and cannot end, so its exit code stays readable
    # however soon the program ends once it is resumed)
    try { $p = [Diagnostics.Process]::GetProcessById($procId); [void]$p.Handle } catch { [MqJobHold]::Abort($hp, $ht); throw }
    [MqJobHold]::Resume($hp, $ht)
    $p
}
# The CPU milliseconds of everything that was in the held job (-1 = not held or not readable).
function Get-JobHoldCpuMs { if ($script:JobHoldReady) { try { [long][MqJobHold]::CpuMs() } catch { -1 } } else { -1 } }
# How many processes are in the held job now (-1 = not held or not readable).
function Get-JobHoldActive { if ($script:JobHoldReady) { try { [int][MqJobHold]::Active() } catch { -1 } } else { -1 } }
# Ends everything in the held job (the current child and its tree). The tree of $p is ended with taskkill /T /F FIRST, whatever state $p is in (a wrapper that already died
# leaves a tree behind that only its parent links name; a process outside the job, where the job could not take it, is reached only this way), then the job is terminated.
function Stop-JobHoldProcesses([Diagnostics.Process]$p = $null) {
    if ($p) {
        # (bounded: a taskkill that hangs is ended after 20 s, the job's own termination below still runs)
        try {
            $psi = New-Object Diagnostics.ProcessStartInfo 'taskkill.exe', "/PID $($p.Id) /T /F"
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
            $tk = [Diagnostics.Process]::Start($psi)
            [void]$tk.StandardOutput.ReadToEndAsync(); [void]$tk.StandardError.ReadToEndAsync()
            if (-not $tk.WaitForExit(20000)) { try { $tk.Kill() } catch { } }
        } catch { }
    }
    if ($script:JobHoldReady) { try { [MqJobHold]::Terminate() } catch { } }
}
