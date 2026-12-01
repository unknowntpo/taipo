# Spec 043：CoreML Key2Text 實驗選字（子程序）

Status: Draft（2026-12-01 I 線起草。Owner 2026-12-01 回覆「好，先照你的做法試試看吧」，採 OD1 A、OD2 新 helper、OD3 照建議；Behavior 9 的英文規則由 Stage 0 量測加入，待 Owner 試打確認）
Date: 2026-12-01
Traceability: enforced
Builds on: Spec 002（`CompositionSession`）、Spec 004（停頓後選字）、Spec 033（helper 子程序與 frame 慣例）、Spec 036（逐字改選）、Spec 039（輸入法程序內不執行模型，PR #43，未 merge）、Spec 041（Key2Text 模型，Colab 線）

## 名詞

- **Key2Text**：Spec 041 訓練的 encoder-decoder 小模型。輸入是原始按鍵字串（大千注音鍵與英文字母混打），輸出是一句中英混合文字。
- **模型資料夾**：`~/Library/Application Support/Taipo/models/key2text-int4/`，內含 5 個檔：`KeyEncoder.mlmodelc`、`SharedDecoderStep.mlmodelc`、`coreml_config.json`、`key_tokenizer.json`、`output_tokenizer.json`。不入 git。
- **helper**：`Taipo.app/Contents/Helpers/TaipoKey2TextHelper`，執行 CoreML 的子程序。
- **規則引擎**：`TaipoCore` 的 `Decoder`，每個按鍵都會執行。
- **生成候選**：helper 回傳的文字，以 `Candidate.Source.generated` 插入候選第一名。

## Intent

用 Taipo 打字的人，在設定中打開「Key2Text（實驗）」後，停頓時第一個候選換成模型轉出的整段文字。模型失敗、太慢或沒裝時，候選維持規則引擎的結果。關閉開關立即回到只用規則引擎。

日後 Stage 2（3M 乾淨語料）權重只需覆蓋模型資料夾的 5 個檔，不改程式。

## Evidence

所有量測：MacBookPro18,3（M1 Pro），2026-12-01，`int4_linear` Phase 1 權重，Greedy。Kafka 120 句是 Spec 040 Evidence 2 的自寫句（`exp/kafka-typing-eval` 的 `Tests/TaipoIMETests/Cases/kafka-domain-cases.json`，sha256 `a1c00d68…`）。

1. **Swift 與 Python 對齊**（本線量測，`taipo-key2text eval`）：整句全對 84/120，全對的句子 ID 與 Colab 線 Python CoreML（`kafka_int4_linear_beam1_cpune.json`）完全相同。
2. **延遲與記憶體**（本線量測，機器 load average 168）：
   - `cpuAndNeuralEngine`：暖機後 p50 39.5 ms、p95 86.4 ms，峰值 phys_footprint 24.4 MB，載入 111 ms。第一次載入（Neural Engine 編譯）3.6 s、峰值 60.1 MB。
   - `cpuOnly`：p50 34.8 ms、峰值 30.3 MB。
   - 同時跑 Colab 線的 `bench_coreml.swift`：p50 33.5 ms。
3. **Beam=4 不划算**（Colab 線量測，本線未重測）：87/120、p50 585 ms。Greedy：84/120、p50 34 ms。
4. **輸入法看到的不是整句**（已確認）：英文單字後按空白會送出（`CompositionSession.swift:175–196`）；buffer 超過 24 鍵會自動送出前段（`autoCommitAbove = 24`、`keepKeys = 12`）。
5. **片段輸入的準確率**（本線量測，`taipo-key2text eval-pieces*`，每個英文段與每段連續中文各自轉換後串接）：
   - 英文段也送進模型：35/120。
   - 英文段保留原字、只把中文段送進模型：**90/120**。
   - 結論：英文單字單獨送進模型會被轉成中文；中文片段單獨轉換反而比整句好。
