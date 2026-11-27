# Exp 1 Tier 1 公開多說話者串流 ASR 基準報告（Spec 029 / Y14）

- **日期／UTC 時間窗**：`2026-11-23`（轉錄基準：`2026-11-23T07:05:43Z` – `07:35:23Z`；Round-1 修正後全量純計分：`55a9fe5`）
- **程式版本 Provenance**：
  - 轉錄執行提交：`1d25feb`（`1d25febea3befa6f976103c2d32fc2fb03aa810b`，Phase 1 `TaipoSherpa` 與 `taipo-asr` Spec 029 實作）
  - 閘門與最終計分提交：`55a9fe5`（`55a9fe5f86fbfcaaba73955c20a02b40868006d8`，承接 `1ca4d7b` 修正 `n >= 300` 判定，並修正 `Y4` `endpoints == 0` 過濾、`ED3` 延遲門檻、`Y12` 降級、與 `Y16` 標準輸出保護，`git_dirty: false`）
  - Tier 1 語料已預先凍結 SHA-256 manifest；兩次提交之間音檔、參考文本與轉錄 JSONL 皆未更動，**12 份全量公開摘要 JSON（4 引擎 × 3 資料集）皆通過 `--verify-manifest` 與 `PrivacyScanner`；9 份 `--limit 50` 提前淘汰子集摘要（取檔案前 50 筆有序句）不帶 `--verify-manifest`（`corpus_sha256` 為 `"unmanifested"`），亦全數通過 `PrivacyScanner` 檢核**。
  - **規則與子集重疊揭露**：`ascend_test`（`n=350`）與 `ascend_mixed`（`n=350`）均抽樣自同一 `CAiRE/ASCEND` `test` split，兩者存在部分重疊樣本，各自以獨立凍結之 SHA-256 manifest 追蹤；`--limit 50` 提前淘汰檢查依檔案行序取前 `50` 句（非隨機抽樣）。`taipo-asr`（基準引擎）亦產出同格式摘要 JSON，於本實驗的 `8%/12%` 基準下呈 `HOLD_REVIEW` / `FAIL_STOP_LOSS`。`1d25feb` 凍結 JSONL 內的 `rule2_s` 為單精度 `0.6000000238418579`（自 `55a9fe5` 起新增與後續轉錄改為雙精度 `0.6`）。
- **硬體與環境**：`MacBookPro18,3`（`Apple M1 Pro`、`32 GiB` / `34,359,738,368 B`、`macOS 26.3 build 25D125`）
- **系統負載揭露（轉錄期間）**：
  - 開始（`07:05:43Z`）：`load averages: 13.72 12.08 10.44`、`CPU usage: 9.99% user, 14.90% sys, 75.10% idle`
  - 結束（`07:35:23Z`）：`load averages: 10.45 9.12 8.66`、`CPU usage: 18.9% user, 20.47% sys, 61.43% idle`
- **串流設定與熱詞 Provenance**：
  - 分塊：`100 ms`（`1,600 samples` @ 16 kHz mono PCM16）+ `0.8 s` trailing silence；`numThreads = 2`、`maxActivePaths = 4`、`rule1 = 2.4 s`、`rule2_s = 0.6 s`、`rule3 = 20.0 s`。
  - 熱詞檔：`~/Library/Application Support/Taipo/asr-eval-public/generic_tech_hotwords.txt`（50 筆通用軟體／硬體術語，未從任何測試集萃取答案，零洩漏對照，weighting `--hotwords-score 1.5`，搭配 `bpe.vocab` 與 `modified_beam_search`）。
  - 主指標管線：`OpenCC 1.4.2 (s2twp)` → `FillerFilter.clean(_:)` → `MER_s2twp_filler`；Bootstrap：`SplitMix64(seed: 2026)` 10,000 次句級成對重抽。

---

## 1. Tier 1 公開測試集與凍結 Manifest

所有測試語料皆存放於 git 工作樹外（`~/Library/Application Support/Taipo/asr-eval-public/`），本報告零原文句子、零轉錄文字、零 `/Users/<name>/` 路徑。

