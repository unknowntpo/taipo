# TW-IME-Bench (`v0.1-alpha`)

**繁體中文（台灣注音輸入法公開評測基準）** · **Open Benchmark Suite for Taiwanese Zhuyin & Code-Switching IMEs**

`TW-IME-Bench` 是一套授權清白、商用友善、面向全台灣注音與中英混打輸入法生態（含端到端神經引擎、詞庫＋重排引擎、傳統統計詞庫引擎與閉源系統輸入法）的統一公開評測基準。

`TW-IME-Bench` is a clean-room, commercial-safe open benchmark suite for evaluating Taiwanese Mandarin Zhuyin (DaChen / 大千鍵盤) input methods across pure Traditional Chinese accuracy, seamless ZH-EN code-switching, tone-space/digit/collision safety, keyboard typo & muscle-memory tolerance, one-shot personalization, and system efficiency.

---

## 雙授權架構 / Dual Licensing

為了讓開源（Apache-2.0、MIT、LGPL、AGPL 等）與閉源商業輸入法團隊都能零法律風險地執行、引用與參與維護，本套件嚴格分離資料與程式碼授權：

| 範圍 / Scope | 目錄 / Paths | 授權 / License |
|---|---|---|
| **資料集、異體表與防洩漏雜湊** | `datasets/`、`tables/` | **[CC0-1.0](LICENSE-DATA)**（公眾領域貢獻宣告，100% 原創潔淨室來源） |
| **評分器、驗證器、防洩漏工具與轉接器** | `scorer/`、`adapters/`、`tests/`、`spec/` | **[Apache-2.0](LICENSE-CODE)** |

**潔淨室來源承諾（Clean-Room Provenance）**：本資料集 100% 由專案原創或去個資化中立句子組成，未複製任何第三方 `CC BY-SA`、`AGPL`、新聞媒體或私人對話語料。

---

## 六大核心評測維度 / Six Evaluation Dimensions (`D1`–`D6`)

| 維度 | 名稱 / Dimension | 涵蓋重點 / Focus | 主指標 / Headline Metrics |
|---|---|---|---|
| **D1** | **純台灣繁中與同音字** (`Pure TW-ZH & Homophones`) | 口語（`chat`）、書面（`formal`）、功能字（的／得／地、在／再）、高難度同音詞、跨句前文（`left_context`） | `strict_norm` Top-1、`moe_lenient` Top-1、`CharAcc`、Top-4 |
| **D2** | **無縫中英混打** (`ZH-EN Code-Switching`) | 多詞小寫英文、句尾英文直接 Enter vs 補空白、英→中→英多段交替、副檔名（`.md`/`.py`/`.ts`/`.rs`）、大寫縮寫與台灣職場混打 | `strict_norm` Top-1、`strict_raw` Top-1、`EN_Intact`（`en_cs` / `en_ci`） |
| **D3** | **聲調空白／數字／撞鍵詞** (`Tone-Space, Digits & Collisions`) | 聲調鍵 `3/4/6/7`＋空白接英文或數字、數字前後夾中文三明治句（`100 元`、`2026 年`）、大千撞鍵英數詞（`mp3`/`HTTP 404`/`md`/`k8s`/`h264`/`v2`）、技術符號 | `strict_raw` Top-1、`tone_digit_leak_rate`、`EN_Intact` |
| **D4** | **肌肉記憶與打字容錯** (`Muscle Memory & Typo Tolerance`) | 六軸診斷（句內鄰鍵、雙鍵對調、漏打一聲空白、同欄覆寫、全大寫縮寫、中文接數字）＋**成對同欄英文守門組**（`same_slot_en_guard`） | 各軸 `strict_norm` Top-1 / Top-4、同欄覆寫修復率 vs 同欄英文零誤吃率 |
| **D5** | **一學就通個人化與防污染** (`Personalization & Anti-Contamination`) | 多步驟情境：基線探測 → 教學 1 次 → 跨句／前文命中 → 無關前文防污染反測 → 單筆遺忘還原 | `one_shot_hit_rate`、`contamination_reg_rate`、`forget_restore_rate` |
| **D6** | **系統效率與跨平台門檻** (`System Efficiency`) | 以標準 D1/D2 子集量測磁碟體積（macOS / iOS）、`phys_footprint`、`max_rss`、冷啟動、暖機 `p50/p95`、iOS 60 MiB 適配標記 | 記憶體／延遲／磁碟報表 |

---

## 公平性申報公約 / Fairness Disclosure Contract

任何公開引用或提交至排行榜的評測報告皆須完整揭露以下 8 項欄位（詳見 [spec/adapter-protocol.md](spec/adapter-protocol.md)）：

