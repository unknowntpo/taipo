# 獨立審查：Taipo Windows 移植研究（commit 4d5b05b）

日期：2026-11-25
審查對象：`vcore-windows-port-study-2026-11-25.md`
方法：唯讀。用 `gh api`、Hugging Face API、Microsoft Learn 查原始來源。沒有建置、沒有下載模型、沒有在 Windows 實機量測。

名詞：TSF（Text Services Framework，Windows 輸入法框架）。IME（輸入法）。AppContainer（Windows 應用程式沙箱）。IL（integrity level，程序的權限等級）。GGUF（llama.cpp 生態的模型檔格式）。mmproj（llama.cpp 多模態模型的編碼器檔）。MER（中英混合錯誤率）。EP（ONNX Runtime 的 Execution Provider，硬體加速後端）。NPU（神經網路處理器）。

---

## 1. 結論

**採用，但要先改五處（adopt with changes）；五處列在 §6。**

- 三層程序拓撲（薄 TSF DLL → 常駐 server → 按需語音子程序）是對的。Weasel、Mozc、PIME、小麥注音 Windows 版都用「DLL＋背景程序」。
- 「先做 Stage 0 探針、不通過就停」是對的。
- 「引擎首選 llama.cpp 4-bit」的依據有錯：研究引用的現成 4-bit 檔不是 llama.cpp 的檔案。引擎排名應改為 Stage 0A 的兩者對測。
- 「候選窗放在 server」與研究引用的 Weasel 不符。這一點要列為 Stage 0C 的待測項，不是已定案。
- 具名管道的安全設計少一個方向（DLL 驗證 server），且「同一使用者 SID」規則會擋掉常見的提權情境。

---

## 2. 事實查證

標記：VERIFIED（原始來源證實）／PARTLY（部分成立）／FALSE（與原始來源不符）／UNVERIFIABLE（本次查不到原始來源）。

### 2.1 llama.cpp 與 GGUF

| # | 研究的宣稱 | 判定 | 證據 |
| --- | --- | --- | --- |
| 1 | llama.cpp `mtmd` 支援 Qwen3-ASR 音訊（編碼器＋解碼器） | VERIFIED | `tools/mtmd/models/qwen3a.cpp` 存在；`docs/multimodal.md` 的 Audio models 列出 `ggml-org/Qwen3-ASR-0.6B-GGUF`。https://github.com/ggml-org/llama.cpp/blob/master/docs/multimodal.md |
| 2 | `ggml-org/Qwen3-ASR-0.6B-GGUF` 存在，Apache-2.0 | VERIFIED | https://huggingface.co/ggml-org/Qwen3-ASR-0.6B-GGUF （2026-11-21 更新） |
| 3 | 該 repo 有 `Q4_K_M`，合計約 590 MB | **FALSE** | 該 repo 只有 BF16 與 Q8_0。Q8_0 是 804.7 MB＋mmproj 214.4 MB＝1,019 MB。沒有任何 4-bit 檔。 |
| 4 | `handy-computer/Qwen3-ASR-0.6B-gguf` 是 llama.cpp 可用的 GGUF | **FALSE** | Model card 寫 `library_name: transcribe.cpp`。它是單檔、沒有 mmproj，給另一個引擎 `handy-computer/transcribe.cpp` 用。590 MB 的 `Q4_K_M` 是這個引擎的檔案。https://huggingface.co/handy-computer/Qwen3-ASR-0.6B-gguf |
| 5 | `HaujetZhao/Qwen3-ASR-GGUF`（Hugging Face） | UNVERIFIABLE | Hugging Face API 回 401。GitHub 上有同名 repo（251 星，無授權檔，最後更新 2026-04-29），做法是只把 LLM 部分轉成 GGUF。https://github.com/HaujetZhao/Qwen3-ASR-GGUF |
| 6 | issue `#32689`：零填充多出 token，與 Transformers 不一致 | VERIFIED，但已過時 | Issue 屬實（2026-11-20 開）。PR #32697「mtmd: fix qwen3a audio tail」已於 2026-11-22 合併修正。研究把它寫成未解風險。https://github.com/ggml-org/llama.cpp/issues/32689 、https://github.com/ggml-org/llama.cpp/pull/32697 |
| 7 | issue `#22357`：`<asr_text>` 格式輸出異常 | **FALSE（編號錯）** | #22357 是轉錄內容重複的錯誤，2026-04 已修。格式問題是 #26749 與 #32547，由 PR #32571（2026-11-20 合併）處理，且「既有 GGUF 需要重新轉檔」。https://github.com/ggml-org/llama.cpp/pull/32571 |
| 8 | 同一個 `llama_model` 可用 `llama_decode` 做純文字評分 | UNVERIFIABLE（合理推論） | API 設計上可行，但沒有人公開量過 Qwen3-ASR 解碼器的評分結果。Mac 的 87.7% 是 MLX 4-bit 權重的數字。 |
| 9 | Vulkan 後端涵蓋 Intel／AMD 內顯 | PARTLY | 後端存在，建置文件有 Windows 步驟。但目前有多個未結的內顯 issue：#31402（Radeon 780M `DeviceLostError`）、#29054（Intel UHD 630 當機）、#31115（Core Ultra 5 125H）、#31538（內顯的 host buffer 佔用裝置記憶體）。本次只讀了這些 issue 的標題。「單一後端覆蓋全品牌」不等於穩定。https://github.com/ggml-org/llama.cpp/issues/31402 |
| 10 | 內顯 0.6B 模型 40–90+ tokens/s | UNVERIFIABLE | 研究沒給來源。唯一找到的近似資料是 transcribe.cpp 的數字（見 §4.2），而且是 Linux 驅動。 |
| 11 | llama.cpp 授權 MIT | VERIFIED | GitHub API 回報 `MIT`。https://github.com/ggml-org/llama.cpp |

