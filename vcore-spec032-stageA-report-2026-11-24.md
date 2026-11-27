# Spec 032 Stage A：SenseVoice CTC 詞彙加權離線評測（2026-11-24）

## 總結（兩輪）

- **Round 2 閘門狀態：待 N（OD2）。** 閘門 1、4 成立。閘門 2、3 在 N=100 與 N=1,000 都成立，但 OD2 規定 N 是 Owner 字典規模，目前未知，所以閘門不記為 PASS。取得 N 後，用凍結參數把依 N 的條件重跑一次。本 agent 停在閘門。
- **加權本身（扣掉 beam）**：中文已證明（`leak-zh-10-A` 對 `beam-nobias` CI 下界 +0.29 pp）；英文詞庫外詞未證明（`leak-oolex-100` 對 `beam-nobias` CI 下界恰為 0.00 pp，`leak-oolex-1000` 下界 −0.06 pp）。
- 限制，請一起讀：
  1. **報告集用了兩次**（round 1、round 2）。round 2 的參數只在調參子集上決定，但設計 round 2 時已看過 round 1 的報告集結果。所以 round 2 的報告集結果不是完全未見資料。
  2. **N=1,000 的第 3 點壓在邊界**：`ascend_mixed` 的 `distract-1000` 誤觸句 7/350 = 2.0%，剛好等於上限。
  3. **收益變小**：λ=0.25 比 round 1 小很多。`leak-oolex-100` 在 `ascend_mixed` 是 +0.39 pp，其中約 +0.21 pp 來自 beam 本身（`beam-nobias`）。
  4. Owner 字典規模 N 仍未知。N > 1,000 未量測。
- Round 1（numpy fbank，λ=1.0）：閘門 FAIL。內容保留在下方，未覆寫。

## Round 2（2026-11-24 01:00–01:10）

### 與 round 1 的差異（主 session 決定，Owner 授權）

- 前處理改用 `kaldi-native-fbank` 1.23.3（uv 快取既有，`uv run --offline` 安裝成功，沒有下載）。numpy fbank 保留為 `--fbank numpy`。
- 解碼器加 margin 門檻：token 的 logp 必須在該格最佳 logp 的 margin 內，才能進入字典樹並得到 λ；否則視為非字典樹 token，詞中途的加分扣回。
- 「部分匹配離開字典樹即扣回、只有完成的詞保留加分」的規則 round 1 已實作（`decoder._advance`），並有測試；round 2 不變。
- 偏離接受：英文只用大寫 token 拆詞；直接呼叫 `scripts/asr/s2twp.py`；case file 留在 `scripts/asr/ctc_bias/`（Stage B 再移）。
- 第 3 點逐集判定，不合併。
- 只多做這一輪，用來限制報告集的重複使用。

### 量測環境（round 2）

- 機器同 round 1（MacBookPro18,3，macOS 26.3.0）。
- 程式：報告集解碼在 commit `567023a`（凍結後才碰報告集）。greedy 全量與調參在 `567023a` 之前的工作樹執行，解碼路徑相同。
- load average（`uptime`，1 分鐘）：greedy 15.6 → 11.2；調參 8.8 → 10.5；報告集 7.8 → 25.4。
- 解碼器自我測試：8 個合成 logits case（新增 margin 正向與反向對照）＋狀態機 assert，全部通過。
- 計分 binary SHA-256 前 16 碼 `23fe80cf49bce7b9`，與 round 1 相同。
- 執行時設 `PYTHONDONTWRITEBYTECODE=1`；repo 內沒有 `__pycache__`。

### 閘門判定（round 2）

| 閘門 | 條件 | N=100 | N=1,000 |
| --- | --- | --- | --- |
| 1（Q26） | `greedy-compat` 與 `greedy-sherpa` 逐字相同 1,000/1,000 | **PASS**：1,000/1,000（350／300／350） | 同左 |
| 2 | `leak-oolex-N` 在 `ascend_mixed`：ΔMER 下界 > 0，且 `en_term_oov_or_split` 下降 | **PASS**：+0.39 pp [+0.11, +0.68]；353 → 338 | **PASS**：+0.33 pp [+0.06, +0.62]；353 → 337 |
| 3 | `distract-N` 三集：ΔMER 下界 ≥ −0.3 pp，且誤觸句 ≤ 2%（逐集） | **PASS**：下界 +0.02／0.00／−0.19；誤觸句 0.9%／0.0%／0.0% | **PASS（邊界）**：下界 −0.02／0.00／−0.22；誤觸句 2.0%（7/350）／0.0%／1.2% |
| 4 | `leak-zh-10`（OD7 A）在 `common_voice_zh_tw`：ΔMER 下界 ≥ −0.3 pp | **PASS**：+0.58 pp [+0.29, +0.91] | 不依 N |
| 5 | n-gram（非閘門） | 未執行：not run: OD10-A corpus has no n-gram data | 同左 |

- 第 3 點三個數字依序是 `ascend_mixed`、`common_voice_zh_tw`、`ascend_test` 報告集。

### Q26 與缺陷修正（round 2，量測）

- `greedy-compat` 對 `greedy-sherpa`：`ascend_mixed` 350/350、`common_voice_zh_tw` 300/300、`ascend_test` 350/350。三集 ΔMER 都是 0.00 pp，`ascend_mixed` MER 15.69% 與 Exp 2 相同。
- `greedy-frame4` 與 `greedy-compat` 不同 34 句（12／6／16）。
- 缺陷修正效果（`greedy-compat → greedy-frame4`，同一份 logits）：

| 資料集 | ΔMER | 95% CI |
| --- | --- | --- |
| `ascend_mixed` | +0.06 pp | [−0.04, +0.16] |
| `common_voice_zh_tw` | +0.27 pp | [+0.09, +0.50] |
| `ascend_test`（全 350） | +0.33 pp | [+0.12, +0.56] |
| `ascend_test` 報告集 | +0.23 pp | [+0.04, +0.47] |

- round 1 的 numpy 前處理結論修正：與 sherpa-onnx 不一致的原因是 fbank 實作，不是模型本身不可重現。kaldi-native-fbank 下 ORT 1.32.0 與 sherpa-onnx 內建 ORT 逐字一致。int8 對末位誤差敏感仍是推論，但它對 Stage B 的意義是：Swift 前處理需要逐位元重現 kaldi-native-fbank（OD9-B），或接受不逐字相同。

### 調參（round 2，只用調參子集 100 句，量測）

- 格點：λ ∈ {0.25, 0.5, 0.75, 1.0, 1.5} × beam ∈ {4, 8} × margin ∈ {∞, 8, 5, 3}，共 40 組；每組跑 `leak-oolex-100`、`leak-oolex-1000`、`distract-100`、`distract-1000`。
- 規則（跑之前寫死）：
  - 限制：調參子集音檔上的 `distract-100` 與 `distract-1000` 誤觸句都 ≤ 2%（≤ 2/100）。干擾詞清單照 round 1，從全部 Tier 1 參考文本的詞抽樣；音檔只用調參子集。
  - 目標：四個條件 MER 平均最小。
  - 同分：取較小 λ、較小 beam、較嚴 margin。
