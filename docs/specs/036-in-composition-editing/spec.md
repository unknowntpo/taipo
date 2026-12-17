# Spec 036：組字區逐字改選（in-composition editing）

Status: Accepted（2026-11-30。Owner 2026-11-30：全照建議，試用後再調。OD1–OD13 全部採用建議選項，見「Open Decisions」。2026-11-26 起草；2026-11-29 整理：以 `origin/main` `ba92d74` 核對程式碼，補上與 Spec 040 的互動，重排 Stage）
Date: 2026-11-26（修訂 2026-11-29、2026-11-30）
Traceability: pending（Acceptance ID 前綴為 `CE`；`E` 已被其他 spec 使用。最後一個沒有標記的 ID 有測試的那個 PR 才改為強制檢查：通常是 Stage 2；Spec 040 那時還沒 merge 的話，是實作 Behavior 16 的 PR）
Builds on: Spec 001（解碼、`Candidate.Segment`）、Spec 002（輸入法殼；Behavior 5、6、7、8、9、14 與 I30）、Spec 004（decision model、`DecisionCoordinator`）、Spec 005（長輸入自動送出）、Spec 006（`deepen`）、Spec 008（「記住我的選擇」開關）、Spec 010（清除學習紀錄）、Spec 014（數字鍵選字）、Spec 017（英文數字鍵選字）、Spec 034（`SharedHelperDecider`、`DecisionSourceSwitch`）、Spec 035（鍵盤修正是學習訊號）、Spec 040（中文模式全形標點；draft PR #45，尚未 merge）
Related: PR #44 研究 `docs/research/vcore-kafka-typing-eval-2026-11-28.md`（draft，branch `exp/kafka-typing-eval`）
前提：Spec 002 Behavior 14 與 I30（組字中 ←／→ 被吃掉、不送出、不學習）已在 `main`（commit `3c323e7`）。本 spec 在它之上定義 ←／→ 的新意義。

## 名詞

- **組字區**：輸入法以 `setMarkedText` 顯示、尚未送出的文字（marked text）。
- **buffer**：組字區背後的按鍵序列（`CompositionSession.buffer`），以 UTF-8 位置計算。
- **段**：組字區中的一個詞。來源是候選的 `Candidate.Segment`，每段有文字、語言、`isTail` 與按鍵終點 `end`（Evidence 2）。段的按鍵範圍是「前一段的 `end`」到「本段的 `end`」。
- **段列表**：組字區目前的所有段，依序排列。
- **顯示的文字**：段列表的文字依 `Candidate.Segment.join` 接起來的結果，也就是組字區顯示的文字。
- **段游標**：指出「目前段」的位置。值是某一段，或「結尾」。
- **目前段**：段游標所在的段。段游標在結尾時，沒有目前段。
- **段候選**：目前段按鍵範圍的候選清單。
- **改選**：使用者讓一段顯示和原本不同的文字（↓／↑、Tab、數字鍵、點選、候選窗反白）。
- **原文字**：一段在第一次被改選之前的文字。
- **鎖定段**：文字不等於原文字的段。只有使用者能改它。
- **尾段**：最後一個鎖定段之後的所有段，加上之後新打的按鍵。沒有鎖定段時，尾段就是整個 buffer。
- **尾段候選**：尾段按鍵的候選清單。沒有鎖定段時，尾段候選就是整段候選。
- **整段候選**：沒有鎖定段時整個 buffer 的候選清單，也就是今天的 `CompositionSession.candidates`。
- **目前清單**：↓／↑、數字鍵、點選與候選窗作用的清單。段游標在某段時是段候選；在結尾時是尾段候選。
- **送出**：把顯示的文字以 `insertText` 交給 App，清空組字區。
- **擋 Stage 1**：OD 清單中標這個記號的決定，Owner 要在派 Stage 1 之前決定。Owner 接受建議選項即可派工。

## Intent

使用者打一句注音，組字區顯示「他在公園散步」，但要的是「她在公園散步」。今天他只能整句刪掉重打，或在整段候選裡找剛好有「她在公園散步」的那一列。Spec 036 讓他按 ← 移到「他在」這一段，按 ↓ 或 Tab 換成「她在」，其他段不動，按 Enter 才整句送出。Taipo 在送出時記下這次改選。

可觀察結果：
- 組字中按 ←／→，目前段的底線和其他段不同；不送出、不學習。
- 在目前段按 ↓，候選窗只列出這一段按鍵範圍的候選；選了只換這一段，組字區保留。
- 組字區顯示什麼，送出就是什麼。
- 在目前段按 Tab，這一段換成下一個候選，不開啟選字狀態（Stage 2）。
- 使用者改選過的段，之後打字、`deepen` 與 decision model 都不會改它。
- Enter 送出整個組字區，並學習改選。其他送出路徑是否學習見 OD4。
- 組字中按標點（Spec 040），送出整個組字區再接標點（OD13）。
- buffer 為空時，←／→、Tab 照舊交給 App（終端機、表單不受影響）。

### Problem（起草文字，待 Owner 接受，OD12）

「組字中我發現其中一個詞錯了，我要能只改那個詞、不必整句重打；Taipo 不能在我改完之後又把它改回去，也不能在我只是移動游標或看候選時就學習。」

## Evidence

每一項只在這裡寫一次完整條件；後文以「Evidence n」引用。行號以 `origin/main` `ba92d74` 為準；未 merge 的 branch 只引用函式名稱。

1. **今天的候選是整段的（讀程式碼，`origin/main` `ba92d74`，2026-11-29；未註明檔案的行號在 `Sources/TaipoIME/CompositionSession.swift`）**。
   - `refresh`（214–218 行）在 buffer 改變時以 `decoder.decode(buffer, …)` 重算整個 buffer 的 `candidates`，把 `selectedIndex` 設為 0、`isSelecting` 設為 false。
   - `markedText`（56–58 行）是 `candidates[selectedIndex]` 的整段文字。
   - Enter（108–110 行）、選字狀態中的數字鍵（75–82 行，Spec 014）、點選（`select`，151–155 行）都呼叫 `commitSelected`（227–240 行），送出整段並清空。
   - `commitSelected` 在 `selectedIndex != 0` 而且 Spec 008 開關開啟時呼叫 `decoder.learn(input: buffer, …)`（229–235 行）。Space 送出（97–107 行）、其他鍵送出（129–131 行）、失焦與語音開始（`commitComposition`，193–195 行）也走這條路，所以都會學習。只有英數切換（`toggleEnglishMode`，144–148 行）傳 `learn: false`。
   - `highlight`（158–160 行）只改 `selectedIndex`，不送出。`candidateSelectionChanged`（`Sources/TaipoIMEApp/main.swift` 308–312 行）在候選窗反白改變時呼叫它。
   - Spec 002 Behavior 9：Tab 與其他鍵在 buffer 非空時先送出，再交給 App（129–131 行，`consumed: false` 加上送出文字）。
   - `TaipoInputController.key(for:)`（main.swift 414–433 行）對應 Space、Enter、Esc、Backspace、↑、↓、←、→。Tab（keyCode 48）與 Shift+Tab 都是 `.other`。←、→（keyCode 123、124）由 Spec 002 I30 加入（commit `3c323e7`）；`handle` 在 126–128 行吃掉它們。
   - I30 的 case 在 `Tests/TaipoIMETests/Cases/session-cases.json` 40–43 行；`parseKeys` 的 `{Left}`、`{Right}` 在 `Tests/TaipoIMETests/SessionTests.swift` 37–38 行。
2. **段的資料已經存在（讀程式碼，同上；`Sources/TaipoCore/Decoder.swift`）**。
   - `Candidate.Segment`（11–29 行）有 `text`、`language`、`isTail`、`end`。
   - 中文句子候選由詞庫詞串成，`segments` 每個詞一段，`end` 是該詞在 buffer 的按鍵終點（`zhCandidates` 的 `sentences`，285–287 行）。
   - 單一詞候選只有一段，範圍是整個 buffer（271 行）。
   - `.learned`（`user.choices` 命中，127–130 行）、`.literal`（113 行）與英文候選（`enCandidates`，407–422 行）都沒有 `segments`。起草時「英文候選沒有 `segments`」是假設，現在已由程式碼確認。
   - 只有 `.partial` 候選以 `isTail == true` 的段結尾；`.mixed` 候選沒有 tail 段（395–401 行）。
   - Spec 005 的 `autoCommit`（CompositionSession.swift 202–212 行）已經以 `segments` 的 `end` 切 buffer，送出前段。
3. **組字區今天只有一個 clause（讀程式碼，main.swift `updateMarkedText` 401–411 行）**。整段文字只有一組屬性：`.underlineStyle: single`、`.markedClauseSegment: 0`；`selectionRange` 在文字結尾。各 App 如何畫多個 clause、粗底線與游標位置，沒有量測（假設：Cocoa 文字元件依 clause 分開畫底線）。
4. **以段學習，學到的選擇在句子裡用不上（讀程式碼；PR #44 實測）**。
   - `Decoder.learn(input:chosen:)`（173–176 行）寫 `user.choices[input] = chosen`；`decode` 只在 buffer **整個等於** `input` 時才用它（127–130 行）。
   - `newUserWord`（440–448 行）在選的字已是詞庫詞時回傳 nil，不新增使用者詞。
   - 所以 `learn(input: 段的按鍵, chosen: 段的文字)` 只在下次單獨打這一段按鍵時生效；下次打整句時不影響（「她在」是詞庫詞，見 Evidence 5）。
   - PR #44 量到同一個限制（`docs/research/vcore-kafka-typing-eval-2026-11-28.md`，branch `exp/kafka-typing-eval`，head `8f997b8`，2026-11-28）。9 個需要選字的詞，單獨打時選 1 次後 9/9 變成第一名；放回原句只有 3/9 全部修好。這 3 個都是 `en.tsv` 沒有的英文詞，由 `newUserWord` 加進使用者詞庫。中文詞 0/6 轉移到句中。
   - 本 spec 決定「何時學」（Enter）與「以哪些按鍵學」（段的按鍵），不改「學到的選擇在哪裡套用」。見 OD5 與 Non-goals。
5. **詞庫資料（實測，`Sources/TaipoCore/Resources/zh.tsv` blob `300e12d582c3296bac2f5428a6db3602f6f2a6ef`，`origin/main` 與 2026-11-26 相同；awk 精確比對；2026-11-29T02:01Z；1 分鐘 load average 19.72，計數與負載無關；1 輪）**。
   - `w8 `（ㄊㄚ）共 8 列，前 5 名：他 77,053、她 16,974、它 13,210、牠 1,895、塌 169。
   - `y94`（ㄗㄞˋ）：在 149,249、再 18,287、載 2,351。
   - `w8 y94`：他在 569、她在 139。
   - `ej/ m06`（ㄍㄨㄥ ㄩㄢˊ）：公園 2,427、公元 137。
   - `n041j4`（ㄙㄢˋ ㄅㄨˋ）：散步 170、散布 109、散佈 97。
   - `w8 y94ej/ m06`、`ej/ m06n041j4`、`w8 y94ej/ m06n041j4` 都不是詞庫詞，所以整句一定是多段的句子候選（推論）。
6. **decision model 與 `deepen` 換的是整段候選（讀程式碼，`origin/main` `ba92d74`）**。
   - `DecisionCoordinator.schedule`（`Sources/TaipoIME/Decision.swift` 115 行起）在停頓後（108 行，預設 150 ms）、`DecisionPolicy.isAmbiguous(candidates)`（85–90 行）為真時呼叫 decider。它讀的是 `session.candidates`，也就是整段候選。
   - 結果經 `CompositionSession.promote(_:ifBuffer:)`（165–171 行）把一個整段候選移到第一名。排程在 main.swift `scheduleDecision`（352 行起）。
   - `promote` 與 `deepen`（176–184 行）只檢查 `!isSelecting` 與 buffer 是否相同。有鎖定段後，這兩個檢查不足以保護鎖定段。
   - decider 的前後文是 `textBeforeCursor`（main.swift 394–399 行）：游標前最多 20 個 UTF-16 單位。
