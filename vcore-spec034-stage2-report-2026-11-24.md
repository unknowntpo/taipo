# Spec 034 Stage 2 報告：TaipoQwenHelper 與量測（2026-11-24／25）

## 結論

- `TaipoQwenHelper` 可以建置、簽章、啟動，並在子程序內用 Metal 辨識。
- 準確度、記憶體、冷啟動、擋門、`s2twp`、decision model 不退化，都在門檻內。
- 60 秒錄音的放開到送字（QW22）：高 load 時兩輪未通過（p95 5,631.5 與 8,400.7 ms）。第三輪區塊起訖 load ≤ 6，p95 2,588.8 ms，通過，但離上限 3,000 ms 只剩約 400 ms。
- 條件 5 與 5 秒句子（Z11）在 load ≤ 6 的重跑都通過。QW24 第三輪通過，但區塊結束時 load 11.6，仍標 PENDING。
- 門檻沒有放寬。
- 下一步：Stage 3 在安裝後的輸入法上重量 QW20、QW21、QW22。

## 共同條件

- 機器：MacBookPro18,3（Apple M1 Pro，32 GiB），macOS 26.3。
- 程式：HEAD `65a0116` 加上 commit `de22803` 的變更（量測時尚未提交）。量測後改了 `Sources/TaipoIMEApp/main.swift` 的宣告順序與測試，不影響量測工具。16:20Z 之後的重跑（c20b、long3、budget3）使用加上 `helper_p95` 輸出的 `taipo-asr-preview`（本報告後續 commit）。
- 設定 G：MLX `memoryLimit` 800,000,000 B（子程序常數），cache 上限 1,000,000,000 B（`load` 帶入）。
- 子程序：`xcodebuild` 建置，放進 scratchpad 的副本 app `Contents/Helpers/TaipoQwenHelper`（49,910,592 B）。shader `TaipoQwenHelper.metallib` sha256 前 16 碼 `d5c3a1fe249d9925`，與 Stage 0 相同。
- 模型：`mlx-community/Qwen3-ASR-0.6B-4bit`，Apache-2.0。量測用 scratchpad 裡的符號連結目錄（另外複製一份 `tokenizer.json`）。
- 語料：只用 Tier 1 公開語料。沒有讀 `private/`，也沒有讀 `user.json`。報告不含辨識文字。
- 時間是 UTC。load 是 `sysctl vm.loadavg` 的 1 分鐘值。除非另外註明，都是 1 輪、實測。
- 記憶體單位：MB = 10^6 B。2026-11-25 更正：量測時 `taipo-asr-preview` 以 1,048,576 B 為 1 MB（實際是 MiB）。本報告的 QW20、QW21 與子程序峰值數字已乘以 1.048576 換成 MB（推算自原始輸出，不是重量）。探測程式的 2,084.4 MB 來自 `QParent`，單位未查證，沒有換算。

## 建置與打包（實測）

- `swift build`（套件 `Packages/TaipoQwenHelper`）成功，383 s。`xcodebuild` 成功。
- 副本 app：`codesign --verify --strict --deep` 通過；`check-helper-signature.sh` 通過（`flags=0x2(adhoc)`）。另做一份開 hardened runtime 的副本，檢查腳本回傳 1（正向對照）。
- 拿掉 `TaipoQwenHelper.metallib`、保留輸入法的 `mlx-swift_Cmlx.bundle`：子程序回報 `loadFailed`（找不到執行環境），沒有改用輸入法的 shader。
- `scripts/install-ime.sh` 沒有執行。

## 量測結果

工具：`taipo-asr-preview --engine qwen`（區塊 long、budget、c20、c19、c17）、`taipo-asr transcribe／score`、`taipo batch`、Stage 0 探測程式 `QParent decide`。

