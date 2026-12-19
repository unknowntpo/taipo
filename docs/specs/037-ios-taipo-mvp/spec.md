# Spec 037：iPhone 版 Taipo MVP（語音優先）

Status: Draft（2026-11-26，設計 sub-agent 起草。Owner 已決定「語音優先」，見 OD0；Problem 與其他項目待 Owner 審查）
Revision：2026-11-26 Stage 1 前修訂（實作 sub-agent）。依 Stage 0 報告與 Owner 決定 OD3、OD8 改寫 Behavior 2、4、5、6、7、9、10，新增 Behavior 11（自動返回），改寫 IV3、IV5–IV11，新增 IV32–IV43。OD15、OD16 已由 Owner 決定（同日）。
Date: 2026-11-26
Traceability: enforced（Stage 1 建立 case file 與測試後改為強制，2026-11-26）
Builds on: Spec 001（解碼）、Spec 003（中英混打）、Spec 008（「記住我的選擇」開關）、Spec 009（iOS 鍵盤草稿，未 merge）、Spec 010（清除學習紀錄）、Spec 012（語音輸入、`FillerFilter`）、Spec 030（SenseVoice、OpenCC `s2twp`、Z11 延遲）
Related：`vcore-ios-voice-feasibility-plan-2026-11-23.md`（repo 根目錄，iOS 語音可行性計畫）、`docs/research/vcore-ios-i1-report-2026-11-26.md`（I1 結果）

## 名詞

- **鍵盤擴充**：iOS 的 custom keyboard extension（`TaipoKeyboard`）。在別的 App 裡打字的部分。
- **主 App**：包含鍵盤擴充的 App（`Taipo`）。本 spec 中錄音與辨識都在這裡。
- **完整取用（Full Access）**：鍵盤擴充的 `RequestsOpenAccess`。使用者在「設定」開啟後，鍵盤才能用 App Group、開啟主 App。
- **App Group**：主 App 與鍵盤擴充共用的檔案容器。
- **Darwin notification**：跨程序的通知，只帶名稱，不帶資料。
- **語音來回**：鍵盤按語音鍵 → 開啟主 App → 主 App 錄音與辨識 → 結果經 App Group 回到鍵盤 → 鍵盤插入文字。
- **手動返回**：iOS 26.4 起，App 不能自動回到原本的 App（宿主 App）。使用者要自己點左上角的返回或滑回去（文件，計畫第 1 節第 5 項）。
- **目標 App**：使用者在主 App 內選的 App。主 App 以它的 URL scheme 開啟它，代替手動返回。預設是備忘錄 `mobilenotes://`。也可以選「不自動返回」。
- **自動返回**：主 App 開啟目標 App 的 URL scheme。這不是回到宿主 App：主 App 不知道宿主 App 是哪一個（不用私有 API，OD8）。
- **S2 開關**：主 App 內的設定。關閉時只有 S1。預設關閉（OD3：S2 要在真機通過 E3 才進 MVP）。
- **TestFlight 驗證**：只能在真機量或確認的項目，例如記憶體、jetsam、耗電、真實麥克風。Stage 1 不在真機測；這些項目在 Stage 2 以 TestFlight build 驗證。Acceptance 以 `[measure]` 或 `[manual]` 標記。
- **語音段落（session）**：一次語音來回。以 UUID 識別。
- **I1–I4**：可行性計畫第 3 節的四個實驗。I1 前景辨識、I2 背景錄音與辨識、I3 鍵盤觸發主 App 並收回文字、I4 Apple `SpeechTranscriber` 對照。
- **E 線**：先前的 iOS 工作線（branch `feat/ios-testflight`，已從 repo 刪除），留下 I3 骨架 commit `3810fb7`。**Owner 決定（2026-11-26）：刪除 E 線備份（bundle 與兩份報告已移到垃圾桶，不再沿用）。** `VoiceIPC` 與錄音控制器依本節描述的設計重寫，不從 `3810fb7` 搬檔。
- **L1、L2、L3**：手機打字版面的三個候選（Owner 2026-11-26 評估）。L1「QWERTY 雙標籤」：每鍵印字母與大千注音，同一串鍵同時解成注音與英文。L2：標準注音排列加單次英文，只當基準。L3：QWERTY 加滑動注音，不採用。
- **V1、V2、V3**：L1 的三種標籤樣式。V1 字母為主（預設），V2 等重，V3 注音為主。
- **`phys_footprint`**：iOS 判斷記憶體用量的值，超過上限時程序被 jetsam 終止。

## Intent

Owner 在 iPhone 上用說的打出中英夾雜的句子，句子直接出現在正在用的 App 裡。辨識全部在手機上，不上傳。

可觀察結果：
- 在備忘錄按 Taipo 鍵盤的語音鍵。主 App 開啟並開始錄音。說完按停止，主 App 開啟目標 App（預設備忘錄）。辨識結果出現在游標位置。開啟目標 App 失敗時，使用者手動返回。
- 沒開完整取用時，Taipo 鍵盤仍能打注音與英文（App Review 4.4.1）。語音鍵說明「需要完整取用」。
- 結果只插入一次，插入到鍵盤再出現時的輸入框（OD8：只比對段落 ID）。
- 錄音與辨識文字不寫進任何 log，不離開手機。

### Problem（草稿，Owner 未接受）

「我要在 iPhone 上用說的打出中英夾雜的句子，像在 Mac 上一樣；iPhone 鍵盤不能錄音，所以要繞到主 App，但這個繞路不能讓沒開完整取用的人連字都打不了，也不能把字插錯地方。」

### Owner 決定：語音優先（OD0，2026-11-26，經主 session 轉述）

- iOS MVP 是語音來回。鍵盤擴充有語音鍵，加上 App Review 4.4.1 需要的最少打字能力（沿用 Spec 009 鍵盤）。
- 理由（Owner）：語音已經處理國語與英文夾雜，這就解決了 Owner 的問題。
- L1 混打鍵盤延後。要先有證據顯示手機使用者需要混打（研究進行中）。見「延後的打字工作」。
- 階段改成：Stage 0 量測 I2、I3 與鍵盤擴充的記憶體；Stage 1 語音來回 MVP；Stage 2 TestFlight；打字改進之後再做。

## Evidence

每一項只在這裡寫一次完整條件；後文以「Evidence n」引用。

1. **I1：SenseVoice 在 iPhone 前景可以跑（實測，引用 `docs/research/vcore-ios-i1-report-2026-11-26.md`）**。
   - iPhone Air（iPhone18,4，12 GB），iOS 27.3，Release build。sherpa-onnx v2.0.3 `ios-shared-onnxruntime-static` xcframework，SenseVoice int8 `2025-09-09`。50 段 Tier 1 公開語音，每設定 3 輪。2026-11-26 09:17–09:45。
   - CPU 4 threads：載入 350–392 ms；5 秒段 p95 100–104 ms；峰值 362.6–363.3 MB；閒置 60 秒 339.7–339.9 MB。
   - CoreML EP：峰值 422.7–423.8 MB，比 CPU 慢，載入約 2.2 秒。
   - 卸載並呼叫 `malloc_zone_pressure_relief` 後，CPU 版穩定在 32.6–33.0 MB。
   - 這台手機前景 App 上限約 3.54 GB（推論：每個 snapshot 的 footprint 加 `os_proc_available_memory()` 都是 3540.0 MB）。
   - 延遲不含錄音與 VAD。CER 0.316 只證明辨識有在跑，因為沒做簡轉繁。
   - 400 MB 與 700 ms 是計畫起草時估的暫定值，Owner 還沒定（報告原文）。A14（4 GB）還沒測。
2. **平台限制（文件，計畫第 1 節；研究 agent 收集，未逐一核實，未實測）**。
   - 鍵盤擴充不能用麥克風，開了完整取用也一樣。
   - 鍵盤擴充記憶體上限約 50–70 MB，是社群實測值，Apple 沒公布。另一份調查記錄一個商業注音鍵盤以 77 MB 為上限設計（`docs/research/vcore-competitor-survey-2026-11-26.md`，只取數字）。
   - 主 App 不能在背景「開始」錄音；`UIBackgroundModes` 的 `audio` 只能延續前景開始的錄音。
   - iOS 26.4 起不能自動返回宿主 App。
   - 鍵盤以 responder chain 開啟主 App，iOS 26 起需要完整取用。DTS 表示 App Review 允許鍵盤開自己的主 App。
   - App Review 4.4.1：沒有完整取用時鍵盤必須能用。
3. **Spec 009 草稿做到哪裡（讀程式碼，`origin/feat/009-ios-keyboard` `ef5a933`，2026-10-26；E 線回報 2026-11-23）**。
   - 檔案：`iOS/project.yml`（XcodeGen，主 App `com.unknowntpo.taipo.ios`、鍵盤 `com.unknowntpo.taipo.ios.keyboard`，iOS 17）、`iOS/App/TaipoApp.swift`（啟用說明與試打欄）、`iOS/Keyboard/KeyboardViewController.swift`、`iOS/Keyboard/KeyboardView.swift`（SwiftUI，大千四列 41 鍵，每鍵印注音與按鍵，候選列）、`Sources/TaipoIME/KeyboardBridge.swift`（`TextTarget` 介面，把 `CompositionSession` 的結果轉成 `UITextDocumentProxy` 呼叫）、`Tests/TaipoIMETests/TextTargetBridgeTests.swift`（K1–K6）。
   - `RequestsOpenAccess = false`。使用者字典寫在鍵盤擴充自己的容器。
   - E 線實測（2026-11-23）：模擬器與真機 build 成功；K1–K6 6/6 通過；Personal Team 直裝 iPhone Air；鍵盤擴充 `.appex` 4.4 MB，內含 `zh.tsv`、`en.tsv`。Owner 手測一次 Debug build：「反應很慢，但可以」。沒有 Release build 的真機數字，沒有記憶體數字。
   - 詞庫 `zh.tsv` 2,327,160 B、`en.tsv` 1,281,586 B（`wc -c`，HEAD `b873cec`）。Spec 001 M2：macOS 載入詞庫後 resident 增量 28.8–30.3 MB。這是 macOS 數字，不是 iOS 鍵盤擴充的數字。
   - 009 的鍵位 `KeyboardLayout.rows` 就是 QWERTY 位置加數字列，和 L1 的鍵集相同。差別在標籤主次、候選列分中英、按鍵預覽、F/J 標記、觸覺回饋。
