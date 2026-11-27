# Taipo 自有混合式 ASR 可行性研究：凍結 Qwen3-ASR 編碼器＋CTC 頭＋小型解碼器

日期：2026-11-24。類型：唯讀可行性研究。本次沒有下載、沒有訓練、沒有花費、沒有 `swift build`、沒有跑推論。網頁以 WebSearch 查詢，5 個 HTML 頁面以 curl 讀到 stdout 擷取文字，未存檔。
標記：〔文件〕＝一手或公開來源明載；〔實測〕＝本次在本機讀 ONNX 圖得到；〔推論〕＝本報告推算，未驗證。
本機讀圖條件：`onnx`（`uv run --offline --with onnx python -I`，`load_external_data=False`，只讀圖結構不跑推論），commit `59ae41e`，MacBookPro18,3（Apple M1 Pro，32 GiB），load average `8.55 / 9.25 / 9.47`，1 輪，2026-11-24 10:34。
路徑寫法：本 repo 有 G19 規則（檔案內不得出現使用者家目錄的實際路徑），所以本機路徑一律寫成 `$HOME/...`。

## 五行結論

1. **檔案大小可行，記憶體只能和 SenseVoice 同級**：凍結的 Qwen3-ASR 音訊編碼器（int8 量化後 182 MB）＋CTC 輸出頭（約 8 MB）＋小解碼器（30–100 MB）合計約 230–300 MB 檔案，符合「≤ 350 MB」的檔案大小解讀。執行時峰值記憶體推估 0.7–0.85 GB，與 SenseVoice（實測 0.68 GB）同級，約 Qwen int8（1.9–2.1 GB）的 40%。若「350 MB」指峰值記憶體，任何現有方案都達不到。〔實測：檔案大小；推論：加總與峰值〕
2. **準確率是最大未知數**：找不到任何公開結果是「凍結 Qwen3-ASR 編碼器＋CTC 輸出頭」。SenseVoice-Small 本身就是「端到端訓練的編碼器＋CTC」，所以只訓輸出頭要贏它的 15.69% 並不保證。本報告預期最可能的結果是「贏 SenseVoice、但不到 Qwen 等級」。〔文件：搜尋無結果；推論：預期〕
3. **最大障礙是可商用的中英夾雜訓練資料**：WenetSpeech、Emilia（原版）、MagicData-RAMC 禁止商用。SEAME 要付費取得 LDC 授權。ASCEND train 採 CC-BY-SA。可商用的乾淨資料大多是單語朗讀語料（Common Voice CC0、AISHELL-1 Apache-2.0）。主要手段是用 Qwen3-ASR 轉寫可商用音訊，產生訓練標籤（偽標註）。〔文件＋推論〕
4. **算力便宜**：第一階段只訓 CTC 輸出頭，在 M1 Pro 上約 5–15 小時，零花費。第二階段訓練小解碼器，主成本是偽標註而不是訓練。雲端估計需 10–40 A100 GPU 小時，約 US$13–80。〔推論〕
5. **建議先做雙向迭代精修解碼器（下文稱 b2），自迴歸重評分解碼器（b1）當對照**：b2 符合 Owner「前後看、改已出字」的需求，也最適合即時預覽。b2 採 Align-Refine 做法：在 CTC 逐幀對齊上精修，所以能插入或刪除字。但在 SEAME 中英夾雜語料上，迭代精修幾乎沒有幫助（Chuang 等人 2021），所以 b2 預期只跑 1 輪。〔文件：方法與 SEAME 結果；推論：建議〕

## 名詞（首次出現定義）