- `greedy-frame4` 在調參子集 MER 28.60%；`beam-nobias`（beam 4）28.40%。
- 結果（目標 %，括號內是 `distract-100`／`distract-1000` 誤觸句數）：

| beam | margin | λ=0.25 | 0.5 | 0.75 | 1.0 | 1.5 |
| --- | --- | --- | --- | --- | --- | --- |
| 4 | ∞ | 28.40（0/2） | 28.60（0/5） | 28.40（0/5） | 28.40（1/5） | 28.30（2/7） |
| 4 | 8 | 28.40（0/2） | 28.60（0/5） | 28.40（0/5） | 28.40（1/5） | 28.40（1/7） |
| 4 | 5 | 28.40（0/2） | 28.50（0/4） | 28.30（0/4） | 28.40（1/5） | 28.30（1/6） |
| 4 | 3 | 28.40（0/2） | 28.50（0/4） | 28.30（0/4） | 28.40（1/5） | 28.40（1/6） |
| 8 | ∞ | 28.40（0/2） | 28.50（0/5） | 28.60（0/6） | 28.60（1/6） | 28.60（2/8） |
| 8 | 8 | 28.40（0/2） | 28.50（0/5） | 28.60（0/6） | 28.70（1/6） | 28.80（1/8） |
| 8 | 5 | 28.40（0/2） | 28.40（0/4） | 28.40（0/4） | 28.60（1/5） | 28.60（1/6） |
| 8 | 3 | 28.40（0/2） | 28.40（0/4） | 28.40（0/4） | 28.50（1/5） | 28.60（1/6） |

- 只有 λ=0.25 的 8 組滿足限制，目標都是 28.40%。依同分規則選 **λ=0.25、beam=4、margin=3**；top-k=16、OD7=A、英文大寫拆法沿用 round 1。
- 注意：λ=0.25 時四個條件在調參子集的 MER 都等於 `beam-nobias`。調參子集看不出加權的收益；收益只在報告集看到。
- 斷詞覆蓋率（round 2 logits）：調參子集 57/61，兩個 ascend 全集 677/688；模型輸出英文 token 大寫 5,370、小寫 0。

### 報告集結果（round 2，量測，第二次使用報告集）

- 欄位同 round 1。五類錯誤依序為 `simplified_residual`／`zh_homophone_or_near`／`en_term_oov_or_split`／`omission_or_truncation`／`insertion_or_filler_miss`。所有 `leak-*` 都是洩漏上界。
- 參數：λ=0.25、beam=4、margin=3、top-k=16、OD7=A（`leak-zh-10-B`／`-C` 除外）。

#### ascend_mixed（n=350）

| 條件 | MER | ΔMER | 95% CI | P(better) | 改善／持平／退步 | 五類錯誤 | gold 命中（greedy→條件） | 誤觸句 | 誤觸詞 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `greedy-frame4`（對照） | 15.63% | — | — | — | — | 1171／166／353／155／136 | — | — | — |
| `beam-nobias` | 15.42% | +0.21 | [+0.00, +0.45] | 0.972 | 15／328／7 | 1171／164／345／156／134 | — | — | — |
| `distract-100` | 15.38% | +0.25 | [+0.02, +0.50] | 0.979 | 19／323／8 | 1169／166／342／156／133 | — | 3（0.9%） | 3 |
| `distract-1000` | 15.42% | +0.21 | [−0.02, +0.46] | 0.954 | 18／323／9 | 1169／166／341／158／134 | — | 7（2.0%） | 7 |
| `leak-en-10` | 14.43% | +1.20 | [+0.85, +1.58] | 1.000 | 53／293／4 | 1171／164／304／153／127 | 446→496（350 句） | 0（0.0%） | 0 |
| `leak-mixed-100` | 14.43% | +1.20 | [+0.85, +1.58] | 1.000 | 53／294／3 | 1171／165／303／154／126 | 451→505（350 句） | 2（0.6%） | 2 |
| `leak-mixed-1000` | 14.70% | +0.93 | [+0.59, +1.27] | 1.000 | 45／299／6 | 1170／165／313／152／132 | 453→499（350 句） | 7（2.0%） | 7 |
| `leak-oolex-100` | 15.24% | +0.39 | [+0.11, +0.68] | 0.997 | 22／320／8 | 1169／166／338／156／130 | 34→39（58 句） | 2（0.6%） | 2 |
| `leak-oolex-1000` | 15.30% | +0.33 | [+0.06, +0.62] | 0.990 | 21／320／9 | 1169／166／337／158／132 | 36→41（58 句） | 6（1.7%） | 6 |
| `leak-zh-10-A` | 15.38% | +0.25 | [+0.04, +0.48] | 0.989 | 16／328／6 | 1173／163／344／156／134 | 5→9（65 句） | 0（0.0%） | 0 |
| `leak-zh-10-B` | 15.44% | +0.19 | [−0.02, +0.43] | 0.958 | 14／329／7 | 1171／165／345／156／134 | 5→6（65 句） | 0（0.0%） | 0 |
| `leak-zh-10-C` | 15.38% | +0.25 | [+0.04, +0.48] | 0.989 | 16／328／6 | 1173／163／344／156／134 | 5→9（65 句） | 0（0.0%） | 0 |

#### ascend_test 報告集（n=250）

| 條件 | MER | ΔMER | 95% CI | P(better) | 改善／持平／退步 | 五類錯誤 | gold 命中（greedy→條件） | 誤觸句 | 誤觸詞 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `greedy-frame4`（對照） | 14.80% | — | — | — | — | 637／73／152／105／49 | — | — | — |
| `beam-nobias` | 14.76% | +0.04 | [−0.19, +0.27] | 0.566 | 5／241／4 | 637／73／151／105／49 | — | — | — |
| `distract-100` | 14.76% | +0.04 | [−0.19, +0.27] | 0.566 | 5／241／4 | 637／73／151／105／49 | — | 0（0.0%） | 0 |
| `distract-1000` | 14.76% | +0.04 | [−0.22, +0.30] | 0.556 | 6／239／5 | 637／73／150／105／50 | — | 3（1.2%） | 3 |
| `leak-en-10` | 13.94% | +0.86 | [+0.45, +1.31] | 1.000 | 20／228／2 | 637／73／134／103／47 | 212→231（123 句） | 0（0.0%） | 0 |
| `leak-mixed-100` | 13.82% | +0.98 | [+0.55, +1.46] | 1.000 | 23／225／2 | 637／70／134／103／47 | 213→236（142 句） | 0（0.0%） | 0 |
| `leak-mixed-1000` | 13.86% | +0.94 | [+0.49, +1.44] | 1.000 | 22／225／3 | 637／70／134／103／48 | 214→237（142 句） | 3（1.2%） | 3 |
| `leak-oolex-100` | 14.68% | +0.12 | [−0.16, +0.41] | 0.754 | 6／240／4 | 637／73／150／105／48 | 17→19（23 句） | 0（0.0%） | 0 |
| `leak-oolex-1000` | 14.64% | +0.16 | [−0.14, +0.48] | 0.811 | 8／237／5 | 637／73／148／105／49 | 18→20（23 句） | 3（1.2%） | 3 |
| `leak-zh-10-A` | 14.64% | +0.16 | [−0.11, +0.43] | 0.843 | 8／238／4 | 637／70／151／105／49 | 1→5（36 句） | 0（0.0%） | 0 |
| `leak-zh-10-B` | 14.68% | +0.12 | [−0.13, +0.38] | 0.769 | 7／239／4 | 637／71／151／105／49 | 1→4（36 句） | 0（0.0%） | 0 |
| `leak-zh-10-C` | 14.64% | +0.16 | [−0.11, +0.43] | 0.843 | 8／238／4 | 637／70／151／105／49 | 1→5（36 句） | 0（0.0%） | 0 |

