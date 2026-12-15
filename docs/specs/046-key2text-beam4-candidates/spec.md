# Spec 046：Key2Text `.cpuOnly` Beam=4 Top-4 候選列與按鍵導引英文空白還原

Status: Active（2026-12-03 Owner 核准 OD1–OD3=A；2026-12-04 Owner 重核 OD2 納入 `lp_alpha = 1.2` 與 0-MB 按鍵英文詞覆蓋加分 `0.8`、重核 OD3 納入選配 macOS `SharedDecoderStepB4.mlmodelc` 並保留 5 檔順序退回給既有安裝／iOS，且核准 FB3 協作取消在途 Beam=4；Slice 3 安裝打包另行申請）
Date: 2026-12-03（修訂：2026-12-04）
Traceability: enforced
Builds on: Spec 043（CoreML Key2Text 整句模式與子程序）、Spec 002（`CompositionSession`）、Spec 014（候選窗數字選字）、Spec 036（逐字改選與學習規則）、Spec 044（打字紀錄相容性）

## 名詞

- **Beam=4 解碼（順序 `batch=1×4` 退回與選配 `batch=4` 批次加速）**：Encoder 只執行一次，共用唯讀 `cross_k` / `cross_v`；既有 5 檔資料夾採順序 `batch=1×4`（利用 CoreML 每次 `prediction(from:)` 配置新 `self_k_out` / `self_v_out` 零拷貝分岔 KV cache），若資料夾含選配 `SharedDecoderStepB4.mlmodelc` 則自動以每步 1 次 `batch=4` 推理加速。
- **按鍵導引英文空白還原（Keystroke-guided ASCII space restoration）**：根據使用者實際輸入的 `keys` 中以空白隔開的英文詞序列，將模型輸出中被黏連的連續 ASCII 英文 run 還原為原始分詞空白，保留模型輸出的大小寫。
- **非對稱解碼模式（OD1=A）與協作取消（FB3）**：150 ms 停頓時請求 Beam=4（至多 4 筆去重候選），填入候選列 `#1–#4`；Enter 與標點 200 ms 同步 commit-wait（Spec 043 FK3 例外）維持 Greedy `beam=1` 快速路徑，若此時另有舊 buffer 的 Beam=4 仍在執行，client 立即送出 `cancel` (`0x02`) 協作中斷舊 Beam=4，避免 Enter 卡在過期解碼之後。

## Intent

開啟「Key2Text（實驗）」打字的使用者，在停頓時能於候選列 `#1–#4` 直接看到模型 Beam=4 產生的多筆候選，按 `↓` + `1–4` / Enter / Space / 滑鼠即可秒選正確句；同時修正模型把相鄰英文詞黏在一起（例如 `consumergroup`）的錯誤，並把 helper 預設運算單元切換為 `.cpuOnly` 以降低載入時間與記憶體占用，全程維持 0 CU、純 Swift 可攜性（不依賴 AppKit/IMK，可供 iOS 共用）與既有 5 檔模型熱相容。

## Evidence

基準量測來源（私有評測紀錄，CoreML 4-bit 模型，MacBookPro18,3 M1 Pro）：

1. **`.cpuOnly` 全面優於 `.cpuAndNeuralEngine`**（`swift_bench_coreml_v2.json`，【實測】）：
   - 載入時間：`69.5 ms` vs `1,484.2 ms`（快 `21×`）。
   - 峰值記憶體：`19.50 MB` vs `59.03 MB`（省 `3.0×`）。
   - 單句延遲：p50 `20.93 ms` vs `22.45 ms`，p95 `26.62 ms` vs `31.77 ms`。
   - 準確率：完全一致（strict `82/120`、loose `88/120`）。
2. **Beam=4 Top-4 Oracle 潛力**（MLX 4-bit Beam=4 評測紀錄，【實測】）：MLX 4-bit Beam=4 達 `95/120`（`79.2%`）strict Oracle，較 Greedy 多救回 `14–15` 句。
3. **黏連英文空白佔 100%（`6/6`）的 loose-vs-strict 落差**（CoreML 4-bit 評測紀錄，【實測】）：所有 6 句 loose 對但 strict 錯的樣本（`KT027`、`KT042`、`KT050`、`KT054`、`KT055`、`KT081`）皆為 `tok_err == 2` 且 `en_intact` 少 2 詞，屬於使用者已按空白但模型輸出黏連的相鄰英文詞。

