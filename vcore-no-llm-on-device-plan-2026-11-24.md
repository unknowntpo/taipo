# 不用大型語言模型的裝置端計畫（iPhone 優先，附跨平台）（2026-11-24，Draft）

## 結論（5 行）

1. 注音打字現在就不依賴大型語言模型：decision model 預設關閉，iOS 鍵盤也沒有連結 `TaipoDecision`（實測：讀程式碼）。
2. 關掉 decision model 的代價只在 zh-typo 類：第一名正確率從 87.5% 掉到 66.8%（−20.7 pp）。zh-en 與 mixed 類沒有差別。這組數字是無上下文量測（實測，2026-10-19）。
3. 第一個實驗：用 Qwen3-0.6B 離線替 11.9 萬個詞打分數，存成靜態詞頻表，在裝置上取代 LLM。不需要下載新東西（推論可行，待量測）。
4. 鍵盤擴充最大的記憶體成本是詞庫：Mac 上約 30 MB 屬於 malloc 髒頁（dirty memory）。改成 mmap 的二進位詞庫，可望降到個位數 MB（髒頁為實測；可省多少屬推論）。
5. 語音仍需要 SenseVoice（237 MB）。目前沒有任何數字是在 iPhone 上量的。iOS 不能用 Spec 033 的子程序做法（推論），所以「卸載後記憶體不回落」是 iPhone 的第一個風險。

## 0. 名詞與量測環境

- **decision model**：Spec 004 的 `ClefMini`。它用 Qwen3-0.6B 替候選詞打語言分數。本報告中「LLM」一律指它。
- **髒頁（dirty memory）**：程序寫過的記憶體頁。iOS 以 `phys_footprint` 計算記憶體，它計入髒頁與壓縮頁，不計入唯讀 mmap 檔案的乾淨頁（clean memory）。來源：WWDC18 Session 416「iOS Memory Deep Dive」 https://developer.apple.com/videos/play/wwdc2018/416 ；`phys_footprint` 與 Xcode 記憶體量表一致 https://developer.apple.com/forums/thread/105088 。
- **鍵盤擴充**：iOS 的 custom keyboard extension。記憶體上限約 50–70 MB，這是社群實測值，Apple 沒有公開 https://github.com/getdictus/dictus-ios/issues/555 。
- 本報告新做的量測：
  - 機器：MacBookPro18,3（M1 Pro，32 GiB），macOS 26.3。
  - 時間：2026-11-24 00:09–00:11（Asia/Taipei）。load average 7.8–14.9（同機有其他 agent）。
  - repo commit：`c4df594`。`Sources/TaipoCore` 最後修改於 `2c1c83d`，所以既有的 debug 執行檔與 HEAD 的 TaipoCore 相同。
  - 執行檔：`.build/arm64-apple-macosx/debug/taipo`（**debug 組態**，未最佳化；本報告沒有建置任何東西）。
  - `--user-dict` 指向不存在的 scratchpad 檔案，所以沒有讀取 `user.json`。
- 其他數字引自既有報告與 spec，每個都附出處與當時條件。

## 1. 使用 LLM 或大型模型的元件盤點

