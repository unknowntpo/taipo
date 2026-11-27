# Spec 033: SenseVoice 辨識移到獨立子程序，閒置時結束子程序以歸還記憶體

Status: Implemented（Stage 0–3 passed 2026-11-24；2026-11-24 Owner 採用 OD1–OD8 全部建議值）
Date: 2026-11-23
Traceability: enforced
Builds on: Spec 012（語音輸入 MVP、60 秒上限、10 秒逾時）、Spec 030（SenseVoice 實驗旗標、OD2=A、Z2、Z7、Z10、`VoicePrivacyLog`）、Spec 031（即時預覽、Behavior 8 預覽准入、Behavior 10 生命週期）、`vcore-z10-unload-memory-probe-2026-11-23.md`（Z10 探針）
Amends（已完成，2026-11-24，依 OD8）：Spec 030 Z10 的量測定義（見 Behavior 12）；Spec 031 J18、J20 與 Spec 030 Z11 的量測範圍（改為輸入法程序加子程序）。原 spec 各 ID 下已加「Amended by Spec 033 OD8 (2026-11-24)」註記。
Related: Spec 032（可能改用直接 ONNX Runtime）、`vcore-ios-voice-feasibility-plan-2026-11-23.md`（iOS 上辨識由主 App 執行）

## 名詞

- **輸入法程序**：`~/Library/Input Methods/Taipo.app` 執行時的程序（程序名稱 `Taipo`）。
- **子程序（helper）**：本 spec 新增的辨識程序 `TaipoVoiceHelper`。它載入 SenseVoice 並執行辨識。本 spec 中「子程序」一律指它。
- **IPC（inter-process communication，程序間通訊）**：輸入法程序與子程序之間傳送請求與回應的方式。
- **框（frame）**：IPC 上一則完整的請求或回應，帶固定長度的標頭。
- **冷啟動**：從「需要辨識但子程序不存在」到「子程序回報模型已載入」的時間。
- **熱辨識**：子程序已載入模型時的一次辨識。
- **IPC 額外延遲**：一次熱辨識的來回時間，減去子程序自己量的推論時間。
- **回收（reap）**：輸入法程序以 `waitpid` 取得子程序的結束狀態。回收後，子程序的記憶體已由系統收回。
- **異常結束**：子程序不是因為輸入法程序要求而結束（崩潰、被外部結束），或因逾時、協定錯誤被輸入法程序強制結束。
- **`phys_footprint`**：macOS `task_info(TASK_VM_INFO)` 回報的程序實體記憶體用量，含壓縮記憶體。本 spec 的記憶體數字一律用它，不用 RSS（resident set size，常駐集）。
- **XPC service**：macOS 的程序間服務機制。服務打包在 app bundle 的 `Contents/XPCServices/` 內，由 launchd 按需啟動。
- **ORT（ONNX Runtime）**：執行 `model.int8.onnx` 的推論函式庫。sherpa-onnx 在內部使用它。
- **SIGPIPE**：寫入對端已關閉的 pipe 時系統送出的訊號。預設動作是結束寫入方程序。
- **EPIPE**：忽略 SIGPIPE 時，同一個寫入改回傳的錯誤代碼。
- **EOF（end of file）**：讀取端得知對端已關閉、不會再有資料。
- **fd（file descriptor，檔案描述子）**：程序開啟的檔案或 pipe 的編號；0、1、2 是 stdin、stdout、stderr。
- **pid（process ID）**：程序編號。
- **dylib（dynamic library）**：macOS 的動態函式庫檔。
- **kqueue**：macOS 的事件通知機制，可在另一個程序結束時通知（`EVFILT_PROC` `NOTE_EXIT`）。
- **CI（continuous integration）**：GitHub Actions 上的自動建置與測試。

## Intent

Owner 開啟 SenseVoice 實驗旗標後，語音閒置時輸入法應歸還 SenseVoice 佔用的記憶體。Spec 030 OD2=A 已規定閒置 120 秒卸載，但 Z10 探針顯示：同一個程序內卸載後記憶體不回落。

本 spec 的可觀察結果：SenseVoice 在子程序內載入與辨識。閒置 120 秒後，輸入法程序結束子程序。結束後子程序不存在，它的記憶體為 0；輸入法程序的 `phys_footprint` 回到第一次語音前的水準。下一次語音自動重新啟動子程序。按住右 Shift、浮動條、預覽、送字的行為都不變。

## Evidence

1. **同程序內卸載不歸還記憶體**（`vcore-z10-unload-memory-probe-2026-11-23.md`，2026-11-23 22:47–22:53，MacBookPro18,3（M1 Pro），load average 13–43，只量 1 次）。這是 C 探針的數字，不是輸入法程序的數字：
   - 反覆「建立 → 辨識 → 銷毀」16 輪，銷毀後 `phys_footprint` 從 302.5 MB 升到 961.0 MB 並持平。
   - `malloc_zone_pressure_relief(NULL, 0)` 每輪回收 0 MB。
   - ORT `EnableCpuMemArena=0`（再加 `EnableMemPattern=0`）已套用，記憶體仍升到約 983–987 MB。
   - 純 C 程式直接呼叫 sherpa-onnx C API 即可重現，問題不在 Taipo 的 Swift 程式（推論：在 sherpa-onnx 或 ORT 內部）。
2. **Spec 030 Z10 的目標**：卸載後輸入法常駐 ≤ 500 MB；單次辨識峰值 ≤ 850 MB。依 Evidence 1，目前同程序做法無法保證卸載後 ≤ 500 MB。
3. **冷載入**（Spec 030 Evidence 4，M1 Pro）：`SherpaOfflineRecognizer` 載入 565.9、503.6、509.2 ms。
4. **預覽成本**（Spec 031 J17–J20 實測，2026-11-23 第 2 輪，commit `ba3e718`）：8 秒尾段視窗單次預覽 141–163 ms；預覽更新延遲 p50 265 ms、p95 449 ms；整個 bench 程序峰值 RSS 584 MB。這些數字都在單一程序內量測。
5. **sherpa-onnx 可能直接結束程序**（Spec 032 Evidence 3，Exp 3-B）：對 SenseVoice 設 `modified_beam_search` 或呼叫 `CreateOfflineStreamWithHotwords`，程序以 exit 255 結束，不回傳錯誤。在輸入法程序內，這等於輸入法當掉。
6. **結構位移風險**（`docs/research/vcore-fable-sherpa-onnx-independent-review.md` 第一部分 §3.1，推論）：`SherpaOfflineBridge.swift` 以固定位移寫入 C 結構。若函式庫版本改了結構，會在輸入法程序內造成記憶體錯誤；輸入法程序看得到所有按鍵。
7. **現有程式已有替換點**（`Sources/TaipoVoice/SenseVoiceRecognizer.swift`）：
   - `OfflineSenseVoiceBackend` 協定只有 `transcribe(samples:)` 與 `unload()`；`BackendFactory` 建立它。
   - 120 秒閒置計時器、s2twp 轉換、`recognitionEvent` 紀錄、預覽與定稿的區分都在 `SenseVoiceRecognizer`，不在 backend。
   - `runLocked` 在辨識拋錯後仍保留 `backend`。