（本分支 `taipo-key2text` 本地實測數據見下方 Budget 節與實測紀錄。）

## Example

真實操作情境（延續 Spec 043 Example）：

| 打字過程 | 送進 helper 的請求 | 行為 | 候選列與結果 |
| --- | --- | --- | --- |
| `consumer␣group␣u␣b06d83y94` 停頓 150 ms | IPC v2 `convert(maxCandidates: 4)` | `.cpuOnly` Beam=4 + 按鍵導引空白還原 | 若模型輸出 `consumergroup依然卡在`，空白還原轉成 `consumer group依然卡在`；`#1–#4` 顯示至多 4 筆去重模型候選（若某筆與規則引擎候選同文則沿用原候選），`#5–#9` 接續其餘規則引擎候選 |
| 使用者按 `↓` 再按 `2`（或 Enter / 滑鼠點 `#2`） | 無額外 IPC | 既有 `IMKCandidates` 與 `CompositionSession` 選字送出 | 送出 `#2` 文字；若 `#2` 來源為 `.generated` 則不寫入 `user.json`；若為沿用或剩餘規則引擎候選則照 Spec 036 學習 |
| 未停頓直接按 Enter 或標點鍵（Spec 043 FK3 例外） | IPC v2 `convert(maxCandidates: 1)`（若相同 buffer 的 Beam=4 已在途則直接合併等待） | Greedy 快速路徑（≤ 200 ms） | 200 ms 內收到結果即套用送出，不因 Beam=4 拖慢快打節奏；逾時則 fail-open 送出畫面文字且不殺 helper |

## Force Analysis

| ID | Force | 來源 | 種類 |
| --- | --- | --- | --- |
| FB1 | 維持 Spec 043 FK1 / FK10：`TaipoKey2Text` 純 Foundation、零 AppKit/CoreML 依賴，`TaipoIME` / `TaipoIMEApp` 不連結 `TaipoKey2TextCoreML`。 | Spec 043 FK1、FK10 | 硬限制 |
| FB2 | 維持 Spec 043 FK4：100% 向後相容既有 5 檔 `key2text-int4` 資料夾；選配 `SharedDecoderStepB4.mlmodelc` 採自動偵測，缺檔或執行期失敗時無縫退回順序 `batch=1`。 | Owner OD3 重核（2026-12-04） | 硬限制 |
| FB3 | 維持 Spec 043 FK3：快打 Enter／標點 200 ms commit-wait 不可因 Beam=4 延遲退化（含停頓中 Beam=4 在途、接著多打一鍵並按 Enter 的情境，須協作取消舊 Beam=4）。 | Owner OD1=A；2026-12-04 FB3 修正核准 | 硬限制 |
| FB4 | 維持 Spec 043 FK5：每次 CoreML 載入、整句與每步 `prediction(from:)` 包在 `autoreleasepool` 內，禁止 `.all` 運算單元；記憶體須留足 iOS 50–70 MB 餘裕。 | Spec 043 FK5；Plan §3 | 硬限制 |
| FB5 | 英文空白還原絕不可破壞正常中文、單一英文詞、camelCase、snake_case 或使用者刻意不加空白的字串。 | Owner OD2=A；零誤傷原則 | 品質 |
| FB6 | `.generated` 候選（含 `#2–#4`）不得污染 `user.json`；Spec 036 逐字改選與鎖定段防護、Spec 044 trace 欄位維持相容。 | Spec 036、Spec 043、Spec 044 | 品質 |
| FB7 | IPC v2 與 helper fail-closed：拒絕 v1 舊版或畸形 frame，超大輸出降級裁剪而非崩潰。 | Spec 043 Behavior 7–8 | 品質 |

### Solution Space & Open Decisions（已定案）

