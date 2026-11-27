# Spec 038：模型微調實驗

Status: Draft（2026-11-26，研究 sub-agent 起草。所有 Open Decisions 待 Owner 決定）
Date: 2026-11-26
Traceability: pending（Acceptance ID 前綴為 `FT`。起草時以 `git grep -wE "FT[0-9]+"` 查過所有 local 與 remote ref 的 `docs`、`Tests`、`Sources` 與根目錄 `*.md`，結果 0 筆；同一指令查 `IV` 得 66 筆，當正向對照。Stage 1 建立 case file 與測試後才改為強制檢查）
Builds on: Spec 029（Tier 1 公開評測、`MER_s2twp_filler`、paired bootstrap）、Spec 030（SenseVoice）、Spec 032（SenseVoice CTC biasing）、Spec 033（辨識子程序）、Spec 034（Qwen3-ASR 語音引擎）、Spec 037（iPhone 版，OD11 授權）
Related：`vcore-codeswitch-model-candidates-2026-11-24.md`（repo 根目錄，候選模型與授權）、`vcore-exp1-tier1-report-2026-11-23.md`（Tier 1 語料來源與 manifest）

## 名詞

- **微調（fine-tune）**：用新資料繼續訓練已公開的模型權重。本 spec 的 T1、T2 是微調；T3 是從頭訓練小模型。
- **T1、T2、T3**：本 spec 的三個訓練目標（見 Solution Space）。和 Spec 037 的打字子方案 T1、T2 無關。
  - **T1**：微調 SenseVoice-Small（iOS 引擎，也是 macOS 的一條路線）。
  - **T2**：以 LoRA 微調 Qwen3-ASR-0.6B（macOS 引擎）。
  - **T3**：訓練一個幾千萬參數的打字 reranker，給 iOS 鍵盤擴充用。
- **LoRA（Low-Rank Adaptation）**：只訓練插在原權重旁的小矩陣，原權重不動。訓練後可以合併回原權重。
- **Tier 1**：Spec 029 的公開評測集。`common_voice_zh_tw`（n=300）、`ascend_test`（n=350）、`ascend_mixed`（n=350）。
- **Tier 2**：Spec 029 的 Owner 真人盲測 holdout。分開計分，不和 Tier 1 混算。
- **compute unit（CU）**：Colab 的計費單位。GPU 每小時扣固定數量，餘額用完就不能開 GPU。
- **Colab CLI**：Google 官方的 `colab` 指令（`google-colab-cli` 0.8.0，已安裝）。`colab run` 開一台新 VM，跑一個本機的 Python 檔，結束後釋放 VM。
- **匯出物**：裝置實際載入的檔案。T1 是 sherpa-onnx 用的 `model.int8.onnx` 加 `tokens.txt`；T2 是 MLX 4-bit 權重目錄。
- **洩漏（leakage）**：評測用的句子、說話者或文字出現在訓練資料。洩漏會讓 ΔMER 看起來比實際好。
- **share-alike**：CC BY-SA 授權的條款。改作必須以相同授權釋出。訓練出的權重算不算改作，目前沒有定論。

## Intent

Taipo 的辨識準確度目前完全來自公開模型。任何人都能下載同一個 SenseVoice 或 Qwen3-ASR，做出一樣的結果。本 spec 想知道：用公開資料微調，能不能讓台灣華語中英夾雜的辨識明顯變好，而且不讓裝置上的記憶體與延遲變差。

可觀察結果：
- 一份實驗報告：微調後的匯出物在 Tier 1 的 `MER_s2twp_filler`、paired bootstrap 95% CI、幻覺數、裝置記憶體與延遲。和同一 HEAD 上重算的基準並排。
- 每個 stage 的 compute unit 花費，和 Owner 核准的上限並排。
- 決定：這個模型要不要進 iOS 或 macOS。或者停止，並記錄為什麼停。

本 spec 只做實驗與量測。換掉產品裡的模型另開 spec。

### Problem（草稿，Owner 未接受）

「我想要 Taipo 的中英夾雜辨識比別人好，而且好處來自我們自己的模型，不只是選了哪個公開模型。我有 600 個 Colab compute unit，但只能用授權乾淨的公開資料，不能洩漏評測集，不能上傳我的聲音，訓練出來的模型還要放得進 iPhone。」

## Evidence

每一項只在這裡寫一次完整條件；後文以「Evidence n」引用。標【實測】是 repo 內量測；【文件】是讀官方頁面；【二手】是搜尋摘要或鏡像頁；【社群】是第三方回報；【推論】是本 spec 的推論。網頁研究由 sub-agent 在 2026-11-26 進行，只讀網頁，沒有下載。

1. **Tier 1 基準（實測，引用 `vcore-codeswitch-model-candidates-2026-11-24.md` §9.3）**。`taipo-asr score --tier public_tier1`，10,000 次 bootstrap，seed 2026。M1 Pro，HEAD `a825fd2`（dirty），2026-11-24 00:15–00:20Z。
   - SenseVoice int8（強制中文）：`ascend_mixed` 15.69% [14.21, 17.25]；`ascend_test` 17.35% [15.27, 19.70]；`common_voice_zh_tw` 8.88% [7.36, 10.54]。
   - Qwen3-ASR MLX 4-bit（強制中文）：12.58%／14.08%／7.73%。
   - SenseVoice 在 `ascend_mixed` 的主要錯誤（Spec 032 Evidence 7）：`en_term_oov_or_split` 353、`zh_homophone_or_near` 166、`omission_or_truncation` 160。
2. **Tier 1 的來源（實測，引用 `vcore-exp1-tier1-report-2026-11-23.md` §1）**。
   - `common_voice_zh_tw`：`OpenFormosa/common_voice_25_zh-TW` 的 `test` split，300 句，247 個 `client_id`。`corpus_sha256` `c0ab2c79…`。
   - `ascend_test`、`ascend_mixed`：都從 `CAiRE/ASCEND` 的 `test` split 抽樣，兩者部分重疊。`corpus_sha256` `519e1cbb…`、`830ceef7…`。
   - 語料在 git 工作樹外（`asr-eval-public/`），每次評測以 `taipo-asr manifest` 驗 SHA-256（Spec 029 Y9）。
