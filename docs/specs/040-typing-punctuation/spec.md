# Spec 040: 中文模式下的標點

Status: Draft（2026-11-28，implementer sub-agent 起草；Behavior 1–3、5 與試驗設定由 Owner 同意，經主 session 轉述；OD1 待 Owner 試用後決定）
Date: 2026-11-28
Traceability: enforced
Builds on: Spec 002（輸入法殼、`CompositionSession`）、Spec 008（共用設定 domain）、Spec 013（英文模式）、Spec 014（↓／↑ 選字）
Amends: Spec 002 簡化審查第 2 點與 Non-goals（「半形／全形切換、標點轉換」「中文標點、全形符號」）；Spec 003 Non-goal「標點自動轉換」（只限 Behavior 6 的試驗設定）

## 名詞

- **標點鍵**：Behavior 1 表格中的鍵。用 AppKit 回報的字元辨認，例如 Shift+, 回報 `<`。
- **全形**：表格的「全形」欄，例如 `，`。**半形**：表格的「半形」欄，例如 `,`。
- **前一個字元**：插入點前面的一個字元。組字中按標點鍵時，是這次送出的候選的最後一個字元；沒有組字時，問 App（`IMKTextInput.attributedSubstring`）。
- **試驗設定**：Behavior 6 的設定。Owner 尚未決定是否保留（OD1）。

## Intent

用 Taipo 打中文的人，要能在中文模式下直接打出 `，` `。` `？` 等全形標點，不必切到英文模式，也不會打出 `<`。

大千注音把 `,` `.` `;` `/` `-` 當注音鍵（Spec 002 I1），所以中文模式下標點只能放在 Shift 層。

## Evidence

1. **Shift+, 送出 `<`**。`TaipoInputController.key(for:)` 只認排版鍵（a–z、A–Z、0–9、`,.;/-`）。Shift+, 的字元是 `<`，所以變成 `.other`。組字中，`.other` 先送出組字，再把原按鍵交給 App，App 收到 `<`。
2. **Kafka 討論句打字評估**（`docs/research/vcore-kafka-typing-eval-2026-11-28.md`，PR #44，branch `exp/kafka-typing-eval`，2026-11-28 量測）：
   - 120 句中有 6 句含標點。含 `，` 的 4 句（KT115、KT116、KT118、KT119）都送出 `<`，全部算錯。
   - 含 `？` 的 2 句（KT117、KT120）送出 `?`。評估先把全形轉成半形再比對，所以 `?` 算對。真實文件中它仍是半形。
   - 例：KT115 送出「好<先修這個 bug 在說」，應為「好，先修這個 bug 再說」。
3. 英文模式（Spec 013，左 Shift 切換）把所有鍵交給 App，標點是半形。這個行為要保留（Owner）。

## Example

2026-11-28 以 bundled lexicon 擷取（`swift test`，`PunctuationTests` 的同一條路徑）。按鍵寫法同 Spec 002：`{Space}` 是空白，`Shift+,` 是一次按鍵。句子取自 Evidence 2 的自寫案例，不是使用者語料。

| 情境 | 按鍵 | 現在送出 | 本 spec 送出 |
| --- | --- | --- | --- |
| KT115 開頭 | `cl3` `Shift+,` | `好<` | `好，` |
| 句尾問號 | `a87` `Shift+/` | `嗎?` | `嗎？` |
| 沒有組字 | `Shift+.` | `>` | `。` |
| 英文模式 | 左 Shift、`Shift+,` | `<` | `<`（不變） |
| 設定「中文模式標點用半形」開 | `cl3` `Shift+,` | `好<` | `好,` |
| 試驗設定開（預設） | `all` `Shift+,` | `all<` | `all,` |
| 試驗設定開 | `all{Space}` `Shift+,` | `all␣<` | `all␣，`（前一個字元是空白） |
| 試驗設定開，App 不回報文字 | 沒有組字，`Shift+,` | `<` | `，`（退回全形） |

## Force Analysis