- **OD1 = A（2026-12-03 Owner 核准；2026-12-04 補齊 FB3 協作取消）**：停頓 150 ms 請求 Beam=4（`maxCandidates = 4`）；Enter / 標點 200 ms commit-wait 請求 Greedy（`maxCandidates = 1`）。同一 buffer 的 Beam=4 已在途時直接合併等待；不同 buffer 的新請求抵達時，立刻以 `cancel` (`0x02`) frame 在 1 個解碼步內協作中斷過期的在途 Beam=4，不讓 commit-wait 排在過期 Beam=4 後面。
- **OD2 = A（2026-12-04 Owner 重核定案）**：出貨按鍵導引 ASCII 空白還原（`< 0.1 ms`、`0 MB`）＋長度懲罰 `lp_alpha = 1.2`＋確定性 0-MB 按鍵英文詞覆蓋加分 `defaultKeystrokeWordBonus = 0.8`（KB17，排除合法大千一聲注音音節，修正 Beam=4 短句偏誤使 Top-1 不低於 Greedy+space-fix）；`bigram_s1` 外部語言模型 reranker 維持延後（Non-goals），待大樣本盲測證明淨正向後再議。
- **OD3 = A（2026-12-04 Owner 重核定案）**：預設運算單元改為 `.cpuOnly`；實測順序 `batch=1×4` 單 clause p95 為 `142.2–184.1 ms`（超過原定 `100 ms` 觸發線），因此納入選配 macOS 0-CU `SharedDecoderStepB4.mlmodelc` 自動偵測（`p95 = 89.5 ms < 100 ms`，穩定 `phys_footprint` 約 `85.8 MB`／峰值 `86.8 MB`），同時 100% 保留 5 檔順序 `batch=1×4` 退回路徑給既有安裝與 iOS（峰值 `~28 MB`）。

## Simplification Review

1. **質疑需求**：不導入外部 `bigram_s1` 語言模型 reranker（省 1.6 MB 磁碟、10–15 MB RAM 與技術詞過擬合風險），改以 0-MB 確定性按鍵導引規則解決空白與掉英文詞問題；不強制所有既有安裝升級至 6 檔模型，透過選配 `SharedDecoderStepB4.mlmodelc` 自動偵測兼顧 macOS 延遲（`< 100 ms`）與 iOS 記憶體上限（`~28 MB`）。
2. **刪除**：IPC v2 與 helper 同包於 `Taipo.app`，不保留 v1 雙版本相容分支，收到 v1 直接回報 `badVersion(1)` fail-closed。
3. **簡化**：候選窗沿用既有 `IMKCandidates` + `CompositionSession.visibleCandidates`（`1–9` 選字與滑鼠點擊零 UI 新碼）；`insertGenerated(_ text: String, ...)` 委派至 `insertGenerated(_ texts: [String], ...)` 保持向後相容。
4. **縮短驗證**：`taipo-key2text` CLI 內建 `eval` / `eval-clauses`、`--beam 4`、`--lp-alpha`、`--space-fix` / `--no-space-fix`，無需安裝 App 即可離線實測 strict Top-1、Top-4 Oracle、p50/p95 與峰值記憶體。
5. **自動化**：空白還原採 JSON case file（`space-restoration-cases.json`）驅動測試並由 `taipo-dev render-test-plan` 自動同步進本 spec；真模型 Beam=4 測試於本機模型存在時自動執行。

## Behavior

