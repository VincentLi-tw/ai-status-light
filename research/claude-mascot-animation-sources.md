# Claude／Clawd 待機動畫素材調查

日期：2026-09-24

## 結論

目前沒有找到 Anthropic 公開、且明確允許第三方直接再利用的橘色 Clawd（Claude Code 吉祥物）GIF 或素材包。因此不建議下載網路上的 Clawd 動畫直接放入 App。

最穩妥且視覺上最貼近需求的做法，是以使用者提供的橘色四腳角色為造型依據，**自行繪製**小尺寸像素幀；動畫的狀態設計與技術可參考下列開源／官方專案，但不複製其角色圖或 GIF。

## 候選來源

| 來源 | 授權與可用範圍 | 對 52×16 TC002 的適合度 | 判定 |
| --- | --- | --- | --- |
| [Anthropic claude-desktop-buddy](https://github.com/anthropics/claude-desktop-buddy) | 程式碼為 MIT；但官方 [LICENSE](https://github.com/anthropics/claude-desktop-buddy/blob/main/LICENSE) 明確說範例 `characters/bufo` GIF 是第三方作品、**不受 MIT 覆蓋**，權利仍屬原作者。 | 很適合作為「狀態語意」範本：`sleep`、`idle`、`busy`、`attention`、`celebrate` 等七態；[README](https://github.com/anthropics/claude-desktop-buddy#gif-pets) 也定義可輪替的 idle 動畫。其 GIF 尺寸為 96px 寬，需重新畫成 52×16，不是直接移植。 | **採用狀態設計；不採用 bufo GIF。** |
| [maulmota/mascot-screensaver](https://github.com/maulmota/mascot-screensaver) | 專案 [MIT](https://github.com/maulmota/mascot-screensaver/blob/main/LICENSE)，但 README／[角色程式](https://github.com/maulmota/mascot-screensaver/blob/main/mascot.html) 說 Clawd 的幾何是由 Claude Code 終端機圖樣重建。MIT 可作為程式結構參考，並不等於取得 Anthropic 角色／商標授權。 | 很適合借鏡小角色動作：慢呼吸、眨眼、左右張望、伸展、shuffle、思考、咖啡等；它以矩形幾何與程式動畫繪製，易縮寫為少量像素幀。 | **採用動作想法／實作手法；不要直接複製角色像素。** |
| [Ivel10Go/claude-mascot](https://github.com/Ivel10Go/claude-mascot) | 程式碼 [MIT](https://github.com/Ivel10Go/claude-mascot/blob/main/LICENSE)，但作者的 [TRADEMARKS.md](https://github.com/Ivel10Go/claude-mascot/blob/main/TRADEMARKS.md) 特別註明：角色是 Anthropic 吉祥物，MIT 不授予角色或名稱的權利。 | 有 42 種程式化姿態可研究動作節奏，但輸出尺寸與專案架構遠大於本裝置。 | **只作研究參考，不把角色／預覽圖當素材。** |

## 推薦的 TC002 動畫組合

52×16 的顯示面積非常小，待機動畫應保留在 2–4 幀、每幀停留約 250–450ms；避免整個角色位移，才不會像雜訊。

| App 狀態 | 自製角色動作 | 建議幀數 |
| --- | --- | --- |
| 待機 | 眨眼 + 身體上下 1 像素呼吸 | 4 |
| Claude 處理中 | 眼睛交替、雙腳原地踏步／小汗點 | 4–6 |
| 等待使用者 | 眼睛張開、兩側手臂外張、橘色外框脈衝 | 2–3 |
| 完成 | 小跳一下 + 一顆星 | 4–5（只播放一次） |
| 錯誤 | 眼睛變成 `×`，停在靜態幀 | 1 |

這一組和官方硬體範例的「idle／busy／attention／celebrate」語意一致，但像素、姿態與動作全部由本專案製作，能避開外部 GIF 的來源與授權不明問題。

## 驗證與限制

- Anthropic 的官方範例可證實 GIF 角色包與七個狀態的**格式**，也可證實範例 GIF 並非 MIT 素材；這是本次最可靠的第一方來源。
- 沒有找到 Anthropic 對橘色 Clawd 提供的公開品牌素材包或再授權條款。若未來要公開散布、商用或宣傳這個 App，應先取得 Anthropic 對該角色／商標的書面授權，或改用本專案原創且不宣稱為官方的橘色小角色。
- 即使不採用任何外部素材，上述自製幀動畫仍能完整落地；它只需要現有的像素繪圖／GIF 輸出流程。
