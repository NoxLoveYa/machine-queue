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
# The arguments go to that process as base64 JSON in MQ_ARGV, not on its command line: Windows PowerShell 5.1 passes arguments to a native command by pasting them into one string, which
# loses an embedded double quote and drops an empty argument. The child reads MQ_ARGV and removes it, and removes MQ_LAUNCHED too, so neither reaches the processes it starts.
$own = [bool]$env:MQ_LAUNCHED
if ($own) {
    $packed = $env:MQ_ARGV
    Remove-Item -Path Env:MQ_LAUNCHED, Env:MQ_ARGV -ErrorAction SilentlyContinue
    if ($packed) {
        # (Windows PowerShell 5.1 gives the parsed list as one object, PowerShell 7 item by item: both are flattened to the strings)
        $parsed = ConvertFrom-Json ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($packed)))
        $args = @(foreach ($a in @($parsed)) { if ($a -is [array]) { foreach ($b in $a) { "$b" } } else { "$a" } })
    }
}
if (-not $own) {
    $cl = @([Environment]::GetCommandLineArgs())
    for ($i = 0; $i -lt $cl.Count - 1; $i++) {
        if ($cl[$i] -match '^-f(i(l(e)?)?)?$') { try { $own = ([IO.Path]::GetFullPath($cl[$i + 1]) -ieq $PSCommandPath) } catch { }; break }
    }
}
if (-not $own) {
    $env:MQ_LAUNCHED = '1'
    $packed = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject ([string[]]@($args | ForEach-Object { "$_" })) -Compress)))
    $viaCommandLine = $packed.Length -gt 30000      # (an environment variable holds 32,767 characters: a command line that long goes the old way)
    if (-not $viaCommandLine) { $env:MQ_ARGV = $packed }
    $ErrorActionPreference = 'Continue'      # (a caller that redirects 2>&1 must not turn the child's stderr into a terminating error)
    try {
        if ($viaCommandLine) { & ([Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @args }
        else { & ([Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath }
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
