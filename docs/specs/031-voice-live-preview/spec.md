# Spec 031: 說話時在浮動條即時顯示暫定文字（語音即時預覽）

Status: Accepted（2026-11-23，Owner 拍板 OD1–OD8，全部採用建議值；見 Decisions）
Date: 2026-11-23
Traceability: enforced
Builds on: Spec 012（語音輸入 MVP：浮動條、按住／免持、60 秒上限、贅字過濾、紀錄規則）、Spec 030（SenseVoice 實驗旗標、`VoiceRecognizerRouter`、Z2 雙引擎不同駐、`VoicePrivacyLog`）
Amends: Spec 012 Behavior 8、W11（listening 狀態多了暫定文字）、「簡化審查」第 2 點與 Non-goals（「不做串流」「串流辨識」；本 spec 只加預覽，定稿仍是整段離線辨識）；Spec 030 Non-goals（「不修改 `Voice.swift` 的浮動條互動協定」「不修改 `MicrophoneRecorder.swift`」「不做串流邊講邊出字 UI」）。修改範圍見 Behavior 5、8、9。

## 名詞

- **暫定文字（preview text）**：錄音期間對「目前已錄到的音訊」辨識出的文字。只顯示在浮動條，從不送進 App。
- **定稿文字（final text）**：放開右 Shift（免持時再點一下）後，對整段錄音辨識出的文字。沿用 Spec 012 流程送出。
- **預覽推論（preview inference）**：產生一次暫定文字的一次辨識呼叫。
- **定稿推論（final inference）**：產生定稿文字的那一次辨識呼叫。
- **尾段視窗（tail window）**：預覽推論只取的「最後 W 秒」音訊。
- **時點（tick）**：排程觸發一次預覽推論的時刻。
- **快照（snapshot）**：錄音中讀出的目前已錄音訊，不停止錄音。
- **FIFO（first in, first out，先進先出）**：`VoiceRecognizerRouter` 依請求到達順序執行的閘門。
- **s2twp**：OpenCC 簡體轉台灣正體（含台灣慣用詞）的轉換設定（Spec 030 OD1）。
- **RTF（real-time factor，即時率）**：辨識耗時 ÷ 音訊長度。
- **MER（mixed error rate，中英混合錯誤率）**：中文以字、英文以詞計的錯誤率。
- **VAD（voice activity detection，語音活動偵測）**：判斷音訊哪一段有人聲的模型或規則。
- **IMK marked text（組字區文字）**：InputMethodKit 以 `setMarkedText` 顯示在游標處、帶底線、尚未送出的文字。

## Intent

Owner 用語音輸入時，說話的同時浮動條只有波形，看不到已說的內容。Owner 2026-11-23 回報（大意）：說話的同時，浮動條沒有即時顯示已經說的內容，感覺跟期待不符。

本 spec 的可觀察結果：選用 SenseVoice 時，錄音中每隔約 0.4 秒，浮動條顯示到目前為止說的話（暫定文字）。放開後照 Spec 012 流程產生定稿文字並插入游標處。暫定文字從不插入。

Owner 同時提到（大意）：SenseVoice 感覺很快，但準確度不高。準確度不在本 spec 範圍（見 Non-goals）。

## Evidence

1. **SenseVoice 單次推論很快**（`vcore-exp3b-sensevoice-logits-report-2026-11-23.md` §4，2026-11-23 18:45–19:00，M1 Pro，4 執行緒，load average 23–42）：ONNX Runtime 推論中位數 49.8 ms（32–78 ms），sherpa-onnx 解碼中位數 52.0 ms。樣本為 10 句 Tier 1 公開短句（logits 27–89 格；格為模型輸出的時間步）。
2. **SenseVoice RTF**（`vcore-exp2-candidates-report-2026-11-23.md` §結論，高負載 load average 136）：RTF 0.017–0.027。推論：重跑 60 秒整段約 1.0–1.6 秒；重跑 8 秒約 0.14–0.22 秒。
3. **SenseVoice 冷載入**（Spec 030 Evidence 4）：0.50–0.57 秒。第一次預覽推論會觸發按需載入。
4. **Breeze 太慢，無法重跑**（Spec 012 W4；Exp 2）：Breeze q5_0 每句 p50 1.31 秒，RTF 0.30–0.49。推論：whisper 固定以 30 秒視窗編碼，每次預覽推論至少約 1.3 秒，且會讓定稿等待一次完整推論。
5. **真串流 Zipformer MER 不合格**（`vcore-exp1-tier1-report-2026-11-23.md`，commit `55a9fe5`）：`zipformer-int8-greedy` 在 `common_voice_zh_tw` MER 19.50%（Breeze 8.44%、SenseVoice 8.88%），`ascend_test` 23.77%，`ascend_mixed` 24.62%，三者皆 `FAIL_STOP_LOSS`。首 token p50 21–55 ms，常駐約 400 MB。
6. **偽串流的先例**（`vcore-exp0-report-2026-11-23.md` §5 推薦 #2）：SenseVoice 非自回歸，可「VAD 休止符切段 + 長段用滑動窗顯示草稿」。Silero VAD 約 2 MB；本機是否已有此檔未確認，本 spec 不使用。
7. **路由器有 FIFO 閘門**（commit `9246820`，`Sources/TaipoVoice/VoiceRecognizerRouter.swift`）：`refresh` 與 `transcribe` 依序排隊。若每個預覽推論都排進這個佇列，定稿推論可能排在多個預覽推論後面。
8. **sherpa-onnx 推論不能中途中止**（`Sources/TaipoVoice/SenseVoiceRecognizer.swift`）：`OfflineSenseVoiceBackend.transcribe(samples:)` 在序列 queue 上同步執行。一次推論開始後只能等它結束。
9. **錄音器沒有讀取中途音訊的介面**（`Sources/TaipoIME/Voice.swift` `VoiceRecorder`）：只有 `start`、`stop`、`cancel`。

