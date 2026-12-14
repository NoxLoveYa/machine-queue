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
Assert-Equal @(@($pe | Where-Object { $_.key -eq 'cargo build' }).samples | ForEach-Object { $_.peakMemMb }) @(700) 'poisoned: the first sweep drops the bad sample of an entry it did not touch'
Assert-True (-not (Test-Path (Join-Path $dP 'needs.json.bad'))) 'poisoned: no .bad is made'
$dP2 = New-TestRoot
Write-Fixture $dP2 @((New-FixEntry '' @((New-FixSample $t0)) 0), (New-FixEntry 'k' @((New-FixSample $t0)) 0 'weird'), $null, 5, (New-FixEntry 'ok key' @((New-FixSample $t0)) 'later')) $t0
Assert-True (Add-NeedSample $dP2 (New-S @{ Now = ($t0 + 1000) })) 'poisoned: entries with no key, another kind, no object or a `used` that is no number do not stop a write'
Assert-Equal @((Get-Store $dP2).entries | ForEach-Object { $_.key } | Sort-Object) @('cargo test -p core --lib', 'cargo test -p core --lib', 'ok key') 'poisoned: only the usable entries are kept'

# the age of the other entries is checked once an hour (the `swept` stamp in the file), the entries of the sample at every write
$dS = New-TestRoot
Write-Fixture $dS @((New-FixEntry 'old job' @((New-FixSample ($t0 - 40 * $day))) ($t0 - 40 * $day))) $t0
[void](Add-NeedSample $dS (New-S @{ Now = ($t0 + 60000) }))
Assert-True (@((Get-Store $dS).entries | Where-Object key -eq 'old job').Count -eq 1) 'sweep: within the hour an untouched entry with only old samples is not looked at'
Assert-Equal (Get-Store $dS).swept $t0 'sweep: ... and the stamp stays'
[void](Add-NeedSample $dS (New-S @{ Now = ($t0 + 2 * 3600000) }))
Assert-True (@((Get-Store $dS).entries | Where-Object key -eq 'old job').Count -eq 0) 'sweep: after an hour the whole store is aged out'
Assert-Equal (Get-Store $dS).swept ($t0 + 2 * 3600000) 'sweep: ... and the stamp is the time of the sweep'
$dS2 = New-TestRoot
Write-Fixture $dS2 @((New-FixEntry 'cargo test -p core --lib' @((New-FixSample ($t0 - 40 * $day)), (New-FixSample ($t0 - 1000))) $t0)) $t0
[void](Add-NeedSample $dS2 (New-S @{ Now = ($t0 + 60000) }))
Assert-Equal @(@((Get-Store $dS2).entries | Where-Object kind -eq 'exact')[0].samples).Count 2 'sweep: the entry of the sample is aged out at once, whatever the stamp (the 40-day-old sample went, the new one came)'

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
Assert-Equal @(@((Get-Store $dF).entries | Where-Object key -eq 'p').samples | ForEach-Object { $_.peakMemMb }) @(600) 'json fallback: ... and a poisoned sample is dropped there too'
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
Test-Writer 'a write that sweeps a store (untouched and empty entries)' { Add-NeedSample $dW2 (New-S) }
Assert-Equal @((Get-Store $dW2).entries | ForEach-Object { $_.key } | Sort-Object) @('cargo test -p core --lib', 'cargo test -p core --lib', 'untouched') 'serializer: ... and the sweep dropped the empty entry'
$dW3 = New-TestRoot
Test-Writer 'a write with characters JSON escapes (accents, a surrogate pair, & < > quotes, a backslash)' { Add-NeedSample $dW3 (New-S @{ Key = @{ Exact = $weirdKey; Family = '' } }) }
Assert-True (@((Get-Store $dW3).entries)[0].key -ceq $weirdKey) 'serializer: ... and ConvertFrom-Json reads the key back as it was'
$script:NeedFastJson = $false
try { [void](Add-NeedSample $dW3 (New-S @{ Now = ($t0 + 1000); Key = @{ Exact = $weirdKey; Family = '' } })) } finally { $script:NeedFastJson = $null }
Assert-True (@((Get-Store $dW3).entries).Count -eq 1 -and @((Get-Store $dW3).entries)[0].key -ceq $weirdKey -and @(@((Get-Store $dW3).entries)[0].samples).Count -eq 2) 'serializer: ... and the other writer keeps it (a store from one path is written on by the other)'

