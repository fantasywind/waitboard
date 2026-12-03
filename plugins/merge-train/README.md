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
| `train.mjs` | Integrator CLI: `status`, `run [--dry-run [--simulate N,M]] [--no-deploy] [--bisect]`, `drop <PR> --reason` |
| `lib.mjs` | Pure logic (config parsing, meta, ordering, ancestry, resume checks); copied together with `train.mjs` |
| `lib.test.mjs` | Unit tests: `node --test plugins/merge-train/` |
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
  "deploy": { "branch": "staging", "workflow": null, "healthcheckUrl": null, "timeoutMinutes": 45 }
}
```

The repo name comes from `gh repo view --json nameWithOwner`. The train PR body carries a `<!-- merge-train-meta ... -->` JSON block recording the members and base SHA, which other tools can parse.
