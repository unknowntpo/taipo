# Taipo 移植 Windows 可行性與架構研究（含 Qwen3-ASR-0.6B 語音引擎）

日期：2026-11-25  
性質：唯讀研究與證據分級計畫（不修改程式碼、不下載模型、不建置）  
基準版本：macOS Taipo（Spec 004、030、031、033、034；共用核心已由 Owner 定案採用 Rust）

---

## 0. 摘要結論與名詞定義

### 執行摘要

1. **首選路線（方案 A）**：採用「三層程序架構＋Rust 共用核心＋`llama.cpp`（GGUF 4-bit，Vulkan GPU 優先、CPU 備援）」。單一執行環境同時跑 Qwen3-ASR-0.6B 語音辨識與選字決策模型，授權全為 MIT／Apache-2.0，且最接近 Mac 的 1.0–1.2 GB 記憶體等級【推論】。
2. **IME（輸入法）層必走 TSF（文字服務框架）**：Windows 現代應用程式強制要求 TSF。但 TSF 是載入每個應用程式內的 COM DLL，絕不可直接載入詞庫或語音模型。必須拆成「極薄 TSF DLL ＋ 單一背景伺服程序 `TaipoServer.exe` ＋ 可拋棄式語音子程序 `TaipoVoiceHelper.exe`」【文件＋推論】。
3. **不沿用 Swift-on-Windows**：Swift 在 Windows 無 ABI 穩定性，須隨附約 45–50 MB 執行期與 ICU 動態庫，不宜載入每個應用程式【文件】。Taipo 可攜純邏輯僅約 2,300 行，應依 Owner 既定決策一次改寫為 Rust 共用核心【實測：程式碼盤點】。
4. **Copilot+ PC 的 NPU 路線（方案 B）**：Microsoft 已將 DirectML 轉入維護模式，改以 Windows ML（WinML 2.x，基於 ONNX Runtime 動態載入各廠 Execution Provider）為主力【廠商宣稱】。若 `llama.cpp` 在 Stage 0 的 MER 一致性或整合 GPU 延遲不達標，或需支援 Snapdragon／Intel NPU，則轉走自訂 4-bit ONNX Runtime／Windows ML。
5. **過渡與備援引擎**：SenseVoice（經 `sherpa-onnx`，CPU INT8）在 Windows 上零移植成本、純 CPU 可跑且延遲低，適合作為 Windows 工程初期打通管線的開發引擎【推論】。但其混說錯誤率落後 Qwen 約 3.1 pp【實測】，且 FunASR 權重授權商用條款未定案，不宜作為付費正式版唯一引擎【文件】。
6. **第一步不做全量開發**：先在 Windows 實機跑 Stage 0 兩支最小探針（0A 測 `llama.cpp` 語音與選字一致性／記憶體／延遲；0C 測 Rust TSF DLL 在 AppContainer 沙箱透過具名管道與背景程序通訊），通過數值門檻再進入正式實作。

### 證據標記規則

本報告每個數據與判斷皆標註來源等級：

- **【實測】**：本 repo 既有報告的實機量測或本任務直接讀取原始碼之結果。
- **【廠商宣稱】**：Microsoft、Intel、Qualcomm、Alibaba、OpenVINO 等官方文件或專案說明。
- **【社群回報】**：開源專案（GitHub／Hugging Face）之公開數據或實作紀錄。
- **【推論】**：根據架構、規格或跨平台類比所做之估算，須由 Stage 0 實測驗證。

### 名詞表（一詞一義，首次出現同時展開）

| 縮寫／術語 | 全名與定義 |
| --- | --- |
| **IME** | Input Method Editor，輸入法編輯器。 |
| **TSF** | Text Services Framework，Windows 官方現代文字服務框架。 |
| **IMM32** | Input Method Manager 32，Windows 舊版 Win32 輸入法介面（已淘汰於現代沙箱應用）。 |
| **COM** | Component Object Model，Windows 元件物件模型。 |
| **DLL** | Dynamic-Link Library，Windows 動態連結函式庫。 |
| **IPC** | Inter-Process Communication，程序間通訊。 |
| **AppContainer** | Windows 現代應用程式沙箱隔離環境（用於 UWP、Microsoft Store、Edge／Chrome 算繪程序、新版記事本等）。 |
| **WOW64** | Windows 32-bit on Windows 64-bit，在 64 位元 Windows 執行 32 位元應用程式之相容層。 |
| **ARM64X** | Windows on ARM 的混合執行檔／DLL 格式，可同時被 ARM64 與 x64 模擬程序載入。 |
| **UIPI** | User Interface Privilege Isolation，使用者介面權限隔離（阻擋中權限程序向系統管理員高權限視窗送訊息）。 |
| **SID / ACL / DACL** | Security Identifier（安全性識別碼）／Access Control List（存取控制清單）／Discretionary ACL（自主存取控制清單）。 |
| **Job Object** | Windows 工作物件，可將子程序綁定生命週期（`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`）。 |
| **WASAPI** | Windows Audio Session API，Windows 原生低延遲音訊擷取介面。 |
| **ABI** | Application Binary Interface，應用程式二進位介面。 |
| **LOC** | Lines of Code，程式碼行數。 |
| **ASR** | Automatic Speech Recognition，自動語音辨識。 |
| **VAD** | Voice Activity Detection，語音活動偵測（本專案指 Spec 034 能量擋門）。 |
| **MER** | Mixed Error Rate，中英混合錯誤率（中文按字、英文按詞，本專案固定採 `MER_s2twp_filler`）。 |
| **RTF** | Real-Time Factor，即時率（推論耗時 ÷ 音訊長度，小於 1 代表快於即時）。 |
| **GGUF / GGML** | `llama.cpp` 生態系之模型權重格式與底層張量運算函式庫。 |
| **ORT** | ONNX Runtime，Microsoft 主導之跨平台 ONNX 模型推論引擎。 |
| **EP** | Execution Provider，ORT 的硬體加速後端外掛（如 CUDA、OpenVINO、QNN、DirectML）。 |
| **WinML** | Windows ML（2.x，Windows App SDK 2.x），Microsoft 以 ORT 為底層、支援動態下載各廠 EP 的 Windows 本機 AI 推論層。 |
| **iGPU / dGPU / NPU** | 整合式顯示晶片（Integrated GPU）／獨立顯示晶片（Discrete GPU）／神經網路處理器（Neural Processing Unit）。 |
| **VRAM / RAM** | 顯示記憶體／系統主記憶體。 |

### macOS 現況基準（供 Windows 移植對照）

下列基準皆來自本 repo 之實測報告（機器：MacBookPro18,3，Apple M1 Pro，32 GiB RAM，macOS 26.3）：

