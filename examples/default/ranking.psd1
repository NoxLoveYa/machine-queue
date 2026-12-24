# The classes of the default project config (docs/scheduler/classes.md). `os:` entries fit any machine of that OS; `desktop` is this controller.
#   build   crosses cleanly (pure Rust, Go without cgo, JS bundles): macOS, then a Windows worker, then the controller
#   native  C/C++, CMake, node-gyp, cgo, installers: a Windows worker, then the controller
#   test    runs a Windows program: a Windows worker, then the controller
#   script  lint, type check, script and unit tests, builds nothing: a Windows worker, then macOS, then the controller
#   mac     macOS and iOS only: macOS
@{
    DefaultClass = 'test'
    # the package caches of a job stay inside the worker's build root
    Env     = @{
        npm_config_cache      = '{root}/cache/npm'
        PIP_CACHE_DIR         = '{root}/cache/pip'
        GOCACHE               = '{root}/cache/go-build'
        GOMODCACHE            = '{root}/cache/go-mod'
        UV_CACHE_DIR          = '{root}/cache/uv'
        BUN_INSTALL_CACHE_DIR = '{root}/cache/bun'
    }
    Needs   = @{
        build  = @{ MemGb = 6; Share = 0.5 }
        native = @{ MemGb = 6; Share = 0.5 }
        test   = @{ MemGb = 4; Share = 0.4 }
        script = @{ MemGb = 2; Share = 0.2 }
        mac    = @{ MemGb = 6; Share = 0.5 }
    }
    # Run, Sync and Cold are expected seconds: the lowest Run + Sync is preferred, and they set the time limit of a run
    Classes = @{
        build  = @{
            'os:macos'   = @{ Run = 60; Sync = 3; Cold = 600; Env = @{ GOOS = 'windows'; GOARCH = 'amd64'; CGO_ENABLED = '0' } }
            'os:windows' = @{ Run = 120; Sync = 3; Cold = 900 }
            desktop      = @{ Run = 120; Sync = 0; Cold = 900; Split = $true }
        }
        native = @{
            'os:windows' = @{ Run = 120; Sync = 3; Cold = 900 }
            desktop      = @{ Run = 120; Sync = 0; Cold = 900; Split = $true }
        }
        test   = @{
            'os:windows' = @{ Run = 120; Sync = 3; Cold = 900 }
            desktop      = @{ Run = 120; Sync = 0; Cold = 900; Split = $true }
        }
        script = @{
            'os:windows' = @{ Run = 30; Sync = 3; Cold = 600; Checkout = 'per-run' }
            'os:macos'   = @{ Run = 40; Sync = 3; Cold = 600; Checkout = 'per-run' }
            desktop      = @{ Run = 30; Sync = 0; Cold = 600; Split = $true }
        }
        mac    = @{
            'os:macos'   = @{ Run = 120; Sync = 3; Cold = 900 }
        }
    }
}
