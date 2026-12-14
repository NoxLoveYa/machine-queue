# mq: the one entry of machine-queue.  mq <job|remote|machine> ...   (docs/config.md)
#   mq machine list [--json]
#   mq machine probe [<name>...] [--json]
# No param block: every argument, switches included, arrives in $args as given (an array is never splatted: Windows PowerShell 5.1
# binds a splatted -p or -- as parameter syntax). Exit codes: 0 done, 1 bad use or failed validation; job and remote add 3 and 124 later.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'lib\config.ps1')
. (Join-Path $root 'lib\machines.ps1')

$usage = @'
usage: mq <command> [args]
  machine    list the machines and check their config (mq machine help)
  job        run a command on a free machine (not built yet in this version)
  remote     talk to one machine (not built yet in this version)
'@

$sub = if ($args.Count) { "$($args[0])" } else { '' }
$rest = if ($args.Count -gt 1) { [string[]]$args[1..($args.Count - 1)] } else { [string[]]@() }
try {
    switch ($sub) {
        'machine' { $code = Invoke-MachineMain $rest }
        { $_ -in 'job', 'remote' } { Write-Host "mq ${sub}: not built yet in this version"; $code = 1 }
        { $_ -in 'help', '--help', '-h' } { Write-Host $usage; $code = 0 }
        default { Write-Host $usage; $code = 1 }
    }
} catch {
    Write-Host "mq: $($_.Exception.Message)"
    $code = 1
}
exit $code
