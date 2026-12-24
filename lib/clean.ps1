# `mq clean`: deletes what nobody needs under the build root of every worker, for all projects (docs/clean.md). The worker's scripts (remote/clean.ps1,
# remote/clean.sh) only list and delete; WHY a thing goes is decided here, the same for both systems.
# Dot-source this file; it defines functions only. It needs config.ps1, machines.ps1, remote-lib.ps1, job-lib.ps1, job-queue.ps1 and job-prune.ps1.
$script:CleanScratchDays = 1          # <root>\tmp\*
$script:CleanRunDays = 14             # <root>\run\*
$script:CleanToolDays = 7             # a tool `mq tool add` installed, after its last use
$script:CleanWarnDays = 3             # a machine not cleaned for this long is warned about
$script:CleanSkewSec = 86400          # clocks further apart than this: nothing goes because of its age
$script:CleanCallSec = 1800           # a scan or a delete call
$script:CleanDeleteSec = 1500         # no new delete on the worker after this: the next run takes the rest

function ConvertTo-CleanB64([string]$s) { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($s)) }
function ConvertFrom-CleanB64([string]$s) { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s)) }
function Format-CleanSize([double]$bytes) {
    $c = [Globalization.CultureInfo]::InvariantCulture
    if ($bytes -ge 1GB) { ($bytes / 1GB).ToString('0.0', $c) + ' GB' } else { [Math]::Ceiling($bytes / 1MB).ToString($c) + ' MB' }
}

# ---- the call ----
# The worker's script: the prelude, the functions of agent.ps1 / agent.sh its header names (one copy of the locks and the worktree delete), then the script.
function Get-CleanScript($m, [System.Collections.IDictionary]$vars) {
    $win = $m.Os -eq 'windows'
    $body = [IO.File]::ReadAllText((Join-Path $script:RemoteDir $(if ($win) { 'clean.ps1' } else { 'clean.sh' })))
    $agent = Join-Path $script:RemoteDir $(if ($win) { 'agent.ps1' } else { 'agent.sh' })
    if ($body -notmatch '(?m)^# agent\.(ps1|sh) functions: ([^\r\n]+)') { throw 'clean: the worker script names no agent functions' }
    $names = @($Matches[2].Trim() -split '\s+')
    if ($win) {
        $ast = [Management.Automation.Language.Parser]::ParseFile($agent, [ref]$null, [ref]$null)
        $all = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $true))
        $functions = foreach ($n in $names) {
            $f = @($all | Where-Object { $_.Name -ceq $n })[0]
            if (-not $f) { throw "clean: agent.ps1 has no function $n" }
            $f.Extent.Text
        }
    } else {
        $text = [IO.File]::ReadAllText($agent).Replace("`r`n", "`n")
        $functions = foreach ($n in $names) {
            $f = [regex]::Match($text, "(?m)^$n\(\) \{.*\}[ \t]*(#.*)?$")
            if (-not $f.Success) { $f = [regex]::Match($text, "(?ms)^$n\(\) \{[ \t]*(#[^\n]*)?\n.*?^\}") }
            if (-not $f.Success) { throw "clean: agent.sh has no function $n" }
            $f.Value
        }
    }
    $out = (New-Prelude $m.Os $vars) + (@($functions) -join "`n") + "`n" + $body
    if ($win) { $out } else { $out.Replace("`r`n", "`n") + "`n# end`n" }
}
function Invoke-CleanCall($m, [string]$action, [System.Collections.IDictionary]$vars = @{}, [int]$timeoutSec = $script:CleanCallSec) {
    $v = [ordered]@{ Action = $action; Root = $m.Root }
    foreach ($k in $vars.Keys) { $v[$k] = $vars[$k] }
    $pa = @(@($m.PathAppend) | Where-Object { $_ })
    if ($pa.Count) { $v['PathAppend'] = $pa -join $(if ($m.Os -eq 'windows') { ';' } else { ':' }) }
    # test hooks (never set outside the tests)
    $h = Get-TestHook 'CLEAN_WAIT_FILE'; if ($h) { $v['TestCleanWaitFile'] = $h }
    $h = Get-TestHook 'CLEAN_PRIORITY_FILE'; if ($h) { $v[$(if ($m.Os -eq 'windows') { 'TestCleanPriorityFile' } else { 'TestCleanNiceFile' })] = $h }
    $h = Get-TestHook 'CLEAN_PATH_FRONT'; if ($h) { $v['JobTestPathFront'] = $h }
    Invoke-RemoteText $m (Get-CleanScript $m $v) $timeoutSec
}
# Why a call gave no answer, in one line.
function Get-CleanCallError($r) {
    $t = if ($r.Out -match '(?m)^RC-FAIL ([^\r\n]*)') { $Matches[1] } else { "$($r.Err)".Trim() }
    Format-MqOneLine "exit $($r.Code): $t"
}
function ConvertFrom-CleanScan([string]$out) {
    $items = New-Object System.Collections.Generic.List[object]
    $now = [long]0; $free = $null
    foreach ($l in ($out -split "`r?`n")) {
        if ($l -match '^NOW\|(\d+)$') { $now = [long]$Matches[1] }
        elseif ($l -match '^FREE\|(\d+)$') { $free = [long]$Matches[1] }
        elseif ($l -match '^E\|(wt|trash|tmp|run|cache|tool)\|([A-Za-z0-9+/=]+)\|(\d+)\|(-?\d+)\|(\w*)\|([A-Za-z0-9+/=]*)$') {
            $items.Add([pscustomobject]@{
                Kind = $Matches[1]; Name = (ConvertFrom-CleanB64 $Matches[2]); Bytes = [long]$Matches[3]; Used = [long]$Matches[4]; State = $Matches[5]
                Extra = (ConvertFrom-CleanB64 $Matches[6]); Why = ''; Note = ''
            })
        }
    }
    @{ Now = $now; Free = $free; Items = @($items.ToArray()) }
}

