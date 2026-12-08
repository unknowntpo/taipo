# Spec 050：零額外權重記憶體 `log P` Beam=4 候選重排（Qwen3-ASR 1.7B 文字解碼器複用）

Status: Active（2026-12-08 Owner 核准：OD-1=A、OD-2=A、OD-3=A；2026-12-09 核准 OD-4=1）
Date: 2026-12-08
Traceability: enforced
Builds on: ADR-001、ADR-005、ADR-006、Spec 034（`TaipoQwenHelper` 與 MLX 記憶體管理）、Spec 043（Key2Text 整句模式）、Spec 045（Qwen3-ASR 1.7B 4-bit）、Spec 046（Beam=4 多候選列）、Spec 047（`.learned` 優先權與紅線 A/B）、Spec 048（個人記憶衛生層）、Spec 049（整句審閱與個人記憶子詞修補）
Supersedes: 無破壞既有語音契約；補充 Spec 034 Behavior 3（`spec.md:227`）：語音 `transcribe`/`preview` 的 `T = 10 s` 單次請求逾時與異常後僅定稿重啟（Spec 033 Behavior 6 / OD6）維持不變，新增之打字重排訊框 `scoreCandidates (0x04)` 採獨立 `rerankTimeout = 500 ms` fail-open 逾時。

## Intent

讓同時開啟 Key2Text 整句打字與 Qwen3-ASR 1.7B 語音輸入的 macOS 使用者，在**零額外模型權重記憶體（0 MB）、零生成幻覺、零拖慢快打按鍵／Enter**的前提下，當 `TaipoQwenHelper` 已經處於暖機常駐狀態時，自動複用其文字解碼器對 Key2Text Beam=4 候選執行單次批次前向 `log P` 融合重排，直接把原本躺在 `#2–#4` 的正確繁體中文同音字與開發者英文拼寫（如 `你覺得`、`程式碼上傳`、`寄出信件`、`GitHub`、`branch`）拉回 `#1`：

1. **填補純繁中 Top-1 vs Top-4 Oracle 落差**：無需額外下載 300 MB 詞庫或重訓模型，直接將實測 501 句嚴格 Top-1 從 `73.05%` 提升至 `79.24%`（`+6.19 pp`；中立純繁中 `+10.00 pp`、中立開發者混打 `+7.50 pp`），同時維持乾淨句極低回歸（`0.27%`，中立集 `0.00%`）與英文詞 `0%` 破壞。
2. **數學保證零幻覺與零簡體洩漏**：只對 Key2Text 已產出的 2–4 條既有候選計算自回歸語言模型對數似然 $\sum_t \log P(w_t \mid w_{<t})$ 並與 Key2Text Beam 分數融合排序，絕不呼叫 `generate()`，不可能憑空造字、洩漏簡體字、刪字或亂加標點。
3. **嚴格零冷啟動與語音高優先有界等待（OD-4=1）**：絕不為了打字重排而冷啟動 1.7B 模型；未暖機、已 120 秒閒置卸載、使用 Breeze／SenseVoice／Qwen 0.6B，或語音正在錄音／辨識／預覽時，一律 0 ms fail-open 退回原 Key2Text 候選且絕不排在語音之前；若正式語音轉錄抵達時恰有一筆已在途重排持有 `Coordinator.busy`，等待其於 `≤ rerankTimeout = 500 ms`（典型 `~86 ms`）內完成以保留暖機 1.7B 子程序免於約 `1.5 s` 冷重載，而 `preview` 遇在途重排則 0 ms 略過。
4. **完整守護個人記憶、Stage 2 編輯與隱私紅線**：Spec 047 `.learned` 與 Spec 049 M1-3 個人記憶子詞修補永遠高於重排結果；使用者進入 Stage 2 選字／改字／原地重打或繼續打字時絕不突變畫面；安全輸入（紅線 A）受污染緩衝區 0 bytes 送出；日誌零使用者內容外洩（ADR-001）；主 IME 維持零 MLX／CoreML 連結與 iOS 純 Swift 邊界。

## Evidence

### 1. 動機與既有基準（2026-12-07 / 2026-12-08）

- **純繁中 Top-1 vs Top-4 Oracle 落差（2026-12-07 基準，M1 Pro，【實測】）**：Key2Text Beam=4（`key2text-int4` `.cpuOnly`）在 `d1_neutral_pure_zh`（`n=40`）達 Top-1 `72.5%` / **Top-4 Oracle `95.0%`**，在盲測口語集（`n=150`）達 Top-1 `73.3%` / **Top-4 Oracle `88.0%`**，在同音專題集（`n=165`）達 Top-1 `67.9%` / **Top-4 Oracle `94.5%`**——核心瓶頸是候選排序而非生成能力。
- **生成式校對否決與零生成 `log P` 突破（2026-12-08 煙霧實驗，M1 Pro，【實測】）**：`moona3k/mlx-qwen3-asr-1.7b-4bit` 的 Chat 模板已被 ASR SFT 洗掉（`22/22` 輸出 `language None<asr_text>`）；純文字 `Qwen3-1.7B-4bit` 生成式 Input B 雖命中 `7/7` Beam 內錯句，但代價高達 `797.7 ms (p50)`、`1,280 MB` 額外 RAM、`40%` 乾淨句破壞與 `0/10` Beam 外修復。反觀零生成 `log P` 重排在 `Qwen3-ASR 1.7B 4-bit` 上 0 MB 額外權重即命中 `6/6` 非人名 Beam 內正解，且零幻覺、零簡體洩漏。

### 2. Swift `mlx-audio-swift` API 可行性稽核（2026-12-08，【實測】）

稽核本倉 `Packages/TaipoQwenHelper/Package.swift` 釘定版本 **`mlx-audio-swift 0.2.1`**（commit `ff174ab2e961aa7516dedecf273be54c24b6426d`）、**`mlx-swift 0.33.0`** 與 **`swift-transformers 1.4.0`** 原始碼，確認**完全不需要 fork 或修改上游套件**：

| 檢查項目 | 實測符號與可見度 | 結論 |
| --- | --- | --- |
| `Qwen3ASRModel` 內部屬性 | `audioTower`、`model`（`Qwen3ASRTextModel`）、`lmHead` 皆為 `internal`（`Qwen3ASR.swift:936–938`） | 不可直接取用內部屬性，但不影響前向呼叫 |
| 純文字單次前向入口 | `public func callAsFunction(inputIds: MLXArray, inputEmbeddings: MLXArray? = nil, inputFeatures: MLXArray? = nil, featureAttentionMask: MLXArray? = nil, cache: [KVCache]? = nil) -> MLXArray`（`Qwen3ASR.swift:973–1007`） | **`public` 可直接呼叫**！傳入 `inputFeatures: nil, cache: nil` 時完全略過 `audioTower`，直通 `embedTokens → 28 層 Qwen3ASRTextDecoderLayer → norm → lmHead / embedTokens.asLinear`，輸出 `[B, L, 151936]` logits |
| 批次因果遮罩與零 KV 快取 | `Qwen3ASRTextModel.attentionMask` 呼叫 `createAttentionMask(h: h, cache: nil)` 回傳 `.causal`（`KVCache.swift:152–173`）；`Qwen3ASRTextAttention` 原生以 `B = hiddenStates.dim(0)` 執行 `MLXFast.scaledDotProductAttention(..., mask: .causal)`（`Qwen3ASR.swift:770–808`、`AttentionUtils.swift:55–62`） | 原生支援 `B=2..4` **右補齊（right-padded）批次前向**且 **0 KV cache 配置**；因因果遮罩使位置 `t < L_i` 永遠不會注意到右側補齊位置 `p ≥ L_i`，批次結果與逐筆 `B=1` 數學等價 |
| 詞彙分詞器 | `public var tokenizer: Tokenizers.Tokenizer?`（`Qwen3ASR.swift:940`）；`public func encode(text: String, addSpecialTokens: Bool = true) -> [Int]`（`swift-transformers` `Tokenizer.swift:656`） | **`public` 可直接呼叫**，並以 `addSpecialTokens: false` 編碼候選後於句首前置 `<\|endoftext\|>`（ID `151643`） |
| 無額外 `[B, L, V]` 拷貝的對數機率計算 | `MLXNN.crossEntropy(logits:targets:weights:axis:reduction:)`（`mlx-swift 0.33.0` `Losses.swift:40–81`）直接計算 `logSumExp(logits, axis: -1) - takeAlong(logits, targets)` | **不實體化第二份 `[B, L, 151936]` `log_softmax` 張量**；配合 `weights` 遮罩即可一次算出 `[B]` 的精確 `sumLogP` |
| Metal 記憶體上限與快取清理 | `QwenModelFiles.memoryLimitMarginBytes = 92_000_000`（`QwenModelFiles.swift:146`）；`B=4, L=32` 的 `bfloat16` logits 約 `38.9 MB`（`< 92 MB`）。對極長句（`L_max > 48`）微批次為 `B ≤ 2` 即可穩留餘裕內 | 實測未呼叫 `clear_cache()` 連跑 240 次 Metal pool 會膨脹至 `4,716 MB`；**每次評分結束呼叫 `Memory.clearCache()`** 即可穩鎖於 `+33 MB` 增量（見下方實測） |

