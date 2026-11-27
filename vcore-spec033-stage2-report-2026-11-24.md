# Spec 033 Stage 2 報告：輸入法接入子程序與量測工具（2026-11-24）

## 結論

- 輸入法程序現在以 `Taipo.app/Contents/Helpers/TaipoVoiceHelper` 執行 SenseVoice。實驗旗標、路由器閘門、預覽准入與引擎選擇都不變。
- `scripts/install-ime.sh` 會建置、複製、簽章並檢查子程序。本報告沒有執行這個腳本；以 scratchpad 中的 `.app` 照同樣指令演練。
- `taipo-asr-preview --helper` 量測兩個程序合計的 CPU 與 `phys_footprint`。不加 `--helper` 時輸出不變。
- Stage 2 量測（工具層級，不是安裝後的輸入法）：C17、C18、C20、J17–J20、Z11 都在預算內（J17–J20、Z11、C20 各 1 輪）。C19 冷啟動 p95 在 3 輪中有 1 輪是 1,222.0 ms，超過 1,200 ms（見下）。
- Spec 030、031 的量測定義沒有修改（OD8：Stage 3 之後才改）。

## Stage 2 改動

| 檔案 | 改動 |
|---|---|
| `Sources/TaipoIMEApp/main.swift` | `VoiceState.senseVoice` 改用 `SenseVoiceRecognizer.helperBackendFactory`，路徑為 `VoiceHelperConfiguration.bundledExecutableURL(appBundle: Bundle.main.bundleURL)`；`helper_launch`、`helper_exit` 寫到 voice log。 |
| `Sources/TaipoVoice/VoiceHelperBackend.swift` | 新增 `VoiceHelperConfiguration.bundledHelperName`、`bundledExecutableURL(appBundle:)`、`VoiceHelperRequestTiming` 與 `onRequestTiming`（只給量測工具用，輸入法程序不設定）。 |
| `scripts/install-ime.sh` | `swift build -c release --product taipo-voice-helper`；複製到 `Contents/Helpers/TaipoVoiceHelper`；先單獨 ad-hoc 簽章，再 `--deep` 簽 bundle；`codesign --verify --strict --deep`；子程序帶 hardened runtime 時中止。 |
| `Sources/taipo-asr-preview/main.swift` | `--helper`、`--block budget|c17|c19|c20`、`--cycles`、`--cold`、`--idle-seconds`。 |

`defaultMakeBackend` 仍是同程序 backend（spec Stage 2 實作紀錄的釐清）。理由：不加 `--helper` 的工具輸出必須維持 Spec 030、031 的定義，而且需要同程序的對照。

`VoiceHelperBackend.swift` 中驗證者 mutant 會比對的行有改動：`case let .text(text, _):` 改為 `case let .text(text, helperMs):`；`let response: VoiceHelperFrame.Response` 之後多了 `let sentAt = ...`。`mutate2.py` 的 N3 與依賴 `SEND` 字串的 mutant 需要更新比對文字。

## 具名測試與 fail-first

| 測試 | ID | 用途 |
|---|---|---|
| `c10BundledHelperPath` | C10 | 路徑是 `<app>/Contents/Helpers/TaipoVoiceHelper`；bundle 有子程序時辨識成功，沒有時是 `launch_failed`。 |
| `c10IMEUsesBundledHelper` | C10 | 靜態檢查：輸入法程序用 `helperBackendFactory` 與 bundled 路徑，並把 voice log 傳給它；不設定 `onRequestTiming`；正向對照：函式庫預設仍是 `defaultMakeBackend`。 |
| `c10InstallScriptBundlesHelper` | C10 | 靜態檢查：腳本依序建置、複製、簽子程序、簽 bundle、`--verify --strict --deep`、安裝；沒有 `--options runtime`。 |
| `c20RequestTimingHook` | C20 | 每個成功的 `transcribe` 回報樣本數、來回時間與子程序自報時間；`error` 回應不回報。 |

Mutant（實測，各 1 次，08:24–08:31，以驗證者的 `mutate.py` 驅動，S1–S3、S6–S8 在 `dd80ecc`，S4、S5 在 `47e4771`）：8 個全部被具名測試抓到，0 個編譯錯誤，每次結束工作樹乾淨、沒有殘留子程序。

