# Taipo 工作線 F（`vcore-`）：實驗 0-B `sherpa-onnx` Streaming Zipformer Bilingual `int8` 同框實測報告（含擴充重複量測與 Stage 5 覆核定案）

## 1. COLLAB 登記與 Handoff 資訊

- **工作線名稱**：F 線 — macOS 語音主路徑／實驗 0-B（候選 #1 輕量串流聲學前端同框實測）
- **Owner session（本執行緒）**：`mcp:launch:8538c74fad717247f64ed0a53096a8d3d6ec1481d73dab90c5d017db14cf14c5`
- **PM session**：`mcp:launch:42e91c9279f3869017df65e51ad6ffe88bbaf0137c645ba09fa8bfab994a8475`
- **前序基線報告**：`vcore-exp0-report-2026-11-23.md`（實驗 0-A + Breeze 同框參考 + 候選盤點）
- **Branch**：`exp/voice-core-exp0`（目前為本地未 push 分支：`git ls-remote origin refs/heads/exp/voice-core-exp0` 為空，符合開發期間不擅自 push 之紅線）
- **Worktree 路徑**：`~/.t3/worktrees/taipo/exp-voice-core-exp0-1058798a985c21c2`（`$HOME` 相對展開，配合 `Spec 019 G19` `public_leak_gate.py` 規則）
- **檔名前綴**：`vcore-`
- **起點 commit SHA（`origin/main`）**：`2c1c83dd1d04ee18e55cd7c47278415bb83fe81e`
- **實驗 0-B 程式碼與報告演進**：
  - `1390b168c82dce85389336487365c37b841c2eac`：初版 `Sources/taipo-bench/SherpaBridge.swift`、`exp0-sherpa-abi` 與 `exp0-coresident-sherpa`。
  - `b65d9d7d4bdd630b81b1699108447fcf1577be94`：修正 Release（`-O`）ARC 於 `--hold-seconds` 睡眠前釋放物件問題（`withExtendedLifetime` + `MEM[post-hold]` + `KEEPALIVE`）；Stage 5 Round-1（`be3248e`）回傳 `PASS` 並指出 2 項 major／10 項 minor。
  - **`1fe312bff9f003b034240d76fc56e6160af597ec`（現行定案程式碼，之後僅修改本報告 Markdown 檔案）**：
    1. `Sources/taipo-bench/SherpaBridge.swift`：於 `SherpaOnnxOnlineCtcFstDecoderConfig` 補齊 4-byte tail padding（`_pad: Int32`），使 Swift `size == stride == 16` 與 C `sizeof` 完全一致；以 `defer { if !initialized { dlclose(h) } }` 消除 `dlsym` 拋錯時之 handle leak；擴充 `abiReport()` 覆蓋全部 **11 個** C struct；為 `streamChunks` 加入 `onChunk` / `shouldStop` 控制回呼。
    2. `Sources/taipo-bench/main.swift`：修正 `exp0-coresident-sherpa`，三階段（`standalone` / `coresident` / `concurrent`）皆先 `resetPrefixCache()` + 相同 5 題暖身並使用完全相同之 20 題滑動測資（`benchCases = cases[50..<70]`）；並發階段改由 `ReadyGate` 同步啟動、`Sherpa` 連續迴圈串流直到第 20 題決策完全結束才停止，實證 **`CONCURRENT_OVERLAP clef=20/20`**（100% 重疊）。
  - `3f1f5192da81ab8a4806a5fefe5a7b9720d569f9`：Stage 5 Round-2 驗證全數程式碼、ABI、gates 與記憶體上限後，指出 `B4` 並發宣稱「零退化」無法重現（`VERDICT: FAIL`）。
  - `23c81f9ebdbb00914ae149972c96c5e16ab503d2`：擴充本機 `B3 (n=6)` / `B4 (n=10)` 並納入 Round-2 獨立數據如實揭露 `B4` 間歇退化；Stage 5 Round-3 獲 **`VERDICT: PASS`**（0 critical / 0 major / 11 non-blocking minor），並於本最終 Markdown 提交全數收斂定案。
  - **建置時間註記**：本機 `n = 25` 次量測使用之 `.build/xcode/Build/Products/Release/taipo-bench`（`68,669,320 B`）建置於 `2026-11-23 12:41:52 CST`，當時工作樹程式碼與 `1fe312b` 完全相同（`1fe312b` 後未修改任何 Swift 檔，於 `3f1f519` 執行 `xcodebuild` 亦維持該 binary 未變）；Fable Round-2 亦自 git commit 重新建置並重現相同結果，Fable Round-3 則以作者 binary 與 Round-2 自建 binary 交錯重跑驗證退化屬同一行為特徵。
- **測試機台規格**：`MacBookPro18,3`、Apple M1 Pro、**32 GiB（`34,359,738,368` bytes）統一記憶體**（高於 F3 16 GB 起步規範）、macOS `26.3`（Build `25D125`）、Swift `6.3.1`、Xcode `26.4.1`（`17E202`）。
- **測試負載揭露（對照 PM §8 要求）**：
  - PM 文件 §8 要求延遲基準應於低負載機台量測；本次 25 次實測期間系統 1 分鐘 load average 介於 **`5.24–17.42`**、`CPU idle` 介於 **`57.98%–78.10%`**（Fable Round-2 為 `load 7.12–16.75+`、`idle ~72%` 起，Round-3 為 `load 9.0–11.3`），**不屬於嚴格低負載閒置機台**。因此本報告僅將實測延遲忠實呈現為實測區間（不宣稱低負載基線或絕對上界）。
- **合成音檔素材（非真實語音／非私有資料）**：使用 `macOS say -v Meijia` 與 `afconvert` 合成之 **16 kHz mono Int16 PCM WAV**（`235,142 bytes`、約 `7.22 s`，程式端經 `AVAudioFile` 讀取為 `Float` `[Float]` 餵入），存放於工作階段暫存區（不納入 git），測試中**不印出、不儲存任何辨識文字**，僅記錄統計數字（`outputChars` / `outputTokens` / `endpoints`）。
- **紅線與規則查核**：
  - 未修改 `pm/taipo` worktree（`~/.t3/worktrees/taipo/pm-taipo-8c60f1ca5b2bf994` 維持 clean）。
  - 未修改 `Spec 012` W5 測試、`docs/specs/012-voice-input/spec.md`、`MicrophoneRecorder.swift` 或 `Voice.swift` 之不存音檔註解。
  - 未讀取 `~/Library/Application Support/Taipo/user.json`、`private/` 或 `~/Library/Application Support/Taipo/asr-eval/`；僅下載經 owner 核准之 **推薦 #1 Streaming Zipformer Bilingual (`int8`)** 與 `sherpa-onnx v2.0.3` arm64 shared C runtime 至 `~/Library/Application Support/Taipo/`。
  - 尚未啟動實驗 1–2；未 push、未開 PR、未執行 `scripts/install-ime.sh`、未顯示可見視窗。

