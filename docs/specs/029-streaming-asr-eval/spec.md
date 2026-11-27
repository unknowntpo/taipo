# Spec 029: 串流聲學前端 300 句精度與休止符延遲評測（實驗 1）

Status: Accepted（2026-11-23，Owner 核准四大架構決策、ED1–ED6 與 Tier 1 公開評測開工）
Date: 2026-11-23
Traceability: enforced
Builds on: `docs/pm/pm-voice-pattern-language.md`（§6–9、Owner Q1–Q9）、`vcore-exp0-report-2026-11-23.md`（`a403ff1`）、`vcore-exp0b-sherpa-report-2026-11-23.md`（`441810d`）、`docs/specs/011-asr-eval/spec.md`、`docs/specs/012-voice-input/spec.md`、`docs/specs/019-open-development/spec.md`、`docs/specs/026-eval-loop/spec.md`（`Spec 026` Draft）

---

## Owner 決議承接（Exp 0-B Option A ＋ 四大架構定案，2026-11-23）

### 1. Exp 0-B Option A 實驗期分項記憶體上限（明定十進位 MB 為準）

2026-11-23 Owner 正式拍板採用 `vcore-exp0b-sherpa-report-2026-11-23.md` 第 7 節 **選項 A（明定十進位 MB 為準）**，核准 `Qwen3-0.6B-MLX-4bit`（`persistent kvStep=64`）＋ `sherpa-onnx Streaming Zipformer Bilingual int8` 組合在 **Q1-B 實驗期（實驗 0-B 至實驗 2）** 採用下列分項上限：

1. **純聲學穩態增量**（`post-sherpa-round-5 − baseline`）：**`≤ 430 MB` 十進位**（對應二進位對照 `≤ 410 MiB` ≈ `410.08 MiB`；Exp 0-B 實測全距 `366.5–418.2 MB` / `349.5–398.8 MiB`）。
2. **並發後總同框增量**（`post-concurrent − post-clef-only`）：**`≤ 450 MB` 十進位**（對應二進位對照 `≤ 429 MiB` ≈ `429.15 MiB`；Exp 0-B 同框實測全距 `373.2–429.0 MB` / `355.9–409.1 MiB`）。
3. **同框整程序峰值**（`/usr/bin/time -l` `peak memory footprint`）：**`≤ 1,050 MB` 十進位**（對應二進位對照 `≤ 1,001 MiB` ≈ `1,001.36 MiB`；Exp 0-B 實測全距 `946.5–981.1 MB` / `902.7–935.6 MiB`）。

### 2. 2026-11-23 Owner 四大架構定案

1. **終極記憶體口徑與 ML 蒸餾路線**：平時打字常駐 **`≤ 500 MB`**（可採按需載入聲學 `308–482 ms`＋閒置卸載），語音＋決策同框峰值 **`≤ 700–800 MB`**；Owner 將藉本產品學習 ML，以 **Leverage 每月進化的 Teacher 大模型離線造資料／蒸餾升級本機小模型**為長期路線（決策核心蒸餾至 `~150–250 MB`，同框約 `~610 MB` 穩定閉合，且不為 iOS 鍵盤 Extension 硬砍模型——因 iOS 自訂鍵盤不可開啟麥克風，未來 iOS 將採主 App 聽寫形態）。
2. **實驗 1 四組對照與不對稱提前淘汰閘門**：零新模型下載；對照組為 `breeze-q5_0`（淘汰參考冠軍）vs `zipformer-int8-greedy` vs `zipformer-int8-beam` vs `zipformer-int8-beam-hotwords`（不下載 Apple `zh_TW` 資產）。採**不對稱閘門**：**滿 `≥ 300 句` 才可宣稱勝出／晉級，但前 `≥ 50 句` 若 `MER_s2twp_filler` 95% CI 下界已 `> 12.0%`，立刻標註 `EARLY_ELIMINATED` 提前淘汰**。
3. **雙層語料嚴格隔離（防對 Owner 聲音過擬合）**：
   - **Tier 1（公開多說話者基準集，`≥ 300 句`）**：用於開發、調參與開源基座對照（下載來源與授權須經 Owner 事前核准）。
   - **Tier 2（Owner 真人真實環境盲測 Holdout，本機私有）**：**絕不進入訓練集或調參集**，專門檢驗 Taipo 不被訓練集綁住、能真正適應真實環境（先 50 句提前淘汰檢查 → 補滿 300 句定案）。兩層永遠分開計分與記錄，**嚴禁混算**。