| Mutant | 內容 | 抓到它的測試 | 開始時 1 分鐘 load |
|---|---|---|---|
| S1 | 輸入法程序保留同程序 backend | `c10IMEUsesBundledHelper` | 11.23 |
| S2 | 子程序生命週期紀錄不寫到 voice log | `c10IMEUsesBundledHelper` | 7.94 |
| S3 | 在 `Contents/MacOS` 找子程序 | `c10BundledHelperPath` | 9.77 |
| S4 | 腳本不打包子程序 | `c10InstallScriptBundlesHelper` | 11.51 |
| S5 | 子程序以 hardened runtime 簽章 | `c10InstallScriptBundlesHelper` | 10.67 |
| S6 | 檢查不加 `--deep` | `c10InstallScriptBundlesHelper` | 12.73 |
| S7 | 不呼叫計時回報 | `c20RequestTimingHook` | 11.64 |
| S8 | 子程序時間被來回時間取代 | `c20RequestTimingHook` | 13.07 |

## 打包演練（不執行 `install-ime.sh`）

- 在 `<scratchpad>/stage2/rehearsal/Taipo.app` 照腳本的指令執行：`swift build -c release --product taipo-voice-helper`、複製、`codesign --force --sign -`、`codesign --force --deep --sign -`、`codesign --verify --strict --deep`（實測，`47e4771`，1 次）。結果：檢查通過；子程序 `flags=0x2(adhoc)`，沒有 runtime。
- 發現：bundle 的 `--deep` 簽章會重簽子程序並換掉單獨簽章時給的 `--identifier`。所以腳本不再設定 identifier（`47e4771`）。
- 下面所有 `--helper` 量測都用這個演練 bundle 裡已簽章的子程序。它能載入 `~/Library/Application Support/Taipo/runtimes/` 的 sherpa-onnx dylib，並完成辨識。

## 量測

共同條件：MacBookPro18,3（M1 Pro）。工具 `.build/release/taipo-asr-preview`，原始碼與 `0afa0a6` 相同（`dd80ecc` 之後量測工具與 `Sources/` 沒有改動）。語料：`common_voice_zh_tw` 前 10 句 ≤ 5 秒的公開 WAV，即時速度餵入；I = 0.4 秒、W = 8 秒；SenseVoice int8，4 執行緒。每個區塊都等到 1 分鐘 load ≤ 6 才開始（每 60 秒輪詢一次，每個區塊最多等 30 分鐘）。另一個 agent 同時在跑 MLX 評估，load 在區塊中常會升高；表中列出開始與結束時的 1 分鐘 load。每個區塊結束後 `pgrep -x TaipoVoiceHelper` 都沒有輸出。

單位檢查（實測）：
- `proc_pid_rusage` 的子程序 CPU（換算 mach tick）與回收後的 `RUSAGE_CHILDREN` 相符：c17 第 1 輪 46.003 s 對 46.599 s，第 2 輪 45.730 s 對 46.160 s。
- `phys_footprint` 與 `/usr/bin/footprint` 相符（smoke 執行，1 次）：子程序 600 MB 對 600 MB，量測程序 18 MB 對 `self_mb=18.2`。

### 結果（實測，每列是 1 次區塊執行）