8. **路由器 FIFO 閘門**（`Sources/TaipoVoice/VoiceRecognizerRouter.swift`，commit `9246820`）：`refresh`、`transcribe` 依序排隊；`preview` 只在閘門空閒時執行，否則回報 `.skipped`（Spec 031 Behavior 8）。Z2 依賴 `senseVoice.unloadAndWait()` 返回時模型已不在記憶體。
9. **系統內的 input method 帶 XPC service 的先例**（本機查證，macOS 26.3，2026-11-23）：`/System/Library/Input Methods/DictationIM.app` 的 `Info.plist` 有 `InputMethodConnectionName`，且 `Contents/XPCServices/VoiceControlUIService.xpc` 存在（`JoinExistingSession = true`、`RunLoopType = _NSApplicationMain`）。這只證明 Apple 簽章的 input method 可以帶 XPC service。第三方、ad-hoc 簽章、安裝在 `~/Library/Input Methods/` 的 input method 能否啟動自己的 XPC service，尚未驗證。
10. **打包現況**（`scripts/install-ime.sh`）：`Taipo.app` 以 `codesign --force --deep --sign -`（ad-hoc）簽章，未啟用 hardened runtime；sherpa-onnx dylib 在執行時從 `~/Library/Application Support/Taipo/runtimes/sherpa-onnx-v2.0.3-osx-arm64/lib/libsherpa-onnx-c-api.dylib` `dlopen`（`VoiceSettings.sherpaLibraryURL`）。安裝前以 `pkill -x Taipo` 結束舊程序。

## Example

真實數字取自 Evidence 1、3、4。時間軸為**示意**，不是實際擷取的輸入法紀錄；依 Spec 012、030 隱私規則，本 spec 不收錄辨識文字。

音訊大小（計算，16 kHz mono float32，每個樣本 4 位元組）：

| 音訊長度 | 樣本數 | 位元組 |
| --- | --- | --- |
| 0.4 秒（第一次預覽） | 6,400 | 25,600 |
| 8 秒（Spec 031 尾段視窗） | 128,000 | 512,000 |
| 60 秒（Spec 012 上限） | 960,000 | 3,840,000 |

情境：Owner 在 TextEdit，語音輸入開啟，選用 SenseVoice。輸入法程序剛啟動，子程序不存在。

| 時間 | 事件 | 子程序 | 記憶體（示意） |
| --- | --- | --- | --- |
| 09:00:00 | 輸入法程序啟動 | 不存在 | 輸入法程序 = 基準 B |
| 09:01:00.0 | 按住右 Shift，錄音開始 | 不存在 | B |
| 09:01:00.4 | 第一次預覽時點：路由器空閒，取 0.4 秒快照（6,400 樣本），啟動子程序並載入模型（約 0.5–0.6 秒） | 啟動中 | B ＋ 子程序 |
| 09:01:00.8 | 預覽時點：閘門忙碌，跳過（Spec 031 Behavior 3） | 載入中 | — |
| 09:01:01.0 | 子程序回報已載入；送出第一次預覽的 6,400 樣本（25,600 位元組），約 50 ms 後回傳 | 已載入 | — |
| 09:01:01.2 起 | 每 0.4 秒一次預覽；每次多一次 IPC 來回 | 已載入 | — |
| 09:01:03.0 | 放開右 Shift；定稿送 48,000 樣本（192,000 位元組）；回傳原文；輸入法程序做 s2twp 與 `FillerFilter.clean`，送字 | 已載入 | 峰值 = B ＋ 子程序峰值 |
| 09:03:03.0 | 120 秒無請求：輸入法程序結束子程序並回收 | 不存在 | B，子程序 = 0 |
| 09:10:00 | 再按右 Shift：重複 09:01:00.4 的冷啟動 | 啟動中 | — |

對照（Evidence 1，C 探針）：同程序做法在 09:03:03 時不回到 B。探針 5 個條件中有 4 個，銷毀後的程序記憶體最後停在約 852–987 MB；例外是第二次 A 條件（6 輪），最後為 353.6 MB，仍高於第 1 輪的 303.4 MB。

## Force Analysis

Context：Spec 030 的 SenseVoice 實驗後端、Spec 031 的預覽、Spec 032 可能改用直接 ORT、iOS 計畫。

| ID | Force | 來源 | 類型 | 需 Owner |
| --- | --- | --- | --- | --- |
| FC1 | 閒置後要真的歸還記憶體：子程序結束並回收後，SenseVoice 佔用為 0。 | Spec 030 OD2=A、Z10；Evidence 1 | 硬限制 | — |
| FC2 | Breeze 與 SenseVoice 的模型永不同時在記憶體；Z2 的 FIFO 閘門語意不變。 | Spec 030 Z2；Evidence 8 | 硬限制 | — |
| FC3 | 子程序失敗時 fail-closed：顯示錯誤、不送字、不改用 Breeze。 | Spec 030 Z7、FC5 | 硬限制 | — |
| FC4 | 子程序失敗後，下一次請求自動重新啟動，不需要 Owner 操作。 | 任務需求（2026-11-23） | 品質 | — |
| FC5 | 輸入法程序結束（含被 `kill -9`）時，子程序也必須結束，不可留下孤兒程序。 | 任務需求；Evidence 10 的 `pkill -x Taipo` 只結束 `Taipo` | 硬限制 | 是（OD5 上限） |
| FC6 | 熱辨識的 IPC 額外延遲要小到不影響 Spec 030 Z11 與 Spec 031 J17、J19。 | Spec 030 Z11；Spec 031 OD6 | 品質 | 是（OD3 數字） |
| FC7 | 冷啟動延遲接近現在的按需載入（約 0.5–0.6 秒）。 | Spec 030 Evidence 4 | 品質 | 是（OD3 數字） |
| FC8 | 辨識文字只經 IPC 回傳，不寫入 log、檔案或命令列參數；子程序不寫任何 log。 | Spec 012 Behavior 9；Spec 030 Behavior 7 | 硬限制 | — |
| FC9 | 音訊只在記憶體，不寫入磁碟（含暫存檔與檔案型共享記憶體）。 | Spec 012；Spec 031 Behavior 9 | 硬限制 | — |
| FC10 | 介面對後端中立：輸入法程序只依賴「samples → text」，不依賴 sherpa-onnx 型別；未來可換成直接 ORT。 | Spec 031 FC7；Spec 032 | 品質 | — |
| FC11 | sherpa-onnx 或 ORT 的崩潰與記憶體錯誤不讓輸入法程序當掉。 | Evidence 5、6 | 品質 | — |
| FC12 | 打包與簽章沿用 `scripts/install-ime.sh` 的 ad-hoc 簽章，不需要 Apple Developer 帳號、不新增權限、不新增 launchd 設定檔。 | Evidence 10；Spec 025 開放開發 | 硬限制 | — |
| FC13 | 單元測試在 CI 上不需要模型檔，也能測到真實的子程序崩潰、逾時與孤兒行為。 | `docs/process/workflow.md`（CI 無模型） | 品質 | — |
| FC14 | iOS 不能啟動子程序；iOS 上辨識在主 App 程序內執行。macOS 的子程序設計不可讓共用的辨識介面依賴「有子程序」。 | iOS 計畫 §2 | 假設 | — |
| FC15 | 未來可能上架 Mac App Store（需要 sandbox）。 | Owner 商業路線（iOS 計畫開頭，推論延伸到 macOS） | 假設 | 是（OD1） |