4. **F1 零外傳與「終極不需要詞語包」北極星**：主打私有化之使用者天然傾向不分享任何詞語包或資料；系統設計嚴禁假設依賴使用者分享成長，且嚴禁任何強迫或誘導貢獻資料之意圖。長期核心是透過每月 Teacher 蒸餾把公開領域術語直接吸收進小模型、**開箱即準不需手動掛詞語包**，只保留未公開公司代號／個人人名由本機 1-shot 狀態表自動學習。

---

## Intent

在 **Tier 1（公開多說話者）與 Tier 2（Owner 真人盲測 Holdout，≥ 300 句分開計分）** 凍結台灣華語／中英夾雜語料上，以同一套 Swift 真串流管線量測 `zipformer-int8-greedy`（`B3`）、`zipformer-int8-beam`（`B4`）與 `zipformer-int8-beam-hotwords` 相對於現行基線冠軍 `breeze-q5_0` 的 **`MER_s2twp_filler`**、成對 sentence-level bootstrap 95% CI、**休止符（`rule2`）出字延遲**與匿名錯誤類型分布，產出可稽核且不含原文／個資的公開實驗紀錄，以客觀數據決定：
1. `Zipformer int8`（是否搭配 Hotwords）是否通過不對稱淘汰閘門並具備進入 **實驗 2**（快記憶＋召回＋`Qwen3-0.6B` 決策修正，依 PM §8 吃實驗 1 真實錯誤輸出）的資格；
2. 後續應優先採用 `greedy_search`（並發近持平）或 `modified_beam_search`（支援熱詞但須權衡 Exp 0-B 觀察到的間歇並發 `Clef-mini` 延遲退化）。

---

## Evidence

- `Spec 011`（2026-10-26）30 句真人錄音顯示 `Breeze-ASR-25`（MLX）`s2twp` MER 為 `4.9%`，`Apple SpeechTranscriber` 為 `14.9%`。
- `Spec 026` Draft（2026-11-14）Evidence 實測對 30 句真人錄音做 sentence bootstrap 得 MER `6.4%`（`21 ÷ 328` token）、**95% CI 高達 `[3.3%, 10.2%]`**（寬度 `6.9 pp`），統計檢定力不足以分辨候選模型；偵測 `~1 pp` 差異需要 **≥ 300 句** 凍結語料。
- **實驗 0-A**（`vcore-exp0-report-2026-11-23.md`, commit `a403ff1`）：`Breeze q5_0` 與 `Qwen3-0.6B-MLX-4bit` 同框常駐達 **`2,415.5 MiB`**（`+1,953.2 MiB`）、峰值 **`2,440.3 MiB`**，且僅 3.0 s 非串流辨識即耗 `2,083.5 ms`，無法滿足終極 `< 500 MB` 與串流休止符目標。
- **實驗 0-B**（`vcore-exp0b-sherpa-report-2026-11-23.md`, commit `441810d`, Stage 5 Round-3 `PASS`）：`Streaming Zipformer Bilingual int8` 較 `Breeze q5_0` 穩態節省 **`1.53–1.54 GiB`**（`−65%`），`B3 greedy` 同框中位 `843.8 MiB`／`RTF 0.0338`／並發近持平，`B4 beam` 同框中位 `838.3 MiB`／`RTF 0.0403`／存在間歇並發 `Clef` 退化（最差 `p95 140.5 ms`）。然而實驗 0-B 僅跑單一合成音檔檢驗系統記憶體，**台灣口音與中英夾雜實際 `s2twp MER` 與真實口語停頓切句延遲尚未實測**。

