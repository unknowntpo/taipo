# Spec 034：以 Qwen3-ASR-0.6B（MLX 4-bit）取代 SenseVoice 作為中英混說語音引擎，在子程序內執行，並以 VAD 擋門

Status: Accepted（2026-11-24，Owner 定案 OD1=B、OD2 延後到 Stage 0 後、OD8 建議值、OD11 共用；其餘 OD 由主 session 依 Owner 授權採建議值）
Date: 2026-11-24
Traceability: pending（Acceptance ID 前綴為 `QW`；Behavior 14 已完成。QW15、QW27 的 `TaipoQwenHelper` 部分與 Stage 2、3 的 ID 有測試後，才改為強制檢查）
Builds on: Spec 012（語音輸入、60 秒上限、10 秒辨識逾時、空結果不送字）、Spec 030（實驗旗標、Z2、Z7、Z10、Z11、Z13、Z14、`VoicePrivacyLog`）、Spec 031（預覽每 400 ms、8 秒尾段視窗、忙時跳過）、Spec 033（子程序架構、Behavior 3–11、Stage 0 教訓）
Amends（提案，Owner 核准後另行修改原 spec，見 OD10）：Spec 030 Z10 的峰值上限（只對 Qwen 引擎、暫時，見 OD8）；Spec 031 J17、J18、J20 的數字（只對 Qwen 引擎）；Spec 033 Behavior 1、8、13（新增第二個子程序執行檔、協定版本 2 的 `load` 內容）。
Related: `vcore-codeswitch-model-candidates-2026-11-24.md`（下稱「候選報告」）、`vcore-two-stage-routing-sim-2026-11-24.md`（下稱「路由模擬」）、`vcore-diffusion-lm-research-2026-11-24.md`、`vcore-hybrid-asr-feasibility-2026-11-24.md`、`vcore-no-llm-on-device-plan-2026-11-24.md`（下稱「裝置端計畫」）、`vcore-spec033-stage0-report-2026-11-24.md`

## 名詞

- **Qwen3-ASR**：Qwen3-ASR-0.6B 語音辨識模型。結構是 AuT 音訊編碼器（180M 參數）加 Qwen3-0.6B 文字解碼器，逐 token 自迴歸輸出。本 spec 中「Qwen」一律指它。
- **MLX**：Apple 的機器學習框架，在 Apple Silicon 的 GPU（Metal）上執行。Swift 版為 `mlx-swift`。
- **metallib**：Metal shader 編譯後的檔案。MLX 執行時需要它；`swift build` 不會產生，`xcodebuild` 會。
- **`mlx-audio-swift`**：`Blaizzy/mlx-audio-swift`，MIT 授權的 Swift 套件，內建 `Qwen3ASRModel`。
- **VAD（voice activity detection，語音活動偵測）**：判斷每一小段音訊是否有人聲。
- **VAD 擋門**：本 spec 新增的規則。VAD 判定沒有人聲的音訊不送進 Qwen。本 spec 中「擋門」一律指它；路由器的 FIFO 佇列仍稱「路由器閘門」（Spec 030 Z2）。
- **框格（VAD frame）**：VAD 判定的最小單位，20 ms（320 個樣本）。
- **段（chunk）**：送進 Qwen 的一次 `transcribe` 請求的音訊，最長 10 秒（160,000 個樣本）。
- **子程序**：沿用 Spec 033 的定義。本 spec 新增的子程序叫 `TaipoQwenHelper`；Spec 033 的叫 `TaipoVoiceHelper`。
- **強制中文**：載入時把語言固定為 `Chinese`，不讓模型自己判斷語言。
- **MER（mixed error rate，混合錯誤率）**：中文按字、英文按詞計算的錯誤率。本 spec 的 MER 一律是 `MER_s2twp_filler`：假設文字先經 OpenCC `s2twp`，再經 `FillerFilter`。
- **ΔMER**：SenseVoice 的 MER 減候選的 MER。正值代表候選較好。
- **RTF（real-time factor）**：推論耗時除以音訊長度。
- **`phys_footprint`**、**冷啟動**、**熱辨識**、**回收**、**異常結束**：沿用 Spec 033 的定義。
- **parity（一致性）**：Swift 實作與 Python 參考實作在同一批音訊上的 MER 相差多少。

## Intent

Owner 用中英混說輸入時，SenseVoice 常把英文詞拆錯或寫錯。本 spec 把實驗引擎換成 Qwen3-ASR-0.6B（MLX 4-bit），以降低混說的錯誤率。

可觀察結果：
- Owner 在實驗旗標下選用 Qwen 引擎。按住右 Shift 說一句中英混說，放開後送出繁體中文加原本大小寫的英文。
- 沒有說話（靜音或只有雜訊）時，不送出任何字。
- 閒置 120 秒後，Qwen 的子程序結束，它佔用的記憶體歸零。
- 錄音中浮動條照 Spec 031 顯示暫定文字（預覽引擎見 OD1）。
- 失敗時 fail-closed：顯示錯誤，不送字，不改用其他引擎。

低記憶體是 Taipo 的核心賣點。Qwen 的峰值高於 Spec 030 Z10 的 850 MB，所以本 spec 只暫時放寬上限，並寫明何時重新審查（OD8）。

## Evidence

每一項只在這裡寫一次完整條件；後文以「Evidence n」引用。機器全部是 MacBookPro18,3（M1 Pro，32 GiB），macOS 26.3。除非另外註明，數字都是 1 輪量測。

1. **準確度：MLX 4-bit 強制中文勝過 SenseVoice（實測）**。候選報告 §9.3。
   - 條件：Python `mlx-qwen3-asr 0.4.4`、`mlx 0.32.4`（Metal）；權重 `moona3k/mlx-qwen3-asr-0.6b-4bit` snapshot `4c59c533…`（本機快取）；fp16 compute。計分 `taipo-asr score --tier public_tier1`，paired bootstrap 10,000 次、seed 2026。計分時 HEAD `a825fd2`（dirty）。時間 2026-11-24 00:15:23Z–00:20:24Z。1 分鐘 load average 24.74–68.93。
   - `ascend_mixed`（n=350）：SenseVoice 15.69% → Qwen 12.58%，ΔMER +3.11 pp，95% CI [+1.75, +4.45]。
   - `ascend_test`（n=350）：17.35% → 14.08%，ΔMER +3.27 pp，CI [+1.27, +5.13]。
   - `common_voice_zh_tw`（n=300）：8.88% → 7.73%，ΔMER +1.16 pp，CI [−0.18, +2.45]。CI 含 0，只能說「不輸」。
   - auto 語言模式：`ascend_test` 12.61%（比強制中文好，推論是純英文句的關係）；`common_voice_zh_tw` 退步 −3.64 pp（18 句空輸出、27 句判成粵語）。
   - **限制：本 spec 所有 Qwen 數字都來自 Python 參考實作與 moona3k 權重。目前沒有任何 Swift（`mlx-audio-swift`）或 mlx-community 權重的量測。**Stage 0 的 parity 是第一道關卡。
2. **錯誤類別（實測，條件同 Evidence 1）**：`ascend_mixed` 的英文詞錯誤（`en_term_oov_or_split`）從 353 降到 214；插入錯誤從 134 增到 171。
3. **int8 sherpa-onnx 版本記憶體太大（實測）**。候選報告 §10。條件：PyPI `sherpa-onnx 2.0.3`，CPU 4 threads；HEAD `2a228d9`；2026-11-24 01:18:32Z–01:39:01Z；load 5.42–39.90。
   - MER（強制中文）：13.78%／15.26%／6.66%。兩個 ASCEND 資料集比 MLX 4-bit 差約 1.2 pp。
   - 載入後常駐 1.09 GB；整個資料集跑完峰值 1.90–2.13 GB；60 秒音訊超過 decoder `max_total_len` 512，輸出只剩 2 個字，峰值 3.00 GB。
4. **MLX 4-bit 延遲與記憶體（實測，條件同 Evidence 1，延遲只能當上限）**。候選報告 §9.5。
   - 強制中文：每句 `transcribe()` p50 0.103–0.148 s、p95 0.151–0.400 s；RTF 0.027–0.052（含 auto 模式為 0.027–0.052）。
   - 強制中文：`phys_footprint` 峰值 1,164.1–1,192.6 MB（含 auto 模式為 1,146.5–1,192.6 MB；`proc_pid_rusage` 與 `/usr/bin/time -l` 一致）。這是 Python 單一程序的數字。SenseVoice 對照 656.2–683.5 MB。
5. **切段 ≤ 10 秒：MER 不變、峰值下降（實測）**。候選報告 §11.4。
   - 條件：同 Evidence 1 的 runtime 與權重；計分 binary sha256 前綴 `ec7d4d809b7f2133`，HEAD `59ae41e`；2026-11-24 02:06:03Z–02:38:08Z；load 7.90–15.81。
   - 樣本：`ascend_mixed` 依序串接成 23 組，每組 60.0–68.5 秒。這是新組成、沒有 manifest 的資料，n=23。
   - 整段（內建 ≤ 30 秒切段）MER 11.31%；先切成 ≤ 10 秒（平均每組 10.1 段）11.39%，Δ −0.08 pp，CI [−1.61, +1.68]。
   - `phys_footprint` 峰值 1,486.2 MB → 1,197.3 MB；每組平均耗時 2.51 s → 2.05 s。
   - 切點多出少量插入錯誤（110 → 125）。各段文字以空格串接；這個串接法在中文字之間是錯的，本 spec 不沿用（Behavior 7）。
6. **冷啟動（實測，上限值）**。候選報告 §11.5。條件同 Evidence 5（候選報告 §11.3）。`ascmix_0011`（4.86 s），新程序連跑 3 次，這段期間 load 15.0–15.8，模型檔已在 page cache：
   - 模型載入 0.48／0.23／0.23 s；第一次解碼 0.35／0.24／0.30 s；載入加第一次結果 0.83／0.46／0.53 s；峰值 1,118.0–1,119.7 MB。
7. **同程序卸載不歸還記憶體（實測）**。候選報告 §11.6。條件同 Evidence 5。同一個程序內 16 次「載入 → 解碼 → 卸載」：起點 34.6 MB；卸載後 364.6–668.8 MB；MLX `get_active_memory` 14,748 B、`get_cache_memory` 0 B。和 Spec 033 Evidence 1（SenseVoice）相同：要歸還記憶體，只能結束程序。
8. **無語音也會出字（實測，合成訊號）**。候選報告 §11.7。條件同 Evidence 5，每種訊號 1 次。強制中文時，10 秒數位靜音、−60 dBFS 白雜訊、−40 dBFS 白雜訊都輸出 1 個中文字。auto 模式在數位靜音時輸出 1 個英文詞。
9. **英文大小寫與中文字形（實測，統計 Evidence 1 的輸出）**。候選報告 §11.8。條件同 Evidence 1；統計是對已存輸出的確定性計算。
   - Qwen 輸出大小寫混合的英文（`ascend_mixed`：全小寫 496、首字大寫 197、全大寫 72、其他 9）。SenseVoice 一律全大寫（780）。所以 Spec 030 Z14 的「全部轉小寫」只適用 SenseVoice；套在 Qwen 上會把縮寫（例如 API）改壞（推論）。
   - 「只出現在簡體」的中文字比例：Qwen 在 `common_voice_zh_tw` 3.7%、`ascend_mixed` 28.2%；SenseVoice 31.2%、28.0%。Qwen 的字形跟著口音走，所以 OpenCC `s2twp` 仍需要。
   - `s2twp` 套在已是繁體的文字上會不會誤改，沒有單獨驗證。Evidence 1 的 MER 已包含 `s2twp`，所以誤改的影響已經算在 7.73% 裡（推論）。
10. **Swift 實作與相依衝突（文件＋本機讀檔）**。候選報告 §11.2；本機讀取 2026-11-24。
    - `mlx-audio-swift` v0.2.1（2026-11-19，MIT）內建 `Qwen3ASRModel`，宣告 macOS 14、iOS 17。要求 `mlx-swift ≥ 0.33.0`、`swift-transformers ≥ 1.4.0`。2026-10-19 起不依賴 `MLXLMCommon`／`MLXLLM`。
    - Taipo `Package.resolved`：`mlx-swift` 0.32.3、`swift-transformers` 1.3.5、`mlx-swift-lm` 3.32.3（`Package.swift` 以 `exact:` 釘住）。
    - 本機 `.build/checkouts/mlx-swift-lm/Package.swift` 要求 `mlx-swift` `.upToNextMinor(from: "0.32.3")`。所以在同一個 SwiftPM 套件內把 `mlx-swift` 升到 0.33，必須連 `mlx-swift-lm` 一起升；這會動到 Spec 004 的 decision model `ClefMini`（`TaipoDecision`）。
    - 權重：`mlx-audio-swift` 載入 `mlx-community/Qwen3-ASR-0.6B-4bit`（708 MB）。本機快取的 moona3k 檔（517 MB）把量化設定放在 `quantization_config.json`（audio tower 8-bit），推論不能直接載入。
    - 另一個 Swift 實作 `soniqo/speech-swift`（Apache-2.0）把 `mlx-swift-lm` 釘在 3.31.4，相依很多。自己移植 Python 版約 4,250 行。
11. **授權（文件）**。候選報告 §1。Qwen3-ASR 是 Apache-2.0；`mlx-audio-swift` 是 MIT。現用的 SenseVoice-Small 受 FunASR `MODEL_LICENSE` 約束，商用是否可行不確定。
12. **兩段式路由（實測＋推論）**。路由模擬第 1 輪。條件：`.build/release/taipo-asr score`（sha256 前 16 碼 `23fe80cf49bce7b9`），HEAD `b759b78`（dirty），2026-11-24 10:11:17–10:12:29 CST，load 11.61。
    - 規則：SenseVoice 的最低 token 後驗機率低就送 Qwen。
    - `ascend_mixed`「規則・排序」送 30%：MER 13.68%，保留 64% 的增益。這需要整批排序，部署時做不到，只是上限曲線。
    - 可部署的「tune 門檻」名目 30%：實際送出 52%（181 句），MER 13.10%，保留 83% 的增益。
    - 路由模擬沒有量記憶體與延遲。推論：任何一句被送去 Qwen 時 Qwen 都要已載入，所以峰值至少等於 all-Qwen；兩個模型同時載入時更高。
    - 路由模擬把兩段式路由稱為「未來 Spec 034」。本 spec 改為全部送 Qwen；兩段式路由見 OD2。
13. **其他路線還不能用（文件＋推論）**。
    - 擴散 LM：找不到 ≤ 500 MB、支援中文、可在 MLX 上用的現成模型；研究建議短期不追（`vcore-diffusion-lm-research-2026-11-24.md` 五行結論 5）。
    - CTC 預覽：「凍結 Qwen 編碼器＋CTC 頭」要先訓練，沒有公開結果（`vcore-hybrid-asr-feasibility-2026-11-24.md` 五行結論 2）。可下載的 CTC 候選（FireRedASR2 CTC int8 520,516,278 B、Zipformer zh-en int8 136,902,463 B）的混說 MER 未知（候選報告 §10.7）。
14. **Spec 033 子程序架構可沿用（實測＋文件）**。
    - Stage 0 第 2 輪條件 1–6 全部通過；Stage 1 已實作框協定、子程序、假子程序與 C1–C16、C23 測試（`vcore-spec033-stage1-report-2026-11-24.md`）；Stage 2 進行中。
    - Stage 0 教訓：先佔住 fd 0–2 再建立監看執行緒；只有 `getppid()` 改變或事件帶 `NOTE_EXIT` 時才結束子程序。
    - `scripts/install-ime.sh` 以 `swift build` 建置 `TaipoVoiceHelper`（不需要 Metal）；同一個 script 第 3–4 行寫明 MLX 的 Metal shader 需要 `xcodebuild`。
    - 由 ad-hoc 簽章的輸入法程序啟動的子程序能否使用 Metal，沒有驗證。
15. **預覽成本（實測＋推論）**。SenseVoice 8 秒視窗單次預覽 141–163 ms（Spec 031 Evidence，commit `ba3e718`）。Qwen 以 Evidence 4 的 RTF 0.027–0.052 推算，8 秒視窗約 0.22–0.42 s，接近 0.4 秒的預覽間隔（推論）。定稿會排在在途預覽之後（Spec 031 Behavior 8），所以預覽太慢會拖慢定稿。
16. **程式碼現況（讀程式碼，HEAD `51217b2`）**。
    - Z14 的小寫規則（`SenseVoiceCasing`）與紀錄標籤 `.senseVoice` 都在 `Sources/TaipoVoice/SenseVoiceRecognizer.swift` 內。所以 Qwen 不能只在 `BackendFactory` 換一個 backend，否則會繼承小寫規則與錯誤的標籤。
    - `Sources/TaipoVoice/VoiceRecognizerRouter.swift` 只有 `breeze` 與 `senseVoice` 兩個欄位。
    - `Sources/TaipoIME/VoiceExperimentalSettings.swift` 的 `VoiceEngine` 有 `senseVoice = "sensevoice-int8"`。
    - `Sources/TaipoDecision/ClefMini.swift` 把 MLX buffer cache 上限設為 32 MB（Spec 004 D17）。
17. **iOS 與跨平台（推論＋Owner 決定）**。裝置端計畫：
    - iOS App 不能啟動子程序（推論，需查證）；鍵盤擴充記憶體上限約 50–70 MB（社群實測）。
    - Owner 於 2026-11-24 選定共用核心用 Rust。MLX 只能在 Apple 平台上執行。
18. **Owner 限制（任務說明，2026-11-24）**：低記憶體是核心賣點，上限只能暫時放寬；這是商業產品；偏好 Apache-2.0 或 MIT 授權。

## Example

以下只用數字。時間軸是**示意**，不是輸入法紀錄；依 Spec 012、030 的隱私規則，本 spec 不收錄辨識文字。標「示意」的字串是人造的，不是轉錄結果。

音訊大小（計算，16 kHz mono float32，每個樣本 4 位元組）：

| 音訊 | 樣本數 | 位元組 | VAD 框格數 |
| --- | --- | --- | --- |
| 0.8 秒（第一次預覽，I_Q = 800 ms） | 12,800 | 51,200 | 40 |
| 4.86 秒（`ascmix_0011`） | 77,760 | 311,040 | 243 |
| 10 秒（一段的上限） | 160,000 | 640,000 | 500 |
| 60 秒（Spec 012 上限） | 960,000 | 3,840,000 | 3,000 |

情境 A：一句 4.86 秒的公開語料（`ascmix_0011`），子程序不存在。

| 時間 | 事件 | 數字來源 |
| --- | --- | --- |
| 0.00 s | 按住右 Shift，錄音開始 | — |
| 0.80 s | 第一次預覽時點（I_Q = 800 ms）：VAD 看到人聲，啟動 `TaipoQwenHelper` 並送 `load`；浮動條顯示「Qwen 載入中…」 | Behavior 11 |
| 約 1.03–1.28 s | 子程序回報 `ready`（模型載入 0.23–0.48 s） | Evidence 6 |
| 約 1.27–1.63 s | 第一次預覽結果（第一次解碼 0.24–0.35 s）；第一個暫定文字取代提示（`ready` 時提示不消失） | Evidence 6、Behavior 11 |
| 4.86 s | 放開；整句 77,760 樣本不到 10 秒，所以只有 1 段 | Behavior 6 |
| 約 5.0–5.3 s | 熱辨識回傳（每句 p95 ≤ 0.400 s，高負載上限）；經 `s2twp`、`FillerFilter`，送字 | Evidence 4 |
| 期間 | 子程序峰值約 1.12 GB（Python 單一程序參考值）；輸入法程序的基準另計，尚未量測 | Evidence 6 |
| 放開後 120 s | 閒置：結束並回收子程序；子程序記憶體歸零 | Spec 033 Behavior 3 |

