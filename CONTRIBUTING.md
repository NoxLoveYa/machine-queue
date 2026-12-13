# Contributing

> Outline: the details are filled in as the code arrives.

## Authorship

- Every commit uses a GitHub noreply address, never a real one. Set it for this clone only:
  `git config user.name "<your GitHub name>"` and `git config user.email "<id>+<your GitHub name>@users.noreply.github.com"`.
- The history scan of the leak check rejects any commit author or committer address that is not a noreply address.
- Commit messages describe the generic change. Use invented values (`builder`, `mini`, `app`, `alice`) in code, tests,
  docs and messages; never a real host name, account, path or address.

## The pre-push hook

Enable it once per clone:

```
git config core.hooksPath .githooks
```

`.githooks/pre-push` runs `node dev/leakcheck.mjs --history` and refuses the push when it finds an IP address, an e-mail
address, a home folder or a word of your private deny list, in the files or anywhere in the history.

Your private words go in an untracked `.leakcheck.local` at the repository root (one case-insensitive word or phrase per
line, `#` starts a comment). It is listed in `.gitignore`; never commit it. A hit prints the entry number, never the word.

## Tests

- **Everyone.** Run the suites plainly on a suitable machine:
  - `node --test` (the leak check; Node 22);
  - `powershell -NoProfile -File test\run.ps1` on Windows;
  - `bash test/run.sh` on macOS.

  No network and no admin rights are needed.
- **The maintainer** runs the suites through this repository's own queue (`bin\job.ps1 -- <command>`), so they land on
  the right worker instead of the machine in front of them.

## Before a pull request

`node --test` and `node dev/leakcheck.mjs --history` pass; `CHANGELOG.md` marks any change to the agent/runner protocol.
