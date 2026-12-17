# Spec 047：已學詞優先權與自動學習隱私紅線（Item #62 Slice 1）

Status: Active（2026-12-05 Owner 核准 Item #62 Slice 1 執行）
Date: 2026-12-05
Traceability: enforced
Builds on: ADR-005、Spec 002（`CompositionSession`）、Spec 008（學習開關）、Spec 036（逐字改選與鎖定段學習）、Spec 043（Key2Text 整句模式）、Spec 044（Secure Input buffer 隔離範式 KP19）、Spec 046（Beam=4 多候選列）

## Intent

在啟動跨模態自動學習完整規格（Slice 2）前，先修補兩個立即影響日常體驗與資料安全的核心缺口：

1. **已學詞（`.learned`）不被 Key2Text 覆蓋**：使用者明確選過並記住的詞，在 Key2Text 停頓插入候選或 Enter／標點同步 commit-wait 時，永遠維持在 `#1`，生成候選排在其後去重呈現。
2. **全面落實 ADR-005 紅線 A 與紅線 B**：所有打字學習路徑一律以整個組字緩衝區（buffer）為單位阻斷 macOS 安全輸入（`IsSecureEventInputEnabled()`），並禁止以 Enter 直接送出的單一純 ASCII 英文詞（如未標記登入框的帳號或驗證碼）寫入 `UserDictionary`。

## Force Analysis

| ID | Force | 來源 | 種類 |
| --- | --- | --- | --- |
| FL1 | 使用者已透過選字教過的 `.learned` 詞彙必須永遠高於端到端模型生成候選，避免「教過還被模型蓋掉」的挫折感。 | ADR-005；Owner Slice 1 | 品質 |
| FL2 | 紅線 A：任何在安全輸入（`IsSecureEventInputEnabled()`）下觸及的組字緩衝區，即使安全輸入於送出前關閉，亦絕不可寫入 `UserDictionary`。 | ADR-005 紅線 A；Spec 044 KP19 | 硬限制 |
| FL3 | 紅線 B：單一純 ASCII 英文詞（無中文字、無內部空白）以 Enter 送出時，視為潛在未標記登入框／帳號／一次性驗證碼，絕不自動學習。 | ADR-005 紅線 B | 硬限制 |
| FL4 | `TaipoIME` 與 `TaipoCore` 必須維持 100% 純 Swift／iOS 可攜性，不得引入 `Carbon`、`AppKit` 或 `InputMethodKit`。 | Spec 002、Spec 036 CE26、Spec 037 | 硬限制 |

## Behavior

1. **`.learned` 優先於 Key2Text 生成候選（FL1）**：
   - `CompositionSession.mergeGeneratedCandidates(_:with:)` 先保留既有候選中所有 `source == .learned` 的項目於 `#1..`（去重），再將 Key2Text 候選排在其後；若生成文字與 `.learned` 同文則沿用既有 `.learned` 候選不重複插入。
   - `insertGenerated` 後 `selectedIndex` 維持指向 `#1`（`.learned`）；Backspace 退回錨點與超過 32 鍵的前綴錨點皆保留 `.learned` 作為首選。
   - `Key2TextPolicy.finishBeforeCommit` 在 `session.candidates.first?.source == .learned` 時直接回傳 `.skipped`（0 ms 等待），不以 Key2Text Greedy 輸出覆蓋已學詞。
2. **紅線 A：Secure Input 以 buffer 為單位阻斷學習（FL2、FL4）**：
   - `CompositionSession.init` 注入純 Swift `isSecureInput: () -> Bool = { false }`；`TaipoIMEApp/main.swift` 接線為 `{ IsSecureEventInputEnabled() }`。
   - 任何按鍵、候選高亮（`highlight`）或選取（`select`）在 `isSecureInput() == true` 時即標記當前 buffer 受污染（`bufferTaintedBySecureInput = true`），直到 `clear()` 或 Backspace 刪空 buffer 才解除；158 鍵整句溢位啟動的新 buffer 若該溢位鍵於安全輸入下按下亦會受污染；空 buffer 的放行鍵不污染後續乾淨 buffer。
   - `commitShown` 於 `bufferTaintedBySecureInput || isSecureInput()` 為真時，一律不學習任何鎖定段或尾段候選。
   - **Item #232 PD-04 Owner 裁決（2026-12-17，採 Rust）取代上兩點的「仍組字」**：`isSecureInput() == true` 時，`handle(_:)` 對每個按鍵回傳放行（`consumed == false`），不組字、不送出、不學習；按下時若有組字中的 buffer，直接清空、不送出（Rust `Composer::set_secure` 同樣丟棄）。`select`、`selectInCandidateWindow`、`highlight` 在安全輸入下不改變候選；但若有組字中的 buffer，會將其標記為受污染（`bufferTaintedBySecureInput = true`），安全輸入關閉後該 buffer 也不學習（SEC-18；正向對照 SEC-19）。`bufferTaintedBySecureInput` 另作防禦性用途（例如失焦 `commitComposition()`）。共用契約：`contracts/composition-golden` SEC-12、SEC-13、SEC-14、SEC-18、SEC-19。
