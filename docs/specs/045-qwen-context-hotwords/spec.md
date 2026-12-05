# Spec 045：Qwen3-ASR 個人熱詞（`context` 提示詞）

Status: Accepted（2026-12-03，Owner 核准 OD1=A、OD2=A、OD3=A；2026-12-04 修訂：Owner 核准 Option 1「start bigger on macOS, shrink later」，新增 per-model `supportsPromptContext` 閘門、macOS `Qwen3-ASR-1.7B` 4-bit 選項與 `previewOutcome` 靜音裁剪；2026-12-05 修訂：Owner 核准雙層尾段回吐防護 `HW17`＋`HW18`）
Date: 2026-12-05
Traceability: enforced
Builds on: Spec 010（本機使用者資料隱私與路徑慣例）、Spec 012（語音輸入）、Spec 030（`VoicePrivacyLog` 與實驗旗標）、Spec 033（子程序框協定與生命週期）、Spec 034（`TaipoQwenHelper`、協定版本 2、`QwenModelFiles` 與記憶體／延遲上限）、Spec 037（iOS 跨平台純 Swift 邊界）

## Intent

Owner 在本機使用 Qwen3-ASR 語音輸入時，實機辨識錯誤主要集中在專有名詞、產品名稱、人名與中英混說同音字，而非聲紋問題。本 spec 讓使用者在設定畫面維護一份本機個人熱詞清單，透過既有 `TaipoQwenHelper` 子程序傳入 `Qwen3ASRModel.generate(audio:context:language:)` 的系統提示詞，以零額外權重記憶體與零訓練成本立即改善專有名詞與同音字辨識。

可觀察結果：
- Owner 在設定畫面的 Qwen3-ASR 區塊編輯個人熱詞並按「套用熱詞」，熱詞存到本機 `~/Library/Application Support/Taipo/voice-hotwords.txt` 並通知輸入法。
- 當所選模型具備熱詞提示詞能力（`supportsPromptContext == true`，即 `Qwen3-ASR-1.7B` 4-bit）時，下次啟動 `TaipoQwenHelper`（或在熱詞實質變更後自動卸載重啟）會將格式化後的熱詞字串經協定版本 2 `load` 框送進子程序，並帶入每次 `model.generate(audio:context:language:)`；當所選模型為 `0.6B`（`supportsPromptContext == false`）時，一律送出空字串 `""` 且編輯熱詞不觸發重啟（FH7、HW13）。
- 當熱詞清單為空，或模型不支援提示詞熱詞（`0.6B`）時，送出空字串 `""`，與既有提示詞逐位元組相同。
- 熱詞屬個人資料，絕不寫入系統紀錄、錯誤訊息、CLI 輸出或子程序輸出，亦不上傳。
- 熱詞資料層與格式化邏輯為純 Swift（僅依賴 Foundation 與 `TaipoVoiceHelperProtocol`，不碰 `AppKit`／`InputMethodKit`／`SwiftUI`），可直接編譯進 iOS。

## Evidence

1. **個人化優先順序（2026-12-03 獨立稽核結論）**：等位寬條件下，語音蒸餾（Stage 1.5）在 `ascend_mixed` 幾乎持平；實機麥克風錯誤主要是專有名詞、詞彙與同音字。將熱詞傳入 Qwen3-ASR `context` 零權重開銷、零訓練，為語音個人化第一優先。
2. **`mlx-audio-swift` 0.2.1 原生支援（讀程式碼，commit `ff174ab2`）**：
   - `Qwen3ASRModel.generate`（`Sources/MLXAudioSTT/Models/Qwen3ASR/Qwen3ASR.swift:1355-1365`）直接接受 `context: String = ""` 參數，`TaipoQwenHelper/main.swift:89` 已呼叫此直接多載，無須升級相依套件。
   - `buildPromptText`（lines 1167–1187）將 `context` 原樣插入 `<|im_start|>system\n\(systemContext)<|im_end|>\n` 後再送 `tokenizer.encode(text:)`；函式庫本身不截斷長度。
   - `mergeAudioFeatures`（lines 1030–1038）尋找第一個 `<|audio_pad|>` token 位置並由此連續寫入音訊特徵；若 `context` 含 `<|audio_pad|>`、`<|im_end|>` 等特殊標記會破壞對話輪次或錯位音訊特徵。