- **ASR**（automatic speech recognition）：語音轉文字。
- **編碼器**（encoder）：把音訊特徵轉成每幀一個向量的網路。**解碼器**（decoder）：依編碼器向量產生文字。
- **CTC**（Connectionist Temporal Classification）：每一幀直接輸出一個字或「空白」，合併重複與空白後得到文字；一次前向就完成，可平行。
- **CTC 頭**：接在編碼器後面、做 CTC 輸出的小網路（最簡單是一層線性層）。
- **AED**（attention-based encoder-decoder）：解碼器用交叉注意力（cross-attention，解碼器查詢編碼器向量）逐 token 產生文字。
- **AR**（autoregressive，自迴歸）：一次產生一個 token，依賴前面的 token。**NAR**（non-autoregressive，非自迴歸）：多個 token 同時產生。
- **U2 / U2++**：WeNet 的雙階段架構。第一階段 CTC 產生 N 個候選，第二階段注意力解碼器一次平行替這些候選打分（attention rescoring，注意力重評分）。U2++ 加上右到左解碼器。
- **Mask-CTC**：取 CTC 初稿，遮掉低信心 token，由雙向解碼器平行重猜，可重複數輪。
- **Align-Refine**：不在輸出文字上精修，而是在 CTC「逐幀對齊」上精修，所以長度可以改變。
- **CIF**（continuous integrate-and-fire）：Paraformer 用來估計 token 數與切分音訊的模組。
- **蒸餾**（knowledge distillation）：用大模型（teacher，教師）的輸出訓練小模型（student，學生）。**偽標註**（pseudo-labeling）：用教師模型轉寫無標註音訊，當作訓練標籤。
- **MER**（mixed error rate）：中英夾雜錯誤率，中文以字計、英文以詞計。本 repo 的 `MER_s2twp_filler` 先以 OpenCC `s2twp` 轉繁、移除語助詞再計算。
- **CI**（confidence interval）：95% 信賴區間，本 repo 用配對 bootstrap 計算。
- **RTF**（real-time factor）：處理時間 ÷ 音訊長度，越小越快。
- **WER / CER / TER**：詞／字／token 錯誤率。
- **int8**：把權重存成 8 位元整數（量化），檔案約為 float32 的 1/4。
- **Fbank**：梅爾濾波器組特徵，ASR 的標準音訊輸入。**BPE**（byte-pair encoding）：把英文詞切成子詞單位。
- **projector**：把音訊編碼器輸出投影到 LLM 向量空間的線性層。**adapter**：插在凍結模型後面、少量可訓練的層。
- **bootstrap**：重複抽樣估計 CI 的方法；「配對」表示兩個系統用同一批句子抽樣。
- **RNN-T**（RNN-Transducer）：另一種串流 ASR 架構。
- Tier 1 數字來源：SenseVoice 15.69% 見 `vcore-codeswitch-model-candidates-2026-11-24.md`；Qwen MLX 4-bit 12.58%、int8 13.78% 見同檔與 `vcore-two-stage-routing-sim-2026-11-24.md`（皆為本 repo 先前實測）。

## 1. 編碼器事實

### 1.1 本機 ONNX 圖讀出的事實〔實測〕

檔案：`$HOME/Library/Application Support/Taipo/models/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25/`（README 標明來自 ModelScope `zengshuishui/Qwen3-ASR-onnx`，匯出腳本 https://github.com/Wasser1462/Qwen3-ASR-onnx ）。

| 檔案 | 大小 | 輸入 | 輸出 | 其他 |
|---|---|---|---|---|
| `conv_frontend.onnx` | 44 MB | `input_features [batch, n_frames, 128]` | `conv_output [batch, n_audio_tokens, ?]` | 3 層 `Conv` 3×3、stride 2（時間軸共 8 倍降採樣）；480 通道；線性層 `[7680, 896]`；**未量化（float32）** |
| `encoder.int8.onnx` | 182 MB | `input_features [batch, n_audio_tokens, 896]`、`feature_attention_mask` | `audio_features [batch, n_audio_tokens, 1024]` | 18 層 Transformer（`layers.0`–`layers.17`），隱藏維度 896；`onnxruntime.quant` 動態 int8 |
| `decoder.int8.onnx` | 755 MB | `input_ids`、`audio_features [.., 1024]`、28 層 KV cache `[.., 8, 128]` | `logits [batch, seq, 151936]` | Qwen3-0.6B LLM，詞表 151,936 |

〔推論〕44 MB 前端幾乎全是 float32 權重（`7680×896` 線性層 27.5 MB＋兩層 `480×480×3×3` 卷積各 8.3 MB）。量化成 int8 約 11 MB。
〔推論〕編碼器輸出 1024 維＝Qwen3-0.6B 的隱藏維度，表示 ONNX 的 `encoder` 已包含把 896 維投影到 LLM 空間的 projector。CTC 頭可以接在這個 1024 維輸出上；若要接 896 維內部表示，需要重新匯出。

### 1.2 公開文件〔文件〕