4. **E 線 I3 骨架（讀程式碼，bundle 內 commit `3810fb7`，起點 `ef5a933`，2026-11-23；只在 scratchpad 的 `e-line-backup/`）**。
   - `iOS/Shared/VoiceIPC.swift`：App Group `group.com.unknowntpo.taipo.ios`；URL scheme `taipo://voice/start`、`taipo://voice/stop`；`command.json`、`state.json`、`result.json`；`DarwinNotifier`；`VoiceRecognizer` 介面與固定回傳合成文字的 `StubVoiceRecognizer`。
   - `iOS/App/VoiceSessionController.swift`：前景啟動 `AVAudioSession` 與 `AVAudioEngine`，背景延續；在背景收到開始時回 `cannot_start_in_background`；處理中斷通知；讀 `phys_footprint`。
   - 鍵盤：responder chain 呼叫 `openURL:options:completionHandler:`；以 `hasFullAccess` 隔開，沒開時打字不受影響；`viewWillAppear` 讀取未消費結果並插入。
   - `iOS/Tests/VoiceIPCTests.swift`：檔案往返、單次消費、Darwin 通知。
   - 實測只有編譯：模擬器與真機 SDK build 成功、測試 build 成功。沒有跑過端到端：`RequestsOpenAccess` 仍是 false，也沒有 entitlements。
   - 讀程式碼看到的缺口：`consumePendingResult` 只把 `consumed` 設成 true，辨識文字仍留在 `result.json`；結果沒有綁定輸入框，鍵盤下次出現時插到當時的輸入框。
   - E 線回報（推論，未驗證）：免費 Personal Team 的真機 build 不能用 App Group；模擬器可以。
5. **HEAD 的程式碼可能無法直接給 iOS 用（讀程式碼，HEAD `b873cec`；沒有 build，推論）**。
   - `Key` 新增 `.left`、`.right`（Spec 002 I30）。009 的 `KeyboardBridge.passThrough` 的 `switch` 沒有這兩個 case。
   - `Decision.swift`（2 處）、`Inspector.swift`、`Voice.swift`、`VoiceExperimentalSettings.swift` 直接呼叫 `DistributedNotificationCenter`，沒有 `#if os(macOS)`。009 只在自己的 branch 隔開了其中兩處，沒有 merge。`UserDictionaryStore.swift` 已隔開。
   - `TaipoIME` 現在依賴 `TaipoVoiceHelperProtocol`，其中用 `posix_spawn`；`Voice.swift` import `Accelerate`。
   - macOS 的 `TaipoSherpa` 以 `dlopen` 載入 dylib。I1 用的是 static xcframework，所以 iOS 的辨識器接法不同。
   - `OpenCCConverter`（`TaipoVoice`，純 Swift，詞典 1.0 MB）與 `FillerFilter`（`TaipoIME/Voice.swift`）是現成的後處理。
   - 009 branch 落後 HEAD 257 個 commit。
6. **沒有 decision model 的代價（實測，引用 Spec 001 修訂紀錄）**。`taipo-bench decision`：zh-typo 只用引擎 66.8%，加 decision model（λ=1.00）86.3%。iOS 鍵盤擴充放不下 Qwen，所以 iOS 打字只有引擎的水準。這是延後打字工作的依據之一，不影響語音 MVP。
7. **L1 原型（Owner 實機回饋 2026-11-26；scratchpad 的 `ios-mixkbd/README.md`）**。SwiftUI App，不是鍵盤擴充，解碼是假的小字典。記錄的內容見「延後的打字工作」。

## Example

數字是 Evidence 1、3 的實測值。句子是示意，不是使用者語料，也不是辨識結果。

### 情境 A：語音來回（完整取用已開）

| 步驟 | 使用者 | 鍵盤擴充 | 主 App | 備忘錄裡的字 |
| --- | --- | --- | --- | --- |
| 1 | 在備忘錄游標停在「今天」後面，按語音鍵 | 寫 `command.json`（start、段落 ID、時間），開啟 `taipo://voice/start?session=<ID>` | 前景開啟，開始錄音，`state.json` = recording | 今天 |
| 2 | 說「明天的 meeting 改到三點」 | — | 錄音中 | 今天 |
| 3 | 按主 App 的停止 | — | 辨識（I1：5 秒段 p95 100–104 ms，不含錄音）→ `s2twp` → `FillerFilter` → 寫 `result.json`，送 `resultReady` → 開啟 `mobilenotes://`（Behavior 11） | 今天 |
| 4 | 回到備忘錄（自動返回；失敗時手動返回） | 鍵盤再出現。段落 ID 相符，未超過 120 秒：插入結果，刪除 `result.json` | — | 今天明天的 meeting 改到三點 |

### 情境 B：不插入的情況

| 狀況 | 鍵盤的處理 | 原因 |
| --- | --- | --- |
| 沒開完整取用，按語音鍵 | 候選列顯示「語音需要完整取用」與設定步驟；不開主 App | Evidence 2 |
| 返回到另一個輸入框或另一個 App | 照常插入到目前的輸入框 | OD8 的代價：只比對段落 ID |
| 結果的段落 ID 不是鍵盤最近開始的段落（例如鍵盤程序被系統重啟） | 不自動插入；候選列顯示「插入語音結果」，點了才插入 | Behavior 6 |
| 返回時已超過 120 秒、未超過 10 分鐘 | 不自動插入；候選列顯示「插入語音結果」 | 過期（OD9、OD8） |
| 返回時已超過 10 分鐘 | 刪除結果，不顯示按鈕 | OD15 |
| 開啟目標 App 失敗，或使用者選「不自動返回」 | 主 App 顯示「請點左上角返回」 | Behavior 11 |
| 同一個結果同時被通知與 `viewWillAppear` 讀到 | 只插入一次 | Behavior 6 |
| 主 App 在錄音中被系統終止 | 鍵盤看到 `state.json` 超過 5 秒沒更新，顯示「語音中斷」，回到閒置 | Behavior 8 |

## Force Analysis

Context：Mac 版的 Spec 012、030（語音）與 001、003（打字）；iOS 鍵盤擴充的限制；收費 App Store 的路線（計畫開頭，Owner 2026-11-23）。

F1–F12 是和 Owner 一起起草的 iOS 鍵盤 Forces（經主 session 轉述）。標「Owner」的是 Owner 確認過意思的；排序還沒定（OP1）。本 spec 不依賴排序。F13 以後是本 spec 為語音來回補充的，附證據或標假設。

| ID | Force | 來源 | 類型 | 本 MVP 怎麼處理 |
| --- | --- | --- | --- | --- |
| F1 | 手機鍵盤上要能中英混打。 | Owner | 品質 | 語音處理混打（OD0）；鍵盤混打延後 |
| F2 | 多數人習慣標準鍵盤。 | Owner | 品質 | 延後（L1 工作） |
| F3 | 手機沒有觸覺定位（沒有 F/J 凸點）。 | Owner | 硬限制 | 延後 |
| F4 | 鍵小，容易按錯。 | 起草 | 硬限制 | 延後；Spec 001 B4 模糊修正照舊 |
| F5 | 切換鍵盤或模式有成本。 | 起草 | 品質 | 語音鍵在 Taipo 鍵盤內，不必切到別的鍵盤 |
| F6 | 中英猜錯要花一次修正；不確定時不轉換。 | 起草 | 硬限制 | 語音結果照辨識輸出；不做猜測改寫 |
| F7 | 鍵盤擴充的限制：打字不能需要完整取用；記憶體約 50–77 MB；沒有麥克風；放不下 Qwen。 | 起草；Evidence 2、6 | 硬限制 | 錄音與辨識在主 App；打字不依賴完整取用 |
| F8 | 學到的資料只留在手機上。 | Owner | 硬限制 | MVP 不學習（OD6）；辨識文字不寫 log |
| F9 | 語音不是隨時都能用（會議、公共場所）。 | 起草 | 硬限制 | 保留可用的打字（Spec 009 鍵盤） |
| F10 | 單手使用。 | 起草 | 品質 | 語音鍵位置；延後的版面工作 |
| F11 | 使用者不同：QWERTY 上的大千主要是桌機使用者熟悉。 | 起草 | 品質 | 延後 |
| F12 | 要有護城河：內建 iOS 鍵盤做不到的事。 | Owner | 品質 | 本機中英夾雜語音（假設：內建聽寫一次只用一種語言；未查證，OD13） |
| F13 | 補充：iOS 26.4 起不能自動回到宿主 App；每次語音至少多一次 App 切換。 | Evidence 2 | 硬限制 | 主 App 開啟使用者選的目標 App（Behavior 11）；失敗時手動返回 |
| F14 | 補充：結果只插一次，不能插到使用者已忘記的地方。`documentIdentifier` 返回後會變（Stage 0 E6，3/3），所以不能用它判斷輸入框。 | Evidence 4 的缺口；Stage 0 報告第 4 節 | 硬限制 | Behavior 6：段落 ID 加 120 秒 |
| F15 | 補充：主 App 峰值約 363 MB；4 GB 的 A14 手機還沒測，背景時更容易被終止。 | Evidence 1、2 | 硬限制 | Stage 0 E3、E4 |
| F16 | 補充：模型約 230–237 MB，授權（FunASR `MODEL_LICENSE`）用於收費產品不確定。 | 計畫第 1、4 節；`vcore-codeswitch-model-candidates-2026-11-24.md` | 硬限制 | OD10、OD11 |
| F17 | 補充：App Group 的真機 build 需要付費 Apple Developer Program（2026-11-26 已確認 Owner 的付費會員生效：Apple 確認信，且新的 team profile 有效期 1 年）。 | Evidence 4（E 線推論） | 硬限制 | Stage 0 排序；OP3 |
| F18 | 補充：CI 沒有手機、沒有麥克風、沒有模型；IPC 與狀態機要能用假物件在 macOS 測。 | `docs/process/workflow.md` | 品質 | Behavior 10 |

衝突：
- F7 對 F1：鍵盤擴充放不下 decision model，手機打字的混打品質只有引擎水準（Evidence 6）。處理：OD0，混打先交給語音。
- F13 對 F5：每句語音要跳一次主 App 再回來。處理：S1 停止後自動返回到目標 App（Behavior 11）；Solution Space 的 S2（一次跳轉後保持錄音段落），條件是 I2 通過。
- F15 對 S2：保持錄音段落時主 App 在背景，記憶體壓力下可能被終止。處理：Stage 0 E3、E4 先量；不通過就只做 S1。
- F7 對 F8：沒有完整取用時，鍵盤擴充只能寫自己的容器（假設，E5 查證），主 App 讀不到，無法提供 Spec 008 開關與 Spec 010 清除。處理：MVP 不學習（OD6）。

### Solution Space