#### common_voice_zh_tw（n=300）

| 條件 | MER | ΔMER | 95% CI | P(better) | 改善／持平／退步 | 五類錯誤 | gold 命中（greedy→條件） | 誤觸句 | 誤觸詞 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `greedy-frame4`（對照） | 8.62% | — | — | — | — | 631／186／0／5／3 | — | — | — |
| `beam-nobias` | 8.62% | +0.00 | [+0.00, +0.00] | 0.000 | 0／300／0 | 631／186／0／5／3 | — | — | — |
| `distract-100` | 8.62% | +0.00 | [+0.00, +0.00] | 0.000 | 0／300／0 | 631／186／0／5／3 | — | 0（0.0%） | 0 |
| `distract-1000` | 8.62% | +0.00 | [+0.00, +0.00] | 0.000 | 0／300／0 | 631／186／0／5／3 | — | 0（0.0%） | 0 |
| `leak-en-10` | 8.62% | +0.00 | [+0.00, +0.00] | 0.000 | 0／300／0 | 631／186／0／5／3 | 0→0（0 句） | 0（0.0%） | 0 |
| `leak-mixed-100` | 8.04% | +0.58 | [+0.29, +0.91] | 1.000 | 13／287／0 | 635／173／0／5／3 | 0→13（83 句） | 0（0.0%） | 0 |
| `leak-mixed-1000` | 8.04% | +0.58 | [+0.29, +0.91] | 1.000 | 13／287／0 | 635／173／0／5／3 | 0→13（83 句） | 0（0.0%） | 0 |
| `leak-oolex-100` | 8.62% | +0.00 | [+0.00, +0.00] | 0.000 | 0／300／0 | 631／186／0／5／3 | 0→0（0 句） | 0（0.0%） | 0 |
| `leak-oolex-1000` | 8.62% | +0.00 | [+0.00, +0.00] | 0.000 | 0／300／0 | 631／186／0／5／3 | 0→0（0 句） | 0（0.0%） | 0 |
| `leak-zh-10-A` | 8.04% | +0.58 | [+0.29, +0.91] | 1.000 | 13／287／0 | 635／173／0／5／3 | 0→13（83 句） | 0（0.0%） | 0 |
| `leak-zh-10-B` | 8.35% | +0.27 | [+0.09, +0.49] | 0.997 | 6／294／0 | 631／180／0／5／3 | 0→6（83 句） | 0（0.0%） | 0 |
| `leak-zh-10-C` | 8.04% | +0.58 | [+0.29, +0.91] | 1.000 | 13／287／0 | 635／173／0／5／3 | 0→13（83 句） | 0（0.0%） | 0 |

| 報告集 | 條件 | p50 | p95 | max | 最長格數 |
| --- | --- | --- | --- | --- | --- |
| `ascend_mixed` | `beam-nobias` | 12.0 | 30.5 | 67.5 | 202 |
| `ascend_mixed` | `leak-oolex-1000` | 12.1 | 30.2 | 43.7 | 202 |
| `ascend_mixed` | `distract-1000` | 12.1 | 30.5 | 42.1 | 202 |
| `ascend_test_report` | `beam-nobias` | 8.9 | 29.7 | 71.0 | 191 |
| `ascend_test_report` | `leak-oolex-1000` | 7.5 | 29.9 | 42.3 | 191 |
| `ascend_test_report` | `distract-1000` | 7.9 | 28.4 | 43.1 | 191 |
| `common_voice_zh_tw` | `beam-nobias` | 13.1 | 23.5 | 50.6 | 167 |
| `common_voice_zh_tw` | `leak-oolex-1000` | 13.3 | 22.3 | 32.2 | 167 |
| `common_voice_zh_tw` | `distract-1000` | 13.2 | 22.6 | 33.4 | 167 |

- 上表最後一張是 Python 解碼耗時（同一份 logits，加權減 greedy，ms，1 輪；只報告，不是閘門）。

### 判讀（round 2）

- 誤觸大幅下降：`ascend_mixed` 的 `distract-1000` 從 44 句（12.6%）降到 7 句（2.0%）。代價是收益變小：`leak-en-10` 從 +2.22 降到 +1.20 pp。
- 同一份干擾詞清單下，`beam-nobias` 的誤觸句是 0–1 句；`distract-1000` 的 7 句中約 6 句來自加分。
- `leak-oolex-N` 的收益中，`beam-nobias` 就有 +0.21 pp（`ascend_mixed`）。加權本身的額外收益約 +0.1–0.2 pp，沒有單獨的 CI。
- `ascend_test` 報告集的 `leak-oolex-N` CI 含 0（+0.12 [−0.16, +0.41]、+0.16 [−0.14, +0.48]）。閘門第 2 點只看 `ascend_mixed`，所以不影響判定，但收益的穩健性有限。
- 中文：OD7 A 仍優於 B（`common_voice_zh_tw` +0.58 vs +0.27 pp）；C 與 A 相同。

### 加權本身的效果：對 `beam-nobias` 成對比較（round 2，量測）

- 目的：把加權與 beam 分開。對照組改成 `beam-nobias`（beam 4，λ=0），候選是同一份 round 2 JSONL，沒有重新解碼或調參。
- 工具：`taipo-asr score --compare beam-nobias:<條件>`，`MER_s2twp_filler`，成對 bootstrap 10,000 次、seed 2026；摘要 `git_commit` 為 `bfb34e5`（結果 JSONL 由 `567023a` 產生）；2026-11-24 約 01:15；MacBookPro18,3。

| 報告集 | 比較 | ΔMER | 95% CI | P(better) | 改善／持平／退步 | 加權本身已證明？ |
| --- | --- | --- | --- | --- | --- | --- |
| `ascend_mixed` | `beam-nobias → leak-oolex-100` | +0.17 pp | [+0.00, +0.38] | 0.967 | 7／342／1 | **否**：下界恰為 0（0.000000），不是 > 0 |
| `ascend_mixed` | `beam-nobias → leak-oolex-1000` | +0.12 pp | [−0.06, +0.30] | 0.885 | 6／342／2 | **否** |
| `common_voice_zh_tw` | `beam-nobias → leak-zh-10-A` | +0.58 pp | [+0.29, +0.91] | 1.000 | 13／287／0 | **是** |

