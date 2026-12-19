# Spec 061：iOS 1.1 第一性原理極簡選字框、空白鍵手感試用與 UI/UX 規範

Status: Draft
Date: 2026-12-17
Traceability: enforced
Builds on: Spec 057（草稿列）、Spec 059（英文補全 EW1）、Spec 060（空白鍵滑移 SG1–SG4、CK1、WG1）、ADR 007（Proposed）

## Intent

Owner 2026-12-17 拍板「職責分離」：

1. iOS 宿主輸入框（`UITextInput`）加上空白鍵滑移游標，負責所有文字編輯器行為：任意字縫插字、打錯音重打、跨界修改。
2. Taipo 選字框只做「組字當下握有注音按鍵才做得到的事」：Top-4 整句一點上字、逐字展開全部同音字與英文拼字、刪一格、顯眼的 `[↩ 復原]`。

所以拆掉原地重打插槽（Spec 057 Behavior 5、6、9，Spec 060 RY1–RY3）與改字後重解（Spec 057 Behavior 3 的重解、Spec 059 IR1–IR3）。點第 `i` 格只改第 `i` 格。

同時收進 UI/UX 設計師的實機回饋（#32、#34）、空白鍵手感試用開關，以及主 App 文案與無障礙整理（ADR 007）。

## Evidence

- 實機回饋：改一個字後面的字跟著變（「卡利」改字後連帶變「咖哩」類的意外），使用者無法預期。
- 原地重打插槽讓 `CompositionSession` 多出約 430 行狀態（`InlineSlice`、打詞借字、插槽閘門），而宿主輸入框本來就能重打。
- 回饋 #32：「請先打開 Taipo App 下載離線語音模型」頂軌提示關不掉。
- 回饋 #34：深色鍵帽英文副標籤粗體、深色鍵帽太亮。
- 第 5 章標本（刪除與復原）：選字格底排正中央的 `[⌫]` 容易誤觸；刪完後淡灰小 `↩` 看不見。

## Example

- 「有人眼界了嗎」（按鍵 `u.3bp6u03ru,4xk7a87`）點「眼」選「研」：得到「有人研界了嗎」。「界」不變，每粒按鍵不變。要「究」就自己點「界」選「究」。
- 刪掉一格後，頂軌右側立刻出現 `[↩ 復原]` 文字膠囊；點一下還原。

## Behavior

### 核心（`Sources/TaipoIME/`）

1. 點選只改那一格（PK1）：`applyInlineEdit(_:_:)` 只剩 `replace` 與 `delete`。`replace` 只改目標粒的字元；前後任何粒（同一段的其他字也一樣）都不重新解碼。按鍵不變，`undoInlineEdit()` 一步還原。「分段上字」開著時改由 Spec 062 LK7 處理：選字後會重算右邊沒選過的字。macOS 的分段重打（`beginRetype(at:)`／`finishRetype`／`cancelRetype`，M1-2）不受影響。

### iOS 鍵盤三態（`iOS/Keyboard/`）

2. 三態頂軌（RL1）：
   - 閒置：常用標點（試用）、表情、純 `mic.fill` 語音鍵、`EN`／`注`。
   - 組字：Top-4 整句候選（點一下上字）、`[↩ 復原]`（只在可復原時）、「改字」、`EN`／`注`。（Spec 062 CX1 起「改字」換成 `⌄`，逐字的「整句」換成 `⌃`。）英文即時補全（Spec 059 EW1、Spec 060 WG1）不變。
   - 逐字：草稿粒（`ReliableDraftGrainStrip`，點任一粒展開選字格）、`[↩ 復原]`、「整句」。session 沒有整句候選時（改字後草稿被釘住，要再打字才有）「整句」隱藏。逐字不顯示 `EN`。
3. `[↩ 復原]`（PK2）：`arrow.uturn.backward` 加「復原」的文字膠囊，未改字、未刪字前隱藏。文字與膠囊底色在淺色、深色都 ≥ 4.5:1（實算）。
4. 選字格底排（PK3）：中央拇指熱區留空。右側是 `chevron.down`（收合，保留已改字）與靜音灰、無底框的 `delete.left`；`delete.left` 在最右邊緣，兩者相隔 24 pt。熱區：收合 56 × 48 pt、刪除 48 × 48 pt。VoiceOver：「收合回鍵盤，保留已改的字」「刪除這一格」。沒有 `keyboard` 重打鍵。
5. 空白選字頁（PK4）：沒有同音字時顯示「沒有其他同音字。先按「確認」上字，再滑空白鍵修正」，用 `secondaryText`（≥ 4.5:1）。沒有重打按鈕。

### 空白鍵手感試用（App Group `IOSKey2TextSettings`）

