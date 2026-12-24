# Tests of `mq desktop on|off|status`: the switch is shared by every worktree of one clone and no other, and `mq job` obeys it. Temp folders only; the one job
# that runs is an echo on this controller, and no machine is reached.
#   powershell -NoProfile -File test\desktop.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'assert.ps1')
$repo = Split-Path -Parent $PSScriptRoot
$mq = Join-Path $repo 'bin\mq.ps1'
foreach ($v in 'MQ_PROJECT_CONFIG', 'MQ_REMOTE_PREFIX') { Remove-Item -Path "Env:$v" -ErrorAction SilentlyContinue }

$machines = New-TestRoot; $env:MQ_MACHINES = $machines
$env:MQ_JOBS_DIR = New-TestRoot
Write-TestFile (Join-Path $machines 'machines\builder.psd1') "@{ Alias = 'box.invalid'; Os = 'windows'; Root = 'C:\mq' }"
[void](New-Item -ItemType Directory -Path (Join-Path $machines 'default') -Force)
Copy-Item (Join-Path $repo 'examples\default\*.psd1') (Join-Path $machines 'default')

$root = New-TestRoot
function New-Repo([string]$path) {
    [void](New-Item -ItemType Directory -Path $path -Force)
    & git -C $path init -q 2>&1 | Out-Null
    & git -C $path -c user.name=alice -c "user.email=$('alice' + [char]64 + 'test.invalid')" commit -q --allow-empty -m first 2>&1 | Out-Null
    $path
}
$app = New-Repo (Join-Path $root 'app')
$other = New-Repo (Join-Path $root 'other')
& git -C $app worktree add -q --detach (Join-Path $root 'app-wt') 2>&1 | Out-Null
$wt = Join-Path $root 'app-wt'

function Mq([string]$dir) {
    Push-Location $dir
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $mq @args 2>&1 | ForEach-Object { "$_" }) -join "`n" } finally { $ErrorActionPreference = $old; Pop-Location }
    [pscustomobject]@{ Code = $LASTEXITCODE; Text = $text }
}

Assert-Match (Mq $app desktop status).Text 'desktop: off' 'off until it is turned on'
Assert-Equal (Mq $wt desktop on).Code 0 'on: exit 0'
Assert-Match (Mq $app desktop).Text 'desktop: on' 'on in one worktree is on in the whole clone'
Assert-Match (Mq $other desktop status).Text 'desktop: off' 'and in no other repository'
Assert-True (-not (& git -C $app status --porcelain)) 'nothing is written into the repository'
Assert-Equal (Mq $root desktop on).Code 1 'outside a repository: refused'
Assert-Equal (Mq $app desktop maybe).Code 1 'an unknown word: refused'

$plan = Mq $app job -Plan -- cargo build
Assert-Match $plan.Text 'mq desktop is on for this repository: running on desktop' 'job: says in one line that it runs here'
Assert-True ($plan.Text -notmatch '(?m)^\s+builder\s') 'job: no worker is in the plan'
$no = Mq $app job -Machine builder -- cargo build
Assert-True ($no.Code -eq 1 -and $no.Text -match 'mq desktop is on for this repository: -Machine builder is refused') 'job: -Machine is refused with the reason'
$yes = Mq $app job -Machine builder --force -Plan -- cargo build
Assert-Match $yes.Text '(?m)^\s+builder\s+can' 'job: --force goes to the named machine'
$mac = Mq $app job -Plan -- swift build
Assert-True ($mac.Text -match 'mq desktop is on for this repository, but class mac cannot run on desktop: using the workers' -and $mac.Text -notmatch 'running on desktop' -and $mac.Text -match '(?m)^\s+builder\s') "job: a class that cannot run here goes to the workers ($($mac.Text))"
$run = Mq $wt job -Class script -- cmd /c echo here
Assert-True ($run.Code -eq 0 -and $run.Text -match 'running on desktop' -and $run.Text -match '(?m)^here') "job: runs on this controller ($($run.Code): $($run.Text))"

Assert-Equal (Mq $app desktop off).Code 0 'off: exit 0'
Assert-Equal (Mq $app desktop off).Code 0 'off twice is fine'
Assert-Match (Mq $wt desktop status).Text 'desktop: off' 'off everywhere in the clone'
Assert-True ((Mq $app job -Plan -- cargo build).Text -match '(?m)^\s+builder\s+can') 'job: the workers again'

Complete-Tests