---

## 2. 實驗 0-B 判定總結（Elimination Verdict）

> **總判定：**
> 1. **記憶體**：在總計 25 次本機擴充實測（`B1-t1-int8` `n=3`、`B1` `n=3`、`B2` `n=3`、`B3` `n=6`、`B4` `n=10`）加上 Fable 三輪獨立驗證合計 25 次獨立行程（Round-1 7 次、Round-2 10 次、Round-3 8 次）中，Zipformer Bilingual `int8` 純聲學穩態增量最小為 **`+349.5 MiB`（`+366.5 MB`）**、本機中位 **`+361.7 ~ +378.8 MiB`（`+379.3 ~ +397.2 MB`）**、最大 **`+398.8 MiB`（`+418.2 MB`）**（含並發決策後同框增量最高為 Fable Round-1 所測 **`+409.1 MiB` / `+429.0 MB`**）。**確定超過原訂 `≤ 350 MB`（十進位）設定線**；本工作線不擅自放寬門檻，呈請 Owner 決定是否核准調整實驗期上限（第 7 節）。
> 2. **Metal GPU 記憶體配置無顯著新增與串流計算**：`IOAccelerator (graphics)` 在同框時相較獨立 `Clef-mini`（`357 MiB`）維持 `356–357 MiB`（Fable Round-2 9 次同框中 `B3`、`B4` 各 1 次見 `364 MiB`，獨立 Zipformer 為 `16 KB`），CPU 端 100 ms 串流分塊計算皆遠低於即時門檻；惟 GPU/CPU 並發提交排程是否間歇競爭則見第 3 點 `B4` 假說。
> 3. **並發 `Clef-mini` 決策延遲（重要區別：`greedy` 近持平 vs `beam` 間歇退化）**：同 20 題＋同初始 cache＋`20/20` 全重疊下，**`B3`（`greedy_search`）幾乎持平**（本機 6 次配對 `Δp95 = −0.5 ~ +2.4 ms`；Fable Round-2 4 次 `−0.6 ~ +6.4 ms`），而 **`B4`（`modified_beam_search`）會出現間歇性並發退化**（本機 `n=10` 配對 `Δp95` 高達 `+5.1 ms / Δmax +9.0 ms`，Fable Round-2 `n=5` 中 4/5 次出現 `Δp50 +4.5 ~ +14.4 ms`、`Δp95 +9.8 ~ +57.5 ms`，Fable Round-3 作者 binary `n=4` 中亦有 1/4 次見 `Δp50 +5.2 / Δp95 +14.2 ms`；所有 `B4` 量測中單次最差 `p50` 為 **`83.4 ms`（Round-2 r4）**、單次最差 `p95 / max` 為 **`140.5 / 159.9 ms`（Round-2 r1）**，原因未查明）。但即使在最差退化點，`B4` 仍低於實驗期（`p50 ≤ 300 / p95 ≤ 500 ms`）與終極（`p50 ≤ 150 / p95 ≤ 300 ms`）決策延遲門檻。

1. **聲學前端記憶體實測分佈（較 `Breeze-ASR-25` 狂省 `1.34 ~ 1.54 GiB`，`1 GiB = 1,024 MiB`）【實測】**：
   - **單獨組（`post-sherpa-round-5 − post-lexicon`，各 `n = 3` min / median / max）**：
     - `B1-t1-int8`（`threads=1`, `decoder.int8.onnx`）：增量 **`+364.7 / +372.1 / +380.9 MiB`**（**`+382.4 / +390.2 / +399.4 MB`**）；總 footprint `396.4 / 403.8 / 409.1 MiB`（`415.6 / 423.4 / 429.0 MB`）。
     - `B1`（`threads=2`, FP32 decoder, `greedy_search`）：增量 **`+367.1 / +369.5 / +398.8 MiB`**（**`+384.9 / +387.5 / +418.2 MB`**）；總 footprint `398.5 / 403.1 / 428.1 MiB`（`417.8 / 422.7 / 448.9 MB`）。
     - `B2`（`threads=2`, FP32 decoder, `modified_beam_search`）：增量 **`+365.5 / +378.8 / +389.8 MiB`**（**`+383.4 / +397.2 / +408.7 MB`**）；總 footprint `398.2 / 406.3 / 422.3 MiB`（`417.6 / 426.0 / 442.8 MB`）。
     - **組態比較事實**：`decoder.int8 + threads=1`（`B1-t1-int8`）總量與增量中位（`403.8 / +372.1 MiB`）與 FP32 `threads=2`（`B1` `403.1 / +369.5 MiB`）完全重疊於 allocator 抖動帶內，**無可靠節省**；`modified_beam_search`（`B2`、`B4`）與 `greedy_search`（`B1`、`B3`）之記憶體亦重疊於抖動範圍內。
   - **同框組（與 `Lexicon + Qwen3-0.6B-MLX-4bit persistent kvStep=64` 同框，`B3 n=6`, `B4 n=10`）**：
     - **`B3`（`greedy_search`, `n=6` min / median / max）**：
       - 純聲學穩態增量（`r5 − post-clef-only`）：**`+349.5 / +362.8 / +376.6 MiB`**（**`+366.5 / +380.4 / +394.8 MB`**）；Fable Round-2 (`n=4`) 最大見 `+380.1 MiB`（`+398.6 MB`）。
       - 並發後增量（`post-concurrent − post-clef-only`）：**`+355.9 / +376.8 / +387.8 MiB`**（**`+373.2 / +395.1 / +406.6 MB`**）；Fable Round-1 高負載曾達 `+409.1 MiB`（`+429.0 MB`）。
       - 總穩態（`post-concurrent`）：**`823.7 / 843.8 / 849.0 MiB`**（**`863.7 / 884.8 / 890.2 MB`**）；`/usr/bin/time -l` 峰值 **`902.7 / 917.3 / 924.9 MiB`**（**`946.5 / 961.8 / 969.8 MB`**）。
     - **`B4`（`modified_beam_search`, `n=10` min / median / max）**：
       - 純聲學穩態增量（`r5 − post-clef-only`）：**`+356.9 / +361.7 / +386.4 MiB`**（**`+374.2 / +379.3 / +405.1 MB`**）。
       - 並發後增量（`post-concurrent − post-clef-only`）：**`+367.7 / +374.7 / +406.3 MiB`**（**`+385.6 / +392.9 / +426.0 MB`**）；Fable Round-2 (`n=5`) 最大見 `+392.9 MiB`（`+412.0 MB`）。
       - 總穩態（`post-concurrent`）：**`827.8 / 838.3 / 866.8 MiB`**（**`868.0 / 879.0 / 908.9 MB`**）；`/usr/bin/time -l` 峰值 **`905.1 / 912.3 / 935.6 MiB`**（**`949.1 / 956.6 / 981.1 MB`**）。
   - **較被淘汰之 `Breeze-ASR-25` 節省量（`1 GiB = 1,024 MiB`）**：
     - 較 `Breeze q5_0`（穩態 `2,415.5 MiB`／峰值 `2,440.3 MiB`）：`B3`/`B4` 穩態中位省 **`1,571.7–1,577.2 MiB`（`1.53–1.54 GiB`, `-65.1% ~ -65.3%`）**，峰值中位省 **`1,523.0–1,528.0 MiB`（`1.49 GiB`）**。
     - 較 `Breeze q4_0`（穩態 `2,211.0 MiB`／峰值 `2,243.1 MiB`）：`B3`/`B4` 穩態中位省 **`1,367.2–1,372.7 MiB`（`1.34 GiB`, `-61.8% ~ -62.1%`）**，峰值中位省 **`1,325.8–1,330.8 MiB`（`1.29–1.30 GiB`）**。
   - **`footprint -p` 實體配置拆解（注意：蘋果 `/usr/bin/footprint` 以 16 KB page 計並輸出二進位 `MiB` 值，惟工具表面字樣印成 `"MB"`）**：獨立 Zipformer 為 `MALLOC_SMALL 260–292 MiB + MALLOC_LARGE 131 MiB`（總 `396–428 MiB`（`footprint 標示 MB`）），`IOAccelerator (graphics)` 僅 `16 KB`；同框 `B3`/`B4` 本機 16 次均為 `IOAccelerator (graphics) 356–357 MiB`（Fable Round-2 9 次同框中 `B3`、`B4` 各 1 次曾見 `364 MiB`，獨立 `Clef-mini` 為 `357 MiB`，無 Metal buffer 爆增現象）。

