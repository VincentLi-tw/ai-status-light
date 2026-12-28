# Test spec：TC002 新顯示模式（儀表、圖示）

## 需求

1. `TC002AnimationStyle` 增為 `normal, mascot, meter, icon`，title 普通／吉祥物／儀表／圖示，raw value 同 case 名，預設仍是 `normal`。
2. `normal`、`mascot` 的 payload 與預覽和 origin/main（`a0349cc`）完全相同。
3. 每個樣式在所有狀態組合 × 有無用量下，draw ≤32、image ≤3。
4. 新增 `Sources/AIStatusLight/TC002GIF.swift`（只依賴 Foundation，自寫 GIF89a 編碼）。新模式的 GIF 與預覽用同一份像素定義。
5. meter／icon 的版面、顏色、圖形、用量條依開發者契約（圖形表格寫在測試的 `// MARK: - The contract's artwork`）。

## 介面

```swift
enum TC002AnimationStyle: String, CaseIterable { case normal, mascot, meter, icon; var title: String }
TC002Artwork.rectangles(chatGPT:claude:style:frame: = 0, chatGPTUsage: ChatGPTUsage? = nil, claudeUsage: ClaudeUsage? = nil)
TC002Artwork.frameInterval(style:)   // meter、icon 為 0.1
TC002Artwork.labels(style:)
TC002PayloadBuilder.makePayload(...)  // 簽章不變
```

`TC002GIF` 的函式簽章**不指定**：測試只透過 payload 裡的 GIF 驗證編碼結果。`TC002GIF.swift` 可依賴 `Models.swift` 與 artwork 的型別（測試一起編譯），import 只能是 `Foundation`。

## 行為規則（**（決定）** 是測試端補上的）

### 預覽 frame 與 GIF 幀時間

`frame` 是時鐘 tick，一格 100 ms。**（決定）** 預覽第 `n` 格顯示「GIF 開始播放 `n × 100 ms` 後畫面上的那一幀」：`t = (n × 100) mod 總時長`，取 `start ≤ t < start + delay` 的幀。兩邊各自依自己的總時長取樣。

| 動畫 | GIF 幀 (ms) | frame 0 起的幀序 | 週期 |
|---|---|---|---|
| icon generating | 150×4 | 0 0 1 2 2 3 | 6 格 |
| icon completed | 150、850 | 0 0 1 1 1 1 1 1 1 1 | 10 格 |
| icon needsAttention | 400、300 | 0 0 0 0 1 1 1 | 7 格 |
| meter generating | 200×4 | 0 0 1 1 2 2 3 3 | 8 格 |

不採用「每幀四捨五入成整數格」：150 ms 會變 2 格，預覽週期 800 ms，和裝置的 600 ms 不同。代價是 generating 在預覽上每幀停 200／100 ms 交替。

### GIF 格式

- `data:image/gif;base64,…`，`GIF89a`，最後一個 byte 是 `0x3B`，之後沒有資料。
- 邏輯畫面：燈 7×7、圖示 9×9。
- 幀數恰好等於契約（不可拆幀或併幀）；靜態狀態一幀，delay 與循環不限。
- delay 單位 1/100 秒。契約的時間都是 10 ms 的倍數，**換算沒有誤差，要求完全相等**。
- 動畫 GIF 要有 NETSCAPE2.0 且 loop count = 0（無限循環）。
- 合成後每個像素都要有顏色（黑色要畫出來，不可透明）。

### payload

- 頂層只有 `duration, text, image, draw`。`image` 恰好兩個（每邊一個，元素只有 `data, position`），全部 7 個狀態都用 GIF。
- `text`：兩個 label，GPT 在前，格式同現在。
- `draw` 只用 `df` 與水平／垂直 `dl`，**（決定）不用 `dfc`**。分隔線的 `dl` 指令要和契約逐字相同；整個 `draw` 光柵化後只有分隔線與用量條，不含燈／圖示（它們在 GIF 裡）。
- 畫布比對時，沒畫到的像素視為黑色。
- 缺讀值的 App 視為 notRunning。

### 用量條

- fill = `clamped == 0 ? 0 : max(1, 長度 × clamped / 100)`，**（決定）整數捨去**，和現在的直條一致。長度：meter 30（寬）、icon 9（高）。
- meter：5 小時 `[22, T+1, 30, 3]`、週 `[22, T+5, 30, 1]`，從左往右填。icon：和 normal 相同（x=0、3 與 47、50，y 7…15，由下往上）。
- 沒有某服務的用量資料時，該服務的底軌與填色都不畫。

## 案例

