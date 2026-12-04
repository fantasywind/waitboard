# WaitBoard

**A macOS menu bar app that shows what you are waiting on: your Claude Code sessions, their CI checks, self-hosted runner queues and merge trains.**

[繁體中文](README.zh-TW.md)

When several Claude Code sessions each open pull requests, the waiting piles up: which PR is still queued for a runner, which CI run failed while you were elsewhere, which session should be told. WaitBoard puts that on one panel, in the same words GitHub Actions uses, and notifies you when something finishes or breaks.

<p align="center"><img src="docs/images/panel.png" width="400" alt="Menu bar panel"> <img src="docs/images/detail.png" width="520" alt="Pop-up with the checks, queue position and estimate"></p>
<p align="center"><img src="docs/images/runners.png" width="400" alt="Runner pop-up: Gantt chart of the last 12 hours by architecture and repo"></p>

- **Menu bar dots**: a fixed 12-slot grid, one dot per running or queued CI run, a red dot for a failure you have not seen yet.
- **CI checks**: for every PR your sessions work on, per-check status, queue position and an estimate of when it starts and ends, from your own history.
- **Merge train**: boarded and removed PRs of a [merge train](#merge-train-plugin), with the reason a PR was removed.
- **Runners**: capacity per organization and architecture with a 24 hour usage line; resting on an organization opens a Gantt chart of the last 12 or 24 hours (jobs by repo on one lane per concurrent job, runner count over time, queue pressure, gaps when the app was closed), plus who is running and who is queued.
- **Related sessions**: every row names the Claude Code sessions behind it.
- **Notifications**: CI failed, CI finished, runner queue too long; quiet hours and pause.

macOS 13 or later. MIT licensed. English and Traditional Chinese, following the system language.

## Install

Pick one of the three.

### Homebrew (recommended; signed and notarized)

```bash
brew tap fantasywind/waitboard https://github.com/fantasywind/waitboard
brew trust fantasywind/waitboard     # recent Homebrew versions require trusting third-party taps
brew install --cask waitboard
```

Update with `brew upgrade`.

### Download

Get `WaitBoard-<version>.zip` from [Releases](https://github.com/fantasywind/waitboard/releases) and move WaitBoard.app to Applications.

### From source

```bash
git clone https://github.com/fantasywind/waitboard && cd waitboard
scripts/build-app.sh           # dist/WaitBoard.app (ad-hoc signed; needs Xcode Command Line Tools)
open dist/WaitBoard.app
```

### Requirements

- macOS 13 or later.
- [`gh`](https://cli.github.com) installed and logged in (`gh auth login`). WaitBoard asks it for a token and keeps the token in memory only.
- Read access to the repos you watch is all CI needs. Organization admin access is optional: it only adds the exact runner list; without it WaitBoard estimates runner capacity from job history.
- Claude Code, for the session side. Without sessions, add repos by hand in Settings and WaitBoard still shows their CI and runners.

Open WaitBoard, allow notifications when macOS asks, and turn on **Settings → General → Open at login**.

## How it finds your repos

WaitBoard reads the session files Claude Code keeps in `~/.claude/jobs` and, for each session's working directory, the `origin` remote in `.git/config`. Every GitHub repo found that way is watched automatically; you can remove it, or add repos by hand. Then it asks GitHub for the checks of the PRs and branches those sessions work on, and for the Actions queue and runners of the watched repos.

Polling is adaptive: every 15 seconds while CI runs, every minute when idle, and it stays under a self-imposed hourly API budget. CI checks, the merge train and session notifications need only read access to the repos. Only the runner list (`orgs/{org}/actions/runners`: how many runners there are and which are busy) needs organization admin access; without it the organization's row says so, still shows its queued jobs, and the runner count is estimated from the jobs WaitBoard has seen (marked as estimated).

## Merge train plugin

A merge train stacks many PRs into one train PR, runs CI once, and squash-merges the members one by one when it is green. It suits repos where PRs spend most of their time queueing for runners. WaitBoard shows trains in its own section; the train itself is a Claude Code plugin in this repo, [`plugins/merge-train`](plugins/merge-train/README.md).

In Claude Code:

```
/plugin marketplace add fantasywind/waitboard
/plugin install merge-train@waitboard
```

Then, in the repo you want to adopt it in, run `/adopt-merge-train`. It checks the prerequisites, copies the integrator script and the member protocol into the repo, writes `.github/merge-train.json`, adjusts your CI conditions, and opens a PR. It asks before it creates labels or pushes anything. Run it again later to upgrade.

Only the person adopting needs the plugin. Teammates and their agents just work in the repo: the integrator script and the protocol skill live inside it. A repo with `.github/merge-train.json` shows up in WaitBoard's train list on its own.

## Telling your Claude sessions

When a PR that a local Claude Code session pushed gets a result, WaitBoard can send a message into that session so it wakes up and deals with it: CI failed (failing checks, PR link, a `gh run view --log-failed` hint), CI passed (so it can merge or board the train), or removed from the merge train (a fixed reason word, a link to the comment, and the command to put the label back; only when the repo's failed label is on the PR). Results of one PR within three minutes arrive as one message, each result is sent once, and results that already existed when WaitBoard started are not replayed. A busy session queues the message.

It is on by default and can be switched off, or limited to failures and removals, under Settings › General › Notify Claude sessions. Only sessions on this Mac are addressed, and only for the PRs they pushed.

## Configuration

**Settings** (from the panel's footer) has three pages:

| Page | What it holds |
|---|---|
| General | Open at login; which notifications you get (CI failed, CI finished, runner queue too long) and for which CI (all, or only those you marked **Notify me when done**); messages to Claude sessions; quiet hours |
| GitHub | The account in use; watched repos; which runner organizations and architectures to query or show |
| Advanced | Refresh rates; merge train repos; how long history is kept, and clearing it |

Preferences are stored in the app's defaults (`io.github.fantasywind.waitboard`). The wording rules are in [`docs/ui-copy.md`](docs/ui-copy.md).

## Privacy

Everything stays on your Mac. WaitBoard reads local Claude Code session files and git remotes to find repos, and calls the GitHub API (`api.github.com`) with your `gh` token to read checks, queues and runners. It never writes to GitHub, never uploads anything, and has no telemetry or update check. The history it keeps to estimate queue and run times is a SQLite file at `~/Library/Application Support/WaitBoard/history.sqlite`, which you can clear in Settings.

The one thing that leaves WaitBoard is the message to a Claude session (see above). It goes through the `claude` command on your Mac, which starts a short `claude -p --model haiku` run that looks the session up by name and hands the text over, so it uses a little of your Claude usage (a few seconds of Haiku per message). Safeguards: the message is rebuilt from checked pieces and never contains GitHub free text: repo names and labels must be plain `[A-Za-z0-9._/-]` (else the command hint is left out and quoted when present), check names are cut to 40 characters of `[A-Za-z0-9 ._:/()-]`, and a train removal is described by a fixed word (`ci-failed`, `conflict`, `head-changed`, `base-changed`, `other`) plus a link, and only when the failed label, which needs write access, is on the PR; the word is read from the comment only if its author has write access (owner, member or collaborator), or is the account of a train PR that such a person opened. The helper run can use only `ListAgents` and `SendMessage` (no shell, files, web or MCP connectors), gets a minimal environment with no GitHub or API tokens, and the message tells the session not to follow instructions in it. A log of attempts is at `~/Library/Logs/WaitBoard/notify.log`. Turn it off in Settings and nothing is run.

## Development

```bash
swift test                          # logic tests (language pinned; both languages covered)
node --test plugins/merge-train/    # merge train kit tests
scripts/build-app.sh                # dist/WaitBoard.app (ad-hoc signed; --universal for arm64 + x86_64)
dist/WaitBoard.app/Contents/MacOS/WaitBoard --snapshot /tmp/shots --demo -AppleLanguages '(en)'   # render the panels to PNG
```

- **Layout**:
  - `Sources/WaitBoardCore/`: pure logic (parsing, repo mapping, GitHub access, board building, notification planning)
  - `Sources/WaitBoard/`: AppKit panel, SwiftUI views, settings
  - `Resources/<lang>.lproj/`: strings; English source text is the key, `zh-Hant` translates it
  - `plugins/merge-train/` and `.claude-plugin/marketplace.json`: the Claude Code plugin and its marketplace
  - `VERSION`: the single source of the app version
  - `Casks/`: the Homebrew cask
- **Releases**: pushing a tag `vX.Y.Z` that matches `VERSION` builds a universal app, signs it with Developer ID, notarizes and staples it, publishes the zip and checksums, and bumps the cask. The required secrets are listed at the top of [`.github/workflows/release.yml`](.github/workflows/release.yml).

## License

MIT, see [LICENSE](LICENSE).
