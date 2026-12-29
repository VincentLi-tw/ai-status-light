# AI Status Light MVP

一個 macOS 原生小工具，讀取 ChatGPT 與 Claude 桌面版的執行狀態，顯示虛擬 RGB 燈，並可把狀態直接傳給 Ulanzi TC002 或 ESP32。

## MVP 能做什麼

- 偵測 ChatGPT／Claude 是否正在執行
- 判斷待命、生成中、等待操作、完成、錯誤與無法讀取
- 在視窗與選單列顯示目前狀態
- 將最新狀態寫到 `/tmp/ai-status-light.json`
- 可選的診斷輸出（預設關閉，見「診斷輸出」）
- 狀態改變時，以 HTTP POST 傳給 ESP32
- 透過原廠 HTTP API 直接控制 Ulanzi TC002，不需要 MQTT broker 或 ESP32
- 在 TC002 上建立 `ai_status` Custom App，同時顯示 GPT／Claude 狀態
- 「動畫樣式」可選「普通」（預設，狀態色圓點與狀態動畫）、「吉祥物」（GPT 綠色結形標誌與會眨眼、揮手的橘色 Claw）、「儀表」（上下兩列的狀態燈與橫向用量條）或「圖示」（大型狀態符號）；切換後 TC002 與預覽面板立即套用
- App 內建 52 × 16 像素風格預覽，可分別模擬兩邊狀態後套用到 TC002
- 生成中、等待操作、完成與錯誤使用內嵌 GIF，由 TC002 本機循環，不會逐格串流
- 測試 TC002 連線、同步目前狀態、顯示測試動畫及遠端切換畫面
- 支援常見的中英文按鈕文字
- 輔助使用掃描為選用功能（預設關閉），只讀取聊天輸入框附近的控制項
- 自動啟用 Electron 的 Accessibility 網頁樹，以讀取 Claude Desktop 狀態
- 使用固定的本機指定需求簽章，減少版本更新後重設權限的需要
- 掃描 Electron Renderer 子程序，支援由輔助程序承載的 Claude 網頁內容
- 根節點找不到輸入框時，改用 Accessibility hit-test 找 Electron WebArea
- 以 Claude Code 與 Codex 官方 lifecycle hooks 回報工作中、等待操作、完成與錯誤（需在 App 內按「安裝」，見「狀態 hooks」）
- 未安裝 hooks 時，讀取 Codex 本機 session 記錄的回合事件判斷工作中、完成與中斷
- 顯示 ChatGPT／Claude 的 5 小時與週用量百分比（含資料來源與過期標示），App 視窗與 TC002 都會畫成用量條，不需要打開任何用量畫面

## 執行 Mac App

需求：macOS 13 或更新版本，以及 Swift 5.9 或更新版本。

```sh
./scripts/make-app.sh test
open "dist/TEST AI Status Light.app"
```

## 建置正式版

```sh
./scripts/make-app.sh          # 同 ./scripts/make-app.sh release
./scripts/make-app.sh test     # TEST 版
```

| | 正式版 | TEST 版 |
|---|---|---|
| App 名稱 | AI Status Light | TEST AI Status Light |
| Bundle ID | `tw.vincent.ai-status-light` | `tw.vincent.ai-status-light.test` |
| 資料夾（`~/Library/Application Support/`） | `AI Status Light/` | `TEST AI Status Light/` |
| 狀態檔 | `/tmp/ai-status-light.json` | `/tmp/ai-status-light-test.json` |
| 產物（`dist/`） | `.app`、`AI-Status-Light-<版號>.zip` | `.app`、`TEST-AI-Status-Light-<版號>.zip` |

版號在 `Resources/Info.plist`（`CFBundleShortVersionString`）；build number 是建置時的 git commit 數。兩版都用 `swift build -c release`。

### 安裝

1. 把 `AI Status Light.app` 拖到「應用程式」（或解壓 zip 後拖入）。
2. 首次開啟若被 Gatekeeper 擋下（App 只有 ad-hoc 簽章，未公證；在建置它的 Mac 上通常不會遇到，經下載或傳檔取得才會）：macOS 15 以上先開一次，再到「系統設定 → 隱私權與安全性」按「仍要打開」；較舊版本在 Finder 按右鍵選「打開」。
3. 權限（區域網路、選用的輔助使用）是依 App 授權，需重新允許。
4. TEST 版的偏好設定（TC002 位址、Webhook、各項開關）不會帶過來，需重新填寫。

### 兩版並存

可同時安裝與執行，偏好設定、資料夾與狀態檔各自獨立。以下仍是共用的：

