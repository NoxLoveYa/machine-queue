# Test of the pure parts of the transport (lib/remote-lib.ps1, lib/job-limits.ps1): quoting, the machine object, command and job building, the
# prefix, Env and PathAppend, ssh arguments, the frozen bootstrap, poll line, the toolchain rule, the limits table, the plan, and that every script
# sent to a machine is ASCII and parses (PowerShell parser for Windows, `bash -n` for macOS when Git's bash is installed). No network, no git
# repository, no cargo; about 5 s.
#   powershell -NoProfile -File test\remote.test.ps1
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'assert.ps1')
. (Join-Path $repo 'lib\remote-lib.ps1')
$work = New-TestRoot
function Check([string]$what, $cond) { Add-Result ($cond -eq $true) $what }

# Git's bash, hidden (never WSL's bash.exe; a console-less parent would open a window for a console program).
$gitCmd = (Get-Command git -ErrorAction SilentlyContinue)
$bash = if ($gitCmd) { Join-Path (Split-Path (Split-Path $gitCmd.Source)) 'bin\bash.exe' } else { '' }
if (-not (Test-Path $bash)) { $bash = $null; Write-Host 'note: Git bash not found, the sh checks are skipped' }
function Invoke-Bash([string[]]$a) {
    $psi = New-Object Diagnostics.ProcessStartInfo $bash, (($a | ForEach-Object { '"' + $_.Replace('"', '\"') + '"' }) -join ' ')
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi); $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync(); $p.WaitForExit()
    @{ Code = $p.ExitCode; Out = $o.Result; Err = $e.Result }
}
function Test-PsSyntax([string]$text) {
    $errs = $null; [void][Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$errs); $errs.Count -eq 0
}
function Test-ShSyntax([string]$text) {
    $f = Join-Path $work ([Guid]::NewGuid().ToString('N') + '.sh'); [IO.File]::WriteAllText($f, $text, (New-Object Text.UTF8Encoding $false))
    (Invoke-Bash @('-n', $f.Replace('\', '/'))).Code -eq 0
}
function Test-Ascii([string]$text) { -not ($text.ToCharArray() | Where-Object { [int]$_ -gt 126 -or ([int]$_ -lt 32 -and $_ -notin "`r", "`n", "`t") }) }

# ---- quoting ----
$nasty = "it's a `"quoted`" `$value; & | ``tick"
Check 'Q: round-trips through the PowerShell parser' ((Invoke-Expression (Q $nasty)) -eq $nasty)
Check 'Q: doubles a single quote' ((Q "a'b") -eq "'a''b'")
Check 'QSh: closes, escapes and reopens a single quote' ((QSh "a'b") -eq "'a'\''b'")
# PowerShell reads U+2018..U+201B as single quotes too: a value holding one must not end the string early.
$smart = "a" + [char]0x2019 + "; Write-Output injected; " + [char]0x2018 + "b" + [char]0x201A + [char]0x201B
Check 'Q: typographic single quotes (U+2018..U+201B) stay inside the string' ((Invoke-Expression (Q $smart)) -eq $smart)
Check 'Test-RunId: only the generated shape passes (8 hex digits, and the 4 of the older controllers)' ((Test-RunId '20261212-101010-ab12') -and (Test-RunId '20261212-101010-ab12cd34') -and -not (Test-RunId '20261212-101010-ab12c') -and -not (Test-RunId '20261212-101010-ab12cd345') -and -not (Test-RunId '..\x') -and -not (Test-RunId '20261212-101010-AB12') -and -not (Test-RunId '') -and -not (Test-RunId "20261212-101010-ab12`n"))
Check 'worktree key: leaf plus a short hash of the full path (same leaf elsewhere is another folder)' (
    (Get-WorktreeKey 'C:\a\My Tree') -match '^My_Tree-[0-9a-f]{8}$' -and (Get-WorktreeKey 'C:\a\x') -ne (Get-WorktreeKey 'C:\b\x') -and
    (Get-WorktreeKey 'C:\a\x') -eq (Get-WorktreeKey 'c:/A/x/'))
Check 'norm path: case, slashes and a trailing slash do not matter' ((Get-NormPath 'D:/Work/App/') -eq (Get-NormPath 'd:\work\app'))
if ($bash) {
    $r = Invoke-Bash @('-c', "printf %s $(QSh $nasty)")
    Check 'QSh: round-trips through bash' ($r.Out -eq $nasty)
}

# ---- the machines: a machines folder, a legacy file, a hand-made table ----
$mdir = Join-Path $work 'machines-home'
Write-TestFile (Join-Path $mdir 'config.psd1') "@{ Default = 'a' }"
Write-TestFile (Join-Path $mdir 'machines\a.psd1') "@{ Alias = 'bld-a'; Os = 'Windows'; Root = 'C:\mq\'; MaxJobs = 2; CargoBuildJobs = 8; Classes = @('win'); Env = @{ RC_T = '1' }; PathAppend = @('%USERPROFILE%\.tools\bin') }"
Write-TestFile (Join-Path $mdir 'machines\b.psd1') "@{ Alias = 'bld-b'; Os = 'macos'; Root = '~/mq' }"
Write-TestFile (Join-Path $mdir 'machines\c.psd1') "@{ Alias = 'bld-c'; Os = 'beos'; Root = '/x' }"
$cfg = Import-Machines $mdir
$a = Resolve-Machine $cfg ''
$b = Resolve-Machine $cfg 'b'
Check 'machines: default machine, lowercased OS, trailing slash trimmed' ($a.Name -eq 'a' -and $a.Os -eq 'windows' -and $a.Root -eq 'C:\mq')
Check 'machines: slots, jobs, classes, autocrlf per OS, Env and PathAppend carried' ($a.Slots -eq 2 -and $a.CargoBuildJobs -eq '8' -and $a.Classes -contains 'win' -and $a.Autocrlf -eq 'true' -and $b.Slots -eq 1 -and $b.Autocrlf -eq 'input' -and $a.Env['RC_T'] -eq '1' -and $a.PathAppend.Count -eq 1 -and $b.Classes.Count -eq 0)
function Refused($c, $name) { try { [void](Resolve-Machine $c $name); $false } catch { $true } }
Check 'machines: an unknown machine and an invalid one (bad OS) are refused' ((Refused $cfg 'zz') -and (Refused $cfg 'c'))
Check 'paths: Windows joins with backslash, macOS keeps ~/' ((Join-RemotePath $a 'wt', 'x') -eq 'C:\mq\wt\x' -and (Join-RemotePath $b 'wt', 'x') -eq '~/mq/wt/x')
Check 'push urls: Windows host:C:/path (ssh:// sends a leading slash git refuses), macOS the scp form relative to home' ((Get-PushUrls $a) -join ' ' -eq 'bld-a:C:/mq/repo.git' -and (Get-PushUrls $b) -join ' ' -eq 'bld-b:mq/repo.git')
# the machine objects of the load itself work in the transport too (no Resolve-Machine in between)
$direct = $cfg.Machines['a']
$jd = (New-JobFile $direct ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('x') })) | ConvertFrom-Json
Check 'machines: the load''s own machine object builds a job file (MaxJobs, autocrlf from the OS)' ($jd.slots -eq 2 -and $jd.autocrlf -eq 'true' -and $jd.root -eq 'C:\mq')
# a legacy single file: Slots is read as MaxJobs
$legacyFile = Join-Path $work 'legacy.psd1'
Write-TestFile $legacyFile "@{ Default = 'old'; Machines = @{ old = @{ Alias = 'bld-o'; Os = 'windows'; Root = 'C:\mq'; Slots = 3 } } }"
$lc = Import-Machines $legacyFile
Check 'machines: a legacy single file is read, its Slots count as MaxJobs' ((Resolve-Machine $lc '').MaxJobs -eq 3)
$threw = ''; try { [void](Import-Machines (Join-Path $work 'no-such')) } catch { $threw = "$_" }
Check 'machines: a missing machines path is refused with its name' ($threw -match 'not found')

# Transport 'local' runs the "remote" scripts on this machine: only with a test machines path (MQ_MACHINES), never the default one
$envBefore = $env:MQ_MACHINES
$lcfg = @{ Default = 'l'; Machines = @{ l = @{ Alias = 'l'; Os = 'windows'; Root = (Join-Path $work 'mq-test'); Transport = 'local' } } }
try {
    $env:MQ_MACHINES = ''
    $r1 = Refused $lcfg 'l'
    $env:MQ_MACHINES = (Join-Path $HOME '.machine-queue')
    $r2 = Refused $lcfg 'l'
    $env:MQ_MACHINES = $mdir
    $r3 = Refused $lcfg 'l'
} finally { if ($null -eq $envBefore) { Remove-Item Env:MQ_MACHINES -ErrorAction SilentlyContinue } else { $env:MQ_MACHINES = $envBefore } }
Check 'machines: Transport local is refused with the default machines folder (unset, or MQ_MACHINES naming it)' ($r1 -and $r2)
Check 'machines: Transport local is allowed when MQ_MACHINES names a test folder' (-not $r3)
$env:MQ_MACHINES = $mdir     # (this test process only: the local transport below needs a test path)

# the time limit reports 124 only when the infrastructure's stop (the limit's own) ended the run
Check 'limit: 124 only when the run was stopped by the limit (infra says stopped by -Stop), never for a command that ended itself' (
    (Test-StoppedByLimit $true 'stopped by -Stop') -and (Test-StoppedByLimit $true 'stopped by -Stop (the runner was ended by pid)') -and
    -not (Test-StoppedByLimit $true '') -and -not (Test-StoppedByLimit $true 'preempted: the busy flag says ''now''') -and -not (Test-StoppedByLimit $false 'stopped by -Stop'))
# the runner's own endings are results of their own, never infrastructure (the queue retries only infrastructure)
$e1 = Get-RunnerEnd 124 'hung: no CPU for 300 s (tree: cl.exe 4120 12.0 s, cargo.exe 5000 0.4 s)'; $e2 = Get-RunnerEnd 124 'time limit 3600 s'; $e3 = Get-RunnerEnd 130 'stopped by hand: -Stop'
Check 'runner end: hung (124), the runner''s time limit (124) and a stop by hand (130) are results, with their reason' ($e1.Code -eq 124 -and $e1.Reason -like 'hung: no CPU for 300 s (tree: cl.exe*' -and $e2.Code -eq 124 -and $e2.Reason -eq 'time limit 3600 s' -and $e3.Code -eq 130 -and $e3.Reason -eq 'stopped by hand: -Stop')
Check 'runner end: anything else keeps the old reading (a command''s own 124 or 130, exit 3 with an infrastructure reason, no exit yet)' (
    $null -eq (Get-RunnerEnd 124 '') -and $null -eq (Get-RunnerEnd 124 'stopped by -Stop') -and $null -eq (Get-RunnerEnd 130 '') -and $null -eq (Get-RunnerEnd 3 'stopped by -Stop') -and $null -eq (Get-RunnerEnd 3 'stopped by hand: -Stop') -and $null -eq (Get-RunnerEnd $null 'hung: no CPU for 5 s'))

# ---- prelude and job file ----
$pw = New-Prelude 'windows' ([ordered]@{ Action = 'poll'; Root = 'C:\r c'; Offset = 12; Note = "it's" })
Invoke-Expression $pw
Check 'prelude (Windows): sets the variables, quotes survive, ints stay ints' ($Action -eq 'poll' -and $Root -eq 'C:\r c' -and $Offset -eq 12 -and $Note -eq "it's")
$pu = New-Prelude 'macos' ([ordered]@{ Action = 'poll'; Root = '~/mq'; RunId = 'r1'; JobB64 = 'QQ=='; Offset = 12; MQ_PREFIX = 'zz'; PathAppend = '/a:~/b'; HeavyStateGlob = 'x/*.state' })
Check 'prelude (macOS): upper-case names, "$HOME" for ~/, bare ints' ($pu -match "(?m)^ACTION='poll'$" -and $pu -match '(?m)^ROOT="\$HOME"''/mq''$' -and $pu -match '(?m)^RUN_ID=''r1''$' -and $pu -match '(?m)^JOB_B64=' -and $pu -match '(?m)^OFFSET=12$')
Check 'prelude (macOS): MQ_PREFIX keeps its name, PathAppend and HeavyStateGlob become PATH_APPEND and HEAVY_STATE_GLOB' ($pu -match "(?m)^MQ_PREFIX='zz'$" -and $pu -match "(?m)^PATH_APPEND='/a:~/b'$" -and $pu -match "(?m)^HEAVY_STATE_GLOB='x/\*\.state'$")
$cmd = @('cargo', 'test', '-p', 'x y', "it's", 'a"b', '$HOME', '--lib')
$jw = New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'wip/w'; Command = $cmd })
$o = $jw | ConvertFrom-Json
Check 'job file (Windows): JSON keeps every argument exactly, slots and autocrlf' (((@($o.command)) -join '|') -eq ($cmd -join '|') -and $o.slots -eq 2 -and $o.autocrlf -eq 'true' -and $o.root -eq 'C:\mq')
$jo = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'wip/w'; Command = @('x'); RepoId = 'abc123'; OwnerPath = 'e:\p\w' })) | ConvertFrom-Json
Check 'job file (Windows): owner marker data and the default limits (300 s no poller, 600 s slot wait)' ($jo.repoId -eq 'abc123' -and $jo.ownerPath -eq 'e:\p\w' -and $jo.pollLimit -eq 300 -and $jo.slotLimit -eq 600)
$env:MQ_REMOTE_POLL_LIMIT = '7'; $env:MQ_REMOTE_SLOT_LIMIT = '9'
$jo = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'wip/w'; Command = @('x') })) | ConvertFrom-Json
$jm = New-JobFile $b ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'wip/w'; Command = @('x'); RepoId = 'abc123'; OwnerPath = 'e:\p\w' })
Remove-Item Env:MQ_REMOTE_POLL_LIMIT, Env:MQ_REMOTE_SLOT_LIMIT
Check 'job file: the limits can be shortened by environment (the tests do), on both OS' ($jo.pollLimit -eq 7 -and $jo.slotLimit -eq 9 -and $jm -match "(?m)^JOB_POLL_LIMIT=7$" -and $jm -match "(?m)^JOB_SLOT_LIMIT=9$" -and $jm -match "(?m)^JOB_REPO_ID='abc123'$" -and $jm -match "(?m)^JOB_OWNER_PATH=")
# the runner's own watch: limit, hang window and CPU threshold (none given = no limit, no window, 2 CPU-seconds), on both OS
$jl = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'wip/w'; Command = @('x'); Limit = 3600; IdleSeconds = 600; IdleCpu = 1.5 })) | ConvertFrom-Json
$jlm = New-JobFile $b ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'wip/w'; Command = @('x'); Limit = 3600; IdleSeconds = 600; IdleCpu = 1.5 })
$jl0 = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'wip/w'; Command = @('x') })) | ConvertFrom-Json
$jl0m = New-JobFile $b ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'wip/w'; Command = @('x') })
Check 'job file: limit, idleSeconds and idleCpuSeconds reach the runner (JSON on Windows, JOB_LIMIT, JOB_IDLE_SECONDS, JOB_IDLE_CPU on macOS); without them 0, 0 and 2' (
    $jl.limit -eq 3600 -and $jl.idleSeconds -eq 600 -and $jl.idleCpuSeconds -eq 1.5 -and $jlm -match '(?m)^JOB_LIMIT=3600$' -and $jlm -match '(?m)^JOB_IDLE_SECONDS=600$' -and $jlm -match '(?m)^JOB_IDLE_CPU=1\.5$' -and
    $jl0.limit -eq 0 -and $jl0.idleSeconds -eq 0 -and $jl0.idleCpuSeconds -eq 2 -and $jl0m -match '(?m)^JOB_LIMIT=0$' -and $jl0m -match '(?m)^JOB_IDLE_SECONDS=0$' -and $jl0m -match '(?m)^JOB_IDLE_CPU=2$')
