# merge-train

A Claude Code plugin that adds a **merge train** to a GitHub repo. Instead of every PR running its own CI and queueing for runners, members are stacked into one train PR, CI runs once, and when it is green an integrator squash-merges the members one by one (optionally pushing a deploy branch once).

Fits repos where CI capacity is limited and PRs spend most of their time queueing. Zero dependencies: Node >= 18, `git` and `gh`.

## Install

```
/plugin marketplace add fantasywind/waitboard
/plugin install merge-train@waitboard
```

Then, in the repo you want to adopt it in, run `/adopt-merge-train` (or ask Claude Code to set up a merge train). Run it again later to upgrade an existing install: it compares the files in your repo with the kit shipped in the plugin and updates them after you approve.

PRs from forks never board (their head is not content you control); only same-repo branches can.

Only the person adopting or upgrading needs the plugin. Adoption copies the integrator script into `tools/merge-train/` and the member protocol skill into `.claude/skills/merge-train/` of the target repo, so teammates and their agents participate without installing anything.

## What the adoption skill does

Checks prerequisites and whether CI queueing is really the bottleneck, asks you to confirm settings, copies the files (stamped with the kit version), writes `.github/merge-train.json`, changes the CI skip conditions, creates labels, and opens a PR. It always asks before creating labels, overwriting files, pushing, opening a PR, merging, labeling PRs or running `train.mjs run`.

## Kit contents (`skills/adopt-merge-train/kit/`)

| File | Purpose |
| --- | --- |
| `train.mjs` | Integrator CLI: `status`, `run [--dry-run [--simulate N,M]] [--no-deploy] [--bisect]`, `drop <PR> --reason "<reason>" [--files a,b]` |
| `lib.mjs` | Pure logic (config parsing, meta, ordering, ancestry, resume checks, drop marker, re-board decision); copied together with `train.mjs` |
| `assemble.mjs` | Builds the train work tree: merges members one by one and runs the assemble checks (git and Node only); copied together with `train.mjs` |
| `lib.test.mjs` | Unit tests: `node --test plugins/merge-train/skills/adopt-merge-train/kit/lib.test.mjs` |
| `assemble.test.mjs` | Integration test of `assemble.mjs` in a scratch git repo (no `gh`): `node --test plugins/merge-train/skills/adopt-merge-train/kit/assemble.test.mjs` |
| `member-skill.md` | Protocol skill for members and the integrator, installed as `.claude/skills/merge-train/SKILL.md` |
| `integrator-brief.md` | What the integrator does each tick |
| `ci-snippet.md` | Workflow conditions that skip member PRs and always run the train PR |
| `ADOPTING.md` | Manual adoption steps and when the train is not a fit |

## Configuration: `.github/merge-train.json`

`train.mjs` fails if the file is missing. Everything except `deploy` may be omitted and takes the defaults below; omitting `deploy` uses the default block, `null` disables deploying.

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

| Field | Default | Meaning |
| --- | --- | --- |
| `assembleChecks` | `[]` | Up to 20 commands (each 1-500 characters, one line) the integrator runs in its work tree after every member merged into the train branch. Empty: no checks, v0.2.x behaviour. |
| `assembleCheckTimeoutSeconds` | `60` | Timeout per command, integer 1-600. A timeout counts as a failure. |
| `maxDeferrals` | `3` | A member that passes the checks alone but not together is deferred to the next train; the Nth deferral in a row (same head) removes it instead. Integer 1-20. |
| `preBoardChecks` | `[]` | Up to 20 commands member agents run locally before adding the label (read by the member protocol; the integrator does not run them). |

### Assemble checks

After each member is merged into the train work tree, the commands run in order and stop at the first failure. On failure the work tree is reset to the state before that member and the checks run again on `base + member` alone:

- fails alone: the PR is at fault; it is removed with the first lines of the output in the comment (the usual drop flow).
- passes alone: it only fails in combination; it is **deferred**: no `failedLabel`, one explanatory comment, listed in the train PR body, and it keeps its label for the next train. The `maxDeferrals`-th deferral in a row for the same head removes it instead.
- if the checks already fail on `base` itself, nobody can be blamed: they are skipped for that train and the train PR body says so.

The checks see `MERGE_TRAIN_BASE` (the base commit SHA) in their environment. Exit code 0 means pass.

### Trust boundary

`assembleChecks` run on the integrator's machine, in its work tree, on a checkout that contains the members' code. Commands are taken from `.github/merge-train.json` and are exactly as trusted as the repo's CI configuration: whoever can merge to the base branch controls them. Member PRs from forks never board, so only people with write access to the repo can influence the tree the checks run against.

Decisions and limits:

- No shell. Each command string is validated (non-empty, at most 500 characters, no newline or control character), split into arguments (spaces separate words, quotes group, backslash escapes) and started with `spawn` and `shell: false`. Nothing is expanded, so a member's file name or commit message can never become shell syntax, and a config typo cannot chain commands. A check that needs pipes or `&&` belongs in a script file.
- Scrubbed environment: only `PATH`, `LANG`, `LC_*`, `TERM`, `TMPDIR` plus `CI=1`, `MERGE_TRAIN_BASE` and an empty scratch `HOME` are passed, so the checks do not see the integrator's `gh` token or cloud credentials.
- Timeout per command (SIGKILL), output captured and only the first lines are quoted in comments, with control characters and HTML comment delimiters stripped.
- Not a sandbox: a check is still a process of the integrator's user. Keep checks small, read-only scripts that live in the repo, review changes to them like CI changes, and do not point them at anything that publishes or deploys.

### Drop marker and re-board guard

Every comment the integrator writes when it removes a PR ends with one line:

```
<!-- merge-train-drop {"v":1,"sha":"<40-hex head SHA at drop time>","files":["path/a","path/b"]} -->
```

`files` is optional (conflict files and `drop --files` fill it; `<`, `>` and `&` are written as unicode escapes). When the PR carries the member label again, `run` reads the newest valid marker from comments authored by the integrator's own gh account (anyone else's comments are ignored; reason text is neutralized and the last marker line wins):

- same head SHA: removed again immediately, "no new commit".
- `files` present and the commits since touch none of them: boards as usual, with a reminder comment.
- otherwise: boards as usual.

The repo name comes from `gh repo view --json nameWithOwner`. The train PR body carries a `<!-- merge-train-meta ... -->` JSON block recording the members and base SHA, which other tools can parse.
