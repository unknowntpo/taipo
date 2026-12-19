# Spec 050：macOS v0.1.0-beta 公證 DMG、內建 Key2Text、一鍵安裝輸入法

Status: Active
Date: 2026-12-11
Traceability: enforced
Builds on: Spec 033（語音 helper 子程序）、Spec 034（Qwen helper）、Spec 043（Key2Text CoreML 輸入法）、Spec 046（Beam=4）
Supersedes: Spec 043 Behavior 12 的預設值（預設關閉 → 預設開啟）

## Intent

讓任何 Apple Silicon macOS 使用者下載一個 DMG，把 `Taipo.app` 拖進「應用程式」，打開後按一個按鈕安裝輸入法，就能用 Key2Text 整句模式打字。不需要手動下載模型、不需要終端機、不需要 `sudo`。

## Evidence

- `main`（`70af503`）的 Key2Text 只讀 `~/Library/Application Support/Taipo/models/key2text-int4`，開關預設關閉；新使用者裝好後看到的是規則引擎。
- 安裝輸入法只能用 `scripts/install-ime.sh`：要原始碼、Xcode、終端機，簽章是 ad-hoc，別台電腦的 Gatekeeper 會擋。

## Example

2026-12-11，本機模型資料夾有 6 個檔案（41 MB）。`taipo-key2text-smoke <TaipoKey2TextHelper> <model dir>` 對 `u b06d83y94` 輸出 `依然卡在`。

## Behavior

1. **模型資料夾解析**：`Key2TextModelFiles.resolveDirectory(home:appBundles:)` 依序檢查使用者資料夾 `~/Library/Application Support/Taipo/models/key2text-int4`，再檢查每個 app bundle 的 `Contents/Resources/models/key2text-int4`。回傳第一個 `missing(in:)` 為空的資料夾；都不完整時回傳使用者資料夾，讓缺檔訊息指向使用者能補的位置。使用者自行放的模型永遠優先，所以之後換新版權重不必重裝 app。
   - 輸入法以自己的 bundle（`~/Library/Input Methods/Taipo.app`）解析，把結果交給 `TaipoKey2TextHelper`。
   - 設定 App 依序用使用者資料夾、已安裝的輸入法、自己攜帶的 `Contents/Resources/TaipoIME.app` 解析，所以「目前生效引擎」在剛安裝時就顯示「Key2Text 整句模式（本機 CoreML）」。
2. **預設開啟**：`Key2TextSettings.isEnabled(in:)` 在沒有設定或型別不對時回傳 `true`。使用者明確關閉的設定（`false`）不受影響。
3. **安裝狀態**：`IMEBundleInstaller.state()` 比較攜帶的 `TaipoIME.app` 與已安裝 `Taipo.app` 的 `CFBundleShortVersionString` + `CFBundleVersion`，結果是 `noEmbeddedBundle`（開發版，沒有攜帶）、`notInstalled`、`updateAvailable(installed:bundled:)`、`upToDate(version:)` 之一。版本不同就算可更新。`IMEBundleVersion.isNewer(than:)` 先依語意化版本比 short，相同時以數字比 build；已安裝的版本比攜帶的新時，設定 App 顯示「比這個 App 內附的版本新」，預設畫面不提供降級按鈕；開發者模式顯示「改裝這個 App 內附的版本」，讓用 `install-ime.sh` 裝了開發版（`0.1.0 (1)`，排在 `0.1.0-beta` 之後）的電腦仍能改裝 DMG 內的版本。
4. **一鍵安裝**：`IMEBundleInstaller.install(terminateRunning:register:)` 依序：
   1. 把攜帶的 bundle 複製到 `~/Library/Input Methods/.taipo-staging-<UUID>/Taipo.app`（隱藏資料夾，系統不會當成輸入法），並移除 `com.apple.quarantine`。複製失敗就停止，已安裝的版本不變，也不結束執行中的輸入法。
   2. 結束執行中的輸入法：只用 `NSRunningApplication.runningApplications(withBundleIdentifier: "com.unknowntpo.inputmethod.Taipo")`，等 2 秒後強制結束。不可用 `pkill -x Taipo`，因為設定 App 的程序也叫 Taipo。
   3. 用 `FileManager.replaceItemAt` 整包換上，不留半套 bundle。
   4. 呼叫 `TISRegisterInputSource`。非 0 狀態回報為錯誤。
   設定 App 用 `TISCreateInputSourceList(filter, false)` 判斷 Taipo 是否已加入輸入選單；未加入時顯示「打開系統設定 → 鍵盤輸入方式」。