情境 B：60 秒錄音（960,000 樣本）。切段後約 10 段，每段 ≤ 160,000 樣本（Evidence 5 平均 10.1 段）。各段依序送出，一次只有一個在途。Python 參考值：每組平均 2.05 s，峰值 1,197.3 MB。

情境 C：按住右 Shift 10 秒但沒有說話（合成數位靜音，Evidence 8）。

| 做法 | 送出的請求 | 結果 |
| --- | --- | --- |
| 沒有擋門 | 1 段 160,000 樣本 | 插入 1 個中文字（Evidence 8） |
| 有擋門（本 spec） | 0 段；子程序不啟動 | 不送字（Spec 012 空結果規則） |

情境 D：段與段的接合（示意）。左段結尾「用」、右段開頭「Kubernetes」：中英交界，不加空格。左段結尾「API」、右段開頭「Gateway」：兩邊都是 ASCII 英數字，加一個空格。

## Force Analysis

Context：Spec 030 的實驗引擎、Spec 031 的預覽、Spec 033 的子程序、iOS 與 Rust 跨平台計畫。

| ID | Force | 來源 | 類型 | 需 Owner |
| --- | --- | --- | --- | --- |
| FQ1 | 中英混說的錯誤率要明顯低於 SenseVoice。 | Evidence 1、2 | 品質 | — |
| FQ2 | 低記憶體是核心賣點；放寬 850 MB 只能暫時，並寫明何時重審。 | Evidence 18；Spec 030 Z10 | 硬限制 | 是（OD8） |
| FQ3 | 閒置後要真的歸還記憶體，所以 Qwen 必須在可結束的子程序內。 | Evidence 7；Spec 033 FC1 | 硬限制 | — |
| FQ4 | 失敗 fail-closed：顯示錯誤、不送字、不改用其他引擎、不送部分文字。 | Spec 030 Z7 | 硬限制 | — |
| FQ5 | 任何時刻最多一個語音模型在記憶體；路由器閘門語意不變。（Stage 5：只為選字啟動、沒有 audio encoder 的 Qwen 子程序不算語音模型，見 D1。） | Spec 030 FC2、Z2；Spec 031 Behavior 8 | 硬限制 | — |
| FQ6 | 沒有人聲時不送字。 | Evidence 8 | 硬限制 | — |
| FQ7 | 預覽要及時，又不能拖慢定稿或吃掉太多 GPU。 | Evidence 15；Spec 031 J17–J20 | 品質 | 是（OD1、OD8） |
| FQ8 | 定稿延遲維持 Spec 030 Z11 的水準。 | Spec 030 Z11 | 品質 | 是（OD8） |
| FQ9 | 辨識文字與音訊不寫入 log、檔案或命令列；音訊只在記憶體。 | Spec 012；Spec 033 FC8、FC9 | 硬限制 | — |
| FQ10 | 可商用，偏好 Apache-2.0 或 MIT。 | Evidence 11、18 | 硬限制 | — |
| FQ11 | 不下載未核准的模型、函式庫或套件。 | Owner 規則 | 硬限制 | 是（OD4、OD5、OD6） |
| FQ12 | 現有 `ClefMini` decision model 不能退化。 | Evidence 10 | 硬限制 | 是（OD6） |
| FQ13 | 共用核心走 Rust；MLX 只在 Apple 平台。與平台無關的邏輯要能移植。 | Evidence 17 | 假設 | — |
| FQ14 | iOS 不能啟動子程序。 | Evidence 17 | 假設 | 是（OD9） |
| FQ15 | CI 沒有模型，單元測試仍要測到擋門、切段、接合與子程序失敗。 | `docs/process/workflow.md` | 品質 | — |
| FQ16 | 輸出繁體；英文保留 Qwen 的大小寫。 | Evidence 9；Spec 030 OD1 | 品質 | — |
| FQ17 | ad-hoc 簽章、不加權限、不加 launchd 設定；Metal 在子程序內可用尚未驗證。 | Spec 033 FC12；Evidence 14 | 硬限制 | — |

衝突：
- FQ1 對 FQ2：Qwen 峰值約 1.20 GB（Evidence 5），高於 850 MB。本 spec 以暫時例外加重審條件處理（OD8）。
- FQ7 對 FQ5：「SenseVoice 預覽＋Qwen 定稿」要兩個模型同時在記憶體；「Qwen 預覽」每 0.4 秒佔用 GPU 0.22–0.42 s（推論）。見 OD1。
- FQ12 對採用 `mlx-audio-swift`：同一個 SwiftPM 套件內升版會動到 `ClefMini`。子程序是獨立執行檔，可以放在獨立的 SwiftPM 套件裡（OD6）。
- FQ13 對採用 MLX：MLX 綁 Apple。緩解：輸入法程序只依賴「samples → text」；擋門、切段、接合寫成不碰 OS API 的純邏輯，日後可移到 Rust。

Problem：在不改路由器閘門語意、不改按鍵與浮動條行為的前提下，把實驗引擎換成 Qwen。閒置時要歸還記憶體；無語音時不出字；失敗時 fail-closed；記憶體上限的放寬要有期限；現有 decision model 不能退化。

### Solution Space

| 方案 | 說明 | 滿足 | 取捨／變差 | 判定 |
| --- | --- | --- | --- | --- |
| S0 空設計 | 維持 SenseVoice。 | FQ2–FQ17 | FQ1 不滿足（Evidence 1）；FQ10 授權不確定（Evidence 11） | 否決 |
| S1 Qwen int8 放進 Spec 033 的 `TaipoVoiceHelper` | 沿用 sherpa-onnx v2.0.3，不加相依。 | FQ3–FQ6、FQ12 | FQ2：峰值 1.90–2.13 GB，60 秒會截斷（Evidence 3）；ASCEND 比 MLX 差約 1.2 pp | 否決 |
| S2 Qwen MLX 在輸入法程序內 | 不需要子程序。 | FQ1 | FQ3：卸載後殘留 0.36–0.67 GB（Evidence 7）；FQ12：同套件升版 | 否決 |
| **S3 Qwen MLX 4-bit 在新子程序 `TaipoQwenHelper`（獨立 SwiftPM 套件，用 `mlx-audio-swift`），擋門與切段在輸入法程序（建議）** | 沿用 Spec 033 的生命週期與框協定。 | FQ1、FQ3–FQ6、FQ9–FQ16 | FQ2 要暫時例外；FQ17 Metal 要 Stage 0 驗證；建置要 `xcodebuild` | **採用** |
| S4 兩段式路由 | SenseVoice 先辨識，低信心句再送 Qwen。 | FQ1（部署版保留 83% 增益，送出 52%） | FQ2：峰值至少等於 all-Qwen（推論）；FQ5：兩個模型；複雜度高；路由比例會漂移（Evidence 12） | 延後（OD2） |
| S5 自己把 Python 版移植到 Swift | 約 4,250 行。 | 同 S3 | 成本高；只在 `mlx-audio-swift` 不能用時才考慮 | 備案 |
| S6 `soniqo/speech-swift` | Apache-2.0。 | FQ10 | 釘住 `mlx-swift-lm` 3.31.4、相依多（Evidence 10） | 否決 |
| S7 子程序收整段音訊、自己切段 | 輸入法程序較簡單。 | FQ3 | FQ15：切段邏輯只能在真子程序裡測；FQ13：綁在 MLX 程序內；單一請求耗時隨長度增加 | 否決 |
| S8 CTC 或擴散 LM | 平行解碼，預覽便宜。 | FQ7 | 要先訓練或下載，MER 未知（Evidence 13） | Non-goal |

Pattern：S3 是「可拋棄的工作程序」（沿用 Spec 033）加上「模型前的便宜守門」：先用幾乎不花成本的訊號（能量）擋掉不需要昂貴模型的輸入。

## Simplification Review

1. **質疑需求**
   - 子程序：FQ3。Evidence 7 證明同程序卸載無效。
   - VAD 擋門：FQ6。Evidence 8 證明沒有它就會出字。
   - 切段：FQ2。Evidence 5 證明切段讓峰值下降約 0.29 GB，MER 不變。
   - 新的辨識器類別：Evidence 16。小寫規則與紀錄標籤在 `SenseVoiceRecognizer` 內。
   - 接合規則：Evidence 5 的空格串接在中文字之間是錯的。
2. **刪除**
   - 刪除 auto 語言偵測：強制中文（OD3）。
   - 刪除 Qwen 的英文小寫：Z14 只留給 SenseVoice。
   - 刪除兩段式路由：延後（OD2）。
   - 刪除 VAD 模型：先用能量判斷（OD4），不下載。
   - 刪除錄音中先定稿已完成的段：放開後才切段與辨識（Non-goals）。可以之後再做。
   - 刪除 Qwen 的串流 API：沿用 Spec 031 的「快照 → 整段辨識」。
3. **簡化**
   - 子程序沿用 Spec 033 的生命週期、逾時、孤兒與隱私規則，只改 `load` 的內容。
   - 輸入法程序側沿用「16 kHz mono `[Float]` → `String`」。
   - 段依序送出，一次一個在途；不做平行。
   - 任一段失敗就整句失敗，不拼部分結果。
4. **縮短驗證週期**
   - 擋門、切段、接合是純函式，以 case file 在 CI 上測，不需要模型。
   - 子程序失敗以 Spec 033 的假子程序測。
   - Stage 0 先在 scratchpad 量 Swift parity、Metal、記憶體與預覽成本，再寫正式程式。
5. **自動化**：Budget 以 `taipo-asr-preview` 的子程序模式加 Qwen 引擎重播 Tier 1 公開 WAV。

## Behavior

1. **引擎與選擇**（FQ1、FQ5）：
   - `VoiceEngine` 新增一個值（暫名 `qwen3ASR`，raw value `qwen3-asr-0.6b-mlx4`），只在 Spec 030 的實驗旗標下可選。
   - Breeze 仍是預設引擎。SenseVoice 是否保留由 OD2 決定。
2. **替換點**（FQ5、FQ16；Evidence 16）：
   - 新增一個 `ManagedSpeechRecognizer` 實作（暫名 `Qwen3ASRRecognizer`）。它不繼承 `SenseVoiceRecognizer` 的小寫規則與紀錄標籤。
   - `VoiceRecognizerRouter` 從兩個引擎擴充為三個。路由器閘門、預覽准入與 `.skipped` 語意照 Spec 030 Z2、Spec 031 Behavior 8，不變。
   - 切換引擎時，路由器先對所有其他引擎 `unloadAndWait()`，再載入選用的引擎。任何時刻最多一個語音模型在記憶體，也最多一個子程序存在。Stage 5（D1）修訂：選字可以在另一個引擎的語音模型存在時啟動 Qwen 子程序（沒有 audio encoder），所以「最多一個子程序」改為「每種子程序最多一個」；語音請求的互斥不變。
3. **子程序**（FQ3、FQ17；OD7）：
   - Qwen 在 `Taipo.app/Contents/Helpers/TaipoQwenHelper` 內載入與辨識。輸入法程序不連結 MLX 的 Qwen 程式碼。
   - Spec 033 Behavior 3–11 全部照用：按需啟動、閒置 N = 120 秒、`unloadAndWait()` 等到回收、異常結束後只有定稿重啟、孤兒上限 1 秒、每個請求 T = 10 秒、`F_SETNOSIGPIPE`、子程序不寫 log。
   - 子程序在載入模型前設定 MLX buffer cache 上限（數值由 Stage 0 量測決定；`ClefMini` 用 32 MB，Evidence 16）。
4. **協定版本 2**（FQ9；Amends Spec 033 Behavior 8）：
   - 框的標頭、`transcribe` 請求與 `ready`、`text` 回應不變。
   - 版本 2 的 `load` 內容：模型目錄、語言（`Chinese`）、MLX cache 上限。不帶 dylib 路徑。
   - `error` 代碼新增「GPU 不可用」。仍不帶自由文字。
   - 共用的協定 target 同時支援兩個版本。版本 1 的 `load` 是 Spec 033 的 SenseVoice 內容，只給 `TaipoVoiceHelper`；版本 2 只給 `TaipoQwenHelper`。輸入法程序依引擎選用版本。
   - 子程序收到不是自己版本的框，或輸入法程序收到版本不符的回應，都視為協定錯誤（Spec 033 Behavior 8）。
5. **VAD 擋門**（FQ6、FQ15；OD4；Owner 2026-11-24 採用 Stage 0 第 2 輪的 v2 規則，見「Stage 0 結果與 Owner 決定」）：
   - 輸入法程序以 20 ms 框格（320 個樣本）判定人聲。框格能量 = 10·log10（樣本平方的平均 ＋ 10⁻¹²），單位 dBFS。不足一個框格的尾端樣本不參與判定。
   - 雜訊底 = 整段錄音框格能量的第 10 百分位（nearest-rank）。
   - 錄音 ≥ 50 個框格（1.0 秒）：框格能量高於「雜訊底 ＋ 10 dB」，且高於 −50 dBFS，算作人聲。
   - 錄音 < 50 個框格：框格能量高於 −50 dBFS 就算人聲。但整段「最大框格能量 − 雜訊底」< 6 dB 時，整段沒有人聲。
   - 需要的人聲框格數 = min(8, max(1, ⌈框格數 ÷ 2⌉))。最短語音長度 150 ms 向上取整為 8 個框格，實際是 160 ms。沒有延續時間（hangover）。
   - 定稿：人聲框格數少於需要的數量時，不送任何請求，不啟動子程序。結果為空，照 Spec 012 不送字。
   - 定稿：只保留「第一個人聲框格前 200 ms」到「最後一個人聲框格後 200 ms」，其餘裁掉；不越過錄音兩端。
   - 預覽：尾段視窗依同一規則判定。沒有人聲時不送預覽請求，浮動條保留上一個暫定文字。
6. **切段**（FQ2；Evidence 5）：
   - 每段最長 10 秒（160,000 樣本）。
   - 從段的開頭算起 5–10 秒之間，選能量最低的非人聲框格作切點。沒有非人聲框格時，在 10 秒處硬切。
   - 沒有人聲的段不送出。
   - 切段只依賴樣本本身，同一段音訊永遠切出同樣的段（純函式）。
7. **接合**（FQ16；Evidence 5）：各段文字依序串接。左段最後一個字元與右段第一個字元都是 ASCII 字母或數字時，中間加一個 ASCII 空格；其他情況直接相連。
8. **定稿流程與失敗**（FQ4、FQ8）：
   - 路由器收到一次定稿請求。`Qwen3ASRRecognizer` 依序送出各段，一次只有一個在途。
   - 任一段失敗（錯誤、逾時、子程序異常結束）時，整句失敗：不回傳部分文字，`VoiceSession` 照 Spec 030 Z7 顯示錯誤 2 秒、不送字、不改用其他引擎。
   - 每段受 Spec 033 的 T = 10 秒限制。
   - 整句預算 B = T ＋ 5 秒 × (段數 − 1)（Owner 決定，2026-11-25）。0 或 1 段 = 10 秒，2 段 = 15 秒，6 段 = 35 秒。所有段共用 B，從 `Qwen3ASRRecognizer.transcribe` 開始算；冷啟動照 Spec 033 算在 B 內。
   - `VoiceSession` 的辨識逾時等於所選辨識器對同一段樣本算出的 B（`SpeechRecognizer.recognitionTimeout(for:)`）。Breeze 與 SenseVoice 仍是 Spec 012 的 10 秒。路由器與每個包裝層都要轉傳。外層從放開開始算，內層從路由器取得 gate 後開始算，兩者差一個 gate 等待；這個差在 2026-11-25 前的 10 秒／10 秒配對就有。
   - 段數不只由長度決定：切點最早在 5 秒，所以 60 秒錄音最多約 12 段，B 最多約 65 秒（推論，依 QW4 `window-lower-bound-5.00s`）。只有全部硬切時，60 秒才是 6 段、35 秒。
   - 所有段都回傳空文字時，結果為空，不送字。
9. **語言**（FQ1；OD3）：`load` 一律帶 `Chinese`。代價：純英文句較差（Evidence 1：`ascend_test` 強制中文 14.08%，auto 12.61%）。
10. **文字後處理**（FQ16）：
    - `traditionalTW`：OpenCC `s2twp`；詞典不可用時照 Spec 030 Z13 fail-closed。`simplifiedCN`：不轉換。
    - 不做 Spec 030 Z14 的小寫轉換。SenseVoice 的 Z14 不變。
    - 最後經 `FillerFilter.clean`。
11. **預覽**（FQ7；OD1）：
    - 依 OD1 建議，預覽與定稿都用 Qwen，走同一個子程序。
    - 預覽間隔 I_Q（OD8 建議 800 ms），尾段視窗 W = 8 秒（Spec 031），先經 Behavior 5 的擋門。
    - Spec 031 Behavior 3、7、8 與 J11 照舊：最多一個在途、忙時跳過、過期結果丟棄、失敗時保留上一個暫定文字。
    - 載入提示（2026-11-25 Owner 決定；QW32）：Amends Spec 031 Behavior 5「暫定文字為空時只有波形」（只在這次錄音中 Qwen 冷啟動後、第一個暫定文字之前）。錄音中選用 Qwen，而且這次錄音中子程序曾經冷啟動（錄音開始後才開始啟動，或畫浮動條時正在啟動、還沒回 `ready`），這次錄音還沒有暫定文字時，浮動條的文字顯示「Qwen 載入中…」（結尾是一個 U+2026）。2026-11-25 主 session 決定：`ready` 後提示不消失，一直顯示到第一個暫定文字出現（預覽結果清理後是空字串時不算，提示繼續顯示；第一個暫定文字之後，提示不再出現），因為新路徑的第一次解碼可能很久（驗證 N1 量到 4,548.1 ms），`ready` 時就拿掉提示會讓浮動條又變空白。錄音結束時（放開、Esc、其他按鍵、✕、失焦），提示消失；預覽失敗（啟動失敗或解碼失敗）時提示也消失，定稿的錯誤照舊顯示在浮動條。錄音開始前子程序已經 `ready`（熱的子程序）時，這次錄音不顯示提示。提示不是暫定文字：不送進 app、不寫紀錄（不加 QW27 的欄位）。不為提示預先啟動子程序（閒置記憶體不變）。只有 Qwen 會顯示；SenseVoice、Breeze 不顯示。浮動條寬度在一次錄音內不縮小（Spec 031 OD8），所以提示的寬度會成為這次錄音的最小寬度。
12. **記憶體量測定義**（FQ2）：照 Spec 033 Behavior 12：同一時刻輸入法程序與子程序的 `phys_footprint` 相加，子程序不存在時以 0 計。上限見 OD8。
13. **紀錄與隱私**（FQ9）：
    - 紀錄標籤為 `qwen3-asr-0.6b-mlx4`。子程序生命週期照 Spec 033 的 `helper_launch`、`helper_exit`。
    - 每次定稿新增欄位：段數、擋門結果（`vad=speech` 或 `vad=rejected`）。不記錄辨識文字、音訊、家目錄路徑。
    - 預覽紀錄照 Spec 031 Behavior 11 的摘要，另加擋門跳過次數。
14. **追蹤檢查的前置條件**（FQ15；workflow）：`taipo-dev check-traceability` 目前只認一個大寫字母加數字（`[A-Z]\d+`），會靜默略過 `QW`。本 spec 改為強制檢查前，Stage 1 必須：
    - 把正規式擴充為接受兩個字母的前綴。
    - 加一個正向對照：一個沒有測試的 `QW` ID 會讓檢查失敗。
    - 確認其他 spec 的檢查結果不變。
15. **打包與模型位置**（FQ11、FQ17；OD5、OD6）：
    - `scripts/install-ime.sh` 以 `xcodebuild` 建置 `TaipoQwenHelper`（產生 metallib），複製到 `Contents/Helpers/`，先單獨 ad-hoc 簽章，再簽整個 bundle。子程序不啟用 hardened runtime（Spec 033 Behavior 13）。
    - 模型檔放在 `~/Library/Application Support/Taipo/models/` 下的子目錄，不打包進 bundle。模型缺少時顯示可讀錯誤，不改用其他引擎。
    - 本 spec 的起草與 Stage 0–2 不執行 `install-ime.sh`。
