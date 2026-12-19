# Spec 019: 私有 repo 同步到公開 repo

Status: Accepted（2026-10-28，使用者接受「決定」一節的 8 項建議）；2026-12-16 收緊公開出口（見「修訂 2026-12-16」）
Date: 2026-10-28
Traceability: enforced
Builds on: Spec 011（評測語料 `sentences.tsv`）、Spec 012（語音輸入）、`docs/process/workflow.md`（Gates、Core decision）

## Intent

開發在私有 repo 進行（完整歷史、PR、評測資料）。公開 repo `unknowntpo/taipo`（Apache-2.0）在 2026-10-28 由私有 `origin/main` 660654c 的清理快照建立，之後只靠手動更新。

使用者在私有 main merge 一個 PR 之後，公開 repo 自動收到同一份程式碼，且私有資料（評測語料原文、本機路徑、私人 email、錄音、模型權重、金鑰）一定不會出現在公開 repo。任何一條檢查不通過，就不 push（fail closed）。

## Evidence

- 2026-10-28 建立公開 repo 時，需要手動改 17 個路徑（見 Example）。手動重做這些修改容易漏，漏一次就把私有語料公開。
- 私有 `Data/asr-eval/sentences.tsv` 是使用者的 30 句真人評測語料（每句 9–36 字元）。其中幾句原文也寫進了測試與 spec；私有 main 有 6 個檔案含完整原句（測試 3 個、spec 2 個、fail-first 紀錄 1 個）。
- 草稿分支 `spec/016-vocab-feedback` 的 spec 含 4 句完整原句。它 merge 後若不處理，下一次同步就會公開。
- 私有 CI 跑在自架 runner `macbook`，只註冊在私有 repo。使用者規則：自架 runner 不可指向公開 repo（公開 repo 的 PR 可在 runner 上執行任意程式碼）。
- 私有 main 推送頻率：2026-10-14 到 10-28 共 16 次 first-parent commit，單日最多 7 次。

## Example

擷取時間 2026-10-28。私有 `origin/main` = 660654c（tree dc510c7，116 個檔案）。公開 `main` = 2debe2a（tree aa865b5，117 個檔案；歷史為 9de17d6 首次公開、26cc003 Breeze-ASR-25 來源註記、2debe2a README 路線圖與 explainer 用字）。兩邊 tree 的差異（`git diff --name-status`，不看歷史）就是同步必須重現的轉換：

| 路徑 | 差異 | 處理 | 原因 |
| --- | --- | --- | --- |
| `default.profraw` | 公開刪除（5.5 MB） | 源頭：私有也刪除，`.gitignore` 加 `*.profraw` | 誤 commit 的覆蓋率檔 |
| `Data/asr-eval/sentences.tsv` | 公開刪除 | 源頭搬到 `private/asr-eval/sentences.tsv`；`private/` 列入排除清單 | 私有語料，唯一必須排除的資料 |
| `Data/asr-eval/sentences.example.tsv` | 公開新增（3 句編造的句子） | 源頭：加進私有 | 公開也需要格式範例 |
| `LICENSE`、`NOTICE` | 公開新增 | 源頭：加進私有 | 授權不分公私 |
| `THIRD_PARTY_NOTICES.md` | 公開多 114 行 | 源頭：採用公開版 | 26cc003 的來源註記 |
| `README.md` | 公開改寫（功能、路線圖、隱私、授權） | 源頭：採用公開版 | 2debe2a；README 不需要分兩版 |
| `.gitignore` | 公開多 13 行（音檔、權重、`results/`、`models/`） | 源頭：採用公開版 | 防止誤 commit，私有也需要 |
| `Sources/taipo-asr/main.swift` | 公開版預設讀 `<dir>/sentences.tsv`，檔案不存在時提示 | 源頭：採用公開版 | 語料不再放 repo |
| `docs/explainers/taipo-decision-model.html` | 公開版把 6 個本機絕對路徑改成 repo 相對路徑 | 源頭：採用公開版 | 本機路徑不該進任何 repo |
| `Tests/TaipoIMETests/VoiceTests.swift`、`Tests/TaipoSpeechTests/MERTests.swift`、`Tests/TaipoSpeechTests/ReportTests.swift` | 私有語料原句換成編造的句子 | 源頭：採用公開版 | 測試只需要格式相同的句子 |
| `docs/specs/011-asr-eval/spec.md`、`docs/specs/012-voice-input/spec.md`、`docs/specs/012-voice-input/fail-first.txt` | 同上，原句換成編造的句子 | 源頭：採用公開版 | 同上 |
| `.github/workflows/ci.yml` | 私有 `runs-on: [self-hosted, macOS, ARM64]`；公開 `runs-on: macos-26` 並加 `permissions: contents: read` | 源頭：單一 ci.yml，依 `github.repository` 選 runner | 唯一真正因 repo 而異的設定 |

結論：17 個差異中，16 個可以在源頭消除，只剩「排除 `private/`」必須在同步時做。另有同步本身的檔案要排除：排除清單 `.public-exclude` 與同步 workflow `.github/workflows/public-sync.yml`。

洩漏檢查（leak gate）在兩棵 tree 上的實測結果（只列檔案數，不印內容）：

| 規則 | 私有 660654c（排除 `sentences.tsv` 後） | 公開 2debe2a |
| --- | --- | --- |
| 私有語料完整原句（去空白、小寫後比對） | 6 | 0 |
| 私有語料長片段（見 Behavior 5） | 6 | 0 |
| 絕對家目錄路徑 `/Users/<name>/` | 1（explainer） | 0 |
| 音檔、權重、profraw；或單檔大於 5 MB | 1（`default.profraw`） | 0 |
| 私人 email | 0 | 0 |
| 金鑰格式（GitHub、Hugging Face、AWS、私鑰） | 0 | 0 |

長片段的門檻也是實測挑的：把私有語料每句去空白、轉小寫，切成長度 N、至少含 K 個非 ASCII 字元的視窗，任一視窗出現在檔案中就算命中。

| N、K | 私有命中檔案 | 公開命中檔案（誤報） |
| --- | --- | --- |
| 10、1 | 7 | 1 |
| 10、2 | 6 | 0 |
| 12、2 | 6 | 0 |
| 只看漢字、連續 8 字 | 3（漏掉英文為主的句子） | 1 |

選 N=10、K=2：私有 6 個含原句的檔案全抓到，公開 0 誤報。比 N 短的整句直接當成一個視窗。

源頭對齊後的預期同步結果：私有 main 每 merge 一個 PR，workflow 產生一個公開 commit。2026-12-16 起 message 是固定格式（Behavior 7），例如

```
Sync from private main

Synced-From: <私有 main 的 40 字元 SHA>
```

作者與 committer 都是 `Eric Chang <10594519+unknowntpo@users.noreply.github.com>`。

## Behavior

1. **源頭對齊**：第一個實作切片把 Example 表中 16 個「源頭」差異搬進私有 main，該 commit 帶 trailer `Ported-From: unknowntpo/taipo@9de17d6`、`@26cc003`、`@2debe2a`。之後私有 main 本身就是公開安全的，只有排除清單列的路徑例外。
   - 不做 overlay（同步時改寫檔案內容）。日後若出現只該存在於公開版的內容，改源頭，不加 overlay。
2. **單一 ci.yml**：`runs-on: ${{ github.repository == 'unknowntpo/taipo-private' && fromJSON('["self-hosted","macOS","ARM64"]') || 'macos-26' }}`，並設 `permissions: contents: read`。
   - 安全邊界是 runner 只註冊在私有 repo，不是這個運算式。運算式寫錯時，公開 repo 的 job 只會排隊不會執行，不會跑到 `macbook`。
3. **排除清單 `.public-exclude`**：每行一個 pattern，`#` 開頭（可先有空白）為註解，即使內容是真實路徑也不生效。pattern 一律從 repo 根目錄算起（`private/` 不排除 `docs/private/`）；`dir/` 排除整個目錄，其他用 glob，`*`、`?` 不跨 `/`，`**` 可跨。初始內容：
   - `private/`（評測語料 `private/asr-eval/sentences.tsv`、私人比對清單 `private/leak-patterns.txt`、日後其他私有資料）
   - `.public-exclude`
   - `.github/workflows/public-sync.yml`
   - 這三項是必備項目（2026-12-16）。`public-sync.sh` 與 gate 各自檢查，缺任一項（含被改成註解）就失敗，不 push。
4. **產生公開 tree**：`scripts/public-sync.sh` 取私有 main 的 tree（不含未追蹤檔），刪掉符合排除清單的路徑，直接寫成新的 Git tree（`read-tree`、`ls-files -s`、`update-index --index-info`、`write-tree`）。不經過 checkout、`git archive` 或 `git add`，所以 filter、eol、`working-tree-encoding` 等屬性都不會改動 blob：公開 blob 就是私有 blob。物件放在暫存的 bare repo（有 `--public` 時是公開 repo 的 bare clone），以 alternates 借用私有 repo 的物件；兩個 repo 都不改。Dry run 另把原始位元組寫到 `<暫存目錄>/tree` 供檢視（印出 `tree: <目錄>`）。
   - `--source <rev>` 指定私有 commit（預設 `HEAD`）；`--source worktree` 改用工作目錄（已追蹤與未被忽略的未追蹤檔；被 `.gitignore` 忽略的檔案不算），用暫存 index，不改真正的 index，供本機與 G19 使用。
   - Gate 用 `${TAIPO_PYTHON:-python3} -I` 執行。本機測試用 uv 管理的 Python（`uv python find --python-preference only-managed`），找不到 uv 才用 `python3`（CI）。
   - 私有語料不在預設位置：本機評測用 `swift run taipo-asr ... --sentences private/asr-eval/sentences.tsv`。
