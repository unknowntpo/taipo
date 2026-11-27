# Qwen3-ASR-0.6B 語音引擎記憶體縮減研究（2026-11-25）

## 結論（先讀這裡）

1. **最大的單一槓桿是量化 audio encoder（語音編碼器）。** 現用的 `mlx-community/Qwen3-ASR-0.6B-4bit` 只量化了 decoder（文字解碼器）。encoder 的 372.7 MB 是 bf16（16 位元浮點），佔權重檔 708.1 MB 的 53%（實測，讀 safetensors 標頭）。
2. **encoder 改成 8-bit 或 6-bit，量不到準確度代價，子程序峰值少 190.8 MB（8-bit）或 228.5 MB（6-bit）。**
   - Tier 1 三個資料集的 ΔMER 95% CI 都含 0（實測，各 1 輪）。
   - `mem60` 工作量交替 10 輪：現況（設定 G）中位數 1,030.7 MB；encoder 8-bit 842.0 MB；encoder 6-bit 810.1 MB（實測）。
   - encoder 5-bit 與 4-bit 不可用：5-bit 在 `ascend_mixed` 變差 0.71 pp，CI [−1.34, −0.16]；4-bit 在 `common_voice_zh_tw` 變差 1.24 pp，CI [−2.15, −0.41]（實測）。
   - 其他試過的槓桿都無效或有害：decoder 3-bit 輸出幾乎全空；段長縮到 6 秒或 5 秒讓 MER 變差 1.25–1.68 pp，峰值不降；encoder 卷積分批沒有效果。
3. **「prefill 只算最後一個位置的 logits」（設定 F）在現用權重上量不到效果。** F 與 G 交替 10 輪，峰值差 −9.2 MB，95% CI [−27.5, +8.1]，10 輪中 5 輪 F 較低（實測）。Round 3 看到的 87 MB 差距不是這個修改造成的。推論：它是各次執行之間的變動，同一設定的整句評測 3 輪就相差約 100 MB（§2.2）。
4. **iPhone 的關鍵風險有兩個，其中一個比記憶體更優先。**
   - 記憶體：Mac 上同一個程序「載入 → 辨識 → 卸載」16 輪後，GPU 記憶體全數歸還（graphics 剩 2.3 MB，實測）。這和 sherpa-onnx（Z10 探針）相反。但 `swift-transformers` 的 tokenizer 每次載入漏約 10.6 MB（實測）。所以 iPhone 設計是「tokenizer 只載入一次，只反覆卸載權重」。
   - 背景 GPU：社群回報與 Apple 文件都指出，iPhone 的 App 進入背景後不能送出 Metal GPU 工作，背景音訊模式不解除這個限制（社群；Apple 文件只寫「不是所有裝置都支援背景 GPU」）。所以「在背景錄音時用 MLX GPU 辨識」很可能不可行。這要先在真機確認，再談記憶體預算。
5. **建議的 Mac 計畫**：換成 encoder 8-bit 權重（自己轉檔，537.6 MB），`memoryLimit` 改成「載入後的權重 ＋ 45 到 86 MB」。10 輪中子程序峰值最高 883.7 MB。共用選字（OD11 方案 C）時，合計約 940 MB（推論，見 §6）。decision model 開啟而不共用時，8-bit 合計約 1,344 MB，6-bit 約 1,304 MB，都超出 1,300 MB。所以這個目標要靠共用選字達成。
6. **建議的 iPhone 計畫**：用 encoder 6-bit。目標「載入後閒置 ≤ 620 MB、峰值 ≤ 900 MB、卸載後 ≤ 150 MB」（Mac 的量測值加餘裕，待真機修訂）。先做真機探針（§5.4）回答背景 GPU 與 jetsam 兩個問題。MLX 的 CPU 後端太慢（Mac 實測 RTF 2.96），不能當背景辨識的出路。

## 名詞與單位

- **MB**：10^6 位元組。**MiB**：2^20 位元組。記憶體一律是 `phys_footprint`，除非另外註明。
- **子程序峰值**：父程序以 `proc_pid_rusage(RUSAGE_INFO_V4)` 讀子程序的 `ri_lifetime_max_phys_footprint`。
- **encoder**：`audio_tower`，把音訊轉成 audio token 的部分。**decoder**：Qwen3-0.6B 形狀的文字模型。
- **設定 G**：Spec 034 現行設定。MLX `memoryLimit` 800 MB、cache 上限 1,000 MB、每段後不清 cache。
- **設定 F**：G 加上「prefill 不計算 logits」（改 `mlx-audio-swift`）。
- **E8、E6、E5、E4**：encoder 的 Linear 層分別量化成 8、6、5、4-bit；decoder 與 embedding 仍是 4-bit。
- **`mem60`**：`ascend_mixed` 依序串接成 23 組 60.0–68.5 秒錄音，經擋門與切段（每段最長 10 秒），1 個子程序依序跑完 194 段。這是 Spec 034 Stage 0 條件 4 的工作量。
- **ΔMER**：基準 − 候選，指標 `MER_s2twp_filler`。負值代表候選較差。paired bootstrap 10,000 次，seed 2026。
- **load**：1 分鐘 load average。**實測**：本次在本機量到。**推論**：由實測值計算，或引用文件。

## 量測條件（共用）

| 項目 | 值 |
| --- | --- |
| 機器 | MacBookPro18,3（Apple M1 Pro，32 GiB），macOS 26.3 |
| repo | 研究用 worktree，HEAD `7dd968b`。量測套件不使用 repo 的程式碼。 |
| 時間 | 2026-11-25 01:34Z–04:37Z |
| load | 不受控，其他 session 同時在跑。全程 4.7–224.2。每個數字都附 load。 |
| 量測套件 | `$SCRATCH/memory-study/pkg`，由 `$SCRATCH/spec034-stage0/pkg` 複製（Stage 0 Round 3 的探針套件）。新增的修改都由環境變數控制，沒設定時行為與 Round 3 相同。修改腳本：`scripts/patch.py`、`patch2.py`、`patch3.py`。 |
| 相依 | `mlx-audio-swift` v0.2.1、`mlx-swift` 0.33.0（與 Stage 0 相同的 checkout 複本）。 |
| 執行檔 | `QHelper` 第 1 版（01:47Z 建置，sha 沒有記錄）用於 §1.2、§2.1 的第一輪評測與 §4.1 的 16 輪實驗。第 2 版 sha256 前 16 碼 `c749fb056641bd01`（02:06Z 起）用於其他量測。`QParent` `6cf04207b7e82d5d`。以 `xcodebuild`（Xcode 26.4.1）建置，指令與 Stage 0 相同。 |
| 正向對照 | 新執行檔、沒有開關、現用權重：Tier 1 三個資料集的文字與 Stage 0 Round 1 逐句相同（350／350／300 句，實測）。 |
| 計分 | Stage 0 的 `taipo-asr` 複本（sha256 前 16 碼 `f823002283297284`）。先重現 12.68%／14.21%／7.51% 與 SenseVoice 對照 +3.01 pp [+1.70, +4.32]。 |
| Python | `uv` 環境：`mlx 0.32.4`、`mlx-qwen3-asr 0.4.4`（由 Stage 0 的 lock 檔建立）。所有 Python 都以 `uv run python -I` 執行。 |
| 資料 | 只用 Tier 1 公開語料（350＋350＋300 句）。沒有讀 `private/` 或 `user.json`。辨識文字只存在 scratchpad 的計分檔。本報告只含數字。 |

## 1. 記憶體拆解（問題 1）

### 1.1 權重（實測，讀 safetensors 標頭，`scripts/hdr.py`）

