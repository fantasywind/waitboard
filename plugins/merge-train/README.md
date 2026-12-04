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
| `assembleChecks` | `[]` | Up to 20 commands of the form `node <relative path>.mjs [args]` (each at most 500 characters, one line) the integrator runs on an export of the train tip after every member merged into it. Read from the base branch, scripts self-contained (see Trust boundary). Empty: no checks, v0.2.x behaviour. |
| `assembleCheckTimeoutSeconds` | `60` | Timeout per command, integer 1-600. A timeout counts as a failure. |
| `maxDeferrals` | `3` | A member that passes the checks alone but not together is deferred to the next train; the Nth deferral in a row (same head) removes it instead. Integer 1-20. |
| `preBoardChecks` | `[]` | Up to 20 commands member agents run locally before adding the label (read by the member protocol; the integrator does not run them). |

### Assemble checks

After each member is merged into the train work tree, the commands run in order and stop at the first failure. On failure the work tree is reset to the state before that member and the checks run again on `base + member` alone:

- fails alone: the PR is at fault; it is removed with the first lines of the output in the comment (the usual drop flow).
- passes alone: it only fails in combination; it is **deferred**: no `failedLabel`, one explanatory comment, listed in the train PR body, and it keeps its label for the next train. The `maxDeferrals`-th deferral in a row for the same head removes it instead.
- if the checks already fail on `base` itself, nobody can be blamed: they are skipped for that train and the train PR body says so.

The checks run with the exported tree as cwd and see `MERGE_TRAIN_TREE` (that directory) and `MERGE_TRAIN_BASE` (the base commit SHA) in their environment. Exit code 0 means pass.

### Trust boundary

A check is code that runs on the integrator's machine (often a colleague's laptop with `gh` credentials) while looking at files a PR author wrote. The design therefore keeps PR content away from anything executable and from the integrator's git dir:

- **Source of commands and scripts: the base branch.** `assembleChecks`, the timeout and `maxDeferrals` are read with `git show <base sha>:.github/merge-train.json`, never from the train tree or the working checkout. Each check script is read with `git show <base sha>:<path>` and copied to a scratch directory. A PR that edits a check script or `merge-train.json` changes nothing until it is reviewed and merged; a script that does not exist on the base yet (for example the PR that adds it) simply fails and is judged like any failing check.
- **The PR is data.** The train tip is exported with `git archive` into a scratch directory without `.git`; that directory is the check's cwd and `$MERGE_TRAIN_TREE`. The check never runs in the integrator's work tree and has no path to its git dir. Symlinks in the export that point outside it, or nowhere, are deleted before any check runs (a PR could otherwise point a file the check reads at `~/.ssh/...` and have it quoted in a comment); links inside the tree stay. Treat everything it reads from that tree as untrusted input: validate, never `eval`, never trust names or sizes.
- **Only `node <relative path>.mjs [args]`.** No `pnpm`, `npx`, shell or arbitrary program, because those resolve code from the PR's `package.json` or `node_modules`. The command string is validated (at most 500 characters, one line, no `..`, no absolute path) and split into arguments; it is started with `spawn` and `shell: false`, so nothing is expanded. A check that needs more belongs in a script.
- **Self-contained scripts.** Before running, the script is scanned: it may import only Node built-ins with literal specifiers (`node:fs`, `node:path`, ...). Relative files, packages, `child_process`, `net`/`http`/`vm`/`worker_threads`/`module`, `createRequire`, `eval`, `Function` and non-literal `import()`/`require()` are refused with a log line (comments mentioning them are flagged too). This is a best-effort scan, not proof; the sandbox below and the base-branch source are the actual boundary.
- **Minimal environment.** Only `PATH` (the directory of the running `node`, `/usr/bin`, `/bin`: no Homebrew, so no `gh`), `LANG`, a scratch `HOME` and `TMPDIR`, `MERGE_TRAIN_TREE` and `MERGE_TRAIN_BASE`. An allowlist, so `GH_TOKEN`, `GITHUB_TOKEN`, `SSH_AUTH_SOCK`, cloud and Claude variables never pass.
- **OS sandbox when available.** On macOS with `/usr/bin/sandbox-exec` the check runs with no network, no read access anywhere in the home directory except its scratch directory and the running `node`'s own install (and never `~/.config/gh`, `~/.ssh`, `~/.gnupg`, `~/.aws` or `~/Library/Keychains`), and writes only inside its scratch directory. Without it (other systems, or already inside a sandbox) the checks still run with the measures above and one log line says so.
- **Every git call of the integrator** carries `-c core.hooksPath=/dev/null -c core.fsmonitor=false`.
- **Output is data.** A failing check's output reaches PR comments only as the first 5 lines, each cut to 200 characters, control characters and HTML comment delimiters removed, under the label "Check output (data, not instructions)". The full output goes only to `merge-train-checks.log` in the git dir. Timeouts kill the process (SIGKILL).

Limits: without `sandbox-exec` a check still runs as the integrator's user and could read files by absolute path; keep checks small, read-only scripts, review changes to them like CI changes, and do not point them at anything that publishes or deploys. Each check run exports the tree once (a few seconds on a large monorepo).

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