### 2.2 其他執行環境

| # | 研究的宣稱 | 判定 | 證據 |
| --- | --- | --- | --- |
| 12 | sherpa-onnx 原生支援 Qwen3-ASR（`OfflineQwen3ASRModelConfig`），有 Rust 範例 | VERIFIED | `sherpa-onnx/csrc/offline-qwen3-asr-model-config.h`、`rust-api-examples/examples/qwen3_asr.rs`。https://github.com/k2-fsa/sherpa-onnx |
| 13 | sherpa-onnx 自 v2.0.3 起支援 | **FALSE** | CHANGELOG：1.12.34 就加入（#3399）。v2.0.3 只是 2026-11-22 的最新版。 |
| 14 | sherpa-onnx 官方只有 INT8 套件 | VERIFIED | `asr-models` 發行頁只有 `sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2`（壓縮後 878 MB）。 |
| 15 | OpenVINO 支援 Qwen3-ASR | PARTLY | OpenVINO GenAI 有 `automatic_speech_recognition/models/qwen3-asr` pipeline；Optimum Intel 有匯出（PR #1985，2026-10-15 合併）。https://github.com/huggingface/optimum-intel/pull/1985 ；https://github.com/openvinotoolkit/openvino.genai |
| 16 | OpenVINO 支援 Intel NPU 跑 Qwen3-ASR | **FALSE（目前）** | 兩個啟用 PR 都還沒合併：https://github.com/openvinotoolkit/openvino/pull/39312 「[NPU] Enable Qwen3-ASR inference」、https://github.com/openvinotoolkit/openvino.genai/pull/4760 。ASR pipeline 的 C API（openvino.genai #4637）也還沒合併。 |
| 17 | DirectML 進入維護模式 | VERIFIED | README 首行：「DirectML is in maintenance mode」，建議 Windows 11 24H2 以上改用 Windows ML。https://github.com/microsoft/DirectML |
| 18 | Windows ML 按需下載 QNN、OpenVINO、NvTensorRtRtx EP，需 Windows 11 24H2（build 26100）以上 | VERIFIED | https://learn.microsoft.com/en-us/windows/ai/new-windows-ml/supported-execution-providers |
| 19 | Windows ML 有「AMD GPU EP」 | PARTLY | 同一頁列出 VitisAI（AMD）與 MIGraphX。MIGraphX 出現兩次，其中一次標為 Deprecated。研究沒說它指的是哪一個。 |
| 20 | 「WinML 2.x」這個版本名稱 | UNVERIFIABLE | Microsoft 文件用「Windows ML」，本次沒找到「2.x」的官方寫法。 |
| 21 | DirectML 不應押注 | 需補充 | 同一頁寫明：CPU 與 DirectML 是內建 EP，支援所有 Windows 版本。所以在 24H2 以前的 Windows 上，Windows ML 的 GPU 加速只有 DirectML。直接用 ONNX Runtime 時可另選 CUDA 等 EP。 |
| 22 | `andrewleech/qwen3-asr-onnx`、`baicai-1145/Qwen3-ASR-onnx` 存在 | VERIFIED | 兩者都存在（41 星、19 星），最後更新都在 2026-03。後者沒有授權檔。 |
| 23 | `airvzxf/qwen3-asr-rs`（Candle） | **FALSE（找不到）** | GitHub 回 404。 |

