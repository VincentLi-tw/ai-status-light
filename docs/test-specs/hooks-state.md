# Test spec：狀態 worker（hooks 與 Codex rollout）

## 問題

目前狀態靠 AX 加上直接讀 ChatGPT 的 sqlite、Claude 的 leveldb。要改成用 Claude Code 與 Codex 的 hooks（主要）和 Codex rollout 檔（備援）判斷，AX 只在兩者沒意見時使用。

## 介面

新檔 `Sources/AIStatusLight/{SessionSignal,SessionStateResolver,HookInstaller,HookEventStore,CodexRolloutReader}.swift`，只能依賴 Foundation 與 `Models.swift`（測試只編譯這六個檔）。型別、簽名與規則照開發者的契約，沒有改任何簽名。

### 本 spec 對契約的補充與解讀（要改請連測試一起改）

| # | 解讀 | 影響的案例 |
|---|---|---|
| A1 | 逾時與 30 秒窗都含端點：`age <= 上限` 仍算有效，超過才算逾時 | RS-01、RS-02 |
| A2 | 逾時結束者的 30 秒窗從「逾時那一刻」起算 | RS-01 |
| A3 | `failed` 超過 60 秒也視為逾時結束：`.ended(completed: false)` 30 秒，之後 `.none` | RS-01 |
| A4 | codex 的 `Stop` 即使因忽略變數或 session_id 不合法而不寫檔，仍印 `{}` | SH-08 |
| A5 | `rescanInterval` 只限制「找新檔案」；已知檔案每次呼叫都反映附加內容。時間以 `signals(now:)` 的 `now` 為準 | RR-07、RR-09 |
| A6 | `"hooks": null` 不是物件，要 throw | IN-10 |
| A7 | **新增要求**：`.aisl-backup` 的權限與原檔相同（設定檔可能含 token） | IN-12 |
| A8 | 既有的 0755 事件目錄、0644 事件檔，下次寫入後收緊 | SH-11 |

`SessionStateResolver` 的呼叫端注意：`SourceOpinion.none` 和 `Optional.none` 同名，寫 `.none` 時型別若是 `SourceOpinion?` 會得到 nil。請寫全名。

## 案例

除接線檢查外，每條案例的共同前置條件：全新的暫存目錄（含假的 home、`Application Support/AI Status Light`、TMPDIR），只用假資料。Resolver 案例用固定的 `now` 和手工建立的 `SessionSignal`，「age」指 `now - lastActivity`。hook.sh 案例先 `install` 並確認 `hook.sh` 存在，再用 `/bin/sh` 餵 stdin，環境從零建立（`HOME` 在暫存目錄）。

### HookInstaller

| ID | 前置條件 | 步驟 | 預期結果 | 測試函式 |
|---|---|---|---|---|
| IN-01 | 無 | 讀路徑屬性、`events(for:)`、`AgentTool` | 路徑與事件清單照契約；`codex.app == .chatGPT` | `IN01_pathsAndEventLists` |
| IN-02 | 沒有設定檔 | 各工具 `install` | 只有 `hooks`；每個事件一個 group、一個 hook，欄位只有 type/command/timeout；指令字串完全相符；timeout 5（codex 的 Interrupt、SessionEnd 為 3）；不動另一個工具的檔 | `IN02_freshInstallWritesContractFormat` |
| IN-03 | 設定檔含其他鍵與別人的 hooks（fixtures） | `install` | 原內容與順序不變，我們的 group 附加在後 | `IN03_installKeepsOtherSettingsAndHooks` |
| IN-04 | 同上 | `install` 三次 | 每個事件只有一份，內容與第一次相同 | `IN04_repeatedInstallDoesNotDuplicate` |
| IN-05 | 同上 | `install` 後 `uninstall` | JSON 與原本完全相同 | `IN05_uninstallRestoresOtherContent` |
| IN-06 | 沒有檔，或只有其他鍵 | `install` 後 `uninstall` | 變空的 group、event、`hooks` 清掉；其他鍵保留 | `IN06_uninstallRemovesEmptiedStructures` |
| IN-07 | 舊路徑的自家指令，與別人的指令同一個 group；另有原本就空的 event | `uninstall` | 只移除含 `AI Status Light/hook.sh` 的；`/opt/other/hook.sh` 與原本的空陣列保留 | `IN07_uninstallOnlyRemovesOwnCommands` |
| IN-08 | 各種狀態 | 查 `isInstalled` | 沒檔、只有別人的、移除後、非法 JSON 為 false；安裝後為 true；兩工具獨立 | `IN08_isInstalledFollowsState` |
| IN-09 | codex 沒有設定檔 | `uninstall` | 不建立檔案、不 throw | `IN09_uninstallWithoutConfigCreatesNothing` |
| IN-10 | 13 種非法內容 × 兩工具 | `install`、`uninstall` | 都 throw；byte 與 mtime 不變 | `IN10_invalidConfigThrowsAndIsUntouched` |
| IN-11 | 有既有設定檔 | `install`、`uninstall` | 每次改寫前的內容存在 `<檔名>.aisl-backup` | `IN11_backupHoldsThePreviousContent` |
| IN-12 | 原檔 0600／0640／0644 | `install`、`uninstall` | 原檔權限不變；備份權限相同 | `IN12_permissionsArePreserved` |
| IN-13 | 沒有設定檔也沒有上層目錄 | `install` | 建立檔案，權限 0600 | `IN13_newConfigIs0600` |
| IN-14 | 設定檔是絕對或相對 symlink | `install`、`uninstall` | 寫到目標，link 與目標權限不變 | `IN14_symlinkedConfigWritesToTarget` |
| IN-15 | 路徑含空格與單引號 | `install` 後用 `sh -c` 執行寫入的指令 | exit 0、寫出事件檔 | `IN15_pathsWithSpacesAndQuotesRunUnderShC` |
| IN-16 | 安裝後刪掉 `hook.sh` | `sh -c` 執行指令 | exit 0、stdout 空 | `IN16_commandIsSilentWhenScriptIsGone` |