$jc = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'wip/w'; Command = @('x'); Clone = 'e:\p\.git' })) | ConvertFrom-Json
$jcm = New-JobFile $b ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'wip/w'; Command = @('x'); Clone = 'e:\p\.git' })
Check 'job file: the clone (common git dir) goes into the marker data, on both OS' ($jc.clonePath -eq 'e:\p\.git' -and $jcm -match "(?m)^JOB_CLONE_PATH='e:\\p\\\.git'$")
Check 'job file: the controller''s name goes into the marker data, on both OS' ($jc.controller -ceq [Environment]::MachineName -and $jcm -match "(?m)^JOB_CONTROLLER='$([regex]::Escape([Environment]::MachineName))'$")
$env:MQ_REMOTE_TEST_DELAY_BEFORE_RUN_MS = '3000'; $env:MQ_REMOTE_TEST_START_UNREADABLE = '1'
$jh = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('x') })) | ConvertFrom-Json
$jhm = New-JobFile $b ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('x') })
Remove-Item Env:MQ_REMOTE_TEST_DELAY_BEFORE_RUN_MS, Env:MQ_REMOTE_TEST_START_UNREADABLE
$jn = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('x') })) | ConvertFrom-Json
Check 'job file: test hooks (MQ_REMOTE_TEST_*) become job fields only when set' ($jh.testDelayBeforeRunMs -eq 3000 -and $jh.testStartUnreadable -eq 1 -and $jhm -match '(?m)^JOB_TEST_DELAY_BEFORE_RUN_MS=3000$' -and $jhm -match '(?m)^JOB_TEST_START_UNREADABLE=1$' -and $null -eq $jn.testDelayBeforeRunMs -and $null -eq $jn.testStartUnreadable)
$one = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('hostname') })) | ConvertFrom-Json
Check 'job file (Windows): a one-word command stays an array' (@($one.command).Count -eq 1 -and $one.command[0] -eq 'hostname')
$ju = New-JobFile $b ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'wip/w'; Command = $cmd })
Check 'job file (macOS): LF only, one JOB_CMD array' ($ju -notmatch "`r" -and $ju -match "(?m)^JOB_CMD=\('cargo' ")
# the run's own refs, the commit the runner must find at HEAD, and the checkout mode (docs/transport/sync.md "Sync", docs/scheduler.md "Checkout")
$sha = 'ab' * 20
$jk = (New-JobFile $a ([ordered]@{ RunId = '20261214-120000-ab12'; Worktree = 'w'; Ref = (Get-RunRef '20261214-120000-ab12'); Commit = $sha.ToUpperInvariant(); Command = @('x') })) | ConvertFrom-Json
$jkp = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Commit = $sha; Checkout = 'per-run'; Command = @('x') })) | ConvertFrom-Json
$jkm = New-JobFile $b ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Commit = $sha; Checkout = 'per-run'; Command = @('x') })
$jkd = New-JobFile $b ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Commit = $sha; Checkout = 'anything'; Command = @('x') })
Check 'run refs: wip-run/<run id> and wipsub-run/<run id>/<key> are two folders of the ref tree (no file/folder clash), and the worktree''s name is not in them' (
    (Get-RunRef '20261214-120000-ab12') -eq 'wip-run/20261214-120000-ab12' -and (Get-SubRef '20261214-120000-ab12' 'libs/sub') -eq 'wipsub-run/20261214-120000-ab12/2848795fc7d0df61' -and
    (Get-RunRef 'a') -notlike 'wip/*' -and (Get-SubRef 'a' 'x') -notlike 'wip-run*')
Check 'job file: the commit (lower case) and the checkout mode reach the runner on both OS; the default and anything but per-run is shared' (
    $jk.commit -eq $sha -and $jk.ref -eq 'wip-run/20261214-120000-ab12' -and $jk.checkout -eq 'shared' -and $jkp.checkout -eq 'per-run' -and $jkm -match "(?m)^JOB_COMMIT='$sha'$" -and $jkm -match "(?m)^JOB_CHECKOUT='per-run'$" -and $jkd -match "(?m)^JOB_CHECKOUT='shared'$")
# the slot wait is capped at 12 h (the agent's prune deletes a run's refs 24 h after its commit), and `subs` / JOB_SUBS list the pushed submodules (key -> sha) for the runner's M2 check
$env:MQ_REMOTE_SLOT_LIMIT = '999999'
$jcap = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Commit = $sha; Command = @('x') })) | ConvertFrom-Json
$jcapm = New-JobFile $b ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Commit = $sha; Command = @('x') })
$env:MQ_REMOTE_SLOT_LIMIT = '43200'
$jcap2 = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Commit = $sha; Command = @('x') })) | ConvertFrom-Json
Remove-Item Env:MQ_REMOTE_SLOT_LIMIT
Check 'job file: MQ_REMOTE_SLOT_LIMIT is capped at 43200 s (12 h), on both OS; 43200 itself passes' ($jcap.slotLimit -eq 43200 -and $jcapm -match '(?m)^JOB_SLOT_LIMIT=43200$' -and $jcap2.slotLimit -eq 43200)
$subKey = Get-SubKey 'libs/sub'; $subSha = 'cd' * 20
$jsub = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Commit = $sha; Subs = ([ordered]@{ $subKey = $subSha.ToUpperInvariant() }); Command = @('x') })) | ConvertFrom-Json
$jsubm = New-JobFile $b ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Commit = $sha; Subs = ([ordered]@{ $subKey = $subSha }); Command = @('x') })
$jnosub = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Commit = $sha; Command = @('x') })) | ConvertFrom-Json
$jnosubm = New-JobFile $b ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Commit = $sha; Command = @('x') })
Check 'job file: the pushed submodules travel as subs (key -> sha, lower case; JOB_SUBS+=(key=sha) on macOS); none, none' (
    $jsub.subs.$subKey -eq $subSha -and $jsubm -match "(?m)^JOB_SUBS\+=\($subKey=$subSha\)$" -and $null -eq $jnosub.subs -and $jnosubm -notmatch 'JOB_SUBS')
if ($bash) {
    $jf = Join-Path $work 'job.sh'; [IO.File]::WriteAllText($jf, $ju, (New-Object Text.UTF8Encoding $false))
    $r = Invoke-Bash @('-c', ". '$($jf.Replace('\', '/'))'; HOME=/h; printf '%s|' `"`$JOB_RUN_ID`" `"`${JOB_CMD[@]}`"; printf '%s' `"`$JOB_AUTOCRLF`"")
    Check 'job file (macOS): sourced by bash it gives back every argument' ($r.Out -eq (@('r1') + $cmd -join '|') + '|input')
}

# ---- the prefix (docs/transport/calls.md "The prefix"): default mq, the project's Prefix once Set-RemotePrefix has it ----
$jp0 = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('x') })) | ConvertFrom-Json
$jp0m = New-JobFile $b ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('x') })
$ag0 = Get-AgentScript $a 'poll' ([ordered]@{ RunId = 'r1'; Offset = '0' })
Check 'prefix: without Set-RemotePrefix the default is mq, in the job file (prefix / JOB_PREFIX) and in the agent prelude (MQ_PREFIX)' ((Get-RemotePrefix) -eq 'mq' -and $jp0.prefix -eq 'mq' -and $jp0m -match "(?m)^JOB_PREFIX='mq'$" -and $ag0 -match "(?m)^\`$MQ_PREFIX = 'mq'\r?$")
Set-RemotePrefix 'zz'
try {
    $jp1 = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('x') })) | ConvertFrom-Json
    $jp1m = New-JobFile $b ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('x') })
    $ag1 = Get-AgentScript $a 'prepare' ([ordered]@{ Interactive = 0 }); $ag1m = Get-AgentScript $b 'poll' ([ordered]@{ RunId = 'r1'; Offset = '0' })
    Check 'prefix: Set-RemotePrefix reaches the job file on both OS and the agent prelude on both OS' ($jp1.prefix -eq 'zz' -and $jp1m -match "(?m)^JOB_PREFIX='zz'$" -and $ag1 -match "(?m)^\`$MQ_PREFIX = 'zz'\r?$" -and $ag1m -match "(?m)^MQ_PREFIX='zz'$")
} finally { Set-RemotePrefix 'mq' }
$bad = 0; foreach ($p in 'A', '1x', 'a b', 'a/b', '', 'toolongtoolongtoolong') { try { Set-RemotePrefix $p } catch { $bad++ } }
Check 'prefix: a prefix that is not 1-16 lowercase letters, digits or - (starting with a letter) is refused, and the old value stays' ($bad -eq 6 -and (Get-RemotePrefix) -eq 'mq')
Check 'prefix: the agent and the runner name the task, the marker and the cleanup line with it (no hard-coded name)' (
    ([IO.File]::ReadAllText((Join-Path $repo 'remote\agent.ps1')) -match '\$MQ_PREFIX-run-' -and [IO.File]::ReadAllText((Join-Path $repo 'remote\agent.ps1')) -match '\$MQ_PREFIX-cleanup:' -and [IO.File]::ReadAllText((Join-Path $repo 'remote\runner.ps1')) -match '\.\$prefix-owner'))

# ---- Env and PathAppend ----
$jv = (New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('x'); Env = [ordered]@{ RC_T = '2'; EXTRA = 'e' } })) | ConvertFrom-Json
$jvm = New-JobFile ($cfg.Machines['b']) ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('x'); Env = [ordered]@{ EXTRA = "it's" } })
Check 'job file (Windows): the machine''s Env first, the job''s own pairs after it and winning; PathAppend as a list' ($jv.env.RC_T -eq '2' -and $jv.env.EXTRA -eq 'e' -and @($jv.pathAppend).Count -eq 1 -and $jv.pathAppend[0] -eq '%USERPROFILE%\.tools\bin' -and $jhm -notmatch 'JOB_PATH_APPEND')
$mEnv = [pscustomobject]@{ Name = 'e'; Alias = 'x'; Os = 'macos'; Root = '~/mq'; MaxJobs = 1; Transport = 'ssh'; Env = [ordered]@{ A = '1'; B = 'two words' }; PathAppend = @('~/tools/bin', '/opt/x/bin'); Heavy = @{} }
$jem = New-JobFile $mEnv ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('x'); Env = [ordered]@{ A = '9' } })
Check 'job file (macOS): JOB_ENV+=(NAME=value) lines for the machine Env and the job pairs (one line per name, the job''s value wins, no export line), JOB_PATH_APPEND colon-separated' (
    $jem -match "(?m)^JOB_ENV\+=\(A='9'\)$" -and $jem -match "(?m)^JOB_ENV\+=\(B='two words'\)$" -and $jem -notmatch "(?m)^JOB_ENV\+=\(A='1'\)$" -and $jem -notmatch '(?m)^export ' -and $jem -match "(?m)^JOB_PATH_APPEND='~/tools/bin:/opt/x/bin'$" -and $jvm -match "(?m)^JOB_ENV\+=\(EXTRA='it'\\''s'\)$")
