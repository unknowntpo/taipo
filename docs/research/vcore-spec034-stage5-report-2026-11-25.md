# Spec 034 Stage 5 報告：Owner 決定 D1–D4 的實作（2026-11-25）

作者：Stage 5 實作 sub-agent。分支 `exp/voice-core-exp0`，起點 `3c1411d`。沒有 push。

## 結論

- D1、D2、D4 已實作，測試與 mutant 都通過。
- D3 已實作，但 **QW44 準確度判定不通過**：`common_voice_zh_tw` 的 ΔMER 95% CI 下界是 −4.16 pp，低於 −1.0 pp。主要來自 1 句的幻覺輸出。
- 主 session 的下一步：先讓 Owner 看 QW44，再決定是否在 Mac 上執行 8-bit 腳本。8-bit 目錄一放好，輸入法下一次啟動子程序就會用它。
- 只為選字啟動（D4）：選字期間的子程序峰值從 759 MB 降到 560 MB（8-bit），或從 928 MB 降到 559 MB（4-bit）。代價是之後的第一次語音多約 0.25 秒（中位數），偶爾約 4 秒。
- 這次也修正了 D2 的一個漏洞（`05a13e1`）：子程序失敗後，路由器在每個 Breeze 或 SenseVoice 請求之前卸載 Qwen，原本會清掉 120 秒的計時。

## 測量條件（所有數字共用）

- 機器：MacBookPro18,3（Apple M1 Pro，32 GB），macOS 26.3。
- 單位：MB = 10^6 B；ms 是牆鐘時間。
- 子程序：`TaipoQwenHelper`，Release，`xcodebuild` 建置。量測用 sha256 前綴 `7358c565`。它的原始碼等於 `0797cca` 是推論：建置後沒有改子程序與協定的原始碼，但沒有在 `0797cca` 重建比對。`1b2d6c7` 改了共用的 `QwenModelFiles`，重建後是 `462f230f`；這個改動只影響輸入法端的檔案檢查，量測沒有重跑。
- 記憶體工具：`proc_pid_rusage` 的 `ri_phys_footprint` 與 `ri_lifetime_max_phys_footprint`（`taipo-bench`）。
- 機器同時有其他工作；每輪的 load average 記在原始紀錄，範圍寫在各表。
- 原始紀錄在 sub-agent 的 scratchpad，不進 repo（含公開語料的辨識文字）。

## 實作

| 決定 | 做法 | 驗收 ID |
| --- | --- | --- |
| D1 | `SharedHelperDecider` 沒有語音設定的輸入。選字設定的規則移到 `Sources/TaipoIME/DecisionSourceSwitch.swift`，輸入法的 `main.swift` 只剩接線。 | QW38 |
| D2 | `SenseVoiceRecognizer` 在每次子程序失敗（啟動、`transcribe`、`score`、暖機）記下時間。選字在最後一次失敗滿 120 秒後才可以重新啟動。 | QW39 |
| D3 | `scripts/qwen/make-audio8-model.py` 在本機產生 `models/Qwen3-ASR-0.6B-4bit-audio8/`。輸入法每次啟動子程序時檢查檔案，合格才用。子程序用自己的載入程式（`QwenWeights.swift`），因為 `mlx-audio-swift` 0.2.1 的載入程式不量化 `audio_tower`。 | QW40、QW44、QW45 |
| D4 | 協定版本 2 的 `load` 多 1 個位元組（1 = 載入 audio encoder）。選字的啟動送 0；第一個語音請求才載入 encoder。`memoryLimit` = 已載入權重的張量位元組 ＋ 92,000,000 B。 | QW41、QW42、QW43 |

`memoryLimit` 的值（計算值，不是量測值；張量位元組由 safetensors 標頭算出）：

| 狀態 | 張量位元組 | `memoryLimit` |
| --- | --- | --- |
| 4-bit，全部載入 | 708,124,672 B | 800.1 MB（等於 Stage 0–4 的設定 G） |
| 8-bit encoder，全部載入 | 537,490,432 B | 629.5 MB |
| 只為選字（兩種目錄相同） | 335,372,288 B | 427.4 MB |

## 這次加的修正：8-bit 目錄要有 `tokenizer.json`