6. **Phase 1 偽影**（Colab 線）：1M 權重偶爾在句首輸出 `- `（FineWeb2 條列符號）。
7. **CoreML 記憶體規則**（Colab 線量測）：未包 `autoreleasepool` 時中間物件累積 180–498 MB；`MLComputeUnits.all` 啟用 GPU，峰值 78.96 MB 且慢 2.85×。
8. **主程序現況**：`main` 上 `TaipoIMEApp` 仍連結 `TaipoDecision`（MLX）；Spec 039 的移除在 PR #43，未 merge。本 spec 不新增任何程序內模型。

## Example

按鍵寫法同 Spec 002，`␣` 是空白。KT001 的按鍵與正解取自上述 case file；輸出以 `taipo-key2text` 於 2026-12-01 擷取。

| 打字過程 | 送進 helper 的 buffer | 規則引擎首選是英文？ | 結果 |
| --- | --- | --- | --- |
| `consumer` 停頓 | 不送 | 是 | 首選維持 `consumer` |
| `consumer␣` | — | — | 送出 `consumer ` |
| `u␣b06d83y94` 停頓 | `u b06d83y94` | 否 | 第一個候選換成「依然卡在」 |

整句 `consumer group u b06d83y94rebalance` 的正解是「consumer group 依然卡在 rebalance」；整句送進模型得到「consumer group依然卡在rebalance」（比對時忽略空白，算全對）。若把 `consumer` 單獨送進模型，會得到 `-consumer`，這是 Behavior 9 不送英文首選的原因。

## Force Analysis

| ID | Force | 來源 | 種類 |
| --- | --- | --- | --- |
| FK1 | 輸入法程序不執行模型，也不連結 CoreML 模型程式。 | Spec 039 Intent；Owner 2026-12-01 交辦 | 硬限制 |
| FK2 | 模型失敗、太慢、沒裝時，打字照舊（fail-open）。 | Spec 039 FM3 | 品質 |
| FK3 | 按鍵不等模型。 | Spec 039 Evidence 13 | 硬限制 |
| FK4 | 換權重不改程式。 | Owner 2026-12-01（Stage 2 熱升級） | 品質 |
| FK5 | CoreML 必須包 `autoreleasepool`，不得用 `.all`。 | Evidence 7 | 硬限制 |
| FK6 | 一鍵關閉、回到規則引擎。 | Owner 2026-12-01 交辦 | 品質 |
| FK7 | 少改 G 線的 `CompositionSession` 與 H 線的 helper 協定。 | COLLAB 規則 1；跨線衝突面 | 品質 |
| FK8 | 先試用再調整。 | Owner 偏好 `try-build-over-abstract-ods` | 品味 |
| FK9 | 子程序重啟不可變成風暴。 | Spec 039 FM13 | 品質 |
| FK10 | tokenizer 與 runner 不依賴 AppKit／InputMethodKit，日後 iOS 共用。 | Owner 2026-12-01 交辦 | 品質 |
| FK11 | 模型看不到整句（Evidence 4、5）。 | 量測 | 假設已驗證 |

衝突：FK11 對 Intent。整句模式（OD1 B）準確率高，但要大改 `CompositionSession`（FK7）。Evidence 5 顯示中文片段單獨轉換可達 90/120，所以先採片段（OD1 A）加 Behavior 9。

### Solution Space

| 方案 | 說明 | 滿足 | 代價 | 結論 |
| --- | --- | --- | --- | --- |
| S0 不做 | 只用規則引擎。 | FK1–FK7 | 不能試模型 | 否決 |
| **S1 停頓後插入生成候選（OD1 A）** | 停頓 150 ms 後送 buffer；buffer 不變才插入。 | FK1–FK10 | 生成候選沒有逐字分段 | **採用** |
| S2 整句模式（OD1 B） | 空白不送出，按 Enter 才整句轉換。 | 準確率 | FK7：大改組字狀態機 | 延後，看 S1 試用結果 |
| S3 放進 `TaipoQwenHelper` | 新增一種 frame。 | 少一個子程序 | FK7、FK9：與 Qwen 同生共死 | 否決（OD2） |

## Simplification Review

1. 質疑需求：
   - Beam 搜尋：Evidence 3，延遲 17 倍只多對 3 句。刪除，只做 Greedy。
   - 上下文前綴（`<ctx>`）：需要 Swift 端 BPE encode。延後，列入 Non-goals。
   - 閒置卸載：helper 峰值 24.4 MB。開關開著就常駐，關閉時結束，不做計時卸載。