# H1: the cost of a write. A store of about 1 MB (700 entries of 10 samples) is cut to the size limit by one write, in well under a second; at the limit a write costs
# about the same. The figures are printed. Two processes writing at the same time both store their sample.
function New-BigFixture([string]$d, $swept, [int]$bytes) {
    $sb = New-Object Text.StringBuilder; [void]$sb.Append('{"schema":"job-needs/1"'); if ($null -ne $swept) { [void]$sb.Append(',"swept":' + $swept) }; [void]$sb.Append(',"entries":[')
    $i = 0
    while ($sb.Length -lt $bytes) {
        $i++; if ($i -gt 1) { [void]$sb.Append(',') }
        $ss = (1..10 | ForEach-Object { '{"t":' + ($t0 + $i * 1000 + $_) + ',"outcome":"ok","sec":120,"peakMemMb":1500,"avgCores":1.25,"peakCores":3.5,"cpuSec":150.5}' }) -join ','
        [void]$sb.Append('{"machine":"builder","kind":"exact","key":"cargo test -p crate' + $i + ' --lib probe::filters","class":"unit","used":' + ($t0 + $i * 1000) + ',"samples":[' + $ss + ']}')
    }
    [void]$sb.Append(']}'); [IO.File]::WriteAllText((Join-Path $d 'needs.json'), $sb.ToString())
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
$dB = New-TestRoot; [void](New-BigFixture $dB $null 1048576)
$sw = [Diagnostics.Stopwatch]::StartNew(); $okOld = Add-NeedSample $dB (New-S @{ Now = ($t0 + 800000) }); $msOld = $sw.ElapsedMilliseconds
Write-Host "info - Add-NeedSample on a 1 MB store with no sweep stamp (the first write after an older version): $msOld ms"
Assert-True ($okOld -and $msOld -lt 1500 -and (Get-Item (Join-Path $dB 'needs.json')).Length -le 262144) "cost: the first write of an older, stamp-less 1 MB store (it checks every sample once) takes under 1.5 s ($msOld ms)"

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
function Start-TestPs([string]$script, [string[]]$argv) {
    $psi = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', ('-NoProfile -ExecutionPolicy Bypass -File "' + $script + '" ' + (($argv | ForEach-Object { '"' + $_ + '"' }) -join ' '))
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
$old = Invoke-Loop 'oldworker' @{ Code = 0; Abandoned = $false; PeakMb = 1250 }
Assert-True ($old.Code -eq 0 -and $null -eq (Get-Store $old.Dir)) 'queue: a result with no RunSec (an older worker) leaves no sample: the attempt''s stopwatch includes the sync and the wait for a slot'
$fl = Invoke-Loop 'failed' @{ Code = 1; Abandoned = $false; PeakMb = 900; RunSec = 30 }
$fe = if (Get-Store $fl.Dir) { @((Get-Store $fl.Dir).entries | Where-Object kind -eq 'exact')[0] } else { $null }
Assert-True ($fl.Code -eq 1 -and $fe -and @($fe.samples)[0].outcome -eq 'failed') 'queue: a failed attempt (exit 1) is a sample with outcome failed'
Assert-Equal (Get-NeedKey @('powershell', '-File', 'T\A.ps1') 'x' $mBuilder @{}).Exact 'powershell -File t/a.ps1' 'key: the OS comes from the machine object when the config has none'
Assert-Equal (Get-NeedKey @('powershell', '-File', 'T\A.ps1') 'x' 'builder' @{}).Exact 'powershell -File T/A.ps1' 'key: a machine given by name says nothing of its OS'

Complete-Tests
