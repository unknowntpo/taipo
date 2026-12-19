# iOS TestFlight 內部測試（Internal Testing）5 分鐘設定清單

透過 TestFlight **Internal Testing**，不需要經過 Apple App Review 審核，就能透過 4G/5G 無線把最新版本的 Taipo（含 `TaipoKeyboard` 鍵盤擴充）推送到 iPhone。

---

## 1. App Store Connect 建立 App（一次性）

1. 前往 [App Store Connect](https://appstoreconnect.apple.com) → **Apps** → 點擊 **+** → **New App**。
2. 填入基本資訊：
   - **Platforms**：iOS
   - **Name**：`Taipo`（若名稱被占用，可先填 `Taipo Input` 或 `Taipo Keyboard`，不影響手機主畫面顯示的 `CFBundleDisplayName`）
   - **Primary Language**：Traditional Chinese
   - **Bundle ID**：選擇 `com.unknowntpo.taipo.ios`（Team ID：`JBXD9S5382`）
   - **SKU**：`com.unknowntpo.taipo.ios`
   - **User Access**：Full Access（或依團隊需求設定）
3. 確認 Apple Developer Portal 中的 App ID 設定：
   - `com.unknowntpo.taipo.ios` 與 `com.unknowntpo.taipo.ios.keyboard` 皆已啟用 **App Groups**，並綁定 `group.com.unknowntpo.taipo.ios`。

---

## 2. 建立 App Store Connect API Key（`.p8`）（一次性）

1. 前往 App Store Connect → **Users and Access** → **Integrations** → **App Store Connect API** → **Team Keys**。
2. 點擊 **Generate API Key**（名稱可填 `Taipo-TestFlight-CLI`，角色選 **Admin** 或 **App Manager**）。
3. 記下以下兩個識別碼：
   - **Issuer ID**（頁面頂端 UUID，對應環境變數 `ASC_API_ISSUER_ID`）
   - **Key ID**（列表中的 10 碼英數，對應環境變數 `ASC_API_KEY_ID`）
4. 下載 `AuthKey_<KEY_ID>.p8`（**只能下載一次**），存到本機私鑰目錄並鎖定權限：

```bash
mkdir -p ~/.appstoreconnect/private_keys
mv ~/Downloads/AuthKey_<KEY_ID>.p8 ~/.appstoreconnect/private_keys/
chmod 600 ~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8
```

> ⚠️ **安全紅線**：`.p8` 私鑰、`ASC_API_KEY_ID`、`ASC_API_ISSUER_ID` 僅保存在本機，**絕對不要**提交進 git 或寫入專案檔案。

---

## 3. 啟用 TestFlight 內部測試群組（一次性）

1. 在 iPhone 安裝 Apple 官方 **TestFlight** App（登入同一個 Apple ID）。
2. 在 App Store Connect → 選擇 `Taipo` → **TestFlight** → 左側 **Internal Testing** → 新增群組（例如 `Owner`），勾選 **Enable automatic distribution**，並加入自己的帳號。
3. 因為 `iOS/App/Info.plist` 已設定 `ITSAppUsesNonExemptEncryption = false`，上傳完成後不需手動填寫出口加密合規問卷，Apple 處理完成（通常約 5–10 分鐘）即自動推播至 iPhone TestFlight。

---

## 4. 本機建置驗證與一鍵上傳

### 版本與 Build 號

- 唯一來源是 `iOS/project.yml`：`MARKETING_VERSION`（例如 `1.1`）與 `CURRENT_PROJECT_VERSION`（從 1 開始）。App 最下方會顯示「Taipo 1.1 (2)」。
- 每次交出新版（接線直裝或 TestFlight）前，先把 `CURRENT_PROJECT_VERSION` 加 1 並提交。同一個號碼不給兩份不同的程式。
- iOS 換新版本後，Build 號可以從 1 重新開始（Apple TN2420）。macOS 的 Build 號只能遞增，規則不變。
- 直接用 `xcodebuild` 編實機版時，加上 `TAIPO_GIT_COMMIT="$(git rev-parse --short HEAD)"`，開發者模式才會顯示 commit。

### 前置準備（若尚未拉取 iOS 資產）

```bash
./scripts/ios/prepare-assets.sh
```

### Step A：本機 Release Archive 驗證（安全預設模式，不會上傳）

```bash
./scripts/ios/upload-testflight.sh --dry-run
```

腳本讀 `iOS/project.yml` 的版本與 Build 號（同步套用到主 App 與鍵盤 Extension；`--print-version` 只印出號碼），執行 `xcodegen generate` 與 `xcodebuild archive`，並完成 5 項完整性檢查：

1. **AppIcon**：來源 `AppIcon-1024.png` 為 1024×1024 無透明通道（`hasAlpha: no`），且 `Taipo.app` 已編譯含 `Assets.car` 與 `AppIcon*.png`。
2. **出口加密合規**：`Taipo.app/Info.plist` 中 `ITSAppUsesNonExemptEncryption == false`。
3. **主 App 與鍵盤版號同步**：`Taipo.app` 與 `PlugIns/TaipoKeyboard.appex` 的 `CFBundleShortVersionString` 與 `CFBundleVersion` 完全一致（避免 App Store Connect 退件）。
4. **CoreML 模型子集**：`TaipoKey2TextCoreML.framework/key2text-v2` 包含完整 5 檔子集，且不含桌機專用的 `SharedDecoderStepB4.mlmodelc`。
5. **簽章驗證**：`codesign --verify --deep --strict` 通過。

### Step B：存入 macOS 鑰匙圈（Keychain）＋ 一行上傳至 TestFlight

只要一次性把 Key ID、Issuer ID（甚至 `.p8` 本體）存進 macOS Keychain：

```bash
security add-generic-password -U -a "$USER" -s taipo.asc.key_id -w '<YOUR_KEY_ID>'
security add-generic-password -U -a "$USER" -s taipo.asc.issuer_id -w '<YOUR_ISSUER_ID>'
# 選用：也可直接把 .p8 存進 Keychain（用完即刪暫存檔，不留明文在硬碟）
security add-generic-password -U -a "$USER" -s taipo.asc.p8_b64 -w "$(base64 < ~/.appstoreconnect/private_keys/AuthKey_<YOUR_KEY_ID>.p8 | tr -d '\n')"
```

之後每次上傳 TestFlight 都只要一行指令（免貼金鑰、不進 shell history）：

```bash
./scripts/ios/upload-testflight.sh --upload
```

腳本會先執行完整的 Release Archive 與上述 5 項檢查，全數通過後才呼叫 `xcodebuild -exportArchive` 使用 `iOS/ExportOptions-TestFlight.plist` 上傳到 App Store Connect。

---

## 常見排錯

- **缺少 API Key 或環境變數**：`--upload` 採 fail-closed 設計，在開始建置前即會中斷並提示缺少的項目。
- **Build 號已被用過**：`--upload` 在建置前會先問 App Store Connect。同一版本已有相同或更大的 Build 號時，腳本會停下並印出建議號碼。把 `iOS/project.yml` 的 `CURRENT_PROJECT_VERSION` 改成那個號碼並提交，再重跑。
- **App Icon 替換**：日後確定正式圖示設計時，直接替換 `iOS/App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png`（維持 1024×1024、無 Alpha 透明通道），再跑一次 `--dry-run` 驗證即可。
