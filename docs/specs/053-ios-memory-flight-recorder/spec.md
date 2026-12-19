# Spec 053：iOS 鍵盤記憶體黑盒子（開發者模式離線紀錄）與 `characterReadings` 共用

Status: Active
Date: 2026-12-12
Traceability: enforced
Builds on: Spec 037（iOS MVP、IV29 只記數字）、Spec 043（Key2Text）、Spec 050（iOS 開發者模式）、Spec 051（改字面板、`zhuyinReadings`）

## Intent

Eric 的 iPhone Air 在一般多 App 使用後，鍵盤 pill 顯示到 167 MB，但模擬器 200 次 decode 一直平穩在 48.5 MiB。只看一個 `phys_footprint` 數字，無法分辨是 Swift 物件累積、CoreML/IOSurface、記憶體壓縮，還是 iOS 重建了鍵盤 process。

本 spec 在開發者模式下，讓鍵盤把「數字與事件代碼」寫進 App Group 的小檔案。下次記憶體上升時，Eric 在 Taipo App 按「複製診斷報告」貼回來，就能看出是哪一類記憶體在長、view controller 是否沒有釋放、process 是否被 Jetsam（iOS 記憶體不足時強制結束 process 的機制）重啟。

## Evidence

- 2026-12-12 TestFlight Build `202612120414`，iPhone Air（`iPhone18,4`，iOS 27.3）：Taipo App → IG/Threads → Orca 後 pill 顯示 `● 26ms · 167MB · B1 · 軟6`。
- 同一程式碼在模擬器 `IOSKey2TextSmokeTests` 連續 200 次 decode：48.5 MiB，平穩。
- 靜態稽核（2026-12-12，`origin/main` `8904126`）：`KeyboardViewController` → `KeyboardModel` 為強參照，反向皆為 `weak`／`unowned`；`statusTimer`、`DarwinNotifier`、`KeyboardVoiceController`、Key2Text 回呼都用 `[weak self]`。沒有找到 retain cycle。唯一確認的重複：`KeyboardModel.init` 每個 view controller 建一個新 `Decoder`，每個 `Decoder` 在改字面板第一次開啟時各自重建約 16,000 字的 `characterReadings` 表。