| ID | Force | 來源 | 類型 |
| --- | --- | --- | --- |
| F1 | 中文模式下 Shift+標點送全形。 | Owner | 硬限制 |
| F2 | 組字中按標點：先送出組字，再送標點。 | Owner | 硬限制 |
| F3 | 英文模式的標點與現在相同（半形，交給 App）。 | Owner | 硬限制 |
| F4 | 有「中文模式標點用半形」設定，預設關閉。 | Owner | 硬限制 |
| F5 | 試驗設定：前一個字元是 ASCII 英數時送半形；試用版預設開啟。 | Owner（「可能要，不確定，先試試看」） | 試驗，OD1 |
| F6 | 拿不到前一個字元時送全形。 | Owner | 硬限制 |
| F7 | 補充：對應依 macOS 內建注音、小麥注音的慣例，使用者不必重新學。 | Owner | 品質 |
| F8 | 補充：沒有組字時，表格以外的鍵仍交給 App（終端機、快捷鍵）。 | Spec 002 I28 | 硬限制 |
| F9 | 補充：每鍵 p95 ≤ 16 ms。標點鍵最多多一次 `attributedSubstring`，而且只在試驗設定需要時呼叫。 | Spec 002 I17 | 硬限制 |

## 簡化審查

1. **質疑需求**：Evidence 2 有 4 句因此全錯。沒有這個功能，中文模式打不出 `，`。
2. **刪除**：
   - 不做標點候選窗（例如 `，` 之後選 `、` `《`）。
   - 不做 Ctrl／Option 組合標點、全形英數字、符號表。
   - 不改表格以外的 Shift 層鍵（`@` `#` `~` 等），它們維持現在的路徑。
   - 不刪 `all␣` 自動補的空白（Example 第 7 列）。
3. **簡化**：
   - 標點鍵在 `CompositionSession` 處理，送出的組字與標點合成一個字串，一次 `insertText`。
   - 分類（`Key.typed`）與對照表（`Punctuation.rows`）放在 `TaipoIME`，可單元測試。`main.swift` 只呼叫它們。
   - 半形一律由 Taipo 插入（Shift+, 的半形是 `,`，不是 App 收到的 `<`），不交給 App。
4. **縮短驗證週期**：PT1–PT15 是單元測試（不需要安裝輸入法）。真機只驗 PT16、PT17。
5. **自動化**：沒有新的工具。

## Behavior

1. **分類與對照表**。沒有 ⌘／⌃／⌥、不是數字鍵盤時，AppKit 回報的字元在下表「字元」欄的鍵是標點鍵（`Key.punctuation`）。排版鍵（含 `,` `.` `;` `/` `-`）照舊是注音鍵；其他字元照舊是 `.other`。

   | 按鍵 | 字元 | 全形 | 半形 | 小麥注音（大千） | macOS 內建注音 |
   | --- | --- | --- | --- | --- | --- |
   | Shift+, | `<` | `，` | `,` | `，`（`_punctuation_Standard_<`） | `，`（未驗證） |
   | Shift+. | `>` | `。` | `.` | `。`（`_punctuation_Standard_>`） | `。`（未驗證） |
   | Shift+/ | `?` | `？` | `?` | `？`（`_punctuation_?`） | `？`（未驗證） |
   | Shift+; | `:` | `：` | `:` | `：`（`_punctuation_Standard_:`） | 未驗證 |
   | Shift+' | `"` | `；` | `;` | `；`（`_punctuation_Standard_"`） | 未驗證 |
   | Shift+1 | `!` | `！` | `!` | `！`（`_punctuation_!`） | 未驗證 |
   | Shift+9 | `(` | `（` | `(` | `（`（`_punctuation_(`） | 未驗證 |
   | Shift+0 | `)` | `）` | `)` | `）`（`_punctuation_)`） | 未驗證 |
   | `[` | `[` | `「` | `[` | `「`（`_punctuation_[`） | 未驗證 |
   | `]` | `]` | `」` | `]` | `」`（`_punctuation_]`） | 未驗證 |
   | Shift+[ | `{` | `『` | `{` | `『`（`_punctuation_{` 第一個） | 未驗證 |
   | Shift+] | `}` | `』` | `}` | `』`（`_punctuation_}` 第一個） | 未驗證 |
   | `'` | `'` | `、` | `'` | `、`（`_punctuation_Standard_'`） | 未驗證 |

   - 來源：小麥注音（MIT）`Source/Data/BPMFPunctuations.txt`，2026-11-28 讀取。檔案的格式是「輸出 鍵名」；一個鍵有多個候選時取檔案中的第一個。執行時的預設是否就是第一個，沒有讀程式確認。
   - macOS 內建注音：Apple 的說明頁沒有按鍵對照表，本機 `CoreChineseEngine.framework` 的 plist 只有候選清單，沒有按鍵。這一欄要在真機確認（PT17）。
   - `[` `]` `'` 沒有按 Shift。它們不是大千的注音鍵，現在在中文模式送出原字元。本 spec 改成 `「` `」` `、`，依小麥注音的慣例。
   - 半形欄：全形有 ASCII 對應時用該字元（`，`→`,`）；沒有對應時（`「」『』、`）用按鍵本身的字元。

