# Always On

A macOS menu bar app in one Swift file, `main.swift`. Build it with `./build.sh`. See [README.md](README.md).

## Branches and pushing

**A task is done only when its commits are on GitHub.** Several agents can share this checkout, and more than one Mac uses the repo.

1. **Start:** `git fetch origin && git merge --ff-only origin/main`. If it diverged: `git pull --rebase origin main`.
2. **Small change:** work in the shared checkout.
3. **Bigger or unfinished work:** use a worktree.
   - In a T3 thread: `t3_worktree_handoff` with `baseRef` `origin/main` and `startFromOrigin: true`, as the last call of the turn. Never run `git worktree add` by hand there.
   - Child agents that edit in parallel: `delegate_task` with `isolation: "worktree"`.
   - Outside T3: `git worktree add --no-track ../AlwaysOn-<topic> -b <branch> origin/main`.
4. **Commit** each finished piece once its checks pass. Stage only your own paths. In the shared checkout, no `git add -A`, `git stash`, `git reset`, `git checkout`, or `git switch`.
5. **Push** right after each commit, without asking.
   - `main`: `git push origin HEAD:main`. Never force-push it.
   - Another branch: `git push -u --force-with-lease --force-if-includes origin <branch>`. Start the subject of unfinished work with `WIP:`.
6. **Finish a branch:** rebase it on `origin/main`, run the checks, push it to `main`. Then remove the worktree and branch your task created, if they are clean.
7. **Before the final answer:** nothing of yours is uncommitted or unpushed. If a push failed, say so first.

**Releases:** a push to `main` that touches the app, `site/`, or a build script publishes a release. Put those changes on a branch, and push them to `main` only when the user wants a release.

These rules are for the maintainer's agents. Everyone else: work in a fork and open a pull request.

## Commits

- Imperative subject under 72 characters. No AI attribution lines.