- Claude 的 statusline 只有一個，橋接一次只能裝在一版；要換版先在原版按「移除橋接」。
- 兩版指向同一台 TC002 且 Custom App 名稱相同時會互相覆蓋，請關閉其中一版的 TC002 或改名。
- 舊的 TEST 版（分開資料夾之前建置的）把 hooks 與橋接裝在 `AI Status Light/`，正式版會直接視為自己的；新的 TEST 版需要重新安裝 hooks。

### 簽章的限制

designated requirement 只有 bundle ID，重新建置後 macOS 權限可以沿用；代價是任何以同一個 ID 做 ad-hoc 簽章的程式都符合這個條件，可能沿用已授予的權限。ad-hoc 簽章無法證明發行者，要解決需 Developer ID 憑證（改用 cdhash 則每次建置都要重新授權）。只安裝自己建置的版本。

### 輔助使用掃描（選用）

預設關閉：App 不會呼叫 Accessibility API，也不會要求權限，只顯示 ChatGPT／Claude 是否開啟，以及 hooks 與 Codex session 記錄回報的狀態。開啟掃描後，hooks 與 session 記錄仍優先，掃描只在兩者沒有意見時使用。

需要從桌面版聊天視窗判斷狀態時，開啟「使用輔助使用掃描」，按「開啟權限設定」，在「系統設定 → 隱私權與安全性 → 輔助使用」允許 AI Status Light。若狀態沒有立即更新，關閉再重新開啟 App。

- 只讀取聊天輸入框附近控制項的名稱，不讀側欄、對話內容與草稿
- 「Continue／Skip／Review／Confirm／繼續／略過／確認」這類一般按鈕，旁邊有「Deny／Reject／拒絕」等按鈕時才算等待操作

若 macOS 阻止開啟自行簽署的 App，見「建置正式版」的安裝步驟。

## 狀態 hooks

狀態來源的優先順序是 hooks > Codex session 記錄 > Accessibility。

在 App 的「狀態 hooks」區塊按「安裝」，App 只在按下時修改設定：

- Claude Code：`~/.claude/settings.json`（CLI 與桌面版 Code 分頁）
- Codex：`~/.codex/hooks.json`。安裝後需在 Codex 裡用 `/hooks` 檢視並信任

安裝是附加式的，原有的 hooks 與設定保留（檔案會重新排版、鍵依字母排序），改寫前的內容存成同名的 `.aisl-backup`。「移除」只移除本 App 加入的項目。

hook 腳本與事件檔放在 `~/Library/Application Support/AI Status Light/`（`hook.sh`、`hook-events/`，事件檔權限 0600）。只記錄事件名稱、工具名稱、通知類型、是否中斷與時間，不記錄提示、工具輸入或回覆。設定環境變數 `AI_STATUS_LIGHT_IGNORE` 的行程不會被記錄。

沒有裝 hooks 時，Codex 仍可由 `~/.codex/sessions` 的 rollout 記錄判斷（超過 15 分鐘沒有任何寫入的回合視為結束）。桌面版的一般聊天視窗沒有 hooks，仍靠 Accessibility。

## 診斷輸出

診斷輸出預設關閉，需要除錯時在 App 的「診斷輸出」區塊開啟。

- 檔案位置：`~/Library/Application Support/AI Status Light/diagnostics.json`（權限 0600，目錄 0700）
- 內容只有各 App 的狀態、固定清單內的關鍵字命中（例如 `stop`、`思考`）與本機回合訊號；不寫入按鈕文字、對話標題或任何 Accessibility 原文
- 關閉開關時會刪除該檔案
- App 啟動時會刪除舊版留在 `/tmp` 的診斷檔；升級前請先結束仍在執行的舊版 App，否則舊版會繼續重寫它

## Ulanzi TC002

需求：TC002 使用原廠 App 韌體 1.1.0 或更新版本，並與 Mac 位於可以互通的同一區域網路。

1. 在 App 的「Ulanzi TC002」區塊填入裝置位址，例如 `http://192.168.50.181`。
2. Custom App 名稱保留預設 `ai_status`。
3. 按「測試連線」，確認畫面顯示 TC002 的 App 與 MCU 版本。
4. 按「顯示測試動畫」，App 會建立 `ai_status` 並切換到該畫面。
5. 後續 ChatGPT 或 Claude 狀態改變時，App 只送出一次更新；動畫由 TC002 自己循環播放。

「狀態改變時自動切換」開啟時，每次更新都會切回 `ai_status`；關閉後只更新內容，不打斷你手動切換到時鐘或其他 App。

TC002 輸出只包含 App 名稱、狀態、像素色彩與內嵌動畫，不包含提示或回覆內容。HTTP API 沒有驗證機制，請只在可信任的私人區域網路使用，不要把 TC002 的連接埠暴露到網際網路。