2. **全形**。中文模式下，標點鍵送出全形，按鍵被吃掉（不交給 App）。

3. **組字中**。正在組字時按標點鍵：送出組字區顯示的候選，緊接著送出標點，兩者合成一個字串一次送出。組字清空。
   - 沒按 ↓／↑ 時，顯示的就是第一候選。按過 ↓／↑ 時，送出反白的候選。這與 Enter、其他鍵送出相同（Spec 014）。
   - 學習規則同 Enter（Spec 008）。
   - 有段改選時依 Spec 036 Behavior 16：送出整個組字區顯示的文字（含改選的段），再接標點；段游標的位置不影響；學習與 Enter 相同。`punctuate` 與 Enter 呼叫同一個送出函式。

4. **英文模式不變**。英文模式（Spec 013）下，標點鍵交給 App，與現在相同。

5. **設定「中文模式標點用半形」**。開啟時，中文模式下所有標點鍵送出半形（Behavior 3 的組字規則不變）。預設關閉。它優先於 Behavior 6。

6. **試驗設定「英文或數字後的標點用半形」**（OD1）。設定 5 關閉、本設定開啟時：
   - 前一個字元是 ASCII 英文字母（`A`–`Z`、`a`–`z`）或數字（`0`–`9`），送半形；否則送全形。
   - 組字中，前一個字元是這次送出的候選的最後一個字元，不問 App。
   - 沒有組字時問 App。App 不回報、游標在開頭、或回報空字串時，送全形。
   - 空白、ASCII 標點、全形英數（`Ａ` `３`）、非 ASCII 字母（`é`）都不算英數。
   - 試用版預設開啟。

7. **儲存**。兩個設定存在輸入法的共用 domain（`com.unknowntpo.inputmethod.Taipo`，Spec 008 的 `DecisionSettings.sharedDefaults`）：

   | 設定 | key | 型別 | 未儲存時 |
   | --- | --- | --- | --- |
   | 中文模式標點用半形 | `punctuationHalfWidth` | Bool | `false` |
   | 實驗：英文或數字後的標點用半形 | `punctuationHalfWidthAfterASCII` | Bool | `true` |

   - 值不是 Bool、或 domain 不存在時，用「未儲存時」的值。
   - 每按一次標點鍵讀一次，所以在 Taipo App 切換後立即生效，不需要重新啟動輸入法。
   - Taipo App「設定」分頁新增「標點」區塊，放這兩個開關。

8. **表格以外的鍵不變**。`@` `#` `$` `%` `^` `&` `*` `_` `+` `=` `~` `|` `\` `` ` `` 等維持現在的路徑：組字中先送出組字，再把按鍵交給 App；沒有組字時直接交給 App。

## Stages

- **Stage 1（本 PR）**：Behavior 1–8，試驗設定預設開啟，可安裝試用。
- **Stage 2（OD1 決定後）**：選 A 時，決定預設值並把設定名稱的「實驗：」拿掉；選 B 時，刪掉 Behavior 6、PT6、PT8–PT11、PT15 的試驗部分與 key `punctuationHalfWidthAfterASCII`。

## Acceptance

