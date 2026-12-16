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
function Hash12([string]$text) { $sha = [Security.Cryptography.SHA256]::Create(); -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text)) | Select-Object -First 6 | ForEach-Object { '{0:x2}' -f $_ }) }
Check-Key 'bash -c: its text is a hash, there is no family (the key keeps no command text)' @('bash', '-c', 'make all') "bash -c #$(Hash12 'make all')" ''
Check-Key 'bash -lc is the same kind of command line' @('bash', '-lc', 'make all') "bash -lc #$(Hash12 'make all')" ''
Check-Key 'bash -c: another text is another key' @('bash', '-c', 'make test') "bash -c #$(Hash12 'make test')" ''
Check-Key 'bash -o pipefail -c ...: the option name is not a script' @('bash', '-o', 'pipefail', '-c', 'make all') "bash -o pipefail -c #$(Hash12 'make all')" ''
Check-Key 'powershell -Command: its text is a hash, there is no family' @('powershell', '-NoProfile', '-Command', 'Get-Date', '-Format', 'o') "powershell -Command #$(Hash12 'Get-Date -Format o')" ''
Check-Key 'powershell -c is -Command' @('pwsh', '-c', 'Get-Date') "powershell -Command #$(Hash12 'Get-Date')" ''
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

# M2: families of commands with very different needs stay apart
Check-Key 'cargo: -r is --release' @('cargo', 'build', '-p', 'core', '-r') 'cargo build -p core --release' 'cargo build -p core --release'
Check-Key 'cargo: --manifest-path stays in both keys' @('cargo', 'test', '--manifest-path', 'crates\a\Cargo.toml', '--lib') 'cargo test --manifest-path crates/a/Cargo.toml --lib' 'cargo test --lib --manifest-path crates/a/Cargo.toml'
Check-Key 'cargo: --manifest-path=<p> is the same' @('cargo', 'test', '--manifest-path=crates/a/Cargo.toml', '--lib') 'cargo test --manifest-path=crates/a/Cargo.toml --lib' 'cargo test --lib --manifest-path crates/a/Cargo.toml'
Check-Key 'cargo: --target stays in the family' @('cargo', 'build', '-p', 'core', '--target', 'aarch64-apple-darwin') 'cargo build -p core --target aarch64-apple-darwin' 'cargo build -p core --target aarch64-apple-darwin'
Check-Key 'cargo: --target=<t> is the same, --target-dir is still dropped' @('cargo', 'build', '-p', 'core', '--target=aarch64-apple-darwin', '--target-dir', 'x') 'cargo build -p core --target=aarch64-apple-darwin' 'cargo build -p core --target aarch64-apple-darwin'
Check-Key 'cargo: --exclude names are sorted in the family' @('cargo', 'test', '--workspace', '--exclude', 'zed', '--exclude=alpha') 'cargo test --workspace --exclude zed --exclude=alpha' 'cargo test --workspace --exclude alpha --exclude zed'
Check-Key 'cargo: nextest run' @('cargo', 'nextest', 'run', '-p', 'core') 'cargo nextest run -p core' 'cargo nextest run -p core'
Check-Key 'cargo: nextest list is another family' @('cargo', 'nextest', 'list', '-p', 'core') 'cargo nextest list -p core' 'cargo nextest list -p core'
Check-Key 'cargo: xtask keeps its first word' @('cargo', 'xtask', 'dist', '--release') 'cargo xtask dist --release' 'cargo xtask dist --release'
Check-Key 'cargo: a built-in subcommand takes no second word' @('cargo', 'test', 'probe::', '-p', 'core') 'cargo test probe:: -p core' 'cargo test -p core'
Check-Key 'cargo: package names are compared as they are written (-p Foo is not -p foo)' @('cargo', 'test', '-p', 'foo', '-p', 'Foo') 'cargo test -p foo -p Foo' 'cargo test -p Foo -p foo'
Check-Key 'cargo: test names sort by ordinal comparison too' @('cargo', 'test', '--test', 'b', '--test', 'A') 'cargo test --test b --test A' 'cargo test --test A --test b'
# a relative path is not the worktree's name: only an absolute path gets {wt}
$cfgCore = @{ Os = 'windows'; Presets = @('cargo'); Worktree = 'E:\proj\core' }
Assert-Equal (Key @('bash', 'crates/core/run.sh') $cfgCore).Exact 'bash crates/core/run.sh' 'key: a relative path keeps the name of a folder that is also the worktree''s name'
Assert-Equal (Key @('node', 'tools\core\x.mjs', '--out', 'E:\o\core\r') $cfgCore).Exact 'node tools/core/x.mjs --out E:/o/{wt}/r' 'key: ... while an absolute path outside the worktree gets {wt}'
Assert-Equal (Key @('node', 'x.mjs', '--out=E:\o\core\r') $cfgCore).Exact 'node x.mjs --out=E:/o/{wt}/r' 'key: an absolute path after --opt= gets {wt} too'
# L4: abbreviated -ExecutionPolicy
foreach ($ep in @(@('-ExecutionPolicy', 'Bypass'), @('-ep', 'Bypass'), @('-exe', 'Bypass'), @('-ex', 'Bypass'), @('-executionpolic', 'Bypass'), @('-ExecutionPolicy:Bypass'), @('-ex:Bypass'))) {
    Assert-Equal (Key (@('powershell', '-NoProfile') + $ep + @('-File', 'test\a.ps1'))).Exact 'powershell -File test/a.ps1' "key: $($ep -join ' ') is dropped"
}
Assert-Equal (Key @('powershell', '-e', 'AAAA')).Exact (Key @('powershell', '-EncodedCommand', 'AAAA')).Exact 'key: -e is still -EncodedCommand, not an execution policy'
# L8: privacy
$cfgHome = @{ Os = 'windows'; Presets = @('cargo'); Worktree = 'E:\proj\app'; Home = 'D:\homes\someone' }
Assert-Equal (Key @('node', 'D:\homes\someone\tools\t.js') $cfgHome).Exact 'node ~/tools/t.js' 'key: the home folder is ~'
Assert-Equal (Key @('node', '%USERPROFILE%\tools\t.js', '--cfg=d:\HOMES\SOMEONE\x') $cfgHome).Exact 'node ~/tools/t.js --cfg=~/x' 'key: %USERPROFILE% is ~, and the home folder is found without case on a Windows worker'
Assert-Equal (Key @('node', 'D:\homes\someone2\t.js') $cfgHome).Exact 'node d:/homes/someone2/t.js' 'key: a folder that only starts like the home folder stays (a script path is lowercased on a Windows worker)'
Assert-Equal (Key @('bash', '-c', 'cat D:\homes\someone\.ssh\id') $cfgHome).Exact "bash -c #$(Hash12 'cat ~/.ssh/id')" 'key: a command text is hashed after the home folder became ~'
Assert-True ((Key @('bash', '-c', 'echo secret-token-123')).Exact -notmatch 'secret') 'key: a bash -c text is not in the key'
Assert-True ((Key @('powershell', '-Command', 'echo secret-token-123')).Exact -notmatch 'secret') 'key: a -Command text is not in the key'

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
# (nothing is deleted for its age: the 31-day-old sample stays in the file, the readers do not count it)
Assert-Equal @(@((Get-Store $d4).entries | Where-Object kind -eq 'exact')[0].samples | ForEach-Object { $_.peakMemMb }) @(111, 222, 333) 'store: a sample over 30 days old (MaxAgeDays) is not deleted for its age ...'
$kD4 = @{ Exact = 'cargo test -p core --lib'; Family = 'cargo test -p core --lib' }
Assert-Equal (Get-NeedEstimate (Read-NeedStore $d4) 'builder' $kD4 $null ($t0 + 31 * $day)).Runs 2 'store: ... and the estimate does not count it (the reader filters by the real age: 2 runs)'
foreach ($i in 1..3) { [void](Add-NeedSample $d4 (New-S @{ Now = ($t0 + 31 * $day + $i * 61 * 60000); PeakMb = 400 + $i })) }
Assert-Equal @(@((Get-Store $d4).entries | Where-Object kind -eq 'exact')[0].samples).Count 6 'store: ... and it is still there after three more writes (the window of 10 is not full); only the window pushes a sample out'
$d4b = New-TestRoot
[void](Add-NeedSample $d4b (New-S @{ Now = $t0; Config = @{ Presets = @('cargo'); Window = 3; MaxAgeDays = 1 } }))
[void](Add-NeedSample $d4b (New-S @{ Now = ($t0 + 2 * $day); Command = @('cargo', 'build'); Config = @{ Presets = @('cargo'); Window = 3; MaxAgeDays = 1 } }))
[void](Add-NeedSample $d4b (New-S @{ Now = ($t0 + 2 * $day + 2 * 3600000); Command = @('cargo', 'build'); Config = @{ Presets = @('cargo'); Window = 3; MaxAgeDays = 1 } }))
Assert-True (@((Get-Store $d4b).entries | Where-Object { $_.key -eq 'cargo test -p core --lib' }).Count -eq 2) 'store: an entry whose samples are all older than MaxAgeDays is not deleted for its age (2 entries, exact and family), whatever the hours since'
Assert-True ($null -eq (Get-NeedEstimate (Read-NeedStore $d4b) 'builder' @{ Exact = 'cargo test -p core --lib'; Family = 'cargo test -p core --lib' } @{ Window = 3; MaxAgeDays = 1; MemMarginPct = 20; MemPlusGb = 0.25; MemMinGb = 0.5; CoresMarginPct = 25 } ($t0 + 2 * $day + 2 * 3600000))) 'store: ... and a reader gets no estimate from it (the sample is older than the reader''s MaxAgeDays)'
$d4c = New-TestRoot
foreach ($i in 1..5) { [void](Add-NeedSample $d4c (New-S @{ Now = ($t0 + $i * 1000); PeakMb = 100 + $i; Config = @{ Presets = @('cargo'); Window = 3 } })) }
Assert-Equal @(@((Get-Store $d4c).entries | Where-Object kind -eq 'exact')[0].samples | ForEach-Object { $_.peakMemMb }) @(103, 104, 105) 'store: Window is the project''s when it sets it (the newest 3 of 5)'

# the least recently used entry goes at 1,000
Assert-Equal $script:NeedDefaults.MaxEntries 1000 'store: the default limit is 1000 entries'
$d5 = New-TestRoot
$entries = foreach ($i in 1..1000) { [ordered]@{ machine = 'builder'; kind = 'exact'; key = "job $i"; class = 'unit'; used = ($t0 + $i * 1000); samples = @([ordered]@{ t = ($t0 + $i * 1000); outcome = 'ok'; sec = 10; peakMemMb = 100; avgCores = 1; peakCores = 1; cpuSec = 10 }) } }
[IO.File]::WriteAllText((Join-Path $d5 'needs.json'), (ConvertTo-Json ([ordered]@{ schema = 'job-needs/1'; entries = @($entries) }) -Depth 6 -Compress))
[void](Add-NeedSample $d5 (New-S @{ Now = ($t0 + 5000 * 1000); Command = @('powershell', '-EncodedCommand', 'ZZZZ'); Config = @{ MaxBytes = 1048576 } }))      # (these 1000 entries are 300 KB: the size limit is raised so that this test is about the count)
$keys = @((Get-Store $d5).entries | ForEach-Object { $_.key })
Assert-Equal $keys.Count 1000 'store: 1000 entries stay 1000 when one is added'
Assert-True ($keys -notcontains 'job 1' -and $keys -contains 'job 2' -and $keys -contains 'job 1000') 'store: the least recently used entry (the oldest `used`) is the one dropped'
Assert-True ((Get-Item (Join-Path $d5 'needs.json')).Length -lt 1048576) 'store: the file is under its limit (MaxBytes, here raised to 1 MB)'
Assert-Equal $script:NeedDefaults.MaxBytes 262144 'store: the default size limit is 256 KB'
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

