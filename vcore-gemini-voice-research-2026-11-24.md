# Google Gemini／Gboard 語音輸入為什麼又快又準：網路研究與 Taipo 可借用的做法（2026-11-24，研究）

## 結論（5 行）

1. Gboard 的 Rambler 由 Gemini 3.5 Transcribe 驅動，Gemini macOS 聽寫也用它（Google 一手）。Rambler 的音訊送到 Google 伺服器處理（Google 一手）。Android／iOS Gemini App 麥克風用哪個模型、在哪裡跑，Google 沒有寫明；推論同為雲端的 Gemini 3.5 Transcribe。
2. 速度來自串流：先送「暫定結果（interim）」，一段話結束才送「定稿結果（final）」，延遲低於 1 秒（Google 一手）。準確度來自資料規模、LLM 級的大模型、內建語言自動偵測與句中中英切換、`custom_vocabulary` 詞彙加權、聽寫後的清理改寫（Google 一手）。
3. Google 最新的正確率優勢，主要來自「伺服器上的大模型＋清理」。這正是 Taipo 不用 LLM 的裝置端計畫排除的部分。本機無法完整複製（推論）。
4. Taipo 可以在本機複製的，依「預期收益／工作量」排序（推論）：Spec 032 詞彙加權（Google 也這樣做，且建議 ≤100 詞）＞ Spec 031 暫定文字＋整段定稿（等同 Google 的 interim／final 兩段式）＞ 標點與大小寫後處理 ＞ 換一顆原生支援中英夾雜的較大開源模型（需新下載核准）。
5. 開源最接近的替代：Qwen3-ASR-0.6B／1.7B（Apache-2.0，支援串流）、FireRedASR2（Apache-2.0，標明支援 code-switching）、Fun-ASR-Nano（授權未確認）。三者都未在 Tier 1 量過，下載需 Owner 核准。

## 0. 名詞與證據標示

- **ASR（automatic speech recognition）**：語音轉文字。
- **串流（streaming）**：邊收音邊辨識，不等整段錄完。
- **暫定結果（interim）／定稿結果（final）**：Gemini Live API 的兩種輸出欄位。前者在說話中途送出、可被改寫；後者在一段話結束時送出。
- **RNN-T（recurrent neural network transducer）**：可逐格輸出文字的串流 ASR 架構。
- **兩段式（two-pass）**：第一段用串流模型即時出字，第二段用較大、看得到整句的模型重新打分。
- **endpointing（斷句偵測）**：判斷使用者「說完了」的時間點。
- **詞彙加權（contextual biasing）**：解碼時對指定詞加分。與 Spec 032 用同一個詞。
- **WER（word error rate）**：詞錯誤率。
- 證據標示：
  - **【Google 一手】**：blog.google、research.google、ai.google.dev、support.google.com、Google 論文。
  - **【媒體】**：第三方報導。
  - **【推論】**：本報告自己的推論，沒有來源直接寫明。
  - 本次研究只用 WebSearch。沒有開啟任何網頁全文，所有引用都是**搜尋結果摘要**，未逐字核對原文。
- 本報告沒有量測任何數字。所有數字都是引用來源的數字，不是 Taipo 實測。Taipo 實測數字只引用既有報告。

## 1. Gemini App 麥克風與 Gboard 在哪裡辨識、用什麼模型、是否串流

### 1.1 目前（2026 下半年）：Gemini 3.5 Transcribe（雲端）

- Gemini 3.5 Transcribe 用在三個消費者產品：Gemini macOS App（英文）、Android Gboard 的 Rambler（指定國家與語言）、Chrome（即將推出）【Google 一手】。https://blog.google/innovation-and-ai/models-and-research/gemini-models/gemini-3-5-transcribe/
- Gemini API 有兩個型號：`gemini-3.5-transcribe`（整段）與 `gemini-3.5-transcribe-live`（串流，Live API）。2026-08-26 正式發布【Google 一手】。https://ai.google.dev/gemini-api/docs/models/gemini-3.5-transcribe 、https://ai.google.dev/gemini-api/docs/changelog
- Rambler 的音訊、文字與修正，會「暫時由 Google 處理」，送出文字後立即刪除。所以 Rambler 是伺服器辨識【Google 一手】。https://support.google.com/gboard/answer/17468539
- Rambler 調校過的語言：阿拉伯文、英文、法文、德文、印地文等印度語言、義大利文、日文、韓文、葡萄牙文、俄文、西班牙文，並支援句中切換。**清單中沒有中文**【Google 一手，搜尋摘要】。
- Gemini macOS 聽寫：按住 fn 說話，預設會清掉贅字、處理句中改口、排成條列。目前只有英文【Google 一手】。https://blog.google/innovation-and-ai/products/gemini-app/enable-intelligent-dictation-macos/
- **未寫明**：Android／iOS Gemini App 的麥克風按鈕用哪個模型、是否在裝置上跑。2026-03 有報導說 Android Gemini App 改版了麥克風輸入，舊的「邊講邊出字」改由鍵盤聽寫或 Gemini overlay 提供【媒體】。https://9to5google.com/2026/03/19/gemini-voice-input-redesign/
  - 所以 Gemini App 麥克風「現在是否顯示暫定文字」也沒有一手證據。
  - 【推論】Owner 看到的中英夾雜效果，最可能來自雲端的 Gemini 3.5 Transcribe 或同系列模型。理由：只有它在文件中同時寫明「85+ 語言」與「句中 code-switching」。