### 2.3 授權、Swift

| # | 研究的宣稱 | 判定 | 證據 |
| --- | --- | --- | --- |
| 24 | Qwen3-ASR-0.6B 權重 Apache-2.0 | VERIFIED | https://huggingface.co/Qwen/Qwen3-ASR-0.6B |
| 25 | SenseVoice 商用授權未定案 | VERIFIED | Hugging Face 標 `license: other`。FunASR `MODEL_LICENSE` 1.1 版沒有禁止商用，但有三個風險條款：「僅供參考與學習」、協議可單方修訂且自動生效、貶損行為即終止授權。https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE |
| 26 | Swift on Windows 無 ABI 穩定 | UNVERIFIABLE（本次） | 本次沒抓到原文。我的理解是 ABI 穩定只在 Apple 平台，這一點應該沒有爭議。 |
| 27 | Swift runtime＋ICU 約 45–50 MB | UNVERIFIABLE | 找不到原始來源。研究標【社群回報】但沒給連結。 |
| 28 | 「2026 年論壇回報靜態連結 Foundation 與 ICU 衝突」 | PARTLY | 貼文屬實，但日期是 2025-07-25。它描述當時的暫時限制。https://forums.swift.org/t/upcoming-changes-to-windows-swift-sdks/81313 |

### 2.4 輸入法先例

| # | 研究的宣稱 | 判定 | 證據 |
| --- | --- | --- | --- |
| 29 | Weasel 是薄 `WeaselTSF.dll`＋`WeaselServer.exe` | VERIFIED | https://github.com/rime/weasel |
| 30 | 三層拓撲「結合 Weasel 模式」，候選窗在 server | **FALSE（對 Weasel 而言）** | Weasel 的候選窗在 TSF DLL 內：`WeaselTSF/CandidateList.cpp` 持有 `weasel::UI`，並呼叫 `ITfUIElementMgr::BeginUIElement`。 |
| 31 | 管道 DACL 用 `ALL APPLICATION PACKAGES`＋Low IL 標籤 | VERIFIED | Weasel `WeaselIPCServer/SecurityAttribute.cpp` 正是這樣做（SDDL `AC`、`SDDL_ML_LOW`）。 |
| 32 | `windows-chewing-tsf` 是 Rust 實作 | VERIFIED | Rust 佔 284 KB 原始碼。README 只列 `chewing_tip`、`tsfreg`、設定程式三個元件，沒有列 server。授權 GPL-3.0，開發已遷到 Codeberg。https://github.com/chewing/windows-chewing-tsf |
| 33 | chewing「權衡過行程內／行程外 UI」 | UNVERIFIABLE | 沒找到出處。 |
| 34 | Windows 11 記事本、Edge、Chrome 是 AppContainer 宿主 | UNVERIFIABLE，很可能錯 | 沒有原始來源。我的理解（未查證）：TSF 載入擁有視窗的程序。瀏覽器是主程序（中 IL）載入 IME，不是沙箱內的算繪程序。新版記事本是完整信任的封裝應用。Stage 0C 要用 Process Explorer 逐一記錄。 |
| 35 | IMM32 已被淘汰；IME 受 AppContainer 限制 | VERIFIED | 「the system blocks IMEs that are implemented by using IMM32」「it's subject to the same app container restrictions as the app」。https://learn.microsoft.com/en-us/windows/apps/design/input/input-method-editor-requirements |