| 資料集目錄 | 來源與 Split | 授權 | 句數 `n` | 總音訊時長 | 參考文本正規化 | 語言／說話者分佈 | 凍結 `corpus_sha256` |
|---|---|---|---:|---:|---|---|---|
| `common_voice_zh_tw` | `OpenFormosa/common_voice_25_zh-TW` (`test`) | `CC0-1.0` | `300` | `1,248.05 s` | 原生 `zh-TW`（未改寫） | `247` 位獨立 `client_id`（台灣口音繁中） | `c0ab2c793c0263cd8078ce908a2bb24a45bc079db20319053fa5bd3a599be2b8` |
| `ascend_test` | `CAiRE/ASCEND` (`test` 均勻抽樣) | `CC-BY-SA-4.0` | `350` | `863.04 s` | `opencc==1.4.2 s2twp`（已排除 `36` 筆含 `[...]`/`<...>` 標記句） | `zh: 191` / `en: 60` / `mixed: 99`（從 `1,279` 有效句以 `seed=2026` 抽樣） | `519e1cbb513dac35a766bab6886ef50f081f45617b826e81de302af9a72549b8` |
| `ascend_mixed` | `CAiRE/ASCEND` (`test` `mixed` 子集) | `CC-BY-SA-4.0` | `350` | `1,447.99 s` | `opencc==1.4.2 s2twp` | `mixed: 350`（依明確 `language=mixed` 欄位從 `358` 有效句以 `seed=2026` 抽樣） | `830ceef7725bd30ee754cd5db1848f9be5d1a17aa42ffa6f0f912154c054f282` |

> [!NOTE]
> `CAiRE/ASCEND` 原文為簡體中文，`OpenCC s2twp` 與候選端使用完全相同之 `opencc==1.4.2 s2twp` 版本，使 `breeze-q5_0`（繁中輸出）與 `zipformer`（簡中輸出經 `s2twp`）在一致繁體標準下比較。

---

## 2. Observed 實測結果：三資料集 × 四引擎總覽

以下數值來自 `55a9fe5` 產出且經 `PrivacyScanner` 檢核之 `summary_*.json`、對應計分 stdout 與 `/usr/bin/time -l` 量測（十進位 MB，`1 MB = 10^6 B`）；`ΔMER = MER_champion − MER_candidate`（負值代表候選比基準 `breeze-q5_0` 退步）。`ep p50 / p95` 僅統計實際觸發 endpoint（`endpoints > 0`）的句子。

### 2.1 `common_voice_zh_tw`（`n = 300`，台灣口音繁中）

| 引擎 | `MER_raw` | `MER_s2twp_filler` | 95% CI | `ΔMER` vs Breeze | Δ 95% CI | `P(better)` | `Imp / Tied / Reg` | RTF | `1st_tok p50` | `ep p50 / p95`（僅 `ep>0`） | 未觸發 (`ep=0`) | 單進程 Peak / MaxRSS | Verdict |
|---|---:|---:|---|---|---|---:|---|---:|---:|---:|---:|---:|---|
| `taipo-asr` (`breeze-q5_0` 基準) | `8.53%` | **`8.44%`** | `[6.59%, 10.48%]` | — | — | — | — | `0.3005` | —（整句離線） | —（整句離線） | — | `2,076.7 / 2,066.5 MB` | `HOLD_REVIEW` |
| `zipformer-int8-greedy` | `44.47%` | `19.50%` | `[16.19%, 23.01%]` | `-11.06 pp` | `[-14.40, -7.79]` | `0.000` | `32 / 153 / 115` | **`0.0396`** | `54.5 ms` | `10.99 / 11.74 ms` | `2/300` | `399.3 / 420.6 MB` | `FAIL_STOP_LOSS` |
| `zipformer-int8-beam` | `44.74%` | `19.77%` | `[16.46%, 23.29%]` | `-11.33 pp` | `[-14.68, -8.12]` | `0.000` | `34 / 145 / 121` | `0.0476` | `66.0 ms` | `13.36 / 13.96 ms` | `2/300` | `400.9 / 424.3 MB` | `FAIL_STOP_LOSS` |
| `zipformer-int8-beam-hotwords` | `44.74%` | `19.77%` | `[16.46%, 23.29%]` | `-11.33 pp` | `[-14.68, -8.12]` | `0.000` | `34 / 145 / 121` | `0.0480` | `66.1 ms` | `13.49 / 14.08 ms` | `2/300` | `414.2 / 435.7 MB` | `FAIL_STOP_LOSS` |

