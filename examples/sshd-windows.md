# sshd settings for a Windows worker

`mq` ends every call it makes to a worker by itself (a bounded bootstrap and a watchdog, [transport/calls.md](../docs/transport/calls.md)),
but a session whose client died is still kept by sshd until its time runs out, and sshd counts every open session against
`MaxStartups`. Measured on one Windows worker over 11 hours without these settings: 1,024 sshd and 609 powershell processes
stayed, then new connections were refused (about 1 call in 4 stalled). The macOS worker's lines are in
[sshd-worker.conf](sshd-worker.conf).

Put these three lines in `C:\ProgramData\ssh\sshd_config` (a Windows file, in the worker's OpenSSH for Windows 9.x), before
any `Match` block:

```
ClientAliveInterval 15
ClientAliveCountMax 4
MaxStartups 30:30:100
```

- `ClientAliveInterval` x `ClientAliveCountMax` is how long sshd keeps a session whose client does not answer: 15 x 4 = 1 minute.
- `MaxStartups 30:30:100`: random drops start at 30 pending connections, all are refused at 100.

Apply, in an administrator PowerShell on the worker, after a copy of `sshd_config`:

```
& "$env:SystemRoot\System32\OpenSSH\sshd.exe" -t     # checks the syntax; prints nothing when it is fine
Restart-Service sshd                                  # drops the open SSH sessions: do it with no run going
```

Check for leaks now and then: `(Get-Process sshd*).Count` stays near the number of open runs.

The agent needs PowerShell 5.1 (the one Windows ships), git, and the sshd service running as the user that owns the build root.
`PathAppend` in the machine file names tool folders the runner puts on `PATH` (a tool installed under the user profile is not on
the PATH an ssh session gets): `PathAppend = @('%USERPROFILE%\.cargo\bin')`.
