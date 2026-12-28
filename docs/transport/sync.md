# Sync: refs, folders and submodules

How a worktree's code reaches a worker's folder and what the runner checks before the command starts. The code is `lib/remote-lib.ps1` (the sync commit, the refs), `lib/remote-main.ps1` (the push) and `remote/runner.{ps1,sh}` (the checkout). Index: [transport.md](../transport.md).

## Sync: the refs and the checked-out commit

A run tests exactly the code it was given. Every run pushes to refs of its own in `<root>/repo.git`: the worktree's sync commit to `refs/heads/wip-run/<run id>`, a submodule's to
`refs/heads/wipsub-run/<run id>/<key>` ([Submodules](#submodules)). The run id (not the worktree key, which may hold `..`) names them: it is unique per run, so a second run of the same
worktree, another machine's run or a retry never overwrites what a run that is pushed but not yet fetched is about to check out (before this, every run pushed `wip/<worktree key>` and
the first run could test the second one's tree). `wip-run/<id>` and `wipsub-run/<id>/<key>` are two folders of the ref tree, so no ref is a file and a folder at once, and the older
`wip/*` branches cannot clash with them. A ref is only a name, so two jobs that drew the same run id could still overwrite each other's: the job file's `commit` catches that
([A run id taken by another job](runner.md#a-run-id-taken-by-another-job)).

The job file carries the sync commit's sha. After `checkout -f --detach` the runner reads `HEAD` and compares: a different one (the ref was overwritten, or it is not this run's) ends the run as
infrastructure, `runner error: the checkout is at '<sha>', not at the commit this run was given ('<sha>'; ref <ref>)`, before the command starts; the queue moves the job on.

**Who deletes a run's refs.** The runner, once the checkout (submodules included) has read them, and again on every way out. A runner that was ended without its own cleanup (killed by pid:
a `finally` does not run; a crash) leaves them there, and they are deleted by whoever closes the run: the macOS runner's watcher (before it writes `exit`), the agent's `stop` and the
agent's `prepare` (when they close a run whose runner is gone). What is left after that (a run that never started) is deleted by the agent's `prune` (`Apply = 1`): `wip-run`, `wipsub-run` and
the older layout's `wip` and `wipsub` refs whose commit is more than 24 hours old, printed as `REFS|<n>|deleted` (`stale` without `Apply`; `mq job -Prune`
says `refs of dead runs: <n> deleted|stale`). The deletion is one `git update-ref --stdin` per kind, which is all or nothing, so: a `*.lock` file older than 1 hour under those refs
and `refs/mq-base`, and the repository's `packed-refs.lock` (every delete of a packed ref needs it; the runner's, the agent's `stop` and `prepare` and the prune all sweep it), go first (no live git holds a ref lock that long; a killed `update-ref` leaves one), a batch that fails is repeated as one `update-ref -d` per ref (each ended after 20 s,
the batch after 30 s, the first one ended stops the rest, also of the next deletions of the same agent call: `prepare` closing several dead runs behind a hook that never ends waits once; on Windows the deletions of one `prepare` share 30 s). The agent's `stop` and `prepare` write the run's `exit` first and delete its refs after it, so a hook that never ends holds nothing up. `<n>` is the number of refs a new listing no longer shows, not the number listed. A run waits at most 10 minutes for the worktree's folder, `slotLimit` for a slot (600 s; `MQ_REMOTE_SLOT_LIMIT` is capped at 12 h) and 10 minutes
for its per-run folder between its push and its fetch, so 24 hours cannot delete a ref a waiting run still wants. Test hook: `testHoldSync` / `JOB_TEST_HOLD_SYNC` keeps a run pushed and
started but not fetched until `<run folder>/sync-go` exists (60 s at most).

## Git LFS

A push sends LFS pointer files, not their content. So before anything is pushed or started, `lib/remote-lfs.ps1` puts the objects the sync commits name (the worktree's and each submodule's) into the store of
the machine's bare repository, `<root>/repo.git/lfs/objects/<aa>/<bb>/<oid>`; the checkout takes them from there. The machine needs git-lfs, and so does the controller.

- **A repository without LFS** (no `.gitattributes` in the commit says `filter=lfs`) costs one `git grep` and no call.
- **One call** asks the machine which objects it lacks (`remote/lfs.{ps1,sh}`; one per 1000 objects). Only those travel, as one tar stream into `tar -xf -` over the push's ssh program and options, into a
  folder of this sync's own under `repo.git/lfs/incoming/`. A second call moves a file into the store only when its SHA-256 is its name (a rename, so a parallel run sees it whole or not at all). Three tries;
  what arrived whole is not sent again. Each try is ended after the push's bound (300 s; `MQ_PUSH_LIMIT_SECONDS`) plus a second per MB.