16. **共用 LLM 的選字准入**（OD11 方案 C；2026-11-24 Owner 定案）：
    - 同一個 `TaipoQwenHelper` 兼做選字與語音。閒置 120 秒後結束（Behavior 3）。
    - 子程序不存在時：選字不等待，用原本的候選順序，並在背景啟動子程序一次。
    - 子程序啟動中（尚未 `ready`）時：選字不等待，用原本的候選順序，不再啟動第二個。
    - 只有子程序 `ready` 時，選字才交給子程序。
    - 選字請求的協定框、輸入法程序的接線與 decision model 的出處，在 Stage 2 修訂本 spec 時定義。Stage 1 只實作這個准入規則（QW30）。
    - 2026-11-25 修訂：協定框、設定、路由、優先規則與量測定義在「Stage 4」。子程序已 `ready` 但序列 queue 忙碌時，選字也用原本順序（QW35）。

## Stages

前一階段未通過就停止並回報 Owner。

前置條件：Spec 033 Stage 2 已 merge（本 spec 會修改 Spec 033 的協定 target 與路由器）。OD5、OD6 已核准（Stage 0 需要下載套件或權重）。

### Stage 0：最小可行性實測（spec 接受後、寫正式程式前）

- 在 session scratchpad 建立獨立的 SwiftPM 套件，使用 `mlx-audio-swift`，不 commit。
- 輸入：Tier 1 公開語料三個資料集的全集，以及 Evidence 8 的三種合成訊號。不用 `private/`。
- 結果寫成 repo 根目錄的 `vcore-spec034-stage0-report-2026-MM-DD.md`，不含辨識文字。

Stage 0 通過條件（數字為推論建議值，Owner 於 Stage 0 前確認，見 OD8）：

1. **parity**：Swift 實作強制中文的 MER，與 Evidence 1 的 Python 值相差 ≤ 1.0 pp（三個資料集各自判定）。若用 mlx-community 權重，另報與 moona3k 的差。
2. **準確度**：`ascend_mixed`、`ascend_test` 的 ΔMER 95% CI 下界 > 0；`common_voice_zh_tw` 的 ΔMER 95% CI 上界 > 0（不顯著較差）。
3. **Metal 在子程序內可用**：由一個非 GUI 的父程序以 `posix_spawn` 啟動子程序，子程序能載入模型並辨識。
4. **記憶體**：60 秒切段工作量下子程序單獨的峰值 ≤ 1,200 MB（OD8 合計上限 1,300 MB 減去假設的輸入法程序基準 100 MB；基準尚未量測，Stage 2 以 QW20 量）；子程序結束並回收後不存在；16 輪「啟動 → 辨識 → 結束」後父程序 `phys_footprint` 不上升（第 16 輪 ≤ 第 1 輪 ＋ 10 MB）。
5. **預覽成本**：8 秒視窗熱辨識 p50 ≤ 400 ms、p95 ≤ 600 ms（各 50 次，只以 1 分鐘 load ≤ 6 的區塊判定）。不通過時，OD1 改走選項 D。
6. **冷啟動**：啟動到 `ready` p50 ≤ 800 ms、p95 ≤ 1,200 ms（16 次）。
7. **擋門**：Evidence 8 的三種合成訊號都不送出請求；Tier 1 三個資料集 1,000 句中，被擋門整句擋掉的句數為 0。
8. **共用 LLM（OD11，2026-11-24 依方案 C 修訂）**：同一個子程序同時服務選字與語音，閒置 120 秒後結束。(a) Swift 實作以 ASR decoder 只用文字做選字，在 Spec 004 公開決策語料上的正確率與 Qwen3-0.6B 的差，95% CI 下界 ≥ −1.0 pp；一次決定 p95 ≤ 300 ms（Spec 004 D13）。(b) 子程序不存在或尚未 `ready` 時，選字不等待、不阻擋按鍵，改用原本的候選順序；子程序在背景啟動。(c) 閒置結束後子程序不存在，輸入法程序 ≤ 第一次使用前的基準 ＋ 20 MB（同 QW21）。(d) 說話時合計峰值 ≤ 1,300 MB。第 1 輪（`52d50bf`）已量：(a) 通過；常駐方案的閒置 848–854 MB 超過原上限 600 MB，所以改採方案 C。

### Stage 0 結果與 Owner 決定（2026-11-24）

證據：`vcore-spec034-stage0-report-2026-11-24.md`（Round 1、Round 2）。

- 條件 4（記憶體）Round 1、2 都不通過。最好的設定是 `memoryLimit` 900 MB、cache 0、每段後清 cache、10 秒段：60 秒切段工作量 10 輪，最高 1,204.1 MB。逐句辨識整個資料集的工作量，子程序峰值實測最高 1,315.8 MB（`eval`）與 1,410.7 MB（`trimeval`）。
- Owner 決定：Stage 1 照樣開始。理由：Stage 1 是純邏輯，不依賴記憶體峰值。這是「前一階段未通過就停止」的例外，只適用 Stage 1。
- 記憶體根因調查同時進行。上限在出貨時維持硬限制：Stage 3 的 QW20，兩個程序合計 ≤ 1,300 MB。
- 輸入法程序基準：Spec 033 Stage 3 實測，不載入 decision model 時 32–53 MB。條件 4 與 OD8 假設的 100 MB 是推論值，不是實測值。
- 條件 7（擋門）：Owner 採用 Round 2 的 v2 規則（Behavior 5）。最短語音 150 ms，實際 8 個框格（160 ms）。QW18 改用這個邊界。
- 條件 8（共用 LLM）：Owner 採用方案 C（OD11）。方案 C 的 (b) 准入規則是 Behavior 16、QW30；(c) 閒置記憶體是 QW31；(d) 說話時峰值沿用 QW20。

### Stage 1：純邏輯、協定版本 2 與路由器（單元測試）

實作 Behavior 1、2、4–11、13、14、16 的程式（Behavior 11 的預覽以假子程序測），以及 QW1–QW18、QW27、QW30 的測試。新增 case file。不碰打包。

#### Stage 1 實作紀錄（2026-11-24）

採用的解讀：

- 擋門參數以 Stage 0 報告 Round 2 的 `QParent` 為準：20 ms 音框、第 10 百分位（nearest-rank）底噪、`1e-12` 能量下限、同分取最早音框、在選定音框中點切開。
- QW18 的 7 框擋下、8 框送出，只在音框數 ≥ 15 時成立；更短的錄音由「至少一半音框」規則決定。
- 160,001 個樣本只送 1 次。理由（2026-11-24 更正）：修剪後長度仍是 160,001；切段在 160,000 硬切，剩下的 1 個樣本不足一個完整框格，沒有人聲框格，所以不送。
- 一次定稿的所有分段共用一個 T 的預算。2026-11-25 更正（Owner 決定）：共用的預算改為 B = T ＋ 5 秒 × (段數 − 1)，見 Behavior 8。
- `s2twp` 只對合併後的文字跑一次。
- 預覽先擋門；通過後送整個尾端視窗，不修剪、不分段。
- MLX 快取上限暫定 32 MB（`Qwen3ASRRecognizer.defaultCacheLimitBytes`）。Stage 2 改用 Stage 0 Round 3 的設定 G：子程序設 `memoryLimit` 800 MB、cache 上限 1,000 MB（2026-11-24 主 session 決定）。cache 0 或 32 MB 會讓 MLX 帳外的 Metal 緩衝區變多（Round 3：cache 0 最多多 494 MB）。Stage 2 以設定 G 重量條件 5 的預覽成本（QW24）與條件 8 的選字延遲。不帶入「prefill 不算 logits」的函式庫修改，除非 QW20 餘裕不夠。
- 引擎選擇鍵是 `voiceExperimentalEngine`。設定畫面在 Stage 2 加上這個選項。
- 模型目錄必須有 `config.json`、`vocab.json`、`merges.txt`、`tokenizer_config.json` 與至少一個 `.safetensors`。清單取自 `mlx-audio-swift` v0.2.1 的 `Qwen3ASRModel.fromModelDirectory`。2026-11-25 更正：加上 `tokenizer_config.json`（Stage 2 驗證 B1）。

延到 Stage 2：

- 在 IME（`TaipoIMEApp`）接上 Qwen 引擎。
- QW15 與 QW27 中針對 `TaipoQwenHelper` 的部分（共用執行環境、原始碼靜態檢查）。Stage 1 只測了假子程序的部分。
- 透過子程序傳送 Behavior 16 決策請求的協定框。

`Traceability` 維持 pending：QW15、QW27 只完成一半，Stage 2、3 的 ID 也還沒有測試。

#### Stage 1 驗證缺口補測（2026-11-24，Stage 2 開始前）

依 Stage 1 verifier 判決補測。每個新測試都先在對應 mutant 上看過失敗（14 個 mutant 全部被殺，證據在 session scratchpad `stage2-034/failfirst-partA.jsonl`）。

- QW10：錯誤訊息不得含 `/`；新增「模型目錄不存在」（家目錄下不存在的路徑）與「子程序回報缺模型檔」兩個測試；必要檔案清單以字面值測。
- Behavior 9 與 Behavior 3：假子程序記錄版本 2 `load` 的語言與 cache 上限；測試斷言 `language=Chinese cache=1000000000`。
- Behavior 10：詞典不可用時 Qwen 的定稿與預覽都 fail-closed，不啟動子程序。
- QW7：放開前等慢預覽的請求送達子程序，消除時序競爭。8 個 `yes` 加其他 session，1 分鐘 load 117.6–220.7，連跑 30 次全過。
- 失敗紀錄的 `chunks=` 只算已送出的段：模型缺檔或 `load` 失敗為 0。原本一律寫成「已完成段數 ＋ 1」。
- 其他：奇數框格的 ⌈框格數 ÷ 2⌉、雜訊底百分位取整、切點視窗上界兩側、同分取最早、只呼叫 `refresh()` 也回收 Qwen 子程序、錯誤顯示滿 2 秒。
- 沒補的：`qw4Deterministic` 對純函式本來就不會失敗，保留；QW6 的贅詞輸入屬既有 `FillerFilter`，不在本 spec 範圍。
- 既有的 `SenseVoiceFlagTests.swift` Z2 偶發失敗沒有處理（不在本 spec 範圍）。

### Stage 2：子程序套件與量測工具

實作 `TaipoQwenHelper`（Behavior 3、15）、`install-ime.sh` 的變更（不執行），以及 `taipo-asr-preview` 的 Qwen 引擎與 Behavior 12 的合計記憶體量測。量 QW19–QW26、QW29。

#### Stage 2 實作紀錄（2026-11-24／25）

證據：`vcore-spec034-stage2-report-2026-11-24.md`。

採用的做法：

- 子程序是獨立的 SwiftPM 套件 `Packages/TaipoQwenHelper`（OD6 選項 A）。它依賴 `mlx-audio-swift` 0.2.1（exact），解出 `mlx-swift` 0.33.0，與 Stage 0 相同。根套件的 `Package.resolved` 不變。
- 協定 target 以符號連結共用：`Packages/TaipoQwenHelper/Sources/TaipoVoiceHelperProtocol` → `../../../Sources/TaipoVoiceHelperProtocol`。`swift build` 與 `xcodebuild` 都能建置。
- `memoryLimit` 是子程序常數 `QwenHelperSettings.memoryLimitBytes = 800_000_000`，不是協定欄位。協定版本 2 的 `load` 只帶 cache 上限，所以 QW8 的 case file 不變。（Stage 5 修訂：`memoryLimit` 改由權重大小計算，見「Stage 5」第 4 項；`load` 多了 audio encoder 位元組。）
- 子程序先設 Metal shader 路徑，再設 `memoryLimit` 與 cache 上限，最後才載入權重（Behavior 3）。
- Shader 用明確路徑 `Contents/Resources/TaipoQwenHelper.metallib`。理由：MLX 會自動搜尋 `Contents/Resources/mlx-swift_Cmlx.bundle`，那是輸入法的 `mlx-swift` 0.32.3 版本。缺這個檔時，子程序回報「找不到執行環境」，不改用別的 shader（實測）。
- `install-ime.sh` 以 `xcodebuild` 建置子程序，複製到 `Contents/Helpers/TaipoQwenHelper`，複製 shader，以 ad-hoc 簽章（不開 hardened runtime），再跑 `check-helper-signature.sh`。本 Stage 沒有執行這個腳本；只在 scratchpad 的副本 app 上演練了簽章與驗證。
- 第一次載入時，`mlx-audio-swift` 0.2.1 會在模型目錄寫入 `tokenizer.json`（4,760,339 B，實測）。模型目錄因此必須可寫。
- 輸入法接上 Qwen：`VoiceState.qwen` 指向 `Contents/Helpers/TaipoQwenHelper`，交給路由器。
- 設定畫面新增「實驗引擎」選項（SenseVoice、Qwen3-ASR-0.6B），寫入 `voiceExperimentalEngine`，並列出缺少的模型檔名。

必要的模型檔（放在 `~/Library/Application Support/Taipo/models/mlx-community-Qwen3-ASR-0.6B-4bit/`）：`config.json`、`vocab.json`、`merges.txt`、`tokenizer_config.json`、`model.safetensors`（708,236,945 B）。授權 Apache-2.0。

量測結果（詳見報告；機器 M1 Pro 32 GiB、macOS 26.3；設定 G；MB = 10^6 B，記憶體數字已由 MiB 換算，見下一節）：

- 通過：QW19（parity 差 +0.13／+0.39／+0.36 pp；條件 2 三個資料集都成立）、QW20（合計保守值最高 1,122.9 MB）、QW21（最多比基準多 13.7 MB）、QW23（冷啟動 p95 415.8 ms；第一次執行最高 383.4 ms）、QW25（擋掉 0 句；三個 ΔMER CI 都含 0）、QW26（證據弱：未轉換的簡體輸出對繁體參考文字一定算錯）、QW29（1,508 列前 5 名逐筆相同）、條件 5（正式子程序，p95 364.9 ms，load ≤ 6）。
- QW22：高 load 的兩輪未通過（60 秒 p95 5,631.5、8,400.7 ms）。第三輪區塊起訖 load ≤ 6：60 秒 p95 2,588.8 ms、5 秒句子 p95 267.7 ms，都通過。60 秒只剩約 400 ms 餘裕。
- QW24：三輪都在門檻內（預覽 p95 933.6–1,179.2 ms；定稿增加 p95 ≤ 59.4 ms）。區塊結束時 load 都超過 6，仍標 PENDING。門檻沒有放寬。
- QW15 後半：真實子程序在父程序被 `kill -9` 後 0.04 s 內不存在（閒置、解碼中各 1 次；正向對照存在）。QW27 後半由子程序原始碼靜態檢查測試補上。
- 子程序自己的峰值最高 1,097.0 MB，高於 `memoryLimit` 800 MB。MLX 的 `memoryLimit` 不是硬上限（推論）。
- 擋門的修剪會改變 Qwen 的字形：`common_voice_zh_tw` 有 136／300 句的輸出不同，開啟時簡體字較多。經 `s2twp` 後 ΔMER −0.58 pp，CI 含 0。

延到 Stage 3 或之後：

- 選字的子程序協定框（Behavior 16 的端對端部分）與 QW31。Stage 2 只用 Stage 0 的探測程式量了選字延遲：p95 127.5 ms（load 3.4–5.1）。探測程式是否套用設定 G 沒有確認。
- QW28（Owner 真機）。
- 在安裝後的輸入法上量 QW20、QW21、QW22。

`Traceability` 維持 pending：QW28、QW31 與選字協定還沒有測試。

#### Stage 2 驗證缺口補修（2026-11-25）

獨立驗證判 Stage 2 FAIL（B1）。本節記錄修正與新規則。

- 必要模型檔加上 `tokenizer_config.json`。缺這個檔時，`mlx-audio-swift` 0.2.1 仍會寫出 `tokenizer.json`，但 `added_tokens` 是 0 個；之後即使補檔，模型仍然不能用（驗證實測：一段 4.86 秒音檔跑了 202 秒）。
- 清單只有一份：`QwenModelFiles.required`（`Sources/TaipoVoiceHelperProtocol/QwenModelFiles.swift`）。輸入法的事前檢查、設定畫面與 `TaipoQwenHelper` 都用它。`TaipoIME` 因此依賴 `TaipoVoiceHelperProtocol`（沒有外部相依）。
- 子程序在呼叫函式庫之前檢查必要檔。缺檔時回「缺少模型檔」，不寫任何檔。輸入法的事前檢查先擋下，錯誤只列檔名（例如 `tokenizer_config.json`），不含路徑。
- `tokenizer.json` 規則：`tokenizer.json` 是函式庫產生的快取。內容的前 4,096 B 去掉空白後含 `"added_tokens":[]` 時，視為壞掉。子程序在載入前刪掉它，函式庫再從 `tokenizer_config.json` 重新產生。刪不掉時回「載入失敗」，不載入壞檔。理由：只看檔案時間不可靠，因為複製檔案可能保留舊的時間；函式庫把 `added_tokens` 寫在檔案開頭 100 B 內。
- 已知缺口：`tokenizer_config.json` 存在但沒有 `added_tokens_decoder` 時，函式庫每次都產生空的 `added_tokens`，子程序每次載入都會重新產生。Qwen3-ASR 的 `tokenizer_config.json` 都有這個欄位，所以不另外處理。
- 設定畫面只在「必要檔齊全且模型目錄可寫」時顯示「已就緒」。目錄不可寫時顯示「模型目錄不可寫入」。輸入法的事前檢查不檢查可寫。目錄不可寫、而且還沒有正確的 `tokenizer.json` 時，子程序回「載入失敗」（fail-closed）。
- 單位：Spec 033、034 的門檻以 MB = 10^6 B 計（例如 `memoryLimit` 800,000,000 B = 800 MB）。`taipo-asr-preview` 原本除以 1,048,576，印出的是 MiB。現在改為除以 1,000,000。本 spec 與 Stage 2 報告的 Stage 2 記憶體數字已乘以 1.048576（推算，不是重量）。Spec 031、033 用同一工具記錄的舊數字沒有改，仍是 MiB。
- 測試：`Tests/TaipoVoiceTests/QwenModelFilesTests.swift`。子程序的行為測試會執行 `xcodebuild` 建置出來的 `TaipoQwenHelper`（沒有建置時跳過）；辨識語言、`GPU.metallib`、寫檔禁令、`install-ime.sh` 的 shader 複製順序與輸入法的引擎選擇，用原始碼靜態檢查。
- Mutation（`dd4e09f`，2026-11-25 02:32–02:44 CST，load 8.6–35.2，MacBookPro18,3）：20 個 mutant 全部被殺。包含驗證存活的 9 個（H3、H4、H5、H10、H13、H16、I3 兩種寫法、M5），以及另外 11 個（H10b、H16b、N1–N9）。H4、H5 改在 `QwenModelFiles.swift` 的 `metallibURL` 上套用。根套件的 mutation 不重建子程序，所以這 20 個都是被單元測試或靜態檢查殺掉的。
- 真模型重放驗證 B1 第 5 步（`440c796` 的子程序，02:48 CST，load 7.9，1 次）：模型目錄有 `tokenizer_config.json` 和壞掉的 `tokenizer.json`（0 個 added tokens，4,752,746 B）。子程序載入成功；`tokenizer.json` 重新產生為 62 個 added tokens、4,760,339 B。3 秒合成訊號的辨識回 2 個字元、4,548.1 ms（新路徑第一次執行，見驗證 N1）。

#### QW32 載入提示紀錄（2026-11-25）