## Example

情境：Owner 在 TextEdit，語音輸入開啟，實驗旗標選 SenseVoice（已載入）。句子沿用 Spec 012 Example 已公開的「這個 API 的 timeout 有點 short」。下列暫定文字為**示意**，不是實際擷取的辨識結果（依 Spec 012／030 隱私規則，本 spec 不收錄真實辨識文字）。耗時取自 Evidence 1、2。

| 時間（自錄音開始） | 已錄音訊 | 事件 | 浮動條 |
| --- | --- | --- | --- |
| 0.0 s | 0 | 按住右 Shift 0.3 秒後開始錄音 | 準備中（灰色細條＋脈衝，W16） |
| 0.4 s | 0.4 s | 第 1 次預覽推論（全段 0.4 s，約 50 ms） | 波形，無文字（結果為空） |
| 0.8 s | 0.8 s | 第 2 次預覽推論 | 波形＋「這個」 |
| 1.2 s | 1.2 s | 第 3 次預覽推論 | 波形＋「這個 API 的」 |
| 1.6 s | 1.6 s | 第 4 次預覽推論 | 波形＋「這個 API 的 timeout」 |
| 2.0 s | 2.0 s | 第 5 次預覽推論 | 波形＋「這個 API 的 timeout 有點 short」 |
| 2.1 s | 2.1 s | 放開右 Shift | 轉圈＋「辨識中…」（Spec 012 不變） |
| 約 2.2 s | — | 定稿推論（全段 2.1 s）→ s2twp → `FillerFilter.clean` → `insertText` | 淡出 |

長句（免持說 30 秒）：第 21 次以後的預覽推論只取最後 8 秒（尾段視窗，OD3 建議值），每次成本固定在約 0.14–0.22 秒（推論，Evidence 2），浮動條顯示「…」加最後一段文字。放開後定稿推論仍跑完整 30 秒。

## Force Analysis

Context：Spec 012 浮動條、Spec 030 SenseVoice 實驗後端、Spec 032（規劃中）可能改用 ONNX Runtime 直接執行 SenseVoice。

| ID | Force | 來源 | 類型 | 需 Owner |
| --- | --- | --- | --- | --- |
| FC1 | 說話時要看到已說的內容。 | Owner 2026-11-23 回報（大意） | 品質 | — |
| FC2 | 暫定文字只顯示，絕不插入 App；插入的永遠是定稿文字。 | Spec 012 Behavior 5；暫定與定稿可能不同 | 硬限制 | — |
| FC3 | 定稿延遲不得明顯變差：放開到送字仍要接近 Spec 030 Z11（p50 ≤ 400 ms、p95 ≤ 700 ms）。 | Spec 030 Z11 | 品質 | 是（OD6 數字） |
| FC4 | Breeze 與 SenseVoice 永不同駐；預覽不可繞過路由器。 | Spec 030 Z2、commit `9246820` | 硬限制 | — |
| FC5 | 定稿推論不可排在一串預覽推論後面。 | Evidence 7、8 | 硬限制 | — |
| FC6 | 錄音期間 CPU 負載要有上限；60 秒長句的每次成本不可隨音長成長。 | Evidence 2；IME 與前景 App 共用 CPU | 品質 | 是（OD6 數字） |
| FC7 | 預覽不綁定 sherpa-onnx API；換成直接用 ONNX Runtime 時預覽不需改寫。 | 任務需求；Exp 3-B 結論 | 品質 | — |
| FC8 | 暫定文字不寫入任何 log、`VoiceReport` 或即時檢視。 | Spec 012 Behavior 9、Spec 030 Behavior 7 | 硬限制 | — |
| FC9 | 不在游標處用組字區顯示語音狀態。 | Spec 012 Behavior 8（Electron 中組字區不顯示、收不到文字） | 品味＋事故 | 是（OD1） |
| FC10 | 浮動條不要抖動：寬度在同一次錄音內不忽大忽小，文字不閃爍出現又消失的贅字。 | 推論（Owner 對浮動條外觀有明確品味，見 Spec 012 W19） | 品味（假設） | 是（OD8） |
| FC11 | 不新增模型或下載。 | Spec 030 Non-goals；本任務規則 | 硬限制 | — |

