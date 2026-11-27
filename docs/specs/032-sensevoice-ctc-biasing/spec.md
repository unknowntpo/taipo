# Spec 032: SenseVoice CTC 解碼時用使用者詞彙加權（contextual biasing）

Status: Accepted（2026-11-24，Owner 接受本 spec 並核准 Stage A；OD1–OD10 採建議值；Stage B、C 的核准事項仍待 Owner）
Date: 2026-11-23
Traceability: pending（Stage B 實作時改為強制檢查；spec-only 時 check-traceability 才會通過，前例見 Spec 025、Spec 031）
Builds on: Spec 029（Tier 1／Tier 2、`MER_s2twp_filler`、成對 bootstrap）、Spec 030（SenseVoice 實驗旗標、`VoiceRecognizerRouter`、Z2 FIFO gate、`VoicePrivacyLog`）、Spec 010（清除學習）、`vcore-exp3b-sensevoice-logits-report-2026-11-23.md`（Exp 3-B）、`vcore-exp3-breeze-prompt-report-2026-11-23.md`（Exp 3）、`vcore-exp1-tier1-report-2026-11-23.md`（Exp 1）、`vcore-exp2-candidates-report-2026-11-23.md`（Exp 2）、`docs/research/vcore-fable-sherpa-onnx-independent-review.md`（§4.1、§5、§6）
Related: Spec 031（語音即時預覽，Draft，另一位 agent 撰寫；acceptance 前綴 `J`）

## 名詞

- **CTC（Connectionist Temporal Classification）**：SenseVoice 的輸出層。模型對每一格（frame）輸出全部 token 的分數，解碼器再把格子序列合成文字。
- **logits**：模型對每一格、每個 token 輸出的未正規化分數。
- **greedy 解碼**：每格取分數最高的 token，合併重複、去掉 blank。Spec 030 目前用這個方法。
- **prefix beam search**：每格保留分數最高的數個候選前綴（beam），而不是只保留一個。
- **詞彙加權（contextual biasing）**：解碼時，若候選前綴正在拼出詞彙表中的詞，就加分。本 spec 中「加權」一律指這件事。
- **字典樹（trie）**：把詞彙表中每個詞的 token 序列存成樹，用來判斷前綴是否正在拼出某個詞。
- **詞彙表**：一次解碼使用的詞清單。
- **LFR（low frame rate）**：把 7 格 fbank 疊成一格、每次前進 6 格的降採樣。
- **CMVN（cepstral mean and variance normalization）**：用模型附帶的 `neg_mean`、`inv_stddev` 正規化特徵。
- **ORT（ONNX Runtime）**：執行 `model.int8.onnx` 的推論函式庫。
- **ITN（inverse text normalization）**：把口語數字等轉成書寫形式的模型選項。
- **洩漏上界（leak upper bound）**：詞彙表含該句參考文本的詞。真實使用者字典不保證含這些詞，所以這個條件的結果是收益的上界，不是預期收益。
- **誤觸（false insertion）**：詞彙表中有、但該句沒說的詞，因加權而出現在輸出中。
- **三種 greedy 結果**（本 spec 只用這三個名稱）：
  - `greedy-sherpa`：Exp 2 凍結的 sherpa-onnx 結果 JSONL（引擎名 `sensevoice-int8-zh`）。
  - `greedy-compat`：自建管線，刻意複製 sherpa-onnx「丟掉前 4 個輸出 token」的行為。
  - `greedy-frame4`：自建管線，從第 4 格（0 起算）開始解碼。本 spec 所有加權條件的 ΔMER 都對它計算。

## Intent

Owner 用 SenseVoice 實驗後端說中英夾雜句時，英文詞常被拼錯或拆開，中文常出同音字。Owner 的輸入法已經在本機累積了他自己的詞。本 spec 讓 SenseVoice 解碼時參考這些本機詞，使 Owner 說過、打過的詞更容易被正確辨識，而且：

1. 詞彙從不離開本機。
2. 加權失敗時，Owner 仍拿到與今天相同的無加權 greedy 結果，輸入法不會當掉，也不會改用 Breeze。
3. 每句多花的解碼時間在 5 ms 以內（推論加權減去 greedy，見 Q30）。

可觀察的結果：在 Tier 1 上，加權條件的 `MER_s2twp_filler` 相對 `greedy-frame4` 有成對 bootstrap 95% CI 可證明的改善，且只放干擾詞時不退步；在 Tier 2 上，Owner 的真實字典不使 MER 退步。

本 spec 是審查文件 §4.1、§6 第 4 點所說「第一個把語音接上 IME 資產的切片」：只有 IME 擁有使用者字典，單純包裝 sherpa-onnx 的聽寫工具做不到。

## Evidence

1. **logits 可以取得，前處理可以重現。**（Exp 3-B §2、§3，2026-11-23 18:45–19:00，M1 Pro，repo `6ad1e0d`）
   - 模型輸入 `x [N, T, 560]`、`x_length`、`language`、`text_norm`；輸出 `logits [N, T+4, 25055]`。
   - 前 4 格是語言、情緒、事件、ITN 標籤。logits 未正規化，每格 logsumexp 最大約 45，beam search 前必須做 log-softmax。
   - metadata：`lfr_window_size=7`、`lfr_window_shift=6`、`normalize_samples=0`；`lang_zh=3`、`lang_en=4`；`with_itn=14`、`without_itn=15`。
   - 自建管線（WAV → fbank → LFR → CMVN → ORT → greedy → `tokens.txt`）與 sherpa-onnx 一致：10/10，擴大到 200/200。
   - LFR 補幀必須照 sherpa-onnx v2.0.3 `lfr.cc`：左側補 3 格第 0 格，右側用最後一格補滿，輸出 ceil(T/6) 格。不補幀時 30 句只有 25 句一致。
2. **sherpa-onnx 有固定丟 token 的缺陷。**（Exp 3-B §3）sherpa-onnx 丟掉「前 4 個輸出 token」，不是「前 4 格」。10 句中有 1 句某個標籤格是 blank，第一個正文 token 因此被丟掉。
3. **sherpa-onnx 不給 logits，現成加權設定會讓程序結束。**（Exp 3-B §1）C API 的結果只有已輸出 token 的 `ys_log_probs`。對 SenseVoice 設 `decoding_method="modified_beam_search"` 或呼叫 `CreateOfflineStreamWithHotwords`，程序以 exit 255 結束，不回傳錯誤。在 IME 內這等於輸入法當掉。
4. **成本估計。**（Exp 3-B §4、§5，load average 23–42，數字偏悲觀）
   - ORT 推論中位數 49.8 ms（32–78 ms）；sherpa-onnx 解碼中位數 52.0 ms；自建全管線 53.2 ms。
   - 200 句最長 191 格，logits 約 19 MB float32。
   - 估計：每格取 top-k（約 16）加字典樹延續 token，beam 寬 4–8，191 格約 2.5 萬次展開，Swift 每句 5 ms 以內（推論，未量測）。
   - ORT 標頭檔：sherpa-onnx runtime 內的 `libonnxruntime.dylib` 是 1.28.2，但沒有 `include/`。需要另取 1.28.2 版 `onnxruntime_c_api.h`；ABI 相容性未驗證。