### 2.5 研究的【實測】

- 程式碼行數：以 commit 4d5b05b 重算，`TaipoIME` 1,766、`TaipoVoice` 2,081、`TaipoVoiceHelperProtocol` 625、`TaipoIMEApp` 866、`TaipoSettingsApp` 522，全部相符。
- 沒有逐項重算 Mac 基準表；抽查 Spec 034 的 4-bit 權重大小（708 MB）與強制中文設定，相符。

---

## 3. 架構審查（三層拓撲）

### 3.1 成立的部分

- **薄 DLL＋server**：四個先例。Weasel（DLL＋`WeaselServer.exe`）、Mozc（DLL＋`mozc_server.exe`＋`mozc_renderer.exe`）、PIME（x86／x64／ARM64 三份 DLL＋32 位元 launcher）、小麥注音 Windows 版（`src/Client` DLL＋`src/Server`）。https://github.com/openvanilla/win-mcbopomofo
- **每鍵同步 IPC**：Weasel 的 `WeaselTSF/KeyEventSink.cpp` 用 `m_client.ProcessKeyEvent(ke)` 的回傳值決定是否吃掉按鍵。小麥注音的 README 寫 DLL 把按鍵送到 server。16 ms 的 p95 門檻合理。
- **Microsoft SampleIME 不是這個拓撲的先例**：它把字典引擎與候選窗（`CompositionProcessorEngine.cpp`、`CandidateWindow.cpp`）都放在 DLL 內，沒有 server。它適合當 TSF 介面的範本。https://github.com/microsoft/Windows-classic-samples/tree/main/Samples/IME/cpp/SampleIME
- **32 位元宿主**：需要 x86 DLL，研究已列。管道協定不能含指標或與位元數相關的欄位（推論）。PIME 用 32 位元 launcher 同時服務三種 DLL。
- **當機隔離**：server 當機不會拖垮宿主，這是此拓撲的主要好處。但 DLL 自己的錯誤仍會讓宿主當機，所以 DLL 要盡量小。這支持研究的「極薄 DLL」。
- **Job Object 綁子程序**：標準做法。
- **AppContainer DACL**：Weasel 已驗證此做法可行。

### 3.2 要改的部分

**(a) 候選窗與語音浮動條放哪個程序，還沒有答案。**

- 三個先例三種做法：Weasel 在 DLL 內畫；Mozc 用獨立的 renderer 程序；小麥注音先走 TSF UIElement，需要自訂視窗時才交給 server 畫。
- Microsoft 文件寫：IME UI 與它所在的 app 在同一個 z-order band。server 擁有的一般視窗不在 app 的 band 裡。
- 風險（推論）：server 的視窗在 Start 搜尋、UWP 全螢幕、鎖定畫面上方可能顯示不出來。
- UIPI（使用者介面權限隔離）是另一件事。它擋的是低 IL 程序送給高 IL 視窗的訊息。推論：中 IL 的 server 視窗可以顯示在提權 app 上方，但 server 不能對該 app 的視窗送訊息或取座標；座標要由 DLL 經管道回報。研究的 0C 已含提權記事本，方向正確。
- 建議：Stage 0C 加測這些宿主。備案是 DLL 內畫候選窗（Weasel 做法），或走 `ITfUIElementMgr` 讓宿主自己畫。語音浮動條同樣是 server 的視窗，有同樣的風險，要一起測。

**(b) 管道只驗證了一個方向。**

- 研究寫 server 驗證 client 的 SID。但 DLL 也必須驗證 server。
- 攻擊：惡意程式搶先建立同名管道。之後每個 app 的按鍵都送到假 server。提權的 app 也會中。
- Mozc 的做法（`src/ipc/win32_ipc.cc`）：server 用 `FILE_FLAG_FIRST_PIPE_INSTANCE` 建管道；client 用 `SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION | SECURITY_EFFECTIVE_ONLY` 開管道，使 server 不能冒用 client 的身分；再用 `GetNamedPipeServerProcessId` 取得 server 的程序，交給 `IsValidServer` 檢查。https://github.com/google/mozc/blob/master/src/ipc/win32_ipc.cc
- 建議：把這三項列為必要設計。