| 元件 | 用途 | 呼叫方式（程式碼） | 是否出貨 | 記憶體／延遲（出處） |
| --- | --- | --- | --- | --- |
| `ClefMini`（Qwen3-0.6B-MLX-4bit，317 MB 磁碟） | 有歧義時，替最多 5 個候選打語言分數，重排第一名 | `ClefMini.swift:105-212`：只做 prefill，分數 = 候選 token log 機率的**總和**（`:127`、`:207`）；總分 = −編輯懲罰 + λ×分數，λ=2（`:26`、`:94`）。觸發條件 `Decision.swift:57-62`；開關預設關閉 `Decision.swift:18-19`；IME 載入 `TaipoIMEApp/main.swift:46-57`；上下文 = 游標前 20 字 `TaipoIMEApp/main.swift:377-382` | macOS 出貨，預設關閉；iOS 不連結（`feat/ios-testflight` 的 `iOS/project.yml` 只依賴 `TaipoCore`、`TaipoIME`） | 峰值 footprint 468–521 MB（cache 上限 32 MB）；無上限時 803–811 MB；p50 127–147 ms、p95 131–217 ms（Spec 004 量測表，`/usr/bin/time -l`，1058 次決定，M1 Pro，2026-11-06 與 2026-11-12，load 96–163）。exp0b 的 `post-clef-only` 約 461 MiB |
| `clef-flash-4bit`（6.2 GB） | 只當評估上限參考 | 程式碼中沒有引用（grep `Sources`） | 不出貨，只在磁碟上 | — |
| SenseVoice-Small int8（`model.int8.onnx` 237,115,547 B） | 語音辨識（實驗旗標） | `SenseVoiceRecognizer.swift:24-49` 經 `TaipoSherpa` 呼叫 sherpa-onnx v2.0.3，4 threads（`:18`）；閒置 120 秒卸載（`:73`）；路由 `VoiceRecognizerRouter.swift:93-151` | macOS 實驗旗標 | 整批辨識峰值 656–761 MB（Exp 2，`/usr/bin/time -l`，n=300/350，load 45–136）；第一輪「建立→辨識→銷毀」後 302 MB，16 輪後 961 MB 不回落（Z10，C 探針）。RTF 0.017–0.043 |
| Breeze-ASR-25 q5_0（1.08 GB）／q4_0（0.89 GB） | 語音辨識（預設引擎） | `WhisperRecognizer.swift:77-85`（whisper.cpp，Metal，flash_attn） | macOS 出貨，模型另外下載 | 峰值約 1.87–2.08 GB；RTF 0.26–0.49（Exp 2） |
| Breeze WhisperKit Core ML（1.0 GB 磁碟） | — | `Sources` 中沒有引用 | 只在磁碟上 | 未量測 |
| Streaming Zipformer bilingual int8（encoder 182 MB） | Exp 0-B／Exp 1 的候選 | `taipo-asr/Engines.swift`、`taipo-bench` | 只用於評估 | 峰值約 400–425 MB；MER 19.77%（SenseVoice 8.88%）→ **已淘汰**（Exp 1、Exp 2，`common_voice_zh_tw`） |
| 注音詞庫 `zh.tsv`（2,327,160 B，118,604 行）＋ `en.tsv`（1,281,586 B，97,227 行） | 引擎本身，不是模型 | `Lexicon.swift:46-81` 把整個 TSV 讀進 `Data`，每筆轉成 Swift `String`＋`Float`（`Trie.swift:1-14`） | 兩平台都出貨 | 見下方實測 |
| OpenCC 表（1.0 MB） | 語音結果轉繁體 | `OpenCCConverter.swift` | 出貨 | 未單獨量測 |

**本報告新量測（詞庫，實測）**：

| 條件 | 輪數 | `peak memory footprint` | max RSS | real |
| --- | --- | --- | --- | --- |
| 1 個按鍵字串 | 1 | 28,165,376 B | 33,832,960 B | 1.53 s |
| 200 個按鍵字串（`eval-corpus.tsv` 前 200 行） | 3 | 32,261,440–35,194,240 B | 37,912,576–40,828,928 B | 5.34–6.17 s |

- 工具：`/usr/bin/time -l`。執行檔是 debug 組態，延遲數字不能當成 release 或 iPhone 的延遲。
- `footprint -p`（同一程序，200 鍵）：總計 32 MB，其中 `MALLOC_SMALL` 22 MB 髒頁、`MALLOC_LARGE` 7.9 MB 髒頁；`mapped file` 只有 80 KB 乾淨頁。
- 解讀：詞庫幾乎全部是 heap 髒頁。改成 mmap 唯讀檔案後，這些頁會變成乾淨頁（推論，待量測）。

**數字衝突，請注意**：`docs/specs/004-decision-model/evidence/eval.txt` 寫「D14 resident with model: 69 MB」，與 Spec 004 量測表的 468–521 MB 峰值、exp0b 的 461 MiB 不一致。69 MB 可能是 MLX 權重放在 GPU／mmap 前的 RSS 讀數。本報告採用 footprint 數字。

**規格與程式碼不一致**：Spec 004 Behavior 2 寫「平均 token log 機率」，程式碼是「總和」（`ClefMini.swift:99`、`:127`）。總和會偏好 token 少的候選。替代方案要對照的是程式碼的行為。

## 2. 正確率基準：LLM 到底贏在哪裡

`docs/specs/004-decision-model/evidence/eval.txt`（`taipo-bench decision`，2026-10-19，commit `d0d7fd9`）：

| 類別 | n | 只用引擎 | 引擎＋LLM（λ=2） | 有歧義 | 正解在前 5 名 |
| --- | --- | --- | --- | --- | --- |
| mixed | 10 | 100.0% | 100.0% | 1 | 100.0% |
| zh-en | 96 | 87.5% | 87.5% | 11 | 95.8% |
| zh-typo | 1402 | 66.8% | 87.5% | 794 | 97.2% |

