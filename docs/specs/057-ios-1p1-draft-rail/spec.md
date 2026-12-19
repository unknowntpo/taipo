# Spec 057：iOS 1.1 改字區重構 Phase 2（草稿軌道、原地重打插槽）與 5 項 Gboard 試用開關

Status: Active (TestFlight)
Date: 2026-12-16
Traceability: enforced
Superseded in part by: Spec 061（原地重打插槽、打詞借字、改字後重解）
Builds on: Spec 056（改字核心 Phase 1）、Spec 051（iOS 點詞改字，本 spec 取代其 iOS 面板）、Spec 055（觸控落點分析）、Item #199

## Intent

iOS 1.0 的改字面板自己持有一份草稿。返回鍵盤時那份草稿被丟掉，改好的字也一起消失（OD1 丟字）。iOS 1.1 讓 `CompositionSession` 持有唯一可寫的草稿。畫面只讀投影，所有改字都走同一個寫回入口。

Owner 拍板的原型是 `taipo-ios-1p1-draft-anchor-prototype.html`。重點有兩個：

- 視覺錨點不跳動：草稿軌道永遠在同一個高度。
- 最小阻力：點一下字就換，找不到字就原地重打那一格。

同一個 TestFlight 也放 5 個 Gboard 風格的試用功能，每個都可以在設定頁關掉。

## Evidence

- Astra 稽核 2026-12-16（`audit-ios-1p1-core-6e4c21a-2026-12-16.md` 第 62–69 行）：單一真相源、版本驗證、重用 `beginRetype`、原地模式停用後綴吸收。
- Owner 2026-12-16 選定版面選項 1：全狀態固定 306 pt（36 pt 草稿軌道 ＋ 原本 270 pt）。
- 2026-12-16 Owner（Build `202612161024`）：重打插槽右側寫死 150 pt，3 個候選（「就正」「舊」「競爭」）時第一個被切成「尤正」；想要生僻單字「競」只能打「競爭」再整詞鑲回。因此候選列改依字寬配置，並加上打詞借字（Behavior 9）。
- 2026-12-16 Owner（Build `202612161024`）：「有人眼界了嗎」把「眼」改成「研」後，Behavior 3 把整句釘死，「界」不會接成「研究」。因此換字後重解後方使用者沒選過的段（Behavior 3）。
- 2026-12-16 實機（Build `202612161024`）：直接點草稿字難點中，點中也常不觸發；藍色 `✓` 只有 40 × 32 pt，太小難按。因此草稿句改為 UIKit 大熱區觸控列、「送出 ✓」加大並在逐字改字時隱藏 `EN`，另外加上空白鍵滑移選字（Behavior 7）。
- 2026-12-16 實機（iPhone 18,4、iOS 27.3、Build `202612160744`）：組字時頂軌預設顯示逐字草稿，有 4 個問題。看不到 `#2`／`#3`／`#4` 整句候選。不能點 `#1` 直接上字，要到右下角按「確認」。`↶` 在不能復原時也佔位。`⋯`／`A|` 只有 30 × 28 pt，`A|` 看不懂。因此組字預設改回整句候選列，右側放「改字」膠囊（Behavior 7）。
- 2026-12-16 實機（iPhone 18,4、iOS 27.3、Build `202612160637`）：Spotlight 的系統容器只給約 270–280 pt，優先權 1000 壓過鍵盤的 999。36 pt 軌道上半截被切掉約 20 pt，230 pt 鍵區被擠成 207.5 pt。閒置的 `• Taipo v5` 徽章列另外佔 40 pt。因此版面改為 270 pt 單一頂軌（Behavior 7）。

## Example

1. 打 `rup wu0 u4meeting`，Key2Text 給「今天意 meeting」。頂軌先顯示整句候選列，`#1` 是「今天意 meeting」。點右側「改字」，頂軌換成草稿「今天意 meeting」，每個字與 `meeting` 都可以點。
2. 點「意」。前後文變淡，「意」有藍框和指向下方的小三角。下方 230 pt 鍵區換成可捲動的同音字格（`u4` 超過 100 個字）。
3. 點「義」。字格收合回鍵盤，「義」閃一下綠色。輸入框顯示「今天義 meeting」。
4. 繼續打 `ji3`。「今天義 meeting」不變，後面接新字。

