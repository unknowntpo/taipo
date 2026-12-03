# Spec 044：打字紀錄（本機收集按鍵位置、時間與選字結果）

Status: Draft（2026-12-01 I 線起草。Owner 2026-12-01 在 I 線 thread 要求「幫我用 swift 在 app 弄一個吧」，並選了目的：衡量 Key2Text、收集訓練資料、出錯時直接看細節。欄位與預設值是本線的提議，等 Owner 試用後調整。）

Date: 2026-12-01
Traceability: enforced
Builds on: Spec 007（Inspector）、Spec 043（Key2Text，PR #48）

疊在 Spec 043（PR #48）之上：需要記錄 Key2Text 的回應是否被採用。

## 名詞

- 「紀錄」：一個 JSON 物件，佔紀錄檔的一行。
- 「紀錄檔」：`~/Library/Application Support/Taipo/traces/typing-YYYY-MM-DD.jsonl`，一天一個檔案。
- 「鍵位」：macOS 的硬體 key code。它代表鍵在鍵盤上的位置，不是字元。
- 「標記」：使用者按 Control+Option+F，表示「剛才這句有問題，請看」。
- 「secure input」：macOS 在密碼欄位啟用的模式（`IsSecureEventInputEnabled()`）。

## Intent

Owner 打字時，輸入法在本機記下每個按鍵的鍵位與時間、每次送出時的候選與選擇，以及 Key2Text 的回應。之後可以：

1. 用數字衡量 Key2Text 有沒有幫助（模型文字被送出幾次、被改選幾次）。
2. 取得「按鍵 → 最後送出的文字」的配對，作為日後訓練資料的來源。
3. Owner 遇到問題時按一個鍵標記，agent 直接讀那一句的紀錄，Owner 不必口頭描述。

## Evidence

1. **現有的 Inspector 不夠用**（已讀 `Sources/TaipoIME/Inspector.swift`）：`InspectorEvent` 有按鍵字串與候選，沒有鍵位，也沒有每個鍵的時間。它用 `DistributedNotificationCenter` 送到設定 App，不落地成檔案。
2. **網頁收不到這些資料**（Owner 現有的打字練習頁）：網頁只收到組字事件與倒退鍵。候選、選了第幾個、Key2Text 是否介入，只存在輸入法裡。
3. **Key2Text 目前只寫一行 log**（`Sources/TaipoIMEApp/main.swift`），內容標成 private，事後讀不到。
4. **紀錄可以還原打字內容**：鍵位序列加上輸入法就能重組出文字。PM 2026-12-01 規定：照語音資料同樣處理。

## Example

以下是假資料，不是真實紀錄。Owner 打 `fu4`、停頓、模型文字插入、按 Enter 送出，然後按 Control+Option+F：

```
{"v":1,"kind":"key","ts":1800000000100,"code":3,"mods":0,"composing":false}
{"v":1,"kind":"key","ts":1800000000260,"code":32,"mods":0,"composing":true}
{"v":1,"kind":"key","ts":1800000000410,"code":21,"mods":0,"composing":true}
{"v":1,"kind":"key2text","ts":1800000000620,"keys":"fu4","text":"企鵝","helperMs":41.5,"inserted":true}
{"v":1,"kind":"key","ts":1800000001300,"code":36,"mods":0,"composing":true}
{"v":1,"kind":"commit","ts":1800000001300,"keys":"fu4","text":"企鵝","rows":[{"text":"企鵝","source":"generated"},{"text":"起額","source":"lexicon"}],"chosen":0,"how":"key","rest":""}
{"v":1,"kind":"flag","ts":1800000002500,"keys":"","text":"","rows":[]}
```

`swift run taipo-trace summary` 對這個檔案只輸出數字，例如 `commits 1 first 1 later 0 other 0`。

## Force Analysis

