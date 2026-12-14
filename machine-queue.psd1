# The project config of machine-queue itself: its own tests go through its own queue (docs/config.md, docs/scheduler.md).
#   mq job -- powershell -NoProfile -File test\run.ps1      # any Windows worker
#   mq job -- bash test/run.sh                               # a macOS worker
# The classes live in dev/ranking.psd1; a worker of the right OS takes them by its os: entry, so no machine name is written here.
@{
    Name = 'machine-queue'
    Ranking = 'dev/ranking.psd1'
    Classify = @(
        @{ Match = '(^|\s)bash\s+\S*run\.sh(\s|$)'; Class = 'shell-test'; Reason = 'the shell tests need macOS' }
        @{ Match = '(^|\s)bash\s+\S*fault-mac\.test\.sh(\s|$)'; Class = 'shell-fault'; Reason = 'the macOS fault-injection suite' }
        @{ Match = 'fault\.test\.ps1(\s|$)'; Class = 'fault'; Reason = 'the fault-injection suite (a worker to itself)' }
        @{ Match = 'run\.ps1(\s|$)'; Class = 'test'; Reason = 'the PowerShell tests' }
    )
}