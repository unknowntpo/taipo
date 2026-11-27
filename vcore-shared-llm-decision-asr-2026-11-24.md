# 決策模型與 Qwen3-ASR 共用一個 LLM：可行性研究（2026-11-24）

## 結論（先讀這裡）

1. **可以共用，方向是「用 ASR 的 decoder 取代 Qwen3-0.6B 做決策」，不是反過來。**
   - Qwen3-ASR-0.6B 的 decoder 與 Qwen3-0.6B 形狀相同：310 個張量的形狀全部一致，`load_weights(strict=True)` 通過（28 層、hidden 1024、vocab 151,936、同一份 vocab/merges）。不同處只有 RoPE 設定（MRoPE）與 `max_position_embeddings`（65,536 對 38,912）。
   - 權重是同一血統，但經過大幅重新訓練。量化投影矩陣的 cosine 中位數 0.919，相對 L2 中位數 0.558。只靠 4-bit 量化雜訊，相對 L2 約 0.08（推算）。所以兩份權重不能互換。
   - ASR decoder 只用文字跑 Spec 004 的評分（同一 prompt、λ=2），正確率**不比** Qwen3-0.6B 差：全語料 87.9% 對 86.3%，差 +1.59 pp，配對 bootstrap 95% CI [+0.20, +3.05] pp（實測）。
   - 延遲相同：Python MLX 每次決定 p50 約 110 ms、p95 約 121 ms（三輪實測）。
2. **共用只降低「語音期間」的峰值，不降低閒置記憶體。**
   - 省下的上限約 0.32 GB（一份 decoder 權重，MLX active 317–341 MB，實測）。不會更多，因為 audio encoder 373 MB（bf16，未量化）與推論暫存仍然需要。
   - 語音峰值：約 1.63 GB → 約 1.30 GB（推算，§4 方案 B）。
   - 閒置：約 0.43 GB → 約 0.55–0.58 GB（推算，方案 B 的 helper 必須常駐）。閒置反而可能上升。
   - 低記憶體是核心賣點，所以這個取捨要由 Owner 決定。
3. **LoRA「一個 base 兩個 adapter」不可行（不訓練的前提下）。** ASR decoder 與 Qwen3-0.6B 的權重差不是低秩：rank 16 只解釋 5–20% 的能量，rank 256 也只有 47–70%（實測 SVD）。要走 LoRA 必須自己訓練 ASR 或決策 adapter。
4. **最大的阻礙是程序拓撲，不是模型。**
   - 若共用的 decoder 放在 helper 子程序：Spec 034 QW21 要求閒置後子程序結束，QW23 冷啟動 p50 ≤ 800 ms。Spec 004 D13 要求一次決定 p95 ≤ 300 ms。兩者衝突：要嘛 helper 常駐（違反 QW21），要嘛決策常常超時。
   - 若放在輸入法程序：Spec 034 S2 已否決，因為同程序卸載後殘留 0.36–0.67 GB。
   - iOS 鍵盤擴充沒有子程序，記憶體上限約 50–70 MB（社群實測，未查證）。兩個模型都放不進去。
5. **下一步建議（Owner 決定）**：先做 OD「helper 常駐 + 同時服務決策與語音」的記憶體與延遲實測（Swift，安裝後），再決定是否修改 Spec 034 QW21。詳見 §6。

## 1. 量測條件

| 項目 | 值 |
| --- | --- |
| 機器 | MacBookPro18,3（Apple M1 Pro），32 GiB（`sysctl`） |
| commit | `b847930`（branch `exp/voice-core-exp0`），`Sources/` 與 `Tests/` 無未提交變更 |
| 時間 | 2026-11-24 13:40–14:10（CST） |
| load average | 量測期間 4.4–32（見各節；其他 session 同時在跑） |
| Python | `uv` 環境，`mlx 0.32.4`、`mlx-metal 0.32.4`、`mlx-lm 0.32.2`、`numpy 2.5.5`、`transformers 5.24.0`、`tokenizers 0.23.3` |
| 腳本與中間檔 | session scratchpad（不進 git），下稱 `$SCRATCH/shared-llm/`。sha256 前 16 碼見 §8 |

模型（都已在本機，未下載新模型）：

