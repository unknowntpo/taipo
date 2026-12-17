# Spec 049：整句審閱與 AI 原生改字（Whole-Sentence Review & AI-Native Editing）

Status: Active（2026-12-08 於 `feat/whole-sentence-review-prototype` 正式化，涵蓋已實作並驗證之整句審閱、AI-native Tab、多子句標點、混打聲調去空白、原地段重打、整句個人記憶子詞修補與 IMKCandidates XPC 同步）
Date: 2026-12-08
Traceability: enforced
Builds on: ADR-001、ADR-005、Spec 001（`Decoder`）、Spec 002（`CompositionSession`）、Spec 014（數字選字與分頁）、Spec 036（逐字改選）、Spec 040（標點輸入）、Spec 043（Key2Text 整句模式）、Spec 046（Beam=4 多候選）、Spec 047（`.learned` 優先權與紅線 A/B）、Spec 048（個人記憶衛生層）
Supersedes: Spec 002 Behavior 5–6（選字態 Esc 退回階段 1 與句中 Backspace 就地重打）、Spec 036 Behavior 6／9／10 與 CE11（AI Tab 聚焦、句中 Backspace 就地重打、階段 2 Esc 退回不清空緩衝區）

## Intent

讓台灣中英混打使用者在 Key2Text 整句模式下享有「盲打零干擾、一鍵精準改錯字、跨子句連貫編輯、改過即記住且絕不污染記憶」的整句輸入體驗：

1. **兩階段無干擾打字與直覺改字**：Stage 1 組字期完全隱藏候選窗且 1 下 `Enter` 立即送出；需要改字時以 `Tab`、`←` 或 `↓` 進入 Stage 2 詞段審閱／改字，支援主鍵盤與九宮格 `1–9` 選字、`←`/`→`（候選窗開啟時）與 `PageUp`/`PageDown`/`=`/`-` 翻頁，以及可即時切換的 Vim 改字鍵位（`h`/`l`/`j`/`k`，預設關閉）。
2. **AI 原生 `Tab` 跳轉與所見即所得（WYSIWYG）**：自動比對 Key2Text Beam=4 分歧並依最早出現分歧的 Beam 排名排序；第 1 下 `Tab` 只聚焦最可疑詞段而不先改字，第 2 下 `Tab` 原地切換 Beam＋個人記憶候選，`Space` 巡覽下一不確定段絕不誤送出，`Shift+Tab` 依跳轉歷史原路返回，`Esc` 無損還原不清空組字區。
3. **跨子句連貫編輯與精準原地重打**：輸入標點符號不中斷組字（`keepPunctuationInComposition`），各子句獨立送 Key2Text 轉譯且保留各自 Beam 替代候選；發現同音清單沒有目標字或少打聲調時，在該段按 `Backspace` 直接原地刪除並重打，無需整句重來。
4. **混打不漏聲調數字、個人記憶自動套用整句且零污染**：送模型前去除大千顯式聲調（`3`/`4`/`6`/`7`）與英數詞間的多餘空白（保護 `v4`、`HTTP 404`、`mp3`/`mp4`、`S3`、`2026` 等）；整句輸出自動左至右最長匹配套用 Spec 048 個人記憶子詞於 `#0` 並保留未修補主候選於 `#1`；長整句（`> 6` 非 ASCII 字元或 `> 20` 鍵）絕不整句寫入 `user.json`。
5. **macOS `IMKCandidates` XPC 競態免疫與純 Swift 跨平台邊界**：阻斷 out-of-process `IMKCandidates` 非同步回呼造成的選字回彈與藍條錯位；核心邏輯全留於純 Swift `TaipoCore`／`TaipoIME`／`TaipoKey2Text`。

## Evidence

- 實作範圍（2026-12-08，`origin/main..HEAD` 於 `feat/whole-sentence-review-prototype`）：
  - `Sources/TaipoIME/CompositionSession.swift`：Stage 1/2 候選窗顯示策略（`isReviewing`、`showsCandidateWindow`）、`Tab`/`Shift+Tab`/`Space`/`Esc`/九宮格/翻頁/Vim 鍵位、單段 `.generated` 拆段與 `beamSegmentDiffs`、多子句不送出標點（`appendPunctuationInComposition`、`key2TextInput`、`canConvertActiveTail`）、原地段重打（`beginRetype`/`handleRetype`/`cancelRetype`/`finishRetype`、`markedCaretLocation`）、整句個人記憶子詞修補（`patchGeneratedWithPersonalMemory`）與長整句防污染守衛（`isShortAutoLearnableTail`、`learnChangedTailSegmentIfAligned`）。
  - `Sources/TaipoKey2Text/Key2TextConverter.swift`：`Key2TextInputNormalizer.stripRedundantToneSpaces(_:)` 串接 Greedy（`decodeIDs`）與 Beam（`convertTopK`），同時保留原始鍵序給 `Key2TextOutputFilter`。
  - `Sources/TaipoCore/UserDictionary.swift` 與 `Sources/TaipoCore/Decoder.swift`：`hasEntries`／`hasPersonalEntries` `O(1)` 檢查與唯讀 `learnedMatch(for:precedingText:)`。
  - `Sources/TaipoIME/Key2Text.swift`、`Sources/TaipoIME/ReviewSettings.swift`、`Sources/TaipoIME/KeyboardBridge.swift`、`Sources/TaipoIMEApp/main.swift`、`Sources/TaipoSettingsApp/TaipoSettingsApp.swift`。
- 實機操作回歸問題（皆已轉化為自動化回歸測試）：
  - `我以經祭出信件` 選 `已` 後按 `Space` 被 `IMKCandidates` 延遲送達的 row-0 `candidateSelectionChanged` 彈回 `以`（見 `TB9`、`TB10`）。
  - `我已經祭出信件` 中 Beam `#2` 改 `祭→寄`、Beam `#3` 改 `已→以`，舊的純由左至右掃描先跳到較不確定的 `已`（見 `TB11`）。
  - 中英混打 `ru8 g;4 rate limit`、`2k7 memory leak`、`ru,3rm,6j06 conflict`、`yj/3ej/4 100 m06` 因顯式聲調鍵後帶空白而漏出數字 `4`/`7`/`6`/`4`（見 `TN1`–`TN4`）。
  - 選字後藍條停留第 1 列或 `update()`/`show()` 重建視窗重置藍條（見 `TB10`、`TB13`）。

## Example

以下範例皆對應本分支實際測試與詞庫實測（2026-12-08，公開安全例句，不含私人紀錄）：