5. **Breeze `initial_prompt` 連洩漏上界都沒有改善。**（Exp 3 §4，`ascend_mixed` 前 50 句）C2（該句全部英文詞＋10 干擾詞）`ΔMER −0.49 pp`，95% CI `[−2.14, +1.13]`，`P(better)=0.247`。英文詞錯誤最多只少 4 個，漏字卻多 2–6 個。所以本 spec 選 SenseVoice CTC，不選 Breeze prompt。
6. **zipformer 通用熱詞沒有效果。**（Exp 1 §2、§6）50 個通用科技詞與 Tier 1 幾乎不重疊；`beam-hotwords` 與 `beam` 在三個資料集差距在 0.3 pp 內。結論：詞彙必須與使用者說的內容有關，所以詞彙來源是使用者字典，不是通用詞表。
7. **SenseVoice 的錯誤集中在英文詞與同音字。**（Exp 2 §錯誤分類，`sensevoice-int8-zh`）
   - `ascend_mixed`（n=350）：`en_term_oov_or_split` 353（Breeze 171），`zh_homophone_or_near` 166，`omission_or_truncation` 160。MER 15.69%。
   - `common_voice_zh_tw`（n=300）：`zh_homophone_or_near` 186，`en_term_oov_or_split` 0。MER 8.88%。
   - SenseVoice 與 Breeze 總 MER 打平，是因為 SenseVoice 漏字少，抵銷了英文詞的劣勢（審查 §5 第 2 點）。英文詞錯誤正是加權能處理的類型。
8. **`tokens.txt` 的實況。**（本 spec 起草時以只計數的 `grep` 量測，2026-11-23，未讀任何句子）
   - 25,055 行，與 logits 最後一維相同。
   - 以 `▁` 開頭的 token 11,243 個；純小寫英文 token 7,878 個；純大寫英文 token 189 個。
   - 簡體與繁體字都有獨立 token：`这`、`這`、`软`、`軟`、`体`、`體`、`么`、`麼` 各 1 個。
   - 推論：Spec 030 OD3 記錄 SenseVoice 常輸出全大寫英文，但 token 表以小寫為主。大寫的來源（模型行為或 sherpa-onnx 後處理）未查明，Stage A 要確認（見 FC12）。
9. **使用者字典只有兩樣東西。**（`Sources/TaipoCore/UserDictionary.swift:15-19`）
   - `choices`：按鍵字串 → 定稿文字。包含詞庫內已有的詞。
   - `words`：`text`、`language`（`zh`／`en`）、`keys`。只收詞庫沒有的新詞（`Sources/TaipoCore/Decoder.swift:440-448`）。
   - 沒有次數、時間或上下文。`UserDictionary` 是 `TaipoCore` 的 internal 型別；`TaipoVoice` 不相依 `TaipoCore`（`Package.swift:52-53`）。

## Example

本節只用上面已量測的值。逐 token 的拆法是**示意**：本 spec 不收錄真實辨識文字，也沒有讀 `tokens.txt` 的內容（只計數）。

情境：Owner 開著 Spec 030 實驗旗標，Stage C 已完成，加權開關開啟。Owner 曾用鍵盤打過英文詞 `Kubernetes`。這個詞不在 Taipo 英文詞庫（`Sources/TaipoCore/Resources/en.tsv`，97,227 行，2026-11-23 以 `grep -cix` 計數為 0），所以 `user.json` 的 `words` 有一筆 `{"text":"Kubernetes","language":"en","keys":"kubernetes"}`。對照：`timeout` 在詞庫中（計數 1），所以永遠不會進 `words`。Owner 說一句示意句「把 Kubernetes 的 timeout 調短」。

1. 假設錄音 3.1 s，16 kHz mono。前處理得 fbank 約 310 格 → LFR 後 ceil(310/6) = 52 格 → ORT 輸入 `x [1, 52, 560]`，`language=3`（zh），`text_norm=14`（with ITN）。
2. ORT 輸出 `logits [1, 56, 25055]`。第 0–3 格是標籤，解碼器從第 4 格開始。
3. 詞彙表建字典樹：`Kubernetes` 用 `tokens.txt` 最長匹配拆成例如 `▁ku`、`ber`、`net`、`es`（示意）。中文詞依 OD7 轉成 token 序列。
4. greedy（`greedy-frame4`）假設輸出 `把 COOPER NETS 的 timeout 调短`（示意）：英文詞拼錯，記為 `en_term_oov_or_split`。
5. prefix beam search（beam 寬 8，每格 top-16 加字典樹延續 token）：前綴每拼出 `Kubernetes` 的下一個 token 就加分；若拼到一半就離開字典樹，已加的分數全部扣回。輸出 `把 kubernetes 的 timeout 调短`（示意）。
6. 後處理照 Spec 030：OpenCC `s2twp` → `FillerFilter.clean(_:)` → 送出「把 kubernetes 的 timeout 調短」。大小寫還原不在本 spec 範圍（Non-goals）。
7. `os.Logger` 記一筆：`backend=sensevoice-ort`、`bias_words=1`、`bias_applied=true`、`decode_ms`、`chars`。不記詞、不記文字。
8. 失敗情境：若第 5 步拋錯或超過時間上限，解碼器對同一份 logits 回傳第 4 步的 greedy 結果並記 `bias_fallback`。Owner 照常拿到文字，浮動條不顯示錯誤，不載入 Breeze。

## Forces（約束）

標 ★ 的 Force 需要 Owner 表態；其餘由 agent 依來源決定。