---

## Example

以下全部使用公開非私有語料（`Spec 011` Example 與 `Data/asr-eval/sentences.example.tsv` `s01–s03`），示範實驗 1 的評分口徑、休止符量測與脫敏輸出：

1. **評分口徑對照（`Spec 011` 例句 + 語助詞）**：
   - 參考文字（`8` tokens）：`這個 API 的 timeout 有點 short`
   - 假設簡體含語助詞串流輸出：`嗯 这个 API 的 timeout 有点 short`
   - **Raw MER**（`FillerFilter` 前、無繁簡轉換）：`嗯`、`这`、`个`、`点` 共 `4` 錯 → **`4 / 8 = 50.0%`**。
   - **實驗 1 主指標 `MER_s2twp_filler`**（先經 OpenCC `s2twp`，再經 Swift `FillerFilter.clean(_:)` 移除句首獨立語助詞 `嗯` 與空格）：輸出還原為 `這個 API 的 timeout 有點 short` → **`0 / 8 = 0.0%`**。

2. **串流 100 ms chunk ＋ 休止符延遲格式（JSONL 擴充欄位，向後相容 `TaipoSpeech.ResultRecord`）**：
   ```json
   {"id":"s01","engine":"zipformer-int8-greedy","text":"請幫我把會議改到星期四下午","seconds":0.24,"audio_seconds":3.10,"first_token_ms":185.0,"endpoint_latency_ms":13.5,"endpoints":1,"rule2_s":0.6}
   ```

3. **公開可入 repo 脫敏摘要（禁止出現任何句子原文與私有路徑名稱）**：
   - `tier`: `"public_tier1"` 或 `"private_holdout_tier2"`（分開計分、不混算）
   - `champion`: `breeze-q5_0` vs `candidate`: `zipformer-int8-*`（`ΔMER = champion − candidate`、`95% CI = [lo, hi]`、`endpoint_p50_ms / p95_ms`、`option_a_budget_ok`）
   - `error_breakdown`（僅計數，零文字）：`{ simplified_residual, zh_homophone_or_near, en_term_oov_or_split, omission_or_truncation, insertion_or_filler_miss }`

---

## Forces（約束）

| Force | 內容與在本實驗的表現 |
|---|---|
| **FC1 零外傳與隱私保護（F1, `Spec 019`）** | 真人語音與 `~/Library/Application Support/Taipo/asr-eval/`、`private/` 語料永不進 git、永不列印原文到公開報表或 log；公開 repo 不得出現 `/Users/<name>/`（`Spec 019 G19`）。 |
| **FC2 統計顯著性與樣本量（`Spec 026` M2）** | 不對稱閘門：`50` 句可提前淘汰（95% CI 下界 `> 12.0%` → `EARLY_ELIMINATED`），必須滿 `≥ 300` 句才能宣稱勝出／晉級；固定 `SplitMix64(seed: 2026)` 10,000 次 bootstrap。 |
| **FC3 實作架構真實性（F8, `SherpaBridge`）** | 必須將 `SherpaBridge.swift` 抽離為共用 `TaipoSherpa` target，以同一份 11-struct C ABI `diff == 0` Swift 實作執行 100 ms 串流分塊與 `modified_beam_search` + `hotwords`。 |
| **FC4 休止符與延遲體感（F5, Q2-B）** | 休止符 `rule2` 預設 `0.6 s`（可調 `0.5–0.7 s`）；獨立量測 `first_token_ms`、`endpoint_latency_ms` 與 RTF（對照實驗期 `p50 ≤ 300 / p95 ≤ 500 ms`）。 |
| **FC5 實驗期 Option A 記憶體護欄（F2, Q1-B）** | 驗證符合十進位 `≤ 430 / ≤ 450 / ≤ 1,050 MB` 上限；`B3 greedy` 與 `B4 beam` / `beam+hotwords` 並陳比較延遲與準度取捨。 |
| **FC6 線上產品零侵入** | 實驗 1 僅改 `Package.swift`、`TaipoSherpa`、`TaipoSpeech`、`taipo-asr` 與測試，不改動 `TaipoIMEApp`、`MicrophoneRecorder.swift`、`Voice.swift`、`Spec 012 W5` 與 `pm/taipo`。 |

