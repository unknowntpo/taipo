# Taipo 架構決策紀錄（ADR）

本目錄保存 Taipo 專案的**架構決策紀錄（Architecture Decision Record，簡稱 ADR）**，用來記錄會影響多個功能、產品方向、資料邊界或長期演進的重要決定。

## 什麼時候要寫 ADR？

- **寫成 ADR**：跨功能的架構選擇、產品定位、開源與私有邊界、模型路線取捨、跨模態整合方向、不可妥協的隱私紅線，或推翻先前既定路線的決定。
- **留在個別 Spec 的 Open Decisions**：只影響單一功能實作細節、參數微調或局部介面設計的決定，直接記在該功能的 `docs/specs/<NNN>-*/spec.md`，不必另開 ADR。
- **治理規則**：新增、修改或取代 ADR 都屬於核心決定（core decision），必須先經由擁有者（Human）審閱核准；相關的 Spec 應在表頭的 `Builds on` 或內文引用對應的 ADR 編號。新文件請從 [`_template.md`](./_template.md) 複製起草。

## 決策總表（Decision Table）

| ID | 標題 | 日期 | 狀態 | 涵蓋範圍 | 相關規格 / PR | 取代 / 被取代 |
| --- | --- | --- | --- | --- | --- | --- |
| [ADR-001](./001-open-source-and-private-boundary.md) | 開源與私有資產邊界（方案 B） | 2026-11-23（2026-12-03 確認） | Accepted | 公開發佈、程式碼授權、隱私防護、模型資產 | Spec 019（PR #24）、Spec 025（PR #34） | — |
| [ADR-002](./002-end-to-end-model-architecture.md) | 打字與語音全面採用端到端生成式模型架構 | 2026-12-03 | Accepted | macOS／iOS 核心架構、打字模型、語音模型 | Spec 034、Spec 037（PR #42）、Spec 043（PR #48、#52） | — |
| [ADR-003](./003-pause-voice-0p6b-distillation-and-close-dual-encoder.md) | 結束雙編碼器語音路線並暫停 Qwen3-ASR 0.6B 蒸餾 | 2026-12-03 | Accepted | 語音模型訓練策略、運算預算配置、商用語料邊界 | Spec 029、Spec 034、Spec 038 | — |
| [ADR-004](./004-voice-hotwords-scale-down-later-1p7b.md) | 語音個人熱詞改採 macOS 先大後小（Qwen3-ASR 1.7B）與靜音裁切 | 2026-12-04 | Accepted | 語音熱詞、Qwen3-ASR 模型選型、記憶體上限與靜音閘門 | Spec 034、Spec 045（PR #56、#59） | — |
| [ADR-005](./005-hint-driven-auto-learning-and-privacy-redlines.md) | 以提示資訊驅動的跨模態自動學習與隱私紅線 | 2026-12-04 | Accepted Direction (Spec Pending) | 打字與語音共用個人記憶、本機適應、隱私保護 | Spec 008、Spec 010、Spec 036、Spec 044、Spec 045 | — |
| [ADR-006](./006-typing-accuracy-upgrade-path-beam4-before-llm.md) | 打字準確率分階段升級：先出貨 Beam=4 再評估語言模型解碼器 | 2026-12-03（2026-12-04 修訂） | Accepted | Key2Text 打字解碼、候選列體驗、本機軌跡收集、後續訓練投資 | Spec 043、Spec 044（PR #49）、Spec 046（PR #57、#58） | — |
| [ADR-007](./007-ios-uiux-and-accessibility-standard.md) | iOS 主 App 與鍵盤採用分層 UI/UX 與無障礙標準 | 2026-12-17 | Proposed（草稿，尚未核准） | iOS 介面、文案、色彩對比、觸控區、VoiceOver | Spec 057、Spec 060、Spec 061 | — |
| [ADR-008](./008-unified-rust-core-and-golden-contracts.md) | 以單一 Rust 核心統一五平台組字行為，並以黃金行為合約為唯一行為依據 | 2026-12-17 | Proposed | 五平台組字狀態機、個人詞庫與隱私紅線、`InferenceBackend` 推論介面、UniFFI 綁定、行為驗收 | Item #232 Phase 0（`contracts/composition-golden/`）；規格待起草 | — |

## 生命週期狀態

- **`Proposed`**：提案草案，已整理約束條件與替代方案，等待擁有者拍板。
- **`Accepted`**：擁有者已核准並生效，後續規格與實作必須遵守。
- **`Accepted Direction (Spec Pending)`**：擁有者已拍板長期方向與紅線，具體資料格式與驗收細項待正式規格書（Spec）補齊。
- **`Superseded`**：已被較新的 ADR 取代；原檔保留歷史脈絡，並在表頭與決策總表雙向標註新舊編號。
- **`Deprecated`**：前提條件不再成立而廢止，且沒有直接替代的新決策。

## 範本

新增決策紀錄請從 [`_template.md`](./_template.md) 開始。
