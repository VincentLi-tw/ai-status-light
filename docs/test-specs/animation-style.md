# Test spec：TC002 動畫樣式（普通／吉祥物）

## 需求

1. TC002 加「動畫樣式」設定：「普通」／「吉祥物」。存 UserDefaults，預設普通。切換後 TC002 輸出與預覽面板立即套用。
2. 兩種樣式在全部狀態組合（ChatGPT 7 × Claude 7 × 有無 ChatGPT 用量 × 有無 Claude 用量＝196）下，draw 指令 ≤32。
3. 吉祥物只出現在 TC002 payload 與 TC002 預覽面板；App 狀態卡與選單列不受影響。
4. 普通樣式＝`d99cba0` 的輸出。吉祥物樣式＝`c03be41`（本功能前的 HEAD）的畫面，逐像素一致。
5. 修 bug：吉祥物樣式下兩邊都有用量、Claude 為 idle／notRunning／inaccessible 時有 35 條 draw。

## 介面（沒有調整簽章）

```swift
// Sources/AIStatusLight/TC002AnimationStyle.swift
enum TC002AnimationStyle: String, CaseIterable { case normal, mascot; var title: String }  // 普通／吉祥物
struct TC002AnimationSettings {
    static let styleKey = "tc002AnimationStyle"
    init(defaults: UserDefaults)
    var style: TC002AnimationStyle { get nonmutating set }   // 沒有值或無法辨識時為 .normal
}
TC002PayloadBuilder.makePayload(readings:chatGPTUsage:claudeUsage:duration:style: = .normal)
TC002Artwork.rectangles(chatGPT:claude:style:frame:) -> [TC002PixelRect]
TC002Artwork.labels(style:)
AppMonitor: @Published var tc002AnimationStyle: TC002AnimationStyle
```

`TC002AnimationStyle.swift` 只能依賴 Foundation（測試用 `swiftc` 單獨編譯它、`Models.swift`、artwork、builder）。

## 行為規則（測試依此判定；**（假設）** 是測試端決定的項目）

- **普通 payload** 與 `d99cba0` 整個 JSON 結構相等，**draw 與 image 的順序也要一致（假設）**。理由：進度條的底軌與填色重疊，順序有意義；還原舊版就自然一致，放寬比對只會增加模糊空間。
- **吉祥物 payload**：`text`、`image`、`duration`、頂層欄位完全相等；`draw` 只比光柵化後的 52×16 像素，指令可以合併、重排。
- 光柵器的畫布起始是「未上色」而不是黑色，所以**全畫面的黑色背景矩形不能省（假設）**：裝置是否自動清成黑色沒有驗證過。保留背景仍做得到 ≤32（用拋棄式參考實作驗證過：合併 claw 的同色橫列即可）。
- 吉祥物 `draw` 不可用 `dfc`：裝置畫圓的確切像素未知，無法證明一致。
- **普通預覽**（`frame` 為任意非負整數）：
  - 只畫 x=25、y 0…15 的 `#202020` 中線，以及兩個 9×9 指示區（左上角 [9,7]、[35,7]）。沒有狀態 pip、沒有 GPT 結、沒有 Claw。標籤文字不算在 rectangles 內。
  - 靜態狀態（notRunning／idle／inaccessible）：圓心 (13,11)／(39,11)、半徑 3 的圓點，顏色 `#101010`／`#FFFFFF`／`#A000FF`。只檢查形狀性質（圓心與上下左右端點有色、外框四角無色、左右上下對稱），不指定圓的演算法。
  - 動畫狀態：frame 0…23 出現的 9×9 畫面集合，**恰好等於**該狀態 GIF 的相異影格集合（含全黑影格）**（假設）**。不限定 frame 與影格的對應順序與停留時間。測試直接解碼 `d99cba0` payload 裡的 GIF。
  - 任一邊單獨為動畫狀態時，那一邊都要會動。
- **吉祥物預覽**：frame 0…5、49 種狀態組合，與 `c03be41` 的 `rectangles(mascotFrame:)` 逐像素一致。
- **接線**（原始碼檢查，`//` 註解不算）：
  - `tc002AnimationStyle` 初值寫成 `tc002AnimationStyle = TC002AnimationSettings(defaults: .standard).style`。
  - `didSet` 寫成 `TC002AnimationSettings(defaults: .standard).style = tc002AnimationStyle`，並呼叫 `syncTC002Now()` 或 `publishToTC002(`。`publishToTC002` 保留 `guard tc002Enabled`。
  - `publishToTC002` 把樣式傳給 `makePayload(… style:)`。
  - `DashboardView` 或 `TC002PreviewPanel` 有控制項綁 `$monitor.tc002AnimationStyle`。
  - `TC002PreviewPanel` 用 `rectangles(… style:)` 與 `labels(style:)`，不再寫死 `"CLAW"`。

## Golden（選擇與原因）