### 3. 501 句分數融合與乾淨句回歸校準實測（2026-12-08，【實測】）

- **量測環境**：Apple M1 Pro、32 GiB 統一記憶體、macOS 26.3（Build `25D125`）；commit `393f9b7` 編譯之 Release `taipo-key2text-helper`（`key2text-int4`、`.cpuOnly`、`batched_b4`）產出真實 Beam=4 候選與 `f32` 分數；隔離環境 `/tmp/m2-1-calibration`（Python 3.12、`mlx==0.32.5`、`mlx-audio==0.6.10`、零讀取任何使用者私密檔）以 `moona3k/mlx-qwen3-asr-1.7b-4bit`（text 4-bit + `audio_tower` 8-bit）實測 `n = 501` 句（中立純繁中 `n=40`、中立開發者混打 `n=40`、Taipo 公開混打 `n=106`、以及僅於 `/tmp` 彙總統計之公開保留口語集 `n=150` 與同音集 `n=165`）。`uptime` 負載 `load1 = 6.25 → 7.22`（遠低於 `< 20` 門檻）。
- **批次 vs 順序驗證與延遲／記憶體實測（`n = 80` 中立句，3 輪暖態，`load1 = 6.25 → 7.22`，【實測】）**：
  - 數值與排序一致性（`n = 25` 多候選句）：批次（右補齊因果遮罩）vs 順序 `B=1` **Top-1 排序一致率 `25/25 (100%)`**（`bfloat16` GEMM 累計最大差值 `0.250` on ~20 tokens）。
  - 延遲比較：批次（不每筆清快取，3 輪）**`p50 = 89.37 ms / p95 = 96.72 ms`**（`k=2: 51.59 ms`、`k=4: 89.58 ms`）；批次（每筆 `mx.clear_cache()`）**`p50 = 94.54 ms / p95 = 100.00 ms`**；對照順序 `B` 次前向 `p50 = 117.39 ms / p95 = 125.79 ms`（批次加速 `1.24–1.31×`）。
  - 記憶體足跡（`footprint -p <pid>`）：模型載入後 `phys_footprint = 1,370.0 MB`（GPU 活躍 `1,254.8 MB`）；未清快取連跑 240 次批次暴漲至 `4,716.0 MB`；**改為每筆評分後呼叫 `clear_cache()` 連跑 80 次批次後僅 `1,403.0 MB`（`+33.0 MB`，0 MB 額外權重）**。
- **純 `Qwen log P` vs 融合分數校準總表（`n = 501`，皆含 `cjkSpaceGuard` 與 `minChars = 4`，【實測】）**：

| 方案（`Qwen3-ASR 1.7B 4-bit`） | 全體嚴格 Top-1（`/501`） | 純繁中 3 集（`/355`） | 中立純繁中（`/40`） | 中立開發者混打（`/40`） | Taipo 公開混打（`/106`） | Beam 內修復（`/88`） | 全場乾淨句回歸（`/366`） | 英文保留（`/177`，破壞句數） |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **基準：Key2Text Beam=4 Top-1** | `366` (`73.05%`) | `70.70%` | `29` (`72.50%`) | `25` (`62.50%`) | `90` (`84.91%`) | `0/88` | `0` (`0.00%`) | `151/177` (`0` 破壞) |
| **上限：Key2Text Beam=4 Top-4 Oracle** | `454` (`90.62%`) | `91.83%` | `38` (`95.00%`) | `28` (`70.00%`) | `100` (`94.34%`) | `88/88` | — | — |
| **純 Qwen `mean log P`（`eot`, `τ=0`）** | `294` (`58.68%`) | `67.32%` | — | — | — | `53/88` | `129` (`35.2%` 崩壞) | `113/177` (嚴重破壞) |
| **純 Qwen `sum log P`（無 BOS, `τ=0`）** | `374` (`74.65%`) | `72.96%` | `30` (`75.00%`) | `28` (`70.00%`) | `87` (`82.08%`) | `58/88` | **`50` (`13.66%`，40 實錯)** | `153/177` |
| **融合 Zero-Reg（OD-1=B：`eot/sum`, `λ=0.10, τ=0.50`）** | `388` (`77.45%`) | `76.06%` | `32` (`80.00%`) | **`28` (`70.00%`)** | `90` (`84.91%`) | `22/88` | **`0` (`0.00%`)** | `154/177` (**`0` 破壞**) |
| **融合 Balanced（OD-1=A 推薦：`eot/sum`, `λ=0.10, τ=0.10`）** | **`397` (`79.24%`, `+6.19 pp`)** | **`78.03%` (`+7.33 pp`)** | **`33` (`82.50%`, `+10.0 pp`)** | **`28` (`70.00%`, `+7.5 pp`)** | **`92` (`86.79%`, `+1.9 pp`)** | **`32/88`** | **`1` (`0.27%`，4/5 集 `0%`)** | **`156/177` (`+5`, `0` 破壞)** |
| **融合 High-Acc（OD-1=C：`eot/sum`, `λ=0.15, τ=0.05`）** | `402` (`80.24%`) | `79.44%` | `32` (`80.00%`) | `28` (`70.00%`) | `92` (`86.79%`) | `44/88` | `8` (`2.19%`，7 實錯) | `156/177` (`0` 破壞) |

- **超參數平穩性（抗過擬合驗證，【實測】）**：在 `λ ∈ [0.08, 0.15]`、`τ ∈ [0.05, 0.50]` 全部 16 組網格上，中立＋公開組（`n=186`）乾淨句回歸皆為 **`0/144 (0.00%)`**，嚴格正確率穩定於 `80.65%–82.80%`，證明 `λ = 0.10, τ = 0.10` 位於寬廣平穩高原區，非過擬合尖峰。
- **為何淘汰純 `mean log P` 與無融合純 `sum log P`**：純 `mean log P` 會因 BPE 切詞數差異偏向罕見長詞（淨掉 `-72` 句）；純 `sum log P` 缺少 Key2Text 按鍵聲學先驗，導致 `13.66%` 乾淨句回歸；將 Key2Text 長度正規化分數 `k2t_score` 與 `0.10 × qwen_eot_sum_logp` 融合後，兩者互補使回歸驟降至 `0.27%` 並將淨準確率推高至 `+6.19 pp`。

## Example

以下全部為 2026-12-08 於 commit `393f9b7` 實跑取得之中立公開句真實 Beam=4 候選與分數（`key2text-int4` `.cpuOnly` ＋ `moona3k/mlx-qwen3-asr-1.7b-4bit`，OD-1=A 融合公式 `Fused = k2t + 0.10 × qwen_eot_sum`，升格門檻 `τ = 0.10`，`minChars = 4`，`cjkSpaceGuard = true`，【實測】）：