5. **Leak gate**（`scripts/public_leak_gate.py`，只用 Python 標準函式庫）：`public-sync.sh` 用 `--git-dir` 模式直接掃描要推的 Git 物件：`git ls-tree -rz` 列出每個路徑、模式與物件 id，`git cat-file --batch` 取回儲存的原始位元組（含 symlink 目標）。Gate 自己雜湊每個掃過的 blob，用這些雜湊重建 tree 物件，結果必須等於要推的 tree；`--commit` 時也雜湊原始 commit 並核對其 tree 行。全部相符才把 `tree <id>`（與 `commit <id>`）寫進 `--verified` 檔。`--tree <目錄>` 模式只給單元測試與手動檢查。任一規則命中就失敗，輸出只有 `<代稱>:行號 規則名稱`（行號 0 表示整個檔案；commit 的路徑寫 `commit`），絕不印出命中的內容。規則名稱：`excluded-path`、`private-sentence`、`private-fragment`、`media`、`home-path`、`private-identity`、`secret`、`symlink`、`author`、`committer`、`private-phrase`、`private-asset`、`binary`、`message-format`、`gitlink`，以及 Behavior 14 的 `workflow-*`。掃描範圍：
   - **路徑**：輸出一律不印路徑或檔名，只印代稱 `redacted-<HMAC-SHA256(金鑰, 路徑) 前 12 個十六進位字元>`，金鑰是私有禁語清單的 SHA-256。沒有清單的人無法用猜檔名反查；持有清單的人用 `public_leak_gate.py --code-of <路徑> --phrases <清單>` 對照。每個檔案的相對路徑也跑規則 2、4、5、6、8，命中時輸出 `<代稱>:0 規則名稱`。`public-sync.sh` 在 gate 通過後才印差異檔案清單，所以外洩的路徑不會進 log。
   - **編碼**：檔案內容先用 UTF-8 解碼。若出現無效位元組或 NUL 字元，再用 UTF-16 LE、UTF-16 BE、Big5（cp950）、Latin-1 各解碼一次，每份解碼都掃描（同一行同一規則只報一次）。
   - **Symlink**：目標是絕對路徑、或解析後離開 tree，算 `symlink` 失敗（指向目錄的 symlink 也一樣）。`--git-dir` 模式不靠檔案系統，用字串判斷：`..` 只能出現在開頭，且不可多於 symlink 所在目錄的深度。其他 symlink 的目標字串跑規則 2、4、5、6；目標檔案本身照一般檔案掃描。
   - **Gitlink**：submodule（模式 160000）一律 `gitlink` 失敗。路徑有 `.git` 段也算 `excluded-path`。

   規則：
   1. 任何路徑符合排除清單（與第 4 條獨立重檢一次）。
   2. 私有語料：從私有 tree 的 `private/asr-eval/sentences.tsv` 讀入。完整句比對：去空白、轉小寫後整句出現。長片段比對：見 Example，N=10、K=2。
   3. 音檔或權重（`media`）：路徑中任何一段（含目錄，例如 `x.onnx/`）的副檔名為 `wav m4a flac caf mp3 aac ogg opus bin gguf ggml safetensors onnx pt pth npz mlmodel profraw`；或檔頭為 RIFF/WAVE、`GGUF`、`ftyp`。另外任何檔案大於 5 MB（5,242,880 位元組；目前最大的公開檔案是 2.3 MB 的 `zh.tsv`）。
   4. 絕對家目錄路徑：macOS 的 `/Users/<名字>/`、Windows 的 `<磁碟>:\Users\<名字>\`，以及 Linux 的使用者家目錄與 root 家目錄。Linux 兩種只在路徑開頭算（前面不是路徑字元），所以 `/tmp/home/...` 不算。`~/Library/...` 不算。
   5. 私人身分：`private/leak-patterns.txt` 列出的字串（例如擁有者的私人 email）。這份清單本身不公開，所以 gate 程式與測試裡都不出現私人 email。檔案內容、檔案路徑與 commit 訊息都比對，不分大小寫。也比對常見的改寫：十六進位或十進位的碼位清單（可混用，中間可夾註解）、字串跳脫（`\u{..}`、`\uXXXX`、`\UXXXXXXXX`、`\xXX`、`&#..;`、`%XX`）、單字元字串清單，以及相鄰或用 `+` 相接的字串。公開檔案不得以任何可還原的形式寫出清單上的名字。這項檢查的界線：它防的是不小心寫進去的常見寫法，不保證擋下任意自訂編碼（例如雜湊、Base64、位移或圖片裡的文字），所以不能取代人工審查。
   6. 金鑰格式：`gh[pousr]_` 加 36 字元、`github_pat_` 加 82 字元、`hf_` 加 30 字元以上、`AKIA` 加 16 字元、`-----BEGIN ... PRIVATE KEY-----`、`sk-` 加 20 字元以上、`xox[abp]-` 加 10 字元以上。`gh`、`hf_`、`AKIA`、`sk-`、`xox` 前面不可緊接英數字（避免 `desk-...` 這類誤報）。
   7. Commit metadata：author 與 committer 都必須是 `10594519+unknowntpo@users.noreply.github.com`；commit message 也跑規則 2、4、5、6、8。Message 必須是 Behavior 7 的固定格式，任何其他行都算 `message-format`。
   8. 私有禁語（`private-phrase`）：`private/leak-phrases.txt` 列出的字詞套用到所有路徑、每一行文字（含原始碼註解）、symlink 目標與 commit message。比對前只留字母與數字並轉小寫，所以空白、標點、註解符號與換行都不影響。跨行的字詞在開始那一行回報。私有語料的完整句也做跨行比對。
   9. 私有資產（`private-asset`）：不看大小。路徑任一段的副檔名為 `tpk1 mlmodelc mlpackage ckpt tflite h5 tiktoken p8 p12 pfx pem key jks keystore mobileprovision provisionprofile`，或任一段名稱為 `key2text-*`（模型目錄）；或檔名為 `*tokenizer*.json`、`tokenizer.model`、`coreml_config.json`、`*model_config*.json`、`user.json`、`.env`、`.env.*`、`id_rsa` 類私鑰；或檔頭為 `TPK1`；或檔名為 `*config*.json` 且 JSON 任一層含模型設定鍵（`model_type`、`architectures`、`hidden_size`、`vocab_size`、`compute_units` 等，見 `MODEL_CONFIG_KEYS`）。Gate 直接解析原始位元組（UTF-8、UTF-16、UTF-32），文字檢查接受的其他編碼若也能解析成 JSON，也要沒有模型設定鍵。無法解碼、不是 JSON、巢狀過深或超過搜尋上限的 `*config*.json` 一律失敗。
   10. 二進位檔（`binary`）：壓縮檔（副檔名或檔頭：zip、gzip、bzip2、xz、7z、rar、zstd、tar）一律失敗。先看副檔名：副檔名列在 `FORMAT_CHECKS`（png、jpg、gif、ico、icns、woff、woff2）的檔案，不論內容像不像文字，都必須是該格式的有效檔案（PNG 逐 chunk 驗 CRC、只允許影像與色彩 chunk；首塊是長度 13 的 IHDR，寬高大於 0，bit depth 與 color type 合法；至少一塊 IDAT 且連續，串接後解壓縮剛好等於 IHDR 要求的影像大小；末塊是長度 0 的 IEND，之後沒有資料；ICNS、WOFF、WOFF2 的長度欄位等於檔案大小；JPEG、GIF 的結尾標記），位於該格式在 `FORMAT_PATHS` 允許的目錄下（PNG：`site/`、`iOS/App/Assets.xcassets/`；其他格式：`site/`），且任何位置都沒有 `TPK1`。其他檔案若不是文字（UTF-8、UTF-16 或 Big5 嚴格解碼後沒有控制字元與未指派字元），只有 `BINARY_ALLOW_PATHS` 的路徑（兩個 `.tlex`，檔頭 `TLEX`）可以通過；未知副檔名沒有預設檔頭。
   11. Workflow：`.github/workflows/` 交給 Behavior 14 的檢查器（公開模式）。
   - 失敗輸出與 job summary 只有計數、`路徑:行號 規則名稱` 與代稱，不印命中的文字。
   - Gate 自己的原始碼、測試與本 spec 都會進公開 tree，所以都必須通過 gate。測試裡的假金鑰與假路徑在執行時用字串拼接產生，fixture 句子一律是編造的。
6. **Fail closed**：私有語料檔、`private/leak-patterns.txt` 或 `private/leak-phrases.txt` 不存在、為空或只有註解，排除清單不存在或缺必備項目，gate 程式出錯，都算失敗，不 push。
7. **Commit 形狀**：每次同步在公開 main 上最多產生一個 commit，parent 是當下的公開 main HEAD（只做 fast-forward，永遠不 force push）。Message 是固定格式（2026-12-16 起，不再列私有 commit 標題）：
   - 第一行 `Sync from private main`，第二行空白。
   - 第三行 trailer `Synced-From: <私有 40 字元 SHA>`。私有 SHA 不透露內容，用於稽核與判斷上次同步點。
   - 範圍（上次同步的私有 SHA 到這次）內帶 `Ported-From` 的私有 commit，若作者不是擁有者（noreply 或 `private/leak-patterns.txt` 列出的 email），且 email 是 GitHub noreply 格式，加 `Co-authored-by: <作者>`。其他 email 不加，只印人數。不加任何 AI 共同作者。
   - 沒有其他行。Message 也要過 gate（第 5.7 條）。
