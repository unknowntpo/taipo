# Spec 037 Stage 0 報告：iOS 語音優先 MVP 量測（2026-11-26）

Spec：`docs/specs/037-ios-taipo-mvp/spec.md`。前一份報告：`docs/research/vcore-ios-i1-report-2026-11-26.md`（I1）。

## 1. 結論

| 項目 | 判定 | 一句話 |
| --- | --- | --- |
| E1 鍵盤記憶體與延遲 | 真機通過 | 每鍵 p95 5.7–5.9 ms，低於暫定的 16 ms。峰值 27.0 MB，是推得上限 185.6 MB 的 14.6%。 |
| E5 沒有完整取用 | 真機通過 | 打字正常；語音鍵顯示說明。App Group 可讀，不可寫。 |
| E6 輸入框識別 | 真機未通過 | 返回後 `documentIdentifier` 3 次都改變了。OD8 原本的前提不成立。 |
| E2 語音來回 20 次 | 未量 | Owner 改為只在模擬器測試，真機只做了 E6 的 3 次。 |
| E3 背景 10 分鐘 | 未量 | 同上。 |
| E7 S2 錄音段落 | 未量 | 真機沒有量。模擬器流程測試見 S2。 |
| S1 每句跳轉，停止後自動返回並自動貼上 | 僅模擬器通過 | 真機只驗證到舊流程：手動按「◀」返回、手動插入，3/3 成功。 |
| S2 錄音段落 | 僅模擬器通過 | 第一次「說」跳轉並自動返回；第二次「說」不跳轉；段落結束後退回跳轉流程。 |

E4（A14 機型）不在本次範圍，未量。

## 2. 量測條件

- 真機：iPhone Air（iPhone18,4），iOS 27.3。（實測，App 讀取的系統值）
- 真機 build：Release，簽章 team JBXD9S5382，自動簽章。建置時間 12:45:44，安裝時間 12:47:38。（實測）
- 真機量測時間：2026-11-26 12:51–12:55。（實測，紀錄時間戳記）
- 完整取用：
  - 12:51:35 的 E1、E5 量測時是關閉。
  - 12:52:16 的 E1、E5 量測，以及 E6，都是開啟。
  - （實測，`hasFullAccess`）
- 輪數：
  - E1 每個完整取用狀態各量 1 次。每次 10 輪 Spec 003 的 26 鍵混合句，共 260 鍵。
  - E6 共 3 次來回。
- 模擬器：Xcode 26.4.1，runtime iOS 26.4（23E254），iPhone 17。這個 Xcode 沒有 iOS 27 runtime。
- 模擬器測試的完整取用：測試用 XCUITest 在「設定」打開完整取用。只有候選字點擊測試在完整取用關閉時跑。
- 模擬器麥克風：模擬器 build 不開麥克風。辨識輸入改用 App 內附的 Tier 1 公開語料（Common Voice zh-TW、ASCEND 的 5 秒段）。
- 工具：
  - `xcrun devicectl`：安裝、拉紀錄、拉閃退紀錄。
  - XCUITest：模擬器端到端。
  - App 內讀取 `task_info(TASK_VM_INFO)` 與 `os_proc_available_memory()`。
- 單位：MB = 10^6 B。
- 紀錄內容只有次數、長度、時間與 ID。不記錄辨識文字、打的字或音訊。

## 3. 真機數字

### E1 鍵盤擴充（實測）

| 項目 | 沒有完整取用 | 有完整取用 |
| --- | --- | --- |
| 行程啟動到鍵盤出現 | 205.9 ms | 184.7 ms |
| 詞庫載入 | 37.4 ms | 33.4 ms |
| 每鍵 `handle` p50 / p95 / max | 3.16 / 5.73 / 8.02 ms | 2.97 / 5.93 / 8.17 ms |
| 每鍵含候選列更新的 p95 | 5.73 ms | 5.94 ms |
| 載入詞庫前的 `phys_footprint` | 5.6 MB | 5.6 MB |
| 載入詞庫後 | 16.7 MB | 16.8 MB |
| 峰值（`ledger_phys_footprint_peak`） | 26.9 MB | 27.0 MB |
| 自我測試後閒置 5 秒 | 26.3 MB | 26.3 MB |
| `phys_footprint + os_proc_available_memory()` | 185.6 MB | 185.6 MB |