# (a backstop: mq remote -Env and the machine files refuse these names long before the job file is made; the job file refuses them on both systems)
foreach ($bad in 'JOB_LIMIT', 'MQ_REMOTE_RUN', 'JOB_TEST_DISK_FULL') {
    foreach ($mm in @(@('macOS', $mEnv), @('Windows', $a))) {
        $msg = ''; try { [void](New-JobFile $mm[1] ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('x'); Env = [ordered]@{ $bad = '0' } })) } catch { $msg = $_.Exception.Message }
        Check "job file ($($mm[0])): the Env name $bad (JOB_* / MQ_*, the runner's own) is refused with a clear error" ($msg -match "'$bad' cannot be set.*JOB_ or MQ_")
    }
}
# the runner starts the command as `env -- ...`: a first word with `=` would be read as a variable, so macOS refuses it; a first word that starts with `-` is fine (`--`)
$msgEq = ''; try { [void](New-JobFile $mEnv ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('FOO=1', 'make') })) } catch { $msgEq = $_.Exception.Message }
Check 'job file (macOS): a first command word with = is refused with a clear error (env would read it as a variable)' ($msgEq -match "first word 'FOO=1' contains '='.*-Env NAME=value")
$msgEq2 = ''; try { [void](New-JobFile $mEnv ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('bash', '-c', 'echo a=b') })) } catch { $msgEq2 = $_.Exception.Message }
$jdash = New-JobFile $mEnv ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('-x', 'a=b') })
Check 'job file (macOS): an = in a later word is fine, and a first word starting with - is written as it is (the runner passes --)' ($msgEq2 -eq '' -and $jdash -match "(?m)^JOB_CMD=\('-x' 'a=b'\)$")
Check 'job file (Windows): a first word with = is fine there' ((New-JobFile $a ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('FOO=1') })) -match 'FOO=1')
# a machine file whose Env names a JOB_ or MQ_ variable is invalid on either system (the machine is refused with the reason, in mq machine list and -Status too)
$mdirBad = Join-Path $work 'machines-badenv'
Write-TestFile (Join-Path $mdirBad 'machines\w-badenv.psd1') "@{ Alias = 'bld-w'; Os = 'windows'; Root = 'C:\mq'; Env = @{ MQ_X = '1'; OK_VAR = '2' } }"
Write-TestFile (Join-Path $mdirBad 'machines\m-badenv.psd1') "@{ Alias = 'bld-m'; Os = 'macos'; Root = '~/mq'; Env = @{ JOB_X = '1' } }"
$cfgBad = Import-Machines $mdirBad
foreach ($bn in 'w-badenv', 'm-badenv') {
    $bm = $cfgBad.Machines[$bn]; $bmsg = ''; try { [void](Resolve-Machine $cfgBad $bn) } catch { $bmsg = $_.Exception.Message }
    Check "machine config: $bn (Env with a JOB_/MQ_ name) is invalid, with the reason, and Resolve-Machine refuses it ($bmsg)" ($bm.State -eq 'invalid' -and (@($bm.Errors) -join ';') -match "Env: '(MQ|JOB)_X' cannot be set.*JOB_ or MQ_" -and $bmsg -match 'is invalid' -and (Format-MachineState $bm) -match 'invalid: .*cannot be set')
}
Check 'machine config: a machine file with a clean Env stays valid (the early refusal is only for the runner''s names)' ($cfg.Machines['a'].State -eq 'enabled')
if ($bash) {
    $jf3 = Join-Path $work 'job3.sh'; [IO.File]::WriteAllText($jf3, $jem, (New-Object Text.UTF8Encoding $false))
    $r = Invoke-Bash @('-c', ". '$($jf3.Replace('\', '/'))'; printf '%s|%s|%s|%s' `"`${JOB_ENV[0]}`" `"`${JOB_ENV[1]}`" `"`$JOB_PATH_APPEND`" `"`${A-unset}`"")
    Check 'job file (macOS): sourced by bash it lists the variables as JOB_ENV elements (nothing is set in the sourcing shell) and gives the PathAppend string' ($r.Out -eq 'A=9|B=two words|~/tools/bin:/opt/x/bin|unset')
}
$pa = Get-AgentScript $a 'prepare' ([ordered]@{ Interactive = 0 }); $pam = Get-AgentScript $mEnv 'poll' ([ordered]@{ RunId = 'r1'; Offset = '0' })
Check 'agent prelude: PathAppend joined by ; (Windows) and : (macOS), absent when the machine has none' ($pa -match "(?m)^\`$PathAppend = '%USERPROFILE%\\\.tools\\bin'\r?$" -and $pam -match "(?m)^PATH_APPEND=`"\`$HOME`"'/tools/bin:/opt/x/bin'$" -and (Get-AgentScript $b 'poll' ([ordered]@{ RunId = 'r1'; Offset = '0' })) -notmatch '(?m)^PATH_APPEND=')

# ---- the heavy keys reach the probe, only the probe ----
$mHeavy = [pscustomobject]@{ Name = 'h'; Alias = 'x'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 1; Transport = 'ssh'; Env = @{}; PathAppend = @(); Heavy = @{ Match = 'analysis'; Ignore = '--serve'; StateGlob = 'projects\*.state' } }
$hp = Get-AgentScript $mHeavy 'probe' ([ordered]@{})
$hpm = Get-AgentScript ([pscustomobject]@{ Name = 'h'; Alias = 'x'; Os = 'macos'; Root = '~/mq'; MaxJobs = 1; Transport = 'ssh'; Env = @{}; PathAppend = @(); Heavy = $mHeavy.Heavy }) 'probe' ([ordered]@{})
Check 'probe: the machine''s Heavy.Match, Ignore and StateGlob are sent as HeavyMatch, HeavyIgnore, HeavyStateGlob (HEAVY_* on macOS), and not with another action' (
    $hp -match "(?m)^\`$HeavyMatch = 'analysis'\r?$" -and $hp -match "(?m)^\`$HeavyIgnore = '--serve'\r?$" -and $hp -match "(?m)^\`$HeavyStateGlob = 'projects\\\*\.state'\r?$" -and $hpm -match "(?m)^HEAVY_MATCH='analysis'$" -and $hpm -match "(?m)^HEAVY_IGNORE='--serve'$" -and
    (Get-AgentScript $mHeavy 'poll' ([ordered]@{ RunId = 'r1'; Offset = '0' })) -notmatch '(?m)^\$Heavy(Match|Ignore|StateGlob) =' -and (Get-AgentScript $mHeavy 'prepare' ([ordered]@{})) -notmatch '(?m)^\$PathAppend =' -and (Get-AgentScript $a 'probe' ([ordered]@{})) -notmatch '(?m)^\$HeavyMatch =')

# ---- dynamic jobs: MaxJobs and the capacity keys, the thread grant in the job file ----
$c2 = @{ Default = 'both'; Machines = @{
    both = @{ Alias = 'x'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 4; Slots = 1; KeepFreeGb = 6; MemGb = 32; Threads = 16; TestThreads = 8 }
    old = @{ Alias = 'x'; Os = 'windows'; Root = 'C:\mq'; Slots = 3 }
    none = @{ Alias = 'x'; Os = 'macos'; Root = '~/mq' }
    t4 = @{ Alias = 'x'; Os = 'windows'; Root = 'C:\mq'; MaxJobs = 2; TestThreads = 4; CargoBuildJobs = 6 }
    mini = @{ Alias = 'x'; Os = 'macos'; Root = '~/mq'; MaxJobs = 3; CargoBuildJobs = 4 } } }
$mBoth = Resolve-Machine $c2 'both'; $mOld = Resolve-Machine $c2 'old'; $mNone = Resolve-Machine $c2 'none'; $mT4 = Resolve-Machine $c2 't4'; $mMini = Resolve-Machine $c2 'mini'
Check 'config: MaxJobs wins over Slots; Slots alone is the cap and is flagged as the old key; neither gives 1' ($mBoth.MaxJobs -eq 4 -and -not $mBoth.SlotsLegacy -and $mOld.MaxJobs -eq 3 -and $mOld.SlotsLegacy -and $mOld.Slots -eq 3 -and $mNone.MaxJobs -eq 1 -and -not $mNone.SlotsLegacy)
Check 'config: KeepFreeGb, MemGb and Threads are read ("" when absent)' ($mBoth.KeepFreeGb -eq '6' -and $mBoth.MemGb -eq '32' -and $mBoth.Threads -eq '16' -and $mOld.KeepFreeGb -eq '' -and $mOld.MemGb -eq '' -and $mOld.Threads -eq '')
$jbase = { param($g) $j = [ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('x') }; if ($g) { $j['Threads'] = $g }; $j }
$jg8 = (New-JobFile $mBoth (& $jbase 8)) | ConvertFrom-Json; $jg16 = (New-JobFile $mBoth (& $jbase 16)) | ConvertFrom-Json; $jg0 = (New-JobFile $mBoth (& $jbase 0)) | ConvertFrom-Json
$jt4 = (New-JobFile $mT4 (& $jbase 8)) | ConvertFrom-Json; $jt4n = (New-JobFile $mT4 (& $jbase 0)) | ConvertFrom-Json
Check 'job file (Windows): the thread grant goes into env CARGO_BUILD_JOBS and RUST_TEST_THREADS, capped by the machine''s TestThreads 8 / 4 and CargoBuildJobs 6; slots = MaxJobs' ($jg8.env.CARGO_BUILD_JOBS -eq '8' -and $jg8.env.RUST_TEST_THREADS -eq '8' -and $jg8.slots -eq 4 -and $jg16.env.CARGO_BUILD_JOBS -eq '16' -and $jg16.env.RUST_TEST_THREADS -eq '8' -and $jt4.env.CARGO_BUILD_JOBS -eq '6' -and $jt4.env.RUST_TEST_THREADS -eq '4' -and $jt4.slots -eq 2)
Check 'job file (Windows): without a grant (a direct run) the machine''s own caps stay, and no value is invented' ($null -eq $jg0.env.CARGO_BUILD_JOBS -and $jg0.env.RUST_TEST_THREADS -eq '8' -and $jt4n.env.CARGO_BUILD_JOBS -eq '6' -and $jt4n.env.RUST_TEST_THREADS -eq '4' -and $null -eq $jg0.cargoBuildJobs -and $null -eq $jg0.testThreads)
$jsg = New-JobFile $mMini (& $jbase 6); $jsn = New-JobFile $mMini (& $jbase 0); $jsw = New-JobFile $mNone (& $jbase 0)
Check 'job file (macOS): JOB_ENV CARGO_BUILD_JOBS and RUST_TEST_THREADS carry the grant (6, CargoBuildJobs 4 caps the build threads), JOB_SLOTS = MaxJobs; without a grant the machine''s caps, no line when none; no JOB_CARGO_BUILD_JOBS any more' (
    $jsg -match "(?m)^JOB_SLOTS=3$" -and $jsg -match "(?m)^JOB_ENV\+=\(CARGO_BUILD_JOBS='4'\)$" -and $jsg -match "(?m)^JOB_ENV\+=\(RUST_TEST_THREADS='6'\)$" -and $jsn -match "(?m)^JOB_ENV\+=\(CARGO_BUILD_JOBS='4'\)$" -and $jsn -notmatch 'RUST_TEST_THREADS' -and $jsw -match "(?m)^JOB_SLOTS=1$" -and $jsw -notmatch 'CARGO_BUILD_JOBS' -and $jsg -notmatch 'JOB_CARGO_BUILD_JOBS|JOB_TEST_THREADS')
$jte = (New-JobFile $mBoth ([ordered]@{ RunId = 'r1'; Worktree = 'w'; Ref = 'r'; Command = @('x'); Threads = 8; ThreadEnv = @{ Build = 'BUILD_JOBS'; Test = 'TEST_THREADS' } })) | ConvertFrom-Json
Check 'job file: ThreadEnv names the variables of the thread grant (the preset''s own)' ($jte.env.BUILD_JOBS -eq '8' -and $jte.env.TEST_THREADS -eq '8' -and $null -eq $jte.env.CARGO_BUILD_JOBS)
if ($bash) {
    $jf2 = Join-Path $work 'job2.sh'; [IO.File]::WriteAllText($jf2, $jsg, (New-Object Text.UTF8Encoding $false))
    $r = Invoke-Bash @('-c', ". '$($jf2.Replace('\', '/'))'; printf '%s|%s' `"`$JOB_SLOTS`" `"`${JOB_ENV[*]}`"")
    Check 'job file (macOS): sourced by bash it gives the slots and the two caps as JOB_ENV elements' ($r.Out -eq '3|CARGO_BUILD_JOBS=4 RUST_TEST_THREADS=6')
}
$runnerPs = [IO.File]::ReadAllText((Join-Path $repo 'remote\runner.ps1'))
Check 'runner (Windows): the thread variables are not special any more (no cargoBuildJobs / testThreads field read); MQ_REMOTE_RUN is set; no tool path is hard-coded' (
    $runnerPs -notmatch 'job\.cargoBuildJobs|job\.testThreads|\.cargo' -and $runnerPs -match '\$env:MQ_REMOTE_RUN')