7. **Owner 回報的 bug（2026-11-26，記於 Spec 002 Behavior 14）**。組字中按 ←／→ 會整段送出，底線消失、無法回頭改字；↓ 選了非第一名再按 ←，還會學習。Spec 002 I30（已 merge）修正前一半（吃掉 ←／→）；Spec 036 讓 ←／→ 有用途，並保持「游標移動不學習」。
8. **每鍵延遲的餘裕（實測，引用 Spec 002 I17）**。每次按鍵處理（含解碼）p95 1.91 ms，n=1740（2026-10-17，`swift run -c release taipo-bench session`）；上限 16 ms。
9. **Spec 040 改到同一條送出路徑（讀程式碼，PR #45，branch `feat/040-typing-punctuation`，head `bd68fb7`，尚未 merge；`git diff origin/main...origin/feat/040-typing-punctuation -- Sources/`，2026-11-29）**。
   - 新增 `Key.punctuation(Character)` 與 `Key.typed(_:)`。`key(for:)` 最後改呼叫 `Key.typed`，所以 Shift+, 變成 `.punctuation("<")`。
   - `handle` 新增 `.punctuation` 分支：回傳 `consumed: true` 與 `punctuate(c)` 的結果。
   - `punctuate` 在 buffer 非空時呼叫 `commitSelected()`（預設 `learn: true`），再接上 `Punctuation.output(…)`，合成一個字串。所以它送出 `candidates[selectedIndex]`，學習規則與 Enter 相同（Spec 040 Behavior 3）。
   - 試驗設定（Spec 040 Behavior 6）的「前一個字元」在組字中是送出文字的最後一個字元（`text.last`）。
   - Tab 不在 `Punctuation.rows`，所以 `Key.typed` 把 Tab 歸為 `.other`。`!` 在表中，不再是 Spec 002 Behavior 9 的「其他鍵」。
   - Spec 014 Behavior 2 也寫「學習規則同 Enter」（數字鍵選字）。

## Example

詞庫數字是 Evidence 5 的實測值。句子是示意，不是使用者語料。

E1-1 實測（2026-11-30T02:05Z，HEAD `fcf73f4`：PR #45 的 `bd68fb7` merge PR #46 的 `deeaec4`；1 分鐘 load average 121，結果與負載無關）。`swift run taipo explain` 不印詞庫句子的分段，所以分段取自 `Decoder.decode(…).candidates[i].segments`（暫時的測試，已刪除；CE1 的測試是持久的證據）：
- `w8 y94ej/ m06n041j4`：第 1 名「他在公園三不」，分段「他在」（0–6）｜「公園」（6–13）｜「三」（13–16）｜「不」（16–19）。第 2 名「他在公園散步」，分段「他在」｜「公園」｜「散步」（13–19）。起草時推論第一名是「他在公園散步」，與實測不同。
- `w8 y94`：他在、她在、那在、他自、搭載、趴在、…（段候選第 2 個是「她在」，與推論相同）。
- `n041j4`：三不、散步、散布、散佈、…。`三｜不` 是兩段，不能合成「散步」一段（Non-goals：不改段的邊界）。要「散步」，在結尾按 ↓ 換成第 2 名整段候選（情境 A2）。
- `5k4ek7bug`：「這個 bug」，`.mixed`，分段「這個」｜「bug」（與推論相同）。
- `5k4ek7j`：「這個j」，`.partial`，分段「這個」｜「j」（tail）。

按鍵：`w8{Space}y94ej/{Space}m06n041j4`，buffer 是 `w8 y94ej/ m06n041j4`（19 個按鍵）。組字區「他在公園三不」，4 個可停的段。

### 情境 A：改一段再送出

| 步驟 | 按鍵 | 段游標 | 組字區（〔〕是目前段） | 學習 |
| --- | --- | --- | --- | --- |
| 1 | 打完上面的按鍵 | 結尾 | 他在公園三不 | — |
| 2 | ← | 不 | 他在公園三〔不〕 | 無 |
| 3 | ← | 三 | 他在公園〔三〕不 | 無 |
| 4 | ← | 公園 | 他在〔公園〕三不 | 無 |
| 5 | ← | 他在 | 〔他在〕公園三不 | 無 |
| 6 | ← | 他在（第一段，不再移動） | 〔他在〕公園三不 | 無 |
| 7 | ↓ | 他在；進入選字狀態；候選窗列出 `w8 y94` 的段候選：他在、她在、那在、… | 〔她在〕公園三不 | 無 |
| 8 | 1（選字狀態中的數字鍵） | 他在；選字狀態結束 | 〔他在〕公園三不 | 無 |
| 9 | ↓ 再 2 | 他在；「她在」成為鎖定段，選字狀態結束 | 〔她在〕公園三不 | 無 |
| 10 | Enter | — | 送出「她在公園三不」 | `learn(input: "w8 y94", chosen: "她在")`（Spec 008 開啟時） |

- 步驟 7：↓ 反白的候選立刻成為這一段的文字。這就是之後送出的文字（Behavior 4、11）。步驟 7 之後直接按 Enter，也送出「她在公園三不」並學習同一筆。
- 步驟 8：選回原文字「他在」，這一段不是鎖定段。

### 情境 A2：先換整段，再改一段

| 步驟 | 按鍵 | 段游標 | 組字區 | 學習 |
| --- | --- | --- | --- | --- |
| 1 | 打完情境 A 的按鍵 | 結尾 | 他在公園三不 | — |
| 2 | ↓ | 結尾；整段候選第 2 名 | 他在公園散步（3 段） | 無 |
| 3 | ← ← ← | 他在 | 〔他在〕公園散步 | 無 |
| 4 | ↓ | 他在 | 〔她在〕公園散步 | 無 |
| 5 | Enter | — | 送出「她在公園散步」 | 只有 `learn(input: "w8 y94", chosen: "她在")`。步驟 2 的整段選擇不另外學習（Behavior 1 最後一點） |

### 情境 B：用 Tab 改（T1，Owner 決定；Stage 2）

| 步驟 | 按鍵 | 組字區 | 說明 |
| --- | --- | --- | --- |
| 1 | 打完按鍵、← ← ← ← | 〔他在〕公園三不 | 同情境 A 步驟 5 |
| 2 | Tab | 〔她在〕公園三不 | 段候選第 2 個；不進入選字狀態 |
| 3 | 3 | — | 數字鍵仍是注音鍵（ˇ），加到 buffer 結尾；段游標回到結尾（Behavior 7） |

### 情境 C：鎖定段不被改回（OD-B）

| 狀態 | 事件 | 結果 |
| --- | --- | --- |
| 「她在」是鎖定段，段游標在結尾 | 再打 `ji3`（ㄨㄛˇ） | 只重算尾段 `ej/ m06n041j4ji3`；「她在」不變 |
| 同上 | 停頓 150 ms，decision model 想換成以「他在」開頭的候選 | Stage 1：`promote` 不執行；Stage 2：decision model 只能重排尾段候選。兩者「她在」都不變 |
| 同上 | 停頓後 `deepen` 找到不同的整段候選 | Stage 1：`deepen` 不執行；Stage 2：`deepen` 只對尾段執行。兩者「她在」都不變 |
| 沒有鎖定段，段游標在結尾 | 同樣的事件 | 和今天相同（整段候選） |

### 情境 D：buffer 為空

| 按鍵 | 結果 |
| --- | --- |
| Tab（終端機） | 交給 App（shell 補全照常） |
| ←、→ | 交給 App（游標照常移動） |

### 情境 E：組字中按標點（Spec 040；OD4、OD13 建議）

| 狀態 | 按鍵 | 送出 | 學習 |
| --- | --- | --- | --- |
| 段游標在「他在」，↓ 後顯示〔她在〕公園三不 | Shift+, | 一次送出「她在公園三不，」 | `learn(input: "w8 y94", chosen: "她在")` |
| 沒有改選，段游標在「公園」 | Shift+, | 一次送出「他在公園三不，」 | 無 |
| 沒有組字 | Shift+, | 照 Spec 040 | — |

## Force Analysis

Context：Spec 002 的組字狀態機、Spec 004／034 的 decision model、Spec 008 的學習、Spec 035 的鍵盤修正訊號、Spec 040 的標點送出。

F1–F6 是 Owner 的決定（2026-11-26，經主 session 轉述）。F17 是 Owner 對 Spec 040 Behavior 3 的同意（Spec 040 Status 行）。標「補充」的列是本 spec 加的，附證據或標假設。

| ID | Force | 來源 | 類型 | 需 Owner |
| --- | --- | --- | --- | --- |
| F1 | 組字中能只改其中一段，不必整句重打。 | Owner（Evidence 7 的回報） | 品質 | — |
| F2 | 改選後保留組字區；Enter 才整段送出（OD-A「保留組字」）。 | Owner | 硬限制 | 是（範圍，OD3） |
| F3 | 使用者手動改選的段鎖定；只有沒動過的段可以被 decoder 或 decision model 重排（OD-B）。 | Owner | 硬限制 | — |
| F4 | 只在 Enter 送出時學習；游標移動、反白不學習。這也修掉「↓ 後按 ← 會學習」的 bug。 | Owner | 硬限制 | 是（其他送出路徑，OD4） |
| F5 | ←／→ 在組字區內移動段游標；目前段的底線和其他段不同（IMK `markedClauseSegment`）；↓ 列出目前段的候選；選了只換這一段。 | Owner | 硬限制 | — |
| F6 | Tab = 目前段的下一個候選（T1）；buffer 為空時 Tab 交給 App。 | Owner（經主 session 轉述） | 硬限制 | — |
| F7 | 補充：buffer 為空時，所有控制鍵交給 App（終端機、表單、試算表）。 | Spec 002 I28 | 硬限制 | — |
| F8 | 補充：不確定時不改（Spec 035 F5 的精神）。沒有使用者的動作，Taipo 不自動換掉使用者看得到、已經接受的字。 | Spec 035 F5 | 硬限制 | — |
| F9 | 補充：每鍵 p95 ≤ 16 ms；段候選的解碼也算在內。 | Spec 002 I17；Evidence 8 | 硬限制 | — |
| F10 | 補充：不加新模型、不增加 decision model 的呼叫次數；記憶體增量要小。 | Spec 034 FQ2；Spec 035 F13 | 硬限制 | — |
| F11 | 補充：Spec 014、017 的數字鍵選字照常；數字在沒進入選字狀態時仍是注音鍵。 | Spec 014、017 | 硬限制 | — |
| F12 | 補充：Spec 008 開關與 Spec 010 清除的語意不變。 | Spec 008、010 | 硬限制 | — |
| F13 | 補充：狀態機留在不依賴 AppKit 的 `CompositionSession`，以 `session-cases.json` 與 Swift Testing 測。 | Spec 002 Behavior 1；`docs/process/workflow.md` | 品質 | — |
| F14 | 補充：以段的按鍵學習，只在下次單獨打那一段時生效。 | Evidence 4 | 品質 | 是（OD5） |
| F15 | 補充：各 App 畫多個 clause 的方式與候選窗位置沒有量測。 | Evidence 3（假設） | 硬限制 | — |
| F16 | 補充：設計只依一般、廣為人知的輸入法行為（macOS 內建注音、新酷音式的段游標）描述；不參考任何第三方輸入法原始碼。 | 主 session 指示 | 硬限制 | — |
| F17 | 組字中按標點：送出顯示的候選，緊接著送出標點，一次送出；學習規則同 Enter。 | Spec 040 Behavior 3（Owner 同意）；Evidence 9 | 硬限制 | 是（OD4、OD13） |
| F18 | 補充：組字區顯示什麼，送出就是什麼。Enter、數字鍵、標點今天都送出反白的候選（Spec 014、Spec 040 Behavior 3）。 | Evidence 1、9 | 硬限制 | — |