衝突：
- FC1（閒置就結束）對 FC7（每次冷啟動要付 0.5–0.6 秒）。閒置時間 N 越短越省記憶體，冷啟動越頻繁。本 spec 沿用 N = 120 秒（OD2）。
- FC5（孤兒上限要短）對 Spec 031 Evidence 8（解碼中不能中斷）。子程序在解碼中看不到 pipe 關閉。所以子程序需要一個不受解碼阻塞的父程序監看（Behavior 7）。
- FC12（ad-hoc、無權限）對 FC15（sandbox）。sandbox 下 XPC 是 Apple 建議的做法；目前不 sandbox，`Process` 較簡單。

Problem：在不改 `VoiceRecognizerRouter` 的閘門語意、不改按鍵與浮動條行為的前提下，讓 SenseVoice 的記憶體在閒置後確實歸還，且失敗時 fail-closed、自動重啟、不留孤兒，熱辨識的額外延遲在 Spec 030／031 的預算內。

### Solution Space

| 方案 | 說明 | 滿足 | 取捨／變差 | 判定 |
| --- | --- | --- | --- | --- |
| S0 空設計 | 維持同程序卸載。 | FC2–FC4、FC6–FC10、FC12–FC14 | FC1 不滿足（Evidence 1）；FC11 不滿足 | 否決 |
| S0' 同程序修補 | `malloc_zone_pressure_relief`、關閉 ORT arena。 | 同 S0 | Evidence 1 實測無效 | 否決 |
| **S1 `Process`（或 `posix_spawn`）＋ pipe 的子程序執行檔（建議）** | `Taipo.app/Contents/Helpers/TaipoVoiceHelper`。輸入法程序按需啟動它，以 pipe 傳二進位框，閒置時 `SIGKILL` 並回收。 | FC1–FC14 | FC5：孤兒處理要自己做（Behavior 7）；FC15：sandbox 時需另加 `com.apple.security.inherit`（推論） | **採用（OD1 建議 A）** |
| S2 XPC service | `Taipo.app/Contents/XPCServices/TaipoVoice.xpc`，由 launchd 按需啟動，以 `NSXPCConnection` 傳資料。 | FC1（需服務自己 `exit`）、FC3、FC4、FC8–FC11、FC15 | FC12 未驗證：ad-hoc 簽章的第三方 input method 能否啟動自己的 XPC service 不確定（Evidence 9），驗證需要安裝到 `~/Library/Input Methods/`；FC1：launchd 何時結束閒置服務不由我們控制（推論），要靠服務自己 `exit`；FC13：CI 上沒有 bundle，難以測真實崩潰；SwiftPM 不產生 `.xpc` bundle，要在 `install-ime.sh` 手動組裝 | 備選（OD1 選項 B） |
| S3 launchd agent | `~/Library/LaunchAgents/` 下的常駐程序。 | FC11 | FC12 違反（新增 launchd 設定檔、要安裝與移除）；FC1：常駐就不歸還 | 否決 |
| S4 `fork` 不 `exec` | 複製輸入法程序。 | — | 多執行緒的 Swift／Objective-C 程序 fork 後只能呼叫 async-signal-safe 函式（推論：AppKit、dispatch 狀態不可用）；FC11 不變好 | 否決 |
| S5 音訊走暫存檔或檔案型共享記憶體 | 用檔案傳 3.84 MB 音訊以省複製。 | FC6 略好 | FC9 違反 | 否決（pipe 傳 3.84 MB 的成本見 C20，由 Stage 0 量） |
| S6 每次辨識都開新子程序 | 不保留已載入的子程序。 | FC1 最好 | FC7、FC6：每次預覽都要付 0.5–0.6 秒，Spec 031 不可行 | 否決 |

Pattern：S1 是「可拋棄的工作程序（disposable worker process）」：把會洩漏或會崩潰的函式庫放進一個可以整個丟掉的程序，以程序結束作為唯一可靠的資源回收點。

## Simplification Review

1. **質疑需求**
   - 子程序：FC1、FC11。Evidence 1 證明同程序內沒有其他保證有效的做法。
   - 父程序監看：FC5。pipe 關閉在解碼中看不到。
   - 請求逾時：FC3、FC4。子程序卡住時，序列 queue 會永遠阻塞。
   - 預覽不重啟規則：Spec 031 Behavior 10 加 J11 會讓崩潰時每 0.4 秒重啟一次。
   - 框上限：子程序的記憶體不可被錯誤的長度欄位撐爆。
   - 子程序自報的推論耗時：C20 量測 IPC 額外延遲的唯一來源。
2. **刪除**
   - 刪除子程序內的 log：子程序不呼叫 `os.Logger`、不寫 stderr。耗時與錯誤代碼放在回應框裡，由輸入法程序照 `VoicePrivacyLog` 記錄。
   - 刪除「優雅關閉」訊息：子程序沒有要保存的狀態，結束一律 `SIGKILL`。
   - 刪除子程序內的 s2twp 轉換：轉換留在輸入法程序的 `SenseVoiceRecognizer`，子程序只回傳原文。
   - 刪除設定 App 的子程序就緒檢查：缺子程序時在觸發語音時報錯（C10），`VoiceSettings.isAvailable()` 不改。
   - 刪除「啟動時預先啟動子程序」：沿用 OD2=A 按需啟動。
   - 刪除 Breeze 移到子程序：Breeze 卸載後是否歸還記憶體未量測，不在本 spec（Non-goals）。
3. **簡化**
   - 不改 `VoiceRecognizerRouter`。子程序只是 `OfflineSenseVoiceBackend` 的另一個實作，由 `BackendFactory` 建立（Evidence 7）。
   - 閒置計時沿用 `SenseVoiceRecognizer` 現有的計時器；`unload()` 從「釋放 C 物件」改為「結束並回收子程序」。
   - 一次最多一個請求在途：`SenseVoiceRecognizer` 的序列 queue 與路由器閘門已保證，協定不做 pipelining，也不需要多路分派。
   - 模型路徑在第一個 `load` 框傳送，不放命令列參數（`ps` 看得到命令列參數，且含家目錄路徑）。
4. **縮短驗證週期**
   - 協定編碼與解碼以 case file 做單元測試，不需要子程序。
   - 崩潰、逾時、孤兒、SIGPIPE 以一個測試專用的假子程序執行檔測試（照指令回應、睡眠、崩潰），不需要模型，CI 可跑。
   - Stage 0 先用最小探針確認記憶體歸零與冷啟動時間，再寫正式程式。
5. **自動化**：Budget 以 `taipo-asr-preview` 新增的子程序模式重播 Tier 1 公開 WAV，同時量兩個程序的 `phys_footprint`。

## Behavior

1. **形式與位置**（FC1、FC11、FC12、OD1）：SenseVoice 在子程序 `TaipoVoiceHelper` 內載入與辨識。子程序執行檔放在 `Taipo.app/Contents/Helpers/TaipoVoiceHelper`。輸入法程序從 `Bundle.main` 解析這個路徑，以 `Process` 或 `posix_spawn` 啟動它。輸入法程序不 `dlopen` sherpa-onnx。
2. **替換點**（FC2、FC10、FC14）：
   - 子程序以 `OfflineSenseVoiceBackend` 的新實作接入，由 `SenseVoiceRecognizer` 的 `BackendFactory` 建立。
   - `VoiceRecognizerRouter` 不修改。FIFO 閘門、`preview` 准入與 `.skipped` 語意照 Spec 030 Z2、Spec 031 Behavior 8。
   - `SenseVoiceRecognizer` 照舊負責閒置計時、s2twp 轉換、`recognitionEvent` 與預覽／定稿的區分。
   - 輸入法程序側的介面只有「16 kHz mono `[Float]` → `String`」。iOS 與評測工具（`taipo-asr`）可以繼續使用同程序的 backend。
