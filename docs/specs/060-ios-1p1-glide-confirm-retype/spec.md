# Spec 060：iOS 1.1 空白鍵滑移、單一確認鍵、原地重打每一粒與英文膠囊防護

Status: Draft
Date: 2026-12-17
Traceability: enforced
Superseded in part by: Spec 061（原地重打 RY1–RY3、空白鍵滑移手感 SG1–SG2 的預設值）
Builds on: Spec 057（草稿列、原地重打、空白鍵滑移 Behavior 7）、Spec 059（英文盤字詞膠囊 EW1–EW3）

## Intent

Owner 在 TestFlight 實機試用後核准 4 項打磨：

1. 空白鍵太窄，滑移游標沒有手感；組字中在整句候選列滑空白鍵沒有任何可見反應。
2. 逐字改字時頂列的藍色「送出 ✓」和右下角藍色「確認」同時出現，兩個確認鍵讓人猶豫。
3. 實機回饋 #30：中英混打或手滑的整段（`哩somer`）裡，重打鍵是灰的，只能刪字。實機回饋 #31：重打插槽裡打 `so tired`，按空白就提早結束；`taipo`、`somer` 這類字典外的英文放不回去。
4. Entropy-Garden P1 #1：英文盤直接上字後，游標移到別處再點舊膠囊，可能刪掉游標前別的文字。

## Evidence

- `inlineGrains` 只在粒等於整段且段有按鍵時給 `canRetype`。Key2Text 整段的按鍵切不出音節（混打、手滑、簡拼）時，段裡每一粒都不能重打。
- 插槽內 Space：不是注音一聲時一律 `finishInlineRetype()`；`isConvertedInlineCandidate` 拒絕所有 `.literal` 字母。
- `tapEnglishWordChip`：主機不給游標前文（`documentContextBeforeInput == nil`）時跳過比對，照樣刪字母數次再插入（Entropy-Garden 2026-12-17 第 1 節）。
- `glideCursor`：整句候選列組字中送出看不見的 `.left` / `.right` 按鍵，畫面沒有變化。

## Example

- 鍵盤寬 402 pt、無地球鍵：空白鍵從 208 pt 變成 225 pt；有地球鍵：從 186 pt 變成 200 pt。
- `哩somer`（按鍵 `zusomer`，整段一段）：點 `somer` → 重打鍵可按 → 打 `some` 點 `some` → `哩some`，按鍵仍是 `zusomer`；按 ↶ 一次回到 `哩somer`。
- 「今天有 meeting」重打 `meeting`：打 `so tired`（中間的空白留在插槽）→ Return → 「今天有 so tired」。
- 英文盤打 `dont`，游標移到 `ABCD` 後面再點 `don't`：膠囊清空，不刪也不插。

## Behavior

1. 空白鍵滑移（SG1–SG4）：
   - 手指按下空白鍵時預熱 `.medium` 與 `.rigid` 觸覺。拖過滑移門檻時：一次 `.medium` 撞擊，空白鍵底色變成強調色並加外框，顯示「◀ 移動游標 ▶」或「◀ 選要改的字 ▶」。
   - 之後每移一格游標或一粒草稿字：一次 `.rigid` 強度 0.45 的輕敲。門檻那一刻同時走的第一步不另外敲。滑移期間草稿列自己的觸覺不響。重打插槽中滑移不動作也不敲。「觸覺回饋」關閉時全部不響。
   - 組字中、注音頁、不是密碼欄、整句候選列（草稿列沒有選字格）時，滑空白鍵先切到逐字改字，再依 Spec 057 Behavior 7 逐粒開選字格，不再送看不見的 ← / →。提示文字在這時就是「選要改的字」。
   - Row 5 寬度：無地球鍵 `?123` 39、`，` 32、`。` 32、確認 52（原 46/34/34/58），空白鍵多 17 pt；有地球鍵 `?123` 38、`，` 30、地球 30、`。` 30、確認 48（原 42/32/32/32/52），空白鍵多 14 pt。英文盤 Row 4 用同一組寬度。