- 2026-11-12 重量（`origin/main` `660654c`，load 96–163）zh-typo 為 86.2%（Spec 004 量測表）。
- **這是無上下文的量測**：`taipo-bench/main.swift:129` 傳入 `context: ""`。產品傳入游標前 20 字（`TaipoIMEApp/main.swift:355`、`:380`）。
- zh-typo 有 1317／1402 筆（93.9%）答案是 6 bytes，也就是 2 個漢字的詞（`awk length`，實測）。
- 推論：
  - LLM 在這份語料上的價值，是「一個 2 字詞本身有多常見、多自然」的先驗，不是上下文理解。
  - 這種先驗可以預先算好，存成靜態表。這是 §3 實驗 K1 的依據。
  - 這份語料不能證明上下文有沒有用。要判斷 n-gram 是否值得做，必須另外建立有上下文的公開評估集（§5 K3）。

## 3. 替代方案（不用 LLM 或改用小模型）

### 3.1 注音路徑（鍵盤擴充）

| # | 方案 | 預期記憶體 | 正確率風險 | 工作量 | 授權 |
| --- | --- | --- | --- | --- | --- |
| A | 只用引擎（現況） | 0 MB 額外 | zh-typo −20.7 pp（實測） | 0 | 已登記 |
| B | **LLM 蒸餾成靜態詞分數**：在 Mac 上用 `ClefMini.languageScores(context: "")` 替 `zh.tsv` 每個詞打分數，加一欄 `llm_logp`；裝置上用它取代或混合 `phrase.occ` 頻率 | 每詞 1–2 bytes，11.9 萬詞約 0.2 MB；mmap 後幾乎沒有髒頁（推論） | 低到中：對 2 字詞語料可望接近 LLM（推論）；多詞組合時是各詞分數相加，與 LLM 整句打分不同 | 小：重用 `languageScores` 與 `taipo-bench decision` 迴圈 | Qwen3-0.6B 為 Apache-2.0（Spec 004 Example 表）；分數是衍生資料，需要 Owner 確認可出貨 |
| C | **重調引擎參數**：`Decoder.editPenalty`（`Decoder.swift:51`）、λ、頻率平滑 | 0 MB | 低；收益可能有限（推論） | 很小 | — |
| D | **詞 bigram／字 3-gram**（mmap 量化字典樹，例如 8-bit 量化機率） | 檔案 5–30 MB，髒頁接近 0（推論）；Spec 032 OD10 建議 ≤ 30 MB | 中：需要有上下文的評估集才能證明有效 | 中到大 | **`zh.tsv` 只有單詞頻率**（`Lexicon.swift:13`），既有資料做不出 bigram。Spec 032 OD10 選項 A 不成立，必須走 B（新語料，需 Owner 核准下載與授權）。另一選項：用 Qwen3 生成合成文本再計數（無新下載，但品質未知）。KenLM 是 LGPL-2.1 且是新下載 https://github.com/kpu/kenlm ，建議自寫計數器 |
| E | **小型重排分類器**（logistic regression 或數 KB 的 MLP；特徵：編輯種類、頻率、B 的分數、使用者歷史） | < 1 MB | 中：特徵不含上下文時，上限接近 B | 中 | 自有 |
| F | 使用者學習（現有 `UserDictionary`，Spec 008） | 依使用量，目前 < 1 MB（推論） | 只改善重複輸入 | 已存在 | 自有 |
| G | 縮小的 LLM（Core ML／ANE 上的 0.1–0.5B 模型、int4） | 最少 100 MB 以上（推論） | — | 大 | — |

- G 不適合鍵盤擴充：最小的可用模型也超過 50–70 MB 上限（推論）。若要保留 LLM，只能放在主 App，並透過 App Group 傳結果，延遲與耗電不划算。
- 建議順序：C → B → E；D 只在 K3 證明上下文有價值時才做。

### 3.2 語音路徑（主 App）

| # | 方案 | 預期記憶體 | 正確率風險 | 工作量 | 授權 |
| --- | --- | --- | --- | --- | --- |
| V1 | SenseVoice int8 經 sherpa-onnx（現況） | Mac 峰值 302 MB（單輪）到 656–761 MB（整批）；iPhone 未量 | 基準：`common_voice_zh_tw` MER 8.88%（實測） | 需建置 iOS 版 sherpa-onnx | FunASR Model License（Owner 尚未定案，Spec 032 OD 第 4 點）；sherpa-onnx Apache-2.0 |
| V2 | 限制單段長度（VAD 切段，例如每段 ≤ 10 秒） | 推論可壓低峰值：Exp 2 的峰值高於 Z10 單輪，推論來自長句的中間張量 | 切點可能切斷詞 | 小 | — |
| V3 | SenseVoice Core ML 版（INT8 225 MB） https://huggingface.co/korakotlee/sensevoice-small-coreml | 未知；Core ML 權重可能以 mmap 載入（推論） | 未知，需要重跑 Tier 1 | 中 | 第三方轉換，需查證；新下載需核准 |
| V4 | Paraformer-zh-small（sherpa-onnx `sherpa-onnx-paraformer-zh-small-2024-03-09`，int8） https://k2-fsa.github.io/sherpa/onnx/paraformer/index.html | 未查到檔案大小；「約 20–25 MB」只是搜尋摘要的推估，**未證實** | 高：以簡體普通話資料訓練，台灣口音與中英夾雜未知 | 中 | FunASR 系列，同 V1 |
| V5 | Streaming Zipformer（bilingual、14M） | bilingual 約 400 MB 峰值（實測） | **已淘汰**：MER 19.77%（實測）；14M 版本未量，推論更差 | — | Apache-2.0 |
| V6 | Apple `SpeechTranscriber`／`DictationTranscriber` | 模型由系統管理，不計入 App（推論） | zh-TW 是否支援未查證；有開發者回報 iPhone 11 不支援 https://developer.apple.com/forums/thread/802863 | 小 | 系統 API |
| V7 | 改用直接 ONNX Runtime 或關閉 arena | Z10 已證實關閉 arena 無效（實測） | — | — | — |

