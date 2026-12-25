# Taipo

唸起來就是 typo。Taipo 是 macOS 上的注音（大千）／英文輸入法：不用切換中英、打錯鄰近鍵也能對，選過的字會越用越準；也能按住右 Shift 用說的。所有輸入與語音辨識都在本機進行。

*Taipo is a macOS input method for Traditional Chinese (Zhuyin, Dachen layout) and English. Type both languages without switching, get typo-tolerant candidates, and dictate with on-device speech recognition. Your keystrokes, text, and audio never leave your Mac.*

## 功能

- **中英混打**：中文盤直接打英文單字或整句，不用切換鍵盤，例如「這個好像有點 tricky」一次打完。
- **本地 AI 整句選字**：內建輕量本機模型，一次看完整串按鍵，判讀整句大千注音與英文，並提供多個候選。預設開啟，完全離線。
- **不打聲調・手滑照打**：漏打聲調、按歪相鄰鍵、漏鍵或多鍵，直接繼續打即可。
- **越用越準**：常選的詞會被記住；可在 Taipo App 關閉「自動記住常用選字」或清除紀錄。密碼欄不記錄。
- **英數模式**：單按左 Shift 切換純英文直出（適合密碼、終端機與程式編輯）。
- **語音輸入（選配）**：按住右 Shift 說話，放開後自動轉文字；也可以輕按一下開始、再按一下結束。錄音中按 Esc 取消。在 Taipo App 打開語音並按「下載語音模型（約 1.2 GB）」，下載一次後完全離線。

## 平台狀態

| 平台 | 狀態 |
| --- | --- |
| macOS（Apple 晶片、macOS 14 以上） | v0.1.4 公開測試中 |
| iOS 鍵盤（iOS 17 以上；1.1 版起需要 iOS 18 以上） | 1.0 已在 App Store 上架 |

Mac 版的整句選字需要 macOS 15 以上。macOS 14 可以安裝，但只有基本選字。

iPhone 版的整句選字需要 iOS 18 以上。iOS 17 可以安裝，但只有基本選字。

不支援 Intel Mac。各版本變更見 [CHANGELOG.md](CHANGELOG.md)。

## 安裝

1. 從 <https://taipo.dev> 或 [GitHub Releases](https://github.com/unknowntpo/taipo/releases) 下載 `.dmg`。
2. 打開 `.dmg`，把 `Taipo.app` 拖進「應用程式」（`/Applications/Taipo.app`）。
3. 打開 `Taipo.app`，按「安裝 Taipo 輸入法」。
4. 按「打開系統設定 → 鍵盤輸入方式」，在「輸入方式」按「+」，選「繁體中文」→「Taipo」。清單裡沒有時，登出再登入一次。

設定（標點、Vim 鍵位、個人常用詞、語音輸入）都在 `Taipo.app`。

| 按鍵 | 作用 |
| --- | --- |
| 直接打大千注音或英文 | 不用切換；組字區顯示第一名 |
| 空白 | 組字中保留空白（中英混打自動斷詞）；選字時送出目前候選 |
| ↑ ↓、1–9 | 在候選窗選字；常選的詞會被記住 |
| Enter | 送出目前選的字 |
| Esc | 取消組字 |
| 單按左 Shift | 切換英數模式 |
| 按住右 Shift（或輕按一下開始、再按一下結束） | 語音輸入，錄音中按 `Esc` 取消。先在 Taipo App 打開，並下載語音模型才能轉成文字；沒下載時仍可能開始錄音，但不會送出文字 |

### 從原始碼建置

需求：Apple 晶片 Mac、macOS 14 以上、Xcode 26（Swift 6.2）。

```bash
xcodebuild -downloadComponent MetalToolchain   # 每台機器一次
scripts/install-ime.sh
```

開發版會裝到 `~/Library/Input Methods/Taipo.app` 與 `~/Applications/Taipo.app`。原始碼不含打字模型權重；要用本地 AI 整句選字，請把模型放在 `~/Library/Application Support/Taipo/models/key2text-int4/`，否則退回規則引擎。

#### iPhone 版

原始碼不含模型檔。沒有模型檔，不能直接編譯 iPhone App。

沒有模型檔時，可以在模擬器編譯，並跑單元測試：

```bash
RUNNER_TEMP="$(mktemp -d)" TAIPO_REPOSITORY=public scripts/ci-ios-sim.sh
```

需要 Xcode 26、iOS 18 以上的 iPhone 模擬器和 XcodeGen 2.46.0。需要模型的測試會略過。

## 隱私

- 按鍵、組字內容與語音都只在本機處理，Taipo 不會上傳任何資料。
- 錄音只存在記憶體，辨識完即丟棄，不寫入磁碟。
- 只在兩種情況連網：
  - 你按「下載語音模型」時，從 Hugging Face 下載語音模型，每個檔案都核對 SHA-256。
  - 檢查更新時，從 taipo.dev 讀取更新清單。設定 App 預設每天自動檢查一次，可關閉「自動檢查更新」，改成只在你按「檢查更新」時檢查。下載的新版以 EdDSA 簽章驗證。
- 個人常用詞存在 `~/Library/Application Support/Taipo/user.json`，可隨時清除。

## 開發

```bash
TAIPO_REPOSITORY=public swift test
```

`TAIPO_REPOSITORY=public` 表示這是公開庫：讀規格文件的檢查會略過，並印出原因。

- macOS 版與共用核心在 `Sources/`，iPhone 版在 `iOS/`。Linux 版的編譯與測試見 [linux/README.md](linux/README.md)。
- 想查證隱私做法，可以看這幾處：
  - 會連網的程式：下載語音模型在 `Sources/TaipoIME/QwenModelDownloader.swift`（iPhone 版在 `iOS/Shared/IOSQwen3ASRModelManager.swift`），檢查更新在 `Sources/TaipoSettingsApp/UpdaterModel.swift`。
  - 密碼欄不記錄、不學習的測試在 [contracts/composition-golden/a-security-privacy.json](contracts/composition-golden/a-security-privacy.json)。
  - 隱私權政策全文在 <https://taipo.dev/privacy/>。
- 設計規格與決策文件不公開。註解裡的「Spec 055」這類編號指的是那些文件，編譯與測試都用不到。

除錯 log：`/usr/bin/log stream --predicate 'subsystem == "com.unknowntpo.inputmethod.Taipo"'`。

## 授權

Taipo 的授權分為三部分：

- **客戶端原始碼**：本儲存庫的原始碼以 [Apache License 2.0](LICENSE) 授權。
- **內附的 Taipo Key2Text 模型權重，以及未公開的訓練資料集與訓練配方**：專有資產，保留所有權利（All Rights Reserved），見 [MODEL_LICENSE.md](MODEL_LICENSE.md)。它們**不**適用 Apache License 2.0。訓練資料集與配方不隨 App 發佈。你可以在官方未修改的 Taipo App 內使用內附的模型權重打字，也可以用來跑分並公布結果，但不得散布權重或用來訓練其他模型。詳細條件見 [MODEL_LICENSE.md](MODEL_LICENSE.md)。
- **第三方詞庫、語音模型與其他元件**：依各自的授權條款，見 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
