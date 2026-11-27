# 兩段式路由模擬（未來 Spec 034 的前置實驗）

## 2026-11-24 第 1 輪

### 結論

- 選出的規則是「最低 token 後驗機率低就送 Qwen」。`tok_post_min` 是每個輸出 token 的最大 softmax 機率中的最小值。
- 這個規則有效，三個報告集都明顯優於隨機路由。
- 下面兩項是「規則・排序」版：整批排序後送出剛好 f% 句子。部署時做不到，只代表上限曲線。
- 送出 20% 句子時，增益保留率是：`ascend_mixed` 44%，`common_voice_zh_tw` 105%，`ascend_test_report` 89%（mlx4）。
- 送出 50% 句子時，增益保留率是：`ascend_mixed` 85%，`common_voice_zh_tw` 140%，`ascend_test_report` 111%（mlx4）。
- 超過 100% 的點不代表路由輸出勝過 all-Qwen。這些點的 Δ vs all-Qwen 95% CI 全部跨 0，兩者分不出差異。
- `common_voice_zh_tw`（mlx4）與 `ascend_test_report`（int8）的 all-Qwen 增益本身 CI 跨 0，增益保留率的分母不可靠。
- 用 tune 子集固定門檻時，實際路由比例會漂移。`common_voice_zh_tw` 名目 20% 只送出 7%；`ascend_mixed` 名目 20% 送出 32%。
- 規則和 oracle 差距很大。oracle 是逐句選較好的系統。路由 50% 時，oracle 的 MER 比規則低 2.3–3.1 pp。所以信心特徵只抓到一部分可改善的句子。
- 下一步建議：Spec 034 用「目標路由比例」做校準，不用固定門檻。這要在更大、與部署分布相近的 tuning 集上做。

### 名詞

- MER：混合錯誤率。中文按字計，英文按詞計。本文的 MER 一律指 `MER_s2twp_filler`：假設文字先經 OpenCC s2twp 轉換，再過 FillerFilter，參考文字不轉換。
- SenseVoice：SenseVoice-Small int8 ONNX，greedy-frame4 解碼，與 Spec 032 Stage A round 2 相同（kaldi-native-fbank 前端）。
- Qwen：Qwen3-ASR-0.6B，強制中文。主要用 MLX 4-bit（`qwen3-asr-0.6b-mlx4-zh`），另附 int8（`qwen3-asr-0.6b-int8-zh`）。
- 路由比例：送去 Qwen 的句子占該集句數的百分比。
- 增益保留率：(MER_SenseVoice − MER_合併) / (MER_SenseVoice − MER_all-Qwen)。超過 100% 代表合併輸出比 all-Qwen 還好。
- 「Qwen 較好」：該句 Qwen 錯誤數嚴格小於 SenseVoice 錯誤數。

### 數據來源與量測條件

- 機器：MacBookPro18,3，macOS 26.3.0。
- 工具：`.build/release/taipo-asr score --tier public_tier1 --compare`，二進位 SHA-256 前 16 碼 `23fe80cf49bce7b9`。paired bootstrap 10,000 次，seed 2026。
- 計分時 HEAD：`b759b78`，`git_dirty=true`（本輪新腳本尚未提交）。
- 特徵計算：2026-11-24 約 10:05–10:10 CST（估計值：該指令沒有記錄時間，由前後的 `date` 與 `uptime` 推得）。開始前 load average 10.84 / 9.79 / 10.13。
- 路由模擬與計分：2026-11-24 10:11:17–10:12:29 CST（72 s），開始時 load average 11.61 / 10.23 / 10.28。
- 輪數：特徵 1 輪；模擬 1 輪。另有 1 次失敗執行：腳本變數覆寫 bug，assert 擋下，未產生數字。
- 量測或推論：表內 MER、Δ、CI、AUROC 都是量測值。增益保留率是量測值的算術結果。「為何如此」的解釋都是推論，會標明。
- 語料：只有 Tier 1 公開語料。本文沒有任何轉寫文字。

### 方法