# ---- the rules ----
# The owner marker the runner wrote into a worktree folder: @{ Path; Controller ('' in an older one) } or $null when it is not one for THIS folder. A marker with no path, another folder's
# name (a hand copy, `name=..\..`) or a relative path makes the folder foreign: it is never touched.
function Read-OwnerMarker([string]$text, [string]$name) {
    $v = @{}
    foreach ($l in ($text -split "`r?`n")) { if ($l -match '^(repo|path|clone|name|controller)=(.*)$') { $v[$Matches[1]] = $Matches[2].Trim() } }
    if (-not ($v.repo -and $v.path -and $v.clone -and "$($v.name)" -ceq $name)) { return $null }
    if ($v.path -notmatch '^([A-Za-z]:\\|\\\\[^\\]+\\[^\\]+)') { return $null }
    @{ Path = $v.path; Controller = "$($v.controller)" }
}
# 'there', 'gone', or 'unknown' when nothing can be concluded: an unplugged drive, a share or a junction's target that is not there, no access.
function Get-ControllerPathState([string]$path) {
    try { [void](Get-Item -LiteralPath $path -Force -ErrorAction Stop); return 'there' }
    catch [System.Management.Automation.ItemNotFoundException] { }
    catch { return 'unknown' }
    try {
        $drive = [IO.Path]::GetPathRoot($path)
        if (-not $drive -or -not (Test-Path -LiteralPath $drive)) { return 'unknown' }
        # the nearest folder of the path that is still there: a junction (to a drive that is not) says nothing about what is behind it
        for ($p = [IO.Path]::GetDirectoryName($path); $p; $p = [IO.Path]::GetDirectoryName($p)) {
            $i = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
            if ($i) { if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { return 'unknown' }; break }
        }
    } catch { return 'unknown' }
    'gone'
}
# Sets Why (the reason it goes, '' = it stays) and Note on every item of a scan. $limit: @{ KeepDays; CacheGb; BudgetGb }. $here: the controller's clock in
# unix seconds; $pathState: path -> 'there' | 'gone' | 'unknown'. Ages are by the worker's own clock.
function Set-CleanPlan($scan, [hashtable]$limit, [long]$here, [scriptblock]$pathState = { param($p) Get-ControllerPathState $p }, [string]$controller = (Get-ControllerName)) {
    $skewed = [Math]::Abs([double]($scan.Now - $here)) -gt $script:CleanSkewSec
    $old = { param($item, $days) (-not $skewed) -and ($scan.Now - $item.Used) -gt $days * 86400 }
    # A folder whose marker names this controller goes when its worktree is gone, by age, or over the budget; only these count towards the budget. One with
    # no name (an older mq wrote it) may be another PC's: its path says nothing here, so it goes by age only. One that names another controller stays.
    $names = $controller, ($controller -replace '/.*$', '')      # (a marker with the computer name alone is ours too)
    $mine = @(); $others = [double]0; $unnamed = 0
    foreach ($i in $scan.Items) {
        $i.Why = ''; $i.Note = $(if ($i.State) { $i.State } else { '' })
        if ($i.State -eq 'link') { continue }
        switch ($i.Kind) {
            'trash' { $i.Why = 'leftover trash' }
            'wt' {
                $mk = Read-OwnerMarker $i.Extra $i.Name
                if (-not $mk) { $i.Note = 'foreign'; continue }
                if ($mk.Controller -and $names -contains $mk.Controller) {
                    $mine += $i
                    if ($i.State -eq 'locked') { continue }
                    $st = & $pathState $mk.Path
                    if ($st -eq 'gone') { $i.Why = "worktree gone ($($mk.Path))"; continue }
                    if ($st -eq 'unknown') { $i.Note = 'unknown path' }
                } else {
                    $others += $i.Bytes
                    if ($mk.Controller) { $i.Note = "belongs to controller $($mk.Controller)"; continue }
                    $unnamed++
                    if ($i.State -eq 'locked') { continue }
                    $i.Note = 'no controller name'
                }
                if (& $old $i $limit.KeepDays) { $i.Why = "not used for $([int][Math]::Floor(($scan.Now - $i.Used) / 86400)) days" }
            }
            'tmp' { if (& $old $i $script:CleanScratchDays) { $i.Why = "scratch older than $($script:CleanScratchDays) day" } }
            'run' {
                if (-not (Test-RunId $i.Name)) { $i.Note = 'not a run folder' }
                elseif ($i.State -ne 'locked' -and (& $old $i $script:CleanRunDays)) { $i.Why = "run older than $($script:CleanRunDays) days" }
            }
            'tool' { if (& $old $i $script:CleanToolDays) { $i.Why = "tool not used for $($script:CleanToolDays) days" } }
        }
    }
    # over the budget (our folders of all projects, a locked one counts): the least recently used go first
    $total = [double]0; foreach ($i in $mine) { if (-not $i.Why) { $total += $i.Bytes } }
    foreach ($i in @($mine | Where-Object { -not $_.Why -and $_.State -ne 'locked' } | Sort-Object Used)) {
        if ($total -le [double]$limit.BudgetGb * 1GB) { break }
        $i.Why = "over the budget of $($limit.BudgetGb) GB"; $total -= $i.Bytes
    }
    $caches = @($scan.Items | Where-Object { $_.Kind -eq 'cache' -and $_.State -ne 'link' })
    $total = [double]0; foreach ($i in $caches) { $total += $i.Bytes }
    foreach ($i in @($caches | Sort-Object Used)) {
        if ($total -le [double]$limit.CacheGb * 1GB) { break }
        $i.Why = "caches over $($limit.CacheGb) GB"; $total -= $i.Bytes
    }
    $scan.Skewed = $skewed; $scan.Others = $others; $scan.Unnamed = $unnamed
}
function Get-CleanLimits($machine) {
    @{
        KeepDays = $(if ($machine.KeepDays) { [double]$machine.KeepDays } else { 7 })
        CacheGb = $(if ($null -ne $machine.CacheGb) { [double]$machine.CacheGb } else { 10 })
        BudgetGb = $(if ($machine.BudgetGb) { [double]$machine.BudgetGb } else { 120 })
    }
}