- 結論：中文洩漏上界的加權收益已證明。英文詞庫外詞（OD1=A 實際能提供的詞）的加權收益在 `ascend_mixed` 未證明；閘門第 2 點的通過主要來自 beam 本身（`beam-nobias` 對 `greedy-frame4` +0.21 pp）。
- `common_voice_zh_tw` 上 `beam-nobias` 與 `greedy-frame4` 完全相同，所以這一列與對 `greedy-frame4` 的結果相同。

### 未決問題（round 2 後，需要 Owner）

1. **是否開始 Stage B**：閘門待 N；而且英文詞庫外詞的加權本身未證明（見上表），另有上面四項限制。
2. **Owner 字典規模 N**：N > 1,000 未量測；N=1,000 時第 3 點已在邊界。
3. **是否要求在全新資料上確認**：例如 Tier 2 或新的 Tier 1 子集，因為報告集已用兩次。
4. **Stage B 前處理**：Swift 是否要逐位元重現 kaldi-native-fbank（OD9-B）。

---

# Round 1（numpy fbank，λ=1.0；保留原文）

## 結論（round 1）

- **Round 1 的 Stage A → B 閘門：FAIL。**（Round 2 結果見上方。）
- 第 1 點（Q26）FAIL，而且與 Owner 字典規模 N 無關。自建 numpy 前處理與 sherpa-onnx 逐字相同只有 817/1,000。
- 第 3 點（干擾詞）在 N=100 與 N=1,000 都 FAIL。N=100 時 `ascend_mixed` 誤觸句 2.9%，超過 2%。N=1,000 時三個報告集 ΔMER 下界都低於 −0.3 pp。
- 第 2 點（`leak-oolex-N`）N=100 PASS，N=1,000 FAIL。第 4 點（中文不退步）PASS。
- 加權本身有效：英文洩漏上界 `leak-en-10` 在 `ascend_mixed` 改善 +2.22 pp（95% CI [+1.75, +2.71]）。問題是誤觸隨詞彙表變大而快速增加。
- 下一步需要 Owner 決定兩件事（見「未決問題」）：
  1. 是否核准 `kaldi-native-fbank`（已在 uv 快取）。不核准，第 1 點無法成立。
  2. Owner 字典規模 N。N 越大，第 2、3 點越難成立。

## 閘門判定（round 1）

| 閘門 | 條件 | N=100 | N=1,000 |
| --- | --- | --- | --- |
| 1（Q26） | `greedy-compat` 與 `greedy-sherpa` 三集逐字相同 1,000/1,000 | **FAIL**：817/1,000 | 同左 |
| 2 | `leak-oolex-N` 在 `ascend_mixed`：ΔMER 95% CI 下界 > 0，且 `en_term_oov_or_split` 下降 | **PASS**：[+0.37, +1.13]；350 → 326 | **FAIL**：[−0.31, +0.50]；350 → 339 |
| 3 | `distract-N` 在三個報告集：ΔMER 下界 ≥ −0.3 pp，且誤觸句 ≤ 2% | **FAIL**：下界 −0.06／0.00／−0.04 都成立；誤觸句 2.9%／0.0%／0.8%，`ascend_mixed` 不成立 | **FAIL**：下界 −0.70／−0.43／−0.48；誤觸句 12.6%／1.0%／6.4% |
| 4 | `leak-zh-10` 在 `common_voice_zh_tw`：ΔMER 下界 ≥ −0.3 pp | **PASS**：OD7 A [+0.96, +2.01] | 不依 N |
| 5 | n-gram（非閘門） | 未執行：OD10-A 語料沒有 n-gram 資料 | 同左 |

- 第 3 點的三個數字依序是 `ascend_mixed`、`common_voice_zh_tw`、`ascend_test` 報告集。
- 第 3 點逐集判定。三集合併是 12/900 = 1.3%，會通過。但 `ascend_test` 報告集有 99 句與 `ascend_mixed` 是同一音檔，合併會重複計數。CI 也是逐集算，所以本報告逐集判定。見未決問題 4。
- 第 2、3 點的 N 應是 Owner 字典規模。Owner 尚未提供 N（Spec 032 OD2），所以只報 N ∈ {100, 1,000}。N < 100 未量測。
- 整體判定 FAIL 是確定的：第 1 點與 N 無關。

## 量測環境

- 機器：MacBookPro18,3（M1 Pro），macOS 26.3.0。
- 時間：2026-11-24 00:13–00:50（Asia/Taipei）。
- load average（`uptime`，1 分鐘）：greedy 全量 9.7–12.3；調參 18.9–26.6；報告集 10.2–18.8。同機有其他 agent 在 build，所以耗時數字偏悲觀。
- 程式：
  - 報告集解碼與詞彙表在 commit `f42145c`（本 Stage A 腳本）。greedy 全量（Q26）與調參在 `f42145c` 之前的工作樹執行；當時 `frontend.py`、`decoder.py`、`run.py` 的解碼路徑與 `f42145c` 相同（之後只加了條件名稱後綴與英文拆法選項）。
  - `taipo-asr score` 摘要記錄的 `git_commit` 是 `8110871`：計分期間另一位 agent commit 了 Spec 030 Z14。該 commit 沒有改 `scripts/asr/ctc_bias/`、`Sources/TaipoSpeech/`、`Sources/taipo-asr/`。
  - `git_dirty=true`：工作樹有一個不可 commit 的 untracked 檔（`docs/research/vcore-fable-sherpa-onnx-independent-review.md`）。
  - 計分 binary：`.build/release/taipo-asr`，SHA-256 前 16 碼 `23fe80cf49bce7b9`，整個 Stage A 不變。沒有執行 `swift build`／`swift test`。
- Python：`uv run --offline`，CPython 3.12，`onnxruntime` 1.32.0、`numpy` 2.5.5；對照用 `sherpa-onnx` 2.0.3。s2twp 用 repo 既有的 `scripts/asr/s2twp.py`（`opencc` 1.4.2，快取既有，與 `taipo-asr score` 相同）。沒有安裝新套件。我執行的 `uv run` 都帶 `--offline`；`taipo-asr score` 內部呼叫的 `uv run scripts/asr/s2twp.py` 沒有帶 `--offline`，推論全部命中快取（未驗證網路流量）。
- 模型：`~/Library/Application Support/Taipo/models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09/model.int8.onnx`；ORT 4 執行緒；`language=3`、`text_norm=14`。
- 語料：Tier 1 三個資料集。建立評測目錄後先以 `taipo-asr manifest --verify-manifest` 驗證一次 SHA-256；之後完整集的每次 `taipo-asr score` 都帶 `--verify-manifest`。`run.py` 本身不驗 manifest。
  - `ascend_mixed` n=350，`corpus_sha256` `830ceef7…f282`；
  - `common_voice_zh_tw` n=300，`c0ab2c79…b2be8`；
  - `ascend_test` n=350，`519e1cbb…49b8`。
  - 調參子集與 `ascend_test` 報告集是 `ascend_test` 的子集，`taipo-asr` 無法對子集驗 manifest。驗完整集後以 `subset-of:<corpus_sha256>` 記錄。