| ID | Force | 來源 | 種類 |
| --- | --- | --- | --- |
| FC1 | 詞彙與語音永不離開本機；log 不含詞、文字、音訊或家目錄路徑。 | Spec 029 Owner 定案 §2.4、Spec 030 FC6／Behavior 7 | 硬限制 |
| FC2 | 系統不依賴、也不誘導使用者分享詞庫；詞彙只來自本機自動累積的字典。 | Spec 029 Owner 定案 §2.4（「終極不需要詞語包」） | 硬限制 |
| FC3 | IME 內永遠不可使用會讓程序 exit 255 的 sherpa-onnx 設定（SenseVoice 的 beam search 與 hotwords）。 | Exp 3-B §1 | 硬限制 |
| FC4 | 加權失敗時退回同一份 logits 的無加權 greedy，不退回 Breeze，不顯示錯誤。 | Owner 任務說明（2026-11-23）；Spec 030 FC5 | 品味 |
| FC5 | ORT、模型或前處理失敗仍是可見錯誤（Spec 030 Z7），不送字、不退回 Breeze。 | Spec 030 FC5、Z7 | 硬限制 |
| FC6 ★ | 推論加權每句最多多 5 ms（同一份 logits 上加權解碼減 greedy 解碼）。 | Owner 任務說明（2026-11-23）；Exp 3-B §5 估計 | 品質 |
| FC7 ★ | 記憶體：語音峰值不超過 Spec 030 Z10 的 850 MB。Owner 另有同框峰值目標 700–800 MB。 | Spec 030 Z10；Spec 029 Owner 定案 §2.1 | 硬限制（兩個數字衝突，見下） |
| FC8 ★ | 誤觸要量化並設上限：使用者寧可漏一個詞，也不要沒說的詞出現在文字中（假設，待 Owner 確認）。 | Exp 3-B §6.2；Exp 3 §4.1 | 品味（假設） |
| FC9 | 自建前處理必須逐位元重現 sherpa-onnx 的 LFR 補幀，token 序列才會一致。 | Exp 3-B §3 | 硬限制 |
| FC10 | 解碼從第 4 格開始，修正 sherpa-onnx 丟掉前 4 個 token 的缺陷。 | Exp 3-B §3 | 品質 |
| FC11 | 沒有 SentencePiece 模型，英文詞只能用 `tokens.txt` 最長匹配近似。 | Exp 3-B §5 | 假設（風險） |
| FC12 | `tokens.txt` 同時有簡體、繁體與大小寫 token；使用者詞是繁體、英文大小寫不定。詞轉 token 的方式會影響加權效果。 | Evidence 8、9；Spec 030 Example | 假設（Stage A 量測） |
| FC13 | 統計：成對 bootstrap 95% CI；n=50 只能提前停止，不能宣稱改善。 | Spec 029 FC2；Exp 3 §5 | 硬限制 |
| FC14 | 調參只用 Tier 1 中與報告集不重疊的子集；Tier 2 永不用於調參。 | Spec 029 Owner 定案 §2.3 | 硬限制 |
| FC15 | 下載（標頭檔、Python 套件、詞典）需 Owner 事前核准。 | Spec 029 Owner 定案 §2.3；Owner 任務說明 | 硬限制 |
| FC16 | FunASR 模型授權尚未登記在 `THIRD_PARTY_NOTICES.md`，且不是 Apache-2.0。 | 審查 §5 第 1 點、Part 2 §3.1 | 硬限制（Owner 判斷） |
| FC17 | 與 Spec 031 預覽共用同一個 ORT 引擎與「samples → text」介面；不建第二個 ORT session。 | Spec 031 FC7、Behavior（預覽與定稿共用介面）；FC7 | 品質 |
| FC18 | Spec 010 清除學習後，下一句起不再用被清除的詞加權。 | Spec 010 | 硬限制 |
| FC19 | 分階段：前一階段過閘才進下一階段；每階段可單獨回復。 | Owner 任務說明（2026-11-23） | 品味 |
| FC20 | 加權關閉時，Spec 030 Z1–Z12 的行為不變。 | Spec 030 | 硬限制 |

**衝突（不合併）：**

- FC8 對收益：詞彙表越大，命中越多，誤觸也越多。Stage A 用干擾詞放大量測兩者，由 OD2 的門檻決定取捨。
- FC6 對收益：beam 越寬、top-k 越大，命中越多，耗時越多。Stage A 只在 FC6 的預算內調參。
- FC7 內部：Spec 030 Z10 允許 850 MB，Owner 同框目標是 700–800 MB。本 spec 只承諾不比 Spec 030 SenseVoice 基準多 30 MB（OD3）。
- FC4 對 FC5：加權失敗靜默退回，前處理失敗卻要顯示錯誤。分界：logits 可用（形狀正確、全部有限）之後的失敗屬 FC4；logits 不可用屬 FC5。

## Problem

給定 SenseVoice 的逐格 logits 與本機使用者詞彙表，選一個解碼方式，使它：

- 在 Tier 1 上比 `greedy-frame4` 有可證明的 MER 改善（FC13）；
- 只放干擾詞時不退步，誤觸率在上限內（FC8）；
- 每句多花 ≤ 5 ms（FC6），失敗時回到 greedy（FC4）；
- 不使用任何會讓程序結束的 sherpa-onnx 設定（FC3）。

## Solution Space

| 方案 | 說明 | 滿足 | 取捨或違反 |
| --- | --- | --- | --- |
| 空設計 | 維持 Spec 030 greedy，不加權。 | FC3–FC7、FC20 | 英文詞錯誤 353 個不處理；IME 資產仍未接上語音。 |
| Breeze `initial_prompt` | 把詞塞進 Whisper prompt。 | FC1、FC2 | Exp 3 洩漏上界無改善；p50 多 0.18–0.20 s，違反 FC6；Breeze 記憶體約 2 GB，違反 FC7。 |
| sherpa-onnx hotwords | 用現成 hotwords API。 | 實作最少 | 對 SenseVoice 使程序 exit 255（FC3）；只支援 transducer。zipformer 本身 MER 不合格（Exp 1）。 |
| 辨識後文字修正 | 用使用者詞與注音索引替換輸出中的同音字（審查 §4.1 第 1 點）。 | FC1–FC7；不需 ORT | 沒有聲學證據，替換只看文字，誤改風險高；拆開的英文詞難以還原。可與本方案互補，列為 Non-goal。 |
| **CTC prefix beam search ＋ 字典樹加分（採用）** | 直接用 ORT 取 logits，解碼時對字典樹路徑加分，部分匹配離開時扣回。 | FC1–FC4、FC9–FC10、FC17 | 要自建前處理與 ORT 橋接（約 400–600 行，Exp 3-B §5）；FC6、FC8、FC11、FC12 需量測。 |

Pattern：這是「淺層融合（shallow fusion）的上下文圖」，k2／icefall 與 sherpa-onnx 對 transducer 的 hotwords 用同一個結構。本 spec 把它搬到 CTC，並由 Taipo 自己的程式碼執行。

## 五步簡化審查

1. **質疑需求**（每項附 Force）：
   - 自建前處理與 ORT 橋接：唯一能拿到 logits 的路（FC3、Evidence 3）。
   - 從第 4 格解碼：修缺陷，且是加權的前提（FC10）。
   - 干擾詞放大與誤觸率：沒有它就無法判斷真實字典的風險（FC8）。
   - 無加權 beam 對照：分開「beam 本身」與「加權」的效果。
   - 加權開關：Stage C 的回復路徑（FC19）；是否需要見 OD5。
2. **刪除**：
   - 不做 Breeze prompt、zipformer hotwords、通用詞表（Evidence 5、6）。
   - 不下載 SentencePiece 模型；先用最長匹配（FC11、FC15）。
   - 不在使用者字典新增次數、時間、來源欄位；只讀現有 `words`／`choices`。
   - 不做英文大小寫還原、辨識後同音字替換（Non-goals）。
   - 不做串流 UI（Spec 031 的範圍）。
   - 不在 Stage A 動 IME 任何檔案。
3. **簡化**：
   - Stage A 輸出沿用 `ResultRecord` JSONL，計分沿用 `taipo-asr score --compare`（含 `MER_s2twp_filler`、錯誤類型、10,000 次 bootstrap、`PrivacyScanner`），不寫第二套計分。
   - Python 與 Swift 解碼器共用同一個 case file（合成 logits），一次定義行為，兩邊驗證。
   - 詞彙表為空時直接走 greedy，不跑 beam（Q1）。
   - 後處理照 Spec 030（`OpenCCConverter`、`FillerFilter`），不改。