- Breeze-ASR-25 不適合 iPhone：峰值約 1.9–2.1 GB（實測，Mac）。
- iOS App 不能啟動子程序（推論，依 App Store 沙箱規則，需查證），Spec 033 的做法無法移植。所以 iPhone 上要先量：同一程序內反覆辨識，記憶體是否像 Z10 一樣上升。
- 推論：若會上升，可行的對策只剩「整個 App 被系統回收後重啟」，或改用 V3／V6。

## 4. 記憶體預算

### 4.1 鍵盤擴充（注音，目標 iPhone 12，4 GB）

| 項目 | 目前（Mac debug 實測） | 目標（推論） |
| --- | --- | --- |
| UIKit 鍵盤本身＋程式碼 | 未量 | ≤ 20 MB |
| 詞庫（zh＋en） | 約 30 MB 髒頁 | ≤ 6 MB 髒頁（mmap 二進位格式） |
| 靜態詞分數（B）或 n-gram（D） | — | 乾淨頁；髒頁 ≤ 1 MB |
| 解碼工作記憶體＋使用者詞典 | 包含在上列 | ≤ 5 MB |
| **總 `phys_footprint` 峰值** | — | **≤ 35 MB**（約為 50 MB 下限的 70%，保留餘裕） |

要量測的項目：

1. iPhone 12 上鍵盤擴充的 `phys_footprint` 峰值與常駐值。工具：Instruments（VM Tracker、Allocations）與 `task_info(TASK_VM_INFO)`；同時記錄 `os_proc_available_memory()`。
2. 鍵盤冷啟動到第一個候選出現的時間。鍵盤擴充常被系統結束並重啟，詞庫載入時間就是使用者感受的延遲。
3. 按鍵處理 p95 ≤ 16 ms（沿用 Spec 002 I17）。
4. 是否出現 jetsam 事件報告（Settings → Privacy → Analytics）。
5. 髒頁與乾淨頁的分布，證明 mmap 檔案沒有被計入。

### 4.2 主 App（語音）

| 狀態 | 目標（推論，待 Owner 定） |
| --- | --- |
| 錄音＋辨識峰值（前景） | ≤ 350 MB |
| 錄音中、App 在背景 | ≤ 350 MB，且 10 分鐘內不被回收 |
| 閒置 | ≤ 60 MB，或模型已卸載且記憶體回落 |

要量測的項目：

1. 載入時間、`phys_footprint` 峰值、RTF、放開到出字延遲（同 `vcore-ios-voice-feasibility-plan-2026-11-23.md` I1）。
2. 同一程序內連續 20 次辨識的記憶體曲線（Z10 的 iPhone 版）。
3. 背景錄音時，前景宿主 App 是否被回收。
4. 10 分鐘的耗電與溫度。

## 5. 建議實驗順序