- FP1（hard limit，PM 2026-12-01）：紀錄不進 repo，不寫進 log、PR、spec 或給 PM 的訊息。
- FP2（hard limit，Evidence 4）：預設關閉。只有 Owner 手動開啟才記錄。
- FP3（hard limit）：secure input 啟用時不記錄。
- FP4（hard limit，PM 2026-12-01）：不記錄語音文字與錄音。
- FP5（quality，Owner 2026-12-01）：能衡量 Key2Text：需要模型的回應、是否插入、最後送出的是哪一個候選。
- FP6（quality，Owner 2026-12-01）：能當訓練資料來源：需要按鍵字串與最後送出的文字成對。上傳到 Colab 或 Google Drive 屬於 Colab 線，每次都要 Owner 同意；本 spec 不上傳。
- FP7（taste，Owner 2026-12-01 原話大意：出錯時用嘴巴形容很難，用收集的方式，agent 就知道講的是哪一個、細節是什麼）：Owner 一個動作就能指出「這一句」，agent 能讀到那一句的細節。
- FP8（quality）：記錄不能拖慢打字。按鍵路徑上不做檔案 I/O。
- FP9（quality）：磁碟用量有上限。
- FP10（quality，Spec 043 FK）：紀錄的型別與讀寫不依賴 AppKit／InputMethodKit，方便測試，也方便 iOS 日後共用。
- FP11（assumption）：agent 平常只看數字就夠判斷 Key2Text 的效果；只有被標記的句子才需要看內容。

衝突：FP5、FP6、FP7 都要內容；FP1、FP2 要限制內容外流。解法是內容只留在本機檔案，讀取分兩條路：數字摘要（預設），以及只輸出被標記句子的指令。

### Solution Space

- 不做（null）：繼續靠 Owner 口頭描述與網頁紀錄。不滿足 FP5、FP6、FP7。
- 擴充 `InspectorFeed` 並在設定 App 落地成檔案：沿用現有管道。代價：設定 App 必須開著才收得到；按鍵內容會經過 `DistributedNotificationCenter`，同一台機器上的其他程序可以收聽（違反 FP1 的精神）。
- **輸入法直接寫本機檔案（採用）**：資料不離開輸入法程序。滿足 FP1–FP10。
- 網頁加上 `event.code`：收不到候選與 Key2Text，而且資料存在 claude.ai。不滿足 FP1、FP5。

## Simplification Review

1. 質疑需求：
   - 每個鍵的放開時間（key up）：沒有 Force 需要，而且 `recognizedEvents` 沒有訂閱 keyUp。刪除。
   - 字元（`characters`）：鍵位加修飾鍵已經足夠，送出時另有按鍵字串。刪除。
   - 前景 app 名稱：沒有 Force 需要，而且增加隱私面。刪除。
   - 候選分數、編輯距離：Inspector 已經有，除錯時可以開 Inspector。刪除，只留文字與來源。
   - 焦點離開時的送出（`commitComposition`）與語音送出：前者沒有選擇行為，後者違反 FP4。不記錄。
2. 刪除：不做自動清除舊檔、不做匯出、不做設定 App 內的檢視畫面。Owner 刪除資料夾即可。
3. 簡化：一種紀錄型別加 `kind` 欄位，不為四種紀錄各定義型別。一天一個檔，超過上限就停寫，不做輪替。
4. 縮短驗證週期：所有規則都在 `TaipoIME` 的純 Swift 型別裡，用假資料測。
5. 自動化：只有 `taipo-trace` 一個 CLI。

## Behavior

