# Tests of the default project config: the last step of the search order, the name a repository gets, what the queue learns per repository,
# `mq init`, the shipped example's classes and the package caches. Temp folders only; nothing reads the real ~/.machine-queue.
#   powershell -NoProfile -File test\default-config.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'assert.ps1')
$repo = Split-Path -Parent $PSScriptRoot
foreach ($l in 'config', 'machines', 'remote-lib', 'job-lib', 'job-needs') { . (Join-Path $repo "lib\$l.ps1") }
foreach ($v in 'MQ_MACHINES', 'MQ_JOBS_DIR', 'MQ_PROJECT_CONFIG') { Remove-Item -Path "Env:$v" -ErrorAction SilentlyContinue }
function New-Repo([string]$path) {
    [void](New-Item -ItemType Directory -Path $path -Force)
    & git -C $path init -q 2>&1 | Out-Null
    & git -C $path -c user.name=alice -c "user.email=$('alice' + [char]64 + 'test.invalid')" commit -q --allow-empty -m first 2>&1 | Out-Null
    [IO.Path]::GetFullPath($path)
}

$machines = New-TestRoot; $env:MQ_MACHINES = $machines
$root = New-TestRoot
$app = New-Repo (Join-Path $root 'one\app')
$app2 = New-Repo (Join-Path $root 'two\app')      # the same folder name in another parent
& git -C $app worktree add -q --detach (Join-Path $root 'app-wt') 2>&1 | Out-Null

# ---- mq init ----
$mq = Join-Path $repo 'bin\mq.ps1'
$out = "$(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $mq init 2>&1)"
Assert-Equal $LASTEXITCODE 0 'init: exit 0'
$def = Join-Path $machines 'default'
Assert-True ((Test-Path (Join-Path $def 'machine-queue.psd1')) -and (Test-Path (Join-Path $def 'ranking.psd1'))) 'init: writes both files to <machines>/default'
Write-TestFile (Join-Path $def 'ranking.psd1') '# mine'
$out = "$(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $mq init 2>&1)"
Assert-Equal ([IO.File]::ReadAllText((Join-Path $def 'ranking.psd1'))) '# mine' 'init: never overwrites a file that is there'
Assert-Match $out 'kept ' 'init: and says it kept it'
Copy-Item (Join-Path $repo 'examples\default\ranking.psd1') (Join-Path $def 'ranking.psd1') -Force

# ---- search order and name ----
$p = Get-ProjectConfig -Dir $app
Assert-Equal $p.Source (Join-Path $def 'machine-queue.psd1') 'no config of its own: the default config'
Assert-Equal $p.Name 'app' 'default config: the name is the repository folder'
Assert-Equal $p.Warnings.Count 0 'the shipped default config has no warning'
$wt = Get-ProjectConfig -Dir (Join-Path $root 'app-wt')
Assert-Equal $wt.Name 'app' 'default config: a linked worktree has the name of the main one'
Assert-Equal $wt.NeedKey.Scope $p.NeedKey.Scope 'default config: and shares what the queue learns'
$other = Get-ProjectConfig -Dir $app2
Assert-Equal $other.Name 'app' 'the same folder name in another parent: the same name'
Assert-True ($other.NeedKey.Scope -ne $p.NeedKey.Scope) 'but its own history'
Write-TestFile (Join-Path $app2 'machine-queue.psd1') "@{ Name = 'own' }"
$own = Get-ProjectConfig -Dir $app2
Assert-Equal $own.Name 'own' "the project's own config wins over the default"
Assert-True (-not $own.NeedKey.Scope) 'and its history keys stay as before'

# ---- learned needs are per repository ----
$k1 = Get-NeedKey @('cargo', 'test') 'test' $null (Get-NeedKeyConfig @{ NeedKey = $p.NeedKey; Presets = @('cargo') })
$k0 = Get-NeedKey @('cargo', 'test') 'test' $null (Get-NeedKeyConfig @{ NeedKey = @{}; Presets = @('cargo') })
Assert-Equal $k1.Exact "[$($p.NeedKey.Scope)] $($k0.Exact)" 'the exact key carries the repository'
Assert-Equal $k1.Family "[$($p.NeedKey.Scope)] $($k0.Family)" 'the family key too'