3. **協定版本 2 先例（讀程式碼，HEAD `573b28d`）**：Spec 034 Stage 5 已在維持 `qwenVersion = 2` 且不改動 `transcribe`/`text`/`error`（保留 `QW8` 與零拷貝 PCM 路徑）的前提下擴充 `QwenLoadRequest`。
4. **跨平台邊界（讀程式碼，`iOS/project.yml`）**：iOS 專案直接以 `APPLICATION_EXTENSION_API_ONLY: YES` 編譯 `Sources/TaipoCore`、`Sources/TaipoVoiceHelperProtocol` 與 `Sources/TaipoIME`。
5. **2026-12-04 實測與交叉驗證（`Qwen3-ASR-0.6B-4bit` vs `Qwen3-ASR-1.7B-4bit`）**：
   - `TaipoQwenHelper`（`mlx-audio-swift` 0.2.1）與獨立 Python 參考實作 `mlx-qwen3-asr==0.4.4` 送出的提示詞與 token ID 逐一吻合官方 `chat_template.json`，兩者在 `0.6B-4bit` 上同樣重現系統提示詞前綴回吐（例如 `"Kafka, Consumer, taipo"` 在句首英文詞或靜音雜訊下輸出 `'Kafka, Consumer, taipo输入法。'` / `'Kafka, Consumer, taipo.'`，且 14 種提示詞格式均無法兼顧召回與零回吐）。
   - 同批合成語料在 `moona3k/mlx-qwen3-asr-1.7b-4bit`（decoder 4-bit + `audio_tower` 8-bit，`quantization_config.json`）下，帶 `"Kafka, Consumer, taipo"` 時句內熱詞與一般英文 `typo` 皆正確分辨且無句首/尾段靜音回吐；僅純靜音／純雜訊未經 `QwenSpeechGate` 裁剪時仍可能回吐。註：合成 `say` 拼接片段 `my_taipo_trail1.5s` 顯示 `1.7B` 對 0.2s 前後靜音填充較敏感（零熱詞回吐，但 0.2s 填充下拼接英文 `typo` 可能漏詞，0.1s 填充則穩定輸出 `taipo`）。
   - 同步發現 `Qwen3ASRRecognizer.previewOutcome` 先前只檢查 `QwenSpeechGate.decide(samples).passes`，未將樣本切到 `decision.range` 就把未裁剪的 8 秒尾窗送進 `previewTranscribe`。
   - 2026-12-04 實機量測（`MacBookPro18,3`、Release `TaipoQwenHelper`、`load1 = 11.75–11.92`、`proc_pid_rusage`）：`0.6B-4bit` 穩態／峰值 `phys_footprint` 868.2 / 930.0 MB、p50 145.4 ms；`1.7B-4bit` 穩態／峰值 `phys_footprint` 1,514.0 / 1,580.0 MB（`footprint -p` 1,384 / 1,507 MiB）、p50 226.1 ms。Owner 核准 macOS「先大後小」策略：將 macOS `1.7B` 實驗上限放寬至峰值 ≤ 1,800 MB（≥ 16 GB Apple Silicon），`0.6B` 嚴格維持 Spec 034 QW20 ≤ 1,300 MB。

6. **2026-12-05 實機尾段回吐診斷與重現（`Qwen3-ASR-1.7B-4bit`）**：
   - Owner 實機語音測試在真實語句尾端出現整串熱詞回吐。以合成語音加上真實底噪（`-45` 至 `-35 dBFS`）與 30 ms 按鍵聲重現 75+ 次 `1.7B-4bit` 推論後確認：含真實語音之單段 0/48 回吐，但純雜訊／按鍵聲切片 24/24（100%）原樣回吐整串熱詞（五種提示詞格式皆無法消除，且空白／換行分隔會讓 `typo → Taipo` 召回退化）。
   - 根因為 `QwenSpeechGate` 缺少孤立脈衝剔除（30 ms 放鍵聲把裁剪邊界拉過數秒靜音）、分段過濾僅檢查單一框格 `.contains(true)`（超過 10 秒時會切出純雜訊＋按鍵聲的第二段）、以及短錄音（`< 1.0 s`）分支忽略相對門檻。改以 Layer 1（80 ms 孤立脈衝剔除、每段 ≥ 80 ms 語音、短錄音保留相對門檻）加 Layer 2（`TaipoQwenHelper` 端確定性原樣熱詞回吐偵測與空 `context` 原音訊重解，8/8 純雜訊重解為獨立語氣詞 `嗯。` 後歸零）形成縱深防禦。

