# The cargo preset (project config: Presets = @('cargo')). It knows cargo's command line: which subcommand a command runs, whether it only
# compiles, the class of a cargo command, the cross-compile rewrite for a worker, and the thread variables of a job. Defines functions only;
# lib/job-lib.ps1 dot-sources it and calls it when the project lists the preset. A project hook may call any function here
# (Get-CargoCall, Get-CargoSubcommand, Test-CargoCompileOnly, Test-TrustedProgram).
#
# Project config keys it reads (docs/scheduler.md "The cargo preset"):
#   CargoClasses = @{ build = 'my-build'; release = 'my-release'; test = 'my-test'; portable = 'my-portable'; other = 'my-test' }
#       the class name of each kind; a kind that is not listed is called cargo-<kind>
#   Cargo = @{ Portable = @{ 'my-crate' = @('lib', 'unit') }       test binaries that pass on every OS: `cargo test -p my-crate --lib` is `portable`
#              Cross = @{ Tool = 'xwin'; Target = 'x86_64-pc-windows-msvc'; Classes = @('my-build', 'my-release') } }
#       Cross: a Windows compile that runs on a macOS worker as `cargo <Tool> ... --target <Target>`; a Windows worker gets the plain command
# Defines Get-LeafName too. Windows PowerShell 5.1 and pwsh 7.

# The last part of a path or program name (Split-Path -Leaf throws on some command words, a whole `cargo test ...` string among them in Windows PowerShell 5.1).
function Get-LeafName([string]$s) { "$s" -replace '^.*[\\/]', '' }

