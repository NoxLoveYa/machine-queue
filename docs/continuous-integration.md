# Continuous integration

Planned, not built: no workflow file exists yet. After the first publication the repository gets one GitHub Actions
workflow that runs on push and pull request:

- `windows-latest`: `test\run.ps1` and the leak check;
- `macos-latest`: `test/run.sh` and the leak check.

Rules: no secrets, no self-hosted runners, nothing that reaches a private machine.