2. 刪除：helper 不做 `load` frame，模型資料夾由啟動參數傳入；只有 `convert` 一種請求。
3. 簡化：helper 重用 `VoiceHelperRuntime`（fd 處理、父程序監看）與 `VoiceHelperSpawn`，不重用 `VoiceHelperFrame`（FK7）。Key2Text 開啟時不跑 Spec 004 的選字重排，避免兩者搶第一名。
4. 縮短驗證：`taipo-key2text` CLI 直接跑 Kafka 120 句，不必安裝 App。
5. 自動化：真模型 smoke test 在模型資料夾存在時執行，否則略過。

## Behavior

1. **邊界**（FK1、FK10）：`TaipoKey2Text` 只依賴 Foundation（tokenizer、Greedy 迴圈、frame、輸出規則）。CoreML 程式在 `TaipoKey2TextCoreML`，只有 helper 與 `taipo-key2text` CLI 連結它。`TaipoIME`、`TaipoIMEApp`、`TaipoCore` 不 `import CoreML`。
2. **轉換**（FK4）：
   - 按鍵 id：`<bos>` + 每個鍵一個 id + `<eos>`，id 讀自 `key_tokenizer.json`。
   - 張量大小讀自 `coreml_config.json`。
   - Greedy：第 0 步送 `<bos>`；每步取 logits 最大的 id，略過 `<pad>`、`<bos>`、`<ctx>`、`<sep>`（0、1、3、4）；同分取較小 id；遇 `<eos>` 停止；最多 `cache_len` 步。
   - 輸出用 `output_tokenizer.json` 的 ByteLevel 對照表解碼，略過 special token，無效 UTF-8 換成 U+FFFD。
3. **長度**：按鍵超過 `enc_len − 2`（目前 158）個時不轉換（回報 `tooManyKeys`），不截斷。非可列印 ASCII 鍵回報 `unsupportedKey`。
4. **Phase 1 輸出規則**：去掉頭尾空白。按鍵不是 `-` 開頭、輸出以 `- ` 開頭時，去掉 `- `。Stage 2 權重換上後刪除這條。
5. **模型資料夾**（FK4）：helper 啟動時讀取 5 個檔。覆蓋檔案後，下一次 helper 啟動生效（關閉再打開開關，或重新登入）。
6. **CoreML 規則**（FK5）：載入、整句、每步 `prediction(from:)` 都在 `autoreleasepool` 內。運算單元只能是 `cpuAndNeuralEngine`（預設）或 `cpuOnly`，型別上沒有 `.all`。
7. **協定**：frame = 16 byte header（magic `TK2T`、版本 1、type、request id、長度）+ payload。請求 `convert`（UTF-8 按鍵，≤ 1,024 byte）；回應 `text`（f64 推論毫秒 + UTF-8 文字，≤ 4,096 byte）或 `error`（1 byte 錯誤碼）。header 先驗 magic、版本、type、長度上限。helper 收到壞 frame 即結束。
8. **helper 生命週期**（FK2、FK9）：
   - 開關打開後第一次停頓時啟動 helper，之後常駐；開關關閉時結束 helper。
   - helper 載入失敗時不結束，對每個請求回 `error`。
   - 一次只有一個請求在途；在途時再停頓，只保留最新的一個待送。
   - 期限：helper 啟動後第一個請求 15 秒（含載入），之後每個請求 2 秒。
   - 逾時、崩潰、協定錯誤：結束 helper，120 秒內不重啟，期間維持規則引擎。
9. **何時送出**（FK3、FK11）：停頓 150 ms、buffer 非空、沒有在選字、沒有鎖定段、游標不在段上，而且規則引擎首選的語言是中文。首選是英文時不送（Evidence 5）。
10. **插入**（FK2、FK7）：回應到達時 buffer 必須與送出時相同，且仍然沒有選字、鎖定段或游標。
    - 文字為空，或與目前第一名相同：不變。
    - 與另一個候選文字相同：把那個候選移到第一名（保留它的分段）。
    - 否則插入生成候選到第一名：語言中文、無修正、來源 `generated`、單一分段涵蓋整個 buffer。