1. **邊界**（FB1）：`TaipoKey2Text` 只依賴 Foundation，包含 log-softmax Top-K、純 Swift Beam 搜尋、空白還原、評測正規化與 IPC v2 frame。CoreML 仍在 `TaipoKey2TextCoreML`，`TaipoIME` / `TaipoIMEApp` / `TaipoCore` 不 `import CoreML`。
2. **預設 `.cpuOnly`**（FB2、FB4）：`CoreMLKey2TextNetwork.init`、`Key2TextConverter.load`、`TaipoKey2TextHelper` 與 `taipo-key2text` CLI 預設運算單元改為 `.cpuOnly`；同時保留顯式覆寫參數（`computeUnits` 參數與 `--compute-units` CLI 旗標）。型別上仍無 `.all`，所有 CoreML 載入與推理仍在 `autoreleasepool` 內。
3. **Log-Softmax Top-K**：對非禁用 token（排除 `Key2TextTokens.banned`：`0, 1, 3, 4`）計算精確 log-softmax，回傳前 `topK` 個 `(id, logProb)`，依 `logProb` 遞減排序，同分取較小 `id`。
4. **Beam=4 搜尋、長度正規化、按鍵英文覆蓋重排與可選 `batch=4` 加速**（FB2、FB3）：
   - `beamSize == 1`（及 `convert(_:)`）走既有 Greedy `next(token:position:)` 快速路徑，不呼叫 `nextTopK` 或 `stepBatch`。
   - `beamSize` 介於 `2...4` 時，每步於所有擴展間依累積 `sumLogProb` 排序（該步每個擴展皆累積恰好 `position + 1` 個 token log-prob），僅當 `<eos>` 擴展排入前 `beamSize` 名（`rank < beamSize`）時才納入完成清單，同時維持至多 `beamSize` 個活躍 beam；採用標準 HF 風格長度正規化早停啟發式（於完成滿 `beamSize` 筆且最高機率活躍 beam 以 `position + 2` 計算之正規化分數不再高於第 `beamSize` 名完成分數時停止；當 `alpha > 0` 時此為標準啟發式而非嚴格數學上界），否則於 `cache_len` 結束。順序與批次路徑共用同一套步驟排序／早停核心。
   - 完成候選以 Wu et al. 長度正規化 `score / pow((5.0 + Double(max(1, len))) / 6.0, lpAlpha)`（預設 `lpAlpha = 1.2`，適配平均 ~13.5 token 的短中英子句，修正 `0.6` 對截斷短句的偏誤）排序，解碼並套用 `Key2TextOutputFilter.apply` 去重後，套用確定性按鍵英文詞覆蓋重排（`Key2TextOutputFilter.rerankByKeystrokeCoverage`，`0 MB`、`< 0.05 ms`）：僅對 `keys` 中長度 ≥ 2、含至少一英文字母且非合法大千一聲注音音節的 ASCII 詞（如 `consumer`、`group`、`error`、`log`；排除 `su`、`wo`、`ji`、`go`、`to`、`up` 等合法注音鍵）計數（受 `keys` 多重集合上限約束），每保留一詞加 `defaultKeystrokeWordBonus = 0.8`，純中文候選永遠為 `0` 不影響排序。
   - **可選 `batch=4` 自動偵測與執行期退回**：`CoreMLKey2TextNetwork` 仍只要求既有的 5 個必備檔（`Key2TextModelFiles.all` 不變）；若模型資料夾中存在且形狀相容於 `coreml_config.json` 的選配 `SharedDecoderStepB4.mlmodelc`，自動改走 `Key2TextBatchedDecoding`（每步 1 次 `batch=4` 推理）；不存在或 `stepBatch` 於執行期發生非取消錯誤時，無縫退回順序 `batch=1×4`（但協作取消 `Key2TextError.cancelled` 須直接中止，不得退回重算）。
5. **按鍵導引 ASCII 空白還原**（FB5）：
   - 自 `keys` 提取所有以 ASCII 空白分隔的連續英文詞序列（單詞符合 `[A-Za-z0-9]+(?:[-._][A-Za-z0-9]+)*` 且每詞至少含一個 ASCII 字母）。
   - 對長度 `2...6` 詞的連續子序列，若無空白串接後小寫長度 `≥ 4`、不曾以連寫單詞出現於 `keys`、且切分長度不具歧義，建立還原對照表。
   - 掃描模型輸出文字中的完整 ASCII 詞 run：小寫命中對照表時，依切分長度插回單一 ASCII 空白並完全保留輸出文字原大小寫；其餘中文、標點與非命中英文原樣不變。
   - Item #188（v0.1.3）：`Key2TextOutputFilter.collapseInterCJKSpaces` 刪除夾在兩個 CJK 統一表意文字（U+4E00–U+9FFF）之間的 ASCII 空白（`我 覺得` → `我覺得`）。大千的 `Space` 是一聲鍵，不是兩字之間的空格。`apply` 最後套用它，`CompositionSession.insertGenerated` 在去重前也套用一次，所以去重保留排名較高的那份，且不會顯示或學習含假空白的文字。鄰接 ASCII、數字或標點的空白不變（`我用 npm 裝套件`、`- 測試`、`2. 測試`）。
6. **IPC v2 協定**（FB7、FB3）：
   - header 16 byte：`magic = "TK2T"`、`version = 2`、`type`、`reserved = 0`、`requestID`、`payloadLength`（little-endian）。
   - `convert` (`0x01`)：`[u8 maxCandidates (1...4)] + [UTF-8 keys (≤ 1,024 B)]`（`maxPayload = 1,025`）。
   - `cancel` (`0x02`)：空 payload（`maxPayload = 0`），以 `header.requestID` 指定欲中斷的在途 Beam 請求；若抵達時目標請求已結束，helper 靜默丟棄並繼續服務下一筆。
   - `candidates` (`0x81`)：`[f64 inferenceMs] + [u16 count (0...4)] + count × ([u16 textLen] + [UTF-8 text] + [f32 score])`（總 payload `≤ 4,096 B`，不得有尾端多餘位元組）。
   - `error` (`0x82`)：維持 1 byte `Key2TextErrorCode`（新增 `cancelled = 6`），不夾帶文字。
   - helper 若編碼結果超過 `4,096 B`，從尾部捨棄候選（或降級為空清單）而不以協定錯誤結束。