4. **縮短驗證週期**：
   - 合成 logits 的 case file 讓解碼器測試不需模型、不需音檔，CI 可跑。
   - Stage A 每 350 句約 25 s（Exp 2 RTF 0.017–0.027），所以每個條件都跑全量，不靠 n=50 判斷改善。
5. **自動化（最後）**：Stage A 指令與 Stage B 一致性量測各一條 committed 指令；Stage B 測試以 `Q` ID 進 traceability。

## Behavior

### Stage A：離線評測（Python `uv`，不動 IME）

1. **腳本位置**：`scripts/asr/ctc_bias/`（尚不存在）。以 `uv run` 執行，相依套件照 Exp 3-B（`onnxruntime` 1.32.0、`onnx`、`numpy`、`sherpa-onnx` 2.0.3 僅用於對照）。安裝套件需 Owner 核准（見「需要 Owner 核准的事」）。（FC15）
2. **語料**：Tier 1 三個資料集（`common_voice_zh_tw` n=300、`ascend_test` n=350、`ascend_mixed` n=350），每次執行先以 `taipo-asr manifest` 驗證 SHA-256。語料、JSONL、log 都在 git 工作樹外。（FC1、FC13）
3. **調參子集**：`ascend_test` 中 WAV SHA-256 不在 `ascend_mixed` manifest 的句子，取檔案行序前 100 句。只在這個子集上選加分權重（建議格點 λ ∈ {1.0, 1.5, 2.0, 3.0}）與 beam 寬（{4, 8}），選 MER 最低的組合。Python 耗時只列在報告中，不用來篩選；FC6 在 Stage B 量（Q30）。報告集是 `ascend_mixed` 全集與 `common_voice_zh_tw` 全集，以及 `ascend_test` 扣掉調參子集。Tier 2 不參與。（FC14）
4. **前處理**：照 Exp 3-B §3：fbank（80 維）→ LFR（7／6，左補 3 格第 0 格、右補最後一格、輸出 ceil(T/6) 格）→ CMVN（`neg_mean`、`inv_stddev`）→ ORT（`language=3`、`text_norm=14`，與 Spec 030 `language="zh"`、`useITN=true` 相同）。（FC9）
5. **解碼器**：
   - 每格先做 log-softmax。
   - 從第 4 格開始。
   - 詞彙表為空時直接做 greedy（`greedy-frame4`），不跑 beam。
   - 詞彙表非空時做 CTC prefix beam search：每格取 top-k（建議 16）再加上字典樹在目前節點的延續 token；beam 寬與權重取自第 3 點。
   - 加分規則：前綴每多拼一個字典樹 token 加 λ；前綴離開字典樹而詞未完成時，扣回這個詞已加的全部分數；詞完成時保留分數，字典樹狀態回到根。
   - 輸出 token 序列，再用 `tokens.txt` 轉成文字（`▁` 轉空白，與 sherpa-onnx 相同）。（FC10）
6. **條件**（每個條件寫一個 JSONL，引擎名即條件名）：

   | 條件 | 詞彙表 | 用途 |
   | --- | --- | --- |
   | `greedy-sherpa` | — | Exp 2 凍結結果，不重跑。 |
   | `greedy-compat` | — | 必須與 `greedy-sherpa` 逐字相同，證明前處理正確。 |
   | `greedy-frame4` | 空 | 所有加權條件的對照組；它相對 `greedy-sherpa` 的 ΔMER 單獨報告（缺陷修正本身的效果）。 |
   | `beam-nobias` | 空，但強制跑 beam（λ=0） | 分開 beam 本身的效果。 |
   | `leak-en-10` | 該句參考英文詞＋10 個干擾詞 | 英文洩漏上界。 |
   | `leak-zh-10` | 該句的中文洩漏詞（OD6）＋10 個干擾詞 | 中文同音字洩漏上界。 |
   | `leak-mixed-N` | 該句英文詞＋中文洩漏詞＋N 個干擾詞 | 真實字典規模下的上界（OD1=B）。 |
   | `leak-oolex-N` | 該句中不在 Taipo 詞庫的英文詞與中文洩漏詞＋N 個干擾詞 | OD1=A 下 Stage C 實際能提供的詞的上界。`words` 只收詞庫沒有的詞（Evidence 9），在詞庫內的詞不可能來自 `words`。 |
   | `distract-N` | 只有 N 個干擾詞，不含該句的詞 | 誤觸率與退步（詞彙表沒有該句的詞時，這是真實常態）。 |
   | `ngram` | 空，加 n-gram 語言模型融合（OD10） | 不需要大型語言模型的通用語言知識，能否改善同音字與常見搭配。 |
   | `ngram-distract-N` | 同 `distract-N`，加 n-gram 融合 | 兩者一起用時的退步與誤觸。 |
   | `ngram-leak-oolex-N` | 同 `leak-oolex-N`，加 n-gram 融合 | 兩者一起用時的上界（OD1=B 時改用 `leak-mixed-N`）。 |

   - N ∈ {100, 1,000, Owner 字典規模}（OD2）。Owner 字典規模由 Owner 在設定 App 讀出 `UserDictionaryFile.entryCount` 告知；agent 不讀 `user.json`。`entryCount` 是 `choices` 加 `words` 的數量，所以在 OD1=A 下它是上界。
   - 干擾詞池：英文取自其他句子參考文本的英文詞；中文取自其他句子參考文本的 2–4 字詞（以 Taipo 中文詞庫最長匹配切詞）。排除本句參考文本出現的詞。抽樣 seed `2026`，每句穩定（與 Exp 3 相同做法）。
   - 所有 `leak-*` 條件在報告中標明「洩漏上界」。
   - n-gram 融合（Owner 2026-11-23 要求加入評測）：beam 中每個前綴的分數 = CTC 對數機率 ＋ μ × n-gram 對數機率 ＋ 字典樹加分。n-gram 以字（token）為單位。訓練語料不可含任何 Tier 1 或 Tier 2 的參考文本，來源依 OD10。μ 與 λ 一樣只在 Behavior 3 的調參子集上選（建議格點 μ ∈ {0.1, 0.3, 0.5}），報告集只跑一次。（FC14）
7. **詞轉 token**：
   - 英文：大小寫不敏感地對 `tokens.txt` 做最長匹配；詞首 token 必須是 `▁` 開頭。拆不出來的詞跳過並計數。（FC11）
   - 中文：依 OD7。每個字都必須是一個 token，否則該詞跳過並計數。
   - 報告「斷詞覆蓋率」：`greedy-frame4` 正確輸出某英文詞的句子中，最長匹配拆法與模型實際輸出 token 序列相同的比例。低於 80% 時依 OD8 改用多種拆法。（FC11、FC12）
   - 報告英文大小寫來源（Evidence 8 的推論）：模型輸出的 token 是大寫還是小寫。