- 做法（2026-11-25 主 session 決定後修改）：`ManagedSpeechRecognizer.isStartingHelper` 與 `helperLaunches`（預設 false、0）。`helperLaunches` 在 `makeBackend` 開始時加 1，與 `isStartingHelper` 用同一個鎖。`VoiceRecognizerRouter.warmUp` 只在選用 Qwen 時回傳 `VoiceWarmUp`（提示、是否啟動中、啟動次數）。`VoiceSession` 在錄音開始時記下啟動次數；畫浮動條時，啟動中或次數變了就記為冷啟動，之後顯示提示，直到第一個暫定文字或預覽失敗。次數讓重畫沒趕上短暫的啟動期間時，仍能認出冷啟動。原做法：`Qwen3ASRRecognizer` 讀共用核心的 `isLaunchingBackend`：`makeBackend`（啟動到 `ready`）期間為 true，用自己的鎖，不經序列 queue，所以主執行緒讀取時不會等啟動。`VoiceRecognizerRouter.warmingUpHint` 只在選用 Qwen 時回傳提示。`VoiceSession` 只在畫浮動條時套用提示，不存進暫定文字。
- 測試：`QwenWarmingUpHintTests`（`Tests/TaipoVoiceTests/QwenRecognizerTests.swift`），5 個。Fail-first（MacBookPro18,3，基底 `d2be4bf` 加前 4 個測試、不改實作，2026-11-25 09:21:41 CST，1 分鐘 load 5.04，1 次）：3 個以斷言失敗（提示沒出現），SenseVoice 與 Breeze 的對照通過（預期）。
- Mutation（3 個，全部被殺）：拿掉清除旗標的 `defer`（啟動失敗的測試失敗）；拿掉 `previewText.isEmpty` 條件（「已有暫定文字」的測試失敗）；拿掉路由器的引擎檢查（改選 SenseVoice 的檢查失敗）。
- 穩定性：`QwenWarmingUpHintTests` 連跑 20 次全過（2026-11-25 09:30:18–09:34:09 CST，1 分鐘 load 24.44–38.36）。
- `Traceability` 仍是 pending，所以 `check-traceability` 現在不強制檢查 QW32。
- 提示延到第一個暫定文字（2026-11-25 主 session 決定）：`qw32HintUntilReady` 改為 `qw32HintUntilFirstPreview`（假子程序 50 ms 回 `ready`，第一次解碼延遲 1,500 ms）。新增 3 個：`qw32NoHintWithWarmHelper`（正向對照：同一個 session 的第二次錄音，子程序已 `ready`，解碼延遲 1,500 ms，浮動條全程空字串）、`qw32ColdStartAgainOnSameSession`（同一個 session，子程序卸載後再錄音：再次顯示提示）、`qw32EmptyResultKeepsHint`（第一個結果「嗯」清理後為空：提示繼續；有暫定文字後再回空結果：浮動條空字串，提示不再出現）。Fail-first（MacBookPro18,3，基底 `7dd968b` 加 `qw32HintUntilFirstPreview` 與 `qw32NoHintWithWarmHelper` 的第一版、不改實作，2026-11-25 09:37:36–09:38:13 CST，1 分鐘 load 16.77→12.88，1 次）：`qw32HintUntilFirstPreview` 以斷言失敗（解碼期間浮動條是空字串），其他 5 個通過。Mutation（7 個，全部被殺，09:47:15–09:50:35 CST，load 18.80→15.72）：拿掉啟動次數的比較；拿掉預覽失敗時結束提示；拿掉錄音開始時的 `coldStarted`、`warmUpOver`、`warmUpBaseline` 重設（各 1 個）；空結果也結束提示；暫定文字不結束提示。第一版 `qw32NoHintWithWarmHelper` 沒殺掉 `coldStarted` 重設的 mutant（第一次錄音在記下冷啟動前就拿到文字），改為第一次錄音先確認顯示提示後才殺掉。穩定性：第一版 6 個測試連跑 10 次全過（09:40:38–09:42:50 CST，1 分鐘 load 12.62→106.06）。Gates（MacBookPro18,3，基底 `7dd968b` 加本變更的最終樹，各 1 次）：`swift test` 366 個通過（09:51:21–09:52:04 CST，load 16.47→38.13）；`check-traceability` 通過（223 個 ID）、`render-test-plan --check` 通過（09:52:04–09:52:10 CST，load 38.13→35.40）。

### Stage 3：Owner 安裝與真機量測

Owner 同意後執行 `scripts/install-ime.sh`，在真實輸入法上量 QW20、QW21，並執行 QW28。

#### Stage 3 紀錄（2026-11-25，主 session）

- 安裝：`08b28ac`，`scripts/install-ime.sh` rc=0。`TaipoQwenHelper` 的簽章是 `flags=0x2(adhoc)`，沒有 hardened runtime。機器 MacBookPro18,3。
- 量測方法：
  - 量測前，先讓輸入法程序與子程序都結束，並設定 `decisionModelEnabled = 0`。量完改回 1。
  - 以 `footprint -p` 每 2 秒讀一次 `phys_footprint` 與 `phys_footprint_peak`（工具單位，推論為 MiB）。只記錄數字，不記錄文字。
- 工作量：Owner 用切換模式（按一下右 Shift 開始、再按一下結束），說了數句中英混說，其中一句約 30–60 秒。另外做了一次「開始錄音、不說話、結束」。量測時間 10:15–10:18 CST，1 分鐘 load 8.9–10.6，只有 1 輪。
- QW20：PASS。輸入法程序峰值 59 MB，子程序峰值 943 MB，兩者相加 ≤ 1,002 MiB（約 1,051 MB），上限 1,300 MB。兩個峰值不一定發生在同一時刻，所以這個數字是保守上界。重設前另一輪：58 ＋ 909 MiB。
- QW21：PASS（1 次）。子程序的最後一次記憶體變化在 10:16:22，在 10:18:22–10:18:24 之間結束，約閒置 120 秒後結束。結束後輸入法程序為 43–45 MB；同一個程序在第一次語音前已是 58 MB，另一個新啟動的程序是 41 MB。增量 ≤ ＋4 MB，上限 ＋20 MB。16 輪的量測沿用 Stage 2 的量測工具結果。
- QW28：PASS（Owner 確認）。
  - 中英混說可以送字，輸出是繁體，標點由模型自動加上。
  - 「不說話」的錄音沒有送字。
  - 閒置後 `pgrep -x TaipoQwenHelper` 沒有輸出。
  - 這台機器的 `log show` 讀不到 Taipo 的紀錄，所以 `helper_exit reason=idle` 這行 log 沒有確認。
- Owner 觀察：
  - 安裝後第一句話沒有預覽，而且很慢。推論原因是新路徑第一次執行，以及要產生 `tokenizer.json`。QW32 已加上載入中提示。
  - 之後的句子都正常。

### Stage 4：共用 LLM 選字的端對端路徑（OD11 方案 C，2026-11-25）

目的：讓 `TaipoQwenHelper` 的 Qwen3-ASR 文字解碼器只用文字替候選打分，取代輸入法程序內的 `ClefMini`（Spec 004，Qwen3-0.6B，約 405–460 MB）。Owner 方向（2026-11-25）：共用路徑可用時，之後才移除 `ClefMini`。本 Stage 不刪除 `ClefMini`。

1. **選字協定框**（只在協定版本 2；QW33）：
   - 請求 `score`（type 0x03）。內容：u32 文字數 n（1–8），再依序是前綴與 n 個候選，每個是 u32 長度加 UTF-8。整個內容 ≤ 16,384 位元組。
   - 回應 `scores`（type 0x84）。內容：f64 推論毫秒、u32 分數數，再是每個分數的 f64 位元型樣。分數數必須等於請求的文字數，否則是協定錯誤。−∞（空候選）原樣傳送。
   - 分數 = 候選 token 在前綴之後的 log 機率總和（與 `ClefMini.languageScores` 相同）。前綴由輸入法組成：`以下是使用者正在輸入的一段文字：\n` 加游標前的文字。
   - 版本 1 的讀取端把 `score` 與 `scores` 當成未知型別（協定錯誤）。`TaipoVoiceHelper` 不支援選字。
   - 子程序不記錄前綴、候選或分數。這些只在框內傳送（Behavior 13、QW27）。
2. **設定與路由**（QW34）：
   - 新的設定鍵 `decisionModelSource`：`clef-mini`（預設，Spec 004 不變）或 `shared-qwen-helper`。開關仍是 `decisionModelEnabled`。
   - 選 `shared-qwen-helper` 時，輸入法不載入 `ClefMini`。選字交給 `SharedHelperDecider`，它使用語音的同一個 `Qwen3ASRRecognizer`，所以是同一個子程序、同一個序列 queue、同一個 120 秒閒置計時器。
   - ~~只有實際選用的語音引擎是 Qwen 時，選字才可以使用或啟動子程序。~~ Stage 5 由 Owner 決定 D1 取代：只看選字的設定（見「Stage 5」第 1 項）。
   - 准入照 Behavior 16：不存在時用原本順序，並在背景啟動一次（經 `loadForDecision()`，它和 `load()` 一樣結束冷啟動請求，所以下一個語音請求不繼承冷啟動的期限）；啟動中時用原本順序。Stage 4 新增「忙碌」狀態：子程序已 `ready`，但序列 queue 上有請求在執行或排隊，選字也用原本順序。判斷准入只讀鎖保護的旗標，不等序列 queue，所以按鍵永遠不被阻擋。
   - 選字的決定規則與 `ClefMini.decide` 相同：前 5 名、總分 = −編輯懲罰 ＋ λ × 分數、λ = 2、同分取引擎順序。
3. **優先規則**（QW35）：語音優先。選字從不排隊：序列 queue 有任何請求時，選字放棄並用原本順序。語音請求（定稿或預覽）最多只等一個在途的選字。
   - 選字的請求期限是 2 秒（`SharedHelperDecider.requestTimeout`）。逾時照 Spec 033 Behavior 9：子程序被 `SIGKILL` 並回收。
   - 選字失敗（逾時、異常結束、`error`）時：用原本順序；不顯示語音錯誤。`error` 回應不結束子程序。
   - 子程序因選字而失敗後（選字的 `score`、暖機或選字的啟動逾時、異常結束或協定錯誤）：選字在失敗後滿 120 秒（閒置計時器的常數 `SenseVoiceRecognizer.defaultIdleTimeout`）才可以再啟動子程序。每次失敗重新計時，所以選字最多每 120 秒重新啟動一次（2026-11-25 主 session 決定）。預覽照舊被擋，定稿照舊可以重新啟動。
   - 子程序因語音而失敗後（定稿或預覽的請求或啟動）：~~規則不變，選字等到成功載入~~。Stage 5 由 Owner 決定 D2 取代：與選字造成的失敗相同，選字最多每 120 秒重新啟動一次（見「Stage 5」第 2 項）。預覽照舊被擋，定稿照舊可以重新啟動。正常結束（閒置、切換）與成功載入會解除限制。
   - 這兩條縮小了 Behavior 16「不存在時在背景啟動一次」：子程序失敗後的「不存在」只在上述條件下啟動。
   - 暖機（2026-11-25 主 session 決定）：`loadForDecision` 自己啟動子程序並收到 `ready` 後，在同一個 queue 工作內送一個固定的 `score`：前綴是 `DecisionPolicy.languagePrompt`，2 個示意候選（`Qwen3ASRRecognizer.decisionWarmUpTexts`）。結果丟棄，不寫紀錄。期限 5 秒（`Qwen3ASRRecognizer.defaultDecisionWarmUpTimeout`），比 2 秒的選字期限長，所以慢的第一次解碼不會被回收。暖機期間選字是「忙碌」，用原本順序；定稿最多等「啟動 ＋ 暖機」。暖機的失敗算選字造成的失敗。語音的 `load()` 不暖機；`loadForDecision` 看到已載入的子程序時也不暖機。
4. **閒置**：選字請求和語音請求一樣，會取消並重新設定 120 秒的閒置計時器。只打字時，最後一次選字後 120 秒子程序結束（QW31）。
5. **量測**（QW36、QW37）：工具是 `taipo-bench decision-shared`，同一個執行檔、同一份候選、同一個規則跑兩邊：`ClefMini`（Qwen3-0.6B，輸入法程序內）與 `SharedHelperDecider`（真實的 `TaipoQwenHelper`，設定 G）。計分規則照 `taipo-bench decision`：literal 候選為 −∞（`ClefMini.decide` 不排除 literal；兩邊都用同一規則，所以差值可比）。

#### Stage 4 紀錄

證據放在 session scratchpad 的 `stage4-034/`（不進 git）。機器 MacBookPro18,3（M1 Pro，32 GiB），macOS 26.3。記憶體 MB = 10^6 B。

- 實作：`fea5f67`。量測工具 `taipo-bench`（sha256 前 16 碼 `06a938b8a34e2176`，`fea5f67` 建置；第 2 輪用的是同一樹去掉 `requestLaunch` 簡化前的建置，量測路徑相同）。子程序是 `xcodebuild` 建置的 `TaipoQwenHelper`（`ceb9936bf5db626c`），設定 G。`ClefMini` 用根套件 `xcodebuild` 產物的 metallib。
- 採用的解讀：
  - 量測不經過 `isAllowed`（工具固定為 true）與准入以外的輸入法接線；每次選字走 `SharedHelperDecider.decide`（准入、`scoreIfReady`、2 秒期限），延遲是輸入法端來回。
  - 語料中歧義的列 1,058 列（`DecisionPolicy.isAmbiguous`）；context 為空，與 Spec 004 D7 相同。
  - 選字的請求期限 2 秒。逾時照 Spec 033 Behavior 9 回收子程序。
- Fail-first（2026-11-25 10:49:45–10:50:xx CST，1 分鐘 load 92.67–99.03，1 次）：在 `c2c7a2c` 加上回傳錯值的 stub（協定編碼回空、狀態固定 `absent`、`score` 拋錯、decider 回原本順序）與新測試：QW33（12 列）、QW30 忙碌、QW34（3 個）、QW35（3 個）全部失敗（`failfirst-stubs.txt`）。真實子程序測試先以舊的子程序執行檔失敗（回「異常結束」），加上選字並重建後通過。
- Mutation（`fea5f67` 前的樹，11:28:46–11:31:01 CST，load 20.49→17.08）：9 個中 8 個被殺（忽略忙碌、選字失敗後仍重新啟動、選字不重設閒置計時器、忽略 `isAllowed`、版本 1 接受選字框、不檢查分數數、`launching` 不算啟動中、`onQueue` 不計數）。存活的是 `requestLaunch` 的重複啟動旗標：第二個 `load()` 會看到已載入的子程序，不會多啟動，所以這個旗標是多餘的，已移除。
- QW36：準確度 **PASS**，延遲 **PENDING**。
  - 第 2 輪（11:07:59–11:13:20 CST）與第 3 輪（11:36:09–11:41:54 CST）結果逐列相同：共用 87.67%、`ClefMini` 86.41%（引擎單獨 68.37%）。差 +1.26 pp，配對 bootstrap 95% CI [−0.20, +2.65] pp（SplitMix64 seed 2026，10,000 次）；不一致列 共用對 70／`ClefMini` 對 51。zh-typo：+1.36 pp，[−0.14, +2.92]。
  - 共用的選字來回（不含第一次）：第 3 輪 p50 140.7、p95 181.1、最大 237.1 ms（n = 1,057）；區塊 load 5.38→13.24，結束時超過 6，所以標 PENDING。第 2 輪 p95 192.9 ms（load 9.24→9.21）。`ClefMini` 同工具：p95 214.4–220.4 ms。
  - 第 1 輪（11:02:35 CST，load 16.72→28.66）：一次選字超過 2 秒，子程序被回收，工具中止。後來的工具版本改為計數並繼續；第 2、3 輪沒有逾時。高負載下 2 秒期限會回收子程序，之後到下一次定稿前都用原本順序。
- QW37（資訊）：
  - 共用（只打字）：子程序 `ready` 後 810.6–811.1 MB；整個語料期間取樣最大 899.4–900.8 MB；載入期間生命週期峰值 955.0–973.0 MB。輸入法端（工具程序）不增加。
  - `ClefMini`：工具程序載入後增加 380.8–388.0 MB（411.5−30.5、419.0−31.2），結束時 433.2–438.3 MB，生命週期峰值 541.5–549.0 MB。
  - 共用比 `ClefMini` 多約 420–500 MB，但子程序閒置 120 秒後結束；`ClefMini` 常駐。
  - audio encoder 的份量：檔案內 372.8 MB（bf16，`vcore-shared-llm-decision-asr-2026-11-24.md` §2.1）；實測 `ready` 時 810.7 − 438.0 ≈ 372.6 MB（下面原型，延遲載入前後），約占 46%。
  - 原型（未 commit，`lazy-probe.diff`，11:18–11:27 CST，load 6.16–54.51，各 1 次）：載入後把 audio tower 換成延遲載入的陣列並清 MLX cache：`ready` 438.0–438.1 MB；但選字時 MLX cache 又長到最大 898.0 MB。再加上「每次選字後清 cache」：最大 584.5 MB，結束 493.7 MB，延遲 p95 193.8 ms，逐列結果相同（`cmp` 確認）。只有「每次選字後清 cache」而不延遲載入：最大 899.4 MB（沒有幫助）。第一次語音要多載入 encoder，延遲沒有量。
- 第一次選字（工具中不計入 p95）：第 2 輪 324.5 ms、第 3 輪 184.6 ms；原型新建置的子程序第一次 1,559.7 ms（load 54.51）。`ClefMini`：674.2 ms（第 1 輪）、169.6、155.5 ms。
- 試用風險（Owner 須知）：一次選字超過 2 秒（新安裝後的第一次、或高負載）會回收子程序。2026-11-25 修正後：之後 120 秒內用原本順序，畫面上沒有提示；120 秒後的選字再啟動一次（見下方「後續修正」）。判斷：打字時 `pgrep -x TaipoQwenHelper` 沒有輸出。立即恢復：用 Qwen 說一句話，或重新啟動輸入法。
- QW34 的輸入法接線：`decisionModelSource` 的往返與未知值回到 `clef-mini` 有單元測試；`DecisionState` 的「共用時不載入 `ClefMini`」以原始碼靜態檢查測（mutant 加入 `ClefMini.load()` 被殺）。切換來源後的實際行為沒有端對端測試。
- QW20（說話時合計峰值）在 decision model 關閉時量的。共用選字時，說話前子程序已約 900 MB；開啟共用選字後要在安裝後重量 QW20。移除 `ClefMini` 前需要這個數字。
- QW31：量法已寫在 Acceptance。需要安裝，PENDING。
- Gates（`fea5f67` 前的最終樹，2026-11-25 11:27:33–11:28:26 CST，load 12.97→約 19，各 1 次）：`swift test` 376 個通過；`check-traceability` 通過（223 個 ID）；`render-test-plan --check` 通過；`xcodebuild` 建置 `Packages/TaipoQwenHelper` rc=0。移除重複啟動旗標並加上 QW34 的設定與靜態測試後，最終樹（`78d22ad` 加本次測試與 spec 修改，2026-11-25 11:47:05–11:48:00 CST，load 6.50→20.71，各 1 次）：`swift test` 378 個通過；`check-traceability` 通過（223 個 ID）；`render-test-plan --check` 通過；`xcodebuild` rc=0。
- 待 Owner 決定（2026-11-25 Owner 已決定前 4 項，見「Stage 5」的 D1–D4）：
  - 語音引擎不是 Qwen 時，共用選字用原本順序（不啟動子程序）。這是否符合期待。→ D1：不是。選字只看選字的設定。
  - 語音總開關關閉、實驗旗標開、引擎 Qwen 時，選字仍可以啟動子程序（驗證探測 VP8）。→ D1：可以；總開關與引擎都不影響選字。
  - 語音造成的失敗後，選字是否也要「120 秒後再啟動一次」。→ D2：要，兩種原因同一條規則。
  - 是否採用「延遲載入 encoder ＋ 選字後清 cache」。→ D4：延遲載入 encoder，正式實作（不沿用原型）；`memoryLimit` 由權重大小計算。另 D3：Mac 用 audio encoder 8-bit。
  - 2 秒選字期限是否合適（高負載下會回收子程序）。