2. **CPU 串流計算速度與 `20/20` 並發決策延遲表現【實測】**：
   - **CPU 串流 RTF（全部 5 組一致採 `min–max` 全距）**：`7.22 s + 0.8 s`（`81` chunks/round），`greedy` 整段 RTF 為 **`0.0338–0.0722`**（`B1`, 中位 `0.0351`）與 **`0.0319–0.0594`**（`B3`, 中位 `0.0338`）；`B1-t1-int8` 為 **`0.0440–0.0476`**（中位 `0.0447`）；`modified_beam_search` 為 **`0.0399–0.0459`**（`B2`, 中位 `0.0406`）與 **`0.0377–0.0454`**（`B4`, 中位 `0.0403`）。並發下 100 ms chunk `p95` 僅 `11.8–14.6 ms`。
   - **同框全重疊 `Clef-mini` 並發延遲（同 20 題 `benchCases`、每次前均 `resetPrefixCache()`）**：
     - **`B3`（`greedy`, `n=6` 本機 + `n=4` Fable Round-2）**：本機 6 次單次配對差值為 `Δp50 = −1.2 ~ +2.5 ms`、`Δp95 = −0.5 ~ +2.4 ms`（`concurrent p50 = 68.1–73.5 ms, p95 = 81.6–86.0 ms`）；Fable Round-2 4 次交錯為 3/4 持平（`Δp95 = −0.6, +1.2, −0.2 ms`）、1/4 `+6.4 ms`（最高並發 `p95 = 89.1 ms`）。
     - **`B4`（`beam`, `n=10` 本機 + `n=5` Fable Round-2 + `n=8` Fable Round-3）**：呈現**間歇性並發延遲退化**。本機 10 次單次配對差值為 `Δp50 = −2.1 ~ +2.4 ms`、`Δp95 = −2.1 ~ +5.1 ms`、`Δmax = −2.1 ~ +9.0 ms`（分別發生於 `r1 Δp95 +3.0 ms`、`r6 +2.4/+2.0/+6.9 ms`、`r9 Δp95 +5.1/Δmax +9.0 ms`）；Fable Round-2 以相同 `3f1f519` 自建二進位執行 5 次中 **4/5 次** 出現更顯著退化（`Δp50 = +4.5 ~ +14.4 ms`、`Δp95 = +9.8 ~ +57.5 ms`，包含 `load 7.12 / idle 72.2%` 之 `r4` 仍見 `Δp50 +14.4 / Δp95 +9.8 ms`，**不支持**「僅由極高負載觸發」假說【推論／估算】，註：`load 7.12` 仍非低負載閒置機台）；Fable Round-3 在 `load 9.0–11.3` 以作者 binary（4 次：3 持平 + **1 次退化 `Δp50 +5.2 / Δp95 +14.2 ms`**，`clef_span_ms 1,548.1 ms`）與 Round-2 binary（4 次：4 持平 `Δp95 −3.0 ~ +3.3 ms`，`clef_span_ms` 最大 `1,454.4 ms`）交錯執行，實證退化在兩份 binary 上皆屬間歇再現（並非特定 binary 差異所致）。綜合全部 23 次 `B4` 行程，單次最差 `p50 = 83.4 ms`（Round-2 `r4`）、單次最差 `p95 = 140.5 ms / max = 159.9 ms`（Round-2 `r1`）。
     - 退化根因目前**尚未查明**（【推論／估算】：連續無間隙 `beam=4` CPU 搜尋與狀態配置相比 `greedy` 更易與 MLX GPU submit／統一記憶體存取排程爭搶）；實驗 1 規劃前若考慮採用 `modified_beam_search`，須同時比對 `greedy` vs `beam` 之 `s2twp MER` 差距與並發抖動代價（本壓力測試採連續無停頓餵入而非 100 ms 真實即時等待，屬【推論／估算】較真實場景嚴苛之條件）。

3. **精度未測聲明**：本階段僅使用單一合成國語音訊檢驗記憶體與系統並發行為；**台灣口音與中英夾雜實際辨識率（`s2twp MER`）尚未量測**，須待 Owner 拍板後進入實驗 1（≥ 300 句）驗證。

---

## 3. 下載資產、Checksums 與完整 11-Struct C/Swift ABI 驗證

### 3.1 本機外掛資產盤點（`~/Library/Application Support/Taipo/`，皆未進 git）

- **模型來源**：Hugging Face `csukuangfj/sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20`（固定 commit `98590b7ed6443e77b114204da2757d75e1a642f4`，Apache-2.0），存放於 `~/Library/Application Support/Taipo/models/sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20/`：
  - `int8` decoder 組合（`B1-t1-int8`）：合計 **`189.3 MiB`（`198.5 MB` / `198,515,629 B`）**
  - FP32 decoder 預設組合（`B1`、`B2`、`B3`、`B4`）：合計 **`190.1 MiB`（`199.3 MB` / `199,301,041 B`）**

