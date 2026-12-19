# Spec 066：iOS 主 App 設定頁改成分類首頁

Status: Draft
Date: 2026-12-18
Traceability: enforced
Builds on: Spec 050（開發者模式）、Spec 055（觸控落點測試）、Spec 061（UI/UX 規範）、ADR 007（Proposed）

## Intent

主 App 把試打、說明、開關和工程數字放在同一個長頁面，要捲很久才找得到一個設定。改成像 iOS「設定」：首頁 8 列，點進去才看細項。只搬位置和改文案，不新增功能，不改預設值，也不改 `UserDefaults` 鍵名。Owner 2026-12-18 核准草稿。排在 1.1 (6)，這一版只放設定頁。

## Evidence

- `iOS/App/TaipoApp.swift` 有 1,184 行，一般使用者看得到 8 個區塊，開發者模式再多 5 個。
- iOS 預設的次要文字色（`.secondary`）在淺色白底只有 3.44:1，低於 4.5:1。系統紅 3.55:1，系統藍 4.02:1。

## Example

想關掉震動：首頁「外觀與震動」→「按鍵震動」。以前要先捲過啟用步驟、試打區、14 句範例和觸控測試。

## Behavior

1. 首頁 8 列，順序固定：試打、啟用鍵盤｜外觀與震動、手滑修正、語音輸入、試用功能｜隱私與授權、版本。列的右邊顯示摘要：手滑修正「開／關」（條件見第 6 點）、語音輸入的模型狀態、試用功能「開 N 項」、版本與 build 號（讀 `Info.plist`）。最下面是「開發者／實驗功能」開關，預設關。打開後多一列「開發者選項」。
2. 每一類一個檔案，放在 `iOS/App/Settings/`。用原生 `NavigationStack`、`Form`、`Section`。單選項目推入下一頁；長清單用 `DisclosureGroup`。
3. 語音畫面（`VoiceSessionView`）在設定導覽的外層。使用者停在任何子頁時，語音畫面都會整頁取代設定。語音結束後的位置見下面的落點表，試打文字保留，語音結果接在文字後面。
4. 顏色用途固定在 `SettingsRows.swift`：`settingsAccent`、`settingsSecondaryText`、`settingsDestructive`、`settingsSwitchOn`。強調色只有 `settingsAccent`。綠色只表示開關已開。
5. 列高至少 52 pt。輔助字級下，右邊的摘要移到標題下面，不截斷。
6. 「自動救回按歪的鍵」不能用時停用，同一列寫出原因和恢復方法：沒有需要的模型，或 Key2Text 整句模型已關閉。首頁的「開／關」用同一個條件：「自動救回按歪的鍵」開著而且能用，或「適應雙拇指握姿」開著，才顯示「開」。
7. 語音畫面與觸控落點測試頁用同一組用途色。警告用 `settingsWarning`，錯誤與不可復原的動作用 `settingsDestructive`；白字的實心按鈕用 `settingsPrimaryButton`、`settingsRecordingButton`。熱圖上的紅點與橘圈是資料標記，維持原色。
8. 不可復原的操作先確認：重設個人握姿、刪除語音模型、觸控測試的「清除結果」、記憶體取樣的「清除紀錄」。四處共用 `ConfirmedButton`。例外：「試打」的「清除」直接清，因為那是練習文字。麥克風沒有權限時，首頁、試打、語音輸入三頁都有「前往設定」。
9. 開始錄音前先檢查離線語音模型。沒有模型時不要求麥克風、不錄音、不進入待命，直接打開「語音輸入」頁，寫出原因並提供下載。下載完提示消失；使用者再按一次語音鍵，流程和以前相同。模型檔案不見時也一樣，「語音輸入」頁改回「未下載」並提供下載；下載中與下載失敗的狀態不變。
    - 刪除模型先確認。正在錄音或辨識時，說明這段錄音會捨棄；待命中時，說明待命會結束。「取消」全部保留。「刪除」捨棄錄音、結束待命，晚到的辨識結果也不會上字。