8. **公開 repo 上的其他 commit**：上次同步之後，公開 main 上每個 commit 必須在私有 main 歷史中有對應的 `Ported-From: unknowntpo/taipo@<完整 40 字元 SHA>` trailer。否則同步失敗，列出這些 SHA，不 push。
   - 「上次同步」是公開 main 上最新的同步 commit：author 與 committer 都是 noreply、只有一個 parent、第一行正好是 `Sync from private main` 且第二行空白、最後一個 `Synced-From` 是完整 SHA，該 SHA 在私有歷史中、是這次來源的祖先，而且這個 commit 的 tree 正好等於用該私有 commit（與它自己的 `.public-exclude`）重算的公開 tree。只帶 `Synced-From` 文字但不符合這些條件的 commit 算外部 commit。2026-12-16 以前的同步 commit 第三行起列私有標題，所以不要求整份 message 是 Behavior 7 的形狀；tree 比對已涵蓋內容。
   - 責任分工：本機檢查保證「被當成同步點的 commit，內容正好是某個私有祖先的公開 tree」。偽造的同步點即使標題與 SHA 都對，tree 也必須等於那份公開 tree，等於撤銷了之前所有未移植的變更，所以略過它們不會漏掉任何仍在公開 tree 裡的內容。誰能在公開 main 上留下 commit，由 GitHub 公開 repo 的分支保護負責：main 禁止 force push 與刪除，只允許 deploy key 與擁有者推送，外部貢獻走 PR。本機無法查驗線上分支保護，一次性設定（見下）要開啟它。
   - 外部貢獻的處理：在私有 repo 用 `git am` 套用（保留原作者），commit 加 `Ported-From`；公開 PR 關閉並附上同步 commit 連結。下一次同步會把內容帶回公開 repo。
9. **冪等**：產生的 tree 與公開 main HEAD 的 tree 相同時，不產生 commit，印出 `already in sync`，exit 0。
10. **本機 dry-run**：`scripts/public-sync.sh --dry-run [--public <path-or-url>]` 產生 tree、跑 gate、與公開 main 比較，gate 通過後印出差異檔案清單，不 push、不改任何 repo。在 Actions 上（有 `GITHUB_STEP_SUMMARY` 時），dry run 也寫 job summary：私有 SHA、會 push 的 commit 與公開 HEAD（或 `already in sync`）、差異檔案清單、每條 gate 規則的命中數。不寫檔案內容。
11. **觸發與 runner**：私有 repo 的 `.github/workflows/public-sync.yml`，`on: push: branches: [main]` 與 `workflow_dispatch`（輸入 `dry_run`）。
    - `runs-on: ubuntu-latest`（GitHub-hosted；只需 git、bash、python3，不需 Swift）。不用 `macbook`。
    - 兩個 job：`dry-run`（手動 `dry_run=true`）與 `sync`（真同步）。兩者的 `if` 都要求 `github.repository == 'unknowntpo/taipo-private' && github.ref == 'refs/heads/main'`，所以從其他分支手動執行不會進入任何步驟。`concurrency: public-sync`，不取消進行中的 run。
    - 只有 `sync` job 使用 environment `public-sync`。只有它唯一名為 `Sync` 的步驟、在 `env` 的同名鍵、以完整值 `${{ secrets.PUBLIC_DEPLOY_KEY }}` 拿到金鑰。`Sync` 必須是該 job 的最後一步，之前只能是 `actions/checkout` 步驟，所以沒有後續步驟能讀 runner 暫存目錄的金鑰檔。寫入金鑰檔後立刻 `unset`，步驟結束時刪除金鑰檔。每個 workflow 的 checkout 都設 `persist-credentials: false`。Behavior 14 的檢查器驗證這幾條。
    - Push 觸發的真同步另外要求 repo variable `PUBLIC_SYNC_ENABLED` 為 `true`。這讓本 PR merge 後、一次性設定完成前，push 不會因為缺 secret 而失敗；設定完成後才開啟。`workflow_dispatch` 不看這個變數。
    - 真同步步驟在 `PUBLIC_DEPLOY_KEY` 為空時失敗（fail closed）。SSH 以 GitHub 公布的 ed25519 host key 驗證（`StrictHostKeyChecking=yes`），不用 `ssh-keyscan`。
    - 公開 repo 上不放任何帶 secret 的 workflow。公開 repo 自己的 CI 跑在 GitHub-hosted `macos-26`。
12. **認證**：公開 repo 的 deploy key（寫入權限，ed25519）。私鑰存成私有 repo environment `public-sync` 的 secret `PUBLIC_DEPLOY_KEY`，environment 只允許 `main` 分支。
13. **PR 前檢查**：私有 ci.yml 多一個 job `public-sync-dry-run`（`ubuntu-latest`，`if: github.repository == 'unknowntpo/taipo-private'`），跑 `scripts/public-sync.sh --dry-run --public https://github.com/unknowntpo/taipo.git`。把私有原句寫進測試的 PR 在 merge 前就失敗，而不是 merge 後同步失敗。放在 ubuntu 而不是 `macbook`，因為它只需要 git、bash、python3。
14. **Workflow 政策**（`scripts/workflow_policy.py`，只用標準函式庫，另需一個標準 YAML 解析器）：用嚴格的 YAML 子集解析器讀 workflow（不靠字串比對）。不認得的語法（anchor、alias、tag、flow mapping、merge key、重複 key、tab 縮排、多行 plain scalar、未加引號且含 `: ` 或以 `:` 結尾的 plain scalar、折疊區塊內縮排更深的行、多份文件）一律 `workflow-parse` 失敗。每個 workflow 也交給標準 YAML 解析器（能匯入時用 PyYAML，PATH 上有 `ruby` 時用 Psych，兩者都有就都用）。標準解析器報錯、兩邊的樹（mapping、sequence、scalar 文字）不同、或機器上沒有任何標準解析器，都算 `workflow-parse`。Gate 呼叫同一個函式，所以同步前也會擋下 GitHub 無法解析的 workflow。每個 workflow 檔對照 `PUBLIC_WORKFLOWS`（`ci.yml`、`pages.yml`）或 `PRIVATE_WORKFLOWS`（`public-sync.yml`）的一列，值必須完全相同：
    - `workflow-unknown`：公開樹（gate 與 `--public`）只能有 `PUBLIC_WORKFLOWS` 列出的檔案。
    - `workflow-event`：事件不在該列，或是特權事件（`pull_request_target`、`workflow_run`、`issue_comment` 等）。
    - `workflow-permissions`：頂層沒有 `permissions`、用 `write-all` 之類的字串，或任何層級超過該列。`pages.yml` 頂層只有 `contents: read`；`pages: write` 與 `id-token: write` 只允許在 `deploy` job（`job_permissions`）。
    - `workflow-runner`：`runs-on` 不在該列。唯一允許的自架 runner 是 Behavior 2 的完整運算式。
    - `workflow-action`：`uses` 不在該列（含本地 action 與 `docker://`），或 `actions/checkout` 沒有字面值 `persist-credentials: false`。
    - `workflow-secret`：任何不在該列的 `secrets.<名稱>`、動態的 `secrets[...]`、`toJSON(secrets)`、`secrets: inherit`。私有 secret 只能在 Behavior 11 描述的位置：指定 job、指定 environment、核准的 `if`、唯一且為最後一步的指定步驟、`env` 的同名鍵、完整值。
    - 運算式：`${{ ... }}` 與每個 `if:` 依 GitHub 運算式語法切 token：單引號字串（`''` 代表一個引號）、識別字、數字、運算子與括號。字串裡的 `}}` 或 `(` 只是文字。未閉合的運算式或不認得的字元（例如雙引號）算 `workflow-parse`。
    - 核准條件（`job_ifs`）：`pages.yml` 與 `public-sync.yml` 的每個 job 必須有正好等於核准字串的 `if:`（逐 token 比對，只忽略空白）。未列的 job id、多一個子句、頂層 `||` 都算 `workflow-job`。
    - `workflow-upload`：`actions/upload-artifact`、`actions/cache` 一律失敗。`actions/upload-pages-artifact` 只能在 `pages.yml`，`path` 必須正好是 `site`，job `if` 必須包含 `github.repository == 'unknowntpo/taipo'` 與 `github.ref == 'refs/heads/main'`，push 只能是 `main`。
    - `workflow-job`：不認得的頂層、job 或 step key（含 reusable workflow 的 `uses`），以及出現同步腳本的測試開關（`PUBLIC_SYNC_TEST_MODE`、`PUBLIC_SYNC_BEFORE_PUSH`、`TAIPO_PYTHON`）。
    - Context 名稱不分大小寫（`SECRETS.X` 等同 `secrets.X`）。
    - 公開與私有 ci.yml 的 `site-checks` job 執行 `python3 -I scripts/workflow_policy.py` 與三個 Python 單元測試；gate 在公開樹上以公開模式執行同一份檢查。
15. **真同步守門**：不帶 `--dry-run` 時：
    - 拒絕所有測試覆寫（`--exclude-file`、`--corpus`、`--patterns`、`--phrases`、`--main-ref`）、`PUBLIC_SYNC_BEFORE_PUSH`、`TAIPO_PYTHON`（gate 一律用 `python3 -I`）與 `--source worktree`。`--public` 只能是 `git@github.com:unknowntpo/taipo.git` 或 `https://github.com/unknowntpo/taipo.git`，分支只能是 `main`。
    - 來源 commit 必須在私有 main（預設 `refs/remotes/origin/main`）上，否則失敗。
    - Gate 用 `--git-dir --commit` 直接掃描要推的原始 commit 與 tree 物件（Behavior 5）。推送前（含 hook 之後）再驗一次：gate 寫進 `verified` 的 tree 與 commit id 分別等於要推的 tree 與 commit，該 commit 的 tree 與唯一 parent 分別是掃過的 tree 與對帳過的公開 HEAD。任何一項不符就失敗。
    - 測試模式（`PUBLIC_SYNC_TEST_MODE=1`，只給測試用）允許上述覆寫與 hook，但 `--public` 只能是本機目錄。Workflow 不可設定這兩個開關（Behavior 14）。
