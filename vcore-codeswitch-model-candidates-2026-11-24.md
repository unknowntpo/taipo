# 中英混說候選模型調查（Qwen3-ASR、FireRedASR2、Fun-ASR-Nano、Paraformer）

## 結論（5 行）

1. 第一個下載：`sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2`（878,702,423 B），在現有 `sherpa-onnx v2.0.3` runtime 上跑。【文件】
2. 理由：Apache-2.0 可商用；官方 sherpa-onnx 檔；v2.0.3 C API 已有 `qwen3_asr` 欄位；不用新 runtime。【文件】
3. 混說證據只有第三方：Kanal 在 ASCEND `mixed` 60 句量到 Qwen3-ASR-0.6B MER 12.3%（auto），1.7B 反而 23.1%。【第三方文件，非本專案量測】
4. 代價：四個 LLM 類候選的 int8 檔都在 0.84–1.0 GB，記憶體推估是 SenseVoice（峰值 683.5 MB）的 1.5–2 倍以上。【推論】
5. 零下載前置步驟：本機已快取 `moona3k/mlx-qwen3-asr-0.6b-4bit`（517 MB）與 `mlx-qwen3-asr 0.4.4` wheel，可先用 `uv --offline` 量準確度。【本機檢查】

## 證據來源與量測條件

- 工具：`curl`（Hugging Face API 與 raw README）、`gh api`（GitHub release、LICENSE、PR）、WebSearch。只讀網頁，沒有下載模型、權重、程式或套件。
- 時間：2026-11-24 08:07（本機時間）。commit `55201a8`。機器 `MacBookPro18,3`（M1 Pro）。load average `132.80 83.37 51.65`（另一個 agent 在同 worktree 建置）。
- 本文件沒有任何本機量測數字。每個數字都標【文件】（官方頁面）、【第三方】或【推論】。
- 檔案大小單位：位元組（B），十進位 MB（1 MB = 10^6 B）。

## 1. 授權（App Store 商用）

| 模型 | 授權（原文名稱） | 商用 App Store | 來源 |
|---|---|---|---|
| Qwen3-ASR-0.6B／1.7B | `apache-2.0`（模型卡 metadata）；GitHub repo `Apache-2.0` | 可以（需保留 NOTICE／授權聲明）【文件】 | https://huggingface.co/Qwen/Qwen3-ASR-0.6B 、https://github.com/QwenLM/Qwen3-ASR |
| FireRedASR2-AED | `apache-2.0`（模型卡 metadata）；GitHub `FireRedTeam/FireRedASR2S` `Apache-2.0` | 可以【文件】 | https://huggingface.co/FireRedTeam/FireRedASR2-AED 、https://github.com/FireRedTeam/FireRedASR2S |
| Fun-ASR-Nano-2512 | `apache-2.0`（模型卡 metadata）；GitHub `FunAudioLLM/Fun-ASR` `Apache-2.0`；HF repo 內沒有 LICENSE 檔 | 可以【文件】；HF repo 缺 LICENSE 檔，上架前要再確認【推論】 | https://huggingface.co/FunAudioLLM/Fun-ASR-Nano-2512 、https://github.com/FunAudioLLM/Fun-ASR |
| Paraformer-zh | `apache-2.0`（HF `funasr/paraformer-zh` metadata）；但 FunASR repo 另有 `MODEL_LICENSE`（「FunASR Model Open Source License Agreement Version 1.1」） | 不確定：兩份授權互相衝突。`MODEL_LICENSE` 允許使用與分享，要求標示來源，並寫「僅供參考與學習」【文件】 | https://huggingface.co/funasr/paraformer-zh 、https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE |
| （對照）SenseVoice-Small（現用） | HF metadata `other`，`license_link` 指向同一份 FunASR `MODEL_LICENSE` | 與 Paraformer 同樣不確定【文件】 | https://huggingface.co/FunAudioLLM/SenseVoiceSmall |

注意：現用的 SenseVoice 也受 FunASR `MODEL_LICENSE` 約束。換成 Apache-2.0 模型可以順便消掉這個授權風險。【推論】

## 2. 參數、檔案大小、LLM decoder

| 模型 | 參數 | 有 LLM decoder | 官方原始權重 | 量化版本（檔案大小） |
|---|---|---|---|---|
| Qwen3-ASR-0.6B | AuT encoder 180M + Qwen3-0.6B（技術報告 §2）【文件】 | 有（Qwen3-0.6B） | `model.safetensors` 1,876,091,704 B（bf16） | sherpa int8 tarball 878,702,423 B（官方 sherpa）；MLX 8bit 1,006 MB、4bit 708 MB（mlx-community）；MLX 4bit 517 MB（moona3k，本機已快取）；GGUF Q8_0 805 MB + mmproj Q8_0 214 MB（ggml-org） |
| Qwen3-ASR-1.7B | AuT encoder 300M + Qwen3-1.7B【文件】 | 有（Qwen3-1.7B） | 4,220,320,824 + 478,200,688 B（bf16） | 無官方 sherpa 檔；MLX 8bit 2,463 MB（mlx-community）；GGUF（ggml-org、社群） |
| FireRedASR2-AED | 「1B+」（技術報告）【文件】 | 沒有（Conformer encoder + Transformer AED decoder） | `model.pth.tar` 4,731,558,506 B | sherpa int8 tarball 838,589,068 B；sherpa CTC int8 tarball 520,516,278 B（官方 sherpa）；MLX 4,566 MB（社群） |
| FireRedASR2-LLM | 「8B+」【文件】 | 有（Qwen2-7B-Instruct） | 3.63 GB + 15.2 GB | 太大，不列入 |
| Fun-ASR-Nano-2512 | 800M（模型卡）【文件】 | 有（Qwen3-0.6B，repo 內有 `Qwen3-0.6B/` 目錄） | `model.pt` 1,971,149,431 B | sherpa int8：`embedding` 155.6 MB + `encoder_adaptor` 237.8 MB + `llm` 600.4 MB（官方 sherpa，tarball 841,730,611 B）；GGUF q8_0 1,045 MB、f16 1,676 MB（官方 FunAudioLLM）；MLX 8bit 1,546 MB（mlx-community） |
| Paraformer-zh（對照） | 220M【文件】 | 沒有（非自回歸 NAR） | `model.pt` 880,502,012 B | sherpa int8 `model.int8.onnx` 238,429,929 B（官方 sherpa，2025-10-07）；small int8 tarball 77.9 MB |