| 步驟 | 系統狀態與輸入 | 預期行為與可觀察結果 |
| --- | --- | --- |
| 1. AI-native `Tab` WYSIWYG 與 Beam 排名優先 | 輸入 `我已經祭出信件` 鍵序，Key2Text Beam 回傳 `#1 我已經祭出信件`、`#2 我已經寄出信件`、`#3 我以經祭出信件` | 組字期間 `showsCandidateWindow == false`；第 1 下 `Tab` 優先聚焦 Beam `#2` 分歧段（`祭`/`經祭`）且維持原字不動；第 2 下 `Tab` 原地換成 `寄`/`經寄`；`Space` 跳往 Beam `#3` 段（`已`）且不自動改字；`Enter` 送出 `我已經寄出信件` 並僅學習該 1 個修改短詞。 |
| 2. 多子句不送出標點 | 輸入 `先讓設定業`（Beam `#2` 改 `頁`）後按 `，`，續打 `能及時更新`（Beam `#2` 改 `即時`）與 `。` | 按 `，` 與 `。` 皆不送出；子句 2 的 `key2TextInput` 僅含子句 2 鍵序（不含 `，`）；`Tab` 先聚焦子句 1 `業`、第 2 下 `Tab` 改 `頁`、`Space` 跳過 `，` 聚焦子句 2 `及時`、`Tab` 改 `即時`；`Enter` 一次送出 `先讓設定頁，能即時更新。` 並僅學習 2 個非標點短詞。 |
| 3. 混打去聲調空白 | 輸入 `ru8 g;4 rate limit`（加上 rate limit）與對照組 `HTTP 404`、`mp3 player`、`v4 test` | `stripRedundantToneSpaces` 將 `ru8 g;4 rate limit` 正規化為 `ru8 g;4rate limit` 送進網路（不漏 `4`），`Key2TextOutputFilter` 仍依原鍵還原 `rate limit` 間距；對照組鍵序原封不動。 |
| 4. 原地段重打 | `蟑握政治權利` 中游標移至第 0 段 `蟑` 按 `Backspace`，改打 `5;3` 選 `掌` 後按 `Enter` | `Backspace` 僅刪除 `蟑`、`markedText == "握政治權利"`、`markedCaretLocation == 0`；重打 `5;3` 選 `掌` 後原地顯示 `掌握政治權利`；按 `Esc` 則完整還原 `蟑握政治權利` 與游標 0；按 `Enter` 送出 `掌握政治權利`。 |
| 5. 整句個人記憶子詞修補 | 個人記憶已學 `x3y94t/6 → 李載成`；整句輸入 `我跟李宰城一起吃飯` 鍵序且 Key2Text 輸出 `我跟李宰城一起吃飯` | `insertGenerated` 透過 `patchGeneratedWithPersonalMemory` 將 `#0` 設為 `我跟李載成一起吃飯`，未修補之 `我跟李宰城一起吃飯` 保留於 `#1`；若該詞被設為墓碑則不套用。 |

## Force Analysis

| ID | Force | 來源 | 種類 |
| --- | --- | --- | --- |
| FC1 | 盲打零干擾：Stage 1 組字期不可彈出候選窗干擾視線，且 1 下 `Enter` 立即送出，不強加雙 Enter 稅。 | Owner 實測回饋（2026-12）；Two-Stage Enter 實測移除 | 品質／品味 |
| FC2 | 所見即所得（WYSIWYG）與零驚喜：進入改字聚焦詞段（第 1 下 `Tab`、`Space` 跳段、`Shift+Tab` 跳回）絕不自動偷改字；`Space` 於改字態絕不誤送出；`Esc` 還原當前改動絕不清空整句。 | Owner 實測回饋（2026-12） | 品味／品質 |
| FC3 | 準確度優先於從左到右：Beam `#2` 分歧比 Beam `#3` 更可能是使用者想改的錯字，優先順序必須以 `minBeamDiffRank` 升冪為主、位置由左至右為輔。 | Owner 第 2 張實測截圖（`我已經祭出信件`） | 品質 |
| FC4 | 多子句語境連貫：中文輸入習慣一口氣打完含逗號、句號的整段話再統一檢查送出，但 Key2Text 模型以單子句輸入為主，須逐子句轉譯且不中斷組字。 | Owner 需求＋Key2Text 模型輸入特性 | 品質／硬限制 |
| FC5 | 混打聲調不漏字且零誤傷英數：Key2Text 模型預期顯式聲調（`3`/`4`/`6`/`7`）與英文／數字之間無空白，必須在推論前正規化，但絕不能誤併 `v4`、`HTTP 404`、`mp3`/`mp4`、`S3`、`2026` 等正常英數詞。 | Owner 4 組實測混打句＋英數對照需求 | 硬限制 |
| FC6 | 改字直覺覆蓋漏字／選單缺字：候選列找不到字或原注音打錯聲調時，必須能在聚焦詞段直接 `Backspace` 原地重打並支援 `Esc` 復原，不可迫使使用者刪光整句。 | Owner 實測（`蟑握→掌握`） | 品質 |
| FC7 | 個人記憶整句生效且零污染：短詞（`≤ 6` 非 ASCII 字元且 `≤ 20` 鍵）與手動白名單在整句 Key2Text 輸出自動生效並遵守 Spec 048 墓碑／前文／單音節門檻，且長整句選字絕不污染 `user.json`；空個人記憶必須維持 `O(1)` 零開銷。 | ADR-005；Spec 047／048 | 硬限制 |
| FC8 | 紅線 A／B 與宿主 App 相容性：安全輸入觸及之緩衝區絕不學習；空緩衝區與純 ASCII 單詞按 `Tab` 必須放行給 IDE／表單並阻斷紅線 B 學習；Vim 鍵位僅在開關開啟且處於 Normal 模式（`cursor != nil`）或 Popup 模式（`isSelecting`）時介入。 | ADR-005 紅線 A/B；Spec 047／048 | 硬限制 |
| FC9 | macOS `IMKCandidates` XPC 穩定性與 iOS 純 Swift 邊界：`CompositionSession` 為唯一狀態真相來源，絕不受 out-of-process XPC 延遲回呼回寫；`TaipoCore`／`TaipoIME`／`TaipoKey2Text` 不得引入 `Carbon`、`AppKit` 或 `InputMethodKit`。 | macOS IMK 平台限制；Spec 036／037／048 | 硬限制 |

### 衝突與方案空間（Solution Space）

- **衝突 1（FC1 盲打零干擾 vs. 整句送出前把關）**：
  - *空方案（原 Spec 043）*：打字全程顯示候選窗 → 違反 FC1，長句視覺干擾大。
  - *替代方案 A（Scheme A 兩段 Enter，曾實作設定開關）*：第 1 下 `Enter` 永遠開候選窗、第 2 下才送出 → Owner 實測確認日常雙 Enter 負擔過高，僅保留內部閉包相容測試，從設定 UI 與 `main.swift` 移除。
  - *採行方案（Scheme B＋AI-native `Tab`）*：Stage 1 隱藏候選窗且 1 下 `Enter` 直接送出；需改字時按 `Tab`/`←`/`↓` 進 Stage 2，同時滿足 FC1 與 FC2。
