# Run a command on another build machine over SSH: `mq remote ...` is Invoke-RemoteMain (docs/transport/mq-remote.md). From any worktree:
#   mq remote [-Machine builder] -- <command>                    # any command, in a per-worktree folder on the machine
#   mq remote -Probe [-Machine builder,mini] [-ProbeItems msvc]  # reachable, toolchain, disk, memory, CPU, runs, busy flag, AC
#   mq remote -Attach <run id> [-Machine m]                      # follow a run again (after a dropped poller)
#   mq remote -Stop <run id> [-Machine m] [-Internal]            # end a run by hand (its exit is 130); -Internal: the queue's own stop (its exit is 3, infrastructure)
#   mq remote -DryRun -Machine builder,mini -- <command>         # sync commit + the plan per machine; no network
#   -IgnoreBusy: run although the machine's busy flag file (<root>\busy) exists.  -Poll <s>: poll interval (default 5).
#   --force: run on a machine that is disabled (docs/config.md): without it a run on a disabled machine is refused (exit 1) with the reason and the end of the disable, and a warning line
#   says it was forced. An invalid machine is never run on, --force or not. -Probe, -Attach, -Stop and -DryRun work on a disabled machine.
#   -ResultFile <path>: write {code, infra, reason, runId, machine, peakMemMb} there when done (the queue reads it: exit 3 alone is ambiguous).
#   -Limit <s>: stop the run after that many seconds of RUNNING (the clock starts when the runner's state is `running`, not while it waits
#   for a slot or syncs) and end with 124 (a failure, not infrastructure); the runner ends the command itself at that time, this poller only 60 s later (a backstop
#   for a runner that is gone: the runner's reason, the same text, comes first).  -NoProgress <s>: the same stop when the log has not grown for that long while
#   running (default 300, 0 = off). Output is not progress: it is used only with -IdleLimit 0 (the hang rule off); with the rule on (the default) it is ignored.
#   -IdleLimit <s> [-IdleCpu <cpu-seconds>]: the hang rule, enforced by the runner on the machine (default 600 s and 2 CPU-seconds; 0 = off): a command whose process
#   tree used less than -IdleCpu CPU-seconds in -IdleLimit seconds in a row (output does not count, only CPU) is ended and the run exits 124, reason `hung: no CPU for N s (tree: ...)`.
#   -Limit is also given to the runner, which ends the command itself at that time (the same 124, `time limit N s`), even when nobody polls.
#   -Stop <id> by hand ends with 130 (`stopped by hand`): not infrastructure, so the queue never retries it.
#   -Interactive: run in the logged-on user's session (a hidden scheduled task; Windows machines): window tests.
#   -Checkout per-run|shared: the runner's folder for this run: `per-run` = <root>/wt/<worktree key>@<n> (the lowest free n; runs of one worktree then run side by side, for a class that builds
#   nothing), `shared` (default) = the worktree's one build folder. A direct run reads it from its class entry (`Checkout`); the queue passes it.
#   -Lost <s>: seconds without a poll answer after which the run is given up as infrastructure (default 60).
#   -Env NAME=VALUE: set that variable for the command on the machine (repeatable; the job file's `env`, set by the runner before it starts the command).
#   -Threads <n>: the threads the queue granted this job: CARGO_BUILD_JOBS and RUST_TEST_THREADS on the machine, each at most the machine's own CargoBuildJobs / TestThreads.
#   Without it (a direct run) the machine's own values stay.
#   -AllowUntracked <glob>: let an untracked file through that the sync guard would refuse (see 1.).
#   -RunId <id>, -Journal <id>: the queue gives the run id it already named in its journal entry and the id of that entry: this command then writes no entry of its own.
#   Without -Journal, a run (and -Attach of a run nobody follows) writes its own job-journal entry: placement direct.
# What it does: (1) HEAD plus every uncommitted and untracked (not ignored) file becomes one temporary commit built in a temporary index (this
# worktree's files, index and branch are untouched); untracked files that must not travel (*.exe *.dll *.node *.pdb *.run *.idx *.dmp *.etl .env*, the
# project's `SyncDenyPath`, or over `SyncMaxMb`, default 20 MB) stop it with exit 1 before anything is written; every initialised submodule (nested ones too) gets
# the same, a sync commit of its own that its parent's commit names as the gitlink (a submodule with no commit: exit 1; docs/transport/sync.md, "Submodules");
# (2) pushed to a bare repo on the machine (<root>/repo.git, ref wip-run/<run id>, a submodule's ref wipsub-run/<run id>/<key>: refs of this run alone); (3) a DETACHED runner (Windows: Win32_Process.Create; macOS: nohup under caffeinate -i) takes a slot,
# stops leftover processes of this worktree, checks the commit out in <root>/wt/<worktree key> (its own build output, kept between runs), runs the
# command and writes run/<id>/{log,exit,heartbeat,infra}; (4) this command polls every 5 s and streams the log. A dropped SSH connection or a killed
# poller loses nothing: -Attach follows the same run. A run nobody polls for 5 minutes is stopped by its runner (infrastructure). The worktree key is
# the folder's leaf name plus a short hash of its full path, so two clones named alike never share a remote folder.
# Exit code: the command's; 124 = the -Limit ran out or the hang rule ended it; 130 = stopped by hand; 3 = infrastructure (unreachable for 60 s,
# heartbeat lost, push failed, busy, no slot, no poller, stopped; -ResultFile says infra=true for those: a command that exits 3 itself says infra=false);
# 1 = this command refused or could not make the sync commit (a local error, not the machine's).
# Machines: the user's machines folder (docs/config.md), SSH aliases in ~\.ssh\config. The project config's `Prefix` names what the agent creates there.
# (No param block: Windows PowerShell 5.1 reads `--` and a command's own `-p` as parameter names, so the arguments are
# parsed by hand: the switches before `--` (or before the first word that is not a switch), the command after it.)
#
# Dot-source this file for Invoke-RemoteMain; run it as a script (powershell -File lib\remote-main.ps1 <args>) and it runs the command itself.

. (Join-Path $PSScriptRoot 'remote-lib.ps1')
. (Join-Path $PSScriptRoot 'remote-lfs.ps1')