- sherpa tarball 是 bz2 壓縮檔，解壓後大小沒有公開。Qwen3 int8 解壓後檔案應為 `conv_frontend`、`encoder`、`decoder` 三個 ONNX 加 tokenizer 目錄（依 C API 欄位）。【推論】
- sherpa 官方清單：`gh api repos/k2-fsa/sherpa-onnx/releases/tags/asr-models`。

## 3. Apple Silicon 本機 runtime（不需伺服器）

| 模型 | sherpa-onnx | MLX | GGUF（llama.cpp） | Core ML | PyTorch MPS |
|---|---|---|---|---|---|
| Qwen3-ASR-0.6B | 官方（`OfflineQwen3ASRModelConfig`，v2.0.3 已有，僅 offline） | 社群：mlx-audio 官方 README 列為支援；`mlx-qwen3-asr`（moona3k） | 社群：ggml-org 自動轉檔，需含 llama.cpp PR #32571 | 社群：`aufklarer/Qwen3-ASR-CoreML` | 官方 `qwen-asr` 套件走 transformers，MPS 未明載【推論可行】 |
| Qwen3-ASR-1.7B | 無 | 社群（mlx-audio、mlx-community） | 社群 | 未見 | 同上 |
| FireRedASR2-AED | 官方（`fire_red_asr` 與 `fire_red_asr_ctc`） | 社群（4.6 GB，未量化） | 社群（cstr） | 未見 | 官方 repo 是 PyTorch，MPS 未明載 |
| Fun-ASR-Nano | 官方（`funasr_nano`） | 社群（mlx-community） | 官方（`FunAudioLLM/Fun-ASR-Nano-2512-GGUF`，FunASR `runtime/llama.cpp`） | 未見 | 官方範例用 `cuda:0`，MPS 未明載 |
| Paraformer-zh | 官方（離線與串流） | 未查 | 官方 `FunAudioLLM/Paraformer-GGUF` | 社群 `FluidInference/paraformer-large-zh-coreml` | 未查 |

本機現況：`sherpa-onnx-v2.0.3-osx-arm64` 只有 `lib/` 與 `include/`，沒有 `bin/sherpa-onnx-offline` CLI。【本機檢查】

## 4. 中英混說（code-switching）分數

| 模型 | 公開數字 | 來源 | 可信度 |
|---|---|---|---|
| Qwen3-ASR-0.6B | ASCEND test `mixed` 60 句：MER 12.3%（auto）、12.0%（forced zh）；`zh` 15 句 8.3% | Kanal `docs/PROGRESS.md`（https://github.com/TONiiV/Kanal/pull/290），AMD Ryzen CPU，runtime 與量化未寫 | 第三方，n 小，MER 定義與本專案不同（繁轉簡，沒有 filler 規則） |
| Qwen3-ASR-1.7B | 同上：23.1%（auto）、14.5%（forced）；auto 有 1 句空輸出 | 同上 | 同上。1.7B auto 比 0.6B 差，原因不明【推論：語言偵測失誤】 |
| Qwen3-ASR（兩者） | 模型卡與技術報告（arXiv 2601.21337）沒有 ASCEND／TALCS／SEAME 數字 | https://arxiv.org/abs/2601.21337 | 【文件】 |
| FireRedASR2 | 模型卡寫「支援 code-switching」，訓練資料包含混說；技術報告 Table 2 沒有混說測試集 | https://arxiv.org/abs/2603.10420 | 只有宣稱，沒有數字【文件】 |
| Fun-ASR-Nano | 技術報告 Table 5：混說測試集 A（`yiwu2/daily_dialogue_mixed_chinese_english_speech_tts`，TTS 合成）與 B（內部錄音）。表內數字（離線 w/ RL：A 1.55%、B 4.49%；串流 w/ RL：A 2.28%、B 5.07%）是 Fun-ASR 系統，報告沒有分開列 Nano | https://arxiv.org/abs/2509.12508 | 【文件】，但不能直接當 Nano 的分數 |
| Paraformer-zh | 模型卡寫「Chinese + English mixed recognition」，沒有數字 | https://huggingface.co/funasr/paraformer-zh | 【文件】 |
| （對照）SenseVoice-Small | CS-Dialogue MER 約 6.71%（不是 ASCEND） | https://arxiv.org/abs/2502.18913 | 第三方 |

本專案基準：SenseVoice-Small int8 在 `ascend_mixed` 的 `MER_s2twp_filler` 是 15.69%（題目提供，前一輪 `taipo-asr score` 實測）。

## 5. 串流

- Qwen3-ASR：官方支援串流，只在 vLLM backend（CUDA）。模型卡 Table：0.6B 串流平均 WER 4.40%，離線 3.48%。sherpa-onnx 只提供 offline。【文件】
- FireRedASR2-AED：技術報告寫「除非另外說明，結果都是非串流」；ASR 沒有串流說明，只有 VAD 有串流。【文件】
- Fun-ASR-Nano：模型卡 tag 有 `streaming`，報告 Table 5 有串流數字；開源程式是否附串流推論沒有確認。【文件＋未確認】
- Paraformer：有官方串流版本（sherpa `streaming-paraformer`）。【文件】
- Taipo 現在的 SenseVoice 也是 offline 整句辨識，所以 offline 候選可以直接對比。【推論】

## 6. 繁體中文／台灣華語

- Qwen3-ASR：模型卡 CV-zh-tw WER：0.6B 5.59%、1.7B 3.77%（Whisper-large-v3 7.84%）。這是唯一有台灣華語分數的候選。輸出字形（簡或繁）沒有說明。【文件】
- Fun-ASR-Nano：語言清單有 7 種方言與 26 種地區口音，沒有台灣。【文件】
- FireRedASR2、Paraformer-zh：沒有台灣華語數字。訓練資料以中國大陸為主，輸出應為簡體。【推論】
- 本專案的 `MER_s2twp_filler` 先做簡轉繁（s2twp），所以簡體輸出不會被當成錯字。【既有計分規則】

## 7. 量測計畫

### 7.0 零下載前置步驟（建議先做）

- 模型：本機已快取的 `models--moona3k--mlx-qwen3-asr-0.6b-4bit`（`bits 4`，`audio_tower_bits 8`，517 MB）。
- Runtime：uv 快取裡的 `mlx-qwen3-asr 0.4.4` 與 `mlx 0.32.4`。
- 執行：`uv run --offline` 建立隔離環境。若 uv 要求網路，就停止並回報，不下載。
- 目的：在下載 879 MB 之前，先確認 Qwen3-ASR-0.6B 在 `ascend_mixed` 是否勝過 SenseVoice。
- 限制：MLX 4-bit 與 sherpa int8 的數值不同；此結果只用來決定要不要下載。【推論】