衝突：FC1（更新越頻繁越好）與 FC3、FC5、FC6（推論次數越多，CPU 與定稿等待越多）互相拉扯。本 spec 以「固定間隔＋最多一個在途＋尾段視窗」分開處理，不合成一個分數。

Problem：在不改定稿流程、不增加模型的前提下，錄音中以有上限的 CPU 成本，在浮動條顯示暫定文字；放開後定稿等待最多增加一次尾段預覽推論的時間。

### Solution Space

| 方案 | 說明 | 滿足 | 取捨／變差 | 判定 |
| --- | --- | --- | --- | --- |
| S0 空設計 | 維持 Spec 012：只有波形。 | FC2–FC11 | FC1 不滿足 | 否決 |
| S1 固定間隔重跑（主要方案） | 每 0.4 秒對已錄音訊（超過 W 秒只取尾段）重跑目前引擎，結果顯示在浮動條；最多一個在途，忙時跳過。 | FC1、FC2、FC4、FC5、FC7、FC9、FC11 | FC3：定稿最多多等一次尾段推論；FC6：CPU 隨間隔與 W 而定 | **採用** |
| S1' S1 但每次重跑整段 | 不設尾段視窗。 | 同 S1 | FC6 變差：60 秒時每次約 1.0–1.6 秒，FC3 定稿最多多等 1.6 秒 | 否決 |
| S2 VAD 切段 | 以 Silero VAD 在休止符切段，已結束的段落凍結，只重跑最後一段。 | FC1、FC6 較佳 | FC11 違反（需新模型）；多一套切段狀態；段界可能切斷詞 | 延後（Non-goal；尾段視窗不足時再議） |
| S3 IMK marked text（OD1 選項 b） | 暫定文字以組字區顯示在游標處。 | FC1 較佳（視線不離游標） | FC9 違反；FC2 風險：部分 App 在失焦時把組字區文字當成已送出；與注音組字互相干擾；取消時要清除 | 否決（OD1 建議 a） |
| S4 真串流 Zipformer 預覽＋SenseVoice 定稿（選項 c） | Zipformer 逐 chunk 出字，放開後 SenseVoice 定稿。 | FC1、FC6 很好 | FC11 違反；兩模型同駐約 400＋680 MB；MER 19.5–24.6%，暫定與定稿差異大，放開時文字大幅跳動（FC10） | 否決 |
| S5 Breeze 也預覽（選項 d） | Breeze 模式同樣重跑。 | FC1 | FC3、FC6 嚴重變差：每次至少約 1.3 秒（Evidence 4），定稿最多多等 1.3 秒，Spec 012 W8 p50 ≤ 1.5 秒無法維持 | 否決（OD4 建議：Breeze 不預覽） |

Pattern：S1 是「latest-wins 取樣（latest-wins sampling）」：生產者固定節奏產生請求，消費者忙碌時丟棄而不排隊，畫面永遠顯示最新完成的結果。

## Simplification Review

1. **質疑需求**
   - 暫定文字：FC1，Owner 要。
   - 尾段視窗：FC6、FC3。浮動條最寬 560 pt、字型 12 pt，扣掉 ✕ 與波形約可放 35–40 個中文字；中文語速約每秒 4–5 字，所以 8 秒音訊已足夠填滿浮動條（推論）。更早的內容反正看不到。
   - 最多一個在途：FC5。
   - 寬度不縮：FC10。若 Owner 不在意可刪。
   - 預覽摘要 log：FC8 的可觀察面＋Budget 量測來源。
2. **刪除**
   - 刪除 VAD 切段與「凍結段落」（S2）：尾段視窗已讓成本固定。
   - 刪除暫定文字的「已確定／未確定」雙色顯示。
   - 刪除 Breeze 預覽（S5）與 marked text（S3）。
   - 刪除獨立的預覽開關：預覽跟著 SenseVoice 實驗旗標（OD5 建議）。
   - 刪除「辨識中」狀態顯示暫定文字：放開後照 Spec 012 顯示轉圈（OD7 建議）。
   - 刪除每次預覽推論的 log：改為每次錄音一筆摘要。
3. **簡化**
   - 預覽與定稿共用同一個「samples → text」辨識介面，不新增模型介面（FC7）。
   - 預覽結果與定稿走同一套後處理（引擎內的 s2twp＋`FillerFilter.clean`），顯示不另做規則。
   - 排程沿用 `VoiceSession` 注入的 `schedule` 與 `now`，測試可控時間。