- 現象（實測）：8-bit 目錄沒有 `tokenizer.json` 時，子程序改用函式庫的載入程式。那個程式不量化 `audio_tower`，所以回「載入失敗」。它同時寫出 `tokenizer.json`，所以下一次啟動才成功。
- 影響：那次失敗會讓選字等 120 秒（D2）。
- 修正（`1b2d6c7`）：
  - 檔案檢查要求 `tokenizer.json`。
  - 來源沒有好的 `tokenizer.json` 時，腳本拒絕執行。

## D2 的漏洞與修正（`05a13e1`）

- 現象（fail-first 測試 `qw39RouterReapKeepsClock` 實測）：語音請求讓子程序失敗後 1 秒，路由器的 `refresh()` 卸載 Qwen，之後的選字立即重新啟動子程序。應該等 120 秒。
- 原因：`unloadLocked` 不論有沒有子程序都清除失敗時間。路由器在每個 Breeze 定稿、每個 SenseVoice 定稿與預覽之前，都對 Qwen 呼叫 `unloadAndWait()`。D1 讓選字在這種設定下也使用 Qwen，所以這條路徑變得常見。
- 修正：
  - 只有執行中的子程序正常結束時，才清除失敗時間。
  - 選字是否可以啟動只看失敗時間，不看預覽的限制旗標。
  - 預覽的限制照舊由卸載解除（Spec 033 Behavior 6）。
- 修正後，對應的 3 個 mutant 都被殺掉。

## 測試與 gate

gate 的結果見最後的「最終 gate」。

新測試：

- `Tests/TaipoVoiceTests/QwenStage5Tests.swift`：QW40 檔案檢查、QW41 協定位元組、QW42 權重大小與 `memoryLimit`、QW45 腳本靜態檢查，以及 QW42 的真子程序測試。
- `Tests/TaipoVoiceTests/SharedDecisionTests.swift`：QW38（路由器旁的選字、`DecisionSourceSwitch` 的 S2/S4、靜態測試）、QW39（含經過路由器的 `qw39RouterReapKeepsClock`）、QW40（每次啟動重新選目錄）、QW41（假子程序紀錄 `audio=0/1`）、QW35（`queuedWork` 競態的 `qw35ReadyRightAfterRequest`，300 輪）、R2、B2。

## Mutant

25 個，全部殺掉。

| 類別 | 數量 | 殺掉的測試 |
| --- | --- | --- |
| 回到舊行為（D1 引擎檢查兩種、D2 語音失敗不計時兩種、D3 永遠 4-bit、D4 選字也載入 encoder、固定 800 MB） | 7 | QW38–QW42 |
| D2、D3、D4 的其他（被拒的啟動重新計時、不檢查大小、不檢查 variant、只在初始化時選目錄、不送位元組、接受 2、不去 `thinker.`、不設標頭上限、不檢查 `tokenizer.json`） | 9 | QW34、QW39–QW42 |
| Stage 4 存活的 R2、B2、S2、S4，加上 S4 的第二種與「開關關閉也改變」 | 6 | QW33、QW35、QW38 |
| `05a13e1` 之後加跑：還原競態修正、無子程序的卸載清除計時、以預覽旗標判斷選字啟動 | 3 | QW35、QW39 |

補測試才殺掉的 3 個：

- `SharedHelperDecider` 讀全域語音設定的引擎檢查。本機輸入法的設定本來就選 Qwen，所以行為測試殺不掉。由靜態測試殺掉：該檔沒有任何語音設定的讀取。
- 拿掉 16 MiB 標頭上限。原本的測試檔比宣告的長度短，所以上限沒有作用。改用真的超過上限 1 B 的標頭。
- 拿掉 `tokenizer.json` 檢查。由 QW40 的新案例殺掉。

## QW43：記憶體與延遲（實測）

`taipo-bench decision-shared`，300 列選字語料，之後 1 次語音（公開語料 `ascmix_0011`，4.86 秒）。4 種設定交替 5 輪，09:06–09:13 UTC，load1 5.8–22.5。

| 模型目錄、啟動方式 | `ready` 時 | 選字期間峰值 | 選字 p95 | 第一次語音 | 語音後峰值 |
| --- | --- | --- | --- | --- | --- |
| 8-bit、只為選字 | 523.0 MB | 560.2 MB | 113.8 ms | 819 ms（693–4,087） | 767.2 MB |
| 8-bit、語音 | 627.2 MB | 759.2 MB | 113.6 ms | 564 ms（490–615） | 767.0 MB |
| 4-bit、只為選字 | 523.5 MB | 559.0 MB | 113.3 ms | 748 ms（701–972） | 927.2 MB |
| 4-bit、語音 | 794.9 MB | 927.6 MB | 114.0 ms | 509 ms（429–641） | 934.6 MB |