衝突：
- F2 對 Spec 014：今天數字鍵與點選直接送出整段。若 OD-A 也套用在整段候選，常見情況（只選一次就送出）多按一次 Enter。處理：OD3。
- F6 對 F7：組字中按 Tab，今天是「送出再把 Tab 交給 App」（Spec 002 Behavior 9）。T1 之後 Tab 被吃掉；在終端機要先 Enter 再 Tab。buffer 為空時不受影響。處理：接受這個代價（Owner 決定 T1），在 Stage 2 修訂 Spec 002 Behavior 9。
- F3 對 Evidence 6：`promote` 與 `deepen` 換整段候選，會蓋掉鎖定段。處理：Stage 1 在有鎖定段時不執行兩者；Stage 2 讓兩者只作用在尾段（Behavior 8）。
- F4 對 Spec 002 Behavior 8：今天 Space、數字鍵、點選、其他鍵、失焦的送出都會學習非第一名。處理：段改選依 OD4 學習；尾段候選的學習維持 Spec 002 Behavior 8（Behavior 11、12）。
- F4 對 F17：Owner 說「只在 Enter 學習」（2026-11-26），之後又同意 Spec 040「標點的學習規則同 Enter」（2026-11-28）。兩者在有鎖定段時給出不同答案。處理：OD4。
- F4 對 F14：Enter 時學到的段，下次打整句不一定用上（PR #44 量到中文詞 0/6）。處理：OD5；套用規則另開 spec。
- F5 對 Spec 005：buffer 超過 24 鍵會自動送出前段，使用者可能來不及回頭改。處理：OD8。

### Solution Space

| 方案 | 說明 | 滿足 | 取捨／變差 | 判定 |
| --- | --- | --- | --- | --- |
| S0 空設計 | 只有 Spec 002 I30（吃掉 ←／→）。改錯就 Backspace 重打，或在整段候選找。 | F4、F7–F13 | F1、F5 不滿足 | 否決 |
| **S1 段游標＋鎖定段＋只重算尾段（建議）** | 段來自顯示的候選的 `segments`；改選的段鎖定；之後的解碼、`deepen`、decision model 只作用在尾段。全部在 `CompositionSession`。 | F1–F13、F15–F18 | 尾段之前、沒有鎖定的段不再重排（比 OD-B 允許的更保守）；學習效果有限（F14） | **採用** |
| S2 有限制的整段重解 | decoder 新增「某些按鍵範圍固定為某字」的限制，每次重解整個 buffer，所有沒鎖定的段都可重排。 | F1–F5，重排範圍較大 | 要改 `TaipoCore` 的 DP；每鍵成本上升（F9）；行為較難預測（F8） | 延後：S1 上線後若「前段沒被重排」造成錯字再開 spec |
| S3 逐字游標 | 游標以「字」而不是「詞」為單位，可在字之間插入或刪除按鍵（新酷音式的行為，一般知識）。 | F1 | 需要按鍵與字的對應、插入時重算分段；範圍大很多 | 延後（Non-goals） |
| S4 滑鼠點組字區定位 | 點哪個字，段游標就到哪。 | F1 | 輸入法看不到滑鼠事件（Spec 035 Evidence 2） | 否決 |

Pattern：「使用者的選擇是硬限制」。使用者改過的地方，系統只讀不寫；自動化只處理使用者還沒碰過的部分。

### Tab 的方案（Owner 已決定 T1）

Owner 問：「有辦法 Tab 來自動更正補全嗎？」以下是分析與決定。

| 方案 | 說明 | 衝突與成本 | 判定 |
| --- | --- | --- | --- |
| **T1** | Tab = 目前段的下一個候選（段游標在結尾時是尾段候選的下一個）。一次按鍵完成一次鍵盤修正，不開啟選字狀態。 | 組字中的 Tab 不再交給 App（F6 對 F7 衝突，見上）。不需新模型、不增記憶體，延遲同 ↓。只在使用者按下時才換字，符合 F8。 | **Owner 接受（2026-11-26，經主 session 轉述）** |
| T2 | Tab = 接受後續字詞的補全建議。建議以淡色字顯示在組字區後面，只來自詞庫與使用者詞，只在有把握時顯示。 | 要定義「有把握」與顯示樣式；淡色字在不同 App 的畫法未量測（F15）；每鍵多一次前綴查詢（F9）；建議出現與消失會讓組字區閃動。 | 延後：另開 spec |
| T3 | Tab = 請 decision model 自動更正整個組字區。 | 每次按 Tab 等一次 decider（Spec 034 `score` 來回 p95 約 113 ms，冷啟動另計；Spec 035 Evidence 4）；選字設定沒有開啟模型時無作用；模型可能改掉使用者已接受的段，違反 F3、F8。 | 延後：S1 上線、有改選紀錄後再評估 |
| T4 | Tab 維持 Spec 002 Behavior 9（送出再交給 App）。 | 沒有新功能；F6 不滿足。 | 不採用（Stage 1 暫時沿用，Stage 2 換成 T1） |

共同規則（所有方案）：buffer 為空時，Tab 一律交給 App（F7）。

## Simplification Review

1. **質疑需求**
   - 段游標：F1、F5。沒有它就只能整段改。
   - 鎖定段：F3。沒有它，停頓後 decision model 會把使用者改好的段換回去（Evidence 6）。
   - 尾段：讓「之後打字」「`deepen`」「decision model」有一個明確、不含鎖定段的範圍。
   - 段候選：F5 要只列這一段的候選。
2. **刪除**
   - 刪除改變段的邊界（把「他在」拆成「他｜在」）。只能換文字，不能換分段（Non-goals）。
   - 刪除在段中間插入按鍵；新按鍵一律加在 buffer 結尾（Behavior 7）。
   - 刪除逐字游標（S3）與滑鼠定位（S4）。
   - 刪除尾段之前、沒有鎖定的段的重排（S2 延後）。
   - 刪除 T2、T3。
   - 刪除「預覽」狀態：↓／↑ 反白的候選直接成為該段的文字（F18）。
   - 刪除 Stage 0 的探測版輸入法：Stage 1 已經是可安裝的最小版本，由它的真機確認（CE30）取代。
3. **簡化**
   - 段直接取自顯示的候選的 `segments`，不新增分段演算法。
   - 段候選直接用 `decoder.decode(段的按鍵, previousLanguage: 前一段的語言)`，不新增 decoder API。
   - 鎖定的定義只看「文字是否等於原文字」，不另存旗標。
   - 學習沿用 `Decoder.learn(input:chosen:)`，不新增資料格式。
   - 所有送出路徑共用一個「送出顯示的文字」的函式；差別只在學不學鎖定段（Behavior 11、12、16）。
   - Stage 1 遇到鎖定段時，`deepen` 與 `promote` 直接不執行；只作用在尾段的版本留到 Stage 2。
4. **縮短驗證週期**：全部規則在 `CompositionSession`，以 `session-cases.json` 與具名測試跑 `swift test`。只有底線、游標與候選窗位置要真機看（`[manual]`）。
5. **自動化**：`taipo-bench session` 加入含 ←／↓／數字鍵的按鍵序列，量每鍵延遲。

## Behavior

標「OD-n 建議」的是建議選項；Owner 決定後更新。每條 Behavior 對應的 Acceptance ID 與 Stage 見「Stages」的對照表。

1. **段列表**（F5；Evidence 2）：
   - 沒有鎖定段時，段列表是顯示的候選（`candidates[selectedIndex]`）的 `segments`。在結尾按 ↓ 換了整段候選，段列表跟著換。
   - 候選沒有 `segments`（`.learned`、`.literal`、英文）時，段列表只有一段：範圍是整個 buffer，文字是候選文字。
   - `isTail == true` 的段（未完成的音節）留在段列表中顯示，但段游標不停在它上面（OD9 建議 A）。
   - 有鎖定段時，段列表是：尾段之前的段（鎖定或沒有鎖定）保持原樣，加上尾段候選中選中那一個的 `segments`。
   - 鎖定段增加或解除時，尾段依定義改變：一段變成鎖定段時，尾段縮成它之後的段；最後一個鎖定段解除時，尾段變回整個 buffer。尾段候選改為「尾段目前的文字」加上 `decoder.decode(尾段的按鍵, previousLanguage: 最後一個鎖定段的語言，沒有鎖定段時用今天的 previousLanguage)` 的候選，去掉重複。第一個是目前的文字，選中第一個，所以組字區不變。例子：「她在」鎖定後打 `ji3`，再回到第一段選回「他在」：組字區仍是「他在」加上打 `ji3` 後的尾段文字，尾段候選第一個就是這段文字，Enter 送出它而且不學習。
   - 有鎖定段之後，結尾原先選的整段候選不另外學習；學習只看鎖定段與尾段候選（Behavior 11）。
2. **段游標與 ←／→**（F4、F5；取代 Spec 002 Behavior 14 中「組字區內的游標移動不在本 spec 範圍」）：
   - buffer 非空時，←／→（無 ⌘／⌃／⌥）被吃掉，不送出、不學習。
   - 每次 buffer 改變後，段游標回到結尾。
   - ←：結尾 → 最後一個可停的段；某段 → 前一個可停的段；已在第一個可停的段時不動。
   - →：某段 → 下一個可停的段；最後一個可停的段 → 結尾；已在結尾時不動。
   - 移動段游標時，結束選字狀態（`isSelecting = false`）。目前段保留選字狀態中顯示的文字，不改回。
   - **Item #179（v0.1.2）取代**：候選列表開啟時（`isSelecting == true`），←／→ 改為翻頁，不移動段游標（見 Spec 049 TB19）。要保留選字再換段，先按數字鍵或 `Space` 確認；按 `Esc` 會還原選字並關閉列表。只有列表關閉時，←／→ 才移動段游標。
   - 只有一個可停的段時，← 從結尾移到這一段，→ 回到結尾。
   - **Item #232 PD-08 Owner 裁決（2026-12-17）**：段游標在某段、列表關閉時（`isSelecting == false`），候選窗不顯示（`showsCandidateWindow` 只看 `isSelecting`，與 Vim Normal 模式同一條規則）。Key2Text 模型已回覆的整句，第一下 ← 逐字切開並停在最後一個字（不是整個詞），之後 ←／→ 逐字移動；沒有模型回覆的規則引擎讀音仍以詞庫詞為段（TB21 詞級學習）。共用契約：`contracts/composition-golden` NAV-13、NAV-14、NAV-16、NAV-17。
   - buffer 為空時，←／→ 交給 App（Spec 002 I30 不變）。
3. **顯示**（F5、F15；OD6）：
   - `CompositionSession` 提供每一段在顯示的文字中的 UTF-16 範圍，以及目前段的索引（段游標在結尾時為 nil）。`TaipoIMEApp` 只把它們轉成屬性。
   - `setMarkedText` 的每一段有自己的 `.markedClauseSegment` 值（0、1、2…）。
   - 目前段用 `.underlineStyle: thick`，其他段用 `single`。段游標在結尾時全部 `single`（與今天相同）（OD6 建議 A）。
   - `selectionRange` 的位置：段游標在某段時是該段的起點；在結尾時是文字結尾（與今天相同）。目的是讓候選窗靠近目前段（推論，CE30 確認）。