# ---- ssh ----
$rc = Get-RemoteCommand $a
$enc = $rc.Substring($rc.IndexOf('-EncodedCommand ') + 16)
$boot = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($enc))
Check 'remote command (Windows): short, reads the script from stdin' ($rc.Length -lt 3000 -and $boot -match 'OpenStandardInput' -and (Test-PsSyntax $boot))
Check 'remote command (Windows): the stdin read is bounded (30 s), then the call exits 255' ($boot -match '=30000-' -and $boot -match 'Exit\(255\)' -and $boot -match '-eq 0\)\{break\}' -and $boot -notmatch 'ReadToEnd')
$bootLong = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String((Get-RemoteCommand $a $true).Substring((Get-RemoteCommand $a $true).IndexOf('-EncodedCommand ') + 16)))
Check 'remote command (Windows): the long bootstrap differs from the short one only by a comment; the legacy one is the unbounded read' ($bootLong -eq "$boot;#long" -and (Get-BootText $false 30000 $true) -match 'Console\]::In\.ReadToEnd' -and (Get-BootB64 $false) -ne (Get-BootB64 $false 30000 $true))
# The bootstrap is FROZEN byte for byte: a leftover call of an older controller on a shared worker is recognised by its exact command line, and an
# older controller recognises ours the same way. These are the base64 texts of the extraction base (the release this transport was moved from): the short one, the
# long one, the unbounded legacy one and the 3 s read the tests use. A change to the text needs the old text added to the legacy list
# (docs/transport/calls.md "The bootstrap"), never an edit of these.
$frozen = @{
    Short  = 'JABQAHIAbwBnAHIAZQBzAHMAUAByAGUAZgBlAHIAZQBuAGMAZQA9ACcAUwBpAGwAZQBuAHQAbAB5AEMAbwBuAHQAaQBuAHUAZQAnADsAJABFAHIAcgBvAHIAQQBjAHQAaQBvAG4AUAByAGUAZgBlAHIAZQBuAGMAZQA9ACcAUwB0AG8AcAAnADsAJAByAGMAUwA9AFsAQwBvAG4AcwBvAGwAZQBdADoAOgBPAHAAZQBuAFMAdABhAG4AZABhAHIAZABJAG4AcAB1AHQAKAApADsAJAByAGMATQA9AE4AZQB3AC0ATwBiAGoAZQBjAHQAIABJAE8ALgBNAGUAbQBvAHIAeQBTAHQAcgBlAGEAbQA7ACQAcgBjAEIAPQBOAGUAdwAtAE8AYgBqAGUAYwB0ACAAYgB5AHQAZQBbAF0AIAA2ADUANQAzADYAOwAkAHIAYwBUAD0AWwBEAGkAYQBnAG4AbwBzAHQAaQBjAHMALgBTAHQAbwBwAHcAYQB0AGMAaABdADoAOgBTAHQAYQByAHQATgBlAHcAKAApADsAdwBoAGkAbABlACgAJAB0AHIAdQBlACkAewAkAHIAYwBSAD0AJAByAGMAUwAuAFIAZQBhAGQAQQBzAHkAbgBjACgAJAByAGMAQgAsADAALAA2ADUANQAzADYAKQA7ACQAcgBjAFcAPQAzADAAMAAwADAALQBbAGkAbgB0AF0AJAByAGMAVAAuAEUAbABhAHAAcwBlAGQATQBpAGwAbABpAHMAZQBjAG8AbgBkAHMAOwBpAGYAKAAkAHIAYwBXACAALQBsAHQAIAAxACAALQBvAHIAIAAtAG4AbwB0ACAAJAByAGMAUgAuAFcAYQBpAHQAKAAkAHIAYwBXACkAKQB7AFsAQwBvAG4AcwBvAGwAZQBdADoAOgBFAHIAcgBvAHIALgBXAHIAaQB0AGUATABpAG4AZQAoACcAcgBjADoAIABuAG8AIABzAGMAcgBpAHAAdAAgAG8AbgAgAHMAdABkAGkAbgAgAHcAaQB0AGgAaQBuACAAMwAwACAAcwAnACkAOwBbAEUAbgB2AGkAcgBvAG4AbQBlAG4AdABdADoAOgBFAHgAaQB0ACgAMgA1ADUAKQB9ADsAJAByAGMATgA9ACQAcgBjAFIALgBSAGUAcwB1AGwAdAA7AGkAZgAoACQAcgBjAE4AIAAtAGwAdAAgADEAKQB7AGIAcgBlAGEAawB9ADsAJAByAGMATQAuAFcAcgBpAHQAZQAoACQAcgBjAEIALAAwACwAJAByAGMATgApADsAaQBmACgAJAByAGMAQgBbACQAcgBjAE4ALQAxAF0AIAAtAGUAcQAgADAAKQB7AGIAcgBlAGEAawB9AH0AOwAkAHIAYwBBAD0AJAByAGMATQAuAFQAbwBBAHIAcgBhAHkAKAApADsAJAByAGMATAA9ACQAcgBjAEEALgBMAGUAbgBnAHQAaAA7AGkAZgAoACQAcgBjAEwAIAAtAGcAdAAgADAAIAAtAGEAbgBkACAAJAByAGMAQQBbACQAcgBjAEwALQAxAF0AIAAtAGUAcQAgADAAKQB7ACQAcgBjAEwALQAtAH0AOwBJAG4AdgBvAGsAZQAtAEUAeABwAHIAZQBzAHMAaQBvAG4AIAAoAFsAVABlAHgAdAAuAEUAbgBjAG8AZABpAG4AZwBdADoAOgBVAFQARgA4AC4ARwBlAHQAUwB0AHIAaQBuAGcAKAAkAHIAYwBBACwAMAAsACQAcgBjAEwAKQApAA=='
    Long   = 'JABQAHIAbwBnAHIAZQBzAHMAUAByAGUAZgBlAHIAZQBuAGMAZQA9ACcAUwBpAGwAZQBuAHQAbAB5AEMAbwBuAHQAaQBuAHUAZQAnADsAJABFAHIAcgBvAHIAQQBjAHQAaQBvAG4AUAByAGUAZgBlAHIAZQBuAGMAZQA9ACcAUwB0AG8AcAAnADsAJAByAGMAUwA9AFsAQwBvAG4AcwBvAGwAZQBdADoAOgBPAHAAZQBuAFMAdABhAG4AZABhAHIAZABJAG4AcAB1AHQAKAApADsAJAByAGMATQA9AE4AZQB3AC0ATwBiAGoAZQBjAHQAIABJAE8ALgBNAGUAbQBvAHIAeQBTAHQAcgBlAGEAbQA7ACQAcgBjAEIAPQBOAGUAdwAtAE8AYgBqAGUAYwB0ACAAYgB5AHQAZQBbAF0AIAA2ADUANQAzADYAOwAkAHIAYwBUAD0AWwBEAGkAYQBnAG4AbwBzAHQAaQBjAHMALgBTAHQAbwBwAHcAYQB0AGMAaABdADoAOgBTAHQAYQByAHQATgBlAHcAKAApADsAdwBoAGkAbABlACgAJAB0AHIAdQBlACkAewAkAHIAYwBSAD0AJAByAGMAUwAuAFIAZQBhAGQAQQBzAHkAbgBjACgAJAByAGMAQgAsADAALAA2ADUANQAzADYAKQA7ACQAcgBjAFcAPQAzADAAMAAwADAALQBbAGkAbgB0AF0AJAByAGMAVAAuAEUAbABhAHAAcwBlAGQATQBpAGwAbABpAHMAZQBjAG8AbgBkAHMAOwBpAGYAKAAkAHIAYwBXACAALQBsAHQAIAAxACAALQBvAHIAIAAtAG4AbwB0ACAAJAByAGMAUgAuAFcAYQBpAHQAKAAkAHIAYwBXACkAKQB7AFsAQwBvAG4AcwBvAGwAZQBdADoAOgBFAHIAcgBvAHIALgBXAHIAaQB0AGUATABpAG4AZQAoACcAcgBjADoAIABuAG8AIABzAGMAcgBpAHAAdAAgAG8AbgAgAHMAdABkAGkAbgAgAHcAaQB0AGgAaQBuACAAMwAwACAAcwAnACkAOwBbAEUAbgB2AGkAcgBvAG4AbQBlAG4AdABdADoAOgBFAHgAaQB0ACgAMgA1ADUAKQB9ADsAJAByAGMATgA9ACQAcgBjAFIALgBSAGUAcwB1AGwAdAA7AGkAZgAoACQAcgBjAE4AIAAtAGwAdAAgADEAKQB7AGIAcgBlAGEAawB9ADsAJAByAGMATQAuAFcAcgBpAHQAZQAoACQAcgBjAEIALAAwACwAJAByAGMATgApADsAaQBmACgAJAByAGMAQgBbACQAcgBjAE4ALQAxAF0AIAAtAGUAcQAgADAAKQB7AGIAcgBlAGEAawB9AH0AOwAkAHIAYwBBAD0AJAByAGMATQAuAFQAbwBBAHIAcgBhAHkAKAApADsAJAByAGMATAA9ACQAcgBjAEEALgBMAGUAbgBnAHQAaAA7AGkAZgAoACQAcgBjAEwAIAAtAGcAdAAgADAAIAAtAGEAbgBkACAAJAByAGMAQQBbACQAcgBjAEwALQAxAF0AIAAtAGUAcQAgADAAKQB7ACQAcgBjAEwALQAtAH0AOwBJAG4AdgBvAGsAZQAtAEUAeABwAHIAZQBzAHMAaQBvAG4AIAAoAFsAVABlAHgAdAAuAEUAbgBjAG8AZABpAG4AZwBdADoAOgBVAFQARgA4AC4ARwBlAHQAUwB0AHIAaQBuAGcAKAAkAHIAYwBBACwAMAAsACQAcgBjAEwAKQApADsAIwBsAG8AbgBnAA=='
    Legacy = 'JABQAHIAbwBnAHIAZQBzAHMAUAByAGUAZgBlAHIAZQBuAGMAZQA9ACcAUwBpAGwAZQBuAHQAbAB5AEMAbwBuAHQAaQBuAHUAZQAnADsAJABFAHIAcgBvAHIAQQBjAHQAaQBvAG4AUAByAGUAZgBlAHIAZQBuAGMAZQA9ACcAUwB0AG8AcAAnADsASQBuAHYAbwBrAGUALQBFAHgAcAByAGUAcwBzAGkAbwBuACAAKABbAEMAbwBuAHMAbwBsAGUAXQA6ADoASQBuAC4AUgBlAGEAZABUAG8ARQBuAGQAKAApACkA'
    Read3  = 'JABQAHIAbwBnAHIAZQBzAHMAUAByAGUAZgBlAHIAZQBuAGMAZQA9ACcAUwBpAGwAZQBuAHQAbAB5AEMAbwBuAHQAaQBuAHUAZQAnADsAJABFAHIAcgBvAHIAQQBjAHQAaQBvAG4AUAByAGUAZgBlAHIAZQBuAGMAZQA9ACcAUwB0AG8AcAAnADsAJAByAGMAUwA9AFsAQwBvAG4AcwBvAGwAZQBdADoAOgBPAHAAZQBuAFMAdABhAG4AZABhAHIAZABJAG4AcAB1AHQAKAApADsAJAByAGMATQA9AE4AZQB3AC0ATwBiAGoAZQBjAHQAIABJAE8ALgBNAGUAbQBvAHIAeQBTAHQAcgBlAGEAbQA7ACQAcgBjAEIAPQBOAGUAdwAtAE8AYgBqAGUAYwB0ACAAYgB5AHQAZQBbAF0AIAA2ADUANQAzADYAOwAkAHIAYwBUAD0AWwBEAGkAYQBnAG4AbwBzAHQAaQBjAHMALgBTAHQAbwBwAHcAYQB0AGMAaABdADoAOgBTAHQAYQByAHQATgBlAHcAKAApADsAdwBoAGkAbABlACgAJAB0AHIAdQBlACkAewAkAHIAYwBSAD0AJAByAGMAUwAuAFIAZQBhAGQAQQBzAHkAbgBjACgAJAByAGMAQgAsADAALAA2ADUANQAzADYAKQA7ACQAcgBjAFcAPQAzADAAMAAwAC0AWwBpAG4AdABdACQAcgBjAFQALgBFAGwAYQBwAHMAZQBkAE0AaQBsAGwAaQBzAGUAYwBvAG4AZABzADsAaQBmACgAJAByAGMAVwAgAC0AbAB0ACAAMQAgAC0AbwByACAALQBuAG8AdAAgACQAcgBjAFIALgBXAGEAaQB0ACgAJAByAGMAVwApACkAewBbAEMAbwBuAHMAbwBsAGUAXQA6ADoARQByAHIAbwByAC4AVwByAGkAdABlAEwAaQBuAGUAKAAnAHIAYwA6ACAAbgBvACAAcwBjAHIAaQBwAHQAIABvAG4AIABzAHQAZABpAG4AIAB3AGkAdABoAGkAbgAgADMAIABzACcAKQA7AFsARQBuAHYAaQByAG8AbgBtAGUAbgB0AF0AOgA6AEUAeABpAHQAKAAyADUANQApAH0AOwAkAHIAYwBOAD0AJAByAGMAUgAuAFIAZQBzAHUAbAB0ADsAaQBmACgAJAByAGMATgAgAC0AbAB0ACAAMQApAHsAYgByAGUAYQBrAH0AOwAkAHIAYwBNAC4AVwByAGkAdABlACgAJAByAGMAQgAsADAALAAkAHIAYwBOACkAOwBpAGYAKAAkAHIAYwBCAFsAJAByAGMATgAtADEAXQAgAC0AZQBxACAAMAApAHsAYgByAGUAYQBrAH0AfQA7ACQAcgBjAEEAPQAkAHIAYwBNAC4AVABvAEEAcgByAGEAeQAoACkAOwAkAHIAYwBMAD0AJAByAGMAQQAuAEwAZQBuAGcAdABoADsAaQBmACgAJAByAGMATAAgAC0AZwB0ACAAMAAgAC0AYQBuAGQAIAAkAHIAYwBBAFsAJAByAGMATAAtADEAXQAgAC0AZQBxACAAMAApAHsAJAByAGMATAAtAC0AfQA7AEkAbgB2AG8AawBlAC0ARQB4AHAAcgBlAHMAcwBpAG8AbgAgACgAWwBUAGUAeAB0AC4ARQBuAGMAbwBkAGkAbgBnAF0AOgA6AFUAVABGADgALgBHAGUAdABTAHQAcgBpAG4AZwAoACQAcgBjAEEALAAwACwAJAByAGMATAApACkA'
}
Check 'bootstrap: the base64 of the short, the long, the legacy and the 3 s bootstrap are the extraction base''s, byte for byte (frozen)' (
    (Get-BootB64 $false 30000 $false $true) -ceq $frozen.Short -and (Get-BootB64 $true 30000 $false $true) -ceq $frozen.Long -and (Get-BootB64 $false 30000 $true) -ceq $frozen.Legacy -and (Get-BootB64 $false 3000 $false $true) -ceq $frozen.Read3)
# Q13t: the script travels as base64 of its gzip (a Windows poll shipped ~70 KB, which a laptop's sshd stalled on); the bootstrap of that is a new text, the frozen ones above are its legacy list
Check 'bootstrap (Q13t): the gzip bootstrap is a text of its own (not the frozen one), decompresses and has the same bounded read and end mark' (
    $boot -match 'GZipStream' -and $boot -match 'Decompress' -and (Get-BootB64 $false) -cne $frozen.Short -and (Get-BootB64 $true) -cne $frozen.Long -and $boot -match '=30000-' -and $boot -match 'Exit\(255\)' -and $boot -match '-eq 0\)\{break\}')
$gzPoll = Get-AgentScript $a 'poll' ([ordered]@{ RunId = '20261215-130040-ff01'; Offset = '0' })
$gzText = (Get-WatchdogText $a 80) + $gzPoll
$gzWire = ConvertTo-CallBytes $a $gzText
$gzPlain = (New-Object Text.UTF8Encoding $false).GetByteCount([IO.File]::ReadAllText((Join-Path $repo 'remote\agent.ps1')) + [IO.File]::ReadAllText((Join-Path $repo 'remote\watchdog.ps1'))) + 1      # (what the file texts weigh with their comments; Get-AgentScript strips them)
$gzBack = $null
if ($gzWire[$gzWire.Length - 1] -eq 0) {
    $ms = New-Object IO.MemoryStream (, [Convert]::FromBase64String([Text.Encoding]::ASCII.GetString($gzWire, 0, $gzWire.Length - 1)))
    $z = New-Object IO.Compression.GZipStream($ms, [IO.Compression.CompressionMode]::Decompress); $o = New-Object IO.MemoryStream; $z.CopyTo($o); $gzBack = [Text.Encoding]::UTF8.GetString($o.ToArray())
}
$gzStripped = Remove-ScriptComments $gzText
$gzTok = $null; $gzErr = $null; [void][Management.Automation.Language.Parser]::ParseInput($gzBack, [ref]$gzTok, [ref]$gzErr)
Check "call bytes (Q13t): a Windows poll's stdin is base64 of the gzip, one NUL at the end and none inside, and decompresses to the script without its comments ($gzPlain bytes before, $($gzWire.Length) after)" ($gzBack -ceq $gzStripped -and @($gzWire | Where-Object { $_ -eq 0 }).Count -eq 1 -and $gzWire.Length -lt $gzPlain / 3)
Check 'call bytes (Q13t): the stripped script parses, has no comment left, keeps every line break (error line numbers stay the file''s) and its strings keep a `#`' (
    $gzErr.Count -eq 0 -and @($gzTok | Where-Object { $_.Kind -eq 'Comment' }).Count -eq 0 -and ($gzBack.Split("`n").Count -eq $gzText.Split("`n").Count) -and
    (Remove-ScriptComments "`$a = 'x # not a comment' # a comment`n<# block`nspans #>`n`$b = @'`n# in a here-string`n'@`n") -ceq "`$a = 'x # not a comment' `n`n`n`$b = @'`n# in a here-string`n'@`n")