| 情境 | 真實 Key2Text Beam=4 候選（`k2t_score` / `qwen_eot_sum` / `Fused` / `ΔFused`） | 結果與說明 |
| --- | --- | --- |
| **1. 純繁中同音修復**（`neutral_zh_028`：`我已經寄出信件請你收信之後回覆我`） | `#1` `我已經祭出信件請你收信之後回覆我` (`-0.3247` / `-79.667` / `-8.2914` / `0.0000`)<br>`#2` `我已經寄出信件請你收信之後回覆我` (`-0.4645` / `-62.661` / **`-6.7306`** / **`+1.5609`**)<br>`#3` `我已經祭出信件請你收信之後回復我` (`-0.7012` / `-81.913` / `-8.8926` / `-0.6011`)<br>`#4` `我以經濟出信件請你收信之後回覆我` (`-0.7720` / `-91.844` / `-9.9564` / `-1.6650`) | `ΔFused = +1.5609 > 0.10` → **`#2` 升格為 `#1`**，自動修回「寄出信件」，原 `#1` 退至 `#2`。 |
| **2. Beam `#4` 逆轉修復斷詞**（`neutral_zh_010`：`我已經把修改好的程式碼上傳上去了`） | `#1` `我已經把修改好的程式馬上傳上去了` (`-0.2316` / `-57.524` / `-5.9840` / `0.0000`)<br>`#2` `我已經把修改好的城市馬上傳上去了` (`-0.6216` / `-64.508` / `-7.0723` / `-1.0883`)<br>`#3` `我已經把修改好的程式馬上船上去了` (`-0.7599` / `-74.377` / `-8.1976` / `-2.2136`)<br>`#4` `我已經把修改好的程式碼上傳上去了` (`-0.8632` / `-49.142` / **`-5.7773`** / **`+0.2066`**) | `ΔFused = +0.2066 > 0.10` → **`#4` 升格為 `#1`**，準確救回「程式碼上傳」。 |
| **3. 開發者中英混打修復**（`dev_mix_024`：`請確認 GitHub Actions 有沒有通過`） | `#1` `請確認 Gitchub Actions 有沒有通過` (`+0.0742` / `-72.850` / `-7.2107` / `0.0000`)<br>`#2` `請確認 Gitchub Actions有沒有通過` (`-0.1549` / `-80.274` / `-8.1824` / `-0.9716`, `[CJK-SPACE-DUP]`)<br>`#3` `請確認 GitHub Actions 有沒有通過` (`-0.2047` / `-49.077` / **`-5.1124`** / **`+2.0983`**)<br>`#4` `請確認 GitHub Actions有沒有通過` (`-0.3818` / `-56.227` / `-6.0045` / `+1.2063`) | `ΔFused = +2.0983 > 0.10` → **`#3` 升格為 `#1`**，修正英文拼寫 `Gitchub → GitHub` 並保留完整中英結構。 |
| **4. 乾淨句防回歸保護**（`neutral_zh_021`：`我再確認一次以免在現場出錯`） | `#1` `我再確認一次以免在現場出錯` (`-0.2149` / `-63.098` (9 tok) / **`-6.5247`** / `0.0000`)<br>`#2` `我在確認一次以免在現場出錯` (`-0.6100` / `-61.740` (8 tok) / `-6.7841` / **`-0.2594`**) | 純 Qwen `log P` 會因 BPE 少 1 token 誤選 `#2`（`再→在`）；融合分數保留 Key2Text 強先驗（`ΔFused = -0.2594 ≤ 0.10`）→ **維持 `#1` 零回歸**。 |
| **5. 個人記憶優先與複合修復**（Spec 047 / 049 協作） | 使用者個人記憶已學 `x3y94t/6 → 李載成`。整句輸入後 Key2Text 回傳 `#1 我跟李宰城祭出信件`、`#2 我跟李宰城寄出信件`。 | 重排先將 `#2`（`寄出信件`）升格，接著 `applyRerankedGenerated` 再次執行 `patchGeneratedWithPersonalMemory` → **`#0` 為「我跟李載成寄出信件」**（個人人名與同音動詞雙重正確，個人詞絕不被 `log P` 洗掉）。 |
| **6. 未暖機／語音中／安全輸入** | `TaipoQwenHelper` 未啟動或已 120 秒閒置卸載，或使用者正按右 Shift 錄音，或游標位於密碼欄（`IsSecureEventInputEnabled() == true`）。 | **0 ms 立即跳過**，0 次子程序啟動、0 bytes 送出至 helper，完全維持既有 Key2Text 體驗。 |

## Force Analysis

| ID | Force | 來源 | 種類 |
| --- | --- | --- | --- |
| FC1 | **零額外權重記憶體與嚴格零冷啟動**：絕不可為了打字重排而啟動 `TaipoQwenHelper` 或載入任何額外權重；僅複用已暖機常駐之 `Qwen3-ASR 1.7B 4-bit`，未暖機／閒置已卸載／其他語音引擎時一律 0 ms fail-open。 | Owner M2-1 目標；Spec 034 記憶體紀律 | 硬限制 |
| FC2 | **語音高優先與有界等待（OD-4=1）**：語音活躍時打字重排必須 0 ms 讓路且絕不進入 FIFO 佇列排在語音之前；若語音正式轉錄抵達時恰有一筆已送出的在途重排持有 `Coordinator.busy`，等待其自然完成並嚴格受 `≤ rerankTimeout`（`500 ms`；實測熱態 `~86 ms`）上限保護（逾時即終止回收），以保留暖機 `1.7B` 模型免於強殺重載（`~1.5 s`）；最佳努力預覽（`preview`）期間遇在途重排則 0 ms 略過。 | Owner M2-1 目標與 2026-12-09 OD-4 拍板；Spec 031／034 | 硬限制 |
| FC3 | **零幻覺、零簡體與乾淨句極低回歸**：只重排 Key2Text 既有候選（數學上零幻覺），且必須透過融合分數、升格門檻與空白守衛保護原本已打對的純中文與中英混打句（目標英文零破壞、乾淨句回歸 `< 0.5%`）。 | 2026-12-08 煙霧實驗與 501 句校準實測 | 品質 |
| FC4 | **快打手感零退化**：一般按鍵與 Enter／標點／Tab 同步 commit-wait（`≤ 200 ms`）絕不等待重排；重排僅於 150 ms 停頓收到 Key2Text Beam=4 後在背景非同步執行，且不阻礙先顯示 Beam=4。 | Spec 043 FK3；Spec 046 FB3 | 硬限制 |
| FC5 | **個人記憶與 Stage 2 編輯不可被覆蓋**：`.learned`（Spec 047/048）與整句個人記憶子詞修補 `#0`（Spec 049 M1-3）永遠優先於 `log P` 重排；使用者正在選字（`isSelecting`）、改字（`cursor != nil`）、原地重打（`retype != nil`）或已繼續輸入時絕不突變候選列。 | Spec 047／048／049 | 硬限制 |
| FC6 | **隱私紅線 A 與零內容日誌**：安全輸入（`IsSecureEventInputEnabled()`）觸及之緩衝區絕不將文字送至 `TaipoQwenHelper`；所有日誌與錯誤訊息零使用者內容（ADR-001）；公開／私密邊界維持 100% 乾淨（Spec 019）。 | ADR-001；ADR-005 紅線 A；Spec 019 | 硬限制 |
| FC7 | **Metal 緩衝池防膨脹**：重排呼叫不可讓 `TaipoQwenHelper` 的 `phys_footprint` 隨打字次數持續膨脹（未清快取實測 240 次暴漲至 `4.7 GB`）。 | 2026-12-08 實測發現；Spec 034 Behavior 3 | 硬限制 |
| FC8 | **跨平台純 Swift 邊界與主二進位零 MLX／CoreML**：`TaipoCore`／`TaipoIME`／`TaipoKey2Text` 零系統 UI／CoreML／MLX 引入；`TaipoVoice` 零 MLX 引入；`TaipoIMEApp` 主程序零 MLX／CoreML 連結；不 fork 上游 `mlx-audio-swift`。 | Spec 034／037／043／046／049 | 硬限制 |
| FC9 | **協定向後與測試契約相容**：新增訊框不可破壞既有 `QW41`（拒絕舊 `0x03`/`0x84`）與 SenseVoice v1 協定 fail-closed 檢查；子程序逾時／異常時必須乾淨回收且對打字 fail-open。 | Spec 033／034 `QW41` | 硬限制 |

