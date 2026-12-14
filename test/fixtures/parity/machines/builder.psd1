# The worker `builder` of the parity corpus: Windows, fixed capacity. Nothing here is read from a real machine.
@{
    Transport = 'ssh'; Alias = 'builder'; Os = 'windows'; Root = 'C:\mq'
    MaxJobs = 4; KeepFreeGb = 6; TestThreads = 16; MemGb = 32; Threads = 32
}