8. **計分與報告**：
   - 用 `taipo-asr score --tier public_tier1 --compare greedy-frame4:<條件> --summary-out` 計 `MER_s2twp_filler`、成對 bootstrap 95% CI（10,000 次，seed 2026）、`P(better)`、改善／持平／退步句數、五類錯誤計數。
   - 另以聚合腳本報告：gold 詞命中數、誤觸句數與誤觸詞數、每句解碼耗時（加權減 greedy，同一份 logits，成對）。
   - 誤觸定義：干擾詞出現在加權輸出中，且不在參考文本、也不在 `greedy-frame4` 輸出中（`s2twp` 正規化後比對；英文大小寫不敏感、以英文字母邊界比對）。
   - 報告只含聚合數字，不含句子或轉錄文字（FC1）。報告檔名 `vcore-exp4-ctc-bias-report-<date>.md`（尚不存在）。
9. **全量執行**：每個條件都跑報告集全量，不做 n=50 提前停止。Exp 3 的 n=50 CI 寬約 ±1.6 pp，無法判斷 1 pp 級的收益；而 350 句只需約 25 s。（FC13）

### Stage A → B 閘門

全部成立才進 Stage B（門檻為建議值，OD2 定案）。第 2 點的條件依 OD1：OD1=A 時用 `leak-oolex-N`，OD1=B 時用 `leak-mixed-N`。

1. Q26：`greedy-compat` 與 `greedy-sherpa` 在三個資料集逐字相同（1,000/1,000）。
2. `leak-oolex-N` 或 `leak-mixed-N`（N = Owner 字典規模）在 `ascend_mixed` 報告集：ΔMER 95% CI 下界 > 0，且 `en_term_oov_or_split` 計數下降。
3. `distract-N`（N = Owner 字典規模）在三個報告集：ΔMER 95% CI 下界 ≥ −0.3 pp；誤觸句數 ≤ 2%。
4. 中文：`leak-zh-10` 在 `common_voice_zh_tw` 報告集的 ΔMER 95% CI 下界 ≥ −0.3 pp（不退步）。是否改為要求改善見 OD2。

5. n-gram 條件不是閘門條件。`ngram` 在任一報告集的 ΔMER 95% CI 下界 > 0 時，Owner 依 OD10 決定 Stage B 是否一併實作 n-gram 融合。

Python 的解碼耗時只列在報告中，不是閘門條件；正式預算在 Stage B 量（Q30）。

不成立時：寫報告，Stage B 不開始。洩漏上界都沒有改善時，真實字典不會更好（Exp 3 §5 的推論）。

### Stage B：Swift 實作（直接用 ORT，繞過 sherpa-onnx）

10. **ORT 橋接**：在 `TaipoSherpa` 旁新增 ORT 橋接（位置在實作 PR 決定）。以 `dlopen` 載入 sherpa-onnx runtime 目錄內既有的 `libonnxruntime.dylib`（不另外散布 dylib）。編譯時使用 Owner 核准取得的 1.28.2 版 `onnxruntime_c_api.h`。載入後檢查 `OrtGetApiBase()->GetVersionString()` 等於 `1.28.2`，且 `GetApi(ORT_API_VERSION)` 不是空指標；任一不符即拋可讀錯誤（FC5）。
11. **前處理**：以 Accelerate（vDSP）實作 fbank、LFR、CMVN，參數照 Stage A 的 Python 參考實作。LFR 補幀逐位元照 Behavior 4。（FC9）
12. **解碼器**：與 Behavior 5 相同規則，Swift 實作。合成 logits case file `Tests/TaipoVoiceTests/Cases/ctc-bias-cases.json`（尚不存在）由 Stage A 建立，Python 與 Swift 測試都讀它，兩邊輸出必須相同。（FC10、FC19）
13. **一個引擎、一個介面**：前處理＋ORT session 包成一個引擎，對外只提供「16 kHz mono `[Float]` → logits」與「logits＋詞彙表 → 文字」。`SenseVoiceRecognizer` 照舊實作 `ManagedSpeechRecognizer`（`transcribe(_:) -> String`），內部換用這個引擎。Spec 031 預覽呼叫同一個 `transcribe`，不建第二個 ORT session。預覽是否加權見 OD4。（FC17）
14. **生命週期**：載入、120 秒閒置卸載、Z2 FIFO gate 照 Spec 030。卸載時一併釋放 ORT session 與字典樹。（FC7、FC20）
15. **sherpa-onnx 路徑**：`SherpaOfflineRecognizer` 的 decoding method 固定為 `greedy_search`，且不提供任何設定 decoding method 或 hotwords 的參數；`CreateOfflineStreamWithHotwords` 永不載入。Stage B 之後是否保留 sherpa-onnx 路徑見 OD5。（FC3）
16. **加權關閉時**：Stage B 本身沒有詞彙來源，詞彙表恆為空，輸出是 `greedy-frame4`。與 Spec 030 的差異只在 sherpa-onnx 丟 token 缺陷的句子（FC10、FC20）。

### Stage B → C 閘門

1. Q1–Q25 測試全綠，`swift test`、check-traceability、render-test-plan `--check` 全綠。
2. Q29：Swift 管線與 `greedy-compat` 模式在 Tier 1 1,000 句逐 token 相同；Swift 加權輸出與 Python 在報告集逐字相同。
3. Q30、Q31 的預算成立。
4. `onnxruntime_c_api.h` 已經 Owner 核准取得；`THIRD_PARTY_NOTICES.md` 已登記 onnxruntime（MIT）、sherpa-onnx（Apache-2.0）、SenseVoice（FunASR Model License），且 Owner 已判斷 FunASR 授權可接受。
5. 獨立 verifier 對最終 commit 給出逐 ID 判決。

### Stage C：接使用者資料

17. **詞彙來源**：本機使用者字典。預設為 `words` 的全部 `text`；是否加入 `choices` 的定稿文字見 OD1。詞彙永不上傳、永不寫入 log 或檔案（FC1、FC2）。
18. **相依方向**：`TaipoVoice` 不相依 `TaipoCore`。`TaipoIMEApp` 把一個 `@Sendable () -> [BiasWord]` 提供者注入 `SenseVoiceRecognizer`；提供者讀 `Decoder` 記憶體中的字典，不重新讀檔。`BiasWord` 只含 `text` 與 `language`，不含 `keys`。
19. **快照**：每次 `transcribe` 開始時取一次詞彙表快照；解碼途中字典變更只影響下一次。字典樹依快照內容快取，內容不變不重建。（FC6）
20. **清除學習**：Spec 010 清除後，提供者回傳空清單，下一次 `transcribe` 走 greedy。（FC18）
21. **加權開關**：依 OD5，設定 App「實驗功能」區塊新增「用我的詞輔助辨識」，預設關閉。關閉時提供者不被呼叫。（FC19、FC20）
22. **後處理不變**：加權輸出照 Spec 030 經 `s2twp` 或簡體透傳，再經 `FillerFilter.clean(_:)`。（FC20）

### Failure and retry（所有 Stage）