4. **段候選與 ↓／↑**（F5、F11、F18）：
   - 段游標在結尾、沒有鎖定段：↓／↑ 與今天相同（整段候選，Spec 002 Behavior 7、Spec 014）。
   - 段游標在結尾、有鎖定段：↓／↑ 在尾段候選中移動；選中的候選只換尾段。
   - 段游標在某段：段候選是「該段的原文字」加上 `decoder.decode(該段的按鍵, previousLanguage: 前一段的語言)` 的候選，去掉重複，去掉 `.literal` 與 `.partial`。第一個一定是原文字。
   - 段候選在第一次需要時（↓／↑、Tab、數字鍵、點選、候選窗）建立。之後到 buffer 改變之前不重建，順序固定。尾段候選也一樣，在 Behavior 1 的時機才重建。
   - 反白從目前文字在目前清單中的位置開始。例子：「她在」是段候選第 2 個；第一段已經是「她在」時按 ↓，反白移到第 3 個；按 `1` 選回第 1 個「他在」。
   - ↓／↑ 在目前清單中移動反白（不循環，與 Spec 002 Behavior 7 相同），並進入選字狀態。反白的候選立刻成為該段（段上）或尾段（結尾）的文字；其他段不變。顯示的文字就是之後送出的文字。
   - **Item #232 PD-08／PD-09**：段上列表關閉時，第一下 ↓／↑ 只打開該段列表、反白停在目前文字，不改字；第二下起才移動反白（與 Spec 014 整句列表相同）。列表關閉時按數字鍵不選字（沒有可見的列），按鍵被吃掉。
   - 候選窗反白改變（`highlight`）與 ↓／↑ 相同，只是不進入選字狀態（與今天相同）。索引超出目前清單時不變。
   - 候選窗顯示目前清單的那一頁；數字鍵 1–9 依 Spec 014 選那一頁的列（Behavior 5）。
5. **改選與鎖定**（F2、F3；OD3）：
   - 段游標在某段時，以數字鍵或點選選一個段候選：該段換成這個文字，結束選字狀態，段游標停在該段，**不送出**。結束選字狀態後列表關閉，候選窗隱藏（Item #232 PD-08）。macOS 候選窗的點選改走 `selectInCandidateWindow`：候選窗隱藏時點選不做事（Item #232 PD-06）；iOS 候選列一直顯示，仍用 `select`。
   - 段游標在結尾時，以數字鍵或點選選目前清單的一列：照 Spec 014 送出（OD3 建議 A）。送出的是換上這一列之後顯示的文字；學習見 Behavior 11、12。
   - 一段的文字不等於原文字時，它是鎖定段。選回原文字時，它不再是鎖定段。
   - buffer 改變使該段的按鍵改變時（Behavior 9），原文字與鎖定一起丟掉。
6. **Tab（T1，Owner 決定；Stage 2）**（F6、F7、F11；**已由 Spec 049 Behavior 2 取代**）：
   - **現行規格請見 Spec 049 Behavior 2（AI 原生 `Tab` 跳轉）**：組字中首次按 `Tab` 進入段游標並聚焦最早不確定／可編輯段且進入選字態（`isSelecting == true`，WYSIWYG 不先改字；純 ASCII 緩衝區則放行給宿主 App），續按 `Tab` 才於段候選正向循環，`Shift+Tab` 依跳轉歷史退回。
   - （以下為原 Spec 036 Stage 2 舊設計，留作歷史脈絡：原設計為按 `Tab` 直接循環目前清單且不進入選字狀態。）
   - buffer 非空時，Tab（keyCode 48，無 ⌘／⌃／⌥／Shift）被吃掉：目前清單的反白移到下一個，並成為該段（段上）或尾段（結尾）的文字。
   - 最後一個之後回到第一個（循環），所以連按 Tab 可以回到原文字。
   - Tab 不進入選字狀態：之後的數字鍵仍是注音鍵（Spec 014 不受影響）。
   - 候選窗跟著反白（與 ↓ 相同的視窗），但不改變選字狀態。
   - 只有一個候選時，Tab 被吃掉，什麼都不變。
   - Shift+Tab：上一個候選，循環（OD10 建議 A）。
   - buffer 為空時，Tab 與 Shift+Tab 交給 App。
   - Tab 造成的改選和 ↓ 一樣：在段上會鎖定，在 Enter 時學習（Behavior 11）。
   - Stage 1 的 Tab 維持 Spec 002 Behavior 9（Behavior 12 的「其他鍵」）。
7. **段游標不在結尾時打字**（F2、F11；OD7）：
   - 注音鍵、英文鍵、當一聲的 Space 一律加在 buffer 結尾，段游標回到結尾。鎖定段不變（OD7 建議 A）。
   - Space 是當一聲還是送出（Spec 002 I2），以「尾段的按鍵加空白」的解碼判斷。沒有鎖定段時與今天相同。
   - Spec 017 的數字鍵直接選字只在段游標在結尾時判斷，看的是尾段候選的第一個。段游標在某段、不在選字狀態時，數字鍵是注音鍵。
8. **尾段、`deepen` 與 decision model**（F3、F8、F10）：
   - buffer 改變時，只重算尾段：`decoder.decode(尾段的按鍵, previousLanguage: 最後一個鎖定段的語言)`。沒有鎖定段時與今天相同（整個 buffer）。
   - Stage 1：有鎖定段、段游標不在結尾、或在選字狀態時，`deepen` 與 `promote` 都不執行（回傳 false）。沒有鎖定段而且段游標在結尾時，與今天相同。decider 的呼叫次數不超過今天（F10）。
   - Stage 2：有鎖定段時，`deepen` 只對尾段執行；`DecisionCoordinator` 只對尾段候選做決定，前後文是 `textBeforeCursor` 加上尾段之前所有段的文字；`promote` 只在「尾段的按鍵」與「鎖定段的內容」都和排程時相同時才生效。段游標不在結尾或在選字狀態時，仍不執行。
   - 尾段之前、沒有鎖定的段不重算（S1 比 OD-B 允許的更保守）。
9. **Backspace**（Spec 002 Behavior 6；OD1；**段上行為已由 Spec 049 Behavior 5 取代**）：
   - **現行規格請見 Spec 049 Behavior 5（原地段重打）**：段游標聚焦於某段（`cursor != nil`）時按 `Backspace`，改呼叫 `beginRetype(at:)` 僅刪除該段並就地重打（不再刪除 buffer 最後一鍵或將段游標退回結尾）；段游標在結尾（`cursor == nil`）時維持刪掉 buffer 最後一個按鍵。
   - 被刪的按鍵屬於某個鎖定段時（`cursor == nil` 路徑），該段不再鎖定，併入尾段重算。
   - buffer 為空時交給 App。
10. **Esc**（Spec 002 Behavior 5；OD2；**結尾選字態與 Tab 進入態已由 Spec 049 Behavior 2 取代**）：
    - 段游標在某段、在選字狀態：結束選字狀態，該段回到進入選字狀態前的文字，組字區保留（OD2 建議 C；若係經 Spec 049 AI `Tab` 進入，第 1 下 `Esc` 一併退出段游標而不清空組字區）。
    - 段游標在某段、不在選字狀態：段游標回到結尾，組字區保留（OD2 建議 C）。
    - 段游標在結尾（**已由 Spec 049 Behavior 2 修訂**）：若處於 Stage 2 選字狀態（如 `ji3{Down}{Esc}`），第 1 下 `Esc` 先退出選字狀態退回 Stage 1 並保留 buffer；在 Stage 1（非選字狀態）再按 `Esc` 才清空組字區、不送出。
    - buffer 為空時交給 App。
11. **Enter 送出與學習**（F2、F4、F12、F18）：
    - buffer 非空時，Enter 送出顯示的文字，清空組字區。選字狀態中顯示的文字也算在內。
    - Spec 008 開關開啟時，每個鎖定段呼叫一次 `Decoder.learn(input: 該段的按鍵, chosen: 該段的文字)`（OD5 建議 A）。
    - 尾段候選選的不是第一個時，再呼叫一次 `Decoder.learn(input: 尾段的按鍵, chosen: 尾段的文字)`。沒有鎖定段時尾段就是整個 buffer，所以這條等於 Spec 002 Behavior 8（今天的行為）。
    - 學習失敗時照 Spec 002 I14：照常送出，記錄診斷訊息。
    - 移動段游標、反白（↓／↑、Tab、`highlight`）都不學習。
12. **其他送出路徑**（F4、F18；OD3、OD4、OD8）：
    - 這些路徑都送出顯示的文字：Space 送出、其他鍵（Spec 002 Behavior 9；Stage 1 含 Tab）、段游標在結尾時的數字鍵與點選（Spec 014）、失焦與語音開始（`commitComposition`）、英數切換（Spec 013）。Spec 005 自動送出只送出前段（OD8）。
    - 鎖定段的學習依 OD4。OD4 建議 A：結尾的數字鍵與點選和 Enter 相同，學習鎖定段（Spec 014 Behavior 2「學習規則同 Enter」）；其他路徑不學習鎖定段。
    - 尾段候選的學習維持各 spec 現狀：Space、其他鍵、數字鍵、點選、失焦、語音開始在非第一個時學習；英數切換與自動送出不學習（Evidence 1）。
    - Spec 005 自動送出（OD8 建議 A）：照今天以整個 buffer 的按鍵數判斷，前段取自段列表，含鎖定段也照樣送出；送出的鎖定段不學習。
13. **Spec 008 與 Spec 010**（F12）：開關關閉時不學習（Behavior 11、12 的 `learn` 都不呼叫）。Spec 010 清除後，段候選與尾段候選依清除後的 decoder 計算。不新增資料檔。
14. **紀錄與隱私**：診斷訊息與 os_log 只記代碼與數字（段數、段游標位置、是否鎖定、學習次數），不記段的文字與按鍵。Spec 007 inspector 照現狀（只在 Owner 開啟時；列出的是尾段候選）。
15. **可移植性**（F13）：段列表、段游標、鎖定、尾段、Tab、標點送出的規則全部在 `CompositionSession`（library `TaipoIME`，不依賴 AppKit）。`TaipoIMEApp` 只做按鍵對應、`setMarkedText` 屬性與候選窗。Stage 2 才在 `key(for:)` 新增 `.tab`、`.backtab`。
16. **標點鍵（Spec 040）**（F17、F18；OD4、OD13）：
    - 本條在 Spec 040 merge 之後生效。Spec 040 的 `punctuate` 在組字中改走 Enter 的送出函式（Behavior 11），不直接呼叫 `commitSelected()`。PR #45 與本 spec 的 Stage 1 PR，後 merge 的那一個負責這個修改。
    - buffer 非空時按標點鍵：送出顯示的文字，緊接著送出標點，合成一個字串一次送出，組字清空。段游標的位置與選字狀態都不影響（OD13 建議 A）。
    - 學習依 OD4。OD4 建議 A：與 Enter 相同，學習鎖定段與尾段候選（Spec 040 Behavior 3）。
    - Spec 040 Behavior 6 的「前一個字元」是整個送出文字的最後一個字元，不是目前段的最後一個字元。
    - 沒有改選時，結果與 Spec 040 相同（Spec 040 PT3 不變）。
    - buffer 為空、或在英文模式時，照 Spec 040。

需要同步修訂的其他 spec（與實作同一個 PR）：
- Stage 1：Spec 002 Behavior 5（段上的 Esc）、6（Backspace 後段游標）、7（↓／↑ 的對象）、14（←／→ 的新意義）；Spec 002 I30 case `left-after-down-does-not-learn` 的按鍵（`{Left}` 之後段游標在段上，要多一個 `{Esc}` 才清空，OD2 C）；Spec 014（數字鍵在段候選中的意義）；Spec 005（含鎖定段時的自動送出）。
- Spec 040 已 merge 時（Stage 1）：Spec 040 Behavior 3 加一句「有段改選時依 Spec 036 Behavior 16」。OD4 選 B 時，另把 Spec 040 Behavior 3 與 Spec 014 Behavior 2 的「學習規則同 Enter」改成「同 Enter，但不學習鎖定段」。
- Stage 2：Spec 002 Behavior 9（移除 Tab）。

