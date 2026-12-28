# Test spec：AX 選用（輔助使用掃描預設關閉）

## 問題

現在一啟動就呼叫 Accessibility（AX）。掃描深度 18 實際上只掃到視窗按鈕；加深後又會掃到側欄標題、對話內容與草稿，造成誤判。

## 需求

1. 「使用輔助使用掃描」預設關閉。關閉時完全不呼叫 AX、不要求權限；App 是否開啟仍由 `NSWorkspace` 判斷。App 開著且沒有其他訊號時是 `idle`。
2. 掃描先定位輸入區，只取附近控制項；定位結果快取，失效才重找。
3. 側欄標題、對話內容、草稿中的 `network error`、`發生錯誤`、`正在思考`、`Stop`、`Allow` 不得造成誤判。
4. 等待操作：continue／skip／review／confirm／繼續／略過／確認 需同一範圍內有拒絕類按鈕才算。
5. 生成中：只認固定的停止字詞；語音類的 Stop 不算。
6. 以精確的 bundle ID 或顯示名稱找 App。

## 介面

| 檔案（`Sources/AIStatusLight/`） | 內容 | 依賴限制 |
|---|---|---|
| `AccessibilitySettings.swift` | `AccessibilitySettings` | Foundation |
| `AccessibilityGate.swift` | `AccessibilityBackend`、`AccessibilityGate` | `Models.swift` |
| `ComposerScope.swift` | `UINode`、`ComposerScope<Node>` | Foundation、`Models.swift` |
| `Models.swift` | `AIApp.matches(localizedName:bundleIdentifier:)`（instance method） | — |

```swift
struct AccessibilitySettings {
    static let enabledKey = "accessibilityScanEnabled"
    init(defaults: UserDefaults)
    var isEnabled: Bool { get nonmutating set }          // 沒有值時為 false
}
protocol AccessibilityBackend {
    var isTrusted: Bool { get }
    func requestTrustPrompt()
    func snapshot(for: AIApp, processIdentifier: Int32) -> AccessibilitySnapshot
}
struct AccessibilityGate {
    init(backend: AccessibilityBackend, runningPID: @escaping (AIApp) -> Int32?)
    var enabled: Bool                                    // init 後為 false
    var isTrusted: Bool                                  // 關閉時 false，不碰 backend
    func requestTrustPrompt()                            // 關閉時 no-op
    func snapshot(for: AIApp) -> AccessibilitySnapshot
}
protocol UINode {
    var role: String { get }
    var text: String { get }
    var enabled: Bool? { get }
    var childNodes: [Self] { get }
}
final class ComposerScope<Node: UINode> {
    init()
    func probes(windows: [Node], now: Date) -> [UIProbe]
}
```

### 相對預定介面的補充（沒有改簽章）

- **不需要新的狀態推導函式。** 關閉且 App 開著時，Gate 回傳 `appIsRunning: true, isAccessible: true, probes: []`，沿用現有 `StateClassifier.classify` 就得到 `idle`，本機訊號也照常生效。`isAccessible` 在此代表「不是讀取失敗」。
- App 沒開時回傳 `appIsRunning: false, processIdentifier: nil, probes: []`，不呼叫 `backend.snapshot`。
- 新增接線名稱 `AppMonitor.accessibilityScanEnabled`（`@Published`），UI 綁 `$monitor.accessibilityScanEnabled`。

### 接線（原始碼檢查）

- `AppMonitor` 透過名為 `gate` 的 `AccessibilityGate` 取 `isTrusted`、`requestTrustPrompt()`、`snapshot(for:)`，不直接呼叫 `scanner` 的這三個成員。
- `AccessibilityScanner` 遵從 `AccessibilityBackend`，用 `ComposerScope`。
- 找執行中的 App 用 `matches`，移除 `bundleHints`。
- AX API 只出現在 `AccessibilityScanner.swift`。

## ComposerScope 規則

