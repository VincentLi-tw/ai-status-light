# Test spec：用量改走官方來源

## 問題

現在的 Claude 用量靠讀 Keychain 的 `Claude Code-credentials`，再送 `max_tokens: 1` 的 Messages 請求讀回應標頭，每次都花額度。ChatGPT 用量只走非官方的 `wham/usage`。改為：

- Claude：statusline bridge 為主，`claude -p /usage` 低頻補資料，移除 probe 與 Keychain 讀取。
- ChatGPT：`codex app-server` 為主，失敗才退回 `wham/usage`。
- UI 顯示資料來源、更新時間、過期標記與分原因的錯誤訊息。

## 介面

`UsageSupport.swift`、`ClaudeUsageReading.swift`、`ClaudeStatuslineBridge.swift`、`ClaudeUsageFetcher.swift`、`CodexAppServerClient.swift`、`ChatGPTUsageFetcher.swift` 只能依賴 Foundation 與 `Models.swift`。

```swift
// Models.swift
enum UsageSource { case statusline, claudeCLI, codexAppServer, whamAPI, unknown }
struct ClaudeUsage  { let fiveHour, weekly: UsageWindow; let fetchedAt: Date; var source: UsageSource = .unknown }
struct ChatGPTUsage { let fiveHour, weekly: UsageWindow; let fetchedAt: Date; var source: UsageSource = .unknown }

// UsageSupport.swift
enum UsageError: Error, Equatable, LocalizedError {
    case toolNotFound(String), notSignedIn, timedOut, network, httpStatus(Int)
    case unrecognizedOutput, noSubscriptionData, processFailed(Int32)
}
enum UsageFreshness { static func isStale(fiveHour:weekly:fetchedAt:now:) -> Bool }

// ClaudeUsageReading.swift
struct ClaudeUsageReading { let fiveHour, weekly: UsageWindow?; let capturedAt: Date; let source: UsageSource }
ClaudeStatuslineParser.parse(_ data: Data) -> ClaudeUsageReading?
ClaudeCLIUsageParser.parse(_ text: String, now: Date) throws -> ClaudeUsageReading
struct ClaudeUsageAccumulator { init(); mutating func apply(_:); var usage: ClaudeUsage? }
ClaudeUsagePolicy.shouldRunCLI(statuslineCapturedAt:lastCLIAttempt:now:manual:) -> Bool

// ClaudeStatuslineBridge.swift
struct ClaudeStatuslineBridge {
    init(settingsURL: URL, supportDirectory: URL)
    var scriptURL, dataURL: URL            // 都在 supportDirectory 內
    func isInstalled() -> Bool; func install() throws; func uninstall() throws
}

// ClaudeUsageFetcher.swift
ClaudeUsageFetcher(executableURL: URL?, workingDirectory: URL, timeout: TimeInterval).fetchUsage() async throws -> ClaudeUsageReading

// CodexAppServerClient.swift
CodexAppServerClient(executableURL: URL?, timeout: TimeInterval).fetchUsage() async throws -> ChatGPTUsage
CodexAppServerClient.parseRateLimits(_ result: [String: Any], now: Date) throws -> ChatGPTUsage

// ChatGPTUsageFetcher.swift
ChatGPTUsageFetcher(homeDirectory: URL, session: URLSession, appServer: CodexAppServerClient?).fetchUsage()
```

與預定介面的差異：名稱與簽章沒有改。只明確化兩點：`ClaudeUsageReading` 使用 memberwise init（參數順序如上），`ClaudeUsageAccumulator` 有無參數 init。

## 行為規則（測試依此判定）

原需求沒寫清楚、由測試端決定的項目標 **（假設）**，要改就同步改測試。