3. **裝置預算（實測）**。
   - iOS（Spec 037 Evidence 1）：SenseVoice int8、CPU 4 threads。載入 350–392 ms；5 秒段 p95 100–104 ms；峰值 362.6–363.3 MB。
   - macOS Qwen3-ASR MLX 4-bit（Spec 034 Evidence 4）：Python 單一程序峰值 1,164.1–1,192.6 MB；每句 p95 0.151–0.400 s。
   - iOS 鍵盤擴充記憶體上限約 30–77 MB，沒有官方數字。Spec 037 Stage 0 E1 會量（Spec 037 Evidence 2）。
4. **授權（文件，sub-agent 讀原文）**。
   - **SenseVoice-Small 權重**：FunASR Model Open Source License Agreement 1.1（https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE ）。
     - §2.1 允許 use、copy、modify、share。全文沒有 "commercial" 一字。
     - §3：「provided for reference and learning purposes only」（中文「仅作为参考和学习使用」）。這句是商用的唯一風險。
     - §1 把「finetuned models」算進授權範圍。所以 T1 的產出受同一份授權約束。
     - §2.2 要求標示來源與作者，並「retain relevant model names」。沒有要求公開微調後的權重。
     - §6：Alibaba 可以改授權，新版自動生效。
     - 1.0 → 1.1 在 2024-11-20（commit `6a19d111`、`58830eca`）。之後沒有改。1.0 已有同一句 §3。
     - Hugging Face 卡片：`license: other`，連到 `MODEL_LICENSE`（https://huggingface.co/FunAudioLLM/SenseVoiceSmall ）。ModelScope 卡片寫 Apache License 2.0（https://modelscope.cn/models/iic/SenseVoiceSmall ）。兩者不一致。
     - 維護者在 issue #286（https://github.com/QwenAudio/SenseVoice/issues/286 ）寫「Commercial use is permitted」。在 #334（https://github.com/QwenAudio/SenseVoice/issues/334 ）寫 §3 是免責聲明，微調權重可以不公開。但 2026-09-22 他在 #334 補註「not final license-owner confirmation」，#334 仍開著。
     - SenseVoice 程式碼是 MIT（https://github.com/QwenAudio/SenseVoice/blob/main/LICENSE ）。
     - 結論：**不確定，沒有被禁止**。和 Spec 037 OD11 是同一個問題。
   - **Qwen3-ASR-0.6B**：Apache-2.0（卡片 metadata；GitHub `QwenLM/Qwen3-ASR` 有 LICENSE 檔）。商用可以。https://huggingface.co/Qwen/Qwen3-ASR-0.6B 、https://github.com/QwenLM/Qwen3-ASR
   - **Qwen3-0.6B**：Apache-2.0，有 LICENSE 檔。https://huggingface.co/Qwen/Qwen3-0.6B
   - **sherpa-onnx**：Apache-2.0。https://github.com/k2-fsa/sherpa-onnx/blob/master/LICENSE
   - **MLX 轉換**：`moona3k/mlx-qwen3-asr-0.6b-4bit`、`mlx-community/Qwen3-ASR-0.6B-4bit` 卡片都寫 Apache-2.0。
5. **公開訓練資料（文件與二手，sub-agent 整理）**。沒有找到「商用乾淨、台灣口音、真人中英夾雜」的資料集。

   | 資料 | 授權 | 商用 | 大小 | 口音／夾雜 | 來源 |
   | --- | --- | --- | --- | --- | --- |
   | Common Voice zh-TW v25 | CC0-1.0 | 可以 | 全部 131.3 h，validated 79.7 h、85,324 段、2,317 人【二手】；HF 鏡像 train 7.39k、validation 5.12k、test 5.12k、validated 85.3k【文件】 | 台灣；幾乎沒有夾雜 | https://datacollective.mozillafoundation.org/datasets/cmn2g7eaj01fio10769r1m96n 、https://huggingface.co/datasets/OpenFormosa/common_voice_25_zh-TW |
   | ASCEND | CC BY-SA 4.0 | 可以，但 share-alike 是否及於權重不確定 | train 8.78 h／9,869 句；validation 0.92 h；test 0.92 h；23 人【文件】 | 台灣、香港、大陸混合；真人自然對話夾雜 | https://huggingface.co/datasets/CAiRE/ASCEND 、https://arxiv.org/abs/2112.06223 |
   | NTUML2021 課程 | HF 標 MIT，但由上傳者標記，沒有找到學校或講者授權 | 不確定 | train 17,779 列；Breeze-ASR-25 卡片寫 11 h | 台灣，單一講者；大量技術英文 | https://huggingface.co/datasets/ky552/ML2021_ASR_ST |
   | AISHELL-1、AISHELL-3 | Apache-2.0（OpenSLR） | 可以【文件】；有一份指南寫非商用，要再確認 | AISHELL-3 85 h | 大陸；無夾雜 | https://www.openslr.org/33 、https://www.openslr.org/93 |
   | SEAME | LDC 授權 | 沒有 LDC 商用會員就不行 | 約 192 h | 新加坡、馬來西亞 | https://catalog.ldc.upenn.edu/LDC2015S04 |
   | TAT、MATBN、NER-Trs、FSW、FSR、FormoSpeech | 學術或非商用 | 不行 | — | 台灣（TAT 是台語） | https://www.aclclp.org.tw/use_mat.php |
   | AISHELL-2、KeSpeech、WenetSpeech、MAGICDATA、Emilia、CS-Dialogue | 非商用 | 不行 | — | 大陸 | https://www.openslr.org/68 （MAGICDATA）、https://huggingface.co/datasets/BAAI/CS-Dialogue ；其他四個的網址由起草者補，sub-agent 沒有讀：https://www.aishelltech.com/aishell_2 、https://github.com/KeSpeech/KeSpeech 、https://wenet.org.cn/WenetSpeech/ 、https://huggingface.co/datasets/amphion/Emilia-Dataset |
   | TALCS | 論文寫 permissive，找不到授權原文 | 不確定 | 587 h | 大陸；夾雜 | https://ai.100tal.com/dataset （論文給的網址，頁面沒有提到 TALCS） |