- 2026-12-12 實機報告（Build `202612121424`，第一次使用黑盒子）：`liveVC 3 / totalVCInits 19 · liveModels 19`。每次 `vcDeinit` 都讓 `liveVC` 減 1，但 `liveModels` 一次也沒減。55 次 decode 期間 `phys` 只增加 0.5 MB（CoreML 沒有累積）。每次開鍵盤 `internal` 增加約 5–9 MB（`vcInit` 16→17：119.3→128.4 MB）。
- 根因（2026-12-12，`IOSKeyboardLifecycleLeakTests` 模擬器重現）：`KeyboardViewController` 被釋放後，UIKit 仍保留它的 `view`（`UIInputView`）。`UIHostingController` 被釋放了，但它的 `_UIHostingView` 仍是這個 `UIInputView` 的 subview，並持有 `KeyboardView` → `@ObservedObject KeyboardModel`。修正前 20 次開關：`liveModels` +20，`phys` 66.9 → 145.8 MB；修正後：`liveModels` 0，`phys` 52.1 → 51.2 MB。
- 2026-12-13 實機報告（Build `202612121525`，含 MF10 修正）：55 次開鍵盤有 45 次正常釋放，1,143 次 decode 期間 CoreML 平穩。但 `phys` 仍到 117.4 MB（`internal` 64.7 + `compressed` 51.3 MB），`liveVC 10 / totalVCInits 55 · liveModels 10`。iOS 會讓最多 10 個隱藏的 `KeyboardViewController` 留在記憶體、不呼叫 `deinit`；每個都保留完整的 SwiftUI 鍵盤與 `KeyboardModel`（約 5 MB）。
- 模擬器重現（`testMF11_tenCachedHiddenControllersHoldNoModelsAndReappearCleanly`，10 個 controller 出現後消失、不釋放）：修正前 `liveModels` 10，`phys` 59.1 → 94.4 MB（+35.3 MB）；修正後 `liveModels` 0，`phys` 63.2 → 63.5 MB（+0.3 MB）。
- 2026-12-13 實機報告（Build `202612130154`，含 MF11 修正）：`phys` 138.4 MB（峰值 144.3，`internal` 42.4 + `compressed` 94.6 MB），`liveVC 14 / totalVCInits 73 · liveModels 14`。有收到 `viewDidDisappear` 的 controller 都正常釋放 model；但切換 App 或鎖螢幕時，iOS 常常既不呼叫舊 controller 的 `viewDidDisappear`，也不呼叫 `deinit`。另外 `viewDidLoad` 會為從未出現的預熱 controller 建立 model。
- 模擬器重現（`testMF12_fifteenControllersWithoutDisappearNeverExceedOneLiveModel`，15 個 controller 出現、從不消失）：修正前 `liveModels` 15，`phys` 52.7 → 103.9 MB（+51.2 MB）；修正後每一步 `liveModels` 1，`phys` 51.9 → 54.1 MB（+2.2 MB）。只 `loadViewIfNeeded` 的 10 個預熱 controller：修正前 `liveModels` 10，修正後 0。修正：process 內只有一個 `activeController` 持有 `KeyboardModel`；新 controller 出現時先拆掉上一個（先 `disappeared()` 提交文字與握姿校正）；`viewDidLoad` 不再建鍵盤；host 進背景時拆掉，回前景且仍在 window 時重建。
- 2026-12-13 實機報告（Build `202612130953`，含 MF12 修正）：記憶體問題解決，`ledgerPeakMax` 52.5 MB、`liveModels` 最高 1（23 次 `vcInit`、33 次 decode）、PID 變化 0。但 Eric 遇到兩次鍵盤卡住、變空白。黑盒子在 `21:12:58` 與 `21:13:05` 都記到同一秒內 `appear` 後立刻 `disappear`（同一 pid 15662）。
- 根因（2026-12-13，`IOSKeyboardLifecycleLeakTests` MF13 模擬器重現）：(1) 多個 host App 共用一個鍵盤 process，而 `NSExtensionHostDidEnterBackground`／`NSExtensionHostWillEnterForeground` 以 `object: nil` 監聽，會送到每個 controller。App A 進背景時，App B 正在顯示的鍵盤也被拆掉；App B 已在前景，收不到「回前景」，所以鍵盤一直空白。修正前：別的 host 進背景後 `liveModels` 0、鍵盤不在畫面上。(2) 新 controller 拆掉舊 controller 時，舊 model 的 `disappeared()` 對舊 host（可能已暫停）的 `UITextDocumentProxy` 呼叫 `setMarkedText`／`unmarkText`，可能卡住鍵盤主執行緒。修正前：拆掉舊 controller 時舊 host 收到 `setMarkedText`、`unmarkText` 兩次寫入。(3) `viewDidAppear` 不檢查鍵盤是否還在。修正前：鍵盤在 `viewWillAppear` 後被拆掉，`viewDidAppear` 後仍是空白。
- 2026-12-14 實機報告（Build `202612131451`，`6900906`，含 MF13 修正）：記憶體問題解決，45 次 `vcInit`、`ledgerPeakMax` 52.1 MB、`phys` 46.4 MB、`compressed` 2.6 MB、PID 變化 0。一個鍵盤 UI 只佔約 3.3 MB（`liveModels` 0 → 1：`phys` 43.1 → 46.4 MB）。但 Eric 每次在兩個 App 之間切換，鍵盤都整個空白、按鍵消失。黑盒子：`00:58:59` App A 的 controller `vcInit`／`appear`（1/44），`00:59:01` App B 的 controller `vcInit`／`appear`（2/45），A 沒有 `disappear`。
- 根因（2026-12-14，`IOSKeyboardLifecycleLeakTests` MF14 模擬器重現）：MF12 只留一個 `activeController`，B 出現就拆掉 A。回到 App A 時 A 的鍵盤從未收起，iOS 不呼叫 `viewWillAppear`／`viewDidAppear`；實機的 `NSExtensionHostWillEnterForeground` 沒有以 A 的 `extensionContext` 為 `object` 送達（MF13 的 host 比對把它擋掉）；`textDidChange` 與 layout 也不檢查鍵盤是否還在。所以 A 永遠空白。修正前：A、B 先後出現後 A 沒有 model（`liveModels` 1）；被拆掉的 A 收到 `textDidChange`、layout、無 `object` 的回前景通知、點擊後仍是空白；`NSExtensionHostDidEnterBackground` 拆掉顯示中的鍵盤。修正後：A、B 都保留鍵盤（`liveModels` 2）；15 個 controller 出現、從不消失：`liveModels` 最高 2，`phys` 66.8 → 73.0 MB（+6.1 MB）。
- 2026-12-15 實機報告（App Store iOS 1.0.0 Build `202612141206`，pid 22680，`totalVCInits` 322、`totalDecodes` 4,298、`ledgerPeakMax` 65.7 MB）：`22:35:33` `vcDeinit` 0/320，前面沒有 `disappear`，`ml 1`；到 `22:40:09` CoreML 仍是載入狀態（4.5 分鐘，計時器是 25 秒）。`21:32:33` `disappear` 後 pool 已空，但 `21:34:26`、`21:34:53` 的 `vcDeinit` 仍是 `ml 1`。兩次 `modelUnload`（`21:35:47`、`22:34:57`）都與下一個 `vcInit` 同一秒，離 `disappear` 分別 30 秒與 96 秒，2–4 秒後又 `modelLoad`。
- 形式化驗證（2026-12-15，`docs/formal/IOSKeyboardLifecycle.tla`，TLC 1.8.0，`Fixes = {}` 即 `origin/main`）：(1) `VcInit → AppearWill → ModelLoad → Deinit`（5 個狀態）：controller 沒有 `viewDidDisappear` 就 `deinit` 時，它的 weak pool 項目變成 nil，沒有人排程卸載，CoreML 永遠不卸（`Inv_NoStalePoolEntries`、`Liveness_IdleModelUnloads`）。(2) 最後一個鍵盤 `disappear` 排程卸載後，預熱或隱藏的 controller 收到 `textWillChange` 等 host 事件，`hostActivity()` 無條件 `cancelIdleUnload()`，之後沒有人再排程（`Liveness_PoolEmptyUnloads`，9 個狀態）。(3) 第三個鍵盤出現時，被驅逐的 `KeyboardModel` 要到這個 UIKit 事件結束才釋放，新的已經建好：同一事件內 3 個 `KeyboardModel`（`Inv_StrictLiveModelObjects`，即 `liveModels <= MaxSlots`；`Inv_BoundedLiveModelObjects` 允許事件內多 1 個、事件後 ≤ 2，兩個模型都通過）。`IOSKeyboardLifecycleMF15Tests` 在真的 `KeyboardViewController` 上重現三者：修正前 pool 留 1 個 nil 項目、CoreML 未卸載；預熱 controller 收到 host 事件後 CoreML 未卸載；事件內最多 3 個、事件後 2 個。(3) 的原因在 UIKit：新 window 顯示時，UIKit 在同一事件內先把所有 view controller（含被驅逐的 hosting controller）放進 autorelease pool（`_objc_autoreleasePoolPrint`），早於 `evict()`，所以在 `evict()` 內加 `autoreleasepool` 無效（實測仍是 3），不修。(4)（2026-12-16，Astra 稽核 P1）把 attach 拆成三步（移出最舊項目、逐一驅逐、加入自己）並加入背景 thread 的 `deinit`（weak 項目立刻讀到 nil，清理排在 main queue）後，`6751841` 的修正（`Fixes = {"deinitCleanup", "activityGuard"}`）仍有反例（`Inv_AttachedTimerOff`，12 個狀態）：pool 是 [A, B]，C 出現時驅逐 A；同時 B 在背景釋放。A 的 `detachKeyboard()` 只看到 nil 項目，判定 pool 已空而排程卸載；接著 C 加入 pool。B 排隊的清理看到 [C]，什麼都不做，所以 C 持有鍵盤時計時器仍在跑，0.25 秒（測試值）後 CoreML 被卸載。
- 模擬器量測（2026-12-15，`IOSMemoryChurnMeasureTests`，每項獨立 process，malloc in-use 每圈斜率）：普通 `UIViewController` 2.0 KB、UIKit 自己的 `UIInputViewController` 7.0 KB、`KeyboardViewController`（不打字）23.2 KB、CoreML 載入／卸載 46.9 KB／次、decode −0.1 KB／次（2,000 次，平）、完整流程（打字、每 3 次 1 次沒有 `disappear`、idle unload）20.7 KB。heap census：每圈留下 UIKit 保留的 `UIInputView`（含 2 個 `_UIInputViewContent`、`_UIInputViewControllerState`、`_UITextDocumentInterface`、`TIDocumentState`）與它的 Auto Layout engine（`NSISEngine`）。停用 270 pt 高度約束不會釋放 engine（1,137 → 1,084 KB／200 圈），不修。`DarwinNotifier`、haptic generator 單獨換手都不增長。`KeyboardViewController` 比 UIKit 的 `UIInputViewController` 每圈多約 16 KB，其中有 class 的物件（Auto Layout engine、每圈 2 個 dispatch source／group）只解釋約 3 KB，其餘未歸因。CoreML 載入／卸載 100 次：malloc in-use +8.71 MB（約 87 KB／次），有 class 的只有 CF 物件、`NSURL`（7 個／次）、`IOSurfaceSharedEventListener`（2 個／次），都在 CoreML 內部；Taipo 的 converter 物件都已釋放。實機兩個已卸載點（`totalVCInits` 247 → 319）`phys` 45.1 → 44.4 MB、`internal + compressed` 43.9 → 43.1 MB：沒有成長；`external` 34.2 → 47.6 MB 是檔案頁，不計入 `phys_footprint`。
- Trace 驗證（`docs/formal/validate_trace.py`）：上述實機報告的 2 個視窗、65 列，全部可由 `origin/main` 模型解釋（0 個未建模轉移）；6 個刻意竄改（decode 時 `ml 0`、`disappear` 時 `mdl 3`、`modelUnload` 後仍 `ml 1`、刪掉一列 `vcInit`、一列改成 `ml 2`、刪掉一列第 5 次 decode 取樣）都在被竄改的那一列被拒絕。2026-12-16 的 attach 分步模型（`Fixes = {}`）仍接受兩個視窗。