### 1.2 傳統 Gboard 語音輸入：裝置端 RNN-T（2019 起）

- 2019 年 Gboard 推出全神經網路的裝置端辨識器，以 RNN-T 逐字輸出。模型 450 MB，量化後 80 MB，單核心比即時快。最初只有 Pixel 的美式英文【Google 一手】。https://research.google/blog/an-all-neural-on-device-speech-recognizer/ ，論文 https://arxiv.org/abs/1811.06621
- 「進階語音輸入」的文字留在裝置，只有使用「Fix it」等編輯功能時才送伺服器。支援語言：英、法、德、義、日、西。**沒有中文**【Google 一手】。https://support.google.com/gboard/answer/11197787
- **未寫明**：Gboard 中文（台灣）語音輸入是否在裝置上辨識。【推論】中文很可能仍走伺服器，但沒有來源。

## 2. 速度與準確度的技術

### 2.1 速度

| 技術 | 內容 | 證據 |
| --- | --- | --- |
| 暫定／定稿兩種輸出 | interim 欄位在說話中送出「低延遲、推測性」的假設；final 欄位在一段話結束時送出。官方用途寫明是即時字幕與預覽 | 【Google 一手】https://ai.google.dev/gemini-api/docs/live-api/live-transcribe |
| 低延遲 | 串流型號延遲低於 1 秒；「到定稿的時間」比 Chirp 3 快 70%（Artificial Analysis 量測，Google 引用） | 【Google 一手】部落格；「低於 1 秒」來自【媒體】https://www.marktechpost.com/2026/08/27/google-ai-releases-gemini-3-5-transcribe-a-speech-to-text-model-reporting-2-6-average-wer-across-85-languages/ |
| 串流 RNN-T | 逐格出字，不必等整句 | 【Google 一手】2019 部落格 |
| 兩段式重打分 | RNN-T 串流出字，再用 LAS 對前幾名候選重新打分。相對 RNN-T 單獨使用，WER 相對降 17–22%，延遲只略增 | 【Google 一手】https://arxiv.org/abs/1908.10992 、https://arxiv.org/abs/2003.12710 |
| cascaded encoders | 同一個 decoder 接串流 encoder 或非串流 encoder。非串流模式 WER 相對改善 10–27% | 【Google 一手】https://arxiv.org/abs/2010.14606 |
| 聯合斷句偵測 | 把 endpointer 和 ASR 一起訓練，延遲降一半以上、品質不變 | 【Google 一手】https://research.google/pubs/joint-endpointing-and-decoding-with-end-to-end-models/ 、https://arxiv.org/abs/2004.11544 |
| TPU 伺服器 | 沒有找到 Gemini 3.5 Transcribe 的硬體說明 | 【推論】 |

- 【推論】Gemini 3.5 Transcribe 的內部架構（是否仍是 RNN-T、是否兩段式）沒有公開。上表除前兩列外，都是 Google 舊產品線的公開技術，不保證用在 Gemini 3.5 Transcribe。

### 2.2 準確度