### 7.1 第一個下載（需 owner 核准）

- 檔案：`https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2`
- 大小：878,702,423 B（壓縮檔）。總下載量就是這一個檔案。
- Runtime：沿用 `$HOME/Library/Application Support/Taipo/runtimes/sherpa-onnx-v2.0.3-osx-arm64`。不需要新 runtime。
- 下載後先記錄每個解壓檔案的大小與 SHA-256。

### 7.2 接到 `taipo-asr`（程式工作，需另開 Spec）

1. 用 clang `offsetof` 對 v2.0.3 `c-api.h` 量出 `SherpaOnnxOfflineModelConfig.qwen3_asr` 各欄位位移。理由：`Sources/TaipoSherpa/SherpaOfflineBridge.swift` 用固定位移寫結構。
2. 在 `Sources/taipo-asr/Engines.swift` 新增 engine `qwen3-asr-0.6b-int8`。設定 `temperature = 0`（greedy）與 `max_new_tokens`，固定 `seed`。
3. 每句寫一筆 `ResultRecord`（`id`、`engine`、`text`、`seconds`、`audio_seconds`）到 `<set>/results/qwen3-asr-0.6b-int8.jsonl`。
4. 先跑 `--limit 50` 做提前淘汰，再跑全集。

### 7.3 計分

對三個 Tier 1 資料集各跑一次：

```
taipo-asr score --dir "$HOME/Library/Application Support/Taipo/asr-eval-public/<set>" \
  --tier public_tier1 --compare sensevoice-int8-zh:qwen3-asr-0.6b-int8 \
  --verify-manifest <該資料集 manifest> --summary-out <scratchpad>/<set>-qwen3.json
```

- 資料集：`common_voice_zh_tw`（n=300）、`ascend_mixed`（n=350）、`ascend_test`（n=350）。
- 指標：`MER_s2twp_filler`、paired bootstrap ΔMER 與 95% CI、`Imp / Tied / Reg` 句數。
- 建議門檻（提案，需 owner 決定）：`ascend_mixed` ΔMER 的 95% CI 完全落在改善側；`common_voice_zh_tw` 退步不超過 1 pp。

### 7.4 記憶體與延遲

- 記憶體：`/usr/bin/time -l` 的 `peak memory footprint`（= `phys_footprint` 峰值）與 max RSS。與 Exp 2 同法，可以直接比 SenseVoice 的 683.5 MB 峰值。
- 延遲：每句 `seconds`，報 p50、p95、RTF。另記模型載入時間。
- 執行條件：`num_threads = 4`，CPU provider。記錄開始與結束的 load average。另一個 agent 建置時不要量延遲。
- 預期：記憶體峰值高於 1 GB。【推論，依 int8 權重約 0.88 GB 壓縮檔】

### 7.5 若 Qwen3-ASR-0.6B 沒有勝出

- 第二個下載：`sherpa-onnx-fire-red-asr2-zh_en-int8-2026-02-26.tar.bz2`（838,589,068 B）。理由：Apache-2.0、沒有 LLM decoder（推論：長篇幻覺風險較低）、宣稱支援混說。
- 對照組：`sherpa-onnx-paraformer-zh-int8-2025-10-07`（238 MB）可以量「非 LLM、同體積」的下限，但授權不確定。

## 8. 待決問題

1. 是否核准 7.0 的零下載前置步驟（用 uv 快取，`--offline`）？
2. 是否核准 7.1 下載 878,702,423 B？
3. 記憶體上限：Exp 0 曾定「權重 ≤ 350 MB」。四個混說候選都超過。要放寬，還是只接受 Paraformer 級的模型？
4. Fun-ASR-Nano 的 HF repo 沒有 LICENSE 檔；上架前要不要請法務確認 Apache-2.0 metadata 是否足夠？

## 9. Precheck（2026-11-24，零下載，MLX 4-bit）

### 9.1 結論

1. 強制中文（`language="Chinese"`）在三個資料集都不輸 SenseVoice。兩個 ASCEND 資料集顯著較好。【實測】
2. `ascend_mixed`：`MER_s2twp_filler` 15.69% → 12.58%，ΔMER +3.11 pp，95% CI [+1.75, +4.45]。【實測】
3. 英文詞錯誤（`en_term_oov_or_split`）在 `ascend_mixed` 從 353 降到 214。這就是混說改善的主要來源。【實測】
4. auto 模式在 `common_voice_zh_tw` 顯著退步（ΔMER −3.64 pp）：18 句空輸出，27 句判成粵語。產品若採用，要固定語言或修正語言偵測。【實測】
5. 代價：`phys_footprint` 峰值 1.15–1.19 GB，SenseVoice 為 0.66–0.68 GB。【實測】

### 9.2 條件與 provenance

- 模型：`moona3k/mlx-qwen3-asr-0.6b-4bit`，snapshot `4c59c533f95c84afb796655e814709034f826f04`（4-bit，`group_size 64`，audio tower 8-bit）。本機快取，零下載。
- Runtime：`mlx-qwen3-asr 0.4.4`、`mlx 0.32.4`（Metal GPU）、`numpy 2.5.4`、`regex 2026.9.29`。來源是 uv cache 已解壓的 wheel。用 Homebrew Python 3.12.12 建 venv，用 `python -I` 執行，並設 `HF_HUB_OFFLINE=1`。
- uv 註記：`uv pip install --offline` 失敗，因為現行 uv 0.13.5 的索引 cache（`simple-v27`）沒有 `mlx-qwen3-asr`。所以改為把 cache 裡已解壓的 wheel 複製到 venv。全程沒有連網，也沒有下載。
- 推論設定：fp16 compute。每個資料集與模式先 warm-up 1 句，再從頭跑全集。每種組合只跑 1 輪。
- 資料：Tier 1 公開集。三個資料集的 `--verify-manifest` 都通過（`ascend_mixed` `830ceef7…`）。
- 計分：`taipo-asr score --tier public_tier1 --compare sensevoice-int8-zh:<candidate>`。paired bootstrap 用 10,000 次，seed 2026（`EvalStats.swift` 預設）。ΔMER = SenseVoice − 候選，正值代表候選較好。
- 計分 binary：`.build/arm64-apple-macosx/debug/taipo-asr`（verifier 已建好，sha256 前綴 `779ef7aadfa8ccf1`）。我沒有 build。計分時 HEAD 為 `a825fd2`，summary 標 `git_dirty: true`（另一個 agent 的變更）。
- 驗證計分流程：在同一個暫存目錄重算 SenseVoice `ascend_mixed`，得到 15.69%，與基準一致。
- 機器：`MacBookPro18,3`（M1 Pro）。執行時間 2026-11-24 00:15:23Z–00:20:24Z。這段時間的 1 分鐘 load average 在 24.74–68.93 之間（另一個 agent 同時在建置）。
- 隱私：JSONL、summary 與 log 都放在 scratchpad 的 `precheck/` 目錄，不在 git tree 裡。本文件不含任何轉錄文字。