- 幀率：Qwen3-ASR 技術報告寫 AuT 編碼器對 128 維 Fbank 做 8 倍降採樣，得到 **12.5 Hz**（每幀 80 ms）。強制對齊器的時間戳也以 80 ms 幀為單位。https://arxiv.org/abs/2601.21337
- 大小：0.6B 版的 AuT 編碼器約 180M 參數、隱藏維度 896。注意力窗口動態 1–8 秒，可串流也可離線。同上。
- AuT 原本是以 AED 形式從零訓練（Qwen3-Omni 報告寫 2,000 萬小時有標註音訊；Qwen3-ASR 報告的數字不同，未釐清）。https://arxiv.org/pdf/2509.17765
- **CTC 可用性**：沒有找到任何把 Qwen3-ASR 或 Qwen-Audio 編碼器凍結後接 CTC 的公開結果。〔文件：搜尋結果為空〕相近證據：
  - Whisper 編碼器＋CTC：「Target Speaker ASR with Whisper」先凍結其餘部分、只訓 CTC 頭 10k 步（CTC preheating），再聯合訓練。https://arxiv.org/abs/2409.09543 ；U2 Whisper 在 Whisper 編碼器上加 CTC 並用 CTC/attention 混合損失微調（編碼器未凍結）。https://arxiv.org/abs/2506.12154
  - 凍結編碼器常常比較差：Whisper-base 凍結編碼器比微調差約 14.8 WER 點。https://arxiv.org/abs/2604.06507
  - Soundwave 用 CTC 損失訓練 adapter，把凍結音訊編碼器對齊到 LLM 空間。https://arxiv.org/abs/2502.12900
  - 凍結自監督（SSL）編碼器＋CTC：SUPERB 基準凍結上游、只訓下游（2 層 BiLSTM＋CTC，不是單一線性層），train-clean-100 訓練、test-clean 測試。HuBERT Large 3.62%、WavLM Large 3.44%、wav2vec 2.0 Large 3.75% WER（數字取自 2026 年第二手表格）。https://arxiv.org/abs/2105.01051 ，https://arxiv.org/pdf/2606.19398 〔文件〕〔推論〕這表示凍結編碼器可以做好 CTC，但下游通常不只一層線性層。
- 〔推論〕12.5 Hz 對中文足夠（口語約每秒 4–6 字），但英文子詞（BPE）在快語速時可能接近「幀數 ≥ 標籤數＋重複數」的 CTC 上限。對策：英文用較大的 BPE 單位，或在 CTC 頭前加 2 倍上採樣。需要在步驟 A 量測「CTC 不可行句數」。
- 〔推論〕CTC 頭不能用 Qwen 的 151,936 詞表：`1024×151936` 約 155M 參數。要用自訂詞表（常用中文字約 5–7k＋英文 BPE 1–2k），頭約 6–9M 參數、int8 約 8 MB。

### 1.3 授權〔文件＋推論〕

- Qwen3-ASR 技術報告與阿里雲部落格都寫權重以 **Apache-2.0** 釋出。官方 Hugging Face 頁面的 metadata 標籤是 `license:apache-2.0`，BF16 權重共 938,008,576 參數、1,876,091,704 bytes（本次以 curl 讀頁面 HTML 到 stdout，未存檔）。https://huggingface.co/Qwen/Qwen3-ASR-0.6B ，https://arxiv.org/abs/2601.21337 ，https://www.alibabacloud.com/blog/602843 ，https://github.com/QwenLM/Qwen3-ASR 。社群鏡像指出上游 repo 沒附 LICENSE 檔，只在 metadata 宣告。https://huggingface.co/majentik/Qwen3-ASR-0.6B-MLX-6bit
- 〔推論，非法律意見〕Apache-2.0 對衍生權重的要求：散布時附上授權全文與 NOTICE、標明修改過的檔案、保留著作權聲明；沒有使用領域限制、沒有 share-alike；Taipo 新訓練的 CTC 頭與解碼器可以用 Taipo 自選的授權。專利授權在提起專利訴訟時終止（第 3 條）。
- 〔推論〕Apache-2.0 不限制模型「輸出」的用途，所以用 Qwen3-ASR 轉寫音訊當偽標籤，授權上沒有障礙。真正的限制來自**被轉寫的音訊本身**的授權（見第 3 節）。

## 2. 前例與預期準確率

### 2.1 數字總表（全部為論文自述，不是 Taipo 量測）