## Stages

前一階段未通過就停止並回報 Owner。

### Stage 1：最小可用版本（←／→、↓／↑、Enter；狀態機與輸入法接線，可安裝試用）

- 開工條件：OD 清單中標「擋 Stage 1」的 OD 都有決定。
- **E1-1 真實分段（第一個 commit）**：執行 `swift run taipo explain 'w8 y94ej/ m06n041j4'`、`swift run taipo explain 'w8 y94'`、`swift run taipo explain '5k4ek7bug'`、`swift run taipo explain '5k4ek7j'`。用結果更新 Example 的推論欄位與 CE 中的示意字，記下時間與 HEAD。分段和推論不同時，只改 Example 與 CE 的字，不改 Behavior。
- 範圍：Behavior 1–5、7、8（Stage 1 部分）、9–15、16（Spec 040 已在 `origin/main` 時）。開工時以 `git log origin/main` 判斷 Spec 040 是否已 merge。2026-11-30：Spec 040 還沒 merge，但 Stage 1 PR 以 PR #45 的 branch 為基礎、在它之後 merge，所以 Behavior 16 也在 Stage 1 實作（見 Open Decisions）。
- `CompositionSession`：段列表、段游標、段候選、鎖定、尾段重算、送出顯示的文字、Enter 學習、其他送出路徑。擴充 `session-cases.json` 與 `SessionTests.swift`。Traceability 仍是 pending：檢查器一旦強制，會要求 Stage 2 的 ID 也有測試。Stage 1 的 verifier 逐一確認上表 Stage 1 欄的 ID 都有名稱含 `CEn:` 的測試或 case row。
- `TaipoIMEApp`：
  - `updateMarkedText`：每段一個 clause、目前段粗底線、`selectionRange` 在目前段起點（OD6 A）。
  - 候選窗：顯示目前清單；`candidateSelected` 在段上不送出；`apply` 依目前清單的長度決定是否顯示候選窗。
  - `key(for:)` 不變（←／→ 已由 Spec 002 I30 對應；Tab 仍是 `.other`）。
  - `scheduleDecision` 不變；保護在 `CompositionSession` 的 `deepen` 與 `promote`。
- 通過條件：下表 Stage 1 的 ID 全部通過，而且 CE30 通過（Owner 在文字編輯與備忘錄看得出目前段）。CE30 不通過時停止，回報 Owner 改用 OD6 B 或 C。

### Stage 2：Tab 與尾段的自動化

- Behavior 6（T1；Shift+Tab 依 OD10）。`key(for:)`：Tab → `.tab`，Shift+Tab → `.backtab`；`parseKeys` 新增 `{Tab}`、`{Shift+Tab}`。
- Behavior 8 的 Stage 2 部分：`deepen` 與 decision model 只作用在尾段；`scheduleDecision` 只排程尾段。
- 修訂 Spec 002 Behavior 9（移除 Tab）。
- 以加入 Tab 的按鍵序列重跑 CE27。

### Stage 3：Owner 真機確認

見「真機驗證步驟」。各 App 的 clause 顯示表由 Owner 確認後，OD6 定案。

### Behavior、Acceptance 與 Stage 對照

| Behavior | Acceptance | Stage |
| --- | --- | --- |
| 1 段列表 | CE1、CE22、CE45 | 1 |
| 2 段游標與 ←／→ | CE2、CE13、CE14、CE33 | 1 |
| 3 顯示 | CE36、CE30 | 1 |
| 4 段候選與 ↓／↑ | CE3、CE21、CE32、CE43 | 1 |
| 5 改選與鎖定 | CE4、CE10、CE44 | 1 |
| 6 Tab | CE6、CE7、CE8、CE20、CE40、CE41 | 2 |
| 7 段游標不在結尾時打字 | CE9、CE38 | 1 |
| 8 尾段（Stage 1 部分） | CE15、CE18、CE39 | 1 |
| 8 尾段（Stage 2 部分） | CE16、CE17 | 2 |
| 9 Backspace | CE19 | 1 |
| 10 Esc | CE11 | 1 |
| 11 Enter 送出與學習 | CE5、CE25、CE32 | 1 |
| 12 其他送出路徑 | CE23、CE24、CE42 | 1 |
| 13 Spec 008 與 Spec 010 | CE12、CE37 | 1 |
| 14 紀錄與隱私 | CE25、CE29 | 1 |
| 15 可移植性 | CE26 | 1 |
| 16 標點鍵 | CE34、CE35 | 1（Spec 040 merge 後） |
| Budget | CE27、CE28 | 1 |
| 真機 | CE31 | 3 |

## Acceptance

測試計畫的 case file 在 Stage 1 建立（見「Test plan」）。Example 的字以 Stage 1 E1-1 擷取的實際分段為準；下列以 E1-1 實測的「他在｜公園｜三｜不」描述（4 個可停的段）。「情境 A 的按鍵」指 `w8{Space}y94ej/{Space}m06n041j4`。「learn 紀錄」指測試注入、記錄每次 `learn(input:chosen:)` 呼叫的紀錄。每個 ID 只屬於一個 Stage（見上表）。

### Behavior
- CE1：具名測試（case file）：段列表。情境 A 的 buffer 有 4 個可停的段（他在｜公園｜三｜不）；單一詞（`ji3` → 一段，範圍整個 buffer）；`.learned` 候選（先學 `g4cl3` → 示好）只有一段。
- CE2：具名測試（case file）：← 的邊界。結尾按 ← 1、2、3、4、5 次，段游標依序是不、三、公園、他在、他在（第 4 與第 5 次兩側）。→ 從他在按 4 次回到結尾，第 5 次仍在結尾。全程 `consumed == true`、`commit == nil`、buffer 不變。
- CE3：具名測試：段候選。段游標在「他在」按 ↓：段候選第一個是「他在」，清單含「她在」，不含 `.literal` 與 `.partial`；組字區只有第一段改變。
- CE4：具名測試（case file）：情境 A 步驟 9–10。`↓` `2` 後 `commit == nil`，組字區「她在公園三不」；Enter 送出「她在公園三不」。
- CE5：具名測試：Enter 學習。情境 A 送出後，learn 紀錄剛好一筆 `("w8 y94", "她在")`。之後單獨打 `w8{Space}y94`，第一名是「她在」（`.learned`）。
- CE6：具名測試（case file）：Tab（T1）。段游標在「他在」按 Tab 一次 → 「她在」（段候選第 2 個）；按 Tab 到最後一個之後再一次 → 回到「他在」（循環兩側）。之後按 `3` 加到 buffer（Tab 不進入選字狀態）。
- CE7：具名測試：Shift+Tab 從第 2 個回到第 1 個；從第 1 個循環到最後一個（OD10 建議 A）。
- CE8：具名測試（case file）：在結尾、沒有鎖定段時，Tab 換整段候選的下一個；Enter 送出它，學習同 Spec 002 Behavior 8。
- CE9：具名測試：鎖定後打字。「她在」鎖定後、段游標在結尾時打 `ji3`：第一段仍是「她在」，只有尾段改變，段游標在結尾。
- CE10：具名測試：選回原文字解除鎖定。`↓` `2` 再 `↓` `1` 後 Enter：送出「他在公園三不」，learn 紀錄為 0 筆。
- CE11：具名測試：Esc（OD2 建議 C；**結尾選字態已由 Spec 049 Behavior 2 修訂**）。段上選字狀態中按 Esc：該段回到原文字，buffer 保留；段游標在某段、不在選字狀態時按 Esc：段游標回到結尾，buffer 保留；結尾處於 Stage 2 選字狀態按第 1 下 Esc（`ji3{Down}{Esc}`）退出選字狀態退回 Stage 1 並保留 `ji3`，Stage 1 再按第 2 下 Esc 才清空（見 `CompositionEditTests.swift`）。
- CE12：具名測試：Spec 008 開關關閉時，情境 A 照樣送出「她在公園三不」，learn 紀錄為 0 筆；正向對照：開啟時 1 筆。
- CE32：具名測試（case file）：顯示即送出。情境 A 的按鍵加 `{Left}{Left}{Left}{Left}{Down}{Enter}`：送出「她在公園三不」，learn 紀錄 1 筆 `("w8 y94", "她在")`。另一側：`{Left}{Left}{Left}{Left}{Down}{Up}{Enter}` 送出「他在公園三不」，learn 紀錄 0 筆。
- CE33：具名測試（case file）：↓ 後移動段游標保留文字。情境 A 的按鍵加 `{Left}{Left}{Left}{Left}{Down}2{Right}`（列表開啟時 → 會換字並保持列表開啟〔TB23〕，所以先以數字 `2` 確認並關閉列表）：組字區「她在公園三不」，段游標在「公園」，`isSelecting == false`，`commit == nil`，learn 紀錄 0 筆；再按 `{Enter}` 後 learn 紀錄 1 筆。
- CE34：具名測試：標點送出整個組字區（Spec 040 merge 後；OD4 A、OD13 A）。段游標在「他在」、按 ↓ 後按 Shift+,：`consumed == true`，一次送出「她在公園三不，」，learn 紀錄 1 筆。正向對照：沒有改選、段游標在「公園」時按 Shift+,：送出「他在公園三不，」，learn 紀錄 0 筆。
- CE35：具名測試：標點的「前一個字元」取整個送出文字（Spec 040 merge 後）。試驗設定開：組字「這個 bug」（`5k4ek7bug`，分段「這個｜bug」，E1-1 實測）、段游標在「這個」時按 Shift+,，送出「這個 bug,」（半形）。另一側：組字「他在公園三不」、段游標在「他在」時按 Shift+,，送出全形「，」。
- CE36：具名測試：段的顯示範圍。段游標在「公園」時，session 回報四段 UTF-16 範圍（起點, 長度）為 (0, 2)、(2, 2)、(4, 1)、(5, 1)，目前段索引 1；段游標在結尾時，範圍相同、目前段索引為 nil。
- CE38：具名測試（case file）：段游標不在結尾時打字。`{Left}{Left}{Left}{Left}{Down}2` 讓「她在」鎖定、段游標停在第一段，再打 `ji3`：`ji3` 加在 buffer 結尾，段游標回到結尾，第一段仍是「她在」。另一側：同樣鎖定後先按 `{Right}{Right}{Right}{Right}` 回到結尾再打 `ji3`，buffer 與組字區相同。
- CE44：具名測試：點選。段游標在「他在」時 `select(1)` 回傳 nil（不送出），第一段變成「她在」，段游標不動；段游標在結尾、沒有鎖定段時 `select(1)` 照 Spec 014 送出第 2 個整段候選（OD3 建議 A，兩側）。

