# Spec 030: SenseVoice-Small int8 實驗性語音引擎開關（Experimental Flag）

Status: Accepted（2026-11-23，Owner 核准 OD1=B+繁簡字體、OD2=A 按需首次載入+120s 卸載、OD3=A 原樣保留英文大寫；2026-11-24 Owner 修正 OD3：SenseVoice 英文一律轉小寫，見 Z14）
Date: 2026-11-23
Traceability: enforced
Builds on: Spec 012（語音輸入 MVP）、Spec 029（串流與離線 ASR 評測架構）與 Exp 2 候選模型 Tier 1 評測

## Intent

讓 Owner 與主動開啟實驗選項的使用者，在不影響預設 `Breeze-ASR-25 GGML q5_0` 體驗、且不變更 [Spec 012](../012-voice-input/spec.md) 操作習慣（右 Shift 按住／免持、浮動條、贅字過濾、純本機零連網）的前提下，透過預設關閉（default-OFF）的實驗性開關，於輸入法程序內即時切換使用 `SenseVoice-Small int8`（`SherpaOfflineRecognizer`）作為語音辨識後端，以便在真實日常打字場景驗證記憶體大幅下降與低延遲表現。


## Evidence

1. **Exp 2 公開 Tier 1 評測（[vcore-exp2-candidates-report-2026-11-23.md](../../../vcore-exp2-candidates-report-2026-11-23.md)，commit `55a9fe5` 重計分）**：`sensevoice-int8-zh`（`sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09`，`language = "zh"`，`model.int8.onnx` 約 237.1 MB + `tokens.txt` 約 315.9 KB，CPU 4 執行緒，`s2twp + FillerFilter` 後處理）與基準引擎 `Breeze-ASR-25 q5_0` 比較：
   - `common_voice_zh_tw`（`n=300`）：MER `8.88%`（基準 `8.44%`，`Δ = -0.44 pp`，`P(better) = 0.295`，`PASS_PROMOTE`）、RTF `0.0269`、總時間 `34.65 s`、峰值記憶體 `683.48 MB`（`maxrss 703.81 MB`）。
   - `ascend_test`（`n=350`）：MER `17.35%`（基準 `16.63%`，`Δ = -0.72 pp`，`P(better) = 0.218`，統計平手）、RTF `0.0188`、總時間 `16.88 s`、峰值記憶體 `659.66 MB`（`maxrss 680.77 MB`）。
   - `ascend_mixed`（`n=350`）：MER `15.69%`（基準 `15.63%`，`Δ = -0.06 pp`，`P(better) = 0.465`，統計平手）、RTF `0.0171`、總時間 `25.57 s`、峰值記憶體 `656.25 MB`（`maxrss 679.13 MB`）。
   - 基準 `Breeze q5_0` 在同批 Tier 1 峰值記憶體達 `2.01–2.08 GB`（[Spec 012](../012-voice-input/spec.md) Slice 2 程序內實測為 `1.46 GiB / 1.57 GB`）；`SenseVoice int8` 峰值僅約 `656–684 MB`，且辨識速度明顯更快。
