# The arguments of `mq` handed to its own second process (bin/mq.ps1), as one string of plain text: "<count>:" and then each argument as base64 of its UTF-8 bytes, joined by ",".
# No JSON: ConvertFrom-Json in PowerShell 7 turns a string that looks like a date ("2030-01-31T14:00:00+01:00") into a DateTime, and the command then got another text.
# The count tells "no arguments" ("0:") from one empty argument ("1:"). Pure string work: the same under Windows PowerShell 5.1 and PowerShell 7.
function ConvertTo-MqArgvPack([string[]]$Argv) {
    $items = New-Object Collections.ArrayList
    if ($null -ne $Argv) { foreach ($a in $Argv) { [void]$items.Add([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$a"))) } }
    "$($items.Count):" + ($items -join ',')
}
# The arguments bin/mq.ps1 got when it was called from a PowerShell SESSION (`& bin\mq.ps1 job -Machine a,b -- cargo test -p x,y`), as the text the person typed. A script with no param block
# gets `a,b` as ONE array argument (a process started with -File gets the text `a,b`) and loses a bare `--`, so: an array argument written as a comma list on the line is its items joined with ",",
# an array held by a variable or an expression (`$x`, `@()`) is its items one by one (an empty one is none), and a `--` is put back at its
# place, found by parsing the line of the call ($MyInvocation.Line, with $Offset = OffsetInLine) for the command that calls this script ($ScriptPath). When that call cannot be found, every array is joined with ",".
# Returns @{ Args = [string[]]; Lost = $bool };
# Lost: the line has a `--` that could not be placed (a call with a splatted variable, or one that cannot be told from another on the line): the caller refuses and points to bin\mq.cmd.
# The command is the one that starts at the column PowerShell reports ($Offset) when exactly one does (a call through a variable or an alias has no name to look for, and another call of this script
# on the line must not be taken for it); only then the one named like the script, else the one command of the line that has a `--`. PowerShell removes only the FIRST bare `--` of a call
# (a later one reaches the script as an argument), so only that one is put back.
function Get-MqSessionArgv([object[]]$ArgList, [string]$Line, [int]$Offset, [string]$ScriptPath) {
    $isList = { param($a) $a -is [Collections.IList] -and $a -isnot [string] }
    $flat = New-Object Collections.Generic.List[string]; $hasList = $false
    foreach ($a in $ArgList) { if (& $isList $a) { $hasList = $true; $flat.Add((@($a | ForEach-Object { "$_" }) -join ',')) } else { $flat.Add("$a") } }
    $result = @{ Args = [string[]]$flat.ToArray(); Lost = $false }      # (the fallback: every list joined with ",", as if it were written a,b)
    $hasDash = [bool]($Line -and $Line -match '(^|\s)--(\s|$)')
    if (-not $Line -or (-not $hasDash -and -not $hasList)) { return $result }
    $tokens = $null; $errs = $null; $ast = $null
    try { $ast = [Management.Automation.Language.Parser]::ParseInput($Line, [ref]$tokens, [ref]$errs) } catch { }
    $dashes = if ($ast) { @($tokens | Where-Object { $_.Text -ceq '--' }).Count } else { 0 }
    if (-not $ast -or (-not $dashes -and -not $hasList)) { return $result }      # (the `--` is part of a string, or the line cannot be read: nothing known to be lost)
    $leaf = [IO.Path]::GetFileName("$ScriptPath")
    $cmds = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true))
    $byName = @($cmds | Where-Object { $e0 = @($_.CommandElements)[0]; $e0 -and $e0.Extent.Text.Trim('"', "'") -match ('(^|[\\/])' + [regex]::Escape($leaf) + '$') })
    $byCol = @($cmds | Where-Object { $_.Extent.StartColumnNumber -eq $Offset })
    $both = @($byName | Where-Object { $byCol -contains $_ })
    $byDash = @($cmds | Where-Object { @($_.CommandElements | Select-Object -Skip 1 | Where-Object { $_.Extent.Text -ceq '--' }).Count -gt 0 })      # (a call through a variable: the one command of the line that has a `--`)
    $c = if ($byCol.Count -eq 1) { $byCol[0] } elseif ($both.Count -eq 1) { $both[0] } elseif ($byName.Count -eq 1) { $byName[0] } elseif ($byDash.Count -eq 1) { $byDash[0] } else { $null }
    if (-not $c) { if ($dashes) { $result.Lost = $true }; return $result }
    $els = @($c.CommandElements | Select-Object -Skip 1)
    $first = -1; for ($k = 0; $k -lt $els.Count; $k++) { if ($els[$k].Extent.Text -ceq '--') { $first = $k; break } }
    if ($first -lt 0 -and -not $hasList) { return $result }      # (this call has no `--`: the one on the line belongs to another command)
    # a splatted variable is any number of arguments: the place of the `--` among them cannot be told (and which argument is a list: the lists then stay joined, as the fallback)
    $splat = [bool]@($els | Where-Object { $_ -is [Management.Automation.Language.VariableExpressionAst] -and $_.Splatted }).Count
    $dropped = if ($first -ge 0) { 1 } else { 0 }
    if ($splat -or $els.Count - $dropped -ne $flat.Count) { if ($first -ge 0) { $result.Lost = $true }; return $result }      # (an expression that is more than one argument: the places cannot be told)
    # An argument that is a list: written as a comma list on the line (`a,b`: the text the person typed, as a -File run gets it) it is joined with ","; a variable or an expression holding a list
    # (`$x`, `@()`, `$(...)`) is its items, one argument each (as a native command gets them), and an empty list is none.
    $out = New-Object Collections.Generic.List[string]; $i = 0
    for ($k = 0; $k -lt $els.Count; $k++) {
        if ($k -eq $first) { $out.Add('--'); continue }
        $a = $ArgList[$i]
        if ((& $isList $a) -and $els[$k] -isnot [Management.Automation.Language.ArrayLiteralAst]) { foreach ($item in $a) { $out.Add("$item") } }
        else { $out.Add($flat[$i]) }
        $i++
    }
    $result.Args = [string[]]$out.ToArray()
    $result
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
