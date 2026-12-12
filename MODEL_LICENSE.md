# Taipo Proprietary Model Weights & Training Assets License

**English** · [繁體中文](#繁體中文)

Copyright © 2026 Chen-Chien (Eric) Chang. All Rights Reserved.

## English

### 1. Scope

This license covers the following "Proprietary Model Assets":

- Taipo-trained Key2Text model weights in any format, including `*.mlmodelc`, `*.mlpackage` and `*.safetensors` files, and their accompanying configuration and tokenizer files (for example `coreml_config.json`, `key_tokenizer.json`, and `output_tokenizer.json`).
- Any Taipo-trained binary model artifact bundled inside official Taipo release installers or apps (for example `Taipo-<version>-arm64.dmg`, `Taipo.app`, or the iOS app), such as the files under `Contents/Resources/models/`.
- Taipo's proprietary training datasets, training recipes, data pipelines and evaluation corpora. This excludes the public TW-IME-Bench dataset and code under `benchmarks/tw-ime-bench/`, which carry their own licenses (CC0 1.0 for data in `LICENSE-DATA`, Apache-2.0 for code in `LICENSE-CODE`).

### 2. Not licensed under Apache-2.0

The Apache License, Version 2.0 in [LICENSE](LICENSE) applies to everything in this repository except the Proprietary Model Assets and third-party components. The Proprietary Model Assets are **not** licensed under the Apache License 2.0 or under any other open-source license. Distributing them inside a release installer or app does not place them under the Apache License 2.0.

Third-party dictionaries, voice models and other third-party components keep their own licenses; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

### 3. Limited end-user right

If you obtained an official, unmodified Taipo app from Taipo (for example from the GitHub Releases of `unknowntpo/taipo`, taipo.dev, or the App Store), you may run the bundled model weights inside that app for your own personal or commercial typing. This right is limited, non-exclusive, non-transferable and non-sublicensable. It ends when you stop using the official app.

### 4. Restrictions

Without prior written permission from Chen-Chien (Eric) Chang, you may not:

- extract, copy or export the model weights from a Taipo app or installer;
- redistribute, sell, rent, share or publish the model weights, alone or repackaged;
- fine-tune, distill, quantize, convert or otherwise train or derive another model from extracted weights;
- embed the model weights in any third-party app, product, model or service, including hosted or online services;
- reverse engineer the model weights to reconstruct the training data or training recipe.

### 5. No warranty

The Proprietary Model Assets are provided "AS IS", without warranty of any kind. To the extent permitted by law, Chen-Chien (Eric) Chang is not liable for any damages arising from their use.

### 6. Contact

For permission or licensing questions, contact hello@taipo.dev.

---

## 繁體中文

### 1. 適用範圍

本授權條款適用於以下「專有模型資產」：

- Taipo 自行訓練的 Key2Text 模型權重，不論格式，包括 `*.mlmodelc`、`*.mlpackage` 與 `*.safetensors` 檔案，以及隨附的設定檔與 tokenizer 檔（例如 `coreml_config.json`、`key_tokenizer.json` 與 `output_tokenizer.json`）。
- 隨官方 Taipo 安裝檔或 App（例如 `Taipo-<版本>-arm64.dmg`、`Taipo.app` 或 iOS App）內附、由 Taipo 訓練的任何二進位模型檔，例如 `Contents/Resources/models/` 下的檔案。
- Taipo 專有的訓練資料集、訓練配方、資料管線與評測語料。不包括 `benchmarks/tw-ime-bench/` 下公開的 TW-IME-Bench 資料集與程式碼，它們依各自的授權條款（資料為 CC0 1.0，見 `LICENSE-DATA`；程式碼為 Apache-2.0，見 `LICENSE-CODE`）。

### 2. 不適用 Apache-2.0

[LICENSE](LICENSE) 中的 Apache License 2.0 適用於本儲存庫中除專有模型資產與第三方元件外的所有檔案。專有模型資產**不**以 Apache License 2.0 或任何其他開源授權釋出。模型權重隨安裝檔或 App 一同發佈，不代表它們改以 Apache License 2.0 授權。

第三方詞庫、語音模型與其他第三方元件依其各自的授權條款，見 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

### 3. 使用者的有限使用權

若你從 Taipo 官方管道（例如 `unknowntpo/taipo` 的 GitHub Releases、taipo.dev 或 App Store）取得未經修改的官方 Taipo App，你可以在該 App 內執行內附的模型權重，用於個人或商業上的打字輸入。此權利為有限、非專屬、不可轉讓、不可再授權的權利，並在你停止使用官方 App 時終止。

### 4. 禁止事項

未經 Chen-Chien (Eric) Chang 事先書面同意，你不得：

- 從 Taipo App 或安裝檔中擷取、複製或匯出模型權重；
- 單獨或重新包裝後散布、販售、出租、分享或公開模型權重；
- 以擷取出的權重進行微調（fine-tuning）、蒸餾（distillation）、量化、格式轉換，或以其他方式訓練或衍生其他模型；
- 將模型權重嵌入任何第三方 App、產品、模型或服務，包括雲端或線上服務；
- 對模型權重進行逆向工程，以重建訓練資料或訓練配方。

### 5. 不提供擔保

專有模型資產依「現況」提供，不附任何形式的擔保。在法律允許的範圍內，Chen-Chien (Eric) Chang 不對因使用而產生的任何損害負責。

### 6. 聯絡方式

如需授權或有相關問題，請聯絡 hello@taipo.dev。