前置條件共通：不送任何 TC002／網路請求（測試 binary 不含 client），不碰 `UserDefaults.standard`。測試函式在 `Tests/TC002DisplayModeVerification/main.swift`。「有無組合」＝49 狀態組合 × 兩邊有無用量（196）；「用量掃描」＝49 狀態組合 × 17 組百分比（`Int.min, -1, 0, 1, 3, 4, 11, 12, 50, 69, 70, 89, 90, 99, 100, 101, Int.max`，兩邊都有用量）。「紅燈」：紅＝實作前失敗。

| ID | 前置條件 | 步驟 | 預期結果 | 測試函式 | 紅燈 |
|---|---|---|---|---|---|
| HR-01 | origin/main golden | 用自寫解碼器與 ImageIO 解現有 5 個 GIF | 幀數、像素、delay 一致 | `testDecoderMatchesImageIOOnExistingGIFs` | 綠 |
| HR-02 | ImageIO 產生 96×96 雜訊 GIF | 兩者解碼 | 一致（涵蓋 LZW 碼寬成長） | `testDecoderMatchesImageIOOnLargeGIF` | 綠 |
| HR-03 | 一個合法 GIF | 去尾碼、多一 byte、改 header、截半 | 都被拒絕 | `testDecoderRejectsBrokenGIFs` | 綠 |
| HR-04 | 契約圖形表 | 檢查尺寸、象限、圓環 | 尺寸正確；四象限互斥且覆蓋 (4,4) 以外全部；圓環 16 px、不含中心、每象限 4 px | `testContractArtworkIsConsistent` | 綠 |
| ST-01 | 無 | 讀 `allCases`、raw value、title | 四個、順序與字串正確 | `testStyleCasesRawValuesAndTitles` | 紅 |
| ST-02 | 獨立 suite | 空值；寫未知字串、大小寫錯、Int、Data | 都是 normal，讀取不寫值 | `testSettingsDefaultAndUnknownValues` | 綠 |
| ST-03 | 獨立 suite | 寫 meter／icon 後用新實例讀 | 存 raw value、讀回一致 | `testSettingsPersistNewStyles` | 紅 |
| ST-04 | 無 | `frameInterval` | meter、icon 為 0.1 | `testFrameIntervalOfNewStyles` | 紅 |
| OL-01 | 有無組合、duration 7、空 readings、不傳 style | normal／mascot payload 對 golden | **bytes 相同** | `testOldPayloadBytesMatchMain` | 綠 |
| OL-02 | 用量掃描 | 同上 | bytes 相同 | `testOldPayloadUsageSweepMatchesMain` | 綠 |
| OL-03 | 49 組、frame 0…29 與大值、4 種用量 | `rectangles` 對 golden | 清單完全相同（忽略用量） | `testOldRectanglesMatchMainAndIgnoreUsage` | 綠 |
| OL-04 | 無 | `labels`、`frameInterval` | 同 golden | `testOldLabelsAndIntervalsMatchMain` | 綠 |
| LM-04 | 有無組合＋用量掃描，4 樣式 | 數 draw、image | ≤32、≤3 | `testDrawAndImageLimitsForEveryStyle` | 綠（紅燈時新樣式走 stub，完成後才有意義） |
| MT-01／IC-01 | duration 7 | 看頂層、text、分隔線 | 同契約 | `testMeterTextAndDivider`／`testIconTextAndDivider` | 紅 |
| MT-02／IC-02 | 49 組 | 看 image | 兩個 GIF、位置正確 | `testMeterImages`／`testIconImages` | 紅 |
| MT-03／IC-03 | 7 狀態 × 兩邊（另一邊用不同狀態） | 解碼 | 格式、尺寸、幀數、delay、循環正確 | `testMeterGIFFormat`／`testIconGIFFormat` | 紅 |
| MT-04／IC-04 | 同上 | 逐幀逐像素 | 同契約 ASCII 圖與顏色 | `testMeterGIFPixels`／`testIconGIFPixels` | 紅 |
| MT-05／IC-05 | 用量掃描 | 光柵化 draw | 分隔線＋用量條逐像素一致 | `testMeterUsageSweep`／`testIconUsageSweep` | 紅 |
| MT-06／IC-06 | 有無組合、空 readings | 同上 | 沒資料的服務不畫；缺讀值＝notRunning | `testMeterMissingData`／`testIconMissingData` | 紅 |
| UB-01 | 手寫期望長度 | -1、0、1、50、69、70、89、90、99、100、101 % | 長度與顏色符合表格 | `testUsageFillBoundaryValues` | 紅 |
| PR-01 | 無 | `labels(style:)` | meter、icon 同契約 | `testNewStyleLabels` | 紅 |
| PR-02／PR-03 | 49 組、frame 0…30、140、大值 | 預覽 | 等於契約畫面（依取樣規則） | `testMeterPreviewPixels`／`testIconPreviewPixels` | 紅 |
| PR-04 | 有無組合＋用量掃描 | 預覽帶用量 | 用量條正確 | `testPreviewUsageBars` | 紅 |
| PR-05 | 不均勻 delay 的狀態 | frame 依序 | 幀序等於上表字面值 | `testPreviewSamplingOfUnevenDelays` | 紅 |
| PR-06 | 49 組、兩樣式 | payload 的 draw＋GIF 解碼後依取樣合成 | 等於預覽 | `testPreviewMatchesPayloadGIFs` | 紅 |
| SC-01 | 讀原始碼 | `TC002GIF.swift` | 存在，只 import Foundation | `testGIFEncoderFileDependsOnlyOnFoundation` | 紅 |
| SC-02 | 讀 `TC002PreviewPanel.swift` | 找用量 | 讀 `monitor.chatGPTUsage`、`monitor.claudeUsage` 並傳給 `rectangles` | `testPanelPassesUsageToRectangles` | 紅 |
| SC-03 | 同上 | 找 label 位置 | 用 `label.rect[1]`，offset y 不再固定 -1 | `testPanelLabelsUseRectY` | 紅 |
| SC-04 | 同上 | 找 frame 計算 | 不再是「只有 normal 拿到 tick」 | `testPanelFrameIsNotOnlyForNormal` | 紅 |
| SC-05 | 讀 `DashboardView.swift` | 找 Picker | `ForEach(TC002AnimationStyle.allCases` 並綁設定 | `testPickerListsAllStyles` | 綠 |
| SE-04（更新） | 既有動畫測試 | raw value、title | 四個（只比字串，現有原始碼也能編譯） | `testStyleCasesAndTitles`（`Tests/TC002AnimationVerification`） | 紅 |
| RD-01 | 7 狀態 × 兩邊 | 解碼 payload 的燈 GIF | 有亮點的幀都寬高相等，且左右、上下、對角對稱 | `testMeterLampsAreRound` | 紅（實機回饋後新增） |
| RD-02 | 圖示待命、生成中 | 解碼 | 待命每幀對稱；生成中四幀合起來對稱且寬高相等 | `testIconCirclesAreRound` | 綠 |
| RD-03 | 用量 100% | 比對燈的範圍與 draw、label | 不重疊 | `testMeterLampsDoNotOverlap` | 綠 |