4. **縮短驗證週期**：排程、跳過、尾段視窗、過期結果、Z2 互斥全部以假錄音器、假辨識器（可控延遲）、可控時鐘做單元測試；真機只驗 J22 與 Budget。
5. **自動化**：Budget 以新增的量測指令重播 Tier 1 公開 WAV（不含 `private/`），模擬即時餵入，輸出 p50／p95 與 CPU。

## Behavior

1. **啟用條件**（FC3、FC6、OD4、OD5）：只在「語音輸入」開啟、且目前選用的引擎為 SenseVoice 時預覽。選用 Breeze 時不做任何預覽推論，浮動條與 Spec 012 完全相同。
2. **排程**（FC1、FC6）：錄音開始（`beginRecording`）後，每隔間隔 I（OD2，建議 400 ms）觸發一次預覽時點。第一次時點在錄音開始後 I。放開、免持再點一下、60 秒上限、Esc、✕、其他按鍵、失焦時立即停止排程。
3. **最多一個在途，忙時跳過**（FC5、FC6）：時點到達時若已有預覽推論在途，該時點直接跳過，不排隊、不補跑。
4. **尾段視窗**（FC6）：預覽推論的輸入是錄音器目前的音訊快照。快照長度 ≤ W 秒（OD3，建議 8 秒）時取全部；> W 秒時只取最後 W 秒。定稿推論永遠用完整錄音。
5. **顯示**（FC1、FC10）：
   - 暫定文字經 `FillerFilter.clean` 後顯示在浮動條 listening 狀態：左 ✕、波形、文字一行。
   - 文字超出時截掉開頭並以「…」開頭，最新的字永遠可見。尾段視窗生效後一律以「…」開頭。
   - 浮動條寬度在同一次錄音內只增不減，上限 560 pt（沿用錯誤訊息上限）。
   - 暫定文字為空時，浮動條與 Spec 012 相同（只有波形）。
   - 波形照 Spec 012 W13、W17 繼續更新，不因預覽而停。
6. **暫定文字只顯示、不插入**（FC2、FC9）：錄音中不呼叫 `insertVoiceText`，也不呼叫 `setMarkedText`（錄音開始時送出既有組字照 Spec 012 Behavior 1）。放開後插入的文字只來自定稿推論。
7. **過期結果丟棄**（FC2）：預覽推論回來時，只有「同一次錄音仍在錄音中」才更新浮動條。錄音已結束、已取消或已開始下一次錄音時，結果直接丟棄，不呼叫 `showVoiceBar`。
8. **路由與互斥**（FC4、FC5、FC7）：
   - 預覽推論經過 `VoiceRecognizerRouter`，只使用當下選用的引擎；絕不為了預覽載入另一個引擎。
   - 路由器只在閘門空閒時接受預覽請求；閘門忙碌（refresh、定稿或另一個預覽）時立即回報「跳過」，不進 FIFO 佇列。
   - 定稿請求照 commit `9246820` 的 FIFO 排隊。因為預覽從不排隊，定稿最多等待一個在途的預覽推論。
   - 預覽推論失敗時不改用其他引擎（Spec 030 Z7 fail-closed）。
   - 預覽只依賴「16 kHz mono `[Float]` → `String`」介面，不引用 sherpa-onnx 型別。Spec 032 換成直接執行 ONNX Runtime 時，只換引擎實作。
   - 目前 `SpeechRecognizer` 只有 `transcribe`。預覽需要路由器上另一個入口（例如「預覽，忙碌時回報跳過」），讓路由器分辨預覽與定稿；確切 API 由實作決定。
9. **錄音器快照**（FC1、FC6；Amends Spec 030 Non-goal）：錄音器新增「讀取目前已錄音訊、不停止錄音」的能力（可只回傳最後 N 個樣本）。快照不消耗、不改變之後 `stop()` 回傳的完整音訊。音訊仍只在記憶體，不寫入磁碟。
10. **SenseVoice 生命週期**（FC3、FC4；Spec 030 OD2=A）：第一次預覽推論觸發按需載入（約 0.5 秒）；載入期間的時點依 Behavior 3 跳過。預覽推論與定稿推論同樣重設 120 秒閒置計時器。
11. **紀錄與隱私**（FC8）：
    - 預覽推論不寫每次一筆的 `recognitionEvent`。目前 `SenseVoiceRecognizer.runLocked` 每次呼叫都寫一筆；實作需讓預覽呼叫不寫這筆（移到路由器或以參數抑制）。
    - 每次錄音結束（定稿、取消或失敗）時寫一筆 `VoicePrivacyLog` 摘要，只含非內容欄位：`backend`、`event=preview_summary`、執行次數、跳過次數、預覽推論耗時 p50／max（ms）、最大視窗秒數、錯誤次數。
    - 暫定文字不寫入 log、`VoiceReport`、即時檢視（Spec 007）或任何檔案。