- **輸入框**：優先 `AXTextArea`；沒有時才用 `AXTextField`，且其 `text` 不含 `search`／`搜尋`（不分大小寫）。
- **排除**：輸入框節點本身與整個子樹。
- **附近**：從輸入框往上找第一個含按鈕的祖先（最多 10 層；不足則到根），再往上 1 層。10 層內沒有按鈕時取到第 11 層。收集時略過不含該輸入框的 `AXList`、`AXScrollArea` 與其他文字輸入子樹。層數以原始節點計算，包裝用的 group 也算一層。
- **兄弟子樹大小限制**：只有輸入框直接父層的子節點不限大小；收集範圍內更高的每一層，超過 80 個節點的兄弟子樹整個略過（`AXList` 等不讀的節點算 1 個、不往下數）。因此超過 80 個節點的核准卡、橫幅或工具列，只要不在直接父層就會漏掉。
- **祖先文字**：祖先節點本身的文字不記錄（區域名稱可能是對話標題）。
- **上限**：單次收集最多 400 個節點；全樹搜尋最多 12,000 個節點、深度 120。
- **沒有按鈕時不得擴大到對話**：輸入框附近沒有按鈕、按鈕搜尋失敗、或寬範圍已被快取時，大型對話仍不得進入 probes（S-17～S-19）。
- **多視窗**：沒有輸入框的視窗不收集。
- **快取**：快取的是位置（含收集層數），不是 probes；每次呼叫都重讀附近控制項。沒有時間期限；收集層數只在重新定位時重算。快取命中時，最外層的大兄弟子樹最多只抽讀約 80 個節點來判斷大小。
- **失效**：以本次傳入的 `windows` 沿快取位置已走不到文字輸入節點（元素消失、role 變空、視窗被換掉）。失效當次立即重找。
- **找不到**：回傳 `[]`，5 秒內不重做全樹搜尋（即使這期間輸入框出現）。

## 判定規則

- 拒絕類：`deny`、`reject`、`don't allow`（含彎引號 `Don’t allow`）、`拒絕`、`不允許`。
- 單獨成立：`allow`、`allow once`、`always allow`、`approve`、`review action`、`run command`、`允許`、`批准`、`核准`、`執行指令`（中文可接短受詞，如「允許一次」）。
- 需搭配拒絕類：`continue`、`skip`、`review`、`confirm`、`繼續`、`略過`、`確認`（含「確認執行」）。
- 拒絕類單獨出現：`idle`。
- **disabled 按鈕一律忽略**：不算動作、不算停止，disabled 的拒絕按鈕也不能讓 Continue 成立。理由：不能按的按鈕代表沒有在等使用者。`enabled == nil` 視為可按（沿用現況）。
- 非按鈕（`AXStaticText` 等）不算動作或拒絕；role 含 `button` 才算。
- 生成中按鈕（去掉前後空白與 ` button` 後綴、不分大小寫、**整串相等**）：`stop`、`stop generating`、`stop response`、`stop streaming`、`stop answering`、`stop responding`、`停止`、`停止生成`、`停止回應`、`停止回答`。其他 `Stop …`（dictation、recording、voice、sharing）不算。另保留舊有的 `cancel generation`、`cancel response`、`取消生成`、`取消回應`，同樣整串相等；單獨的 `Cancel`／`取消`／`Cancel upload` 不算。
- **已知限制**：拒絕類要整串相等。按鈕名稱帶快捷鍵提示（如 `Deny esc`）時認不出拒絕類，旁邊的 `Continue`／`Confirm` 等會判成 `idle`（A-08）；單獨成立的 `Allow …` 不受影響。
- **已知限制**：只靠 help（tooltip）命名的節點，help 含 `Allow …`、錯誤或思考字樣時會誤判。
- **已知限制**：`AXTextField` 型的輸入框，placeholder 含 `search`／`搜尋` 時會被當成搜尋框。`AXTextArea` 不受影響。
- App 比對：bundle ID 整串相等、不分大小寫；顯示名稱整串相等、**分大小寫**、不修剪空白。任一成立即命中。

## Scanner 行為（沒有納入 verify.sh 的自動測試；複驗時以假 AX 函式跑過真實原始碼）

- `UINode.text`：依序取 title、description、placeholder、value、help 中第一個非空且 ≤180 字的值。
- 搜尋根：App 的視窗，加上直接子行程（renderer）。
- 上述根找不到任何 probes 時，以 hit-test 找 `AXWebArea` 當後備，使用另一個 `ComposerScope`。hit-test 每 5 秒最多一輪，中間沿用已找到的 `AXWebArea`；失效後最晚約 10 秒內改用新的。兩個 scope 依 App 保留，pid 改變時重建。
- 多個視窗時，用找到輸入框的那一個（`AXTextArea` 優先）。

## 案例

前置條件共通：不呼叫真實 AX、不碰 `UserDefaults.standard`、不寫真實 Home／Application Support。測試函式都在 `Tests/AXOptionalVerification/main.swift`。「紅燈」欄是實作前的結果；綠的是守住現有行為的回歸案例。

### Gate、設定、狀態推導

Gate 案例用 spy backend 計數 `isTrusted` 讀取、prompt、snapshot。

