# Spec 033 Stage 1 報告（2026-11-24）

範圍：Spec 033 Stage 1（協定、子程序、假子程序，只有單元測試）。不接入輸入法，不改 `scripts/install-ime.sh`，不改 `VoiceRecognizerRouter`。

機器：MacBookPro18,3（M1 Pro），macOS 26.3（`sw_vers`），Swift 6.3.1（Xcode 26.4.1）。同機有其他 agent 在跑。

Commit：程式與測試在 `0bc156a`，本報告與 spec 紀錄在其後的 commit。mutant 與第一次完整 `swift test` 在 commit 前的工作樹上執行；`git diff 0bc156a HEAD -- Sources Tests Package.swift` 只有下方「補充」所列的測試變更。

## 結論

- C1–C16、C23 都有具名測試，全部通過（實測）。
- 每個 C ID 一個 mutant，共 17 個，加 1 個「未實作」stub：18 個全部被抓到（實測）。另有 1 個補充 mutant（見「補充」），也被抓到。
- Gates（本次最終工作樹）：`swift test` 291 個測試通過；`check-traceability` 223 個 ID 通過；`render-test-plan --check` 通過。執行 `swift test` 時，未追蹤的 `docs/research/vcore-fable-sherpa-onnx-independent-review.md` 暫時移到 scratchpad，跑完立即移回。
- Spec 031 J18 低負載重測：沒有做。原因見下。

## Step 0：Spec 031 J18 低負載重測（未量測）

- 條件：1 分鐘 load ≤ 6 才開始，每 2 分鐘輪詢，最多 30 分鐘。
- 輪詢 15 次（05:16:05–05:44:05，Asia/Taipei，`sysctl vm.loadavg` 的 1 分鐘值）：8.89、10.45、11.12、7.70、12.92、10.20、7.84、9.89、8.35、6.85、8.90、9.46、6.86、9.98、8.86。最低 6.85，沒有一次 ≤ 6。
- 結果：跳過，Spec 031 Evidence 不修改。
- 備註：現有 release 版 `taipo-asr-preview` 建於 `420cea4`；`420cea4..dd5ad38` 之間 `Sources` 與 `Package.swift` 沒有變更，所以它可以代表 HEAD。

## 實作

- `Sources/TaipoVoiceHelperProtocol/VoiceHelperFrame.swift`：16 位元組標頭（magic `TVH1`、版本 1、類型、請求編號、內容長度，little-endian）。上限：1,920,000 個樣本、文字 65,536 位元組、`load` 內容 16,384 位元組。`error` 只帶代碼。
- `Sources/TaipoVoiceHelperProtocol/VoiceHelperRuntime.swift`：子程序與假子程序共用。
  - `prepareChannel()`：先以 `fcntl(F_DUPFD_CLOEXEC, 3)` 取得私有 fd，再把 fd 0–2 導到 `/dev/null`，之後才建立監看執行緒。
  - `watchParent`：只有 `getppid()` 改變或事件帶 `NOTE_EXIT` 時才 `_exit`；`kevent` 出錯時改用 `getppid()` 輪詢，不結束。
  - `VoiceHelperSpawn.spawn`：`posix_spawn` 加 `POSIX_SPAWN_CLOEXEC_DEFAULT`，只繼承 fd 0、1、2（fd 2 明確開 `/dev/null`）；父程序端 `FD_CLOEXEC`，請求端 `F_SETNOSIGPIPE`。
- `Sources/taipo-voice-helper/main.swift`：真正的子程序，依賴協定 target 與 `TaipoSherpa`，不寫任何 log。
- `Sources/taipo-voice-helper-fake/main.swift`：測試用假子程序，只依賴協定 target。依 plan 檔逐請求回應、延遲、崩潰、不讀、送錯誤框；`--intermediate` 模式當作 C14 的中介父程序。
- `Sources/TaipoVoice/VoiceHelperBackend.swift`：輸入法程序側的 `OfflineSenseVoiceBackend`。冷啟動與每個請求各有 10 秒期限（OD4），寫入也受期限限制；結束一律 `SIGKILL` 加 `waitpid(pid)`。
- `SenseVoiceRecognizer`：新增 `unload(reason:)`（預設實作呼叫 `unload()`，既有 backend 不受影響）、子程序結束時丟棄 backend（Behavior 5）、OD6 預覽不重啟。
- `VoicePrivacyLog.helperLaunchEvent`、`helperExitEvent`：只有 pid、毫秒、原因、`exit:`／`signal:`／`errno:` 狀態。

## C ID 狀態（實測，本次最終工作樹）

