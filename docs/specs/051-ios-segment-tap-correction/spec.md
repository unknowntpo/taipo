# Spec 051：iOS 送出前點詞改字面板（Scheme B）與候選列可靠點擊

Status: Active
Date: 2026-12-11
Traceability: enforced
Builds on: Spec 009（`KeyboardBridge`）、Spec 036（逐段改選）、Spec 037（iOS MVP）、Spec 043（Key2Text）、Spec 049（整句審閱、Beam 分段差異）、Spec 050（iOS 開發者模式、乾淨預設畫面）

## Intent

Eric 在 iPhone 上打一整句後，只能盲目接受第 1 候選，送出後再回頭改錯字。iOS 鍵盤沒有實體鍵盤的 `Tab`／`←`／數字選字，所以 Spec 049 的整句審閱在 iOS 用不到。

本 spec 讓使用者在送出前：

1. 在候選列尾端按「改字」。
2. 在原本鍵盤的位置（總高度仍是 270 pt）看到整句拆成的詞段，點錯的那一段。
3. 從同一位置的替代詞（其他整句候選、同音詞、原始按鍵英文）選一個；只改那一段。
4. 按「確認送出」一次送出改好的整句。

同時修正 Eric 回報的候選列問題：「選字的時候這些按鍵按了不一定有反應」。

## Evidence

- 2026-12-11 Eric 實機回報：候選列 `就能`、`就s/`、`就`、`究`、`舊`、`救` 點了常沒反應。
- `iOS/Keyboard/KeyboardView.swift`（`9bfcacb`）的候選列是 SwiftUI `ScrollView(.horizontal)` 內的 `Button`。拇指 2–4 pt 的晃動會被捲動手勢吃掉；Key2Text 非同步結果在手指按住時改寫 `@Published candidates`，SwiftUI 會取消這次按壓。
- `CompositionSession` 只在 `prepareSegmentsForReview()`（`Tab`／`←`）時才把 Key2Text 整句拆段，iOS 從來不會觸發。

## Example

2026-12-11 以 `swift test` 擷取，內建詞庫（`Sources/TaipoCore/Resources/zh.tsv`），鍵序 `ji3u3ru/␣ru4tj␣vup4ru04`，Key2Text 回傳 `我以經祭出信件`、`我已經寄出信件`：

| 步驟 | 動作 | 結果 |
| --- | --- | --- |
| 1 | 組字中 | 候選列尾端出現「改字」 |
| 2 | 按「改字」 | 270 pt 面板，詞段列 `我`｜`以`｜`經祭`｜`出`｜`信件`（規則引擎的詞界與 key span）；預設選中 `信件`（最後打的詞段） |
| 3 | 點 `經祭` | 替代詞：`經寄`（Beam）、`經濟`（整句候選對齊）、`經紀`、`驚悸`（同音詞）、`ru/ ru4`（原始按鍵） |
| 4 | 點 `經寄` | 組字變成 `我以經寄出信件`，其他詞段不變 |
| 5 | 點 `以` → `已`（Beam），按「確認送出」 | 輸入框得到 `我已經寄出信件`，沒有殘留的組字（marked text） |

## Behavior

