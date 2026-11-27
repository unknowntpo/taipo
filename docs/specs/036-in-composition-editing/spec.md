# Spec 036：組字區逐字改選（in-composition editing）

Status: Draft（2026-11-26，設計 sub-agent 起草；Owner 已給 OD-A、OD-B、學習時機、←／→ 段游標與 Tab（T1）的決定，其餘待審）
Date: 2026-11-26
Traceability: pending（Acceptance ID 前綴為 `CE`；`E` 已被其他 spec 使用。Stage 1 建立 case file 與測試後才改為強制檢查）
Builds on: Spec 001（解碼、`Candidate.Segment`）、Spec 002（輸入法殼；Behavior 5、6、8、9、14 與 I30）、Spec 004（decision model、`DecisionCoordinator`）、Spec 005（長輸入自動送出）、Spec 006（`deepen`）、Spec 008（「記住我的選擇」開關）、Spec 010（清除學習紀錄）、Spec 014（數字鍵選字）、Spec 017（英文數字鍵選字）、Spec 034（`SharedHelperDecider`、`DecisionSourceSwitch`）、Spec 035（鍵盤修正是學習訊號）
前提：Spec 002 Behavior 14 與 I30（組字中 ←／→ 被吃掉、不送出、不學習）是並行修正，起草時只在 working tree，尚未 commit。本 spec 在它之上定義 ←／→ 的新意義。

## 名詞

- **組字區**：輸入法以 `setMarkedText` 顯示、尚未送出的文字（marked text）。
- **buffer**：組字區背後的按鍵序列（`CompositionSession.buffer`），以 UTF-8 位置計算。
- **段**：組字區中的一個詞。來源是選中候選的 `Candidate.Segment`，每段有文字、語言、`isTail` 與按鍵終點 `end`（Decoder.swift 11–16 行）。段的按鍵範圍是「前一段的 `end`」到「本段的 `end`」。
- **段列表**：組字區目前的所有段，依序排列。
- **段游標**：指出「目前段」的位置。值是某一段，或「結尾」。
- **目前段**：段游標所在的段。段游標在結尾時，沒有目前段。
- **段候選**：目前段按鍵範圍的候選清單。
- **改選**：使用者讓一段顯示和原本不同的文字（↓／↑、Tab、數字鍵、點選）。
- **原文字**：一段在第一次被改選之前的文字。
- **鎖定段**：文字不等於原文字的段。只有使用者能改它。
- **尾段**：最後一個鎖定段之後的所有段，加上之後新打的按鍵。沒有鎖定段時，尾段就是整個 buffer。
- **送出**：把組字區的文字以 `insertText` 交給 App，清空組字區。
- **整段候選**：沒有鎖定段、段游標在結尾時的候選清單，也就是今天的 `CompositionSession.candidates`。

## Intent

使用者打一句注音，組字區顯示「他在公園散步」，但要的是「她在公園散步」。今天他只能整句刪掉重打，或在整段候選裡找剛好有「她在公園散步」的那一列。Spec 036 讓他按 ← 移到「他在」這一段，按 ↓ 或 Tab 換成「她在」，其他段不動，按 Enter 才整句送出。Taipo 在送出時記下這次改選。

可觀察結果：
- 組字中按 ←／→，目前段的底線和其他段不同；不送出、不學習。
- 在目前段按 ↓，候選窗只列出這一段按鍵範圍的候選；選了只換這一段，組字區保留。
- 在目前段按 Tab，這一段換成下一個候選，不開啟選字狀態。
- 使用者改選過的段，之後打字、`deepen` 與 decision model 都不會改它。
- Enter 送出整個組字區。只有這時才學習改選。
- buffer 為空時，←／→、Tab 照舊交給 App（終端機、表單不受影響）。

### Problem（起草文字，待 Owner 接受）

「組字中我發現其中一個詞錯了，我要能只改那個詞、不必整句重打；Taipo 不能在我改完之後又把它改回去，也不能在我只是移動游標或看候選時就學習。」

## Evidence

每一項只在這裡寫一次完整條件；後文以「Evidence n」引用。

1. **今天的候選是整段的（讀程式碼，HEAD `57bb4ae`，2026-11-26）**。
   - `CompositionSession.refresh` 每次按鍵都以 `decoder.decode(buffer, …)` 重算整個 buffer 的 `candidates`，並把 `selectedIndex` 設為 0。
   - `markedText` 是 `candidates[selectedIndex]` 的整段文字。
   - Enter、數字鍵（Spec 014）、點選（`select`）都呼叫 `commitSelected`，送出整段並清空。
   - `highlight` 只改 `selectedIndex`，不送出。`candidateSelectionChanged` 在候選窗反白改變時呼叫它。
   - Spec 002 Behavior 9：Tab 與其他鍵在 buffer 非空時先送出，再交給 App（`case .char, .other` 回傳 `consumed: false` 與送出文字）。
   - `TaipoIMEApp.key(for:)` 只對應 Space、Enter、Esc、Backspace、↑、↓；Tab（keyCode 48）與 Shift+Tab 都是 `.other`。←、→ 在 working tree 的 Spec 002 I30 修正中加入。
