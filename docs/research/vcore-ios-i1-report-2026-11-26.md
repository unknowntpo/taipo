# iOS 語音可行性 I1：SenseVoice 在 iPhone 前景 App（2026-11-26）

計畫：`vcore-ios-voice-feasibility-plan-2026-11-23.md`（repo 根目錄）第 3 節 I1。

## 結論

- **I1 通過（CPU provider，4 threads）。** 峰值 363.3 MB ≤ 400 MB，5 s 語音 p95 100–104 ms ≤ 700 ms。兩個門檻都是 2026-11-23 計畫起草時估的暫定值，沒有量測依據，Owner 還沒拍板；應在 A14 實測後重定。
- **CoreML EP 不通過。** 峰值 423.8 MB > 400 MB，而且比 CPU 慢，載入也慢約 6 倍。
- **建議：** I2（背景持續錄音與辨識）用 CPU、4 threads。
- **還沒測：** 計畫必測的 A14（4 GB）機型。

## 環境

- 裝置：iPhone Air（iPhone18,4，12 GB），iOS 27.3。測試期間手機保持 active，溫度 nominal，低耗電模式關閉。
- 建置：Release build，無 debugger。每個設定開一個新 process。
- 推論：sherpa-onnx v2.0.3 `ios-shared-onnxruntime-static` xcframework，sha256 與官方公布值相符。
- 模型：`sense-voice-…-int8-2025-09-09`，sha256 相符，和 Taipo macOS 用的同名。設定照 `SenseVoiceBackendConfig.evaluated`：language zh、use_itn 1、greedy_search。
- 語料：50 段公開語音（Common Voice zh-TW、ASCEND）。每個設定跑 3 輪，共 150 次 decode。
- 量測：在 App 內讀 `task_info(TASK_VM_INFO)`。峰值取 kernel 的 `ledger_phys_footprint_peak`，並用 `os_proc_available_memory()` 交叉確認。單位 MB = 10^6 B。
- Mac load1 9.3–26.5（只影響建置與傳輸，不影響手機上的量測）。
- 量測時間：2026-11-26 09:17–09:45 之間。

## 結果（全部是實測）

| run | provider | threads | 載入 ms | 5 s 段 p50/p95/max ms | RTF 平均 | 峰值 MB | 閒置 60 s MB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| r1 | cpu | 4 | 392 | 93/104/122 | 0.0195 | 362.6 | 339.7 |
| r2 | cpu | 4 | 350 | 90/100/106 | 0.0186 | 363.3 | 339.9 |
| r3 | cpu | 2 | 353 | 111/124/136 | 0.0231 | 362.2 | 339.4 |
| r1 | coreml | 4 | 2233 | 115/135/143 | 0.0247 | 423.8 | 398.1 |
| r2 | coreml | 4 | 2218 | 112/125/133 | 0.0235 | 422.7 | 402.8 |

- 5 s 段：只算長度 4.50–5.44 s 的 30 段，n=90，p95 取 nearest-rank。
- 延遲的定義：從建立 stream 到拿到結果，音訊已在記憶體。這是「放開到出字」的代理值，不含錄音與 VAD（語音活動偵測）。
- 峰值出現在 decode 期間，不在載入期間。載入前的 baseline 是 27.1 MB。
- 每個 snapshot 的 `phys_footprint + os_proc_available_memory()` 都等於 3540.0 MB。由此推論：這台手機前景 App 的記憶體上限約 3.54 GB。
- **卸載後會回落：**
  - CPU：卸載後 footprint 從 314.7 MB 開始降，15 s 後約 244 MB，30 s 後 32.6–137 MB。呼叫 `malloc_zone_pressure_relief` 後，穩定在 32.6–33.0 MB。
  - CoreML：同樣呼叫後，穩定在 37.2–37.6 MB。
  - Mac 上 Z10 看到的「卸載後不回落」，這台 iPhone 沒有出現。
- **CER：** CPU 0.3160、CoreML 0.3133。這兩個數字只用來確認辨識有在跑，不代表正確率。沒做簡繁轉換，推論 CER 高是因為模型輸出簡體、參考文字是繁體。

## 注意事項

- **CoreML 確實生效：** 兩個 provider 的 CER、時間、記憶體都不同，config 顯示 `provider="coreml"`，也沒有 fallback 訊息。但沒拿到「多少 node 交給 CoreML」的 log。所以「int8 的運算圖被切成多段，在 CoreML 和 CPU 之間來回」只是推論。
- **只測了一台高階機。** A14（4 GB）的前景上限一定比較低，要另外測。
- **規則偏離：** agent 檢查 `sentences.tsv` 時，有一句公開語料的參考文字出現在它的 Bash 輸出裡。這句沒有寫進任何檔案。
- **probe App 內容：** probe App 裡附了 50 段公開語料的參考文字，只在 App 內計算 CER 用。結果 JSON 經檢查不含中文字。
- **原始資料位置：** probe App 原始碼、腳本、原始 JSON 都在 F 線 scratchpad 的 `ios-i1/`，沒有放進 repo。
