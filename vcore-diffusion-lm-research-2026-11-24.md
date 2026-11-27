# 擴散語言模型（diffusion LM）與非自迴歸 ASR：是什麼、對 Taipo 有沒有用

日期：2026-11-24。類型：唯讀網路研究。本次沒有下載、沒有建置、沒有量測。
文中所有數字都是**論文或官方頁面自述的數字**，不是 Taipo 的量測。量測欄位（tool、commit SHA、機器、load average、rounds）因此不適用。
標記：「〔文件〕」= 一手來源明載；「〔推論〕」= 本報告根據來源推出，未驗證。

## 五行結論

1. 屋主說的東西叫「擴散語言模型」（diffusion LM，又稱 masked diffusion）：先放一整排「遮罩」，每一步同時猜很多個位置，再把沒把握的位置重遮、重猜。代表作是 LLaDA、Dream、Mercury、Gemini Diffusion。〔文件〕
2. 它快的原因是「每一步出多個 token、總步數少於輸出長度」。代價是步數一少品質就掉、沒有精確的 KV cache、長度要先決定；目前公開的千 token/秒數字都在 H100 或 Blackwell 等資料中心 GPU 上。〔文件〕
3. 語音辨識早就有同一個想法，叫「非自迴歸 ASR」（NAR ASR）：CTC 一次平行輸出、Mask-CTC 用 CTC 初稿再遮罩重猜、Paraformer 用 CIF 一次平行輸出。SenseVoice-Small 已經是一次平行解碼；Qwen3-ASR-0.6B 用 Qwen3-0.6B LLM 逐 token 解碼。〔文件〕
4. 所以擴散**不會讓 SenseVoice 更快**（CTC 已是 1 步）。它的價值是「用少於逐 token 的步數，逼近自迴歸的準確率」。對 Taipo 最有潛力的用法是注音轉字：輸入與輸出長度已知且一對一，正好是平行預測最擅長的情形。〔推論〕
5. 目前找不到 ≤ 500 MB、支援中文、可在 Apple Silicon/MLX 上直接用的擴散 LM 或擴散 ASR 現成模型。所有路線都需要自己訓練。短期建議：不追擴散 LM；先把「SenseVoice 一次解碼＋低信心才升級」當基線。〔文件＋推論〕

## 1. 擴散 LM 與自迴歸解碼，白話比較

**自迴歸（autoregressive, AR）**：一次只產生下一個 token，產生 N 個 token 要跑 N 次模型。Qwen3、GPT 類模型都是這樣。

**遮罩擴散（masked diffusion）**：
- 訓練時：把句子隨機遮掉一部分，讓雙向 Transformer 猜被遮的字。LLaDA 論文把它寫成「前向遮罩、反向預測」的過程。〔文件〕
- 生成時：從全部遮罩開始。每一步，模型同時預測所有遮罩位置，只保留有把握的，其餘重遮。跑 K 步結束，K 可以小於 N。〔文件〕
- 這就是屋主說的「先畫草稿、整體一起修」。和 Stable Diffusion 的連續雜訊不同，文字版用的是離散「遮罩」雜訊。〔文件〕

代表模型（全部是一手來源）：

- LLaDA 8B：從零訓練，2.3T token，宣稱與自建的 AR 基線相當。https://arxiv.org/abs/2502.09992
- Dream 7B：由 Qwen2.5 7B 權重初始化，宣稱與同級 AR 模型相當，可調整品質與速度的取捨。https://hkunlp.github.io/blog/2025/dream ，https://arxiv.org/abs/2508.15487
- Mercury Coder（Inception Labs）：H100 上自述 >1,100 token/秒。https://arxiv.org/abs/2506.17298
- Gemini Diffusion（DeepMind，實驗性）：官方頁面自述平均 1,479 token/秒，不含約 0.84 秒的額外開銷。https://deepmind.google/models/gemini-diffusion/
- DiffusionGemma（Google，2026-06）：25.2B 總參數、3.8B 啟用參數的 MoE，Apache 2.0；量化後約 18 GB VRAM。Google 自己建議要最高品質時改用一般 Gemma 4。https://ai.google.dev/gemma/docs/diffusiongemma/model_card ，https://blog.google/innovation-and-ai/technology/developers-tools/diffusion-gemma-faster-text-generation/
- Block Diffusion（BD3-LM，ICLR 2025）：區塊之間自迴歸、區塊內擴散，找回可變長度與 KV cache。https://arxiv.org/abs/2503.09573

