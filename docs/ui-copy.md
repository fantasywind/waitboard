# UI copy table / 介面用字表

WaitBoard follows GitHub Actions: what is running, what is queued, what failed. Few words, little colour. One concept, one word, everywhere (panel, pop-ups, settings, notifications). Every string is an English key in the code (`L("…")`), translated in `Resources/zh-Hant.lproj/Localizable.strings`; the vocabulary constants live in `Sources/WaitBoardCore/Copy.swift`. English is the source and the fallback; Traditional Chinese follows the system language.

WaitBoard 沿用 GitHub Actions 的語彙：什麼在跑、什麼在排隊、什麼失敗。用字少、顏色少，同一個概念在面板、浮窗、設定與通知裡只用同一個詞。程式裡每個字串都以英文為 key（`L("…")`），繁體中文在 `Resources/zh-Hant.lproj/Localizable.strings`。

## Vocabulary / 詞彙

| English | 繁體中文 |
| --- | --- |
| CI checks | CI 檢查 |
| Merge train | 合併列車 |
| Runners | Runner |
| Queued / Running / Passed / Failed / Cancelled | 排隊 / 執行中 / 通過 / 失敗 / 已取消 |
| Removed / Boarded (merge train) | 已移出 / 已上車 |
| Busy / Idle / Offline (runner) | 忙碌 / 閒置 / 離線 |
| Not a watched repo | 未監看的 repo |
| Related sessions | 相關 session |
| Open PR / Open run / Notify me when done | 開啟 PR / 開啟 run / 完成時通知我 |

## Rules / 規則