2. **Tier 2 真人保留集尚未對 SenseVoice 評分**：公開語料與真實日常語音可能有口音、專有名詞與近場麥克風差異，因此先行以預設關閉的實驗開關提供本地實測，不在未驗證前替換預設引擎。
3. **macOS 內建繁簡轉換實測限制**：系統未內建 `opencc` 執行檔（無外部依賴可用）。實測 `CFStringTransform` 的簡轉繁可離線處理字元並保留英文詞（例：`今天天气真好` → `今天天氣真好`、`打开 TERMINAL 看一下` → `打開 TERMINAL 看一下`），但無法轉換兩岸科技與日常慣用詞（`这个软件的内存有点高` → `這個軟件的內存有點高`，而非台灣用語 `這個軟體的記憶體有點高`；`默认数据库和服务器` → `默認數據庫和服務器`，而非 `預設資料庫和伺服器`）。
4. **M1 Pro 冷載入實測**：以 `.build/release/taipo-asr transcribe --engine sensevoice-int8-zh --quiet` 連續實測 3 次 `SherpaOfflineRecognizer` 載入耗時分別為 **`565.9 ms`**（首次）、**`503.6 ms`**、**`509.2 ms`**（約 `0.50–0.57 s`，CPU 4 threads）。因為首次載入僅約半秒，Owner 拍板採用 **`OD2 = A`**：啟動或閒置期間保持卸載不吃記憶體，首次語音按需載入，閒置 120 秒自動卸載。
5. **英文大小寫規則選擇（Z14，2026-11-24 實測）**：Tier 1 公開 `ascend_mixed`（`n = 350`）。參考文本有真實大小寫（869 個 ASCII 英文字，其中 86 個含大寫）；SenseVoice 輸出的 780 個英文字全為大寫。工具：worktree 內 Python 量測腳本（`opencc==1.4.2` `s2twp`），假設文字取自 commit `55a9fe5`（clean）的 `taipo-asr` 快取結果；MacBookPro18,3，load average 約 `12–28`，1 輪（純文字轉換，結果確定）。指標為「區分大小寫的英文字正確率」＝ `1 − 編輯距離 ÷ 參考英文字數`（插入可使數值為負）。依檔案順序前 175 句調參、後 175 句報告：
   - 調參半段（460 字）：A 原樣 `-0.0109`、B 長度 ≥ 5 的全大寫轉小寫 `0.2674`、C 全部轉小寫 `0.4870`、D 全部轉小寫但保留不在 `en.tsv` 的 ≤ 4 字母字 `0.4826`；選 C。
   - 報告半段（409 字）：A `-0.0367`、B `0.2200`、C `0.4254`、D `0.4034`；不分大小寫的上限為 `0.4670`。
   - `MER_s2twp_filler` 不變（實測）：四種規則轉小寫後與原輸出逐句相同，而 `MER.normalize` 先轉小寫、`FillerFilter` 只處理中文贅字，因此仍為 commit `55a9fe5` 的 `15.69%`。

## Force Analysis（約束與力場分析）

- **FC1（預設體驗零回歸隔離）**：預設安裝或升級後實驗開關必須為關閉（`false`），`WhisperRecognizer` 維持唯一預設載入後端；開關關閉時輸入法不得載入 `sherpa-onnx` 動態庫或 SenseVoice 模型，亦不得增加啟動時間與記憶體。
- **FC2（單一後端常駐與記憶體上限）**：`Breeze q5_0`（~1.5–2.0 GB）與 `SenseVoice int8`（~660–684 MB）絕不可同時常駐於輸入法程序記憶體中。切換引擎必須先 `unload()` 舊後端；依據 `OD2 = A` 定案，啟用實驗開關但未觸發語音前保持卸載不預載（`0` 模型記憶體），首次觸發再按需載入，閒置 120 秒後、關閉總開關或切回 `Breeze` 時立即卸載釋放。
- **FC3（聲學與輸出字體解耦：OpenCC 詞典＋可選繁／簡輸出）**：不維護脆弱的手工台灣詞表；採用 Apache-2.0 上游 OpenCC `s2twp` 兩階段詞典（`STPhrases` + `STPhrases_GeneratedFromRegionalPhrases` + `STCharacters` → `TWPhrases` + `TWVariantsPhrases` + `TWVariants`，合計約 `1.03 MB`）於 Swift 行程內離線最長匹配轉換，無須外部 Python 或 `opencc` CLI。同時將聲學辨識與輸出字體解耦，提供「繁體中文（台灣，s2twp）」［預設］與「簡體中文（原生透傳）」切換選項，讓台灣與大陸使用者皆可共用同一模型；無論選用何種輸出字體，皆在其後執行 `FillerFilter.clean(_:)`。
- **FC4（既有語音互動契約不變）**：[Spec 012](../012-voice-input/spec.md) 的 `W1–W25`（右 Shift 按住／免持、`VoiceSession` 狀態機、浮動條波形、10 秒逾時、Esc／✕ 取消）維持原樣，僅在 `SpeechRecognizer` 實作層後方切換。
- **FC5（失敗顯性提示，絕不靜默退回）**：當實驗開關開啟但缺少 `sherpa-onnx` dylib、`model.int8.onnx` 或 `tokens.txt` 時，必須在觸發語音或設定畫面明確回報錯誤，絕不悄悄改用 `Breeze` 偽裝成功。
- **FC6（隱私與零上傳原則）**：不錄音寫檔、不在 `os.Logger` 記錄辨識原文／音訊／個人目錄完整路徑、不連網遙測，亦不強迫或誘導使用者分享詞庫或語音包。

