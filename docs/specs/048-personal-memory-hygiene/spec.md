# Spec 048：純 Swift 個人記憶衛生層（Item #62 Slice 2A-1）

Status: Active（2026-12-05 Owner 核准 Item #62 Slice 2A-1 執行；OD-1=A、OD-2=A、OD-3=A）
Date: 2026-12-05
Traceability: enforced
Builds on: ADR-001、ADR-005、Spec 001（`UserDictionary`）、Spec 002（`CompositionSession`）、Spec 008（學習開關）、Spec 010（清除學習紀錄）、Spec 036（逐字改選）、Spec 037（iOS 純 Swift 邊界）、Spec 044（Secure Input 隔離）、Spec 047（`.learned` 優先權與紅線 A/B）

## Intent

讓台灣中英混打使用者在「完全離線、零設定維護詞表、跨 macOS 與 iOS 純 Swift 共用」的前提下，獲得乾淨、可控且具時間衛生機制的個人輸入記憶：

1. **前文綁定不誤蓋別句**：剛選過的個人用詞優先於相符前文（1–2 字）生效；單音節字不會因一次手滑就綁架全系統其他句子，僅在跨日反覆選取或手動加入時才升格全域回退。
2. **自然淡出與手動常駐分離**：自動學習的臨時詞依 14 天半衰期自動淡出並受容量上限控管；手動詞條永不衰減、永不被自動淘汰。
3. **單筆遺忘與「不再學習」墓碑**：不小心學錯的詞可單筆忘記，或標記「不再學習」阻止未來自動寫回；清除學習紀錄預設清除自動記憶並保留手動詞條與墓碑，另提供全部重置動作。
4. **完整隱私紅線與零內容外洩**：延續紅線 A（密碼欄零記錄）並延伸紅線 B 涵蓋 `Tab` 與失焦送出；跨程序同步通知、診斷字串與系統紀錄絕不含任何使用者詞條或前文文字。

## Evidence

- 既有程式碼（2026-12-05）：`Sources/TaipoCore/UserDictionary.swift` v1 僅存全域 `choices: [String: String]` 與 `words: [Word]`，無前文鍵、無時間戳、無次數、無單刪／墓碑、無手動與自動區分；`CompositionSession.handle(.other)`（含 `Tab`）與 `commitComposition()`（失焦）尚未套用紅線 B。
- 詞庫實測（2026-12-05，`swift run taipo explain`）：
  - `wj06`（4 鍵，單音節）：`#1 團 (-7.91)`、`#2 糰 (-13.42)`。
  - `g4cl3`（5 鍵，雙音節）：`#1 是好 (-11.07)`、`#2 示好 (-15.17)`。
  - `w8 y94`（6 鍵，雙音節）：`#1 他在 (-10.90)`、`#2 她在 (-12.31)`。

## Example

以下範例取自 2026-12-05 本機詞庫實測（公開安全示意詞，不含任何使用者私人紀錄）：

| 步驟 | 系統狀態與輸入 | 預期行為與可觀察結果 |
| --- | --- | --- |
| 1. v1 無損遷移 | 既有 `user.json`（`version: 1`）含 `choices["g4cl3"] = "示好"`、`choices["wj06"] = "糰"` 與 `words: [{text: "Taipo", language: "en", keys: "taipo"}]` | 載入時升級為 v2 結構（皆標記 `origin: .auto`、`contextPrefix: ""`、`count: 1`、`distinctDays: 1`、`lastUsedAt: migrationTime`）；寫回後為 `version: 2`，重複往返零遺失。 |
| 2. 前文綁定不誤傷 | 游標前為「`買了一個飯`」，輸入 `wj06` 選 `#2 糰` 送出；隨後在「`參加旅行`」後輸入 `wj06` | 寫入前文條目 `(contextPrefix: "個飯", keys: "wj06") → "糰"`。在「`買了一個飯`」（`ctx2 = "個飯"`）或「`吃白飯`」（`ctx1 = "飯"`）後打 `wj06`，`#1` 為 `.learned 糰`；在「`參加旅行`」後打 `wj06`，因前文不符且單音節未達全域升格門檻，`#1` 維持詞庫預設「`團`」。 |
| 3. 時間衰減與手動保護 | 自動條目 `g4cl3 → 示好`（`count: 1`）與手動條目 `wj06 → 糰`（`origin: .manual`）。注入時鐘前進 `27.9` 天與 `28.1` 天，再前進至 `365` 天 | `27.9` 天時 `1 × 0.5^(27.9/14) = 0.251 ≥ 0.25` 仍生效；`28.1` 天時 `0.249 < 0.25` 自動失效；手動條目於 `365` 天仍維持 `#1`。 |
| 4. 單筆遺忘與墓碑 | 同 `(keys, text)` 在多個前文（「今天」、「明天」）學過 `g4cl3 → 示好`，對其中一筆呼叫 `forget(entryID: X, addTombstone: true)` | 立即移除所有同 `(keys, text)` 的 `.auto` 條目（跨所有前文，保留 `.manual` 白名單）並寫入墓碑 `(keys: "g4cl3", text: "示好")`；在任何前文下查詢皆退回詞庫預設，後續自動學習回傳 `.blockedByTombstone`；移除墓碑後恢復學習。 |
| 5. 紅線 B 延伸（OD-1） | 在未標記安全輸入的網頁帳號欄輸入 `teh` 選原文後按 `Tab`（`.other`）或點擊失焦（`commitComposition()`） | `isBareSingleTokenASCII("teh") == true` 觸發紅線 B，0 筆寫入 `UserDictionary`；同路徑送出中文詞 `示好` 或多詞英文 `hello world` 仍正常學習。 |