**(c)「同一使用者 SID」規則會擋掉正常情境。**

- 標準帳號用另一個管理員帳號提權時，提權後的 app 屬於管理員帳號。SID 不同，連線會被拒，該 app 內不能輸入中文。
- UAC 安全桌面的程序是 SYSTEM。Microsoft 文件提到 IME 圖示會出現在 UAC 畫面，表示 IME 會被載入那裡。
- 建議：明訂這兩種情境的行為。最簡單是 DLL 連不上就退回直接送英數（fail-open），不擋按鍵。管道名稱要含 session ID。

**(d) server 卡住沒有測。**

- 研究只測 server 崩潰。server 卡住時，每個 app 的按鍵都會卡在同步 IPC。
- Mozc 的每次讀寫都有逾時。
- 建議：DLL 的每次往返設逾時（例如 50 ms），逾時就放行按鍵並標記 server 不可用。

**(e) ARM64 的 DLL 組合。**

- 研究寫「ARM64X（或 ARM64＋x64＋x86）」。PIME 實際出貨三份分開的 DLL。兩種做法的 COM 註冊方式不同。
- 這只在 Owner 決定 v1 支援 ARM64 時才需要查清楚。

**(f) 授權。**

- Weasel 與 `windows-chewing-tsf` 是 GPL-3.0。Taipo 若是付費閉源產品，只能參考設計，不能複製程式碼。研究建議「對齊 `windows-chewing-tsf`」時沒提這點。
- Mozc 與小麥注音的授權本次沒有逐檔確認。

---

## 4. Swift、Rust、引擎

### 4.1 拒絕 Swift on Windows 是否成立

- **對 TSF DLL：成立。** 注入每個 app 的 DLL 不該帶大型 runtime。這個結論不需要「45–50 MB」這個數字也成立。
- **對 server 與子程序：論證不足。** 這兩個是獨立程序，runtime 只載入一次。研究用同一個理由一併否決，沒有分開討論。
- 保留 Swift 的實際代價（推論）：Windows 上沒有 `AVFoundation`、`CoreAudio`、MLX；Foundation 靜態連結在 2025-07 仍有限制；DLL 與 server 之間仍需要另一種語言。可重用的只有約 2,300 行純邏輯。
- 所以結論可以不變，但理由應改為「Rust 核心已是跨四平台的方向，Windows 不值得為 2,300 行多維護一套 Swift 工具鏈」。

### 4.2 「Rust 核心已由 Owner 定案」是否屬實

支持「已選定」的證據：

- `vcore-no-llm-on-device-plan-2026-11-24.md` 第 191 行：「Owner 已選定（2026-11-24）：共用核心用 Rust」。
- `docs/specs/034-qwen3-asr-voice-engine/spec.md` 第 102 行（Evidence 17，標「推論＋Owner 決定」）：「Owner 於 2026-11-24 選定共用核心用 Rust」。

讓人存疑的證據：

- 加入第 191 行的 commit 6aff0e5，標題是「add Rust shared-core **direction**」。
- Spec 034 的 Force 表把 FQ13「共用核心走 Rust」的類型標為「假設」，且「需 Owner」欄是「—」。
- 沒有任何 spec 或決策紀錄專門記載這個決定、它的範圍與驗收條件。同一份計畫的 §6.5 寫明沒有建置過任何 Rust 程式。

判斷：研究寫「Owner 已定案」有 repo 文字依據，不算錯。缺的是一份專門的決策紀錄。兩處文字都是代理人寫的轉述，我無法從 repo 確認 Owner 的原話。請 Owner 確認一次，並決定要不要寫成正式紀錄。

### 4.3 引擎首選

研究漏掉一個候選：**`handy-computer/transcribe.cpp`**（MIT，2,204 星，2026-11-24 仍在更新）。https://github.com/handy-computer/transcribe.cpp