# ---- one machine ----
function Get-CleanName($item) { if ($item.Kind -eq 'wt') { $item.Name } elseif ($item.Kind -eq 'trash') { "wt/$($item.Name)" } else { "$($item.Kind)/$($item.Name)" } }
function Format-CleanRow($item, [string]$tail) {
    $used = if ($item.Used -gt 0) { [DateTimeOffset]::FromUnixTimeSeconds($item.Used).LocalDateTime.ToString('yyyy-MM-dd HH:mm') } else { '-' }
    '  {0,-44} {1,10}  {2,-16}  {3}' -f (Get-CleanName $item), (Format-CleanSize $item.Bytes), $used, $tail
}
# Scans $machine (a config entry), prints its table and, with -Apply, deletes. @{ Result; Code; Freed (bytes); Free (bytes or $null); Ran }.
function Invoke-CleanMachine($setup, [string]$jobsDir, $machine, [bool]$apply) {
    $name = "$($machine.Name)"
    $skip = { param($why, $code = 0) Write-Host "${name}: skipped ($why)"; @{ Result = "skipped: $why"; Code = $code; Freed = 0; Free = $null; Ran = $false } }
    $absent = Get-MachineAbsence $machine
    if ($absent) { return (& $skip $absent.Reason) }
    try { $m = Resolve-Machine $setup.Machines $name } catch { return (& $skip (Format-MqOneLine $_.Exception.Message) 3) }
    # one clean or prune of a machine at a time (the automatic prune takes the same lock)
    $lock = Enter-PruneLock $jobsDir $name 200
    if (-not $lock) { return (& $skip 'another clean or prune of it is running') }
    try {
        $leased = @(Get-HeldLeases $jobsDir $name | ForEach-Object { $_.worktree }) -join ','
        $r = Invoke-CleanCall $m 'scan' @{ Leased = $leased }
        if ($r.Code -eq 255) { return (& $skip "unreachable: $(Format-MqOneLine $r.Err)") }
        if ($r.Code -ne 0 -or $r.Out -notmatch '(?m)^RC-OK') { return (& $skip "the scan failed, $(Get-CleanCallError $r)" 3) }
        $scan = ConvertFrom-CleanScan $r.Out
        $limit = Get-CleanLimits $machine
        Set-CleanPlan $scan $limit ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
        $go = @($scan.Items | Where-Object { $_.Why })
        $head = "$name ($($m.Os), $($m.Root); keep $($limit.KeepDays) d, budget $($limit.BudgetGb) GB, caches $($limit.CacheGb) GB"
        if ($null -ne $scan.Free) { $head += "; $(Format-CleanSize $scan.Free) free" }
        Write-Host "$head) $(if ($apply) { 'deleting' } else { 'dry run: -Apply deletes' }):"
        if ($scan.Skewed) { Write-Host '  warning: its clock and this one are more than a day apart: nothing goes because of its age' }
        if ($scan.Unnamed) { Write-Host "  $($scan.Unnamed) folder(s) with no controller name in the owner marker (an older mq wrote it): they go by age only" }
        if ($scan.Others) { Write-Host "  not counted in the budget (other controllers' and unnamed folders): $(Format-CleanSize $scan.Others)" }
        $results = @{}; $free = $scan.Free; $ended = $true
        if ($apply -and $go.Count) {
            # trash first (it frees room at once), tools last (they need an idle machine)
            $order = @{ trash = 0; wt = 1; tmp = 2; run = 3; cache = 4; tool = 5 }
            $items = @($go | Sort-Object { $order[$_.Kind] }, Used | ForEach-Object { "$($_.Kind)|$(ConvertTo-CleanB64 $_.Name)|$($_.Used)" }) -join "`n"
            $leased = @(Get-HeldLeases $jobsDir $name | ForEach-Object { $_.worktree }) -join ','
            $d = Invoke-CleanCall $m 'delete' @{ Leased = $leased; ItemsB64 = (ConvertTo-CleanB64 $items); BudgetSec = $script:CleanDeleteSec }
            foreach ($l in ($d.Out -split "`r?`n")) {
                if ($l -match '^D\|(\w+)\|([A-Za-z0-9+/=]+)\|(.*)$') { $results["$($Matches[1])|$(ConvertFrom-CleanB64 $Matches[2])"] = $Matches[3] }
                elseif ($l -match '^FREE\|(\d+)$') { $free = [long]$Matches[1] }
            }
            if ($d.Code -ne 0 -or $d.Out -notmatch '(?m)^RC-OK') { $ended = $false; Write-Host "  the delete did not end, $(Get-CleanCallError $d): the next run goes on" }
        }
        $freed = [long]0; $done = 0; $bad = 0
        foreach ($i in $go) {
            $res = if ($apply) { "$($results["$($i.Kind)|$($i.Name)"])" } else { '' }
            if ($res -eq 'deleted' -or $res -eq 'gone') { $freed += $i.Bytes; $done++ }
            elseif ($apply -and $res -notin 'locked', 'busy', 'changed', 'later') { $bad++ }
            Write-Host (Format-CleanRow $i "$($i.Why)$(if ($res) { " [$res]" } elseif ($apply) { ' [no answer]' })")
        }
        $kept = @($scan.Items | Where-Object { -not $_.Why })
        foreach ($i in @($kept | Where-Object { $_.Note -and $_.Note -ne 'locked' })) {
            $text = @{ foreign = 'foreign (no owner marker), never touched'; link = 'a junction or symlink, never touched'; 'unknown path' = 'unknown: its drive or share is not there'; 'no controller name' = 'no controller name in its marker: goes by age only' }[$i.Note]
            Write-Host (Format-CleanRow $i "kept: $(if ($text) { $text } else { $i.Note })")
        }
        $bytes = [double]0; foreach ($i in $go) { $bytes += $i.Bytes }
        $keptBytes = [double]0; foreach ($i in $kept) { $keptBytes += $i.Bytes }
        $locked = @($kept | Where-Object { $_.State -eq 'locked' }).Count
        Write-Host "  $($go.Count) to delete ($(Format-CleanSize $bytes)); $($kept.Count) kept ($(Format-CleanSize $keptBytes)$(if ($locked) { ", $locked in use" }))"
        $result = "$done of $($go.Count) deleted, $(Format-CleanSize $freed) freed"
        if ($bad) { $result += ", $bad failed" }
        if (-not $ended) { $result += ', the delete did not end' }
        if ($apply) { Write-Host "  $result$(if ($null -ne $free) { "; $(Format-CleanSize $free) free" })" }
        @{ Result = $result; Code = $(if ($bad -or -not $ended) { 3 } else { 0 }); Freed = $freed; Free = $free; Ran = $ended }
    } finally { $lock.Dispose() }
}