| # | 實驗 | 方法 | 通過條件（建議，待 Owner 定） | 狀態 | 需要 Owner 核准 |
| --- | --- | --- | --- | --- | --- |
| K0 | 詞庫 release 基準（Mac） | release 組態 `taipo batch` 跑 `eval-corpus.tsv`，量 footprint、載入時間 | 只記錄基準 | 未做（需要建置，本次禁止） | 否 |
| K1 | 靜態 LLM 詞分數（3.1 B） | Mac 上用現有 Qwen3-0.6B 替 `zh.tsv` 每個詞打分；`taipo-bench decision` 加一個查表 decider；λ 只在一半語料上調，另一半報告 | zh-typo ≥ 84%（落後 LLM ≤ 3.5 pp）；zh-en、mixed 不退步 | 推論可行，未量 | 否（模型已在磁碟上）；分數表出貨前需確認 |
| K2 | 引擎參數重調（3.1 C） | 同一語料格點搜尋 | zh-typo 提升 ≥ 3 pp 且不退步 | 未做 | 否 |
| K3 | 有上下文的公開評估集 | 從 Tier 1 以外、可商用的公開文本造句，加上鄰鍵錯字；不可使用 Tier 1／Tier 2 參考文本、`user.json`、`private/` | ≥ 1,000 句；LLM 帶上下文與不帶上下文的差距 ≥ 3 pp 才做 K5 | 未做 | 是：文本來源與授權 |
| K4 | mmap 二進位詞庫 | 建置時把 TSV 編成二進位字典樹，執行時 `mmap` | Mac 上詞庫髒頁 ≤ 6 MB；候選結果與現況逐筆相同 | 未做 | 否 |
| K5 | n-gram（3.1 D） | 只在 K3 證明上下文有價值時做 | 在 K3 上比 K1 多 ≥ 3 pp；檔案 ≤ 30 MB | 未做 | 是：語料下載與授權；KenLM 若使用需核准（LGPL） |
| K6 | iPhone 12 鍵盤擴充量測 | `feat/ios-testflight` 的 `TaipoKeyboard`，加入 K1＋K4 | footprint 峰值 ≤ 35 MB；按鍵 p95 ≤ 16 ms；冷啟動到第一個候選 ≤ 300 ms | 未做 | 是：測試機與 E 線協調 |
| V-A | iPhone SenseVoice（I1）＋同程序反覆辨識 | 見 4.2 | 峰值 ≤ 350 MB；20 輪後不超過第 1 輪 +50 MB | 未做 | 是：iOS 版 sherpa-onnx 建置或下載；FunASR 授權 |
| V-B | 切段（3.2 V2） | Mac 上先跑 Tier 1，再上 iPhone | 峰值下降 ≥ 30%；MER 退步 ≤ 0.5 pp | 未做 | 否（Mac 部分） |
| V-C | `SpeechTranscriber` 對照（I4） | 同一批 Tier 1 句子 | 只比較 | 未做 | 否 |
| V-D | Core ML SenseVoice、Paraformer-small | 只在 V-A 失敗時做 | 同 V-A，且 MER 不比 V1 差 1 pp 以上 | 未做 | 是：新下載 |

## 6. 跨平台（Windows、Android）

### 6.1 各模組的平台依賴（實測：讀 `import`）

| 模組 | import | 可攜性 |
| --- | --- | --- |
| `TaipoCore`（解碼、詞庫） | `Foundation` | 高。只用 `Data`、`FileManager`、`Bundle.module` |
| `TaipoIME` | `Accelerate`、`Foundation` | 中。`Accelerate` 只在 `Voice.swift:1`、`:237-262`（vDSP 做 DFT，用來偵測語音能量），可換成純 Swift FFT 或 KissFFT |
| `TaipoSherpa` | `Darwin`、`Foundation` | 中。用 `dlopen` 載入 `libonnxruntime.dylib`（`SherpaBridge.swift:133-139`）；Windows 需改成 `LoadLibrary`，Android 用 `Glibc`／Bionic 的 `dlopen` |
| `TaipoSpeech`（評估） | `CryptoKit`、`Foundation` | 低到中。`CryptoKit` 是 Apple 專有（`EvalStats.swift:1`、`:527`），可換 `swift-crypto`。它只用於評估，不必出貨 |
| `TaipoVoice` | `AVFoundation`、`CoreAudio`、`os`、`whisper` | 低。錄音（`MicrophoneRecorder.swift:1`）與靜音（`CoreAudioOutputMute.swift:1`）都要每平台重寫 |
| `TaipoDecision` | `MLX`、`MLXLLM` | 無。MLX 只支援 Apple silicon |
| `TaipoIMEApp`、`TaipoSettingsApp` | `AppKit`、`InputMethodKit`、`SwiftUI` | 無。每平台重寫 UI 與輸入法框架 |

- 修正派工訊息：`TaipoSherpa` 與 `TaipoSpeech` 並非沒有 Apple 框架；前者用 `Darwin`，後者用 `CryptoKit`。

### 6.2 每個平台需要什麼

- **Windows**：
  - 輸入法框架是 TSF（Text Services Framework）。text service 是 COM DLL，由 TSF 載入到每個應用程式的程序中，並受該 App container 的限制 https://learn.microsoft.com/en-us/windows/win32/tsf/text-services-framework ， https://learn.microsoft.com/en-us/windows/apps/develop/input/input-method-editor-requirements 。
  - 推論：DLL 會在每個打字的程序裡各載入一份，所以詞庫要 mmap 共用；語音模型不應放在 DLL 裡，要放在獨立的常駐程序，透過 IPC 傳結果（與 Spec 033 同一結構）。
  - 錄音：WASAPI（推論，未查文件）。