### 速度從哪裡來

- 每一步平行輸出多個 token。總步數 K < 輸出長度 N 時才有加速。〔文件〕
- Fast-dLLM（NVIDIA 等，ICLR 2026）：近似 KV cache ＋「信心超過門檻才定案」的平行解碼。對 LLaDA 自述最高 27.6× 端到端加速（生成長度 1024、8-shot 長前綴），256 token 時最高 8.1×。https://arxiv.org/abs/2505.22618 〔文件〕
- 〔推論〕在 Mac 上 batch=1 時，AR 解碼通常受記憶體頻寬限制：每產生 1 個 token 要讀一次全部權重。擴散每一步讀一次權重、產生多個 token，理論上能攤平這個成本。但每一步要重算整段序列，計算量變大。實際淨效益沒有公開的 Apple Silicon 小模型量測。

### 真正的限制

- **品質與步數綁在一起**：一次定案太多 token 會違反 token 之間的相依性（模型假設這些位置條件獨立），品質下降。Fast-dLLM 用信心門檻緩解，不是消除。〔文件〕
- **長度要先決定**：原始擴散 LM 是固定長度生成；Block Diffusion 指出這點並用區塊化處理。〔文件〕
- **KV cache**：雙向注意力讓精確 KV cache 不成立，只能近似（Fast-dLLM）或改成區塊式（BD3-LM）。〔文件〕
- **記憶體**：擴散不會讓權重變小。8B 擴散模型的記憶體需求與 8B AR 模型同級。〔推論〕
- **硬體**：公開的千 token/秒數字都在 H100、RTX 5090 或 Blackwell 上。〔文件〕Apple Silicon 上只有社群移植（見第 3 節）。

## 2. 語音辨識的對應物：非自迴歸 ASR

ASR 的輸出長度大致由音訊決定，所以 ASR 比聊天更早採用平行解碼。

- **CTC**：編碼器每一幀直接輸出字或空白，一次前向就結束（1 步）。
- **SenseVoice-Small**：論文說它是非自迴歸、只有編碼器的模型，比 Whisper-small 快 5 倍以上、比 Whisper-large 快 15 倍以上；README 寫 10 秒音訊約 70 ms（作者自測，硬體未載明，開 VAD 時含 VAD 時間）。https://arxiv.org/abs/2407.04051 ，https://github.com/FunAudioLLM/SenseVoice 〔文件〕
- **Mask-CTC**（Interspeech 2020）：先取 CTC 貪婪解碼的初稿，把低信心的字遮掉，由解碼器平行重猜，可重複數輪。WSJ 上 WER 由 17.9% 降到 12.1%，在 CPU 上仍遠快於 AR。這就是「ASR 版的擴散精修」。https://arxiv.org/abs/2005.08700 ；改進版 https://arxiv.org/abs/2010.13270 〔文件〕
- **Paraformer**：用 CIF（continuous integrate-and-fire，連續積分觸發）預測器先估出 token 數，再一次平行輸出全部 token（單步 NAR）。https://arxiv.org/abs/2206.08317 ；Paraformer-v2 改用 CTC 取代 CIF，https://arxiv.org/abs/2409.17746 〔文件〕
- **Qwen3-ASR-0.6B**：AuT 音訊編碼器（180M 參數）＋ projector ＋ Qwen3-0.6B LLM。報告自述平均 TTFT 低至 92 ms。LLM 部分逐 token 生成文字，所以輸出越長、解碼越久。https://arxiv.org/abs/2601.21337 〔文件：架構〕〔推論：逐 token 是 LLM 解碼器的一般行為，報告摘錄未逐字寫明〕