1. **詞段來源**：`CompositionSession.segmentEditSnapshot()` 回傳目前顯示的詞段（文字、該段的原始按鍵、語言、是否標點、是否未完成尾段、單段 Beam 替代詞）與整句候選文字。它在內部呼叫 `prepareSegmentsForReview()` 取得拆段，讀完就還原 `tail`，所以 session 狀態與組字文字都不變。拆段後的文字若和 `markedText` 不同，就改用未拆段的詞段。沒有組字、正在原地重打（retype）或 Secure Input 時回傳 `nil`。
2. **詞段切分**：`SegmentCorrectionModel` 沿用 session 的詞段。超過 3 字的中文詞段，若注音音節數（以 `␣`、`3`、`4`、`6`、`7` 為界，只有空白的音節併入前一個）等於字數，就先拆成單字，再由左至右以詞庫最長匹配合併成 3、2、1 字詞。以聲調鍵切出的音節數不符時（v3.1 不打聲調、少打或手滑打錯聲調），改以大千注音的槽位順序（聲母 `1qaz2wsxedcrfv5tgbyhn` → 介音 `ujm` → 韻母 `8ik,9ol.0p;/-` → 可省略的聲調 ` 3467`）切成剛好等於字數的音節，例如 `xuvu0mup` → `xu`、`vu0`、`m`、`up`；有多種切法時，選與畫面上各字讀音（不看聲調）吻合最多、且是詞庫裡真實音節的那組。2–3 字的中文詞段若沒有 Beam 替代詞、且按鍵以聲調鍵切不出等於字數的音節（不打聲調、手滑或沒有按鍵），也一樣拆成單字，每個字才能單獨改。兩種切法都不符、或詞段混有英數字時，不用按鍵切分：連續的 ASCII 英數字是一個英文詞段，每個中文字一段，其他符號是標點段，空白丟掉（重組時依 Behavior 4 補回）。英文詞段整個詞一段。切分後的整句若和 `markedText` 不同，改用 session 原本的詞段。沒有改過任何段時，模型的文字就是 `markedText`，所以直接按「確認送出」一定送出看到的文字。
3. **替代詞順序**（去除重複與目前文字，最多 24 個）：
   1. 已改過的詞段：原本的文字（還原）。
   2. 該段的單段 Beam 替代詞。跨段（span 2–4）的 Beam 片語不列入，因為它會改到其他詞段。
   3. 整句候選對齊：與原整句比對共同前綴與後綴，差異完全落在該段的字元範圍內時，取該候選在同一範圍的文字。
   4. 同音詞（只取字數相同的詞）。來源有三個：
      - 正規化按鍵（去前導空白；`3`/`4`/`6`/`7` 後多餘的空白去掉）查 `exactChineseEntries(forKeys:limit: 48)`。
      - 同一組音節的每一種聲調（` `、`6`、`3`、`4`、`7`）。按鍵本身查不到（不打聲調）時，這些就是同音詞，依詞頻排序。
      - 畫面上各字的讀音（`SegmentCorrectionLexicon.zhuyinReadings(of:)`，`Decoder` 第一次改字時從內建詞庫建立單字 → 讀音反查表）：同調的詞，以及同音節其他聲調的詞。這是保底來源：按鍵是空的、切不齊、或 Key2Text 選了別的聲調（`離` ㄌㄧˊ 變成 `立` ㄌㄧˋ）時，每個中文字仍有同音字。
      同調的詞排前面。其他聲調的詞依詞頻排在前 8 個同調詞之後，所以同調字很多時（`xu4` 有 93 個單字）其他聲調的字仍排得進上限。
   5. 英文詞段：同一按鍵的中文詞。
   6. 原始按鍵：該段去空白的按鍵含英數字時列入（使用者其實想打英文），永遠排最後且一定留位置（其他來源最多 23 個）。
   標點詞段沒有替代詞，面板顯示「沒有其他候選」並保留「刪除這詞」。
