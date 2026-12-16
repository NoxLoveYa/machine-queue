# Example of a project config: machine-queue.psd1 at the top of the project (or .machine-queue\project.psd1).
# MQ_PROJECT_CONFIG names another file. Paths are absolute or relative to this file. Every key is optional. docs/config.md lists them.
@{
    # The project's name (journal, state). Default: the name of the top folder.
    Name = 'app'
    # Short text put in front of the names mq creates on a machine (run tasks, owner marks). Default 'mq'.
    Prefix = 'app'

    # The class table, the limits and the hooks of this project.
    Ranking = '.machine-queue\ranking.psd1'
    Limits  = '.machine-queue\limits.psd1'
    Hooks   = '.machine-queue\hooks.ps1'

    # Built-in presets (lib\presets\<name>.ps1).
    Presets = @('cargo')
    # The class of each kind of cargo command (a kind without an entry gets cargo-<kind>, which the ranking must then have). These are classes of examples/ranking.example.psd1.
    CargoClasses = @{ build = 'build'; release = 'build'; test = 'test'; portable = 'portable'; other = 'other' }

    # How a command gets a class, first match wins. Part: 'all' (the whole command) or 'head' (its first words).
    Classify = @(
        @{ Match = '(?i)^\s*bash\s+test/'; Part = 'head'; Class = 'script-test'; Reason = 'a shell test script' }
    )

    # Toolchain a worker must match, and paths that are never synced to a worker.
    Toolchain    = 'stable'
    SyncDenyPath = @('secrets/*')
    SyncMaxMb    = 200

    # The controller as a machine: its class entries are Fallback or Split. Its Wrapper and Node are set in the user's config.psd1.
    Dispatcher = @{ Name = 'desktop'; Penalty = 60; SplitWaitMinutes = 60; Required = $false }

    # Keys every machine file gets when it does not set them (never Transport, Alias, Os, Root or the state keys), e.g. MachineDefaults = @{ MaxJobs = 2 }.
    # No KeepFreeGb here: the reserve is read per OS (Free.KeepFreeGb of the ranking: macOS 2 GB, Windows 6 GB); a default of 4 GB would leave an 8 GB worker too little.
    MachineDefaults = @{}
}
