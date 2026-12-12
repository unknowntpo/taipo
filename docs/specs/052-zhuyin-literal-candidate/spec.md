# Spec 052：候選列的注音文字面候選（macOS 與 iOS 共用）

Status: Active
Date: 2026-12-12
Traceability: enforced
Builds on: Spec 001（解碼與候選）、Spec 036（候選與學習）、Spec 043（Key2Text 整句）、Spec 051（iOS 改字面板）

## Intent

使用者有時要打的就是注音符號本身（注音文）：`ㄏㄏ`、`ㄎㄎ`、`ㄅㄅ`、`ㄛ`。目前候選列只有中文、英文與原始按鍵，打不出注音文。本 spec 在候選列加入一個「按鍵照字面轉成注音符號」的候選，不搶第 1 名，也不在英文單字上出現。

## Evidence

- 2026-12-12 Owner 核准需求：`cc` 要能選 `ㄏㄏ`、`i` 要能選 `ㄛ`；英文 `Threads`、`chill`、`meeting` 不要出現亂碼注音。
- `CompositionSession.candidates` 是 macOS 候選窗與 iOS 候選列（`currentDisplayCandidates.prefix(12)`）共同的來源。

## Example

2026-12-12 以 `swift test` 擷取（內建詞庫）：`su3cl3` 的第 1 候選是 `你好`，注音文 `ㄋㄧˇㄏㄠˇ` 排在中文候選之後；`cc` 的候選中有 `ㄏㄏ`（不是第 1 個）；`meeting` 的候選沒有任何注音符號。

## Behavior

1. **對照**：`Layout.bopomofoLiteral(forKeys:)` 把每個大千鍵換成鍵帽上的注音符號，聲調鍵 `6` `3` `4` `7` 換成 `ˊ` `ˇ` `ˋ` `˙`，空白是分隔符號、直接丟掉（例如 `hpai` → `ㄘㄣㄇㄛ`、`su3cl3` → `ㄋㄧˇㄏㄠˇ`、`up ` → `ㄧㄣ`）。有任何非空白字元不是大千鍵、或沒有剩下任何符號時回傳 `nil`。
2. **位置**：`CompositionSession.candidates` 每次被指定時都經過 `withZhuyinLiteral`（唯一的組裝點，macOS 與 iOS 共用），以 `tailKeys` 產生注音文候選（`source == .zhuyin`），插在第 1 名之後、開頭連續的中文候選之後，最多排在第 `zhuyinLiteralMaxPosition`（5）個位置，所以在 iOS 前 12 個與 macOS 第一頁內。永遠不在第 1 名；候選列為空時不加。
3. **不加的情況**：已有同文字的候選（不重複）、英文模式、段落游標或原地重打中、去空白後超過 `zhuyinLiteralMaxKeys`（16）鍵（整句不是注音文）、或超過 2 鍵且按鍵讀起來是英文：第 1 候選或規則引擎的第 1 候選（Key2Text 結果之外的第一個）是純 ASCII。1–2 鍵（`i`、`k`、`2`、`cc`、`dd`、`11`）一律提供。
4. **不學習**：選了注音文候選照樣送出它，但不寫入個人詞庫（尾段與鎖定詞段都不學），所以之後不會因為學習而搶到第 1 名。`promote` 不把注音文移到第 1 名，並以一次指定完成移動，不會產生重複的注音文。
5. **改字面板**：`segmentEditSnapshot()` 的整句候選不含注音文候選，所以它不會變成 Spec 051 詞段的替代詞。
6. **deepen**：`deepen()` 比較新舊候選時也套用 Behavior 2，注音文不會讓「沒有變化」被誤判成有變化。

## Acceptance

### Behavior
- ZL1: `2`→`ㄉ`、`i`→`ㄛ`、`k`→`ㄜ`、`cc`→`ㄏㄏ`、`dd`→`ㄎㄎ`、`11`→`ㄅㄅ`、`hpai`→`ㄘㄣㄇㄛ`、`su3cl3`→`ㄋㄧˇㄏㄠˇ`、`xu6`→`ㄌㄧˊ`、`ru4`→`ㄐㄧˋ`、`2k7`→`ㄉㄜ˙`、`up `→`ㄧㄣ`、`ji3 u3`→`ㄨㄛˇㄧˇ`；空字串、只有空白、`Threads`、`a!`、`hi?`、`é` 為 `nil`。
- ZL2: session 打 `i`、`k`、`2`、`cc`、`dd`、`11` 時候選含對應注音文、只出現一次、不在第 1 名、在前 12 個內、`source == .zhuyin`。
- ZL3: `su3cl3` 第 1 名仍是 `你好`；`ㄋㄧˇㄏㄠˇ` 之前全是中文候選，位置 ≤ 5。
- ZL4: `Threads`、`meeting`、`chill` 的候選沒有任何注音符號。
- ZL5: 學習開啟時選 `ㄏㄏ` 送出 `ㄏㄏ`，再打 `cc` 第 1 名不是 `ㄏㄏ`。
- ZL8: `promote` 注音文的索引回傳 false、候選不變；`promote` 其他候選後注音文只出現一次、不在第 1 名。
- ZL6: Key2Text 結果 `你好` 進來後仍是第 1 名，注音文仍在；改字面板的整句候選沒有注音符號。

### Failure and retry
- ZL7: [manual] macOS 與 iOS 實機打 `cc` 可在候選列點選 `ㄏㄏ` 送出；打 `Threads`、`meeting` 沒有注音符號候選；長句（超過 16 鍵）沒有注音文候選。

## Non-goals

- 不提供注音文的聲調一聲符號 `ˉ`（空白一律當分隔）。
- 不改原始按鍵（`.literal`）候選的行為。

## Open Decisions

- 無。
