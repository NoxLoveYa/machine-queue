# mq: the one entry of machine-queue.  mq <job|remote|machine> ...   (docs/config.md)
#   mq job [switches] -- <command>      run a command on a free machine (lib/job-main.ps1, docs/scheduler.md)
#   mq remote [switches] -- <command>   run or follow a command on one machine (lib/remote-main.ps1, docs/transport/mq-remote.md)
#   mq machine <list|probe|add|disable|enable|remove|import> ...   (mq machine help; lib/machine-commands.ps1, docs/machines.md)
# No param block: every argument, switches included, arrives in $args as given (an array is never splatted: Windows PowerShell 5.1
# binds a splatted -p or -- as parameter syntax). Exit codes: 0 done, 1 bad use or failed validation; job and remote add 3 (infrastructure),
# 124 (time limit or hang) and 130 (stopped by hand): the command's own code otherwise.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'      # (a progress record of the first module load would reach a redirected stderr as `#< CLIXML`)

# One process of its own. Called from a PowerShell session (`& bin\mq.ps1 ...`) this script would run in the caller's session: `mq job` moves its location (Set-Location) and a
# `-Fake` or `-SelfTest` run sets environment variables, and they would stay in the caller's shell. So unless this is already a process of its own (started with `-File` on this
# script, as bin\mq.cmd and the queue do) or a process mq started (MQ_LAUNCHED), it starts one: `powershell -NoProfile -ExecutionPolicy Bypass -File mq.ps1 ...`, with the same
# arguments, and returns its exit code. (The execution policy does not reach this far: a policy that blocks scripts blocks `mq.ps1` itself; call bin\mq.cmd then.)
# The arguments go to that process in MQ_ARGV (lib/mq-argv.ps1: base64 of each, no JSON), not on its command line: Windows PowerShell 5.1 passes arguments to a native command by pasting
# them into one string, which loses an embedded double quote and drops an empty argument. MQ_LAUNCHED holds a nonce, and the child gets it as its only command-line argument: MQ_ARGV is
# read only then, so a sibling that inherits both while the parent waits (another thread, `bin\mq.cmd` with its own arguments) never runs another command's arguments. The child removes
# both variables, so neither reaches the processes it starts.
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\mq-argv.ps1')
$own = [bool]$env:MQ_LAUNCHED
if ($own) {
    $nonce = $env:MQ_LAUNCHED; $packed = $env:MQ_ARGV
    Remove-Item -Path Env:MQ_LAUNCHED, Env:MQ_ARGV -ErrorAction SilentlyContinue
    if ($args.Count -eq 1 -and "$($args[0])" -ceq $nonce) { $args = if ($packed) { @(ConvertFrom-MqArgvPack $packed) } else { @() } }
}
if (-not $own) {
    $cl = @([Environment]::GetCommandLineArgs())
    for ($i = 0; $i -lt $cl.Count - 1; $i++) {
        if ($cl[$i] -match '^-f(i(l(e)?)?)?$') { try { $own = ([IO.Path]::GetFullPath($cl[$i + 1]) -ieq $PSCommandPath) } catch { }; break }
    }
}
if (-not $own) {
    # (a call from a session binds `a,b` as an array and loses `--`: Get-MqSessionArgv gives the arguments as they were typed, as a -File run would see them)
    $sess = Get-MqSessionArgv $args $MyInvocation.Line $MyInvocation.OffsetInLine $PSCommandPath
    if ($sess.Lost) {
        # (stderr, as a plain line: Write-Host here would join the command's stdout, and a redirected error stream would get an error record instead of the text)
        [Console]::Error.WriteLine('mq: PowerShell took the `--` out of this command line and it cannot be put back here. Run it through bin\mq.cmd (or: powershell -NoProfile -File bin\mq.ps1 ...), which keeps every argument as typed.')
        exit 1
    }
    $argv = $sess.Args
    $nonce = [guid]::NewGuid().ToString('N')
    $env:MQ_LAUNCHED = $nonce
    $packed = ConvertTo-MqArgvPack $argv
    $viaCommandLine = $packed.Length -gt 30000      # (an environment variable holds 32,767 characters: a command line that long goes the old way)
    if (-not $viaCommandLine) { $env:MQ_ARGV = $packed }
    $ErrorActionPreference = 'Continue'      # (a caller that redirects 2>&1 must not turn the child's stderr into a terminating error)
    try {
        if ($viaCommandLine) { & ([Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @argv }
        else { & ([Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath $nonce }
    }
    finally { Remove-Item -Path Env:MQ_LAUNCHED, Env:MQ_ARGV -ErrorAction SilentlyContinue }
    exit $LASTEXITCODE
}

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'lib\config.ps1')
. (Join-Path $root 'lib\machines.ps1')

$usage = @'
usage: mq <command> [args]
  job        run a command on a free machine of the queue (mq job -Plan -- <command> shows where)
  remote     run or follow a command on one machine
  machine    list, probe, add, disable, enable, remove and import machines (mq machine help)
  init       write the default project config, for repositories without one (never overwrites)
  desktop    on|off|status: while on, mq job in this repository runs on this controller
  clean      delete old folders, caches and tools on the workers (dry run; -Apply deletes; schedule, -Status)
  tool       install a tool on a worker for a while, list and remove them (mq tool add <machine> <brew|winget|cargo|npm> <name>)
  get        copy a built file or folder back from this worktree's last run (mq get <path> <local folder>)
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
        'init' { . (Join-Path $root 'lib\init.ps1'); $out = @(Invoke-MqInit $rest); $code = [int]$out[-1] }
        'desktop' { . (Join-Path $root 'lib\desktop.ps1'); $out = @(Invoke-MqDesktop $rest); $code = [int]$out[-1] }
        'job' { . (Join-Path $root 'lib\job-main.ps1'); $out = @(Invoke-JobMain $rest); $code = [int]$out[-1] }
        'remote' { . (Join-Path $root 'lib\remote-main.ps1'); $out = @(Invoke-RemoteMain $rest); $code = [int]$out[-1] }
        { $_ -in 'clean', 'tool', 'get' } {
            foreach ($lib in 'remote-lib', 'job-lib', 'job-queue', 'job-prune', 'clean', 'tools', 'get') { . (Join-Path $root "lib\$lib.ps1") }
            $out = @(switch ($sub) { 'clean' { Invoke-CleanMain $rest } 'tool' { Invoke-ToolMain $rest } 'get' { Invoke-GetMain $rest } })
            $code = [int]$out[-1]
        }
        { $_ -in 'help', '--help', '-h' } { Write-Host $usage; $code = 0 }
        default { Write-Host $usage; $code = 1 }
    }
} catch {
    Write-Host "mq: $($_.Exception.Message)"
    $code = 1
}
exit $code
