# WaitBoard

**A macOS menu bar app that shows what you are waiting on: your Claude Code sessions, their CI checks, self-hosted runner queues and merge trains.**

[繁體中文](README.zh-TW.md)

When several Claude Code sessions each open pull requests, the waiting piles up: which PR is still queued for a runner, which CI run failed while you were elsewhere, which session should be told. WaitBoard puts that on one panel, in the same words GitHub Actions uses, and notifies you when something finishes or breaks.

<p align="center"><img src="docs/images/panel.png" width="400" alt="Menu bar panel"> <img src="docs/images/detail.png" width="520" alt="Pop-up with the checks, queue position and estimate"></p>
<p align="center"><img src="docs/images/runners.png" width="400" alt="Runner pop-up: Gantt chart of the last 12 hours by architecture and repo"></p>

- **Menu bar dots**: a fixed 12-slot grid, one dot per running or queued CI run, a red dot for a failure you have not seen yet.
- **CI checks**: for every PR your sessions work on, per-check status, queue position and an estimate of when it starts and ends, from your own history.
- **Merge train**: one status row per [merge train](#merge-train-plugin) repo, even when none of your PRs is on it: who drives, which stage (waiting, CI 6/9, merging, deploying), how many PRs wait, when it last released, and a warning when the integrator seems to have stopped. Below it, your own boarded and removed PRs with the reason a PR was removed.
- **Runners**: capacity per organization and architecture with a 24 hour usage line; resting on an organization opens a Gantt chart of the last 12 or 24 hours (jobs by repo on one lane per concurrent job, runner count over time, queue pressure, gaps when the app was closed), plus who is running and who is queued.
- **Related sessions**: every row names the Claude Code sessions behind it.
- **Notifications**: CI failed, CI finished, merge train integrator stalled, runner queue too long; quiet hours and pause.

macOS 13 or later. MIT licensed. English and Traditional Chinese, following the system language.

## Install

Pick one of the three.

### Homebrew (recommended; signed and notarized)

```bash
brew tap fantasywind/waitboard https://github.com/fantasywind/waitboard
brew trust fantasywind/waitboard     # recent Homebrew versions require trusting third-party taps
brew install --cask waitboard
```

The cask ships `waitboard-agent` too, so `waitboard daemon install` works right away.

Update with `brew upgrade`; the background agent keeps running across upgrades.

To uninstall, run `waitboard daemon uninstall` first, then `brew uninstall --cask waitboard`. Uninstalling the cask alone does not remove the LaunchAgent (`brew uninstall --zap` does).

If this Mac is part of a relay, its relay keys stay in the login Keychain (service `com.waitboard.relay.identity`) after `waitboard daemon uninstall`, which says so. To leave the relay properly, use Settings › Devices › Leave while the background service runs. `brew uninstall --zap --cask waitboard` also deletes those Keychain items (macOS may ask for the keychain password); after an uninstall without zap, `/Applications/WaitBoard.app/Contents/Resources/bin/waitboard-agent relay reset` removes them. Either way an owner device should revoke this Mac.

When the background agent runs the relay, it keeps this Mac's relay keys in its own login Keychain item (`com.waitboard.relay.identity`), readable without a prompt only by the agent itself. If another program asks for them, macOS shows its "allow access" dialog: deny it. A keychain that is locked or unavailable (an ssh session, for example) is reported as an error and the agent tries again later; a new identity is never written to a plain file. If the app's hand-over file (`relay-identity.json`, kept out of backups) is still there when the keychain is unavailable, the agent keeps the relay running on that file only until the keychain answers again: it checks every 30 seconds (less often after a move that keeps failing), restarts the relay on the keychain item and destroys the file.

If the background service is not running while it holds those keys, Settings › Devices says so and offers *Restart background service* (the same as `waitboard daemon restart`); WaitBoard itself never starts a second relay identity for this Mac, and leaving the relay removes every copy of the keys.

### Download

Get `WaitBoard-<version>.zip` from [Releases](https://github.com/fantasywind/waitboard/releases) and move WaitBoard.app to Applications.

### From source

```bash
git clone https://github.com/fantasywind/waitboard && cd waitboard
scripts/build-app.sh           # dist/WaitBoard.app (ad-hoc signed; needs Xcode Command Line Tools)
open dist/WaitBoard.app
```

An ad-hoc signature is a new code identity with every build. The relay keys of the background agent sit in Keychain items that only the program that created them may read without asking, so after each rebuild macOS no longer recognizes the new `waitboard-agent` as that program: a command you run in the foreground (`waitboard-agent relay reset`, `import-keychain`) gets the "allow access" dialog, and the background service, which never shows a dialog, finds that the items are not bound to it, reports "the relay keys were not made by WaitBoard's background service" on the Devices page, and asks again only every 10 minutes (this is a permanent failure, not a locked Keychain). Run `waitboard-agent relay reset` and set the relay up again. (The ACL comparison behind this is covered by tests against a fake only; an ad-hoc rebuild that is not recognized that way would show as an unavailable Keychain and be retried every 30 seconds, with the same remedy.) To keep one identity across rebuilds, sign with a stable certificate: `SIGN_IDENTITY="Apple Development: …" scripts/build-app.sh`. Released builds are not affected.

### Requirements

- macOS 13 or later.
- [`gh`](https://cli.github.com) installed and logged in (`gh auth login`). WaitBoard asks it for a token and keeps the token in memory only.
- Read access to the repos you watch is all CI needs. Organization admin access is optional: it only adds the exact runner list; without it WaitBoard estimates runner capacity from job history.
- Claude Code, for the session side. Without sessions, add repos by hand in Settings and WaitBoard still shows their CI and runners.

Open WaitBoard, allow notifications when macOS asks, and turn on **Settings → General → Open at login**.

## How it finds your repos

WaitBoard reads the session files Claude Code keeps in `~/.claude/jobs` and, for each session's working directory, the `origin` remote in `.git/config`. Every GitHub repo found that way is watched automatically; you can remove it, or add repos by hand. Then it asks GitHub for the checks of the PRs and branches those sessions work on, and for the Actions queue and runners of the watched repos.

Polling is adaptive: every 15 seconds while CI runs, every minute when idle (a repo with nothing running has its run list refreshed at most every 5 minutes, and unchanged answers are free 304s that do not count), and it stays under a self-imposed hourly API budget. CI checks, the merge train and session notifications need only read access to the repos. Only the runner list (`orgs/{org}/actions/runners`: how many runners there are and which are busy) needs organization admin access; without it the organization's row says so, still shows its queued jobs, and the runner count is estimated from the jobs WaitBoard has seen (marked as estimated).

## Merge train plugin

A merge train stacks many PRs into one train PR, runs CI once, and squash-merges the members one by one when it is green. It suits repos where PRs spend most of their time queueing for runners. WaitBoard shows trains in its own section; the train itself is a Claude Code plugin in this repo, [`plugins/merge-train`](plugins/merge-train/README.md).

In Claude Code:

```
/plugin marketplace add fantasywind/waitboard
/plugin install merge-train@waitboard
```

Then, in the repo you want to adopt it in, run `/adopt-merge-train`. It checks the prerequisites, copies the integrator script and the member protocol into the repo, writes `.github/merge-train.json`, adjusts your CI conditions, and opens a PR. It asks before it creates labels or pushes anything. Run it again later to upgrade.

### Train status

Every repo with `.github/merge-train.json` (or added by hand in Settings) gets a row at the top of the merge train section, looked at every minute while a train PR is open or PRs wait and every 5 minutes otherwise. The driver is the author of the open train PR, which is the integrator's GitHub account. The stages follow the integrator script: waiting to assemble, train CI running (`6/9`), train CI failed, merging (CI green, members squash-merged one by one), deploying (every member merged, the deploy branch is being pushed), just released. The last release is the newest commit of the deploy branch; a repo without a deploy branch shows the last merge (the latest closed train PR) instead.

The integrator counts as **stalled** when PRs wait, the train CI is not running, and nothing has moved for more than 20 minutes (the train PR, the newest train comment, the last release, the last check finishing, a waiting PR). A train whose CI is still running is never stalled, however long it takes; a green train that does not merge, a red one nobody judges and PRs nobody boards are. The row turns orange (`Integrator may have stopped · Last activity 32 min ago · Driver train-bot`) and you get one notification per stall, which follows quiet hours and pause. Turn it off or change the minutes in Settings › General › What to notify about.

A train repo WaitBoard cannot read shows a grey line, not an error. The status costs a few GitHub requests per repo and round (the open PR list, the train PR's checks, the newest comments, the deploy branch), all with ETags, so an unchanged answer is a free 304.

Agents can ask without the API: `waitboard train [--repo owner/name] [--json]` prints the same summary from the app's state file.

Only the person adopting needs the plugin. Teammates and their agents just work in the repo: the integrator script and the protocol skill live inside it. A repo with `.github/merge-train.json` shows up in WaitBoard's train list on its own.

## Let Claude sessions ask WaitBoard about CI

Every `gh run watch`, `gh pr checks --watch` and `until gh run view ...; sleep` loop spends the GitHub API quota that all your sessions (and every other tool on the same account) share; a dozen sessions waiting on CI can use up the hour. WaitBoard already polls the same runs once, so sessions can ask it instead. `waitboard wait` reads a local file and makes no API calls.

Install the command line tool (the cask links `waitboard` into your PATH; a build from source has it at `WaitBoard.app/Contents/Resources/bin/waitboard`) and the Claude Code plugin:

```
brew upgrade --cask waitboard
/plugin marketplace add fantasywind/waitboard
/plugin install waitboard@waitboard
```

```bash
waitboard wait 123456789                      # a run id; the repo comes from `git remote get-url origin`
waitboard wait https://github.com/owner/name/actions/runs/123456789
waitboard wait pr 42 --repo owner/name        # all checks of the PR's current head; follows a new push
waitboard wait --sha HEAD [--workflow CI]     # the runs a push triggered: waits for them to appear, then to finish
waitboard train [--repo owner/name]           # merge train status per repo (driver, stage, waiting, stalled); reads the state file, no API call
waitboard history --json [--range 24h]        # runs, waits, runners and trains over 1h, 24h, 7d or 30d; reads local history, no API call
```

- **Output**: one progress line at most every 2 minutes, then one line with the result, the failed job names and the URL.
- **Exit code**: `0` success, `1` failure, `2` usage error, `3` cancelled, `4` timeout (`--timeout`, default `60m`; `90s`, `30m`, `2h`).
- **How it works**: the command writes a request file to `~/Library/Application Support/WaitBoard/wait-requests/` and notifies the app. While the target is unfinished the app looks at just that run or PR every 30 seconds, between its normal polls (counted as `wait-target` in the usage log; with less than 10% of the quota left it follows the slowed main poll instead), until it finishes or the request expires, and writes `state.json` next to the requests after every poll: recent runs (running, and finished in the last 2 hours), the PRs being waited on, and the account's remaining quota. No token goes into either file. The command re-reads `state.json` every 5 seconds.
- **Without the app**: if WaitBoard is not running, or `state.json` has not been updated for 3 minutes (longer when the app itself is polling slower because quota is low), the command says why on stderr and polls with `gh api` itself: one request every 30 seconds at most, no more than `gh run watch --interval 30`.
- **The plugin**: a hook rewrites a plain `gh run watch <id> [--repo X] [--exit-status] [-i N]` (optionally followed by `2>&1 | tail -N`) and `gh pr checks <n> --watch` into `waitboard wait`. Loops that poll `gh run view|list` or `gh pr checks` are not touched; the hook only reminds the session afterwards. Anything the hook cannot parse with certainty is left alone, and without `waitboard` installed it does nothing. `waitboard hook-mode off|guide|wrap` sets it (default `wrap`: rewrite and remind; `guide`: remind only). The plugin's skill tells Claude to wait for CI with `waitboard wait`.
- **Usage log**: WaitBoard keeps its own request count for the last 2 hours in `history.sqlite`, so a restart does not reset it, and writes one line per whole hour to `~/Library/Logs/WaitBoard/usage.log`: its REST requests and GraphQL points of the hour that ended (with a `by=` breakdown per kind of request), and the account's remaining REST and GraphQL quota. If the account runs dry, that file tells you whether WaitBoard or something else spent it. When less than 40% of the quota is left, WaitBoard polls at most once a minute; under 10%, every 5 minutes.

```
2026-12-04T15:00:00+08:00 rest=212 graphql=96 account_rest=3120/5000 account_graphql=4890/5000
```

### Rerun, cancel and read a failure

These three call GitHub themselves, with your `gh` token (or `GH_TOKEN`):

```bash
waitboard rerun 123456789 --repo owner/name          # the failed jobs only (--failed, the default)
waitboard rerun 123456789 --repo owner/name --all    # every job
waitboard rerun 123456789 --repo owner/name --job 42 # one job
waitboard cancel 123456789 --repo owner/name
waitboard failure 123456789 --repo owner/name        # failed jobs, failed steps, the last 60 log lines
```

`--repo` may be left out inside a clone. `--json` prints JSON; `--dry-run` prints the API calls and makes none. `rerun` and `cancel` need write access to the repo and a token that may write Actions (fine-grained: Actions read and write; classic: `repo`); `failure` only needs to read.

After a `rerun` or `cancel`, the app or the background service (whichever polls) looks again within a few seconds; a `rerun` also marks that failure as seen, and it counts as new again if the run fails once more after the row recovered. In a relay where another device polls, the change shows at that device's next poll (up to 5 minutes for an idle repo).

The log excerpt ends at the last error GitHub marked, without colour codes and timestamps, and anything that looks like a secret is replaced by `[redacted]`. This is a best effort on top of GitHub's own masking: read it before you pass it on. At most 3 failed jobs are listed (`omittedJobs` counts the rest).

```json
{ "schemaVersion": 1, "ok": true, "action": "rerun", "repo": "acme/widget", "runId": 100, "mode": "failed", "jobId": null,
  "url": "https://github.com/acme/widget/actions/runs/100", "acknowledged": ["acme/widget#7:abc123"] }
```

`cancel` prints the same keys with `mode` and `jobId` null. `failure`:

```json
{ "schemaVersion": 1, "ok": true, "action": "failure", "repo": "acme/widget", "runId": 100, "workflow": "CI", "branch": "feat", "headSha": "abc123",
  "status": "completed", "conclusion": "failure", "attempt": 1, "url": "https://github.com/acme/widget/actions/runs/100", "omittedJobs": 0,
  "jobs": [ { "id": 200, "name": "test", "conclusion": "failure", "url": "https://github.com/acme/widget/actions/runs/100/job/200",
              "failedSteps": [ { "number": 2, "name": "unit tests", "conclusion": "failure" } ],
              "log": ["##[error]Process completed with exit code 1."], "logError": null } ] }
```

A refusal is `{ "schemaVersion": 1, "ok": false, "action": "rerun", "error": { "code": "...", "message": "...", "nextStep": "..." } }`, or `code: message` and the next step on stderr without `--json`. Exit code `0` done, `1` refused or failed, `2` usage.

| Code | Meaning |
|---|---|
| `usage` | wrong arguments, or the repo cannot be told |
| `not_logged_in` | no token GitHub accepts |
| `permission_denied` | the token or account may not do this (includes single sign-on not authorized) |
| `not_found` | no such run or job, the job is not of this run, or the token cannot see the repo |
| `already_running` | rerun of a run that has not finished |
| `not_running` | cancel of a run that has finished |
| `no_failed_jobs` | failed-only rerun of a successful run |
| `run_expired` | GitHub no longer reruns a run this old |
| `not_rerunnable` | GitHub refuses to rerun this run |
| `rate_limited` | quota used up |
| `offline` | GitHub cannot be reached |
| `api_error` | any other answer; the message has the status |

`logError` of a job in `failure` is one of `log_unavailable` (expired or gone), `permission_denied`, `rate_limited`, `offline`, `api_error`.

### JSON output

`status`, `runners`, `history` and `train` print JSON with `--json` for scripts and other front ends. They read local files only and make no API call. Keys listed here are added to what each command already printed; all data below is made up. They are written by whatever polls GitHub, so after an update restart WaitBoard and the background service (`waitboard daemon restart`); until then the new keys are empty or null.

`runners --json`: each group has `members` (`status` is `busy`, `idle` or `offline`; `job` is null for an idle runner, or when the job is in a repo that is not watched). Runners of an architecture with nothing online are listed in the organization's first group. `status --json` carries the same `runners`.

```json
{ "org": "acme", "arch": "x64", "busy": 1, "total": 2, "members": [
  { "name": "runner-1", "arch": "x64", "status": "busy", "busy": true,
    "job": { "repo": "acme/widget", "name": "build", "startedAt": "2026-01-05T08:00:00Z", "url": "https://github.com/acme/widget/actions/runs/100/job/200" } },
  { "name": "runner-2", "arch": "x64", "status": "idle", "busy": false, "job": null } ] }
```

`status --json`: each of `runs` has `queuePosition`, `estimatedStartAt`, `estimatedDoneAt` (null when the run is finished or the history has too little to go on; the start is estimated for queued jobs, the end for a running run) and `sessions`, the Claude Code sessions related to it. Each of `prs` has `title` (null when not known).

```json
{ "runs": [ { "id": 100, "queuePosition": 2, "estimatedStartAt": "2026-01-05T08:05:00Z", "estimatedDoneAt": null,
              "sessions": [ { "id": "a1b2c3d4", "name": "Widget work", "ended": false } ] } ],
  "prs": [ { "number": 7, "title": "Fix the widget" } ] }
```

`history --json`: times are seconds since 1970.

- `jobs`: the jobs on your own runners that finished inside the range, plus the queued and running ones, oldest queued first. At most 2000, the newest; `jobs_truncated` says some were left out.
- `capacity`: each change of the online runner count per organization and architecture, including the count at the start of the range and the first one after a gap.
- `gaps`: spans with no runner reading (nothing was polling).
- `days` (with `--range 7d` or `30d`): the last 30 local calendar days, today last, whatever the range. Each has `date`, `from`, `to`, `read` per organization (`full`, `partial` or `none`: a `none` day was not read, so it is not a quiet one) and `repos` with the finished runs on your own runners (`passed`, `failed`, `cancelled`, and for failures `failed_jobs`, at most five, plus `failed_jobs_more`). A run counts once, on the day its last job ended. It is not cut at 2000 jobs.
- `days_repos`: per repository, the median length of the successful runs of those days (`median_seconds`).
- `trains` (the latest 24 trips, whatever the range) also has `title`, `url`, `driver` (the account that opened the train), `reason`, `member_prs` and `removed_prs`.

```json
{ "jobs": [ { "id": 200, "repo": "acme/widget", "org": "acme", "class": "x64", "name": "build", "workflow": "CI", "branch": "feat", "runner": "runner-1",
              "queued_at": 1767600000, "started_at": 1767600030, "ended_at": null, "status": "running", "conclusion": null,
              "url": "https://github.com/acme/widget/actions/runs/100/job/200" } ],
  "jobs_truncated": false,
  "capacity": [ { "at": 1767600000, "org": "acme", "class": "x64", "online": 2 } ],
  "gaps": [ { "org": "acme", "from": 1767590000, "to": 1767593600 } ],
  "days": [ { "date": "2026-01-05", "from": 1767571200, "to": 1767657600, "read": { "acme": "full" },
              "repos": [ { "repo": "acme/widget", "passed": 12, "failed": 1, "cancelled": 0, "failed_jobs": [ "build" ], "failed_jobs_more": 0 } ] } ],
  "days_repos": [ { "repo": "acme/widget", "median_seconds": 210 } ],
  "trains": [ { "repo": "acme/widget", "number": 9, "driver": "train-bot", "outcome": "failed", "started_at": 1767590000, "ended_at": 1767591000,
                "reason": "CI failed", "member_prs": [ { "number": 7, "title": "Fix the widget", "author": "octocat", "url": "https://github.com/acme/widget/pull/7", "merged": false } ],
                "removed_prs": [ { "number": 7, "title": "Fix the widget", "url": "https://github.com/acme/widget/pull/7", "reason": "CI failed" } ] } ] }
```

`train --json`: a PR in `waitingPRs`, `removedPRs` or `members` that one of your sessions follows carries the latest train comment written by the integrator (a train PR author or a known integrator account) as `note` and `noteAt`. Both keys are absent otherwise.

```json
{ "number": 7, "title": "Fix the widget", "note": "🚂 Boarded merge train #9.", "noteAt": "2026-01-05T08:00:00Z" }
```

## Configuration

**Settings** (from the panel's footer) has three pages:

| Page | What it holds |
|---|---|
| General | Open at login; which notifications you get (CI failed, CI finished, merge train integrator stalled, runner queue too long) and for which CI (all, or only those you marked **Notify me when done**); quiet hours |
| GitHub | The account in use; watched repos; which runner organizations and architectures to query or show |
| Advanced | Refresh rates; merge train repos; how long history is kept, and clearing it |

Preferences are stored in the app's defaults (`io.github.fantasywind.waitboard`). The wording rules are in [`docs/ui-copy.md`](docs/ui-copy.md).

## Privacy

Everything stays on your Mac. WaitBoard reads local Claude Code session files and git remotes to find repos, and calls the GitHub API (`api.github.com`) with your `gh` token to read checks, queues and runners. It writes to GitHub only when you run `waitboard rerun` or `waitboard cancel`, never uploads anything, and has no telemetry or update check. The history it keeps to estimate queue and run times is a SQLite file at `~/Library/Application Support/WaitBoard/history.sqlite`, which you can clear in Settings. `waitboard wait` exchanges `state.json` and request files in the same folder, and the usage log is under `~/Library/Logs/WaitBoard`; none of them holds a token. Next to them, `board-summary.json` keeps what the JSON commands print, including session names, PR titles and train comments.

WaitBoard only calls the GitHub API; nothing else is sent anywhere.

## Development

```bash
swift test                          # logic tests (language pinned; both languages covered)
node --test plugins/merge-train/    # merge train kit tests
scripts/linux-test-remote.sh        # Linux tests on the home server over ssh (no local Docker; cold build, 4 cpus / 8 GB)
scripts/relay-e2e.sh                # relay end to end, the agent runs natively (needs dist/WaitBoard.app and relay/node_modules)
scripts/linux-test.sh               # Linux tests in local Docker: release checks only (as is `scripts/relay-e2e.sh --docker`)
scripts/build-app.sh                # dist/WaitBoard.app (ad-hoc signed; --universal for arm64 + x86_64)
dist/WaitBoard.app/Contents/MacOS/WaitBoard --snapshot /tmp/shots --demo -AppleLanguages '(en)'   # render the panels to PNG
```

- **Layout**:
  - `Sources/WaitBoardCore/`: pure logic (parsing, repo mapping, GitHub access, board building, notification planning)
  - `Sources/WaitBoard/`: AppKit panel, SwiftUI views, settings
  - `Resources/<lang>.lproj/`: strings; English source text is the key, `zh-Hant` translates it
  - `Resources/bin/waitboard`: the command line entry (runs the app executable with `--cli`)
  - `plugins/merge-train/`, `plugins/waitboard/` and `.claude-plugin/marketplace.json`: the Claude Code plugins and their marketplace
  - `VERSION`: the single source of the app version
  - `Casks/`: the Homebrew cask
- **Releases**: pushing a tag `vX.Y.Z` that matches `VERSION` builds a universal app, signs it with Developer ID, notarizes and staples it, publishes the zip and checksums, and bumps the cask. The required secrets are listed at the top of [`.github/workflows/release.yml`](.github/workflows/release.yml).

## License

MIT, see [LICENSE](LICENSE).