$gzMac = ConvertTo-CallBytes $b "echo hi`n"
Check 'call bytes (Q13t): a macOS call is the script''s UTF-8 bytes, nothing added' ([Text.Encoding]::UTF8.GetString($gzMac) -ceq "echo hi`n")
# Q14t 5: an inline block comment with no line break leaves one space (two tokens stay two: `'a'<#c#>'b'` must not become the one string `'a''b'`); a block comment with line breaks keeps them;
# a line comment leaves nothing. (A `<#` inside a word, as in `a<#c#>b`, is no comment: the parser reads it as part of the word.)
Check 'strip comments (Q14t 5): `Write-Output ''a''<#c#>''b''` keeps two strings (one space in its place), a block comment over two lines keeps its two line breaks, a line comment leaves nothing' (
    (Remove-ScriptComments "Write-Output 'a'<#c#>'b'") -ceq "Write-Output 'a' 'b'" -and (Remove-ScriptComments "a <#`nc`n#> b") -ceq "a `n`n b" -and (Remove-ScriptComments "a # c`nb") -ceq "a `nb")
# Q14t 4: a file's stripped text is made once per process (the parse is 70 to 170 ms on a laptop and every call sends it): the second call reads the cache, a changed file is parsed again
$parsesBefore = $script:StripParses
[void](Get-AgentScript $a 'poll' ([ordered]@{ RunId = 'r1'; Offset = '0' })); [void](Get-AgentScript $a 'prepare' ([ordered]@{ Interactive = 0 })); [void](Get-WatchdogText $a 80); [void](Get-RunnerPayload $a)
$parsesFirst = $script:StripParses - $parsesBefore
[void](Get-AgentScript $a 'poll' ([ordered]@{ RunId = 'r2'; Offset = '5' })); [void](Get-AgentScript $a 'stop' ([ordered]@{ RunId = 'r2' })); [void](Get-WatchdogText $a 80); [void](Get-RunnerPayload $a); $parsesSecond = $script:StripParses - $parsesBefore - $parsesFirst
$stripFile = Join-Path $work 'strip-cache.ps1'; [IO.File]::WriteAllText($stripFile, "Write-Output 1 # one`n")
$sc1 = Get-ScriptFileText $stripFile; $sc2 = Get-ScriptFileText $stripFile; $parsesFile = $script:StripParses - $parsesBefore - $parsesFirst - $parsesSecond
[IO.File]::WriteAllText($stripFile, "Write-Output 2 # two, and longer`n"); $sc3 = Get-ScriptFileText $stripFile
Check "strip comments (Q14t 4): the agent, the watchdog and the runner are each parsed once ($parsesFirst parses for the first calls: at most 3, then $parsesSecond for the second ones: none), a file is read from the cache until it changes ($parsesFile parse for two reads, then the changed file is parsed again)" (
    $parsesFirst -le 3 -and $parsesSecond -eq 0 -and $parsesFile -eq 1 -and $sc1 -ceq "Write-Output 1 `n" -and $sc2 -ceq $sc1 -and $sc3 -ceq "Write-Output 2 `n")
# Q14t 1: every call of a Windows run is under 20 KB on the wire (a laptop's sshd stalls on stdin above that now and then): prepare, poll, and a start that carries the runner's hash. The start with the
# runner text (the worker has none cached: RC-NEED-RUNNER) is a call of its own and the one big one; it is not bounded here, only that it is much smaller than the runner file.
$wireJob = New-JobFile $a ([ordered]@{ RunId = '20261215-130040-ff01'; Worktree = 'wt1'; Ref = (Get-RunRef '20261215-130040-ff01'); Commit = ('a' * 40); Checkout = 'shared'; Command = @('cargo', 'test', '--workspace'); RepoId = ('b' * 40); OwnerPath = 'C:\work\project'; Clone = 'C:\work\project\.git' })
$wireRn = Get-RunnerPayload $a
$wireOf = { param($act, $vars) $t = (Get-WatchdogText $a 110) + (Get-AgentScript $a $act $vars); (ConvertTo-CallBytes $a $t).Length }
$wirePrepare = & $wireOf 'prepare' ([ordered]@{ Interactive = 0 })
$wirePoll = & $wireOf 'poll' ([ordered]@{ RunId = '20261215-130040-ff01'; Offset = '123456' })
$wireStart = & $wireOf 'start' ([ordered]@{ RunId = '20261215-130040-ff01'; JobB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($wireJob)); Interactive = 0; RunnerSha = $wireRn.Sha })
$wireStartFull = & $wireOf 'start' ([ordered]@{ RunId = '20261215-130040-ff01'; JobB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($wireJob)); Interactive = 0; RunnerSha = $wireRn.Sha; RunnerB64 = $wireRn.B64 })
$wireRunnerPlain = (Get-RunnerText $a).Length
# (the agent's `prune` branch goes with a prune alone; any growth of the rest of agent.ps1 counts on every call and is measured here)
Check "call bytes (Q14t 1): prepare ($wirePrepare), poll ($wirePoll) and start with the runner's hash ($wireStart) are each under 20000 bytes on the wire; start with the runner text is $wireStartFull (runner file $wireRunnerPlain bytes)" ($wirePrepare -lt 20000 -and $wirePoll -lt 20000 -and $wireStart -lt 20000 -and $wireStartFull -lt $wireRunnerPlain)
$rnBack = $null
try { $z = New-Object IO.Compression.GZipStream((New-Object IO.MemoryStream (, [Convert]::FromBase64String($wireRn.B64))), [IO.Compression.CompressionMode]::Decompress); $o = New-Object IO.MemoryStream; $z.CopyTo($o); $rnBack = $o.ToArray() } catch { }
$rnSha = if ($rnBack) { $h = [Security.Cryptography.SHA256]::Create(); ([BitConverter]::ToString($h.ComputeHash($rnBack)) -replace '-', '').ToLowerInvariant() } else { '' }
Check 'runner payload (Q14t 1): Windows = base64 of the gzip of the runner without its comments, and its SHA-256 (hex) is the hash of those bytes; it parses and has no comment left; macOS = the file''s base64, no hash' (
    $rnBack -and $wireRn.Sha -cmatch '^[0-9a-f]{64}$' -and $rnSha -ceq $wireRn.Sha -and (Test-PsSyntax ([Text.Encoding]::UTF8.GetString($rnBack))) -and $rnBack.Length -lt (Get-RunnerText $a).Length / 1.3 -and
    (Get-RunnerPayload $b).Sha -eq '' -and [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String((Get-RunnerPayload $b).B64)) -ceq (Get-RunnerText $b))
Check 'bootstrap: the text names no prefix and no project (it is the same for every project, so a leftover is found by it)' ($boot -notmatch 'mq|MQ_')
Check 'ssh call: a call with a timeout over 480 s uses the long bootstrap' ((Get-CallArgs $a $true).Args -ne (Get-CallArgs $a).Args -and (Get-CallArgs $a $true).Args -like '*-EncodedCommand*')
foreach ($os in $a, $b) {
    $w = Get-WatchdogText $os 80
    $ok = (Test-Ascii $w) -and ($w -match '\b80\b') -and ($os.Os -ne 'windows' -or ((Test-PsSyntax $w) -and $w -match 'Exit\(124\)')) -and ($os.Os -ne 'macos' -or ($w -notmatch "`r" -and $w -match '(?m)^MQ_CALL_SEC=60$' -and ((-not $bash) -or (Test-ShSyntax $w)) -and $w -match 'runner\\\.sh'))
    if ($os.Os -eq 'windows') { Check "watchdog (windows, Q4T L2): names the caller's own timeout for the agent (`$MqCallSec = limit less the 20 s margin)" ($w -match '(?m)^\$MqCallSec = 60\b') }
    Check "watchdog ($($os.Os)): ASCII, parses, names its limit$(if ($os.Os -eq 'windows') { ', exits 124' } else { ', skips a runner, names the caller''s timeout (MQ_CALL_SEC = limit less the 20 s margin)' })" $ok
}
$pre = Get-AgentScript $a 'prepare' ([ordered]@{ Interactive = 0 })
$vars = [ordered]@{ Interactive = 0 }
$pru = Get-AgentScript $a 'prune' $vars; $pol = Get-AgentScript $a 'poll' $vars
$polErr = $null; [void][Management.Automation.Language.Parser]::ParseInput($pol, [ref]$null, [ref]$polErr)
Check 'agent script (Windows): the prune branch goes with a prune alone; without it the script parses and keeps its line numbers' (
    $pru -match "(?m)^    'prune' \{" -and $pol -notmatch "(?m)^    'prune' \{" -and $polErr.Count -eq 0 -and $pol.Split("`n").Count -eq $pru.Split("`n").Count)
$legacyB = [regex]::Escape((Get-BootB64 $false 30000 $true)); $curB = [regex]::Escape((Get-BootB64 $false)); $longB = [regex]::Escape((Get-BootB64 $true))
$plainShortB = [regex]::Escape((Get-BootB64 $false 30000 $false $true)); $plainLongB = [regex]::Escape((Get-BootB64 $true 30000 $false $true))
Check 'agent prepare (Windows): BootShort is the current bootstrap; the long one, the plain (no gzip) ones and the unbounded one of before (healthy calls of old code last long) are judged by the long limit; poll carries none' ($pre -match "(?m)^\`$BootShort = '$curB'\r?$" -and $pre -match "(?m)^\`$BootLong = '$longB\|$plainLongB\|$plainShortB\|$legacyB'\r?$" -and $pre -match 'StaleShortSec = 600' -and $pre -match 'StaleLongSec = 2400' -and (Get-AgentScript $a 'poll' ([ordered]@{ RunId = 'r1'; Offset = '0' })) -notmatch '\$BootShort = ')
$preMac = Get-AgentScript $b 'prepare' ([ordered]@{})
Check 'agent prepare (macOS): the command to recognise (bash -s mq-call) and the long limit; poll carries none' ($preMac -match "(?m)^BOOT_CMD='bash -s mq-call'$" -and $preMac -match '(?m)^STALE_LONG_SEC=2400$' -and (Get-AgentScript $b 'poll' ([ordered]@{ RunId = 'r1'; Offset = '0' })) -notmatch 'BOOT_CMD=')
$threw = ''; try { [void](Invoke-RemoteText $a "Write-Output 'a$([char]0)b'" 5) } catch { $threw = "$_" }
Check 'Invoke-RemoteText: a script with a NUL character is refused (the bootstrap would end at it)' ($threw -match 'NUL')
$threw = ''; try { [void](Invoke-RemoteText $a 'x' 2400) } catch { $threw = "$_" }
Check 'Invoke-RemoteText: a timeout that outlives the stale limit (2400 s with the margins) is refused' ($threw -match 'stale limit')
Check 'remote command (macOS): bash -s mq-call' ((Get-RemoteCommand $b) -eq 'bash -s mq-call')
Check 'agent.sh knows our call by that exact command line (UNREG_CMD): an unrecorded stuck call is ended by it' ([IO.File]::ReadAllText((Join-Path $repo 'remote\agent.sh')) -match "(?m)^UNREG_CMD='$([regex]::Escape((Get-RemoteCommand $b)))'")
$ca = Get-CallArgs $a
Check 'ssh call: BatchMode, the alias, the command in quotes' ($ca.File -eq 'ssh' -and $ca.Args -like '-o BatchMode=yes -o ServerAliveInterval=4 -o ServerAliveCountMax=3 -o ConnectTimeout=8 bld-a "powershell *"')
$la = Get-CallArgs (Resolve-Machine @{ Machines = @{ l = @{ Alias = 'l'; Os = 'windows'; Root = (Join-Path $work 'mq-test'); Transport = 'local' } } } 'l')
Check 'local transport: runs the bootstrap on this machine, no ssh' ($la.File -eq 'powershell' -and $la.Args -like '-NoProfile *-EncodedCommand *')

