# Taipo 工作線 F（`vcore-`）：實驗 0 淘汰測試與輕量串流前端盤點報告

## 1. COLLAB 登記與 Handoff 資訊

- **工作線名稱**：F 線 — macOS 語音主路徑／實驗 0 淘汰測試
- **Owner session（本執行緒）**：`mcp:launch:8538c74fad717247f64ed0a53096a8d3d6ec1481d73dab90c5d017db14cf14c5`
- **PM session**：`mcp:launch:42e91c9279f3869017df65e51ad6ffe88bbaf0137c645ba09fa8bfab994a8475`
- **Branch**：`exp/voice-core-exp0`
- **Worktree 絕對路徑**：`~/.t3/worktrees/taipo/exp-voice-core-exp0-1058798a985c21c2`（`$HOME` 相對展開，配合 `Spec 019` `public_leak_gate.py` 禁放 `/Users/<user>/` 規則）
- **檔名前綴**：`vcore-`
- **起點 commit SHA（`origin/main`）**：`2c1c83dd1d04ee18e55cd7c47278415bb83fe81e`
- **量測程式 commit SHAs**：
  - `9abd80d5c68ee03775e83c9095c630a82d4355d2`（新增 `ClefMini.PrefixCacheMode` 與 `taipo-bench exp0-decision` / `exp0-coresident`；通過 `swift test` 177 tests 與 `taipo-dev check-traceability` 162 IDs）
  - `a403ff18a8ca45ef27b0ed031d41779447f4270a`（於 `Sources/taipo-bench/main.swift` 補入 `--check-fidelity` 拆項 `DIFF_TOP` 診斷輸出；`ClefMini.swift` 邏輯未變；所有表列 Run 1–4 均以此 commit 之 Release `xcodebuild` 執行檔量測）
- **測試機台規格**：`MacBookPro18,3`、Apple M1 Pro、**32 GiB（`34,359,738,368` bytes）統一記憶體**（**注意：高於 F3 規劃之 16 GB 起步環境**）、macOS 26.3（Build `25D125`）、Swift `6.3.1`、Xcode `26.4.1`（`17E202`）
- **紅線遵守查核**：
  - 未修改 `pm/taipo` worktree（`~/.t3/worktrees/taipo/pm-taipo-8c60f1ca5b2bf994` 維持 clean）。
  - 未修改 `Spec 012` W5 測試、`docs/specs/012-voice-input/spec.md`、`MicrophoneRecorder.swift` 或 `Voice.swift` 之本機不存音檔註解。
  - 未讀取 `~/Library/Application Support/Taipo/user.json`、`private/` 或 `~/Library/Application Support/Taipo/asr-eval/`；未在 log 或 repo 寫入真實語音或辨識文字。
  - **未下載任何新模型或 Apple `SpeechTranscriber` `zh_TW` 語音資產**；未執行 `scripts/install-ime.sh`、未顯示可見視窗、未 push 或開 PR。

---

## 2. 實驗 0 淘汰判定總結（Elimination Verdict）

### 總判定：**實驗 0-A（決策核心）以階段性口徑過關；本機尚無 ≤ 350 MB 串流聲學模型，實驗 0-B 暫停等待 owner 核准下載候選模型（依硬規則不進入實驗 1–2）**