2. **段的資料已經存在（讀程式碼，同上）**。
   - 中文句子候選由詞庫詞串成，`segments` 每個詞一段，`end` 是該詞在 buffer 的按鍵終點（`zhCandidates` 的 `sentences`）。
   - 單一詞候選只有一段，範圍是整個 buffer。
   - `.learned`（`user.choices` 命中）與 `.literal` 候選沒有 `segments`。英文候選是否有 `segments` 未查證（假設：沒有）。
   - 中英混合（`.mixed`）與未完成（`.partial`）候選可能以 `isTail == true` 的段結尾。
   - Spec 005 的 `autoCommit` 已經以 `segments` 的 `end` 切 buffer，送出前段。
3. **組字區今天只有一個 clause（讀程式碼，`updateMarkedText`）**。整段文字只有一組屬性：`.underlineStyle: single`、`.markedClauseSegment: 0`；`selectionRange` 在文字結尾。各 App 如何畫多個 clause、粗底線與游標位置，沒有量測（假設：Cocoa 文字元件依 clause 分開畫底線）。
4. **以段學習的效果有限（讀程式碼，推論）**。
   - `Decoder.learn(input:chosen:)` 寫 `user.choices[input] = chosen`；`decode` 只在 buffer **整個等於** `input` 時才用它。
   - `newUserWord` 在選的字已是詞庫詞時回傳 nil，不新增使用者詞。
   - 所以 `learn(input: 段的按鍵, chosen: 段的文字)` 只在下次單獨打這一段按鍵時生效；下次打整句時不影響（「她在」是詞庫詞，見 Evidence 5）。
5. **詞庫資料（實測，`Sources/TaipoCore/Resources/zh.tsv` blob `300e12d582c3296bac2f5428a6db3602f6f2a6ef`；awk 精確比對；2026-11-26T01:49:59Z；1 分鐘 load average 128.86，計數與負載無關；1 輪）**。
   - `w8 `（ㄊㄚ）：他 77,053、她 16,974、它 13,210、牠 1,895、塌 169。
   - `y94`（ㄗㄞˋ）：在 149,249、再 18,287、載 2,351。
   - `w8 y94`：他在 569、她在 139。
   - `ej/ m06`（ㄍㄨㄥ ㄩㄢˊ）：公園 2,427、公元 137。
   - `n041j4`（ㄙㄢˋ ㄅㄨˋ）：散步 170、散布 109、散佈 97。
   - `w8 y94ej/ m06`、`ej/ m06n041j4`、`w8 y94ej/ m06n041j4` 都不是詞庫詞，所以整句一定是多段的句子候選（推論）。
6. **decision model 與 `deepen` 換的是整段候選（讀程式碼）**。
   - `DecisionCoordinator.schedule` 在停頓 150 ms 後、`DecisionPolicy.isAmbiguous(candidates)` 為真時呼叫 decider；結果經 `CompositionSession.promote(_:ifBuffer:)` 把一個整段候選移到第一名。
   - `promote` 與 `deepen` 只檢查 `!isSelecting` 與 buffer 是否相同。有鎖定段後，這兩個檢查不足以保護鎖定段。
   - decider 的前後文是 `textBeforeCursor`：游標前最多 20 個 UTF-16 單位。
7. **Owner 回報的 bug（2026-11-26，記於 Spec 002 Behavior 14）**。組字中按 ←／→ 會整段送出，底線消失、無法回頭改字；↓ 選了非第一名再按 ←，還會學習。Spec 002 I30 修正前一半（吃掉 ←／→）；Spec 036 讓 ←／→ 有用途，並保持「游標移動不學習」。
8. **每鍵延遲的餘裕（實測，引用 Spec 002 I17）**。每次按鍵處理（含解碼）p95 1.91 ms，n=1740（2026-10-17，`swift run -c release taipo-bench session`）；上限 16 ms。

## Example

詞庫數字是 Evidence 5 的實測值。整句的分段與段候選的排序是推論：起草時不能執行 decoder（另一個 agent 正在建置），Stage 0 以 `swift run taipo-dev explain` 擷取實際值後更新本節。句子是示意，不是使用者語料。

按鍵：`w8{Space}y94ej/{Space}m06n041j4`，buffer 是 `w8 y94ej/ m06n041j4`（19 個按鍵）。推論的分段：「他在」（0–6）｜「公園」（6–13）｜「散步」（13–19）。另一種可能是「他｜在｜公園｜散步」；兩者都讓下面的操作成立，只是段數不同。

### 情境 A：改一段再送出

| 步驟 | 按鍵 | 段游標 | 組字區（〔〕是目前段） | 學習 |
| --- | --- | --- | --- | --- |
| 1 | 打完上面的按鍵 | 結尾 | 他在公園散步 | — |
| 2 | ← | 散步 | 他在公園〔散步〕 | 無 |
| 3 | ← | 公園 | 他在〔公園〕散步 | 無 |
| 4 | ← | 他在 | 〔他在〕公園散步 | 無 |
| 5 | ← | 他在（第一段，不再移動） | 〔他在〕公園散步 | 無 |
| 6 | ↓ | 他在；候選窗列出 `w8 y94` 的段候選：他在、她在、…（推論） | 〔她在〕公園散步 | 無（只是反白） |
| 7 | 1（數字鍵；選字狀態中） | 他在 | 〔他在〕公園散步 | 無 |
| 8 | ↓ 再 2 | 他在；「她在」成為鎖定段，選字狀態結束 | 〔她在〕公園散步 | 無 |
| 9 | Enter | — | 送出「她在公園散步」 | `learn(input: "w8 y94", chosen: "她在")`（Spec 008 開啟時） |

