# Exp 2 低記憶體離線候選引擎基準報告（`SenseVoice-Small int8` vs `Breeze q4_0` vs `Breeze q5_0`）

- **日期／UTC 時間窗**：`2026-11-23`（`2026-11-23T07:58:04Z` – `08:19:48Z`）
- **程式版本 Provenance**：
  - Exp 2 提交：`9193502`（`919350283b5c0acebedcb24a5387ca2f6fff0363`，於 `TaipoSherpa` 新增 `SherpaOfflineRecognizer` 與 `taipo-asr` 的 `breeze-q4_0` / `sensevoice-int8-auto` / `sensevoice-int8-zh`）；最終計分經 `55a9fe5`（`git_dirty: false`）驗證一致。
  - 基準參考提交：`1ca4d7b` / `55a9fe5`（Exp 1 產出並驗證之 `taipo-asr` `breeze-q5_0` 與 `zipformer-int8-beam` 數據）。
  - 9 份全量公開摘要（3 候選引擎 × 3 資料集）皆通過 `--verify-manifest` 與 `PrivacyScanner`；9 份 `--limit 50` 提前淘汰子集摘要（取檔案前 50 句）不帶 `--verify-manifest`（`corpus_sha256: "unmanifested"`），亦全數通過 `PrivacyScanner`。
- **硬體與並發負載揭露**：
  - `MacBookPro18,3`（`Apple M1 Pro`、`32 GiB`、`macOS 26.3 build 25D125`）
  - 開始（`07:58:04Z`）：`load averages: 136.16 47.21 24.41`、`CPU usage: 75.84% user, 24.15% sys, 0.0% idle`（註：Fable 同時在隔離 worktree 進行 Exp 1 Stage 5 建置與測試，導致前期 CPU 滿載，ONNX CPU 引擎 `RTF` 屬保守實測值）
  - 結束（`08:19:48Z`）：`load averages: 45.03 44.41 35.08`、`CPU usage: 20.22% user, 20.76% sys, 59.0% idle`

---

## 1. 受測模型與磁碟 Provenance（零新模型進 git）

| 引擎代號 | 模型檔案與版本 | 檔案大小 | SHA-256 | 執行後端 |
|---|---|---:|---|---|
| `taipo-asr`（基準） | `ggml-breeze-asr-25-q5_0.bin` | `1,080,732,091 B` (`1.08 GB`) | `f51573bd6ef9b1fac0bd09a1652eda58a1a638d824a08771ccdee1102fe5990a` | `whisper.cpp` Metal |
| `breeze-q4_0` | `ggml-breeze-asr-25-q4_0.bin` | `888,932,891 B` (`888.9 MB`) | `080a8a139540e3bbf6f8f335097c1a7697f330369edb65d670d5778c4482d0e4` | `whisper.cpp` Metal |
| `sensevoice-int8-zh` | `sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09`（`lang="zh"`, `use_itn=1`） | `237,115,547 B` (`model.int8.onnx`) + `315,894 B` (`tokens.txt`) | `12ca1a2ae7ecf3e0019ef2822307ee0b5cadc9196569e379b4c4026f8205276d` / `f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc` | `sherpa-onnx v2.0.3` CPU (4 threads) |
| `sensevoice-int8-auto` | 同上（`lang="auto"`, `use_itn=1`） | 同上 | 同上 | `sherpa-onnx v2.0.3` CPU (4 threads) |
| `zipformer-int8-beam`（Exp 1 對照） | `sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20` | — | 參見 Exp 1 報告 | `sherpa-onnx v2.0.3` 100 ms 串流 |

凍結 Tier 1 資料集沿用 Exp 1（`common_voice_zh_tw` `c0ab2c79...`, `ascend_test` `519e1cbb...`, `ascend_mixed` `830ceef7...`），零重複下載或更動。

---

## 2. Observed 全集效能與精度對照表

`ΔMER = MER_breeze_q5_0 − MER_candidate`（負值代表候選落後；95% CI 包含 `0` 代表統計上與 `Breeze q5_0` 無顯著差異）。記憶體以 `/usr/bin/time -l` 量測（十進位 MB，`1 MB = 10^6 B`）。

### 2.1 `common_voice_zh_tw`（`n = 300`，台灣口音繁中）