| 指標 | macOS 實測基準 | 來源 |
| --- | --- | --- |
| 語音合計記憶體峰值（QW20） | 保守上界 ≤ 1,122.9 MB（取樣最高 1,088.6 MB；Spec 034 OD8 硬上限 1,300 MB；裝置上合併峰值 ≤ 1,002 MiB） | `vcore-spec034-stage2-report-2026-11-24.md`【實測】 |
| Tier 1 準確度（Qwen MLX 4-bit 強制中文） | `ascend_mixed` 12.68–12.71%、`ascend_test` 14.21–14.47%、`common_voice_zh_tw` 7.51–8.09%（勝 SenseVoice +3.0 至 +3.3 pp） | `vcore-spec034-stage0-report-2026-11-24.md`、Stage 2 報告【實測】 |
| 5 秒句定稿延遲（QW22 / Z11） | p50 224.1 ms、p95 267.7 ms（低負載輪，上限 400／700 ms） | Stage 2 報告【實測】 |
| 8 秒視窗預覽推論（條件 5） | p50 299.3 ms、p95 364.9 ms（上限 400／600 ms） | Stage 2 報告【實測】 |
| 60 秒切段定稿（QW22） | p50 2,493.0 ms、p95 2,588.8 ms（低負載輪，上限 3,000 ms） | Stage 2 報告【實測】 |
| 子程序冷啟動到 `ready`（QW23） | p50 364.7 ms、p95 415.8 ms（上限 800／1,200 ms） | Stage 2 報告【實測】 |
| 選字決策（共用 ASR decoder，λ=2） | 正確率 87.7%（Swift）／87.9%（Python），不輸 Qwen3-0.6B（86.3%）；單次決定 p95 127.5–131.8 ms（上限 300 ms） | `vcore-shared-llm-decision-asr-2026-11-24.md`、Stage 0／2 報告【實測】 |
| SenseVoice 對照基準（Spec 033） | 合計峰值 654 MB（不含選字模型）；5 秒句定稿 p95 112.6 ms；閒置 120 秒後子程序歸零 | `docs/specs/033-voice-recognizer-subprocess/spec.md`【實測】 |

---

## 1. Windows 輸入法（IME）層架構

### 1.1 TSF 與替代方案比較

Windows 上可攔截按鍵並送字的路徑有三種，但只有 TSF 符合正式商業輸入法需求：

| 方案 | 機制 | 優點 | 致命限制 | 結論 |
| --- | --- | --- | --- | --- |
| **TSF（Text Services Framework）** | 實作 `ITfTextInputProcessorEx`、`ITfKeyEventSink`、`ITfCompositionSink` 等 COM 介面，註冊為系統文字服務 DLL【廠商宣稱】 | 支援所有 Win32、UWP、WinUI 3、Microsoft Store、Edge／Chrome、Office、Electron 與系統語言列（`Win+Space`）；支援原位組字（composition）與游標座標查詢 | 必須提供多架構 COM DLL；受宿主程序 AppContainer 沙箱限制；實作複雜度高 | **唯一正解** |
| **IMM32** | 舊版 Win32 `.ime` DLL | API 較簡單 | Microsoft 已明確淘汰於 UWP／Store／AppContainer 現代應用；Windows 11 新版記事本、終端機與系統搜尋欄無法正常支援【廠商宣稱】 | **否決** |
| **全域鍵盤掛鉤（`WH_KEYBOARD_LL`）＋`SendInput`** | 背景 exe 攔截全域按鍵並模擬鍵盤送字 | 不需寫 COM DLL | 非正式輸入法（不進語言列、無組字底線）；受 UIPI 阻擋無法對系統管理員視窗送字（除非 `uiAccess=true` 並以受信任憑證簽章安裝於受保護路徑）；易被防毒軟體與遊戲反作弊系統誤判為鍵盤側錄器【廠商宣稱＋推論】 | **否決**（僅可作無注音之純語音原型） |

參考來源：Microsoft Learn〈Text Services Framework〉、〈Input Method Editor (IME) requirements〉【廠商宣稱】。

### 1.2 實作語言與工具鏈選擇（Rust vs C++ vs C#）

TSF 架構包含三個元件：(1) 載入各應用程式的極薄 TSF DLL；(2) 背景伺服程序 `TaipoServer.exe`；(3) 桌面設定視窗。各語言適配度如下：

| 語言／工具鏈 | 極薄 TSF DLL（載入每個應用） | 背景伺服程序與共用核心 | 設定介面 | 代表先例與風險 |
| --- | --- | --- | --- | --- |
| **Rust（`windows-rs`）** | **推薦**。零執行期、無 GC、體積小（數百 KB–1 MB）、記憶體安全，避免拖垮宿主應用【社群回報】 | **最佳**。與 Owner 已定案的跨平台 `taipo-core`（macOS／iOS／Android／Windows）同一份程式碼【實測：既有計畫】 | 可用 **Slint**（Rust 原生 UI）或 WebView2／WinUI 3 | 先例：`chewing/windows-chewing-tsf`（新酷音，已全面改寫為 Rust＋`windows-rs`＋Slint）【社群回報】。風險：COM vtable 與 `ARM64X` 建置較 C++ 少官方範本，須在 Stage 0C 驗證。 |
| **C++（Win32／WRL／ATL）** | **成熟備案**。Microsoft 官方 `SampleIME` 範例即為 C++；MSVC 原生支援 `x86`／`x64`／`ARM64X` 混合編譯【廠商宣稱】 | 可透過 `cbindgen` 產生的 C ABI 靜態連結 Rust `taipo-core` | 可用 WinUI 3 或 DirectWrite 自繪 | 先例：`rime/weasel`（小狼毫，極薄 `WeaselTSF.dll`＋`WeaselServer.exe`）【社群回報】。代價：團隊須同時維護 C++ 與 Rust 兩套系統語言，且 C++ 記憶體錯誤會直接令宿主應用崩潰。 |
| **C#／.NET（CoreCLR 或 NativeAOT）** | **不可用**。CoreCLR 載入每個應用會引發 CLR 版本與 AssemblyLoadContext 衝突、拖慢啟動並放大記憶體；即使用 NativeAOT，跨未受控執行緒的例外展開、COM 參考計數裁剪與基礎執行期體積仍不適合注入 50+ 宿主程序【社群回報＋推論】 | 不建議（須多打包 .NET 執行期，且無法直接共用 Rust 核心） | **適合**（WinUI 3／WPF 寫獨立設定 App） | 僅限用於獨立設定介面；若已選 Rust＋Slint，無需引入第二個語言與執行期。 |

### 1.3 現有 Swift 程式碼可重用度盤點（逐 Target 實測）

直接讀取本 repo 的 `Package.swift`、`Packages/TaipoQwenHelper/Package.swift` 與全目錄 `import` 及行數，盤點結果如下【實測】：