| 名稱 | 路徑 | 大小 | 授權 |
| --- | --- | --- | --- |
| `Qwen/Qwen3-0.6B-MLX-4bit`（commit `173234aa…`，Spec 004） | `$HOME/Library/Application Support/Taipo/models/Qwen3-0.6B-MLX-4bit` | 316.8 MB safetensors | Apache-2.0 |
| `mlx-community/Qwen3-ASR-0.6B-4bit`（mlx-audio 0.3.1 轉換） | `$HOME/Library/Application Support/Taipo/models/mlx-community-Qwen3-ASR-0.6B-4bit` | 708.2 MB safetensors | Apache-2.0 |

下載：只有 `uv add mlx mlx-lm numpy`，連同相依共 41 個 PyPI 套件，`.venv` 377 MB。主要授權：mlx／mlx-lm MIT，numpy BSD-3-Clause，transformers／tokenizers／huggingface-hub Apache-2.0。沒有超過 10 GB 的下載。

## 2. 問題 1：架構與權重

### 2.1 config 對照（讀檔，實測）

| 欄位 | Qwen3-0.6B-MLX-4bit | Qwen3-ASR `thinker_config.text_config` |
| --- | --- | --- |
| model_type | qwen3 | qwen3 |
| 層數 / hidden / intermediate | 28 / 1024 / 3072 | 28 / 1024 / 3072 |
| heads / kv heads / head_dim | 16 / 8 / 128 | 16 / 8 / 128 |
| vocab_size | 151,936 | 151,936 |
| rope_theta | 1,000,000 | 1,000,000 |
| rope_scaling | 無（1-D RoPE） | MRoPE interleaved，section [24, 20, 20] |
| max_position_embeddings | 38,912 | 65,536 |
| tie_word_embeddings | true | true |
| 量化 | 4-bit，group 128 | 4-bit，group 64；audio tower 未量化 |
| tokenizer | `vocab.json`、`merges.txt` | 兩檔 sha256 相同（`ca10d7e9…`、`8831e4f1…`）；另加 audio、`<asr_text>` 等特殊 token（id 151669–151704） |

