# Project Key 評測程式的修改檔

`fair-eval-mixed.patch` 讓 [Project Key 的評測程式](https://github.com/KoukeNeko/Project-Key/tree/fedaa5ce/tools/fair-eval)能送英文並計分。改了 `evaluate.py`、`run.py`、`score.py`、`mac/imedrive.swift` 四個檔案。純中文句子的按鍵和計分沒有改變。

**授權和考題分開。** 修改檔衍生自 commit `fedaa5ce`，當時的授權是 MIT，全文在 `LICENSE-Project-Key.txt`。之後的版本改用 MITNC-1.0（MIT + NO CLAUDE）。套到之後的版本時，要改遵守那個版本的授權，並附上它的全文。

修改檔由 Claude 寫成。送鍵程式（Swift）已經編譯，鍵碼也逐一核對過，但還沒在真的輸入法上跑過。