## Example（真實資料範例）

情境：Owner 在本機執行中的輸入法切換實驗開關，並於 TextEdit 輸入 3 句真實語音（繁簡與英文正規化依 `OD1–OD3` 定案後行為為準）：

1. **開啟開關**：在 `VoiceSection` 開啟「語音輸入」總開關與「實驗性引擎：SenseVoice-Small int8」。`VoiceSettings` 寫入 `DecisionSettings.sharedDefaults` 並發出 `VoiceSettings.changed`。`VoiceState.refresh()` 先卸載已載入的 `WhisperRecognizer`，再將啟用權交給 SenseVoice 後端。
2. **一般中文句子**：按住右 Shift 說「今天天氣真好」並放開。
   - `SherpaOfflineRecognizer.transcribe` 回傳簡體原文 `"今天天气真好"`
   - 經離線台灣正體轉換 → `"今天天氣真好"` → `FillerFilter.clean` → 送出 `"今天天氣真好"`。
3. **兩岸科技詞彙與輸出字體切換**：說「呃這個軟體的記憶體有點高，預設資料庫和伺服器都要調」。
   - 模型輸出 `"呃这个软件的内存有点高默认数据库和服务器都要调"`
   - 預設「繁體中文（台灣，s2twp）」模式：經內嵌 OpenCC 兩階段詞典轉為 `"呃這個軟體的記憶體有點高預設資料庫和伺服器都要調"` → 再經 `FillerFilter.clean` 去掉句首獨立贅字「呃」（「預設／軟體／記憶體」皆完整保留）。
   - 大陸「簡體中文（原生）」模式：繞過 OpenCC 直接保留簡體原文，仍經 `FillerFilter.clean` 去掉句首「呃」，送出 `"这个软件的内存有点高默认数据库和服务器都要调"`。
4. **中英夾雜**：說「開啟 terminal 看一下」。
   - 模型回傳 `"打开 TERMINAL 看一下"` → 經 OpenCC `s2twp` 轉換為 `"開啟 TERMINAL 看一下"`（2026-11-24 Owner 修正 OD3 後，依 Z14 轉為 `"開啟 terminal 看一下"`）。
5. **模型缺失失敗**：若 `~/Library/Application Support/Taipo/models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09/model.int8.onnx` 被移除，按住右 Shift 放開後浮動條顯示一行可讀錯誤訊息 2 秒並自動隱藏，游標不插入任何文字，不偷切回 `Breeze`。

## Simplification Review（五步簡化審查）

1. **質疑需求**：為何不在 `taipo-asr` CLI 測就好？因為真機打字延遲感、長短句切分、麥克風底噪與各 App（TextEdit、瀏覽器、Electron App）插入表現無法全靠離線 WAV 重現；用 default-OFF 實驗開關讓 Owner 先自用，風險最低。
2. **刪除**：
   - 本期**不做**串流邊講邊出字 UI（`SherpaOfflineRecognizer` 為單段放開後辨識，延續 [Spec 012](../012-voice-input/spec.md)）。
   - 本期**不做**個人詞庫提示詞、蒸餾微調或 LLM 改寫。
   - 本期**不做**多語自動偵測切換 UI（固定使用 Exp 2 實測表現最佳的 `language = "zh"`）。
   - 本期**不實作** App 內多來源自動下載 SenseVoice 壓縮檔（優先驗證模型目錄存在與提示清晰狀態；若有需要再作為獨立增強補充，免去壓縮包解壓與雙份重試複雜度）。
3. **簡化**：
   - 沿用 `SpeechRecognizer` 協定與 `VoiceSession` 狀態機，僅在 `TaipoVoice` 新增 `SenseVoiceRecognizer`（包裝 `TaipoSherpa.SherpaOfflineRecognizer` 與繁轉化步驟）與統一的引擎路由器。
   - 偏好設定直接放在現有 `DecisionSettings.sharedDefaults` 與 `VoiceSettings.changed`，沿用 `VoiceSection` UI 呈現開關與本地檔案狀態。
4. **縮短驗證週期**：
   - 以注入假的 `SherpaOfflineRecognizer`／檔案檢查／時間控制元件的方式，在 `swift test` 完整測過開關預設值、互斥卸載、按需首次載入、120 秒閒置卸載計時、fail-closed 錯誤與台灣詞彙轉換。
   - 真機實測聚焦於文字框端到端輸入、`log stream` 可觀測性與 `/usr/bin/time` 或 Activity Monitor 記憶體觀測。