## Example

開發者模式開啟，打一句後切到 IG 再切回。以下是報告列的格式示意；數值是示意，不是實測（實測要等 TestFlight 實機）：

```
time     pid    event       phys  peak   int   ext   cmp  vc/tot  mdl  dec  ml b
21:55:04   4242 vcInit     48.2  49.0  30.1  10.3   1.2   1/1     1     0  0 1
21:55:04   4242 appear     48.3  49.0  30.1  10.3   1.2   1/1     1     0  0 1
21:55:06   4242 modelLoad  71.9  72.4  52.0  11.0   1.2   1/1     1     0  1 1
21:55:09   4242 disappear  73.0  74.1  53.1  11.0   1.2   1/1     1     5  1 1
21:55:20   4242 vcDeinit   72.5  74.1  52.6  11.0   1.2   0/1     0     5  1 1
```

## Behavior

1. `Lexicon.sharedCharacterReadings()` 每個 `Lexicon` 只建一次表；`Decoder.zhuyinReadings(of:)` 改用它。iOS 的 `Lexicon` 已是 process 內共用（`KeyboardModel.cachedLexicon`），所以每個 process 只有一份。
2. `IOSMemorySnapshot.current()` 只用公開 Mach API `task_info(mach_task_self_, TASK_VM_INFO, ...)`，回傳 `phys_footprint`、`ledger_phys_footprint_peak`、`internal`、`external`、`compressed`、`reusable`、`resident_size`（十進位 MB）；失敗回傳 `nil`。
3. `IOSMemoryFlightRecorder` 記錄事件：`vcInit`、`vcDeinit`、`appear`、`shown`（`viewDidAppear` 而且鍵盤已建立；有 `appear` 沒有 `shown`，接著換 pid，表示行程可能死在顯示過程）、`disappear`、`modelLoad`、`modelUnload`、`segmentEditOpen`、`memoryWarning` 一律記錄；`decodeDone` 每 5 次、或 `phys_footprint` 與上次紀錄差 ≥ 4 MB、或比已記錄最高值多 ≥ 1 MB 時記錄。
4. 每筆是 16 個整數的 JSON 陣列（MB 以 0.1 為單位）：時間、pid、事件代碼、7 個記憶體欄位、`liveVC`、`totalVCInits`、`liveModels`、`totalDecodes`、`modelLoaded`、`beamSize`。記錄 API 不接受 `String`，所以打字內容、按鍵、bundle ID、App 名稱不可能進入檔案。不連網。
5. 檔案 `dev_memory_flight_recorder.jsonl` 在 App Group 容器；每次記錄讀檔、附加、只留最後 200 筆、`Data.write(..., options: .atomic)`。同步寫入，所以 Jetsam `SIGKILL` 前寫好的列會留下；不同 pid 的列都保留；Host App 清除後不會被鍵盤的記憶體副本寫回。
6. 開發者模式關閉時：不讀 `task_info`、不讀寫檔案。四個計數器永遠在記憶體中累加，所以中途切換開發者模式不會讓 `liveVC` 變負數。
7. 只有呼叫過 `activate(state:)` 的 recorder 會寫檔；只有鍵盤 extension 的 `KeyboardViewController.viewDidLoad` 呼叫它。Host App 只讀取、複製、清除。
8. Host App 開發者模式區塊「記憶體黑盒子（167 MB 抓漏）」顯示 Peak／Internal／External/CoreML／Compressed、`liveVC / totalVCInits`、`liveModels`、`totalDecodes`、PID 變化次數、最後 8 筆；「複製診斷報告」把摘要與最後 30 筆的純文字放進剪貼簿；「清除紀錄」刪除檔案。
9. `KeyboardViewController.deinit` 停掉 `statusTimer`（防止沒有經過 `viewDidDisappear` 就釋放時 timer 空轉）。
10. `KeyboardViewController.deinit` 把 hosting view 從 `UIInputView` 移除，讓 `KeyboardView` 與 `KeyboardModel` 跟著 controller 一起釋放。`ProxyTarget` 與語音環境改用 `[weak controller]`：controller 不在時，寫入被丟棄、`hasFullAccess` 回傳 `false`，不再存取已釋放的物件。
11. `KeyboardViewController.viewDidDisappear` 先讓 `KeyboardModel.disappeared()` 送出目前組字（避免 host 留下沒有主人的 marked text），再移除 hosting controller、hosting view 與 `KeyboardModel`。`viewWillAppear` 重新建立它們（`attachKeyboardIfNeeded()`，已存在就不重建；MF12 起 `viewDidLoad` 不建）。270 pt 高度約束與 `DarwinNotifier` 監聽只在 `viewDidLoad` 設定一次，隱藏時保留。Key2Text 引擎、詞庫、觸控解析器與語音記憶（`KeyboardVoiceMemory`）是 process 內共用，重建不重新載入模型；待插入的語音結果在新 model 的 `appeared()` 中照常插入（IV6、IV53）。注音／英文頁面與 Shift 狀態在重新出現時回到預設。
12. （MF13；MF14 取代其中的單一 controller 上限、host 比對與進背景拆除，見 Behavior 13。）多個 host App 共用一個鍵盤 process。`KeyboardViewController` 只處理自己 host 的 `NSExtensionHostDidEnterBackground`／`NSExtensionHostWillEnterForeground`：通知的 `object`（UIKit 傳入 host 的 `NSExtensionContext`）必須是自己的 `extensionContext`，否則忽略。新 controller 出現時拆掉舊 controller（MF12），舊 model 不寫入舊 host 的 `UITextDocumentProxy`（不送出組字、不 `unmarkText`），但仍關閉改字面板、保存握姿校正、取消待處理的 Key2Text 工作、通知語音、停掉 `statusTimer`、移除鍵盤 UI。`viewDidDisappear` 與自己 host 進背景時照常先送出組字。被拆掉的 controller（自己 host 進背景，或被新 controller 拆掉）在自己 host 的下一次 `NSExtensionHostWillEnterForeground` 且仍在 window 時重建；`viewDidDisappear` 取消這個重建。`viewDidAppear` 時若沒有 model 或鍵盤 UI 不在 `view` 中，重建鍵盤，所以顯示中的鍵盤不會空白。
13. （MF14）process 內最多 `KeyboardViewController.maxAttachedControllers`（2）個 controller 持有 `KeyboardModel` 與鍵盤 UI，依最近使用順序排列（LRU）。controller 出現時排到最新；已持有鍵盤的 controller 只調整順序，不重建。已滿時拆掉最舊的一個（驅逐）：不寫入它 host 的 `UITextDocumentProxy`（同 Behavior 12），並標記它「顯示中被驅逐」。兩個 App 來回切換時兩個鍵盤都保留，不重建、不驅逐。不再監聽 `NSExtensionHostDidEnterBackground`：記憶體由 2 格上限保證，任何 App 進背景或鎖螢幕都不拆鍵盤。被驅逐的 controller 在下列任一時機重建：`textWillChange`、`textDidChange`（在 `hostChanged()` 之前）、`selectionWillChange`、`selectionDidChange`、自己在 window 中時的 `viewWillLayoutSubviews`、自己在 window 中時的 `NSExtensionHostWillEnterForeground`（不檢查 `object`）。`viewDidAppear` 與 `touchesBegan` 在鍵盤不在時一律重建（點一下空白鍵盤即恢復）。`viewDidDisappear` 取消「顯示中被驅逐」標記。這四個文字／選取回呼只送到使用中的鍵盤：已持有鍵盤的 controller 收到時排到最新（不重建、不驅逐），所以回到 App A（沒有 `viewWillAppear`）後，記憶體警告或第三個 App 驅逐的是另一個鍵盤；寫入 host 不調整順序。layout 與回前景通知會送到每個 controller，所以從一次驅逐到下一個 main queue 回合之間，這兩個時機不重建，被驅逐者待處理的 layout 在驅逐時同步執行：一次重建只驅逐一個 controller，不連鎖。`didReceiveMemoryWarning` 送到每個 controller；只有最新的 controller 拆掉其他所有 controller（標記為顯示中被驅逐），所以記憶體壓力下 `liveModels` 從 2 降到 1，且不會降到 0。
14. （MF15）`KeyboardViewController.deinit` 在 main thread 移除 pool 中 controller 已釋放的項目；若這讓 pool 變空（這個 controller 持有過鍵盤），先 `malloc_zone_pressure_relief`，再排程 idle unload，與最後一個 `viewDidDisappear` 相同。從沒持有鍵盤的預熱 controller 釋放時不重設計時器。驅逐（`evict()`）不排程 idle unload；`attachKeyboardIfNeeded()` 把自己加入 pool 後再取消一次 idle unload，所以驅逐期間另一個 controller 在背景釋放也不會留下計時器。`hostActivity()`（四個文字／選取回呼）不再取消 idle unload：重建時 `showKeyboard()` 會取消；已持有鍵盤的 controller 不會有待執行的卸載。持有鍵盤的 controller 永遠最多 2 個；`KeyboardModel` 物件在每個 UIKit 事件結束後最多 2 個，驅逐的那個事件內最多 3 個。不改 25 秒門檻、不加自行結束 process（見 Open Decisions）。