| Target（原始碼行數） | 主要外部 `import` | 平台中立度 | Windows 去向 |
| --- | --- | --- | --- |
| `TaipoCore`（855 LOC） | 僅 `Foundation`（`Data`、`FileManager`） | **高（100% 純邏輯）** | 依 Owner 2026-11-24 定案改寫至 Rust `taipo-core`；沿用 `Tests/TaipoCoreTests/Cases/*.json` 做 0 差異 parity 驗證 |
| `TaipoIME`（1,766 LOC） | `Foundation`、`Accelerate`（僅 `Voice.swift` vDSP DFT） | **中（混合）** | 純狀態機（`CompositionSession` 263 LOC、`ShiftTapDetector`、`VoiceSession`、`FillerFilter`、`VoiceSampleBuffer`、`DecisionPolicy`）搬至 Rust；macOS 專用部分（`UserDefaults`、`DistributedNotificationCenter`、`Library/Application Support` 路徑、`vDSP`）在 Windows 改用 JSON 設定檔＋事件通知＋`rustfft` |
| `TaipoVoice`（2,081 LOC） | `Foundation`、`AVFoundation`、`CoreAudio`、`os`、`Darwin`、`whisper` | **中（兩極化）** | **純邏輯可搬至 Rust**：`QwenSpeechGate.swift`（VAD 擋門／10 秒切段／中英接合）、`OpenCCConverter.swift`（165 LOC，沿用 Apache-2.0 OpenCC TSV）、`VoiceRecognizerRouter.swift`（FIFO 閘門）。**平台層重寫**：錄音改 WASAPI（`cpal` 或 Win32 WASAPI）、靜音改 Windows Core Audio `IAudioEndpointVolume`、子程序管理改 Win32 `CreateProcessW`＋Job Object |
| `TaipoVoiceHelperProtocol`（625 LOC） | `Foundation`、`Darwin` | **中** | `VoiceHelperFrame.swift`（little-endian 二進位框編解碼）100% 可搬至 Rust；`VoiceHelperRuntime.swift`（fd 複製、`kqueue`）改以 Win32 Pipe＋Job Object 實作 |
| `TaipoSherpa`（736 LOC） | `Darwin`（`dlopen`）、`Foundation` | **低到中** | 改用官方 `sherpa-onnx` C API／Rust crate，移除手動結構體位移寫入風險（Spec 033 Evidence 6） |
| `TaipoDecision`（237 LOC） | `MLX`、`MLXLLM`、`MLXLMCommon`、`Tokenizers` | **零（Apple 專屬）** | Windows 改走第 4 節之 `llama.cpp`（或 ORT）共用語音解碼器，或採 K1 靜態詞分數表 |
| `Packages/TaipoQwenHelper`（94 LOC） | `MLX`、`Metal`、`MLXAudioSTT` | **零（Apple 專屬）** | Windows 改以 `TaipoVoiceHelper.exe`（`llama.cpp` 或 ORT）完全取代 |
| `TaipoIMEApp`（866 LOC） | `InputMethodKit`、`AppKit`、`os` | **零（macOS 專屬）** | 重寫為 Windows TSF DLL＋`TaipoServer.exe` |
| `TaipoSettingsApp`（522 LOC） | `SwiftUI`、`CryptoKit` | **零（macOS 專屬）** | 重寫為 Windows 設定 App（Slint 或 WinUI 3） |
| `TaipoSpeech`（980 LOC）／評測 CLI | `CryptoKit`、`AVFoundation`、`Speech`、`Darwin` | 僅用於離線評測 | 不出貨；Windows Stage 0 評測可直接沿用 Python 計分腳本或以 Rust 重現 `MER_s2twp_filler` |

**為何不以 Swift-on-Windows 重用純邏輯套件？**

1. **無 ABI 穩定性與龐大隨附體積**：Swift 6.x 在 Windows 沒有系統內建執行期，須隨應用程式打包 `swiftCore.dll` 等核心執行期（約 15–20 MB）加上 ICU 國際化動態庫（30 MB 以上）與 MSVC CRT，合計約 45–50 MB【社群回報】。雖然 `FoundationEssentials` 可削減部分體積，但 2026 年 Swift 官方論壇仍回報 Windows 靜態連結 Foundation 與 ICU 存在衝突【文件：`vcore-no-llm-on-device-plan-2026-11-24.md` §6.3】。
2. **不適合 TSF DLL**：將數十 MB 的 Swift＋ICU DLL 注入每一個 Windows 應用程式會造成嚴重記憶體膨脹與版本衝突風險【推論】。
3. **重寫成本極低且已符合既定路線**：真正跨平台純邏輯（`TaipoCore`＋`TaipoIME` 狀態機＋`QwenSpeechGate`＋`OpenCC`＋`VoiceHelperFrame`）合計約 2,000–2,500 LOC，且現有 JSON 測試案例完整，直接實作 Rust 共用核心可同時服務 macOS、iOS、Android 與 Windows【實測】。

### 1.4 TSF 系統限制與 Windows 三層程序拓撲

macOS 的 `InputMethodKit` 天生將輸入法放在獨立背景程序（`Taipo.app`）執行；但 Windows 的 TSF 預設將輸入法 DLL **載入每個應用程式內部**【廠商宣稱】。這會帶來四個硬限制：

1. **多架構 DLL 必備**：64 位元 Windows（x64）必須同時安裝並註冊 `x64` 與 `x86`（32 位元，供 WOW64 舊程式使用）兩份 TSF DLL；ARM64 Windows（Copilot+ PC）則需提供 `ARM64X`（或 ARM64＋x64＋x86）DLL【廠商宣稱】。
2. **記憶體乘數效應**：若在 TSF DLL 內把詞庫讀進 heap（Mac 上約 30 MB 髒頁【實測】），開啟 40 個程序就會消耗 1.2 GB 記憶體；若載入 AI 模型更是災難【推論】。
3. **AppContainer 沙箱限制**：Edge、Chrome、Microsoft Store、Windows 11 新版記事本等均執行於 AppContainer（LowBox）。DLL 繼承該沙箱權杖，無法任意讀寫使用者資料夾、無法穩定存取麥克風、無法自由呼叫 `CreateProcess` 啟動子程序，也無法連線到預設權限的具名管道【廠商宣稱】。
4. **穩定性與焦點隔離**：DLL 內任何崩潰會令前景應用程式（如 Word、IDE）直接閃退。此外，在沙箱應用內直接繪製候選視窗常遭遇 DPI 縮放與 Z-order 層級異常（新酷音 `windows-chewing-tsf` 亦在此權衡過行程內／行程外 UI 算繪）【社群回報】。

**解法：三層程序拓撲（結合 Rime／Weasel 跨行程模式與 Taipo Spec 033／034 可拋棄子程序）**

```
[App 1 (Win32)]  [App 2 (AppContainer/Edge)]  [App 3 (32-bit WOW64)]
  └─ TaipoTSF.dll   └─ TaipoTSF.dll              └─ TaipoTSF.dll
         │                 │                            │
         └─────────────────┴────── Named Pipe ──────────┘
                           (DACL 允許 S-1-15-2-1 + Low Mandatory Label
                            + 驗證呼叫端為同一登入使用者 SID)
                                       │
                                       ▼
                [Layer 2: TaipoServer.exe (單一常駐，中權限)]
                • Rust taipo-core (mmap 唯讀二進位詞庫) + 使用者字典
                • CompositionSession、候選窗與語音浮動條 (WS_EX_NOACTIVATE)
                • WASAPI 錄音、QwenSpeechGate (VAD/10秒切段/接合)
                • OpenCC s2twp、FillerFilter、VoiceRecognizerRouter
                                       │
                  CreateProcessW + 匿名/具名管線 (二進位框 v2)
                  + Job Object (JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE)
                                       │
                                       ▼
                [Layer 3: TaipoVoiceHelper.exe (按需啟動，閒置 120 秒結束)]
                • 載入 Qwen3-ASR-0.6B (兼服務選字決策，Spec 034 OD11 方案 C)
                • 無視窗 (CREATE_NO_WINDOW)、不寫 log、模型路徑走 IPC 不放 argv
                • 結束時由作業系統完全回收 RAM 與 GPU VRAM 歸零
```

**Windows 子程序生命週期與安全實作細節（對應 Spec 033／034）**：