`model.safetensors` 708,236,945 B，張量合計 708.12 MB。

| 部分 | 格式 | MB | 佔比 |
| --- | --- | --- | --- |
| encoder 18 層（attention 與 FFN 的 Linear） | bf16，未量化 | 346.9 | 49.0% |
| encoder `conv_out`（Linear 7680→896） | bf16 | 13.8 | 1.9% |
| encoder 卷積 `conv2d1–3` | bf16 | 8.3 | 1.2% |
| encoder `proj1`、`proj2`、bias、norm | bf16 | 3.8 | 0.5% |
| **encoder 合計** | | **372.7** | **52.6%** |
| decoder 28 層權重 | 4-bit | 220.2 | 31.1% |
| decoder 28 層的 scales、biases（量化參數） | bf16 | 27.5 | 3.9% |
| embedding（151,936 × 1,024） | 4-bit | 77.8 | 11.0% |
| embedding 的 scales、biases | bf16 | 9.7 | 1.4% |
| decoder norm | bf16 | 0.1 | 0.0% |

- embedding 與輸出層（`lm_head`）共用同一份權重（`tie_word_embeddings` 為 true，檔案內沒有 `lm_head` 張量）。
- 載入程式（`mlx-audio-swift` v0.2.1 `Qwen3ASR.swift` 約第 1876 行）明確跳過 `audio_tower` 的量化。所以 encoder 未量化是轉檔與載入兩邊的既定行為，不是遺漏。
- 對照：Stage 0 條件 1 用過的 `moona3k/mlx-qwen3-asr-0.6b-4bit`（537.5 MB）的 encoder 是 8-bit（實測，同一腳本）。它的 Python MER 與 `mlx-community` 權重相差 +0.06／+0.13／0.00 pp，CI 都含 0（Stage 0 報告）。

### 1.2 載入過程（實測，`QParent loadsnap`，1 次，01:48Z，load 13.6）

| 時點 | `phys_footprint` MB | MLX `activeMemory` MB |
| --- | --- | --- |
| 程序啟動 | 4.6 | 0 |
| 建立模型物件後 | 12.4 | 0.0 |
| 載入 tokenizer 後 | 81.1 | 0.0 |
| 載入權重後（閒置） | 810.9 | 713.6 |

- tokenizer（`swift-transformers` 1.4.0，151,643 個詞加 merges）佔 **68.7 MB** 的 CPU 記憶體。
- 權重在 MLX 帳上是 713.6 MB，graphics ledger 723.7 MB。safetensors 檔沒有常駐（Round 3：mapped file 880 KB）。

### 1.3 辨識中（實測，探針開啟，`mem60` 194 段，02:07Z，load 6.7）

設定 G、現用權重。探針每 5 ms 取樣一次。

| 項目 | 中位數 | 最高 |
| --- | --- | --- |
| MLX 每次請求峰值（`peakMemory`） | 829.6 MB | 848.2 MB |
| 取樣到的 `phys_footprint` | 941.5 MB | 1,030.1 MB |
| MLX 帳外的 graphics（graphics − active − cache） | 7.9 MB | 127.6 MB（p95 76.2） |
| 請求結束後的 `phys_footprint` | 889.9 MB | — |

- 這一輪的子程序生命週期峰值是 1,081.8 MB（探針會漏掉 5 ms 內的高點）。
- 取樣峰值出現的階段：encoder 層 70 次、prefill 68 次、encoder 卷積 55 次、encoder 後處理 1 次。
- 每段最多 130 個 audio token、148 個 prompt token、38 個生成 token。

### 1.4 對帳（推論，由上面的實測值相加）

| 組成 | MB | 依據 |
| --- | --- | --- |
| 權重（MLX active） | 713.6 | 實測 |
| tokenizer | 68.7 | 實測 |
| 程式、Swift 執行環境、Metal 裝置 | 約 28 | 810.9 − 713.6 − 68.7 |
| **閒置合計** | **810.9** | 實測 |
| 推論暫存（activation、KV cache、logits） | 116–135 | MLX 請求峰值 829.6–848.2 − 713.6 |
| 　其中 KV cache | 29.4 | 推論：28 層 × 2 × 8 頭 × 256 位置 × 128 維 × 2 B。`KVCacheSimple` 一次配置 256 個位置 |
| 　其中 prefill logits | 44.7 | 推論：147 個位置 × 151,936 × 2 B |
| 　其中 encoder 卷積第一層輸出 | 30.7 | 推論：10 個 100 框格區塊 × 64 × 50 × 480 × 2 B |
| MLX cache（請求之間保留） | 0–86 | `memoryLimit` 800 − 713.6；請求結束後 footprint 889.9 |
| MLX 帳外的 Metal 緩衝區 | 8–128（Round 3 最高 153） | 實測 |
| **峰值** | **約 1,010–1,110** | 與實測的 1,009–1,115 MB 相符 |

- 結論：峰值的 64–70% 是權重。暫存加帳外合計約 200–300 MB。所以先減權重，才談暫存。

## 2. 各槓桿的量測（問題 2）

### 2.1 encoder 量化（槓桿 d、e）— 有效，建議採用

**做法。** 下載 `mlx-community/Qwen3-ASR-0.6B-bf16`（未量化），用 `mlx.core.quantize`（group size 64，affine）自己轉檔（`scripts/mkvariant.py`）。正向對照：把 bf16 轉成「decoder 4-bit、encoder 不量化」後，1,005 個張量與官方 4-bit 檔逐一相同（實測，`scripts/cmp.py`）。所以轉檔流程與官方相同。

**載入。** `QH_AUDIO_QUANT=1` 讓載入程式不再跳過 `audio_tower`。每層的 bit 數寫在 `config.json` 的 `quantization` 區塊，`mlx-audio-swift` 已支援逐層設定。

**`memoryLimit` 必須跟著權重縮小。** `memoryLimit` 800 MB 的實際作用是「權重 ＋ 86 MB 的 cache 回收門檻」（見 §2.7）。權重變小而門檻不變時，cache 會多留數百 MB。E4 用 800 MB 時，一句話後的峰值到 931.8 MB（實測，1 次）。以下各變體都用「載入後的 MLX active ＋ 86 MB」。

**準確度（實測，整句辨識，各 1 輪，01:48Z–02:01Z，load 8.6–35.4）。**

| 變體 | 檔案 MB | `memoryLimit` MB | `ascend_mixed` MER／ΔMER [CI] | `ascend_test` | `common_voice_zh_tw` |
| --- | --- | --- | --- | --- | --- |
| 現用（encoder bf16） | 708.2 | 800 | 12.68% | 14.21% | 7.51% |
| E8 | 537.6 | 630 | 12.79%／−0.12 [−0.54, +0.20] | 14.24%／−0.03 [−0.42, +0.33] | 7.60%／−0.09 [−0.65, +0.31] |
| E6 | 492.1 | 585 | 12.85%／−0.17 [−0.63, +0.23] | 14.05%／+0.16 [−0.12, +0.47] | 7.60%／−0.09 [−0.57, +0.32] |
| E5 | 469.4 | 565 | **13.39%／−0.71 [−1.34, −0.16]** | 14.77%／−0.56 [−1.13, +0.03] | 7.69%／−0.18 [−0.81, +0.49] |
| E4 | 446.6 | 540 | 13.12%／−0.44 [−1.40, +0.39] | 14.21%／0.00 [−1.58, +1.73] | **8.75%／−1.24 [−2.15, −0.41]** |