| ID | 目標 | 輪 | 時間 | 1 分鐘 load 開始→結束 | 結果 | 判定 |
|---|---|---|---|---|---|---|
| C19 冷啟動 | p50 ≤ 800 ms、p95 ≤ 1,200 ms | 1 | 08:42–08:44 | 5.66→14.41 | p50 654.8、p95 743.7、max 765.1 ms（n = 20） | 通過 |
| C19 冷啟動 | 同上 | 2 | 09:50–09:52 | 4.90→6.88 | p50 687.1、p95 **1,222.0**、max 1,298.6 ms（n = 20） | p95 超過 22 ms |
| C19 冷啟動 | 同上 | 3 | 11:17–11:19 | 5.00→13.33 | p50 700.3、p95 826.3、max 895.1 ms（n = 20） | 通過 |
| C19 首次定稿 | p95 ≤ 1,900 ms | 1／2／3 | 同上 | 同上 | p95 832.2／1,349.9／920.6 ms（各 n = 20，0 錯誤） | 通過 |
| C20 8 秒視窗 | p50 ≤ 5 ms、p95 ≤ 20 ms | 1 | 08:46–08:47 | 5.54→6.52 | IPC 額外延遲 p50 0.3、p95 2.3、max 3.5 ms（n = 50；來回 p50 117.5、子程序 p50 117.1 ms） | 通過 |
| C20 60 秒樣本 | p95 ≤ 30 ms | 1 | 同上 | 同上 | p50 1.6、p95 4.6 ms（n = 10；來回 p50 1,340.6 ms） | 通過 |
| C17 | 子程序不存在；≤ 基準 ＋ 20 MB 且 ≤ 500 MB；不隨次數上升 | 1 | 08:58–09:00 | 5.36→12.95 | 16 次都是 `reason=idle`，子程序都不存在；基準 6.5 MB，閒置後最大 20.6 MB（＋14.1），最後 13.2 MB（比第 1 次低 7.3） | 通過（工具層級） |
| C17 | 同上 | 2 | 10:46–10:48 | 3.94→9.70 | 16 次都是 `reason=idle`，子程序都不存在；基準 6.5 MB，最大 19.7 MB（＋13.2），最後 12.7 MB | 通過（工具層級） |
| C18 | 同一時刻兩程序合計 ≤ 850 MB | 1／2 | 同 C17 | 同 C17 | 取樣最大和 731.3／671.7 MB；上界（兩者生命週期峰值相加）731.3／678.6 MB | 通過（工具層級） |
| J17 | p50 ≤ 500、p95 ≤ 900 ms | 2 | 11:10–11:12 | 5.81→5.09 | p50 264.8、p95 448.4 ms（n = 3,500） | 通過 |
| J18 | 兩程序合計平均 ≤ 150%、尖峰 ≤ 400%；60 秒與 10 秒預覽差 ≤ 20% | 2 | 同上 | 同上 | 平均 130.0%、1 秒尖峰 169.5%；預覽 142.8→137.0 ms（95.9%） | 通過 |
| J19 | 增加 p50 ≤ 50、p95 ≤ 200 ms | 2 | 同上 | 同上 | p50 −7.0、p95 106.1 ms（各 n = 10，0 錯誤） | 通過 |
| J20 | 兩程序合計峰值 ≤ 850 MB | 2 | 同上 | 同上 | 長錄音取樣最大和 498.0 MB；上界 625.6 MB（本程序 22.3 ＋ 子程序 603.3） | 通過 |
| Z11 | p50 ≤ 400、p95 ≤ 700 ms | 2 | 同上 | 同上 | 預覽關、熱載入、≤ 5 秒：p50 79.4、p95 112.6 ms（n = 10） | 通過 |

C19 的解讀：
- 3 輪共 60 次冷啟動中，只有第 2 輪的 p95 超過。第 2 輪的 load（4.90→6.88）與第 1、3 輪相近。
- 每輪 n = 20，p95 是第 19 大的值，所以 2 次慢的冷啟動就會讓 p95 超過。第 2 輪的 max 是 1,298.6 ms。
- 原因沒有確認（推論：另一個 agent 的 MLX 評估讓 load 在區塊中短暫升高，而冷啟動要讀取並初始化模型）。
- 請主 session 決定：C19 以 3 輪合計（60 次）判定，或在 Stage 3 的真機上重量。

同程序對照（不加 `--helper`，1 次，09:38–09:40，load 5.42→16.76；區塊中 load 升高，只作參考）：J17 p50 294.1、p95 523.6 ms；J18 平均 126.1%、尖峰 164.7%；J19 預覽關 p50 114.5、p95 334.4 ms；J20 `peak_rss_mb` 599.0。子程序模式的 `peak_rss_mb` 只有本程序（28.1），所以兩種模式的記憶體要比 `phys_footprint` 合計，不能比 RSS。

## Gate（實測，MacBookPro18,3）