- **不留孤兒（對應 Spec 033 FC5）**：`TaipoServer.exe` 先建立 Job Object（`CreateJobObjectW`），透過 `SetInformationJobObject` 設定 `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`，再以 `CREATE_SUSPENDED | CREATE_NO_WINDOW` 呼叫 `CreateProcessW` 啟動 `TaipoVoiceHelper.exe`，立刻 `AssignProcessToJobObject` 後才 `ResumeThread`【廠商宣稱】。即使 `TaipoServer.exe` 被工作管理員強制結束或崩潰，Windows 核心會自動關閉 Job handle 並立即終止子程序，比 macOS 的 `kqueue` 監看執行緒更可靠【推論】。
- **閒置回收與逾時強制結束（對應 Spec 033 Behavior 3、9）**：閒置 120 秒、切換引擎或單段超時 10 秒時，直接呼叫 `TerminateJobObject`（或 `TerminateProcess`）＋ `WaitForSingleObject`，確保 ORT／Vulkan／CUDA 驅動配置器殘留的記憶體與 VRAM 100% 歸還系統【推論】。
- **管線阻塞與逾時保護**：macOS 用非同步 `poll`；Windows 須使用 `FILE_FLAG_OVERLAPPED` 的具名管道（或專屬 I/O 執行緒搭配 `CancelIoEx`），確保子程序卡死時寫入 640 KB–3.84 MB 音訊不會永久阻塞【廠商宣稱＋推論】。
- **隱私與安全（對應 Spec 033 FC8、FC9）**：
  - `TaipoVoiceHelper.exe` 啟動時先將繼承的 IPC handle 複製到私有 handle，再把 `STD_INPUT/OUTPUT/ERROR` 重導至 `NUL`，避免推論函式庫印出雜訊污染協定框。
  - 模型路徑放於二進位 `load` 框，不放命令列參數（避免 `Win32_Process.CommandLine` 暴露使用者路徑）。
  - `TaipoServer.exe` 必須於建立 Named Pipe 時驗證連線方 Token 的 User SID 與自身相同，防止同機其他使用者連線冒充輸入；同時以 `S:(ML;;NW;;;LW)`（Low Mandatory Label）與 `S-1-15-2-1`（`ALL APPLICATION PACKAGES`）允許 AppContainer 應用連線【廠商宣稱】。
- **啟動方式**：因 AppContainer 內的 TSF DLL 無法直接 `CreateProcess` 啟動中權限的 `TaipoServer.exe`，建議由使用者登入時透過 Windows 排程工作／Run 機碼自動啟動常駐極輕量 `TaipoServer.exe`（常駐約 15–30 MB，不載入模型），或搭配 COM Out-of-Proc LocalServer 按需喚起【推論】。

---

## 2. Qwen3-ASR-0.6B 的 Windows 推論執行環境評估

Qwen3-ASR-0.6B 由 **AuT 音訊編碼器（180M 參數）＋ 捲積前端 ＋ Qwen3-0.6B 自迴歸文字解碼器** 組成，權重為 **Apache-2.0** 授權【廠商宣稱／`vcore-shared-llm-decision-asr-2026-11-24.md`】。以下評估所有候選執行環境在 Windows 平台上的現況（典型 16 GB RAM 整合顯示晶片筆電 vs Copilot+ NPU 筆電）：

### 2.1 各候選執行環境總表

| 執行環境 | 現成 Qwen3-ASR 支援 | 量化支援（INT4／INT8） | 16 GB 整合 GPU 筆電預期峰值記憶體與 5 秒句延遲 | Copilot+ NPU 支援 | 可共用 Qwen3 選字決策 | 商業授權 | 成熟度 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **1. `llama.cpp`（`libmtmd`＋`libllama`，Vulkan／CUDA／CPU）** | **有**。上游 `ggml-org/llama.cpp` `mtmd` 支援音訊編碼器（`--mmproj`）＋解碼器；Hugging Face 已有 `ggml-org/Qwen3-ASR-0.6B-GGUF` 與 `handy-computer/Qwen3-ASR-0.6B-gguf`【社群回報】 | **完整**：`Q4_K_M`（合計約 590 MB【社群回報】）、`Q8_0`（約 850 MB–1.3 GB【社群回報】）；`mmproj` F16／Q8_0 | 記憶體：**約 0.9–1.3 GB**（`Q4_K_M`＋≤10 秒切段）【推論】；5 秒句延遲：現代 Intel Arc／AMD 780M Vulkan iGPU **約 350–700 ms**、純 CPU **約 600–1,200 ms**【推論】 | **無**（走 GPU Vulkan 或 ARM64 CPU NEON） | **原生支援**（同一個 `llama_model` 直接 `llama_decode` 取 prefill logprobs）【廠商宣稱＋推論】 | **MIT**（引擎）＋ **Apache-2.0**（權重） | 核心引擎 **高**；`mtmd` Qwen3-ASR **中**（上游有零填充 token 差異 issue `#32689` 須驗證） |
| **2. 直接 ONNX Runtime／Windows ML（WinML 2.x：OpenVINO EP／QNN EP／CUDA／DirectML／CPU）** | **社群匯出可用**（`andrewleech/qwen3-asr-onnx`、`baicai-1145/Qwen3-ASR-onnx`、OpenVoiceOS 等拆分為前端＋編碼器＋解碼器 ONNX；尚無 Alibaba 官方 ONNX）【社群回報】 | INT8 成熟；INT4（ORT `MatMulNBits`／`onnxruntime-genai` model builder）可行，但需自維拆圖與 KV-cache 接線【社群回報＋推論】 | 記憶體：INT4 解碼器＋INT8 編碼器＋切段 **約 1.0–1.5 GB**【推論】；延遲：iGPU／NPU **約 300–600 ms**，RTX TensorRT-RTX **約 150–300 ms**【推論】 | **唯一實用 NPU 路徑**：Snapdragon X 走 `QNNExecutionProvider`、Intel Core Ultra 走 `OpenVINOExecutionProvider`（須以固定長度分桶處理動態音長）【廠商宣稱＋推論】 | **可行**（同一個 `decoder.onnx` 跑純文字 prefill，但須自行管理 `embed_tokens` 與 KV-cache）【推論】 | **MIT**（ORT）＋ **Apache-2.0**（OpenVINO EP／權重）；WinML 動態下載各廠 EP 符合 Windows App SDK 商用授權【廠商宣稱】 | ORT CPU／CUDA **高**；自訂 INT4 Qwen3-ASR＋WinML 2.x **中**（WinML 動態目錄限 Win11 24H2+） |
| **3. `sherpa-onnx`（Qwen3-ASR 後端）** | **官方原生支援**（`OfflineQwen3ASRModelConfig`，v2.0.3+，提供 Windows x64／ARM64 C／C++／Rust API）【實測＋廠商宣稱】 | 官方預編套件僅 **INT8**（`conv_frontend` 44 MB＋`encoder.int8` 182 MB＋`decoder.int8` 756 MB＝983 MB）【實測】；無官方 INT4 套件 | 記憶體：Mac 實測常駐 1.09 GB、載入尖峰 1.53–1.57 GB、資料集峰值 **1.90–2.13 GB**【實測】；切段＋關 arena 推估仍約 **1.55 GB**【推論】。延遲：Mac CPU 4 執行緒 p50 413 ms、p95 857 ms、冷載入 **3.09 s**【實測】；ASCEND MER 比 MLX 4-bit **差 1.2 pp**【實測】 | 框架層支援 OpenVINO／QNN，但 Qwen3-ASR 動態解碼圖於 Windows NPU／DirectML 尚未有實測驗證【推論】 | **不支援**（未暴露純文字 prefill logprobs API）【實測：讀原始碼】 | **Apache-2.0** | CPU 整合 **高**；但記憶體、冷載入、準確度與 GPU 加速 **均不符目標** |
| **4. 獨立 OpenVINO／OpenVINO GenAI** | **有**（OpenVINO 2026 原生支援 Qwen3-ASR，社群已有 Windows 工具如 QwenASR Mini Tool）【廠商宣稱＋社群回報】 | **完整**：NNCF INT4（group-128）與 INT8【廠商宣稱】 | 記憶體：Intel Core Ultra 0.6B INT4 **< 1.2–1.5 GB**【廠商宣稱＋推論】；延遲：Intel iGPU／NPU 低延遲【廠商宣稱】 | 僅支援 **Intel NPU**；不支援 Snapdragon NPU、AMD GPU、NVIDIA GPU【廠商宣稱】 | 可行（OpenVINO GenAI） | **Apache-2.0** | **中高**（但鎖定 Intel 硬體，不適合單獨作全 Windows 統一引擎；改走 ORT／WinML 的 OpenVINO EP 較佳） |
| **5. Candle（Rust）** | 僅早期社群移植（如 `airvzxf/qwen3-asr-rs`）【社群回報】 | 支援 GGUF Q4／Q8【社群回報】 | Windows 僅支援 **CPU 與 NVIDIA CUDA**；缺少成熟的 Vulkan／DirectML／NPU 後端，絕大多數 Intel／AMD 整合 GPU 筆電只能退回 CPU【社群回報＋推論】 | 無 | 可行（自寫） | **MIT／Apache-2.0** | **低**（Windows 整合 GPU 生態不足） |
| **6. MLC-LLM（TVM）** | 無開箱即用之 Qwen3-ASR 音訊管線（僅文字 Qwen3 較熟）【社群回報】 | 支援 INT4 | 需自行以 TVM Relax 重建 AuT 音訊編碼器與捲積前端，Windows 編譯鏈維護成本極高【推論】 | 無 | 文字端可行 | **Apache-2.0** | **低**（投入產出比差） |
| **7. PyTorch 匯出（ExecuTorch／LibTorch）** | ExecuTorch 有 Qwen3-ASR-0.6B 行動端示範（`.pte`＋XNNPACK／CoreML／KleidiAI）【廠商宣稱】 | INT4／INT8（行動端為主） | ExecuTorch 在 Windows 桌面 GPU（Vulkan／DirectML）尚不成熟；完整 LibTorch／PyTorch 執行期動輒 2–4 GB，不適合輸入法安裝包【推論】 | 無成熟 Windows NPU 委派 | 可行但肥大 | **BSD-3-Clause** | **低**（適合後續觀望 Android／iOS，不適合 Windows 桌面） |
| **8. vLLM** | 官方支援 Qwen3-ASR【廠商宣稱】 | AWQ／FP8／BF16 | 僅限 Linux／CUDA 伺服器環境，Windows 須靠 WSL2 或 Docker，記憶體與部署門檻完全不合消費端桌面 IME【廠商宣稱＋社群回報】 | 無 | 伺服器級不適用 | **Apache-2.0** | **不適用** |

