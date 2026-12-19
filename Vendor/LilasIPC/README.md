# LilasIPC（Swift）

Lilas 本機 IPC 協定 1.0 的 Swift 實作，獨立套件，可整個目錄複製到其他 repo（`Vendor/LilasIPC/`）。規格見 `.claude/skills/architecting-lilas-local-stack/references/ipc.md`。版本見 `VERSION`（0.2.0 起不含 gate 與配對 token，為破壞性變更）。

| 產物             | 內容                                                              |
| ---------------- | ----------------------------------------------------------------- |
| `LilasIPC`       | 用戶端：`IPCClient`、確認流程型別（`ConfirmationProof`）          |
| `LilasIPCServer` | 伺服器端：方法、速率限制、稽核、高風險確認（`ConfirmationStore`） |

## 信任模型

同一個 macOS 帳號的連線一律信任：socket 為 `0600`、所在目錄 `0700`，伺服器在 accept 時以 `getpeereid` 檢查呼叫端 uid，非本帳號直接斷線。通過者可讀取，也可一般寫入（`invoke` 一般動作、`config.set`），不需簽章、不需 token。速率限制以帳號為單位（`uid:<uid>`）。

## Swift 用戶端連線

單一 socket：狀態目錄下的 `daemon.sock`（目錄規則見 `IPCClient`）。用戶端仍會檢查 socket 與上層目錄屬於目前使用者、`0600`／`0700`、非符號連結，不符就不連。

Lilas Desktop 的實作：`apps/desktop/Sources/LilasDesktopCore/Discovery/`。

## 高風險動作需真人確認

高風險清單（`ActionRegistry.highRiskActions`，與 TS 的 `high-risk-actions.golden.json` 一致）不看呼叫端是誰，一律要真人確認：

1. 呼叫端 `invoke` 高風險動作但沒有有效證明：伺服器不執行，建立一筆待確認項（綁定 action 與 args 的 SHA-256；id 為 `cfm_` ＋ 16 bytes hex，TTL 120 秒，最多 32 筆，超過丟最舊），回 `-32003`，`error.data = {"code":"CONFIRMATION_REQUIRED","confirmationId":"<id>"}`。回應不含 nonce。用戶端 `IPCClient.invoke` 丟 `IPCError.confirmationRequired(id:)`。
2. 同時伺服器發出 `confirmation.requested` 事件，帶 `confirmation: {id, nonce}`（nonce 為 16 bytes hex，一次性）。此事件**只**投給訂閱時 `types` 明確列出 `confirmation.requested` 的訂閱；未指定 `types` 的訂閱收不到。事件不進稽核與 log。
3. 面向真人的用戶端（Desktop）向使用者顯示確認；使用者同意後，以同樣的 `action` 與 `args` 重送 `invoke`，帶 `confirm: true` 與 `confirmation: {id, nonce}`。
4. 伺服器以 id 取出待確認項，單次使用（成敗都刪除），檢查未過期、nonce 以常數時間比對、action 與 args 摘要相同，通過才執行；否則回 `-32001`「Confirmation invalid or expired」。只有 `confirm: true` 而沒有 `confirmation` 視同第 1 步。

稽核每個請求一行（level、action、outcome：待確認為 `confirmation-required`、驗證失敗為 `denied`），不記 nonce。

### 已知限制

這只防「背景代理無意中完成高風險動作」：代理拿不到 nonce，必須經真人。同一帳號的惡意程式若自行訂閱 `confirmation.requested`，仍可取得 nonce 並偽造 Desktop 的確認；本機同帳號內無法防範。