### 9.3 準確度（`MER_s2twp_filler`，n = 句數）

| 資料集 | SenseVoice int8 zh | Qwen3 auto | ΔMER（95% CI） | Qwen3 強制中文 | ΔMER（95% CI） | 強制中文 Imp／Tied／Reg |
|---|---|---|---|---|---|---|
| `ascend_mixed`（350） | 15.69% [14.21, 17.25] | 12.79% [11.30, 14.38] | +2.89 pp [+1.58, +4.20] | **12.58%** [11.04, 14.18] | **+3.11 pp [+1.75, +4.45]** | 159／121／70 |
| `ascend_test`（350） | 17.35% [15.27, 19.70] | **12.61%** [10.85, 14.59] | **+4.75 pp [+3.12, +6.42]** | 14.08% [11.96, 16.56] | +3.27 pp [+1.27, +5.13] | 112／187／51 |
| `common_voice_zh_tw`（300） | 8.88% [7.36, 10.54] | 12.53% [9.97, 15.31] | −3.64 pp [−6.38, −1.12] | **7.73%** [6.25, 9.34] | +1.16 pp [−0.18, +2.45] | 64／193／43 |

- 在 `ascend_test`，auto 比強制中文好。推論原因：這個資料集含純英文句，強制中文會傷到純英文句。
- 在 `common_voice_zh_tw`，強制中文的 CI 包含 0，所以只能說「不輸」，不能說「較好」。
- scorer 的 `verdict` 欄位是絕對 MER 門檻（`stopLossMinMER`），不是兩兩比較的結論。除了 `common_voice_zh_tw` 強制中文是 `PASS_PROMOTE`，其餘五組都是 `FAIL_STOP_LOSS`，SenseVoice 在 ASCEND 也是 `FAIL_STOP_LOSS`。

### 9.4 錯誤分類（scorer `error_breakdown`，單位：錯誤 token 數）

| 資料集／引擎 | `simplified_residual` | `zh_homophone_or_near` | `en_term_oov_or_split` | `omission_or_truncation` | `insertion_or_filler_miss` |
|---|---|---|---|---|---|
| `ascend_mixed` SenseVoice | 1171 | 166 | 353 | 160 | 134 |
| `ascend_mixed` Qwen3 auto | 1175 | 142 | 232 | 125 | 166 |
| `ascend_mixed` Qwen3 強制中文 | 1181 | 148 | 214 | 122 | 171 |
| `ascend_test` SenseVoice | 724 | 97 | 207 | 163 | 64 |
| `ascend_test` Qwen3 auto | 738 | 79 | 110 | 118 | 80 |
| `ascend_test` Qwen3 強制中文 | 738 | 78 | 138 | 125 | 94 |
| `common_voice_zh_tw` SenseVoice | 631 | 186 | 0 | 11 | 3 |
| `common_voice_zh_tw` Qwen3 auto | 71 | 160 | 0 | 113 | 9 |
| `common_voice_zh_tw` Qwen3 強制中文 | 77 | 161 | 0 | 4 | 9 |

- 英文詞錯誤和漏字都下降。插入錯誤略增（`ascend_mixed` 從 134 增到 171）。
- `common_voice_zh_tw` 的 `simplified_residual` 從 631 降到 77。推論：Qwen3 對台灣口音直接輸出較多繁體字。
- auto 模式在 `common_voice_zh_tw` 的漏字是 113，強制中文只有 4。主因是 18 句空輸出。
- auto 模式的語言偵測：`common_voice_zh_tw` 有 27 句判成 Cantonese，18 句 `unknown`，3 句的語言欄位帶有未剝除的 `<|im_start|>` 標記。推論：`mlx-qwen3-asr 0.4.4` 的語言前綴解析有缺陷。

### 9.5 延遲與記憶體

| 資料集／模式 | 每句延遲 p50 | p95 | RTF | `phys_footprint` 峰值 | MLX `get_peak_memory` |
|---|---|---|---|---|---|
| `ascend_mixed` auto | 0.169 s | 0.416 s | 0.049 | 1,179.3 MB | 841.8 MB |
| `ascend_mixed` 強制中文 | 0.148 s | 0.400 s | 0.042 | 1,183.7 MB | 832.5 MB |
| `ascend_test` auto | 0.111 s | 0.247 s | 0.051 | 1,166.2 MB | 833.1 MB |
| `ascend_test` 強制中文 | 0.103 s | 0.286 s | 0.052 | 1,164.1 MB | 829.6 MB |
| `common_voice_zh_tw` auto | 0.127 s | 0.173 s | 0.031 | 1,146.5 MB | 815.8 MB |
| `common_voice_zh_tw` 強制中文 | 0.109 s | 0.151 s | 0.027 | 1,192.6 MB | 822.1 MB |

- 延遲是每句 `transcribe()` 的牆鐘時間，不含模型載入。模型載入（warm page cache）為 0.30–0.69 s。
- SenseVoice 對照（Exp 2，CPU 4 threads）：RTF 0.017–0.027，`peak memory footprint` 656.2–683.5 MB。
- 記憶體的量法有兩種，結果一致：`proc_pid_rusage` 的 `ri_lifetime_max_phys_footprint`，以及 `/usr/bin/time -l` 的 `peak memory footprint`。max RSS 只有 565–706 MB，因為 RSS 不計 Metal 配置的記憶體。
- 限制：MLX 用 unified memory。`phys_footprint` 包含歸屬到本行程的 Metal 配置，但驅動層的共用配置未必都算進來【推論】。這些是 MLX 4-bit 的數字，不是 sherpa-onnx int8 的數字。sherpa int8 跑 CPU，延遲與記憶體都要另外量。
- 量測期間 load average 偏高（24.74–68.93），延遲只能當上限參考。

### 9.6 對 7.1 下載決策的影響