3. **生命週期**（FC1、FC4、OD2）：
   - 輸入法程序啟動時，或選用 Breeze 時，不啟動子程序。
   - 第一個 SenseVoice 請求（預覽或定稿）啟動子程序，送 `load` 框，等到 `ready` 回應後才送辨識請求。
   - 子程序已載入時，後續請求直接使用它，並重設閒置計時器。
   - 閒置 N 秒（OD2，建議 120 秒）、關閉語音總開關、關閉實驗旗標或切回 Breeze 時，輸入法程序對子程序送 `SIGKILL` 並回收。
   - 任何時刻最多一個子程序。
4. **Z2 以程序語言重述**（FC2）：`unloadAndWait()` 只在子程序已被回收（`waitpid` 已返回）後才返回。所以路由器開始載入 Breeze 時，子程序的記憶體已由系統收回。
5. **異常結束與自動重啟**（FC3、FC4、FC11）：
   - 子程序異常結束時，當下的請求拋出可讀錯誤（`SenseVoiceFailure`）。`VoiceSession` 照 Spec 030 Z7 顯示錯誤 2 秒、不送字、不載入 Breeze。
   - 異常結束後，`SenseVoiceRecognizer` 丟棄這個 backend 並回收子程序。下一次請求重新啟動子程序（受 Behavior 6 限制）。這一點改變現在 `runLocked` 在錯誤後保留 `backend` 的行為（Evidence 7）。
6. **預覽不重啟異常結束的子程序**（FC4、FC7；Spec 031 Behavior 10、J11；OD6）：
   - 子程序異常結束後，預覽請求不啟動新的子程序，直接拋錯。本規則的「失敗」也包含啟動失敗（C10）與 `load` 回 `error`（C11）（2026-11-24 主 session 釐清，Owner 授權的小決定）：任何子程序失敗之後，預覽都不重新啟動子程序，避免每 0.4 秒重啟一次。Spec 031 J11 的規則照舊：浮動條不顯示錯誤、保留上一個暫定文字。
   - 只有定稿請求會重新啟動子程序。定稿重新啟動成功後，預覽恢復正常。
   - 閒置結束、切換引擎或關閉開關屬於正常結束，不受本規則限制：第一個預覽照 Spec 031 Behavior 10 可以啟動子程序。
7. **不留孤兒**（FC5、OD5）：
   - 子程序以一條獨立執行緒監看父程序（例如 kqueue `EVFILT_PROC` `NOTE_EXIT`，或 `getppid()` 輪詢）。父程序結束時，子程序立即 `_exit`，即使正在解碼。
   - 子程序讀到請求 pipe 的 EOF 時也立即 `_exit`。
   - 上限：輸入法程序結束（含 `kill -9`）後 1 秒內（OD5 建議值）子程序不存在。
8. **IPC 協定**（FC6、FC8、FC9、FC10）：
   - 通道：子程序啟動時把原本的 stdin、stdout 複製到私有 fd，再把 fd 0、1、2 都導到 `/dev/null`，然後才載入 sherpa-onnx。函式庫的任何輸出都不會混進協定通道。
   - 框：固定標頭（magic、協定版本、類型、請求編號、內容長度）加內容。數字一律 little-endian。
   - 請求類型只有兩種：`load`（模型、tokens、dylib 路徑與 `SenseVoiceBackendConfig.evaluated` 的設定）與 `transcribe`（float32 樣本）。
   - 回應類型：`ready`（載入毫秒數）、`text`（UTF-8 原文、子程序量的推論毫秒數）、`error`（錯誤代碼：缺 runtime、缺模型檔、載入失敗、辨識失敗）。`error` 不帶自由文字，所以不會帶出路徑。
   - 樣本直接以 float32 位元組傳送，不轉 JSON 或文字。
   - 上限：一次 `transcribe` 最多 1,920,000 個樣本（120 秒，Spec 012 上限的 2 倍，只作防呆）；回應文字最多 65,536 位元組。超過上限的請求在送出前拋錯；超過上限的回應視為協定錯誤。
   - 一次最多一個請求在途；回應的請求編號必須等於最近一次請求的編號。
9. **逾時**（FC3、FC4、OD4）：
   - 每個請求（預覽或定稿）從開始到讀完回應，總共最多 T 秒（OD4，10 秒，與 Spec 012 `VoiceSession` 的辨識逾時相同）。寫入也受這個期限限制，因為子程序卡住時 3.84 MB 的寫入可能永遠阻塞。
   - 冷啟動（啟動到 `ready`）算在同一個請求的 T 秒內，只能用剩下的時間；辨識只能用冷啟動之後剩下的時間（2026-11-24 主 session 釐清：原文「冷啟動另有 10 秒」會讓一次冷啟動的定稿最多佔住路由器 20 秒，而 `VoiceSession` 10 秒就放棄）。
   - 冷啟動之後的第一個請求不論如何結束（成功、錯誤，或在送出前因超過樣本上限被拒），都結束冷啟動的預算。下一個請求有完整的 T 秒（2026-11-24 釐清：驗證者發現超過上限的第一個請求會留下過期的期限，使下一個正常請求被當成逾時）。
   - 逾時後，輸入法程序 `SIGKILL` 並回收子程序，請求拋出逾時錯誤，視為異常結束（Behavior 5、6）。
10. **輸入法程序不因子程序結束而當掉**（FC11）：寫入協定 pipe 的 fd 設 `F_SETNOSIGPIPE`（或輸入法程序忽略 SIGPIPE）。寫入已結束的子程序得到 `EPIPE`，以異常結束處理。
11. **紀錄與隱私**（FC8、FC9）：
    - 子程序不呼叫 `os.Logger`，fd 1、2 導到 `/dev/null`（Behavior 8）。
    - 輸入法程序以 `VoicePrivacyLog` 記錄子程序生命週期：`helper_launch`（冷啟動毫秒數）、`helper_exit`（原因：`idle`、`unload`、`crash`、`timeout`、`protocol`、`launch_failed`，以及結束狀態或訊號編號）。`unload` 涵蓋切換引擎與關閉開關：路由器兩者都只呼叫 `unloadAndWait()`，`SenseVoiceRecognizer` 分不出來，也不需要分。不記錄辨識文字、音訊、家目錄路徑或 pid 以外的識別資料。
    - Spec 030 的 `load`、`unload_idle` 與 `recognitionEvent` 照舊；`recognitionEvent` 的耗時是輸入法程序量的來回時間。
    - 辨識文字只出現在 `text` 回應框與輸入法程序記憶體中。
12. **與 Spec 030 Z10 的關係**（FC1）：
    - 本 spec 通過後，Z10 的量測定義改為：同一時刻輸入法程序與子程序的 `phys_footprint` 相加；子程序不存在時以 0 計。Z10 原文的「RSS」改為 `phys_footprint`。
    - Z10「卸載後 ≤ 500 MB」以 C17 判定；「單次辨識峰值 ≤ 850 MB」以 C18 判定。兩者都在安裝後的真實輸入法上量測才算數（C18、C17 的 Stage 3 量測）。
    - Spec 031 J18（CPU）、J20（峰值）與 Spec 030 Z11 同樣改為兩個程序合計，以 C21 重新量測。
    - 以上修改已於 2026-11-24 寫入 Spec 030、031（OD8）。
