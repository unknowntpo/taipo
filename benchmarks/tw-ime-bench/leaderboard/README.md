# TW-IME-Bench `v0.1-alpha` Leaderboard & Reference Baselines

**繁體中文（台灣注音輸入法公開評測基準排行榜與參考基線）** · **Track A (`A_headless_cli`) — `public_dev` (`D1`–`D4`, 252 sentences)**

> [!NOTE]
> 所有百分比皆已明確標註指標定義；不同軌道（`Track A` 無頭 CLI 與 `Track B` 原生 GUI 按鍵重播）絕不混排。
> All percentages are explicitly labeled by metric definition. Track A (`A_headless_cli`) and Track B (`B_macos_gui_replay`) are reported separately and never pooled.

---

## 評測環境與公平性揭露 / Evaluation Environment & Fairness Disclosure

| 欄位 / Field | `taipo-key2text-v1` | `taipo-key2text-v2.0` |
|---|---|---|
| **提交檔案 / Submission JSON** | [`taipo-key2text-v1.json`](submissions/taipo-key2text-v1.json) | [`taipo-key2text-v2.0.json`](submissions/taipo-key2text-v2.0.json) |
| **軌道 / Track** | `A_headless_cli` (`cli_taipo.py`) | `A_headless_cli` (`cli_taipo.py`) |
| **網路狀態 / Network** | `offline_only` | `offline_only` |
| **個人詞庫隔離 / User Dict State** | `clean_empty` (`--user-dict /tmp/nonexistent-taipo-dict.json`) | `clean_empty` (`--user-dict /tmp/nonexistent-taipo-dict.json`) |
| **跨句前文 / Uses `left_context`** | `false` | `false` |
| **推論設定 / Decode Params** | `Beam=4` (`batched_b4`), `--space-fix`, `cpuOnly` | `Beam=4` (`batched_b4`), `--space-fix`, `cpuOnly` |
| **受測硬體 / Machine** | Apple M1 Pro, 32 GiB RAM, macOS 26.3 (`25D125`) | Apple M1 Pro, 32 GiB RAM, macOS 26.3 (`25D125`) |
| **系統負載 `load1` (量測前 → 後)** | `11.11 → 8.39` | `8.39 → 6.23` |
| **受測 Commit SHA** | `f53db81` | `f53db81` |
| **評分器簽章 / `scorer_sig`** | `0.1.0:1a50448a:9e37eaa5` | `0.1.0:1a50448a:9e37eaa5` |
| **防洩漏雜湊稽核 / Leak Audit** | Pending next training cycle (pre-existing checkpoint) | Pending next training cycle (pre-existing checkpoint) |

---

## 總覽對照表 / Overall Comparison (`D1`–`D4`, `N = 252`)

| 指標 / Metric | `Taipo Key2Text v1` | `Taipo Key2Text v2.0` | 差異 / Delta | 配對檢定 / Paired McNemar (`v2.0` vs `v1`) |
|---|---|---|---|---|
| **標準去邊界空白整句完全打對率** (`strict_norm` Top-1) | **60.32%** (`152/252`) | **82.54%** (`208/252`) | **+22.22 pp** | fixed `61`, broken `5`, net `+56`, **`p = 2.63e-13`** |
| **寬鬆異體字整句完全打對率** (`moe_lenient` Top-1) | **60.71%** (`153/252`) | **82.94%** (`209/252`) | **+22.22 pp** | fixed `61`, broken `5`, net `+56`, **`p = 2.63e-13`** |
| **嚴格原文整句完全打對率** (`strict_raw` Top-1) | **39.68%** (`100/252`) | **71.83%** (`181/252`) | **+32.14 pp** | fixed `87`, broken `6`, net `+81`, **`p = 1.65e-19`** |
| **前 4 候選命中率** (`strict_norm` Top-4) | **71.03%** (`179/252`) | **92.06%** (`232/252`) | **+21.03 pp** | fixed `55`, broken `2`, net `+53`, **`p = 2.30e-14`** |
| **字元準確率** (`CharAcc` micro, `1 - CER`) | **94.58%** | **98.20%** | **+3.62 pp** | — |
| **英文詞元完整保留率** (`EN_Intact`, case-sensitive) | **88.10%** (`185/210`) | **99.52%** (`209/210`) | **+11.43 pp** | — |
| **聲調數字／按鍵碼洩漏率** (`tone_digit_leak_rate`) | **15.48%** (`39/252`) | **1.59%** (`4/252`) | **-13.89 pp** | 註：v2.0 的 4 筆中 3 筆屬 D3 中英數字邊界無空白觸發，實質聲調洩漏僅 1/252 (`0.40%`) |