- **statusline 視窗**：`used_percentage`（四捨五入）與 `resets_at` 兩者都是數字才算有這個視窗；字串、布林、null 都不算。兩個視窗都沒有，或缺 `captured_at`，回傳 nil。
- **bridge**：
  - 安裝後的 `statusLine.command` 由 `/bin/sh -c` 執行；App 目錄路徑含空白與單引號。
  - 執行環境只保證 `PATH=/usr/bin:/bin`。
  - 資料檔在指令結束前寫好，格式 `{"captured_at":<epoch>,"rate_limits":<原物件>}`。
  - stdin 沒有頂層 `rate_limits`（或不是合法 JSON）時不寫，也不蓋掉舊資料。
  - 原本沒有 statusLine 時不輸出任何內容、exit 0 **（假設）**。
  - 移除時若使用者已自行換掉 statusLine，不覆蓋它 **（假設）**。
  - `statusLine` 不是物件時視為無效設定，拒絕安裝 **（假設）**。
- **CLI 解析**：只認 `Current session:` 與 `Current week (all models):`。沒有年份的日期取最接近 now 的年份。任一視窗解析到就回傳；都沒有丟 `unrecognizedOutput`；含 `Not logged in` 丟 `notSignedIn`。
- **合併**（逐視窗判斷）：

| 新讀數 | 與既有視窗的關係 | statusline | CLI |
|---|---|---|---|
| `capturedAt` 較舊 | 任何 | 忽略 | 忽略 **（假設）** |
| 較新 | 重置時間早超過 5 分鐘（舊視窗） | 忽略 | 覆蓋 |
| 較新 | 相差 ≤ 5 分鐘，百分比較低 | 忽略 | 覆蓋 |
| 較新 | 相差 ≤ 5 分鐘，百分比相同或較高 | 覆蓋 | 覆蓋 |
| 較新 | 重置時間晚超過 5 分鐘（新視窗） | 覆蓋 | 覆蓋 |
| 缺某視窗 | — | 保留前值 | 保留前值 |

  `fetchedAt` 與 `source` 取最後一筆「至少有一個視窗被接受」的讀數；整筆被忽略時不變 **（假設）**。

- **Policy**：
  - statusline 資料年齡 ≤ 600 秒時不跑。
  - 距上次嘗試 < 900 秒時不跑。
  - `manual == true` 一律跑，兩個限制都略過（已定案）。
- **fetcher**：
  - `executableURL` 為 nil 或檔案不存在丟 `toolNotFound("claude"/"codex")`。
  - 逾時丟 `timedOut`，子程序要結束且回收（忽略 SIGTERM 的也一樣）。
  - 非 0 結束丟 `processFailed(code)`；輸出（stdout 或 stderr）含 `Not logged in` 丟 `notSignedIn`。
  - 執行 `claude` 時環境變數 `AI_STATUS_LIGHT_IGNORE` 必須非空（例如 `1`）。這是 hooks-state 的契約：hook.sh 看到它非空就不寫事件，否則查用量會被記成一次對話狀態。
- **app-server**：
  - 參數為 `app-server`；訊息順序 `initialize`（含 `clientInfo.name/version`）→ `initialized`（無 id）→ `account/rateLimits/read`。id 用整數。
  - 成功、失敗都要結束子程序。
  - error 訊息含 `authentication` 視為 `notSignedIn` **（假設，未對真實 codex 驗證）**。
  - 缺一個視窗時該視窗為 0%、`resetsAt = now`（已定案：代表重置時間未知）；300 與 10080 都沒有時丟 `unrecognizedOutput`。
- **wham**：401／403 → `notSignedIn`；其他非 200 → `httpStatus`；URL 逾時 → `timedOut`；其他連線錯誤 → `network`；無法解析 → `unrecognizedOutput`；沒有 `auth.json` → `notSignedIn` 且不送請求。
- **過期**：`now - fetchedAt > 1200` 秒，或任一視窗 `resetsAt` 已過。剛好等於重置時間不測。
  例外（已定案）：`resetsAt == fetchedAt` 代表重置時間未知，不因此過期，UI 顯示「重置時間未知」；年齡限制照常適用。逐視窗合併之後仍須成立。