5. **自動化**：離線 Tier 2 自測可直接重用 Exp 2 已建置的 `taipo-asr transcribe --engine sensevoice-int8-zh` 與 `taipo-asr score`。

## Behavior

1. **實驗旗標與設定持久化**：
   - 在 `VoiceSettings` 新增實驗性引擎選擇旗標（預設關閉，`false` 即維持 `Breeze q5_0`；`true` 啟用 `SenseVoice-Small int8`），以及實驗輸出字體偏好（`traditionalTW` 繁體台灣［預設］／`simplifiedCN` 簡體原生），儲存於 `DecisionSettings.sharedDefaults`。
   - 透過 `VoiceSettings.changed`（`DistributedNotificationCenter`）同步設定 App 與輸入法行程；切換開關或字體即時生效，無需重啟 macOS。
   - [Package.swift](../../../Package.swift) 將 `TaipoSherpa` 納入 `TaipoVoice` 相依套件（僅重用 `SherpaOfflineRecognizer` 與 `SherpaDynamicLibrary`，不依賴 `taipo-asr` 或 `TaipoSpeech` 評測碼）。
2. **可用性與雙後端互斥切換**：
   - `SenseVoice` 預設尋找模型目錄 `~/Library/Application Support/Taipo/models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09/` 內的 `model.int8.onnx` 與 `tokens.txt`，以及可用的 `sherpa-onnx` C API 動態函式庫。
   - `VoiceSettings.isAvailable()` 依據目前所選後端回傳對應可用性：旗標關閉看 `Breeze` 模型檔；旗標開啟看 `SenseVoice` 模型與 runtime 是否就緒，彼此獨立。
   - 切換後端或關閉「語音輸入」總開關時，`VoiceState` **必須先卸載**目前非使用中的辨識器實例，確保 `WhisperRecognizer` 與 `SherpaOfflineRecognizer` 永不同時持有模型記憶體。
3. **辨識管線、輸出字體選項與 OpenCC 離線轉換**：
   - `VoiceSession` 維持 `16 kHz mono` `[Float]` 記憶體錄音、`10 秒`辨識逾時與既有的 `SpeechRecognizer` 呼叫契約。
   - 實驗模式採用 `language = "zh"`、`useITN = true`、`numThreads = 4`。
   - 取得 `SherpaOfflineRecognizer` 原生輸出字串後，先依目前輸出字體設定處理，再送進 `FillerFilter.clean(_:)` 去除獨立贅字（「嗯／呃／欸」）並修剪空白：
     - **`traditionalTW`（預設）**：以純 Swift 實作兩階段最長匹配 OpenCC `s2twp` 轉換（內嵌 Apache-2.0 上游詞典：`STPhrases` + `STPhrases_GeneratedFromRegionalPhrases` + `STCharacters` → `TWPhrases` + `TWVariantsPhrases` + `TWVariants`），不依賴外部 Python 或系統 `opencc` CLI。
     - **`simplifiedCN`**：直接透傳 SenseVoice 原生簡體輸出（`0` 轉換耗時、無須額外模型）。
     - 英文大小寫（2026-11-24 Owner 修正 OD3，取代 `OD3 = A`）：OpenCC 轉換之後、`FillerFilter` 之前，把 SenseVoice 輸出的 ASCII 大寫字母一律轉小寫（Evidence 5 規則 C）；最終與預覽都適用，`Breeze` 輸出不經此步驟，不讀使用者詞庫。
   - 實驗模式的三個辨識設定只由 `SenseVoiceBackendConfig.evaluated` 決定，並在建構 `SherpaOfflineRecognizer` 的最後一步原樣傳入（2026-11-24 補充）。
4. **按需首次載入與 120 秒閒置卸載（依 `OD2 = A` 定案）**：
   - 輸入法啟動或開啟實驗開關時，先卸載 `WhisperRecognizer`，且**不**預載 `SherpaOfflineRecognizer`（待機額外模型記憶體維持 `0`）。
   - 第一次右 Shift 觸發語音辨識時，才按需載入 `SherpaOfflineRecognizer`（實測約 `0.50–0.57 s`）並完成辨識，隨後啟動或重置 120 秒閒置計時器；120 秒內連續觸發直接沿用已載入實例並重設計時器。
   - 超過 120 秒無語音請求、關閉「語音輸入」總開關、關閉實驗開關或切回預設 `Breeze` 時，立即呼叫 `unload()` 釋放 `SherpaOfflineRecognizer` 記憶體；下一次觸發時透明重新載入。
