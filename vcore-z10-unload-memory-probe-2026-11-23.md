# Z10 卸載後記憶體探針（2026-11-23）

## 結論

- 在同一個程序內，SenseVoice（sherpa-onnx v2.0.3）卸載後 `phys_footprint` 不回落。反覆「建立 → 辨識 → 銷毀」16 輪後，記憶體從 303 MB 升到約 961 MB 並持平。
- 問題在 sherpa-onnx 或 ONNX Runtime 內部（推論），不在 Taipo 的 Swift 程式：純 C 程式直接呼叫 sherpa-onnx C API 就能重現。
- 以下兩種程序內做法都無效（實測）：
  - A：銷毀後呼叫 `malloc_zone_pressure_relief(NULL, 0)`，每輪回收 0 MB。
  - E：用 sherpa-onnx 的 provider 設定檔關閉 ONNX Runtime 的 CPU memory arena（`EnableCpuMemArena=0`），並關閉 `EnableMemPattern`。設定已套用（`DEBUG=1` log 確認），記憶體仍升到約 983 MB。
- 剩下保證有效的做法：B，把辨識移到獨立子程序，閒置時結束子程序。
- 這也表示 Spec 030 OD2=A 的「閒置 120 秒卸載」目前省不到記憶體。

## 方法

- 程式：一個 C 探針（session scratchpad，未 commit），呼叫 `SherpaOnnxCreateOfflineRecognizer` → 對 1–5 個 WAV 做辨識 → `SherpaOnnxDestroyOfflineRecognizer`。每輪讀 `task_info(TASK_VM_INFO).phys_footprint`。輸出只有記憶體數字與文字位元組數，不含辨識文字。
- 模型：SenseVoice-Small int8（`sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09`），`language=zh`、`use_itn=1`、`num_threads=4`、`greedy_search`。
- 音檔：Tier 1 公開語料 `ascend_mixed` 的 `ascmix_0001`、`0002`、`0003`、`0006`、`0012`。
- 機器：MacBookPro18,3（M1 Pro）。時間：2026-11-23 22:47–22:53（Asia/Taipei）。load average 13–43：同機另有 agent 在 build。系統可用記憶體 45%（`memory_pressure`）。
- repo commit：`3af24ea`（探針不依賴 repo 程式碼）。

## 數據（實測，單位 MB，`phys_footprint`）

| 條件 | 輪數 | 第 1 輪銷毀後 | 最後一輪銷毀後 | relief 回收 |
| --- | --- | --- | --- | --- |
| 預設 | 6 | 302.5 | 852.4 | — |
| A：`malloc_zone_pressure_relief` | 6 | 303.4 | 353.6 | 每輪 0 |
| A：`malloc_zone_pressure_relief` | 16 | 302.5 | 961.0 | 每輪 0 |
| E：`EnableCpuMemArena=0` | 12 | 281.2 | 987.0 | — |
| E：再加 `EnableMemPattern=0` | 12 | 281.3 | 983.5 | — |

- 每個條件都出現同樣的模式：第 2 輪銷毀後曾降到約 27 MB，第 3 輪起「載入後」與「銷毀後」幾乎相同，之後逐步上升並持平。所以回落與否不穩定，不是固定洩漏量（推論）。
- 第 2 次 A（6 輪）最後只到 353.6 MB，顯示上升速度有隨機性；16 輪的結果仍到 961 MB。
- 只量了 1 次，高負載下量測，數字只能當方向參考。

## 依據

- sherpa-onnx v2.0.3 `sherpa-onnx/csrc/session.cc:109-138`：provider 字串格式 `provider[:config_path]`。
- 同檔 `:285-299`：設定檔支援 `EnableMemPattern`、`EnableCpuMemArena`。

## 下一步

- 起草 spec：SenseVoice 辨識在獨立子程序執行，閒置時結束子程序（做法 B）。
- 在真機輸入法上量 Z10 時，同時量子程序做法的記憶體與重新載入延遲。