16. **不轉送 Git 診斷**：Git 的警告與錯誤可能引用檔名、`.gitattributes` 內容或檔案內容。`public-sync.sh` 把每個 git 子行程的 stderr 收進暫存檔，從不印出。步驟失敗時只印步驟名稱與 exit code；有診斷時只印行數。Gate 自己的錯誤只印例外類別，不印內容或路徑。
17. **公開跨裝置矩陣**（`ci.yml`，規則在 `scripts/workflow_policy.py` 的 `CI_JOBS`、`PUBLIC_JOBS`、`ARTIFACTS`，檢查在 `scripts/ci_matrix.py`）：公開 repo 的 GitHub 託管標準 runner 免費，私有 repo 不加 job、不加費用。
    - `CI_JOBS` 列出 `ci.yml` 的每個 job 與它的 runner、`needs` 與 `if`（沒有就是 `None`）。未列的 job → `workflow-job`；runner 不同 → `workflow-runner`；`needs` 或 `if` 不同 → `workflow-job`。其中的矩陣 job（`PUBLIC_JOBS`）的 `if` 必含 `github.repository == 'unknowntpo/taipo'`。
    - `changes` job 輸出 `has_linux`：`linux/rust/Cargo.toml` 是一般檔案，且 `linux`、`linux/rust`、`linux/rust/Cargo.toml` 都不是 symlink 時為 `true`；輸出不是 `has_linux=true` 或 `has_linux=false` 時步驟失敗，Linux job 不會默默跳過。四個 Linux job 另需 `has_linux == 'true'`，所以 `linux/` 進 main 之前自然跳過。
    - Artifact：只有 `ARTIFACTS` 列的 (job, action) 能上傳或下載，`with:` 必須完全相同，步驟或 job 必須只在公開 repo 執行。上傳的 `path` 逐一列出 `ci-artifacts/<資料夾>/` 下的檔名（含 `SHA256SUMS`），不上傳整個資料夾，所以其他步驟寫進資料夾的檔案（例如 `all.tar`）不會被帶走。上傳步驟的前一步必須正好是 `PRODUCERS` 列的產生步驟（`name`、`if`、`run` 完全相同，沒有其他鍵），中間不得插入任何步驟。下載路徑必須是上傳的資料夾。保存 1 天（上限 3 天）。任何 job 或步驟都不得設 `continue-on-error`（`workflow-job`）。`ci_matrix.py pack` 只打包列出的檔案與資料夾，拒絕 symlink 與私有資產檔名（權重、編譯模型、`.tpk`、tokenizer、模型設定、`user.json`、金鑰），附 `SHA256SUMS`。`pack` 與 `sums` 都要求輸出資料夾是空的。`sums --from SRC NAME=GLOB...` 要求 `SRC` 每個 GLOB 正好一個一般檔案、沒有其他檔案，並以固定名稱複製。下載端 `verify --expect` 要求清單正好是預期的檔名，且與資料夾完全一致；`unpack` 只解出一般檔案與資料夾。
    - macOS：`core` 在公開 repo 打包 arm64 release `taipo` 與 `Taipo_TaipoCore.bundle`。`macos-15-compat` 驗雜湊、以 `vtool -show-build` 確認最低版本不高於 14.0、以 `otool -L` 確認只連系統或 `@` 相對路徑的 dylib，然後在空的暫存目錄跑 `taipo sim scripts/ci-fixtures/macos-compat-no-model.json --no-model`。`macos-15-build` 用 `DEVELOPER_DIR=/Applications/Xcode_26.3.app/Contents/Developer`，印出系統、架構、Xcode 與 Swift 版本，缺 Xcode 26.3 就失敗，再跑 `swift test --no-parallel`。`otool -L` 的路徑含 `.`、`..` 或 `//` 也失敗（例如 `/usr/lib/../../tmp/bad`）。`vtool` 或 `otool` exit 非 0 時失敗。公開 repo 的 `core` 與 `macos-15-build` 在 `swift test` 前執行 `scripts/ci-uv.sh`：Spec 029 的 Y4 經 `scripts/asr/s2twp.py`（`uv run`）計分，沒有 `uv` 時判定會變成 `UNDERPOWERED_INCONCLUSIVE`。`ci-uv.sh` 只在 macOS arm64 執行，從 uv 的 GitHub release 下載固定版本（`UV_VERSION`），以 `UV_SHA256` 核對後才解開，確認 `uv --version`，再把目錄放到 PATH 最前面。不用 brew，不用浮動版本。
    - iOS（`ios-sim`）：公開 repo 的 `macos-26` 以 iOS Simulator 跑 `TaipoIOSUnitTests`，沒有模型、沒有簽章、沒有 secret，`timeout-minutes: 30`。`scripts/ci-xcodegen.sh` 只在 macOS arm64 執行：從 XcodeGen 的 GitHub release 下載固定版本（`XCODEGEN_VERSION`），以 `XCODEGEN_SHA256` 核對後才解開，確認 `xcodegen --version`，再把 `bin/` 放到 PATH 最前面；不用 brew。`scripts/ci-ios-sim.sh` 要求 `iOS/Vendor/` 不存在，以 CI 專用的 `scripts/ci-ios-sim/project.yml` 產生專案。這個 overlay `include` 出貨的 `iOS/project.yml`（不修改），只把 `Vendor/SherpaOnnxC.xcframework` 換成 CI 專用的連結替身 `scripts/ci-ios-sim/stub/`，並拿掉 `Vendor/key2text-v4`、`Vendor/model`、`Vendor/corpus`。替身只宣告 `iOS/App/LiveVoice.swift` 用到的 API，建立函式一律回傳 NULL，所以辨識器在 CI 永遠載入失敗。出貨與發版（`scripts/ios/upload-testflight.sh`）仍用 `iOS/project.yml` 與真的 xcframework。XcodeGen 產生專案後，`iOS/` 下的檔案必須不變。`ci_matrix.py ios-simulator` 從 `xcrun simctl list devices available -j` 選一台可用、iOS 17.0 以上的 iPhone（先選最新 runtime，再依名稱；不寫死機型）；腳本以它的機型與 runtime 建一台新的模擬器，結束時刪除。`xcodebuild test` 帶 `CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO` 與 `-resultBundlePath`。`ci_matrix.py ios-results` 讀 `xcresulttool get test-results summary` 與 `tests`，以下條件全部成立才通過：`xcodebuild` exit 0、結果 `Passed`、通過數大於 0、失敗 0、計數相加正確，且通過、skip、失敗、預期失敗（`expectedFailures`）四個計數都與測試樹的 `Passed`、`Skipped`、`Failed`、`Expected Failure` 數目相同、被 skip 的測試都在 `IOS_MODEL_TESTS` 或 `IOS_ON_DEMAND_TESTS`。`IOS_MODEL_TESTS` 共 79 項：78 項是需要 Key2Text v4 模型的測試，缺模型時由 `requireBundledKey2TextV4()`、`requireV4Model()`，或該類別 `setUp` 檢查 `IOSKey2TextEngine.bundledVariants`（AB9）丟出 `XCTSkip`；另 1 項是 Qwen3-ASR 冒煙測試 `IOSQwen3ASRSmokeTests/testQwen3ASRRealLoadAndDecodeSmoke()`，`scripts/ci-ios-sim.sh` 把 `TEST_RUNNER_TAIPO_QWEN3_ASR_MODEL_DIR` 指向不存在的資料夾，它因此丟出 `XCTSkip`。`IOS_ON_DEMAND_TESTS` 共 16 項，有沒有模型都跳過：15 項是設了 `TAIPO_MEASURE` 才執行的量測，1 項是需要郵件帳號的寄送頁測試。不需要模型的檢查要放在不會 skip 的測試裡。輸出印出各計數與每個被 skip 的測試。
    - Linux：`linux-simd` 用 `ci_matrix.py simd` 跑三個獨立的 `cargo test --locked -- --show-output` 行程（無變數、只設 `TAIPO_K2T_NO_VNNI=1`、只設 `TAIPO_K2T_SCALAR=1`），兩個 kernel 測試都必須執行。Kernel 測試必須印出實測命中數 `branch_hits: scalar=N avx2=N vnni=N`（每個測試一行，各行相加；`--show-output` 讓通過的測試也印出）。依 CPU 旗標推得的預期分支（`expected=`）命中 0 次、沒有 `branch_hits:` 行、格式不符、或該模式不可能走的分支有命中，都失敗。輸出印出預期分支、實測命中（`hits=`）、測試數與這台 CPU 無法覆蓋的分支（`uncovered=`，例如沒有 AVX-VNNI 時 auto 與 no-vnni 走同一分支，須由具備該指令集的機器補測）。`linux/`（PR #91）的 kernel 測試必須輸出 `branch_hits:`，否則 `linux-simd` 與 `linux-arm64` 會失敗。`linux-deb-2204` 在 `ubuntu-24.04` 上以固定 digest 的 `ubuntu:22.04` 容器建置兩個 `.deb`，以固定名稱 `taipo-ibus.deb`、`fcitx5-taipo.deb` 只上傳這兩個檔與 `SHA256SUMS`。`linux-install-matrix` 在 `ubuntu:22.04`、`ubuntu:24.04`、`debian:12`（固定 digest）的乾淨容器驗雜湊、以固定路徑 `apt-get install` 兩個套件，再用 `ci_matrix.py elf --machine x86_64 --package-file fcitx5-taipo:fcitx5-taipo.so` 檢查三個成品：`taipo-ibus-engine`、`libtaipo_core.so`，以及 `dpkg -L fcitx5-taipo` 中恰好一個、為一般檔案的 `fcitx5-taipo.so`（0 個或多於 1 個都失敗；不用命令替換）。每個成品須是 x86-64 的 ELF64；`readelf -V` 的需求不超過 `GLIBC_2.35`、`GLIBCXX_3.4.30` 與 `CXXABI_1.3.13`（固定 digest 的 `ubuntu:22.04` 與 `debian:12` 內 `libstdc++.so.6` 實測的最高版本），不得有 `GLIBC_PRIVATE` 等非數字版本名稱，每個 `File` 的 `Name` 數等於 `Cnt`；`ldd -r` 有輸出且無缺庫與缺符號。`readelf`、`ldd`、`dpkg` exit 非 0 都失敗。載入檢查以 `ldd -r`（完整重定位）為準；實際 `dlopen` 與 IBus、Fcitx5 執行期載入不在本版範圍。最後以非 root 使用者跑 `taipo-setup doctor --framework ibus --json` 並核對五個檢查。`linux-arm64` 確認 `aarch64`，跑 Rust 測試（純量分支）與原生 release 建置，不產 `.deb`（打包腳本只支援 amd64）。