5. **設定介面呈現（`VoiceSection`）**：
   - 在 `VoiceSection` 保留原有語音開關與 `Breeze` 下載區，另新增獨立的「實驗功能」區塊列出 SenseVoice-Small int8 開關、輸出字體選擇（`繁體中文（台灣）`［預設］／`簡體中文（原生）`）、模型檔案就緒／缺失狀態與本機安裝路徑說明（以 `~/` 相對家目錄格式顯示）。
6. **失敗行為（Fail-closed）**：
   - 開關開啟且右 Shift 觸發時（若設定為按鍵攔截進入 `VoiceSession` 或於載入／辨識階段失敗），缺失 `sherpa-onnx` dylib、`model.int8.onnx` 或 `tokens.txt` 或執行拋錯時，必須回傳可讀錯誤交由 `VoiceSession` 顯示浮動條錯誤 2 秒後收起，不送出任何文字，且絕不靜默退回 `Breeze`。
   - **OpenCC 詞典缺失（2026-11-24 Owner 定案 fail-closed）**：`traditionalTW` 模式下若內嵌 OpenCC `s2twp` 詞典缺失或無法載入，該次 SenseVoice 結果（最終與預覽）一律不送出，不以未轉換的簡體原文替代；`VoiceSession` 走既有錯誤路徑顯示浮動條錯誤，`os.Logger` 只寫一行固定事件（`voice backend=sensevoice-int8 event=opencc_unavailable`），不含詞典名稱、路徑或辨識文字。`simplifiedCN` 模式不需詞典，不受影響。
   - **總開關關閉時不辨識（2026-11-24 補充）**：「語音輸入」總開關關閉時，路由器的 `transcribe` 不載入、不呼叫任何後端並拋出可讀錯誤；Spec 031 `preview` 回傳 `.inactive`。
7. **紀錄與隱私**：
   - `os.Logger`（subsystem `com.unknowntpo.inputmethod.Taipo`，category `voice`）在引擎切換、模型載入／卸載、單次辨識完成記錄目前後端識別名稱（`breeze-q5_0` 或 `sensevoice-int8`）、耗時毫秒與字元數。
   - 嚴禁記錄辨識文字原文、麥克風音訊或包含 `/Users/<username>/` 的個人絕對路徑。
   - `InspectorFeed` 送出的事件 `note`（例如語音錯誤訊息）一律先把使用者家目錄前綴改寫為 `~`（2026-11-24 補充）。

## Acceptance