- 文字不同的句數（改善＋變差）：E8 13／6／8 句；E6 28／9／14 句；E4 72／42／38 句。
- E5 的評測在 03:43Z–03:46Z，load 5.8–8.9，1 輪。
- E4 在 `common_voice_zh_tw` 顯著變差，E5 在 `ascend_mixed` 顯著變差。兩者都不採用。**6-bit 是這個做法的下限，8-bit 的餘裕較大。**
- 整句評測時的子程序峰值（各 1 輪，3 個資料集）：現用 1,114.8／1,006.2／1,053.9 MB；E8 817.6／853.9／819.1 MB；E6 819.3／828.0／844.0 MB；E5 820.6／765.5／801.1 MB；E4 747.9／727.8／735.5 MB。

**記憶體（實測，`mem60`，探針關閉，5 個設定交替 10 輪，每輪輪換先後順序，`scripts/ab.sh`）。**

時間 02:11Z–03:42Z，load 5.4–224.2（其他 session 造成，不受控）。第 1–6 輪每次執行前最多等 90 秒讓 load ≤ 10，第 7–10 輪最多等 20 秒；等不到就照常執行。每次執行開始時的 load 中位數 9.7。

| 設定 | 權重 | `memoryLimit` | 子程序峰值中位數 MB | 最低–最高 MB | 與 G 的差（每輪配對，平均 [95% CI]） | 較低的輪數 |
| --- | --- | --- | --- | --- | --- | --- |
| G（現況） | 現用 | 800 | 1,030.7 | 990.3–1,090.1 | — | — |
| F | 現用 | 800 | 1,027.9 | 1,004.7–1,055.1 | −9.2 [−27.5, +8.1] | 5／10 |
| E8 | encoder 8-bit | 630 | 842.0 | 822.2–883.7 | **−190.8 [−206.1, −176.8]** | 10／10 |
| E6 | encoder 6-bit | 585 | 810.1 | 769.9–830.7 | **−228.5 [−245.8, −211.3]** | 10／10 |
| E6＋F | encoder 6-bit | 585 | 800.0 | 757.4–834.1 | −235.8 [−248.6, −223.2] | 10／10 |

- CI 是每輪配對差的 bootstrap（10,000 次，seed 2026，`scripts/abdiff.py`）。
- E6 比 E8 再少 37.7 MB [−45.2, −29.0]，10／10 輪較低。權重檔相差 45.5 MB，兩者相符。
- 峰值的降幅（190.8、228.5 MB）大於權重的降幅（170.6、216.1 MB）。推論：`memoryLimit` 跟著降低後，cache 的回收門檻也一起降低。
- 同一批執行的文字也計了分（`scripts/gscore.py`，23 組、5,125 個參考 token，自製的 MER：一個中文字或一個英文詞算一個 token，經 `s2twp`）。G 11.06%；E8 11.20%，差 +0.14 pp [−0.54, +0.73]；E6 10.93%，差 −0.14 pp [−1.01, +0.68]。這裡正值代表較差。10 輪的文字在同一設定內完全相同。

- 閒置（載入後，實測，各 1 次）：現用 810.9 MB；E8 643.5 MB；E6 598.6 MB；E4 552.8 MB。MLX active：713.6／545.1／499.9／454.7 MB。
- 載入時間（同程序第 2 次起，實測，§4.1）：現用 283–510 ms，E6 305–548 ms。量化 encoder 不增加載入時間。
- 延遲：每段 p50（10 輪的中位數）：G 373 ms、F 281 ms、E8 302 ms、E6 288 ms、E6＋F 297 ms（實測）。load 在各輪之間差很多，所以只能說量化 encoder 沒有可見的延遲代價。整句評測的 p50 也相近（現用 135–179 ms，E6 127–188 ms）。

**fp16 對量化。** 現用檔的 encoder 就是 bf16，所以「fp16 encoder」等於現況。量化到 6–8 bit 沒有可量到的準確度代價。

**encoder 的視窗。** 沒有量。encoder 把音訊切成固定長度的區塊，attention 的視窗大小是模型設定（訓練時固定）。改視窗等於改模型的計算，輸出會變。探針顯示 encoder 層的暫存不是峰值的主因：E6 的 194 段中 193 段的峰值出現在 prefill（§1.3）。

**encoder 做完後釋放緩衝區。** 開關已實作（`QH_CLEAR_AFTER_ENC`），但沒有量（load 讓佇列超時）。推論：`memoryLimit` ＝ 權重 ＋ 86 MB 時，cache 最多留 86 MB，所以這個做法最多省 86 MB。§2.9 把餘裕降到 45 MB 的實驗（−34.5 MB）量到的是同一種效果。

**Core ML／ANE（Apple Neural Engine）encoder。** 沒有做原型。評估（推論）：
- 記憶體上沒有優勢。Core ML 的 encoder 權重若用 fp16 是 372.7 MB，比 E6 的 156.6 MB 大。要用 Core ML 的 palettization 或量化才相當，準確度要重量。
- 工程成本高：要自己轉 `audio_tower`（含可變長度的區塊與視窗），並在 Swift 內把 Core ML 輸出接回 MLX decoder。
- 它真正的價值是 iPhone 背景執行：Core ML 可以指定 CPU 與 ANE，不走 GPU（見 §5.2）。所以它屬於 iPhone 計畫的備案，不是 Mac 的記憶體槓桿。

### 2.2 prefill 只算最後一個位置的 logits（槓桿 a，F 對 G）

**結論：在現用權重與 E6 權重上都量不到效果。不建議為它維護函式庫修改。**

- 做法：`QH_PREFILL_NOLOGITS=1`。prefill（把 prompt 與 audio token 送進 decoder 建立 KV cache）時只算 hidden state，不算 logits。最後一個位置仍照常算 logits。文字與 G 逐段相同（實測，10 輪）。
- 理論上省 44.7 MB 的暫存（推論，147 × 151,936 × 2 B）。
- 實測（`mem60`，交替 10 輪，同 §2.1 的表）：
  - 現用權重：F − G ＝ −9.2 MB，CI [−27.5, +8.1]，5／10 輪較低。
  - E6 權重：(E6＋F) − E6 ＝ −7.3 MB，CI [−27.0, +11.9]，5／10 輪較低。
- 兩個 CI 都含 0。最高值 F 較低（1,055.1 對 1,090.1 MB），但 10 輪分不出尾端的差異。
- 推論：峰值由 encoder 階段與 MLX 帳外的緩衝區決定，prefill logits 不是當時的最高點；而且 `memoryLimit` 的 cache 門檻會把省下的空間拿去放 cache。
- Round 3 的 F（最高 1,106.6 MB）與 G（最高 1,193.8 MB）不是交替跑的。這次交替後差距消失。推論：當時的差距是各次執行之間的變動，原因沒有確定（load 是候選之一）。
- 整句評測 `ascend_test`（G 在 Round 3 的最高值出現在這個工作量），交替 3 輪（04:23Z–04:30Z，load 8.9–29.9）：G 1,014.5／1,114.1／1,120.9 MB；F 1,147.0／1,049.5／1,011.6 MB。差 −13.8 MB，CI [−109.4, +132.5]。同樣量不到效果。只有 3 輪，因為機器 load 讓佇列超時，原訂 10 輪沒有跑完。

### 2.3 段長（槓桿 b）

**結論：縮短段長有害無益。維持 10 秒。**

實測（`mem60`，設定 G、現用權重，交替 3 輪，04:08Z–04:22Z，load 4.7–17.9）。只有 3 輪，原訂 5 輪因 load 縮減。

