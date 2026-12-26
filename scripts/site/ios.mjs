#!/usr/bin/env node
/* 產生 iPhone 頁 ../../site/ios/index.html（相對這支程式）。中英文都寫在這裡。
   標題和句子用 t()："|" 是換行的地方，"_" 是字放大後才換行的地方。
   內文用 prose()：自然換行，"_" 標出詞和詞的界線，一個詞不從中間拆開。寫法和首頁相同。
     node <這支程式>            寫入 index.html
     node <這支程式> --check    內容過期就結束碼 1 */
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const OUT = path.join(path.dirname(fileURLToPath(import.meta.url)), "../../site/ios/index.html");
const STORE = "https://apps.apple.com/app/id6845359168";
/* 流量統計和首頁是同一行，從首頁讀，不另外寫一份 */
const [STATS] = fs.readFileSync(path.join(path.dirname(OUT), "../index.html"), "utf8").match(/<!-- Cloudflare Web Analytics -->.*?<!-- End Cloudflare Web Analytics -->/);
/* 這兩行照首頁 site/app.js：標點和空格後面自動可以換行；最後一行會只剩兩三個字時，和前一個詞綁在一起 */
const breaks = (text) => text.replace(/([，。；：、？！」） ])(?=[^，。；：、？！」）\s_])/g, "$1_").replace(/([^「（\s_]{2})(?=[「（])/g, "$1_").replace(/([^_]*)_([^_]*)$/, (all, a, b) => (b.replace(/[^\w\u4e00-\u9fff]/g, "").length < 4 && (a + b).length < 9 ? a + b : all));
const whole = (text) => /..\s*$/.test(text) && /[^\w.\s]/.test(text);
const esc = (s) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
const phrases = (s, make, gap) => (s.includes("|") ? s.split("|").map((p) => `<span class="ph">${make(p)}</span>`).join(gap) : make(s));
/* 標題的每個詞包起來不准拆：WebKit 會在 」 和 。 之間換行，讓句號自己掉一行 */
const zhPart = (s) => phrases(s, (p) => (s.includes("_") ? p.split("_").map((w) => `<span class="word">${esc(w)}</span>`).join("<wbr>") : esc(p)), "");
/* 英文句子裡的中文要標明語言，朗讀才會對 */
const enPart = (s) => phrases(s, (p) => esc(p).replace(/[\u3000-\u30ff\u3100-\u312f\u4e00-\u9fff]+/g, (m) => `<span class="zh" lang="zh-Hant-TW">${m}</span>`), " ");
const t = (zh, en) => `<span class="lang-zh">${zhPart(zh)}</span><span class="lang-en" lang="en">${enPart(en)}</span>`;
/* 「右邊的「單字」。」這種長詞裡面再分兩段。平常不換行，字放得很大時才從引號前換行，見 ios.css 的 .whole */
const parts = (w) => w.replace(/^([^「]+)(「[^」]+」\S*)$/, '<span class="whole">$1</span><span class="whole">$2</span>');
const proseZh = (s) => breaks(s).split("_").map((w) => (whole(w) ? esc(w).replace(/^(.*\S)(\s*)$/, (_, word, space) => `<span class="whole">${parts(word)}</span>${space}`) : esc(w))).join("");
const prose = (zh, en) => `<span class="lang-zh">${proseZh(zh)}</span><span class="lang-en" lang="en">${enPart(en)}</span>`;

/* 例句全部是 iPhone 模擬器上實際打出來的，照原樣印，和旁邊的截圖同一句。App 換模型後要重拍。
   一句一段：上面是打出來的句子，藍線由 ios.js 畫在下面，再下面是說明和截圖。at：手滑的那個字，線在它下面彎一下 */
const typed = (text, at = "") => `<span lang="zh-Hant-TW">${zhPart(text).replace(at || /$^/, (c) => `<span class="at">${c}</span>`).replace(/[A-Za-z]+(?![^<]*>)/g, (w) => `<span lang="en">${w}</span>`)}</span>`;
let flip = false;
function beat(id, said, notes, pics = "") {
  const names = ["beat", flip && "flip", !pics && "is-plain"].filter(Boolean).join(" ");
  flip = !flip;
  return `<section class="${names}" id="${id}">
      <h2 class="run"><span class="said"><span class="full">${said}</span></span></h2>
      <div class="under">
        <div class="notes">
          ${notes.join("\n          ")}
        </div>${pics ? `
        <div class="pics">${pics}
        </div>` : ""}
      </div>
    </section>`;
}
const list = (tag, items) => `<${tag}>${items.map((i) => `
            <li>${i}</li>`).join("")}
          </${tag}>`;
const fold = (zh, en, inside) => `<details>
            <summary>${prose(zh, en)}</summary>
            ${inside.join("\n            ")}
          </details>`;
