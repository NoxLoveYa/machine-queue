# The worker `mini` of the parity corpus: macOS, fixed capacity, a running analysis reserves 16 GB there when the probe does not say.
@{
    Transport = 'ssh'; Alias = 'mini'; Os = 'macos'; Root = '~/mq'
    MaxJobs = 3; KeepFreeGb = 2; MemGb = 24; Threads = 12
    Heavy = @{ MemGb = 16 }
}