| 段長上限 | 段數（23 組合計） | 子程序峰值 MB（3 輪） | 與 10 秒的差（平均 [CI]） | 群組 MER | 與 10 秒的差 [CI]（正值較差） |
| --- | --- | --- | --- | --- | --- |
| 10 秒（現況） | 194 | 1,014.3、1,004.5、1,070.9 | — | 11.06% | — |
| 6 秒 | 317 | 1,068.1、999.7、999.7 | −7.4 [−71.2, +53.8] | 12.31% | **+1.25 pp [+0.27, +2.30]** |
| 5 秒 | 380 | 1,032.0、1,007.2、1,104.0 | +17.8 [+2.7, +33.1] | 12.74% | **+1.68 pp [+0.63, +2.86]** |

- 切點的搜尋範圍是「段長上限的一半到上限」，與正式程式的規則相同（10 秒時是 5–10 秒）。
- MER 用 `scripts/gscore.py` 對 23 組串接錄音計分（5,125 個參考 token）。Tier 1 只有 39 句長於 8 秒，逐句計分沒有檢定力，所以改用串接組。8 秒沒有量。
- 峰值不降的原因（推論）：峰值由權重加上與段長關係不大的暫存決定（§1.4）。段越短，切點越多，切在詞中間的機會越高。
- 這與 Round 2 的結論一致。

### 2.4 詞表修剪（槓桿 c）— 效益小，排在最後

- 詞表 151,936 列，每列 576 B（4-bit 權重 512 B ＋ scales 32 B ＋ biases 32 B）。embedding 的量化分組在列內，所以刪列不改變其他列（讀張量形狀 `scales [151936, 16]`）。
- 依文字種類分類（實測，`scripts/vocab.py`，讀 `vocab.json`）：

| 種類 | 列數 |
| --- | --- |
| 純 ASCII：字母、數字、基本標點、空白 | 80,615 |
| 純 ASCII：含程式符號 | 13,743 |
| 含中日韓統一表意文字 | 25,113 |
| 標點與 ASCII 混合 | 3,687 |
| 不完整的 UTF-8 片段 | 537 |
| 特殊 token 與保留列 | 293 |
| 其他文字（韓文、日文假名、西里爾字母等） | 27,948 |

- 安全的超集（保留前 6 種，只刪「其他文字」）：123,988 列，省 16.1 MB（推論，27,948 × 576 B）。
- 較緊的超集（再刪含程式符號的 ASCII）：110,245 列，省 24.0 MB（推論，41,691 × 576 B；檔案實測少 24.0 MB）。
- 只保留「Tier 1 實際輸出過的 token」可省約 70 MB 以上，但英文詞是開放集合，沒見過的詞會被迫輸出成別的 token。風險無法用 Tier 1 排除。
- 實測（`E6V2`：E6 加較緊的超集，並保留空白類 token，110,245 列；整句評測 1 輪，04:31Z–04:33Z，load 17.9–65.9）：
  - 文字與 E6 逐句相同（350／350／300 句，ΔMER 0.00 pp）。
  - 閒置 577.2 MB，E6 是 598.6 MB，少 21.4 MB（各 1 次）。權重檔少 24.0 MB。
  - 做法：helper 內用一張對照表把 token id 換成列號，輸出時換回（`QH_VOCAB_MAP`，約 10 行）。
- Tier 1 全部 1,000 句的輸出只用到 2,552 種 token：中文 1,857、ASCII 643、片段 30、混合 22。它們都在兩個超集內（實測，`QParent usedids`）。
- 教訓：第一次嘗試漏留 prompt 用的換行 token，結果 `ascend_test` 變差 3.31 pp。那是我的清單錯誤，不是修剪本身的結果。它說明清單必須涵蓋 prompt、語言名稱與特殊 token，而 Tier 1 的輸出檢查抓不到這種錯。
- logits 的節省：每個解碼步的 logits 是 151,936 × 2 B ＝ 0.3 MB，修剪後幾乎不變。prefill logits（44.7 MB）修剪後是 32.4 MB（推論，110,245 列），而設定 F 把它整個拿掉也量不到峰值差（§2.2）。所以修剪的效益只有權重的部分。
- 結論：安全做法只省 16–24 MB，還要維護 token 對照表。排在最後。

### 2.5 decoder 更低 bit（槓桿 d）

**結論：decoder 3-bit 不可用。**

- 做法：E6 再把 decoder 28 層改成 3-bit（`E6D3`，檔案 437.1 MB，比 E6 少 55.0 MB）。embedding 仍是 4-bit。
- 實測（整句評測，1 輪，03:46Z–03:47Z，load 5.9–20.7）：空輸出 346／350、349／350、194／300 句。MER 99.88%／99.48%／79.61%。
- 推論：這是量化後模型失效，不是載入錯誤。同一個載入程式處理 5-bit 與 6-bit 都正常。
- 直接的 3-bit 量化（不重新訓練、不做校正）不可行。可行的方向是混合精度（敏感的層保留 4-bit）或量化感知訓練，兩者都超出本研究範圍。
- decoder 4-bit 是目前的下限。decoder 也是共用選字（§2.8）的部分，動它要同時重量選字正確率。

### 2.6 KV cache 與解碼上限（槓桿 f）

- KV cache：29.4 MB（推論，見 §1.4），已經是 bf16。改 8-bit 最多省約 15 MB，而且 `mlx-audio-swift` 的 quantized cache 路徑會改變 attention 計算。不建議。
- 解碼上限：預設 `maxTokens` 8,192。Tier 1 每段最多生成 38–45 個 token（實測，本次與 Round 3），沒有一次接近上限。函式庫已有保護：最後 24 個 token 只有 ≤ 3 種時停止。
- 建議把上限設成「16 ＋ 1.0 × audio token 數」（10 秒段是 146）。它不省平常的記憶體，只限制失控時 KV cache 的成長：每多 256 個 token 多 29.4 MB（推論）。沒有量測記憶體效果（Tier 1 沒有失控的例子可量）。

### 2.7 MLX 設定（槓桿 g）

讀 `mlx-swift` 0.33.0 內的 `mlx/backend/metal/allocator.cpp` 與 `mlx/transforms.cpp`（靜態分析）：

- `memoryLimit` 設定的是 `block_limit_`，並同時把 `gc_limit_` 設成 min(`block_limit_`, 0.95 × Metal 建議工作集)。
- `MetalAllocator::malloc` 只用 `gc_limit_`：active ＋ cache ＋ 新配置 ≥ `gc_limit_` 時，先釋放 cache 內的緩衝區。**沒有任何路徑會拒絕配置。**
- `eval` 的排程只在「active > `memoryLimit` 而且還有進行中的工作」時等待工作完成。沒有進行中的工作時照常配置。
- 所以 `memoryLimit` 是「cache 回收門檻加節流」，設計上就是軟上限。要硬上限只能修改 `malloc` 讓它丟出錯誤，結果是辨識失敗或程序結束，沒有實用價值。
- 真正能限制峰值的是輸入的上界：段長（audio token 數）、解碼上限、prefill 是否算 logits，再加上 cache 政策。
- cache 上限 1,000 MB 不代表會用到 1,000 MB：cache 受 `gc_limit_`（＝ `memoryLimit`）限制。
- **cache 清除時機**：卸載模型後必須呼叫 `Memory.clearCache()`。cache 上限 1,000 MB 時，卸載的權重會整份留在 cache（實測 714.2 MB，§4.1）。
- **wired memory**：`set_wired_limit` 只調整 residency set 的大小。它影響的是記憶體是否被釘住，不減少 `phys_footprint`。沒有量測。

### 2.8 與 decision model 共用（槓桿 h）

沒有重量，引用既有結果：