### 2.2 深入解析：為何 `llama.cpp`（Vulkan 優先）排第 1、Windows ML／ORT 排第 2

1. **單一 Vulkan 後端覆蓋全品牌 Windows GPU**：Windows 筆電 GPU 分散於 Intel（Arc／Iris Xe）、AMD（Radeon 780M／880M）與 NVIDIA（RTX）。`llama.cpp` 的 Vulkan 後端（`-DGGML_VULKAN=ON`）以單一開源實作覆蓋上述所有廠商的獨立與整合顯示晶片（甚至 Qualcomm Adreno GPU），且不依賴 Windows 11 24H2 或龐大 CUDA Toolkit（CUDA 僅作選配加速）【廠商宣稱＋社群回報】。在雙通道 LPDDR5／DDR5 的現代整合 GPU 上，`llama.cpp` Vulkan 執行 0.6B 模型解碼速率可達 40–90+ tokens/s【社群回報】，足以應對 5 秒中文句（約 15–30 tokens）在 350–700 ms 內完成【推論】。
2. **DirectML 已進入維護模式，不應押注舊版 DirectML**：Microsoft 已於官方 `microsoft/DirectML` 倉庫宣布 DirectML 進入 **maintenance mode**（僅做安全性修正，無新功能），所有新投資轉移至 **Windows ML（WinML 2.x）** 及其動態 Execution Provider 目錄（Intel OpenVINO EP、Qualcomm QNN EP、AMD GPU EP、NVIDIA TensorRT-RTX EP）【廠商宣稱】。因此若走 ONNX 路線，正確目標是「ORT 核心＋WinML 2.x（Win11 24H2+ 動態 EP）＋CPU 備援」，而非綁死 DirectML。
3. **`llama.cpp` 的主要風險必須在 Stage 0 先解掉**：
   - `llama.cpp` 上游曾回報 Qwen3-ASR 音訊零填充導致額外 token 與 Hugging Face Transformers 不一致的 issue（`#32689`），以及 `<asr_text>` 格式輸出異常（`#22357`）【社群回報】。
   - 部分舊款 Intel／AMD 筆電（單通道 DDR4 或老舊 Vulkan 驅動）上，Vulkan iGPU 可能與 CPU 速度相近或出現驅動抖動【社群回報】。
   - 因此，Stage 0 必須直接量測 Tier 1 公開語料的 MER parity（門檻 ≤ 1.0 pp），並在 Vulkan 開／關兩模式實測延遲與穩定度。
4. **Copilot+ PC NPU 的現實限制**：在 Snapdragon X（QNN）與 Intel Core Ultra（OpenVINO NPU）上，NPU 編譯器偏好靜態張量形狀。Qwen3-ASR 的音訊長度動態變化且解碼器為自迴歸迴圈，直接丟給 NPU 易退回 CPU【社群回報＋推論】。實務上須搭配 Taipo 既有的 ≤ 10 秒切段，再把輸入補齊為 2–3 個固定長度桶（例如 2 秒／5 秒／10 秒），或採「NPU 跑編碼器＋iGPU／CPU 跑解碼器」混合調度【推論】。這適合排在 Windows 第二階段最佳化，不該阻塞 v1 上線。

---

## 3. 備援與初期過渡引擎：SenseVoice（經 `sherpa-onnx`，Windows CPU）

在 Qwen3-ASR 的 Windows 執行環境完成驗證前，或針對極老舊、無可用 GPU／僅 8 GB RAM 的 Windows 筆電，**SenseVoice-Small INT8（透過 `sherpa-onnx` CPU）** 是最現成的第一套可運作引擎。

### 3.1 優勢與特性