| ID | 結果 | 門檻 | 判定 | 時間、load |
|---|---|---|---|---|
| QW19 parity | Swift 12.71／14.47／8.09%；Python 12.58／14.08／7.73%；差 +0.13／+0.39／+0.36 pp | ≤ 1.0 pp | 通過 | 15:53–15:59，9.8–19.6 |
| QW19 條件 2 | ΔMER CI：`ascend_mixed` [+1.63, +4.32]、`ascend_test` [+0.78, +4.82]、`common_voice_zh_tw` [−0.65, +2.23] | 前兩者下界 > 0；第三個上界 > 0 | 通過 | 同上 |
| QW20 | 合計 `phys_footprint` 取樣最高 1,014.2、1,033.1、1,088.6 MB（三輪 long）。取樣會漏掉峰值（子程序單獨最高 1,097.0 MB），所以保守值用兩個程序各自峰值的和：1,028.0、1,107.0、1,122.9 MB | ≤ 1,300 MB | 通過 | 14:11–14:23 load 5.4–31.0；14:57–15:18 load 7.1–38.0；16:21–16:31 load 5.5–9.0 |
| QW21 | 16 次「語音 → 閒置結束」：最多比基準多 13.7 MB；最後一次比第一次少 7.1 MB；每次子程序都不存在 | ≤ 基準 ＋ 20 MB，不上升 | 通過（load PENDING） | 14:53–14:55，5.4–9.8 |
| QW22 60 秒 | 第 1、2 輪：p50 2,951.5／2,618.5 ms，p95 5,631.5／8,400.7 ms。第 3 輪：p50 2,493.0、p95 2,588.8 ms（各 n=10，0 錯誤） | p95 ≤ 3,000 ms | 第 1、2 輪未通過（高 load）；第 3 輪通過（區塊起訖 load 5.5／5.8，區塊中最高 9.0） | 同 QW20 |
| QW22 5 秒（Z11） | 三輪 p50 254.2／230.1／224.1 ms；p95 1,013.2／766.7／267.7 ms（各 n=10） | p50 ≤ 400、p95 ≤ 700 ms | 第 1、2 輪 p95 未通過（高 load）；第 3 輪通過 | 14:23–14:35 load 16.4–23.0；15:18–15:30 load 7.7–9.2；16:31–16:33 load 5.8–11.6 |
| QW23 | 冷啟動到 `ready` p50 364.7、p95 415.8 ms（n=16） | p50 ≤ 800、p95 ≤ 1,200 ms | 通過（load PENDING） | 14:46–14:53，5.7–6.5 |
| QW23 第一次執行 | 371.9／373.3／383.4 ms（3 個新目錄，沒有 `tokenizer.json`） | p95 ≤ 2,000 ms | 通過 | 14:55–14:56，5.2–5.5 |
| QW24 預覽延遲 | 三輪 p50 660.2／574.0／568.8 ms；p95 1,179.2／937.4／933.6 ms | p50 ≤ 1,000、p95 ≤ 1,600 ms | 通過（load PENDING） | 同 Z11 |
| QW24 定稿增加 | 三輪 p95 −689.5／−413.0／+59.4 ms | ≤ 300 ms | 通過（load PENDING） | 同 Z11 |
| 條件 5（8 秒視窗） | 第 1 次：子程序推論 p50 337.1 ms（沒有輸出 p95）。重跑（加上 `helper_p95` 輸出）：p50 299.3、p95 364.9 ms（n=50）；父程序額外開銷 p95 0.3 ms | p50 ≤ 400、p95 ≤ 600 ms | 通過（重跑 load ≤ 6） | 第 1 次 14:35–14:46 load 6.5–9.0；重跑 16:20–16:21 load 3.5–5.9 |
| QW25 | 擋門整句擋掉 0 句（1,000 句）；開啟相對關閉 ΔMER CI [−0.20, +0.12]、[−0.63, +0.03]、[−1.62, +0.39] | 0 句；CI 含 0 或為正 | 通過 | 同 QW19 |
| QW26 | `common_voice_zh_tw`：`s2twp` 後 8.09%，未轉換 21.77% | 轉換後 ≤ 未轉換 ＋ 0.2 pp | 通過（證據弱，見下） | 同 QW19 |
| QW29 | `TAIPO_TOP=5`，1,508 列；HEAD 與 `ba3e718` 輸出位元組相同（sha256 前 16 碼都是 `033c18ff1253bbe3`） | 逐筆相同 | 通過 | 15:54 |
| 選字延遲（OD11 8a） | 1,057 個歧義列。第 1 次 p50 109.8、p95 120.3 ms（只記到結束時 load 8.6）。重跑 p50 113.6、p95 127.5 ms | p95 ≤ 300 ms | 延遲通過（重跑 load 3.4–5.1）；設定 G 未確認，見下 | 第 1 次 15:50–15:52；重跑 16:17–16:19 |

## 觀察

- **QW22 的餘裕小。** load 低時，10 次都落在 2,435.1–2,588.8 ms。高 load 時最慢 8,400.7 ms，第 2 輪還有 1 次子程序因逾時結束（`exits=timeout`），但 10 次都沒有錯誤。所以高 load 是前兩輪未通過的主因（實測），但正常 load 下只剩約 400 ms 餘裕。
- **QW24「定稿增加」前兩輪是負值。** 預覽開啟時子程序已經是熱的，所以定稿反而比較快。負值不代表預覽沒有成本（推論）。
- **`memoryLimit` 不是硬上限。** 子程序單獨最高 1,097.0 MB，超過 800 MB。合計保守值仍低於 1,300 MB。
- **修剪靜音會改變 Qwen 的字形。** `common_voice_zh_tw` 上，擋門開啟（修剪、分段）與關閉的輸出有 136／300 句不同。開啟時的未轉換 MER 是 21.77%，關閉時是 10.40%：開啟時輸出更多簡體字。經 `s2twp` 後差 −0.58 pp，CI 含 0。
- **QW26 的證據弱。** 「未轉換」是拿簡體輸出直接對繁體參考文字計分，所以簡體字一定算錯。它不能證明 `s2twp` 沒有改壞原本就正確的繁體字。
- **選字探測不一定在設定 G 下執行。** 探測程式 `QParent decide` 的原始碼讀 `QH_MEMLIMIT_MB` 並放進 `load`，`QHelper` 原始碼也會套用它。但 `QParent` 執行檔（15:29 建置）早於目前的原始碼（17:39 修改），無法證明執行檔含這段程式。同一次重跑的 8 秒預覽，探測子程序最高 2,084.4 MB，遠高於正式子程序的 1,097.0 MB（`QParent` 的單位未查證）。所以「設定 G」對探測程式只是推論，可能不成立。延遲數字仍然有效，但只能代表探測程式。
- **選字探測的第一次執行崩潰。** `decision/cands.jsonl` 含 `-Infinity`，JSON 解析失敗。改用 Stage 0 已清理的 `cands-swift.jsonl` 後成功。