13. **打包、簽章與測試用 target**（FC12、FC13）：
    - 新增三個 target（暫名）：協定 target `TaipoVoiceHelperProtocol`（框的編碼與解碼，不依賴 sherpa-onnx，輸入法程序與子程序共用）；可執行 target `taipo-voice-helper`（依賴協定 target 與 `TaipoSherpa`，不依賴 AppKit）；測試專用的假子程序可執行 target（只依賴協定 target，照測試指令回應、睡眠或崩潰，不需要模型，讓 CI 能測真實程序的失敗，FC13）。
    - `install-ime.sh` 建置這個 target，複製到 `Contents/Helpers/TaipoVoiceHelper`，先單獨以 ad-hoc 簽章，再簽整個 bundle，最後以 `codesign --verify --strict --deep` 檢查。
    - 子程序不啟用 hardened runtime。理由：library validation 會阻擋從 `~/Library/Application Support/Taipo/runtimes/` 載入、簽章者不同的 sherpa-onnx dylib（推論，Stage 1 確認）。
    - 本 spec 的起草與 Stage 0 不執行 `install-ime.sh`；Stage 3 由 Owner 同意後執行。

## Stages

本 spec 分四個階段。前一階段未通過就停止並回報 Owner。

### Stage 0：最小可行性實測（spec 接受後、寫正式程式前）

- 做法：在 session scratchpad 寫兩個最小程式，不 commit：
  - 主程序：模擬輸入法程序，以 pipe 啟動子程序並量測。
  - 子程序：呼叫 sherpa-onnx C API（同 Z10 C 探針的設定）載入、辨識、等待結束。
- 輸入：Tier 1 公開語料 `ascend_mixed` 的 `ascmix_0001`、`0002`、`0003`、`0006`、`0012`（同 Z10 探針），以及 `common_voice_zh_tw` 前 10 句。不用 `private/`，不新增下載。
- 量測方法也在 Stage 0 驗證：主程序讀子程序的 `phys_footprint` 用 `proc_pid_rusage(RUSAGE_INFO_V4)` 的 `ri_phys_footprint` 與 `ri_lifetime_max_phys_footprint`，並以 `footprint` 指令交叉檢查。同使用者的子程序能否這樣讀取，尚未確認；不能讀時改由子程序在回應框中自報。
- 結果寫成 repo 根目錄的 `vcore-exp…-helper-probe-2026-MM-DD.md`（沿用 Z10 探針報告格式），不含辨識文字。

Stage 0 通過條件（數字為 OD3 建議值，Stage 0 前由 Owner 確認）：

1. 16 輪「啟動 → 載入 → 辨識 1–5 句 → `SIGKILL` → 回收」後，每輪回收後子程序不存在，主程序 `phys_footprint` 不隨輪數上升（第 16 輪 ≤ 第 1 輪 ＋ 10 MB）。
2. 同一個子程序連續辨識 200 次 8 秒視窗（模擬約 80 秒的預覽），子程序 `phys_footprint` 不持續上升（最後 50 次的平均 ≤ 前 50 次平均 ＋ 50 MB）。Z10 探針只量過建立／銷毀循環，沒量過這個情況。
3. 子程序峰值 `phys_footprint` ≤ 750 MB。「留約 100 MB 給輸入法程序」是假設：輸入法程序的基準尚未量測，在 Stage 2 以 bench 程序、Stage 3 以真實輸入法量測（C17）。
4. 冷啟動 p50 ≤ 800 ms、p95 ≤ 1,200 ms（16 次）。
5. 熱辨識 IPC 額外延遲：8 秒視窗 p50 ≤ 5 ms、p95 ≤ 20 ms；60 秒樣本 p95 ≤ 30 ms（各 50 次）。
6. 主程序在子程序閒置時、以及子程序解碼 60 秒樣本途中被 `kill -9`，子程序都在 1 秒內不存在（各 5 次）。

Stage 0 條件修訂（2026-11-24，主 session 依 Owner 授權的小決定；依據 `vcore-spec033-stage0-report-2026-11-24.md` 第 2 輪；原條件保留在上方）：

- 條件 3 改為相對基準：同一工作量下，子程序峰值 ≤ 同程序基準峰值 ＋ 30 MB。理由：同程序基準 54 次中也有 1 次超過 750 MB（770.0 MB），p50 為 617.4 MB，子程序 p50 為 590.5 MB；750 MB 是推論值，低於 SenseVoice 本身的峰值。絕對預算改由 C17（Stage 2、3 量兩個程序合計）把關。
- 條件 4 分三類判定：同一主程序反覆啟動、新主程序啟動已執行過的執行檔，都維持 p50 ≤ 800 ms、p95 ≤ 1,200 ms。新執行檔第一次執行（安裝或更新後第一次語音）另訂 p95 ≤ 2,000 ms。
- 條件 5 只以 1 分鐘 load ≤ 6 的區塊判定；高負載區塊只列出，不判定。
- 依修訂條件，第 2 輪結果：條件 1–6 全部 PASS（實測；條件 3 的完整工作量最壞峰值約 800 MB 是推論，Stage 2 以 C17 實測）。Stage 1 可以開始。
- Stage 1 必須沿用報告中的探針教訓：先佔住 fd 0–2 再建立監看執行緒；只有 `getppid()` 改變或事件帶 `NOTE_EXIT` 時才結束子程序，`kevent` 出錯不可當成父程序已結束。

### Stage 1：協定、子程序與假子程序（單元測試）

實作 Behavior 1–2、5–11、13 的程式與 C1–C16、C23 的測試。不碰輸入法程序的打包。

Stage 1 實作紀錄（2026-11-24，證據見 `vcore-spec033-stage1-report-2026-11-24.md`）：

- Target 名稱：`TaipoVoiceHelperProtocol`（框、子程序執行環境、`posix_spawn`）、`taipo-voice-helper`、`taipo-voice-helper-fake`。輸入法程序側的 backend 是 `Sources/TaipoVoice/VoiceHelperBackend.swift`，由 `SenseVoiceRecognizer.helperBackendFactory` 建立；`defaultMakeBackend` 仍是同程序 backend，Stage 2 才切換。
- Behavior 6：第一版只把崩潰、外部結束、逾時、協定錯誤算進預覽不重啟。2026-11-24 主 session 決定啟動失敗與 `load` 回 `error` 也算，已改。
- `load` 回 `error` 時，`helper_exit` 的原因記為 `launch_failed`（Behavior 11 的原因清單沒有更貼近的值）。
- Behavior 13 的推論已確認：同一個子程序執行檔以 `codesign --options runtime` 簽章後，`load` 回 `error`（載入失敗）；只用 ad-hoc 簽章時回 `ready`。
- 與本 spec 文字不符之處：`Tests/TaipoVoiceTests/VoiceRecognizerRouterTests.swift` 不存在；既有 Z2、J7 測試用 `ManagedSpeechRecognizer` 假物件，無法「改用子程序 backend」。改以新的 C4、C5 測試在子程序 backend 上重跑 Z2、J7 的情境，既有測試維持原樣並通過。
- C12 的「T − 1 ms」無法用真實程序穩定測。改為：期限計算以可注入時鐘測 T − 1 ms 與 T 兩側；真實程序以 T = 1 秒、回應 0.3 秒與不回應兩側測。