| 面向 | llama.cpp `mtmd` | transcribe.cpp |
| --- | --- | --- |
| 現成 4-bit 檔 | 沒有。要自己量化，mmproj 最小是 Q8_0 | 有。`Q4_K_M` 590 MB 單檔 |
| 與官方實作的一致性 | 兩週內修了兩個 Qwen3-ASR 錯誤（#32689、#32547）；chat template 剛改 | 文件稱逐張量對照 `qwen_asr` 0.0.6；FLEURS 中文 CER 7.64% 對官方 7.6% |
| 強制語言 | 要自己組提示詞預填 `language Chinese<asr_text>`；可行但沒人驗證過 | 有。`src/arch/qwen3_asr/model.cpp` 把 `language` 參數轉成 `language {Name}<asr_text>` 預填。另有 `prompt`、`vocabulary` |
| 純文字評分（共用選字） | API 上可行（推論） | C API 沒有評分介面 |
| Windows＋Vulkan | 有建置文件；有多個內顯 issue | 有 `docs/build-windows.md`；底層同樣是 ggml，預期有同類問題 |
| Rust 綁定 | 社群 crate | 官方 `bindings/rust` |
| 內顯延遲 | 沒有公開數字 | Ryzen 7 4750U（Linux RADV）：11 秒音訊 `Q4_K_M` Vulkan 908 ms、CPU 1.67 s |

- transcribe.cpp 的 model card 寫明：`Q5_K_M` 與 `Q4_K_M` 有小幅但真實的退步，來源是共用的 token embedding。這直接影響 4-bit 的 MER 與選字評分。
- 取捨：llama.cpp 的唯一優勢是可能共用選字模型。transcribe.cpp 的優勢是語音這條路已有人驗證過。
- 建議：Stage 0A 兩個都跑。若 Owner 在開放問題 6 選「K1 靜態詞分數表」，共用選字就不是需求，transcribe.cpp 應排第一。
- ONNX Runtime 路線排第二仍合理。OpenVINO NPU 目前不能用（§2.2 第 16 項）。sherpa-onnx 排後面也合理（Mac 實測記憶體與準確度都較差）。

### 4.4 研究沒處理的引擎風險

- **記憶體預估沒有依據。**「0.9–1.3 GB」建立在不存在的 llama.cpp 4-bit 檔上。現成的 Q8_0 組合光檔案就 1,019 MB，很可能超過 1,200 MB 的門檻。
- **Vulkan 冷啟動。** Mac 上冷啟動後的第一次解碼是 4,548 ms（commit 08b28ac）。Windows 的 Vulkan 還要編譯 shader 與上傳權重。「120 秒閒置就結束」在 Windows 可能要改。
- **GPU 裝置遺失。** #31402 這類錯誤會讓子程序當掉。需要「Vulkan 失敗就自動改 CPU 並記住」的規則。
- **量化方式不同。** Mac 是 MLX 4-bit，Windows 是 GGUF `Q4_K_M`。兩者輸出不會逐字相同。

---

## 5. Stage 0 審查

### 5.1 寫得好的

- 門檻有數字，且沿用 Spec 034 的值。
- 0A 失敗有明確分支（0B）。
- 孤兒防護、16 輪記憶體增幅都可量。

### 5.2 0A 要補的

1. **釘住版本。** 記錄 llama.cpp commit（必須晚於 PR #32697 與 #32571）與 GGUF 的 SHA-256。
2. **前端一致性。** 同一批 16 kHz PCM，比對 mel 特徵與音訊 token 數（每秒 13 個）與官方 `qwen_asr` 一致。
3. **三階對照。** 先比「官方 BF16 對引擎 BF16」的逐句文字，再比 Q8，再比 Q4。這樣才能分開移植錯誤與量化損失。
4. **與 Mac 的逐句比對。** 同一批音檔，報告與 Mac Swift 輸出逐字相同的比例，並列出不同的句子。不設硬門檻，但要看。
5. **強制中文要明寫。** 記錄 Windows 端實際送進模型的完整提示詞。
6. **記憶體口徑寫死。** Private Working Set 不含 mmap 的權重頁，會低估。建議三個數字分開報：Peak Working Set（含映射檔）、Private Bytes、每程序 GPU Dedicated＋Shared。另報整機 commit charge 的增量，避免內顯共用記憶體重複計算。門檻用哪一個要先定。
7. **冷啟動後第一次解碼。** 單獨量，並分「首次執行（無 shader 快取）」與「之後」。
8. **GPU 失敗路徑。** 強制 Vulkan 初始化失敗時，子程序要能改用 CPU。
9. **硬體。** P0 只有一台新機。最大宗的 Intel Iris Xe／UHD（第 11–13 代）正是有 issue 的那群，要實際開 Vulkan 測，不是「關閉 GPU」代替。加一台 8 GB RAM 的機器。
10. **4-bit 檔從哪來。** 寫明量化指令與工具版本。

