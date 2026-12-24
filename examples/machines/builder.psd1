# Example of ~/.machine-queue/machines/builder.psd1: a Windows worker reached over ssh. The file name is the machine name.
# Copy it to your machines folder, rename it, edit the copy. `mq machine probe builder` checks it. docs/config.md lists every key.
@{
    # ssh (a worker), local (this controller, for tests and one-box use) or fake (the self test).
    Transport = 'ssh'
    # A Host of ~/.ssh/config: the address, the user and the key live there (examples/ssh-config.example). ssh only.
    Alias = 'builder'
    # windows or macos.
    Os = 'windows'
    # The build root on the machine: repo.git, wt\ (worktrees), run\ (run folders), scratch\, state\.
    Root = 'C:\mq'

    # Capacity. MaxJobs is a cap on jobs at once; the memory and threads a job reserves decide below it. MemGb and Threads
    # win over what the probe reports; without both the machine runs one job at a time.
    MaxJobs = 4; MemGb = 32; Threads = 16; KeepFreeGb = 6

    # Disk (docs/clean.md; the values shown are the defaults): the total of the worktree folders, the days an unused one is
    # kept, and the size of the package caches.
    BudgetGb = 120; KeepDays = 7; CacheGb = 10

    # Optional allow-list of class names, any project. Empty = every class the project's ranking gives this machine.
    Classes = @()
    # Variables the runner sets for every command, and folders it adds to PATH.
    Env = @{}
    PathAppend = @()

    # Keys of this machine that only one project reads: Project = @{ <project name> = @{ ... } }. The core never reads inside.
    Project = @{}

    # A weekly window in the controller's local time, when the machine is expected to be busy or restarting.
    # Maintenance = @(@{ Day = 'Mon'; Time = '05:00'; Minutes = 90; Reason = 'weekly restart' })

    # State. `mq machine disable` and `enable` write these three keys; you can also edit them by hand.
    # Enabled = $false needs a reason. DisabledUntil is ISO 8601 with an offset; '' means until enabled.
    Enabled        = $true
    DisabledUntil  = ''
    DisabledReason = ''
}