| 檔案名稱 | 位元組 (`bytes`) | SHA-256 | 備註 |
|---|---|---|---|
| `encoder-epoch-99-avg-1.int8.onnx` | `181,895,032` | `8fa764187a261844f859d7143ebaa563af5d10adfece4c18a8f414c88cba2a9b` | 串流聲學編碼器 |
| `decoder-epoch-99-avg-1.onnx` | `13,876,452` | `2e3b5ec371f8899ee6acd829fd753ba45772df57a91bdf37cde3136354e7db7d` | FP32 解碼器（`B1–B4` 預設） |
| `decoder-epoch-99-avg-1.int8.onnx` | `13,091,040` | `1a70c593d71e53f023f5f55b0b4cfff5055abb786ee3992e5f63dc2e273cc4fa` | `int8` 解碼器（`B1-t1-int8` 對照） |
| `joiner-epoch-99-avg-1.int8.onnx` | `3,228,404` | `1ed689c5ed19dbaa725d9d191bb4822b5f4855a39e1ffd28cbc1f340d25b2ee0` | Transducer joiner |
| `tokens.txt` | `56,317` | `a8e0e4ec53810e433789b54a5c0134a7eaa2ffca595a6334d54c00da858841d3` | BPE + 漢字詞表 |
| `bpe.model` | `244,836` | `bcae393dbc5611be5ffa4c7ae0841558978a5a4f484008cb9dff3a2cc97ebe01` | SentencePiece 原檔（不傳入 `bpe_vocab`） |

- **Runtime 來源**：GitHub Release `k2-fsa/sherpa-onnx` tag **`v2.0.3`**（`sherpa-onnx-v2.0.3-osx-arm64-shared-no-tts-lib.tar.bz2`，tarball SHA-256 `fb8854a17d2abd0704217da577a555a6b4b949f509f54f6e5386ded7c74b8818`），存放於 `~/Library/Application Support/Taipo/runtimes/sherpa-onnx-v2.0.3-osx-arm64/`（動態庫合計 **`31.7 MiB` / `33.2 MB` / `33,242,544 B`**）：

| 檔案名稱 | 位元組 (`bytes`) | SHA-256 |
|---|---|---|
| `lib/libonnxruntime.dylib` (`1.28.2`) | `28,775,120` | `3567d114f7299d559993e536d605a6f46d7bc9d2542004accc80ee9bf5457f0b` |
| `lib/libsherpa-onnx-c-api.dylib` (`2.0.3`) | `4,283,664` | `84d44a412dcbdbb9868f1253b6ef7f0e954e3e444d04d8be67c5e5ddc04e7636` |
| `lib/libsherpa-onnx-cxx-api.dylib` | `183,760` | `2bc5c54a9a68d41a628441c0563b36dccab89efc799e6f1520f5e53942322765` |
| `include/sherpa-onnx/c-api/c-api.h` (`v2.0.3`) | `186,217` | `1f738de63a206328253ff471edda96b011fa1bd6f2a028f82967a7761abc2edd` |

### 3.2 完整 11 個 C/Swift 結構體 ABI 位元組對齊驗證（Commit `1fe312b`）【實測】

以 `clang -Wall -Wextra` 編譯對照程式（直接 `#include "sherpa-onnx/c-api/c-api.h"`）對比 `taipo-bench exp0-sherpa-abi` 全部 11 行輸出並執行 `diff -u`（結果 **`ABI_ALL_DIFF_ZERO`**，全部 `size` / `stride` / `align` / 全部欄位 offset 零差異）：

```text
FeatureConfig size=8 stride=8 align=4 sample_rate=0 feature_dim=4
OnlineTransducer size=24 stride=24 align=8 encoder=0 decoder=8 joiner=16
OnlineParaformer size=16 stride=16 align=8 encoder=0 decoder=8
OnlineZipformer2Ctc size=8 stride=8 align=8 model=0
OnlineNemoCtc size=8 stride=8 align=8 model=0
OnlineToneCtc size=8 stride=8 align=8 model=0
OnlineCtcFstDecoder size=16 stride=16 align=8 graph=0 max_active=8
HomophoneReplacer size=24 stride=24 align=8 dict_dir=0 lexicon=8 rule_fsts=16
OnlineModelConfig size=136 stride=136 align=8 transducer=0 paraformer=24 zipformer2_ctc=40 tokens=48 num_threads=56 provider=64 debug=72 model_type=80 modeling_unit=88 bpe_vocab=96 tokens_buf=104 tokens_buf_size=112 nemo_ctc=120 t_one_ctc=128
OnlineRecognizerConfig size=272 stride=272 align=8 feat_config=0 model_config=8 decoding_method=144 max_active_paths=152 enable_endpoint=156 rule1=160 rule2=164 rule3=168 hotwords_file=176 hotwords_score=184 ctc_fst=192 rule_fsts=208 rule_fars=216 blank_penalty=224 hotwords_buf=232 hotwords_buf_size=240 hr=248
OnlineRecognizerResult size=48 stride=48 align=8 text=0 tokens=8 tokens_arr=16 timestamps=24 count=32 json=40
```

---

## 4. 重複實測記憶體總表（Commit `1fe312b`, Release `xcodebuild`, 共 25 次行程）【實測】

> **量測區間**：`2026-11-23 12:42:48 → 13:09:34 CST`（首輪 `r1..r3` 15 次交錯跑完所有 5 組，`13:07–13:09 CST` 再交錯補測 `B3 r4..r6` 與 `B4 r4..r10` 共 10 次，使 `B3 n=6`、`B4 n=10`；統一使用 `--rounds 5 --hold-seconds 4`，並透過非 SIP `/bin/zsh` wrapper 在 `/usr/bin/time -l` 內設 `DYLD_*`）。全部 25 次均印出 `KEEPALIVE exp0-coresident-sherpa`。
> **單位與統計**：每格列出 **`min / median / max`**；並同時標註二進位 **MiB**（`1,048,576 B`）與十進位 **MB**（`1,000,000 B`）。`/usr/bin/footprint -p` 欄位依工具原輸出以 16 KB page 換算 **MiB**（工具字面印為 `"MB"`）。

### 4.1 記憶體分佈彙總表（`min / median / max`）

