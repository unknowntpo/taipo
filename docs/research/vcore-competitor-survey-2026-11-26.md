# 語音輸入與注音輸入法競品調查（2026-11-26）

來源：兩個研究 agent 以 WebSearch／WebFetch 查官方頁、文件、App Store、GitHub 與評測。多數事實出自搜尋摘要，標「未查到」表示沒有找到來源。數字都是廠商或第三方的說法，Taipo 沒有實測。

## 結論

- 注音輸入法（小麥注音、威注音、新酷音、鼠鬚管、Apple 注音）都沒有本機語音辨識。
- 語音輸入法（豆包、微信、訊飛、搜狗、百度）以簡體拼音為主，沒有注音。
- 沒有找到任何 App 支援「X的Y」式的中文口語修正並從中學習。這和 Spec 035 的方向不重疊。
- 中英夾雜普遍弱。Wispr Flow 每次聽寫只偵測一種語言。只有 Typeless 有台灣的繁中實測（數位時代）。

## 英語市場的 AI 聽寫 App

| App | 平台／形式 | 模型 | 中文與中英夾雜 | 修正與學習 | 隱私 | 價格 |
|---|---|---|---|---|---|---|
| Wispr Flow | Mac/Win/iOS 鍵盤/Android | 純雲端 | 簡繁分選；每次只一種語言 | 監看貼上後的修改，自動加字典；Command Mode 用語音改寫選取文字 | 零留存模式預設關閉 | 免費有上限；Pro $12–15/月 |
| Typeless | 五平台，語音鍵盤 | 官網稱音訊不留雲端；第三方稱送 AWS | 自稱自動偵測混語；台灣實測繁中優於 Wispr | 個人字典；語音改寫；學寫作風格 | 歷史只存本機 | $12/月（年繳） |
| Superwhisper | Mac/Win/iOS/Android/Linux | 本機 Whisper、Parakeet | 中文細節未查到 | Super Mode 讀 App、選取文字、剪貼簿 | 本機可離線 | 約 $8.49/月或買斷 |
| Aqua Voice | Mac/Win/iOS/Android | 雲端自家 Avalon | 含普通話；繁體未查到 | Deep Context 讀螢幕；字典 | 零留存只限 Business | $10–24/月 |
| VoiceInk | macOS 熱鍵 | 本機 whisper.cpp、Parakeet、SenseVoice Small | 未查到 | 依 App 套模式；字典與替換詞 | 全本機 | GPLv3；買斷 $25–49 |
| Willow Voice | Mac/iOS 鍵盤/Win | 雲端 | 自稱支援台灣國語與中英混合；自家測試零修改率 91% | 使用者改詞後自動建字典 | 雲端 | $12/月 |
| Spokenly | 五平台 | 本機 Whisper、Parakeet、Apple SpeechAnalyzer；雲端含 Fun-ASR | App Store 列簡繁中文 | 字典；替換詞；AI 模式 | Local Only Mode 封鎖網路 | 本機版免費 |
| Monologue | Mac/iOS | Mac 有本機模型 | 未查到 | 處理說話中的自我更正 | 伺服器不存音訊 | $12–15/月 |
| MacWhisper | Mac，以檔案轉錄為主 | 本機 Whisper、Parakeet | 未查到 | — | 本機 | 約 €64 買斷 |
| Apple 聽寫 | 系統內建 | 部分本機 | 支援台灣國語；混語穩定度隨版本變 | 藍色底線標沒把握的字，點選替代字；語音控制有英文「Replace X with Y」 | 「改進 Siri 與聽寫」開啟時可能審閱錄音 | 免費 |
| Handy | 開源 | 本機 Whisper、Parakeet V3 | 未查到 | — | 本機 | MIT，免費 |

資源：使用者回報 Wispr Flow 閒置約 800 MB RAM（Product Hunt 評論）。

## 中文輸入法

| 輸入法 | 注音／繁體 | 語音 | 中英夾雜 | 修正與學習 | 隱私 | 授權／價格 |
|---|---|---|---|---|---|---|
| 豆包输入法 | 無注音；App Store 只列簡中 | 雲端大模型，可下載離線模型；Mac 版約 2026-05 上線 | 官方稱支援 | 說完自動整理；智能糾錯；詞庫雲端同步 | 「基礎模式」只本機但沒有語音 | 免費；Mac 須設為主輸入法才能用語音 |
| 微信输入法 | 未查到 | 未查到 | 使用者說不穩定 | 未查到 | 未查到 | 免費；語音預設佔 fn 鍵 |
| 讯飞输入法 | 注音未查到 | iOS 用讯飞星火 | iOS 頁稱支援 | 未查到 | 雲端同步要開完全取用 | 免費 |
| 搜狗／百度 | 未查到 | 百度行動版有「离线中英自由说」 | — | — | — | 免費 |
| Gboard | 有注音與繁體 | iOS 送 Google；zh-TW 離線未查到 | 未查到 | 未查到 | 雲端 | 免費；無 macOS 版 |
| 小麥注音 | 有 | 無 | — | — | 本機 | MIT |
| 威注音 | 有 | 無 | — | — | 本機 | MulanPSL-2.0；詞頻資料限非商業；約 75–115 MB |
| 鼠鬚管／RIME | 可設定 | 無 | — | — | 本機 | GPLv3／librime BSD |
| 新酷音 | 有 | 無 | — | 有開關自動學新詞的 API | 本機 | LGPL 2.1 |
| 自然輸入法 | 有 | 未查到 | — | 整句語意選字；V13 規劃生成式 AI | — | 付費訂閱 |