### Failure and retry
- CE13：具名測試（case file）：游標移動不學習。`g4cl3{Left}{Down}2` 在段上選非第一名後按 →，再按 Esc 直到清空；之後重打 `up{Space}`，第一名不變，learn 紀錄為 0 筆（同 Spec 002 I30 `left-after-down-does-not-learn` 的路徑）。
- CE14：具名測試（case file）：buffer 為空時，←、→ 都 `consumed == false`、`commit == nil`。正向對照：buffer 非空時 `consumed == true`。
- CE15：具名測試：decision model 不改鎖定段。以假 decider 回傳「以他在開頭的整段候選」；`promote` 回傳 false，「她在」不變。正向對照：沒有鎖定段時 `promote` 生效。
- CE16：具名測試：`deepen` 只作用在尾段（Stage 2）。有鎖定段時，鎖定段不變，尾段可變。
- CE17：具名測試：排程後鎖定段改變（排程時「她在」、決定到達前改回「他在」），`promote` 回傳 false（Stage 2）。
- CE18：具名測試：段游標在某段、不在選字狀態時，`deepen` 與 `promote` 都回傳 false；回到結尾、沒有鎖定段時照常執行。
- CE19：具名測試（case file）：Backspace 刪掉尾段的鍵，鎖定段不變；刪到鎖定段的鍵時，該段不再鎖定並重算；段游標回到結尾（OD1 建議 A）。兩側各一個 case：刪到鎖定段最後一鍵之前與之後。
- CE20：具名測試：Tab 在只有一個候選時被吃掉，組字區與候選不變。
- CE21：具名測試：段的按鍵 `decode` 只回傳 `.literal` 時（測試用小詞庫），段候選只有目前的文字；↓ 不改變組字區。
- CE22：具名測試：段游標不停在 `isTail` 段（OD9 建議 A）。`5k4ek7j`（Spec 003 X4，第一名「這個j」）：← 從結尾移到「這個」；再按 ← 仍在「這個」。
- CE23：具名測試（case file）：其他送出路徑不學習鎖定段（OD4 建議 A）。改選「她在」後，Space 送出、`@`（Spec 040 Behavior 8 不改的鍵）送出、`commitComposition`、`toggleEnglishMode` 各一個 case：送出文字含「她在」，learn 紀錄為 0 筆。
- CE24：具名測試（case file）：Spec 005 自動送出（OD8 建議 A）。前段沒有鎖定段時照 Spec 005 送出；前段含鎖定段時也送出，送出文字含鎖定段的文字，learn 紀錄為 0 筆。24 鍵與 25 鍵兩側。
- CE25：具名測試：Enter 時 learn 丟出錯誤，仍送出「她在公園三不」，診斷訊息有一行且不含段文字（同 Spec 002 I14）。
- CE26：具名測試（靜態）：`CompositionSession.swift` 不 import AppKit 或 InputMethodKit。
- CE37：具名測試：Spec 010 清除。情境 A 送出後單獨打 `w8{Space}y94`，第一名是「她在」（正向對照）；呼叫 `clearUserDictionary` 後再打，第一名是「他在」，段候選不含 `.learned`。
- CE39：具名測試：Stage 1 的 `deepen` 保護。以 Spec 006 R1 的輸入 `ao6vu;3q2lr3`：沒有鎖定段時 `deepen` 回傳 true（正向對照）；另一個 session 先在段上改選一段、回到結尾，`deepen` 回傳 false，組字區不變。
- CE40：具名測試（case file）：Tab 不學習（Stage 2）。`up{Space}` 後按 Tab、Shift+Tab，再按 Esc 直到清空；重打 `up{Space}`，第一名不變，learn 紀錄為 0 筆。
- CE41：具名測試（case file）：buffer 為空時，Tab、Shift+Tab 都 `consumed == false`、`commit == nil`（Stage 2）。正向對照：buffer 非空時 Tab `consumed == true`、`commit == nil`。
- CE42：具名測試（case file）：結尾的數字鍵送出學習鎖定段（OD3 A、OD4 A）。情境 A 的按鍵加 `{Left}{Left}{Left}{Left}{Down}2{Right}{Right}{Right}{Right}{Down}1`：送出「她在公園三不」，learn 紀錄 1 筆 `("w8 y94", "她在")`。另一側：同樣改選後以 `@` 送出，learn 紀錄 0 筆。
- CE43：具名測試：`highlight` 在段上。段游標在「他在」時 `highlight(1)`：第一段變成「她在」，`isSelecting` 不變，learn 紀錄 0 筆；`highlight(99)`（超出段候選）時組字區不變。
- CE45：具名測試：打字後解除最後一個鎖定段。「她在」鎖定後打 `ji3`，回到第一段，以 ↓／↑ 與數字鍵選回「他在」：沒有鎖定段，組字區只有第一段改變，尾段候選第一個是目前的尾段文字；Enter 送出顯示的文字，learn 紀錄 0 筆。另一側：不選回、直接 Enter，learn 紀錄 1 筆。

### Budget
- CE27：[measure] 每鍵處理 p95 ≤ 16 ms（Spec 002 I17 的上限），按鍵序列含 ←、↓、數字鍵選段、改選後打字（`swift run -c release taipo-bench session`，新增序列；M1 Pro；1 分鐘 load ≤ 6，否則標 PENDING）。Stage 2 加入 Tab 後重跑。
- CE28：[measure] 輸入法程序 `phys_footprint` 不因本 spec 增加超過 1 MB（推論建議值；段列表只是幾個字串）。

### Observability
- CE29：具名測試：以示意文字跑 CE4、CE25 後，`takeDiagnostics()` 的內容不含「她」「他」「在」。
- CE30：[manual] Stage 1 安裝後，Owner 在文字編輯與備忘錄打情境 A 並按 ← 四次，確認每次只有目前段的底線變粗，候選窗靠近目前段。
- CE31：[manual] Stage 3 的真機驗證步驟全部通過。

### Test plan（大綱）

Stage 1 擴充以下檔案，並以 `swift run taipo-dev render-test-plan` 把表格渲染進本節的 test-plan 區塊。

Stage 1 實作者的決定（2026-11-30）：CE 的 case row 放在新檔 `Tests/TaipoIMETests/Cases/composition-edit-cases.json`，不放 `session-cases.json`。理由：`session-cases.json` 已渲染進 Spec 002 的 test-plan 區塊；放在同一檔，Spec 002 的表會混入 CE 列，本 spec 的區塊也會混入 I 列。兩個檔案用同一個 `SessionCase` 與同一個執行函式。具名測試放在新檔 `Tests/TaipoIMETests/CompositionEditTests.swift`。

| 檔案 | ID | 內容 |
| --- | --- | --- |
| `Tests/TaipoIMETests/Cases/composition-edit-cases.json` | Stage 1：CE1、CE2、CE4、CE13、CE14、CE19、CE23、CE24、CE32、CE33、CE38、CE42。Stage 2：CE6、CE8、CE40、CE41 | 沿用 `SessionCase`（`keys`、`expectMarked`、`expectCommitted`、`expectLastConsumed`）；新增可選欄位 `expectSegments`（段文字陣列）、`expectCursor`（段索引或 `end`）、`expectLocked`（鎖定段索引）、`expectSelecting`（是否在選字狀態）、`expectLearned`（`[按鍵, 文字]` 陣列） |
| `Tests/TaipoIMETests/CompositionEditTests.swift` | Stage 1：CE3、CE5、CE9、CE10、CE11、CE12、CE15、CE18、CE21、CE22、CE25、CE26、CE29、CE34、CE35、CE36、CE37、CE39、CE43、CE44、CE45。Stage 2：CE7、CE16、CE17、CE20 | `@Test("CE15: …")` 具名測試；`makeSession` 注入 `isLearningEnabled` 與記錄 learn 的假 decoder 包裝；假 decider 沿用 Spec 004 測試的寫法；CE34、CE35 沿用 Spec 040 測試注入 `punctuationStyle` 與 `precedingCharacter` 的寫法 |

每個邊界兩側各一個 case：← 在第一段前後、→ 在結尾前後、Tab 在最後一個前後、Backspace 在鎖定段邊界前後、自動送出 24／25 鍵、只有一個候選與兩個候選。

