# Exp 3：Breeze-ASR-25 加 `initial_prompt` 的中英夾雜可行性實驗（2026-11-23）

## 結論

- **不建議把「詞彙塞進 `initial_prompt`」（本實驗唯一測試的逗號分隔詞表格式）列為下一份 spec 的候選方案。** 在 n=50 上沒有可偵測的改善。
- 即使在洩漏上界 C2（每句 prompt 含該句參考文本的全部英文詞），`ascend_mixed` 前 50 句的 `MER_s2twp_filler` 仍從 `20.87%` 變為 `21.36%`（`ΔMER −0.49 pp`，成對 bootstrap 95% CI `[−2.14, +1.13] pp`，`P(better) = 0.247`）。
- C2 只把參考英文詞在輸出中的出現數從 `72/95` 提高到 `76/95`，但同時增加漏字與插入，總 MER 沒有改善。
- n=50 的 CI 上界為 `+1.13 pp`，所以約 1 pp 以內的收益無法排除；但收益天花板本來就小：C0 在 50 句中 `en_term_oov_or_split` 只有 `24` 個錯誤，`omission_or_truncation` 有 `84` 個，而詞彙 prompt 只針對前者。
- C2 在 50 句上沒有可觀改善，依實驗設計第 4 步**不擴到 350 句**。
- prompt 確實到達 decoder：C2 改變 `23/50` 句輸出，而 C0 兩次重跑互相之間與對凍結結果皆為 `0/50` 改變。

## 1. whisper.cpp prompt 行為（原始碼閱讀，推論）

來源：`ggml-org/whisper.cpp` tag `b5454`（commit `d1be6fde11ac6e0407606b4e42fe72d34add8037`），以 `git clone --depth 1` 取得原始碼，只讀不建置。其 `include/whisper.h` 與本 repo 使用的 XCFramework（`Package.swift` binaryTarget `whisper`，release `b5454`）內 `whisper.h` 逐行相同（`diff` 無輸出）。

- **`no_context = true` 時 prompt 仍生效。** `src/whisper.cpp:7095-7098` 先清空 `prompt_past0`／`prompt_past1`；之後 `src/whisper.cpp:7105-7118` 才把 `initial_prompt` tokenize 成 `prompt_tokens`，`src/whisper.cpp:7132-7137` 再推入 `prompt_past1`（`carry_initial_prompt = false` 時）。所以 `no_context` 只丟棄前一次呼叫的文字，不丟棄本次 prompt。
- **token 上限。** `src/whisper.cpp:7101`：`max_prompt_ctx = min(n_max_text_ctx, n_text_ctx/2)`。Breeze-ASR-25 的 `n_text_ctx = 448`（harness 以 `whisper_model_n_text_ctx` 實測），預設 `n_max_text_ctx = 16384`（`src/whisper.cpp:6094`），所以 `max_prompt_ctx = 224`。`src/whisper.cpp:7291` 先放一個 `<|startofprev|>`，`src/whisper.cpp:7301-7302` 再取 `prompt_past1` **最後** `224 − 1 = 223` 個 token。
- **超過上限的行為。** 非 carry 模式下，超出的部分從**前端**被靜默丟棄，沒有警告；只有 `carry_initial_prompt = true` 的分支（`src/whisper.cpp:7121-7130`）會印出 `initial prompt is too long` 警告。
- **`n_max_text_ctx` 的影響。** 它只是 `max_prompt_ctx` 的另一個上限；`n_max_text_ctx = 0` 時 `src/whisper.cpp:7285` 的條件不成立，prompt 完全不使用。
- **溫度 fallback 會丟掉 prompt。** `src/whisper.cpp:151` 定義 `WHISPER_HISTORY_CONDITIONING_TEMP_CUTOFF = 0.5`；`src/whisper.cpp:7285` 只在 `t_cur < 0.5` 時放 prompt。預設 `temperature_inc = 0.2`（`src/whisper.cpp:6136`），所以 fallback 到 `t ≥ 0.5` 的句子會在沒有 prompt 的情況下重解。whisper.cpp API 不回報實際使用的溫度，本實驗無法計數這類句子。
- **prompt 不佔輸出預算。** 解碼迴圈上限固定為 `n_text_ctx/2 − 4 = 220` 個輸出 token（`src/whisper.cpp:7379`），與 prompt 長度無關；`omission_or_truncation` 增加不是因為 prompt 擠掉輸出空間。
- **短尾段清除 prompt。** `src/whisper.cpp:7221-7225` 只在第二個以後的 30 s 視窗生效；本語料每句皆短於 30 s，不受影響。