## Acceptance

### Behavior
- MF1: 同一 `Lexicon` 上建三個 `Decoder`，各自查 `zhuyinReadings`，讀音表只建一次，結果相同。
- MF2: [measure] 開發者模式關閉：所有事件與 50 次 decode 後 0 次寫入、0 次 `task_info`、檔案與資料夾都不存在；未 `activate` 的 recorder 即使開啟也不寫（`xcodebuild test -scheme Taipo -only-testing:TaipoIOSUnitTests/IOSMemoryFlightRecorderTests`）。
- MF3: [measure] 500 個事件後檔案只有 200 筆，最大數值時檔案 < 24 KB（同上指令）。
- MF4: [measure] `IOSMemorySnapshot.current()` 每個欄位有限且 ≥ 0，`phys_footprint` > 0（同上指令）。
- MF5: [measure] 10 次 decode 只記第 5、10 次；≥ 4 MB 跳升時下一次 decode 立即記錄（同上指令）。
- MF6: [measure] 新 pid 的 recorder 附加在舊列後面，PID 變化次數為 1；清除後兩邊都讀到 0 筆（同上指令）。
- MF7: [measure] 報告含所有數字欄位，只由固定 ASCII 標籤、數字與 `·` 組成，不含 `com.`；壞掉的列被略過（同上指令）。