### Behavior
- PT1：具名測試：`Key.typed` 把表格的 13 個字元分成 `.punctuation`；邊界另一側：`,` `.` `;` `/` `-` `a` `Z` `0` `9` 是 `.char`，nil 與兩個字元是 `.other`。`Punctuation.rows` 等於 Behavior 1 的表格。
- PT2：case file：沒有組字、試驗設定開、前一個字元是「好」時，13 個標點鍵各送出全形，按鍵被吃掉。
- PT3：case file 與具名測試：`cl3` 按 Shift+, 一次送出 `好，`；`ji3` 按 Shift+. 送出 `我。`；`a87` 按 Shift+/ 送出 `嗎？`；`cl3{Down}` 按 Shift+, 送出反白的第 2 個候選加 `，`，同一按鍵不按 ↓ 時送出 `好，`（正向對照）。
- PT4：具名測試：英文模式下 13 個標點鍵都交給 App（`consumed == false`，沒有送出）；正向對照：同一個 session 切回中文模式，Shift+, 送出 `，`。
- PT5：case file：設定 5 開啟時，13 個標點鍵各送出半形；組字中 `cl3` 按 Shift+, 送出 `好,`。
- PT6：case file：試驗設定開：`all` 按 Shift+, 送出 `all,`；沒有組字、App 回報 `l` `R` `9` 時送半形；組字送出「好」時，即使 App 回報 `l` 也送 `，`。
- PT7：具名測試：未儲存時讀到 `false`／`true`；寫入後 key `punctuationHalfWidth`、`punctuationHalfWidthAfterASCII` 存的是 Bool，再讀一致；session 每次按標點鍵都重新讀設定（切換後下一鍵就改變）。