| 技術 | 內容 | 證據 |
| --- | --- | --- |
| 資料規模 | USM：20 億參數，1,200 萬小時語音、280 億句文字預訓練，300+ 語言，ASR 支援 100+ 語言 | 【Google 一手】https://research.google/blog/universal-speech-model-usm-state-of-the-art-speech-ai-for-100-languages/ 、https://arxiv.org/abs/2303.01037 |
| 多語與句中切換 | Gemini 3.5 Transcribe 自動偵測 85+ 語言，處理句內與句間 code-switching，不需手動設定 | 【Google 一手】https://ai.google.dev/gemini-api/docs/transcribe |
| 語言無關的多語模型 | Conformer RNN-T 不做語言辨識（LID），直接多語輸出；論文認為 code-switching 延遲更低 | 【Google 一手，作者機構未在摘要確認】https://arxiv.org/abs/2208.13916 ；含逐格 LID 的版本 https://arxiv.org/abs/2209.06058 |
| 詞彙加權 | `custom_vocabulary` 最多 1,000 詞，**官方建議 ≤100 詞效果最好**；同時指定 `language_codes` 時更可靠 | 【Google 一手】https://ai.google.dev/gemini-api/docs/models/gemini-3.5-transcribe 、https://docs.cloud.google.com/gemini-enterprise-agent-platform/models/gemini/3-5-transcribe |
| 詞彙加權（研究） | shallow fusion 加權聯絡人等專有名詞；KMP 比對加權；attention 加權 | 【Google 一手】https://www.isca-archive.org/interspeech_2019/zhao19d_interspeech.html 、https://arxiv.org/abs/2310.00178 、https://arxiv.org/abs/2404.10180 |
| LLM 重打分 | 大型 LM 重打分，英文與印度英語 code-switching 長音訊 WER 相對降最多 8%，關鍵詞錯誤率相對降最多 30% | 【Google 一手】https://arxiv.org/abs/2306.08133 |
| 拼字修正模型 | 用純文字訓練的修正模型，修正 ASR 輸出 | 【Google 一手】Guo、Sainath、Weiss，ICASSP 2019（摘要指向 https://arxiv.org/abs/1902.07178 ，未核對編號） |
| 標點 | Live Caption：RNN-T 之後接一顆獨立的文字標點模型，縮小並量化到 TFLite | 【Google 一手】https://research.google/blog/on-device-captioning-with-live-caption/ |
| 大小寫（truecasing） | 小型階層式 RNN 恢復大小寫 | 【Google 一手】https://arxiv.org/abs/2202.08171 |
| 聽寫後清理 | Rambler 先轉文字，再潤飾：修錯、去贅字、處理改口 | 【Google 一手】https://support.google.com/gboard/answer/17468539 |

- Google 引用的 Gemini 3.5 Transcribe 數字【Google 一手，廠商自報，非 Taipo 量測】：
  - Artificial Analysis 測試：串流 WER 4.0%，整段 WER 2.6%。
  - FLEURS 多語測試：串流 5.50%，整段 5.04%（Chirp 3 串流為 7.32%）【媒體轉述】。
  - 兩組數字來自不同測試集，不能互比。沒有找到中英夾雜的單獨 WER。

## 3. Taipo 可以在 Mac／iPhone 本機複製什麼

背景（Taipo 既有實測，不是本次量測）：SenseVoice-Small int8 CTC 單句平均約 50 ms，`vcore-exp2-candidates-report-2026-11-23.md`；`common_voice_zh_tw` MER 8.88%，`vcore-no-llm-on-device-plan-2026-11-24.md` §3.2。

排序依「預期收益／工作量」。收益與工作量都是【推論】，沒有數字。

| 名次 | 做法 | 對應 Google 技術 | 與 Taipo 現有計畫的關係 | 預期收益 | 工作量 |
| --- | --- | --- | --- | --- | --- |
| 1 | 詞彙加權（CTC prefix beam search＋字典樹） | `custom_vocabulary`、shallow fusion 加權 | 就是 Spec 032。Google 建議 ≤100 詞，可作為 Spec 032 詞彙表上限的參考值 | 高（專有名詞、英文技術詞） | 中（Stage B／C 尚待核准） |
| 2 | 暫定文字＋整段定稿 | interim／final、兩段式、cascaded encoders | 就是 Spec 031：預覽只顯示，定稿仍整段辨識。Google 用同樣的分工 | 高（體感速度），正確率不變 | 已 Accepted |
| 3 | n-gram 融合 | 傳統 LM shallow fusion（LLM 重打分的非 LLM 版本） | Spec 032 OD10 的 `ngram` 條件 | 中（同音字、常見搭配）；中英夾雜收益未知 | 中 |
| 4 | 標點與大小寫後處理 | Live Caption 的獨立標點模型、truecasing RNN | 大小寫修正：本 repo 未找到名為 Z14 的大小寫條目（現存 Z14 只出現在 Spec 026 草稿歷史，commit `5796dca`，內容是評測 gate）。【推論】可先用規則＋Taipo 英文詞庫（`Sources/TaipoCore/Resources/en.tsv`）的原始大小寫還原英文詞，不需要模型 | 中（英文詞外觀） | 小 |
| 5 | 斷句偵測（VAD／endpointing） | 聯合 endpointing | 免持模式自動結束；no-LLM 計畫 V2（VAD 切段）也能壓記憶體峰值 | 中（免持延遲） | 小到中 |
| 6 | 換一顆原生支援中英夾雜的模型 | 多語、code-switching 訓練、資料規模 | no-LLM 計畫 §3.2 的語音候選表要新增列；下載需 Owner 核准 | 可能高，但未量 | 大（新模型、記憶體、授權） |
| 不建議 | 聽寫後 LLM 清理／改寫 | Rambler 潤飾、LLM 重打分 | 與 no-LLM 裝置端計畫衝突；Spec 012、030 也排除 LLM 改寫 | — | — |