| 組態 (`n`) | 基線 `post-lexicon` 或 `post-clef-only` (MiB) | 5 輪後穩態 `post-sherpa-round-5` (`MiB` \| `MB`) | **純聲學穩態增量 `r5 − baseline`** (`MiB` \| `MB`) | 並發後穩態 `post-concurrent` (`MiB` \| `MB`) | **含並發後總同框增量 `post-conc − clef`** (`MiB` \| `MB`) | `MEM[post-hold]` (MiB) & `/usr/bin/footprint -p` (`phys_footprint` / `peak`, 實為 MiB 標示 MB) | `/usr/bin/time -l` 峰值 (`peak memory footprint` `MiB` \| `MB` \| Max RSS `MiB`) |
|---|---|---|---|---|---|---|---|
| **`B1-t1-int8`** (`n=3`, `t=1`, `dec.int8`) | `28.2 / 31.7 / 31.7` | `396.4 / 403.8 / 409.1` \| `415.6 / 423.4 / 429.0` | **+364.7 / +372.1 / +380.9** \| **+382.4 / +390.2 / +399.4** | — | — | `396.4 / 403.8 / 409.2` \| `fp: 396 / 404 / 409`（peak 同左） | `396.4 / 403.8 / 409.2` \| `415.7 / 423.4 / 429.1` \| RSS `428.7–441.5` |
| **`B1`** (`n=3`, `t=2`, `greedy`) | `29.3 / 31.4 / 33.6` | `398.5 / 403.1 / 428.1` \| `417.8 / 422.7 / 448.9` | **+367.1 / +369.5 / +398.8** \| **+384.9 / +387.5 / +418.2** | — | — | `398.5 / 403.2 / 428.1` \| `fp: 398 / 403 / 428`（peak 同左） | `398.5 / 403.2 / 428.1` \| `417.9 / 422.8 / 448.9` \| RSS `430.2–460.4` |
| **`B2`** (`n=3`, `t=2`, `beam`) | `27.5 / 32.5 / 32.7` | `398.2 / 406.3 / 422.3` \| `417.6 / 426.0 / 442.8` | **+365.5 / +378.8 / +389.8** \| **+383.4 / +397.2 / +408.7** | — | — | `398.3 / 406.3 / 422.3` \| `fp: 398 / 406 / 422`（peak 同左） | `398.3 / 406.3 / 422.3` \| `417.6 / 426.1 / 442.8` \| RSS `430.6–454.7` |
| **`B3`** (`n=6`, 同框 `greedy`) | `461.2 / 467.1 / 470.1` | `817.3 / 829.6 / 837.8` \| `857.0 / 870.0 / 878.4` | **+349.5 / +362.8 / +376.6** \| **+366.5 / +380.4 / +394.8** | `823.7 / 843.8 / 849.0` \| `863.7 / 884.8 / 890.2` | **+355.9 / +376.8 / +387.8** \| **+373.2 / +395.1 / +406.6** | `818.1 / 831.7 / 838.1` \| `fp: 823 / 836 / 843`（peak `903 / 918 / 925`） | `902.7 / 917.3 / 924.9` \| `946.5 / 961.8 / 969.8` \| RSS `814.6–840.6` |
| **`B4`** (`n=10`, 同框 `beam`) | `460.1 / 460.8 / 468.6` | `818.7 / 825.9 / 846.9` \| `858.4 / 866.0 / 888.0` | **+356.9 / +361.7 / +386.4** \| **+374.2 / +379.3 / +405.1** | `827.8 / 838.3 / 866.8` \| `868.0 / 879.0 / 908.9` | **+367.7 / +374.7 / +406.3** \| **+385.6 / +392.9 / +426.0** | `819.5 / 827.2 / 854.5` \| `fp: 825 / 835 / 860`（peak `905 / 912 / 936`） | `905.1 / 912.3 / 935.6` \| `949.1 / 956.6 / 981.1` \| RSS `836.6–865.1` |

- **交叉比對 Fable 三輪獨立重跑（共 25 次獨立行程）**：
  - Round-1（`b65d9d7`, `load 16–39`, 共 `7` 次：3 獨立 + `B3 n=2` / `B4 n=2`）：`B3` `r5` 增量 `+369.8 ~ +393.8 MiB`（`+387.7 ~ +412.9 MB`）、並發後 `+387.2 ~ +409.1 MiB`（`+406.0 ~ +429.0 MB`；註：為前版無 `resetPrefixCache` 之單輪結構）。
  - Round-2（`3f1f519`, 共 `10` 次：`B1 n=1` + `B3 n=4` + `B4 n=5` 共 9 次同框）：`B1` `+370.1 MiB`（`+388.0 MB`）；同框最大 `r5` 增量 `+380.1 MiB`（`+398.6 MB`, `B3` r2）、最大並發後增量 `+392.9 MiB`（`+412.0 MB`, `B4` r5）、最大峰值 `966.3 MB`（`B4` r1）。全部皆在 §7 選項 A 建議上限內。
  - Round-3（`23c81f9`, 共 `8` 次交錯 `B4`）：`CONCURRENT_OVERLAP clef=20/20` 全數通過。
- **`footprint -p` vs `MEM[post-hold]` 差值全距**：
  - 本機獨立組（9 次）：`−0.5 ~ +0.2 MiB`（Fable Round-2 `B1` 顯示 `400 MiB` 對 `400.2 MiB`，同級吻合）。
  - 本機同框組（16 次）：`B3`（`n=6`）`+4.6 ~ +5.4 MiB`；`B4`（`n=10`）於 9 次為 `+4.9 ~ +5.6 MiB`、於 **`r10` 為 `+12.3 MiB`**；Fable Round-2 亦於 `B3 r1 / B4 r1` 觀察到 **`+13.2 / +12.4 MiB`**（主因 `footprint -p` 於進入 `hold` 初段抓拍，而 `MEM[post-hold]` 於 4 秒睡眠結束前印出；期間作業系統釋放或回收部分頁面【實測現象】，註：`n3-B4-r10` 於 `post-concurrent` 與 `post-hold` 之 `compressed` 皆為 `0.0 MiB` 仍由 `840.0` 降至 `827.7 MiB`，故實際 OS 頁面回收機制未深究驗證）。
- **各組機器負載與閒置全距**：`B1-t1-int8` `load 10.59–17.42`（idle `57.98%–72.36%`）；`B1` `9.75–16.96`（`61.33%–69.50%`）；`B2` `9.66–15.66`（`59.79%–72.65%`）；`B3` `5.24–15.30`（`58.55%–75.49%`）；`B4` `5.24–14.37`（`61.60%–78.10%`）；總合 25 次 `load 5.24–17.42`、`idle 57.98%–78.10%`。

### 4.2 `/usr/bin/footprint -p` 記憶體組成拆解（單位：二進位 MiB，工具表面標示 `"MB"`）【實測】