- 準確度（Stage 0 條件 8，Swift 實測）：ASR decoder 只用文字選字 87.7%，Qwen3-0.6B 86.3%，差 +1.33 pp，CI [−0.07, +2.72]。
- 省下的記憶體（推論）：輸入法程序載入 decision model 時 405–460 MB，不載入時 32–53 MB（Spec 033 Stage 3 實測）。共用可省約 350–430 MB。
- encoder 量化不改 decoder，所以選字結果與上面相同（推論：decoder 的張量與現用檔逐一相同）。
- 兩者可以疊加，見 §6。

### 2.9 其他槓桿（槓桿 i）

| 槓桿 | 評估 |
| --- | --- |
| **tokenizer 換成精簡版** | tokenizer 佔 68.7 MB，而且每次載入漏 10.6 MB（§4.2）。辨識只需要「固定的 prompt token id」加「id → 位元組」的解碼表。解碼表約 2 MB（推論，`vocab.json` 2.8 MB）。預期省約 60 MB 閒置記憶體。成本：自己寫 prompt 組裝與解碼，並對 Tier 1 驗證文字逐句相同。 |
| **encoder 卷積分批** | `convBatchSize` 128 讓 10 秒段的 10 個區塊一起過卷積，第一層輸出 30.7 MB（推論）。改成每批 2 個區塊（`QH_CONV_BATCH=2`，E6＋F 權重，`mem60` 交替 3 輪，03:53Z–04:07Z，load 6.7–161.1）：峰值差 −6.5 MB，CI [−35.3, +12.8]，3 輪中 1 輪較低。量不到效果，不建議。 |
| **`memoryLimit` 的餘裕** | 同一批量測：`memoryLimit` 從 585 MB（權重 ＋ 86）降到 545 MB（權重 ＋ 45），峰值 742.0／762.6／741.7 MB，對照 794.4／784.5／770.9 MB。差 **−34.5 MB，CI [−52.4, −21.9]**，3／3 輪較低。只有 3 輪，尾端未知。Round 2 顯示 cache 完全關閉時帳外記憶體會變多，所以餘裕有下限。建議上線前做一次 0／20／45／86 MB 的掃描。 |
| **mmap 權重、閒置時換出** | MLX 把權重複製進 Metal 緩衝區（Round 3：mapped file 只有 880 KB）。`allocator.cpp` 有 `make_buffer`（不複製的緩衝區），但 safetensors 載入沒有使用它，量化權重也需要對齊。要改 MLX 核心，成本高。iOS 沒有 swap，換出的效益也不存在。不建議。 |
| **更小的模型** | 既有調查（`vcore-codeswitch-model-candidates-2026-11-24.md`）沒有找到混說準確度相當而且更小的 Apache-2.0 模型。SenseVoice 峰值約 680 MB，但 MER 高 3 pp，授權不確定。本次沒有新的量測。 |
| **MLX CPU 後端** | 不省記憶體，而且太慢。Python `mlx-qwen3-asr`，encoder 8-bit 權重，`ascend_mixed` 前 20 句（55.9 秒音訊），各 1 輪，04:34Z–04:37Z，load 46.2–57.1：GPU 總時間 2.4 秒（RTF 0.044）；CPU 165.2 秒（**RTF 2.96**）。輸出字元數相同（382）。CPU 的 `ru_maxrss` 992.7 MB，GPU 714.4 MB。load 很高，但 67 倍的差距不是 load 能解釋的。 |

## 3. 槓桿排序

排序依據：省下的記憶體、準確度風險、工程成本、證據強度。「峰值」指 helper 子程序的 `ri_lifetime_max_phys_footprint`。

| 序 | 槓桿 | 省下的記憶體 | 準確度風險 | 工程成本 | 證據強度 |
| --- | --- | --- | --- | --- | --- |
| 1 | encoder 8-bit（E8） | 峰值 −190.8 MB，CI [−206.1, −176.8]；閒置 −167.4 MB | 低：3 個資料集的 ΔMER CI 都跨 0，最差點估計 −0.12 pp | 低：轉檔腳本 ＋ 載入程式 1 處條件，或自己的載入程式 | 強：交替 10 輪，10／10 輪較低 |
| 2 | encoder 6-bit（E6），取代第 1 項 | 比 E8 再少 37.7 MB，CI [−45.2, −29.0] | 中低：CI 都跨 0，但 5-bit 已經顯著變差，6-bit 離失效只差 1 bit | 同第 1 項 | 強（記憶體）；中（準確度：每個資料集 300–350 句，CI 半寬約 0.3–0.5 pp，排除不了這個大小的退步） |
| 3 | 與 decision model 共用（OD11 方案 C） | 兩個程序合計 −350 到 −430 MB | 選字正確率 +1.33 pp，CI [−0.07, +2.72]（Stage 0） | 中：Spec 034 已規劃 | 記憶體是推論；準確度是 Stage 0 實測 |
| 4 | 精簡 tokenizer | 閒置約 −60 MB；同時消除每次載入漏 10.6 MB | 低，但必須驗證 Tier 1 文字逐句相同 | 中：自己寫 prompt 組裝與解碼表 | 68.7 MB 與漏的量是實測；省下的量是推論 |
| 5 | `memoryLimit` 餘裕從 86 MB 降到 45 MB | 峰值 −34.5 MB，CI [−52.4, −21.9] | 無（文字不變） | 很低：1 個常數 | 弱：3 輪，尾端未知 |
| 6 | 閒置時在程序內卸載權重（iPhone 用） | 閒置降到約 50 MB（tokenizer 保留時另加 68.7 MB） | 無 | 低；重新載入 283–548 ms | 中：Mac 實測 16 輪，真機未量 |
| 7 | 解碼上限 `maxTokens` ＝ 16 ＋ audio token 數 | 平常 0；只限制失控時的成長 | 低 | 很低 | 推論，未量 |
| 8 | 詞表修剪（保留 110,245 列） | 閒置 −21.4 MB | 中：清單漏列時文字會錯，Tier 1 抓不到 | 中：要維護 token 對照表 | 中：1 輪，文字與 E6 逐句相同 |

不建議採用（都有實測）：

- prefill 只算最後一個位置的 logits（設定 F）：−9.2 MB，CI [−27.5, +8.1]。量不到效果。Stage 2 已實作的部分可以保留，但不要把它算進預算。
- encoder 卷積分批：−6.5 MB，CI [−35.3, +12.8]。
- 段長 6 秒、5 秒：峰值不降，MER 變差 1.25–1.68 pp。
- encoder 5-bit、4-bit：MER 顯著變差。
- decoder 3-bit：輸出幾乎全空。
- MLX CPU 後端：RTF 2.96，記憶體也沒有比較低。

沒有量、依推論不建議：KV cache 量化（最多 −15 MB）、mmap 權重（要改 MLX 核心）。

## 4. 同程序「載入 → 辨識 → 卸載」（問題 3 的 Mac 代理實驗）

### 4.1 16 輪（實測，`QParent inproc 16 1500`，02:02Z–02:04Z，load 8.6–22.4）

每輪：載入 → 辨識 2 句（4.9 秒與 10.0 秒）→ 卸載（`model = nil`）→ `Memory.clearCache()` → 靜置 1.5 秒。同一個程序跑 16 輪。

| 設定 | 靜置後 `phys_footprint`（第 1、2、3、8、16 輪）MB | 靜置後 graphics MB | 靜置後 MLX active MB |
| --- | --- | --- | --- |
| G（現用權重） | 49.6、81.1、84.4、145.7、246.7 | 2.3（第 2–16 輪中 13 輪；最高 7.7） | 0.0 |
| cache 上限 0、預設 `memoryLimit` | 45.6、72.6、77.6、154.3、246.7 | 2.4 | 0.0 |
| E6、`memoryLimit` 585 | 53.2、78.3、81.7、140.1、249.2 | 2.7–3.0 | 0.0 |