---

## Problem & Solution Space

既有 `taipo-asr` 只有整句離線 `taipo-asr`（`WhisperRecognizer`）與 `apple`（`SpeechTranscriber`），缺乏 `sherpa-onnx` 串流、`hotwords`、`MER_s2twp_filler`、不對稱 50/300 閘門、Tier 1/Tier 2 隔離、休止符延遲與 `Spec 026` 成對 bootstrap；且 `SherpaBridge.swift` 位於 `taipo-bench` 無法跨 target 共用。

- **採用方案**：抽離 `Sources/TaipoSherpa/SherpaBridge.swift`（保留 `taipo-bench` 所有功能不變），擴充 `TaipoSpeech`（`EvalStats.swift`、`Corpus.swift`、`Report.swift`）與 `taipo-asr`（`manifest` / `transcribe` / `score --compare --summary-out`）。

---

## Behavior

1. **共用 `TaipoSherpa` Target 與線程／熱詞配置（對應 FC3, FC5, FC6）**：
   - 以 `git mv` 將 `Sources/taipo-bench/SherpaBridge.swift` 抽出為 `Sources/TaipoSherpa/SherpaBridge.swift`，維持 `exp0-sherpa-abi` 11 個 C struct `diff == 0` 與 `exp0-coresident-sherpa` 完全不變；不觸碰 `TaipoIMEApp`、`Voice.swift`、`MicrophoneRecorder.swift` 與 `Spec 012 W5`。
   - `taipo-asr` 支援 `zipformer-int8-greedy`、`zipformer-int8-beam` 與 `zipformer-int8-beam-hotwords`。若傳入熱詞給非 `modified_beam_search`、或缺少熱詞檔／`bpe.vocab`／dylib／模型檔，必明確拋錯終止，絕不靜默忽略或 fallback。

2. **100 ms 真串流模擬與休止符延遲量測（對應 FC3, FC4）**：
   - 以每次 100 ms（1,600 samples）餵入 16 kHz mono WAV ＋ 0.8 s 靜音尾段，預設 `rule1 = 2.4s`, `--rule2-s`（預設 `0.6s`）, `rule3 = 20.0s`，逐句紀錄 `seconds`、`first_token_ms`、`endpoint_latency_ms` 與 `endpoints`。
   - **欄位定義**：`first_token_ms` 為串流開始至首度輸出非空 partial token 或字數的壁鐘耗時；`endpoint_latency_ms` 僅於 `isEndpoint == 1`（`endpoints > 0`）觸發時，量測自該觸發靜音分塊解碼前至段落確認可出字之壁鐘耗時；`endpoints == 0` 的句子不得寫入或計入 `endpoint_p50_ms` / `endpoint_p95_ms`。

3. **雙層語料凍結、不對稱 50/300 提前淘汰閘門與 Manifest 檢核（對應 FC1, FC2, FC4）**：
   - 嚴格標記 `tier`（`public_tier1` 或 `private_holdout_tier2`），嚴禁跨 `tier` 混算或比較。
   - `taipo-asr manifest` 產出與驗證全文 `corpus_sha256` 及逐 WAV `sha256`。
   - 不對稱判定：`--set synth` 一律輸出 `SYNTH_SMOKE_ONLY`；`50 ≤ scored < 300` 且候選 `MER_s2twp_filler` 95% CI 下界 `> 12.0%` 一律輸出 `EARLY_ELIMINATED`；`scored < 300` 且未提前淘汰一律輸出 `UNDERPOWERED_INCONCLUSIVE`；`scored >= 300` 非 `synth` 進入最終判定：`MER_s2twp_filler > 12.0%` → `FAIL_STOP_LOSS`，若（`MER_s2twp_filler <= 8.0%` 或對基準 `ΔMER` 95% CI 下界 `>= -4.0 pp`）且延遲滿足 `endpoint_p50_ms <= 300 ms`、`endpoint_p95_ms <= 500 ms`（離線無串流延遲則豁免）→ `PASS_PROMOTE`，其餘 → `HOLD_REVIEW`。