## QW15：真實子程序的父程序監看（實測）

工具：scratchpad `stage2-034/scripts/orphan_parent.py`（扮演輸入法，啟動副本 app 的 `TaipoQwenHelper`，送 `load`，再等待被 `kill -9`）。時間約 14:10Z，load 沒有記錄。各 1 次：

- 閒置的子程序：父程序被 `kill -9` 後 0.04 s 內不存在。
- 解碼中的子程序（送出 10 秒合成訊號後）：0.04 s 內不存在。
- 正向對照：父程序存活時子程序存在。

這補上 Stage 1 留下的 QW15 後半（真實子程序）。QW27 的後半（子程序原始碼靜態檢查）由 `qw27QwenHelperSourceStaticCheck` 測試補上。

## 先失敗測試（Part B）

工具：scratchpad `stage2-034/mutateB.py`。每個 mutant 先在記憶體內套用，建置後跑 `TaipoVoiceTests`，再還原原文。9 個 mutant 全部被殺：

- `QH-PRINT`：子程序加一行 `print(`。
- `QH-MEM`：`memoryLimit` 改成 900,000,000。
- `QH-ORDER`：先載入權重，再設上限。
- `QH-WATCH`：先啟動父程序監看，再準備通道。
- `S-BREEZE`：`setExperimentalEngine` 接受 Breeze。
- `S-WEIGHTS`：不檢查 `.safetensors`。
- `IME-QWEN`：輸入法把 Qwen 接到 SenseVoice 的子程序路徑。
- `INST-MTL`：`install-ime.sh` 把 shader 複製成 `default.metallib`（後續 commit）。
- `INST-CHECK`：`install-ime.sh` 不檢查 Qwen 子程序的簽章（後續 commit）。

第一次跑時每個 mutant 都同時讓 C10 失敗。原因是新的 `static let qwen` 放在 `senseVoice` 與 `recognizer` 之間，C10 數到 3 個 `voiceLog.notice(`。改把宣告移到 `recognizer` 之後，重跑後每個 mutant 只被對應的測試殺掉。

沒有做的 mutant：子程序自己的 `modelComplete`。根套件的測試不會執行子程序原始碼，只有靜態檢查。

## 關卡（`de22803` 提交前）

- `swift test`：342 個測試全部通過。
- `swift run taipo-dev check-traceability`：`traceability ok: 223 IDs`。
- `swift run taipo-dev render-test-plan --check`：回傳 0。
- 時間 16:05–16:06Z，load 9.7–20.9。

## `install-ime.sh` 的檢查

- 腳本沒有執行。`bash -n` 語法檢查通過。
- 腳本用的產物路徑（`TaipoQwenHelper`、`mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib`）與 scratchpad 實際 `xcodebuild` 產物的路徑相同。
- 測試 `installScriptBundlesQwenHelper` 檢查建置、複製、shader、簽章、檢查簽章的順序（本報告後續 commit）。

## 延到之後

- 選字的子程序協定框（Behavior 16 端對端）與 QW31。
- QW28（Owner 真機）。
- 在安裝後的輸入法上量 QW20、QW21（Stage 3）。
- QW24 在整個區塊 load ≤ 6 時重量。

## 安裝（Owner 執行）

1. 把模型檔放進 `~/Library/Application Support/Taipo/models/mlx-community-Qwen3-ASR-0.6B-4bit/`：`config.json`、`vocab.json`、`merges.txt`、`tokenizer_config.json`、`model.safetensors`。`model.safetensors` 是 708,236,945 B。目錄必須可寫。2026-11-25 更正：原本漏了 `tokenizer_config.json`（Stage 2 驗證 B1）。
2. 在 repo 根目錄執行 `scripts/install-ime.sh`。
3. 在設定畫面開啟「實驗功能：使用實驗語音引擎」，並把「實驗引擎」選成 Qwen3-ASR-0.6B。
