---
name: adopt-merge-train
description: Adopt or upgrade a merge train in the current GitHub repo - check prerequisites, copy the integrator script and the member protocol skill, generate .github/merge-train.json, change CI skip conditions, create labels, open a PR. Use when the user asks to adopt, set up, install, or upgrade a merge train (merge queue alternative, stacking PRs so CI runs once), or when CI queues are long and many PRs wait.
---

# Adopt or upgrade the merge train

Run this in the **target repo**. The kit (scripts, protocol skill, docs) ships inside this skill at `${CLAUDE_SKILL_DIR}/kit` (called `<kit>` below); never ask the user for a path to it.
The kit version is the `version` in `${CLAUDE_PLUGIN_ROOT}/.claude-plugin/plugin.json` (called `<version>` below).
Communicate in the user's language. Follow the target repo's own commit conventions.

Files copied into the target repo (so teammates need no plugin; only the person adopting or upgrading needs it):

| Kit file | Target path | Version stamp line (first line after any frontmatter) |
| --- | --- | --- |
| `<kit>/train.mjs` | `tools/merge-train/train.mjs` | `// merge-train kit v<version>` (after the shebang line; the kit file already carries it, copy it verbatim) |
| `<kit>/lib.mjs` | `tools/merge-train/lib.mjs` | `// merge-train kit v<version>` |
| `<kit>/assemble.mjs` | `tools/merge-train/assemble.mjs` | `// merge-train kit v<version>` |
| `<kit>/member-skill.md` | `.claude/skills/merge-train/SKILL.md` | `<!-- merge-train kit v<version> -->` (right after the closing `---` of the frontmatter) |
| `<kit>/integrator-brief.md` | `.claude/skills/merge-train/integrator-brief.md` | `<!-- merge-train kit v<version> -->` (first line) |

Do not copy `lib.test.mjs`, `assemble.test.mjs` or `train.e2e.test.mjs`. Add the stamp only on the copy, never in the kit (`train.mjs` is the one exception: its stamp lives in the kit and is bumped with each release).

## Mode detection

If `tools/merge-train/train.mjs` or `.github/merge-train.json` already exists in the target repo, ask whether to **upgrade** (see "Upgrade mode" below). Otherwise follow "Adopt mode".

## Adopt mode

1. **Check prerequisites** (read-only, no need to ask)
   - `.github/workflows/` has GitHub Actions CI that triggers on PRs.
   - `gh auth status` is logged in, `gh repo view` works; `node --version` >= 18; `git` present.
   - Is the bottleneck real? Estimate queue and run time with `gh run list --workflow <ci> --limit 30 --json createdAt,startedAt,updatedAt` (queue = startedAt - createdAt). It is worth it when runners are few or queue time clearly exceeds run time. If not, show the numbers and recommend not adopting (see "When it is not a fit" in `<kit>/ADOPTING.md`).
   - Default branch name (`gh repo view --json defaultBranchRef`) and whether there is a deploy branch or deploy workflow.
