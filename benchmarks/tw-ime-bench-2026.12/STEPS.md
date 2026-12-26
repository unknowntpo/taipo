# 自己重跑 Taipo 的分數

照這一頁，可以在自己的 Mac 上重跑 Taipo v0.1.3 和 v0.1.4 在 [TW-IME-Bench 2026.12](README.md) 的分數。**下載一個壓縮檔，執行一個指令就好。不必先裝 Taipo，也不用裝 Xcode。** 不會改你的輸入法設定，也不會讀你的個人詞庫。

**測的是引擎，不是整個 App。** 程式把每一句的按鍵直接送進 Taipo 的引擎，等模型答完，再看整句對不對。安裝版最多只等 200 毫秒，所以實際打字的結果可能不同。

**考題可以拿來跑分，不可以拿來訓練模型。** 公布成績時請寫考題名稱和版本。完整條款見 [LICENSE](LICENSE)，壓縮檔裡是 `LICENSE-QUESTIONS`。

## 1. 需要什麼

- Apple 晶片的 Mac（M1 以後）。不支援 Intel。
- macOS 15 以上。Taipo 可以裝在 macOS 14，但是整句選字的模型需要 macOS 15，所以 macOS 14 跑不出這些分數。
- 可以連網。程式會視需要下載官方安裝檔，v0.1.3 是 68 MB，v0.1.4 是 76 MB。
- 時間：M1 Pro 全部跑完約 70 分鐘，視機器與當時負載而定。磁碟空間：請預留 300 MB。

## 2. 下載、核對、解開

打開「終端機」，依序貼上：

```sh
curl -fL -o taipo-rerun.zip "https://github.com/unknowntpo/taipo/releases/download/tw-ime-bench-2026.12/taipo-rerun-2026.12-arm64.zip"
shasum -a 256 taipo-rerun.zip
```

要看到這個雜湊。不同就不要繼續，請重新下載：

```
1dfe46d4d87bea429aa5f91ecde036e9ca261e921382fedba82f8ec79e88ecf8
```

```sh
unzip -q taipo-rerun.zip
cd taipo-rerun-2026.12
```

壓縮檔裡有從公開標籤編譯的兩個引擎、詞庫、考題、我們的答案、計分程式和授權聲明。**裡面沒有模型。**

### 請用 `curl` 下載，不要用瀏覽器

**這一版的執行檔沒有開發者簽章，也沒有經過 Apple 公證。** 用上面的 `curl` 下載，可以直接執行。

用瀏覽器下載時，macOS 會把檔案標記為「從網路下載」，並擋下執行檔。請先照上面核對雜湊，雜湊相同再選一種方法處理：

- 在解開的資料夾裡執行這一行，移除下載標記：

  ```sh
  xattr -dr com.apple.quarantine .
  ```

- 或是在被擋下以後，到「系統設定 → 隱私權與安全性」按「強制打開」。兩個執行檔要各按一次。

## 3. 執行

先試 9 句範例，不到一分鐘，不含下載時間：

```sh
bash run.sh try
```

兩個版本都要顯示 `PASS: 9/9 passed`。接著跑全部考題並計分：

```sh
bash run.sh
```

中斷後再執行同一行，會從中斷的地方繼續。只會沿用這一次、同一台 Mac 上跑完的答案。**已經全部跑完，或資料夾是從別台 Mac 複製來的，再執行就會從頭重跑，** 舊結果會移到 `out-old-1`，不會算進這次的成績。

**模型從哪裡來：** 程式先看你有沒有裝 Taipo，並按模型檔的雜湊判定，不看 App 顯示的版本號。雜湊和官方 v0.1.4（或 v0.1.3）的模型完全相同，就讀那一份。沒有裝或雜湊不同，就從 Taipo 的 GitHub 下載官方安裝檔，核對雜湊，掛載後只讀取，結束時卸載。**不會安裝，也不會更換你裝的版本。** 開始時會印出 Taipo 版本，以及模型、詞庫和引擎的雜湊。