| ID | 測試 | 結果 | Mutant | 判定 |
| --- | --- | --- | --- | --- |
| C1 | `c1NoLaunchUntilNeeded` | 通過 | 建構時就載入 | caught |
| C2 | `c2LaunchOnceAndReuse` | 通過 | 不等 `ready` | caught |
| C3 | `c3IdleAndSwitchReap` | 通過 | `unload` 不結束子程序 | caught |
| C4 | `c4ReapBeforeBreezeLoad` | 通過 | 不 `waitpid` | caught |
| C5 | `c5SharedHelperAndGate` | 通過 | 每次請求都新建 backend | caught |
| C6 | `c6FrameCases`（10 列 case file）、`c6OtherFramesAndValidation`、`c6CapsThroughProcess` | 通過 | 長度上限 `<=` 改 `<` | caught |
| C7 | `c7SameOutputBothBackends` | 通過 | 拿掉 s2twp 轉換 | caught |
| C8 | `c8BackendNeutralImports` | 通過 | backend 檔加 `import TaipoSherpa` | caught |
| C9 | `c9CrashFailsClosedAndRecovers` | 通過 | 崩潰後保留 backend | caught |
| C10 | `c10LaunchFailure` | 通過 | 錯誤訊息帶執行檔路徑 | caught |
| C11 | `c11HelperLoadErrors` | 通過 | 缺 runtime 對應成一般載入失敗 | caught |
| C12 | `c12DeadlineBoundary`、`c12Timeouts` | 通過 | 期限縮成 1/10 | caught |
| C13 | `c13ProtocolErrors` | 通過 | 不檢查請求編號 | caught |
| C14 | `c14NoOrphans` | 通過 | 不啟動監看執行緒：只有「解碼中」失敗（1,007 ms 後子程序仍存在），閒置靠 EOF 仍通過 | caught |
| C15 | `c15PreviewDoesNotRelaunch` | 通過 | 拿掉預覽不重啟檢查 | caught |
| C16 | `c16ExternalKillBetweenRequests`、`c16PipeFlags` | 通過 | 拿掉 `F_SETNOSIGPIPE`：測試程序被 signal 13 結束 | caught |
| C23 | `c23HelperSourcesDoNotLog`（靜態）、`c23LifecycleLogFields` | 通過 | `helper_launch` 加家目錄欄位 | caught |

- 先失敗證據：測試與實作在同一工作階段寫成。fail-first 以「未實作」stub 取得：`helperBackendFactory` 一律拋錯時，`VoiceHelperProcessTests` 18 個測試中 16 個失敗（M-STUB）；不經過 factory 的 C14 與 `c16PipeFlags` 通過。協定與靜態檢查的先失敗證據是上表各自的 mutant。證據只存在 scratchpad，沒有進 repo。
- 另有一個不屬於任何 C ID 的 smoke 測試：真正的 `taipo-voice-helper` 載入本機 SenseVoice 並回應一次辨識（模型檔不存在時略過）。本機有模型檔，實際執行並通過。辨識文字沒有檢查或輸出。

## Behavior 13 的 hardened runtime 推論（實測，已確認）

- 方法：把 debug 版 `taipo-voice-helper` 複製到 scratchpad 兩份，一份 `codesign --sign -`，一份 `codesign --options runtime --sign -`，各送一個 `load` 框（本機 sherpa-onnx dylib 是 ad-hoc 簽章）。
- 結果：ad-hoc 那份回 `ready`；hardened runtime 那份回 `error`，代碼 3（載入失敗）。推論：library validation 擋下簽章者不同的 dylib。具體錯誤未取得，因為子程序不寫 log。

## Spec 與實際不符之處

- `Tests/TaipoVoiceTests/VoiceRecognizerRouterTests.swift` 不存在。既有 Z2、J7 測試用 `ManagedSpeechRecognizer` 假物件，無法「改用子程序 backend」。改由 C4、C5 在子程序 backend 上重跑同樣的情境；既有測試不改並通過。
- C12「T − 1 ms 回應成功」用真實程序無法穩定測。改為可注入時鐘測期限計算的兩側，真實程序用 T = 1 秒、0.3 秒回應與不回應。
- Behavior 6 只說「異常結束」。本實作照名詞定義：啟動失敗與 `load` 回 `error` 不擋預覽。這兩種情況的 `helper_exit` 原因記為 `launch_failed`。

## 第 2 輪：主 session 決定（2026-11-24）

主 session 依 Owner 授權的小決定回覆三個問題，順序照做：先改 spec，再寫會失敗的測試，最後改程式。