步驟 7：選回原文字「他在」，這一段不是鎖定段。

### 情境 B：用 Tab 改（T1，Owner 決定）

| 步驟 | 按鍵 | 組字區 | 說明 |
| --- | --- | --- | --- |
| 1 | 打完按鍵、← ← ← | 〔他在〕公園散步 | 同情境 A 步驟 4 |
| 2 | Tab | 〔她在〕公園散步 | 段候選第 2 個；不進入選字狀態 |
| 3 | 3 | — | 數字鍵仍是注音鍵（ˇ），加到 buffer 結尾；段游標回到結尾（Behavior 7） |

### 情境 C：鎖定段不被改回（OD-B）

| 狀態 | 事件 | 結果 |
| --- | --- | --- |
| 「她在」是鎖定段，段游標在結尾 | 再打 `ji3`（ㄨㄛˇ） | 只重算尾段 `ej/ m06n041j4ji3`；「她在」不變 |
| 同上 | 停頓 150 ms，decision model 想換成以「他在」開頭的候選 | decision model 只能重排尾段的候選；「她在」不變 |
| 同上 | 停頓後 `deepen` 找到不同的整段候選 | `deepen` 只對尾段執行；「她在」不變 |
| 沒有鎖定段 | 同樣的事件 | 和今天相同（整段候選） |

### 情境 D：buffer 為空

| 按鍵 | 結果 |
| --- | --- |
| Tab（終端機） | 交給 App（shell 補全照常） |
| ←、→ | 交給 App（游標照常移動） |

## Force Analysis

Context：Spec 002 的組字狀態機、Spec 004／034 的 decision model、Spec 008 的學習、Spec 035 的鍵盤修正訊號。

F1–F6 是 Owner 的決定（2026-11-26，經主 session 轉述）。標「補充」的列是本 spec 加的，附證據或標假設。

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

衝突：
- F2 對 Spec 014：今天數字鍵與點選直接送出整段。若 OD-A 也套用在整段候選，常見情況（只選一次就送出）多按一次 Enter。處理：OD3。
- F6 對 F7：組字中按 Tab，今天是「送出再把 Tab 交給 App」（Spec 002 Behavior 9）。T1 之後 Tab 被吃掉；在終端機要先 Enter 再 Tab。buffer 為空時不受影響。處理：接受這個代價（Owner 決定 T1），寫進 Spec 002 Behavior 9 的修訂。
- F3 對 Evidence 6：`promote` 與 `deepen` 換整段候選，會蓋掉鎖定段。處理：兩者只作用在尾段（Behavior 8）。
- F4 對 Spec 002 Behavior 8：今天 Space、數字鍵、點選、其他鍵、失焦的送出都會學習非第一名。處理：段改選只在 Enter 學習（Owner）；整段候選的學習維持 Spec 002 Behavior 8；其他路徑見 OD4。
- F4 對 F14：Enter 時學到的段，下次打整句不一定用上。處理：OD5，與 Spec 035 的有前後文條目連結。
- F5 對 Spec 005：buffer 超過 24 鍵會自動送出前段，使用者可能來不及回頭改。處理：OD8。

### Solution Space

| 方案 | 說明 | 滿足 | 取捨／變差 | 判定 |
| --- | --- | --- | --- | --- |
| S0 空設計 | 只有 Spec 002 I30（吃掉 ←／→）。改錯就 Backspace 重打，或在整段候選找。 | F4、F7–F13 | F1、F5 不滿足 | 否決 |
| **S1 段游標＋鎖定段＋只重算尾段（建議）** | 段來自選中候選的 `segments`；改選的段鎖定；之後的解碼、`deepen`、decision model 只作用在尾段。全部在 `CompositionSession`。 | F1–F13、F15、F16 | 尾段之前、沒有鎖定的段不再重排（比 OD-B 允許的更保守）；學習效果有限（F14） | **採用** |
| S2 有限制的整段重解 | decoder 新增「某些按鍵範圍固定為某字」的限制，每次重解整個 buffer，所有沒鎖定的段都可重排。 | F1–F5，重排範圍較大 | 要改 `TaipoCore` 的 DP；每鍵成本上升（F9）；行為較難預測（F8） | 延後：S1 上線後若「前段沒被重排」造成錯字再開 spec |
| S3 逐字游標 | 游標以「字」而不是「詞」為單位，可在字之間插入或刪除按鍵（新酷音式的行為，一般知識）。 | F1 | 需要按鍵與字的對應、插入時重算分段；範圍大很多 | 延後（Non-goals） |
| S4 滑鼠點組字區定位 | 點哪個字，段游標就到哪。 | F1 | 輸入法看不到滑鼠事件（Spec 035 Evidence 2） | 否決 |

Pattern：「使用者的選擇是硬限制」。使用者改過的地方，系統只讀不寫；自動化只處理使用者還沒碰過的部分。

### Tab 的方案（Owner 已決定 T1）

Owner 問：「有辦法 Tab 來自動更正補全嗎？」以下是分析與決定。