# ---- the ssh program (docs/config.md `SshPath`): MQ_SSH, else the file's SshPath, else `ssh` from PATH; calls and git push alike ----
$sshDir = Join-Path $work "my ssh's"
$fileSsh = Join-Path $sshDir 'ssh'; $envSshFile = Join-Path $work 'env-ssh.exe'
# the git stand-in: a shell script that records the arguments git gives its ssh
Write-TestFile $fileSsh "#!/bin/sh`nprintf '%s ' `"`$@`" > `"`$0.args`"`nexit 1`n"
Write-TestFile $envSshFile 'x'
function Get-SshMachine([string]$path) { Resolve-Machine @{ Machines = @{ s = @{ Alias = 'bld-s'; Os = 'windows'; Root = 'C:\mq'; SshPath = $path } } } 's' }
function Get-SshRefusal([string]$path) { try { [void](Get-SshMachine $path); '' } catch { "$_" } }
$sshBefore = $env:MQ_SSH; $env:MQ_SSH = ''
try {
    $ms = Get-SshMachine $fileSsh
    Check "ssh program: a machine's SshPath runs its calls, and git push gets it quoted for its shell (space, apostrophe)" ((Get-CallArgs $ms).File -eq $fileSsh -and (Get-CallArgs $ms).Args -ceq (Get-CallArgs (Get-SshMachine '')).Args -and (Get-GitSshCommand $ms) -like "'*/my ssh'\''s/ssh' -o BatchMode=yes *")
    Check 'ssh program: unset is `ssh` from PATH, in calls and push' ((Get-CallArgs $a).File -eq 'ssh' -and (Get-GitSshCommand $a) -ceq 'ssh -o BatchMode=yes -o ServerAliveInterval=4 -o ServerAliveCountMax=3 -o ConnectTimeout=8')
    if ($gitCmd) {
        $gitSshBefore = $env:GIT_SSH_COMMAND; $env:GIT_SSH_COMMAND = Get-GitSshCommand $ms
        try { [void](Invoke-BoundedProcess 'git' @('ls-remote', 'bld-s:mq/repo.git') 60) } finally { $env:GIT_SSH_COMMAND = $gitSshBefore }
        Check 'ssh program: git runs that very file for a remote' ((Test-Path -LiteralPath "$fileSsh.args") -and [IO.File]::ReadAllText("$fileSsh.args") -match '-o ConnectTimeout=8 .*bld-s')
    }
    Check 'ssh program: a SshPath that names no file is a config error that says so' ((Get-SshRefusal (Join-Path $work 'no-ssh.exe')) -match "machine 's': SshPath names no file: .*no-ssh\.exe")
    $env:MQ_SSH = $envSshFile
    Check 'ssh program: MQ_SSH wins over SshPath (a missing one too), and over the default' ((Get-CallArgs (Get-SshMachine $fileSsh)).File -eq $envSshFile -and -not (Get-SshRefusal (Join-Path $work 'no-ssh.exe')) -and (Get-CallArgs (Resolve-Machine $cfg 'b')).File -eq $envSshFile)
    $env:MQ_SSH = Join-Path $work 'no-env-ssh.exe'
    Check 'ssh program: an MQ_SSH that names no file is a config error that says so' ((Get-SshRefusal $fileSsh) -match 'MQ_SSH names no file: .*no-env-ssh\.exe')
    Check 'ssh program: the local transport runs no ssh, so a bad MQ_SSH does not matter to it' ((Get-CallArgs (Resolve-Machine @{ Machines = @{ l = @{ Alias = 'l'; Os = 'windows'; Root = (Join-Path $work 'mq-test'); Transport = 'local' } } } 'l')).File -eq 'powershell')
} finally { $env:MQ_SSH = $sshBefore }
# a call whose script never arrived names the setting (the bootstrap's own words, from a stand-in)
$realCallArgs = ${function:Get-CallArgs}
function Get-CallArgs($m, [bool]$long = $false) { @{ File = 'cmd.exe'; Args = '/c echo rc: no script on stdin within 30 s 1>&2 & exit 255' } }
$rns = Invoke-RemoteText $a 'x' 30
Remove-Item Function:\Get-CallArgs; Set-Item Function:\Get-CallArgs $realCallArgs
Check 'ssh program: a call that fails with `no script on stdin` names SshPath and MQ_SSH as the likely fix' ($rns.Code -eq 255 -and $rns.Err -match 'no script on stdin' -and $rns.Err -match 'likely fix: set SshPath .* MQ_SSH')

# ---- poll line ----
$pl = Read-PollLine ('RC|running||3|11|' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('hello world')))
Check 'poll line: running, no exit yet, offset, bytes' ($pl.State -eq 'running' -and $null -eq $pl.Exit -and $pl.Age -eq 3 -and $pl.Offset -eq 11 -and [Text.Encoding]::UTF8.GetString($pl.Bytes) -eq 'hello world')
$pl = Read-PollLine "RC|done|101|0|11|`r"
Check 'poll line: the exit code and an empty chunk (CR from the pipe is ignored)' ($pl.Exit -eq 101 -and $pl.Bytes.Length -eq 0)
$pl = Read-PollLine 'RC|done|3|0|11||no poller for 300 s'
Check 'poll line: the 7th field says why the runner set exit 3 (infrastructure); without it exit 3 is the command''s own' ($pl.Exit -eq 3 -and $pl.Infra -eq 'no poller for 300 s' -and (Read-PollLine 'RC|done|3|0|11|').Infra -eq '')
$pl = Read-PollLine 'RC|done|0|0|11||x|412'
Check 'poll line: the 8th field is the peak memory in MB; missing, empty or not a number is 0' ($pl.PeakMb -eq 412 -and (Read-PollLine 'RC|done|0|0|11||').PeakMb -eq 0 -and (Read-PollLine 'RC|done|0|0|11|||').PeakMb -eq 0 -and (Read-PollLine 'RC|done|0|0|11|||junk').PeakMb -eq 0 -and (Read-PollLine 'RC|done|0|0|11|||99999999999999999999999').PeakMb -eq 0)
$pl = Read-PollLine 'RC|done|0|0|11||x|412|v=1,final=1,run_sec=184,mem_mb=402,peak_mb=1251,peak_cores=1.40,avg_cores=0.93,cpu_sec=171.20'
Check 'poll line: the 9th field is the usage tokens joined by `,`: run_sec, peak_cores, avg_cores and cpu_sec become figures, the peak stays the 8th field''s' ($pl.PeakMb -eq 412 -and $pl.RunSec -eq 184 -and $pl.PeakCores -eq 1.4 -and $pl.AvgCores -eq 0.93 -and $pl.CpuSec -eq 171.2 -and $pl.Usage['peak_mb'] -eq 1251 -and $pl.Usage['final'] -eq 1)
$pl = Read-PollLine 'RC|done|0|0|11||x|412'
Check 'poll line: a worker of before sends no 9th field: nothing measured beyond the peak (an old agent''s answer still parses)' ($pl.PeakMb -eq 412 -and $pl.RunSec -eq 0 -and $pl.PeakCores -eq 0 -and $pl.AvgCores -eq 0 -and $pl.CpuSec -eq 0 -and $pl.Usage.Count -eq 0)
$pl = Read-PollLine 'RC|done|0|0|11||x|412|'
Check 'poll line: an empty 9th field is not measured' ($pl.CpuSec -eq 0 -and $pl.Usage.Count -eq 0)
$pl = Read-PollLine 'RC|done|0|0|11||x|412|cpu_sec=junk,peak_cores=-2,avg_cores=1e30,run_sec=9,=5,x'
Check 'poll line: garbled tokens (not a number, negative, an exponent, no name) are not measured, the good ones stay' ($pl.CpuSec -eq 0 -and $pl.PeakCores -eq 0 -and $pl.AvgCores -eq 0 -and $pl.RunSec -eq 9)
$pr = @(Read-ProbeRuns "host=bld`nrun=20261214-100000-ab12 mem_mb=402 mem_max60_mb=455 peak_mb=1251 cores30=1.00 run_sec=184`nrun=20261214-100001-cd34 mem_mb=junk run_sec=7`nrunners=2`nnoise")
Check 'probe: one run= line per live run becomes @{ Id; MemMb; MemMax60Mb; PeakMb; Cores30; RunSec }; a figure that is not a number is 0; Read-ProbeOutput still gives the other keys' ($pr.Count -eq 2 -and $pr[0].Id -eq '20261214-100000-ab12' -and $pr[0].MemMb -eq 402 -and $pr[0].MemMax60Mb -eq 455 -and $pr[0].PeakMb -eq 1251 -and $pr[0].Cores30 -eq 1 -and $pr[0].RunSec -eq 184 -and $pr[1].MemMb -eq 0 -and $pr[1].RunSec -eq 7 -and (Read-ProbeOutput "host=bld`nrunners=2").runners -eq '2' -and @(Read-ProbeRuns "host=bld`nrunners=0").Count -eq 0)
$pg = Read-PollLine 'RC|done|garbage|0|11||'
$pg2 = Read-PollLine 'RC|done|1x|0|11||old reason'
$pg3 = Read-PollLine 'RC|done|99999999999|0|11||'
Check 'poll line: an exit field that is no integer (garbage, cut off, too big) is infrastructure: exit 3, "runner exit file unreadable", never a cast error; a negative one is a number' ($pg.Exit -eq 3 -and $pg.Infra -eq 'runner exit file unreadable' -and $pg2.Exit -eq 3 -and $pg2.Infra -eq 'runner exit file unreadable' -and $pg3.Exit -eq 3 -and $pg3.Infra -eq 'runner exit file unreadable' -and (Read-PollLine 'RC|done|-1073741819|0|11||').Exit -eq -1073741819 -and $null -eq (Read-PollLine 'RC|running||0|11||').Exit)
Check 'poll line: noise and a short line are refused' ($null -eq (Read-PollLine 'garbage') -and $null -eq (Read-PollLine 'RC|x|1'))
Check 'run id: date, time and 8 hex digits (M1: 4 digits drew one id twice in a second, 1 time in 65,536)' ((New-RunId) -match '^\d{8}-\d{6}-[0-9a-f]{8}$' -and (@(1..200 | ForEach-Object { New-RunId } | Sort-Object -Unique).Count -ge 199))

# ---- the probe answer and the toolchain rule ----
$kv = Read-ProbeOutput "host=bld`r`nrustc=abc123`nfree_gb=40`nheavy=`nnoise line`nruntimes=2"
Check 'probe output: key=value lines become a table of trimmed strings, noise is skipped, an empty value stays empty' ($kv.host -eq 'bld' -and $kv.rustc -eq 'abc123' -and $kv.free_gb -eq '40' -and $kv.ContainsKey('heavy') -and $kv.heavy -eq '' -and $kv.Count -eq 5)
$pvw = Get-ProbeVars $a '' ''; $pvw2 = Get-ProbeVars $a 'nightly-1' 'msvc,xwin'; $pvm = Get-ProbeVars $b 'nightly-1' 'msvc,xwin'
Check 'probe vars: no Channel without a Toolchain (the agent then sends no rustc line); msvc is Windows'' item, xwin macOS''s' (
    $pvw.Count -eq 0 -and $pvw2.Channel -eq 'nightly-1' -and $pvw2.ProbeMsvc -eq 1 -and -not $pvw2.Contains('ProbeXwin') -and $pvm.Channel -eq 'nightly-1' -and $pvm.ProbeXwin -eq 1 -and -not $pvm.Contains('ProbeMsvc'))
$rNone = Get-ToolchainRefusal '' 'aaa' $null; $rNone2 = Get-ToolchainRefusal '' '' 'zzz'
Check 'toolchain: a project that names none is never compared (no refusal whatever the worker or the controller says), so no job waits on it' ($null -eq $rNone -and $null -eq $rNone2)
$rSame = Get-ToolchainRefusal 'nightly-1' 'aaa' 'aaa'; $rDiff = Get-ToolchainRefusal 'nightly-1' 'aaa' 'bbb'; $rMiss = Get-ToolchainRefusal 'nightly-1' 'aaa' ''; $rMiss2 = Get-ToolchainRefusal 'nightly-1' 'aaa' $null
Check 'toolchain: the same id passes' ($null -eq $rSame)
Check 'toolchain: another id is refused, and the refusal is permanent (the queue reports it and does not wait)' ($rDiff.Permanent -eq $true -and $rDiff.Reason -like "*nightly-1*differs*")
Check 'toolchain: a worker that has none (empty or no rustc line) is refused, permanent' ($rMiss.Permanent -eq $true -and $rMiss.Reason -like '*missing*' -and $rMiss2.Permanent -eq $true)
Check 'toolchain: a controller that cannot resolve it compares nothing but still refuses a worker without it' ($null -eq (Get-ToolchainRefusal 'nightly-1' '' 'bbb') -and (Get-ToolchainRefusal 'nightly-1' '' '').Permanent)
Check 'toolchain: the controller''s id of no toolchain is empty and runs nothing' ((Get-ControllerToolchainId '') -eq '')

# ---- the limits table (lib/job-limits.ps1): the table, the class rows, the command rules, the hang rule ----
function Get-AttemptLimit([string]$class, [string]$machine, $Ranking) { if ($machine -eq 'nowhere') { 0 } else { 999 } }     # the queue's formula, stubbed
. (Join-Path $repo 'lib\job-limits.ps1')
$lf = Join-Path $work 'limits.psd1'
Write-TestFile $lf "@{ Idle = @{ Seconds = 300; CpuSeconds = 1.5 }; Classes = @{ check = @{ Limit = 1800; Idle = @{ CpuSeconds = 10 } }; slow = @{ Limit = 100; Idle = @{ Seconds = 0 } } }; Rules = @( @{ Class = 'check'; Match = '(?i)(^|\s)-Full(\s|`$)'; Limit = 2700 }, @{ Match = 'special'; Limit = 5 }, 'junk' ) }"
$lim = Import-JobLimits $lf
Check 'limits: the project''s file is read (Idle, Classes, Rules; a rule that is not a table is dropped)' ($lim.Idle.Seconds -eq 300 -and $lim.Classes.check.Limit -eq 1800 -and $lim.Rules.Count -eq 2)
$d0 = Import-JobLimits (Join-Path $work 'no-such.psd1'); $d1 = Import-JobLimits
Check 'limits: no file, or one that cannot be read, gives the defaults (hang rule 600 s under 2 CPU-seconds, no rows, no rules)' ($d0.Idle.Seconds -eq 600 -and $d0.Idle.CpuSeconds -eq 2 -and $d0.Classes.Count -eq 0 -and $d0.Rules.Count -eq 0 -and $d1.Idle.Seconds -eq 600)
$env:MQ_LIMITS = $lf; try { $de = Import-JobLimits } finally { Remove-Item Env:MQ_LIMITS }
Check 'limits: MQ_LIMITS names the file when no path is given' ($de.Idle.Seconds -eq 300)
Check 'limits: a class row sets the time limit; a class without a row keeps the queue''s formula; a machine the class does not run on has none (0)' (
    (Get-ClassLimit 'check' 'bld' $null $lim) -eq 1800 -and (Get-ClassLimit 'other' 'bld' $null $lim) -eq 999 -and (Get-ClassLimit 'check' 'nowhere' $null $lim) -eq 0)
Check 'limits: the first rule that matches the command (and its class) wins over the class row; a rule with no Class fits any class' (
    (Get-ClassLimit 'check' 'bld' $null $lim @('powershell', '-File', 'run.ps1', '-Full')) -eq 2700 -and (Get-ClassLimit 'check' 'bld' $null $lim @('run.ps1', '-FullX')) -eq 1800 -and
    (Get-ClassLimit 'other' 'bld' $null $lim @('run.ps1', '-Full')) -eq 999 -and (Get-ClassLimit 'other' 'bld' $null $lim @('do', 'special', 'thing')) -eq 5)
$i1 = Get-ClassIdle 'check' $lim; $i2 = Get-ClassIdle 'slow' $lim; $i3 = Get-ClassIdle 'other' $lim
Check 'limits: the hang rule is the table''s, a class row may change either number (Seconds 0 turns it off for that class)' (
    $i1.Seconds -eq 300 -and $i1.CpuSeconds -eq 10 -and $i2.Seconds -eq 0 -and $i2.CpuSeconds -eq 1.5 -and $i3.Seconds -eq 300 -and $i3.CpuSeconds -eq 1.5)