### Behavior
- Z1：具名測試：實驗開關預設為關閉（`false`），寫入 `DecisionSettings.sharedDefaults` 可正確往返讀取，且修改時發出 `VoiceSettings.changed`；關閉狀態下後端路由器永遠選用預設 `Breeze`，絕不呼叫 SenseVoice 載入器。
- Z2：具名測試：互斥切換檢查（雙引擎永不同駐）：從 `Breeze` 切至 `SenseVoice` 時，`WhisperRecognizer.unload()` 先於 `SenseVoice` 載入前完成；切回 `Breeze` 時，`SenseVoice` 卸載先於 `Whisper` 載入前完成；正向對照：單次切換後新啟用的辨識器可成功回傳結果。
- Z3：具名測試：`VoiceSession` 與 [Spec 012](../012-voice-input/spec.md) 相容性：在實驗旗標開啟時，按住／免持觸發、`FillerFilter.clean` 去贅字與空白結果不送出皆與預設模式表現一致，且既有 `W1–W25` 測試全數通過。
- Z4：具名測試：純離線 OpenCC 台灣正體轉換與可選簡體透傳：無系統 `opencc` 執行檔與無網路連線時，預設 `traditionalTW` 模式以內嵌 OpenCC `s2twp` 詞典先將簡體與兩岸詞彙轉為台灣正體（「软件→軟體」、「内存→記憶體」、「默认→預設」、「数据库→資料庫」、「服务器→伺服器」、「鼠标→滑鼠」、「U盘→隨身碟」）再執行 `FillerFilter.clean`（正向對照：已是繁體台灣的句子與英文縮寫不被破壞）；切換為 `simplifiedCN` 模式則原樣透傳簡體字元（「这个软件的内存有点高」）並仍由 `FillerFilter.clean` 移除獨立贅字「嗯／呃／欸」。
- Z5：具名測試：模型與 runtime 就緒檢查：`VoiceSettings.isAvailable()` 在實驗開關開啟時，唯有 `model.int8.onnx`、`tokens.txt` 與 `sherpa-onnx` dylib 三者同時存在才回傳 `true`（各自缺一皆回傳 `false`）；當 `Breeze` 模型不存在而 SenseVoice 就緒時仍回傳 `true`（互不依賴）。
- Z6：具名測試：按需首次載入、熱重用與 120 秒閒置卸載（`OD2 = A`）：啟用實驗開關但尚未呼叫 `transcribe` 前不載入模型（載入次數為 `0`）；首次 `transcribe` 按需載入並回傳結果；120 秒內第二次 `transcribe` 重用同一實例（載入次數維持 `1`）；注入可控計時器推進超過 120 秒後自動呼叫 `unload()`，下一次 `transcribe` 透明重載並成功回傳；辨識失敗（`SenseVoiceFailure` 或其他錯誤）後，已載入的模型仍保有一個有效的 120 秒閒置計時器（2026-11-24 補充）；關閉總開關或切回 `Breeze` 亦立即呼叫 `unload()`；總開關關閉時 `transcribe` 拋錯且不載入任何後端（`SenseVoice` 與 `Breeze` 載入次數皆為 `0`），`preview` 回傳 `.inactive`（正向對照：同一路徑開啟總開關後正常辨識）。

- Z14：具名測試：SenseVoice 英文轉小寫（2026-11-24 Owner 修正 OD3）：`"KUBERNETES 的 TIMEOUT"` → `"kubernetes 的 timeout"`、`"API，OK？"` → `"api，ok？"`、`"HTTP2"` → `"http2"`；中文、全形字母與標點不變；轉換在 OpenCC 之後（`"U盘"` 仍轉為 `"隨身碟"`）、`FillerFilter` 之前（`"呃 TERMINAL"` 送出 `"terminal"`）；`traditionalTW` 與 `simplifiedCN` 皆適用；正向對照：同一路由器選 `Breeze` 時輸出 `"OK API"` 原樣送出。

### Failure and retry
- Z7：具名測試：開關開啟時若缺模型檔、缺 `sherpa-onnx` dylib 或載入失敗，`transcribe` 立即拋出可讀錯誤，`VoiceSession` 顯示錯誤狀態 2 秒、不送字，且驗證過程中未觸發 `Breeze` 的載入或辨識（禁止靜默退回）；正向對照：切回預設或補齊檔案後下一次辨識恢復成功。
- Z8：具名測試：SenseVoice 辨識拋錯或超過 10 秒逾時時，`VoiceSession` 不插入文字、顯示錯誤、丟棄逾期結果，下一次成功觸發仍可正常送字，鍵盤打字不受影響。
- Z13：具名測試：OpenCC 詞典缺失時 fail-closed（2026-11-24 Owner 定案）：`traditionalTW` 模式下預設詞典載入失敗（以空 bundle 觸發）或注入的轉換器提供者拋錯時，`transcribe` 與 `previewTranscribe` 皆拋出可讀錯誤，`VoiceSession` 不插入任何文字（包含未轉換的簡體原文）並顯示錯誤；記錄只有固定字串 `voice backend=sensevoice-int8 event=opencc_unavailable`；已載入的辨識器仍保有一個有效的 120 秒閒置計時器；正向對照：同一路徑在 `simplifiedCN` 模式或詞典可用時正常送字。
- Z9：`[manual]` Owner 本機試用驗證：建置後於 TextEdit、Claude Desktop 或瀏覽器文字欄開啟實驗開關實測 5 句真實中英夾雜語音（含繁中與科技詞彙），確認送字結果與繁中轉換正確；暫時移走 SenseVoice 模型測試失敗提示確認不偷切回 Breeze，復原模型與切回預設 `Breeze` 皆正常運作。