`Tests/TC002AnimationVerification/Golden/` 是從 git 歷史凍結的**原始碼**（型別改名），和新版一起編譯：

| 檔案 | 來源 | 改名 |
|---|---|---|
| `LegacyNormalPayloadBuilder.swift` | `d99cba0` builder | `LegacyNormalPayloadBuilder` |
| `GoldenMascotPayloadBuilder.swift` | `c03be41` builder | `GoldenMascotPayloadBuilder` |
| `GoldenMascotArtwork.swift` | `c03be41` artwork | `GoldenMascotArtwork`、`GoldenMascotPixelRect` |

由 `Tests/TC002AnimationVerification/make-goldens.sh <輸出目錄>` 產生（`git show` + `sed`），產物直接存進 repo。

原因：

- 比 JSON fixture 小且可讀，任何輸入（用量百分比、frame）都能比對，不限於事先錄下的組合。
- 比「每次建置才 `git show`」穩：shallow clone 或歷史改寫後仍能跑。
- 防竄改：歷史還在時，`verify.sh` 會重新產生並 `diff`，不一致就失敗。
- 代價：golden 依賴 `Models.swift` 的型別；若日後改這些型別的介面，golden 要一起處理。

## 案例

前置條件共通：不送任何 TC002／網路請求（測試 binary 不含 client），不碰 `UserDefaults.standard`。測試函式都在 `Tests/TC002AnimationVerification/main.swift`。「全部組合」指上述 196 組（有用量時 92%/40% 與 75%/16%）；「用量掃描」指 49 種狀態組合 × 12 組百分比（-5、0、1、11、12、50、69、70、89、90、100、150 的配對），兩邊都有用量。

「紅燈」欄：紅＝實作前失敗；綠＝守住現有行為的回歸案例。

| ID | 前置條件 | 步驟 | 預期結果 | 測試函式 | 紅燈 |
|---|---|---|---|---|---|
| HR-01 | 無 | 光柵化 df、dl、dfc 與不合法指令 | 像素正確；黑色≠未上色；未知指令、出界被拒 | `testRasterizer` | 綠 |
| SE-01 | 暫存目錄內的獨立 suite，空的 | 讀 `style` | `.normal`，不寫入值 | `testSettingsDefaultIsNormal` | 紅 |
| SE-02 | 獨立 suite | 依序寫 mascot、normal、mascot，每次用新實例讀 | 存 raw value 於 `tc002AnimationStyle`；讀回一致 | `testSettingsPersist` | 紅 |
| SE-03 | 獨立 suite | 寫入空字串、大小寫錯、前置空白、Int、Bool、Data、Array | 都讀成 `.normal` | `testSettingsUnknownValuesAreNormal` | 紅 |
| SE-04 | 無 | 讀 `allCases`、raw value、title | 前兩個為 `normal`、`mascot`（後續新增見 `display-modes.md`）；普通、吉祥物、儀表、圖示 | `testStyleCasesAndTitles` | 紅 |
| NP-01 | 全部組合 | `style: .normal` 對照 legacy | JSON 全等 | `testNormalPayloadMatchesLegacyForAllCombinations` | 紅 |
| NP-02 | 用量掃描 | 同上 | JSON 全等 | `testNormalPayloadMatchesLegacyUsageSweep` | 紅 |
| NP-03 | 全部組合 | 不傳 `style` | 等於 legacy（預設為普通） | `testNormalIsTheDefaultStyle` | 紅 |
| NP-04 | duration 7；readings 為空 | `style: .normal` | duration 照傳；缺讀值視為 notRunning | `testNormalPayloadDurationAndMissingReadings` | 紅 |
| MP-01 | 全部組合 | `style: .mascot` 對照 golden | 像素與其他欄位一致 | `testMascotPayloadPixelsMatchGolden` | 綠 |
| MP-02 | 用量掃描 | 同上 | 同上 | `testMascotPayloadUsageSweepPixelsMatchGolden` | 綠 |
| LM-01 | 全部組合＋用量掃描 | 普通樣式數 draw | ≤32 | `testNormalStaysWithinDrawLimit` | 紅 |
| LM-02 | 同上 | 吉祥物樣式數 draw | ≤32；失敗時列出所有超限的狀態組合 | `testMascotStaysWithinDrawLimit` | 紅 |
| LM-03 | 全部組合，兩種樣式 | 數 image | ≤3 | `testImageCountWithinLimit` | 綠 |
| PV-01 | 無 | `labels(style: .normal)` | GPT [0,0,26,6]、CLAUDE [26,0,26,6] | `testPreviewLabelsNormal` | 紅 |
| PV-02 | 無 | `labels(style: .mascot)` | GPT [5,0,15,5]、CLAW [31,0,15,5] | `testPreviewLabelsMascot` | 綠 |
| PV-03 | 49 組、frame 0…5 | 吉祥物預覽對照 golden | 像素一致 | `testPreviewMascotPixelsMatchGolden` | 綠 |
| PV-04 | 49 組、frame 0…23 | 普通預覽 | 中線位置與顏色同 payload | `testPreviewNormalDivider` | 紅 |
| PV-05 | 靜態狀態 | 普通預覽 | 圓點位置、半徑、顏色同 payload | `testPreviewNormalStaticDots` | 紅 |
| PV-06 | 四種動畫狀態，另一邊 idle | 兩邊各自跑 frame 0…23 | 畫面集合等於 GIF 影格集合 | `testPreviewNormalAnimationsFollowTheGIFs` | 紅 |
| PV-07 | 49 組、frame 0…23 | 普通預覽 | 中線與指示區以外沒有任何像素（無吉祥物、無 pip） | `testPreviewNormalHasNoMascot` | 紅 |
| WR-01 | 讀 `AppMonitor.swift` | 檢查屬性與初值 | `@Published`，初值來自設定 | `testWiringMonitorPublishesStyle` | 紅 |
| WR-02 | 同上 | 檢查 `didSet` | 存設定並重送；停用時不送 | `testWiringStyleChangeSavesAndResends` | 紅 |
| WR-03 | 同上 | 檢查 `publishToTC002` | 樣式傳給 `makePayload` | `testWiringPublishUsesStyle` | 紅 |
| WR-04 | 讀兩個 View | 檢查控制項 | 綁 `$monitor.tc002AnimationStyle` | `testWiringStylePicker` | 紅 |
| WR-05 | 讀 `TC002PreviewPanel.swift` | 檢查繪圖呼叫 | 用樣式畫 rectangles 與 labels | `testWiringPreviewPanelUsesStyle` | 紅 |
| UI-01 | 讀 `StatusCard`、`AIStatusLightApp.swift`、`Models.swift` | 找 artwork／樣式／吉祥物字樣 | 沒有 | `testStatusCardsAndMenuBarIgnoreStyle` | 綠 |