## 2. 方法

- **Harness**：新增評測專用 target，不改 `Sources/TaipoVoice/` 與 `Sources/taipo-asr/` 任何既有檔案（`git diff 6ad1e0d -- Sources/TaipoVoice Sources/taipo-asr` 為空）。
  - `Sources/TaipoPromptEval/PromptBuilder.swift`：prompt 組裝、英文詞萃取、token 上限截斷、干擾詞池、per-sentence 穩定 seed（FNV-1a 64 ⊕ `2026`，SplitMix64）。
  - `Sources/taipo-asr-prompt/main.swift`：直接呼叫 whisper.cpp，context 與 decode 參數逐項複製 `WhisperRecognizer.swift`（`use_gpu`、`flash_attn`、greedy、`n_threads = 4`、`no_context`、`no_timestamps`、`language = zh`），唯一差異是 `params.initial_prompt`。prompt 字串以巢狀 `withCString` 保持存活；每句以 `whisper_token_count` 驗證 `≤ 223`，超過即中止。
  - `Tests/TaipoPromptEvalTests/PromptBuilderTests.swift`：10 個單元測試（上限計算、截斷、gold 保留、干擾詞數上限、排除、seed 決定性），只用合成詞。
  - `Package.swift`：只新增 3 個 target 與 1 個 product（加法修改）。
- **Prompt 格式（唯一測試的格式）**：`" " + words.joined(", ")`，例如 `" w1, w2, w3"`。C2／C3 的詞序以 per-sentence RNG 打亂。**只測了這一種格式**；自然句式（例如「以下對話會提到 …」）未測。
- **條件**（`ascend_mixed` 前 50 句，依 `sentences.tsv` 行序，與 Exp 1 `--limit 50` 相同子集）：
  - C0：無 prompt。
  - C1：`generic_tech_hotwords.txt` 的 50 個通用詞（去掉 `:score`，檔案順序），`191` token。
  - C2（**洩漏上界**）：該句參考文本的全部英文詞（gold）＋ 10 個干擾詞，干擾詞從其他 349 句的英文詞池隨機抽（排除 gold），seed `2026`。平均 `23.6` token、最大 `35`。
  - C3（**洩漏上界，大字典**）：同 C2，但干擾詞加到 token 上限。平均 `222.5` token、最大 `223`，平均 `105.8` 個干擾詞。
  - 50 句共有 `95` 個 gold 英文詞，C2／C3 皆 `95/95` 保留。
- **計分**：既有 `taipo-asr score --tier public_tier1 --limit 50 --compare <C0>:<Cx>`（`MER_s2twp_filler`、10,000 次成對 bootstrap、seed `2026`、錯誤類型分類）。延遲、輸出改變句數、gold 英文詞出現數、干擾詞吐出數以 `uv run` 的離線腳本只輸出聚合數字。
- **資料位置**：衍生 prompt 清單、JSONL、log 全部在 git 工作樹外的 session scratchpad（`$SCRATCH/breeze-prompt/`），語料以 symlink 指向 `~/Library/Application Support/Taipo/asr-eval-public/ascend_mixed/`，凍結 `results/taipo-asr.jsonl` 以複本計分，原檔未被寫入。

## 3. 對照組重現（實測）

| 項目 | 凍結 `taipo-asr.jsonl`（Exp 1，`1d25feb` 產出） | C0 第 1 輪 | C0 第 2 輪 |
| --- | --- | --- | --- |
| 與凍結結果文字完全相同句數 | — | `50/50` | `50/50` |
| `MER_s2twp_filler`（n=50） | `20.87%` | `20.87%` | `20.87%` |
| raw MER（n=50） | `21.84%` | `21.84%` | `21.84%` |
| 錯誤類型（simplified / homophone / en_oov / omission / insertion） | `6 / 14 / 24 / 84 / 7` | 同左 | 同左 |