- 計分：`taipo-asr score --tier public_tier1 --compare greedy-frame4:<條件>`，`MER_s2twp_filler`，成對 bootstrap 10,000 次、seed 2026。ΔMER = 對照 − 條件，正值代表改善。
- 計分正向對照：凍結的 `sensevoice-int8-zh` 結果在鏡像目錄重新計分，重現 15.69%（0.156859）與五類錯誤計數，與 Exp 2 相同。
- 本報告不含任何句子或轉錄文字。JSONL、詞彙表、log 都在 session scratchpad（git 工作樹外）。
- 每個條件在報告集只跑一次（1 輪，無暖機輪）。耗時是同一份 logits 上每句的成對差，只列不判。

## 1. Q26：前處理重現（量測）

| 資料集 | `greedy-compat` = `greedy-sherpa` | `greedy-frame4` ≠ `greedy-sherpa` | `greedy-frame4` ≠ `greedy-compat` |
| --- | --- | --- | --- |
| `ascend_mixed` | 236/350 | 115 | 14 |
| `common_voice_zh_tw` | 291/300 | 12 | 5 |
| `ascend_test` | 290/350 | 66 | 16 |
| 合計 | **817/1,000** | 193 | 35 |

- 前處理是 numpy 版 fbank（照 sherpa-onnx v2.0.3 的選項）→ LFR（左補 3 格、右補最後一格）→ CMVN → ORT。核准清單沒有 `kaldi-native-fbank`，所以沒有使用它。Exp 3-B 用它得到 200/200。
- 定位（`ascend_mixed` 前 60 句，對 Python `sherpa-onnx` 2.0.3 的 `result.tokens`）：43 句相同，2 句是 sherpa 丟掉第一個正文 token，2 句是 `greedy-frame4` 相同，13 句正文 token 不同，位置分散，長度差 ±1–2。所以差異不只在第 0–3 格標籤。
- 敏感度（`ascend_mixed` 前 40 句）：特徵加 1e-7 到 1e-3 的高斯雜訊，token 序列改變 6–11 句，不隨雜訊大小變多。同一特徵重跑 40/40 相同。這個實驗比的是含 4 個標籤 token 的完整序列。
- 本節的定位、敏感度與 float32 變體數字來自未 commit 的 scratch 診斷腳本（session scratchpad），只作為說明，不是 committed 指令的輸出。
- 推論（未驗證）：int8 動態量化讓輸出對特徵末位誤差呈不連續反應，所以 float 運算順序不同就會改變約兩成句子。要驗證需要 kaldi-native-fbank 的參考特徵。
- 佐證（不是閘門）：`greedy-sherpa → greedy-compat` 的 ΔMER 三集 CI 都含 0：`ascend_mixed` −0.02 [−0.36, +0.32]；`common_voice_zh_tw` +0.18 [−0.05, +0.44]；`ascend_test` +0.20 [−0.22, +0.62]。差異沒有方向性。
- 試過 float32 運算與循序累加的 fbank 變體：60 句中 42 句相同，沒有改善。

### sherpa-onnx 丟 token 缺陷的修正效果（量測）

| 資料集 | `greedy-compat → greedy-frame4`（同一份 logits） | `greedy-sherpa → greedy-frame4`（含前處理差異） |
| --- | --- | --- |
| `ascend_mixed` | +0.12 pp [+0.02, +0.23] | +0.10 pp [−0.24, +0.43] |
| `common_voice_zh_tw` | +0.22 pp [+0.04, +0.44] | +0.40 pp [+0.13, +0.70] |
| `ascend_test`（全 350） | +0.39 pp [+0.19, +0.63] | +0.59 pp [+0.13, +1.07] |
| `ascend_test` 報告集 | +0.31 pp [+0.12, +0.55] | +0.43 pp [−0.04, +0.93] |

- 同一份 logits 上，從第 4 格解碼在四個集合都有可證明的改善（35 句不同）。

## 2. 調參（只用調參子集，量測）

- 調參子集：`ascend_test` 中 WAV SHA-256 不在 `ascend_mixed` manifest 的句子共 251 句，取檔案行序前 100 句。報告集是其餘 250 句。
- 目標：`leak-oolex-100`、`leak-oolex-1000`、`distract-100`、`distract-1000` 四個條件 `MER_s2twp_filler` 的平均。spec 只寫「MER 最低」，沒有指定條件。選這四個是因為它們是閘門第 2、3 點的條件。
- `greedy-frame4` 在調參子集的 MER 是 27.99%。

| λ | beam 4 | beam 8 |
| --- | --- | --- |
| 1.0 | **27.99%** | 27.99% |
| 1.5 | 28.04% | 28.19% |
| 2.0 | 28.35% | 28.55% |
| 3.0 | 29.16% | 29.36% |

- 選定 λ=1.0、beam=4（與 beam=8 同分，取較小者）、top-k=16。
- λ=1.0 在格點下緣，而且目標值等於 greedy。較小的 λ 可能較好，但格點由 spec 指定，本報告不擴大格點。見未決問題 3。
- OD7（同一子集，λ=1.0、beam=4，`leak-zh-10`）：A +0.20 pp [−0.69, +1.10]、B +0.00 pp [−0.84, +0.83]、C 與 A 相同。選 A。
- 報告集只跑一次；看到報告集結果後沒有改任何參數。

## 3. 報告集結果（量測）

- 欄位：`MER_s2twp_filler`；ΔMER 與 95% CI（pp）；`P(better)`；改善／持平／退步句數；`en_oov` = `en_term_oov_or_split`；`zh_h` = `zh_homophone_or_near`。
- gold 命中：詞彙表中出現在參考文本的詞，在輸出中出現的次數（s2twp 後比對；英文不分大小寫、以字母邊界比對）。
- 誤觸：干擾詞出現在加權輸出，但不在參考文本、也不在 `greedy-frame4` 輸出。
- 所有 `leak-*` 都是**洩漏上界**，不是預期收益。
- 參數：λ=1.0、beam=4、top-k=16、OD7=A（`leak-zh-10-B`／`-C` 除外）、英文只用大寫 token 拆詞（`-anysplit` 除外）。

### ascend_mixed（n=350）