---

## 分維度成績表 / Per-Dimension Breakdown (`D1`–`D4`)

### 1. 標準與寬鬆整句完全打對率、前 4 候選命中率 (`strict_norm` / `moe_lenient` / `strict_raw` / `Top-4`)

| 維度 / Dimension (`N`) | 指標 / Metric | `v1` | `v2.0` | 差異 / Delta | 配對 McNemar (`fixed` / `broken`, `p-value`) |
|---|---|---|---|---|---|
| **D1 純台灣繁中與同音字** (`84`) | 標準去邊界空白整句完全打對率 (`strict_norm` Top-1) | 71.43% (`60/84`) | **78.57%** (`66/84`) | +7.14 pp | `8 / 2`, `p = 0.1094` |
| | 寬鬆異體字整句完全打對率 (`moe_lenient` Top-1) | 72.62% (`61/84`) | **78.57%** (`66/84`) | +5.95 pp | `7 / 2`, `p = 0.1797` |
| | 嚴格原文整句完全打對率 (`strict_raw` Top-1) | 71.43% (`60/84`) | **78.57%** (`66/84`) | +7.14 pp | `8 / 2`, `p = 0.1094` |
| | 前 4 候選命中率 (`strict_norm` Top-4) | 89.29% (`75/84`) | **92.86%** (`78/84`) | +3.57 pp | `3 / 0`, `p = 0.2500` |
| **D2 無縫中英混打** (`60`) | 標準去邊界空白整句完全打對率 (`strict_norm` Top-1) | 66.67% (`40/60`) | **83.33%** (`50/60`) | +16.67 pp | `12 / 2`, **`p = 0.0129`** |
| | 寬鬆異體字整句完全打對率 (`moe_lenient` Top-1) | 66.67% (`40/60`) | **83.33%** (`50/60`) | +16.67 pp | `12 / 2`, **`p = 0.0129`** |
| | 嚴格原文整句完全打對率 (`strict_raw` Top-1) | 5.00% (`3/60`) | **61.67%** (`37/60`) | +56.67 pp | `34 / 0`, **`p = 1.16e-10`** |
| | 前 4 候選命中率 (`strict_norm` Top-4) | 76.67% (`46/60`) | **88.33%** (`53/60`) | +11.67 pp | `8 / 1`, **`p = 0.0391`** |
| **D3 聲調空白／數字／撞鍵詞** (`36`) | 標準去邊界空白整句完全打對率 (`strict_norm` Top-1) | 11.11% (`4/36`) | **88.89%** (`32/36`) | +77.78 pp | `28 / 0`, **`p = 7.45e-09`** |
| | 寬鬆異體字整句完全打對率 (`moe_lenient` Top-1) | 11.11% (`4/36`) | **88.89%** (`32/36`) | +77.78 pp | `28 / 0`, **`p = 7.45e-09`** |
| | 嚴格原文整句完全打對率 (`strict_raw` Top-1) | 2.78% (`1/36`) | **63.89%** (`23/36`) | +61.11 pp | `23 / 1`, **`p = 2.98e-06`** |
| | 前 4 候選命中率 (`strict_norm` Top-4) | 13.89% (`5/36`) | **94.44%** (`34/36`) | +80.56 pp | `29 / 0`, **`p = 3.73e-09`** |
| **D4 肌肉記憶與打字容錯** (`72`) | 標準去邊界空白整句完全打對率 (`strict_norm` Top-1) | 66.67% (`48/72`) | **83.33%** (`60/72`) | +16.67 pp | `13 / 1`, **`p = 0.0018`** |
| | 寬鬆異體字整句完全打對率 (`moe_lenient` Top-1) | 66.67% (`48/72`) | **84.72%** (`61/72`) | +18.06 pp | `14 / 1`, **`p = 9.77e-04`** |
| | 嚴格原文整句完全打對率 (`strict_raw` Top-1) | 50.00% (`36/72`) | **76.39%** (`55/72`) | +26.39 pp | `22 / 3`, **`p = 1.57e-04`** |
| | 前 4 候選命中率 (`strict_norm` Top-4) | 73.61% (`53/72`) | **93.06%** (`67/72`) | +19.44 pp | `15 / 1`, **`p = 5.19e-04`** |