### 一次性設定（G7 前，由使用者執行）

1. 產生金鑰（不設密碼）：`ssh-keygen -t ed25519 -N "" -C "taipo-public-sync" -f taipo_public_sync`。
2. 把公鑰加成公開 repo 的 deploy key，勾選寫入權限：`gh repo deploy-key add taipo_public_sync.pub --repo unknowntpo/taipo --title taipo-public-sync --allow-write`。
3. 建立私有 repo 的 environment `public-sync`，只允許 `main` 分支部署：`echo '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}' | gh api -X PUT repos/<owner>/<private-repo>/environments/public-sync --input -`；再 `gh api -X POST repos/<owner>/<private-repo>/environments/public-sync/deployment-branch-policies -f name=main -f type=branch`。
4. 把私鑰存成該 environment 的 secret：`gh secret set PUBLIC_DEPLOY_KEY --repo <owner>/<private-repo> --env public-sync < taipo_public_sync`。
5. 刪掉本機的私鑰檔（移到垃圾桶）。之後只存在 GitHub secret 裡。
6. 在 Actions 手動執行 `public-sync`，`dry_run=true`，檢查差異清單與 gate 結果。
7. 再手動執行一次，`dry_run=false`。確認公開 main 多一個 commit、公開 CI 在 `macos-26` 通過。
8. 開啟 push 觸發：`gh variable set PUBLIC_SYNC_ENABLED --repo <owner>/<private-repo> --body true`。
9. 開啟公開 repo `main` 的分支保護（Behavior 8 的責任分工）：禁止 force push 與刪除，只允許 deploy key 與擁有者推送。

## Acceptance

### Behavior
- G1：具名測試：fixture 私有 repo 有 `private/a.tsv`、`.public-exclude`、`docs/x.md`；產生的 tree 不含前兩者，含 `docs/x.md`（正向對照）。`dir/` 與 `*` glob 的邊界各一個 case。另外：註解行 `#notes.md` 不排除根目錄的 `#notes.md`；`private/` 不排除 `docs/private/x.md`（產生器與 gate 各驗一次）。
- G2：具名測試：`--dry-run` 對 fixture 公開 repo（本機路徑）執行後，公開 repo 的 refs 與 HEAD 不變，暫存目錄含產生的 tree，輸出列出差異檔案。
- G3：具名測試：同步一次後，私有 repo 沒有新 commit 時再跑一次，公開 repo 沒有新 commit，輸出 `already in sync`，exit 0。
- G4：具名測試：同步 commit 的 parent 是原公開 HEAD；author 與 committer 是 noreply；message 正好是 `Sync from private main`、空行、`Synced-From: <私有 SHA>`，沒有私有標題與 `#數字`。
- G5：[measure] 源頭對齊切片 merge 後，對私有 main 跑 `--dry-run --public` 公開 2debe2a。Example 表中 16 個源頭路徑必須與公開版逐位元相同；其餘差異只能是 660654c 之後私有 main 新增或修改、且不在排除清單內的路徑。把差異清單記錄在本 spec。
- G6：[deploy] 私有 PR 加入一句編造的 fixture 原句（臨時放進 `private/asr-eval/sentences.tsv` 與一個測試檔），PR 上的 dry-run 步驟失敗；移除後通過。
- G7：[manual] 第一次真正同步：使用者建立 deploy key 與 environment，`workflow_dispatch` 先跑 `dry_run=true` 檢視差異清單，再跑一次真同步。公開 main 多一個 commit，公開 CI 在 `macos-26` 通過。確認 deploy key 可以 push `.github/workflows/` 下的檔案。