- **正向對照**：卸載後 MLX `activeMemory` 是 0，所以沒有殘留的引用。
- **GPU 記憶體會歸還。** 每輪載入後 graphics 是 724 MB，靜置後是 2.3 MB。這和 Z10 探針的 sherpa-onnx（16 輪後停在約 961 MB）相反。
- **歸還有延遲。** 設定 G 下，卸載後、清 cache 前，footprint 還有 766–1,014 MB（權重在 MLX cache 內，714.2 MB）。清 cache 後當下還有 545–888 MB，1.5 秒後才降到上表的值。cache 上限 0 時，卸載當下就降到 55–256 MB。
- **CPU 記憶體每輪漏約 11.6 MB。** 三種設定都一樣，從第 3 輪起線性上升，16 輪沒有持平。
- 同一個程序的生命週期峰值也跟著上升：G 從 971.4 MB 升到 1,118.9 MB。

### 4.2 漏在哪裡（實測，`QParent cycle`，各 12 輪，02:06Z，load 8.8–9.5）

| 反覆載入並釋放的部分 | 每輪增加（後 8 輪平均） | 12 輪後 footprint |
| --- | --- | --- |
| 只有 tokenizer | **10.57 MB** | 149.4 MB |
| 只有權重（不載入 tokenizer） | 1.02 MB | 33.5 MB |
| 兩者 | 14.19 MB | 195.2 MB |

- 漏的是 `swift-transformers` 1.4.0 的 `AutoTokenizer`，不是 MLX。
- 只反覆載入權重時，12 輪後 footprint 是 33.5 MB。

### 4.3 對 iPhone 設計的含意

- 「閒置時卸載權重」在 MLX 上可行（Mac 實測）。iOS 沒有子程序，這是唯一能歸還記憶體的做法。
- tokenizer 要在程序內只載入一次並保留，或換成精簡版（§2.9）。
- 卸載後要呼叫 `Memory.clearCache()`，並預期約 1.5 秒內 footprint 才回落。
- 以上是 Mac 的結果。iPhone 的 Metal 驅動程式與 jetsam 記帳不同，必須在真機重量（§5.4）。

## 5. iPhone（問題 3 的文獻部分）

### 5.1 記憶體上限

| 事實 | 來源 | 等級 |
| --- | --- | --- |
| Apple 不公布每個 App 的記憶體上限。上限依機型、iOS 版本、前景或背景、App 或擴充而不同。 | Apple 開發者論壇多篇回覆 | 官方人員的論壇回覆 |
| `os_proc_available_memory()` 回傳目前程序還能配置多少記憶體。Apple 建議用它，不要自己猜上限。 | https://developer.apple.com/documentation/os/os_proc_available_memory | 官方文件 |
| `com.apple.developer.kernel.increased-memory-limit` 讓 App 在「部分機型」取得較高上限。App 在拿不到額外記憶體時仍須正常運作。 | https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.kernel.increased-memory-limit | 官方文件 |
| `com.apple.developer.kernel.extended-virtual-addressing` 擴大的是虛擬位址空間，不是實體記憶體上限。 | Apple 開發者論壇 https://developer.apple.com/forums/thread/858620 | 官方人員的論壇回覆 |
| 12 GB 的 iPhone 上，`mlx-swift-lm` 模型的上限約 6,144 MB；加 increased-memory-limit 沒有變化。 | https://developer.apple.com/forums/thread/834805 | 社群（單一回報） |
| increased-memory-limit 在開發版有效，App Store 版看不到效果。 | https://developer.apple.com/forums/thread/770868 | 社群（單一回報，沒有解答） |
| 舊機型由 JetsamEvent 推出的前景上限：2 GB RAM 約 1,400 MB；3 GB RAM 約 2,048 MB。 | https://www.jianshu.com/p/30f24bb91222 | 社群（舊資料） |
| 較新機型的估計：iPhone SE 第 3 代約 1.4 GB、iPhone 14 約 2.8 GB、iPhone 15 Pro 約 3.5 GB。 | https://amgres.com/blog/ios-memory-jetsam-flutter | 社群（沒有方法說明） |
| 鍵盤擴充的上限約 50–70 MB，而且不能用麥克風。 | `vcore-ios-voice-feasibility-plan-2026-11-23.md` 引用的來源 | 社群＋Apple 封存文件 |

- 推論：4 GB 的 iPhone（A14，Owner 指定必測）前景上限可能在 2,000–2,800 MB 之間。E6 的峰值約 800 MB，在前景應該放得下。
- 背景的上限沒有找到可靠數字。背景 App 也是系統記憶體吃緊時最先被結束的對象。這必須在真機量。

### 5.2 背景不能用 GPU（比記憶體更優先的限制）

| 事實 | 來源 | 等級 |
| --- | --- | --- |
| App 進入背景後送出 Metal 工作會失敗，錯誤是 `kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted`。MLX 推論在背景會因此當掉。 | https://github.com/ml-explore/mlx-swift-examples/issues/230 | 社群（MLX 官方範例庫的 issue） |
| 背景音訊可以繼續播放或錄音，但 GPU 運算不行。背景工作宣告與音訊權限都不解除這個限制。 | https://github.com/fil-technology/TTSMLX | 社群 |
| llama.cpp、whisper.cpp 在 iOS 進入背景時有同樣的錯誤。whisper.cpp 的回報者改用 CPU。 | https://github.com/ggml-org/llama.cpp/issues/16998 、https://github.com/ggml-org/whisper.cpp/issues/3531 | 社群 |
| iOS 26 的 `BGContinuedProcessingTask` 有背景 GPU 權限（`com.apple.developer.background-tasks.continued-processing.gpu`），但「不是所有裝置都支援」。 | https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.background-tasks.continued-processing.gpu | 官方文件 |
| iPhone 16 Pro 上 `BGTaskScheduler.supportedResources` 不含 `.gpu`。回報者認為目前只有 iPad 支援。 | https://developer.apple.com/forums/thread/816774 、https://developer.apple.com/forums/thread/801229 | 社群 |
| 主 App 不能在背景「開始」錄音，只能把前景開始的錄音延續到背景。 | `vcore-ios-voice-feasibility-plan-2026-11-23.md` | 社群＋論壇 |

含意（推論）：

- iPhone 主 App 的流程是「前景開始錄音 → 使用者回到原本的 App → 主 App 在背景繼續錄音」。這時要辨識，就是在背景辨識。
- MLX 的 GPU 後端在這個時點很可能不能用。這與記憶體無關。
- 可能的出路，依建議順序：
  1. **只在前景辨識**：背景只錄音與做擋門，使用者回到 Taipo 時才辨識。體驗差，但不需要新技術。
  2. **MLX CPU 後端**：不可行。Mac 上 RTF 2.96（§2.9，實測，高 load），iPhone 的 CPU 更慢（推論）。5 秒的句子要等 15 秒以上。
  3. **Core ML encoder（CPU＋ANE）加 CPU decoder**：工程成本最高。
  4. 改用 CPU 的引擎（sherpa-onnx SenseVoice）做背景辨識：MER 高 3 pp，而且 Z10 顯示它卸載後不歸還記憶體。

### 5.3 必須在真機量的項目