#### 後續修正（2026-11-25，驗證判決之後）

依據：`verify-034-stage4/verdict.md`（獨立驗證，PASS）的風險 1 與 mutant 缺口，及主 session 2026-11-25 的決定。證據放在 session scratchpad 的 `fix-034-stage4/`（不進 git）。機器 MacBookPro18,3（M1 Pro，32 GiB），macOS 26.3。

- 採用的解讀：
  - 「選字造成的失敗」是選字的 `score`、暖機或 `loadForDecision` 的啟動失敗。之後一個定稿的啟動失敗算語音造成的失敗，回到原規則（測試 `failedFinalLaunchAfterDecisionFailure`）。
  - 120 秒從最後一次選字造成的失敗算起，用可注入的時鐘（不是請求期限的 `VoiceHelperConfiguration.now`）。
  - 版本 1 讀取端收到 0x03／0x84 是協定錯誤（第 1 項原文已是如此；本 spec 沒有「忽略」的寫法，不需要改）。
- Fail-first（`ca4ce54` 之上的 stub：`Qwen3ASRRecognizer` 接受新參數但不使用，13:37:27–13:38:12 CST，load 17.85→14.98，1 次）：恢復與暖機的 5 個測試失敗（`failfirst.log`）。語音失敗規則的測試在 stub 上通過（規則沒變，作為對照）。
- Mutation（`mutate.py`，每個跑完整 `swift test`）：
  - 驗證者的 19 個存活 mutant 在 `ca4ce54` 重跑（13:21–13:36 CST，load 11.68→28.46）：殺 13 個（F4、F6、F7、D1–D7、R4、B1）。R1、B3 在 `b9b27c9` 重跑時被殺（13:41–13:44 CST）。仍存活：R2、B2、S2、S3、S4。H1、H3–H5 是子程序計分，不在範圍（由 QW36 bench 保護）。
  - 新程式的 10 個 mutant（`b9b27c9`／`6624011`，13:44–13:54 CST，load 17.98→33.98）：全殺（忽略 120 秒、永不到期、`score` 失敗不記錄、啟動失敗不記錄、不暖機、已載入也暖機、語音啟動失敗不清除、間隔 60 秒、暖機期限 2 秒、`loadForDecision` 不結束冷啟動請求）。
- 推論，沒有量：暖機讓輸入法的第一個真正選字不是子程序的第一次解碼。`taipo-bench decision-shared` 用 `load()`，不暖機，所以 QW36 的「第一次選字」與 QW37 的「`ready` 後、第一次選字前」數字不受影響，仍是冷的第一次解碼。安裝後試用時要看第一個真正選字是否仍超過 2 秒。

`Traceability` 維持 pending：QW31 與 QW36 延遲還沒有在 load ≤ 6 的條件下量到。

### Stage 5：Owner 決定 D1–D4 的實作（2026-11-25）

Owner 決定（2026-11-25）：

- **D1**：共用選字不看語音設定。`decisionModelSource` 是 `shared-qwen-helper` 時，即使語音總開關關閉、或語音引擎不是 Qwen，選字仍使用 Qwen 子程序。只有選字的設定決定。
- **D2**：語音造成的子程序失敗，也用選字的重新啟動規則。任何子程序失敗後，選字最多每 120 秒重新啟動子程序一次。兩種原因同一條規則。
- **D3**：Mac 使用 audio encoder（`audio_tower`）8-bit。權重的散布方式還沒有決定。做法：以可重現的 `uv` 腳本，從現有的 4-bit 模型檔在本機產生新目錄，放在現有目錄旁邊。現有 4-bit 目錄不動。新目錄存在且通過檔案檢查時，子程序用它；否則用現有目錄。
- **D4**：延遲載入 encoder。子程序只為選字啟動時，不載入 audio encoder 的權重；第一個語音請求才載入。從一開始就正式實作，不沿用原型（`lazy-probe.diff`：語音峰值升到 1,130 MB，第一次語音 667 ms）。`memoryLimit` 由實際權重大小計算，不再是固定的 800 MB。

1. **選字不看語音設定**（D1；QW38）：
   - `SharedHelperDecider` 沒有引擎或總開關的輸入。輸入法只在 `decisionModelEnabled` 開、`decisionModelSource` 是 `shared-qwen-helper` 時建立它。
   - 選字設定的規則從輸入法的 `main.swift` 移到 `DecisionSourceSwitch`（`Sources/TaipoIME/DecisionSourceSwitch.swift`），以行為測試保護。規則與 Stage 4 相同：換來源時丟掉舊的 coordinator；`ClefMini` 載入完成時來源已經改了，就不用它。
   - 採用的解讀（路由器不變）：路由器照舊在設定變更（`refresh`）、總開關關閉、用其他引擎說話時，回收 Qwen 子程序（Behavior 2）。之後的選字看到「不存在」（這不是失敗），照 Behavior 16 在背景再啟動一次。~~所以語音請求進行時，不會有另一個引擎的 Qwen 子程序。~~ 更正（Fable 驗證，2026-11-25）：SenseVoice 定稿進行中，1 個選字就會啟動只為選字的 Qwen 子程序（沒有 audio encoder，見 FQ5）。
   - 代價（推論，需 Owner 知悉）：語音引擎不是 Qwen 時，可能同時存在選字用的 `TaipoQwenHelper` 與另一個語音模型。Breeze 在輸入法程序內常駐（Spec 012）；SenseVoice 在 `TaipoVoiceHelper`，閒置 120 秒後結束，峰值約 0.66–0.68 GB（Evidence 4）。選字用的子程序沒有 encoder（D4），峰值見 QW43 (a)。
   - 頻率（從程式碼讀出，未在真機量）：路由器在每個 Breeze 定稿、每個 SenseVoice 定稿與預覽之前，都對 Qwen `unloadAndWait()`（`VoiceRecognizerRouter` 的 `transcribeLocked`、`prepareLocked`）。所以語音引擎不是 Qwen 時，每次說話後的第一個選字都看到「不存在」：用原本順序，並在背景重新啟動與暖機（QW43：約 0.47 秒）。之後的選字才用 Qwen。語音引擎是 Qwen 時不受影響。輸入法的 `VoiceState.refresh()` 只在啟動與語音設定改變時執行。
   - 因此 Behavior 2 的「任何時刻最多一個子程序」改為：任何時刻最多一個語音模型；每種子程序最多一個。只為選字啟動的 Qwen 子程序不含 audio encoder，不算語音模型，所以 FQ5 不變。QW1、QW2 只看語音請求，照舊成立。
2. **單一的重新啟動規則**（D2；QW39）：
   - 子程序每次失敗都記下時間：啟動、`transcribe`、`score`、暖機；不論是語音或選字造成。失敗後滿 120 秒，選字才可以再啟動子程序。每次失敗重新計時。選字被拒絕的啟動不重新計時。
   - 預覽照舊被擋（Spec 033 Behavior 6）；定稿照舊可以重新啟動。成功載入與「執行中的子程序」正常結束（閒置、切換、總開關）清除限制。沒有子程序時的卸載（路由器在每個 Breeze、SenseVoice 請求之前對 Qwen 的 `unloadAndWait()`、失敗後的切換）不清除 120 秒的計時；它照舊解除預覽的限制（Spec 033 Behavior 6）。選字是否可以啟動只看這個計時。
   - 這條取代 Stage 4 第 3 項「語音造成的失敗後，選字等到成功載入」，以及「後續修正」中「之後一個定稿的啟動失敗算語音造成的失敗，回到原規則」。
3. **audio encoder 8-bit 的模型目錄**（D3；QW40、QW45）：
   - 腳本：`scripts/qwen/make-audio8-model.py`。執行：`uv run --script scripts/qwen/make-audio8-model.py <4-bit 目錄> <新目錄>`。相依 `mlx==0.32.4` 寫在腳本的 inline metadata。
   - 量化規則：只量化 `audio_tower.` 開頭、`.weight` 結尾、二維、最後一維是 64 的倍數、浮點型別的張量。8-bit、group size 64、affine；scales 與 biases 存 bf16。這與記憶體研究的 E8 同一規則。其他張量（decoder、embedding、卷積、norm）逐位元組不變。`config.json` 的 `quantization` 區塊為每個量化的層寫 `{"group_size": 64, "bits": 8}`。
   - 腳本只讀來源目錄。輸出先寫到 `<新目錄>.partial`。最後寫 `taipo-model.json`（manifest：variant、來源與輸出的大小與 sha256），再改名為 `<新目錄>`。所以寫到一半的目錄永遠不合格。新目錄已存在時，腳本拒絕執行。腳本複製來源的 `tokenizer.json`；來源沒有、或它是壞的（`added_tokens` 為空）時，腳本拒絕執行（見第 4 項的例外）。
   - 位置：`~/Library/Application Support/Taipo/models/Qwen3-ASR-0.6B-4bit-audio8/`，在 `mlx-community-Qwen3-ASR-0.6B-4bit/` 旁邊。
   - 檔案檢查（`QwenModelFiles.isValidAudio8`，在輸入法每次啟動子程序時執行；子程序本身不看 manifest）：必要檔齊全（`QwenModelFiles.required` 加 `*.safetensors`）；有 `tokenizer.json`；`taipo-model.json` 可解析，`variant` 是 `audio_tower-8bit`；`model.safetensors` 的大小等於 manifest 的 `model_bytes`。每次啟動不計算雜湊（537.6 MB 太慢）。
   - 選擇（`QwenModelFiles.preferredDirectory`）：每次啟動子程序時重新判斷。新目錄合格就用它，否則用 4-bit 目錄。設定畫面的「已就緒」也看選中的目錄。新目錄放好後，下一次啟動就生效。
   - 載入：`mlx-audio-swift` 0.2.1 的載入程式一律跳過 `audio_tower` 的量化。所以子程序改用自己的載入程式（`Packages/TaipoQwenHelper/Sources/TaipoQwenHelper/QwenWeights.swift`，只用公開 API）。檔案有某層的 scales 時才量化該層，bit 數照 `config.json`。對 4-bit 目錄，結果與原本的載入程式相同（QW44 的對照）。
4. **延遲載入 encoder**（D4；QW41、QW42、QW43）：
   - 協定版本 2 的 `load` 最後多 1 個位元組：1 是現在載入 audio encoder，0 是只為選字。其他值、或缺少這個位元組，都是協定錯誤。語音的啟動送 1；`loadForDecision` 的啟動送 0（`SenseVoiceRecognizer` 的 `makeDecisionBackend`）。
   - 子程序收到 0 時：建立模型、載入 tokenizer、讀所有權重檔的標頭；只放入並計算 encoder 以外的權重。不呼叫 `eval(model)`，因為那會計算隨機初始化的 encoder。encoder 的陣列保持未計算，檔案內容沒有讀進記憶體。
   - 第一個語音請求（定稿或預覽）：先把 encoder 的陣列放進模型，提高 `memoryLimit`，計算 encoder，呼叫 `Memory.clearCache()`，然後辨識。這一段算在該請求的 T = 10 秒內。原型的做法是先整份載入、再換成延遲陣列，讓 encoder 在辨識中途才讀檔；本 spec 不用那個做法。
   - 名稱與形狀檢查：模型參數的名稱集合必須等於檔案的名稱集合；每次放入都檢查形狀與多餘的名稱（`verify: [.noUnusedKeys, .shapeMismatch]`）。不符時回「載入失敗」。
   - `memoryLimit` 公式：**`memoryLimit` = 已載入權重的張量位元組 ＋ 92,000,000 B**（`QwenModelFiles.memoryLimitBytes`）。張量位元組是 safetensors 標頭 `data_offsets` 的差相加（`QwenModelFiles.weightBytes`），在任何權重計算之前設定。只為選字啟動時不含 encoder；載入 encoder 時加上它。
   - 公式的理由：MLX 的 `memoryLimit` 是 cache 的回收門檻，不是硬上限（記憶體研究 §2.7）。研究的設定是「載入後的 MLX active ＋ 86 MB」。MLX active 比張量位元組多約 5.5 MB（713.6 對 708.1 MB，研究 §1.1、§1.2），所以以張量位元組為基準時，餘裕取 92 MB。結果：4-bit 全部載入是 708.1 ＋ 92 = 800.1 MB，等於 Stage 0–4 量過的設定 G；encoder 8-bit 全部載入是 537.5 ＋ 92 = 629.5 MB（張量位元組 537,490,432 B；537.6 MB 是檔案大小，含標頭），與研究 E8 的 630 MB 相近；只為選字時 335.4 ＋ 92 = 427.4 MB（4-bit 與 8-bit 相同，因為 encoder 以外的張量不變；實測值見「Stage 5 紀錄」）。
   - 例外（Owner 須知）：模型目錄沒有 `tokenizer.json` 時，只有函式庫的載入程式能產生它（`generateTokenizerJSONIfMissing` 不是公開 API）。這時子程序改用函式庫的載入程式，連 encoder 一起載入，即使是為選字啟動。每個目錄只發生一次。對 8-bit 目錄，函式庫的載入程式不量化 `audio_tower`，所以載入失敗（實測：回「載入失敗」，同時寫出 `tokenizer.json`，下一次啟動才成功）。因此檔案檢查要求 `tokenizer.json`，腳本在來源沒有好的 `tokenizer.json` 時拒絕執行；8-bit 目錄不會走到函式庫的載入程式。
   - QW32 的載入提示：選字已經啟動子程序時，錄音開始時子程序已 `ready`（熱的子程序），所以不顯示提示。這時第一個語音請求多付 encoder 的載入（QW43 (b)）。
5. **Stage 4 存活的 mutant**：R2（`score` 不啟動子程序）、B2（版本 1 不支援選字）、S2（換來源時不換 coordinator）、S4（`ClefMini` 載入後不重查來源）各加行為測試。S3（`isAllowed` 恆真）的程式碼因 D1 刪除；改以「`SharedHelperDecider` 重新加上引擎檢查」的 mutant 確認 QW38 會失敗。實際結果：讀全域語音設定的引擎檢查，行為測試殺不掉（本機輸入法的設定本來就選 Qwen），由 QW38 的靜態測試（`SharedHelperDecider` 的程式碼不讀任何語音設定）殺掉。

#### Stage 5 紀錄

2026-11-25，實作 sub-agent。完整報告：`docs/research/vcore-spec034-stage5-report-2026-11-25.md`。機器 MacBookPro18,3（M1 Pro，32 GB），macOS 26.3。MB = 10^6 B。

- 程式碼：`9a4d66e`（腳本）、`8994cdd`（共用檔案檢查、權重大小、協定位元組）、`fbc6398`（子程序載入程式）、`3400bf5`（輸入法 D1–D4）、`0797cca`（bench）、`1b2d6c7`（8-bit 目錄要求 `tokenizer.json`）、`ca0271b`（Stage 4 的 `queuedWork` 競態：先減 1 再讓呼叫者繼續；gate 中 QW34 測試偶爾失敗而發現）、`05a13e1`（D2 漏洞：路由器卸載沒有子程序的 Qwen 時清掉了 120 秒的計時，所以失敗的子程序會在每次 Breeze 說話後立即重新啟動；fail-first 測試 `qw39RouterReapKeepsClock` 先紅後綠；另加競態測試 `qw35ReadyRightAfterRequest`）。
- Gate（最後的 commit）：`swift test`、`check-traceability`、`render-test-plan --check`、`xcodebuild` 都通過；次數與數字見報告的「最終 gate」。
- Mutant：25 個全部殺掉（其中 3 個在 `05a13e1` 之後加跑：還原競態修正、無子程序的卸載清除計時、以預覽旗標判斷選字啟動）。回到舊行為的 mutant（D1 引擎檢查、D2 語音失敗不計時、D3 永遠用 4-bit、D4 選字也載入 encoder、固定 800 MB）各被對應的 QW38–QW42 測試殺掉；R2、B2、S2、S4 由行為測試殺掉。補測試才殺掉的 3 個：讀全域設定的引擎檢查（QW38 靜態測試）、拿掉 16 MiB 標頭上限（QW42 用真的超過上限的標頭）、拿掉 `tokenizer.json` 檢查（QW40）。更正（Fable 驗證）：verifier 自己的 25 個 mutant 中，M03、M12、M14、H4、H6 在全套測試存活；H1、H2 只被靜態測試殺掉；R1、R2 只是機率性地被殺掉。補測見「Stage 5 驗證缺口補測」。
- Fail-first 的限制（照實記錄）：程式碼先以 spike 寫好，測試在之後才寫。只有 QW42 的真子程序測試有真正的紅燈（用舊子程序 `ceb9936b` 失敗）。其他測試的失敗證據是「回到舊行為」的 mutant，不是寫程式之前的紅燈。
- QW43（`taipo-bench decision-shared`，子程序 `7358c565`，300 列，`ascmix_0011` 4.86 秒，交替 5 輪，09:06–09:13 UTC，load1 5.8–22.5，實測）：

  | 模型目錄、啟動方式 | `ready` 時 | 選字期間峰值 | 選字 p95 | 第一次語音 | 語音後峰值 |
  | --- | --- | --- | --- | --- | --- |
  | 8-bit、只為選字 | 523.0 MB | 560.2 MB | 113.8 ms | 819 ms（693–4,087） | 767.2 MB |
  | 8-bit、語音 | 627.2 MB | 759.2 MB | 113.6 ms | 564 ms（490–615） | 767.0 MB |
  | 4-bit、只為選字 | 523.5 MB | 559.0 MB | 113.3 ms | 748 ms（701–972） | 927.2 MB |
  | 4-bit、語音 | 794.9 MB | 927.6 MB | 114.0 ms | 509 ms（429–641） | 934.6 MB |

  中位數，括號是範圍。選字準確度 5 輪都是 87.67%。只為選字啟動省下選字期間峰值 199 MB（8-bit）與 369 MB（4-bit）；第一次語音多約 0.25 秒。4,087 ms 出現 1 次，在重建子程序後的第一個程序；原因未查明（推論：冷的檔案或 shader 快取）。spike 子程序 `67abf42b` 對正式子程序交替 3 輪：第一次語音中位數 568 對 599 ms，沒有退步。原型（`lazy-probe.diff`）的第一次語音是 667 ms，本實作的中位數 599–819 ms，沒有比原型快；改善的是語音後峰值（767 MB 對原型的 1,130 MB）。
- QW44（`taipo-asr`，Tier 1，paired bootstrap 10,000 次、seed 2026；delta = 4-bit MER − 8-bit MER，負值是 8-bit 較差；09:13–09:19 UTC，實測）：

  | 資料集 | ΔMER | 95% CI | 下界 > −1.0 pp |
  | --- | --- | --- | --- |
  | `ascend_mixed`（350） | −0.12 pp | [−0.52, 0.19] | 是 |
  | `ascend_test`（350） | +0.03 pp | [−0.30, 0.38] | 是 |
  | `common_voice_zh_tw`（300） | −1.29 pp | [−4.16, 0.35] | **否** |

  依預先寫好的判定，**QW44 不通過**。主要來自 1 句：`cv_0051`（參考 4 字），8-bit 輸出 40 字（4-bit 是 5 字），多 35 個編輯。8-bit 在 `common_voice_zh_tw` 重跑一次，300 句逐句相同，所以這不是隨機的結果。對照通過：4-bit 目錄經新載入程式的文字，與 Stage 2 的 `qwen3-asr-0.6b-mlx4` 結果三個資料集逐句相同（350、350、300 句）。