10. 「停止」與「取消」不會被蓋住：錄音開始時，「測試觸控落點」全螢幕與待命中打開的設定都收起來。從鍵盤原地開始的錄音，回到 App 時也一樣。
11. 只有語音網址會捲動到提示。語音待命結束後直接顯示設定，沒有「回到語音畫面」。
12. 「分段上字」的說明是「點前段詞先鎖住，選到最後一個字就整句送出」，和 Spec 062 的 LK5、CX3 一致。
13. 「試打」的語音結果接在文字後面。只有在辨識中或結果還沒上字時，開始編輯才把游標移到文字尾端，每段語音一次，離開「試打」再進來也不重算。沒有語音結果時，游標留在使用者點的位置。
14. 關閉「開發者／實驗功能」只隱藏選項，已套用的設定保留。首頁在開關下方寫明。

### 按下語音鍵之後

鍵盤打開語音網址後，主 App 依這個順序檢查。第一個不符合的條件決定落點，後面的步驟不執行。

1. App 在前景嗎？不在：不錄音，顯示「在鍵盤再按一次語音鍵」。
2. 離線語音模型下載好了嗎？沒有：結束待命，打開「語音輸入」頁。這時還沒有詢問麥克風。
3. 有麥克風權限嗎？沒有：顯示原因與「前往設定」。第一次使用時，系統在這一步詢問權限。
4. 開始錄音，顯示語音畫面。「跨 App 語音待命」開著時，同時開始 10 分鐘待命。

待命中再按語音鍵時，鍵盤不打開網址，直接在原 App 錄音。主 App 仍先檢查模型；模型不見了就不錄音並結束待命，下一次按語音鍵會打開「語音輸入」頁。

沒有模型時，使用者的路徑是：按語音鍵 →「語音輸入」頁 →「下載模型」→ 提示消失 → 自己回到原 App → 再按一次語音鍵。下載完不會自動開始錄音，也不會自動跳回原 App。離開這一頁，下載仍繼續；可以隨時按「取消下載」。

### 入口與落點

| 入口 | 落點 |
|---|---|
| 從主畫面打開 App | 首頁；上次停在子頁而且 App 還活著時，停在原頁 |
| 鍵盤語音鍵 `taipo://voice/start?session=…` | 語音畫面。底下的設定先回到首頁；原本在「試打」就留在「試打」 |
| 同上，「測試觸控落點」全螢幕開著 | 關掉觸控測試，顯示語音畫面 |
| 同上，沒有離線語音模型 | 「語音輸入」頁：原因「先下載離線語音模型」與「下載模型」。不要求麥克風、不錄音、不待命。返回是首頁；原本在「試打」就返回「試打」。這兩頁也有原因與「前往下載」 |
| 同上，麥克風沒有權限 | 首頁（或「試打」）的提示，附原因與「前往設定」。頁面原本捲到下面時，自動捲到提示 |
| 同上，系統不准在背景開始錄音 | 首頁（或「試打」）的文字「在鍵盤再按一次語音鍵」，沒有按鈕 |
| 語音待命中打開 App | 語音畫面；「查看設定」回到設定，設定裡有「回到語音畫面」。切到背景再回來，停在原頁 |
| 待命中從鍵盤原地錄音，再打開 App | 語音畫面，有「停止」與「取消」 |
| 語音待命結束 | 設定。底下原本的頁還在，沒有「回到語音畫面」 |
| 鍵盤的背景指令（待命中再按語音鍵、停止、取消） | 不跳 App |
| 觸控落點測試 | 「手滑修正」→「測試觸控落點」，全螢幕 |
| 系統設定、隱私權政策 | 離開 App；回來時停在原頁 |
| 其他網址 | 不改變畫面 |

鍵盤沒有導向設定子頁的網址，只有上面的語音網址。主 App 沒有偵測鍵盤是否啟用的程式，只有兩步驟說明；本規格不新增偵測。

### 設定對照表

「程式名稱」是 `accessibilityIdentifier`、`$model.` 綁定或畫面文字。測試 HP1 逐列檢查檔案裡真的有這個名稱。