4. **只改一段**：選替代詞只改那一段；刪除只移除那一段。重組文字的空白規則與 `CompositionSession.join` 相同：前後任一段是英文、且兩段都不是標點時，中間加一個空白。語言依新文字推斷（全 ASCII 且含英數字為英文）。
5. **進入條件**：有組字、不是 Secure Input、不是語音面板時，候選列尾端顯示「改字」。按下時先跑 `finishKey2TextBeforeCommitIfNeeded`，再取消 `pauseWork` 與 Key2Text 的等待中轉換；`convertAsync` 回呼在改字中不寫入 session。預設選中最後一個非標點詞段（使用者通常要改剛打的詞）；全是標點時選最後一段。開啟後 `KeyboardBridge.reassertMarked()` 不經「已顯示」比對，再寫一次組字文字：`KeyboardBridge` 只在文字和上次寫入不同時才寫，host 若自己丟掉了 marked text（例如 SwiftUI `TextEditor` 重繪），面板開著時輸入框就看不到組字。
6. **面板**：取代整個 270 pt 鍵盤（與語音面板相同，`ΔY = 0`）：提示列 20 pt + 詞段列 44 pt + 替代詞區 + 按鈕列 52 pt。提示列：左邊「左右滑動或點選要改的詞」，右邊是改後的整句（太長時截掉開頭）。詞段列：詞段 chip，選中的用強調色，並自動捲到看得見。中間：替代詞 chip（可捲動），或「沒有其他候選」。按鈕列：「返回鍵盤」、「刪除這詞」、「確認送出」，寬度依 `SegmentEditActionBarGeometry` 固定為扣掉邊距與間距後的 0.3、0.3、0.4（375 pt 寬時是 102.5、102.5、137 pt），任何寬度都不會有按鈕被擠成 0 寬。改字中輸入框的組字文字即時顯示改後的整句。
7. **送出**：`KeyboardBridge.commitEdited(_:)` 依序 `setMarked("")`、`unmark()`、`insert(text)`，並清空 session（不學習）。所有寫入都經過 `TextTarget`，所以 `HostTextChangeGuard` 的 begin/end 會觸發。整句被刪光時只清掉組字。
8. **返回鍵盤**：放棄這次改字，恢復原本的組字文字（`syncMarkedText()`），可以繼續打字。
9. **自動退出**：換頁、任何按鍵（`press*`、`insertDirect`、`tap`、`glideCursor`）、語音開始：先放棄改字並恢復組字，再做原本的動作。鍵盤消失與 Secure Input 切換：只關閉面板，不寫入 host（Secure Input 時組字依原本規則丟棄）。真的來自 host 的變更（`HostTextChangeGuard` 判定不是自己造成，例如游標移動）：只關閉面板，不寫入 host，組字的處理與改字前完全相同。若游標前的文字仍以改字中的整句結尾（或 host 不提供 `documentContextBeforeInput`），視為自己預覽的延遲回呼，面板保持開啟。這避免在 host 已移動游標時重寫 marked text 造成重複文字；LINE 等 App 延遲送來的 `textDidChange` 最多只會關掉面板，不會丟字。
10. **候選列可靠點擊**：候選列與面板 chip 改用 UIKit `UIScrollView`（`delaysContentTouches = false`）。每個 chip 的點擊區是整個列高（候選列 40 pt）。手指移動 ≤ 12 pt 算點擊；捲動手勢取消了點擊但手指整次位移（`panGestureRecognizer.translation`，不是內容位移）≤ 12 pt 時，放開仍算點擊。手指按住期間，新的候選列表先暫存，放開後才重畫。點擊以按下時的快照（索引 + 文字）解析：目前列表同一索引仍是同一文字就選它；否則選同文字的第一個；都沒有就送出「組字中尾段換成那段文字」的整句（保留前面已固定的子句）；尾段不在組字結尾時不動作，避免丟字。面板的詞段與替代詞 chip 也以索引 + 文字解析，文字不在目前列表時不動作。`accessibilityIdentifier("candidate-<index>")` 不變。
11. **詞段列滑動選段**：除了點詞段，手指在詞段列上左右滑動時，手指下的詞段（`SegmentScrubResolver`：在 chip 範圍內選該 chip；在間隙選較近的；超出兩端選端點）立即成為選中段，替代詞跟著更新。每換一段（`SegmentScrubTracker` 只在索引改變時回報）且觸覺回饋開啟時，`UISelectionFeedbackGenerator` 輕震一次。詞段列因此不再用手指捲動，改由自動捲到選中段（兩側各留 36 pt）。候選列與替代詞區的點擊與捲動不變。只改 chip 樣式時（例如選中段移動）就地重設樣式，不重建 chip，所以手指的追蹤不會中斷。