1. 特徵只用 SenseVoice 解碼當下可得的資訊（`<worktree>/scripts/asr/routing/features.py`）：
   - `tok_post_min` / `tok_post_mean` / `tok_post_p10`：每個輸出 token 在其 argmax 連續段內的最大 softmax 機率，取最小、平均、第 10 百分位。
   - `frame_entropy_mean`：frame 4 起每格 softmax 熵（nats）的平均。
   - `ascii_share`：含 ASCII 字母的輸出 token 比例。
   - `n_tokens`：輸出 token 數。`audio_s`：音訊秒數。
2. 一致性檢查：特徵重跑的 greedy token 序列與 round 2 已計分輸出比對 SHA-256，1000/1000 相同。沒有空輸出句。
3. 逐句錯誤數用 `MER.errors` 的 Python 移植版計算。檢查一：每個計分引擎的 Python MER 與 taipo-asr 相差 < 1e-9。檢查二：SenseVoice→Qwen 的 `improved_count` / `regressed_count` 等於「Qwen 較好」/「SenseVoice 較好」句數。兩項都通過（量測）。
4. 規則只在 tune 子集選：`ascend_test_tune`，100 句，ascend_test 中音訊不在 ascend_mixed 的前 100 句。候選是 7 個特徵 × 2 個方向。選 tune 上 AUROC 最高者，只用主要 Qwen（mlx4）。門檻取該分數在 tune 上的分位數。
5. 報告集：`ascend_mixed`（350 句）、`common_voice_zh_tw`（300 句）、`ascend_test_report`（250 句）。注意：`ascend_test_report` 有 99 句與 `ascend_mixed` 共用音訊。
6. 每個報告集比較四種路由：
   - 規則・排序：依分數排序，送出剛好 f% 句子。這需要整批句子一起排序，部署時做不到，只作曲線。
   - 規則・tune 門檻：用 tune 分位數門檻逐句判斷。這是可部署的版本，實際比例會漂移。
   - oracle：依逐句增益（SenseVoice 錯誤數 − Qwen 錯誤數）排序。增益為正的句子送完後，曲線會回升到 all-Qwen。
   - 隨機：曲線是 1000 次隨機排列的平均（seed 2026）。taipo-asr 計分的隨機點是單一排列（seed 2026）。
7. 合併輸出的延遲欄位 = SenseVoice 秒數 + 被路由句的 Qwen 秒數。本輪沒有分析延遲。

### tune 子集上的規則選擇（ascend_test_tune，mlx4）

tune 子集：100 句，493 個參考 token。Qwen 較好 28 句，SenseVoice 較好 13 句。MER：SenseVoice 28.60%，Qwen 23.12%。

| 規則（高分 → 送 Qwen） | tune AUROC | MER@20% | MER@30% | MER@50% |
|---|---|---|---|---|
| −tok_post_min（選中） | 0.842 | 25.35% | 23.33% | 22.92% |
| +frame_entropy_mean | 0.828 | 26.37% | 25.56% | 22.92% |
| −tok_post_p10 | 0.795 | 24.54% | 22.92% | 22.72% |
| −tok_post_mean | 0.793 | 26.17% | 23.73% | 22.11% |
| +n_tokens | 0.673 | 26.77% | 26.57% | 24.54% |
| +ascii_share | 0.663 | 26.98% | 24.75% | 22.92% |
| +audio_s | 0.579 | 28.19% | 27.38% | 26.17% |

- 選中規則的方向符合直覺：信心低就送出。
- AUROC 最高者與 tune MER 最低者不同。`−tok_post_p10` 在 20% 和 30% 的 tune MER 較低。本文依事先定的準則（AUROC）保留 `tok_post_min`，看過報告集後沒有改選。
- tune 只有 100 句、28 個正例。規則選擇的不確定度大（推論）。
- tune 門檻（tok_post_min 低於此值就送出）：20% → 0.435，30% → 0.535，50% → 0.812。

### 各特徵 AUROC（預測「Qwen 較好」）

數值是「特徵越大越該送 Qwen」方向的 AUROC。低於 0.5 代表反方向有效。tune 欄是選規則的依據；其他欄只作報告。