### 衝突與方案空間（Solution Space）

- **衝突 1（FC3 修復更多 Beam 內錯句 vs. FC3 乾淨句零回歸）**：
  - *空方案（Null Design，不重排）*：維持現狀 Key2Text Beam=4 Top-1 → 乾淨句回歸 `0%`，但 501 句嚴格 Top-1 停在 `73.05%`（中立純繁中 `72.5%` vs Top-4 Oracle `95.0%`），浪費已常駐的 1.7B 語言知識。
  - *替代方案 A（生成式整句校對，Qwen3-1.7B / Qwen3-ASR 1.7B）*：2026-12-08 煙霧實驗實測 `Qwen3-ASR` Chat 0% 修復、`Qwen3-1.7B` 需 `+1.28 GB` RAM、`798 ms` 延遲且破壞 `40%` 乾淨句 → **否決**（嚴重違反 FC1、FC3、FC4）。
  - *替代方案 B（純 `Qwen log P` 重排，忽略 Key2Text 分數）*：501 句實測 `mean log P` 崩潰至 `58.68%`、純 `sum log P` 僅 `74.65%` 且造成 `13.66%`（`50/366`）乾淨句回歸 → **否決**（違反 FC3）。
  - *採行方案（Key2Text + `Qwen sum log P` 分數融合＋門檻＋空白守衛）*：`Fused(i) = k2t_score(i) + 0.10 × qwen_eot_sum_logp(i)` 搭配 `τ = 0.10`、`minChars = 4`、`cjkSpaceGuard`，將 501 句嚴格 Top-1 推升至 `79.24%`（`+6.19 pp`），乾淨句回歸壓至 `0.27%`（`1/366`），英文 `0` 破壞（`+5` 詞），同時保留 `τ = 0.50` 嚴格 `0%` 回歸選項供 Owner 拍板（OD-1）。
- **衝突 2（FC1 零額外權重與記憶體紀律 vs. 長時間打字持續享有重排）**：
  - *方案 A（不重置 120 秒語音閒置計時器，OD-3 推薦）*：嚴守 Spec 034 記憶體紀律，絕不讓 1.4 GB 模型因打字常駐數小時；語音後 120 秒內自然享受免費重排，卸載後 0 ms 無感退回。
  - *方案 B（每次重排重置 120 秒計時器）*：持續打字可一直重排，但會長期佔用 1.4 GB RAM。交由 Owner 於 OD-3 拍板。
- **衝突 3（FC4 立即回饋 vs. 重排等待延遲）**：
  - *替代方案（延後顯示 Key2Text 結果直到重排完成）*：每次停頓多等 `~90 ms`（總計 `150 + 60 + 90 = 300 ms`），影響體感。
  - *採行方案（兩階段漸進套用）*：Key2Text Beam=4 抵達（`~60 ms`）立即上屏，隨後背景非同步重排（`~90 ms`）；僅當使用者仍停在原句且未進 Stage 2 時平滑更新順序，快打或立即按 `Enter`/`Tab` 零額外延遲。

## Behavior

1. **純 Swift 融合評分與守衛（`Sources/TaipoKey2Text/Key2TextRerankScorer.swift`，FC3、FC8）**：
   - 定義純 Swift `Key2TextRerankOptions`（預設依 OD-1：`qwenWeight = 0.10`、`swapMargin = 0.10`、`minCharacters = 4`、`guardCJKWhitespaceOnly = true`）。
   - 資格前篩（`shouldRerank(_ candidates: [Key2TextCandidate], options:)`）：需 `candidates.count >= 2`、主候選 `candidates[0].text.count >= options.minCharacters`，且所有候選分數為有限數值；否則回傳 `false`（0 IPC 呼叫）。
   - 融合計算（`rerank(_ candidates: [Key2TextCandidate], qwenSumLogProbs: [Float], options:)`）：
     - 驗證 `qwenSumLogProbs.count == candidates.count` 且 `candidates[0]` 對應兩分數皆有限（`isFinite`），否則原樣回傳不改動。
     - 對每筆候選 $i$ 計算 `fused(i) = Double(candidates[i].score) + options.qwenWeight * Double(qwenSumLogProbs[i])`（非有限項視為無效並略過）。
     - **中文相鄰空白守衛（`cjkSpaceGuard`）**：複用既有嚴格正規化（移除相鄰非 ASCII 字元間的空白，保留兩側皆為 ASCII 之英文詞間空白）；若候選 $i > 0$ 正規化後與候選 `#0` 完全相同（例如僅多出中文字間空白），禁止該候選被升格為 `#0`。
     - 選出所有未遭守衛阻擋之候選 $i > 0$ 中 `fused(i)` 最高者 `best`：僅當 `fused(best) - fused(0) > options.swapMargin`（嚴格大於，等於不升格）時，將 `best` 提升至第 0 位，其餘候選依原順序（或融合分數降冪，維持原 `#0` 於 `#1` 便於 `Tab` 切回）排列；否則保持原順序不變並標記 `swapped = false`。

2. **IPC v2 `scoreCandidates` / `candidateScores` 訊框（`Sources/TaipoVoiceHelperProtocol/VoiceHelperFrame.swift`，FC6、FC9）**：
   - 新增兩種僅限 `version == VoiceHelperFrame.qwenVersion`（`2`）之訊框型別（SenseVoice `version == 1` 一律以 `unknownType` fail-closed 拒絕；已移除之 `0x03`/`0x84` 維持拒絕，確保 `QW41` 不退化）：
     - `scoreCandidates = 0x04`（Request）：`[u16 count (2...4)] + count × ([u16 textLen (1...1024)] + [UTF-8 candidateText])`，`maxPayload = 4_096` bytes。編解碼嚴格檢查 `count ∈ 2...4`、無空字串、嚴格 UTF-8、無尾端多餘位元組。
     - `candidateScores = 0x85`（Response）：`[f64 inferenceMs] + [u16 count (2...4)] + count × [f32 sumLogP]`，`maxPayload = 26` bytes（`8 + 2 + 4 × 4`）。
   - `VoiceHelperErrorCode` 新增 `scoringFailed = 6`（僅錯誤碼，絕不含文字或路徑）。

3. **`TaipoQwenHelper` 零生成批次前向 `log P`（`Packages/TaipoQwenHelper`，FC1、FC7、FC8）**：
   - 收到 `.scoreCandidates` 時，若 `weights == nil` 或 `weights.model.tokenizer == nil`，回傳 `.error(.loadFailed)`（絕不載入新模型）。
   - 取出 `eosID = tokenizer.eosTokenId ?? tokenizer.convertTokenToId("<|endoftext|>") ?? 151643`；對每筆候選先經 `VoiceHelperFrame.sanitizeQwenContext` 剝除任何非預期 `<|...|>` / `<asr_text>` 特殊控制記號，再以 `tokenizer.encode(text:, addSpecialTokens: false)` 轉為 token IDs，截斷至 `maxScoreTokens = 128` 並在句首前置 1 個 `eosID`（使首字也被評分，且 1-token 候選仍具 `L ≥ 2`）。
   - 採右補齊（`padID = eosID`）單次批次前向：`logits = model(inputIds: x)`（`inputFeatures: nil, cache: nil`，跳過 `audioTower` 且 0 KV cache），再以 `MLXNN.crossEntropy(logits: logits, targets: y, weights: validMask, reduction: .none)` 計算每列 `sumLogP = -sum(ce, axis: -1)` 並 `eval(sumLogP)`。若批次最大長度 `L_max > 48`，自動拆成至多 `B = 2` 微批次以維持峰值在 `memoryLimitMarginBytes`（92 MB）餘裕內。
   - **每次評分結束（無論成功或失敗）與微批次之間立即呼叫 `Memory.clearCache()`**（經由共用 `QwenScoringBatcher.execute` 編排），防止 Metal 緩衝池膨脹（FC7）；本訊框搭配端對端 `rerankTimeout = 500 ms` fail-open（不影響 Spec 034 Behavior 3 / `spec.md:227` 語音 `transcribe`/`preview` 既有之 `10 s` 單次請求逾時）。
   - 檢查所有分數為有限浮點數後以 `.candidateScores(scores, inferenceMs:)` 回覆；否則回覆 `.error(.scoringFailed)` 並維持子程序存活。