7. **非對稱策略、請求合併與協作取消**（FB3）：
   - `Key2TextPolicy.pauseMaxCandidates = 4`、`Key2TextPolicy.commitWaitMaxCandidates = 1`。
   - `TaipoIMEApp` 停頓 150 ms 時送 `maxCandidates = 4` 並將 `answer.candidateTexts` 交給 `session.insertGenerated`；Enter／標點 200 ms `convertSync` 送 `maxCandidates = 1`。
   - `Key2TextHelperClient` 合併規則：同一 `keys` 且在途請求的 `maxCandidates >=` 新請求的 `maxCandidates` 時（例如 Beam=4 在途而 Enter 請求 `1`）直接合併等待；若在途 `maxCandidates <` 新請求（例如 `1 < 4`）則不合併，改排入 `pending`。
   - **協作取消（FB3）**：當在途請求為 Beam（`maxCandidates > 1`）且收到不同 `keys` 的新請求（或尚未寫出管線即已被取代）時，client 立即以原子 16-byte `cancel(requestID)` frame 通知 helper；helper 於每個 Beam 解碼步（及順序模式每個 beam 呼叫前）以非阻塞 `poll(POLLIN, 0)` 檢查並於 1 步內中斷，回傳 `.error(.cancelled)`（client 轉為 `.superseded`，helper 保持存活、PID 不變且不關重啟閘門），隨即立刻執行最新請求。
8. **多候選插入與學習防護**（FB6）：
   - `CompositionSession.insertGenerated(_ texts: [String], ifBuffer expected: String) -> Bool` 維持 Spec 036/043 防護（`!isSelecting && fixed.isEmpty && cursor == nil && buffer == expected && !buffer.isEmpty`）。
   - 過濾空字串並去重取至多 4 筆放入 `#1–#K`：若某筆文字已存在於規則引擎候選中，沿用並提升該既有 `Candidate`（保留其 `.source`、分段與學習資格）；否則建立 `.generated` 候選（單一分段涵蓋整個 buffer，純 ASCII 英數標記 `.en`，其餘 `.zh`）。其餘規則引擎候選去重後接續排列。
   - Spec 047 Behavior 1（`.learned` 置頂優先權）：若既有候選含使用者已學習項（`source == .learned`），該筆永遠置頂於 `#1`，生成候選去重後緊接其後（見 Spec 047 LP1–LP2）。
   - 記錄 `lastGenerated`（含完整去重候選清單，使 Backspace 退回錨點 buffer 時保留 `#1–#K`）；若最終候選文字與來源皆無變化則回傳 `false`（但仍標記 `hasGeneratedForCurrentBuffer`）。
   - `commitShown` 學習規則：`selectedIndex != 0` 時，短候選（`isShortAutoLearnableTail`）不論是否為 `.generated` 都照 Spec 036 學習（Item #179，v0.1.2）；長整句 `.generated` 候選絕不寫入 `user.json`。Enter 的 ADR-005 Red Line B（bare ASCII 不學）不變。
   - `Key2TextResult.text` 回傳 Top-1（`candidates.first?.text ?? ""`），維持 Spec 044 `key2text` 與 `commit` trace 欄位 100% 相容。

## Acceptance