5. **版本比較**：`ReleaseUpdateCheck.isNewer` 依語意化版本比較，正式版大於同號的預發布版（`0.1.2` > `0.1.2-beta`），`IMEBundleVersion.isNewer(than:)` 用它。`ReleaseUpdateCheck.evaluate` 讀 `https://api.github.com/repos/unknowntpo/taipo/releases?per_page=10`（不用 `/releases/latest`，它略過預發布版；略過 draft；取清單中最高的版本，比目前版本新才算可更新；404 與空清單算最新）。v0.1.2 起設定 App 的「檢查更新」改用 Sparkle（Behavior 14），不再呼叫 `evaluate`；保留它與測試，供版本比較與日後工具使用。
6. **App 圖示**：`scripts/make-app-icon.sh` 從 iOS 的 1024 pt 圖示產生 `AppIcon.icns`，`Settings-Info.plist` 以 `CFBundleIconFile` 指向它。`install-ime.sh` 與發布腳本都會產生。`scripts/make-mac-icon.swift` 先把滿版的 iOS 圖示裁成 macOS 圓角方形（824 × 824，圓角半徑 185），置中放在 1024 × 1024 透明畫布上並加柔和陰影，所以在 Finder 與 Dock 中和系統 App 一樣大。選單列的輸入法圖示 `taipo.tiff` 由 `scripts/make-icon.swift` 產生：22 × 16 pt（@1x 22 × 16 px、@2x 44 × 32 px）圓角 3.5 pt 的深色徽章（#141518，1 pt 邊線 RGB(120,130,150)、alpha 0.63），中間是從 iOS 圖示裁出的 `tPO|`；在 repo 外執行時改畫向量字。
7. **發布腳本** `scripts/release-macos-dmg.sh --dry-run|--notarize`：
   - 檢查模型的 6 個檔案，Release arm64 建置，把模型放進 `TaipoIME.app/Contents/Resources/models/key2text-int4`，用 PlistBuddy 改建置副本的版本號。
   - 由內而外簽章（hardened runtime + secure timestamp，不用 `--deep` 簽）：`whisper.framework` → 3 個 helper → `TaipoIME.app` → 放入 `Taipo.app` → `Sparkle.framework` 內的 `Installer.xpc` → `Downloader.xpc`（保留 entitlements）→ `Autoupdate` → `Updater.app` → `Sparkle.framework` → `Taipo.app`。
   - 開始前執行 `scripts/check-sparkle-key.sh`（Behavior 14）；`--notarize` 在 DMG staple 之後用 `scripts/update-appcast.py` 寫入 `site/appcast.xml`，`--dry-run` 只寫 `.build/release/appcast-dry-run.xml`。
   - 驗證每個 Mach-O 都是 Developer ID、同一 Team、有 runtime 旗標與 timestamp，並用 `taipo-key2text-smoke` 讓簽好的 helper 以 IME 預設的 `--domain mac` 載入 bundle 內的模型，轉 `u b06d83y94 → 依然卡在`、`youtube → youtube`、`6.3 → 6.3`、`npm → npm`。模型的 `key_tokenizer.json` 沒有 `special_ids.mac`（比 Key2Text v4.2 舊）時 `scripts/check-key2text-model.sh` 與 smoke 都失敗。
   - 產生 UDZO DMG（含 `/Applications` 連結）並簽章。v0.1.3 起（Item #188）由 `scripts/make-installer-dmg.sh` 以 dmgbuild（經 `uvx` 固定版本）無頭產生安裝視窗：600 × 400 點、圖示檢視、112 點圖示、無工具列／側邊欄／狀態列；`Taipo.app` 在左 (160, 190)，`Applications` 在右 (440, 190)，背景（`scripts/make-dmg-background.swift`，@1x + @2x）有一個置中的箭頭，圖示下方有一行置中的 PingFang TC 提示「更新前請先 ⌘Q 結束 Taipo 設定視窗，再拖入 Applications 覆蓋；打開即自動更新輸入法」（13 pt 起每次減 0.5 pt，直到左右各留 40 點，最小 10 pt；v0.1.3 為 12.5 pt）。建置不開 Finder 視窗。`scripts/check-installer-dmg.sh` 以 `-nobrowse` 唯讀掛載檢查內容與 `.DS_Store` 版面後卸載。
   - `Applications` 仍是指向 `/Applications` 的 symlink。2026-12-15 在 macOS 26.3 上，Finder 把它畫成空的虛線框（Item #197，未解決）。曾試過帶自訂圖示的 Finder alias 檔，但已放棄：IconServices 把 alias 檔畫成一般文件圖示、忽略自訂圖示，而且 bookmark 內含建置機的磁碟名稱與 UUID。不可對 symlink 呼叫 `NSWorkspace.setIcon`：它會跟隨連結，改到真正的 `/Applications`。
   - dmgbuild 2.0 忽略 `compression_level`，所以 dmgbuild 先輸出未壓縮的 UDRO，再由 `hdiutil convert -format UDZO -imagekey zlib-level=9` 壓縮。
   - `--notarize` 送三次 `notarytool`（JSON 判斷 `Accepted`，失敗時印出 log），讓兩個 app 本身也帶離線公證票：
     1. 簽好的 `TaipoIME.app` 壓成 zip 送審，`stapler staple` + `stapler validate`。必須在放入 `Taipo.app` 之前：staple 會新增 `Contents/CodeResources`，若 `Taipo.app` 已簽，外層封存會失效（2026-12-11 實測 `codesign --verify` 回報 `file added`）。
     2. 放入 `Taipo.app` 並簽章，壓成 zip 送審，staple + validate `Taipo.app`，再 validate 內層 `TaipoIME.app`。zip 放在 `.build/dmg-stage`，不在 DMG 根目錄。
     3. 用已 staple 的 `Taipo.app` 做 DMG、簽章、送審、staple、`stapler validate`、`spctl`。
     最後掛載 DMG，對其中兩個 app 跑 `spctl --assess --type execute`、`stapler validate`、`codesign --verify --deep --strict` 與 smoke test。
   - 開發流程不變：`install-ime.sh` 與 `check-helper-signature.sh` 仍是 ad-hoc、無 hardened runtime。