4. **零冷啟動與語音優先仲裁（`Sources/TaipoVoice`，FC1、FC2、FC9）**：
   - `VoiceHelperBackend` 新增 `scoreCandidates(_ candidates: [String], timeout: TimeInterval) throws -> (scores: [Float], helperMs: Double)`，預設 `rerankTimeout = 0.5` 秒（500 ms，為 p95 `100 ms` 之 5×；Spec 034 Behavior 3 / `spec.md:227` 之語音 `transcribe`/`preview` `10 s` 單次請求逾時維持不變）。若逾時、EOF 或協定違反，立即 `terminate()`＋`waitpid` 回收子程序（維持管線乾淨，絕不留殘餘位元組）；若收到 `.error(.scoringFailed)` 則子程序保持存活並回報錯誤。
   - `SenseVoiceRecognizer` 新增 `scoreCandidatesIfWarm(_ candidates: [String], timeout: TimeInterval) async -> QwenRerankBackendOutcome`，並將 `isLoaded` 改為 `NSLock` 支撐之非阻塞 O(1) 屬性（由 `queue` 上每次 `backend` 指派／回收同步更新，絕不在呼叫端執行緒呼叫 `queue.sync`）：
     - **零冷啟動硬守衛與異常回收紀律**：於 `queue` 內檢查權威 `guard let loaded = backend else { return .skipped(.notWarm) }`，**絕不呼叫 `ensureLoadedLocked()`**（任何鎖讀取與 `queue` 執行間的競態仍嚴格 0 spawn）；正常評分或跳過不更動 `previewRestartBlocked`，但若因逾時、EOF 或協定錯誤回收子程序並清空 `backend = nil`，須比照 Spec 033 Behavior 6（OD6，Spec 034 Behavior 3 / `spec.md:227` 沿用）設 `previewRestartBlocked = true`，防止後續 `previewTranscribe` 在異常後私自重啟子程序，直到下一次正式語音定稿 `transcribe` 才重啟。
     - **閒置計時器（OD-3）**：依 OD-3=A（推薦）不呼叫 `armIdleTimerLocked()`（不延長 120 秒語音卸載計時器）；若拍板 OD-3=B 則呼叫 `armIdleTimerLocked()`。
     - **寫管前取消／語音讓路檢查**：進入 `queue` 後在寫管線前再檢查 `Task.isCancelled` 與語音搶佔旗標，若語音已啟動立即 0 ms 回傳 `.skipped(.voiceBusy)`。
   - `Qwen3ASRRecognizer` 僅在 `engine == .qwen3ASR1p7B` 且 `core.isLoaded && !core.isLaunchingBackend` 時轉發至 `core.scoreCandidatesIfWarm`；其餘（含 `.qwen3ASR` 0.6B、啟動中、未載入）一律 0 ms 回傳 `.skipped`。
   - `VoiceRecognizerRouter.Coordinator` 新增非阻塞 `scoreCandidatesIfWarm(_ candidates: [String], timeout: TimeInterval) async -> QwenRerankBackendOutcome`：
     - 同步讀取 `isVoiceEnabled()` 與 `selectedEngine() == .qwen3ASR1p7B`，不符則 0 ms 回傳 `.skipped(.engineInactive)`。
     - **非阻塞搶佔門與在途有界完成（對齊 `preview` 範式，OD-4=1）**：`guard !busy else { return .skipped(.voiceBusy) }`——打字重排絕不排入 FIFO `waiters` 佇列；取得門後立即派發並於 `defer { release() }` 釋放。若正式語音 `transcribe` 恰好撞上已在途重排持有 `busy`，`transcribe` 於門外等候該筆在途請求完成（熱態實測 `~86 ms`，最壞受 `rerankTimeout = 500 ms` 上限保護，逾時即回收子程序），以保留已載入之 `1.7B` 權重避免約 `1.5 s` 冷重載；最佳努力 `preview` 遇 `busy` 則立即 0 ms 跳過。

5. **IME 停頓兩階段漸進套用、個人記憶優先權與紅線防護（`Sources/TaipoIME`、`Sources/TaipoIMEApp/main.swift`，FC4、FC5、FC6）**：
   - `Key2TextRerankSettings`（純 Swift，位於 `Sources/TaipoIME`）：管理使用者設定開關（預設值依 OD-2，附分散式通知即時同步）。
   - `CompositionSession`：
     - 公開唯讀 `public var isSecureInputTainted: Bool { bufferTaintedBySecureInput }` 與 `public var isRetyping: Bool { retype != nil }`（或複用既有唯讀屬性）與 `public var activeClauseFixedCount: Int { fixed.count }` 供 IME 進行派送前與抵達後雙重守衛。
     - 新增 `public func applyRerankedGenerated(_ texts: [String], ifBuffer expected: String, fixedCount: Int) -> Bool`：
       - 嚴格守衛：`guard !isSelecting, canConvertActiveTail, cursor == nil, retype == nil, fixed.count == fixedCount, tailKeys == expected, !expected.isEmpty else { return false }`。
       - 若 `candidates.first?.source == .learned` 直接回傳 `false`（Spec 047 絕對優先）。
       - 委派既有 `insertGenerated(texts, ifBuffer: expected)` 路徑，使 Spec 049 M1-3 `patchGeneratedWithPersonalMemory` 自動對重排後的新 `#0` 重新生效（確保個人記憶詞如 `李載成` 永遠置於 `#0` 不被覆蓋），同時維持 `.generated` 候選不寫入 `user.json`（Spec 046 KB9）。
   - `TaipoIMEApp/main.swift`（`schedulePause`）：
     - Key2Text Beam=4 抵達後**先照原流程立即 `insertGenerated` 並 `apply`**（0 ms 額外顯示延遲）。
     - 接著在所有前篩皆通過時派送背景非同步重排 Task（並記下最新世代編號 `rerankGeneration`；新按鍵、語音觸發或 `deactivateServer` 立即遞增並 cancel 舊 Task）：
       1. `Key2TextRerankSettings.isEnabled()` 為真；
       2. `VoiceState.isSessionAvailable`、`VoiceSettings.selectedEngine() == .qwen3ASR1p7B`、`VoiceState.qwen1p7B.isLoaded && !VoiceState.qwen1p7B.isStartingHelper`（`isLoaded` 與 `isStartingHelper` 皆為鎖支撐之非阻塞 O(1) 讀取，主執行緒 `schedulePause` 絕不等待語音串列佇列 `queue`；`queue` 內仍保留權威 `backend != nil` 檢查以防競態冷啟動）；
       3. `voiceSession?.state ?? .idle == .idle`（語音錄音／辨識中絕不派送）；
       4. `!session.isSecureInputTainted && !IsSecureEventInputEnabled()`（紅線 A）；
       5. `session.candidates.first?.source != .learned`、`!session.isSelecting && session.segmentCursor == nil && !session.isRetyping`；
       6. `Key2TextRerankScorer.shouldRerank(answer.candidates)` 為真。
     - `finishKey2TextBeforeCommitIfNeeded`（Enter、標點、Tab 同步路徑）**絕不呼叫重排**（FC4）。
     - 背景重排完成回主執行緒後，驗證 `rerankGeneration` 一致、`Key2TextState.client === helper`、`voiceSession?.state ?? .idle == .idle`，並透過 `Key2TextRerankScorer.rerank` 取得排序；僅當 `swapped == true` 時呼叫 `session.applyRerankedGenerated(..., ifBuffer: buffer, fixedCount: fixedCount)` 並在回傳 `true` 時呼叫 `self.apply(...)`。

