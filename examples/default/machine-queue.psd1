# The default project config: every git repository without a machine-queue.psd1 of its own uses it (docs/config.md "Default project config").
# `mq init` copies this folder to ~/.machine-queue/default, where you edit it. The name of a project comes from its repository.
@{
    Ranking      = 'ranking.psd1'
    Presets      = @('cargo')
    CargoClasses = @{ build = 'build'; release = 'build'; test = 'test'; portable = 'script'; other = 'test' }
    # a cargo build on a macOS worker is a Windows build (cargo xwin)
    Cargo        = @{ Cross = @{ Tool = 'xwin'; Target = 'x86_64-pc-windows-msvc'; Classes = @('build') } }
    # the first rule that matches wins; -Class always wins over them. A command no rule names is `test` (ranking DefaultClass).
    Classify     = @(
        @{ Class = 'mac';    Match = '^(\S*[\\/])?(swift|xcodebuild|xcrun)(\.exe)?(\s|$)' }
        @{ Class = 'native'; Match = '^(\S*[\\/])?(cmake|msbuild|ninja|nmake|node-gyp|makensis|iscc|electron-builder|pyinstaller)(\.exe|\.cmd)?(\s|$)' }
        @{ Class = 'native'; Match = '^(\S*[\\/])?(npm|pnpm|yarn|bun|npx)(\.exe|\.cmd)? +((run|exec) +)?(dist|package|make|installer|rebuild|electron-builder|node-gyp)(\S*)?(\s|$)' }
        @{ Class = 'native'; Match = '^(\S*[\\/])?dotnet(\.exe)? +(build|publish|pack|msbuild)(\s|$)' }
        @{ Class = 'test';   Match = '^(\S*[\\/])?(go|dotnet)(\.exe)? +(test|run)(\s|$)' }
        @{ Class = 'test';   Match = '^(\S*[\\/])?ctest(\.exe)?(\s|$)' }
        @{ Class = 'build';  Match = '^(\S*[\\/])?go(\.exe)? +(build|install)(\s|$)' }
        @{ Class = 'build';  Match = '^(\S*[\\/])?(npm|pnpm|yarn|bun)(\.exe|\.cmd)? +(run +)?build(\S*)?(\s|$)' }
        @{ Class = 'build';  Match = '^(\S*[\\/])?(npx(\.cmd)? +)?(vite|webpack|rollup|esbuild|tsup|next|astro) +build(\s|$)' }
        @{ Class = 'build';  Match = '^(\S*[\\/])?(uv(\.exe)?|python3?(\.exe)? +-m) +build(\s|$)' }
        @{ Class = 'script'; Match = '^(\S*[\\/])?(go|gofmt|golangci-lint|dotnet|npm|pnpm|yarn|bun|npx|node|deno|tsc|eslint|prettier|jest|vitest|python3?|py|pytest|ruff|mypy|pyright|uv|pip3?)(\.exe|\.cmd)?(\s|$)' }
    )
}
