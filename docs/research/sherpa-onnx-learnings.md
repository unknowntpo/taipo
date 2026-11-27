# `sherpa-onnx` 技術吸收與 Taipo 護城河筆記（2026-11-23）

## 1. 來源與背景

- **開源專案**：`k2-fsa/sherpa-onnx`（Next-gen Kaldi 團隊維護，Apache-2.0 授權，基於 Microsoft ONNX Runtime 的全離線、免 PyTorch 跨平台語音框架）。
- **參考報導**：AI郵報（Philo，2026-11-23），〈[sherpa-onnx 1.57 萬星解析：全離線語音辨識 ASR 與 TTS 框架](https://www.aiposthub.com/sherpa-onnx-15k-stars-offline-voice-asr-tts/)〉。
- **文章盤點之核心模組與實戰建議**：
  - 四大模組：ASR（Zipformer、Whisper、SenseVoice）、TTS（VITS、Kokoro、Matcha-TTS）、VAD（Silero VAD）、語者分離（PyAnnote / 3D-Speaker）與 FAQ Q3 提及的 3–5 秒聲紋辨識。
  - 給開發者的三項建議：(1) 先以預編譯 CLI 跑測試驗證口音準確率；(2) 用 **Silero VAD** 將長音檔切成 15–30 秒短句避免記憶體暴增並過濾背景噪音；(3) 台灣繁體場景於末端接 **OpenCC `s2twp`** 處理兩岸慣用詞彙。

---

## 2. 已於 Taipo 落地與實證結果

我們已將 `sherpa-onnx` 實際整合進 Taipo 並通過多輪量化評測，且實測深度已超越泛用文章的定性描述：

1. **C API 動態載入與 11-struct ABI 零誤差鏡像**（`Sources/TaipoSherpa/SherpaBridge.swift`、`Sources/TaipoSherpa/SherpaOfflineBridge.swift`）：
   - 以 `dlopen` 接入 `~/Library/Application Support/Taipo/runtimes/sherpa-onnx-v2.0.3-osx-arm64/lib/`（`libonnxruntime.dylib` + `libsherpa-onnx-c-api.dylib`），並透過 `taipo-bench exp0-sherpa-abi` 驗證 11 個串流 C struct 佈局一致，離線介面亦依 `clang offsetof` 對齊 `offlineConfigSize = 624` bytes。
2. **Exp 1 串流 Zipformer 淘汰教訓**（`vcore-exp1-tier1-report-2026-11-23.md`）：
   - 雖然 `Zipformer-2023-02-20` 在 100 ms 串流下峰值僅 ~400 MB、`RTF 0.0388–0.0529`，但在 300–350 句 Tier 1 公開語料上 `MER_s2twp_filler` 高達 **`19.50%–24.62%`**（落後基準 `Breeze-ASR-25 q5_0` `8.44%–16.63%` 達 **`5.96–11.33 pp`**），全數觸發 `FAIL_STOP_LOSS` 未進產品線。這驗證「串流低延遲」不能犧牲基本辨識率。
3. **Exp 2 `SenseVoice-Small int8` 突破與 `Spec 030` 實驗旗標上線**（`vcore-exp2-candidates-report-2026-11-23.md`、`docs/specs/030-sensevoice-experimental-flag/spec.md`）：
   - `sensevoice-int8-zh`（`model.int8.onnx` 約 `237.1 MB` + `tokens.txt` 約 `315.9 KB`，`lang = "zh"`、`use_itn = 1`、CPU 4 threads）：
     - `common_voice_zh_tw`（`n=300`）：`MER_s2twp_filler 8.88%`（vs `breeze-q5_0` `8.44%`，`Δ = -0.44 pp`，`PASS_PROMOTE`）、`RTF 0.0269`、峰值 `683.5 MB`。
     - `ascend_mixed`（`n=350`）：`MER_s2twp_filler 15.69%`（vs `breeze-q5_0` `15.63%`，`Δ = -0.06 pp`，統計打平）、`RTF 0.0171`（快約 18 倍）、峰值 `656.2 MB`（比 Breeze `2,014.5 MB` 省約 3 倍），漏字僅 `160`（Breeze `417`）。
   - M1 Pro 實測冷載入僅 **`503.6–565.9 ms`**，故在 `Spec 030` 採 **`OD2 = A`**（啟動不預載、首次語音按需載入、120 秒閒置自動卸載回 `0` 模型記憶體）＋ **`OD1 = B`**（`Sources/TaipoVoice/OpenCCConverter.swift` 內嵌 Apache-2.0 OpenCC `s2twp` 6 份 TSV 詞典與 `zh-TW`/`zh-CN` 切換）＋ **`OD3 = A`**（原樣保留全大寫英文）。

---

## 3. 後續值得向 `sherpa-onnx` 借力／學習的項目（優先序）

1. **P1 — Silero VAD 長語音切段與靜音門檻**：
   - `VoiceSession` 目前免持最長可錄 `60 s` 後整段離線送給 `SenseVoiceRecognizer`。直接重用已引入的 `libsherpa-onnx-c-api.dylib` 掛載 `Silero VAD`，可在長講停頓時切段分批解碼（維持單段低延遲與低記憶體峰值），並先擋掉冷氣、鍵盤或純靜音片段再喚醒 ASR。
2. **P2 — 官方 `XCFramework` 封裝與 CoreML Execution Provider 研究**：
   - 目前 `SherpaOfflineBridge.swift` 硬編碼 `624`-byte 結構體偏移並依賴外部路徑 `dlopen`，且兩個 bridge 皆寫死 `provider = "cpu"`。改採 `sherpa-onnx` 官方 `XCFramework`＋C 標頭綁定可消除跨版 ABI 脆弱性與外掛安裝摩擦，也直接為 `Spec 029` 規劃的 iOS 主 App 聽寫形態鋪路；若後續評估 CoreML EP，須先實測確認靜態 shape 限制與避免重演 ANE 首次編譯過長延遲。
3. **P3 — `SherpaOnnxHomophoneReplacerConfig` 的邊界化評估**：
   - `Sources/TaipoSherpa/SherpaBridge.swift` 已鏡像定義 `dict_dir` / `lexicon` / `rule_fsts` ABI（尚未掛載規則）。可評估作為零神經推論成本的確定性對照基線或有限規則測試，但**嚴禁退化成要求使用者手工維護詞語包**（維持 `docs/specs/029-streaming-asr-eval/spec.md` §2.4 F1 原則）。
4. **P4 — 遠期觀察項目**：
   - **3–5 秒聲紋識別（Speaker Identification）**：文章提及可用於註冊特定說話者，未來若做多人會議或只聽取 Owner 本人聲音時具擴充價值。
   - **降噪前處理與離線標點**（來自對官方 `sherpa-onnx` 文件延伸盤點，前述報導未細談）：如後續評估納入前處理降噪或離線標點模型，須先透過 `taipo-asr` Tier 2 實測確認對真實 `MER` 與記憶體的正負影響。
   - **離線 TTS（VITS / Kokoro / Matcha-TTS）**：維持 Non-goal，避免讓輸入法核心承擔不必要的合成權重。

---

## 4. Taipo 護城河界定：真正壁壘 vs 非壁壘

### 明確「不是」護城河的項目
- **純離線打包 `sherpa-onnx` / `SenseVoice` / `OpenCC s2twp`**：元件皆為 Apache-2.0 或 MIT，開發門檻已大眾化；更重要的是，Exp 2 數據已揭露純聲學開源模型的上限——`ascend_mixed` 即使跑 `SenseVoice int8` 與 `Breeze q5_0`，`MER_s2twp_filler` 仍卡在 **`15.69%` 與 `15.63%`**，其中 `SenseVoice int8` 殘留主要落在 **`zh_homophone_or_near`（166 筆）與 `en_term_oov_or_split`（353 筆）**。單靠替換開源 ASR 模型無法解開台灣繁英混語的最後一哩。
- **右 Shift 熱鍵與浮動音波條 UI**：屬於現代離線語音工具的基本體驗門檻（`Spec 012` 與 `THIRD_PARTY_NOTICES.md` 已明載設計來源）。

### Taipo 真正可累積且具複利的護城河
1. **「大千注音/英混打 ＋ 語音」共用原生 `IMKInputController` 游標管線**（`Sources/TaipoIMEApp/main.swift`）：
   - 不需像獨立浮動視窗工具索取 macOS「輔助使用」權限或靠剪貼簿貼字；鍵盤輸入與語音輸入共用同一進程、游標前上下文讀取與本機個人狀態表。
2. **「零外傳、免強迫詞包」的雙層知識飛輪**（`docs/specs/029-streaming-asr-eval/spec.md` §2.2–2.4、`vcore-exp2-candidates-report-2026-11-23.md` §5.2）：
   - **公開技術與台灣繁中長尾**：以極速低記憶體 `SenseVoice int8`（`~50 ms / ~660–684 MB`）做聲學前端，搭配未來透過**每月進化之離線 Teacher 大模型造資料蒸餾**至 `~150–250 MB` 級別的專用決策模型，將上游大模型進步持續轉化為本機開箱即準的模型複利，不依賴用戶上傳資料。
   - **私人公司代號與人名**：靠本機 1-shot 修正狀態表自動記住，不強迫建立或分享詞語包。
3. **「只打分不生成」的 Prefix-Cached `ClefMini` 決策核心 ＋ 雙軌統計盲測護欄**：
   - `Sources/TaipoDecision/ClefMini.swift` 採用 prefill-only 候選打分（`total = −edit penalty + λ · log P(candidate | context)`），搭配 `persistent kvStep=64`（`vcore-exp0-report-2026-11-23.md` 將變動長語音上下文降至 **`p50 90.6 / p95 121.6 ms`**）與 `mlxCacheLimitBytes = 32 MiB` 鎖住 GPU cache 防止膨脹。
   - 配合 `Sources/TaipoSpeech/EvalStats.swift` 的 Tier 1（公開多說話者）vs Tier 2（本機永不進訓練之盲測 Holdout）嚴格隔離、`SplitMix64(seed: 2026)` 10,000 次成對 bootstrap 與 50/300 不對稱淘汰閘門，確保每個版本都是統計顯著的淨勝才進主線。
4. **macOS IMK 系統級低記憶體生命週期與真實物理細節護欄**：
   - 以 `phys_footprint`（揭露 RSS 會低估 GGML Metal / 壓縮記憶體達 `410 MiB`）為準繩，實作 `OD2=A` 按需載入＋120 秒閒置卸載（`Sources/TaipoVoice/SenseVoiceRecognizer.swift`）與雙後端嚴格先卸載後啟用互斥（`Sources/TaipoVoice/VoiceRecognizerRouter.swift`）。
   - 包含 `Sources/TaipoVoice/CoreAudioOutputMute.swift` 錄音期間自動靜音系統輸出與當機重啟復原、以及 `VoicePrivacyLog` 與 `Spec 019 G19` 對辨識原文、音訊與個人家目錄絕對路徑的嚴格隔離。