## Force Analysis

| ID | Force | 來源 | 種類 |
| --- | --- | --- | --- |
| FC1 | 紅線 A：安全輸入（`IsSecureEventInputEnabled()`）觸及之組字緩衝區絕不寫入任何個人記憶。 | ADR-005 紅線 A；Spec 044／047 | 硬限制 |
| FC2 | 紅線 B：單一純 ASCII 詞經 Enter、Tab（`.other`）、非鍵位 `.char` 或失焦（`commitComposition()`）送出視為潛在登入框／帳號／驗證碼，絕不自動學習（OD-1=A）。 | ADR-005 紅線 B；Spec 047 | 硬限制 |
| FC3 | 紅線 C：個人記憶須具備 14 天半衰期時間衰減、容量上限、手動／自動嚴格分離、單筆遺忘與「不再學習」墓碑。 | ADR-005 紅線 C | 硬限制 |
| FC4 | 零內容外洩：任何診斷字串、跨程序分散式通知 payload 與系統紀錄皆不可包含使用者詞條、鍵序或前文文字。 | ADR-001；Spec 012／034 | 硬限制 |
| FC5 | 跨平台純 Swift 邊界：`Sources/TaipoCore` 與 `Sources/TaipoIME` 不得引入 `Carbon`、`AppKit` 或 `InputMethodKit`，確保 iOS target 直接編譯。 | Spec 002／036／037／047 | 硬限制 |
| FC6 | 精準不誤傷：剛選過的個人詞在相符前文立即排在 `#1`（維持 Spec 047 `.learned` 優先於 Key2Text），單音節字不因單次選字污染無關句子（OD-2=A）。 | Owner 核准 Slice 2A-1 | 品質 |
| FC7 | 向後相容與可驗證性：既有 `user.json` v1 自動無損遷移；時鐘可注入以秒級驗證衰減與跨日升格邊界。 | Spec 001／010；`workflow.md` | 硬限制 |

## Behavior

1. **`UserDictionary` v2 Schema 與 v1 無損遷移（FC3、FC7）**：
   - `user.json` 升級至 `version: 2`，包含：
     - `entries: [PersonalEntry]`：`id: UUID`、`keys: String`、`contextPrefix: String`（`""` 表全域，否則僅為 1–2 個純 CJK 漢字前文）、`text: String`、`language: Language`、`origin: PersonalEntryOrigin`（`.auto` | `.manual`）、`count: Int`、`createdAt: Date`、`lastUsedAt: Date`、`distinctDays: Int`、`lastUsedDay: Int`。
     - `tombstones: [PersonalTombstone]`：`id: UUID`、`keys: String`、`text: String`、`createdAt: Date`。
     - `words: [Word]`：保留既有自訂新詞至 `userZh`／`userEn` Trie 的結構，並標記 `origin: .auto | .manual` 與 `lastUsedAt: Date?`。
   - 載入 `version: 1` 時，將既有 `choices[k] = v` 升級為 `PersonalEntry(id: deterministicMigrationUUID(kind: "choice", keys: k, text: v), keys: k, contextPrefix: "", text: v, origin: .auto, count: 1, createdAt: now, lastUsedAt: now, distinctDays: 1)`（以 `(kind, keys, text)` 確定性推導 UUID，重複載入未寫回之 v1 檔亦得相同 ID，確保設定頁單筆操作生效），並保留全部 `words`（`origin: .auto`）；寫回時以 `.atomic` 存為 `version: 2`。
   - 遇到損毀 JSON 或未知版本號（非 1、2）時，將原檔隔離為 `<name>.corrupt-<unixTs>` 並以空記憶啟動，診斷訊息絕不含任何使用者文字或原始 JSON 片段（FC4）；唯讀列表查詢不搬動磁碟檔案，對損毀檔執行「清除學習紀錄」亦不拋錯並正常發出同步通知。
   - 寫檔失敗時（例如目錄唯讀），記憶體更新／單刪／墓碑仍生效，拋出 `UserDictionaryError.writeFailed` 且錯誤描述不含任何詞條文字（FC4）。
