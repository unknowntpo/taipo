# Spec 055：iOS 觸控落點分析改用真的 Taipo 系統鍵盤（Option B）與一鍵寄出報告

Status: Active
Date: 2026-12-15
Traceability: enforced
Builds on: Spec 037（iOS MVP、IV29 只記數字）、Spec 050（開發者模式）、Spec 053（鍵盤記憶體預算）、Spec 054（v4 模型）

## Intent

「觸控落點分析」原本在 App 裡內嵌一份複製的鍵盤。點「原意」欄位時，系統鍵盤也會跳出來，畫面出現兩個鍵盤，上方按鈕也被導覽列擋住。內嵌鍵盤也不等於使用者每天用的真鍵盤。

本 spec 移除內嵌鍵盤，改由真的 Taipo 系統鍵盤記錄落點。只有使用者在 App 前景按下「開始錄製」，而且心跳鎖還沒過期時，鍵盤才會記錄。結束後 App 顯示統計與靜態紅點熱圖，使用者先預覽固定格式的報告，再自己在系統郵件 App 按下寄出（附 JSON）。App 不會自動上傳任何資料，App Store 隱私標示維持 Data Not Collected。

## Evidence

- 2026-12-15 TestFlight 1.0.1：點「原意」時，內嵌鍵盤和系統鍵盤同時出現。上方控制列和導覽列重疊。
- 模型標籤顯示 `v4`，但 1.0.1 打包的是 Key2Text v4.2：`key_tokenizer.json` 有 `"ios": 101`。

## Example

1. 首頁「手滑修正」→「測試觸控落點」→ 握法選「雙手拇指」、打字習慣選「幾乎盲打」→ 預設句子「第 1/3 句」→ 按「開始錄製」。
2. App 在 App Group 寫入 `touch-profiling/lock.json`：`{"session_id":"…","started_at":…,"heartbeat_at":…,"expires_at":started_at+3}`。App 每 1.2 秒更新一次。
3. 使用者在測試框用 Taipo 鍵盤打 `ㄨㄛˇ ㄞˋ ㄋㄧˇ`。每次點字母鍵，鍵盤在 `touch-profiling/events.jsonl` 加一行，例如 `{"sid":"…","t":1765780000.123,"mode":"zh","key":"j","x":180.5,"y":95.2,"cx":182.0,"cy":97.0,"kw":402}`。
4. 按「停止錄製」：App 刪除 lock、讀取事件、算出統計並畫出熱圖。
5. 按「預覽並寄出報告」：主旨為 `[Taipo Touch Profile] 402pt / two_thumb / 8 taps`。按「一鍵開啟信件寄出」會打開系統郵件，收件人 `support@taipo.dev`，附上 JSON。

## Behavior