1. 背景時 MLX GPU 推論是否失敗；失敗的錯誤能不能攔截而不當掉。
2. 前景、背景各自的可用記憶體（`os_proc_available_memory()`），有無 increased-memory-limit 各量一次。
3. 載入後閒置與辨識峰值的 `phys_footprint`（E6 權重）。
4. 「載入 → 辨識 → 卸載」16 輪後 footprint 是否回到基準（§4 的真機版）。
5. 背景錄音中 footprint 維持在多少時不被 jetsam 結束（10 分鐘）。
6. 延遲：冷載入時間、5 秒句的辨識時間（GPU 與 CPU 後端各一次）。

### 5.4 最小真機探針設計（不建置、不簽章，只給設計）

- **形式**：一個只有單一畫面的 iOS App（SwiftUI），連結 `mlx-audio-swift`。權重（E6，492 MB）與 3–5 個 Tier 1 公開語料的 WAV 放在 App 的 Documents，用 Finder 檔案共享放入，不打包。
- **輸出**：只有數字，寫進 Documents 的一個 JSONL 檔。不顯示也不記錄辨識文字，只記字元數。
- **每個量測點記錄**：`task_info(TASK_VM_INFO)` 的 `phys_footprint` 與 `ledger_phys_footprint_peak`、`os_proc_available_memory()`、MLX `activeMemory`、`cacheMemory`、時間戳、`UIApplication.applicationState`。
- **步驟**（依序，前一步失敗就停）：
  1. P1 前景基準：啟動後、載入後、辨識 5 句後、卸載加 `clearCache` 並靜置 2 秒後。
  2. P2 前景 16 輪：tokenizer 保留，只反覆載入與卸載權重。通過條件（建議）：第 16 輪靜置後 ≤ 第 2 輪 ＋ 30 MB。
  3. P3 背景 GPU：前景開始錄音（`AVAudioSession` 加 `audio` 背景模式），App 進入背景 10 秒後由計時器觸發辨識。記錄成功、失敗的錯誤碼，或程序被結束。
  4. P4 背景 CPU：同 P3，但先把 MLX 預設裝置設成 CPU。記錄辨識時間。
  5. P5 背景存活：模型載入後留在背景錄音 10 分鐘，每 5 秒記一次 footprint 與可用記憶體。之後讀裝置上的 JetsamEvent 報告確認有沒有被結束。
  6. P6（可選）：加上 increased-memory-limit 後重跑 P1，比較 `os_proc_available_memory()`。
- **機型**：A14（4 GB）必測，另加 A16、A18 各一台（與既有 iOS 計畫相同）。
- **判讀**：P3 失敗而 P4 可用時，iPhone 走「前景 GPU、背景 CPU」。依 Mac 的 CPU 實測（RTF 2.96），預期 P4 太慢。P3、P4 都不可用時，iPhone 只能在前景辨識，或改走 Core ML。

## 6. 計畫（問題 4）

### 6.1 Mac

預算：Spec 034 OD8 規定輸入法程序加 helper 子程序合計 ≤ 1,300 MB。QW20 的前置條件是 decision model 關閉。現況在這個條件下已經通過（推論：1,120.9 ＋ 32–53 ≈ 1,174 MB）。

本研究的目標比較嚴：decision model **開啟**時合計仍 ≤ 1,300 MB。以下的合計都是推論：把兩個程序各自量到的最高值相加。輸入法程序載入 decision model 時的數字有兩個來源：Spec 033 Stage 3 的 405–460 MB，與 Spec 034 QW20 引用的「另加 468–521 MB」。表內用 460 MB；用 521 MB 時每一列再加約 60–110 MB。

| 組合 | 輸入法程序 MB | helper 峰值 MB（量到的最高值） | 合計 MB | 判斷 |
| --- | --- | --- | --- | --- |
| 現況：現用權重，decision model 在輸入法程序 | 405–460 | 1,120.9 | 1,581 | 超出 |
| E8，decision model 在輸入法程序 | 405–460 | 883.7 | 1,344 | 超出 44 MB |
| E6，decision model 在輸入法程序 | 405–460 | 844.0 | 1,304 | 超出 4 MB |
| E6 ＋ `memoryLimit` 餘裕 45 MB | 405–460 | 約 810（844.0 − 34.5） | 約 1,270 | 低於，餘裕約 30 MB，證據弱；輸入法程序用 521 MB 算時超出 |
| **E8 ＋ 共用選字（方案 C）** | 32–53 | 883.7 ＋ 選字的暫存（未量） | 約 940 | 低於，餘裕約 360 MB |
| E6 ＋ 共用選字 | 32–53 | 844.0 ＋ 選字的暫存（未量） | 約 900 | 低於 |

- helper 的最高值取自 `mem60` 10 輪與整句評測。兩者的取樣次數不同：現況的 1,120.9 MB 是 `ascend_test` 4 輪中的最高值（§2.1 的 1 輪加 §2.2 的 3 輪）；E8、E6 的整句評測每個資料集只有 1 輪。所以 E8、E6 兩列偏樂觀，真正的最高值可能再高數十 MB。「不共用就超出」的結論不受影響。
- QW20 的工作量包含預覽（錄音中的即時辨識）。本研究沒有量預覽。
- 共用選字時，helper 多出選字 prompt 的 KV cache 與 activations。這個量沒有量。prefill 148 個 token 的 KV cache 是 17 MB（推論），選字 prompt 應該同一個數量級。

建議的步驟：

1. **轉檔**：用 `scripts/mkvariant.py` 從 `mlx-community/Qwen3-ASR-0.6B-bf16` 產生 E8 權重（537.6 MB）。decoder 與 embedding 的張量和現用檔逐一相同（實測，R4 對照 1,005／1,005）。
2. **載入**：`mlx-audio-swift` v0.2.1 的載入程式跳過 `audio_tower` 的量化（`Qwen3ASR.swift` 約第 1876 行）。兩種做法：
   - 在 helper 內自己寫載入程式（估計約 60 行）。它只用公開 API：`Qwen3ASRModel.init(_:)`、`sanitize`、`MLXNN.quantize`、`update(parameters:)`。不需要 fork。**建議這個。** 這是推論：我讀原始碼確認這些 API 是 public，但沒有建置這個載入程式。本研究的量測都用修改過的 `mlx-audio-swift` 複本（`scripts/patch.py` 加的 `allowAudioQuant` 開關）。
   - 或 fork 並改 1 行條件。之後每次升版要重新套用。
3. **`memoryLimit`**：`QwenHelperSettings.memoryLimitBytes` 現在是常數 800 MB。改成「載入後的 MLX active ＋ 餘裕」。先用餘裕 86 MB（10 輪實測）。0／20／45／86 MB 的掃描做完後再決定要不要降。
4. **驗收**：用正式 helper 重跑 Spec 034 的 QW19（準確度）與 QW20（記憶體）。本研究的 QHelper 是探針程式，不是正式 helper。
5. **共用選字**：照 Spec 034 OD11 方案 C 實作。完成後量 helper 的峰值，補上表中「未量」的一格。
6. **之後再做**：精簡 tokenizer（−60 MB）、`maxTokens` 上限。

不共用選字而 decision model 開啟時：沒有一個組合能可靠地守住 1,300 MB。最接近的是 E6 加餘裕 45 MB（約 1,270 MB），餘裕只有約 30 MB，證據只有 3 輪，而且輸入法程序的數字取高值時會超出。所以「decision model 開啟時 ≤ 1,300 MB」實際上要靠共用選字達成。

### 6.2 iPhone

目標預算（建議，待真機確認）：

- 載入後閒置 ≤ 620 MB。E6 在 Mac 是 598.6 MB（1 次）；加精簡 tokenizer 後約 540 MB（推論）。
- 辨識峰值 ≤ 900 MB。E6 在 Mac 量到的最高值是 844.0 MB，加約 55 MB 的執行間變動。
- 卸載後 ≤ 150 MB（tokenizer 保留；Mac 是約 50 ＋ 68.7 MB）。
- 這些是 Mac 的量測值加餘裕。iPhone 的實際值未知，P1 做完後要修訂。