## Force Analysis

| ID | Force | 來源 | 類型 |
| --- | --- | --- | --- |
| FH1 | 熱詞以 `context` 注入須零額外權重開銷：`0.6B-4bit` 嚴格維持 Spec 034 QW20 峰值上限（≤ 1,300 MB）；macOS `1.7B-4bit`（2026-12-04 Owner 核准「先大後小」，≥ 16 GB Apple Silicon）峰值 `phys_footprint` 上限放寬至 ≤ 1,800 MB（實測 1,580 MB 峰值 / 1,514 MB 穩態）。 | Evidence 1、Evidence 5、Spec 034 QW20 | 硬限制 |
| FH2 | 任何使用者輸入的字元都不得注入 Qwen 特殊標記（`<|...|>`、`<asr_text>`）而破壞 `buildPromptText` 或 `mergeAudioFeatures`。 | Evidence 2 | 硬限制 |
| FH3 | 必須有明確位元組上限且在完整詞邊界截斷，避免誤貼長文拖慢 prefill 或超過協定 `maxLoadPayload`。 | Evidence 2、Spec 034 QW22/QW24 | 硬限制 |
| FH4 | 熱詞與 `user.json` 同級：只留本機、不寫入任何 log／錯誤訊息／網路。 | Spec 010、Spec 030 Z12、Spec 034 QW27 | 硬限制 |
| FH5 | 資料與格式化層須純 Swift（無 `AppKit`/`InputMethodKit`），保持 iOS 可移植性。 | Evidence 4、Spec 037 | 硬限制 |
| FH6 | 不破壞 `QW8` 的 `transcribe`/`text`/`error` 逐位元組相容性；熱詞未變更時不無故重啟熱子程序。 | Evidence 3、Spec 034 QW8/QW23 | 品質 |
| FH7 | `0.6B-4bit` 絕不可送入非空 `context`（防系統提示詞前綴回吐）；熱詞注入僅在具備能力之模型（`1.7B-4bit`）生效，且 `previewOutcome` 須裁剪前後靜音。 | Evidence 5（2026-12-04 實測） | 硬限制 |

## Example

以下輸入與輸出均為示意詞表，非使用者私人資料：

| 步驟 | 輸入／狀態 | 系統行為與結果 |
| --- | --- | --- |
| 1. 使用者輸入 | `voice-hotwords.txt` 內容：`# 專案詞\nTaipo\nQwen3-ASR, Kubernetes，飯糰、taipo\nBad<\|audio_pad\|>Token` | `VoiceHotwords.format` 去除註解、空白、重複與特殊標記，輸出 `context = "Taipo, Qwen3-ASR, Kubernetes, 飯糰, Bad Token"`（49 UTF-8 bytes，`truncated = false`）。 |
| 2. 啟動子程序 | `TaipoQwenHelper` 尚未啟動 | `1.7B`（`supportsPromptContext == true`）：`Qwen3ASRRecognizer` 送出 v2 `.load`（含 `context`），子程序防禦性再次執行 `sanitizeQwenContext` 並於每次 `.transcribe` 傳入 `model.generate(audio:context:language:)`；`0.6B`（`supportsPromptContext == false`）：固定送出 `context = ""`。 |
| 3. 送進 Qwen3-ASR 提示詞 | `1.7B` 10 秒音訊（~130 個 `<\|audio_pad\|>`） | `<\|im_start\|>system\nTaipo, Qwen3-ASR, Kubernetes, 飯糰, Bad Token<\|im_end\|>\n<\|im_start\|>user\n<\|audio_start\|>...`（`0.6B` 則為空系統段 `<\|im_start\|>system\n<\|im_end\|>\n`）。 |
| 4. 設定頁再次按儲存但正規化結果不變 | 使用者在清單尾端只加空行或 `# 註解` | `refreshConfiguration()` 比對有效 `context` 未改變，保持熱子程序不重啟。 |
| 5. 使用者新增一個熱詞並按「套用熱詞」 | 新增 `Antigravity` | `VoiceHotwordsStore.save` 原子寫檔並送 `VoiceSettings.changed`；若目前使用 `1.7B`，`VoiceRecognizerRouter.refresh()` 卸載舊的熱子程序、下次語音以新熱詞啟動；若使用 `0.6B`，有效 `context` 維持 `""`，不觸發重啟。 |