| 系統 | 架構 | 大小 | 結果 | 來源 |
|---|---|---|---|---|
| U2++（WeNet） | Conformer＋CTC＋L2R/R2L 注意力解碼器各 3 層（d=256） | 論文未列總數 | AISHELL-1 CER 4.63%（attention rescoring，全上下文；搜尋摘錄的表格版面錯亂，未對照 PDF） | https://arxiv.org/abs/2106.05642 |
| Chuang 等人 2021（SEAME，dev 集） | Conformer CTC／Mask-CTC＋拼音轉中文解碼器／Conformer AR | — | TER devman/devsge：CTC 24.2/35.0（RTF 0.01）；Mask-CTC 16.5/24.4；最佳 NAR 15.3/22.3（RTF 0.02）；AR Conformer＋RNN-LM 14.3/20.6（RTF 1.03） | https://arxiv.org/abs/2104.02258 （ar5iv Table 2） |
| Paraformer-large | CIF＋單步 NAR | 220M | AISHELL-1 CER 5.2%、AISHELL-2 6.19%，比 AR 快 >12 倍 | https://arxiv.org/abs/2206.08317 |
| SenseVoice-Small | SAN-M 編碼器＋CTC（NAR） | 約 234M（社群卡片） | Taipo 實測 ascend_mixed 15.69% | https://arxiv.org/abs/2407.04051 ，https://huggingface.co/handy-computer/SenseVoiceSmall-gguf |
| Distil-Whisper | 保留 Whisper 編碼器、解碼器 32→2 層，偽標籤蒸餾 | 參數少 51% | 平均 WER 在 teacher 1% 內、快 5.8 倍；最差集合 +2.1%；16 層解碼器在 0.1% 內 | https://arxiv.org/abs/2311.00430 |
| distil-small.en | 解碼器 4 層 | — | 卡片說 4 層是可用下限 | https://huggingface.co/distil-whisper/distil-small.en |
| Mask-CTC | CTC 初稿＋遮罩重猜 | — | WSJ WER 17.9%→12.1%；CPU RTF 0.07，最多比 AR 快 116 倍 | https://arxiv.org/abs/2005.08700 |
| Improved Mask-CTC | Conformer＋動態長度預測（DLP） | — | WSJ 15.5%（CTC）→9.1% | https://arxiv.org/abs/2010.13270 |
| Align-Refine | 在 CTC 對齊上迭代精修 | — | WSJ dev93：16.2（0 輪）→14.1（1）→13.9（3）→13.7（5）；RTF 為 AR 的 1/14；LibriSpeech test-other 9.0% | https://arxiv.org/abs/2010.14233 |
| Align-Refine 串流 deliberation（Google） | 56M RNN-T＋30M Align-Refine | 30M 精修器 | WER 7.8%→6.4%，大部分收益在 2 輪內 | https://arxiv.org/abs/2204.07556 |
| ASCEND 論文基線 | wav2vec 2.0 微調 | — | MER 27.05% | https://arxiv.org/abs/2112.06223 |
| SEAME 混合 CTC/attention（2019，舊架構，不可和 2021 數字直接比） | LSTM 解碼器 | — | test_man 34.3% / test_sge 46.3% MER | https://arxiv.org/abs/1904.03802 |
| SEAME NAR（MWER 訓練，台大） | CTC-mask NAT | — | evalman 20.28 / evalsge 28.33 MER，RTF 0.05（隨機遮罩基線）；最佳變體 20.04 / 27.56 | https://arxiv.org/abs/2110.03573 |

注意：AISHELL、WSJ、SEAME 的數字**不能**直接和 Taipo 的 ascend_mixed 比較（語料、正規化、評分規則都不同）。〔推論〕

### 2.2 預期準確率〔推論〕

- Distil-Whisper 證明「保留大編碼器、把解碼器縮到 2–4 層」在 teacher 的 1–2% WER 內。這是本設計最直接的前例。但 Distil-Whisper 用約 2 萬小時偽標籤，Taipo 的可商用中英夾雜資料量級遠小於此。
- Qwen3-ASR 的 LLM 解碼器同時扮演「語言模型」：英文專有名詞、口語修正多半來自它。小解碼器會丟掉部分語言知識。保守估計：步驟 B 成功時落在 Qwen int8（13.78%）與 SenseVoice（15.69%）之間；要接近 MLX 4-bit 的 12.58%，需要大量偽標籤。
- 步驟 A（只有 CTC 頭）合理區間很寬：可能 14–25%。AuT 是 AED 訓練，表示層不一定「逐幀可讀」，凍結時常要加 2–4 層可訓練 adapter。

## 2b. 變體比較：b1（小型 AR 注意力解碼器）vs b2（遮罩式雙向迭代精修）

Owner 2026-11-24 要求：語音轉文字需要前後看、修正已產生的字，所以把 diffusion 式（遮罩、雙向、迭代精修）解碼器列為一級變體。

定義：
- **b1**：小型 AR 注意力解碼器（WeNet U2++ 式）。兩種用法：(i) 重評分 CTC 的 N 個候選（一次平行前向）；(ii) 完整 AR beam 解碼（逐 token）。
- **b2**：CTC 初稿 → 遮掉低信心 token → 小型雙向解碼器（對編碼器做交叉注意力）平行填回，1–4 輪。家族：Mask-CTC、Align-Refine、Paraformer/CIF、擴散式 ASR（MDM-ASR、Whisfusion、Drax）。