- MF10: [measure] 完整 `KeyboardViewController` 生命週期（載入 view、hosting controller、出現、消失、移出 window）後 controller 與 `KeyboardModel` 都被釋放；連續 20 次後 `liveVC`、`liveModels` 差 0，`phys_footprint` 增加 < 10 MB（`xcodebuild test -scheme Taipo -only-testing:TaipoIOSUnitTests/IOSKeyboardLifecycleLeakTests`）。
- MF11: [measure] 同時保留 10 個 `KeyboardViewController`（模擬 iOS 快取，不呼叫 `deinit`），每個都出現後消失：`liveVC` 差 10、`liveModels` 差 0、`phys_footprint` 增加 < 10 MB，view 仍有 270 pt 高度約束；第 10 個再次出現後 `liveModels` 差 1，按鍵進入組字；再消失後 `liveModels` 差 0（同上指令）。
- MF12: [measure] （MF14 起上限為 2、進背景不拆：每一步差改為 `min(步數, 2)`，進背景的部分由 MF14 取代。）同時保留 15 個 `KeyboardViewController`，每個都出現、從不消失：每一步 `liveModels` 差都是 1，`liveVC` 差 15，`phys_footprint` 增加 < 10 MB，第 15 個按鍵進入組字；只 `loadViewIfNeeded` 的 10 個預熱 controller `liveModels` 差 0；`NSExtensionHostDidEnterBackground` 後 `liveModels` 差 0，`NSExtensionHostWillEnterForeground` 或 `viewWillAppear` 後差 1 且按鍵進入組字（同上指令）。
- MF13: [measure] （MF14 起 host 比對與進背景拆除移除；驅逐不寫入 host 與 `viewDidAppear` 重建仍適用，改由第三個 controller 觸發驅逐。）兩個 controller（host A、host B），B 出現時拆掉 A：host A 的 `NSExtensionHostDidEnterBackground` 後 B 仍有 model 且鍵盤 UI 在畫面上、`liveModels` 差 1；host B 的進背景後差 0，回前景後差 1 且 A 仍沒有 model；host A 的 `NSExtensionHostWillEnterForeground` 後 A 重建、B 沒有 model、差 1。A 正在組字時 B 出現並拆掉 A：`liveModels` 差 1、A 沒有 model、A 的 host 收到 0 次寫入。鍵盤在 `viewDidAppear` 前被拆掉時，`viewDidAppear` 後重建（`liveModels` 差 1），第二次 `viewDidAppear` 不重建（同上指令）。
- MF14: [measure] A（正在組字）、B 先後出現、都不消失：兩者都有鍵盤、`liveModels` 差 2、A 未被標記驅逐、A 的 host 收到 0 次寫入；A 收到 `textWillChange`／`textDidChange`／layout 後 A、B 的 model 都不變。15 個 controller 出現、都組字、從不消失：每一步 `liveModels` 差為 `min(步數, 2)`、最高 2，`liveVC` 差 15，`phys_footprint` 增加 < 12 MB，最新兩個 controller 在閒置 0.5 秒後 model 不變，被驅逐的 13 個都標記驅逐且 host 收到 0 次寫入。A、B、C 出現後 A 被驅逐；A 的 `textDidChange`、B 的 layout、無 `object` 的 `NSExtensionHostWillEnterForeground`（重建 C）、A 的 `touchesBegan` 依序各重建一個並驅逐最舊的一個，每次之後恰好 2 個有鍵盤、`liveModels` 差 2，閒置後不變動；重建後按鍵進入組字；正常消失的 controller 收到 `textDidChange` 不重建。`NSExtensionHostDidEnterBackground`（無 `object` 或別的 `object`）後顯示中的鍵盤與 model 不變。兩個有鍵盤的 controller：較舊的先收到 `didReceiveMemoryWarning` 不變動，最新的收到後只剩最新的有鍵盤、`liveModels` 差 1；兩者順序對調亦同；A、B 出現後 A 收到 `textDidChange`，再對兩者依任一順序送記憶體警告：A 的 model 不變、B 被拆掉；A、B 出現後 A 收到 `selectionDidChange`，C 出現時驅逐 B 而非 A（同上指令）。
- MF15: [measure] `docs/formal/run-tlc.sh Current`：`Inv_AttachedTimerOff`、`Inv_TimerNeverStale`、`Inv_NoStalePoolEntries`、`Liveness_IdleModelUnloads`、`Liveness_PoolEmptyUnloads` 有反例；`docs/formal/run-tlc.sh Fixed`（`Fixes = {"deinitCleanup", "activityGuard", "evictNoSchedule"}`）：其餘不變式與兩個 liveness 0 個反例（`Inv_StrictLiveModelObjects` 與 `Liveness_IdleModelUnloadsLiteral` 依設計有反例），拿掉任一修正（`FIXES=...`）都會失敗，`FIXES='{"deinitCleanup", "activityGuard"}'`（`6751841`）在 `Inv_AttachedTimerOff` 失敗；`validate_trace.py` 對實機報告 0 個未建模轉移、7 個負向對照全部被拒絕，格式錯誤的列（包含視窗第一列的時間戳記壞掉）、沒有任何列的報告、缺少的第 5 次 decode 取樣都是錯誤；`--- last N rows` 之後、第一列之前只容許欄名列與空白行。`IOSKeyboardLifecycleMF15Tests`：出現後沒有 `viewDidDisappear` 就釋放，pool 項目 0、CoreML 在 idle timeout 後卸載；另一個鍵盤仍持有時 CoreML 不卸載；預熱 controller 收到 host 事件後 CoreML 仍卸載、不建鍵盤；持有鍵盤的 controller 收到 host 事件時 CoreML 不卸載；pool 是 [A, B]，C 驅逐 A 的同時 B 在背景 thread 釋放，超過 idle timeout 後 CoreML 仍載入，關閉 C 後才卸載；第三個鍵盤出現時事件後 `liveModels` 差 ≤ 2；120 次開關（一半沒有 `disappear`）後 `liveVC`、`liveModels`、pool 項目都是 0，CoreML 已卸載，`phys_footprint` 增加 < 10 MB（`xcodebuild test -scheme Taipo -only-testing:TaipoIOSUnitTests/IOSKeyboardLifecycleMF15Tests`）。
- MF16: [measure] `IOSMemoryChurnMeasureTests`（`TEST_RUNNER_TAIPO_MEASURE=1`，每個測試獨立 `xcodebuild` 呼叫）：(a) controller 換手 200 次、(c) decode 2,000 次、(d) 完整流程 150 次，各自 `phys_footprint` 增加 < 10 MB；(b) CoreML 載入／卸載 100 次，每次等 worker queue 執行完 converter 釋放後才取樣，malloc in-use 增加 < 10 MB（2026-12-16 實測 +3.9 至 +5.4 MB，39–61 KB／次；`phys_footprint` 只列出、不設門檻：模擬器的壓縮讓同一測試相差約 10 MB，實測 +1.4、+10.2、+10.8 MB）；各項並印出 `phys`、`internal`、`compressed`、`external` 與 malloc in-use 每 100 次斜率；(f) 普通 VC、UIKit `UIInputViewController`、`KeyboardViewController` 對照；(g)(h)(k)(l) heap census 列出增長的類別（(l) 為 CoreML 載入／卸載）。

