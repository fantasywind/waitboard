# WaitBoard

**macOS 選單列 App，一眼看出你在等什麼：Claude Code session、它們的 CI 檢查、self-hosted runner 的排隊與合併列車。**

[English](README.md)

好幾個 Claude Code session 各自開 PR 時，等待會堆起來：哪支 PR 還在排 runner、哪個 CI 在你忙別的時候失敗了、該通知哪個 session。WaitBoard 把這些放進同一個面板，用 GitHub Actions 的語彙呈現，並在 CI 完成或出事時通知你。

<p align="center"><img src="docs/images/panel.zh-Hant.png" width="400" alt="選單列面板"> <img src="docs/images/detail.zh-Hant.png" width="520" alt="檢查、排隊位置與預估的浮窗"></p>
<p align="center"><img src="docs/images/runners.zh-Hant.png" width="400" alt="Runner 浮窗：過去 12 小時依架構與 repo 的甘特圖"></p>

- **選單列圓點**：固定 12 格，每個執行中或排隊中的 CI 一個點，有尚未查看的失敗時第一格為紅點。
- **CI 檢查**：你的 session 正在處理的每支 PR，顯示各項檢查狀態、排隊位置，以及依你自己的歷史推算的開始與完成時間。
- **合併列車**：每個[合併列車](#合併列車-plugin) repo 一列狀態，即使你沒有 PR 在車上也顯示：誰在開車、在哪個階段（等待組車、CI 6/9、合併中、發版中）、幾支 PR 在等、上次發版時間，整合器疑似停擺時會警示。下方是你自己的 PR 上車與被移出的狀況，附移出原因。
- **Runner**：依組織與架構顯示容量與 24 小時使用率線；停在組織上會開啟過去 12 或 24 小時的甘特圖（依 repo 上色、每個同時執行的 job 一條泳道、Runner 台數變化、排隊壓力、App 沒開的空檔），並列出誰在跑、誰在排。
- **相關 session**：每一列都標出背後是哪些 Claude Code session。
- **通知**：CI 失敗、CI 完成、列車整合器停擺、Runner 排隊過久；可設勿擾時段與暫停。

需要 macOS 13 以上。MIT 授權。介面有英文與繁體中文，跟隨系統語言。

## 安裝

三選一。

### Homebrew（建議；已簽章並公證）

```bash
brew tap fantasywind/waitboard https://github.com/fantasywind/waitboard
brew trust fantasywind/waitboard     # 新版 Homebrew 需要先信任第三方 tap
brew install --cask waitboard
```

cask 已附 `waitboard-agent`，直接執行 `waitboard daemon install` 即可。

更新用 `brew upgrade`，背景 agent 在升級後會繼續執行。

解除安裝前請先執行 `waitboard daemon uninstall`，再執行 `brew uninstall --cask waitboard`。只移除 cask 不會移除 LaunchAgent（`brew uninstall --zap` 才會）。

若這台 Mac 屬於某個中繼站，`waitboard daemon uninstall` 之後中繼站金鑰仍會留在登入鑰匙圈（服務名稱 `com.waitboard.relay.identity`），指令會明確提示。要正確離開中繼站，請在背景服務執行中使用「設定 › 裝置 › 離開」。`brew uninstall --zap --cask waitboard` 也會刪除這些鑰匙圈項目（macOS 可能要求輸入鑰匙圈密碼）；若已在未使用 zap 的情況下解除安裝，可執行 `/Applications/WaitBoard.app/Contents/Resources/bin/waitboard-agent relay reset` 移除。無論哪種做法，都應由擁有者裝置撤銷這台 Mac。

背景 agent 負責執行中繼站時，這台 Mac 的中繼站金鑰會存在 agent 自己的登入鑰匙圈項目（`com.waitboard.relay.identity`），只有 agent 本身能免提示讀取。若有其他程式要讀取，macOS 會跳出「允許取用」的授權視窗，請選擇拒絕。鑰匙圈被鎖定或無法使用（例如 ssh 連線）時會明確報錯，agent 稍後自動重試；新的身分絕不會寫成明文檔。若鑰匙圈無法使用時 App 交接的檔案（`relay-identity.json`，已排除於備份之外）還在，agent 只會在鑰匙圈恢復前暫時沿用該檔案：每 30 秒檢查一次（搬移持續失敗時間隔會拉長），鑰匙圈一恢復就改用鑰匙圈項目重新啟動中繼站並銷毀該檔案。

金鑰由背景服務保管、而服務未執行時，「設定 › 裝置」會顯示「背景服務未執行」並提供「重新啟動背景服務」按鈕（等同 `waitboard daemon restart`）；WaitBoard 本身不會替這台 Mac 另外建立第二份中繼站身分。離開中繼站時會移除所有金鑰副本。

### 下載

從 [Releases](https://github.com/fantasywind/waitboard/releases) 取得 `WaitBoard-<version>.zip`，把 WaitBoard.app 移到「應用程式」。

### 從原始碼建置

```bash
git clone https://github.com/fantasywind/waitboard && cd waitboard
scripts/build-app.sh           # dist/WaitBoard.app（ad-hoc 簽章；需要 Xcode Command Line Tools）
open dist/WaitBoard.app
```

ad-hoc 簽章每次建置都是新的程式碼身分。背景 agent 的中繼站金鑰存在只有建立者能免提示讀取的鑰匙圈項目裡，所以每次重新建置後，macOS 不再認得新的 `waitboard-agent` 就是建立者：你在前景執行的指令（`waitboard-agent relay reset`、`import-keychain`）會跳出「允許取用」授權框；而不會顯示任何視窗的背景服務會發現這些項目不是綁定給它的，在「裝置」頁回報「中繼站金鑰不是由 WaitBoard 背景服務建立」，並且只每 10 分鐘再檢查一次（這是永久性失敗，不是鑰匙圈鎖定）。請執行 `waitboard-agent relay reset` 並重新設定中繼站。（這個 ACL 比對目前只用假的鑰匙圈測試過；若 ad-hoc 重建沒有被這樣辨識，會顯示成鑰匙圈無法使用並每 30 秒重試，處置方式相同。）要讓重建後維持同一個身分，請用固定的憑證簽章：`SIGN_IDENTITY="Apple Development: …" scripts/build-app.sh`。正式發行版不受影響。

### 需求

- macOS 13 以上。
- 已安裝並登入 [`gh`](https://cli.github.com)（`gh auth login`）。WaitBoard 向它取得 token，且只放在記憶體。
- CI 只需要監看 repo 的讀取權限。組織管理權限是選用的：它只用來取得精確的 runner 清單；沒有時 WaitBoard 以 job 歷史推估 runner 容量。
- Claude Code，用於 session 這一側。沒有 session 時，在設定裡手動加入 repo，仍可看到它們的 CI 與 runner。

開啟 WaitBoard，在 macOS 詢問時允許通知，並開啟 **設定 → 一般 → 登入時開啟**。

## 怎麼找到你的 repo

WaitBoard 讀取 Claude Code 存在 `~/.claude/jobs` 的 session 檔，並對每個 session 的工作目錄讀 `.git/config` 裡的 `origin`。這樣找到的 GitHub repo 會自動監看，你可以移除，也可以手動加入其他 repo。接著向 GitHub 查詢這些 session 正在處理的 PR 與分支的檢查結果，以及監看中 repo 的 Actions 佇列與 runner。

輪詢會自動調整：CI 在跑時每 15 秒、閒置時每分鐘（沒有進行中 run 的 repo，run 列表最多每 5 分鐘更新一次；內容沒變的 304 回應不扣額度、也不計入用量），並維持在自訂的每小時 API 額度之內。CI 檢查、合併列車與 session 通知只需要 repo 的讀取權限。只有 runner 清單（`orgs/{org}/actions/runners`：有幾台、誰在忙）需要組織管理權限；沒有時，該組織的列會標示出來、仍顯示排隊中的 job，runner 台數改由 WaitBoard 看過的 job 推估（並標示為推估）。

## 合併列車 plugin

合併列車把許多 PR 疊成一班列車 PR，CI 只跑一次，綠了再逐支 squash merge。適合 PR 大部分時間都在排 runner 的 repo。WaitBoard 在自己的區塊顯示列車；列車本身是這個 repo 裡的 Claude Code plugin：[`plugins/merge-train`](plugins/merge-train/README.md)。

在 Claude Code 裡：

```
/plugin marketplace add fantasywind/waitboard
/plugin install merge-train@waitboard
```

然後在想採用的 repo 裡執行 `/adopt-merge-train`。它會檢查前提、把整合器腳本與成員協定複製進 repo、寫入 `.github/merge-train.json`、調整 CI 條件並開 PR；建立 label 或推送任何東西之前都會先問你。之後再執行一次即可升級。

### 列車狀態

每個有 `.github/merge-train.json`（或在設定裡手動加入）的 repo，在合併列車區塊頂部有一列：列車 PR 在路上或有 PR 在等時每分鐘查一次，否則每 5 分鐘。司機是目前列車 PR 的作者，也就是整合器的 GitHub 帳號。階段依整合器腳本的行為判斷：等待組車、列車 CI 執行中（`6/9`）、列車 CI 失敗、合併中（CI 綠了，成員逐支 squash merge）、發版中（成員都已合併，正在推 deploy 分支）、剛發版。上次發版是 deploy 分支最新 commit 的時間；沒有 deploy 分支的 repo 改顯示上次合併（最近關閉的列車 PR）。

有 PR 在等、列車 CI 沒有在跑、而且超過 20 分鐘毫無動靜（列車 PR、最新的 🚂 留言、上次發版、最後一項檢查完成、在等的 PR 任一有動作都算）時，整合器視為**停擺**。列車 CI 還在跑時不算，不論跑多久；CI 綠了卻沒合併、CI 紅了沒人判斷、PR 沒人載上車都算。該列會變橘色（`整合器可能停了 · 最後活動 32 分鐘前 · 司機 train-bot`），每次停擺發一則通知，遵守勿擾時段與暫停。開關與分鐘數在「設定 › 一般 › 要通知什麼」。

讀不到的列車 repo 只顯示灰字說明，不報錯。列車狀態每個 repo 每輪約花幾個 GitHub 請求（開啟中的 PR 列表、列車 PR 的檢查、最新留言、deploy 分支），全部帶 ETag，內容沒變就是不計額度的 304。

Agent 不必打 API 就能查：`waitboard train [--repo owner/name] [--json]` 從 App 的 state 檔印出同樣的摘要。

只有負責採用的人需要安裝 plugin。團隊成員與他們的 agent 進到 repo 就能參與：整合器腳本與協定 skill 都在 repo 裡。有 `.github/merge-train.json` 的 repo 會自動出現在 WaitBoard 的列車清單。

## 讓 Claude session 改向 WaitBoard 問 CI

每個 `gh run watch`、`gh pr checks --watch`、`until gh run view ...; sleep` 迴圈都在消耗 GitHub API 額度，而這個額度是你所有 session（以及同一個帳號上的其他工具）共用的；十幾個 session 同時等 CI 就能把一小時的額度用完。WaitBoard 本來就在輪詢同樣的 run，session 直接問它就好。`waitboard wait` 只讀本機檔案，不呼叫 API。

安裝命令列工具（cask 會把 `waitboard` 連到 PATH；從原始碼建置的話在 `WaitBoard.app/Contents/Resources/bin/waitboard`）與 Claude Code plugin：

```
brew upgrade --cask waitboard
/plugin marketplace add fantasywind/waitboard
/plugin install waitboard@waitboard
```

```bash
waitboard wait 123456789                      # run id；repo 從 `git remote get-url origin` 推得
waitboard wait https://github.com/owner/name/actions/runs/123456789
waitboard wait pr 42 --repo owner/name        # PR 目前 head 的所有 checks；有新的 push 會改跟新 head
waitboard wait --sha HEAD [--workflow CI]     # 該 commit 觸發的 run：先等它出現，再等它跑完
waitboard train [--repo owner/name]           # 各 repo 的合併列車狀態（司機、階段、在等數量、是否停擺）；讀 state 檔，不打 API
waitboard history --json [--range 24h]        # 1h、24h、7d、30d 的執行、等待、runner 與列車紀錄；讀本機歷史，不打 API
```

- **輸出**：進行中最多每 2 分鐘一行進度；結束時一行結論、失敗的 job 名稱與網址。
- **結束碼**：`0` 成功、`1` 失敗、`2` 用法錯誤、`3` 取消、`4` 逾時（`--timeout`，預設 `60m`；可寫 `90s`、`30m`、`2h`）。
- **運作方式**：命令把請求檔寫到 `~/Library/Application Support/WaitBoard/wait-requests/` 並通知 App。目標未完成期間，App 會在一般輪詢之外，每 30 秒只查那幾個 run 或 PR（用量紀錄中計為 `wait-target`；帳號剩餘額度低於 10% 時改跟著放慢的主輪詢），完成或請求到期就移除，並在每次輪詢後把 `state.json` 寫在同一個資料夾：近期的 run（進行中，以及最近 2 小時內完成的）、正在等的 PR、帳號剩餘額度。兩種檔案都不含 token。命令每 5 秒重讀一次 `state.json`。
- **App 沒開時**：WaitBoard 沒在跑，或 `state.json` 超過 3 分鐘沒更新（App 因額度偏低而放慢輪詢時，容許的時間會更長），命令會在 stderr 說明原因，改用 `gh api` 自己輪詢：最多每 30 秒一次請求，不會比 `gh run watch --interval 30` 更耗。
- **Plugin**：hook 會把單純的 `gh run watch <id> [--repo X] [--exit-status] [-i N]`（後面可接 `2>&1 | tail -N`）與 `gh pr checks <n> --watch` 改寫成 `waitboard wait`。迴圈裡輪詢 `gh run view|list` 或 `gh pr checks` 的寫法不會被改，hook 只在事後提醒 session。無法確定的寫法一律不動；沒有安裝 `waitboard` 時 hook 什麼都不做。`waitboard hook-mode off|guide|wrap` 可調整（預設 `wrap`：改寫並提醒；`guide`：只提醒）。Plugin 的 skill 也會要求 Claude 等 CI 一律用 `waitboard wait`。
- **用量紀錄**：WaitBoard 把自己最近 2 小時的請求數存在 `history.sqlite`，重開 App 不會歸零，並且每個整點在 `~/Library/Logs/WaitBoard/usage.log` 寫一行：上一小時自己用掉的 REST 次數與 GraphQL 點數（以 `by=` 列出各類請求的用量），以及帳號剩餘的 REST 與 GraphQL 額度。帳號額度被用光時，看這個檔就能分辨是不是 WaitBoard 用的。剩餘額度低於 40% 時，WaitBoard 最多每分鐘輪詢一次；低於 10% 時每 5 分鐘一次。

```
2026-12-04T15:00:00+08:00 rest=212 graphql=96 account_rest=3120/5000 account_graphql=4890/5000
```

### 重跑、取消與失敗摘要

```bash
waitboard rerun <run-id> --repo owner/name            # 只重跑失敗的 job（--failed，預設）
waitboard rerun <run-id> --repo owner/name --all      # 全部重跑
waitboard rerun <run-id> --repo owner/name --job <id> # 重跑一個 job
waitboard cancel <run-id> --repo owner/name           # 取消執行中的建置
waitboard failure <run-id> --repo owner/name          # 失敗的 job、步驟與最後 60 行紀錄
```

這三個指令會用你的 `gh` token（或 `GH_TOKEN`）直接呼叫 GitHub。在 clone 裡可省略 `--repo`；`--json` 輸出 JSON，`--dry-run` 只印將呼叫的 API。`rerun`、`cancel` 需要 repo 寫入權限與可寫 Actions 的 token（fine-grained：Actions 讀寫；classic：`repo`），`failure` 只需讀取權限。紀錄摘要會去掉顏色碼與時間戳，並以 `[redacted]` 遮蔽疑似金鑰；遮蔽不保證完整，轉給別人前請先看過。

JSON 格式與固定的錯誤碼見 [README](README.md#rerun-cancel-and-read-a-failure)。

### JSON 輸出

`status`、`runners`、`history`、`train` 加 `--json` 可供腳本或其他介面使用，只讀本機檔案、不打 API。以下只列在原有輸出上新增的欄位；資料皆為虛構。這些欄位由負責輪詢 GitHub 的程式寫入，更新版本後要重新開啟 WaitBoard 並重啟背景服務（`waitboard daemon restart`），否則新欄位會是空的或 null。

`runners --json`：每一組有 `members`（`status` 為 `busy`、`idle` 或 `offline`；閒置的 runner，或正在跑的工作屬於沒有監看的 repo 時，`job` 為 null）。某架構沒有任何 runner 在線時，該架構的 runner 列在組織的第一組。`status --json` 的 `runners` 相同。

```json
{ "org": "acme", "arch": "x64", "busy": 1, "total": 2, "members": [
  { "name": "runner-1", "arch": "x64", "status": "busy", "busy": true,
    "job": { "repo": "acme/widget", "name": "build", "startedAt": "2026-01-05T08:00:00Z", "url": "https://github.com/acme/widget/actions/runs/100/job/200" } },
  { "name": "runner-2", "arch": "x64", "status": "idle", "busy": false, "job": null } ] }
```

`status --json`：`runs` 每一筆有 `queuePosition`、`estimatedStartAt`、`estimatedDoneAt`（執行已結束或歷史資料不足時為 null；排隊中的工作估開始時間，執行中的估完成時間），以及 `sessions`（與它相關的 Claude Code 對話）。`prs` 每一筆有 `title`（不知道時為 null）。

```json
{ "runs": [ { "id": 100, "queuePosition": 2, "estimatedStartAt": "2026-01-05T08:05:00Z", "estimatedDoneAt": null,
              "sessions": [ { "id": "a1b2c3d4", "name": "Widget work", "ended": false } ] } ],
  "prs": [ { "number": 7, "title": "Fix the widget" } ] }
```

`history --json`：時間是 1970 起的秒數。

- `jobs`：區間內在自架 runner 上跑完的工作，加上排隊中與執行中的，依排隊時間由舊到新。最多 2000 筆、保留最新的；有捨棄時 `jobs_truncated` 為 true。
- `capacity`：各組織與架構在線 runner 數的每次變化，含區間開始當下的數量與每段空白後的第一筆。
- `gaps`：沒有 runner 讀數的區段（當時沒有程式在輪詢）。
- `trains`（不論區間，最近 24 趟）另有 `title`、`url`、`driver`（開車帳號）、`reason`、`member_prs`、`removed_prs`。

```json
{ "jobs": [ { "id": 200, "repo": "acme/widget", "org": "acme", "class": "x64", "name": "build", "workflow": "CI", "branch": "feat", "runner": "runner-1",
              "queued_at": 1767600000, "started_at": 1767600030, "ended_at": null, "status": "running", "conclusion": null,
              "url": "https://github.com/acme/widget/actions/runs/100/job/200" } ],
  "jobs_truncated": false,
  "capacity": [ { "at": 1767600000, "org": "acme", "class": "x64", "online": 2 } ],
  "gaps": [ { "org": "acme", "from": 1767590000, "to": 1767593600 } ],
  "trains": [ { "repo": "acme/widget", "number": 9, "driver": "train-bot", "outcome": "failed", "started_at": 1767590000, "ended_at": 1767591000,
                "reason": "CI failed", "member_prs": [ { "number": 7, "title": "Fix the widget", "author": "octocat", "url": "https://github.com/acme/widget/pull/7", "merged": false } ],
                "removed_prs": [ { "number": 7, "title": "Fix the widget", "url": "https://github.com/acme/widget/pull/7", "reason": "CI failed" } ] } ] }
```

`train --json`：`waitingPRs`、`removedPRs`、`members` 裡有被你的對話追蹤的 PR，會帶整合者（列車 PR 作者或已知的開車帳號）最新一則列車留言原文 `note` 與時間 `noteAt`；沒有時這兩個鍵不出現。

```json
{ "number": 7, "title": "Fix the widget", "note": "🚂 Boarded merge train #9.", "noteAt": "2026-01-05T08:00:00Z" }
```

## 設定

**設定**（面板底部）有三頁：

| 頁面 | 內容 |
|---|---|
| 一般 | 登入時開啟；要收哪些通知（CI 失敗、CI 完成、列車整合器停擺、Runner 排隊過久）、針對哪些 CI（全部，或只有你勾選「完成時通知我」的）；勿擾時段 |
| GitHub | 使用中的帳號；監看的 repo；要查詢或顯示哪些 runner 組織與架構 |
| 進階 | 更新頻率；合併列車 repo；歷史資料保留多久與清除 |

偏好設定存在 App 的 defaults（`io.github.fantasywind.waitboard`）。用字規則見 [`docs/ui-copy.md`](docs/ui-copy.md)。

## 隱私

所有資料都留在你的 Mac。WaitBoard 讀本機的 Claude Code session 檔與 git remote 來找出 repo，並以你的 `gh` token 呼叫 GitHub API（`api.github.com`）讀取檢查、佇列與 runner。只有在你執行 `waitboard rerun` 或 `waitboard cancel` 時才會寫入 GitHub，不上傳任何資料，也沒有遙測或更新檢查。用來估算排隊與執行時間的歷史資料是 `~/Library/Application Support/WaitBoard/history.sqlite`，可在設定裡清除。`waitboard wait` 在同一個資料夾用 `state.json` 與請求檔和 App 交換資料，用量紀錄在 `~/Library/Logs/WaitBoard`；這些檔案都不含 token。同一個資料夾的 `board-summary.json` 存放 JSON 指令要印的內容，包含對話名稱、PR 標題與列車留言。

WaitBoard 只呼叫 GitHub API，不會對外送出其他資料。

## 開發

```bash
swift test                          # 邏輯測試（語系固定，兩種語言都涵蓋）
node --test plugins/merge-train/    # 合併列車 kit 測試
scripts/build-app.sh                # dist/WaitBoard.app（ad-hoc 簽章；--universal 為 arm64 + x86_64）
dist/WaitBoard.app/Contents/MacOS/WaitBoard --snapshot /tmp/shots --demo -AppleLanguages '(zh-Hant)'   # 把面板輸出成 PNG
```

- **結構**：
  - `Sources/WaitBoardCore/`：純邏輯（解析、repo 對應、GitHub 存取、面板資料、通知規劃）
  - `Sources/WaitBoard/`：AppKit 面板、SwiftUI 畫面、設定
  - `Resources/<lang>.lproj/`：字串；以英文原文為 key，`zh-Hant` 為翻譯
  - `Resources/bin/waitboard`：命令列入口（以 `--cli` 執行 App 的執行檔）
  - `plugins/merge-train/`、`plugins/waitboard/` 與 `.claude-plugin/marketplace.json`：Claude Code plugin 與其 marketplace
  - `VERSION`：App 版本號的唯一來源
  - `Casks/`：Homebrew cask
- **發版**：推送與 `VERSION` 相符的 tag `vX.Y.Z`，會建置 universal App、用 Developer ID 簽章、公證並 staple，發佈 zip 與校驗碼，並更新 cask。需要的 secrets 列在 [`.github/workflows/release.yml`](.github/workflows/release.yml) 檔頭。

## 授權

MIT，見 [LICENSE](LICENSE)。