- QW45（實測）：同一來源跑 3 次，`model.safetensors` 的 sha256 都是 `688d5557…952e`（537,628,454 B）；1,227 個張量與記憶體研究的 E8 逐一相同；894 個未量化張量與來源相同，111 層量化。
- ~~待 Owner 決定：QW44 不通過時，是否仍在 Mac 上用 8-bit 目錄（D3）。~~ **Owner 決定（2026-11-25）：Mac 先不建立 8-bit 目錄**，維持 4-bit 目錄（audio encoder bf16）加 D4 的延遲載入 encoder。程式碼不變：8-bit 目錄不存在時，子程序用 4-bit 目錄。主 session 不在 Mac 上執行 `make-audio8-model.py`。
- 獨立驗證（Fable，`9df54cf`，MacBookPro18,3，實測，判決在 scratchpad `verify-034-stage5/verdict.md`）：
  - QW44 的不通過判為偶發：對 `cv_0051` 做 101 個聽不出差別的微擾（增益、前置零樣本），出現 40 字輸出的次數是 4-bit 50 次、8-bit group size 64 是 59 次、8-bit group size 32 是 34 次（4-bit 對 group size 64：Fisher p = 0.26）。去掉 `cv_0051` 後，group size 64 是 −0.04 pp，CI [−0.66, 0.44]。
  - 候選 8-bit group size 32 在三個資料集都符合 QW44（0.00、+0.08、+0.13 pp），語音後峰值 778.1 MB（3 輪中位數）。它是看過結果後才選的，所以不算獨立確認；採用前要拆開腳本的 `GROUP`（來源檢查與量化共用），重跑 QW43–QW45 與 verifier，再由 Owner 決定。
  - 第一次語音約 4 秒的原因：不是冷的 shader 快取（全新 binary 第一次 362–750 ms），也不是冷的檔案快取（encoder 載入 54–107 ms）。在並行 `xcodebuild` 的高負載（load1 33–194）下重現 2,394–3,486 ms，時間花在 `generate`，兩種啟動方式都會發生，所以不是 D4 造成的。上面 QW43 的「推論：冷的檔案或 shader 快取」由此取代：推論是同機高負載。
- 真機量測（主 session，實測）：工具 `sample2.sh`，每 2 秒取 footprint、`phys_footprint`、`phys_footprint_peak`；footprint 印 MiB，換算 MB = MiB × 1.048576。build `1bd7c1a`，MacBookPro18,3，load1 7.1–13.3，1 輪，2026-11-25 21:39–21:44 本地時間。
  - 只打字（只為選字啟動的子程序）：子程序 480–524 MiB，峰值 536 MiB（562.0 MB）；輸入法峰值 48 MiB。
  - QW31：最後一次選字約 21:41:15，子程序 21:43:15 結束（約 120 秒）。結束後輸入法維持 39 MiB。通過。
  - QW20（語音；閒置結束之後冷啟動子程序，含 encoder）：子程序峰值 916 MiB（960.5 MB），輸入法峰值 58 MiB（60.8 MB），合計 ≤ 974 MiB（1,021.3 MB），低於 1,300 MB 上限。通過。
  - 沒有涵蓋：只為選字啟動之後的第一次語音（子程序已先結束）；QW43 的延遲（負載太高）。
- 開放項目：游標轉圈（Owner 回報，2026-11-25 約 21:40–21:44，上一項的同一段時間）。Owner 不確定是打字還是語音的冷啟動。
  - 證據（`log show`，輸入法的 os log，只有非內容紀錄；MacBookPro18,3，build `1bd7c1a`，實測）：`output muted` 在 21:43:49.280，`recording started` 在 21:43:52.275，相隔 3.0 秒，兩筆都在主執行緒。中間只執行 `MicrophoneRecorder.start()`：權限檢查（`AVCaptureDevice.authorizationStatus`），然後 `AVAudioEngine` 的 input node、`prepare`、`start`。權限檢查在新程序是中位數 36.7 ms、最大 75.1 ms（probe `auth-timing`，20 個程序，22:22 本地時間，load1 13.9–16.3，實測）。所以 3 秒花在 `AVAudioEngine`（推論，用刪去法）。`trigger up` 那一筆在按鍵處理完才寫，時間是 21:43:52.341。所以這個按鍵事件在主執行緒上等了約 3 秒。
  - 同一段（`output …` 到 `recording started`）在 log 保留的範圍（2026-11-25 11:00–21:44）內的 43 次錄音（`log show`，同一台機器，當時安裝的各個 build，實測）：有啟動紀錄的 3 個輸入法程序，第一次錄音是 1.20、2.16、3.00 秒（程序啟動後 3.6–98.5 分鐘才第一次錄音）；其他錄音的中位數是 0.117 秒。第 4 個程序的第一筆是 0.12 秒，但它的啟動不在 log 裡，所以不知道是不是它的第一次錄音。
  - 推論：App（這次是 T3 Code）等輸入法回應按鍵事件，主執行緒卡住時游標轉圈。系統沒有留下 Taipo 的 hang 報告（兩個 `DiagnosticReports` 目錄都沒有）。
  - 打字的冷路徑：讀過 `AppState.decoder`（21:40:15 載入 54 ms）、`DecisionSourceSwitch`、`SharedHelperDecider`、`decisionHelperState`（只用 lock）與子程序啟動（`helper_launch` 不在主執行緒）。沒有找到主執行緒的等待。打字期間的紀錄太少，所以不能用時間排除。
  - UserDefaults 假設：~/Library/Preferences 有約 30,700 個測試留下的 `taipo-*` plist。新程序第一次讀一個 domain：中位數 4.15 ms，最大 7.2 ms（scratchpad 的 probe `prefs-timing`，20 個程序各 1 次，MacBookPro18,3，21:53 本地時間，load1 17.8，實測）。語音觸發到 `output muted`（含寫入靜音標記）是 0.12 秒。所以這不是原因。
  - 修正：Spec 012 W26（`b316872`、`36af42b`、`41720a0`）。麥克風裝置改在專用的序列 queue 上啟動，`start()` 只檢查權限就返回。權限檢查仍在主執行緒（上面量的 36.7 ms），所以權限錯誤仍在返回前丟出。fail-first（修正前，只加了注入點）：recorder 的 5 個 W26 測試中，3 個因為同步啟動而失敗（`start()` 與停止都等滿 2 秒，裝置失敗變成 throw）；1 個是測試本身的範圍錯（重取樣的延遲，之後放寬）；權限測試通過。`VoiceSession` 的 4 個測試是新 API，沒有紅燈，靠 mutant。mutant 10 個全部殺掉（含 `main.swift` 接線的靜態測試）。
  - 測試留下 plist 的修正（`6fc69b8`）：`removePersistentDomain(forName:)` 之後，具名 suite 仍留下 42 B 的空 plist。測試改用暫存目錄裡的絕對路徑 suite。完整 `swift test` 前後，`taipo-*` 都是 30,742 個，暫存目錄也沒有留下。既有的檔案沒有動。
  - Gate（`41720a0`，22:25–22:26 本地時間，load1 8.9–69.1）：`swift test` 431 個測試、0 失敗、2 個略過（A11；`TAIPO_QWEN_AUDIO8_DIR` 沒有設定，所以略過 `qw40Audio8DirectoryLoads`）；`check-traceability`：`traceability ok: 224 IDs`；`render-test-plan --check`：exit 0；`xcodebuild` 成功，子程序 `462f230f`（沒有變）；`swift build --product TaipoIMEApp` 成功。之後的 commit 只改本節。
  - 未完成：真機確認。要安裝新 build 並重開輸入法，時間由 Owner 決定。確認方法：重開輸入法後的第一次語音。修正後 `recording started` 在音訊 queue 上寫，所以它與 `output muted` 仍可能相隔 1–3 秒；要看的是 `recording started` 的 thread ID 不是主執行緒，而且點一下（免持）時，`trigger up` 在 `output muted` 之後約 50 ms 內。另外確認沒有游標轉圈。

#### Stage 5 驗證缺口補測（2026-11-25）

2026-11-25，測試 sub-agent。依獨立驗證的判決補測試。機器 MacBookPro18,3（M1 Pro，32 GB），macOS 26.3。MB = 10^6 B。數字都是實測。

- Commit：`169d663`（M03、M12）、`7166355`（M14）、`8528b59`（QW35 改為確定性）、`7121a35` 與 `436fe59`（真子程序測試）、`858182a`（QW32、QW34 在高負載下不誤報）。
- Production 程式碼只加兩處，都不改行為：
  - `VoiceSettings.qwenModelReadiness(modelsRoot:)`：設定畫面的呼叫 `qwenModelReadiness()` 不變，仍看下一次啟動用的目錄。測試可以指定 models 目錄。
  - `SenseVoiceRecognizer.beforeCallerResumes`（`Qwen3ASRRecognizer` 轉接）：測試用的 hook。它在 queue 上執行，時間是請求算完成之後、呼叫者繼續之前。正式版是 nil，不執行任何東西。
- Mutant 與殺掉它的測試。每個 mutant 都套用、看到新測試的斷言失敗、再還原。子程序的 mutant 用 `xcodebuild` 建置成 mutant 子程序，原始碼還原後才跑測試，所以靜態測試看不到改動。時間 11:19–11:42 UTC，load1 9.6–182.8。

  | Mutant | 改動 | 殺掉的測試 | 失敗的斷言 |
  | --- | --- | --- | --- |
  | M03 | 成功載入與正常結束都不清 120 秒計時 | `qw39SuccessClearsClock`（QW39） | 崩潰後 10 秒的選字沒有啟動 |
  | M12 | 標頭上限 `<=` 改 `<` | `qw42WeightBytesMalformed`（QW42） | 剛好 16 MiB 的標頭被拒 |
  | M14 | 「已就緒」看 4-bit 目錄 | `qw40ReadinessChecksActiveDirectory`（QW40） | 只有 8-bit 目錄時是「缺少」；唯讀的 8-bit 目錄是「已就緒」 |
  | R1、R2 | `onQueue`、`scoreIfReady` 先讓呼叫者繼續，再減 1 | `qw35ReadyRightAfterRequest`（QW35） | 單獨跑各 5 次，5 次都失敗（修改前是 3/5、1/5） |
  | H1 | `transcribe` 不載入 encoder | `qw42DecisionStartTranscribesLikeVoiceStart`（QW42）、`qw40Audio8DirectoryLoads`（QW40） | 只為選字啟動後，13 字的合成句有 13–48 個編輯 |
  | H2 | encoder 沒有放進模型 | 同上 | 兩種啟動都有 13–24 個編輯 |
  | H4 | 不量化 `audio_tower` | `qw40Audio8DirectoryLoads`（QW40） | 8-bit 目錄載入失敗 |
  | H6 | 只為選字啟動時，`memoryLimit` 仍算入 encoder | `qw42DecisionOnlyMemoryLimit`（QW42） | 成長 419.9–448.7 MB（4 次），門檻 278.4 MB |
  | Q1 | 提示只在啟動中顯示 | `qw32HintUntilFirstPreview`（QW32，新斷言） | 解碼期間浮動條是空字串 |

- 真子程序測試的輸入：macOS 語音 Tingting（zh_CN）念一句固定的 13 字中文。這是合成語音，不是真人錄音。測試只印編輯數與布林值，不印辨識文字。正式子程序：兩種啟動都是 0 個編輯，文字相同（gate 3 次）。
- H6 的門檻是 92,000,000 B ＋ encoder 張量位元組的一半，4-bit 目錄是 278.4 MB。理由：`memoryLimit` 算入 encoder 時，cache 可以多長 encoder 的位元組（372.8 MB）。工作量：只為選字啟動後，40 個 3 候選的 `score`。成長 = `ri_lifetime_max_phys_footprint` − `ready` 時的 `ri_phys_footprint`。正式子程序 15 次：32.6–121.0 MB。H1、H2、H4 的子程序（只為選字的路徑與正式版相同）5 次：38.7–197.7 MB。`ready` 時的生命週期峰值等於當時的 `phys_footprint`（差 0–0.7 MB，4 次），所以離群值發生在選字期間，不是載入時。
- 8-bit 目錄的測試（`qw40Audio8DirectoryLoads`）只在 `TAIPO_QWEN_AUDIO8_DIR` 指向合格的 8-bit 目錄時才跑。Owner 決定 Mac 上不放 8-bit 目錄，所以這個目錄要在 `~/Library/Application Support/Taipo` 以外。本次用 verifier 以正式腳本產生的目錄（APFS clone，`model.safetensors` 的 sha256 是 `688d5557…952e`，與 QW45 相同）。產生方式：`uv run --script scripts/qwen/make-audio8-model.py <4-bit 目錄> <其他位置>/Qwen3-ASR-0.6B-4bit-audio8`。
- `TAIPO_QWEN_HELPER_PRODUCTS` 指定另一個子程序的建置目錄（給 mutant 用）。沒有設定時用 `.build/xcode-qwen/Build/Products/Release`。
- 判決的未解問題：高負載下失敗的 2 個測試。
  - `qw34AbsentStartingReady`：不是啟動的競態，是等待太短。證據 1：verifier 的 2 次失敗之後，子程序都有啟動（M08 的紀錄有 `launch` 與 `req load`；M11 之後的斷言都通過）。證據 2：暫時的 probe（沒有 commit）跑 25 次，其中 10 次與全套測試並行（load1 180–379）。程序內的啟動計數（`helperLaunches`）最晚在 480 ms 才變 1；每次的啟動次數都是 1，沒有 0。延遲發生在背景啟動的 task 開始之前。所以等待從 3 秒改為 15 秒；條件成立就立即返回。
  - `qw32HintUntilFirstPreview`：失敗時的取樣是「提示 2–6 次，然後只有第一個暫定文字」。0.8 秒只取到 4–8 個樣本，因為主執行緒被擠。這是規格的順序，只是第一個暫定文字落在 0.8 秒的視窗內。在 load1 180–379 下重現 2 次中 2 次。新斷言檢查順序：第一個樣本是提示，之後只有提示或第一個暫定文字，沒有空字串。Q1 仍被殺。
  - 另一個觀察（不在本次範圍）：同樣的高負載下，QW12 的整句預算測試失敗 1 次（測試印出的耗時是 3.82 秒）。
- Gate（`858182a`，11:43–11:46 UTC，load1 32.4–47.3）：`xcodebuild`（`Packages/TaipoQwenHelper`，Release，arm64）成功，子程序 `462f230f`。`swift test` 3 次，每次 `Test run with 420 tests … passed`（Swift Testing 的總數，含略過的測試）、0 失敗、1 個略過（A11）；`TAIPO_QWEN_AUDIO8_DIR` 有設定，4 個真子程序測試都有執行。沒有設定時略過 2 個（A11 與 `qw40Audio8DirectoryLoads`）。之後的 commit 只改 spec 與 1 行測試輸出；最後的 gate 見本節最後一項。`check-traceability`：`traceability ok: 223 IDs`。`render-test-plan --check`：exit 0。
- 最後的 gate（`6f9aab7`，11:52–11:55 UTC，load1 10.1–35.1）：`xcodebuild` 成功，子程序 `462f230f`；`swift test` 3 次，每次 420 個測試、0 失敗、1 個略過（A11），`TAIPO_QWEN_AUDIO8_DIR` 有設定；`check-traceability`：`traceability ok: 223 IDs`；`render-test-plan --check`：exit 0。之後的 commit 只改本節。

## Acceptance

測試計畫（Stage 1 建立，起草時不建立檔案）：
- `Tests/TaipoVoiceTests/Cases/qwen-vad-chunk-cases.json`：QW3、QW4、QW9、QW18 的邊界兩側。
- `Tests/TaipoVoiceTests/Cases/qwen-join-cases.json`：QW5。
- `Tests/TaipoVoiceTests/Cases/voice-helper-frame-cases.json`（Spec 033）：新增 QW8 的版本 2 列。
- `Tests/TaipoVoiceTests/Cases/qwen-decision-frame-cases.json`：QW33（Stage 4 選字協定框）。
- 子程序失敗以 Spec 033 的假子程序執行檔測（QW10–QW16）。

### Behavior
- QW1：具名測試：選用 Breeze 或 SenseVoice 時，錄音、預覽、定稿全程 `TaipoQwenHelper` 啟動次數為 0；選用 Qwen 時，第一個請求啟動 1 個 `TaipoQwenHelper`，`TaipoVoiceHelper` 啟動次數為 0（正向對照）。
- QW2：具名測試：三個引擎互斥：從 Qwen 切到 Breeze 或 SenseVoice 時，事件順序為「Qwen 子程序回收」先於「另一個引擎載入開始」；反方向同樣成立；任何時刻子程序數 ≤ 1；既有 Z2、C4 測試通過。
- QW3：具名測試（case file）：擋門：10 秒數位靜音、−60 dBFS 白雜訊、−40 dBFS 白雜訊（合成）都送出 0 個請求、不啟動子程序、不送字；正向對照：同長度、高於門檻的合成人聲替代訊號送出請求；能量門檻兩側各一個 case（門檻 −1 dB 擋掉、門檻 ＋1 dB 送出）。
- QW4：具名測試（case file）：切段：0、159,999、160,000、160,001、960,000、1,920,000 個樣本；每段 ≤ 160,000 樣本；有低能量點時切在 5–10 秒內能量最低的非人聲框格，沒有時在 160,000 樣本硬切；切點視窗下界兩側各一個 case（唯一的低能量框格在 4.98 秒時不採用、在 5.00 秒時採用）；同一輸入兩次切段結果相同。
- QW5：具名測試（case file）：接合（示意字串）：英數字｜英數字加一個空格；中文｜英文、英文｜中文、中文｜中文不加；標點兩側不加；空段不產生多餘空格。
- QW6：具名測試：後處理：`traditionalTW` 經 `s2twp`；英文大小寫原樣保留（示意 `"API"` 仍為 `"API"`）；`simplifiedCN` 不轉換；`FillerFilter.clean` 照舊；正向對照：同一路由器選 SenseVoice 時 Z14 仍轉小寫。
- QW7：具名測試：Qwen 預覽：每 I_Q 一個時點；忙時回報 `.skipped` 且子程序沒收到請求；尾段視窗無人聲時不送請求、浮動條保留上一個暫定文字；過期結果丟棄；定稿只等一個在途預覽。
- QW8：具名測試（case file）：協定版本 2：`load` 帶模型目錄、語言 `Chinese` 與 cache 上限，往返後相同；`load` 不含 dylib 路徑；`transcribe` 與 `text` 框除了標頭的版本欄位，內容與版本 1 位元組相同；版本 1 的既有 C6 列仍通過。 Stage 5 加：`load` 最後的 audio encoder 位元組（0、1）往返後相同；值 2 或缺少這個位元組是協定錯誤（測試在 QW41）。
- QW9：具名測試（case file）：裁切：開頭與結尾的非人聲部分裁掉，兩端各保留 200 ms；人聲從第 0 個樣本開始或到最後一個樣本結束時不越界。
- QW32：具名測試（2026-11-25 Owner 決定，Behavior 11 載入提示；同日主 session 決定提示延到第一個暫定文字）：假子程序延遲 `ready`。延遲期間（假子程序已收到 `load`）：浮動條文字是「Qwen 載入中…」，沒有送字。假子程序很快回 `ready`、第一次解碼延遲：解碼期間浮動條仍是提示，沒有送字；第一個暫定文字取代提示。正向對照：同一個 session 的第二次錄音，錄音開始前子程序已 `ready`，解碼延遲期間浮動條文字是空字串；子程序卸載後同一個 session 再錄音，提示再次出現。第一個預覽結果清理後為空時，提示繼續顯示；有暫定文字後再回空結果，提示不再出現。延遲期間放開：浮動條是「辨識中」，送出的只有定稿文字；延遲期間按 Esc：浮動條隱藏。假子程序延遲後回 `error`：提示消失。選用 SenseVoice（版本 1 假子程序，同樣延遲 `ready`）：延遲期間浮動條文字是空字串；選用 Breeze：不顯示提示。同一次錄音已有暫定文字後，子程序重新啟動時，浮動條保留該文字，不顯示提示。選用 Qwen 的提示期間改選 SenseVoice：提示消失。