| 方案 | 說明 | 滿足 | 取捨／變差 | 判定 |
| --- | --- | --- | --- | --- |
| S0 空設計 | 不做 iPhone 版，或只上架 Spec 009 打字鍵盤。 | F7、F8 | F1（混打）沒解決；OD0 已選語音 | 否決 |
| S1 每句跳轉 | 每次按語音鍵都開主 App。在主 App 前景錄音、按停止、辨識，主 App 開啟目標 App；失敗時使用者手動返回。 | F1、F7、F14；不需要背景錄音 | F13：每句兩次 App 切換 | **Stage 1 必做的底線** |
| S2 錄音段落 | 第一次跳轉時主 App 開始一段錄音段落，返回後在背景保持麥克風。之後鍵盤的語音鍵只用 Darwin notification 開始與停止，不再跳轉。業界做法（Evidence 2 第 4 項，文件）。 | F1、F5、F13 | 需要 I2 通過；麥克風指示燈常亮；耗電；背景記憶體壓力（F15） | **目標流程**（OD3，Owner 2026-11-26）；E3 通過才進 MVP |
| S3 鍵盤內辨識 | 在鍵盤擴充內錄音與辨識。 | F5 | 不能用麥克風，記憶體差 5 倍以上（Evidence 1、2） | 否決 |
| S4 Apple `SpeechTranscriber` | 用系統辨識代替 SenseVoice。 | F16（沒有模型檔與授權問題） | zh-TW 支援與繁體輸出未查證；中英夾雜未知（I4） | 只當 I4 對照，不在 MVP |
| S5 雲端辨識 | 上傳音訊。 | — | F8、Intent「不上傳」 | 否決 |

打字底線的子方案（App Review 4.4.1）：

| 子方案 | 做法 | 代價 |
| --- | --- | --- |
| T1（建議）沿用 Spec 009 鍵盤 | 把 009 的 `iOS/`、`KeyboardBridge`、K1–K6 測試移到新 branch，接上 HEAD 的 `CompositionSession` | 要補 Evidence 5 的編譯問題；記憶體要 Stage 0 E1 量 |
| T2 沒有詞庫的注音鍵盤 | 只送出字母與符號，或只做最簡單的注音查表 | 打字幾乎不能用；只是為了過審，違反 F9 |

Pattern：「主程序代辦」。受限的元件（鍵盤擴充）只發出指令與讀結果，重的工作交給權限較多的程序（主 App）。Mac 版 Spec 033 的子程序是同一個想法。結果交接用「一次性信箱」：結果帶段落 ID 與目的地，讀到後就刪。

## Simplification Review

1. **質疑需求**
   - 語音鍵、主 App 錄音：OD0。
   - 打字底線：App Review 4.4.1、F9。
   - 段落 ID：F14，Evidence 4 的缺口。輸入框識別已刪除（OD8）。
   - `state.json` 的心跳：主 App 被終止時鍵盤要知道（F15）。
2. **刪除**
   - L1 版面、觸控空間模型、預測放大、V 樣式選擇、觸覺回饋、按鍵預覽（延後，OD0）。
   - 鍵盤學習與使用者字典寫入（OD6）。
   - Spec 035 學到的修正、Spec 031 即時預覽、Qwen 語音引擎、decision model（Non-goals）。
   - 模型下載機制：TestFlight 階段先把模型放進 App（OD10）。
   - iPad 版面、橫向（Non-goals）。
3. **簡化**
   - IPC 只有三個檔案（指令、狀態、結果），一次最多一個段落。
   - 結果檔讀到就刪；不保留歷史。
   - 辨識後處理只用現有的 `s2twp` 與 `FillerFilter`，不新增規則。
   - S1 先做；S2 是 S1 加「不跳轉的開始與停止」，共用同一套檔案。
4. **縮短驗證週期**：IPC 存取、段落狀態機、結果比對、後處理都放在可在 macOS 跑的 target，以假容器、假時鐘、假辨識器測。只有 Stage 0 量測與 Stage 1 端到端需要手機。
5. **自動化**：主 App 內建一個 debug 區塊，顯示最近的狀態代碼與 `phys_footprint`（不含文字）。不新增 `taipo-bench` 子命令；手機量測以 probe build 做。

## Behavior

1. **專案與程式碼來源**（F18；OD1、OD2）：
   - 從 HEAD 開新 branch。把 009 的 `iOS/`、`KeyboardBridge.swift`、`TextTargetBridgeTests.swift` 移過來再改；`VoiceIPC`、`VoiceSessionController` 與其測試重寫（E 線備份已刪除）。不 merge 009 branch。
   - 鍵盤擴充只依賴可在 iOS 編譯的程式碼。macOS 專用的呼叫以 `#if os(macOS)` 隔開，或移出鍵盤用的 target（OD2）。
   - IPC 型別、段落狀態機、結果比對、自動返回的決定放在一個不 import UIKit 的 target（`TaipoVoiceIPC`），`swift test` 可在 macOS 跑。這個 target 不依賴 `TaipoVoice`（whisper、`dlopen`），因為鍵盤擴充要連結它。後處理（`s2twp`、`FillerFilter.clean`）以注入的函式傳入。
   - 模型、xcframework、公開語料不 commit。`scripts/ios/prepare-assets.sh` 下載並以固定的 sha256 檢查；`.gitignore` 排除這些檔案與產生的 `*.xcodeproj`。
2. **打字底線**（F7、F9；App Review 4.4.1）：
   - 鍵盤擴充沿用 009 的大千四列與候選列，經 `KeyboardBridge` 使用 `CompositionSession`。
   - 沒有完整取用時，打字的每個行為與有完整取用時相同。
   - 詞庫載入失敗時，鍵盤照 009 K7 當一般鍵盤打字。
   - 鍵盤高度 330 pt，以高度約束（priority 999）固定。依據：內容需要 326 pt（候選列 44 + 5 排 × 46 + 4 個間距 × 9 + 上下邊距 2 × 8）。300 pt 時候選列被切到畫面外（Stage 0 報告第 4 節第 1 項）。
3. **語音鍵：沒有完整取用**（Evidence 2）：
   - 按語音鍵時，候選列顯示「語音需要完整取用」與開啟步驟。不開主 App，不讀寫 App Group。
4. **語音鍵：開始**（S1）：
   - 「進行中的段落」：`state.json` 是 `recording` 或 `recognizing`，而且心跳未超過 5 秒（同 Behavior 8 的規則）。有段落進行中時，語音鍵不開始新段落，不跳轉（OD17，Owner 決定）：
     - `recording`：語音鍵顯示成「停」，候選列顯示「錄音中，按「停」結束」。按下時寫 `command.json`（`action: stop`、該段落 ID），送 `commandReady`，並把該段落記為「最近開始的段落」。這和 S2 的停止是同一個互動。
     - `recognizing`：語音鍵不動作，候選列顯示「辨識中…」。S2 段落存在時也一樣（2026-11-26 verifier 發現：S2 會開第二段並蓋掉第一段的結果）。
     - 語音鍵的文字跟著真實的錄音狀態：`recording` 而且心跳未超過 5 秒時是「停」，即使候選列正在顯示「插入語音結果」；按鈕照樣保留（Owner 決定 I，2026-11-26）。
     - S2 段落中按「停」也把該段落記為最近開始的段落。
     - 為什麼：使用者在 S1 沒按停止就自己回到原 App 時，主 App 在背景仍在錄音。鍵盤顯示真實狀態，使用者就不會開第二個段落（2026-11-26 verifier 發現）。
   - 有完整取用、App Group 可用、沒有進行中的段落時，鍵盤建立段落 ID，寫 `command.json`：`action: start`、段落 ID、時間。鍵盤記住這個段落 ID 是「最近開始的段落」。
   - 語音功能不用 `textDocumentProxy.documentIdentifier` 判斷輸入框（OD8）。任何程式都不直接讀這個屬性：鍵盤隱藏時它是 nil，而它的型別不是 optional；Stage 0 在這裡閃退（報告第 4 節第 2 項）。
     - 唯一的例外是 Spec 065：草稿不能跟著焦點寫進另一個欄位，而兩個空白欄只有識別碼分得出來。`KeyboardViewController.swift` 的 `hostDocument` 用 selector 讀取，先確認方法存在，nil 就當成沒有識別碼，所以不會閃退。
   - 組字區不空時，先送出組字區（同 Spec 012 的 `commitComposition` 再送字）。
   - 以 responder chain 開啟 `taipo://voice/start?session=<段落 ID>`。順序：先找 `UIApplication`，以 `NSDictionary` 當 options；找不到時用 `UIScene`，options 傳 nil；兩個都找不到時，候選列顯示「無法開啟 Taipo」，不寫指令（Stage 0 報告第 4 節第 3 項）。
   - 不用任何私有 API，例如 `_hostBundleID`、`_UIRemoteKeyboards`、`_systemNavigationAction`、`_UIKeyboardArbiterClient`、`LSApplicationWorkspace`（OD8、OD16）。
5. **主 App：錄音與辨識**（Evidence 1）：
   - 主 App 在前景收到開始：要求麥克風權限（詢問期間收到的其他開始 URL 忽略），以 `.playAndRecord` 開始錄音，`state.json` 寫 `recording`、段落 ID、心跳時間（每 1 秒更新）。
   - 使用者按停止（S1），或收到鍵盤的停止指令（S2）：停止錄音，`state.json` 寫 `recognizing`。
   - 以 SenseVoice int8、CPU、4 threads 辨識（Evidence 1；不用 CoreML EP）。
   - 後處理：OpenCC `s2twp`，再 `FillerFilter.clean`。和 Mac 版相同設定（Spec 030）。
   - 寫 `result.json`：段落 ID、文字、時間。送 `resultReady`。`state.json` 寫 `ready`。
   - S1：主 App 自己的停止（按鈕或時間上限）且主 App 在前景時，寫好 `result.json` 後自動返回（Behavior 11）。鍵盤的停止指令、中斷、主 App 在背景時都不自動返回。
   - S1 單次錄音最長 10 分鐘（Owner 決定 H，2026-11-26）：錄音開始後滿 600 秒，自動停止並辨識，等同按停止。
   - 每次辨識都在背景任務（`beginBackgroundTask`）裡完成（Owner 決定 G，2026-11-26）：停止錄音前開始背景任務；辨識完成、寫好結果或狀態後，S1 才釋放錄音器、關閉 audio session，最後結束背景任務。原因：背景停止（OD17）時，iOS 可能在寫出結果前暫停主 App（2026-11-26 verifier 發現）。真機效果是 TestFlight 驗證（IV57）。
   - 辨識中每 1 秒更新 `recognizing` 的心跳；有錄音進行中時以錄音的狀態為準。辨識完成時若已有新的錄音，不覆寫 `state.json`，也不釋放錄音器（新的錄音正在用它；2026-11-27 verifier 發現）。
   - 錄音只在記憶體，辨識後丟棄，不寫檔。
   - S1 停止或中斷後，辨識完成時，主 App 釋放錄音器：停止音訊引擎，關閉 audio session，讓麥克風指示燈熄滅。S2 段落中的停止不釋放；段落結束時才釋放（Behavior 7）。（2026-11-26 verifier 發現：S1 停止後引擎沒停。）
   - 主 App 在背景收到鍵盤的停止指令（OD17）：停止錄音，釋放錄音器，辨識，寫結果，送 `resultReady`。不自動返回：鍵盤已經在原 App。主 App 已被系統終止時收不到指令；心跳過期後照 Behavior 8 處理。
   - 主 App 拿不到 App Group 容器時：記錄 `container_unavailable`（寫不進 `state.json`，只在 debug 區塊顯示），不錄音，不自動返回。
   - 照 OD7 卸載模型，並呼叫 `malloc_zone_pressure_relief`（Evidence 1）：主 App 進背景而且沒有段落時立即卸載；主 App 在背景完成辨識而且沒有段落時（例如 OD17 的停止），辨識完成後卸載；S2 段落結束時卸載，段落結束時還在辨識就等辨識完成後卸載。