2. **前文正規化、查詢優先級與單音節全域升格（FC6、OD-2=A）**：
   - `Decoder.decode(_:previousLanguage:precedingText:deep:)` 新增預設參數 `precedingText: String = ""`。
   - 前文正規化規則（純 CJK 前文）：僅擷取緊鄰游標前的最後 1–2 個 CJK 漢字（Unicode 中日韓統一表意文字）；若緊鄰游標前為 ASCII 英數、標點、符號、空白或任何非 CJK 字元，一律重置為空前文 `("", "")`（`contextPrefix == ""`），避免在未標記安全輸入的欄位將帳號、OTP 或 token 明文寫入 `user.json`。2 個連續漢字產出 `(ctx2, ctx1)`（例：`"買了一個飯"` → `("個飯", "飯")`），1 個漢字產出 `("", ctx1)`。
   - 查詢僅採有效條目（`.manual` 永遠有效且白名單優先於墓碑；`.auto` 須 `effectiveWeight ≥ 0.25` 且未命中任何有效墓碑），嚴格依序比對：
     1. `.manual` 前文匹配：`ctx2` 精確匹配 > `ctx1`（精確 `== ctx1` 優先於 2 字前文尾字匹配）。
     2. `.auto` 前文匹配：`ctx2` 精確匹配 > `ctx1` 精確匹配 > 2 字前文尾字匹配（同層依 `effectiveWeight` 降冪、同分依 `lastUsedAt` 降冪）。
     3. 全域回退：`.manual` 全域條目（`contextPrefix == ""`） > 具全域資格之 `.auto` 條目：
        - 非單音節中文字（≥ 2 字詞或英文詞）於第 1 次選取即具全域回退資格。
        - 單音節中文字（`language == .zh && text.count == 1`）僅於 `distinctDays ≥ 2 && count ≥ 3`（依同 `(keys, text)` 有效 `.auto` 條目累計）時才升格全域回退。
   - 命中條目以 `Candidate(..., source: .learned)` 置於 `#1`，完整維持 Spec 047 `.learned` 永遠排在 Key2Text `.generated` 候選之前的規則。
3. **14 天半衰期衰減、容量上限與手動保護（FC3）**：
   - 注入時鐘 `now: () -> Date = Date.init`。
   - 衰減公式：`effectiveWeight = Double(count) * pow(0.5, max(0, ageSeconds) / (14 * 86_400))`，門檻 `activeThreshold = 0.25`。
   - `.manual` 條目永不衰減、永不因容量上限被自動淘汰。
   - 容量上限：`.auto` 條目最多 `2,000` 筆（超限時先清低於 `activeThreshold` 的條目，再依 `effectiveWeight` 最低、`lastUsedAt` 最舊淘汰）；墓碑最多 `500` 筆（超限時依 `createdAt` 最舊淘汰）。