- 準確度訊號成立：Qwen3-ASR-0.6B 的混說改善不是第三方單一來源，本專案 Tier 1 也量到了。
- 下載 `sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2`（878,702,423 B）仍需 Owner 核准。本 precheck 沒有下載它。
- 若核准，int8 版本要重跑同一套計分，因為量化與 runtime 都不同。強制中文與 auto 兩種都要量。
- 新的待決問題：產品要固定 `Chinese`，還是用 auto 並修正語言偵測？

## 10. int8 sherpa-onnx（2026-11-24，Owner 核准下載 1 個檔案）

### 10.1 結論

1. 準確度：int8 強制中文在三個資料集都顯著勝過 SenseVoice。`ascend_mixed` 從 15.69% 降到 13.78%，ΔMER +1.91 pp，95% CI [+0.61, +3.22]。【實測】
2. 與 MLX 4-bit 相比：兩個 ASCEND 資料集 int8 較差，約 1.2 pp。`common_voice_zh_tw` int8 較好（+1.07 pp）。【實測】
3. 記憶體：載入後常駐 1.09 GB，載入期間暫時峰值 1.53–1.57 GB。跑完整個資料集後峰值為 1.90–2.13 GB，是 SenseVoice（0.66–0.68 GB）的約 3 倍。【實測】
4. 長音訊：60 s 音訊超過 decoder 的 `max_total_len` 512。sherpa 截斷音訊，輸出只剩 2 個字，峰值升到 3.00 GB。產品必須先切段（≤ 約 39 s，建議 ≤ 10 s）。【實測＋推論】
5. 不需下載就能用的設定只省一點：關掉 arena 讓 100 句的峰值從 1.98 GB 降到 1.86 GB，60 s 的峰值從 3.00 GB 降到 2.46 GB，MER 不變。thread 數不影響峰值。【實測】

### 10.2 下載與 provenance

- 檔案：`sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2`，來源是 k2-fsa/sherpa-onnx GitHub release `asr-models`。
- 驗證：大小 878,702,423 B，與 release 標示一致。SHA-256 `393f8a14e2f5fb96746aaab342997a40641001fbd5bf9592a080a8329178ee96`，與 release `digest` 一致。
- 解壓前用 `tar -tv` 檢查：壓縮檔只有 ONNX、tokenizer JSON／txt、README，以及 `test_wavs/`。沒有可執行檔，也沒有 symlink。
- 解壓位置：`$HOME/Library/Application Support/Taipo/models/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25/`（新建的空目錄）。解壓時排除 `test_wavs/`。沒有動到其他模型目錄。
- 解壓後檔案：
  - `conv_frontend.onnx` 44,148,281 B（`d22dc442…`）
  - `encoder.int8.onnx` 182,491,662 B（`60748d3e…`）
  - `decoder.int8.onnx` 755,914,231 B（`4f6885be…`）
  - `tokenizer/` 4.5 MB
  - ONNX 合計 982,554,174 B
- 執行環境：PyPI `sherpa-onnx 2.0.3` 與 `sherpa-onnx-core 2.0.3`，加上 `numpy 2.5.4`。來源是 uv cache 已解壓的 wheel，複製進 scratchpad 的隔離 venv。沒有連網，用 `python -I` 執行。
- 推論設定：`OfflineRecognizer.from_qwen3_asr`，`decoding_method="greedy_search"`，`num_threads=4`，`provider="cpu"`，`max_new_tokens=256`。其餘用預設值（`max_total_len=512`、`temperature=1e-6`）。
- 語言：Python 的 `from_qwen3_asr` 沒有語言參數，改用 `stream.set_option("language", "Chinese")`。v2.0.3 `offline-recognizer-qwen3-asr-impl.cc:823-831` 讀取這個選項，並在 prompt 加上 `language Chinese<asr_text>`。
- 計分：`.build/arm64-apple-macosx/debug/taipo-asr`，由 verifier 建置，sha256 前綴 `ec7d4d809b7f2133`。我沒有 build。summary 的 `git_commit` 是 `2a228d9`。三個資料集的 `--verify-manifest` 都通過。paired bootstrap 用 10,000 次，seed 2026。
- 機器：`MacBookPro18,3`（M1 Pro）。執行時間 2026-11-24 01:18:32Z–01:39:01Z。1 分鐘 load average 在 5.42–39.90 之間（另一個 agent 同時在建置）。
- 隱私：JSONL、summary 與 log 都放在 scratchpad 的 `precheck/` 與 `int8/` 目錄，不在 git tree 裡。本文件不含任何轉錄文字。

### 10.3 準確度（`MER_s2twp_filler`，強制中文，n = 句數）

| 資料集（n） | SenseVoice int8 zh | MLX 4-bit zh（第 9 節） | sherpa int8 zh | ΔMER vs SenseVoice（95% CI） | ΔMER vs MLX 4-bit（95% CI） |
|---|---|---|---|---|---|
| `ascend_mixed`（350） | 15.69% | 12.58% | **13.78%** [12.23, 15.40] | **+1.91 pp [+0.61, +3.22]**，140／127／83 | −1.20 pp [−2.14, −0.25] |
| `ascend_test`（350） | 17.35% | 14.08% | **15.26%** [13.15, 17.60] | **+2.10 pp [+0.25, +3.88]**，100／192／58 | −1.18 pp [−2.34, −0.06] |
| `common_voice_zh_tw`（300） | 8.88% | 7.73% | **6.66%** [5.12, 8.36] | **+2.22 pp [+0.83, +3.64]**，70／196／34 | +1.07 pp [+0.04, +2.13] |

- ΔMER 的定義是對照組減 int8，正值代表 int8 較好。`140／127／83` 是 Improved／Tied／Regressed 的句數。
- int8 在三個資料集都沒有空輸出。

錯誤分類（scorer `error_breakdown`，單位：錯誤 token 數）：

| 資料集 | `simplified_residual` | `zh_homophone_or_near` | `en_term_oov_or_split` | `omission_or_truncation` | `insertion_or_filler_miss` |
|---|---|---|---|---|---|
| `ascend_mixed` int8 | 1178 | 143 | 244 | 147 | 182 |
| `ascend_test` int8 | 732 | 81 | 139 | 161 | 90 |
| `common_voice_zh_tw` int8 | 378 | 136 | 0 | 6 | 8 |

- 和 SenseVoice 比，英文詞錯誤從 353 降到 244（`ascend_mixed`）。和 MLX 4-bit 比，英文詞錯誤從 214 增到 244，插入錯誤從 171 增到 182。
- 推論：int8 在 ASCEND 落後 MLX，主要是英文詞與插入錯誤。可能原因是量化方式或前處理不同，這次沒有驗證。