- 【推論】Google 的正確率優勢主要在第 6 列與「不建議」列：大模型與雲端清理。Taipo 在本機最能補上的是第 1、3 列（詞彙與語言知識），以及第 2 列（體感速度）。
- sherpa-onnx 內建的 hotwords 只支援 transducer 模型，且只在 `modified_beam_search` 下有效，greedy 不支援【sherpa-onnx 官方文件，搜尋摘要】https://k2-fsa.github.io/sherpa/onnx/hotwords/index.html 。SenseVoice 是 CTC，所以不能直接套用，Spec 032 必須自己實作 prefix beam search＋字典樹（推論，與 Spec 032 現有設計一致）。

### 3.1 開源近似替代（全部未下載、未量測）

| 模型／工具 | 與 Google 技術的對應 | 授權 | 備註 |
| --- | --- | --- | --- |
| sherpa-onnx（執行環境） | 串流、hotwords、VAD | Apache-2.0（no-LLM 計畫已記載；本次未找到一手頁面確認） | 現用 |
| Streaming Zipformer bilingual zh-en（sherpa-onnx） | 串流 RNN-T | **未確認** | Taipo 已淘汰：MER 19.77%（no-LLM 計畫 V5，實測） |
| X-ASR-zh-en（社群 Zipformer） | 串流＋離線 transducer，chunk 160–1920 ms | Apache-2.0（模型卡） https://huggingface.co/GilgameshWind/X-ASR-zh-en | 社群上傳，可信度需查證 |
| Paraformer（FunASR） | 非自回歸、有串流版 | **未確認**（FunASR 系列；條款未讀） | no-LLM 計畫 V4 |
| SenseVoice-Small | 現用 | FunASR Model License（HF 模型卡標 `other`，條款未讀） https://huggingface.co/FunAudioLLM/SenseVoiceSmall | 現用 |
| Qwen3-ASR-0.6B／1.7B | 大模型 ASR、串流（動態注意力窗 1–8 秒）、52 語言、多數訓練資料為中英 | Apache-2.0 https://arxiv.org/abs/2601.21337 、https://github.com/QwenLM/Qwen3-ASR | 句中 code-switching 未在摘要中寫明；有 LLM decoder，是否違反 no-LLM 計畫需 Owner 判斷 |
| FireRedASR2 | 中英 code-switching、方言 | Apache-2.0（FireRedASR2-LLM 模型卡） https://huggingface.co/FireRedTeam/FireRedASR2-LLM/blob/main/README.md | AED 版授權未見；LLM 版有 no-LLM 衝突 |
| Fun-ASR-Nano（0.2B encoder＋0.6B LLM decoder） | 中英句內切換 | **未確認** https://arxiv.org/abs/2509.12508 | 有 LLM decoder |
| Whisper／WhisperKit | 多語大模型 | Whisper MIT、WhisperKit MIT（既有知識，本次未查來源） | 中英夾雜與繁體需 OpenCC；延遲較高（推論） |
| Apple `SpeechTranscriber` | 系統裝置端 ASR，有 volatile（暫定）結果 | 系統 API | 中文（台灣）是否支援未查證 https://developer.apple.com/videos/play/wwdc2025/277/ ；no-LLM 計畫 V6 |
| Google AI Edge Eloquent | Google 自家裝置端聽寫（Gemma 系列 ASR） | App，非開源模型 | 只有英文、只上架美國【媒體】https://techcrunch.com/2026/04/06/google-quietly-releases-an-offline-first-ai-dictation-app-on-ios/ |

## 4. 需要 Owner 決定的事

1. Spec 032 詞彙表上限是否參考 Google 的「≤100 詞」。
2. 是否核准下載一顆中英夾雜候選（建議先 Qwen3-ASR-0.6B 或 FireRedASR2-AED）跑 Tier 1。前提：先決定「含 LLM decoder 的 ASR」是否違反 no-LLM 計畫。
3. 「大小寫修正（Z14）」要掛在哪份 spec。本 repo 現在沒有這個 ID。

## 5. 仍待查證

- Android／iOS Gemini App 麥克風的模型與處理位置（Google 沒有寫明）。
- Gboard 中文（台灣）語音輸入是否在裝置端。
- Gemini 3.5 Transcribe 的中英夾雜 WER。
- sherpa-onnx、Paraformer、Fun-ASR-Nano、Streaming Zipformer bilingual 的授權原文。
- Apple `SpeechTranscriber` 是否支援 zh-TW。