1. **決策核心 `Qwen3-0.6B-MLX-4bit`（32 MiB MLX cache + 前綴 KV cache 複用）【實測】**：
   - **延遲判定（通過實驗期參考目標 `p50 ≤ 300 ms / p95 ≤ 500 ms` 與終極目標 `p50 ≤ 150 ms / p95 ≤ 300 ms`）**：
     - 啟用跨呼叫 `persistent` 前綴 KV cache（`kvStep = 64`）後：
       - `eval-corpus.tsv`（`n = 1,058`，空上下文）：`p50` 從 **124.6 ms → 33.5 ms**（加速 **3.72×**），`p95` 從 **130.4 ms → 49.9 ms**（加速 **2.61×**）。
       - 合成中英混雜／語音滑動上下文（`varying-all`, `n = 100`）：`p50` 從 **255.3 ms → 92.7 ms**（加速 **2.75×**），`p95` 從 **372.2 ms → 121.4 ms**（加速 **3.07×**）。其中長段連續停頓（`varying-sliding`, `n = 50`）在未開 cache 時 `p50 = 277.7 ms / p95 = 392.4 ms / max = 467.8 ms`（已逼近實驗期上限並大幅超標終極目標）；開啟 `persistent` cache 後降至 **`p50 = 90.6 ms / p95 = 121.6 ms / max = 174.5 ms`**。
   - **記憶體判定（依 Q1 選項 B 階段性口徑留待實驗 0-B；但已實測確認終極 `≤ 500 MB` 整程序上限下現行 0.6B 不可終極留任）**：
     - 單獨載入 `Lexicon + Qwen3-0.6B-MLX-4bit`（`persistent`, `kvStep = 64`）：常駐 `phys_footprint` 為 **`433.0–461.6 MiB`（`454.0–484.1 MB`）**（`footprint -p` 顯示 `462 MB`，含 `IOAccelerator (graphics) 357 MB` + `MALLOC_SMALL 63 MB` + `MALLOC_LARGE 36 MB`）；`/usr/bin/time -l` 峰值 `peak memory footprint` 在 `corpus` 為 **`478.7 MiB`（`501.9 MB`）**（比未開 cache 的 `531.6 MiB / 557.4 MB` 反而**降低 52.9 MiB**）、在 `varying` 為 **`551.7 MiB`（`578.5 MB`）**（比未開 cache 的 `665.4 MiB / 697.8 MB` 降低 113.7 MiB）。
     - 透過將 `KVCacheSimple.step` 從預設 `256` 調降為 `64`，常駐 `mlx_active` 減少 `14.0 MiB`（`330.4 → 316.4 MiB`）、峰值 `peak memory footprint` 減少 `25.1 MiB`（`576.8 → 551.7 MiB`），且延遲毫無退化。
     - **關鍵結構結論**：即使單獨只放 `Qwen3-0.6B-MLX-4bit`，常駐已佔用 **454–484 MB**、峰值 **502–579 MB**；因此實驗 0–2 必須依 **Q1 選項 B（分項預算）** 續跑驗證，且未來產品化階段（Q7 選項 A 第二階段）**必須**將決策骨幹蒸餾／縮減至 ~100–250 MB 級別，才可能把「聲學前端 + 決策核心 + 詞庫 + runtime」整程序同時壓進終極 `≤ 500 MB` 上限。
2. **現行 `Breeze-ASR-25`（GGML）＋ `Qwen3-0.6B` 同框參考基線【實測，立刻淘汰 Breeze 作為 `< 500 MB` 目標前端】**：
   - `Qwen3-0.6B + Breeze q5_0`（磁碟 `1,030.7 MiB / 1,080.7 MB`）：同框常駐 `phys_footprint = 2,415.5 MiB`（`2,532.8 MB`），峰值 `2,440.3 MiB`（`2,558.8 MB`）；相較 `post-clef-only` 增量高達 **+1,953.2 MiB（+2,048.1 MB）**。
   - `Qwen3-0.6B + Breeze q4_0`（磁碟 `847.8 MiB / 888.9 MB`）：同框常駐 `phys_footprint = 2,211.0 MiB`（`2,318.4 MB`），峰值 `2,243.1 MiB`（`2,352.0 MB`）；增量仍達 **+1,758.0 MiB（+1,843.4 MB）**。
   - 此外觀察到 **RSS 嚴重低估 Metal／壓縮記憶體**：`Breeze q5_0` 同框時 `rss` 為 `2,005.5 MiB`，而 `phys_footprint` 高出 `410.0 MiB`（因系統壓縮記憶體達 `415.2 MiB` 且 GGML Metal buffer 計入 `untagged (VM_ALLOCATE) 1,841 MB`）。並實測得知 `whisper.cpp` 僅 KV（`self 83.89 MB + cross 251.66 MB + pad 7.86 MB`）與 compute buffers（`conv/encode/cross/decode` 合計 `335.35 MB`）就在權重外額外消耗約 **~910–920 MB** 執行期 footprint。