| 面向 | b1 小型 AR 解碼器 | b2 雙向迭代精修 |
|---|---|---|
| 公開準確率 | Distil-Whisper（2–4 層在 teacher 1–2% 內）；U2++ AISHELL-1 4.63% 〔文件〕 | Align-Refine 5 輪追平 AR（WSJ）；Improved Mask-CTC WSJ 9.1%；Whisfusion LibriSpeech 8.3%（解碼器約 830M）〔文件〕 |
| 中英夾雜證據（同一篇論文、同一切分，可比） | Chuang 等人 AR Conformer＋RNN-LM：SEAME devman/devsge TER 14.3/20.6，RTF 1.03〔文件〕 | 同論文最佳 NAR（Mask-CTC＋拼音轉中文解碼器＋正則化＋模型平均）：15.3/22.3，RTF 0.02（快約 50 倍，差 1.0/1.7 點）。作者寫：在 SEAME 上 Mask-CTC 迭代精修「幾乎沒有改進」，所以只跑 1 輪。https://arxiv.org/abs/2104.02258 〔文件〕同團隊後續 MWER 論文：evalman 20.28 / evalsge 28.33、RTF 0.05 https://arxiv.org/abs/2110.03573 〔文件〕。Align-Refine **沒有**中英夾雜結果〔文件：搜尋無結果〕 |
| 插入、刪除、長度改變 | 完整 AR 解碼可自由改長度；重評分模式只能在 CTC 的 N 個候選裡選，CTC 漏掉的英文詞救不回〔推論〕 | Mask-CTC：長度鎖死在 CTC 初稿，只能替換〔文件〕；Improved Mask-CTC 加動態長度預測〔文件〕；Align-Refine 在逐幀對齊上精修，可插入與刪除〔文件〕；Paraformer 用 CIF 預測長度，單步〔文件〕 |
| 輪數 vs 延遲（batch 1） | 重評分：1 次前向（N 個候選一起）。AR：每個 token 1 次前向，10 秒約 30–60 token〔推論〕 | K 輪 × 1 次前向；Align-Refine 大部分收益在 1–2 輪；Mask-CTC 論文 CPU RTF 0.07〔文件〕。Apple GPU 上無小模型公開量測〔文件：搜尋無結果〕 |
| 大小 | 6 層、d=512 約 30–50M；Distil-Whisper 證明 2–4 層可用〔推論＋文件〕 | Google 串流 Align-Refine 精修器 30M〔文件〕；Whisfusion 830M、Drax 約 1.2B 太大〔文件〕 |
| 訓練配方 | 序列級蒸餾：教師轉寫 → 交叉熵；加 CTC 輔助損失；有 WeNet 現成配方（Apache-2.0）〔文件〕 | 遮罩預測損失（隨機遮罩比例）＋模擬插入／刪除；或 Align-Refine 的對齊精修損失；ESPnet 有 Mask-CTC 配方、Amazon 有 align-refine 程式碼〔文件〕 |
| 資料需求 | 和 b2 同級；AR 解碼器學語言模型，資料越多越好〔推論〕 | 和 b1 同級；需要 CTC 初稿的錯誤分佈接近推論時，最好用步驟 A 的 CTC 頭自己產生初稿做訓練〔推論〕 |
| 即時預覽 | CTC 每塊更新預覽；AR 或重評分要在句尾重跑，預覽與最終字不同時會「跳字」〔推論〕 | 天然契合：音訊每長一塊，CTC 初稿更新，只對新的與低信心位置重精修 1 輪；12.5 Hz 讓 10 秒只有 125 個對齊位置，對齊空間精修成本低〔推論〕 |
| 主要風險 | 小 AR 解碼器的英文專有名詞幻覺；逐 token 延遲隨輸出長度增加 | 完全依賴 CTC 初稿品質；Mask-CTC 版本救不回刪除；遮罩門檻要調 |

**建議先做 b2，採 Align-Refine 式（對齊空間精修），b1 重評分當對照。**〔推論〕理由：
1. b2 直接滿足 Owner 的需求（雙向、可改已出字）與即時預覽。
2. Align-Refine 解決 Mask-CTC 的長度鎖死問題；這對中英夾雜很重要，因為 CTC 最常見的錯是把英文詞切碎或漏掉。
3. b2 只跑 1 輪時，成本和 b1 重評分同級（1 次前向），所以 b2 的速度下限不比 b1 差。
4. b1 重評分實作最簡單，當作「精修有沒有用」的對照組。若 b2 在刪除錯誤上失敗，再升級到 b1 完整 AR 解碼。