- QW38：具名測試（假子程序）：Stage 5 D1。`DecisionSourceSwitch`：選 `shared-qwen-helper` 時立即有 coordinator，不載入 `ClefMini`；換來源時丟掉舊的 coordinator（S2）；`ClefMini` 載入期間改成共用：載入完成後不用 `ClefMini`，改用共用（S4）；開關關閉時不改變；正向對照：來源一直是 `ClefMini` 時，載入完成後用它。`SharedHelperDecider`：旁邊的路由器選 Breeze 且語音總開關關閉時，選字仍啟動 Qwen 子程序 1 次並送出 `score`；路由器 `refresh()` 回收子程序後，下一個選字再啟動 1 次（不是失敗，所以不等 120 秒）。
- QW41：具名測試（假子程序）：Stage 5 D4 協定。版本 2 `load` 的 audio encoder 位元組 0 與 1 往返後相同；值 2、缺少這個位元組都是協定錯誤。`loadForDecision` 的啟動送 0；`load()`、定稿、預覽的啟動送 1（假子程序紀錄 `qwenmodel audio=`）。選字啟動之後的定稿不重新啟動（同一個子程序）。
- QW42：具名測試：Stage 5 D4 的 `memoryLimit`。`weightBytes` 由手寫的 safetensors 標頭分出 encoder 與其他（含 `thinker.` 前綴；`__metadata__` 不計；兩個檔相加）；壞的標頭（長度 0、超過 16 MiB、不是 JSON、offset 反向、檔案不存在）回 nil；`memoryLimitBytes` = 張量位元組 ＋ 92,000,000。子程序原始碼（靜態）：`memoryLimit` 在任何 `eval` 之前設定；沒有 `eval(model)`；encoder 載入時依序是放入、提高 `memoryLimit`、計算、清 cache。真實子程序（有 `xcodebuild` 建置與模型時才跑）：只為選字啟動時，`ready` 後的 `phys_footprint` 比語音啟動時少 ≥ 100 MB；之後的第一個 `transcribe` 回傳 `text`。 Stage 5 驗證補測：標頭剛好 16 MiB 時接受。真實子程序（另需 macOS 語音 Tingting）：一句合成語音（Tingting 念的固定 13 字中文）在只為選字啟動後與語音啟動後都辨識到 3 個字元編輯以內，且兩者文字相同。只為選字啟動後，40 個 3 候選的 `score` 期間，生命週期峰值比 `ready` 時多不到 92,000,000 B ＋ encoder 張量位元組的一半。

### Failure and retry
- QW10：具名測試：模型目錄不存在或檔案不全：請求拋出可讀錯誤（不含家目錄絕對路徑），不改用 Breeze 或 SenseVoice；之後的預覽不啟動子程序（Spec 033 Behavior 6）；補齊後下一個定稿成功。檔案缺少時，預覽不啟動子程序；補齊檔案後，下一個預覽可以啟動子程序，因為沒有發生子程序失敗，Spec 033 Behavior 6 不適用（2026-11-24 主 session 決定）。
- QW11：具名測試：子程序在第 k 段（共 n 段，k = 1、中間、n 各一）崩潰：整句失敗，不回傳任何一段的文字，`VoiceSession` 顯示錯誤 2 秒、不送字；下一個定稿重啟子程序並成功。
- QW12：具名測試：某一段逾時（可控期限）：子程序被 `SIGKILL` 並回收，整句失敗、不回傳部分文字；整句耗時不超過 `VoiceSession` 的辨識逾時；序列 queue 解除阻塞。2026-11-25 修訂（Owner 決定）：整句預算是 B = T ＋ 5 秒 × (段數 − 1)。(a) 邊界：0 與 1 段 = 10 秒，2 段 = 15 秒，6 段 = 35 秒；160,001 個樣本切成 1 段（10 秒）；960,000 個硬切樣本切成 6 段（35 秒）。(b) T = 2 秒、每段 0.8 秒、3 段共 2.4 秒：超過 T 仍成功（在 2026-11-25 前的程式上失敗）。(c) T = 2 秒、每段加 0.5 秒（測試注入）、3 段的 B = 3 秒：前兩段用 2.4 秒、第 3 段卡住，整句在 B 失敗，不是在第 3 段自己的 T（4.4 秒）。(d) `VoiceSession` 的辨識逾時等於所選辨識器的 B：3 段 Qwen 定稿過了 10 秒仍送字（在 2026-11-25 前的程式上失敗）；選 SenseVoice 時路由器回 10 秒。
- QW13：具名測試：子程序回應「GPU 不可用」：顯示可讀錯誤；`helper_exit reason=launch_failed`；預覽不重啟；定稿可重試。
- QW14：具名測試：協定版本不符（假子程序回應版本 1）：視為協定錯誤，回收子程序，不回傳部分文字；下一個定稿仍以版本 2 啟動。
- QW15：具名測試：`TaipoQwenHelper` 與假子程序共用 Spec 033 的子程序執行環境；父程序被 `kill -9` 後子程序在 1 秒內不存在（閒置與「解碼」中各一）；正向對照：父程序存活時子程序存在。
- QW16：具名測試：子程序在兩段之間被外部 `kill -9`：下一段寫入得到 `EPIPE`，測試程序沒有因 SIGPIPE 結束，整句失敗；之後的定稿重啟並成功。
- QW17：具名測試：所有段都回傳空文字：結果為空、不送字、不顯示錯誤；只有部分段為空：其他段照接合規則串接。
- QW18：具名測試（case file）：錄音 ≥ 15 個框格時，人聲 7 個框格（140 ms）擋掉、8 個框格（160 ms）送出。v2 的其他邊界兩側各一個 case：錄音 49 與 50 個框格（短錄音規則與一般規則）；短錄音「最大框格能量 − 雜訊底」5 dB 擋掉、7 dB 送出；短錄音人聲框格數在 ⌈框格數 ÷ 2⌉ 兩側。錄音不到一個框格（< 320 樣本）時不送請求、不崩潰。
- QW30：具名測試：選字准入（Behavior 16，純邏輯）：子程序「不存在」時，立即用原本的候選順序，並要求背景啟動 1 次；「啟動中」時立即用原本順序，不再要求啟動；只有「ready」時才交給子程序。不含：選字協定、輸入法接線、按鍵不阻擋的端對端測試（Stage 2 另訂 ID）。2026-11-25 加「忙碌」：用原本順序，不要求啟動。
- QW33：具名測試（case file `qwen-decision-frame-cases.json`）：Stage 4 的 `score`／`scores` 框：1 個與 8 個候選、含中文與空字串的候選、−∞ 分數往返後相同；9 個候選、內容超過 16,384 位元組在送出前拋錯；分數數與請求不符、版本 1 讀取端收到 `score` 或 `scores` 都是協定錯誤。
- QW34：具名測試（假子程序）：選字的設定與路由（Stage 4 第 2 項），以及 2026-11-25 的決定規則、恢復與暖機：決定規則用假子程序回傳的指定分數（λ、懲罰正負號、同分取前、只送前 5 個、1 個候選不送、前綴是 prompt 加 context）；選字造成的失敗後 119 秒不啟動、120 秒啟動 1 次（兩個選字也只 1 次）、啟動或暖機再失敗再等 120 秒、預覽仍被擋；語音造成的失敗後 600 秒仍不啟動、定稿可以；暖機在 `ready` 後、第一個真正選字前送 1 個 `score`，期間選字用原本順序，不寫紀錄，`load()` 不暖機；`loadForDecision` 之後超過 T 的定稿有完整期限。原有內容：選 `shared-qwen-helper`、語音引擎 Qwen、子程序不存在：選字立即回傳原本順序（假子程序延遲 `ready` 1,500 ms，選字在 200 ms 內回傳），子程序只啟動 1 次；啟動中再選字：原本順序，不再啟動；`ready` 後：子程序收到 1 個 `score`，依分數選出的候選被套用。語音引擎不是 Qwen 時：0 次啟動、原本順序（正向對照：同一測試改選 Qwen 後啟動 1 次）。選字遇到子程序異常結束：原本順序，之後的選字不重新啟動，定稿可以重新啟動並成功。 Stage 5 修訂：「語音引擎不是 Qwen 時：0 次啟動」由 QW38 取代（D1）；「語音造成的失敗後 600 秒仍不啟動」由 QW39 取代（D2）。
- QW35：具名測試（假子程序）：優先規則（Stage 4 第 3 項）。2026-11-25 加：選字期限用 decider 的值（注入 0.3 秒、子程序 T 10 秒，逾時回收）；預設 2 秒（卡住的請求在 1.9–10 秒間失敗）；兩個同時的選字只送一個；`error` 回應保留子程序。原有內容：定稿在途（假子程序延遲 `text` 800 ms）時選字：立即回傳原本順序，子程序沒收到 `score`；選字在途（延遲 `scores` 500 ms）時定稿：定稿只等這一個選字，成功送字；選字會重設閒置計時器：選字前設定的計時器觸發時不結束子程序，選字後設定的計時器觸發時結束子程序（`helper_exit reason=idle`）。 Stage 5 驗證補測：競態測試改為確定性。測試用的 hook（`beforeCallerResumes`，在 queue 上，請求算完成之後、呼叫者繼續之前；正式版是 nil）讀選字看到的狀態：20 個定稿與 20 個 `score` 都是 `ready`。正向對照：定稿在途時是 `busy`。

- QW39：具名測試（假子程序）：Stage 5 D2。定稿的請求崩潰後：選字 119 秒不啟動、120 秒啟動 1 次；定稿的啟動失敗後同樣；選字造成的失敗後再有定稿的啟動失敗：從定稿的失敗重新計時（119 秒不啟動、120 秒啟動）。選字被拒絕的啟動不重新計時（60 秒被拒，120 秒啟動）。預覽仍被擋；定稿仍可以重新啟動。 Stage 5 驗證補測：定稿的請求崩潰後，下一個定稿重新啟動並成功，子程序正常結束；崩潰後 10 秒的選字立即啟動（成功載入與正常結束清除計時）。
- QW40：具名測試：Stage 5 D3 檔案檢查。合格：必要檔、`tokenizer.json`、manifest 的 variant 正確、大小相等。不合格各一個：沒有 `tokenizer.json`、沒有 manifest、variant 不同、manifest 不是 JSON、大小多 1 B、大小少 1 B、缺必要檔、沒有 `.safetensors`。`preferredDirectory` 只在合格時選新目錄。輸入法每次啟動重新判斷（假子程序紀錄目錄名）：沒有新目錄時是 4-bit；放好新目錄後的下一次啟動是新目錄；新目錄的大小不符時回到 4-bit。 Stage 5 驗證補測：設定畫面的「已就緒」（`qwenModelReadiness(modelsRoot:)`）看選中的目錄：只有合格的 8-bit 目錄時是已就緒；合格但唯讀的 8-bit 目錄、旁邊有可寫的 4-bit 目錄時是不可寫；8-bit 目錄不合格時看 4-bit 目錄。真實子程序與 `TAIPO_QWEN_AUDIO8_DIR` 指定的 8-bit 目錄（兩者都有才跑；另需 macOS 語音 Tingting）：語音啟動與只為選字啟動都能載入，並把 QW42 的合成語音辨識到 3 個字元編輯以內；語音啟動 `ready` 時的 `phys_footprint` 比 4-bit 目錄少 ≥ 100 MB。

### Budget
- QW19：[measure] 準確度：Swift 子程序強制中文，Tier 1 三個資料集照 Stage 0 條件 1、2 判定。指令：`taipo-asr score --tier public_tier1 --compare sensevoice-int8-zh:<Qwen 引擎名>`。
- QW20：[measure] 單次語音峰值（前置條件：輸入法程序自啟動後沒有載入過 Breeze，且 decision model 關閉；`ClefMini` 開啟時另加 468–521 MB，見裝置端計畫 §1，不在本上限內）：兩個程序合計 `phys_footprint` ≤ OD8 的暫時上限（建議 1,300 MB），工作量含 60 秒切段與預覽。Stage 2 以 `taipo-asr-preview` 量，Stage 3 在安裝後的輸入法上以 `footprint` 量。
- QW21：[measure] 閒置後：子程序不存在，輸入法程序 `phys_footprint` ≤ 第一次語音前的基準 ＋ 20 MB；連續 16 次「語音 → 閒置結束」不隨次數上升（同 Spec 033 C17）。
- QW22：[measure] 放開到送字：5 秒內句子熱辨識 p50 ≤ 400 ms、p95 ≤ 700 ms（Spec 030 Z11）；60 秒錄音 p95 ≤ 3,000 ms（推論建議值，OD8）。
- QW23：[measure] 冷啟動到 `ready`：p50 ≤ 800 ms、p95 ≤ 1,200 ms；安裝後第一次執行 p95 ≤ 2,000 ms（同 Spec 033 修訂條件 4）。
- QW24：[measure] 預覽更新延遲（音訊錄到 → 浮動條顯示）：I_Q = 800 ms 時 p50 ≤ 1,000 ms、p95 ≤ 1,600 ms；預覽開啟相對關閉，定稿延遲增加 p95 ≤ 300 ms（推論建議值，OD8）。
- QW25：[measure] 擋門不誤擋：Tier 1 三個資料集，擋門開啟相對關閉，整句被擋掉的句數為 0，ΔMER 95% CI 含 0 或為正。
- QW26：[measure] `s2twp` 不誤改：`common_voice_zh_tw` 上「Qwen ＋ `s2twp`」的 MER ≤「Qwen 不轉換、只對參考文字計分」的 MER ＋ 0.2 pp。

- QW43：[measure] Stage 5 D4 記憶體與延遲（資訊，不設新門檻；QW20 的 1,300 MB 仍適用）：`taipo-bench decision-shared`，真實 `TaipoQwenHelper`，encoder 8-bit 目錄。(a) 只為選字啟動、跑選字語料時，子程序的生命週期峰值；(b) 之後第一個語音請求（公開語料 `ascmix_0011`，4.86 秒）後的生命週期峰值與延遲。對照：語音啟動後跑同一工作量。兩種啟動交替至少 5 輪。另報選字延遲（QW36 的量法）在較低的 `memoryLimit` 下是否變慢。
- QW44：[measure] Stage 5 D3 準確度：正式子程序，Tier 1 三個資料集，encoder 8-bit 對 4-bit 的 ΔMER 95% CI（paired bootstrap 10,000 次、seed 2026）。判定：三個 CI 的下界都 > −1.0 pp（推論建議值，與 Stage 0 parity 門檻相同）。對照：4-bit 目錄經新載入程式的文字，與 Stage 2 的 `qwen3-asr-0.6b-mlx4` 結果逐句相同。
- QW45：[measure] Stage 5 D3 腳本可重現：同一來源跑兩次，`model.safetensors` 的 sha256 相同；所有張量與記憶體研究的 E8 逐一相同；未量化的張量與來源逐一相同。

### Observability
- QW27：具名測試：Qwen 的紀錄只含 Behavior 13 所列欄位，不含辨識文字、音訊、家目錄絕對路徑；`TaipoQwenHelper` 原始碼不含 `Logger`、`print`、`NSLog`、`FileHandle`、`fputs`、`fwrite`、`fprintf`、`stderr`、`stdout`、`.write(`、`createFile`、`fopen`、`FileManager` 呼叫（靜態檢查；2026-11-25 擴大）；正向對照：`VoiceReport.text` 仍為定稿文字。
- QW28：[manual] Owner 真機：說一句中英混說，送出繁體與原本大小寫的英文；按住右 Shift 3 秒不說話，不送字；閒置 120 秒後 log 有 `helper_exit reason=idle`，且 `pgrep -x TaipoQwenHelper` 沒有輸出；log 中沒有辨識文字。
- QW29：[measure] decision model 不退化：Spec 033 與本 spec 的套件變更前後，以 `taipo batch`（`TAIPO_TOP=5`）跑 `Tests/TaipoDecisionTests/Cases/eval-corpus.tsv`，前 5 名逐筆相同。
- QW31：[measure] 方案 C 閒置（OD11 (c)）：只打字、不說話，使子程序因選字啟動；閒置 120 秒後子程序不存在，輸入法程序 `phys_footprint` ≤ 第一次使用前的基準 ＋ 20 MB（同 QW21 的量法）。量法（Stage 4，安裝後）：(1) 設 `decisionModelEnabled = 1`、`decisionModelSource = shared-qwen-helper`、實驗引擎 Qwen，然後重新啟動輸入法程序（程序內卸載 `ClefMini` 會殘留記憶體，所以不能在同一個程序內切換後量）。(2) 打字前以 `footprint -p` 記錄輸入法程序的基準。(3) 只打字（不按右 Shift），打出會觸發選字的拼音，直到 `pgrep -x TaipoQwenHelper` 有輸出；每 2 秒記錄兩個程序的 `phys_footprint`。(4) 停止打字，等 `pgrep` 沒有輸出（約 120 秒）。(5) 判定：子程序不存在，輸入法程序 ≤ 基準 ＋ 20 MB。只記錄數字。
- QW36：[measure] 共用選字的準確度與延遲（OD11 (a)）：`taipo-bench decision-shared`（Stage 4 第 5 項）跑 Spec 004 公開語料 `Tests/TaipoDecisionTests/Cases/eval-corpus.tsv`：真實 `TaipoQwenHelper`（設定 G）的正確率減 `ClefMini`（Qwen3-0.6B）的正確率，配對 bootstrap（10,000 次、seed 2026）95% CI 下界 ≥ −1.0 pp；輸入法端量的一次選字來回 p95 ≤ 300 ms（Spec 004 D13）。延遲只在區塊起訖的 1 分鐘 load ≤ 6 時判定，否則標 PENDING。
- QW37：[measure] 只打字時的記憶體（資訊，不設門檻，供 Owner 決定是否移除 `ClefMini`）：同一個 `taipo-bench decision-shared` 執行中，子程序 `ready` 後、第一次選字前的 `phys_footprint`（常駐），與整個語料期間的最大值；對照 `ClefMini` 在同一工具中的輸入法程序增量。另報 audio encoder 權重占子程序常駐的比例。MB = 10^6 B。


### Test plan

QW3、QW4、QW9、QW18 的列由 case file 渲染（`swift run taipo-dev render-test-plan`）。訊號全部是合成的：固定能量框格、固定種子的白雜訊或 300 Hz 正弦波。