3. **本機輕量串流聲學前端缺口與停損門檻**：
   - 經盤點本機所有已快取模型與 macOS 26.3 系統資產，**目前本機不存在任何 `≤ 350 MB` 且支援中英夾雜（或繁中）串流的聲學模型**；`Apple SpeechTranscriber` 雖顯示 `isAvailable = true` 與支援 `zh_TW`，但本機僅預裝 `en_*`，`zh_TW` 呈現 `needsDownload = true`。
   - 依硬規則「下載任何新模型前必先回報候選清單請 owner 同意，且實驗 0 未完成前不進入實驗 1–2」，本工作線於此明確煞車停損，提交完整基線量測＋候選模型清單請 owner 拍板下載授權後，再補完**實驗 0-B（候選輕量聲學前端 + Qwen3-0.6B 同框 `phys_footprint` 實測）**。

---

## 3. 實驗 0 實測數據總表（全為 Release 建置實測）

> **單位說明**：同時並列二進位 **MiB**（`1,048,576 B`，蘋果 `mach_task_basic_info` / `task_vm_info` 換算）與十進位 **MB**（`1,000,000 B`）；`/usr/bin/footprint` 輸出本身標示以 16 KB page 計為 `MB`（對應 `MiB` 數值）。
> **百分位定義**：`taipo-bench` 採 nearest-rank（`index = ceil(n × p / 100) − 1`）。

### 3.1 `eval-corpus.tsv` 決策基準（`n = 1,058` 歧義題 / 共 `1,508` 題，`context = ""`，32 MiB MLX cache，commit `a403ff1`）【實測】

| 項目 / Cache 模式 | 量測時間 (CST) | Load / CPU Idle | 載入 (ms) | p50 (ms) | p95 (ms) | p99 / max (ms) | `zh-typo` 正確率 (λ=0.25 / 0.5 / 1 / 2 / 4) | 結束常駐 `phys_footprint` (`task_vm_info`) | 峰值 `peak memory footprint` (`/usr/bin/time -l`) | Max RSS (`/usr/bin/time -l`) | 總牆鐘時間 |
|---|---|---|---|---|---|---|---|---|---|---|---|
| `none` (`cache: nil`) | 2026-11-23 11:44:30 | load `8.26 20.96 31.66`, `70.45%` idle | 569.0 | **124.6** | **130.4** | 198.1 / 1798.5 | 64.3% / 74.6% / 86.3% / **86.2%** / 82.2% | 416.0 MiB (436.2 MB) | **531.6 MiB** (557.4 MB / 557,370,240 B) | 474.4 MiB (497.5 MB) | 135.85 s |
| `perCall` (`kvStep=64`) | 2026-11-23 11:49:22 | load `38.63 31.98 33.15`, `69.16%` idle | 694.3 | **61.5** | **76.0** | 87.9 / 206.3 | 64.3% / 74.8% / 86.2% / **85.8%** / 81.8% | 455.3 MiB (477.4 MB) | **479.7 MiB** (503.0 MB / 503,024,576 B) | 475.8 MiB (498.9 MB) | 69.13 s |
| `persistent` (`kvStep=64`) | 2026-11-23 11:46:49 | load `20.66 19.04 29.15`, `46.24%→52.98%` idle | 623.0 | **33.5** | **49.9** | 69.3 / 210.3 | 64.3% / 74.8% / 86.2% / **85.8%** / 81.8% | 433.0 MiB (454.0 MB) | **478.7 MiB** (501.9 MB / 501,910,400 B) | 477.4 MiB (500.5 MB) | 40.19 s |

- 所有三組在 `mixed`（`n=10`）皆為 `100.0%`、在 `zh-en`（`n=96`）皆為 `87.5%`、詞庫 `in-top5` oracle 皆為 `97.2%`（`zh-typo`）。
- 與 `Spec 004` D17 紀錄（2026-11-06 峰值 `468 MB`、2026-11-12 峰值 `521 MB`）相比，本次 `none` 實測峰值 `557.4 MB`（`531.6 MiB`）高度吻合（差異來自本次包含詞庫載入與 Xcode 26.4.1 / macOS 26.3 新版執行環境）；開啟 `persistent` KV cache 後峰值反而壓低至 `501.9 MB`（`478.7 MiB`），且連續跑完 1,058 題後 `mlx_cache` 穩定鎖定 `32.0 MiB`、無任何記憶體洩漏。

