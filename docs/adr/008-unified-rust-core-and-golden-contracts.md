# ADR-008：以單一 Rust 核心統一五平台組字行為，並以黃金行為合約為唯一行為依據

- **狀態**：Proposed（等待擁有者簽核）
- **日期**：2026-12-17
- **涵蓋範圍**：macOS、iOS、Linux、Windows、Android 的組字狀態機（composition state machine）、個人詞庫與隱私紅線、模型推論介面、跨平台綁定、行為驗收方式
- **相關規格與 PR**：Item #232 Phase 0（`contracts/composition-golden/`、`Tests/TaipoIMETests/GoldenCompositionContractTests.swift`、`linux/rust/taipo-core/tests/golden_contracts.rs`、`scripts/golden-contracts/`）；正式規格待起草
- **取代 / 被取代**：無

## 背景與意圖 (Context & Intent)

Taipo 現在有兩套各自演進的組字引擎：

- macOS 與 iOS 出貨的 Swift `CompositionSession`（v0.1.3，約 3,400 行），先以規則引擎（`Decoder` 與詞庫 Viterbi）立即顯示轉換結果，停頓 150 ms 後再把 Key2Text 模型候選插到最前面。
- Linux 的 Rust `taipo-core` `Composer`（0.2.1），以模型回覆為主，停頓前顯示原始按鍵，再由模型列、單音節同音字與原始按鍵組成候選。

兩套引擎在同一份規格下各自實作，行為已經分岔。Item #232 Phase 0 的差分探勘（differential mining）用同一份模擬模型跑 400 條隨機按鍵序列：220 條在容忍停頓前預覽差異之後仍有可觀察的差異。`scripts/golden-contracts/diff.py` 以述詞歸類：181 條屬於 19 類真實語意差異，38 條是模擬模型覆蓋不足造成的測試工具假差異（A-01），1 條未歸類。手寫探測另找到 9 類；停頓前預覽差異（PD-01）出現在 363 條序列中。合計 29 類，完整清單在 `contracts/composition-golden/pending_divergences.json`。

再加上 Windows 與 Android，維持多套組字引擎會讓每次修正乘上平台數，隱私紅線也必須在每套引擎各自證明一次。本 ADR 想達成的結果是：五個平台共用一份組字狀態機，用一份語言中立的行為合約驗收，任何平台差異都看得見、需要擁有者明確裁決。

## 核心約束與張力 (Forces)

- **硬限制：隱私紅線一致**。ADR-005 的 Red Line A（安全輸入不學習）與 Red Line B（裸英文 Enter 不學習），以及保護數字（手機、市話、年份）原樣輸出，在每個平台都必須成立，而且要能用同一組測試證明。
- **硬限制：Apple 平台的模型執行環境**。iOS 鍵盤擴充在約 60 MB 被系統終止，整個擴充行程峰值須壓在 52 MB 內（ADR-007 草案）；Key2Text 在 Apple 平台走 CoreML（ADR-006），核心不能強迫 Apple 平台改用另一套推論。
- **硬限制：快打手感**。一般按鍵絕不等模型；Enter 與標點最多同步等待 200 ms（Spec 043 FK3 例外）。共用核心不能增加按鍵延遲。
- **追求品質：一份行為、多個外殼**。平台外殼只處理輸入法框架（IMK、IBus、Fcitx5、TSF、InputMethodService）、畫面與物理輸入前端；組字規則、學習規則、隱私紅線集中在一處。這與 ADR-007 草案（物理輸入管道與共用語意核心解耦）一致：觸控落點與實體鍵碼的差異留在前端，核心不綁定鍵盤幾何。
- **追求品質：型別安全的綁定**。目前 Linux 走手寫 C ABI 與 JSON 字串；擴到五平台後，手寫綁定的錯誤面會倍增。
- **核心張力：重寫風險 vs. 長期維護成本**。Swift 引擎是已出貨、經使用者驗證的行為；遷移時任何未被測試覆蓋的行為都可能悄悄退化。
- **核心張力：Swift 的即時預覽 vs. Rust 的模型優先**。Swift 打字當下就顯示中文（PD-01），Rust 要等模型回覆；統一時必須選一個，或讓核心同時支援。
- **假設（未驗證）**：UniFFI 產生的 Swift 與 Kotlin 綁定，在每次按鍵的呼叫成本可忽略（推論，需實測）；UniFFI 的 MPL-2.0 授權可用於收費產品（推論，需擁有者確認）。

## 決策 (Decision)

1. **單一 Boring-Rust 核心 `taipo-core`**：組字狀態機、個人詞庫、隱私紅線、保護數字、同音字表與審閱模式（review mode）只在 `taipo-core` 實作一次。物理輸入前端（iOS 觸控落點、實體鍵碼）依 ADR-007 草案留在平台側，只把按鍵觀測交給核心。「Boring」指只用穩定、無 `unsafe` 巧技的 Rust 與少量成熟 crate；核心不依賴任何作業系統輸入法框架。
2. **UniFFI 型別安全綁定**：核心以 UniFFI 產生 Swift（macOS、iOS）與 Kotlin（Android）綁定；Linux（IBus、Fcitx5）與 Windows（TSF）沿用同一個 crate 的 C ABI。新介面一律先在 Rust 定義型別，不再新增手寫 JSON 字串協定。採用前先由擁有者確認 MPL-2.0。
3. **`InferenceBackend` 依賴反轉回呼**：核心只定義推論介面（Beam=4 停頓請求、Greedy 同步等待、取消），不內建推論實作。
   - Apple Silicon 的 macOS 與 iOS 由 Swift 注入 CoreML 實作（沿用 ADR-006 的 Key2Text 與 `.cpuOnly` 決定）。
   - Linux、Windows、Android 與 Intel Mac 使用 `taipo-core` 內建的純 Rust SIMD 推論。
   - 核心對兩種實作的期待完全相同，由黃金合約的模擬模型驗證。