- 推論：鍵盤擴充在這台手機的記憶體上限約 185.6 MB。依據是 footprint 加可用記憶體的和是固定的。這比 Spec 037 Evidence 2 引用的 50–70 MB 大很多。這只是一台高階機，A14 機型可能不同。寫進 Spec 前要 Owner 看過。
- 推論：峰值 27.0 MB 是上限的 14.6%，低於暫定的 70%。
- 每次從主 App 返回，鍵盤都在同一個行程裡重新建立畫面。12:52–12:54 之間有 8 次這種重建。（實測：同一個 pid、8 個 `warm_` 紀錄檔）

### E5 沒有完整取用（實測）

| 項目 | 沒有完整取用 | 有完整取用 |
| --- | --- | --- |
| App Group URL 為 nil | 否 | 否 |
| 讀主 App 寫的標記檔 | 成功 | 成功 |
| 寫 App Group | 失敗 | 成功 |
| 寫鍵盤自己的容器 | 成功 | 成功 |

- 沒有完整取用時，按語音鍵會顯示說明，不會開啟主 App。（實測，事件紀錄）
- Spec 原本假設主 App 讀不到鍵盤寫的資料。實測顯示，鍵盤寫不進 App Group，所以主 App 確實讀不到。另外，鍵盤可以讀 App Group，這點 Spec 沒有預期。
- 觸覺回饋有沒有作用：Owner 沒有回報，所以未量。

### E6 輸入框識別（實測，完整取用開啟，3 次）

| 次 | 推論的 host | 按「說」到鍵盤再出現 | 返回後 `documentIdentifier` 相同 | 同一個鍵盤行程 | 插入方式 |
| --- | --- | --- | --- | --- | --- |
| 1 | 備忘錄 | 17.2 s | 否 | 是 | 手動，按下 32.4 s 後 |
| 2 | 訊息 | 10.0 s | 否 | 是 | 手動，12.0 s |
| 3 | Safari 網址列 | 8.7 s | 否 | 是 | 手動，9.6 s |

- 紀錄沒有記 host。host 欄是依 Owner 步驟順序推論的。
- 「按『說』到鍵盤再出現」包含 Owner 說話與手動返回的時間。
- 讀取私有 `_hostBundleID`：3/3 讀不到。這個讀取已經移除，見第 5 節。
- 「返回後不是 TaipoS0」計數：0。

### 按「說」到錄音、停止到結果（實測，3 次）

| 項目 | 1 | 2 | 3 |
| --- | --- | --- | --- |
| 主 App 收到 URL | 0.23 s | 0.06 s | 0.08 s |
| 主 App 進入前景 | 0.55 s | 0.58 s | 0.60 s |
| 開始錄音 | 0.78 s | 0.76 s | 0.78 s |
| 錄到的音訊長度 | 9.69 s | 4.80 s | 2.79 s |
| 辨識時間（SenseVoice int8，CPU 4 threads） | 228 ms | 169 ms | 169 ms |
| 停止到寫好 `result.json` | 0.26 s | 0.17 s | 0.17 s |

- 前三列從鍵盤寫出 `command.json` 起算。
- 主 App 模型載入 346 ms 與 414 ms，共 2 次啟動，載入後 footprint 349.5–361.0 MB。峰值 362.0 MB，和 I1 的 362.6–363.3 MB 一致。（實測）

## 4. 發現與修正

1. **鍵盤高度 300 → 330 pt（確認）**
   - 症狀：Owner 回報沒有完整取用時「打 j i 3，點候選『我』」點不了。
   - 原因：009 鍵盤的內容需要 326 pt：候選列 44，加 5 排 46 的按鍵，加 4 個 9 的間距，加上下各 8 的邊距。但畫面只給 300 pt。SwiftUI 把多出的高度平分到上下，候選列被切到鍵盤頂邊外，最下排也被切掉。
   - 證據：模擬器截圖。XCUITest 回報候選按鈕的 y = -9，無法點擊。
   - 修正：高度改為 330 pt，並設定高度約束（priority 999）。修正後模擬器測試通過，欄位值等於「我」。
   - 同一批還拿掉了候選列的橫向 ScrollView。沒有證實這一步是必要的。
2. **12:28 閃退（確認，閃退紀錄 `EXC_BREAKPOINT`）**
   - 位置：`KeyboardModel.docID`，從 Darwin `resultReady` 回呼進入。
   - 原因：鍵盤隱藏時 `textDocumentProxy.documentIdentifier` 會回傳 nil，但它宣告為非 optional，Swift 讀到 nil 就停止。
   - 修正：用未定型別的方式讀取這個值；鍵盤隱藏時忽略 Darwin 回呼。
   - 推論：Owner 回報的「返回後不是 TaipoS0」，可能就是這個閃退造成的。iOS 在鍵盤閃退後會換成上一個鍵盤。