### 3.2 前綴 KV Cache 數值一致性檢查（`--check-fidelity`, `kvStep=64`, commit `a403ff1`）【實測】

- 工具：`taipo-bench exp0-decision --workload none --check-fidelity`，測試 `eval-corpus.tsv` 前 100 題歧義輸入（`context=""`）＋ 100 題合成語音變動上下文（共 `200` 次呼叫、`963` 個候選分數），時間約 `2026-11-23 11:42–11:44 CST`。

| 模式 vs `.none` | 總 top-1 一致 | `corpus` 一致 / `meanAbsDiff` / `maxAbsDiff` | `varying` 一致 / `meanAbsDiff` / `maxAbsDiff` | 整體 `meanAbsDiff` / `maxAbsDiff` |
|---|---|---|---|---|
| `perCall` (`kvStep=64`) | `196 / 200` (98.0%) | `98 / 100` / `0.177916` / `0.750000` | `98 / 100` / `0.161875` / `1.250000` | `0.169587` / `1.250000` |
| `persistent` (`kvStep=64`) | `196 / 200` (98.0%) | `98 / 100` / `0.177916` / `0.750000` | `98 / 100` / `0.170500` / `1.250000` | `0.174065` / `1.250000` |

- **根因查核結論（非 RoPE / mask / trim bug）**：
  1. `corpus` 上 `perCall`（每次重建 cache）與 `persistent`（連續複用並 trim cache 100 次）之 `meanAbsDiff` 與 `maxAbsDiff` 直到小數點後第 6 位完全一致（`0.177916` / `0.750000`），且最大差異就發生在**尚未經歷任何 `trimPromptCache` 的第 0 個候選**（如 `fresh-0 cand=0`: `ref=-30.5000, got=-31.7500, absDiff=1.2500`；`corpus-25 cand=0`: `ref=-34.7500, got=-35.5000, absDiff=0.7500`）。
  2. 所有差值皆精確落在 `bfloat16`（僅 7 位尾數、`Qwen3-0.6B-MLX-4bit` 預設 dtype）之 ULP 網格上（`.125 / .25 / .5 / .75`）：在總對數機率 `-30 ~ -44` 區間，1 ULP 即達 `0.125–0.25`，當單次前向 pass（`cache: nil`）拆為 KV cache 預填＋單／短 token 解碼（觸發不同 SDPA Metal kernel）並在 `bfloat16` 下執行 `logSumExp` 與加總時，會產生數個 ULP 的捨入偏移，使約 0.4% 邊緣平手題翻轉（`eval-corpus.tsv` λ=2.0：`86.2% → 85.8%`，λ=0.5：`74.6% → 74.8%`）。
  3. **後續實作建議**：在實驗 0 之後重設計共用決策核心時，應於 `logSumExp` 與 token log-prob 加總前將 `logits` 轉為 `.float32`（`.asType(.float32)`）以消除大部分捨入漂移並同時修復 `Spec 004` M3（平均 log-prob 取代總和）。

### 3.3 合成語音變動上下文與滑動停頓基準（`n = 100`：`50` 獨立句 + `50` 滑動上下文，commit `a403ff1`）【實測】

> 語料全為程式內建之台灣華語＋工程／IC 設計合成句（例如 `timing closure`、`clock tree`、`非同步重設`、`時序違規`），無任何真實語音或私有語料。