### Failure and retry
- PT8：case file：試驗設定開，App 不回報文字時送 `，`；游標在開頭（前面沒有字）時送 `，`。
- PT9：case file：`all{Space}` 之後按 Shift+,，共送出 `all␣，`（空白不是英數）。
- PT10：case file：前一個字元是 `好`、全形 `Ａ`、全形 `３`、`é`、ASCII `,` 時，試驗設定開仍送 `，`。
- PT11：case file：試驗設定關時，App 回報 `l` 送 `，`；`all` 按 Shift+, 送出 `all，`。
- PT12：具名測試：`@` `#` `$` `%` `^` `&` `*` `_` `+` `=` `~` `|` `\` 與反引號分類為 `.other`；組字 `cl3` 後按 `.other` 送出「好」並交給 App（與現在相同）；正向對照：同一組字按 Shift+1 被吃掉並送出 `好！`。
- PT13：具名測試：domain 為 nil、或兩個 key 存的是字串時，讀到預設值；正向對照：同一 domain 存 Bool 後讀到該值。
- PT14：case file：設定 5 開、試驗設定關、前一個字元是「好」時送 `,`；設定 5 開、App 不回報文字時送 `,`。

### Budget
- PT15：具名測試：只有「沒有組字、設定 5 關、試驗設定開」時問 App（1 次）；組字中、試驗設定關、設定 5 開時都是 0 次。標點鍵不多做任何解碼。

### Observability
- PT16：[manual] 真機（文字編輯）：`cl3` Shift+, 送出 `好，`；`all` Shift+, 送出 `all,`；左 Shift 切英文後 Shift+, 送出 `<`；右 Shift 按住再按 1 送出 `！`，而且不開始錄音；在 Taipo App 打開「中文模式標點用半形」後，下一個 Shift+, 送出 `,`；終端機中沒有組字時 Shift+, 送出 `，`（若終端機不回報文字）。即時檢視（Spec 007）的「送出」列顯示含標點的字串。
- PT17：[manual] 真機：切到 macOS 內建注音，逐鍵打 Behavior 1 表格的 13 個鍵，填寫「macOS 內建注音」欄。和 Taipo 不同的列回報 Owner。

## Test plan

<!-- test-plan:start Tests/TaipoIMETests/Cases/punctuation-cases.json -->
| ID | Case | Given | Expect |
| --- | --- | --- | --- |
| PT2 | full-comma | 沒有組字，游標前是「好」；按 Shift+,（AppKit 字元 `<`） | 送出 `，` |
| PT2 | full-period | 沒有組字，游標前是「好」；按 Shift+.（AppKit 字元 `>`） | 送出 `。` |
| PT2 | full-question | 沒有組字，游標前是「好」；按 Shift+/（AppKit 字元 `?`） | 送出 `？` |
| PT2 | full-colon | 沒有組字，游標前是「好」；按 Shift+;（AppKit 字元 `:`） | 送出 `：` |
| PT2 | full-semicolon | 沒有組字，游標前是「好」；按 Shift+'（AppKit 字元 `"`） | 送出 `；` |
| PT2 | full-exclamation | 沒有組字，游標前是「好」；按 Shift+1（AppKit 字元 `!`） | 送出 `！` |
| PT2 | full-paren-open | 沒有組字，游標前是「好」；按 Shift+9（AppKit 字元 `(`） | 送出 `（` |
| PT2 | full-paren-close | 沒有組字，游標前是「好」；按 Shift+0（AppKit 字元 `)`） | 送出 `）` |
| PT2 | full-corner-open | 沒有組字，游標前是「好」；按 [（AppKit 字元 `[`） | 送出 `「` |
| PT2 | full-corner-close | 沒有組字，游標前是「好」；按 ]（AppKit 字元 `]`） | 送出 `」` |
| PT2 | full-double-corner-open | 沒有組字，游標前是「好」；按 Shift+[（AppKit 字元 `{`） | 送出 `『` |
| PT2 | full-double-corner-close | 沒有組字，游標前是「好」；按 Shift+]（AppKit 字元 `}`） | 送出 `』` |
| PT2 | full-enumeration-comma | 沒有組字，游標前是「好」；按 '（AppKit 字元 `'`） | 送出 `、` |
| PT3 | compose-comma | 打 `cl3`（組字區「好」），按 Shift+, | 一次送出 `好，`，組字清空 |
| PT3 | compose-period | 打 `ji3`（組字區「我」），按 Shift+. | 一次送出 `我。` |
| PT3 | compose-question | 打 `a87`（組字區「嗎」），按 Shift+/ | 一次送出 `嗎？` |
| PT5 | half-comma | 半形開，沒有組字，游標前是「好」；按 Shift+, | 送出 `,` |
| PT5 | half-period | 半形開，沒有組字，游標前是「好」；按 Shift+. | 送出 `.` |
| PT5 | half-question | 半形開，沒有組字，游標前是「好」；按 Shift+/ | 送出 `?` |
| PT5 | half-colon | 半形開，沒有組字，游標前是「好」；按 Shift+; | 送出 `:` |
| PT5 | half-semicolon | 半形開，沒有組字，游標前是「好」；按 Shift+' | 送出 `;` |
| PT5 | half-exclamation | 半形開，沒有組字，游標前是「好」；按 Shift+1 | 送出 `!` |
| PT5 | half-paren-open | 半形開，沒有組字，游標前是「好」；按 Shift+9 | 送出 `(` |
| PT5 | half-paren-close | 半形開，沒有組字，游標前是「好」；按 Shift+0 | 送出 `)` |
| PT5 | half-corner-open | 半形開，沒有組字，游標前是「好」；按 [ | 送出 `[` |
| PT5 | half-corner-close | 半形開，沒有組字，游標前是「好」；按 ] | 送出 `]` |
| PT5 | half-double-corner-open | 半形開，沒有組字，游標前是「好」；按 Shift+[ | 送出 `{` |
| PT5 | half-double-corner-close | 半形開，沒有組字，游標前是「好」；按 Shift+] | 送出 `}` |
| PT5 | half-enumeration-comma | 半形開，沒有組字，游標前是「好」；按 ' | 送出 `'` |
| PT5 | half-compose | 半形開；打 `cl3`，按 Shift+, | 送出 `好,` |
| PT6 | trial-compose-word | 試驗開；打 `all`（組字區 all），按 Shift+, | 送出 `all,`（前一個字元是這次送出的 `l`） |
| PT6 | trial-client-letter | 試驗開，沒有組字，游標前是 `l`；按 Shift+, | 送出 `,` |
| PT6 | trial-client-upper | 試驗開，游標前是 `R`；按 Shift+/ | 送出 `?` |
| PT6 | trial-client-digit | 試驗開，游標前是 `9`；按 Shift+. | 送出 `.` |
| PT6 | trial-compose-chinese | 試驗開，游標前是 `l`；打 `cl3`（好），按 Shift+, | 送出 `好，`（看的是「好」，不是游標前的 `l`） |
| PT8 | trial-client-silent | 試驗開，沒有組字，App 不回報游標前的文字 | 送出 `，`（退回全形） |
| PT8 | trial-start-of-text | 試驗開，游標在文件開頭（前面沒有字） | 送出 `，` |
| PT9 | trial-after-space | 試驗開；打 `all` 再按空白（送出 `all␣`），按 Shift+, | 共送出 `all␣，`（前一個字元是空白） |
| PT10 | trial-after-cjk | 試驗開，游標前是 `好` | 送出 `，` |
| PT10 | trial-after-fullwidth-letter | 試驗開，游標前是全形 `Ａ` | 送出 `，` |
| PT10 | trial-after-fullwidth-digit | 試驗開，游標前是全形 `３` | 送出 `，` |
| PT10 | trial-after-accented | 試驗開，游標前是 `é`（不是 ASCII） | 送出 `，` |
| PT10 | trial-after-ascii-punct | 試驗開，游標前是 `,`（ASCII 標點，不是英數） | 送出 `，` |
| PT11 | trial-off-client-letter | 試驗關，游標前是 `l` | 送出 `，` |
| PT11 | trial-off-compose-word | 試驗關；打 `all`，按 Shift+, | 送出 `all，` |
| PT14 | half-over-cjk | 半形開、試驗關，游標前是 `好` | 送出 `,` |
| PT14 | half-client-silent | 半形開，App 不回報文字 | 送出 `,` |
<!-- test-plan:end -->