數字是中位數，括號內是範圍。選字準確度 5 輪都是 87.67%。

- 約 4 秒的第一次語音出現 2 次：
  - 4,087 ms：QW43 第 1 輪，重建子程序後的第一個程序。
  - 4,677 ms：檢查「沒有 `tokenizer.json`」時的第二次啟動，當時 QW44 的辨識同時在跑。
  - 原因未查明（推論：冷的檔案或 shader 快取，或 GPU 被占用）。
- 這種狀態下不顯示載入提示（QW32：子程序已經 `ready`）。所以冷的情況是沒有提示的等待。
- 與 spike 子程序（`67abf42b`）交替 3 輪（09:19–09:21 UTC，load1 11.4–20.7）：第一次語音中位數 568 ms 對 599 ms。所以正式子程序沒有退步；spike 的 572 ms 是單次結果。
- 與原型比較：原型的第一次語音是 667 ms。本實作的中位數 599–819 ms，**沒有比原型快**。改善的是語音後峰值：767 MB，原型是 1,130 MB。
- 期限：定稿與預覽的請求都用 T = 10 秒（預覽不帶較短的期限，`rawTranscribe` 的 `deadlineNs` 是 nil）。量到的最大值 4.7 秒，在期限內。
- QW20 的 1,300 MB 門檻：所有設定的峰值都低於它。

## QW44：準確度（實測）

`taipo-asr transcribe --engine qwen3-asr-0.6b-mlx4`，Tier 1 三個資料集，09:13–09:19 UTC，load1 5.4–22.2。

- 比較：paired bootstrap 10,000 次、seed 2026。
- delta 定義：4-bit MER − 8-bit MER，負值表示 8-bit 較差。

| 資料集 | ΔMER | 95% CI | 下界 > −1.0 pp | 改善／相同／退步（句） |
| --- | --- | --- | --- | --- |
| `ascend_mixed`（350） | −0.12 pp | [−0.52, 0.19] | 是 | 6／338／6 |
| `ascend_test`（350） | +0.03 pp | [−0.30, 0.38] | 是 | 4／342／4 |
| `common_voice_zh_tw`（300） | −1.29 pp | [−4.16, 0.35] | **否** | 4／293／3 |

- 判定：依預先寫好的規則，**QW44 不通過**。−1.0 pp 是 spec 提出的建議值（與 Stage 0 的 parity 門檻相同），不是 Owner 定的門檻。
- 原因（推論）：主要是 1 句。依據是我寫的逐句字元編輯距離腳本（原始字元、沒有正規化，只輸出數字與 ID），不是計分工具的 MER：`cv_0051` 的參考是 4 字；8-bit 輸出 40 字，4-bit 輸出 5 字；8-bit 多了 35 個編輯。整個資料集 8-bit 淨多 30 個編輯。
- 可重現：8-bit 在 `common_voice_zh_tw` 重跑 1 次，300 句逐句相同。
- 對照通過：4-bit 目錄經新載入程式的文字，與 Stage 2 的結果逐句相同（350、350、300 句）。所以新載入程式沒有改變 4-bit 的行為。

## QW45：腳本可重現（實測）

- 同一來源跑 3 次。`model.safetensors` 每次都是 537,628,454 B，sha256 `688d5557b0f77ce952690aad45fe7ee4778f310c5e24b87c10a799ba1029952e`。
- 1,227 個張量與記憶體研究的 E8 逐一相同。
- 894 個未量化的張量與來源相同；111 層量化。
- 每次約 4 秒。

## D1 的實際代價（從程式碼讀出，未在真機量）

- 路由器在每個 Breeze 定稿、每個 SenseVoice 定稿與預覽之前，都會卸載 Qwen（`VoiceRecognizerRouter` 的 `transcribeLocked`、`prepareLocked`）。
- 所以語音引擎不是 Qwen 時，每次說話後的第一個選字都看到子程序不存在。那個選字用原本順序，並在背景重新啟動子程序（約 0.47 秒，含暖機）。
- 說話之間，選字用的子程序與另一個語音模型同時存在。Breeze 常駐在輸入法程序內；SenseVoice 子程序閒置 120 秒後結束。
- 語音引擎是 Qwen 時不受影響。

