# Tests of lib/job-needs.ps1 and the cargo preset's key rules (docs/needs.md): the learning key of a command (Get-NeedKey: wrappers, interpreters, paths, the cargo
# rules), the store of samples (needs.json: append, window and age trim, the least recently used entry, the lock, a corrupt file) and the sample the queue leaves at the
# end of an attempt. Every file lives in this run's own temp folder; no network, no machine.
#   powershell -NoProfile -File test\needs.test.ps1
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
. (Join-Path $root 'lib\config.ps1')
. (Join-Path $root 'lib\machines.ps1')
. (Join-Path $root 'lib\job-lib.ps1')
. (Join-Path $root 'lib\job-queue.ps1')
. (Join-Path $root 'lib\job-journal.ps1')
. (Join-Path $root 'lib\job-needs.ps1')

# ---- the key ----
$wtA = 'E:\proj\app-wt-a'; $wtB = 'E:\proj\app-wt-b'
$cfgWin = @{ Os = 'windows'; Presets = @('cargo'); Worktree = $wtA; Wrappers = @('run-in-session.ps1') }
$cfgMac = @{ Os = 'macos'; Presets = @('cargo'); Worktree = '/work/app-wt-a'; Wrappers = @('run-in-session.ps1') }
function Key([object]$cmd, [hashtable]$cfg = $cfgWin) { Get-NeedKey $cmd 'test' 'builder' $cfg }
function Check-Key([string]$what, [object]$cmd, [string]$exact, $family, [hashtable]$cfg = $cfgWin) {
    $k = Key $cmd $cfg
    Assert-Equal $k.Exact $exact "key exact: $what"
    if ($null -ne $family) { Assert-Equal $k.Family $family "key family: $what" }
}

# the three rows of the plan's table, and the wrapper row
Check-Key 'powershell -NoProfile -ExecutionPolicy Bypass -File test\Queue.test.ps1' @('powershell', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 'test\Queue.test.ps1') 'powershell -File test/queue.test.ps1' 'powershell test/queue.test.ps1'
Check-Key 'cargo test -p core --lib --no-fail-fast probe::' @('cargo', 'test', '-p', 'core', '--lib', '--no-fail-fast', 'probe::') 'cargo test -p core --lib probe::' 'cargo test -p core --lib'
Check-Key 'cargo clippy --workspace --tests --target-dir target\dev' @('cargo', 'clippy', '--workspace', '--tests', '--target-dir', 'target\dev') 'cargo clippy --workspace --tests' 'cargo clippy --workspace --tests'
Check-Key 'a configured wrapper through powershell' @('powershell', '-NoProfile', '-File', 'scripts\run-in-session.ps1', 'cargo', 'test', '-p', 'ui', '--test', 'window') 'cargo test -p ui --test window' 'cargo test -p ui --test window'

# interpreters
Check-Key 'pwsh with -NoLogo -NonInteractive is powershell' @('pwsh', '-NoLogo', '-NonInteractive', '-File', 'test\Queue.test.ps1') 'powershell -File test/queue.test.ps1' 'powershell test/queue.test.ps1'
Check-Key 'a full path to powershell.exe' @('C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe', '-NoProfile', '-File', 'test\queue.test.ps1') 'powershell -File test/queue.test.ps1' 'powershell test/queue.test.ps1'
Check-Key 'the script arguments stay in the exact key only' @('powershell.exe', '-File', 'test\queue.test.ps1', '-Name', 'a,b') 'powershell -File test/queue.test.ps1 -Name a,b' 'powershell test/queue.test.ps1'
Check-Key 'bash' @('bash', 'test/run.sh') 'bash test/run.sh' 'bash test/run.sh'
Check-Key '/bin/bash' @('/bin/bash', 'test/run.sh') 'bash test/run.sh' 'bash test/run.sh'
Check-Key "Git's bash.exe" @('C:\Program Files\Git\bin\bash.exe', 'test\run.sh') 'bash test/run.sh' 'bash test/run.sh'
Check-Key 'bash -c has no script: the family is bash' @('bash', '-c', 'make all') 'bash -c make all' 'bash'
Check-Key 'a script through node: the family is the interpreter and the script' @('node', 'dev\leakcheck.mjs', '--history') 'node dev/leakcheck.mjs --history' 'node dev/leakcheck.mjs'
Check-Key 'a script run directly: the family is the script' @('scripts\Run.ps1', '-x') 'scripts/run.ps1 -x' 'scripts/run.ps1'
Check-Key 'a bare executable: the family is the executable' @('ping.exe', '-n', '3', 'host') 'ping.exe -n 3 host' 'ping'
Check-Key 'one string is split on blanks' 'cargo test -p core' 'cargo test -p core' 'cargo test -p core'

