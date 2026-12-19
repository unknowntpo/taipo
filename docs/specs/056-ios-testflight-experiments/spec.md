# Spec 056：iOS 1.0.1 TestFlight 暫時實驗開關（v4.2 ↔ v5、英文小字顏色、Grid 對齊、「確認」鍵）

Status: Active (temporary, TestFlight only)
Date: 2026-12-16
Builds on: Spec 053（鍵盤記憶體預算）、Spec 054（模型切換時只留一個模型）、Spec 055（觸控落點分析）

## Intent

Owner 想在同一個 TestFlight build 裡，用自己的 iPhone 直接比較 Key2Text v5 與 v4.2、注音鍵帽上英文小字的顏色、注音鍵的排列方式。一般 App Store build 不能因此變大，也不能出現 v5。

## Example

1. 用 `scripts/ios/upload-testflight.sh --include-v5-exp <v5 資料夾>` 打包。App 內含 `key2text-v4` 與 `key2text-v5`。
2. 開發者模式 →「整句模型（實驗）」選「v5（實驗）」。下一次組字前，鍵盤先釋放 v4.2，再載入 v5。
3. 「開發者選項」→「英文小字顏色」（Spec 066）選「原版藍」，鍵盤上的英文小字變回藍色；選「純注音」則不顯示英文小字。
4. 「注音鍵排列（實驗）」選「Grid 對齊直列」：ㄅㄆㄇㄈ 四個鍵排成同一直行，觸控判定跟著畫面的鍵位走。
5. 組字中，右下角 Return 鍵顯示「確認」。

## Behavior

1. 模型：`IOSKey2TextModelVariant` 新增 `v5`（資料夾 `key2text-v5`，`displayTag` `v5`，遙測代碼 5）。預設仍是 `v4`。存下的 `v5` 在沒有打包 v5 的 build 會回到 `v4`。
2. 打包：`TaipoKey2TextCoreML` 的 build script 只在 build setting `TAIPO_BUNDLE_V5_EXP=1` 時，把 `iOS/Vendor/key2text-v5`（git-ignored）的 5 個 iOS 檔案（`KeyEncoder.mlmodelc`、`SharedDecoderStep.mlmodelc`、`coreml_config.json`、`key_tokenizer.json`、`output_tokenizer.json`）複製進 framework。其他 build 一律刪掉舊的複本。`upload-testflight.sh` 不帶 `--include-v5-exp` 時用 `TAIPO_BUNDLE_V5_EXP=0`，檢查 4 要求 archive 裡沒有 `key2text-v5`。帶旗標時，檢查 4 驗證兩個資料夾（各 ≤ 27 MiB、沒有 `SharedDecoderStepB4.mlmodelc`、沒有 `.mlpackage`、v5 encoder 權重 SHA-256 符合）。
3. 記憶體：切換模型時，引擎先在 worker 上釋放目前的 converter，再載入另一個（Spec 054 Behavior 2）。兩個模型不會同時在記憶體。鍵盤只在沒有組字時套用切換。
4. 模型選單只在 build 內有兩個以上模型時出現在開發者模式。
5. 英文小字顏色（`IOSEnglishLegendStyle`）：`中性灰（預設）` 深色模式白色 56 %、淺色模式 `#4B5563` 68 %；`極淡灰` 更淡；`純注音` 不顯示英文字母；`原版藍` 為 iOS 1.0.0 的 `#7CC4FF` / `#1A6FE0`。系統「增加對比」開啟時（`colorSchemeContrast == .increased`）灰色加深。只影響注音鍵帽右上角的英文小字。
6. 注音鍵排列（`IOSZhuyinLayoutAlignment`）：`標準錯位` 第 2、3 列內縮半個欄寬；`Grid 對齊直列` 不內縮。`GboardZhuyinGeometry.makeKeys(rowInsetPitchFraction:)` 是唯一來源：鍵盤畫鍵位和觸控判定都用同一個值。觸控落點分析在開始錄製時讀取這個設定，熱圖照它畫，JSON 寫入 `layout_alignment`（舊檔沒有這個欄位仍可解碼）。
7. Return 鍵：組字中顯示「確認」（`ReturnKeyLabel.composingTitle`），沒有組字時顯示系統 return 圖示。

## Acceptance

這些測試在 `xcodebuild test -scheme Taipo`（`iOS/UnitTests`）執行，不在 `swift test`。

- AB11: `.v4`、`.v5` 交替切換三次，每次載入時存活的 CoreML 網路數為 0，切換後恰好 1 個；遙測代碼跟著變（`IOSKey2TextABTests`）。
- AB7: `allCases == [.v4, .v5]`，預設 build `bundledVariants == [.v4]`，存下的 `v5` 在只有 v4 時回到 v4。
- EX1: 英文小字顏色預設中性灰，數值與上面一致，增加對比時加深，未知值回到預設。
- EX2: 兩種排列下，每個鍵的觸控判定框都等於畫面上的位置；Grid 下大千每一直行四鍵的中心 x 相同；標準排列與原本幾何完全相同；落點分析 JSON 寫入 `layout_alignment`。
- EX3: 組字中 Return 鍵文字是「確認」。
- EX4: [manual] 帶 `--include-v5-exp` 的 archive 檢查 4 通過且含兩個資料夾；不帶旗標的 `--dry-run` 8/8 通過且只有 `key2text-v4`。

## Non-goals

- 不把 v5 送 App Store 審查；實驗結束後移除 `v5` 與這些開關。
- 主 App「試打體驗區」的內嵌鍵盤維持標準排列。