| 方案 | 說明 | 衝突與成本 | 判定 |
| --- | --- | --- | --- |
| **T1** | Tab = 目前段的下一個候選（段游標在結尾時是整段候選或尾段的下一個）。一次按鍵完成一次鍵盤修正，不開啟選字狀態。 | 組字中的 Tab 不再交給 App（F6 對 F7 衝突，見上）。不需新模型、不增記憶體，延遲同 ↓。只在使用者按下時才換字，符合 F8。 | **Owner 接受（2026-11-26，經主 session 轉述）** |
| T2 | Tab = 接受後續字詞的補全建議。建議以淡色字顯示在組字區後面，只來自詞庫與使用者詞，只在有把握時顯示。 | 要定義「有把握」與顯示樣式；淡色字在不同 App 的畫法未量測（F15）；每鍵多一次前綴查詢（F9）；建議出現與消失會讓組字區閃動。 | 延後：另開 spec |
| T3 | Tab = 請 decision model 自動更正整個組字區。 | 每次按 Tab 等一次 decider（Spec 034 `score` 來回 p95 約 113 ms，冷啟動另計；Spec 035 Evidence 4）；選字設定沒有開啟模型時無作用；模型可能改掉使用者已接受的段，違反 F3、F8。 | 延後：S1 上線、有改選紀錄後再評估 |
| T4 | Tab 維持 Spec 002 Behavior 9（送出再交給 App）。 | 沒有新功能；F6 不滿足。 | 不採用 |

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
3. **簡化**
   - 段直接取自選中候選的 `segments`，不新增分段演算法。
   - 段候選直接用 `decoder.decode(段的按鍵, previousLanguage: 前一段的語言)`，不新增 decoder API。
   - 鎖定的定義只看「文字是否等於原文字」，不另存旗標。
   - 學習沿用 `Decoder.learn(input:chosen:)`，不新增資料格式。
4. **縮短驗證週期**：全部規則在 `CompositionSession`，以 `session-cases.json` 跑 `swift test`。只有底線、游標與候選窗位置要真機看（`[manual]`）。
5. **自動化**：`taipo-bench session` 加入含 ←／↓／Tab 的按鍵序列，量每鍵延遲。

## Behavior

起草時的預設值標「OD-n 建議」；Owner 決定後更新。

1. **段列表**（F5；Evidence 2）：
   - 沒有鎖定段時，段列表是選中候選的 `segments`。候選沒有 `segments`（`.learned`、`.literal`、英文）時，段列表只有一段：範圍是整個 buffer，文字是候選文字。
   - `isTail == true` 的段（未完成的音節）留在段列表中顯示，但段游標不停在它上面（OD9 建議）。
   - 有鎖定段時，段列表是：鎖定段與尾段之前的段保持原樣，加上尾段選中候選的 `segments`。
2. **段游標與 ←／→**（F4、F5；取代 Spec 002 Behavior 14 中「組字區內的游標移動不在本 spec 範圍」）：
   - buffer 非空時，←／→（無 ⌘／⌃／⌥）被吃掉，不送出、不學習。
   - 每次 buffer 改變後，段游標回到結尾。
   - ←：結尾 → 最後一個可停的段；某段 → 前一個可停的段；已在第一段時不動。
   - →：某段 → 下一個可停的段；最後一個可停的段 → 結尾；已在結尾時不動。
   - 移動段游標時，結束選字狀態（`isSelecting = false`），段的文字不變。
   - 只有一個可停的段時，← 從結尾移到這一段，→ 回到結尾。
   - buffer 為空時，←／→ 交給 App（Spec 002 I30 不變）。
3. **顯示**（F5、F15）：
   - `setMarkedText` 的每一段有自己的 `.markedClauseSegment` 值（0、1、2…）。
   - 目前段用 `.underlineStyle: thick`，其他段用 `single`。段游標在結尾時全部 `single`（與今天相同）。
   - `selectionRange` 的位置：段游標在某段時是該段的起點（UTF-16）；在結尾時是文字結尾（與今天相同）。目的是讓候選窗靠近目前段（推論，Stage 0 量測）。
4. **段候選與 ↓／↑**（F5、F11）：
   - 段游標在結尾、沒有鎖定段：↓／↑ 與今天相同（整段候選，Spec 002 Behavior 7、Spec 014）。
   - 段游標在結尾、有鎖定段：↓／↑ 移動尾段的候選；選中的候選只換尾段。
   - 段游標在某段：段候選是「該段目前的文字」加上 `decoder.decode(該段的按鍵, previousLanguage: 前一段的語言)` 的候選，去掉重複，去掉 `.literal` 與 `.partial`。第一個一定是目前的文字。
   - ↓／↑ 在段候選中移動反白（不循環，與 Spec 002 Behavior 7 相同），並進入選字狀態。反白的候選立刻顯示在該段（預覽），其他段不變。
   - 候選窗顯示段候選；數字鍵 1–9 依 Spec 014 選那一頁的列。
5. **改選與鎖定**（F2、F3；OD3）：
   - 在某段以數字鍵或點選選一個段候選：該段換成這個文字，結束選字狀態，段游標停在該段，**不送出**。
   - 在結尾以數字鍵或點選選整段候選：照 Spec 014 送出（OD3 建議，待 Owner 決定）。
   - 一段的文字不等於原文字時，它是鎖定段。選回原文字時，它不再是鎖定段。
   - 原文字在該段第一次被改選時記下；buffer 改變使該段的按鍵改變時（Behavior 9），原文字與鎖定一起丟掉。