| 特徵 | tune mlx4 | ascend_mixed mlx4 | common_voice mlx4 | ascend_test_report mlx4 | tune int8 | ascend_mixed int8 | common_voice int8 | ascend_test_report int8 |
|---|---|---|---|---|---|---|---|---|
| tok_post_min | 0.158 | 0.341 | 0.197 | 0.179 | 0.257 | 0.337 | 0.165 | 0.169 |
| tok_post_mean | 0.207 | 0.361 | 0.189 | 0.239 | 0.287 | 0.373 | 0.159 | 0.220 |
| tok_post_p10 | 0.205 | 0.388 | 0.200 | 0.221 | 0.263 | 0.390 | 0.169 | 0.204 |
| frame_entropy_mean | 0.828 | 0.594 | 0.780 | 0.786 | 0.746 | 0.593 | 0.815 | 0.780 |
| ascii_share | 0.663 | 0.484 | 0.500 | 0.665 | 0.581 | 0.530 | 0.500 | 0.670 |
| n_tokens | 0.673 | 0.480 | 0.486 | 0.673 | 0.649 | 0.535 | 0.476 | 0.663 |
| audio_s | 0.579 | 0.497 | 0.564 | 0.651 | 0.575 | 0.526 | 0.526 | 0.643 |

- 選中規則換成「低信心 → 送出」方向後，AUROC 是：ascend_mixed 0.659，common_voice_zh_tw 0.803，ascend_test_report 0.821（mlx4）。
- `ascend_mixed` 上所有特徵都弱。推論：這組 Qwen 較好的句子有 155/350，比例高，錯誤多在高信心 token 上，信心特徵分不出來。
- `common_voice_zh_tw` 的 `ascii_share` 剛好 0.500。原因：這組 300 句的 SenseVoice 輸出都沒有含 ASCII 字母的 token（量測：`ascii_share > 0` 的句數為 0）。

### 報告集結果：Qwen mlx4

正例數：Qwen 較好 / SenseVoice 較好。ascend_mixed 155 / 70，common_voice_zh_tw 59 / 43，ascend_test_report 81 / 39。

all-SenseVoice 與 all-Qwen（taipo-asr 量測）：

| 集 | 參考 token | SenseVoice MER | Qwen MER | Δ（SV−Qwen）與 95% CI | P(Qwen 較好) |
|---|---|---|---|---|---|
| ascend_mixed | 5183 | 15.63% | 12.58% | +3.05 pp [+1.70, +4.39] | 1.000 |
| common_voice_zh_tw | 2251 | 8.62% | 7.73% | +0.89 pp [−0.43, +2.19] | 0.901 |
| ascend_test_report | 2561 | 14.80% | 12.34% | +2.46 pp [+0.26, +4.42] | 0.984 |

`common_voice_zh_tw` 的 all-Qwen 增益只有 0.89 pp，而且 CI 跨 0。它的增益保留率分母小，超過 100% 的數字要謹慎看。

#### 0–100% 曲線（Python 移植版 MER，已對 taipo-asr 驗證；括號是增益保留率）

「tune 門檻」欄的 @ 後面是實際路由比例。

ascend_mixed：

| 名目比例 | 規則・排序 | 規則・tune 門檻 | oracle（增益排序） | 隨機（1000 次平均） |
|---|---|---|---|---|
| 0% | 15.63% (0%) | 15.63% @0% | 15.63% | 15.63% |
| 10% | 14.78% (28%) | 14.80% @11% (27%) | 13.10% | 15.32% (10%) |
| 20% | 14.30% (44%) | 13.70% @32% (63%) | 11.75% | 15.01% (20%) |
| 30% | 13.68% (64%) | 13.10% @52% (83%) | 10.94% | 14.71% (30%) |
| 40% | 13.33% (75%) | 12.60% @73% (99%) | 10.26% | 14.41% (40%) |
| 50% | 13.02% (85%) | 12.56% @83% (101%) | 9.97% | 14.10% (50%) |
| 60% | 12.79% (93%) | 12.58% @94% | 9.97% | 13.80% |
| 70% | 12.64% (98%) | 12.60% @99% | 9.97% | 13.50% |
| 80% | 12.77% (94%) | 12.60% @99% | 9.97% | 13.20% |
| 90% | 12.52% (102%) | 12.58% @100% | 10.65% | 12.89% |
| 100% | 12.58% (100%) | 12.58% @100% | 12.58% | 12.58% |

common_voice_zh_tw：