### 擴散式 ASR 論文（2022–2026）

| 名稱 | 做法 | 公開結果（作者自述） | 大小／授權 |
|---|---|---|---|
| TransFusion（2022） | 多項式擴散，條件為預訓練語音特徵 | 自稱第一個擴散 ASR | 未查到釋出權重 https://arxiv.org/abs/2210.07677 |
| Whisfusion（2025） | 凍結 Whisper-large-v3 編碼器＋遮罩擴散解碼器 | LibriSpeech 960h 微調：WER 8.3%（Whisper-tiny 9.7%）；>20 秒音訊最多快 2.6× | 解碼器約 830M 可訓練參數；程式碼在 GitHub https://arxiv.org/abs/2508.07048 |
| Whisper-LLaDA（2025） | 音訊條件的 LLaDA 8B | LibriSpeech 上有速度與準確率取捨 | 8B https://arxiv.org/abs/2509.16622 |
| Drax（aiOla, 2025） | 離散 flow matching，平行解碼 | 自述準確率與 SOTA 相當，準確率／效率取捨更好；支援含中文 8 種語言 | 約 1.2B（Whisper-large-v3 編碼器＋DiT 解碼器），CC-BY-4.0 https://arxiv.org/abs/2510.04162 ，https://huggingface.co/aiola/drax-v1 |
| dLLM-ASR（2026-01） | 語音編碼器＋adapter＋預訓練擴散 LLM，用 ASR 初稿起始並定長 | 準確率與 AR LLM-ASR 相當，推論快 4.44× | 摘錄未列大小 https://arxiv.org/abs/2601.17902 |
| MDM-ASR（2026-02） | 預訓練語音編碼器＋擴散解碼器，Iterative Self-Correction Training | 摘錄未含數字 | https://arxiv.org/abs/2602.18952 |
| RWTH（2026-04） | MDLM／USDM 用於 CTC 候選重評分與聯合解碼 | 第三方摘要：未追上 AR | https://arxiv.org/abs/2604.14001 |

### 中英夾雜（code-switching）

- 找到的最相關論文：Chuang 等人，ASRU 2021，「Non-autoregressive Mandarin-English Code-switching Speech Recognition」（台大李宏毅團隊）。做法：Mask-CTC 框架，編碼器中文目標改成拼音，再接「拼音轉中文」解碼器；SEAME 語料。摘要稱與 AR 基線相當。https://arxiv.org/abs/2104.02258 〔文件〕具體 MER（混合錯誤率）與 RTF 本次沒取得全文表格，**未驗證**。
- 延伸：對 CTC-mask NAR Transformer 做 minimum word error 訓練，SEAME 上一致進步。https://arxiv.org/abs/2110.03573 〔文件〕
- **沒有找到**任何擴散式 ASR 公布中英夾雜結果，也沒有找到可下載的中英夾雜 NAR 精修解碼器權重。〔文件：搜尋結果為空〕

## 3. 對 Taipo 的具體意義（依「預期效益 ÷ 工作量」排序）

### 第 1 名：不追擴散，先把現有 NAR 基線用好（效益中、工作量低）

- SenseVoice-Small 已是 1 步平行解碼。任何擴散或精修只會「增加」步數，不會更快。〔推論〕
- 「Qwen3-ASR 準確率＋CTC 速度」的最便宜近似：預設 SenseVoice；只有在 CTC 信心低時才交給 Qwen3-ASR。這不是擴散，但達成同一個目標。〔推論〕
- 下一步：在 Tier 1 公開語料上，統計 SenseVoice 低信心片段的比例與錯誤率，估計升級頻率。

### 第 2 名：注音轉字改成「遮罩平行預測」（效益可能高、工作量中到高）