2. **Ask the user to confirm the settings** (must ask): base, label names, `maxMembers`, whether to deploy (branch, workflow file name, healthcheckUrl). Offer recommended values; write only after they agree.
   Also ask about the two optional hooks (both may stay empty; empty means the same behaviour as v0.2.x):
   - `assembleChecks`: fast commands (seconds, not minutes) the integrator runs after merging each member into the train branch, to catch what only breaks in combination or what a PR broke on its own before the full CI runs (for example migration timestamp order, a frozen-file allowlist, a type check of the touched scope). Look for existing scripts or CI steps that are fast and read-only and propose them; each must be `node <relative path>.mjs [args]` with a self-contained script (Node built-ins only), which is read from the base branch and runs on an exported copy of the train tree; no pnpm, npx or shell. Tell the user to read "Trust boundary" in the plugin README, and that the script must be merged to the base branch before the setting does anything. Also ask for `assembleCheckTimeoutSeconds` (default 60) and `maxDeferrals` (default 3) only if the user wants non-default values.
   - `preBoardChecks`: commands member agents run locally before adding the label (often the same fast checks, plus whatever the repo's CI would catch that a quick local run can too). Ordinary shell syntax is fine here.
   - v0.4.0 options, all off by default (ask only if the user wants them; explain each in a sentence): `autoResolve` (files whose merge conflicts the integrator resolves itself: look at which files cause most drops, typically a migration barrel, the lockfile, append-only ledgers and notes; propose `path`/`glob` rules with a `union`, `union-sorted` or `lockfile-pnpm` strategy and tell the user it makes the integrator push merge commits to member branches and, for `lockfile-pnpm`, run pnpm; read "Trust boundary" in the plugin README), `greenIdleMinutes` / `redIdleMinutes` (idle warnings), and `deploy.pipeline` (push the deploy branch after landing and track the deploy in the background while the next train builds; only when `deploy` is set).
   Any check script that does not exist yet is a separate task for the repo's maintainers; do not invent one without being asked.
3. **Create a feature branch** (local, no need to ask), for example `chore/merge-train`.
4. **Copy the files** per the table above, with the version stamp. If a target path already exists, ask before overwriting.
5. **Generate `.github/merge-train.json`**: writing only non-default fields is fine, but the full form is easier to read. Include `assembleChecks` and `preBoardChecks` only when the user chose some (an empty array is also fine). If it already exists, ask first.
6. **Change CI** following `<kit>/ci-snippet.md`: add `types`, `if:` and concurrency to every PR-triggered workflow. List every workflow and job you will change and let the user review; do not miss jobs that occupy runners. Validate YAML with `actionlint` (if available) or `yq`.
7. **Offline verification**: `node --check tools/merge-train/train.mjs`; `node tools/merge-train/train.mjs status` (read-only GitHub API calls).
   **Never** run `run` (it writes to GitHub).
8. **Create labels** (must ask; this writes to the GitHub repo): state the label names and colors, and after approval run `gh label create <memberLabel> ...` and `gh label create <failedLabel> ...`; skip those that exist.
9. **Commit and open a PR** (must ask before pushing or opening a PR unless the user already authorized it in this session). Split commits by scope following the repo's conventions (CI workflow changes, scripts and config, skill docs). The PR description states why (queue numbers), which workflows changed, and the follow-up steps after merging.
10. **Hand off the follow-up steps to the user** (explain only, do not do them): after the PR merges, assign an integrator session, run `integrator-brief.md` on a schedule (for example `/loop 15m`), and trial with two small PRs first.

## Upgrade mode

1. Read the `<version>` stamp from each installed file (see the table). Missing stamp means "unknown (pre-stamp install)".
2. For each file, compare the installed copy with the kit file after removing the stamp line from the installed copy. Show the user a summary: per file, same / different, and the diff for the different ones. Read `.github/merge-train.json` and report any field missing from it that the new kit supports (compare with the defaults in the plugin README); do not change the config without asking.
   When upgrading from before v0.3.0 to v0.3.0 or later, `assemble.mjs` is a new file to copy, and the config has two new optional hooks, `assembleChecks` and `preBoardChecks`, plus `assembleCheckTimeoutSeconds` and `maxDeferrals`: explain them in two sentences, ask whether to set them (adopt step 2 wording), and leave them out if the user declines (behaviour then equals the old version). The installed `integrator-brief.md` and member skill changed too, so the integrator session and member agents must reread them.
   When upgrading from before v0.4.1 to v0.4.1 or later: `covered` is removed (the integrator no longer closes subset PRs; members containing other open PRs' commits are removed with a comment) and every commit the integrator makes now has an explicit identity (optional `integratorIdentity`, else the `gh` account's noreply address; the git config is never used). Mention both; no config change is needed.
   When upgrading from before v0.4.0 to v0.4.0 or later: the integrator now fills seats after assembly (members that conflict or fail a check no longer leave an empty seat) and assembles the next train in the same tick whenever it closes one; there are four new optional settings (`autoResolve`, `greenIdleMinutes`, `redIdleMinutes`, `deploy.pipeline`): offer them as in adopt step 2 and leave them out if declined (behaviour then only gains the seat filling and the same-tick rebuild). The installed `integrator-brief.md` and member skill changed again (member branches may receive an integrator merge commit: pull before editing).
3. If everything is identical except stamps, say so and stop (offer to refresh the stamps only).
4. Ask for approval before writing (must ask; list which files will be overwritten). Local edits the user made to installed files show up in the diff; point them out and let the user decide per file.
5. On approval: create a branch, overwrite the approved files with the new kit content plus the new stamp, run the offline verification (adopt step 7), re-check `ci-snippet.md` against the repo's workflows for new requirements (report only), then follow adopt steps 9-10 for commit and PR.

## Must ask the user first

- The settings in adopt step 2.
- Overwriting any file that exists in the target repo (including every file in upgrade mode).
- Creating labels (adopt step 8).
- Pushing or opening a PR (unless already authorized this session).
- Merging a PR, assigning an integrator, adding labels to any PR, or running `train.mjs run` (it merges and deploys).

## Never

- Never modify anything inside the kit or the plugin directory.
- Never merge the adoption PR for the user or start the integrator.
- Never disable or rewrite branch protection.