- **錯誤訊息**：八種各不相同；只有 `notSignedIn` 可以出現「登入」；`toolNotFound`、`httpStatus`、`processFailed` 要帶名稱或代碼。

## 測試案例

全部在 `Tests/OfficialUsageVerification/main.swift`。
共同前置條件：每案自建暫存目錄；「假 claude／codex」是寫在該目錄的 shell script。
共同步驟：`./scripts/verify.sh`。下表的步驟欄只寫該案特有動作。

| ID | 前置條件 | 步驟 | 預期結果 | 測試函式 |
|---|---|---|---|---|
| SL-01 | 完整 bridge JSON | parse | 兩視窗、capturedAt、`.statusline` | `testStatuslineFull` |
| SL-02 | 只有一個視窗 | parse 兩種 | 另一個為 nil | `testStatuslineSingleWindow` |
| SL-03 | 欄位缺少 | parse 各組合 | nil | `testStatuslineMissingFields` |
| SL-04 | 型別錯誤 | parse 各組合 | 壞的視窗 nil，好的保留 | `testStatuslineWrongTypes` |
| SL-05 | 空、截斷、非 JSON、二進位 | parse | nil，不當掉 | `testStatuslineBrokenJSON` |
| BR-01 | 有假的原指令與 padding | 安裝後執行 | stdin／stdout／stderr 逐位元組相同，padding 保留 | `testBridgePassthrough` |
| BR-02 | 原指令 exit 1／3／127／255 | 執行 | exit code 相同 | `testBridgeExitCodes` |
| BR-03 | stdin 為全部位元組值、300 KB、空、換行 | 執行 | 原樣透傳，不被 shell 解讀 | `testBridgeBinaryStdin` |
| BR-04 | stdin 含哨兵字串 | 執行 | 只有兩個 key；支援目錄、TMPDIR、HOME 找不到哨兵 | `testBridgeStoresOnlyRateLimits` |
| BR-05 | 無頂層 `rate_limits`、巢狀或字串假冒、壞 JSON | 執行 | 不建檔、不蓋掉舊檔，仍透傳 | `testBridgeNoRateLimitsKeepsOldData` |
| BR-06 | umask 022、既有 0644 | 執行兩次 | 0600 | `testBridgeDataPermissions` |
| BR-07 | 無 statusLine／無 settings.json | 安裝、執行、移除 | 無輸出、有資料檔；移除後無 statusLine | `testBridgeWithoutOriginal` |
| BR-08 | 已安裝 | 再裝兩次（含新 instance） | 指令不變，原指令只跑一次，可還原 | `testBridgeReinstall` |
| BR-09 | 有原設定 | 安裝、移除兩次 | 設定與原本相同 | `testBridgeUninstallRestores` |
| BR-10 | 安裝後使用者換掉 statusLine | 移除、重裝 | 不覆蓋；重裝包裝新指令 | `testBridgeUninstallKeepsUserReplacement` |
| BR-11 | 五種無效 settings.json | 安裝、移除 | 丟錯，位元組不變，無 script | `testBridgeInvalidSettings` |
| BR-12 | hooks、permissions、env 等，檔案 0600 | 安裝、移除 | 其他 key 與權限不變 | `testBridgeKeepsOtherKeys` |
| BR-13 | settings.json 是符號連結 | 安裝 | 連結保留，寫到目標 | `testBridgeSymlinkedSettings` |
| BR-14 | 指令含空白、引號、管線、`$VAR` | 安裝、執行、移除 | 輸出同原指令，指令逐字還原 | `testBridgeComplexCommand` |
| CP-01 | 實測文字 | parse | 18／21、台北時間、`.claudeCLI` | `testCLIRealOutput` |
| CP-02 | 前後雜訊、CRLF、Opus 週行 | parse | 不受干擾 | `testCLINoiseLines` |
| CP-03 | 洛杉磯時區、12am、12:05pm | parse | 時間正確 | `testCLITimeZone` |
| CP-04 | 年底與剛過年 | parse | Jan 2, 2027 正確；不跳錯年 | `testCLIYearRollover` |
| CP-05 | 只有 session 或只有 week | parse | 另一個 nil | `testCLIMissingWindow` |
| CP-06 | 無法辨識的輸出 | parse | `unrecognizedOutput` | `testCLIUnrecognized` |
| CP-07 | 未登入文字 | parse | `notSignedIn` | `testCLINotSignedIn` |
| MG-01 | 空 accumulator | 分兩次給單一視窗 | 兩個都有才非 nil | `testMergeNeedsBothWindows` |
| MG-02 | 40／50 | 較高、相同 | 覆蓋 | `testMergeNewerHigher` |
| MG-03 | 40／50 | `capturedAt` 較舊 | 忽略 | `testMergeOlderReadingIgnored` |
| MG-04 | 40／50 | statusline 舊視窗（含差 301 秒） | 忽略 | `testMergeStatuslineOlderWindow` |
| MG-05 | 40／50 | 同視窗（0、±1、±300 秒）較低 | 忽略 | `testMergeStatuslineSameWindowLower` |
| MG-06 | 40／50 | 新視窗（301 秒起）較低 | 覆蓋 | `testMergeStatuslineNewerWindowLower` |
| MG-07 | 40／50 | CLI 較低、舊視窗 | 覆蓋 | `testMergeCLIOverrides` |
| MG-08 | 40／50 | 單視窗、空讀數 | 與前值合併 | `testMergeSingleWindow` |
| MG-09 | 40／50 | 一個被拒、一個接受 | 逐視窗合併 | `testMergePerWindow` |
| PO-01 | 無任何資料 | 呼叫 | 跑 | `testPolicyNoData` |
| PO-02 | statusline 0／599／600／601 秒 | 呼叫 | 只有 601 跑 | `testPolicyStatuslineBoundary` |
| PO-03 | 上次嘗試 0／899／900／901 秒 | 呼叫 | ≥900 才跑 | `testPolicyAttemptBoundary` |
| PO-04 | manual | 呼叫 | 一律跑 | `testPolicyManual` |
| CF-01 | 假 claude 印實測文字並讀 stdin | fetch | 數值正確；參數恰為 `-p /usage --safe-mode --no-session-persistence`；cwd 正確 | `testClaudeFetcherSuccess` |
| CF-02 | 假 claude 卡住（含忽略 SIGTERM） | timeout 1 秒 | `timedOut`，子程序已回收 | `testClaudeFetcherTimeout` |
| CF-03 | nil／不存在 | fetch | `toolNotFound("claude")` | `testClaudeFetcherNotFound` |
| CF-04 | exit 7 | fetch | `processFailed(7)` | `testClaudeFetcherExitCode` |
| CF-05 | 未登入（stdout、stderr、exit 0） | fetch | `notSignedIn` | `testClaudeFetcherNotSignedIn` |
| CF-06 | 亂碼輸出；400 KB stderr | fetch | `unrecognizedOutput`；不死鎖 | `testClaudeFetcherUnrecognizedAndLargeStderr` |
| CF-07 | 假 claude 記下收到的 `AI_STATUS_LIGHT_IGNORE`；測試程序先 `unsetenv` | fetch | 值非空 | `testClaudeFetcherSetsIgnoreVariable` |
| CX-01 | 假 codex（未初始化就 read 會回錯） | fetch | 順序、參數、clientInfo 正確；子程序結束 | `testCodexMessageOrder` |
| CX-02 | 穿插通知、無關 id、雜訊、回應分兩段寫 | fetch | 取到正確回應 | `testCodexInterleavedNotifications` |
| CX-03 | 回應後不退出 | fetch | 立即回傳並殺掉 | `testCodexKillsLingeringServer` |
| CX-04 | 實測 result | parse | 0／5，`fetchedAt = now` | `testCodexParseMeasured` |
| CX-05 | 兩視窗順序對調 | parse | 依 duration 對應 | `testCodexParseSwapped` |
| CX-06 | 缺視窗、缺 `resetsAt` | parse | 0%、now | `testCodexParseMissingWindow` |
| CX-07 | 未知 duration、結構錯誤 | parse | 不誤植；全無時 `unrecognizedOutput` | `testCodexParseUnknownDuration` |
| CX-08 | 回 JSON-RPC error | fetch | 驗證錯誤為 `notSignedIn`，其他不是；子程序結束 | `testCodexErrorResponse` |
| CX-09 | read 後沉默（含忽略 SIGTERM） | timeout 1 秒 | `timedOut`，子程序已回收 | `testCodexTimeout` |
| CX-10 | 找不到；啟動即 exit 3（重複 5 次） | fetch | `toolNotFound`、`processFailed(3)`，不因 SIGPIPE 當掉 | `testCodexNotFoundAndEarlyExit` |
| GF-01 | 假 app-server 成功 | fetch | 不呼叫 wham | `testChatGPTPrefersAppServer` |
| GF-02 | app-server 失敗／不存在／逾時／nil | fetch | 退回 wham（stub）；閒置帳號仍 0% | `testChatGPTFallsBackToWham` |
| GF-03 | wham 各種失敗 | fetch | 依原因丟對應 `UsageError` | `testChatGPTErrorsByCause` |
| GF-04 | 兩者都失敗 | fetch | `UsageError`，訊息不含 token | `testChatGPTBothFailNoTokenLeak` |
| FR-01 | 資料年齡 0／1199／1200／1201 秒 | isStale | 只有 1201 過期 | `testFreshnessAge` |
| FR-02 | 任一視窗已重置 | isStale | 過期 | `testFreshnessReset` |
| ER-01 | 八種錯誤 | 取訊息 | 各不相同，只有未登入提「登入」 | `testErrorMessages` |
| ST-01 | 原始碼 | 掃描 | 無 `max_tokens`、`/v1/messages`、`anthropic-ratelimit`、`anthropic-beta` | `testNoMessagesProbe` |
| ST-02 | 原始碼 | 掃描 | 無 `Claude Code-credentials`、`SecItemCopyMatching`、`kSecClass`、`import Security` | `testNoKeychainAccess` |
| ST-03 | 原始碼 | 掃描 | `AppMonitor` 接上新元件 | `testMonitorWiring` |
| ST-04 | 原始碼 | 掃描 | `DashboardView` 有來源、更新時間、`UsageFreshness.isStale`，無舊文案 | `testDashboardShowsSourceAndStaleness` |
| FR-03 | 重置時間未知 | isStale | 新資料不過期；超過 1200 秒仍過期 | `testFreshnessUnknownReset` |
| MG-10 | 5h 重置未知 | 再套用只有週視窗的讀數 | 不因此過期 | `testMergeUnknownResetSurvivesPartialReading` |
| MG-11 | statusline 之後套用只有 5h 的 CLI | 再套用同一份 statusline | `fetchedAt`、`source` 不倒退 | `testMergeReappliedFileKeepsNewerTimestamp` |
| BR-15 | stdin 多處含 JSON null | 執行 | 透傳且資料檔正確（macOS 13／14 也要跑） | `testBridgeNullValues` |
| BR-16 | 安裝後支援目錄被刪 | 重裝、移除 | 移除成功，不再指向橋接 | `testBridgeUninstallAfterSupportFilesLost` |
| TL-01 | 登入 shell 的 profile 留下背景工作（用 `ZDOTDIR` 隔離） | locate 不存在的工具 | 7 秒內回傳 nil | `testToolLocatorBackgroundJobInProfile` |
| CF-08 | 大輸出、分段慢輸出、CRLF、孫行程佔住輸出、輸出一半就關閉 | fetch | 正確解析或 `unrecognizedOutput`，不等孫行程 | `testClaudeFetcherAwkwardOutput` |
| CX-11 | CRLF、大量通知、超長行、大量 stderr、無止盡輸出、回一半就關閉 | fetch | 正確或依原因失敗，子程序回收 | `testCodexAwkwardOutput` |
| MG-12 | 5h 重置未知 | 多輪只有週視窗的讀數交錯、舊讀數重套、未知與已知互換 | 未知維持未知；真實重置時間照常過期；無新資料按年齡過期 | `testMergeUnknownResetInterleaved` |
| TL-02 | profile 大量輸出、背景工作、卡住 | locate | 上限內返回；暫存檔 0600 且清掉 | `testToolLocatorOutputFile` |
| GF-05 | 沒有 auth.json | app-server 各種失敗 | 顯示 app-server 的原因，不送請求 | `testChatGPTAppServerCauseWithoutCredentials` |
| BR-17 | 備份遺失或損壞 | 移除 | 回傳 false，橋接移除，其他 key 保留 | `testBridgeUninstallReportsLostBackup` |
| BR-18 | 懸空符號連結（絕對、相對） | 安裝 | 連結保留，寫到目標 | `testBridgeDanglingSymlink` |
| BR-19 | 腳本等待 stdin | 送 SIGTERM | exit 1、不執行原指令、不留暫存檔 | `testBridgeTermStops` |
| CP-08 | 帶 ANSI 色碼 | parse | 正確解析 | `testCLIColourCodes` |
| CX-12 | codex exit 0 未回覆 | fetch | `unrecognizedOutput` | `testCodexExitWithoutReply` |

