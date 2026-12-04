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
     "preBoardChecks": []
   }
   ```
   `assembleChecks` and `preBoardChecks` are optional; leave them empty and the train behaves exactly as v0.2.x.
   - `assembleChecks`: fast checks the integrator runs after merging each member into the train branch (for example `["node tools/merge-train-checks/migration-order.mjs"]`). A member that fails alone is dropped; one that only fails together with earlier members is deferred to the next train.
     Only `node <relative path>.mjs [args]` is allowed. The script must be self-contained (imports only Node built-ins), is read from the base branch (so it must be merged before it takes effect; a PR cannot change it), and runs on an exported copy of the train tree (cwd and `$MERGE_TRAIN_TREE`, no `.git`) with a minimal environment, a timeout and, on macOS, a sandbox without network or credential access. Treat the files it reads as untrusted input. Read "Trust boundary" in the plugin README before enabling it.
   - `preBoardChecks`: commands member agents run locally and must pass before adding the label (the member protocol tells them to). Same string rules, but they run in the member's own shell, so ordinary shell syntax is fine.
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