11. **與 Spec 004 的關係**：Key2Text 開啟時，停頓後不跑選字重排。
12. **設定**（FK6）：`UserDefaults` 鍵 `typingExperimentalKey2Text`（布林，預設關閉），存在 `com.unknowntpo.inputmethod.Taipo` domain，變更時發 `com.unknowntpo.inputmethod.Taipo.key2textSettingsChanged`。設定 App 有開關，模型檔不齊時顯示缺少的檔名。
13. **打包**：`install-ime.sh` 建置 `taipo-key2text-helper`，複製到 `Contents/Helpers/TaipoKey2TextHelper`，ad-hoc 簽章，通過 `check-helper-signature.sh`。

## Acceptance

### Behavior
- KX1: `KeyTokenizer.encode` 對 `su3` 回傳 `<bos>`、三個鍵的 id、`<eos>`，id 與 `key_tokenizer.json` 一致。
- KX2: 158 鍵可編碼；159 鍵丟出 `tooManyKeys(159)`。
- KX3: `ByteLevelDecoder` 把 ASCII token、ByteLevel 編碼的中文 token 解回原字，略過 special token。
- KX4: `Key2TextArgmax` 略過 0、1、3、4；同分取較小 id。
- KX5: Greedy 迴圈遇 `<eos>` 停止、不含 `<eos>`；沒有 `<eos>` 時最多 `cache_len` 步。
- KX6: 輸出規則：按鍵非 `-` 開頭時去掉 `- `；按鍵 `-` 開頭時保留；沒有 `- ` 的輸出不變（正向對照）。
- KX7: `convert`、`text`、`error` frame 來回一致。
- KX8: `TaipoIME`、`TaipoIMEApp`、`TaipoCore` 的原始碼沒有 `import CoreML`，`TaipoIMEApp` 的依賴與 `TaipoIME` 的依賴都不含 `TaipoKey2TextCoreML`；`TaipoKey2TextCoreML` 有（正向對照）。
- KX9: 設定預設關閉，可在 preferences domain 來回存取。
- KX10: `insertGenerated` 在 buffer 不變時把文字插入第一名，來源 `generated`，單一分段涵蓋整個 buffer；送出時得到這段文字。
- KX11: `insertGenerated` 的文字與另一個候選相同時，移動該候選而不新增。
- KX12: 規則引擎首選是中文時 `Key2TextPolicy.shouldConvert` 為真；首選是英文時為假（同一個 session，正向對照）。
- KX26: `install-ime.sh` 依序建置 `taipo-key2text-helper`、複製到 `Contents/Helpers/TaipoKey2TextHelper`、ad-hoc 簽章、整包簽章、`check-helper-signature.sh`，之後才安裝；IME 用同一路徑找 helper。
- KX27: `TaipoIMEApp` 在最外層註冊 Key2Text 開關的 observer 並在啟動時 refresh；停頓時先問 `shouldConvert`，Key2Text 開啟時不進入選字重排。
- KX13: 真模型（模型資料夾存在時）：helper 對 KT001 的中文片段 `u b06d83y94` 回傳「依然卡在」。