8. **Entitlements**：輸入法 `com.apple.security.device.audio-input`（hardened runtime 下錄音）；3 個 helper `com.apple.security.cs.disable-library-validation`（TaipoVoiceHelper 要 dlopen 下載的 sherpa-onnx dylib）；設定 App 空白。

9. **macOS 開發者模式**：設定 App 預設只顯示一般使用者需要的內容。`DeveloperModeSettings`（`UserDefaults` 鍵 `taipoDeveloperModeEnabled`）預設關閉，非布林值視為關閉。設定頁最底部（版本號上方）有一個獨立的小區塊，只放一個看得到的 `Toggle("開發者／實驗功能")`，預設關閉，打開就進入、關掉就離開（v0.1.1-beta 起；2026-12-14 Owner 拒絕「版本號連點 5 下」的隱藏入口，macOS 改用這個開關）。頁尾顯示 `Taipo v<CFBundleShortVersionString>`，開啟時旁邊顯示「開發者模式」標籤。
   - 預設畫面：「Taipo 輸入法」（1. 安裝輸入法、2. 加入輸入選單、檢查更新與「自動檢查更新」開關）、「快速上手」（Behavior 13）、「打字與標點」（兩個標點開關、Vim 鍵位；v0.1.1-beta 起沒有 Key2Text 開關）、「個人常用詞」（自動記住常用選字、詞條清單、清除與重置）、「本地語音輸入（選配）」（右 Shift 開關、Qwen3-ASR 1.7B 是否就緒與一鍵下載（Behavior 12）、輸出文字、個人熱詞）。預設畫面沒有檔案路徑、引擎名稱與工程用語。
   - 開發者模式另外顯示：目前生效引擎、Key2Text／規則引擎選擇與模型路徑、四個語音引擎的選擇與狀態及模型路徑、打字紀錄、開發版的 `install-ime.sh` 狀態。
   - 設定 App 只有一個視窗，開發者模式也不再有「即時檢視」分頁（v0.1.1-beta 移除；Spec 007 的 IME 端事件格式保留，設定 App 啟動時把 `InspectorFeed` 關掉）。
   - 隱藏只影響顯示，不改任何已存的設定值，只有一個例外：預設畫面沒有 Key2Text 開關，所以不在開發者模式時，設定 App 啟動或離開開發者模式會把已存的 Key2Text「關閉」改回開啟（`Key2TextSettings.restoreDefaultOutsideDeveloperMode`），避免使用者卡在規則引擎卻找不到開關。預設畫面打開語音時，若引擎仍是預設的 Breeze 且尚未下載，改選 Qwen3-ASR 1.7B；不在開發者模式時，設定 App 啟動或語音區出現時若語音已開、引擎是 Breeze 且尚未下載，也改選 Qwen3-ASR 1.7B（`VoiceSettings.migratedDefaultViewEngine`），避免下載按鈕被藏起來；開發者模式選的其他引擎保留。