| 模式 & `kvStep` | 量測時間 (CST) | Load / CPU Idle | `fresh (n=50)` p50 / p95 (ms) | `sliding (n=50)` p50 / p95 / max (ms) | `all (n=100)` mean / p50 / p95 / max (ms) | `post-varying` 常駐 `phys_footprint` | `mlx_active / cache / peak` (MiB) | `/usr/bin/time -l` `peak memory footprint` | Max RSS |
|---|---|---|---|---|---|---|---|---|---|
| `none` | 11:50:34 | `24.81 28.90 31.85`, `48.2%` idle | 168.4 / 260.8 | 277.7 / 392.4 / 467.8 | 239.2 / **255.3** / **372.2** / 467.8 | 492.9 MiB (516.8 MB) | 302.1 / 32.5 / 517.5 | **665.4 MiB** (697.8 MB / 697,764,864 B) | 475.2 MiB |
| `perCall` (`step=64`) | 11:51:02 | `19.50 27.35 31.21`, `55.68%` idle | 98.2 / 126.5 | 124.5 / 179.5 / 204.1 | 113.7 / **109.2** / **161.3** / 204.1 | 462.0 MiB (484.4 MB) | 302.1 / 32.9 / 486.9 | **638.2 MiB** (669.2 MB / 669,240,320 B) | 476.1 MiB |
| `persistent` (`step=64`) | 11:51:17 | `16.49 26.14 30.69`, `58.18%` idle | 97.3 / 121.4 | **90.6** / **121.6** / 174.5 | 95.3 / **92.7** / **121.4** / 179.5 | **461.6 MiB** (484.1 MB) | 316.4 / 31.8 / 409.6 | **551.7 MiB** (578.5 MB / 578,505,728 B) | 477.6 MiB |
| `persistent` (`step=256`) | 11:51:37 | `16.53 25.65 30.43`, `54.24%→62.27%` idle | 97.3 / 145.9 | 89.6 / 123.9 / 131.3 | 97.5 / **93.0** / **136.6** / 191.6 | 473.6 MiB (496.7 MB) | 330.4 / 31.8 / 430.4 | **576.8 MiB** (604.8 MB / 604,801,984 B) | 475.8 MiB |

- `/usr/bin/footprint -p 53133`（`persistent, kvStep=64` 穩態快照，2026-11-23 11:51 CST）：
  - 總 `Footprint: 462 MB`（`phys_footprint_peak: 552 MB`）
  - Dirty 分項明細：`IOAccelerator (graphics) 357 MB`、`MALLOC_SMALL 63 MB`、`MALLOC_LARGE 36 MB`、`__DATA 1420 KB`、`MALLOC metadata 928 KB`、`page table 787 KB`、`__DATA_DIRTY 614 KB`、`IOAccelerator 448 KB`、其餘 < 400 KB。

### 3.4 同框常駐參考基準：`Lexicon + Qwen3-0.6B-MLX-4bit (persistent, kvStep=64) + Breeze-ASR-25`（commit `a403ff1`）【實測】

> 使用 `WhisperRecognizer`（`whisper.cpp` `b5454` XCFramework，Metal + flash attention，4 threads）載入既有模型並對記憶體內合成之 3.0 秒 440 Hz 正弦波（48,000 samples @ 16 kHz）執行轉錄（不輸出任何文字），前後各執行 20 次合成變動上下文決策。

| 階段 / 指標 | `Breeze q5_0`（磁碟 `1,030.7 MiB / 1,080.7 MB`） | `Breeze q4_0`（磁碟 `847.8 MiB / 888.9 MB`） |
|---|---|---|
| 量測時間 (CST) 與系統負載 | 11:52:09 CST，load `17.68 25.05 30.03`，`68.69%` idle | 11:52:41 CST，load `12.72 23.12 29.15`，`47.17%→34.24%` idle |
| `post-lexicon` (`phys_footprint`) | 26.7 MiB (28.0 MB) | 27.6 MiB (29.0 MB) |
| `post-clef-load` (`phys_footprint`) | 401.0 MiB (420.5 MB) | 400.7 MiB (420.2 MB) |
| 獨立期決策延遲（`n=20`） | p50 **92.3 ms** / p95 **105.8 ms** (max 115.6 ms) | p50 **92.7 ms** / p95 **140.4 ms** (max 209.0 ms) |
| `post-clef-only` (`phys_footprint`) | 462.3 MiB (484.7 MB) | 453.0 MiB (475.0 MB) |
| Whisper 載入耗時 | 15,383.3 ms（含首次 Metal shader 編譯） | 867.6 ms（命中系統 Metal shader cache） |
| `post-whisper-load` (`phys_footprint`) | **1,902.9 MiB** (1,995.3 MB)（`+1,440.6 MiB`） | **1,712.8 MiB** (1,796.0 MB)（`+1,259.8 MiB`） |
| 3.0 s 合成正弦波辨識耗時 | 2,083.5 ms | 1,788.3 ms |
| `post-whisper-transcribe` (`phys_footprint`) | **2,400.1 MiB** (2,516.7 MB)（`+497.2 MiB`） | **2,205.0 MiB** (2,312.1 MB)（`+492.2 MiB`） |
| 同框期決策延遲（`n=20`） | p50 **86.8 ms** / p95 **105.5 ms** (max 289.2 ms) | p50 **95.1 ms** / p95 **118.9 ms** (max 142.4 ms) |
| `post-coresident-decisions` (`phys_footprint` / `rss` / `compressed`) | **2,415.5 MiB** (2,532.8 MB) / 2,005.5 MiB / 415.2 MiB | **2,211.0 MiB** (2,318.4 MB) / 2,160.7 MiB / 64.0 MiB |
| `/usr/bin/footprint -p` 拆解 | 總 **2,415 MB** (`peak 2,440 MB`)：`untagged (VM_ALLOCATE)` **1,841 MB**、`IOAccelerator` **363 MB**、`MALLOC_SMALL` **118 MB**、`MALLOC_LARGE` **86 MB** | 總 **2,211 MB** (`peak 2,243 MB`)：`untagged (VM_ALLOCATE)` **1,658 MB**、`IOAccelerator` **355 MB**、`MALLOC_SMALL` **114 MB**、`MALLOC_LARGE` **76 MB** |
| `/usr/bin/time -l` 峰值 `peak memory footprint` | **2,440.3 MiB** (`2,558.8 MB` / `2,558,844,160 B`) | **2,243.1 MiB** (`2,352.0 MB` / `2,352,028,608 B`) |
| Breeze 相較 `post-clef-only` 實測常駐增量 | **+1,953.2 MiB (+2,048.1 MB)** | **+1,758.0 MiB (+1,843.4 MB)** |