6. **合成語音（文件）**。可以用來產生中英夾雜訓練語音、授權允許商用的 TTS：
   - BreezyVoice（Apache-2.0，台灣華語，卡片宣稱支援夾雜）：https://huggingface.co/MediaTek-Research/BreezyVoice
   - CosyVoice2-0.5B（Apache-2.0）：https://huggingface.co/FunAudioLLM/CosyVoice2-0.5B 。MeloTTS-Chinese（MIT）：https://huggingface.co/myshell-ai/MeloTTS-Chinese 。
   - 不能用：F5-TTS（CC BY-NC 4.0）、XTTS-v2（CPML，非商用）、IndexTTS-2（禁止用來改進其他商用模型【二手】）。
   - TTS 權重的授權不涵蓋 voice cloning 用的參考聲音。參考聲音也要有授權。
   - 先例【文件】：Breeze-ASR-25 用 BreezyVoice 合成 10k h 華語，加 11 h NTUML2021 與增強的夾雜資料（https://huggingface.co/MediaTek-Research/Breeze-ASR-25 ）。
7. **訓練做法（文件與社群）**。
   - T1【文件】：SenseVoice repo 的 `finetune.sh` 呼叫 FunASR `train_ds.py`。資料是 JSONL（`key`、`source`、`source_len`、`target`、`target_len`、`text_language`、`emo_target`、`event_target`、`with_or_wo_itn`）。預設 `batch_size=6000`（token）、`max_epoch=50`、`lr=2e-4`、2 GPU。只有全參數微調，沒有 LoRA。https://github.com/FunAudioLLM/SenseVoice 、https://raw.githubusercontent.com/FunAudioLLM/SenseVoice/main/finetune.sh
   - T1【文件】：訓練時以 0.8 機率把語言佔位換成真的語言 token。`text_language` 要填對（https://arxiv.org/pdf/2407.04051v1 ）。
   - T1【社群】：韓語 5 h、20 epoch，混 3 h 通用語料防遺忘（https://huggingface.co/plzsay/sensevoice-ko-jerry ）；粵語與四川話 CER 0.194 → 0.129（https://huggingface.co/ChenChenyu/SenseVoiceSmall-finetuned ）。都沒有算力數字。
   - T1 匯出【文件】：sherpa-onnx `scripts/sense-voice/export-onnx.py`，opset 13，寫入 `lfr_window_size`、`neg_mean`、`inv_stddev`、`vocab_size`、語言 ID 等 metadata；int8 只量化 MatMul，`QuantType.QUInt8`（註解說 QInt8 在 C++ onnxruntime 結果錯）。https://k2-fsa.github.io/sherpa/onnx/sense-voice/export.html 、https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/master/scripts/sense-voice/export-onnx.py
   - T1 匯出【推論】：官方腳本從 hub ID 載入。匯出自己的 checkpoint 要改成本機目錄，沒有官方文件。
   - T2【文件】：`QwenLM/Qwen3-ASR` 的 `finetuning/qwen3_asr_sft.py` 是全參數訓練，資料是 `{"audio", "text": "language Chinese<asr_text>…"}`。ms-swift 支援 `qwen3_asr`，可做 LoRA（https://swift.readthedocs.io/en/latest/Instruction/Supported-models-and-datasets.html ）。
   - T2【社群】：`Luigi/Qwen3-ASR-0.6B-TW-Agent`，LoRA r=32，只訓練 decoder。英文 WER 從 3.50 退到 11.56，再以蒸餾修回 2.33；zh-TW CER 4.91 → 5.09。授權與訓練資料未查證。https://huggingface.co/Luigi/Qwen3-ASR-0.6B-TW-Agent
   - T2 轉 MLX【文件】：`python -m mlx_audio.convert --hf-path <dir> --mlx-path <out> --quantize --q-bits 4`。社群 4-bit 只量化 text decoder（group 64），audio tower 保持 fp16（https://github.com/Blaizzy/mlx-audio ）。
   - T3：**沒有研究**。沒有資料來源，也沒有做法。
8. **Colab（文件、社群與實測）**。
   - 實測（2026-11-26，本機 `colab usage`）：`Current balance: 600.00 compute units`、`Usage rate: 0.00/hr`、`Active assignments: 0`。`colab sessions`：沒有進行中的 session。
   - 扣點速度【社群，未驗證】：T4 1.19、L4 1.71、A100 40GB 5.40、A100 80GB 7.52、G4 8.71 CU/h。H100 沒有數字。Google 沒有公布官方表。https://mccormickml.com/2024/04/23/colab-gpus-features-and-pricing/
   - 換算【推論】：600 CU 約等於 A100 40GB 111 h，或 A100 80GB 80 h。5 CU 約等於 A100 40GB 55 分鐘，或 A100 80GB 40 分鐘。
   - 到期【二手，未驗證】：購買後 90 天到期，不累積。官方 FAQ 沒寫。`colab usage` 沒有顯示到期日。
   - Session 上限【文件】：Pro+ 最多連續 24 小時（https://research.google.com/colaboratory/faq.html ）。Pro 的上限、閒置逾時、關掉瀏覽器會不會中斷：只有二手資料。
   - Google AI 方案【文件】：2026-09-22 起 Colab 併入 Google AI 方案。只有 AI Ultra 有「uninterrupted background execution」（https://developers.googleblog.com/en/colab-is-now-part-of-your-google-ai-plan/ ）。所以 AI Pro 的 `colab run` 能不能在無人看管時跑完，**不確定**。
   - Colab CLI【文件，本機 `colab readme`、`colab skill`、`colab run --help`、`colab drivemount --help`】：
     - `colab run` 等於 `new` ＋ `exec` ＋ `stop`：開新 VM、跑本機腳本、結束後釋放 VM（腳本出錯也會釋放）；`--keep` 保留。腳本的結束代碼會傳回本機。
     - `--timeout` 是「沒有輸出多少秒就失敗」，預設 30 秒，0 是不限。`--env KEY=VALUE` 可以把環境變數傳進 VM。
     - README 只寫「Sessions stay alive as long as the kernel is active」。
     - `colab drivemount -s <name>` 要指定一個已存在的 session，而且要有人在終端機操作（`colab skill`：「interactive; not agent-runnable」）。所以 `colab run` 裡不能掛 Drive。
     - 要留住 checkpoint，做法是 `colab new -s <name> --gpu A100` → Owner 手動 `colab drivemount -s <name>` → `colab exec -s <name> -f train.py` → `colab download` → `colab stop -s <name>`。