10. **iOS 開發者模式**：`IOSKey2TextSettings.developerModeEnabled`（App Group 鍵 `ios.developerModeEnabled`）預設關閉。首頁的「版本」列是「<版本> (<Build 號>)」，例如「1.1 (2)」；開發者模式打開時，後面多顯示建置時寫入的 git commit 短碼（沒有就不顯示）。
   - Spec 066 起設定頁改成分類首頁，各項目的位置以 Spec 066 的對照表為準。以下是改版前的區塊。
   - 預設畫面：啟用 Taipo 鍵盤（2 步驟與「前往系統設定」）、試打體驗區、鍵盤手感與顯示、本地語音輸入（選配）；錄音中的「語音進行中」區塊永遠顯示。
   - 開發者模式另外顯示：Key2Text 開關與 Beam、內建模型大小、引擎狀態、軟鍵數、推論延遲、`phys_footprint`、隱形熱區開關與次數、握姿 dx／dy、S2 開關、手滑座標採樣沙盒、除錯紀錄、語音模型的技術細節。UI 測試 App（`TAIPO_UITEST`）視同開發者模式開啟，以保留 `s2Toggle` 與 `writeStaleState`。
   - 鍵盤候選列左側的狀態標籤在關閉時只顯示「Taipo」（密碼欄顯示「密碼安全」），點擊無作用；開啟時才可點開 `ms / MB / B / 軟` 數字。