6. **純 Swift 邊界與非內容結構化可觀測性（FC6、FC8）**：
   - `Sources/TaipoCore`、`Sources/TaipoIME`、`Sources/TaipoKey2Text` 不得引入 `Carbon`、`AppKit`、`InputMethodKit`、`CoreML`、`MLX`。
   - `Sources/TaipoVoice` 不得引入 `MLX`；`TaipoIMEApp` 不得連結 `MLX` 或 `CoreML`。
   - 記錄單行非內容結構化日誌（例如 `typing rerank backend=qwen3-asr-1.7b-mlx4 candidates=4 swapped=true delta=0.84 helper_ms=89.4 rt_ms=91.2 outcome=applied`），嚴禁任何候選文字、按鍵、路徑或個人詞條。

## Acceptance

### Behavior
- RR1: 純 Swift 融合評分與邊界（`Key2TextRerankScorer`，搭配 case file `Tests/TaipoKey2TextTests/Cases/qwen-rerank-cases.json`）：`Fused(i) = k2t_score(i) + λ × qwen_sum_logp(i)` 於 `Δfused == τ` 維持 `#0`、`Δfused > τ` 升格最佳候選；`minChars = 4` 邊界（3 字跳過、4 字重排）；`cjkSpaceGuard` 阻擋僅差中文相鄰空白的偽升格（正向對照：真實同音差異與英文單詞空白差異正常升格）。
- RR2: IPC v2 訊框往返（`VoiceHelperFrame`）：`scoreCandidates (0x04)`（2–4 筆 UTF-8 候選）與 `candidateScores (0x85)`（`inferenceMs` ＋ 2–4 筆 `f32` 分數）在 `qwenVersion (2)` 下編解碼精確往返。
- RR3: `TaipoQwenHelper` 零生成批次前向 `log P`（真模型存在時端到端驗證＋單元邏輯驗證）：經由 `Qwen3ASRModel.callAsFunction(inputIds:, inputFeatures: nil, cache: nil)` 與 `MLXNN.crossEntropy` 完成右補齊因果遮罩批次評分，與逐筆 `B=1` Top-1 排序一致、1-token 候選因前置 `<|endoftext|>` 可正常評分，且評分後執行 `Memory.clearCache()`。
- RR4: 零冷啟動暖機複用（`VoiceRecognizerRouter` / `Qwen3ASRRecognizer`）：語音開關開啟、引擎為 `.qwen3ASR1p7B` 且 helper 已暖機（`isLoaded == true && !isStartingHelper`）時正常送出 `scoreCandidates` 並回傳分數；依 OD-3 規則驗證閒置計時器行為（OD-3=A：重排後 120 秒計時器剩餘時間不被重置延長）。
- RR5: 停頓兩階段漸進套用（`CompositionSession.applyRerankedGenerated` 與 `TaipoIMEApp` 接線）：先立即插入 Key2Text Beam=4 候選，背景重排完成後在相同 `(tailKeys, fixed.count)` 且 Stage 1 未編輯狀態下將新順序套用至候選列與 `markedText`；重排後選取 `.generated` 候選仍絕不寫入 `user.json`（Spec 046 KB9）。
- RR6: Spec 047 `.learned` 與 Spec 049 M1-3 個人記憶優先權：`#1` 為 `.learned` 時 0 ms 跳過重排；若重排將 `#2` 升格為 `#0`，`applyRerankedGenerated` 重新套用 `patchGeneratedWithPersonalMemory`，使已學個人詞（如 `李載成`）永遠位於 `#0` 不被 `log P` 覆蓋（正向對照：同句非個人詞同音錯字 `祭出→寄出` 同時被修復）。
- RR7: 語音優先仲裁：語音處於錄音、辨識、預覽或引擎切換（`Coordinator.busy == true` 或 `VoiceSession.state != .idle`）時，重排立即回傳 `.skipped(.voiceBusy)` 且 `gateWaiterCount() == 0`（絕不進入 FIFO 等待佇列）；正向對照：語音結束回 `.idle` 且 helper 仍暖機時重排正常執行。
- RR8: 設定開關即時生效（`Key2TextRerankSettings`）：依 OD-2 預設值持久化讀寫，關閉開關後停頓不再派送重排且 Key2Text 與語音功能完全正常。
- RR9: 跨平台純 Swift 邊界與主二進位零連結（靜態測試）：`Sources/TaipoCore`、`Sources/TaipoIME`、`Sources/TaipoKey2Text` 不含 `Carbon`/`AppKit`/`InputMethodKit`/`CoreML`/`MLX`；`Sources/TaipoVoice` 不含 `MLX`；`Package.swift` 中 `TaipoIMEApp` 不依賴任何 `MLX` 或 `CoreML` target。

### Failure and retry
- RR10: 嚴格零冷啟動防護：helper 未載入（`isLoaded == false`）、冷啟動中（`isStartingHelper == true`）、120 秒閒置已卸載、語音總開關關閉，或選定引擎為 `.breeze`/`.senseVoice`/`.qwen3ASR`（0.6B）時，一律 0 ms 回傳 `.skipped` 且 `helperLaunches == 0`（0 次 spawn；正向對照：先由語音暖機後才允許重排）。
- RR11: 紅線 A 安全輸入防護：`isSecureInput()` 於組字首鍵、中途（即便送出前關閉）或停頓當下為 `true` 時，0 bytes 寫入 `TaipoQwenHelper` 管線且不呼叫重排（正向對照：安全輸入結束後的新乾淨緩衝區正常呼叫重排）。
- RR12: Stage 2／編輯／原地重打／過期緩衝區與跨子句防護：重排抵達時若 `isSelecting == true`、`segmentCursor != nil`、`isRetyping == true`、`tailKeys != expected` 或 `fixed.count != expectedFixedCount`，`applyRerankedGenerated` 回傳 `false` 且零變更候選列與游標。
- RR13: Enter／Tab／標點同步路徑零介入：`Key2TextPolicy.finishBeforeCommit`（Enter、標點、Tab）絕不派送或等待 `log P` 重排；在途重排於使用者按 Enter 送出後被世代取消並丟棄。
- RR14: IPC fail-closed 與 `QW41` 不退化：SenseVoice `version == 1` 拒絕 `0x04`/`0x85`；`version == 2` 維持拒絕已移除之 `0x03`/`0x84`（`QW41`）；`scoreCandidates` 拒絕 `count ∈ {0, 1, 5}`、空字串、單筆 `> 1,024 B`、總 payload `> 4,096 B`、無效 UTF-8 與尾端多餘位元組；`candidateScores` 拒絕數量不符、截斷與非有限浮點數（`NaN`/`±Inf`）。
- RR15: 重排逾時／崩潰／協定錯誤／錯誤碼 fail-open（使用 `taipo-voice-helper-fake`）：`scoreCandidates` 超過 `rerankTimeout`（`500 ms`）、遇 EOF 或協定錯誤時立即終止並 `waitpid` 回收子程序（無殭屍），打字靜默保留原 Key2Text 候選；收到 `.error(.scoringFailed)` 時保留子程序存活並 fail-open。
- RR16: 語音高優先搶佔與在途有界上限（OD-4=1）：在背景重排尚待寫管而語音 `transcribe`/`preview` 同時抵達時，重排寫管前檢查取消／語音旗標並立即讓路；若語音 `transcribe` 撞上已在途重排持有 `Coordinator.busy`，重排絕不餓死語音且等待時間嚴格受 `≤ rerankTimeout`（`500 ms`）上限保護（逾時即回收並讓語音接手），`preview` 遇在途重排則 0 ms 跳過。
- RR17: 異常與超長候選防護：僅 1 筆候選、全重複候選、含 `<|endoftext|>`/`<|audio_pad|>` 字面文字、或超過 `maxScoreTokens = 128` 時安全消毒／截斷或跳過，絕不崩潰或觸發 OOM；`L_max > 48` 自動切為 `B ≤ 2` 微批次。
- RR18: 數值容錯：任一候選之 `k2t_score` 或 `qwen_sum_logp` 為 `NaN`／`+Inf`／`-Inf` 時安全降級忽略該候選或維持原順序，絕不將無效分數候選排上 `#0`。
- RR19: 公開／私密隔離閘門（ADR-001 / Spec 019）：`./scripts/public-sync.sh --dry-run --source worktree` 通過，本規格與全部測試案例零私密語料與零第三方 CC BY-SA 原文。