- **Never pulled.** An object that neither the controller nor the machine has stops the command with exit 1 before anything starts: `git lfs pull`, then run again. Another machine is not tried. What the
  committed `.lfsconfig` leaves out (`lfs.fetchexclude`, `lfs.fetchinclude`) is not needed and stays a pointer file.
- **On the machine** (a job file with `lfs`, `JOB_LFS=1` on macOS), before each checkout, submodules included, the runner runs `git lfs install --local --skip-repo` in the folder (no pointer file is left
  in silence) and sets its `lfs.url` to `repo.git`, over any server a committed `.lfsconfig` names.
- **The push** sets `GIT_LFS_SKIP_PUSH=1`: git-lfs's own `pre-push` hook uploads nothing to the machine. Your other `pre-push` hooks run as before.
- **The store** is shared by every project of the build root and pruned by age ([clean.md](../clean.md#the-automatic-prune)).

## The negotiation refs

The run's refs are deleted, so `repo.git` would advertise nothing: the next push sends the whole history again and the next fetch into a folder with a detached `HEAD` receives it again
(measured on a 200-commit repository: a second push of 803 objects, 848 KiB, instead of 3 objects, 250 B; a worktree of 54 MB packed sends that per run and machine). Every worktree therefore keeps
one ref that no run checks out by name, set **after the checkout is verified** (`HEAD` = `commit`) and before the run's own refs are deleted:

| Where | Ref | Holds |
|---|---|---|
| `repo.git` | `refs/mq-base/<key>`, `<key>` = the first 8 bytes (16 hex) of the SHA-1 of the worktree key (the same function as a submodule's key) | the commit of the last verified checkout of the worktree |
| `repo.git`, a submodule | `refs/mq-base/<key>-<submodule key>` | the submodule's commit |
| the folder (and each submodule's folder) | `refs/mq/base` | the folder's `HEAD` |

`git push` sends only what the refs `repo.git` advertises lack, and `git fetch` offers the folder's refs as what it has, so a run that has run before transfers what changed
(the tests: the second push of two runs in a row packs under 10 objects, the second fetch is under 10 too; both systems, shared and per-run folders). The ref is a hint:
a lost or wrong one only makes a transfer larger, the `HEAD` check stays the guard of what runs. Details:

- The runner removes `refs/mq/base.lock` (folder) and `refs/mq-base/<key>.lock` (`repo.git`) when they are an hour old or more before it updates the refs (a killed `update-ref` left it, and the
  ref would stay frozen); a younger one stays. Each of the two `update-ref` calls triggers the repository's `reference-transaction` hook, so each is ended with what it started after 20 s
  (`log`: `updating the base refs did not end in 20 s`); the first one ended stops the run's other base updates, and the command starts.

- Two runs of one worktree at once write the same `mq-base` ref: the last one wins. The ref is the worktree's, not the folder's; each per-run folder has its own `refs/mq/base`, so the first run
  in a new `@n` folder receives the whole tree (once per folder).
- `repo.git` keeps the objects the refs name (a worktree's history); the agent's `prune` deletes a `mq-base` ref when its worktree has **no folder left** under `wt/` (a per-run folder
  `<key>@<n>` counts for `<key>`; so does the name of a lease or of a live lock: a leased run whose folder is not made yet keeps its base), after it has deleted the stale folders: `BASES|<n>|deleted` (`stale` without `Apply`; `mq job -Prune` says `push bases of worktrees with no folder left`).

## Folders: shared and per-run

`checkout` = `shared` (the default): the folder is `wt/<worktree key>`, the worktree's one build folder (its build output is kept between runs); a run takes `lock/<worktree key>` first, so
the runs of one worktree on one machine run one after the other (waiting longer than 10 minutes ends the run as infrastructure). `checkout` = `per-run` (the class entry's `Checkout`,
`mq remote -Checkout per-run`; [scheduler.md](../scheduler/cli.md#checkout)): the run takes a slot, then the lowest `n` whose lock `lock/<worktree key>@<n>` is free, and runs in
`wt/<worktree key>@<n>` (its own `.git`, its own owner marker `name=<folder name>`); two runs of one worktree run side by side. A run that ends frees its lock, so `n` is reused and the number of
folders is the most runs that ever ran together; a lock whose owner is gone (a killed runner) is taken over like any other lock. The folders are pruned like the shared ones (the lock of
`<worktree key>@<n>` is the folder's; a controller lease of the worktree covers its folders).

A per-run folder is a full checkout: it suits a class that builds nothing (scripts, text tests), not a class whose build output must survive between runs. **A reused folder starts clean:**
after the `HEAD` check the runner runs `git clean -ffdx -e .<prefix>-owner` in the folder (and in each submodule's), so what an earlier run left untracked or ignored is not in the tree this run
tests; a shared folder keeps its build output on purpose.

**Disk cost.** A per-run folder is a full checkout with a full `.git` of its own. A worktree has at most `MaxJobs + 8` of them per machine (the runner tries `n` up to that), and each is removed
when its worktree is gone (stale) or when the machine is over its `BudgetGb` (least recently used first), like any folder; until then they are kept. Size `BudgetGb` for the number of runs you
run side by side, not for one folder.

## Submodules

A worktree with submodules (a project that uses `machine-queue` as a submodule, or any other) arrives whole: the worker never fetches from a URL.

- **What is sent.** Every submodule that is initialised on the controller (its folder has a `.git`), nested ones to any depth, gets a sync commit of
  its own: its HEAD plus every uncommitted and untracked file, built in a temporary index like the parent's. The commit of a submodule becomes the
  gitlink in the temporary index of its parent, so the parent's sync commit names exactly the files that were on disk. Children are built first.
- **Where it goes.** The same bare repository as the parent, `<root>/repo.git`, one ref per submodule and run: `refs/heads/wipsub-run/<run id>/<key>` ([above](#sync-the-refs-and-the-checked-out-commit)), where `<key>`
  is the first 8 bytes (16 hex) of the SHA-1 of the submodule's path from the worktree's top (forward slashes; `libs/sub` is `2848795fc7d0df61`, pinned
  by the tests). The runner derives the same ref from the gitlinks of the tree it checked out. One `git push` per repository, the parent's last; a failed push
  of any of them is the same retry (three tries) and failure as the parent's alone. The job file lists them: `subs` (key → sha; `JOB_SUBS+=(key=sha)` on macOS).
- **What the runner does.** After `checkout -f --detach` of the parent it reads the gitlinks of the checked-out tree (`ls-files -s`, mode 160000). For each one
  whose ref in `repo.git` holds exactly the gitlink's commit, the submodule's folder becomes a repository of its own (`git init`, origin = `repo.git`,
  `core.autocrlf` as the parent's), `fetch` of that ref and `checkout -f --detach`, then the same for the gitlinks inside it. A later run rewrites only
  the files that differ, so the rest keep their modification times. `.gitmodules` and its URLs are never read, and every fetch runs with `--no-recurse-submodules` (git otherwise fetches a changed submodule from its URL): an unreachable URL changes nothing. A fetch
  or checkout that fails ends the run as infrastructure (exit 3), naming the submodule.
- **What the job lists, the runner checks.** A submodule listed in `subs` whose ref is missing or holds another commit than the listed one and the gitlink, or whose `HEAD` after the checkout
  is not the gitlink, ends the run as infrastructure (`runner error: submodule <path>: its ref holds '<sha>', the job was given '<sha>', the tree names '<sha>'; the run is not given what it was
  sent`): a ref is only a name, and one overwritten while the run waits would otherwise build the wrong submodule. A gitlink the job does not list keeps the rule below ("not synced"; a controller
  of before lists none).
- **Not initialised.** A gitlink whose folder has no `.git` on the controller is not sent. The sync says `submodule <path> has no checkout here`, and the
  folder stays empty on the worker (the runner logs `submodule <path> not synced`).
- **No commit.** An initialised submodule with no commit (an empty `git init`, or a broken repository) stops the sync with exit 1 and
  `submodule '<path>' has no commit ...`, before anything is written or sent.
- **Leak rules.** `ls-files --others --exclude-standard` runs in every submodule, so its own `.gitignore` applies. The built-in deny list, `SyncDenyPath`
  and `SyncMaxMb` apply to its untracked files; a glob matches the file's leaf, its path inside the submodule, or its path from the top
  (`libs/sub/vault/*`), and `-AllowUntracked` does the same. A refusal names the path from the top. Nothing is written for any repository when one refuses.
- **Cost.** The first run pushes each submodule's history; later runs push the new objects (each submodule has its negotiation refs, [above](#the-negotiation-refs)). `repo.git` grows by the submodules' objects like it does by the parent's.