| ID | 前置條件 | 步驟 | 預期結果 | 測試函式 | 紅燈 |
|---|---|---|---|---|---|
| G-01 | 剛建立的 Gate，App 開著 | 不設 `enabled`，取 snapshot | `enabled` 為 false；執行中；backend 0 次 | `testGateStartsDisabled` | 紅 |
| G-02 | 關閉 | 讀 `isTrusted`，再開啟重讀 | 關閉 false 且 0 次；開啟 true 且讀 1 次 | `testGateDisabledTrustIsFalseWithoutBackend` | 紅 |
| G-03 | 關閉 | `requestTrustPrompt()`，再開啟呼叫 | 關閉 0 次；開啟恰 1 次 | `testGateTrustPrompt` | 紅 |
| G-04 | 關閉、backend 未授權 | 兩個 App 各取 snapshot | 執行中、可讀、pid 正確、probes 空；0 次 | `testGateDisabledSnapshotWithoutBackend` | 紅 |
| G-05 | 開啟 | 取 ChatGPT snapshot | 帶正確 app／pid 呼叫 1 次，結果原樣回傳 | `testGateEnabledSnapshotForwards` | 紅 |
| G-06 | 開啟且掃過一次 | 改為關閉後呼叫三個成員 | 呼叫數不再增加，不留舊 probes | `testGateToggleOffStopsCalls` | 紅 |
| G-07 | ChatGPT 的 `runningPID` 為 nil，開／關各一次 | 取兩個 App 的 snapshot | ChatGPT 未執行、無 pid、不掃描；Claude 執行中 | `testGateAppNotRunning` | 紅 |
| P-01 | 暫存目錄內的獨立 suite | 讀預設、寫開、寫關 | 預設關；值存在 `accessibilityScanEnabled`；跑完清除 | `testSettingsDefaultOffAndPersists` | 紅 |
| D-01 | 關閉、App 開著、無其他訊號 | Gate → `classify` | 兩個 App 都是 `idle`；backend 0 次 | `testStateDisabledRunningIsIdle` | 紅 |
| D-02 | 關閉 | 帶本機訊號 `classify` | `generating`／`needsAttention` 照常 | `testStateDisabledUsesLocalSignals` | 紅 |
| D-03 | 無 pid；另一組開啟但未授權 | `classify` | `notRunning`；`inaccessible` | `testStateNotRunningAndUntrusted` | 紅 |

### ComposerScope（假 `UINode` 樹）

