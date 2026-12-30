# Changelog

## 0.11.0 — 2026-12-31

### Added

- `waitboard history --json` with `--range 7d` or `30d` also answers `days`: finished runs per repository for each of the last 30 local days, with the failed job names and whether the day was read, and `days_repos` with each repository's median run length. Unlike `jobs`, it is not cut at 2000.

## 0.10.2 — 2026-12-27

### Fixed

- Runner counts and their history no longer disappear when another device or agent polls GitHub without runner data; this device reads them itself, and old data says since when and why.
- `waitboard daemon status` no longer says the agent is not running while it follows another device.

## 0.10.1 — 2026-12-27

### Fixed

- The background service no longer ends when a program that asked it something hangs up before reading the answer.
- `waitboard ... | head` under a parent that ignores SIGPIPE no longer aborts; the command keeps its own exit status.

## 0.10.0 — 2026-12-27

### Added

- `waitboard rerun <run-id>`: run the failed jobs again (`--all` for every job, `--job <job-id>` for one).
- `waitboard cancel <run-id>`: stop a run that is going.
- `waitboard failure <run-id>`: the failed jobs, their failed steps and the end of their logs, with likely secrets redacted.
- All three take `--repo`, `--json` and `--dry-run` and answer with stable error codes (see README). `rerun` and `cancel` need a token that may write Actions.

### Fixed

- Text from GitHub is stripped of control characters before it is printed, and `failure` redacts any `Authorization` header value.
- Without a paired relay, `waitboard ack`, `watch add|remove` and `notify-session` did nothing while the background service was polling.

Restart WaitBoard and its background service after updating. Earlier releases are described on the GitHub releases page.
