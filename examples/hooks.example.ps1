# Example of a project's hooks file (project config key Hooks). It defines any of three functions; a function it does not define is not called. The file is
# dot-sourced once per command; only these three names are taken from it, any other function in it is yours. docs/scheduler.md "Hooks" has the rules.
# Each call runs in a runspace of its own that has only lib/config.ps1 and the cargo preset loaded (not the queue's other functions: a hook that calls a function of
# lib/job-lib.ps1 or lib/machines.ps1 fails there), under a 10-second limit (a call that takes longer is an error, or a refusal for the admission hook). A helper function of
# this file must not be named like a function the core defines (any of lib/*.ps1): the file is then refused, naming it.

# The class of a command that the Classify rules cannot say (what needs code, not a pattern). $Command is the command's words.
# Return $null to pass to the rules. Return @{ Class; Reason; Force } to decide: Force = $true keeps the class when the caller says -Class. Return @{ Warning = '...' } to add
# a warning to the class the rules decide. This hook runs first.
function Get-ProjectJobClass($Command) {
    $text = $Command -join ' '
    if ($text -match 'deploy-tool') { return @{ Class = 'desktop-only'; Reason = 'a tool that only the controller can run' } }
    if ($Command[0] -eq 'cargo' -and $Command[1] -eq 'test' -and $Command -notcontains '-p') { return @{ Warning = 'a bare test run: tests that need local data skip on a worker' } }
    $null
}

# The command as one machine needs it. Runs for every machine, the dispatcher included, before the core's own changes (the bash and cross-compile rewrites).
# $Machine is the machine object (Name, Os, Root, Transport, ...), $Class the class, $Context = @{ Owner = the caller asked for the dispatcher (-Local); Fake = the self test }.
# Return $null to leave the command, or the new command (an array of words).
function Convert-ProjectCommand($Command, $Machine, $Class, $Context) {
    # the dispatcher is this controller: run what may open windows through a wrapper, unless the caller asked for it by hand
    if ($Machine.Name -eq 'desktop' -and -not $Context.Owner -and $Command[0] -eq 'cargo' -and $Command[1] -eq 'test') { return @('powershell', '-NoProfile', '-File', 'tools\run-hidden.ps1') + @($Command) }
    $null
}

# May the dispatcher take $Ticket (a ticket of the queue: Id, Class, Worktree, Command) now? Asked fresh under the dispatcher's admission lock and again just before the
# run, and (cached by you) once a round while a ticket is about to get the dispatcher. Return $true to admit. Return a text (the reason) or $false to refuse: a job that
# was only SPLIT to the dispatcher then waits for the workers again; the offline fallback and -Local still go.
function Test-DispatcherAdmission($Ticket, $Fresh) {
    $busy = Get-Content (Join-Path ([IO.Path]::GetTempPath()) 'shared-slot.txt') -ErrorAction SilentlyContinue
    if ("$busy".Trim()) { return "the shared slot is in use: $busy" }
    $true
}