9. **算力估計【推論，沒有 SenseVoice 或 Qwen3-ASR 的實測】**。
   - 參考：whisper-small（244M）在 Colab GPU 上約 8 h 資料、5000 步要 5–10 小時（https://huggingface.co/blog/fine-tune-whisper ）。
   - T1：100–300 h 音訊、3 epoch、一張 A100，約 5–15 小時，約 30–80 CU。
   - T2：約 100 h、1 epoch、LoRA，約 3–8 小時。
   - 這些只是估計。Stage 0 的 smoke run 要量實際的 CU/h 與每秒處理的音訊秒數。

## Example

數字是 Evidence 1、5、8 的實測值或文件值。訓練筆數與 CU 是示意，不是承諾。

### 情境 A：Stage 0 smoke run（T1，Owner 核准後才跑）

| 步驟 | 動作 | 結果 |
| --- | --- | --- |
| 1 | 本機：`colab usage` | `600.00`，`0.00/hr` |
| 2 | 本機：從 Common Voice zh-TW v25 `train` 建 manifest，刪掉 Tier 1 的 247 個 `client_id` 與 300 句的文字 hash，再取前 500 段 | 500 段，`overlap=0`，manifest sha256 寫進報告 |
| 3 | 本機：`colab new -s ft-smoke --gpu A100`；Owner 在終端機執行 `colab drivemount -s ft-smoke` | 一台 A100 VM，Drive 掛在 `/content/drive` |
| 4 | 本機：`colab exec -s ft-smoke -f smoke_t1.py` | VM 從 Hugging Face 下載公開資料與 SenseVoice 權重；訓練 200 步；每 30 秒印一行步數與經過時間；從開 VM 起算 25 分鐘時自己結束 |
| 5 | VM：checkpoint 寫到 Drive；本機 `colab download` 取回 `metrics.json`；`colab stop -s ft-smoke` | Drive 上有 checkpoint；本機有 `metrics.json` |
| 6 | 本機：`colab usage`、`colab sessions` | 餘額例如 `597.3`（扣 2.7）；沒有 session |
| 7 | 報告 | 實際 CU/h、每秒處理的音訊秒數、峰值 GPU 記憶體、Drive 寫入是否成功、結束後是否釋放 VM |

### 情境 B：Stage 1 結果的判讀（示意數字）

| 資料集 | 基準（同 HEAD 重算） | 微調後匯出物 | 判讀 |
| --- | --- | --- | --- |
| `ascend_mixed` | 15.69% | 14.2% | ΔMER CI 下界 > 0 才算進步 |
| `ascend_test` | 17.35% | 16.9% | 只要 CI 上界 > 0（不顯著較差） |
| `common_voice_zh_tw` | 8.88% | 9.6% | CI 上界 ≤ 0 就是退步，不通過 |

情境 B 是 Stage 2 的判讀。Stage 2 只在「含 ASCEND train」那組進步、「不含 ASCEND train」那組（Common Voice ＋合成夾雜語音）沒進步時，報告寫「可能只是貼合 ASCEND 語料」，不能宣稱進步（Behavior 6、FT5）。

## Force Analysis

Context：Taipo 目前的準確度全部來自公開模型（Evidence 1）。iPhone 版是語音優先，只能跑 SenseVoice（Spec 037）。Owner 有 600 CU（Evidence 8）。

| ID | Force | 來源 | 類型 | 本 spec 怎麼處理 |
| --- | --- | --- | --- | --- |
| F1 | 要有模型層的護城河：台灣中英夾雜比公開模型準。 | Owner（經主 session 轉述） | 品質 | Intent；Stage 1、2 的 ΔMER |
| F2 | 收費產品只能用授權允許的權重與資料。 | Evidence 4、5 | 硬限制 | Stage 0 授權檢查；OD1、OD3 |
| F3 | SenseVoice 授權不確定，而且微調後的權重受同一份授權約束。 | Evidence 4 | 硬限制 | T1 的產出在 Spec 037 OD11 解決前不出 Owner 的裝置 |
| F4 | 沒有商用乾淨的台灣真人夾雜語料。 | Evidence 5 | 硬限制 | Common Voice ＋合成夾雜語音；ASCEND train 要 Owner 決定（OD3） |
| F5 | 只上傳公開資料到 Colab。Owner 的聲音、`private/` 下的任何檔案、Tier 2 都不上傳。 | Owner | 硬限制 | Behavior 2 |
| F6 | 評測集不能進訓練資料。Tier 1 的兩個 ASCEND 集和 Common Voice 都來自可能被拿來訓練的語料。 | Evidence 2 | 硬限制 | Behavior 3 |
| F7 | 只在 ASCEND 進步可能是貼合語料，不是真的變好。ASCEND test 只有 2 個說話者。 | Evidence 2、5 | 品質 | Behavior 6 的兩組對照；OD6 Tier 2 |
| F8 | 算力只有 600 CU，扣點速度與到期都沒有官方數字。 | Evidence 8 | 硬限制 | 每個 stage 的上限（OD2）；Stage 0 量 |
| F9 | AI Pro 可能不保證無人看管時繼續跑；VM 結束就清空。 | Evidence 8 | 硬限制 | 每 N 步存 checkpoint 到 Drive；可從 checkpoint 續跑 |
| F10 | 裝置記憶體與延遲不能變差。 | Evidence 3 | 硬限制 | 匯出物格式與結構不變（Behavior 7、8） |
| F11 | 結果要能重現。 | `docs/process/workflow.md` | 品質 | 固定資料版本、manifest hash、seed、套件版本（Behavior 5） |
| F12 | 微調會讓模型忘記原本會的（例如英文）。 | Evidence 7（T2 社群英文 WER 3.50 → 11.56） | 品質 | `ascend_test` 與 `common_voice_zh_tw` 不退步 |
| F13 | Spec 032 biasing 依賴 SenseVoice 的 `tokens.txt`。 | Spec 032 | 硬限制 | T1 不改詞表（Behavior 7） |