1. `track`：`A_headless_cli`（無頭 CLI 協定）或 `B_macos_gui_replay`（原生輸入框按鍵重播），雙軌絕不混排。
2. `network_access`：`offline_only`（主榜強制完全離線；雲端連網輸入法須分區標示）。
3. `factory_defaults`：是否為使用者開箱預設設定。
4. `uses_left_context`：是否啟用跨句前文（無前文與含前文分欄呈現）。
5. `user_learning_state`：`clean_empty`（D1–D4 強制空個人詞庫，如 `--user-dict /tmp/nonexistent-taipo-dict.json`；D5 依劇本動態執行）。
6. `leak_check_passed`：是否以 `datasets/hashes/leakage_hashes_v0.1.json` 通過訓練集零重疊自檢。
7. `resource_footprint`：磁碟總體積（MiB）、穩態／峰值 `phys_footprint`（MiB）、峰值 RSS（MiB）、iOS 60 MiB 適配判定。
8. `environment`：硬體晶片、RAM、作業系統版本、量測期間系統負載 `load1`、受測輸入法版本與 commit SHA。

---

## 快速開始 / Quickstart

本工具僅使用 Python 3.12 標準函式庫，**無需安裝任何第三方套件**（zero external dependencies）。

### 1. 驗證資料集綱要、Manifest 雜湊與防火牆衛生

```sh
uv run --no-project --python 3.12 python benchmarks/tw-ime-bench/scorer/validate.py
```

### 2. 執行訓練語料零污染自檢（任何 IME 團隊皆可免費使用）

```sh
uv run --no-project --python 3.12 python benchmarks/tw-ime-bench/scorer/leak_check.py \
  check-leak \
  --corpus path/to/your_train_corpus.jsonl \
  --hashes benchmarks/tw-ime-bench/datasets/hashes/leakage_hashes_v0.1.json \
  --out /tmp/leak_audit.json
```

`leakage_hashes_v0.1.json` 強制標記 `"contains_raw_text": false`，不含任何一句評測原文，同時檢查整句 NFC 雜湊（`exact_nfc_sha256`）、去標點字幹雜湊（`zh_skeleton_sha256`）與 10 字滑動視窗雜湊（`window10_sha256`）。

### 3. 執行單元測試（驗證評分、異體表、McNemar 統計檢定、防洩漏防火牆與 Track A 協定）

```sh
uv run --no-project --python 3.12 python -m unittest discover -s benchmarks/tw-ime-bench/tests -v
```

### 4. 以 Track A 無頭協定測試轉接器（Mock 範例或 Taipo CLI）

```sh
# 使用內建 Mock 轉接器測試 JSONL 協定（無需模型）
printf '{"cmd":"init","profile":"chat","isolation":"clean_no_user_dict","top_k":4}\n{"cmd":"stats"}\n' | \
  uv run --no-project --python 3.12 python benchmarks/tw-ime-bench/adapters/cli_taipo.py --mock

# 包裝本機編譯完成的 taipo-key2text（需指定模型目錄）
uv run --no-project --python 3.12 python benchmarks/tw-ime-bench/adapters/cli_taipo.py \
  --mode key2text \
  --binary .build/release/taipo-key2text \
  --model-dir /path/to/key2text-int4
```

你可以使用 Taipo 官方桌面版安裝檔內附的模型權重執行評測，條件見 [MODEL_LICENSE.md 第 4 條「評測與跑分」](../../MODEL_LICENSE.md#4-評測與跑分)。

---

## 規格文件 / Specifications

- [spec/schema-v0.1.json](spec/schema-v0.1.json) — 單句題（D1–D4）與個人化多步驟劇本（D5）JSON Schema
- [spec/scoring-rules.md](spec/scoring-rules.md) — `strict_raw`、`strict_norm`、`moe_lenient`、`CharAcc`、`EN_Intact`、McNemar 與 Poisson 統計檢定規則
- [spec/adapter-protocol.md](spec/adapter-protocol.md) — Track A（Headless JSONL）與 Track B（macOS GUI Replay）協定及公平性申報卡規範

---

## 引用方式 / Citation

```bibtex
@misc{tw_ime_bench_2026,
  title        = {TW-IME-Bench: An Open Benchmark Suite for Taiwanese Zhuyin and Code-Switching Input Methods},
  author       = {TW-IME-Bench Contributors},
  year         = {2026},
  version      = {0.1-alpha},
  note         = {Datasets licensed CC0-1.0; evaluation code and scorers licensed Apache-2.0}
}
```