3. **語音鍵閃退（確認，12:16:41 與 12:16:54 兩份閃退紀錄）**
   - 位置：`openViaResponderChain` 內，`-[UIScene openURL:options:completionHandler:]` 拋出 `doesNotRecognizeSelector`。
   - 原因：responder chain 上第一個回應這個 selector 的是 `UIScene`。它的 options 型別是 `UISceneOpenExternalURLOptions`，不是 `NSDictionary`。
   - 修正：先找 `UIApplication` 並傳 `NSDictionary`；找不到才用 `UIScene`，並傳 nil。
   - 修正後，真機 3 次開啟主 App 都成功，方式是 `responder:UIApplication`。（實測）
4. **`documentIdentifier` 返回後會改變（確認，3/3）**
   - 結果：段落 ID 與輸入框 ID 同時比對時，自動插入一次都不會發生。
   - 這造成第 5 節的 OD8 決定。
5. **`state.json` 殘留（確認，模擬器完整測試）**
   - 原因：S2 段落結束時，`state.json` 還停在 `recording`。下一個 App 叫出鍵盤時，會顯示殘留的錄音畫面。
   - 修正：段落結束時寫入 `idle`。鍵盤只在 `s2.json` 顯示段落仍在時，才恢復錄音畫面。
6. **手機上 Safari 看不到 TaipoS0（原因未知）**
   - 本次曾推論原因是 `IsASCIICapable: false`，並改為 true。
   - 模擬器（iOS 26.4）把它改回 false 再測，鍵盤在 Safari 網址列與網頁輸入框照樣出現。所以這個推論沒有被證實。
   - 這段時間沒有 TaipoS0 的 jetsam 紀錄。
   - 推論：12:28 的閃退之後，iOS 可能暫時不載入這個鍵盤。需要在手機上重測。
7. **其他確認過的事**
   - `devicectl device info files --domain-type appGroupDataContainer` 看不到 App Group 裡的檔案，但主 App 在同一個容器裡看得到。
   - 所以 probe 改成由主 App 把紀錄複製到自己的 `Documents/metrics-mirror`，再用 `appDataContainer` 取出。

## 5. Owner 決定

- **OD3**：S2 錄音段落是目標流程（commit 6dcc17f）。
- **OD8**：
  - 自動貼上只比對段落 ID。條件：結果的段落 ID 等於鍵盤最後開始的段落、結果未超過 120 秒、鍵盤出現時就插入。
  - 「插入語音結果」按鈕只在超過 120 秒或段落 ID 不符時顯示。
  - 不用私有 API：`_UIRemoteKeyboards` 不用，`_hostBundleID` 的讀取已從 probe 移除。
  - 自動返回只開 App 內選定目標 App 的 URL scheme，預設是備忘錄。
  - （commit fa1cfc0）
- **測試方式**：之後只在模擬器測試，不再請 Owner 在手機上測。

## 6. Typeless 對照（只記 Owner 在 iOS 27.3 上看到的行為）

- 按跳轉鍵後，Typeless App 打開，接著自動回到原 App。回到原 App 時已經可以說話。左上角顯示「◀ Typeless」。
- 狀態列有橘色麥克風點，表示 Typeless 在背景持續錄音。
- 過一段時間後，在背景的 Typeless App 被系統終止，錄音段落就斷了。
- 公開資料：
  - 研究 agent 回報，Apple 技術支援在開發者論壇表示，沒有公開 API 能讓 App 自動回到原 App，也沒有公開 API 能讓鍵盤知道原 App 是哪一個（論壇 thread 812091、826851）。這兩個 thread 還沒有人逐一開啟核實。
  - 找不到 Typeless 用的方法的公開說明。本報告沒有反組譯任何 App。

## 7. 要在 TestFlight 驗證的項目

- E3：背景 10 分鐘。量是否被終止、背景記憶體、耗電、溫度、橘色麥克風點。
- S2 段落在背景能存活多久。比對 jetsam 紀錄，分辨是 jetsam 還是其他原因被終止。probe 已在 `s2.json` 每秒記下 pid 與 footprint，下次啟動時會記下 `s2_terminated_detected`。
- 耗電與溫度：模擬器沒有這些數值。
- 真實麥克風：模擬器 build 不開麥克風。
- iOS 27.3 上用 `mobilenotes://` 回到備忘錄後，輸入框會不會重新拿到游標，結果會不會自動插入。
  - 模擬器沒有備忘錄。
  - 模擬器用的測試 host App 收到 URL 時會主動把游標放回輸入框，真實 App 不一定會。