4. **單筆遺忘、「不再學習」墓碑與 Spec 010 範圍（FC3、OD-3=A）**：
   - 提供公開 API：`forget(entryID: UUID, addTombstone: Bool)`、`removeTombstone(id: UUID)`、`addManualEntry(...)`、`clearAutoEntries()`、`resetAll()`、`listEntries()`、`listTombstones()`。
   - 任何 `.auto` `record(...)` 寫入前先檢查 `tombstones`：若存在同 `(keys, text)` 墓碑，回傳 `.blockedByTombstone` 且不修改記憶體或寫檔；移除墓碑後恢復學習。
   - 執行 `forget(entryID:addTombstone: true)` 加入墓碑時，除移除目標條目外，一併清除所有共享相同 `(keys, text)` 的其他 `.auto` 條目（跨所有 `contextPrefix`），僅保留 `.manual` 白名單條目不受影響；查詢路徑亦雙重防禦，永遠忽略命中有效墓碑之 `.auto` 條目。
   - Spec 010「清除學習紀錄」（`UserDictionaryStore.clear` / `Decoder.clearUserDictionary`）清除所有 `.auto` 條目與 `.auto` 新詞，**保留 `.manual` 條目與 `tombstones`**（若無任何手動詞條與墓碑，仍沿用將 `user.json` 移至垃圾桶的 Spec 010 行為）；另提供次要動作「全部重置（含手動與不再學習）」（`UserDictionaryStore.resetAll` / `Decoder.resetAllUserDictionary`）一併清空並移至垃圾桶。
5. **紅線 A 與延伸紅線 B（FC1、FC2、OD-1=A）**：
   - 完整維持 Spec 047 紅線 A（`bufferTaintedBySecureInput || isSecureInput()`）。
   - 紅線 B 延伸至所有隱含提交路徑：`.enter`、`handle(.other)`（涵蓋 `Tab`）、非鍵位 `.char`（與 `.other` 共用保守之 `blockBareASCII: true` 防護）與 `commitComposition()`（失焦送出）。於這些路徑送出時，若 `isBareSingleTokenASCII(markedText)` 為真，跳過所有鎖定段與尾段自動學習。中文詞、中英混排、多詞英文片語，以及明確以 `Space`、數字鍵、滑鼠點擊選取仍正常學習。
6. **跨程序同步與設定頁管理（FC4、FC5）**：
   - `TaipoSettingsApp`「學習」區塊顯示個人記憶清單（文字、鍵序、前文／全域、手動／自動標籤、最後使用時間），支援單筆「忘記」與「不再學習」，以及「清除學習紀錄…」與「全部重置…」。
   - 跨程序同步分散式通知（`UserDictionaryStore.synced` / `UserDictionaryStore.cleared`）之 `userInfo` 僅攜帶操作碼（`op`）與條目／墓碑 UUID（`entryID`／`tombstoneID`），**絕不含任何使用者詞條、鍵序或前文文字**。輸入法收到通知後立即對記憶體套用變更並重寫檔案，防止競態寫回已刪條目。
   - `TaipoIMEApp/main.swift` 於每段組字開始時透過 `textBeforeCursor(_:)` 提供 `session.precedingText`；目標 App 不暴露游標前文字時優雅退回 `""`。
   - `Sources/TaipoCore` 與 `Sources/TaipoIME` 不得出現 `import Carbon`、`import AppKit` 或 `import InputMethodKit`。

## Acceptance

### Behavior
- SL1: `UserDictionary` v1 → v2 無損遷移：既有 `version: 1` `choices` 與 `words` 升級後全數保留並標記 `origin: .auto`、以 `(kind, keys, text)` 產生確定性 UUID（重載穩定、設定頁可直接遺忘或加墓碑）；寫回後為 `version: 2` 且重複往返零遺失。
- SL2: 純 CJK 前文綁定優先級：具名與 case file 測試確認 `ctx2` > `ctx1` > 全域（含 `.manual` `ctx2` 層）、標點／空白／ASCII 英數皆重置為空前文（絕不把 ASCII 詞存進 `contextPrefix` 或 `user.json`）；在「`買了一個飯`」學 `wj06 → 糰` 後，同前文與 1 字前文「`吃白飯`」`#1` 皆為 `.learned 糰`，換前文「`參加旅行`」打 `wj06` 仍維持 `#1 團`（正向對照：同前文命中）。
- SL3: 14 天半衰期時間衰減（注入時鐘）：`count = 1` 的 `.auto` 條目於第 `27.9` 天仍生效，第 `28.1` 天自動失效；`.manual` 條目於第 `365` 天仍維持生效。
- SL4: 手動與自動分離＋容量控管：`.auto` 條目達上限 `2,000` 筆時再新增第 `2,001` 筆，精準淘汰有效權重最低的 `.auto` 條目，且任何 `.manual` 條目（即使最舊）絕不被淘汰。
- SL5: 單筆遺忘與「不再學習」墓碑：`forget(entryID: X, addTombstone: false)` 立即移除該條目且日後可重新學習；`forget(entryID: X, addTombstone: true)` 除移除該條目外亦一併清除所有跨前文同 `(keys, text)` 的 `.auto` 條目（保留 `.manual` 白名單）、寫入墓碑並阻擋查詢與未來自動學習（回傳 `.blockedByTombstone`）；於 v1 檔執行「列出 → 遺忘加墓碑」亦完整生效（正向對照：呼叫 `removeTombstone` 後恢復學習）。
- SL6: 與 Spec 047 `.learned` 優先權協作：前文匹配命中的 `.learned` 候選在 `Key2Text` `insertGenerated` 與 `finishBeforeCommit` 中維持 `#1` 不被覆蓋；前文不符時正常讓 `Key2Text` 候選居首。
- SL7: 跨平台純 Swift 邊界（靜態）：`Sources/TaipoCore` 與 `Sources/TaipoIME` 所有檔案皆不含 `import Carbon`、`import AppKit`、`import InputMethodKit`。