# a corrupt store (not JSON): a read leaves it alone, the next write (it holds the lock) keeps it as .bad and starts afresh
$d7 = New-TestRoot
$p7 = Join-Path $d7 'needs.json'
[IO.File]::WriteAllText($p7, '{ this is not json')
$script:NeedWarned = $false
$w1 = Read-NeedStore $d7 3>&1
Assert-True ($null -eq (@($w1) | Where-Object { $_ -isnot [Management.Automation.WarningRecord] })) 'corrupt: the read answers nothing (the class table applies)'
Assert-True ((@($w1) | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Count -eq 1) 'corrupt: one warning'
Assert-True ((Test-Path $p7) -and -not (Test-Path "$p7.bad")) 'corrupt: a read never renames the file'
[IO.File]::WriteAllText($p7, '{ broken again')
$w2 = Read-NeedStore $d7 3>&1
Assert-True ((@($w2) | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Count -eq 0) 'corrupt: a second one in the same process warns no more'
Assert-True (Add-NeedSample $d7 (New-S)) 'corrupt: the next write goes through'
Assert-True ((Test-Path "$p7.bad") -and [IO.File]::ReadAllText("$p7.bad") -ceq '{ broken again') 'corrupt: ... the file it found is kept as needs.json.bad'
Assert-Equal (Get-Store $d7).schema 'job-needs/1' 'corrupt: ... and the store starts afresh with a good file'
Assert-True ($null -eq (Read-NeedStore (New-TestRoot))) 'a folder with no store reads as none'
# a store with entries that are no list, and a JSON value that is no object, are not stores either
foreach ($junk in '{"schema":"job-needs/1","entries":{"a":1}}', '{"schema":"job-needs/1"}', '[1,2]', 'null', '') {
    $dj = New-TestRoot; [IO.File]::WriteAllText((Join-Path $dj 'needs.json'), $junk)
    Assert-True ((Add-NeedSample $dj (New-S)) -and (Test-Path (Join-Path $dj 'needs.json.bad')) -and (Get-Store $dj).schema -eq 'job-needs/1') "corrupt: '$junk' is kept as .bad and the store starts afresh"
}
$dj = New-TestRoot; [IO.File]::WriteAllText((Join-Path $dj 'needs.json'), '{"schema":"job-needs/1","entries":[]}')
Assert-True ((Add-NeedSample $dj (New-S)) -and -not (Test-Path (Join-Path $dj 'needs.json.bad'))) 'store: an empty list of entries is a good store'

# M1: a schema of another version is read-only: never renamed, never written
$d7b = New-TestRoot
$p7b = Join-Path $d7b 'needs.json'
$other = '{"schema":"job-needs/2","entries":[{"machine":"builder","kind":"exact","key":"x","samples":[]}]}'
[IO.File]::WriteAllText($p7b, $other)
$script:NeedWarned = $false
$w3 = Read-NeedStore $d7b 3>&1
Assert-True ($null -eq (@($w3) | Where-Object { $_ -isnot [Management.Automation.WarningRecord] }) -and (@($w3) | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Count -eq 1) 'schema 2: the read answers nothing, with one warning'
Assert-True ((Test-Path $p7b) -and -not (Test-Path "$p7b.bad") -and [IO.File]::ReadAllText($p7b) -ceq $other) 'schema 2: the read leaves the file exactly as it is, no .bad'
Assert-True (-not (Add-NeedSample $d7b (New-S))) 'schema 2: Add-NeedSample drops the sample'
Assert-True ((Test-Path $p7b) -and -not (Test-Path "$p7b.bad") -and [IO.File]::ReadAllText($p7b) -ceq $other) 'schema 2: ... and leaves the file exactly as it is (the other controller''s store survives)'
# a lock-less reader never renames, even when the file changes between its read and its verdict (the test hook replaces the file in that gap)
$d7c = New-TestRoot; $p7c = Join-Path $d7c 'needs.json'
[IO.File]::WriteAllText($p7c, '{ broken')
$script:NeedHook = { param($n, $a) if ($n -eq 'read') { [IO.File]::WriteAllText($a, '{"schema":"job-needs/1","entries":[]}') } }
$script:NeedWarned = $false
[void](Read-NeedStore $d7c 3>$null)
$script:NeedHook = $null
Assert-True ((Test-Path $p7c) -and -not (Test-Path "$p7c.bad") -and (Get-Store $d7c).schema -eq 'job-needs/1') 'read: a reader without the lock never moves a file, even one replaced by a writer just after it was read'

# H2: a file that exists but cannot be read (held open by a writer) is never overwritten
$d9 = New-TestRoot
foreach ($i in 1..3) { [void](Add-NeedSample $d9 (New-S @{ Now = ($t0 + $i * 1000); Command = @('cargo', 'build', '-p', "c$i") })) }
$p9 = Join-Path $d9 'needs.json'
$before = [IO.File]::ReadAllBytes($p9); $nBefore = @((Get-Store $d9).entries).Count
$held9 = New-Object IO.FileStream $p9, 'Open', 'Write', 'Read, Delete'
try {
    $got9 = Add-NeedSample $d9 (New-S @{ Now = ($t0 + 9000); Command = @('cargo', 'build', '-p', 'late') })
    $rd9 = Read-NeedStore $d9
} finally { $held9.Dispose() }
Assert-True ($nBefore -eq 6) 'busy: three commands with a family each are six entries (the setup)'
Assert-True ($got9 -eq $false) 'busy: Add-NeedSample on a store it cannot read returns $false'
Assert-True (@($rd9.entries).Count -eq 6) 'busy: Read-NeedStore still reads a file that a writer holds open (it opens with every share, so it never blocks that writer)'
Assert-True (([Convert]::ToBase64String([IO.File]::ReadAllBytes($p9))) -ceq ([Convert]::ToBase64String($before)) -and -not (Test-Path "$p9.bad")) 'busy: the file is byte for byte what it was (the six entries remain), no .bad'
Assert-True (Add-NeedSample $d9 (New-S @{ Now = ($t0 + 9000); Command = @('cargo', 'build', '-p', 'late') })) 'busy: free again, the next sample is stored'
Assert-Equal @((Get-Store $d9).entries).Count 8 'busy: ... next to the six it had'

# the rename: a holder that shares no Delete (an older controller, a scan) makes File.Replace fail for a moment, so the writer tries 3 times, 20 ms apart, under its lock
$dRn = New-TestRoot; [void](Add-NeedSample $dRn (New-S)); $pRn = Join-Path $dRn 'needs.json'
$heldRn = New-Object IO.FileStream $pRn, 'Open', 'Read', 'Read'
$script:NeedHook = { param($n, $a) if ($n -eq 'replace' -and $a -eq 2) { $heldRn.Dispose() } }.GetNewClosure()      # the holder lets go before the second try
try { $gotRn = Add-NeedSample $dRn (New-S @{ Now = ($t0 + 1000); PeakMb = 900 }) } finally { $script:NeedHook = $null; $heldRn.Dispose() }
Assert-True $gotRn 'rename: a store that a holder (no Delete share) releases before the second try is written'
Assert-Equal @(@((Get-Store $dRn).entries | Where-Object kind -eq 'exact')[0].samples).Count 2 'rename: ... with the new sample in it'
Assert-True (@(Get-ChildItem $dRn -Filter 'needs.json.*.tmp').Count -eq 0) 'rename: ... and no temp file left'
$beforeRn = [Convert]::ToBase64String([IO.File]::ReadAllBytes($pRn))
$heldRn = New-Object IO.FileStream $pRn, 'Open', 'Read', 'Read'
try { $gotRn2 = Add-NeedSample $dRn (New-S @{ Now = ($t0 + 2000); PeakMb = 950 }) } finally { $heldRn.Dispose() }
Assert-True (-not $gotRn2) 'rename: a holder that stays through all 3 tries drops the sample (no throw)'
Assert-True (([Convert]::ToBase64String([IO.File]::ReadAllBytes($pRn)) -ceq $beforeRn) -and -not (Test-Path "$pRn.bad") -and @(Get-ChildItem $dRn -Filter 'needs.json.*.tmp').Count -eq 0) 'rename: ... the store is byte for byte what it was, no .bad, no temp file'

# the reader: a file it cannot open (held exclusively, as in a rename or a scan) answers with the last store this process read, else nothing; a store that is gone is none
$dRd = New-TestRoot; $pRd = Join-Path $dRd 'needs.json'
[void](Add-NeedSample $dRd (New-S))
$rd1 = Read-NeedStore $dRd
[void](Add-NeedSample $dRd (New-S @{ Now = ($t0 + 1000); PeakMb = 900 }))
$exclRd = New-Object IO.FileStream $pRd, 'Open', 'Read', 'None'
try {
    $rdWarm = Read-NeedStore $dRd
    $script:NeedStoreCache.Remove($pRd)
    $rdCold = Read-NeedStore $dRd
    $coldCached = $script:NeedStoreCache.ContainsKey($pRd)
} finally { $exclRd.Dispose() }
Assert-True ([object]::ReferenceEquals($rd1, $rdWarm)) 'reader: a file busy during a rename answers with the last store this process read, not nothing'
Assert-True ($null -eq $rdCold -and -not $coldCached) 'reader: ... and with nothing when it never read one (the class table applies), caching nothing'
Assert-True (@(@((Read-NeedStore $dRd).entries)[0].samples).Count -eq 2) 'reader: free again, the next read is the new store'
Remove-Item -LiteralPath $pRd
Assert-True ($null -eq (Read-NeedStore $dRd) -and -not $script:NeedStoreCache.ContainsKey($pRd)) 'reader: a store that is gone is none, and is forgotten'

# L1: a poisoned sample (a field that is no number) is dropped, it does not stop every later write, and no .bad is made
function New-FixSample([long]$t, $peak = 500) { [ordered]@{ t = $t; outcome = 'ok'; sec = 10; peakMemMb = $peak; avgCores = 1; peakCores = 1; cpuSec = 10 } }
function New-FixEntry([string]$key, [object[]]$samples, $used = 0, [string]$kind = 'exact') { [ordered]@{ machine = 'builder'; kind = $kind; key = $key; class = 'unit'; used = $used; samples = @($samples) } }
function Write-Fixture([string]$d, [object[]]$entries, $swept = $null) {
    $o = [ordered]@{ schema = 'job-needs/1' }; if ($null -ne $swept) { $o.swept = $swept }; $o.entries = @($entries)
    [IO.File]::WriteAllText((Join-Path $d 'needs.json'), (ConvertTo-Json -InputObject $o -Depth 6 -Compress))
}
$dP = New-TestRoot
$bad1 = New-FixSample ($t0 - 5000) 'abc'; $bad2 = New-FixSample ($t0 - 4000); $bad2.cpuSec = 'x1'; $bad3 = New-FixSample ($t0 - 3000); $bad3.t = 'soon'
Write-Fixture $dP @(
    (New-FixEntry 'cargo test -p core --lib' @($bad1, (New-FixSample ($t0 - 6000) 400), $bad2, $bad3) ($t0 - 1000)),                  # the entry the new sample goes to
    (New-FixEntry 'cargo build' @((New-FixSample ($t0 - 2000) 'abc'), (New-FixSample ($t0 - 2500) 700)) ($t0 - 2000)))                # an entry it does not touch
Assert-True (Add-NeedSample $dP (New-S @{ Now = $t0 })) 'poisoned: a write succeeds on a store with samples whose fields are not numbers'
$pe = @((Get-Store $dP).entries)
Assert-Equal @(@($pe | Where-Object { $_.kind -eq 'exact' -and $_.key -eq 'cargo test -p core --lib' }).samples | ForEach-Object { $_.peakMemMb }) @(400, 800) 'poisoned: the bad samples of the entry it touched are dropped, the good one and the new one stay'
Assert-Equal @(@($pe | Where-Object { $_.key -eq 'cargo build' }).samples | ForEach-Object { "$($_.peakMemMb)" }) @('abc', '700') 'poisoned: an entry it did not touch is left exactly as it was (readers skip the bad sample)'
Assert-True (-not (Test-Path (Join-Path $dP 'needs.json.bad'))) 'poisoned: no .bad is made'
$dP2 = New-TestRoot
Write-Fixture $dP2 @((New-FixEntry '' @((New-FixSample $t0)) 0), (New-FixEntry 'k' @((New-FixSample $t0)) 0 'weird'), $null, 5, (New-FixEntry 'ok key' @((New-FixSample $t0)) 'later')) $t0
Assert-True (Add-NeedSample $dP2 (New-S @{ Now = ($t0 + 1000) })) 'poisoned: entries with no key, another kind, no object or a `used` that is no number do not stop a write'
Assert-Equal @((Get-Store $dP2).entries | ForEach-Object { $_.key } | Sort-Object) @('cargo test -p core --lib', 'cargo test -p core --lib', 'ok key') 'poisoned: only the usable entries are kept'

# no sweep: nothing is deleted for its age, however long the store sat and whatever the writer's clock says; a `swept` / `sweptAt` field of an older version (damaged or not) is ignored and not written back
$dS = New-TestRoot
Write-Fixture $dS @((New-FixEntry 'old job' @((New-FixSample ($t0 - 40 * $day))) ($t0 - 40 * $day))) $t0
[void](Add-NeedSample $dS (New-S @{ Now = ($t0 + 60000) }))
Assert-True (@((Get-Store $dS).entries | Where-Object key -eq 'old job').Count -eq 1) 'no sweep: an untouched entry with only old samples stays at the next write'
[void](Add-NeedSample $dS (New-S @{ Now = ($t0 + 2 * 3600000) }))
Assert-True (@((Get-Store $dS).entries | Where-Object key -eq 'old job').Count -eq 1) 'no sweep: ... and an hour later too, and a year later'
[void](Add-NeedSample $dS (New-S @{ Now = ($t0 + 365 * $day) }))
Assert-True (@((Get-Store $dS).entries | Where-Object key -eq 'old job').Count -eq 1 -and $null -eq (Get-Store $dS).PSObject.Properties['swept'] -and $null -eq (Get-Store $dS).PSObject.Properties['sweptAt']) 'no sweep: ... and the file has no swept / sweptAt field (the one the fixture had is gone)'
$dS2 = New-TestRoot
Write-Fixture $dS2 @((New-FixEntry 'cargo test -p core --lib' @((New-FixSample ($t0 - 40 * $day)), (New-FixSample ($t0 - 1000))) $t0)) $t0
[void](Add-NeedSample $dS2 (New-S @{ Now = ($t0 + 60000) }))
Assert-Equal @(@((Get-Store $dS2).entries | Where-Object kind -eq 'exact')[0].samples).Count 3 'no sweep: the entry of the sample keeps its 40-day-old sample too (readers ignore it)'

# stale temp files of dead writers are removed (under the lock); a live lock holder's file is not ours to touch (the lock excludes it)
$dT = New-TestRoot
[IO.File]::WriteAllText((Join-Path $dT 'needs.json.4242.tmp'), 'half a write')
[IO.File]::WriteAllText((Join-Path $dT 'needs.json.bad'), 'keep me')
[void](Add-NeedSample $dT (New-S))
Assert-True (-not (Test-Path (Join-Path $dT 'needs.json.4242.tmp')) -and (Test-Path (Join-Path $dT 'needs.json.bad'))) 'tmp: a stale needs.json.<pid>.tmp is deleted by the next write, the .bad stays'

# without the fast serializer (pwsh 7, or no System.Web.Extensions) the store is the same
$dF = New-TestRoot
$script:NeedFastJson = $false
try {
    Assert-True ((Add-NeedSample $dF (New-S)) -and (Add-NeedSample $dF (New-S @{ Now = ($t0 + 1000); PeakMb = 900 }))) 'json fallback: two samples are stored with ConvertFrom-Json / ConvertTo-Json'
    Write-Fixture $dF @((New-FixEntry 'p' @((New-FixSample ($t0 - 5000) 'abc'), (New-FixSample ($t0 - 4000) 600)) $t0)) $null
    [void](Add-NeedSample $dF (New-S @{ Now = ($t0 + 2000) }))
} finally { $script:NeedFastJson = $null }
Assert-Equal @(@((Get-Store $dF).entries | Where-Object key -eq 'p').samples | ForEach-Object { "$($_.peakMemMb)" }) @('abc', '600') 'json fallback: ... and an entry it did not touch (with a poisoned sample) is left as it was there too'
Assert-Equal @(@((Get-Store $dF).entries | Where-Object kind -eq 'family')[0].samples).Count 1 'json fallback: a store written by one path is read by the other, the family entry takes the sample'

# the fast serializer really runs on Windows PowerShell 5.1: a PSObject wrapper anywhere in the model made it throw ("circular reference ... PSParameterizedProperty")
# and every write fell back to ConvertTo-Json (200-460 ms under the lock in a fresh process). pwsh 7 has no such assembly and always writes with ConvertTo-Json.
$wantWriter = if ($PSVersionTable.PSEdition -eq 'Desktop') { 'fast' } else { 'fallback' }
$weirdKey = "cargo test -p cr$([char]0xE9)te $([char]::ConvertFromUtf32(0x1F980)) a&b<c>'d`"e\f"
function Test-Writer([string]$what, [scriptblock]$write) {
    $script:NeedLastWriter = ''
    $stored = & $write
    Assert-True ($stored -and $script:NeedLastWriter -ceq $wantWriter) "serializer: $what is written by the $wantWriter writer (got '$script:NeedLastWriter')"
}
$dW = New-TestRoot
Test-Writer 'a first write (no file)' { Add-NeedSample $dW (New-S) }
Test-Writer 'a write to an existing store, the same entries' { Add-NeedSample $dW (New-S @{ Now = ($t0 + 1000); PeakMb = 900 }) }
Test-Writer 'a write that adds entries to it' { Add-NeedSample $dW (New-S @{ Now = ($t0 + 2000); Command = @('cargo', 'build', '-p', 'other') }) }
$dW2 = New-TestRoot
Write-Fixture $dW2 @((New-FixEntry 'untouched' @((New-FixSample ($t0 - 1000))) $t0), (New-FixEntry 'empty' @() $t0)) ($t0 - 2 * 3600000)
Test-Writer 'a write to a store with untouched and empty entries' { Add-NeedSample $dW2 (New-S) }
Assert-Equal @((Get-Store $dW2).entries | ForEach-Object { $_.key } | Sort-Object) @('cargo test -p core --lib', 'cargo test -p core --lib', 'empty', 'untouched') 'serializer: ... and the entries it did not touch are left as they were'
$dW3 = New-TestRoot
Test-Writer 'a write with characters JSON escapes (accents, a surrogate pair, & < > quotes, a backslash)' { Add-NeedSample $dW3 (New-S @{ Key = @{ Exact = $weirdKey; Family = '' } }) }
Assert-True (@((Get-Store $dW3).entries)[0].key -ceq $weirdKey) 'serializer: ... and ConvertFrom-Json reads the key back as it was'
$script:NeedFastJson = $false
try { [void](Add-NeedSample $dW3 (New-S @{ Now = ($t0 + 1000); Key = @{ Exact = $weirdKey; Family = '' } })) } finally { $script:NeedFastJson = $null }
Assert-True (@((Get-Store $dW3).entries).Count -eq 1 -and @((Get-Store $dW3).entries)[0].key -ceq $weirdKey -and @(@((Get-Store $dW3).entries)[0].samples).Count -eq 2) 'serializer: ... and the other writer keeps it (a store from one path is written on by the other)'

# H1: the cost of a write. A store of about 1 MB (700 entries of 10 samples) is cut to the size limit by one write, in well under a second; at the limit a write costs
# about the same. The figures are printed. Two processes writing at the same time both store their sample.
function New-BigFixture([string]$d, $swept, [int]$bytes, [switch]$OldFormat) {
    # the file of a store a write has made (the counter on every sample and entry); -OldFormat: one an older version wrote (no counter: the first write upgrades it)
    $sb = New-Object Text.StringBuilder; [void]$sb.Append('{"schema":"job-needs/1"'); if ($null -ne $swept) { [void]$sb.Append(',"swept":' + $swept) }; [void]$sb.Append(',"entries":[')
    $i = 0
    while ($sb.Length -lt $bytes) {
        $i++; if ($i -gt 1) { [void]$sb.Append(',') }
        $ss = (1..10 | ForEach-Object { '{"t":' + ($t0 + $i * 1000 + $_) + ',"outcome":"ok","sec":120,"peakMemMb":1500,"avgCores":1.25,"peakCores":3.5,"cpuSec":150.5' + $(if (-not $OldFormat) { ',"n":' + ($i * 10 + $_) }) + '}' }) -join ','
        [void]$sb.Append('{"machine":"builder","kind":"exact","key":"cargo test -p crate' + $i + ' --lib probe::filters","class":"unit","used":' + ($t0 + $i * 1000) + $(if (-not $OldFormat) { ',"usedN":' + ($i * 10 + 10) }) + ',"samples":[' + $ss + ']}')
    }
    [void]$sb.Append(']'); if (-not $OldFormat) { [void]$sb.Append(',"seq":' + ($i * 10 + 10)) }; [void]$sb.Append('}'); [IO.File]::WriteAllText((Join-Path $d 'needs.json'), $sb.ToString())
    $i
}
$costs = @()
foreach ($run in 1..3) {
    $dB = New-TestRoot; $nBig = New-BigFixture $dB ($t0 + 700000) 1048576
    $sizeBig = (Get-Item (Join-Path $dB 'needs.json')).Length
    $sw = [Diagnostics.Stopwatch]::StartNew(); $okBig = Add-NeedSample $dB (New-S @{ Now = ($t0 + 800000) }); $ms = $sw.ElapsedMilliseconds
    $costs += $ms
    if ($run -eq 1) {
        $sizeAfter = (Get-Item (Join-Path $dB 'needs.json')).Length
        $stBig = Get-Store $dB; $keys = @($stBig.entries | ForEach-Object { $_.key })
        Assert-True ($sizeBig -ge 1048576 -and $nBig -ge 600) "cost: the fixture is a store of $([int]($sizeBig / 1024)) KB, $nBig entries"
        Assert-True ($okBig -and $sizeAfter -le 262144) "cost: one write cuts it to the size limit ($([int]($sizeAfter / 1024)) KB of 256 KB)"
        Assert-True ($keys -contains 'cargo test -p core --lib' -and $keys -contains "cargo test -p crate$nBig --lib probe::filters" -and $keys -notcontains 'cargo test -p crate1 --lib probe::filters') 'cost: the new entry and the most recently used ones stay, the least recently used go'
        Assert-True (@($stBig.entries).Count -lt $nBig -and @($stBig.entries).Count -gt 100) "cost: and about 150 entries are kept (80% of the limit) ($(@($stBig.entries).Count))"
    }
}
Write-Host "info - Add-NeedSample on a 1 MB store: $($costs -join ', ') ms"
Assert-True (($costs | Measure-Object -Minimum).Minimum -lt 300) "cost: a write to a 1 MB store takes under 300 ms (best of 3: $(($costs | Measure-Object -Minimum).Minimum) ms)"
$dB = New-TestRoot; [void](New-BigFixture $dB ($t0 + 700000) 262000)
$costs2 = @(1..3 | ForEach-Object { $sw = [Diagnostics.Stopwatch]::StartNew(); [void](Add-NeedSample $dB (New-S @{ Now = ($t0 + 800000 + $_ * 1000) })); $sw.ElapsedMilliseconds })
Write-Host "info - Add-NeedSample on a store at its limit: $($costs2 -join ', ') ms"
Assert-True (($costs2 | Measure-Object -Minimum).Minimum -lt 300 -and (Get-Item (Join-Path $dB 'needs.json')).Length -le 262144) "cost: a write to a store at its size limit takes under 300 ms (best of 3: $(($costs2 | Measure-Object -Minimum).Minimum) ms) and keeps it under 256 KB"
$dB = New-TestRoot; [void](New-BigFixture $dB $null 1048576 -OldFormat)
$sw = [Diagnostics.Stopwatch]::StartNew(); $okOld = Add-NeedSample $dB (New-S @{ Now = ($t0 + 800000) }); $msOld = $sw.ElapsedMilliseconds
Write-Host "info - Add-NeedSample on a 1 MB store of the old format (the first write after an older version: it numbers every sample once): $msOld ms"
Assert-True ($okOld -and $msOld -lt 3000 -and (Get-Item (Join-Path $dB 'needs.json')).Length -le 262144) "cost: the first write of an older 1 MB store (it numbers every sample once) takes under 3 s ($msOld ms)"

# two writer processes at once: both store their sample. Each holds the lock until the other is waiting for it, so the lock is contended for sure (no sleeps to guess the timing)
$dC = New-TestRoot
$child = Join-Path $dC 'child.ps1'
Write-TestFile $child @'
param([string]$Lib, [string]$Dir, [string]$Me, [string]$Other)
. $Lib
$flag = @{ waited = $false }
$script:NeedHook = {
    param($n, $a)
    if ($n -eq 'lock-wait') { $flag.waited = $true; [IO.File]::WriteAllText("$Dir\$Me.waiting", 'x') }
    if ($n -eq 'locked' -and -not $flag.waited) {
        $until = [DateTime]::UtcNow.AddSeconds(90)
        while (-not [IO.File]::Exists("$Dir\$Other.waiting") -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 20 }
    }
}.GetNewClosure()
$ok = Add-NeedSample $Dir @{ Machine = 'builder'; Os = 'windows'; Class = 'unit'; Key = @{ Exact = "job $Me"; Family = "family $Me" }; Outcome = 'ok'; Sec = 30; PeakMb = 800; AvgCores = 1; PeakCores = 1; CpuSec = 30; Now = 1797000000000; LockSeconds = 90 }
Write-Output "stored=$ok waited=$($flag.waited)"
'@
function Start-NeedChild([string]$me, [string]$other) {
    $psi = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', ('-NoProfile -ExecutionPolicy Bypass -File "' + $child + '" "' + (Join-Path $root 'lib\job-needs.ps1') + '" "' + $dC + '" ' + $me + ' ' + $other)
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    @{ P = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
}
$ca = Start-NeedChild 'a' 'b'; $cb = Start-NeedChild 'b' 'a'
$exited = @($ca, $cb | ForEach-Object { $_.P.WaitForExit(180000) })
foreach ($c in @($ca, $cb)) { if (-not $c.P.HasExited) { $c.P.Kill() } }
$outA = if ($exited[0]) { $ca.Out.Result } else { 'timeout' }; $outB = if ($exited[1]) { $cb.Out.Result } else { 'timeout' }
Assert-True ($outA -match 'stored=True' -and $outB -match 'stored=True') "writers: two processes writing at once both store their sample (a: $($outA.Trim()); b: $($outB.Trim()))"
Assert-True ((($outA + $outB) -split 'waited=True').Count -eq 2) 'writers: exactly one of them had to wait for the lock (it was contended)'
$stC = Get-Store $dC
Assert-Equal @($stC.entries | ForEach-Object { $_.key } | Sort-Object) @('family a', 'family b', 'job a', 'job b') 'writers: the store holds both samples'
Assert-True (-not (Test-Path (Join-Path $dC 'needs.json.bad')) -and @(Get-ChildItem $dC -Filter 'needs.json.*.tmp').Count -eq 0) 'writers: no .bad, no temp file left'

# Fresh processes, as the ends of jobs are: each one loads the library, then writes once. A writer waits for the `go` file (no sleeps to guess a start), so they all
# start together; a reader process spins on the store. Child processes run Windows PowerShell 5.1 (the fast writer).
$dX = New-TestRoot
$childFresh = Join-Path $dX 'fresh-writer.ps1'
Write-TestFile $childFresh @'
param([string]$Lib, [string]$Dir, [string]$Sync, [string]$Me, [long]$NowAt)
. $Lib
[IO.File]::WriteAllText("$Sync\ready-$Me", 'x')
$until = [DateTime]::UtcNow.AddSeconds(120)
while (-not [IO.File]::Exists("$Sync\go") -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 2 }
$at = @{ locked = -1.0 }; $sw = [Diagnostics.Stopwatch]::StartNew()
$script:NeedHook = { param($n, $a) if ($n -eq 'locked') { $at.locked = $sw.Elapsed.TotalMilliseconds } }.GetNewClosure()
$ok = Add-NeedSample $Dir @{ Machine = 'builder'; Os = 'windows'; Class = 'unit'; Key = @{ Exact = "fresh $Me"; Family = "fresh family $Me" }; Outcome = 'ok'; Sec = 30; PeakMb = 800; AvgCores = 1; PeakCores = 1; CpuSec = 30; Now = $NowAt; LockSeconds = 90 }
$total = $sw.Elapsed.TotalMilliseconds
Write-Output ("stored=$ok writer=$script:NeedLastWriter total={0} held={1}" -f [int]$total, [int]($total - $at.locked))
'@
$childReader = Join-Path $dX 'spinning-reader.ps1'
Write-TestFile $childReader @'
param([string]$Lib, [string]$Dir, [string]$Sync)
. $Lib
$p = Join-Path $Dir 'needs.json'
$first = Read-NeedStore $Dir
$reads = 0; $nulls = 0
[IO.File]::WriteAllText("$Sync\reader-ready", $(if ($first) { 'store' } else { 'none' }))
$until = [DateTime]::UtcNow.AddSeconds(150)
while (-not [IO.File]::Exists("$Sync\stop") -and [DateTime]::UtcNow -lt $until) {
    $hit = $script:NeedStoreCache[$p]; if ($hit) { $hit.Stamp = '' }      # the file is opened every round; the last store read stays, as it does for a poll across a rename
    $reads++
    if ($null -eq (Read-NeedStore $Dir)) { $nulls++ }
}
Write-Output "reads=$reads nulls=$nulls"
'@
function Start-TestPs([string]$script, [string[]]$argv, [string]$exe = 'powershell.exe') {
    $psi = New-Object Diagnostics.ProcessStartInfo $exe, ('-NoProfile -ExecutionPolicy Bypass -File "' + $script + '" ' + (($argv | ForEach-Object { '"' + $_ + '"' }) -join ' '))
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    @{ P = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
}
function Wait-TestPs($c, [int]$ms = 180000) {      # the output of a child that ended, 'timeout' (the child is killed, by its pid) when it did not
    if (-not $c.P.WaitForExit($ms)) { try { $c.P.Kill() } catch { }; return 'timeout' }
    $c.P.WaitForExit(); ($c.Out.Result + $c.Err.Result).Trim()
}
function Wait-TestFile([string]$path, [int]$seconds = 120) {
    $until = [DateTime]::UtcNow.AddSeconds($seconds)
    while (-not [IO.File]::Exists($path) -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 5 }
    [IO.File]::Exists($path)
}
$libPath = Join-Path $root 'lib\job-needs.ps1'

# 8 writer processes at the end of their jobs, all released together onto a store at its size limit: every sample is stored, by the fast writer
$dN = New-TestRoot; $syncN = New-TestRoot
[void](New-BigFixture $dN ($t0 + 700000) 262000)
$ws = @(1..8 | ForEach-Object { Start-TestPs $childFresh @($libPath, $dN, $syncN, "$_", "$($t0 + 800000 + $_)") })
$allReady = @(1..8 | ForEach-Object { Wait-TestFile (Join-Path $syncN "ready-$_") }) -notcontains $false
[IO.File]::WriteAllText((Join-Path $syncN 'go'), 'x')
$outs = @($ws | ForEach-Object { Wait-TestPs $_ })
Assert-True $allReady 'fresh writers: all 8 processes were ready before they were released'
Assert-True (@($outs | Where-Object { $_ -match '^stored=True writer=fast ' }).Count -eq 8) "fresh writers: all 8 stored their sample with the fast writer ($(($outs | ForEach-Object { $_ -replace '\s+', ' ' }) -join ' | '))"
$keysN = @((Get-Store $dN).entries | ForEach-Object { $_.key })
Assert-True (@(1..8 | Where-Object { $keysN -contains "fresh $_" -and $keysN -contains "fresh family $_" }).Count -eq 8) 'fresh writers: the store holds the exact and the family entry of each of the 8'
Assert-True ((Get-Item (Join-Path $dN 'needs.json')).Length -le 262144 -and -not (Test-Path (Join-Path $dN 'needs.json.bad')) -and @(Get-ChildItem $dN -Filter 'needs.json.*.tmp').Count -eq 0) 'fresh writers: the store is within its size limit, no .bad, no temp file left'

# one fresh process writing alone to a store at its limit with no sweep due: the cost of a job's end (the figures go to docs/needs.md, "Limits")
$freshMs = @()
foreach ($bytes in 262000, 205000) {      # (262000: over 90% of the limit, so the write also cuts the store to 80%; 205000: about what a cut leaves, the usual write)
    $runs = @(1..3 | ForEach-Object {
        $dOne = New-TestRoot; $syncOne = New-TestRoot; [void](New-BigFixture $dOne ($t0 + 700000) $bytes)
        [IO.File]::WriteAllText((Join-Path $syncOne 'go'), 'x')
        Wait-TestPs (Start-TestPs $childFresh @($libPath, $dOne, $syncOne, "$_", "$($t0 + 800000)"))
    })
    $freshMs += $runs
    Write-Host "info - one fresh process, one write to a $([int]($bytes / 1024)) KB store, no sweep due (total = from the call to its return, held = under the lock): $(($runs | ForEach-Object { $_ -replace '\s+', ' ' }) -join ' | ') ms"
}
Assert-True (@($freshMs | Where-Object { $_ -match '^stored=True writer=fast ' }).Count -eq 6) 'fresh writer: alone, six times, it stores with the fast writer'

# The cost of a write in each interpreter that can run this code: Windows PowerShell 5.1 (this run's own) and, when `pwsh` is on the PATH, PowerShell 7 (it has no fast serializer: every write used to rebuild
# every entry). A writer waits 2 s for the lock, so six that end together all store only when one write holds the lock for about a sixth of that: the time under the lock, best of 3, alone, on a 205 KB store
# (what a cut leaves), must be 330 ms or less. Then six fresh processes released together onto the store all store (a long lock wait here: the bound above is what makes the default 2 s enough).
$costExes = [ordered]@{ 'Windows PowerShell' = 'powershell.exe' }
$pw7 = Get-Command pwsh -ErrorAction SilentlyContinue
if ($pw7) { $costExes['pwsh'] = $pw7.Source } else { Write-Host 'skip - pwsh is not on the PATH: the PowerShell 7 write-cost test is skipped (the Windows PowerShell one runs)' }
foreach ($label in $costExes.Keys) {
    $exeC = $costExes[$label]
    $heldMs = @(1..3 | ForEach-Object {
        $dOne = New-TestRoot; $syncOne = New-TestRoot; [void](New-BigFixture $dOne ($t0 + 700000) 205000)
        [IO.File]::WriteAllText((Join-Path $syncOne 'go'), 'x')
        $o = Wait-TestPs (Start-TestPs $childFresh @($libPath, $dOne, $syncOne, "$_", "$($t0 + 800000)") $exeC)
        if ($o -match '^stored=True .* held=(\d+)$') { [int]$Matches[1] } else { Write-Host "info - $label writer: $o"; 99999 }
    })
    Write-Host "info - $label : one fresh process, one write to a 205 KB store, time under the lock: $($heldMs -join ', ') ms"
    Assert-True (($heldMs | Measure-Object -Minimum).Minimum -le 330) "write cost ($label): a write to a 205 KB store holds the lock for 330 ms or less (best of 3: $(($heldMs | Measure-Object -Minimum).Minimum) ms), so six writers fit the 2 s lock wait"
    $dSix = New-TestRoot; $syncSix = New-TestRoot; [void](New-BigFixture $dSix ($t0 + 700000) 205000)
    $six = @(1..6 | ForEach-Object { Start-TestPs $childFresh @($libPath, $dSix, $syncSix, "$_", "$($t0 + 800000 + $_)") $exeC })
    $readySix = @(1..6 | ForEach-Object { Wait-TestFile (Join-Path $syncSix "ready-$_") }) -notcontains $false
    [IO.File]::WriteAllText((Join-Path $syncSix 'go'), 'x')
    $outSix = @($six | ForEach-Object { Wait-TestPs $_ })
    $keysSix = @((Get-Store $dSix).entries | ForEach-Object { $_.key })
    Assert-True ($readySix -and @($outSix | Where-Object { $_ -match '^stored=True ' }).Count -eq 6 -and @(1..6 | Where-Object { $keysSix -contains "fresh $_" }).Count -eq 6 -and (Get-Item (Join-Path $dSix 'needs.json')).Length -le 262144) "write cost ($label): six fresh processes released together onto a 205 KB store all store their sample, the store stays within its size"
}

# a reader spinning on the store (it opens the file every round) while 100 writes happen: no write is lost to a sharing violation, and the reader never gets nothing
$dRace = New-TestRoot; $syncRace = New-TestRoot
[void](Add-NeedSample $dRace (New-S))
$rdr = Start-TestPs $childReader @($libPath, $dRace, $syncRace)
$rdrReady = Wait-TestFile (Join-Path $syncRace 'reader-ready')
$storedRace = 0
foreach ($i in 1..100) { if (Add-NeedSample $dRace (New-S @{ Now = ($t0 + $i); Key = @{ Exact = "race $i"; Family = 'race family' } })) { $storedRace++ } }
[IO.File]::WriteAllText((Join-Path $syncRace 'stop'), 'x')
$rdrOut = Wait-TestPs $rdr 60000
Write-Host "info - the spinning reader: $rdrOut"
Assert-True ($rdrReady -and $rdrOut -match '^reads=(\d+) nulls=(\d+)$' -and [int]$Matches[1] -gt 0) 'reader race: the reader process ran next to the writes'
Assert-True ($rdrOut -match 'nulls=0$') 'reader race: the reader never got nothing once the store existed'
Assert-Equal $storedRace 100 'reader race: all 100 writes were stored (a reader never makes the rename fail)'
$keysRace = @((Get-Store $dRace).entries | ForEach-Object { $_.key })
Assert-True (@(1..100 | Where-Object { $keysRace -contains "race $_" }).Count -eq 100) 'reader race: ... and all 100 entries are in the store'

# the sample of a direct run (mq remote: lib/remote-main.ps1 builds $st.Need, Exit-With adds the outcome and the runner's figures)
$dD = New-TestRoot
$project = @{ Name = 'tp'; Presets = @('cargo'); NeedKey = @{ Wrappers = @('run-in-session.ps1') } }
$need = @{ Machine = 'builder'; Os = 'windows'; Class = 'unit'; Command = @('cargo', 'test', '-p', 'core', '--lib', '--no-fail-fast'); Worktree = 'E:\proj\app-wt-a'; Config = (Get-NeedKeyConfig $project) }
$res = @{ Outcome = 'ok'; Sec = 12.4; PeakMb = 640; PeakCores = 2.0; AvgCores = 1.2; CpuSec = 14.8 }
Assert-True (Add-NeedSample $dD ($need + $res)) 'direct run: the sample mq remote builds from its run is stored'
$ds = @((Get-Store $dD).entries | Where-Object kind -eq 'exact')[0]
Assert-Equal "$($ds.machine)/$($ds.class)/$($ds.key)/$(@($ds.samples)[0].sec)/$(@($ds.samples)[0].peakMemMb)/$(@($ds.samples)[0].cpuSec)" 'builder/unit/cargo test -p core --lib/12/640/14.8' 'direct run: ... on the machine it ran on, under the key of its command, with the runner''s figures'
$res0 = @{} + $res; $res0.Sec = 0.0; $res1 = @{} + $res; $res1.PeakMb = 0
Assert-True (-not (Add-NeedSample $dD ($need + $res0))) 'direct run: a run with no seconds of its own (an older worker) leaves no sample'
Assert-True (-not (Add-NeedSample $dD ($need + $res1))) 'direct run: ... nor one with no measured peak'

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
$mach = { param($name, $os) $r = @{ Transport = 'ssh'; Alias = $name; Os = $os; Root = $(if ($os -eq 'windows') { 'C:\mq' } else { '~/mq' }); MaxJobs = 4; MemGb = 32; Threads = 16 }; New-MachineObject $name $r (Test-MachineConfig $name $r) $false }
$mBuilder = & $mach 'builder' 'windows'
$rk = Import-Ranking $rankingFile
$rk.Presets = @('cargo'); $rk.NeedKey = @{ Wrappers = @('run-in-session.ps1') }
$mDesk = New-DispatcherMachine $rk 'C:\work\app'
$exr = Expand-RankingForMachines $rk @($mBuilder)
$pUp = { $n = [DateTime]::UtcNow.Ticks; [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 32; CpuPct = 5; Busy = 'none'; Ac = 'yes'; Runners = 0; Time = $n; DownSince = 0 } }
function Invoke-Loop([string]$name, [object]$result, [string[]]$command = @('cargo', 'test', '-p', 'core', '--lib'), $builder = $mBuilder, $probe = $pUp) {
    $qd = Join-Path (New-TestRoot) "q-$name"
    $say = { param($s) }
    $att = { param($m, $cmd, $ticket, $runId, $need, $placement) $result }.GetNewClosure()
    $ctx = @{ Dir = $qd; Worktree = "w-$name"; WorktreePath = 'E:\proj\app-wt-a'; Class = 'prepared'; Command = $command; Machines = @($builder, $mDesk); Ranking = $exr; Toolchain = 'R'; Now = { Get-Date }
        Probe = $probe; Attempt = $att; Say = $say; PollMs = 20; Group = ''; Only = ''; IdleMs = 0; RetryPauseMs = 0; Pinned = @() }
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
$old = Invoke-Loop 'oldworker' @{ Code = 0; Abandoned = $false; PeakMb = 1250 }
Assert-True ($old.Code -eq 0 -and $null -eq (Get-Store $old.Dir)) 'queue: a result with no RunSec (an older worker) leaves no sample: the attempt''s stopwatch includes the sync and the wait for a slot'
$fl = Invoke-Loop 'failed' @{ Code = 1; Abandoned = $false; PeakMb = 900; RunSec = 30 }
$fe = if (Get-Store $fl.Dir) { @((Get-Store $fl.Dir).entries | Where-Object kind -eq 'exact')[0] } else { $null }
Assert-True ($fl.Code -eq 1 -and $fe -and @($fe.samples)[0].outcome -eq 'failed') 'queue: a failed attempt (exit 1) is a sample with outcome failed'
Assert-Equal (Get-NeedKey @('powershell', '-File', 'T\A.ps1') 'x' $mBuilder @{}).Exact 'powershell -File t/a.ps1' 'key: the OS comes from the machine object when the config has none'
Assert-Equal (Get-NeedKey @('powershell', '-File', 'T\A.ps1') 'x' 'builder' @{}).Exact 'powershell -File T/A.ps1' 'key: a machine given by name says nothing of its OS'

# ---- the estimate (L2: Get-NeedEstimate, Get-JobNeed with it) ----
# a store as Read-NeedStore returns it (objects of ConvertFrom-Json), one entry; samples are written oldest first, t counts up from $t0
function New-EstStore($samples, [string]$kind = 'exact', [string]$key = 'cargo test -p core --lib', [string]$machine = 'builder') {
    $e = @{ machine = $machine; kind = $kind; key = $key; class = 'unit'; used = $t0; samples = @($samples) }
    @{ schema = 'job-needs/1'; entries = @($e) } | ConvertTo-Json -Depth 6 | ConvertFrom-Json
}
function New-Smp([long]$peak, [double]$cores = 1.0, [long]$t = $t0, [string]$outcome = 'ok', [int]$sec = 30) { @{ t = $t; outcome = $outcome; sec = $sec; peakMemMb = $peak; avgCores = $cores; peakCores = $cores; cpuSec = ($cores * $sec) } }
function New-Series([long[]]$peaks) { $i = 0; @($peaks | ForEach-Object { $i++; New-Smp $_ 1.0 ($t0 + $i * 1000) }) }
$ek = @{ Exact = 'cargo test -p core --lib'; Family = 'cargo test -p core --lib' }
$nowE = $t0 + 100000
function Est($samples, $key = $ek) { Get-NeedEstimate (New-EstStore $samples) 'builder' $key $null $nowE }
function Gb($e) { if ($e) { [Math]::Round($e.MemGb, 3) } else { $null } }

Assert-True ($null -eq (Get-NeedEstimate $null 'builder' $ek $null $nowE) -and $null -eq (Est @())) 'estimate n = 0: no store, or an entry with no sample: none (the class table applies)'
$e1 = Est (New-Series @(1024))
Assert-Equal "$($e1.From)/$($e1.Match)/$($e1.Runs)/$(Gb $e1)/$($e1.Cores)" 'history/exact/1/1.7/2' 'estimate n = 1: max peak 1 GB, the margin doubled (40 %) plus 0.25 GB, up to 0.1: 1.7 GB; 1 core x 1.25 up: 2 threads'
Assert-Equal (Gb (Est (New-Series @(1024, 2048)))) 3.1 'estimate n = 2: the larger of the two peaks (2 GB x 1.4 + 0.25 = 3.05 up to 3.1)'
Assert-Equal (Gb (Est (New-Series @(1000, 1024, 1100)))) 1.6 'estimate n = 3: the heaviest peak = 1100 MB, margin 20 % (1100 / 1024 x 1.2 + 0.25 = 1.54 up to 1.6)'
Assert-Equal (Gb (Est (New-Series @(100, 200, 300, 400, 500, 600, 700, 800, 900, 1000)))) 1.5 'estimate n = 10: the heaviest run is the latest: 1000 MB (1.42 up to 1.5)'
Assert-Equal (Gb (Est (New-Series @(200, 300, 400, 500, 600, 700, 800, 900, 1000, 100)))) 1.5 'estimate n = 10: the latest run is the lightest: the heaviest of the window (1000 MB: 1.42 up to 1.5) counts, the light run does not lower it'
# H1 (owner, 2026-12-14): the heaviest peak of the window, not p90: a cached and a cold build share a key, one cold run in ten must still be reserved for
$eCold = Est (New-Series @(300, 300, 3000, 300, 300, 300, 300, 300, 300, 300))
Assert-True ($eCold.MemGb -ge (3000 / 1024 * 1.2 + 0.25) -and (Gb $eCold) -eq 3.8) 'estimate: nine cached runs (300 MB) and one cold run (3000 MB) that is not the latest: the cold peak counts (3000 / 1024 x 1.2 + 0.25 = 3.77 up to 3.8 GB), not the 0.7 GB the p90 gave'
Assert-True ((Gb (Est (New-Series @(300, 300, 3000)))) -eq 3.8 -and (Gb (Est (New-Series @(3000, 300, 300, 300)))) -eq 3.8) 'estimate: the heavy run counts at any place of the window'
# L1: a sample dated more than a day ahead (a clock that stepped forward) is dropped, here and by the writer; it would stay "the latest" for a year
$serF = @((New-Smp 8000 1.0 ($t0 + 365 * $day))) + @(New-Series @(300, 300, 300, 300, 300, 300, 300, 300, 300))
Assert-Equal (Gb (Est $serF)) 0.7 'estimate: a sample dated a year ahead is not read (the nine of 300 MB give 0.7 GB, not 9.7)'
Assert-Equal (Gb (Est @((New-Smp 900 1.0 ($t0 + 5000)), (New-Smp 5000 1.0 ($nowE + 2 * $day))))) 1.5 'estimate: a sample two days ahead of now is dropped, one inside the day is kept'
$dFut = New-TestRoot
Write-Fixture $dFut @((New-FixEntry 'cargo test -p core --lib' @((New-FixSample ($t0 + 365 * $day) 8000), (New-FixSample ($t0 - 6000) 400)) ($t0 - 1000)), (New-FixEntry 'cargo build' @((New-FixSample ($t0 + 365 * $day) 9000), (New-FixSample ($t0 - 2000) 700)) ($t0 - 2000)))
$bytesFut = [IO.File]::ReadAllBytes((Join-Path $dFut 'needs.json')); $script:NeedWarned = $false
$wFut = @(Add-NeedSample $dFut (New-S @{ Now = $t0 }) 3>&1)
$eFut = @((Get-Store $dFut).entries); $eFutA = @($eFut | Where-Object { $_.key -eq 'cargo test -p core --lib' }); $eFutB = @($eFut | Where-Object { $_.key -eq 'cargo build' })
Assert-True (@($wFut | Where-Object { $_ -is [bool] })[0] -eq $true -and @($wFut | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Count -eq 0) 'future samples (N1): a write whose touched entry holds a sample a year ahead stores the new sample, with no warning'
Assert-True (@($eFutA | Where-Object { @($_.samples).Count -eq 3 }).Count -ge 1 -and @($eFutA | ForEach-Object { @($_.samples) } | Where-Object { $_.t -gt ($t0 + 100 * $day) }).Count -ge 1 -and $eFutB.Count -ge 1 -and @($eFutB | Where-Object { @($_.samples).Count -eq 2 }).Count -eq $eFutB.Count) 'future samples (N1): the touched key keeps its usable sample, the one a year ahead (as stored) and the new one; the other key keeps both of its samples (the readers skip the future one alone)'
# L4: a sample whose number is junk is skipped alone; the entry still gives an estimate and nothing throws
$smpJ = New-Smp 5000 1.0 ($t0 + 9000); $smpJ.avgCores = 'abc'
$smpJ2 = New-Smp 6000 1.0 ($t0 + 9500); $smpJ2.sec = 'x'
$smpJ3 = New-Smp 7000 1.0 ($t0 + 9700); $smpJ3.t = 'later'
$eJunk = Est (@(New-Series @(500, 600, 700)) + @($smpJ, $smpJ2, $smpJ3))
Assert-True ($eJunk -and $eJunk.Runs -eq 3 -and (Gb $eJunk) -eq 1.1) 'estimate: samples with a junk avgCores, sec or t are skipped one by one (the three good ones: 700 MB, 1.07 up to 1.1 GB)'
# M6: one hash lookup per entry, the index is built once per store object (the audit: 30 misses cost 616 ms on 1,000 entries)
$bigE = @(1..1000 | ForEach-Object { @{ machine = $(if ($_ % 2) { 'builder' } else { 'mini' }); kind = 'exact'; key = "cargo test -p crate$_ --lib"; class = 'unit'; used = $t0 + $_; samples = @((New-Smp 500 1.0 ($t0 + $_))) } })
$bigStore = @{ schema = 'job-needs/1'; entries = $bigE } | ConvertTo-Json -Depth 6 -Compress | ConvertFrom-Json
$builds0 = $script:NeedIndexBuilds
$swE = [Diagnostics.Stopwatch]::StartNew()
$hitsE = 0; foreach ($q in 1..90) { $r = Get-NeedEstimate $bigStore 'builder' @{ Exact = "cargo test -p crate$(2 * ($q % 400) + 1) --lib"; Family = "none$q" } $null $nowE; if ($r) { $hitsE++ } }
$swMs = $swE.ElapsedMilliseconds
Write-Host "info - 90 estimates on a 1,000-entry store: $swMs ms"
Assert-True (($script:NeedIndexBuilds - $builds0) -eq 1 -and $hitsE -eq 90) 'estimate lookups: 90 of them on a 1,000-entry store build the index once (no scan per lookup) and find their entries'
Assert-True ($null -eq (Get-NeedEstimate $bigStore 'builder' @{ Exact = 'cargo test -p crate2 --lib'; Family = '' } $null $nowE) -and ($script:NeedIndexBuilds - $builds0) -eq 1) 'estimate lookups: an entry of another machine is not found (the index is by machine, kind and key)'
$bigStore2 = @{ schema = 'job-needs/1'; entries = @($bigE | Select-Object -First 4) } | ConvertTo-Json -Depth 6 -Compress | ConvertFrom-Json
[void](Get-NeedEstimate $bigStore2 'builder' @{ Exact = 'x'; Family = '' } $null $nowE)
Assert-True (($script:NeedIndexBuilds - $builds0) -eq 2) 'estimate lookups: another store object gets its own index'
Assert-Equal (Gb (Est (New-Series @(500, 500, 500, 500, 500, 500, 500, 500, 500, 2000)))) 2.6 'a heavier latest run raises it at once: nine runs of 500 MB and one of 2000 MB (p90 alone would say 500 MB) give 2.6 GB'
Assert-Equal (Gb (Est (New-Series @(1000, 1000, 1000, 1000, 1000, 1000, 1000, 1000, 1000, 100)))) 1.5 'a lighter latest run does not lower it: nine runs of 1000 MB then one of 100 MB stay 1.5 GB (it lowers only as old runs leave the window)'
Assert-Equal (Gb (Est (New-Series @(10)))) 0.5 'estimate floor: a 10 MB job still reserves MemMinGb (0.5 GB)'
Assert-Equal (Gb (Get-NeedEstimate (New-EstStore (New-Series @(1000))) 'builder' $ek @{ MemMinGb = 3.0; MemPlusGb = 0.0; MemMarginPct = 0.0; Window = 10; MaxAgeDays = 30; CoresMarginPct = 25 } $nowE)) 3 'estimate: the knobs are the ranking''s Jobs.Learn (a floor of 3 GB)'
$eNo = Est @((New-Smp 1024 0.0 ($t0 + 1000)))
Assert-True ($eNo.Cores -eq 0 -and (Gb $eNo) -eq 1.7) 'estimate with no avgCores (a seeded history, memory only): Cores 0, the grant stands'
Assert-Equal (Est @((New-Smp 100 1 ($t0 + 1) 'ok' 30), (New-Smp 100 2 ($t0 + 2) 'ok' 30), (New-Smp 100 3 ($t0 + 3) 'ok' 30), (New-Smp 100 4 ($t0 + 4) 'ok' 30))).Cores 4 'estimate cores: the p75 (3rd of 4 = 3 cores) x 1.25 = 3.75, up to 4'
Assert-Equal (Est (@((New-Smp 100 0.0 ($t0 + 1)), (New-Smp 100 2.0 ($t0 + 2))))).Cores 3 'estimate cores: a sample with no cores figure is left out of the p75 (2 cores x 1.25 = 2.5, up to 3)'
# the usable samples only
$eMix = Est @((New-Smp 400 1 ($t0 + 1)), (New-Smp 9000 1 ($t0 + 2) 'infra'), (New-Smp 9000 1 ($t0 + 3) 'stopped'), (New-Smp 9000 1 ($t0 + 4) 'ok' 1), (New-Smp 0 1 ($t0 + 5)))
Assert-True ($eMix.Runs -eq 1 -and (Gb $eMix) -eq 0.8) 'estimate: infra and stopped attempts, a run under 2 s and an unmeasured peak are not samples (hand-made store entries too)'
Assert-True ($null -eq (Get-NeedEstimate (New-EstStore (New-Series @(1000))) 'builder' $ek $null ($t0 + 31 * $day))) 'estimate: a sample older than MaxAgeDays (30) is no longer one'
# the chain: exact with 1 sample, family with 2, per machine
$famOne = New-EstStore (New-Series @(800)) 'family'
$famTwo = New-EstStore (New-Series @(800, 900)) 'family'
Assert-True ($null -eq (Get-NeedEstimate $famOne 'builder' $ek $null $nowE)) 'chain: the family key counts with 2 samples, not 1'
$ft = Get-NeedEstimate $famTwo 'builder' $ek $null $nowE
Assert-True ($ft -and $ft.Match -eq 'family' -and $ft.Runs -eq 2) 'chain: ... with 2 it is the estimate (match family)'
Assert-True ($null -eq (Get-NeedEstimate (New-EstStore (New-Series @(800, 900)) 'exact' 'cargo test -p core --lib' 'mini') 'builder' $ek $null $nowE)) 'chain: never across machines (the mini''s samples say nothing of the builder)'
Assert-True ($null -eq (Get-NeedEstimate (New-EstStore (New-Series @(800))) 'builder' @{ Exact = 'cargo test -p other'; Family = '' } $null $nowE)) 'chain: another key, no family: the class table'
# through the store file: a failed short run does not lower it, a failed heavy one raises it
$dE = New-TestRoot
[void](Add-NeedSample $dE (New-S @{ Now = ($t0 + 1000); PeakMb = 1000 }))
$beforeE = Gb (Get-NeedEstimate (Read-NeedStore $dE) 'builder' $ek $null $nowE)
Assert-True (-not (Add-NeedSample $dE (New-S @{ Now = ($t0 + 2000); Outcome = 'failed'; PeakMb = 300; Sec = 6 }))) 'estimate: a failed short run (300 MB in 6 s) is not stored'
Assert-Equal (Gb (Get-NeedEstimate (Read-NeedStore $dE) 'builder' $ek $null $nowE)) $beforeE 'estimate: so it does not lower the estimate'
[void](Add-NeedSample $dE (New-S @{ Now = ($t0 + 3000); Outcome = 'failed'; PeakMb = 3000; Sec = 20 }))
Assert-Equal (Gb (Get-NeedEstimate (Read-NeedStore $dE) 'builder' $ek $null $nowE)) 4.4 'estimate: a failed heavy run (3000 MB) raises it (3000 / 1024 x 1.4 + 0.25 = 4.35, up to 4.4)'

# Get-JobNeed with an estimate: the cap, the floor, the grant
$est = { param($gb, $cores = 2, $runs = 7) @{ From = 'history'; Match = 'exact'; Runs = $runs; MemGb = $gb; Cores = $cores } }
$nClass = Get-JobNeed 'test' $mBuilder $rk
Assert-True ($nClass.MemGb -eq 6 -and $nClass.Threads -eq 8 -and $nClass.Grant -eq 8 -and $nClass.From -eq 'class' -and $nClass.Runs -eq 0 -and -not $nClass.Whole) 'need: no estimate gives the class value (6 GB, 8 threads, the grant is the threads, from class)'
Assert-True ((Get-JobNeed 'no-such-class' $mBuilder $rk).From -eq 'default') 'need: a class with no Needs entry is from default'
$nL = Get-JobNeed 'test' $mBuilder $rk $null (& $est 1.8)
Assert-True ($nL.MemGb -eq 1.8 -and $nL.MinMemGb -eq 1.8 -and $nL.Threads -eq 2 -and $nL.Grant -eq 8 -and $nL.From -eq 'history' -and $nL.Runs -eq 7 -and $nL.Match -eq 'exact' -and -not $nL.Whole -and -not $nL.Exclusive) 'need: an estimate reserves its memory and threads (1.8 GB, 2), the grant stays the class share (8), from history, 7 runs, match exact'
Assert-Equal (Get-JobNeed 'test' $mBuilder $rk $null (& $est 9.0)).MemGb 9 'need: a learned value may exceed the class table (reserving less than a job has used is how a machine runs out of memory)'
$nCap = Get-JobNeed 'test' $mBuilder $rk $null (& $est 40.0)
Assert-True ($nCap.MemGb -eq 26 -and $nCap.Whole -and $nCap.MinMemGb -eq 6 -and $nCap.From -eq 'history') 'need cap: an estimate above an empty machine''s room (32 - 6 = 26 GB) is clamped and becomes Whole, with the class Default as its start floor'
Assert-Equal (Get-JobNeed 'test' $mBuilder $rk $null (& $est 1.8 0)).Threads 8 'need: no cores in the estimate (a seeded history): the grant is the reservation'
Assert-Equal (Get-JobNeed 'test' $mBuilder $rk $null (& $est 1.8 40)).Threads 8 'need: cores above the grant are clamped to it'
$nGateE = Get-JobNeed 'gate' $mBuilder $rk $null (& $est 1.0)
Assert-True ($nGateE.Exclusive -and $nGateE.MemGb -eq 32 -and $nGateE.Threads -eq 16 -and $nGateE.Grant -eq 16 -and $nGateE.From -eq 'class' -and $nGateE.MinMemGb -eq 12) 'need: an exclusive class ignores the estimate (the whole machine, the table''s start floor of 12 GB)'
$rkOff = @{} + $rk; $rkOff.Jobs = @{} + $rk.Jobs; $rkOff.Jobs.Learn = @{ Enabled = $false }
Assert-True ((Get-JobNeed 'test' $mBuilder $rkOff $null (& $est 1.8)).From -eq 'class' -and (Get-JobNeed 'test' $mBuilder $rkOff $null (& $est 1.8)).MemGb -eq 6) 'need: Jobs.Learn.Enabled = $false gives the class table, the estimate is not read'
Assert-True ($nL.Grant -eq 8 -and (Get-NeedGrant $nL) -eq 8 -and (Get-NeedGrant @{ Threads = 8 }) -eq 8 -and (Get-NeedGrant $null) -eq 0) 'grant: Get-NeedGrant reads Grant, else Threads'
$thE = Get-JobThreadEnv $nL $mBuilder $rk
Assert-True ($thE['CARGO_BUILD_JOBS'] -eq '8' -and $thE['RUST_TEST_THREADS'] -eq '8') 'grant left alone: CARGO_BUILD_JOBS and RUST_TEST_THREADS are the class share (8), not the learned 2 threads'
# the ticket's key against the store
$kmap = Get-TicketNeedKeys @('powershell', '-File', 'Test\Q.ps1') 'test' @{ Presets = @('cargo'); Wrappers = @() }
Assert-True ($kmap.Exact -ceq 'powershell -File Test/Q.ps1' -and $kmap.Windows.Exact -ceq 'powershell -File test/q.ps1' -and $kmap.Family -ceq 'powershell Test/Q.ps1' -and $kmap.Windows.Family -ceq 'powershell test/q.ps1') 'ticket key: the keys of a Windows worker (script paths lower case) and of the others, both stored'
$dT = New-TestRoot
[void](Add-NeedSample $dT (New-S @{ Machine = 'builder'; Os = 'windows'; Command = @('powershell', '-File', 'Test\Q.ps1'); Config = @{}; PeakMb = 500; AvgCores = 1.0; Now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }))
$rkS = @{} + $rk; $rkS.NeedStore = Read-NeedStore $dT
$tkN = [pscustomobject]@{ Id = 't1'; Class = 'test'; Command = 'powershell -File Test\Q.ps1'; NeedKey = $kmap }
$tkOld = [pscustomobject]@{ Id = 't2'; Class = 'test'; Command = 'powershell -File Test\Q.ps1' }
$mMini = [pscustomobject]@{ Name = 'mini'; Os = 'macos'; MemGb = '16'; Threads = '8'; KeepFreeGb = '2'; MaxJobs = 3; Transport = 'ssh' }
$tnW = Get-TicketNeed $tkN $mBuilder $rkS; $tnO = Get-TicketNeed $tkOld $mBuilder $rkS; $tnM = Get-TicketNeed $tkN $mMini $rkS
Assert-True ($tnW.From -eq 'history' -and $tnW.Runs -eq 1 -and $tnW.MemGb -eq 1 -and $tnW.Threads -eq 2 -and $tnW.Grant -eq 8) 'ticket need: the stored key finds the Windows worker''s history (1 run of 500 MB: 1 GB, 2 threads, grant 8)'
Assert-True ($tnO.From -eq 'history' -and $tnO.MemGb -eq 1) 'ticket need: a ticket from older code (no NeedKey) is keyed by its Command'
Assert-True ($tnM.From -eq 'class' -and $tnM.MemGb -eq 6) 'ticket need: another machine has no history of it: the class table'
Assert-True ((Get-TicketNeed $tkN $mBuilder $rk).From -eq 'class') 'ticket need: no store in the ranking gives the class table'
$rkE = @{} + $rk; $rkE.NeedStore = [pscustomobject]@{ schema = 'job-needs/1'; entries = @() }
Assert-True ((Get-TicketNeed $tkN $mBuilder $rkE).From -eq 'class' -and (Get-TicketNeed $tkN $mBuilder $rkE).MemGb -eq 6) 'ticket need: an empty store gives the class table'
$tkGate = [pscustomobject]@{ Id = 't3'; Class = 'gate'; Command = 'powershell -File Test\Q.ps1' }
$tnG = Get-TicketNeed $tkGate $mBuilder $rkS
Assert-True ($tnG.Exclusive -and $tnG.From -eq 'class' -and $tnG.MemGb -eq 32) 'ticket need: an exclusive class ignores a full store (the same command, class gate: the whole machine)'
$rkSOff = @{} + $rkS; $rkSOff.Jobs = @{} + $rk.Jobs; $rkSOff.Jobs.Learn = @{ Enabled = $false }
Assert-True ((Get-TicketNeed $tkN $mBuilder $rkSOff).From -eq 'class') 'ticket need: Learn.Enabled = $false ignores the store'
# round 4 (low 4): Exclusive is a flag like everywhere else (ConvertTo-RankingFlag): only the boolean $true is exclusive. Text and numbers are not, so the learned estimate is not dropped for them
foreach ($ex in @('false', 'no', 1, $false, 0)) {
    $rkX = @{} + $rkS; $rkX.Needs = @{} + $rk.Needs; $rkX.Needs.test = @{} + $rk.Needs.test; $rkX.Needs.test.Exclusive = $ex
    $tnX = Get-TicketNeed $tkN $mBuilder $rkX
    Assert-True ($tnX.From -eq 'history' -and -not $tnX.Exclusive) "ticket need (Exclusive = $ex, $($ex.GetType().Name)): not exclusive, so the learned estimate stays (From history)"
}
# round 5: the text 'true' (any case) is understood as $true (the warning says to write the boolean)
foreach ($ex in @('true', 'TRUE')) {
    $rkX = @{} + $rkS; $rkX.Needs = @{} + $rk.Needs; $rkX.Needs.test = @{} + $rk.Needs.test; $rkX.Needs.test.Exclusive = $ex
    $tnX = Get-TicketNeed $tkN $mBuilder $rkX
    Assert-True ($tnX.Exclusive -and $tnX.From -eq 'class') "ticket need (Exclusive = '$ex'): the text 'true' is exclusive, no learned estimate"
}
$rkX = @{} + $rkS; $rkX.Needs = @{} + $rk.Needs; $rkX.Needs.test = @{} + $rk.Needs.test; $rkX.Needs.test.Exclusive = $true
$tnX = Get-TicketNeed $tkN $mBuilder $rkX
Assert-True ($tnX.Exclusive -and $tnX.From -eq 'class') 'ticket need (Exclusive = $true): the whole machine, no learned estimate'
# the queue's own use: the store of this poll, in the ranking
$rkQ = @{} + $rk
Set-RankingNeedStore $rkQ $dT
Assert-True ([bool]$rkQ.NeedStore -and (Get-TicketNeed $tkN $mBuilder $rkQ).From -eq 'history') 'queue: Set-RankingNeedStore puts the jobs folder''s store in the ranking'
Set-RankingNeedStore $rkQ (New-TestRoot)
Assert-True ($null -eq $rkQ.NeedStore) 'queue: no store file: none'

# a key with no `ok` run never lowers the table (a failed 3 s / 50 MB first run said what the failure used, not what the next build needs)
$eF1 = Est @(New-Smp 50 1.0 ($t0 + 1000) 'failed' 3)
Assert-True ($eF1.Runs -eq 1 -and $eF1.OkRuns -eq 0 -and (Est (New-Series @(900))).OkRuns -eq 1 -and (Est @((New-Smp 900 1.0 ($t0 + 1000) 'ok'), (New-Smp 2000 1.0 ($t0 + 2000) 'failed' 20))).OkRuns -eq 1) 'estimate: OkRuns counts the usable samples whose outcome is ok'
$nF1 = Get-JobNeed 'test' $mBuilder $rk $null $eF1
Assert-True ($nF1.MemGb -eq 6 -and $nF1.MinMemGb -eq 6 -and $nF1.Threads -eq 8 -and $nF1.Grant -eq 8 -and $nF1.From -eq 'class' -and -not $nF1.Whole) 'need: a failed 3 s / 50 MB first sample leaves the reservation at the class table (6 GB, 8 threads, from class), not the 0.5 GB the sample alone gives'
$nF2 = Get-JobNeed 'test' $mBuilder $rk $null (Est @(New-Smp 9000 1.0 ($t0 + 1000) 'failed' 20))
Assert-True ($nF2.MemGb -eq 12.6 -and $nF2.Threads -eq 8 -and $nF2.From -eq 'history') 'need: a failed sample heavier than the table still raises it (9000 / 1024 x 1.4 + 0.25 = 12.55, up to 12.6 GB); the threads stay the table''s'
$nF3 = Get-JobNeed 'test' $mBuilder $rk $null (Est @((New-Smp 300 1.0 ($t0 + 1000) 'ok'), (New-Smp 50 1.0 ($t0 + 2000) 'failed' 3)))
Assert-True ($nF3.MemGb -lt 6 -and $nF3.From -eq 'history') 'need: one ok run among the samples is a history: it replaces the table as before'
$dF = New-TestRoot
[void](Add-NeedSample $dF (New-S @{ Machine = 'builder'; Os = 'windows'; Command = @('powershell', '-File', 'Test\Q.ps1'); Config = @{}; Outcome = 'failed'; Sec = 3; PeakMb = 50; Now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }))
$rkF = @{} + $rk; $rkF.NeedStore = Read-NeedStore $dF
$tnF = Get-TicketNeed $tkN $mBuilder $rkF
Assert-True ($tnF.MemGb -eq 6 -and $tnF.Threads -eq 8 -and $tnF.From -eq 'class') 'ticket need: a store whose only sample is a failed 3 s / 50 MB run gives the class table'

# a peak above twice the machine's memory is a measuring error: never stored, one warning
$dA = New-TestRoot
$wa = @(Add-NeedSample $dA (New-S @{ PeakMb = 65536; MemGb = 30 }) 3>&1)
Assert-True (-not ($wa | Where-Object { $_ -is [bool] -and $_ }) -and -not (Test-Path -LiteralPath (Join-Path $dA 'needs.json')) -and @($wa | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Count -eq 1 -and "$($wa | Where-Object { $_ -is [Management.Automation.WarningRecord] })" -match '65536 MB.*30 GB') 'absurd peak: 64 GB on a 30 GB machine is not stored, and says so in one warning line'
Assert-True (Add-NeedSample $dA (New-S @{ PeakMb = 40000; MemGb = 30 })) 'absurd peak: 40000 MB on a 30 GB machine (under 2 x) is stored'
Assert-True (-not (Add-NeedSample $dA (New-S @{ Now = ($t0 + 1000); PeakMb = 61441; MemGb = 30 }) 3>$null)) 'absurd peak: one MB over 2 x 30 GB is dropped'
$dA2 = New-TestRoot
Assert-True (Add-NeedSample $dA2 (New-S @{ PeakMb = 65536 })) 'absurd peak: a sample that carries no MemGb has no bound (nothing to compare with; the queue and mq remote pass the machines file''s MemGb, else the probe''s MemTotalGb: see the probe case below)'

# -Seed: the journal's peaks become samples (memory only), once
$dS = New-TestRoot
$jt = $t0 + 5000
$jAtt = { param($machine, $outcome, $peak, $ms = 60000) [pscustomobject]@{ machine = $machine; started = $jt; ended = ($jt + $ms); outcome = $outcome; peakMemMb = $peak } }
$jEntries = @(
    [pscustomobject]@{ kind = 'test'; class = 'unit'; command = 'cargo test -p core --lib --no-fail-fast'; attempts = @((& $jAtt 'builder' 'ok' 900), (& $jAtt 'builder' 'infra' 5000 61000)) },
    [pscustomobject]@{ kind = 'group'; class = 'unit'; command = 'cargo test -p core --lib'; attempts = @() },
    [pscustomobject]@{ kind = 'test'; class = 'unit'; command = 'cargo test -p core --lib'; attempts = @((& $jAtt 'desktop' 'ok' 700), (& $jAtt 'gone' 'ok' 700), (& $jAtt 'builder' 'ok' 0)) })
$seedCfg = @{ Presets = @('cargo') }
$seedNow = $t0 + 12 * 3600000      # (the seed's writer clock, fixed: the samples here are dated near $t0)
$seedMachines = @{ builder = $mBuilder; desktop = $mDesk }
Assert-Equal (Import-NeedSeed $dS $jEntries $seedMachines $seedCfg $seedNow) 1 'seed: one sample: the finished attempt with a peak on a measured machine (infra, no peak, the dispatcher, an unknown machine and a group are not)'
$sd = Get-Store $dS; $sdx = @($sd.entries | Where-Object kind -eq 'exact')[0]
Assert-True ($sdx.key -ceq 'cargo test -p core --lib' -and @($sdx.samples)[0].peakMemMb -eq 900 -and @($sdx.samples)[0].sec -eq 60 -and @($sdx.samples)[0].avgCores -eq 0 -and @($sdx.samples)[0].t -eq ($jt + 60000)) 'seed: under the command''s key, 900 MB, 60 s, no cores, at the time the attempt ended'
Assert-Equal (Import-NeedSeed $dS $jEntries $seedMachines $seedCfg $seedNow) 0 'seed: a second import adds nothing'
$eSeed = Get-NeedEstimate (Read-NeedStore $dS) 'builder' $ek $null ($jt + 120000)
Assert-True ($eSeed.Runs -eq 1 -and $eSeed.Cores -eq 0 -and (Gb $eSeed) -eq 1.5) 'seed: the estimate counts it on day one (900 MB: 1.5 GB), with no cores (the grant stands)'

# M3: a seed after the runner's live samples counts nothing twice
$endS = $t0 + 600000
$jOne = { param($att) @([pscustomobject]@{ kind = 'test'; class = 'unit'; command = 'cargo test -p core --lib'; attempts = @($att) }) }
$attS = { param($peak = 900, $extra = @{}) $o = [ordered]@{ machine = 'builder'; started = ($endS - 60000); ended = $endS; outcome = 'ok'; peakMemMb = $peak }; foreach ($k in $extra.Keys) { $o[$k] = $extra[$k] }; [pscustomobject]$o }
$dM3 = New-TestRoot
[void](Add-NeedSample $dM3 (New-S @{ Now = ($endS + 1500); PeakMb = 900; Sec = 58; CpuSec = 58 }))
Assert-Equal (Import-NeedSeed $dM3 (& $jOne (& $attS 900)) $seedMachines $seedCfg $seedNow) 0 'seed: a live sample 1.5 s after the attempt''s end, the same peak: the attempt is that run, nothing is added'
Assert-Equal (Import-NeedSeed $dM3 (& $jOne (& $attS 900 @{ cpuSec = 58; avgCores = 1 })) $seedMachines $seedCfg $seedNow) 0 'seed: an attempt that carries cpuSec / avgCores was sampled live by the runner: not imported'
$dM3b = New-TestRoot
Assert-Equal (Import-NeedSeed $dM3b (& $jOne (& $attS 900 @{ cpuSec = 58; avgCores = 1 })) $seedMachines $seedCfg $seedNow) 0 'seed: a measured attempt is skipped even when the store has nothing of it'
Assert-Equal (Import-NeedSeed $dM3 (& $jOne (& $attS 1500)) $seedMachines $seedCfg $seedNow) 0 'seed: another peak that ended before a live sample of the store is not added (the store already has runs of this command)'
$endLater = & $jOne ([pscustomobject]@{ machine = 'builder'; started = ($endS + 120000); ended = ($endS + 180000); outcome = 'ok'; peakMemMb = 1500 })
Assert-Equal (Import-NeedSeed $dM3 $endLater $seedMachines $seedCfg $seedNow) 0 'seed: nor is one that ended after the store''s newest sample: a seed never touches an entry that has runs, whatever their dates'
$dM3c = New-TestRoot
[void](Add-NeedSample $dM3c (New-S @{ Now = ($endS - 11 * 60000); PeakMb = 900; Sec = 58 }))
Assert-Equal (Import-NeedSeed $dM3c (& $jOne (& $attS 900)) $seedMachines $seedCfg $seedNow) 0 'seed: a sample of the same peak 11 minutes before the attempt: the entry has runs, nothing is added'
# N2: all the samples of a seed are written under one lock
$dN2 = New-TestRoot
$jMany = @(1..5 | ForEach-Object { [pscustomobject]@{ kind = 'test'; class = 'unit'; command = "cargo test -p crate$_ --lib"; attempts = @([pscustomobject]@{ machine = 'builder'; started = ($endS - 60000); ended = ($endS + $_); outcome = 'ok'; peakMemMb = (500 + $_) }, [pscustomobject]@{ machine = 'builder'; started = ($endS - 60000); ended = ($endS + 3600000 + $_); outcome = 'ok'; peakMemMb = (700 + $_) }) } })
$script:locks = 0; $script:NeedHook = { param($n, $a) if ($n -eq 'locked') { $script:locks++ } }
$gotN2 = Import-NeedSeed $dN2 $jMany $seedMachines $seedCfg $seedNow
$script:NeedHook = $null
Assert-True ($gotN2 -eq 10 -and $script:locks -eq 1 -and @((Get-Store $dN2).entries | Where-Object kind -eq 'exact').Count -eq 5) 'seed: ten attempts of five commands are stored in one locked write (one lock, ten samples)'
Assert-Equal (Import-NeedSeed $dN2 $jMany $seedMachines $seedCfg $seedNow) 0 'seed: and a second import still adds nothing'
# runs of one command with the same peak minutes apart are different runs: the batch never dedupes against itself (only the store's samples count)
$dSame = New-TestRoot
$jSame = @(1..10 | ForEach-Object { [pscustomobject]@{ kind = 'test'; class = 'unit'; command = 'cargo test -p core --lib'; attempts = @([pscustomobject]@{ machine = 'builder'; started = ($endS + $_ * 120000 - 60000); ended = ($endS + $_ * 120000); outcome = 'ok'; peakMemMb = 900 }) } })
Assert-Equal (Import-NeedSeed $dSame $jSame $seedMachines $seedCfg $seedNow) 10 'seed: ten runs with the same peak 2 min apart import ten samples (a 10 min window gave 6)'
Assert-Equal @(@((Get-Store $dSame).entries | Where-Object kind -eq 'exact')[0].samples).Count 10 'seed: and all ten are in the store'
Assert-Equal (Import-NeedSeed $dSame $jSame $seedMachines $seedCfg $seedNow) 0 'seed: a second import of the ten adds nothing'
# a seeded attempt of a machine with a known memory: a junk peak (64 GB on a 32 GB builder) is dropped by the writer
$dJunk = New-TestRoot
$jJunk = & $jOne ([pscustomobject]@{ machine = 'builder'; started = ($endS - 60000); ended = $endS; outcome = 'ok'; peakMemMb = 70000 })
Assert-Equal (Import-NeedSeed $dJunk $jJunk $seedMachines $seedCfg $seedNow 3>$null) 0 'seed: a peak above 2 x the machine''s memory (70000 MB on 32 GB) is not imported'

# N1: the estimate cache is keyed by the knobs too
$dN1 = New-TestRoot
[void](Add-NeedSample $dN1 (New-S @{ Machine = 'builder'; Os = 'windows'; Command = @('powershell', '-File', 'Test\Q.ps1'); Config = @{}; PeakMb = 1000; AvgCores = 1.0; Now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }))
$rkK = @{} + $rk; $rkK.NeedStore = Read-NeedStore $dN1
$gb1 = (Get-TicketEstimate $tkN $mBuilder $rkK).MemGb
$rkK2 = @{} + $rkK; $rkK2.Jobs = @{} + $rk.Jobs; $rkK2.Jobs.Learn = @{ MemPlusGb = 4 }
$gb2 = (Get-TicketEstimate $tkN $mBuilder $rkK2).MemGb
Assert-True ($gb2 -gt $gb1 + 3.5 -and (Get-TicketEstimate $tkN $mBuilder $rkK).MemGb -eq $gb1) 'estimate cache: the same store and key under other Learn knobs (MemPlusGb 4) is a new answer, and the first ranking still gets its own'

# ---- A4: the release audit of the needs and the learned sizing ----
$hr = 3600000L
$kA1 = @{ Exact = 'cargo test -p core --lib'; Family = 'cargo test -p core --lib' }
$cmdA2 = @('cargo', 'build', '-p', 'app'); $kA2 = @{ Exact = 'cargo build -p app'; Family = 'cargo build -p app' }
function Get-Warnings($out) { @($out | Where-Object { $_ -is [Management.Automation.WarningRecord] }) }

# 1: a writer whose clock is days behind the store loses nothing: the samples dated past its day stay as stored (the window counts them apart), the new sample is stored, no warning
$dB = New-TestRoot
foreach ($i in 3, 2, 1) { [void](Add-NeedSample $dB (New-S @{ Now = ($t0 - $i * $hr); PeakMb = 3000 })) }
[void](Add-NeedSample $dB (New-S @{ Now = ($t0 - $hr); PeakMb = 5000; Command = $cmdA2 }))
$entryJson = { param($st, $key) ConvertTo-Json @($st.entries | Where-Object { $_.key -eq $key } | Sort-Object kind) -Depth 10 -Compress }
$otherBefore = & $entryJson (Get-Store $dB) 'cargo build -p app'
$script:NeedWarned = $false
$wB = @(Add-NeedSample $dB (New-S @{ Now = ($t0 - 3 * $day); PeakMb = 700 }) 3>&1)
$stB = Get-Store $dB
$a1B = @($stB.entries | Where-Object { $_.key -eq 'cargo test -p core --lib' })
Assert-True (@($wB | Where-Object { $_ -is [bool] })[0] -eq $true -and (Get-Warnings $wB).Count -eq 0) 'clock: a sample written 3 days behind the store is stored, with no warning'
Assert-True ($a1B.Count -eq 2 -and @($a1B | Where-Object { @($_.samples).Count -eq 4 -and @(@($_.samples) | Where-Object { $_.peakMemMb -eq 700 }).Count -eq 1 }).Count -eq 2) 'clock: ... the touched key keeps its three samples dated past this clock (as stored) and the new one'
Assert-True ((& $entryJson $stB 'cargo build -p app') -ceq $otherBefore -and @($stB.entries).Count -eq 4) 'clock: ... every other entry is exactly as it was (4 entries)'
Assert-True ($null -eq $stB.PSObject.Properties['swept']) 'clock: ... and the file keeps no sweep stamp'
$wBc = @(Add-NeedSample $dB (New-S @{ Now = $t0; PeakMb = 3300 }) 3>&1)
$a1Bc = @((Get-Store $dB).entries | Where-Object { $_.key -eq 'cargo test -p core --lib' -and $_.kind -eq 'exact' })
Assert-True ((Get-Warnings $wBc).Count -eq 0 -and @($a1Bc[0].samples).Count -eq 5) 'clock: ... and once the clock is corrected the next write finds all of them (5 samples: nothing was lost)'
# a store poisoned by a clock that stepped a year forward and was corrected: nothing is dropped, the key that is written takes its new sample beside them
$dP = New-TestRoot; $yr = 365 * $day
foreach ($i in 3, 2, 1) { [void](Add-NeedSample $dP (New-S @{ Now = ($t0 + $yr - $i * $hr); PeakMb = 3000 })) }
[void](Add-NeedSample $dP (New-S @{ Now = ($t0 + $yr - $hr); PeakMb = 5000; Command = $cmdA2 }))
$stP0 = Get-Store $dP; $otherP = & $entryJson $stP0 'cargo build -p app'
$script:NeedWarned = $false
$wP = @(Add-NeedSample $dP (New-S @{ Now = $t0; PeakMb = 900 }) 3>&1)
$stP = Get-Store $dP; $estP = Get-NeedEstimate (Read-NeedStore $dP) 'builder' $kA1 $null $t0
Assert-True (@($wP | Where-Object { $_ -is [bool] })[0] -eq $true -and (Get-Warnings $wP).Count -eq 0) 'clock: a store written a year ahead takes the write of a corrected clock, with no warning'
Assert-True ($null -ne $estP -and $estP.Runs -eq 1 -and $estP.PeakMb -eq 900) 'clock: ... the written key learns from the new sample (the readers skip the ones from the future)'
Assert-True ((& $entryJson $stP 'cargo build -p app') -ceq $otherP -and @($stP.entries).Count -eq 4 -and @(@($stP.entries | Where-Object { $_.key -eq 'cargo test -p core --lib' })[0].samples).Count -eq 4) 'clock: ... the other key is left exactly as it was, and the written key still holds the samples from the future (4 in all)'
$wP2 = @(Add-NeedSample $dP (New-S @{ Now = ($t0 + 1000); PeakMb = 950 }) 3>&1)
Assert-True (@($wP2 | Where-Object { $_ -is [bool] })[0] -eq $true -and (Get-Warnings $wP2).Count -eq 0 -and (Get-NeedEstimate (Read-NeedStore $dP) 'builder' $kA1 $null ($t0 + 1000)).Runs -eq 2) 'clock: ... and the next write of that key is an ordinary one: no warning, two runs'
# a clock only 2 hours behind is fine
$dB2 = New-TestRoot
[void](Add-NeedSample $dB2 (New-S @{ Now = $t0; PeakMb = 3000 }))
Assert-True (Add-NeedSample $dB2 (New-S @{ Now = ($t0 - 2 * $hr); PeakMb = 3100 })) 'clock: a clock 2 hours behind the store still writes'
# a sample of the touched entry past the writer's day stays as stored, and the new sample is stored beside it
$dB3 = New-TestRoot
[void](Add-NeedSample $dB3 (New-S @{ Now = ($t0 + 3 * $day); PeakMb = 3000 }))
$script:NeedWarned = $false
$wB3 = @(Add-NeedSample $dB3 (New-S @{ Now = $t0; PeakMb = 800 }) 3>&1)
$eB3 = @((Get-Store $dB3).entries)
Assert-True (@($wB3 | Where-Object { $_ -is [bool] })[0] -eq $true -and (Get-Warnings $wB3).Count -eq 0 -and $eB3.Count -eq 2 -and @($eB3 | Where-Object { @($_.samples).Count -eq 2 }).Count -eq 2) 'clock: a touched entry that holds a sample past the writer''s day keeps it, with no warning, and stores the new sample beside it'
# round 5: the window is the write counter's, not the date's: after 12 writes a year ahead (the window of 10 holds the newest 10 of them), a corrected clock writing 15 times pushes them out
# (the 15 are the newest by n), whatever the dates say
$dBw = New-TestRoot
foreach ($i in 1..12) { [void](Add-NeedSample $dBw (New-S @{ Now = ($t0 + 365 * $day + $i * $hr); PeakMb = 2000 + $i })) }
foreach ($i in 1..15) { [void](Add-NeedSample $dBw (New-S @{ Now = ($t0 + $i * $hr); PeakMb = 1000 + $i })) }
$sBw = @(@((Get-Store $dBw).entries | Where-Object kind -eq 'exact')[0].samples)
Assert-True ($sBw.Count -eq 10 -and @($sBw | Where-Object { $_.peakMemMb -lt 2000 }).Count -eq 10) 'clock: the window holds the newest 10 writes (by the counter): the corrected clock pushed the ones from the wrong clock out'
Assert-Equal (Get-NeedEstimate (Read-NeedStore $dBw) 'builder' $kA1 $null ($t0 + 15 * $hr)).Runs 10 'clock: ... and the estimate counts the 10 real ones (10 runs)'

# 2: a seed writes with the real clock: an old attempt cannot age out newer live samples or lower an estimate
$seedClock = $t0 + 12 * $hr
$dA = New-TestRoot
foreach ($i in 3, 2, 1) { [void](Add-NeedSample $dA (New-S @{ Now = ($seedClock - $i * $hr); PeakMb = 3000 })) }
[void](Add-NeedSample $dA (New-S @{ Now = ($seedClock - $hr); PeakMb = 5000; Command = $cmdA2 }))
$estA0 = Get-NeedEstimate (Read-NeedStore $dA) 'builder' $kA1 $null $seedClock
$oldAtt = [pscustomobject]@{ machine = 'builder'; started = ($seedClock - 10 * $day - 60000); ended = ($seedClock - 10 * $day); outcome = 'ok'; peakMemMb = 900 }
$gotA = Import-NeedSeed $dA @([pscustomobject]@{ kind = 'test'; class = 'unit'; command = 'cargo test -p core --lib'; attempts = @($oldAtt) }) $seedMachines $seedCfg $seedClock
$stA = Read-NeedStore $dA
$estA1 = Get-NeedEstimate $stA 'builder' $kA1 $null $seedClock; $estA2 = Get-NeedEstimate $stA 'builder' $kA2 $null $seedClock
Assert-True ($gotA -eq 0 -and $estA0.MemGb -eq 3.8 -and $estA1.MemGb -eq 3.8 -and $estA1.Runs -eq 3 -and $null -ne $estA2 -and $estA2.PeakMb -eq 5000) 'seed: one 10-day-old attempt beside 3 live runs of 3000 MB: it is older than the live runs, so it is not imported (round 6); the live samples stay, the estimate stays 3.8 GB (3 runs), the other key is still there'
Assert-Equal @((Get-Store $dA).entries).Count 4 'seed: no entry of the store was swept away'
# a seed older than MaxAgeDays (by the writer's clock) is not stored at all
$dA2 = New-TestRoot
$ancient = [pscustomobject]@{ machine = 'builder'; started = ($seedClock - 40 * $day - 60000); ended = ($seedClock - 40 * $day); outcome = 'ok'; peakMemMb = 900 }
Assert-Equal (Import-NeedSeed $dA2 @([pscustomobject]@{ kind = 'test'; class = 'unit'; command = 'cargo test -p core --lib'; attempts = @($ancient) }) $seedMachines $seedCfg $seedClock) 0 'seed: an attempt older than MaxAgeDays at the writer''s clock is no sample'

# 3: a lock that cannot be opened is said once, not silent
$dL = New-TestRoot
$lockFile = Join-Path $dL 'needs.lock'; [IO.File]::WriteAllText($lockFile, ''); [IO.File]::SetAttributes($lockFile, [IO.FileAttributes]::ReadOnly)
$script:NeedWarned = $false
$wL = @(Add-NeedSample $dL (New-S) 3>&1)
[IO.File]::SetAttributes($lockFile, [IO.FileAttributes]::Normal)
Assert-True (@($wL | Where-Object { $_ -is [bool] })[0] -eq $false -and (Get-Warnings $wL).Count -eq 1 -and "$(Get-Warnings $wL)" -match 'needs\.lock' -and -not (Test-Path -LiteralPath (Join-Path $dL 'needs.json'))) 'lock: a needs.lock that cannot be opened (read-only) drops the sample with one warning naming the lock'
# an error elsewhere in the write is said too (the folder is a file: the lock cannot be made)
$dL2 = Join-Path (New-TestRoot) 'asfile'; [IO.File]::WriteAllText($dL2, 'x'); $script:NeedWarned = $false
$wL2 = @(Add-NeedSample $dL2 (New-S) 3>&1)
Assert-True (@($wL2 | Where-Object { $_ -is [bool] })[0] -eq $false -and (Get-Warnings $wL2).Count -eq 1) 'lock: a jobs folder that is a file ends in one warning, never a throw'

# 4: the queue passes the machine's memory from the probe when the machines file has none
$mNoMem = & { $r = @{ Transport = 'ssh'; Alias = 'builder'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 4; Threads = 16 }; New-MachineObject 'builder' $r (Test-MachineConfig 'builder' $r) $false }
$pUp16 = { $n = [DateTime]::UtcNow.Ticks; [pscustomobject]@{ Ok = $true; Rustc = 'R'; FreeGb = 100; MemFreeGb = 16; MemTotalGb = 16; CpuPct = 5; Busy = 'none'; Ac = 'yes'; Runners = 0; Time = $n; DownSince = 0 } }
Assert-True ($null -eq $mNoMem.PSObject.Properties['MemGb'] -or $null -eq $mNoMem.MemGb) 'absurd peak (probe): the test machine has no MemGb in its file'
$script:NeedWarned = $false
$abs = @(Invoke-Loop 'absurd-probe' @{ Code = 0; Abandoned = $false; PeakMb = 40000; PeakCores = 1.4; AvgCores = 1.0; CpuSec = 171.2; RunSec = 184 } @('cargo', 'test', '-p', 'core', '--lib') $mNoMem $pUp16 3>&1)
$absR = @($abs | Where-Object { $_ -is [hashtable] })[-1]
Assert-True ($absR.Code -eq 0 -and $null -eq (Get-Store $absR.Dir) -and (Get-Warnings $abs).Count -ge 1 -and "$(Get-Warnings $abs | Select-Object -First 1)" -match '40000 MB.*16 GB') 'absurd peak (probe): 40000 MB on a machine whose file has no MemGb but whose probe says 16 GB is dropped with a warning (it was stored)'
$okP = Invoke-Loop 'absurd-probe-ok' @{ Code = 0; Abandoned = $false; PeakMb = 20000; PeakCores = 1.4; AvgCores = 1.0; CpuSec = 171.2; RunSec = 184 } @('cargo', 'test', '-p', 'core', '--lib') $mNoMem $pUp16
Assert-True ($okP.Code -eq 0 -and $null -ne (Get-Store $okP.Dir)) 'absurd peak (probe): 20000 MB on the same machine (under 2 x 16 GB) is stored'

# 5: one bad attempt in the journal does not abort the seed
$dJ = New-TestRoot
$goodAtt = [pscustomobject]@{ machine = 'builder'; started = $jt; ended = ($jt + 60000); outcome = 'ok'; peakMemMb = 900 }
$badEnd = [pscustomobject]@{ machine = 'builder'; started = $jt; ended = 'abc'; outcome = 'ok'; peakMemMb = 700 }
$badPeak = [pscustomobject]@{ machine = 'builder'; started = $jt; ended = ($jt + 90000); outcome = 'ok'; peakMemMb = 'lots' }
$badStart = [pscustomobject]@{ machine = 'builder'; started = [pscustomobject]@{}; ended = ($jt + 90000); outcome = 'ok'; peakMemMb = 800 }
Assert-Equal (Import-NeedSeed $dJ @([pscustomobject]@{ kind = 'test'; class = 'unit'; command = 'cargo test -p core --lib'; attempts = @($badEnd, $badPeak, $badStart, $goodAtt) }) $seedMachines $seedCfg $seedNow) 1 'seed: attempts with an ended, a started or a peak that is no number are skipped alone; the good one is imported'

# 7: Learn.Window and MaxAgeDays are capped, not turned into a silent "learning off"
$rkW = @{ Jobs = @{ Learn = @{ Window = 1e10; MaxAgeDays = 1e10 } } }
$lcW = Get-LearnConfig $rkW
Assert-True ($lcW.Window -eq 1000 -and $lcW.MaxAgeDays -eq 3650 -and $lcW.Enabled) 'learn config: Window 1e10 is cut to 1000 and MaxAgeDays 1e10 to 3650, learning stays on'
Assert-True ((Get-LearnConfig @{ Jobs = @{ Learn = @{ Window = 20; MaxAgeDays = '45' } } }).Window -eq 20 -and (Get-LearnConfig @{ Jobs = @{ Learn = @{ MaxAgeDays = '45' } } }).MaxAgeDays -eq 45) 'learn config: values under the caps are kept'
$estW = Get-NeedEstimate (New-EstStore (New-Series @(900, 1000, 800))) 'builder' $ek $lcW $nowE
Assert-True ($estW -and $estW.Runs -eq 3 -and $estW.From -eq 'history') 'learn config: an estimate under the capped Window and MaxAgeDays works (3 runs)'

# ---- R2 (the round-2 release audit): a clock ahead, the seed's memory guard, MaxAgeDays 0, NeedKey past Int32, the lock's clock ----
$keyA = @{ Os = 'windows' }
function New-SK([string]$cmd, [long]$now, [hashtable]$cfg = @{}, [int]$peak = 1000) { New-S @{ Command = @($cmd -split ' '); Class = 'test'; Config = $cfg; Now = $now; PeakMb = $peak } }
function Get-KeyOf([string]$cmd) { Get-NeedKey @($cmd -split ' ') 'test' $null $keyA }

# M1 (A1): a writer whose clock is 40 days AHEAD of the newest sample deletes nothing: A and B stay, and are still estimable once the clock is right again
$dC1 = New-TestRoot
foreach ($c in 'toola x', 'toolb x') { [void](Add-NeedSample $dC1 (New-SK $c ($t0 - $day))) }
$script:NeedWarned = $false
$wC1 = @(Add-NeedSample $dC1 (New-SK 'toolc x' ($t0 + 40 * $day)) 3>&1)
$stC1 = Get-Store $dC1
$keysC1 = @($stC1.entries | ForEach-Object { $_.key })
Assert-True (@($wC1 | Where-Object { $_ -is [bool] })[0] -eq $true -and (Get-Warnings $wC1).Count -eq 0) 'clock ahead (A1): a write 40 days ahead is stored, with no warning'
Assert-True (($keysC1 -contains 'toola x') -and ($keysC1 -contains 'toolb x') -and ($keysC1 -contains 'toolc x')) 'clock ahead (A1): ... A and B are still in the store'
# H1 (round 3): a second write 2 hours later under the same clock drops nothing either
$wC1c = @(Add-NeedSample $dC1 (New-SK 'toold x' ($t0 + 40 * $day + 2 * $hr)) 3>&1)
$keysC1c = @((Get-Store $dC1).entries | ForEach-Object { $_.key })
Assert-True (@($wC1c | Where-Object { $_ -is [bool] })[0] -eq $true -and ($keysC1c -contains 'toola x') -and ($keysC1c -contains 'toolb x') -and ($keysC1c -contains 'toolc x') -and ($keysC1c -contains 'toold x')) 'clock ahead (H1): a second write 2 hours later under the same clock still drops nothing: A, B and C stay'
$script:NeedWarned = $false
[void](Add-NeedSample $dC1 (New-SK 'toold x' $t0))
$stC1b = Read-NeedStore $dC1
$eA = Get-NeedEstimate $stC1b 'builder' (Get-KeyOf 'toola x') $null $t0; $eB = Get-NeedEstimate $stC1b 'builder' (Get-KeyOf 'toolb x') $null $t0
Assert-True ($null -ne $eA -and $null -ne $eB -and $eA.Runs -eq 1 -and $eB.Runs -eq 1) 'clock ahead (A1): ... and both are estimable at T once the clock is corrected'
# an ordinary write after an idle week is no "ahead": no warning, and the old samples still age out by the writer's clock
$dC1b = New-TestRoot
[void](Add-NeedSample $dC1b (New-SK 'toole x' ($t0 - 20 * $day)))
$script:NeedWarned = $false
$wC1b = @(Add-NeedSample $dC1b (New-SK 'toolf x' $t0) 3>&1)
Assert-True ((Get-Warnings $wC1b).Count -eq 0 -and @((Get-Store $dC1b).entries | Where-Object { $_.key -eq 'toole x' }).Count -ge 1) 'clock ahead (A1): a store idle for 20 days (inside MaxAgeDays) is no clock jump: no warning'
# M1 (A2): entries written while the clock was a year ahead keep a future `used`; after the correction a full store still takes the new key
$dC2 = New-TestRoot; $cfgC2 = @{ MaxEntries = 6 }
foreach ($c in 'toolf1 x', 'toolf2 x', 'toolf3 x') { [void](Add-NeedSample $dC2 (New-SK $c ($t0 + 365 * $day) $cfgC2)) }
$stored = @(1..3 | ForEach-Object { Add-NeedSample $dC2 (New-SK 'toolg x' ($t0 + $_ * 1000) $cfgC2) })
$keysC2 = @((Get-Store $dC2).entries | ForEach-Object { $_.key })
Assert-True ($keysC2 -contains 'toolg x' -and $stored[0] -eq $true -and $stored[2] -eq $true) 'clock ahead (A2): a new key written at T is stored although the store is full of entries with a `used` a year ahead'
$gEntry = @((Get-Store $dC2).entries | Where-Object { $_.key -eq 'toolg x' })
Assert-True ($gEntry.Count -ge 1 -and @($gEntry | ForEach-Object { @($_.samples).Count } | Measure-Object -Maximum).Maximum -eq 3) 'clock ahead (A2): ... and it keeps collecting samples (3 runs of G)'

# H1 (round 3): a jump smaller than MaxAgeDays (25 days) was no "jump": the store was aged from the new clock and lost the entries older than 5 real days
$dC4 = New-TestRoot
[void](Add-NeedSample $dC4 (New-SK 'toola x' ($t0 - 10 * $day)))
[void](Add-NeedSample $dC4 (New-SK 'toolb x' ($t0 - $hr)))
[void](Add-NeedSample $dC4 (New-SK 'toolc x' ($t0 + 25 * $day)))
$keysC4 = @((Get-Store $dC4).entries | ForEach-Object { $_.key })
Assert-True (($keysC4 -contains 'toola x') -and ($keysC4 -contains 'toolb x') -and ($keysC4 -contains 'toolc x')) 'clock ahead (H1): a clock 25 days ahead drops no entry (an entry 10 days old stays)'
# Round 4 (the age sweep is gone): a clock 40 days ahead writing hourly for 72 hours keeps A (10 days old) and B (1 hour old); a year ahead alternating with a correct clock keeps every key; a clock a year behind,
# then corrected, keeps everything. (On the sweep of the round-3 build A and B went at 30-39 hours, silently.)
$dC5 = New-TestRoot
[void](Add-NeedSample $dC5 (New-SK 'toola x' ($t0 - 10 * $day)))
[void](Add-NeedSample $dC5 (New-SK 'toolb x' ($t0 - $hr)))
$warnC5 = 0
foreach ($i in 0..71) { $script:NeedWarned = $false; $o = @(Add-NeedSample $dC5 (New-SK 'toolw x' ($t0 + 40 * $day + $i * $hr)) 3>&1); $warnC5 += (Get-Warnings $o).Count }
$keysC5 = @((Get-Store $dC5).entries | ForEach-Object { $_.key })
Assert-True (($keysC5 -contains 'toola x') -and ($keysC5 -contains 'toolb x') -and ($keysC5 -contains 'toolw x') -and $warnC5 -eq 0) 'clock ahead (round 4): 72 hourly writes 40 days ahead keep A and B, with no warning'
$stC5 = Read-NeedStore $dC5
$eA5 = Get-NeedEstimate $stC5 'builder' (Get-KeyOf 'toola x') $null $t0; $eB5 = Get-NeedEstimate $stC5 'builder' (Get-KeyOf 'toolb x') $null $t0
Assert-True ($null -ne $eA5 -and $null -ne $eB5) 'clock ahead (round 4): ... and both are estimable once the clock is right again'
$dC6 = New-TestRoot
foreach ($i in 0..29) {
    [void](Add-NeedSample $dC6 (New-SK "toolr$i x" ($t0 + $i * $hr)))
    [void](Add-NeedSample $dC6 (New-SK "toolf$i x" ($t0 + 365 * $day + $i * $hr)))
}
$keysC6 = @((Get-Store $dC6).entries | Where-Object { $_.kind -eq 'exact' } | ForEach-Object { $_.key })
Assert-True ($keysC6.Count -eq 60 -and $null -eq (Get-Store $dC6).PSObject.Properties['swept']) 'clock ahead (round 4): a year ahead alternating with a correct clock keeps all 60 keys (the count cap is far)'
$dC6b = New-TestRoot; $cfgC6 = @{ MaxEntries = 20 }
foreach ($i in 0..29) { [void](Add-NeedSample $dC6b (New-SK "toolr$i x" ($t0 + $i * $hr) $cfgC6)); [void](Add-NeedSample $dC6b (New-SK "toolf$i x" ($t0 + 365 * $day + $i * $hr) $cfgC6)) }
[void](Add-NeedSample $dC6b (New-SK 'toolz x' ($t0 + 40 * $hr) $cfgC6))
$keysC6b = @((Get-Store $dC6b).entries | ForEach-Object { $_.key })
Assert-True ($keysC6b.Count -le 20 -and $keysC6b.Count -ge 18 -and ($keysC6b -contains 'toolz x')) 'clock ahead (round 4): ... and at the count cap (20 entries) the store is cut to the cap and the key just written by the correct clock stays'

# a clock a year BEHIND, then corrected: the key keeps every sample, and the readers count the ones inside MaxAgeDays
$dC7 = New-TestRoot
[void](Add-NeedSample $dC7 (New-SK 'toola x' ($t0 - 2 * $hr)))
$script:NeedWarned = $false
$wC7 = @(Add-NeedSample $dC7 (New-SK 'toola x' ($t0 - 365 * $day)) 3>&1)
[void](Add-NeedSample $dC7 (New-SK 'toola x' $t0))
$sC7 = @(@((Get-Store $dC7).entries | Where-Object { $_.kind -eq 'exact' })[0].samples)
$eC7 = Get-NeedEstimate (Read-NeedStore $dC7) 'builder' (Get-KeyOf 'toola x') $null $t0
Assert-True ((Get-Warnings $wC7).Count -eq 0 -and $sC7.Count -eq 3 -and $eC7.Runs -eq 2) 'clock behind (round 4): a key written a year behind, then corrected, keeps all 3 samples (no warning); readers count the 2 inside MaxAgeDays'

# a damaged or missing `swept` / `sweptAt` (the round-4 repro: swept = "x", a clock 40 days ahead dropped A at once) matters no more
$dC7b = New-TestRoot
[void](Add-NeedSample $dC7b (New-SK 'toola x' ($t0 - $hr)))
$pC7b = Join-Path $dC7b 'needs.json'; $jC7b = [IO.File]::ReadAllText($pC7b) | ConvertFrom-Json
$jC7b | Add-Member -NotePropertyName swept -NotePropertyValue 'x' -Force; $jC7b | Add-Member -NotePropertyName sweptAt -NotePropertyValue 'y' -Force
[IO.File]::WriteAllText($pC7b, ($jC7b | ConvertTo-Json -Depth 8 -Compress))
$script:NeedWarned = $false
$oC7b = @(Add-NeedSample $dC7b (New-SK 'toolw x' ($t0 + 40 * $day)) 3>&1)
$keysC7b = @((Get-Store $dC7b).entries | ForEach-Object { $_.key })
Assert-True (($keysC7b -contains 'toola x') -and ($keysC7b -contains 'toolw x') -and (Get-Warnings $oC7b).Count -eq 0 -and $null -eq (Get-Store $dC7b).PSObject.Properties['swept']) 'sweep stamp (round 4): a swept / sweptAt that is no number is ignored: A stays, no warning, the field is not written back'

# the size stays bounded with thousands of distinct keys, under any clock (one write of 3,000 keys, then writes from a clock ahead and one behind)
$dC10 = New-TestRoot
$many = @(1..3000 | ForEach-Object { New-S @{ Key = @{ Exact = "tool$_ run"; Family = '' }; Now = ($t0 + $_) } })
$nStored = Add-NeedSamples $dC10 $many
$pC10 = Join-Path $dC10 'needs.json'
Assert-True ($nStored -gt 0 -and (Get-Item $pC10).Length -le 262144 -and @((Get-Store $dC10).entries).Count -le 1000) "size (round 4): 3,000 distinct keys in one write leave a store of at most 256 KB and 1,000 entries ($([int]((Get-Item $pC10).Length / 1024)) KB, $(@((Get-Store $dC10).entries).Count) entries)"
foreach ($shift in @((40 * $day), (-40 * $day), (365 * $day))) {
    $more = @(1..1500 | ForEach-Object { New-S @{ Key = @{ Exact = "other$shift-$_ run"; Family = '' }; Now = ($t0 + $shift + $_) } })
    [void](Add-NeedSamples $dC10 $more)
}
Assert-True ((Get-Item $pC10).Length -le 262144 -and @((Get-Store $dC10).entries).Count -le 1000) "size (round 4): ... and three more batches of 1,500 keys under clocks 40 days ahead, 40 days behind and a year ahead keep it there ($([int]((Get-Item $pC10).Length / 1024)) KB)"

# Low 2 (round 3): a full store cuts the writer's own new key when its clock is a little behind (its `used` is the oldest)
$dC8 = New-TestRoot; $cfgC8 = @{ MaxEntries = 4 }
foreach ($k in 1..4) { [void](Add-NeedSample $dC8 (New-SK "tool$k x" ($t0 + $k * 1000) $cfgC8)) }
$stC8 = Add-NeedSample $dC8 (New-SK 'tool9 x' ($t0 - 3 * $hr) $cfgC8)
$keysC8 = @((Get-Store $dC8).entries | ForEach-Object { $_.key })
Assert-True ($stC8 -eq $true -and ($keysC8 -contains 'tool9 x') -and @($keysC8).Count -le 4) 'full store (L2): the new key of a writer whose clock is 3 hours behind stays (the entries of the write come first), the oldest others go'

# Low 4 (round 3): a needs.lock held by a hung process stops the learning, and says so
$dC9 = New-TestRoot
$heldC9 = New-Object IO.FileStream (Join-Path $dC9 'needs.lock'), 'OpenOrCreate', 'ReadWrite', 'None'
$script:NeedWarned = $false
try { $wC9 = @(Add-NeedSample $dC9 (New-S @{ LockSeconds = 0.2 }) 3>&1) } finally { $heldC9.Dispose() }
Assert-True (@($wC9 | Where-Object { $_ -is [bool] })[0] -eq $false -and (Get-Warnings $wC9).Count -eq 1 -and "$(Get-Warnings $wC9)" -match 'needs\.lock.*busy for 0\.2 s.*sample is dropped') 'lock (L4): a needs.lock held for the whole wait drops the sample with one warning that names the lock and the wait'

# Low 5: the seed's absurd-peak guard knows the machine by its cached probe when the machine file has no MemGb
$dS5 = New-TestRoot
[IO.File]::WriteAllText((Join-Path $dS5 'probe-builder.json'), (ConvertTo-Json @{ MemTotalGb = 16; Cpus = 8 }))
$huge = [pscustomobject]@{ machine = 'builder'; started = $jt; ended = ($jt + 60000); outcome = 'ok'; peakMemMb = 65536 }
$fine = [pscustomobject]@{ machine = 'builder'; started = ($jt + 200000); ended = ($jt + 260000); outcome = 'ok'; peakMemMb = 20000 }
$seedE = { param($att) @([pscustomobject]@{ kind = 'test'; class = 'unit'; command = 'cargo test -p core --lib'; attempts = @($att) }) }
$outS5 = @(Import-NeedSeed $dS5 (& $seedE $huge) @{ builder = $mNoMem } $seedCfg $seedNow 3>&1)
Assert-True (@($outS5 | Where-Object { $_ -isnot [Management.Automation.WarningRecord] })[-1] -eq 0 -and (Get-Warnings $outS5).Count -eq 1 -and "$(Get-Warnings $outS5)" -match '65536 MB.*16 GB' -and -not (Test-Path -LiteralPath (Join-Path $dS5 'needs.json'))) 'seed guard: no MemGb in the machine file, the probe says 16 GB: a 64 GB attempt is not seeded, with one warning'
Assert-Equal (Import-NeedSeed $dS5 (& $seedE $fine) @{ builder = $mNoMem } $seedCfg $seedNow) 1 'seed guard: a 20 GB attempt (under 2 x 16 GB) is seeded'
$dS5b = New-TestRoot
Assert-Equal (Import-NeedSeed $dS5b (& $seedE $huge) @{ builder = $mNoMem } $seedCfg $seedNow) 1 'seed guard: with no probe and no MemGb the machine is unknown: nothing is dropped'

# Low 6: Jobs.Learn.MaxAgeDays = 0 is not valid (it would age every sample out at once)
$rl0 = Read-LearnConfig @{ Jobs = @{ Learn = @{ MaxAgeDays = 0 } } }
Assert-True ($rl0.Config.MaxAgeDays -eq 30 -and @($rl0.Problems).Count -eq 1 -and "$($rl0.Problems)" -match 'Jobs\.Learn\.MaxAgeDays') 'learn config: MaxAgeDays 0 is refused with a warning, the default (30) applies'
Assert-True ((Get-LearnConfig @{ Jobs = @{ Learn = @{ MaxAgeDays = 1 } } }).MaxAgeDays -eq 1) 'learn config: MaxAgeDays 1 is fine'

# round 4 (low 7): the flags of Jobs.Learn follow the rule of every ranking flag (docs/config.md): only $true is true; any other value counts as false, with a warning
# (round 5: the text 'true' / 'false', any case, is understood, with a warning that says to write the boolean)
foreach ($case in @(@('$true', $true, 0), @('$false', $false, 0), @("'true'", $true, 1), @("'TRUE'", $true, 1), @("'false'", $false, 1), @("'no'", $false, 1), @('1', $false, 1), @('0', $false, 1))) {
    $rlF = Read-LearnConfig @{ Jobs = @{ Learn = @{ Live = (Invoke-Expression $case[0]) } } }
    Assert-True ($rlF.Config.Live -eq $case[1] -and @($rlF.Problems).Count -eq $case[2] -and ($case[2] -eq 0 -or "$($rlF.Problems)" -match "Jobs\.Learn\.Live = .* is not \`$true or \`$false: it counts as $(if ($case[1]) { 'true' } else { 'false' })")) "learn config: Live = $($case[0]) is $($case[1])$(if ($case[2]) { ', with one warning' })"
}
$rlT = Read-LearnConfig @{ Jobs = @{ Learn = @{ Live = 'true' } } }
Assert-True ("$($rlT.Problems)" -match 'write \$true, without quotes') 'learn config: the warning for the text true says to write $true'
$rlE = Read-LearnConfig @{ Jobs = @{ Learn = @{ Enabled = 'false'; ProbeTerms = 'yes' } } }
Assert-True (-not $rlE.Config.Enabled -and -not $rlE.Config.ProbeTerms -and @($rlE.Problems).Count -eq 2) 'learn config: Enabled and ProbeTerms follow the same rule (text counts as false, one warning each)'

# Low 7: a NeedKey value past Int32 never throws in the key config (Test-ProjectConfig names it)
$nkc = $null
try { $nkc = Get-NeedKeyConfig @{ NeedKey = @{ Window = 3000000000; MaxAgeDays = 7 } } } catch { }
Assert-True ($null -ne $nkc -and -not $nkc.ContainsKey('Window') -and $nkc.MaxAgeDays -eq 7) 'NeedKey: Get-NeedKeyConfig does not throw on a value past Int32 (the default stands)'

# Low 8: the needs lock's deadline is a stopwatch, not the wall clock (a clock that steps must not cut the wait or stretch it)
$lockAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'lib\job-needs.ps1'), [ref]$null, [ref]$null)
$lockFn = $lockAst.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Enter-NeedLock' }, $true)
Assert-True ($lockFn -and $lockFn.Extent.Text -match 'Stopwatch' -and $lockFn.Extent.Text -notmatch 'UtcNow|Get-Date|\[DateTime\]::Now') 'lock: Enter-NeedLock times its wait with a Stopwatch, never the wall clock'
$dLk = New-TestRoot
$held = New-Object IO.FileStream (Join-Path $dLk 'needs.lock'), 'OpenOrCreate', 'ReadWrite', 'None'
try { $got = Enter-NeedLock $dLk 0.2 } finally { $held.Dispose() }
Assert-True ($null -eq $got) 'lock: a held needs.lock is given up on after the wait'

# ---- round 5 ----
function Add-Clk($d, [string]$key, [long]$now, [long]$mb, $cfg = @{}) {
    Add-NeedSample $d @{ Machine = 'builder'; Class = 'unit'; Key = @{ Exact = $key; Family = '' }; Config = $cfg; Outcome = 'ok'; Sec = 100; PeakMb = $mb; AvgCores = 1; PeakCores = 1; CpuSec = 100; Now = $now }
}
# like Add-Clk, but the family entry is written too (a live run always writes both: a seed fills a family entry the store does not have)
function Add-ClkF($d, [string]$key, [long]$now, [long]$mb) { Add-NeedSample $d @{ Machine = 'builder'; Class = 'unit'; Key = @{ Exact = $key; Family = $key }; Config = @{}; Outcome = 'ok'; Sec = 100; PeakMb = $mb; AvgCores = 1; PeakCores = 1; CpuSec = 100; Now = $now } }
function Get-Est5($d, [string]$key, [long]$realNow) { Get-NeedEstimate (Read-NeedStore $d) 'builder' @{ Exact = $key; Family = '' } $null $realNow }
function Get-Samples5($d, [string]$key) { @(@((Get-Store $d).entries | Where-Object { $_.key -ceq $key })[0].samples) }
$yr = 365 * $day

# M3: no clock decides what the store keeps (the write counter does). R3: a clock a year ahead for ten writes, then corrected: ten real samples, the reader of the right clock gets them
$d3a = New-TestRoot
foreach ($i in 0..19) { [void](Add-Clk $d3a 'k' ($t0 + $i * $hr) (1000 + $i)) }
foreach ($i in 0..9) { [void](Add-Clk $d3a 'k' ($t0 + $yr + $i * $hr) (5000 + $i)) }
Assert-True ($null -eq (Get-Est5 $d3a 'k' ($t0 + 21 * $hr))) 'counter (R3): while the ten newest writes are from a clock a year ahead, the reader of the right clock has no sample of them (class table), no stale one either'
foreach ($i in 20..29) { [void](Add-Clk $d3a 'k' ($t0 + $i * $hr) (2000 + $i)) }
$s3a = Get-Samples5 $d3a 'k'; $e3a = Get-Est5 $d3a 'k' ($t0 + 30 * $hr)
Assert-True ($s3a.Count -eq 10 -and @($s3a | Where-Object { $_.t -gt $t0 + $day * 30 }).Count -eq 0 -and $e3a.Runs -eq 10 -and $e3a.PeakMb -eq 2029) 'counter (R3): ten writes of the corrected clock push the ones a year ahead out: ten real samples stored, the right-clock reader gets all ten'
# alternating clocks, then ten right ones; and in between the reader still gets the real ones (5 of the newest 10)
$d3b = New-TestRoot
foreach ($i in 0..29) { [void](Add-Clk $d3b 'k' $(if ($i % 2) { $t0 + $yr + $i * $hr } else { $t0 + $i * $hr }) (1000 + $i)) }
Assert-Equal (Get-Est5 $d3b 'k' ($t0 + 30 * $hr)).Runs 5 'counter (R3): clocks alternating a year ahead and right: the newest 10 writes are kept, the reader of the right clock gets its 5 (the store was "blocked" with 0 before)'
foreach ($i in 30..39) { [void](Add-Clk $d3b 'k' ($t0 + $i * $hr) (2000 + $i)) }
$s3b = Get-Samples5 $d3b 'k'
Assert-True ($s3b.Count -eq 10 -and @($s3b | Where-Object { $_.t -gt $t0 + $day * 30 }).Count -eq 0 -and (Get-Est5 $d3b 'k' ($t0 + 40 * $hr)).Runs -eq 10) 'counter (R3): ... then ten right writes: ten real samples, the reader gets ten'
# a 300-day stay ahead leaves no stale low samples that under-reserve
$d3c = New-TestRoot
foreach ($i in 0..9) { [void](Add-Clk $d3c 'k' ($t0 + 300 * $day + $i * $hr) 500) }
foreach ($i in 0..9) { [void](Add-Clk $d3c 'k' ($t0 + $i * $hr) 4000) }
$s3c = Get-Samples5 $d3c 'k'; $e3c = Get-Est5 $d3c 'k' ($t0 + 10 * $hr)
Assert-True ($s3c.Count -eq 10 -and @($s3c | Where-Object { $_.peakMemMb -ne 4000 }).Count -eq 0 -and $e3c.Runs -eq 10 -and $e3c.PeakMb -eq 4000) 'counter (R3): after a stay 300 days ahead the 500 MB samples of that clock are gone and the estimate is the real 4000 MB (it was under-reserved)'
Assert-True ($null -eq (Get-Est5 $d3c 'k' ($t0 + 300 * $day + $hr))) 'counter (R3): ... and 300 days later nothing stale answers (the real samples are too old, the wrong ones are gone): the class table'
# R4: entries written a year ahead do not outlive newer real ones
$d4 = New-TestRoot; $cfg4 = @{ MaxBytes = 4194304 }
$ahead = @(1..400 | ForEach-Object { @{ Machine = 'builder'; Class = 'unit'; Key = @{ Exact = "ahead$_"; Family = '' }; Config = $cfg4; Outcome = 'ok'; Sec = 50; PeakMb = 800; Now = $t0 + $yr + $_ } })
[void](Add-NeedSamples $d4 $ahead)
foreach ($j in 0..2) { [void](Add-NeedSamples $d4 @(1..400 | ForEach-Object { @{ Machine = 'builder'; Class = 'unit'; Key = @{ Exact = "right$j-$_"; Family = '' }; Config = $cfg4; Outcome = 'ok'; Sec = 50; PeakMb = 800; Now = $t0 + $j * $hr + $_ } })) }
$k4 = @((Get-Store $d4).entries | ForEach-Object { $_.key })
Assert-True ($k4.Count -eq 1000 -and @($k4 | Where-Object { $_ -like 'ahead*' }).Count -eq 0 -and $k4 -contains 'right2-400' -and $k4 -contains 'right0-201' -and $k4 -notcontains 'right0-200') 'counter (R4): 400 entries written a year ahead are gone after 1,200 newer real ones (the 1,000 newest by usedN stay)'
# the counter: monotonic, under the lock; each sample's n is strictly increasing in stored order whatever the clock says
$d5 = New-TestRoot
foreach ($i in 0..19) { [void](Add-Clk $d5 'k' ($t0 + [long](($i * 7919) % 13) * $day - 6 * $day) (900 + $i)) }
$st5 = Get-Store $d5; $n5 = @(Get-Samples5 $d5 'k' | ForEach-Object { [long]$_.n })
Assert-True ($st5.seq -eq 20 -and $n5.Count -eq 10 -and (@(1..($n5.Count - 1) | Where-Object { $n5[$_] -le $n5[$_ - 1] }).Count -eq 0) -and $n5[-1] -eq 20 -and @($st5.entries)[0].usedN -eq 20) 'counter: seq counts the stored samples (20), the samples of an entry carry rising n whatever the clock, the entry carries the last n as usedN'
# an old-format file (no seq, n or usedN): upgraded by the next write, no loss, the order kept
$d6 = New-TestRoot
Write-Fixture $d6 @((New-FixEntry 'old-a' @((New-FixSample ($t0 - 3000) 300), (New-FixSample ($t0 - 2000) 301), (New-FixSample ($t0 - 1000) 302)) ($t0 - 1000)), (New-FixEntry 'old-b' @((New-FixSample ($t0 - 5000) 400)) ($t0 - 5000)), (New-FixEntry 'old-c' @((New-FixSample ($t0 - 4000) 500)) ($t0 - 4000)))
$est6 = Get-NeedEstimate (Read-NeedStore $d6) 'builder' @{ Exact = 'old-a'; Family = '' } $null ($t0 + 1000)
Assert-True ($est6.Runs -eq 3 -and $est6.PeakMb -eq 302) 'counter (upgrade): a reader reads an old-format file as it is (no n: by t)'
Assert-True ((Add-Clk $d6 'old-a' ($t0 + 5000) 303)) 'counter (upgrade): the next write goes through'
$st6 = Get-Store $d6; $ea = @($st6.entries | Where-Object key -ceq 'old-a')[0]; $eb = @($st6.entries | Where-Object key -ceq 'old-b')[0]; $ec = @($st6.entries | Where-Object key -ceq 'old-c')[0]
Assert-True (@($st6.entries).Count -eq 3 -and @($ea.samples).Count -eq 4 -and @($eb.samples).Count -eq 1 -and @($ec.samples).Count -eq 1) 'counter (upgrade): no entry and no sample is lost'
$peaksA = (@($ea.samples | ForEach-Object { $_.peakMemMb }) -join ','); $nsA = @($ea.samples | ForEach-Object { [long]$_.n })
Assert-True ($peaksA -eq '300,301,302,303' -and (@(1..3 | Where-Object { $nsA[$_] -le $nsA[$_ - 1] }).Count -eq 0)) 'counter (upgrade): the samples get n in their stored order (distinct, rising), the new one last'
Assert-True ($ea.usedN -gt $ec.usedN -and $ec.usedN -gt $eb.usedN -and $st6.seq -ge $ea.usedN -and $st6.seq -eq $ea.usedN) 'counter (upgrade): the entries get usedN in the order of their `used` (b before c before a, a just written is the newest), seq is the last number'
# a counter that was edited down never goes back (seq below the largest n)
$d6b = New-TestRoot
[IO.File]::WriteAllText((Join-Path $d6b 'needs.json'), '{"schema":"job-needs/1","seq":1,"entries":[{"machine":"builder","kind":"exact","key":"z","class":"unit","used":5,"usedN":50,"samples":[{"t":' + $t0 + ',"outcome":"ok","sec":10,"peakMemMb":500,"avgCores":1,"peakCores":1,"cpuSec":10,"n":70}]}]}')
[void](Add-Clk $d6b 'z' ($t0 + 1000) 600)
$nsZ = (@(Get-Samples5 $d6b 'z' | ForEach-Object { [long]$_.n }) -join ',')
Assert-True ((Get-Store $d6b).seq -eq 71 -and $nsZ -eq '70,71') 'counter: a seq lower than the numbers in the file is raised to the largest one (the next n is 71)'
# two writer processes (the test above): the counter stays monotonic under the lock
$nsC = (@($stC.entries | ForEach-Object { @($_.samples) | ForEach-Object { [long]$_.n } } | Sort-Object -Unique) -join ',')
Assert-True ($stC.seq -eq 2 -and $nsC -eq '1,2') 'counter: two processes writing at once take the numbers 1 and 2 (seq 2), never the same one'

# M1: the writer and the reader parse one way: a store with keys that differ only in case, or an empty key, is read, and a write keeps only the known keys
foreach ($case in @(@('entry-case', '"class":"c","Class":"C",'), @('sample-case', ''), @('empty-key', '"":1,'))) {
    $dm = New-TestRoot
    $extra = if ($case[0] -eq 'sample-case') { '"T":5,' } else { '' }
    $txt = '{"schema":"job-needs/1","entries":[{"machine":"builder","kind":"exact","key":"good","class":"c","used":' + $t0 + ',"samples":[{"t":' + $t0 + ',"outcome":"ok","sec":100,"peakMemMb":2000,"avgCores":1,"peakCores":1,"cpuSec":100}]},' +
        '{"machine":"builder","kind":"exact","key":"odd",' + $(if ($case[0] -ne 'sample-case') { $case[1] } else { '"class":"c",' }) + '"used":' + $t0 + ',"samples":[{"t":' + $t0 + ',' + $extra + '"outcome":"ok","sec":100,"peakMemMb":3000,"avgCores":1,"peakCores":1,"cpuSec":100}]}]}'
    [IO.File]::WriteAllText((Join-Path $dm 'needs.json'), $txt)
    $script:NeedWarned = $false; $script:NeedStoreCache = @{}
    $rm = @(Read-NeedStore $dm 3>&1); $stm = $rm | Where-Object { $_ -isnot [Management.Automation.WarningRecord] } | Select-Object -First 1
    Assert-True ($null -ne $stm -and @($rm | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Count -eq 0) "parse ($($case[0])): the reader returns the store, no warning"
    [void](Add-Clk $dm 'good' ($t0 + 60000) 2500)
    $after = [IO.File]::ReadAllText((Join-Path $dm 'needs.json'))
    $script:NeedStoreCache = @{}; $script:NeedWarned = $false
    $rm2 = @(Read-NeedStore $dm 3>&1)
    $e2 = Get-NeedEstimate ($rm2 | Where-Object { $_ -isnot [Management.Automation.WarningRecord] } | Select-Object -First 1) 'builder' @{ Exact = 'good'; Family = '' } $null ($t0 + 120000)
    Assert-True (-not (Test-Path (Join-Path $dm 'needs.json.bad')) -and $e2.Runs -eq 2 -and $after -cnotmatch '"Class"|"T":|"":') "parse ($($case[0])): after a write the reader returns the store again, no .bad, the foreign key is not written back, the good entry has 2 runs"
}
# the other way round: a file the reader refuses (not a store) is moved by the writer, as the warning says
$dm3 = New-TestRoot; [IO.File]::WriteAllText((Join-Path $dm3 'needs.json'), '{"schema":"job-needs/1","entries":{"a":1}}')
[void](Add-Clk $dm3 'good' $t0 2500)
Assert-True ((Test-Path (Join-Path $dm3 'needs.json.bad')) -and $null -ne (Read-NeedStore $dm3)) 'parse: a file that is not a store is moved to .bad by the next write and the reader then returns the new store'

# M4: an entry over 16 KB is trimmed, never deleted whole; the window is capped where the size rule supports it
Assert-Equal $script:NeedWindowMax $script:NeedKeyCaps.Window 'size: the store caps an entry at the same Window as NeedKey.Window (100)'
$sm = { param($t, $mb, $n) [ordered]@{ t = [long]$t; outcome = 'ok'; sec = 100; peakMemMb = [long]$mb; avgCores = 1.0; peakCores = 1.0; cpuSec = 100.0; n = [long]$n } }
function New-HotEntry5([string]$key, [int]$count, [long]$usedN) { [ordered]@{ machine = 'builder'; kind = 'exact'; key = $key; class = 'c'; used = $t0; usedN = $usedN; samples = @(1..$count | ForEach-Object { & $sm ($t0 + $_ * 60000) (1000 + $_) $_ }) } }
function Write-Store5([string]$d, [object[]]$entries, [long]$seq) { [IO.File]::WriteAllText((Join-Path $d 'needs.json'), (ConvertTo-Json -InputObject ([ordered]@{ schema = 'job-needs/1'; seq = $seq; entries = @($entries) }) -Depth 8 -Compress)) }
# a: the cut to MaxEntries keeps the hot key (200 samples in the file: more than 16 KB), trimmed to the newest that fit
$dh = New-TestRoot
Write-Store5 $dh (@(New-HotEntry5 'hot' 200 9000) + @(1..3 | ForEach-Object { [ordered]@{ machine = 'builder'; kind = 'exact'; key = "small$_"; class = 'c'; used = $t0; usedN = $_; samples = @(& $sm $t0 500 1) } })) 9000
[void](Add-Clk $dh 'new' ($t0 + 1000) 700 @{ MaxEntries = 4; Window = 200 })
$hotH = @((Get-Store $dh).entries | Where-Object key -ceq 'hot'); $hn = if ($hotH) { @($hotH[0].samples) } else { @() }
Assert-True ($hotH.Count -eq 1 -and $hn.Count -ge 100 -and $hn.Count -le 125 -and $hn[-1].n -eq 200 -and @((Get-Store $dh).entries).Count -eq 4) 'size (R1a): the cut to MaxEntries keeps the most used key, trimmed to its newest samples that fit 16 KB (it was deleted whole)'
# b: the size cut, a write to the hot key itself
$dh2 = New-TestRoot
Write-Store5 $dh2 (@(New-HotEntry5 'hot' 200 9000) + @(1..640 | ForEach-Object { [ordered]@{ machine = 'builder'; kind = 'exact'; key = ("filler-{0:d4}-" -f $_) + ('x' * 150); class = 'c'; used = $t0; usedN = $_; samples = @(& $sm $t0 500 1) } })) 9000
$rb = Add-Clk $dh2 'hot' ($t0 + 1000) 1500 @{ Window = 200 }
$hotB = @((Get-Store $dh2).entries | Where-Object key -ceq 'hot'); $estB = Get-NeedEstimate (Read-NeedStore $dh2) 'builder' @{ Exact = 'hot'; Family = '' } (Get-LearnConfig @{ Jobs = @{ Learn = @{ Window = 100 } } }) ($t0 + 2000)
Assert-True ($rb -and $hotB.Count -eq 1 -and @($hotB[0].samples).Count -eq 100 -and (Get-Item (Join-Path $dh2 'needs.json')).Length -le 262144 -and $estB.Runs -eq 100) 'size (R1b): a write to a hot key of a store over its size keeps the key (the window is capped at 100) and the estimate has its 100 runs (the key was deleted whole)'
# c: one key written 150 times with Window 150 and MaxEntries 2
$dh3 = New-TestRoot
foreach ($i in 0..149) { [void](Add-Clk $dh3 'grow' ($t0 + $i * 60000) (1000 + $i) @{ Window = 150; MaxEntries = 2 }) }
Assert-Equal @(Get-Samples5 $dh3 'grow').Count 100 'size (R1c): a key written 150 times with Window 150 keeps 100 samples (the cap)'
[void](Add-Clk $dh3 'other' ($t0 + 200 * 60000) 700 @{ Window = 150; MaxEntries = 2 })
Assert-True (@((Get-Store $dh3).entries | Where-Object key -ceq 'grow').Count -eq 1) 'size (R1c): ... and a write of another key does not take it out (two entries, MaxEntries 2)'
# a key whose text alone is over 16 KB is not learned: one warning, the rest of the store untouched
$dh4 = New-TestRoot; [void](Add-Clk $dh4 'fine' $t0 600); $script:NeedWarned = $false
$huge = @(Add-NeedSample $dh4 @{ Machine = 'builder'; Class = 'unit'; Key = @{ Exact = ('x' * 17000); Family = '' }; Outcome = 'ok'; Sec = 100; PeakMb = 700; Now = ($t0 + 1000) } 3>&1)
Assert-True (@($huge | Where-Object { $_ -is [bool] })[0] -eq $false -and (Get-Warnings $huge).Count -eq 1 -and "$(Get-Warnings $huge)" -match '16 KB' -and @((Get-Store $dh4).entries).Count -eq 1) 'size: a command line over 16 KB is not learned (one warning naming the limit), the store stays as it was'

# L4: a seed that leaves every attempt out says why
$dL4 = New-TestRoot
$ancient5 = [pscustomobject]@{ machine = 'builder'; started = ($seedClock - 40 * $day - 60000); ended = ($seedClock - 40 * $day); outcome = 'ok'; peakMemMb = 900 }
$measured5 = [pscustomobject]@{ machine = 'builder'; started = ($seedClock - 3 * $day - 60000); ended = ($seedClock - 3 * $day); outcome = 'ok'; peakMemMb = 900; cpuSec = 5; avgCores = 1 }
$nomach5 = [pscustomobject]@{ machine = 'nowhere'; started = ($seedClock - 3 * $day - 60000); ended = ($seedClock - 3 * $day); outcome = 'ok'; peakMemMb = 900 }
$outL4 = @(Import-NeedSeed $dL4 @([pscustomobject]@{ kind = 'test'; class = 'unit'; command = 'cargo test -p core --lib'; attempts = @($ancient5, $measured5, $nomach5) }) $seedMachines $seedCfg $seedClock *>&1)
$textL4 = ($outL4 | ForEach-Object { "$_" }) -join "`n"; $numL4 = @($outL4 | Where-Object { $_ -is [int] -or $_ -is [long] })[-1]
Assert-True ($numL4 -eq 0 -and $textL4 -match 'needs: skipped 3 attempt\(s\)' -and $textL4 -match '1 older than MaxAgeDays' -and $textL4 -match '1 measured by the runner' -and $textL4 -match '1 a machine that is not measured') 'seed (L4): a seed with every attempt left out returns 0 and prints how many and why (too old, measured by the runner, a machine that is not measured)'
$dL4b = New-TestRoot; $attOk5 = [pscustomobject]@{ machine = 'builder'; started = ($seedClock - 3 * $day - 60000); ended = ($seedClock - 3 * $day); outcome = 'ok'; peakMemMb = 900 }
$jOk5 = @([pscustomobject]@{ kind = 'test'; class = 'unit'; command = 'cargo test -p core --lib'; attempts = @($attOk5) })
[void](Import-NeedSeed $dL4b $jOk5 $seedMachines $seedCfg $seedClock)
$outL4b = @(Import-NeedSeed $dL4b $jOk5 $seedMachines $seedCfg $seedClock *>&1)
Assert-True ((($outL4b | ForEach-Object { "$_" }) -join "`n") -match '1 the store already has runs of this command') 'seed (L4): the second import says the store already has runs of the command'

# L5: a move to needs.json.bad that fails is said, not silent
$dL5 = New-TestRoot; [IO.File]::WriteAllText((Join-Path $dL5 'needs.json'), '{ not json')
$holdBad = New-Object IO.FileStream (Join-Path $dL5 'needs.json.bad'), 'OpenOrCreate', 'ReadWrite', 'None'
$script:NeedWarned = $false
try { $outL5 = @(Add-NeedSample $dL5 (New-S) 3>&1) } finally { $holdBad.Dispose() }
Assert-True (@($outL5 | Where-Object { $_ -is [bool] })[0] -eq $false -and (Get-Warnings $outL5).Count -eq 1 -and "$(Get-Warnings $outL5)" -match 'cannot be moved to needs\.json\.bad' -and [IO.File]::ReadAllText((Join-Path $dL5 'needs.json')) -ceq '{ not json') 'bad (L5): a move to needs.json.bad that fails drops the sample with a warning that names it, and the file stays as it was'
Assert-True ((Add-NeedSample $dL5 (New-S)) -and (Test-Path (Join-Path $dL5 'needs.json.bad'))) 'bad (L5): ... and the next write, with the .bad free, moves it and stores'

# ---- round 6 (Q6c) ----
$min6 = 60000L
function New-PinEntry6([string]$key, $usedN, $n) { [ordered]@{ machine = 'builder'; kind = 'exact'; key = $key; class = 'c'; used = $t0; usedN = $usedN; samples = @(& $sm $t0 700 $n) } }
function Get-Counters6($d) { $st = Get-Store $d; @($st.seq) + @($st.entries | ForEach-Object { $_.usedN; @($_.samples) | ForEach-Object { $_.n } }) | Where-Object { $null -ne $_ } }
# M1: a counter hand-edited to long.MaxValue or 2^53+1 (on an entry or on a sample) stops nothing: it is numbered again on read, the next writes store, no counter reaches 9e15, readers order by n
foreach ($case in @(@('usedN = long.MaxValue', [long]::MaxValue, $true), @('usedN = 2^53+1', 9007199254740993L, $true), @('sample n = long.MaxValue', [long]::MaxValue, $false), @('sample n = 2^53+1', 9007199254740993L, $false))) {
    $d6m = New-TestRoot
    $pin = if ($case[2]) { New-PinEntry6 'pin' $case[1] 11 } else { New-PinEntry6 'pin' 11 $case[1] }
    Write-Store5 $d6m (@((New-HotEntry5 'hot' 10 10), $pin)) 11
    $outM1 = @(1..3 | ForEach-Object { $script:NeedStoreCache = @{}; $script:NeedWarned = $false; Add-Clk $d6m 'hot' ($t0 - 5 * $day + $_ * 1000) (5000 + $_) 3>&1 })
    $hotM1 = Get-Samples5 $d6m 'hot'; $cs = @(Get-Counters6 $d6m)
    Assert-True ((@($outM1 | Where-Object { $_ -is [bool] -and $_ }).Count -eq 3) -and (Get-Warnings $outM1).Count -eq 0 -and -not (Test-Path (Join-Path $d6m 'needs.json.bad')) -and @(5001, 5002, 5003 | Where-Object { @($hotM1 | ForEach-Object { $_.peakMemMb }) -contains $_ }).Count -eq 3) "counter M1 ($($case[0])): three writes all store, no warning, no .bad, the new samples are kept"
    Assert-True ($cs.Count -gt 0 -and @($cs | Where-Object { [double]$_ -ge 9e15 }).Count -eq 0) "counter M1 ($($case[0])): every counter of the store (seq, usedN, n) is below 9e15 after the writes"
    $e6 = Get-NeedEstimate (Read-NeedStore $d6m) 'builder' @{ Exact = 'hot'; Family = '' } (Get-LearnConfig @{ Jobs = @{ Learn = @{ Window = 3 } } }) ($t0 + $hr)
    Assert-True ($e6.Runs -eq 3 -and $e6.PeakMb -eq 5003) "counter M1 ($($case[0])): a reader with Window 3 gets the three newest writes by n (5003 MB), though their clock is 5 days behind (it read by the clock and got 1010)"
}
# a counter near the limit that is still below it (the next numbers would cross): the store is numbered again from 1, order kept
$d6n = New-TestRoot
Write-Store5 $d6n (@((New-HotEntry5 'hot' 3 8999999999999990), (New-PinEntry6 'pin' 8999999999999999 8999999999999999))) 8999999999999999
[void](Add-Clk $d6n 'hot' ($t0 + 1000) 3333); [void](Add-Clk $d6n 'hot' ($t0 + 2000) 3334)
$cn = @(Get-Counters6 $d6n); $nHot = @(Get-Samples5 $d6n 'hot' | ForEach-Object { [long]$_.n })
Assert-True ($cn.Count -gt 0 -and @($cn | Where-Object { [double]$_ -ge 9e15 -or [double]$_ -gt 100 }).Count -eq 0 -and $nHot.Count -eq 5 -and (@(1..4 | Where-Object { $nHot[$_] -le $nHot[$_ - 1] }).Count -eq 0)) 'counter M1: a seq near 9e15 is renumbered from 1 by the write that would cross it, the samples keep their order'
# an entry or a sample with a time or a peak at 9e15 or more is rebuilt, not kept as it is
$d6t = New-TestRoot
Write-Store5 $d6t (@([ordered]@{ machine = 'builder'; kind = 'exact'; key = 'big'; class = 'c'; used = $t0; usedN = 3; samples = @((& $sm $t0 900 1), (& $sm $t0 9007199254740993 2)) })) 3
[void](Add-Clk $d6t 'big' ($t0 + 1000) 950)
Assert-True (@(Get-Samples5 $d6t 'big' | ForEach-Object { $_.peakMemMb }) -join ',' -eq '900,950') 'counter M1: a sample whose peak is past 9e15 is not kept (the other samples are)'

# M2: a seed never pushes out newer live samples, and a journal longer than the window is not imported a few attempts at a time
$dM2 = New-TestRoot; $kM2 = 'cargo test -p core --lib'
foreach ($i in 1..10) { [void](Add-ClkF $dM2 $kM2 ($seedClock - 2 * $day + $i * $hr) 6000) }
$beforeM2 = Get-NeedEstimate (Read-NeedStore $dM2) 'builder' @{ Exact = $kM2; Family = '' } $null $seedClock
$oldAtt = @(1..10 | ForEach-Object { [pscustomobject]@{ machine = 'builder'; started = ($seedClock - (20 - $_) * $day - 60000); ended = ($seedClock - (20 - $_) * $day); outcome = 'ok'; peakMemMb = 1200 } })
$outM2 = @(Import-NeedSeed $dM2 @([pscustomobject]@{ kind = 'test'; class = 'unit'; command = $kM2; attempts = $oldAtt }) $seedMachines $seedCfg $seedClock *>&1)
$afterM2 = Get-NeedEstimate (Read-NeedStore $dM2) 'builder' @{ Exact = $kM2; Family = '' } $null $seedClock
Assert-True (@($outM2 | Where-Object { $_ -is [int] -or $_ -is [long] })[-1] -eq 0 -and $beforeM2.PeakMb -eq 6000 -and $afterM2.PeakMb -eq 6000 -and $afterM2.Runs -eq 10 -and $afterM2.MemGb -eq $beforeM2.MemGb) 'seed M2: ten older 1200 MB attempts on ten live 6000 MB runs add nothing, the estimate stays 6000 MB (it fell to 1.7 GB)'
Assert-True ((($outM2 | ForEach-Object { "$_" }) -join "`n") -match '10 the store already has runs of this command') 'seed M2: ... and says why (the store already has runs of this command)'
$dM2b = New-TestRoot
$jM2 = @([pscustomobject]@{ kind = 'test'; class = 'unit'; command = $kM2; attempts = @(1..15 | ForEach-Object { [pscustomobject]@{ machine = 'builder'; started = ($seedClock - (20 - $_) * $day - 60000); ended = ($seedClock - (20 - $_) * $day); outcome = 'ok'; peakMemMb = (1000 + $_) } }) })
$addM2 = @(1..3 | ForEach-Object { Import-NeedSeed $dM2b $jM2 $seedMachines $seedCfg $seedClock *>&1 | Where-Object { $_ -is [int] -or $_ -is [long] } | Select-Object -Last 1 })
$peaksM2 = @(Get-Samples5 $dM2b $kM2 | ForEach-Object { $_.peakMemMb }); $nM2 = @(Get-Samples5 $dM2b $kM2 | ForEach-Object { [long]$_.n })
Assert-True (($addM2 -join ',') -eq '10,0,0' -and ($peaksM2 -join ',') -eq '1006,1007,1008,1009,1010,1011,1012,1013,1014,1015' -and (@(1..9 | Where-Object { $nM2[$_] -le $nM2[$_ - 1] }).Count -eq 0)) "seed M2: a journal of 15 attempts imports the newest 10 (oldest first, numbered in time order) once; the 2nd and 3rd import add 0 ($($addM2 -join ','))"
# the newest `Window` of each command: Window 3 in the config imports three
$dM2c = New-TestRoot
Assert-Equal (Import-NeedSeed $dM2c $jM2 $seedMachines ($seedCfg + @{ Window = 3 }) $seedClock) 3 'seed M2: with Window 3 the newest three attempts are imported'
Assert-Equal (@(Get-Samples5 $dM2c $kM2 | ForEach-Object { $_.peakMemMb }) -join ',') '1013,1014,1015' 'seed M2: ... the newest ones, not the oldest'
# a sample from the future (a clock that stepped ahead) does not block the seed
$dM2d = New-TestRoot
[void](Add-ClkF $dM2d $kM2 ($seedClock + 300 * $day) 700)
Assert-Equal (Import-NeedSeed $dM2d @($jM2[0]) $seedMachines $seedCfg $seedClock 3>$null) 0 'seed M2: a store sample dated 300 days ahead (a clock that stepped) still makes the entry one that has runs: nothing is imported (no date of the store is compared)'
Assert-Equal @(Get-Samples5 $dM2d $kM2).Count 1 'seed M2: ... and the entry is as it was'

# L1: a sample with an unknown key in place of a known one, or an outcome that is no outcome, is not kept as it is (a 300 KB pad survived and cut 26 good entries)
$d6l = New-TestRoot; $pad = 'x' * 300000
$junkA = '{"t":' + $t0 + ',"outcome":"ok","sec":100,"peakMemMb":900,"avgCores":1,"peakCores":1,"n":500,"pad":"' + $pad + '"}'
$junkB = '{"t":' + ($t0 + 1) + ',"outcome":"' + $pad + '","sec":100,"peakMemMb":901,"avgCores":1,"peakCores":1,"cpuSec":100,"n":501}'
$goodL1 = @(1..60 | ForEach-Object { ConvertTo-Json -InputObject (New-HotEntry5 ("k{0:d3}" -f $_) 10 ($_ * 10)) -Depth 6 -Compress })
[IO.File]::WriteAllText((Join-Path $d6l 'needs.json'), '{"schema":"job-needs/1","seq":700,"entries":[{"machine":"builder","kind":"exact","key":"junk","class":"c","used":' + $t0 + ',"usedN":700,"samples":[' + $junkA + ',' + $junkB + ']},' + ($goodL1 -join ',') + ']}')
$outL1 = @(1..3 | ForEach-Object { $script:NeedStoreCache = @{}; Add-Clk $d6l "new$_" ($t0 + 100000 + $_) 1200 3>&1 })
$rawL1 = [IO.File]::ReadAllText((Join-Path $d6l 'needs.json')); $keysL1 = @((Get-Store $d6l).entries | ForEach-Object { $_.key }); $junkS = @(Get-Samples5 $d6l 'junk')
Assert-True ($rawL1 -cnotmatch '"pad"' -and $rawL1.Length -lt 262144 -and @(1..60 | Where-Object { $keysL1 -contains ("k{0:d3}" -f $_) }).Count -eq 60 -and (Get-Warnings $outL1).Count -eq 0) 'sample shape (L1): a sample with an unknown key in the place of a known one is rebuilt (the pad is gone), the store is within its size and none of the 60 good entries is cut'
Assert-True ($junkS.Count -eq 1 -and $junkS[0].peakMemMb -eq 900 -and $junkS[0].cpuSec -eq 0) 'sample shape (L1): the rebuilt sample keeps its figures (900 MB; the missing cpuSec is 0), and the one with an outcome of 300,000 characters is dropped'

# L2: needs.json held open by another program without sharing: the sample is dropped with a warning that says so, the file is not touched; free again, the next write stores
$d6h = New-TestRoot; [void](Add-Clk $d6h 'k' $t0 600)
$before6h = [IO.File]::ReadAllText((Join-Path $d6h 'needs.json'))
$fsH = New-Object IO.FileStream (Join-Path $d6h 'needs.json'), 'Open', 'Read', 'None'
$script:NeedWarned = $false
try { $outH = @(Add-Clk $d6h 'k' ($t0 + 1000) 700 3>&1) } finally { $fsH.Dispose() }
Assert-True (@($outH | Where-Object { $_ -is [bool] })[0] -eq $false -and (Get-Warnings $outH).Count -eq 1 -and "$(Get-Warnings $outH)" -match 'held by another program.*sample is dropped' -and [IO.File]::ReadAllText((Join-Path $d6h 'needs.json')) -ceq $before6h) 'busy file (L2): a needs.json another program holds is not written: the sample is dropped with one warning that names it, the file is as it was'
Assert-True (Add-Clk $d6h 'k' ($t0 + 2000) 800) 'busy file (L2): ... and the next write, with the file free, stores'

# The shortcut of the writer's model holds for hashtables too (what PowerShell 7's ConvertFrom-Json -AsHashtable gives): an entry and a sample of the writer's own shape are the model itself, with no copy
$hs = [ordered]@{ t = $t0; outcome = 'ok'; sec = 100; peakMemMb = 900; avgCores = 1.0; peakCores = 1.0; cpuSec = 100.0; n = 1L }
$he = [ordered]@{ machine = 'builder'; kind = 'exact'; key = 'h'; class = 'c'; used = $t0; usedN = 2L; samples = [object[]]@($hs) }
$hm = ConvertTo-NeedEntries ([ordered]@{ schema = 'job-needs/1'; seq = 2L; entries = [object[]]@($he) })
Assert-True ($hm.List.Count -eq 1 -and [object]::ReferenceEquals($hm.List[0], $he) -and [object]::ReferenceEquals($he['samples'][0], $hs) -and $hm.Seq -eq 2) 'shortcut: an entry and a sample of the writer''s shape held as hashtables are the model itself (no rebuild: what PowerShell 7 gets from -AsHashtable)'

# ---- Q7c ----
# M1: a store whose counter is near 9e15 is renumbered on a write; a short unusable sample with a `n` that is no counter ("zz", 1e19) must not make the renumber throw (every write failed, for good)
foreach ($nv in '"zz"', '1e19') {
    $dq = New-TestRoot
    $junk = '{"t":"x","outcome":"ok","sec":3,"peakMemMb":5,"n":' + $nv + '}'
    $goodS = '{"t":' + $t0 + ',"outcome":"ok","sec":30,"peakMemMb":700,"avgCores":1,"peakCores":1,"cpuSec":30,"n":2}'
    $jsonQ = '{"schema":"job-needs/1","seq":8999999999999999,"entries":[{"machine":"builder","kind":"exact","key":"k1","class":"unit","used":1,"usedN":3,"samples":[' + $goodS + ',' + $junk + ']},{"machine":"builder","kind":"exact","key":"kj","class":"unit","used":1,"usedN":4,"samples":[' + $goodS + ',' + $junk + ']}]}'
    [IO.File]::WriteAllText((Join-Path $dq 'needs.json'), $jsonQ)
    $r1 = Add-Clk $dq 'k1' ($t0 + 1000) 800 3>$null
    $r2 = Add-Clk $dq 'k2' ($t0 + 2000) 900 3>$null
    $stQ = Get-Store $dq
    $nums = @($stQ.seq) + @($stQ.entries | ForEach-Object { $_.usedN; $_.samples | ForEach-Object { $_.n } } | Where-Object { $null -ne $_ })
    $kjQ = @($stQ.entries | Where-Object { $_.key -ceq 'kj' })[0]
    Assert-True ($r1 -eq $true -and $r2 -eq $true -and @($nums | Where-Object { [double]$_ -ge 100 }).Count -eq 0 -and $stQ.seq -lt 100) "renumber M1 (n = $nv): the first write after a counter near 9e15 and the next one are stored, every counter is under 100"
    Assert-True ((@(Get-Samples5 $dq 'k1' | ForEach-Object { $_.peakMemMb }) -join ',') -eq '700,800' -and @($kjQ.samples).Count -eq 2 -and $null -eq $kjQ.samples[1].PSObject.Properties['n'] -and $kjQ.samples[0].n -ge 1) "renumber M1 (n = $nv): the good sample is kept and numbered; the unusable one of the written entry is dropped, the one of an entry not written is kept without its counter"
}
# L1: a seed into a full store does not push out the entries learned live (a seeded entry ranks last, a seed leaves the use of an entry that is there as it is)
$dq1 = New-TestRoot; $cfgQ1 = @{ Presets = @('cargo'); MaxEntries = 4 }
[void](Add-NeedSample $dq1 @{ Machine = 'builder'; Os = 'windows'; Class = 'unit'; Command = @('cargo', 'test', '-p', 'live'); Config = $cfgQ1; Outcome = 'ok'; Sec = 30; PeakMb = 800; AvgCores = 1.0; PeakCores = 1.5; CpuSec = 30; Now = $t0 })
$attQ = { param($ended) [pscustomobject]@{ machine = 'builder'; started = $ended - 60000; ended = $ended; outcome = 'ok'; peakMemMb = 900 } }
$jeQ1 = @([pscustomobject]@{ kind = 'test'; class = 'unit'; command = 'cargo test -p seeda'; attempts = @(& $attQ ($t0 - 7200000)) },
         [pscustomobject]@{ kind = 'test'; class = 'unit'; command = 'cargo test -p seedb'; attempts = @(& $attQ ($t0 - 7100000)) })
[void](Import-NeedSeed $dq1 $jeQ1 $seedMachines $cfgQ1 $seedNow)
$keysQ1 = @((Get-Store $dq1).entries | ForEach-Object { "$($_.kind):$($_.key)" })
Assert-True ($keysQ1.Count -eq 4 -and $keysQ1 -ccontains 'exact:cargo test -p live' -and $keysQ1 -ccontains 'family:cargo test -p live') "seed L1: MaxEntries 4, a live command (2 entries) and a seed of two commands (4 entries): both live entries stay ($($keysQ1 -join ', '))"
# L2: a store that has runs of the command is left alone, whatever the seeding clock says (a clock 2 days behind imported an older attempt over a newer live run; here the attempt is also from the future by that clock)
$dq2 = New-TestRoot; $cfgQ2 = @{ Presets = @('cargo'); Window = 1 }
[void](Add-NeedSample $dq2 @{ Machine = 'builder'; Os = 'windows'; Class = 'unit'; Command = @('cargo', 'test', '-p', 'clk'); Config = $cfgQ2; Outcome = 'ok'; Sec = 30; PeakMb = 4000; AvgCores = 1.0; PeakCores = 1.5; CpuSec = 30; Now = $t0 })
$jeQ2 = @([pscustomobject]@{ kind = 'test'; class = 'unit'; command = 'cargo test -p clk'; attempts = @(& $attQ ($t0 - 3600000)) })
$addQ2 = Import-NeedSeed $dq2 $jeQ2 $seedMachines $cfgQ2 ($t0 - 2 * $day)
$exQ2 = @((Get-Store $dq2).entries | Where-Object { $_.kind -eq 'exact' })[0]
Assert-True ($addQ2 -eq 0 -and @($exQ2.samples).Count -eq 1 -and $exQ2.samples[0].peakMemMb -eq 4000) 'seed L2: with the seeding clock 2 days behind, a live 4000 MB run newer than the attempt still blocks it (the live sample stays, nothing is imported)'
# a live sample written between the seed's read of the store and its lock (the 'locked' hook) is seen: the check is made under the lock
$dq3 = New-TestRoot; $script:hookedQ3 = $false
$jeQ3 = @([pscustomobject]@{ kind = 'test'; class = 'unit'; command = $kM2; attempts = @(& $attQ ($t0 - 3600000)) })
$script:NeedHook = { param($n, $a) if ($n -eq 'locked' -and -not $script:hookedQ3) { $script:hookedQ3 = $true; Write-Store5 $dq3 @([ordered]@{ machine = 'builder'; kind = 'exact'; key = $kM2; class = 'unit'; used = $t0; usedN = 1; samples = @(& $sm $t0 6000 1) }, [ordered]@{ machine = 'builder'; kind = 'family'; key = $kM2; class = 'unit'; used = $t0; usedN = 2; samples = @(& $sm $t0 6000 2) }) 2 } }
try { $addQ3 = Import-NeedSeed $dq3 $jeQ3 $seedMachines $seedCfg $seedNow } finally { $script:NeedHook = $null }
$exQ3 = @((Get-Store $dq3).entries | Where-Object { $_.kind -eq 'exact' })[0]
Assert-True ($script:hookedQ3 -and $addQ3 -eq 0 -and @($exQ3.samples).Count -eq 1 -and $exQ3.samples[0].peakMemMb -eq 6000) 'seed L2: a live sample written while the seed waits for the lock is not pushed out by an older attempt (the check is under the lock)'
# a store sample more than a day after the newest attempt is from a clock that stepped: it does not block (the clock of the seed is no reference)
$dq4 = New-TestRoot
[void](Add-ClkF $dq4 $kM2 ($t0 + 40 * $day) 700)
Assert-True ((Import-NeedSeed $dq4 $jeQ3 $seedMachines $seedCfg $seedNow) -eq 0 -and @(Get-Samples5 $dq4 $kM2).Count -eq 1) 'seed L2: a store sample 40 days after the attempt still makes the entry one that has runs: nothing is imported'

# ---- Q8c: a seed fills only the entries the store knows nothing about ----
$cfg8 = @{ Presets = @('cargo'); Window = 3 }
$att8 = { param($ended, $peak = 900) [pscustomobject]@{ machine = 'builder'; started = $ended - 60000; ended = $ended; outcome = 'ok'; peakMemMb = $peak } }
$je8 = { param($cmd, $atts) [pscustomobject]@{ kind = 'test'; class = 'unit'; command = $cmd; attempts = @($atts) } }
function Get-Peaks8($d, [string]$kind, [string]$like) { $e = @((Get-Store $d).entries | Where-Object { $_.kind -eq $kind -and $_.key -like $like })[0]; if ($e) { @(@($e.samples) | ForEach-Object { $_.peakMemMb }) } else { @() } }
function Split-Seed8($out) { @{ N = @($out | Where-Object { $_ -is [int] -or $_ -is [long] })[-1]; Text = (($out | ForEach-Object { "$_" }) -join "`n") } }
# 1: attempts dated ahead of the seeding clock (+30 days, or a corrupt 8.9e15) are no sample: they must not take the window and push out live runs
$d8a = New-TestRoot
foreach ($h in 3, 2, 1) { [void](Add-NeedSample $d8a (New-S @{ Config = $cfg8; Command = @('cargo', 'test', '-p', 'fut'); PeakMb = 4000; Now = $t0 - $h * 3600000 })) }
$k8a = @{ Exact = 'cargo test -p fut'; Family = '' }
$before8a = Get-NeedEstimate (Read-NeedStore $d8a) 'builder' $k8a $null $t0
$r8a = Split-Seed8 @(Import-NeedSeed $d8a @(& $je8 'cargo test -p fut' @((& $att8 ($t0 + 30 * $day)), (& $att8 ($t0 + 30 * $day + 60000)), (& $att8 ($t0 + 30 * $day + 120000)))) $seedMachines $cfg8 $t0 *>&1)
$after8a = Get-NeedEstimate (Read-NeedStore $d8a) 'builder' $k8a $null $t0
Assert-True ($r8a.N -eq 0 -and $r8a.Text -match '3 from the future by this clock: no reader would count it' -and $after8a.Runs -eq 3 -and $after8a.PeakMb -eq 4000 -and $after8a.MemGb -eq $before8a.MemGb) 'seed Q8c-1: three attempts 30 days ahead of the seeding clock import nothing, say why, and leave the estimate of the 3 live runs as it was'
$d8f = New-TestRoot
foreach ($h in 3, 2, 1) { [void](Add-NeedSample $d8f (New-S @{ Config = $cfg8; Command = @('cargo', 'test', '-p', 'cor'); PeakMb = 4000; Now = $t0 - $h * 3600000 })) }
$r8f = Split-Seed8 @(Import-NeedSeed $d8f @(& $je8 'cargo test -p cor' @((& $att8 8.9e15), (& $att8 (8.9e15 + 1000)), (& $att8 (8.9e15 + 2000)))) $seedMachines $cfg8 $t0 *>&1)
Assert-True ($r8f.N -eq 0 -and $r8f.Text -match '3 from the future' -and (@(Get-Peaks8 $d8f 'exact' '*-p cor') -join ',') -eq '4000,4000,4000') 'seed Q8c-1: attempts with a corrupt time of 8.9e15 are not imported either, the live runs stay'
# 4: a far-future attempt of one command touches no other command (there is no ceiling for the batch)
$d8e = New-TestRoot
[void](Add-NeedSample $d8e (New-S @{ Config = $cfg8; Command = @('cargo', 'test', '-p', 'yy'); PeakMb = 4000; Now = $t0 + 10 * $day }))
$r8e = Split-Seed8 @(Import-NeedSeed $d8e @((& $je8 'cargo test -p yy' @(& $att8 ($t0 - 3600000))), (& $je8 'cargo test -p xx' @(& $att8 ($t0 + 20 * $day)))) $seedMachines $cfg8 $t0 *>&1)
Assert-True ($r8e.N -eq 0 -and (@(Get-Peaks8 $d8e 'exact' '*-p yy') -join ',') -eq '4000' -and @(Get-Peaks8 $d8e 'exact' '*-p xx').Count -eq 0 -and $r8e.Text -match '1 from the future' -and $r8e.Text -match '1 the store already has runs of this command') 'seed Q8c-4: an attempt 20 days ahead of command X does not change what happens to command Y (Y has runs: nothing is added)'
# 2: the family is checked too: an older attempt of a sibling command must not replace the live runs in the family window
$d8b = New-TestRoot; $pc8 = @{ Window = 3 }
foreach ($h in 3, 2, 1) { [void](Add-NeedSample $d8b (New-S @{ Config = $pc8; Command = @('powershell', '-File', 't.ps1', '-Name', 'a'); PeakMb = 5000; Now = $t0 - $h * 3600000 })) }
$r8b = Split-Seed8 @(Import-NeedSeed $d8b @(& $je8 'powershell -File t.ps1 -Name b' @((& $att8 ($t0 - 50 * 3600000) 700), (& $att8 ($t0 - 49 * 3600000) 700), (& $att8 ($t0 - 48 * 3600000) 700))) $seedMachines $pc8 $t0 *>&1)
Assert-True ($r8b.N -eq 3 -and (@(Get-Peaks8 $d8b 'family' 'powershell*') -join ',') -eq '5000,5000,5000' -and (@(Get-Peaks8 $d8b 'exact' '*-Name a') -join ',') -eq '5000,5000,5000' -and (@(Get-Peaks8 $d8b 'exact' '*-Name b') -join ',') -eq '700,700,700') 'seed Q8c-2: the family has live runs of -Name a, so the older attempts of -Name b leave it alone (5000 x3) and fill only b''s own new exact entry (700 x3)'
# an entry with no usable sample is unknown to the store: the seed fills it
$d8c = New-TestRoot
Write-Store5 $d8c @([ordered]@{ machine = 'builder'; kind = 'exact'; key = 'cargo test -p core --lib'; class = 'unit'; used = $t0; usedN = 1; samples = @() }) 1
Assert-Equal (Import-NeedSeed $d8c (& $jOne (& $attS 900)) $seedMachines $seedCfg $seedNow) 1 'seed Q8c: an entry that holds no usable sample counts as unknown: the seed fills it'
# 8: the count is of the samples whose entry survived the cut to MaxEntries
$d8d = New-TestRoot
$s8d = @(1..4 | ForEach-Object { @{ Machine = 'builder'; Class = 'unit'; Key = @{ Exact = "cut$_"; Family = '' }; Config = @{ MaxEntries = 2 }; Outcome = 'ok'; Sec = 30; PeakMb = 500 + $_; AvgCores = 0.0; PeakCores = 0.0; CpuSec = 0.0; Now = ($t0 - $_ * 3600000); Clock = $t0; Seed = $true } })
Assert-True ((Add-NeedSamples $d8d $s8d) -eq 2 -and @((Get-Store $d8d).entries).Count -eq 2) 'seed Q8c-8: four seeded commands into a store of MaxEntries 2: two entries survive, and the count says 2 (it said 4)'

# N1: the seed reads the probe file with Read-JsonFile
Assert-True ((Get-Content -LiteralPath (Join-Path $root 'lib\job-needs.ps1') -Raw) -match 'Read-JsonFile \(Join-Path \$Dir "probe-\$Name\.json"\)') 'N1: Get-SeedMemGb reads the probe with Read-JsonFile'

Complete-Tests