12. **定稿流程不變**（FC2、FC3）：放開後的轉圈、10 秒逾時、錯誤 2 秒、空結果不送、`FillerFilter.clean`、`insertText` 全部照 Spec 012／030。等待在途預覽推論的時間計入 10 秒逾時。

## Acceptance

測試計畫：case file 為 `Tests/TaipoIMETests/Cases/voice-preview-cases.json`，內容渲染在本節最後的「Test plan」。`Tests/TaipoIMETests/VoicePreviewTests.swift` 以 `@Test(arguments:)` 迭代它（J2、J3、J4、J5 的邊界兩側），並以具名測試單元測試 `VoiceSession` 的排程、跳過、尾段視窗與過期結果（假錄音器、假辨識器、可控時鐘）。`Tests/TaipoVoiceTests/VoicePreviewRouterTests.swift` 測 `VoiceRecognizerRouter` 的預覽准入、Z2 互斥與引擎中立（J1、J7、J8、J11–J13、J21）。

### Behavior
- J1：具名測試：引擎為 SenseVoice 時，錄音中依時點呼叫預覽推論；引擎為 Breeze 時預覽推論次數為 0，浮動條狀態序列與 Spec 012 W11 相同（正向對照：同一段假錄音在 SenseVoice 下次數 > 0）。
- J2：具名測試：排程邊界：錄音開始後 I − 1 ms 尚未觸發、I 時觸發第 1 次；放開、Esc、✕、其他按鍵、60 秒上限之後不再觸發。
- J3：具名測試：最多一個在途：假辨識器延遲 > I 時，在途期間的時點被跳過且之後不補跑；延遲 < I 時每個時點都執行（邊界兩側各一）。
- J4：具名測試：尾段視窗：快照為 W 秒時輸入為全部樣本；W 秒＋1 個樣本時輸入為最後 W 秒的樣本；定稿推論的輸入為完整錄音。
- J5：具名測試：顯示：暫定文字經 `FillerFilter.clean`（「嗯 這個」顯示「這個」）；空暫定文字時浮動條為純 listening 波形；文字超寬時保留結尾並以「…」開頭；同一次錄音內寬度不縮小；波形在有暫定文字時仍更新。
- J6：具名測試：暫定文字只顯示：假辨識器預覽回傳「甲」、定稿回傳「乙」時，錄音中 `insertVoiceText` 呼叫次數為 0、不呼叫 `setMarkedText`；放開後插入「乙」（正向對照：定稿文字確實送出）。
- J7：具名測試：路由器預覽准入：閘門空閒時預覽執行；閘門忙碌時預覽立即回報跳過且不進佇列；定稿在一個在途預覽之後執行，前面沒有其他預覽。
- J8：具名測試：引擎中立：以只實作「samples → text」的假引擎（不連結 sherpa-onnx）驅動整個預覽流程，J1–J7 的行為相同。

### Failure and retry
- J9：具名測試：放開後才回來的預覽結果被丟棄，浮動條維持 recognizing（正向對照：錄音中回來的結果有更新浮動條）。
- J10：具名測試：Esc、✕、其他按鍵或失焦取消後回來的預覽結果不呼叫 `showVoiceBar`，浮動條維持 hidden。
- J11：具名測試：預覽推論拋錯（含按需載入失敗）時，浮動條不顯示錯誤、保留上一個暫定文字、排程繼續；放開後定稿照 Spec 030 Z7 顯示錯誤或成功送字；整個過程不呼叫 Breeze 的載入或辨識。
- J12：具名測試：放開時有預覽推論在途：定稿等它結束後才執行，最終插入定稿文字；在途預覽加定稿超過 10 秒時照 Spec 012 顯示「辨識逾時」、不送字。
- J13：具名測試：錄音中切換實驗旗標：切到 Breeze 後預覽推論次數不再增加；切回 SenseVoice 後預覽恢復；任何時刻兩引擎不同時載入（沿用 Z2 的事件順序檢查）。
- J14：具名測試：免持錄音到 60 秒自動結束時，定稿輸入為完整 60 秒樣本，而預覽最後一次輸入只有 W 秒。
- J15：具名測試：第二次錄音開始時浮動條不顯示第一次的暫定文字，寬度從 Spec 012 初始寬度開始。
- J16：具名測試：錄音器快照不影響 `stop()`：錄音中取快照數次後，`stop()` 回傳的樣本與不取快照時相同；`cancel()` 後快照為空。