| 條件 | MER | ΔMER | 95% CI | P(better) | 改善／持平／退步 | en_oov | zh_h | gold 命中（greedy→條件） | 誤觸句 | 誤觸詞 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `greedy-frame4`（對照） | 15.59% | — | — | — | — | 350 | 167 | — | — | — |
| `beam-nobias` | 15.34% | +0.25 | [+0.02, +0.50] | 0.983 | 17／325／8 | 339 | 168 | — | — | — |
| `distract-100` | 15.38% | +0.21 | [−0.06, +0.48] | 0.933 | 20／319／11 | 342 | 169 | — | 10（2.9%） | 10 |
| `distract-1000` | 15.92% | −0.33 | [−0.70, +0.02] | 0.031 | 21／298／31 | 352 | 176 | — | 44（12.6%） | 53 |
| `leak-en-10` | 13.37% | +2.22 | [+1.75, +2.71] | 1.000 | 93／252／5 | 254 | 163 | 454→556（350 句） | 0 | 0 |
| `leak-en-10-anysplit` | 15.34% | +0.25 | [+0.02, +0.50] | 0.983 | 17／325／8 | 339 | 168 | 454→463（350 句） | 0 | 0 |
| `leak-zh-10-A` | 14.99% | +0.60 | [+0.32, +0.89] | 1.000 | 32／311／7 | 339 | 151 | 5→21（67 句） | 1（0.3%） | 1 |
| `leak-zh-10-B` | 15.16% | +0.42 | [+0.16, +0.70] | 1.000 | 25／317／8 | 339 | 160 | 5→14（67 句） | 1（0.3%） | 1 |
| `leak-zh-10-C` | 14.99% | +0.60 | [+0.32, +0.89] | 1.000 | 32／311／7 | 339 | 151 | 5→21（67 句） | 1（0.3%） | 1 |
| `leak-mixed-100` | 13.04% | +2.55 | [+2.03, +3.10] | 1.000 | 104／240／6 | 254 | 150 | 459→574（350 句） | 8（2.3%） | 8 |
| `leak-mixed-1000` | 13.83% | +1.76 | [+1.25, +2.27] | 1.000 | 91／241／18 | 269 | 164 | 461→561（350 句） | 37（10.6%） | 45 |
| `leak-oolex-100` | 14.86% | +0.73 | [+0.37, +1.13] | 1.000 | 34／305／11 | 326 | 168 | 35→50（58 句） | 9（2.6%） | 9 |
| `leak-oolex-1000` | 15.49% | +0.10 | [−0.31, +0.50] | 0.658 | 30／292／28 | 339 | 175 | 37→49（58 句） | 42（12.0%） | 51 |

### common_voice_zh_tw（n=300）

| 條件 | MER | ΔMER | 95% CI | P(better) | 改善／持平／退步 | en_oov | zh_h | gold 命中（greedy→條件） | 誤觸句 | 誤觸詞 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `greedy-frame4`（對照） | 8.49% | — | — | — | — | 0 | 182 | — | — | — |
| `beam-nobias` | 8.49% | +0.00 | [+0.00, +0.00] | 0.000 | 0／300／0 | 0 | 182 | — | — | — |
| `distract-100` | 8.49% | +0.00 | [+0.00, +0.00] | 0.000 | 0／300／0 | 0 | 182 | — | 0（0.0%） | 0 |
| `distract-1000` | 8.66% | −0.18 | [−0.43, +0.00] | 0.000 | 0／297／3 | 0 | 185 | — | 3（1.0%） | 3 |
| `leak-en-10` | 8.49% | +0.00 | [+0.00, +0.00] | 0.000 | 0／300／0 | 0 | 182 | 無英文 | 0 | 0 |
| `leak-zh-10-A` | 7.02% | +1.47 | [+0.96, +2.01] | 1.000 | 30／270／0 | 0 | 149 | 0→31（81 句） | 0 | 0 |
| `leak-zh-10-B` | 7.77% | +0.71 | [+0.36, +1.13] | 1.000 | 14／286／0 | 0 | 166 | 0→15（81 句） | 0 | 0 |
| `leak-zh-10-C` | 7.02% | +1.47 | [+0.96, +2.01] | 1.000 | 30／270／0 | 0 | 149 | 0→31（81 句） | 0 | 0 |
| `leak-mixed-100` | 7.02% | +1.47 | [+0.96, +2.01] | 1.000 | 30／270／0 | 0 | 149 | 0→31（81 句） | 0 | 0 |
| `leak-mixed-1000` | 7.29% | +1.20 | [+0.66, +1.76] | 1.000 | 27／271／2 | 0 | 154 | 0→29（81 句） | 3（1.0%） | 3 |
| `leak-oolex-100` | 8.49% | +0.00 | [+0.00, +0.00] | 0.000 | 0／300／0 | 0 | 182 | 0 句有 gold | 0 | 0 |
| `leak-oolex-1000` | 8.66% | −0.18 | [−0.43, +0.00] | 0.000 | 0／297／3 | 0 | 185 | 0 句有 gold | 3（1.0%） | 3 |

- `leak-en-10-anysplit` 與 `leak-en-10` 相同（此集沒有英文）。

### ascend_test 報告集（n=250）

| 條件 | MER | ΔMER | 95% CI | P(better) | 改善／持平／退步 | en_oov | zh_h | gold 命中（greedy→條件） | 誤觸句 | 誤觸詞 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `greedy-frame4`（對照） | 14.60% | — | — | — | — | 147 | 71 | — | — | — |
| `beam-nobias` | 14.45% | +0.16 | [+0.00, +0.36] | 0.934 | 5／244／1 | 146 | 71 | — | — | — |
| `distract-100` | 14.45% | +0.16 | [−0.04, +0.38] | 0.899 | 6／242／2 | 146 | 70 | — | 2（0.8%） | 2 |
| `distract-1000` | 14.72% | −0.12 | [−0.48, +0.23] | 0.221 | 7／235／8 | 151 | 73 | — | 16（6.4%） | 21 |
| `leak-en-10` | 12.61% | +1.99 | [+1.33, +2.81] | 1.000 | 38／212／0 | 107 | 71 | 215→259（123 句） | 1（0.4%） | 1 |
| `leak-en-10-anysplit` | 14.45% | +0.16 | [+0.00, +0.36] | 0.934 | 5／244／1 | 146 | 71 | 215→217（123 句） | 0 | 0 |
| `leak-zh-10-A` | 14.10% | +0.51 | [+0.23, +0.81] | 1.000 | 14／235／1 | 146 | 60 | 1→10（36 句） | 0 | 0 |
| `leak-zh-10-B` | 14.33% | +0.27 | [+0.07, +0.51] | 0.992 | 8／241／1 | 146 | 67 | 1→3（36 句） | 0 | 0 |
| `leak-zh-10-C` | 14.10% | +0.51 | [+0.23, +0.81] | 1.000 | 14／235／1 | 146 | 60 | 1→10（36 句） | 0 | 0 |
| `leak-mixed-100` | 12.26% | +2.34 | [+1.62, +3.20] | 1.000 | 46／203／1 | 105 | 61 | 216→270（141 句） | 2（0.8%） | 2 |
| `leak-mixed-1000` | 12.65% | +1.95 | [+1.23, +2.80] | 1.000 | 43／203／4 | 114 | 64 | 217→265（141 句） | 15（6.0%） | 20 |
| `leak-oolex-100` | 14.21% | +0.39 | [+0.08, +0.75] | 0.991 | 9／239／2 | 143 | 70 | 19→22（23 句） | 2（0.8%） | 2 |
| `leak-oolex-1000` | 14.60% | +0.00 | [−0.42, +0.42] | 0.462 | 9／232／9 | 149 | 73 | 20→21（23 句） | 16（6.4%） | 21 |

### 五類錯誤計數（`taipo-asr score` 的 `error_breakdown`）

- 欄位依序：`simplified_residual`／`zh_homophone_or_near`／`en_term_oov_or_split`／`omission_or_truncation`／`insertion_or_filler_miss`。