- 凍結檔在 n=350 重新計分為 `15.63%`、`en_oov 171`、`omission 417`，與 Exp 1 報告一致。
- 雜訊底線：C0 重跑之間輸出改變 `0/50` 句，所以 C2 的 `23/50` 改變來自 prompt。

## 4. 結果（`ascend_mixed`，n = 50，實測，各 1 輪）

`ΔMER = MER_C0 − MER_Cx`，負值代表比 C0 差。對照組為 C0 第 1 輪。

| 條件 | `MER_s2twp_filler` | 95% CI | `ΔMER` | `ΔMER` 95% CI | `P(better)` | 改善 / 持平 / 退步句數 | 輸出改變句數 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| C0 | `20.87%` | `[16.83%, 25.35%]` | — | — | — | — | `0`（雜訊底線） |
| C1 通用 50 詞 | `22.01%` | `[18.13%, 26.26%]` | `−1.13 pp` | `[−2.55, 0.00]` | `0.021` | `1 / 45 / 4` | `15` |
| C2 洩漏上界 | `21.36%` | `[17.36%, 25.90%]` | `−0.49 pp` | `[−2.14, +1.13]` | `0.247` | `6 / 37 / 7` | `23` |
| C3 洩漏上界＋滿上限 | `21.52%` | `[17.45%, 26.10%]` | `−0.65 pp` | `[−2.05, +0.64]` | `0.141` | `4 / 41 / 5` | `16` |

### 4.1 錯誤類型與 hallucination

| 條件 | simplified_residual | zh_homophone | en_term_oov_or_split | omission_or_truncation | insertion_or_filler_miss | gold 英文詞出現於輸出 | 干擾詞被吐進輸出（句 / 詞） |
| --- | --- | --- | --- | --- | --- | --- | --- |
| C0 | `6` | `14` | `24` | `84` | `7` | `72/95` | —（C3 詞表下 C0 自然出現 `1` 句） |
| C1 | `6` | `16` | `24` | `90` | `6` | `72/95` | `0 / 0` |
| C2 | `6` | `14` | `23` | `86` | `9` | `76/95` | `1 / 1` |
| C3 | `6` | `15` | `20` | `90` | `8` | `74/95` | `1 / 1`（C0 同詞表 `1` 句） |

- `en_term_oov_or_split` 最多只減少 `4`（C3），但 `omission_or_truncation` 增加 `2–6`，抵銷收益。
- 干擾詞直接被吐進輸出的情況很少（C2、C3 各 `1` 句），主要風險不是複製 prompt，而是 prompt 改變解碼後漏字變多。
- 「gold 英文詞出現於輸出」以小寫、英文字母邊界比對，是本報告自訂的輔助指標，不是 Spec 029 分類。

### 4.2 每句延遲（`ContinuousClock`，`whisper_full` 呼叫時間，秒）

| 條件 | mean | p50 | p95 | Δmean vs C0 | Δp50 vs C0 |
| --- | --- | --- | --- | --- | --- |
| C0 | `1.228` | `1.233` | `1.349` | — | — |
| C1 | `1.415` | `1.410` | `1.537` | `+0.188` | `+0.178` |
| C2 | `1.411` | `1.275` | `1.431` | `+0.184` | `+0.034` |
| C3 | `1.437` | `1.436` | `1.554` | `+0.209` | `+0.201` |

- 約 `190–220` token 的 prompt（C1、C3）讓每句 p50 多約 `0.18–0.20 s`（約 `+15%`）。推論：原因是 decoder 每次解碼都要先處理 prompt token。
- C2 的 p50 只多 `0.034 s`，但 mean 多 `0.184 s`：50 句中只有 `1` 句延遲增加超過 `0.5 s`（`+6.81 s`，輸出也改變），扣除該句後 C2 平均約多 `0.05 s`（推論值，由總和換算）。推論：該句可能觸發溫度 fallback 重解，而 fallback 到 `t ≥ 0.5` 時 prompt 不再使用，所以 C2 並非每句都是乾淨的上界。C1、C3 各也只有 `1` 句增加超過 `0.5 s`（最大 `+0.72 s`、`+0.67 s`）。

## 5. 是否擴到 350 句

**否。** 實驗設計規定只有 C2 在 50 句上有可觀改善才擴充。C2 的 `ΔMER` 為 `−0.49 pp`，CI 跨 0 且點估計為負，n=50 上沒有可偵測的改善。推論：真實使用者字典不保證含該句的詞，預期效果不會優於洩漏上界。