| 名目比例 | 規則・排序 | 規則・tune 門檻 | oracle（增益排序） | 隨機（1000 次平均） |
|---|---|---|---|---|
| 0% | 8.62% (0%) | 8.62% @0% | 8.62% | 8.62% |
| 10% | 8.13% (55%) | 8.80% @1% (−20%) | 6.40% | 8.52% (11%) |
| 20% | 7.69% (105%) | 8.22% @7% (45%) | 5.11% | 8.45% (19%) |
| 30% | 7.37% (140%) | 7.82% @14% (90%) | 5.11% | 8.37% (28%) |
| 40% | 7.33% (145%) | 7.46% @26% (130%) | 5.11% | 8.26% (40%) |
| 50% | 7.37% (140%) | 7.29% @38% (150%) | 5.11% | 8.18% (50%) |
| 60% | 7.46% (130%) | 7.33% @46% | 5.11% | 8.08% |
| 70% | 7.64% (110%) | 7.55% @61% | 5.11% | 8.00% |
| 80% | 7.69% (105%) | 7.64% @68% | 5.11% | 7.90% |
| 90% | 7.73% (100%) | 7.77% @85% | 5.69% | 7.82% |
| 100% | 7.73% (100%) | 7.73% @97% | 7.73% | 7.73% |

ascend_test_report：

| 名目比例 | 規則・排序 | 規則・tune 門檻 | oracle（增益排序） | 隨機（1000 次平均） |
|---|---|---|---|---|
| 0% | 14.80% (0%) | 14.80% @0% | 14.80% | 14.80% |
| 10% | 13.32% (60%) | 13.63% @7% (48%) | 12.10% | 14.56% (10%) |
| 20% | 12.61% (89%) | 13.24% @15% (63%) | 10.70% | 14.31% (20%) |
| 30% | 12.38% (98%) | 12.50% @28% (94%) | 9.72% | 14.07% (30%) |
| 40% | 11.91% (117%) | 12.18% @47% (106%) | 9.49% | 13.82% (40%) |
| 50% | 12.07% (111%) | 12.14% @56% (108%) | 9.49% | 13.59% (49%) |
| 60% | 12.26% (103%) | 12.14% @66% | 9.49% | 13.34% |
| 70% | 12.18% (106%) | 12.34% @77% | 9.49% | 13.09% |
| 80% | 12.38% (98%) | 12.30% @82% | 9.49% | 12.85% |
| 90% | 12.26% (103%) | 12.26% @91% | 10.04% | 12.61% |
| 100% | 12.34% (100%) | 12.34% @99% | 12.34% | 12.34% |

#### taipo-asr 計分的關鍵點（mlx4）

Δ = 對照組 MER − 路由輸出 MER；正值代表路由輸出較好。k = 路由句數。

