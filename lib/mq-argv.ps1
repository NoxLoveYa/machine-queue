# The arguments of `mq` handed to its own second process (bin/mq.ps1), as one string of plain text: "<count>:" and then each argument as base64 of its UTF-8 bytes, joined by ",".
# No JSON: ConvertFrom-Json in PowerShell 7 turns a string that looks like a date ("2030-01-31T14:00:00+01:00") into a DateTime, and the command then got another text.
# The count tells "no arguments" ("0:") from one empty argument ("1:"). Pure string work: the same under Windows PowerShell 5.1 and PowerShell 7.
function ConvertTo-MqArgvPack([string[]]$Argv) {
    $items = New-Object Collections.ArrayList
    if ($null -ne $Argv) { foreach ($a in $Argv) { [void]$items.Add([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$a"))) } }
    "$($items.Count):" + ($items -join ',')
}
# The arguments of a pack, as a string array (wrap the call in @(): an empty list leaves the function as nothing). A text that is no pack throws.
function ConvertFrom-MqArgvPack([string]$Pack) {
    $n = 0; $i = $Pack.IndexOf(':')
    if ($i -lt 1 -or -not [int]::TryParse($Pack.Substring(0, $i), [ref]$n) -or $n -lt 0) { throw 'the argument pack of mq is damaged' }
    if ($n -eq 0) { return }
    $parts = $Pack.Substring($i + 1).Split(',')
    if ($parts.Count -ne $n) { throw 'the argument pack of mq is damaged' }
    foreach ($p in $parts) { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p)) }
}