- 決定 1：任何子程序失敗之後（含啟動失敗與 `load` 回 `error`），預覽都不重新啟動子程序，只有定稿會。
- 決定 2：一個預算。一次請求（預覽或定稿）從開始到結束最多 10 秒，冷啟動算在內，辨識只能用剩下的時間。`VoiceHelperConfiguration` 只剩一個 `timeout`，另加可注入的時鐘 `now`。
- 決定 3：C9 不測 `abort`，只測 `exit 255` 與 `SIGKILL`。C15、C23 原本用 `abort` 的步驟也改成 `exit 255`；假子程序移除 `abort` 指令。

先失敗證據（實測，只改了設定欄位與時鐘、行為未改的工作樹）：

- C10：連續 5 次預覽之後，`launch_failed` 紀錄有 7 筆，期望 2 筆。這就是每次預覽都重啟一次的迴圈。補回執行檔後，預覽直接啟動了子程序。
- C11：5 次預覽都成功（每次都重新啟動子程序），子程序啟動次數 4，期望 3。
- C12 新測試 `c12OneBudgetForColdStartAndRequest`：冷啟動用掉 1.8 秒（時鐘位移）後，辨識仍拿到完整的 2 秒，沒有逾時；期望逾時。
- C9 改成不測 `abort` 後，在舊程式上照樣通過（它只拿掉一種情況）。

實作後：`VoiceHelper` 系列 24 個測試連跑 3 次都通過（1 分鐘 load 10.03、8.93、9.61）。

變更程式的 mutant（實測，8 個全部被抓到）：

| Mutant | 改了什麼 | 判定 |
| --- | --- | --- |
| M-C10b | 啟動失敗不擋預覽 | caught（C10、C11 都失敗） |
| M-C12b | 第一次辨識不沿用冷啟動的期限 | caught |
| M-C9、M-C10、M-C11、M-C12、M-C15、M-C23 | 與第 1 輪相同 | caught |

第 2 輪 gates（commit 前的最終工作樹；開始時 1 分鐘 load 35.77）：`swift test` 292 個測試通過（含 G19，執行期間未追蹤的 review 檔暫時移開、跑完移回）；`check-traceability` 223 個 ID 通過；`render-test-plan --check` 通過。

`load()`（只給 `taipo-asr` 與 `taipo-bench` 預先載入用，路由器不呼叫）之後沒有辨識，所以它結束自己的請求，下一個請求拿到完整的 10 秒（`endColdStartRequest()`）。

## 待決定（第 1 輪，已由第 2 輪決定）

- 模型持續載入失敗時，每次預覽都會啟動一次子程序（每 0.4 秒）。是否也把 `load` 回 `error` 算進 OD6？
- 冷啟動的定稿最多可佔住路由器閘門 20 秒（冷啟動 10 秒加請求 10 秒，照 OD4），但 `VoiceSession` 10 秒就放棄。是否把兩個期限合併成 10 秒？
- C9 的 `abort` 會讓 macOS 為假子程序產生崩潰報告（`~/Library/Logs/DiagnosticReports`）。若 CI 或本機不想累積報告，可改用 `exit` 與 `SIGKILL` 兩種。

## 證據位置（scratchpad，不進 repo）

- Mutant 結果與 log：`<scratchpad>/mut/out/results.json`、`<scratchpad>/mut/out/M-*.log`
- 完整 `swift test` 輸出：`<scratchpad>/swifttest-full.log`
- J18 輪詢紀錄：`<scratchpad>/j18/polls.log`
- Hardened runtime 檢查：`<scratchpad>/hr/drive.py`

## 補充（`0bc156a` 之後）

- C23 靜態檢查加入 `Sources/TaipoSherpa`（它也連結進子程序）：沒有 log 呼叫，檢查通過。
- C11 加一段：`transcribe` 回 `error` 時子程序保留，不記 `helper_exit`，下一個請求用同一個子程序。Mutant「回 `error` 就結束子程序」被抓到。
- 穩定性：`swift test --skip-build --filter VoiceHelper` 連跑 5 次（23 個測試），5 次通過，每次約 10.8–11.2 秒；1 分鐘 load 16.90、15.52、15.12、13.57、11.79。
- SIGPIPE：在忽略 SIGPIPE 的 shell（`trap '' PIPE`）下執行 `c16ExternalKillBetweenRequests` 仍通過，測試程序內 SIGPIPE 仍是預設動作（實測一次）。

## 負載