# -EncodedCommand: a hash of the text, no family
$enc = Key @('powershell', '-NoProfile', '-EncodedCommand', 'AAAABBBB')
$sha = [Security.Cryptography.SHA256]::Create()
$want = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes('AAAABBBB')) | Select-Object -First 6 | ForEach-Object { '{0:x2}' -f $_ })
Assert-Equal $enc.Exact "powershell -EncodedCommand #$want" 'key: -EncodedCommand is replaced by #<12 hex of the SHA-256 of its text>'
Assert-Equal $enc.Family '' 'key: -EncodedCommand has no family'
Assert-Equal $want.Length 12 'key: the hash is 12 hex digits'
Assert-Equal (Key @('pwsh', '-enc', 'AAAABBBB')).Exact $enc.Exact 'key: -enc is the same -EncodedCommand'
Assert-True ((Key @('powershell', '-EncodedCommand', 'CCCC')).Exact -ne $enc.Exact) 'key: another encoded text is another key'

# paths: \ and /, ./, case of scripts by the machine's OS
Assert-Equal (Key @('powershell', '-File', 'test\a.test.ps1')).Exact (Key @('powershell', '-File', 'test/a.test.ps1')).Exact 'key: \ and / give one key'
Assert-Equal (Key @('bash', './test/run.sh')).Exact 'bash test/run.sh' 'key: a leading ./ goes'
Assert-Equal (Key @('powershell', '-File', 'Test\A.Test.PS1')).Exact 'powershell -File test/a.test.ps1' 'key: script paths are lowercased on a Windows worker'
Assert-Equal (Key @('bash', 'Test/Run.sh') $cfgMac).Exact 'bash Test/Run.sh' 'key: script paths keep their case on a macOS worker'
Assert-Equal (Key @('cargo', 'test', '-p', 'Core') $cfgWin).Exact 'cargo test -p Core' 'key: a package name keeps its case'
Assert-Equal (Key @('powershell', '-File', 'T\A.ps1') @{}).Exact 'powershell -File T/A.ps1' 'key: with no OS known nothing is lowercased'

# two worktrees give one key
$inA = Key @('powershell', '-File', "$wtA\test\x.test.ps1", '-Out', "$wtA\out") $cfgWin
$inB = Key @('powershell', '-File', "$wtB\test\x.test.ps1", '-Out', "$wtB\out") @{ Os = 'windows'; Presets = @('cargo'); Worktree = $wtB }
Assert-Equal $inA.Exact 'powershell -File test/x.test.ps1 -Out out' 'key: a path inside the worktree is relative to it'
Assert-Equal $inB.Exact $inA.Exact 'key: two worktrees of one project give one key'
$nameA = Key @('node', 'dev\x.mjs', '--out', 'E:\o\app-wt-a\r') $cfgWin
$nameB = Key @('node', 'dev\x.mjs', '--out', 'E:\o\app-wt-b\r') @{ Os = 'windows'; Worktree = $wtB }
Assert-Equal $nameA.Exact 'node dev/x.mjs --out E:/o/{wt}/r' 'key: the worktree''s name in a path is {wt}'
Assert-Equal $nameB.Exact $nameA.Exact 'key: ... in both worktrees'
Assert-Equal (Key @('cargo', 'test', '-p', 'core', '--lib') @{ Os = 'windows'; Presets = @('cargo'); Worktree = 'E:\proj\core' }).Exact 'cargo test -p core --lib' 'key: a word that is not a path keeps its name, whatever the worktree is called'
Assert-Equal (Key @('powershell', '-File', 'E:\proj\app-wt-a\a.ps1') @{ Os = 'windows'; Worktree = 'e:\PROJ\app-wt-a' }).Exact 'powershell -File a.ps1' 'key: the worktree path is matched without case on Windows'

