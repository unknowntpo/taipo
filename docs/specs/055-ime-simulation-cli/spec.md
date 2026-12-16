# Spec 055：E2E 輸入法模擬與診斷 CLI（`taipo sim`／`trace`／`model`）

Status: Active
Date: 2026-12-15
Traceability: enforced
Builds on: Spec 036（段落編輯）、Spec 043／046（Key2Text、Beam=4／Greedy）、Spec 048（個人記憶）、Spec 052（注音文候選）、Item #179（v0.1.2 Mac 實體鍵盤 priors）

## Intent

解釋「打 X 為什麼出 Y」時，要看規則引擎、Key2Text B1／B4、候選整形 guard 和 `CompositionSession` 最後送出的字。以前只能裝 App 手打，或分別跑 `taipo explain` 和 `taipo-key2text convert` 再自己拼。本 spec 讓一個指令跑完整條路徑，並能批次回歸。

## Example

`taipo trace jo3 --model <v4.2> --domain mac`（2026-12-15）：規則引擎 `1.委 2.唯 3.尾 4.偉`；Key2Text B1 `唯`，B4 `唯 尾 偉 緯`；`↓` 第一個是 `唯`；Tab 聚焦段落 0；guard `withZhuyinLiteral, Key2Text`；Enter 送出 `唯`。

## Behavior

1. `TaipoSim` target（`TaipoCore` + `TaipoIME` + `TaipoKey2Text`，不連 CoreML、不進任何 App）驅動真的 `CompositionSession`。Key2Text 是 `(keys, beam) -> [String]` closure，同一個 `(keys, beam)` 只算一次。
2. `--profile mac` 照 `TaipoIMEApp` 的 session 設定（整句、標點留在組字、Mac priors、學習開）；`--profile ios` 照 iOS 鍵盤（學習關、無 Mac priors）。所有設定 closure 都明確給值，不讀使用者的 defaults。
3. 暫停（`pause`）＝ App 的 `schedulePause`：`deepen()`，再 Beam=4 `insertGenerated`。每個按鍵先走 `Key2TextPolicy.finishBeforeCommit`（Enter Greedy beam 1，Tab Beam=4），再 `handle`。模型永遠會回答：不模擬 200 ms 逾時。
4. 個人辭典預設是空的暫存檔。`--user-dict` 只會被複製到暫存檔再用，模擬時的學習不會寫回。`seedLearned`／`--dirty-memory` 透過 `Decoder.learn`（或 `manual: true` 用 `addManualEntry`）寫入；讀不回來就整個 case 報錯。
5. 每個 case 用兩個獨立 session：探測 session（打字 → 規則引擎列表 → pause 模式先暫停 → `↓` 列表 → 按 Tab）與主 session（打字 → `actions`，預設 `pause,enter`；fast-enter 為 `enter`）。
6. guard：`CompositionSession.onGuardFired`（預設 nil，App 不設）回報實際改變列表的整形步驟與 `patchGeneratedWithPersonalMemory`；`PureDigitVerbatimGuard` 由公開 API 判斷；`Key2Text` 表示模型答案改變了候選列表。只列出最後 buffer（Enter 作用的那個）觸發的 guard，不含前綴（`rel` 的 `re`）。
7. `taipo sim` 讀 JSON（陣列或 `{"cases": [...]}`）或 TSV（`id\tkeys\texpected[\tmode]`），印 PASS／FAIL、每個失敗的 expected／got、guard、前幾個候選；有失敗或錯誤時 exit 1。模型每次執行只載入一次。
8. 模型資料夾：`--model`，否則 `$TAIPO_KEY2TEXT_MODEL`，否則 `Key2TextModelFiles.resolveDirectory`（使用者資料夾、再來已安裝 App 的內建副本，只讀）。`--domain mac|ios` 在模型沒有該 token 時警告並忽略。
9. `taipo explain|query|batch` 與 `taipo-key2text` 行為不變。

## Acceptance

### Behavior
- SM1：附帶的 `Tests/TaipoSimTests/Cases/macos-threads-regression.json` 與 TSV 格式可解析；每個 action 與 seed 都被接受。
- SM2：mac profile 暫停跑 Beam=4；`rex` 送出 `rex`，回報 `withMacPhysicalKeyboardPriors`。
- SM3：`482910` 兩種模式都不呼叫模型、原樣送出，回報 `PureDigitVerbatimGuard`。
- SM4：fast-enter 用 beam 1 commit wait；pause 用 Beam=4。
- SM5：dirty memory 的 learned 在 #1、原樣仍在列表、不影響其他按鍵；讀不回來的 seed 報錯。
- SM6：`--user-dict` 的檔案在學習後位元組不變。
- SM7：錯誤期望列出 expected／got、guard、候選，table／json／md 都標 FAIL。
- SM8：Tab 聚焦段落並列出選項；trace 印出五個階段。
- SM9：未知 action 在執行前被拒；iOS profile 沒有 Mac priors。
- SM11：guard 只列最後 buffer 的；`re` 有 `withMacPhysicalKeyboardPriors`，`rel` 沒有。
- SM12：`expectTop4Contains` 只看 #1–#4；fast-enter 的 Greedy 答案改變列表時回報 `Key2Text`。
- SM13：每個 `SimResult` 帶 `elapsedMs`（該 case 探測與主流程的總毫秒數），`--format json` 輸出可見；`scripts/k2t_snapshot_bench.py` 以它計算 p50／p95。

### Budget
- SM10: [measure] 附帶回歸組（41 個 case）在 release build、真模型下一次執行（模型載入一次）3 秒內跑完：`.build/release/taipo sim Tests/TaipoSimTests/Cases/macos-threads-regression.json --model <dir> --domain mac`。2026-12-15 實測：load average 約 8 時 v4.2 `--domain mac` 執行 1616 ms、載入 138 ms，int4 `--domain none` 執行 1739 ms、載入 130 ms；load average 約 50–100 時兩者約 2.5 秒。

## Non-goals

- 不模擬 200 ms 顯示逾時、IPC helper 行程、AppKit／UIKit 事件。
- 不讀真正的 `user.json`；不安裝 App。
