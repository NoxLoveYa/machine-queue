# The commands of the parity corpus: what `mq job -Plan <Flags> -- <Cmd>` and the placement decisions are recorded for. One entry = one section id in plan.txt and
# decisions.txt. Flags are `mq job` switches before `--`. A command is never run: it is only read. Keep an id when its command changes meaning; add new entries at the end of their group.
@{
    Commands = @(
        # ---- the cargo preset: build, release, test, portable ----
        @{ Id = 'build-pkg';          Flags = @(); Cmd = @('cargo', 'build', '-p', 'app-core') }
        @{ Id = 'build-b-alias';      Flags = @(); Cmd = @('cargo', 'b', '-p', 'app-cli') }
        @{ Id = 'check-workspace';    Flags = @(); Cmd = @('cargo', 'check', '--workspace') }
        @{ Id = 'clippy-deny';        Flags = @(); Cmd = @('cargo', 'clippy', '--workspace', '--all-targets', '--', '-D', 'warnings') }
        @{ Id = 'test-no-run';        Flags = @(); Cmd = @('cargo', 'test', '-p', 'app-core', '--no-run') }
        @{ Id = 'check-toolchain';    Flags = @(); Cmd = @('cargo', '+nightly-2026-01-01', 'check', '-p', 'app-cli') }
        @{ Id = 'xwin-check';         Flags = @(); Cmd = @('cargo', 'xwin', 'check', '-p', 'app-core', '--target', 'x86_64-pc-windows-msvc') }
        @{ Id = 'build-target-eq';    Flags = @(); Cmd = @('cargo.exe', 'build', '--target=x86_64-pc-windows-msvc') }
        @{ Id = 'doc-no-deps';        Flags = @(); Cmd = @('cargo', 'doc', '--no-deps') }
        @{ Id = 'release-build';      Flags = @(); Cmd = @('cargo', 'build', '--release', '-p', 'app-cli') }
        @{ Id = 'release-profile-eq'; Flags = @(); Cmd = @('cargo', 'b', '--profile=release', '-p', 'app-core') }
        @{ Id = 'release-test-norun'; Flags = @(); Cmd = @('cargo', 'test', '--release', '--no-run') }
        @{ Id = 'test-filter';        Flags = @(); Cmd = @('cargo', 'test', '-p', 'app-core', 'state::') }
        @{ Id = 'test-workspace';     Flags = @(); Cmd = @('cargo', 'test', '--workspace') }
        @{ Id = 'test-bare';          Flags = @(); Cmd = @('cargo', 'test') }
        @{ Id = 'test-integration';   Flags = @(); Cmd = @('cargo', 'test', '-p', 'app-cli', '--test', 'smoke') }
        @{ Id = 'portable-lib';       Flags = @(); Cmd = @('cargo', 'test', '-p', 'app-core', '--lib') }
        @{ Id = 'portable-unit';      Flags = @(); Cmd = @('cargo', 'test', '-p', 'app-core', '--lib', 'unit::') }
        @{ Id = 'portable-mixed';     Flags = @(); Cmd = @('cargo', 'test', '-p', 'app-core', '--lib', '--test', 'smoke') }
        @{ Id = 'test-after-dashes';  Flags = @(); Cmd = @('cargo', 'test', '-p', 'app-core', '--', '--lib') }
        @{ Id = 'test-explicit-path'; Flags = @(); Cmd = @('C:\tools\cargo.exe', 'test', '-p', 'app-core') }
        # ---- the project's Classify rules ----
        @{ Id = 'shell-test';         Flags = @(); Cmd = @('bash', 'test/run.sh') }
        @{ Id = 'script-test';        Flags = @(); Cmd = @('powershell', '-NoProfile', '-File', 'scripts\tests\config.test.ps1') }
        @{ Id = 'gate-check-all';     Flags = @(); Cmd = @('powershell', '-NoProfile', '-File', 'scripts\check-all.ps1') }
        @{ Id = 'gate-check-all-full'; Flags = @(); Cmd = @('powershell', '-NoProfile', '-File', 'scripts\check-all.ps1', '-Full') }
        @{ Id = 'window-position';    Flags = @(); Cmd = @('app-window', '--audit') }
        @{ Id = 'timing-position';    Flags = @(); Cmd = @('app-timing', '--run', '3') }
        @{ Id = 'stress-match';       Flags = @(); Cmd = @('python', 'tools/stress.py', '--rounds', '10') }
        @{ Id = 'position-in-arg';    Flags = @(); Cmd = @('echo', 'app-window', '--audit') }
        @{ Id = 'unknown-default';    Flags = @(); Cmd = @('make', 'all') }
        # ---- flags ----
        @{ Id = 'class-given';        Flags = @('-Class', 'build'); Cmd = @('make', 'all') }
        @{ Id = 'class-unknown';      Flags = @('-Class', 'no-such-class'); Cmd = @('make', 'all') }
        @{ Id = 'class-prepared';     Flags = @('-Class', 'prepared'); Cmd = @('powershell', '-NoProfile', '-File', 'scripts\prepared.ps1') }
        @{ Id = 'class-unix-only';    Flags = @('-Class', 'unix-only'); Cmd = @('bash', 'test/unix.sh') }
        @{ Id = 'class-desktop-only'; Flags = @('-Class', 'desktop-only'); Cmd = @('app-tool', '--local') }
        @{ Id = 'local-test';         Flags = @('-Local'); Cmd = @('cargo', 'test', '-p', 'app-core') }
        @{ Id = 'machine-mini';       Flags = @('-Machine', 'mini'); Cmd = @('cargo', 'build', '-p', 'app-core') }
        @{ Id = 'machine-builder-mini'; Flags = @('-Machine', 'builder,mini'); Cmd = @('cargo', 'test', '-p', 'app-core', '--lib') }
        @{ Id = 'machine-mini-gate';  Flags = @('-Machine', 'mini'); Cmd = @('powershell', '-NoProfile', '-File', 'scripts\check-all.ps1') }
    )
}