### Observability
- MF8: [manual] 實機：開啟開發者模式，在 IG、Threads、Orca 打字後回 Taipo App，「記憶體黑盒子」顯示列，「複製診斷報告」貼上後只有數字與事件代碼。
- MF9: [deploy] 記憶體再次爬到 150 MB 以上時，報告能區分 `internal`、`external`、`compressed` 哪一項在長，以及 `liveVC`／`totalVCInits`／PID 變化。

## Open Decisions

- OD1（MF15，2026-12-15）：不縮短 25 秒 idle unload、不讓 extension 自行結束。每次 CoreML 重新載入約留下 87 KB（MF16 (l)），所以卸載不是免費的。實機兩次 `modelUnload` 都在 process 被喚醒時才執行（離 `disappear` 30 秒與 96 秒，同一秒有 `vcInit`），2–4 秒後又 `modelLoad`：計時器的實際延遲由 iOS 暫停 process 決定，不是門檻。縮短門檻會讓每次切 App 後第一次打字多等一次載入（約 2 秒）。iOS 沒有讓 App 正常結束的 API；extension 呼叫 `exit()` 對使用者等同當機（鍵盤消失或換回系統鍵盤），也不符合 App Store 審查對穩定性的要求。被喚醒時「先卸載、隨即重載」的浪費留給下一個 spec，需先在實機量到。

## Non-goals

- 不改變 Key2Text 模型載入、卸載或 beam 行為。
- 不在一般使用者模式顯示或記錄任何東西。
- 不自動上傳報告。