## Behavior

1. **純 Swift 熱詞格式化（FH2、FH3、FH5；OD3=A）**：
   - `VoiceHotwords` 與 `VoiceHotwordsStore` 位於 `Sources/TaipoIME/VoiceHotwords.swift`，僅匯入 `Foundation` 與 `TaipoVoiceHelperProtocol`。
   - 支援每行一個詞，亦支援單行內以 `,`、`，`、`、` 分隔；忽略空白列與 `#` 開頭的註解列。
   - 每個詞皆經 `VoiceHelperFrame.sanitizeQwenContext` 處理：遞迴移除所有 `<|...|>` 區段、殘留 `<|` 與 `|>`、不分大小寫的 `<asr_text>`，並將 ASCII 控制字元與連續空白正規化為單一空格後去頭尾空白。
   - 依首次出現順序以大小寫不敏感去重，保留第一次拼寫的大小寫。
   - 以 `", "` 串接，預設上限 `VoiceHotwords.maxContextBytes = 2_048` UTF-8 bytes（協定層上限 `VoiceHelperFrame.maxQwenContextBytes = 4_096` bytes）；到達上限前在完整詞邊界停止，絕不切斷多字節字元或單一詞彙。空清單輸出 `""`。
2. **本機檔案持久化（FH4、FH5；OD1=A）**：
   - 預設路徑為 `~/Library/Application Support/Taipo/voice-hotwords.txt`（可由呼叫端注入 `URL`，便於測試與 iOS App Group 容器）。
   - 檔案不存在或不可讀時回傳空字串 `""`，不報錯。
   - `VoiceHotwordsStore.save(raw:at:notify:)` 建立父目錄並以 `.atomic` 寫入 UTF-8，成功寫入後才呼叫 `notify`（預設送出 `VoiceSettings.changed`）。
3. **協定版本 2 `load` 擴充（FH1、FH6；OD2=A）**：
   - `VoiceHelperFrame.QwenLoadRequest` 新增 `context: String = ""`。
   - v2 `.load` payload 維持既有欄位並在 `u8 audioEncoder (1)` 之後附加 `u32 contextLen + contextUTF8`。
   - 編碼與解碼皆拒絕超過 `maxQwenContextBytes`（`4_096` B）、總長超過 `maxLoadPayload`（`16_384` B）或無效 UTF-8 的內容。
   - `transcribe`、`ready`、`text`、`error` 框維持與版本 1 逐位元組相同（僅標頭版本位元組不同）。
4. **子程序端防禦與傳遞（FH1、FH2、FH4）**：
   - `TaipoQwenHelper` 於 `.load` 接收 `request.context` 後，防禦性再次呼叫 `VoiceHelperFrame.sanitizeQwenContext`，於每次 `.transcribe` 呼叫 `model.generate(audio: MLXArray(samples), context: context, language: language).text`。
   - 子程序不寫任何紀錄（維持 Spec 034 QW27）。
5. **每模型能力閘門與熱子程序重載語意（FH6、FH7；OD2=A；2026-12-04 修訂）**：
   - `VoiceEngine` 新增 `.qwen3ASR1p7B`（raw value `qwen3-asr-1.7b-mlx4`）與純 Swift 屬性 `supportsPromptContext: Bool`：`.qwen3ASR`（`0.6B`）為 `false`，`.qwen3ASR1p7B`（`1.7B`）為 `true`。
   - `Qwen3ASRRecognizer` 依 `engine.supportsPromptContext` 決定有效 `context`：`0.6B` 永遠送出空字串 `""`（即使 `voice-hotwords.txt` 非空，亦不因編輯熱詞重啟 `0.6B` 子程序）；`1.7B` 送出正規化熱詞並在熱詞實質變更時卸載重啟。
   - `VoiceRecognizerRouter` 管理獨立的 `qwen`（`0.6B`）與 `qwen1p7B`（`1.7B`）槽位；在 `0.6B`、`1.7B`、`SenseVoice`、`Breeze` 間切換或關閉語音開關時一律先 `unloadAndWait()` 回收舊子程序，絕不殘留僵屍程序或誤用舊模型。
   - `QwenModelFiles` 與 `TaipoQwenHelper`（`QwenWeights`）同時支援 `config.json` 內嵌量化與 `moona3k/mlx-qwen3-asr-1.7b-4bit` 的獨立 `quantization_config.json`（含 `audio_tower_bits`）及純記憶體 tokenizer 載入（無須寫檔），`memoryLimit` 依所選模型實際權重位元組動態計算（`0.6B` 上限維持不變）。
   - `Qwen3ASRRecognizer.previewOutcome` 依 `QwenSpeechGate.decide(samples).range` 裁剪前後靜音後才送入 `previewTranscribe`；純靜音或穩定低噪回傳 `.gated` 且不喚醒子程序。