| 引擎 | `MER_raw` | `MER_s2twp_filler` | 95% CI | `ΔMER` vs `q5_0` | Δ 95% CI | `P(better)` | `Imp / Tied / Reg` | RTF | 單次音檔耗時 (`300` 句) | Peak / MaxRSS | Verdict |
|---|---:|---:|---|---|---|---:|---|---:|---:|---:|---|
| `taipo-asr` (`breeze-q5_0`) | `8.53%` | **`8.44%`** | `[6.59%, 10.48%]` | — | — | — | — | `0.3005` | `389.86 s` | `2,076.7 / 2,066.5 MB` | `HOLD_REVIEW` |
| `sensevoice-int8-zh` | `36.83%` | **`8.88%`** | `[7.36%, 10.54%]` | **`-0.44 pp`** | `[-2.19, +1.32]` | `0.295` | `45 / 186 / 69` | **`0.0269`** | **`34.65 s`** | **`683.5 / 703.8 MB`** | **`PASS_PROMOTE`** |
| `sensevoice-int8-auto` | `37.09%` | `9.28%` | `[7.67%, 11.02%]` | `-0.84 pp` | `[-2.65, +0.98]` | `0.169` | `44 / 183 / 73` | `0.0429` | `54.98 s` | `705.5 / 725.2 MB` | **`PASS_PROMOTE`** |
| `breeze-q4_0` | `9.37%` | `9.24%` | `[7.32%, 11.33%]` | `-0.80 pp` | `[-1.82, +0.18]` | `0.052` | `14 / 260 / 26` | `0.2628` | `329.71 s` | `1,873.4 / 1,820.4 MB` | `PASS_PROMOTE` |
| `zipformer-int8-beam` (Exp 1) | `44.74%` | `19.77%` | `[16.46%, 23.29%]` | `-11.33 pp` | `[-14.68, -8.12]` | `0.000` | `34 / 145 / 121` | `0.0476` | `60.11 s` | `400.9 / 424.3 MB` | `FAIL_STOP_LOSS` |

### 2.2 `ascend_test`（`n = 350`，中／英／混語隨機測試抽樣）

| 引擎 | `MER_raw` | `MER_s2twp_filler` | 95% CI | `ΔMER` vs `q5_0` | Δ 95% CI | `P(better)` | `Imp / Tied / Reg` | RTF | 單次音檔耗時 (`350` 句) | Peak / MaxRSS | Verdict |
|---|---:|---:|---|---|---|---:|---|---:|---:|---:|---|
| `taipo-asr` (`breeze-q5_0`) | `16.04%` | **`16.63%`** | `[14.64%, 18.82%]` | — | — | — | — | `0.4925` | `426.58 s` | `2,078.2 / 2,061.6 MB` | `FAIL_STOP_LOSS` |
| `sensevoice-int8-auto` | `39.52%` | **`17.19%`** | `[15.18%, 19.53%]` | `-0.56 pp` | `[-2.30, +1.21]` | `0.257` | `89 / 168 / 93` | **`0.0185`** | **`16.94 s`** | **`668.4 / 689.5 MB`** | `FAIL_STOP_LOSS`（與 `q5_0` 打平） |
| `sensevoice-int8-zh` | `39.78%` | `17.35%` | `[15.27%, 19.70%]` | `-0.72 pp` | `[-2.60, +1.15]` | `0.218` | `93 / 159 / 98` | `0.0188` | **`16.88 s`** | **`659.7 / 680.8 MB`** | `FAIL_STOP_LOSS`（與 `q5_0` 打平） |
| `breeze-q4_0` | `17.09%` | `17.49%` | `[15.38%, 19.80%]` | `-0.85 pp` | `[-1.70, -0.06]` | `0.015` | `18 / 300 / 32` | `0.4402` | `381.35 s` | `1,880.7 / 1,849.0 MB` | `FAIL_STOP_LOSS` |
| `zipformer-int8-beam` (Exp 1) | `44.70%` | `22.59%` | `[20.15%, 25.27%]` | `-5.96 pp` | `[-8.32, -3.64]` | `0.000` | `74 / 145 / 131` | `0.0510` | `44.57 s` | `402.1 / 423.5 MB` | `FAIL_STOP_LOSS` |

### 2.3 `ascend_mixed`（`n = 350`，中英夾雜 `code-switching` 子集）