6. **鍵盤：插入結果**（F14）：
   - 鍵盤在 `viewWillAppear` 與收到 `resultReady` 時檢查 `result.json`。鍵盤隱藏時收到 `resultReady`：忽略，不讀檔（Stage 0 報告第 4 節第 2 項）；下一次 `viewWillAppear` 再檢查。
   - 自動插入（OD8）：段落 ID 等於這個鍵盤最近一次開始的段落，而且結果建立後未超過 120 秒（OD9）。插入文字到目前的輸入框，然後刪除 `result.json`。不比對輸入框。
   - 同一個結果最多插入一次（以段落 ID 記住「已插入」）。先刪除再插入的順序由實作決定。
   - 「最近一次開始的段落」與「已插入」存在鍵盤程序的記憶體，不存在 view controller。使用者從主 App 返回時，iOS 在同一個程序裡重建鍵盤的 view controller（Stage 0 報告第 3 節 E1），新的 view controller 仍要自動插入。2026-11-26 模擬器 UI 測試發現存在 view controller 時不會插入。不寫入檔案。
   - 不自動插入的情況只有兩種：段落 ID 不符，或超過 120 秒。這時候選列顯示「插入語音結果」。點了才插入到目前的輸入框，然後刪除 `result.json`。
   - 沒有被插入的結果在三種情況刪除（OD15，Owner 決定）：
     - 使用者點「插入語音結果」：插入後刪除。
     - 使用者按語音鍵開始新段落：寫新指令前刪除。
     - 鍵盤出現時，結果建立已超過 10 分鐘：直接刪除，不顯示按鈕。
     - 鍵盤顯示「插入語音結果」時，使用者點按鈕或每 1 秒的狀態更新發現結果建立已超過 10 分鐘：刪除，不插入，收起按鈕（OD18，Owner 決定）。
   - OD17 的停止之後，結果照 OD8 自動插入：停止的段落已記為最近開始的段落。
   - 一次只保留一個待插入的結果（Owner 決定 L，2026-11-27）。按「停」等同開始新段落（OD15）：寫停止指令前刪除舊的 `result.json`，不再顯示按鈕，候選列是錄音中（S1 與 S2 都一樣；2026-11-27 verifier 發現鍵盤重新出現時舊按鈕會回來）。新的結果照 OD8 自動插入。辨識失敗或結果為空時，舊的結果也不會回來。這裡的舊結果指按「停」時已存在的結果；按「停」之後才完成的另一個段落的結果照一般規則處理（`recognizing` 心跳新鮮時語音鍵被擋住，所以很少發生；2026-11-27 verifier 發現，列為未解決問題）。
7. **S2 錄音段落**（OD3：目標流程，S2 開關預設關閉；真機通過 E3 才打開）：
   - S2 開關關閉時：主 App 不開段落，鍵盤不讀 `s2.json`，一律走 S1。即使容器裡有殘留的段落檔也一樣。
   - 段落存在時主 App 又收到開始 URL：只開始一段錄音，不重設段落的開始時間（10 分鐘上限照舊計算），照常自動返回。
   - S2 開關打開時：主 App 第一次收到開始，就開一個錄音段落，寫 `s2.json`（段落 ID、心跳時間），然後自動返回（Behavior 11）。主 App 在背景保持麥克風，最長 10 分鐘，閒置 2 分鐘結束（OD3）。
   - 段落存在時（`s2.json` 心跳未超過 5 秒），鍵盤的語音鍵寫 `command.json`（start／stop），只送 Darwin notification，不開主 App。
   - 主 App 在背景收到開始而段落已結束時，`state.json` 寫 `cannot_start_in_background`。鍵盤不自動重試；使用者下一次按語音鍵時，段落檔已刪除，鍵盤走 S1 的跳轉（Owner 2026-11-26）。
   - S2 段落進行中關掉 S2 開關：立刻結束段落，等同「結束錄音段落」（OD19，Owner 決定）。
   - 段落結束時（時間到、閒置、中斷、被停止），主 App 刪除 `s2.json`，釋放錄音器，`state.json` 寫 `idle`。段落結束時還在辨識：結果照常寫入，辨識完成後 `state.json` 最後仍是 `idle`。
   - 段落存在時，主 App 每 1 秒更新 `s2.json` 的心跳。下一個 App 叫出鍵盤時，不顯示殘留的錄音畫面（Stage 0 報告第 4 節第 5 項）。
8. **失敗狀態**：
   - `state.json` 的錯誤代碼只有：`mic_denied`、`cannot_start_in_background`、`model_unavailable`、`interrupted`、`empty`、`too_short`、`container_unavailable`。
   - 錄音被中斷（來電等）：停止錄音。錄到的音訊 ≥ 0.5 秒時照常辨識；< 0.5 秒時寫 `too_short`，不寫結果（OD12）。中斷後不自動返回。
   - 後處理後是空字串：寫 `empty`，不寫結果。
   - 鍵盤看到 `recording` 或 `recognizing`，但心跳超過 5 秒沒更新：顯示「語音中斷」，把狀態當成閒置，新的語音鍵可以開始新段落。
   - 任何錯誤都不影響打字。
9. **隱私與紀錄**（F8）：
   - `state.json`、`command.json` 不含任何辨識文字。
   - 任何 log（`os_log`、`print`、debug 區塊）只有狀態代碼、段落 ID、數字。不記錄辨識文字。
   - 本 spec 不新增網路存取。
   - 不用私有 API（OD8）。
10. **可測性**（F18）：
   - 錄音器、辨識器、App Group 容器、時鐘、開啟 URL、Darwin notification 都經介面注入。macOS 上的測試用假物件。
   - 端到端只在模擬器跑 XCUITest。Owner 不在手機上測。真機項目標成 TestFlight 驗證。
   - 模擬器不開麥克風。測試用的錄音器讀 Tier 1 公開語料（Common Voice zh-TW、ASCEND）的音檔。它和語料只在測試用的 App target（`TaipoUITestApp`，以編譯條件 `TAIPO_UITEST` 選用）。正式的 `Taipo` target 不編譯它，也不含任何 `.wav`。
   - 模擬器沒有備忘錄。`TaipoUITestApp` 的目標 App 清單多一個測試用 host App（`TaipoTestHost`，URL scheme `taipotesthost://`）。`TaipoUITestApp` 在編譯時把目標固定為它（`TestHostReturnTargetResolver`；Owner 2026-11-26 同意）。`ChosenReturnTargetResolver` 與目標 App 選單只有 macOS 單元測試（IV34），沒有端到端測試。正式 build 沒有測試用 host。
   - XCUITest 不比對插入的文字內容，只比對「插入 1 次、長度大於 0」，避免辨識文字出現在測試輸出。XCUITest 不加任何截圖或附件；scheme 關閉自動截圖與螢幕錄影；每次跑完以 `scripts/ios/check-xcresult-attachments.sh` 確認 xcresult 沒有附件（Owner 決定 J，2026-11-26）。
11. **自動返回**（F13；OD8）：
   - 「要回哪個 App」由 `ReturnTargetResolver` 介面決定，狀態機只呼叫這個介面（OD16）。第一個實作是 `ChosenReturnTargetResolver`：主 App 內的「目標 App」設定，選項是備忘錄（`mobilenotes://`，預設）、LINE（`line://`）、不自動返回。設定存在 App Group 的 `UserDefaults`，因為鍵盤也要讀 S2 開關（Owner 2026-11-26 同意）。之後若改成自動偵測原 App，只換實作。
   - S1：寫好 `result.json` 後，主 App 以 `UIApplication.open` 開啟目標 App 的 URL 1 次。S2：段落開始、`state.json` 寫好 `recording` 後開啟 1 次。
   - 開啟失敗（`open` 回 false），或選了「不自動返回」：主 App 顯示「請點左上角返回」。不重試，不改開別的 App。結果照常留給鍵盤。
   - 自動返回不影響結果比對：鍵盤照 Behavior 6 判斷。

## Stages

前一階段未通過就停止並回報 Owner。

### Stage 0：量測（spec 接受後、寫正式程式前）

順序依「Personal Team 能不能做」排列。E1、E3、E4 不需要 App Group，先做；E2 需要 App Group（F17）。所有量測只用 Release build，只用 Tier 1 公開語料，不寫辨識文字到 log 或 repo。量測程式放 scratchpad，不 commit。

- **E1 鍵盤擴充的記憶體與延遲**：009 鍵盤移到 HEAD 後的 probe build，iPhone Air。量：冷啟動到可打字的時間；載入詞庫後的 `phys_footprint` 峰值與閒置值（`task_info(TASK_VM_INFO)`，與 `os_proc_available_memory()` 交叉確認）；每鍵延遲 p50／p95（打 Spec 003 Example 的 26 鍵混合句 10 輪）。另記錄 `os_proc_available_memory()` 推得的鍵盤擴充上限。
- **E3 背景錄音與辨識（I2）**：前景開始錄音後手動切到備忘錄，背景持續 10 分鐘，每 30 秒辨識一段公開語音。量：是否被終止、背景 `phys_footprint`、10 分鐘耗電與溫度、麥克風指示燈。另量：前景 App（備忘錄、Safari）是否因 Taipo 被回收。
- **E4 A14 4 GB 機型**：在 A14 機型重跑 I1（CPU 4 threads、2 threads）與 E3。機型由 Owner 提供（OP2）。
- **E2 語音來回（I3）**：先在模擬器（E 線推論模擬器可用 App Group），付費 Program 核准後在真機。用 `StubVoiceRecognizer` 加上真的 SenseVoice 各一組。量：20 次來回的成功次數；按語音鍵到文字插入的時間（含手動返回，分段記錄）；手動返回的步驟數；iOS 27.3 上 responder chain 開啟主 App 是否有效。
- **E5 沒有完整取用時的行為**：確認 (a) 打字正常；(b) 鍵盤擴充自己的容器能寫；主 App 讀不到（假設）；(c) `UIImpactFeedbackGenerator` 是否有效（給延後的打字工作）。
- **E6 輸入框識別**：在備忘錄、訊息、Safari 網址列與網頁 textarea、LINE（Owner 可增減），檢查 `documentIdentifier` 在「切到主 App 再返回」後是否不變，在不同輸入框是否不同。結果決定 OD8。