/* 真實畫面。把 <name>.png 放在 index.html 旁邊就會出現，沒有檔案就整塊不放，版面不留空框 */
function shot(name, zh, en) {
  const file = path.join(path.dirname(OUT), name + ".png");
  if (!fs.existsSync(file)) return "";
  const head = fs.readFileSync(file);
  return `
          <img class="shot" src="${name}.png" width="${head.readUInt32BE(16)}" height="${head.readUInt32BE(20)}" loading="lazy" alt="${esc(zh)}" data-alt-en="${esc(en)}">`;
}
/* 手滑的那兩個注音，只出現在說明裡 */
const keys = (html) => html.replace(/[ㄎㄑ]/g, (k) => `<span class="cell" lang="zh-Hant-TW">${k}</span>`);
const gloss = (en) => `<p class="lang-en gloss" lang="en">${esc(en)}</p>`;
const store = (look) => `<a class="${look}" href="${STORE}" target="_blank" rel="noopener noreferrer">${t("前往 App Store", "Open the App Store")}</a>`;
const policy = (part, zh, en) => `<a href="/privacy${part ? "#" + part : ""}" data-policy="${part}" class="link">${prose(zh, en)}</a>`;

const NEEDS = prose("免費。需要 iOS\u00a018\u00a0以上。", "Free. Requires iOS 18 or later.");

/* <head> 裡的小段程式管「載入中」，只有它會設定 data-load：
     type   標題要打字，先不顯示完整的標題，免得閃一下
     still  不打字（背景分頁、按上一頁回來、指定了段落、減少動態效果），標題完整顯示，只先不畫一般的底線
   ios.js 啟動成功時拿掉它。ios.js 沒載到或拋錯、過了 4 秒、使用者先切換了語言，也都會拿掉。拿掉以後不會再設定。
   語言看選了哪一個（#lang-zh、#lang-en）。ios.js 讀它，再寫進 <html lang>，樣式看 lang；沒有 ios.js 時樣式用 :has() 直接看選項。網址有 ?lang=en 時，選項後面那一行先選好 EN */