- Section titles are nouns (`CI checks`, `Merge train`, `Runners`). No counts next to them.
- A row has three things: title (`repo · branch` or `repo · #PR`) with the time on the right, one status line `status · detail` joined with ` · `, and a bar. Anything longer goes in the pop-up.
- Separator is ` · `. Ellipsis is the single character `…`. Chinese text puts a half-width space between CJK and Latin text or digits (`3 個`, `#130`) and uses full-width parentheses（）.
- Times on the right of a row share one format (`Fmt.duration`: `8 sec`, `35 min`, `5 hr`, `3 d` / `8 秒`, `35 分`, `5 小時`, `3 天`). Settings spell units out (`min` / `分鐘`).
- Every row ends with `›` and has a pop-up. Resting the pointer on a row opens the pop-up; clicking the row opens its GitHub page (CI: the run, falling back to the PR or commit; merge train: the PR; runner: the organization's runner settings).
- Related sessions appear only in pop-ups (`Related sessions: A, B, 1 more` / `相關 session：A、B、另 1 個`), never on a row.

## CI status words / CI 狀態

| Where | Format | English | 繁體中文 |
| --- | --- | --- | --- |
| Row, running | `Running · done/total` | Running · 1/4 | 執行中 · 1/4 |
| Row, queued | `Queued · #N in queue` (position only when known) | Queued · #3 in queue | 排隊 · 第 3 位 |
| Row, failed | `Failed · first failed check` (`and others (N)` when several) | Failed · gate/e2e and others (2) | 失敗 · gate/e2e 等 2 項 |
| Row, stale data | status + `data as of HH:mm` | Running · 1/4 · data as of 22:31 | 執行中 · 1/4 · 22:31 的資料 |
| Pop-up | full status with estimates | Queued · 1/5 passed · #5 in queue · starts in about 40 min | 排隊 · 1/5 通過 · 第 5 位 · 約 40 分後開始 |
| Queued check time | `queued 51 min` | queued 51 min | 排隊 51 分 |

## Merge train / 合併列車

The section has two kinds of rows. The status rows come first, one per merge train repo (`.github/merge-train.json` or added by hand), whether or not one of your PRs rides it. Below them are the rows of your own PRs.

### Train status row / 列車狀態列

Row: `list.bullet.indent` icon, repo name, status line (up to two lines) `driver driving · stage · N waiting · N removed · Last release HH:mm`, `›`. Pop-up: repo and driver, the status line, `Train PR`, `Members` (merged ones marked), `Waiting PRs`, `Removed PRs`, release time and last activity, `Open train PR`. Click opens the train PR (or the repo's pull requests).

| Stage | English | 繁體中文 |
| --- | --- | --- |
| No one waiting | Idle | 閒置 |
| Waiting, no train PR | Waiting to assemble | 等待組車 |
| Train CI running | Train #120 · CI 6/9 | 列車 #120 · 跑 CI 6/9 |
| Train CI red, integrator to judge | Train #120 · CI failed | 列車 #120 · CI 失敗 |
| CI green, members being squash-merged | Train #120 · merging 1/3 | 列車 #120 · 合併中 1/3 |
| Every member merged, deploy branch being pushed | Train #120 · deploying | 列車 #120 · 發版中 |
| Released within 15 min, nobody waiting | Just released | 剛發版 |
| Repo cannot be read (grey, not an error) | Can't read this repo's merge train (no access) | 無法讀取這個 repo 的合併列車（沒有權限） |

- Driver is the author of the open train PR (the integrator's GitHub account); without one, the author of the latest train comment or of the last closed train. `train-bot driving` / `train-bot 開車中` only while a train PR is open.
- `Last release HH:mm` is the newest commit of the deploy branch; a repo without one says `Last merge` / `上次合併` (the latest closed train PR). Another day reads `12/3 14:20`.
- Stalled (orange icon and text): people wait, the stage is not `CI running`, and the last activity (train PR update, newest train comment, last release, last check finishing, newest update of a waiting PR) is older than the setting (default 20 min). The line reads `Integrator may have stopped · Last activity 32 min ago · Driver train-bot` / `整合器可能停了 · 最後活動 32 分鐘前 · 司機 train-bot`.

### Your PR row / 你的 PR 列

Row: `repo · #PR`, time since the latest train comment on the right, status `state · detail`.

| State | English | 繁體中文 |
| --- | --- | --- |
| Moved out | Removed · Conflicts with #130 #131 | 已移出 · 與 #130 #131 衝突 |
| Boarded | Boarded · Train #120 · CI Running 3/5 passed | 已上車 · 列車 #120 · CI 執行中 3/5 通過 |

The section header shows the repo (`acme/widget`) on the right. Train comments are summarised from either wording (the English the kit emits, or the older Chinese one), shown in the system language.

## Runners / Runner

- One row per organization: `server.rack` icon, organization name, `›`. No text summary.
- Under it one capacity bar per architecture with a fixed-width label (`x64`, `ARM64`, `Other` / `其他`): one cell per runner online right now (the count grows and shrinks with the runners), busy = secondary, idle = pale. A single architecture still shows its bar.
- Below the bars, a greyscale usage line without text: the last 24 hours in 15 minute steps, each as tall as the share of available runners that were busy. A step with no runner reading (the app was closed) is a faint full-height bar.
- An organization whose runner list GitHub refuses (HTTP 403: listing runners needs organization admin access) has no banner. Its row carries `No runner list access` / `無 runner 清單權限` in small tertiary grey (never orange or red), and its pop-up starts with one tertiary grey line: `Listing this organization's runners needs organization admin access; CI checks and queued jobs are not affected.` / `列出這個組織的 runner 需要組織管理權限；CI 檢查與排隊中的 job 不受影響。` CI checks, the merge train and session notifications need only read access to the repo.
- Without a runner list the capacity is estimated from the jobs in `job_samples` and the running ones: in each window of one hour, the larger of the distinct runner names that held a job and the most jobs running at once; GitHub-hosted runners (`GitHub Actions N`) are left out and a window with no job has no capacity. The row's capacity bar then has dashed pale cells with `estimated` / `推估` after it (tooltip explains the rule), the usage line is computed against the estimate, the Gantt staircase is fainter with a dashed edge, and the legend line reads `Runner count (estimated): x64 2–3` (`Runner 台數（推估）：x64 2–3 台`). No jobs at all: no capacity is drawn. A readable runner list always wins over the estimate.
- `Queued N` / `排隊 N` (orange) right after the organization name, only when its oldest queued job has waited longer than 10 minutes (`RunnerSummary.queueAttention`). Shorter queues show nothing.
- Pop-up (460pt), top to bottom:
  - Organization name and a `12h` / `24h` switch (12h by default; the pop-up grows or shrinks with the choice).
  - Gantt chart per architecture (x64, ARM64, Other), one lane per concurrent job, a job taking the lowest free lane. Segments are coloured by repo: at most 6 low-saturation colours of different lightness for the repos that held runners longest in the window, every other repo grey (`Other` / `其他`). A pale staircase behind the lanes is the number of runners available at the time; its lower edge is the capacity. Jobs waiting beyond it are an orange area above the group with a fixed maximum height (it shows that jobs waited, not how many). A running job reaches "now" and has a blue edge; a failed job has a red edge. Spans without a runner reading (the app was closed and the backfill found nothing) are hatched and say `No data` / `無資料` when wide enough.
  - Hovering a segment: repo and result, `workflow / job`, branch, start time, duration and wait, runner name and how many runners there were then.
  - Legend: repo colour and hours of runner time, busiest first, `Other` last; under it `Runner count: x64 2–6 · ARM64 1–2` (`Runner 台數：x64 2–6 台 · ARM64 1–2 台`).
  - Running now and Queued, three each (`…N more` when the queue is longer; a wait over 10 minutes is orange).
  - Table of every runner (name, architecture, status) and the note that the queue order is inferred. A busy runner shows its job instead of `Busy`: repo colour dot (as in the legend, grey when the repo is not among the legend colours), repo, `· job` (truncates first) and time so far, e.g. `web-app · Quality · 4 min`. A busy runner whose job WaitBoard cannot see keeps `Busy` / `忙碌` with a tertiary grey `Not a watched repo` / `未監看的 repo` before it.
- Only the organization's self-hosted runners are drawn; jobs on GitHub-hosted runners (`GitHub Actions N`) are not.
- Data: every poll writes the runner counts it already fetched (`runner_counts`, kept for the history retention) and the jobs that finished (`job_samples`). Spans the app was closed are filled from the watched repos' finished runs, a few requests per poll and never while the hour's usage is near its ceiling.

## Menu bar item / 選單列圖示

Dots only, no text, drawn by `StatusItemLabel` from the structured `MenuStatus` (`running`, `queued`, `unseenFailure`, `offline`, `cells`). A fixed grid of 3 rows x 4 columns = 12 slots, always drawn in full, so the item never changes size: 26x18pt (4pt dots, 2pt gaps, 2pt side padding, grid 22x16pt centred vertically). Slots fill left to right, row by row from the top. Template image (follows the bar's light/dark). The tooltip and accessibility label hold the words (`Running 3, Queued 2`, `GitHub unreachable` / `執行中 3、排隊 2`, `GitHub 無法連線`).

| State | Shows |
| --- | --- |
| Running CI | solid dot, one slot each |
| Queued | same dot at 40% opacity, after the running ones |
| Empty slot | same dot at 15% opacity; nothing running or queued is eight empty slots |
| More than 12 | all 12 slots filled in proportion to running : queued (running first, each kept at least one slot while present); no extra symbol, exact numbers in the tooltip and panel |
| Unseen CI failure | the first slot is a red (`systemRed`) solid dot and takes one slot, the rest follow after it; the item is then a non-template image (ink resolved from the bar's appearance, redrawn when it changes) |
| GitHub unreachable | the whole image at 35% opacity, shapes unchanged |

One dot = one CI run. Running counts CI rows that are running plus each running merge train once (its members share one run); queued counts CI rows still queued. The red dot disappears when the panel is opened and the item goes back to the template image.

## Colour / 顏色

Greyscale by default: primary text, secondary text, tertiary (time, `›`, section trailing text). Colour only where the user should look:

| Colour | Only for |
| --- | --- |
| Red | A failed CI: row icon, the failed segment of the progress bar, the failed check in the pop-up list, the dot on the menu bar item |
| Orange | A PR moved out of the merge train (row icon); a merge train whose integrator seems stalled (row icon and text); `Queued N` on a runner organization past the threshold |

- CI progress (row bar and the pop-up check list) is the one place with more colour, so progress reads at a glance: passed = green, running = blue (bar segments fade slowly), failed = red, queued and cancelled = pale / secondary. Counts read `N/M passed` (passed checks, not finished ones).
- Banners (gh not logged in, rate limit, unreadable sessions) use a neutral background. A missing organization permission is not a banner.
- Stale rows (GitHub unreachable) are dimmed and lose red.

## Pop-ups / 浮窗

- Opened by resting the pointer on a row for 0.3 s; moving to another row switches at once; leaving the row and the pop-up closes it after a 0.3 s grace so the pointer can reach its buttons. No click to open or close.
- The pop-up lines up with its row, on the left of the panel (right when there is no room).
- CI: title with `@ sha`, PR title, full status, check list, estimate, related sessions, `Open PR`, `Open run`, `Notify me when done`.
- Merge train (your PR): PR title, status, latest train comment verbatim, related sessions, `Open PR`.
- Merge train status row: see "Train status row".
- A PR link is offered only for runs that belong to a PR, not for direct pushes.

## Notifications / 通知

| Event | English title | 繁體中文標題 |
| --- | --- | --- |
| CI failed | CI failed · repo #PR | CI 失敗 · repo #PR |
| CI passed | CI passed · repo #PR | CI 通過 · repo #PR |
| Several finished together | acme/widget: CI finished for N PRs | acme/widget：N 個 PR 的 CI 已完成 |
| Runner queue | Runner queue too long · org · arch | Runner 排隊過久 · org · arch |
| Merge train stalled (once per stall; again only after it moved and stalled anew) | Merge train stalled · widget | 合併列車停擺 · widget |
| After a pause | While paused: N passed, N failed | 暫停期間：N 個通過、N 個失敗 |

## Settings / 設定

Tabs follow the macOS toolbar convention: General / 一般 (start-up, notifications, quiet hours), GitHub (account, watched repos, runners), Advanced / 進階 (refresh rate, merge train repos, data).

| Control | English | 繁體中文 |
| --- | --- | --- |
| Notification toggles | CI failed / CI finished / Merge train integrator stalled / Runner queue too long | CI 失敗 / CI 完成 / 列車整合器停擺 / Runner 排隊過久 |
| Train stall threshold | No activity for more than N min (default 20) | 超過 N 分鐘沒有動靜 |
| CI finished scope | All CI / Only the ones I marked "Notify me when done" | 全部 CI / 只有我勾選「完成時通知我」的 |
| Runner queue threshold | More than N min (notifications only; the panel's orange mark uses its own fixed 10 minutes) | 超過 N 分鐘 |
| Quiet hours | During quiet hours only "CI failed" gets through | 勿擾時段內只保留「CI 失敗」 |

## Command line / 命令列

`waitboard wait` is for agents, not people: plain English, one line per message, no colour, no emoji, not localized. Every message starts with `waitboard:`.

| Case | Line |
| --- | --- |
| Progress (at most every 2 min) | `waitboard: acme/widget run 123 "CI": in_progress for 3m10s` |
| Success | `waitboard: acme/widget run 123 "CI": success in 4m10s; <url>` |
| Failure | `waitboard: acme/widget run 123 "CI": failure; failed jobs: build, test; <url>` |
| PR checks | `waitboard: acme/widget#7 @abc1234: 3 of 5 checks done` / `all 5 checks passed; <url>` |
| PR head moved | `waitboard: acme/widget#7 head changed abc1234 -> def5678; following the new head` |
| Timeout | `waitboard: timed out after 60m waiting for ...` |
| Without the app (stderr) | `waitboard: <reason>; polling GitHub with gh every 30 s instead` |

Exit code: 0 success, 1 failure, 2 usage, 3 cancelled, 4 timeout.

The hourly usage line in `~/Library/Logs/WaitBoard/usage.log`: `<hour start, local time> rest=<requests> graphql=<points> account_rest=<remaining>/<limit> account_graphql=<remaining>/<limit>` (`n/a` when the quota is not known yet).