- 注音轉字是理想的平行預測任務：每個注音音節對應一個字，**輸出長度已知**，不需要長度預測（擴散 LM 的主要弱點之一）。〔推論〕
- 前例：PERT（拼音轉字）用雙向 Transformer 直接在拼音—字平行語料上訓練，可再接 n-gram 與外部詞典處理新詞。https://arxiv.org/abs/2205.11737 〔文件〕論文摘錄未說明它是否一次平行輸出，**未驗證**。
- 做法構想：雙向編碼器一次輸出每個位置的字分佈；低信心位置遮罩後重猜 1–2 輪（Mask-CTC 式）。〔推論〕
- 和現有 Qwen3-0.6B 決策模型的關係：如果決策模型只是在少數候選中挑一個，輸出很短，AR 的逐 token 成本本來就小，主要成本在讀入前文（prefill）。此時換成擴散的速度效益有限；效益主要來自「一次看整句、雙向上下文」與「模型可小很多」。〔推論〕
- 風險：沒有現成的注音（或拼音）→繁體字平行模型可直接用；需要自己做資料與訓練。

### 第 3 名：CTC 初稿＋平行精修解碼器（效益中、工作量高）

- 就是 Mask-CTC／MDM-ASR／dLLM-ASR 的路線：保留 SenseVoice 編碼器與 CTC 初稿，只對低信心 token 平行重猜。〔文件：方法〕
- Chuang 等人在 SEAME 中英夾雜上顯示 NAR 可接近 AR。〔文件：摘要層級〕
- 阻礙：沒有中英夾雜、小尺寸、可下載的精修解碼器權重。Whisfusion 解碼器就有約 830M，Drax 約 1.2B，都超過低記憶體目標。〔文件〕要自己訓練。

### 第 4 名：通用小型擴散 LM 上 Apple Silicon（目前效益低）

- ≤ 500 MB 的公開擴散 LM 只有研究用英文模型：nanoDiff 350M（約 382M 參數，非指令模型，卡片警告會重複迴圈）https://huggingface.co/Sebasdi/nanodiff-350m-base ；Joey 約 170M，MIT，256 token 上下文 https://huggingface.co/cloaky/joey ；MDLM／SEDD 170M（OpenWebText）https://github.com/kuleshov-group/mdlm 。都不支援中文。〔文件〕
- Apple Silicon：MacPaw 的 Fast-dLLM-mlx 在 MLX 上跑 Dream 類模型（7B 級）https://research.macpaw.com/publications/fast-dllm-mlx ；社群 LLaDA-8B Core AI 移植 https://huggingface.co/mlboydaisuke/LLaDA-8B-dLLM-CoreAI ；mlx-community 有 LLaDA2.2-flash 2-bit，但卡片說 stock mlx-lm 無法載入。https://huggingface.co/mlx-community/LLaDA2.2-flash-OptiQ-2bit 〔文件〕
- 結論：沒有官方 mlx-lm 原生支援，也沒有適合 Taipo 記憶體預算的中文擴散 LM。〔文件：本次搜尋範圍內〕

## 未解問題

1. Chuang 等人（ASRU 2021）在 SEAME 上的 MER 與 RTF 具體數字：需讀全文 https://arxiv.org/pdf/2104.02258 。
2. dLLM-ASR、MDM-ASR 是否有中文（AISHELL）或中英夾雜結果、模型大小與授權：本次摘錄未含結果表。
3. PERT 是否一次平行輸出、模型多大：需讀全文。
4. 注音轉字的平行模型若自行訓練，資料來源與授權要另外評估（本報告未處理）。
5. 在 Apple Silicon、batch=1 條件下，小型擴散解碼器相對 AR 的實際加速：沒有公開量測，需要 Taipo 自己量。

## 名詞

- AR（autoregressive，自迴歸）：一次產生一個 token，下一個依賴前一個。
- NAR（non-autoregressive，非自迴歸）：多個 token 同時產生。
- CTC（Connectionist Temporal Classification）：每一幀輸出字或空白，再合併重複與空白。
- CIF（continuous integrate-and-fire）：Paraformer 用來估 token 數與切分音訊的模組。
- KV cache：AR 解碼時保存先前 token 的注意力中間值，避免重算。
- TTFT（time to first token）：從輸入到第一個輸出 token 的時間。
- MER（mixed error rate）：中英夾雜時中文算字、英文算詞的錯誤率。