- 手機上 Safari 會不會出現 TaipoS0。
- E2：20 次來回，用新的自動返回流程。
- E4：A14（4 GB）機型重跑 I1 與 E3。

## 8. 對 Stage 1 的建議

可以搬過去的程式，要改寫成可注入、可測試的形式：
- `KeyboardBridge` 加上 `commitComposition()`。009 的 `KeyboardView` 用 330 pt 高度與高度約束。
- 鍵盤端的這幾個修正：
  - 用安全方式讀取 `documentIdentifier`。
  - 鍵盤隱藏時忽略 Darwin 回呼。
  - responder chain 先找 `UIApplication`。
- HEAD 給 iOS 的修正（probe 的 `head-ios-fixes.patch`）：
  - `Decision.swift`、`Inspector.swift`、`Voice.swift`、`VoiceExperimentalSettings.swift` 的 `DistributedNotificationCenter` 加 `#if os(macOS)`。
  - `Voice.swift`、`VoiceExperimentalSettings.swift` 的 `homeDirectoryForCurrentUser` 也要隔開。
- 自動貼上規則（段落 ID、120 秒、出現時插入）與 `ReturnHelper`（開啟選定目標 App 的 URL scheme）。
- 模擬器 XCUITest 的流程：設定完整取用、切鍵盤、S1 與 S2 端到端、Safari、候選字點擊。

要重寫的程式：
- IPC 型別、段落狀態機、結果比對：照 Spec 037 Behavior 1、10，放進不 import UIKit 的 target，用假容器、假時鐘、假辨識器在 macOS 上測。
  - probe 的 `ProbeShared.swift` 與 `S2Controller.swift` 只能當參考。
  - 這兩個檔案把狀態機、檔案 I/O 和 UI 混在一起。
- 主 App 的 `AppModel`：probe 的大物件，混了 S1、E3、自我測試和量測。
- 錄音器：要經介面注入。模擬器用的公開語料輸入只能放在測試用實作，不能進正式 build。
- 量測與匯出（`metrics/`、`metrics-mirror`、步驟頁）：只屬於 Stage 0，不進 MVP。
- 鍵盤裡的 E1 自我測試：只屬於 Stage 0。

## 附錄：重現方式

- probe 只放在 F 線 scratchpad 的 `ios-s0/`，沒有 commit。它的內容：
  - `project.yml`（XcodeGen）
  - `App/`：`ProbeS0App.swift`、`AppModel.swift`、`S2Controller.swift`、`ReturnHelper.swift`、`Recorder.swift`、`Recognizer.swift`、`OpenCCConverter.swift`（複製自 TaipoVoice）
  - `Keyboard/`：`KeyboardViewController.swift`、`KeyboardView.swift`
  - `Shared/`：`ProbeShared.swift`、`E1Harness.swift`
  - `HostApp/HostApp.swift`：模擬器測試用的 host
  - `UITests/KeyboardTapUITests.swift`
  - `TaipoLite/`：HEAD `9efd2c8` 的 TaipoCore、TaipoIME、TaipoVoiceHelperProtocol 副本，加上 009 的 `KeyboardBridge.swift`
  - `head-ios-fixes.patch`
  - `OWNER-STEPS.md`
- 外部元件：
  - sherpa-onnx v2.0.3 `ios-shared-onnxruntime-static` xcframework
  - SenseVoice int8 `2025-09-09`
  - 30 段 Tier 1 公開語料（5 秒段）
  - 這三樣都沿用 I1 已下載的檔案。
- 真機量測用的 build：Release，12:45:44 建置，12:47:38 安裝。
- 最後的 build：
  - 裝置版 Release 13:32:09，未安裝。
  - 模擬器 XCUITest：5 項全部通過。
- 真機紀錄：12:5x 從 `Documents/metrics-mirror` 拉回 26 個檔案。閃退紀錄與 jetsam 紀錄在 Owner 拔線前沒有拉到。
- 指令：
  - `xcodegen generate`
  - `xcodebuild -scheme TaipoS0 -configuration Release -destination 'generic/platform=iOS' -allowProvisioningUpdates DEVELOPMENT_TEAM=JBXD9S5382 build`
  - `xcodebuild ... -destination 'id=<模擬器>' test-without-building`