（第 5 步用另一句「今天有 meeting」。）
5. 點「有」→ 底部 `keyboard` 圖示 →「有」變成藍色插槽。打 `u.4`，頂軌右側的插槽候選出現「又」。點它，草稿變「今天又 meeting」。插槽換成兩個字的詞時，草稿把它拆成兩粒。

## Behavior

### 核心（`Sources/TaipoIME/`）

1. 切粒：`inlineDraft()` 把草稿切成粒。中文每字一粒（按鍵能對齊時各帶自己的按鍵）。英文單字、數字串、`v5` 這類英數詞整顆一粒。標點自成一粒且不可改。所有粒的「文字 ＋ 後接空白」接起來等於 `markedText`。讀取不改變組字。一個 Key2Text 片段同時含英文詞與中文字時（`有趣 i this is a good Exampen`），按鍵能對齊就拆成每個英文詞、每個中文字各一段：英文詞的按鍵就是它自己（不分大小寫），中文依音節切。這樣每一粒都帶自己的按鍵，都可以原地重打（2026-12-16 實機 Build `202612160744`：這種片段的 `keyboard` 圖示原本全部變灰）。按鍵對不齊的片段也能重打（Spec 060 RY1）。
2. 寫回入口：`applyInlineEdit(_:_:)` 是唯一寫回入口，操作為 `replace`、`delete`、`beginRetype`。它驗證組字版本（`draftRevision`）、粒的文字、所在片段、按鍵範圍與 Secure Input。不符時回 `.stale` 或 `.invalid`，組字完全不變。
3. 鎖定：改字成功後，畫面上每一段都被釘住（`isPinned`）。之後的按鍵只解碼新的尾段，絕不重猜已顯示的句子。刪除一粒時，連它的按鍵一起移除。
   - 使用者親自換掉（`replace`）或原地重打的粒標記為使用者鎖定（`isUserLocked`）；選過的分段候選（文字與原解碼不同）也算。之後任何重算都不會改動它們，也不會改動本次改字位置與它前面的所有段。
   - 換字（`replace`）或原地重打鑲回之後，新字的最後一個字可以和後面的字接成詞。後面這一段是使用者沒選過、每個字都是自己按鍵的字典讀音的連續中文單字粒，遇到使用者鎖定的粒、標點、非中文段、未完成尾段就停，最多 8 粒。解碼器的 `precedingText` 只用於個人詞庫，所以前文以按鍵帶入：解碼「新字讀音的按鍵 ＋ 這一段的按鍵」。只有當結果的第一個詞是新字加上後面的字（`研究`），而且分數高於所有「新字獨立成段」的結果（`研解了嗎`），才換掉那個詞涵蓋的粒，每粒保留自己的按鍵；這一段其餘的粒不動。例：「有人眼界了嗎」把「眼」換成「研」，「界」換成「究」，得到「有人研究了嗎」。把「眼」換成「演」時，「演技」要靠改鍵才成立，分數輸給「演解」，所以「界」不變。
   - Key2Text 從簡拼或打錯的按鍵猜出的字（`mup` → 「語音」）不是字典讀音，不重解。沒有更好的詞時，原字不變。按鍵一律不變。
   - Spec 059 放寬本條：按鍵是免聲調讀音或差一個大千鄰鍵時也重解；同一個 Key2Text 整段內、被換字後面的字也重解（Spec 059 Behavior 3）。
   - `undoInlineEdit()` 一次還原本次換字與連帶重解的段。
4. 版本與復原：每個按鍵、選擇、模型結果、改字、復原都會遞增 `draftRevision`。晚到的 Key2Text 結果帶著請求當時的版本（`insertGenerated(_:ifBuffer:ifRevision:)`），版本不同就不套用，即使按鍵相同。`undoInlineEdit()` 只還原最後一次改字，而且只在之後沒有任何變更時可用。
5. 原地重打插槽：`beginRetype` 重用 `CompositionSession` 既有的 `beginRetype`／`cancelRetype`／`finishRetype`。插槽只解碼插槽內的按鍵。原地模式停用 Feature 1A 後綴吸收，相鄰的重複字不會被吃掉。插槽內 Enter 與空白只做確認，不送出整句。
6. 防裸注音：確認時只接受已轉換的候選：不含注音符號的中文、詞典英文詞，或受保護的數字串。原始按鍵（`.literal` 字母）、未完成音節（`.partial`）與注音文候選都不接受。插槽空白時確認等於取消。有按鍵但沒有合格候選時回 `.invalid`，插槽保持開啟。`✕` 一定無損還原原字。插槽開啟時失焦或切換模式，合格的 `#1` 會留下，否則還原原字。