- **Android**：
  - 輸入法是 `InputMethodService`，在自己的 App 程序中執行（推論）。
  - 麥克風：IME 程序可以宣告 `RECORD_AUDIO`。Android 12 的 while-in-use 例外清單包含「裝置目前的輸入法」 https://developer.android.com/about/versions/12/foreground-services 。Android 11 是否相同未查證 https://developer.android.com/about/versions/11/privacy/foreground-services 。執行期權限要由 Activity 請求（推論）。
  - 所以 Android 可以在鍵盤內直接錄音，不需要 iOS 的「跳主 App」流程（推論）。
  - 記憶體：Android 沒有固定的 IME 上限；native 記憶體不計入 Java heap，但低記憶體時程序會被結束（推論，未查文件）。
- **sherpa-onnx**：官方支援 Windows、Android、iOS 的 x64／arm64，並提供穩定的 C API（`c-api.h`）https://github.com/k2-fsa/sherpa-onnx ， https://k2-fsa.github.io/sherpa/onnx/ 。iOS 需要自行編譯 https://pkg.go.dev/github.com/csukuangfj/sherpa-onnx@v1.12.1 。

### 6.3 共用核心怎麼打包

| 做法 | 優點 | 風險 |
| --- | --- | --- |
| Swift 直接編譯到各平台 | 不用重寫 `TaipoCore` | Android：Swift 6.3 首次正式提供 Android SDK https://swift.org/blog/swift-6.3-released/ 。Windows：有官方 toolchain，但 2026 年論壇提到靜態連結 Foundation 會與 ICU 衝突 https://forums.swift.org/t/upcoming-changes-to-windows-swift-sdks/81313 ；Windows Workgroup 2026 年才成立 https://swift.org/blog/announcing-windows-workgroup/ |
| Swift 核心＋C ABI（`@_cdecl` 匯出）＋各平台薄殼（Windows C++、Android Kotlin JNI） | 一份解碼器；UI 與輸入法框架用平台原生語言 | 需要確認 Swift runtime 與 Foundation 在 DLL／`.so` 中的大小與載入時間 |
| 用 C++ 或 Rust 重寫核心 | 三個平台都成熟 | 重寫 `Decoder.swift`（458 行）、`Trie`、`Lexicon` 與全部測試；兩份實作會分歧 |

- **Owner 已選定（2026-11-24）：共用核心用 Rust**，再對每個平台的語言提供介面。上表保留作為比較，後續 6.5–6.9 以 Rust 為前提。
- K4 的二進位詞庫格式要與語言無關。Rust 核心與現有 Swift 程式在遷移期間會讀同一個檔案。

### 6.4 不用 LLM 的計畫如何影響可攜性

- `TaipoDecision` 依賴 MLX，只能在 Apple 平台執行。只要正確率依賴它，Windows 與 Android 就要另找推論引擎（llama.cpp 或 ONNX Runtime）。
- K1 的靜態詞分數表與 K5 的 n-gram 都是資料檔，不需要任何推論引擎，三個平台都能直接用。
- 所以 K1 同時解決兩件事：iPhone 記憶體與跨平台。
- 語音路徑已經用 sherpa-onnx（跨平台）；Breeze 的 whisper.cpp 也支援這些平台，但模型太大，不建議放到手機。

### 6.5 Rust 綁定工具

本節全部是文件查證或推論；沒有在本機建置任何 Rust 程式。

| 工具 | 用途 | 成熟度（出處） | 取捨 |
| --- | --- | --- | --- |
| UniFFI（Mozilla，MPL-2.0） | 從 Rust 介面產生 Swift、Kotlin、Python 綁定 | Firefox 桌面與手機版大量使用；Kotlin、Swift 列為完整支援；0.32.0 於 2026-06-30 發布 https://github.com/mozilla/uniffi-rs | 產生的程式碼多、每次呼叫有序列化成本；新的 Kotlin JNI 產生器仍是實驗性質。MPL-2.0 是檔案層級 copyleft，只修改 UniFFI 本身的檔案時才需公開（推論，需 Owner 確認） |
| cbindgen＋手寫 C ABI | Rust 匯出 `extern "C"`，cbindgen 產生標頭檔 | 長期使用、穩定（推論） | 最少依賴、呼叫成本最低；要自己管理記憶體所有權與字串轉換 |
| swift-bridge | Rust 與 Swift 直接互通 | 社群專案，用戶比 UniFFI 少（推論，未查證） | 只解決 Swift，Android 仍要另一套 |
| JNI（`jni` crate）＋Kotlin | Android 呼叫 Rust | 成熟（推論） | 手寫樣板多；UniFFI 可以代替 |
| windows-rs（`windows`、`windows-core`） | 用 Rust 實作 TSF 的 COM 介面 | 有 `ITfTextInputProcessor` 綁定 https://microsoft.github.io/windows-docs-rs/doc/windows/Win32/UI/TextServices/struct.ITfTextInputProcessor.html ；`#[implement]` 巨集可實作 COM 物件；ime-rs 把微軟中文 IME 範例從 C++ 移植到 Rust https://github.com/saschanaz/ime-rs | 沒有找到完整的現代範例；COM 註冊與 32／64 位元 DLL 要自己處理 |