const html = `<!DOCTYPE html>
<html lang="zh-Hant-TW">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Taipo iPhone 輸入法｜中英一起打，手滑不用改</title>
  <meta name="description" content="在 iPhone 上，注音和英文用同一個鍵盤打，不用切換。手滑按到隔壁鍵，Taipo 會看前後文選字。App Store 免費下載。">
  <link rel="canonical" href="https://taipo.dev/ios/">
  <meta property="og:type" content="website">
  <meta property="og:site_name" content="Taipo">
  <meta property="og:url" content="https://taipo.dev/ios/">
  <meta property="og:title" content="Taipo iPhone 輸入法｜中英一起打，手滑不用改">
  <meta property="og:description" content="注音和英文用同一個鍵盤打，不用切換。手滑按到隔壁鍵，Taipo 會看前後文選字。">
  <meta property="og:image" content="https://taipo.dev/assets/og.png">
  <meta property="og:locale" content="zh_TW">
  <meta name="twitter:card" content="summary_large_image">
  <meta name="apple-itunes-app" content="app-id=6845359168">
  <meta name="theme-color" content="#FAF9F6">
  <link rel="icon" type="image/svg+xml" href="../assets/taipo-mark.svg">
  <link rel="preload" href="../assets/fonts/noto-sans-tc-taipo.woff2" as="font" type="font/woff2" crossorigin>
  <link rel="stylesheet" href="ios.css">
  <script>
    (function (page) {
      var from = performance.getEntriesByType("navigation")[0];
      var still = document.hidden || location.hash || (from && from.type === "back_forward") || matchMedia("(prefers-reduced-motion: reduce)").matches;
      function ready() { page.removeAttribute("data-load"); }
      page.setAttribute("data-load", still ? "still" : "type");
      setTimeout(ready, 4000);
      addEventListener("change", ready);
      addEventListener("error", function (e) { if (/\\/ios\\.js$/.test(e.target.localName === "script" ? e.target.src : e.filename)) ready(); }, true);
    })(document.documentElement);
  </script>
</head>
<body>
  <a class="skip-link" href="#main">${t("跳到主要內容", "Skip to main content")}</a>

  <header class="masthead">
    <a class="wordmark" id="home" href="../" aria-label="Taipo 首頁">Taipo</a>
    <nav class="nav" id="nav" aria-label="主要選單">
      <a href="#mix">${t("怎麼打", "Typing")}</a>
      <a href="#privacy">${t("隱私", "Privacy")}</a>
      <a href="#download">${t("下載", "Download")}</a>
    </nav>
    <div class="langs" id="langs" role="radiogroup" aria-label="語言">
      <label><input type="radio" name="lang" id="lang-zh" value="zh" autocomplete="off" checked><span lang="zh-Hant-TW">繁中</span></label>
      <label><input type="radio" name="lang" id="lang-en" value="en" autocomplete="off"><span lang="en">EN</span></label>
      <script>if (new URLSearchParams(location.search).get("lang") === "en") document.getElementById("lang-en").checked = true;</script>
    </div>
  </header>

  <main id="main" tabindex="-1">
    <svg class="cord" aria-hidden="true"><path/></svg>
    <section class="open" id="top">
      <h1><span class="full">${t("中英_一起打，|手滑_不用改", "Two languages, one iPhone keyboard.|Slip? Keep typing.")}</span></h1>
      <p>${prose("傳訊息、回客人、約吃飯，都不用_切換_中英文。", "Text friends and answer customers without switching keyboards.")}</p>
      <p class="get"><span class="soft">${NEEDS}</span>${store("link")}</p>
    </section>

    ${beat("mix", typed("請問_ wifi _密碼_多少"), [
    gloss("“What’s the Wi-Fi password?”"),
    `<p>${prose("注音和英文_在_同一個_鍵盤，不用切換。英文前後_各按_一下_空白鍵，更容易_選對。", "Zhuyin and English share one keyboard. Press Space before and after an English word to help Taipo get it right.")}</p>`
  ], shot("keyboard", "Taipo 的 iPhone 鍵盤。候選列第一個是「請問 wifi 密碼多少」。注音鍵的左邊是注音或聲調，右上是英文字母、數字或標點。", "The Taipo keyboard on iPhone. 請問 wifi 密碼多少 is the first suggestion. Each Zhuyin key has a Zhuyin symbol or a tone mark on the left and an English letter, a number or a punctuation mark at the upper right."))}

    ${beat("slip", typed("我_快_到了_你_先點", "快"), [
    gloss("“Almost there, go ahead and order.”"),
    `<p>${keys(prose("想按 ㄎ，手滑_按成 ㄑ。先把_整句打完，Taipo 會看_整句的_前後文_選字。", "ㄑ was hit instead of ㄎ. Finish the sentence first: Taipo chooses words by reading the whole sentence."))}</p>`,
    fold("這些_例子_怎麼_來的", "Where these examples come from", [
      `<p>${prose("例句和畫面_都來自 iPhone 模擬器，個人詞庫_是空的。每個人_手指_按下的_位置_不同，結果_可能_不同。", "The examples and pictures come from an iPhone simulator with an empty personal dictionary. Everyone’s fingers land in different places, so your results may differ.")}</p>`,
      `<p>${prose("例句是_挑過的，不代表_整體的_正確率。", "We chose the examples. They are not an overall accuracy figure.")}</p>`
    ])
  ], shot("slip", "打「我快到了你先點」，「快」的 ㄎ 按成 ㄑ。候選列第一個仍是「我快到了你先點」。", "Typing 我快到了你先點 with ㄑ hit instead of ㄎ. 我快到了你先點 is still the first suggestion."))}

    ${beat("hold", typed("我_明天_要去_台北_開會"), [
    gloss("“Tomorrow I’m going to Taipei for a meeting.”"),
    `<p>${prose("前半句_對了，先_固定住。", "First half right? Lock it in.")}</p>`,
    list("ol", [
      prose("點_候選列上的「我明天_要去」，這段_就固定了。", "Tap 我明天要去 (“tomorrow I’m going to”) in the suggestions to lock that part."),
      prose("接著_只選「台北開會」。", "Then choose only the rest: 台北開會 (“to Taipei for a meeting”).")
    ])
  ], shot("hold-before", "候選列依序是「我明天要去台北開會」、「我明天要去」、「我」。", "The suggestions: 我明天要去台北開會, 我明天要去, 我.") + shot("hold-after", "點了「我明天要去」之後，候選列依序是「台北開會」、「台北」、「台」。", "After the tap, the suggestions are 台北開會, 台北, 台."))}

    ${beat("fix", typed("今天_天氣_真好"), [
    gloss("“Nice weather today.”"),
    `<p>${prose("想換_一個字，點開_就能選。", "Want a different character? Tap and choose.")}</p>`,
    list("ol", [
      prose("點_候選列_右邊的_向下箭頭。", "Tap the down arrow to the right of the suggestions."),
      prose("點_要換的字，再點_想要的字。只想看_單字，按_右邊的「單字」。", "Tap the character to change, then the one you want. To see only single characters, tap 單字 (“characters”) on the right."),
      prose("還看得到_選字畫面時，按_右下角的「確認」，整句_就_打好了。", "If the choices are still on the screen, tap 確認 (“confirm”) at the bottom right to finish the sentence.")
    ])
  ], shot("fix", "換字的畫面：上排是「今天天氣真好」，選到「今」。右邊的「單字」已按下，下面只列出單字。右下角是「確認」。", "Changing a character: 今天天氣真好 (“Nice weather today”) is on top with 今 selected. 單字 (characters) is on at the right, so only single characters are listed below. 確認 (confirm) is at the bottom right."))}

    ${beat("speak", t("手上_拿著東西，_就用_說的", "Hands full? Say it"), [
    `<p>${prose("按_鍵盤_上排的_麥克風，講完_按「完成」。", "Tap the microphone in the top row of the keyboard, talk, then tap 完成 (“done”).")}</p>`,
    fold("第一次_使用_怎麼_設定", "Setting it up the first time", [
      list("ol", [
        prose("在 Taipo App 下載_語音模型（約 940\u00a0MB）。", "Download the voice model in the Taipo app (about 940 MB)."),
        prose("開啟「允許_完整取用」。", "Turn on Allow Full Access."),
        prose("第一次_按_上排的_麥克風_會_先_打開 Taipo，依提示_允許_麥克風。滑回_原本的 App 就能_繼續講。", "The first tap on the top-row microphone opens the Taipo app. Allow the microphone when asked, then swipe back to where you were and keep talking.")
      ]) + shot("mic-key", "鍵盤上排：左邊是標點，右邊依序是麥克風和笑臉。", "The top row of the keyboard: punctuation on the left, then the microphone and a smiley face on the right."),
      `<p>${prose("右下角的_麥克風_是 iPhone 內建的_聽寫，不是 Taipo 的_語音鍵。", "The microphone at the bottom right is the iPhone’s own dictation, not Taipo.")}</p>`
    ]),
    `<p>${policy("voice", "錄完後_麥克風_待命多久，怎麼關", "How long the microphone stays on standby, and how to turn it off")}</p>`
  ], shot("voice", "語音輸入的畫面：顯示「聆聽中」和聲波，下面有「取消」和「完成」。", "Voice input: 聆聽中 (listening) and a sound wave, with 取消 (cancel) and 完成 (done) below."))}

    ${beat("privacy", t("你打的字，_留在_ iPhone 裡", "What you type stays on your iPhone"), [
    list("ul", [
      prose("打字和語音_都_不上傳。", "Neither your typing nor your voice is uploaded."),
      prose("打字_不用開「允許_完整取用」，語音和_觸控落點_測試_才要。", "Typing works without Allow Full Access. Only voice and the touch test need it."),
      prose("在_密碼欄，Taipo 不會_記住_你的_選字。", "In password fields, Taipo does not remember your word choices."),
      prose("錄音_不存檔。", "Recordings are not saved."),
      prose("只有_下載_語音模型_時會連網。", "It goes online only to download the voice model.")
    ]),
    `<p>${policy("", "隱私權政策", "Privacy policy")}</p>`
  ])}

    ${beat("download", t("裝好，_加進鍵盤_就能打", "Install it, add the keyboard, type"), [
    list("ol", [
      prose("從 App Store 安裝 Taipo。", "Install Taipo from the App Store."),
      prose("到「設定\u00a0→ 一般\u00a0→ 鍵盤\u00a0→ 鍵盤\u00a0→ 新增鍵盤」，選 Taipo。", "Go to Settings → General → Keyboard → Keyboards → Add New Keyboard, and choose Taipo."),
      prose("打字時_按住_地球鍵，切換到 Taipo。", "While typing, hold the globe key and switch to Taipo.")
    ]),
    `<p class="end">${store("button")}<span class="soft">${NEEDS}</span></p>`
  ])}
  </main>

  <footer class="foot">
    <p>${prose("Taipo，唸起來_就是 typo。", "Say “Taipo” and you get “typo.”")}</p>
    <ul class="foot-links">
      <li><a class="link" href="../" data-home>${t("首頁（也有 Mac 版）", "Home (also on Mac)")}</a></li>
      <li>${policy("", "隱私權政策", "Privacy policy")}</li>
      <li><a class="link" href="https://github.com/unknowntpo/taipo" target="_blank" rel="noopener noreferrer">${t("GitHub 程式碼", "Code on GitHub")}</a></li>
      <li><a class="link" href="../assets/fonts/LICENSES.txt">${t("字型授權", "Font licences")}</a></li>
    </ul>
  </footer>

  <script src="ios.js" defer></script>
  ${STATS}
</body>
</html>
`;

if (process.argv.includes("--check")) {
  if (fs.readFileSync(OUT, "utf8") !== html) { console.error(OUT + " is out of date: run ios.mjs"); process.exit(1); }
  console.log(OUT + " is up to date");
} else { fs.writeFileSync(OUT, html); console.log("wrote " + OUT); }