# ---- trusted programs ----
# Is the program word $w (already known by its file name to be $kind: 'shell' = powershell/pwsh, 'cargo') the real program? A bare name is (PATH finds
# it); a path only in the folders that kind of program lives in: %SystemRoot%\System32\WindowsPowerShell\ and %ProgramFiles%\PowerShell\ (shell),
# %USERPROFILE%\.cargo\bin\ (cargo). The same file name in any other folder (`C:\temp\cargo.exe`, a relative `.\powershell.exe`) is a program of
# someone else. A project hook uses this to decide what it must wrap.
function Test-TrustedProgram([string]$w, [string]$kind) {
    $w = "$w".Trim('"', "'")
    if (-not $w) { return $false }
    if ($w -notmatch '[\\/]') { return $true }
    try {
        if ($w -match '^[A-Za-z]:(?![\\/])' -or $w -match '^[\\/](?![\\/])') { return $false }
        if (-not [IO.Path]::IsPathRooted($w)) { return $false }
        $full = [IO.Path]::GetFullPath($w)
        $dirs = switch ($kind) {
            'shell' { @((Join-Path "$env:SystemRoot" 'System32\WindowsPowerShell'), (Join-Path "$env:ProgramFiles" 'PowerShell')) }
            'cargo' { @((Join-Path "$env:USERPROFILE" '.cargo\bin')) }
            default { @() }
        }
        foreach ($d in @($dirs)) {
            if ($d -and $d -match '^[A-Za-z]:[\\/]' -and $full.StartsWith(([IO.Path]::GetFullPath($d).TrimEnd('\') + '\'), [StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
    } catch { }
    $false
}

# ---- cargo's command line ----
# The index of the first `cargo` word of a command, -1 when there is none.
function Get-CargoIndex([string[]]$cmd) {
    $cmd = @($cmd)
    for ($i = 0; $i -lt $cmd.Count; $i++) { if ((Get-LeafName $cmd[$i]) -match '^cargo(\.exe)?$') { return $i } }
    -1
}
# Cargo's global flags in front of its subcommand: `+toolchain`, --locked, --frozen, --offline, -q/--quiet, -v/--verbose, --color X, -Z X, --config X (and their `=` forms).
# Returns Globals (the words taken) and Rest (the words from the subcommand on).
function Split-CargoGlobals([string[]]$a) {
    $a = @($a); $g = @(); $i = 0
    while ($i -lt $a.Count) {
        $f = "$($a[$i])"
        if ($f -like '+*' -or $f -cmatch '^(--(locked|frozen|offline|quiet|verbose)|-q+|-v+|--(color|config)=.*|-Z.+)$') { $g += $f; $i++ }
        elseif ($f -cin '--color', '--config', '-Z' -and $i + 1 -lt $a.Count) { $g += $f, "$($a[$i + 1])"; $i += 2 }
        else { break }
    }
    [pscustomobject]@{ Globals = @($g); Rest = @($a | Select-Object -Skip $i) }
}
# The cargo call of a command: Index (the cargo word), Globals, Xwin (`cargo xwin ...`), Sub (the subcommand, '' for a bare `cargo`) and Flags (the words after it);
# $null when the command has no cargo word. The words after `cargo` count, so `cmd /c cargo test` and `cargo --locked test` both give Sub `test`.
function Get-CargoCall([string[]]$cmd) {
    $cmd = @($cmd); $ci = Get-CargoIndex $cmd
    if ($ci -lt 0) { return $null }
    $g = Split-CargoGlobals @($cmd | Select-Object -Skip ($ci + 1)); $rest = @($g.Rest); $globals = @($g.Globals); $xwin = $false
    if ($rest.Count -gt 0 -and $rest[0] -eq 'xwin') { $xwin = $true; $g2 = Split-CargoGlobals @($rest | Select-Object -Skip 1); $globals += @($g2.Globals); $rest = @($g2.Rest) }
    [pscustomobject]@{ Index = $ci; Globals = $globals; Xwin = $xwin; Sub = $(if ($rest.Count) { "$($rest[0])" } else { '' }); Flags = @($rest | Select-Object -Skip 1) }
}
# The subcommand of the first cargo call ('' for a bare `cargo`, $null when the command has no cargo word).
function Get-CargoSubcommand([string[]]$cmd) {
    $call = Get-CargoCall $cmd
    if ($call) { $call.Sub } else { $null }
}
# The names of the environment variables that are set (non-empty) in the environment the job runs with.
function Get-SetEnvNames { @([Environment]::GetEnvironmentVariables().GetEnumerator() | Where-Object { "$($_.Value)" -ne '' } | ForEach-Object { "$($_.Key)" }) }
# The variables with which cargo or rustc start a program of the caller's choice while only compiling: a compiler wrapper, a linker, a runner, flags (-C linker=..., -C link-arg, -Z ...).
$script:CargoProgramEnv = '^(RUSTC|RUSTDOC|RUSTC_WRAPPER|RUSTC_WORKSPACE_WRAPPER|RUSTFLAGS|RUSTDOCFLAGS|CARGO_ENCODED_RUSTFLAGS|CARGO_ENCODED_RUSTDOCFLAGS|CARGO_BUILD_(RUSTC|RUSTC_WRAPPER|RUSTC_WORKSPACE_WRAPPER|RUSTDOC|RUSTFLAGS|RUSTDOCFLAGS)|CARGO_TARGET_.+_(LINKER|RUNNER|RUSTFLAGS|RUSTDOCFLAGS))$'
# Do the words of the cargo call, the environment or a `.cargo\config.toml` let compiling start a program of the caller's choice?
#   - `--config` and `-Z` anywhere (before the subcommand or after it, after a `--` too): `--config build.rustc-wrapper=notepad`, -Zunstable-options;
#   - `cargo rustc ... -- <args>` passes args to rustc (`-C linker=notepad`);
#   - one of the variables of $script:CargoProgramEnv set;
#   - a config file (Test-CargoConfigRuns) of the current folder or above it, or of CARGO_HOME.
function Test-CargoRunsPrograms($call, $envNames = $null, [string]$cwd = '', [string]$cargoHome = '') {
    $words = @($call.Globals) + @($call.Flags)
    if (@($words | Where-Object { "$_" -match '^(--config($|=)|-Z)' }).Count) { return $true }
    if ($call.Sub -ceq 'rustc' -and @($call.Flags) -contains '--') { return $true }
    if ($null -eq $envNames) { $envNames = Get-SetEnvNames }
    if (@($envNames | Where-Object { "$_" -match $script:CargoProgramEnv }).Count) { return $true }
    if (-not $cwd) { try { $cwd = (Get-Location).ProviderPath } catch { return $true } }
    if (-not $cargoHome) { $cargoHome = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path "$env:USERPROFILE" '.cargo' } }
    $dirs = @(); $d = $cwd
    while ($d) { $dirs += (Join-Path $d '.cargo'); $p = Split-Path -Parent $d; if (-not $p -or $p -eq $d) { break }; $d = $p }
    $dirs += $cargoHome
    foreach ($dir in @($dirs | Select-Object -Unique)) { if (Test-CargoConfigRuns $dir) { return $true } }
    $false
}
# Does a cargo config folder (`<dir>` holding config.toml or config) set a compiler wrapper, a linker, a runner, a rustc or an include, or flags that name a linker or a -Z option?
# An unreadable file counts as yes. Plain flags (`-C target-feature=+crt-static`) do not.
function Test-CargoConfigRuns([string]$dir) {
    foreach ($n in 'config.toml', 'config') {
        $f = Join-Path $dir $n
        if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { continue }
        try { $t = [IO.File]::ReadAllText($f) } catch { return $true }
        if ($t -match '(?im)(^|[\s,{.])["'']?(rustc-wrapper|rustc-workspace-wrapper|linker|runner|rustc|rustdoc|include)["'']?\s*=') { return $true }
        foreach ($m in [regex]::Matches($t, '(?is)(rustflags|rustdocflags)["'']?\s*=\s*(\[[^\]]*\]|"[^"\r\n]*"|''[^''\r\n]*'')')) {
            if ($m.Groups[2].Value -match '(?i)linker|link-?args?|pre-link|runtool|(^|[\s"'',\[])-Z') { return $true }
        }
    }
    $false
}
# Does the cargo call only compile (build, check, clippy, doc, fmt, rustc; test or bench with --no-run before any `--`)? `cargo test -p x -- --no-run` passes `--no-run`
# to the test binary, so it runs.
function Test-CargoCompileOnly($call, $envNames = $null, [string]$cwd = '', [string]$cargoHome = '') {
    if (-not $call) { return $false }
    if (Test-CargoRunsPrograms $call $envNames $cwd $cargoHome) { return $false }
    $dash = [Array]::IndexOf(@($call.Flags), '--'); $before = if ($dash -ge 0) { @($call.Flags | Select-Object -First $dash) } else { @($call.Flags) }
    # The full names only: cargo's short aliases (b, c, d, t) may be redefined by a user alias (`CARGO_ALIAS_B=version`), a built-in name may not.
    if ($call.Sub -ceq 'doc') { return ($before -notcontains '--open') }     # --open starts a browser
    if ($call.Sub -cin 'build', 'check', 'clippy', 'rustc', 'fmt') { return $true }
    if ($call.Sub -cin 'test', 'bench') { return ($before -contains '--no-run') }
    $false
}

# ---- the class of a cargo command ----
# The class name of a kind: CargoClasses[kind], else cargo-<kind>.
function Get-CargoClassName([string]$kind, $CargoClasses) {
    if ($CargoClasses -is [hashtable] -and $CargoClasses.ContainsKey($kind) -and "$($CargoClasses[$kind])") { return "$($CargoClasses[$kind])" }
    "cargo-$kind"
}
# @{ Kind; Class; Reason } for a command that has a cargo word, $null for one that has none (the project's DefaultClass takes it).
# Kinds: build (compile only), release (a release-profile build or test --no-run), test (runs tests), portable (cargo fmt, or only the test binaries of
# Cargo.Portable), other (a bare `cargo` or a subcommand that is none of these).
function Get-CargoJobClass([string[]]$Command, $Cargo, $CargoClasses) {
    $cmd = @($Command | ForEach-Object { "$_" })
    $call = Get-CargoCall $cmd
    if (-not $call) { return $null }
    $res = { param($kind, $why) [pscustomobject]@{ Kind = $kind; Class = (Get-CargoClassName $kind $CargoClasses); Reason = $why } }
    if (-not $call.Sub) { return (& $res 'other' $(if ($call.Xwin) { 'bare cargo xwin' } else { 'bare cargo' })) }
    $sub = $call.Sub; $flags = @($call.Flags)
    $pkgs = New-Object Collections.ArrayList; $tests = New-Object Collections.ArrayList
    $lib = $false; $noRun = $false; $release = $false; $workspace = $false; $other = $false
    for ($i = 0; $i -lt $flags.Count; $i++) {
        $f = $flags[$i]
        if ($f -eq '--') { break }
        switch -Regex ($f) {
            '^(-p|--package)$' { $i++; [void]$pkgs.Add($flags[$i]) }
            '^--package=(.+)$' { [void]$pkgs.Add($Matches[1]) }
            '^-p(.+)$' { [void]$pkgs.Add($Matches[1]) }
            '^--test$' { $i++; [void]$tests.Add($flags[$i]) }
            '^--test=(.+)$' { [void]$tests.Add($Matches[1]) }
            '^--lib$' { $lib = $true }
            '^--no-run$' { $noRun = $true }
            '^--release$' { $release = $true }
            '^--profile$' { $i++; if ($flags[$i] -match 'release') { $release = $true } }
            '^--profile=(.*release.*)$' { $release = $true }
            '^--(workspace|all)$' { $workspace = $true }
            '^--(bin|bins|example|examples|bench|benches|doc|all-targets)(=.*)?$' { $other = $true }
        }
    }
    if ($sub -eq 'fmt') { return (& $res 'portable' 'cargo fmt needs no particular OS') }
    $compileOnly = $sub -in 'build', 'b', 'check', 'c', 'clippy', 'rustc', 'doc' -or ($sub -in 'test', 't', 'bench' -and $noRun)
    if ($compileOnly) {
        if ($release -and ($sub -in 'build', 'b', 'rustc' -or $sub -in 'test', 't', 'bench')) { return (& $res 'release' 'a release-profile build whose artifacts something may read') }
        return (& $res 'build' 'compile only (build, check, clippy, test --no-run)')
    }
    if ($sub -in 'test', 't') {
        $allow = if ($Cargo -is [hashtable] -and $Cargo.Portable -is [hashtable]) { $Cargo.Portable } else { $null }
        if ($pkgs.Count -eq 1 -and $allow -and $allow.ContainsKey($pkgs[0]) -and -not $workspace -and -not $other -and ($lib -or $tests.Count -gt 0)) {
            $names = @($allow[$pkgs[0]]); $want = @(); if ($lib) { $want += 'lib' }; $want += @($tests)
            if (@($want | Where-Object { $names -notcontains $_ }).Count -eq 0) { return (& $res 'portable' "only portable test binaries of $($pkgs[0])") }
        }
        return (& $res 'test' 'a test run')
    }
    & $res 'other' "cargo ${sub}: unknown, treated as a run"
}

# ---- the command on a worker ----
# Cargo.Cross (see the header): the command as worker $m needs it. A Windows worker runs plain cargo (no `<Tool>`, no `--target <Target>`); another OS runs a
# class of Cross.Classes through `cargo <Tool> ... --target <Target>`. Without Cross the command is left as it is.
function Convert-CargoCommand([string[]]$Command, $m, [string]$Class, $Cargo, $CargoClasses) {
    $cmd = @($Command | ForEach-Object { "$_" })
    $cross = if ($Cargo -is [hashtable] -and $Cargo.Cross -is [hashtable]) { $Cargo.Cross } else { $null }
    if (-not $cross -or -not "$($cross.Tool)" -or -not "$($cross.Target)") { return $cmd }
    $tool = "$($cross.Tool)"; $target = "$($cross.Target)"
    $ci = Get-CargoIndex $cmd
    if ($ci -lt 0) { return $cmd }
    $head = @($cmd | Select-Object -First ($ci + 1)); $rest = @($cmd | Select-Object -Skip ($ci + 1))
    $g = Split-CargoGlobals $rest; $tc = @($g.Globals); $rest = @($g.Rest)
    $hasTool = ($rest.Count -gt 0 -and $rest[0] -eq $tool)
    if ("$(Get-MachineProp $m 'Os')" -eq 'windows') {
        if ($hasTool) { $rest = @($rest | Select-Object -Skip 1) }
        $out = @(); for ($i = 0; $i -lt $rest.Count; $i++) {
            if ($rest[$i] -eq '--target' -and $rest[$i + 1] -eq $target) { $i++; continue }
            if ($rest[$i] -eq "--target=$target") { continue }
            $out += $rest[$i]
        }
        return @($head + $tc + $out)
    }
    $classes = if ($cross.ContainsKey('Classes')) { @($cross.Classes) } else { @((Get-CargoClassName 'build' $CargoClasses), (Get-CargoClassName 'release' $CargoClasses)) }
    if ($Class -notin $classes) { return $cmd }
    if (-not $hasTool) { $rest = @($tool) + $rest }
    $dash = [Array]::IndexOf($rest, '--')
    $before = if ($dash -ge 0) { @($rest | Select-Object -First $dash) } else { $rest }
    if (-not (@($before | Where-Object { $_ -eq '--target' -or $_ -like '--target=*' }).Count)) {
        $ins = @('--target', $target)
        $rest = if ($dash -ge 0) { @($before) + $ins + @($rest | Select-Object -Skip $dash) } else { @($rest) + $ins }
    }
    @($head + $tc + $rest)
}

# ---- the learning key of a cargo command (lib/job-needs.ps1, docs/needs.md) ----
# Returns @{ Exact (the words of the exact key); Family (the family key) } for the first cargo call of $Tokens (the command words, paths already in forward-slash
# form), $null when there is none. Exact: the words as given, minus what does not change what the job needs (--target-dir, --color, --message-format, -q/-v, -j/--jobs,
# --no-fail-fast; only in front of a `--`: after it they are the test binary's). It keeps the profile, --features, the target selectors and the filters.
# Family: `cargo [+toolchain] [xwin] <sub> [<word of a subcommand that is not built in>] <-p packages (sorted) | --workspace> [--exclude names (sorted)] <selectors>
# [--manifest-path <p>] [--target <t>] <profile>`: no features, no filters, nothing after a `--`. `-r` is `--release`. A subcommand that is not built in (nextest, xtask,
# miri ...) keeps the first word after it that is not a flag (`nextest run` is not `nextest list`). Names are sorted by ordinal comparison (`-p Foo` is not `-p foo`).
# Selectors, in this order: --lib --bins --bin <n> --test <n> --tests --doc --benches --bench <n> --examples --example <n> --all-targets --no-run (the names sorted).
$script:CargoBuiltIn = 'build', 'b', 'check', 'c', 'clean', 'doc', 'd', 'fetch', 'fix', 'run', 'r', 'rustc', 'rustdoc', 'test', 't', 'bench', 'update', 'init', 'install', 'new', 'search', 'publish',
    'uninstall', 'package', 'add', 'remove', 'rm', 'tree', 'metadata', 'generate-lockfile', 'locate-project', 'login', 'logout', 'owner', 'pkgid', 'report', 'vendor', 'verify-project',
    'yank', 'help', 'version', 'clippy', 'fmt'
function Get-CargoSortedNames($names) {
    $set = New-Object 'Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal)
    foreach ($n in @($names)) { [void]$set.Add("$n") }
    @($set)
}
function Get-CargoNeedKey([string[]]$Tokens) {
    $call = Get-CargoCall @($Tokens)
    if (-not $call) { return $null }
    $drop = {
        # $w: the words (before the `--`); returns the words kept (`-r` as `--release`)
        param([string[]]$w)
        $o = @(); $i = 0
        while ($i -lt $w.Count) {
            $f = $w[$i]
            if ($f -cin '--target-dir', '--color', '--message-format', '-j', '--jobs') { $i += 2; continue }
            if ($f -cmatch '^(--(target-dir|color|message-format|jobs)=.*|-j\d+|-q+|-v+|--quiet|--verbose|--no-fail-fast)$') { $i++; continue }
            if ($f -ceq '-r') { $o += '--release'; $i++; continue }
            $o += $f; $i++
        }
        , @($o)
    }
    $head = @($Tokens | Select-Object -First $call.Index) + @('cargo')
    $globals = & $drop @($call.Globals)
    $flags = @($call.Flags); $dash = [Array]::IndexOf($flags, '--')
    $before = if ($dash -ge 0) { @($flags | Select-Object -First $dash) } else { $flags }
    $after = if ($dash -ge 0) { @($flags | Select-Object -Skip $dash) } else { @() }
    $keptBefore = & $drop @($before)
    $exact = @($head) + @($globals) + $(if ($call.Xwin) { @('xwin') } else { @() }) + @($call.Sub) + @($keptBefore) + @($after)
    # the family: the selectors of the call, not its filters or features
    $pkgs = New-Object Collections.ArrayList; $bins = New-Object Collections.ArrayList; $tests = New-Object Collections.ArrayList; $benchN = New-Object Collections.ArrayList; $exN = New-Object Collections.ArrayList
    $excl = New-Object Collections.ArrayList; $manifest = ''; $target = ''
    $on = @{}; $profile = ''
    for ($i = 0; $i -lt $before.Count; $i++) {
        $f = $before[$i]
        switch -Regex -CaseSensitive ($f) {
            '^(-p|--package)$' { $i++; if ($i -lt $before.Count) { [void]$pkgs.Add($before[$i]) } }
            '^--package=(.+)$' { [void]$pkgs.Add($Matches[1]) }
            '^-p(.+)$' { [void]$pkgs.Add($Matches[1]) }
            '^--(workspace|all)$' { $on['--workspace'] = $true }
            '^--bin$' { $i++; if ($i -lt $before.Count) { [void]$bins.Add($before[$i]) } }
            '^--bin=(.+)$' { [void]$bins.Add($Matches[1]) }
            '^--test$' { $i++; if ($i -lt $before.Count) { [void]$tests.Add($before[$i]) } }
            '^--test=(.+)$' { [void]$tests.Add($Matches[1]) }
            '^--bench$' { $i++; if ($i -lt $before.Count) { [void]$benchN.Add($before[$i]) } }
            '^--bench=(.+)$' { [void]$benchN.Add($Matches[1]) }
            '^--example$' { $i++; if ($i -lt $before.Count) { [void]$exN.Add($before[$i]) } }
            '^--example=(.+)$' { [void]$exN.Add($Matches[1]) }
            '^--(lib|bins|tests|doc|benches|examples|all-targets|no-run)$' { $on[$f] = $true }
            '^--exclude$' { $i++; if ($i -lt $before.Count) { [void]$excl.Add($before[$i]) } }
            '^--exclude=(.+)$' { [void]$excl.Add($Matches[1]) }
            '^--manifest-path$' { $i++; if ($i -lt $before.Count) { $manifest = $before[$i] } }
            '^--manifest-path=(.+)$' { $manifest = $Matches[1] }
            '^--target$' { $i++; if ($i -lt $before.Count) { $target = $before[$i] } }
            '^--target=(.+)$' { $target = $Matches[1] }
            '^(--release|-r)$' { $profile = '--release' }
            '^--profile$' { $i++; if ($i -lt $before.Count) { $profile = "--profile $($before[$i])" } }
            '^--profile=(.+)$' { $profile = "--profile $($Matches[1])" }
        }
    }
    $fam = @('cargo') + @($globals) + $(if ($call.Xwin) { @('xwin') } else { @() }) + @($call.Sub)
    # a subcommand that is not built in (nextest, xtask, miri ...) keeps its own first word
    if ($call.Sub -and $call.Sub -cnotin $script:CargoBuiltIn) {
        $first = @($before | Where-Object { "$_" -and -not "$_".StartsWith('-') } | Select-Object -First 1)
        if ($first.Count) { $fam += $first[0] }
    }
    if ($on['--workspace']) { $fam += '--workspace' } else { foreach ($p in (Get-CargoSortedNames $pkgs)) { $fam += '-p', $p } }
    foreach ($n in (Get-CargoSortedNames $excl)) { $fam += '--exclude', $n }
    if ($on['--lib']) { $fam += '--lib' }
    if ($on['--bins']) { $fam += '--bins' }
    foreach ($n in (Get-CargoSortedNames $bins)) { $fam += '--bin', $n }
    foreach ($n in (Get-CargoSortedNames $tests)) { $fam += '--test', $n }
    foreach ($s in '--tests', '--doc', '--benches') { if ($on[$s]) { $fam += $s } }
    foreach ($n in (Get-CargoSortedNames $benchN)) { $fam += '--bench', $n }
    if ($on['--examples']) { $fam += '--examples' }
    foreach ($n in (Get-CargoSortedNames $exN)) { $fam += '--example', $n }
    foreach ($s in '--all-targets', '--no-run') { if ($on[$s]) { $fam += $s } }
    if ($manifest) { $fam += '--manifest-path', $manifest }
    if ($target) { $fam += '--target', $target }
    if ($profile) { $fam += $profile }
    @{ Exact = @($exact); Family = (($fam | Where-Object { "$_" }) -join ' ') }
}

# ---- the threads of a job ----
# The CARGO_BUILD_JOBS and RUST_TEST_THREADS of an attempt: the job's thread grant (0 = none: unknown capacity), at most the worker's own CargoBuildJobs /
# TestThreads when set. Strings; a variable with no value is left out.
function Get-CargoThreadEnv($need, $m) {
    $grant = if ($need -and (Get-NeedGrant $need) -gt 0) { Get-NeedGrant $need } else { 0 }
    $cap = { param($own) $o = "$own"; $n = 0; $set = [int]::TryParse($o, [ref]$n) -and $n -gt 0
        if ($grant -gt 0 -and $set) { "$([Math]::Min($grant, $n))" } elseif ($grant -gt 0) { "$grant" } elseif ($set) { "$n" } else { '' } }
    $out = [ordered]@{}
    $b = & $cap (Get-MachineProp $m 'CargoBuildJobs'); $t = & $cap (Get-MachineProp $m 'TestThreads')
    if ($b) { $out['CARGO_BUILD_JOBS'] = $b }
    if ($t) { $out['RUST_TEST_THREADS'] = $t }
    $out
}