### 5.3 0C 要補的

1. 每個宿主記錄：程序名、IL、是否 AppContainer。
2. 加入真正的 AppContainer 宿主：Start 搜尋、設定、Microsoft Store 或小算盤。
3. 加入：UAC 安全桌面、以另一個帳號提權的 app、鎖定畫面。寫明預期行為（可接受「退回英數」）。
4. 加入「server 卡住」：DLL 在逾時內放行按鍵。
5. 加入「假 server 搶管道名稱」：DLL 必須拒絕。
6. 候選窗的 z-order：在每個宿主上確認看得到，並記錄是誰畫的。
7. 多螢幕不同縮放比例下的候選窗位置（研究放在 P3，但這是 DLL 設計的一部分）。

### 5.4 時程

Stage 0「1–2 週」偏樂觀。0A 包含 1,000 句 × 多組量化 × 兩種後端 × 多台機器；0C 要從零寫 Rust TSF DLL。這是推論，沒有數據。

---

## 6. 建議的修改（依重要性）

1. **Stage 0A 改為 llama.cpp 與 transcribe.cpp 對測**，並刪掉「現成 llama.cpp `Q4_K_M` 590 MB」的說法。
2. **候選窗的程序歸屬改為 Stage 0C 待決項**，更正「沿用 Weasel」的描述。
3. **管道安全補上 DLL 驗證 server**，並定義跨帳號提權與安全桌面的行為。
4. **Stage 0 補上 §5.2 與 §5.3 的項目**，其中記憶體口徑與三階對照最重要。
5. **更正過時或錯誤的引用**：#32689 已修、#22357 編號錯、sherpa-onnx 版本、OpenVINO NPU 未合併、`airvzxf/qwen3-asr-rs` 不存在。「Rust 已定案」保留，但註明出處並請 Owner 確認（§4.2）。

---

## 7. 給 Owner 的問題

1. 「共用核心用 Rust」是否如兩份文件所寫已經定案？若是，要不要寫成一份正式決策紀錄並附範圍與驗收條件？
2. Windows 的選字要共用語音模型，還是用 K1 靜態詞分數表？這決定引擎首選是 llama.cpp 還是 transcribe.cpp。
3. Taipo Windows 版是閉源付費產品嗎？這決定能不能參考 GPL-3.0 的 Weasel 與 `windows-chewing-tsf` 程式碼。
4. 在提權的 app 與 UAC 畫面中，「只能打英數」可以接受嗎？
5. Windows 是否維持「閒置 120 秒結束子程序」？若冷啟動後第一次解碼要數秒，可接受的上限是多少？
6. v1 要不要支援 Windows 10 與 ARM64？（研究已問，仍未答。）
7. 手上有哪些 Windows 實機？沒有 Intel Iris Xe 與 8 GB 機器時，Stage 0 的結論只對新機成立。

---

## 8. 本次審查的限制

- 沒有 Windows 實機。所有 TSF、z-order、UIPI 的判斷來自文件與開源程式碼。
- §2 標 UNVERIFIABLE 的項目，沒有原始來源支持，也沒有反證。
- §2 的 issue 與 PR 若只寫編號，網址是 `https://github.com/ggml-org/llama.cpp/issues/<編號>`（PR 為 `/pull/<編號>`）。
- 沒有閱讀 Mozc 處理 AppContainer 的程式碼，只確認了它的管道安全做法。
- transcribe.cpp 的數字來自它自己的文件，沒有獨立驗證。
