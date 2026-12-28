# Git LFS in the sync (docs/transport/sync.md, "Git LFS"): the objects the worker lacks arrive and check out, a corrupt or a missing one does not, and the
# store's prune. Needs git-lfs.   powershell -NoProfile -File test\remote-local-lfs.test.ps1     (the shared setup: test\remote-local-fixture.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'remote-local-fixture.ps1')

function Invoke-Quiet([scriptblock]$git) { $ErrorActionPreference = 'Continue'; & $git *> $null }      # (git's warnings on stderr are no errors)
function New-LfsRepo([string]$dir) {
    New-Item -ItemType Directory -Force $dir | Out-Null
    Invoke-Quiet { git init -q $dir; git -C $dir lfs install --local --skip-repo }
    Set-Content "$dir\.gitattributes" '*.bin filter=lfs diff=lfs merge=lfs -text'
}
function Set-Bytes([string]$file, [int]$seed) { $b = New-Object byte[] 300000; (New-Object Random $seed).NextBytes($b); [IO.File]::WriteAllBytes($file, $b) }
function Get-Oid([string]$file) { (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant() }
function Get-StoreFile([string]$oid) { "$root\repo.git\lfs\objects\$($oid.Substring(0, 2))\$($oid.Substring(2, 2))\$oid" }
function Test-Arrived([string]$there, [string]$here) { (Test-Path -LiteralPath $there) -and (Get-Oid $there) -eq (Get-Oid $here) }
$noCall = @{ MQ_TEST_NET_DOWN_ACTIONS = 'lfs' }      # the LFS call never reaches the machine: a run that makes one cannot pass

try {
    # a repository without LFS makes no such call (a `filter=` of another kind is not LFS)
    $plain = Join-Path $work 'plain'; New-Item -ItemType Directory $plain | Out-Null
    Set-Content "$plain\.gitattributes" '*.txt text'; Set-Content "$plain\a.txt" 'a'
    Invoke-Quiet { git init -q $plain; Invoke-G $plain @('add', '-A'); Invoke-G $plain @('commit', '-q', '-m', 'init') }
    $r = Wait-Remote (Start-Remote $okRun $plain @noCall)
    Check "no LFS: the run makes no LFS call (exit $($r.Code))" ($r.Code -eq 0)

    # a linked worktree with a submodule, LFS files in both, modified and never committed; .lfsconfig names a server nothing reaches
    $main = Join-Path $work 'lfs\main'; New-LfsRepo $main
    Set-Bytes "$main\a.bin" 1
    Invoke-Quiet { Invoke-G $main @('add', '-A'); Invoke-G $main @('commit', '-q', '-m', 'init') }
    $wt = Join-Path $work 'lfs\linked'
    Invoke-Quiet { git -C $main worktree add -q $wt -b side }
    $sub = "$wt\libs\sub"; New-LfsRepo $sub
    Set-Bytes "$sub\s.bin" 2
    Set-Content "$wt\.lfsconfig" "[lfs]`n`turl = https://lfs.invalid.invalid/repo"
    Invoke-Quiet { Invoke-G $sub @('add', '-A'); Invoke-G $sub @('commit', '-q', '-m', 'sub'); Invoke-G $wt @('submodule', 'add', '-q', 'https://invalid.invalid/sub.git', 'libs/sub'); Invoke-G $wt @('add', '-A'); Invoke-G $wt @('commit', '-q', '-m', 'add sub') }
    Set-Bytes "$wt\a.bin" 3; Set-Bytes "$sub\s.bin" 4
    $w = "$root\wt\$(Get-WorktreeKey $wt)"
    $r = Wait-Remote (Start-Remote $okRun $wt) 120
    if ($r.Code -ne 0) { Write-Host $r.Out }
    Check "send: the run ends with exit 0 and says it sends the two objects (exit $($r.Code))" ($r.Code -eq 0 -and $r.Out -match 'sending 2 Git LFS object')
    Check 'send: the files of the linked worktree and of its submodule are there with their real, modified content' ((Test-Arrived "$w\a.bin" "$wt\a.bin") -and (Test-Arrived "$w\libs\sub\s.bin" "$sub\s.bin"))
    Check 'send: the store holds both objects and no transfer folder is left' ((Test-Path (Get-StoreFile (Get-Oid "$wt\a.bin"))) -and (Test-Path (Get-StoreFile (Get-Oid "$sub\s.bin"))) -and -not (Get-ChildItem "$root\repo.git\lfs\incoming" -ErrorAction SilentlyContinue))

    $stored = Get-StoreFile (Get-Oid "$wt\a.bin")
    [IO.File]::SetLastWriteTimeUtc($stored, [DateTime]::UtcNow.AddDays(-30))
    $r = Wait-Remote (Start-Remote $okRun $wt)
    Check "again: nothing is sent twice (exit $($r.Code))" ($r.Code -eq 0 -and $r.Out -notmatch 'sending \d+ Git LFS')
    Check 'again: the object the run asked about is stamped now, so the prune keeps it' (([DateTime]::UtcNow - [IO.File]::GetLastWriteTimeUtc($stored)).TotalHours -lt 1)

    # an object this computer never pulled (a committed file git sees as unchanged, so no sync cleans it again): fine when the machine has it, else refused
    $settle = { [IO.File]::SetLastWriteTimeUtc("$wt\a.bin", [DateTime]::UtcNow.AddHours(-1)); Invoke-Quiet { Invoke-G $wt @('add', 'a.bin') } }      # (a file as new as the index is hashed again)
    & $settle
    Invoke-Quiet { Invoke-G $wt @('commit', '-q', '-m', 'a') }
    $local = { param($f) $o = Get-Oid $f; (git -C $wt lfs env | Where-Object { $_ -like 'LocalMediaDir=*' }).Substring(14) + "\$($o.Substring(0, 2))\$($o.Substring(2, 2))\$o" }
    Remove-Item -Force (& $local "$wt\a.bin")
    $r = Wait-Remote (Start-Remote $okRun $wt)
    Check "missing here, there: the run goes (exit $($r.Code))" ($r.Code -eq 0)
    Remove-Item -Force $stored
    $rf = Join-Path $work 'res-gone.json'; $watch = New-RunDirWatcher
    $r = Wait-Remote (Start-Remote (@('-ResultFile', "`"$rf`"") + $okRun) $wt)
    $j = if (Test-Path $rf) { Get-Content $rf -Raw | ConvertFrom-Json } else { [pscustomobject]@{ infra = $true; code = 0 } }
    if ($r.Code -ne 1) { Write-Host $r.Out }
    Check "missing everywhere: exit 1, not infrastructure (no retry), names the file and git lfs pull (exit $($r.Code))" ($r.Code -eq 1 -and $j.code -eq 1 -and $j.infra -eq $false -and $r.Out -match '(?m)^  a\.bin\s*$' -and $r.Out -match 'git lfs pull')
    Check 'missing everywhere: nothing was started' (-not (& $watch))

    # a damaged object never enters the store: its bytes do not hash to its name
    Set-Bytes "$wt\a.bin" 5
    & $settle
    $bad = & $local "$wt\a.bin"
    Set-Bytes $bad 6      # (the same size, other bytes: only the hash tells)
    $r = Wait-Remote (Start-Remote $okRun $wt) 120
    if ($r.Code -ne 3) { Write-Host $r.Out }
    Check "damaged: no machine takes the job (exit $($r.Code)) and the store never holds the object" ($r.Code -eq 3 -and $r.Out -match 'did not arrive whole' -and -not (Test-Path (Get-StoreFile (Get-Oid "$wt\a.bin"))))

    # the prune: what nobody asked for in 14 days goes, the rest stays
    $old = Get-StoreFile (Get-Oid "$sub\s.bin")
    $young = Get-StoreFile ('ab' * 32); Write-TestFile $young 'x'
    [IO.File]::SetLastWriteTimeUtc($old, [DateTime]::UtcNow.AddDays(-15)); [IO.File]::SetLastWriteTimeUtc($young, [DateTime]::UtcNow.AddDays(-13))
    $pr = Invoke-Agent $m 'prune' (Get-PruneVars 0) 120
    Check 'prune without -Apply: the store is left alone' ($pr.Out -match 'RC-OK pruned' -and (Test-Path $old))
    $pr = Invoke-Agent $m 'prune' (Get-PruneVars 1) 120
    Check 'prune: an object unused for 15 days goes, one of 13 days stays' ($pr.Out -match 'RC-OK pruned' -and -not (Test-Path $old) -and (Test-Path $young))
} finally { Remove-Fixture }
Complete-Tests