### Budget
- J17：[measure] 預覽更新延遲（說出的音訊被錄到 → 浮動條顯示含該段的暫定文字）：建議 p50 ≤ 500 ms、p95 ≤ 900 ms（推論，OD6）。M1 Pro，SenseVoice 已載入，Tier 1 公開 WAV 以即時速度餵入。指令：`swift run -c release taipo-asr-preview --wav-dir <Tier 1 公開 WAV 目錄>`（新 target；為了不改 Spec 029 已驗證的 `Sources/taipo-asr/`，未做成 `taipo-asr` 的子指令）。
- J18：[measure] 錄音期間 CPU：60 秒錄音內輸入法程序與 SenseVoice 子程序 `TaipoVoiceHelper` 的 CPU 合計，平均建議 ≤ 150%（1.5 核）、尖峰 ≤ 400%（推論，OD6）。子程序 CPU 含存活子程序（`proc_pid_rusage`）與已回收子程序（`RUSAGE_CHILDREN`）。注意：以 Exp 2 高負載 RTF 推算，8 秒視窗每 0.4 秒一次約 140–220%（4 執行緒），會超過 150%；Exp 2 是在 load average 136 下量測，實際值須以本指令確認，超標時先調大 I 或縮小 W。另需：60 秒時單次預覽推論耗時與 10 秒時相差 ≤ 20%（尾段視窗有效）。指令同 J17，加上 `--helper <子程序路徑>`（Spec 033 C21），另以 `/usr/bin/time -l` 交叉檢查。
  - Amended by Spec 033 OD8 (2026-11-24)：原定義只計輸入法程序（bench 程序）。子程序模式實測：合計平均 130.0%、1 秒尖峰 169.5%；預覽 142.8→137.0 ms（95.9%），通過（1 輪，2026-11-24 11:10–11:12，load 5.81→5.09，原始碼同 `0afa0a6`，MacBookPro18,3，報告 `vcore-spec033-stage2-report-2026-11-24.md`）。
- J19：[measure] 定稿延遲退化：同一批 5 秒內句子，預覽開啟相對關閉，放開到送字 p50 增加建議 ≤ 50 ms、p95 增加建議 ≤ 200 ms，且仍滿足 Spec 030 Z11（推論，OD6）。
- J20：[measure] 記憶體：預覽開啟時單次語音期間，同一時刻輸入法程序與子程序 `TaipoVoiceHelper` 的 `phys_footprint` 合計峰值仍 ≤ Spec 030 Z10 的 850 MB（不用 RSS）。前置條件：`decisionModelEnabled = 0`，且該輸入法程序自啟動後沒有載入過 decision model；開啟時的合計只記為觀察值。只能取得各自峰值時，以兩者相加作為上界判定。指令同 J17，加上 `--helper <子程序路徑>`。
  - Amended by Spec 033 OD8 (2026-11-24)：原定義為整個 bench 程序的峰值 RSS。子程序模式實測：長錄音取樣最大和 498.0 MB；上界 625.6 MB（本程序 22.3 ＋ 子程序 603.3），通過（1 輪，同 J18 的條件）。

以下兩次實測在 Spec 033 之前，J18、J20 只量單一程序，保留為歷史紀錄。

實測（2026-11-23，`swift run -c release taipo-asr-preview --wav-dir <common_voice_zh_tw> --files 10`，MacBookPro18,3（M1 Pro），SenseVoice int8 4 執行緒，I = 0.4 s、W = 8 s；`common_voice_zh_tw` 前 10 句 ≤ 5 s 公開 WAV，即時速度餵入；每句預覽開／關各一次、交錯執行；長句為這 10 句接成 60 s）。兩輪：第 1 輪 22:44–22:46，未 commit 的工作樹（基於 `3af24ea`），load average 77→15；第 2 輪 22:48–22:50，commit `ba3e718`，load average 18→14。同機有另一個驗證 agent 在跑，數字可信度：中低（偏保守，負載高時推論變慢）。

| ID | 量測 | 第 1 輪 | 第 2 輪 | 目標 | 判定 |
| --- | --- | --- | --- | --- | --- |
| J17 | 預覽更新延遲 p50／p95（ms，每 10 ms 音訊一點，n = 3498） | 259／443 | 265／449 | ≤ 500／≤ 900 | 通過 |
| J18 | 60 s 錄音平均 CPU／1 s 尖峰（bench 程序，代表 IME 程序） | 127%／163% | 131%／181% | ≤ 150%／≤ 400% | 通過 |
| J18 | 單次預覽耗時：近 59 s ÷ 近 10 s | 137／143 ms（96%） | 141／163 ms（87%） | 相差 ≤ 20% | 通過 |
| J19 | 定稿延遲 開 − 關 p50／p95（ms，n = 10） | +1.2／+111.7 | −18.4／+2.1 | ≤ +50／≤ +200 | 通過 |
| J19 | 預覽開時定稿 p50／p95（ms） | 82／210 | 67／140 | Z11 ≤ 400／≤ 700 | 通過 |
| J20 | 峰值 RSS（MB，整個 bench 程序） | 627 | 584 | ≤ 850 | 通過 |

限制：CPU 是 bench 程序的 `getrusage`，含模擬的 30 Hz 音量更新，不含真實麥克風與 AppKit 繪製；J18 尖峰以 1 s 視窗計。第 1 輪另以 `/usr/bin/time -l` 交叉檢查：138.5 s 實際時間、109.2 s user、最大 RSS 658 MB（含定稿與預熱）。J19 每邊只有 10 句，p95 等於最大值，受單次抖動影響大。