### 10.4 延遲（上限值）

- 量法：每 60 秒檢查一次 load，01:38:08Z 降到 5.42 時開始量。測 `ascend_mixed` 前 100 句（平均 3.87 s），4 threads。
- 結果：p50 0.413 s，p95 0.857 s，RTF 0.123。模型載入 3.09 s。
- 限制：這段期間 1 分鐘 load 升到 5.55–15.88，沒有維持 ≤ 6。所以這些數字只能當上限。
- 全量執行（load 12.4–39.9）：p50 0.34–0.48 s，p95 0.86–1.36 s，RTF 0.120–0.196。
- 對照：MLX 4-bit（GPU）的 RTF 是 0.027–0.052，SenseVoice int8（CPU）是 0.017–0.027。int8 在 CPU 上約慢 2.5–5 倍。

### 10.5 記憶體拆解（`phys_footprint`，`proc_pid_rusage` 與 `/usr/bin/time -l` 結果一致）

每個 probe 是獨立的行程：載入模型 → 記錄 → 解碼一段由公開音檔串接的音訊 → 記錄。4 threads。

| 狀態 | arena 開（預設） | arena 關（`EnableCpuMemArena=0`、`EnableMemPattern=0`） |
|---|---|---|
| 載入後常駐（權重） | 1,089–1,099 MB | 1,090–1,098 MB |
| 載入期間暫時峰值 | 1,529–1,568 MB | 1,534–1,553 MB |
| 5 s 解碼後常駐 | 1,410 MB（比載入後 +317 MB） | 1,420 MB（+325 MB） |
| 8 s 解碼後常駐 | 1,515 MB（+422 MB） | 1,535 MB（+446 MB） |
| 5 s／8 s 的整體峰值 | 1,559／1,539 MB（仍是載入期間的峰值） | 1,534／1,553 MB |
| 60 s 解碼的峰值 | 2,997 MB（比載入峰值 +1,442 MB） | 2,458 MB（+912 MB） |
| 60 s 解碼後常駐 | 2,997 MB | 1,630 MB |

- 權重：常駐 1.09 GB，ONNX 檔案合計 0.98 GB。推論：ORT 把 initializer 讀進 heap，所以權重不是 file-backed page。
- 解碼（activation 與 KV cache）：5 s 增加約 0.32 GB，8 s 增加約 0.42 GB。arena 開著時，解碼用過的記憶體留在行程裡，不會還回去。
- 60 s：`context_len (798) exceeds max_total_len (512)`。sherpa 把音訊 token 從 780 截到 494（約 39.5 s），輸出只有 2 個字。這是 decoder ONNX 的固定上限（log 寫「model limit 512」）。
- 跑完整個資料集（350 句，每句長度不同）：峰值 1.90–2.13 GB。推論：arena 會保留最長那一句用到的大小。

### 10.6 不需下載的調整（`ascend_mixed` 前 100 句）

| 設定 | `MER_s2twp_filler` | `phys_footprint` 峰值 | 結束時常駐 | RTF |
|---|---|---|---|---|
| 1 thread | 14.29% | 1,975 MB | 1,974 MB | 0.296 |
| 2 threads | 14.29% | 1,977 MB | 1,976 MB | 0.170 |
| 4 threads | 14.29% | 1,980 MB | 1,979 MB | 0.121 |
| 4 threads，arena 關 | 14.29% | 1,861 MB | 1,570 MB | 0.135 |

- 四種設定的輸出完全相同（MER 都是 14.29%，對 SenseVoice ΔMER +2.60 pp，CI [−0.39, +5.68]，n=100）。
- 設定檔已確認套用：`DEBUG=1` 的 log 印出 `Provider config: EnableCpuMemArena=0` 與 `EnableMemPattern=0`。
- thread 數只影響速度，不影響記憶體。
- 分開載入或釋放 encoder 與 decoder：v2.0.3 做不到。`offline-qwen3-asr-model.cc:120-150` 在 constructor 裡一次建立 `conv_sess_`、`encoder_sess_`、`decoder_sess_` 三個 session，沒有個別釋放的 API。只能整個 recognizer 一起釋放。【文件：原始碼】

### 10.7 需要下載或改程式的縮減選項（全部是推論）

| 選項 | 預期節省 | 依據 | 代價 |
|---|---|---|---|
| 切段：每次送出的音訊 ≤ 8–10 s（VAD），並關掉 arena | 避免 60 s 的 +0.9～+1.4 GB；峰值約維持在 1.55 GB | 10.5 實測：8 s 只增加 0.42 GB | 改程式，不用下載 |
| 讓 decoder 的 embedding 與 `lm_head` 共用權重 | 約 −155 MB | OpenVoiceOS 匯出檔：`decoder_int8.onnx` 598.5 MB ＋ `embed_tokens_int8.onnx` 155.6 MB ≈ sherpa `decoder.int8.onnx` 755.9 MB。推論 sherpa 匯出時把 tied 權重存了兩份 | 要重新匯出 ONNX |
| decoder 改用 4-bit（ORT `MatMulNBits` 或 GGUF Q4_K_M） | decoder 從約 756 MB 降到約 400 MB，約 −0.35 GB | `handy-computer/Qwen3-ASR-0.6B-gguf`：Q4_K_M 589.6 MB，Q8_0 850.4 MB | 要下載或重新匯出，可能要換 runtime（llama.cpp）；準確度要重量 |
| 權重用 mmap（ORT format，或讓 initializer 直接使用模型 bytes） | 權重 file-backed 時可能不計入 `phys_footprint`，最多約 −1 GB | ORT 有相關 session option；本機沒有驗證 | 改程式；Z10 probe 顯示 SenseVoice 的 arena 調整無效，這條要另外驗證 |
| 先離線做 ORT 圖最佳化，再存成最佳化後的模型 | 降低載入期間的暫時峰值（目前比常駐多約 0.45 GB） | 10.5 實測：載入暫時峰值 1.53–1.57 GB，常駐 1.09 GB | 改程式 |
| 更小的 Qwen3-ASR | 無 | 官方只有 0.6B 與 1.7B 兩種大小（第 2 節） | — |
| 換成只有 encoder 的 CTC 模型 | 權重降到約 0.13–0.52 GB | sherpa 官方 release：`fire-red-asr2-ctc-zh_en-int8` 520,516,278 B，`x-asr-zipformer-transducer-zh-en-int8` 136,902,463 B（壓縮檔） | 要下載；混說準確度未知，要量 Tier 1 |