<!-- test-plan:start Tests/TaipoIMETests/Cases/composition-edit-cases.json -->
| ID | Case | Keys | Expect |
| --- | --- | --- | --- |
| CE1 | sentence-segments | `w8{Space}y94ej/{Space}m06n041j4` | 組字區 = 他在公園三不; 段 = 他在｜公園｜三｜不; 段游標 = 結尾 |
| CE1 | single-word-one-segment | `ji3` | 段 = 我; 段游標 = 結尾 |
| CE1 | learned-one-segment | `g4cl3{Down}{Down}{Enter}g4cl3` | 送出 = `示好`; 段 = 示好 |
| CE1 | down-at-end-follows-candidate | `w8{Space}y94ej/{Space}m06n041j4{Down}{Down}` | 組字區 = 他在公園散步; 段 = 他在｜公園｜散步; 段游標 = 結尾 |
| CE2 | left-1 | `w8{Space}y94ej/{Space}m06n041j4{Left}` | 組字區 = 他在公園三不; 送出 = （無）; 最後一鍵被吃掉; 段游標 = 第 3 段 |
| CE2 | left-3 | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}` | 組字區 = 他在公園三不; 送出 = （無）; 最後一鍵被吃掉; 段游標 = 第 1 段 |
| CE2 | left-4-first-segment | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}` | 組字區 = 他在公園三不; 送出 = （無）; 最後一鍵被吃掉; 段游標 = 第 0 段 |
| CE2 | left-5-stays | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Left}` | 組字區 = 他在公園三不; 送出 = （無）; 最後一鍵被吃掉; 段游標 = 第 0 段 |
| CE2 | right-3-last-segment | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Right}{Right}{Right}` | 組字區 = 他在公園三不; 送出 = （無）; 最後一鍵被吃掉; 段游標 = 第 3 段 |
| CE2 | right-4-end | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Right}{Right}{Right}{Right}` | 組字區 = 他在公園三不; 送出 = （無）; 最後一鍵被吃掉; 段游標 = 結尾 |
| CE2 | right-5-stays-end | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Right}{Right}{Right}{Right}{Right}` | 組字區 = 他在公園三不; 送出 = （無）; 最後一鍵被吃掉; 段游標 = 結尾 |
| CE4 | pick-keeps-composition | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Down}2` | 組字區 = 她在公園三不; 送出 = （無）; 段游標 = 第 0 段; 鎖定段 = 0; 不在選字狀態 |
| CE4 | pick-then-enter | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Down}2{Enter}` | 組字區 = （空）; 送出 = `她在公園三不`; 學習 `w8␣y94`→她在 |
| CE13 | cursor-moves-do-not-learn | `g4cl3{Left}{Down}2{Right}{Esc}g4cl3` | 組字區 = 是好; 送出 = （無）; 不學習 |
| CE13 | enter-learns-control | `g4cl3{Left}{Down}2{Right}{Enter}g4cl3` | 組字區 = 示好; 送出 = `示好`; 學習 `g4cl3`→示好 |
| CE14 | left-right-empty-pass | `{Left}{Right}` | 送出 = （無）; 最後一鍵交給 App |
| CE14 | left-composing-consumed | `ji3{Left}` | 送出 = （無）; 最後一鍵被吃掉 |
| CE19 | backspace-tail-key-keeps-lock | `w8{Space}y94ej/{Space}m06{Left}{Left}{Down}2{Esc}{BS}` | 段游標 = 結尾; 鎖定段 = 0 |
| CE19 | backspace-to-lock-end-keeps-lock | `w8{Space}y94ej/{Space}m06{Left}{Left}{Down}2{Esc}{BS}{BS}{BS}{BS}{BS}{BS}{BS}` | 組字區 = 她在; 段 = 她在; 段游標 = 結尾; 鎖定段 = 0 |
| CE19 | backspace-into-lock-unlocks | `w8{Space}y94ej/{Space}m06{Left}{Left}{Down}2{Esc}{BS}{BS}{BS}{BS}{BS}{BS}{BS}{BS}` | 組字區 = 他y9; 段游標 = 結尾; 沒有鎖定段 |
| CE23 | space-commit-does-not-learn-lock | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Down}2{Esc}{Space}` | 組字區 = （空）; 送出 = `她在公園三不`; 不學習 |
| CE23 | other-key-does-not-learn-lock | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Down}2{@}` | 組字區 = （空）; 送出 = `她在公園三不`; 最後一鍵交給 App; 不學習 |
| CE24 | auto-commit-24-keys-with-lock | `w8{Space}y94{Left}{Down}2ej/{Space}m06n041j4ji3cl` | 組字區 = 她在公園三不我cl; 送出 = （無）; 鎖定段 = 0 |
| CE24 | auto-commit-25-keys-with-lock | `w8{Space}y94{Left}{Down}2ej/{Space}m06n041j4ji3cl3` | 組字區 = 三不我好; 送出 = `她在公園`; 沒有鎖定段; 不學習 |
| CE24 | auto-commit-25-keys-no-lock | `w8{Space}y94ej/{Space}m06n041j4ji3cl3` | 組字區 = 三不我好; 送出 = `他在公園`; 不學習 |
| CE32 | down-then-enter-sends-shown | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Down}{Down}{Enter}` | 送出 = `她在公園三不`; 學習 `w8␣y94`→她在 |
| CE32 | down-up-then-enter | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Down}{Up}{Enter}` | 送出 = `他在公園三不`; 不學習 |
| CE32 | whole-candidate-arrows-walk-characters | `w8{Space}y94ej/{Space}m06n041j4{Down}{Left}{Right}` | 組字區 = 他在公園三不; 送出 = （無）; 段 = 他｜在｜公｜園｜三｜不; 段游標 = 第 5 段; 選字狀態中; 不學習 |
| CE33 | move-after-down-keeps-text | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Down}2{Right}` | 組字區 = 她在公園三不; 送出 = （無）; 段游標 = 第 1 段; 不在選字狀態; 不學習 |
| CE33 | move-after-down-then-enter | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Down}2{Right}{Enter}` | 送出 = `她在公園三不`; 學習 `w8␣y94`→她在 |
| CE38 | type-on-segment-appends | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Down}2ji3` | 組字區 = 她在公園三不我; 段游標 = 結尾; 鎖定段 = 0 |
| CE38 | type-at-end-same | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Down}2{Right}{Right}{Right}{Right}ji3` | 組字區 = 她在公園三不我; 段游標 = 結尾; 鎖定段 = 0 |
| CE38 | space-tone-on-tail-keys | `ki3{Left}{Down}2up{Space}` | 送出 = （無）; 段游標 = 結尾; 鎖定段 = 0 |
| CE42 | end-digit-learns-lock | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Down}2{Right}{Right}{Right}{Right}{Down}1` | 組字區 = （空）; 送出 = `她在公園三不`; 學習 `w8␣y94`→她在 |
| CE42 | other-key-does-not-learn-lock | `w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Down}2{@}` | 送出 = `她在公園三不`; 不學習 |
<!-- test-plan:end -->

### 真機驗證步驟（Stage 3，`[manual]`）

1. Owner 安裝含本 spec 的版本（安裝時機由主 session 與 Owner 決定）。
2. 在文字編輯打 `w8{Space}y94ej/{Space}m06n041j4`。確認組字區顯示整句（實測第一名「他在公園三不」），底線全部一樣。
3. 按 ← 四次。確認每次只有一段的底線變粗，App 裡沒有送出任何字。
4. 按 ↓。確認候選窗只列出第一段的候選，位置靠近第一段，第一段立刻顯示反白的候選。
5. 按 2。確認只有第一段變成「她在」，組字區仍在。
6. 停頓 1 秒。確認「她在」沒有被換回。
7. 按 Enter。確認 App 裡出現「她在公園三不」。
8. 重做步驟 2–3，改按 Tab。確認第一段換成下一個候選，候選窗沒有進入數字選字（按 3 會加到組字區）。
9. 在 Terminal、組字區為空時按 Tab。確認 shell 補全照常。
10. 在 Terminal 組字中按 Tab。確認 Tab 被吃掉、沒有送字（T1 的已知代價）。
11. Spec 040 已 merge 時：重做步驟 2–5，按 Shift+,。確認 App 裡出現「她在公園三不，」。
12. 在備忘錄、Safari textarea、Chrome textarea、Slack、VS Code、Terminal、iTerm2 重做步驟 2–7（Owner 可增減）。每個 App 記錄：clause 是否分開畫、粗底線是否可見、游標位置、候選窗位置。

## Stage 1 結果（2026-11-30）

Apple M1 Pro，Swift 6.3.1，debug build。1 分鐘 load average 約 80–155（同一台機器上有其他工作）。

### Fail-first

stub 版本（`segmentTexts`、`segmentCursor`、`lockedSegments`、`segmentRanges` 都回傳空值，`onLearn` 不被呼叫）下執行 Spec 036 的測試。失敗都是斷言失敗，不是編譯錯誤。輸出見 `fail-first.txt`。
- 具名測試：23 個中 21 個失敗。CE26（靜態檢查：沒有 import AppKit）與 CE29（診斷訊息不含字）在 stub 上通過，因為它們檢查的是「不出現」；兩者都有正向對照。
- case row：34 列中 27 列失敗（stub 之後新增的 CE38 `space-tone-on-tail-keys` 不在其中）。通過的 7 列是與今天相同的行為：CE13 cursor-moves-do-not-learn、CE14 兩列、CE24 auto-commit-25-keys-no-lock、CE2 right-4-end 與 right-5-stays-end、CE32 down-up-then-enter。

### 實作後

- `swift test --filter` Spec 036 的測試：具名測試 24 個（stub 之後新增 CE38 的 Space 測試，CE3 多了反白起點的斷言）與 case row 35 列全部通過。
- `swift test` 全部，commit `f01c3b8`（11:39，load average 約 66）：541 個測試全部通過。較早的兩次全部執行（commit `717fb5d` 之前與之時，load average 約 80–155）各有語音計時測試失敗（`QW32`、兩個 `Z2`），本 PR 沒有改語音；單獨重跑都通過。
- `swift build -c release --product TaipoIMEApp`：成功（commit `f01c3b8`；安裝腳本用 xcodebuild Release，本 PR 沒有執行安裝腳本）。
- `swift run taipo-dev check-traceability`（commit `f01c3b8`）：通過（293 IDs；Spec 036 仍是 pending，不在計數內）。
- `swift run taipo-dev render-test-plan --check`（commit `f01c3b8`）：通過。
- `swift build --product TaipoIMEApp`、`swift build --product TaipoSettingsApp`：成功。
- CE27、CE28：PENDING。`taipo-bench session` 已加入 CE27 的按鍵序列，但 load average 遠高於 6，依 CE27 的條件不量測。

### Mutations

每次只改 `CompositionSession.swift` 一處，執行 Spec 036 的測試與 `sessionCase`。33 個全部被抓到。第一輪有 2 個存活，補測試後抓到（見表）。

| Mutation | Behavior | 抓到的 ID |
| --- | --- | --- |
| ← 不移動段游標 | 2 | CE2、CE3、CE4 等 28 個 ID |
| 段游標停在未完成的 tail 段 | 2（OD9） | CE22 |
| → 在最後一段不回到結尾 | 2 | CE2、CE9、CE13、CE18、CE22、CE36、CE39、CE42 |
| 分隔空白算在下一段的範圍 | 3 | CE36 |
| 段候選第一個不是原文字 | 4 | CE3、CE21 等 20 個 ID |
| 段候選保留 `.literal` | 4 | CE3、CE21 |
| 段上按 ↓ 從第一列開始，不從目前文字開始 | 4 | CE3（第一次存活，補 CE3 的「已是她在時按 ↓」後抓到） |
| `highlight` 在段上進入選字狀態 | 4 | CE43 |
| 段上的數字鍵送出 | 5 | CE4、CE10 等 12 個 ID |
| 段上的點選送出 | 5 | CE44 |
| 尾段的邊界不移動 | 1、5 | CE5、CE10 等 19 個 ID |
| 鎖定改變後，尾段候選第一個不是顯示的文字 | 1 | CE42、CE45 |
| 段游標不在結尾時打字，段游標不回到結尾 | 7 | CE19、CE38 |
| Space 的一聲判斷看整個 buffer 與 buffer 前的語言，不看尾段 | 7 | CE38（第一次存活，補 case row `space-tone-on-tail-keys` 後抓到） |
| Space 的一聲判斷只改用 buffer 前的語言 | 7 | CE38（`spaceToneOnTail`） |
| Space 的一聲判斷只改用整個 buffer 的按鍵 | 7 | CE38（`space-tone-on-tail-keys`：`ki3` 改選後打 `up` 加空白；尾段是 0 編輯的「因」，整個 `ki3up ` 的第一名有 1 個編輯） |
| `promote` 不看鎖定段 | 8 | CE15 |
| `promote` 不看段游標 | 8 | CE18 |
| `deepen` 不看鎖定段 | 8 | CE39 |
| `deepen` 不看段游標 | 8 | CE18 |
| Backspace 刪到鎖定段的鍵仍保持鎖定 | 9 | CE19 |
| 段上的 Esc 直接清空（OD2 B） | 10 | CE11 |
| 選字中的 Esc 不還原文字 | 10 | CE11 |
| Enter 不學習鎖定段 | 11 | CE4、CE5、CE32 等 13 個 ID |
| 學習開關被忽略 | 13 | CE12 |
| `learn failed` 診斷訊息含選的字 | 14 | CE25、CE29 |
| `CompositionSession.swift` import AppKit | 15 | CE26 |
| 其他鍵學習鎖定段 | 12 | CE23、CE42 |
| 失焦學習鎖定段 | 12 | CE23 |
| 英數切換學習鎖定段 | 12 | CE23 |
| 自動送出略過鎖定段 | 12 | CE24 |
| 標點不學習鎖定段 | 16 | CE34 |
| 標點只送尾段候選（Behavior 16 修改前的寫法） | 16 | CE34 |

### 實作者的決定

- 段候選在段游標停到某段時就建立（Behavior 4 的「候選窗」時機），所以按 ← 之後候選窗立刻顯示這一段的候選。數字鍵仍要先按 ↓ 才選字（Spec 014）。
- 英文段之間的分隔空白算在前一段的 UTF-16 範圍，讓每段範圍的起點都是字，`selectionRange` 不會落在空白上。
- 「目前顯示的尾段」候選由 `CompositionSession` 建立，因此 `TaipoCore` 的 `Candidate` 與 `Candidate.Segment` 新增 public init。沒有新增 decoder API。
- `scheduleDecision` 照 Stage 1 範圍不變。CE15 觀察到：鎖定「她在」後，尾段候選「公園三不／公園散步」仍是 ambiguous，decider 在停頓後被呼叫 1 次，答案被 `promote` 丟掉。每次停頓最多 1 次，與沒有鎖定時相同（F10），但這 1 次是白做的。Stage 2 讓 decision model 只作用在尾段時，這次呼叫才有用。
- 測試用的 learn 紀錄是 `CompositionSession` 的 internal 屬性 `onLearn`，只在測試設定。

## Open Decisions（Owner 2026-11-30 已決定：全照建議）

已決定（2026-11-26，經主 session 轉述）：OD-A 保留組字；OD-B 鎖定改選的段；只在 Enter 學習；←／→ 段游標與 ↓ 段候選；Tab = T1（T2、T3 延後，T4 不採用）。

已決定（Owner 2026-11-30：全照建議，試用後再調；經主 session 轉述）：OD1 A、OD2 C、OD3 A、OD4 A、OD5 A、OD6 A、OD7 A、OD8 A、OD9 A、OD10 A、OD11 A、OD12 A、OD13 A。下列各 OD 保留選項與例子，供試用後調整時參考。Behavior 中「OD-n 建議」的文字就是已採用的選項。

Behavior 16 的實作：Spec 040（PR #45）尚未 merge 到 `origin/main`，但 Stage 1 PR 以 PR #45 的 branch 為基礎，而且比 PR #45 晚 merge。所以 Stage 1 PR 實作 Behavior 16，並修改 `punctuate`（Behavior 16 第 1 點「後 merge 的那一個負責」）。

下列例子寫於 E1-1 之前，以推論的「他在公園散步」（3 段）描述；實測第一名是「他在公園三不」（4 段，見 Example），操作相同，只是到第一段要多按一次 ←。下列例子都從情境 A 開始：打完 `w8{Space}y94ej/{Space}m06n041j4`，組字區「他在公園散步」。「改選後」指再按 `{Left}{Left}{Left}{Down}2`，讓第一段成為鎖定段「她在」，段游標停在第一段。

1. **OD1 — 段游標在某段時的 Backspace**（擋 Stage 1）：
   - 選項 A（建議）：刪 buffer 最後一鍵，段游標回到結尾。理由：與 Spec 002 Behavior 6 相同，可預測。例子：改選後按 Backspace → buffer 變成 `w8 y94ej/ m06n041j`，「她在」仍鎖定，尾段重算（散步的最後一鍵沒了），段游標在結尾。
   - 選項 B：刪目前段的最後一鍵，重算該段與之後的段。例子：改選後按 Backspace → buffer 變成 `w8 y9ej/ m06n041j4`，「她在」不再鎖定，分段可能整個改變。代價：要在 buffer 中間刪鍵。
   - 選項 C：刪掉整個目前段（按鍵與文字）。例子：改選後按 Backspace → buffer 變成 `ej/ m06n041j4`，組字區「公園散步」。代價：一次刪很多鍵，誤按代價高。
2. **OD2 — Esc**（擋 Stage 1）：
   - 選項 A：每一處都分層退出。先結束選字狀態，再把段游標移回結尾，最後才清空。例子：`ji3{Down}{Esc}` → 組字區回到「我」並保留（今天會清空）。代價：Spec 002 Behavior 5 與 I21 都要改。
   - 選項 B：維持 Spec 002 Behavior 5，任何時候 Esc 都清空。例子：改選後按 Esc → 整句清空，「她在」的改選也沒了。
   - 選項 C（建議）：只有段游標在某段時分層退出；段游標在結尾時照今天清空。例子：`{Left}{Left}{Left}{Down}{Esc}` → 第一段回到「他在」，段游標仍在第一段；再按 Esc → 段游標回到結尾；再按 Esc → 清空。`ji3{Down}{Esc}` → 清空（同今天）。理由：只有新的狀態有新的意義；Spec 002 I21 不必改。
3. **OD3 — OD-A 是否也套用在結尾的數字鍵與點選**（擋 Stage 1）：
   - 選項 A（建議）：只套用在段候選。段游標在結尾時，數字鍵與點選照 Spec 014 直接送出。例子：`ji3{Down}2` → 送出「婐」（同今天）。理由：最常見的操作（選一次就送出）不多按 Enter。
   - 選項 B：全部套用。例子：`ji3{Down}2` → 組字區顯示「婐」，再按 Enter 才送出。代價：改變 Spec 014 的行為，常見操作多一次按鍵。
4. **OD4 — 哪些送出會學習鎖定段**（擋 Stage 1）。Owner 說「只在 Enter 學習」（2026-11-26）；之後 Spec 040 Behavior 3 與 Spec 014 Behavior 2 都寫「學習規則同 Enter」（F17）。
   - 選項 A（建議）：Enter、標點（Spec 040）、結尾的數字鍵與點選（Spec 014）學習鎖定段。Space 送出、其他鍵、失焦、語音開始、英數切換、自動送出不學習鎖定段。例子：改選後按 Shift+, → 送出「她在公園散步，」，學 `("w8 y94", "她在")`；改選後按 `@` → 送出「她在公園散步」，App 收到 `@`，不學習。理由：把「Enter」讀成「Enter 以及寫明『學習規則同 Enter』的送出」；失焦與語音開始不是使用者確認。
   - 選項 B：只有 Enter 學習鎖定段。例子：改選後按 Shift+, → 送出「她在公園散步，」，不學習。代價：要修訂 Spec 040 Behavior 3 與 Spec 014 Behavior 2；使用者以標點結束句子時，改選學不到。
   - 選項 C：所有使用者按下的送出（Enter、標點、數字鍵、點選、Space、其他鍵）都學習鎖定段；失焦、語音開始、英數切換、自動送出不學習。例子：改選後按 `@` → 也學 `("w8 y94", "她在")`。代價：Tab 之外的「其他鍵」常是使用者要切換欄位，不一定是確認。
5. **OD5 — 學習的粒度**（擋 Stage 1；Evidence 4）：
   - 選項 A（建議，原 L1）：每個鎖定段呼叫 `learn(input: 段的按鍵, chosen: 段的文字)`。不新增格式。例子：情境 A 送出後，單獨打 `w8{Space}y94` → 第一名「她在」；再打整句 `w8{Space}y94ej/{Space}m06n041j4` → 仍是「他在公園散步」。
   - 選項 B（原 L2）：A 再加 `learn(input: 整個 buffer, chosen: 整句)`。例子：再打完全相同的整句 → 「她在公園散步」；打其他含 `w8{Space}y94` 的句子 → 仍是「他在」。代價：`newUserWord` 會把整句加成使用者詞，使用者詞表變大。
   - 選項 C（原 L3）：把段改選當成 Spec 035 Behavior 6 觸發 (a) 的訊號（A = 原文字加相鄰字，B = 改選後的文字），建立有前後文的條目。例子：之後在句中打 `w8{Space}y94`，依前後文換成「她在」。代價：依賴 Spec 035 的接受與實作；建議 Spec 035 Stage 1 之後另開修訂。
   - 與 PR #44 的關係：A 和 B 都寫進 `user.choices`，所以有 PR #44 量到的同一個限制（中文詞 0/6 轉移到句中）。本 spec 只決定「何時學」與「以哪些按鍵學」。讓學到的詞在句子裡用得上，要改 `Decoder` 套用學習的規則（PR #44「前 5 項修正」第 3 項），另開 spec。A 在每次 Enter 留下「段的按鍵、段的文字」，正好是那份 spec 需要的輸入；那份 spec 只改 `Decoder.learn` 與 `Decoder.decode` 的內部，本 spec 不必再改。
6. **OD6 — 段的顯示與候選窗**（不擋 Stage 1；Stage 1 先用 A，CE30 之後定案）：
   - 選項 A（建議）：目前段粗底線，`selectionRange` 在目前段起點，候選窗交給 IMK 定位。例子：段游標在「公園」時，「公園」是粗底線，其他是細底線。
   - 選項 B：App 畫不出粗底線時，目前段改用背景色（`.backgroundColor`）。例子：「公園」有底色。代價：部分 App 可能忽略。
   - 選項 C：候選窗第一列前加目前段的注音提示。例子：段游標在「公園」時，候選窗第一列是「ㄍㄨㄥ ㄩㄢˊ」。代價：佔一列，Spec 014 的 1–9 編號要調整。
7. **OD7 — 段游標不在結尾時打字**（擋 Stage 1）：
   - 選項 A（建議）：加在 buffer 結尾，段游標回到結尾。例子：段游標在「他在」時打 `ji3` → buffer `w8 y94ej/ m06n041j4ji3`，組字區「他在公園散步我」（推論）。
   - 選項 B：插在目前段之後。例子：同樣按鍵 → buffer `w8 y94ji3ej/ m06n041j4`，組字區「他在我公園散步」（推論）。代價：需要中間插鍵與重算分段（S3 的一部分）。
8. **OD8 — 含鎖定段時的 Spec 005 自動送出**（擋 Stage 1）：
   - 選項 A（建議）：照 Spec 005 以整個 buffer 的按鍵數判斷（24／12 鍵）。前段取自段列表，含鎖定段也照樣送出；送出的鎖定段不學習（OD4）。例子：改選後繼續打字，buffer 到第 25 鍵時，「她在公園」等前段自動送出，learn 紀錄 0 筆。理由：規則與今天相同；不會出現超過 32 鍵只剩原始按鍵的情況。
   - 選項 B：前段含鎖定段時不自動送出，等使用者送出。例子：改選後繼續打到 30 鍵，組字區仍保留「她在」。代價：尾段超過 32 鍵（`Decoder.maxKeys`）時只剩 `.literal`。
   - 選項 C：同 A，但送出的鎖定段也學習。例子：第 25 鍵時自動送出，並學 `("w8 y94", "她在")`。代價：違反 Owner「只在 Enter 學習」的字面意義。
9. **OD9 — 段游標能否停在 `isTail` 段**（擋 Stage 1）：
   - 選項 A（建議）：不能。例子：`5k4ek7j`（組字區「這個j」）按 ← → 段游標停在「這個」。理由：未完成的音節沒有完整候選；使用者繼續打字即可。
   - 選項 B：可以。例子：同樣按 ← → 段游標停在「j」，↓ 列出以 ㄨ 開頭的讀音候選。代價：段候選要處理未完成音節。
10. **OD10 — Shift+Tab**（不擋 Stage 1；Stage 2）：
    - 選項 A（建議）：上一個候選，循環，與 Tab 對稱。例子：段游標在「他在」，Tab → 「她在」，Shift+Tab → 「他在」。
    - 選項 B：照 Spec 002 Behavior 9，先送出再交給 App。例子：段游標在「他在」，Tab → 「她在」，Shift+Tab → 送出「她在公園散步」，App 收到 Shift+Tab。
11. **OD11 — 與 Spec 035 的互動**（不擋 Stage 1）：語音開始時的送出照 Behavior 12（`commitComposition`），學習依 OD4。
    - 選項 A（建議）：Spec 035 接受後，另開修訂，把 Behavior 6 觸發 (a) 的「第一候選」改成「每個鎖定段的原文字」。在那之前，段改選不建立 Spec 035 條目。例子：改選後按 Enter → 只寫 `user.choices["w8 y94"]`，沒有 Spec 035 條目。
    - 選項 B：在本 spec 的 Stage 1 PR 一併修訂 Spec 035。例子：改選後按 Enter → 另建 Spec 035 條目（A = 「他在」加前一個字，B = 「她在」）。代價：Spec 035 還是 Draft，修訂的對象可能再變。
    - Spec 035 的送字紀錄只記語音送字；本 spec 的 Enter 送出是鍵盤送字，不建立送字紀錄（兩個選項都相同）。
12. **OD12 — Problem 文字**（擋 spec 接受）：
    - 選項 A（建議）：接受「Intent」中的 Problem 文字。例子：情境 A 就是這段文字描述的操作。
    - 選項 B：Owner 修改文字後，起草者依新文字檢查 Behavior。
13. **OD13 — 段游標不在結尾時按標點（Spec 040）**（Spec 040 已 merge 時擋 Stage 1）：
    - 選項 A（建議）：段游標的位置與選字狀態都不影響；送出顯示的文字，再接標點。例子：改選後（段游標在第一段）按 Shift+, → 一次送出「她在公園散步，」。理由：與 Enter 相同；與 Spec 040 Behavior 3 的「一次送出」相同。
    - 選項 B：段游標不在結尾時，第一次按標點只把段游標移回結尾，不送出；第二次才送出。例子：改選後按 Shift+, → 組字區不變，段游標回到結尾；再按 Shift+, → 送出「她在公園散步，」。代價：多按一次，和 Spec 040 Behavior 3 不同。
    - 不列「把標點插在段游標的位置」：那需要在 buffer 中間插入（Non-goals）。

## Non-goals

- 改變段的邊界（拆段、合段）。
- 在 buffer 中間插入或刪除按鍵（OD1 選項 B、OD7 選項 B、在段游標位置插入標點）。
- 逐字游標（S3）。
- 滑鼠點組字區定位（S4）。
- 補全建議（T2）與 decision model 自動更正整個組字區（T3）。
- 重排尾段之前、沒有鎖定的段（S2）。
- 新的學習資料格式（OD5 選項 C 屬於 Spec 035）。
- 讓學到的選擇在句子裡用得上（改 `Decoder` 套用 `user.choices` 的規則；PR #44 的問題，另開 spec）。
- 參考或引用任何第三方輸入法的原始碼。
- 整理本 spec 時建置、測試、安裝或下載任何東西。