### 2.2 `ascend_test`（`n = 350`，中／英／混語隨機測試抽樣）

| 引擎 | `MER_raw` | `MER_s2twp_filler` | 95% CI | `ΔMER` vs Breeze | Δ 95% CI | `P(better)` | `Imp / Tied / Reg` | RTF | `1st_tok p50` | `ep p50 / p95`（僅 `ep>0`） | 未觸發 (`ep=0`) | 單進程 Peak / MaxRSS | Verdict |
|---|---:|---:|---|---|---|---:|---|---:|---:|---:|---:|---:|---|
| `taipo-asr` (`breeze-q5_0` 基準) | `16.04%` | **`16.63%`** | `[14.64%, 18.82%]` | — | — | — | — | `0.4925` | —（整句離線） | —（整句離線） | — | `2,078.2 / 2,061.6 MB` | `FAIL_STOP_LOSS` |
| `zipformer-int8-greedy` | `45.51%` | `23.77%` | `[21.21%, 26.57%]` | `-7.14 pp` | `[-9.58, -4.78]` | `0.000` | `68 / 147 / 135` | **`0.0421`** | `21.2 ms` | `10.61 / 11.54 ms` | `101/350` | `421.3 / 442.6 MB` | `FAIL_STOP_LOSS` |
| `zipformer-int8-beam` | `44.70%` | `22.59%` | `[20.15%, 25.27%]` | `-5.96 pp` | `[-8.32, -3.64]` | `0.000` | `74 / 145 / 131` | `0.0510` | `25.3 ms` | `13.31 / 13.84 ms` | `88/350` | `402.1 / 423.5 MB` | `FAIL_STOP_LOSS` |
| `zipformer-int8-beam-hotwords` | `44.86%` | `22.86%` | `[20.40%, 25.58%]` | `-6.22 pp` | `[-8.67, -3.82]` | `0.000` | `75 / 144 / 131` | `0.0514` | `25.2 ms` | `13.36 / 13.99 ms` | `89/350` | `403.5 / 425.0 MB` | `FAIL_STOP_LOSS` |

### 2.3 `ascend_mixed`（`n = 350`，中英夾雜 `code-switching` 子集）

| 引擎 | `MER_raw` | `MER_s2twp_filler` | 95% CI | `ΔMER` vs Breeze | Δ 95% CI | `P(better)` | `Imp / Tied / Reg` | RTF | `1st_tok p50` | `ep p50 / p95`（僅 `ep>0`） | 未觸發 (`ep=0`) | 單進程 Peak / MaxRSS | Verdict |
|---|---:|---:|---|---|---|---:|---|---:|---:|---:|---:|---:|---|
| `taipo-asr` (`breeze-q5_0` 基準) | `15.94%` | **`15.63%`** | `[14.09%, 17.22%]` | — | — | — | — | `0.3044` | —（整句離線） | —（整句離線） | — | `2,014.5 / 2,009.9 MB` | `FAIL_STOP_LOSS` |
| `zipformer-int8-greedy` | `46.36%` | `24.62%` | `[22.62%, 26.75%]` | `-8.99 pp` | `[-11.06, -7.03]` | `0.000` | `77 / 59 / 214` | **`0.0388`** | `21.2 ms` | `10.54 / 11.41 ms` | `58/350` | `400.5 / 426.0 MB` | `FAIL_STOP_LOSS` |
| `zipformer-int8-beam` | `45.51%` | `23.63%` | `[21.65%, 25.77%]` | `-8.01 pp` | `[-10.11, -6.00]` | `0.000` | `81 / 57 / 212` | `0.0529` | `27.3 ms` | `13.97 / 17.40 ms` | `56/350` | `404.2 / 424.7 MB` | `FAIL_STOP_LOSS` |
| `zipformer-int8-beam-hotwords` | `45.55%` | `23.73%` | `[21.73%, 25.87%]` | `-8.10 pp` | `[-10.21, -6.09]` | `0.000` | `81 / 61 / 208` | `0.0523` | `27.3 ms` | `14.07 / 18.14 ms` | `56/350` | `418.1 / 439.4 MB` | `FAIL_STOP_LOSS` |

---

