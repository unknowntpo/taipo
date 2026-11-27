# iOS 語音輸入可行性實驗計畫（2026-11-23，Draft）

Owner 決定（2026-11-23）：Taipo 先走商業產品路線。iOS App Store 版本是最實際的收費點，因為使用者很難自己部署 iPhone 鍵盤。本計畫只做可行性實驗，不做正式功能。實驗會動到 E 線的 iOS 專案（`feat/ios-testflight`），開工前要先和 E 線協調。

## 1. 已查證的限制（網路研究，未實測）

來源由研究 agent 於 2026-11-23 收集。我沒有逐一開啟核實，數字與引文仍以實測為準。

1. **鍵盤擴充不能使用麥克風。**
   - Apple 封存的 App Extension Programming Guide 寫明：「Custom keyboards … have no access to the device microphone」。 https://developer.apple.com/library/archive/documentation/General/Conceptual/ExtensibilityPG/CustomKeyboard.html
   - 開發者回報，開啟完整取用（`RequestsOpenAccess`）後仍然無法錄音。 https://developer.apple.com/forums/thread/742601
2. **鍵盤擴充的記憶體上限約 50–70 MB。**
   - Apple 沒有公開數字，這是社群實測值。 https://github.com/getdictus/dictus-ios/issues/555
   - SenseVoice int8 模型檔 237 MB，不可能在鍵盤內執行。
3. **主 App 不能在背景「開始」錄音。** `UIBackgroundModes` 的 `audio` 只能讓已經在前景開始的錄音延續到背景。 https://developer.apple.com/forums/thread/120038
4. **業界做法：** 鍵盤跳轉主 App，主 App 開始一段「session」並保持錄音，再回到原 App。辨識結果經 App Group 與 Darwin notification 傳回鍵盤。採用的產品包括 Wispr Flow、Superwhisper、Dictus（開源，WhisperKit 在主 App 內執行）。 https://github.com/getdictus/dictus-ios
5. **返回原 App 要靠使用者手動操作。**
   - iOS 26.4 起，App 無法自動返回宿主 App。Wispr Flow 與 Superwhisper 的官方說明都記載了這一點。 https://superwhisper.com/docs/get-started/ios.md
   - 鍵盤開啟主 App 要用 responder chain 呼叫 `UIApplication.open`，而且 iOS 26 起需要完整取用。DTS（Apple Developer Technical Support）表示 App Review 允許鍵盤開啟自己的主 App。 https://developer.apple.com/forums/thread/812091
6. **審核條款 4.4.1：** 鍵盤在沒有完整取用時必須仍可使用。注音打字不可依賴完整取用；語音功能可以標示為需要完整取用。 https://developer.apple.com/app-store/review/guidelines/
7. **本機執行的現有證據：**
   - sherpa-onnx 官方支援 iOS，SenseVoice 列為支援平台。 https://k2-fsa.github.io/sherpa/onnx/sense-voice/index.html
   - 有一份 iPad（A12X，4 GB）實測報告，SenseVoice int8 可以完整跑完。
   - 有現成的 SenseVoice Core ML 轉換版（INT8 225 MB），但尚未在 iPhone 上實測。 https://huggingface.co/korakotlee/sensevoice-small-coreml

## 2. 架構

主 App 負責錄音與 SenseVoice 辨識。鍵盤只做兩件事：觸發開始和停止，以及從 App Group 讀取結果並插入文字。本計畫不評估「在鍵盤內辨識」這條路線。

## 3. 實驗（依序執行；前一項不通過就停止並回報）

| # | 問題 | 做法 | 量測 | 建議通過條件（推論，待 Owner 定） |
| --- | --- | --- | --- | --- |
| I1 | SenseVoice 在 iPhone 主 App 前景能不能跑？ | sherpa-onnx SenseVoice int8，CPU 與 CoreML EP 各跑一次 | 載入時間、`phys_footprint` 峰值、RTF、放開到出字延遲 | 峰值 ≤ 400 MB；5 秒語音出字 p95 ≤ 700 ms |
| I2 | 錄音切到背景後能不能繼續辨識？ | 前景開始錄音後切到背景，持續錄音並辨識 | 是否被 jetsam 終止、背景可用的記憶體、10 分鐘耗電、麥克風指示燈 | 10 分鐘內不被終止 |
| I3 | 鍵盤能不能觸發主 App 並收回文字？ | 用 responder chain 開啟主 App，以 App Group 加 Darwin notification 傳開始、停止與結果 | 從按下到文字插入的時間、失敗率、手動返回的步驟數 | 20 次成功 ≥ 19 次 |
| I4 | 對照組：Apple `SpeechTranscriber` | zh-TW 同一批句子 | 準確率、記憶體、背景可用性 | 只作比較，不設門檻 |

- 測試機型：A14、A16、A18 各一台。實際機型由 Owner 提供。A14 機型（例如 iPhone 12，4 GB RAM）必測，因為「舊手機也順」是賣點之一（Owner，2026-11-23）。
- 省記憶體是 iOS 的賣點（Owner，2026-11-23）。I1 與 I2 另外量測：
  - 錄音期間與閒置時的 `phys_footprint`。
  - 前景 App 是否因 Taipo 而被系統回收；回收後切回時，前景 App 會重新載入。
  - 10 分鐘的耗電與機身溫度。
  - 閒置多久後卸載模型，卸載後記憶體是否回落。Mac 上的 Z10 已看到卸載後記憶體不回落的跡象。
- 測試語音：只用 Tier 1 公開語料（Common Voice zh-TW、ASCEND）。不可使用真實語音，也不可把辨識文字寫進 log 或 repo。
- I1 的 `phys_footprint` 要用 Instruments 或 `os_proc_available_memory()` 交叉確認。

## 4. 需要 Owner 決定或核准的事

1. 和 E 線協調：在 `feat/ios-testflight` 上做實驗，或另開實驗 branch。
2. 提供測試用 iPhone 機型與 iOS 版本。
3. 下載 iOS 用的 sherpa-onnx xcframework 或 Core ML 版 SenseVoice。兩者都屬於新下載，需要事前核准。
4. FunASR 模型授權能否用於收費的 App Store 產品。這一項在 App Store 上架前必須先決定。
5. 第 3 節的通過條件數字。

## 5. 仍無法確定、需要實測的項目

- 主 App 在背景載入約 240 MB 模型時，是否會被 iOS 回收。
- CoreML EP 對 int8 SenseVoice 是否有加速效果。
- `SpeechTranscriber` 在 iOS 上是否支援 zh-TW，輸出是否為繁體。
- responder chain 開啟主 App 的做法在 iOS 27 是否仍可用，App Review 實際上是否接受。