| 引擎 | `MER_raw` | `MER_s2twp_filler` | 95% CI | `ΔMER` vs `q5_0` | Δ 95% CI | `P(better)` | `Imp / Tied / Reg` | RTF | 單次音檔耗時 (`350` 句) | Peak / MaxRSS | Verdict |
|---|---:|---:|---|---|---|---:|---|---:|---:|---:|---|
| `taipo-asr` (`breeze-q5_0`) | `15.94%` | **`15.63%`** | `[14.09%, 17.22%]` | — | — | — | — | `0.3044` | `442.48 s` | `2,014.5 / 2,009.9 MB` | `FAIL_STOP_LOSS` |
| `sensevoice-int8-zh` | `38.09%` | **`15.69%`** | `[14.21%, 17.25%]` | **`-0.06 pp`** | `[-1.59, +1.49]` | `0.465` | `126 / 71 / 153` | `0.0171` | **`25.57 s`** | **`656.2 / 679.1 MB`** | `FAIL_STOP_LOSS`（與 `q5_0` 打平） |
| `sensevoice-int8-auto` | `37.87%` | `15.72%` | `[14.27%, 17.27%]` | `-0.10 pp` | `[-1.59, +1.41]` | `0.445` | `119 / 81 / 150` | **`0.0168`** | **`25.43 s`** | `760.9 / 782.7 MB` | `FAIL_STOP_LOSS`（與 `q5_0` 打平） |
| `breeze-q4_0` | `16.44%` | `16.17%` | `[14.62%, 17.73%]` | `-0.54 pp` | `[-1.31, +0.20]` | `0.074` | `33 / 270 / 47` | `0.2786` | `405.19 s` | `1,879.1 / 1,824.4 MB` | `FAIL_STOP_LOSS` |
| `zipformer-int8-beam` (Exp 1) | `45.51%` | `23.63%` | `[21.65%, 25.77%]` | `-8.01 pp` | `[-10.11, -6.00]` | `0.000` | `81 / 57 / 212` | `0.0529` | `77.33 s` | `404.2 / 424.7 MB` | `FAIL_STOP_LOSS` |

---

## 3. 脫敏錯誤分類比較（`ErrorBreakdown` 僅計數，零文字）

| 資料集 | 引擎 | `simplified_residual` | `zh_homophone_or_near` | `en_term_oov_or_split` | `omission_or_truncation` | `insertion_or_filler_miss` |
|---|---|---:|---:|---:|---:|---:|
| `common_voice_zh_tw` | `breeze-q5_0` | `9` | `163` | `9` | `7` | `11` |
| | `sensevoice-int8-zh` | `631` | `186` | **`0`** | `11` | **`3`** |
| | `sensevoice-int8-auto` | `628` | `191` | `0` | `14` | `4` |
| | `breeze-q4_0` | `9` | `181` | `15` | `9` | `3` |
| `ascend_test` | `breeze-q5_0` | `13` | `122` | **`95`** | `243` | `48` |
| | `sensevoice-int8-auto` | `720` | **`116`** | `186` | **`168`** | `56` |
| | `sensevoice-int8-zh` | `724` | **`97`** | `207` | **`163`** | `64` |
| | `breeze-q4_0` | `13` | `130` | `110` | `248` | `46` |
| `ascend_mixed` | `breeze-q5_0` | `17` | **`142`** | **`171`** | `417` | `80` |
| | `sensevoice-int8-zh` | `1,171` | `166` | `353` | **`160`** | `134` |
| | `sensevoice-int8-auto` | `1,156` | `183` | `345` | **`176`** | `111` |
| | `breeze-q4_0` | `15` | `149` | `160` | `449` | `80` |

---

## 4. `n = 50` 提前淘汰閘門表現

- `common_voice_zh_tw`（`n = 50`）：三組候選 `ci95Lower` 皆在 `7.14%–8.10% ≤ 12.0%`，全數給出 `UNDERPOWERED_INCONCLUSIVE`，收滿 `300` 句後全數 **`PASS_PROMOTE`**（零誤殺）。
- `ascend_test`（`n = 50`）：三組皆在 `n = 50` 給出 `EARLY_ELIMINATED`，全集 `n = 350` 同樣 `FAIL_STOP_LOSS`。
- `ascend_mixed`（`n = 50`）：三組皆在 `n = 50` 給出 `EARLY_ELIMINATED`，全集 `n = 350` 同樣 `FAIL_STOP_LOSS`（但 `sensevoice-int8-*` 的 `ΔMER` 與 `breeze-q5_0` 實際統計打平，顯示兩者在中英混語都不容易低於 12%，缺口在後續情境決策層而非純聲學重抽樣）。

