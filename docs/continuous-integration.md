# Continuous integration

Planned, not built: no workflow file exists yet. After the first publication the repository gets one GitHub Actions
workflow, `.github/workflows/test.yml`, that runs on push and pull request.

| Runner | Steps |
|---|---|
| `windows-latest` | `powershell -NoProfile -File test\run.ps1`, `node --test`, `node dev/leakcheck.mjs --history` (full history checked out) |
| `macos-latest` | `bash test/run.sh`, `node --test` |

## Rules

- `permissions: contents: read`; every action pinned by commit SHA.
- No secrets, no self-hosted runners, nothing that reaches a private machine. A test that needs a real worker (the
  interactive case) prints `SKIP` there.
- The leak step uses the built-in patterns only: `.leakcheck.local` is never committed, so CI cannot read your private
  words. Run the full check before you push ([CONTRIBUTING.md](../CONTRIBUTING.md#the-leak-check)).

## When it is built

This page changes to describe the workflow as it is, and the README says so. It is done when the first run on `main` is
green and a branch with a seeded fake IP address fails the leak step.