### iOS 介面（`iOS/Keyboard/`）

7. 版面：鍵盤固定 270 pt（`GboardKeyboardMetrics.totalHeight`）。最上方是單一 40 pt 頂軌（`InlineDraftAnchorBar`），下面是 230 pt 鍵區（5 排 38 pt 鍵、7 pt 行距）。頂軌在各狀態都在同一個高度，沒有第二條列。
   - 閒置：左側是可橫向捲動的常用標點（試用功能），右側依序是笑臉（試用功能）、麥克風（`voiceKey`）、`EN`／`注`。語音狀態文字、錯誤與「插入語音結果」出現時取代標點區。不顯示 Taipo 徽章與收起鍵盤圖示。
   - 組字（預設，整句候選）：左側是整句候選列（`#1`、`#2`、`#3`…），點任一格立刻確認整句上字。右側依序是 `arrow.uturn.backward`（只在可以復原時出現）、「改字」膠囊（44 × 32 pt，VoiceOver「進入逐字改字與原地重打」）與 `EN`／`注`。每次新組字都從整句候選開始（`InlineDraftCoordinator.railView`）。組字但沒有草稿粒時（例如英文組字），頂軌只有候選列與 `EN`／`注`。
   - 逐字改字（點「改字」後）：左側是自然連續的草稿句，未選中的字不包膠囊。草稿句是 UIKit 觸控列（`ReliableDraftGrainStrip`），沿用 Behavior 10 的抗晃動規則（Spec 051）：手指位移 ≤ 12 pt 算點擊，即使捲動手勢已取消該觸控。每個可改的中文字熱區至少 30 pt 寬，英文詞與多字元粒至少 38 pt 並隨字寬加寬，高度撐滿 40 pt 頂軌。不可改的標點停用。右側依序是 `arrow.uturn.backward`（只在可以復原時出現）與「整句」膠囊（44 × 32 pt，VoiceOver「回到整句候選列」），兩者間距 8 pt。Spec 060 CK1 拿掉了原本的藍色「送出 ✓」：送出草稿用右下角的「確認」。這個狀態與選字、重打一樣不顯示 `EN`／`注`。選字或重打結束後回到逐字草稿。
   - 空白鍵滑移：在注音頁、非 Secure Input、組字中，而且頂軌顯示逐字草稿或選字時，左右滑空白鍵改為在可改的粒之間步進（每 14 pt 一粒，跳過標點，到兩端停住），提示文字是「選要改的字」。沒有選中的粒時，往左從最後一個可改的粒開始，往右從第一個開始；尚未解碼的尾段不算，改從下一個可改的粒開始。每一步都走點粒的同一條開格流程（不會因為重選同一粒而收合）。滑動期間鍵盤留在字格下方，手指放開後才移除，所以同一次滑動可以連續步進。其他狀態維持「移動游標」。
   - 選字：草稿聚光燈，右側 `arrow.uturn.backward`（只在可以復原時出現）與 `chevron.down`。
   - 重打：左側是前後文與藍框插槽，右側是插槽的前 3 個合格候選。
   - Secure Input：鎖頭、「密碼欄位不顯示草稿」與 `EN`／`注`。
   - 語音面板佔滿 270 pt，不顯示頂軌。表情符號面板放在頂軌下的 230 pt。
   - 按鈕外框至少 32 × 32 pt，熱區至少 32 × 36 pt。文字對比至少 4.5:1。VoiceOver 標籤描述動作。