### Failure and retry
- KX14: buffer 已改變、正在選字、或游標在段上時，`insertGenerated` 不變更候選。
- KX15: 文字為空或與第一名相同時，`insertGenerated` 回傳 false。
- KX16: header 的 magic、版本、type 或長度錯誤時丟出對應錯誤；超過上限的 `convert` 在寫出前丟錯。
- KX17: 模型資料夾不存在時，helper 回 `error(missingModelFiles)` 且仍在執行（第二個請求也得到同樣回應）。
- KX18: helper 被 `kill -9` 後，client 回報失敗；120 秒內不重啟；閘門過後重新啟動。
- KX19: 非可列印 ASCII 鍵丟出 `unsupportedKey`。
- KX20: 回應到達前 client 被關閉（開關關閉）時，不呼叫插入。
- KX28: helper 一直不回應時，第一個請求在期限後回報失敗並結束 helper，之後重啟閘門擋下下一個請求。
- KX29: 一個請求在途時再送兩個，較舊的待送請求得到 `superseded`，最新的一個仍會執行。
- KX30: 有鎖定段、游標回到結尾時，`insertGenerated` 不變更候選，`shouldConvert` 為假。
- KX31: 回應的 request id 不符時，視為協定錯誤並結束 helper。
- KX32: 真模型（模型資料夾存在時）：不支援的鍵與 159 鍵各得到 `unsupportedKey`、`tooManyKeys` 錯誤碼，helper 仍在執行；158 鍵可轉換。
- KX33: 回應 frame 的上限：超過 4,096 byte 的文字與長度不是 1 byte 的錯誤內容被拒絕；4,096 byte 的文字與 1 byte 的錯誤碼通過（正向對照）。
- KX34: helper 回答合法的 frame 後仍在執行；收到不合法的 frame 時以非零狀態結束。
- KX37: 超過 1,024 byte 的按鍵在送出前回報 `tooManyKeys`，helper 不結束、不關閘門；1,024 byte 照常送出（正向對照）。
- KX35: `Key2TextModelFiles.missing` 依序列出缺少的檔名，齊全時為空；預設資料夾是 `~/Library/Application Support/Taipo/models/key2text-int4`。
- KX36: 請求在途時關閉開關（`shutdown`），該請求以 `closed` 結束，helper 被結束。

### Budget
- KX21: [measure] Kafka 120 整句全對 ≥ 84（Colab 線基準）。2026-12-01 量到 84/120。指令：`swift run -c release taipo-key2text eval <模型資料夾> <kafka-domain-cases.json>`。
- KX22: [measure] 中文片段模式 ≥ 84/120。2026-12-01 量到 90/120。指令：同上，改 `eval-pieces-zh`。
- KX23: [measure] helper 暖機後 p95 ≤ 300 ms（Spec 004 D13）、峰值 phys_footprint ≤ 80 MB。2026-12-01 量到 p95 86.4 ms、峰值 24.4 MB（冷啟動 60.1 MB）。

### Observability
- KX24: [manual] 開啟開關後，`log stream --predicate 'subsystem == "com.unknowntpo.inputmethod.Taipo"'`（預設等級即可，這些行是 notice）每次插入有一行 `key2text inserted`（文字為 private）。失敗有一行含錯誤與重啟閘門狀態；同樣的失敗連續發生只記一行，成功後重新計算。
- KX25: [manual] Owner 試打：開關開啟時停頓後第一名換成模型文字；關閉後回到規則引擎。

## Stages

- **Stage 0（已完成）**：`TaipoKey2Text`、`TaipoKey2TextCoreML`、`taipo-key2text` CLI；Evidence 1、2、5。
- **Stage 1**：helper、client、`CompositionSession.insertGenerated`、設定與設定 App、單元測試。
- **Stage 2**：`install-ime.sh` 打包；向 PM 申請 `Taipo.app` 安裝檔期；Owner 試打（KX24、KX25）。

## Stage 1 紀錄（2026-12-01，MacBookPro18,3）

- 本線 mutation：Behavior 2–10、12、13 共 19 個 mutant 全部被抓到。一個 mutant 存活：observer 巢狀放進 `DecisionSettings` 的 closure，KX27 原本只檢查第 0 欄。這正是 Stage 1 實際犯過的接線 bug（commit `327df86` 修正）。KX27 改成檢查大括號深度後抓到（`bf78f5b`）。
- 獨立 verifier（Fable，commit `bf78f5b`）：PASS，`swift test` 566/566。它自己跑 60 個 mutant，37 個被抓、23 個存活。存活的大多是 Behavior 6（`autoreleasepool`）與 Behavior 8（期限、待送佇列）沒有測試，已補 KX28–KX31、KX35、KX36，並擴充 KX8、KX27。Behavior 6 只能由 KX23 的記憶體量測發現退化。
- Failure 類 15 項（KX14–KX20、KX28–KX32、KX35–KX37），Behavior 類 15 項（KX1–KX13、KX26、KX27）。
- 本線補測時發現：超過 frame 上限的按鍵原本會在 I/O 區塊內丟錯，結束正常的 helper 並關閘門 120 秒。已改為送出前拒絕（KX37）。
- CI（run 46615574142，2026-12-01）：KX28 要求 10 秒內回報逾時，但負載高的 runner 花了 27 秒。KX28、KX29、KX31、KX36 的時間界線改成 120 秒，假 helper 改成存活 600 秒。界線現在只證明 client 沒有等 helper 自己結束，不再量速度。這個 commit 只改測試，在獨立 verifier 對 `b556fd5` 的 PASS 之後。
- 已知仍存活、接受為代價：通知未送出（Behavior 12）、`client === helper` 檢查（Behavior 8）、分段結尾差一（Behavior 10）。前兩者需要啟動輸入法才測得到，列入 Owner 試打（KX24、KX25）。