23. logits 取得之後的失敗（解碼器拋錯、超過時間上限、字典樹建立失敗、詞彙提供者拋錯）：對同一份 logits 回傳 greedy 結果，記 `bias_fallback`，不顯示錯誤，不載入 Breeze。（FC4）
24. logits 不可用的失敗（ORT dylib 缺失、版本不符、session 建立失敗、模型缺失、輸出形狀不符、logits 含 NaN 或 Inf）。NaN／Inf 代表模型輸出本身不可信，greedy 也不可信，所以歸這一類：照 Spec 030 Z7 拋可讀錯誤，不送字，不載入 Breeze。（FC5）
25. 時間上限：加權解碼的牆鐘時間超過上限（OD3，建議 20 ms）時中止 beam，改回傳 greedy。上限檢查每格做一次。（FC4、FC6）
26. 詞彙表上限：超過上限（OD3，建議 5,000 詞）時依穩定順序截斷，記截斷數。（FC6、FC7）

### Observability

27. `VoicePrivacyLog` 在每次定稿辨識記一筆：`backend=sensevoice-ort`、`bias_words`（快照詞數）、`bias_skipped`（拆不出 token 的詞數）、`bias_applied`（true／false）、`fallback_reason`（`none`／`error`／`timeout`／`provider`）、`decode_ms`、`bias_decode_ms`、`chars`。不含詞、文字、音訊、家目錄路徑。Spec 031 預覽推論不寫這筆（Spec 031 J21）。（FC1、FC4）

## 需要 Owner 核准的事

1. **接受本 spec**（新意圖，core decision）。
2. **下載 ORT 1.28.2 的 `onnxruntime_c_api.h`**：屬下載，需事前核准；含來源（建議 GitHub `microsoft/onnxruntime` tag `v1.28.2`）與授權（MIT）。在核准前 Stage B 不開始。
3. **Stage A 的 `uv` 套件**：`onnxruntime` 1.32.0、`onnx`、`numpy`、`sherpa-onnx` 2.0.3。若本機 `uv` 快取沒有，安裝就是下載。
4. **FunASR 模型授權**：`THIRD_PARTY_NOTICES.md` 尚未登記 SenseVoice、sherpa-onnx、onnxruntime。FunASR Model License 1.1 要求標示來源與保留模型名稱，條款會自動更新（審查 §5 第 1 點、Part 2 §3.1）。Owner 需判斷可否接受；Stage C 合併前必須完成。
5. **Owner 字典規模**：Owner 從設定 App 讀出字典詞數告訴 agent（只給數字）。
6. **Stage C 的資料流**：語音路徑首次讀使用者字典（新資料流，core decision）。
7. **每個閘門的通過判定**，以及 Stage C 真機試用前執行 `scripts/install-ime.sh`。
8. **Tier 2**：Owner 錄音與執行（Spec 029 Tier 2 指令），agent 不讀 Tier 2 內容。

## Acceptance

以下 `Q` ID 在 Stage B 實作時以具名測試或 case file 列覆蓋。Stage A 的項目標 `[measure]`，因為 traceability 只掃 `Tests/**/*.swift` 與 case file。

測試計畫（Stage A／B 實作時加入）：case file 預定為 `Tests/TaipoVoiceTests/Cases/ctc-bias-cases.json`（尚未建立），內容是合成 logits（小 vocab、少量格子）、詞彙表與期望輸出。Stage A 的 Python 測試與 Stage B 的 `Tests/TaipoVoiceTests/` 都讀它：Python 驗證參考實作，Swift 以 `@Test(arguments:)` 單元測試解碼器、LFR 與詞轉 token。實作 PR 再把 test-plan 區塊加入本 spec。

### Behavior

- Q1：具名測試：詞彙表為空時，解碼輸出與同一份 logits 的 greedy 位元相同，且 beam 路徑未被呼叫；正向對照：同一份 logits、詞彙表含 case 中的詞時，輸出改變為期望文字。
- Q2：具名測試：字典樹加分：完成一個詞的前綴拿到 λ×token 數；部分匹配後離開字典樹的前綴，分數與無加權相同（扣回）；兩側邊界各一 case（差一個 token 完成／剛好完成）。
- Q3：具名測試：解碼從第 4 格開始，第 0–3 格不產生文字；case：第 0–3 格 greedy 合併後少於 4 個 token 時，第一個正文 token 保留（sherpa-onnx 會丟掉）；正向對照：第 0–3 格合併後剛好是 4 個 token 時，輸出與 `greedy-compat` 相同。
- Q4：具名測試：LFR：輸入 T 格輸出 ceil(T/6) 格；左側 3 格等於第 0 格、右側補最後一格；邊界 T = 6k 與 6k+1、T < 7 各一 case，與 Stage A 參考值位元相同。
- Q5：具名測試：Accelerate fbank＋CMVN 對程式內產生的合成訊號（固定頻率正弦波加固定 seed 雜訊，不 commit 音檔）輸出與 Stage A 參考值的最大絕對誤差 ≤ 1e-4（容差依 OD9）。
- Q6：具名測試：英文詞轉 token：大小寫不敏感最長匹配、詞首必為 `▁` token；拆不出來的詞被跳過並計入 `bias_skipped`；正向對照：同一個 token 表中可拆的詞進入字典樹。
- Q7：具名測試：中文詞轉 token（依 OD7）：每字皆為 token 的詞進入字典樹；含非 token 字的詞被跳過並計數。
- Q8：具名測試：Swift 解碼器對 case file 每一列的輸出與 Python 參考輸出逐字相同。
- Q9：具名測試：詞彙快照：`transcribe` 開始後變更提供者內容，本次輸出不變、下一次採用新內容；內容不變時字典樹只建一次。
- Q10：具名測試：Spec 010 清除學習後，下一次 `transcribe` 的 `bias_words=0` 且輸出等於 greedy；正向對照：清除前同一音訊的 `bias_words` > 0。
- Q11：具名測試：加權開關關閉時，詞彙提供者呼叫次數為 0，輸出等於 greedy；Spec 030 Z1–Z12 測試全數通過。
- Q12：具名測試：加權輸出照 Spec 030 經 `s2twp`（或簡體透傳）與 `FillerFilter.clean(_:)`；英文使用者詞不被 OpenCC 改寫。

### Failure and retry

- Q13：具名測試：`SherpaOfflineRecognizer` 的 config 在 decoding method 偏移量寫入的字串恆為 `greedy_search`；公開 API 沒有設定 decoding method 或 hotwords 的參數；`CreateOfflineStreamWithHotwords` 不在已載入符號中（exit 255 無法在程序內測試，所以改測「設不出來」）。
- Q14：具名測試：解碼器拋錯時回傳同一份 logits 的 greedy 文字，`fallback_reason=error`，Breeze 載入次數為 0，`VoiceSession` 照常送字。
- Q15：具名測試：logits 含 NaN 或 Inf 時拋可讀錯誤（照 Spec 030 Z7），不送字，不跑 greedy，Breeze 載入次數為 0；正向對照：全部有限時正常解碼。
- Q16：具名測試：注入可控時鐘使加權解碼超過時間上限時回傳 greedy，`fallback_reason=timeout`；正向對照：未超過時回傳加權結果。上限兩側各一 case。
- Q17：具名測試：詞彙提供者拋錯時回傳 greedy，`fallback_reason=provider`，不顯示錯誤。
- Q18：具名測試：詞彙表超過上限時依穩定順序截斷，不崩潰；上限兩側各一 case。
- Q19：具名測試：全部詞都拆不出 token 時走 greedy，`bias_applied=false`、`fallback_reason=none`。
- Q20：具名測試：`libonnxruntime.dylib` 缺失時拋可讀錯誤（照 Spec 030 Z7），不送字，Breeze 載入次數為 0；正向對照：補回後下一次載入成功。
- Q21：具名測試：ORT 版本字串不是 `1.28.2`，或 `GetApi` 回傳空指標時拋可讀錯誤，不建立 session；正向對照：版本相符時載入成功。
- Q22：具名測試：ORT 輸出形狀不符（最後一維 ≠ `tokens.txt` 行數，或格數 ≠ 輸入格數＋4）時拋可讀錯誤，不嘗試解碼。
- Q23：具名測試：空音訊回傳空字串，不呼叫 ORT。
- Q24：具名測試：120 秒閒置卸載時，ORT session 與字典樹一併釋放；卸載後下一次 `transcribe` 重新載入並成功。
- Q25：具名測試：Z2 FIFO gate 下，辨識途中切換旗標不使 ORT 引擎與 Breeze 同駐；排在後面的 `transcribe` 使用切換後的後端。