---

## 4. 本機既有語音與決策模型盤點（唯讀查核，2026-11-23）

| 位置與名稱 | 磁碟大小 | 架構 / 執行環境 | 是否支援串流 & `≤ 350 MB` 目標 | 處置 |
|---|---|---|---|---|
| `~/Library/Application Support/Taipo/models/Qwen3-0.6B-MLX-4bit` | 317 MB | `MLXLLM` / `Qwen3ForCausalLM` 4-bit | 決策骨幹（本測試主角；常駐 454–484 MB） | 實驗 0–2 沿用（Q7-A） |
| `~/Library/Application Support/Taipo/models/clef-flash-4bit` | 5.8 GB | `clef-flash-4bit` | ✗（遠超預算） | 僅離線參考（Spec 004） |
| `~/Library/Application Support/Taipo/models/ggml-breeze-asr-25-q5_0.bin` | 1.08 GB (1,080,732,091 B) | `whisper.cpp` Metal | ✗（非串流；同框增量 +1,953 MiB） | 淘汰（僅作基線對照） |
| `~/Library/Application Support/Taipo/models/ggml-breeze-asr-25-q4_0.bin` | 888.9 MB (888,932,891 B) | `whisper.cpp` Metal | ✗（非串流；同框增量 +1,758 MiB） | 淘汰（僅作基線對照） |
| `~/Library/Application Support/Taipo/models/breeze-asr-25-whisperkit-coreml` | 1.0 GB | `WhisperKit` CoreML | ✗（非串流，> 350 MB，p50 2.13 s） | 淘汰 |
| `~/.cache/huggingface/hub/models--moona3k--mlx-qwen3-asr-0.6b-4bit` | `weights.safetensors` 513 MB | Python `mlx-qwen3-asr` | ✗（僅 Python、非串流、> 350 MB，且 Spec 011 s2twp 後 MER 10.4%） | 不採納 |
| `~/.cache/huggingface/hub/models--MarkChen1214--Breeze-ASR-25-MLX-5bit` | `model.safetensors` 1.0 GB | Python `mlx-whisper` | ✗（僅 Python、非串流、> 350 MB） | 不採納 |
| macOS 26.3 系統 `SpeechTranscriber` (`zh_TW`) | 未安裝 (`needsDownload = true`) | Apple Speech framework (macOS 26+) | 目前本機僅安裝 9 個 `en_*` 語系，`zh_TW` 尚未下載 | 見候選 #5 請 owner 決定 |

---

## 5. `≤ 350 MB` 輕量串流聲學前端候選清單（未下載，待 Owner 同意）