衝突：
- F1 對 F3：T1 對 iOS 最有用，但產出可能不能用在收費產品。處理：T1 先當內部實驗；OD11 的結果決定能不能上架。授權方明確禁止商用時，停止 T1，改做 T2（OD1）。
- F4 對 F2：最接近目標的真人資料（ASCEND train）是 share-alike。處理：OD3。不用 ASCEND 時改靠合成語音。
- F7 對 F6：用 ASCEND train 訓練，又用 ASCEND test 評測。說話者不重疊，但口音、錄音環境、話題相同。處理：兩組對照，加上可選的 Tier 2 本機計分（OD6）。
- F9 對 F8：中斷後重跑會浪費 CU。處理：從 Drive 的 checkpoint 續跑，重跑的 CU 也算進同一個 stage 上限。

### Solution Space

| 方案 | 說明 | 滿足 | 取捨／變差 | 判定 |
| --- | --- | --- | --- | --- |
| S0 空設計 | 不訓練，繼續選公開模型與做後處理（Spec 032 biasing）。 | F2、F5、F8 | F1 沒有解決 | 對照組。每個 stage 的結果都和 S0 比 |
| T1 微調 SenseVoice-Small | 全參數微調（Evidence 7 沒有 LoRA）。匯出 ONNX int8 給 sherpa-onnx。 | F1（iOS 與 macOS）、F10、F13 | F3 授權；匯出自己的 checkpoint 沒有官方文件 | **建議第一個**（OD1） |
| T2 LoRA 微調 Qwen3-ASR-0.6B | ms-swift LoRA，合併後轉 MLX 4-bit。 | F1（只有 macOS）、F2（Apache-2.0） | iOS 用不到；Qwen 已比 SenseVoice 好約 3 pp（Evidence 1），剩下的空間較小；F12 英文退步 | 第二個；T1 被授權擋住時改成第一個 |
| T3 打字 reranker | 從頭訓練幾千萬參數的模型，取代 iOS 不能跑的 Qwen decision helper。 | iOS 打字品質 | 沒有資料與做法的研究；記憶體上限要等 Spec 037 E1；Spec 037 OD0 已延後打字 | 延後。另開 spec |
| S4 用 Owner 的聲音微調 | 用 Owner 自己的錄音做個人化。 | F1（對 Owner） | F5；不是給其他使用者的護城河 | 否決（OD5 預設） |

Pattern：「先量後花」。花大錢前先用最便宜的實驗量單價（Stage 0 smoke run），再用量到的單價訂上限。評測沿用 Spec 029 的「凍結評測集 + 成對比較」。

## Simplification Review

1. **質疑需求**
   - 微調本身：Evidence 1 顯示公開模型在 `ascend_mixed` 都卡在 12.6–15.7%。要知道訓練能不能突破，只能訓練一次。
   - 三個目標都做：不需要。一次只做一個目標，前一個有結論才開下一個。
2. **刪除**
   - T3（延後，另開 spec）。
   - 用 Owner 的聲音（OD5）。
   - 非商用資料（Evidence 5 表中「不行」的全部）。
   - 自動超參數搜尋。每個 stage 最多 2 組超參數。
   - 換詞表、加新語言 token。
3. **簡化**
   - 沿用官方腳本（`finetune.sh`、ms-swift），不寫自己的訓練迴圈。
   - 沿用 `taipo-asr score` 計分，不寫新的評測工具。
   - 幻覺數：repo 裡沒有既有定義（Spec 034 只說「幻覺數」，Stage 5 報告提到 1 句幻覺輸出）。本 spec 定義為 Spec 029 錯誤分類 `insertion_or_filler_miss`（插入錯誤）的計數，加上「參考文字非空、輸出為空」的句數。不新增分類。
   - 先免費試：T2 開始前，先在本機用 0 CU 對 `Luigi/Qwen3-ASR-0.6B-TW-Agent` 跑 Tier 1。它的授權與訓練資料沒有查證，只當參考，不進產品。
4. **縮短驗證週期**
   - Stage 0 smoke run ≤ 5 CU，只量單價與流程。
   - 每個訓練 stage 先跑 10% 的步數，在 `ascend_mixed` 前 50 句看方向，再決定跑完（Spec 029 的 50 句提前淘汰）。
5. **自動化**：manifest 建立與重疊檢查是一支本機腳本（放 `scripts/`，Stage 1 才 commit）。Colab 上的訓練腳本是一個檔案，用 `colab run` 執行。

## Behavior

1. **核准**（F8）：
   - 任何會開 VM 或扣 CU 的指令（`colab new`、`colab run`、`colab exec`、`colab ssh`、`colab install`、`colab upload`）都要 Owner 先核准那一次執行：腳本、GPU 型號、時間上限、CU 上限。
   - 不需要核准的唯讀指令：`colab readme`、`colab skill`、`colab --help`、`colab <cmd> --help`、`colab usage`、`colab sessions`。
   - Agent 的訊息不算核准。
2. **上傳範圍**（F5）：
   - VM 只從公開網址下載資料與權重（Hugging Face、OpenSLR）。Common Voice 用 Tier 1 同一個來源 `OpenFormosa/common_voice_25_zh-TW`。來源需要登入時，Owner 提供 read-only token，以 `--env` 傳入，不寫進檔案、不 commit。本機只上傳訓練腳本與訓練 manifest。
   - 訓練 manifest 只有公開資料的 ID、相對路徑、文字。不含 Tier 1 的音訊，不含 Tier 2 的任何東西。
   - 上傳前檢查：每個要上傳的檔案都在允許清單內；路徑含 `private/` 或在 Tier 2 目錄下時拒絕。
   - 合成語音用的參考聲音只能用有授權的公開聲音，不能用 Owner 的聲音（OD5）。
