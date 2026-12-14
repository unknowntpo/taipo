# Spec 054：iOS Key2Text v3.1／v4 A/B 切換與 EN 26 鍵 AI 容錯

Status: Active
Date: 2026-12-13
Traceability: enforced
Builds on: Spec 037（iOS MVP、IV29 只記數字）、Spec 043（Key2Text）、Spec 050（開發者模式）、Spec 053（記憶體黑盒子、`liveModels`）

## Intent

Eric 要在自己的 iPhone 上盲測 Key2Text v3.1 與 v4，判斷 v4 是否值得當預設。兩個模型都打包進 App，但同一時間只能有一個 CoreML 模型在記憶體裡：Spec 053 剛把鍵盤從 167 MB 修回 50 MB 左右，A/B 不可以讓記憶體翻倍。

另外，v4 在英文 26 鍵誤觸上 exact match 62.87%、中文幻覺 0%（Stage 2B eval，不需要 `<en>` token）。EN 鍵盤目前每個字母直接送進 App，打錯就留錯。本 spec 讓 EN 鍵盤（v4 載入時）整句組字、用 Top-3 軟鍵交給 v4 修正，例如 `practoce` → `practice`。

## Evidence

- 2026-12-13 macOS CLI（`taipo-key2text convert`，one-hot 鍵、beam 1）：
  - v3.1：`hello world` → `此高lo world`；`pleaze help me` → `please help 與`（純英文會吐中文）。
  - v4：`hello world` → `hello world`；`this is a good practoce of using it` → `this is a good practice of using it`；`pleaze help me` → `please help me`。
  - v4 beam 1：`consumer group` → `consuber group`；beam 2：`#1 consumer group`。
- 兩個 iOS 5 檔子集大小相同（26.575 MiB）。`KeyEncoder` weight sha256：v3.1 `ef56f2f6…`、v4 `11d36f39…`。

## Example

開發者模式 → 「模型版本（A/B 盲測）」選 v4。EN 鍵盤打 `this is a good practoce`（第 4 個字的 `i` 打到 `o`）：marked text 顯示原樣 `this is a good practoce`；暫停 0.12 秒後候選列第一個是 `this is a good practice`，第二個是原樣。按 Return：App 收到 `this is a good practice`，沒有換行。

## Behavior

1. `IOSKey2TextModelVariant`：`v31`（資料夾 `key2text-v2`）、`v4`（資料夾 `key2text-v4`）。設定 `ios.key2text.modelVariant` 存使用者選擇；解析時，選擇的版本有打包就用它，否則 v4 有打包用 v4，否則 v3.1。
2. `IOSKey2TextEngine` 一次只持有一個 `Key2TextConverter`。`selectModelVariant(_:)` 換版本時，先在 worker queue 上丟掉舊 converter、`malloc_zone_pressure_relief`，再由下一次 decode 懶載入新資料夾。worker 是 serial queue，所以舊模型一定先釋放才載入新模型。換版本同時讓進行中的 decode 失效、清除結果快取。
3. 鍵盤在 `reloadSettings`（出現時、每 0.35 秒內第一次按鍵）套用模型版本；組字中不換，等組字結束後才換。
4. 遙測多一個數字欄位 `activeVariantCode`（0 未載入、31、4），只記代碼。開發者 pill 顯示實際載入的版本標籤 `v4`／`v3.1`。
5. 設定 `ios.key2text.enKey2TextEnabled`（預設 `true`）：EN 26 鍵 AI 容錯。只有同時符合下列條件才啟用：`key2TextEnabled`、`enKey2TextEnabled`、非 Secure Input、EN 頁、模型已打包、不在記憶體警告保留期、選用的模型是 v4。v3.1 不啟用，因為它會把英文改成中文（見 Evidence）。
6. EN AI 模式下，觸控用目前 EN 鍵盤的 26 鍵幾何算 Top-3 高斯軟鍵（與注音同一個 `computeTopKSoftKeys`），並略過 `InvisibleTouchResolver` 的字首改寫，避免雙重修正。大寫字母的軟鍵候選也轉大寫（與 eval 相同）。
7. `EnglishKey2TextComposition` 保存原樣按鍵與 1:1 軟鍵。空白鍵加入空白、繼續組字（整句給 v4 上下文）。marked text 永遠是原樣輸入，不閃爍。候選列：v4 結果（與原樣不同時）在前，原樣在後。
8. Commit 規則：Return 只送出組字（不換行）；標點、切換 `注`／符號頁、語音、點候選、App 端游標移動都會先送出組字。App 的 `textDidChange` 若只是自己 marked text 的回音（游標前文字仍以它結尾，或 App 不提供前文／前文為空），組字保留。送出內容是目前按鍵的 v4 結果；沒有結果時同步等最多 0.25 秒（beam 1），仍沒有就送原樣。原樣結尾有空白、模型結果沒有時補回空白。
9. 大小寫：使用者按 Shift／CapsLock 打的字母，模型輸出對應的字也保持。字數相同時逐字套用（全大寫字全大寫、首字母大寫則首字母大寫）；字數不同時只套用整句第一個字母。
10. 模型結果含非 ASCII 字元（中文幻覺）、換行、或空字串時丟棄，送原樣。組字達 120 鍵時先送出再繼續。
11. EN 暫停轉換用 beam 2（beam 1 會把正確的 `consumer` 改成 `consuber`），commit 時同步路徑用 beam 1。
12. Secure Input：EN 與注音都完全不經 Key2Text、不組字、不算軟鍵，直接插入。`enKey2TextEnabled == false` 時 EN 行為與原本 `insertDirect` 完全相同。
13. Host App 開發者模式區塊：「模型版本（A/B 盲測）」segmented picker（v3.1／v4），以及「EN 26 鍵 AI 容錯」開關。一般模式不顯示。
14. 打包：`iOS/Vendor/key2text-v4` 是選用資料夾（`project.yml` `optional: true`）。`upload-testflight.sh` 對每個打包的模型資料夾檢查：5 個必要檔案、沒有 `SharedDecoderStepB4.mlmodelc`、沒有 `.mlpackage`、≤ 27 MiB。