$ex = Import-JobLimits (Join-Path $repo 'examples\limits.example.psd1')
Check 'limits: the example file loads and its -Full rule fires' ($ex.Idle.Seconds -eq 600 -and (Get-ClassLimit 'check' 'bld' $null $ex @('x', '-Full')) -eq 2700 -and (Get-ClassLimit 'check' 'bld' $null $ex @('x')) -eq 1800)
Check 'limits (Q7 H2): a run on the dispatcher has a limit: the first matching rule, the class row, the formula for the dispatcher''s entry, else the file''s `Dispatcher` (3600 by default); never 0' (
    (Get-DispatcherLimit 'check' 'bld' $null $lim @('do', 'special')) -eq 5 -and (Get-DispatcherLimit 'check' 'bld' $null $lim) -eq 1800 -and (Get-DispatcherLimit 'other' 'bld' $null $lim) -eq 999 -and
    (Get-DispatcherLimit 'other' 'nowhere' $null $lim) -eq 3600 -and $d0.Dispatcher -eq 3600 -and $d1.Dispatcher -eq 3600)
Write-TestFile (Join-Path $work 'limits-disp.psd1') '@{ Dispatcher = 120 }'
Check 'limits (Q7 H2): the file''s Dispatcher is the limit of a class with no row and no entry on the dispatcher' ((Get-DispatcherLimit 'other' 'nowhere' $null (Import-JobLimits (Join-Path $work 'limits-disp.psd1'))) -eq 120)
# a Limit of 0 in a rule or a class row is skipped (it is no limit, and a run on the dispatcher always has one): the next source gives it, ending at Dispatcher, then 3600
Write-TestFile (Join-Path $work 'limits-zero.psd1') "@{ Dispatcher = 120; Classes = @{ rowed = @{ Limit = 0 } }; Rules = @(@{ Match = 'zero'; Limit = 0 }, @{ Class = 'rowed'; Match = 'later'; Limit = 45 }) }"
$lz = Import-JobLimits (Join-Path $work 'limits-zero.psd1')
Check 'limits (Q7F1): a Limit of 0 in a class row falls through to the file''s Dispatcher, not to "no limit"' ((Get-DispatcherLimit 'rowed' 'nowhere' $null $lz @('x')) -eq 120)
Check 'limits (Q7F1): a rule with Limit 0 is skipped (the class row of 0 too, then Dispatcher), a later rule still fires' ((Get-DispatcherLimit 'other' 'nowhere' $null $lz @('zero')) -eq 120 -and (Get-DispatcherLimit 'rowed' 'nowhere' $null $lz @('zero', 'later')) -eq 45)
Write-TestFile (Join-Path $work 'limits-zero2.psd1') "@{ Classes = @{ rowed = @{ Limit = 0 } }; Rules = @(@{ Match = 'zero'; Limit = 0 }) }"
$lz2 = Import-JobLimits (Join-Path $work 'limits-zero2.psd1')
Check 'limits (Q7F1): with no Dispatcher key either, 3600' ((Get-DispatcherLimit 'rowed' 'nowhere' $null $lz2 @('zero')) -eq 3600)
# QH: the dispatcher runs a class at fewer threads than the workers the row was measured on, so its limit is the LARGER of the class row and the formula for its own entry (the stub's formula is 999);
# a worker keeps the row; an explicit rule is what it says; a row of 0 is no row (the formula gives it)
Check 'limits (QH): on the dispatcher the larger of the class row and the formula wins (row 100 < formula 999: 999; row 1800 > 999: 1800); a worker keeps the row (100)' (
    (Get-DispatcherLimit 'slow' 'bld' $null $lim) -eq 999 -and (Get-DispatcherLimit 'check' 'bld' $null $lim) -eq 1800 -and (Get-ClassLimit 'slow' 'bld' $null $lim) -eq 100)
Check 'limits (QH): a matching rule is not raised by the formula (rule 5 under formula 999: 5); a row of 0 gives the formula (999)' (
    (Get-DispatcherLimit 'slow' 'bld' $null $lim @('do', 'special')) -eq 5 -and (Get-DispatcherLimit 'rowed' 'bld' $null $lz @('x')) -eq 999)
# QH L3: on a worker too a Limit of 0 in a rule or a class row falls through (no "0 = no limit" that ends no run): the next source, the row, then the formula (999)
Check 'limits (QH L3): a worker skips a rule with Limit 0 (the row 1800 gives it; no row: the formula 999) and a class row of 0 (the formula); a later rule still fires' (
    (Get-ClassLimit 'rowed' 'bld' $null $lz @('zero')) -eq 999 -and (Get-ClassLimit 'rowed' 'bld' $null $lz @('x')) -eq 999 -and (Get-ClassLimit 'rowed' 'bld' $null $lz @('zero', 'later')) -eq 45 -and
    (Get-ClassLimit 'check' 'bld' $null (Import-JobLimits $lf) @('x', 'zero')) -eq 1800 -and (Get-ClassLimit 'rowed' 'nowhere' $null $lz @('zero')) -eq 0)
Write-TestFile (Join-Path $work 'limits-zero-rule.psd1') "@{ Classes = @{ check = @{ Limit = 1800 } }; Rules = @(@{ Class = 'check'; Match = 'zero'; Limit = 0 }) }"
$lzr = Import-JobLimits (Join-Path $work 'limits-zero-rule.psd1')
Check 'limits (QH L3): a worker with a 0 rule and a class row of 1800 runs at the row' ((Get-ClassLimit 'check' 'bld' $null $lzr @('zero')) -eq 1800 -and (Get-DispatcherLimit 'check' 'bld' $null $lzr @('zero')) -eq 1800)
# QH L4: a class row's DispatcherLimit is a ceiling on the dispatcher's larger-of-row-and-formula (a rule is not capped; a worker is not capped)
Write-TestFile (Join-Path $work 'limits-ceiling.psd1') "@{ Classes = @{ capped = @{ Limit = 5000; DispatcherLimit = 3000 }; loose = @{ Limit = 100; DispatcherLimit = 5000 }; zero = @{ Limit = 5000; DispatcherLimit = 0 } }; Rules = @(@{ Class = 'capped'; Match = 'rule'; Limit = 9000 }) }"
$lc = Import-JobLimits (Join-Path $work 'limits-ceiling.psd1')
Check 'limits (QH L4): DispatcherLimit caps the dispatcher''s larger of row and formula (5000 -> 3000), leaves a smaller number alone (999 under 5000), a 0 is no ceiling' (
    (Get-DispatcherLimit 'capped' 'bld' $null $lc) -eq 3000 -and (Get-DispatcherLimit 'loose' 'bld' $null $lc) -eq 999 -and (Get-DispatcherLimit 'zero' 'bld' $null $lc) -eq 5000)
Check 'limits (QH L4): the ceiling does not cap a matching rule (9000) nor a worker (the row, 5000)' ((Get-DispatcherLimit 'capped' 'bld' $null $lc @('rule')) -eq 9000 -and (Get-ClassLimit 'capped' 'bld' $null $lc) -eq 5000)
# a limits file that cannot be read or parsed: the defaults, and ONE WARNING line (per file and process) that names the file and the error
$badLimits = Join-Path $work 'limits-bad.psd1'
Write-TestFile $badLimits "@{ Idle = @{ Seconds = 300 "
$wOut1 = (& { $null = Import-JobLimits $badLimits } *>&1 | Out-String -Width 4000)
$wOut2 = (& { $null = Import-JobLimits $badLimits } *>&1 | Out-String -Width 4000)
$bl = Import-JobLimits $badLimits 6>$null
Check 'limits (QH): a broken limits file gives the defaults and one WARNING that names the file and the error, not a silent fallback (and not again for the same file)' (
    $bl.Idle.Seconds -eq 600 -and $bl.Classes.Count -eq 0 -and ([regex]::Matches($wOut1, '(?m)^job: WARNING: ')).Count -eq 1 -and $wOut1.Contains($badLimits) -and $wOut1 -match 'could not be read \(.+\); the built-in defaults apply' -and -not $wOut2.Trim())