<!-- test-plan:start Tests/TaipoVoiceTests/Cases/qwen-vad-chunk-cases.json -->
| ID | Case | Given | Expect |
| --- | --- | --- | --- |
| QW3 | digital-silence-10s | 10 秒數位靜音（合成） | 0 個請求 |
| QW3 | white-noise-60dbfs-10s | 10 秒 −60 dBFS 白雜訊（合成） | 0 個請求 |
| QW3 | white-noise-40dbfs-10s | 10 秒 −40 dBFS 白雜訊（合成） | 0 個請求 |
| QW3 | tone-bursts-control-10s | 10 秒：−30 dBFS 300 Hz 間歇音與 −60 dBFS 白雜訊交替（正向對照） | 1 個請求 |
| QW3 | absolute-threshold-minus-1db | 2 秒：90 框格 −80 dBFS、10 框格 −51 dBFS（絕對門檻 −50 的 −1 dB） | 0 個請求 |
| QW3 | absolute-threshold-plus-1db | 2 秒：90 框格 −80 dBFS、10 框格 −49 dBFS（絕對門檻的 ＋1 dB） | 1 個請求 |
| QW3 | relative-threshold-minus-1db | 2 秒：90 框格 −40 dBFS、10 框格 −31 dBFS（相對門檻 雜訊底＋10 dB 的 −1 dB） | 0 個請求 |
| QW3 | relative-threshold-plus-1db | 2 秒：90 框格 −40 dBFS、10 框格 −29 dBFS（相對門檻的 ＋1 dB） | 1 個請求 |
| QW18 | speech-7-frames | 2 秒：93 框格 −80 dBFS、7 框格 −30 dBFS（140 ms） | 0 個請求（需要 8 個框格） |
| QW18 | speech-8-frames | 2 秒：92 框格 −80 dBFS、8 框格 −30 dBFS（160 ms） | 1 個請求 |
| QW18 | short-rule-49-frames | 49 框格：10 框格 −45 dBFS、39 框格 −52 dBFS（短錄音規則） | 1 個請求（只看 −50 dBFS） |
| QW18 | standard-rule-50-frames | 50 框格：10 框格 −45 dBFS、40 框格 −52 dBFS（一般規則） | 0 個請求（需高於雜訊底＋10 dB） |
| QW18 | short-spread-5db | 30 框格：10 框格 −44 dBFS、20 框格 −49 dBFS（最大−雜訊底 5 dB） | 0 個請求 |
| QW18 | short-spread-7db | 30 框格：10 框格 −42 dBFS、20 框格 −49 dBFS（最大−雜訊底 7 dB） | 1 個請求 |
| QW18 | short-half-minus-1 | 10 框格：4 框格 −40 dBFS、6 框格 −60 dBFS（需要 ⌈10÷2⌉＝5） | 0 個請求 |
| QW18 | short-half-exact | 10 框格：5 框格 −40 dBFS、5 框格 −60 dBFS | 1 個請求 |
| QW18 | short-half-odd-minus-1 | 9 框格：3 框格 −60、4 框格 −40、2 框格 −60 dBFS（需要 ⌈9÷2⌉＝5，向上取整） | 0 個請求 |
| QW18 | short-half-odd-exact | 9 框格：2 框格 −60、5 框格 −40、2 框格 −60 dBFS | 1 個請求 |
| QW18 | floor-rank-minus-1db | 55 框格：5 框格 −80、40 框格 −45、10 框格 −36 dBFS（雜訊底取第 ⌈5.5⌉＝6 名＝−45；門檻 −35 的 −1 dB） | 0 個請求 |
| QW18 | floor-rank-plus-1db | 55 框格：5 框格 −80、40 框格 −45、10 框格 −34 dBFS（門檻 −35 的 ＋1 dB） | 1 個請求 |
| QW18 | under-one-frame | 319 個樣本 −20 dBFS（不到一個框格） | 0 個請求，不崩潰 |
| QW18 | empty | 0 個樣本 | 0 個請求，不崩潰 |
| QW9 | trim-middle | 3 秒：0–49 框格 −80、50–99 框格 −30、100–149 框格 −80 dBFS | 1 段，樣本 12,800..<35,200（兩端各留 200 ms） |
| QW9 | trim-speech-at-start | 3 秒：人聲從第 0 個樣本開始（0–49 框格） | 1 段，樣本 0..<19,200（開頭不越界） |
| QW9 | trim-speech-at-end | 3 秒＋100 個樣本：人聲到最後一個完整框格（100–149 框格） | 1 段，樣本 28,800..<48,100（結尾不越界） |
| QW4 | samples-0 | 0 個樣本 | 0 個請求 |
| QW4 | samples-159999 | 159,999 個樣本（人聲到結尾） | 1 段 159,999 |
| QW4 | samples-160000 | 160,000 個樣本 | 1 段 160,000 |
| QW4 | samples-160001 | 160,001 個樣本；5–10 秒內沒有非人聲框格 | 在 160,000 硬切；1 個樣本的尾段沒有完整框格，不送出：1 段 |
| QW4 | samples-960000 | 960,000 個樣本（60 秒）；每段 5–10 秒內沒有非人聲框格 | 6 段，各 160,000（硬切） |
| QW4 | samples-1920000 | 1,920,000 個樣本（120 秒） | 12 段，各 160,000（硬切） |
| QW4 | quietest-frame-wins | 15 秒；5–10 秒內有 −80 dBFS（第 400 框格）與 −90 dBFS（第 300 框格）兩個非人聲框格 | 切在 −90 dBFS 框格的中點 96,160：2 段 96,160 與 143,840 |
| QW4 | window-lower-bound-4.98s | 15 秒；5–10 秒附近唯一的低能量框格在 4.98 秒（第 249 框格） | 不採用：在 160,000 硬切，2 段 160,000 與 80,000 |
| QW4 | window-lower-bound-5.00s | 15 秒；唯一的低能量框格在 5.00 秒（第 250 框格） | 採用：切在 80,160，2 段 80,160 與 159,840 |
| QW4 | window-upper-bound-9.98s | 15 秒；唯一的低能量框格在 9.98 秒（第 499 框格，結束於 10.00 秒） | 採用：切在 159,840，2 段 159,840 與 80,160 |
| QW4 | window-upper-bound-10.00s | 15 秒；唯一的低能量框格在 10.00 秒（第 500 框格，超出前 10 秒） | 不採用：在 160,000 硬切，2 段 160,000 與 80,000 |
| QW4 | quietest-tie-earliest | 15 秒；5–10 秒內兩個 −90 dBFS 框格（第 300 與第 400 框格）同分 | 取較早者：切在 96,160，2 段 96,160 與 143,840 |
<!-- test-plan:end -->

QW5 的列（示意字串，不是轉錄結果）：

<!-- test-plan:start Tests/TaipoVoiceTests/Cases/qwen-join-cases.json -->
| ID | Case | Given | Expect |
| --- | --- | --- | --- |
| QW5 | ascii-ascii | `API`｜`Gateway`（示意） | `API Gateway`（加一個空格） |
| QW5 | digit-letter | `v2`｜`beta`（示意） | `v2 beta` |
| QW5 | zh-en | `用`｜`Kubernetes`（示意） | `用Kubernetes`（不加） |
| QW5 | en-zh | `Kubernetes`｜`部署`（示意） | `Kubernetes部署` |
| QW5 | zh-zh | `今天`｜`下午`（示意） | `今天下午` |
| QW5 | punct-left | `好。`｜`OK`（示意） | `好。OK`（標點旁不加） |
| QW5 | punct-right | `OK`｜`, go`（示意） | `OK, go`（標點旁不加） |
| QW5 | empty-middle | `API`｜空｜`Gateway` | `API Gateway`（只有一個空格） |
| QW5 | empty-edges | 空｜`API`｜空 | `API`（沒有多餘空格） |
| QW5 | all-empty | 空｜空 | 空字串 |
<!-- test-plan:end -->

QW33 的列（Stage 4 選字協定框；候選是示意字串）：

<!-- test-plan:start Tests/TaipoVoiceTests/Cases/qwen-decision-frame-cases.json -->
| ID | Case | Given | Expect |
| --- | --- | --- | --- |
| QW33 | score-one-candidate | 版本 2 `score`：前綴與 1 個候選（示意） | 往返後相同；標頭版本 2、型別 0x03 |
| QW33 | score-eight-candidates | 8 個候選：中文、英文、4 位元組 UTF-8 字元與空字串（示意） | 往返後相同，順序不變 |
| QW33 | score-empty-prefix | 前綴是空字串、2 個候選 | 往返後相同 |
| QW33 | score-zero-candidates | 0 個候選 | 送出前拋錯 |
| QW33 | score-nine-candidates | 9 個候選（上限 8） | 送出前拋錯 |
| QW33 | score-payload-at-cap | 內容剛好 16,384 位元組（ASCII 前綴補滿） | 接受，往返後相同 |
| QW33 | score-payload-over-cap | 內容 16,385 位元組 | 送出前拋錯；讀取端看到這個長度也拒絕 |
| QW33 | scores-roundtrip | 版本 2 `scores`：−1.5、−∞、0、−123.456，推論 12.5 ms | 往返後位元相同（−∞ 原樣） |
| QW33 | scores-count-mismatch | 請求 4 個候選，回應 3 個分數 | 協定錯誤 |
| QW33 | scores-malformed-length | `scores` 內容長度不是 12 ＋ 8 × 分數數 | 協定錯誤 |
| QW33 | v1-reader-score | 標頭版本 1、型別 0x03（`score`） | 版本 1 讀取端：未知型別（協定錯誤） |
| QW33 | v1-reader-scores | 標頭版本 1、型別 0x84（`scores`） | 版本 1 讀取端：未知型別（協定錯誤） |
| QW33 | score-reader-valid | 讀取端：手寫的 `score` 內容，宣告 2 個候選，長度剛好（正向對照） | 接受 |
| QW33 | score-reader-zero-count | 讀取端：手寫的 `score` 內容宣告 0 個候選 | 協定錯誤 |
| QW33 | score-reader-nine-count | 讀取端：手寫的 `score` 內容宣告並帶 9 個候選（上限 8） | 協定錯誤 |
| QW33 | score-reader-trailing-byte | 讀取端：手寫的 `score` 內容在最後一個候選後多 1 個位元組 | 協定錯誤 |
| QW33 | scores-body-too-long | 讀取端：`scores` 宣告 1 個分數，但帶 2 個 f64 | 協定錯誤 |
<!-- test-plan:end -->

## Open Decisions（2026-11-24 定案，見各項）

1. **OD1 — 預覽引擎**：**Owner 定案（2026-11-24）：選項 B。**
   - 選項 A：SenseVoice 預覽 ＋ Qwen 定稿。記憶體約 0.66–0.68 GB ＋ 1.20 GB ≈ 1.9 GB 同時在記憶體（Evidence 4、5 相加，推論）。違反 Spec 030 FC2 與 Spec 031 Behavior 8（預覽只用選用的引擎）；要兩個子程序；放開時文字會從 SenseVoice 跳成 Qwen。
   - **選項 B（建議）：預覽與定稿都用 Qwen。**一個子程序，峰值約 1.20 GB（Evidence 5）。每次預覽約 0.22–0.42 s（推論），所以間隔放寬為 800 ms。暫定文字與定稿一致。Stage 0 條件 5 不通過時改走 D。
   - 選項 C：CTC 預覽。沒有可用的模型：要訓練（Evidence 13），或下載 0.14–0.52 GB 的 CTC 模型（混說 MER 未知），記憶體再加上去。
   - 選項 D（B 的備案）：Qwen 不做預覽，浮動條只顯示波形。峰值約 1.20 GB，不多用 GPU。
2. **OD2 — 是否保留 SenseVoice**：**Owner 定案（2026-11-24）：先保留 SenseVoice（暫採選項 B），Stage 0 量完預覽成本與記憶體後再決定是否改採 A。**理由：SenseVoice 峰值約 0.68 GB，是低記憶體裝置的備案；Qwen 預覽成本尚未實測（Stage 0 條件 5）。
   - **選項 A（建議）：Stage 3 通過後，從輸入法的引擎選項移除 SenseVoice。**程式碼保留給 `taipo-asr` 評測與路由研究。理由：FunASR 授權不確定（Evidence 11）；少一個引擎就少一條測試與維護路徑。移除選項屬於刪除，需 Owner 核准。
   - 選項 B：兩者長期都可選。
   - 選項 C：兩段式路由（S4）。部署版保留 83% 增益、送出 52%（Evidence 12）；峰值至少等於 all-Qwen（推論）；需要更大的 tuning 集。建議另開 spec。
3. **OD3 — 語言**：**強制中文（建議）**；替代：auto 加修正語言偵測。理由：auto 在 `common_voice_zh_tw` 有 18 句空輸出（Evidence 1）。代價：純英文句較差。
4. **OD4 — VAD**：
   - **選項 A（建議）：內建能量判斷。**零下載；純 Swift 邏輯，可在 CI 測，日後可移到 Rust（FQ13）。風險：吵雜環境會誤判為人聲，這時仍可能出 1 個字（Evidence 8）。最短語音長度建議 300 ms。**Owner 定案（2026-11-24）：選項 A，採用 Stage 0 第 2 輪的 v2 規則，最短語音 150 ms（8 個框格），見 Behavior 5。**
   - 選項 B：Silero VAD（MIT）。要下載模型檔並經 Owner 核准；要一個 ONNX runtime。
   - 選項 C：FSMN-VAD。FunASR 授權，與 FQ10 衝突。
5. **OD5 — 權重**：
   - **選項 A（建議先試）：把本機快取的 moona3k 檔轉成 `mlx-audio-swift` 能讀的格式。**零下載；這就是 Evidence 1 量過的權重。風險：audio tower 是 8-bit，`mlx-audio-swift` 是否支援混合精度未知；要寫轉檔程式。
   - 選項 B：下載 `mlx-community/Qwen3-ASR-0.6B-4bit`（708 MB，Apache-2.0）。需 Owner 核准，並驗證檔案大小與雜湊；Evidence 1 不是在這份權重上量的，所以 MER 要重量（QW19）。
   - 注意：Stage 0 也需要取得 `mlx-audio-swift` v0.2.1、`mlx-swift` ≥ 0.33.0、`swift-transformers` ≥ 1.4.0 的原始碼。這些也是下載，需一併核准。
6. **OD6 — 相依升版與套件配置**：
   - **選項 A（建議）：`TaipoQwenHelper` 放在獨立的 SwiftPM 套件。**主套件維持 `mlx-swift` 0.32.3、`mlx-swift-lm` 3.32.3、`swift-transformers` 1.3.5，`ClefMini` 不受影響。代價：Spec 033 的協定 target（`TaipoVoiceHelperProtocol`，沒有外部相依）要搬成本機的獨立套件，讓兩邊都能引用；`install-ime.sh` 多一次建置；磁碟上有兩份 MLX。
   - 選項 B：主套件就地升版。`mlx-swift` 0.33 會強迫 `mlx-swift-lm` 升版（Evidence 10）。回歸檢查：QW29 前 5 名逐筆相同，並重量 Spec 004 的 D 類預算。
7. **OD7 — 子程序設計**：
   - **選項 A（建議）：新的執行檔 `TaipoQwenHelper`，沿用 Spec 033 的子程序執行環境與框協定（版本 2）。**
   - 選項 B：把 MLX 加進現有的 `TaipoVoiceHelper`，一個執行檔載入兩種模型。代價：Spec 033 的子程序也要 `xcodebuild` 與 metallib；SenseVoice 使用者也要載入 MLX 函式庫。
   - 選項 C：同程序（S2），已否決（Evidence 7）。
8. **OD8 — Budget 數字**（**Owner 定案（2026-11-24）：採用建議值**；全部是推論建議值，Stage 0 實測後可再調；Python 參考值見 Evidence 4–6）：
   - 單次語音峰值（兩個程序合計，decision model 關閉）：**暫時 ≤ 1,300 MB**，只對 Qwen 引擎。假設輸入法程序基準 ≤ 100 MB（尚未量測），所以子程序單獨 ≤ 1,200 MB（Stage 0 條件 4）。Spec 030 Z10 的 850 MB 對其他引擎不變。
   - 例外的重審條件：2027-03-31，或下一個語音引擎 spec 草擬時，以先到者為準。屆時目標回到 850 MB，或由 Owner 重新核准。
   - 閒置後：子程序不存在，輸入法程序 ≤ 基準 ＋ 20 MB。
   - 放開到送字：5 秒句 p50 ≤ 400 ms、p95 ≤ 700 ms；60 秒 p95 ≤ 3,000 ms。
   - 冷啟動：p50 ≤ 800 ms、p95 ≤ 1,200 ms；首次執行 p95 ≤ 2,000 ms。
   - 預覽：I_Q = 800 ms；更新延遲 p50 ≤ 1,000 ms、p95 ≤ 1,600 ms；定稿延遲增加 p95 ≤ 300 ms。
   - parity：≤ 1.0 pp。
9. **OD9 — iOS**：
   - **選項 A（建議）：本 spec 不含 iOS。**iOS 照裝置端計畫，先在 iPhone 上量同程序反覆辨識的記憶體。擋門、切段、接合寫成純邏輯，之後隨 Rust 核心移植。
   - 選項 B：iOS 主 App 內用 `mlx-audio-swift`（宣告支援 iOS 17）。同程序卸載殘留 0.36–0.67 GB（Evidence 7，Mac 數字），iPhone 上可能被系統結束；沒有 iPhone 量測。
   - 選項 C：Rust 加 ONNX Runtime 跑 int8，三個平台共用。int8 峰值 1.90–2.13 GB（Evidence 3），太大。
10. **OD10 — 修改其他 spec 的時機**：建議 Stage 3 通過後，在同一個 PR 修改 Spec 030 Z10（Qwen 的暫時上限）、Spec 031 J17、J18、J20（Qwen 的數字）與 Spec 033 Behavior 1、8、13（第二個子程序、協定版本 2）。
11. **OD11 — 選字與語音共用一個 LLM**：**Owner 定案（2026-11-24）：共用，採方案 C**（子程序閒置 120 秒後結束；冷啟動期間略過選字）。前提是 Stage 0 條件 8 通過。方案 A（不共用）：閒置約 430 MB、說話約 1.6 GB；方案 B（共用且常駐）：閒置實測 848–854 MB，已否決；方案 C：閒置約 50 MB、打字期間約 900 MB、說話約 1.29 GB（推論）。代價：閒置後重新打字的前 340–490 ms（冷啟動 p50／p95，實測）沒有模型選字。
   - 做法：Qwen3-ASR 的 decoder 兼做選字（取代輸入法程序內的 Qwen3-0.6B decision model），子程序閒置 120 秒後結束；選字在子程序 ready 前不等待。
   - 證據：`vcore-shared-llm-decision-asr-2026-11-24.md`（Python MLX 實測）：兩者結構相同但權重不同，不能互換、也不能用 LoRA 接；ASR decoder 只用文字選字 87.9% 對 Qwen3-0.6B 86.3%，差 +1.59 pp，95% CI [+0.20, +3.05]；延遲 p95 約 120 ms。
   - 記憶體（推論）：說話時合計峰值約 1.63 GB 降到約 1.30 GB；閒置合計約 0.43 GB 升到約 0.55 GB。實測基準：Spec 033 Stage 3 輸入法程序不載入 decision model 時 32–53 MB，載入時 405–460 MB。
   - 影響：QW21 不變（閒置後子程序不存在）；選字也會讓子程序啟動並重設閒置計時；Spec 004 的 decision model 出處另開 spec 或在本 spec Stage 1 修訂。

12. **OD12 — Stage 5 的四項決定**：**Owner 定案（2026-11-25）：D1–D4**，全文與做法見「Stage 5」。D1 共用選字不看語音設定；D2 任何子程序失敗後，選字最多每 120 秒重新啟動一次；D3 Mac 用 audio encoder 8-bit，權重在本機以腳本產生（散布方式未定）——QW44 不通過後，Owner 改為先不建立 8-bit 目錄（2026-11-25，見「Stage 5 紀錄」）；D4 只為選字啟動時不載入 encoder，`memoryLimit` 由權重大小計算。

## Non-goals

- 兩段式路由（OD2 選項 C）。
- 訓練 CTC 頭、小型解碼器或擴散 LM。
- Qwen3-ASR int8（sherpa-onnx）與 1.7B。
- `mlx-audio-swift` 的串流 API；錄音中先定稿已完成的段。
- Qwen 的使用者詞彙偏置（Spec 032 只針對 SenseVoice CTC）。
- 修改 Breeze、英文模式（Spec 013）、按住／免持、60 秒上限、浮動條外觀。
- iOS（OD9）。
- 起草本 spec 時下載任何模型、函式庫或套件，或執行 `swift build`、`scripts/install-ime.sh`。

## Future work（不在本 spec 範圍，不投入）

- **追蹤三元或低位元的語音辨識模型（Owner 同意，2026-11-26）。**
  - 背景：三元量化（每個權重只有 −1、0、1，約 1.58 bit）的權重大約是 4-bit 的 40%。前提是模型以三元格式訓練（例如 BitNet b1.58 的做法）；直接把現有模型壓成三元，品質損失大，小模型更大（推論）。
  - 現況：沒有找到三元版的中英語音辨識模型；MLX 與 sherpa-onnx 都沒有三元的運算核心；本 spec 的 8-bit encoder（QW44）已不通過。
  - 觸發條件：出現公開、授權可商用的三元或 2-bit 版 SenseVoice、Qwen3-ASR，或同級的中英語音辨識模型，且有 MLX 或 sherpa-onnx 的執行支援。
  - 觸發後要量：在 Spec 034 的公開語料上比較 MER（混合錯誤率）與幻覺數；量 helper 峰值 footprint。理論估計 Qwen helper 可從約 536 MiB 降到約 250 MiB（推論，未量測）。