11. **iOS 試打區的 AI 手滑容錯開關**（Spec 066 起移到「手滑修正」，名稱是「自動救回按歪的鍵」，沒有軟鍵模型或 Key2Text 關閉時停用；儲存方式不變）（2026-12-12 Owner 回報：要點 5 次進開發者模式才能比較 softKeyMix 開／關，太麻煩）：Key2Text v3 軟鍵模型（`isSoftKeyV3UI`）且 Key2Text 開啟時，「試打體驗區」在字數／清除列下方、「推薦試打範例」上方顯示 `Toggle("AI 手滑容錯")`（`accessibilityIdentifier("tryoutSoftKeyMixToggle")`），下方一行註解「開啟＝手滑按歪隔壁鍵自動救回；關閉＝純單鍵模式（可立即比較手感）」。開關寫入 `IOSKey2TextSettings.softKeyMixEnabled`（預設仍是開啟），鍵盤以按鍵觸發的設定重讀（最多 0.35 秒一次）立即套用。開發者模式不再有第二個同名開關，只顯示唯讀狀態（`softKeyMixStatus`）。
12. **一鍵下載 Qwen3-ASR 1.7B 語音模型**（v0.1.1-beta，2026-12-14；外部 v0.1.0-beta 使用者回報打開語音後只看到「尚未安裝本地語音模型」，沒有下載按鈕也沒有說明）：
   - `QwenModelManifest.qwen1p7B` 固定 `moona3k/mlx-qwen3-asr-1.7b-4bit` 的 commit `b2315a2537123353af98e37fc93eae078f1b7cf3`，6 個檔案（`config.json`、`merges.txt`、`quantization_config.json`、`tokenizer_config.json`、`vocab.json`、`weights.safetensors`，共 1,314,144,182 bytes）各有位元組數與 SHA-256。網址用 `resolve/<commit>/`，不用會變動的 `resolve/main/`。
   - `QwenModelInstaller.download` 依序下載到同一個 models 資料夾下的 `.moona3k-mlx-qwen3-asr-1.7b-4bit.downloading/<name>.part`，每個檔案先比大小再算串流 SHA-256，通過才改名。6 個都通過後用一次 `replaceItemAt`（或 `moveItem`）換上 `VoiceSettings.qwen1p7BModelDirectory`。任何失敗或取消都刪掉暫存資料夾，原本的模型資料夾不變。
   - 進度以位元組加權（0.0…1.0），文字例如「下載中 40%（510 / 1,253 MB）」（MB = 1,048,576 bytes）。
   - 預設畫面在語音開啟且引擎是 Qwen3-ASR 1.7B 時：未就緒顯示「下載語音模型（約 1.2 GB）」；下載中顯示進度條與「取消下載」；就緒顯示「已就緒（完全離線）」與「移除模型」（先確認）。下載完成後重讀狀態並呼叫 `VoiceSettings.setEnabled(enabled)`，執行中的輸入法立刻可用右 Shift，不用重開。失敗訊息經 `VoicePrivacyLog.redactHomePath`，取消只顯示「已取消下載」。
13. **快速上手卡片**（v0.1.1-beta；v0.1.3 加第五行）：預設畫面在「Taipo 輸入法」下方顯示五行：中文盤直接打英文、單按左 Shift、按住右 Shift、不打聲調・手滑照打、Tab / ↓ 選字與改字（「按 Tab 直接跳到最可能打錯的字；展開候選後 ← / → 換字、- / = 翻頁」）。

14. **Sparkle 2 自動更新**（v0.1.2，Item #180）：設定 App（`Taipo.app`）用 Sparkle 2.11.0（MIT）更新自己；輸入法、`TaipoCore`、`TaipoIME` 不連結 Sparkle。
   - `Package.swift` 只把 `Sparkle` 加進 `TaipoSettingsApp`（`condition: .when(platforms: [.macOS])`）。`install-ime.sh` 與發布腳本把 `Sparkle.framework` 放進 `Taipo.app/Contents/Frameworks/`，加上 `@executable_path/../Frameworks` rpath，並由內而外簽 Sparkle 的元件（Behavior 7）。
   - `Settings-Info.plist`：`SUFeedURL` = `https://taipo.dev/appcast.xml`、`SUPublicEDKey`（Ed25519 公鑰）、`SUEnableAutomaticChecks` = true、`SUScheduledCheckInterval` = 86400、`SUAutomaticallyUpdate` = false。`CFBundleVersion` 是數字，Sparkle 以它比較新舊（`sparkle:version`）。
   - 私鑰只存在發布用 Mac 的登入鑰匙圈（Sparkle `generate_keys --account taipo-sparkle`），不進 repo。`scripts/check-sparkle-key.sh` 確認 plist 公鑰等於鑰匙圈的公鑰，並用 `sign_update` 簽一份暫存檔、再以 `scripts/verify-ed25519.swift`（CryptoKit，只用公鑰）驗章。
   - `UpdaterModel` 只在 bundle 是 `.app` 且有 `SUFeedURL` 與 `SUPublicEDKey` 時建立 `SPUStandardUpdaterController(startingUpdater: true, ...)`；`swift run` 等裸執行檔不啟動 Sparkle，按鈕停用。
   - 「Taipo 輸入法」區塊有「檢查更新」按鈕（`checkForUpdates`）與「自動檢查更新」開關（`automaticallyChecksForUpdates`，預設開啟）；App 選單有「檢查更新…」。
   - `site/appcast.xml` 是 RSS 2.0 Sparkle feed，提交時沒有 `<item>`。`scripts/update-appcast.py` 寫入一個 item：`sparkle:version`（建置號）、`sparkle:shortVersionString`、`sparkle:minimumSystemVersion` 14.0、`CHANGELOG.md` 該版的說明（轉成 HTML 並跳脫）、`enclosure` 的 GitHub Release 下載網址、`length` 與 `sparkle:edSignature`。同一建置號的舊 item 被取代，新版排最前。