這個建議的兩個限制：
- SEAME 的中英夾雜證據屬於 Mask-CTC 家族，不是 Align-Refine。Align-Refine 用在中英夾雜是推論。〔文件＋推論〕
- Align-Refine 在逐幀對齊上精修，所以輸出長度仍受 12.5 Hz 幀數限制（見 1.2 節）。它解決的是「長度鎖死在 CTC 初稿」，不是「幀數不夠」。〔推論〕
- SEAME 上迭代沒有幫助，代表 b2 的價值主要來自「雙向解碼器看整句」，不是「多輪」。預設 1 輪，2 輪只在量測顯示有效時才開。〔文件＋推論〕

## 3. 可商用的訓練資料

鐵則：Tier 1 評測集（`common_voice_zh_tw` n=300、`ascend_mixed` n=350、`ascend_test` n=350）**絕對不能**進訓練。已知事實：`ascend_mixed` 與 `ascend_test` 都抽自 `CAiRE/ASCEND` 的 `test` split；`common_voice_zh_tw` 抽自 `OpenFormosa/common_voice_25_zh-TW` 的 `test` split，含 247 個 `client_id`。〔文件：本 repo `vcore-exp1-tier1-report-2026-11-23.md` 與相關報告〕

| 資料 | 授權 | 商用 | 中英夾雜 | 判定 |
|---|---|---|---|---|
| Common Voice zh-TW / zh-CN / en | CC0-1.0；zh-TW v25 約 131 小時（驗證約 80 小時）〔文件〕 | 可 | 很少 | **可用**。只用 train/dev；排除評測集的 247 個 `client_id` 與相同句子文字。部分版本下載頁要求「不嘗試辨識說話者」〔文件〕 https://datacollective.mozillafoundation.org/datasets/cmn2g7eaj01fio10769r1m96n |
| AISHELL-1 | OpenSLR SLR33 頁面標示「Apache License v.2.0」（本次讀頁確認）；有第三方目錄寫 CC BY-NC-ND 4.0，以 OpenSLR 為準〔文件〕 https://www.openslr.org/33/ | 可 | 無；約 178 小時（論文） | **可用** https://arxiv.org/abs/1709.05522 |
| ASCEND train | CC-BY-SA-4.0〔文件〕 https://huggingface.co/datasets/CAiRE/ASCEND | 見右 | 有：9,869 句、8.78 小時（論文 Table 4） | **可用於內部診斷，不建議用於出貨權重**。(1) 論文寫 train/val/test 的說話者組合互斥，可做說話者獨立評測〔文件〕 https://arxiv.org/abs/2112.06223 ，所以不會因說話者重疊而讓 Tier 1 評測虛高；但同一場對話主題與用語仍可能相近〔推論〕。(2) CC 官方：以 SA 內容訓練的模型若公開分享，需用相同授權〔文件〕 https://creativecommons.org/using-cc-licensed-works-for-ai-training-2/ ；App 內附權重即為散布〔推論〕 |
| SEAME | LDC2015S04，授權為「LDC User Agreement for Non-Members」，費用需登入查看（本次讀頁確認）〔文件〕 https://catalog.ldc.upenn.edu/LDC2015S04 | 需付費授權，商用條款未讀到 | 有；train 114.6＋val 6.0＋devman 7.5＋devsge 3.9 小時（Chuang 等人 Table 1）；另一目錄寫約 192 小時，以論文切分為準 | **需 Owner 決定花費** |
| TALCS | 論文稱 permissive license 免費下載；2025 論文稱因授權已無法取得〔文件，互相衝突〕 | 不明 | 有，約 587 小時 | **Owner 查 TAL 頁面確認** https://arxiv.org/abs/2206.13135 |
| MagicData-RAMC | CC BY-NC-ND 4.0〔文件〕 https://openslr.org/123 | 否 | 少 | **排除** |
| WenetSpeech | 論文寫非商用〔文件〕 https://arxiv.org/abs/2110.03370 | 否 | 少 | **排除** |
| Emilia（原版 101k 小時） | CC BY-NC 4.0〔文件〕 https://huggingface.co/datasets/amphion/Emilia-Dataset | 否 | 有 | **排除** |
| Emilia-YODAS（114k 小時） | CC BY 4.0，但音訊著作權仍屬原 YouTube 上傳者〔文件〕 | 授權上可，著作權有風險 | 有 | **Owner／法務決定**；若用，是偽標註的主要音訊來源 |
| 偽標註（Qwen3-ASR 當教師） | Apache-2.0 不限制輸出〔推論〕 | 取決於音訊來源 | 取決於音訊來源 | **可行**。用 Distil-Whisper 的 WER 門檻過濾（有原始標籤時）或信心門檻（無標籤時）〔文件：方法〕 |