12. **改一字，後半句自動重生**（Prefix-constrained re-decoding，2026-12-12 Owner 核准）：使用者把第 `i` 段換成替代詞後，若 `i` 之後還有非標點詞段、沒有任何 `> i` 的詞段被手動改過、沒有刪過詞段、Key2Text 開啟且不是 Secure Input，就以 `segments[0...i]` 重組的文字當強制前綴，讓 Key2Text 重新產生後半句：
   - 只在組字整句就是一次 Key2Text 結果時進行（`CompositionSession.key2TextKeysForWholeComposition`：沒有固定子句、`hasGeneratedForCurrentBuffer`）。按「改字」時擷取這組按鍵與 soft keys（`spatialTouchBuffer`），並在 worker 上先跑一次 encoder（`IOSKey2TextEngine.prepareForcedPrefix`）。
   - `ByteLevelBPEEncoder` 把前綴編成 output token（與 `output_tokenizer.json` 相同：`U+4E00–9FFF` 逐字隔離、GPT-2 ByteLevel regex、依 merges 順位合併）。前綴先轉成模型原生形式：中文字旁的空白去掉（模型寫 `我要meeting`，面板顯示 `我要 meeting`）；ASCII 詞之間仍有空白時不重生。前綴是空的、編不出、含特殊 token、解碼回來不相同、或長度 ≥ `cacheLen − 1` 時不重生。
   - `Key2TextConverter.convertWithForcedPrefix` 在 `<bos>` 之後逐步餵入前綴 token（KV cache 因此以使用者選的前綴為條件），再 greedy 解到 `<eos>`，只回傳前綴之後產生的文字。keys 與 soft keys 相同時重用上次的 encoder 輸出。整段在 `autoreleasepool` 內。
   - 回到主執行緒時，面板仍開著且從發出請求後沒有任何變更（`SegmentEditController` 的 revision 相同）才套用：後半句與目前尾段（忽略空白）不同且非空時，`0...i` 不動，`i+1...` 換成重生的詞段。重生文字沿用原尾段按鍵，依 Behavior 2 切分，所以每段都有同音詞；重生的詞段不算手動改過，仍可再改（再改時它之後的詞段同樣重生）。重生的詞段沒有整句候選對齊（沒有原句範圍）。
   - 延遲：encoder 已預熱時 forced-prefix decode 中位數 Mac 約 16 ms、iPhone Air 模擬器約 28 ms（SE29）。面板關閉時釋放 encoder 快取與 tokenizer 表（`IOSKey2TextEngine.releaseForcedPrefixResources`）。

## Acceptance

### Behavior
- SE1: 快照的詞段與 `markedText` 一致、帶有原始按鍵；取快照前後 `markedText`、`segmentCursor`、候選數不變；Key2Text 單段整句被拆成詞段。
- SE2: 超過 3 字且音節數相符的中文詞段被拆成 1–3 字的詞；音節數不符時拆成單字（不打聲調時依槽位順序切音節，見 SE22）；中英混合時英文詞整個一段、標點獨立、重組後與原句相同；英文詞不拆。
- SE3: 替代詞包含單段 Beam 替代詞、整句候選在該段範圍的文字、同字數同音詞（`ru4` 含 `寄` 與 `記`）、英文詞段的中文詞、原始按鍵；不含目前文字、跨段片語與重複。
- SE4: 選替代詞只改該段；改後再改另一段，兩段都保留；已改過的段第 1 個替代詞是原文字；刪除只移除該段；中文段換成原始英文按鍵時前後加空白。
- SE5: 狀態機：Secure Input 或沒有組字時不能進入；進入後預設選中最後一個非標點詞段（全是標點時選最後一段）；取消回傳 `nil` 且不再作用中；送出回傳改後文字並結束。
- SE6: `commitEdited` 之後 host 文字是改後整句、`marked` 為空、session 緩衝區為空；寫入順序是 `mark ""`、`unmark`、`insert <text>`；整句刪光時不呼叫 `insert`。
- SE7: 返回鍵盤（`syncMarkedText`）恢復原本的 marked text；`previewMarked` 後再按鍵，組字回到 session 的文字。
- SE16: `reassertMarked()` 在 host 丟掉 marked text 後（`syncMarkedText()` 因比對相同而不寫）仍寫回組字文字，不 commit 任何字；沒有組字時不寫。
- SE17: 滑動選段：x 在 chip 範圍內選該 chip，在間隙選較近的，超出兩端選端點，沒有 chip 或 x 非有限值時為 `nil`；從目前選中段開始滑不回報，之後每換一段回報一次。
- SE18: 按鈕列三個按鈕在 375 pt 與 420 pt 寬時都 ≥ 70 pt，總寬不超過鍵盤寬；iOS 單元測試在 375 pt 與 420 pt 實際排版 `SegmentEditActionBar`，量到三個按鈕都 ≥ 70 pt。
- SE19: [manual] 實機：按「改字」後輸入框顯示組字文字；在詞段列左右滑動時選中段跟著手指並輕震，替代詞即時更新；按鈕列三個按鈕在 iPhone SE 與 iPhone Air 都看得到、點得到。
- SE8: [manual] 實機：「改字」只在有組字時出現；密碼欄不出現；面板高度與鍵盤相同（LINE、Threads、Safari 網址列不跳動）；在 Safari 網址列、Shopee 搜尋、Instagram 留言、LINE 送出後只有一份改好的文字。
- CT1: 點擊快照解析：同索引同文字選該索引；列表重排時選同文字的新索引；文字消失時送出「尾段換成該文字」的整句並保留固定子句；尾段不在結尾時不送出；空快照不動作。
- CT2: 按住期間送來的列表被暫存不顯示；放開後顯示最後一份；沒有按住時立即顯示。
- CT3: 拖曳距離 ≤ 12 pt 算點擊，> 12 pt 不算。
- CT4: [manual] 實機快速點候選列 30 次，30 次都有反應；刻意橫向滑動時列可捲動且不誤選。