| 記憶體區域 (`Dirty`) | 獨立 `Clef-mini`（`vcore-exp0-report` PID `53133`） | `B1-t1-int8` (`n=3`) | `B1` (`n=3`) | `B2` (`n=3`) | `B3` (`n=6`) | `B4` (`n=10`) |
|---|---|---|---|---|---|---|
| `IOAccelerator (graphics)`（MLX GPU） | **357 MiB** | **16 KB** | **16 KB** | **16 KB** | **356–357 MiB**（Fable Round-2 共 9 次同框中 `B3` 1 次見 `364 MiB`） | **356–357 MiB**（Fable Round-2 共 9 次同框中 `B4` 1 次見 `364 MiB`） |
| `MALLOC_SMALL` | 63 MiB | 260–273 MiB | 262–292 MiB | 262–286 MiB | 300–320 MiB | 301–336 MiB |
| `MALLOC_LARGE` | 36 MiB | 131 MiB | 131 MiB | 131 MiB | 159 MiB | 159 MiB |
| **總 `phys_footprint` / `peak`（`MiB`，tool `"MB"`）** | **462 / 552 MiB** | 396–409 / 396–409 MiB | 398–428 / 398–428 MiB | 398–422 / 398–422 MiB | 823–843 / 903–925 MiB | 825–860 / 905–936 MiB |

---

## 5. 串流效能與 `20/20` 全重疊同題決策延遲（含 Fable `B4` 間歇退化實測）【實測】

### 5.1 `sherpa-onnx` 串流速度與 100 ms chunk 延遲（7.22 s WAV + 0.8 s 靜音 = 8.02 s）

| 組態 (`n`) | 載入耗時 (ms, `min/med/max`) | 單輪累計 decode (ms, 全部輪次 `min/med/max`) | 整段 RTF (`min/med/max`) | 單獨 100 ms chunk (`405/run`, ms) 各 run 中位 (`mean/p95/max`) 及極值 `max` | 並發 100 ms chunk (`B3`: `410–413`, `B4`: `341–354`, ms) 中位 (`mean/p95/max`) 及極值 | `endpoints` / `outputChars` / `outputTokens` |
|---|---|---|---|---|---|---|
| `B1-t1-int8` (`n=3`) | `308.3 / 315.8 / 482.0` | `353.0 / 358.9 / 381.9` | `0.0440 / 0.0447 / 0.0476` | `4.4 / 14.9 / 19.1`（max `24.9`） | — | `1 / 46 / 33` |
| `B1` (`n=3`) | `322.7 / 323.5 / 364.4` | `270.9 / 281.4 / 579.1` | `0.0338 / 0.0351 / 0.0722` | `3.7 / 12.7 / 51.2`（max `121.5`） | — | `2 / 33 / 21` |
| `B2` (`n=3`) | `315.7 / 316.3 / 325.0` | `320.4 / 326.0 / 368.1` | `0.0399 / 0.0406 / 0.0459` | `4.0 / 13.8 / 19.4`（max `41.6`） | — | `1 / 39 / 24` |
| `B3` (`n=6`, 同框 `greedy`) | `333.7 / 403.0 / 441.6` | `255.7 / 271.4 / 476.7` | `0.0319 / 0.0338 / 0.0594` | `3.3 / 11.5 / 17.5`（max `91.0`） | **`3.5 / 12.0 / 12.9`**（max `14.2`） | `2 / 33 / 21` |
| `B4` (`n=10`, 同框 `beam`) | `317.2 / 367.3 / 432.8` | `302.7 / 322.9 / 363.8` | `0.0377 / 0.0403 / 0.0454` | `3.9 / 13.6 / 19.1`（max `21.3`） | **`4.0 / 14.1 / 15.4`**（max `23.2`） | `1 / 39 / 24` |

- `sherpa-chunk-100ms` 全部 runs 的 `p50` 皆為 `0.0–0.1 ms`（【推論／估算】：Zipformer encoder 依模型視窗累積多幀特徵後才觸發一次主要圖計算，多數 100 ms `AcceptWaveform` + `Decode` 僅更新特徵緩存，僅跨塊邊界執行主要計算並反映於 `p95 = 11.3–16.3 ms`）。
- 並發壓力測試在 detached task 採連續無停頓循環餵入，比真實麥克風每 100 ms 抵達一塊更加密集（【推論／估算】：屬高密集 CPU 壓測情境）。

### 5.2 同組 20 題・同初始 Cache 狀態・`20/20` 全重疊下之 `Qwen3-0.6B-MLX-4bit` 決策延遲【實測】

#### (a) 本機擴充實測摘要（`benchCases = cases[50..<70]`, 逐次配對 `concurrent − standalone`）

| 階段／配對指標 (`min / median / max`, ms) | `B3` (`greedy_search`, `n = 6`, `CONCURRENT_OVERLAP 20/20` × 6) | `B4` (`modified_beam_search`, `n = 10`, `CONCURRENT_OVERLAP 20/20` × 10) |
|---|---|---|
| `clef-standalone-persistent` (`p50` \| `p95` \| `max`) | `67.8 / 69.6 / 71.0` \| `80.0 / 82.7 / 84.2` \| `82.1 / 84.0 / 88.7` | `67.4 / 69.2 / 72.1` \| `80.8 / 81.7 / 84.9` \| `82.1 / 83.8 / 87.1` |
| `clef-coresident-sherpa` (`p50` \| `p95` \| `max`) | `68.4 / 69.7 / 72.9` \| `80.7 / 82.1 / 85.0` \| `82.3 / 85.0 / 87.0` | `67.3 / 68.0 / 71.5` \| `80.2 / 80.9 / 84.2` \| `81.8 / 83.7 / 86.6` |
| `clef-concurrent-sherpa` (`p50` \| `p95` \| `max`) | `68.1 / 70.7 / 73.5` \| `81.6 / 83.3 / 86.0` \| `83.4 / 84.6 / 87.3` | `67.4 / 68.7 / 71.1` \| `79.9 / 82.5 / 86.9` \| `81.2 / 84.0 / 91.4` |
| **同進程逐次配對差值 (`Δp50` \| `Δp95` \| `Δmax`)** | **`−1.2 / +1.7 / +2.5`** \| **`−0.5 / +0.6 / +2.4`** \| **`−3.3 / +1.0 / +2.1`** | **`−2.1 / −0.5 / +2.4`** \| **`−2.1 / +0.2 / +5.1`** \| **`−2.1 / −0.4 / +9.0`** |
| **並發串流覆蓋 (`chunks` \| `stream_span` \| `clef_span`)** | `410–413` \| `1,385.3–1,468.1 ms` \| `1,379.8–1,459.8 ms` | `341–354` \| `1,373.8–1,442.6 ms` \| `1,363.6–1,437.4 ms` |

#### (b) Fable Round-2 & Round-3 獨立重跑結果（驗證 `B4` 間歇性退化）【實測】

