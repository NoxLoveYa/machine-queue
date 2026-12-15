# mq: the one entry of machine-queue.  mq <job|remote|machine> ...   (docs/config.md)
#   mq job [switches] -- <command>      run a command on a free machine (lib/job-main.ps1, docs/scheduler.md)
#   mq remote [switches] -- <command>   run or follow a command on one machine (lib/remote-main.ps1, docs/transport/mq-remote.md)
#   mq machine <list|probe|add|disable|enable|remove|import> ...   (mq machine help; lib/machine-commands.ps1, docs/machines.md)
# No param block: every argument, switches included, arrives in $args as given (an array is never splatted: Windows PowerShell 5.1
# binds a splatted -p or -- as parameter syntax). Exit codes: 0 done, 1 bad use or failed validation; job and remote add 3 (infrastructure),
# 124 (time limit or hang) and 130 (stopped by hand): the command's own code otherwise.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'lib\config.ps1')
. (Join-Path $root 'lib\machines.ps1')

$usage = @'
usage: mq <command> [args]
  job        run a command on a free machine of the queue (mq job -Plan -- <command> shows where)
  remote     run or follow a command on one machine
  machine    list, probe, add, disable, enable, remove and import machines (mq machine help)
'@

$sub = if ($args.Count) { "$($args[0])" } else { '' }
$rest = if ($args.Count -gt 1) { [string[]]$args[1..($args.Count - 1)] } else { [string[]]@() }
try {
    switch ($sub) {
        'machine' {
            # the agent probe, the leases (drain, --now) and the stop of a run come from the transport and the queue
            foreach ($lib in 'remote-lib', 'job-lib', 'job-queue') { . (Join-Path $root "lib\$lib.ps1") }
            $code = Invoke-MachineMain $rest
        }
        'job' { . (Join-Path $root 'lib\job-main.ps1'); $out = @(Invoke-JobMain $rest); $code = [int]$out[-1] }
        'remote' { . (Join-Path $root 'lib\remote-main.ps1'); $out = @(Invoke-RemoteMain $rest); $code = [int]$out[-1] }
        { $_ -in 'help', '--help', '-h' } { Write-Host $usage; $code = 0 }
        default { Write-Host $usage; $code = 1 }
    }
} catch {
    Write-Host "mq: $($_.Exception.Message)"
    $code = 1
}
exit $code