〔推論〕結論：可商用且乾淨的資料主要是單語朗讀。中英夾雜能力只能靠 (1) Qwen3-ASR 對可商用夾雜音訊的偽標註，或 (2) 付費授權（SEAME），或 (3) 合成資料（TTS 夾雜語句，TTS 模型授權另議）。

## 4. 算力估算〔推論，全部未實測〕

基準：M1 Pro 32 GiB（本機，hw.memsize 34,359,738,368 bytes）〔實測〕；Qwen3-ASR MLX 4-bit 在本機 GPU 的 RTF 0.027–0.052〔文件：本 repo `vcore-codeswitch-model-candidates-2026-11-24.md`，先前實測〕。

### 步驟 A：凍結編碼器，只訓 CTC 頭（MLX，M1 Pro）

- 資料：Common Voice zh-TW＋zh-CN 部分（CC0，約 100 小時）＋AISHELL-1（178 小時）＋ASCEND train（8.78 小時，只做內部診斷）。合計約 290 小時，全部已有人工標籤，**不需要偽標註**。
- 牆鐘時間：編碼器特徵約 3 小時＋訓練 2–10 小時 ≈ 5–15 小時。若要加 1,000 小時偽標註，另加約 40 小時（Qwen MLX RTF 0.04）。
- 做法：先把編碼器輸出算好存檔（1024 維 × 12.5 幀/秒 × float16 ≈ 25.6 KB/秒音訊；100 小時約 9.2 GB），再訓 CTC 頭。
- 編碼器前向：約 9 GFLOP/秒音訊（180M 參數 × 2 × 12.5 幀＋卷積約 4 GFLOP）。M1 Pro GPU 實際約 1 TFLOPS 時，約 100 倍即時；100 小時音訊約 1 小時，1,000 小時約 10 小時。
- 訓練 CTC 頭（線性層或＋2–4 層 adapter，6–25M 參數）：數十分鐘到數小時；峰值記憶體 2–6 GB。
- 前提：需要可訓練框架下的編碼器權重。本機已快取的 MLX 4-bit 權重會和出貨用的 int8 ONNX 有量化差異；乾淨做法是下載官方 safetensors（需 Owner 核准下載）。

### 步驟 B：蒸餾小解碼器（b1 或 b2）

- 偽標註成本：本機 Qwen MLX 4-bit RTF 約 0.04 → 1,000 小時音訊約 40 小時牆鐘時間，零花費。雲端 A100 批次推論估計 2–5 GPU 小時。
- 訓練成本：解碼器 30–100M 參數；1,000 小時約 1,400 萬 token；每 epoch 約 6×50M×14.4M ≈ 4.3 PFLOP，A100 實際 100 TFLOPS 約 1 分鐘。瓶頸是資料讀取。20 epoch＋重試約 5–20 GPU 小時。
- 合計：10–40 A100 GPU 小時 × US$1.29–1.99（Lambda A100 40 GB on-demand，不同時間的頁面快照，價格會變）≈ **US$13–80**；乘 3 倍緩衝 ≤ US$250。H100 約 US$2.49–4.29/小時〔文件〕 https://lambda.ai/service/gpu-cloud/pricing
- 也可全在 M1 Pro 上做（MLX），估計數天牆鐘時間、零花費。

## 5. 分階段計畫與 go/no-go

所有 MER 都用 Tier 1 現行 `MER_s2twp_filler`、配對 bootstrap 95% CI，與 SenseVoice（15.69%）同一批 350 句比較。

**階段 0：資料隔離閘門（無訓練）**
- 建立 Tier 1 三個評測集的 SHA-256 清單＋文字清單＋`client_id`／說話者清單。
- 訓練資料進場前自動比對：音訊雜湊、正規化後文字、說話者都不得命中。命中 1 筆即停。
- 需核准：資料下載（Common Voice train/dev、官方 Qwen3-ASR safetensors）。

**階段 A：CTC 頭（M1 Pro，零花費）**
- A1：線性 CTC 頭，自訂詞表（中文字＋英文 BPE）。訓練資料：Common Voice（CC0）＋偽標註（見階段 B 的音訊來源）。
- 量測：MER（三個 Tier 1 集合）、CTC 不可行句數（標籤長於幀數）、頭大小、峰值記憶體、RTF。
- **通過**：ascend_mixed MER < 15.69%，且 ΔMER（SenseVoice − CTC 頭）的 CI 下界 > 0；common_voice_zh_tw 不比 SenseVoice 差超過 1 個百分點；CTC 不可行句 < 1%。
- **未通過（任何其他結果）**：加 2–4 層可訓練 adapter（約 20M，仿 SUPERB 的 2 層下游）再試一次。
- **補救後仍未通過 → 停止本路線。** 區分原因：看 common_voice_zh_tw（單語、訓練資料充足）。若它也輸 SenseVoice，結論為「凍結表示不適合 CTC」；若它贏、只有 ascend_mixed 輸，結論為「缺中英夾雜資料」，改評估偽標註或 SEAME 後再決定是否重開。

