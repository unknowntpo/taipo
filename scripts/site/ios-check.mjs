#!/usr/bin/env node
/* iPhone 頁的瀏覽器檢查。Chromium 和 WebKit 都跑。這不是真的 iPhone。
     PLAYWRIGHT=… CHROME=… WEBKIT=… node <這支程式> [--file 單檔.html] [--words 清單.txt] [--only layout,other] [--grep 名稱] [--broken [--case 名稱]]
   版面：320 到 1440、中英文、字放大到 200%。標題：375 到 440 寬，內文和標題各放大不同倍數。
   內文：一個詞不從中間拆開，標點不在行首，最後一行不只剩兩三個字；標題比內文大、比內文粗，後面沒有句號。
   打字：主標題和每個小標題各打一次，同時只有一個游標，版面不移動，朗讀讀得到完整文字；藍線等標題打完才往下畫。
         快速捲過、按 End、跳到段落、切換語言、離開分頁、減少動態、程式出錯或沒載到，標題都要完整。
   載入（load）：ios.js 正常、慢、過了時間上限才到、沒載到、拋錯、別的檔案失敗，乘上四種切換語言的方式。
   打字的時間（timing）：一次只開一頁，等其他項目跑完才開始，印出每一句的開始、結束和最長的影格間隔。兩個引擎不要同時跑這一項。
   沒有 JavaScript：320 到 440 寬、中英文、放大到 2 倍，標題和內文都不拆字、不超出畫面、不重疊。
   另外查對比、藍線的形狀、用詞、Tab 順序。
   只設 CHROME 或只設 WEBKIT，就只跑那一個引擎；兩個可以分開同時跑。
   --grep 只跑名稱符合的單項，一次開兩頁，機器忙的時候用。例：--grep "text 420|words"
   --broken 把頁面逐一改壞，每一種都要被抓到。可以加 --only 或 --case 名稱，分成幾批跑。流量統計一律攔下。 */
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
const HERE = path.dirname(fileURLToPath(import.meta.url)), IOS = path.join(HERE, "../../site/ios");
/* 首頁共用的圖和字型授權在 repo 的 site/。往上找到有 Package.swift 的那一層 */
const repo = (dir) => (fs.existsSync(path.join(dir, "Package.swift")) ? dir : path.dirname(dir) === dir ? (() => { throw new Error("找不到 Package.swift"); })() : repo(path.dirname(dir)));
const SITE = path.join(repo(HERE), "site"), has = (name) => process.argv.includes(name), arg = (name) => process.argv[process.argv.indexOf(name) + 1];
const { chromium, webkit } = await import(process.env.PLAYWRIGHT || "playwright-core");
const TYPES = { ".html": "text/html; charset=utf-8", ".js": "text/javascript", ".css": "text/css", ".svg": "image/svg+xml", ".png": "image/png", ".woff2": "font/woff2" };
const server = http.createServer((q, s) => {
  let p = decodeURIComponent(new URL(q.url, "http://x").pathname); if (p.endsWith("/")) p += "index.html";
  const n = path.normalize(p), f = n.startsWith("/ios/") ? path.join(IOS, n.slice(5)) : path.join(SITE, n);
  if (!(f.startsWith(SITE) || f.startsWith(IOS)) || !fs.existsSync(f)) { s.writeHead(404); s.end(); return; }
  s.writeHead(200, { "content-type": TYPES[path.extname(f)] || "text/plain" }); s.end(fs.readFileSync(f));
});
await new Promise((go) => server.listen(0, "127.0.0.1", go));
const single = has("--file") ? pathToFileURL(path.resolve(arg("--file"))).href : "";
const PAGE = single || `http://127.0.0.1:${server.address().port}/ios/`;
/* 不能出現的詞：誇大、量不到的承諾、中文裡不自然的英文 */
const WORDS = ["最強", "第一名", "不記錄", "零記錄", "完全不處理", "never recorded", "有人回報", "種按法", "選錯", "都會對", "一定會", "保證", "come out wrong", "always right", "guarantee", ...(has("--words") ? fs.readFileSync(arg("--words"), "utf8").split("\n").filter(Boolean) : [])];
const LOAN = ["party", "happy hour", "cafe", "cancel", "yoga", "book", "call", "hold", "order"]; /* 中文頁不夾這些英文 */
const later = (ms) => new Promise((go) => setTimeout(go, ms));