### Budget

- Q26：[measure] Stage A 重現：`greedy-compat` 與 `greedy-sherpa` 三個資料集逐字相同 1,000/1,000；報告 `greedy-frame4` 與 `greedy-sherpa` 不同的句數與其 ΔMER。指令：`uv run scripts/asr/ctc_bias/run.py --condition greedy-compat …`（腳本尚不存在）＋ `taipo-asr score --compare`。
- Q27：[measure] Stage A 收益：表列每個條件在三個報告集的 `MER_s2twp_filler`、ΔMER 與 95% CI、`P(better)`、五類錯誤計數、gold 詞命中數；`leak-*` 標明洩漏上界；附斷詞覆蓋率、英文大小寫來源、Python 解碼耗時（僅報告）。
- Q28：[measure] Stage A 誤觸：`distract-N` 在每個 N 的誤觸句比例、誤觸詞數、ΔMER 與 95% CI。
- Q29：[measure] Stage B 一致性：Swift 管線在 `greedy-compat` 模式下與 sherpa-onnx 對 Tier 1 1,000 句逐 token 相同；Swift 加權輸出與 Python 在報告集逐字相同。指令：實作時新增 `swift run -c release taipo-asr transcribe --engine sensevoice-ort-…`（引擎名尚不存在）。
- Q30：[measure] 延遲（M1 Pro，4 執行緒，量測時記錄 load average）：同一份 logits 上成對量測，加權解碼減 greedy 解碼 p95 ≤ 5 ms（建議值，OD3）；另報自建前處理＋ORT 與 sherpa-onnx 的成對差，建議 p50 ≤ +5 ms。最長句（≥ 191 格）單獨列出。
- Q31：[measure] 記憶體：`/usr/bin/time -l` peak memory footprint ≤ Spec 030 SenseVoice 基準＋30 MB，且 ≤ 850 MB（Z10）；詞彙表 5,000 詞時字典樹記憶體單獨列出。
- Q32：[manual] Stage C Tier 2：Owner 以真實字典對 Tier 2 執行 `greedy-frame4` 與加權兩個引擎；ΔMER 95% CI 下界 ≥ −0.3 pp（建議值），誤觸句比例 ≤ 2%。只產出脫敏摘要。
- Q33：[manual] Stage C 真機：Owner 在 TextEdit、瀏覽器、Claude Desktop 各說 3 句含自己字典中英文詞的句子，確認詞被正確送出；關閉加權開關後同句恢復 greedy 結果；暫時移走 `libonnxruntime.dylib` 時看到可讀錯誤且不改用 Breeze。

### Observability

- Q34：具名測試：每次定稿辨識的 log 欄位只有 Behavior 27 所列；不含詞、辨識文字、音訊或 `/Users/<name>/` 路徑；正向對照：`bias_words` 等於快照詞數；預覽推論不產生這筆紀錄。
- Q35：[measure] Stage A 每份摘要 JSON 經 `PrivacyScanner` 通過，含條件名、詞彙表大小、seed、λ、beam 寬、`git_commit`、`git_dirty`、`corpus_sha256`、`tier`。

## Risks

1. **英文斷詞近似**（FC11）：最長匹配可能與模型實際拆法不同，加分落在模型不會走的路徑上。Stage A 以斷詞覆蓋率量測，不足時用 OD8。
2. **簡繁 token 並存**（FC12）：模型多輸出簡體，使用者詞是繁體。對繁體 token 加分可能讓輸出混入繁體字，或與模型先驗衝突而無效。OD7 決定轉換方式，Stage A 量測。
3. **前處理漂移**：Accelerate fbank 與 sherpa-onnx（kaldi-native-fbank）的浮點差可能在少數句子翻轉 token。Q29 以 1,000 句逐 token 比對把關。
4. **ORT ABI**：標頭檔與 dylib 版本不同會讀錯函式表。Q21 檢查版本字串；只接受 `1.28.2`。
5. **誤觸**：大字典讓沒說的詞出現。Q28、Q32 量測，OD2 設上限。
6. **授權**：FunASR 授權未經 Owner 判斷前，Stage C 不合併（FC16）。

## Non-goals

- 不改 Breeze 路徑，不做 Breeze `initial_prompt`。
- 不用 sherpa-onnx 的 beam search 或 hotwords。
- 不做辨識後的同音字文字替換與英文大小寫還原（審查 §4.1 第 1、2 點）；另開 spec。
- 不在使用者字典新增欄位；不從語音結果學習新詞（審查 §4.1 第 3 點）。
- 不下載 SentencePiece 模型或新的語音模型。
- 不改變預設引擎（仍是 Breeze，Spec 030）。
- 不實作 Spec 031 的預覽 UI；只保證介面可共用。
- 不在 Stage A 修改 `Sources/` 任何檔案。

## Decisions（2026-11-24）

- Owner 接受本 spec，核准開始 Stage A。Owner 授權 agent 自行判斷細項，所以 OD1–OD10 全部採用建議值。
- OD1：A，只用 `words`。
- OD2：採建議門檻。Owner 字典規模 N 尚未提供；Stage A 先以 N ∈ {100, 1,000} 報告，取得 N 後補跑。
- OD3：採建議門檻。
- OD4：A，預覽與定稿走同一個解碼器。
- OD5：A。
- OD6：建議定義。
- OD7：Stage A 三種都量，依結果選。
- OD8：A，最長匹配。
- OD9：A。
- OD10：語料 A；3-gram，≤ 30 MB。KenLM 未核准，Stage A 用純 Python 實作。Stage B 是否實作 n-gram 等 Stage A 結果。
- 「需要 Owner 核准的事」第 3 點：核准 `onnxruntime` 1.32.0、`onnx`、`numpy`、`sherpa-onnx` 2.0.3 的 `uv` 安裝；KenLM 除外。第 2、4–8 點仍待 Owner。

## Stage A round 2 方法（2026-11-24 增補）

主 session 依 Owner 授權決定，Stage A 再做一輪（round 2），只此一輪。結果見 `vcore-spec032-stageA-report-2026-11-24.md`；round 1 原文保留在同一份報告。