8. 選字格：點一粒，下方 230 pt 鍵區換成同音字格（字格區 182 pt ＋ 48 pt 圖示列）。中文 7 欄，英文 3 欄。全部候選都可捲動，沒有 24 格上限。英文詞另外列出 UIKit 離線 `UITextChecker`（`en_US`）的拼字建議，最多 5 個，一律小寫。建議來自 `guesses`，拼錯時再加上前 1–3 個字母以外的補全（`completions`），因為 `exampen` 的 `guesses` 沒有 `example`。全部依編輯距離（最多 3）排序，去掉原詞、重複、含空白或連字號的建議（`exam pen`）。全大寫的詞（`API`）不查。拼錯的詞先列拼字建議再列大小寫變化；拼對的詞先列大小寫變化再列拼字建議。`UITextChecker` 不需網路、不需完整取用、不加模型檔，只在第一次點英文粒時建立。中文粒不呼叫它。點候選立即生效並收合，那一粒短暫閃綠色。底部三顆純圖示按鈕，都有中文 VoiceOver 標籤：`keyboard`（原地重打）、`delete.left`（刪除這一格）、`chevron.down`（收合並保留已改字）。軌道與字格用不同底色，中間有 1 pt 分隔線。舊的 Spec 051 面板（`SegmentEditPanel`、`SegmentEditActionBar`、Spec 051 的「改字」膠囊）移除。Behavior 7 的「改字」膠囊是新的，只切換頂軌顯示。
9. 重打插槽畫面：插槽在軌道原位顯示藍框、閃爍游標與 `✕`（熱區 32 × 32 pt）。前後文柔暗，並自動捲到插槽。插槽的合格候選放在同一條頂軌的右側（最多 3 個）。候選列的寬度是 3 個膠囊的實際字寬加間距（最多 240 pt，超過時從第一個候選開始捲動），排版優先於左側前後文，所以第一個候選不會被裁切；前後文自動收縮。右下角 Return 顯示「鑲回」。
   - 打詞借字：點單字候選（例如「舊」）立刻鑲回並關閉插槽，與以前相同。點多字中文詞（例如「競爭」）時插槽不關閉，詞以文字留在插槽裡（`[ 競爭 | ✕ ]`，右側不顯示候選），輸入框也顯示這個詞。按鍵仍保留在組字裡，所以 `✕` 照樣無損還原。這時：
     - 「鑲回」、Return、空白：整個詞鑲回。
     - Backspace：刪掉詞的最後一字（「競爭」→「競」），再「鑲回」只鑲回「競」。留下的字用自己在打詞按鍵裡的音節當按鍵；切不開時用原粒的按鍵。
     - 字全部刪光後再按 Backspace 不動作，插槽保持空白，前後文不受影響；空插槽「鑲回」等於取消。
     - 繼續打注音：留住的詞被丟棄，插槽從新按鍵重新開始，照常只接受已轉換的候選。
   - 重打鑲回後（單字、整詞、借字都一樣），後方使用者沒選過的段依 Behavior 3 重解一次。

### 試用功能（`// EXP-TRIAL-1P1`，預設全開）

10. 設定：5 個開關存在 App Group（`ios.trial1p1.<feature>`），沒有值時當作開啟。主 App「試用功能」頁（Spec 066）可以逐一開關。（Spec 062 TG1 加了第 6 個「分段上字」，預設關閉。）
11. 閒置標點列與表情符號：沒有組字時，軌道顯示 `，。？！…～「」（）`，點一下直接輸入，右側笑臉切到表情符號面板。面板用系統字型與 `LazyVGrid`，分「最近使用」與表情、手勢、愛心、物件、動物、符號 6 類。「注」鍵切回注音。最近使用存在鍵盤自己的 `UserDefaults.standard`，不需要完整取用權限。
12. `?123`：在符號頁點常用中文標點（單一或成對）後，回到打開 `?123` 前的字母頁。數字與 ASCII 符號不回頁。長按 `，`／`。` 彈出的標點列，滑動每換一格輕震一次（`UISelectionFeedbackGenerator`）。
13. Return：沒有組字時依 `textDocumentProxy.returnKeyType` 顯示「搜尋／前往／傳送／完成／下一項」，其他類型顯示系統 return 圖示。組字中維持「確認」。
14. 刪除鍵左滑：在注音與英文鍵盤按住 Backspace 往左滑，超過 14 pt 後每 28 pt 多選一個詞，每多一個詞輕震一次。放開時刪除那幾個詞（英數詞整個、中文一字一詞，前面的空白與標點一起）。左滑一開始就停止連刪計時器。組字中不啟用。短按與長按連刪不變。