- MRoPE：純文字輸入時 t/h/w 三個位置相同，每個頻率都用同一個位置，所以等於 1-D RoPE（推論，依公式）。本研究用 `mlx_lm` 的 `qwen3.Model` 載入 ASR decoder，`rope_scaling=None`，`load_weights(strict=True)` 通過（實測）。
- ASR 權重檔組成（實測，MLX `nbytes`）：decoder 層＋norm 247.9 MB，embedding 87.5 MB，audio tower 372.8 MB。Qwen3-0.6B：234.1 MB ＋ 82.7 MB。
- 來源：Qwen3-ASR 技術報告說 0.6B 版由 Qwen3-0.6B、projector 與 180M 參數的 AuT encoder 組成，訓練分 AuT 預訓練、Omni 預訓練、ASR 後訓練三階段（[arXiv 2601.21337](https://arxiv.org/abs/2601.21337)）。報告未在我讀到的摘要中寫「由 Qwen3-0.6B 權重初始化」，所以「同一血統」是由下面的 cosine 推得。

### 2.2 權重相似度（`wsim.py`，實測）

方法：對每個對應張量（310 個），兩邊各自用自己的 group size 反量化成 float32，計算 cosine 與相對 L2 = ‖B−A‖/‖A‖。分塊計算，一次只處理一個張量。

| 張量組 | 數量 | cosine 最小 / 中位數 | 相對 L2 中位數 / 最大 |
| --- | --- | --- | --- |
| RMSNorm 權重（未量化，無量化雜訊） | 113 | 0.713 / 0.9994 | 0.107 / 1.905 |
| 量化投影矩陣（q/k/v/o、gate/up/down） | 196 | 0.731 / 0.919 | 0.558 / 2.591 |
| embedding（與 lm_head 共用） | 1 | 0.913 | 0.409 |

- Norm 的範數比 ‖B‖/‖A‖：最小 0.496、中位數 1.009、最大 2.872。部分層的尺度被大幅改過。例：`layers.2.mlp.down_proj` 範數比 3.23，相對 L2 2.59。
- 量化雜訊基準（推算）：把 ASR 反量化後的權重重新量化，相對誤差 group 64 為 0.034–0.035，group 128 為 0.072–0.080。兩者合併約 0.08。實測差距 0.56 遠大於此，所以差異來自訓練，不是量化。
- 各層平均相對 L2：0.33–0.72，沒有「只改後幾層」的模式。
- 條件：load avg 15.7–25.2；每次執行約 2.6–4.2 s；共 3 次。前兩次 MLX peak 4.84 GB，**超過本任務的約 3 GB 上限**（embedding 一次算完造成）。第三次改成分塊後 peak 2.17 GB，表內數字取第三次（與前兩次一致）。

## 3. 問題 2：ASR decoder 能否只用文字做決策

### 3.1 方法

- 語料：`Tests/TaipoDecisionTests/Cases/eval-corpus.tsv`（公開，1,508 列，sha256 `9cd1fdd7…`）。類別 mixed 10、zh-en 96、zh-typo 1,402。
- 候選：不能跑 `swift build`，所以用現成的 `.build/debug/taipo explain`（sha256 `2acb267a…`，2026-11-24 12:55 建置；之後 `Sources/TaipoCore` 沒有新 commit）。user dictionary 指向 scratchpad 內不存在的檔案，從未讀 `user.json`。每列的 `input:` 與語料按鍵比對，0 列不符。
- 規則照搬 `Sources/taipo-bench/main.swift` 的 `decision` 模式與 `Sources/TaipoDecision/ClefMini.swift`：
  - prefix「以下是使用者正在輸入的一段文字：\n」，context 為空。
  - LM 分數 = 候選 token 的 log 機率**總和**（程式用總和；Spec 004 Behavior 2 寫「平均」，兩者不一致，本研究照程式）。
  - 總分 = −編輯懲罰 + λ × LM 分數；literal 候選為 −∞；平手取引擎順序；最多 5 個候選。
  - `DecisionPolicy.isAmbiguous`：前兩名都不是 literal，且語言不同或分數差 < 6.0。不歧義時用引擎第一名。
  - MLX cache 上限 32 MB（Spec 004 D17）。
- 三個變體：
  - `qwen3`：Qwen3-0.6B-MLX-4bit。
  - `asr`：ASR decoder，同一 prompt，Qwen3 tokenizer（vocab 相同）。
  - `asr-tmpl`（探索用）：ASR 的 chat 前綴，用 token id 組成（`<|audio_start|><|audio_end|>` 之間 0 個音訊 frame，結尾 `language Chinese<asr_text>`）。0 個音訊 frame 不在訓練分布內。

### 3.2 正確性閘門（與 Swift 結果對照）

| 類別 | 本研究引擎第一名 | `evidence/eval.txt`（2026-10-19） | 本研究 ambiguous | eval.txt ambiguous |
| --- | --- | --- | --- | --- |
| mixed | 100.0% | 100.0% | 1 | 1 |
| zh-en | 87.5% | 87.5% | 11 | 11 |
| zh-typo | 66.8% | 66.8% | 1,045 | 794 |

- 引擎正確率三類都相同。
- ambiguous 總數：本研究 1,057 次決定。Spec 004 D17 表與 `ClefMini.swift` 註解記錄 2026-11-06 的 Swift `taipo-bench decision` 為 1,058 次。兩者差 1（可能是 §3.2 末段的 6.0 邊界列）。`eval.txt`（806 次）是 2026-10-19 的舊結果，之後 `Sources/TaipoCore` 有 4 個 commit（例如 `2c1c83d` 加入 SCOWL 拼字變體），所以 zh-typo ambiguous 與 zh-en in-top5 不同（推論）。
- Python `qwen3` 在 λ=2 的 zh-typo 是 86.2%，與 Spec 004 2026-11-12 的 Swift 量測 86.2% 相同。這是本研究移植正確的主要證據。
- 想用現成 `.build/debug/taipo-bench decision` 再對一次，但它找不到 MLX metallib 而中止（exit 255）。所以沒有同一份候選上的 Swift 對照。
- `explain` 只印到小數兩位。有 8 列的前兩名分數差落在 6.0 ± 0.01，判斷歧義可能有誤。影響上限 8/1,508 = 0.53 pp，且兩個模型受到相同影響。

### 3.3 正確率（`score.py` + `analyze.py`，實測，結果三輪完全相同，|Δ LM 分數| 最大 0.0）

| 變體 | 類別 | λ=0.25 | λ=0.5 | λ=1 | **λ=2（主要）** | λ=4 |
| --- | --- | --- | --- | --- | --- | --- |
| 只用引擎 | 全部 | — | — | — | 68.4%（1,031/1,508，實測） | — |
| qwen3 | zh-typo | 64.3% | 75.0% | 86.5% | **86.2%** | 82.1% |
| qwen3 | 全部 | 66.0% | 75.9% | 86.7% | **86.3%** | 82.6% |
| asr | zh-typo | 64.9% | 72.0% | 87.4% | **87.9%** | 84.7% |
| asr | 全部 | 66.6% | 73.1% | 87.5% | **87.9%** | 85.0% |
| asr-tmpl | 全部 | 63.4% | 70.1% | 80.5% | 78.0% | 74.3% |

mixed 與 zh-en 兩類，`qwen3` 與 `asr` 在每個 λ 都是 100.0% 與 87.5%。

配對 bootstrap（10,000 次，seed 2026，λ=2）：

| 比較 | 子集 | n | 差 | 95% CI | 不一致列（前者對／後者對） |
| --- | --- | --- | --- | --- | --- |
| asr − qwen3 | 全部 | 1,508 | +1.59 pp | [+0.20, +3.05] | 71 / 47 |
| asr − qwen3 | 只算 ambiguous | 1,057 | +2.27 pp | [+0.28, +4.26] | 71 / 47 |
| asr − qwen3 | zh-typo | 1,402 | +1.71 pp | [+0.21, +3.21] | 71 / 47 |
| asr-tmpl − qwen3 | 全部 | 1,508 | −8.36 pp | [−10.34, −6.43] | 50 / 176 |
| qwen3 − 只用引擎 | 全部 | 1,508 | +17.97 pp | [+15.52, +20.42] | — |
| asr − 只用引擎 | 全部 | 1,508 | +19.56 pp | [+17.18, +21.88] | — |

解讀：
- λ=2 是為 Qwen3 在同一語料上調出的值（`ClefMini.defaultLambda`），沒有為 ASR 重調。所以 ASR 的優勢不是 in-sample 調參的結果。
- 差距小（118 列不一致中淨多 24 列），CI 下限接近 0。能下的結論是「ASR decoder 不比 Qwen3 差」，不是「明顯更好」。
- 語料 1,508 列只有 1,424 個不同的標準答案。重複的答案讓列與列不完全獨立，所以 CI 下限 +0.20 pp 可能偏樂觀。
- `asr-tmpl` 明顯變差。ASR 的 chat 前綴在沒有音訊時不適合當文字 LM 用。共用時應該用一般文字 prompt。

### 3.4 延遲與記憶體（Python MLX，實測）

每次決定 = 對最多 5 個候選各跑一次 prefill（`cacheMode .none`），計時含 `mx.eval`。先暖機 2 次不計。n = 1,057 次決定／輪。

| 輪 | 變體 | load avg（前 → 後，1 分鐘） | p50 | p95 | 平均 | MLX peak | MLX active |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | qwen3 | 5.99 → 5.14 | 109.1 ms | 120.1 ms | 107.6 ms | 447.4 MB | 319.1 MB |
| 1 | asr | 5.14 → 4.37 | 109.8 ms | 121.2 ms | 108.4 ms | 482.3 MB | 341.0 MB |
| 1 | asr-tmpl | 4.37 → 7.34 | 116.9 ms | 121.0 ms | 113.7 ms | 614.4 MB | 361.7 MB |
| 2 | asr | 12.07 → 5.13 | 109.9 ms | 122.7 ms | 108.9 ms | 482.2 MB | 335.4 MB |
| 2 | qwen3 | 5.13 → 5.45 | 109.3 ms | 119.9 ms | 107.9 ms | 447.4 MB | 316.8 MB |
| 3 | asr | 5.45 → 5.67 | 109.8 ms | 121.1 ms | 108.3 ms | 482.2 MB | 341.0 MB |
| 3 | qwen3 | 5.67 → 4.72 | 109.1 ms | 120.8 ms | 107.8 ms | 447.4 MB | 317.9 MB |

- MLX peak 在載入模型後重設，所以包含常駐權重與推論暫存，不含載入時的尖峰。
- 這是 Python MLX，不是 Swift。Swift 參考值：Spec 004 D13 p50 135 ms、p95 222 ms（2026-10-19）；2026-11-12 32 MB cache 時 p50 147 ms、p95 217 ms（load avg 96–163）。兩者都在 D13 的 300 ms 內。
- `/usr/bin/time -l` 對 MLX 程序回報的 `peak memory footprint` 只有約 10 MB，不可信，未採用。

## 4. 問題 3：其他共用方式與記憶體估計

基準（今日）：
- 輸入法程序載入 Qwen3-0.6B 時 `phys_footprint` 405–460 MB（主 session 今天實測，未在本研究重測）。
- 語音 helper 子程序峰值約 1.20 GB（Spec 034 Evidence 5，Python 單一程序 1,164–1,197 MB）。
- 語音期間合計約 1.6–1.66 GB；閒置約 0.43 GB（推算）。

| 方案 | 做法 | 閒置 | 語音峰值 | 與今日相比 | 可行性 |
| --- | --- | --- | --- | --- | --- |
| A. 今日 | 輸入法 Qwen3 ＋ helper 完整 ASR | ~0.43 GB | ~1.63 GB | — | 已在做 |
| B. ASR decoder 做決策，helper 常駐並服務兩者 | 輸入法不載 LLM；helper 常駐 decoder，語音時再載 audio tower | ~0.10 GB（輸入法基準，Spec 034 假設值，未量測）＋ ~0.45–0.48 GB（helper，參考 §3.4 MLX peak）≈ 0.55–0.58 GB | ~0.10 ＋ ~1.20 ≈ 1.30 GB | 閒置 +0.12–0.15 GB；峰值 −0.33 GB | 違反 Spec 034 QW21（閒置結束）；需要改 spec |
| C. ASR decoder 做決策，放在輸入法程序內，audio tower 也在程序內 | 單一程序 | ~0.45 GB | ~1.2–1.3 GB | 峰值約 −0.35 GB | Spec 034 S2 已否決：同程序卸載殘留 0.36–0.67 GB，閒置會升到約 0.8–1.1 GB |
| D. 一個 base ＋ 兩個 LoRA adapter | Qwen3-0.6B base，ASR 與決策各一個 adapter | 若可行：~0.45 GB ＋ adapter 數 MB | ~1.2 GB | 同 B | 不訓練就不可行：權重差不是低秩（§4.1）。要自己訓練 ASR adapter |
| E. 決策模型重評 ASR n-best | ASR 出 n-best，LM 打分 | 同 A | 同 A 或更高 | 不省記憶體 | 是準確率工具，不是共用手段（§4.2） |
| F. 只共用 tokenizer 與 user dictionary | vocab/merges 已相同 | 同 A | 同 A | 省 tokenizer 約 10–15 MB（推算） | 容易，但效益很小 |

### 4.1 為什麼 LoRA 不行（`lowrank.py`，實測）

ΔW = ASR decoder − Qwen3-0.6B（都反量化）。表中是前 r 個奇異值平方占 ‖ΔW‖² 的比例。load avg 5.48；1 次；3.1 s。

| 張量 | r=8 | r=16 | r=64 | r=256 |
| --- | --- | --- | --- | --- |
| layers.0 q_proj | 0.159 | 0.201 | 0.336 | 0.638 |
| layers.0 down_proj | 0.031 | 0.051 | 0.156 | 0.473 |
| layers.14 q_proj | 0.070 | 0.114 | 0.298 | 0.670 |
| layers.14 down_proj | 0.030 | 0.053 | 0.170 | 0.502 |
| layers.27 v_proj | 0.034 | 0.064 | 0.224 | 0.643 |
| layers.27 down_proj | 0.045 | 0.067 | 0.180 | 0.507 |

量化雜訊約占 ‖ΔW‖² 的 2%（推算：0.08² / 0.56²），不足以解釋這麼高的秩。所以不能把 ASR 壓成 Qwen3 上的小 adapter。

工具面（讀原始碼，實測存在）：本 repo 鎖定的 `mlx-swift-lm`（revision `3b339ad6…`）已有 `LoRAContainer.load(into:)`、`fuse(with:)`、`unload(from:)`，以及 `LoRALayer.loraEnabled` 與 `setLoRAEnabled(_:)`，可以不卸載就開關**一個**已載入的 adapter。兩個 adapter 共用一個 base 時，每次切換要 `unload` 再 `load`；我沒有找到 mlx-swift-lm 同時掛多個 adapter 並切換的文件或範例。若將來要在 ASR decoder 上加「決策 adapter」，技術上可行，但 §3.3 顯示目前不需要。

### 4.2 n-best 重評與使用者詞彙（讀 spec 與設定檔）

- Spec 032（`docs/specs/032-sensevoice-ctc-biasing/spec.md`）的做法是在 SenseVoice CTC 解碼時，用使用者字典做淺層融合（shallow fusion）加權。它把「辨識後只看文字替換」列為 Non-goal，理由是沒有聲學證據、誤改風險高。Stage A 報告（`vcore-spec032-stageA-report-2026-11-24.md`）在 `ascend_mixed` 量到 ΔMER +0.33～+0.39 pp。
- Qwen3-ASR 的 `generation_config.json` 是 greedy（`do_sample: false`）。要 n-best 必須做 beam search 或多次解碼，decoder 推論次數變成數倍（推論）。
- 共用 decoder 時，n-best 重評不需要第二個模型：ASR decoder 本身就是 LM。但 ASR 解碼的分數已經含有同一個 LM 的先驗，再用同一個模型只看文字重評，增加的資訊有限（推論）。
- 使用者詞彙的自然共用路徑是 Qwen3-ASR chat template 的 system text：template 把 system 內容放在音訊前面，作為辨識的上下文。決策端的 prompt 也可以放同一份使用者詞彙。兩邊都只是 prompt 文字，不增加模型記憶體。效果未量測。

## 5. 問題 4：程序拓撲

### 5.1 macOS

- Spec 004 預算：一次決定 p95 ≤ 300 ms（D13，背景執行）；按鍵處理 p95 ≤ 16 ms（D15）；停頓 150 ms 後才觸發。決策是非同步，不擋按鍵，所以跨程序呼叫不影響 D15（推論）。
- 跨程序成本：每次決定送最多 5 段短文字、回 5 個浮點數。本機 pipe／XPC 來回推估 < 1 ms（推論，未量測），相對 110–220 ms 的推論可忽略。
- 衝突（讀 spec）：
  - Spec 034 QW21：閒置後子程序必須結束。
  - Spec 034 QW23：冷啟動到 `ready` p50 ≤ 800 ms、p95 ≤ 1,200 ms。
  - Spec 004 D13：一次決定 p95 ≤ 300 ms。
  - 所以共用 decoder 放在 helper 時，只有兩條路：(1) helper 常駐（改 QW21）；(2) helper 不在時，決策退回「保留引擎順序」，或輸入法自己再載一份模型（失去共用意義）。
- 單一程序（方案 C）的問題是 MLX 卸載不歸還記憶體（Spec 034 Evidence 7、Spec 033 Evidence 1）。除非 audio tower 永不卸載，否則閒置記憶體會變高。

### 5.2 iOS

- 鍵盤擴充不能啟動子程序，記憶體上限約 50–70 MB（Spec 034 引用的社群實測，未查證）。
- 0.6B 4-bit decoder 光權重就約 0.32 GB，放不進鍵盤擴充（推論）。
- 共用只可能發生在主 App 內（例如主 App 做語音，鍵盤經 App Group 拿結果）。鍵盤即時決策仍需另一個極小模型或不用 LLM（見 `vcore-no-llm-on-device-plan-2026-11-24.md`）。

## 6. 建議的下一步（需要 Owner 決定）

1. 決定是否接受「helper 常駐」。若接受，修改 Spec 034 QW21 並新增一個共用 decoder 的 spec。
2. 若接受，先做 Swift 實測（不是 Python）：
   - helper 常駐 ASR decoder、閒置時 `phys_footprint`。
   - 經 IPC 的決策延遲 p50/p95，對照 D13。
   - 語音期間兩個程序合計峰值，對照 OD8 的 1,300 MB。
3. 在 Swift `taipo-bench decision` 加一個選項，讓 `ClefMini` 載入 ASR decoder（`mlx-swift-lm` 的 Qwen3 模型，group 64），重跑 §3.3。本研究的 Python 結果只能當方向證據。

## 7. 未解問題

- ambiguous 數 1,057 對 Swift 1,058 差 1 的原因未驗證。
- Swift 端用 ASR decoder 做決策的正確率與延遲尚未量測（metallib 缺失，且本任務不能建置）。
- 輸入法程序不載模型時的基準（Spec 034 假設 100 MB）尚未量測。
- `mlx-audio-swift` 的 `Qwen3ASRModel` 能否把 decoder 暴露出來供文字打分，未讀原始碼。

## 8. 證據檔（scratchpad，不進 git）

sha256 前 16 碼：

| 檔案 | sha256 | 用途 |
| --- | --- | --- |
| `scripts/wsim.py` | `6facd7b9436fa838` | 權重 cosine／相對 L2 |
| `scripts/parse.py` | `07eb42bbafc2ef58` | 解析 `taipo explain` 輸出 |
| `scripts/score.py` | `60024a0d6ac9d969` | 三個變體的 LM 打分與延遲 |
| `scripts/analyze.py` | `3435410f98c67183` | 正確率與配對 bootstrap |
| `scripts/lowrank.py` | `7432a14e97268fd1` | ΔW 的 SVD 能量比例 |
| `cands.jsonl` | `7ecfa455f7de7f54` | 1,508 列候選（從 `taipo explain` 產生） |
| `taipo` debug binary 副本 | `2acb267a8924720a` | 產生候選 |
