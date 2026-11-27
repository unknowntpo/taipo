# Exp 3-B：SenseVoice-Small int8 逐格 CTC 機率可行性（2026-11-23）

## 結論

- SenseVoice-Small int8 可以取得逐格（per-frame）CTC logits。所以「解碼時用使用者詞加權（contextual biasing）」的前提成立。
- sherpa-onnx v2.0.3 C API 不提供 logits。要取得 logits，必須繞過 sherpa-onnx，直接用 ONNX Runtime 執行模型。
- 對照組 Exp 3（`vcore-exp3-breeze-prompt-report-2026-11-23.md`）：在 Breeze 上把詞彙塞進 `initial_prompt` 沒有可偵測的改善。

## 量測環境

- 機器：MacBookPro18,3（M1 Pro）。
- 時間：2026-11-23 約 18:45–19:00（Asia/Taipei）。load average 23–42：同時有 Exp 3 的 Breeze 量測在跑，所以延遲數字偏悲觀。
- repo commit：`6ad1e0d`（本實驗沒有修改 repo 程式碼）。
- 工具：`uv` 隔離環境，Python `onnx`、`onnxruntime` 1.32.0、PyPI `sherpa-onnx` 2.0.3（內建 onnxruntime 1.28.2）。
- 模型：`~/Library/Application Support/Taipo/models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09/model.int8.onnx`。
- 語料：Tier 1 公開語料 `common_voice_zh_tw`、`ascend_mixed`。本報告不含任何句子或轉錄文字。
- 腳本在 session scratchpad，沒有 commit：`sv_logits.py`（管線與比對）、`inspect.py`（metadata）、`sweep.py`（200 句比對）、`probe.py`（C API 加權路徑探測）。

## 1. C API（實測）

- `SherpaOnnxOfflineRecognizerResult` 只提供已輸出 token 的 `ys_log_probs`，沒有逐格分布，也沒有 fbank 特徵。
- 對 SenseVoice 開啟現成的加權設定會讓整個程序以 exit 255 結束，不會回傳錯誤：
  - `decoding_method="modified_beam_search"`：印出 "Only greedy_search is supported"。
  - `CreateOfflineStreamWithHotwords`：印出 "Only transducer models support contextual biasing"。
- 在 IME 內，這兩種設定會讓輸入法程序當掉。Spec 030 目前使用 greedy，不受影響。

## 2. 模型 I/O（實測）

- 輸入：`x [N, T, 560]`（80 維 fbank × LFR 7 格）、`x_length`、`language`、`text_norm`（後三者為 int32）。
- 輸出：`logits [N, T+4, 25055]`。前 4 格是語言、情緒、事件、ITN（inverse text normalization）標籤。logits 未正規化，每格 logsumexp 最大約 45，beam search 前要先做 log-softmax。
- metadata：`lfr_window_size=7`、`lfr_window_shift=6`、`normalize_samples=0`、附 `neg_mean`／`inv_stddev`；`lang_zh=3`、`lang_en=4`；`with_itn=14`、`without_itn=15`。

## 3. 與 sherpa-onnx 的一致性（實測）

- 自建管線：WAV → fbank → LFR → CMVN → ONNX Runtime → CTC greedy → `tokens.txt`。
- 10 句（兩個資料集各 5 句）：token 序列一致 10/10，字元差異 0。擴大到 200 句：一致 200/200。
- 前提：LFR 補幀必須照 sherpa-onnx v2.0.3 `lfr.cc` 的做法，也就是左側補 3 格第 0 格，右側用最後一格補滿，輸出 ceil(T/6) 格。沒有補幀時，30 句中只有 25 句一致。
- sherpa-onnx 的既有缺陷：它固定丟掉「前 4 個輸出 token」，而不是「前 4 格」。10 句中有 1 句的第 4 格是 blank，第一個正文 token 因此被丟掉。自寫解碼器應從第 4 格開始解碼。

## 4. 耗時（實測，高負載）

- 4 執行緒；每句 3 輪，另丟 1 輪暖機；共 30 次。
- ONNX Runtime 推論中位數 49.8 ms（範圍 32–78 ms）。sherpa-onnx 解碼中位數 52.0 ms，不含 fbank。自建全管線含 fbank 為 53.2 ms。
- logits 大小：27–89 格 × 25,055 token。200 句中最長 191 格，約 19 MB float32。

## 5. 成本評估（推論）

- CTC prefix beam search 加使用者詞字典樹加分：每格取 top-k（約 16）再加字典樹延續 token，beam 寬 4–8。191 格約 2.5 萬次展開，Swift 實作估計每句 5 ms 以內。
- 英文使用者詞要用 `tokens.txt` 斷成 token。手上沒有 SentencePiece 模型，只能用最長匹配近似。
- 在 Swift／IME 內直接執行 ONNX Runtime：約 400–600 行，含 Accelerate 版 fbank、LFR、CMVN、解碼與一致性測試。
- runtime 內的 `libonnxruntime.dylib`（1.28.2）可共用，但 `include/` 沒有 ORT 標頭檔。需要另取 1.28.2 版 `onnxruntime_c_api.h`；ABI 相容性未驗證。

## 6. 下一份 spec 的候選

1. **SenseVoice CTC 使用者詞加權**：自建前處理與解碼，在 logits 上做 prefix beam search 加字典樹加分。先在 Tier 1 用「該句英文詞＋干擾詞」的洩漏上界測試，有改善才接使用者字典。
2. **風險**：前端必須逐位元對齊 sherpa-onnx；加權可能造成誤觸（false boost），要量 CER 退步與誤觸率。
3. **不建議**：Breeze `initial_prompt`（見 Exp 3 報告）。