## 超過 32 條的組合（實作前）

吉祥物樣式，ChatGPT 為任一狀態（7）× Claude 為 notRunning／idle／inaccessible（3）＝21 個狀態組合，兩邊都要有用量：

- 四條進度條都 >0%：27 + 8 = **35** 條。
- 用量掃描中兩邊各有一條 0% 時：27 + 6 = **33** 條。所以只有「四條都有填色」以外的情況也會超限，修法至少要省 3 條。

Claude 為 generating／needsAttention／completed／error，或只有一邊有用量時不超限。LM-01（普通樣式）目前也失敗，只是因為 stub 的 `style:` 版本走吉祥物程式；完成後普通樣式最多 11 條。

## 既有測試的修改

`Tests/TC002PayloadVerification/main.swift` 的三個 `makePayload` 呼叫加上 `style: .mascot`；**斷言完全沒變**，所以不算改弱。

選擇現在改（而非實作時同步改）：stub 提供 `style` 沒有預設值的 overload，紅燈階段照常編譯通過；實作端就不需要碰任何測試。

## 邊界情況

- 存的值未知、型別錯誤（SE-03）。
- 缺少某個 App 的讀值（NP-04）。
- 用量 <0、0、1px 最小高度、70／90 色彩門檻、100、>100（NP-02、MP-02、LM-01、LM-02）。
- 只有一邊有用量（全部組合）。
- 只有 GPT 一邊在動畫狀態（PV-06）；現有面板的 frame 只看 Claude，見手動驗收。
- TC002 停用時切換樣式：存設定、不送（WR-02）。

## 本次不測

- SwiftUI 畫面實際呈現、`Picker` 互動、`TimelineView` 節奏。
- 真實 TC002：GIF 播放、`dfc`／`dl` 的實際像素、32 條上限的裝置行為、自動切換畫面。
- `AppMonitor` 執行期行為（只做原始碼檢查），包含連續切換時前一個傳送被取消。
- App 狀態卡與選單列的畫面（只做原始碼檢查）。
- 預覽面板的用量條（目前就沒有畫）。

## 手動驗收

- 全新設定啟動：樣式是普通；重開 App 後保留上次選擇。
- TC002 啟用時切換樣式，時鐘與預覽立即改變；停用時切換不送出。
- 普通樣式、只有 GPT 選動畫狀態時，預覽要會動（面板算 frame 時兩邊都要看，且不可固定 `% 3` 而漏掉影格）。
- 吉祥物樣式、兩邊都有用量、Claude 待命時，時鐘畫面完整。
- 面板說明文字「GPT 綠色結、Claw 橘色小吉祥物」在普通樣式下不再適用，請一併調整（沒有自動測試）。

## 測試方式與實作完成後的清理

`./scripts/verify.sh`。本功能的步驟排最後。單看本功能時，看 `TC002 animation style verification:` 之前的 PASS／FAIL。

紅燈階段用過的 `PendingStubs/` 與 `verify.sh` 的 fallback 已在實作完成後移除。