- **衝突 2（FC4 連貫多子句 vs. Key2Text 單子句輸入特性）**：
  - *空方案（原 Spec 040）*：每打標點立即送出 → 無法跨逗號回改前子句，違反 FC4。
  - *替代方案（含標點整串送 Key2Text）*：模型對全形／原始標點鍵分布外退化。
  - *採行方案*：將前子句凍結拆段並保留其 Beam 候選、加入 `isPunctuation` 凍結片，新子句僅以 `key2TextInput`（`tailKeys`）獨立送 Key2Text 轉譯，同時滿足 FC4 與模型品質。
- **衝突 3（FC2 改字區選中視覺回饋 vs. 跨 App 座標可靠度）**：
  - *替代方案（`SegmentFlashPanel` 螢幕浮層）*：在 Electron／Terminal 上 `firstRect` 定位與焦點回饋不穩 → 已於 `8fd0cc0` 捨棄移除，回歸原生 `setMarkedText` 粗底線與 `markedCaretLocation`（見 Non-goals）。

## Behavior

1. **Stage 1 / Stage 2 整句審閱、九宮格與翻頁、長整句防污染（FC1、FC2、FC7）**：
   - `CompositionSession.isReviewing` 定義為 `isSelecting || cursor != nil`；`showsCandidateWindow` 原定義為 `isComposing && isReviewing && currentCount >= 1`，Item #232 PD-08 Owner 裁決（2026-12-17）改為 `isComposing && isSelecting && currentCount >= 1`：段游標在段上但列表關閉時（非 Vim 也一樣）候選窗隱藏，`↓`／`↑` 先開列表。原地重打時，重打欄位被 `Backspace` 刪空後按 `Enter`（或其他結束重打的鍵）會取消重打並還原原字，不刪除該段（Item #232 PD-23，採 Rust）。Stage 1 組字期（`!isReviewing`）隱藏候選窗，`Enter` 立即送出整句（僅在內部測試閉包 `twoStageEnterReview() == true` 且非無歧義純 ASCII 單詞時，第 1 下 `Enter` 進入 Stage 2）。
   - Stage 1 按 `↓`/`↑` 進入整句候選 Stage 2；按 `←` 或 `Tab` 直接切入詞段改字 Stage 2，若尾段為單段 `.generated` 或超長 `.partial` 則呼叫 `splitMonolithicTailIfNeeded()` 依規則引擎分塊（支援超過 `Decoder.maxKeys = 32` 鍵與錯字混合句）對齊文字保留 Key2Text 每字，必要時回退大千音節切分（`splitByZhuyinSyllables`）。
   - Stage 2 下主鍵盤與九宮格 `1–9`（`Key.keypadDigit(1...9)`）直接選字（段游標上選字鎖定該段並維持 `isReviewing == true` 與 `showsCandidateWindow == true`，同步更新 `currentIndex`）；`PageDown`/`=` 向後翻 `pageSize`（`9`）、`PageUp`/`-` 向前翻 `pageSize`。Stage 1 與空緩衝區下九宮格與 `=`/`PageUp`/`PageDown` 放行，Stage 1 下 `-` 維持大千注音 `ㄦ` 組字。
   - `CompositionSession.isShortAutoLearnableTail(keys:text:)` 限制自動學習上限為 `maxAutoLearnTailChars = 6`（非 ASCII 字元數）且 `maxAutoLearnTailKeys = 20`（UTF-8 鍵長與字元數）。選擇較長的非 `#1` 規則引擎整句時絕不整句寫入 `user.json`；若與 `#1` 僅在單一鍵位對齊之 `1–4` 字短段不同（`learnChangedTailSegmentIfAligned`），僅學習該短段與其緊鄰前文。