/* ---- 在頁面裡執行 ---- */
/* 比對字的方框，不看頁面寬度。和首頁的 check.mjs 相同 */
function measure() {
  const out = { overlap: [], outside: [], window: [], split: [], scroll: 0 };
  const root = document.documentElement;
  out.scroll = root.scrollWidth - root.clientWidth;
  const boxes = [];
  const walk = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  for (let n = walk.nextNode(); n; n = walk.nextNode()) {
    const el = n.parentElement;
    if (!n.data.trim() || el.closest("script, style, noscript, svg, .sr, .skip-link, .typed, details:not([open]) > :not(summary)")) continue;
    const style = getComputedStyle(el), size = parseFloat(style.fontSize);
    if (style.visibility === "hidden" || style.display === "none") continue;
    const range = document.createRange();
    range.selectNodeContents(n);
    for (const r of range.getClientRects()) {
      if (r.width < 1 || r.height < 1) continue;
      const mid = r.top + r.height / 2, pre = el.closest("pre"); // a <pre> scrolls, what is past its edge is not on the page
      const box = { n, el, text: n.data.trim().slice(0, 14), left: r.left, right: pre ? Math.min(r.right, pre.getBoundingClientRect().right) : r.right, top: mid - size * 0.44, low: mid + size * 0.44 };
      boxes.push(box);
      const holder = el.closest(".cell, .button");
      if (holder) {
        const h = holder.getBoundingClientRect();
        if (box.left < h.left - 1 || box.right > h.right + 1 || box.top < h.top - 2 || box.low > h.bottom + 2) out.outside.push(box.text);
      }
      if (!el.closest("pre") && (box.left < -1 || box.right > root.clientWidth + 1)) out.window.push(box.text);
    }
    for (const m of n.data.matchAll(/[A-Za-z]+’[a-z]+/g)) {
      const tops = [...m[0]].map((_, i) => { range.setStart(n, m.index + i); range.setEnd(n, m.index + i + 1); return range.getBoundingClientRect().top; });
      if (Math.max(...tops) - Math.min(...tops) > 4) out.split.push(m[0]);
    }
  }
  boxes.sort((a, b) => a.top - b.top);
  boxes.forEach((a, i) => {
    for (let j = i + 1; j < boxes.length && boxes[j].top < a.low - 2; j += 1) {
      const b = boxes[j];
      if (Math.min(a.right, b.right) - Math.max(a.left, b.left) > 2 && Math.min(a.low, b.low) - b.top > 2) out.overlap.push([a.text, b.text]);
    }
  });
  return out;
}
/* 每段文字和它後面實際的底色比對比，大字小字都要 4.5 */
function contrast() {
  const rgb = (s) => (s.match(/[\d.]+/g) || []).map(Number);
  const lum = ([r, g, b]) => [r, g, b].map((v) => { v /= 255; return v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4; }).reduce((a, v, i) => a + v * [0.2126, 0.7152, 0.0722][i], 0);
  const low = new Map(), walk = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  let least = 99;
  for (let n = walk.nextNode(); n; n = walk.nextNode()) {
    const e = n.parentElement;
    if (!n.data.trim() || e.closest("script,style,noscript,svg") || !e.getClientRects().length) continue;
    let b = e, bg = [255, 255, 255];
    for (; b; b = b.parentElement) { const c = rgb(getComputedStyle(b).backgroundColor); if (c.length === 3 || c[3] === 1) { bg = c; break; } }
    const s = getComputedStyle(e);
    const [a, c] = [lum(rgb(s.color)), lum(bg)].sort((x, y) => y - x), ratio = (a + 0.05) / (c + 0.05);
    least = Math.min(least, ratio);
    if (ratio < 4.5) low.set(n.data.trim().slice(0, 14), ratio.toFixed(2));
  }
  return { low: [...low], least: +least.toFixed(2) };
}
/* 標題。中文是品牌口號，兩行；每個標題的詞都不拆開，也不超出畫面 */
function first() {
  const range = document.createRange(), wrong = [], h1 = document.querySelector("h1"), seen = (e) => e.getClientRects().length, wide = document.documentElement.clientWidth;
  const rows = (n, from, to) => { range.setStart(n, from); range.setEnd(n, to); return [...range.getClientRects()].filter((r) => r.width > 1).map((r) => Math.round(r.top)).filter((t, i, all) => all.findIndex((x) => Math.abs(x - t) < 4) === i).length; };
  const parts = [...h1.querySelectorAll(".full .ph")].filter(seen);
  Object.entries({ zh: ["中英一起打，", "手滑不用改"], en: ["Two languages, one iPhone keyboard.", "Slip? Keep typing."] }).forEach(([lang, want]) => {
    const part = h1.querySelector(".full .lang-" + lang), got = [...part.querySelectorAll(".ph")].map((p) => p.textContent);
    if (seen(part) && got.join("|") !== want.join("|")) wrong.push("title phrases are not the slogan: " + got.join("|"));
  });
  if (!parts.length) wrong.push("title is not on the page");
  parts.forEach((p) => {
    range.selectNodeContents(p); const drawn = [...range.getClientRects()].filter((r) => r.width);
    if (Math.max(...drawn.map((r) => r.top)) - Math.min(...drawn.map((r) => r.top)) > parseFloat(getComputedStyle(p).lineHeight) * 0.5) wrong.push("title phrase on two lines: " + p.textContent);
    if (Math.max(...drawn.map((r) => r.right)) > wide - 8) wrong.push("title past the edge: " + p.textContent);
  });
  document.querySelectorAll("h1 .full, h2 .full").forEach((h) => {
    const walk = document.createTreeWalker(h, NodeFilter.SHOW_TEXT), name = h.closest("h1, h2").localName;
    for (let n = walk.nextNode(); n; n = walk.nextNode()) if (seen(n.parentElement)) for (const m of n.data.matchAll(/\S+/g)) if (rows(n, m.index, m.index + m[0].length) > 1) wrong.push("word split: " + name + " " + m[0]);
    range.selectNodeContents(h); if ([...range.getClientRects()].some((r) => r.right > wide - 8)) wrong.push("heading past the edge: " + name + " " + h.innerText.slice(0, 12));
  });
  const said = document.querySelector("#mix .said").getBoundingClientRect();
  if (said.bottom > innerHeight) wrong.push("first sentence below the first screen: " + Math.round(said.bottom) + " > " + innerHeight);
  const size = (q) => parseFloat(getComputedStyle(document.querySelector(q)).fontSize);
  return { wrong, sizes: [size(".open > p"), size("#mix p"), size("h1"), size(".run")], scroll: document.documentElement.scrollWidth - wide };
}
/* 藍線：從頁面左邊進來，在每一句下面橫過，不穿過任何字和圖，彎在手滑的那個字下面，尾端站成游標 */
function string() {
  const wrong = [], main = document.querySelector("main").getBoundingClientRect(), paths = document.querySelectorAll(".cord path"), path = paths[0], wide = document.documentElement.clientWidth;
  if (paths.length !== 1 || !path.getAttribute("d")) return ["no string"];
  const total = path.getTotalLength(), pts = Array.from({ length: Math.ceil(total / 3) + 1 }, (_, i) => path.getPointAtLength(Math.min(total, i * 3))).map((p) => ({ x: p.x + main.left, y: p.y + main.top }));
  if (pts[0].x > 0) wrong.push("does not come from the edge");
  if (pts.some((p) => p.x > wide - 2)) wrong.push("string past the edge");
  const range = document.createRange(), walk = document.createTreeWalker(document.querySelector("main"), NodeFilter.SHOW_TEXT), boxes = [...document.images].filter((i) => !i.closest("details:not([open])")).map((i) => ({ r: i.getBoundingClientRect(), name: "picture" }));
  for (let n = walk.nextNode(); n; n = walk.nextNode()) {
    const e = n.parentElement;
    if (!n.data.trim() || e.closest(".typed, .sr, details:not([open]) > :not(summary)")) continue;
    range.selectNodeContents(n);
    const size = parseFloat(getComputedStyle(e).fontSize);
    for (const b of range.getClientRects()) { const mid = (b.top + b.bottom) / 2; if (b.width) boxes.push({ r: { left: b.left, right: b.right, top: mid - size * 0.46, bottom: mid + size * 0.46 }, name: n.data.trim().slice(0, 10) }); }
  }
  const hit = boxes.find(({ r }) => r.right > r.left && pts.some((p) => p.x > r.left && p.x < r.right && p.y > r.top && p.y < r.bottom));
  if (hit) wrong.push("runs through the letters: " + hit.name);
  const said = [...document.querySelectorAll(".said")];
  said.forEach((s, i) => {
    const b = s.getBoundingClientRect(), em = parseFloat(getComputedStyle(s).fontSize), name = s.textContent.slice(0, 8);
    const under = pts.filter((p) => p.y > b.bottom && p.y < b.bottom + em && p.x >= b.left - 6 && p.x <= b.right + 6), xs = under.map((p) => p.x);
    if (!under.length || Math.min(...xs) > b.left + 6 || Math.max(...xs) < b.right - 6) { wrong.push("not under the sentence: " + name); return; }
    const base = Math.min(...under.map((p) => p.y)), deep = under.reduce((a, c) => (c.y > a.y ? c : a)), bent = deep.y - base > em * 0.3, at = s.querySelector(".at"), key = at && at.getBoundingClientRect();
    const want = key && b.bottom - key.bottom < em * 0.7;
    if (want ? !bent || Math.abs(deep.x - (key.left + key.right) / 2) > em * 0.2 : bent) wrong.push("bend in the wrong place: " + name);
    if (i === said.length - 1) { const end = pts.at(-1); if (end.x < b.right || end.x > b.right + em || end.y > b.bottom - em * 0.9) wrong.push("ends in the wrong place"); }
  });
  return wrong;
}
/* 內文每一行的字，照畫出來的位置分行 */
function lines() {
  const range = document.createRange(), edge = document.documentElement.clientWidth;
  return [...document.querySelectorAll(":is(p, li, a, summary) > .lang-zh")].filter((e) => e.getClientRects().length && !e.closest(".sr, .button, .nav, .skip-link")).map((e) => {
    const walk = document.createTreeWalker(e, NodeFilter.SHOW_TEXT), rows = [""];
    let top = null, right = 0;
    for (let n = walk.nextNode(); n; n = walk.nextNode()) for (let i = 0; i < n.length; i += 1) {
      range.setStart(n, i); range.setEnd(n, i + 1);
      const box = [...range.getClientRects()].pop();
      if (box && box.width && n.data[i].trim()) { if (top !== null && box.top > top + box.height * 0.6) rows.push(""); top = box.top; right = Math.max(right, box.right); }
      rows[rows.length - 1] += n.data[i];
    }
    return { rows, out: right > edge - 12 };
  });
}
/* 主標題、小標題、內文的大小（照畫出來的字寬算）、粗細 */
function ranks() {
  const range = document.createRange();
  const look = (e) => { const n = document.createTreeWalker(e, NodeFilter.SHOW_TEXT, (t) => (/[\u4e00-\u9fff]{2}/.test(t.data) && t.parentElement.getClientRects().length ? 1 : 3)).nextNode(), i = n.data.search(/[\u4e00-\u9fff]{2}/), s = getComputedStyle(n.parentElement); range.setStart(n, i); range.setEnd(n, i + 1); return { text: e.innerText.trim(), size: range.getBoundingClientRect().width, weight: +s.fontWeight }; };
  return { title: look(document.querySelector("h1 .full")), heads: [...document.querySelectorAll("h2 .full")].map(look), body: [...document.querySelectorAll(".notes p:not(.gloss, .end), .notes li")].filter((e) => e.getClientRects().length && /[\u4e00-\u9fff]{2}/.test(e.innerText)).map(look) };
}
const dictionary = new Intl.Segmenter("zh-Hant-TW", { granularity: "word" });
/* 打字的紀錄。每一格畫面記一次：誰在打、打到哪裡、幾個游標、藍線多長、版面有沒有移動 */
function record() {
  const log = window.typingLog = { runs: [], most: [0, 0], moved: new Set(), wrong: new Set() };
  const all = (q) => [...document.querySelectorAll(q)];
  const look = () => {
    requestAnimationFrame(look);
    /* 還沒開始打字：主標題不可先出現，句子下面也不可先出現一般的底線 */
    const h1 = document.querySelector("h1 .full");
    if (h1 && !log.runs.length && !document.querySelector(".typed") && (getComputedStyle(h1).opacity !== "0" || all(".said").some((e) => getComputedStyle(e).textDecorationLine !== "none"))) log.flash = Math.round(performance.now());
    const main = document.querySelector("main"), path = document.querySelector(".cord path");
    if (document.readyState !== "complete" || document.fonts.status !== "loaded" || !path.getAttribute("d")) return;
    const now = performance.now(), layers = all(".typed"), carets = all(".typed-caret"), heads = [document.querySelector("h1"), ...all(".said")];
    log.most = [Math.max(log.most[0], layers.length), Math.max(log.most[1], carets.length)];
    const top = main.getBoundingClientRect(), drawn = path.style.visibility === "hidden" ? 0 : path.getTotalLength() - parseFloat(path.style.strokeDashoffset || 0);
    const places = all("main, main :not(.typed, .typed *, .typed-caret, .cord, .cord *, wbr)").map((e) => { const r = e.getBoundingClientRect(); return [e, r.left, r.top - top.top, r.width, r.height]; });
    log.first ||= places;
    if (!log.frozen) places.forEach(([e, ...at], i) => { if (e !== log.first[i][0] || at[2] && at.some((v, k) => Math.abs(v - log.first[i][k + 1]) > 1)) log.moved.add(e.className || e.localName); });
    if (log.drawn > drawn + 2 && !log.frozen) log.wrong.add("string goes back");
    log.drawn = drawn;
    heads.forEach((h, i) => { /* 一句打完以前，藍線最多到這一句的下面 */
      const full = h.querySelector(".full"), hidden = getComputedStyle(full).opacity !== "1", y = (h.getBoundingClientRect().bottom - top.top);
      if (hidden && drawn && (i === 0 || path.getPointAtLength(drawn).y > y + parseFloat(getComputedStyle(h).fontSize) * 1.1)) log.wrong.add("string is ahead of heading " + i);
    });
    const at = layers.length ? heads.findIndex((h) => h.contains(layers[0])) : -1, run = log.runs.at(-1);
    if (at < 0) { if (run && !run.end) run.end = now; return; }
    if (!run || run.i !== at || run.end) { if (run && !run.end) run.end = now; log.runs.push({ i: at, start: now, texts: [] }); }
    const typed = layers[0].cloneNode(true); typed.querySelectorAll(".rest").forEach((e) => e.remove()); /* 空白不算 */
    const texts = log.runs.at(-1).texts, words = typed.textContent.replace(/\s/g, ""), whole = layers[0].textContent.replace(/\s/g, ""), { fontSize } = getComputedStyle(heads[at]);
    if (texts.at(-1) !== words) texts.push(words);
    /* holdTitle：主標題打出兩個字就停住畫面，等 goOn()。沒停住的話，機器忙時還沒讀就打完，看不出打出來的字有沒有被朗讀 */
    if (window.holdTitle && !window.goOn && at === 0 && texts.length > 2) {
      /* 放開後仍用同一個函式：Playwright 可能在停住時才記下它，換掉的話，Playwright 就一直等不到下一格 */
      const real = window.requestAnimationFrame, held = []; let on = false;
      window.requestAnimationFrame = (f) => (on ? real(f) : held.push(f));
      window.goOn = () => { on = true; held.forEach((f) => real(f)); };
    }
    if (at === 0 && !log.early) { const a = document.querySelector(".open a"), r = a.getBoundingClientRect(); log.early = { link: a.contains(document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2)), faint: all(".open p, .under, .notes, .pics, .notes *").filter((e) => getComputedStyle(e).opacity !== "1").length }; }
    if (!whole.startsWith(words) || words.length < (texts.at(-2) || "").length) log.wrong.add("typed text is not the beginning of the heading: " + words);
    /* 疊上去的字和真正的字在同一個位置 */
    const box = (e) => { const r = document.createRange(); r.selectNodeContents(e); return r.getBoundingClientRect(); }, a = box(layers[0]), b = box(heads[at].querySelector(".full"));
    if (Math.abs(a.left - b.left) > 1.5 || Math.abs(a.top - b.top) > 1.5 || Math.abs(a.height - b.height) > 2) log.wrong.add("typed letters are not over the heading " + at);
    const caret = carets[0]?.getBoundingClientRect(); if (!caret || caret.height < parseFloat(fontSize) || caret.width < 2 || getComputedStyle(carets[0]).backgroundColor !== getComputedStyle(path).stroke) log.wrong.add("cursor does not look like the end of the string");
  };
  requestAnimationFrame(look);
}
/* 打字的時間。只在字改變時記，不量版面，免得檢查自己拖慢網頁 */
function clock() {
  const log = window.typingClock = { runs: [], frames: [] };
  let last = 0; const beat = () => { const now = performance.now(); if (last) log.frames.push([last, now - last]); last = now; requestAnimationFrame(beat); }; requestAnimationFrame(beat);
  new MutationObserver((all) => {
    const now = performance.now(), run = log.runs.at(-1);
    const added = all.some((m) => [...m.addedNodes].some((n) => n.className === "typed")), removed = all.some((m) => [...m.removedNodes].some((n) => n.className === "typed"));
    if (run && !run.end && !removed && !added) run.steps += 1;
    if (removed && run && !run.end) run.end = now;
    if (added) log.runs.push({ i: [document.querySelector("h1"), ...document.querySelectorAll(".said")].findIndex((h) => h.querySelector(".typed")), start: now, steps: 0 });
  }).observe(document, { childList: true, subtree: true, characterData: true });
}
const times = () => window.typingClock.runs.map((r) => ({ i: r.i, start: Math.round(r.start), end: Math.round(r.end || Infinity), ms: Math.round((r.end || Infinity) - r.start), steps: r.steps, gap: Math.round(Math.max(0, ...window.typingClock.frames.filter(([t]) => t >= r.start - 20 && t <= r.end).map(([, g]) => g))) }));
const report = () => ({ flash: window.typingLog.flash, most: window.typingLog.most, moved: [...window.typingLog.moved], wrong: [...window.typingLog.wrong], runs: window.typingLog.runs.map((r) => ({ i: r.i, ms: Math.round((r.end || Infinity) - r.start), steps: r.texts.length, start: r.start })) });
/* 每個標題完整、看得見，而且沒有字疊在上面 */
const blanks = () => [document.querySelector("h1"), ...document.querySelectorAll(".said")].flatMap((h, i) => { const f = h.querySelector(".full"), s = getComputedStyle(f); return s.opacity === "1" && s.visibility === "visible" && f.getClientRects().length && f.innerText.trim() && !h.querySelector(".typed") ? [] : [i]; });
/* 用每秒 speed 像素捲到底或捲回頂 */
const roll = ([speed, down]) => new Promise((done) => { let last = performance.now(), y = scrollY; const go = () => { const now = performance.now(), dt = Math.min(40, now - last); last = now; y += (down ? 1 : -1) * speed * dt / 1000; scrollTo({ top: y, behavior: "instant" }); if (down ? scrollY + innerHeight >= document.documentElement.scrollHeight - 1 : scrollY <= 0) done(); else requestAnimationFrame(go); }; requestAnimationFrame(go); });
const HEADS = { zh: ["中英一起打，手滑不用改", "請問 wifi 密碼多少", "我快到了你先點", "今天天氣真好", "手上拿著東西，就用說的", "你打的字，留在 iPhone 裡", "裝好，加進鍵盤就能打"], en: ["Two languages, one iPhone keyboard. Slip? Keep typing.", "請問 wifi 密碼多少", "我快到了你先點", "今天天氣真好", "Hands full? Say it", "What you type stays on your iPhone", "Install it, add the keyboard, type"] };
/* 標題的數量只看 HEADS：LAST 是最後一個的編號，ORDER 是照順序各一次 */
const LAST = HEADS.zh.length - 1, ORDER = HEADS.zh.map((_, i) => i).join("");
/* 朗讀軟體讀到的標題 */
const spoken = async (page) => [...(await page.locator("main").ariaSnapshot()).matchAll(/heading "([^"]*)"/g)].map((m) => m[1].replace(/\s+/g, " ").replace(/， /g, "，").trim());