| Fable 輪次／組態（同 `3f1f519` / `23c81f9`） | 跑前 1-min load (`idle`) | `standalone p50 / p95` (ms) | `concurrent p50 / p95` (ms) | **配對差值 `Δp50 / Δp95`** (ms) | `clef_span_ms` |
|---|---|---|---|---|---|
| Round-2 `B4` r1（Fable binary） | 16.75 | 69.6 / 83.0 | 74.1 / **140.5** | +4.5 / **+57.5** | 1,681.9 |
| Round-2 `B4` r2（Fable binary） | 14.40 | 70.0 / 83.3 | **83.0** / 96.2 | **+13.0** / +12.9 | 1,627.4 |
| Round-2 `B4` r3（Fable binary） | 11.75 | 69.0 / 82.1 | 75.2 / 93.5 | +6.2 / +11.4 | 1,550.4 |
| Round-2 `B4` r4（Fable binary） | **7.12 (`72.2%`)** | 69.0 / 83.2 | **83.4** / 93.0 | **+14.4** / +9.8 | 1,623.4 |
| Round-2 `B4` r5（Fable binary） | 7.29 (`71.9%`) | 70.1 / 83.3 | 69.4 / 82.2 | −0.7 / −1.1 | 1,406.2 |
| Round-2 `B3` 交錯 (`n=4`) | 同批次背景 | — | 最高 `p95 = 89.1` | 3/4 持平 (`Δp95 = −0.6, +1.2, −0.2 ms`)；1/4 `+6.4 ms` | — |
| Round-3 `B4` 交錯（作者 binary `n=4`） | 9.0–11.3 | — | — | 3/4 持平；1/4 退化 **`+5.2 / +14.2 ms`** | 退化次 `1,548.1` |
| Round-3 `B4` 交錯（Round-2 binary `n=4`） | 9.0–11.3 | — | — | 4/4 未明顯退化（`Δp95 −3.0 ~ +3.3 ms`） | 最大 `1,454.4` |

- **綜合判讀**：綜合本機 16 次與 Fable Round-2/3 共 17 次同框量測，`B3`（`greedy_search`）並發延遲穩定近持平（`Δp95` 全距 `−0.6 ~ +6.4 ms`，`concurrent p95` 最高 `89.1 ms`）；`B4`（`modified_beam_search`）則呈現**間歇性並發延遲退化**（Fable Round-2 `4/5` 次見 `Δp50 +4.5~+14.4 ms / Δp95 +9.8~+57.5 ms`，Fable Round-3 作者 binary 亦有 `1/4` 次見 `Δp50 +5.2 / Δp95 +14.2 ms`；本機 `r1`/`r6`/`r9` 分別見 `Δp95 +3.0`、`+2.0`、`+5.1 ms` 及 `Δmax +6.9/+9.0 ms`）。無論是否退化，全部實測均低於終極決策延遲門檻（`p50 ≤ 150 / p95 ≤ 300 ms`）。

---

## 6. 與現有 `Breeze-ASR-25`（GGML）基線綜合比較（`1 GiB = 1,024 MiB`）

| 方案（皆與 `Lexicon + Qwen3-0.6B-MLX-4bit kvStep=64` 同框） | 串流架構 | 同框穩態 `phys_footprint` (`MiB` / `MB`) | `/usr/bin/time -l` 峰值 (`MiB` / `MB`) | 較 `Breeze q5_0` 穩態節省 | 較 `Breeze q4_0` 穩態節省 | 聲學端推論耗時備註 |
|---|---|---|---|---|---|---|
| `Breeze q5_0`（`vcore-exp0-report`, 已淘汰）【實測】 | 非串流 30 s (`whisper.cpp` Metal) | 2,415.5 MiB (2,532.8 MB) | 2,440.3 MiB (2,558.8 MB) | 基線 | +204.5 MiB | `3.0 s 440 Hz 正弦波` 耗 `2,083.5 ms` |
| `Breeze q4_0`（`vcore-exp0-report`, 已淘汰）【實測】 | 非串流 30 s (`whisper.cpp` Metal) | 2,211.0 MiB (2,318.4 MB) | 2,243.1 MiB (2,352.0 MB) | -204.5 MiB (-8.5%) | 基線 | `3.0 s 440 Hz 正弦波` 耗 `1,788.3 ms` |
| **`Zipformer int8` + `greedy` (`B3` 中位, `n=6`)**【實測】 | **真串流** (`sherpa-onnx` CPU) | **843.8 MiB** (`884.8 MB`) | **917.3 MiB** (`961.8 MB`) | **-1,571.7 MiB (`-1.53 GiB`, `-65.1%`)** | **-1,367.2 MiB (`-1.34 GiB`, `-61.8%`)** | `7.22+0.8 s 合成人聲 WAV` 中位 `271.4 ms`（`RTF 0.0338`） |
| **`Zipformer int8` + `beam` (`B4` 中位, `n=10`)**【實測】 | **真串流** (`sherpa-onnx` CPU) | **838.3 MiB** (`879.0 MB`) | **912.3 MiB** (`956.6 MB`) | **-1,577.2 MiB (`-1.54 GiB`, `-65.3%`)** | **-1,372.7 MiB (`-1.34 GiB`, `-62.1%`)** | `7.22+0.8 s 合成人聲 WAV` 中位 `322.9 ms`（`RTF 0.0403`） |

- 上表兩組模型之音訊素材與模型形態不同（`Breeze` 為 3.0 s 正弦波非串流推論、`Zipformer` 為 7.22 s 合成國語人聲真串流分塊），速度數字不可視為同語料同任務對標，僅反映架構量級差異。

---

## 7. Decision Needed（需 Owner 拍板後才進入實驗 1 或改測更小前端）

綜合本機 `25` 次實測與 Fable 三輪獨立重跑（合計 `50` 次量測記錄），**所有實測口徑均確定超出原訂 `≤ 350 MB`（`333.8 MiB`）**（純聲學增量全距 `366.5–418.2 MB` / `349.5–398.8 MiB`；並發後總增量全距 `373.2–429.0 MB` / `355.9–409.1 MiB`）。請 Owner 就以下兩條互斥路徑拍板：