### Failure and retry
- G8：具名測試：產生的 tree 中某檔含 fixture 私有句的完整句（含不同空白與大小寫）→ gate 失敗，輸出 `路徑:行號 private-sentence`。stdout 與 stderr 都不含該句子（「不出現」斷言）。正向對照：同一檔換成不相關句子 → 通過。
- G9：具名測試：含 fixture 句子中長度 10、2 個非 ASCII 字元的片段 → 失敗。邊界：長度 9 的片段、或只有 ASCII 的 10 字元片段 → 通過。行尾且是句子最後一個視窗的片段 → 失敗。
- G10：具名測試：直接把含 `private/x` 的 tree 交給 gate → 失敗（規則 5.1 獨立於第 4 條）。
- G11：具名測試：`.wav` 副檔名、改名為 `.txt` 但檔頭為 RIFF/WAVE、`GGUF` 檔頭、5 MB + 1 位元組的檔案 → 各自失敗。`ftyp` 檔頭 → `media`；`x.mlpackage/` 目錄下的檔案 → `private-asset`（2026-12-16 起 `mlpackage` 歸私有資產）。正向對照：5 MB 整的文字檔通過。
- G12：具名測試：含 `/Users/` 加名字加斜線的路徑 → 失敗；`~/Library/Application Support/Taipo` → 通過。
- G13：具名測試：fixture `leak-patterns.txt` 列 `someone@example.com`，tree 中出現 → 失敗；未列的 email → 通過。
- G14：具名測試：每種金鑰格式各一個執行時拼出的假值 → 失敗；長度少一個字元 → 通過。`AKIA` 前面緊接英數字 → 通過。
- G15：具名測試：commit author 或 committer 不是 noreply → 失敗；message 含 fixture 私有句 → 失敗。
- G16：具名測試：私有語料檔不存在、為空；`leak-patterns.txt` 不存在；`.public-exclude` 不存在；私有禁語清單不存在或只有註解 → 各自失敗，不 push。
- G17：具名測試：公開 fixture main 多一個非同步 commit → 失敗並列出其 SHA，公開 refs 不變。私有 repo 加上帶 `Ported-From: unknowntpo/taipo@<該 SHA>` 的 commit 後 → 同步成功，fast-forward。
- G18：具名測試：同步期間公開 main 被推進（模擬競爭）→ push 被拒、失敗，不 force push；重跑後成功。
- G19：具名測試：gate 掃描本 repo 自己產生的公開 tree（含 gate 程式、測試、本 spec）→ 通過。
- G22：具名測試：檔名含 fixture 私有句、長片段、家目錄路徑、`leak-patterns.txt` 字串、金鑰格式 → 各自失敗，輸出 `redacted-<12 hex>:0 規則名稱`；同檔內容的其他命中也用同一個代稱；被排除且外洩的路徑也用代稱。stdout、stderr 都不含原始路徑或句子；代稱在兩次執行間相同。經 `public-sync.sh` 時，gate 失敗不印差異檔案清單。正向對照：一般檔名通過。輸出一律用 HMAC 代稱：內容命中時也不印檔名；代稱等於 `--code-of` 的結果，換一份禁語清單代稱就不同。
- G23：具名測試：fixture 私有句以 UTF-16（有 BOM、無 BOM LE、BE）或 Big5 存檔 → 各自失敗，輸出 `<代稱>:行號 private-sentence`；UTF-16 的假金鑰 → `secret`。正向對照：Big5 的不相關句子通過。
- G24：具名測試：symlink 指向 `../..` 外、絕對路徑、或絕對路徑的目錄 → `symlink` 失敗。正向對照：tree 內的檔案與目錄 symlink 通過。目標字串含 fixture 私有句的 symlink → `private-sentence`。`--git-dir` 模式以字串判斷：`x/../../README.md`、比所在目錄深的 `..`、絕對路徑 → `symlink`；`../README.md`（在子目錄內）通過。Gitlink → `gitlink`。
- G25：具名測試：`--source worktree` 的 tree 含未追蹤、未被忽略的檔案，不含被 `.gitignore` 忽略的檔案；真正的 index 不變。
- G26：具名測試：`.public-exclude` 少了三個必備項目之一（或改成註解）→ `public-sync.sh`（dry run 與真同步）與 gate 各自失敗，公開 refs 不變。正向對照：開頭有 `/` 或多列其他項目 → 通過。
- G27：具名測試：非測試模式的真同步遇到本機 `--public`、任一測試覆寫、`PUBLIC_SYNC_BEFORE_PUSH`、`TAIPO_PYTHON`、`--branch` 不是 `main` → 各自失敗；測試模式的 `--public` 是 URL → 失敗；`--source worktree` 的真同步 → 失敗；來源 commit 在 topic 分支、不在私有 main → 失敗，公開 refs 不變。合併進 main 後 → 成功。Workflow 設定測試開關 → `workflow-job`。
- G28：具名測試：gate 通過後、push 前把 `verified` 裡的 commit 或 tree id 改掉 → 失敗，公開 refs 不變。正向對照：dry run 印出 `verified: commit`。`working-tree-encoding=ISO-8859-1` 的檔案（工作目錄是 Latin-1 `e9`，blob 是 UTF-8 `c3 a9`）含禁語 → dry run 與真同步都以 `private-phrase` 失敗，輸出不含檔名與禁語，公開 refs 不變（Astra 重現 A）。Gate 重建的 tree id 等於 `git rev-parse HEAD^{tree}`（含子目錄、可執行檔與 symlink）；`--extract` 寫出原始位元組。
- G29：具名測試：非 noreply 作者帶 `Synced-From` 的公開 commit、`Synced-From` 不在私有歷史的公開 commit、只有 7 字元 `Ported-From` 的移植 → 各自當成外部 commit 失敗並列出 SHA。完整 SHA 的 `Ported-From` → 成功。noreply、單一 parent、完整祖先 SHA，但標題不是固定標題、或 tree 不等於該私有 commit 的公開 tree 的 commit → 不算同步點，之前未移植的公開 commit 仍被列出（Astra 重現 C）。
- G30：具名測試：workflow 檢查器解析本 repo 的 workflow（含 block scalar 內的 `#` 與 `: `）並通過，標準 YAML 解析器（Ruby 必測，PyYAML 有就測）讀出的樹與子集解析器相同：有 `.public-exclude` 的私有 repo 必須有 `ci.yml`、`pages.yml`、`public-sync.yml` 三檔，缺任一檔 → 失敗；沒有 `.public-exclude` 的公開副本必須有 `ci.yml`、`pages.yml`，且不得有 `public-sync.yml`，有 → 失敗；不支援的 YAML 語法 → `workflow-parse`；8f41cb7 `ci.yml:271` 未加引號的 `.deb: the`、尾端 `:`、flow 項目內的 `a: b` → `workflow-parse`，整段加引號 → 通過；標準解析器讀法不同的值（雙引號內的 `\t`）、沒有任何標準解析器 → `workflow-parse`；折疊區塊的空行讀成換行，縮排更深的行 → 失敗；未知 workflow、各種 secret 引用、`secrets: inherit`、特權事件、未列的 runner、未列的 action、權限超出、upload-artifact、cache、Pages 上傳 `site` 以外的路徑或缺 main 條件 → 各自失敗。`public-sync.yml` 的 sync job 缺 main 條件、金鑰出現在其他步驟或 job env、缺 environment → `workflow-secret`。輸出不含 secret 名稱以外的值。Gate 對公開樹執行同一檢查。引號內的 `}}`（含 `''` 跳脫）不結束運算式；引號內的 `(` 不改變括號深度；未閉合運算式與雙引號 → `workflow-parse`（Astra 重現 B）。`pages.yml` 與 `public-sync.yml` 的 job `if` 多一個子句、改 job id、頂層 `||` → `workflow-job`。金鑰出現在 sync job 的其他步驟、Sync 之後還有步驟、Sync 前有非 checkout 步驟、兩個 Sync、別的 env 鍵、值多了文字、出現在 `run` → `workflow-secret`（Astra 重現 B-extra）。checkout 缺少或不是字面 `persist-credentials: false` → `workflow-action`。`pages.yml` 頂層有 `pages: write` → `workflow-permissions`。
- G31：具名測試：200 位元組的 `site/debug/key_tokenizer.json`、`*.tpk1`、`TPK1` 檔頭、`*.mlmodelc/`、`*.p8`、`*.p12`、`*.pem`、`*.key`、`user.json`、`.env` → `private-asset`；zip（含改名為 `.txt`）、gzip、`.tar`、未知二進位、檔頭不符的 `.png`、不在允許路徑的 `.tlex` → `binary`。正向對照：PNG、SVG、WOFF2、ICNS、兩個 `.tlex`、`zh.tsv`、`KeyTokenizer.swift`、Big5 與 UTF-16 文字通過。經 `public-sync.sh` 時輸出不含檔案內容。`coreml_config.json`、`*model_config*.json`、`key2text-*/`、`*.mlpackage/`、含模型設定鍵的 `*config*.json` → `private-asset`；`site/a.dat`（NUL 開頭）、PNG 檔頭後接 `TPK1` 的 `.png`、純文字的 `bad.png`、帶 `TPK1` 或 `tEXt` 的有效 PNG、允許路徑外的 PNG、長度不符的 WOFF2 → `binary`（Astra 重現 D）。UTF-8 與 UTF-16（含 BOM）含模型鍵的 `site/app-config.json`、解析失敗或 `[`/`{` 巢狀超過 64 層（`JSON_DEPTH_LIMIT`，明確上限，不依賴直譯器遞迴限制：Python 3.14+ 能解析 10 萬層巢狀）的 `*config*.json` → `private-asset`，正好 64 層與字串內的括號通過；Astra 重現的 32 位元組空 IHDR `site/fake.png`、沒有 IDAT、IDAT 無法解壓縮或大小不符的 PNG → `binary`（Astra Gate-2）。正向對照：沒有模型鍵的 `site/config.json`（UTF-8 與 UTF-16）、`taipo-key2text-helper/`、repo 內所有 PNG、合成 1×1、跨兩塊 IDAT 與交錯 PNG。
- G32：具名測試：私有禁語出現在原始碼註解（大小寫、標點不同）、拆在多行、檔名、symlink 目標、commit message → 各自 `private-phrase`，輸出不含禁語；私有語料完整句拆在兩行 → `private-sentence`。禁語清單不存在、為空或只有註解 → gate 回傳 2。正向對照：只出現禁語的一部分 → 通過。
- G33：具名測試：只改 `private/` 的私有 commit 標題含合成標記，接著一個公開變更 → 同步 message 正好是固定格式；message、stdout、stderr、job summary 都不含標記。GitHub noreply 的外部作者 → `Co-authored-by`；其他 email → 不加、只印人數、不印 email。Gate：多一行標題、非 noreply 的 `Co-authored-by`、缺 `Synced-From` → `message-format`；macOS、Linux、Windows 家目錄 → `home-path`，`/tmp/home/...` 與 `~/Library/...` 通過。
- G34：具名測試：`check-release-consistency.py` 在有 `private/` 的 checkout 中，私有禁語清單不存在或只有註解 → 失敗；清單有項目時，命中的公開文字只回報 `檔案:行號`，不印禁語。沒有 `private/`（公開 repo）→ 只用公開字詞，通過。
- G35：具名測試：私有 repo 有 `CustomerName.md`（內容含禁語）與會讓 Git 警告的 `.gitattributes`（屬性名含禁語）。dry run（`--source HEAD` 與 `worktree`）失敗並輸出該檔的代稱；stdout、stderr、job summary 都不含 `CustomerName` 與禁語（Astra 重現 E）。
- G36：具名測試：`has_linux` 只在 `linux/rust/Cargo.toml` 是一般檔案時為 `true`（缺檔與 symlink 為 `false`）。四個 Linux job 的 `if` 都要求 `has_linux`；`ci.yml` 的每個 `PUBLIC_JOBS` job 都存在，runner、`needs` 與 `if` 相同，`if` 要求公開 repo 的 job 正好是這些。反例：拿掉公開 repo 子句或 `has_linux` 子句、改成 `||`、換 runner、改 `needs`、拿掉 `needs_swift` 子句 → `workflow-job`；`site-checks` 改用 `macos-15`、`macos-26`、`ubuntu-24.04-arm` 或 `ubuntu-24.04`，`linux-arm64` 改用 `ubuntu-24.04`，`macos-15` job 改用 `macos-15-xlarge`、`ubuntu-22.04`、`macos-14`、`macos-26` → `workflow-runner`；未列的 job、改名的矩陣 job、`core` 的條件改成 `!= 'false'`、`site-checks` 多了 `if` 或 `needs`、`public-sync-dry-run` 少了私有 repo 條件 → `workflow-job`。`CI_JOBS` 與 `ci.yml` 的 job 完全相同。`linux` job（`linux/` 的 Rust、原生建置、Python 與 `install.sh` 測試）在公開與私有 repo 都執行：runner 是 `ubuntu-24.04`，沒有 `needs` 與 `if`，Python 3.12 用系統 `python3` 建 venv，不用 `actions/setup-python`。反例：加上公開 repo 條件或 `needs` → `workflow-job`；改用 `ubuntu-latest` → `workflow-runner`；加上 `actions/setup-python@v5`、checkout 少了 `persist-credentials: false` → `workflow-action`。`has-linux` 的步驟只接受兩種輸出。`linux` 或 `linux/rust` 是指向含 `Cargo.toml` 資料夾的 symlink、`Cargo.toml` 是資料夾 → `false`。
- G37：具名測試：`ci.yml` 的 artifact 步驟正好是 `ARTIFACTS` 的四個；路徑改成 `.` 或 `.build/release`、保存 30 天或未設、多一個輸入、改名、`core` 的上傳步驟拿掉公開 repo 條件或加 `|| true`、下載路徑改成 `/tmp`、未列 job 下載 → `workflow-upload`；`upload-artifact@v3` → `workflow-action`。上傳路徑改回整個資料夾或多列 `all.tar`、在打包與上傳之間插入把工作區封裝成 `all.tar` 的步驟（Astra 重現，`ci.yml:106` 前）、改 `pack` 的參數或拿掉它的公開 repo 條件、在 `.deb` 上傳前插入步驟 → `workflow-upload`。`linux-arm64` 的 job 或步驟設 `continue-on-error: true` → `workflow-job`。規則表自檢：保存 0 或 7 天、路徑 `.` 或含 `..`、上傳路徑是資料夾、沒有 `SHA256SUMS`、跨兩個資料夾、下載資料夾不是上傳資料夾、artifact 不在公開矩陣、公開 job 的 `if` 沒有公開 repo 子句 → 失敗。`pack` 拒絕權重、`.tpk`、`.TPK1`、`.mlmodelc/`、tokenizer、模型設定、`user.json`、`.p8`、symlink、不合法名稱與非空輸出資料夾；`verify` 對多出檔案、缺檔、雜湊不符、含 `..` 的名稱、重複行、空清單失敗，加 `--expect` 時清單多一個 `all.tar` 也失敗；`sums` 以固定名稱複製兩個 `.deb`，來源多一個檔、缺一個、一個 GLOB 對到兩個檔 → 失敗；`unpack` 拒絕 `..`、絕對路徑、symlink 與私有資產檔名且不寫入任何檔案。正向對照：打包、驗證、解開後檔案權限保留，owner 與時間固定為 0。`core` 只有一個只在公開 repo 執行的 `pack` 步驟，參數正好是 `taipo` 與 `Taipo_TaipoCore.bundle`。
- G38：具名測試：`vtool` 的 `minos 14.0`（或更低）且只連 `/usr/lib/`、`/System/Library/`、`@rpath/` 的 dylib → 通過；`minos 15.0` 或 `14.1`、非 MACOS 平台、沒有 LC_BUILD_VERSION、`/opt/homebrew` 或家目錄的 dylib、沒有 dylib、`/usr/lib/../../tmp/bad.dylib`、`@rpath/../x.dylib`、含 `/./` 或 `//` 的路徑 → 失敗；PATH 上的假 `vtool` 或 `otool` 印出合法內容但 exit 1 → 命令列失敗。公開 macOS Swift job 在 `swift test` 前執行 `scripts/ci-uv.sh`，不用 brew；腳本固定版本、SHA-256 與 release 網址。`macos-15-compat` 執行 verify、unpack、`macos-compat --min 14.0` 與 `--no-model`；`macos-15-build` 固定 Xcode 26.3 並跑 `swift test --no-parallel`；合成案例檔存在。
- G39：具名測試：`readelf -V` 的需求區最高 `GLIBC_2.34` → 通過，定義區的版本不計；需求 `GLIBC_2.38`、`GLIBC_2.36`、`GLIBCXX_3.4.32` 或沒有需求區 → 失敗。`ldd -r` 有 `not found` 或 `undefined symbol`、沒有輸出 → 失敗。需求區有 `File` 卻沒有 `Name`、`Name` 數不等於 `Cnt`、`GLIBC_PRIVATE`、`CXXABI_1.3.99`、`GLIBCXX_3.4.x` → 失敗；`CXXABI_1.3.13` 通過。命令列以 PATH 上的假工具執行：`readelf` 或 `ldd` exit 1、`ldd` 無輸出、`Machine` 是 AArch64、沒有 ELF 標頭、檔案不存在 → 失敗。`--package-file fcitx5-taipo:fcitx5-taipo.so`：`dpkg -L` 恰好列出一個一般檔案 → 三個成品都檢查並通過；沒有外掛、兩個外掛、是資料夾、是 symlink、`dpkg` exit 1、外掛架構錯誤 → 失敗。安裝步驟沒有 `$(` 也沒有萬用字元。`doctor --json` 正好是 `framework`、`engine`、`model`、`input_source`、`voice`，引擎正常、缺模型、未加入輸入來源 → 通過；引擎失敗、有模型、`ok` 與 `fix` 不一致、多欄位、`ok` 是字串、少一項、非 JSON → 失敗。安裝矩陣是三個固定 digest 的映像，`.deb` 在 `ubuntu:22.04` 容器建置且只列兩個檔。
- G40：具名測試：三種模式的環境只含該模式的變數（`TAIPO_K2T_NO_VNNI=0` 也會移除）；分支依 CPU 旗標與架構推得（VNNI、AVX2、純量，aarch64 為純量），無法覆蓋的分支列在 `uncovered=`。兩個 kernel 測試都 `ok` 才通過；被過濾、`ignored`、有失敗、沒有輸出、名稱只是相似 → 失敗。命令列以指定模式執行假的 cargo（`--` 之後的 `--locked` 原樣傳入），印出模式、測試數與 `uncovered=`；命令 exit 非 0 → 失敗。實測命中：`branch_hits:` 顯示預期分支有命中 → 通過；CPU 有 AVX2、FMA、AVX-VNNI，兩個測試都 ok，但三個分支都命中 0（Astra 反例）、vnni 命中 0、沒有 `branch_hits:`、格式錯誤、scalar 模式命中 avx2、no-vnni 模式命中 vnni → 失敗；命令列以 `--machine x86_64` 與合成 cpuinfo 重現零命中 → exit 1 並印出 `expected=vnni`。`ci.yml` 的三個模式與 `linux-arm64` 都用 `cargo test --locked -- --show-output`。`linux-simd` 跑三種模式；`linux-arm64` 確認 `aarch64`、建置 release、不打包。
- G41：[deploy] PR #91（`linux/`）合併並同步到公開 repo 後，公開 repo 的 `linux-simd`、`linux-deb-2204`、`linux-install-matrix`（三格）、`linux-arm64` 都執行並通過；合併前它們顯示為 skipped。`macos-15-compat` 與 `macos-15-build` 在第一次 Swift 變更的公開同步後通過。
- G42：具名測試：`ios-simulator` 從多個 runtime 選最新 iOS runtime 上的 iPhone（跳過 iPad、`isAvailable` 為 false 的機器與 watchOS），只有 iOS 18 時選 18，`iOS-17-0-1` 也接受；空清單、只有 iPad、只有不可用的 iPhone、`isAvailable` 是字串、只有 iOS 16、tvOS runtime、機型不是 iPhone、沒有機型、非 JSON、沒有 `devices`、頂層是 list → 失敗；命令列印出機型與 runtime，沒有 iPhone 或 `--min-ios 27.0` → exit 1。`ios-results`：120 個通過且只有 `IOS_MODEL_TESTS` skip → 通過；摘要與測試樹各有 1 個預期失敗 → 通過；全部 skip（0 通過）、0 個測試 → `no test passed`；1 個失敗、結果 `Failed`、列出 test failure（host app 崩潰）、計數相加不符、摘要通過數多於測試樹、摘要有 1 個預期失敗而測試樹沒有、測試樹有 1 個 `Expected Failure` 而摘要的 `expectedFailures` 是 0、非模型測試 skip、缺計數、計數是 bool 或負數、摘要或測試樹不是 JSON、測試樹形狀錯誤、未知結果 → 失敗；`xcodebuild` exit 1、65、-9 → 失敗；命令列印出計數與每個 skip 的測試。只有 `IOS_ON_DEMAND_TESTS` skip → 通過。`IOS_MODEL_TESTS` 的每個測試都存在，且第一行呼叫模型守衛；例外是 AB9，由該類別的 `setUp` 檢查模型。反向檢查：`iOS/UnitTests` 裡會丟出 `XCTSkip` 的測試（直接、經由輔助函式或 `setUp`）都必須列在清單；只有讀不到原始碼才跳過的 2 項（`IOS_SOURCE_SKIPS`）例外，它們在 `ios-sim` 跳過仍算失敗。函式的範圍以大括號配對判斷，字串裡的 `//` 與大括號不算。檢查程式看不懂的略過寫法一律失敗：大括號不成對、以 `self.`、`Self.` 或型別名稱呼叫會略過的輔助函式、會略過的 `setUpWithError`、Swift Testing 的 `.enabled` 與 `.disabled`、寫在 extension 或非固定縮排裡的 `XCTSkip`。本節寫的兩份清單數量必須與程式相同。Overlay 只 `include` `../../iOS/project.yml`；`VoiceApp` 的依賴與出貨相同，只把 `Vendor/SherpaOnnxC.xcframework` 換成 `SherpaOnnxC` target；`TaipoKey2TextCoreML` 與 `TaipoUITestApp` 的來源與出貨相同，只拿掉 `iOS/Vendor/` 下的項目；overlay 不引用 `Vendor/`。替身標頭宣告 `LiveVoice.swift` 用到的每個 `SherpaOnnx*` 符號，每個函式都有替身實作。`ios-sim` job 只有 checkout（不保存憑證）、印版本、`scripts/ci-xcodegen.sh`、`scripts/ci-ios-sim.sh`，沒有 env、步驟 `if`、brew、secret 或 `Vendor`；兩支腳本的 `XCODEGEN_VERSION` 相同，`ci-xcodegen.sh` 固定 SHA-256 與 release 網址。反例：`ios-sim` 改成 `taipo-private`、拿掉公開 repo 子句、改成 `||`、改成 `!= 'false'`、拿掉 `needs_swift`、`needs` 加 `core`、job 或步驟設 `continue-on-error: true`、改名 → `workflow-job`；改用 `macos-15`、`macos-26-xlarge`、`self-hosted`、`ubuntu-24.04` → `workflow-runner`；步驟 env 或 `run` 引用 `secrets.ASC_KEY`、`secrets.MATCH_PASSWORD`、`secrets.GITHUB_TOKEN`，或 `secrets: inherit` → `workflow-secret`；上傳 xcresult、冒用 `taipo-cli-macos-arm64`、以 `actions/cache` 快取 `iOS/Vendor` → `workflow-upload`；checkout 改成 `persist-credentials: true` → `workflow-action`。
- G43：[deploy] 第一次 Swift 變更的公開同步後，公開 repo 的 `ios-sim` 執行並通過：log 的 `ios-sim passedTests=` 大於 0、`failedTests=0`，skip 的只有 `IOS_MODEL_TESTS`，以及平常一律跳過的 `IOS_ON_DEMAND_TESTS`（`TAIPO_MEASURE` 量測與需要郵件帳號的寄送頁）。

