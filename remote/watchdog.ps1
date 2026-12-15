$MqCallSec = @@CALL@@      # the caller's own timeout in seconds (the limit less the margin): agent.ps1 reads it to know how much of the call is left (Get-CallLeftMs)
$MqDog = [PowerShell]::Create()
[void]$MqDog.AddScript({
    param([int]$me, [int]$sec)
    Start-Sleep -Seconds $sec
    # The walk of the tree has a runspace of its own and is waited for at most 25 s, so that the exit below is reached whatever the walk does
    # (a CIM call that hangs, a failed query). The walk gives up by itself after 20 s per query (-OperationTimeoutSec). Nothing is written to
    # stderr here: a write blocks when the pipe is full and nobody reads it, and the exit must not wait for that. The caller sees exit 124.
    $walk = [PowerShell]::Create()
    [void]$walk.AddScript({
        param([int]$me)
        try {
            if ($env:MQ_TEST_DOG_CIM_HANG) { Start-Sleep -Seconds ([int]$env:MQ_TEST_DOG_CIM_HANG); return }     # test hook: the CIM call hangs
            $all = @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, CreationDate -OperationTimeoutSec 20 -ErrorAction Stop)
            $made = @{}; foreach ($p in $all) { $made[[int]$p.ProcessId] = $p.CreationDate }
            $ids = New-Object Collections.ArrayList; $q = New-Object Collections.Queue; $q.Enqueue($me)
            while ($q.Count) {
                $x = $q.Dequeue()
                foreach ($p in $all) {
                    $id = [int]$p.ProcessId
                    if ($p.ParentProcessId -eq $x -and $id -ne $me -and -not $ids.Contains($id) -and $p.CreationDate -ge $made[$x]) { [void]$ids.Add($id); $q.Enqueue($id) }
                }
            }
            for ($i = $ids.Count - 1; $i -ge 0; $i--) { Stop-Process -Id $ids[$i] -Force -ErrorAction SilentlyContinue }
        } catch { }
    }).AddArgument($me)
    try { $h = $walk.BeginInvoke(); [void]$h.AsyncWaitHandle.WaitOne(25000) } catch { }
    [Environment]::Exit(124)
}).AddArgument($PID).AddArgument(@@SEC@@)
[void]$MqDog.BeginInvoke()

