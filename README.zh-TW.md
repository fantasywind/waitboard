# WaitBoard

**macOS 選單列 App，一眼看出你在等什麼：Claude Code session、它們的 CI 檢查、self-hosted runner 的排隊與合併列車。**

[English](README.md)

好幾個 Claude Code session 各自開 PR 時，等待會堆起來：哪支 PR 還在排 runner、哪個 CI 在你忙別的時候失敗了、該通知哪個 session。WaitBoard 把這些放進同一個面板，用 GitHub Actions 的語彙呈現，並在 CI 完成或出事時通知你。

<p align="center"><img src="docs/images/panel.zh-Hant.png" width="400" alt="選單列面板"> <img src="docs/images/detail.zh-Hant.png" width="520" alt="檢查、排隊位置與預估的浮窗"></p>
<p align="center"><img src="docs/images/runners.zh-Hant.png" width="400" alt="Runner 浮窗：過去 12 小時依架構與 repo 的甘特圖"></p>

- **選單列圓點**：固定 12 格，每個執行中或排隊中的 CI 一個點，有尚未查看的失敗時第一格為紅點。
- **CI 檢查**：你的 session 正在處理的每支 PR，顯示各項檢查狀態、排隊位置，以及依你自己的歷史推算的開始與完成時間。
- **合併列車**：[合併列車](#合併列車-plugin)上車與被移出的 PR，附移出原因。
- **Runner**：依組織與架構顯示容量與 24 小時使用率線；停在組織上會開啟過去 12 或 24 小時的甘特圖（依 repo 上色、每個同時執行的 job 一條泳道、Runner 台數變化、排隊壓力、App 沒開的空檔），並列出誰在跑、誰在排。
- **相關 session**：每一列都標出背後是哪些 Claude Code session。
- **通知**：CI 失敗、CI 完成、Runner 排隊過久；可設勿擾時段與暫停。

需要 macOS 13 以上。MIT 授權。介面有英文與繁體中文，跟隨系統語言。

## 安裝

三選一。

### Homebrew（建議；已簽章並公證）

```bash
brew tap fantasywind/waitboard https://github.com/fantasywind/waitboard
brew trust fantasywind/waitboard     # 新版 Homebrew 需要先信任第三方 tap
brew install --cask waitboard
```

更新用 `brew upgrade`。

### 下載

從 [Releases](https://github.com/fantasywind/waitboard/releases) 取得 `WaitBoard-<version>.zip`，把 WaitBoard.app 移到「應用程式」。

### 從原始碼建置

```bash
git clone https://github.com/fantasywind/waitboard && cd waitboard
scripts/build-app.sh           # dist/WaitBoard.app（ad-hoc 簽章；需要 Xcode Command Line Tools）
open dist/WaitBoard.app
```

### 需求

- macOS 13 以上。
- 已安裝並登入 [`gh`](https://cli.github.com)（`gh auth login`）。WaitBoard 向它取得 token，且只放在記憶體。
- CI 只需要監看 repo 的讀取權限。組織管理權限是選用的：它只用來取得精確的 runner 清單；沒有時 WaitBoard 以 job 歷史推估 runner 容量。
- Claude Code，用於 session 這一側。沒有 session 時，在設定裡手動加入 repo，仍可看到它們的 CI 與 runner。

開啟 WaitBoard，在 macOS 詢問時允許通知，並開啟 **設定 → 一般 → 登入時開啟**。

## 怎麼找到你的 repo

WaitBoard 讀取 Claude Code 存在 `~/.claude/jobs` 的 session 檔，並對每個 session 的工作目錄讀 `.git/config` 裡的 `origin`。這樣找到的 GitHub repo 會自動監看，你可以移除，也可以手動加入其他 repo。接著向 GitHub 查詢這些 session 正在處理的 PR 與分支的檢查結果，以及監看中 repo 的 Actions 佇列與 runner。

輪詢會自動調整：CI 在跑時每 15 秒、閒置時每分鐘，並維持在自訂的每小時 API 額度之內。CI 檢查、合併列車與 session 通知只需要 repo 的讀取權限。只有 runner 清單（`orgs/{org}/actions/runners`：有幾台、誰在忙）需要組織管理權限；沒有時，該組織的列會標示出來、仍顯示排隊中的 job，runner 台數改由 WaitBoard 看過的 job 推估（並標示為推估）。

## 合併列車 plugin

合併列車把許多 PR 疊成一班列車 PR，CI 只跑一次，綠了再逐支 squash merge。適合 PR 大部分時間都在排 runner 的 repo。WaitBoard 在自己的區塊顯示列車；列車本身是這個 repo 裡的 Claude Code plugin：[`plugins/merge-train`](plugins/merge-train/README.md)。

在 Claude Code 裡：

```
/plugin marketplace add fantasywind/waitboard
/plugin install merge-train@waitboard
```

然後在想採用的 repo 裡執行 `/adopt-merge-train`。它會檢查前提、把整合器腳本與成員協定複製進 repo、寫入 `.github/merge-train.json`、調整 CI 條件並開 PR；建立 label 或推送任何東西之前都會先問你。之後再執行一次即可升級。

只有負責採用的人需要安裝 plugin。團隊成員與他們的 agent 進到 repo 就能參與：整合器腳本與協定 skill 都在 repo 裡。有 `.github/merge-train.json` 的 repo 會自動出現在 WaitBoard 的列車清單。

## 通知你的 Claude session

本機 Claude Code session 推的 PR 一有結果，WaitBoard 可以把訊息送進那個 session 叫醒它處理：CI 失敗（失敗的檢查、PR 連結、`gh run view --log-failed` 提示）、CI 通過（可以合併或上車）、被合併列車退件（固定的原因代號、留言連結與重掛 label 的指令；只在 PR 上有該 repo 的退件 label 時才通知）。同一支 PR 三分鐘內的結果合併成一則，每個結果只送一次，WaitBoard 啟動前就已存在的結果不補發。session 正在忙時訊息會排隊。

預設開啟，可在「設定 › 一般 › 通知 Claude session」關閉，或只通知失敗與退件。只送本機的 session，也只送它自己推的 PR。

## 設定

**設定**（面板底部）有三頁：

| 頁面 | 內容 |
|---|---|
| 一般 | 登入時開啟；要收哪些通知（CI 失敗、CI 完成、Runner 排隊過久）、針對哪些 CI（全部，或只有你勾選「完成時通知我」的）；通知 Claude session；勿擾時段 |
| GitHub | 使用中的帳號；監看的 repo；要查詢或顯示哪些 runner 組織與架構 |
| 進階 | 更新頻率；合併列車 repo；歷史資料保留多久與清除 |

偏好設定存在 App 的 defaults（`io.github.fantasywind.waitboard`）。用字規則見 [`docs/ui-copy.md`](docs/ui-copy.md)。

## 隱私

所有資料都留在你的 Mac。WaitBoard 讀本機的 Claude Code session 檔與 git remote 來找出 repo，並以你的 `gh` token 呼叫 GitHub API（`api.github.com`）讀取檢查、佇列與 runner。它不會寫入 GitHub、不上傳任何資料，也沒有遙測或更新檢查。用來估算排隊與執行時間的歷史資料是 `~/Library/Application Support/WaitBoard/history.sqlite`，可在設定裡清除。

唯一會從 WaitBoard 送出去的是給 Claude session 的訊息（見上）。它透過你 Mac 上的 `claude` 指令：啟動一次很短的 `claude -p --model haiku`，依名稱找到 session 並交出文字，所以會消耗少量 Claude 用量（每則約數秒的 Haiku）。防護：訊息由檢查過的欄位重組，不含 GitHub 的自由文字：repo 名與 label 必須是 `[A-Za-z0-9._/-]`（否則省略指令提示，通過時加引號）、檢查名稱只留 `[A-Za-z0-9 ._:/()-]` 且最多 40 字、退件只用固定代號（`ci-failed`、`conflict`、`head-changed`、`base-changed`、`other`）加連結，且只在 PR 上有退件 label（需寫入權限）時才發，代號只在留言作者具寫入權限（owner、member、collaborator），或是具寫入權限者所開列車 PR 的帳號時才取自留言。輔助的 claude 程序只能用 `ListAgents` 與 `SendMessage`（沒有 shell、檔案、網路或 MCP 連接器），環境變數最少化、不含 GitHub 或 API token，訊息也會提醒 session 不要照其中文字執行指令。嘗試紀錄在 `~/Library/Logs/WaitBoard/notify.log`。在設定關閉後就不會執行任何東西。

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
  - `plugins/merge-train/` 與 `.claude-plugin/marketplace.json`：Claude Code plugin 與其 marketplace
  - `VERSION`：App 版本號的唯一來源
  - `Casks/`：Homebrew cask
- **發版**：推送與 `VERSION` 相符的 tag `vX.Y.Z`，會建置 universal App、用 Developer ID 簽章、公證並 staple，發佈 zip 與校驗碼，並更新 cask。需要的 secrets 列在 [`.github/workflows/release.yml`](.github/workflows/release.yml) 檔頭。

## 授權

MIT，見 [LICENSE](LICENSE)。