6. **Tab（T1，Owner 決定）**（F6、F7、F11）：
   - buffer 非空時，Tab（keyCode 48，無 ⌘／⌃／⌥／Shift）被吃掉：段游標在某段時，該段換成段候選的下一個；在結尾時，換成整段候選（或尾段候選）的下一個。
   - 最後一個之後回到第一個（循環），所以連按 Tab 可以回到原文字。
   - Tab 不進入選字狀態：之後的數字鍵仍是注音鍵（Spec 014 不受影響）。
   - 候選窗跟著反白（與 ↓ 相同的視窗），但不改變選字狀態。
   - 只有一個候選時，Tab 被吃掉，什麼都不變。
   - Shift+Tab：上一個候選，循環（OD10 建議）。
   - buffer 為空時，Tab 與 Shift+Tab 交給 App。
   - Tab 造成的改選和 ↓ 一樣：在段上會鎖定，在 Enter 時學習（Behavior 11）。
7. **段游標不在結尾時打字**（F2；OD7）：
   - 注音鍵、英文鍵、Space（當一聲）一律加在 buffer 結尾，段游標回到結尾。鎖定段不變。
8. **尾段、`deepen` 與 decision model**（F3、F8、F10）：
   - buffer 改變時，只重算尾段：`decoder.decode(尾段的按鍵, previousLanguage: 最後一個鎖定段的語言)`。沒有鎖定段時與今天相同（整個 buffer）。
   - `deepen` 只對尾段執行。
   - `DecisionCoordinator` 只對尾段的候選做決定；前後文是 `textBeforeCursor` 加上尾段之前所有段的文字。
   - `promote` 只在「尾段的按鍵」與「鎖定段的內容」都和排程時相同時才生效。
   - 段游標不在結尾、或在選字狀態時，不執行 `deepen` 與 `promote`（與今天的 `!isSelecting` 相同）。
   - 尾段之前、沒有鎖定的段不重算（S1 比 OD-B 允許的更保守）。
9. **Backspace**（Spec 002 Behavior 6；OD1）：
   - buffer 非空時刪掉 buffer 最後一個按鍵（與今天相同），段游標回到結尾（OD1 建議）。
   - 被刪的按鍵屬於某個鎖定段時，該段不再鎖定，併入尾段重算。
   - buffer 為空時交給 App。
10. **Esc**（Spec 002 Behavior 5；OD2）：
    - 選字狀態中：結束選字狀態，反白中的預覽回到進入選字狀態前的文字，組字區保留（OD2 建議）。
    - 段游標在某段、不在選字狀態：段游標回到結尾，組字區保留（OD2 建議）。
    - 段游標在結尾、不在選字狀態：清空組字區，不送出（與今天相同）。
    - buffer 為空時交給 App。
11. **Enter 送出與學習**（F2、F4、F12）：
    - buffer 非空時，Enter 送出段列表的文字（依 `Candidate.Segment.join` 的規則接起來），清空組字區。
    - Spec 008 開關開啟時，每個鎖定段呼叫一次 `Decoder.learn(input: 該段的按鍵, chosen: 該段的文字)`（OD5 建議 L1）。
    - 沒有鎖定段時，維持 Spec 002 Behavior 8：送出的整段候選不是第一名才學習。
    - 學習失敗時照 Spec 002 I14：照常送出，記錄診斷訊息。
    - 移動段游標、反白（↓／↑、Tab、`highlight`）都不學習。
12. **其他送出路徑**（F4；OD4）：
    - Space 送出、其他鍵（Spec 002 Behavior 9，Tab 除外）送出、失焦（`commitComposition`）、語音開始前的送出、英數切換（Spec 013）、Spec 005 自動送出：都送出段列表的文字。
    - 這些路徑不學習鎖定段（OD4 建議，與 Owner「只在 Enter 學習」一致）。整段候選的學習維持各 spec 現狀。
    - Spec 005 自動送出只送出不含鎖定段的前段；前段含鎖定段時，等到 Enter 或其他送出（OD8 建議）。
13. **Spec 008 與 Spec 010**（F12）：開關關閉時不學習（Behavior 11 的 `learn` 不呼叫）。Spec 010 清除後，段候選依清除後的 decoder 計算。不新增資料檔。
14. **紀錄與隱私**：診斷訊息與 os_log 只記代碼與數字（段數、段游標位置、是否鎖定、學習次數），不記段的文字與按鍵。Spec 007 inspector 照現狀（只在 Owner 開啟時）。
15. **可移植性**（F13）：段列表、段游標、鎖定、尾段、Tab 的規則全部在 `CompositionSession`（library `TaipoIME`，不依賴 AppKit）。`TaipoIMEApp` 只做按鍵對應（`key(for:)` 新增 `.tab`、`.backtab`）、`setMarkedText` 屬性與候選窗。

需要同步修訂的其他 spec（本 spec 接受後、實作同一個 PR）：Spec 002 Behavior 5（Esc）、6（Backspace 後段游標）、7（↓／↑ 的對象）、9（移除 Tab）、14（←／→ 的新意義）；Spec 014（數字鍵在段候選中的意義）；Spec 005（含鎖定段時的自動送出）。

## Stages

前一階段未通過就停止並回報 Owner。

### Stage 0：擷取與量測（spec 接受後、寫正式程式前）