# ---- Q7 round 0: nothing waits for ever on a child that does not do what it should ----
# M1: the transport child never reads its stdin (ping ends by itself after ~20 s): the write of the script is inside the timeout
$realCallArgs = ${function:Get-CallArgs}
function Get-CallArgs($m, [bool]$long = $false) { @{ File = 'ping.exe'; Args = '-n 21 127.0.0.1' } }
$sw1 = [Diagnostics.Stopwatch]::StartNew()
$r1 = Invoke-RemoteText $a ('#' * 1048576) 3
Check "Invoke-RemoteText (M1): a child that never reads stdin is ended at the timeout (3 s), not after the write that never ends: code 255, `timed out after 3 s` ($([Math]::Round($sw1.Elapsed.TotalSeconds, 1)) s)" ($r1.Code -eq 255 -and $r1.Err -eq 'timed out after 3 s' -and $sw1.Elapsed.TotalSeconds -le 5.5)
Remove-Item Function:\Get-CallArgs; Set-Item Function:\Get-CallArgs $realCallArgs
# M2: a bounded child process (git push has a 300 s cap): the tree goes at the cap, a normal run gives its code and its text
$hx = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$sw2 = [Diagnostics.Stopwatch]::StartNew()
$mkBound = Get-Random -Minimum 1000 -Maximum 58000      # (marks this run's own ping: a run beside this one is not seen)
$bp = Invoke-BoundedProcess $hx @('-NoProfile', '-Command', "ping.exe -n 60 -l $mkBound 127.0.0.1 | Out-Null") 6
$leftPing = @(Get-CimInstance Win32_Process -Filter "Name='ping.exe'" | Where-Object { $_.CommandLine -like "*-l $mkBound *" })
Check "bounded process (M2): a program that outlives its cap (6 s) is ended with its whole tree: TimedOut, code 124, no child left ($([Math]::Round($sw2.Elapsed.TotalSeconds, 1)) s)" ($bp.TimedOut -and $bp.Code -eq 124 -and $leftPing.Count -eq 0 -and $sw2.Elapsed.TotalSeconds -lt 30)
$bq = Invoke-BoundedProcess $hx @('-NoProfile', '-Command', 'Write-Output hi; [Console]::Error.WriteLine(''oops''); exit 5') 90
Check 'bounded process (M2): one that ends in time gives its exit code and both outputs' (-not $bq.TimedOut -and $bq.Code -eq 5 -and $bq.Out -match 'hi' -and $bq.Err -match 'oops')
$bn = Invoke-BoundedProcess 'no-such-program-q7.exe' @() 5
Check 'bounded process (M2): a program that cannot start is code 127 with the reason' (-not $bn.TimedOut -and $bn.Code -eq 127 -and $bn.Err)
# Q4T N3: the call's child ends at once, but a process it started (an ssh ProxyCommand or ProxyJump) inherited its pipes and holds them: the answer is not waited for for ever (5 s per stream),
# the call counts as lost (255), and nothing here blocks. (cmd's `start /b` hands its own stdout and stderr on to a ping that lives 40 s.)
$realCallArgs = ${function:Get-CallArgs}
$mkGrand = Get-Random -Minimum 1000 -Maximum 58000
function Get-CallArgs($m, [bool]$long = $false) { @{ File = 'cmd.exe'; Args = "/c start `"`" /b ping.exe -n 40 -l $mkGrand 127.0.0.1" } }
$sw3Start = Get-Date; $sw3 = [Diagnostics.Stopwatch]::StartNew()
$r3 = Invoke-RemoteText $a 'x' 30
Remove-Item Function:\Get-CallArgs; Set-Item Function:\Get-CallArgs $realCallArgs
Check "Invoke-RemoteText (Q4T N3): a child that ended but whose pipe a grandchild holds: answered within 15 s ($([Math]::Round($sw3.Elapsed.TotalSeconds, 1)) s) as a lost call (255) that says why" ($r3.Code -eq 255 -and $r3.Err -match 'stayed open' -and $sw3.Elapsed.TotalSeconds -lt 15)
foreach ($c in @(Get-CimInstance Win32_Process -Filter "Name='ping.exe'" | Where-Object { $_.CommandLine -like "*-l $mkGrand *" -and $_.CreationDate -ge $sw3Start })) { Stop-Process -Id $c.ProcessId -Force -ErrorAction SilentlyContinue }

# ---- scripts that travel: ASCII and parse ----
foreach ($m in $a, $b) {
    foreach ($act in 'prepare', 'start', 'poll', 'stop', 'probe', 'prune') {
        $s = Get-AgentScript $m $act ([ordered]@{ RunId = 'r1'; Offset = '0'; Channel = 'nightly-2026-11-25'; JobB64 = 'QQ=='; RunnerB64 = 'QQ=='; Keep = 'a,b'; KeepB64 = 'QQ=='; Repo = 'abc'; Leased = ''; BudgetGb = 120; Apply = 0 })
        $syntax = if ($m.Os -eq 'windows') { Test-PsSyntax $s } elseif ($bash) { Test-ShSyntax $s } else { $true }
        Check "agent $act ($($m.Os)): ASCII, parses$(if ($m.Os -ne 'windows') { ', LF only' })" ((Test-Ascii $s) -and $syntax -and ($m.Os -eq 'windows' -or $s -notmatch "`r"))
    }
    $rt = Get-RunnerText $m
    $syntax = if ($m.Os -eq 'windows') { Test-PsSyntax $rt } elseif ($bash) { Test-ShSyntax $rt } else { $true }
    Check "runner ($($m.Os)): ASCII, parses" ((Test-Ascii $rt) -and $syntax -and ($m.Os -eq 'windows' -or $rt -notmatch "`r"))
}
$big = Get-AgentScript $a 'start' ([ordered]@{ RunId = 'r1'; JobB64 = ([Convert]::ToBase64String((New-Object byte[] 3000))); RunnerB64 = ([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((Get-RunnerText $a)))) })
Check 'the start script (runner included) is far over cmd.exe 8191, so stdin, not the command line, carries it' ($big.Length -gt 8191 -and $rc.Length -lt 3000)
$localSuites = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'remote-local*.ps1' | ForEach-Object { "test\$($_.Name)" })
foreach ($f in @('lib\remote-main.ps1', 'lib\remote-lib.ps1', 'lib\job-limits.ps1', 'test\remote.test.ps1', 'test\compat.test.ps1') + $localSuites) {
    Check "parses: $f" (Test-PsSyntax ([IO.File]::ReadAllText((Join-Path $repo $f))))
}
if ($bash) { foreach ($f in 'remote\agent.sh', 'remote\runner.sh', 'remote\watchdog.sh') { Check "parses (bash -n): $f" ((Invoke-Bash @('-n', ((Join-Path $repo $f).Replace('\', '/')))).Code -eq 0) } }

# ---- plan ----
$pwin = (Format-Plan $a 'wt1' ('a' * 40) 'r1' @('cargo', 'test')) -join "`n"
$pmac = (Format-Plan $b 'wt1' ('a' * 40) 'r1' @('cargo', 'xwin', 'check')) -join "`n"
Check 'plan (Windows): prepare, push forms, Win32_Process.Create, slots, leftover folder, poll' ($pwin -match 'C:\\mq\\repo\.git \(bare\)' -and $pwin -match 'bld-a:C:/mq/repo\.git' -and $pwin -match 'Win32_Process\.Create' -and $pwin -match 'C:\\mq\\wt\\wt1' -and $pwin -match 'every 5 s' -and $pwin -match '"cargo"')
Check 'plan (macOS): scp push, nohup caffeinate, LF job file, the command' ($pmac -match 'bld-b:mq/repo\.git' -and $pmac -match 'nohup caffeinate -i' -and $pmac -match "JOB_CMD=\('cargo' 'xwin' 'check'\)" -and $pmac -match '~/mq/wt/wt1')
$pper = (Format-Plan $a 'wt1' ('a' * 40) '20261214-120000-ab12' @('x') '' '' '' 'per-run') -join "`n"
Check 'plan: the push goes to the run''s own ref, the commit is in the job file, and a per-run checkout shows its folder <key>@<n>' ($pwin -match 'refs/heads/wip-run/r1' -and $pper -match 'refs/heads/wip-run/20261214-120000-ab12' -and $pper -match '"commit":\s+"a{40}"' -and $pper -match '"checkout":\s+"per-run"' -and $pper -match [regex]::Escape('C:\mq\wt\wt1@<n>') -and $pwin -notmatch '@<n>')

# ---- the shared run files (Q13t): the agent's and the runner's own functions, cut out of the scripts and run on a scratch folder ----
function Get-FunctionText([string]$file, [string[]]$names) {
    $ast = [Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
    (($ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $n.Name }, $true) | ForEach-Object { $_.Extent.Text }) -join "`n")
}
$agentPs = Join-Path $repo 'remote\agent.ps1'; $runnerFile = Join-Path $repo 'remote\runner.ps1'
function New-ScratchRun { $d = Join-Path $work ('q13t-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)); New-Item -ItemType Directory $d | Out-Null; $d }
function Read-Plain([string]$p) { try { [IO.File]::ReadAllText($p) } catch { '<none>' } }
# 2. two append-mode streams on one log (the runner's writer and a warning of its watchdog, the agent's Add-RunLog) write at the end each time: no line is written over another
$d2 = New-ScratchRun
$r2 = & {
    $RunDir = $d2; $dir = $d2; $ErrorActionPreference = 'Continue'
    . ([scriptblock]::Create((Get-FunctionText $runnerFile 'New-LogWriter', 'Write-Warn')))
    . ([scriptblock]::Create((Get-FunctionText $agentPs 'Add-RunLog')))
    $w = New-LogWriter; $w.Write("out-1`n"); Write-Warn 'watchdog failed'; $w.Write("out-2`n"); Add-RunLog "$d2\log" 'agent line'; $w.Write("out-3`n"); $w.Dispose()
    Read-Plain "$d2\log"
}
Check "log writers (Q13t 2): a warning and an agent line between the runner's own writes land at the end: no output is overwritten ($(($r2 -replace "`n", '|')))" ($r2 -ceq "out-1`nremote: WARNING: watchdog failed`nout-2`nagent line`nout-3`n")
# 3. the first `exit` stays: the runner's own (a closer wrote first), the agent's closers (another closer's appears between the check and the rename)
$d3 = New-ScratchRun
$r3 = & {
    $RunDir = $d3; $ErrorActionPreference = 'Continue'
    . ([scriptblock]::Create((Get-FunctionText $runnerFile 'Write-ExitFile', 'Write-ExitInPlace', 'Clear-RunLog', 'New-LogWriter')))
    [IO.File]::WriteAllText("$d3\exit", '0'); Write-ExitFile 3
    $kept = Read-Plain "$d3\exit"; Remove-Item "$d3\exit"
    Write-ExitFile 7
    @{ Kept = $kept; Fresh = (Read-Plain "$d3\exit"); Tmp = (Test-Path "$d3\exit.tmp") }
}
Check "runner exit (Q13t 3): an `exit` a closer wrote first stays ($($r3.Kept)), and without one the runner's code is written ($($r3.Fresh)) with no temp left" ($r3.Kept -eq '0' -and $r3.Fresh -eq '7' -and -not $r3.Tmp)
$d3b = New-ScratchRun
$r3b = & {
    $TestExitFirst = '0'
    . ([scriptblock]::Create((Get-FunctionText $agentPs 'Write-RunFile', 'Write-Exit')))
    Write-Exit $d3b 3 'a closer'
    @{ Exit = (Read-Plain "$d3b\exit"); Left = @(Get-ChildItem $d3b -Filter 'exit.*.tmp').Count }
}
Check "agent exit (Q13t 3): a second closer whose rename finds another's `exit` leaves it (exit $($r3b.Exit), not 3) and no temp" ($r3b.Exit -eq '0' -and $r3b.Left -eq 0)
# 4. a plain `stop` never replaces a `hand` one; a hand stop replaces a plain one
$d4 = New-ScratchRun
$r4 = & {
    . ([scriptblock]::Create((Get-FunctionText $agentPs 'Write-RunFile')))
    [IO.File]::WriteAllText("$d4\stop", 'hand'); Write-RunFile "$d4\stop" 'stop' -Atomic -NoReplace; $a = Read-Plain "$d4\stop"
    Remove-Item "$d4\stop"; Write-RunFile "$d4\stop" 'stop' -Atomic -NoReplace; $b = Read-Plain "$d4\stop"
    Write-RunFile "$d4\stop" 'hand' -Atomic; $c = Read-Plain "$d4\stop"
    @{ A = $a; B = $b; C = $c; Tmp = @(Get-ChildItem $d4 -Filter 'stop.*.tmp').Count }
}
Check "stop file (Q13t 4): a plain stop over a hand one leaves hand ($($r4.A)), over nothing writes stop ($($r4.B)), a hand stop replaces a stop ($($r4.C)), no temp left" ($r4.A -eq 'hand' -and $r4.B -eq 'stop' -and $r4.C -eq 'hand' -and $r4.Tmp -eq 0)
# 5. under `Continue` a rename that fails (a temp a scanner holds open, no delete share) must not end the function silently: the exit file is written, and no error leaks into the runner's output
$d5 = New-ScratchRun
$held = New-Object IO.FileStream("$d5\exit.tmp", 'Create', 'ReadWrite', 'ReadWrite')
[IO.File]::WriteAllText("$d5\result", 'old')
$held2 = New-Object IO.FileStream("$d5\result", 'Open', 'Read', 'ReadWrite')      # a reader without the delete share (a scanner): the rename over `result` is refused
$r5 = $null; $e5 = @()
try {
    $e5 = @(& {
        $RunDir = $d5; $ErrorActionPreference = 'Continue'
        . ([scriptblock]::Create((Get-FunctionText $runnerFile 'Write-ExitFile', 'Write-ExitInPlace', 'Clear-RunLog', 'New-LogWriter', 'Write-Result')))
        Write-ExitFile 3
        $script:r5 = Read-Plain "$d5\exit"
        $script:infraText = 'why'
        Write-Result 5
    } 2>&1 | Where-Object { $_ -is [Management.Automation.ErrorRecord] })
} finally { $held.Dispose(); $held2.Dispose() }
Check "runner files (Q13t 5): an exit.tmp that cannot be renamed still ends in an `exit` (3, got '$r5'); a result rename that is refused leaks no error record ($($e5.Count)) and leaves the old result ($(Read-Plain "$d5\result"))" ($r5 -eq '3' -and $e5.Count -eq 0 -and (Read-Plain "$d5\result") -eq 'old')
# 6. (Q14t 6) the in-place write of the exit file creates it new, so an `exit` that appeared since the check stays; and an exit.tmp whose rename failed because `exit` stands is deleted.
# The first Test-Path (the check at the top of Write-ExitFile) is made to say "no exit" while one stands: the `exit` that appears just after the check.
$d6 = New-ScratchRun
$r6 = & {
    $RunDir = $d6; $ErrorActionPreference = 'Continue'
    . ([scriptblock]::Create((Get-FunctionText $runnerFile 'Write-ExitFile', 'Write-ExitInPlace', 'Clear-RunLog', 'New-LogWriter')))
    [IO.File]::WriteAllText("$d6\exit", '0')
    $thrown = $false; try { Write-ExitInPlace "$d6\exit" '3' } catch { $thrown = $true }
    $inPlace = Read-Plain "$d6\exit"
    $script:tpn = 0
    function Test-Path { param([string]$LiteralPath, [string]$Path) $script:tpn++; if ($script:tpn -eq 1) { return $false }; Microsoft.PowerShell.Management\Test-Path @PSBoundParameters }
    Write-ExitFile 3
    @{ Thrown = $thrown; InPlace = $inPlace; After = (Read-Plain "$d6\exit"); Tmp = [IO.File]::Exists("$d6\exit.tmp") }
}
Check "runner exit (Q14t 6): the in-place write does not overwrite a standing `exit` (refused: $($r6.Thrown), still '$($r6.InPlace)'), an `exit` that appears after the check stays ('$($r6.After)'), and no exit.tmp is left ($($r6.Tmp))" ($r6.Thrown -and $r6.InPlace -eq '0' -and $r6.After -eq '0' -and -not $r6.Tmp)
# 6b. (Q15t 2) the in-place write fails after CreateNew made the file (the write is replaced by a throw: a stub for a full disk): the empty `exit` this call made goes, so the later fallback can write the code
$d6b = New-ScratchRun
$r6b = & {
    $RunDir = $d6b; $ErrorActionPreference = 'Continue'
    $failText = (Get-FunctionText $runnerFile 'Write-ExitInPlace') -replace '\$fs\.Write\(\$b, 0, \$b\.Length\)', "throw 'simulated write failure'"
    $stubbed = $failText -match 'simulated write failure'
    . ([scriptblock]::Create($failText))
    $thrown = $false; try { Write-ExitInPlace "$d6b\exit" '3' } catch { $thrown = $true }
    $gone = -not (Test-Path -LiteralPath "$d6b\exit")
    # a standing `exit` is not this call's: CreateNew refuses, the stub is never reached, the file stays
    [IO.File]::WriteAllText("$d6b\exit", '0')
    $thrown2 = $false; try { Write-ExitInPlace "$d6b\exit" '3' } catch { $thrown2 = $true }
    @{ Stubbed = $stubbed; Thrown = $thrown; Gone = $gone; Thrown2 = $thrown2; Kept = (Read-Plain "$d6b\exit") }
}
Check "runner exit (Q15t 2): an in-place write that fails leaves no empty `exit` (thrown: $($r6b.Thrown), file gone: $($r6b.Gone)); a standing `exit` is refused and kept ('$($r6b.Kept)')" ($r6b.Stubbed -and $r6b.Thrown -and $r6b.Gone -and $r6b.Thrown2 -and $r6b.Kept -eq '0')
# 7. (Q14t 3) the proof after a kill: the process list and the start time only (no CIM call), bounded by the caller's budget
$d7 = New-Object Diagnostics.ProcessStartInfo 'cmd.exe', '/c exit 0'; $d7.UseShellExecute = $false; $d7.CreateNoWindow = $true
$p7 = [Diagnostics.Process]::Start($d7); $dead7 = "$($p7.Id) $($p7.StartTime.ToFileTimeUtc())"; $p7.WaitForExit(); $p7.Dispose()
$live7 = "$PID $((Get-Process -Id $PID).StartTime.ToFileTimeUtc())"; $other7 = "$PID $((Get-Process -Id $PID).StartTime.ToFileTimeUtc() + 600000000)"
$proofText = Get-FunctionText $agentPs 'Test-RunnerGone'
$r7 = & {
    . ([scriptblock]::Create((Get-FunctionText $agentPs 'Test-RunnerGone', 'Get-PidInfo', 'Test-SameStart')))
    @{ Dead = (Test-RunnerGone $dead7); Live = (Test-RunnerGone $live7); Stranger = (Test-RunnerGone $other7); NoStart = (Test-RunnerGone "$PID"); NoPid = (Test-RunnerGone '') }
}
$agentText = [IO.File]::ReadAllText($agentPs)
Check "stop proof (Q14t 3): a pid nobody holds is gone ($($r7.Dead)), a live one with its start is not ($($r7.Live)), one with another start is a stranger's, so gone ($($r7.Stranger)); no CIM call in the proof, and the wait is bounded by Get-RefMs 5000" (
    $r7.Dead -eq $true -and $r7.Live -eq $false -and $r7.Stranger -eq $true -and $r7.NoStart -eq $true -and $r7.NoPid -eq $true -and $proofText -notmatch 'Cim' -and $agentText -match 'proofMs = Get-RefMs 5000' -and $agentText -notmatch 'for \(\$i = 0; \$i -lt 20; \$i\+\+\) \{ if \(\(Get-RunnerState')

# native stderr under 'Stop' (what `mq clean`, `tool`, `get` and `machine` run with): a line on stderr is neither a failure of the toolchain question nor the end of taskkill
function rustc { cmd.exe /c 'echo warning: test 1>&2'; 'commit-hash: abc123' }
$tc = Get-ControllerToolchainId 'stable'
Remove-Item Function:\rustc
Check "toolchain id: a warning on rustc's stderr under 'Stop' still gives the commit hash (got '$tc')" ($tc -eq 'abc123')
$script:tkDone = $false
function taskkill.exe { cmd.exe /c 'echo ERROR: test 1>&2'; $script:tkDone = $true }
$bp = Invoke-BoundedProcess 'ping.exe' @('-n', '30', '127.0.0.1') 1
Remove-Item Function:\taskkill.exe
Check "bounded process: a taskkill that writes to stderr runs to its end, and the process is ended (code $($bp.Code))" ($script:tkDone -and $bp.TimedOut -and $bp.Code -eq 124)

Complete-Tests