4. **`contracts/composition-golden/` 是唯一的行為依據**：
   - 每個平台的組字行為以這份語言中立 JSON 合約驗收；每個引擎都要有自己的執行器，並在 CI 100% 通過所有啟用中的案例。
   - 合約只斷言可觀察的狀態（組字文字、送出文字、候選、焦點、個人詞庫寫入），並以確定性的模擬模型執行，不載入真實權重，單次執行少於 2 秒。
   - 每條硬性約束（Force）至少有一個正向對照與一個反向對照案例。
   - 兩個引擎不一致時，不得放寬斷言讓測試變綠；差異移到 `pending_divergences.json`，由擁有者裁決後才轉為啟用案例。
5. **遷移順序**：先以合約鎖住現有行為（Phase 0，本次已完成 50 個雙引擎通過的案例），再逐項裁決 `pending_divergences.json`，最後才把 macOS 與 iOS 的 `CompositionSession` 換成呼叫 `taipo-core`。換核心的那一刻，所有啟用案例必須在新舊路徑都通過。
6. **紅線不得因遷移而放寬**：Red Line A、Red Line B 與保護數字的合約案例，在任何遷移階段都不得標成 pending 或略過。

## 被否決的替代方案與理由 (Alternatives Considered)

- **維持現狀（空設計）**：Swift 與 Rust 各自演進。差分探勘與手寫探測已證明兩個平台之間有 29 類真實差異；加上 Windows 與 Android 後，每個修正與每條紅線都要證明四到五次，維護成本線性成長。否決。
- **以 Swift 為共用核心**：Swift 在 Linux、Windows、Android 的輸入法框架整合與交叉編譯工具鏈不成熟，Android 鍵盤幾乎沒有可用路徑。否決。
- **每個平台各自實作，只共用合約**：合約可以抓到差異，但不能防止差異產生，修正仍要做多次。保留為遷移期間的過渡狀態，不作為終點。
- **核心內建 CoreML 以外的推論（Apple 平台也用 Rust SIMD）**：會放棄 ADR-006 已驗證的 CoreML 延遲與記憶體數據，且 iOS 記憶體預算風險未知。否決；以 `InferenceBackend` 注入取代。
- **手寫 C ABI 擴到所有平台**：Linux 現況可行，但 Swift 與 Kotlin 端的手寫綁定與 JSON 字串協定容易出錯、沒有編譯期檢查。否決；C ABI 只保留給沒有 UniFFI 支援的外殼。

## 後果與新產生的注意點 (Consequences & Resulting Context)

- **正面收穫**：
  - 組字行為、學習規則與隱私紅線只實作一次、只證明一次。
  - 平台差異不再是意外：每一類差異都有最小重現序列、雙引擎輸出與建議裁決。
  - 新平台的上線標準清楚：通過全部啟用中的合約案例。
- **接受的代價**：
  - macOS 與 iOS 換核心有回歸風險；合約目前只有 50 個案例，不是完整行為覆蓋。
  - Apple 平台多一層 Swift 與 Rust 之間的綁定與建置複雜度（XCFramework、UniFFI 產生碼）。
  - 擁有者需要逐項裁決 29 條 pending 差異，才能決定統一後的行為。
- **新產生的注意點**：
  - PD-01（停頓前預覽）必須先裁決：若保留 Swift 的即時預覽，`taipo-core` 需要一個不靠模型的輕量預覽路徑。
  - PD-23（重打欄位留空後按 Enter：Swift 刪除焦點範圍，Rust 還原）要與 PD-08 一起裁決：Swift 同時保留整詞焦點與刪除語意時，單詞組字按 Backspace 再按 Enter 會讓整段文字消失。
  - 除錯日誌隱私（commit log 不得含學習到的文字）目前沒有共同的可觀察介面，仍留在各引擎自己的測試；統一核心後應納入合約。
  - 正式規格（Spec）待起草，需列出合約 schema 版本規則與 CI 閘門。

## 證據與重檢條件 (Evidence & Revisit Triggers)

- **實測與出處（2026-12-17，branch `unknowntpo/golden-contracts-phase0`）**：
  - 50 個黃金案例（6 組）在 Swift 執行器與 Rust 執行器都 100% 通過；兩邊各自單次執行約 0.1–0.2 秒（實測，Apple Silicon，debug build）。
  - 差分探勘：`scripts/golden-contracts/gen_corpus.py 400 232` 產生 400 條序列，`scripts/golden-contracts/trace.sh` 兩引擎各跑一次（約 5 秒）。結果：220 條在容忍停頓前預覽差異後分岔，32 群；`diff.py` 述詞歸類為 19 類真實差異（181 條）、測試工具假差異 A-01（38 條）、未歸類 1 條。PD-01 出現在 363 條序列中；手寫探測另找到 9 類。歸類是啟發式（第一個符合的述詞），個別序列可能歸錯族群。
  - 所有差異的最小重現序列與雙引擎輸出：`contracts/composition-golden/pending_divergences.json`（29 條）。
- **重檢條件**：
  - UniFFI 每次按鍵的呼叫成本實測超過 1 ms，或 MPL-2.0 授權不被接受。
  - iOS 鍵盤擴充在載入 `taipo-core` 後超過記憶體上限。
  - 擁有者裁決大量 pending 差異偏向「保留平台差異」，代表單一核心的前提不成立。
  - Apple 平台的 CoreML 推論被純 Rust SIMD 推論在延遲與記憶體上超越（屆時可移除 `InferenceBackend` 的 Swift 注入）。