# wrappers
Assert-Equal (Key @('scripts/run-in-session.ps1', 'cargo', 'test', '-p', 'ui')).Exact 'cargo test -p ui' 'key: a wrapper run directly'
Assert-Equal (Key @('powershell', '-File', 'scripts\RUN-IN-SESSION.ps1', 'bash', 'test/run.sh')).Exact 'bash test/run.sh' 'key: a wrapper is found by its file name, without case'
Assert-Equal (Key @('powershell', '-File', 'scripts\run-in-session.ps1')).Exact 'powershell -File scripts/run-in-session.ps1' 'key: a wrapper with nothing to run is kept'
Assert-Equal (Key @('powershell', '-File', 'scripts\other.ps1', 'cargo', 'test')).Exact 'powershell -File scripts/other.ps1 cargo test' 'key: a script that is not on the list is part of the key'
$two = @{ Os = 'windows'; Presets = @('cargo'); Wrappers = @('a-wrap.ps1', 'b-wrap.ps1') }
Assert-Equal (Key @('a-wrap.ps1', 'b-wrap.ps1', 'cargo', 'test') $two).Exact 'cargo test' 'key: a wrapper of a wrapper'

# the cargo preset
Check-Key 'cargo: --color, --message-format, -q, -v, -j and --jobs are dropped' @('cargo', 'build', '--color', 'always', '--message-format=json', '-q', '-v', '-j', '8', '--jobs', '4', '--jobs=2', '-j3', '-p', 'core') 'cargo build -p core' 'cargo build -p core'
Check-Key 'cargo: --target-dir=<x> is dropped' @('cargo', 'test', '--target-dir=target\audit', '-p', 'core') 'cargo test -p core' 'cargo test -p core'
Check-Key 'cargo: after -- the words are the test binary''s and stay' @('cargo', 'test', '-p', 'core', '--', '-q', '--nocapture') 'cargo test -p core -- -q --nocapture' 'cargo test -p core'
Check-Key 'cargo: a filter changes the exact key only' @('cargo', 'test', '-p', 'core', '--lib') 'cargo test -p core --lib' 'cargo test -p core --lib'
Check-Key 'cargo: --features changes the exact key only' @('cargo', 'build', '-p', 'core', '--features', 'big') 'cargo build -p core --features big' 'cargo build -p core'
Check-Key 'cargo: --release is in both' @('cargo', 'build', '-p', 'core', '--release') 'cargo build -p core --release' 'cargo build -p core --release'
Check-Key 'cargo: --profile <p> is in both' @('cargo', 'build', '--profile', 'ci', '-p', 'core') 'cargo build --profile ci -p core' 'cargo build -p core --profile ci'
Check-Key 'cargo: packages are sorted in the family, --workspace wins' @('cargo', 'test', '-p', 'b', '--package=a') 'cargo test -p b --package=a' 'cargo test -p a -p b'
Check-Key 'cargo: --workspace' @('cargo', 'clippy', '-p', 'x', '--workspace') 'cargo clippy -p x --workspace' 'cargo clippy --workspace'
Check-Key 'cargo: selectors in a fixed order, test names sorted' @('cargo', 'test', '-p', 'core', '--test', 'b', '--lib', '--test', 'a', '--doc') 'cargo test -p core --test b --lib --test a --doc' 'cargo test -p core --lib --test a --test b --doc'
Check-Key 'cargo: the toolchain stays' @('cargo', '+nightly', 'test', '-p', 'core') 'cargo +nightly test -p core' 'cargo +nightly test -p core'
Check-Key 'cargo: a path to cargo.exe is cargo' @('C:\tools\bin\cargo.exe', 'test', '-p', 'core') 'cargo test -p core' 'cargo test -p core'
Check-Key 'cargo: without the preset nothing is dropped' @('cargo', 'test', '--target-dir', 'x') 'cargo test --target-dir x' 'cargo' @{ Os = 'windows'; Presets = @() }
$f1 = (Key @('cargo', 'test', '-p', 'core', '--lib', 'probe::')); $f2 = (Key @('cargo', 'test', '-p', 'core', '--lib'))
Assert-True ($f1.Exact -ne $f2.Exact -and $f1.Family -eq $f2.Family) 'cargo: a test filter changes only the exact key'
$r1 = (Key @('cargo', 'build', '-p', 'core')); $r2 = (Key @('cargo', 'build', '-p', 'core', '--release'))
Assert-True ($r1.Exact -ne $r2.Exact -and $r1.Family -ne $r2.Family) 'cargo: --release changes both keys'
Assert-Equal (Key @()).Exact '' 'key: no command, no key'

