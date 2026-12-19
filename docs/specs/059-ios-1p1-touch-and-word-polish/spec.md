# Spec 059：iOS 1.0.1 觸控管線收斂、雙模式遙測對照、換字後重解與英文補全

Status: Draft
Date: 2026-12-16
Traceability: enforced
Superseded in part by: Spec 061（換字後重解 IR1–IR3）
Builds on: Spec 037（Secure Input 紅線）、Spec 054（EN Key2Text、軟鍵）、Spec 057（草稿列、換字後重解 DR20）、Spec 058（分層校準、試用遙測 SB28）

## Intent

Owner 在 TestFlight 202612161424 實機試用後拍板 4 件事：

1. 觸控只留一條管線：握姿校準（2 區或分層）→ Top-3 軟鍵 → Key2Text。舊的「隱形雙語觸控熱區補償」（`InvisibleTouchResolver.resolve` 在鍵邊緣依語言模型改判）和舊的「手滑座標採樣沙盒」都拿掉。
2. 設定頁並排顯示「標準（2 區）」與「進階分層」各自的擊數、退格率、分歧率，切換模式不洗掉另一邊。
3. 實機打「有人言戒了嗎」把「言」換成「研」，沒有變成「有人研究了嗎」。
4. TestFlight 回饋：26 鍵英文盤打 `shoudl`、`dont`、`cant`、`shouldnt`、`im` 時沒有修正候選。

## Evidence

- `taipo trace 'u.3bp6u06ru,4xk7a87' --domain ios --profile ios`：Key2Text B4 第 2 名是「有人言戒了嗎」。實機拿到這句時：
  - 簡拼按鍵（`u.bpu0rxka`）時 Key2Text 整句是一段，`言` 不在段尾，Spec 057 的重解只在換的字是段尾時才跑。
  - 免聲調按鍵（`ru.`、`ru,`）不是「戒」的字典讀音，Spec 057 的 `isPlainReading` 擋掉重解。
  - 探針（本 spec 實作前）：上面 3 種按鍵換「言→研」後都是「有人研戒了嗎」；只有完整按鍵 `ru,4` 已經會變「有人研究了嗎」。
- 解碼分數（`decoder.decode("u06" + 後段按鍵)`）：`ru.` 時「研究了嗎」−27.8，「研就了嗎」−33.5；`ru,` 時「研究了嗎」−33.8，「研接了嗎」−35.0，所以詞贏過單字。
- TestFlight 回饋：英文盤沒有拼字修正與縮寫補全。

## Example

「有人言戒了嗎」，按鍵 `u.3bp6u06ru.xk7a87`（「究」打成免聲調 `ru.`，Key2Text 讀成「戒」）。點「言」換成「研」：

- 重解段：`戒`（`ru.` 是「戒」讀音 `ru,4` 去掉聲調、再差一個鄰鍵 `.`/`,`，算接近讀音）、`了`、`嗎`。
- 解碼 `u06ru.xk7a87`：第一個詞「研究」分數 −27.8，高於「研」獨立成段的最佳 −33.5。
- 結果：「有人研究了嗎」，按鍵不變；按 ↶ 一次回到「有人言戒了嗎」。「言→演」時沒有更好的詞，「戒」不變。

英文盤打 `shoudl`：頂列顯示 `[ shoudl | should | shouldn't ]`。點 `shouldn't`：刪掉 6 個字母，插入 `shouldn't` 和一個空白。

## Behavior

1. 觸控管線（PL1）：
   - 鍵盤解析注音與英文觸控時，選中的握姿校準器先平移觸點，再取幾何最近鍵；SoftKeyMix 時同時給 Top-3 軟鍵。`InvisibleTouchResolver.resolve` 不再被呼叫，鍵盤也不再建立它。`InvisibleTouchResolver` 型別與靜態 `geometricKey` 保留，因為校準遙測與 SwiftPM 測試仍用它。
   - 設定頁移除「隱形雙語觸控熱區補償」開關、「隱形熱區校正次數」與「手滑座標採樣沙盒」（`touch_cov_samples.jsonl`）。開發者區只留「觸控落點分析」（`TouchProfilingSandboxView`）。
   - 舊設定鍵 `ios.keyboard.invisibleTouchEnabled` 與 `ios.keyboard.invisibleTouchRescueCount` 不再讀取；「重設個人握姿」會刪掉它們。
2. 雙模式遙測（TC1–TC3）：
   - `SpatialCalibrationTelemetryPair` 每個變體各一組 `{擊數, 退格, 分歧}`。每一擊與每次退格只算進當下選中的變體。切換變體不清除任何一邊。密碼欄與關閉握姿校準時不計。
   - 兩組計數與重設世代存成同一個 JSON 值（`{"generation":…,"twoZone":{…},"hierarchical":{…}}`），一次寫入，讀取時丟棄世代不符者。Spec 058 的單組記錄（`variant` + 計數）讀進它自己的那一組，另一組從 0 開始。
   - 鍵盤仍只從 `persistSpatialState(force:)` 寫遙測，`.twoZone` 也寫（Spec 058 只在 `.hierarchical` 寫）；HSB 檔仍只在 `.hierarchical` 寫。
   - 設定頁在「手滑落點校準模式」下方顯示兩列：「標準（2 區）」與「進階分層」，各自是 `N 擊 · 退格率 X.X% · 分歧率 Y.Y%`，選中的那列標「・使用中」。取代原本開發者區的「左／右拇指偏移」兩列與單行遙測。
   - 「重設個人握姿」同時清除兩組計數。