# ---- the shipped classes ----
$r = Import-Ranking $p.Ranking $p
$win = [pscustomobject]@{ Name = 'builder'; Os = 'windows'; Classes = @(); Transport = 'ssh'; Root = 'C:\mq' }
$mac = [pscustomobject]@{ Name = 'mini'; Os = 'macos'; Classes = @(); Transport = 'ssh'; Root = '~/mq' }
$desk = New-DispatcherMachine $r $app
$r = Expand-RankingForMachines $r @($win, $mac, $desk)
Assert-Equal @(Get-RankingWarnings $r @($win, $mac, $desk)).Count 0 'the shipped ranking has no warning'
Assert-Equal (Get-ClassFirstChoice 'script' $r) 'mini' 'script: macOS first'
$same = { param($m) $script:cmdNow }
foreach ($c in 'powershell', 'cmd', 'C:\Windows\System32\cmd.exe', 'tools\x.ps1', 'run.cmd', 'app.exe') { $script:cmdNow = @($c, 'a'); Assert-Equal "$(Get-WindowsOnlyRefused 'script' @($win, $mac, $desk) $r $same)" 'mini' "a Windows-only command ($c) leaves the macOS worker out" }
foreach ($c in 'python', 'node', 'bash', 'pwsh', 'tools/powershell/run.py') { $script:cmdNow = @($c, 'x.ps1'); Assert-Equal @(Get-WindowsOnlyRefused 'script' @($win, $mac, $desk) $r $same).Count 0 "any other command ($c) may run there" }
$script:cmdNow = @('powershell')
Assert-Equal @(Get-WindowsOnlyRefused 'script' @($mac) $r $same).Count 0 'a job sent to the macOS worker alone keeps it'
Assert-Equal @(Get-WindowsOnlyRefused 'script' @($win, $mac) $r { param($m) if ($m.Os -eq 'macos') { 'bash' } else { 'powershell' } }).Count 0 'a command the project changes for macOS keeps it'
$cases = [ordered]@{
    'cargo build' = 'build'; 'cargo clippy' = 'build'; 'cargo test' = 'test'; 'cargo fmt --check' = 'script'
    'go build ./...' = 'build'; 'go test ./...' = 'test'; 'go vet ./...' = 'script'
    'npm run build' = 'build'; 'pnpm build' = 'build'; 'npx vite build' = 'build'; 'npm test' = 'script'; 'npm.cmd run lint' = 'script'; 'node scripts/check.js' = 'script'; 'npm run package' = 'native'; 'npx electron-builder' = 'native'
    'python -m pytest' = 'script'; 'pytest -q' = 'script'; 'uv build' = 'build'
    'dotnet build' = 'native'; 'dotnet test' = 'test'; 'dotnet format' = 'script'
    'cmake --build out' = 'native'; 'ctest --test-dir out' = 'test'
    'swift build' = 'mac'; 'xcodebuild -scheme App' = 'mac'
    'powershell -File test\run.ps1' = 'test'; 'make' = 'test'
}
foreach ($c in $cases.Keys) { Assert-Equal (Get-JobClass ($c -split ' ') $r).Class $cases[$c] "class of: $c" }
Assert-Equal (Resolve-JobInfo @('npm', 'test') $r 'native').Class 'native' '-Class wins over a rule'
Assert-Equal @($r.Classes['mac'].Keys) @('mini') 'mac: macOS only'
Assert-Equal @($r.Classes['native'].Keys | Sort-Object) @('builder', 'desktop') 'native: the Windows worker and the controller'

# ---- the package caches ----
$e = Get-AttemptEnv 'build' 'builder' $win $r
Assert-Equal $e.npm_config_cache 'C:\mq/cache/npm' 'npm cache in the build root'
Assert-Equal (@($e.Keys | Sort-Object) -join ',') 'BUN_INSTALL_CACHE_DIR,GOCACHE,GOMODCACHE,npm_config_cache,PIP_CACHE_DIR,UV_CACHE_DIR' 'the six caches, no cross variables on Windows'
$e = Get-AttemptEnv 'build' 'mini' $mac $r
Assert-Equal "$($e.GOCACHE) $($e.GOOS) $($e.CGO_ENABLED)" '{root}/cache/go-build windows 0' 'macOS build: caches, and go builds for Windows'
Assert-Equal (Get-AttemptEnv 'build' $desk.Name $desk $r).Count 0 'the controller keeps its own caches'
$file = New-JobFile ([pscustomobject]@{ Os = 'macos'; Root = '~/mq'; Env = @{}; PathAppend = @(); MaxJobs = 1; CargoBuildJobs = ''; TestThreads = '' }) ([ordered]@{ RunId = 'r'; Worktree = 'app'; Command = @('go', 'build'); Env = $e })
Assert-Match $file "JOB_ENV\+=\(GOCACHE=""\`$HOME""'/mq/cache/go-build'\)" 'a {root} value of a ~/ root is under the home of the macOS worker, not the text'
Assert-Match $file "JOB_ENV\+=\(GOOS='windows'\)" 'other values stay as written'
$file = New-JobFile ([pscustomobject]@{ Os = 'macos'; Root = '~/mq'; Env = @{ M = '{root}/m' }; PathAppend = @(); MaxJobs = 1; CargoBuildJobs = ''; TestThreads = '' }) ([ordered]@{ RunId = 'r'; Worktree = 'app'; Command = @('go'); Env = @{ X = '~/x' } })
Assert-True ($file -match "(?m)^JOB_ENV\+=\(X='~/x'\)$" -and $file -match "(?m)^JOB_ENV\+=\(M='\{root\}/m'\)$") 'a value written with ~/ and a machine value are passed as written'

Complete-Tests