**階段 A2（出貨權重）**：若 A 用了 ASCEND train，出貨前用不含 ASCEND 的資料重訓，再跑一次 A 的通過條件。

**階段 B：b2 精修器（Align-Refine 式）＋ b1 重評分對照**
- B1：偽標註（Qwen3-ASR 當教師，信心過濾），訓練 b2（約 30–50M）與 b1 重評分解碼器（約 30M）。
- 共同條件（三種結果都要）：全部檔案 ≤ 350 MB；峰值記憶體 ≤ 0.85 GB（SenseVoice 實測 0.68 GB 的 1.25 倍）；batch 1 CPU RTF ≤ 0.08。
- 結果分三段，全部用同一批 350 句做配對 bootstrap：
  - **B-Qwen 等級**：Δ（本模型 − Qwen int8）的 CI 上界 ≤ +0.5 個百分點，且 Δ（SenseVoice − 本模型）的 CI 下界 > 0 → 本路線成功，進階段 C。
  - **B-優於 SenseVoice**：Δ（SenseVoice − 本模型）的 CI 下界 > 0，但未達 Qwen 等級 → 可作為 SenseVoice 的替代基線，接兩段式路由（低信心才叫 Qwen3-ASR），見 `vcore-two-stage-routing-sim-2026-11-24.md`。
  - **B-未優於 SenseVoice**（CI 下界 ≤ 0，含 MER > 15.69%）→ 停止 B，只保留階段 A 的 CTC 頭當信心來源。
- **預期結果**：本報告推估最可能落在「B-優於 SenseVoice」或「B-未優於 SenseVoice」。「B-Qwen 等級」需要大量中英夾雜偽標籤，目前沒有可商用來源。〔推論〕
- **b2 vs b1 判定**：b2 在 1 輪內不輸 b1 重評分（Δ CI 含 0 或更好）→ 採 b2；b2 的刪除錯誤明顯多於 b1 → 加 b1 完整 AR 解碼再比。

**階段 C：iPhone 可行性**（只有 B 通過才做）：Core ML 或 ONNX Runtime 轉檔、記憶體量測。

### 需要 Owner 核准

1. 下載：Qwen3-ASR-0.6B 官方權重、Common Voice train/dev、任何新的 Python 套件（MLX 訓練、tokenizer 工具）。
2. 授權決策：ASCEND train 是否只做內部診斷、出貨權重不用（建議如此）、Emilia-YODAS 的著作權風險、TALCS 是否可取得。
3. 花費：SEAME 的 LDC 授權費（若要）、雲端 GPU（建議上限 US$250）。

### 風險

1. 凍結 AuT 表示對 CTC 不友善（最大技術風險，階段 A 直接驗證）。
2. 可商用中英夾雜資料不足；偽標註會繼承 Qwen3-ASR 的錯誤（學生上限 ≈ 教師）。
3. 評測洩漏：ASCEND 的說話者切分互斥〔文件〕，但主題與用語可能相近；Common Voice 要排除評測集的 `client_id` 與句子文字。
4. 量化落差：訓練用 float16 特徵、出貨用 int8 編碼器，需在階段 A 用 int8 特徵驗證。
5. 12.5 Hz 對快語速英文的 CTC 長度上限。
6. 授權：Apache-2.0 的 NOTICE 義務要進 App 的授權頁；上游 LICENSE 檔缺失需確認。
7. 記憶體賣點：本設計的峰值推估與 SenseVoice 同級，不會比 SenseVoice 更省；賣點是「SenseVoice 的記憶體、更好的中英夾雜」，不是「最低記憶體」。〔推論〕

## 未解問題

1. 「≤ 350 MB」指檔案大小還是峰值記憶體：本報告採檔案大小，需 Owner 確認。
2. SEAME 在 LDC 的商用條款與價格（頁面需登入才顯示費用）。
3. TALCS 現在能否取得、授權為何。
4. MDM-ASR、Whisfusion、Drax 的中文或中英夾雜結果：本次摘錄沒有。
5. 小型 b2 精修器在 Apple GPU／CPU、batch 1 下每輪的實際延遲：沒有公開量測，需 Taipo 自己量。
