# runner.ps1 -- runs ONE job detached on a Windows build machine (PowerShell 5.1). agent.ps1 starts it with
# Win32_Process.Create, so the end of the SSH session does not kill it. It reads <RunDir>\job.json (docs/transport/runner.md) and writes
# <RunDir>\{pid,state,heartbeat,polled,log,exit,infra,held,peak,usage}. The exit file holds the command's exit code, or 3 when the runner itself
# ended the run (worktree locked, no slot, sync failed, stopped, busy flag, nobody polling, the job object helper or the runner's own start
# time unusable): infrastructure, not a test result; then <RunDir>\infra holds the reason.
# The command is STARTED inside a Windows Job Object (CreateProcess with PROC_THREAD_ATTRIBUTE_JOB_LIST; fallback: suspended, assign,
# resume), so no child it spawns can escape before an assign. KILL_ON_JOB_CLOSE is intended: when the runner dies, its job handle closes
# and the whole tree goes with it. The sync's git calls run in a second job object of the same kind (MqJob.RunSync): a runner ended by pid during the sync takes its hung git with it (also the two calls whose stdout it reads: MqJob.RunSyncCapture); the watchdog ends that job's calls while syncing (TerminateSync) and EndSync closes it before the command. `busy now`, -Stop and "nobody polls" end the job and, being sticky (a flag, and the watchdog fires every
# loop while the reason stands), also a command that has not started yet. The command's output goes through one pipe this runner reads.
param([Parameter(Mandatory = $true)][string]$RunDir)
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
# A job file that is missing, torn or corrupt reads as nothing, and a runner that went on with nothing would make folders at the drive root (`\lock`): the fields every step
# needs are checked as soon as the log and Exit-Early exist (below), and the run ends as infrastructure with the reason.
$job = $null; $jobProblem = ''
try { $job = Get-Content -Raw -LiteralPath "$RunDir\job.json" -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop } catch { $jobProblem = "job.json cannot be read ($($_.Exception.Message))" }
if (-not $jobProblem) {
    $missing = @()
    foreach ($f in 'root', 'worktree', 'runId', 'ref', 'commit') { if (-not "$($job.$f)".Trim()) { $missing += $f } }
    if (-not @($job.command).Count -or -not "$(@($job.command)[0])") { $missing += 'command' }
    if ($missing.Count) { $jobProblem = "job.json is incomplete (no $($missing -join ', '))" }
    elseif (-not [IO.Path]::IsPathRooted("$($job.root)") -or "$($job.root)".TrimEnd('\', '/').Length -le 2) { $jobProblem = "job.json names no usable root folder ('$($job.root)')" }
    elseif ("$($job.worktree)" -cnotmatch '^[A-Za-z0-9._-]+$' -or "$($job.worktree)" -match '^\.+$') { $jobProblem = "job.json names a worktree folder that is not a plain name ('$($job.worktree)')" }
}
if ($jobProblem) { $job = [pscustomobject]@{ root = ''; worktree = ''; pathAppend = @(); prefix = 'mq'; runId = ''; command = @() } }
# the machine's own PATH additions (its `PathAppend` key), appended last so what the system provides still wins; `%VAR%` and a leading `~/` expanded here
foreach ($pa in @($job.pathAppend)) {
    $pa = "$pa"; if (-not $pa) { continue }
    if ($pa -match '^~[\\/]') { $pa = $env:USERPROFILE + $pa.Substring(1) }
    $env:PATH += ';' + [Environment]::ExpandEnvironmentVariables($pa)
}
# the name prefix of the project (default mq): the owner marker `.<prefix>-owner`. Absent in a job file of before the prefix existed.
$prefix = if ($job.prefix) { "$($job.prefix)" } else { 'mq' }
$root = $job.root
# The folder the command runs in: `wt\<worktree key>` (the worktree's one build folder, shared by its runs, which take its lock one at a time), or for a `per-run` checkout
# `wt\<worktree key>@<n>` (the lowest n whose lock is free: runs of one worktree run side by side, each in its own folder; chosen below).
$perRun = "$($job.checkout)" -eq 'per-run'
$wt = "$root\wt\$($job.worktree)"
$pollLimit = if ($job.pollLimit) { [int]$job.pollLimit } else { 300 }
$slotLimit = if ($job.slotLimit) { [int]$job.slotLimit } else { 600 }

# One runner per run, for the whole life of the process: an exclusive handle (the OS frees it when this process ends, however it ends). A second
# runner for the same run folder (a retried `start` that was not caught by the agent's claim) finds it taken and goes away without touching anything.
try { $runnerLock = New-Object IO.FileStream("$RunDir\runner.lock", 'OpenOrCreate', 'ReadWrite', 'None') } catch { exit 3 }

# AppendData only (not 'Write'): the OS puts every write at the current end of the file, so a second writer of the log (Write-Warn, the agent's Add-RunLog) is never written over by this one (two plain append-mode streams each keep their own position)
function New-LogWriter { $w = New-Object IO.StreamWriter((New-Object IO.FileStream("$RunDir\log", 'Append', [Security.AccessControl.FileSystemRights]::AppendData, 'ReadWrite', 4096, 'None')), (New-Object Text.UTF8Encoding $false)); $w.AutoFlush = $true; $w }
$log = $null; try { $log = New-LogWriter } catch { }
# The test hook `testDiskFull` (job file): every write of a run file and of the log fails with "not enough space on the disk" until the log has been cleared to make room.
$script:testFull = [bool]$job.testDiskFull
function Assert-NoTestFull { if ($script:testFull) { throw (New-Object IO.IOException 'There is not enough space on the disk.', -2147024784) } }
# ERROR_DISK_FULL (112) and ERROR_HANDLE_DISK_FULL (39) in the low word of an exception's HResult, anywhere in its chain.
function Test-DiskFull($ex) { for ($e = $ex; $e; $e = $e.InnerException) { $h = [int]($e.HResult -band 0xFFFF); if ($h -eq 112 -or $h -eq 39) { return $true } }; $false }
# A log line never fails the run: a write that fails (the disk is full) is remembered, not thrown.
$script:logError = $null
function Log([string]$m) { try { Assert-NoTestFull; $log.WriteLine("remote: $m") } catch { $script:logError = $_.Exception } }
# A reader (the watchdog thread's ReadAllText of `state` every 2 s, the agent's poll) may hold the file for an instant: its share mode refuses the writer,
# and one such collision ended a run as a runner error (exit 3, infrastructure). So a write is tried again for up to 2 s.
function Write-RunFile([string]$name, [string]$text) {
    for ($i = 0; ; $i++) {
        try { Assert-NoTestFull; [IO.File]::WriteAllText("$RunDir\$name", $text); return } catch [IO.IOException] { if ($i -ge 20 -or (Test-DiskFull $_.Exception)) { throw }; Start-Sleep -Milliseconds 100 }
    }
}
# The one file of this run that can be big is the log: when nothing else can be written (the disk is full) its text goes, so that the reason and the exit file fit. The writer is
# opened again at the new end (a stream in append mode cannot seek back). $false when even that was refused.
function Clear-RunLog {
    try {
        $fs = New-Object IO.FileStream("$RunDir\log", 'Open', 'Write', 'ReadWrite'); try { $fs.SetLength(0) } finally { $fs.Dispose() }
        $script:testFull = $false
        try { $log.Dispose() } catch { }
        $script:log = $null; try { $script:log = New-LogWriter } catch { }
        $true
    } catch { $false }
}
function Set-State([string]$s) { Write-RunFile 'state' $s }
# The reason is written in a try of its own: when the run folder cannot be written (the disk is full) the log is cleared for room and the reason says so, `disk full on <root>`
# first (the poller prints it; the queue reads it as infrastructure). Never throws.
function Set-Infra([string]$why) {
    $text = $why -replace '[|\r\n]', ' '
    $script:infraText = $text
    $err = $null
    try { Write-RunFile 'infra' $text; return } catch { $err = $_.Exception }
    $lead = if (Test-DiskFull $err) { "disk full on $root" } else { "cannot write the run folder on $root ($($err.Message -replace '[|\r\n]', ' '))" }
    if (Clear-RunLog) { try { Write-RunFile 'infra' "${lead}: $text"; Log "$lead; the log was cleared to make room" } catch { } }
}
# The exit file comes last and appears whole (rename): the poller finishes when it sees it and the log is complete. With no room for the temp file it is written in place
# (one digit: a poll reads it whole or not at all), and as the last resort after the log has been cleared. Never throws: a run must not end without one.
# The first `exit` stays: a closer that found this runner dead (the agent's -Stop, prepare) may have written one, and a rename that replaced it would change the code a poller may
# have relayed already ([IO.File]::Move throws when the target exists; Move-Item -Force replaced it silently, and under `Continue` a failed Move-Item never reached the catch).
# The in-place writes create the file new (CreateNew fails when `exit` stands: one that appeared since the check stays), and a temp whose rename failed is deleted.
function Write-ExitInPlace([string]$exitPath, [string]$text) {
    $fs = [IO.File]::Open($exitPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    # CreateNew made the file: when the write fails, the empty file this call made goes (it would block the later fallbacks, and the poller would read no code)
    try { try { $b = [Text.Encoding]::ASCII.GetBytes($text); $fs.Write($b, 0, $b.Length) } finally { $fs.Dispose() } } catch { Remove-Item -LiteralPath $exitPath -Force -ErrorAction SilentlyContinue; throw }
}
function Write-ExitFile([int]$c) {
    $exitPath = "$RunDir\exit"
    if (Test-Path -LiteralPath $exitPath) { return }
    try { [IO.File]::WriteAllText("$RunDir\exit.tmp", "$c"); [IO.File]::Move("$RunDir\exit.tmp", $exitPath); return } catch { Remove-Item -LiteralPath "$RunDir\exit.tmp" -Force -ErrorAction SilentlyContinue; if (Test-Path -LiteralPath $exitPath) { return } }
    try { Write-ExitInPlace $exitPath "$c"; return } catch { if (Test-Path -LiteralPath $exitPath) { return } }
    if (Clear-RunLog) { try { [IO.File]::WriteAllText("$RunDir\exit.tmp", "$c"); [IO.File]::Move("$RunDir\exit.tmp", $exitPath) } catch { Remove-Item -LiteralPath "$RunDir\exit.tmp" -Force -ErrorAction SilentlyContinue; try { Write-ExitInPlace $exitPath "$c" } catch { } } }
}
# What the run ends with, as soon as it is classified and before the work that comes after the command (Stop-Leftovers, Remove-RunRefs: up to a minute): `result` = `<code>\n<infra>`,
# whole through a rename. When the runner cannot write its own `exit` (the agent's -Stop ended it by pid, it was killed) the agent's closers use it instead of a fixed 3
# (docs/transport/runner.md). Never throws, never clears the log: it is not the exit file.
$script:infraText = ''
function Write-Result([int]$c) {
    try { [IO.File]::WriteAllText("$RunDir\result.tmp", "$c`n$script:infraText"); Move-Item -Force -ErrorAction Stop "$RunDir\result.tmp" "$RunDir\result" } catch { }
}
# state done, then the exit file: the exit file is written whatever the state write does (a write that fails after its retries must not leave a finished run with no exit)
function Write-Done([int]$c) { try { Set-State 'done' } catch { Log "could not write the state: $($_.Exception.Message)" } finally { Write-ExitFile $c } }
# The runner cannot even start its work: infrastructure (exit 3), before any lock is taken.
function Exit-Early([string]$why) {
    Log "runner error: $why"; Set-Infra "runner error: $why"; Write-Done 3
    try { $log.Dispose() } catch { }
    exit 3
}
if ($jobProblem) { Exit-Early $jobProblem }

# Constrained PowerShell (AppLocker, WDAC) cannot Add-Type: say so instead of failing later with a misleading 127.
$mode = "$($ExecutionContext.SessionState.LanguageMode)"
if ($mode -ne 'FullLanguage') { Exit-Early "PowerShell runs in $mode mode here (needs FullLanguage: a script policy on this machine?)" }
# the prefix becomes part of a file name: only these characters
if ($prefix -cnotmatch '^[A-Za-z0-9_-]+$') { Exit-Early 'bad prefix' }

$typeError = ''
if (-not $job.testTypeLoadFail) {
    try { Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

// The job object could not be made or used: infrastructure of this machine, not a failed command.
public class MqJobException : Exception { public MqJobException(string m) : base(m) { } }

public static class MqJob {
    [StructLayout(LayoutKind.Sequential)] struct BASIC { public long PerProcessUserTimeLimit; public long PerJobUserTimeLimit; public uint LimitFlags; public UIntPtr MinimumWorkingSetSize; public UIntPtr MaximumWorkingSetSize; public uint ActiveProcessLimit; public UIntPtr Affinity; public uint PriorityClass; public uint SchedulingClass; }
    [StructLayout(LayoutKind.Sequential)] struct IOC { public ulong A; public ulong B; public ulong C; public ulong D; public ulong E; public ulong F; }
    [StructLayout(LayoutKind.Sequential)] struct EXT { public BASIC Basic; public IOC Io; public UIntPtr ProcessMemoryLimit; public UIntPtr JobMemoryLimit; public UIntPtr PeakProcessMemoryUsed; public UIntPtr PeakJobMemoryUsed; }
    [StructLayout(LayoutKind.Sequential)] struct SA { public int Length; public IntPtr Descriptor; public int Inherit; }
    [StructLayout(LayoutKind.Sequential)] struct STARTUPINFO { public int cb; public IntPtr Reserved; public IntPtr Desktop; public IntPtr Title; public int X; public int Y; public int XSize; public int YSize; public int XChars; public int YChars; public int Fill; public int Flags; public short ShowWindow; public short Reserved2; public IntPtr Reserved2p; public IntPtr StdIn; public IntPtr StdOut; public IntPtr StdErr; }
    [StructLayout(LayoutKind.Sequential)] struct STARTUPINFOEX { public STARTUPINFO Info; public IntPtr AttributeList; }
    [StructLayout(LayoutKind.Sequential)] struct PROCESS_INFORMATION { public IntPtr Process; public IntPtr Thread; public int ProcessId; public int ThreadId; }
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr CreateJobObject(IntPtr attrs, string name);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetInformationJobObject(IntPtr job, int cls, IntPtr info, uint len);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool QueryInformationJobObject(IntPtr job, int cls, IntPtr info, uint len, IntPtr returned);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateJobObject(IntPtr job, uint code);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CreatePipe(out IntPtr read, out IntPtr write, ref SA sa, uint size);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetHandleInformation(IntPtr h, uint mask, uint flags);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr CreateFileW(string name, uint access, uint share, ref SA sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attribute, IntPtr value, IntPtr size, IntPtr previous, IntPtr returned);
    [DllImport("kernel32.dll")] static extern void DeleteProcThreadAttributeList(IntPtr list);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool CreateProcessW(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string dir, ref STARTUPINFOEX si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll", SetLastError = true)] static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateProcess(IntPtr process, uint code);
    [DllImport("kernel32.dll", SetLastError = true)] static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetExitCodeProcess(IntPtr process, out uint code);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);

    public static int TestDelayAfterStartMs = 0;        // test hooks (job.json test*): a pause right after the start, a job that cannot be made,
    public static bool TestFailCreate = false;          // the fallback (suspended) start
    public static bool TestForceSuspended = false;
    static IntPtr job = IntPtr.Zero;
    static volatile bool killed = false;                // sticky: set by Terminate(), so a kill that comes before the command has started still holds
    public static volatile bool KilledWhileRunning = false;   // set by Run: a stop was in force before the command ended (one after a natural exit does not count)
    static readonly object jobLock = new object();
    static readonly object logLock = new object();

    // Two job objects for the runner's life, both KILL_ON_JOB_CLOSE: when the runner dies, so does everything in them (intended). `job` holds the command's
    // tree (its CPU, memory and peak are the command's own); `syncJob` holds the sync's git calls, so a git that hangs, or a child of it, ends with the runner.
    static IntPtr syncJob = IntPtr.Zero;
    static void Create() {
        lock (jobLock) {
            if (job != IntPtr.Zero) return;
            job = NewJob();
        }
    }
    static void CreateSync() {
        lock (jobLock) {
            if (syncJob != IntPtr.Zero) return;
            syncJob = NewJob();
        }
    }
    static IntPtr NewJob() {
        {
            if (TestFailCreate) throw new MqJobException("test hook: no job object");
            IntPtr j = CreateJobObject(IntPtr.Zero, null);
            if (j == IntPtr.Zero) throw new MqJobException("CreateJobObject failed: " + Marshal.GetLastWin32Error());
            EXT ext = new EXT();
            ext.Basic.LimitFlags = 0x2000;   // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            int size = Marshal.SizeOf(typeof(EXT));
            IntPtr mem = Marshal.AllocHGlobal(size);
            try {
                Marshal.StructureToPtr(ext, mem, false);
                if (!SetInformationJobObject(j, 9, mem, (uint)size)) throw new MqJobException("SetInformationJobObject failed: " + Marshal.GetLastWin32Error());
            } finally { Marshal.FreeHGlobal(mem); }
            return j;
        }
    }
    // The most memory the job's processes held together (PeakJobMemoryUsed, committed bytes), in MB; 0 when it cannot be read. The peak
    // stays readable after TerminateJobObject, as long as the handle is open (the runner's life).
    public static long PeakMb() {
        lock (jobLock) {
            if (job == IntPtr.Zero) return 0;
            int size = Marshal.SizeOf(typeof(EXT));
            IntPtr mem = Marshal.AllocHGlobal(size);
            try {
                if (!QueryInformationJobObject(job, 9, mem, (uint)size, IntPtr.Zero)) return 0;
                EXT ext = (EXT)Marshal.PtrToStructure(mem, typeof(EXT));
                return (long)((ulong)ext.PeakJobMemoryUsed / 1048576UL);
            } finally { Marshal.FreeHGlobal(mem); }
        }
    }
    // CPU time (user + kernel, ms) of every process that was ever in the job, ended ones too (JobObjectBasicAccountingInformation); -1 when it
    // cannot be read. The watchdog's hang rule reads it: a tree whose number does not move is doing nothing.
    public static long CpuMs() {
        lock (jobLock) {
            if (job == IntPtr.Zero) return -1;
            IntPtr mem = Marshal.AllocHGlobal(64);
            try {
                if (!QueryInformationJobObject(job, 1, mem, 48, IntPtr.Zero)) return -1;
                return (Marshal.ReadInt64(mem, 0) + Marshal.ReadInt64(mem, 8)) / 10000;
            } finally { Marshal.FreeHGlobal(mem); }
        }
    }
    // The pids in the job right now (JobObjectBasicProcessIdList), at most 512; empty when it cannot be read.
    public static int[] Pids() {
        lock (jobLock) {
            if (job == IntPtr.Zero) return new int[0];
            int size = 8 + IntPtr.Size * 512;
            IntPtr mem = Marshal.AllocHGlobal(size);
            try {
                for (int i = 0; i < size; i++) Marshal.WriteByte(mem, i, 0);
                // ERROR_MORE_DATA (234) still fills the list; any other failure leaves nothing to read
                if (!QueryInformationJobObject(job, 3, mem, (uint)size, IntPtr.Zero) && Marshal.GetLastWin32Error() != 234) return new int[0];
                int n = Math.Min(Marshal.ReadInt32(mem, 4), 512);
                int[] r = new int[n];
                for (int i = 0; i < n; i++) r[i] = (int)Marshal.ReadIntPtr(mem, 8 + i * IntPtr.Size).ToInt64();
                return r;
            } finally { Marshal.FreeHGlobal(mem); }
        }
    }
    // The memory the job's processes hold now, in MB: the sum of PrivateUsage (committed, private bytes) over its pids. A process that cannot be opened
    // (it ended, or another user's) counts 0. This is the Windows figure of the learning key (docs/transport/limits-and-usage.md, "Usage").
    [StructLayout(LayoutKind.Sequential)] struct PMC { public uint cb; public uint PageFaultCount; public UIntPtr PeakWorkingSetSize; public UIntPtr WorkingSetSize; public UIntPtr QuotaPeakPagedPoolUsage; public UIntPtr QuotaPagedPoolUsage; public UIntPtr QuotaPeakNonPagedPoolUsage; public UIntPtr QuotaNonPagedPoolUsage; public UIntPtr PagefileUsage; public UIntPtr PeakPagefileUsage; public UIntPtr PrivateUsage; }
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("psapi.dll", SetLastError = true)] static extern bool GetProcessMemoryInfo(IntPtr process, ref PMC counters, uint size);
    public static long CommitMb() {
        long total = 0;
        foreach (int pid in Pids()) {
            IntPtr h = OpenProcess(0x1000, false, pid);              // PROCESS_QUERY_LIMITED_INFORMATION
            if (h == IntPtr.Zero) continue;
            try {
                PMC c = new PMC(); c.cb = (uint)Marshal.SizeOf(typeof(PMC));
                if (GetProcessMemoryInfo(h, ref c, c.cb)) total += (long)(ulong)c.PrivateUsage;
            } finally { CloseHandle(h); }
        }
        return total / 1048576;
    }
    // Ends every process in the job. The watchdog thread calls it, any time: before, during or after the command. The flag stays set, so a
    // command that is not started yet never starts (Run returns 3) and one that starts meanwhile is ended at once.
    public static void Terminate() { killed = true; lock (jobLock) { if (job != IntPtr.Zero) TerminateJobObject(job, 3); } }

    static string Quote(string a) {
        if (a.Length > 0 && a.IndexOfAny(new char[] { ' ', '\t', '\n', '\v', '"' }) < 0) return a;
        StringBuilder sb = new StringBuilder("\"");
        int bs = 0;
        foreach (char c in a) {
            if (c == '\\') { bs++; }
            else if (c == '"') { sb.Append('\\', bs * 2 + 1); sb.Append('"'); bs = 0; }
            else { sb.Append('\\', bs); bs = 0; sb.Append(c); }
        }
        sb.Append('\\', bs * 2); sb.Append('"');
        return sb.ToString();
    }
    static Thread Pump(Stream from, Stream log) {
        Thread t = new Thread(delegate () {
            byte[] buf = new byte[16384];
            try {
                using (from) {                                       // closes the pipe's read end
                    int n;
                    while ((n = from.Read(buf, 0, buf.Length)) > 0) { lock (logLock) { log.Write(buf, 0, n); log.Flush(); } }
                }
            } catch (Exception) { }
        });
        t.IsBackground = true; t.Start();
        return t;
    }
    // CreateProcess with stdin = NUL, stdout and stderr = the pipe's write end, only those handles inherited; inJob: the job is named in the
    // attribute list (the process is born inside it), else the process is made suspended.
    // outH is the stdout handle: `write` (one pipe for both streams) or, for a captured call, the second pipe's write end (stderr stays on `write`).
    static bool Launch(IntPtr jobH, string file, string cmd, string dir, IntPtr nul, IntPtr write, IntPtr outH, bool inJob, out PROCESS_INFORMATION pi, out int err) {
        IntPtr size = IntPtr.Zero;
        int count = inJob ? 2 : 1;
        int nHandles = outH == write ? 2 : 3;
        InitializeProcThreadAttributeList(IntPtr.Zero, count, 0, ref size);
        IntPtr list = Marshal.AllocHGlobal(size);
        IntPtr handles = Marshal.AllocHGlobal(IntPtr.Size * 3);
        IntPtr jobs = Marshal.AllocHGlobal(IntPtr.Size);
        pi = new PROCESS_INFORMATION(); err = 0;
        bool listed = false;
        try {
            if (!InitializeProcThreadAttributeList(list, count, 0, ref size)) { err = Marshal.GetLastWin32Error(); return false; }
            listed = true;
            Marshal.WriteIntPtr(handles, 0, nul); Marshal.WriteIntPtr(handles, IntPtr.Size, write);
            if (nHandles == 3) Marshal.WriteIntPtr(handles, IntPtr.Size * 2, outH);
            if (!UpdateProcThreadAttribute(list, 0, (IntPtr)0x20002, handles, (IntPtr)(IntPtr.Size * nHandles), IntPtr.Zero, IntPtr.Zero)) { err = Marshal.GetLastWin32Error(); return false; }   // PROC_THREAD_ATTRIBUTE_HANDLE_LIST
            if (inJob) {
                Marshal.WriteIntPtr(jobs, jobH);
                if (!UpdateProcThreadAttribute(list, 0, (IntPtr)0x2000D, jobs, (IntPtr)IntPtr.Size, IntPtr.Zero, IntPtr.Zero)) { err = Marshal.GetLastWin32Error(); return false; }   // PROC_THREAD_ATTRIBUTE_JOB_LIST
            }
            STARTUPINFOEX si = new STARTUPINFOEX();
            si.Info.cb = Marshal.SizeOf(typeof(STARTUPINFOEX));
            si.Info.Flags = 0x100 | 0x1;                             // STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW
            si.Info.ShowWindow = 0;                                  // SW_HIDE: a GUI child stays hidden too
            si.Info.StdIn = nul; si.Info.StdOut = outH; si.Info.StdErr = write;
            si.AttributeList = list;
            uint flags = 0x80000 | 0x08000000 | 0x400;               // EXTENDED_STARTUPINFO_PRESENT | CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT
            if (!inJob) flags |= 0x4;                                // CREATE_SUSPENDED
            // lpEnvironment null = this process's environment; the command line is a writable buffer
            if (!CreateProcessW(file, new StringBuilder(cmd), IntPtr.Zero, IntPtr.Zero, true, flags, IntPtr.Zero, dir, ref si, out pi)) { err = Marshal.GetLastWin32Error(); return false; }
            return true;
        } finally {
            if (listed) DeleteProcThreadAttributeList(list);
            Marshal.FreeHGlobal(list); Marshal.FreeHGlobal(handles); Marshal.FreeHGlobal(jobs);
        }
    }
    // Runs file+args in dir inside the job, copying stdout and stderr to the log; returns the exit code (3 when a stop came before it
    // started). After the command ends the job is always ended too, once the pipe has had graceMs to drain: a leftover child that holds the
    // pipe open would hang us, one that does not hold it must not outlive the command either (this end does not set the sticky flag).
    // A command that cannot be started is a Win32Exception; the job object failing (also NUL) is an MqJobException.
    public static int Run(string file, string[] args, string dir, Stream log, int graceMs) { return Exec(false, file, args, dir, log, null, graceMs); }
    // The same for one of the sync's calls (git fetch, checkout, ...), in the runner's other job object: a call that hangs ends with the runner (a -Stop by pid), with its
    // children, so none is left holding a lock (`index.lock`). It leaves the command's job, its CPU and memory counters, and KilledWhileRunning alone.
    public static int RunSync(string file, string[] args, string dir, Stream log, int graceMs) { return Exec(true, file, args, dir, log, null, graceMs); }
    // A sync call whose stdout the runner reads (git ls-files, rev-parse): in the same sync job, so a hang of it is taken by the stop too. Its stdout goes to `capture` (a second pipe,
    // never the log), its stderr to the log. Returns the exit code.
    public static int RunSyncCapture(string file, string[] args, string dir, Stream log, Stream capture, int graceMs) { return Exec(true, file, args, dir, log, capture, graceMs); }
    // A sync call that is ended with its children when it is still there after limitMs (a git whose hook never ends): returns 124 then, else the exit code.
    public static int RunSyncLimited(string file, string[] args, string dir, Stream log, int graceMs, int limitMs) { return Exec(true, file, args, dir, log, null, graceMs, limitMs); }
    // Both: stdout into `capture`, ended with its children after limitMs (124). The run's own refs are listed and deleted with it (a hook of the repository can hang).
    public static int RunSyncCaptureLimited(string file, string[] args, string dir, Stream log, Stream capture, int graceMs, int limitMs) { return Exec(true, file, args, dir, log, capture, graceMs, limitMs); }
    // Ends every process in the sync job now (the watchdog, while the run is still syncing: a stop, the busy flag, nobody polling). The job stays usable: the runner's next call
    // starts with its own abort check.
    public static void TerminateSync() { lock (jobLock) { if (syncJob != IntPtr.Zero) TerminateJobObject(syncJob, 3); } }
    // The sync is over: whatever is left in the sync job (a detached git gc, a child that left its parent) ends, and its handle is closed.
    public static void EndSync() { lock (jobLock) { if (syncJob != IntPtr.Zero) { TerminateJobObject(syncJob, 3); CloseHandle(syncJob); syncJob = IntPtr.Zero; } } }
    static int Exec(bool sync, string file, string[] args, string dir, Stream log, Stream capture, int graceMs) { return Exec(sync, file, args, dir, log, capture, graceMs, 0); }
    static int Exec(bool sync, string file, string[] args, string dir, Stream log, Stream capture, int graceMs, int limitMs) {
        if (!sync) KilledWhileRunning = false;
        if (sync) CreateSync(); else Create();
        IntPtr jb = sync ? syncJob : job;
        string[] q = new string[args.Length + 1];
        q[0] = Quote(file);
        for (int i = 0; i < args.Length; i++) q[i + 1] = Quote(args[i]);
        string cmd = string.Join(" ", q);
        SA sa = new SA(); sa.Length = Marshal.SizeOf(typeof(SA)); sa.Inherit = 1;
        IntPtr read, write;
        if (!CreatePipe(out read, out write, ref sa, 0)) throw new Win32Exception(Marshal.GetLastWin32Error());
        SetHandleInformation(read, 1, 0);                            // the read end is ours only
        IntPtr read2 = IntPtr.Zero, write2 = IntPtr.Zero;            // the stdout pipe of a captured call
        if (capture != null) {
            if (!CreatePipe(out read2, out write2, ref sa, 0)) { int ep = Marshal.GetLastWin32Error(); CloseHandle(read); CloseHandle(write); throw new Win32Exception(ep); }
            SetHandleInformation(read2, 1, 0);
        }
        IntPtr outH = capture != null ? write2 : write;
        IntPtr nul = CreateFileW("NUL", 0x80000000, 3, ref sa, 3, 0, IntPtr.Zero);
        if (nul == (IntPtr)(-1)) {
            int en = Marshal.GetLastWin32Error();
            CloseHandle(read); CloseHandle(write);
            if (capture != null) { CloseHandle(read2); CloseHandle(write2); }
            throw new MqJobException("cannot open NUL for the command's stdin: " + en);
        }
        PROCESS_INFORMATION pi = new PROCESS_INFORMATION();
        bool started = false;
        try {
            lock (jobLock) {
                if (killed) { if (!sync) KilledWhileRunning = true; return 3; }
                int err = 0;
                bool inJob = !TestForceSuspended;
                if (inJob) started = Launch(jb, file, cmd, dir, nul, write, outH, true, out pi, out err);
                if (!started && (!inJob || err == 87 || err == 50)) {   // no job list on this Windows (invalid parameter / not supported): suspended, assign, resume
                    started = Launch(jb, file, cmd, dir, nul, write, outH, false, out pi, out err);
                    if (started) {
                        if (!AssignProcessToJobObject(jb, pi.Process)) {
                            int e2 = Marshal.GetLastWin32Error();
                            TerminateProcess(pi.Process, 1); CloseHandle(pi.Thread); CloseHandle(pi.Process);
                            started = false;                         // the finally block closes the pipe's read end
                            throw new MqJobException("AssignProcessToJobObject failed: " + e2);
                        }
                        if (killed) {                                // a stop came while we started: it never runs
                            TerminateProcess(pi.Process, 3); CloseHandle(pi.Thread); CloseHandle(pi.Process);
                            started = false; if (!sync) KilledWhileRunning = true;
                            return 3;
                        }
                        if (ResumeThread(pi.Thread) == 0xFFFFFFFF) {
                            int e3 = Marshal.GetLastWin32Error();
                            TerminateProcess(pi.Process, 1); CloseHandle(pi.Thread); CloseHandle(pi.Process);
                            started = false;
                            throw new MqJobException("ResumeThread failed: " + e3);
                        }
                    }
                }
                if (!started) throw new Win32Exception(err);
                if (killed) TerminateJobObject(jb, 3);              // a stop came while we started
            }
        } finally {
            CloseHandle(write);                                      // our copy: the pipe ends when the job's processes close theirs
            if (capture != null) CloseHandle(write2);
            if (nul != IntPtr.Zero && nul != (IntPtr)(-1)) CloseHandle(nul);
            if (!started) { CloseHandle(read); if (capture != null) CloseHandle(read2); }
        }
        CloseHandle(pi.Thread);
        if (TestDelayAfterStartMs > 0) Thread.Sleep(TestDelayAfterStartMs);
        Thread t1 = Pump(new FileStream(new SafeFileHandle(read, true), FileAccess.Read, 4096, false), log);
        Thread t2 = capture != null ? Pump(new FileStream(new SafeFileHandle(read2, true), FileAccess.Read, 4096, false), capture) : null;
        bool limited = false;
        if (limitMs > 0 && WaitForSingleObject(pi.Process, (uint)limitMs) == 0x102) {       // WAIT_TIMEOUT: the call and what it started end now
            limited = true;
            lock (jobLock) { TerminateJobObject(jb, 3); }
        }
        WaitForSingleObject(pi.Process, limited ? 5000u : 0xFFFFFFFF);
        if (!sync) KilledWhileRunning = killed;                      // the state at the end of the command, not after
        uint code = 0; GetExitCodeProcess(pi.Process, out code); CloseHandle(pi.Process);
        if (limited) code = 124;
        bool drained = t1.Join(graceMs);
        if (t2 != null && !t2.Join(graceMs)) drained = false;
        // the command: also a grandchild that does not hold the pipe; a sync call: only what holds the pipe (a detached git gc it left may go on)
        if (!sync || !drained) { lock (jobLock) { TerminateJobObject(jb, 3); } }
        if (!drained) { t1.Join(5000); if (t2 != null) t2.Join(5000); }
        return unchecked((int)code);
    }
}
'@
    } catch { $typeError = $_.Exception.Message }
}
if (-not ('MqJob' -as [type])) { Exit-Early "cannot load the job object helper$(if ($typeError) { ": $typeError" })" }

# A process start as FILETIME ticks (UTC, 100 ns, as GetProcessTimes gives it), from the process object (no local-time conversion of our
# own); when that is not allowed (another user's elevated process) from CIM, whose start is only exact to a microsecond. 0 = no such
# process, -1 = cannot be read. Two starts are the same process when they differ by under 50 ticks (5 us).
function Get-StartTicks([int]$id) {
    $p = Get-Process -Id $id -ErrorAction SilentlyContinue
    if (-not $p) { return [long]0 }
    try { return [long]$p.StartTime.ToFileTimeUtc() } catch { }
    try { $c = Get-CimInstance Win32_Process -Filter "ProcessId=$id" -OperationTimeoutSec 20 -ErrorAction Stop; if ($c) { return [long]$c.CreationDate.ToUniversalTime().ToFileTimeUtc() } else { return [long]0 } } catch { return [long]-1 }
}
function Test-SameStart([long]$a, [long]$b) { [Math]::Abs($a - $b) -le 50 }
# The age in seconds of a file stamped $fileUtc, at $nowUtc: UTC against UTC, so the daylight-saving step never moves it (local time minus local time is an hour wrong across it,
# and a `nopoller` stop of every run followed). A stamp from the future is age 0. A duration inside this process is a Stopwatch. (The same text is in lib/job-queue.ps1 and agent.ps1.)
function Get-AgeSeconds([datetime]$nowUtc, [datetime]$fileUtc) { [Math]::Max(0.0, ($nowUtc.ToUniversalTime() - $fileUtc.ToUniversalTime()).TotalSeconds) }
# This runner is named `<pid> <start>`: -Stop, prune and the locks tell it from a stranger that was given its pid later. Its own start is
# read up to 3 times; when it stays unreadable the run ends here (infrastructure), before any lock is taken: nobody could prove who holds them.
$myStart = [long]-1
for ($try = 0; $try -lt 3 -and $myStart -le 0; $try++) {
    if ($try -gt 0) { Start-Sleep -Milliseconds 300 }
    $myStart = if ($job.testStartUnreadable) { [long]-1 } else { Get-StartTicks $PID }
}
$me = "$PID $myStart"
if ($job.testDelayBeforePidMs) { Start-Sleep -Milliseconds ([int]$job.testDelayBeforePidMs) }      # test hook: a runner that is slow to say it is there
try { [IO.File]::WriteAllText("$RunDir\pid", $me) } catch { Exit-Early "cannot write $RunDir\pid ($($_.Exception.Message))" }
if ($myStart -le 0) { Exit-Early "cannot read this runner's own start time (pid $PID)" }
# A `stop` that came before this runner began (the agent gave up waiting for it, or -Stop ran early): no work at all.
if (Test-Path "$RunDir\stop") {
    # `-Stop` by hand (the file says `hand`) is not infrastructure: exit 130, which the queue never retries
    $byHand = ((Get-Content -Raw -LiteralPath "$RunDir\stop" -ErrorAction SilentlyContinue) -replace '\s', '') -eq 'hand'
    $c0 = if ($byHand) { 130 } else { 3 }
    Log 'stopped by -Stop before the runner started any work'; Set-Infra $(if ($byHand) { 'stopped by hand: -Stop (before the run started)' } else { 'stopped by -Stop (before the run started)' }); Write-Done $c0
    $log.Dispose(); exit $c0
}
try {
    Write-RunFile 'polled' "$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"     # the poller's clock starts now (the agent's `poll` writes this file too: tried again on a collision)
    Set-State 'starting'
} catch { Exit-Early "cannot write the run folder ($($_.Exception.Message))" }

# Heartbeat: a thread of its own, so a silent compile still beats. The poller reads the file's age (the machine's own clock).
# $ux: what the usage sampler measured last (shared with it); $uxLock: held by the sampler while it writes `usage` and by this thread for the final line.
$ux = [hashtable]::Synchronized(@{ Final = $false; Mem = 0; Max = 0; C30 = 0.0; PeakCores = 0.0 })
$uxLock = New-Object object
$rs = [runspacefactory]::CreateRunspace(); $rs.Open()
$ps = [powershell]::Create(); $ps.Runspace = $rs
# The same thread is the watchdog. From the state `running` on it ends the command's Job Object (every process in it, within one loop of
# 2 s) when: the flag file `<root>\busy` starts with `now` (and its optional `until=<time>` has not passed): it leaves `preempted`;
# `<RunDir>\stop` exists (agent `stop`); or `<RunDir>\polled` is older than the limit (nobody follows the run): it leaves `nopoller`.
# It does not fire once: every loop while one of these stands it ends the job again (a command that was not started yet, or that spawned
# a child meanwhile, is caught; the kill is sticky inside MqJob). The runner then writes exit 3 and the reason (infrastructure: the whole
# job moves to another machine).
# Two more reasons end the command and are NOT infrastructure (exit 124, the reason in `infra`, which the queue reads as a failed job, never retried):
#  - `limit`: the command has run for $runLimit s (job file `limit`, from `mq remote -Limit`; the clock starts with the command);
#  - `hung`: the hang rule. The job's processes (every one that was ever in the Job Object: its CPU counter) used under $idleMs ms of CPU
#    in $idleSec s in a row (job file `idleSeconds` and `idleCpuSeconds`; 0 = off). Output is not progress here: only CPU is. The reason names
#    the busiest processes of the tree (`hung: no CPU for N s (tree: cl.exe 4120 12.0 s, ...)`).
[void]$ps.AddScript({
    param($hb, $busy, $dir, $limit, $runLimit, $idleSec, $idleMs, $ux, $uxLock, $hooks)
    # Durations here are a Stopwatch's seconds (monotonic: the daylight-saving step or a clock set back moves none of them); the age of a FILE is UTC against UTC.
    $t0 = $null; $samples = New-Object Collections.ArrayList; $clk = [Diagnostics.Stopwatch]::StartNew()
    function Get-AgeSeconds([datetime]$nowUtc, [datetime]$fileUtc) { [Math]::Max(0.0, ($nowUtc.ToUniversalTime() - $fileUtc.ToUniversalTime()).TotalSeconds) }
    # The usage sampler (docs/transport/limits-and-usage.md, "Usage"): every loop (2 s) while the state is `running`, whatever the hang rule says. It keeps the last 30 samples (60 s)
    # of the command's tree: committed memory, the job's CPU time. `<RunDir>\usage` is one line of key=value tokens, rewritten whole through a rename. The numbers go to
    # $ux (shared) so the main thread can write the final line from them; $uxLock keeps a late tick from overwriting that final line.
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $U = @{ T0 = $null; Pk = 0.0; S = New-Object Collections.ArrayList }
    function Write-Usage([long]$cpu) {
        $now = $clk.Elapsed.TotalSeconds
        if ($null -eq $U.T0) { $U.T0 = $now }
        $mem = [MqJob]::CommitMb(); $pkMb = [MqJob]::PeakMb()
        [void]$U.S.Add(@($now, $cpu, $mem)); while ($U.S.Count -gt 30) { $U.S.RemoveAt(0) }
        $mx = 0; foreach ($s in $U.S) { if ($s[2] -gt $mx) { $mx = $s[2] } }
        # cores30: the CPU over the newest sample at least 30 s back (the oldest one while the run is younger); peak_cores: the largest average over 10 s so far
        $b = $U.S[0]; for ($i = $U.S.Count - 1; $i -ge 0; $i--) { if (($now - $U.S[$i][0]) -ge 30) { $b = $U.S[$i]; break } }
        $c30 = 0.0; $dt = ($now - $b[0]); if ($dt -ge 1) { $c30 = ($cpu - $b[1]) / 1000 / $dt }
        $w = $U.S[0]; for ($i = $U.S.Count - 1; $i -ge 0; $i--) { if (($now - $U.S[$i][0]) -ge 10) { $w = $U.S[$i]; break } }
        # (only a whole 10 s window counts: a younger run has no peak yet. The first ticks' two-sample "windows" gave a start-up burst as the peak of the whole run)
        $dw = ($now - $w[0]); if ($dw -ge 10) { $p10 = ($cpu - $w[1]) / 1000 / $dw; if ($p10 -gt $U.Pk) { $U.Pk = $p10 } }
        $runSec = [int]($now - $U.T0)
        [Threading.Monitor]::Enter($uxLock)
        try {
            if ($ux.Final) { return }
            $ux.Mem = $mem; $ux.Max = $mx; $ux.C30 = $c30; $ux.PeakCores = $U.Pk
            $line = 'v=1 run_sec={0} mem_mb={1} mem_max60_mb={2} peak_mb={3} cores30={4} peak_cores={5} cpu_sec={6}' -f $runSec, $mem, $mx, $pkMb, $c30.ToString('0.00', $inv), $U.Pk.ToString('0.00', $inv), ($cpu / 1000.0).ToString('0.00', $inv)
            # (test hook: a tick that is in flight with the lock held, between its line and its write, until `tick-go` exists, 60 s at most: the final line must wait for it)
            if ($hooks.HoldTick) { [IO.File]::WriteAllText("$dir\tick-hold", 'hold'); for ($i = 0; $i -lt 600 -and -not [IO.File]::Exists("$dir\tick-go"); $i++) { Start-Sleep -Milliseconds 100 } }
            [IO.File]::WriteAllText("$dir\usage.tmp", $line)
            if (Test-Path "$dir\usage") { [IO.File]::Replace("$dir\usage.tmp", "$dir\usage", [NullString]::Value) } else { [IO.File]::Move("$dir\usage.tmp", "$dir\usage") }
        } finally { [Threading.Monitor]::Exit($uxLock) }
    }
    # The busy flag's text when it says `now` and its optional `until=<time>` has not passed, else ''.
    function Get-BusyText([string]$path) {
        if (-not (Test-Path $path)) { return '' }
        $t = ([IO.File]::ReadAllText($path)).Trim()
        if ($t -notmatch '^now\b') { return '' }
        if ($t -match 'until=(\S+)') {
            $d = [datetime]::MinValue
            if ([datetime]::TryParse($Matches[1], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$d) -and (Get-Date) -ge $d) { return '' }
        }
        $t
    }
    # `state` is read with every share mode the writer may need (the runner rewrites it; a read that denies it a write made a run end as a runner error)
    function Read-State([string]$p) {
        $f = New-Object IO.FileStream($p, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try { (New-Object IO.StreamReader($f)).ReadToEnd() } finally { $f.Dispose() }
    }
    # An error in one pass (a file that cannot be read, a process that vanishes under the walk) must not end the thread: the pass is dropped and the next one tries again, with one
    # WARNING line in the run's log (then one in 30 passes: a persistent error is not a flood). A thread that ends anyway is seen by the main thread (Get-WatchdogDeath).
    $errCount = 0; $threwOnce = $false
    # Seconds since the stamp of `polled` last CHANGED, on this thread's Stopwatch (see Get-PollAge in the main script: the same text): a step of the machine's clock is not "nobody polls".
    $pollTrack = @{ Stamp = $null; At = 0.0 }
    function Get-PollAge {
        if (-not [IO.File]::Exists("$dir\polled")) { return 0.0 }
        $s = [long]0; try { $s = [IO.File]::GetLastWriteTimeUtc("$dir\polled").Ticks } catch { }
        $now = $clk.Elapsed.TotalSeconds
        if ($s -ne $pollTrack.Stamp) { $pollTrack.Stamp = $s; $pollTrack.At = $now }
        $now - $pollTrack.At
    }
    function Write-Warn([string]$text) {
        try { $f = New-Object IO.FileStream("$dir\log", 'Append', [Security.AccessControl.FileSystemRights]::AppendData, 'ReadWrite', 4096, 'None'); try { $b = (New-Object Text.UTF8Encoding $false).GetBytes("remote: WARNING: $text`n"); $f.Write($b, 0, $b.Length) } finally { $f.Dispose() } } catch { }
    }
    while ($true) {
        $st = ''; try { $st = (Read-State "$dir\state").Trim() } catch { }
        # (test hook: the thread ends, outside every try below, once the run has this state: 1 = `syncing` (before the command), 2 = `running` (during it))
        if (($hooks.Exit -eq 1 -and $st -eq 'syncing') -or ($hooks.Exit -eq 2 -and $st -eq 'running')) { throw 'test hook: the watchdog thread ends' }
        # (test hook: the thread ends quietly once the command runs: no more heartbeat, no watchdog; what a poller that sees the heartbeat go stale has to bound)
        if ($hooks.StopHeartbeat -and $st -eq 'running') { return }
        try { [IO.File]::WriteAllText($hb, "$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())") } catch { }
        try {
            if ($hooks.Throw -and -not $threwOnce -and $st -eq 'running') { $threwOnce = $true; throw 'test hook: one error inside the watchdog loop' }
            if ($st -eq 'running') {
                $why = ''
                # one reading of the job's CPU per loop serves the usage and the hang rule (-1: the job object does not exist yet, the command has not started)
                $cpuU = [MqJob]::CpuMs()
                if ($cpuU -ge 0) { try { Write-Usage $cpuU } catch { } }
                if (Test-Path "$dir\stop") { $why = 'stop' }
                elseif ((Test-Path "$dir\preempted") -or (Test-Path "$dir\nopoller")) { $why = 'again' }
                else {
                    $t = Get-BusyText $busy
                    if ($t) { [IO.File]::WriteAllText("$dir\preempted", $t); $why = 'busy' }
                }
                if (-not $why) {
                    $age = Get-PollAge
                    if ($age -gt $limit) { [IO.File]::WriteAllText("$dir\nopoller", "$([int]$age)"); $why = 'nopoller' }
                }
                if (-not $why) {
                    $now = $clk.Elapsed.TotalSeconds
                    if ($null -eq $t0) { $t0 = $now }
                    if ((Test-Path "$dir\hung") -or (Test-Path "$dir\limit")) { $why = 'again' }
                    elseif ($runLimit -gt 0 -and ($now - $t0) -ge $runLimit) { [IO.File]::WriteAllText("$dir\limit", "time limit $runLimit s"); $why = 'limit' }
                    elseif ($idleSec -gt 0) {
                        $cpu = $cpuU
                        if ($cpu -ge 0) {
                            [void]$samples.Add(@($now, $cpu))
                            while ($samples.Count -gt 1 -and ($now - $samples[1][0]) -ge $idleSec) { $samples.RemoveAt(0) }
                            $b = $samples[0]
                            if (($now - $b[0]) -ge $idleSec -and ($cpu - $b[1]) -lt $idleMs) {
                                $top = @([MqJob]::Pids() | ForEach-Object {
                                    $pr = Get-Process -Id $_ -ErrorAction SilentlyContinue
                                    if ($pr) { $c = 0.0; try { $c = [double]$pr.CPU } catch { }; [pscustomobject]@{ N = $pr.ProcessName; Id = $pr.Id; C = $c } }
                                } | Sort-Object C -Descending | Select-Object -First 5 | ForEach-Object { '{0} {1} {2:N1} s' -f $_.N, $_.Id, $_.C })
                                if ($top.Count -eq 0) { $top = @('no process left') }
                                [IO.File]::WriteAllText("$dir\hung", "hung: no CPU for $([int]($now - $b[0])) s (tree: $($top -join ', '))"); $why = 'hung'
                            }
                        }
                    }
                }
                if ($why) { [MqJob]::Terminate() }
            } elseif ($st -eq 'syncing') {
                # a git of the sync that hangs: a stop, the busy flag or nobody polling ends the sync job's calls (its process and children). The busy flag and the missing poller
                # leave `preempted` and `nopoller` as in `running` (sticky: the flag may be gone, the poller back, by the time the runner looks); the runner's abort check
                # (Test-Abort, also after a call that failed) reads stop, then these two, and ends the run with that reason, not with the failed git call's.
                $abort = Test-Path "$dir\stop"
                if (-not $abort) {
                    if ((Test-Path "$dir\preempted") -or (Test-Path "$dir\nopoller")) { $abort = $true }
                    else {
                        $t = Get-BusyText $busy
                        if ($t) { [IO.File]::WriteAllText("$dir\preempted", $t); $abort = $true }
                        else { $age = Get-PollAge; if ($age -gt $limit) { [IO.File]::WriteAllText("$dir\nopoller", "$([int]$age)"); $abort = $true } }
                    }
                }
                if ($abort) { [MqJob]::TerminateSync() }
            }
        } catch {
            if ($errCount % 30 -eq 0) { Write-Warn "the watchdog failed (it goes on): $($_.Exception.Message -replace '\s+', ' ')" }
            $errCount++
        }
        Start-Sleep -Seconds 2
    }
}).AddArgument("$RunDir\heartbeat").AddArgument("$root\busy").AddArgument($RunDir).AddArgument($pollLimit).AddArgument([int]$job.limit).AddArgument([int]$job.idleSeconds).AddArgument([double]$job.idleCpuSeconds * 1000).AddArgument($ux).AddArgument($uxLock).AddArgument(@{
    StopHeartbeat = [bool]$job.testStopHeartbeat; Throw = [bool]$job.testWatchdogThrow; Exit = [int]$job.testWatchdogExit; HoldTick = [bool]$job.testHoldTick
})
[void]$ps.BeginInvoke()
# '' while the watchdog thread runs, else why it does not (the error that ended it, or its state): a run that nothing watches (no time limit, no hang rule, no busy flag, no
# stop) must not run on or read as a good result.
function Get-WatchdogDeath {
    $st = $ps.InvocationStateInfo
    if ($st.State -eq 'Running') { return '' }
    if ($st.Reason) { "$($st.Reason.Message)" } else { "state $($st.State)" }
}

# A lock is a folder made atomically with its owner `<pid> <start>` inside. Its owner is "gone" when the pid is dead or now has
# another start time (a reused pid is a stranger). A stale lock is taken over by renaming it away (atomic: only one contender wins),
# never by deleting in place. Every lock this run holds is listed in <RunDir>\held, so -Stop can free them.
$held = @()
function Test-OwnerAlive([string]$text) {
    $p = @("$text".Trim() -split '\s+')
    $id = 0; try { $id = [int]$p[0] } catch { }
    if (-not $id -or -not (Get-Process -Id $id -ErrorAction SilentlyContinue)) { return $false }
    if ($p.Count -lt 2) { return $true }
    $now = Get-StartTicks $id
    $rec = [long]0; try { $rec = [long]$p[1] } catch { }
    $now -le 0 -or (Test-SameStart $now $rec)
}
function Lock-Dir([string]$dir) {
    for ($try = 0; $try -lt 3; $try++) {
        try {
            New-Item -ItemType Directory -Path $dir -ErrorAction Stop | Out-Null
            [IO.File]::WriteAllText("$dir\pid", $me); Add-Content "$RunDir\held" $dir; $script:held += $dir
            return $true
        } catch { }
        $text = ''
        try { $text = ([IO.File]::ReadAllText("$dir\pid")).Trim() } catch { }
        if (-not $text) {
            # the owner made the folder and has not written its pid yet
            $made = (Get-Item $dir -ErrorAction SilentlyContinue)
            # (a negative age, the clock stepped back, is old: a grace that grew with the step would hold the folder for ever)
            if ($made) { $age = ([DateTime]::UtcNow - $made.CreationTimeUtc).TotalSeconds; if ($age -ge 0 -and $age -lt 10) { return $false } }
        } elseif (Test-OwnerAlive $text) { return $false }
        $tomb = "$dir.stale.$PID." + [Guid]::NewGuid().ToString('N').Substring(0, 6)
        try { [IO.Directory]::Move($dir, $tomb) } catch { return $false }     # another contender won the takeover
        $seen = ''; try { $seen = ([IO.File]::ReadAllText("$tomb\pid")).Trim() } catch { }
        if ($seen -ne $text) { try { [IO.Directory]::Move($tomb, $dir) } catch { }; return $false }    # it was replaced by a live lock meanwhile
        Remove-Item -Recurse -Force $tomb -ErrorAction SilentlyContinue
    }
    $false
}
# The flag file `<root>\busy` starts with `now` and its optional `until=<time>` has not passed (the watchdog thread has its own copy).
# Returns its text, or '' when it does not say now.
function Get-BusyNow {
    $t = ''
    try { $t = ([IO.File]::ReadAllText("$root\busy")).Trim() } catch { return '' }
    if ($t -notmatch '^now\b') { return '' }
    if ($t -match 'until=(\S+)') {
        $d = [datetime]::MinValue
        if ([datetime]::TryParse($Matches[1], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$d) -and (Get-Date) -ge $d) { return '' }
    }
    $t
}
# Seconds since somebody polled this run: the agent's `poll` rewrites <RunDir>\polled, and what counts is that its stamp CHANGED; the time since it did is read on this process's own
# Stopwatch (monotonic). A step of the machine's clock (an hour forward by a time sync) leaves the stamp's age unchanged but made every live run read "nobody polls". 0 when there is
# no file. (The watchdog thread keeps a copy of its own: the same text.)
$pollClock = [Diagnostics.Stopwatch]::StartNew(); $pollTrack = @{ Stamp = $null; At = 0.0 }
function Get-PollAge {
    if (-not [IO.File]::Exists("$RunDir\polled")) { return 0.0 }
    $s = [long]0; try { $s = [IO.File]::GetLastWriteTimeUtc("$RunDir\polled").Ticks } catch { }
    $now = $pollClock.Elapsed.TotalSeconds
    if ($s -ne $pollTrack.Stamp) { $pollTrack.Stamp = $s; $pollTrack.At = $now }
    $now - $pollTrack.At
}
[void](Get-PollAge)      # the first reading is the runner's start (the stamp it wrote itself): the age counts from here, not from the first time somebody asks
function Test-StopByHand { ((Get-Content -Raw -LiteralPath "$RunDir\stop" -ErrorAction SilentlyContinue) -replace '\s', '') -eq 'hand' }
function Test-Abort {
    if (Test-Path "$RunDir\stop") { if (Test-StopByHand) { throw 'stopped by hand: -Stop' } else { throw 'stopped by -Stop' } }
    # what the watchdog wrote (also while the sync's call hung): the flag may be gone and the poller back by now, the reason stays
    if (Test-Path "$RunDir\preempted") { throw "preempted: the busy flag says '$("$(Get-Content -Raw -LiteralPath "$RunDir\preempted" -ErrorAction SilentlyContinue)".Trim())'" }
    if (Test-Path "$RunDir\nopoller") { throw "no poller for $("$(Get-Content -Raw -LiteralPath "$RunDir\nopoller" -ErrorAction SilentlyContinue)".Trim()) s (nobody follows this run)" }
    $bn = Get-BusyNow
    if ($bn) { throw "preempted: the busy flag says '$bn'" }
    $age = Get-PollAge
    if ($age -gt $pollLimit) { throw "no poller for $([int]$age) s (nobody follows this run)" }
}
# One CIM query of the process list, bounded: it runs in a runspace of its own, with the cmdlet's own 20 s operation timeout, and is waited for 25 s at most (a WMI service that hangs
# held the run in `running` for ever, before the exit file). Returns the objects, or $null when the query failed or did not answer; one that did not answer is not asked again in this run
# ($script:cimHung: another 25 s per query would add up). The caller logs and goes on. (`testCimHang`, test hook: the query sleeps that many seconds first.)
$script:cimHung = $false
function Get-CimBounded([string]$class, [string]$filter = '') {
    if ($script:cimHung) { return $null }
    $q = [powershell]::Create()
    try {
        [void]$q.AddScript({
            param($c, $f, $hang)
            if ($hang) { Start-Sleep -Seconds $hang }
            if ($f) { @(Get-CimInstance $c -Filter $f -OperationTimeoutSec 20 -ErrorAction Stop) } else { @(Get-CimInstance $c -OperationTimeoutSec 20 -ErrorAction Stop) }
        }).AddArgument($class).AddArgument($filter).AddArgument([int]$job.testCimHang)
        $h = $q.BeginInvoke()
        if (-not $h.AsyncWaitHandle.WaitOne(25000)) {
            $script:cimHung = $true
            Log "the process list (CIM, $class) did not answer in 25 s: not asked again in this run"
            return $null      # (the runspace is left to its own end: disposing it would wait for the hang)
        }
        $r = @($q.EndInvoke($h))
        if ($q.HadErrors) { Log "the process list (CIM, $class) failed: $((@($q.Streams.Error | ForEach-Object { $_.Exception.Message }) -join '; ') -replace '\s+', ' ')"; $q.Dispose(); return $null }
        $q.Dispose()
        return ,$r
    } catch { Log "the process list (CIM, $class) failed: $($_.Exception.Message -replace '\s+', ' ')"; return $null }
}
function Stop-Leftovers {
    # Processes whose image lies under this worktree (test binaries of an earlier run), never this runner. One is ended only when its pid still is the process that was listed (the same
    # start time); they are waited for 5 s in all, and what stays is logged.
    $prefix = $wt.TrimEnd('\') + '\'
    $all = Get-CimBounded 'Win32_Process'
    if ($null -eq $all) { $all = Get-CimBounded 'Win32_Process' }      # a query that failed is asked once more (one that hung is not: Get-CimBounded)
    if ($null -eq $all) { Log 'leftover processes under the worktree were not looked for (no process list)'; return }
    $live = @{}
    foreach ($g in @(Get-Process)) { $live[[int]$g.Id] = $g }
    $ended = @()
    foreach ($p in $all) {
        $proc = $live[[int]$p.ProcessId]
        if ($p.ProcessId -eq $PID -or -not $proc) { continue }
        $path = "$($p.ExecutablePath)"
        if (-not $path) { $path = "$($proc.Path)" }      # (the list gives no path for some processes)
        if (-not $path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
        try {
            [void]$proc.Handle      # (holds this very process: its pid cannot become another one's while the handle is open)
            $born = $proc.StartTime
            if (-not $born -or -not $p.CreationDate) { Log "leftover pid $($p.ProcessId) $path was not stopped: its start time cannot be read"; continue }
            if ([Math]::Abs(($born - $p.CreationDate).TotalSeconds) -gt 1) { continue }      # another process has the pid now
            Log "stopping leftover pid $($p.ProcessId) $path"
            $proc.Kill()
            $ended += @{ Proc = $proc; Path = $path }
        } catch { Log "leftover pid $($p.ProcessId) $path was not stopped: $($_.Exception.Message -replace '\s+', ' ')" }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    foreach ($e in $ended) { if (-not $e.Proc.WaitForExit([Math]::Max(0, 5000 - [int]$sw.ElapsedMilliseconds))) { Log "leftover pid $($e.Proc.Id) $($e.Path) was not stopped: still there after 5 s" } }
}
# The owner marker: prune deletes a folder only when it carries this repository's marker, this clone of it (the controller's common git dir) and this very folder name (a hand copy
# keeps another one), and the controller's worktree is gone.
function Write-Owner { [IO.File]::WriteAllText("$wt\.$prefix-owner", "repo=$($job.repoId)`npath=$($job.ownerPath)`nclone=$($job.clonePath)`nname=$(Split-Path $wt -Leaf)`ncontroller=$($job.controller)`n") }
# One of the sync's calls (git, and the test hook's child), run inside the runner's sync job object (MqJob.RunSync): a call that hangs, and every child of it, ends when
# this runner is ended by pid (the poller's sync bound, `stop`); none is left holding `index.lock`. Output goes to the log; returns the exit code.
function Invoke-Logged([string]$exe, [string[]]$a) {
    Test-Abort
    $app = Get-Command $exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $app) { throw "cannot run ${exe}: not found" }
    $c = [MqJob]::RunSync($app.Source, $a, [IO.Directory]::GetCurrentDirectory(), $log.BaseStream, 5000)
    # a call that failed may have been ended by the watchdog (stop, busy flag, no poller): the run then says that reason, not the call's ("git fetch failed")
    if ($c -ne 0) { Test-Abort }
    $c
}
# The same for a call whose stdout the runner reads (git ls-files, rev-parse): in the sync job too, so a hang of it is ended by the stop. Returns the stdout text ('' when the call
# fails: its stderr is in the log).
function Invoke-Captured([string]$exe, [string[]]$a) {
    Test-Abort
    $app = Get-Command $exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $app) { throw "cannot run ${exe}: not found" }
    $ms = New-Object IO.MemoryStream
    $c = [MqJob]::RunSyncCapture($app.Source, $a, [IO.Directory]::GetCurrentDirectory(), $log.BaseStream, $ms, 5000)
    if ($c -ne 0) { Test-Abort; return '' }      # (as in Invoke-Logged)
    (New-Object Text.UTF8Encoding $false).GetString($ms.ToArray())
}
# An `index.lock` that a killed git left behind (the worktree is ours alone: its lock is held, so no other run of it exists) fails every later sync of it. It goes only when nothing
# says a live git may hold it. A git that started after the lock was last written cannot (it did not create it), so it does not count. Of the others, the runner's own git calls always pass
# `-C <absolute path>`, so a live git.exe that (1) names the folder, (2) has no `-C` at all (its working folder is then unknown: `git commit` waiting in its editor holds the lock and
# names nothing), (3) has a relative `-C`, or (4) has a command line that cannot be read keeps the lock (logged with its pid): the sync then fails as infrastructure and the job is
# retried. The same when the process list cannot be read. git's daemons (fsmonitor, credential cache) never hold it. $dir is absolute.
function Test-GitMayHoldLock([string]$dir, [string]$commandLine) {
    if (-not "$commandLine".Trim()) { return 'its command line cannot be read' }
    if ($commandLine -match '^\s*("[^"]*"|[^\s"]+)(\s+(-[Cc]\s+([^\s"]|"[^"]*")+|--([^\s"]|"[^"]*")+))*\s+(fsmonitor--daemon|credential-cache--daemon)(\s|$)') { return '' }
    # (the folder's name ends there: `...\wt\k` is not named by a git working in the per-run folder `...\wt\k@1`)
    if ([regex]::IsMatch($commandLine, [regex]::Escape($dir) + '(?=[\\/"''\s]|$)', [Text.RegularExpressions.RegexOptions]::IgnoreCase)) { return 'it names this folder' }
    $cs = @([regex]::Matches($commandLine, '(?:^|\s)-C\s+(?:"([^"]*)"|(\S+))'))
    if (-not $cs.Count) { return 'it has no -C (its working folder is not known)' }
    foreach ($c in $cs) { $p = if ($c.Groups[1].Success) { $c.Groups[1].Value } else { $c.Groups[2].Value }; if ($p -notmatch '^([A-Za-z]:[\\/]|\\\\)') { return "it has a relative -C ($p)" } }
    ''
}
function Remove-StaleIndexLock([string]$dir) {
    $lock = Join-Path $dir '.git\index.lock'
    if (-not [IO.File]::Exists($lock)) { return }
    try {
        # the write time, not the creation time (NTFS name tunnelling gives a new file an old one), and read before the process list
        $written = [IO.File]::GetLastWriteTimeUtc($lock)
        # shortcut: wall clock times. A clock set back is seen only when the lock or a git's start is dated in the future (the lock then stays), not when it was set back by less than the
        # time gone since; a share is stamped by the server's clock, so there no time counts
        $byTime = -not $dir.StartsWith('\\')
        if ($byTime -and $written -gt [DateTime]::UtcNow.AddSeconds(2)) { Log "index.lock in $dir stays: it is dated in the future (the clock was set back)"; return }
        $gits = Get-CimBounded 'Win32_Process' "Name='git.exe'"
        if ($null -eq $gits) { Log "index.lock in $dir stays: the process list cannot be read (no way to tell whether a live git holds it)"; return }
        foreach ($g in $gits) {
            $born = $g.CreationDate      # local time; in the repeated hour at the end of summer time it names two instants, and does not count
            if ($byTime -and $born -is [datetime] -and -not [TimeZoneInfo]::Local.IsAmbiguousTime($born)) {
                if ($born.ToUniversalTime() -gt [DateTime]::UtcNow.AddSeconds(2)) { Log "index.lock in $dir stays: git pid $($g.ProcessId) is dated in the future (the clock was set back)"; return }
                if ($born.ToUniversalTime() -gt $written.AddSeconds(2)) { continue }
            }
            $why = Test-GitMayHoldLock $dir "$($g.CommandLine)"
            if ($why) { Log "index.lock in $dir stays: git pid $($g.ProcessId): $why"; return }
        }
        if ([IO.File]::GetLastWriteTimeUtc($lock) -ne $written) { Log "index.lock in $dir stays: it changed while the processes were looked at"; return }
        [IO.File]::Delete($lock); Log "removed a stale $lock (no live git holds it)"
    } catch { Log "index.lock in $dir not removed: $($_.Exception.Message)" }
}
# Submodules (docs/transport/sync.md, "Submodules"): the controller pushed each initialised submodule's sync commit to this machine's repo.git as
# refs/heads/wipsub-run/<run id>/<key of the submodule's path> (refs of this run alone), and the checked-out tree names that commit as the gitlink. Nothing here reads the
# submodule's URL or the network: each one is a repository of its own in its folder whose origin is repo.git. A gitlink whose commit was not pushed
# (a submodule the controller had not initialised) stays an empty folder; a pushed one that cannot be fetched or checked out fails the run (infrastructure).
# The key is the first 8 bytes of the SHA-1 of the path from the worktree's top, with forward slashes (the controller computes the same).
function Get-SubKey([string]$rel) { (([Security.Cryptography.SHA1]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($rel)) | Select-Object -First 8 | ForEach-Object { '{0:x2}' -f $_ }) -join '') }
# The job file's `subs` (key -> sha) lists the submodules the controller pushed for this run: a listed one whose ref is missing or holds another commit, or whose checkout is not at the
# gitlink, ends the run as infrastructure (a ref is only a name: it may have been overwritten). A gitlink the job does not list keeps "not synced" (an older controller lists none).
$subsListed = @{}
if ($job.subs) { foreach ($sp in $job.subs.PSObject.Properties) { $subsListed["$($sp.Name)"] = "$($sp.Value)".Trim().ToLowerInvariant() } }
# The negotiation refs (docs/transport/sync.md, "The negotiation refs"): per worktree, in repo.git `refs/mq-base/<key of the worktree>` (and `<key>-<key of the submodule>`), in each folder
# `refs/mq/base`: the commit of the last verified checkout. They are never checked out by name: only what the next push and fetch say they already have, so a run sends the new objects,
# not the whole history. A hint: the HEAD check stays the guard. A failure here never fails the run.
# A lock file an hour old or more (a killed `update-ref` left it: no live git holds a ref lock that long) is removed first, or the ref stays where it is for ever. Both calls trigger the
# repository's `reference-transaction` hook, so each is ended with what it started after 20 s (MqJob.RunSyncLimited); the first one that is ended stops the rest of this run's updates.
$script:baseRefsHung = $false
function Remove-OldRefLock([string]$lock) {
    try {
        if ([IO.File]::Exists($lock) -and ([DateTime]::UtcNow - [IO.File]::GetLastWriteTimeUtc($lock)).TotalHours -ge 1) { [IO.File]::Delete($lock); Log "removed a stale $lock (older than 1 h)" }
    } catch { Log "$lock not removed: $($_.Exception.Message)" }
}
function Set-BaseRefs([string]$dir, [string]$sha, [string]$repoRefName) {
    if ($script:baseRefsHung) { return }
    Remove-OldRefLock "$dir\.git\refs\mq\base.lock"
    Remove-OldRefLock "$repo\refs\mq-base\$repoRefName.lock"
    $app = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $app) { return }
    foreach ($a in @(@('-C', $dir, 'update-ref', 'refs/mq/base', $sha), @('--git-dir', $repo, 'update-ref', "refs/mq-base/$repoRefName", $sha))) {
        Test-Abort
        if ([MqJob]::RunSyncLimited($app.Source, $a, [IO.Directory]::GetCurrentDirectory(), $log.BaseStream, 5000, 20000) -eq 124) {
            $script:baseRefsHung = $true
            Log 'updating the base refs did not end in 20 s: ended, the refs stay as they were (the next run sends more)'
            return
        }
    }
}
# A per-run folder is reused by the next run that takes its number: what the last run left untracked (or ignored) is not in the commit this run was given. The owner marker stays.
function Clear-Leftovers([string]$dir) {
    [void](Invoke-Logged git @('-C', $dir, 'clean', '-q', '-ffdx', '-e', ".$prefix-owner"))
}
# A run with Git LFS files (`lfs` in the job file): the controller put their objects into repo.git's store. The folder's git is told to smudge (also on a worker
# where `git lfs install` never ran: no pointer file is left in silence) and to take the objects from repo.git, whatever a committed .lfsconfig names.
function Set-LfsFolder([string]$dir) {
    if (-not $job.lfs) { return }
    if ((Invoke-Logged git @('-C', $dir, 'lfs', 'install', '--local', '--skip-repo')) -ne 0) { throw 'git lfs install failed' }
    [void](Invoke-Logged git @('-C', $dir, 'config', 'lfs.url', ([Uri]"$root\repo.git").AbsoluteUri))
}
function Sync-Submodules([string]$dir, [string]$relPrefix) {
    $listed = Invoke-Captured git @('-c', 'core.quotepath=false', '-C', $dir, 'ls-files', '-s', '-z')
    foreach ($entry in ($listed -split "`0" | Where-Object { $_ })) {
        if (-not ($entry -cmatch '^160000 ([0-9a-f]{40}) \d\t(.+)$')) { continue }
        $want = $Matches[1]; $path = $Matches[2]
        $full = "$relPrefix$path"
        $key = Get-SubKey $full
        $subRef = "wipsub-run/$($job.runId)/$key"
        $have = (Invoke-Captured git @('--git-dir', $repo, 'rev-parse', '--verify', '-q', "refs/heads/$subRef")).Trim()
        if ($subsListed.ContainsKey($key)) {
            if ($have -ne $want -or $subsListed[$key] -ne $want) { throw "submodule ${full}: its ref holds '$have', the job was given '$($subsListed[$key])', the tree names '$want'; the run is not given what it was sent" }
        } elseif ($have -ne $want) { Log "submodule $full not synced (the controller sent no commit for it); its folder stays empty"; continue }
        $sd = Join-Path $dir $path.Replace('/', '\')
        if (-not (Test-Path "$sd\.git")) { New-Item -ItemType Directory -Force $sd | Out-Null; [void](Invoke-Logged git @('-C', $sd, 'init', '-q')); [void](Invoke-Logged git @('-C', $sd, 'remote', 'add', 'origin', $repo)) }
        Remove-StaleIndexLock $sd
        [void](Invoke-Logged git @('-C', $sd, 'config', 'core.autocrlf', $job.autocrlf))
        Set-LfsFolder $sd
        if ((Invoke-Logged git @('-C', $sd, 'fetch', '-q', '--no-recurse-submodules', 'origin', "+refs/heads/${subRef}:refs/remotes/origin/$subRef")) -ne 0) { throw "git fetch of submodule $full failed" }
        if ((Invoke-Logged git @('-C', $sd, 'checkout', '-q', '-f', '--detach', "refs/remotes/origin/$subRef")) -ne 0) { throw "git checkout of submodule $full failed" }
        $subHead = (Invoke-Captured git @('-C', $sd, 'rev-parse', 'HEAD')).Trim().ToLowerInvariant()
        if ($subHead -ne $want) { throw "submodule ${full}: the checkout is at '$subHead', not at the commit the tree names ('$want')" }
        if ($perRun) { Clear-Leftovers $sd }
        Set-BaseRefs $sd $want "$(Get-SubKey $job.worktree)-$key"
        [void](Invoke-Logged git @('-C', $sd, 'update-ref', '-d', "refs/remotes/origin/$subRef"))
        Log "submodule $full at $($want.Substring(0, 10))"
        Sync-Submodules $sd "$full/"
    }
}

# The run's own refs in repo.git (the worktree's commit and each submodule's) are deleted once the checkout has read them, and again on every way out: a run that dies leaves
# them to the agent's prune. Bounded: each git call is ended after 20 s with what it started (a hook), and the first one that is ended stops the rest. The calls run in the sync's job
# object (KILL_ON_JOB_CLOSE): a runner killed meanwhile takes them with it. A stale `packed-refs.lock` (an hour old or more: a killed `update-ref` left it, no live git holds one that
# long) goes first, or no delete of a packed ref ever works again. A failure here never fails the run.
function Remove-RunRefs {
    try {
        $git = Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1
        $gd = "$root\repo.git"
        if (-not (Test-Path "$gd\HEAD")) { return }
        Remove-OldRefLock "$gd\packed-refs.lock"
        foreach ($sub in 'wip-run', 'wipsub-run') {
            foreach ($f in @(Get-ChildItem "$gd\refs\heads\$sub" -Recurse -Force -File -Filter '*.lock' -ErrorAction SilentlyContinue)) { Remove-OldRefLock $f.FullName }
        }
        $cwd = [IO.Directory]::GetCurrentDirectory()
        $ms = New-Object IO.MemoryStream
        $c = [MqJob]::RunSyncCaptureLimited($git.Source, [string[]]@('--git-dir', $gd, 'for-each-ref', '--format=%(refname)', "refs/heads/wip-run/$($job.runId)", "refs/heads/wipsub-run/$($job.runId)"), $cwd, $log.BaseStream, $ms, 5000, 20000)
        if ($c -ne 0) { if ($c -eq 124) { Log "listing the run's refs did not end in 20 s: ended (the agent's prune deletes them)" }; return }
        foreach ($n in @((New-Object Text.UTF8Encoding $false).GetString($ms.ToArray()) -split "`r?`n" | Where-Object { $_ })) {
            if ([MqJob]::RunSyncLimited($git.Source, [string[]]@('--git-dir', $gd, 'update-ref', '-d', $n), $cwd, $log.BaseStream, 5000, 20000) -eq 124) {
                Log "deleting the run's refs did not end in 20 s: ended (the agent's prune deletes them)"; return
            }
        }
    } catch { }
}

$code = 3
try {
    Log "run $($job.runId) on $env:COMPUTERNAME, worktree $($job.worktree)"
    New-Item -ItemType Directory -Force "$root\lock", "$root\slot" | Out-Null
    if (-not $perRun) {
        # One run per worktree at a time: the runs of a worktree share its one folder (its build output, kept between runs).
        Set-State 'waiting-worktree'
        $t0 = [Diagnostics.Stopwatch]::StartNew()
        while (-not (Lock-Dir "$root\lock\$($job.worktree)")) {
            Test-Abort
            if ($t0.Elapsed.TotalSeconds -gt 600) { throw 'the worktree is busy with another run for 10 minutes' }
            Start-Sleep -Seconds 2
        }
    }
    Set-State 'waiting-slot'
    $slot = 0; $told = $false; $t0 = [Diagnostics.Stopwatch]::StartNew()
    while (-not $slot) {
        for ($i = 1; $i -le [int]$job.slots -and -not $slot; $i++) { if (Lock-Dir "$root\slot\$i") { $slot = $i } }
        if (-not $slot) {
            Test-Abort
            if ($t0.Elapsed.TotalSeconds -gt $slotLimit) { throw "no free slot for $slotLimit s (of $($job.slots)); the machine is busy with other runs" }
            if (-not $told) { Log "waiting for a free slot (of $($job.slots))"; $told = $true }
            Start-Sleep -Seconds 2
        }
    }
    if ($perRun) {
        # A folder of this run's own: the lowest n whose lock is free (a run that ended frees its n, so the number of folders stays at the most runs that were ever side by side).
        # Every run holds a slot, so at most `slots` run at once: the few more tried leave room for the agent's prune, which takes a folder's lock for an instant.
        $t0 = [Diagnostics.Stopwatch]::StartNew(); $folder = ''
        while (-not $folder) {
            for ($n = 1; $n -le ([int]$job.slots + 8) -and -not $folder; $n++) { if (Lock-Dir "$root\lock\$($job.worktree)@$n") { $folder = "$($job.worktree)@$n" } }
            if (-not $folder) {
                Test-Abort
                if ($t0.Elapsed.TotalSeconds -gt 600) { throw 'no per-run folder of this worktree was free for 10 minutes' }
                Start-Sleep -Seconds 2
            }
        }
        $wt = "$root\wt\$folder"
        Log "per-run folder $folder"
    }
    Set-State 'syncing'
    if ($job.testDelayInSyncMs) { Start-Sleep -Milliseconds ([int]$job.testDelayInSyncMs) }      # test hook: a sync that hangs (git fetch, checkout, the process list)
    # test hook: the run is pushed and started but fetches nothing until `sync-go` exists in its run folder (60 s at most): what the controller or another run does to the refs meanwhile
    if ($job.testHoldSync) { for ($i = 0; $i -lt 600 -and -not [IO.File]::Exists("$RunDir\sync-go"); $i++) { Test-Abort; Start-Sleep -Milliseconds 100 } }
    if ([int]$job.testWatchdogExit -eq 1) { for ($i = 0; $i -lt 300 -and -not (Get-WatchdogDeath); $i++) { Start-Sleep -Milliseconds 100 } }      # test hook: go on once the thread has ended
    # test hook: a child that hangs during the sync, as a hung git would (a ping of the given packet size, 300 echoes), run like the sync's own calls; a -Stop by pid must take it down
    if ($job.testSyncChild) { [void](Invoke-Logged ping @('-n', '300', '-l', "$($job.testSyncChild)", '127.0.0.1')) }
    # test hook: the same through the call that reads the child's stdout (Invoke-Captured: ls-files, rev-parse), which must be in the sync job too
    if ($job.testSyncCaptureChild) { [void](Invoke-Captured ping @('-n', '300', '-l', "$($job.testSyncCaptureChild)", '127.0.0.1')) }
    Stop-Leftovers
    $repo = "$root\repo.git"; $ref = $job.ref
    if (-not (Test-Path "$wt\.git")) { New-Item -ItemType Directory -Force $wt | Out-Null; [void](Invoke-Logged git @('-C', $wt, 'init', '-q')); [void](Invoke-Logged git @('-C', $wt, 'remote', 'add', 'origin', $repo)) }
    Write-Owner      # before the fetch: a sync that fails leaves a folder prune knows
    Remove-StaleIndexLock $wt
    [void](Invoke-Logged git @('-C', $wt, 'config', 'core.autocrlf', $job.autocrlf))
    Set-LfsFolder $wt
    if ((Invoke-Logged git @('-C', $wt, 'fetch', '-q', '--no-recurse-submodules', 'origin', "+refs/heads/${ref}:refs/remotes/origin/$ref")) -ne 0) { throw 'git fetch failed' }
    if ((Invoke-Logged git @('-C', $wt, 'checkout', '-q', '-f', '--detach', "refs/remotes/origin/$ref")) -ne 0) { throw 'git checkout failed' }
    Write-Owner      # again: a tracked copy of a marker (from a run inside a remote worktree) must not stay over it
    # The run tests exactly the commit it was given: what the ref held at the fetch must be it (a ref is only a name; the controller's push may have been overwritten or the
    # ref is not this run's). Infrastructure, with the two shas: the job moves on.
    $head = (Invoke-Captured git @('-C', $wt, 'rev-parse', 'HEAD')).Trim().ToLowerInvariant()
    if ($head -ne "$($job.commit)".Trim().ToLowerInvariant()) { throw "the checkout is at '$head', not at the commit this run was given ('$($job.commit)'; ref $ref)" }
    if ($perRun) { Clear-Leftovers $wt }
    # the checkout is verified: the commit becomes the negotiation base of the next push and fetch (kept in repo.git and in the folder), the run's own tracking ref goes
    Set-BaseRefs $wt $head (Get-SubKey $job.worktree)
    [void](Invoke-Logged git @('-C', $wt, 'update-ref', '-d', "refs/remotes/origin/$ref"))
    Sync-Submodules $wt ''
    Remove-RunRefs
    [MqJob]::EndSync()      # the sync is over: nothing of it stays in its job (a detached git gc, a child that left its parent)
    Test-Abort
    # A watchdog that is gone bounds nothing (no limit, no hang rule, no busy flag, no stop): the command does not start. Infrastructure (exit 3): the job moves to another machine.
    $gone = Get-WatchdogDeath
    if ($gone) { throw "the watchdog thread stopped before the command started: $gone" }
    Set-State 'running'
    Set-Location $wt
    # The command's variables, all in the job file's `env`: the machine's `Env`, then the queue's thread grant (`mq remote -Threads`, capped by the machine's own
    # caps), then the job's own pairs (`mq remote -Env`), later ones winning; the command and everything it starts inherit them.
    if ($job.env) { foreach ($p in $job.env.PSObject.Properties) { [Environment]::SetEnvironmentVariable($p.Name, "$($p.Value)", 'Process') } }
    # The command knows it runs under a remote runner (the self test refuses to run anywhere else without -Local). Set AFTER the Env: the runner's own name never loses to a job file's.
    $env:MQ_REMOTE_RUN = "$($job.runId)"
    $cmd = @($job.command)
    $cpu0 = [Math]::Max(0, [MqJob]::CpuMs())      # the job object is made by Run: before it there is none (-1), and the count starts at 0
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $threw = $false
    try {
        if ($job.testDelayBeforeRunMs) { Start-Sleep -Milliseconds ([int]$job.testDelayBeforeRunMs) }      # test hooks
        if ($job.testDelayAfterStartMs) { [MqJob]::TestDelayAfterStartMs = [int]$job.testDelayAfterStartMs }
        if ($job.testJobCreateFail) { [MqJob]::TestFailCreate = $true }
        if ($job.testForceSuspended) { [MqJob]::TestForceSuspended = $true }
        # a command that starts a tool `mq tool` installed renews it (its record's write time is its last use: docs/clean.md); a first word that is no file name throws here: exit 127
        $prog = "bin=$([IO.Path]::GetFileNameWithoutExtension("$($cmd[0])"))"
        foreach ($f in @(Get-ChildItem -LiteralPath "$root\tools" -File -ErrorAction SilentlyContinue)) { try { if (@(Get-Content -LiteralPath $f.FullName) -contains $prog) { $f.LastWriteTimeUtc = [DateTime]::UtcNow } } catch { } }
        $app = Get-Command $cmd[0] -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $app) { throw [ComponentModel.Win32Exception]::new(2) }
        $code = [MqJob]::Run($app.Source, [string[]]@($cmd | Select-Object -Skip 1), $wt, $log.BaseStream, 5000)
    } catch {
        $threw = $true
        $ex = $_.Exception; while ($ex.InnerException) { $ex = $ex.InnerException }
        if ($ex.GetType().Name -eq 'MqJobException') {
            # the job object is this machine's, not the command's: the whole job moves on
            $log.WriteLine("remote: the job object could not be used: $($ex.Message)"); Set-Infra "the job object could not be used: $($ex.Message)"; $code = 3
        } else {
            $log.WriteLine("remote: cannot run $($cmd[0]): $($ex.Message)"); $code = 127     # 127 = the command could not be found or started
        }
    }
    Log ("command took {0:N1} s, exit {1}" -f $sw.Elapsed.TotalSeconds, $code)
    # The usage file's final line (before the exit file: whoever sees the exit finds it): `final=1`, the exact CPU seconds of every process that was in the job
    # (the job holds only this command's tree, so the count starts at 0), the average cores over the command's own run time, and the sampler's last figures.
    # A run whose command never started (no job object) has none.
    try {
        $cpuEnd = [MqJob]::CpuMs()
        if ($cpuEnd -ge 0) {
            $inv = [Globalization.CultureInfo]::InvariantCulture
            $cpuSec = [Math]::Max(0, $cpuEnd - $cpu0) / 1000.0; $runSec = $sw.Elapsed.TotalSeconds
            $avg = if ($runSec -gt 0) { $cpuSec / $runSec } else { 0.0 }
            [Threading.Monitor]::Enter($uxLock)
            try {
                $ux.Final = $true
                $line = 'v=1 final=1 run_sec={0} mem_mb={1} mem_max60_mb={2} peak_mb={3} cores30={4} peak_cores={5} cpu_sec={6} avg_cores={7}' -f [int][Math]::Round($runSec), $ux.Mem, [Math]::Max([long]$ux.Max, [long]$ux.Mem), [MqJob]::PeakMb(), ([double]$ux.C30).ToString('0.00', $inv), [Math]::Max([double]$ux.PeakCores, $avg).ToString('0.00', $inv), $cpuSec.ToString('0.00', $inv), $avg.ToString('0.00', $inv)
                [IO.File]::WriteAllText("$RunDir\usage.tmp", $line)
                # (test hook: the line is whole in usage.tmp and the swap waits for `usage-go`, 60 s at most: a probe that reads `usage` now must not stop the swap)
                if ($job.testHoldFinalUsage) { [IO.File]::WriteAllText("$RunDir\usage-hold", 'hold'); for ($i = 0; $i -lt 600 -and -not [IO.File]::Exists("$RunDir\usage-go"); $i++) { Start-Sleep -Milliseconds 100 } }
                # This is the line that must stay: a reader that has the file open (a probe, the agent's poll) can refuse the swap for an instant, so it is tried 5 times, 50 ms apart.
                $simFails = [int]$job.testUsageReplaceFails      # (test hook: this many tries fail as if a reader held the file)
                for ($try = 0; ; $try++) {
                    try {
                        if ($simFails -gt 0) { $simFails--; throw (New-Object IO.IOException 'test hook: usage is in use') }
                        if (Test-Path "$RunDir\usage") { [IO.File]::Replace("$RunDir\usage.tmp", "$RunDir\usage", [NullString]::Value) } else { [IO.File]::Move("$RunDir\usage.tmp", "$RunDir\usage") }
                        break
                    } catch { if ($try -ge 4) { throw }; Start-Sleep -Milliseconds 50 }
                }
            } finally { [Threading.Monitor]::Exit($uxLock) }
        }
    } catch { }
    # The peak memory of the command's job object, in MB, for the journal (before the exit file: whoever sees the exit finds it). A run whose
    # command never started has no peak: no file.
    try { $pk = [MqJob]::PeakMb(); if ($pk -gt 0) { [IO.File]::WriteAllText("$RunDir\peak", "$pk") } } catch { }
    if ($job.testDelayAfterRunMs) { Start-Sleep -Milliseconds ([int]$job.testDelayAfterRunMs) }      # test hook
    # A hand stop always gives 130 (as macOS' on_stop), even after the command ended on its own. A stop that is not by hand and comes after the
    # command ended on its own does not turn its result into 3: only one in force before the end counts (MqJob.Run records it); when the start
    # itself failed the files decide, as before.
    if ((Test-Path "$RunDir\stop") -and (Test-StopByHand)) {
        # a hand stop comes first (as in Test-Abort): a `-Stop` that came with the busy flag is a hand stop (130, never run again), not a preemption (3, retried)
        Log 'stopped by hand (-Stop)'; Set-Infra 'stopped by hand: -Stop'; $code = 130      # not infrastructure: never retried
    } elseif (-not ($threw -or [MqJob]::KilledWhileRunning)) {
        # the command ended on its own, but not necessarily watched: a watchdog thread that ended meanwhile means no limit, hang rule or stop was in force for some of the run.
        # The result is not trusted: infrastructure (exit 3), loudly, the job runs again where something watches it.
        $gone = Get-WatchdogDeath
        if ($gone) { Log "the watchdog thread stopped while the command ran ($gone): its result is not trusted"; Set-Infra "the watchdog thread stopped: $gone"; $code = 3 }
    } elseif ((Test-Path "$RunDir\hung") -or (Test-Path "$RunDir\limit")) {
        # the run's own watchdog ended it: a failed job (exit 124, never retried), not infrastructure; the reason is the one the journal and the poller print.
        # It comes before a stop that is not by hand: a job that hit its limit never runs again, whatever stop landed after the watchdog wrote its file.
        $why = (Get-Content -Raw "$(if (Test-Path "$RunDir\hung") { "$RunDir\hung" } else { "$RunDir\limit" })").Trim()
        Log "stopped: $why"; Set-Infra $why; $code = 124
    } elseif (Test-Path "$RunDir\stop") {
        Log 'stopped by -Stop'; Set-Infra 'stopped by -Stop'; $code = 3
    } elseif (Test-Path "$RunDir\preempted") {
        $why = "the busy flag says '$((Get-Content -Raw "$RunDir\preempted").Trim())'"
        Log "stopped: $why; the job moves to another machine"; Set-Infra "preempted: $why"; $code = 3
    }
    elseif (Test-Path "$RunDir\nopoller") {
        $why = "no poller for $((Get-Content -Raw "$RunDir\nopoller").Trim()) s (nobody follows this run)"
        Log "stopped: $why"; Set-Infra $why; $code = 3
    }
    Write-Result $code
    if ($job.testHoldAfterResultMs) { Start-Sleep -Milliseconds ([int]$job.testHoldAfterResultMs) }      # test hook: the runner stays busy after its result (as Stop-Leftovers or Remove-RunRefs can)
    Stop-Leftovers
} catch {
    $m = $_.Exception.Message
    if ($m -like 'preempted:*') { Log "stopped: $m; the job moves to another machine"; Set-Infra $m; $code = 3 }
    elseif ($m -like 'stopped by hand*') { Log $m; Set-Infra $m; $code = 130 }
    elseif ($m -like 'no poller for*') { Log "stopped: $m"; Set-Infra $m; $code = 3 }
    else { Log "runner error: $m"; Set-Infra "runner error: $m"; $code = 3 }
    Write-Result $code
} finally {
    # (`ending`: the watchdog's sync branch must not end the ref deletion's calls with TerminateSync: they are the run's way out, bounded by their own 20 s)
    try { Set-State 'ending' } catch { }
    Remove-RunRefs
    foreach ($d in $held) { if ((Get-Content "$d\pid" -ErrorAction SilentlyContinue) -eq $me) { Remove-Item -Recurse -Force $d -ErrorAction SilentlyContinue } }
}
# a hand stop that landed after the result was written (Stop-Leftovers and Remove-RunRefs take up to a minute) is 130, as on macOS (on_stop): the result is rewritten, the exit follows it
if ($code -ne 130 -and (Test-Path "$RunDir\stop") -and (Test-StopByHand)) { Log 'stopped by hand (-Stop)'; Set-Infra 'stopped by hand: -Stop'; $code = 130; Write-Result $code }
Write-Done $code
try { $log.Dispose() } catch { }
try { $ps.Stop(); $rs.Dispose() } catch { }
if ($script:cimHung) { [Environment]::Exit($code) }      # a process-list query that never answered still runs in its runspace: the process ends whatever it does
exit $code