### Failure and retry
- SL8: 紅線 A 與純 CJK 前文隱私維持不退化：安全輸入觸及之組字緩衝區無論任何送出方式皆 0 筆寫入 v2 條目（正向對照：安全輸入結束後新緩衝區正常寫入）；非安全輸入欄位中緊鄰游標前為 ASCII 帳號／token 時，`contextPrefix` 必為 `""` 且 `user.json` 絕不含該 ASCII 字串。
- SL9: 紅線 B 延伸（OD-1=A）：單一純 ASCII 詞經 `Enter`、`Tab`（`.other`）、非鍵位 `.char` 或失焦（`commitComposition()`）送出皆 0 筆寫入 v2 條目，且前文絕不儲存 ASCII 詞（正向對照：同路徑之中文詞、多詞英文片語、中英混排，以及 `Space`／數字／點擊選取皆正常寫入）。
- SL10: 檔案損毀與未知版本防護：`user.json` 格式錯誤、JSON 截斷、非法列舉值或未知 `version`（如 `version: 99`）時隔離為 `.corrupt-<ts>` 並以空記憶啟動不崩潰；診斷訊息零包含使用者詞條或非法原文；對損毀檔執行 `UserDictionaryStore.clear` 不拋錯且正常送出同步通知。
- SL11: 寫入失敗韌性：目標目錄唯讀導致寫檔拋錯時，記憶體中的更新、單筆遺忘與墓碑仍立即生效，且錯誤訊息零包含詞條文字。
- SL12: 跨程序刪除競態防護：設定頁刪除條目（含一般忘記、加墓碑跨前文清除、移除墓碑、清除自動條目）並產生只含操作碼與 UUID 的同步事件後，輸入法於通知到達前以舊記憶體寫檔復活該條目；通知到達並套用後，記憶體與磁碟檔案皆同步移除目標（含同 `(keys, text)` 跨前文 `.auto` 條目）、保留 `.manual` 白名單與新增墓碑及其他條目。
- SL13: 墓碑容量上限邊界：墓碑達 `500` 筆時再新增第 `501` 筆，淘汰最舊墓碑且總數維持 `500`（`≤ 500`）。
- SL14: 單音節無前文全域升格邊界（OD-2=A）：單音節中文字在無前文（如終端機）於 `count=1/days=1`、`count=2/days=2`、`count=3/days=1` 皆不升格全域（不污染無關前文）；達 `count=3/days=2` 始升格全域生效（兩側邊界各測）。
- SL15: Spec 010 清除範圍（OD-3=A）：執行 `clearAutoEntries`／`UserDictionaryStore.clear` 清除所有 `.auto` 條目並使記憶體即時歸零，同時完整保留 `.manual` 條目與 `tombstones`；執行次要動作 `resetAll`／`UserDictionaryStore.resetAll` 則一併清空手動詞條與墓碑。

### Budget
- SL16: [measure] 滿載 2,000 筆 `.auto` 條目＋500 筆墓碑下，單次 `Decoder.decode(..., precedingText:)` 查詢增量 `p95 ≤ 0.5 ms`（實測 2026-12-05，`load1 = 17.85 → 16.65`：`p50 = 0.0000 ms`、`p95 = 0.0448 ms`，`n = 1,600`，指令：`swift run -c release taipo-bench personal-memory`）。