- **選項 A（建議：於 Q1-B 實驗期明確定義並調整聲學預算上限，留足合理餘裕並揭露邊際，核准撰寫實驗 1 Spec）**：
  - 採下列 **雙指標、十進位（MB）為主＋二進位（MiB 嚴格不超該 MB）對照** 之實驗期核准上限：
    1. **純聲學穩態增量**（`r5 − baseline`，5 輪靜態聲學執行）**：`≤ 430 MB` 十進位（嚴格 `≤ 410 MiB` ≈ `410.08 MiB`）**（所有實測全距 `366.5–418.2 MB` / `349.5–398.8 MiB`，距上限餘裕 `11.8 MB`）；
    2. **並發後總同框增量**（`post-concurrent − post-clef-only`，含 20 次全重疊並發決策）**：`≤ 450 MB` 十進位（嚴格 `≤ 429 MiB` ≈ `429.15 MiB`）**（所有同框實測全距 `373.2–429.0 MB` / `355.9–409.1 MiB`，距上限餘裕 `21.0 MB`）；
    3. **同框整程序峰值**（`/usr/bin/time -l peak memory footprint`）**：`≤ 1,050 MB` 十進位（嚴格 `≤ 1,001 MiB`，因 `1,050 MB ≈ 1,001.36 MiB`）**（本機實測全距 `946.5–981.1 MB` / `902.7–935.6 MiB`，Fable Round-2 最大 `966.3 MB`；設 `1,050 MB` 可保留 **`68.9 MB`** 餘裕——若設於 `1,000 MB` 僅餘 `18.9 MB`，小於 `B4` 自身 `32.0 MB` 實測擺幅）。
  - 理由：實測證明此 Apache-2.0 真串流組態較 Breeze 穩態大降 `1.34–1.54 GiB`、Metal GPU 記憶體無顯著新增（`+0~7 MiB`）；並發下 `B3`（`greedy`）決策延遲近持平（本機 `p95 ≤ 86.0 ms`、Fable Round-2 最高 `89.1 ms`），`B4`（`beam`）雖存在原因未明之間歇性並發退化（單次最差 `p50 83.4 ms` / `p95 140.5 ms` / `max 159.9 ms`），仍低於終極門檻 `≤ 150/300 ms`。值得先用此系統架構於實驗 1（≥ 300 句）比較 `greedy` vs `beam` 搭配 `Qwen3` 之台灣中英夾雜精度能否達標（`MER ≤ 4%`）與是否需調查 `B4` 退化根因，再於產品化階段透過 Q7 蒸餾壓回整機 `≤ 500 MB`。

- **選項 B（嚴格執行 `≤ 350 MB` 淘汰線，不進實驗 1，授權尋找並下載更小體積前端候選）**：
  - 正式淘汰 `sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20 (int8)`（因其最小實測亦超標約 `+16.5–79.0 MB`）。
  - 下載更輕量候選前須注意結構約束（**【推論／估算】**）：`vcore-exp0-report` 之 **#2 SenseVoice (`239.2 MB` 權重)** 與 **#3 Streaming Paraformer (`237.3 MB` 權重)** 磁碟體積反較本次 Zipformer (`198.5 MB`) 多 `39–41 MB`，推論 ONNX Runtime 展開後幾乎確定落於 `~400–450+ MB` 而同樣超標；若堅持嚴格 `≤ 350 MB`，須重新檢索權重顯著小於 `~150 MB` 之串流雙語模型，或評估 `whisper.cpp ggml-base-q5_0.bin (~55 MB)`（非串流且準度風險高）。

---

## 8. 程式、限制與閘門檢查紀錄

- 修改檔案：僅 `Sources/taipo-bench/SherpaBridge.swift`、`Sources/taipo-bench/main.swift` 與本報告（`1fe312b` 之後零程式碼更動；未觸碰主 IME App、`Package.swift`、`pm/taipo`、`Spec 012` W5 或音檔儲存註解）。
- 已知 `taipo-bench` 非產品執行限制：若 `SherpaOnnxCreateOnlineStream` 異常回傳 `nil`，`streamChunks` 回空陣列且 detached 迴圈會持續依 `!stopFlag.get()` 重試而主執行緒等待 `readyGate.wait()`（僅影響 bench，已記錄於此）。
- 閘門檢查（commit `1fe312b` 程式碼 + 最終本報告提交）：`xcodebuild -configuration Release`、`abi_check_all` 11 structs `diff` 為 0、`swift test`（177 tests 含 `Spec 019 G19`）、`swift run taipo-dev check-traceability`（162 IDs ok）、`swift run taipo-dev render-test-plan --check` 全數通過。

---

## 9. Stage 5 獨立驗證紀錄（Independent Verifier: `Claude Fable 5.2`）

本報告已依 `/ai-sdd-workflow` 與 `docs/process/workflow.md` 完成三輪獨立 Stage 5 審查（隔離 worktree、唯讀不修改 repo）：

| 輪次 | 驗證對象 Commit | Verifier 判決 | 重點結論與修訂摘要 | Verifier Thread Link |
|---|---|---|---|---|
| **Round-1** | `be3248ef61a4fa699d3166c5f5df23e3eaea24b5` | **PASS**（2 major / 10 minor） | 確認數據可重現與 gates 全綠；要求補足 `n=3` 重複量測、調整選項 A 上限餘裕、統一 3 階段測資＋`resetPrefixCache` 並達成 `20/20` 並發全重疊、修補 `_pad: Int32` 與 `dlclose` 清理。 | `[Stage 5 verify Exp 0-B Zipformer report (be3248e)](t3-thread://v2/1bfd12f7-277d-436e-b93b-f657731a731b/thread:delegated-task:command%3Amcp%3A38ac853f-9198-400c-a074-4a6b52f7fb9f%3Adelegate-task%3A12dff15f-b6e3-4ed1-940f-b8eec93c95e8)` |
| **Round-2** | `3f1f5192da81ab8a4806a5fefe5a7b9720d569f9` | **FAIL**（1 major / 9 minor） | 確認 `1fe312b` 全部程式碼、11-struct C ABI `diff == 0`、`20/20` 方法、全部 gates 與選項 A 記憶體上限皆成立；阻擋項為 Fable 重跑 `B4` 5 次中 4 次出現間歇並發延遲退化，要求移除「並發無退化」過度宣稱。 | `[Round-2 Stage 5 verify Exp 0-B (3f1f519)](t3-thread://v2/1bfd12f7-277d-436e-b93b-f657731a731b/thread:delegated-task:command%3Amcp%3A38ac853f-9198-400c-a074-4a6b52f7fb9f%3Adelegate-task%3Ace428881-9dc4-4da6-8a27-87ded1c068b0)` |
| **Round-3** | `23c81f9ebdbb00914ae149972c96c5e16ab503d2` | **PASS**（0 critical / 0 major / 11 minor） | 確認 `B4` 阻擋項與 Round-2 9 項 minor 全部修復、25 份本機 log ＋ Round-2 log 與報告一致、追加 8 次 `B4` 交錯重跑驗證退化亦見於作者 binary、全部 gates 通過；第 4 節 11 項非阻擋 minor 已全數吸收修訂於本最終版本。 | `[Round-3 Stage 5 verify Exp 0-B (23c81f9)](t3-thread://v2/1bfd12f7-277d-436e-b93b-f657731a731b/thread:delegated-task:command%3Amcp%3A38ac853f-9198-400c-a074-4a6b52f7fb9f%3Adelegate-task%3Aeda6a1f7-54a4-40c3-920f-4bf669b45f06)` |