### 其他

15. 觸控落點分析的「打字習慣」預設未選擇（`nil`），報告寫「（未填）」。舊 JSON 仍可解碼。
16. 主頁入口改為「約 1 分鐘觸控落點測試（幫 Taipo 調更準）」。

### Key2Text 停頓候選

17. 停頓（打字暫停 0.12 s）的非同步解碼預設 `Beam = 2`（`IOSKey2TextSettings.defaultBeamSize`，設定頁可切回 `1`）。iOS 不打包 `SharedDecoderStepB4.mlmodelc`，所以 Beam 2 走逐步 batch=1 解碼，不載入額外模型。結果的前 2 句經 `insertGenerated(_:ifBuffer:ifRevision:)` 放進整句候選列的前兩格。Return、標點與 `✓` 上字前的同步補解碼維持 `beamSize: 1`、最多等 0.25 s。

## Acceptance

這些測試在 `swift test`（`Tests/TaipoIMETests/InlineDraftTests.swift`）。

- DR1: 「今天有 meeting」切成「今／天／有／meeting」，各帶 `rup `、`wu0 `、`u.3`、`meeting`；`0912345678` 與 `v5` 各為一粒；粒與分隔接起來等於 `markedText`；讀取前後組字不變。
- DR2: 換掉「天」只改那一粒並標記已改；版本遞增；同一個目標再用一次回 `.stale`；英文詞可換成 `Meeting`。
- DR3: 改字後再打 `ji3`，先前每一粒的文字與按鍵都不變；Enter 送出的文字以改後的句子開頭。
- DR4: 改字後，帶舊版本或只比按鍵的晚到模型結果都不套用；復原只有一步；改字後再按一個鍵就不能復原。
- 已移除 DR5：Spec 061 拿掉原地重打插槽與改字後重解（PK1：點選只改那一格）。
- 已移除 DR6：Spec 061 拿掉原地重打插槽與改字後重解（PK1：點選只改那一格）。
- DR7: 刪除「天」時連按鍵 `wu0 ` 一起移除；空白替換回 `.invalid`；Secure Input 開啟後改字回 `.invalid`，`inlineDraft()` 為 `nil`。
- DR16: Key2Text 給「今天有 i this is a good Exampen」（一個片段含多個英文詞）時，粒是「今／天／有／i／this／is／a／good／Exampen」，每粒帶自己的按鍵；`Exampen` 的按鍵是 `exampen`；點選 `example` 後變「今天有 i this is a good example」，其他粒與按鍵不變（Spec 061 拿掉原地重打）。
- 已移除 DR20：Spec 061 拿掉原地重打插槽與改字後重解（PK1：點選只改那一格）。
- 已移除 DR21：Spec 061 拿掉原地重打插槽與改字後重解（PK1：點選只改那一格）。

## iOS acceptance (xcodebuild)

這些測試在 `xcodebuild test -scheme Taipo`（`iOS/UnitTests`），不在 `swift test`，所以不列入 traceability 檢查。