## 6. 限制

- 只測了一種 prompt 格式（逗號分隔詞表）；自然語句式 prompt 可能有不同結果。本報告的結論只適用於詞表格式。
- 只有 n=50、各條件 1 輪；whisper.cpp greedy 在本機為決定性（C0 兩輪 `50/50` 相同），所以 1 輪足以代表該設定。
- 無法得知哪些句子因溫度 fallback（`t ≥ 0.5`）而沒有使用 prompt。
- 機器負載高：量測期間 load average 從 `57.98` 降到 `3.85`（見第 7 節）。C0 兩輪延遲與凍結值相差 `< 0.01 s`，負載對 Metal 解碼延遲影響不明顯，但延遲數字仍應視為單機參考值。

## 7. 環境與出處

- **工具**：`taipo-asr-prompt`（轉錄）、`taipo-asr score`（計分），皆 `swift build -c release`。
- **Harness commit**：`97e3e8a5176b46f0361f62f88a79319fee42ff15`（量測前提交）；summary JSON 標 `git_dirty = true`，原因是 owner 尚未決定的未追蹤檔 `docs/research/vcore-fable-sherpa-onnx-independent-review.md`，與 harness 無關。
- **模型**：`ggml-breeze-asr-25-q5_0.bin`（`VoiceSettings.modelURL`，Taipo 預設），未下載新模型。
- **機器**：`MacBookPro18,3`（Apple M1 Pro），macOS `26.3`。
- **時間與 load average（`uptime`，1 / 5 / 15 分鐘）**，2026-11-23 CST：
  - C0 第 1 輪 18:56:16–18:57:20：開始 `57.98 / 85.85 / 71.56`，結束 `23.04 / 70.08 / 66.68`。
  - C0 第 2 輪 18:57:20–18:58:22：結束 `11.33 / 58.23 / 62.48`。
  - C1 18:58:38–18:59:50：開始 `10.22 / 55.70 / 61.50`，結束 `6.50 / 44.48 / 56.75`。
  - C2 18:59:50–19:01:01：結束 `7.59 / 36.58 / 52.77`。
  - C3 19:01:01–19:02:14：結束 `3.85 / 29.41 / 48.79`。
- **`swift test`**：212 個測試中 211 個通過，新增 10 個全過。唯一失敗是 `G19: the gate passes this repository's own generated public tree`（`--source worktree`），leak gate 的 26 筆 `home-path` 全部在未追蹤的 `docs/research/vcore-fable-sherpa-onnx-independent-review.md`。對已提交樹（含本報告）執行 `scripts/public-sync.sh --dry-run --source HEAD` 得 `gate: ok`、`0 findings`。
- **揭露**：搜尋 whisper.cpp 原始碼時曾執行一次 `find / -name whisper.cpp`，約 120 s 後停止；輸出只有 `.build/artifacts` 內的 `whisper.h` 路徑，未讀取任何檔案內容。

## 8. 重跑指令

```sh
swift build -c release --product taipo-asr-prompt && swift build -c release --product taipo-asr
# SET 為工作樹外的 scratch 目錄：symlink ascend_mixed 的 *.wav 與 sentences.tsv，並把凍結 results/taipo-asr.jsonl 複製成 results/frozen-breeze-q5_0.jsonl
.build/release/taipo-asr-prompt --set-dir "$SET" --condition c0 --engine-name breeze-q5_0-c0-50a --limit 50
.build/release/taipo-asr-prompt --set-dir "$SET" --condition c1 --engine-name breeze-q5_0-c1-50 --limit 50 \
  --hotwords "$HOME/Library/Application Support/Taipo/asr-eval-public/generic_tech_hotwords.txt"
.build/release/taipo-asr-prompt --set-dir "$SET" --condition c2 --engine-name breeze-q5_0-c2-50 --limit 50
.build/release/taipo-asr-prompt --set-dir "$SET" --condition c3 --engine-name breeze-q5_0-c3-50 --limit 50
.build/release/taipo-asr score --dir "$SET" --tier public_tier1 --limit 50 \
  --compare breeze-q5_0-c0-50a:breeze-q5_0-c2-50 --summary-out "$SET/../summaries/c2-50.json"
```
