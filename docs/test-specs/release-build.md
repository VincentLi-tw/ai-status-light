# Test spec：正式版／TEST 版建置

## 需求

1. `scripts/make-app.sh [release|test]`，預設 `release`；其他參數非零結束且不產生任何產物。
2. `release`：`AI Status Light.app`、`tw.vincent.ai-status-light`。`test`：`TEST AI Status Light.app`、`tw.vincent.ai-status-light.test`。
3. 版號 `1.0.0`；build number = `git rev-list --count HEAD`。
4. release 組態、ad-hoc 簽章、designated requirement 為 bundle ID；`codesign --verify --deep --strict` 通過。
5. 各版一個 zip，只含自己的 `.app`（無 `__MACOSX`、`._`），解壓後簽章仍有效。建一版不影響另一版。
6. 兩版並存互不干擾：Application Support 目錄、`/tmp` 狀態檔、hooks、statusline 橋接。

## 案例

建置（`Tests/ReleaseBuildVerification/run.sh`，輸出到暫存目錄 `AISL_DIST_DIR`，不碰 repo 的 `dist/`）

- RB-01 錯誤參數
- RB-02 無參數建出正式版：名稱、ID、版號、執行檔
- RB-03 `test` 建出 TEST 版，且正式版產物仍在
- RB-04 兩版簽章驗證與 designated requirement
- RB-05 zip 內容與解壓後簽章

版本分離（`Tests/BuildVariantVerification/main.swift`，全部在暫存目錄）

- BV-01 `AppVariant`：依 `CFBundleName` 判斷，未知或 nil 視為正式版；兩版目錄名與狀態檔不同
- BV-02 兩版各自安裝 hooks，一版移除不影響另一版
- BV-03 只裝 TEST 版 hooks 時，正式版不視為已安裝，反之亦然
- BV-04 一版已安裝橋接時，另一版安裝會被拒絕，`settings.json` 不變（避免兩支腳本互相呼叫）