6. 速度（GL1）：`fixed14`（門檻 14 pt、每 14 pt 一步）、`fixed9`（門檻 12 pt、每 9 pt 一步）、`accelerated`（預設；門檻 12 pt；≤ 150 pt/s 每 10 pt 一步，≥ 900 pt/s 每 5 pt 一步，中間線性；手指停在鍵盤左右 20 pt 內時每 100 ms 推一步，放開或離開邊緣就停）。數學在 `SpacebarGlideStepper`。
7. 震動（GL2）：`rigidSoft`（`.rigid` 0.45）、`softFirm`（`.soft` 0.85）、`mediumFirm`（預設，`.medium` 0.65；2026-12-18 由 `softFirm` 改來，手動選過的值保留）、`selection`（`UISelectionFeedbackGenerator`）。鍵盤不建立 `CHHapticEngine`。
8. 冷卻（GL3）：預設開，兩次步進震動至少相隔 30 ms（`GlideHapticThrottle`）。
9. 組字中滑空白鍵（GL4）：`openPicker`（預設，Spec 060 SG3）或 `previewFocusOnly`：只切到逐字頂軌並移動高亮，選字格不打開；點高亮的粒或再按一下空白鍵才打開。
10. 主 App 開發者區有這 4 個設定，以及試震條（HT1）：模擬空白鍵滑條，即時計數，震動用「滑移震動」目前選的手感。手感只在「滑移震動」選，下面有說明「滑空白鍵移動游標時，每移一格震一下」。

### 鍵盤細節

11. 語音提示可關（BN1）：錯誤與提示橫幅右側有 `✕`（熱區 32 × 36 pt），4 秒後自動消失，打下一個鍵也會清除。錄音中、「辨識中…」、「插入語音結果」不自動消失。「語音無法使用（共用容器）」改成「語音暫時無法使用，重新打開 Taipo App 再試」。
12. 語音鍵（VK1）：只有 `mic.fill`（錄音中 `stop.fill`），46 × 34 pt，VoiceOver「語音輸入」／「停止語音輸入」，識別碼 `voiceKey`。
13. 深色鍵帽（KC1）：字鍵 `#3C3C3F`（原 `#545456`），功能鍵 `#2C2C2E`。
14. 英文副標籤（KC2）：新預設 `systemBlue`：深色 `#5CB0FF`、淺色 `#1A73E8`，字重 `.regular`，無文字陰影。「增加對比」時深色 `#8FCBFF`、淺色 `#0B57D0`。四種組合在鍵帽上都 ≥ 4.5:1（實算）。

### 主 App 與文件

15. 主 App 文案（UX1）：依 ADR 007。`TaipoApp.swift` 不含 `『』`、「共用容器」；外部人員的名字由公開同步檢查擋下（Spec 019 Behavior 5），公開測試不寫出任何可還原的形式；語音引導用 `mic.fill` 圖示加「語音鍵」。「重設個人握姿」用確認對話框（`[取消]` `[重設]`）。麥克風被拒時有 `[前往設定]`。試打範例分類膠囊在輔助字級下改直排（Spec 066 起改成說明文字）。語音待命畫面尊重安全區，錄音中隱藏「啟用鍵盤」步驟，「結束語音待命」降為低調小字。

## Acceptance

這些測試在 `swift test`（`Tests/TaipoIMETests/InlinePickOnlyTests.swift`）。

### Behavior
- PK1: 「有人眼界了嗎」眼→研 得「有人研界了嗎」，每粒按鍵不變，Enter 送出「有人研界了嗎」，一次復原還原文字與按鍵；一段 Key2Text（`u.bpu0rxka`）言→研 得「有人研戒了嗎」；鄰鍵與免聲調按鍵時「戒」也不變。

## iOS acceptance (xcodebuild)

這些測試在 `xcodebuild test -scheme Taipo`（`iOS/UnitTests`），不在 `swift test`，所以不列入 traceability 檢查。

- RL1: 頂軌三態：沒有重打列；逐字（含選字格開著與只移焦點）都是同一列，不顯示 `EN`（`IOSTrialDraftRailTests`）。
- PK2: `[↩ 復原]` 只在可復原時出現；淺色、深色文字對比 ≥ 4.5:1（`IOSUIUXGuardTests`）。
- PK3: 底排熱區 ≥ 24 pt，刪除與收合相隔 24 pt（`IOSUIUXGuardTests`）。
- PK4: 空白選字頁提示含「確認」、不含「重打」；`secondaryText` ≥ 4.5:1（`IOSUIUXGuardTests`）。
- GL1: 3 種速度的門檻與步距；加速模式快甩 150 pt 走 ≥ 25 步；邊緣 20 pt 推進方向（`IOSGlideTuningTests`）。
- GL2: 4 種震動預設 `mediumFirm`、可持久化、手動選過的值不受新預設影響（`IOSGlideTuningTests`）。
- GL3: 冷卻開時 30 ms 內只震一次，關時每次都震（`IOSGlideTuningTests`）。
- GL4: `previewFocusOnly` 滑空白鍵只移焦點不開選字格，點焦點粒才開（`IOSTrialDraftRailTests`）。
- BN1: 錯誤提示可關、打字清除；錄音與「插入語音結果」不可關（`IOSUIUXGuardTests`）。
- VK1: 語音鍵 VoiceOver 與尺寸（`IOSUIUXGuardTests`）。
- KC1: 深色鍵帽 `#3C3C3F`（`IOSUIUXGuardTests`）。
- KC2: 英文副標籤 `.regular`；四種組合 ≥ 4.5:1（`IOSUIUXGuardTests`）。
- UX1: 主 App 全部檔案的文案衛生（`IOSUIUXGuardTests`）。
- HT1: [manual] 主 App 試震條在實機上跟著「滑移震動」換手感。對應的發震器由 `IOSGlideTuningTests` 檢查。

## Non-goals

- 不改 macOS 輸入法：macOS 的分段重打（M1-2）保留。
- 鍵盤 Extension 不載入 CoreHaptics。
- 不在選字框做任意位置插字或跨粒修改：交給宿主輸入框。
