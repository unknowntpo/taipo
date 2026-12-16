# Taipo for Linux (IBus, Fcitx5)

Taipo 的 Linux 版：在 IBus 或 Fcitx5 上打大千注音＋英文混打。打字規則和 Key2Text 整句轉換都在
原生核心 `libtaipo_core`（Rust）裡，不需要 Python 或 ONNX Runtime。打字規則與 macOS v0.1.3 對齊。
另有 GTK4 + Libadwaita 設定 App，以及選用的離線語音（預設關閉）。

*Taipo for Linux: Dachen Zhuyin + English mixed typing on IBus or Fcitx5. The typing rules and the
Key2Text sentence conversion run in a native Rust core. It has a GTK4/Libadwaita settings app and
opt-in offline voice (off by default).*

狀態：v0.2.0，原型階段。已在 Ubuntu 24.04（GNOME 46 Wayland、IBus 1.5.29、Fcitx5 5.1.7、Intel N150）驗證。
IBus 引擎的常駐記憶體約 48 MB（v0.1 的 Python 引擎約 192 MB）。設計與量測見 [ARCHITECTURE.md](ARCHITECTURE.md)。

## 按鍵

| 按鍵 | 作用 |
| --- | --- |
| 大千注音／英文字母 | 直接打，同一個 buffer。Space 是一聲鍵 |
| 停 150 ms | preedit 顯示整句 #1 |
| Enter | 送出畫面上的候選（候選列開著時送出反白那一列） |
| ↓ / Tab，↑ | 打開候選列，移動反白 |
| ← / →，PgUp / PgDn | 候選列換頁 |
| Space、1–9 | 候選列開著時：Space 送出反白；1–9 選本頁那一列 |
| Esc、Backspace | 清除、刪一鍵 |
| 單按 Shift | 切換英文直通（可在設定關閉） |
| 按住右 Shift | 離線語音（要先在設定開啟並下載模型） |

## 打字規則（對齊 macOS v0.1.3）

- **候選順序**：個人字典完全相符的詞 → 網址／e-mail／slash command 原樣 → Key2Text Beam=4 →
  單音節其餘同音字 → 原始按鍵。
- **單音節同音字**：buffer 是單一音節（例如 `su3`）時，↓ 會列出該音的全部單字。
  字表是公開的 `Sources/TaipoCore/Resources/zh.tsv`，部署時複製到 `data/zh.tsv`，不另存一份在 git。
- **數字與電話**：純數字或電話格式（`0912345678`、`02-2345-6789`、`2026`）不經模型，原樣送出，
  也不學習。`184184`（爸爸）這類純數字注音仍交給模型。
- **個人字典**：`~/.local/share/taipo/user.json`，權限 0600，內容不寫進任何 log。
  只有明確選了非 #1 的候選才學習。學過的詞之後排 #1（`count >= 1`）。可在 taipo-settings 清除。
  - macOS 的單音節晉升規則（`count >= 3` 且跨 2 天）沒有移植；Linux 版學一次就生效。
- **Red Line A（密碼／PIN）**：輸入框的 IBus content purpose 是 `PASSWORD` 或 `PIN`，或 Fcitx5
  capability 有 `Password` 或 `Sensitive` 時，每個按鍵原封不動交給 App。不建 buffer、不學習、不寫 log、不錄音。
- **Red Line B（單一英文字）**：用 Enter 送出的單一 ASCII token 不學習；用 Space 或 1–9 明確選取才學習。
  長句（超過 6 個中文字或 20 鍵）不學習。

## 安裝（一個指令）

Ubuntu 24.04，x86_64（Debian 尚未測試）。完整設計見 [INSTALL-UX.md](INSTALL-UX.md)。

```sh
curl --proto '=https' --tlsv1.2 -fsSL https://taipo.dev/install.sh | sh                          # GNOME（IBus）
curl --proto '=https' --tlsv1.2 -fsSL https://taipo.dev/install.sh | sh -s -- --framework fcitx5  # KDE（Fcitx5）
sh install.sh --local-dir <放 .deb、.tpk、SHA256SUMS 的目錄>          # 離線安裝
```

`install.sh` 會檢查 SHA-256，用 apt 安裝套件（只有這一步要輸入密碼），再以你的身分執行
`taipo-setup model install`、`taipo-setup enable`、`taipo-setup doctor`。`doctor` 找到問題時，
`install.sh` 會照 `doctor` 的結束碼失敗（套件已裝好，照印出的修正指令處理後再跑 `taipo-setup doctor`）。
下載網址在發佈時填入；
目前請用 `--local-dir` 或 `--base-url`。