4. **JSONL 向後相容擴充欄位（對應 FC3, FC4）**：
   - 保留 `id`、`engine`、`text`、`seconds`、`audio_seconds`，新增可選欄位 `first_token_ms`、`endpoint_latency_ms`、`endpoints`、`rule2_s`。

5. **聯合主指標 `MER_s2twp_filler` 與 `Spec 026` 成對 Bootstrap（對應 FC2）**：
   - 先 OpenCC `s2twp` 再 `FillerFilter.clean(_:)` 計分；以固定 `SplitMix64(seed: 2026)` 執行 10,000 次句級重抽，計算候選單體 `MER` 95% CI 與成對 `ΔMER = MER_champion − MER_candidate` 95% CI、`P(ΔMER > 0)`、`improved / tied / regressed`。

6. **脫敏錯誤分類與隱私零洩漏公開摘要（對應 FC1, FC6）**：
   - 依編輯路徑把錯誤歸類為 `simplified_residual`、`zh_homophone_or_near`、`en_term_oov_or_split`、`omission_or_truncation`、`insertion_or_filler_miss`（僅計數、零文字）。
   - 寫出公開摘要 JSON 前執行 `PrivacyScanner`，確保無原文、無 `/Users/<name>/` 且包含完整中繼欄位與 Option A 上限檢核。預設不顯示 worst-N 文字，僅顯式加 `--show-worst` 時於本地終端印出。

---

## 5-Step Simplification Review

1. **質疑需求**：先做 Tier 1 公開多說話者基準＋Tier 2 Owner 盲測 Holdout 精度量測，才能決定 `greedy` vs `beam` vs `hotwords` 與後續蒸餾投資優先序。
2. **刪除**：不下載 SenseVoice / Paraformer / Apple `zh_TW`、不改線上 IME、不建完整 MLflow CI 管線。
3. **簡化**：抽出 `TaipoSherpa` 共用 Swift bridge；復用 `FillerFilter` 與 `scripts/asr/s2twp.py`；擴充 `ResultRecord` 可選欄位維持舊測試 100% 相容。
4. **縮短驗證週期**：統計、閘門、熱詞檢核與隱私掃描全數 Swift 單元測試覆蓋；合成語音端對端驗證。
5. **自動化**：全部測試以 `Y*` ID 納入 `check-traceability`、`swift test` 與 `G19` 公開洩漏檢查。

---

## Acceptance

### Behavior
- Y1：具名測試：`zipformer-int8-greedy`、`zipformer-int8-beam` 與 `zipformer-int8-beam-hotwords` 串流欄位與 `ResultRecord` schema 寫入與舊版 JSONL 向後相容性皆通過。
- Y2：具名測試：`MER_s2twp_filler` 先 `s2twp` 再 `FillerFilter.clean(_:)`，Example 句 raw MER 為 `4/8`、轉換過濾後為 `0/8`。
- Y3：具名測試：`SplitMix64(seed: 2026)` 句級成對 bootstrap（10,000 次）具決定性，換 seed 或改分數會改變 CI（正向對照），且 `ΔMER = champion − candidate`。
- Y4：具名測試：`rule2_s` 正確填入 `SherpaOnnxOnlineRecognizerConfig` 實際 C 結構、空音訊回傳空結果且不產生 `endpoint_latency_ms`，且真實語音＋靜音尾段在 100 ms 串流下觸發 `endpoints >= 1` 並產生有限 `first_token_ms`／`endpoint_latency_ms`。
- Y5：具名測試：匿名 `ErrorBreakdown` 分類器對簡繁殘留、同音錯別字、英文錯拼、漏字刪除與插字冗字計數正確歸類。
- Y6：具名測試：`OptionABudgetCheck` 依十進位上限（`≤ 430` / `≤ 450` / `≤ 1,050 MB`）判別合規與超標正向對照。
- Y17：具名測試：`SherpaOnlineRecognizer.validateConfig` 對 `modified_beam_search`＋熱詞＋`bpe.vocab` 通過，對 `greedy_search`＋熱詞或缺檔必報錯拒絕。