重測（2026-11-24，commit `420cea4`，工作樹 clean，同一指令 `.build/release/taipo-asr-preview --wav-dir <common_voice_zh_tw> --files 10`，MacBookPro18,3（M1 Pro））。開始條件：1 分鐘 load ≤ 6（02:49:30 輪詢為 5.30）；兩輪實際 load：第 1 輪 02:49:43–02:52:02，1 分鐘 load 6.0→10.1→7.8；第 2 輪 02:52:02–02:54:20，7.8→8.7→10.4（同機其他 agent 仍有工作）。實測：

| ID | 量測 | 第 1 輪 | 第 2 輪 | 目標 | 判定 |
| --- | --- | --- | --- | --- | --- |
| J17 | 預覽更新延遲 p50／p95（ms，n = 3498） | 263.6／447.6 | 260.8／443.0 | ≤ 500／≤ 900 | 通過 |
| J18 | 60 s 錄音平均 CPU／1 s 尖峰 | 129.1%／174.3% | 131.2%／180.1% | ≤ 150%／≤ 400% | 通過 |
| J18 | 單次預覽耗時：近 59 s ÷ 近 10 s | 138.9／150.4 ms（92.3%） | 154.3／137.4 ms（112.3%） | 相差 ≤ 20% | 通過 |
| J19 | 定稿延遲 開 − 關 p50／p95（ms，n = 10） | −0.1／+32.1 | −6.9／−24.8 | ≤ +50／≤ +200 | 通過 |
| J19 | 預覽開時定稿 p50／p95（ms） | 78.9／138.6 | 71.2／112.6 | Z11 ≤ 400／≤ 700 | 通過 |
| J20 | 峰值 RSS（MB，整個 bench 程序） | 613.5 | 624.6 | ≤ 850 | 通過 |

### Observability
- J21：具名測試：每次錄音結束寫一筆 `preview_summary`，欄位只有 Behavior 11 所列；不含暫定文字、定稿文字、音訊或家目錄絕對路徑；預覽推論不產生 `recognitionEvent`；`VoiceReport` 與即時檢視不含暫定文字（正向對照：`VoiceReport.text` 仍為定稿文字）。
- J22：[manual] Owner 真機：在 TextEdit、Claude Desktop、瀏覽器輸入框各說 3 句（含一段 20 秒以上免持），錄音中浮動條出現暫定文字；放開前游標處沒有任何文字；放開後插入定稿文字。以 `log stream --level info --predicate 'subsystem == "com.unknowntpo.inputmethod.Taipo" AND category == "voice"'` 看到 `preview_summary`，且紀錄中沒有辨識文字。
  - J22 步驟（Owner）：
    1. 在 Taipo 設定開啟「語音輸入」與 SenseVoice 實驗旗標，確認 SenseVoice 檔案已安裝。
    2. 在終端機執行上面的 `log stream` 指令並保持開啟。
    3. 在 TextEdit、Claude Desktop、瀏覽器輸入框各按住右 Shift 說 3 句短句；其中一次改用免持（點一下右 Shift 開始，說 20 秒以上，再點一下結束）。
    4. 錄音中確認：浮動條在波形右側出現文字，約每 0.4 秒更新；長句時以「…」開頭；浮動條寬度不縮小。
    5. 放開前確認游標處沒有任何文字；放開後確認只顯示轉圈，接著插入定稿文字。
    6. 在 log 確認每次錄音有一行 `event=preview_summary`，且沒有任何辨識文字。
    7. 關閉 SenseVoice 實驗旗標（改回 Breeze），再說 1 句：浮動條只有波形，log 的 `preview_summary` 為 `runs=0`。
  - J22 結果（2026-11-23 23:50–23:53，Asia/Taipei，安裝自 `c4fd661`）：PASS。
    - Owner 真機目視：步驟 3–5、7 都符合預期。
    - log（主 session 以過濾器擷取，只留 ASCII `key=value`，中文只記字數）：5 筆 SenseVoice `preview_summary`，`runs` 12–56、`errors=0`、`max_window_s` 最大 8.00；1 筆 Breeze `preview_summary runs=0`。
    - 唯一含中文的一行在模型載入前，沒有 `key=value`。`voice` category 中可能含中文的只有 `error shown:`，來源是 `Voice.swift` 的固定錯誤字串（`麥克風無法使用`、`辨識失敗`、`辨識逾時`），不是辨識文字（推論，未看原文）。
    - 第一筆錄音 `max_ms=1210.3`、`skips=3`，包含冷啟動載入（`event=load ms=1066.8`）。之後 `max_ms` 176–330。

### Test plan