也可以直接雙擊 `.deb` 安裝，然後擇一：
- 打開「Taipo 設定」，在「設定」頁按「啟用 Taipo」。
- 在終端機執行 `taipo-setup enable`（不要加 sudo）。

之後按 Super+Space 切到 T。其他指令：
- `taipo-setup doctor`：檢查引擎、模型、輸入來源、語音，每個問題附一行修正指令。
- `taipo-uninstall`：從輸入來源移除 Taipo，保留個人字典；加 `--purge` 才會刪除。

Arch 與 Fedora：`packaging/arch/PKGBUILD`、`packaging/fedora/taipo.spec` 是範本，還沒有在 CI 上建置過。

## 安裝（從原始碼，不需要 sudo）

需要 `cargo`（rustup 可裝在使用者目錄）、`cc`、`c++`，以及 IBus／GLib（和 Fcitx5，選用）的標頭檔。
沒有 `-dev` 套件也可以：`apt download libibus-1.0-dev libglib2.0-dev` 後用 `dpkg-deb -x` 解到一個目錄，
再用 `SYSROOT=<目錄>` 指給建置腳本。

```sh
packaging/build-native.sh native/                    # libtaipo_core.so/.a、taipo-ibus-engine、fcitx5-taipo.so
mkdir -p lib libexec && cp native/libtaipo_core.so lib/ && cp native/taipo-ibus-engine libexec/
python3 -m venv --system-site-packages .venv         # 設定 App、轉檔工具、選用的語音
.venv/bin/pip install numpy onnx                     # 選用：離線語音再加 sherpa-onnx opencc
```

1. 把 Key2Text fp32 ONNX 權重放在 `models/`（`fp32/`、`key_tokenizer.json`、`output_tokenizer.json`），
   再執行 `bin/taipo-models k2t pack`，產生 `models/k2t-v42-int8.tpk`。
   權重採專有授權（見 `MODEL_LICENSE.md`），權重和 pack 都不在 git 裡。
2. 從 repo 根目錄複製字表：`cp ../Sources/TaipoCore/Resources/zh.tsv data/zh.tsv`。
   或從另一台機器執行 `linux/tools/deploy.sh <ssh-host> [遠端目錄]`。
3. IBus：註冊元件（這一步需要 sudo 一次）：
   `sed "s#@ROOT@#$PWD#; s#@VERSION@#0.2.0#" component/taipo.xml.in | sudo tee /usr/share/ibus/component/taipo.xml`，
   然後執行 `ibus restart`。`bin/ibus-engine-taipo` 會啟動原生引擎；設 `TAIPO_ENGINE=python` 改用 Python 引擎。
4. 加入輸入來源：設定 → 鍵盤 → 輸入來源 → ＋ → 中文（台灣）→ Taipo。
5. Fcitx5（選用）：安裝 `fcitx5-taipo` 套件，或把 `fcitx5-taipo.so` 放進 Fcitx5 的 addon 目錄、
   `taipo-addon.conf` 放成 `share/fcitx5/addon/taipo.conf`、`taipo.conf` 放進 `share/fcitx5/inputmethod/`。
   addon 用 `TAIPO_ROOT`（預設 `/usr/lib/taipo`）找字表和 Key2Text pack。

### .deb

- `packaging/build-deb.sh [輸出目錄]` 產生 `taipo-ibus_<version>_amd64.deb`（原生 IBus 引擎、設定 App、工具）。
- `packaging/build-fcitx5-deb.sh [輸出目錄]` 產生 `fcitx5-taipo_<version>_amd64.deb`，依賴同版本的 `taipo-ibus`。

兩個都不需要 root，產出可重現，也都不含模型權重。`postinst` 以 root 執行，所以不改任何使用者的設定，
只印出 `taipo-setup enable`。模型：`taipo-setup model install --model-path <k2t-v42-int8.tpk>`。

## 設定（taipo-settings）

GNOME 原生的 GTK4 + Libadwaita App，桌面啟動器是 `dev.taipo.Settings.desktop`。設定存在
`~/.config/taipo/config.json`，引擎在下次切回輸入框時套用。