6. **設定畫面（FH4、FH7；OD1=A）**：
   - `TaipoSettingsApp` 的 `VoiceSection` 提供 `Qwen3-ASR-1.7B（MLX 4-bit，支援個人熱詞）` 與 `Qwen3-ASR-0.6B（MLX 4-bit，輕量）` 選項，顯示各自模型就緒／缺檔狀態與目錄路徑，並於熱詞編輯區清楚標示熱詞提示詞在 `1.7B` 已啟用、在 `0.6B` 已停用（避免小模型回吐整串提示詞）。
7. **離線評測與基準工具（FH4）**：
   - `taipo-asr` 支援 `qwen3-asr-1.7b-mlx4`、`qwen3-asr-1.7b-mlx4-hotwords` 與既有 `0.6b` 引擎；未傳 `--hotwords` 時強制空字串，絕不誤讀本機私人 `voice-hotwords.txt`。
   - `taipo-asr-preview` 在 `--engine qwen` 與 `--engine qwen-1.7b` 下支援選用 `--hotwords PATH`，僅印出詞數、位元組數與能力旗標（絕不印出熱詞原文）。
8. **雙層尾段熱詞回吐防護（FH1、FH4、FH5、FH6、FH7；2026-12-05 修訂）**：
   - **Layer 1（`QwenSpeechGate` 強化，HW17）**：`decide(_:)` 在計算語音框格數與裁剪範圍前剔除短於 `minimumIslandFrames`（4 框格＝80 ms，超短錄音依 `min(4, required)` 縮放）之孤立脈衝（排除 20–60 ms 機械按鍵聲，同時保留 100–250 ms 輕音尾字與 200 ms 前後填充）；`chunks(_:decision:)` 要求每段至少含 `min(4, required)` 語音框格才送出；短錄音（`< 50` 框格且 spread ≥ 6 dB）保留相對門檻 `frameDB > floor + minimumSpreadDB && frameDB > absoluteDB`。
   - **Layer 2（確定性熱詞原樣回吐防護與空上下文重解，HW18）**：純 Swift `QwenContextEchoGuard` 位於 `Sources/TaipoVoiceHelperProtocol/QwenContextEchoGuard.swift`（零外部匯入，共用至 `TaipoQwenHelper`、`TaipoVoice`、`TaipoIME` 與 iOS，不更動協定 v2 線框）。當 `context` 非空且輸出之整段（`fullChunk`）或最後一句（`trailingSentence`，位於 `。！？!?\n` 之後且前句非空）僅由 `context` 中連續有序熱詞切片與清單分隔符組成（詞與詞之間須至少有一個空白或 `,`／`，`／`、`／`;`／`；` 分隔符；≥ 3 詞，或 2 詞且含明確逗號／頓號／分號）時，`TaipoQwenHelper` 以同一份記憶體 `MLXArray` 重跑 `context: ""`；若屬 `fullChunk` 且重解為空或僅獨立語氣詞（`嗯`/`呃`/`欸`＋標點）則回傳 `""`，確保真實口說不被誤刪、純雜訊切片零回吐。
   - **已知取捨（Layer 1＋Layer 2）**：
     - **短錄音／低訊噪比破碎語音（Layer 1）**：相較 `fd5b5b7`，因不設 hangover 或缺口橋接，80 ms 孤立脈衝剔除與短錄音相對門檻可能擋掉音量貼近門檻、語音遮罩破碎的極短或低訊噪比語句（實機試用時留意短促輕聲語句）。
     - **原樣字形前提（Layer 2）**：回吐偵測依賴模型原樣照抄提示詞字形（已於 `1.7B 4-bit` 實測 16/16 次繁體原樣照抄，含純中文熱詞，Layer 2 啟用後 0/16 回吐；若模型改寫字形或轉簡體則不會觸發）。
     - **`trailingSentence` 整段重解（Layer 2）**：命中 `trailingSentence` 時以 `context: ""` 重解整個 chunk，完整保留真實口說內容，但該 chunk 前半段同時失去熱詞偏置（前句專有名詞可能退回一般拼寫）。