## 範圍修訂草案（Decision needed，2026-12-01）

這一節是草案，等 Owner 審。Owner 決定前，上面的 Behavior 與 Acceptance 不變，程式碼也不變。

**來源。** Owner 2026-12-01 15:54 在 Colab 線 thread 回覆「Key2Text 的方向」這個問題，原文：「要把 盡量端到端都能用到模型 但要把準確率拉上來」。PM 轉述：Owner 原本期待以端到端模型為主，而不是只在停頓時插入第一個候選。

**名詞。**
- 「模型為主」：組字區顯示的文字預設來自 Key2Text。規則引擎的結果只在備援條件成立時顯示。
- 「備援」：模型不可用、太慢或被政策排除時，改用規則引擎的結果。
- 「現行形態」：本 spec 的 Behavior 9–11。停頓 150 ms 後，模型文字插入為第一個候選。

### 目標形態

1. 模型是主要輸出路徑。每次 buffer 改變並經過短暫停頓後，輸入法把整個 buffer 送給 helper，並用模型文字更新組字區。
2. 規則引擎一直在背景計算。它提供三樣東西：模型回來前先顯示的文字、備援文字、↓ 展開的候選。
3. 接點不依賴 Decision model。Key2Text 只用停頓工作項目與 `CompositionSession.deepen()`，然後呼叫 `Key2TextPolicy.shouldConvert` 與 `Key2TextHelperClient.convert`。它不讀 `DecisionState`、`DecisionCoordinator` 或 `DecisionSettings`。H 線 Spec 039 OD11 刪除 Decision model 後，`scheduleDecision` 裡 Key2Text 分支之後的程式碼整段消失，Key2Text 分支不必改。KX27 目前檢查「Key2Text 開啟時不進入選字重排」；OD11 通過後這一項要改寫成只檢查 Key2Text 的接線。

### OD4：什麼門檻才切換成模型為主

現行數字（Kafka 120 句，Greedy）：
- 整句送進模型：84/120 全對（Evidence 1）。
- 規則引擎：66/120 全對（G 線 Spec 042 原型，PM 轉述，本線未重測）。
- 片段輸入、英文段也送進模型：35/120（Evidence 5）。
- 片段輸入、英文段保留原字：90/120（Evidence 5）。

問題：模型為主時，使用者邊打邊看到模型的輸出，輸入不是整句。所以整句的 84/120 不能當唯一門檻。35/120 這個數字表示現在的權重在片段輸入下會把英文轉成中文。

建議門檻（四項都要過，全部用 `taipo-key2text` CLI 量，Greedy，`cpuAndNeuralEngine`）：

| 項目 | 評測 | 現況 | 建議門檻 |
| --- | --- | --- | --- |
| 整句全對 | Kafka 120 句，`eval` | 84/120 | ≥ 102/120（85%） |
| 片段全對，英文段也送進模型 | Kafka 120 句，`eval-pieces` | 35/120 | ≥ 96/120（80%） |
| 退步句數 | 規則引擎全對、模型不全對的句數 | 未量測 | ≤ 3/120 |
| 暖機延遲 | 同上，p95 | 86.4 ms | ≤ 100 ms |

- 「退步句數」是保護項：模型為主不能讓原本打得對的句子變錯。這一項需要規則引擎逐句的全對名單，請 G 線提供。
- Kafka 120 句是領域句。門檻另外需要一份一般中文句的評測集，句數與來源由 Colab 線（Spec 041）提議。本線不訓練模型。
- 這四個數字是本線的提議，不是量測出來的必要條件。Owner 可以調整。