15. **啟動時自動安裝或更新輸入法**（v0.1.2 Item #180 更新；v0.1.3 Item #197 首次安裝）：設定 App 每次啟動最多一次（`IMEAutoSync`），不必按鈕就執行 Behavior 4 的安裝：
   - 狀態是 `updateAvailable` 且 App 內附的版本比已安裝的新（`bundled.isNewer(than: installed)`）時更新，完成後顯示綠字「已自動將輸入法更新至 <內附版本>（原 <已安裝版本>）」。
   - 狀態是 `notInstalled`（App 內附 `TaipoIME.app`、電腦上還沒裝 Taipo）時首次安裝，安裝中第 1 步顯示「正在自動安裝…」。完成後狀態變成 `upToDate`，畫面直接停在「2. 加入輸入選單」與「打開系統設定 → 鍵盤輸入方式」按鈕，並顯示綠字「已自動安裝 Taipo 輸入法。下一步：把 Taipo 加入輸入選單。」。
   - 「安裝 Taipo 輸入法」按鈕只在 `notInstalled` 時出現，是自動安裝失敗後的手動重試；失敗訊息為「自動安裝輸入法失敗：<錯誤>。請按「安裝 Taipo 輸入法」再試一次。」。已安裝的版本較新時不自動改裝（防降級）；已是最新與開發版（`noEmbeddedBundle`）不動作。
   - 失敗時顯示「自動更新輸入法失敗：<錯誤>。請按「更新 Taipo 輸入法」再試一次。」，同一次啟動不再自動重試（`refresh()` 在 `onAppear`、每次回到前景與安裝後都會被呼叫），按鈕仍可手動重試。

## Acceptance