建議（推論）：

1. 核心對外只開一層小的 C ABI（cbindgen）。原因：macOS IME 遷移期間，Swift 直接呼叫 C 最簡單，也最容易量測呼叫成本。
2. Android 用 UniFFI 產生 Kotlin 綁定，或用 `jni` 包同一層 C ABI。Owner 決定 MPL-2.0 是否可接受後再選。
3. Windows 的 TSF 殼直接用 windows-rs 寫在 Rust 裡，與核心在同一個 DLL。

### 6.6 現有依賴的 Rust 對應

| 現有 | Rust 對應 | 授權 | 備註 |
| --- | --- | --- | --- |
| ONNX Runtime（經 sherpa-onnx） | `ort` crate https://github.com/pykeio/ort | Apache-2.0 或 MIT；ONNX Runtime 本身是 MIT | 有 Core ML（iOS／macOS）與 NNAPI（Android）執行提供者；目前版本 2.0.0-rc.13（尚非正式版） |
| sherpa-onnx | 官方 `sherpa-onnx` crate（包官方 C API） https://docs.rs/sherpa-onnx | sherpa-onnx 是 Apache-2.0；crate 授權未查到，需查證 | 舊的 `sherpa-rs`（MIT）已宣告停止維護，改用官方 crate https://github.com/thewh1teagle/sherpa-rs 。Spec 032 若改用直接 ONNX Runtime，`ort` 就是對應方案 |
| OpenCC 1.4.2 表（`OpenCCConverter.swift`） | 自寫最長匹配，沿用同一批 TSV；或 `ferrous-opencc`（純 Rust）https://docs.rs/crate/ferrous-opencc/0.4.0 | 表：Apache-2.0（已登記）；`ferrous-opencc`：Apache-2.0 | 現有轉換器只有 165 行（實測：`wc -l`）。自寫可確保與現有輸出逐字相同 |
| n-gram／詞分數表（K1、K5） | 自寫：mmap 的排序陣列或雙陣列字典樹（例如 `memmap2` crate，MIT／Apache-2.0，推論） | 自有 | 不使用 KenLM（LGPL-2.1） |
| `AVFoundation`／`CoreAudio` 錄音 | `cpal` https://github.com/RustAudio/cpal | Apache-2.0 | 後端：Windows WASAPI、Android AAudio（API 26 起）、macOS／iOS CoreAudio。iOS 的 audio session 設定與背景模式仍要在 Swift 做（推論） |
| `Accelerate`（vDSP DFT） | `rustfft` 或 `realfft`（MIT／Apache-2.0，推論） | — | 只用於音量條頻譜，可以晚點搬 |
| whisper.cpp（Breeze） | `whisper-rs`（推論，未查證） | — | 手機不用 Breeze，優先度低 |
| MLX（`ClefMini`） | 無 | — | 改用 K1 靜態表，不搬 |

### 6.7 哪些模組先搬到 Rust，哪些留在各平台

| 順序 | 現有 Swift 程式 | 去向 | 理由 |
| --- | --- | --- | --- |
| 1 | `TaipoCore`：`Decoder.swift`（458 行）、`Trie.swift`、`Lexicon.swift`、`Layout.swift`、`Walk.swift`、`UserDictionary.swift` | Rust | 只依賴 `Foundation`；有語言無關的 JSON 測例（`Tests/TaipoCoreTests/Cases/*.json`，共 11,803 B）；四個平台都需要 |
| 2 | 詞庫格式（K4）與靜態詞分數（K1） | Rust | 與第 1 項一起做，讓 Rust 直接 mmap 新格式 |
| 3 | `CompositionSession.swift`（263 行，組字狀態） | Rust | 與平台無關的狀態機；有 `session-cases.json` |
| 4 | `Voice.swift` 中的純邏輯：`FillerFilter`（`:61`）、`VoiceSampleBuffer`（`:128`）、預覽與送字規則 | Rust | 不碰 OS API；`voice-preview-cases.json` 可沿用 |
| 5 | OpenCC 後處理 | Rust | 與第 4 項一起 |
| 6 | `TaipoSherpa`（辨識呼叫） | Rust（經官方 C API 或 `ort`） | 移除 `dlopen`／`Darwin` 的平台差異 |
| 留在各平台 | `TaipoIMEApp`（InputMethodKit）、iOS `KeyboardViewController`、Android `InputMethodService`、Windows TSF 殼、設定 App、錄音權限與 audio session、`CoreAudioOutputMute`、`os_log` | 平台原生 | 這些都是 OS 框架 |
| 不搬 | `TaipoDecision`（MLX）、`TaipoSpeech` 評估工具、`taipo-bench` | 保持 Swift | 只用於 Mac 評估 |