原始碼檢查的寫法限制（`//` 註解不算）：`rectangles(...)` 呼叫的參數裡不可有括號；傳 label 的 y 時寫 `label.rect[1]`。

## 邊界情況

- 存的值未知或型別錯誤（ST-02）；缺少某 App 的讀值（MT-06、IC-06、OL-01）。
- 用量 <0、0、1% 的 1px 下限、70／90 門檻、100、>100、`Int.min`／`Int.max`。
- **69.9、89.9、NaN 無法測**：`UsageWindow.percentUsed` 是 `Int`，取整發生在各 fetcher，不在本功能範圍。
- 預覽的大 frame 值（實際面板用 reference date 算 tick）。
- 兩邊 GIF 週期不同（MT／IC 與 PR 的 49 組）。

## 本次不測

- SwiftUI 實際畫面、segmented Picker 寬度、`TimelineView` 節奏、面板說明文字。
- 實體 TC002：4×5 GIF 與 150 ms 幀能否正確播放、`dl` 的實際像素、GIF 是否和裝置 label 重疊、上限行為。
- `AppMonitor` 執行期行為（接線沿用，既有 WR-01…03 守住）。
- `TC002GIF` 對超出本功能尺寸／色數的輸入。

## Golden

`Tests/TC002DisplayModeVerification/Golden/` 是 `a0349cc`（origin/main）的 builder、artwork、style 原始碼，型別改名（`GoldenMain*`），由同目錄的 `make-goldens.sh <輸出目錄>` 產生。歷史還在時 `verify.sh` 會重新產生並 `diff`。

## 執行方式與紅燈做法

`./scripts/verify.sh`。最後兩個步驟（動畫樣式、顯示模式）即使前者失敗也都會跑，任一失敗則整體失敗。

紅燈階段用過的 `PendingStubs/` 與 `verify.sh` 的 fallback 已在實作完成後移除。

實機回饋後，儀表狀態燈由 4×5（位置 [15,T+1]）改為 7×7 正圓（位置 [14,T]，T=0／9）。

## 手動驗收

- 實機：儀表、圖示各看一次全部 7 個狀態；generating 轉圈順時針、completed 先短撇後完整勾。
- 四段 segmented Picker 文字沒有被截斷。
- 切到儀表／圖示且有用量時，預覽面板的條與標籤位置和實機一致。