/* ---- 一次造訪。bent = [內文倍數, 標題倍數]：手機把字畫得比樣式要求的大，而且兩種字的倍數不同 ---- */
const results = [], waiting = [];
const POOL = has("--grep") ? 2 : 8;
let free = POOL;
async function visit(name, browser, { size = [390, 844], calm = true, script = true, lang = "zh", scale = 1, bent, broken, init, hash = "", quiet, slow, extra = "", old } = {}, work, early) {
  if (broken?.[3] && !broken[3].test(name)) return []; /* 改壞時只跑看得出問題的情況 */
  if (has("--grep") && !new RegExp(arg("--grep")).test(name)) return [];
  if (free > 0) free -= 1; else await new Promise((go) => waiting.push(go));
  const context = await browser.newContext({ viewport: { width: size[0], height: size[1] }, reducedMotion: calm ? "reduce" : "no-preference", javaScriptEnabled: script });
  const wrong = [], page = await context.newPage(), is = (what, ok, detail) => { if (!ok) wrong.push(what + (detail === undefined ? "" : " " + JSON.stringify(detail))); };
  page.setDefaultTimeout(10000);
  if (slow > 5000) page.setDefaultNavigationTimeout(30000); /* ios.js 9 秒才到，頁面要更久才算載完。只放寬開頁和重新整理，檢查的項目不變 */
  await context.route(/cloudflareinsights/, (r) => r.fulfill({ contentType: "text/javascript", body: "" }));
  /* 標題（h1 和 .run）用標題的倍數，其他的字用內文的倍數 */
  const bend = (css) => (bent ? css.replace(/([^{}]+)\{([^{}]*)\}/g, (all, who, body) => `${who}{${body.replace(/(font-size:\s*)([^;}]+)/g, (_, a, v) => `${a}calc((${v}) * ${/\bh1\b|\.run\b/.test(who) ? bent[1] : bent[0]})`).replace(/font: 400 ([\d.]+rem)/g, (_, v) => `font: 400 calc(${v} * ${bent[0]})`)}}`) : css);
  /* old：把 :has() 換成不認得的選擇器，和不支援它的瀏覽器一樣 */
  const styled = (css) => (old ? bend(css).replaceAll(":has(", ":unknown-has(") : bend(css));
  /* 一種壞法可以同時改同一個檔案的好幾處 */
  const change = (file, text) => { if (broken && broken[0] === file) [broken[1]].flat().forEach((from, i) => { if (!text.includes(from)) throw new Error("nothing to break: " + from); text = text.replaceAll(from, () => [broken[2]].flat()[i]); }); return file === "ios.css" ? styled(text) : text; };
  try {
    if (single && (bent || old)) await context.route((u) => u.href.startsWith(PAGE), (r) => r.fulfill({ contentType: "text/html; charset=utf-8", body: fs.readFileSync(fileURLToPath(PAGE), "utf8").replace(/<style>[\s\S]*?<\/style>/, (css) => styled(css)) }));
    if (!single && (bent || broken || extra || old)) for (const file of ["index.html", "ios.css", "ios.js"]) { const body = change(file, fs.readFileSync(path.join(IOS, file), "utf8")).replace("</head>", () => extra + "</head>"); await context.route((u) => u.pathname === "/ios/" + file || (file === "index.html" && u.pathname === "/ios/"), (r) => r.fulfill({ contentType: TYPES[path.extname(file)], body })); }
    /* 單檔預覽（--file）的 ios.js 寫在頁面裡，沒有另外載入，這裡攔不到。要攔它的情況，load 在單檔時不跑 */
    /* slow：ios.js 晚幾毫秒才到；"never" 是載入失敗；"throws" 是第一行就拋錯 */
    /* ios.js 至少晚 slow 毫秒，而且等 early 做完才送達：機器忙時，測試不會切換得太晚 */
    let release; const ahead = new Promise((go) => { release = go; });
    if (slow) await context.route((u) => u.pathname === "/ios/ios.js", async (r) => { if (slow === "never") return r.abort(); if (slow === "throws") return r.fulfill({ contentType: "text/javascript", body: "throw new Error('test');" }); await Promise.all([later(slow), early && ahead]); return r.fallback(); });
    if (init) await page.addInitScript(init);
    if (!quiet) page.on("pageerror", (e) => wrong.push("script: " + e.message));
    if (!quiet) page.on("console", (m) => { if (m.type() === "error") wrong.push("console: " + m.text()); });
    let lost; /* 開頁失敗要記成這一項沒過，不可讓整支程式中斷 */
    const going = page.goto(PAGE + (lang === "en" ? "?lang=en" : "") + hash).catch((e) => { lost = e; });
    if (early) { await page.waitForSelector("footer", { state: "attached" }); await early(page, is); release(); } /* ios.js 到之前 */
    else await going;
    if (lost) throw lost;
    if (scale !== 1) await page.addStyleTag({ content: `html{font-size:${scale * 100}%}` });
    if (script) await page.evaluate(() => document.fonts.ready);
    await later(200);
    await work(page, is);
    await going; if (lost) throw lost; /* 等頁面真的載完才關。先關的話，開頁失敗就沒有人看到 */
  } catch (e) { wrong.push("stopped: " + e.message.split("\n")[0]); }
  await context.close();
  if (waiting.length) waiting.shift()(); else free += 1;
  if (!broken) results.push([name, wrong]);
  return wrong;
}