### Budget
- Z10：`[measure]` 記憶體目標（M1 Pro，macOS）。量測值為同一時刻輸入法程序與 SenseVoice 子程序 `TaipoVoiceHelper` 的 `phys_footprint` 相加；子程序不存在時以 0 計（不用 RSS）。輸入法啟動未錄音、關閉開關或閒置超過 120 秒卸載後，子程序已結束並回收，`SenseVoice` 額外常駐記憶體為 `0`（輸入法程序 `phys_footprint` `≤ 500 MB`，以 Spec 033 C17 判定）；單次語音辨識期間合計峰值 `≤ 850 MB`（相對 `Breeze q5_0` 的 ~1.6–2.0 GB 顯著降低，以 Spec 033 C18 判定）。合計峰值的前置條件：`decisionModelEnabled = 0`，且該輸入法程序自啟動後沒有載入過 decision model；開啟時的合計只記為觀察值。只能取得各自峰值時，以兩者相加作為上界判定。
  - Amended by Spec 033 OD8 (2026-11-24)：原定義為單一輸入法程序的 RSS。Spec 033 Stage 3 在安裝後的輸入法上量得：C17 閒置結束後子程序不存在，輸入法程序 425、433 MB（decision model 已載入，基準 405–460 MB）與 45 MB（decision model 關閉，基準 32 MB），皆 ≤ 500 MB；C18 合計峰值 654 MB（輸入法 53 MB ＋ 子程序 601 MB，decision model 關閉）；觀察值：decision model 開啟時合計 1,032 MB（實測，`footprint` 每 2 秒取樣，MacBookPro18,3，2026-11-24 13:12–14:55，load 5–35，安裝 `b847930`，C17 真機 3 次；C18 為量測時段內的最大值，紀錄見 Spec 033「Stage 3 紀錄」）。
  - **延後至 Spec 033（2026-11-24 主 session 決定，不阻擋實驗開關；Spec 033 OD8 已於 2026-11-24 改寫上方定義）**：Spec 033 OD8 將 Z10 重新定義為兩個程序合計的 `phys_footprint`。證據：同一程序內卸載 SenseVoice 後記憶體不回落，「建立 → 辨識 → 銷毀」16 輪後 `phys_footprint` 由 303 MB 升到約 961 MB 並持平；`malloc_zone_pressure_relief` 每輪回收 0 MB，關閉 ONNX Runtime CPU memory arena 後仍升到約 983 MB（實測，C 探針，MacBookPro18,3，2026-11-23 22:47–22:53，load 13–43，repo `3af24ea`，報告 `vcore-z10-unload-memory-probe-2026-11-23.md`）。因此本規格的「卸載後額外常駐為 `0`」在單一程序內無法達成。
- Z11：`[measure]` 端到端延遲目標（M1 Pro，CPU 4 threads）：5 秒內語音句於熱載入狀態（子程序 `TaipoVoiceHelper` 已啟動並載入模型）自放開右 Shift 至送字完成（含輸入法程序與子程序間的 IPC 來回與子程序推論）`p50 ≤ 400 ms`、`p95 ≤ 700 ms`；辨識全程不阻塞主執行緒鍵盤輸入事件迴圈。
  - Amended by Spec 033 OD8 (2026-11-24)：原定義在單一程序內量測。量測改為辨識在子程序執行，以 `taipo-asr-preview --helper <子程序路徑>` 量（Spec 033 C21）。子程序模式實測：p50 79.4、p95 112.6 ms（n = 10，預覽關，1 輪，2026-11-24 11:10–11:12，load 5.81→5.09，原始碼同 `0afa0a6`，MacBookPro18,3，報告 `vcore-spec033-stage2-report-2026-11-24.md`），通過。
  - 實測（2026-11-24，commit `420cea4`，clean，`.build/release/taipo-asr-preview --wav-dir <common_voice_zh_tw> --files 10`，MacBookPro18,3，SenseVoice 已載入，10 句 ≤ 5 s 公開 WAV，2 輪）：放開到送字（bench 的 `final_ms`）預覽關閉 p50／p95 = `79.0／106.5 ms`、`78.1／137.4 ms`；預覽開啟 `78.9／138.6 ms`、`71.2／112.6 ms`；皆 ≤ `400／700 ms`，通過。1 分鐘 load 開始時 6.0（輪詢 5.30），量測中升到 10.4。限制：每邊只有 10 句，p95 等於最大值；bench 不含 AppKit 插入與真實麥克風。