> 註：檔案大小與授權欄位來自 Hugging Face API (`?blobs=true`) 或公開文件實查；執行期常駐 `phys_footprint` 增量除有註明**推論／估算**外，均須俟 owner 核准下載後於實驗 0-B 實測確認。

| 候選優先序 | 模型名稱與來源 | 模型檔案 / 磁碟大小 | 授權與護城河 (F10/F11) 相容性 | 串流與斷點機制 | 執行期 `phys_footprint` 增量【推論／估算】 | 優勢與主要風險 |
|---|---|---|---|---|---|---|
| **推薦 #1** | `csukuangfj/sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20`（`sherpa-onnx` C/Swift XCFramework） | `int8` 權重合計 **198.5 MB (189.3 MiB)**：encoder `181.9 MB` + decoder `13.1 MB` + joiner `3.2 MB` + bpe/tokens `0.3 MB`（注意：官方 `.tar.bz2` 含 fp32 約 511 MB，可單獨抓 `int8` 檔） | **Apache-2.0**；支援 macOS（含 Intel/AS）、iOS、Win、Linux；可自訓微調（F10/F11 ✓） | **真串流** Transducer（chunk 邊講邊出字 + 內建 endpoint 休止符判定 + 可接 hotwords / n-best） | **~240–320 MB**【推論／估算：CPU ONNX Runtime 無 Metal 雙倍 KV cache 與 shader 編譯，但實際仍須測 `sherpa-onnx` allocator 開銷】 | **結構最吻合 Card 1/2/F10/F11**：不與 MLX 搶 Metal；但訓練資料偏簡體口語，須接 OpenCC `s2twp` 並於實驗 1（≥ 300 句）驗證台灣口音＋英文夾雜 MER |
| **推薦 #2** | `csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17` ＋ Silero VAD（via `sherpa-onnx`） | `model.int8.onnx` **239.2 MB (228.2 MiB)** + `tokens.txt` `0.3 MB` + Silero VAD ~2 MB（合計 ~241.5 MB） | 上游為 **FunAudioLLM / ModelScope 開源授權**（**商業營利 F11 條款須先法務稽核**）；支援 macOS/iOS/Win/Linux | **偽串流／休止符切段**（非自回歸極速 encoder；配 VAD 500–700 ms 休止符觸發，長段邊講可用滑動窗顯示草稿） | **~280–360 MB**【推論／估算：緊貼 350 MB 邊緣，必須實測確認】 | 中英粵日韓與中英夾雜口碑強、推論極快；風險為非原生逐幀串流、商業授權須查核、且執行期可能貼近 350 MB 上限 |
| **備選 #3** | `csukuangfj/sherpa-onnx-streaming-paraformer-bilingual-zh-en` | `encoder.int8.onnx` **165.5 MB (157.8 MiB)** + `decoder.int8.onnx` **71.7 MB (68.3 MiB)** + `tokens.txt` `0.1 MB`（合計 **237.3 MB / 226.2 MiB**） | **Apache-2.0**；跨平台 `sherpa-onnx`（F10/F11 ✓） | **真串流** CIF + Paraformer 雙語 | **~290–380 MB**【推論／估算：權重 237 MB 加 runtime 後恐逼近或略超 350 MB】 | 原生中英串流且 Apache-2.0；但體積較 Zipformer int8 大 ~39 MB，且 CIF 對跨語言長英文字詞切分需實測 |
| **備選 #4** | `whisper.cpp` 小型量化版：`ggml-small-q5_0.bin`（~175–180 MB）或 `ggml-base-q5_0.bin`（~55 MB）沿用現有 `TaipoVoice` | `small-q5_0` ~180 MB；`base-q5_0` ~55 MB（待實際下載確認精確位元組） | **MIT**（`whisper.cpp`）+ Apache-2.0（Whisper）；零新第三方相依 | **非串流** 30 秒固定視窗（靠滑動重算或停頓切段） | **`small-q5_0` 約 ~380–480 MB**（推論超標 350 MB）；**`base-q5_0` 約 ~180–260 MB**【推論／估算：依本次實測 `whisper_init_state` KV+compute buffer 佔比對 `layers × dim` 縮放加上 Metal 固定開銷推算】 | 免引新框架；但非原生串流、固定視窗延遲與 KV 開銷大，且參考 `Spec 012` W4 `Breeze q4_0` MER 已升至 7.9%，`base`（74M）台灣中英夾雜極易大幅失真 |
| **備選 #5** | Apple `SpeechTranscriber`（`zh_TW` 系統資產，透過 `AssetInventory` 下載） | 系統外部管理（App bundle 增量 0 MB；本機尚未下載 `zh_TW`） | macOS 26+ / iOS 26+ 系統專有黑盒（**違反 F10 Intel/Win/Linux 跨平台與 F11 自訓模型護城河**） | **真串流**（`.volatileResults` + final results） | **程序內增量極小（推論 < 50 MB）**，實際模型跑在系統語音 daemon 外行程【推論／估算】 | 系統原生記憶體極省、免自包模型；但 `Spec 011` 真人 30 句實測 **MER 高達 14.9%**（為 Breeze 4.9% 的三倍）、無法取用內部音素分數、無法自訓蒸餾且限 macOS 26+ |