模型有自己的授權，全文也在壓縮檔的 `MODEL_LICENSE.md`，見 [MODEL_LICENSE.md](https://github.com/unknowntpo/taipo/blob/main/MODEL_LICENSE.md) 第 4 條：可以用來評測 Taipo，也可以公布結果。不可以散布模型檔，也不可以拿模型或它的輸出去訓練別的模型。

跑完會印出六份考題的成績、兩版逐句比較，以及和我們的答案有哪幾句不同。表裡的「校正後 p」是六份考題一起校正過的。

## 4. 和我們的分數比

<!-- scores -->
| 考題 | 中英之間的空白鍵 | v0.1.3 答對 | v0.1.3 一字不差 | v0.1.4 答對 | v0.1.4 一字不差 |
|---|---|---|---|---|---|
| `mixed`（1,000 句） | 都不按 | 530 | 76 | 772 | 28 |
| `mixed-varied` | 有時按 | 572 | 87 | 779 | 6 |
| `mixed-space` | 每段英文後按一次 | 577 | 88 | 800 | 0 |
| `numbers`（100 句） | 都不按 | 45 | 9 | 56 | 1 |
| `numbers-varied` | 有時按 | 47 | 11 | 57 | 0 |
| `numbers-space` | 每段英文後按一次 | 50 | 12 | 59 | 0 |
<!-- /scores -->

- **答對**是主成績：整句相同就算對，不分大小寫，也不計中英交界的空白。
- **一字不差**連空白、大小寫和字形都要相同。Taipo 會自動在中文和英文、中文和數字之間加空白，所以這個數字會低很多。
- 我們在 M1 Pro、macOS 26.3、Xcode 26.4.1 上跑。

我們受測的就是公開標籤 `v0.1.3` 和 `v0.1.4` 編譯的引擎，壓縮檔裡放的是同一個執行檔。

我們跑分用的 v0.1.4 模型設定檔，和官方安裝檔差一個顯示名稱欄位，權重相同。用官方 v0.1.4 安裝檔的模型再跑 300 題（`mixed` 200 題、`numbers` 100 題），和公布的答案不同 0 題。這項比較只做了 v0.1.4；v0.1.3 的模型檔和官方安裝檔全部相同。

這項比較只在同一台 M1 Pro（macOS 26.3）上做過。

**這個壓縮檔在 macOS 26 重跑，答案和公布的逐句相同；在 macOS 15 重跑，有些句子不同。** 2026-12-26，我們在 GitHub 的兩台虛擬 Mac（Apple M1）上各從頭跑了一次，每台 6,600 個答案：

| 系統 | 和公布的答案不同 | 答對句數 |
|---|---|---|
| macOS 26.7.3 | 0 句 | 六份考題全部相同 |
| macOS 15.8.3 | 136 句（v0.1.3 有 118 句，v0.1.4 有 18 句） | 每份考題最多差 4 句 |

macOS 15 不同的 136 句裡，有 55 句的對錯改變。六份考題都還是 v0.1.4 答對較多。兩台用的引擎、模型和詞庫相同，我們記錄到的差別只有 macOS 版本，但是還沒有證明原因。上面的成績是在 macOS 26 跑的，沒有因為這次重跑而修改。

看這些分數時，也請知道：Taipo 是受測者，考題也是 Taipo 準備的，題目由 AI 撰寫。換題時我們看過前一份考題的成績，影響寫在 [README](README.md) 的「換題對成績的影響」。

### 分數不同的話

程式最後會列出答案不同的題號。兩邊的答案都在 `out/differences.tsv`。

**請先核對雜湊、系統版本和逐題輸出，不能只憑總分判斷原因。** 總分相同，逐題答案也可能不同。

在 macOS 15 上，我們自己重跑也有 136 句不同，原因還沒有證明。其他晶片和 macOS 版本的結果，我們也很想知道。請到 [GitHub Issues](https://github.com/unknowntpo/taipo/issues) 回報，貼上程式印出的題號、成績，以及這個檔案的內容：

```sh
cat out/environment.txt
```

請只寫題號，不要貼出題目裡的號碼。

## 5. 清理

把 `taipo-rerun-2026.12` 資料夾和 `taipo-rerun.zip` 丟到垃圾桶就好。

## 第二種方法：自己從原始碼編譯

不想用我們編好的執行檔，可以自己編譯。這個方法不會檢查舊結果，重測時請用新的空資料夾。步驟比較多，還需要：

- Xcode 26（內含 Swift 6.2），從 App Store 安裝。裝好後開啟一次，讓它裝完元件。Xcode 26 需要的 macOS 版本以 App Store 顯示的為準。`git` 和 `python3` 也會一起裝好。
- 編譯時會下載相依套件。

確認工具都在。第一行要看到 Xcode 26，第二行要看到 Swift 6.2 以上：

```sh
xcodebuild -version
swift --version
python3 --version
```

**以下指令請在同一個終端機視窗裡，從上到下依序執行。** 指令是給 macOS 內建的 zsh 用的；如果你用 fish，請先輸入 `zsh`。中途關掉視窗的話，回到 `taipo-rerun` 資料夾，重新執行有 `BENCH=` 的那一段，再從中斷的地方繼續。

### 1. 下載考題和計分程式

```sh
mkdir taipo-rerun
cd taipo-rerun
git clone https://github.com/unknowntpo/taipo taipo-main
git -C taipo-main checkout tw-ime-bench-2026.12
git clone https://github.com/KoukeNeko/Project-Key
git -C Project-Key checkout fedaa5ce
```

```sh
BENCH="$PWD/taipo-main/benchmarks/tw-ime-bench-2026.12"
SETS=(mixed mixed-varied mixed-space numbers numbers-varied numbers-space)
MODEL_IN_DMG="Taipo.app/Contents/Resources/TaipoIME.app/Contents/Resources/models/key2text-int4"
```

套上修改檔，並核對考題。六個檔案都要顯示 `OK`：

```sh
git -C Project-Key apply "$BENCH/../fair-eval/fair-eval-mixed.patch"
(cd "$BENCH" && shasum -a 256 -c MANIFEST)
```

Project Key 是另一套注音輸入法。我們借用它公開的計分程式，修改檔讓它能處理夾英文的句子。

### 2. 下載兩個版本的安裝檔

安裝檔裡有打字用的模型。這裡只讀取它，不會安裝。

```sh
for v in 0.1.3 0.1.4; do
  curl -fLO "https://github.com/unknowntpo/taipo/releases/download/v$v/Taipo-$v-arm64.dmg"
done
shasum -a 256 Taipo-0.1.3-arm64.dmg Taipo-0.1.4-arm64.dmg
```

兩行開頭的雜湊要和下面完全相同。不同就不要繼續，請重新下載：

```
9e91d2ab94bca2f360aaa8fb76817c1729f03d14178de1bbb9b3a982bc4be5cd  Taipo-0.1.3-arm64.dmg
5fe37cbd9d63c176b4cc98bc820a3d5bcd591011748233ff65fb4f64eb1c6f47  Taipo-0.1.4-arm64.dmg
```

以唯讀方式掛載：

```sh
for v in 0.1.3 0.1.4; do
  mkdir "dmg-$v"
  hdiutil attach -readonly -nobrowse -mountpoint "dmg-$v" "Taipo-$v-arm64.dmg"
  ls "dmg-$v/$MODEL_IN_DMG"
done
```

每一版都要列出 `KeyEncoder.mlmodelc`、`SharedDecoderStep.mlmodelc` 等 6 個項目。

### 3. 編譯兩個版本的引擎

安裝檔裡沒有測試用的 `taipo` 指令，所以要從原始碼編譯。

```sh
for v in 0.1.3 0.1.4; do
  git clone --branch "v$v" https://github.com/unknowntpo/taipo "taipo-$v"
  swift build -c release --product taipo --package-path "taipo-$v"
done
```

git 會提示 `detached HEAD`，這是正常的。確認原始碼版本：

```sh
git -C taipo-0.1.3 rev-parse HEAD
git -C taipo-0.1.4 rev-parse HEAD
```

要看到：

```
1bdf277b4f0c8d124c5fd0614fc958685b793570
956fe498ec069b03b2287ac3869bde841ff6166a
```

### 4. 先試跑 9 句

這 9 句是範例，不是考題。先用它確認引擎和模型都接好了。

```sh
echo '{}' > empty-user.json
for v in 0.1.3 0.1.4; do
  "taipo-$v/.build/release/taipo" sim taipo-main/Tests/TaipoSimTests/Cases/taiwan-daily-life.json \
    --model "dmg-$v/$MODEL_IN_DMG" --domain mac --profile mac --mode pause --beam 4 --learning off --user-dict empty-user.json
done
```

兩個版本的最後一行都要是 `PASS: 9/9 passed, 0 failed`，後面的時間不同沒關係。

- `--model` 一定要給。不給的話，程式可能讀到你電腦上另外裝的 Taipo 模型。
- `--domain mac` 一定要給。預設是 `none`，結果會不同。
- `empty-user.json` 是空的個人詞庫。這樣不會用到你自己學過的詞。

### 5. 跑考題

六份考題、兩個版本，共 12 次：

```sh
for v in 0.1.3 0.1.4; do
  for s in "${SETS[@]}"; do
    python3 -I "$BENCH/taipo_engine.py" "$BENCH/$s.tsv" "out/$s/taipo-$v.tsv" \
      --taipo "taipo-$v/.build/release/taipo" --model "dmg-$v/$MODEL_IN_DMG" \
      --evaluator Project-Key/tools/corpus-evaluator
  done
done
```

每跑完一份會印出 `1000 rows` 或 `100 rows`，一共 12 行。設定和第 4 步相同，已經寫在程式裡，個人詞庫也是空的。

### 6. 計分

```sh
for s in "${SETS[@]}"; do
  python3 -I Project-Key/tools/fair-eval/score.py "$BENCH/$s.tsv" "out/$s" > /dev/null
done
```

把 12 個成績列出來：

```sh
python3 -I - <<'EOF'
import json
for s in "mixed mixed-varied mixed-space numbers numbers-varied numbers-space".split():
    r = json.load(open(f"out/{s}/scores.json"))["registers"]["all"]
    for name, x in sorted(r["systems"].items()):
        print(f"{s:15} {name:12} 答對 {x['right']}/{r['rows']}   一字不差 {x['strict']}")
EOF
```

再用這一行看兩版逐句比較，以及六份考題一起校正的 p：

```sh
python3 -I "$BENCH/compare.py" out
```

### 7. 和我們的答案逐句比對

先確認你的 12 份答案都產生了：

```sh
n=0
for s in "${SETS[@]}"; do
  for v in 0.1.3 0.1.4; do [ -s "out/$s/taipo-$v.tsv" ] && n=$((n+1)) || echo "缺少 $s $v"; done
done
echo "$n/12"
```

要看到 `12/12`。有缺少的，請先回到第 5 步補跑，不要往下比對。

我們的 12 份答案檔在考題資料夾的 `answers/`。答案都齊了以後，沒有列出「完全相同」的，就是有句子不同：

```sh
for s in "${SETS[@]}"; do
  for v in 0.1.3 0.1.4; do diff "$BENCH/answers/$s/taipo-$v.tsv" "out/$s/taipo-$v.tsv" > "diff-$s-$v.txt" && echo "$s $v 完全相同"; done
done
```

回報時請另外附上這段指令的輸出：

```sh
sysctl -n machdep.cpu.brand_string
sw_vers
xcodebuild -version
git -C taipo-main rev-parse HEAD
```

### 8. 卸載安裝檔

```sh
for v in 0.1.3 0.1.4; do hdiutil detach "dmg-$v"; done
```

兩個都顯示 `ejected` 之後，就可以把 `taipo-rerun` 整個資料夾丟到垃圾桶。