| 項目 | 程式名稱 | 原本的區塊 | 現在的頁 | 檔案 |
|---|---|---|---|---|
| 回到語音畫面 | `voiceBackToSession` | 最上方 | 首頁、試打 | `iOS/App/Settings/VoiceNoticeSection.swift` |
| 缺少語音模型「前往下載」（新增） | `voiceNeedsModel` `openVoicePageButton` | 無 | 首頁、試打；語音輸入只有原因，下載按鈕在同一頁 | `iOS/App/Settings/VoiceNoticeSection.swift` |
| 麥克風未開啟「前往設定」 | `openMicSettingsButton` | 最上方 | 首頁、試打、語音輸入 | `iOS/App/Settings/VoiceNoticeSection.swift` |
| 語音狀態 | `voiceStatus` | 語音狀態 | 首頁與試打（有問題時）、語音輸入 | `iOS/App/Settings/VoiceNoticeSection.swift` |
| 前往系統設定 | `openSystemSettingsButton` | 啟用 Taipo 鍵盤 | 啟用鍵盤 | `iOS/App/Settings/KeyboardSetupPage.swift` |
| 新增鍵盤步驟 | `新增 Taipo 鍵盤` | 啟用 Taipo 鍵盤 | 啟用鍵盤 | `iOS/App/Settings/KeyboardSetupPage.swift` |
| 完整取用步驟 | `開啟「允許完整取用」` | 啟用 Taipo 鍵盤 | 啟用鍵盤 | `iOS/App/Settings/KeyboardSetupPage.swift` |
| 本地 AI 說明 | `本地 AI 在 iPhone 上執行，不上傳` | 啟用 Taipo 鍵盤 | 啟用鍵盤 | `iOS/App/Settings/KeyboardSetupPage.swift` |
| 試打框 | `tryField` | 試打體驗區 | 試打 | `iOS/App/Settings/TryOutPage.swift` |
| 清除 | `清除` | 試打體驗區 | 試打 | `iOS/App/Settings/TryOutPage.swift` |
| 字數 | `字數：` | 試打體驗區 | 試打 | `iOS/App/Settings/TryOutPage.swift` |
| 14 句範例與說明 | `全部範例` | 試打體驗區 | 試打（3 句直接顯示，14 句在「全部範例」） | `iOS/App/Settings/TryOutPage.swift` |
| 鍵帽顯示 | `keycapLegendModePicker` `$model.keycapLegendMode` | 鍵盤手感與顯示 | 外觀與震動 | `iOS/App/Settings/LookAndFeelPage.swift` |
| 按鍵震動 | `$model.hapticsEnabled` | 鍵盤手感與顯示 | 外觀與震動 | `iOS/App/Settings/LookAndFeelPage.swift` |
| 定位鍵加強震動 | `homingHapticsToggle` `$model.homingHapticsEnabled` | 鍵盤手感與顯示 | 外觀與震動 | `iOS/App/Settings/LookAndFeelPage.swift` |
| 自動救回按歪的鍵（原「AI 手滑容錯」） | `tryoutSoftKeyMixToggle` `$model.softKeyMixEnabled` | 試打體驗區 | 手滑修正 | `iOS/App/Settings/SlipCorrectionPage.swift` |
| 適應雙拇指握姿 | `gripCalibrationToggle` `$model.gripCalibrationEnabled` | 鍵盤手感與顯示 | 手滑修正 | `iOS/App/Settings/SlipCorrectionPage.swift` |
| 校準方式 | `spatialCalibrationVariantPicker` `$model.spatialCalibrationVariant` | 鍵盤手感與顯示 | 手滑修正 | `iOS/App/Settings/SlipCorrectionPage.swift` |
| 測試觸控落點 | `openTouchProfilingSandboxButton` | 幫 Taipo 調更準 | 手滑修正 | `iOS/App/Settings/SlipCorrectionPage.swift` |
| 重設個人握姿 | `resetGripCalibrationButton` | 鍵盤手感與顯示 | 手滑修正 | `iOS/App/Settings/SlipCorrectionPage.swift` |
| 下載／重新下載模型 | `qwen3DownloadButton` | 本地語音輸入 | 語音輸入 | `iOS/App/Settings/VoiceInputPage.swift` |
| 取消下載 | `qwen3CancelDownloadButton` | 本地語音輸入 | 語音輸入 | `iOS/App/Settings/VoiceInputPage.swift` |
| 模型已就緒與大小 | `qwen3ModelReadyLabel` | 本地語音輸入 | 語音輸入 | `iOS/App/Settings/VoiceInputPage.swift` |
| 刪除模型 | `qwen3DeleteButton` | 本地語音輸入 | 語音輸入 | `iOS/App/Settings/VoiceInputPage.swift` |
| 跨 App 語音待命 | `s2Toggle` `$model.s2Enabled` | 語音輸入 | 語音輸入 | `iOS/App/Settings/VoiceInputPage.swift` |
| 全部試用開關（「分段上字」在前，其餘依共用清單自動產生） | `trial-` | 試用功能（實驗） | 試用功能 | `iOS/App/Settings/TrialFeaturesPage.swift` |
| 隱私權政策 | `privacyPolicyLink` | 隱私與授權 | 隱私與授權 | `iOS/App/Settings/PrivacyPage.swift` |
| 第三方開源授權 | `thirdPartyNoticesButton` `thirdPartyNoticesContent` | 隱私與授權 | 隱私與授權 | `iOS/App/Settings/PrivacyPage.swift` |
| 原始碼與模型授權說明 | `App 原始碼採用 Apache-2.0` | 隱私與授權 | 隱私與授權 | `iOS/App/Settings/PrivacyPage.swift` |
| 版本與 commit | `versionFooter` | 頁尾 | 首頁「版本」 | `iOS/App/Settings/SettingsHomePage.swift` |
| 開發者／實驗功能 | `developerModeToggle` `$model.developerModeEnabled` | 開發者／實驗功能 | 首頁 | `iOS/App/Settings/SettingsHomePage.swift` |
| 英文小字顏色 | `englishLegendStylePicker` `$model.englishLegendStyle` | 鍵盤手感與顯示（開發者） | 開發者選項 | `iOS/App/Settings/DeveloperPage.swift` |
| 注音鍵排列 | `zhuyinLayoutAlignmentPicker` `$model.zhuyinLayoutAlignment` | 鍵盤手感與顯示（開發者） | 開發者選項 | `iOS/App/Settings/DeveloperPage.swift` |
| 滑移速度 | `glideSpeedModePicker` | 空白鍵手感 | 開發者選項→空白鍵手感 | `iOS/App/SpacebarFeelSection.swift` |
| 滑移震動與說明 | `glideHapticStylePicker` `glideHapticNote` | 空白鍵手感 | 開發者選項→空白鍵手感 | `iOS/App/SpacebarFeelSection.swift` |
| 防連震 | `glideHapticCooldownToggle` | 空白鍵手感 | 開發者選項→空白鍵手感 | `iOS/App/SpacebarFeelSection.swift` |
| 組字中滑空白鍵 | `composingGlideBehaviorPicker` | 空白鍵手感 | 開發者選項→空白鍵手感 | `iOS/App/SpacebarFeelSection.swift` |
| 試震條與歸零 | `hapticTryOutStrip` `hapticTryOutReset` | 空白鍵手感 | 開發者選項→空白鍵手感 | `iOS/App/SpacebarFeelSection.swift` |
| Key2Text 整句模型 | `key2TextToggle` `$model.key2TextEnabled` | 開發者模式 | 開發者選項 | `iOS/App/Settings/DeveloperPage.swift` |
| 英文鍵盤容錯 | `enKey2TextToggle` `$model.enKey2TextEnabled` | 開發者模式 | 開發者選項 | `iOS/App/Settings/DeveloperPage.swift` |
| 候選搜尋寬度 | `$model.key2TextBeamSize` | 開發者模式 | 開發者選項 | `iOS/App/Settings/DeveloperPage.swift` |
| 整句模型版本（只有內建兩個模型時） | `modelVariantPicker` `$model.modelVariant` | 開發者模式 | 開發者選項 | `iOS/App/Settings/DeveloperPage.swift` |
| 目前載入模型 | `activeModelVariantLabel` | 開發者模式 | 開發者選項→引擎狀態 | `iOS/App/Settings/EngineStatusPage.swift` |
| 軟鍵混合狀態 | `softKeyMixStatus` | 開發者模式 | 開發者選項→引擎狀態 | `iOS/App/Settings/EngineStatusPage.swift` |
| 內建模型大小 | `內建模型` | 開發者模式 | 開發者選項→引擎狀態 | `iOS/App/Settings/EngineStatusPage.swift` |
| 鍵盤引擎狀態 | `鍵盤引擎狀態` | 開發者模式 | 開發者選項→引擎狀態 | `iOS/App/Settings/EngineStatusPage.swift` |
| 軟鍵數 | `softKeyCountLabel` | 開發者模式 | 開發者選項→引擎狀態 | `iOS/App/Settings/EngineStatusPage.swift` |
| 最近推論延遲 | `最近推論延遲` | 開發者模式 | 開發者選項→引擎狀態 | `iOS/App/Settings/EngineStatusPage.swift` |
| 鍵盤記憶體 | `鍵盤記憶體` | 開發者模式 | 開發者選項→引擎狀態 | `iOS/App/Settings/EngineStatusPage.swift` |
| 除錯紀錄與主 App 記憶體 | `model.debugLines` `model.footprint` | 除錯 | 開發者選項→引擎狀態 | `iOS/App/Settings/EngineStatusPage.swift` |
| 兩種校準的數字與說明 | `spatialTelemetryRow-` | 鍵盤手感與顯示 | 開發者選項→校準統計 | `iOS/App/Settings/CalibrationStatsPage.swift` |
| 記憶體取樣紀錄 | `flightRecorderPeakLabel` `flightRecorderPidChangesLabel` `flightRecorderPreviousEndLabel` | 記憶體取樣紀錄 | 開發者選項→記憶體取樣紀錄 | `iOS/App/Settings/MemoryFlightRecorderPage.swift` |
| 複製、重新整理、清除紀錄 | `copyFlightRecorderReportButton` `reloadFlightRecorderButton` `clearFlightRecorderButton` | 記憶體取樣紀錄 | 開發者選項→記憶體取樣紀錄 | `iOS/App/Settings/MemoryFlightRecorderPage.swift` |
| UI 測試按鈕（只在測試 App） | `TestSupportSection` | 開發者模式 | 開發者選項 | `iOS/App/Settings/DeveloperPage.swift` |