通過條件（全部是暫定值，Owner 定案前不能當成承諾，OD5）：E1 峰值 ≤ 鍵盤擴充上限的 70%（上限以 E1 讀數為準；沒有讀數時以 50 MB 計），每鍵 p95 ≤ 16 ms；E2 20 次 ≥ 19 次成功；E3 10 分鐘內不被終止（只決定 S2，不擋 S1）；E4 A14 前景 I1 峰值不被終止。

### Stage 1：語音來回 MVP（S1，E3 通過時加 S2）

- Behavior 1–11。case file 與測試建立後，追蹤檢查改為強制。
- 驗證只在 macOS（`swift test`）與模擬器（XCUITest）。不安裝到手機。真機項目（記憶體、jetsam、耗電、真實麥克風、E2、E3、E4）是 TestFlight 驗證，在 Stage 2 做。
- S1 必須能用。S2 實作完成，但 S2 開關預設關閉。

### Stage 2：TestFlight

- 先做內部測試（只限 Owner 與 Apple 帳號內成員）。外部測試與上架前要先解決 OD10、OD11（核心決定）。
- 補 App Icon、方向設定、隱私清單（Evidence 3 的 E 線待辦）。App Review Notes 說明完整取用只用於本機 App Group 與開啟主 App。

### 之後：打字改進

另開 spec。見「延後的打字工作」。

## Acceptance

測試計畫的 case file 在 Stage 1 建立。具名測試的名稱含 `IVn:`，在 `Tests/TaipoIMETests/IOSVoiceTests.swift`。標 `[measure]`、`[manual]` 且寫「TestFlight 驗證」的項目在 Stage 2 以 TestFlight build 驗證。

### Behavior
- IV1：具名測試：打字底線。在 HEAD 上以假 `TextTarget` 跑 009 K1–K5 的情境（`ji3` → 我、點第 2 個候選、`hrllo␣`、中英混打句、停頓後 `deepen`），結果與 009 相同。`.left`、`.right` 在組字區為空時交給輸入框（新 case），組字中照 Spec 002 Behavior 14。
- IV2：具名測試：沒有完整取用（注入 `hasFullAccess = false`）按語音鍵：候選列狀態為「需要完整取用」；開啟 URL 0 次；App Group 讀寫 0 次。正向對照：有完整取用時開啟 URL 1 次。
- IV3：具名測試：開始。只有 `taipo://voice/start` 是開始 URL；其他路徑不是。有完整取用時按語音鍵：`command.json` 有 start 與新的段落 ID，沒有輸入框識別；開啟的 URL 含同一個段落 ID；鍵盤記住它是最近開始的段落。組字區有「ㄋㄧˇ」時，先送出組字區再寫指令。
- IV4：具名測試（假錄音器）：主 App 在前景收到開始 URL：錄音器開始 1 次；`state.json` 是 `recording`，段落 ID 相同；心跳每 1 秒更新（注入時鐘）。
- IV5：具名測試（假辨識器回傳簡體示意字串）：停止後 `result.json` 的文字是 `s2twp` 再 `FillerFilter.clean` 的結果（測試接真的 `OpenCCConverter` 與 `FillerFilter.clean`），段落 ID 等於指令，建立時間等於注入時鐘；`resultReady` 送出 1 次；`state.json` 是 `ready`。辨識設定是 SenseVoice int8、CPU、4 threads。
- IV6：具名測試：鍵盤自動插入。段落 ID 等於最近開始的段落、建立後 119.9 秒：插入 1 次，`result.json` 被刪除，不顯示「插入語音結果」。不比對輸入框：同一個 case 在鍵盤再出現前換了輸入框，結果一樣。重建：同一個程序裡新建的鍵盤 controller 仍自動插入；對照組（新程序，記憶體是空的）只顯示「插入語音結果」。
- IV7：具名測試：S2（S2 開關打開）。段落存在時按語音鍵：開啟 URL 0 次，Darwin notification 1 次（開始與停止都是）；段落已結束時改為開啟 URL。主 App 對同一個指令只處理一次：重複的 Darwin notification 不會再開始錄音。段落存在但 `recording` 心跳已過期時，語音鍵寫 start，不寫 stop。
- IV8：[manual] TestFlight 驗證（Stage 2）：Owner 在 iPhone 的備忘錄完成情境 A，結果出現在游標位置。記錄 `mobilenotes://` 返回後輸入框是否重新拿到游標。Stage 1 的對應證據是模擬器 XCUITest（IV32）。
- IV32：具名測試（假開 URL）：S1 自動返回。目標 App 是備忘錄：停止後先寫 `result.json`，再開啟 `mobilenotes://` 1 次。模擬器 XCUITest 也跑同一流程：目標選 `TaipoTestHost`，按停止後回到 `TaipoTestHost`，輸入框長度大於 0，插入 1 次。
- IV33：具名測試（假開 URL，S2 開關打開）：S2 段落開始後，`state.json` 寫好 `recording` 再開啟目標 App 的 URL 1 次；`s2.json` 有同一個段落 ID。段落中停止一段：不再開啟 URL。段落存在時每 1 秒 tick 後，`s2.json` 的心跳等於注入時鐘。
- IV34：具名測試：沒有設定過目標 App 時，目標是 `mobilenotes://`。正向對照：設定成 LINE 後是 `line://`。
- IV35：具名測試：S2 開關沒有設定過時是關閉。關閉時，即使容器裡有心跳未過期的 `s2.json`，按語音鍵仍開啟 URL 1 次、Darwin notification 0 次、讀 `s2.json` 0 次；主 App 收到開始時不寫 `s2.json`。
- IV36：具名測試：鍵盤高度常數是 330 pt，內容需要的高度（44 + 5 × 46 + 4 × 9 + 2 × 8 = 326 pt）不超過它。模擬器 XCUITest：沒有完整取用時打 `j` `i` `3`，點候選「我」，欄位是「我」。
- IV37：具名測試：S2 段落結束（時間到、閒置 2 分鐘、中斷、停止，各一個 case）：`s2.json` 被刪除，`state.json` 是 `idle`；之後鍵盤出現時顯示閒置，不顯示錄音中。時間到的下側：段落開始後 599.9 秒仍存在。
- IV47：具名測試（假錄音器）：S1 停止後釋放錄音器 1 次；S1 中斷後也釋放 1 次。對照組：S2 段落中停止一段，釋放 0 次；之後段落結束，釋放 1 次。
- IV48：具名測試（注入時鐘，OD17）：`state.json` 是 `recording`、心跳 4.9 秒前：鍵盤顯示錄音中；按語音鍵寫 `stop` 指令 1 次（該段落 ID），`commandReady` 1 次，開啟 URL 0 次，該段落記為最近開始的段落。`recognizing`、心跳 4.9 秒前：寫指令 0 次，開啟 URL 0 次。對照組：心跳 5.1 秒前，語音鍵開始新段落（IV20）。主 App 錄音中收到第二個開始 URL：錄音器開始 1 次，`state.json` 的段落 ID 仍是第一個。
- IV49：具名測試（非同步假辨識器）：S2 段落中停止一段，辨識完成前段落結束：辨識完成後 `result.json` 有結果，`state.json` 最後是 `idle`。兩段辨識都未完成時段落結束：第一段完成後仍不寫 `idle`、不卸載，第二段完成後才寫。
- IV50：具名測試：主 App 拿不到 App Group 容器時收到開始：錄音器開始 0 次，開啟目標 App 0 次，最近狀態代碼是 `container_unavailable`。
- IV51：[manual] TestFlight 驗證（Stage 2）：S1 停止並返回備忘錄後，麥克風指示燈熄滅。
- IV53：具名測試（假物件，OD17）：S1 段落錄音中，主 App 在背景，鍵盤按語音鍵停止：主 App 停止 1 次，釋放錄音器 1 次，寫結果，開啟目標 App 0 次；鍵盤收到 `resultReady` 時自動插入 1 次。新程序的鍵盤（記憶是空的）按停止也一樣插入；S2 段落中新程序的鍵盤按「停」也一樣。按鍵後候選列是錄音中（S1 與 S2 都一樣，不等下一次更新；2026-11-27 verifier 發現）。別的段落 ID 的停止指令不停止目前的錄音。對照組：在主 App 按停止，開啟目標 App 1 次。
- IV54：具名測試（注入時鐘，OD18）：鍵盤顯示「插入語音結果」，結果建立後 599.9 秒點按鈕：插入 1 次；600.1 秒點：插入 0 次，`result.json` 被刪除，按鈕收起。每 1 秒的狀態更新在 599.9 秒：保留，按鈕仍在；600.1 秒：刪除，按鈕收起。
- IV55：具名測試（OD19）：S2 段落進行中關掉 S2 開關：`s2.json` 被刪除，`state.json` 是 `idle`，釋放錄音器 1 次；之後的 S1 停止自動返回。對照組：開關維持打開，段落仍在。
- IV56：具名測試（假物件，Owner 決定 G）：S1 停止（主 App 按鈕、鍵盤停止、中斷、時間上限）的順序是：開始背景任務 → 停止錄音 → 寫結果 → 釋放錄音器 → 結束背景任務。S2 段落停止：開始與結束背景任務各 1 次，釋放錄音器 0 次。中斷時錄音不足 0.5 秒：開始背景任務 → 停止錄音 → 釋放錄音器 → 結束背景任務。中斷加非同步辨識器：辨識完成前不釋放、不結束背景任務。
- IV57：[manual] TestFlight 驗證（Stage 2）：真機上 S1 錄音中回到備忘錄，按「停」：結果插入 1 次。
- IV58：具名測試（OD7）：主 App 在背景完成辨識而且沒有段落（鍵盤停止、中斷）：辨識完成後卸載模型 1 次。對照組：主 App 在前景按停止，卸載 0 次（進背景時才卸載）。背景中斷不足 0.5 秒（沒有辨識）也卸載 1 次。背景完成時已有新的錄音：卸載 0 次。背景中還有另一個辨識未完成：卸載 0 次，最後一個完成後卸載 1 次。背景的 S2 段落中完成辨識：卸載 0 次（段落結束時才卸載）。
- IV59：具名測試（注入時鐘，Owner 決定 H）：S1 錄音開始後 599.9 秒仍在錄音；600.1 秒自動停止，寫結果。注入時鐘從 1000 秒開始時邊界一樣（開始時間以錄音開始為準）。主 App 在背景到上限：不自動返回。S2 段落中的錄音不受 S1 上限限制（由 S2 上限處理）。
- IV60：具名測試（非同步假辨識器）：辨識中 tick 時，`recognizing` 的心跳等於注入時鐘；有新的錄音時 `state.json` 是 `recording`，舊辨識完成後仍是 `recording`。S2 段落結束時還在辨識、又開始新的 S1 錄音：辨識完成後不寫 `idle`、不卸載。舊辨識完成時已有新的錄音：釋放錄音器 0 次；新錄音停止後才釋放。S1 的舊辨識完成時已有 S2 段落（新錄音已停止）：釋放錄音器 0 次。
- IV61：具名測試（Owner 決定 I）：候選列顯示「插入語音結果」而且 `recording` 心跳 4.9 秒前：語音鍵顯示「停」，按鈕保留；按下送停止指令。對照組：心跳 5.1 秒前，語音鍵顯示「說」。
- IV62：具名測試：麥克風權限詢問期間又收到開始 URL：錄音器開始 1 次，段落 ID 是第一個。S2 段落中，開始 URL 等待麥克風回覆時又收到 start 指令：錄音器開始 1 次。
- IV63：具名測試（注入時鐘）：S2 段落存在時收到開始 URL：開始錄音，段落開始時間不變；第一次開始後 600 秒段落結束。這時自動返回 1 次。
- IV64：具名測試（靜態，Owner 決定 J）：`iOS/UITests/` 不呼叫 `screenshot()`、`XCTAttachment`、`add(`；`iOS/project.yml` 的 `TaipoUITests` scheme 關閉自動截圖；`scripts/ios/check-xcresult-attachments.sh` 存在。另外，Stage 1 的 XCUITest 結果以這支腳本檢查為 0 個附件（指令與結果寫在 PR）。
- IV65：具名測試（Owner 決定 L）：鍵盤顯示「插入語音結果」（別的段落的舊結果），目前段落正在錄音。按「停」：按鈕收起，候選列是錄音中。主 App 停止並寫入新結果後：`result.json` 是新段落的結果，自動插入 1 次，插入的是新結果；舊結果插入 0 次。按「停」時先刪除 `result.json`，再寫停止指令（S1 與 S2）。按「停」後鍵盤隱藏再出現（新結果寫入前）：按鈕不出現，`result.json` 不存在。按「停」後辨識失敗或結果為空：插入 0 次，按鈕不出現。S2 段落中按「停」也刪除舊結果。
- IV66：具名測試（Spec 066，2026-12-19）：沒有語音模型時，主 App 收到開始 URL 立刻寫 `model_unavailable`：詢問麥克風 0 次、錄音器開始 0 次、沒有 `s2.json`、不開啟目標 App（S1 與 S2 都一樣）。段落中模型不見了：start 指令不錄音，段落結束，`state.json` 是 `model_unavailable`。模型下載完：`state.json` 變回 `idle`，下一次照常錄音。對照組：有模型時，段落中的 start 指令直接錄音，不開啟 URL。
- IV67：具名測試（Spec 066，2026-12-19）：S2 段落結束後（按鈕、關掉開關、閒置），「請點左上角返回」的狀態一起清除；段落中取消錄音則保留。
- IV68：具名測試（Spec 066，2026-12-19）：刪除語音模型時，錄音中的聲音不辨識；辨識中的結果晚到也不寫 `result.json`，`state.json` 是 `idle`（S1 與 S2 都一樣）。之後的錄音照常辨識。沒有錄音也沒有辨識時，已完成的結果保留。
- IV52：具名測試（假辨識器）：S2 段落結束時卸載模型 1 次；段落結束時還在辨識，就在辨識完成後卸載。對照組：S2 段落中停止一段，卸載 0 次。