# ---- what is remembered: clean-<machine>.json and clean.log in the jobs folder ----
function Get-CleanStampPath([string]$dir, [string]$machine) { Join-Path $dir "clean-$machine.json" }
# At = the last clean that ran to its end (UTC ticks) and FreedMb; FreeGb and FreeAt = the free disk it saw; Result = the last try's.
function Write-CleanStamp([string]$dir, [string]$machine, $run, [datetime]$nowUtc = [DateTime]::UtcNow) {
    $old = Read-JsonFile (Get-CleanStampPath $dir $machine)
    # ($old.X, not $(if ...): an empty $() would be written as {} by ConvertTo-Json)
    $rec = [ordered]@{ At = $old.At; FreedMb = $old.FreedMb; FreeGb = $old.FreeGb; FreeAt = $old.FreeAt; Tried = $nowUtc.Ticks; Result = (Format-MqOneLine $run.Result) }
    if ($run.Ran) { $rec.At = $nowUtc.Ticks; $rec.FreedMb = [Math]::Round($run.Freed / 1MB, 1) }
    if ($null -ne $run.Free) { $rec.FreeGb = [Math]::Round($run.Free / 1GB, 1); $rec.FreeAt = $nowUtc.Ticks }
    Write-AtomicText (Get-CleanStampPath $dir $machine) ($rec | ConvertTo-Json -Compress)
}
# The warnings of the enabled workers: not cleaned for CleanWarnDays, or under MinFreeGb (by the newer of the last clean and the last probe).
function Get-CleanWarnings([string]$dir, $machines, $ranking, [datetime]$nowUtc = [DateTime]::UtcNow) {
    foreach ($m in @($machines | Where-Object { $_.Transport -in 'ssh', 'local' })) {
        if (Get-MachineAbsence $m) { continue }
        $st = Read-JsonFile (Get-CleanStampPath $dir $m.Name)
        $at = if ($st) { ConvertTo-PruneTime $st.At }
        if (-not $at) { "$($m.Name) was never cleaned" }
        elseif (($nowUtc - $at).TotalDays -ge $script:CleanWarnDays) { "$($m.Name) not cleaned for $([int][Math]::Floor(($nowUtc - $at).TotalDays)) days" }
        $free = if ($st) { ConvertTo-BoundedNumber $st.FreeGb 0 1e9 }
        $freeAt = if ($st) { ConvertTo-PruneTime $st.FreeAt }
        $file = Join-Path $dir "probe-$($m.Name).json"
        $probe = Read-JsonFile $file
        if ($probe -and $probe.Ok -and (-not $freeAt -or (Get-Item -LiteralPath $file -ErrorAction SilentlyContinue).LastWriteTimeUtc -gt $freeAt)) { $free = ConvertTo-BoundedNumber $probe.FreeGb 0 1e9 }
        $min = Get-MachineMinFreeGb $m $ranking
        if ($null -ne $free -and $free -lt $min) { "$($m.Name) has $free GB free (MinFreeGb $min)" }
    }
}
# `mq job`'s one line, only where `mq clean` has run (a stamp in the jobs folder). Never throws.
function Write-CleanWarning([string]$dir, $machines, $ranking) {
    try {
        if (-not (Test-Path -Path (Join-Path $dir 'clean-*.json'))) { return }
        $w = @(Get-CleanWarnings $dir $machines $ranking)
        if ($w.Count) { Write-Host "job: warning: disk cleanup: $($w -join '; ') (mq clean -Status)" }
    } catch { }
}