| ID | 前置條件 | 步驟 | 預期結果 | 測試函式 | 紅燈 |
|---|---|---|---|---|---|
| S-01 | 深度 40、80 的樹 | 掃描 | 取到輸入區按鈕，role／enabled 不變 | `testScopeFindsControlsInDeepTree` | 紅 |
| S-02 | 輸入區上方有核准卡與錯誤橫幅 | 掃描 | 取到它們與 Send；不含 Share、搜尋框、對話與側欄 | `testScopeCollectsOnlyNearbyControls` | 紅 |
| S-03 | 側欄與對話含哨兵字串 | 掃描並 `classify` | 哨兵不在 probes，狀態 `idle` | `testScopeExcludesSidebarAndTranscript` | 紅 |
| S-04 | 草稿（本身與子節點）含哨兵 | 同上 | 哨兵與輸入框文字都不在 probes | `testScopeExcludesDraft` | 紅 |
| S-05 | 淺樹：list、scroll area、輸入框同層 | 掃描 | 有 Send、無哨兵 | `testScopeShallowTreeSkipsListAndScrollArea` | 紅 |
| S-06 | 輸入框包在 `AXScrollArea` 內 | 掃描 | 仍取到工具列、不含草稿 | `testScopeInputInsideScrollArea` | 紅 |
| S-07 | 搜尋框與 `AXTextArea` 並存，兩種順序 | 掃描 | 以 text area 為準 | `testScopePrefersTextAreaOverSearchField` | 紅 |
| S-08 | 只有非搜尋的 `AXTextField` | 掃描 | 視為輸入框 | `testScopeAcceptsPlainTextField` | 紅 |
| S-09 | 只有搜尋框（英、中） | 掃描 | `[]` | `testScopeSearchFieldOnlyIsNotInput` | 紅 |
| S-10 | 沒有視窗；沒有輸入框 | 掃描 | `[]` | `testScopeNoInputReturnsEmpty` | 紅 |
| S-11 | 輸入框在第二個視窗 | 掃描 | 取到；不含第一個視窗的控制項 | `testScopeFindsInputInSecondWindow` | 紅 |
| S-12 | 輸入框與工具列各包 1～8 層，對話為 `AXGroup` | 掃描 | 取到工具列與核准卡；不含對話哨兵 | `testScopeChromiumWrappers` | 驗收補測 |
| S-13 | 含按鈕的祖先在第 1、4、10 層 | 掃描 | 取到再上 1 層的控制項，取不到再上 2 層的 | `testScopeClimbsOneLevelAboveButtons` | 驗收補測 |
| S-14 | 按鈕在第 10、11、12 層 | 掃描 | 10、11 層取得到，12 層取不到 | `testScopeButtonSearchLimit` | 驗收補測 |
| S-15 | 直接父層以上的核准卡為 80／81 個節點 | 掃描 | 80 收、81 略過 | `testScopeOuterSiblingSizeLimit` | 驗收補測 |
| S-16 | 側欄與輸入框共同祖先只隔 2 層 | 掃描 | 不含側欄清單與大型側欄的哨兵 | `testScopeSidebarTwoLevelsAway` | 驗收補測 |
| S-17 | 輸入框附近沒有按鈕，對話為大型 `AXGroup` | 掃描 | 不含對話哨兵，`idle` | `testScopeNoButtonNearInput` | 驗收補測（修正前紅） |
| S-18 | 工具列前有 90 個非按鈕節點 | 掃描 | 有 Send、不含對話哨兵 | `testScopeManyNodesBeforeToolbar` | 複驗補測 |
| S-19 | 定位時工具列沒有按鈕，之後出現 | 掃描兩次 | 兩次都不含哨兵，第二次取到新按鈕 | `testScopeButtonsAppearingAfterWideScope` | 複驗補測 |
| S-20 | 超過 80 節點的兄弟子樹含 Stop | 放在直接父層／更高層 | 收到 `generating`／略過 `idle` | `testScopeSizeLimitAboveInputParent` | 複驗補測 |
| C-01 | 已定位 | 每 1.25 秒掃一次共 60 秒 | 側欄／對話節點 `childNodes` 讀取 0 次；每次總讀取 ≤150 | `testScopeCacheHitSkipsFullWalk` | 紅 |
| C-02 | 已定位 | 工具列換成 Stop | 立即反映 `generating`，不重走全樹 | `testScopeCacheHitReadsCurrentControls` | 紅 |
| C-03 | 沒有輸入框 | 0、1.25、2.5、3.75、4.9、5.5 秒掃描 | 首次與 5.5 秒全樹搜尋，中間不搜尋 | `testScopeNotFoundIsThrottled` | 紅 |
| C-04 | 找不到後輸入框出現 | 2.5、6 秒掃描 | 2.5 秒仍 `[]`，6 秒找到 | `testScopeInputAppearingLaterIsFound` | 紅 |
| C-05 | 已定位 | 舊輸入框銷毀，新的出現在別處 | 當次就找到新的，不回舊控制項 | `testScopeStaleCacheIsRelocated` | 紅 |
| C-06 | 已定位 | 輸入框銷毀且沒有替代 | 重找一次回 `[]`，5 秒內不再找 | `testScopeLostInputThenThrottled` | 紅 |
| C-07 | 已定位 | 傳入換過的視窗物件 | 用新視窗，不沿用舊節點 | `testScopeReplacedWindowIsRelocated` | 紅 |
| C-08 | 已定位 | 在輸入區上方插入核准卡 | 下一次掃描就取到 | `testScopeCardAppearingAfterCaching` | 驗收補測 |
| C-09 | 已定位；3000 列對話與輸入區同層 | 快取命中掃描一次 | 讀取 ≤150 | `testScopeCacheHitBoundedInChromiumTree` | 驗收補測 |

### StateClassifier 與 App 比對