### 10.8 待決問題

1. 產品要用 int8 CPU（記憶體約 1.1–2.1 GB，較慢），還是 MLX 4-bit GPU（約 1.2 GB，較快、ASCEND 較準）？
2. 是否先做不用下載的「切段 ≤ 10 s ＋ arena 關」，再決定要不要下載 4-bit 或 CTC 候選？
3. 是否核准下載任何一個縮減候選（GGUF Q4_K_M，或 CTC int8）？

## 11. MLX 路線（2026-11-24，Owner 選定 MLX 4-bit；沒有新下載、沒有 build）

### 11.1 結論

1. Swift 實作已經有：`Blaizzy/mlx-audio-swift`（MIT，v0.2.1，2026-11-19）內建 `Qwen3ASRModel`，支援 iOS 17／macOS 14 與串流 API。不用自己移植。【文件】
2. 接入成本：它要求 `mlx-swift ≥ 0.33.0` 與 `swift-transformers ≥ 1.4.0`。Taipo 目前是 0.32.3 與 1.3.5，要先升版。它載入 `mlx-community/Qwen3-ASR-0.6B-4bit`（708 MB），本機快取的 moona3k 格式推估不能直接載入。【文件＋推論】
3. 切段 ≤ 10 s：60 s 串接音訊的 MER 不變（11.31% → 11.39%，Δ −0.08 pp，CI [−1.61, +1.68]，n=23）。`phys_footprint` 峰值從 1.49 GB 降到 1.20 GB。【實測】
4. 卸載：刪除模型並呼叫 `mx.clear_cache()` 後，MLX 的 active 與 cache 都歸零，但 `phys_footprint` 只降到 0.36–0.67 GB，回不到起點的 35 MB。16 次循環中，載入後常駐從 684 MB 漲到 778 MB。【實測】
5. 幻覺：強制中文時，10 s 數位靜音與低音量雜訊都會輸出 1 個中文字。產品必須在 ASR 前用 VAD 擋掉無語音片段。【實測】

### 11.2 Swift 實作調查（唯讀）

| 專案 | 授權 | 成熟度 | 載入的權重 | 平台 | 與 Taipo 的相依衝突 |
|---|---|---|---|---|---|
| `Blaizzy/mlx-audio-swift`（現也以 `Neywa-Labs/mlx-audio-swift` 名稱出現，星數與 release 相同） | MIT | ★822；release v0.2.1（2026-11-19）；Qwen3-ASR 最近一次修改 2026-11-14（每段偵測語言） | `mlx-community/Qwen3-ASR-0.6B-{bf16,8bit,6bit,4bit}`、1.7B 系列 | macOS 14、iOS 17 | `mlx-swift ≥ 0.33.0`（Taipo 0.32.3）、`swift-transformers ≥ 1.4.0`（Taipo 1.3.5） |
| `soniqo/speech-swift` | Apache-2.0 | ★1286；release v0.0.29（2026-10-25）；有 MLX 與 Core ML 兩種 Qwen3-ASR 路徑 | Hugging Face 上的 4-bit 權重（`Configuration.swift`） | macOS 15、iOS 18 | `mlx-swift-lm` 釘死在 3.31.4（Taipo 3.32.3）；相依很多（hummingbird、WhisperKit、xgrammar、二進位 xcframework） |
| `ontypehq/mlx-swift-asr` | MIT | ★9；沒有 release；最後 push 2026-02-14 | — | — | 不成熟，不建議 |
| `ml-explore/mlx-swift-examples` | MIT | 沒有 Qwen3-ASR | — | — | — |

- `mlx-audio-swift` 的 `Qwen3ASR.swift` 有 1,865 行，`Qwen3ASRConfig.swift` 有 17.7 KB。2026-10-19 拿掉了對 `MLXLMCommon`／`MLXLLM` 的相依。【文件】
- 權重格式：mlx-community 4-bit 的 `config.json` 有頂層 `quantization`（`bits 4`，`group_size 64`，`mode affine`）。moona3k 的 `config.json` 沒有這個鍵，另外放在 `quantization_config.json`（audio tower 8-bit）。推論：`mlx-audio-swift` 不能直接讀 moona3k 的檔案，需要轉檔或下載 mlx-community 版（708 MB）。【推論】
- iOS：`mlx-audio-swift` 的 `Package.swift` 宣告 `.iOS(.v17)`。實機記憶體與速度沒有驗證。【文件＋未驗證】
- 若要自己移植：`mlx-qwen3-asr 0.4.4`（Apache-2.0）的核心模組約 4,250 行 Python。
  - 音訊前端 `audio.py` 544 行
  - encoder 573 行
  - decoder、mrope、attention、cache 共 802 行
  - tokenizer 642 行
  - 生成、模型、設定、載入、切段共 1,690 行
  - 參考 Swift 實作約 2,300 行，所以自行移植的工作量約等於重寫一個 `mlx-audio-swift` 的 Qwen3-ASR 模組。【推論】

### 11.3 量測條件

- 模型與 runtime 同第 9 節：moona3k 4-bit、`mlx-qwen3-asr 0.4.4`、`mlx 0.32.4`（Metal），用 `python -I` 執行，`HF_HUB_OFFLINE=1`。語言強制為 `Chinese`，除非另外註明。
- 計分：`.build/arm64-apple-macosx/debug/taipo-asr`（sha256 前綴 `ec7d4d809b7f2133`），HEAD `59ae41e`。我沒有 build。
- 時間：2026-11-24 02:06:03Z–02:38:08Z。1 分鐘 load average 在 7.90–15.81 之間。30 次輪詢都沒有降到 6 以下，所以延遲數字只能當上限。
- 隱私：音訊、JSONL 與 log 都放在 scratchpad 的 `mlxroute/` 目錄。本文件不含轉錄文字，靜音測試也只記字數與字元類別。

### 11.4 切段 ≤ 10 s（60 s 串接音訊）

- 樣本：把 `ascend_mixed` 的 350 句依序串接，每組 ≥ 60 s，共 23 組（60.0–68.5 s）。參考文字是同組各句的參考文字以空格串接。這是新組成的資料，沒有 manifest（`unmanifested`）。
- 比較：
  - 「預設」：直接送整段，`mlx-qwen3-asr` 內建在低能量處切成 ≤ 30 s。
  - 「≤ 10 s」：先用同一個 `split_audio_into_chunks(max_chunk_sec=10)` 切段，平均每組 10.1 段，再把各段文字以空格串接。