| 集 | 路由 | k | MER | Δ vs all-SenseVoice [95% CI] | P(較好) | Δ vs all-Qwen [95% CI] | P(較好) |
|---|---|---|---|---|---|---|---|
| ascend_mixed | 規則・排序 20% | 70 | 14.30% | +1.33 [+0.52, +2.14] | 0.999 | −1.72 [−2.86, −0.65] | 0.001 |
| ascend_mixed | 規則・排序 30% | 105 | 13.68% | +1.95 [+0.96, +2.99] | 1.000 | −1.10 [−2.00, −0.19] | 0.009 |
| ascend_mixed | 規則・排序 50% | 175 | 13.02% | +2.60 [+1.49, +3.76] | 1.000 | −0.44 [−1.16, +0.32] | 0.114 |
| ascend_mixed | tune 門檻 20% | 113 | 13.70% | +1.93 [+0.91, +2.99] | 1.000 | −1.12 [−1.99, −0.24] | 0.007 |
| ascend_mixed | tune 門檻 30% | 181 | 13.10% | +2.53 [+1.37, +3.71] | 1.000 | −0.52 [−1.20, +0.19] | 0.068 |
| ascend_mixed | tune 門檻 50% | 292 | 12.56% | +3.07 [+1.76, +4.38] | 1.000 | +0.02 [−0.29, +0.31] | 0.533 |
| ascend_mixed | 隨機 20% / 30% / 50% | 70 / 105 / 175 | 15.01% / 14.59% / 13.60% | +0.62 / +1.04 / +2.03 | 0.952 / 0.993 / 1.000 | −2.43 / −2.01 / −1.02 | 0.000 / 0.000 / 0.004 |
| ascend_mixed | oracle | 155 | 9.97% | +5.65 [+4.76, +6.64] | 1.000 | +2.60 [+1.89, +3.42] | 1.000 |
| common_voice_zh_tw | 規則・排序 20% | 60 | 7.69% | +0.93 [+0.04, +1.80] | 0.978 | +0.04 [−0.96, +1.03] | 0.518 |
| common_voice_zh_tw | 規則・排序 30% | 90 | 7.37% | +1.24 [+0.23, +2.23] | 0.992 | +0.36 [−0.53, +1.21] | 0.783 |
| common_voice_zh_tw | 規則・排序 50% | 150 | 7.37% | +1.24 [+0.04, +2.45] | 0.977 | +0.36 [−0.14, +0.89] | 0.897 |
| common_voice_zh_tw | tune 門檻 20% | 22 | 8.22% | +0.40 [−0.30, +1.02] | 0.880 | −0.49 [−1.64, +0.65] | 0.188 |
| common_voice_zh_tw | tune 門檻 30% | 43 | 7.82% | +0.80 [+0.00, +1.61] | 0.970 | −0.09 [−1.12, +0.96] | 0.417 |
| common_voice_zh_tw | tune 門檻 50% | 115 | 7.29% | +1.33 [+0.18, +2.48] | 0.988 | +0.44 [−0.22, +1.11] | 0.896 |
| common_voice_zh_tw | 隨機 20% / 30% / 50% | 60 / 90 / 150 | 7.82% / 7.91% / 8.00% | +0.80 / +0.71 / +0.62 | 1.000 / 0.982 / 0.878 | −0.09 / −0.18 / −0.27 | 0.420 / 0.358 / 0.245 |
| common_voice_zh_tw | oracle | 59 | 5.11% | +3.51 [+2.65, +4.47] | 1.000 | +2.62 [+1.84, +3.48] | 1.000 |
| ascend_test_report | 規則・排序 20% | 50 | 12.61% | +2.19 [+1.25, +3.30] | 1.000 | −0.27 [−1.90, +1.74] | 0.347 |
| ascend_test_report | 規則・排序 30% | 75 | 12.38% | +2.42 [+1.20, +3.74] | 1.000 | −0.04 [−1.48, +1.83] | 0.435 |
| ascend_test_report | 規則・排序 50% | 125 | 12.07% | +2.73 [+0.61, +4.60] | 0.992 | +0.27 [−0.33, +0.89] | 0.801 |
| ascend_test_report | tune 門檻 20% | 38 | 13.24% | +1.56 [+0.80, +2.42] | 1.000 | −0.90 [−2.69, +1.17] | 0.163 |
| ascend_test_report | tune 門檻 30% | 71 | 12.50% | +2.30 [+1.08, +3.62] | 1.000 | −0.16 [−1.61, +1.73] | 0.381 |
| ascend_test_report | tune 門檻 50% | 139 | 12.14% | +2.66 [+0.50, +4.56] | 0.990 | +0.20 [−0.33, +0.73] | 0.748 |
| ascend_test_report | 隨機 20% / 30% / 50% | 50 / 75 / 125 | 15.58% / 14.96% / 14.29% | −0.78 / −0.16 / +0.51 | 0.149 / 0.457 / 0.716 | −3.24 / −2.62 / −1.95 | 0.000 / 0.000 / 0.000 |
| ascend_test_report | oracle | 81 | 9.49% | +5.31 [+4.18, +6.62] | 1.000 | +2.85 [+1.56, +4.64] | 1.000 |

- 隨機列是 taipo-asr 計分的單一排列。曲線表的隨機欄是 1000 次平均，兩者不同。例如 ascend_test_report 隨機 20% 單一排列比 all-SenseVoice 差 0.78 pp，1000 次平均則好 0.49 pp。
- 每一列的 Δ vs all-SenseVoice 與 Δ vs all-Qwen 都由 taipo-asr 量測。

### 報告集結果：Qwen int8（同一條規則，不重選）