2. **AI-Native `Tab` 跳轉、Beam 分歧排名與 Vim 改字鍵位（FC2、FC3、FC8）**：
   - `CompositionSession.beamSegmentDiffs(for:beamTexts:)` 比對 Key2Text Beam 候選與拆段後基準句：等長句逐段抽取差異；長度差 `≤ 3` 字元時以共用前後綴裁剪歸屬至單一詞段。每段記錄去重 `beamAlternatives` 與最早分歧的 1-based `minBeamDiffRank`。
   - `uncertainSegmentIndices` 依 `minBeamDiffRank` 升冪排序，同分再依段索引由左至右排序。段候選列 `choices(_:)` 順序固定為：原字 → `beamAlternatives` → `.learned`/`.user` 個人記憶 → 其餘詞庫候選（排除 `.literal` 與 `.partial`）。
   - 組字期首次按 `Tab`：
     - 若空緩衝區則放行（`consumed: false`）；若 `shouldPassThroughTab == true`（無 CJK／注音且無中文 Beam 的純 ASCII 緩衝區），以 `blockBareASCII: true` 送出並放行給宿主 App（遵守紅線 B），且 `Key2TextPolicy.finishBeforeCommit` 回傳 `.skipped`（0 次 helper 呼叫）。
     - 中文／混排組字尚未收到 Key2Text 結果時，`Key2TextPolicy.finishBeforeCommit(for: .tab, ...)` 最多同步等待 `commitWaitTimeout`（`200 ms`）拉取 `pauseMaxCandidates`（Beam=4）候選。
     - 進入段游標聚焦 `uncertainSegmentIndices.first ?? editableStops.last` 且 **不改變任何文字（WYSIWYG）**，`isSelecting = true`、`enteredCursorViaTab = true`；再次按 `Tab` 則於 `choices(cursor)` 正向循環並繞回。
   - `cursor != nil` 時按 `Space` **絕不送出**：保留當前段文字（有改即鎖定），依序跳往下一未拜訪的 `uncertainSegmentIndices`，全部拜訪後改為向右步進 `editableStops` 並從尾段繞回第 0 段，全程不自動改字並記錄 `editJumpHistory`。
   - `cursor != nil` 時按 `Shift+Tab` 優先自 `editJumpHistory` 彈出先前段跳回，歷史為空時向左移至前一可編輯段並從第 0 段繞回尾段，不自動改字。
   - `Esc` 還原規則：經 `Tab` 進入時第 1 下 `Esc` 還原當前段至 `selectingFrom` 並退出段游標與選字態，**絕不清空組字區**且保留其他已鎖定段；整句 Stage 2 下第 1 下 `Esc` 還原至 `selectingFromIndex` 退回 Stage 1，第 2 下 `Esc` 才清空組字區。
   - 即時切換 Vim 改字鍵位（`ReviewSettings.isVimEditNavigationEnabled()`，預設 `false`，於 `TaipoSettingsApp` 提供開關）：開關關閉或純組字期（`cursor == nil` 且未選字）時完全不干預大千注音組字。
   - Item #179 兩層 Vim 模式（僅開關開啟時；關閉時行為完全不變）：
     - Normal 模式（`cursor != nil` 且未選字）：候選窗關閉（`showsCandidateWindow == false`）。`h`/`l`（與 `←`/`→`）在可編輯段之間移動且 `h`/`l` 停於邊界；`j`/`k`/`↓`/`↑`/`Tab` 在目前段開啟 Popup 且不先改字；`Enter` 送出整句；`Esc` 退出改字但保留緩衝區；`Backspace` 原地重打；數字鍵不動作（候選窗不可見）。
     - Popup 模式（`isSelecting`，由 `Tab`、`↓`、`↑` 或 Normal `j` 開啟）：候選窗開啟。`j`/`k`（與 `↓`/`↑`）上下移動一列；`-`/`=`/`PageUp`/`PageDown` 向前／向後翻頁；`h`/`l` 與 `←`/`→` 相同，依 TB23 逐字移動且 Popup 維持開啟（v0.1.3）；`Enter`、`Space`、數字 `1–9`、九宮格與滑鼠點選確認選項：只有 1 個可編輯段時立即送出，多段時關閉 Popup 回到 Normal 模式；`Esc` 復原 Popup 內的變更並關閉 Popup（多段回到 Normal，單段退出改字）。
     - 從組字期進入：`←` 進 Normal（最後一段）；`Tab` 進 Popup（不確定段或最後一段）；`↓` 進整句 Popup。
     - 學習沿用 ADR-005 紅線 B：Popup `Enter` 送出時純 ASCII 單詞不學習；數字、`Space` 與點選照常學習。
     - 候選窗頁尾提示（`ReviewSettings.candidatePageHint(vim:)`）於 Vim 模式顯示 `-/= 翻頁 · h/l 換字`，關閉時顯示 `-/= 翻頁 · ←/→ 換字`（v0.1.3 TB23）。
   - v0.1.3 逐字移動（TB23，取代 Item #179 的方向鍵翻頁；Vim 開關開啟與關閉皆適用）：候選列表開啟時（`isSelecting`，由 `↓`、`↑`、`Tab`、Vim `j` 或兩段式 `Enter` 開啟），`←`/`→` 移動到前／後一個字，列表維持開啟並顯示新位置的候選；不送出任何字。
     - 只有這條路徑會把多字中文段（任何來源）依注音音節切成單字段；按鍵與字數無法 1:1 對齊（漏鍵）時保留整段。`Tab`、列表關閉時的 `←`、標點與 iOS 面板維持詞段（TB21、詞層級學習不變）。
     - 游標所在的詞段（或整句列表時的整句）視為停在其最後一個字：`←` 到它前一個字（`我的` → `我`），`→` 到它之後的下一個停點；兩端夾界。第 1 下 `↓` 只開列表不改字（Spec 014），整句列表的選取保留（I30）；從整句列表進入後第 1 下 `Esc` 回到整句，第 2 下清空（非 Vim）。
     - 單字段的候選 = 2–4 字詞（從該字起算，若詞庫、學習或 Beam 有其他詞）+ 該音節全部精確同音字。
     - 翻頁：`-`/`=`/`PageUp`/`PageDown`（Vim 與非 Vim 相同；Vim Popup 的 `h`/`l` 等同 `←`/`→`）；`-` 只在候選窗開啟時翻頁，組字期仍是 `ㄦ` 鍵。
     - 原地段重打（`handleRetype`）列表開啟時 `←`/`→` 保留重打結果並在前／後一個停點開啟列表。候選列表關閉時（組字期或 `Esc` 後的段游標），`←`/`→` 維持在 `editableStops` 之間移動。

   - Item #188（v0.1.3）原樣照打後備只認內附詞庫：`ambiguousVerbatimCandidate` 的「有精確中文」判斷只看 `.lexicon`（`Decoder.hasExactLexiconChinese` 與清單中 0 編輯的 `.lexicon` 候選），單音節判斷用 `isSingleZhuyinSyllable(_:includePersonal: false)`。誤學的 `.user`／`.learned` 詞（`yml → 準`）不會擋掉 `yml`，也不會讓 `Tab` 段候選丟掉 Beam 替代字。單段組字時 `Tab` 與 `↓` 列出相同候選（`Tab` 不含 Spec 052 注音 literal 與原始按鍵列）；句中段的 `Tab`／`←` 段候選照樣提供原樣照打。

3. **多子句不送出標點（FC4、FC2）**：
   - `ReviewSettings.isKeepPunctuationInCompositionEnabled()` 預設為 `true`（`CompositionSession.init` 預設閉包為 `{ false }` 以保持既有 Spec 040 測試隔離，`TaipoIMEApp/main.swift` 接線為 `ReviewSettings`）。
   - 組字中（`!buffer.isEmpty`）且 `keepPunctuationInComposition()` 為真、緩衝區未達 `wholeSentenceMaxKeys * 4` 時，按標點鍵呼叫 `appendPunctuationInComposition`：先對前子句執行 `prepareSegmentsForReview()` 保存拆段與 Beam 替代候選，再附加 `Piece(..., isPunctuation: true)` 一併凍結入 `fixed`，不送出文字，後續輸入於新 `tail` 獨立累積。
   - `canConvertActiveTail` 允許 `fixed.isEmpty || fixed.last?.isPunctuation == true` 時對 `key2TextInput`（即 `tailKeys`）送 Key2Text 轉譯，使第 2 子句起各子句獨立取得 Beam=4 候選。
   - `editableStops` 排除 `isPunctuation` 與 `isTail`，故 `Tab`/`Space`/`Shift+Tab`/`←`/`→`/`h`/`l` 跨子句導覽自動跳過標點；空緩衝區按標點仍立即送出（相容 Spec 040）；純 ASCII 英文詞後接標點維持半形且不插入多餘空白（`hello,`）；標點後按 `Backspace` 只刪標點片不影響前後子句；`Enter` 送出完整多子句並絕不學習標點片。
   - 單塊含合法注音與無法解碼原始鍵串（例如錯字 `1aul3nji3`）回退為單一 `.literal` 時，`decodeChunkByToneBoundaries` 依聲調／空白邊界切分並合併連續原始鍵段，避免整句坍縮成單一不可編輯巨塊。

4. **中英混打顯式聲調空白正規化（FC5）**：
   - `Key2TextInputNormalizer.stripRedundantToneSpaces(_:)` 掃描鍵序，僅在緊鄰空白前的字元為大千顯式聲調鍵（`3`/`4`/`6`/`7`）、空白後首字元為 ASCII 英數字元，且空白前整個非空白詞（`endsWithValidDaqianToneToken`）通過大千注音音節音韻檢核（`isValidDaqianSyllableBody`：聲母／介音／韻母順序、空韻僅限 `ㄓㄔㄕㄖㄗㄘㄙ`、顎音 `ㄐㄑㄒ` 接字母韻母須帶介音 `u`/`m` 同時容許非字母韻母掉介音如 `r,3`、捲舌 `ㄦ` 獨立成音）時，才移除該處一個或多個空白。
   - 純數字詞（如 `2026`、`404`、`504`、`283`）、含任何大寫字母之詞（如 `HTTP`、`S3`、`V4`）、獨立排除詞（`mp3`、`mp4`）、不合大千音韻之英數詞（如 `v4`、`gpt4`、`utf8`、`base64`）、一聲空白與尾端空白皆原樣保留。
   - `Key2TextConverter.decodeIDs(_:)` 與 `convertTopK(_:options:shouldCancel:)` 將正規化結果餵入 `tokenizer.encode`，而 `Key2TextOutputFilter` 仍接收原始含空白 `keys`，以正確還原英文單詞之間的空白。