3. **洩漏規則**（F6）：
   - Tier 1 的每一句，依「utterance ID、speaker ID（Common Voice `client_id`、ASCEND `original_speaker_id`）、正規化文字的 SHA-256」三種 key 都不能出現在訓練資料。
   - 正規化：OpenCC `s2twp` 後去掉空白與標點，再算 hash。
   - Common Voice：只用 v25。`validated` 包含 `test`，所以要從 `validated` 刪掉 Tier 1 的 `client_id` 與文字 hash，也刪掉整個 `test` 與 `dev`（validation）split 的 `client_id`。
   - ASCEND：只能用 `train` split。`validation` 與 `test` 都不用。
   - 合成語音的文字：不能含 Tier 1 任何一句的文字 hash。
   - 檢查在本機跑，用 `asr-eval-public/` 裡的 Tier 1 manifest。輸出 `overlap_utt`、`overlap_spk`、`overlap_text` 三個數字。任何一個 > 0 就不上傳、不訓練。
4. **算力上限**（F8、F9）：
   - 每個 stage 有 Owner 核准的 CU 上限（OD2）。
   - 每次 `colab run` 前後都記錄 `colab usage` 的餘額。結束後 `colab sessions` 必須沒有 session。
   - 訓練腳本自己有牆鐘上限，到了就存 checkpoint 並結束。
   - 訓練腳本每 30 秒印一行進度。用 `colab run` 時加 `--timeout 0`（`--timeout` 預設 30 秒沒輸出就失敗）。
   - 需要保留 checkpoint 的執行不用 `colab run`，改用 `new` → Owner `drivemount` → `exec` → `download` → `stop`（Evidence 8）。
   - 每 N 步（最長 30 分鐘）把 checkpoint 寫到 Google Drive。重跑從最新 checkpoint 開始。
   - `colab exec` 結束後一定執行 `colab stop`，即使腳本失敗。
   - 累計花費到達上限的 80% 時，停在下一個 checkpoint，回報 Owner。
5. **可重現**（F11）：
   - 報告記錄：資料版本、訓練 manifest 的 SHA-256、seed、套件版本（`funasr`、`torch`、`ms-swift`、`sherpa-onnx`、`mlx-audio`）、GPU 型號、步數、CU 花費、HEAD。
   - 權重檔只放 Google Drive 與本機 git 工作樹外。不 commit 權重。
6. **評測**（F6、F7、F12）：
   - 只評測匯出物（T1 的 `model.int8.onnx`；T2 的 MLX 4-bit），不評測 PyTorch checkpoint。
   - 用 `taipo-asr score --tier public_tier1`，10,000 次 bootstrap，seed 2026，ΔMER = 基準 − 候選（Spec 029 Y3）。
   - 基準在同一個 HEAD、同一台機器重算，不沿用 Evidence 1 的舊數字。
   - 推論設定和基準相同（T1：強制中文、ITN 設定同 Spec 030；T2：強制中文，同 Spec 034）。
   - T1 訓練資料的 `text_language`：推論一律強制中文，所以中文句、夾雜句、純英文句都填 `<|zh|>`（暫定，OD4）。T2 的 `text` 前綴同樣用 `language Chinese`。
   - 用了 ASCEND train 的 stage 要有兩組：含 ASCEND train、不含 ASCEND train，其他條件相同。
   - 報告只放數字與錯誤分類計數，不放轉錄文字。
7. **T1 的裝置合約**（F10、F13）：
   - `tokens.txt` 和現用的 sherpa-onnx SenseVoice int8 逐位元組相同（25,055 個 token）。
   - ONNX metadata 的 key 與值和現用模型相同，只有 `version`、作者、URL 欄位可以不同。
   - int8 用官方匯出腳本的設定：只量化 MatMul，`QUInt8`。
   - `model.int8.onnx` 大小和現用模型相差 ≤ 1%。
   - 匯出前後一致：同一批句子上，fp32 ONNX 與 PyTorch checkpoint 的 MER 差 ≤ 0.2 pp，int8 與 fp32 差 ≤ 0.5 pp（暫定，OD4）。
8. **T2 的裝置合約**（F10）：
   - LoRA 合併後轉 MLX 4-bit，audio tower 保持 fp16，text decoder group size 64，和現用權重相同。
   - 權重目錄大小和現用相差 ≤ 2%。
9. **授權紀錄**（F2、F3）：
   - 每個用到的資料集與權重，在報告列出授權名稱、網址、讀取日期。
   - T1 的產出保留 SenseVoice 名稱並標示來源（FunASR `MODEL_LICENSE` §2.2）。
   - T1 的產出在 Spec 037 OD11 解決前，只在 Owner 自己的裝置與內部 TestFlight 使用。

## Stages

前一階段未通過就停止並回報 Owner。每個 stage 開始前，Owner 核准該 stage 的 CU 上限與要用的資料。

### Stage 0：授權、資料清單、smoke run（spec 接受後）

- **步驟 1 授權檢查（0 CU）**：重讀 Evidence 4 的網址，記錄 #334 的最新狀態。Owner 決定是否另外寫信問授權方（OD1）。
- **步驟 2 資料清單（0 CU）**：在本機讀 Common Voice v25 的 TSV（只讀 metadata，不下載音訊到 repo），算出排除 Tier 1 之後的 `train` 加 `validated` 可用時數與說話者數。確認 ASCEND `validation` 的說話者是否也和 `test` 不重疊。確認 AISHELL-1 的授權原文。
- **步驟 3 洩漏檢查（0 CU）**：Behavior 3 的三個 key。用一筆故意放進去的 Tier 1 句子當正向對照，確認腳本會擋。
- **步驟 4 smoke run（≤ 5 CU，Owner 核准該次執行後才跑）**：T1 情境 A。
  - 牆鐘上限 25 分鐘，從開 VM 起算。依 Evidence 8 最高的 A100 費率 7.52 CU/h，25 分鐘是 3.1 CU，留 1.9 CU 給開機與 `stop` 的延遲。
  - 量：實際 CU/h、每秒處理的音訊秒數、峰值 GPU 記憶體、Drive checkpoint 寫入與讀回、腳本到時間自己結束、`colab stop` 後 `colab sessions` 為空。
  - 另外記錄（只在 Owner 同意時測，算在同一個 5 CU 內）：本機 Mac 休眠或關掉終端機時，`colab exec` 的訓練是否繼續。