### Budget
- G20：[measure] 本機 `--dry-run` 對私有 main 的總時間 ≤ 60 秒；CI 上整個 job ≤ 3 分鐘（ubuntu，目前推送頻率約每月 300 分鐘以內）。

### Observability
- G21：[deploy] Workflow job summary 顯示：私有 SHA、公開 main 同步前後 SHA（或 `already in sync`）、變更檔案數、每條 gate 規則的命中數。失敗時只顯示 `路徑:行號 規則名稱`（外洩的路徑用代稱，見第 5 條）。`workflow_dispatch` 的 dry run 也寫 summary（差異檔案清單與每條規則的命中數，不含內容）；具名測試 `G21:` 用 fixture 驗證 dry run 的 summary 內容。

## 量測（2026-10-28）

- G5（merge 前，在本分支 HEAD 上量；merge 後重跑一次）：`scripts/public-sync.sh --dry-run --public <公開 repo 本機 clone，main = 2debe2a>`。Example 表的 16 個源頭路徑全部與公開版逐位元相同（不在差異清單中）。差異只有 7 個，都是本 PR 新增或修改、且不在排除清單內的路徑：`M .github/workflows/ci.yml`（runner 運算式與 `public-sync-dry-run` job；預期差異）、`M Package.swift`（`TaipoDevTests` target）、`A Tests/TaipoDevTests/PublicSyncTests.swift`、`A docs/specs/019-public-sync/fail-first.txt`、`A docs/specs/019-public-sync/spec.md`、`A scripts/public-sync.sh`、`A scripts/public_leak_gate.py`。Gate 0 命中。
  - 加入路徑、編碼、symlink 檢查後重量（c5266b4 加上本 spec 的修改，`--source worktree`，公開 repo 為 GitHub 新 clone，main 仍是 2debe2a）：差異仍是上面同樣的 7 個路徑，gate 0 命中（含新規則 `symlink`），總時間 1.8 秒。
