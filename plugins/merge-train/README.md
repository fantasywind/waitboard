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
| `train.mjs` | Integrator CLI: `status`, `run [--dry-run [--simulate N,M]] [--no-deploy] [--bisect]`, `drop <PR> --reason "<reason>" [--files a,b]`, `deploy-ack` (with `deploy.pipeline`) |
| `lib.mjs` | Pure logic (config parsing, meta, ordering, ancestry, resume checks, drop marker, re-board decision); copied together with `train.mjs` |
| `assemble.mjs` | Builds the train work tree: merges members one by one and runs the assemble checks (git and Node only); copied together with `train.mjs` |
| `lib.test.mjs` | Unit tests: `node --test plugins/merge-train/skills/adopt-merge-train/kit/lib.test.mjs` |
| `assemble.test.mjs` | Integration test of `assemble.mjs` in a scratch git repo (no `gh`): `node --test plugins/merge-train/skills/adopt-merge-train/kit/assemble.test.mjs` |
| `train.e2e.test.mjs` | End-to-end test of `train.mjs` against a fake `gh` and a local bare origin (never touches GitHub): `node --test plugins/merge-train/skills/adopt-merge-train/kit/train.e2e.test.mjs` |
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
  "deploy": { "branch": "staging", "workflow": null, "healthcheckUrl": null, "timeoutMinutes": 45, "pipeline": false },
  "assembleChecks": [],
  "assembleCheckTimeoutSeconds": 60,
  "maxDeferrals": 3,
  "preBoardChecks": [],
  "autoResolve": [],
  "watchdog": true,
  "greenIdleMinutes": 20,
  "redIdleMinutes": 30
}
```

| Field | Default | Meaning |
| --- | --- | --- |
| `assembleChecks` | `[]` | Up to 20 commands of the form `node <relative path>.mjs [args]` (each at most 500 characters, one line) the integrator runs on an export of the train tip after every member merged into it. Read from the base branch, scripts self-contained (see Trust boundary). Empty: no checks, v0.2.x behaviour. |
| `assembleCheckTimeoutSeconds` | `60` | Timeout per command, integer 1-600. A timeout counts as a failure. |
| `maxDeferrals` | `3` | A member that passes the checks alone but not together is deferred to the next train; the Nth deferral in a row (same head) removes it instead. Integer 1-20. |
| `autoResolve` | `[]` | Up to 20 rules `{"path" \| "glob", "strategy"}` naming files whose merge conflicts the integrator resolves instead of removing the member. Strategies: `union`, `union-sorted`, `lockfile-pnpm` (see Auto-resolve). Read from the base branch. Empty: conflicts remove the member as before. |
| `watchdog` | `true` | `false` turns off the idle warnings and the watchdog comments (landing a green train is unaffected). |
| `greenIdleMinutes` | `20` | `status` warns when the train has been green and not landed for this long; `run` also leaves a one-time comment on the train PR. Integer 1-1440. |
| `integratorIdentity` | `null` | `{"name": "...", "email": "..."}`: author and committer of every commit the integrator makes (train merges, auto-resolve merge commits pushed to member branches). Unset: the GitHub account `gh` is logged in as (`<login>` / `<id>+<login>@users.noreply.github.com`). The git config of the machine or repo is never used; with neither available the integrator refuses to assemble. |
| `redIdleMinutes` | `30` | `status` warns when the train CI has been red with no drop or bisect for this long. Integer 1-1440. |
| `deploy.pipeline` | `false` | Requires `deploy.workflow`. `true`: push the deploy branch after landing, close the train at once and track the deploy in the background (see Pipelined deploy). |
| `preBoardChecks` | `[]` | Up to 20 commands member agents run locally before adding the label (read by the member protocol; the integrator does not run them). |

### Assemble checks

After each member is merged into the train work tree, the commands run in order and stop at the first failure. On failure the work tree is reset to the state before that member and the checks run again on `base + member` alone:

- fails alone: the PR is at fault; it is removed with the first lines of the output in the comment (the usual drop flow).
- passes alone: it only fails in combination; it is **deferred**: no `failedLabel`, one explanatory comment, listed in the train PR body, and it keeps its label for the next train. The `maxDeferrals`-th deferral in a row for the same head removes it instead.
- if the checks already fail on `base` itself, nobody can be blamed: they are skipped for that train and the train PR body says so.

The checks run with the exported tree as cwd and see `MERGE_TRAIN_TREE` (that directory) and `MERGE_TRAIN_BASE` (the base commit SHA) in their environment. Exit code 0 means pass.

### Seats, same-tick rebuild and idle warnings

- **Seats are counted after assembly.** Every eligible member is a candidate; members that conflict, fail a check or are deferred do not use one of the `maxMembers` seats. The integrator stops when `maxMembers` have boarded or `maxMembers` x 3 were tried; the rest ride the next train.
- **No empty lane.** A tick that closes the train (voided because a member pushed or the base moved, the only member failed, or everything landed) assembles the next train in the same tick. After `drop`, run `run` again straight away.
- **Idle warnings.** `status` prints `⚠️ the train has been green for N min` (limit `greenIdleMinutes`) and `⚠️ the train CI has been red for N min` (limit `redIdleMinutes`). A green train is landed by `run` at once, with a one-time watchdog comment on the train PR.

### Auto-resolve (`autoResolve`)

Most conflicts that remove a member are in files that several PRs append to: a migration barrel, a lockfile, a ledger, notes. With `autoResolve` the integrator resolves them itself.

```json
"autoResolve": [
  { "path": "pnpm-lock.yaml", "strategy": "lockfile-pnpm" },
  { "path": "apps/api/src/database/registered-migrations.ts", "strategy": "union-sorted" },
  { "glob": ".claude/docs/**/*.md", "strategy": "union" },
  { "path": "DISPATCH-ISSUE-LEDGER.md", "strategy": "union" }
]
```

- `union` (optional `"dedupe": false`): with `dedupe: false` the added lines of both sides are concatenated in order and nothing is de-duplicated, like git's union driver: use it for markdown (`.claude/docs/**/*.md`) where blank lines and table rules would otherwise be eaten. Default `dedupe: true`: both sides only added lines; ours first, then the new lines of theirs (a line already there is not repeated, blank lines are kept), order preserved. **Only for files where every non-blank line is unique** (ledgers, lists of notes): the de-duplication would swallow repeated lines such as `}`. For ordered lists of identifiers (a barrel) use `union-sorted`.
- `union-sorted`: the same lines sorted inside each conflict block; the rest of the file is untouched. Optional `sortKey` (a short regular expression with a capture group, only on this strategy, for example `"(\\d{13})(?!\\d)"`) sorts by the number in the first capture instead of by text, stably; a line without a key (comment, blank line) stays attached to the entry above it, and a block where either side starts with such lines is refused. Use `(\\d{13})(?!\\d)` when class names may carry digits before the timestamp: it takes the last 13-digit run. Example for a migration barrel with entries like `  Name1794905979358, // note` and imports like `import { Name1794905979358 } from './migrations/1794905979358-x';`: `{"path": "apps/api/src/database/registered-migrations.ts", "strategy": "union-sorted", "sortKey": "(\\d{13})(?!\\d)"}`; let `assembleChecks` verify the order afterwards.
- `lockfile-pnpm`: take our lockfile, recompute it with `pnpm install --lockfile-only --ignore-scripts --ignore-pnpmfile`, verify with `pnpm install --frozen-lockfile --lockfile-only --ignore-scripts --ignore-pnpmfile`. `package.json` conflicts are never resolved, so both manifests have merged cleanly.
- Globs: `**` crosses directories (and may match none), `*` and `?` stay inside one segment.
- **All or nothing per member:** a member is resolved only when every conflicted file matches a rule and every conflict block is a pure addition (neither side changed an existing line). Otherwise it is removed as before, with the conflict files. The result must pass `assembleChecks`; if not, the usual broken or deferred handling applies.
- **Where the resolution goes** (GitHub squash-merges the member's own head, so a train-only resolution cannot land a PR):
  - clash with the **base**: the integrator pushes one plain merge commit to the member branch (base merged into the member, `chore(merge-train): auto-resolve <files> against <base>`, no rebase, no force, `--force-with-lease` on the verified head) before it opens the train, and records that commit as the member's head. The PR gets a comment: pull before you edit.
  - clash with an **earlier member of the same train** (most of the observed ones): resolved on the train branch only; a member branch never receives another member's changes at that point. When the member lands, the earlier members are in the base; if GitHub then reports the PR as conflicting and all conflicts are whitelisted, the integrator merges the base into the member branch and gives every whitelisted conflicted file **the content it has in the train's own merge commit for that member** (the base plus the members up to and including this one, as built and verified in the train; no new merge, no pnpm; the lines of later members are not included, so a later member that fails to land leaves nothing of itself in the base), re-runs the assemble checks (read from the train's base), pushes, waits for GitHub to show it mergeable and squash-merges with the new head. If that is not possible the train is voided and the next train removes the member as usual.
  - after the last member the base must equal the train tip exactly.
- A branch protection rule that requires status checks on the base is not affected by the pushed merge commits (the member label keeps PR CI skipped, as for any push to a member), but check that no required check expects to run on member PRs.

### Landing safety

Before the first and before every member merge (and again after the deploy gate wait) the integrator re-reads: the train PR is still open, the base only advanced by this train's own merges, and every member still has its head, base and member label and has no failed label. Anything else voids the train. `drop` and `deploy-ack` take the same lock as `run`; a scheduled `run` that finds the lock held exits 0 with one line. `--no-deploy` skips pushing the deploy branch but not the check that the previous deploy succeeded. PRs whose head branch is the base, the deploy branch or a `train/*` branch never board.

### Changelog 0.4.1 (security fixes)

- **Auto-resolve comment** on the PR names the resolved files and the base commit that was merged. `union` has an optional `dedupe: false`. `lockfile-pnpm` self-checks the recomputed lock (only the PR's own entries may change; tarball packages keep `integrity`). Member branches only ever receive the base (see Trust boundary).
- **Covered removed; members containing other PRs' commits are always sent back.** The subset-ancestry automation (`covered`: a PR whose head is an ancestor of another member rode with it and was closed after the merge) is gone, and the integrator never closes a PR it did not open. Instead, every open PR of this repo on the base (members and non-members; fork PRs are ignored) is checked: a member whose head contains **all** the unmerged commits of another open PR of this repo (that PR's head is an ancestor of the member's) is removed like a conflict (`train-failed`, a comment naming the carried PR numbers). The author removes those commits or waits until that PR lands and rebases. Two PRs that merely share history already in the base do not block each other; a member wholly inside another PR's head, or a PR that only partly overlaps the member (cut from its parent, or stacked on it before the integrator merged the base into it), is not removed (partial overlap is only logged). If git fails on a pair the member keeps its label and waits for a later train; an open PR whose head cannot be verified (pull ref stale, then its branch and the commit are tried) is skipped for that tick and logged, with a warning after six ticks in a row, and never stalls the train; with 2000 or more open PRs on the base no train is assembled. A `covered` entry left in a state file from 0.4.0 is ignored.
- **Explicit integrator git identity.** Every commit the integrator makes carries `GIT_AUTHOR_*` / `GIT_COMMITTER_*` from `integratorIdentity` or, when unset, from `gh api user` (noreply email), resolved once per tick; repo and global git config (including commit signing) no longer influence it. With neither, the integrator refuses to assemble.

### Changelog 0.4.0 (behaviour changes for existing configs)

- **Seats are filled after assembly** (on by default): a conflicting, broken or deferred member no longer leaves an empty seat; up to `maxMembers` x 3 members are tried.
- **Same-tick rebuild** (on by default): a tick that closes the train builds the next one immediately.
- **Watchdog** (on by default; `"watchdog": false` turns it off): `status` warns about a long-green or long-red train, and `run` leaves a one-time comment on the train PR.
- **Landing safety:** a member that loses its label or gets the failed label, or a train branch that no longer matches what the integrator pushed, voids the train; PRs whose head branch is the base, the deploy branch or `train/*` never board.
- Everything else (`autoResolve`, `deploy.pipeline`) is off until configured. `drop` and `deploy-ack` now need the lock; a held lock makes `run` exit 0 instead of failing.

### Pipelined deploy (`deploy.pipeline`)

Default (`false`): after landing, the integrator waits for the deploy workflow and the healthcheck, then closes the train (about 11 minutes per train).

With `true`: after the last member lands it pushes the deploy branch, writes a record (`merge-train-deploy.json` in the git dir), closes the train and, in the same tick, starts the next one. The deploy is tracked in the background by every `run`; its result is posted to the landed members as a second comment.

- Before the next train squash-merges anything, the previous deploy must have succeeded and its healthcheck passed (`healthcheckUrl`, up to 3 minutes after the run succeeded). If it is still running, `run` waits up to 10 minutes in that tick, then tries again next tick.
- If it failed, landing is blocked: `status` shows `⚠️ ... blocked`, the train PR gets one ⚠️ comment. It unblocks when the workflow is re-run to success (noticed on the next `run`) or after `deploy-ack`, which clears the record when a human handled it.
- The deploy branch is only pushed by the integrator after its own landing, and the next landing waits for the previous deploy, so deploys never overlap; the deploy workflow does not need a `concurrency` group for this.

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

**Auto-resolve widens what the integrator does with PR content**, so it is deliberately narrow:

- The whitelist is read from the base branch, never from the train tree or the PR.
- Union strategies only handle text conflict blocks that are pure additions; the files are read and written inside the integrator's work tree (symlinks and paths outside it are refused), and nothing is executed.
- **Which PRs a member may not carry.** The check against other open PRs only considers PRs from this repo (`isCrossRepository` false); fork PRs are ignored (logged), because anyone could open a fork PR whose head is a member's earlier commit and otherwise keep that member off the train. The limits: a member that contains a fork PR's commits is not caught by this check, and the check only guards against accidents: a member that cherry-picks another PR's commits gets past it, so review of the diff stays necessary.
- **Member branches only ever receive the base.** The only thing the integrator pushes to a member branch is a plain merge commit of the base branch into that member's own head (fast-forward, `--force-with-lease` on the recorded head). Never the content of another member, another PR's branch or the train branch: conflicts between members are resolved on the train branch only, and when a member lands the verified content of its own train commit is used.
- `lockfile-pnpm` self-checks. After pnpm recomputes the lock, it is accepted only if (a) it differs from the lock of the side that is not the PR (the base, or the train so far) only in entries the PR's own lock changed relative to the merge-base lock (the `importers`, `packages` and `snapshots` entries, or a whole other top-level section), and (b) read from the parsed `resolution` (flow or block form; the word `integrity` elsewhere in the entry does not count), refused when an input's tarball package had an `integrity` and the result lost it, when the result has a tarball package without `integrity` that is not, entry for entry, the one already on the other side (a tarball package without integrity may only be carried over unchanged from the base; one the PR adds or changes is left to a human), or when a `resolution` cannot be parsed. Entries are compared in a normal form (comments, blank lines, trailing whitespace and flow/block spelling of `resolution` ignored), so respelling an entry does not make it the PR's own change; a PR lockfile containing what pnpm never writes (comments, odd indentation, nested or unknown flow structures) is refused outright. Anything else, or an input that is not a pnpm lockfile v9, refuses the auto-resolve and the member is removed as before.
- `lockfile-pnpm` is the one strategy that runs a program on PR content, so it never runs in the integrator's work tree: the merged tree is exported (`git archive`, escaping symlinks removed, project `.npmrc` deleted) into a scratch directory and pnpm runs there with a scratch `HOME`/`TMPDIR`, a PATH of only node, the pnpm found once on the integrator's PATH and the system dirs, no user or global npm config, the public registry fixed to `https://registry.npmjs.org/`, `--ignore-scripts --ignore-pnpmfile --config.manage-package-manager-versions=false`, and (macOS) the same sandbox as the checks (no reads in the home directory except the scratch root, node and pnpm, never the credential directories, writes only in the scratch root; the network stays open because pnpm needs the registry). Only the resulting `pnpm-lock.yaml` is copied back, and only as a regular file. The lockfile path must be a regular file with no symlink in its path before and after taking our version. A member whose changes include `package.yaml` or `package.json5` (any case), `.npmrc`, `pnpm-workspace.yaml`, `.pnpmfile*`, `patches/`, or a different `packageManager` / `pnpm` field in the root `package.json` is never auto-resolved (removed as before). A member whose changed `package.json` adds or changes a dependency spec (dependencies, optional/peer/dev, `overrides`, `resolutions`, `pnpm.overrides`) that is not a strict semver range, a strict dist-tag (`^[a-z][a-z0-9._-]*$`, never an archive name such as `.tgz`), a well-formed `npm:` alias, `workspace:` followed by `*`, `^`, `~` or a range, or `catalog:` with an empty or plain name (`git+`, `http(s):`, `file:`, `link:`, `github:`, `user/repo`, paths) is never auto-resolved. The changed-file list is NUL-separated and matched case-insensitively with Unicode normalization; `.npmrc` and `.pnpmfile*` are removed from the export in any letter case and a differently-cased `pnpm-workspace.yaml` refuses the resolution. pnpm also gets `GIT_CONFIG_NOSYSTEM=1`, `GIT_CONFIG_GLOBAL=/dev/null` and `GIT_TERMINAL_PROMPT=0` (no credential helper), the sandbox may start only node, pnpm and `/usr/bin/env` (everything else is denied), cannot look up the keychain services, cannot read the integrator's real TMPDIR and may read only pnpm's own install directory (never HOME, an ancestor of it or a direct child of it, so `~/Library/pnpm` grants that directory, not `~/Library`), and without the OS sandbox (non-macOS) `lockfile-pnpm` is refused outright. Private registries therefore do not work with this strategy. Dependencies a PR names are still fetched metadata-only from the public registry, so keep it for repos whose authors you trust at that level.
- Pushes to member branches are fast-forward merge commits with `--force-with-lease=<branch>:<head recorded when the train was assembled>`, same-repo branches only. A refused lease means someone pushed meanwhile: it is never retried; at assembly the member is left out of this build (it keeps its label, gets a comment and rides the next train with its new head), at landing the train is voided and the member gets the same comment.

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