### Stage 2：接入輸入法程序與量測工具

`BackendFactory` 改用子程序；`taipo-asr-preview` 新增子程序模式；量 C19–C21。

Stage 2 實作紀錄（2026-11-24）：
- 輸入法程序：`Sources/TaipoIMEApp/main.swift` 的 `VoiceState.senseVoice` 以 `SenseVoiceRecognizer.helperBackendFactory` 建立 backend，子程序路徑為 `VoiceHelperConfiguration.bundledExecutableURL(appBundle: Bundle.main.bundleURL)`，即 `Taipo.app/Contents/Helpers/TaipoVoiceHelper`。`helper_launch`、`helper_exit` 寫到同一個 voice log。實驗旗標、路由器閘門、預覽准入與引擎選擇都不變。
- 釐清：`SenseVoiceRecognizer.defaultMakeBackend` 仍是同程序 backend。只有輸入法程序改用子程序。理由：`taipo-asr-preview` 不加 `--helper` 時必須仍是 Spec 030、031 原本的量測定義（OD8 在 Stage 3 之後才修改），而且 C7、C20 需要同程序的對照。
- `install-ime.sh`：以 `swift build -c release --product taipo-voice-helper` 建置子程序（不需要 Metal），複製到 `Contents/Helpers/TaipoVoiceHelper`，先單獨 ad-hoc 簽章，再簽整個 bundle，最後 `codesign --verify --strict --deep`；子程序帶 hardened runtime 時中止。bundle 的 `--deep` 簽章會以同樣方式（ad-hoc、無 runtime）重簽子程序，所以子程序不另設 identifier。
- 量測工具：`taipo-asr-preview --helper <路徑> --block budget|c17|c19|c20`。不加 `--helper` 時輸出與 Spec 031 相同。C20 的子程序耗時來自 `text` 框的推論毫秒數，經 `VoiceHelperConfiguration.onRequestTiming` 取得；輸入法程序不設定它。CPU 為本程序、已回收的子程序（`RUSAGE_CHILDREN`）與存活子程序（`proc_pid_rusage`）相加；記憶體為兩個程序的 `phys_footprint`，每 20 ms 取樣同一時刻的和，另以兩者生命週期峰值相加作為上界。
- C17 在工具中以短閒置期限（`--idle-seconds`，預設 3 秒）走真實的閒置卸載路徑（`helper_exit reason=idle`），閒置 120 秒的情況由 Stage 3 的 C24 確認。

### Stage 3：Owner 安裝與真機量測

Owner 同意後執行 `scripts/install-ime.sh`，在真實輸入法上量 C17、C18、C22，並執行 C24。Z10 依 Behavior 12 判定。

**Stage 3 紀錄（2026-11-24 13:12–14:55，主 session 安裝 `b847930`，Owner 真機操作；MacBookPro18,3；load 5–35；`footprint` 每 2 秒取樣與 `log stream` 只保留 ASCII key=value；實測）：**

- C24 PASS：3 次 `helper_exit reason=idle`，距最後一次使用 120.1–121.6 秒；之後沒有 `TaipoVoiceHelper`；log 沒有辨識文字（只有 `chars=` 數字）。
- C19 PASS：真機冷啟動 3 次 689.0、752.4、763.3 ms（上限 1,200 ms）；8 句定稿 106–777 ms，0 錯誤。
- C17 PASS（Owner 同意真機 3 次，16 次沿用 Stage 2 工具結果）：閒置結束後輸入法程序 425、433 MB（decision model 已載入，基準 405–460 MB），以及 45 MB（decision model 關閉，基準 32 MB）；不上升，皆 ≤ 500 MB。
- C18 PASS：依修訂後前置條件（`decisionModelEnabled = 0`），同一時刻合計峰值 654 MB（輸入法 53 MB ＋ 子程序 601 MB）。觀察值：decision model 開啟時合計 1,032 MB（輸入法 436–460 MB）。
- C22 PASS：子程序存在時以 `kill -9` 結束輸入法程序（只結束輸入法，不結束同名的桌面 App），子程序約 100 ms 內消失，1 秒後無殘留；輸入法自動重新啟動，下一句正常送字（312.5 ms）。
- C10 PASS：子程序改名後說一句話，浮動條顯示啟動失敗訊息；log 為 `helper_exit reason=launch_failed status=errno:2`，預覽只啟動 1 次、不重啟，定稿 `chars=0 error=true`，沒有改用 Breeze（輸入法程序沒有開啟 Breeze 檔案）；log 不含路徑。改回原名後 `codesign --verify --strict --deep` 通過。
- 量測後 `decisionModelEnabled` 已恢復為 1。

## Acceptance

測試計畫：case file 為 `Tests/TaipoVoiceTests/Cases/voice-helper-frame-cases.json`。`Tests/TaipoVoiceTests/VoiceHelperProtocolTests.swift` 以 `@Test(arguments:)` 迭代它（C6 的邊界兩側）。`Tests/TaipoVoiceTests/VoiceHelperProcessTests.swift` 以測試專用的假子程序執行檔測真實程序的啟動、崩潰、逾時、孤兒與 SIGPIPE（C1–C5、C7–C16）。`Tests/TaipoVoiceTests/SenseVoiceFlagTests.swift`、`Tests/TaipoVoiceTests/VoicePreviewRouterTests.swift` 與 `Tests/TaipoVoiceTests/VerifiedRegressionTests.swift` 的既有 Z2、J7 測試維持原樣並必須通過。C4、C5 在子程序 backend 上重跑 Z2、J7 的情境。（2026-11-24 更正：原文寫的 `VoiceRecognizerRouterTests.swift` 不存在。）

### Behavior
- C1：具名測試：選用 SenseVoice 但尚未觸發語音時，子程序啟動次數為 0；選用 Breeze 時，錄音、定稿與 `refresh` 全程子程序啟動次數為 0（正向對照：同一段假錄音在 SenseVoice 下啟動次數為 1）。
- C2：具名測試：第一個請求（預覽或定稿各測一次）啟動 1 個子程序，`ready` 之前不送 `transcribe`，回傳原文；閒置期限內第二個請求使用同一個 pid（啟動次數維持 1）；任何時刻子程序數 ≤ 1。
- C3：具名測試（可控計時器）：最後一個請求後 N − 1 ms 子程序仍存在；N 時子程序被 `SIGKILL` 並回收；下一個請求啟動新的子程序並成功回傳。關閉語音總開關、關閉實驗旗標同樣立即結束並回收。
- C4：具名測試：Z2 程序版：從 SenseVoice 切到 Breeze 時，事件順序為「子程序回收」先於「Breeze 載入開始」；`unloadAndWait()` 返回時 `waitpid` 已返回。既有 Z2 與 J13 測試通過。
- C5：具名測試：預覽與定稿走同一個子程序；路由器閘門忙碌時預覽回報 `.skipped`，且子程序沒收到請求；假子程序記錄的同時在途請求數最大為 1。
- C6：具名測試（case file）：協定框的編碼與解碼：0、1、128,000、960,000、1,920,000 個樣本往返後位元組相同；1,920,001 個樣本在送出前拋錯且子程序沒收到資料；回應文字 0 位元組、含中英混合與 4 位元組 UTF-8 字元時原樣還原；65,536 位元組接受、65,537 位元組視為協定錯誤。
- C7：具名測試：同一段假原文，子程序 backend 與同程序 backend 經 `SenseVoiceRecognizer` 後的輸出相同（s2twp、`traditionalTW` 與 `simplifiedCN` 各一）；轉換只發生在輸入法程序。
- C8：具名測試：後端中立：輸入法程序側的子程序 backend 只依賴協定 target，不 import `TaipoSherpa`；以只實作「samples → text」的假子程序跑完 C1–C5，結果相同。