---

## 5. Observed 結論 vs Inference 與「Experimental Feature Flag 本地試用」建議

### Observed（已驗證事實）
1. **`SenseVoice-Small int8`（`2025-09-09`）達成與 `Breeze q5_0` 統計相當的辨識率，同時快 11–26 倍、省約 3 倍記憶體**：
   - `common_voice_zh_tw`：`sensevoice-int8-zh` 達成 **`8.88% MER`**（對比 `breeze-q5_0` **`8.44%`**，Δ `-0.44 pp`，CI `[-2.19, +1.32]`，**`PASS_PROMOTE`**）。
   - `ascend_mixed`：`sensevoice-int8-zh` 達成 **`15.69%`**（對比 `breeze-q5_0` **`15.63%`**，Δ `-0.06 pp`，CI `[-1.59, +1.49]`，`P(better) = 0.465`，實質打平）。
   - **速度**：即使在 Fable 並發編譯的高負載下，`SenseVoice` 在 350 句只需 **`16.9–25.6 s`**（`RTF 0.017–0.027`，單句平均 `~50 ms`），反觀 `Breeze q5_0` 需 **`390–442 s`**（`RTF 0.30–0.49`）。
   - **記憶體**：`sensevoice-int8-zh` 物理 `peak memory footprint` 僅 **`656.2–683.5 MB`**（`maxrss 679.1–703.8 MB`），低於 Owner 設定的語音執行峰值目標 `≤ 700–800 MB`，且比 `Breeze q5_0`（`2,014.5–2,078.2 MB`）減少約 **`1.35 GB`（約 3.1 倍）**；磁碟體積僅 `237 MB` vs `1.08 GB`。
2. **`breeze-q4_0` 性價比不足**：精度比 `q5_0` 微降 `0.54–0.85 pp`，但進程峰值仍高達 **`1,873–1,881 MB`**、RTF 仍達 **`0.26–0.44`**，未真正解決 Breeze 的重載瓶頸。
3. **誤差結構高度互補**：`SenseVoice` 在混語集上的**漏字數比 `Breeze q5_0` 少一半以上**（`160–176` vs `417`），且經過 `OpenCC s2twp` 即可消除幾乎全部繁簡差異（`simplified_residual` `628–1,171`）；目前相較 Whisper 最大的剩餘劣勢集中於英文 OOV 詞拼寫（`ascend_mixed` `en_oov` `345–353` vs Breeze `171`）。

### Inferences（推論與產品／技術路線建議）
1. **`SenseVoice-Small int8`（`lang="zh"`＋`OpenCC s2twp`）已經夠格上線到 Experimental Feature Flag 供你本地試用**：
   - 你現在按住右 Shift 說話，原本要等 Metal `Breeze q5_0` 約 1–1.5 秒且吃掉 ~2 GB RAM；換成開啟實驗開關後的 `SenseVoice-Small int8`，放開按鍵後幾乎瞬間出字（`RTF ~0.02–0.03`），峰值記憶體落在 **`~660–684 MB`**，繁中準度統計打平（`8.88% vs 8.44%`）。
   - 風險控制：以 `Experimental Feature Flag`（預設關閉 `Breeze q5_0`，一鍵切換 `SenseVoice-Small int8`＋繁簡轉換）設計並補 Spec / 單元測試後再安裝到本機試用，遇到極少數英文混雜詞辨識不準時可隨時切回或搭配後續蒸餾改錯層補強。
2. **這組實驗同時為「蒸餾小型決策器」指明最有效率的投資方向**：
   - `Breeze` 慢在 **自回歸 Decoder** 逐 token 生成且 KV cache 巨大；`SenseVoice` 是 **非自回歸（Non-autoregressive encoder-only）**，所以才會達到 `RTF 0.017`。
   - 最有護城河的下一步：**用 `SenseVoice-Small int8` 當極速低記憶體聲學端（~50 ms / ~680 MB），後面掛一顆專攻「繁中同音錯字＋中英技術混語修正＋個人零詞包情境記憶」的輕量蒸餾決策模型**——在我們看來，這有機會同時打贏單獨跑 `Breeze q5_0`（精度）、打贏記憶體上限（`≤ 800 MB`）、也把離線 `Teacher LLM` 每月演進直接轉化為產品複利。