### Budget
- RR20: [measure] 準確率、乾淨句保護與英文保留門檻（501 句實測集，`key2text-int4` `.cpuOnly` `batched_b4` ＋ `moona3k/mlx-qwen3-asr-1.7b-4bit`，OD-1=A `λ=0.10, τ=0.10, minChars=4, cjkSpaceGuard`）：
  - 門檻：全體嚴格 Top-1 `≥ 79.0%`、中立純繁中 `≥ 80.0%`、中立開發者混打 `≥ 70.0%`、乾淨句回歸率 `≤ 0.5%`、英文詞破壞句數 `= 0`。
  - 2026-12-08 實測（M1 Pro，commit `393f9b7`，`load1 = 6.25 → 7.22`）：全體 **`397/501 (79.24%，+6.19 pp)`**、中立純繁中 **`33/40 (82.50%，+10.00 pp)`**、中立開發者混打 **`28/40 (70.00%，+7.50 pp)`**、乾淨句回歸 **`1/366 (0.27%)`**（4/5 測集 `0.00%`）、英文詞 **`0` 破壞（`151→156/177`，`+5`）** — PASS。
  - 指令：`/tmp/tab-slow-think-smoke/.venv/bin/python /tmp/m2-1-calibration/analyze_fusion.py`；Swift 端對端驗證：`TAIPO_QWEN_RERANK_E2E=1 swift test --filter rr3RealQwenHelperE2E`。
- RR21: [measure] 批次重排熱態延遲門檻（M1 Pro，暖機 `Qwen3-ASR 1.7B 4-bit`，`B=2..4` 單次批次前向含每筆 `clear_cache`）：
  - 門檻：`p50 ≤ 100 ms`、`p95 ≤ 120 ms`。
  - 2026-12-08 Python MLX 實測（`n = 80` 中立句，`load1 = 6.25 → 7.22`）：無每筆清快取 3 輪 **`p50 = 89.37 ms / p95 = 96.72 ms`**；每筆 `clear_cache()` **`p50 = 94.54 ms / p95 = 100.00 ms`**（較順序 `117.39 / 125.79 ms` 快 `1.24–1.31×`） — PASS。
  - 2026-12-08 Swift `TaipoQwenHelper` 實機複測（`TAIPO_QWEN_RERANK_E2E=1 swift test --filter rr3RealQwenHelperE2E`，80 次連續 `B=4` 批次含每筆 `Memory.clearCache()`，`load1 = 16.45 → 15.61`）：`helper` **`p50 = 85.98 ms / p95 = 94.98 ms`**，含 IPC 管線往返 **`rt p50 = 86.07 ms / p95 = 95.11 ms`** — **PASS**。
- RR22: [measure] 零額外權重記憶體與 Metal 緩衝池穩態門檻：
  - 門檻：額外權重記憶體 `= 0 MB`；連續 80 次批次重排後 `TaipoQwenHelper` `phys_footprint` 較載入後穩態增量 `≤ +100 MB`。
  - 2026-12-08 Python MLX 實測（`footprint -p <pid>`）：載入後 `1,370.0 MB` → 80 次每筆 `clear_cache()` 後 **`1,403.0 MB`（`+33.0 MB`）** — PASS（對照組未清快取 240 次暴漲至 `4,716.0 MB`，證明每次 `Memory.clearCache()` 為必要契約）。
  - 2026-12-08 Swift `TaipoQwenHelper` 實機複測（`proc_pid_rusage` `ri_phys_footprint`，`load1 = 16.45 → 15.61`）：載入後 `1,420.6 MB` → 暖機 1 次後 `1,514.6 MB` → 連續 80 次 `B=4` 每筆 `Memory.clearCache()` 後 **`1,512.9 MB`（較載入後 `+92.3 MB ≤ +100 MB`；80 次間穩態漂移 `-1.7 MB`，0 MB 成長）** — **PASS**。

### Observability
- RR23: 零內容外洩結構化日誌（ADR-001）：所有 `typing rerank` 日誌與錯誤描述僅含數值與枚舉欄位（`backend`、`candidates`、`swapped`、`delta`、`helper_ms`、`rt_ms`、`outcome`、`reason`），單元測試驗證候選文字、按鍵、個人詞條與家目錄路徑零出現；`TaipoQwenHelper` 維持零日誌。
- RR24: [manual] 另案核准打包安裝 `Taipo.app` 後，Owner 實機確認：(a) 未開啟或未暖機 Qwen 1.7B 時打字 0 ms 延遲、0 MB 額外記憶體；(b) 語音喚醒 1.7B 後打純繁中同音句停頓自動修正 `#1`，且 `log stream` 僅印出無文字內容之結構化紀錄；(c) 隨時按右 Shift 開始錄音零卡頓。

## 簡化審查

1. **質疑需求**：每項元件皆直接對應明確 Force——純 Swift 融合評分與守衛（FC3、FC8）、IPC v2 `0x04`/`0x85`（FC9）、複用 `Qwen3ASRModel.callAsFunction` + `MLXNN.crossEntropy`（FC1、FC8）、每筆 `Memory.clearCache()`（FC7）、非阻塞語音優先門與零冷啟動檢查（FC1、FC2）、`applyRerankedGenerated` 雙重守衛與個人記憶保護（FC5、FC6）。
2. **刪除**：
   - 刪除「fork 或 patch `mlx-audio-swift`」需求：稽核證實 `Qwen3ASRModel.callAsFunction(inputIds:)` 與 `tokenizer` 皆為 `public`，0 行上游修改即可執行批次純文字前向。
   - 刪除「生成式校對／1-Tab 慢思考 LLM」：煙霧實驗證實 1.7B 生成式 100% 收益來自 Beam 內重排卻付出 `800 ms`、`+1.28 GB RAM` 與 `40%` 乾淨句破壞。
   - 刪除「Enter／標點同步路徑整合重排」與「額外獨立重排 helper 子程序」：直接複用現有 `TaipoQwenHelper` 管線，維持 0 額外程序、0 額外權重、Enter 0 ms 增量。
   - 刪除「`mean log P`／`char_norm` 雙軌公式」與複雜動態權重：501 句實測證實單一線性公式 `k2t + 0.10 × qwen_eot_sum` 搭配 `τ` 門檻即位於寬廣平穩高原且零英文破壞。
3. **簡化**：沿用既有 `VoiceHelperFrame` 16-byte 訊框、`VoiceRecognizerRouter.Coordinator` 非阻塞 `busy` 門（與 `preview` 相同模式）及 `CompositionSession.insertGenerated` 個人記憶修補路徑，不另建第二套候選狀態機。
4. **縮短驗證週期**：融合公式、邊界、個人記憶、安全輸入與 Stage 2 防護全部由純 Swift `swift test` 與 `taipo-voice-helper-fake` 秒級驗證；真模型數值與記憶體僅於本機 `TaipoQwenHelper` 端到端測試執行。
5. **自動化**：Stage 4 啟用後全部納入 `swift test`、`swift run taipo-dev check-traceability`、`swift run taipo-dev render-test-plan --check`（以 `qwen-rerank-cases.json` 驅動 `RR1` 測試計畫表）與 `./scripts/public-sync.sh --dry-run`。