- DR8: `GboardKeyboardMetrics.totalHeight == 270 == candidateBarHeight (40) + keyAreaHeight (230)`，且 `totalHeight <= 270`（iOS 27.3 Spotlight 實測上限）；5 排鍵 38 pt、行距 7 pt；鍵盤 view 的高度約束是 270；字格區 182 pt 至少露出 3 排（`IOSTrialDraftRailTests`、`IOSKeycapVisualLeadAndMetricsTests`、`IOSKeyboardLifecycleLeakTests`）。
- DR12: 真的 `KeyboardViewController` 放在只給 270 pt 的宿主容器（required 高度約束）裡：view 高度是 270，SwiftUI 內容的 fitting 高度不超過 270，不會被裁切（`IOSTrialDraftRailTests`）。
- DR9: 點「意」（`u4`）字格超過 100 格；點候選後收合、閃色、session 與 host 都顯示新字；再打字與 Enter 後仍保留。
- DR10: `meeting` 的字格前兩格是 `Meeting`、`MEETING`；再點同一粒會收合。
- 已移除 DR11：Spec 061 拿掉原地重打插槽。
- DR13: 組字從整句候選開始，沒有改字時不能復原；「改字」切到逐字草稿；選字後仍在逐字草稿；「整句」切回且保留已改字；上字後下一次組字回到整句候選；沒有草稿粒時「改字」不動作；預設 Beam 是 2（`IOSTrialDraftRailTests`、`IOSKeyboardHomingKeyTests`）。
- DR14: `exmaple` 與 `Exampen` 的拼字建議含 `example`、不含原詞，`API` 沒有建議；字格裡 `example` 排在 `Exmaple` 前，也有 `EXMAPLE`；中文粒不呼叫拼字檢查。
- DR15: 停頓的 Beam 2 結果「今天意」「今天亦」放進整句候選列的前兩格；點 `#2` 送出「今天亦」。
- DR17: 經由 coordinator，「今天有 i this is a good Exampen」點 `Exampen`：字格含 `example`；點選後 session 與 host 都是「今天有 i this is a good example」（`IOSTrialDraftRailTests`）。
- DR18: 草稿「今天，意」：空白鍵往左滑從「意」開始，下一步跳過「，」到「天」，到「今」停住；直接點「意」後往右滑停在「意」；點已開的粒仍收合；沒有選中時往右滑從「今」開始。真的鍵盤模型上，整句候選列滑空白鍵先切到逐字改字（Spec 060 SG3）；「改字」後滑空白鍵開啟最後一粒的字格，滑動期間鍵盤仍掛在字格下，放手後移除；英文頁不步進（`IOSTrialDraftRailTests`）。
- DR19: 逐字改字、選字、重打不顯示 `EN`；`↶` 與「整句」間距 ≥ 6 pt；中文粒熱區 ≥ 30 pt、英文與多字元粒 ≥ 38 pt，真的頂軌裡每粒高 40 pt；總高度 ≤ 270 pt（`IOSTrialDraftRailTests`）。
- 已移除 DR22：Spec 061 拿掉原地重打插槽與打詞借字。
- GT1: 5 個開關預設全開、可持久化、彼此獨立。
- GT2: 表情符號 6 類、最近使用去重且最多 28 個；面板依序切過「最近」與 6 類（含最大的 faces 90 顆）時，`phys_footprint` 增量峰值 ≤ 5 MB。2026-12-16 模擬器實測峰值 4.0 MB；對照組（同一個 SwiftUI `LazyVGrid`，emoji 換成純文字 "A"）3.4 MB，所以 emoji 字形本身約 0.6 MB，其餘是 SwiftUI 格子成本。原訂 2 MB 預算由協調者核准放寬為 5 MB。若 Owner 在 TestFlight 後決定讓表情面板轉正，改寫成 UIKit/Canvas 以壓回 2 MB 屬 Item #174。
- GT3: `?123` 回頁的標點集合；數字與 ASCII 不回頁；閒置標點列內容。
- GT4: Return 標題對應 `returnKeyType`；組字「確認」。
- GT5: 左滑距離換算詞數與刪除字數。
- TH1: 打字習慣預設 `nil`，匯出為 `nil`，報告寫「（未填）」（`IOSTouchProfilingTests`）。
- MN1: [manual] 實機 TestFlight：草稿軌道在 LINE、Threads、Safari 網址列各狀態都不跳動；深淺色模式下軌道與字格分得清楚。
- MN2: [manual] 實機 Spotlight（iOS 27.3）：頂軌完整不被切，5 排鍵維持 38 pt。
- MN3: [manual] 實機 TestFlight：點「改字」後，同一次空白鍵滑動能連續步進 3 粒以上（字格蓋上後手勢不中斷）；手指微晃 2–4 pt 點草稿字一定觸發；右下角「確認」單手好按（Spec 060 CK1）。

## Non-goals

- `?123` 鍵按住直接滑到符號再放開（滑選）不在這一版；這一版只做點選回頁。
- 符號頁的刪除鍵（SwiftUI `RepeatBackspaceKey`）沒有左滑整詞刪除。
- 不送 App Store 審查；試用功能依 TestFlight 結果畢業或移除（搜尋 `EXP-TRIAL-1P1`）。
- 270 pt 版本移除了開發者模式點徽章切換遙測膠囊的入口；遙測數字改在主 App 看。
