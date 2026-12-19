# 在模擬器上用真的 Taipo 鍵盤打字

用途：讓人或 agent 一次下一個動作，看完截圖與輸入框內容，再決定下一個動作。Spec 062 的 HX1 測試也用同一套工具。

它用自己的模擬器 `taipo-drive`，不動其他模擬器，也不碰 Mac 的鍵盤與滑鼠。只打固定的測試句，不要輸入個人內容。

## 例子

```sh
scripts/ios/drive.sh setup                      # 第一次：建立模擬器、編譯、安裝、選用 Taipo 鍵盤
scripts/ios/drive.sh start textview             # 開啟測試輸入框
scripts/ios/drive.sh do 'keys cl3i 5k4ek4zp 2j04g;4y42k7feature' 'wait 好喔這個分段'
scripts/ios/drive.sh do 'tap 好喔這個分段'        # 鎖住前段，輸入框仍是整句
scripts/ios/drive.sh do 'expand' 'grain 次' 'grid 字' 'collapse' 'enter'
scripts/ios/drive.sh stop                       # 結束並關掉模擬器
```

每個動作會印出：輸入框的字、底線（組字中）的字、候選列看得到的項目、耗時、截圖路徑。完整內容在 `/tmp/taipo-drive/<時間>/<步驟>.json`。

## 動作

| 動作 | 作用 |
|---|---|
| `keys <大千按鍵>` | 依序點按鍵；空白是一聲 |
| `tap <文字>` | 點候選列上的這一項，看不到時自動捲動 |
| `swipe left`／`swipe right` | 捲動候選列 |
| `expand`／`collapse` | 點 ⌄／⌃ |
| `grain <字>`、`grid <字>` | 點展開後的一個字、點它的同音字 |
| `delete [次數]`、`space`、`enter`、`undo` | 刪除、空白、確認、復原 |
| `wait <文字>` | 等候選出現，最多 20 秒 |
| `sleep <秒>`、`look`、`clear` | 等待、只看畫面、清空輸入框 |

輸入框種類：`taipo`（主 App 的試打框，預設）、`textfield`、`texteditor`、`textview`（會列出收到的文字呼叫）、`uitextfield`。

`TAIPO_DRIVE_SEGMENT=0` 關掉「分段上字」。

## 同時記錄鍵盤與輸入框

`scripts/ios/drive/TextInputLog.m` 記錄三件事，用同一個時鐘：鍵盤每次寫入、輸入框的字、組字範圍。只用在模擬器，不會進到出貨的 App；編實機版會直接失敗。它會記下全部文字，所以只打測試用的固定句子。

1. 編成 `.dylib`（`-install_name` 用絕對路徑，`-DTAIPO_LOG_DIR` 指定已存在的資料夾）。
2. 編譯 App 時加上 `OTHER_LDFLAGS='$(inherited) -Wl,-needed_library,<dylib>'`。不用改原始碼，舊版本也能用。
3. 跑 `SegmentPrefixHostTests/testRP1a`、`testRP1b`、`testRP1c`。`TEST_RUNNER_TAIPO_DRIVE_ROUNDS` 是句數，`TEST_RUNNER_TAIPO_DRIVE_SHORT` 是每句後面再打「我」的次數。
4. 資料夾裡會有 `Taipo.log`、`TaipoTestHost.log`（輸入框）和 `TaipoKeyboard.log`（鍵盤）。

## 限制

- 主 App 的試打框不回報底線的字，也不列文字呼叫。
- iOS 只在開機時讀取已選用的鍵盤，所以 `setup` 與 `start` 會重開模擬器。
- Mac 很忙時，模擬器可能開不起來，或鍵盤不出現。`start` 最多重開 3 次，失敗就停止。
- 一次只能有一個工作階段。