# ---- the store ----
$dir = New-TestRoot
$day = 86400000L; $t0 = 1797000000000L
function New-S([hashtable]$over = @{}) {
    $s = @{ Machine = 'builder'; Os = 'windows'; Class = 'unit'; Command = @('cargo', 'test', '-p', 'core', '--lib'); Config = @{ Presets = @('cargo') }; Outcome = 'ok'; Sec = 30; PeakMb = 800; AvgCores = 1.0; PeakCores = 1.5; CpuSec = 30; Now = $t0 }
    foreach ($k in $over.Keys) { $s[$k] = $over[$k] }
    $s
}
function Get-Store([string]$d) { $p = Join-Path $d 'needs.json'; if (Test-Path -LiteralPath $p) { [IO.File]::ReadAllText($p) | ConvertFrom-Json } else { $null } }

# append
Assert-True (Add-NeedSample $dir (New-S)) 'store: a usable sample is stored'
$st = Get-Store $dir
Assert-Equal $st.schema 'job-needs/1' 'store: schema job-needs/1'
Assert-Equal @($st.entries).Count 2 'store: one entry for the exact key and one for the family key'
$ex = @($st.entries | Where-Object kind -eq 'exact')[0]; $fm = @($st.entries | Where-Object kind -eq 'family')[0]
Assert-Equal $ex.key 'cargo test -p core --lib' 'store: the exact entry''s key'
Assert-Equal $fm.key 'cargo test -p core --lib' 'store: the family entry''s key'
Assert-Equal "$($ex.machine)/$($ex.class)/$($ex.used)" "builder/unit/$t0" 'store: machine, class and the last use'
$s0 = @($ex.samples)[0]
Assert-Equal "$($s0.t)/$($s0.outcome)/$($s0.sec)/$($s0.peakMemMb)/$($s0.avgCores)/$($s0.peakCores)/$($s0.cpuSec)" "$t0/ok/30/800/1/1.5/30" 'store: the sample''s fields'
[void](Add-NeedSample $dir (New-S @{ Now = ($t0 + 1000); PeakMb = 900 }))
$st = Get-Store $dir
Assert-Equal @(@($st.entries | Where-Object kind -eq 'exact')[0].samples).Count 2 'store: a second sample of the same key joins the same entry'
# another command of the same family: a new exact entry, the family entry grows
[void](Add-NeedSample $dir (New-S @{ Now = ($t0 + 2000); Command = @('cargo', 'test', '-p', 'core', '--lib', 'probe::') }))
$st = Get-Store $dir
Assert-Equal @($st.entries).Count 3 'store: a filter makes an exact entry of its own'
Assert-Equal @(@($st.entries | Where-Object kind -eq 'family')[0].samples).Count 3 'store: ... and the family entry takes the sample too'
# another machine is another entry
[void](Add-NeedSample $dir (New-S @{ Now = ($t0 + 3000); Machine = 'mini'; Os = 'macos' }))
Assert-Equal @(Get-Store $dir).entries.Count 5 'store: the same key on another machine is two more entries (never across machines)'