1 分鐘 load 只在這些時間取樣（`uptime`）：05:47 11.53、05:52 14.83（5 分鐘 30.01）、05:54 84.48。mutant 執行期間沒有取樣。時間數字（例如 C14 的 1,007 ms）只代表這個負載下的單次結果。

## 第 3 輪：驗證者回饋（2026-11-24，`840f015` → `ad7a65b`）

### 缺陷：過期的冷啟動期限（C12、Behavior 9）

- 原因：`VoiceHelperBackend.transcribe` 在清除 `coldStartDeadline` 之前先呼叫 `checkSampleCount`。冷啟動後第一個請求若超過樣本上限，就留下過期的期限。下一個正常請求一開始就逾時，健康的子程序被結束。
- 修正：`transcribe` 在 guard 之後立刻取得期限，並以 `defer { coldStartDeadline = nil }` 清除，涵蓋每一條結束路徑。
- 具名測試：`c12OverCapFirstRequestClearsColdStartDeadline`（T = 1 秒；1,920,001 個樣本被拒且子程序留著；等 1.3 秒；8,000 個樣本成功；沒有 `timeout` 紀錄；只啟動一次）。
- Fail-first（實測，`840f015` 加上新測試，1 次，07:05，1 分鐘 load 7.17）：`Caught error: .transcriptionFailed("語音子程序逾時")`。輸出：`<scratchpad>/round3/failfirst-D1.log`。修正後 33 個 VoiceHelper 測試全部通過。
- Spec：Behavior 9 加一條日期註明的釐清（第一個請求不論如何結束都結束冷啟動預算）。

### `launch_failed` 紀錄行與路徑

- 驗證者的說法不符合程式：`840f015` 的 `helper_exit reason=launch_failed` 行只有 `status=errno:<n>`，不含執行檔路徑。程式不需修改。
- 補上具名測試 `c23LaunchFailedLineHasNoPath`：那一行存在且只有一行，不含 `/`，不含執行檔名，以 `status=errno:2` 結尾。驗證者的 O12 mutant（把路徑加進這一行）被它抓到（見下表）。

### 存活 mutant 的具名測試

假子程序（`Sources/taipo-voice-helper-fake/main.swift`）新增：`fdinfo`（回報 fd 0–2 是否為 `/dev/null`、協定 fd 是否 close-on-exec、測試開啟的檔案是否被繼承）、`textSplit`（一個回應分三次寫出）、`TAIPO_FAKE_HELPER_SIGNAL_PROBE`（只讓父程序監看執行緒收到 SIGUSR1，使 `kevent` 回 `EINTR`）。

驗證者 `mutate.py` 原樣複製到 `<scratchpad>/mut-v/` 執行（實測，`ad7a65b`，各 1 次，07:07–07:15，filter `VoiceHelper`，每個 mutant 開始時的 1 分鐘 load 列在表中）。每次結束都沒有殘留子程序，工作樹都乾淨。

| Mutant | 內容 | 結果 | 抓到它的測試 | load |
|---|---|---|---|---|
| O2 | `kevent` 錯誤當成父程序結束 | 抓到 | `c14KeventErrorIsNotParentExit` | 122.81 |
| O3 | `F_DUPFD` 取代 `F_DUPFD_CLOEXEC` | 抓到 | `c23HelperFileDescriptorLayout` | 77.34 |
| O4 | fd 0–2 不導到 `/dev/null` | 抓到 | `c23HelperFileDescriptorLayout` | 52.21 |
| O5 | 拿掉 `POSIX_SPAWN_CLOEXEC_DEFAULT` | 抓到 | `c23HelperFileDescriptorLayout` | 36.77 |
| O6 | `terminate()` 不關 pipe | 抓到（fd 多 60） | `c3NoFileDescriptorLeak` | 24.46 |
| O7 | `load()` 不呼叫 `endColdStartRequest()` | 抓到 | `c12LoadEndsColdStartRequest` | 17.25 |
| O8 | 正常卸載不解除預覽封鎖 | 抓到 | `c15NormalUnloadLiftsPreviewBlock` | 18.30 |
| O12 | `launch_failed` 行帶路徑 | 抓到 | `c23LaunchFailedLineHasNoPath` | 11.93 |
| O15 | 輸入法程序假設一次 `write` 送完 | 抓到 | `c6LargePayloadsAndSplitFrames` | 8.71 |
| O16 | 子程序假設一次 `read` 讀滿 | 抓到 | `c6LargePayloadsAndSplitFrames` | 9.30 |
| O23 | 子程序在請求 pipe EOF 時不結束 | 抓到 | `c14HelperExitsOnEOF` | 12.56 |
| O9 | 成功重啟不解除預覽封鎖 | 存活（驗證者判定為等價） | — | 16.68 |
| O18 | backend 沒有自己的上限檢查 | 抓到（回歸） | C6、C12、C23 | 10.50 |
| O24 | 第一個辨識不用冷啟動期限 | 抓到（回歸） | `c12OneBudget` | 13.65 |