### hook.sh

| ID | 前置條件 | 步驟 | 預期結果 | 測試函式 |
|---|---|---|---|---|
| SH-01 | 已安裝 | 每個事件餵一次含全部欄位的輸入 | 值正確、`time` 為 epoch 秒、沒有多餘的鍵 | `SH01_recordsOnlyTheAllowedFields` |
| SH-02 | `hook-input-sentinel.json`：哨兵字串，且巢狀的假欄位排在真欄位前面 | 執行 | 取頂層欄位；整個沙盒（事件檔、暫存檔、檔名）找不到哨兵 | `SH02_neverStoresConversationContent` |
| SH-03 | 已安裝 | 餵超過 4 MB 的輸入 | 3 秒內完成、記錄正確、不含內容 | `SH03_largeInputIsHandledQuickly` |
| SH-04 | 已安裝，先確認 128 字元等合法 id 可寫 | 餵 `../`、空字串、長度 129、斜線、空白、點、換行、中文、shell 字元、null、數字、缺欄位 | 沙盒不多任何檔案；exit 0、stdout 空 | `SH04_sessionIDIsValidated` |
| SH-05 | 已安裝，先寫一筆 PermissionRequest | 餵 7 種記錄類型與其他類型、空字串、null | 7 種有寫；其他不建立也不覆蓋 | `SH05_notificationTypesAreFiltered` |
| SH-06 | 已安裝 | 設 `AI_STATUS_LIGHT_IGNORE` 為空、`1`、`0`、`false`、`a b` | 空值照寫；非空不寫、exit 0 | `SH06_ignoreVariableSuppressesWrites` |
| SH-07 | 已安裝 | 三個選填欄位為 null | 寫出、不變成字串 "null"，store 讀成 working | `SH07_nullValuesAreAccepted` |
| SH-08 | 已安裝 | 各事件、未知事件、空／壞／非物件 stdin | 一律 exit 0；stdout 空，只有 codex `Stop` 印 `{}`（含 A4） | `SH08_exitStatusAndStdout` |
| SH-09 | 事件目錄位置是一般檔 | 執行 | exit 0、stdout 空、不刪該檔 | `SH09_unwritableEventsDirectoryStillExitsZero` |
| SH-10 | 已有事件檔與 hard link 見證 | 覆寫；再並行 20 次 | 舊 inode 不變、新內容完整、不殘留暫存檔 | `SH10_writesAtomically` |
| SH-11 | umask 0 | 新建；再把目錄改 0755、檔改 0644 後覆寫 | 檔 0600、目錄 0700 | `SH11_permissions` |
| SH-12 | 兩工具都安裝 | hook.sh 寫入後用 `HookEventStore` 讀 | phase、session、toolPending 正確 | `SH12_scriptOutputIsReadByTheStore` |

### HookEventStore