| 條件 | `ascend_mixed` | `common_voice_zh_tw` | `ascend_test` 報告集 |
| --- | --- | --- | --- |
| `greedy-frame4` | 1167／167／350／156／135 | 631／182／0／5／4 | 637／71／147／106／50 |
| `beam-nobias` | 1166／168／339／155／133 | 631／182／0／5／4 | 637／71／146／103／50 |
| `distract-100` | 1164／169／342／153／133 | 631／182／0／5／4 | 637／70／146／104／50 |
| `distract-1000` | 1163／176／352／146／151 | 630／185／0／5／5 | 637／73／151／101／52 |
| `leak-en-10` | 1165／163／254／154／122 | 631／182／0／5／4 | 637／71／107／99／46 |
| `leak-en-10-anysplit` | 1166／168／339／155／133 | 631／182／0／5／4 | 637／71／146／103／50 |
| `leak-zh-10-A` | 1172／151／339／153／134 | 642／149／0／5／4 | 641／60／146／104／51 |
| `leak-zh-10-B` | 1166／160／339／154／133 | 631／166／0／5／4 | 637／67／146／104／50 |
| `leak-zh-10-C` | 1172／151／339／153／134 | 642／149／0／5／4 | 641／60／146／104／51 |
| `leak-mixed-100` | 1169／150／254／150／122 | 642／149／0／5／4 | 641／61／105／101／47 |
| `leak-mixed-1000` | 1166／164／269／144／140 | 640／154／0／5／5 | 641／64／114／97／49 |
| `leak-oolex-100` | 1164／168／326／154／122 | 631／182／0／5／4 | 637／70／143／104／47 |
| `leak-oolex-1000` | 1163／175／339／147／142 | 630／185／0／5／5 | 637／73／149／101／51 |

### 判讀

- **beam 本身有小幅收益**：`beam-nobias` 在 `ascend_mixed` +0.25 pp。所以 `leak-oolex-100` 的 +0.73 pp 中，約 +0.25 pp 來自 beam，不是加權。
- **誤觸來自加分，不是 beam**：同一份干擾詞清單下，`beam-nobias` 輸出的誤觸句是 0（`ascend_mixed` N=100）與 1（N=1,000）。`distract-100` 的 10 句都來自加分。
- **詞彙表越大越差**：N 從 100 到 1,000，`ascend_mixed` 的 `leak-oolex` 從 +0.73 pp 掉到 +0.10 pp，`distract` 從 +0.21 pp 掉到 −0.33 pp，誤觸句從 2.9% 升到 12.6%。
- **OD1=A 的實際可用範圍小**：`ascend_mixed` 只有 58/350 句含詞庫外英文詞。中文洩漏詞以詞庫最長匹配切出，本來就在詞庫內，所以 `leak-oolex` 的中文部分恆為空（三集 0 詞）。這是 OD1=A 的結構限制，不是程式錯誤。
- **中文加權有效**：`leak-zh-10-A` 在 `common_voice_zh_tw` +1.47 pp、`zh_h` 182 → 149。OD7 A（繁轉簡後對簡體 token 加分）明顯優於 B（直接用繁體 token）。

## 4. 英文大小寫來源與斷詞覆蓋率（量測，FC11、FC12）

- `greedy-frame4` 在 `ascend_mixed`＋`ascend_test` 輸出的英文字母 token：大寫 5,369 個、小寫 0 個。結論：大寫來自模型本身，不是 sherpa-onnx 後處理。
- `tokens.txt` 中純大寫英文 token 189 個（144 個以 `▁` 開頭，最長 6 個字母；不含 `<|…|>` 標籤 token），純小寫 7,878 個，與 spec Evidence 8 相同。
- 斷詞覆蓋率（`greedy-frame4` 正確輸出某 gold 英文詞的 (句, 詞) 對）：

| 拆法 | 調參子集（60 對） | 兩個 ascend 全集（695 對） |
| --- | --- | --- |
| 字面讀法：對全部 token 不分大小寫最長匹配 | 0/60 | 0/695（忽略大小寫比 pieces：49/695） |
| 只用大寫 token 最長匹配 | **56/60（93%）** | 682/695（98.1%） |

- 字面拆法低於 80%，依 OD8 應改用多種拆法。本報告改為「只用大寫 token 最長匹配」，覆蓋率已高於 80%，所以沒有啟用 OD8-B。
- 這個決定先在含報告集句子的統計上看到，事後以調參子集單獨重算確認（56/60）。決定不依賴報告集，但順序須揭露（FC14）。
- 佐證：`leak-en-10-anysplit`（字面拆法）輸出與 `beam-nobias` 完全相同，gold 命中只多 9（`ascend_mixed`）。小寫 token 的機率幾乎為 0，加分無效。
- 大寫拆法下，1,312 個 gold 英文詞中 1,302 個可拆。`leak-en-10` 跳過的詞：`ascend_mixed` 50、`ascend_test` 報告集 30（含數字、撇號等無大寫 token 的詞）。

## 5. OD7 中文詞轉 token（量測）

- 範圍：所有 `leak-zh-10` 與 `distract-1000` 中的中文詞，共 1,277 個。
- A（繁 → 簡，反查內嵌的 OpenCC `STCharacters`／`TWVariants`）：1,270 個每字都有 token；繁 → 簡 → `s2twp` 還原原詞 1,262/1,277（98.8%）。
- B（直接用繁體 token）：1,276 個每字都有 token。
- C（A 與 B 都進字典樹）：結果與 A 完全相同（三集）。
- 結果：A 與 C 在三集都優於 B（`common_voice_zh_tw` +1.47 vs +0.71 pp）。建議 OD7 選 A。

## 6. Python 解碼耗時（量測，僅報告，不是閘門）

- 定義：同一份 logits 上，加權解碼（含 log-softmax）減 greedy 解碼，每句成對差，單位 ms，1 輪。
- 這是 Python 參考實作，不代表 Swift。FC6 的 5 ms 預算在 Stage B 量（Q30）。

| 報告集 | 條件 | p50 | p95 | max | 最長格數 |
| --- | --- | --- | --- | --- | --- |
| `ascend_mixed` | `beam-nobias` | 12.4 | 34.1 | 95.8 | 202 |
| `ascend_mixed` | `leak-oolex-100` | 12.8 | 31.9 | 64.9 | 202 |
| `ascend_mixed` | `distract-1000` | 14.0 | 35.6 | 78.5 | 202 |
| `common_voice_zh_tw` | `distract-1000` | 15.4 | 27.2 | 73.2 | 167 |
| `ascend_test` 報告集 | `distract-1000` | 8.0 | 31.3 | 44.0 | 191 |

- 推論：耗時主要來自 beam 本身（`beam-nobias` 與加權條件相近），詞彙表從 100 到 1,000 只多約 1–2 ms（Python）。

## 7. n-gram 條件

- `ngram`、`ngram-distract-N`、`ngram-leak-oolex-N`：**未執行：OD10-A 語料沒有 n-gram 資料**（not run: OD10-A corpus has no n-gram data）。
- 原因：Taipo 詞庫 `zh.tsv` 只有單詞與權重，沒有詞序列，無法訓練 3-gram（主 session 2026-11-24 決定，見 `vcore-no-llm-on-device-plan-2026-11-24.md`）。依決定，沒有用 Tier 1／Tier 2 參考文本或其他來源訓練。
- n-gram 不是閘門條件（閘門第 5 點），不影響判定。