- **E0-1 真實分段**：在另一個建置結束後，以 `swift run taipo-dev explain` 擷取情境 A 的整段候選與 `w8 y94` 的段候選，更新 Example 的推論欄位，記下時間與 HEAD。
- **E0-2 clause 顯示探測**：在 scratchpad 做探測版輸入法（不 commit），只顯示固定示意字串「測試一二三」，分三個 clause，第二個用粗底線，`selectionRange` 在第二個 clause 起點。每個 App 記錄：clause 是否分開畫、粗底線是否可見、游標位置、候選窗位置。App 清單（Owner 可增減）：文字編輯、備忘錄、Safari textarea、Chrome textarea、Slack、VS Code、Terminal、iTerm2。安裝由主 session 與 Owner 決定。
- 通過條件：至少文字編輯與備忘錄看得出目前段。不通過時回報 Owner，改用 OD6 的替代方案。

### Stage 1：狀態機（`CompositionSession`，單元測試）

- 段列表、段游標、段候選、鎖定、尾段、Tab、Backspace、Esc、Enter 學習、其他送出路徑。
- 擴充 `session-cases.json` 與 `SessionTests.swift`；追蹤檢查改為強制。

### Stage 2：輸入法接線（`TaipoIMEApp`）

- `key(for:)`：Tab → `.tab`，Shift+Tab → `.backtab`；←／→ 沿用 Spec 002 I30。
- `updateMarkedText`：每段一個 clause、目前段粗底線、`selectionRange`。
- 候選窗：顯示目前段的段候選；`candidateSelected` 在段上不送出。
- `scheduleDecision`：只排程尾段。

### Stage 3：Owner 真機確認

見「真機驗證步驟」。

## Acceptance

測試計畫的 case file 在 Stage 1 建立，起草時不建立檔案，也不放 test-plan 區塊。Example 的字以 Stage 0 E0-1 擷取的實際分段為準；下列以推論的「他在｜公園｜散步」描述。

### Behavior
- CE1：具名測試（case file）：段列表。情境 A 的 buffer 有 3 個可停的段；單一詞（`ji3` → 一段，範圍整個 buffer）；`.learned` 候選（先學 `up␣` → 音）只有一段。
- CE2：具名測試（case file）：← 的邊界。結尾按 ← 1、2、3、4 次，段游標依序是散步、公園、他在、他在（第 3 與第 4 次兩側）。→ 從他在按 3 次回到結尾，第 4 次仍在結尾。全程 `consumed == true`、`commit == nil`、buffer 不變。
- CE3：具名測試：段候選。段游標在「他在」按 ↓：`displayCandidates[0] == "他在"`，清單含「她在」，不含 `.literal` 與 `.partial`；組字區只有第一段改變。
- CE4：具名測試（case file）：情境 A 步驟 8–9。`↓` `2` 後 `commit == nil`，組字區「她在公園散步」；Enter 送出「她在公園散步」。
- CE5：具名測試：Enter 學習。情境 A 送出後，注入的 learn 紀錄剛好一筆 `("w8 y94", "她在")`。之後單獨打 `w8{Space}y94`，第一名是「她在」（`.learned`）。
- CE6：具名測試（case file）：Tab（T1）。段游標在「他在」按 Tab 一次 → 「她在」（段候選第 2 個）；按 Tab 到最後一個之後再一次 → 回到「他在」（循環兩側）。之後按 `3` 加到 buffer（Tab 不進入選字狀態）。
- CE7：具名測試：Shift+Tab 從第 2 個回到第 1 個；從第 1 個循環到最後一個（OD10 建議）。
- CE8：具名測試（case file）：在結尾、沒有鎖定段時，Tab 換整段候選的下一個；Enter 送出它，學習同 Spec 002 Behavior 8。
- CE9：具名測試：鎖定後打字。「她在」鎖定後打 `ji3`：第一段仍是「她在」，只有尾段改變，段游標在結尾。
- CE10：具名測試：選回原文字解除鎖定。`↓` `2` 再 `↓` `1` 後 Enter：送出「他在公園散步」，learn 紀錄為 0 筆。
- CE11：具名測試：Esc（OD2 建議）。選字狀態中按 Esc：預覽回到原文字，buffer 保留；段游標在某段按 Esc：段游標回到結尾，buffer 保留；結尾按 Esc：清空（兩側）。
- CE12：具名測試：Spec 008 開關關閉時，情境 A 照樣送出「她在公園散步」，learn 紀錄為 0 筆；正向對照：開啟時 1 筆。

