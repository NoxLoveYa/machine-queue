# Example of ~/.machine-queue/machines/mini.psd1: a macOS worker reached over ssh (Remote Login on). The file name is the machine name.
@{
    Transport = 'ssh'
    Alias = 'mini'
    Os = 'macos'
    # An absolute path on the Mac, or one under the home folder (~/...).
    Root = '~/mq'

    MaxJobs = 3; MemGb = 24; Threads = 12; KeepFreeGb = 2

    # Heavy: a long analysis the queue should leave room for. Match picks its process by command line, Ignore excludes one kind of it;
    # MemGb and Threads are what it reserves; StateGlob names the file that reports its heap and CPU settings.
    # Heavy = @{ Match = 'analyzer'; Ignore = '--serve'; MemGb = 16; Threads = 6; StateGlob = '~/mq/state/analyzer-*.log' }

    # Variables the runner sets for every command, and folders it adds to PATH (an ssh session reads no shell profile: name the folders of your tools).
    # Env = @{ BUILD_MODE = 'ci' }
    # PathAppend = @('/opt/tools/bin')

    # State. Enabled as it is. To take the machine out for a while, use `mq machine disable mini --for 2h --reason "..."`, or replace the three lines by:
    #   Enabled        = $false
    #   DisabledUntil  = '2030-01-31T14:00:00+01:00'      # ISO 8601 with an offset; '' = until enabled
    #   DisabledReason = 'moved to another desk'           # shown by `mq machine list` and the monitor
    Enabled        = $true
    DisabledUntil  = ''
    DisabledReason = ''
}