1. **開關**（FP2）：`typingTraceEnabled` 存在共用 preferences domain，預設關閉。設定 App 有一個開關與說明文字。開關改變時用 `DistributedNotificationCenter` 通知輸入法。輸入法只在開關開啟時建立 `TypingTraceRecorder`；關閉時關檔並釋放。沒有 recorder 就沒有任何紀錄。
2. **按鍵紀錄**（FP5、FP8）：輸入法收到每個 keyDown 時，在交給 router 之前記一筆 `key`：鍵位、修飾鍵位元（Shift 1、Control 2、Option 4、Command 8）、當時 buffer 是否非空、毫秒時間。寫檔在背景佇列。
3. **送出紀錄**（FP5、FP6）：按鍵、滑鼠或切換英文的 Shift 輕按造成送出時記一筆 `commit`：送出前的按鍵字串、送出的文字、送出後剩下的按鍵字串（`rest`；輸入法只送出前段時不為空）、送出前最多 8 個候選（文字與來源）、送出的文字在候選中的位置（不在候選中時為空）、`key`／`mouse`／`shift`。位置為空的常見情況：標點鍵送出「文字加標點」、英文加空白、選了第 9 個以後的候選。
4. **Key2Text 紀錄**（FP5）：helper 成功回應時記一筆 `key2text`：送出的按鍵字串、模型文字、helper 耗時、是否插入為第一個候選。
5. **標記**（FP7）：開關開啟時，Control+Option+F 記一筆 `flag`：當時的按鍵字串、組字區文字與候選。標記寫入時，輸入法吃掉這個鍵並顯示一個短暫的「記」。標記沒有寫入時（Behavior 6），不顯示「記」，這個鍵照常交給 app。開關關閉時這個組合鍵也照常交給 app。
6. **secure input**（FP3）：`IsSecureEventInputEnabled()` 為真時，任何紀錄都不寫。判斷在按鍵當下，不在寫檔當下。只要有一個鍵在 secure input 下按下，從那個鍵到下一個「在 secure input 之外開始新 buffer」的鍵為止，所有紀錄都不寫，因為 `commit`、`flag`、`key2text` 都帶著整個 buffer。Key2Text 的回應能不能記錄，在送出按鍵字串給 helper 時決定，不在回應回來時決定。
7. **檔案**（FP1、FP9）：資料夾權限 0700，檔案權限 0600；已經存在而權限較寬的資料夾與檔案，在開檔時收緊。一天一個檔。recorder 關閉後不再寫入。單一檔案達到 8 MB 後停止寫入當天的紀錄；重新啟動後仍計入已有的大小。`.gitignore` 排除 `typing-*.jsonl`。
8. **摘要**（FP1、FP11）：`taipo-trace summary` 只輸出數字：按鍵數、送出數（第一名、其他名次、非候選；按鍵字串為空的送出不計）、Key2Text 回應數、插入數、模型文字被送出數、插入後被改選數（判斷方式：模型文字插入後，下一次送出的按鍵字串相同時，送出的文字以模型文字開頭算「被送出」，否則算「被改選」；按鍵字串不同則兩者都不算）、按鍵間隔的中位數與 p90（只算組字中、2 秒以內的間隔）、標記數、每個鍵位的次數與間隔中位數。輸出不含按鍵字串與文字。
9. **讀被標記的句子**（FP7）：`taipo-trace flagged` 輸出每個標記，以及它之前最近一次的送出。這是唯一輸出內容的指令。agent 只在 Owner 要求看標記的句子時執行它，而且不把輸出貼進 log、PR、spec 或給 PM 的訊息。
10. **不外送**（FP1、FP4）：紀錄只寫檔。不經過 `InspectorFeed`、不寫 `os.Logger`、不走網路。語音插入的文字不經過 recorder。
11. **讀檔容錯**：不是 JSON 的行、版本不是 1 的紀錄會被略過。

## Acceptance

### Behavior