/* ---- 檢查項目。broken 有值時，只在會看出問題的情況跑 ---- */
const PHONES = [[375, 635], [390, 660], [402, 680], [420, 730], [440, 760]], BENT = [[1, 1], [1.235, 1.235], [1.235, 1.53], [1.5, 1.5], [1.5, 2.25]];
const open = () => document.querySelectorAll("details").forEach((d) => { d.open = true; });
const CHECKS = {
  layout: (b, broken) => (broken ? [[320, 700]] : [[320, 700], [375, 667], [390, 844], [440, 956], [768, 1024], [1040, 800], [1160, 800], [1440, 900]]).flatMap((size) => ["zh", "en"].flatMap((lang) => [1, 2].map((scale) => visit(`layout ${size[0]} ${lang} ${scale * 100}%`, b, { size, lang, scale, broken }, async (page, is) => {
    await page.evaluate(open);
    await later(120);
    const m = await page.evaluate(measure), c = await page.evaluate(contrast), s = await page.evaluate(string);
    is("scrolls sideways", m.scroll <= 0, m.scroll);
    for (const k of ["overlap", "outside", "window", "split"]) is(k, !m[k].length, m[k].slice(0, 4));
    is("contrast", !c.low.length, c.low);
    is("string", !s.length, s);
    is("a picture is missing or has no text", await page.evaluate(async () => { const all = [...document.images]; all.forEach((i) => { i.loading = "eager"; }); await Promise.all(all.map((i) => i.decode().catch(() => {}))); return all.length > 0 && all.every((i) => i.naturalWidth && i.alt.length > 5); }));
    const small = await page.evaluate(() => [...document.querySelectorAll("a, button, summary, .langs label")].filter((e) => { const r = e.getBoundingClientRect(); return r.width && e.className !== "skip-link" && r.height < 44; }).map((e) => e.textContent.trim().slice(0, 12)));
    is("too small to tap", !small.length, small);
  })))),
  title: (b, broken) => (broken ? [PHONES[0], PHONES[3]] : PHONES).flatMap((size) => ["zh", "en"].flatMap((lang) => (broken ? [BENT[0], BENT[2]] : BENT).map((bent) => visit(`title ${size[0]} ${lang} x${bent.join("/")}`, b, { size, lang, bent, broken }, async (page, is) => {
    const f = await page.evaluate(first), s = await page.evaluate(string), m = await page.evaluate(measure);
    /* 沒有放大時，中文標題是兩行。放大後可以在詞和詞之間換行。例句要在第一個畫面裡：中文到 1.235 倍，英文只在沒有放大時（英文標題有三行） */
    const wrong = f.wrong.filter((w) => !(w.startsWith("title phrase on two lines") && (lang === "en" || bent[1] > 1)) && !(w.startsWith("first sentence") && bent[0] >= (lang === "en" ? 1.2 : 1.5)));
    is("first screen", !wrong.length, wrong);
    is("scrolls sideways", f.scroll <= 0, f.scroll);
    const [lead, plain, title, head] = f.sizes;
    is("text does not grow with the phone setting", [lead, plain].every((v) => Math.abs(v - 16 * bent[0]) < 0.3) && Math.abs(head - 22 * bent[1]) < 0.3 && [32, ...(lang === "en" ? [24] : [])].some((v) => Math.abs(title - v * bent[1]) < 0.3), f.sizes);
    is("string", !s.length, s);
    is("overlap", !m.overlap.length && !m.window.length, [m.overlap, m.window]);
  })))).concat((broken ? [320, 390] : [320, 360, 375, 390, 402, 420, 440]).flatMap((wide) => (broken ? [BENT[0], BENT[4]] : [...BENT, [2, 2]]).flatMap((bent) => (wide === 320 ? [false, true] : [false]).map((script) => visit(`title ${wide} x${bent.join("/")} ${script ? "with" : "no"} script`, b, { size: [wide, 700], bent, script, broken }, async (page, is) => {
    /* 沒有 JavaScript 時先看中文，再點 EN 看英文。最窄的 320 寬，有 JavaScript 也看，因為兩種各有自己的語言規則。兩種都要完整、不拆字、不超出畫面、不重疊 */
    await page.evaluate(open);
    for (const lang of ["zh", "en"]) {
      if (lang === "en") await page.click("label:has(#lang-en)");
      const f = await page.evaluate(first), m = await page.evaluate(measure), wrong = f.wrong.filter((w) => !w.startsWith("first sentence") && !(w.startsWith("title phrase on two") && (lang === "en" || bent[1] > 1)));
      is("heading " + lang, !wrong.length, wrong);
      is("scrolls sideways " + lang, f.scroll <= 0, f.scroll);
      for (const k of ["window", "overlap", "outside", "split"]) is(k + " " + lang, !m[k].length, m[k].slice(0, 4));
    }
  }))))),
  keys: (b, broken) => [visit("keyboard focus", b, { broken }, async (page, is) => {
    /* 語言是一組單選，Tab 只停在選到的那一個 */
    const want = await page.evaluate(() => [...document.querySelectorAll("a[href], button, summary, input:checked")].filter((e) => e.getClientRects().length).length), seen = new Set();
    for (let i = 0; i < want + 3; i += 1) {
      await page.keyboard.press(b.browserType().name() === "webkit" ? "Alt+Tab" : "Tab");
      const f = await page.evaluate(() => { const e = document.activeElement; if (e === document.body) return null; const s = getComputedStyle(e.closest("label") || e), r = (e.closest("label") || e).getBoundingClientRect(); e.dataset.seen ||= String(Math.random()); return { id: e.dataset.seen, t: (e.closest("label") || e).textContent.trim().slice(0, 12), ring: s.outlineStyle !== "none" && parseFloat(s.outlineWidth) >= 2, on: r.bottom > 0 && r.top < innerHeight }; });
      if (f) { seen.add(f.id); is("no focus ring", f.ring, f.t); is("focus off screen", f.on, f.t); }
    }
    is("not every control gets focus", seen.size === want, [seen.size, want]);
  })],
  typing: (b, broken) => {
    const play = { calm: false, init: record, broken }, whole = async (page, is, when) => { const left = await page.evaluate(blanks); is("heading is not complete " + when, !left.length, left); };
    const still = async (page, is, when, before) => { const n = before ?? await page.evaluate(() => window.typingLog.runs.length); await later(1300); is("types again " + when, (await page.evaluate(() => window.typingLog.runs.length)) === n); await whole(page, is, when); };
    return [...["zh", "en"].flatMap((lang) => [[393, 852], [1280, 800]].map((size) => visit(`typing ${size[0]} ${lang}`, b, { ...play, init: `window.holdTitle = true; (${record})();`, size, lang }, async (page, is) => {
      /* 主標題正在打：其他內容已經看得到、點得到，朗讀讀得到完整標題 */
      const now = await (await page.waitForFunction(() => window.typingLog.early, null, { timeout: 5000 })).jsonValue();
      is("link cannot be tapped while the title is typed", now.link); is("text other than the headings fades in", !now.faint);
      await page.waitForFunction(() => window.goOn, null, { timeout: 5000 });
      const heard = await spoken(page); is("headings are not read aloud in full while typing", heard.join("|") === HEADS[lang].join("|"), heard);
      is("the title is not held while it is read", await page.locator("h1 .typed").count()); await page.evaluate(() => window.goOn());
      await page.waitForFunction(() => window.typingLog.runs[1]?.end, null, { timeout: 8000 });
      await page.evaluate(roll, [450, true]);
      await page.waitForFunction((last) => window.typingLog.runs.at(-1).i === last && window.typingLog.runs.at(-1).end, LAST, { timeout: 5000 }).catch(() => {});
      await later(500);
      const r = await page.evaluate(report);
      is("not typed once each, in order", r.runs.map((x) => x.i).join("") === ORDER, r.runs.map((x) => x.i).join(""));
      is("title shows before it is typed", !r.flash, r.flash);
      is("more than one cursor", r.most[0] === 1 && r.most[1] === 1, r.most);
      is("the page moves", !r.moved.length, r.moved.slice(0, 5));
      is("typing", !r.wrong.length, r.wrong);
      is("the string does not reach the end", await page.evaluate(() => Math.abs(parseFloat(document.querySelector(".cord path").style.strokeDashoffset)) < 1));
      await page.evaluate(roll, [2000, false]); await page.evaluate(roll, [900, true]);
      await still(page, is, "after scrolling back", r.runs.length);
      is("cursor stays", !(await page.locator(".typed-caret").count()));
      is("typing", !(await page.evaluate(report)).wrong.length, (await page.evaluate(report)).wrong);
      const after = await spoken(page); is("headings are not read aloud in full afterwards", after.join("|") === HEADS[lang].join("|"), after);
    }))), ...Object.entries({
      "to the end": (page) => page.evaluate(() => scrollTo({ top: 1e6, behavior: "instant" })),
      "with the End key": (page) => page.keyboard.press("End"),
      "to a part": (page) => page.evaluate(() => { location.hash = "#privacy"; })
    }).map(([how, go]) => visit("typing jump " + how, b, play, async (page, is) => {
      await later(700); await go(page); await later(how === "to the end" ? 200 : 900);
      const left = await page.evaluate(blanks), seen = left.filter((i) => how !== "to a part" || i < LAST);
      is("heading is not complete after a jump", !seen.length, seen);
      const runs = await page.evaluate((last) => window.typingLog.runs.map((r) => r.i).filter((i) => i && i < last), LAST); is("a heading is typed after a jump", !runs.length, runs);
      if (how !== "to a part") { await page.evaluate(() => scrollTo({ top: 0, behavior: "instant" })); await still(page, is, "after a jump"); }
    })), visit("typing opened at a part", b, { ...play, hash: "#privacy" }, (page, is) => still(page, is, "when opened at a part")),
    visit("typing language", b, play, async (page, is) => {
      await page.waitForFunction(() => window.typingLog.runs[0]?.texts.length > 3, null, { timeout: 5000 });
      await page.evaluate(() => { window.typingLog.frozen = true; });
      for (const to of ["en", "zh"]) { await page.click(`label:has(#lang-${to})`); await later(60); await whole(page, is, "after changing to " + to); }
      await still(page, is, "after changing the language");
    }), visit("typing other tab", b, play, async (page, is) => {
      await later(700); await page.evaluate(() => { Object.defineProperty(document, "hidden", { value: true, configurable: true }); document.dispatchEvent(new Event("visibilitychange")); }); await later(60);
      await whole(page, is, "after leaving the tab"); await page.evaluate(() => { delete document.hidden; document.dispatchEvent(new Event("visibilitychange")); }); await still(page, is, "after coming back to the tab");
    }), visit("typing reduced motion", b, { ...play, calm: true }, async (page, is) => {
      await whole(page, is, "with reduced motion"); await page.evaluate(roll, [2500, true]); await later(200);
      const r = await page.evaluate(report); is("types with reduced motion", !r.runs.length && !r.most[1], r.most);
      is("string is not complete with reduced motion", await page.evaluate(() => Math.abs(parseFloat(document.querySelector(".cord path").style.strokeDashoffset)) < 1));
    }), visit("typing script fails", b, { ...play, quiet: true }, async (page, is) => {
      await later(600); await page.evaluate(() => { document.querySelector("h1").getBoundingClientRect = document.querySelector("main").getBoundingClientRect = () => { throw new Error("test"); }; }); await later(500);
      await whole(page, is, "after a script error");
    }), visit("typing taller window", b, { ...play, size: [390, 540] }, async (page, is) => {
      /* 只有視窗變高（手機的網址列收合）：不捲動，進到畫面裡的句子也要打出來 */
      await page.waitForFunction(() => window.typingLog.runs[1]?.end, null, { timeout: 8000 });
      await page.evaluate(() => scrollTo({ top: 165, behavior: "instant" })); await later(700);
      const second = () => page.evaluate(() => { const e = document.querySelectorAll(".said")[1]; return [getComputedStyle(e.querySelector(".full")).opacity, e.getBoundingClientRect().bottom <= innerHeight * 0.95]; });
      const [before, seen] = await second(); is("the test does not start with a heading below the window", before === "0" && !seen, [before, seen]);
      await page.evaluate(() => { window.typingLog.frozen = true; }); await page.setViewportSize({ width: 390, height: 850 }); await later(1600);
      const [after, now] = await second(); is("a heading stays blank in a taller window", after === "1" && now, [after, now]);
      is("the heading is not typed", (await page.evaluate(report)).runs.at(-1).i === 2);
    })];
  },
  /* ios.js 載入的每一種情況，乘上每一種切換語言的方式。每一步都要：每個標題都看得見、朗讀讀得到、語言正確、句子下面有線。
     另外有不支援 :has() 的瀏覽器：有 ios.js 時照常切換，沒有時完整顯示中文；還有減少動態效果時 ios.js 沒載到或拋錯 */
  load: (b, broken) => {
    const WAYS = { "normal": {}, "slow": { slow: 3200 }, "after the time limit": { slow: 9000 }, "not loaded": { slow: "never" }, "throws at once": { slow: "throws" }, "throws late": { init: () => { delete window.ResizeObserver; } }, "slow, other files fail": { slow: 3200 },
      "not loaded, reduced motion": { slow: "never", calm: true }, "throws at once, reduced motion": { slow: "throws", calm: true },
      "no :has()": { old: true }, "slow, no :has()": { slow: 3200, old: true }, "not loaded, no :has()": { slow: "never", old: true } };
    const TURNS = { "stay": ["zh"], "EN": ["zh", "en"], "EN, then Chinese": ["zh", "en", "zh"], "?lang=en, then Chinese": ["en", "zh"], "?lang=en": ["en"] };
    /* 和 ios.js 無關的樣式、圖和程式失敗，還有別的程式拋錯。直接寫在 HTML 裡：用程式塞樣式檔時，WebKit 有時會停止繪製 */
    const others = '<link rel="stylesheet" href="/other/missing.css"><script src="/other/missing.js" defer></script><script>document.head.append(Object.assign(document.createElement("img"), { src: "/other/missing.png" })); setTimeout(() => { throw new Error("another script"); }, 50);</script>';
    const state = (last) => {
      const seen = (q) => [...document.querySelectorAll(q)].filter((e) => e.getClientRects().length).length, path = document.querySelector(".cord path"), s = getComputedStyle(path);
      const cord = path.getClientRects().length > 0 && s.visibility === "visible" && !!path.getAttribute("d") && parseFloat(path.style.strokeDashoffset) < path.getTotalLength() - 5, plain = [...document.querySelectorAll(".said")].filter((e) => getComputedStyle(e).textDecorationLine === "underline").length;
      return { zh: seen(".lang-zh"), en: seen(".lang-en"), lines: cord ? plain === 0 : plain === last && s.visibility === "hidden", checked: document.querySelector("#lang-en").checked ? "en" : "zh", marked: [...document.querySelectorAll(".langs label")].filter((l) => [l, l.querySelector("span")].some((e) => getComputedStyle(e).textDecorationLine === "underline")).map((l) => l.querySelector("input").value).join() };
    };
    /* 正在打的字，要和底下看不見的標題是同一種語言，不然打出來的字會壓在另一種語言的位置上 */
    const typing = () => { const look = () => { const at = document.querySelector(".typed"), plain = (t) => t.replace(/\s+/g, ""); if (at) window.typedOver = [plain(at.textContent), plain(at.parentElement.querySelector(".full").innerText)]; else requestAnimationFrame(look); }; look(); addEventListener("change", () => { window.typedBefore ??= window.typingLog.runs.length; }, true); };
    /* 單檔預覽的 ios.js 不會另外載入，也不會晚到；檔案網址不能改 ?lang=。只跑 ios.js 正常的情況 */
    const ways = Object.entries(WAYS).filter(([, how]) => !single || !(how.slow || how.init));
    if (single) console.log(`load: --file 只跑 ${ways.map(([way]) => way).join("、")}。其他情況要分開的 ios.js，不加 --file 才會跑`);
    return ways.flatMap(([way, how]) => Object.entries(TURNS).filter(([turn]) => how.old || turn !== "?lang=en").map(([turn, [from, ...to]]) => {
      const works = !how.init && !["never", "throws"].includes(how.slow), ahead = how.slow > 0, plays = works && way !== "after the time limit";
      const right = async (page, is, lang, when) => {
        const left = await page.evaluate(blanks), s = await page.evaluate(state, LAST), heard = await spoken(page), js = await page.evaluate(() => document.documentElement.classList.contains("js"));
        const shown = how.old && !js ? "zh" : lang; /* 沒有 :has() 也沒有 ios.js：一直是完整的中文 */
        is(`a heading is blank ${when}`, !left.length, left); is(`wrong language ${when}`, s.checked === lang && s[shown] > 20 && !s[shown === "en" ? "zh" : "en"], s); is(`headings are not read aloud in full ${when}`, heard.join("|") === HEADS[shown].join("|"), heard);
        if (js || !how.old) is(`the chosen language is not marked ${when}`, s.marked === lang, s.marked);
        const { overlap } = await page.evaluate(measure); is(`text overlaps ${when}`, !overlap.length, overlap.slice(0, 3)); is(`no line ${when}`, s.lines, s);
      };
      const turns = async (page, is) => { for (const lang of to) { await page.click(`label:has(#lang-${lang})`); await later(80); await right(page, is, lang, `after changing to ${lang}`); } };
      const before = async (page, is) => { /* ios.js 到之前 */
        if (way === "after the time limit") { await later(4700); await right(page, is, from, "after the time limit"); }
        if (ahead) await turns(page, is);
        if (ahead) is("the test switched too late, ios.js was already there", !(await page.evaluate(() => document.documentElement.classList.contains("js"))));
      };
      const same = async (page, is) => { await page.waitForFunction(() => window.typingLog.runs[0]?.texts.length > 2, null, { timeout: 5000 }).catch(() => {}); const [at, under] = await page.evaluate(() => window.typedOver) || []; is("typed in another language than the heading", at && at === under, [at, under]); };
      return visit(`load ${way}: ${turn}`, b, { calm: false, quiet: true, broken, lang: from, extra: way.includes("other") ? others : "", ...how, init: `(${record})(); (${typing})(); (${how.init || (() => {})})();` }, async (page, is) => {
        const last = to.at(-1) || from;
        if (!works) { await later(300); await right(page, is, from, "when the script failed"); await turns(page, is); }
        if (works && !ahead && to.length) { await same(page, is); await turns(page, is); }
        if (works) await page.waitForFunction(() => document.documentElement.classList.contains("js"), null, { timeout: 13000 });
        if (works && !to.length && plays) { /* 沒有切換：標題照常打一次，之前不可先閃出來 */
          await same(page, is);
          await page.waitForFunction(() => window.typingLog.runs[0]?.end, null, { timeout: 6000 }).catch(() => is("title is never typed", false)); await later(150);
          const r = await page.evaluate(report), left = await page.evaluate(blanks);
          is("title shows before it is typed", !r.flash, r.flash); is("title is blank after typing", !left.includes(0), left);
        } else {
          await later(500); await right(page, is, last, "after the script");
          /* 切換之後不可再打。正常載入時，切換當下正在打的那一句算在前面；其他情況一句都不可打 */
          const [n, before] = await page.evaluate(() => [window.typingLog.runs.length, window.typedBefore]); is("types after it should not", n <= (works && !ahead ? before : 0), [n, before]);
        }
        await page.evaluate(() => scrollTo({ top: 1e6, behavior: "instant" })); await later(250); await right(page, is, last, "at the end of the page");
        if (!works || single) return;
        const query = await page.evaluate(() => location.search); is("address does not follow the language", query === (last === "en" ? "?lang=en" : ""), query);
        await page.waitForLoadState("load"); await page.reload(); await later(300); const s = await page.evaluate(state, LAST); is("language changes after a reload", s.checked === last && s[last] > 20, s);
      }, before);
    }));
  },
  /* 打字的時間：一次一頁。上限 1000 毫秒是量到的時間，網頁自己排的最長是 0.8 秒 */
  timing: (b, broken) => ["zh", "en"].flatMap((lang) => [[393, 852], [1280, 800]].map((size) => visit(`timing ${size[0]} ${lang}`, b, { calm: false, init: clock, size, lang, broken }, async (page, is) => {
    await page.waitForFunction(() => window.typingClock.runs[1]?.end, null, { timeout: 8000 });
    await page.evaluate(roll, [450, true]);
    await page.waitForFunction((last) => window.typingClock.runs.at(-1).i === last && window.typingClock.runs.at(-1).end, LAST, { timeout: 5000 }).catch(() => {});
    const all = await page.evaluate(times), [title, ...heads] = all;
    if (!broken) console.log(b.browserType().name(), `timing ${size[0]} ${lang}`, all.map((r) => `${r.i}: ${r.start}–${r.end} (${r.ms} ms, gap ${r.gap})`).join("; "));
    is("not all headings were timed", all.map((r) => r.i).join("") === ORDER, all.map((r) => r.i));
    is("title does not take about two seconds", title.ms > 1500 && title.ms < 2700, title);
    is("title is not typed one by one", title.steps >= (lang === "zh" ? 8 : 15), title);
    is("a heading is too fast or too slow", heads.every((h) => h.ms > 60 && h.ms < 1000 && h.steps > 2), heads);
  }))),
  other: (b, broken) => [...[false, true].map((calm) => visit("no script" + (calm ? ", reduced motion" : ""), b, { script: false, calm, broken }, async (page, is) => {
    const left = await page.evaluate(blanks); is("heading is not complete without script", !left.length, left);
    for (const [lang, not] of [["zh", "en"], ["en", "zh"]]) {
      await page.click(`label:has(#lang-${lang})`);
      is("not one language " + lang, await page.locator("h1 .lang-" + lang).isVisible() && !(await page.locator("h1 .lang-" + not).isVisible()));
      const heard = await spoken(page); is("headings are not read aloud in full " + lang, heard.join("|") === HEADS[lang].join("|"), heard);
    }
    is("no line under the sentences", await page.evaluate(() => [...document.querySelectorAll(".said")].every((e) => getComputedStyle(e).textDecorationLine === "underline")));
    is("dead buttons", !(await page.locator("button:visible").count()));
  })), visit("language", b, { broken }, async (page, is) => {
    await page.click("label:has(#lang-en)"); await later(150);
    const s = await page.evaluate(() => ({ lang: document.documentElement.lang, q: location.search, home: document.getElementById("home").getAttribute("href"), alt: document.images[0].alt, title: document.title, voice: document.querySelector('[data-policy="voice"]').getAttribute("href"), han: [...document.querySelectorAll(".lang-zh")].some((e) => e.getClientRects().length) }));
    is("English not applied", s.lang === "en" && s.home.endsWith("?lang=en") && s.alt.startsWith("The ") && s.title.startsWith("Taipo for iPhone") && s.voice.endsWith("/privacy/?lang=en#voice-en") && !s.han, s); is("address keeps no language", single || s.q === "?lang=en", s.q);
    is("string", !(await page.evaluate(string)).length);
    await page.click("label:has(#lang-zh)"); await later(150);
    is("Chinese not applied", await page.evaluate(() => document.documentElement.lang === "zh-Hant-TW" && !location.search && document.images[0].alt.startsWith("Taipo 的") && ![...document.querySelectorAll(".lang-en")].some((e) => e.getClientRects().length)));
  }), ...["zh", "en"].map((lang) => visit("words " + lang, b, { lang, broken }, async (page, is) => {
    const text = await page.evaluate(() => { document.querySelectorAll("details").forEach((d) => { d.open = true; }); return document.body.innerText + document.title + [...document.images].map((i) => i.alt).join(); }), bad = [...WORDS, ...(lang === "zh" ? LOAN : [])].filter((w) => text.includes(w));
    is("words that must not be here", !bad.length, bad);
    is("password sentence", text.replace(/\s+/g, " ").includes(lang === "zh" ? "在密碼欄，Taipo 不會記住你的選字。" : "In password fields, Taipo does not remember your word choices."));
    /* 1.1 要說明的三件事：允許完整取用、麥克風待命、隱私 */
    const needs = lang === "zh" ? ["打字不用開「允許完整取用」，語音和觸控落點測試才要。", "錄完後麥克風待命多久，怎麼關", "打字和語音都不上傳。", "錄音不存檔。", "只有下載語音模型時會連網。"] : ["Typing works without Allow Full Access. Only voice and the touch test need it.", "How long the microphone stays on standby, and how to turn it off", "Neither your typing nor your voice is uploaded.", "Recordings are not saved.", "It goes online only to download the voice model."];
    const gone = needs.filter((w) => !text.replace(/\s+/g, " ").includes(w)); is("a needed statement is missing", !gone.length, gone);
    is("Zhuyin outside the slip note", await page.evaluate(() => { const walk = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT); for (let n = walk.nextNode(); n; n = walk.nextNode()) if (/[\u3105-\u3129]/.test(n.data) && !n.parentElement.closest(".cell, script")) return false; return true; }));
    is("more than two sentences in a paragraph", await page.evaluate(() => [...document.querySelectorAll("main p, main li")].every((p) => (p.innerText.replace(/[「“][^」”]*[」”]/g, "").match(/[。？！]|[.?!](?=\s|$)/g) || []).length <= 2)));
  })), ...(broken ? [360, 390] : [320, 360, 375, 390, 420, 440]).flatMap((wide) => [[1, 1], [1.235, 1.53], [1.27, 1.27], [2, 2]].map((bent) => visit(`text ${wide} x${bent.join("/")}`, b, { size: [wide, 900], bent, broken }, async (page, is) => {
    await page.evaluate(open); await later(150);
    const all = await page.evaluate(lines), cut = [], alone = [];
    for (const { rows } of all) {
      const ends = new Set(); let at = 0;
      for (const { segment } of dictionary.segment(rows.join(""))) ends.add(at += segment.length);
      at = 0;
      rows.slice(0, -1).forEach((row, i) => { if (!ends.has(at += row.length) || /^[，。；：、？！」）]/.test(rows[i + 1])) cut.push(row.slice(-4) + "/" + rows[i + 1].slice(0, 4)); });
      if (rows.length > 1 && bent[0] < 2 && rows.at(-1).replace(/[^\p{L}\p{N}]/gu, "").length < 4) alone.push(rows.at(-1));
    }
    is("nothing to read", all.length > 20, all.length);
    is("a word is cut", !cut.length, cut); is("two or three characters alone on the last line", !alone.length, alone);
    is("text past the edge", !all.some((l) => l.out), all.filter((l) => l.out).map((l) => l.rows[0]));
    const { title, heads, body } = await page.evaluate(ranks), least = Math.min(...heads.map((h) => h.size)), most = Math.max(...body.map((p) => p.size));
    /* 320 寬又放大到 2 倍時，主標題要縮小才不拆字，和小標題的差距比較小 */
    is("headings and text look alike", heads.length === LAST && title.size > most && title.size > least * (wide === 320 && bent[0] === 2 ? 1.15 : 1.3) && least > most * 1.25 && heads.every((h) => body.every((p) => h.weight - p.weight >= 200)), [title.size, least, most]);
    is("a heading ends with a full stop", !heads.some((h) => /[。.]$/.test(h.text)));
  })))]
};
/* 每一種壞法：檔案、原本、改成、該抓到的檢查。接著是該抓到的理由，別的理由不算。最後可以寫只跑哪幾項 */
const PLAY = 'if (root.dataset.load === "type" && !document.hidden && !calm.matches)';
const BROKEN = [
  /* 標題和版面 */
  ["標題改用 cqw", "ios.css", "h1 { position: relative; font-size: 2rem;", "h1 { position: relative; font-size: 8.5cqw;", "title", /^text does not grow/],
  ["標題的字可以拆", "ios.css", ".whole, .word { white-space: nowrap; }", ".whole { white-space: nowrap; } h1 .word { word-break: break-all; display: inline-block; width: 1.2em; }", "title", /^(first screen|heading zh) .*word split: h1 [\u4e00-\u9fff]/],
  ["小標題的詞可以拆", "ios.css", ".whole, .word { white-space: nowrap; }", ".whole { white-space: nowrap; } h2 .word { word-break: break-all; display: inline-block; width: 1.2em; }", "title", /^(first screen|heading zh) .*word split: h2 [\u4e00-\u9fff]/],
  ["沒有 JavaScript 時標題超出畫面", "ios.css", "h1 { position: relative; font-size: 2rem;", "h1 { position: relative; white-space: nowrap; font-size: 4.2rem;", "title", /^heading zh .*title past the edge: 中英一起打，/],
  ["字放大時英文標題拆字", "ios.css", 'html.js[lang="en"] h1 { font-size: 1.25rem; }', "", "title", /^heading en .*word split: h1/, /with script/],
  ["沒有 JavaScript 又放大時英文標題拆字", "ios.css", "html:not(.js):has(#lang-en:checked) h1 { font-size: 1.25rem; }", "", "title", /^heading en .*word split: h1 languages/],
  ["主標題多一行", "index.html", '<h1><span class="full"><span class="lang-zh">', '<h1><span class="full"><span class="lang-zh"><span class="ph"><span class="word">iPhone 上，</span></span>', "title", /^first screen .*title phrases are not the slogan: iPhone 上，/],
  ["內文鎖死大小", "ios.css", "font: 400 1rem/1.75 var(--text)", "font: 400 16px/1.75 var(--text)", "title", /^text does not grow/],
  ["首屏塞太多", "ios.css", ".open + .beat { margin-top: 56px; }", ".open + .beat { margin-top: 460px; }", "title", /first sentence below/],
  ["線穿過字", "ios.js", "y: box.bottom - from.top + em * 0.32", "y: box.bottom - from.top - em * 0.6", "title", /^string .*runs through the letters/],
  ["線彎錯地方", "ios.js", "(key.left + key.right) / 2 - from.left : 0", "(key.left + key.right) / 2 - from.left + em : 0", "title", /^string .*bend in the wrong place/],
  ["線不從頁面左邊進來", "ios.js", "- wide) / 2 - 10}", "- wide) / 2 + 30}", "title", /^string .*does not come from the edge/],
  ["線的尾端沒有站起來", "ios.js", "V${y - em * 1.45}", "V${y - 10}", "title", /^string .*ends in the wrong place/],
  ["內容比畫面寬", "ios.css", ".notes > * + * { margin-top: 12px; }", ".notes > * + * { margin-top: 12px; } .notes { width: 40rem; }", "layout", /^(window|scrolls)/],
  ["英文撇號處斷行", "ios.css", "p, li { text-wrap: pretty; }", 'html:has(#lang-en:checked) p { line-break: anywhere; max-width: 4ch; }', "layout", /^split .*’/],
  ["灰字太淡", "ios.css", "--fg-soft: #4a4e57", "--fg-soft: #9a9ea7", "layout", /^contrast/],
  ["連結太小", "ios.css", ".link { display: inline-flex; align-items: center; min-height: 44px; }", "", "layout", /^too small to tap/],
  ["圖沒有替代文字", "index.html", 'alt="Taipo 的 iPhone 鍵盤', 'alt="" title="Taipo 的 iPhone 鍵盤', "layout", /^a picture/],
  ["沒有焦點框", "ios.css", ":focus-visible { outline: 3px solid var(--mark);", ":focus-visible { outline: 0;", "keys", /^no focus ring/],
  /* 打字和藍線 */
  ["打字時版面移動", "ios.css", ".typed { position: absolute; inset: 0; }", ".typed { display: block; }", "typing", /^the page moves/, /393 zh/],
  ["捲回頂端又打一次", "ios.js", "    seen.push([now, scrollY]);", '    seen.push([now, scrollY]); if (scrollY < 5 && cord.drawn > 3000) items.forEach((it) => { it.done = false; it.el.classList.add("wait"); });', "typing", /^types again after scrolling back/, /393 zh/],
  ["減少動態效果時還是會打字", "ios.js", [PLAY, "calm.matches"], ["if (true)", "false"], "typing", /with reduced motion/, /reduced/],
  ["關掉 JavaScript 時標題空白", "ios.css", ".full { display: block; }", ".full { display: block; } html:not(.js) .full { opacity: 0; }", "other", /^heading is not complete without script/],
  ["關掉 JavaScript 時小標題空白", "ios.css", ".full { display: block; }", ".full { display: block; } html:not(.js) .said .full { opacity: 0; }", "other", new RegExp(`^heading is not complete without script \\[${[...ORDER].slice(1)}\\]`)],
  ["打出來的字也被朗讀", "ios.js", '    layer.setAttribute("aria-hidden", "true");\n', "", "typing", /^headings are not read aloud in full while typing/, /393 zh/],
  ["還沒打的標題朗讀讀不到", "ios.css", ".wait .full { opacity: 0; }", ".wait .full { opacity: 0; } .wait .full { visibility: hidden; }", "typing", /^headings are not read aloud in full while typing/, /393 zh/],
  ["主標題還沒打完就畫藍線", "ios.js", "      limit = 0;\n", "      limit = cord.marks[0];\n", "typing", /string is ahead of heading 0/, /393 zh/],
  ["小標題還沒打完藍線就往下畫", "ios.js", "      limit = arrive;\n", "      limit = cord.total;\n", "typing", new RegExp(`string is ahead of heading [1-${LAST}]`), /393 zh/],
  ["往回捲時藍線縮回去", "ios.js", "Math.max(cord.drawn, Math.min(want, limit))", "Math.min(want, limit)", "typing", /string goes back/, /393 zh/],
  ["快速捲到底，標題還要等", "ios.js", "(jumping && reached[i - 1])", "false", "typing", /after a jump/, /jump to the end|jump with/],
  ["兩個游標", "ios.js", "item.el.append(layer, caret);", 'item.el.append(layer, caret); if (item.el !== title) title.append(caret.cloneNode());', "typing", /^more than one cursor/, /393 zh/],
  ["小標題打太慢", "ios.js", "Math.min(0.44, 5.4 / many)", "1", "timing", /^a heading is too fast or too slow/, /393 zh/],
  ["主標題一次全部出現", "ios.js", "big ? (english ? 0.24 : 1)", "big ? 0", "timing", /^title (does not take|is not typed)/, /393 zh/],
  ["切換語言時繼續打字", "ios.js", "{ finishAll(); guarded(applyLanguage); }", "{ guarded(applyLanguage); }", "typing", /after changing to en/, /language/],
  ["離開分頁時停在一半", "ios.js", "if (document.hidden) finishAll();", "", "typing", /after leaving the tab/, /other tab/],
  ["打字時連結點不到", "ios.css", ".typed { position: absolute; inset: 0; }", ".typed { position: absolute; inset: 0 0 -20rem; z-index: 2; }", "typing", /^link cannot be tapped/, /393 zh/],
  ["說明也跟著淡入", "ios.css", ".wait .full { opacity: 0; }", ".wait .full, .run:has(.wait) + .under { opacity: 0; }", "typing", /^text other than the headings/, /393 zh/],
  ["視窗變高時沒有重新檢查", "ios.js", '  addEventListener("resize", wake);\n', "", "typing", /^a heading stays blank in a taller window/, /taller/],
  ["程式出錯時標題空白", "ios.js", "      finishAll();\n      throw error;", "      throw error;", "typing", /after a script error/, /fails/],
  /* 載入和切換語言 */
  ["載入失敗時不管", "index.html", 'addEventListener("error", function', 'addEventListener("nothing", function', "load", /^a heading is blank when the script failed/, /not loaded: stay/],
  ["第一行就拋錯時不管", "index.html", ": e.filename", ': ""', "load", /^a heading is blank when the script failed/, /throws at once: stay/],
  ["啟動完成前就藏標題", "ios.js", "  const resized =", '  items.forEach((item) => { item.done = false; item.el.classList.add("wait"); });\n  const resized =', "load", /^a heading is blank when the script failed/, /throws late: stay/],
  ["啟動到一半拋錯，藍線和底線都在", "ios.css", "html:not(.js) .cord path { visibility: hidden !important; }", "", "load", /^no line when the script failed/, /throws late: stay/],
  ["沒有時間上限", "index.html", "setTimeout(ready, 4000);", "", "load", /^a heading is blank after the time limit/, /after the time limit: stay/],
  ["別的檔案失敗也當成 ios.js 失敗", "index.html", "ready(); }, true)", "ready(); else ready(); }, true)", "load", /^title is never typed/, /other files fail: stay/],
  ["ios.js 晚到時標題先閃一下", "ios.css", '[data-load="type"] .full, ', "", "load", /^title shows before it is typed/, /slow: stay/],
  ["ios.js 晚到時先出現底線", "ios.css", "html:not(.js):not([data-load]) .said", "html:not(.js) .said", "load", /^title shows before it is typed/, /slow: stay/],
  ["啟動後還是載入中", "ios.js", '  root.removeAttribute("data-load");\n', "", "load", /^title is blank after typing/, /normal: stay/],
  ["ios.js 到之前切換，標題還要等", "index.html", 'addEventListener("change", ready);', "", "load", /^a heading is blank after changing to en/, /slow: EN$/],
  ["切換回中文時標題又不見", "ios.css", ".full { display: block; }", '.full { display: block; } html:not(.js):has(#lang-zh:checked) .full { animation: again 5s steps(1, end); } @keyframes again { from { opacity: 0; } }', "load", /^a heading is blank after changing to zh/, /not loaded: EN, then/],
  ["過了時間上限還是重打", "ios.js", PLAY, "if (true)", "load", /^(a heading is blank|types after it should not)/, /after the time limit: stay/],
  ["有 ios.js 時語言也只看 :has()", "ios.css", 'html.js[lang="en"]', "html.js:has(#lang-en:checked)", "load", /^wrong language after changing to en/, /load no :has\(\): EN$/],
  ["兩種語言規則寫在同一條", "ios.css", 'html.js[lang="en"] .lang-zh { display: none; }', 'html.js[lang="en"] .lang-zh, html:not(.js):has(#lang-en:checked) .lang-zh { display: none; }', "load", /^wrong language after changing to en/, /load no :has\(\): EN$/],
  ["用 ?lang=en 打開時，英文打在中文的位置上", "ios.css", 'html.js[lang="en"]', "html.js:has(#lang-en:checked)", "load", /^typed in another language than the heading/, /load no :has\(\): .lang=en$/],
  ["看不出選了哪一種語言", "ios.css", ".js .langs :checked + span", ".js .langs label:has(:checked)", "load", /^the chosen language is not marked/, /load no :has\(\): EN$/],
  ["沒載到 ios.js 時朗讀讀不到主標題", "index.html", "ready(); }, true)", '{ ready(); document.querySelector("h1").setAttribute("aria-hidden", "true"); } }, true)', "load", /^headings are not read aloud in full when the script failed/, /not loaded: stay/],
  ["減少動態效果時，載入失敗就沒有底線", "index.html", "if (/\\/ios\\.js$/", "if (!still && /\\/ios\\.js$/", "load", /^no line when the script failed/, /not loaded, reduced motion: stay/],
  ["ios.js 照網址決定語言，EN 不見了", "ios.js", '  applyLanguage();\n\n', '  $(location.search.includes("lang=en") ? "lang-en" : "lang-zh").checked = true; applyLanguage();\n', "load", /^wrong language after the script/, /slow: EN$/],
  ["ios.js 照網址決定語言，中文不見了", "ios.js", '  applyLanguage();\n\n', '  $(location.search.includes("lang=en") ? "lang-en" : "lang-zh").checked = true; applyLanguage();\n', "load", /^wrong language after the script/, /slow: .lang=en/],
  ["網址沒有跟著語言", "ios.js", "history.replaceState(null, \"\", url);", "", "load", /^language changes after a reload/, /slow: EN$/],
  ["沒載到 ios.js 時不看網址的語言", "index.html", 'get("lang") === "en") document', 'get("lang") === "xx") document', "load", /^wrong language when the script failed/, /not loaded: .lang=en/],
  ["語言標籤疊在一起", "ios.css", ".langs { position: relative; display: flex; }", ".langs { position: relative; display: flex; } .langs label + label { margin-left: -44px; }", "layout", /^overlap .*EN/],
  /* 用詞和內文 */
  ["密碼欄舊說法", "index.html", 'Taipo <span class="whole">不會</span><span class="whole">記住</span><span class="whole">你的選字', '<span>打的字不記錄，也不學習', "other", /^password/],
  ["少了麥克風待命的說明", "index.html", '<span class="whole">錄完後</span>', "", "other", /^a needed statement/],
  ["主頁面寫會選錯幾種", "index.html", 'Taipo <span class="whole">會看</span>', "共 102 種按法，29 種會選錯。", "other", /^words that/],
  ["放回一排注音", "index.html", '<p class="get">', '<p>ㄨㄛˇㄎㄨㄞˋ</p><p class="get">', "other", /^Zhuyin/],
  ["內文的詞可以拆", "ios.css", ".whole, .word { white-space: nowrap; }", "", "other", /^a word is cut/],
  ["內文不能換行", "ios.css", ".whole, .word { white-space: nowrap; }", "p, li { white-space: nowrap; }", "other", /^text past the edge/],
  ["小標題和內文一樣", "ios.css", ".run { font-size: 1.375rem; font-weight: 600;", ".run { font-size: 1rem; font-weight: 400;", "other", /^headings and text look alike/],
  ["標題加回句號", "index.html", '<span class="word">說的</span>', '<span class="word">說的。</span>', "other", /full stop/]
];