### Failure and retry
- IV9：具名測試（注入時鐘）：結果建立後 120.1 秒才讀到：自動插入 0 次；候選列出現「插入語音結果」；`result.json` 保留。
- IV10：具名測試：段落 ID 不是這個鍵盤最近開始的段落（包括鍵盤沒有最近開始的段落）：自動插入 0 次；候選列出現「插入語音結果」；`result.json` 保留。
- IV11：具名測試：在 IV9 或 IV10 的狀態下點「插入語音結果」：插入 1 次，`result.json` 被刪除，按鈕消失。正向對照：IV6 的 case 不顯示按鈕。
- IV12：具名測試：同一個結果在 `resultReady` 與 `viewWillAppear` 都被處理（兩種順序各一個 case）：總共插入 1 次。已插入的段落 ID 再出現一次結果（例如刪除失敗）：插入 0 次。
- IV13：具名測試：`consume` 後容器內沒有含辨識文字的檔案（不只是 `consumed = true`；E 線缺口）。真實的 `DirectoryContainer` 在暫存目錄也跑一次寫、讀、刪除。
- IV14：具名測試：App Group 容器不可用（`containerURL` 回 nil）：語音鍵顯示 `container_unavailable`；打字照常（IV1 的一個情境在同一個鍵盤實例通過）。
- IV15：具名測試：主 App 在背景收到開始：`state.json` 是 `cannot_start_in_background`；錄音器開始 0 次。
- IV16：具名測試：麥克風權限被拒：`mic_denied`，沒有結果檔。
- IV17：具名測試：中斷時已錄 0.49 秒與 0.499 秒：`too_short`，沒有結果檔；0.501 秒與 0.51 秒：照常辨識並寫結果，不自動返回。
- IV18：具名測試：辨識器載入失敗：`model_unavailable`，沒有結果檔；鍵盤顯示對應訊息。
- IV19：具名測試：後處理後是空字串（假辨識器只回贅字）：`empty`，沒有結果檔，鍵盤插入 0 次。
- IV20：具名測試（注入時鐘）：`state.json` 為 `recording`，心跳 4.9 秒前：仍顯示錄音中；5.1 秒前：顯示「語音中斷」，語音鍵可以開始新段落。`recognizing` 心跳 5.1 秒前也顯示「語音中斷」。錯誤代碼只在段落 ID 等於最近開始的段落時顯示；別的段落或沒有段落 ID 的錯誤代碼不顯示。
- IV21：具名測試：Mac 版不受影響。HEAD 現有的 `swift test` 全部通過；`#if os(macOS)` 隔開的 4 個通知在 macOS 仍送出：`DecisionSettings.setEnabled`、`DecisionSettings.setSource`、`VoiceSettings.setEnabled`（`TaipoIME`）、`InspectorFeed.postDistributed`。
- IV38：具名測試（假開 URL 回 false）：自動返回失敗：開啟 1 次，不重試；主 App 狀態是「請點左上角返回」；`result.json` 仍在，鍵盤之後照 Behavior 6 插入。
- IV39：具名測試：目標是「不自動返回」：開啟 URL 0 次；主 App 顯示「請點左上角返回」。
- IV40：具名測試：鍵盤隱藏時收到 `resultReady`：讀 `result.json` 0 次，插入 0 次。正向對照：鍵盤顯示時收到同一個通知，插入 1 次。
- IV41：具名測試：responder chain 開啟順序。responder 有 `UIScene` 與 `UIApplication`：用 `UIApplication`，options 是 `NSDictionary`；只有 `UIScene`：用 `UIScene`，options 是 nil；兩個都沒有：開啟 0 次，候選列顯示「無法開啟 Taipo」，`command.json` 不寫。
- IV42：具名測試：模擬器 XCUITest 清除殘留狀態。上一個段落留下 `state.json` = `recording` 而且心跳過期，或 S2 結束後是 `idle`：鍵盤出現時顯示閒置，語音鍵可以開始新段落。macOS 上以同一組狀態跑鍵盤狀態判斷。

### Budget
- IV22：[measure] TestFlight 驗證：E1：鍵盤擴充載入詞庫後 `phys_footprint` 峰值 ≤ 上限的 70%（暫定，OD5）。iPhone Air，Release，記錄裝置、iOS 版本、輪數。
- IV23：[measure] TestFlight 驗證：E1：鍵盤每鍵延遲 p95 ≤ 16 ms（暫定，沿用 Spec 003 X11 的 macOS 標準，OD5）。
- IV24：[measure] TestFlight 驗證：主 App 錄音加辨識的峰值 ≤ 400 MB（暫定，OD5）；iPhone Air 與 A14 各量。
- IV25：[measure] TestFlight 驗證：5 秒語音從停止到 `result.json` 寫入 p95 ≤ 700 ms（暫定，OD5；Spec 030 Z11 的 macOS 上限）。
- IV26：[measure] TestFlight 驗證：E2：20 次來回 ≥ 19 次成功。
- IV27：[measure] TestFlight 驗證：E3：背景 10 分鐘不被終止（只決定 S2）。

### Observability
- IV28：具名測試（靜態＋行為）：以示意文字跑 IV5、IV6 後，擷取的 log 與 `state.json`、`command.json` 中不出現示意文字的任何一個字。
- IV29：[manual] TestFlight 驗證：主 App 的 debug 區塊顯示最近 10 筆狀態代碼與 `phys_footprint`，不顯示文字；Owner 確認。
- IV30：[manual] TestFlight 驗證（Stage 0 已在真機通過一次，見 Stage 0 報告 E5）：沒有完整取用時，Owner 在備忘錄打出「我」「hello」；按語音鍵看到說明。
- IV31：[deploy] Stage 2：內部 TestFlight build 安裝成功，情境 A 在 TestFlight build 上通過。
- IV44：具名測試（注入時鐘，OD15）：沒有被插入的結果，鍵盤出現時建立後 9 分 59.9 秒：顯示「插入語音結果」，`result.json` 保留；10 分 0.1 秒：`result.json` 被刪除，不顯示按鈕，插入 0 次。
- IV45：具名測試（OD15）：容器有沒有被插入的結果時按語音鍵開始新段落：舊的 `result.json` 在寫新的 `command.json` 前被刪除；新段落照常開始。
- IV46：具名測試（OD16）：狀態機只經 `ReturnTargetResolver` 取得目標。注入一個回傳 `taipotesthost://` 的假實作：S1 停止後開啟的 URL 是它；回傳「不返回」時開啟 0 次。
- IV43：具名測試（靜態）：測試用錄音器與公開語料只在 `TaipoUITestApp`。`iOS/project.yml` 的 `Taipo` target 不含 `iOS/TestSupport`；`CorpusRecorder` 只定義在 `iOS/TestSupport/` 下，其他 iOS 檔案只在 `#if TAIPO_UITEST` 區塊內引用它；iOS 程式碼不出現 `_hostBundleID`、`_UIRemoteKeyboards`、`_systemNavigationAction`、`_UIKeyboardArbiterClient`、`LSApplicationWorkspace`（OD8、OD16）。`documentIdentifier` 只能出現在 `KeyboardViewController.swift` 的 `hostDocument`，剛好一次，而且函式內容逐字相同（Spec 065 的例外，理由見 Behavior 4）；直接讀屬性、第二次讀取、拿掉方法檢查，都會讓測試失敗。單元測試的假輸入框 `iOS/UnitTests/FakeHostField.swift` 必須宣告這個屬性，不進 App，所以不檢查。另外，模擬器 build 的 `Taipo.app` 裡 `.wav` 檔數為 0（指令與結果寫在 PR）。