刪掉的文字，不影響設定：「上下捲動瀏覽」（範例不再是內嵌捲動區）、頁尾橘色「開發者模式」標籤（開關就在同一頁）、授權頁的「完成」按鈕（改用返回）。

可見性改變只有一項：兩種校準的數字原本人人看得到，現在只在「開發者選項」。

## iOS acceptance (xcodebuild)

這些測試在 `xcodebuild test -scheme Taipo`（`iOS/UnitTests`），不在 `swift test`，所以不列入 traceability 檢查。`IOSSettingsMapTests` 與 `IOSSettingsStateTests` 不需要模擬器，可以用 `scripts/ios/settings-mac-tests.sh` 在 Mac 上跑。錄音前的模型檢查與待命結束的狀態在共用程式裡，由 Spec 037 的 IV66 到 IV68 驗收（`swift test`）。

- HP1: 對照表涵蓋改版前的每個識別碼與綁定，表上的檔案真的有它（`IOSSettingsMapTests`）。
- HP2: 空的 App Group 下，每個設定的預設值和改版前相同；改變設定寫進原本的鍵（`IOSSettingsCategoriesTests`）。
- HP3: 語音網址的落點；其他網址不改變畫面，也不捲動（`IOSSettingsStateTests`）。
- HP4: 用途色在系統的列底與頁底上，文字與按鈕白字 ≥ 4.5:1、開關 ≥ 3:1，淺色與深色都實算（`IOSSettingsCategoriesTests`）。
- HP5: 首頁 8 列的順序與文字；試用功能第一個是「分段上字」，涵蓋全部試用功能各一次（`IOSSettingsCategoriesTests`）。
- HP6: 文案與樣式守門：只用「」，不用「您、點擊、共用容器」，中英文之間留半形空格，不截斷文字，不直接用系統次要色與橘、紅（`IOSSettingsMapTests`）。
- HP7: 重設個人握姿、刪除模型、清除結果、清除紀錄都有確認對話框；麥克風提示的「前往設定」真的打開系統設定，缺模型提示的「前往下載」通到「語音輸入」；觸控測試入口只有一個，不受開發者模式限制（`IOSSettingsMapTests`）。
- HP10: 主 App 全部檔案的文字都用用途色，沒有系統次要色、橘、紅或預設標題色（`IOSSettingsMapTests`）。
- HP11: 「自動救回按歪的鍵」停用時寫出原因與恢復方法（`IOSSettingsStateTests`）。
- HP12: 沒有離線語音模型時，語音網址通到「語音輸入」，不要求麥克風、不錄音、不待命；下載完可以錄音；刪除模型結束錄音與待命（`IOSSettingsStateTests`、`IOSSettingsCategoriesTests`）。
- HP13: 錄音開始時，觸控測試與待命中的設定都收起來（`IOSSettingsStateTests`）。
- HP14: 首頁「手滑修正」的「開／關」等於鍵盤實際生效的條件（`IOSSettingsStateTests`）。
- HP15: 主 App 沒有按了沒反應的空按鈕（`IOSSettingsMapTests`）。
- HP16: 模型就緒後少了檔案或驗證標記，按語音鍵（網址或待命中原地）後「語音輸入」頁變回「未下載」；下載中與下載失敗的狀態保留（`IOSSettingsCategoriesTests`）。
- HP17: 「試打」的游標只為還沒上字的語音結果移到尾端，每段一次；沒有語音結果時不動（`IOSSettingsStateTests`、`IOSSettingsCategoriesTests`；真的點在開頭與中間：`TaipoUITests` 的 test9e、test9g、test9i）。
- HP18: 刪除模型的說明寫出會捨棄的錄音與會結束的待命；取消全部保留，刪除後出現下載按鈕（`IOSSettingsStateTests`、`TaipoUITests` 的 test9h）。晚到的辨識結果由 Spec 037 的 IV68 驗收。
- HP8: [manual] 每頁淺色、深色、200% 字級截圖；每一列可以進去再回來（`scripts/ios/settings-shots.sh`、`SettingsWalkTests`）。也包含沒下載模型時按語音鍵的畫面（`no-model-voice`，返回後是 `no-model-home`、`no-model-tryout`）。語音畫面蓋過子頁、試打文字保留、沒有模型的落點、錄音控制不被蓋住，在 `TaipoUITests` 的 test7 到 test9i。
- HP9: [manual] 實機 VoiceOver 唸法。