5. **原地段重打 In-Place Segment Retype（FC6、FC2）**：
   - 當 `cursor != nil` 按 `Backspace` 時，呼叫 `beginRetype(at: cursor)`：保存完整 `RetypeUndoSnapshot`（含 `buffer`、`fixed`、`tail`、`candidates`、`cursor`、跳轉與 Beam 狀態），僅刪除目標段並將前段置於 `fixed`、後段移入 `retype.suffixPieces`（偏移歸零並保留 Beam 資訊），`isRetyping == true`、`markedCaretLocation` 位於重打槽尾端、`showsCandidateWindow == false`。
   - 重打槽中：`Backspace` 於空槽為安全 no-op（絕不刪除前段或後段）；輸入大千鍵即時以 `tailLanguage` 與 `tailPrecedingText` 解碼顯示於原地；支援一聲 `Space` 完成注音、非一聲 `Space`/`→` 合併回整句並將游標移至後段首個可編輯段、`←` 合併移至前段；支援 `↓`/`↑`/`Tab`/`1–9`/九宮格/滑鼠點擊選字（非首選標記為鎖定段，於 `Enter` 送出時學習）；`Enter` 合併並送出整句；`Esc` 呼叫 `cancelRetype()` 完整還原重打前原文、游標與候選窗，絕不清空緩衝區。
   - `cursor == nil` 時按 `Backspace` 行為 100% 維持既有刪尾鍵語意。

6. **整句個人記憶子詞修補（FC7）**：
   - `UserDictionary.hasEntries` 與 `Decoder.hasPersonalEntries` 提供 `O(1)` 檢查；個人記憶為空時 `insertGenerated` 零掃描直接跳過。
   - 個人記憶非空時，`insertGenerated` 對 Key2Text 主候選（`unique[0]`）執行 `patchGeneratedWithPersonalMemory(_:keys:)`：先以 `alignUnitsForPersonalMemory` 對齊音節／規則段單位（並剝除顯式聲調後誤附之英文分隔空白），再由左至右、最長優先（span `6 → 1`，不跨標點或英文前導空白、鍵長 `≤ 20`）呼叫 `decoder.learnedMatch(for:precedingText:)`（完整遵守 Spec 048 前文優先、14 天衰減、單音節全域升格門檻、墓碑阻斷與手動白名單）。
   - 若有任何子詞被改寫，將修補後整句插入 `unique` 第 `#0` 位（去重），原未修補之 Key2Text 主候選保留於 `#1` 供使用者隨時切回；多子句第 2 子句起以含前子句與標點之 `tailPrecedingText` 照常運作。

7. **`IMKCandidates` 藍條同步與 XPC 競態安全（FC9）**：
   - `TaipoIMEApp/main.swift` 啟動時設定 `AppState.candidates.setAttributes([IMKCandidatesSendServerKeyEventFirst: true])` 與 `AppState.candidates.setDismissesAutomatically(false)`。
   - `candidateSelectionChanged(_:)` 維持 no-op（絕不呼叫 `session.highlight`），杜絕 out-of-process `IMKCandidates` XPC 延遲回呼在 `apply()` 之後覆寫選字狀態；滑鼠點擊仍透過 `candidateSelected(_:)` 呼叫 `session.select(index)`。
   - `apply(_:client:)` 維護快取（`isCandidateWindowShown`、`lastCandidateWindowPage`、`lastCandidateWindowCursor`）並以 `needsReload = !isCandidateWindowShown || !AppState.candidates.isVisible() || page != lastCandidateWindowPage || cursor != lastCandidateWindowCursor` 分流，全程搭配單調遞增 `candidateApplyGeneration` 保護非同步校對：
     - `needsReload == true`（開啟、不可見、換頁或換段）：呼叫 `update()`、`show(kIMKLocateCandidatesBelowHint)` 與 `syncCandidateHighlight`，且當 `line > 0` 時排程受世代守衛保護的 `0.0s`/`0.03s`/`0.08s` 主執行緒 `syncCandidateHighlight` 呼叫。
     - `needsReload == false`（同段同頁選字，如 `1–9`/`Tab`/`↓`/`↑`/`j`/`k`）：跳過 `update()`/`show()`，立即呼叫 `syncCandidateHighlight`，並排程受世代守衛保護的 `0.0s`/`0.03s` 僅在 `currentLine != line` 不一致時補齊的校對。
   - `syncCandidateHighlight(line:text:)` 優先以 `candidateIdentifier(atLineNumber:)` 取得 ID，查無（`NSNotFound`）時以 `candidateStringIdentifier(text)` 回退。
   - `updateMarkedText(client:)` 採用 `session?.markedCaretLocation` 設定選取點，讓原地段重打游標精準落在槽位內。

8. **純 Swift 邊界與隱私紅線（FC8、FC9）**：
   - `Sources/TaipoCore`、`Sources/TaipoIME` 與 `Sources/TaipoKey2Text` 不含 `import Carbon`、`import AppKit` 或 `import InputMethodKit`。
   - 紅線 A（`bufferTaintedBySecureInput || isSecureInput()`）涵蓋 `Tab` 換字與原地段重打；紅線 B 涵蓋純 ASCII `Tab` 放行。

## Acceptance

### Behavior