### Behavior
- KB1: `Key2TextArgmax.topK` 略過禁用 token（0、1、3、4），計算正確 log-softmax 機率、由高到低排序，同分取較小 id（正向對照：無禁用清單時可選中 id 0）。
- KB2: 純 Swift Beam=4 搜尋預設 `lp_alpha == 1.2`（`defaultKeystrokeWordBonus == 0.8`）、拒絕 `rank >= beamSize` 之 `<eos>` 進入完成清單、依 HF 風格早停啟發式結束、無 `<eos>` 時於 `cache_len` 停止、並對後處理相同文字去重保留最高分。
- KB3: `beamSize == 1`（與 `convert(_:)`）直接走 Greedy `next(token:position:)` 路徑、不呼叫 `nextTopK`，結果與 Spec 043 Greedy 完全一致。
- KB4: 按鍵導引 ASCII 空白還原通過 `Tests/TaipoKey2TextTests/Cases/space-restoration-cases.json` 所有正向與負向對照（見下方測試計畫表）。
- KB5: `Key2TextComputeUnits.default == .cpuOnly`（行為斷言），`CoreMLKey2TextNetwork`、`Key2TextConverter.load` 與 `TaipoKey2TextHelper` 預設運算單元皆為 `.cpuOnly`，並保留顯式 `.cpuAndNeuralEngine` 覆寫。
- KB6: IPC v2（`version == 2`）的 `convert(keys, maxCandidates)`、`candidates([Key2TextCandidate], inferenceMs)` 與 `error` frame 往返一致。
- KB7: 非對稱策略與接線（OD1=A）：`pauseMaxCandidates == 4`、`commitWaitMaxCandidates == 1`；`TaipoIMEApp` 停頓請求 `pauseMaxCandidates` 並呼叫 `insertGenerated(answer.candidateTexts, ifBuffer: buffer)`；Enter／標點 `convertSync` 於線路上送出 `maxCandidates == 1`。
- KB8: `CompositionSession.insertGenerated(_ texts: [String], ifBuffer:)` 將至多 4 筆去重候選排入 `#1–#K`、沿用同文規則引擎候選、其餘規則引擎候選去重接續，且 `↓` + `1–4` / Enter / Space / 滑鼠選取任一 `#1–#4` 皆正確送出。
- KB9: 選取 `#2–#4` 的短 `.generated` 候選送出時照 Spec 036 學習，長整句 `.generated` 候選不呼叫 `decoder.learn`（Item #179）；選取沿用或剩餘的規則引擎候選（index > 0）照 Spec 036 學習；`Key2TextResult.text` 回傳 Top-1 與 Spec 044 相容。
- KB10: 真模型（模型資料夾存在時）：`taipo-key2text-helper` 以 `.cpuOnly` 執行 `maxCandidates = 4` 回傳 1–4 筆去重非空候選與有限分數，`maxCandidates = 1` 回傳 1 筆候選。
- KB17: 確定性按鍵英文詞覆蓋重排（`Key2TextOutputFilter.rerankByKeystrokeCoverage`）在正向對照中將保留使用者所打英文詞的候選提升至截斷／掉字候選之前；負向對照中純中文、合法大千一聲注音音節（`su`/`wo`/`ji`/`go`/`do`/`to`/`no`/`so`/`up`/`rul`）與模型臆造的額外英文詞皆不獲加分。
- KB18: 選配批次解碼（`Key2TextBatchedDecoding`）每步僅呼叫一次 `stepBatch` 並產生與順序 `batch=1` 完全一致的排序與分數；`stepBatch` 執行期發生非取消錯誤時自動退回順序解碼（協作取消則不退回）；`Key2TextModelFiles.all` 維持 5 個必備檔，並驗證 `gatherLanes`、`topKBatch` 與本機真 CoreML `SharedDecoderStepB4.mlmodelc` 端到端一致性。
- KB20: Key2Text 文字中兩個 CJK 字之間的 ASCII 空白被刪除（`我 覺得`、`我 覺 得` → `我覺得`），去重後只留排名較高的 `我覺得`，送出與學習都不含空白；`我用 npm 裝套件`、`送出 yml 後能用`、`- 測試`、`2. 測試`、`你好， 世界` 不變（Item #188）。

