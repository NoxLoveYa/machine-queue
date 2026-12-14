# The assertions of the PowerShell suites. Dot-source it from a *.test.ps1 file and end that file with `Complete-Tests`.
$script:Pass = 0
$script:Fail = 0
$script:TestRoots = New-Object System.Collections.Generic.List[string]

function Format-Value($v) {
    if ($null -eq $v) { return '<null>' }
    if ($v -is [string]) { return "'$v'" }
    if ($v -is [System.Collections.IDictionary]) { return ($v.Keys | Sort-Object | ForEach-Object { "$_=$(Format-Value $v[$_])" }) -join ';' }
    if ($v -is [System.Collections.IEnumerable]) { return '[' + ((@($v) | ForEach-Object { Format-Value $_ }) -join ', ') + ']' }
    "$v"
}
function Add-Result([bool]$ok, [string]$name, [string]$detail = '') {
    if ($ok) { $script:Pass++; Write-Host "ok   - $name" }
    else { $script:Fail++; Write-Host "FAIL - $name$(if ($detail) { ": $detail" })" }
}
function Assert-Equal($Actual, $Expected, [string]$Name) {
    $a = Format-Value $Actual; $e = Format-Value $Expected
    Add-Result ($a -ceq $e) $Name "expected $e, got $a"
}
function Assert-True($Condition, [string]$Name) { Add-Result ([bool]$Condition) $Name 'condition is false' }
function Assert-Match([string]$Text, [string]$Pattern, [string]$Name) { Add-Result ($Text -match $Pattern) $Name "'$Text' does not match /$Pattern/" }
function Assert-NotMatch([string]$Text, [string]$Pattern, [string]$Name) { Add-Result ($Text -notmatch $Pattern) $Name "'$Text' matches /$Pattern/" }
# Passes when the block throws and the message matches $Pattern.
function Assert-Throws([scriptblock]$Block, [string]$Pattern, [string]$Name) {
    $msg = $null
    try { & $Block | Out-Null } catch { $msg = $_.Exception.Message }
    if ($null -eq $msg) { Add-Result $false $Name 'nothing was thrown' } else { Add-Result ($msg -match $Pattern) $Name "message '$msg' does not match /$Pattern/" }
}

# A fresh folder under the temp folder; removed by Complete-Tests. Tests never touch the real ~/.machine-queue.
function New-TestRoot {
    $p = Join-Path ([IO.Path]::GetTempPath()) ('mq-test-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
    [void](New-Item -ItemType Directory -Path $p)
    $script:TestRoots.Add($p)
    $p
}
function Write-TestFile([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Complete-Tests {
    foreach ($r in $script:TestRoots) { Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue }
    Write-Host "RESULT passed=$($script:Pass) failed=$($script:Fail)"
    exit $(if ($script:Fail) { 1 } else { 0 })
}