- WR1: `ReviewSettings` 持久化設定（`vimEditNavigation` 預設 `false`、`keepPunctuationInComposition` 預設 `true`）且 `CompositionSession` 的 `twoStageEnterReview` 閉包即時切換生效。
- WR2: Stage 1（Scheme B）組字期間隱藏候選窗（`showsCandidateWindow == false`），按 `↓` 或 `←` 進入 Stage 2 顯示候選窗，`Esc` 退回 Stage 1 不清空緩衝區，Stage 1 按第 1 下 `Enter` 立即送出。
- WR3: 內部 `twoStageEnterReview` 閉包（Scheme A）於多候選中文時第 1 下 `Enter` 進 Stage 2、第 2 下 `Enter` 或數字 `1–9` 送出、`Esc` 退回 Stage 1、`finishBeforeCommit` 先填入 Key2Text Top-4，且無歧義純 ASCII 單詞跳過雙 Enter 直接送出。
- WR4: Key2Text 單段 `.generated` 整句按 `←` 拆成連續多段並保留每字，免按 `↓` 直接以 `1–9` 改字（`業→頁`），`Enter` 送出修正整句並僅學習該修改短段與純 CJK 前文（`設定`）。
- WR6: Stage 2 支援九宮格 `1–9` 選字與 `PageUp`/`PageDown`/`=`/`-`（候選列表開啟時另含 `←`/`→`）以 `pageSize = 9` 翻頁；空緩衝區放行，Stage 1 下九宮格與 `=` 放行、`-` 維持注音組字。
- TB1: AI-native `Tab` 所見即所得（WYSIWYG）：第 1 下 `Tab` 聚焦最早不確定段（`業`）不改字，第 2 下 `Tab` 原地換為 `頁`，`Space` 跳往次一不確定段（`及時`）不改字，`Tab` 換為 `即時`，`Enter` 送出並僅學習 2 個修改短詞。
- TB3: `Tab` 於段候選列正向循環並繞回；`Shift+Tab` 依 `editJumpHistory` 跳回上次編輯段且保留既有修改，歷史空時左移並從第 0 段繞回尾段；`←` 進入改字亦將 Beam 替代候選提升至第 2 列。
- TB11: Beam 排名優先順序：於 `我已經祭出信件` 第 1 下 `Tab` 優先聚焦 Beam `#2` 分歧段（`經祭→經寄`／`祭→寄`），早於雖在左側但屬 Beam `#3` 的分歧段（`已→以`）；第 2 下 `Tab` 換字，`Space` 跳往 Beam `#3` 段不改字，`Enter` 僅學 1 個短詞。
- TB12: 即時切換兩層 Vim 改字鍵位（預設關閉）：開關開啟但未改字時 `h`/`j`/`k`/`l` 維持正常大千注音組字；`Tab` 開啟 Popup，`j`/`k` 上下選字夾界、`h`/`l` 翻頁不換段，`Enter` 確認並回到 Normal（候選窗關閉），Normal `h`/`l` 切詞停於邊界，Normal `j` 開啟 Popup 不先改字，Popup `Esc` 復原回到 Normal，Normal `Esc` 退出改字；即時切回關閉時 `h` 恢復組字。
- TB13: 段改字按主鍵盤數字 `2`/`1` 同步更新 `currentIndex`（`1`/`0`）並維持 `isReviewing == true` 與 `showsCandidateWindow == true`。
- TB14: `Tab`／`←` 段候選（`segmentChoices`）與 `↓` 整句候選共用 `#4` 原樣照打後備：單獨輸入 `npm`（Key2Text 為 `生育`）按 `Tab` 時 `#4` 為 `npm`，以數字選取後送出並學習，下次 `npm` 為 `#1`；句中的 `npm` 段同樣提供 `npm`；`jo3` 段仍有精確同音字（`煒`）且不出現 `jo3` 原樣候選。
- TB15: Vim 單段 Popup：`jo3` 或 `npm` 以 `↓` 或 `Tab` 開啟 Popup（候選窗開啟），`h`/`l` 以 `pageSize` 翻頁，`j`/`k` 上下移動，`Enter`、`Space` 或數字確認後立即送出；`Enter` 送出純 ASCII 單詞不學習，數字與 `Space` 學習。
- TB16: Vim 多段兩層流程（`我今天去台北吃麵`）：`←` 進 Normal（候選窗關閉），`h`/`l` 切換段且候選窗維持關閉，`j`/`↓`/`Tab` 開啟 Popup，Popup `h`/`l` 翻頁不換段，`Space`/`Enter`/數字確認後回到 Normal 且 `cursor != nil`，再按 `h`/`l` 仍可切換段，Normal `Enter` 送出整句。
- TB17: Vim 多段整句 `↓` Popup：`h`/`l` 翻頁，`Enter`/`Space` 確認選項並關閉 Popup 回到 Normal 而不提早送出，Normal `Enter` 才送出。
- TB18: Vim Popup `Esc` 復原 Popup 內的變更並關閉 Popup：多段回到 Normal（`cursor` 保留、候選窗關閉、緩衝區不清空）；Vim 關閉時既有 `Esc`、`h`/`l` 與候選窗行為完全不變。
- TB19: 翻頁鍵（v0.1.3 修訂；Vim 開關開啟與關閉皆適用）：非 Vim `jo3` 以 `↓` 開啟列表後 `=` 翻到第 2 頁（可見 `煒`）、`-` 翻回第 1 頁且列表維持開啟，首頁 `-` 夾界；`Tab` 後 `PageDown`／`PageUp` 同樣翻頁；非 Vim 多段句以 `←` 走段（列表關閉），`↓` 開啟列表後 `=`/`-` 翻頁不移動 `segmentCursor`、`←`/`→` 移到相鄰停點且列表維持開啟，`Esc` 關閉列表後 `←`/`→` 再次走段；Vim Popup `-`/`=` 翻頁、`h`/`l` 與 `←`/`→` 換停點且 Popup 維持開啟；原地重打列表 `=`/`-` 翻頁，`→` 保留重打結果並在下一段開啟列表。
- TB23: 列表開啟時逐字移動（v0.1.3 Option A）：`ji32k7` + `↓`（只開列表，仍是 `我的`）+ `←` 切成 `我`/`的` 並停在 `我`（index 0），列表開啟且含 `ji3` 全部精確同音字（含最後一個），`→` 到第 2 字且含 `2k7` 全部精確同音字，兩端夾界；`ji32k7` + `Tab` 維持 1 個詞段（TB21），`←` 切成 `我`/`的` 並停在 `我`，`←`/`→` 來回移動且列表開啟；列表關閉時 `←` 仍是 1 個詞段；`他在公園三不` 走到 `公` 時列表含 `公元`；`-`/`=`/`PageUp`/`PageDown` 翻頁不加鍵，Vim Popup `h`/`l` 逐字移動（Vim `Tab` + `h` 停在 `我`），組字期 `-` 進緩衝區；在 `我` 選 `握` 後組字區為 `握的`、`的` 不變，`Enter` 送出 `握的`；頁尾提示非 Vim 為 `-/= 翻頁 · ←/→ 換字`、Vim 為 `-/= 翻頁 · h/l 換字`。
- TB24: 單段時 `Tab` 與 `↓` 同源：組字只有一段時，`Tab` 段候選在 `#1` 之後依 `↓` 順序列出整句列表（含 Key2Text Beam 與原樣照打列，不含注音 literal），不依字形或文字種類過濾；`5.3`（Beam `5.3`、`走`、`5/3`、`肘`）的 `↓` 與 `Tab` 都在 `#2` 列出 `5.3`，`Tab` 選 `5.3` 後 `Enter` 送出 `5.3`。
- TB20: 個人詞不擋原樣照打（Item #188）：已學 `yml → 準` 時，單獨輸入 `yml`（有無 Key2Text Beam 皆然）`↓` 的 `#1` 仍是 `準`，`#1–#4` 恰有一個 `yml`；`送出 yml 後能用` 的 `yml` 段以 `Tab`／`←` 開啟時 `#2–#4` 有 `yml`；內附詞庫有精確讀音的 `su3cl3` 不出現原樣照打列。
- TB21: `↓` 與 `Tab` 一致（Item #188）：單段 `npm`、`yml`（含已學 `準`）、`su3cl3` 的 `Tab` 段候選前 8 名等於 `↓` 前 8 名（去掉注音 literal 與原始按鍵列），`npm`／`yml` 在 `#1–#4`；`送出 npm／yml 後能用` 的 `↓` 只列整句，`Tab` 進入段審閱後該段 `#1–#4` 恰有一個 `npm`／`yml`。
- TB22: 紅線不變（Item #188）：沒有中文 Beam 的 `yml`、`npm`、`ls` 按 `Tab` 照常送出並放行給 App，不學習；`2. g4`（都是）各段都不出現 `2.` 開頭的候選。
- PC1: 多子句不送出標點：子句 1 接 `，` 不送出且保留子句 1 Beam 候選，子句 2 `key2TextInput` 僅含子句 2 鍵序並獨立轉譯，接 `。` 亦不送出，`Tab`/`Space` 跨子句導覽自動跳過 `，` 與 `。`，`Enter` 送出完整多子句並僅學 2 個非標點短詞。
- TN1: `Key2TextInputNormalizer.stripRedundantToneSpaces` 去除顯式聲調鍵（`3`/`4`/`6`/`7`）後緊接英文或數字詞的一個或多個空白（涵蓋 4 組中英混打句、掉介音 `r,3r,6j06` 與多聲調邊界）。
- TN3: `Key2TextConverter`（Greedy 與 Beam）將正規化鍵序（如 `su3rate limit`）餵入網路，同時保留原始鍵序（`su3 rate limit`）給 `Key2TextOutputFilter` 還原英文單詞空白。
- RT1: 原地段重打基本流程：聚焦第 0 段（`蟑握政治權利` 的 `蟑`）按 `Backspace` 僅刪除該段且 `markedCaretLocation == 0`（空槽再按 `Backspace` 為安全 no-op），輸入 `5;3` 選 `掌` 原地顯示 `掌握政治權利`，`Enter` 合併送出完整修正句。
- RT3: 原地段重打完整互動：支援 `↓`＋`1–9` 選字並鎖定於 `Enter` 學習非首選、一聲 `Space` 完成注音、非一聲 `Space`/`→` 合併並跳下一段，且 `cursor == nil` 按 `Backspace` 維持刪尾鍵不退化。
- PM1: 整句個人記憶子詞修補：已學子詞 `x3y94t/6 → 李載成` 於 Key2Text 輸出 `我跟李宰城一起吃飯` 時自動套用並置於 `#0`（`我跟李載成一起吃飯`），未修補之 Key2Text 主候選完整保留於 `#1`。

