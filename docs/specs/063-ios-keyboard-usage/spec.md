# Spec 063：鍵盤用量小標（開發者模式）

Status: Draft
Date: 2026-12-18
Traceability: enforced
Builds on: Spec 050 Behavior 10（開發者模式）、Spec 053（記憶體取樣紀錄）、Spec 054 Behavior 4（模型標籤）、Spec 057（草稿列）、ADR 007

## Intent

鍵盤偶爾閃退，原因還不知道。擁有者要能邊打字邊看 CPU 與記憶體，閃退後也能查到上一次的最後一筆。一般使用者看不到任何東西，也不付任何成本。

## Example

- 打開「開發者／實驗功能」，叫出鍵盤：沒打字時，草稿列最左邊有「● v4.2」。
- 點一下：空白鍵左下角出現「CPU 12%  48 MB  餘 22」，打字時也在。再點一下就消失。重開鍵盤後維持上次的選擇。
- 鍵盤被系統關掉後再打開：主 App「記憶體取樣紀錄」顯示「上一次鍵盤：沒有收起的紀錄（可能異常結束，或在密碼欄收起），最後一筆 60.1 MB」。

## Behavior

1. 小標（US1）：狀態點加模型標籤（`modelVariantTag`，不寫死）。只在開發者模式打開時，出現在沒打字那一列的最左邊；打字時不佔候選列。點擊範圍 36 × 36 pt。VoiceOver 標籤是動作：「顯示鍵盤用量」「隱藏鍵盤用量」。選擇存在 App Group `ios.keyboard.usageShown`，預設關。
2. 用量（US2）：一行 9 pt 等寬數字。
   - CPU：本程序所有執行緒在上一秒用掉的 CPU 時間，100% 是一個核心。第一筆還沒有區間，顯示「CPU –」。
   - MB：`phys_footprint`，十進位 MB。
   - 餘：`os_proc_available_memory()`。iOS 回 0 時不顯示。
   - 位置：空白鍵左下角，在「空白」字樣下方。字樣左側只有約 78 pt，一行放不下，所以往下移一層。不攔截觸控，鍵盤仍是 270 pt 高。滑動游標時讓位給「移動游標」。
   - 變色：餘少於 15 MB 變橘，少於 8 MB 變紅加粗。8 MB 約等於一次模型載入（6–8.2 MB），也約等於一輪連續打字量到的最大增量（7.4 MB）；15 MB 約是兩倍。對比都 ≥ 4.5:1。
   - VoiceOver 略過這一行，不會每秒朗讀。
3. 取樣（US3）：每秒一次。關閉時沒有計時器，也不取樣；鍵盤收起就停。只讀數字，不讀不存文字。
4. 上一次怎麼結束（US4）：沿用 Spec 053 的紀錄檔，不加事件。摘要找出上一個鍵盤程序的最後一筆。它最後一個看得出顯示狀態的事件是 `appear`、`decode` 或 `segEdit` 時，標「沒有收起的紀錄（可能異常結束，或在密碼欄收起）」，不判斷是不是閃退；是 `disappear` 時，標「正常收起」。

## iOS acceptance (xcodebuild)

這些測試在 `xcodebuild test -scheme Taipo`（`iOS/UnitTests`），不在 `swift test`，所以不列入 traceability 檢查。

- US1: 開發者模式關時沒有小標；點小標會開關並記住選擇；熱區與標籤（`IOSKeyboardUsageTests`）。
- US2: 文字、門檻、對比、放得下、打字時仍在、高度不變（`IOSKeyboardUsageTests`）。
- US3: 一秒一次；關閉與收起後次數不再增加（`IOSKeyboardUsageTests`）。
- US4: 上一個程序沒有收起的紀錄或正常收起都看得出來（`IOSMemoryFlightRecorderTests`）。

## 已知限制

- 密碼欄不寫紀錄（Spec 058 SB27），所以分不出「異常結束」和「在密碼欄收起」，畫面把兩種可能都寫出來。
- 兩個 App 之間換手時，舊鍵盤的 `disappear` 可能寫在新鍵盤的 `appear` 後面。新鍵盤在下一次紀錄解碼前就結束的話，會被看成「正常收起」。
- 紀錄看不出原因。要分辨記憶體不足或程式錯誤，還要看系統的當機檔。