## Acceptance

### Behavior
- HW1: 空白、註解、多種分隔符號與重複詞彙依規則正規化並去重，保留首次拼寫順序；空清單輸出 `""`。
- HW2: 含 Qwen 特殊標記（`<|im_start|>`、`<|im_end|>`、`<|audio_start|>`、`<|audio_pad|>`、`<|audio_end|>`、巢狀標記、未閉合 `<|`/`|>`、`<asr_text>`）與控制字元的輸入皆被安全清除。
- HW3: 超過 UTF-8 位元組上限時於完整詞邊界截斷，絕不破壞多字節字元或單詞，並正確回報 `totalTerms` 與 `truncated`。
- HW4: `VoiceHotwordsStore` 缺檔回傳空字串、原子寫入建立目錄並於寫入成功後才發送通知；`summaryText` 正確反映空白、已套用與截斷狀態。
- HW5: `Sources/TaipoIME/VoiceHotwords.swift` 不匯入 `AppKit`、`InputMethodKit` 或 `SwiftUI`（保持 iOS 可移植）。
- HW6: 協定版本 2 `QwenLoadRequest` 往返空白、中英混合與上限邊界 `context`，拒絕超限與無效 UTF-8，且 `transcribe`/`text`/`error` 與版本 1 僅差版本位元組。
- HW7: `Qwen3ASRRecognizer`（`1.7B`）將格式化後的 `context` 經真實子程序管道送達 `taipo-voice-helper-fake` 並完整往返。
- HW13: 每模型 `supportsPromptContext` 能力閘門：`0.6B` 即使設定熱詞仍永遠送出空字串 `""` 且編輯熱詞不觸發重啟；`1.7B` 送出格式化熱詞並在變更時重載。
- HW14: macOS `Qwen3-ASR-1.7B` 支援：`VoiceEngine.qwen3ASR1p7B` 設定持久與缺檔／就緒檢查、`VoiceRecognizerRouter` 在 `0.6B`/`1.7B`/`SenseVoice`/`Breeze` 間切換完整回收舊子程序，以及 `QwenModelFiles.memoryLimitBytes` 依 1.7B 權重動態縮放（不影響 0.6B）。
- HW15: `Qwen3ASRRecognizer.previewOutcome` 依 `QwenSpeechGate.decide(samples).range` 裁剪前後靜音後才送進 `previewTranscribe`，純靜音／純雜訊回傳 `.gated` 且不呼叫子程序。
- HW16: 真實模型對抗測試（僅以合成音訊執行、CI 缺模型時自動略過）：`0.6B` 帶熱詞設定時零回吐；`1.7B` 帶 `"Kafka, Consumer, taipo"` 時保留一般英文 `typo`、語音加 1.5 秒尾段靜音不回吐熱詞，純靜音由 `QwenSpeechGate` 攔截。
- HW17: `QwenSpeechGate` 脈衝／分段／短錄音強化：剔除孤立 `< 80 ms`（1–3 框格）機械按鍵聲且保留真實 100–250 ms 尾音節；短錄音（`< 1.0 s`）底噪＋按鍵聲被攔截（0 請求）；超過 10 秒錄音之停頓＋放鍵聲不切出純雜訊尾段，且每段須至少 4 個語音框格（80 ms）才送出。
- HW18: `QwenContextEchoGuard` 確定性熱詞原樣回吐偵測與 `TaipoQwenHelper` 端空 `context` 原音訊重解：正確偵測整段／尾句回吐（含全形逗號），對真實句中熱詞（如 `"我用 Kafka Consumer 處理訊息。"`）與無逗號雙詞零誤判；`fullChunk` 重解若僅獨立語氣詞（`"嗯。"`）歸零且保留真實口說；`1.7B` 真實模型對抗測試（`C4`、`P1a`、`P1b`、`P1d`、正向熱詞與 `Taipo` 召回）零回吐。

