# `mq tool add | list | remove`: tools installed on a worker for a while (docs/clean.md, "Tools"). The worker records each in <root>\tools\<manager>.<name>
# (its write time = last use: `add` again and a job that starts its program renew it); `mq clean` removes one not used for 7 days.
# Dot-source this file; it defines functions only. It needs what lib/clean.ps1 needs, and lib/clean.ps1.

# '' when the manager and the name may be sent to a machine of $os, else why not. The name goes to the package manager as one argument, never into a command line.
function Get-ToolRefusal([string]$os, [string]$manager, [string]$name) {
    $on = @{ brew = @('macos'); winget = @('windows'); cargo = @('windows', 'macos'); npm = @('windows', 'macos') }
    if (-not $on.ContainsKey($manager)) { return "'$manager' is not a package manager mq knows (brew, winget, cargo, npm)" }
    if ($on[$manager] -notcontains $os) { return "$manager is not used on a $os machine" }
    $ok = $name -cmatch '^[A-Za-z0-9][A-Za-z0-9._+@-]{0,127}\z' -or ($manager -eq 'npm' -and $name -cmatch '^@[a-z0-9][a-z0-9._-]*/[a-z0-9][a-z0-9._-]*\z')
    if (-not $ok) { return "'$name' is not a package name" }
    ''
}
# The ledger entries of a machine: scan items with Name `<manager>.<name>`, `/` written as `~`.
function Get-ToolEntries($m) {
    $r = Invoke-CleanCall $m 'tools' @{} 60
    if ($r.Code -ne 0 -or $r.Out -notmatch '(?m)^RC-OK') { throw (Get-CleanCallError $r) }
    $scan = ConvertFrom-CleanScan $r.Out
    @{ Now = $scan.Now; Items = @($scan.Items | Where-Object { $_.Kind -eq 'tool' }) }
}

function Invoke-ToolMain([string[]]$a = @()) {
    $usage = 'usage: mq tool add <machine> <brew|winget|cargo|npm> <name> | mq tool remove <machine> <manager> <name> | mq tool list [-Machine a,b]'
    $verb = "$($a[0])"
    if ($verb -notin 'add', 'remove', 'list') { Write-Host $usage; return 1 }
    $setup = Get-MqSetup -ProjectDefaults
    $cfg = $setup.Machines
    if ($verb -eq 'list') {
        $names = @()
        if ($a.Count -eq 3 -and $a[1] -eq '-Machine') { $names = @($a[2] -split ',') } elseif ($a.Count -ne 1) { Write-Host $usage; return 1 }
        if (-not $names.Count) { $names = @($cfg.Machines.Keys | Where-Object { $cfg.Machines[$_].Transport -in 'ssh', 'local' }) }
        $code = 0
        foreach ($n in $names) {
            try {
                if ($cfg.Machines.Contains($n)) { $absent = Get-MachineAbsence $cfg.Machines[$n]; if ($absent) { Write-Host "${n}: skipped ($($absent.Reason))"; continue } }
                $t = Get-ToolEntries (Resolve-Machine $cfg $n)
                if (-not $t.Items.Count) { Write-Host "${n}: no tools installed by mq" }
                foreach ($i in $t.Items) {
                    $manager, $pkg = $i.Name -split '\.', 2
                    $left = [Math]::Ceiling($script:CleanToolDays - ($t.Now - $i.Used) / 86400)
                    Write-Host ('{0}: {1,-6} {2,-32} last used {3}, {4}' -f $n, $manager, $pkg.Replace('~', '/'), [DateTimeOffset]::FromUnixTimeSeconds($i.Used).LocalDateTime.ToString('yyyy-MM-dd HH:mm'),
                        $(if ($left -gt 0) { "removed after $left more day(s)" } else { 'the next mq clean -Apply removes it' }))
                }
            } catch { Write-Host "${n}: failed ($(Format-MqOneLine $_.Exception.Message))"; $code = 3 }
        }
        return $code
    }
    if ($a.Count -ne 4) { Write-Host $usage; return 1 }
    $machine = $a[1]; $manager = $a[2]; $name = $a[3]
    $m = Resolve-Machine $cfg $machine
    $absent = Get-MachineAbsence $cfg.Machines[$machine]
    if ($absent) { Write-Host "mq tool: $machine is not available ($($absent.Reason))"; return 1 }
    $why = Get-ToolRefusal $m.Os $manager $name
    if ($why) { Write-Host "mq tool: $why"; return 1 }
    # one clean, prune or tool change of a machine at a time: two package managers at once, or a removal during an install, go wrong
    $dir = Get-JobsDir
    [void](New-Item -ItemType Directory -Force $dir)
    $lock = Enter-PruneLock $dir $machine 200
    if (-not $lock) { Write-Host "mq tool: $machine is being cleaned or pruned by another process: try again when it has ended"; return 3 }
    try {
    if ($verb -eq 'add') {
        Write-Host "${machine}: installing $name with $manager"
        $r = Invoke-CleanCall $m 'tool-add' @{ Manager = $manager; Name = $name } $script:CleanCallSec
        if ($r.Code -ne 0 -or $r.Out -notmatch '(?m)^RC-OK (installed|renewed|present)') { Write-Host "mq tool: $(Get-CleanCallError $r)"; return 3 }
        $done = @{
            installed = "installed; removed $($script:CleanToolDays) days after its last use"
            renewed = "was installed by mq already: renewed for $($script:CleanToolDays) days"
            present = 'was there before mq: not recorded, mq never removes it'
        }[$Matches[1]]
        Write-Host "${machine}: $name $done"
        return 0
    }
    $entry = @((Get-ToolEntries $m).Items | Where-Object { $_.Name -ceq "$manager.$($name.Replace('/', '~'))" })[0]
    if (-not $entry) { Write-Host "mq tool: mq did not install $name with $manager on ${machine}: not removed"; return 1 }
    $items = "tool|$(ConvertTo-CleanB64 $entry.Name)|$($entry.Used)"
    $leased = @(Get-HeldLeases $dir $machine | ForEach-Object { $_.worktree }) -join ','
    $r = Invoke-CleanCall $m 'delete' @{ Leased = $leased; ItemsB64 = (ConvertTo-CleanB64 $items); BudgetSec = $script:CleanDeleteSec }
    $res = if ($r.Out -match '(?m)^D\|tool\|[^|]+\|([^\r\n]*)') { $Matches[1] } else { Get-CleanCallError $r }
    if ($res -eq 'deleted') { Write-Host "${machine}: $name removed"; return 0 }
    if ($res -eq 'gone') { Write-Host "${machine}: $name was not installed any more: its record is removed"; return 0 }
    Write-Host "mq tool: $name not removed: $(if ($res -eq 'busy') { "a job runs on $machine" } else { $res })"
    3
    } finally { $lock.Dispose() }
}