2. 單一確認鍵（CK1）：逐字改字頂列只剩草稿字、`↶`（可以復原時）與「整句」。沒有「送出 ✓」。右下角藍色「確認」（Return）在逐字改字與選字格開著時都送出改過的草稿：先收合選字格，再送出。
3. 原地重打（RY1–RY3），延伸 Spec 057 Behavior 5–6：
   - 每一粒可改的非標點字都能重打（`canRetype`）。粒就是整段時照舊：插槽的按鍵取代那段的按鍵。粒在一段按鍵切不出音節的段裡時，`beginRetype` 只為插槽把段切成「前文、這一粒、後文」：鄰段持有全部按鍵，這一粒沒有按鍵，插槽從空開始。鑲回時還原成未切的段，以插槽的文字取代這一粒的字元，等同選字格點選（Spec 059 IR1 的段內重解照跑）：段的按鍵不變，段變成使用者的，↶ 一次還原。✕ 與失焦還原未切的段，文字與按鍵逐位元組相同。
   - 插槽的 `#1` 是英文時，Space 是空白，插槽可以放多個英文字（`so tired`）；Return 或「鑲回」放回。插槽是注音一聲時 Space 照舊是一聲（先判斷）。按鍵已以空白結尾時 Space 放回。放回時去掉段尾空白，下一粒前不會有兩個空白。
   - `.literal` 英文（ASCII 字母，字中可有空白、`'`、`-`）在同一組按鍵沒有中文候選、而且至少 3 個字母或含空白時才可以放回（`taipo`、`somer`、`so tired`）：點選時都可以；Return、Space 與失焦只在它是插槽的 `#1`（插槽顯示的字）時放回。未打完的注音字母（`rup` 有中文候選、`ji`、`hk`、`su` 不到 3 個字母）、帶聲調或韻母鍵的大千按鍵（`u.4`、`ji3`）、單一大千數字鍵與注音符號永遠不放回。
   - 重打中頂列不顯示 `EN`，任何換頁都會關閉插槽，所以英文在插槽裡由注音盤按鍵解碼（Taipo 的中英混打），不另外接英文盤。
4. 英文膠囊防護（WG1），延伸 Spec 059 EW2：
   - 點直接上字的英文膠囊前，主機必須證明游標就在這個字後面：沒有選取文字、游標前文不是 `nil`、以這個字結尾、而且不是更長的字的一部分。不成立、或是密碼欄時：清空膠囊，零刪除、零插入。
   - 游標或選取改變（`selectionDidChange`）時，不是我們自己寫入（主機變更防護時間窗內）且游標前文不再以這個字結尾、有選取、沒有前文或是密碼欄：結束這個字，清空膠囊。
   - 正常點 `don't` 仍刪 4 個字母，插入 `don't` 和一個空白。EN Key2Text 組字中的膠囊不變。

## Acceptance

### Behavior
- SG1: [manual] 滑移門檻一次 `.medium`、空白鍵強調色與「◀ … ▶」提示；觸覺關閉時不響（`IOSTrialDraftRailTests.testSG1_SG2_SG3SpacebarGlideEntersGrainsWithOneImpactPerEvent`）。
- SG2: [manual] 之後每步一次 `.rigid` 0.45；滑移期間草稿列不另外響（同上）。
- SG3: [manual] 整句候選列組字中滑空白鍵：切到逐字改字、開最後一粒的選字格、再滑到前一粒；文字不變、沒送出（同上；`testDR18KeyboardModelGlideSelectsGrainsOnlyInGrainEditing`）。
- SG4: [manual] Row 5 寬度如 Behavior 1，空白鍵多 17 / 14 pt，`，` `。` ≥ 30 pt，最長的 Return 標題放得下（`IOSTrialDraftRailTests.testSG4Row5WiderSpacebar`）。
- CK1: [manual] 頂列沒有「送出 ✓」；Return 從逐字改字與選字格都送出改過的草稿並收合選字格（`IOSTrialDraftRailTests.testCK1ReturnCommitsTheEditedDraftFromGrainEditingAndPicking`）。
- 已移除 RY1：Spec 061 拿掉原地重打插槽。
- 已移除 RY2：Spec 061 拿掉原地重打插槽。
- 已移除 RY3：Spec 061 拿掉原地重打插槽。
- WG1: [manual] 直接上字的 `dont`：前文 `nil`、前文不符、在更長的字裡、有選取、密碼欄時點 `don't`，零刪除零插入、膠囊清空；我們自己寫入後的選取通知保留膠囊，游標移走或選取後清空（`IOSTrialEnglishWordChipsTests.testWG1_*`）。

## Non-goals

- 不在重打插槽接英文盤，也不在重打頂列放 `EN`。
- 選字格的圖示列不加確認鍵；選字格開著時先 `⌄` 收合再按「確認」，或在滑移中按「確認」。
- 不改 macOS 輸入法。