# ---- the scheduled task ----
function Get-CleanTaskName { if ($env:MQ_CLEAN_TASK) { $env:MQ_CLEAN_TASK } else { 'machine-queue clean' } }
# A per-user task: `mq clean -Apply` every $hours hours under `conhost --headless` (no console window at all). Missed runs start when they can, on battery too,
# and never two at once. The machines and jobs folders of this shell travel on the command line (a task does not see its variables).
function Register-CleanTask([int]$hours) {
    $mq = Join-Path (Split-Path -Parent $PSScriptRoot) 'bin\mq.ps1'
    $line = "--headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$mq`" clean -Apply"
    if ($env:MQ_MACHINES) { $line += " -MachinesPath `"$([IO.Path]::GetFullPath($env:MQ_MACHINES).TrimEnd('\'))`"" }
    if ($env:MQ_JOBS_DIR) { $line += " -JobsDir `"$([IO.Path]::GetFullPath($env:MQ_JOBS_DIR).TrimEnd('\'))`"" }
    if ($env:MQ_SSH) { $line += " -Ssh `"$($env:MQ_SSH)`"" }
    $action = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument $line -WorkingDirectory $HOME
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Hours $hours)
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 3) -Hidden
    Register-ScheduledTask -TaskName (Get-CleanTaskName) -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
}

function Show-CleanStatus($setup, [string]$dir, [object[]]$machines) {
    foreach ($m in $machines) {
        $st = Read-JsonFile (Get-CleanStampPath $dir $m.Name)
        $at = if ($st) { ConvertTo-PruneTime $st.At }
        $line = if ($at) { "cleaned $($at.ToLocalTime().ToString('yyyy-MM-dd HH:mm')), $(Format-CleanSize ([double]$st.FreedMb * 1MB)) freed" } else { 'never cleaned' }
        $free = if ($st -and $null -ne $st.FreeGb) { "$($st.FreeGb) GB free at $((ConvertTo-PruneTime $st.FreeAt).ToLocalTime().ToString('yyyy-MM-dd HH:mm'))" } else { 'free disk unknown' }
        if (-not (Get-MachineAbsence $m)) {
            # the free disk now, when the machine answers
            try {
                $r = Invoke-CleanCall (Resolve-Machine $setup.Machines $m.Name) 'tools' @{} 60
                if ($r.Code -eq 0 -and $r.Out -match '(?m)^FREE\|(\d+)') { $free = "$(Format-CleanSize ([double]$Matches[1])) free" }
            } catch { }
        } else { $free = "$((Get-MachineAbsence $m).Reason)" }
        Write-Host "$($m.Name): $line; $free"
        if ($st -and $st.Result -and "$($st.Tried)" -ne "$($st.At)") { Write-Host "  last try $((ConvertTo-PruneTime $st.Tried).ToLocalTime().ToString('yyyy-MM-dd HH:mm')): $($st.Result)" }
    }
    $task = Get-ScheduledTask -TaskName (Get-CleanTaskName) -ErrorAction SilentlyContinue
    if ($task) {
        $info = $task | Get-ScheduledTaskInfo
        Write-Host "schedule: every $(("$($task.Triggers[0].Repetition.Interval)" -replace '^PT', '').ToLowerInvariant()), next run $($info.NextRunTime), last run $($info.LastRunTime) (result $($info.LastTaskResult))"
    } else { Write-Host 'schedule: none (mq clean schedule)' }
    foreach ($w in @(Get-CleanWarnings $dir $machines $null)) { Write-Host "WARNING: $w" }
}

# ---- the command ----
function Invoke-CleanMain([string[]]$a = @()) {
    $apply = $false; $status = $false; $names = @(); $verb = ''; $hours = 6
    for ($i = 0; $i -lt $a.Count; $i++) {
        switch -Regex ($a[$i]) {
            '^-Apply$' { $apply = $true }
            '^-Status$' { $status = $true }
            '^-Machine$' { $i++; $names += @("$($a[$i])" -split ',' | Where-Object { $_ }) }
            '^-EveryHours$' { $i++; $n = 0; if (-not [int]::TryParse("$($a[$i])", [ref]$n) -or $n -lt 1 -or $n -gt 168) { Write-Host 'mq clean: -EveryHours wants a whole number from 1 to 168'; return 1 }; $hours = $n }
            # (the scheduled task's: the folders of the shell that made it)
            '^-MachinesPath$' { $i++; $env:MQ_MACHINES = "$($a[$i])" }
            '^-JobsDir$' { $i++; $env:MQ_JOBS_DIR = "$($a[$i])" }
            '^-Ssh$' { $i++; $env:MQ_SSH = "$($a[$i])" }
            '^(schedule|unschedule)$' { $verb = $a[$i] }
            default { Write-Host "mq clean: unknown argument $($a[$i])"; Write-Host 'usage: mq clean [-Machine a,b] [-Apply] | mq clean -Status | mq clean schedule [-EveryHours 6] | mq clean unschedule'; return 1 }
        }
    }
    if ($verb -eq 'schedule') {
        Register-CleanTask $hours
        Write-Host "scheduled task '$(Get-CleanTaskName)': mq clean -Apply every $hours h, from $(Split-Path -Parent $PSScriptRoot) (first run in 5 minutes)"
        return 0
    }
    if ($verb -eq 'unschedule') {
        if (-not (Get-ScheduledTask -TaskName (Get-CleanTaskName) -ErrorAction SilentlyContinue)) { Write-Host "no scheduled task '$(Get-CleanTaskName)'"; return 0 }
        Unregister-ScheduledTask -TaskName (Get-CleanTaskName) -Confirm:$false -ErrorAction Stop
        Write-Host "scheduled task '$(Get-CleanTaskName)' removed"
        return 0
    }
    $setup = Get-MqSetup -ProjectDefaults
    $dir = Get-JobsDir
    [void](New-Item -ItemType Directory -Force $dir)
    $all = @($setup.Machines.Machines.Keys | ForEach-Object { $setup.Machines.Machines[$_] } | Where-Object { $_.Transport -in 'ssh', 'local' -or $_.State -eq 'invalid' })
    $unknown = @($names | Where-Object { -not $setup.Machines.Machines.Contains($_) })
    if ($unknown.Count) { Write-Host "mq clean: no machine '$($unknown -join "', '")'"; return 1 }
    $machines = @($all | Where-Object { -not $names.Count -or $names -contains $_.Name })
    if (-not $machines.Count) { Write-Host 'mq clean: no worker machine'; return 1 }
    if ($status) { Show-CleanStatus $setup $dir $machines; return 0 }
    # the limits come from the machine files, never the current project's MachineDefaults: the scheduled run stands in no project
    $files = Get-MachinesConfig -Path (Get-MachinesPath) -DispatcherName $setup.Project.Dispatcher.Name
    $code = 0
    foreach ($m in $machines) {
        try { $run = Invoke-CleanMachine $setup $dir $files.Machines[$m.Name] $apply }
        catch { Write-Host "$($m.Name): failed ($(Format-MqOneLine $_.Exception.Message))"; $run = @{ Result = "failed: $($_.Exception.Message)"; Code = 3; Freed = 0; Free = $null; Ran = $false } }
        if ($run.Code) { $code = $run.Code }
        if ($apply) {
            Write-CleanStamp $dir $m.Name $run
            Add-PruneLogLine $dir "$($m.Name): $($run.Result)$(if ($null -ne $run.Free) { ", $(Format-CleanSize $run.Free) free" })" ([DateTime]::UtcNow) 'clean.log'
        }
    }
    $code
}