3. 換字後重解（IR1–IR3），延伸 Spec 057 Behavior 3：
   - 換的字在多字段中間（Key2Text 整句一段、按鍵切不出音節）且這段原本沒有使用者選過的字時，這段裡被換字後面的字也進入重解段。它們沒有自己的按鍵，以各自第一個字典讀音的按鍵帶入解碼；只改字，這段的按鍵不變。這段原本就有使用者選過的字時不重解這段（分不出哪幾個字是使用者的）。
   - 後面的單字段，按鍵「接近」該字的某個字典讀音就可以進入重解段：完全相同、去掉或換掉聲調鍵後相同（免聲調同音）、或去掉聲調後只差一個大千鄰鍵（`ru,4` 與 `ru.4`）。簡拼（`r`）不算接近。
   - 其他規則不變：最多 8 個字；只有第一個詞是新字＋後面的字、且分數高於所有「新字獨立成段」的結果才換；只換該詞涵蓋的字；使用者換過、重打過、選過的字一律不改；↶ 一次還原換字與重解。
4. 英文盤字詞候選（EW1–EW3）：
   - 26 鍵英文盤正在打一個英文字時，頂列顯示最多 3 個膠囊：第一個是打的字本身，後面最多 2 個修正。EN Key2Text 組字中（v4）時，修正接在整句候選後面。v5（不走 EN Key2Text）時用直接上字的那個字。
   - 修正的來源與順序：縮寫對照表（`dont` → `don't`、`im` → `I'm` 等）、字＋`nt` 的縮寫（`should` → `shouldn't`）、`UITextChecker` 的前綴補全、拼錯時的 `UITextChecker` 拼字建議；每個補全或建議後面接它自己的 `nt` 縮寫。去重；大寫開頭的字給大寫開頭的修正；全大寫、單一字母、非 ASCII 或超過 24 個字母不給。
   - 點修正：刪掉這個字、插入修正、再插一個空白。點第一個膠囊只插空白。組字中時以修正替換最後一個字並送出整句，再插空白。主機文字結尾不是這個字時（游標移動過）不刪字。
   - 全部離線：系統拼字字典，無模型檔、無網路。密碼欄不查字典、不顯示、點擊無作用。

## Acceptance

### Behavior
- PL1: [manual] 設定頁沒有「隱形雙語觸控熱區補償」、「隱形熱區校正次數」與「手滑座標採樣沙盒」；開發者區有「觸控落點分析」。舊設定鍵被「重設個人握姿」刪除（`IOSKeycapVisualLeadAndMetricsTests.testSettingsABMode_retiredInvisibleTouchKeysRemovedByReset`）。
- TC1: 兩個變體各自計數，計一邊不改另一邊，密碼欄不計。
- TC2: 兩組計數存成一個帶世代的 JSON；Spec 058 單組記錄讀進自己那組；壞資料讀成 `nil`。
- TC3: [manual] 設定頁兩列顯示 `N 擊 · 退格率 X.X% · 分歧率 Y.Y%`（`IOSSpatialCalibrationSettingsTests.testTC3_comparisonRowFormat`）；預設 `.twoZone` 只計 2 區那組、切換不清除另一組（`IOSKeyboardSpatialCalibrationTests`）。
- 已移除 IR1：Spec 061 PK1 拿掉換字後重解；點選只改那一格。
- 已移除 IR2：Spec 061 PK1 拿掉換字後重解；點選只改那一格。
- 已移除 IR3：Spec 061 PK1 拿掉換字後重解；點選只改那一格。
- EW1: `shoudl` → `[shoudl | should | shouldn't]`；`shouldnt`、`dont`、`cant`、`im` 的第 2 個膠囊是 `shouldn't`、`don't`、`can't`、`I'm`；最多 3 個。
- EW2: [manual] 鍵盤上打 `dont` 點 `don't`：刪 4 個字母、插入修正與空白；點第一個膠囊只插空白；舊的膠囊無作用（`IOSTrialEnglishWordChipsTests`，真 `UITextChecker` 的 `shoudl` 含 `should` 與 `shouldn't`）。
- EW3: 密碼欄不查字典也不顯示；沒有修正、全大寫、單字母、非 ASCII、超過 24 字母不給膠囊。

### Budget
- EW4: [measure] `wordChips(for: "shoudl")` 在 iPhone 17 Pro Max 模擬器的平均耗時（`IOSTrialEnglishWordChipsTests` 印出 `[EW1] wordChips mean`）：2026-12-17 實測 2.9 ms（修正前 6.9 ms），未達 1 ms 目標，只記錄。

## Non-goals

- 不刪 `InvisibleTouchResolver` 型別與它的 SwiftPM 測試。
- 英文盤不自動替換：打的字永遠是第一個膠囊，只有點擊才改。
- 不改 macOS 輸入法。