- **前處理**：fbank 改用 `kaldi-native-fbank` 1.23.3（uv 快取既有，離線安裝，沒有下載）。round 1 的 numpy fbank 保留為 `run.py --fbank numpy`。結果：Q26 1,000/1,000 逐字相同。
- **扣回規則**：前綴離開字典樹而詞未完成時，扣回該詞已加的分數；只有完成的詞保留加分（Behavior 5，round 1 已實作，round 2 不變）。
- **margin 門檻**（Behavior 5 的增補）：token 的 logp 在該格最佳 logp 的 margin 內，才能進入字典樹並得到 λ；否則視為非字典樹 token。字典樹延續候選也只展開 margin 內的 token。
- **格點**（取代 Behavior 3 的建議格點）：λ ∈ {0.25, 0.5, 0.75, 1.0, 1.5} × beam ∈ {4, 8} × margin ∈ {∞, 8, 5, 3}，共 40 組。
- **調參目標**（取代 Behavior 3 的「MER 最低」）：只用調參子集。限制：調參子集音檔上 `distract-100` 與 `distract-1000` 的誤觸句都 ≤ 2%。目標：`leak-oolex-100`、`leak-oolex-1000`、`distract-100`、`distract-1000` 的 `MER_s2twp_filler` 平均最小。同分取較小 λ、較小 beam、較嚴 margin。
- **凍結參數**：λ=0.25、beam=4、margin=3、top-k=16、OD7=A、英文只用大寫 token 拆詞（Behavior 7 的偏離，已接受），程式在 commit `567023a`。
- **已接受的其他偏離**：Stage A 腳本直接呼叫 `scripts/asr/s2twp.py`；case file 在 Stage A 留在 `scripts/asr/ctc_bias/ctc-bias-cases.json`，Stage B 再移到 `Tests/TaipoVoiceTests/Cases/`；閘門第 3 點逐集判定，不合併。
- **報告集用了兩次**：round 1 與 round 2 各一次。round 2 參數只在調參子集上決定，但設計 round 2 時已看過 round 1 的報告集結果。
- **加權本身**（對 `beam-nobias` 成對比較）：中文 `leak-zh-10-A` 已證明（CI 下界 > 0）；英文 `leak-oolex-100` 未證明（下界恰為 0）。
- **閘門狀態：待 N（OD2）。** 閘門第 1、4 點成立；第 2、3 點在 N ∈ {100, 1,000} 成立，但 N 是 Owner 字典規模，尚未提供，所以不記為 PASS。
- **取得 N 之後**：用凍結參數（`567023a`）把依 N 的條件（`leak-oolex-N`、`leak-mixed-N`、`distract-N`）在三個報告集重跑一次，不再調參，再判第 2、3 點。

## Open Decisions（原始選項）

1. **OD1 — 詞彙來源**：
   - A（建議先用）：只用 `words`。這些詞都不在詞庫中，最可能是模型不會的詞，誤觸面小。
   - B：`words`＋`choices` 中 ≥ 2 字的定稿文字。涵蓋同音字偏好，但 `choices` 含大量常用詞，誤觸面大。
   - A 的限制：在 Taipo 詞庫內的詞（例如 `timeout`）不會進 `words`，所以 A 只能幫詞庫外的詞。Stage A 的 `leak-oolex-N` 量的就是這個範圍。
   - 建議：Stage C 先用 A；Stage A 的 `distract-N` 在 B 的規模下也通過時，再開另一個小 PR 加入 B。
2. **OD2 — Stage A → B 閘門門檻**：建議 `leak-oolex-N`（OD1=A）或 `leak-mixed-N`（OD1=B）下界 > 0、`leak-zh-10` 只要求不退步（下界 ≥ −0.3 pp；替代：要求下界 > 0）、`distract-N` 下界 ≥ −0.3 pp、誤觸句 ≤ 2%、N 取 Owner 字典規模；另以 N ∈ {100, 1,000} 作敏感度參考。
3. **OD3 — 量測類門檻**：建議加權減 greedy 解碼 p95 ≤ 5 ms；自建前處理＋ORT 對 sherpa-onnx p50 ≤ +5 ms；時間上限 20 ms；記憶體 ≤ Spec 030 基準＋30 MB 且 ≤ 850 MB；詞彙表上限 5,000 詞。
4. **OD4 — Spec 031 預覽是否加權**：
   - A（建議）：預覽與定稿走同一個解碼器，含加權。成本 ≤ 5 ms，且預覽文字與定稿較一致。
   - B：預覽只用 greedy，定稿才加權。
   - 需與 Spec 031 的 Owner 決定一起定案。
5. **OD5 — Stage B／C 的上線方式**：
   - A（建議）：Stage B 通過閘門後，ORT 引擎在 Spec 030 旗標下取代 sherpa-onnx 後端；sherpa-onnx 程式保留到 Stage C 閘門通過，作為回復路徑。Stage C 另加「用我的詞輔助辨識」開關，預設關閉。
   - B：Stage B 另加隱藏子旗標，ORT 與 sherpa-onnx 並存到 Stage C 結束。
6. **OD6 — 中文洩漏詞的定義**：建議取參考文本中，與 `greedy-frame4` 的 `zh_homophone_or_near` 錯誤位置重疊的 2–4 字詞（以 Taipo 中文詞庫最長匹配切詞）。替代：參考文本全部 2–4 字詞（上界更寬、誤觸面更大）。
7. **OD7 — 中文詞轉 token**：
   - A（建議）：以 Spec 030 已內嵌的 OpenCC `STCharacters`／`TWVariants` 反向建繁轉簡表，對簡體 token 加分；不需下載。Stage A 另報「繁 → 簡 → `s2twp`」能還原原詞的比例。
   - B：直接對繁體 token 加分（`tokens.txt` 有繁體字）。
   - C：A 與 B 兩條路徑都放進字典樹。
   - Stage A 三種都量，Owner 依結果選。
8. **OD8 — 英文斷詞**：A（建議先用）最長匹配；B 以動態規劃列出最多 3 種拆法都放進字典樹，在斷詞覆蓋率 < 80% 時改用。
9. **OD9 — fbank 一致性標準**：A（建議）特徵容差 1e-4＋下游 1,000 句逐 token 相同；B 特徵逐位元相同（可能需要照抄 kaldi-native-fbank 的浮點運算順序）。
10. **OD10 — n-gram 語言模型**（2026-11-23 加入）：
    - 訓練語料：A（建議）Taipo 既有的公開詞庫與詞頻資料（`THIRD_PARTY_NOTICES.md` 已登記的來源）；B 另找可商用的台灣華語文字語料（需 Owner 核准下載與授權）。不可使用 Tier 1／Tier 2 參考文本、`user.json` 或 `private/`。
    - 階數與大小：建議 3-gram，剪枝後 ≤ 30 MB（推論，iOS 記憶體賣點）。
    - 工具：KenLM 或純 Python 實作；KenLM 屬於新套件下載，列入「需要 Owner 核准的事」第 3 點。
    - `ngram` 有改善時，Stage B 是否一併實作。