### Observability
- Z12：具名測試：`os.Logger`（subsystem `com.unknowntpo.inputmethod.Taipo`，category `voice`）在切換後端、載入／卸載模型與辨識完成時輸出含 `backend`（`breeze-q5_0` / `sensevoice-int8`）、時間與字數的結構化記錄；具名測試驗證日誌組裝欄位不含辨識原文、不含音訊位元組、且不含 `/Users/<name>/` 路徑；`InspectorFeed.publish` 送出的 `note` 已將家目錄前綴改寫為 `~`。
  - `[manual]` 真機可用 `log stream --level info --predicate 'subsystem == "com.unknowntpo.inputmethod.Taipo" AND category == "voice"'` 驗證所選引擎。

## Open Decisions（需 Owner 審核定案後再行實作）

1. **OD1 — 離線簡繁轉換與兩岸多字體策略 — 已對齊（2026-11-23）：選項 B（內嵌 OpenCC Apache-2.0 靜態詞典＋可選輸出字體）**：
   - **選項 A（已否決）**：手工維護台灣詞彙對照表（無法覆蓋長尾詞彙，且把輸出鎖死在台灣用語）。
   - **選項 B（Owner 對齊方向）**：於套件內嵌 OpenCC Apache-2.0 靜態詞典（`STPhrases`、`STPhrases_GeneratedFromRegionalPhrases`、`STCharacters`、`TWPhrases`、`TWVariantsPhrases`、`TWVariants`，合計約 `1.03 MB`）以純 Swift 最長匹配實作 `s2twp`；並將聲學與輸出字體解耦，提供「繁體中文（台灣，s2twp）」［預設］與「簡體中文（原生透傳）」切換，讓大陸使用者直接使用 SenseVoice 原生簡體輸出且未來可擴充 `s2hk`／`tw2sp`。
   - **選項 C（已否決）**：僅用系統 `CFStringTransform`（會殘留「軟件／內存／默認／數據庫／服務器」）。

2. **OD2 — SenseVoice 模型常駐／卸載策略 — 已定案（2026-11-23）：選項 A**：
   - **選項 A（Owner 定案採用）**：啟動與閒置期間保持卸載，首次語音觸發才按需載入 `SherpaOfflineRecognizer`（M1 Pro 實測載入僅約 `0.50–0.57 s`），辨識結束後 120 秒無新請求自動卸載（壓回 `0` 模型常駐記憶體、`≤ 500 MB` 待機 RSS）。
   - **選項 B**：語音開關與實驗開關開啟期間全程常駐（待機維持 `~660–684 MB`；因冷載入已夠快，不採常駐）。

3. **OD3 — SenseVoice 英文全大寫 token 正規化 — 已定案（2026-11-23）：選項 A；2026-11-24 Owner 修正**：
   - **Owner 修正（2026-11-24）**：Owner 試用後明確要求修正全大寫英文，取代選項 A。規則依 Evidence 5 的量測選定為「全部轉小寫」（規則 C），見 Z14。
   - Exp 2 實測 SenseVoice 常輸出全大寫英文（如 `"TERMINAL"`、`"API"`、`"LOVE"`）。
   - **選項 A（Owner 定案採用）**：原樣保留（最真實反映模型原始輸出，適合先用實驗期觀察實際錯題分佈）。
   - **選項 B**：僅將長度 ≥ 5 且非全大寫縮寫清單的純大寫英文字轉為小寫（例如 `"TERMINAL"` → `"terminal"`，保留 `"API"`、`"HTTP"`、`"SQL"`）。
   - **選項 C**：實驗期不做規則後處理，留待後續評估可選個人校正層再處理。

## Non-goals

- 預設語音引擎仍為 `Breeze-ASR-25 GGML q5_0`，本規格定案與實驗期皆不改變預設值。
- 實作前或未獲 Owner 明確同意前，不執行 `scripts/install-ime.sh` 覆蓋本機輸入法安裝。
- 不在本規格實作串流邊講邊出字 UI、多說話者語音包／社群貢獻介面（維持純本機零誘導分享原則），也不加入 LLM／個人詞庫蒸餾層。
- 不修改 [Spec 012](../012-voice-input/spec.md)、`Sources/TaipoIME/Voice.swift` 的鍵盤／浮動條互動協定架構，或 `Sources/TaipoVoice/MicrophoneRecorder.swift`。