- 通過條件：步驟 3 的正向對照被擋；步驟 4 花費 ≤ 5 CU，而且量到 CU/h。

### Stage 1：T1 流程與方向（建議上限 80 CU，OD2）

- 目的：確認整條流程（訓練 → 匯出 → 裝置合約 → 評測）能跑通，並看方向。不宣稱進步。
- 資料：兩組。A 組 Common Voice zh-TW（排除 Tier 1 後）＋ ASCEND train（若 OD3 核准）；B 組只有 Common Voice zh-TW。
- 先跑 10% 步數，看 `ascend_mixed` 前 50 句（FT16）。
- 通過條件：FT1、FT2、FT7、FT9–FT15、FT18、FT21、FT22 通過；FT4 通過（不退步）；A 組在 `ascend_mixed` 的 ΔMER 點估計 > 0（FT25）。
- FT3 不是 Stage 1 的條件。B 組沒有夾雜語音，預期不會在 `ascend_mixed` 進步。

### Stage 2：T1 加合成夾雜語音（建議上限 120 CU，OD2）

- 只在 Stage 1 通過時做。
- 合成：BreezyVoice 或 CosyVoice2，文字來源由 OD7 決定。合成在 Colab 跑時算進本 stage 的 CU。
- 兩組：含 ASCEND train、不含 ASCEND train，兩組都有合成夾雜語音。
- 通過條件：FT3、FT4、FT5、FT6 通過；Stage 1 的流程項目仍通過。

### Stage 3：T2（建議上限 120 CU，OD2）

- 先做 Simplification Review 的免費試（0 CU）。
- 再用 Stage 1、2 的資料做 LoRA。

### Stage 4：裝置驗證（0 CU）

- T1 通過的匯出物：在 iPhone Air 重跑 Spec 037 I1 的設定（CPU 4 threads，Tier 1 公開語音 50 段，3 輪）。
- T2 通過的匯出物：在 macOS 重跑 Spec 034 的記憶體與延遲量測。

保留：600 − 5 − 80 − 120 − 120 = 275 CU 不分配，給重跑與 OD2 調整。

## Acceptance

測試計畫的 case file 在 Stage 1 建立。起草時不建立檔案，也不放 test-plan 區塊。

「具名測試」都是 Swift Testing，放在 `TaipoSpeech` 與 `taipo-asr` 的測試 target，`swift test` 跑得到，可以被追蹤檢查。所以洩漏檢查、上傳允許清單、匯出物檢查、報告產生器都寫成 `taipo-asr` 的子命令（沿用 `Corpus.swift` 的 manifest 程式碼）。只在 Colab VM 上跑的 Python 訓練腳本，以 `[measure]` 項目證明。

### Behavior
- FT1：具名測試：洩漏檢查。訓練 manifest 含 0 筆 Tier 1 的 utterance ID、speaker ID、文字 hash 時，輸出三個 0 並允許上傳。正向對照：放進 1 筆 Tier 1 句子（只改 ID、保留文字），`overlap_text` = 1，拒絕上傳。
- FT2：具名測試：上傳允許清單。清單內的腳本與 manifest 通過；路徑含 `private/` 的檔案被拒絕。
- FT3：[measure] Stage 2：T1 匯出物在 `ascend_mixed` 的 ΔMER 95% CI 下界 > 0（相對同 HEAD 重算的 SenseVoice int8 基準）。
- FT4：[measure] Stage 1、2：`common_voice_zh_tw` 的 ΔMER 95% CI 上界 > 0（不顯著較差）；`ascend_test` 同樣。
- FT5：[measure] Stage 2 用了 ASCEND train 時：「不含 ASCEND train」那組（Common Voice ＋合成夾雜語音）在 `ascend_mixed` 的 ΔMER 也記錄。只有「含」那組通過 FT3 時，報告標 `CORPUS_FIT_SUSPECT`，不算 FT3 通過。
- FT6：[measure] 幻覺數：`insertion_or_filler_miss` 計數加上空輸出句數，在三個資料集都不比基準多 10% 以上（暫定，OD4）。
- FT7：具名測試：T1 匯出物檢查。`tokens.txt` 與現用版本 SHA-256 相同；metadata key 相同；改 1 個 token 時檢查失敗（正向對照）。
- FT8：[measure] Stage 3：T2 匯出物在 `ascend_mixed` 的 ΔMER CI 下界 > 0（相對 Qwen3-ASR MLX 4-bit 基準）；`ascend_test`、`common_voice_zh_tw` 不顯著較差。

### Failure and retry
- FT9：具名測試：洩漏檢查找不到 Tier 1 manifest，或 manifest 的 `corpus_sha256` 不符時，fail-closed：不輸出「允許上傳」。
- FT10：具名測試：Common Voice 用了 `validated` 但沒刪 `test` 的 `client_id` 時，`overlap_spk` > 0，拒絕。
- FT11：[measure] Stage 0 步驟 4：訓練腳本到牆鐘上限時存 checkpoint，寫 `metrics.json`，以結束代碼 0 結束。報告記錄結束時間與上限的差。
- FT12：[measure] Stage 1：從 Drive 的 checkpoint 續跑一次，步數接續，不從 0 開始。checkpoint 損壞時停止並回報，不從頭重跑。
- FT13：[measure] 累計 CU 到達 stage 上限 80% 時停止並回報。報告列出每次執行前後的 `colab usage` 餘額。
- FT14：[measure] 每次執行（`colab run` 或 `colab stop`）結束後 `colab sessions` 沒有 session（VM 已釋放）。
- FT15：[measure] 匯出一致性：fp32 ONNX 與 PyTorch 差 ≤ 0.2 pp，int8 與 fp32 差 ≤ 0.5 pp（暫定，OD4）。不通過時不進評測。
- FT16：[measure] 10% 步數的提前檢查：`ascend_mixed` 前 50 句的 MER 比基準差 2 pp 以上時停止該 stage，剩下的 CU 不用。
- FT25：[measure] Stage 1 方向：A 組匯出物在 `ascend_mixed` 的 ΔMER 點估計 > 0（CI 可以含 0）。點估計 ≤ 0 時停止，不進 Stage 2。