## Acceptance

### Behavior
- AB1: 26 鍵 EN 幾何上任一點的 Top-3 軟鍵機率和為 1、遞減排列、第一名是最近鍵；按鍵中心以外 0.58 偏向鄰鍵時鄰鍵出現在 Top-3。
- AB2: `EnglishKey2TextComposition` 加字、空白、刪除後 marked text 等於原樣、軟鍵與按鍵 1:1、大寫字母的軟鍵候選為大寫。
- AB3: 模型結果只套用在相同按鍵上；按鍵改變後舊結果失效；含中文、換行、空字串的結果被丟棄。
- AB4: 大小寫套用：`This is a Good day` 的 Shift 字母在模型小寫輸出上被保留；字數不同時只保留第一個字母大寫；全大寫字保持全大寫。
- AB5: Commit 文字：有結果用結果、沒有用原樣；原樣結尾空白被補回；候選列順序為 [結果, 原樣]，相同時只有一個。
- AB6: 達 120 鍵時 `isFull` 為真；非 ASCII 字元不能加入。
- AB7: [measure] `IOSKey2TextSettings`：`modelVariant` 預設與回退（只有 v3.1、兩者都有、選了未打包的版本）、`enKey2TextEnabled` 預設 `true` 且可持久化（`xcodebuild test -scheme Taipo -only-testing:TaipoIOSUnitTests/IOSKey2TextABTests`）。
- AB8: [measure] `IOSKey2TextEngine` 在 v3.1 與 v4 之間來回切換 4 次並各 decode 一次：每次載入前，先前載入的 CoreML 網路都已釋放（weak 參照為 nil），峰值常駐模型數 1；遙測 `activeVariantCode` 跟著變（同上指令）。
- AB9: [measure] `KeyboardModel` 的 EN 路由：EN AI 啟用時字母進入組字；`enKey2TextEnabled == false`、Secure Input、或選用 v3.1 時直接插入（同上指令）。
- AB10: [measure] 模擬器真 CoreML v4：`hello world`、`this is a good practoce of using it`（含 0.58 偏移軟鍵）→ 含 `practice`、`consumer group` 通過（`xcodebuild test -scheme Taipo -only-testing:TaipoIOSUnitTests/IOSKey2TextABTests`）。
- AB11: [measure] Spec 053 MF10 不退步：20 次 `KeyboardViewController` 生命週期後 `liveModels` 差 0（`xcodebuild test -scheme Taipo -only-testing:TaipoIOSUnitTests/IOSKeyboardLifecycleLeakTests`）。

### Observability
- AB12: [manual] 實機：開發者模式切 v3.1／v4，pill 顯示對應版本標籤；EN 鍵盤打 `pleaze` 後按 Return 得到 `please`。

## Non-goals

- 不改 `Key2TextConverter` 的 `<en>` token 對齊。
- 不在一般使用者模式顯示 A/B 選項。
- 不把 Tatoeba 署名放進 App 介面；`THIRD_PARTY_NOTICES.md` 記錄 v4 訓練資料署名（`Sentences from Tatoeba, https://tatoeba.org (CC BY 2.0 FR)`），公開發布前再決定 App 內呈現。