## 規則偏離

- `find /` 跑了 120 秒才停止。它走過 `asr-eval-public` 的上層目錄。
- 誤執行 1 次裸的 `python3 -c 1`（沒有用 `uv`）。
- 1 次 `cat > /tmp/null` 在允許的目錄外建立檔案；已移到垃圾桶（`~/.Trash/null-stage5-slip`）。
- `ls` 列出了 `asr-eval-public/ascend_mixed`，是子目錄，不是 `asr-eval-public` 本身。之後改用 Stage 2 在 scratchpad 的複本。
- `ca0271b`（競態修正）提交時沒有測試，也沒有 mutant；證據只有修正前 3 次中 2 次紅、修正後 4 次綠。之後 `05a13e1` 補了測試 `qw35ReadyRightAfterRequest` 與 mutant。
- 流程：程式碼先以 spike 寫好，測試在之後才寫。只有 QW42 的真子程序測試有真正的紅燈（舊子程序 `ceb9936b`）。其他測試的失敗證據是「回到舊行為」的 mutant。S2 與 QW40 測試的第一次失敗是測試本身的錯（物件位址重用、URL 比較），不是 fail-first 證據。
- 量測重疊：
  - 檢查「沒有 `tokenizer.json`」的 bench、腳本重跑與子程序重建，都和 QW44 的辨識同時跑。
  - QW44 只比文字，所以結果不受影響；這些時段的延遲數字不採用。
- 以上都沒有讀取 `user.json` 或任何 `private/` 語料，也沒有把語音或辨識文字寫進 repo 或紀錄。

## 主 session 要做的事

1. 把 QW44 的結果交給 Owner。由 Owner 決定：是否仍在 Mac 上用 8-bit 目錄。
2. Owner 同意後，執行腳本：

   ```
   uv run --script scripts/qwen/make-audio8-model.py \
     "$HOME/Library/Application Support/Taipo/models/mlx-community-Qwen3-ASR-0.6B-4bit" \
     "$HOME/Library/Application Support/Taipo/models/Qwen3-ASR-0.6B-4bit-audio8"
   ```

   確認輸出的 `model_sha256` 是 `688d5557…952e`。
3. 執行 `scripts/install-ime.sh`。新的子程序與輸入法要一起安裝，因為 `load` 的協定多了 1 個位元組。
4. 在真機重量 QW20、QW31、QW43，以及選字啟動後的第一次語音。包括安裝後的第一次（冷的情況）。
5. 記錄 D1 的代價：用 Breeze 或 SenseVoice 時，每次說話後的第一個選字不用 Qwen。
6. 退回 8-bit：沒有設定可以關掉它。把 `models/Qwen3-ASR-0.6B-4bit-audio8/` 移到垃圾桶；下一次啟動子程序就回到 4-bit。

## 最終 gate

在程式碼的最後一個 commit `05a13e1` 跑（加上本報告與 spec 的未提交修改），09:36–09:39 UTC，load1 10.9–31.7：

- `xcodebuild`（`Packages/TaipoQwenHelper`，Release，arm64）：成功，子程序 `462f230f`。
- `swift test`：連續 3 次全過。每次 415 個通過，0 失敗，1 個略過（A11，原本就略過）。
- `swift run taipo-dev check-traceability`：`traceability ok: 223 IDs`。
- `swift run taipo-dev render-test-plan --check`：exit 0。

較早在 `ca0271b` 的 gate（09:22–09:28 UTC）：修正競態前 3 次中 2 次各有 1 個 QW34 測試失敗；修正後 4 次全過（413 個）。

### Gate 中發現的既有問題（Stage 4）

- 現象：`qw34FailureNoRelaunchUntilFinal` 偶爾失敗。定稿剛回傳之後的選字得到原本順序，因為子程序看起來還是「忙」。
- 原因：`SenseVoiceRecognizer.onQueue` 與 `scoreIfReady` 先讓呼叫者繼續，之後才把 `queuedWork` 減 1。這段程式碼是 Stage 4（`fea5f67`）寫的。
- 修正（`ca0271b`）：先把 `queuedWork` 減 1，再讓呼叫者繼續。
- 另一次失敗是 `qw34AbsentStartingReady` 的「3 秒內 1 次背景啟動」。只出現 1 次，原因未查明。可能是平行測試很多時，假子程序的啟動太慢（推論）。