## 3. 50 句不對稱提前淘汰閘門驗證（`n = 50` vs 全集）

| 資料集 | 候選引擎 | `n = 50` `MER_s2twp_filler` | `n = 50` 95% CI | `n = 50` Verdict | 全集 `n = 300/350` Verdict | 閘門準確性 |
|---|---|---:|---|---|---|---|
| `common_voice_zh_tw` | `zipformer-int8-greedy` | `19.13%` | `[11.63%, 27.58%]` | `UNDERPOWERED_INCONCLUSIVE`（下界 `11.63% ≤ 12.0%`） | `FAIL_STOP_LOSS` | 保守安全（未誤殺，收滿 300 句後停損） |
| `common_voice_zh_tw` | `zipformer-int8-beam` | `20.87%` | `[13.39%, 29.43%]` | `EARLY_ELIMINATED` | `FAIL_STOP_LOSS` | 提前命中淘汰 |
| `common_voice_zh_tw` | `zipformer-int8-beam-hotwords` | `20.87%` | `[13.39%, 29.43%]` | `EARLY_ELIMINATED` | `FAIL_STOP_LOSS` | 提前命中淘汰 |
| `ascend_test` | `zipformer-int8-greedy` | `39.85%` | `[29.23%, 52.15%]` | `EARLY_ELIMINATED` | `FAIL_STOP_LOSS` | 提前命中淘汰 |
| `ascend_test` | `zipformer-int8-beam` | `40.23%` | `[28.90%, 53.27%]` | `EARLY_ELIMINATED` | `FAIL_STOP_LOSS` | 提前命中淘汰 |
| `ascend_test` | `zipformer-int8-beam-hotwords` | `40.23%` | `[28.90%, 53.27%]` | `EARLY_ELIMINATED` | `FAIL_STOP_LOSS` | 提前命中淘汰 |
| `ascend_mixed` | `zipformer-int8-greedy` | `32.04%` | `[24.71%, 40.17%]` | `EARLY_ELIMINATED` | `FAIL_STOP_LOSS` | 提前命中淘汰 |
| `ascend_mixed` | `zipformer-int8-beam` | `30.26%` | `[23.24%, 37.97%]` | `EARLY_ELIMINATED` | `FAIL_STOP_LOSS` | 提前命中淘汰 |
| `ascend_mixed` | `zipformer-int8-beam-hotwords` | `30.26%` | `[23.24%, 37.97%]` | `EARLY_ELIMINATED` | `FAIL_STOP_LOSS` | 提前命中淘汰 |

**Observed**：`9` 組候選配置中，`8/9` 在前 `50` 句即觸發 `EARLY_ELIMINATED`，僅 `1/9`（`common_voice_zh_tw` `greedy` 下界 `11.63%`）依設計維持 `UNDERPOWERED_INCONCLUSIVE` 直到 `n=300` 才停損；零誤晉級、零誤淘汰。

---

## 4. Option A 實驗期記憶體護欄檢查

- **Exp 0-B（`441810d`）共駐基準（已納入 `PublicEvalSummary.option_a_budget`）**：
  - `zipformer-int8-greedy`：純聲學 `380.4 MB ≤ 430`、並發後 `395.1 MB ≤ 450`、整體峰值 `961.8 MB ≤ 1,050`（`budget_ok = true`）。
  - `zipformer-int8-beam` / `beam-hotwords`：純聲學 `379.3 MB ≤ 430`、並發後 `392.9 MB ≤ 450`、整體峰值 `956.6 MB ≤ 1,050`（`budget_ok = true`）。
- **Exp 1 獨立 `taipo-asr` 進程實測（`/usr/bin/time -l`，跨 300–350 句連續跑完）**：
  - Zipformer 三組物理 `peak memory footprint` 介於 **`399.26–421.28 MB`**（皆 `≤ 430 MB`），`maxrss` 介於 **`420.61–442.61 MB`**（`ascend_test` greedy `442.6 MB` 與 `beam-hotwords` `435.7–439.4 MB` 含 OS page cache，仍低於並發上限 `450 MB`）。
  - 對照基準 `taipo-asr`（`breeze-q5_0` + Metal）：`peak memory footprint` **`2,014.50–2,078.23 MB`**、`maxrss` **`2,009.89–2,066.51 MB`**——**Zipformer 記憶體佔用比 `breeze-q5_0` 低約 5 倍**。