### 2. 細粒度診斷指標 / Fine-Grained Diagnostics (`CharAcc` / `EN_Intact` / `tone_digit_leak_rate`)

| 維度 / Dimension | `CharAcc` micro (`v1 → v2.0`) | 英文詞元完整保留率 `EN_Intact` (`v1 → v2.0`) | 聲調數字洩漏率 `tone_digit_leak_rate` (`v1 → v2.0`) |
|---|---|---|---|
| **D1** (`84`) | 97.93% → **98.36%** (+0.43 pp) | N/A (`0` tokens) | 0.00% → **0.00%** |
| **D2** (`60`) | 96.03% → **98.68%** (+2.65 pp) | 90.91% (`110/121`) → **99.17%** (`120/121`) | 1.67% (`1/60`) → **0.00%** (`0/60`) |
| **D3** (`36`) | 88.52% → **98.54%** (+10.02 pp) | 77.19% (`44/57`) → **100.00%** (`57/57`) | 83.33% (`30/36`) → **8.33%** (`3/36`*) |
| **D4** (`72`) | 87.44% → **95.97%** (+8.53 pp) | 96.88% (`31/32`) → **100.00%** (`32/32`) | 11.11% (`8/72`) → **1.39%** (`1/72`) |

> \* `v2.0` 在 D3 被評分器計入的 3 筆 `tone_digit_leak`（`HTTP 404錯誤`、`切換成4K`、`預計有300人`）皆已通過 `strict_norm` Top-1，僅因中英數字邊界未補空白導致數字緊貼中文字而觸發字元相鄰檢查；D3 實際聲調數字洩漏率為 `0.00%`（`0/36`），整套 252 句中僅 D4 `same_slot_overwrite` 有一筆實質聲調洩漏（`我們7`，`1/252 = 0.40%`）。

### 3. D4 成對平衡守門組 / Paired D4 Same-Slot Balance

| 模型 / Model | 同欄覆寫修復率 (`same_slot_overwrite` `strict_norm` Top-1) | 同欄覆寫 Top-4 命中率 | 成對英文守門組保留率 (`same_slot_en_guard` `EN_Intact`) | 英文誤觸發率 (`en_overtrigger_rate`) |
|---|---|---|---|---|
| `Taipo Key2Text v1` | 0.00% (`0/10`) | 10.00% (`1/10`) | 100.00% (`12/12`) | 0.00% |
| `Taipo Key2Text v2.0` | **80.00%** (`8/10`) | **100.00%** (`10/10`) | **100.00%** (`12/12`) | **0.00%** |

---

## D6 系統效率量測 / System Efficiency Footprint (`D1+D2`, 144 sentences, `cpuOnly`, `batched_b4`)

| 效率指標 / Efficiency Metric | `Taipo Key2Text v1` | `Taipo Key2Text v2.0` |
|---|---|---|
| 模型磁碟總體積 (`disk_mib`) | 41.21 MiB | 41.21 MiB |
| 冷啟動載入時間 (`cold_load_ms`) | 113.69 ms | 115.09 ms |
| 暖機整句延遲中位數 (`warm_p50_ms`) | 75.35 ms | 76.30 ms |
| 暖機整句延遲 P95 (`warm_p95_ms`) | 101.79 ms | 104.20 ms |
| 穩態實體記憶體 (`steady_phys_footprint_mib`) | 85.70 MiB | 86.03 MiB |
| 峰值實體記憶體 (`peak_phys_footprint_mib`) | 90.05 MiB | 87.00 MiB |
| 峰值 RSS (`peak_rss_mib`) | 161.84 MiB | 159.86 MiB |
| iOS 60 MiB 擴充套件適配 (`ios_60mib_eligible`) | `false` | `false` |

---

## 如何提交新基線 / Submitting a New Baseline

1. 透過 Track A 無頭轉接器（詳見 [`../spec/adapter-protocol.md`](../spec/adapter-protocol.md)）或 Track B 潔淨 macOS GUI 重播跑完 `datasets/v0.1/public_dev/d1..d4`。
2. 以 [`../scorer/metrics.py`](../scorer/metrics.py) 計算全指標並附上 `scorer_sig` 與完整 8 欄 `fairness_card`。
3. 確認提交檔案不含任何本機絕對路徑或個資，並通過 `scorer/validate.py` 與單元測試後，新增至 `leaderboard/submissions/<ime-version>.json`。