其他：WindWhisper、whisper-input 用 SenseVoice 本機辨識，量化模型約 231 MB。第三方稱 SenseVoice Small 在 M4 Pro 約佔 700 MB。雅婷逐字稿是轉錄 App，不是輸入法。

## 對 Taipo 有用的設計

1. **從鍵盤修改學習**：Wispr Flow 和 Willow 監看使用者改字，自動加入字典，並批次通知。被刪的詞不再自動加回。這和 Spec 035 的 F7 與「刪除算學錯」一致。
2. **口語修正**：別家都把整段送 LLM 改寫。沒有 App 做「X的Y」單字修正，Spec 035 S2 沒有直接競品。
3. **標出沒把握的字**：Apple 聽寫用藍色底線標字，點選替代字。這是收集修正訊號的時機，可列入 Spec 035 的後續選項。
4. **讀前後文偏置**：Superwhisper、Aqua、Monologue 讀選取文字或螢幕名稱，提高專有名詞正確率。
5. **記憶體**：Wispr Flow 閒置約 800 MB 常被抱怨。Taipo 打字時 IME 約 48 MiB（Spec 034 Stage 5 量測），是可以強調的差異。
6. **隱私預設**：Spokenly 的 Local Only Mode 封鎖網路，比 Wispr 預設關閉的零留存好。Taipo 本來就全本機。
7. **iOS 鍵盤限制**：Wispr 和 Superwhisper 要跳回主 App 錄音；Willow 用背景麥克風，引來耗電與隱私疑慮。iPhone 版要先決定走哪一條。
8. **授權**：威注音詞頻限非商業、鼠鬚管 GPLv3。參考或取用資料前要先查授權。

## 主要來源

- Wispr Flow：https://docs.wisprflow.ai/articles/3191899797-use-flow-with-multiple-languages 、 https://docs.wisprflow.ai/articles/4052411709-teach-flow-your-words-with-the-dictionary 、 https://wisprflow.ai/data-controls
- Typeless：https://www.typeless.com/ 、 https://www.bnext.com.tw/article/89732/typeless-vs-wisprflow-best-speech-recognition-comparison
- VoiceInk：https://github.com/Beingpax/VoiceInk
- Willow：https://www.willowvoice.com/blog/ai-voice-dictation-mandarin-chinese
- Spokenly：https://spokenly.app/
- Apple 聽寫：https://support.apple.com/zh-tw/guide/mac-help/mh40584/mac
- 豆包输入法：https://apps.apple.com/cn/app/id6752316550
- 威注音：https://github.com/vChewing/vChewing-macOS
- 小麥注音：https://github.com/openvanilla/McBopomofo
- 新酷音：https://chewing.im/development.html
- SenseVoice 記憶體：https://whispernotes.app/zh/blog/sensevoice-fastest-cjk-transcription

## 補充：靈犀注音 0c（https://0c.biggo.com/）

- 定位：注音鍵盤輸入法，沒有語音輸入。macOS 用 InputMethodKit，另有 Windows、Linux、iOS、Android。桌面版是公開測試版，網站寫「目前版本已暫停下載」。
- 選字：本機 Transformer 讀前文最多 64 字，重排前 8 個候選。約 3,261 萬參數，ONNX Runtime，兩個模型合計約 250 MB（磁碟）。選字 P95 約 7–16 ms。RAM 未查到。
- 評測：官方 6,000 筆測試，首選正確率 86.0%，新酷音 64.2%（官方數字，未獨立驗證）。
- 中英混打：只限打字，試用中，預設關閉；官方承認中英分界仍會判斷錯。
- 學習：從候選選擇自動學詞；學到的詞可保留、刪除或標記「不再學」。學到的詞是否綁前後文未查到。
- 隱私：選字與學習都在本機 CPU；iOS 不需要「完整取用」。
- 授權：AGPL-3.0（https://github.com/0c-biggo/0c-ime）。不要取用其程式碼，除非 Taipo 也接受 AGPL。
- 對 Taipo：最接近的本機注音競品，但沒有語音和口語修正。「不再學」可參考 Spec 035 的 Settings 列表；其公開評測方法可參考 Taipo 的打字評測。
- 來源：https://0c.biggo.com/technology/ 、 https://0c.biggo.com/guide/vocab/ 、 https://0c.biggo.com/privacy/ 、 https://0c.biggo.com/help/
