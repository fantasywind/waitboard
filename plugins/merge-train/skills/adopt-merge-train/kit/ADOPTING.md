# Adopting the merge train

For engineers who know GitHub. Prerequisites: GitHub Actions, CI is a bottleneck because runners are few or queues are long, and all PRs target the same base branch.
(The `/adopt-merge-train` skill automates these steps; this file is the manual version.)

1. **Copy the files** (no edits needed)
   - `kit/train.mjs`, `kit/lib.mjs`, `kit/assemble.mjs` to `tools/merge-train/`
   - `kit/member-skill.md` to `.claude/skills/merge-train/SKILL.md`
   - `kit/integrator-brief.md` anywhere (for example `.claude/skills/merge-train/integrator-brief.md`); fill in the worktree paths
2. **Create `.github/merge-train.json`** (every field is optional; `deploy: null` means no deploy)
   ```json
   {
     "base": "main",
     "memberLabel": "merge-train",
     "failedLabel": "train-failed",
     "trainTitlePrefix": "train:",
     "trainBranchPrefix": "train/",
     "maxMembers": 8,
     "deploy": { "branch": "staging", "workflow": null, "healthcheckUrl": null, "timeoutMinutes": 45 },
     "assembleChecks": [],
     "assembleCheckTimeoutSeconds": 60,
     "maxDeferrals": 3,
     "preBoardChecks": [],
     "autoResolve": [],
     "watchdog": true,
     "greenIdleMinutes": 20,
     "redIdleMinutes": 30,
     "integratorIdentity": null
   }
   ```
   `assembleChecks`, `preBoardChecks`, `autoResolve`, `greenIdleMinutes`, `redIdleMinutes`, `integratorIdentity` and `deploy.pipeline` are optional; leave them out and the train behaves as before (an old config file keeps working unchanged).
   - `assembleChecks`: fast checks the integrator runs after merging each member into the train branch (for example `["node tools/merge-train-checks/migration-order.mjs"]`). A member that fails alone is dropped; one that only fails together with earlier members is deferred to the next train.
     Only `node <relative path>.mjs [args]` is allowed. The script must be self-contained (imports only Node built-ins), is read from the base branch (so it must be merged before it takes effect; a PR cannot change it), and runs on an exported copy of the train tree (cwd and `$MERGE_TRAIN_TREE`, no `.git`) with a minimal environment, a timeout and, on macOS, a sandbox without network or credential access. Treat the files it reads as untrusted input. Read "Trust boundary" in the plugin README before enabling it.
   - `preBoardChecks`: commands member agents run locally and must pass before adding the label (the member protocol tells them to). Same string rules, but they run in the member's own shell, so ordinary shell syntax is fine.
   - `autoResolve`: files whose merge conflicts the integrator resolves itself instead of removing the member (the usual suspects are append-only files: a migration barrel, a ledger, notes under `.claude/docs/`, the lockfile). Up to 20 rules, each `{"path": "<file>"}` or `{"glob": "<pattern>"}` plus a `strategy`:
     - `union` (optional `"dedupe": false` for markdown such as `.claude/docs/**/*.md`: concatenate both sides' added lines in order without de-duplication, like git's union driver, so blank lines and table rules survive): both sides only added lines; keep ours, then the new lines of theirs, in order. Only for files where every non-blank line is unique (ledgers, notes): repeated lines such as `}` would be de-duplicated. Use `union-sorted` for barrels.
     - `union-sorted` (optional `"sortKey": "(\\d{13})(?!\\d)"`: sort by that number, stably, instead of by text; comments stay attached to the entry above): the same set of lines, sorted inside each conflict block (everything else in the file is untouched); for barrels and registries kept in order.
     - `lockfile-pnpm` (path must be `pnpm-lock.yaml`; the recomputed lock is also self-checked: it may differ from the other side only in entries this PR's own lock changed, and tarball packages must keep `integrity`; otherwise the member is removed as before): take our lock, run `pnpm install --lockfile-only --ignore-scripts --ignore-pnpmfile` to recompute it in a sandboxed scratch export (scratch HOME, public registry, no project `.npmrc`; private registries do not work), then verify with `--frozen-lockfile`; only the lockfile is copied back. Refused (member removed as before) when the member touches `.npmrc`, `pnpm-workspace.yaml`, `.pnpmfile*`, `patches/` or the `packageManager`/`pnpm` fields of the root `package.json`, when a changed `package.json` adds a non-registry dependency (`git+`, `http(s):`, `file:`, `link:`, `github:`, `user/repo`, paths), or when the lockfile path involves a symlink. It also needs the OS sandbox (macOS); elsewhere it is refused. Only when no `package.json` conflicts.
     ```json
     "autoResolve": [
       { "path": "pnpm-lock.yaml", "strategy": "lockfile-pnpm" },
       { "path": "apps/api/src/database/registered-migrations.ts", "strategy": "union-sorted" },
       { "glob": ".claude/docs/**/*.md", "strategy": "union" },
       { "path": "DISPATCH-ISSUE-LEDGER.md", "strategy": "union" }
     ]
     ```
     A member is resolved only when **every** conflicted file is whitelisted and each conflict block is a pure addition (neither side changed an existing line); otherwise it is removed as before. `package.json` is never whitelistable. The result must pass `assembleChecks` (if any). Rules are read from the base branch, like `assembleChecks`: a PR cannot widen its own whitelist. Read "Trust boundary" in the plugin README (the integrator pushes merge commits to member branches, and `lockfile-pnpm` runs pnpm). The integrator's `gh` account must be allowed to push to member branches (same-repo branches only; fork PRs never board, so they are never pushed to). The pushes are plain merge commits: no rebase, no force.
   - `integratorIdentity` (default `null`): `{"name": "...", "email": "..."}` used as author and committer of every commit the integrator makes. Unset: derived from the GitHub account `gh` is logged in as (`<login>`, `<id>+<login>@users.noreply.github.com`). The git config of the machine is never used; with no identity the integrator refuses to assemble.
   - 0.4.1: `covered` removed; members containing other PRs' commits are always sent back (nothing is ever closed automatically).
   - `watchdog` (default `true`): `false` turns the idle warnings and comments off. `greenIdleMinutes` (default 20) / `redIdleMinutes` (default 30): `status` warns when the train has been green and not landed, or red with no drop or bisect, for that long; `run` leaves a one-time comment on the train PR.
   - `deploy.pipeline` (default `false`, requires `deploy.workflow`): push the deploy branch right after landing, close the train at once and let the next train build while the deploy runs. The next train may only land after the previous deploy succeeded (and its healthcheck passed); a failed deploy blocks landing until it is re-run to success or cleared with `node tools/merge-train/train.mjs deploy-ack`. Deploys never overlap (the next landing waits for the previous deploy), so the deploy workflow needs no `concurrency` group for this; if it has one with `cancel-in-progress`, nothing is ever cancelled by the train.
   Set `deploy.workflow` to the deploy workflow file name (for example `deploy.yml`) to track only that workflow; the healthcheck runs only when `healthcheckUrl` is set (it passes on a response of `OK`).
3. **Change the CI conditions**: follow `ci-snippet.md`; add `if:` to every job, add `labeled` / `unlabeled` to `on.pull_request.types`, and adjust concurrency.
4. **Create the labels**
   ```bash
   gh label create merge-train --color 0E8A16 --description "Rides the merge train"
   gh label create train-failed --color D93F0B --description "Dropped from the merge train"
   ```
   Names must match the config file.
5. **Check permissions**: the `gh` account the integrator uses must be able to push `train/*` branches, open and close PRs, squash-merge, and (with deploy) push the deploy branch; base branch protection must allow it to merge.
   The integrator trusts only train PRs opened by its own `gh` identity (`gh api user`), in the same repo, on a branch starting with `trainBranchPrefix`, and relies on a local state file (`.git/merge-train-state.json`). So log in as a user or PAT (a GitHub App installation token has no `/user`), and assemble and land trains from the same clone on the same machine.
6. **Assign the integrator**: create a dedicated worktree (`git worktree add ../<repo>-merge-train --detach origin/<base>`) and run the flow in `integrator-brief.md` on a schedule (for example `/loop 15m`) in that session. Assign only one integrator at a time.
7. **Trial run**: `node tools/merge-train/train.mjs run --dry-run --simulate <PR>,<PR>` to preview conflicts, then label two small PRs and run a real train.

## Emergency hotfix exception

Only when the user explicitly asks: skip the label and use the single-PR flow (own CI green, merge, deploy if any). A direct merge invalidates a train that is mid-run.

## When it is not a fit

- CI is already fast (a few minutes) and does not queue: the train only adds complexity.
- PRs depend on each other heavily or are often stacked (base is not the configured base): stacked PRs cannot board.
- Files conflict often and members drag each other down: a red train needs a human to attribute it, which may cost more than the CI saved.
- No steady integrator (person or session) can run it on a schedule: nobody running means nobody merging.
- Each PR needs its own green CI as audit evidence (compliance).