<!-- test-plan:start Tests/TaipoIMETests/Cases/voice-preview-cases.json -->
| ID | Case | Given | Expect |
| --- | --- | --- | --- |
| J2 | before-first-tick | 免持錄音開始後 0.399 s（I − 1 ms） | 預覽推論 0 次 |
| J2 | at-first-tick | 免持錄音開始後 0.4 s（I） | 預覽推論 1 次 |
| J3 | delay-below-interval | 預覽延遲 0.39 s（< I），錄音 2.0 s | 5 個時點都執行，跳過 0 次 |
| J3 | delay-above-interval | 預覽延遲 0.41 s（> I），錄音 2.0 s | 執行 3 次（0.4、1.2、2.0 s），跳過 2 次，不補跑 |
| J4 | window-exact | 快照 128000 樣本（W = 8 s） | 預覽輸入為全部 128000 樣本，不加「…」 |
| J4 | window-plus-one | 快照 128001 樣本（W 秒＋1） | 預覽輸入為最後 128000 樣本，文字以「…」開頭 |
| J5 | filler-removed | 預覽回傳「嗯 這個」 | 浮動條顯示「這個」 |
| J5 | only-filler-is-empty | 預覽回傳「嗯」 | 浮動條只有波形（文字為空） |
| J5 | empty-is-plain-waveform | 預覽回傳空字串 | 浮動條只有波形（文字為空） |
<!-- test-plan:end -->

## Decisions（Owner 於 2026-11-23 拍板）

- OD1：只在浮動條顯示暫定文字（選項 a）。不用 IMK marked text。
- OD2：更新間隔 I = 400 ms。
- OD3：尾段視窗 W = 8 秒。
- OD4：Breeze 模式不預覽。
- OD5：預覽跟著 SenseVoice 實驗旗標，不另設開關。
- OD6：採用建議值：J17 p50 ≤ 500 ms、p95 ≤ 900 ms；J18 平均 ≤ 150%、尖峰 ≤ 400%；J19 p50 增加 ≤ 50 ms、p95 增加 ≤ 200 ms。實測超標時，先調大 I 或縮小 W，再回報 Owner。
- OD7：放開後只顯示轉圈，不保留暫定文字。
- OD8：同一次錄音內浮動條寬度只增不減。

以下保留原始選項與理由，供追溯。

## Open Decisions（已拍板，見上方 Decisions）

1. **OD1 — 顯示位置**：
   - 選項 a（建議）：只在浮動條顯示。理由：Spec 012 已因 Electron 問題離開組字區；暫定文字不可能被誤送出。
   - 選項 b：IMK marked text 顯示在游標處。理由：視線不離游標。風險：部分 App 失焦時把組字區文字當成送出（違反 FC2）、與注音組字衝突、Electron 中曾不顯示。
2. **OD2 — 更新間隔 I**：300 ms／**400 ms（建議）**／500 ms。300 ms 讓 CPU 增加約 1/3；500 ms 文字感覺較慢（推論）。
3. **OD3 — 尾段視窗 W**：6 秒／**8 秒（建議）**／12 秒。8 秒約可填滿浮動條（推論，見簡化審查 1）。
4. **OD4 — Breeze 模式**：
   - 建議：不預覽，浮動條與 Spec 012 相同。
   - 替代：以 ≥ 2 秒間隔預覽，接受定稿最多多等約 1.3 秒（違反 Spec 012 W8）。
5. **OD5 — 啟用範圍**：
   - 建議：預覽跟著 SenseVoice 實驗旗標，不另設開關。
   - 替代：在「實驗功能」區塊另加「說話時顯示文字」開關（預設開或關由 Owner 定）。
6. **OD6 — Budget 數字**：J17（p50 ≤ 500 ms、p95 ≤ 900 ms）、J18（平均 ≤ 150%、尖峰 ≤ 400%）、J19（p50 ＋50 ms、p95 ＋200 ms）。以上皆為推論建議值，需 Owner 確認或改寫。
7. **OD7 — 放開後到送字之間**：
   - 建議：照 Spec 012 顯示轉圈與「辨識中…」，暫定文字消失。
   - 替代：保留最後一個暫定文字（淡色）加轉圈，定稿後淡出。
8. **OD8 — 浮動條寬度（FC10）**：
   - 建議：同一次錄音內寬度只增不減。
   - 替代：寬度隨文字長度即時變化（較簡單，但可能抖動）。

## Non-goals

- 提升 SenseVoice 準確度（例如 Spec 032 規劃的使用者詞加權解碼）。
- 真串流模型（Zipformer、Paraformer）與 VAD 切段（S2）；尾段視窗不足時另開 spec。
- Breeze 模式的預覽（OD4 建議）。
- 用暫定文字取代或加速定稿推論；增量 encoder 快取。
- 改變按住／免持、60 秒上限、贅字清單、逾時或錯誤顯示。
- 新增或下載任何模型；執行 `scripts/install-ime.sh`。
- iOS。