### TC002 顏色

| 狀態 | TC002 顯示 |
|---|---|
| 未開啟 | 深灰 |
| 待命 | 普通樣式：白色圓點。吉祥物樣式：GPT 綠色結形標誌／橘色 Claw 小吉祥物，搭配淡綠狀態點 |
| 生成中 | 藍色呼吸動畫 |
| 等待操作 | 黃色閃爍 |
| 已完成 | 綠色成功動畫，6 秒後回到待命 |
| 錯誤 | 紅色快速閃爍 |
| 無法讀取 | 紫色 |

### 用量條

在 TC002 上，GPT／CLAUDE（吉祥物樣式為 CLAW）各自那半邊最左側會多兩條垂直用量條（5 小時、週額度，由下往上填色，綠／黃／紅對應嚴重度），狀態燈本身大小不變（圖示樣式相同，Claude 那半邊在右側；儀表樣式改為上下兩列的橫向用量條）。App 視窗裡的「ChatGPT 用量」「Claude 用量」面板顯示同樣的資料，附上百分比與重置時間。

用量來自各家官方工具，App 不讀取 Claude 的任何憑證，查詢也不花費額度。面板會顯示資料來源與更新時間；超過 20 分鐘沒更新或視窗已過重置時間會標示「資料已過期」，查詢失敗會寫出原因。

- **ChatGPT**：每 2 分鐘啟動 `codex app-server`，呼叫 `account/rateLimits/read`。失敗時才退回後備：讀取 `~/.codex/auth.json`，呼叫非官方的 `wham/usage` 端點。
- **Claude（主要）**：Claude Code statusline 傳入的 `rate_limits`。需在 App 內按「安裝橋接」，只支援訂閱帳號，且要有回應後才有資料。
- **Claude（補充）**：橋接沒有 10 分鐘內的資料時，執行 `claude -p /usage --safe-mode --no-session-persistence`（至少間隔 15 分鐘，「重新整理」按鈕不受限）。解析的是給人看的文字，Claude Code 改版後可能需要調整；舊版沒有 `--safe-mode` 時會顯示指令執行失敗。

**statusline 橋接**會做的事：把 `~/.claude/settings.json` 的 `statusLine.command` 換成 `~/Library/Application Support/AI Status Light/statusline-bridge.sh`。腳本只把 `rate_limits` 與擷取時間寫到同一資料夾的 `claude-rate-limits.json`（權限 0600），再用相同的輸入執行你原本的 statusline 指令。「移除橋接」會還原原本的設定；安裝與移除時 JSON 的欄位順序與縮排可能改變。

## ESP32 提示燈

韌體範例位於 `esp32/AIStatusLightESP32.ino`，使用：

- ESP32
- 一顆 WS2812／NeoPixel RGB LED
- Arduino IDE 的 `Adafruit NeoPixel` library

修改韌體中的 Wi-Fi 名稱、密碼和 `LED_PIN`，上傳後從序列監控器取得網址，例如：

```text
http://192.168.1.50/state
```

把這個網址貼到 Mac App 的「ESP32 Webhook」欄位。狀態改變時，App 就會通知提示燈。

## 燈號

| 狀態 | 顏色 |
|---|---|
| 未開啟 | 熄滅 |
| 待命 | 白色 |
| 生成中 | 藍色 |
| 等待操作 | 黃色 |
| 已完成 | 綠色，持續 6 秒 |
| 錯誤 | 紅色 |
| 無法讀取 | 紫色 |

## 已知限制

- ChatGPT 或 Claude 改變按鈕名稱後，可能要更新 `StateClassifier.swift` 的關鍵字。
- ChatGPT 與 Claude 的一般聊天、網頁版沒有 hooks 可用，需開啟輔助使用掃描才能從畫面判斷狀態。
- Claude Code 被使用者中斷時不一定會送出事件；「生成中」在 10 分鐘（工具執行中為 60 分鐘）沒有新事件後自動結束。
- 開啟輔助使用掃描時，每 1.25 秒讀一次輸入框附近的控制項（輸入框位置會快取）；正式版可改成 AXObserver 事件驅動。
- 核准卡或錯誤橫幅若不在輸入框附近，或出現時輸入框被整個換掉，輔助使用掃描會偵測不到。
- 不會把對話內容寫入檔案或傳送到 ESP32；Webhook 只包含 App 名稱與狀態。
- TC002 的 HTTP／MQTT Custom App 不會接收實體按鍵事件；按鈕互動需要另外製作 FlyThings 原生 App。

## 編譯檢查

```sh
./scripts/verify.sh
```