**Owner 決定（2026-12-01，I 線 thread）：採 A，原話「照你建議」。** 門檻數字照上表。Owner 同日稍後對 OD5 與 OD6 回覆「yes for all」：OD5 採 A（PR #48 當作 Phase 1 merge），OD6 第 5 點採 A（按 ← 時切回規則引擎的分段）。模型為主的實作要等 OD4 的四個門檻通過，另開 spec 修訂與 PR。

選項：
- **A（建議）**：四項都過才把預設形態改成模型為主。過之前維持現行形態，開關預設關閉。
- B：只看整句全對與延遲。風險：片段輸入下英文被轉成中文。
- C：不設門檻，直接改成模型為主，靠試打調整。風險：現況 35/120，日常混打會明顯變差。

### OD5：PR #48 的定位

- **A（建議）**：PR #48 當作 Phase 1 merge。理由：開關預設關閉，行為與 `main` 相同；helper、frame、client 與打包在模型為主時全部沿用；獨立 verifier 已對 `b556fd5` 判定 PASS。模型為主另開 spec 修訂與 PR。
- B：PR #48 不 merge，先改成模型為主再一起審。代價：PR 變大，verifier 結論作廢，而且門檻還沒過。
- C：關閉 PR #48，等 Stage 2 權重。代價：試打與資料收集都要延後。

### OD6：備援、逐字改選與學習

建議的行為：

1. **模型未安裝或載入失敗**：整個輸入階段用規則引擎。設定 App 顯示缺少的檔名（現行 Behavior 13）。
2. **模型太慢**：組字區先顯示規則引擎的文字。模型在期限內回來且 buffer 未變時才換上。期限建議 200 ms（現行是第一次 15 s、之後 2 s，那是「不要結束 helper」的期限，不是顯示期限；兩者要分開）。
3. **helper 失敗**：重啟閘門期間用規則引擎（現行 Behavior 8）。
4. **政策排除**：規則引擎第一名是英文、正在選字、有鎖定段時，用規則引擎（現行 Behavior 9）。門檻的「片段全對」過了以後，「第一名是英文」這一條可以拿掉。
5. **逐字改選**：模型文字目前只有一個分段，按 ← 無法改單一詞。模型為主時這是每天都會遇到的操作，所以需要一個決定：
   - **A（建議）**：按 ← 時切回規則引擎的分段與候選（Spec 036 的行為），模型文字放棄。簡單，沿用現有程式。
   - B：helper 回傳每個輸出片段對應的按鍵範圍，讓模型文字也能分段改選。需要改模型輸出或做對齊，屬於 Colab 線與本線的共同工作。
6. **學習**：模型文字被送出時不寫入使用者字典（現行 Non-goals）。使用者用 ↓ 改選成規則引擎候選並送出時，照 Spec 036 學習。另一個收集器 spec（Owner 2026-12-01 要求）會在本機記錄「模型文字被送出」與「被改選」的次數，作為實際使用下的準確率。

### 給 Colab 線（Spec 041）的需求

- 達到 OD4 表格的四個門檻。最大的缺口是片段輸入：35/120 → 96/120。訓練資料需要包含不完整的句子與單獨的英文詞。
- 提議一份一般中文句的評測集。
- OD6 第 5 點如果選 B，模型需要輸出對齊資訊。

## Non-goals

- 整句模式（OD1 B）：S1 試用後再決定。
- Beam 搜尋、上下文前綴（`<ctx>`）、候選多筆。
- 生成候選的逐字改選（Spec 036）：生成候選只有一個分段。按 ← 時游標停在整段上，↓ 列出整個 buffer 的規則引擎候選；不會恢復規則引擎的分段。
- 學習：生成候選在第一名，Spec 036 的學習規則不學它。副作用：規則引擎原本的第一名被擠到第二名，使用者用 ↓ 選它並送出時，它會被學習（verifier 2026-12-01 觀察）。
- iOS 接入（E 線）：只保證 `TaipoKey2Text` 與 `TaipoKey2TextCoreML` 不依賴 AppKit。
- 自動下載模型。