### Failure and retry
- Y7：具名測試：不對稱 50/300 閘門邊界——`n = 50` 且 CI 下界 `> 12.0%` 回傳 `EARLY_ELIMINATED`；`n = 50` 或 `299` 且 CI 下界 `≤ 12.0%` 回傳 `UNDERPOWERED_INCONCLUSIVE`；`n = 300` 非 `synth` 可進最終判定。
- Y8：具名測試：`--set synth` 執行強制輸出 `verdict = "SYNTH_SMOKE_ONLY"`，不得宣稱勝出或晉級。
- Y9：具名測試：雙引擎 `id` 集合不一致或 `CorpusManifest` 檔案 `sha256` 遭篡改時 fail-closed 失敗。
- Y10：具名測試：損毀 JSONL、重複 `id`（取最後一筆）、空音檔／空白輸出（`endpoints = 0`, `first_token_ms = nil`, MER `= 1.0`）不崩潰。
- Y11：具名測試：缺少 `sherpa-onnx` dylib 或模型目錄時拋出人類可讀錯誤，不靜默 fallback。
- Y12：具名測試：`s2twp` 缺失或行數不符時安全降級為 `nil`，且 `taipo-asr score --summary-out` 在 `s2twp` 不可用時 `mer_s2twp_filler` 必保持 `nil`（不寫入 `mer_raw` 冒充 `s2twp`）。
- Y18：具名測試：跨 `tier`（`public_tier1` vs `private_holdout_tier2`）比較必拋出 `tierMismatch` fail-closed，嚴禁混算成績。

### Budget
- Y13：[measure] `Data/asr-eval/sentences.example.tsv` 合成語音端對端執行 `synth` → `zipformer-int8-greedy/beam/beam-hotwords` → `score --summary-out`，驗證 RTF ≤ 0.25、`SYNTH_SMOKE_ONLY` 與 Option A 欄位齊全。
- Y14：[manual] 於 Tier 1 公開基準集（`OpenFormosa/common_voice_25_zh-TW` `CC0-1.0` 與 `CAiRE/ASCEND` `CC-BY-SA-4.0` `test` split）及 Tier 2 Owner 真人盲測 Holdout（分開計分）完成評測與報告。

### Observability
- Y15：具名測試：`PublicEvalSummary` JSON 必含 `git_commit`、`git_dirty`、`hw_model`、`os_version`、`corpus_sha256`、`tier`、`scored_count`、`rule2_s`、`verdict` 與 `delta_ci95`。
- Y16：具名測試：`PrivacyScanner` 與 CLI 保護——確保公開摘要 JSON、標準輸出及預設（未帶 `--show-worst`）`score` 輸出皆不含私有參考／辨識原文及 `/Users/<name>/` 絕對路徑（含正向對照與真實 CLI 實測）。

---

## Known Limitations

- Exp 0-B `B4`（`modified_beam_search`）間歇並發 `Clef` 延遲退化（最差 `p95 140.5 ms`）仍低於終極 300 ms 門檻；實驗 1 將量化 `beam`／`beam+hotwords` 相對於 `greedy` 之實際 MER 收益再決策是否保留。
- 靜態 WAV 100 ms 切塊無法完全還原真實麥克風環境底噪起伏，手感留待實驗 3 驗證。

---

## Non-goals

- 不在本實驗修改線上 `TaipoIMEApp`、`Voice.swift`、`MicrophoneRecorder.swift`、`Spec 012 W5` 或讀取 `~/Library/Application Support/Taipo/asr-eval/`、`user.json`、`private/`。
- 不強迫或依賴使用者分享詞語包或個人資料作為系統前提。