| 方式 | `MER_s2twp_filler`（n=23） | ΔMER vs 預設（95% CI） | Imp／Tied／Reg | `phys_footprint` 峰值 | MLX peak | 每組平均耗時 |
|---|---|---|---|---|---|---|
| 預設（≤ 30 s） | 11.31% [8.68, 14.15] | — | — | 1,486.2 MB | 998.9 MB | 2.51 s |
| ≤ 10 s | 11.39% [9.14, 13.57] | −0.08 pp [−1.61, +1.68] | 7／3／13 | **1,197.3 MB** | 829.8 MB | 2.05 s |

- 錯誤分類（預設 → ≤ 10 s）：漏字 149 → 120，插入 110 → 125，英文詞 179 → 182。切點會多出少量插入錯誤。
- 推論：串接後的 MER（約 11.3%）低於逐句的 12.58%，因為長音訊提供較多上下文。兩者的單位不同，不能直接相比。

### 11.5 冷啟動與第一個結果（上限值）

測試音檔是 `ascmix_0011`（4.86 s）。每次都是新的行程，連跑 3 次。

| 次數 | import | 模型載入 | 第一次解碼 | 第二次解碼 | 載入＋第一次結果 | `phys_footprint` 峰值 |
|---|---|---|---|---|---|---|
| 1 | 0.17 s | 0.48 s | 0.35 s | 0.20 s | 0.83 s | 1,119.7 MB |
| 2 | 0.08 s | 0.23 s | 0.24 s | 0.20 s | 0.46 s | 1,118.0 MB |
| 3 | 0.09 s | 0.23 s | 0.30 s | 0.22 s | 0.53 s | 1,118.8 MB |

- 限制：load 在 15.0–15.8 之間，所以是上限值。模型檔已在 page cache 裡，所以不是真正的冷啟動。沒有 sudo 無法清掉 page cache。第一次解碼比第二次多約 0.05–0.15 s，推論是 Metal kernel 編譯。

### 11.6 卸載（16 次「載入 → 解碼 → 卸載」循環，同一個行程）

卸載的做法是 `del session`，接著 `gc.collect()`，再 `mx.clear_cache()`。

| 項目 | 結果 |
|---|---|
| 起點 `phys_footprint` | 34.6 MB |
| 每次載入後 | 683.8 MB（第 1 次）→ 777.9 MB（第 16 次），每次約多 6 MB |
| 每次解碼後 | 934.6–1,147.9 MB |
| 每次卸載後 | 364.6–668.8 MB（不穩定，沒有回到起點） |
| 卸載後 MLX `get_active_memory` | 14,748 B（每次相同） |
| 卸載後 MLX `get_cache_memory` | 0 B |
| 整體峰值 | 1,199.4 MB |

- MLX 自己的記憶體確實歸零了，但行程的 `phys_footprint` 保留約 0.36–0.67 GB。推論：Metal 驅動或 malloc 保留了已釋放的頁面，沒有還給系統。
- 這和 Z10 probe 對 SenseVoice 的發現一樣：在行程內卸載省不到多少記憶體。要真正釋放，需要把 ASR 放在獨立的 helper 行程，並結束那個行程（例如 Spec 033 的 helper 架構）。【推論】

### 11.7 幻覺（合成訊號，沒有真人語音）

| 輸入（10 s） | auto 模式 | 強制中文 |
|---|---|---|
| 數位靜音（全 0） | 4 個字元，1 個英文詞，偵測為 English | 2 個字元，1 個中文字 |
| 白雜訊 −60 dBFS | 空輸出 | 2 個字元，1 個中文字 |
| 白雜訊 −40 dBFS | 空輸出 | 2 個字元，1 個中文字 |

- 強制中文時，沒有語音的輸入一定會產生 1 個中文字。auto 模式在靜音時也會產生 1 個英文詞。
- 對策：在 ASR 前用 VAD 擋掉沒有語音的片段；或在輸出端丟棄沒有語音段時的結果。【推論】

### 11.8 英文大小寫與中文字形

統計對象是第 9 節的逐句結果。判斷字形的方法：中文字若在 OpenCC `STCharacters.tsv` 裡對應到不同的字，就算「只出現在簡體」。

| 資料集／引擎 | 英文全小寫 | 首字大寫 | 全大寫 | 其他混合 | 「只出現在簡體」的中文字比例 |
|---|---|---|---|---|---|
| `ascend_mixed` Qwen3 MLX 強制中文 | 496 | 197 | 72 | 9 | 28.2% |
| `ascend_mixed` SenseVoice | 0 | 0 | 780 | 0 | 28.0% |
| `ascend_test` Qwen3 MLX 強制中文 | 359 | 73 | 41 | 3 | 30.2% |
| `ascend_test` SenseVoice | 0 | 0 | 481 | 0 | 30.5% |
| `common_voice_zh_tw` Qwen3 MLX 強制中文 | — | — | — | — | **3.7%** |
| `common_voice_zh_tw` SenseVoice | — | — | — | — | 31.2% |

- 英文：Qwen3-ASR 已經輸出大小寫混合的英文，以小寫為主，專有名詞與縮寫會大寫。SenseVoice 一律全大寫。推論：Z14 的「全部轉小寫」規則對 Qwen3 不需要，而且會毀掉縮寫（例如 API），應改成只處理 SenseVoice。
- 中文：Qwen3-ASR 的字形跟著口音走。台灣口音（`common_voice_zh_tw`）多數直接輸出繁體，ASCEND（多為香港與中國口音）輸出簡體。SenseVoice 一律輸出簡體。
- 推論：OpenCC `s2twp` 仍然需要，因為 ASCEND 類輸入仍是簡體。但要確認 `s2twp` 套在已經是繁體的文字上不會誤改。這次沒有驗證。

### 11.9 待決問題

1. 是否核准下載 `mlx-community/Qwen3-ASR-0.6B-4bit`（708 MB），以便直接用 `mlx-audio-swift` 載入？另一條路是把 moona3k 檔案轉成 mlx-community 格式（要寫轉檔程式）。
2. 是否接受把 `mlx-swift` 從 0.32.3 升到 ≥ 0.33.0、`swift-transformers` 從 1.3.5 升到 ≥ 1.4.0？這也會影響現有的 `MLXLLM` 決策模型。
3. 要不要把 Qwen3-ASR 放在獨立的 helper 行程（結束行程才能真正釋放約 0.4–0.7 GB）？
4. 要不要把 VAD 擋門列為必要條件，以解決靜音幻覺？
