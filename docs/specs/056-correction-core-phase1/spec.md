# Spec 056：改字核心重構 Phase 1（全量查詢、排序、分頁，原地改字與一步復原）

Status: Active
Date: 2026-12-16
Traceability: enforced
Builds on: Spec 051（iOS 點詞改字）、Spec 052（注音文候選）、Spec 037（語音 IPC）、Item #179（verbatim fallback）、Item #199

## Intent

iOS 1.1 要把改字區做成全螢幕同音字格。現行 `SegmentCorrectionModel.replacements(at:)` 在資料層就截斷：每組讀音只查 48 筆、所有來源共用 24 格。輸入 `u4` 時，公開詞表有 132 個相異單字，畫面最多只看得到 24 個。

本 spec 只改 `Sources/` 與 `Tests/`，不動 `iOS/`。目的是先給 Phase 2 一個乾淨的 API：

- 資料層回傳全部候選。
- 排序層決定順序。
- 畫面層自己分頁。

另修三個同區問題：

- 組中文時，候選列出現 `b0c.jrm,2` 這類按鍵亂碼。
- 等待麥克風授權時按取消，授權回來後仍開始錄音。
- macOS 無聲調詞段（`urul4` 顯示「以教」）按 `←` 無法拆成單字。

## Evidence

- `Sources/TaipoCore/Resources/zh.tsv` 的 `u4` 有 132 列，132 個相異單字（2026-12-16 以 Python 逐列解析）。
- 架構稽核 2026-12-16 #1 與 #2：`SegmentCorrection.swift` 的 48／24／8 上限；`AppVoice.swift` 的 `cancelTapped()` 不撤銷待授權請求。
- UI/UX 設計師回饋 2026-12-15 #1：候選 #2 出現 `b0c.jrm,2`。
- Owner 2026-12-16 macOS 實測：`urul4`（以教）的 `↓`→`←` 停在兩字詞段。

## Example

`SegmentCorrectionModel` 收到一段 `text: "一"`、`keys: "u4"`：

- `SegmentCorrectionModel.queryHomophones(of: "一", keys: "u4", lexicon:)` 回傳的 `.exact` 詞正好是 132 個相異單字。其他聲調的字（例如 `以`，u3）另標 `.cross`。
- `allReplacements(at: 0)` 回傳其餘 131 個同調字（目前的「一」除外）、其他聲調字，以及 `u4` 原始按鍵一次。
- `page(at: 0, index: 0, size: 24)` 到最後一頁的聯集等於 `allReplacements(at: 0)`。
- `replacements(at: 0)` 與重構前相同：前 23 個非原鍵候選加原鍵，共 24 格。

## Behavior

1. **全量查詢**：`SegmentCorrectionModel.queryHomophones(of:keys:lexicon:)` 查詢時不設筆數上限（`limit: .max`）。它回傳每個相異詞一次，並保留文字、`toneMatch`、詞頻分數與查詢順序（`queryIndex`）。顯示中的文字也在結果內。
   - `toneMatch == .exact`：以實際打的鍵碼查到的詞。鍵碼是空的時，以畫面字讀音查到的同調詞也算 `.exact`。
   - `toneMatch == .cross`：同音節其他聲調的詞，以及鍵碼非空時由畫面字讀音查到的詞。
   - 同一個詞同時出現在兩類時，保留 `.exact`。
2. **排序**：`rankHomophones` 沿用 Spec 051 Behavior 3a 的順序：同調詞的前 `exactToneHead`（8）個排最前，接著是依詞頻排序的其他聲調詞，再接剩下的同調詞。顯示中的文字不列入。
3. **全部替代詞**：`allReplacements(at:)` 依 Spec 051 Behavior 3 的來源順序列出全部替代詞，不截斷：還原、Beam、整句對齊、同音詞、英文段的中文詞、原始按鍵。原始按鍵最多出現一次，永遠排最後。每個 `Replacement` 帶 `source`、`toneMatch` 與 `fullIndex`（在全部替代詞中的位置）。
   - 同音查詢找到的詞，不論由哪個來源先列出，都帶查詢給的 `toneMatch`。實際快照的 Beam 與整句候選常重複同音字，它們保留原來源與位置，但仍標 `.exact` 或 `.cross`。原始按鍵與查詢沒找到的詞標 `.notApplicable`。