### Test plan

Stage 1 建立以下 case file，並以 `swift run taipo-dev render-test-plan` 渲染進本節。所有文字都是示意。

| case file | ID | 內容 |
| --- | --- | --- |
| `Tests/TaipoIMETests/Cases/ios-voice-result-cases.json` | IV6、IV9–IV12、IV40、IV44、IV45 | 結果（段落 ID、建立時間）、鍵盤狀態（最近開始的段落、是否顯示）、目前時間 → 插入次數、是否刪除、是否顯示「插入語音結果」 |
| `Tests/TaipoIMETests/Cases/ios-voice-session-cases.json` | IV4、IV15–IV20、IV37 | 事件序列（開始、停止、中斷、權限、辨識結果、S2 結束）→ 狀態代碼與是否有結果檔 |

每個邊界兩側各一個 case：120 秒（119.9／120.1）、10 分鐘（599.9／600.1 秒）、心跳 5 秒（4.9／5.1）、錄音長度 0.5 秒（0.49／0.51，也以樣本計：7999／8000 個樣本，16 kHz）。

<!-- test-plan:start Tests/TaipoIMETests/Cases/ios-voice-result-cases.json -->
| ID | Case | Given | Expect |
| --- | --- | --- | --- |
| IV6 | auto-insert-119.9s | 結果段落 A = 最近開始的段落 A，建立後 119.9 秒，鍵盤出現 | 插入 1 次；`result.json` 刪除；不顯示按鈕 |
| IV9 | no-auto-insert-120.1s | 段落 A = A，建立後 120.1 秒，鍵盤出現 | 插入 0 次；顯示「插入語音結果」；`result.json` 保留 |
| IV10 | session-mismatch | 結果段落 B，最近開始的段落 A，建立後 10 秒 | 插入 0 次；顯示按鈕；保留 |
| IV10 | no-latest-session | 鍵盤沒有最近開始的段落（程序重啟），結果段落 B，10 秒 | 插入 0 次；顯示按鈕；保留 |
| IV11 | tap-after-expired | IV9 的狀態，點「插入語音結果」 | 插入 1 次；刪除；按鈕消失 |
| IV11 | tap-after-mismatch | IV10 的狀態，點「插入語音結果」 | 插入 1 次；刪除；按鈕消失 |
| IV12 | signal-then-appear | 段落 A = A，5 秒；先 `resultReady` 再 `viewWillAppear` | 總共插入 1 次 |
| IV12 | appear-then-signal | 段落 A = A，5 秒；先 `viewWillAppear` 再 `resultReady` | 總共插入 1 次 |
| IV40 | hidden-signal-ignored | 鍵盤隱藏，收到 `resultReady`（段落 A = A，5 秒） | 讀檔 0 次；插入 0 次；保留 |
| IV40 | visible-signal-control | 正向對照：鍵盤顯示時收到同一個通知 | 插入 1 次；刪除 |
| IV44 | button-at-599.9s | 段落 A = A，建立後 599.9 秒，鍵盤出現 | 顯示按鈕；保留；插入 0 次 |
| IV44 | deleted-at-600.1s | 段落 A = A，建立後 600.1 秒，鍵盤出現 | 刪除；不顯示按鈕；插入 0 次 |
| IV45 | new-session-deletes-old | 容器有段落 B 的未插入結果（10 秒），按語音鍵 | 寫新指令前刪除舊結果；插入 0 次；新段落開始 |
| IV54 | tap-at-599.9s | 按鈕顯示中，結果建立後 599.9 秒點按鈕 | 插入 1 次；刪除；按鈕收起 |
| IV54 | tap-at-600.1s | 按鈕顯示中，結果建立後 600.1 秒點按鈕 | 插入 0 次；刪除；按鈕收起 |
| IV54 | refresh-at-599.9s | 按鈕顯示中，599.9 秒時狀態更新 | 保留；按鈕仍在；插入 0 次 |
| IV54 | refresh-at-600.1s | 按鈕顯示中，600.1 秒時狀態更新 | 刪除；按鈕收起；插入 0 次 |
<!-- test-plan:end -->

<!-- test-plan:start Tests/TaipoIMETests/Cases/ios-voice-session-cases.json -->
| ID | Case | Given | Expect |
| --- | --- | --- | --- |
| IV4 | start-in-foreground | 前景收到開始 URL | 錄音器開始 1 次；`recording`，段落 ID 相同；沒有結果檔 |
| IV4 | heartbeat-every-second | 開始後時鐘前進 1 秒，tick | 心跳時間 = 1 秒 |
| IV15 | start-in-background | 背景收到開始 URL | `cannot_start_in_background`；錄音器開始 0 次 |
| IV16 | mic-denied | 麥克風權限被拒 | `mic_denied`；沒有結果檔 |
| IV17 | interrupt-at-0.49s | 錄到 0.49 秒時中斷 | `too_short`；沒有結果檔 |
| IV17 | interrupt-at-0.51s | 錄到 0.51 秒時中斷 | 照常辨識；`ready`；有結果檔；不自動返回 |
| IV17 | interrupt-at-0.499s | 錄到 0.499 秒時中斷 | `too_short`；沒有結果檔 |
| IV17 | interrupt-at-0.501s | 錄到 0.501 秒時中斷 | 照常辨識；`ready`；有結果檔；不自動返回 |
| IV17 | interrupt-at-7999-samples | 錄到 7999 個樣本（0.5 秒少 1 個樣本）時中斷 | `too_short`；沒有結果檔 |
| IV17 | interrupt-at-8000-samples | 錄到 8000 個樣本（剛好 0.5 秒）時中斷 | 照常辨識；`ready`；有結果檔；不自動返回 |
| IV59 | s1-recording-at-599.9s | S1 錄音開始後 599.9 秒 | 仍在錄音；沒有結果檔 |
| IV59 | s1-stops-at-600.1s | S1 錄音開始後 600.1 秒（主 App 在前景） | 自動停止；`ready`；有結果檔；照按停止自動返回 1 次 |
| IV18 | model-unavailable | 辨識器載入失敗 | `model_unavailable`；沒有結果檔 |
| IV19 | filler-only-is-empty | 辨識器只回贅字「嗯」 | `empty`；沒有結果檔 |
| IV20 | heartbeat-4.9s-still-recording | `state.json` = recording，心跳 4.9 秒前 | 鍵盤顯示錄音中 |
| IV20 | heartbeat-5.1s-interrupted | `state.json` = recording，心跳 5.1 秒前 | 鍵盤顯示「語音中斷」；語音鍵開啟 URL 1 次 |
| IV37 | s2-ends-at-maximum | S2 開關打開；段落開始後 600 秒 | `s2.json` 刪除；`idle` |
| IV37 | s2-alive-before-maximum | 正向對照：S2；錄音中，段落開始後 599.9 秒 | `s2.json` 仍在；`recording` |
| IV37 | s2-ends-after-idle | S2；停止後閒置 120 秒 | `s2.json` 刪除；`idle` |
| IV37 | s2-alive-before-idle-limit | 正向對照：S2；停止後閒置 119 秒 | `s2.json` 仍在；`ready` |
| IV37 | s2-ends-on-interruption | S2；錄音中被中斷 | `s2.json` 刪除；`idle` |
| IV37 | s2-ended-by-user | S2；使用者在主 App 結束段落 | `s2.json` 刪除；`idle` |
| IV37 | keyboard-after-s2-end | S2 結束後 `state.json` = idle | 鍵盤顯示閒置，不顯示錄音中 |
| IV20 | recognizing-5.1s-interrupted | `state.json` = recognizing，心跳 5.1 秒前 | 鍵盤顯示「語音中斷」；語音鍵開啟 URL 1 次 |
| IV20 | error-of-other-session-hidden | `state.json` = mic_denied，段落不是鍵盤最近開始的 | 鍵盤不顯示錯誤 |
| IV20 | error-of-latest-session-shown | 正向對照：`state.json` = mic_denied，段落是鍵盤最近開始的 | 鍵盤顯示錯誤 |
| IV48 | recording-4.9s-key-stops | `state.json` = recording，心跳 4.9 秒前 | 顯示錄音中；語音鍵寫 stop 指令、送 commandReady、不開啟 URL；該段落記為最近開始的段落 |
| IV48 | recognizing-4.9s-no-new-session | `state.json` = recognizing，心跳 4.9 秒前 | 顯示辨識中；語音鍵不寫指令、不開啟 URL |
| IV20 | error-without-session-hidden | `state.json` = mic_denied，沒有段落 ID；鍵盤沒有最近開始的段落 | 鍵盤不顯示錯誤 |
<!-- test-plan:end -->

## Open Decisions（待 Owner 決定）

標「核心」的是 `docs/process/workflow.md` 所說的 core decision（授權、公開發佈、上架、資料格式）。