## 8. 與 spec 的偏離與 Stage A 自行決定的細節

1. **fbank 用 numpy 實作**：`kaldi-native-fbank` 不在核准清單。這是 Q26 失敗的直接原因（第 1 節）。fbank 集中在 `scripts/asr/ctc_bias/frontend.py` 的 `fbank()`；若核准，只需換這一個函式。
2. **英文只用大寫 token 拆詞**：Behavior 7 字面是「對 `tokens.txt` 不分大小寫最長匹配」。字面讀法覆蓋率 0%（第 4 節）。
3. **根節點延續 token 剪枝**：top-k 以外的詞首 token，只有在 `logp + λ ≥ 該格第 k 名 logp` 時才展開。非根節點的延續 token 不剪枝。
4. **詞是更長詞的前綴時**：完成短詞時保留分數，狀態留在該節點繼續比對長詞；之後離開只扣回長詞多出的部分。
5. **句尾扣回**：解碼結束時仍在詞中間的前綴，扣回該詞已加的分數。
6. **調參目標**：四個閘門條件 MER 平均（第 2 節）。
7. **干擾詞池跨三個資料集**：英文 488 個、中文 2–4 字詞 1,277 個，排除本句參考文本中出現的詞。每句一份 shuffle 清單（seed 2026，鍵 `id|mix`），N=100 是 N=1,000 的前綴。`leak-en-10`／`leak-zh-10` 各自從英文／中文池取 10 個。
8. **shuffle 實作**：SplitMix64 與 FNV-1a 種子照 Exp 3，但 Fisher–Yates 取餘數，與 Swift `shuffle(using:)` 不逐位元相同。
9. **case file 位置**：合成 logits case file 放在 `scripts/asr/ctc_bias/ctc-bias-cases.json`，不是 spec 預定的 `Tests/TaipoVoiceTests/Cases/ctc-bias-cases.json`。本任務的 commit 範圍只有腳本與報告，且不能執行 Swift 檢查。
10. **OD6 實作**：`zh_homophone_or_near` 位置用 Python 移植的 `ErrorBreakdown.classify` 回溯取得。移植版三集的 `zh_homophone_or_near`、`en_term_oov_or_split`、`omission_or_truncation` 計數與 `taipo-asr score` 完全相同（167／350／156、182／0／5、95／198／157）。
11. **`opencc` 的直接使用**：`opencc` 不在核准的四個套件內。經 `taipo-asr score` 使用是 spec 指定的計分路徑。另外，`build_vocab.py`（OD6 需要 s2twp 後的對齊）與 `aggregate.py`（gold 命中與誤觸的 s2twp 比對）經 `textnorm.s2twp` 直接呼叫同一支 `scripts/asr/s2twp.py`。這是我的選擇，套件與版本與計分器相同，已在快取。
12. **報告檔名**：任務指定 `vcore-spec032-stageA-report-2026-11-24.md`，不是 spec 的 `vcore-exp4-ctc-bias-report-<date>.md`。

## 9. Q35 摘要

- 每個條件的 `taipo-asr` 摘要 JSON 都由 `taipo-asr` 寫出，並經其內建 `PrivacyScanner` 檢查（報告集 39 份、調參子集 36 份、對照 13 份）。
- 另有一份聚合 JSON，補上條件名、詞彙表大小、seed、λ、beam 寬、top-k、OD7、英文拆法、`git_commit`、`git_dirty`、`corpus_sha256`、`tier`。它只含數字與條件名，但沒有經過 Swift `PrivacyScanner`（Stage A 不執行 Swift）。所以 Q35 是部分達成。
- 聚合 JSON 中 `beam-nobias` 的 λ 記為 0。

## 10. 未決問題（需要 Owner）

1. **`kaldi-native-fbank` 核准**：它已在 uv 快取，不需要下載。核准後用凍結參數全量重跑。logits 會變，本報告所有數字都會變動。不核准時，第 1 點無法以 Python 成立。
2. **Owner 字典規模 N**：本報告只有 N ∈ {100, 1,000}。N ≥ 100 時第 3 點已不成立；N 介於 100 與 1,000 之間時第 2 點也可能不成立。
3. **λ 格點下緣**：λ=1.0 是格點最小值，調參目標等於 greedy。是否允許擴大格點（例如 λ < 1）或改為「只對詞庫外詞加權、並對每詞限制加分次數」，需 Owner 決定。未經決定前不重跑。
4. **第 3 點誤觸上限的判法**：逐集（本報告採用，FAIL）或合併（1.3%，但有 99 句重複音檔）。
5. **英文拆法偏離**：是否接受「只用大寫 token」取代 Behavior 7 字面讀法。
6. **case file 位置**：是否在 Stage B 移到 `Tests/TaipoVoiceTests/Cases/`。
7. **`opencc` 直接使用**：是否接受 Stage A 腳本直接呼叫 `scripts/asr/s2twp.py`（偏離第 11 點）。
8. **Stage B 風險（推論）**：若 int8 模型對特徵末位誤差的敏感度屬實，Accelerate 版 fbank 很難達成 Q29「1,000 句逐 token 相同」，OD9-A（容差 1e-4）可能不足。需要 kaldi-native-fbank 參考特徵才能確認。

## 重現

- 腳本：`scripts/asr/ctc_bias/`（commit `f42145c`；`aggregate.py`、`analyze_tokens.py` 與報告在 `e21cf43`；`analyze_tokens.py` 排除標籤 token、`score.py` 移除重試迴圈在下一個 commit，兩者不影響解碼與計分結果）。
- 解碼器自我測試：`uv run --offline scripts/asr/ctc_bias/test_decoder.py`（6 個合成 logits case＋狀態機 assert；拿掉「離開扣回」或「句尾扣回」時測試失敗，已實測）。
- 步驟（`EVAL` 是 git 工作樹外的目錄）：
  1. `python3 scripts/asr/ctc_bias/make_sets.py EVAL`
  2. `uv run --offline scripts/asr/ctc_bias/run.py --evaldir EVAL/<set> --conditions greedy-compat,greedy-frame4`
  3. `python3 scripts/asr/ctc_bias/build_vocab.py EVAL EVAL/../vocab.json`
  4. 調參：`run.py --evaldir EVAL/ascend_test_tune --vocab … --conditions leak-oolex-100,leak-oolex-1000,distract-100,distract-1000 --grid 1:4,1.5:4,2:4,3:4,1:8,1.5:8,2:8,3:8`
  5. 報告集：`run.py --evaldir EVAL/<set> --vocab … --conditions <全部條件> --lam 1.0 --beam 4 --topk 16 --od7 A`
  6. `python3 scripts/asr/ctc_bias/score.py EVAL/<set> SUMMARIES greedy-frame4 <條件…>`
  7. `aggregate.py`、`analyze_tokens.py`
- 執行時設 `PYTHONDONTWRITEBYTECODE=1`，避免在 repo 內產生 `__pycache__`。