---

## 5. 脫敏錯誤分類（`ErrorBreakdown` 僅計數，零文字）

| 資料集 | 引擎 | `simplified_residual`（簡轉繁可解） | `zh_homophone_or_near`（中文同音/近音替換） | `en_term_oov_or_split`（英文錯拼/斷詞） | `omission_or_truncation`（漏字/截斷） | `insertion_or_filler_miss`（插字/冗字殘留） |
|---|---|---:|---:|---:|---:|---:|
| `common_voice_zh_tw` | `taipo-asr` (`breeze-q5_0`) | `9` | `163` | `9` | `7` | `11` |
| `common_voice_zh_tw` | `zipformer-int8-greedy` | `562` | `361` | `12` | `60` | `6` |
| `common_voice_zh_tw` | `zipformer-int8-beam` | `562` | `389` | `9` | `32` | `15` |
| `common_voice_zh_tw` | `zipformer-int8-beam-hotwords` | `562` | `387` | `12` | `31` | `15` |
| `ascend_test` | `taipo-asr` (`breeze-q5_0`) | `13` | `122` | `95` | `243` | `48` |
| `ascend_test` | `zipformer-int8-greedy` | `699` | `128` | `250` | `243` | `106` |
| `ascend_test` | `zipformer-int8-beam` | `714` | `129` | `246` | `197` | `118` |
| `ascend_test` | `zipformer-int8-beam-hotwords` | `711` | `129` | `250` | `198` | `121` |
| `ascend_mixed` | `taipo-asr` (`breeze-q5_0`) | `17` | `142` | `171` | `417` | `80` |
| `ascend_mixed` | `zipformer-int8-greedy` | `1,133` | `206` | `526` | `272` | `272` |
| `ascend_mixed` | `zipformer-int8-beam` | `1,140` | `215` | `482` | `233` | `296` |
| `ascend_mixed` | `zipformer-int8-beam-hotwords` | `1,137` | `215` | `487` | `234` | `295` |

---

## 6. Observed 結論 vs Inference 判讀與下一步建議

### Observed（已驗證事實）
1. **串流解碼速度快，休止符觸發句延遲低但短句未觸發率需納入考量**：`zipformer-int8` 在 M1 Pro 上三資料集皆達成 `RTF 0.0388–0.0529`（較 `breeze-q5_0` `0.3005–0.4925` 快 **5.8–11.7 倍**），`first_token_p50_ms` `21.2–66.1 ms`；於實際觸發 `endpoint > 0` 的句子中，`endpoint_p50_ms` 為 `10.5–14.1 ms`、`endpoint_p95_ms` 為 `11.4–18.1 ms`（遠低於 `p50 ≤ 300 / p95 ≤ 500 ms` 門檻）。但短句於 `trailingSilenceSeconds = 0.8 s` ＋ `rule2 = 0.6 s` 組合下存在顯著未觸發比例：`common_voice_zh_tw` 為 `2/300`（`0.7%`），`ascend_test` 為 `101/350`（greedy、`28.9%`）／`88/350`（beam、`25.1%`）／`89/350`（beam-hotwords、`25.4%`），`ascend_mixed` 為 `58/350`（greedy、`16.6%`）／`56/350`（beam 與 beam-hotwords、`16.0%`），由結束後 `inputFinished()` 收尾出字。
2. **簡繁轉換消除近半 raw 誤差，但最終準確率仍顯著落後**：Zipformer 原生輸出簡體字，經 `s2twp+filler` 後 `MER` 從 `44.47–46.36%` 降至 `19.50–24.62%`；但三套公開集全數落在 **`FAIL_STOP_LOSS`**（比 `breeze-q5_0` 落後 `5.96–11.33 pp`，`P(better) = 0.000`）。
3. **Breeze `q5_0` 基準本身在中英夾雜與記憶體仍有明顯短板**：`breeze-q5_0` 在台灣中文 `common_voice_zh_tw` 上達 `8.44% MER`（`HOLD_REVIEW`），但在 `ascend_test`（`16.63%`）與 `ascend_mixed`（`15.63%`）同樣出現大量 `omission_or_truncation`（`243 / 417`）與 `en_term_oov_or_split`（`95 / 171`），且單進程記憶體高達 `2.01–2.08 GB`。
4. **`beam` 對中英混語略優於 `greedy`，通用熱詞包未改善公開領域分數**：在 `ascend_test` / `ascend_mixed` 上，`beam`（`22.59% / 23.63%`）較 `greedy`（`23.77% / 24.62%`）改善約 `1.0 pp`（主要減少漏字與英文斷詞）；加入 50 個通用科技熱詞的 `beam-hotwords` 結果為 `19.77% / 22.86% / 23.73%`。

