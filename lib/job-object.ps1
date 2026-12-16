# The job object `mq job` holds (docs/scheduler.md, "Limits of a run"): one Windows job object with KILL_ON_JOB_CLOSE, made on first use. The processes `mq job` starts
# (the dispatcher's wrapper, the `mq remote` of an attempt) are put in it, so
#   - when `mq job` dies, however it dies (a taskkill, a closed console, a crash), the OS closes the handle and ends every process in it: a command it started never outlives it;
#   - the CPU the processes of the run used is one number (CpuMs), which the hang rule of a dispatcher run reads;
#   - ending a run's whole tree is one call (Stop-JobHoldProcesses), also a grandchild that left its parent; it closes the job's handle, and the next start makes a fresh job (a
#     job that was just terminated can refuse an assignment, error 5, for about 100 ms: Start-JobHoldProcess also retries that error, 40 x 50 ms).
# A process is started SUSPENDED, put in the job and only then resumed (Start-JobHoldProcess): nothing it forks is ever outside, and the type is compiled before the first process
# starts. Its children are inside (membership is inherited). The same Win32 calls as MqJob in remote/runner.ps1, which cannot share its text: the runner ships to the worker as one file.
# Where the type cannot be compiled (Constrained PowerShell) or a job object cannot be made, nothing is held: the callers end a tree with taskkill /T instead. Where the job
# exists but REFUSES a process (a parent job that does not nest, a UI limit, access), the process is ended and the start throws "AssignProcessToJobObject failed: <error>":
# an unheld process would be called hung by the hang rule (the job's CPU is 0) and would outlive `mq job`.
# Dot-source it from lib/job-main.ps1.
$script:JobHoldReady = $null
$script:JobHoldRetries = 0      # starts retried after a refusal with error 5 (the tests read it)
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
    // test hook: the next N assignments are refused with error 5, as a job that was just terminated does (the process was started; it is the caller's to end)
    public static int TestRefuseNext = 0;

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
    // Ends every process in the job and CLOSES its handle: the next start makes a fresh job (StartSuspended). A job that was just terminated can refuse an assignment (error 5)
    // for up to about 100 ms after TerminateJobObject (2 starts in 840 refused in the audit's repro); a fresh one does not. The job's counters (CpuMs, Active) read -1 afterwards.
    public static void Terminate() { lock (lk) { if (job != IntPtr.Zero) { TerminateJobObject(job, 3); CloseHandle(job); job = IntPtr.Zero; } } }

    [StructLayout(LayoutKind.Sequential)] struct SA { public int Length; public IntPtr Descriptor; public int Inherit; }
    [StructLayout(LayoutKind.Sequential)] struct STARTUPINFO { public int cb; public IntPtr Reserved; public IntPtr Desktop; public IntPtr Title; public int X; public int Y; public int XSize; public int YSize; public int XChars; public int YChars; public int Fill; public int Flags; public short ShowWindow; public short Reserved2; public IntPtr Reserved2p; public IntPtr StdIn; public IntPtr StdOut; public IntPtr StdErr; }
    [StructLayout(LayoutKind.Sequential)] struct STARTUPINFOEX { public STARTUPINFO Info; public IntPtr AttributeList; }
    [StructLayout(LayoutKind.Sequential)] struct PROCESS_INFORMATION { public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId; }
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool CreateProcessW(string app, System.Text.StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string cwd, ref STARTUPINFOEX si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll", SetLastError = true)] static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateProcess(IntPtr process, uint code);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr GetStdHandle(int which);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetHandleInformation(IntPtr h, out uint flags);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool DuplicateHandle(IntPtr srcProcess, IntPtr src, IntPtr dstProcess, out IntPtr dst, uint access, bool inherit, uint options);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr CreateFileW(string name, uint access, uint share, ref SA sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attribute, IntPtr value, IntPtr size, IntPtr previous, IntPtr returned);
    [DllImport("kernel32.dll")] static extern void DeleteProcThreadAttributeList(IntPtr list);

    // One of this process's standard handles, ready to be inherited: itself when it is open and inheritable, else an inheritable duplicate of it (closed by the caller after the
    // start, in `own`), else NUL (a process with no console and no redirection, as a service has none).
    static IntPtr StdForChild(int which, System.Collections.Generic.List<IntPtr> own) {
        IntPtr h = GetStdHandle(which); uint fl;
        if (h != IntPtr.Zero && h != (IntPtr)(-1) && GetHandleInformation(h, out fl)) {
            if ((fl & 1) != 0) return h;
            IntPtr dup;
            if (DuplicateHandle(GetCurrentProcess(), h, GetCurrentProcess(), out dup, 0, true, 2)) { own.Add(dup); return dup; }     // DUPLICATE_SAME_ACCESS
        }
        SA sa = new SA(); sa.Length = Marshal.SizeOf(typeof(SA)); sa.Inherit = 1;
        IntPtr nul = CreateFileW("NUL", 0xC0000000u, 3, ref sa, 3, 0, IntPtr.Zero);       // GENERIC_READ | GENERIC_WRITE, share read | write, OPEN_EXISTING
        if (nul == (IntPtr)(-1)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        own.Add(nul); return nul;
    }

    // Starts a process SUSPENDED (no instruction of it has run) and puts it in the job before anything can fork: its whole tree is in the job from the first child on. It stays
    // suspended until Resume. $cmdLine: the whole command line; $envBlock: the environment as NAME=value NUL entries (null = this process's); no window of its own. The child
    // inherits ONLY this process's three standard handles (PROC_THREAD_ATTRIBUTE_HANDLE_LIST): CreateProcess's plain inherit-all would hand it any inheritable handle another
    // thread of this process is creating at that moment (a pipe of a .NET start), and a long build would hold it open. Returns the pid; hProcess and hThread belong to the
    // caller (Resume or Abort).
    // inJob is false when the job did not take it (no job, or the process is in a job that does not nest, or the access is refused); assignError is then the Win32 error. The
    // process is still suspended and the caller must Abort it: nothing may run outside the job.
    public static int StartSuspended(string cmdLine, string envBlock, out IntPtr hProcess, out IntPtr hThread, out bool inJob, out int assignError) {
        STARTUPINFOEX si = new STARTUPINFOEX(); si.Info.cb = Marshal.SizeOf(typeof(STARTUPINFOEX));
        PROCESS_INFORMATION pi;
        IntPtr env = IntPtr.Zero, list = IntPtr.Zero, handles = IntPtr.Zero;
        bool listed = false;
        System.Collections.Generic.List<IntPtr> own = new System.Collections.Generic.List<IntPtr>();
        try {
            if (envBlock != null) env = Marshal.StringToHGlobalUni(envBlock);     // (the marshaller adds the final NUL: the block ends with two)
            si.Info.StdIn = StdForChild(-10, own); si.Info.StdOut = StdForChild(-11, own); si.Info.StdErr = StdForChild(-12, own);
            si.Info.Flags = 0x100;                                                // STARTF_USESTDHANDLES
            System.Collections.Generic.List<IntPtr> ids = new System.Collections.Generic.List<IntPtr>();
            foreach (IntPtr h in new IntPtr[] { si.Info.StdIn, si.Info.StdOut, si.Info.StdErr }) if (!ids.Contains(h)) ids.Add(h);
            IntPtr size = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
            list = Marshal.AllocHGlobal(size);
            if (!InitializeProcThreadAttributeList(list, 1, 0, ref size)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            listed = true;
            handles = Marshal.AllocHGlobal(IntPtr.Size * ids.Count);
            for (int i = 0; i < ids.Count; i++) Marshal.WriteIntPtr(handles, i * IntPtr.Size, ids[i]);
            if (!UpdateProcThreadAttribute(list, 0, (IntPtr)0x20002, handles, (IntPtr)(IntPtr.Size * ids.Count), IntPtr.Zero, IntPtr.Zero)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());   // PROC_THREAD_ATTRIBUTE_HANDLE_LIST
            si.AttributeList = list;
            // EXTENDED_STARTUPINFO_PRESENT 0x80000 | CREATE_SUSPENDED 0x4 | CREATE_UNICODE_ENVIRONMENT 0x400 | CREATE_NO_WINDOW 0x08000000
            if (!CreateProcessW(null, new System.Text.StringBuilder(cmdLine), IntPtr.Zero, IntPtr.Zero, true, 0x08080404u, env, null, ref si, out pi))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        } finally {
            if (listed) DeleteProcThreadAttributeList(list);
            if (list != IntPtr.Zero) Marshal.FreeHGlobal(list);
            if (handles != IntPtr.Zero) Marshal.FreeHGlobal(handles);
            if (env != IntPtr.Zero) Marshal.FreeHGlobal(env);
            foreach (IntPtr h in own) CloseHandle(h);
        }
        hProcess = pi.hProcess; hThread = pi.hThread;
        assignError = 0;
        lock (lk) {
            if (job == IntPtr.Zero) Create();                                     // (after a Terminate: a fresh job)
            if (TestRefuseNext > 0) { TestRefuseNext--; inJob = false; assignError = 5; }
            else {
                inJob = job != IntPtr.Zero && AssignProcessToJobObject(job, pi.hProcess);
                if (!inJob) assignError = job == IntPtr.Zero ? 0 : Marshal.GetLastWin32Error();
            }
        }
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

    // Starts a process that outlives this one: CREATE_NO_WINDOW (no window at all), in no job of ours, its own process group, this process's environment. Its stdin is NUL and its stdout and
    // stderr APPEND to the file $logPath; those two handles are the only ones it inherits (a caller that reads this process's output to its end must not wait for the child: it holds
    // none of this process's pipes). Returns the pid; throws a Win32Exception when the process cannot be created.
    public static bool BreakawayRefused = false;      // the last StartDetached had to start without CREATE_BREAKAWAY_FROM_JOB
    public static int StartDetached(string cmdLine, string cwd, string logPath) {
        STARTUPINFOEX si = new STARTUPINFOEX(); si.Info.cb = Marshal.SizeOf(typeof(STARTUPINFOEX));
        PROCESS_INFORMATION pi;
        IntPtr list = IntPtr.Zero, handles = IntPtr.Zero, nul = (IntPtr)(-1), log = (IntPtr)(-1);
        bool listed = false;
        try {
            SA sa = new SA(); sa.Length = Marshal.SizeOf(typeof(SA)); sa.Inherit = 1;
            nul = CreateFileW("NUL", 0x80000000u, 3, ref sa, 3, 0, IntPtr.Zero);                      // GENERIC_READ, OPEN_EXISTING
            if (nul == (IntPtr)(-1)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            log = CreateFileW(logPath, 0x4u, 3, ref sa, 4, 0x80, IntPtr.Zero);                        // FILE_APPEND_DATA, share read | write, OPEN_ALWAYS, NORMAL
            if (log == (IntPtr)(-1)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            si.Info.StdIn = nul; si.Info.StdOut = log; si.Info.StdErr = log; si.Info.Flags = 0x100;   // STARTF_USESTDHANDLES
            IntPtr size = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
            list = Marshal.AllocHGlobal(size);
            if (!InitializeProcThreadAttributeList(list, 1, 0, ref size)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            listed = true;
            handles = Marshal.AllocHGlobal(IntPtr.Size * 2);
            Marshal.WriteIntPtr(handles, 0, nul); Marshal.WriteIntPtr(handles, IntPtr.Size, log);
            if (!UpdateProcThreadAttribute(list, 0, (IntPtr)0x20002, handles, (IntPtr)(IntPtr.Size * 2), IntPtr.Zero, IntPtr.Zero)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            si.AttributeList = list;
            // EXTENDED_STARTUPINFO_PRESENT 0x80000 | CREATE_UNICODE_ENVIRONMENT 0x400 | CREATE_NEW_PROCESS_GROUP 0x200 | CREATE_NO_WINDOW 0x08000000, and CREATE_BREAKAWAY_FROM_JOB 0x01000000:
            // without it the child belongs to the job of its starter (a harness's, a kill-on-close one) and dies with it. A job that does not allow breakaway refuses it with error 5 (access
            // denied): the start is tried again without it (the child then lives as long as that job) and BreakawayRefused says so, for the caller's warning.
            string cd = string.IsNullOrEmpty(cwd) ? null : cwd;
            BreakawayRefused = false;
            bool made = CreateProcessW(null, new System.Text.StringBuilder(cmdLine), IntPtr.Zero, IntPtr.Zero, true, 0x09080600u, IntPtr.Zero, cd, ref si, out pi);
            if (!made && Marshal.GetLastWin32Error() == 5) {
                made = CreateProcessW(null, new System.Text.StringBuilder(cmdLine), IntPtr.Zero, IntPtr.Zero, true, 0x08080600u, IntPtr.Zero, cd, ref si, out pi);
                if (made) BreakawayRefused = true;
            }
            if (!made) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        } finally {
            if (listed) DeleteProcThreadAttributeList(list);
            if (list != IntPtr.Zero) Marshal.FreeHGlobal(list);
            if (handles != IntPtr.Zero) Marshal.FreeHGlobal(handles);
            if (nul != (IntPtr)(-1)) CloseHandle(nul);
            if (log != (IntPtr)(-1)) CloseHandle(log);
        }
        CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
        return pi.dwProcessId;
    }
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
    # The process exists, suspended, from StartSuspended on, so the call is INSIDE the try: whatever ends this function before the handles are given to Resume (a refused
    # assignment, a failed GetProcessById, Ctrl+C, an exception) ends the process too. A process outside the job would run unheld: the hang rule would read the job's CPU (0) and
    # call a busy build hung, and the tree would outlive a dead `mq job`. ($hp stays zero when StartSuspended did not return: nothing to end then.)
    # A refusal with error 5 (access denied) is retried up to 40 times, 50 ms apart, the refused process ended first each time: a job object that was just terminated can refuse
    # for about 100 ms (see MqJobHold.Terminate); a job that refuses for good (a parent job that does not nest) still ends the start with that error after 2 s.
    for ($try = 1; ; $try++) {
        $hp = [IntPtr]::Zero; $ht = [IntPtr]::Zero; $inJob = $false; $assignErr = 0
        $handedOn = $false; $p = $null; $retry = $false
        try {
            $procId = [MqJobHold]::StartSuspended("$name $argLine", $block, [ref]$hp, [ref]$ht, [ref]$inJob, [ref]$assignErr)
            if (-not $inJob) {
                if ($assignErr -eq 5 -and $try -lt 40) { $retry = $true; $script:JobHoldRetries++ }
                else {
                    $why = if ($assignErr) { "AssignProcessToJobObject failed: $assignErr" } else { 'AssignProcessToJobObject failed: no job object' }
                    throw (New-Object ComponentModel.Win32Exception ([int]$assignErr), $why)
                }
            } else {
                # (.NET opens a Process's handle on first use, not in GetProcessById: `.Handle` opens it NOW, while the process still exists and cannot end, so its exit code stays readable
                # however soon the program ends once it is resumed)
                $p = [Diagnostics.Process]::GetProcessById($procId); [void]$p.Handle
                $handedOn = $true     # (Resume closes the handles itself, also when it fails)
                [MqJobHold]::Resume($hp, $ht)
            }
        } finally { if (-not $handedOn -and $hp -ne [IntPtr]::Zero) { [MqJobHold]::Abort($hp, $ht) } }
        if (-not $retry) { return $p }
        Start-Sleep -Milliseconds 50
    }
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
# Starts a program that outlives this process: no window, in no job of ours, its output appended to $log and no other handle of ours inherited (see MqJobHold.StartDetached). The
# automatic prune's child is started this way, so the job that starts it can return at once. Returns the pid; throws when the native start is not available or the process cannot be made.
function Start-DetachedHidden([string]$exe, [string]$argLine, [string]$cwd, [string]$log) {
    if (-not (Initialize-JobHold)) { throw 'no native process start here (the job object type is not available)' }
    $name = if ($exe.StartsWith('"')) { $exe } else { '"' + $exe + '"' }
    $procId = [int][MqJobHold]::StartDetached("$name $argLine", $cwd, $log)
    # (said once per process: the starter's job forbids breakaway, so the child ends when that job closes, e.g. with the harness's command)
    if ([MqJobHold]::BreakawayRefused -and -not $script:DetachedBreakawayWarned) {
        $script:DetachedBreakawayWarned = $true
        Write-Host 'job: warning: the job object this process runs in does not allow a child to break away: the detached child (the automatic prune) ends if that job closes before it does'
    }
    $procId
}
$script:DetachedBreakawayWarned = $false