3. **紅線 B：單一純 ASCII 英文詞按 Enter 不自動學習（FL3）**：
   - 定義 `CompositionSession.isBareSingleTokenASCII(_ text: String) -> Bool`：去除前後空白後非空、所有字元皆為 ASCII 且不含內部空白字元（純 ASCII 空白字串亦回傳 `true`）。
   - 經由 `.enter` 觸發 `commitShown(..., blockBareASCII: true)` 時，若 `isBareSingleTokenASCII(markedText)` 為真，跳過鎖定段與尾段的所有 `learn` 呼叫（Spec 048 OD-1 進一步將同一個 `blockBareASCII: true` 防護延伸至 Tab／`.other`、非鍵位 `.char` 與失焦 `commitComposition()`）。
   - 中文詞、中英混排句、多詞英文片語（含內部空白），以及明確以 Space、數字鍵、滑鼠點擊選取不受紅線 B 阻擋，維持既有學習行為；Spec 002 `I10` 改以 `{Space}` 測試大寫已學詞。

## Acceptance

### Behavior
- LP1: `.learned` 候選在 `insertGenerated` 收到不同 Key2Text 候選時維持於 `#1`（`selectedIndex == 0`）、生成候選緊接於 `#2..` 且無重複（含同文去重、Backspace 還原與 >32 鍵錨點前綴）。
- LP2: `#1` 為 `.learned` 時，Enter 與標點 `Key2TextPolicy.finishBeforeCommit` 直接回傳 `.skipped`（0 次 helper 呼叫）並送出 `.learned`；正向對照：非 `.learned` 緩衝區照常執行 commit-wait。
- LP3: 紅線 A：`isSecureInput()` 於緩衝區首鍵、中途（含 `highlight`／鎖定段 `select`）或送出當下（Enter／點擊／數字／標點／Space／`commitComposition`）為 `true` 時絕不呼叫 `learn` 亦不建立 `user.json`（即使安全輸入於送出前關閉）；Item #232 PD-04 起，安全輸入下的按鍵一律放行、不進 buffer，送出鍵丟棄組字中的 buffer，點選不做事；正向對照：安全輸入為 `false` 或結束後的新緩衝區皆正常學習。
- LP4: 接線與 iOS 可攜性：`Sources/TaipoIMEApp/main.swift` 以 `isSecureInput: { IsSecureEventInputEnabled() }` 建立 `CompositionSession`，且 `CompositionSession.swift` 與 `UserDictionary.swift` 不含 `import Carbon`、`import AppKit`、`import InputMethodKit`。
- LP5: 紅線 B：單一純 ASCII 英文詞（`teh`、`Hell`、`unknowntpo`、`admin123`，含鎖定段）經 Enter 送出絕不寫入 `UserDictionary`；正向對照：中文詞、中英混排、多詞英文片語經 Enter，以及英文詞經 Space 送出皆正常學習。

### Failure and retry
- LP6: Secure Input 邊界防護：空 buffer 放行鍵（Enter／Space）不污染後續乾淨 buffer；安全輸入下的打字與 Backspace 皆放行，之後的乾淨 buffer 正常學習；已有 158 鍵 buffer 時，安全輸入下按下的鍵放行並丟棄該 buffer，不送出、不學習（Item #232 PD-04）。

### Budget
- 不適用：純記憶體狀態旗標與 O(N) 字串掃描（N ≤ 158），無額外 I/O 或模型呼叫。

### Observability
- 不適用：遵循隱私原則，安全輸入與學習阻斷不輸出任何使用者文字至系統紀錄。

## Non-goals

- 時間衰減、使用次數統計、單筆遺忘／不再學習墓碑與跨模態語音熱詞自動合併（打字端個人記憶衛生與紅線 B 延伸至 Tab／失焦見 Spec 048）。
- 更改 `user.json` 檔案 Schema 或安裝新版 `Taipo.app`。