# Seconds a run may stay in `syncing` before the poller stops it: the machine's own `SyncLimit` (machine file), else the class's (the limits file's `Classes` row), else
# MQ_REMOTE_SYNC_LIMIT, else 600. A value that is not a whole number of at least 1 is skipped (0 would stop every run at its first poll).
function Get-SyncLimitSeconds($machine, [string]$class = '', $limits = $null) {
    $cands = @()
    if ($machine) { $cands += $machine.SyncLimit }
    if ($class) {
        try {
            if (-not $limits -and (Get-Command Import-JobLimits -ErrorAction SilentlyContinue)) { $limits = Import-JobLimits }
            if ($limits -and $limits.Classes -and $limits.Classes.ContainsKey($class) -and $limits.Classes[$class] -is [hashtable]) { $cands += $limits.Classes[$class].SyncLimit }
        } catch { }
    }
    $cands += $env:MQ_REMOTE_SYNC_LIMIT
    foreach ($c in $cands) { if ("$c" -match '^[1-9]\d*$') { return [int]"$c" } }
    600
}

# Returns the exit code. Every way out goes through Exit-With, which writes the result file and closes the journal entry first.
function Invoke-RemoteMain([string[]]$ArgList = @()) {
    $ErrorActionPreference = 'Continue'
    $a = @($ArgList)
    $Probe = $false; $DryRun = $false; $IgnoreBusy = $false
    $MachineNames = @(); $Command = @(); $Attach = ''; $StopId = ''; $PollSeconds = 5
    $RunIdArg = ''; $JournalId = ''; $ResultFile = ''; $Limit = 0; $NoProgress = 300; $Allow = @(); $Interactive = $false; $Lost = 60; $EnvPairs = [ordered]@{}; $Threads = 0
    $CheckoutArg = ''; $IdleLimit = 600; $IdleCpu = 2.0; $Internal = $false; $ProbeItems = ''; $Force = $false; $EnvRefusal = ''
    for ($i = 0; $i -lt $a.Count; $i++) {
        switch -Regex ("$($a[$i])") {
            '^-Env$' {
                $i++; $kv = "$($a[$i])"; $eq = $kv.IndexOf('=')
                if ($eq -lt 1 -or $kv.Substring(0, $eq) -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { Write-Host "remote: -Env wants NAME=VALUE, got '$kv'"; return 1 }
                # JOB_* and MQ_* are the runner's own names (either system): refused here, once, before anything is prepared or pushed (the refusal is made below, where the result file is written)
                if (Test-ReservedEnvName $kv.Substring(0, $eq)) { if (-not $EnvRefusal) { $EnvRefusal = Get-ReservedEnvMessage $kv.Substring(0, $eq) '-Env' } }
                else { $EnvPairs[$kv.Substring(0, $eq)] = $kv.Substring($eq + 1) }
            }
            '^-(Probe|Doctor)$' { $Probe = $true }
            '^-ProbeItems$' { $i++; $ProbeItems = "$($a[$i])" }
            '^-DryRun$' { $DryRun = $true }
            '^-IgnoreBusy$' { $IgnoreBusy = $true }
            '^-Interactive$' { $Interactive = $true }
            '^-Checkout$' { $i++; $CheckoutArg = "$($a[$i])".Trim().ToLowerInvariant(); if ($CheckoutArg -notin 'per-run', 'shared') { Write-Host "remote: -Checkout wants per-run or shared, got '$($a[$i])'"; return 1 } }
            '^-Lost$' { $i++; $Lost = [int]"$($a[$i])" }
            '^-Threads$' { $i++; $Threads = [int]"$($a[$i])" }
            '^-Machine$' { $i++; $MachineNames += "$($a[$i])" -split ',' }
            '^-Attach$' { $i++; $Attach = "$($a[$i])" }
            '^-Stop$' { $i++; $StopId = "$($a[$i])" }
            '^-RunId$' { $i++; $RunIdArg = "$($a[$i])" }
            '^-Journal$' { $i++; $JournalId = "$($a[$i])" }
            '^-Poll$' { $i++; $PollSeconds = [int]"$($a[$i])" }
            '^-ResultFile$' { $i++; $ResultFile = "$($a[$i])" }
            '^-Limit$' { $i++; $Limit = [int]"$($a[$i])" }
            '^-NoProgress$' { $i++; $NoProgress = [int]"$($a[$i])" }
            '^-IdleLimit$' { $i++; $IdleLimit = [int]"$($a[$i])" }
            '^-Internal$' { $Internal = $true }
            '^(--force|-Force)$' { $Force = $true }
            '^-IdleCpu$' { $i++; $IdleCpu = [double]::Parse("$($a[$i])", [Globalization.CultureInfo]::InvariantCulture) }
            '^-AllowUntracked$' { $i++; $Allow += "$($a[$i])" }
            '^--$' { $Command = @($a | Select-Object -Skip ($i + 1) | ForEach-Object { "$_" }); $i = $a.Count }
            default {
                if ("$($a[$i])".StartsWith('-')) { Write-Host "remote: unknown switch $($a[$i])"; return 1 }
                $Command = @($a | Select-Object -Skip $i | ForEach-Object { "$_" }); $i = $a.Count
            }
        }
    }
    # Output is not progress: with the hang rule on the log's growth decides nothing (a heartbeat prints for hours from a hung step), so -NoProgress is the stop of a run whose rule is off.
    if ($IdleLimit -gt 0) { $NoProgress = 0 }
    $utf8 = New-Object Text.UTF8Encoding $false
    $OutputEncoding = $utf8
    # Every way out writes the result file first: infra = the infrastructure ended it (the caller may retry elsewhere), not the command.
    $st = @{ Run = ''; Machine = ''; Entry = $null; Done = $false; Code = 0; Lease = $null }
    $jClass = ''; $jRank = $null
    if ($ResultFile) { Remove-Item -LiteralPath $ResultFile -ErrorAction SilentlyContinue }
    # The direct run's lease (docs/scheduler.md, "Direct runs"): a run nobody gave a -Journal id (the queue always does, and holds the lease itself) takes a lease of its class on the
    # machine before it starts and gives it back on every way out (Exit-With, and the finally blocks below for a Ctrl+C or a throw). A killed controller leaves the file: its holder is
    # gone, so the next reader counts it as free. A lease that cannot be made never stops the run: it goes on as a run no lease explains.
    function Close-RunLease([switch]$Discard) { if ($st.Lease) { $l = $st.Lease; $st.Lease = $null; Close-Lease $l -Discard:$Discard } }
    # $key: the worktree key the lease names (this worktree's for a run of ours; the entry's for an attached run, '' when the entry does not know it). The class table is the one the
    # run's journal entry already read ($jRank); an attach reads it here.
    function Open-RunLease($m, [string]$runId, [string]$class, [string[]]$cmd, [string]$key) {
        if (-not $journaling -or $JournalId -or $st.Lease) { return }
        try {
            $rank = $jRank
            if (-not $rank -and $Attach) { try { $rank = Expand-RankingForMachines (Import-Ranking $project.Ranking $project) @($cfg.Machines.Keys | ForEach-Object { $cfg.Machines[$_] }) } catch { $rank = $null } }
            if (-not $rank) { $rank = Import-Ranking '' }
            $why = $null
            $st.Lease = Open-DirectLease (Get-JobsDir) $m $runId $class $rank $cmd $key $top $(if ($st.Entry) { "$($st.Entry['id'])" } else { '' }) $top -Why ([ref]$why) -checkout $CheckoutArg
            if (-not $st.Lease) {
                # (a live lease that names the run is no problem: the run is followed and counted already)
                if ("$why" -notlike 'a live lease*') { Write-Host "remote: warning: no lease for run ${runId}: $why; it goes on without a lease" }
            } else {
                if ($st.Lease.Over) { Write-Host "remote: warning: every lease slot on $($m.Name) is held (MaxJobs $($m.MaxJobs)): run $runId holds an extra slot ($($st.Lease.Slot)) until it ends; the room counts it, no job is placed beside it" }
                if ($st.Lease.Unlocked) { Write-Host "remote: warning: the admission lock of $($m.Name) stayed busy: the lease of run $runId was written without it (a job being placed at that moment may miss it for one round)" }
            }
        } catch { Write-Host "remote: warning: no lease for run ${runId}: $($_.Exception.Message)" }
    }
    function Exit-With([int]$code, [bool]$infra = $false, [string]$reason = '', [long]$peakMb = 0, $usage = $null) {
        # the figures of the runner's usage line (docs/transport/limits-and-usage.md, "Usage"); 0 = not measured
        $uf = @{ PeakCores = 0.0; AvgCores = 0.0; CpuSec = 0.0; RunSec = 0.0 }
        if ($usage) { foreach ($k in @($uf.Keys)) { if ($usage.PSObject.Properties[$k]) { $uf[$k] = [double]$usage.$k } } }
        if ($ResultFile) {
            # peakMemMb: the command's peak memory in MB as the runner measured it (0 = not measured; the journal keeps no field then); peakCores, avgCores, cpuSec and
            # runSec (the command's own seconds): the CPU it used, the same way
            $o = [ordered]@{ code = $code; infra = $infra; reason = $reason; runId = $st.Run; machine = $st.Machine; peakMemMb = $peakMb; peakCores = $uf.PeakCores; avgCores = $uf.AvgCores; cpuSec = $uf.CpuSec; runSec = $uf.RunSec }
            try { [IO.File]::WriteAllText($ResultFile, (ConvertTo-Json $o -Compress), $utf8) } catch { }
        }
        if ($st.Entry -and -not $st.Done) {
            $st.Done = $true
            $ja = @($st.Entry, $code, (Get-JournalOutcome $code $infra $reason), $reason, $peakMb)
            if ($uf.PeakCores -gt 0 -or $uf.AvgCores -gt 0 -or $uf.CpuSec -gt 0) { $ja += @{ PeakCores = $uf.PeakCores; AvgCores = $uf.AvgCores; CpuSec = $uf.CpuSec } }
            Complete-JournalEntry @ja
            # a direct run with a class leaves a sample for the learning key (the queue's runs leave theirs in Invoke-JobQueue): never fails the run
            if ($st.Need) { try { [void](Add-NeedSample (Get-JobsDir) ($st.Need + @{ Outcome = (Get-JournalOutcome $code $infra $reason); Sec = $uf.RunSec; PeakMb = $peakMb; PeakCores = $uf.PeakCores; AvgCores = $uf.AvgCores; CpuSec = $uf.CpuSec })) } catch { } }
        }
        Close-RunLease
        $st.Code = $code
        throw 'mq-remote-exit'
    }
    function Fail([string]$m, [int]$code = 1) { Write-Host "remote: $m"; Exit-With $code ($code -eq 3) $m }

    try {
        # a refused -Env name: exit 1 (the command's own fault, never retried elsewhere) with the result file written, before anything else happens
        if ($EnvRefusal) { Fail $EnvRefusal 1 }
        # The journal's libraries (they hold the class table, the queue's file writer and the journal) only where a run or an attach needs them: not for -Probe,
        # -Stop or -DryRun (a probe or a stop is a call of a second or two, and the queue's probe cache reads none of this). A checkout without them runs unjournaled.
        $journaling = $false
        if (-not ($Probe -or $StopId -or $DryRun)) {
            $libs = @('job-lib.ps1', 'job-queue.ps1', 'job-journal.ps1') | ForEach-Object { Join-Path $PSScriptRoot $_ }
            if (@($libs | Where-Object { Test-Path -LiteralPath $_ }).Count -eq $libs.Count) {
                foreach ($l in $libs) { . $l }
                # the learning key's store (optional: a checkout without it leaves no sample)
                if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'job-needs.ps1')) { . (Join-Path $PSScriptRoot 'job-needs.ps1') }
                $script:JournalWho = 'remote'
                $journaling = $true
            }
        }

        $top = (git rev-parse --show-toplevel 2>$null)
        if (-not $top) { Fail 'not inside a git worktree' }
        Set-Location $top
        $setup = $null
        try { $setup = Get-MqSetup -Dir $top } catch { Fail $_.Exception.Message }
        $project = $setup.Project; $cfg = $setup.Machines
        Set-RemotePrefix $project.Prefix
        if ($journaling) { $script:JournalOriginName = "$($project.Dispatcher.Name)" }
        foreach ($w in @($cfg.Warnings)) { if ($w -notlike 'no machines folder*') { Write-Host "remote: warning: $w" } }
        function Get-Machine([string]$name) { Resolve-Machine $cfg $name }

        $name = Get-WorktreeKey $top
        $MachineGiven = [bool]$MachineNames
        if (-not $MachineNames) { $MachineNames = @($cfg.Default) }
        if (-not "$($MachineNames[0])") { Fail 'no machine named (-Machine <name>) and the machines config has no Default' }
        $machines = @($MachineNames | ForEach-Object { try { Get-Machine $_ } catch { Fail $_.Exception.Message } })

        # ---- probe ----
        if ($Probe) {
            $toolchain = "$($project.Toolchain)"
            $mine = Get-ControllerToolchainId $toolchain
            $bad = 0
            foreach ($m in $machines) {
                $r = Invoke-Agent $m 'probe' (Get-ProbeVars $m $toolchain $ProbeItems) 90
                if ($r.Code -ne 0) { Write-Host ("{0,-8} UNREACHABLE (exit {1}) {2}" -f $m.Name, $r.Code, $r.Err.Trim()); $bad++; continue }
                $kv = Read-ProbeOutput $r.Out
                $ref = Get-ToolchainRefusal $toolchain $mine $kv.rustc
                $tc = if (-not $toolchain) { 'toolchain not checked' } elseif ($ref) { "$($ref.Reason) (not compared with the controller's)" } else { "toolchain $toolchain $("$($kv.rustc)".Substring(0, [Math]::Min(9, "$($kv.rustc)".Length)))$(if ($mine) { ' = controller' } else { '' })" }
                Write-Host ("{0,-8} ok  {1}  {2}  free {3} GB  mem {4} GB  cpu {5} %  busy {6}  ac {7}  max jobs {8}  runs {9}{10}" -f $m.Name, $kv.host, $tc, $kv.free_gb, $kv.mem_free_gb, $kv.cpu_pct, $kv.busy, $kv.ac, $m.MaxJobs, $kv.runners, $(if ($kv.heavy) { "  heavy $($kv.heavy)" } else { '' }))
                $extra = @($kv.Keys | Where-Object { $_ -in 'msvc', 'xwin' } | Sort-Object | ForEach-Object { "$_ $($kv[$_])" })
                if ($extra.Count) { Write-Host ("         {0}" -f ($extra -join '  ')) }
            }
            Exit-With $(if ($bad) { 3 } else { 0 }) ([bool]$bad) $(if ($bad) { 'unreachable' } else { '' })
        }

        # ---- follow or stop a run that exists ----
        # Returns @{ Code; Infra; Reason }: Infra = the infrastructure ended it (the runner said so, or this poller lost the machine).
        function Wait-Run($m, [string]$runId) {
            $dir = Get-RemoteLogDir
            New-Item -ItemType Directory -Force $dir | Out-Null
            $local = Join-Path $dir "$($m.Name)-$runId.log"
            # durations in this process are Stopwatches: a step of the clock (the daylight-saving change, a sync) moves none of them
            $offset = [long]0; $lastOk = [Diagnostics.Stopwatch]::StartNew(); $started = [Diagnostics.Stopwatch]::StartNew()
            $runSw = $null; $lastGrow = [Diagnostics.Stopwatch]::StartNew(); $limited = $false; $limitWhy = ''
            $followLimit = if ($Limit -gt 0) { $Limit + 60 } else { 0 }      # (the runner has the limit too and ends the command at $Limit: this one is for a runner that is gone)
            $dec = $utf8.GetDecoder()
            # A run whose runner cannot bound itself (a hung git fetch or checkout, a hung process list while it syncs; a dead heartbeat thread, which is also its watchdog) is stopped from
            # here: `stop` kills the runner by pid, and the Job Objects (or process group) it holds take the command's tree, or the sync's git calls, with it. The tests shorten both numbers.
            $syncLimit = Get-SyncLimitSeconds $m $(if ((Test-Path variable:jClass) -and $jClass) { $jClass } else { '' })
            $staleSec = if ($env:MQ_REMOTE_STALE_SECONDS -match '^[1-9]\d*$') { [int]$env:MQ_REMOTE_STALE_SECONDS } else { 30 }
            $syncSw = $null; $staleSw = $null
            $res = { param($c, $i, $why, $peak = 0, $poll = $null) [pscustomobject]@{ Code = $c; Infra = [bool]$i; Reason = "$why"; PeakMb = [long]$peak; Usage = $(if ($poll) { [pscustomobject]@{ PeakCores = $poll.PeakCores; AvgCores = $poll.AvgCores; CpuSec = $poll.CpuSec; RunSec = $poll.RunSec } } else { $null }) } }
            while ($true) {
                $r = Invoke-Agent $m 'poll' ([ordered]@{ RunId = $runId; Offset = "$offset" }) 30
                $s = $null
                if ($r.Code -eq 0) { $s = Read-PollLine (($r.Out -split "`r?`n" | Where-Object { $_ -like 'RC|*' } | Select-Object -Last 1)) }
                if ($s) {
                    $lastOk.Restart()
                    # the limits count from the moment the command runs, not from the wait for a slot or the sync
                    if ($s.State -eq 'running' -and -not $runSw) { $runSw = [Diagnostics.Stopwatch]::StartNew(); $lastGrow.Restart() }
                    if ($s.State -eq 'syncing') { if (-not $syncSw) { $syncSw = [Diagnostics.Stopwatch]::StartNew() } } else { $syncSw = $null }
                    if ($syncSw -and $null -eq $s.Exit -and $syncSw.Elapsed.TotalSeconds -ge $syncLimit) {
                        Write-Host "remote: run $runId has been syncing on $($m.Name) for over $syncLimit s (a git fetch or checkout that hangs?): stopping it"
                        [void](Invoke-Agent $m 'stop' @{ RunId = $runId } 60)
                        return (& $res 3 $true "run $runId stayed in syncing on $($m.Name) for over $syncLimit s")
                    }
                    $more = $false
                    if ($s.Bytes.Length -gt 0) {
                        $lastGrow.Restart()
                        $chars = New-Object char[] ($s.Bytes.Length + 4)
                        $n = $dec.GetChars($s.Bytes, 0, $s.Bytes.Length, $chars, 0)
                        [Console]::Out.Write((New-Object string -ArgumentList $chars, 0, $n)); [Console]::Out.Flush()
                        $fs = [IO.File]::Open($local, 'Append', 'Write', 'Read'); $fs.Write($s.Bytes, 0, $s.Bytes.Length); $fs.Dispose()
                        $offset = $s.Offset
                        $more = $true    # more may be waiting: the next poll comes at once. The limit and the heartbeat below are checked all the same: a command that prints for ever must end too
                    }
                    # a limit: ask the runner to stop, keep following until its exit shows (the rest of the log comes with it)
                    if ($runSw -and -not $limited -and $null -eq $s.Exit) {
                        if ($followLimit -gt 0 -and $runSw.Elapsed.TotalSeconds -ge $followLimit) { $limitWhy = "time limit $Limit s" }
                        elseif ($NoProgress -gt 0 -and $lastGrow.Elapsed.TotalSeconds -ge $NoProgress) { $limitWhy = "no output for $NoProgress s" }
                        if ($limitWhy) { $limited = $true; Write-Host "remote: $limitWhy reached: stopping run $runId"; [void](Invoke-Agent $m 'stop' @{ RunId = $runId } 60) }
                    }
                    if ($s.State -eq 'missing') { Write-Host "remote: run $runId not found on $($m.Name)"; return (& $res 3 $true "run $runId not found on $($m.Name)") }
                    if ($null -ne $s.Exit -and $more) { continue }      # the rest of the log comes first
                    if ($null -ne $s.Exit) {
                        # the runner's own watchdog ended it (time limit, hung) or a person stopped it by hand: a result of its own, not infrastructure (never retried)
                        $end = Get-RunnerEnd $s.Exit $s.Infra
                        if ($end) { Write-Host "remote: exit $($end.Code) ($($end.Reason); log: $local)"; return (& $res $end.Code $false $end.Reason $s.PeakMb $s) }
                        if (Test-StoppedByLimit $limited $s.Infra) { Write-Host "remote: exit 124 ($limitWhy; log: $local)"; return (& $res 124 $false $limitWhy $s.PeakMb $s) }
                        Write-Host "remote: exit $($s.Exit)$(if ($s.Infra) { " (infrastructure: $($s.Infra))" })  (log: $local)"
                        return (& $res $s.Exit ([bool]$s.Infra) $s.Infra $s.PeakMb $s)
                    }
                    # The heartbeat's age is the machine's wall clock against the file's stamp: a step of that clock (the daylight-saving change, a time sync) makes one reading wrong, and a healthy run
                    # must never be killed for it. So the run is given up only when two polls at least $staleSec apart (this poller's own Stopwatch) both see a stale heartbeat; a reading that is not
                    # stale (or a negative one, a clock set back) starts the count again. -1 alone means "no file yet": the run has 60 s to write one.
                    $stale = $false
                    if ($s.Age -eq -1) { $staleSw = $null; $stale = $started.Elapsed.TotalSeconds -gt 60 }
                    elseif ($s.Age -gt $staleSec) {
                        if (-not $staleSw) { $staleSw = [Diagnostics.Stopwatch]::StartNew() }
                        elseif ($staleSw.Elapsed.TotalSeconds -ge $staleSec) { $stale = $true }
                    } else { $staleSw = $null }
                    if ($stale) {
                        # the runner's heartbeat thread is also its watchdog (limit, hang rule, busy flag, no poller): a runner that lost it bounds nothing, and this poller is about to give the
                        # run up for a retry elsewhere. So the run is stopped first (a runner that is really gone: `stop` only closes the run), else two would run.
                        Write-Host "remote: runner heartbeat lost on $($m.Name) (state $($s.State), age $($s.Age) s); stopping run $runId (it kills only a runner it can prove is this run's; -Attach $runId looks again)"
                        [void](Invoke-Agent $m 'stop' @{ RunId = $runId } 60)
                        return (& $res 3 $true "runner heartbeat lost on $($m.Name) (age $($s.Age) s)")
                    }
                    if ($more) { continue }
                } elseif ($lastOk.Elapsed.TotalSeconds -gt $Lost) {
                    Write-Host "remote: $($m.Name) unreachable for $Lost s. Run $runId may still be running: mq remote -Attach $runId -Machine $($m.Name)"
                    return (& $res 3 $true "$($m.Name) unreachable for $Lost s")
                }
                Start-Sleep -Seconds $PollSeconds
            }
        }
        if ($Attach) {
            if (-not (Test-RunId $Attach)) { Fail "'$Attach' is not a run id" }
            $st.Run = $Attach; $st.Machine = $machines[0].Name
            if ($journaling -and -not $JournalId) { $st.Entry = Resume-JournalEntry $Attach $machines[0].Name }
            try {
                # a run nobody follows (Resume-JournalEntry gave it to us) is re-adopted: it gets a lease of its class again, naming the run's own worktree (the entry's key, '' when it has
                # none), unless a live one names it (a queue's, a poller's: Open-DirectLease looks under the machine's lock)
                if ($st.Entry) { Open-RunLease $machines[0] $Attach "$($st.Entry['class'])" @("$($st.Entry['command'])" -split '\s+' | Where-Object { $_ }) "$($st.Entry['worktreeKey'])" }
                $w = Wait-Run $machines[0] $Attach
                Exit-With $w.Code $w.Infra $w.Reason $w.PeakMb $w.Usage
            } finally { Close-RunLease; if ($st.Entry -and -not $st.Done) { $st.Done = $true; Complete-JournalEntry $st.Entry $null 'stopped' } }
        }
        if ($StopId) {
            if (-not (Test-RunId $StopId)) { Fail "'$StopId' is not a run id" }
            $st.Run = $StopId; $st.Machine = $machines[0].Name
            $stopArgs = [ordered]@{ RunId = $StopId }
            if (-not $Internal) { $stopArgs.Why = 'hand' }      # by hand: exit 130, not infrastructure (the queue does not retry it); the queue's own stop (-Internal) is infrastructure (exit 3)
            $r = Invoke-Agent $machines[0] 'stop' $stopArgs 60
            Write-Host ($r.Out.Trim() + $r.Err.Trim())
            Exit-With $(if ($r.Code) { 3 } else { 0 }) ([bool]$r.Code) $(if ($r.Code) { "stop failed (exit $($r.Code))" } else { '' })
        }

        # ---- the command ----
        if ($Command.Count -eq 0) { Fail 'nothing to run: mq remote -- <command>, -Probe, -Attach or -Stop' }
        # a macOS worker reads a first word with `=` as a variable (the job file refuses it too, but only after the push): refused here, once
        if ("$($Command[0])".Contains('=') -and @($machines | Where-Object { $_.Os -eq 'macos' }).Count) { Fail "the command's first word '$($Command[0])' contains '=': a macOS worker would read it as a variable, not a program (give the variable with -Env NAME=value, or start the command with env or bash -c)" 1 }
        # A run goes only to a machine that may take jobs: a disabled one is refused with its reason and the end of the disable (--force overrides, with a warning line), an invalid one always.
        if (-not $DryRun) {
            foreach ($m in $machines) {
                $cm = $cfg.Machines[$m.Name]
                $ref = if ($cm) { Get-MachineRefusal $cm $Force } else { $null }
                if ($ref -and $ref.Refuse) { Fail $ref.Text 1 }
                if ($ref) { Write-Host "remote: $($ref.Text)" }
            }
        }

        # ---- 1. the sync commit: HEAD + every change, built in a temporary index ----
        # Untracked files that are not ignored travel with it: those that must not (programs, secrets, the project's own deny list, big blobs) stop it
        # here, before git writes anything.
        try { [Console]::OutputEncoding = $utf8 } catch { }
        # The same for every initialised submodule below (nested ones too): its own untracked files, its own sync commit (docs/transport/sync.md, "Submodules").
        $deny = @('*.exe', '*.dll', '*.node', '*.pdb', '*.run', '*.idx', '*.dmp', '*.etl', '.env*') + @($project.SyncDenyPath)
        $maxMb = if ($project.SyncMaxMb) { [int]$project.SyncMaxMb } else { 20 }
        $syncTree = $null; $refused = @()
        try { $syncTree = Get-SyncRepo $top ''; $refused = @(Get-SyncRefusals $syncTree $deny $maxMb $Allow) } catch { Fail $_.Exception.Message }
        if ($refused.Count) { Fail ("not syncing: untracked files that must not travel to another machine:`n" + ($refused -join "`n") + "`n  delete or ignore them (.gitignore), or pass -AllowUntracked <glob>") 1 }

        $sync = [Diagnostics.Stopwatch]::StartNew()
        $syncAcc = New-Object Collections.ArrayList
        $commit = $null
        try { $commit = New-SyncCommit $syncTree $name $syncAcc } catch { Fail $_.Exception.Message }
        if ($RunIdArg -and -not (Test-RunId $RunIdArg)) { Fail "'$RunIdArg' is not a run id" }
        # (MQ_REMOTE_TEST_RUN_ID: a test hook, the run id of the FIRST attempt of a direct run: the tests make two controllers draw one id)
        $runId = if ($RunIdArg) { $RunIdArg } elseif ($env:MQ_REMOTE_TEST_RUN_ID -and (Test-RunId $env:MQ_REMOTE_TEST_RUN_ID)) { $env:MQ_REMOTE_TEST_RUN_ID } else { New-RunId }
        $st.Run = $runId
        # The run's own refs (docs/transport/sync.md, "Sync"): a second run of this worktree, or a retry, pushes its own, so no run can fetch another's code.
        $ref = Get-RunRef $runId
        # what is pushed, to which refs (a run id that was taken by another job is replaced below: the refs follow it)
        $itemsFor = { param([string]$id) @($syncAcc | ForEach-Object { [pscustomobject]@{ Dir = $_.Dir; Commit = $_.Commit; Ref = $(if ($_.Rel) { Get-SubRef $id $_.Rel } else { Get-RunRef $id }); Rel = $_.Rel } }) }
        $pushItems = & $itemsFor $runId
        $subItems = @($pushItems | Where-Object { $_.Rel })
        # the job file lists the submodules pushed for the run (key -> sha): the runner ends the run as infrastructure when one of them is not there as sent
        $subMap = [ordered]@{}
        foreach ($si in $subItems) { $subMap[(Get-SubKey $si.Rel)] = $si.Commit }
        $repoId = Get-RepoId $top
        $owner = Get-NormPath $top
        $clone = Get-CloneDir $top
        Write-Host "remote: worktree '$name', sync commit $($commit.Substring(0, 10)) (HEAD $((git rev-parse --short HEAD)) + local changes), run id $runId"
        if ($subItems.Count) { Write-Host "remote: submodules synced with it: $((@($subItems | ForEach-Object { "$($_.Rel) ($($_.Commit.Substring(0, 10)))" })) -join ', ')" }
        foreach ($sk in @(Get-SkippedSubmodules $syncTree)) { Write-Host "remote: submodule $sk has no checkout here: not synced (its folder stays empty on the machine)" }

        # The folder a machine's runner uses (docs/scheduler.md, "Checkout"): -Checkout says it; else a run of the queue (-Journal) is told by its caller, and a direct run reads its own class
        # entry of the machine (`Checkout = 'per-run'`). Anything the ranking cannot say is the shared folder.
        $ckState = @{ Done = $false; Rank = $null; Class = ''; By = @{} }
        $checkoutOf = {
            param($mm)
            if ($CheckoutArg) { return $CheckoutArg }
            if ($JournalId) { return 'shared' }
            if (-not $ckState.Done) {
                $ckState.Done = $true
                # (-DryRun loads none of the queue's libraries: the class table needs job-lib.ps1; a checkout without it has no class table, hence the shared folder)
                if (-not (Get-Command Import-Ranking -ErrorAction SilentlyContinue)) { try { $jlib = Join-Path $PSScriptRoot 'job-lib.ps1'; if (Test-Path -LiteralPath $jlib) { . $jlib } } catch { } }
                try { $ckState.Rank = Expand-RankingForMachines (Import-Ranking $project.Ranking $project) @($cfg.Machines.Keys | ForEach-Object { $cfg.Machines[$_] }); $ckState.Class = (Get-JobClass $Command $ckState.Rank).Class
                    # (answered for every machine here: the dot-sourced job-lib.ps1 above lives in this call's scope only, so a later call could not run Get-ClassCheckout)
                    foreach ($mo in @($cfg.Machines.Keys | ForEach-Object { $cfg.Machines[$_] })) { $ckState.By["$($mo.Name)"] = Get-ClassCheckout $ckState.Class "$($mo.Name)" $ckState.Rank }
                } catch { $ckState.Rank = $null }
            }
            if ($ckState.Rank -and $ckState.By.ContainsKey("$($mm.Name)")) { $ckState.By["$($mm.Name)"] } else { 'shared' }
        }

        if ($DryRun) {
            foreach ($m in $machines) { Format-Plan $m $name $commit $runId $Command $repoId $owner $clone (& $checkoutOf $m) | ForEach-Object { Write-Host $_ } }
            Exit-With 0
        }

        # The Git LFS objects the pushed commits name (none for a repository that uses no LFS): sent to a machine before anything is pushed or started there.
        $lfs = $null
        try { $lfs = Get-LfsObjects $pushItems } catch { Fail $_.Exception.Message 1 }

        # ---- the job journal: a direct run, one nobody gave a -Journal id, owns an entry; the queue's runs are its entries ----
        $jClass = ''; $jRank = $null
        if ($journaling -and -not $JournalId) {
            [void](Invoke-JournalSweep)
            # the project's class table (os: entries expanded for the machines) gives the entry its class and its preferred machine; a ranking that cannot be read leaves both empty
            try { $jRank = Expand-RankingForMachines (Import-Ranking $project.Ranking $project) @($cfg.Machines.Keys | ForEach-Object { $cfg.Machines[$_] }) } catch { $jRank = $null }
            try { if ($jRank) { $jClass = (Get-JobClass $Command $jRank).Class; if ($jRank.Kinds -is [hashtable]) { $script:JournalKinds = $jRank.Kinds } } } catch { }
            $st.Entry = New-JournalEntry @{ Class = $jClass; Command = $Command; Project = $project.Name; Worktree = (Split-Path $top -Leaf); WorktreeKey = $name }
        }

        # From here to the end the entry is closed on every way out (a Ctrl+C or a throw while it prepares, pushes or starts leaves "stopped", not "queued").
        try {
            # ---- 2. prepare, push, start: the first machine that takes the job ----
            $chosen = $null
            :machines foreach ($m in $machines) {
                $r = Invoke-AgentRetry $m 'prepare' @{ Interactive = $(if ($Interactive -and $m.Os -eq 'windows') { 1 } else { 0 }) }
                if ($r.Code -ne 0 -or $r.Out -notmatch 'RC-OK busy=(.*)') { Write-Host "remote: $($m.Name): cannot reach or prepare (exit $($r.Code)) $($r.Out.Trim()) $($r.Err.Trim())"; continue }
                $busy = $Matches[1].Trim()
                if ($busy -ne 'none' -and -not $IgnoreBusy) { Write-Host "remote: $($m.Name) is flagged busy ($busy); -IgnoreBusy overrides"; continue }
                if ($lfs.Count) {
                    $lr = Sync-LfsObjects $m $lfs
                    if ($lr.Refusal) { Fail $lr.Refusal 1 }
                    if ($lr.Why) { Write-Host "remote: $($m.Name): $($lr.Why)"; continue }
                }
                # A run id that another job took on this machine (two controllers drew one: `start` answers `RC-FAIL run id taken by another job`) is replaced by a new one and the
                # push and the start are made again, up to 4 times; a run id the caller gave (-RunId, the queue's lease) cannot be replaced.
                for ($idTry = 1; $idTry -le 4; $idTry++) {
                $pushed = $false
                $env:GIT_SSH_COMMAND = Get-GitSshCommand $m
                # git-lfs's own pre-push hook must not upload to the machine (its objects went above; over this URL it cannot); every other hook runs as before
                $env:GIT_LFS_SKIP_PUSH = '1'
                # SSH to a machine stalls now and then (a call in four or five): a push that stalls or fails is tried again (the same commit, the same ref: idempotent)
                # before the machine counts as one that did not take the job.
                for ($pushTry = 1; $pushTry -le 3 -and -not $pushed; $pushTry++) {
                    foreach ($url in (Get-PushUrls $m)) {
                        # the worktree's commit and each submodule's, from the repository that holds it (a repeat of one already there is a no-op)
                        $pushCode = 0
                        foreach ($item in $pushItems) {
                            # a push that never ends (a stalled ssh, a prompt) is ended after 300 s and counts as a failed try: nothing in this command waits without a bound
                            $pushLimit = if ("$env:MQ_PUSH_LIMIT_SECONDS" -match '^\d+$') { [int]$env:MQ_PUSH_LIMIT_SECONDS } else { 300 }
                            $gp = Invoke-BoundedProcess 'git' @('-C', $item.Dir, 'push', '-q', '--force', $url, "$($item.Commit):refs/heads/$($item.Ref)") $pushLimit
                            "$($gp.Out)`n$($gp.Err)" -split "`r?`n" | Where-Object { "$_" -notmatch '^\*\*|post-quantum|^\s*$' } | ForEach-Object { Write-Host "  git: $_" }
                            if ($gp.TimedOut) { Write-Host "remote: push to $url did not end within $pushLimit s: ended" }
                            $pushCode = $gp.Code
                            if ($pushCode -ne 0) { if ($item.Rel) { Write-Host "remote: push of submodule $($item.Rel) failed" }; break }
                        }
                        if ($pushCode -eq 0) { $pushed = $true; break }
                        Write-Host "remote: push to $url failed (exit $pushCode; try $pushTry of 3)"
                    }
                    if (-not $pushed -and $pushTry -lt 3) { Start-Sleep -Seconds 3 }
                }
                if (-not $pushed) { continue machines }
                # (a backstop: a job file that cannot be made is a refusal with a result file, never an exception that leaves none)
                try { $job = New-JobFile $m ([ordered]@{ RunId = $runId; Worktree = $name; Ref = $ref; Commit = $commit; Subs = $subMap; Checkout = (& $checkoutOf $m); Command = $Command; RepoId = $repoId; OwnerPath = $owner; Clone = $clone; Interactive = ($Interactive -and $m.Os -eq 'windows'); PollLimit = [Math]::Max(300, $Lost + 120); Env = $EnvPairs; Threads = $Threads; Limit = $Limit; IdleSeconds = $IdleLimit; IdleCpu = $IdleCpu; Lfs = [bool]$lfs.Count }) } catch { Fail $_.Exception.Message 1 }
                $b64 = { param($t) [Convert]::ToBase64String($utf8.GetBytes($t)) }
                # A Windows worker keeps the runner text by its hash (Root\bin\runner-<sha>.ps1): the first call carries only the hash, the size of a poll, and the runner (comments out, gzip: the call is 43.5 KB) goes
                # only when the worker answers RC-NEED-RUNNER. macOS: the runner travels in every start, as base64 of its bytes.
                $rn = Get-RunnerPayload $m
                $startVars = [ordered]@{ RunId = $runId; JobB64 = (& $b64 $job); Interactive = $(if ($Interactive -and $m.Os -eq 'windows') { 1 } else { 0 }) }
                if ($rn.Sha) { $startVars['RunnerSha'] = $rn.Sha } else { $startVars['RunnerB64'] = $rn.B64 }
                # the lease comes before the start: from the moment the runner may be there, the room counts the run (a machine that does not take the job gives it back below)
                Open-RunLease $m $runId $jClass $Command $name
                if ($env:MQ_TEST_THROW_AFTER_LEASE) { throw 'test hook: MQ_TEST_THROW_AFTER_LEASE' }      # test hook (test/remote-local-lease.test.ps1): a throw, as a Ctrl+C is, reaches the finally block below
                # the biggest call (the job and the runner travel in it): SSH stalls on it now and then, so it is asked up to three times (the agent answers a run it started already)
                for ($try = 1; $try -le 3; $try++) {
                    $r = Invoke-Agent $m 'start' $startVars 90
                    if ($r.Code -eq 0 -and $r.Out -match '(?m)^RC-NEED-RUNNER\s*$' -and $rn.Sha) {
                        # nothing was started: the worker has no copy of this runner text yet (the first run of this version, or the copy was removed): the same call again, with the text
                        $startVars['RunnerB64'] = $rn.B64
                        $r = Invoke-Agent $m 'start' $startVars 90
                    }
                    if ($r.Code -ne 255) { break }
                    Write-Host "remote: $($m.Name): start did not get through after $($r.Secs) s ($($r.Err.Trim())); again in 3 s ($try of 3)"
                    Start-Sleep -Seconds 3
                }
                if ($r.Code -ne 0 -or $r.Out -notmatch 'RC-STARTED (\d+)') {
                    Write-Host "remote: $($m.Name): could not start the runner (exit $($r.Code)) $($r.Out.Trim()) $($r.Err.Trim())"
                    if ($r.Out -match 'RC-FAIL run id taken by another job') {
                        # The run folder under this id is ANOTHER job's: it is never stopped from here (a stop would end that run), and its runner's pid is not ours to follow. Our lease is given back.
                        Close-RunLease -Discard
                        if ($RunIdArg -or $idTry -ge 4) { continue machines }
                        $runId = New-RunId; $st.Run = $runId; $ref = Get-RunRef $runId; $pushItems = & $itemsFor $runId
                        Write-Host "remote: $($m.Name): run id taken by another job; trying again as $runId ($idTry of 4)"
                        continue
                    }
                    # a stalled call may have started it all the same (its answer was lost), and so may a start that answered RC-FAIL (the runner was slow to
                    # begin): the run id is never used again, so end it (a no-op when it never started), through the retrying call: a stalled stop would leave it
                    $stopR = Invoke-AgentRetry $m 'stop' @{ RunId = $runId } 60 3 2
                    # The lease is emptied only when the machine says the run was never there (no run folder: nothing started). Any other answer (the call did not get through, the run is
                    # there) may mean a runner that goes on: the lease is closed as a finished run's is, and its record explains the runner to the room for a while (Get-ClosedKeepSeconds).
                    Close-RunLease -Discard:("$($stopR.Out)" -match 'RC-STOPPED no such run')
                    continue machines
                }
                $chosen = $m
                Write-Host ("remote: {0}: synced in {1:N1} s, runner pid {2} started" -f $m.Name, $sync.Elapsed.TotalSeconds, $Matches[1])
                break machines
                }
            }
            if (-not $chosen) { Fail 'no machine took the job (unreachable, busy, push or start failed)' 3 }
            $st.Machine = $chosen.Name
            if ($st.Entry) {
                $jPref = $chosen.Name; try { if ($jRank) { $jPref = (Get-PlacementReason $jClass $chosen.Name @() @{} $jRank '' @()).preferred } } catch { }
                Set-JournalPlacement $st.Entry ([ordered]@{ kind = 'direct'; machine = $chosen.Name; preferred = $jPref; reason = $(if ($MachineGiven) { "-Machine $($MachineNames -join ',') given" } else { "machines config default $($chosen.Name)" }); skipped = @() })
                Add-JournalAttempt $st.Entry $chosen.Name $runId (Join-Path (Get-RemoteLogDir) "$($chosen.Name)-$runId.log") @($runId)
                # what the sample of a direct run needs (Exit-With adds the outcome and the figures): only a run with a class, on the machine it ran on
                if ($jClass -and (Get-Command Add-NeedSample -ErrorAction SilentlyContinue)) {
                    $st.Need = @{ Machine = $chosen.Name; Os = "$($chosen.Os)"; MemGb = $(try { (Get-MachineCapacity (Read-JsonFile (Join-Path (Get-JobsDir) "probe-$($chosen.Name).json")) $chosen $jRank).MemGb } catch { if ($chosen.PSObject.Properties['MemGb']) { $chosen.MemGb } }); Class = $jClass; Command = $Command; Worktree = $top; Config = (Get-NeedKeyConfig $project) }
                }
            }

            # ---- 3. follow it ----
            $w = Wait-Run $chosen $runId
            Exit-With $w.Code $w.Infra $w.Reason $w.PeakMb $w.Usage
        } finally { Close-RunLease; if ($st.Entry -and -not $st.Done) { $st.Done = $true; Complete-JournalEntry $st.Entry $null 'stopped' } }
    } catch {
        if ($_.Exception.Message -ceq 'mq-remote-exit') { return $st.Code }
        throw
    }
}

if ($MyInvocation.InvocationName -ne '.') { exit (Invoke-RemoteMain $args) }