- **零匯出風險、全機相容**：直接沿用 `model.int8.onnx`（237.1 MB）＋ `tokens.txt`（315.9 KB）【實測】，官方 `sherpa-onnx` 提供 Windows x64／ARM64 預編二進位與 Rust crate，不依賴任何顯示卡驅動【廠商宣稱】。
- **記憶體與速度極佳**：非自迴歸 CTC 架構。Mac 實測合計峰值 654 MB、5 秒句 p95 112.6 ms、RTF 0.017–0.027【實測】；Windows x64 一般多核心 CPU 實測／回報 RTF 亦在 0.01–0.05 之間，短句約 60–100 ms，記憶體約 500–700 MB【社群回報＋推論】，可輕鬆支撐 Spec 031 的 400 ms 即時預覽。
- **與 Mac 設計完全對齊**：直接共用 `TaipoVoiceHelper.exe` 協定版本 1、OpenCC `s2twp`、Z14 英文轉小寫與 `FillerFilter` 規則。

### 3.2 與 Qwen3-ASR 的核心取捨

| 面向 | SenseVoice-Small INT8（CPU） | Qwen3-ASR-0.6B（`llama.cpp` 4-bit） | 判斷 |
| --- | --- | --- | --- |
| 中英混說準確度（`ascend_mixed`） | 15.69%【實測】 | 12.68%（Mac 基準，待 Windows 實測確認）【實測】 | Qwen 明顯領先約 **+3.0 至 +3.3 pp**；英文詞錯誤少近四成 |
| 英文大小寫 | 全大寫，須強制轉小寫（Z14），會破壞 `API`、`SQL` 等縮寫【實測】 | 原生保留大小寫【實測】 | Qwen 體驗遠勝 |
| 記憶體峰值 | 約 500–700 MB（Windows 推估；Mac 實測 654 MB） | 約 0.9–1.3 GB【推論】 | SenseVoice 更省記憶體 |
| 純 CPU 老舊筆電延遲 | 極快（約 100–250 ms）【推論】 | 偏慢（約 600–1,200 ms，即時預覽吃力）【推論】 | SenseVoice 適合無 GPU 機器 |
| **商業授權（硬限制 FQ10）** | **FunASR `MODEL_LICENSE` 商用可行性未定案**【文件】 | **Apache-2.0（可商用）**【廠商宣稱】 | **關鍵阻礙**：SenseVoice 未釐清授權前不可作為付費預設引擎 |
| 共用選字決策模型 | 不可（純 CTC 編碼器） | 可共用同一解碼器【實測】 | Qwen 可省去第二套模型與執行環境 |

**定位建議**：把 SenseVoice 當作 Windows **內部工程打通引擎（Stage 1/2 測試用）**，或待法務確認授權後作為「低階無 GPU 筆電之可選輕量引擎」；正式商業版預設語音引擎仍以 **Qwen3-ASR-0.6B** 為目標。

---

## 4. Windows 上的共用選字決策模型（Qwen3-0.6B 文字／ASR 解碼器）

依本 repo《決策模型與 Qwen3-ASR 共用一個 LLM》研究（`vcore-shared-llm-decision-asr-2026-11-24.md`）與 Spec 034 OD11 方案 C（Owner 已拍板）：

- **已證實的共用方向【實測】**：直接用 Qwen3-ASR-0.6B 的文字解碼器跑 Spec 004 的純文字前綴評分（不載入獨立 Qwen3-0.6B），在 1,508 列公開語料（λ=2）上正確率達 **87.7–87.9%**，不輸原版 Qwen3-0.6B（86.3%），且不需任何 LoRA 訓練。
- **Mac 既有規則（Behavior 16，方案 C）**：單一子程序兼做語音與選字，閒置 120 秒結束。子程序不在或啟動中時，打字選字**不等待**（維持引擎原本排序並在背景喚起一次）；子程序 `ready` 後才交給子程序評分，維持按鍵延遲 p95 ≤ 16 ms。
- **在 Windows 上與 `llama.cpp` 的完美整合**：
  - `TaipoVoiceHelper.exe` 載入一份 `Qwen3-ASR-0.6B` GGUF（`Q4_K_M`）與 `mmproj` 音訊編碼器。
  - 語音請求走 `mtmd` 音訊編碼＋生成；選字請求走同一 `llama_model` 的 `llama_decode()` 純文字 prefill，直接讀取候選 token 的 log-probability 總和【廠商宣稱＋推論】。
  - **額外效能紅利【推論】**：Spec 004 每次決定評分最多 5 個候選，且共用同一段「前綴＋游標前 20 字上下文」。`llama.cpp` 可快取共用前綴的 KV-cache，只需分別評估 5 個短短的候選尾段，有機會將單次決策壓在 100 ms 內（遠低於 D13 的 300 ms 上限），且不增加任何額外模型權重或第二套推論庫。
- **若改採 ORT／Windows ML 路線**：技術上也能以同一個 `decoder.onnx` 跑純文字 prefill，但須額外匯出並串接 `embed_tokens.onnx` 與靜態／動態 KV-cache 介面，工程量明顯高於 `llama.cpp`【推論】。
- **與「不用 LLM 計畫（K1 靜態詞分數）」的互補**：若 Mac 端驗證中的實驗 K1（用 Qwen3-0.6B 離線替 `zh.tsv` 11.9 萬詞打靜態分數，約 0.2 MB mmap 檔）能把 `zh-typo` 拉到 ≥ 84%，則 Windows 端在 `TaipoVoiceHelper.exe` 閒置卸載期間也能保有接近 LLM 的選字品質，大幅減輕方案 C 冷啟動空窗期的體感落差【推論】。

---

## 5. 方案綜合評比與分階段實作計畫

### 5.1 方案排序（依可行性、工時、記憶體、Mac 準確度一致性、風險）

| 排名 | 方案 | 可行性 | 開發工時 | 預估語音合計峰值記憶體 | 與 Mac 準確度一致性 | 主要風險 | 建議定位 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **#1（首選）** | **Rust 共用核心＋極薄 Rust TSF DLL＋`TaipoServer.exe`＋`TaipoVoiceHelper.exe`（`llama.cpp` `mtmd` 4-bit，Vulkan GPU 優先／CPU 備援，兼跑選字決策）** | **高** | **中**（共用核心可跨四平台分攤） | **約 1.0–1.3 GB**（`Q4_K_M`＋≤10 秒切段）【推論】 | **高**（須 Stage 0A 驗證 `mtmd` 零填充 parity ≤ 1.0 pp） | `llama.cpp` `mtmd` 音訊前處理與 HF 差異（`#32689`）；舊筆電 Vulkan 驅動差異；不跑 NPU | **主力正式路線** |
| **#2（NPU／備援主力）** | **同上三層 Rust IME 架構＋`TaipoVoiceHelper.exe`（直接 ONNX Runtime／Windows ML 2.x＋自訂 INT4 Qwen3-ASR：OpenVINO EP／QNN EP／CUDA／CPU）** | **中高** | **中高**（須自維 ONNX 拆圖、INT4 量化、NPU 定長分桶） | **約 1.0–1.5 GB**【推論】 | **中高**（須自測 INT4 `MatMulNBits` 量化損失） | WinML 2.x 動態 EP 需 Win11 24H2+；各廠 EP 行為差異大；選字決策接線較繁 | **Stage 0A 失敗時之備案，或 v2 Copilot+ NPU 加速後端** |
| **#3（C++ 殼變體）** | **C++ 極薄 TSF DLL＋Rust 共用核心（`cbindgen` C ABI）＋`llama.cpp` 子程序** | **高** | **中＋**（多一層 C ABI 與雙語言建置） | 同 #1（約 1.0–1.3 GB） | 同 #1 | 雙語言維護成本；C++ 在宿主程序內的記憶體安全風險 | **若 Stage 0C 發現 `windows-rs` COM／ARM64X 卡關時立即切換** |
| **#4（純過渡／低階備援）** | **同上三層 IME＋`sherpa-onnx`（先上 SenseVoice INT8 CPU，選配 `sherpa-onnx` Qwen3-ASR INT8）** | **極高** | **低**（語音層近零開發） | SenseVoice **0.5–0.7 GB**；sherpa Qwen **1.55–2.13 GB**【實測＋推論】 | SenseVoice **落後 3.1 pp**；sherpa Qwen **落後 1.2 pp**【實測】 | SenseVoice 商用授權未定；sherpa Qwen 記憶體超標且冷載入 3 秒 | **僅作工程初期打通管線用，或待授權後當低階無 GPU 備援** |
| **#5（否決）** | **Swift-on-Windows／DirectML／Candle／MLC-LLM／ExecuTorch／vLLM** | **低** | **高** | 不佳或過肥 | 未驗證 | Swift 無 ABI＋45 MB DLL；DirectML 進入維護模式；Candle 無整合 GPU 後端；vLLM 限 Linux／WSL | **否決** |

