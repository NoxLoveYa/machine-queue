# The job object `mq job` holds (docs/scheduler.md, "Limits of a run"): one Windows job object with KILL_ON_JOB_CLOSE, made on first use. The processes `mq job` starts
# (the dispatcher's wrapper, the `mq remote` of an attempt) are put in it, so
#   - when `mq job` dies, however it dies (a taskkill, a closed console, a crash), the OS closes the handle and ends every process in it: a command it started never outlives it;
#   - the CPU the processes of the run used is one number (CpuMs), which the hang rule of a dispatcher run reads;
#   - ending a run's whole tree is one call (Stop-JobHoldProcesses), also a grandchild that left its parent.
# A process is put in right after it starts (Process.Start cannot start it inside): what it forks in the first milliseconds, before the assignment, is outside. Its children after
# that are inside (membership is inherited). The same Win32 calls as MqJob in remote/runner.ps1, which cannot share its text: the runner ships to the worker as one file.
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
}
'@
        }
        $script:JobHoldReady = [bool][MqJobHold]::Create()
    } catch { $script:JobHoldReady = $false }
    $script:JobHoldReady
}
# Puts a started process in the held job. $false when nothing is held (the caller then ends its tree with taskkill).
function Add-JobHoldProcess([Diagnostics.Process]$p) {
    if (-not (Initialize-JobHold)) { return $false }
    try { [bool][MqJobHold]::Assign($p.Handle) } catch { $false }
}
# The CPU milliseconds of everything that was in the held job (-1 = not held or not readable).
function Get-JobHoldCpuMs { if ($script:JobHoldReady) { try { [long][MqJobHold]::CpuMs() } catch { -1 } } else { -1 } }
# How many processes are in the held job now (-1 = not held or not readable).
function Get-JobHoldActive { if ($script:JobHoldReady) { try { [int][MqJobHold]::Active() } catch { -1 } } else { -1 } }
# Ends everything in the held job (the current child and its tree). Without a job: taskkill /T /F on $p.
function Stop-JobHoldProcesses([Diagnostics.Process]$p = $null) {
    if ($script:JobHoldReady) { try { [MqJobHold]::Terminate() } catch { } }
    if ($p) {
        try { if (-not $p.HasExited) { & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null } } catch { }
    }
}