# which samples count
$d2 = New-TestRoot
Assert-True (-not (Add-NeedSample $d2 (New-S @{ PeakMb = 0 }))) 'store: no measured peak, no sample'
Assert-True (-not (Add-NeedSample $d2 (New-S @{ Sec = 1.5 }))) 'store: under 2 s, no sample'
Assert-True (-not (Add-NeedSample $d2 (New-S @{ Outcome = 'infra' }))) 'store: an infra attempt never counts'
Assert-True (-not (Add-NeedSample $d2 (New-S @{ Outcome = 'stopped' }))) 'store: a stopped attempt never counts'
Assert-True (-not (Test-Path (Join-Path $d2 'needs.json'))) 'store: nothing was written for them'
[void](Add-NeedSample $d2 (New-S @{ Now = $t0 }))
Assert-True (-not (Add-NeedSample $d2 (New-S @{ Now = ($t0 + 10); Outcome = 'failed'; PeakMb = 300; Sec = 6 }))) 'store: a failed attempt that does not raise the peak is dropped (it must not shrink the estimate)'
Assert-True (Add-NeedSample $d2 (New-S @{ Now = ($t0 + 20); Outcome = 'failed'; PeakMb = 1500 })) 'store: a failed attempt that raises the peak counts'
Assert-True (Add-NeedSample $d2 (New-S @{ Now = ($t0 + 30); Outcome = 'limit'; PeakMb = 2000; Sec = 600 })) 'store: so does a limit stop'
Assert-Equal @(@((Get-Store $d2).entries | Where-Object kind -eq 'exact')[0].samples | ForEach-Object { "$($_.outcome):$($_.peakMemMb)" }) @('ok:800', 'failed:1500', 'limit:2000') 'store: the samples kept, in time order'
Assert-True (-not (Add-NeedSample $d2 (New-S @{ Command = @() }))) 'store: no command, no sample'

# window and age
$d3 = New-TestRoot
1..12 | ForEach-Object { [void](Add-NeedSample $d3 (New-S @{ Now = ($t0 + $_ * 1000); PeakMb = 100 + $_ })) }
$e3 = @((Get-Store $d3).entries | Where-Object kind -eq 'exact')[0]
Assert-Equal @($e3.samples).Count 10 'store: an entry keeps at most 10 samples (Window)'
Assert-Equal @($e3.samples)[0].peakMemMb 103 'store: the oldest two went'
$d4 = New-TestRoot
[void](Add-NeedSample $d4 (New-S @{ Now = $t0; PeakMb = 111 }))
[void](Add-NeedSample $d4 (New-S @{ Now = ($t0 + 29 * $day); PeakMb = 222 }))
Assert-Equal @(@((Get-Store $d4).entries | Where-Object kind -eq 'exact')[0].samples).Count 2 'store: a sample 29 days old stays'
[void](Add-NeedSample $d4 (New-S @{ Now = ($t0 + 31 * $day); PeakMb = 333 }))
Assert-Equal @(@((Get-Store $d4).entries | Where-Object kind -eq 'exact')[0].samples | ForEach-Object { $_.peakMemMb }) @(222, 333) 'store: a sample over 30 days old (MaxAgeDays) goes'
$d4b = New-TestRoot
[void](Add-NeedSample $d4b (New-S @{ Now = $t0; Config = @{ Presets = @('cargo'); Window = 3; MaxAgeDays = 1 } }))
[void](Add-NeedSample $d4b (New-S @{ Now = ($t0 + 2 * $day); Command = @('cargo', 'build'); Config = @{ Presets = @('cargo'); Window = 3; MaxAgeDays = 1 } }))
Assert-True (@((Get-Store $d4b).entries | Where-Object { $_.key -eq 'cargo test -p core --lib' }).Count -eq 0) 'store: an entry whose samples all aged out is dropped, and Window / MaxAgeDays are the project''s when it sets them'

# the least recently used entry goes at 1,000
Assert-Equal $script:NeedDefaults.MaxEntries 1000 'store: the default limit is 1000 entries'
$d5 = New-TestRoot
$entries = foreach ($i in 1..1000) { [ordered]@{ machine = 'builder'; kind = 'exact'; key = "job $i"; class = 'unit'; used = ($t0 + $i * 1000); samples = @([ordered]@{ t = ($t0 + $i * 1000); outcome = 'ok'; sec = 10; peakMemMb = 100; avgCores = 1; peakCores = 1; cpuSec = 10 }) } }
[IO.File]::WriteAllText((Join-Path $d5 'needs.json'), (ConvertTo-Json ([ordered]@{ schema = 'job-needs/1'; entries = @($entries) }) -Depth 6 -Compress))
[void](Add-NeedSample $d5 (New-S @{ Now = ($t0 + 5000 * 1000); Command = @('powershell', '-EncodedCommand', 'ZZZZ') }))
$keys = @((Get-Store $d5).entries | ForEach-Object { $_.key })
Assert-Equal $keys.Count 1000 'store: 1000 entries stay 1000 when one is added'
Assert-True ($keys -notcontains 'job 1' -and $keys -contains 'job 2' -and $keys -contains 'job 1000') 'store: the least recently used entry (the oldest `used`) is the one dropped'
Assert-True ((Get-Item (Join-Path $d5 'needs.json')).Length -lt 1048576) 'store: the file is under 1 MB'
# a read of an entry's use is not needed here: `used` is the last write to the entry
$d5b = New-TestRoot
foreach ($i in 1..6) { [void](Add-NeedSample $d5b (New-S @{ Now = ($t0 + $i * 1000); Command = @('powershell', '-EncodedCommand', "K$i"); Config = @{ MaxEntries = 4 } })) }
Assert-Equal @((Get-Store $d5b).entries).Count 4 'store: MaxEntries is the project''s when it sets it'