### Failure and retry
- HW8: 對於支援提示詞熱詞之模型（`supportsPromptContext == true`，即 `1.7B`），熱詞變更時 `refresh()` 與下次 `transcribe()`/`previewTranscribe()` 卸載並以新熱詞重啟子程序；僅空白／註解變更使正規化結果相同時不重啟熱子程序（`0.6B` 因 `supportsPromptContext == false` 永遠維持 `""`、不重啟，詳見 HW13）。

### Observability
- HW9: 隱私與防禦檢查：熱詞原文絕不出現於 `VoicePrivacyLog`、錯誤訊息、假子程序紀錄檔或 `TaipoQwenHelper` 原始碼；`TaipoQwenHelper/main.swift` 防禦性呼叫 `sanitizeQwenContext` 並傳入 `generate(audio:context:language:)`。
- HW10: 設定畫面 `VoiceSection` 綁定 `VoiceHotwordsStore` 顯示編輯器、狀態摘要、本機隱私提示與「套用熱詞」按鈕，且依所選引擎正確切換 `0.6B`／`1.7B` 模型就緒狀態並維持既有設定清理測試不退化。

### Budget
- HW11: [measure] `1.7B` 離線 A/B 評測：以合成 TTS 專有名詞／同音字測試組與公開 Tier 1 語料確認正向對照有效且無干擾詞退化（`taipo-asr transcribe --engine qwen3-asr-1.7b-mlx4-hotwords --hotwords ...`；`0.6B` 於 FH7 停用提示詞熱詞後不適用）。
- HW12: [measure] 記憶體與延遲回歸檢查：`1.7B` 帶入熱詞跑 `taipo-asr-preview --engine qwen-1.7b --hotwords ...` 確認峰值 `phys_footprint` ≤ 1,800 MB（FH1）；`0.6B` 維持 Spec 034 QW20（≤ 1,300 MB）且 QW21／QW22／QW24 不退化。

### Generated test plan

<!-- test-plan:start Tests/TaipoVoiceTests/Cases/voice-hotwords-cases.json -->
| ID | Case | Given | Expect |
| --- | --- | --- | --- |
| HW1 | empty-and-comments-only | 空白、換行與 `#` 註解列 | 輸出空字串，0 個詞 |
| HW1 | mixed-separators-and-dedup | 換行、英文逗號、全形逗號、頓號混用與大小寫重複 | 去重保留首次大小寫與順序，以 `, ` 串接 |
| HW2 | strip-qwen-special-tokens | 含 Qwen chat/audio 特殊標記（im_end、audio_pad、巢狀 audio_start）與 `<asr_text>` | 移除所有特殊標記且無殘留標記界線或 `<asr_text>` |
| HW2 | strip-unclosed-markers-and-control-chars | 含未閉合特殊標記界線與 ASCII 控制字元（BEL、TAB） | 移除殘留標記與控制字元並正規化空白 |
| HW3 | cap-whole-term-boundary-utf8 | 中英混合詞表超過 20 bytes 上限 | 只保留完整詞且位元組數 ≤ 20，絕不截斷多字節中文字或半個詞 |
| HW3 | cap-exact-fit-no-truncation | 兩個詞串接後剛好等於上限（13 bytes） | 全部保留，truncated 為 false |
| HW3 | cap-first-term-exceeds-limit | 第一個詞就超過上限（4 bytes） | 回傳空字串，totalTerms = 1，truncated = true |
<!-- test-plan:end -->

## Open Decisions（Owner 2026-12-03 定案）

- **OD1 = A**：獨立本機 UTF-8 檔 `~/Library/Application Support/Taipo/voice-hotwords.txt`（純 Swift `VoiceHotwordsStore(url:)`）。
- **OD2 = A**：擴充版本 2 `QwenLoadRequest` 攜帶 `context: String`，熱詞變更時卸載重啟子程序。
- **OD3 = A**：純文字逗號分隔熱詞清單，上限 `2,048` UTF-8 bytes（完整詞邊界截斷），雙端清除 `<|...|>` 與 `<asr_text>` 特殊標記。

## Non-goals

- 不自動將鍵盤學習檔 `user.json` 的單字選擇匯入 Qwen `context`。
- 不做每句動態更換 `context`（例如依使用中 App 或游標前文字即時組 prompt）；若未來需要可另行新增 `setContext` 框。
- 不對 Breeze-ASR-25 或 SenseVoice 套用此熱詞設定。
- 不實作雲端同步或自動從剪貼簿／其他 App 擷取詞彙。