### 6.8 遷移步驟（macOS IME 持續出貨）

1. **建立 parity 基準**：用現有 Swift 程式跑 `Tests/TaipoDecisionTests/Cases/eval-corpus.tsv`（1508 行）與 `Tests/TaipoCoreTests/Cases/*.json`，以 `taipo batch`（`TAIPO_TOP=5`）存下每個輸入的前 5 名。這份輸出就是 Rust 版的對照答案。
2. **Rust `taipo-core` crate**：先只實作 `Decoder.candidates(for:previousLanguage:)` 與 `learn`，對外是一層 C ABI。
3. **Swift 包裝層**：在 `TaipoCore` 內加一個實作，用 C ABI 呼叫 Rust，維持現有 public API 不變。用編譯旗標在 Swift 實作與 Rust 實作之間切換。
4. **用現有 Swift 測試當 parity 測試**：`TaipoCoreTests`、`TaipoIMETests` 對兩種實作各跑一次，結果必須相同；第 1 步的前 5 名逐筆比對，差異必須為 0。
5. **macOS 先換**：parity 為 0 差異，且按鍵 p95 ≤ 16 ms、footprint 不增加，才把預設切到 Rust。Swift 實作保留一個版本，作為回退。
6. **iOS 鍵盤**：`feat/ios-testflight` 的 `TaipoKeyboard` 改連 Rust 靜態函式庫，跑 K6。
7. **Android、Windows**：在同一個 crate 上加 UniFFI／JNI 與 windows-rs 殼。
8. **語音邏輯**：重複第 2–5 步，處理 6.7 的第 4–6 項。

### 6.9 Rust 靜態函式庫對 iOS 鍵盤擴充記憶體的影響（推論，待量測）

- 程式碼（`__TEXT`）是乾淨頁，不計入 `phys_footprint`（WWDC18 Session 416）。Rust 標準函式庫會增加執行檔大小，但不增加髒頁。
- Swift runtime 在 iOS 上由系統提供；加入 Rust 不會多一份 Swift runtime。兩種語言共存時，額外髒頁主要來自 Rust 的全域資料與 allocator，推論 < 1 MB。
- 真正的差別在資料：Rust 版若直接 mmap K4 的二進位詞庫，可以省下目前約 30 MB 的 heap 髒頁（本報告實測的 Mac 數字）。
- 要量測：
  1. 同一鍵盤擴充連結 Swift 實作與 Rust 實作，在 iPhone 12 上比較 `phys_footprint` 峰值與常駐值。
  2. 比較 App 安裝大小。
  3. 比較冷啟動到第一個候選的時間。
  4. 比較每次 C ABI 呼叫的成本；按鍵 p95 仍須 ≤ 16 ms。
- 通過條件（建議）：Rust 版 footprint 不高於 Swift 版＋2 MB，按鍵 p95 不變差。

## 7. 需要 Owner 決定或核准的事

1. K1 產生的「LLM 衍生詞分數表」可否出貨（Qwen3 Apache-2.0）。
2. K3 有上下文評估集的文本來源與授權。
3. K5 的 n-gram 訓練語料下載與授權；是否允許使用 KenLM（LGPL-2.1）。
4. iOS 版 sherpa-onnx 的建置或下載；FunASR 模型授權可否用於收費產品。
5. V-D 的新模型下載（Core ML SenseVoice、Paraformer-small）。
6. 第 4、5 節的通過條件數字。
7. 測試用 iPhone 12 與 E 線（`feat/ios-testflight`）的協調。
8. Rust 工具鏈與 crate 下載（`cbindgen`、`uniffi`、`windows`、`cpal`、`ort`、`sherpa-onnx`）。全部屬於新下載。
9. UniFFI 的 MPL-2.0 可否用於收費產品；官方 `sherpa-onnx` crate 的授權需先查證。

## 8. 仍待查證

- iOS App 能否啟動子程序（影響 Spec 033 能否移植）。
- `SpeechTranscriber` 是否支援 zh-TW，是否支援 iPhone 12。
- Paraformer-zh-small 與 Zipformer 14M 的實際檔案大小。
- Android 11 是否已有 IME 麥克風例外；Android IME 程序的記憶體限制。
- Windows 上 TSF DLL 的記憶體是否計入每個宿主程序（目前是推論）。