| ID | 前置條件 | 步驟 | 預期結果 | 測試函式 |
|---|---|---|---|---|
| ES-01 | 手寫事件檔 | 表格：每個事件、通知類型、提問工具、`is_interrupt` × 兩工具 | 照契約的對應表；`toolPending` 只有一般 PreToolUse 為 true（提問工具不檢查） | `ES01_eventToPhaseTable` |
| ES-02 | UUID 與含 `-` 的 session | `signals()` | tool、session 正確；`eventDate == lastActivity == time`（整數與小數） | `ES02_datesAndSessionNames` |
| ES-03 | 目錄不存在；壞檔、暫存檔、隱藏檔、未知事件、未知工具、缺 time | `signals()` | 只回傳唯一的好檔 | `ES03_badFilesAreIgnored` |
| ES-04 | 一舊一新（`time` 與 mtime 一致） | `prune(olderThan:)` | 只刪舊的；目錄不存在不當掉 | `ES04_pruneRemovesOnlyOldEvents` |

### CodexRolloutReader

| ID | 前置條件 | 步驟 | 預期結果 | 測試函式 |
|---|---|---|---|---|
| RR-01 | 單一 rollout | 三種生命週期事件 | phase、session、`eventDate`=行時間、`lastActivity`=mtime | `RR01_lifecycleEventsMapToPhases` |
| RR-02 | 多個事件 | 讀取 | 取最後一個生命週期事件 | `RR02_lastLifecycleEventWins` |
| RR-03 | meta 只有 `id` | 讀取 | session = id | `RR03_sessionFallsBackToID` |
| RR-04 | 多層日期目錄與不相干檔名 | 讀取 | 只讀 `rollout-*.jsonl`；目錄不存在回傳空 | `RR04_searchesRecursivelyForRolloutFilesOnly` |
| RR-05 | `rollout-decoys.jsonl` | 讀取 | 內文、非 event_msg、巢狀字樣不誤判 | `RR05_textMentioningEventsIsNotMisread` |
| RR-06 | 200 KB 的 meta 行、事件後超過 7 MB（含單行 3 MB） | 讀取 | 仍找到事件與 session | `RR06_findsEventFarFromTheEndOfALargeFile` |
| RR-07 | 已讀過一次 | 附加完成事件，再附加非生命週期行 | phase 更新；`lastActivity` 跟著 mtime | `RR07_appendedContentUpdatesTheState` |
| RR-08 | 檔尾是半行 | 讀取；補完該行再讀 | 先忽略，補完後生效 | `RR08_halfLinesAreIgnored` |
| RR-09 | interval 100 | 加新檔，於 +99、+101 秒讀 | +99 看不到，+101 看得到 | `RR09_noNewScanWithinTheInterval` |
| RR-10 | mtime 為 86399／86400／86401 秒前 | 讀取 | 前兩者回傳，最後不回傳 | `RR10_onlyFilesWithin24Hours` |
| RR-11 | 無生命週期、空檔、只有 meta，加一個正常檔 | 讀取 | 只回傳正常檔 | `RR11_filesWithoutLifecycleEventsReturnNothing` |

### SessionStateResolver

| ID | 步驟 | 預期結果 | 測試函式 |
|---|---|---|---|
| RS-01 | age = 0、上限−1、上限、上限+1、+29、+30、+31；hooks working 600、toolPending 3600、rollout working 900、waiting 3600、failed 60 | 到上限前 active；其後 `.ended(false)` 30 秒；之後 `.none` | `RS01_timeoutBoundaries` |
| RS-02 | finished、interrupted，age 0／29／30／31／3600，兩來源 | 30 秒內 `.ended(true/false)`，之後 `.none` | `RS02_terminalEventsLastThirtySeconds` |
| RS-03 | `eventDate` 與 `lastActivity` 差很多 | 只看 `lastActivity` | `RS03_ageIsMeasuredFromLastActivity` |
| RS-04 | rollout−hook 的 `eventDate` 差 −60／0／4／5／6／60 秒 | 大於 5 秒才用 rollout | `RS04_hooksBeatRolloutUnlessRolloutIsMoreThanFiveSecondsNewer` |
| RS-05 | hook working／toolPending／waiting 在逾時前後 1 秒，rollout 較舊但仍有活動 | 未逾時用 hook，逾時改看 rollout | `RS05_expiredHookFallsBackToRollout` |
| RS-06 | hook 已終結，rollout 殘留 working | 30 秒內 `.ended`，之後 `.none`，不退回 rollout | `RS06_hookTerminalOverridesStaleTaskStarted` |
| RS-07 | 不同 session、不同工具同名 session | 以 (tool, session) 分開；依 app 輸出；沒資料為缺或 `.none` | `RS07_sessionsAreKeyedByToolAndSession` |
| RS-08 | 同 app 多個 session，正反順序 | error > needsAttention > generating；active 蓋過終結 | `RS08_activeSessionsUseHighestPriority` |
| RS-09 | 多個終結，正反順序 | 最近的決定 `completed`；過窗的不算 | `RS09_latestEndDecidesCompletion` |
| CB-01 | `.active(7 種)` × AX 7 種 | `(s, false)` | `CB01_activeBeatsAccessibility` |
| CB-02 | `.ended(true/false)` × AX 7 種 | AX 為 generating／needsAttention／error 用 AX，否則 idle；`suppress = !completed` | `CB02_endedKeepsOnlyBusyAccessibility` |
| CB-03 | `.none` × AX 7 種 | `(AX, false)` | `CB03_noOpinionFollowsAccessibility` |