- KP1: 開關預設關閉，可在指定的 preferences domain 來回切換；型別錯誤的值視為關閉；預設資料夾是 `~/Library/Application Support/Taipo/traces`。
- KP2: `key` 紀錄只有 `v`、`kind`、`ts`、`code`、`mods`、`composing` 六個欄位；`ts` 是毫秒；一筆紀錄一行。
- KP3: `commit` 紀錄有按鍵字串、文字、最多 8 個候選，以及文字在候選中的位置；不在候選中時位置為空。
- KP4: `key2text` 紀錄有按鍵字串、模型文字、helper 耗時與是否插入，編碼後解碼相等。
- KP5: Control+Option+F 是標記鍵；單獨的 F、只有 Control、多了 Shift、其他鍵位都不是。
- KP9: 摘要正確計算按鍵數、各類送出數、Key2Text 的回應／插入／被送出／被改選數、間隔中位數與 p90、每個鍵位的統計；超過 2 秒的間隔與開始新 buffer 的鍵之前的間隔不計，剛好 2 秒要計；模型文字原本就是規則引擎候選、或後面加了標點時算「被送出」；按鍵字串不同或為空的送出不算。
- KP11: `flagged` 把每個標記配上它之前最近一次的送出；之前沒有送出時為空；沒有標記時結果為空。
- KP13: 輸入法只在開關開啟時建立 recorder，而且只建立一處；secure input 的判斷接到 `IsSecureEventInputEnabled()`；observer 與第一次 refresh 在最外層；按鍵在 router 處理前記錄，送出用按鍵前的狀態；Key2Text 紀錄的 `inserted` 是實際結果，能否記錄在送出時決定；標記鍵只在寫入時被吃掉；Shift 輕按的送出有記錄；語音插入的路徑不碰 recorder；關於紀錄的 log 只有固定的兩行。

### Failure and retry

- KP6: secure input 啟用時不建立檔案也不寫任何紀錄；關閉後同一個呼叫會寫入（正向對照）。
- KP7: 檔案權限 0600、資料夾權限 0700；不同日期寫到不同檔案。
- KP8: 檔案達到上限後不再變大；還放得下的紀錄會寫入（正向對照）；新的 recorder 會計入檔案已有的大小。
- KP10: 摘要的輸出不含紀錄裡的按鍵字串、文字或來源名稱，只由小寫字母、數字、`_`、`-`、`.` 與空白組成。
- KP12: 讀檔時略過不是 JSON 的行與其他版本的紀錄，保留其餘；不是紀錄檔的檔案與不存在的資料夾不會出錯。
- KP14: `TypingTrace.swift` 不使用網路、`InspectorFeed`、`Logger`、`print` 或子程序；唯一的通知是不帶內容的開關變更；只有一個寫檔呼叫；`.gitignore` 排除 `typing-*.jsonl`。
- KP19: 有鍵在 secure input 下按下的 buffer，即使 secure input 之後結束，它的 `key`、`key2text`、`flag`、`commit` 都不寫；下一個 buffer 會寫（正向對照）；buffer 中途進入 secure input 也一樣。
- KP20: 已存在的 0755 資料夾與 0644 檔案在寫入後變成 0700 與 0600。
- KP21: `record` 對沒寫入的紀錄回傳 false，對寫入的回傳 true。
- KP22: `close` 之後的紀錄不寫入，檔案不變大；`close` 之前的有寫入（正向對照）。
- KP23: `taipo-trace` 收到 `--dir=<路徑>`、未知旗標、缺少 `--dir` 路徑、重複 `--dir` 或多餘參數時 fail-closed（結束碼 2），絕不回落讀取真實 `traces` 資料夾；`--dir <路徑>` 與無參數合法子指令正常通過（正向對照）。

### Budget

- KP15: [measure] 開關開啟時，`record` 在呼叫端執行緒的耗時 p95 低於 0.1 ms（只做一次 secure input 查詢與一次佇列派送）。安裝後用 Instruments 或計時 log 量。
- KP16: [measure] 一天 8 MB 的上限大約是 10 萬個按鍵紀錄；Owner 試用一天後回報實際檔案大小。

### Observability

