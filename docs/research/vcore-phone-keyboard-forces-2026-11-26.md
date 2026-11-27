# 手機鍵盤與 Mac 鍵盤的 Forces 比較（2026-11-26）

由一個研究 agent 用 WebSearch／WebFetch 收集，我沒有逐一打開核實。「未驗證」表示沒有找到直接來源。

## 0. 台灣手機使用者需要中英混打嗎？

**判定：中度需求。** 有證據顯示中英混打存在，但沒有可靠數字顯示它有多頻繁。

- 台灣網路中文的英文多半是插入單字，很少整句切換。
  - Tsai 2007 分析 PTT 八卦板 826 篇文章與回文，共 125 個英文切換項：名詞 32%，動詞 17.6%，形容詞 16%，縮寫 13.6%，整句切換只有 1 則（0.8%）。https://era.ed.ac.uk/bitstream/handle/1842/1922/Dissertation--Ni-Yen%20Tsai.pdf
  - 師大 2001 碩士論文也發現，夾用單詞或片語遠多於整句切換。https://etds.lib.ntnu.edu.tw/thesis/detail/959cd26ded8ab423752309bbf63c9a0c
- 現有的打法：
  - 用地球鍵切換鍵盤。
  - 用第三方的注音／英文混合模式，例如華碩智慧輸入法、iOS 的混合鍵盤 app。
- 還不知道的事：
  - LINE、Dcard、Threads 上每則訊息含英文詞的比例。
  - 職場訊息與閒聊的差異。
  - 使用者用語音或複製貼上打英文的比例。
- 下一步：用公開的 PTT 或 Dcard 語料，算出每則訊息含拉丁字母 token 的比例，以及這些 token 的類型分布。

## 1. Forces 對照

| Force | 手機 | Mac 實體鍵盤 | 來源 |
|---|---|---|---|
| 觸覺與盲打 | 沒有觸覺，難以盲打 | 有鍵程，可盲打 | Palin et al. 2019, https://www.pokristensson.com/pubs/PalinEtAlMobileHCI2019.pdf |
| 手指 | 82% 用雙拇指（38.0 WPM），單指 29.2 WPM | 十指 | 同上 |
| 速度 | 平均 36.2 WPM | 約 51 WPM | 同上；Dhakal 2018, https://userinterfaces.aalto.fi/136Mkeystrokes/ |
| 錯誤 | 未修正錯誤 2.34%，8% 的詞由 autocorrect 修正 | 未修正錯誤 1.17% | Palin |
| 觸點偏移 | 觸點呈 Gaussian 分布，偏移隨握姿與使用者而變 | 不適用 | https://research.google/pubs/touch-behavior-with-different-postures-on-soft-smartphone-keyboards/ |
| 安全目標尺寸 | 單拇指需要 9.2–9.6 mm；手機鍵寬約 4–6 mm（未驗證） | 約 15–19 mm（未引用來源） | https://www.microsoft.com/en-us/research/?p=155150 |
| 視線 | 在鍵盤、候選列、文字之間來回 | 多半看著文字 | Palin |
| 候選空間 | 只有一列候選列 | 浮動候選窗 | 推論 |
| 切換中英 | 中文、英文、符號、數字分在不同頁 | Caps Lock 切換，數字列常駐 | Apple 說明 |
| 姿勢 | 常單手、走路、躺著 | 坐姿固定 | airiti 2021 |
| iOS 平台限制 | extension 不能用麥克風、不能選取文字；密碼欄強制改用系統鍵盤；記憶體上限未公布（社群估計 30–77 MB，數字互相矛盾） | 限制少 | Apple App Extension Guide |
| 語音 | 手機語音比打字快 2.8–3 倍（中文與英文） | 少用 | https://hci.stanford.edu/research/speech/paper.html |

## 2. 相同、不同、手機獨有

- **相同**：同音字選字、語言模型品質、英文多半以單字插入。
- **不同**：手機的速度約為 Mac 的 70%，錯誤率約兩倍，手指數不同，候選空間不同，切換中英的成本不同。
- **手機獨有**：
  - 觸點偏移與握姿。
  - 單手搆得到的範圍。
  - 必須依賴空間解碼與 autocorrect。
  - iOS extension 的限制。
  - 語音是很強的替代方案。

## 3. 對 Taipo iOS 的意思

- 語音先行（Owner 2026-11-26 決定）有證據支持：
  - 手機語音比打字快約 3 倍。
  - 中英夾雜多半只是插入單字，語音可以直接處理。
- 如果之後要做 L1（一鍵兩用的中英混打鍵盤），需要以下設計：
  - 用機率式解碼：把觸點的空間模型和語言模型結合，同時計算中文和英文兩種解讀的分數。
  - 用整句的語言模型消除歧義，不讓使用者手動選。
  - 英文詞要能自動上屏，不必看候選列。
  - 優先建好名詞、縮寫、品牌與 app 名稱的詞典。
  - 依使用者和握姿校正觸點偏移。
- 鍵盤 extension 的記憶體上限，各方說法差很多（30–77 MB）。這要在 Stage 0 用真機量。