### 5.2 分階段實作計畫（Stage 0 先行，不通過即停）

沿用 Taipo Spec 033／034 的「先探針、再核心、再整合、最後實機驗收」紀律，前一階段未通過就停止並回報 Owner。

#### Stage 0：最小可行性實測（寫正式 Windows IME 前，約 1–2 週）

拆成兩個可平行執行的小型探針（不進主程式、不更動 macOS 出貨碼）：

- **Stage 0A：Qwen3-ASR＋共用選字 `llama.cpp` Windows 探針**
  - **做法**：在 Windows 筆電建置最新 `llama.cpp`（開啟 `GGML_VULKAN=ON` 與 CPU 兩組），以 `Qwen3-ASR-0.6B-GGUF`（測 `Q4_K_M` 與 `Q8_0`）寫最小命令列子程序＋父程序（`CreateProcessW`＋Job Object＋二進位管線）。重播 Tier 1 公開語料 1,000 句、3 種合成靜音／白雜訊、60 秒串接切段、以及 Spec 004 的 1,508 列 `eval-corpus.tsv`。
  - **具體通過條件（對齊 Spec 034 Stage 0）**：
    1. **MER 一致性（parity）**：三個 Tier 1 資料集強制中文之 `MER_s2twp_filler`，與 Mac Swift／MLX 4-bit 基準相差各自 **≤ 1.0 pp**；且 `ascend_mixed`、`ascend_test` 對 SenseVoice 的 ΔMER 95% CI 下界 > 0，`common_voice_zh_tw` 上界 > 0。
    2. **記憶體**：60 秒切段（≤ 10 秒）工作量下，子程序峰值（Private Working Set ＋ GPU Dedicated／Shared 記憶體，以 `GetProcessMemoryInfo`／PDH 追蹤）**≤ 1,200 MB**（預留 100 MB 給 `TaipoServer.exe`，合計 ≤ 1,300 MB）；`TerminateJobObject` 後子程序消失且佔用歸零；連續 16 輪「啟動→辨識→結束」父程序記憶體增幅 ≤ +10 MB。
    3. **延遲（現代整合 GPU，Vulkan 開啟，系統低負載）**：
       - 5 秒句熱辨識：p50 **≤ 400 ms**、p95 **≤ 700 ms**（對齊 Z11）。
       - 8 秒預覽視窗熱辨識：p50 **≤ 400 ms**、p95 **≤ 600 ms**（若超標則比照 Spec 034 調大預覽間隔 $I_Q$ 或於低階機停用預覽）。
       - 冷啟動（`CreateProcessW` 至 `ready`，檔案快取溫熱）：p50 **≤ 800 ms**、p95 **≤ 1,200 ms**。
       - 同步記錄純 CPU 模式數字，作為無 GPU 筆電之降級依據。
    4. **共用選字決策**：同一個 `llama_model` 跑純文字 prefill（λ=2），1,508 列正確率與 Mac Swift ASR decoder（87.7%）的差 95% CI 下界 **≥ −1.0 pp**；單次決定往返 p95 **≤ 300 ms**（Spec 004 D13）。
    5. **孤兒防護**：父程序於子程序閒置與解碼 10 秒段途中被 `TerminateProcess` 強制終止各 5 次，子程序全數於 **≤ 1.0 秒**內消失。
  - **分支條件（Stage 0B）**：若 Stage 0A 因 `llama.cpp` `mtmd` 準確度不一致（> 1.0 pp）或 Vulkan iGPU 延遲／記憶體未過關，立即啟動 **Stage 0B**，以同一批門檻實測「直接 ONNX Runtime（INT4 `MatMulNBits`）＋OpenVINO EP／QNN EP」。

- **Stage 0C：Windows TSF 沙箱與跨程序 IPC 探針**
  - **做法**：用 Rust `windows-rs` 寫最小極薄 `TaipoTSF.dll`（編譯 `x64` 與 `x86`）與最小 `TaipoServer.exe`，透過帶 AppContainer DACL（`S-1-15-2-1`＋Low Mandatory Label＋User SID 驗證）的具名管道轉送按鍵與組字，並顯示一個 `WS_EX_NOACTIVATE` 浮動視窗。
  - **具體通過條件**：
    1. 在 6 種真實宿主全部可正常組字、送字、顯示浮動條且不搶焦點：Windows 11 記事本（AppContainer）、Edge／Chrome、VS Code（Electron）、Windows Terminal、32 位元 WOW64 測試程式、系統管理員權限記事本（確認 UIPI 邊界行為）。
    2. 按鍵往返 IPC 延遲 p95 **≤ 16 ms**（對齊 Spec 002 I17）。
    3. 刻意令 `TaipoServer.exe` 崩潰時，前景宿主應用程式**不閃退**，且 `TaipoServer.exe` 重啟後可恢復輸入。
  - **分支條件**：若 `windows-rs` 在 COM 介面或 `ARM64X` 工具鏈遭遇過高阻力，改採方案 #3（極薄 C++ TSF DLL＋Rust 核心）。

#### Stage 1：Rust 共用核心與跨平台語音邏輯（與 macOS 共用，約 3–4 週）

- 依 `vcore-no-llm-on-device-plan-2026-11-24.md` §6.8，將 `TaipoCore`（含 mmap 唯讀二進位詞庫）、`CompositionSession`、`QwenSpeechGate`、`OpenCCConverter`、`FillerFilter`、`VoiceHelperFrame` 移入 Rust crate。
- 以現有 Swift 測試案例（`decoder-cases.json`、`session-cases.json`、`voice-preview-cases.json`、`voice-helper-frame-cases.json`）與 `eval-corpus.tsv`（1,508 列前 5 名）建立 0 差異 CI 驗證，確保 macOS 與 Windows 雙平台行為一致。

#### Stage 2：Windows 完整 IME 整合與打包（約 4–6 週）

- 完成正式 `TaipoTSF.dll`（`x64`＋`x86`，若需求包含 ARM64 則加 `ARM64X`）、`TaipoServer.exe`（WASAPI 錄音、系統音量靜音、候選窗、語音浮動條、120 秒閒置回收、故障 fail-closed）、`TaipoVoiceHelper.exe`（Stage 0 勝出之推論引擎）與設定 App。
- 完成 Windows 端自動化基準測試工具（對應 `taipo-asr-preview`）與安裝程式（Authenticode 程式碼簽章、TSF COM 註冊與乾淨反安裝）。