| ID | 前置條件／步驟 | 預期結果 | 測試函式 | 紅燈 |
|---|---|---|---|---|
| A-01 | 一般動作單獨出現（大小寫、空白、中英、`button` 後綴） | `idle` | `testOrdinaryActionsAloneAreIdle` | 紅 |
| A-02 | 每個一般動作 × 每個拒絕類，含反向順序 | `needsAttention` | `testOrdinaryActionsWithRejectNeedAttention` | 紅 |
| A-03 | 拒絕類單獨出現 | `idle` | `testRejectAloneIsIdle` | 綠 |
| A-04 | 單獨成立清單 | `needsAttention` | `testStandaloneActionsNeedAttention` | 綠 |
| A-05 | 相似字、側欄列、超長文字 | `idle` | `testLookalikeLabelsAreIdle` | 綠 |
| A-06 | disabled／nil 的各種組合 | 見「判定規則」 | `testDisabledButtonsAreIgnored` | 紅 |
| A-07 | 靜態文字 Allow／Deny、pop up button | 只有按鈕算 | `testNonButtonsDoNotQualify` | 紅 |
| R-01 | 停止字詞清單 | `generating` | `testStopVariantsAreGenerating` | 綠 |
| R-02 | dictation／recording／voice／sharing／聽寫／錄音／側欄列 | `idle` | `testNonGenerationStopsAreIdle` | 紅 |
| R-03 | cancel 類字詞與相似字 | 四個字詞 `generating`；`Cancel`、`Cancel upload` 等 `idle` | `testCancelLabelsMustMatchWhole` | 驗收補測 |
| A-08 | 拒絕類帶快捷鍵提示 | 一般動作旁為 `idle`（已知限制）；`Allow once` 仍為 `needsAttention` | `testRejectWithShortcutHintIsNotRecognised` | 複驗補測 |
| M-01 | 三個 bundle ID × 名稱 nil／空／其他，含大小寫 | 只命中對應 App | `testMatchesBundleIdentifiers` | 紅 |
| M-02 | 名稱恰為 ChatGPT／Claude，bundle 為 nil／其他／atlas | 命中 | `testMatchesExactDisplayName` | 紅 |
| M-03 | `com.openai.atlas` 等其他 ID、相似名稱、nil | 兩個 App 都不命中 | `testMatchesRejectsEverythingElse` | 紅 |

### 接線（只檢查原始碼）

| ID | 步驟 | 預期結果 | 測試函式 | 紅燈 |
|---|---|---|---|---|
| W-01 | 讀 `AppMonitor.swift` | 經由 `gate`，不繞過 | `testWiringAppMonitorUsesGate` | 紅 |
| W-02 | 讀 `DashboardView.swift` | 有開關綁定 | `testWiringDashboardToggle` | 紅 |
| W-03 | 讀 scanner 與 monitor | 遵從 backend、用 `ComposerScope`、用 `matches` | `testWiringScanner` | 紅 |
| W-04 | 讀其他原始檔 | 沒有 AX API（含 `kAXTrustedCheckOptionPrompt`） | `testWiringAXStaysInScanner` | 綠 |
| W-05 | 讀 `AppMonitor.swift` | `AccessibilityScanner` 只建立一次，且是 gate 的 backend | `testWiringScannerOnlyBehindGate` | 驗收補測 |

## 手動驗收

- 全新設定啟動：不跳權限對話框；App 開著顯示待命。
- **關閉時不顯示「需要輔助使用權限」面板。** 關閉時 `isTrusted` 是 false，現有 `if !monitor.accessibilityGranted` 會讓面板誤出現，條件要加上開關。
- 開啟、未授權：顯示面板與「無法讀取」；授權後恢復。
- 開、關狀態在重開 App 後保留。
- 真實 ChatGPT、Claude 上各看一次：待命、生成中、核准卡。

## 邊界情況

- 開關在執行中切換（G-06）。
- App 未執行、重啟換 pid：Gate 每次重取 pid；快取靠路徑驗證失效（C-07）。
- 沒有視窗、沒有輸入框、視窗最小化。
- 樹在兩次掃描間改變（C-02、C-05、C-06）。

## 本次不測

- 真實 AX API、scanner 的 `AXUIElement` → `UINode` 轉接、`AXManualAccessibility`、renderer 子行程、hit-test。
- 實際 App 的樹結構是否符合「含按鈕的祖先 +1 層」的假設；需要用 `Tests/ClaudeAXInspector` 一類工具實測。若核准卡其實在對話捲動區內，本規則會漏掉。
- `runningPID` 的 `NSWorkspace` 實作、多個相符程序時的挑選順序。
- 多個視窗各有輸入框、同一視窗多個 `AXTextArea` 的挑選。
- 短對話（≤80 節點）直接放在最外層時仍會被收進 probes；這是「附近」啟發法的限制。
- 先以 `AXTextField` 定位後才出現 `AXTextArea`。
- SwiftUI 畫面、README、`AppMonitor` 執行期行為。

## 實作完成後的清理（已完成）

1. `PendingStubs/` 已刪除，`scripts/verify.sh` 固定列出五個原始檔。
2. 舊 `StateClassifierVerification` 兩條斷言已依需求 4 更新：`確認執行 button` 改為搭配拒絕類才是 `needsAttention`（單獨為 `idle` 由 A-01 涵蓋），單獨的 `Skip button` 改為 `idle`。

## 測試方式

`./scripts/verify.sh`，AX 步驟排最後，用 `swiftc` 編譯。