### Failure and retry
- CE13：具名測試（case file）：游標移動不學習。`↓` 反白非第一名後按 ←、→、Tab 再 Esc 清空；learn 紀錄為 0 筆（同 Spec 002 I30 `left-after-down-does-not-learn` 的路徑）。
- CE14：具名測試（case file）：buffer 為空時，←、→、Tab、Shift+Tab 都 `consumed == false`、`commit == nil`。正向對照：buffer 非空時 `consumed == true`。
- CE15：具名測試：decision model 不改鎖定段。以假 decider 回傳「以他在開頭的整段候選」；`promote` 回傳 false，「她在」不變。正向對照：沒有鎖定段時 `promote` 生效。
- CE16：具名測試：`deepen` 只作用在尾段。注入回傳不同整段候選的 decoder；鎖定段不變，尾段可變。
- CE17：具名測試：排程後鎖定段改變（排程時「她在」、決定到達前改回「他在」），`promote` 回傳 false。
- CE18：具名測試（case file）：段游標在某段、不在選字狀態時，`deepen` 與 `promote` 都不執行；回到結尾後執行。
- CE19：具名測試（case file）：Backspace 刪掉尾段的鍵，鎖定段不變；刪到鎖定段的鍵時，該段不再鎖定並重算；段游標回到結尾（OD1 建議）。兩側各一個 case：刪到鎖定段最後一鍵之前與之後。
- CE20：具名測試：Tab 在只有一個候選時被吃掉，組字區與候選不變。
- CE21：具名測試：段的按鍵 `decode` 只回傳 `.literal` 時（測試用小詞庫），段候選只有目前的文字；↓ 與 Tab 不改變組字區。
- CE22：具名測試：段游標不停在 `isTail` 段。以 Spec 003 混合輸入的 `.partial` 候選測：← 從結尾跳過尾巴的未完成段。
- CE23：具名測試（case file）：其他送出路徑不學習鎖定段（OD4 建議）。Space 送出、`{!}` 送出、`commitComposition`、`toggleEnglishMode` 各一個 case：送出文字含「她在」，learn 紀錄為 0 筆。
- CE24：具名測試：Spec 005 自動送出。前段沒有鎖定段時照 Spec 005 送出；前段含鎖定段時不自動送出（OD8 建議）。24 鍵與 25 鍵兩側。
- CE25：具名測試：Enter 時 learn 丟出錯誤，仍送出「她在公園散步」，診斷訊息有一行且不含段文字（同 Spec 002 I14）。
- CE26：具名測試（靜態）：`CompositionSession.swift` 不 import AppKit 或 InputMethodKit。

### Budget
- CE27：[measure] 每鍵處理 p95 ≤ 16 ms（Spec 002 I17 的上限），按鍵序列含 ←、↓、Tab、數字鍵選段（`swift run -c release taipo-bench session`，新增序列；M1 Pro；1 分鐘 load ≤ 6，否則標 PENDING）。
- CE28：[measure] 輸入法程序 `phys_footprint` 不因本 spec 增加超過 1 MB（推論建議值；段列表只是幾個字串）。

### Observability
- CE29：具名測試：以示意文字跑 CE4、CE25 後，`takeDiagnostics()` 的內容不含「她」「他」「在」。
- CE30：[manual] Stage 0 E0-2 的各 App clause 顯示表由 Owner 確認。
- CE31：[manual] Stage 3 的真機驗證步驟全部通過。

### Test plan（大綱）

Stage 1 擴充以下檔案，並以 `swift run taipo-dev render-test-plan` 把表格渲染進本節的 test-plan 區塊。

| 檔案 | ID | 內容 |
| --- | --- | --- |
| `Tests/TaipoIMETests/Cases/session-cases.json` | CE1、CE2、CE4、CE6、CE8、CE11、CE13、CE14、CE18、CE19、CE23、CE24 | 沿用 `SessionCase`（`keys`、`expectMarked`、`expectCommitted`、`expectLastConsumed`）；新增可選欄位 `expectSegments`（段文字陣列）、`expectCursor`（段索引或 `end`）、`expectLocked`（鎖定段索引）、`expectLearned`（`[按鍵, 文字]` 陣列） |
| `Tests/TaipoIMETests/SessionTests.swift` | CE3、CE5、CE7、CE9、CE10、CE12、CE15–CE17、CE20–CE22、CE25、CE26、CE29 | `@Test("CE15: …")` 具名測試；`makeSession` 注入 `isLearningEnabled` 與記錄 learn 的假 decoder 包裝；假 decider 沿用 Spec 004 測試的寫法 |

`parseKeys` 新增 `{Tab}`、`{Shift+Tab}`（`{Left}`、`{Right}` 已由 Spec 002 I30 加入）。每個邊界兩側各一個 case：← 在第一段前後、→ 在結尾前後、Tab 在最後一個前後、Backspace 在鎖定段邊界前後、自動送出 24／25 鍵、只有一個候選與兩個候選。

### 真機驗證步驟（Stage 3，`[manual]`）

1. Owner 安裝含本 spec 的版本（安裝時機由主 session 與 Owner 決定）。
2. 在文字編輯打 `w8{Space}y94ej/{Space}m06n041j4`。確認組字區顯示整句，底線全部一樣。
3. 按 ← 三次。確認每次只有一段的底線變粗，App 裡沒有送出任何字。
4. 按 ↓。確認候選窗只列出第一段的候選，位置靠近第一段。
5. 按 2。確認只有第一段變成「她在」，組字區仍在。
6. 停頓 1 秒。確認「她在」沒有被換回。
7. 按 Enter。確認 App 裡出現「她在公園散步」。
8. 重做步驟 2–3，改按 Tab。確認第一段換成下一個候選，候選窗沒有進入數字選字（按 3 會加到組字區）。
9. 在 Terminal、組字區為空時按 Tab。確認 shell 補全照常。
10. 在 Terminal 組字中按 Tab。確認 Tab 被吃掉、沒有送字（T1 的已知代價）。
11. 在備忘錄與 Safari textarea 重做步驟 2–7。記錄底線與候選窗位置。

## Open Decisions（待 Owner 決定）

已決定（2026-11-26，經主 session 轉述）：OD-A 保留組字；OD-B 鎖定改選的段；只在 Enter 學習；←／→ 段游標與 ↓ 段候選；Tab = T1（T2、T3 延後，T4 不採用）。