<!-- test-plan:start Tests/TaipoKey2TextTests/Cases/space-restoration-cases.json -->
| ID | Case | Given | Expect |
| --- | --- | --- | --- |
| KB4 | glued-two-words-mixed | 按鍵 `consumer group u b06d83y94`，模型輸出 `consumergroup依然卡在` | 還原為 `consumer group依然卡在` |
| KB4 | glued-two-words-with-cjk-space | 按鍵 `consumer group u b06d83y94`，模型輸出 `consumergroup 依然卡在` | 還原為 `consumer group 依然卡在` |
| KB4 | glued-three-words | 按鍵 `dead letter queue su3`，模型輸出 `deadletterqueue你` | 還原為 `dead letter queue你` |
| KB4 | glued-partial-of-three | 按鍵 `dead letter queue su3`，模型輸出 `deadletter queue你` | 還原為 `dead letter queue你` |
| KB4 | preserve-model-casing | 按鍵 `kafka streams su3`，模型輸出 `KafkaStreams你` | 保留模型大小寫，還原為 `Kafka Streams你` |
| KB4 | hyphenated-token-plus-word | 按鍵 `KIP-909 spec su3`，模型輸出 `KIP-909spec.` | 還原為 `KIP-909 spec.`，保留句點 |
| KB4 | alnum-tech-tokens | 按鍵 `k8s cluster v2 api`，模型輸出 `k8scluster v2api` | 還原為 `k8s cluster v2 api` |
| KB4 | multiple-spaces-in-keys | 按鍵 `error  rate su3`（雙空白），模型輸出 `errorrate你` | 還原單一空白 `error rate你` |
| KB4 | already-spaced-unchanged | 按鍵 `consumer group su3`，模型輸出已是 `consumer group你` | 原樣不變 `consumer group你` |
| KB4 | neg-pure-chinese | 純中文按鍵 `u b06d83y94`，模型輸出 `依然卡在` | 原樣不變 `依然卡在` |
| KB4 | neg-single-english-word | 單一英文詞按鍵 `consumer su3`，模型輸出 `consumer你` | 原樣不變 `consumer你` |
| KB4 | neg-camelcase-no-space-typed | 未按空白的駝峰識別字 `Key2Text su3`，模型輸出 `Key2Text你` | 不得切開，維持 `Key2Text你` |
| KB4 | neg-snakecase-no-space-typed | 未按空白的識別字 `int4_mixed su3`，模型輸出 `int4_mixed你` | 不得切開，維持 `int4_mixed你` |
| KB4 | neg-hyphenated-output | 按鍵 `consumer group`，模型輸出連字號 `consumer-group` | 保留連字號，維持 `consumer-group` |
| KB4 | neg-unspaced-also-in-keys | 按鍵同時含分段與連寫 `consumer group consumergroup`，輸出 `consumergroup` | 因連寫存在於按鍵中，維持 `consumergroup` |
| KB4 | neg-ambiguous-split | 按鍵含歧義切法 `in to int o`，輸出 `into` | 歧義不猜測，維持 `into` |
| KB4 | neg-short-below-4 | 合併長度 < 4 的按鍵 `a b`，輸出 `ab` | 長度不足 4 不切分，維持 `ab` |
| KB4 | neg-pure-digit-token | 含純數字聲調鍵 `test 3`，輸出 `test3` | 純數字 token 不視為英文詞，維持 `test3` |
<!-- test-plan:end -->

### Failure and retry
- KB11: IPC v2 fail-closed：拒絕 v1 header（`badVersion(1)`）、`maxCandidates` 為 0 或 > 4、含 5 筆完整 entry 的 `count = 5` 回應（驗證上限而非截斷）、非 0 長度 `cancel` frame、截斷或尾端多餘位元組、超過 `4,096 B` 回應上限與無效 UTF-8。
- KB12: `Key2TextHelperClient` 合併防護：同按鍵下 `maxCandidates = 1` 可合併至在途 `maxCandidates = 4` 請求；`maxCandidates = 4` 不得合併至在途 `maxCandidates = 1` 請求。
- KB13: 多候選 `insertGenerated` 防護：buffer 變更、`isSelecting`、有鎖定段、有 `segmentCursor` 或候選全空時不變更候選；僅回傳既有 `#1` 時回傳 `false`（仍記 `hasGeneratedForCurrentBuffer`），`#1` 相同但新增 `#2–#4` 時回傳 `true`；Backspace 退回錨點 buffer 時還原 `#1–#K`。
- KB19: FB3 協作取消：純 Swift `convertTopK` 依 `shouldCancel` 於 1 步內中斷並丟出 `Key2TextError.cancelled`；端到端 `Key2TextHelperClient` 在 `bufA`（Beam=4）在途時收到不同 buffer `bufB`（Greedy `convertSync`, 200 ms）會立即送出 `cancel(id)` 中斷 `bufA`（完成為 `.superseded` 且 helper PID 不變），讓 `bufB` 於 200 ms 內成功完成。