1. 移除 `TouchProfilingSandboxView.swift` 裡的內嵌鍵盤。所有輸入框只會叫出系統鍵盤。
2. `TouchProfilingAppGroupBridge`（`TaipoIOSShared`）是唯一的讀寫者。它擁有 App Group 裡的 `touch-profiling/lock.json` 和 `touch-profiling/events.jsonl`。
3. 心跳鎖：「開始錄製」寫入 lock，`expires_at = now + 3.0 s`。App 只在 Sandbox 開著且 `scenePhase == .active` 時，每 1.2 秒更新 `heartbeat_at` 和 `expires_at`。按停止、關閉 Sandbox、或 `scenePhase != .active` 時，App 立刻刪除 lock。
4. 鍵盤閘門 `TouchProfilingRecordingGate.allows`：以下三個條件都成立才記錄：(a) `hasFullAccess`；(b) 不是密碼欄（`!isSecureInput`）；(c) lock 存在、`session_id` 不是空字串，而且 `now <= expires_at`。(a) 或 (b) 不成立時，鍵盤不讀 App Group 檔案。
5. 鍵盤只在提交字母鍵時（`commitResolvedZhuyinTouch` / `commitResolvedEnglishTouch`）記錄。一次寫一行 JSON：時間、注音或英文模式、按鍵、觸控座標、按鍵中心、鍵盤寬度。不記錄組字、候選字或輸入的文字。`events.jsonl` 上限 512 KB（約 3000 行），超過的點擊不寫入。鍵盤不載入額外模型，維持 Spec 053 的記憶體預算。
6. 讀取時，App 略過 `sid` 不符或寫到一半的行。開始、停止讀取後、清除、關閉 Sandbox 時，App 刪除 `events.jsonl`。
7. Sandbox 握法選單：`two_thumb`（雙手拇指）、`one_hand_right`（右手單手）、`one_hand_left`（左手單手）。握法寫入 JSON 的 `grip_mode` 和郵件內容。JSON `schema_version` 升為 2，並加上 `source: "system_keyboard"`。
7b. 打字習慣選單（在握法下方）：`blind`（幾乎盲打）、`semi_blind`（偶爾看鍵）、`look_at_keys`（常看鍵找字）、`custom`（自訂）。選 `custom` 時顯示輸入框「請輸入你的打字習慣（例如：單手看鍵＋語音混用）」。JSON 寫入 `typing_habit`，`custom` 時另寫 `typing_habit_custom`（去掉前後空白，空字串不寫）。郵件內文在握法下一行寫「打字習慣：幾乎盲打 (blind)」、「打字習慣：自訂：<文字> (custom)」或「打字習慣：（未填）」。沒有這兩個欄位的舊 JSON 仍可解碼，兩者為 nil。`schema_version` 維持 2。
7c. 要打的句子：預設「預設 3 句快測（推薦）」，內建 3 句（`TouchProfilingPresets.sentences`）：「今天天氣很好我們下午三點去捷運站附近喝咖啡」「我明天要跟朋友去宜蘭泡溫泉順便吃海鮮」「這個 API 的 delay 有點高先幫我測一下吧」。三句合起來用到大千注音 4 列鍵、聲調鍵和英文。點「第 1/3 句」到「第 3/3 句」會把該句填入「原意」。「自訂句子」模式顯示原本的自由輸入框；切到預設再切回來，使用者打的自訂句子仍保留。錄製中不能切換。
7d. 入口：首頁「手滑修正」頁的按鈕「測試觸控落點」（`openTouchProfilingSandboxButton`，Spec 066），不需要開發者模式。同一頁的說明包含「平常打字不記錄文字」和「只在測試區記錄」。
8. 錄製中「原意」欄位停用，避免汙染資料。錄製中如果還沒收到任何點擊，顯示一行提示：「請切換至 Taipo 鍵盤並確認已開啟「允許完整取用」」。
9. 統計：點擊數、WPM（每 5 鍵算 1 字）、dt 中位數、偏移平均／中位數／p90／最大值、每一列與左／中／右區的平均 dx/dy、Top 5 偏離最多的按鍵。熱圖用 `GboardKeyboardMetrics` 按記錄的鍵盤寬度畫出按鍵和紅點。
10. 報告：同一個 `TouchProfilingReportTemplate` 產生主旨和純文字內文，預覽畫面和郵件使用同一份字串。郵件用 `MFMailComposeViewController`，收件人 `support@taipo.dev`，附檔 MIME 類型 `application/json`。無法寄信時，改提供 `ShareLink`（JSON 檔案加報告文字）和「複製報告文字」。郵件畫面結束時（寄出、儲存草稿、取消或失敗），`TouchProfilingMailComposer` 經 `onFinish` 回報 `MFMailComposeResult`，`TouchProfilingMailState` 關閉郵件畫面，預覽畫面顯示一行結果：「已寄出，感謝回報！」「已儲存草稿，可以稍後到郵件 App 寄出。」「已取消，報告沒有寄出。」或「寄送失敗：<原因>」（`IOSTouchProfilingMailTests`）。
11. 模型標籤：`IOSKey2TextModelVariant.v4.displayTag == "v4.2"`。`rawValue`、資料夾名稱、`telemetryCode` 不變。`active_model` 和鍵盤狀態標籤都使用 `displayTag`。

## Acceptance

### Budget
- TP7: [measure] 鍵盤記憶體：不新增模型，維持 Spec 053 的 52 MB 上限（`IOSMemoryFlightRecorder`）。

### Observability
- TP8: [deploy] TestFlight `dev` 群組：在 LINE 打字不產生事件；在 Sandbox 測試框打字，計數會增加。

## iOS acceptance (xcodebuild)

這些測試在 `xcodebuild test -scheme Taipo`（`iOS/UnitTests/IOSTouchProfilingTests.swift`，測試名稱以 ID 開頭），不在 `swift test`，所以不列入 traceability 檢查。

- TP1: 有效 lock、`hasFullAccess`、非密碼欄 → 閘門允許；lock 過期、沒有 lock、沒有完整取用、密碼欄 → 閘門拒絕，而且沒有寫入任何行。
- TP2: 開始 → 心跳延長 `expires_at` → 刪除 lock 後 `activeLock == nil`；`events.jsonl` 寫到一半的行和其他 `sid` 的行在讀取時被略過；超過上限的行不寫入。
- TP3: 由事件算出的統計（WPM、dt 中位數、平均／中位數／p90／最大偏移、列與區、Top 5）符合手算值。
- TP4: 報告主旨與內文符合固定格式，包含握法、版本、模型 `v4.2`、使用者備註；JSON 有 `grip_mode`、`source`、`schema_version == 2`。
- TP5: `displayTag == "v4.2"`，而且打包的 `key_tokenizer.json` 宣告 `ios` token。
- TP9: `typing_habit` 與 `typing_habit_custom` 寫入 JSON 與郵件內文；非 `custom` 時不寫 `typing_habit_custom`；沒有這兩個欄位的舊 JSON 可解碼為 nil。
- TP10: 預設 3 句：預設模式填入第 1 句，點第 n 句填入該句，超出範圍不變；自訂模式從空白開始，切到預設再切回保留使用者文字。
- TP11: 原始碼守門：`openTouchProfilingSandboxButton` 在主 App 只出現一次，位在「手滑修正」頁，該頁不看開發者模式，並有隱私說明。
- TP6: 原始碼守門：`iOS/Keyboard/` 不含 `FileHandle`、`write(to:`、`touch_pt`、`top3_probs`，只呼叫 `TouchProfilingAppGroupBridge.recordKeyboardTap`，並傳入 `hasFullAccess` 和 `isSecureInput`。

## Non-goals

- 不自動上傳，也沒有伺服器端。
- 不記錄空白、退格、候選選擇等非字母鍵事件。