1. **OD1 — 段游標在某段時的 Backspace**：
   - 選項 A（建議）：刪 buffer 最後一鍵，段游標回到結尾（與 Spec 002 Behavior 6 相同，可預測）。
   - 選項 B：刪目前段的最後一鍵，重算該段與之後的段。代價：要在 buffer 中間刪鍵，分段可能整個改變。
   - 選項 C：刪掉整個目前段（按鍵與文字）。代價：一次刪很多鍵，誤按代價高。
2. **OD2 — Esc**：
   - 選項 A（建議）：分層退出。先結束選字狀態，再把段游標移回結尾，最後才清空。理由：組字區現在有使用者的改選，一次 Esc 全清的代價變高。
   - 選項 B：維持 Spec 002 Behavior 5，任何時候 Esc 都清空。
3. **OD3 — OD-A 是否也套用在整段候選**：Owner 的 OD-A 沒有限定範圍。
   - 選項 A（建議）：只套用在段候選。段游標在結尾時，數字鍵與點選照 Spec 014 直接送出。理由：最常見的操作（選一次就送出）不多按 Enter。
   - 選項 B：全部套用。數字鍵與點選都只換字，一律 Enter 送出。代價：改變 Spec 014 的行為，常見操作多一次按鍵。
4. **OD4 — Enter 以外的送出路徑是否學習鎖定段**：Space 送出、標點等其他鍵送出、失焦、語音開始、英數切換、自動送出。
   - 選項 A（建議）：都不學習鎖定段；整段候選的學習維持現狀。理由：與 Owner「只在 Enter 學習」一致；失焦與語音開始不是使用者確認。
   - 選項 B：使用者主動按的鍵（Space、標點）也學習；失焦、語音、自動送出不學習。
5. **OD5 — 學習的粒度**（Evidence 4）：
   - 選項 L1（建議）：`learn(input: 段的按鍵, chosen: 段的文字)`。不新增格式。代價：下次打整句時不一定用上。
   - 選項 L2：再加 `learn(input: 整個 buffer, chosen: 整句)`。代價：`newUserWord` 會把整句加成使用者詞，使用者詞表變大。
   - 選項 L3：把段改選當成 Spec 035 Behavior 6 觸發 (a) 的訊號（A = 原文字加相鄰字，B = 改選後的文字），建立有前後文的條目。代價：依賴 Spec 035 的接受與實作；建議 Spec 035 Stage 1 之後另開修訂。
6. **OD6 — 段的顯示與候選窗**（Stage 0 E0-2 之後決定）：
   - 選項 A（建議）：目前段粗底線，`selectionRange` 在目前段起點，候選窗交給 IMK 定位。
   - 選項 B：App 畫不出粗底線時，目前段改用背景色（`.backgroundColor`）。代價：部分 App 可能忽略。
   - 選項 C：候選窗第一列前加目前段的注音提示。代價：佔一列，Spec 014 的 1–9 編號要調整。
7. **OD7 — 段游標不在結尾時打字**：
   - 選項 A（建議）：加在 buffer 結尾，段游標回到結尾。
   - 選項 B：插在目前段之後。代價：需要中間插鍵與重算分段（S3 的一部分）。
8. **OD8 — 組字區最大長度與 Spec 005**：
   - 選項 A（建議）：維持 Spec 005 的 24／12 鍵；前段含鎖定段時不自動送出，到 32 鍵（`Decoder.maxKeys`）之前由使用者送出。代價：尾段超過 32 鍵時只剩 `.literal`；需確認只算尾段的長度。
   - 選項 B：有鎖定段時也照 Spec 005 自動送出，鎖定段跟著送出、不學習。
   - 選項 C：提高 `autoCommitAbove`。代價：長句解碼變慢（Spec 005 的原因）。
9. **OD9 — 段游標能否停在 `isTail` 段**：建議不能。未完成的音節沒有完整候選；使用者繼續打字即可。
10. **OD10 — Shift+Tab**：建議上一個候選（循環），與 Tab 對稱。替代：Shift+Tab 交給 App。
11. **OD11 — 與語音（Spec 012）和 Spec 035 的互動**：
    - 語音開始時，組字區照現狀送出（`commitComposition`），鎖定段依 OD4 不學習（建議）。
    - Spec 035 Behavior 6 觸發 (a) 的「第一候選」在本 spec 下要改成「每個鎖定段的原文字」；建議在 Spec 035 接受後一併修訂（見 OD5 L3）。
    - Spec 035 的送字紀錄只記語音送字；本 spec 的 Enter 送出是鍵盤送字，不建立送字紀錄（不變）。
12. **OD12 — Problem 文字**：請 Owner 接受或修改「Intent」中的 Problem 文字。

## Non-goals

- 改變段的邊界（拆段、合段）。
- 在 buffer 中間插入或刪除按鍵（OD1 選項 B、OD7 選項 B）。
- 逐字游標（S3）。
- 滑鼠點組字區定位（S4）。
- 補全建議（T2）與 decision model 自動更正整個組字區（T3）。
- 重排尾段之前、沒有鎖定的段（S2）。
- 新的學習資料格式（OD5 L3 屬於 Spec 035）。
- 參考或引用任何第三方輸入法的原始碼。
- 起草本 spec 時建置、測試、安裝或下載任何東西。