## Non-goals

- 不改鍵盤 Extension 與 `iOS/Shared/`。`Sources/` 只改 `TaipoVoiceIPC/AppVoice.swift`：錄音前檢查模型，待命結束時清除返回狀態，刪除模型時捨棄錄音與辨識中的結果。
- 已下載模型時，語音流程不變，包含 10 分鐘內原地直接錄。觸控落點測試頁只統一顏色，並修正對齊、截斷與按鈕大小。
- 不新增鍵盤啟用偵測，也不新增導向設定子頁的網址。

## 待辦（1.1 (6) 不做）

- 模型檔案在但載入失敗時，提示仍是「先下載離線語音模型」。改成重試或重新下載。
- 待命後重新建立設定頁時，第二層以下的頁面（例如「空白鍵手感」裡的選項頁）會退一層。
- 取消下載後立刻重新下載，舊的下載工作可能覆蓋新的狀態。
- 「引擎狀態」與「校準統計」把已選的設定寫成生效中。改成「已選擇」，或寫出停用原因。
- 沒有新的語音網址時，語音狀態改變也會捲到提示。限定為這次的語音網址。
- 觸控測試的模型標籤用半透明底色，對比還沒有納入 HP4 的計算。
- 刪除模型後，已捨棄的辨識還沒結束時，「試打」的游標仍會移到尾端一次。排除已捨棄的辨識，移動前再檢查同一段是否仍有效。
- 「試打」的語音結果只在第一次開始編輯時保證接在尾端。移動後使用者再點中間，結果會插在那裡。
- 首頁寫「關閉只會隱藏選項」，但關閉也會停止記憶體取樣與用量顯示。
- 試用功能寫「長按標點滑動時會震動」，但「按鍵震動」關閉時不會震動。
- 刪除模型的確認視窗開著時，錄音狀態改變不會重新詢問。補測試。