### Failure and retry
- C9：具名測試：假子程序在辨識中崩潰（`exit(255)`、`SIGKILL` 各一；2026-11-24 起不測 `abort`，避免 macOS 為假子程序產生崩潰報告）：請求拋出可讀錯誤，`VoiceSession` 顯示錯誤 2 秒、不送字，Breeze 沒有載入或辨識；下一個定稿請求啟動新的子程序並成功送字。
- C10：具名測試：子程序執行檔不存在或不可執行：請求拋出可讀錯誤（不含家目錄絕對路徑），不改用 Breeze；記錄 `helper_exit reason=launch_failed`；之後的預覽不啟動子程序（Behavior 6）；補回執行檔後下一個定稿請求成功，之後預覽恢復。
- C11：具名測試：子程序回應 `error`（缺 runtime、缺模型檔、載入失敗各一）：輸入法程序對應到 Spec 030 的 `SenseVoiceFailure` 並顯示可讀錯誤；子程序被回收；之後的預覽不啟動子程序（Behavior 6）；補齊檔案後下一個定稿請求重新啟動並成功。
- C12：具名測試：逾時（測試以可控期限縮短 T）：假子程序在 T − 1 ms 回應時請求成功、子程序保留；不回應時，T 時子程序被 `SIGKILL` 並回收，請求拋出逾時錯誤，序列 queue 解除阻塞；假子程序不讀 stdin 時，大樣本的寫入同樣在 T 時結束；冷啟動在期限前 1 ms 回 `ready` 時成功、不回 `ready` 時在期限逾時；冷啟動與辨識共用同一個 T：冷啟動用掉的時間從辨識的期限扣除（可注入時鐘）。
- C13：具名測試：協定錯誤：magic 錯、版本錯、長度超過上限、請求編號不符、UTF-8 無效時，輸入法程序不回傳任何部分文字、結束並回收子程序、拋出錯誤；下一個定稿請求成功。
- C14：具名測試：不留孤兒：啟動假子程序的父程序（測試中另開的中介程序）在子程序閒置時與子程序「解碼」（睡眠模擬）中被 `kill -9`，子程序都在期限內（OD5）不存在；正向對照：父程序存活時子程序持續存在。
- C15：具名測試：預覽不重啟：子程序異常結束後，同一次錄音的後續預覽不啟動子程序（啟動次數不增加）、浮動條保留上一個暫定文字；放開後定稿啟動新的子程序並成功送字；之後的預覽恢復。正向對照：閒置結束後的第一個預覽會啟動子程序。
- C16：具名測試：子程序在兩次請求之間被外部 `kill -9`：下一次請求寫入得到 `EPIPE`，輸入法程序（測試程序）沒有因 SIGPIPE 結束，請求拋錯並回收；之後的定稿請求重新啟動並成功。

### Budget
- C17：[measure] 閒置結束後記憶體（前置條件：該輸入法程序自啟動後沒有載入過 Breeze，否則基準受 Breeze 卸載的影響）：子程序回收後子程序不存在（以 0 計），輸入法程序 `phys_footprint` ≤ 第一次語音前的基準 ＋ 20 MB，且 ≤ 500 MB（Spec 030 Z10）；連續 16 次「語音 → 閒置結束」不隨次數上升（推論建議值，OD3）。Stage 2 以 `taipo-asr-preview` 子程序模式量；Stage 3 在安裝後的輸入法程序上以 `footprint` 量。
- C18：[measure] 單次辨識峰值（前置條件：`decisionModelEnabled = 0`，且輸入法程序自啟動後沒有載入過 decision model；decision model 不在語音資料路徑上，它的記憶體不屬於本 spec。開啟時的合計只記為觀察值。Owner 授權主 session 決定，2026-11-24）：同一時刻輸入法程序加子程序的 `phys_footprint` ≤ 850 MB（Spec 030 Z10）。若只能取得各自峰值，以兩者相加作為上界判定。
- C19：[measure] 冷啟動（啟動子程序到 `ready`）：p50 ≤ 800 ms、p95 ≤ 1,200 ms；首次語音從放開到送字 p95 ≤ 1,900 ms（冷啟動 p95 ＋ Spec 030 Z11 p95 700 ms）（推論建議值，OD3）。
- C20：[measure] 熱辨識 IPC 額外延遲：8 秒視窗 p50 ≤ 5 ms、p95 ≤ 20 ms；60 秒樣本 p95 ≤ 30 ms（推論建議值，OD3）。
- C21：[measure] 跨程序重測 Spec 031 與 Spec 030 的預算，數字照原目標：J17 預覽更新延遲 p50 ≤ 500 ms、p95 ≤ 900 ms；J18 兩個程序合計平均 CPU ≤ 150%、尖峰 ≤ 400%；J19 定稿延遲增加 p50 ≤ 50 ms、p95 ≤ 200 ms；J20 合計峰值 ≤ 850 MB；Z11 p50 ≤ 400 ms、p95 ≤ 700 ms。指令：`swift run -c release taipo-asr-preview --wav-dir <Tier 1 公開 WAV 目錄> --helper <子程序路徑>`（`--helper` 為 Stage 2 新增的選項）。

### Observability
- C22：[manual] Owner 真機孤兒檢查：在安裝後的輸入法說一句讓子程序存在，執行 `pkill -9 -x Taipo`，1 秒後 `pgrep -x TaipoVoiceHelper` 沒有輸出；輸入法被系統重新啟動後，下一句語音正常送字。
- C23：具名測試：`helper_launch` 與 `helper_exit` 紀錄只含 Behavior 11 所列欄位，不含辨識文字、音訊、家目錄絕對路徑；子程序 target 的原始碼不含 `Logger`、`print`、`NSLog`、`FileHandle.standardError` 呼叫（靜態檢查）；正向對照：`VoiceReport.text` 仍為定稿文字。
- C24：[manual] Owner 真機：以 `log stream --level info --predicate 'subsystem == "com.unknowntpo.inputmethod.Taipo" AND category == "voice"'` 看到第一句語音時的 `helper_launch`、閒置 120 秒後的 `helper_exit reason=idle`；同時 `pgrep -x TaipoVoiceHelper` 在結束後沒有輸出；log 中沒有辨識文字。

### Test plan

C6 的列由 case file 渲染（`swift run taipo-dev render-test-plan`）：