- SE24: 把第 0 段 `立` 換成 `離`（假 converter 對前綴 `離` 回 `線語音`）：轉換器收到的前綴是 `離`，整句變 `離線語音`，第 0 段仍是 `離`，`editedIndices == [0]`；每一段都能列替代詞不當機，重生的 `線` 有同音詞；重生的段可再改，改後它之後的段再重生；session 端到端：Key2Text 結果是整句時 `key2TextKeysForWholeComposition == "xuvu0mup"`，還沒有結果時為 `nil`。
- SE25: 後面的段已手動改過時不重生、不覆蓋（只改第 0 段）；改最後一段不重生；suffix 為 `nil`、空白、或與目前尾段相同時不變；刪過詞段後不重生；發出請求後又有變更時，舊請求的結果不套用。
- SE26: `ByteLevelBPEEncoder` 對 `output_tokenizer.json` 的 11 個固定字串（純中文、中英混合、全形標點、`U+4E00–9FFF` 以外的字、數字、連續空白）與 Hugging Face `tokenizers` 的 id 完全相同；模型原生前綴去掉中文旁的空白，ASCII 詞間有空白時為 `nil`。
- SE27: 前綴 token 在 `<bos>` 之後以連續 position 餵入，只回傳之後產生的 id；前綴空白、編不出、沒有 encoder、keys 為空、前綴後立刻 `<eos>`、或前綴塞滿 cache 時回傳 `nil`；keys 與 soft keys 相同時 encoder 只跑一次；取消時丟出 `cancelled`。
- SE28: 真實 v3.1 int4 CoreML（`~/Library/Application Support/Taipo/models/key2text-v3p1-softkey-int4`）：`xuvu0mup` greedy 為 `立顯語音`；強制 `離` → `線語音`（`離線語音`）；強制 `離線` → `語音`；強制 `立` → `顯語音`；`xuv0mup` 強制 `離線` → `語音`；`ji3ul4 meeting` greedy 為 `我要meeting`，強制 `我` → `要meeting`；預熱後 10 次 forced decode 中位數 < 100 ms。
- SE29: [measure] 預熱後 forced-prefix decode：Mac `.cpuOnly`（swift test Debug）中位數 15.5 ms（`CoreMLPrefixRedecodeTests` 印出 `Spec 051 SE29`）；2026-12-12 iPhone Air 模擬器 Debug（`xcodebuild test` 的 `IOSKey2TextPrefixRedecodeTests`，印出 `[IOS_PREFIX]`）中位數 28.2 ms、p90 36.6 ms，連續 150 次 `phys_footprint` 第 51–60 次與第 141–150 次平均差 < 2 MiB（實測 −0.27 MiB），面板關閉時 `releaseForcedPrefixResources()` 釋放 encoder 快取與 tokenizer 表，之後可重新載入。iOS 實機延遲未量測。
- SE30: [manual] 實機：打 `xuvu0mup` 得到 `立顯語音`，按「改字」把 `立` 換成 `離`，後半句自動變成 `線語音`，輸入框即時顯示 `離線語音`；先改 `語` 再改 `立` 時 `語` 不被覆蓋。