- 設定（第一頁）：引擎、打字模型、系統輸入來源三項狀態。缺模型時可「下載」（有下載網址時）或
  「選擇 .tpk 檔」；輸入來源沒加入時按「啟用 Taipo」。下方有試打框：按 Super+Space 切到 T，試打 `5j/ cli`。
- 打字：模型精度、候選排列（直排預設／橫排）、單按 Shift 切英文、學習開關、清除個人字典。
  原生引擎讀 `k2t-v42-<精度>.tpk`；沒有這個精度的 pack 時用 `k2t-v42-int8.tpk`。
  設定的預設值仍是 `int8_lmfp32`，但 `taipo-models k2t pack` 預設只產生 int8 pack，所以預設安裝跑 int8。
- 離線語音：開關（預設關閉）、硬體偵測與速度預估、模型下載／驗證／刪除（含進度）、按住說話的按鍵（預設右 Shift）。

## 離線語音（選用，預設關閉）

- 模型：`csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25`（Apache-2.0，6 個檔約 941 MB，
  與 Taipo iOS 相同）。存放在 `~/.local/share/taipo/models/qwen3-asr-0.6b-int8/`。
  每個檔都檢查 SHA-256，可續傳；全部通過才寫入 `.verified`。
- 錄音：`pw-record`（PipeWire），沒有時改用 `parecord`（PulseAudio）。16 kHz 單聲道，暫存在 `$XDG_RUNTIME_DIR`，用完即刪。
- 辨識：sherpa-onnx `OfflineRecognizer.from_qwen3_asr`。有 CUDA 版 sherpa-onnx 和 NVIDIA GPU 時用 CUDA，否則用 CPU。
  結果經 OpenCC `s2twp` 轉成台灣繁體（與 macOS／iOS 相同），再用 `commit_text` 送出。
- 沒裝 sherpa-onnx、沒有模型或沒有錄音工具時，打字照常，按住右 Shift 只等於單按 Shift。
- 指令列：`bin/taipo-models voice status|download|verify|delete`、`bin/taipo-models hardware`。

實測（Intel N150，4 核，CPU，int8，2026-12-15）：

| 音檔長度 | 辨識時間 | RTF |
| --- | --- | --- |
| 5 s | 5.7 s | 1.1 |
| 10 s | 9.0 s | 0.9 |
| 20 s | 18 s | 0.9 |
| 25 s | 18–21 s | 0.7–0.8 |

RTF（real-time factor）是辨識時間除以音檔長度。另外，第一次載入模型約需 5.7 s。
辨識在獨立的 `taipo-voice-helper` 程序裡（約 1.3–2.6 GB），不在輸入法程序裡。第一次按住說話時啟動，
閒置 5 分鐘自動結束。單次錄音上限 25 s：模型的 `max_total_len` 是 512，實測 30 s 的音檔已經會漏字。

## 測試

```sh
(cd rust && cargo test)                                              # 核心：kernel、契約 fixture、live driver、語音 helper
TAIPO_K2T_PACK=models/k2t-v42-int8.tpk sh -c 'cd rust && cargo test'  # 再加 42 題 golden parity
rust/target/release/taipo-k2t golden models/k2t-v42-int8.tpk tests/fixtures/k2t_golden_v42.json
.venv/bin/pip install pytest
TAIPO_MODELS=models .venv/bin/python -m pytest -q tests             # Python 參考實作＋ctypes 對 Rust 跑同一份 fixture
tools/isolated_ibus_e2e.sh                                           # 私有 ibus-daemon E2E（原生引擎）
fcitx5/build.sh && fcitx5/build/test_session                         # Fcitx5 addon 的 C++ 單元測試
TAIPO_ROOT=$PWD fcitx5/e2e.sh                                        # 行程內 fcitx::Instance E2E
```

- 行為的唯一標準是 `tests/fixtures/*.json`。Python、Rust（`cargo test` 和 ctypes）都對同一份檔案驗證。

- 每個測試都把 `XDG_*` 指到暫存目錄，不會讀寫真正的 `user.json`、設定或模型。
- E2E（`tools/isolated_ibus_e2e.sh`）會開一個私有的 D-Bus session 和 ibus-daemon，不碰桌面正在用的 daemon。
  結束時只停掉連到這個私有 daemon 的引擎。
- 真實語音辨識測試：設定 `TAIPO_VOICE_MODEL_DIR` 和 `TAIPO_VOICE_WAV`，才會執行。