| 集 | SenseVoice MER | int8 MER | 規則・排序 20% / 30% / 50% | 增益保留率 20% / 30% / 50% | oracle MER |
|---|---|---|---|---|---|
| ascend_mixed | 15.63% | 13.78% | 14.76% / 14.30% / 13.93% | 47% / 72% / 92% | 10.67% |
| common_voice_zh_tw | 8.62% | 6.66% | 7.29% / 7.24% / 6.57% | 68% / 70% / 105% | 4.62% |
| ascend_test_report | 14.80% | 13.39% | 13.16% / 13.00% / 12.77% | 117% / 128% / 144% | 10.11% |

- all-int8 對 all-SenseVoice：ascend_mixed +1.85 pp [+0.55, +3.15]；common_voice_zh_tw +1.95 pp [+0.58, +3.37]；ascend_test_report +1.41 pp [−0.54, +3.22]。
- ascend_test_report 的 int8 增益 CI 跨 0，117–144% 的保留率不可靠。路由輸出對 all-int8 的 Δ CI 也都跨 0 或貼近 0（見 `routing.json`）。
- tune 門檻版、隨機與 oracle 的 taipo-asr 計分都在 `routing.json`。

### 解讀（推論）

- 規則在三個報告集都優於隨機。20% 時，ascend_mixed 多保留 24 個百分點，common_voice_zh_tw 多保留 86 個百分點，ascend_test_report 多保留 69 個百分點（mlx4，與 1000 次隨機平均比）。
- 30–50% 時，合併輸出在兩個集與 all-Qwen 打平或略好。在 ascend_mixed 仍比 all-Qwen 差 0.44–1.10 pp。
- 合併輸出可能比 all-Qwen 好，因為 SenseVoice 在高信心句常比 Qwen 正確（SenseVoice 較好的句子有 39–70 句）。
- 固定門檻的漂移很大。原因是 tune 子集（ascend_test 中文對話）的信心分布與 common_voice_zh_tw（朗讀）不同。部署時要依實際使用分布校準。
- oracle 與規則的差距（50% 時 MER 差 2.3–3.1 pp）代表還有空間。更好的特徵或小型分類器可能縮小差距。這需要更大的 tuning 集，本輪未試。

### 限制

- tune 子集只有 100 句、28 個正例。
- ascend_test_report 有 99 句與 ascend_mixed 共用音訊，兩集不獨立。
- 只用一個特徵和一個門檻，沒有試特徵組合。
- 沒有量測路由後的延遲與記憶體。合併輸出的秒數欄只是兩段秒數相加。
- Qwen 輸出來自另一個 session 的 precheck JSONL，本輪沒有重跑 Qwen。

### 證據路徑

`<worktree>` 是 `exp/voice-core-exp0` 分支的 worktree 根目錄。`<scratchpad>` 是研究 session `9466f02b-96b9-479e-b2e0-c7923df3a729` 的暫存區（git 工作樹外，不持久）。依 G19 規則，倉庫檔案不寫家目錄路徑。

- 特徵腳本：`<worktree>/scripts/asr/routing/features.py`
- 模擬與計分腳本：`<worktree>/scripts/asr/routing/routing_sim.py`
- 特徵（只有數字）：`<scratchpad>/routing/feat/`
- 全部數字：`<scratchpad>/routing/out/routing.json`
- taipo-asr summary：`<scratchpad>/routing/out/vs_sv_mlx4/`、`vs_qwen_mlx4/`、`vs_sv_int8/`、`vs_qwen_int8/`
- 曲線圖（SVG，mlx4，規則・排序 / oracle / 隨機）：`<worktree>/vcore-two-stage-routing-sim-2026-11-24-curve.svg`，原檔在 `<scratchpad>/routing/out/curve.svg`
- 執行紀錄：`<scratchpad>/routing/run.log`

重跑指令（在 worktree 根目錄）：

```sh
export PYTHONDONTWRITEBYTECODE=1
uv run --offline -q scripts/asr/routing/features.py EVAL2/<set> FEAT/<set>.jsonl   # ascend_mixed, ascend_test, common_voice_zh_tw
python3 -B scripts/asr/routing/routing_sim.py EVAL2 QWEN_PRECHECK FEAT OUT
```