# the lock
$d6 = New-TestRoot
$held = New-Object IO.FileStream (Join-Path $d6 'needs.lock'), 'OpenOrCreate', 'ReadWrite', 'None'
$sw = [Diagnostics.Stopwatch]::StartNew()
$got = Add-NeedSample $d6 (New-S @{ LockSeconds = 0.4 })
$waited = $sw.Elapsed.TotalSeconds
$held.Dispose()
Assert-True (-not $got -and -not (Test-Path (Join-Path $d6 'needs.json'))) 'lock: a held lock drops the sample (no failed job, nothing written)'
Assert-True ($waited -ge 0.35 -and $waited -lt 5) "lock: it waited for the lock about as long as it was told to ($([int]($waited * 1000)) ms)"
Assert-True (Add-NeedSample $d6 (New-S)) 'lock: free again, the next sample is stored'
Assert-True (-not (Add-NeedSample (Join-Path $d6 'needs.json') (New-S @{ LockSeconds = 0.2 }))) 'a store folder that is a file: the sample is dropped, nothing throws'

# a corrupt store
$d7 = New-TestRoot
$p7 = Join-Path $d7 'needs.json'
[IO.File]::WriteAllText($p7, '{ this is not json')
$script:NeedWarned = $false
$w1 = Read-NeedStore $d7 3>&1
Assert-True ($null -eq (@($w1) | Where-Object { $_ -isnot [Management.Automation.WarningRecord] })) 'corrupt: the read answers nothing (the class table applies)'
Assert-True ((@($w1) | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Count -eq 1) 'corrupt: one warning'
Assert-True (-not (Test-Path $p7) -and (Test-Path "$p7.bad")) 'corrupt: the file was renamed to needs.json.bad'
[IO.File]::WriteAllText($p7, '{ broken again')
$w2 = Read-NeedStore $d7 3>&1
Assert-True ((@($w2) | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Count -eq 0) 'corrupt: a second one in the same process warns no more'
Assert-True (Add-NeedSample $d7 (New-S)) 'corrupt: the next write starts afresh'
Assert-Equal (Get-Store $d7).schema 'job-needs/1' 'corrupt: ... with a good file'
Remove-Item "$p7.bad" -Force -ErrorAction SilentlyContinue
[IO.File]::WriteAllText($p7, '{"schema":"job-needs/9","entries":[]}')
$script:NeedWarned = $false
[void](Read-NeedStore $d7 3>$null)
Assert-True ((Test-Path "$p7.bad") -and -not (Test-Path $p7)) 'corrupt: another schema is moved aside too'
Assert-True ($null -eq (Read-NeedStore (New-TestRoot))) 'a folder with no store reads as none'

# the read is cached by the file's write time
$d8 = New-TestRoot
[void](Add-NeedSample $d8 (New-S))
$a = Read-NeedStore $d8; $b = Read-NeedStore $d8
Assert-True ([object]::ReferenceEquals($a, $b)) 'read: the second read of an unchanged file is the cached object'
[void](Add-NeedSample $d8 (New-S @{ Now = ($t0 + 1000); PeakMb = 999 }))
$c2 = Read-NeedStore $d8
Assert-True (-not [object]::ReferenceEquals($a, $c2) -and @(@($c2.entries)[0].samples).Count -eq 2) 'read: a write is seen by the next read'

# ---- the sample at the end of an attempt (Invoke-JobQueue) ----
$rankingFile = Join-Path $PSScriptRoot 'fixtures\ranking.psd1'
$mach = { param($name, $os) $r = @{ Transport = 'ssh'; Alias = $name; Os = $os; Root = $(if ($os -eq 'windows') { 'C:\mq' } else { '~/mq' }); MaxJobs = 4; MemGb = 32; Threads = 32 }; New-MachineObject $name $r (Test-MachineConfig $name $r) $false }
$mBuilder = & $mach 'builder' 'windows'
$rk = Import-Ranking $rankingFile
$rk.Presets = @('cargo'); $rk.NeedKey = @{ Wrappers = @('run-in-session.ps1') }
$mDesk = New-DispatcherMachine $rk 'C:\work\app'
$exr = Expand-RankingForMachines $rk @($mBuilder)
$pUp = { $n = [DateTime]::UtcNow.Ticks; [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 32; CpuPct = 5; Busy = 'none'; Ac = 'yes'; Runners = 0; Time = $n; DownSince = 0 } }
function Invoke-Loop([string]$name, [object]$result, [string[]]$command = @('cargo', 'test', '-p', 'core', '--lib')) {
    $qd = Join-Path (New-TestRoot) "q-$name"
    $say = { param($s) }
    $att = { param($m, $cmd, $ticket, $runId, $need, $placement) $result }.GetNewClosure()
    $ctx = @{ Dir = $qd; Worktree = "w-$name"; WorktreePath = 'E:\proj\app-wt-a'; Class = 'prepared'; Command = $command; Machines = @($mBuilder, $mDesk); Ranking = $exr; Toolchain = 'R'; Now = { Get-Date }
        Probe = $pUp; Attempt = $att; Say = $say; PollMs = 20; Group = ''; Only = ''; IdleMs = 0; RetryPauseMs = 0; Pinned = @() }
    $code = [int]@(Invoke-JobQueue $ctx)[-1]
    @{ Code = $code; Dir = $qd }
}
$ok = Invoke-Loop 'ok' @{ Code = 0; Abandoned = $false; PeakMb = 1250; PeakCores = 1.4; AvgCores = 1.0; CpuSec = 171.2; RunSec = 184 } @('cargo', 'test', '-p', 'core', '--lib', '--no-fail-fast', 'E:\proj\app-wt-a\x')
$sq = Get-Store $ok.Dir
$sx = if ($sq) { @($sq.entries | Where-Object kind -eq 'exact')[0] } else { $null }
Assert-True ($ok.Code -eq 0 -and $sx -and $sx.machine -eq 'builder' -and $sx.class -eq 'prepared') 'queue: an attempt that ends leaves a sample in needs.json of the jobs folder, on its machine and class'
Assert-Equal $sx.key 'cargo test -p core --lib x' 'queue: its key is the command''s (the cargo rules, a path in the worktree relative)'
$qs = @($sx.samples)[0]
Assert-Equal "$($qs.outcome)/$($qs.sec)/$($qs.peakMemMb)/$($qs.avgCores)/$($qs.peakCores)/$($qs.cpuSec)" 'ok/184/1250/1/1.4/171.2' 'queue: the runner''s figures are the sample''s'
$nm = Invoke-Loop 'nomeasure' @{ Code = 0; Abandoned = $false }
Assert-True ($nm.Code -eq 0 -and $null -eq (Get-Store $nm.Dir)) 'queue: an attempt with no measured peak leaves no sample'
$fl = Invoke-Loop 'failed' @{ Code = 1; Abandoned = $false; PeakMb = 900; RunSec = 30 }
$fe = if (Get-Store $fl.Dir) { @((Get-Store $fl.Dir).entries | Where-Object kind -eq 'exact')[0] } else { $null }
Assert-True ($fl.Code -eq 1 -and $fe -and @($fe.samples)[0].outcome -eq 'failed') 'queue: a failed attempt (exit 1) is a sample with outcome failed'
Assert-Equal (Get-NeedKey @('powershell', '-File', 'T\A.ps1') 'x' $mBuilder @{}).Exact 'powershell -File t/a.ps1' 'key: the OS comes from the machine object when the config has none'
Assert-Equal (Get-NeedKey @('powershell', '-File', 'T\A.ps1') 'x' 'builder' @{}).Exact 'powershell -File T/A.ps1' 'key: a machine given by name says nothing of its OS'

Complete-Tests