<!-- test-plan:start Tests/TaipoVoiceTests/Cases/voice-helper-frame-cases.json -->
| ID | Case | Given | Expect |
| --- | --- | --- | --- |
| C6 | samples-empty | 0 個樣本 | 往返後為 0 個樣本 |
| C6 | samples-one | 1 個樣本 | 往返後位元組相同 |
| C6 | samples-preview-window | 128,000 個樣本（8 秒） | 往返後位元組相同 |
| C6 | samples-spec012-max | 960,000 個樣本（60 秒） | 往返後位元組相同 |
| C6 | samples-at-cap | 1,920,000 個樣本 | 接受，往返後位元組相同 |
| C6 | samples-over-cap | 1,920,001 個樣本 | 送出前拋錯，子程序沒收到資料 |
| C6 | text-empty | 0 位元組文字 | 回傳空字串 |
| C6 | text-mixed | 中英混合加一個 4 位元組 UTF-8 字元 | 原樣還原 |
| C6 | text-at-cap | 65,536 位元組文字 | 接受 |
| C6 | text-over-cap | 65,537 位元組文字 | 協定錯誤，不回傳部分文字 |
| QW8 | v2-load-roundtrip | 版本 2 `load`：模型目錄、語言 `Chinese`、cache 上限 33,554,432 位元組 | 往返後相同；標頭版本 2；內容沒有 dylib 路徑 |
| QW8 | v2-load-unicode-dir | 版本 2 `load`：模型目錄含中文、cache 上限 0 | 往返後相同 |
| QW8 | v2-load-v1-reader | 版本 2 `load` 交給版本 1 的讀取端 | 協定錯誤（版本不符） |
| QW8 | v2-transcribe-empty | 版本 2 `transcribe`，0 個樣本 | 除了版本欄位，與版本 1 位元組相同 |
| QW8 | v2-transcribe-preview-window | 版本 2 `transcribe`，128,000 個樣本（8 秒） | 除了版本欄位，與版本 1 位元組相同 |
| QW8 | v2-transcribe-chunk-max | 版本 2 `transcribe`，160,000 個樣本（一段的上限） | 除了版本欄位，與版本 1 位元組相同 |
| QW8 | v2-text-mixed | 版本 2 `text`：中英混合加一個 4 位元組 UTF-8 字元（示意） | 除了版本欄位，與版本 1 位元組相同；版本 2 讀取端原樣還原 |
| QW8 | v2-text-empty | 版本 2 `text`：0 位元組 | 除了版本欄位，與版本 1 位元組相同 |
| QW8 | v2-text-v1-reader | 版本 2 `text` 交給版本 1 的讀取端，版本 1 `text` 交給版本 2 的讀取端 | 兩者都是協定錯誤，不回傳文字 |
| QW8 | v2-error-gpu | 版本 2 `error`：GPU 不可用 | 往返後相同，代碼 5 |
<!-- test-plan:end -->

## Decisions（Owner 於 2026-11-24 拍板：全部採用建議值）

- OD1：A，`Process`＋pipe 子程序 `Taipo.app/Contents/Helpers/TaipoVoiceHelper`。
- OD2：N = 120 秒。
- OD3：Stage 0 條件 1–6 與 C17–C20 採用本 spec 的建議數字。
- OD4：請求逾時與冷啟動逾時各 10 秒。2026-11-24 主 session 釐清：兩者共用一個 10 秒預算，冷啟動算在請求內（Behavior 9）。
- OD5：孤兒上限 1 秒，以父程序監看執行緒達成。
- OD6：預覽不重啟異常結束的子程序，只有定稿重啟。
- OD7：Spec 032 的直接 ORT 解碼放在子程序內。
- OD8：Stage 3 通過後，在同一個 PR 修改 Spec 030 Z10、Z11 與 Spec 031 J18、J20 的量測定義。

## Open Decisions（原始選項，已於 2026-11-24 拍板）

1. **OD1 — 子程序的形式**：
   - 選項 A（建議）：`Process`（或 `posix_spawn`）＋ pipe 的子程序執行檔（S1）。理由：結束時機由我們決定（`SIGKILL`＋回收），記憶體歸還可驗證；ad-hoc 簽章即可；CI 能測真實崩潰與孤兒。
   - 選項 B：XPC service（S2）。理由：Apple 建議的做法，sandbox 時較自然（FC15）。風險：第三方 ad-hoc 簽章的 input method 內能否啟動未驗證（Evidence 9）；閒置結束要靠服務自己 `exit`；launchd 行為是推論。選 B 時，Stage 0 加一項 Owner 手動步驟：安裝帶最小 XPC service 的測試版輸入法，確認服務能啟動、能回應、`exit` 後下一次請求會被重新啟動。
2. **OD2 — 閒置時間 N**：60 秒／**120 秒（建議，沿用 Spec 030 OD2=A）**／300 秒。理由：冷啟動約 0.5–0.6 秒（Evidence 3），與同程序重新載入相近，所以沿用原值即可。
3. **OD3 — Budget 數字**：Stage 0 條件 1–6 與 C17–C20 的數字都是推論建議值。C21 沿用 Spec 030、031 已定案的數字。
4. **OD4 — 請求逾時 T 與冷啟動逾時**：**各 10 秒（建議）**。理由：與 Spec 012 辨識逾時相同，子程序卡住時不會比現在更晚報錯。替代：冷啟動 5 秒（理由：正常約 0.6 秒）。
5. **OD5 — 孤兒上限**：**1 秒（建議）**，以父程序監看執行緒達成（Behavior 7）。替代：只靠 pipe EOF，上限等於最長解碼時間（60 秒樣本約 1.0–1.6 秒，推論自 Spec 031 Evidence 2）。
6. **OD6 — 異常結束後的重啟規則**：
   - 建議：預覽不重啟，只有定稿重啟（Behavior 6）。
   - 替代 a：預覽也重啟，但兩次啟動至少間隔 2 秒。
   - 替代 b：每次都重啟（最簡單；載入就崩潰時，每 0.4 秒付一次約 0.5 秒 CPU）。
7. **OD7 — Spec 032 的直接 ORT 解碼放在哪個程序**：
   - 建議：放在子程序內，IPC 仍是「samples（加詞彙表）→ text」。
   - 理由：logits 很大。以 Spec 032 Evidence 的形狀 `[1, T+4, 25055]` float32 計算：191 格約 19.1 MB；8 秒視窗約 133 格加 4 個標籤格（每格 60 ms，推論），約 13.7 MB，每 0.4 秒一次；60 秒約 1,004 格，約 100 MB。這比音訊大 25 倍以上。
   - 替代：IPC 回傳 logits，解碼留在輸入法程序。本 spec 不實作，只保留協定版本欄位供未來擴充。
8. **OD8 — 修改 Spec 030 Z10、Z11 與 Spec 031 J18、J20 的量測定義**：依 Behavior 12 改為兩個程序合計、`phys_footprint`。建議：Stage 3 通過後由 Owner 核准，在同一個 PR 修改兩份 spec。

## Non-goals

- Breeze（whisper.cpp）移到子程序。Breeze 卸載後是否歸還記憶體尚未量測；需要時另開 spec。
- 修改 `VoiceRecognizerRouter` 的閘門、預覽准入或引擎選擇。
- 子程序常駐或啟動時預先啟動。
- 多個子程序、請求 pipelining、取消在途推論。
- 查出 sherpa-onnx 或 ORT 內部記憶體不歸還的根因。
- sandbox 與 Mac App Store 上架（OD1 只記錄形式選擇對它的影響）。
- iOS：iOS 上辨識在主 App 程序內執行，不使用子程序（iOS 計畫 §2）。
- 修改按住／免持、60 秒上限、浮動條、預覽間隔與尾段視窗。
- 新增或下載任何模型或函式庫。起草與 Stage 0–2 不執行 `scripts/install-ime.sh`。
