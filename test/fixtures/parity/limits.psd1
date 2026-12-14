# The limits of the fixture project (project.psd1 Limits): the hang rule of every remote run, a limit per class, and a rule that sets one by the command.
@{
    Idle = @{ Seconds = 600; CpuSeconds = 2 }
    Classes = @{
        'gate' = @{ Limit = 1800; Idle = @{ CpuSeconds = 10 } }
        'build' = @{ Limit = 2400 }
    }
    Rules = @(
        @{ Class = 'gate'; Match = '(?i)(^|\s)-Full(\s|$)'; Limit = 2700 }
    )
}