### 接線（原始碼檢查，略過整行註解）

| ID | 步驟 | 預期結果 | 測試函式 |
|---|---|---|---|
| WR-01 | 讀 `AppMonitor.swift` | 不再出現兩個 LocalState；使用 `HookEventStore`、`CodexRolloutReader`、`SessionStateResolver.opinions`、`.combine(`、`suppressCompletion` | `WR01_appMonitorUsesTheNewSources` |
| WR-02 | 掃描所有 Sources 的 `.install(` 呼叫鏈 | 至少有一個呼叫；只從 `HooksPanel` 所在檔觸發；`init`、`onAppear`、`.task`、`refresh`、`timerFired` 到不了；面板有 `Button` | `WR02_installOnlyFromTheInstallButton` |
| WR-03 | 讀 `DashboardView.swift` | 有 `HooksPanel()` | `WR03_dashboardShowsTheHooksPanel` |

### 驗收補充

| ID | 前置條件 | 步驟 | 預期結果 | 測試函式 |
|---|---|---|---|---|
| IN-17 | 設定檔是指向不存在目標的 symlink | `install` | link 仍是 symlink（寫到目標或 throw 皆可） | `IN17_danglingSymlinkIsNotReplaced` |
| SH-13 | 已安裝 | 合法 JSON 的內容欄位含 `\u0000` 或落單 surrogate | 照常記錄；codex `Stop` 仍印 `{}` | `SH13_unusualEscapesStillRecord` |
| SH-14 | 已安裝 | `tool_name` 含 shell／JSON 特殊字元；事件檔、事件目錄換成 symlink | 不執行任何內容、不記 `tool_name`、不寫到沙盒的事件目錄之外 | `SH14_hostileValuesAndLinksStayContained` |
| SH-15 | 已安裝 | 同一 session 並發 80 次不同事件，同時持續讀取 | 讀到的一定是完整記錄；不殘留暫存檔 | `SH15_concurrentMixedEventsNeverCorrupt` |
| RR-12 | 32 MB rollout，生命週期事件在開頭 | 首次讀取，再附加並讀取 200 次 | 首讀 < 3 秒、200 次 < 2 秒 | `RR12_multiMegabyteFilesStayFast` |

## 測試方式

- 檔案：`Tests/HookStateVerification/`（`main.swift`、`Fixtures/`）。
- 執行：`./scripts/verify.sh`。
- 隔離：測試只寫自己的暫存目錄；hook.sh 的環境從零建立；`verify.sh` 另外把整個測試程式的 `HOME`、`CFFIXED_USER_HOME` 指到暫存目錄，避免有問題的實作碰到真實設定。
- 「沒寫入」類案例都有正向對照，空實作不會通過。原本的 58 條在實作前全部 FAIL；驗收補充是實作後才加的。

## 邊界情況

- 設定檔不存在、空檔、非法 JSON、型別不對、symlink、權限非 0644、路徑含引號與空格。
- hook 輸入巨大、含誘餌欄位、null、非法 session_id、壞 JSON、目錄不可寫、並行寫入。
- rollout 很大、超長單行、半行、內文含事件字樣、超過 24 小時。
- 逾時與 30 秒窗的端點、rollout 恰好晚 5 秒。

## 本次不測

- SwiftUI 實際操作與 `AppMonitor` 執行期行為（含完成提示是否真的被 `suppressCompletion` 擋下、多久呼叫一次 `prune`）。
- 真實 Claude Code、Codex 是否觸發這些事件，以及 Codex 的 hook 信任流程。需要實機驗收。
- `claude -p` 查用量時是否有設 `AI_STATUS_LIGHT_IGNORE`（屬於用量功能那邊）。
- `CLAUDE_CONFIG_DIR`、`CODEX_HOME` 等自訂位置；多個 App 同時改設定檔；磁碟滿。
- 恰好等於 `prune` 截止時間的檔案；同一 session 有多個 rollout 檔。