- G20（本機部分）：同一次 dry-run 總時間 2.3 秒（≤ 60 秒）。CI job 時間待 G6、G7。
- 正向對照：同一個 gate 掃 660654c 的 tree（拿掉語料檔）時，命中 6 個含原句的檔案、explainer 的 home path、`default.profraw`，與 Example 的實測一致。

## 決定（2026-10-28 使用者接受全部建議）

1. **轉換放在哪裡**：建議源頭對齊（Behavior 1），同步只剩排除清單。替代：保留私有原狀，同步時套 overlay 與字串替換。替代方案每次都要維護兩份內容，漏改就外洩，不建議。
2. **私有語料位置**：建議搬到 `private/asr-eval/sentences.tsv`，所有私有資料集中在 `private/`。替代：留在 `Data/asr-eval/sentences.tsv`，排除清單逐檔列。
3. **Spec 016 草稿的 4 句原句**：建議 merge 前把原句換成編造的句子（同 011、012 的做法），spec 公開。替代：把 `docs/specs/016-vocab-feedback/` 列入排除清單；代價是公開版有實作與測試卻沒有 spec。
4. **同步程式的形式**：建議 bash + Python 標準函式庫，測試放新的 Swift test target `Tests/TaipoDevTests/PublicSyncTests.swift`，用 `Process` 執行 script，讓 check-traceability 不用改。替代：做成 `taipo-dev` 子命令；但 ubuntu runner 要解析整個 Package（含 MLX），慢且可能失敗。
5. **認證**：建議 deploy key。它只能存取這一個 repo、不綁使用者帳號、不會過期。替代：fine-grained PAT（只給 `unknowntpo/taipo` contents:write）；會過期需輪替，且以使用者身分操作；push workflow 檔還需要額外 workflows 權限。
6. **Commit 落地方式**：建議直接 fast-forward push 到公開 main，一次同步一個 squash commit。理由：gate fail closed，同一份測試已在私有 CI 通過，每次開 PR 等人按 merge 只增加延遲。替代：在公開 repo 開 PR，等公開 CI 通過再 merge；可擋下只在 `macos-26` 失敗的情況，但每次同步都要人工介入。
7. **Commit message 內容**：建議列私有 first-parent 標題（刪 `#數字`）加 `Synced-From` trailer。替代：只寫 `Sync from private main` 與日期，不列標題、不帶私有 SHA；更保守，但公開歷史幾乎沒資訊，也無法稽核。
8. **外部貢獻的作者資訊**：squash commit 會遺失貢獻者作者資訊。建議對範圍內帶 `Ported-From` 的私有 commit，在同步 commit 加 `Co-authored-by: <原作者>`（只用於外部貢獻者）。替代：不加，只在公開 PR 留言說明。

## 修訂 2026-12-16（公開出口收緊）

依據 2026-12-16 公開同步邊界審查的前四條規則（Owner 決定先鎖公開出口，再做跨裝置 CI）。

1. **保護同步規則本身**：三個必備排除項（Behavior 3）、真同步守門與物件對帳（Behavior 15）、`Synced-From` 與 `Ported-From` 的完整 SHA 與祖先檢查（Behavior 8）、`public-sync.yml` 只在私有 main 執行且金鑰只給 Sync 步驟（Behavior 11）。
2. **限制 workflow 權限與輸出**：Behavior 14。`ci.yml` 的 runner 註解不再描述擁有者的硬體。
3. **私有資產類型與全倉禁語**：Behavior 5 規則 8–10。
   - 全倉禁語另用一份清單 `private/leak-phrases.txt`（Owner 決定與發版清單分開）。`private/release-forbidden-phrases.txt` 仍只給 `check-release-consistency.py` 檢查發版文案（現在要求私有 checkout 有這份清單）。
4. **縮小訊息可公開範圍**：改寫決定 7 與決定 8。
   - 決定 7 改為「只寫 `Sync from private main` 與 `Synced-From`」。原因：只改私有資料的 commit 標題，會在下一次同步時一起公開。公開歷史仍可用私有 SHA 稽核。
   - 決定 8 收緊為「只為 GitHub noreply email 的外部作者加 `Co-authored-by`」。其他 email 可能是未公開的私人信箱，只印人數。
5. **Gate-2 複審修正**（Astra 2026-12-16 複審 12cc3d5 的 1 項 P0、5 項 P1、2 項 P2）：
   - P0：公開 tree 直接由私有物件組成，gate 掃描原始 Git 物件並以自己算的雜湊核對要推的 tree 與 commit（Behavior 4、5、15；G28）。原做法經過 `checkout-index` 與 `git add`，工作樹轉碼讓掃描的位元組與待推 blob 不同。
   - P1：金鑰只給唯一且最後的 Sync 步驟、checkout 不保存憑證（Behavior 11、14）；運算式依引號切 token，`pages.yml` 與 `public-sync.yml` 用完整核准條件（Behavior 14）；同步點要求固定標題與 tree 相等（Behavior 8）；模型設定與模型目錄、副檔名先驗格式、移除未知副檔名的預設檔頭（Behavior 5 規則 9、10）；輸出一律用 HMAC 代稱、不轉送 Git 診斷（Behavior 5、16；G35）。
   - P2：`check-release-consistency.py` 註明兩份清單的範圍不同；`pages.yml` 的 Pages 與 OIDC 寫入權限移到 `deploy` job。
6. **公開跨裝置矩陣**（第 5 條，Phase 2）：Behavior 17。私有 repo 的 CI 不變；矩陣只在公開 repo 執行，Linux 部分等 `linux/` 進 main 才啟動（G36–G43；`ios-sim` 是 G42、G43）。
- 範圍：本版（G36–G40、G42）只驗證規則與合成反例；`ios-sim` 另在本機沒有 `iOS/Vendor/` 的 checkout 實跑。公開 Actions 的第一次實際執行（G41、G43）與實機證據（macOS 14 實機、IBus 單裝與移除、Fcitx5 實際載入、桌面環境、Fedora、Arch、正式發版）是獨立的驗收項，不能據本版擴大支援聲明。`linux-deb-2204` 與 `linux-arm64` 仍經 `sh.rustup.rs` 安裝浮動的 Rust 工具鏈，尚未固定版本與雜湊。
- 未做：把私有自架 runner job 拆到排除清單內的獨立 workflow（目前以完整運算式白名單管控）。日後新增的 workflow 或 job 要先加進 `PUBLIC_WORKFLOWS`。

## 簡化審查

1. **質疑需求**：能否只維護一個 public repo？不行：私有評測語料、PR 討論與草稿 spec 需要私有空間，且私有 repo 的自架 runner 不能用在公開 repo。能否手動同步？2026-10-28 手動一次就要改 17 個路徑，且漏一次就外洩，所以需要自動化加 gate。
2. **刪除**：不做 overlay、不做雙向自動同步、不保留私有歷史到公開（不跑 filter-repo）、不同步 tags 與 releases、不同步 main 以外的分支。17 個差異刪到只剩一條排除規則。
3. **簡化**：同步 = 複製 tree 減去排除清單；gate 是單一 Python 檔、只用標準函式庫；runner 是最便宜的 ubuntu；只做 fast-forward。
4. **縮短驗證週期**：G1–G4、G8–G19 用本機 fixture repo 測，不碰 GitHub；`--dry-run` 讓本機與 PR 上就能看到結果；只有 G6、G7、G21 需要真的 GitHub。
5. **自動化**：最後才加 `public-sync.yml`，並先以 `dry_run=true` 手動執行一次。

## Non-goals

- 把私有 repo 歷史搬到公開 repo，或改寫私有歷史。
- 公開 repo 到私有 repo 的自動同步（外部貢獻由人工 `git am` 移植）。
- Tags、GitHub Releases、Issues、Wiki 的同步。
- 掃描私有 repo 歷史中的舊外洩（公開 repo 從未包含私有歷史）。
- Git LFS 或大型檔案託管。