## Test Plan（由 `taipo-dev render-test-plan` 自動產生）

<!-- test-plan:start Tests/TaipoKey2TextTests/Cases/qwen-rerank-cases.json -->
| ID | Case | Given | Expect |
| --- | --- | --- | --- |
| RR1 | homophone-promote-rank2 | 真實 Beam=4：`#1 我已經祭出信件請你收信之後回覆我` (-0.3247 / -79.667) vs `#2 我已經寄出信件請你收信之後回覆我` (-0.4645 / -62.661) | `shouldRerank = true`，`Δfused = +1.5609 > 0.10`，升格 `#2` 為 `#0`、原 `#0` 移至 `#1` |
| RR1 | homophone-promote-rank4 | 真實 Beam=4：`#1 我已經把修改好的程式馬上傳上去了` (-0.2316 / -57.524) vs `#4 我已經把修改好的程式碼上傳上去了` (-0.8632 / -49.142) | `shouldRerank = true`，`Δfused = +0.2066 > 0.10`，升格 `#4` 為 `#0`、原 `#0` 移至 `#1` |
| RR1 | mixed-en-promote-rank3 | 真實 Beam=4：`#1 請確認 Gitchub Actions 有沒有通過` (+0.0742 / -72.850) vs `#3 請確認 GitHub Actions 有沒有通過` (-0.2047 / -49.077) | `shouldRerank = true`，`Δfused = +2.0983 > 0.10`，升格 `#3` 修正英文拼寫 |
| RR1 | clean-sentence-protected | 真實 Beam=4：`#1 我再確認一次以免在現場出錯` (-0.2149 / -63.098) vs `#2 我在確認一次以免在現場出錯` (-0.6100 / -61.740) | `Δfused = -0.2593 ≤ 0.10`，維持 `#0` 零回歸 |
| RR1 | margin-exact-equality-keeps-top0 | 邊界 `Δfused == 0.10`（`k2t = [-1.0, -1.0]`，`qwen = [-20.0, -19.0]`） | 嚴格大於門檻，`Δfused == 0.10` 維持原順序 `swapped = false` |
| RR1 | margin-strictly-above-promotes | 正向對照 `Δfused = 0.11 > 0.10`（`k2t = [-1.0, -1.0]`，`qwen = [-20.0, -18.9]`） | 大於門檻，`swapped = true` 升格 `#1` |
| RR1 | min-chars-3-skipped | 主候選僅 3 字 `今天好` / `今天豪`（`< minChars = 4`） | `shouldRerank = false`，`swapped = false` 跳過重排 |
| RR1 | min-chars-4-eligible | 正向對照：主候選滿 4 字 `今天添氣` / `今天天氣`（`== minChars = 4`） | `shouldRerank = true`，`swapped = true` 正常升格 |
| RR1 | cjk-space-guard-blocks-space-only | `#2` 僅在中文字間多出空白（`請確認 程式碼 有沒有問題` vs `#1 請確認程式碼有沒有問題`）且 Qwen 分數較高 | `cjkSpaceGuard` 阻擋偽升格，`swapped = false` 維持 `#1` |
| RR1 | cjk-space-guard-allows-ascii-word-space | 正向對照：`#2` 還原英文單詞間空白（`請確認GitHub Actions有沒有通過` vs `#1 請確認GitHubActions有沒有通過`） | 英文單詞間空白不屬 CJK 空白守衛範圍，`swapped = true` 正常升格 |
| RR17 | single-candidate-skipped | 僅有 1 筆候選 `我已經寄出信件了` | `shouldRerank = false`，`swapped = false` |
| RR17 | all-duplicate-candidates-skipped | 兩筆完全重複候選 `我已經寄出信件了` | 相異候選數 `< 2`，`shouldRerank = false`，`swapped = false` |
<!-- test-plan:end -->

## Open Decisions（Owner 已拍板，2026-12-08）

### OD-1：分數融合公式與升格門檻（**已核准：選項 A，Balanced**）
- **已拍板：選項 A（Balanced）**：`Fused(i) = k2t_score(i) + 0.10 × qwen_eot_sum_logp(i)`，升格門檻 `τ = 0.10`（`Δfused > 0.10`，等於維持 `#0`），`minChars = 4`，開啟 `cjkSpaceGuard`。
  - 501 句實測：全體嚴格 Top-1 **`73.05% → 79.24%`（`+6.19 pp`）**、中立純繁中 **`72.50% → 82.50%`（`+10.00 pp`）**、中立開發者混打 **`62.50% → 70.00%`（`+7.50 pp`，`3/3` 全修）**、乾淨句回歸僅 **`1/366`（`0.27%`）**（中立與同音等 4/5 測集為 `0.00%`）、英文 **`0` 破壞（`+5` 詞）**。
- *未採行*：選項 B（`τ = 0.50`）與選項 C（`λ = 0.15, τ = 0.05`）。

### OD-2：設定開關與預設狀態（**已核准：選項 A，預設開啟**）
- **已拍板：選項 A**：於設定頁 Key2Text 區塊新增獨立開關「語音模型常駐時自動重排候選（Qwen `log P`）」（`Key2TextRerankSettings`），**預設開啟（`true`）**——因嚴守零冷啟動，未用 Qwen 1.7B 語音時完全 0 ms / 0 MB 無感，一旦剛用過語音即自動享受免費精準度加成。
- *未採行*：選項 B（預設關閉）。

### OD-3：打字重排是否重置語音子程序的 120 秒閒置卸載計時器（**已核准：選項 A，不重置**）
- **已拍板：選項 A**：打字重排**不重置** 120 秒語音閒置計時器（僅實際語音辨識重置），嚴守 Spec 034 記憶體紀律。
- *未採行*：選項 B（每次重排重置 120 秒計時器）。

### OD-4：語音轉錄撞上「已在途」打字重排之處理策略（**已核准：選項 1，2026-12-09**）
- **已拍板：選項 1（保留暖機模型＋有界上限）**：正常語音錄音啟動時 `VoiceSession.state != .idle` 已阻止新重排，而在途重排通常僅 `~86 ms`；若正式語音 `transcribe` 仍恰巧撞上已在途重排持有 `Coordinator.busy`，等待該筆在途請求完成（最壞受 `rerankTimeout = 500 ms` 保護，逾時即終止回收），以保留暖機 `Qwen3-ASR 1.7B` 模型而不付出約 `1.5 s` 冷重載代價；`preview` 則 0 ms 跳過。
- *未採行*：選項 2（語音抵達時立即強殺在途重排子程序，代價為語音多等 `~1.5 s` 重載模型）。

## Non-goals

- **不為打字冷啟動 Qwen 1.7B，也不載入獨立文字重排模型**（例如另載 `Qwen3-0.6B-4bit` 需 `+603 MB` RAM，或自訓 15–30 MB TinyLM 常駐重排，屬後續獨立里程碑）。
- **不對 `Qwen3-ASR 0.6B`、SenseVoice 或 Breeze 啟用 `log P` 重排**（`0.6B` ASR 權重尚未完成 501 句乾淨句回歸校準，且 SenseVoice／Breeze 無可用中文自回歸文字解碼器）。
- **不做生成式整句校對或 1-Tab LLM 改寫**（已由 2026-12-08 煙霧實驗實測否決）。
- **不解決 Beam Top-4 之外的硬傷**（例如注音同欄覆寫 `現走愛→現在`、`Swift→Switch`、`執行續→執行緒`，屬前端正規化與模型訓練里程碑）。
- **不納入 `Taipo.app` 安裝打包（`scripts/install-ime.sh`）**（另案排程核准）。
- **不支援 iOS 端 MLX `log P` 重排**（iOS 鍵盤 Extension 記憶體上限 48–60 MB，僅共用純 Swift `Key2TextRerankScorer` 結構但不啟動 MLX）。