4. **舊視圖不變**：`replacements(at:)` 是全部替代詞上的 24 格視圖。英文詞段只保留查詢前 8 筆中的中文詞（與重構前相同）。前 8 筆中的詞若已由其他來源列出，不由第 9 筆補位。之後取前 23 個非原鍵候選加原鍵；沒有原鍵時取前 24 個。iOS 1.0 的 `SegmentEditController` 繼續用它。
5. **分頁**：`CorrectionPage.slice(_:index:size:)` 與 `SegmentCorrectionModel.page(at:index:size:)` 從全部替代詞切出一頁，帶 `pageIndex`、`pageSize`、`pageCount`、`totalCount`。所有頁的聯集等於全部替代詞，頁與頁不重複。`size <= 0` 或超出範圍的頁回傳空頁。頁數以商與餘數計算，`size` 或 `index` 為 `Int.max` 也不溢位。
6. **原地改字**：`InlineCorrectionSession` 以 `SegmentCorrectionModel` 的值快照保存改字狀態。
   - `openPicker(at:)` 回傳 `InlineCorrectionTarget`，記下詞段索引、詞段文字、`revision`，以及每次開啟遞增的 `openID`。
   - 每次 `openPicker`（包括開啟失敗）與 `closePicker` 都撤銷前一個 target。`apply`、`candidates(for:)`、`page(for:)` 共用同一個有效性檢查：target 必須是目前開著的那一次開啟。所以切換詞段、收合，或收合後重開同一段之後，舊點擊回傳 `.stale`，候選回傳空。
   - `apply(_:to:)` 只換掉目標詞段，回傳新整句與該段在整句中的字元範圍。它不產生後半句重生請求，其他詞段一字不變。套用後選字格自動關閉。
   - target 已撤銷、`revision` 已變或詞段文字已不同時，`apply` 回傳 `.stale`；替代詞為空或目標是標點時回傳 `.invalid`。兩者都不改任何文字。
7. **一步復原**：每次成功的 `apply` 保存套用前的快照。`undoLastInlineCorrection()` 還原到該快照，且只能復原一步。復原後 `revision` 遞增，舊的 target 失效。
8. **收合不丟字**：`closePicker()` 只關閉選字格，已套用的替代詞保留在 `text`。這取代 Spec 051 OD1 在新 API 上的行為；舊的 `SegmentEditController.cancel()` 不變。
9. **過期刷新不得改變目標**：`refresh(with:requestedAt:)` 只在三個條件都成立時接受新快照：`requestedAt == revision`、選字格沒有開著、沒有已套用的改字。所以選字格開著時，格子內容不會在手指下改變。接受時 `revision` 遞增，先前取得的 target 失效；之後用舊 target 點選會得到 `.stale`。
10. **不把按鍵亂碼當候選**：組中文時（非英文模式），`CompositionSession` 的候選整形鏈（`shaped`）第一步是 `withoutGibberishVerbatim`。只有 `#1` 已是中文時它才動作。它移除解碼器附在後面的 `.literal` 候選，條件是：
    - 不是 `#1`（Enter 送出的候選永遠保留），也不是這組按鍵的 Key2Text 結果本身產生的文字；
    - 文字全由大千注音鍵組成（小寫字母、數字、`,./;-`，不含空白），且含字母；
    - 不是合法英數 token：不是 `./`、`../`、`/`、`--`、`-x` 開頭，不含 `://`，不以 `www.` 開頭，也不是 `PureDigitVerbatimGuard` 保護的數字；
    - 有正向證據（`isGibberishVerbatimKeys(_:lexicon:)`）：文字能依大千槽位順序切成至少兩個音節，每個音節在詞表中有中文詞（只有注音符號的條目不算；最後一個音節可以未打完），而且同一種切法有下列任一項：
      - `8`、`9`、`0`、`,`、`;` 當韻母，緊接在同一音節的字母之後，且不是最後一鍵（`b0` ㄖㄢ、`u0` ㄧㄢ、`u,` ㄧㄝ）；
      - 至少兩個音節以聲調鍵 `3`、`4`、`6`、`7` 結尾（`su3cl3`）。
    `b0c.jrm,2`、`xuvu0mup`、`ru,4a;` 會被移除。`log4j`、`k8s`、`3d`、`h2o`、`v5`、`gpt4`、`mp3`、`npm`、`x86`、`node.js`、`vue.js`、`e.g.`、`ie9`、`m3u8`、`hello,` 沒有正向證據，保留原文候選。`rex`、`env`、`npm`、`zsh`、`./foo`、`--flag` 的 verbatim fallback 不受影響。