0. **OD0 — 語音優先**：**Owner 決定（2026-11-26）**，內容見 Intent。
1. **OD1 — 沿用 009 還是重寫**：**Owner 接受建議（2026-11-26）。** 建議從 HEAD 開新 branch，移入 009 的檔案再改（E 線備份已刪除，IPC 重寫）（Behavior 1）。理由：009 落後 257 個 commit，Evidence 5 的編譯問題在 HEAD 上才看得到；K1–K6 與 VoiceIPC 測試可以直接用。替代：merge 009 branch。代價：一次處理 257 個 commit 的衝突。
2. **OD2 — 鍵盤依賴哪些 target**：建議把 `CompositionSession` 與 `KeyboardBridge` 需要的部分留在 `TaipoIME`，macOS 專用呼叫以 `#if os(macOS)` 隔開；若 `TaipoVoiceHelperProtocol`（`posix_spawn`）擋住 iOS 編譯，再把鍵盤需要的部分拆成新 target。Stage 1 的第一個檢查是「鍵盤用的程式碼在 HEAD 上能為 iOS 編譯」。
3. **OD3 — 做不做 S2 錄音段落，最長多久**：**Owner 改決定（2026-11-26，同日稍晚）：S2 是目標流程。** Owner 指出參考產品 Typeless 的流程是：跳到主 App，主 App 開始錄音段落後馬上回到原 App，之後在原 App 直接說話。每句都跳轉的流程不是目標。S2 仍要通過 Stage 0 E3 才能進 MVP；Stage 0 probe 現在就加 S2 量測。能不能自動回到原 App 還沒確認（iOS 26.4 起沒有公開 API）。原本的紀錄：**Owner 接受建議（2026-11-26）。** 建議 E3 通過才做，段落最長 10 分鐘（計畫 I2 的量測長度），閒置 2 分鐘結束。代價：指示燈常亮、耗電。不做時每句都要跳轉（F13）。
4. **OD4 — Bundle ID 與 App Group ID**：009 與 E 線用 `com.unknowntpo.taipo.ios`、`com.unknowntpo.taipo.ios.keyboard`、`group.com.unknowntpo.taipo.ios`。建議在 App Store Connect 註冊前定案（核心：上架）。註冊後很難改。
5. **OD5 — 通過門檻**：400 MB、700 ms、鍵盤 70%、16 ms 都是推論建議值，沒有 Owner 設定。建議 E1、E4 完成後由 Owner 重定。
6. **OD6 — MVP 的鍵盤學習**：**Owner 接受建議（2026-11-26）。** 建議 MVP 關閉學習（`isLearningEnabled` 回 false，不寫 `user.json`）。理由：沒有完整取用時資料只能在鍵盤擴充的容器（假設，E5），主 App 無法提供 Spec 008 開關與 Spec 010 清除。替代：學習寫在鍵盤容器，清除按鈕放在鍵盤內。等打字改進時再定。
7. **OD7 — 模型卸載時間**：建議主 App 進背景且沒有段落時立即卸載；有段落時段落結束後卸載。依據：Evidence 1 卸載後回落到約 33 MB。
8. **OD8 — 輸入框識別**：**Owner 決定（2026-11-26）：只比對段落 ID，自動插入。** E6 實測（iPhone Air，iOS 27.3，3 次）：返回後 `documentIdentifier` 3/3 改變，鍵盤 process 3/3 相同，所以原建議不成立。新規則：結果的段落 ID 等於鍵盤最後開始的段落、結果未超過 120 秒，鍵盤出現時就插入；其他情況才顯示插入按鈕。代價：使用者中途換輸入框時，結果會插到新的輸入框。另外，Owner 決定不用私有 API（例如 `_UIRemoteKeyboards`、`_hostBundleID`）找出原 App；自動返回改用 App 內選定的目標 App 的 URL scheme。原本的建議：用 `documentIdentifier`。E6 若顯示它在返回後會變，改用「只比對段落 ID，一律顯示插入按鈕，不自動插入」。代價：每句多點一下。
9. **OD9 — 結果有效時間**：建議 120 秒。理由：涵蓋說一段話加手動返回；太長會插入使用者已忘記的結果。
10. **OD10 — 模型放進 App 還是下載**（核心：上架）：**Owner 接受建議（2026-11-26）。** 建議 TestFlight 階段放進 App（約 230–237 MB，離線可用，不需伺服器）。上架前再評估 Background Assets 或自己的下載點。代價：App 變大，每次更新都要重新下載。
11. **OD11 — FunASR 模型授權**（核心：授權）：**Owner 接受建議（2026-11-26）。** SenseVoice 受 FunASR `MODEL_LICENSE` 約束，收費產品能否使用不確定（`vcore-codeswitch-model-candidates-2026-11-24.md`）。建議外部 TestFlight 與上架前由 Owner 確認；確認前只做內部 TestFlight。替代：換 Apache-2.0 模型（目前候選都在 0.84–1.0 GB，主 App 記憶體不一定放得下）。
12. **OD12 — 中斷時的最短錄音**：建議 0.5 秒。
13. **OD13 — 護城河的說法（F12）**：建議 App Store 文案與 TestFlight 說明以「本機、中英夾雜一句講完」為主。要先查證 iOS 內建聽寫對中英夾雜的實際表現（I4 可順便做）。
14. **OD14 — 完整取用的說明文字**：建議主 App 與鍵盤都寫：「完整取用只用來開啟 Taipo 錄音，並把辨識結果交回鍵盤。不連網，不上傳。」Owner 確認文字。
15. **OD15 — 沒有被插入的結果何時刪除**：**Owner 決定（2026-11-26）：照建議 (a)(b)(c)。** OD8 讓超過 120 秒或段落 ID 不符的結果顯示「插入語音結果」，所以不能讀到就刪。IV13 要求容器裡不留辨識文字。原本的建議：以下任一件事發生就刪除：(a) 使用者點「插入語音結果」（插入後刪除）；(b) 使用者按語音鍵開始新段落（寫新指令前刪除）；(c) 鍵盤出現時結果已建立超過 10 分鐘（刪除，不顯示按鈕）。理由：(c) 限制辨識文字留在 App Group 的時間。替代：只做 (a)、(b)，文字可能一直留到下一次語音。
16. **OD16 — 要回哪個 App**：**Owner 決定（2026-11-26）：上架版只用公開 API。**
   - 以 S2 減少跳轉次數。第一次跳轉後的返回規則：原 App 是備忘錄（`mobilenotes://`）或 LINE（`line://`）時自動返回；其他 App 由使用者按左上角「◀」手動返回。
   - 鍵盤與主 App 都不知道原 App 是哪一個，所以「原 App」由使用者在主 App 的「目標 App」設定選（Behavior 11）。使用者在其他 App 時，選「不自動返回」或按「◀」。
   - 不用任何私有 API，包括 `_systemNavigationAction`、`_UIKeyboardArbiterClient`、`_UIRemoteKeyboards`、`LSApplicationWorkspace`、`_hostBundleID`。
   - 理由：公開 API 無法自動回到任意 App。Apple DTS 在開發者論壇 thread 812091 確認過這點。
   - 重新檢討的條件：Apple 推出「不需知道原 App 身分的來回」公開 API（Owner 的 Feedback：FB24235692）。
   - `ReturnTargetResolver` 介面保留（IV46）。改實作時不動狀態機。
17. **OD17 — 段落進行中再按語音鍵**：**Owner 決定（2026-11-26）：避免重複，不是二選一。** 鍵盤顯示真實狀態：心跳 5 秒內的 `recording` 時，語音鍵變成「停」，按下送停止指令；主 App 停止、辨識、寫結果，不自動返回；結果照 OD8 自動插入。心跳過期照 IV20 開新段落。原本的兩個選項（只顯示提示；送停止）都不採用，改成這個合併的設計（Behavior 4、5、6；IV48、IV53）。
18. **OD18 — 鍵盤一直顯示超過 10 分鐘時點「插入語音結果」**：**Owner 決定（2026-11-26）：照建議。** 點的時候與每 1 秒的狀態更新都檢查，超過 10 分鐘就刪除、不插入、收起按鈕（IV54）。
19. **OD19 — S2 段落中關掉 S2 開關**：**Owner 決定（2026-11-26）：照建議。** 立刻結束段落，等同「結束錄音段落」（IV55）。

### 需要 Owner 提供或核准

- `iOS/project.yml` 的 `DEVELOPMENT_TEAM: JBXD9S5382`：Owner 決定保留（2026-11-26）。Team ID 寫在每個簽名的 App 裡，不是密鑰。
- **OP1**：F1–F12 的排序，至少前三名。
- **OP2**：A14 測試機型與 iOS 版本。
- **OP3**：付費 Apple Developer Program 的狀態。真機 App Group（E2、Stage 1 真機）要等它。
- **OP4**：E 線 bundle 只在 scratchpad 的 `e-line-backup/`，重開機可能被清掉。建議 Owner 同意後把 `feat/ios-testflight`（`3810fb7`）push 到 origin 當封存 branch，或把 bundle 移到不會被清的位置。
- **OP5**：Stage 0 安裝 probe build 到真機，以及在模擬器顯示視窗。

## 延後的打字工作（記錄，不在本 MVP）

以下是 2026-11-26 Owner 的鍵盤決定與待決項目。打字改進另開 spec 時從這裡開始。

- **版面**：目標 L1「QWERTY 雙標籤」。每鍵印字母與大千注音；同一串鍵同時解成注音與英文；候選列左邊中文、右邊英文。字母要深色、高對比（Owner 實機回饋：舊版字母太淡）。預設 V1，V2、V3 評估中。按鍵預覽泡泡、F/J 標記、觸覺回饋。L2 只當基準，L3 不採用。
- **原型**：scratchpad 的 `ios-mixkbd/`（SwiftUI App，假解碼器）。所有輸出是示意，不是 Taipo 引擎的結果。原型的「預測放大」（依小字典放大下一個可能的鍵）不在 Owner 的 L1 決定內，和觸控空間模型一起決定。
- **與 009 的關係**：009 的鍵位已是 L1 的鍵集，標籤是注音為主（接近 V3）。
- **待決**：
  - 候選列分中英時，Spec 003 的混合候選（`language` 是最後一段的語言，例如「這個 go」）放哪一邊。
  - 空白規則：原型的「可成音節時空白當一聲」會讓 `up` + 空白變成「因」，和 F6 衝突。
  - 觸控空間模型（用點擊座標代替鍵名做模糊修正）是否可行：要量。
  - 觸覺回饋沒有完整取用時是否有效（E5 會先量）。
  - 鍵盤學習的儲存位置（OD6）。
- **依賴**：Spec 001 B4 模糊修正有一個已知問題：聲調鍵被當成多按的鍵刪掉。另一個 session 正在修。打字工作要等它完成。
- **起點條件（OD0）**：要先有證據顯示手機使用者需要混打（研究進行中）。

## Non-goals

- iOS 上的 Qwen（decision model 或 Qwen3-ASR）。
- 雲端辨識、上傳音訊或文字。
- Android。
- L3 版面。
- L1 與其他打字改進（延後，見上節）。
- 鍵盤擴充內錄音或辨識（S3）。
- Spec 031 即時預覽、Spec 035 語音修正與學到的修正。
- iPad 版面、橫向。
- 外部 TestFlight 與上架（OD10、OD11 解決前）。
- 起草本 spec 時建置、測試、安裝或下載任何東西。