## Mutations

2026-11-28，Stage 1 實作後，每次只改一處，執行 `swift test --filter PunctuationTests`。11 個全部被抓到，沒有存活。

| Mutation | Behavior | 抓到的測試 |
| --- | --- | --- |
| `Key.typed` 不認標點鍵 | 1 | PT1 |
| 全形改送按鍵本身 | 2 | PT2、PT3、PT4、PT6–PT12 |
| 組字中只送標點，不送組字 | 3 | PT3、PT5、PT6、PT11、PT12 |
| 組字中固定送第一候選 | 3 | PT3（↓ 的列） |
| 英文模式也轉全形 | 4 | PT4 |
| 設定 5 被忽略 | 5 | PT5、PT7、PT14 |
| 試驗判斷改為「任何字母」 | 6 | PT2、PT3、PT6、PT10、PT12 |
| 組字中也問 App | 6 | PT6、PT15 |
| 拿不到前一個字元時送半形 | 6 | PT4、PT7、PT8 |
| 試驗設定預設改為 `false` | 7 | PT7、PT15 |
| 表格以外的鍵也被吃掉 | 8 | PT12 |

## 量測

2026-11-28，Apple M1 Pro，Swift 6.3.1，debug build：

- Fail-first：stub 版本（有 `Key.punctuation`，但分類、對照表、設定都沒有實作）下，`swift test --filter PunctuationTests` 的 10 個測試與 47 個 case 全部失敗，失敗是斷言失敗，不是編譯錯誤。輸出見 `fail-first.txt`。
- 實作後：`swift test --filter PunctuationTests` 10 個測試（47 個 case）全部通過。
- 全部測試：`swift test` 第 1 次 516 個測試中 515 個通過，失敗的是 `QW32`（Qwen 語音的計時測試，本 PR 沒有改語音；load average 約 26–41），單獨重跑通過。第 2 次（21:03，load average 約 46）516 個全部通過。
- `swift run taipo-dev check-traceability`：通過（293 IDs）。`swift run taipo-dev render-test-plan --check`：通過。
- `swift build --product TaipoIMEApp`、`swift build --product TaipoSettingsApp`：成功。

## Open Decisions（待 Owner 決定）

1. **OD1 — 試驗設定「英文或數字後的標點用半形」**：Owner 試用後決定。
   - 選項 A：保留。英文詞或數字後面的標點是半形，符合英文書寫。例：打 `retry` 後按 Shift+,，得到 `retry,`；打 `p99` 後按 Shift+;，得到 `p99:`。
     - 代價：中文句子中英文詞後的標點也變半形。例：「這個 PR，我晚點看」會變成「這個 PR,我晚點看」。
   - 選項 B：拿掉。中文模式一律全形；需要半形時切英文模式，或打開「中文模式標點用半形」。例：「這個 PR，我晚點看」照打就對。
     - 代價：在中文模式打 `retry,` 要先切英文模式。
   - 不論 A 或 B：`all␣` 之後（空白）一律全形（PT9）；App 不回報文字時一律全形（PT8）。

## Non-goals

- 空白、大寫字母時候選窗消失的行為。這是送出組字的既有行為，本 spec 不改。
- 標點候選窗、Ctrl 或 Option 組合標點、符號表、全形英數字。
- 表格以外的 Shift 層鍵（Behavior 8）。
- 英文段後自動補的空白（`all␣`）。
- iOS 鍵盤（iOS 線另開；`KeyboardBridge` 只把 `.punctuation` 當一般字元插入，iOS 鍵盤目前不會產生它）。