### Inferences（推論與架構建議）
1. **簡繁管線並非瓶頸**：`OpenCC s2twp`（加少量台灣慣用詞對齊）可完全處理簡體輸出，真正的精度缺口來自 `2023-02-20 Zipformer-int8` 的繁中聲學辨識（`common_voice_zh_tw` `zh_homophone` `361–389` vs `breeze` `163`）與英文 BPE token 識別能力（`ascend_mixed` `en_oov` `482–526` vs `breeze` `171`）。
2. **為何熱詞在 Tier 1 幾乎無差**：Tier 1 屬於日常朗讀與校園對話，與 `generic_tech_hotwords.txt`（Xcode/Swift/Docker 等）幾乎無詞彙重疊（未外洩測試詞）；熱詞對工程專有名詞的實際增益需留待 Tier 2 Owner 技術用語錄音或真實個人用語實測驗證。
3. **關於「Experimental Feature Flag 本地試用」建議**：
   - **不建議直接把 `zipformer-2023-02-20` 單獨作為線上預設／主力引擎放進 IME feature flag**，因為 `19.5–24.6% MER`（比現有 `Breeze q5_0` 多錯近一倍以上）會讓實際打字體驗明顯倒退。
   - 但 `TaipoSherpa`（`Package.swift` 共用 target + `SherpaBridge`）已完成且記憶體僅 `~400 MB`、`RTF ~0.04`，**非常適合作為「雙軌實驗開關（Experimental Streaming / Lightweight ASR Flag）」的架構底座**：
     - 建議 **Exp 2** 先用現成可零程式變動或小幅擴充的兩個候選驗證準度與記憶體：
       1. 本機磁碟已存在之 `ggml-breeze-asr-25-q4_0.bin`（`848 MB`）實測 vs `q5_0`；
       2. 在同一套 `sherpa-onnx` runtime 測較新多語模型（如 `SenseVoice-Small int8`，約 230 MB、支援繁中/英/粵）或較新世代 Zipformer／Paraformer；
     - 等找到 `MER ≤ 10–12%` 且符合常駐記憶體護欄的新核心（或 `Zipformer 20 ms 串流草稿 + 小型 LLM/決策器修正` 架構），再把穩定的切換開關接上設定頁 Experimental Feature Flag 供日常本地試用。

---

## 7. Tier 2（Owner 真人 50 句盲測 Holdout）錄製與評分指令

Tier 2 嚴禁與 Tier 1 混算，也不進 git；完成錄製與評分只需在 repo 根目錄執行：

```bash
TIER2_DIR="$HOME/Library/Application Support/Taipo/asr-eval-tier2"
# 1. 準備你的 50 句 id<TAB>reference（見 Data/asr-eval/sentences.example.tsv）
# 2. 錄製 50 句真人語音：
.build/release/taipo-asr record --dir "$TIER2_DIR"
# 3. 凍結 Tier 2 SHA-256 manifest：
.build/release/taipo-asr manifest --dir "$TIER2_DIR" --tier private_holdout_tier2
# 4. 逐一轉錄（--quiet 不印原文）：
.build/release/taipo-asr transcribe --dir "$TIER2_DIR" --engine taipo-asr --quiet
.build/release/taipo-asr transcribe --dir "$TIER2_DIR" --engine zipformer-int8-beam --rule2-s 0.6 --quiet
# 5. 產出脫敏摘要 JSON（PrivacyScanner 檢核，禁止印出句子）：
.build/release/taipo-asr score --dir "$TIER2_DIR" --tier private_holdout_tier2 \
  --verify-manifest "$TIER2_DIR/manifest.json" \
  --compare taipo-asr:zipformer-int8-beam \
  --summary-out "$TIER2_DIR/summary_beam.json"
```
