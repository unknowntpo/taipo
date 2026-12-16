# Key2Text 行為指紋基準（k2t-behavior-profile）

一份小型、合成、可公開的題庫。用途是比較不同 Key2Text 快照的送出行為，不是估計日常錯字率。所有句子與識別字都是人工編寫或取自本 repo 已公開的 `benchmarks/tw-ime-bench` 開發集，不含個人資料。維度 3 的簡拼題採用常見口語片語與「每音節第一鍵」格式；這個格式也用於訓練資料，因此這些題目量的是訓練分布內的行為，不代表泛化能力。

## Schema

`cases.json` 是 `{"schema": 1, "name", "version", "cases": [...]}`。每題欄位如下：

|欄位|意義|
|---|---|
|`id`|唯一 ID|
|`family_id`|同一原句的派生題（期望文字 `expect` 相同的所有題）共用一個 ID，切分或抽樣時整組處理|
|`dimension`|主要行為維度 1–10，一題只屬一個維度|
|`slice`|維度內的分層，例如 `daily`、`early`、`cross-hand`|
|`keys`|大千注音或英文按鍵字串，原樣送進 `taipo sim`|
|`expect`|指定意圖的送出文字，逐字比對（含大小寫與空白）|
|`kind`|`positive`：應修正或轉換成 `expect`。`negative_fcr`：`expect` 就是原文，任何改寫都算誤改。`diagnostic`：意圖不唯一，只記錄、不計分|
|`domains`|適用的輸入域子集，`none`／`mac`／`ios`|
|`note`|選填說明|

## 十個維度

1. 標準繁中：日常、正式、罕見字。
2. 口語、輕聲、注音文：例如 `vu0gjo4x87` → `先睡啦`。
3. 簡拼與省調：獨立簡拼（每音節第一鍵）、句中簡拼、全省調、一聲空白省略。
4. 中英混打：英文在句首、句中、句尾，以及第一聲空白接英文的邊界。
5. 程式碼及縮寫：`thisId`、`log4j`、`k8s`、`vue.js` 等 16 個固定負例，必須原樣送出。
6. 中文鄰鍵：單鍵滑到相鄰鍵、對調、同槽先錯後對。
7. 英文鄰鍵：例如 `hellp world`、`this is a goid example`，另有乾淨原文負例。
8. 英文空白：早按（`i sa`）、漏按（`thisis`）、複合診斷（`thisid`）、合法詞界負例。
9. 英文顛倒：跨手（`exmaple`、`teh`）、同手，以及合法近形詞負例（`form`／`from`）。
10. 標點、數字與格式：電話、版本號、斜線與雙橫線命令、重複數字、路徑。

## 分層原則

- 每題只給一個主要維度，其他特性放進 `slice` 或 `note`。
- 有修正正例的維度（7、8、9）同時放合法原文負例，避免只獎勵改寫。
- 固定負例逐案比對。修好一題不能抵銷另一題新錯。
- 同一組按鍵與期望文字只出現一次，避免同題雙重計權。
- 意圖不唯一的複合錯（例如 `thisid` 可能是識別字）標 `diagnostic`，不進分母。
- 本題庫題數小且經挑選，只能看相對變化與逐案差異，不能宣稱絕對錯誤率。

## 執行

```sh
swift build -c release --product taipo
python3 scripts/k2t_snapshot_bench.py \
  --models-dir "$HOME/Library/Application Support/Taipo/models" \
  --baseline key2text-v4.2 \
  --json-out /tmp/k2t-scorecard.json --md-out /tmp/k2t-scorecard.md
python3 -m pytest -q scripts/test_k2t_snapshot_bench.py
```

domain `none` 一律用 profile `mac`，所以只有 `none` 的舊快照沒有量到 iOS profile 行為；跨代比較只能比 `none` 的兩軌。每維度 11–16 題，一題約 6–9 個百分點，請看逐案差異與方向。

腳本對每個快照跑 `taipo sim`，使用 `--compute-units cpuOnly` 與空白隔離的個人詞庫。`pause`（Beam=4 送出）與 `fast-enter`（Greedy B1 送出）分開計分。只有 `key_tokenizer.json` 同時宣告 `mac` 與 `ios` 的快照才跑這兩個域，其他快照的 `mac`／`ios` 欄記 `N/A`。跑分結果請寫到 repo 之外，不要提交。