- Part B 程式碼（`0afa0a6`，08:33，1 分鐘 load 6.57）與本報告（`de71689`，11:51，1 分鐘 load 10.46）各跑一次：`check-traceability` 223 IDs ok；`render-test-plan --check` exit 0；`swift test` 306 個測試通過；G19 通過（review 檔移到 scratchpad 後立即移回）；沒有殘留子程序。
- 量測期間另一個 session 在同一分支 commit 了 Spec 034 與研究文件（`fde3691`–`320891b`）。這些 commit 沒有改 `Sources/` 或 `scripts/install-ime.sh`，所以量測的程式不變。

## 沒有量測或還沒判定的部分

- budget 第 1 輪（09:00–09:30 輪詢，最低 6.50）與 c20 第 2 輪（09:52–10:22，最低 6.13；11:18–11:48 再試一次，最低 6.11）：30 分鐘內沒有 1 分鐘 load ≤ 6 的時段，沒有量測。所以 J17–J20、Z11 與 C20 各只有 1 輪。
- C17、C18 是量測工具這個程序加子程序的數字，不是安裝後的輸入法程序。輸入法程序本身的基準記憶體較大（AppKit、字典、決策模型），Stage 3 才能判定 Z10 的 500 MB。
- 閒置 120 秒的真實路徑沒有在 Stage 2 量測（工具用 3 秒閒置期限走同一條 `reason=idle` 路徑），由 C24 確認。

## Owner 在 Stage 3 要做的事

1. 同意後執行 `scripts/install-ime.sh`（會結束並重新啟動輸入法）。
2. 確認打包：`codesign --verify --strict --deep "$HOME/Library/Input Methods/Taipo.app"` 沒有輸出；`codesign -d --verbose=2 "$HOME/Library/Input Methods/Taipo.app/Contents/Helpers/TaipoVoiceHelper"` 的 flags 沒有 `runtime`。
3. C24：執行 `log stream --level info --predicate 'subsystem == "com.unknowntpo.inputmethod.Taipo" AND category == "voice"'`。開啟 SenseVoice 實驗旗標，說一句話，應看到 `helper_launch`。閒置 120 秒後應看到 `helper_exit reason=idle`，之後 `pgrep -x TaipoVoiceHelper` 沒有輸出。log 中不應有辨識文字。
4. C22：說一句話讓子程序存在，執行 `pkill -9 -x Taipo`，1 秒後 `pgrep -x TaipoVoiceHelper` 沒有輸出。輸入法重新啟動後，下一句語音正常送字。
5. C17：重新啟動輸入法後、第一次語音前，記錄 `footprint -p $(pgrep -x Taipo | head -1)` 的 `phys_footprint` 作為基準（前提：這個輸入法程序沒有載入過 Breeze）。之後 16 次「說一句話 → 等 120 秒閒置結束」，每次結束後再量一次。判定：子程序不存在；輸入法程序 ≤ 基準 ＋ 20 MB 且 ≤ 500 MB；不隨次數上升。
6. C18：說一句話時同時量 `footprint -p <Taipo pid>` 與 `footprint -p $(pgrep -x TaipoVoiceHelper)`，兩者相加 ≤ 850 MB。
7. 確認 C10：暫時把 `Contents/Helpers/TaipoVoiceHelper` 改名，說一句話應顯示可讀錯誤、不改用 Breeze；改回後下一句正常。
8. Stage 3 通過後，依 OD8 在同一個 PR 修改 Spec 030 Z10、Z11 與 Spec 031 J18、J20 的量測定義。

## 證據位置（scratchpad，不進 repo）

- 量測輸出：`<scratchpad>/stage2/measure/*.out`；輪詢與區塊時間：`<scratchpad>/stage2/measure/run.log`、`run2.log`
- 打包演練：`<scratchpad>/stage2/rehearsal.log`
- Mutant：`<scratchpad>/mut-s2/run.log`、`<scratchpad>/mut-s2/out/`
- Gate：`<scratchpad>/stage2/gate-B.log`、`<scratchpad>/stage2/gate-C.log`、`<scratchpad>/stage2/fulltest-B.log`、`<scratchpad>/stage2/fulltest-C.log`
