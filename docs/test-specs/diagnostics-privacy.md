# Test spec：診斷輸出隱私修正

## 問題

`AppMonitor.refresh()` 把所有 AX 按鈕文字（含側欄對話標題）與命中關鍵字的 AX 原文，經 `StatusOutput.publishDiagnostics` 以 0644 寫進 `/tmp/ai-status-light-diagnostics.json`。repo 公開前必須修好。

## 介面

全部放在新檔 `Sources/AIStatusLight/Diagnostics.swift`。這個檔只能依賴 Foundation 與 `Models.swift`，因為測試只編譯這兩個檔。

```swift
struct DiagnosticsSettings {
    static let enabledKey = "diagnosticsEnabled"
    init(defaults: UserDefaults)
    var isEnabled: Bool { get nonmutating set }   // 沒有值時為 false
}

enum DiagnosticKeyword: String, Codable, CaseIterable {   // 順序固定
    case respond, response, think, generat, finish, stop
    case respondZh = "回應", answerZh = "回答", thinkZh = "思考",
         generateZh = "生成", produceZh = "產生", finishZh = "完成", stopZh = "停止"
}

enum DiagnosticLocalSignal: String, Codable, CaseIterable {
    case chatGPTTurnInProgress, claudeWaitingForInput, claudeTurnInProgress
}

struct DiagnosticAppReport: Codable, Equatable {
    let app: AIApp
    let state: ActivityState                  // 畫面顯示的狀態（含 completed）
    let keywordHits: [DiagnosticKeyword]      // 不重複，依 allCases 順序
    let localSignals: [DiagnosticLocalSignal] // 照傳入順序
}

struct DiagnosticReport: Codable, Equatable { // publishDiagnostics 接收的資料
    let apps: [DiagnosticAppReport]
    let observedAt: Date
}

enum DiagnosticsBuilder {
    // 唯一接觸 AX 原文的地方；不分大小寫比對，只輸出固定詞彙。
    static func makeAppReport(app: AIApp, state: ActivityState, probes: [UIProbe],
                              localSignals: [DiagnosticLocalSignal]) -> DiagnosticAppReport
}

struct DiagnosticsWriter {                    // class 亦可
    static let directoryName = "AI Status Light"
    static let fileName = "diagnostics.json"
    static var defaultRootURL: URL            // 使用者的 Application Support
    static var defaultLegacyFileURL: URL      // /tmp/ai-status-light-diagnostics.json
    init(settings: DiagnosticsSettings, rootURL: URL, legacyFileURL: URL)
    var fileURL: URL                          // rootURL/directoryName/fileName
    func publishDiagnostics(_ report: DiagnosticReport)
    func setEnabled(_ enabled: Bool)          // 寫入設定；false 時同時刪檔
    func removeStaleFiles()                   // App 啟動時呼叫
}
```

`init` 刻意不給預設參數，避免測試不小心寫到真實路徑。

接線（由原始碼檢查驗收）：

- `AppMonitor` 有 `@Published var diagnosticsEnabled`，初值來自 `DiagnosticsSettings(defaults: .standard)`，變更時呼叫 `writer.setEnabled(_:)`。
- 啟動時呼叫 `removeStaleFiles()`，且要在第一次 `refresh()` 之前。
- `refresh()` 用 `DiagnosticsBuilder.makeAppReport` 組資料，交給 `DiagnosticsWriter`。
- `DashboardView` 有綁定 `$monitor.diagnosticsEnabled` 的 Toggle。
- 移除 `StatusOutput.publishDiagnostics`、`diagnosticsFileURL`、`DiagnosticAppReading`、`DiagnosticPayload`。

## 檔案

- 位置：`~/Library/Application Support/AI Status Light/diagnostics.json`
- 內容：頂層只有 `apps`、`observedAt`；每個 app 只有 `app`、`state`、`keywordHits`、`localSignals`。不含 `probeCount`、按鈕文字或任何 AX 字串。

## 驗收行為

| 行為 | 規則 |
|---|---|
| 預設值 | 關閉；設定存在注入的 `UserDefaults` |
| 關閉時 | 不建立檔案，也不建立目錄 |
| 開啟時 | 只寫關鍵字命中與狀態；哨兵字串（對話標題、按鈕文字、AX 原文、中文內容）不得出現 |
| 權限 | 檔案 0600、目錄 0700；既有 0644／0755 在下次寫入後收緊 |
| 原子寫入 | 以新 inode 取代舊檔，不就地改寫，不殘留暫存檔 |
| 檔案是符號連結 | 不動連結目標；連結換成一般檔 |
| App 目錄是符號連結 | 拒絕寫入、不改權限、不刪目標內的檔案。只檢查 App 目錄與檔案本身，不檢查上層路徑（macOS 暫存目錄本來就經過 `/var` 連結） |
| 舊 `/tmp` 檔 | 每次啟動刪除，不論開關狀態；若是符號連結只刪連結 |
| 開啟切到關閉 | **刪除**診斷檔。理由：關閉代表不想留紀錄，留著過期檔案沒有除錯價值 |
| 啟動時為關閉但檔案還在 | 刪除（涵蓋當掉或用 `defaults write` 關閉的情況） |
| 不再寫 `/tmp` | 原始碼中 `StatusOutput` 不再有診斷輸出；寫入只發生在注入的根目錄 |
| README | 不再出現舊診斷檔名；寫出新路徑；同一行寫明「診斷」輸出「預設關閉」 |

## 測試方式

- 位置：`Tests/DiagnosticsPrivacyVerification/`，由 `scripts/verify.sh` 最後一段用 `swiftc` 編譯執行。
- 不新增 `testTarget`：現有 target 是 executable、既有測試全是 `swiftc` 加 `main.swift`，改用 XCTest 需要改 `Package.swift` 與專案結構，超出這次範圍。
- 紅燈階段曾用暫時的 `PendingStubs.swift` 讓各測試個別失敗；實作完成後該檔與 `verify.sh` 的 fallback 已移除。
- 既有測試排在前面，新測試排最後，所以紅燈只來自新步驟。
- 隔離：每個測試用自己的暫存目錄；`UserDefaults` suite 名稱是該目錄內的絕對路徑，plist 不會進 `~/Library/Preferences`。跑完清除。
- 「不存在」與「安全」類測試都附正向對照（確認開啟時真的會寫），避免什麼都不做也能通過。
- 原始碼檢查類測試只確認接線存在，不能取代實機操作。

## 邊界情況

- 根目錄或 App 目錄尚不存在：自動建立。
- 沒有 probe 或 App 未執行：`keywordHits` 為空。
- 舊檔不存在或重複呼叫 `removeStaleFiles()`：無事發生。
- 寫入或刪除失敗（例如 `/tmp` 檔屬於別的使用者）：靜默忽略，不可當掉。

## 本次不測

- SwiftUI 畫面與 Toggle 的實際操作、`AppMonitor` 的執行期行為（會啟動計時器、讀鑰匙圈、連網路）。請手動驗收：開、關、重開 App 各看一次檔案。
- 暫存檔在改名前那一瞬間的權限（建議建立時就用 0600）。
- App 路徑上是別人擁有的檔案、磁碟滿、多個 App 實例同時寫。仍在執行的舊版 App 會繼續重建 `/tmp` 檔，需手動結束舊版。
- `/tmp/ai-status-light.json`（只有狀態與 PID，不含 AX 文字）、webhook、TC002。
- git 歷史與 `disabled/`、`dist/` 內的舊版本。