- **明確排除（不符合硬條件）**：
  - `Moonshine tiny-zh`（~27M）：僅支援單語中文，不支援中英夾雜（違反 F6）。
  - `NVIDIA Parakeet`（120M–0.6B）：主攻英文與歐洲語言，不支援中文。
  - `Qwen3-ASR-0.6B-4bit`（513 MB 權重）與 `Fun-ASR-Nano`（~800M）：皆超過 350 MB 重量上限。

---

## 6. Decision Needed（需 Owner 拍板後才進入實驗 0-B）

1. **【Decision needed — 下載授權】請確認是否同意於本機下載下列候選模型與 runtime，進行實驗 0-B「輕量聲學前端 + Qwen3-0.6B」同框 `phys_footprint` 實測**：
   - 建議組合 A（最推薦）：授權下載 **#1 `sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20`（僅 `int8` 檔案約 198.5 MB）**＋ **#2 `sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17`（`model.int8.onnx` 約 239.2 MB ＋ Silero VAD 約 2 MB）**，並先以 `uv` 隔離 Python `sherpa-onnx` 或官方 `sherpa-onnx.xcframework`（Swift）在 `taipo-bench` 實測同框 `phys_footprint` 與 CPU/延遲表現。
   - 選項 B：額外一併核准下載 **#3 `streaming-paraformer-bilingual-zh-en`（`int8` 約 237.3 MB）**、**#4 `ggml-base-q5_0.bin` / `ggml-small-q5_0.bin`**，或觸發系統下載 **#5 `Apple SpeechTranscriber zh_TW`** 作為低 footprint 對照組。
   - 若僅先測 1 顆，建議優先下載 **#1 Streaming Zipformer Bilingual (`int8`, Apache-2.0)**。
2. **【Decision needed — 決策模型記憶體認知確認】請確認接受 `Qwen3-0.6B-MLX-4bit`（`persistent kvStep=64`）在實驗 0–2 期間的實測基線**：
   - 實測顯示加上 `persistent` 前綴 KV cache 後，決策延遲已完全達標（`p50 = 33.5–92.7 ms / p95 = 49.9–121.4 ms`，連終極目標 `p50 ≤ 150 / p95 ≤ 300 ms` 也通過），但單顆模型本身即佔常駐 **`454–484 MB`**、峰值 **`502–579 MB`**。
   - 請確認維持 **Q1 選項 B（實驗期分項預算：決策核心 ~462 MiB ＋ 聲學前端目標 ≤ 350 MB）** 繼續實驗 0-B → 實驗 1–2；同時記錄：未來進入產品化階段時，若要達成整程序 `≤ 500 MB` 終極上限，決策核心（含 runtime）必須蒸餾壓縮至 **≤ 150–250 MB** 區間。

---

## 7. 未完成／待接續工作

- 等候 owner 對第 6 節兩項決定拍板。
- 下一步（實驗 0-B）：下載經核准之 `≤ 350 MB` 候選模型，於 `taipo-bench` 實測「聲學前端 + 決策核心（`persistent kvStep=64`）」同框 `phys_footprint`、`footprint -p` 分項與並發延遲；確認預算過關後，再規劃進入實驗 1（≥ 300 句評測比較）。