### Budget
- FT17：[measure] Stage 0 步驟 4 花費 ≤ 5 CU（`colab usage` 前後相減）。
- FT18：[measure] 每個 stage 的花費 ≤ Owner 核准的上限（OD2）。
- FT19：[measure] Stage 4：T1 匯出物在 iPhone Air 的 CPU 4 threads 峰值在基準 ±5% 內（基準 362.6–363.3 MB）；5 秒段 p95 在基準 +10% 內（基準 100–104 ms）。
- FT20：[measure] Stage 4：T2 匯出物在 macOS 的 `phys_footprint` 峰值與每句 p95 在同一台機器重算基準的 +5% 內。
- FT21：[measure] T1 `model.int8.onnx` 大小和現用模型相差 ≤ 1%。

### Observability
- FT22：[measure] 每個 stage 的報告有：資料版本、manifest SHA-256、seed、套件版本、GPU、步數、CU 花費、HEAD、授權清單（Behavior 5、9）。
- FT23：具名測試：報告產生器的輸出不含任何 Tier 1 參考文字（以示意文字跑一次，搜尋不到示意文字的任何一句）。
- FT24：[manual] Owner 核准每一次扣 CU 的執行，並在報告記錄核准時間。

## Open Decisions（待 Owner 決定）

標「核心」的是 `docs/process/workflow.md` 所說的 core decision（授權、資料、公開發佈）。

1. **OD1 — 先做哪個目標**（核心：授權）：建議 **T1 先做**，當內部實驗。理由：iOS 只能跑 SenseVoice，T1 是唯一能改善 iPhone 版的路；SenseVoice 授權是「不確定」不是「禁止」（Evidence 4）；實驗本身花費小（Stage 1 建議 60 CU）。規則：
   - 授權方明確表示不能商用：停止 T1，改做 T2。T1 的結果只留作紀錄。
   - Spec 037 OD11 確認可以商用：T1 的產出可以進外部 TestFlight。
   - 還沒有答案：T1 的產出只在 Owner 裝置與內部 TestFlight。
   - 替代：T2 先做。好處是授權乾淨；代價是只改善 macOS，而且 Qwen 已比 SenseVoice 好約 3 pp。
   - 建議同時決定：要不要由 Owner 寫信給授權方，或在 #334 留言，取得正式確認。
2. **OD2 — 每個 stage 的 CU 上限**：建議 Stage 0 步驟 4 ≤ 5、Stage 1 ≤ 80（兩組，Evidence 9 估每組 30–80 CU 的下段；用較少步數）、Stage 2 ≤ 120、Stage 3 ≤ 120，保留 275。Stage 0 量到實際 CU/h 後重訂。另外要確認：600 CU 是否 90 天到期（Evidence 8，未驗證）。若會到期，Stage 1 應在到期前開始。
3. **OD3 — 允許的訓練資料**（核心：資料、授權）：建議：
   - 允許：Common Voice zh-TW v25（CC0）；BreezyVoice、CosyVoice2、MeloTTS 合成的語音（OD7）。
   - 待 Owner 決定：ASCEND train（CC BY-SA 4.0，share-alike 是否及於權重不確定）。建議實驗可以用，但上架前另外確認；報告保留「不含 ASCEND」那組。
   - 待確認原文：AISHELL-1、AISHELL-3（Apache-2.0，但有一份指南寫非商用）。
   - 不用：NTUML2021、TALCS（授權不確定）；Evidence 5 表中所有非商用資料。
4. **OD4 — 暫定門檻**：FT6 的 10%、FT15 的 0.2／0.5 pp、FT16 的 2 pp、FT19 的 ±5%／+10%、Behavior 7 的 1%、Behavior 6 的 `text_language` 一律 `<|zh|>`，都是起草時的建議值。建議 Stage 0 後由 Owner 重定。
5. **OD5 — 用不用 Owner 自己的聲音訓練**：建議 **不用**（預設）。理由：F5；個人化不是給其他使用者的護城河；上傳到 Colab 違反「只上傳公開資料」。若將來要做，另開 spec，而且只在本機訓練。
6. **OD6 — Tier 2 本機計分**：建議允許在本機用 Spec 029 Tier 2 holdout 評測匯出物，分開計分，不上傳，不訓練。理由：F7，ASCEND 的進步可能只是貼合語料。這和 OD5 不同：OD5 是訓練，OD6 只是評測。
7. **OD7 — 合成語音的文字來源**（核心：資料）：建議用授權允許商用的公開文字（例如 CC0 或 CC BY 的句子），由本機產生中英夾雜句，並做 Behavior 3 的文字 hash 檢查。參考聲音只用 TTS 模型附帶、授權允許的聲音。替代：用 LLM 產生句子，要再確認產生工具的使用條款。
8. **OD8 — T3 的時間點**：建議延後到 Spec 037 Stage 0 E1 量到鍵盤擴充上限，而且打字改進的 spec 開始後，再研究資料與做法。

### 需要 Owner 提供或核准

- **OP1**：Stage 0 步驟 4 smoke run 的那一次執行（腳本、A100、25 分鐘、≤ 5 CU）。
- **OP2**：Google Drive 用來放 checkpoint 的資料夾。每次執行由 Owner 在終端機手動 `colab drivemount`（agent 不能執行）。
- **OP3**：步驟 4 是否測「Mac 休眠或關掉終端機後訓練是否繼續」。
- **OP4**：`OpenFormosa/common_voice_25_zh-TW` 若需要登入，提供 read-only token。另確認 Mozilla 是否禁止轉載（Evidence 5，二手），影響能不能用鏡像。

## Non-goals

- 換掉產品裡的模型（另開 spec）。
- T3 打字 reranker（OD8）。
- 用 Owner 的聲音或 `private/` 下的任何資料訓練（OD5）。
- 非商用資料集。
- 改 SenseVoice 的詞表或語言 token。
- 雲端推論。訓練在 Colab，推論仍在裝置上。
- 公開發佈微調後的權重（核心決定，另議）。
- 起草本 spec 時開 Colab VM、扣 CU、下載資料或模型、建置或執行測試。