## 邊界情況

已涵蓋：見上表（分鐘邊界、跨年、時區、部分視窗、二進位 stdin、大量輸出、忽略 SIGTERM、子程序早退、符號連結、路徑含引號）。

實作者注意：在 async context 呼叫 `Process.waitUntilExit()` 可能永遠不返回（驗證測試時實際遇到，GF-04 掛住）。請用 `terminationHandler` 或輪詢。

## 測試方式與隔離

- 不新增 `testTarget`，沿用既有的 `swiftc` 加 `main.swift`：現有 target 是 executable，改用 XCTest 要動專案結構。
- `verify.sh` 最後一段以 `env -i`（隔離的 HOME、CFFIXED_USER_HOME、TMPDIR、`PATH=/usr/bin:/bin`）加 `sandbox-exec` 執行測試；禁止網路、真實 `~/.claude`、`~/.claude.json`、`~/.codex`、Keychain，以及 `/opt/homebrew`、`/usr/local`、`~/.local` 下的執行檔。編譯步驟不在沙盒內。
- HTTP 只用 `URLProtocol` stub。不使用 `UserDefaults`。
- 每案有 60 秒看門狗；觸發時整個 binary 結束，之後的案例不會跑。

## 本次不測

- 真實的 `claude`、`codex`、網路與 wham 回應；假 script 只模擬上面列出的格式。
- SwiftUI 畫面與 `AppMonitor` 執行期行為（計時器、手動重新整理、安裝／移除按鈕、錯誤訊息顯示）。ST-03、ST-04 只確認接線字串存在，請另外實機驗收。
- GUI App 實際找到哪個 `claude`／`codex`（常見路徑與 login shell；只有 TL-01 測 login shell 卡住），以及 `workingDirectory` 的實際位置。
- `noSubscriptionData` 何時丟出（沒有實測輸出），只測訊息。
- 沒有日期的重置時間（例如只寫 `resets 7:50pm`）。
- 同時多個 Claude session 寫資料檔、磁碟滿、`settings.json` 安裝途中被別人改寫、專案層級 `.claude/settings.json` 蓋掉 statusLine。
- TC002 上的過期標示。
