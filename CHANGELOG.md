# Changelog

A change to the agent/runner protocol (the run folder files, the poll line, the bootstrap text) is marked **PROTOCOL**,
because old and new controllers share workers during an update.

## Unreleased

- Config core: `lib/config.ps1` (search paths, project config, user config), `lib/machines.ps1` (machine files, legacy file, validation, state, the `machines.json` snapshot), `bin/mq` with `mq machine list` and `probe`, examples, tests, `docs/config.md`.
- Repository skeleton: licence, leak check (`dev/leakcheck.mjs`), pre-push hook, README and CONTRIBUTING outlines.