### Behavior
- MB1: 使用者資料夾完整時優先；使用者資料夾缺檔或不存在時用 bundle 內的模型；都不完整時回傳使用者資料夾；多個 bundle 依序檢查。設定 App 原始碼用相同解析。
- MB2: 開關預設開啟；非布林值視為預設（開啟）；明確寫入的 `false` 仍是關閉。
- MB3: 四種安裝狀態依兩個 bundle 的版本號判定；bundle 版本先比語意化 short，再以數字比 build。
- MB4: 安裝在先複製後才結束輸入法；換上後舊檔不殘留；複製失敗時不結束輸入法且舊版不變；註冊失敗回報狀態碼；暫存資料夾不殘留；quarantine 旗標被移除。
- MB5: 查 release 清單 URL；404 與空清單視為最新；其他 HTTP 錯誤、無法解析的回應與非清單回應回報失敗；較新的預發布版會提供；draft 略過；取清單中最高版本，與排列順序無關；目前版本較新時不提供；版本比較依語意化版本。
- MB6: [measure] `scripts/release-macos-dmg.sh --notarize` 三次送審（TaipoIME、Taipo、dmg）都顯示 `Accepted`；DMG、`Taipo.app`、`TaipoIME.app` 的 `stapler validate` 都通過；掛載後兩個 app 的 `spctl --assess` 為 `accepted / Notarized Developer ID`，smoke test 輸出 `依然卡在`。
- MB9: 開發者模式預設關閉；非布林值視為關閉；明確寫入的 `true` 保持開啟。
- MB10: 5 次快速點擊切換開發者模式；4 次或中間有一次慢點擊不切換；切換後重新計數。
- MB11: [measure] iOS `xcodebuild test` 的 `IOSKeyboardHomingKeyTests.testDeveloperModeDefaultsOffAndPersists` 通過：`developerModeEnabled` 預設關閉、可寫入、其他設定預設值不變。
- MB13: [manual] 實機：v3 模型且 Key2Text 開啟時，試打體驗區在字數列下方有「AI 手滑容錯」開關與一行註解；關掉後馬上在同一輸入框打手滑字，候選不再救回隔壁鍵，打開後又救回；開發者模式只有唯讀狀態列，沒有第二個開關；Key2Text 關閉時試打區不顯示此開關。
- MB14: [measure] iOS `xcodebuild test` 的 `IOSKeyboardHomingKeyTests` 通過：`softKeyMixEnabled` 預設開啟、非布林值視為開啟、寫入 `false`／`true` 會保存。
- MB12: [manual] 預設畫面（macOS 設定 App、iOS Host App、iOS 鍵盤候選列）沒有檔案路徑、引擎名稱與遙測數字。macOS：打開設定頁最底部的「開發者／實驗功能」開關後出現，關掉後消失。iOS：頁尾點 5 次後出現，再點 5 次或關掉「開發者模式」開關後消失。
- MB15: 下載清單有 6 個檔案、固定在同一個 40 字元 commit、網址不含 `/resolve/main/`、總大小 1,314,144,182 bytes，且涵蓋 `QwenModelFiles.required`。
- MB16: 經真的 `URLSession`（`file://`）下載後模型資料夾只有 6 個檔案、暫存資料夾不存在、`qwenModelReadiness(for: .qwen3ASR1p7B)` 由 missing 變 ready；進度從 0 單調增加到 1；進度文字格式正確。
- MB17: 大小不符、SHA-256 不符、HTTP 非 2xx 都會失敗；暫存資料夾被刪除；原本的模型資料夾不變。
- MB18: 取消會停止進行中的下載並丟出 `CancellationError`；暫存資料夾被刪除；模型資料夾不出現。
- MB19: 不完整的舊模型資料夾被驗證過的下載整個換掉（多餘檔案不殘留）；「移除模型」刪除資料夾（含唯讀權重檔），重複移除不出錯。
- MB20: 不在開發者模式時，已存的 Key2Text「關閉」被改回開啟；開發者模式下保留。
- MB21: 設定 App 原始碼：有「快速上手」五行、沒有「本地 AI 整句選字」開關、沒有「即時檢視」分頁、最底部有預設關閉的「開發者／實驗功能」Toggle 且沒有版本號連點入口、語音區有下載／取消／移除與「已就緒（完全離線）」，預設畫面說明不含引擎名稱與 SHA-256。
- MB22: [measure] 在全新的 HOME 下由 Hugging Face 實際下載 6 個檔案、6 個 SHA-256 都相符、readiness 為 ready，再用建置出的 `TaipoQwenHelper` 轉寫一段合成語音得到非空中文。
- MB23: [manual] 設定 App 預設畫面：打開語音 → 按「下載語音模型（約 1.2 GB）」→ 進度與 MB 數字前進 →「取消下載」後回到下載按鈕；再下載到完成 → 顯示「已就緒（完全離線）」→ 不重開即可按住右 Shift 說話。
- MB24: 不在開發者模式時，語音已開、引擎是 Breeze 且尚未下載，改選 Qwen3-ASR 1.7B；開發者模式、Breeze 已下載、語音關閉或其他引擎都保留。
- MB25: 1.7B 下載完成時通知輸入法重新載入（帶目前的語音開關）；失敗訊息遮蔽家目錄路徑且不通知；取消顯示「已取消下載」且不通知。
- MB26: 下載用的 `URLSession` 是 ephemeral：沒有磁碟快取、不用共用的 cookie 與帳密儲存，離線時立即失敗（`waitsForConnectivity == false`）。
- MB27: 已安裝的輸入法比內附的舊時自動安裝一次：換上內附版本、狀態變成 `upToDate`、訊息為「已自動將輸入法更新至 0.1.2（原 0.1.1-beta）」；同一次啟動的後續 `refresh` 不再安裝。
- MB28: 自動更新失敗時訊息含錯誤與「更新 Taipo 輸入法」、同一次啟動不再自動重試、已安裝的版本不變；已安裝的版本較新、版本不同但內附的不較新、已是最新、開發版都不自動安裝。
- MB29: `scripts/test_update_appcast.py` 通過：產生的 feed 可被 `xml.etree.ElementTree` 解析，含 `sparkle:version`、`sparkle:shortVersionString`、`sparkle:edSignature`、`length`、`sparkle:minimumSystemVersion`；說明文字被跳脫；同建置號被取代、新版在前；`--output` 不改原 feed；長度不符、非數字建置號、檔名或 CHANGELOG 不符都失敗。提交的 `site/appcast.xml` 是沒有 item 的有效 feed。
- MB30: [measure] `scripts/check-sparkle-key.sh` 在發布用 Mac 上通過：plist 的 `SUPublicEDKey` 等於鑰匙圈 `taipo-sparkle` 的公鑰，且能驗證 `sign_update` 對暫存檔的簽章。
- MB34: 未安裝時第一次 `refresh` 自動首次安裝一次（`IMEAutoSync.Action.firstInstall`）：裝上內附版本、狀態變成 `upToDate`、訊息為「已自動安裝 Taipo 輸入法。下一步：把 Taipo 加入輸入選單。」；同一次啟動不再安裝。註冊失敗時狀態仍是 `notInstalled`、訊息含「請按「安裝 Taipo 輸入法」再試一次」、不自動重試；設定畫面保留「安裝 Taipo 輸入法」按鈕與第 2 步按鈕。
- MB31: `Settings-Info.plist` 的 `SUFeedURL`、32 位元組的 `SUPublicEDKey`、自動檢查與每日間隔、不自動安裝、`0.1.3` 與數字建置號；`Package.swift` 只有 `TaipoSettingsApp` 依賴 Sparkle；設定 App 原始碼有 `SPUStandardUpdaterController`、「檢查更新」、「自動檢查更新」與選單「檢查更新…」，不再呼叫 `ReleaseUpdateCheck`；`install-ime.sh` 與發布腳本嵌入 `Sparkle.framework`、加 rpath，並依序簽 `Installer.xpc` → `Downloader.xpc` → `Autoupdate` → `Updater.app` → `Sparkle.framework` → `Taipo.app`。
- MB32: [measure] `scripts/install-ime.sh --build` 後 `codesign --verify --strict --deep` 對兩個 app 都通過；`otool -L` 顯示設定 App 連結 `@rpath/Sparkle.framework`，輸入法沒有。
- MB35: [manual] 設定 App 只剩一個視窗時按紅色關閉鈕，App 結束（Dock 不再有 Taipo 設定 App），`~/Library/Input Methods/Taipo.app` 的輸入法仍在執行；Sparkle 更新視窗開著時關掉主視窗，App 不結束、更新視窗不中斷；輸入法安裝複製中收到結束（關窗或 ⌘Q）時，App 等複製完成才結束。
- MB36: [measure] `swift scripts/make-dmg-background.swift <dir>` 產生的提示行為「更新前請先 ⌘Q 結束 Taipo 設定視窗，再拖入 Applications 覆蓋；打開即自動更新輸入法」，寬度不超過 600 − 2 × 40 點（腳本輸出 `hint: <pt> pt, <寬> of 600 pt wide`），不與圖示或標籤重疊。
- MB7: [manual] 在乾淨帳號下打開 `Taipo.app`，不必按鈕，輸入法就自動安裝（Behavior 15）並出現在系統設定可加入的清單，加入後直接以 Key2Text 打字。

- MB33: [measure] `scripts/release-macos-dmg.sh --dry-run` 內的 `scripts/check-installer-dmg.sh` 通過：DMG 有 `Taipo.app`（簽章完整）、指向 `/Applications` 的 symlink、600 × 400 與 1200 × 800 兩個解析度的背景，`.DS_Store` 記錄 112 點圖示、無工具列與側邊欄、`Taipo.app` 在 `Applications` 左邊同一列；建置與檢查都不開 Finder 視窗。

### Failure and retry
- MB8: [measure] 公證被拒時腳本印出 `notarytool log` 並以非 0 結束。