iPhone 用 E6 而不是 E8：iPhone 的上限未知，37.7 MB 的差距比較有價值。準確度風險相同程度地存在，上線前要用更多輪確認。

實驗順序（探針設計見 §5.4）：

1. **P3 背景 GPU**。它決定整個架構，所以最先做。失敗時記憶體數字再好也不能在背景辨識。
2. P1 前景基準與 P2 前景 16 輪。確認 Mac 的結論（GPU 記憶體會歸還）在 iPhone 成立。
3. P5 背景存活 10 分鐘。得到背景可以維持的 footprint。
4. P4 背景 CPU。預期太慢（Mac RTF 2.96），只做 1 句確認數量級。
5. P6 increased-memory-limit。

依 P3 結果分兩條路：

- P3 成功：iPhone 與 Mac 用同一套 MLX 程式。閒置 N 秒後卸載權重，tokenizer 保留。
- P3 失敗：先做「只在前景辨識」（背景只錄音與擋門）。同時評估 Core ML encoder。Core ML 的轉換成本與 ANE 上的準確度都沒有量，要另開一個研究。

### 6.3 程式碼變更

| 位置 | 變更 | 維護成本 |
| --- | --- | --- |
| `Packages/TaipoQwenHelper` | 自己的載入程式（量化 `audio_tower`；未建置，可行性是推論）；`memoryLimit` 改成由載入後的 active 計算；卸載後呼叫 `Memory.clearCache()` | 低。依賴的都是公開 API。`mlx-audio-swift` 升版時要重跑「文字逐句相同」的檢查。 |
| 轉檔腳本（新檔，尚不存在於 repo） | 把 `scripts/mkvariant.py` 收進 repo，記錄來源 revision 與輸出的 sha256 | 低 |
| 模型下載與驗證 | 模型目錄、檔案大小、sha256 改成 E8 的值 | 低。但權重要自己託管（§7）。 |
| `mlx-audio-swift`（第三方） | 不需要改。可選：向上游提議讓 `audio_tower` 依 `config.json` 量化 | 無（不 fork 時） |
| `swift-transformers`（第三方） | 不需要改。`AutoTokenizer` 每次載入漏 10.6 MB：helper 只載入 1 次，所以 Mac 不受影響。iPhone 上保留 tokenizer 或換精簡版。可選：向上游回報 | 無 |
| `mlx-swift`（第三方） | 不需要改 | 無 |

vendoring（把第三方原始碼複製進 repo）在這個計畫裡不需要。

## 7. 待 Owner 決定

1. **Mac 用 E8 還是 E6？** 建議 E8 加共用選字。E6 多省 37.7 MB，但離失效的 5-bit 只差 1 bit。
2. **權重的託管與散布。** E8、E6 是自己轉檔的檔案，Hugging Face 上沒有同一份。Qwen3-ASR 是 Apache-2.0，可以再散布，但要決定放在哪裡、附上 LICENSE 與變更說明。（`moona3k` 的檔案也是 encoder 8-bit，537.5 MB，但不是官方或 `mlx-community` 的來源。）
8. **是否另開 Core ML encoder 的研究。** 本研究沒有做原型（§2.1）。P3 失敗時，它是 iPhone 背景辨識唯一保有 Qwen 準確度的路。
3. **Spec 034 要修訂的地方**：`memoryLimit` 從常數改成隨權重計算；模型目錄與 sha256；記憶體預算的數字。
4. **是否核准真機探針（§5.4）**，以及可用的機型。A14（4 GB）是必測。
5. **是否向上游回報**：`swift-transformers` 的 tokenizer 漏記憶體；`mlx-audio-swift` 的 `audio_tower` 量化。兩者都是對外發布，需要 Owner 逐項同意。
6. **設定 F 的去留。** 量不到效果。建議保留已實作的程式，但從預算與文件的「省記憶體措施」中移除。
7. **「decision model 開啟時合計 ≤ 1,300 MB」是否要寫進 Spec 034？** 現行 QW20 的前置條件是 decision model 關閉。不共用選字時這個目標沒有可靠的組合（§6.1）。

## 8. 下載與規則

### 8.1 下載

| 名稱 | 大小 | 授權 | 用途 |
| --- | --- | --- | --- |
| `mlx-community/Qwen3-ASR-0.6B-bf16`（Hugging Face，revision `eae2b51f9626`） | `model.safetensors` 1,564.9 MB（sha256 前 16 碼 `a6e635fd9c8dfd5c`） | Apache-2.0 | 轉檔的來源 |
| `opencc` 1.4.2（PyPI，由 `uv` 安裝） | 小於 5 MB（沒有精確量） | Apache-2.0 | `scripts/gscore.py` 的繁簡正規化 |
| Python 環境：`mlx` 0.32.4、`mlx-qwen3-asr` 0.4.4 等（依 Stage 0 的 lock 重建） | 沒有精確量 | MIT、Apache-2.0 | 轉檔與 CPU 對照 |

SwiftPM 的相依套件是從 Stage 0 探針目錄複製的（347 MB），沒有新的下載。§2.9 CPU 對照用的 `moona3k/mlx-qwen3-asr-0.6b-4bit` 權重是 Stage 0 已下載的 Hugging Face cache，本次沒有重新下載。沒有使用付費雲端。

### 8.2 量測的限制

- 機器 load 經常高於 10（最高 224.2）。每個數字旁都有 load 範圍。同一設定的峰值在各次執行之間會變動：`mem60` 10 輪的範圍是中位數的 ±6%（G 990.3–1,090.1 MB）；整句評測 `ascend_test` 3 輪的範圍是 106–135 MB（G 1,014.5–1,120.9 MB，F 1,011.6–1,147.0 MB）。變動與 load 的關係沒有分離出來。所以只有 1 輪或 3 輪的峰值差，小於約 100 MB 時不能下結論。延遲的數字受 load 影響大，本報告不對延遲下結論。
- 原訂 10 輪的項目只有 `mem60` 的 G、F、E8、E6、E6＋F 做滿 10 輪。`ascend_test` 的 F 對 G、段長、卷積分批、`memoryLimit` 餘裕都只有 3 輪。8 秒段長、解碼上限、encoder 後清 cache、encoder 視窗、Core ML 原型沒有量。
- 整句評測的準確度每個變體只有 1 輪。解碼是 greedy，同一個權重的輸出是確定的（G 的 10 輪文字完全相同），所以輪數不影響 MER。
- 所有量測都用研究用的探針程式（QHelper build 2，sha256 前 16 碼 `c749fb056641bd01`），不是正式的 `TaipoQwenHelper`。01:47Z 的第 1 版探針沒有記錄 sha256；它用在 §1.2、§2.1 的整句評測（base、E8、E6、E4）與 §4.1。
- iPhone 的部分全部是文獻與 Mac 代理實驗。沒有任何真機數字。

### 8.3 規則上的失誤

- 詞表修剪第一次的保留清單漏了 prompt 用的換行 token，產生一輪無效結果（§2.4）。已修正並重跑。
- 等待背景工作時用了前景的 `sleep` 迴圈，有 2 次超時。
- 一次 `kill` 指令的參數是空的（沒有結束任何程序），之後用明確的 pid 重做。
- 沒有 commit、沒有 push、沒有碰 PR #41、沒有寫入主要 worktree 或已安裝的模型目錄、沒有讀取私人語料、輸出不含辨識文字。