11. **取消撤銷授權請求**：`VoiceSessionController` 每次請求麥克風授權時（start URL 與 `ensureStandbyS2ForPiP` 兩條路徑）產生遞增的請求編號。`cancelTapped()` 撤銷等待中的請求。授權回呼的編號與目前不符時，既不呼叫 `beginRecording`，也不寫 `.micDenied`；PiP 路徑以 `completion(false)` 回報。取消後重新開始，只有新的請求能開始錄音。
12. **無聲調詞段可拆字**：`CompositionSession` 拆多字中文詞段（`splitMultiCharacterTailPieces`、`splitMonolithicTailIfNeeded`）時，若以聲調鍵切出的音節數不等於字數，改用 `SegmentCorrectionModel.zhuyinSyllables(_:count:text:lexicon:)` 的大千槽位順序切分，再換回 UTF-8 位移。
    - 只有每個音節去掉聲調後都是對應字的讀音（`zhuyinReadings`）時才採用。模型猜的片語（`npm` 顯示成「生育」）因此保持整段，Item #179 的 `npm` 候選仍在。
    - 在 `splitMonolithicTailIfNeeded`，這一步排在「規則引擎詞段取代 Key2Text 文字」的 fallback 之前，所以讀音吻合時保留模型的文字（`urul4ru.4` 顯示「以教舊」，不會變成「教就」）。
    - 字數相符時 `alignText` 沿用規則詞段的鍵長。若對齊後有中文字落在不是其讀音的鍵上（「以教」對到 `ur`｜`ul4`），而整段能通過上述逐字讀音校驗，改用校驗後的鍵段（`u`｜`rul4`）。否則保留對齊結果。
    - 個人記憶對齊仍只用聲調鍵切分。

## Acceptance

### Behavior
- CC1：`u4` 的全量查詢中，`.exact` 詞正好是 zh.tsv 的 132 個相異單字，不截斷、不重複。
- CC2：`allReplacements` 對「一」`u4` 回傳其餘 131 個同調字，原鍵只出現一次，`fullIndex` 連續。以真實 `CompositionSession.segmentEditSnapshot()`（`u4` 回灌「亦、意、藝、譯」或「一、意、以」）建模時，131 個同調字全為 `.exact`，跨調字保留 `.cross`。
- CC3：分頁聯集等於全部替代詞，各頁不重複；`u4` 加上「一」聯集為 132 字。`Int.max` 的頁大小與頁碼不溢位。
- CC4：`replacements(at:)` 的輸出與重構前快照相同（10 組固定輸入）；英文段 `ok`、鍵 `u4`、Beam「一」時與重構前相同，不多出「億」。
- CC5：`apply` 只換目標段，不產生重生請求，其他段不變。
- CC6：`undoLastInlineCorrection` 還原一步，第二次回傳 false。
- CC7：`closePicker` 後已套用的替代詞仍在 `text`。
- CC8：過期刷新被拒；選字格開著時刷新被拒；選字格關閉後的新刷新使舊 target 回傳 `.stale`；有改字時刷新被拒。開第 0 段再開第 1 段、開後收合、收合後重開同一段，舊 target 都回傳 `.stale` 且候選為空。工作階段 A 開第 0 段後收合，工作階段 B 再開第 0 段，把 A 的 target 交給 B 時，B 的候選為空、`apply` 回傳 `.stale`，B 不變。
- CC9：Key2Text 結果下 `b0c.jrm,2` 與 `xuvu0mup` 不出現在候選；規則解碼時它們不與其他候選並列（解不出任何字時保留唯一的 literal）；Key2Text 自己產生的 `hello,` 保留。`rex`、`env`、`npm`、`zsh`、`./foo`、`--flag` 仍出現。模型回「然後」時 `log4j`、`k8s`、`3d`、`h2o`、`v5`、`gpt4`、`mp3`、`npm`、`c99`、`c89` 的原文仍在候選中（1–4 個字母加 1–4 位數字的名稱一律保留）。
- CC10：取消後授權回來，`recorder.starts == 0`，也沒有寫 `.micDenied`；取消後以同一 session ID 重新開始，舊回呼不錄音，新回呼只錄一次；PiP 授權被撤銷時回報 false。
- CC11：`urul4`（以教）、`1urul`（比較）、`urul4ru.4`（以教舊）按 `↓`、`←` 可停在單字，文字不變；每段的鍵為 `u`｜`rul4`、`1u`｜`rul`、`u`｜`rul4`｜`ru.4`；「教」那一格的第一頁含「覺、較、校」，不含「要、藥、樂」。`npm`（生育）保持整段。

## Non-goals

- 不改 `iOS/`。Phase 2 才把全螢幕同音字格接到 `InlineCorrectionSession`。
- 不改 `refine` 的斷詞查詢上限（`segmentationLookupLimit`，48）：它判斷詞是否存在，改了會改變切分。
- 不改個人記憶的音節對齊。

## Open Decisions

- OD1：收合後若使用者繼續打字，Phase 2 要決定先送出改後整句，還是讓 `CompositionSession` 接受改後文字。