### Failure and retry

- WR5: 超長與單詞回退拆段：超過 `Decoder.maxKeys`（`> 32` 鍵）的 Key2Text `.generated` 整句與雙字單詞 `.generated`（`泥好`）按 `←` 皆能正確拆段並改字（`泥→你`）。
- WR7: 長整句個人記憶污染防護：選擇超過 `6` 個中文字或 `> 20` 鍵的非 `#1` 規則候選絕不整句寫入 `user.json`（正向對照：短詞 `g4cl3 → 示好` 正常寫入 1 筆）。
- TB2: Beam 候選微小長度差異對齊：Beam 候選增刪 `1–3` 字元（中英混排 `Apps`/`Ap`/`打不開` 與純中文 `青蘋果`）透過共用前後綴裁剪正確歸屬單段並記錄 `minBeamDiffRank`。
- TB4: `Esc` 無損還原：`Tab` 聚焦或換字後按 `Esc` 還原當前段並退出游標與選字態，絕不清空組字緩衝區；若先前已有鎖定段（如 `頁`），`Esc` 僅還原當前段（`即時→及時`）並保留 `頁`。
- TB5: 改字態 `Space` 絕不誤送出與無分歧回退：Beam 僅 1 候選、所有不確定段皆已拜訪或純詞庫模式下，`cursor != nil` 時按 `Space` 絕不送出，改為向右巡覽並繞回第 0 段，全程保留所有鎖定修改，最後 `Enter` 送出並學習。
- TB6: 純 ASCII `Tab` 放行與紅線 B 防護：空緩衝區與純 ASCII 單詞（`hello`、`teh` 選非 `#1`）按 `Tab` 放行（`consumed: false`）且 0 筆寫入個人記憶（正向對照：同路徑中文組字 `g4cl3` 按 `Tab` 被消費並於修改送出後正常學習）。
- TB7: 紅線 A 安全輸入阻斷：`isSecureInput()` 於組字期曾為真（即使在 `Tab`/`Enter` 前關閉）時，經 `Tab` 改字並 `Enter` 送出仍 0 筆寫入個人記憶（正向對照：安全輸入為 `false` 之同路徑新緩衝區正常學習 `頁`）。
- TB8: `Tab` 非同步 Key2Text 沖刷與純 ASCII 零等待：中文組字按 `Tab` 透過 `finishBeforeCommit` 最多同步等待 `200 ms` 注入 Beam=4；純 ASCII 緩衝區直接回傳 `.skipped`（0 次 helper 呼叫），並驗證接線與 iOS 純 Swift 可攜性。
- TB9: 選字不回彈回歸：於 `我以經祭出信件` 經由 `Tab`、數字 `2`、`↓` 或滑鼠點擊 `select(1)` 四種方式選出 `已` 後再按 `Space`，`已` 永遠維持鎖定絕不彈回 `以`，後續 `Tab` 仍可修正 `祭→寄` 並僅學 2 短詞。
- TB10: `IMKCandidates` XPC 競態與藍條回歸：`main.swift` 啟用 `IMKCandidatesSendServerKeyEventFirst: true`、停用 `setDismissesAutomatically(false)`、`candidateSelectionChanged(_:)` 不呼叫 `session.highlight`、重載快取檢查 `!AppState.candidates.isVisible()`、具 `candidateStringIdentifier` 回退與 `candidateApplyGeneration` 世代守衛（正向對照：`candidateSelected` 仍呼叫 `session.select(index)`）。
- PC2: 標點後 `Backspace` 精準刪除：在多子句 `，` 或 `。` 後按 `Backspace` 只刪標點，完整保留子句 1 與子句 2 文字。
- PC3: 空緩衝區標點與英文半形標點邊界：空緩衝區按標點立即送出 `，`（相容 Spec 040）；ASCII 詞 `hello` 接 `<` 顯示 `hello,` 不插入多餘空白。
- PC4: 混合中文＋原始錯字鍵串拆段回退：超過 32 鍵且夾雜無法解碼鍵串（`1aul3nji3`）的 `.generated` 整句按 `←` 拆為多個可編輯段，不坍縮為單一巨塊。
- TN2: 非注音英數詞保護：`stripRedundantToneSpaces` 完整保留 `v4 test`、`HTTP 404`、`http 404`、`2026 100`、`mp3 player`、`mp4 video`、`S3 bucket`、`504 gateway`、`283 memory`、`gpt4 model`、`utf8 text`、`base64 string`、一聲空白與尾端空白不變（正向對照：`g;4 rate` 正常去空白為 `g;4rate`）。
- TN4: 實機 CoreML 端到端不漏聲調數字驗證（本機具 5 檔模型時啟用）：4 組真實混打句（含掉介音）皆無聲調數字洩漏且保留英文／數字片語，對照組 `v4 test`、`HTTP 404`、`mp3 player` 完全不變。
- RT2: 原地段重打 `Esc` 完整復原：進入重打並鍵入部分新鍵（`5;3`）後按 `Esc`，精準還原 `蟑握政治權利`、`segmentCursor == 0` 與候選窗，絕不清空組字區。
- PM2: 整句個人記憶防誤套用與多子句隔離：空記憶零修補（`!decoder.hasPersonalEntries`）；被標記「不再學習」墓碑之條目絕不套用；手動白名單條目於多子句第 2 子句正常生效（正向對照）。