#### Stage 3：多硬體實機驗收與商業發布準備（約 2 週）

- 在下方測試硬體矩陣執行完整驗收（QW20–QW28 Windows 等效測試）、Windows Defender／SmartScreen 誤報檢查、長時間待機與休眠喚醒測試、無網路離線驗證、隱私日誌零洩漏稽核。

### 5.3 測試所需硬體矩陣

| 優先序 | 硬體類型 | 建議規格 | 驗證重點 |
| --- | --- | --- | --- |
| **P0（必備主力機）** | 主流 Intel 輕薄筆電 | Intel Core Ultra（Series 1／2，內建 Arc iGPU＋NPU），16 GB LPDDR5，Windows 11 24H2 | Stage 0A（Vulkan Intel iGPU＋CPU）、Stage 0B（OpenVINO EP）、Stage 0C（x64／x86 TSF＋AppContainer） |
| **P1（必備對照機）** | 主流 AMD 輕薄筆電 | AMD Ryzen 7000／8000／AI 300（Radeon 780M／880M iGPU），16 GB RAM，Windows 11 24H2 | AMD Vulkan 驅動穩定度與延遲對照 |
| **P1（必備底線機）** | 較舊／低階純 CPU 筆電 | Intel 第 11／12 代或 DDR4 8–16 GB 筆電（或關閉 GPU 加速測試） | 純 CPU 備援延遲、記憶體壓力、低階機預覽降級策略 |
| **P2（NPU／ARM64 驗收）** | Copilot+ ARM64 筆電 | Qualcomm Snapdragon X Plus／Elite，16 GB RAM，Windows 11 24H2 ARM64 | `ARM64X` TSF DLL、WOW64／x64 模擬相容性、Stage 0B QNN Hexagon NPU EP |
| **P3（選配）** | 獨顯桌機／高 DPI 多螢幕 | NVIDIA RTX 3060／4060，多螢幕不同縮放比例（100%＋150%） | Vulkan／CUDA 快速路徑、高 DPI 跨螢幕候選窗與浮動條定位 |

---

## 6. 待 Owner 拍板的開放問題

1. **最低支援 Windows 版本與架構**：是否要求支援 **Windows 10（22H2）**，或僅支援 **Windows 11 24H2+**？v1 是否就要支援 **ARM64（Snapdragon Copilot+ PC）**？這直接決定能否依賴 Windows ML 2.x 動態 EP 目錄與是否須建置 `ARM64X` TSF DLL。
2. **純 CPU 老舊筆電的語音策略**：若機器無可用 Vulkan GPU、Qwen3-ASR 純 CPU 延遲偏高（推估 0.6–1.2 秒），要採「停用即時預覽、保留 Qwen 定稿」，還是額外提供輕量備援引擎？若是後者，**FunASR `MODEL_LICENSE`（SenseVoice）的商用授權**須先由法務／Owner 定案。
3. **Rust 共用核心與 Windows Stage 0 的排程順序**：是要等 macOS 先完成 `taipo-core` Rust 遷移，還是立刻在 Windows 機器上平行開跑 Stage 0A（`llama.cpp` Qwen3-ASR 探針）與 Stage 0C（TSF 沙箱探針）？
4. **TSF DLL 實作語言偏好**：傾向純 Rust（`windows-rs`，單一語言、對齊 `windows-chewing-tsf`）還是 C++ 薄殼＋Rust 核心（對齊 `rime/weasel`、`ARM64X` 風險較低）？
5. **Windows 記憶體上限與量測定義**：在 16 GB Windows 筆電上，合計峰值上限是否沿用 Mac Spec 034 OD8 的 **1,300 MB**？量測口徑要採「Private Working Set ＋ GPU 專用／共用記憶體」還是「Commit Size」？
6. **Windows 選字決策策略**：沿用 Spec 034 OD11 方案 C（共用 `TaipoVoiceHelper.exe`，閒置 120 秒結束），或改採無 LLM 計畫的 K1 靜態詞分數表（0.2 MB mmap，永遠生效）讓子程序專注服務語音？
7. **程式碼簽章與發佈通路**：Windows TSF 安裝包需 Authenticode 簽章（如 Microsoft Azure Trusted Signing 或 EV 憑證）以通過 SmartScreen 與企業環境；發佈形式要採傳統安裝檔（Inno Setup／MSI，較利於 TSF 註冊）還是 Microsoft Store（MSIX）？

---

## 7. 參考來源

### 本專案內部文件（唯讀查證）

- `Package.swift`、`Packages/TaipoQwenHelper/Package.swift`、`Sources/**`（import 與 LOC 盤點）【實測】
- `docs/specs/034-qwen3-asr-voice-engine/spec.md`、`vcore-spec034-stage0-report-2026-11-24.md`、`vcore-spec034-stage2-report-2026-11-24.md`【實測】
- `docs/specs/033-voice-recognizer-subprocess/spec.md`【實測】
- `docs/specs/030-sensevoice-experimental-flag/spec.md`、`docs/specs/031-voice-live-preview/spec.md`【實測】
- `docs/specs/004-decision-model/spec.md`、`vcore-shared-llm-decision-asr-2026-11-24.md`【實測】
- `vcore-codeswitch-model-candidates-2026-11-24.md`（§10 `sherpa-onnx` Qwen3-ASR INT8 實測）【實測】
- `vcore-no-llm-on-device-plan-2026-11-24.md`（§6 跨平台與 Owner Rust 共用核心決策）【實測】

### 外部官方文件與開源專案

- Microsoft Learn：Text Services Framework（TSF）、Input Method Editor (IME) requirements、Job Objects（`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`）、AppContainer Named Objects【廠商宣稱】
- Microsoft Windows ML（WinML 2.x／Windows App SDK `Microsoft.Windows.AI.MachineLearning` ExecutionProviderCatalog）與 `microsoft/DirectML` maintenance mode 公告【廠商宣稱】
- `ggml-org/llama.cpp`（MIT，`tools/mtmd` 音訊管線、Vulkan／CUDA 後端、issues `#32689`／`#22357`）與 Hugging Face `ggml-org/Qwen3-ASR-0.6B-GGUF`、`handy-computer/Qwen3-ASR-0.6B-gguf`、`HaujetZhao/Qwen3-ASR-GGUF`【社群回報】
- `k2-fsa/sherpa-onnx`（Apache-2.0，`OfflineQwen3ASRModelConfig` 與 SenseVoice Windows x64／ARM64 支援）【廠商宣稱＋社群回報】
- Intel OpenVINO 2026 Qwen3-ASR 支援與 Optimum Intel NNCF INT4／INT8 文件（Apache-2.0）【廠商宣稱】
- `Qwen/Qwen3-ASR`（Apache-2.0，arXiv:2601.21337）【廠商宣稱】
- `chewing/windows-chewing-tsf`（Rust＋`windows-rs`＋Slint TSF IME）、`rime/weasel`（極薄 `WeaselTSF.dll`＋`WeaselServer.exe` Named Pipe 架構）【社群回報】
- Swift.org Windows 工具鏈文件、Swift Forums Windows SDK 靜態連結 ICU 討論【廠商宣稱＋社群回報】