### Failure and retry
- SE9: 拆段後文字與 `markedText` 不同時，快照改用未拆段的詞段（文字仍等於 `markedText`）；模型切分會改變空白時改用原詞段，未改過的模型文字等於 `markedText`。
- SE10: 詞段沒有按鍵或按鍵不是注音、且詞庫沒有讀音反查（例如測試用的假詞庫）時，沒有同音詞也不當機；標點詞段替代詞為空。
- SE20: Owner 回報重現：`立現語音` 一整段，按鍵是不打聲調的 `xuvu0mup`、規格字面的 `xuv0mup`（ㄒㄢ 不是真實音節）或空字串時，拆成 `立`、`現`、`語`、`音` 四段，每段都有同音字（不再顯示「沒有其他候選」）：`立` 含 `離` `力` `利` `理`；`現` 含 `線` `先` `顯`；`語` 含 `雨` `與`；`音` 含 `因` `陰` `銀`。部分有聲調的 `xu6vu0m3up ` 拆成 `立`、`現`、`語音`，`立` 仍有 `離`、`現` 仍有 `線`。2 字的 `立現`（`xuvu0`）拆成兩段。
- SE21: 有聲調的按鍵（`立`、`xu4`）：前 8 個同音字都是同調字，之後才有其他聲調的字；`離`、`理` 仍在 24 個以內。
- SE22: 音節切分：`xuv0mup` → `xu v0 m up`；`xuvu0mup` → `xu vu0 m up`；`xu6vu0m3up ` → `xu6 vu0 m3 up `；以聲調鍵切出的數目已相符時沿用（`ji3 u3` → `ji3 `、`u3`）；切不出時為 `nil`；`xu0` 對 `立安` 切成 `xu`、`0`。讀音反查：`立` → `xu4`，`現` 第一個是 `vu04`，`音` → `up `，`語` 含 `m3` 與 `m4`；建立反查表 < 150 ms（swift test Debug 實測約 27 ms）。
- SE23: 端到端：session 打 `xuvu0mup`、Key2Text 給 `立現語音`、`segmentEditSnapshot()` 進入面板，四段都有替代詞；把 `立` 改成 `離`、`現` 改成 `線` 後送出 `離線語音`（swift test 與 iOS 單元測試各一）。
- SE11: 正在原地重打或 Secure Input 時快照為 `nil`。
- SE12: 替代詞或刪除的索引越界時不改任何東西。
- SE13: [manual] 改字中 host 游標移動：面板關閉、沒有寫入 host、沒有重複文字；之後按鍵的行為與改字前相同。

### Budget
- SE14: [measure] 進入面板（快照 + 切分 + 第 1 段替代詞）< 250 ms；2026-12-11 iPhone Air 模擬器 Debug 建置實測 74.72 ms（`xcodebuild test` 的 `IOSSegmentEditTests.testSnapshotAndReplacementsAreFast` 印出 `Spec 051 SE14 panel open`）。主要成本是 `prepareSegmentsForReview()` 的規則引擎解碼，只在按「改字」時發生一次。

### Observability
- SE15: [manual] 預設畫面不出現任何除錯文字；「改字」是候選列尾端唯一新增的元素。

## Non-goals

- 不學習改過的字（iOS 鍵盤不學習，Spec 037 OD6）。
- 不在面板內重打某段（Spec 049 的 retype）。
- 不改 macOS 的 `Tab` 審閱流程。

## Open Decisions

- OD1：「返回鍵盤」放棄改字（不保留到組字）。保留需要讓 session 接受任意文字當組字，超出本 spec。