說明：

- O15 與 O16 都只用 1 個測試抓到，因為兩者都是在 1,920,000 個樣本往返時失敗（逾時或異常結束）。`textSplit` 驗證輸入法程序的讀取端可以接受分段回應。
- `c3NoFileDescriptorLeak` 的容許量是少於 15 個 fd（推論：同一程序中平行執行的其他測試可能開啟少量 fd）。O6 多出 60 個。

### Spec 文字更正

- Acceptance 的測試計畫段落原本引用不存在的 `VoiceRecognizerRouterTests.swift`。現在改為：`SenseVoiceFlagTests.swift`、`VoicePreviewRouterTests.swift`、`VerifiedRegressionTests.swift` 的既有 Z2、J7 測試維持原樣並通過；C4、C5 在子程序 backend 上重跑這些情境。

### Gate（實測，`ad7a65b`，MacBookPro18,3）

- `swift run taipo-dev check-traceability`：`traceability ok: 223 IDs`。
- `swift run taipo-dev render-test-plan --check`：exit 0。
- `swift test` 3 次（07:16–07:20，開始時 1 分鐘 load 14.28、80.73、61.51）：每次 301 個測試通過，0 失敗。三次都把 `docs/research/vcore-fable-sherpa-onnx-independent-review.md` 移到 scratchpad，跑完立刻移回。G19 在三次中都通過。
- 每次跑完 `pgrep -fl taipo-voice-helper` 都沒有輸出（沒有殘留子程序）。

### 證據位置（scratchpad，不進 repo）

- D1 fail-first：`<scratchpad>/round3/failfirst-D1.log`
- Mutant：`<scratchpad>/mut-v/run.log`、`<scratchpad>/mut-v/out/results.json`、`<scratchpad>/mut-v/out/O*.log`
- 完整 `swift test` ×3：`<scratchpad>/round3/fulltest{1,2,3}.log`、`<scratchpad>/round3/gates.log`

## 第 4 輪：驗證者第 2 次驗證後的測試缺口（2026-11-24，`55201a8` → `a825fd2`）

驗證者在 `55201a8` 判定 Stage 1 PASS，並留下 3 個不擋 merge 的測試缺口。本輪補上具名測試，程式碼不變。

- N3（子程序回 `error` 時不清除冷啟動期限）：新增 `c12HelperErrorClearsColdStartDeadline`（T = 1 秒；`ready` 後第一個請求得到 `error`，子程序留著；等 1.3 秒；正常請求成功；沒有 `timeout` 紀錄）。
- N8（啟動失敗時不關父程序的兩個 pipe 端）：`c3NoFileDescriptorLeak` 加上 10 次啟動失敗（執行檔不存在），並檢查有 11 行 `launch_failed`。
- N7（每次正常卸載漏 1 個 fd）：`c3NoFileDescriptorLeak` 的容許量由 `< 15` 改為 `<= 2`。驗證者實測 8 次差值都是 0。

驗證者的 `mutate2.py` 原樣複製到 `<scratchpad>/mut-a/` 執行（實測，`a825fd2`，各 1 次，08:14–08:17，filter `VoiceHelper`）：

| Mutant | 結果 | 抓到它的測試與失敗訊息 | 開始時 1 分鐘 load |
|---|---|---|---|
| N3 | 抓到 | `c12HelperErrorClearsColdStartDeadline`：`Caught error: .transcriptionFailed("語音子程序逾時")` | 36.47 |
| N7 | 抓到 | `c3NoFileDescriptorLeak`：`(after - before → 10) <= 2` | 35.92 |
| N8 | 抓到 | `c3NoFileDescriptorLeak`：`(after - before → 20) <= 2` | 35.52 |

每個 mutant 結束後工作樹乾淨，沒有殘留子程序。修改前的 HEAD 上這些測試都通過（HEAD 本身正確，缺口只在測試）。

Gate（實測，`a825fd2`，08:18 開始，1 分鐘 load 39.08）：`check-traceability` 223 IDs ok；`render-test-plan --check` exit 0；`swift test` 302 個測試通過，G19 通過（review 檔移到 scratchpad 後立即移回）；沒有殘留子程序。另外 VoiceHelper 測試在 `a825fd2` 連跑 3 次都通過（34 個測試）。