- KP17: [manual] 開關切換時，`log stream --predicate 'subsystem == "com.unknowntpo.inputmethod.Taipo"'` 出現 `typing trace on` 或 `typing trace off`，不含任何按鍵或文字。
- KP18: [manual] Owner 試用：開啟開關、打幾句、按 Control+Option+F 看到「記」；`swift run taipo-trace summary` 的按鍵數與送出數大致符合；在密碼欄位打字後按鍵數不增加。

## Stages

- **Stage 1**：`TypingTrace.swift`、`taipo-trace` CLI、輸入法與設定 App 接線、單元測試。
- **Stage 2**：向 PM 申請 `Taipo.app` 安裝檔期；Owner 試用（KP15–KP18）。

## Stage 1 紀錄（2026-12-01）

- 本線 mutation：16 個 mutant 全部被抓到（預設開啟、移除 secure input 判斷、檔案與資料夾權限、移除大小上限、上限不計已有大小、位置恆為空、標記鍵位、間隔上限、標記不配對、不檢查版本、輸入法忽略 secure input、時間單位、候選不設上限、摘要洩漏來源名稱、所有日期寫同一檔）。
- 獨立 verifier（commit `3b56e67`）：FAIL。沒有發現內容外送的路徑。三個主要缺陷已修：
  - secure input 只在每次呼叫時判斷，所以在 secure input 下打的 buffer 可能在它結束後被 `commit` 寫出。現在以 buffer 為單位排除（Behavior 6、KP19）。
  - 已存在的資料夾與檔案權限不會收緊。現在開檔時收緊（KP20）。
  - 摘要用候選的來源判斷「模型文字被送出」，在模型文字原本就是規則引擎候選、或加了標點時算錯。現在比對文字（Behavior 8、KP9）。
- 同一輪修掉的小缺陷：標記鍵在 secure input 下會顯示「記」但沒寫入；Shift 輕按的送出沒有記錄；`close` 之後還能寫；`taipo-trace --dir` 少了路徑時會讀真實資料夾（現在以狀態 2 結束，這一項沒有自動測試）；`commit` 加上 `rest` 欄位，因為輸入法只送出前段時 `keys` 是整個 buffer。
- verifier 指出 KP9 與 KP14 的測試沒有證明驗收文字；兩者已補強。
- 本線第二輪 mutation：22 個 mutant，20 個被抓到，1 個是編譯錯誤，1 個存活（大小上限差 1 byte，已補邊界測試）。
- 第二次獨立 verifier（commit `64c5260`）：PASS。完整 `swift test` 594/594；35 個 mutant 抓到 23 個。沒有發現在 secure input 下或開關關閉時寫入內容的路徑。它列出的低嚴重度項目尚未修，留待 Owner 試用後一起處理：
  - KP14 的禁用字串清單不夠嚴（`debugPrint`、`fputs`、`import Network` 不會讓測試失敗）。正式程式碼沒有這些呼叫。
  - secure input 結束且 buffer 為空時，第一次按 Control+Option+F 不會寫入，要按第二次。
  - ~~`taipo-trace` 不認得 `--dir=<路徑>` 這種寫法，會改讀真實資料夾。~~（2026-12-01 已修為 fail-closed 結束碼 2，見 KP23。）
  - `typingTraceEnabled` 被設成整數 1 時會視為開啟。
  - 摘要的「以模型文字開頭」規則在輸入法只送出前段時會算成「被改選」。
  - 滑鼠與 Shift 輕按的送出路徑只有來源文字檢查，沒有行為測試。
- 已知限制，接受為代價：執行中刪除資料夾後，當天的紀錄會遺失；日期以本機時區計算。
- 測試全部使用假資料。本線沒有讀任何真實紀錄檔。

## Non-goals

- 上傳、匯出、與 Colab 線共用資料：屬於 Colab 線，每次都要 Owner 同意。
- key up、按住時間、字元、前景 app、候選分數。
- 自動清除舊檔與檔案輪替。
- 焦點離開時的送出、語音輸入。
- iOS 接入：只保證型別不依賴 AppKit。
- 設定 App 內的紀錄檢視畫面。
