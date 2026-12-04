---
name: waitboard
description: Wait for GitHub CI (a workflow run, a PR's checks, or the run a push just triggered) with `waitboard wait` instead of `gh run watch`, `gh pr checks --watch` or a sleep loop around `gh run view`. Use whenever you need to block until CI finishes, after a push, before merging, or when a hook says a command was rewritten to waitboard.
---

# Wait for CI with `waitboard wait`

Every `gh run watch` and every `until ... gh run view ...; sleep` loop spends the GitHub API quota that all sessions on this machine (and the account) share. WaitBoard already polls the same runs once for everyone. `waitboard wait` asks it, reading a local file, and costs no API calls.

```bash
waitboard wait 123456789                       # a run id; repo comes from `git remote get-url origin`
waitboard wait 123456789 --repo owner/name
waitboard wait https://github.com/owner/name/actions/runs/123456789
waitboard wait pr 42                           # all checks of the PR's current head; follows a new push
waitboard wait pr owner/name#42
waitboard wait --sha HEAD                      # the runs a push just triggered (waits for them to appear)
waitboard wait --sha HEAD --workflow CI
```

- Default `--timeout` is 60m (`90s`, `30m`, `2h`).
- It prints one short line at most every 2 minutes, then one line with the result, the failed job names and the URL.
- Exit code: 0 success, 1 failure, 2 usage error, 3 cancelled, 4 timeout. So `waitboard wait <id> && next-step` works.
- Run it in the background (or with a long tool timeout) and read the result; do not wrap it in a loop.
- If the WaitBoard app is not running it falls back to `gh api` at one request per 30 s and says so on stderr. Do not "help" by polling yourself.

## Merge train status

To know where a repo's merge train stands (who drives, which stage, how many PRs wait, whether the integrator stalled), use `waitboard train [--repo owner/name]` (add `--json` for scripts). It reads the app's local state file and makes no API calls; do not rebuild it from `gh pr list`.

## Do not

- `gh run watch`, `gh pr checks --watch`, `watch gh ...`, or `until gh run view ...; do sleep N; done`. The plugin's hook rewrites the first two when it can parse them; loops are only reported after the fact.
- Poll faster than 30 s with `gh` if you really have no alternative: use `gh run watch <id> --exit-status --interval 30`.

`waitboard hook-mode off|guide|wrap` sets what the hooks do (default wrap: rewrite and remind; guide: remind only; off: nothing).