### Observability
- SL17: 隱私稽核：所有診斷字串、跨程序同步通知 `userInfo` payload 與錯誤描述皆零出現使用者詞條、鍵序或前文文字。

### Test Plan

<!-- test-plan:start Tests/TaipoCoreTests/Cases/personal-memory-cases.json -->
| ID | Case | Given | Expect |
| --- | --- | --- | --- |
| SL2 | ctx2-exact-match | 在「買了一個飯」後學過 wj06 → 糰，於相同前文「買了一個飯」再打 wj06 | top1 = 糰 (learned) |
| SL2 | ctx1-suffix-match | 在「買了一個飯」後學過 wj06 → 糰，於 1 字相同尾前文「吃白飯」打 wj06 | top1 = 糰 (learned) |
| SL2 | unrelated-context-stays-default | 在「買了一個飯」後學過單音節 wj06 → 糰 1 次，改於無關前文「參加旅行」打 wj06 | top1 = 團 (lexicon) |
| SL2 | ctx2-beats-ctx1 | 先於「飯」學 wj06 → 摶，再於「個飯」學 wj06 → 糰，於「一個飯」打 wj06 | top1 = 糰 (ctx2 優先於 ctx1) |
| SL2 | ctx-beats-global-multi-syllable | 先全域學 g4cl3 → 示好，再於「天氣」後學 g4cl3 → 嗜好，於「今天氣」打 g4cl3 | top1 = 嗜好 (ctx2 優先於全域) |
| SL2 | multi-syllable-global-fallback | 在「今天」後學雙音節 w8 y94 → 她在 1 次，換無關前文「明天」打 w8 y94 | top1 = 她在 (雙音節支援全域回退) |
| SL2 | punctuation-resets-context | 在「一個飯」後學單音節 wj06 → 糰 1 次，於「一個飯，」標點後打 wj06 | top1 = 團 (標點視為無前文) |
| SL2 | punctuation-resets-over-preceding-cjk | 先於標點「。」後學 g4cl3 → 嗜好（空前文），再於「今天」後學 g4cl3 → 示好，於「今天，」後打 g4cl3 | top1 = 嗜好 (標點重置前文，命中空前文而非「今天」) |
| SL2 | ascii-does-not-store-context | 在英文詞「rice」後學單音節 wj06 → 糰 1 次，於「rice」後再打 wj06 | top1 = 團 (ASCII 不存前文，單音節不觸發前文命中) |
<!-- test-plan:end -->

## 簡化審查

1. **質疑需求**：每項能力皆對應明確 Force——前文綁定（FC6）、14 天衰減與容量上限（FC3）、單刪與墓碑（FC3）、紅線 B 延伸（FC2）、ID-only 跨程序同步（FC4）。
2. **刪除**：不存整句前文（僅存 1–2 個純 CJK 漢字，絕不存任何 ASCII／英數詞）；不為同一選字重複建兩筆分離條目造成刪除殘留；不改動 `Key2Text` CoreML 模型或推論協定。
3. **簡化**：單一指數衰減公式 `count * 0.5^(age / 14d)`；以 `entriesByKeys` 雜湊索引將查詢壓到 O(1)；跨程序通知僅傳操作碼與 UUID。
4. **縮短驗證週期**：全部邏輯與競態情境皆透過注入時鐘與純 Swift 單元測試＋case file 在無 UI／無模型環境下秒級跑完。
5. **自動化**：納入既有 `swift test`、`check-traceability`、`render-test-plan --check`、`public-sync.sh --dry-run` 與 `taipo-bench personal-memory`。

## Open Decisions（Owner 已拍板）

- **OD-1 = A**：紅線 B 延伸涵蓋 `Enter`、`Tab`（`.other`）與失焦（`commitComposition()`）。
- **OD-2 = A**：雙字以上詞彙立即可全域回退；單音節字優先前文（1–2 字），僅於 `distinctDays ≥ 2 && count ≥ 3` 或手動加入時升格全域。
- **OD-3 = A**：Spec 010「清除學習紀錄」清除 `.auto` 條目並保留 `.manual` 條目與墓碑；另提供次要動作「全部重置（含手動與不再學習）」。

## Non-goals

- 零更動 `Key2Text` CoreML 模型、匯出腳本或 `TaipoKey2Text` 推論協定。
- 語音短時工作記憶與語音個人化（屬後續獨立切片）。
- 跨裝置雲端同步（所有個人記憶僅留存本機）。
