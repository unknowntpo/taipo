(() => {
  "use strict";

  /* In zh, "|" ends a line of a heading and "_" marks a place between two words where a line may break: inside a word it may not.
     scripts/site/build.mjs writes the zh text into the HTML. */
  const I18N = {
    zh: {
      page_title: "Taipo 注音輸入法｜中英一起打，手滑不用改",

      hero_title: "中英_一起打，|手滑_不用改",
      hero_for: "一套_注音輸入法。回客人、顧店、約朋友_吃飯，中英文_都不用切換。",
      hero_title_phone: "注音＋_英文，|同一個_鍵盤打",
      hero_for_phone: "一套_注音輸入法，中英文_不用切換。",
      cta_mac: "下載 Mac 版",
      cta_ios: "下載 iPhone 版",
      hero_meta_mac: "Mac：免費，限 M\u00a0系列晶片，macOS 14\u00a0以上。",
      hero_meta_ios: "iPhone：免費，iOS 18\u00a0以上。",

      film_label: "打字示範影片",
      film_story: "依序打三句話，中間沒有切換中英文：晚上在家看 netflix、我想吃 pizza 配可樂、我快到了你先點。最後一句手滑，把 ㄎ 按成隔壁的 ㄑ，沒有刪。",
      film_play: "播放影片",
      film_pause: "暫停影片",
      slip_note: "{want} 按成 {hit}",

      type_label: "怎麼打",
      mix_title: "打這一句，|你按了幾次_中英切換？",
      mix_body: "一次_都不用，英文前後_按_空白鍵就好。",
      mix_space: "有些句子_會選錯，像_「晚上 7 點2位」。在中文_和數字之間_按一次_空白鍵再試。",
      slip_title: "按到_隔壁鍵，|先別_急著刪",
      slip_story: "想按 ㄒ，手滑按成 ㄕ。Taipo 仍選出「可以改到下禮拜嗎」。",
      slip_body: "Taipo 會看_前後文，幫你選字。",
      slip_film: "手滑示範影片",
      slip_film_story: "按歪一鍵，仍打出『我快到了你先點』",
      tone_body: "打上_聲調會更準。",

      voice_title: "不想打，|就用_說的",
      voice_body: "中文裡_夾著英文_說也可以。",
      voice_mac_say: "按住右 Shift 說話，說完放開。",
      voice_ios_say: "按_鍵盤_上排的_麥克風，開始說話。",
      voice_setup: "第一次使用怎麼設定",
      voice_mac: "Mac：在 Taipo App 打開「按住右 Shift 說話，放開後_自動轉文字」，再下載_語音模型（約\u00a01.2\u00a0GB）。輕按一下_右 Shift 也會_開始錄音，再按一下_結束；錄音中_按 Esc\u00a0取消。",
      voice_ios: "iPhone：在 Taipo App 下載_語音模型（約\u00a0940\u00a0MB），開啟「允許_完整取用」，再按_鍵盤_上排的_麥克風，依提示_允許_麥克風。錄完後，麥克風_預設會_待命_一小段時間，可以關掉。",
      voice_link: "麥克風待命多久，怎麼關",

      privacy_title: "你打的字，|留在_你的裝置上",
      privacy_lead: "打字和語音_都不上傳。",
      privacy_1: "錄音不存檔。",
      privacy_2: "在密碼欄，Taipo 不會記住_你的選字。",
      privacy_3: "iPhone 打字_不用開「允許_完整取用」，語音和_觸控落點_測試_才要。",
      privacy_4: "下載_語音模型，和 Mac 版檢查_或下載_更新時，會連網。",
      privacy_source: "查看 GitHub 程式碼",
      privacy_policy: "隱私權政策",

      exact_title: "趕時間、_回客人，|一樣_打得出來",
      exact_tone: "不打聲調",
      exact_reply: "回客人",
      exact_who: "打名字",
      exact_name: "少見的字，從清單選。Mac 版可按 ↓\u00a0找。",

      dl_title: "免費下載",
      dl_lead: "打字和語音_都免費。已免費的功能，以後也免費。",
      mac_name: "Mac",
      mac_need: "v0.1.4。限 M\u00a0系列晶片，macOS 14\u00a0以上。",
      mac_get: "下載 Mac 版（約 75.5 MB）",
      mac_basic: "Mac 版的_整句選字_需要 macOS\u00a015\u00a0以上。macOS\u00a014 可以安裝，但只有_基本選字。",
      mac_step1: "打開 .dmg，把 Taipo 拖進「應用程式」。",
      mac_step2: "打開 Taipo，輸入法_會自動_裝好。看到「安裝 Taipo 輸入法」時，按一下。",
      mac_step3: "到「系統設定 →\u00a0鍵盤」，在「文字輸入」按「編輯」。",
      mac_step4: "按「＋」，從「繁體中文」選 Taipo，再按「加入」。",
      mac_release: "這一版的說明",
      mac_changelog: "更新紀錄",
      sha_title: "核對下載的檔案",
      sha_how: "這個檔案_經 Apple 公證。想_自己核對，在_終端機執行：",
      sha_want: "結果應該是：",
      ios_name: "iPhone",
      ios_need: "Taipo 1.1。需要 iOS 18\u00a0以上。",
      ios_get: "下載 iPhone 版",
      ios_step1: "從 App Store 安裝 Taipo。",
      ios_step2: "到「設定 →\u00a0一般 →\u00a0鍵盤 →\u00a0鍵盤 →\u00a0新增鍵盤」，選 Taipo。",
      ios_step3: "打字時_按住_地球鍵，切換到 Taipo。",
      ios_more: "看 iPhone 版介紹",

      how_title: "常見問題",
      arch_title: "它怎麼選字",
      arch_1: "Taipo 用_小型_語言模型_讀完_整串按鍵，再寫出_最可能的句子。模型_裝在 App 裡，Mac 約 48\u00a0MB，iPhone 約 30\u00a0MB。",
      arch_2: "Mac 版的_打字和語音_分開執行，語音_出錯時，比較_不會_影響打字。",
      arch_3: "指令_也能_直接打，試過 npm、cli、bug，都是英文。",
      num_title: "例句怎麼算的",
      num_1: "例句是_挑過的，不代表_整體的_正確率。答案_都是_預先算好的：有手滑的_那一句，是把_一個_正確的鍵_換成_相鄰的鍵，記下_排第一的答案。更遠的_誤按、漏按、多按、手滑多鍵，都沒有算。",
      num_2: "例句_都是用 Mac 版_算的：Mac v0.1.4 的模型、同一版的_測試程式_和空的_個人詞庫。正式版的_排序_可能不同，iPhone 版_也可能_選出_別的字。",
      num_3: "手機上看到的_影片，是在 iPhone 模擬器_錄的，不是實機，也不代表_打字有多快。",
      q_memory: "它會記住我打過的字嗎？",
      a_memory_1: "在 Mac 上，選過的詞_會記在_電腦裡，下次_排前面一點。在密碼欄，Taipo 不會記住_你的選字。只打_一串_英文數字_就按 Enter，也不會記，以免_記下帳號。",
      a_memory_2: "你可以在 Taipo App 裡讓它「忘記」某個詞，把詞_放進「不再學習」，清掉全部，或把學習_整個關掉。",
      q_network: "什麼時候會連網？",
      a_network: "下載_語音模型，和 Mac 版檢查_或下載_更新時。Mac 版預設_每天_檢查一次，你選擇更新_才下載。可以在 Taipo App 關掉「自動_檢查更新」。打字_和語音辨識_都不用連網。",
      q_open: "哪些公開，哪些沒有？",
      a_open: "Mac 和 iPhone 的程式碼_以 Apache-2.0 公開在 GitHub。打字模型_和訓練方法_沒有公開，也不適用_這份授權。",
      build_title: "從原始碼建置",
      build_need: "需要 M\u00a0系列晶片的 Mac、macOS 14\u00a0以上_和 Xcode 26（Swift 6.2）。先確認_你的 macOS 能用_這版 Xcode。",
      build_note: "自己_建置的版本_不含_打字模型。只是_想用的話，下載_上面的 .dmg\u00a0就好。",

      new_tab: "（開新分頁）",
      build_label: "建置指令",
      foot_line: "Taipo，唸起來就是 typo。",
      foot_by: "獨立開發",
      foot_fonts: "字型授權"
    },
    en: {
      page_title: "Taipo | Type two languages. Slip? Keep typing.",

      hero_title: "Type two languages.|Slip? Keep typing.",
      hero_for: "A Zhuyin (Bopomofo) keyboard. Answer customers, mind the shop, plan dinner with friends, and never switch for English.",
      hero_title_phone: "Two languages,|one keyboard.",
      hero_for_phone: "A Zhuyin (Bopomofo) keyboard. Type English without switching.",
      cta_mac: "Download for Mac",
      cta_ios: "Get it for iPhone",
      hero_meta_mac: "Mac: free, M-series chips only, macOS 14 or later.",
      hero_meta_ios: "iPhone: free, iOS 18 or later.",

      film_label: "Typing demo video",
      film_story: "Three sentences typed in a row, with no switch between Chinese and English: 晚上在家看 netflix, 我想吃 pizza 配可樂, 我快到了你先點. In the last one, ㄎ slips to its neighbour ㄑ, and nothing is deleted.",
      film_play: "Play video",
      film_pause: "Pause video",
      slip_note: "Hit {hit}, not {want}",

      type_label: "Ways to type",
      mix_title: "How many times would you switch keyboards for this?",
      mix_body: "“I’ll send you the Wi-Fi password on LINE.” Not once: just press Space on each side of the English.",
      mix_space: "Some sentences come out wrong, such as 晚上 7 點2位 (“7 pm, table for two”). Press Space once between the Chinese and the number, then try again.",
      slip_title: "Hit the key next door? Don’t delete it yet",
      slip_story: "Meant to press ㄒ, but hit ㄕ. Taipo still picked 可以改到下禮拜嗎.",
      slip_body: "“Can we move it to next week?” Taipo looks at the words around a slip before it picks.",
      slip_film: "Slip demo video",
      slip_film_story: "One wrong key, and it still types 我快到了你先點",
      tone_body: "“Almost there, go ahead and order.” Adding tones makes it more accurate.",

      voice_title: "Don’t feel like typing? Say it",
      voice_body: "Speak Mandarin with English mixed in.",
      voice_mac_say: "Hold Right Shift while you speak, then let go.",
      voice_ios_say: "Tap the microphone in the top row of the keyboard and start talking.",
      voice_setup: "Setting it up the first time",
      voice_mac: "Mac: in the Taipo app, turn on 按住右 Shift 說話，放開後自動轉文字 (hold Right Shift to speak, let go for text), then download the voice model (about 1.2 GB). A quick tap of Right Shift also starts recording; tap again to stop, or press Esc while recording to cancel.",
      voice_ios: "iPhone: download the voice model (about 940 MB) in the Taipo app, allow Full Access, tap the microphone in the top row of the keyboard, then allow the microphone when asked. By default the microphone stays on standby briefly after a recording; you can turn that off.",
      voice_link: "How long the microphone stays on standby, and how to turn that off",

      privacy_title: "What you type stays on your device",
      privacy_lead: "Neither typing nor voice is uploaded.",
      privacy_1: "Recordings are not saved.",
      privacy_2: "In password fields, Taipo does not remember your word choices.",
      privacy_3: "Typing on iPhone works without Allow Full Access. Only voice and the touch test need it.",
      privacy_4: "Taipo goes online to download the voice model and, on Mac, to check for or download updates.",
      privacy_source: "See the code on GitHub",
      privacy_policy: "Privacy policy",

      exact_title: "In a hurry, or answering a customer",
      exact_tone: "No tones",
      exact_reply: "To a customer",
      exact_who: "A name",
      exact_name: "Pick less common characters from the list. On Mac, press ↓ to look through it.",

      dl_title: "Free to download",
      dl_lead: "Typing and voice are free. What is free stays free.",
      mac_name: "Mac",
      mac_need: "v0.1.4. M-series chips only, macOS 14 or later.",
      mac_get: "Download for Mac (about 75.5 MB)",
      mac_basic: "Whole-sentence conversion on Mac needs macOS\u00a015 or later. Taipo installs on macOS\u00a014, but with basic conversion only.",
      mac_step1: "Open the .dmg and drag Taipo into Applications.",
      mac_step2: "Open Taipo, and it installs the keyboard for you. If you see “安裝 Taipo 輸入法” (Install), click it.",
      mac_step3: "Go to System Settings → Keyboard. Under Text Input, click Edit.",
      mac_step4: "Click +, choose Taipo under Traditional Chinese, then click Add.",
      mac_release: "About this version",
      mac_changelog: "Changelog",
      sha_title: "Verify your download",
      sha_how: "This file is notarized by Apple. To check it yourself, run this in Terminal:",
      sha_want: "You should see:",
      ios_name: "iPhone",
      ios_need: "Taipo 1.1. Requires iOS 18 or later.",
      ios_get: "Get it for iPhone",
      ios_step1: "Install Taipo from the App Store.",
      ios_step2: "Go to Settings → General → Keyboard → Keyboards → Add New Keyboard, and choose Taipo.",
      ios_step3: "While typing, hold the globe key and switch to Taipo.",
      ios_more: "More about Taipo for iPhone",

      how_title: "Common questions",
      arch_title: "How it picks words",
      arch_1: "Taipo uses a small language model that reads the whole run of keys, then writes the most likely sentence. The model comes with the app: about 48 MB on Mac, 30 MB on iPhone.",
      arch_2: "On Mac, typing and voice run separately, so trouble with voice is less likely to get in the way of typing.",
      arch_3: "You can type commands too. We tried npm, cli and bug, and they came out in English.",
      num_title: "How we ran the examples",
      num_1: "We chose these examples, so they do not show overall accuracy. The answers were run in advance: for the sentence with a slip, we swapped one right key for a key that touches it and recorded the first answer. Keys further away, missed keys, extra keys and more than one slip are not covered.",
      num_2: "All examples were run with the Mac version: the model from Taipo for Mac v0.1.4, a test program of the same version and an empty personal dictionary. Rankings in the released app may differ, and the iPhone app may pick other words.",
      num_3: "The videos shown on phones were recorded in the iPhone simulator, not on a real iPhone, and say nothing about how fast you can type.",
      q_memory: "Does it remember what I type?",
      a_memory_1: "On Mac, the words you pick are remembered on your own computer and move up the list. In password fields, Taipo does not remember your word choices. It also skips a lone run of letters and digits sent with Enter, in case it was a login.",
      a_memory_2: "In the Taipo app you can forget a word, stop it from being learned again, clear everything, or turn learning off.",
      q_network: "When does it go online?",
      a_network: "When you download the voice model, and when the Mac app checks for or downloads updates. It checks once a day by default and downloads a new version only when you choose to. You can turn off automatic checks in the Taipo app. Typing and voice recognition never need a connection.",
      q_open: "What is open, and what isn’t?",
      a_open: "The Mac and iPhone code is on GitHub under Apache-2.0. The typing model and how it was trained are not public, and that licence does not cover them.",
      build_title: "Build from source",
      build_need: "You need an M-series Mac, macOS 14 or later, and Xcode 26 (Swift 6.2). Check that your macOS can run that Xcode.",
      build_note: "A build of your own does not include the typing model. If you just want to use Taipo, the .dmg above is the one to get.",

      new_tab: " (opens in a new tab)",
      build_label: "Build commands",
      foot_line: "Say “Taipo” and you get “typo.”",
      foot_by: "Made independently by",
      foot_fonts: "Font licences"
    }
  };

  /* Only readers of English need to be told what the sentence means. */
  const calm = window.matchMedia("(prefers-reduced-motion: reduce)");
  const $ = (id) => document.getElementById(id);
  let lang = "zh";

  function say(key, values) {
    return I18N[lang][key].replace(/\{(\w+)\}/g, (_, name) => values[name]);
  }

  /* English text keeps each run of Chinese or Zhuyin whole, and tells screen readers what language it is. */
  function words(text) {
    return text.split(/([\u3000-\u30ff\u3100-\u312f\u4e00-\u9fff\u02c7\u02ca\u02cb\u02d9]+)/).filter(Boolean).map((part) => {
      if (!/[\u3100-\u312f\u4e00-\u9fff]/.test(part)) return part;
      return piece("zh", part, "zh-Hant-TW");
    });
  }

  function piece(name, text, language) {
    const span = document.createElement("span");
    span.className = name;
    if (language) span.lang = language;
    span.textContent = text;
    return span;
  }

  /* Chinese text breaks between words, never inside one: at "_", after a space and beside punctuation, but not where it would leave fewer than four
     characters on the last line, unless that makes a piece too long for a narrow phone. scripts/site/build.mjs does the same. */
  const breaks = (text) => text.replace(/([，。；：、？！」） ])(?=[^，。；：、？！」）\s_])/g, "$1_").replace(/([^「（\s_]{2})(?=[「（])/g, "$1_").replace(/([^_]*)_([^_]*)$/, (all, a, b) => (b.replace(/[^\w\u4e00-\u9fff]/g, "").length < 4 && (a + b).length < 9 ? a + b : all));
  const whole = (text) => /..\s*$/.test(text) && /[^\w.\s]/.test(text);

  function parts(text, prose) {
    if (text.includes("|")) return text.split("|").map((part) => {
      const phrase = piece("ph", "");
      phrase.append(...part.split("_").flatMap((word, i) => (i ? [document.createElement("wbr"), word] : [word])));
      return phrase;
    });
    if (lang === "en") return words(text);
    if (!prose) return [text]; /* a link or a button may lay its children out as a row, which drops the spaces */
    return breaks(text).split("_").flatMap((word) => (whole(word) ? [piece("whole", word.trimEnd()), word.slice(word.trimEnd().length)] : [word]));
  }

  function fill(el, text) {
    el.replaceChildren(...parts(text, el.matches("p, li")));
  }

  /* ---- the blue string: under the sentence, bent below the character where a key slipped, and its end stands up as the cursor ---- */
  const NS = "http://www.w3.org/2000/svg";
  const range = document.createRange();
  const cords = [...document.querySelectorAll(".strung")].map((box) => {
    const svg = document.createElementNS(NS, "svg"), path = document.createElementNS(NS, "path");
    svg.setAttribute("class", "cord");
    svg.setAttribute("aria-hidden", "true");
    svg.append(path);
    box.append(svg);
    return { box, path };
  });

  /* Every character of a sentence as it was drawn. */
  function letters(el) {
    const walk = document.createTreeWalker(el, NodeFilter.SHOW_TEXT), all = [];
    for (let n = walk.nextNode(); n; n = walk.nextNode()) for (let i = 0; i < n.length; i += 1) {
      range.setStart(n, i);
      range.setEnd(n, i + 1);
      all.push({ text: n.data[i], box: range.getBoundingClientRect() });
    }
    return all;
  }

  /* Where the sentence, the slip and the cursor are now. One em is the width of a Chinese character on the screen: a phone may draw
     letters larger than their computed size. */
  function measureCord(cord) {
    const from = cord.box.getBoundingClientRect(), all = letters(cord.box.querySelector(".said-text")), last = all[all.length - 1].box;
    const slip = cord.box.querySelector(".at"), note = cord.box.querySelector(".slip"), bar = cord.box.querySelector(".caret").getBoundingClientRect();
    const em = cord.em = all.find((c) => c.text > "\u3000").box.width, mid = (last.top + last.bottom) / 2 - from.top;
    cord.start = -from.left - 9; /* it comes in from the edge of the page */
    cord.y = mid + em * 0.82;
    cord.end = { x: (bar.left + bar.right) / 2 - from.left, top: mid - em * 0.5 };
    if (!slip) return;
    const at = slip.getBoundingClientRect(), wide = note.offsetWidth;
    cord.slip = (at.left + at.right) / 2 - from.left;
    note.style.transform = `translateX(${Math.round(Math.max(0, Math.min(cord.slip - wide / 2, from.width - wide)))}px)`;
    const lower = cord.y + em * 0.68 - (note.getBoundingClientRect().top - from.top); /* the note hangs under the bend */
    if (Math.abs(lower) > 1) note.style.marginTop = (parseFloat(getComputedStyle(note).marginTop) + lower).toFixed(1) + "px";
  }

  /* One cubic curve as points. */
  function curve(a, b, c, d) {
    return Array.from({ length: 28 }, (_, i) => {
      const t = (i + 1) / 28, s = 1 - t;
      return [0, 1].map((k) => s * s * s * a[k] + 3 * s * s * t * b[k] + 3 * s * t * t * c[k] + t * t * t * d[k]);
    });
  }

  function thread({ em, y, start, slip, end }) {
    const wide = em * 0.8, deep = em * 0.52, turn = em * 0.34, points = [[start, y]];
    if (slip !== undefined) {
      const a = [slip - wide, y], b = [slip, y + deep], c = [slip + wide, y];
      points.push(a, ...curve(a, [slip - wide * 0.45, y], [slip - wide * 0.5, y + deep], b), ...curve(b, [slip + wide * 0.5, y + deep], [slip + wide * 0.45, y], c));
    }
    const a = [end.x - turn, y], b = [end.x, y - turn];
    points.push(a, ...curve(a, [end.x - turn * 0.4, y], [end.x, y - turn * 0.4], b), [end.x, end.top]);
    return points;
  }

  function paintCord(cord) {
    cord.path.setAttribute("d", "M" + thread(cord).map((p) => p.map((v) => v.toFixed(1)).join(" ")).join("L"));
  }

  function drawCords() {
    cords.forEach((cord) => { measureCord(cord); paintCord(cord); });
  }

  /* Which key was hit instead of which. The only place on the page that shows Zhuyin. */
  function tellSlip(line, want, hit) {
    const key = (name, text) => piece("cell" + name, text, "zh-Hant-TW");
    line.replaceChildren(...say("slip_note", { want: "\n0\n", hit: "\n1\n" }).split("\n")
      .map((part) => (part === "0" ? key("", want) : part === "1" ? key(" is-slip", hit) : part)));
  }

  /* ---- the films ----
     Each plays by itself, without sound, only while it is on the screen. It does not when the visitor asked for less motion or to save data: then the picture
     stays, nothing is loaded, and the button still plays it. A browser that refuses (a phone that saves power) leaves the picture and the button.
     When the file does not load, the picture stays and the button goes. */
  const quietly = () => calm.matches || !!(navigator.connection && navigator.connection.saveData);

  /* The films of one place, the Mac film and the iPhone film, share what the visitor chose: only one of them shows, and turning the phone or making the
     window wider changes which one. */
  function buildFilms(films) {
    let wanted = !quietly(), stopped = false; /* stopped: by the visitor, who alone may start it again */
    const all = films.map((film) => buildFilm(film, { wanted: () => wanted, refuse: () => { wanted = false; show(); }, press: () => { wanted = !wanted; stopped = !wanted; show(); } }));
    const show = () => all.forEach((run) => run());
    calm.addEventListener("change", () => {
      wanted = !stopped && !quietly();
      if (!wanted) films.forEach((film) => film.classList.remove("has-picture"));
      show();
    });
  }

  function buildFilm(film, { wanted, refuse, press }) {
    const video = film.querySelector("video"), word = film.querySelector(".film-word"), files = [...video.querySelectorAll("source")], failed = new Set();
    let near = false;
    const name = () => {
      const key = wanted() ? "film_pause" : "film_play";
      film.classList.toggle("is-on", wanted());
      word.dataset.i18n = key;
      fill(word, I18N[lang][key]);
    };
    const run = () => {
      name();
      if (!wanted() || !near) { video.pause(); return; }
      video.play().catch((e) => { if (e.name === "NotAllowedError") refuse(); }); /* any other reason: stopped on purpose, or the file is broken, see "error" */
    };
    const broken = () => film.classList.toggle("is-broken", files.every((file) => failed.has(file)));
    video.controls = false;
    video.muted = true;
    video.addEventListener("playing", () => film.classList.add("has-picture"));
    /* The browser goes to the next file by itself when it cannot open one. A file that breaks later is an error of the video: then the next one is ours to
       load. The button goes only when no file is left. */
    files.forEach((file) => file.addEventListener("error", () => { failed.add(file); broken(); }));
    video.addEventListener("error", () => {
      const now = files.find((file) => file.src === video.currentSrc);
      if (now) { failed.add(now); now.remove(); }
      broken();
      if (film.matches(".is-broken")) return;
      film.classList.remove("has-picture");
      video.load();
      run();
    });
    film.querySelector(".film-button").addEventListener("click", () => { near = true; press(); });
    new IntersectionObserver((seen) => { near = seen[seen.length - 1].isIntersecting; run(); }, { threshold: 0.25 }).observe(video);
    return run;
  }

  /* A phone may draw text larger than the style sheet asks for, and not by the same amount everywhere. So measure what was drawn against
     what is visible, and make the title and the examples smaller until each phrase fits on one line, and the headings until each word does. Body text is left alone. */
  const taken = (el) => Number(getComputedStyle(el).getPropertyValue("--room")) || 1; /* how much of the width the text may take: styles.css leaves the rest empty on phones */
  const drawn = (el) => { range.selectNodeContents(el); return range.getBoundingClientRect().width; };
  /* Headings may break between words but not inside one. A word that is already broken still adds up to its full width. */
  const across = () => [...range.getClientRects()].reduce((sum, r) => sum + r.width, 0);
  const longest = (el) => {
    const walk = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
    let most = 0;
    for (let n = walk.nextNode(); n; n = walk.nextNode()) for (const word of n.data.matchAll(/\S+/g)) {
      range.setStart(n, word.index);
      range.setEnd(n, word.index + word[0].length);
      most = Math.max(most, across());
    }
    return most;
  };
  /* How large the letters were drawn, whatever the style sheet says: the first word against the same word at 100 px. */
  const pen = document.createElement("canvas").getContext("2d");
  const tall = (el) => {
    const walk = document.createTreeWalker(el, NodeFilter.SHOW_TEXT), css = getComputedStyle(el);
    let n = walk.nextNode();
    while (!/[\p{L}\p{N}]/u.test(n.data)) n = walk.nextNode();
    const word = n.data.match(/[\p{L}\p{N}]+/u); /* no punctuation: English sets it narrower than the font does by itself */
    range.setStart(n, word.index);
    range.setEnd(n, word.index + word[0].length);
    pen.font = `${css.fontWeight} 100px ${css.fontFamily}`;
    return across() / (pen.measureText(word[0]).width / 100 + word[0].length * (parseFloat(css.letterSpacing) || 0) / parseFloat(css.fontSize));
  };
  /* WebKit draws small letters at whole widths, so a short word may measure 3% too wide or too narrow. Text that may grow again after each
     measurement never comes to rest. So the sizes start again from the full size when the window, the text size, the font or the language is new, and otherwise only shrink. */
  let fitted = "", fresh = true;
  function shrink(el, parts, room, wide = drawn, limit = () => Infinity) {
    let fit = Number(el.style.getPropertyValue("--fit")) || 1;
    for (let turn = 0; turn < 5; turn += 1) {
      const share = Math.min(room() / Math.max(...parts.map(wide)), limit());
      if (!Number.isFinite(share) || (fit === 1 && share > 0.996)) return;
      const next = Math.min(1, fit * share * 0.99);
      if (Math.abs(next / fit - 1) < 0.008 || (next > fit && !fresh)) return;
      fit = next;
      el.style.setProperty("--fit", fit.toFixed(3));
    }
  }
  function fitLines() {
    const seen = (q) => [...document.querySelectorAll(q)].find((el) => el.getClientRects().length); /* phones have a title and a text of their own */
    const top = seen("h1"), head = document.querySelector("h2"), text = seen(".hero-for");
    const now = [document.documentElement.clientWidth, text ? text.getBoundingClientRect().height : 0, lang].join(" ");
    fresh = now !== fitted;
    fitted = now;
    if (fresh) document.querySelectorAll("[style*=--fit]").forEach((el) => el.style.removeProperty("--fit"));
    document.querySelectorAll(".hero-title, main h2, .said, .fix-text").forEach((el) => { /* in the order of the page, so the title comes first */
      if (!el.getClientRects().length) return;
      if (el.matches("h2")) { shrink(el, [el], () => el.clientWidth, longest, () => 0.82 * tall(top) / tall(el)); return; } /* a phone enlarges a heading until it is as large as the title, which has to fit its line */
      const phrases = [...el.querySelectorAll(".ph")], room = () => Math.min(el.clientWidth, document.documentElement.clientWidth - el.getBoundingClientRect().left - 16) * taken(el);
      /* A phone may enlarge an example more than a heading. An example stays under 84% of a heading, as drawn. */
      const title = el.matches(".hero-title");
      /* Two lines, unless they would have to be hardly larger than the text: then the title may break between words, too. A broken phrase still adds up to its full width. */
      const whole = (ph) => { range.selectNodeContents(ph); return across(); }, english = document.documentElement.dataset.lang === "en" && !el.matches(".on-narrow"); /* the English title for phones is short: two lines, like the Chinese one */
      if (title) {
        el.classList.toggle("is-long", tall(el) * 0.85 * text.clientWidth < 1.6 * tall(text) * (english ? longest(el) : Math.max(...phrases.map(whole))));
      }
      const wide = title && (el.matches(".is-long") || english) ? longest : drawn;
      shrink(el, phrases.length ? phrases : [el], room, wide, title ? undefined : () => 0.84 * tall(head) / tall(el));
    });
    drawCords();
  }
  const resized = new ResizeObserver(() => requestAnimationFrame(fitLines));
  [document.documentElement, ...document.querySelectorAll(".hero-title, .hero-for, .strung")].forEach((el) => resized.observe(el));
  document.fonts.ready.then(() => { fitted = ""; fitLines(); });

  /* ---- language ---- */
  function applyLanguage(next) {
    lang = next === "en" ? "en" : "zh";
    const root = document.documentElement;
    root.lang = lang === "en" ? "en" : "zh-Hant-TW";
    root.dataset.lang = lang;
    document.title = I18N[lang].page_title;
    document.querySelectorAll("[data-i18n]").forEach((el) => fill(el, I18N[lang][el.dataset.i18n]));
    document.querySelectorAll("[data-i18n-label]").forEach((el) => el.setAttribute("aria-label", I18N[lang][el.dataset.i18nLabel]));
    document.querySelectorAll("[data-set-lang]").forEach((b) => b.setAttribute("aria-pressed", String(b.dataset.setLang === lang)));
    document.querySelectorAll('a[href^="/privacy"]').forEach((a) => {
      const part = a.dataset.part ? "#" + a.dataset.part + (lang === "en" ? "-en" : "") : "";
      a.setAttribute("href", (lang === "en" ? "/privacy/?lang=en" : "/privacy") + part);
    });
    document.querySelectorAll('a[href*="/ios/"]').forEach((a) => a.setAttribute("href", a.getAttribute("href").split("?")[0] + (lang === "en" ? "?lang=en" : ""))); /* the single file has the whole address */
    document.querySelectorAll("[data-hit]").forEach((el) => tellSlip(el, el.dataset.want, el.dataset.hit));
    fitLines();
  }

  function chooseLanguage(next) {
    applyLanguage(next);
    const url = new URL(location.href);
    if (lang === "en") url.searchParams.set("lang", "en"); else url.searchParams.delete("lang");
    try { history.replaceState(null, "", url); } catch { /* a page opened from a file may not change its address */ }
    if (!document.activeElement.offsetParent) document.querySelector('[data-set-lang][aria-pressed="false"]').focus({ preventScroll: true }); /* on phones only the other language has a button */
  }

  /* A link to #metrics and friends opens the fold it points at. */
  function openTarget() {
    const el = location.hash.length > 1 && document.getElementById(decodeURIComponent(location.hash.slice(1)));
    if (el && el.tagName === "DETAILS") { el.open = true; el.scrollIntoView(); }
  }

  new Set([...document.querySelectorAll(".film")].map((film) => film.parentElement)).forEach((place) => buildFilms([...place.querySelectorAll(".film")]));
  applyLanguage(new URLSearchParams(location.search).get("lang"));
  document.querySelectorAll("[data-set-lang]").forEach((b) => b.addEventListener("click", () => chooseLanguage(b.dataset.setLang)));
  window.addEventListener("hashchange", openTarget);
  document.addEventListener("click", (e) => { /* the same link again: the address does not change, the fold may be closed */
    const a = e.target.closest("a");
    if (a && a.hash && a.hash === location.hash) setTimeout(openTarget);
  });
  openTarget();
})();