const engines = [];
if (process.env.CHROME) engines.push(["chromium", await chromium.launch({ executablePath: process.env.CHROME })]);
if (process.env.WEBKIT) engines.push(["webkit", await webkit.launch({ executablePath: process.env.WEBKIT })]);
if (single && has("--broken")) { console.error("--broken 改的是分開的檔案，不能和 --file 一起用"); process.exit(2); }
if (!engines.length) { console.error("set CHROME and/or WEBKIT"); process.exit(2); }
let bad = 0;
/* timing 等其他項目都跑完才開始，一次只開一頁 */
const inTurn = async (all, group, run) => { free = POOL; await Promise.all(all.filter((x) => group(x) !== "timing").map(run)); free = 1; await Promise.all(all.filter((x) => group(x) === "timing").map(run)); };
for (const [engine, b] of engines) {
  if (has("--broken")) {
    await inTurn(BROKEN.filter(([name, , , , group]) => (!has("--only") || arg("--only").split(",").includes(group)) && (!has("--case") || new RegExp(arg("--case")).test(name))), (c) => c[4], async ([name, file, from, to, check, about = /./, where]) => {
      const found = (await Promise.all(CHECKS[check](b, [file, from, to, where]))).flat(), real = found.filter((w) => !w.startsWith("stopped: nothing to break"));
      const noticed = real.find((w) => about.test(w)), good = !!noticed && real.length === found.length;
      if (!good) bad += 1;
      console.log(good ? "caught" : "MISSED", engine, name, "→", (noticed || found[0] || "").slice(0, 120));
    });
    continue;
  }
  results.length = 0;
  await inTurn(Object.entries(CHECKS).filter(([k]) => !has("--only") || arg("--only").split(",").includes(k)), ([k]) => k, ([, make]) => Promise.all(make(b)));
  const failed = results.filter(([, w]) => w.length);
  failed.forEach(([n, w]) => console.log("FAIL", engine, n, "\n   ", [...new Set(w)].slice(0, 6).join("\n    ")));
  console.log(`${engine}: ${results.length - failed.length}/${results.length} passed`);
  bad += failed.length;
}
for (const [, b] of engines) await b.close();
server.close();
process.exit(bad ? 1 : 0);