### Budget
- KB14: [measure] Kafka 120 `eval-clauses`（Stage 2 `coreml_v2/int4_mixed` / `int4_mixed_b4`，`.cpuOnly`，預設 `--beam 4 --lp-alpha 1.2 --word-bonus 0.8 --space-fix`）：strict Top-1 ≥ 93/120（不低於 Greedy+space-fix），Top-4 strict Oracle ≥ 105/120。2026-12-04 本地實測（`taipo-key2text` release，MacBookPro18,3，load avg 17.03，1 round × 124 clause calls）：
  - `eval-clauses`：Greedy `--no-space-fix` 88/120（`en_intact` 150/168）→ Greedy `--space-fix` **93/120（77.5%，`en_intact` 160/168）** → Beam=4（`lp=1.2, word_bonus=0.8`）Top-1 strict **93/120（77.5%，`en_intact` 162/168）**、Top-4 strict Oracle **105/120（87.5%）**、Top-4 loose Oracle **106/120（88.3%）**（`sequential_b1` 與 `batched_b4` 準確率完全一致）。
  - `eval`（整句 120 calls）：Greedy `--space-fix` 87/120 → Beam=4 Top-1 strict **87/120（72.5%，`en_intact` 162/168）**、Top-4 strict Oracle **99/120（82.5%）**、Top-4 loose Oracle **100/120（83.3%）**。
  - 指令：`swift run -c release taipo-key2text eval-clauses <model dir> <kafka-domain-cases.json> --beam 4 --space-fix --compute-units cpuOnly`。
- KB15: [measure] 同上實測延遲、記憶體與 FB3 協作取消（MacBookPro18,3，1 round）：
  - `int4_mixed`（5 檔 `sequential_b1`，iOS 與既有安裝相容，load avg 17.03）：Greedy `--space-fix` `call_p50 = 26.92 ms`、`call_p95 = 37.61 ms`（PASS ≤ 40 ms）、峰值 `22.13 MB`；Beam=4 峰值 **`27.94 MB`**（PASS ≤ 35 MB）、`call_p50 = 118.84 ms`、`call_p95 = 184.05 ms`。
  - `int4_mixed_b4`（選配 `SharedDecoderStepB4.mlmodelc`，`batched_b4`，macOS 加速路徑）：Beam=4 `eval-clauses` **`call_p50 = 64.25 ms`、`call_p95 = 89.52 ms`**（load avg 17.03；load avg 28.08 重測 `67.56 / 88.51 ms`，皆 PASS ≤ 100 ms OD3 門檻，加速 `2.06×`；整句 `eval` `call_p95 = 99.67 ms`），`load_ms = 129–144 ms`；穩定 `phys_footprint` 約 `85.78 MB`（峰值 `86.75–87.16 MB`，macOS 子程序可接受，iOS 仍採 5 檔 `b1` 維持 `27.94 MB`）。
  - FB3 協作取消實測（release `taipo-key2text-helper`，真 5 檔 `.cpuOnly` 模型，20 rounds，MacBookPro18,3，load avg 28.08）：在途 Beam=4 遇不同 buffer `bufB`（Greedy `maxCandidates = 1`，200 ms 門檻）時，20 ms 中途抵達為 **`20/20 ≤ 200 ms`（`p50 = 23.5 ms`、`max = 31.3 ms`、20/20 協作取消）**，2 ms 立即抵達為 **`20/20 ≤ 200 ms`（`p50 = 24.7 ms`、`max = 41.2 ms`）**（對照組在途 Greedy 無取消 `20/20`、`p50 = 35.2 ms`、`max = 42.8 ms`）；端到端 release `Key2TextHelperClient` 測試 `realModelFB3CooperativeCancel` 亦通過 **`20/20 ≤ 200 ms`**（PID 不變）。

### Observability
- KB16: [manual] Slice 3 另案核准打包安裝後，Owner 試打確認停頓顯示 `#1–#4` 候選、`↓` + `2–4` 可選取且 `.generated` 不入 `user.json`、`log stream` 記錄候選數與延遲（文字為 `private`）。

## Non-goals

- `bigram_s1.tsv.gz` 輕量 reranker（OD2=A 延後，需另備 ≥ 1,000 句一般＋領域盲測證明淨正向）。
- 強制替換既有 5 檔使用者模型資料夾（`SharedDecoderStepB4.mlmodelc` 為選配自動偵測，缺檔時自動退回順序 `batch=1×4`）。
- `install-ime.sh` 打包或覆蓋 `/Library/Input Methods/Taipo.app`（屬 Slice 3，需另行申請安裝檔期）。
- 生成候選的逐字分段對齊（維持 Spec 043 OD6 #5A）。