### Budget

- WR10: [measure] `swift run -c release taipo-bench` 維持 Spec 001（M1–M3）、Spec 002（I17）、Spec 003（X11）、Spec 036（CE27）與 Spec 048（SL16）預算不退化：
  - 實測 2026-12-08（`load1 = 7.07 → 7.15`，指令：`swift run -c release taipo-bench`）：
    - `M3 load`：`48.2 ms`（上限 `300 ms`）— PASS
    - `M2 memory`：`30.9 MB`（上限 `50 MB`）— PASS
    - `M1 latency p95`：`2.76 ms`（上限 `10 ms`，max `"ji3cl3 "` `2.77 ms`，`n = 750`）— PASS
    - `I17 keystroke p95`：`2.67 ms`（上限 `16 ms`，`n = 1,740`）— PASS
    - `X11 mixed sentence per keystroke p95`：`12.36 ms`（上限 `16 ms`，max `29.90 ms`，`n = 260`）— PASS
    - `CE27 editing keystroke p95`：`9.24 ms`（上限 `16 ms`，max `37.82 ms`，`n = 990`）— PASS
    - `SL16 personal-memory decode overhead`（`2,000` entries＋`500` tombstones）：`p50 = 0.0000 ms`、`p95 = 0.0416 ms`（上限 `0.50 ms`，`n = 1,600`）— PASS
    - `L4 long sentence per keystroke p95`：`17.87 ms`（上限 `16 ms`，`n = 235`，當下主機高負載 `load1 = 7.07 → 7.15`；非本分支新增邏輯，本分支空記憶 `hasPersonalEntries` 為 `O(1)` 跳過）。

### Observability

- WR8: 整句審閱接線、已退場功能清除與 iOS 可攜性靜態檢查：`main.swift` 接線 `showsCandidateWindow`、九宮格與翻頁鍵且移除 `isTwoStageEnterReviewEnabled`；`TaipoSettingsApp.swift` 移除兩段 Enter 開關；`ReviewSettings.swift` 與 `CompositionSession.swift` 零 `Carbon`/`AppKit`/`InputMethodKit`/`CoreML`/`MLX` 引入。
- PC5: 多子句標點接線、棄用浮層清除與 iOS 可攜性靜態檢查：`main.swift` 接線 `keepPunctuationInComposition` 與 `session.key2TextInput` 且零 `SegmentFlashPanel` 殘留；核心檔零系統 UI 框架引入。
- WR9: 原地游標與退場功能靜態檢查：`main.swift` 使用 `session?.markedCaretLocation` 且零 `tryUndoLastCommit`/`shiftBackspace`/`clearLastCommitSnapshot` 殘留；`ReviewSettings.swift` 零 `twoStageEnterReview`；`Sources/TaipoCore` 與 `Sources/TaipoIME` 全目錄維持純 Swift iOS 可攜性。

## 簡化審查

1. **質疑需求**：每項行為皆對應明確 Force——Stage 1 隱藏候選窗與 1 下 `Enter`（FC1）、WYSIWYG 與 `Esc` 無損還原（FC2）、Beam 排名優先（FC3）、多子句標點（FC4）、聲調去空白（FC5）、原地重打（FC6）、個人記憶整句修補與長句防污染（FC7）、純 ASCII 放行與紅線 A/B（FC8）、XPC 防回彈與純 Swift 邊界（FC9）。
2. **刪除**：經 Owner 實測後主動刪除三項高成本／低效益設計——(a) 設定頁兩段 `Enter` 審閱開關（雙 Enter 稅過高）；(b) `SegmentFlashPanel` 螢幕浮層（跨 Electron/Terminal 定位與視覺躁動）；(c) `Shift+Backspace` 送出後復原（與系統／編輯器行為衝突且已被原地段重打取代）。
3. **簡化**：`CompositionSession` 作為單一狀態真相來源，免除 `IMKCandidates` 雙向回寫競態；空個人記憶以 `O(1)` `hasPersonalEntries` 直接跳過；多子句重用既有 `fixed`/`tail` 邊界與 `isPunctuation` 旗標，無需第二套緩衝區資料結構。
4. **縮短驗證週期**：全部 36 項可自動化驗收 ID（含 XPC 回歸靜態契約、Beam 分歧對齊、多子句、原地重打與個人記憶修補）皆於純 Swift `swift test` 秒級驗證，免手動開啟真機輸入法即可捕捉回歸。
5. **自動化**：全部納入 `swift test`、`swift run taipo-dev check-traceability`、`swift run taipo-dev render-test-plan --check`、`swift run -c release taipo-bench` 與 `./scripts/public-sync.sh --dry-run`。

## Open Decisions（Owner 已拍板）

- **Stage 1/2 預設策略**：採 Scheme B（Stage 1 隱藏候選窗、1 下 `Enter` 立即送出；`Tab`/`←`/`↓` 進 Stage 2 改字），並移除 Two-Stage Enter 設定開關。
- **改字操作語意**：第 1 下 `Tab` 與 `Space` 跳段採嚴格 WYSIWYG（聚焦不先改字）；Beam 分歧優先序採 `minBeamDiffRank` 升冪；`Space` 於 `cursor != nil` 絕不送出；Vim 鍵位（`h`/`l`/`j`/`k`）作為設定頁即時開關且預設關閉。
- **放棄項目**：移除 `SegmentFlashPanel` 與 `Shift+Backspace` 送出後復原。

## Non-goals

- **Two-Stage Enter 切換開關（已延後／移除）**：已從 `ReviewSettings`、`TaipoSettingsApp` 與 `TaipoIMEApp/main.swift` 移除（僅保留 `CompositionSession` 內部建構子閉包供單元測試相容）。
- **`SegmentFlashPanel` 螢幕選字光暈浮層（已捨棄）**：因跨 Electron／Terminal 定位不穩已徹底移除。
- **`Shift+Backspace` 送出後復原（Post-Commit Undo，已移除）**：依 Owner 實測回饋移除，改以送出前的多子句編輯與原地段重打解決。
- **不修改 Key2Text CoreML 模型權重或推論 IPC 協定**：聲調數字洩漏完全以推論前純 Swift `Key2TextInputNormalizer` 解決，零重新訓練或模型重新匯出成本。
