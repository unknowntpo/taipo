#!/usr/bin/env node
/* Opens site/ in real browsers and checks what a visitor would run into. Needs playwright-core and a browser, both given by path:

     PLAYWRIGHT=<playwright-core/index.mjs> CHROME=<chrome-headless-shell> WEBKIT=<pw_run.sh> node scripts/site/check.mjs
     … check.mjs --broken     break the site on purpose, once per check, and make sure each check notices
     … --only <pattern>       only the checks whose name matches

   layout   text on text, text outside its box or the window, split contractions; every width, both languages, 200% root font
   film     the video on the first screen: it plays by itself without sound, only while it is on the screen; the button, less motion, saving data, a browser that
            refuses, a file that does not load, no script; the title, the film and a download button share the first screen
   page     language survives reload, policy links, no script,
            the blue string (one a sentence, bent below the slip, through no letters, ending as the cursor), the single file, words that must not come back,
            text enlarged after layout, as iOS does (Chromium only: Playwright’s WebKit has no text-size-adjust)
   colour   light and dark, every page, both languages, a phone that enlarges text and a desktop: contrast is read from the pixels on the screen,
            not from the styles; the page follows the system at once; paper stays light;
            the button that switches the two, what it remembers, and the first row of the page on phones
   The analytics script is never loaded. chrome-headless-shell cannot decode H.264. There the film is a stand-in that says it plays, so the checks see what the
   page does; WebKit plays the real file. */
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath, pathToFileURL } from "node:url";
import { more } from "./more.mjs";

const { chromium, webkit } = await import(process.env.PLAYWRIGHT || "playwright-core");
const SITE = path.join(path.dirname(fileURLToPath(import.meta.url)), "../../site");
const PAGES = ["/", "/privacy/", ...(more ? Object.keys(more.focus) : [])];
const TYPES = { ".html": "text/html; charset=utf-8", ".js": "text/javascript", ".css": "text/css", ".svg": "image/svg+xml", ".png": "image/png", ".woff2": "font/woff2", ".mp4": "video/mp4", ".webm": "video/webm" };
const server = http.createServer((req, res) => {
  let file = decodeURIComponent(new URL(req.url, "http://x").pathname);
  if (file === "/privacy") { res.writeHead(301, { location: "/privacy/" + new URL(req.url, "http://x").search }); res.end(); return; }
  if (file.endsWith("/")) file += "index.html";
  const at = path.join(SITE, path.normalize(file));
  if (!at.startsWith(SITE) || !fs.existsSync(at)) { res.writeHead(404); res.end(); return; }
  const body = fs.readFileSync(at), head = { "content-type": TYPES[path.extname(at)] || "text/plain", "cache-control": "no-store", "accept-ranges": "bytes" }, part = /^bytes=(\d+)-(\d*)$/.exec(req.headers.range || "");
  if (!part) { res.writeHead(200, head); res.end(body); return; } /* WebKit asks for a video in pieces */
  const from = Number(part[1]), to = Math.min(part[2] ? Number(part[2]) : Infinity, body.length - 1);
  res.writeHead(206, { ...head, "content-range": `bytes ${from}-${to}/${body.length}` });
  res.end(body.subarray(from, to + 1));
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const BASE = `http://127.0.0.1:${server.address().port}`;

const engines = [];
if (process.env.CHROME) engines.push(["chromium", await chromium.launch({ executablePath: process.env.CHROME })]);
if (process.env.WEBKIT) engines.push(["webkit", await webkit.launch({ executablePath: process.env.WEBKIT })]);
if (!engines.length) { console.error("set CHROME and/or WEBKIT"); process.exit(2); }

const later = (ms) => new Promise((done) => setTimeout(done, ms));
/* Waits until the page has stopped scrolling. A click during the scroll would land on something else. */
async function still(page) {
  for (let was = NaN, now = 0; was !== now;) { was = now; await later(250); now = await page.evaluate(() => scrollY); }
}

/* Too many pages at once make a busy machine miss the time limits. The first playback once took 5,019 ms here because
   other work held the processor, not because the site was slow. So open fewer pages when the machine is already busy. */
let free = os.loadavg()[0] > 3 * os.cpus().length ? 5 : 14;
const queue = [];
const enter = () => (free > 0 ? void (free -= 1) : new Promise((go) => queue.push(go)));
const leave = () => { if (queue.length) queue.shift()(); else free += 1; };

/* One visitor. broken = { file, from, to } serves that file with one thing changed. file can be a list: the same change in each of them. */
const files = (broken) => (broken ? [broken.file].flat() : []);
async function visit(browser, { size = [1440, 900], script = true, calm = false, mobile = false, scheme = "light", dots = 1, bent, framed, film, late, broken } = {}, where, work) {
  await enter();
  const context = await browser.newContext({ viewport: { width: size[0], height: size[1] }, javaScriptEnabled: script, isMobile: mobile, hasTouch: mobile, reducedMotion: calm ? "reduce" : "no-preference", colorScheme: scheme, deviceScaleFactor: dots });
  const wrong = [];
  await context.route(/cloudflareinsights/, (r) => r.fulfill({ contentType: "text/javascript", body: "" }));
  if (broken) {
    for (const file of files(broken)) {
      const text = fs.readFileSync(path.join(SITE, file), "utf8");
      if (!text.includes(broken.from)) throw new Error(`nothing to break in ${file}: ${broken.from}`);
      await context.route((url) => ("/" + file).replace(/index\.html$/, "") === url.pathname || url.pathname === "/" + file,
        (r) => r.fulfill({ contentType: TYPES[path.extname(file)], body: text.replaceAll(broken.from, broken.to) }));
    }
  }
  if (bent) { /* a phone that draws text larger than asked: see "the title and the examples fit" */
    const [text, wide] = bent, bend = (file, css = fs.readFileSync(path.join(SITE, file), "utf8")) => (files(broken).includes(file) ? css.replaceAll(broken.from, broken.to) : css)
      .replace(/(\d*\.?\d+)(cqw|cqi)\b/g, (_, n, unit) => n * wide + unit)
      .replace(/font-size:\s*([^;}]+)/g, (all, size) => (/rem|cq|px/.test(size) ? `font-size: calc((${size}) * ${/--fit/.test(size) ? wide : text})` : all)).replace(/font: 400 ([\d.]+rem)/g, (_, size) => `font: 400 calc(${size} * ${text})`)
      .replace(/(--size|--small): ([\d.]+rem)/g, (_, name, size) => `${name}: calc(${size} * ${text})`)
      .replace(/line-height:\s*([\d.]+)px/g, (_, size) => `line-height: ${size * text}px`); /* the phone enlarges these too, but not the height of a box */
    await context.route((url) => url.pathname.endsWith(".css"), (r) => r.fulfill({ contentType: "text/css", body: bend(new URL(r.request().url()).pathname.slice(1)) }));
  }
  if (framed) await context.route((url) => url.pathname === "/frame", (r) => r.fulfill({ contentType: "text/html", body: `<!DOCTYPE html><meta name="viewport" content="width=device-width"><style>body { margin: 0; } iframe { display: block; width: 100%; height: 100vh; border: 0; }</style><iframe src="${where}"></iframe>` }));
  if (late) { /* under a name of its own, or WebKit takes the font from its memory */
    const css = fs.readFileSync(path.join(SITE, "styles.css"), "utf8");
    await context.route((url) => url.pathname === "/styles.css", (r) => r.fulfill({ contentType: "text/css", body: css.replaceAll(".woff2", `.woff2?late=${late}-${Math.random()}`) }));
    await context.route(/\.woff2\?late/, async (r) => { await later(late); await r.continue(); });
  }
  if (film === "missing") await context.route(/\.(mp4|webm)$/, (r) => r.fulfill({ contentType: "video/mp4", body: "not a film" }));
  else if (script) await context.addInitScript(standIn, film);
  const page = await context.newPage();
  page.setDefaultTimeout(8000);
  page.on("pageerror", (e) => wrong.push("script error: " + e.message));
  page.on("console", (m) => { if (m.type() === "error") wrong.push("console: " + m.text()); });
  const is = (name, ok, detail = "") => { if (!ok) wrong.push(name + (detail === "" ? "" : ": " + JSON.stringify(detail))); };
  try {
    await page.goto(framed ? BASE + "/frame" : where.startsWith("file:") ? where : BASE + where);
    if (script) await page.evaluate(() => document.fonts.ready);
    await work(page, is);
  } catch (e) { wrong.push("stopped: " + e.message.split("\n")[0]); }
  await context.close();
  leave();
  return wrong;
}

/* Runs before the page. film: "refused" is a phone that saves power, "saving" a visitor who saves data. */
function standIn(film) {
  if (film === "saving") Object.defineProperty(navigator, "connection", { value: { saveData: true } });
  const media = HTMLMediaElement.prototype;
  if (film === "refused") { media.play = () => Promise.reject(new DOMException("no", "NotAllowedError")); return; }
  if (document.createElement("video").canPlayType('video/mp4; codecs="avc1.64001f"')) return;
  Object.defineProperty(media, "paused", { get() { return !this.going; } });
  media.play = function play() { if (!this.going) { this.going = true; setTimeout(() => { if (this.going) this.dispatchEvent(new Event("playing")); }, 20); } return Promise.resolve(); };
  media.pause = function pause() { this.going = false; };
}

/* ---- layout: compares the boxes of the letters, not the width of the page ---- */
function measure() {
  const out = { overlap: [], outside: [], window: [], split: [], scroll: 0 };
  const root = document.documentElement;
  out.scroll = root.scrollWidth - root.clientWidth;
  const boxes = [];
  const walk = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  for (let n = walk.nextNode(); n; n = walk.nextNode()) {
    const el = n.parentElement;
    if (!n.data.trim() || el.closest("script, style, noscript, svg, .sr, .skip-link, details:not([open]) > :not(summary)")) continue;
    const style = getComputedStyle(el), size = parseFloat(style.fontSize);
    if (style.visibility === "hidden" || style.display === "none") continue;
    const range = document.createRange();
    range.selectNodeContents(n);
    const name = el.closest(".wordmark"), cut = name && getComputedStyle(name).overflowY === "clip" ? name.getBoundingClientRect().bottom : Infinity; // the name steps out whole when the row is full
    for (const r of range.getClientRects()) {
      if (r.width < 1 || r.height < 1 || r.top >= cut) continue;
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
  document.querySelectorAll(".is-slip, .caret, .film-button").forEach((e) => {
    const r = e.getBoundingClientRect(), box = (e.closest("section") || document.body).getBoundingClientRect();
    if (r.width && (r.left < Math.max(0, box.left) || r.right > Math.min(box.right, root.clientWidth))) out.window.push(e.className || "slip");
  });
  return out;
}
/* Every string on the page: its points in the window, and the letters around it. Runs in the page. */
function line() {
  return [...document.querySelectorAll(".strung")].map((box) => {
    const from = box.getBoundingClientRect(), paths = [...box.querySelectorAll(".cord path")].filter((p) => p.getAttribute("d")), thick = paths.length ? parseFloat(getComputedStyle(paths[0]).strokeWidth) : 0;
    const points = paths.length ? paths[0].getAttribute("d").slice(1).split("L").map((v) => v.split(" ").map(Number)).map(([x, y]) => [x + from.left, y + from.top]) : [[0, 0], [0, 0]];
    const letters = [], range = document.createRange(), walk = document.createTreeWalker(box, NodeFilter.SHOW_TEXT); let em = 0;
    for (let n = walk.nextNode(); n; n = walk.nextNode()) {
      if (!n.data.trim() || getComputedStyle(n.parentElement).visibility === "hidden") continue;
      for (let i = 0; i < n.length; i += 1) {
        range.setStart(n, i); range.setEnd(n, i + 1);
        const r = range.getBoundingClientRect(), size = r.height / 1.448, mid = r.top + r.height / 2; /* 1.448: how tall Noto Sans TC makes a line of one em */
        if (n.data[i] > "\u3000" && n.parentElement.closest(".said")) em ||= r.width;
        if (n.data[i].trim()) letters.push([n.data[i], r.left, r.right, mid - size * 0.44, mid + size * (/[gjpqy]/.test(n.data[i]) ? 0.68 : 0.5), !!n.parentElement.closest(".said")]);
      }
    }
    const through = new Set(), bends = [], base = points[0][1], said = letters.filter((l) => l[5]), rows = said.map((l) => l[3]).sort((a, b) => a - b).filter((top, i, all) => !i || top - all[i - 1] > em / 2).length; let sharp = 0, right = 0;
    points.forEach(([x, y], i) => {
      right = Math.max(right, x + thick / 2);
      if (i) { /* a long straight piece has no points in between */
        const [px, py] = points[i - 1], steps = Math.ceil(Math.hypot(x - px, y - py) / 3);
        for (let k = 0; k <= steps; k += 1) { const qx = px + (x - px) * k / (steps || 1), qy = py + (y - py) * k / (steps || 1); letters.forEach(([t, l, r, top, low]) => { if (qx + thick / 2 > l + 1 && qx - thick / 2 < r - 1 && qy + thick / 2 > top && qy - thick / 2 < low) through.add(t); }); }
      }
      if (i > 1) { const [a, b] = [points[i - 2], points[i - 1]], u = [b[0] - a[0], b[1] - a[1]], v = [x - b[0], y - b[1]], size = Math.hypot(...u) * Math.hypot(...v); if (Math.hypot(...u) > 0.6 && Math.hypot(...v) > 0.6) sharp = Math.max(sharp, Math.acos(Math.min(1, Math.max(-1, (u[0] * v[0] + u[1] * v[1]) / size))) * 180 / Math.PI); }
      const before = points[i - 1], after = points[i + 1]; /* lowest point of a dip */
      if (before && after && y - base > 2 && y >= before[1] && y > after[1]) bends.push([x, y - base]);
    });
    const at = box.querySelector(".at"), slip = at && at.getBoundingClientRect(), bar = box.querySelector(".caret").getBoundingClientRect(), hint = box.querySelector(".slip"), note = hint && hint.getBoundingClientRect(), end = points[points.length - 1], up = points[points.length - 2], last = said[said.length - 1];
    return { em, thick, through: [...through], bends, sharp: Math.round(sharp), right: Math.round(right), visible: document.documentElement.clientWidth, paths: paths.length, rows: Math.max(1, rows), base, low: last[4], at: at ? at.textContent : "", slip: slip ? (slip.left + slip.right) / 2 : -1,
      first: points[0][0], end, standing: Math.abs(end[0] - up[0]) < 0.5 && up[1] - end[1] > em * 0.8 && end[1] <= last[3] + 1 && end[0] > last[2], caret: (bar.left + bar.right) / 2, note: note ? [note.left, note.right, note.top] : null };
  });
}
const settle = (page) => page.evaluate(() => document.getAnimations().forEach((a) => { try { a.finish(); } catch { a.cancel(); } })).then(() => later(80));

async function layout(browser, size, lang, scale, broken) {
  const tell = [];
  for (const where of PAGES) {
    tell.push(...await visit(browser, { size, broken }, where + (lang === "en" ? "?lang=en" : ""), async (page, is) => {
      await grow(page, scale);
      const look = async (when) => {
        await settle(page);
        const m = await page.evaluate(measure);
        is("scrolls sideways " + when, m.scroll <= 0, m.scroll);
        for (const k of ["overlap", "outside", "window", "split"]) is(`${k} ${when}`, !m[k].length, m[k].slice(0, 4));
      };
      await later(120);
      await look("at rest " + where);
      is("skip link shows before it has focus", await page.evaluate(() => document.querySelector(".skip-link").getBoundingClientRect().bottom <= 0));
      if (where === "/privacy/") return;
      await page.evaluate(() => document.querySelectorAll("details").forEach((d) => { d.open = true; }));
      await look("everything open " + where);
      if (where !== "/") return;
      await page.click(".hero .film-button:visible");
      await look("film stopped");
      if (size[0] >= 1152 && scale === 1) {
        await page.evaluate(() => scrollTo({ top: 0, behavior: "instant" }));
        is("download button below the first screen", await page.evaluate(() => [...document.querySelectorAll(".hero-say .button")].filter((b) => b.offsetParent).every((b) => b.getBoundingClientRect().bottom <= innerHeight)));
      }
      const lead = await page.evaluate(() => { const e = document.querySelector(".hero-say"); return getComputedStyle(document.querySelector(".hero .wrap")).display === "grid" ? Math.round(e.getBoundingClientRect().width / parseFloat(getComputedStyle(e).fontSize)) : 99; });
      is("squeezed into two columns", lead >= 16, lead);
      if (size[0] < 600) is("iPhone first on a phone", await page.evaluate(() => [...document.querySelectorAll(".hero-say .button")].find((b) => b.offsetParent).href.includes("apps.apple.com")));
    }));
  }
  return tell;
}

const grow = async (page, scale) => { if (scale !== 1) await page.addStyleTag({ content: `html { font-size: ${scale * 100}%; }` }); };
/* the same visit for every size, both languages, 100% and 200% letters */
async function each(sizes, broken, work) { /* on a broken site the smallest size is enough */
  const all = (broken ? sizes.slice(0, 1) : sizes).flatMap((size) => ["zh", "en"].flatMap((lang) => [1, 2].map((scale) => [size, lang, scale])));
  return (await Promise.all(all.map(async ([size, lang, scale]) => (await work(size, lang, scale)).map((w) => `${size.join("x")} ${lang} ${scale * 100}%: ${w}`)))).flat();
}

/* ---- colour: every number comes from screenshots. One without letters, lines and underlines, one with the letters only, one as a visitor sees it. ---- */
const lowest = {}; /* the lowest contrast seen, per colour scheme and kind; printed at the end */
const BARE = "* { text-decoration-color: transparent !important; } .cord { visibility: hidden !important; }", BLANK = BARE + " * { color: transparent !important; }";
async function shots(page, area) {
  const all = [];
  for (const css of [BLANK, BARE, ""]) {
    const style = css && await page.evaluateHandle((text) => document.head.appendChild(Object.assign(document.createElement("style"), { textContent: text })), css);
    all.push((await page.screenshot({ fullPage: true, clip: area })).toString("base64"));
    if (style) await style.evaluate((e) => e.remove());
  }
  return all;
}
/* Runs in the page. Returns [kind, what, contrast, contrast needed] for everything in this part of the page. */
async function readColours([pngs, top, wide, dots, dark]) {
  const pics = await Promise.all(pngs.map(async (png) => {
    const img = await createImageBitmap(new Blob([Uint8Array.from(atob(png), (c) => c.charCodeAt(0))], { type: "image/png" })), c = document.createElement("canvas").getContext("2d");
    c.canvas.width = img.width; c.canvas.height = img.height; c.drawImage(img, 0, 0);
    return c.getImageData(0, 0, img.width, img.height);
  }));
  const [blank, words, seen] = pics, high = blank.height / dots, out = [];
  const lum = (r, g, b) => [r, g, b].reduce((sum, v, i) => { v /= 255; return sum + [0.2126, 0.7152, 0.0722][i] * (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4); }, 0);
  const at = (pic, x, y) => { const px = Math.max(0, Math.min(pic.width - 1, Math.floor(x * dots))), py = Math.max(0, Math.min(pic.height - 1, Math.floor((y - top) * dots))), i = 4 * (py * pic.width + px); return lum(pic.data[i], pic.data[i + 1], pic.data[i + 2]); };
  const ratio = (a, b) => (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05), here = (y) => y >= top + 6 && y < top + high - 6 || (top === 0 && y >= 0 && y < 6);
  const box = (e) => { const r = e.getBoundingClientRect(); return { left: r.left + scrollX, right: r.right + scrollX, top: r.top + scrollY, low: r.bottom + scrollY, wide: r.width, mid: (r.top + r.bottom) / 2 + scrollY }; };
  const shown = (e) => e.checkVisibility({ visibilityProperty: true, checkVisibilityCSS: true }) && !e.closest(".sr, .skip-link, details:not([open]) > :not(summary)");
  /* the best of the few pixels across a thin line, against what lies beside it */
  const edge = (kind, what, x, y, dx, dy, need = 3) => { if (!here(y)) return; const beside = at(seen, x - 4 * dx, y - 4 * dy); out.push([kind, what, Math.max(...[-1, -0.5, 0, 0.5, 1, 1.5].map((d) => ratio(at(seen, x + d * dx, y + d * dy), beside))), need]); };

  const walk = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT), range = document.createRange();
  for (let n = walk.nextNode(); n; n = walk.nextNode()) {
    const e = n.parentElement;
    if (!n.data.trim() || e.closest("script, style, noscript, svg") || !shown(e)) continue;
    const style = getComputedStyle(e), size = parseFloat(style.fontSize), large = size >= 24 || (size >= 18.66 && style.fontWeight >= 700);
    range.selectNodeContents(n);
    for (const r of range.getClientRects()) {
      const y = r.top + scrollY, pre = e.closest("pre"), right = Math.min(wide, pre ? pre.getBoundingClientRect().right : wide, r.right);
      if (r.width < 2 || r.height < 2 || !here(y) || !here(y + r.height)) continue;
      if (e.matches(".wordmark") && r.top >= e.getBoundingClientRect().bottom - 1) continue; /* put away as a whole where the row is short, see "the first row holds on phones" */
      let best = 1;
      for (let py = y; py < y + r.height; py += 1 / dots) for (let px = Math.max(0, r.left); px < right; px += 1 / dots) { const a = at(words, px, py), b = at(blank, px, py); if (a !== b) best = Math.max(best, ratio(a, b)); }
      out.push(["text", n.data.trim().slice(0, 16), best, large ? 3 : 4.5]);
    }
  }
  document.querySelectorAll(".cord path").forEach((path) => {
    const from = box(path.ownerSVGElement), long = path.getTotalLength();
    for (let i = 1; i < 20; i += 1) { const p = path.getPointAtLength(long * i / 20), x = from.left + p.x, y = from.top + p.y; if (x > 1 && here(y)) out.push(["line", "the string", ratio(at(seen, x, y), at(blank, x, y)), 3]); }
  });
  document.querySelectorAll(".button").forEach((e) => { if (shown(e)) { const b = box(e); edge("line", "button " + e.textContent.trim().slice(0, 12), b.left, b.mid, 1, 0); } });
  document.querySelectorAll(".wordmark").forEach((e) => { const b = box(e); edge("line", "the icon’s edge", b.left, b.mid, 1, 0); });
  document.querySelectorAll(".theme svg").forEach((e) => { /* the moon or the sun: its darkest or lightest pixel against the corner of its box */
    const b = box(e), none = at(seen, b.left + 1, b.top + 1); let best = 1; if (!b.wide || !here(b.top)) return;
    for (let y = b.top; y < b.low; y += 1 / dots) for (let x = b.left; x < b.right; x += 1 / dots) best = Math.max(best, ratio(at(seen, x, y), none));
    out.push(["line", "the light/dark button", best, 3]);
  });
  if (dark) { /* the light page had these before; the dark one needs them to tell its parts from each other */
    document.querySelectorAll(".fix, .fold, .plain-list li").forEach((e) => { if (shown(e)) { const b = box(e); edge("line", "rule above " + e.textContent.trim().slice(0, 8), b.left + 6, b.top, 0, 1); } });
    document.querySelectorAll("section.ground-ink").forEach((e) => { const b = box(e); edge("line", "top of " + e.id, 4, b.top, 0, 1); edge("line", "bottom of " + e.id, 4, b.low - 1, 0, -1); });
    document.querySelectorAll(".film").forEach((e) => { const b = box(e); if (b.wide) edge("line", "bottom of the film", b.left + 40, b.low, 0, -1); });
    document.querySelectorAll(".foot").forEach((e) => edge("line", "top of the footer", 4, box(e).top, 0, 1));
    const films = [...document.querySelectorAll(".film-frame, .sign")].map(box); /* a film has its own colours */
    for (let y = top + 3; y < top + high; y += 40) { if (films.some((film) => y + 8 > film.top && y < film.low)) continue; const l = Math.min(at(blank, 4, y), at(blank, 4, y + 8)); if (l > 0.08) { out.push(["slab", "bright at " + y, 1, 0]); break; } }
  }
  return out;
}
async function colours(page, is, scheme, wide, dots) {
  await page.evaluate(() => document.querySelectorAll("details").forEach((d) => { d.open = true; }));
  await later(150);
  const high = await page.evaluate(() => document.documentElement.scrollHeight), all = [], part = 3000;
  for (let y = 0; y < high; y += part - 100) all.push(...await page.evaluate(readColours, [await shots(page, { x: 0, y, width: wide, height: Math.min(part, high - y) }), y, wide, dots, scheme === "dark"]));
  for (const [kind, what, got] of all) { const key = scheme + " " + kind; if (kind !== "slab" && (!lowest[key] || got < lowest[key][0])) lowest[key] = [got, what]; }
  is(`${scheme}: a field that is not dark`, !all.some(([kind]) => kind === "slab"), all.filter(([kind]) => kind === "slab").map(([, what]) => what));
  is(`${scheme}: too little contrast`, all.filter(([kind]) => kind === "text").length > 20 && all.every(([, , got, need]) => got >= need), all.filter(([, , got, need]) => got < need).map(([, what, got]) => [what, Math.round(got * 100) / 100]).slice(0, 6));
}
const same = async (page, one, two) => (one.equals(two) ? 0 : page.evaluate(async (pngs) => { /* the share of pixels that differ */
  const [a, b] = await Promise.all(pngs.map(async (png) => { const img = await createImageBitmap(new Blob([Uint8Array.from(atob(png), (c) => c.charCodeAt(0))], { type: "image/png" })), c = document.createElement("canvas").getContext("2d"); c.canvas.width = img.width; c.canvas.height = img.height; c.drawImage(img, 0, 0); return c.getImageData(0, 0, img.width, img.height).data; }));
  if (a.length !== b.length) return 1;
  let n = 0; for (let i = 0; i < a.length; i += 4) if (Math.abs(a[i] - b[i]) + Math.abs(a[i + 1] - b[i + 1]) + Math.abs(a[i + 2] - b[i + 2]) > 24) n += 1;
  return n / (a.length / 4);
}, [one.toString("base64"), two.toString("base64")]));
/* What the film does now. */
const reel = (page, which) => page.evaluate((which) => {
  const film = document.querySelector(which), v = film.querySelector("video"), b = film.querySelector(".film-button"), box = film.getBoundingClientRect(), r = b.getBoundingClientRect(), still = film.querySelector(".film-still");
  return { paused: v.paused, picture: Number(getComputedStyle(v).opacity) === 1, still: still.complete && still.naturalWidth > 0 && still.getClientRects().length > 0 && still.checkVisibility({ visibilityProperty: true, opacityProperty: true, checkVisibilityCSS: true, checkOpacity: true }), loud: !v.muted, loop: v.loop, inline: v.playsInline, controls: v.controls, name: r.width ? b.textContent.trim() : "", button: [r.width, r.height].map(Math.round), film: [box.width, box.height].map(Math.round), src: v.currentSrc };
}, which);
const LOOKS = [["/", "zh", 420], ["/", "en", 1440], ["/", "zh", 1440], ["/", "en", 420], ["/privacy/", "zh", 420], ["/privacy/", "en", 1440], ["/privacy/", "zh", 1440], ["/privacy/", "en", 420], ...(more ? more.looks : [])];

const PAGE = {
  async "light and dark can be read everywhere"(browser, broken) {
    const wrong = [];
    for (const [at, lang, wide] of broken ? LOOKS.slice(0, 1) : LOOKS) for (const scheme of ["light", "dark"]) wrong.push(...(await visit(browser, { size: [wide, 912], dots: wide === 420 ? 2 : 1, calm: true, scheme, bent: wide === 420 ? [1.235, 1.53] : undefined, broken }, at + (lang === "en" ? "?lang=en" : ""), async (page, is) => {
      await later(300);
      await colours(page, is, scheme, wide, wide === 420 ? 2 : 1);
    })).map((w) => `${at} ${lang} ${wide} ${w}`));
    return wrong;
  },
  async "light and dark can be read without script"(browser, broken) {
    return (await Promise.all(PAGES.map((at) => visit(browser, { size: [420, 912], script: false, scheme: "dark", dots: 2, broken }, at, (page, is) => colours(page, is, "dark", 420, 2))))).flat();
  },
  /* The frame around what the keyboard is on, on every ground, and the letters someone has selected. */
  async "focus and selection show in light and dark"(browser, broken) {
    return (await Promise.all(["light", "dark"].flatMap((scheme) => PAGES.map((at) => visit(browser, { size: [1440, 900], calm: true, scheme, broken }, at, async (page, is) => {
      const picks = at === "/" ? [".skip-link", ".nav a", ".theme", ".hero-say .button:not(.button-line)", ".hero-say .button-line", ".film-button", "[data-part=voice]", "#privacy a", "#download .button", ".fold summary", ".foot-links a"] : more && more.focus[at] ? more.focus[at] : [".skip-link", ".langs button", ".theme", ".lang-zh .button", "main .lang-zh a"];
      await page.keyboard.press("Tab");
      const read = async (area, work, more) => page.evaluate(`(async () => { const bytes = Uint8Array.from(atob(${JSON.stringify((await page.screenshot({ clip: area })).toString("base64"))}), (c) => c.charCodeAt(0)), img = await createImageBitmap(new Blob([bytes], { type: "image/png" })), c = document.createElement("canvas").getContext("2d"); c.canvas.width = img.width; c.canvas.height = img.height; c.drawImage(img, 0, 0); const d = c.getImageData(0, 0, img.width, img.height).data, lum = (i) => [0.2126, 0.7152, 0.0722].reduce((s, w, k) => { const v = d[i + k] / 255; return s + w * (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4); }, 0), ratio = (a, b) => (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05); return (${work})(lum, ratio, img.width, img.height, d); })()`);
      for (const pick of picks) {
        const r = await page.evaluate((sel) => { const e = [...document.querySelectorAll(sel)].find((x) => x.getClientRects().length); e.scrollIntoView({ block: "center", behavior: "instant" }); e.focus({ preventScroll: true }); const b = e.getClientRects()[0]; return { left: b.left, mid: (b.top + b.bottom) / 2, on: document.activeElement === e }; }, pick);
        await later(120);
        /* from 9 px outside to the edge of the box: the frame is 3 px wide and stands 3 px away */
        const got = await read({ x: Math.round(r.left) - 9, y: Math.round(r.mid), width: 9, height: 1 }, (lum, ratio) => ratio(lum(4 * 4), lum(0)));
        is(`${scheme} ${at}: no frame around ${pick}`, r.on && got >= 3, got);
        const key = scheme + " focus"; if (!lowest[key] || got < lowest[key][0]) lowest[key] = [got, pick];
      }
      if (scheme === "light") return; /* the browser’s own colours, as before */
      const area = await page.evaluate(() => { document.activeElement.blur(); const e = [...document.querySelectorAll("h1")].find((x) => x.getClientRects().length); e.scrollIntoView({ block: "center", behavior: "instant" }); getSelection().selectAllChildren(e); const b = e.getBoundingClientRect(); return { x: Math.round(b.left) + 2, y: Math.round(b.top) + 12, width: 180, height: 50 }; });
      await later(150);
      const [text, field] = await read(area, (lum, ratio, w, h, d) => { const n = {}; for (let i = 0; i < d.length; i += 4) { const k = [d[i], d[i + 1], d[i + 2]].join(); n[k] = (n[k] || 0) + 1; } const top = Object.entries(n).sort((a, b) => b[1] - a[1]).slice(0, 2).map(([k]) => k.split(",").map(Number)); const l = (c) => [0.2126, 0.7152, 0.0722].reduce((s, q, k) => { const v = c[k] / 255; return s + q * (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4); }, 0); return [ratio(l(top[0]), l(top[1])), Math.max(...top.map((c) => ratio(l(c), l([20, 21, 24]))))]; });
      is(`${at}: selected letters`, text >= 4.5 && field >= 3, [text, field]);
    }))))).flat();
  },
  /* The system changes its colours: nothing is loaded again, the film goes on, and what is left looks exactly like a page that was dark from the start. And back. */
  async "the page follows the system at once"(browser, broken) {
    const fresh = {}; /* The note under the bend may land one pixel higher or lower on each load, and moves the page with it. Leave it out of the pictures. The still of a film has one set of colours and WebKit may not have drawn it yet, or draws its edges a little differently each time: "the film" checks look at it. */
    const picture = async (page) => { const style = await page.addStyleTag({ content: ".slip { position: absolute !important; visibility: hidden !important; } .film-still { visibility: hidden !important; }" }); await later(150); const png = await page.screenshot({ fullPage: true }); await style.evaluate((e) => e.remove()); return png; };
    return [...(await Promise.all(["light", "dark"].map((scheme) => visit(browser, { size: [420, 912], calm: true, scheme }, "/", async (page) => { await later(200); fresh[scheme] = await picture(page); })))).flat(),
      ...await visit(browser, { size: [420, 912], calm: true, broken }, "/", async (page, is) => {
        await later(200);
        const string = () => page.evaluate(() => [...document.querySelectorAll(".cord path")].map((p) => p.getAttribute("d")).join()), before = await string();
        await page.evaluate(() => { window.mark = 1; });
        await page.emulateMedia({ colorScheme: "dark" }); await later(200);
        const dark = await same(page, await picture(page), fresh.dark);
        is("after the change it is not the dark page", dark < 0.0005, dark);
        await page.emulateMedia({ colorScheme: "light" }); await later(200);
        const light = await same(page, await picture(page), fresh.light);
        is("and back it is not the light page", light < 0.0005, light);
        is("loaded again, or the string moved", await page.evaluate(() => window.mark === 1) && await string() === before);
      }),
      ...await visit(browser, { size: [420, 912], broken }, "/", async (page, is) => {
        await page.waitForFunction(() => document.querySelector("#film-phone").matches(".has-picture"));
        await page.emulateMedia({ colorScheme: "dark" }); await later(200);
        is("the film stopped", !(await reel(page, "#film-phone")).paused);
      })];
  },
  async "paper stays light"(browser, broken) {
    return (await Promise.all(PAGES.map((at) => visit(browser, { size: [800, 900], calm: true, broken }, at, async (page, is) => {
      await page.emulateMedia({ media: "print", colorScheme: "light" }); await later(200);
      const light = await page.screenshot();
      await page.emulateMedia({ media: "print", colorScheme: "dark" }); await later(200);
      const share = await same(page, light, await page.screenshot());
      is(at + ": a dark system prints another page", share < 0.0005, share);
    })))).flat();
  },
  /* What the browser draws around the page. Values that another version of the site might have stored change nothing. */
  async "the browser is told about both colours"(browser, broken) {
    return (await Promise.all(["light", "dark"].flatMap((scheme) => PAGES.map((at) => visit(browser, { scheme, broken }, at, async (page, is) => {
      await page.evaluate(() => { for (const key of ["theme", "data-theme", "color-scheme", "themeToggle"]) for (const store of [localStorage, sessionStorage]) store.setItem(key, matchMedia("(prefers-color-scheme: dark)").matches ? "light" : "dark"); localStorage.setItem("taipo-theme", "sepia"); });
      await page.reload();
      const m = await page.evaluate(async () => {
        const meets = (e) => !e.media || matchMedia(e.media).matches, icons = [...document.querySelectorAll('link[rel="icon"]')].filter(meets), hex = (c) => "#" + c.match(/\d+/g).slice(0, 3).map((v) => (+v).toString(16).padStart(2, "0")).join("");
        return { bars: [...document.querySelectorAll('meta[name="theme-color"]')].filter(meets).map((e) => e.content.toLowerCase()), page: hex(getComputedStyle(document.body).backgroundColor), scheme: getComputedStyle(document.documentElement).colorScheme,
          icon: icons[0].getAttribute("href"), icons: icons.length, there: (await fetch(icons[0].href)).ok };
      });
      is(`${scheme} ${at}: the bar is not the page’s colour`, m.bars.length === 1 && m.bars[0] === m.page && (scheme === "dark") === (m.page === "#141518"), m.bars.concat(m.page));
      is(`${scheme} ${at}: form controls and scroll bars`, m.scheme === scheme, m.scheme);
      is(`${scheme} ${at}: tab icon`, m.icons === 1 && m.there && m.icon.endsWith(scheme === "dark" ? "taipo-mark-dark.svg" : "taipo-mark.svg"), m.icon);
    }))))).flat();
  },
  /* Light or dark system, both pages. One press: the other colour, remembered on the other page and in the other language. One more: the system’s colour,
     nothing remembered, and the page follows the system again. */
  async "the button switches light and dark"(browser, broken) {
    const now = () => { const meets = (e) => !e.media || matchMedia(e.media).matches, dark = getComputedStyle(document.body).backgroundColor === "rgb(20, 21, 24)", bars = [...document.querySelectorAll('meta[name="theme-color"]')].filter(meets).map((e) => e.content).join(), icon = [...document.querySelectorAll('link[rel="icon"]')].filter(meets).map((e) => e.getAttribute("href")).join();
      return { colour: dark ? "dark" : "light", around: getComputedStyle(document.documentElement).colorScheme + " " + bars + " " + /mark-dark/.test(icon) + icon.split(",").length, kept: localStorage.getItem("taipo-theme"), names: [...document.querySelectorAll(".theme svg")].filter((e) => e.checkVisibility()).map((e) => e.getAttribute("aria-label")).join() }; };
    const AROUND = { light: "light #FFFFFF false1", dark: "dark #141518 true1" }, NAME = { zh: { light: "切換成深色", dark: "切換成淺色" }, en: { light: "Switch to dark", dark: "Switch to light" } };
    return (await Promise.all(["light", "dark"].flatMap((system) => PAGES.map((at) => visit(browser, { size: [420, 912], calm: true, scheme: system, broken }, at, async (page, is) => {
      const other = system === "light" ? "dark" : "light", expect = async (when, colour, kept, lang = "zh") => { const m = await page.evaluate(now); is(`${system} system ${at} ${when}`, m.colour === colour && m.around === AROUND[colour] && m.kept === kept && m.names === NAME[lang][colour] && await page.getByRole("button", { name: NAME[lang][colour], exact: true }).count() === 1, m); };
      await expect("at first", system, null);
      await page.click(".theme"); await expect("one press", other, other);
      await page.click('[data-set-lang="en"]'); await expect("in English", other, other, "en");
      /* every frame of the next page, with a slow style sheet: never the other colour first */
      await page.addInitScript(() => { window.frames_ = []; const look = () => { if (document.body) window.frames_.push(getComputedStyle(document.body).backgroundColor); if (window.frames_.length < 40) requestAnimationFrame(look); }; requestAnimationFrame(look); });
      await page.route("**/styles.css", async (r) => { await later(250); await r.fallback(); });
      await page.goto(BASE + (at === "/" ? "/privacy/" : "/")); await later(400);
      await expect("on the other page", other, other);
      const seen = await page.evaluate(() => [...new Set(window.frames_)]); is(`${system} system ${at} it flashes`, seen.length === 1, seen);
      await page.goto(BASE + at); await later(300); await expect("back again", other, other);
      const flash = await page.evaluate(() => [...new Set(window.frames_)]); is(`${system} system ${at} it flashes on the way back`, flash.length === 1, flash);
      await page.emulateMedia({ colorScheme: other }); await expect("the system changes, the pick stays", other, other);
      await page.emulateMedia({ colorScheme: system });
      const second = await page.context().newPage(); await second.goto(BASE + "/privacy/");
      await page.click(".theme"); await later(250); await expect("two presses", system, null);
      is(`${system} system ${at} the other tab`, (await second.evaluate(now)).colour === system); /* it closes with the visit: closing it alone never returns in Playwright’s WebKit */
      await page.emulateMedia({ colorScheme: other }); await expect("it follows the system again", other, null);
      await page.focus(".theme"); await page.keyboard.press("Enter"); await expect("by keyboard", system, system);
    }))))).flat();
  },
  async "a picked colour looks the same, strings and paper too"(browser, broken) {
    const fresh = {}, picture = async (page) => { const style = await page.addStyleTag({ content: ".slip { position: absolute !important; visibility: hidden !important; } .film-still { visibility: hidden !important; }" }); await page.mouse.move(5, 500); await page.evaluate(() => document.activeElement.blur()); await later(200); const png = await page.screenshot({ fullPage: true }); await style.evaluate((e) => e.remove()); return png; };
    for (const scheme of ["light", "dark"]) await visit(browser, { size: [420, 912], calm: true, scheme }, "/", async (page) => { await later(200); fresh[scheme] = await picture(page); await page.emulateMedia({ media: "print" }); fresh.paper = await page.screenshot(); });
    return (await Promise.all([["light", "dark"], ["dark", "light"]].map(([system, other]) => visit(browser, { size: [420, 912], calm: true, scheme: system, broken }, "/", async (page, is) => {
      const string = () => page.evaluate(() => [...document.querySelectorAll(".cord path")].map((p) => p.getAttribute("d")).join()), before = await string();
      await page.click(".theme");
      const share = await same(page, await picture(page), fresh[other]);
      is(`${other} picked on a ${system} system is another picture`, share < 0.0005, share);
      is("the string moved", before.length > 100 && await string() === before);
      await page.emulateMedia({ media: "print" }); await later(150);
      const paper = await same(page, await page.screenshot(), fresh.paper);
      is(`${other} picked: another page on paper`, paper < 0.0005, paper);
    })))).flat();
  },
  /* Private windows and embedded frames may refuse storage, for reading or only for writing. */
  async "the button works where nothing can be stored"(browser, broken) {
    return (await Promise.all(["read", "write"].flatMap((block) => PAGES.map((at) => visit(browser, { size: [420, 912], calm: true, broken }, at, async (page, is) => {
      await page.addInitScript((kind) => {
        if (kind === "read") Object.defineProperty(window, "localStorage", { get() { throw new DOMException("denied", "SecurityError"); } });
        else Storage.prototype.setItem = Storage.prototype.removeItem = () => { throw new DOMException("full", "QuotaExceededError"); };
      }, block);
      await page.reload();
      const colour = () => page.evaluate(() => getComputedStyle(document.body).backgroundColor);
      const seen = [await colour()]; for (let i = 0; i < 2; i += 1) { await page.click(".theme"); seen.push(await colour()); }
      is(`${block} refused ${at}`, seen.join(" ") === "rgb(255, 255, 255) rgb(20, 21, 24) rgb(255, 255, 255)", seen);
    }))))).flat();
  },
  /* One row on every phone from 331 wide, and from 352 when the phone draws text larger: download, the other language and the colour.
     The name beside the icon gives way first, as a whole. */
  async "the first row holds on phones"(browser, broken) {
    const jobs = [[1, 1], [1.235, 1.53]].flatMap((bent) => PAGES.flatMap((at) => ["zh", "en"].map((lang) => [bent, at, lang])));
    return (await Promise.all((broken ? jobs.slice(2 * PAGES.length, 2 * PAGES.length + 2) : jobs).map(([bent, at, lang]) => visit(browser, { size: [420, 700], calm: true, bent, broken }, at + (lang === "en" ? "?lang=en" : ""), async (page, is) => {
      for (const wide of [...(bent[0] === 1 ? [331] : []), 352, 375, 390, 402, 420, 430, 440]) {
        await page.setViewportSize({ width: wide, height: 700 }); await later(60);
        const m = await page.evaluate(() => {
          const row = document.querySelector(".masthead"), mark = document.querySelector(".wordmark"), range = document.createRange(); range.selectNodeContents(mark);
          const word = range.getBoundingClientRect(), box = mark.getBoundingClientRect(), all = [...row.querySelectorAll("a, button")].filter((e) => e.offsetParent).map((e) => e.getBoundingClientRect()), theme = document.querySelector(".theme").getBoundingClientRect(), low = Math.max(...all.map((r) => r.bottom)), top = Math.min(...all.map((r) => r.top));
          const mid = (r) => (r.top + r.bottom) / 2, name = mid(word), seen = (q) => [...document.querySelectorAll(q)].filter((e) => e.offsetParent), lang = seen(".langs button")[0]; range.selectNodeContents(lang);
          return { level: Math.abs(name - mid(range.getBoundingClientRect())), high: low - top, scroll: document.documentElement.scrollWidth - innerWidth, right: Math.max(...all.map((r) => r.right)), theme: [theme.width, theme.height, theme.right], word: word.top >= box.bottom - 1 ? "away" : word.right <= box.right + 1 && word.bottom <= box.bottom + 8 ? "whole" : "cut", named: /Taipo/.test(mark.getAttribute("aria-label") || mark.textContent), menu: seen(".nav a").map((e) => e.innerText.trim()).join(), small: all.filter((b) => b.width < 44 || b.height < 44).length, others: seen(".langs button").length };
        });
        is(`${wide} ${at} ${lang} ×${bent[0]}`, m.high < 58 && m.scroll <= 0 && m.right <= wide - 19 && m.theme[0] >= 44 && m.theme[1] >= 44 && m.theme[2] === m.right && m.word !== "cut" && (m.word === "away" || m.level < 1) && m.named && m.menu === [lang === "zh" ? "下載" : "Get", ...(more ? more.menu.map((x) => x[lang === "zh" ? 1 : 2]) : [])].join() && !m.small && m.others === 1, m);
      }
    })))).flat();
  },
  /* From the smaller page back home, with the colour and the language that were picked. No link of the menu is the page itself, so none is marked as the current one. */
  async "the way back home keeps the language and the colour"(browser, broken) {
    const jobs = [[352, 764], [1440, 900]].flatMap((size) => ["zh", "en"].map((lang) => [size, lang]));
    return (await Promise.all(jobs.map(([size, lang]) => visit(browser, { size, calm: true, broken }, "/privacy/" + (lang === "en" ? "?lang=en" : ""), async (page, is) => {
      const when = `${size[0]} ${lang}: `, ask = lang === "en" ? "?lang=en" : "", other = lang === "en" ? "zh" : "en", dark = "rgb(20, 21, 24)";
      const read = () => page.evaluate(() => ({ lang: document.documentElement.dataset.lang, paper: getComputedStyle(document.body).backgroundColor, here: [...document.querySelectorAll("[aria-current]")].map((e) => e.textContent.trim()).join(), title: [...document.querySelectorAll("h1")].filter((e) => e.offsetParent).length }));
      await page.click(".theme");
      const m = await read();
      is(when + "/privacy/ has a link marked as the page already", m.here === "", m.here);
      is(when + "the language, the colour or the title", m.lang === lang && m.paper === dark && m.title === 1, m);
      await page.focus(`[data-set-lang="${other}"]`); await page.keyboard.press("Enter"); await later(100);
      is(when + "the other language", (await read()).lang === other && /\/privacy\/(\?lang=en)?$/.test(page.url()), page.url());
      is(when + "the focus is lost with the button", await page.evaluate(() => !!document.activeElement.dataset.setLang && !!document.activeElement.offsetParent));
      await page.click(`[data-set-lang="${lang}"]`); await later(100);
      await Promise.all([page.waitForURL((url) => url.pathname === "/", { waitUntil: "commit", timeout: 4000 }).catch(() => {}), page.click(".wordmark")]); await page.waitForLoadState(); await later(150);
      const back = await read();
      is(when + "back home", page.url() === BASE + "/" + ask && back.lang === lang && back.paper === dark, [page.url(), back]);
      is(when + "/ has a link marked as the page already", back.here === "", back.here);
    })))).flat();
  },
  /* The menu has these links and no other. Every link and file on a page is there, and so is the place on the page. Every file of the site can be reached
     from the first page, so nothing is published that no page speaks of. An address without a page answers "not found". */
  async "every link leads somewhere, and every file is reached"(browser, broken) {
    const wrong = [], is = (what, ok, more) => { if (!ok) wrong.push(what + (more === undefined ? "" : ": " + JSON.stringify(more))); };
    const read = (file) => { const text = fs.readFileSync(path.join(SITE, file), "utf8"); return files(broken).includes(file) ? text.replaceAll(broken.from, broken.to) : text; };
    const all = fs.readdirSync(SITE, { recursive: true, withFileTypes: true }).filter((e) => e.isFile() && e.name !== ".DS_Store").map((e) => path.relative(SITE, path.join(e.parentPath, e.name)));
    const seen = new Set(["index.html", "appcast.xml"]), todo = ["index.html"]; /* the Mac app asks for appcast.xml */
    for (const file of todo) {
      const text = read(file).replace(/<!--[^]*?-->/g, ""), from = "https://taipo.dev/" + file.replace(/index\.html$/, "");
      const links = file.endsWith(".css") ? [...text.matchAll(/url\("?([^")]+)"?\)/g)] : [...text.matchAll(/\s(?:href|src|poster|content)=\\?["']((?:https:\/\/taipo\.dev|[./?]|#(?![\dA-F]{6}["'])|assets\/|[\w-]+(?:\/|\.(?:css|js|html|png)))[^"'\\]*)/g)];
      for (const [, link] of links) {
        if (link.startsWith("data:") || (file.endsWith(".js") && link.includes("${"))) continue;
        const url = new URL(link, file.endsWith(".js") ? "https://taipo.dev/" : from); if (url.origin !== "https://taipo.dev") continue;
        let to = decodeURIComponent(url.pathname).slice(1); if (to === "" || to.endsWith("/")) to += "index.html"; else if (!all.includes(to) && all.includes(to + "/index.html")) to += "/index.html";
        if (!all.includes(to)) { is(`${file} leads to nothing`, false, link); continue; }
        if (url.hash.length > 1 && to.endsWith(".html")) is(`${file} leads to no place on the page`, new RegExp(`\\sid="${url.hash.slice(1)}"`).test(read(to)), link);
        if (!seen.has(to)) { seen.add(to); if (/\.(html|css|js)$/.test(to)) todo.push(to); }
      }
    }
    is("no page leads to a file of the site", all.every((f) => seen.has(f)), all.filter((f) => !seen.has(f)));
    const HOME = { "/": ["", ""], "/privacy/": ["../", "../?lang=en"] };
    for (const at of PAGES) wrong.push(...await visit(browser, { broken }, at, async (page, is) => {
      const menu = await page.evaluate(() => ["zh", "en"].map((lang) => [...document.querySelectorAll(`.nav.lang-${lang} a`)].map((a) => a.textContent.trim() + " " + a.getAttribute("href"))));
      const want = [["示範 #try", "隱私 #privacy", "下載 #download"], ["Demo #try", "Privacy #privacy", "DownloadGet #download"]].map((row, i) => [...row.map((x) => x.replace(" #", " " + (HOME[at] || HOME["/privacy/"])[i] + "#")), ...(more ? [more.links[at][i]] : [])]);
      is(at + ": the menu", JSON.stringify(menu) === JSON.stringify(want), menu);
      if (at === "/") is("an address without a page", (await page.request.get(BASE + "/no-such-page/")).status() === 404);
    }));
    return wrong;
  },
  /* A phone that enlarges text does so once more for an element that sets a weight, a font or a language but takes its size from outside.
     Seen on the owner’s phone: next to each other, one word was 1.24, 1.53 or 1.9 times as large as asked. So each element that sets such a thing says its size in rem. */
  async "text on one level has one size on a phone that enlarges it"(browser, broken) {
    const jobs = PAGES.flatMap((at) => ["zh", "en"].flatMap((lang) => [420, 1440].map((wide) => [at, lang, wide])));
    return (await Promise.all((broken ? jobs.filter((j) => j[2] === 420) : jobs).map(([at, lang, wide]) => visit(browser, { size: [wide, 900], calm: true, broken }, at + (lang === "en" ? "?lang=en" : ""), async (page, is) => {
      const m = await page.evaluate(() => {
        document.querySelectorAll("details").forEach((d) => { d.open = true; });
        const PROPS = ["font-weight", "font-family", "font-style", "font-stretch", "font-variant-numeric", "font-variant-ligatures", "font-variant-caps", "font-variant-east-asian", "font-feature-settings", "font-variation-settings", "font-kerning", "font-optical-sizing"], rules = [], loose = [];
        const collect = (list) => { for (const r of list) { if (r.selectorText && PROPS.some((p) => r.style.getPropertyValue(p))) rules.push(r.selectorText); if (r.cssRules?.length) collect(r.cssRules); } };
        for (const sheet of document.styleSheets) collect(sheet.cssRules);
        const has = (e, q) => { try { return e.matches(q); } catch { return false; } }, size = (e) => parseFloat(getComputedStyle(e).fontSize);
        const own = (e) => e.hasAttribute("lang") || e.matches("b, strong, em, i:not(:empty), code, kbd, small, sub, sup, th") || rules.some((q) => has(e, q)) || size(e) !== size(e.parentElement);
        const words = (e) => (e.innerText ?? "").trim() && e.checkVisibility();
        for (const e of [...document.querySelectorAll("body *")].filter((e) => !e.closest("svg, script, style, noscript") && words(e) && own(e))) {
          const box = e.parentElement, kept = box.getAttribute("style"), was = size(e); box.style.setProperty("font-size", "37.5px", "important"); const now = size(e);
          if (kept === null) box.removeAttribute("style"); else box.setAttribute("style", kept);
          if (now !== was) loose.push(e.tagName.toLowerCase() + (e.className ? "." + e.className : "") + " " + e.innerText.trim().slice(0, 12));
        }
        const seen = (q) => [...document.querySelectorAll(q)].filter((e) => e.checkVisibility()), same = (q) => [...new Set(seen(q).map((e) => size(e) + "/" + getComputedStyle(e).fontWeight))];
        return { loose: [...new Set(loose)], menu: [...new Set(seen(".nav a").map(size))], level: same(".fold > summary") };
      });
      const when = `${at} ${lang} ${wide}: `;
      is(when + "sets a weight, a font or a language without a size", !m.loose.length, m.loose);
      for (const k of ["menu", "level"]) is(when + "two sizes on one level, " + k, m[k].length <= 1, m[k]);
    })))).concat([
      /* what a finger touched last must not stay blue: every :hover stands inside @media (hover: hover) */
      await visit(browser, { calm: true, broken }, "/", async (page, is) => {
        const bad = await page.evaluate(() => { const out = [], look = (list, ok) => { for (const r of list) { if (/:hover/.test(r.selectorText || "") && !ok) out.push(r.selectorText); if (r.cssRules?.length) look(r.cssRules, ok || /hover: hover/.test(r.media?.mediaText || "")); } }; for (const s of document.styleSheets) look(s.cssRules, false); return out; });
        is("a finger leaves the hover colour behind", !bad.length, bad);
      }),
    ]).flat();
  },
  /* The owner found the page full on a real phone. On phones the title leaves room on the right, however much the phone enlarges
     text, and the parts of the first screen stand clearly apart. */
  async "phones keep some room"(browser, broken) {
    const jobs = [375, 393, 420, 440].flatMap((wide) => ["zh", "en"].flatMap((lang) => [[1, 1], [1.235, 1.53]].map((bent) => [wide, lang, bent])));
    return (await Promise.all((broken ? jobs.slice(1, 2) : jobs).map(([wide, lang, bent]) => visit(browser, { size: [wide, 844], calm: true, bent, broken }, lang === "en" ? "/?lang=en" : "/", async (page, is) => {
      await later(200);
      const m = await page.evaluate(() => {
        const range = document.createRange(), full = document.querySelector(".masthead .theme").getBoundingClientRect().right - 20, box = (q) => { range.selectNodeContents(document.querySelector(q)); const all = [...range.getClientRects()].filter((r) => r.width > 1); return { top: Math.min(...all.map((r) => r.top)), low: Math.max(...all.map((r) => r.bottom)) }; };
        const wide = (els) => { const all = [...document.querySelectorAll(els)].map((e) => { range.selectNodeContents(e); return range.getBoundingClientRect(); }); return (Math.max(...all.map((r) => r.right)) - 20) / full; };
        const lead = box(".hero-for.on-narrow"), film = document.querySelector("#film-phone").getBoundingClientRect();
        const title = box(".hero-title.on-narrow"), above = document.documentElement.dataset.lang === "zh" ? lead : title, get = [...document.querySelectorAll(".hero-say .button")].find((b) => b.offsetParent).getBoundingClientRect();
        return { title: wide(".hero-title.on-narrow .ph"), lead: document.documentElement.dataset.lang === "zh" ? lead.top - title.low : lead.top - get.bottom, film: film.top - above.low, get: get.top - film.bottom, weight: getComputedStyle(document.querySelector(".hero-for.on-narrow")).fontWeight };
      });
      is(`${wide} ${lang} ×${bent[0]}`, m.title < 0.88 && m.lead > 10 && m.film > 14 && m.get > 14 && m.weight === "400", m);
    })))).flat();
  },
  async "language survives reload"(browser, broken) {
    return visit(browser, { broken }, "/#download", async (page, is) => {
      await page.click('[data-set-lang="en"]');
      is("address", page.url().endsWith("/?lang=en#download"), page.url());
      await page.reload();
      is("English after reload", await page.evaluate(() => document.documentElement.lang === "en" && document.title.startsWith("Taipo | Type")));
      is("how long the microphone waits is hidden in a fold", !(await page.locator("details [data-part=voice]").count()));
      is("link to the policy section", (await page.getAttribute("[data-part=voice]", "href")) === "/privacy/?lang=en#voice-en");
      is("links to the iPhone page", await page.evaluate(() => { const all = [...document.querySelectorAll("[data-i18n=ios_more]")].map((e) => e.closest("a").getAttribute("href")); return all.length === 2 && all.every((to) => to === "/ios/?lang=en"); }));
      await page.click("[data-part=voice]");
      await page.waitForURL(/privacy/, { waitUntil: "commit" });
      await page.waitForLoadState();
      await later(300);
      await still(page);
      is("lands on section 2", await page.evaluate(() => { const r = document.getElementById("voice-en").getBoundingClientRect(); return r.height > 0 && Math.abs(r.top) < 40; }));
      await page.click('[data-set-lang="zh"]');
      is("back to Chinese, same section", page.url().endsWith("/privacy/#voice"), page.url());
      await page.reload();
      is("Chinese after reload", await page.evaluate(() => document.documentElement.lang === "zh-Hant-TW"));
    });
  },
  async "without script"(browser, broken) {
    const read = (page, sel) => page.locator(sel).evaluateAll((l) => l.filter((e) => e.getClientRects().length).map((e) => e.textContent.trim()));
    return [...await visit(browser, { script: false, broken, size: [390, 844] }, "/", async (page, is) => {
      is("no dead buttons", !(await read(page, "button")).length, await read(page, "button"));
      is("English link", (await read(page, '.masthead a[href="#english"]')).length === 1);
      is("English summary", (await read(page, "#english p")).length === 4);
      is("what macOS 14 gets, in both languages", (await read(page, '[data-i18n="mac_basic"], #english p')).filter((t) => /^Mac 版的整句選字需要 macOS\s15\s以上。macOS\s14\s可以安裝，但只有基本選字。$|^Whole-sentence conversion on Mac needs macOS 15 or later\. Taipo installs on macOS 14, but with basic conversion only\.$/.test(t)).length === 2);
      is("what iPhone needs, in both languages", (await read(page, '[data-i18n="ios_need"], #english p')).filter((t) => /^Taipo 1\.1。需要 iOS\s18\s以上。$|App Store for iPhone \(iOS 18 or later\)/.test(t)).length === 2);
      is("the browser’s own button for the film", await page.evaluate(() => { const v = document.querySelector("#film-phone video"), still = document.querySelector("#film-phone .film-still"); return v.controls && getComputedStyle(v).opacity === "1" && v.getBoundingClientRect().height > 150 && still.complete && still.naturalWidth > 0 && !v.autoplay; }));
      is("the string without script: under every sentence, bent under the slip", await page.evaluate(() => { const blue = (e, which) => { const line = getComputedStyle(e, which); return /rgb\((106, 150, 255|31, 81, 204)\)/.test(line.backgroundColor) ? parseFloat(line.height) : 0; }; return [...document.querySelectorAll(".said-text")].every((e) => blue(e, "::before") > 2) && document.querySelectorAll(".at").length === 1 && [...document.querySelectorAll(".at")].every((e) => blue(e, "::after") > 8); }));
      is("downloads", (await read(page, 'a[href$=".dmg"]')).length >= 2);
    }), ...await visit(browser, { script: false, size: [390, 844] }, "/privacy/", async (page, is) => {
      is("both languages", (await read(page, "h1")).length === 2 && (await read(page, '.masthead a[href="#en"]')).length === 1);
      is("no dead buttons", !(await read(page, "button")).length);
    })];
  },
  async "the links of the single file follow the language"(browser, broken) {
    const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "taipo-site-")), "site.html");
    execFileSync(process.execPath, [path.join(SITE, "../scripts/site/preview.mjs"), file]);
    if (broken) fs.writeFileSync(file, fs.readFileSync(file, "utf8").replaceAll(broken.from, broken.to));
    const wrong = await visit(browser, { size: [390, 844], calm: true }, pathToFileURL(file).href, async (page, is) => {
      const to = () => page.evaluate(() => [...document.querySelectorAll("[data-i18n=ios_more]")].map((e) => e.closest("a").getAttribute("href")).join());
      for (const [lang, end] of [["en", "?lang=en"], ["zh", ""]]) { await page.click(`[data-set-lang="${lang}"]`); const now = await to(), want = "https://taipo.dev/ios/" + end; is("to the iPhone page in " + lang, now === [want, want].join(), now); }
    });
    fs.rmSync(path.dirname(file), { recursive: true });
    return wrong;
  },
  async "single file without script"(browser) {
    const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "taipo-site-")), "site.html");
    execFileSync(process.execPath, [path.join(SITE, "../scripts/site/preview.mjs"), file]);
    const wrong = await visit(browser, { script: false, size: [390, 844] }, pathToFileURL(file).href, async (page, is) => {
      const links = page.locator("a[data-policy]"), many = await links.count();
      is("links to the policy", many >= 3, many);
      for (let i = 0; i < many; i += 1) {
        const link = links.nth(i), to = await link.getAttribute("href");
        if (!(await link.isVisible())) continue;
        await link.click();
        for (let was = -1, now = 0; was !== now;) { was = now; await later(300); now = (await page.locator(to).boundingBox()).y; }
        const part = await page.locator(to).boundingBox();
        is(to + " is on screen", page.url().endsWith(to) && part && part.height > 0 && Math.abs(part.y) < 60, [page.url().slice(-20), part]);
      }
    });
    fs.rmSync(path.dirname(file), { recursive: true });
    return wrong;
  },
  /* The owner’s phone shows 352×665 inside another app and enlarges text. */
  async "the title, the film and a download button are on the first screen"(browser, broken) {
    const jobs = [[1440, 900], [1440, 768], [1160, 768], [1024, 768], [768, 1024], [390, 844], [375, 667], [352, 665], [352, 764], [393, 660], [331, 560]].flatMap((size) => ["zh", "en"].flatMap((lang) => (size[0] > 600 ? [[1, 1]] : [[1, 1], [1.235, 1.53]]).flatMap((bent) => [true, false].map((script) => [size, lang, bent, script]))));
    return (await Promise.all((broken ? jobs.slice(0, 1) : jobs).filter(([size, lang, bent, script]) => (script || (lang === "zh" && bent[0] === 1))).map(([size, lang, bent, script]) => visit(browser, { size, script, bent, calm: true, broken }, lang === "en" ? "/?lang=en" : "/", async (page, is) => {
      if (script) await later(200);
      const low = await page.evaluate(() => [".hero-title", ".hero .film", ".hero-say .button"].map((q) => { const r = [...document.querySelectorAll(q)].find((e) => e.getClientRects().length).getBoundingClientRect(); return r.height > 0 && r.top >= 0 ? Math.round(r.bottom) : 9999; }));
      is(`${size.join("x")} ${lang} ×${bent[0]}${script ? "" : " without script"}: below the first screen`, Math.max(...low) <= size[1], low);
      if (lang === "zh") is("says what it is", (await page.evaluate(() => [...document.querySelectorAll(".hero-for")].find((e) => e.getClientRects().length).textContent)).includes("注音輸入法"));
    })))).flat();
  },
  /* Under 640px the page has the iPhone films, a title of its own and a link to the iPhone page. From 640px on it has the Mac films. Neither loads the files of the
     other, also without a script, and when the page sets its letters twice as large. */
  async "phones get the iPhone film, and other screens the Mac film"(browser, broken) {
    const jobs = [[331, 560], [352, 764], [393, 660], [639, 900], [640, 900], [800, 900], [1280, 800]].flatMap((size) => ["zh", "en"].flatMap((lang) => [[1, true], [2, true], [1, false]].map(([scale, script]) => [size, lang, scale, script]))).filter(([, lang, , script]) => script || lang === "zh");
    const some = [[[352, 764], "zh", 1, true], [[352, 764], "en", 1, true], [[352, 764], "zh", 1, false], [[800, 900], "zh", 2, true], [[1280, 800], "zh", 1, true]];
    return (await Promise.all((broken ? some : jobs).map(([size, lang, scale, script]) => visit(browser, { size, script, broken }, "/", async (page, is) => {
      const asked = []; page.on("request", (r) => { if (r.url().includes("/assets/film/")) asked.push(path.basename(r.url())); });
      if (scale !== 1) await page.route((url) => url.pathname === "/styles.css", async (r) => { const css = files(broken).includes("styles.css") ? fs.readFileSync(path.join(SITE, "styles.css"), "utf8").replaceAll(broken.from, broken.to) : fs.readFileSync(path.join(SITE, "styles.css"), "utf8"); await r.fulfill({ contentType: "text/css", body: css + ` html { font-size: ${scale * 100}%; }` }); });
      await page.goto(BASE + (lang === "en" ? "/?lang=en" : "/")); await later(300);
      const phone = size[0] < 640, when = `${size.join("x")} ${lang} ${scale * 100}%${script ? "" : " without script"}: `, shows = page.locator(".film:visible");
      is(when + "two films", await shows.count() === 2, await shows.count());
      for (const [i, name] of ["typing", "slip"].entries()) { /* one place after the other */
        await shows.nth(i).evaluate((e) => e.scrollIntoView({ block: "center", behavior: "instant" })); await later(400);
        const m = await shows.nth(i).evaluate((e) => { const v = e.querySelector("video"), still = e.querySelector(".film-still"); return { ios: e.matches(".film-ios"), video: (v.currentSrc || "").split("/").pop(), still: still.currentSrc.split("/").pop(), drawn: still.naturalWidth, loop: v.loop, muted: v.muted, inline: v.playsInline }; });
        const want = phone ? `ios-${name}` : name;
        is(when + name + ": the wrong film", m.ios === phone && m.video.replace(/\.(mp4|webm)$/, "") === want && m.still === want + (phone ? "-poster.png" : ".png") && m.drawn === (phone ? 1080 : 1280) && m.loop && m.muted && m.inline, m);
      }
      is(when + "the files of the other film", asked.length >= 2 && asked.every((name) => name.startsWith("ios-") === phone), asked);
      const m = await page.evaluate(() => {
        const seen = (q) => [...document.querySelectorAll(q)].filter((e) => e.getClientRects().length), more = seen(".hero-more a")[0];
        return { h1: seen("h1").map((e) => e.textContent), size: parseFloat(getComputedStyle(seen("h1")[0]).fontSize), lines: seen("h1")[0].getBoundingClientRect().height / parseFloat(getComputedStyle(seen("h1")[0]).lineHeight), lead: seen(".hero-for").length, more: more ? [more.getAttribute("href"), more.getBoundingClientRect().height] : null, order: more ? more.getBoundingClientRect().top - seen(".hero-say .button")[0].getBoundingClientRect().bottom : 0, gap: seen(".hero-meta")[0].getBoundingClientRect().top - Math.max(...seen(".hero-say .button").map((e) => e.getBoundingClientRect().bottom)) };
      });
      is(when + "the title", m.lead === 1 && m.h1.join() === (phone ? { zh: "注音＋英文，同一個鍵盤打", en: "Two languages,one keyboard." } : { zh: "中英一起打，手滑不用改", en: "Type two languages.Slip? Keep typing." })[lang], m.h1);
      if (phone && lang === "en" && scale === 1) is(when + "the title is small, or not on two lines", m.size >= 31 && Math.round(m.lines) === 2, [m.size, m.lines]);
      is(when + "the link to the iPhone page", phone ? m.more && m.more[0] === (lang === "en" ? "/ios/?lang=en" : "/ios/") && m.more[1] >= 44 && m.order >= 0 : !m.more, m);
      if (!phone) is(when + "the hidden link takes the space above the small print", Math.abs(m.gap - 14) < 1, m.gap);
    })))).flat();
  },
  /* A phone is turned, or a window is made wider: the other film of the same place takes over, playing or stopped as the visitor left it. */
  async "a stopped film stays stopped when the other film takes over"(browser, broken) {
    return (await Promise.all([".hero-try", ".type-one"].flatMap((place) => [[[393, 660], [844, 390]], [[800, 900], [393, 660]]].map(([from, to]) => visit(browser, { broken, size: from }, "/", async (page, is) => {
      const when = `${place} ${from.join("x")} to ${to.join("x")}: `, size = ([width, height]) => page.setViewportSize({ width, height });
      const film = page.locator(`${place} .film:visible`), show = async () => { await film.evaluate((e) => e.scrollIntoView({ block: "center", behavior: "instant" })); await later(400); };
      const now = async () => { await show(); return page.evaluate((place) => [...document.querySelectorAll(place + " .film")].map((e) => ({ seen: e.getClientRects().length > 0, ios: e.matches(".film-ios"), paused: e.querySelector("video").paused, says: e.querySelector(".film-word").textContent })), place); };
      const good = (all, [wide], plays) => all.length === 2 && all.every((f) => f.seen === (f.ios === wide < 640) && f.paused === !(plays && f.seen) && f.says === (plays ? "暫停影片" : "播放影片"));
      const wait = async (at, plays) => { let all; for (let i = 0; i < 12; i += 1) { all = await now(); if (good(all, at, plays)) break; } return all; };
      let all = await wait(from, true); is(when + "plays at first", good(all, from, true), all);
      await size(to); all = await wait(to, true); is(when + "the other film does not go on", good(all, to, true), all);
      await film.locator(".film-button").click(); await later(150);
      for (const at of [from, to]) { await size(at); await later(300); all = await now(); is(when + "starts again against the visitor’s wish", good(all, at, false), all); }
      await film.locator(".film-button").click(); all = await wait(to, true); is(when + "the button plays it again", good(all, to, true), all);
      await size(from); all = await wait(from, true); is(when + "and the first film goes on", good(all, from, true), all);
    }))))).flat();
  },
  /* A phone chooses between two files. The button goes only when neither can be played. */
  async "one bad file does not take the button away"(browser, broken) {
    return visit(browser, { broken, size: [393, 660], calm: true }, "/", async (page, is) => {
      is("the button went with the last file", await page.locator("#film-phone video source").last().evaluate((e) => { e.dispatchEvent(new Event("error")); return document.querySelector("#film-phone .film-button").getClientRects().length > 0; }));
      is("the button stays when both files fail", !(await page.locator("#film-phone video source").first().evaluate((e) => { e.dispatchEvent(new Event("error")); return document.querySelector("#film-phone .film-button").getClientRects().length > 0; })));
      await page.reload(); await later(200);
      const after = await page.evaluate(() => { const v = document.querySelector("#film-phone video"); v.dispatchEvent(new Event("error")); return { left: [...v.querySelectorAll("source")].map((e) => e.getAttribute("src")), button: document.querySelector("#film-phone .film-button").getClientRects().length > 0 }; });
      is("a file that breaks later: the next one is not tried", after.button && after.left.length === 1 && after.left[0].endsWith(".mp4"), after);
    });
  },
  async "the film plays by itself, and only when it should"(browser, broken) {
    const zh = { on: "暫停影片", off: "播放影片" }, en = { on: "Pause video", off: "Play video" };
    /* both films: the one on the first screen, and the one about the slip further down; on a phone the iPhone films, elsewhere the Mac films */
    return (await Promise.all([["#film-phone", [390, 844]], [".type .film-ios", [390, 844]], ["#film", [1280, 800]], [".type .film:not(.film-ios)", [1280, 800]]].flatMap(([which, size]) => {
    const button = which + " .film-button", first = which.startsWith("#");
    const plays = (page) => page.waitForFunction((which) => { const f = document.querySelector(which); return !f.querySelector("video").paused && f.matches(".has-picture"); }, which, { timeout: 6000 }).then(() => true, () => false);
    const show = (page) => page.evaluate((which) => document.querySelector(which).scrollIntoView({ block: "center", behavior: "instant" }), which), hide = (page) => page.evaluate((y) => scrollTo({ top: y, behavior: "instant" }), first ? 3000 : 0);
    return [
      visit(browser, { broken, size }, "/", async (page, is) => {
        if (!first) { /* what was asked for, not networkState: WebKit says 2 for a choice of files that it has not touched */
          const asked = [], name = await page.evaluate((w) => { const v = document.querySelector(w + " video"); return [v, ...v.querySelectorAll("source")].map((e) => e.getAttribute("src")).filter(Boolean); }, which);
          page.on("request", (r) => asked.push(r.url())); await page.reload(); await later(500);
          is("it plays or loads before anyone sees it", (await reel(page, which)).paused && !asked.some((url) => name.some((n) => url.endsWith(n))) && await page.evaluate((w) => document.querySelector(w + " video").readyState === 0, which), asked);
        }
        await show(page);
        is("plays by itself", await plays(page), await reel(page, which));
        const s = await reel(page, which), was = s.film.join();
        is("without sound, again and again, inside the page", !s.loud && s.loop && s.inline && !s.controls && s.picture, s);
        is("the button says pause", s.name === zh.on && s.button.every((n) => n >= 44), s);
        is("nothing else is in the frame", await page.evaluate((w) => { const f = document.querySelector(w); return f.querySelectorAll("button").length === 1 && f.innerText.trim() === f.querySelector(".film-word").textContent; }, which));
        await page.click(button); await later(150);
        const stopped = await reel(page, which);
        is("the button stops it", stopped.paused && stopped.picture && stopped.name === zh.off && stopped.film.join() === was, stopped);
        await hide(page); await later(200);
        await show(page); await later(300);
        is("it starts again against the visitor’s wish", (await reel(page, which)).paused);
        await page.click('[data-set-lang="en"]');
        is("the button in English", (await reel(page, which)).name === en.off, await reel(page, which));
        await page.focus(button); await page.keyboard.press("Enter");
        is("the keyboard plays it", await plays(page) && (await reel(page, which)).name === en.on && await page.evaluate((b) => document.activeElement === document.querySelector(b), button), await reel(page, which));
        if (first) is("page and focus stay", await page.evaluate(() => scrollY === 0));
        await page.click('[data-set-lang="zh"]');
        is("the button in another language says something else", (await reel(page, which)).name === zh.on, await reel(page, which));
      }),
      visit(browser, { broken, size }, "/", async (page, is) => {
        await show(page); await plays(page);
        await hide(page); await later(300);
        is("it plays where nobody sees it", (await reel(page, which)).paused);
        await show(page);
        is("it does not go on when the visitor is back", await plays(page), await reel(page, which));
      }),
      ...[["calm", { calm: true }], ["saving", { film: "saving" }]].map(([why, more]) => visit(browser, { broken, size, ...more }, "/", async (page, is) => {
        const asked = []; page.on("request", (r) => { if (/\.(mp4|webm)$/.test(r.url())) asked.push(r.url()); });
        await page.reload(); await show(page); await later(900);
        const s = await reel(page, which);
        is(why + ": only the picture", s.paused && !s.picture && s.still && s.name === zh.off, s);
        is(why + ": the film is loaded for nothing", !asked.length, asked);
        const frame = page.locator(which + " .film-frame"), drawn = await frame.screenshot(), style = await page.addStyleTag({ content: ".film-still { opacity: 0 !important; }" }), share = await same(page, drawn, await frame.screenshot());
        is(why + ": the picture cannot be seen", share > 0.1, share);
        await style.evaluate((e) => e.remove());
        await page.click(button);
        is(why + ": the button plays it", await plays(page) && (await reel(page, which)).name === zh.on, await reel(page, which));
      })),
      visit(browser, { broken, size }, "/", async (page, is) => {
        await show(page); await plays(page);
        await page.emulateMedia({ reducedMotion: "reduce" }); await later(200);
        const s = await reel(page, which);
        is("less motion halfway: only the picture", s.paused && !s.picture && s.still && s.name === zh.off, s);
        is("less motion: something else moves", !(await page.evaluate(() => document.getAnimations().length)));
        await page.emulateMedia({ reducedMotion: "no-preference" });
        is("motion again: it does not go on", await plays(page), await reel(page, which));
      }),
      visit(browser, { broken, size }, "/", async (page, is) => {
        await show(page); await plays(page);
        await page.click(button);
        for (const reducedMotion of ["reduce", "no-preference"]) { await page.emulateMedia({ reducedMotion }); await later(300); }
        const s = await reel(page, which);
        is("the visitor stopped it: it starts again after less motion and back", s.paused && s.name === zh.off && (s.still || s.picture), s);
        await page.click(button);
        is("the visitor stopped it: the button plays it again", await plays(page) && (await reel(page, which)).name === zh.on, await reel(page, which));
      }),
      visit(browser, { broken, size, film: "refused" }, "/", async (page, is) => {
        await show(page); await later(500);
        const s = await reel(page, which);
        is("refused: the picture and a button that says play", !s.picture && s.still && s.name === zh.off, s);
      }),
      visit(browser, { broken, size, film: "missing" }, "/", async (page, is) => {
        const was = (await reel(page, which)).film; await show(page);
        await page.waitForFunction((w) => document.querySelector(w).matches(".is-broken"), which, { timeout: 6000 }).catch(() => {});
        const s = await reel(page, which);
        is("not loaded: the picture, no button", !s.picture && s.still && s.name === "" && s.film[0] === was[0], s);
        is("not loaded: no title or download", await page.isVisible(".hero-title:visible") && await page.locator(".hero-say .button:visible").count() === 2);
      }),
    ]; }))).flat();
  },
  async "words that must not come back"(browser, broken) {
    return visit(browser, { broken }, "/", async (page, is) => {
      for (const lang of ["zh", "en"]) {
        await page.click(`[data-set-lang="${lang}"]`);
        const text = await page.evaluate(() => document.title + document.body.textContent + [...document.querySelectorAll("meta[content], [aria-label]")].map((e) => (e.content || "") + (e.ariaLabel || "")).join());
        const bad = text.replaceAll("按歪一鍵，仍打出『我快到了你先點』", "").match(/歪|按偏|花|枝|泰戈爾|Tagore|bloom|5,652|寫信告訴我|打不出自己的名字|有人回報|告訴我們|their own name|最強|第一名|唯一|革命|41 鍵|免聲調|端到端|CoreML|Beam|試打|換我按|退一鍵|下一鍵|虛線|自己按按看|Try it|Try typing|Next key|Start over|手滑兩|兩鍵|兩次手滑|two (slips|keys)|both slips|不記錄|零記錄|never recorded|留電話|留成數字|(?<![0-9a-f])09\d{8}|stays in digits|leaving a number/g);
        is(lang + ": old words", !bad, bad);
        const english = await page.evaluate(() => [...document.querySelectorAll('main [lang="zh-Hant-TW"]')].map((e) => e.textContent).join(" ").match(/\b(cancel|hold|book|order|call|check|size|party|yoga|cafe)\b/gi));
        is(lang + ": an example says in English what Chinese has a word for", !english, english);
        if (lang === "zh") is("one word for a slip", (text.match(/手滑/g) || []).length > 3);
      }
    });
  },
  /* No words about work in progress, for the eye or for a screen reader. */
  async "nothing is said about work in progress"(browser, broken) {
    const LOOSE = /還(沒|未)(有)?(測|跑|公開|推出|上線|開放|發布|做|好)|(?<!檢)沒(測|跑)(過|完)?|尚未(測|跑|公開|推出)|not (yet )?(been )?(tested|run|public|released|published|available|measured)[a-z ]{0,12} yet|not yet (tested|run|public|released|published|available|measured)|untested|unreleased/i;
    return (await Promise.all(PAGES.flatMap((at) => ["zh", "en"].map((lang) => visit(browser, { size: [352, 764], calm: true, broken }, at + (lang === "en" ? "?lang=en" : ""), async (page, is) => {
      const said = await page.evaluate(() => [document.title, ...[...document.querySelectorAll("body *")].filter((e) => !e.matches("script, style, noscript")).flatMap((e) => [...[...e.childNodes].filter((n) => n.nodeType === 3).map((n) => n.data), ...["aria-label", "aria-description", "aria-roledescription", "title", "alt", "placeholder"].map((a) => e.getAttribute(a) || "")]), ...[...document.querySelectorAll("p, li, dd, td, th, summary, span")].map((e) => e.textContent), ...[...document.querySelectorAll("meta[content]")].map((e) => e.content)].map((s) => s.replace(/\s+/g, " ").trim()).filter(Boolean));
      const bad = [...new Set(said.filter((s) => LOOSE.test(s)).map((s) => s.match(LOOSE)[0]))];
      is(`${at} ${lang}: words about work in progress`, !bad.length, bad);
    }))))).flat();
  },
  async "the page fits when iOS enlarges the text"(browser, broken) {
    if (browser.browserType().name() !== "chromium") return [];
    const jobs = [352, 375, 390, 430].flatMap((wide) => ["zh", "en"].flatMap((lang) => [1.2, 1.5].map((times) => [wide, lang, times])));
    return (await Promise.all((broken ? jobs.slice(0, 4) : jobs).map(([wide, lang, times]) => visit(browser, { size: [wide, 844], mobile: true, calm: true, broken }, lang === "en" ? "/?lang=en" : "/", async (page, is) => {
      const when = `${wide} ${lang} ${times * 100}%: `, body = () => page.evaluate(() => { const r = document.createRange(), n = document.createTreeWalker(document.querySelector(".hero-for.on-narrow"), NodeFilter.SHOW_TEXT).nextNode(); r.setStart(n, 0); r.setEnd(n, 1); return r.getBoundingClientRect().width; });
      const small = await body();
      await page.addStyleTag({ content: `html { text-size-adjust: ${times * 100}% !important; }` });
      await later(300);
      is(when + "the other text did not grow", (await body()) > small * 1.1, [small, await body()]);
      const m = await page.evaluate(measure);
      is(when + "scrolls sideways", m.scroll <= 0, m.scroll);
      for (const k of ["overlap", "window"]) is(when + k, !m[k].length, m[k].slice(0, 4));
      const lines = await page.evaluate(() => {
        const range = document.createRange(), out = { title: 0, said: 0, split: [] };
        const count = (el) => { const walk = document.createTreeWalker(el, NodeFilter.SHOW_TEXT), mids = []; for (let n = walk.nextNode(); n; n = walk.nextNode()) { range.selectNodeContents(n); mids.push(...[...range.getClientRects()].filter((r) => r.width > 1).map((r) => [r.top + r.height / 2, r.height / 2])); } mids.sort((a, b) => a[0] - b[0]); return mids.filter(([y, half], i) => !i || y - mids[i - 1][0] > half).length; };
        out.title = count(document.querySelector(".hero-title.on-narrow"));
        out.said = count(document.querySelector(".said:not(.is-long) .said-text"));
        for (const el of document.querySelectorAll("h1, h2, .said")) {
          const walk = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
          for (let n = walk.nextNode(); n; n = walk.nextNode()) for (const word of n.data.matchAll(/[^\s、]+[、]?/g)) { /* every text node ends where a line may break */
            range.setStart(n, word.index); range.setEnd(n, word.index + word[0].length);
            if (new Set([...range.getClientRects()].map((r) => Math.round(r.top))).size > 1) out.split.push(word[0]);
          }
        }
        return out;
      });
      is(when + "the title takes more than two lines", lang === "zh" ? lines.title === 2 : lines.title >= 2 && lines.title <= 4, lines.title);
      is(when + "the answer takes more than one line", lines.said === 1, lines.said);
      is(when + "a word is split", !lines.split.length, lines.split);
    })))).flat();
  },
  /* A real iPhone drew ordinary text 1.24 times as large, and text sized with calc(… * var(--fit)) 1.5 times. That is why a row of keys took
     two lines there and one line here. Bending the style sheet does the same in every engine: [ordinary text, text sized with --fit]. */
  async "the title and the examples fit when a phone draws text larger"(browser, broken) {
    const jobs = [375, 402, 420, 440].flatMap((wide) => ["zh", "en"].flatMap((lang) => [[1, 1], [1.235, 1.235], [1.235, 1.53], [1.5, 1.5], [1.5, 2.25]].flatMap((bent) => [false, true].map((framed) => [wide, lang, bent, framed]))));
    return (await Promise.all((broken ? jobs.slice(0, 8) : jobs).map(([wide, lang, bent, framed]) => visit(browser, { size: [wide, 844], calm: true, bent, framed, broken }, lang === "en" ? "/?lang=en" : "/", async (page, is) => {
      const doc = framed ? page.frames()[1] : page;
      await doc.waitForFunction(() => document.fonts.status === "loaded");
      await later(150);
      const m = await doc.evaluate(() => {
        const range = document.createRange(), root = document.documentElement;
        const look = (q) => [...document.querySelectorAll(q)].map((el) => {
          const walk = document.createTreeWalker(el, NodeFilter.SHOW_TEXT), mids = []; let right = 0;
          for (let n = walk.nextNode(); n; n = walk.nextNode()) { range.selectNodeContents(n); for (const r of range.getClientRects()) if (r.width > 1) { mids.push([r.top + r.height / 2, r.height / 2]); right = Math.max(right, r.right); } }
          mids.sort((a, b) => a[0] - b[0]);
          return [mids.filter(([y, half], i) => !i || y - mids[i - 1][0] > half).length, Math.round(right)];
        });
        return { long: document.querySelector(".hero-title.on-narrow").matches(".is-long"), title: look(".hero-title.on-narrow")[0][0], said: look(".said:not(.is-long) .said-text")[0][0], right: Math.max(...look("h1, h2, .said, .fix-text").map((x) => x[1])), scroll: root.scrollWidth - root.clientWidth, visible: root.clientWidth };
      });
      const when = `${wide} ${lang} text ×${bent[0]} and ×${bent[1]}${framed ? " in a frame" : ""}: `;
      is(when + "the title is not on two lines", lang === "zh" && !m.long ? m.title === 2 : m.title >= 2 && m.title <= 4, m.title); // English, and very large Chinese, may break between words: on one line it would be smaller than the headings below
      is(when + "the answer is not on one line", m.said === 1, m.said);
      is(when + "something runs past the window", m.right <= m.visible && m.scroll <= 0, m);
    })))).flat();
  },
  /* Sizes that are measured and then set can chase each other. Every width counts, because it only happens near the point where a row wraps. */
  async "nothing changes size while the page rests"(browser, broken) {
    return (await Promise.all(["zh", "en"].map((lang) => visit(browser, { size: [390, 844], calm: true, broken }, lang === "en" ? "/?lang=en" : "/", async (page, is) => {
      for (let wide = 320; wide <= 1440; wide += wide < 480 ? 5 : 80) {
        await page.setViewportSize({ width: wide, height: 844 });
        const seen = await page.evaluate(async () => {
          const frame = () => new Promise(requestAnimationFrame), all = new Set();
          for (let i = 0; i < 4; i += 1) await frame();
          for (let i = 0; i < 8; i += 1) { await frame(); all.add([document.documentElement.scrollHeight, ...[...document.querySelectorAll("[style*=--fit]")].map((e) => e.style.getPropertyValue("--fit"))].join(" ")); }
          return [...all];
        });
        is(`${wide} ${lang}: still changing`, seen.length === 1, seen.slice(0, 3));
      }
    })))).flat();
  },
  /* The size of a title depends on the width, the language, the font and the size of the text, not on what happened before. */
  async "text comes back to its size"(browser, broken) {
    const jobs = [320, 325, 375, 420].flatMap((wide) => ["zh", "en"].map((lang) => [wide, lang]));
    return (await Promise.all((broken ? jobs.slice(0, 2) : jobs).map(async ([wide, lang]) => {
      const at = lang === "en" ? "/?lang=en" : "/", other = lang === "en" ? "/" : "/?lang=en", set = { size: [wide, 844], calm: true, broken }, fresh = {};
      const read = async (page) => { await later(250); return page.evaluate(() => [...document.querySelectorAll(".hero-title, main h2, .said, .fix-text")].map((e) => Number(e.style.getPropertyValue("--fit")) || 1)); };
      const near = (now, was) => now.length === was.length && now.every((x, i) => Math.abs(x / was[i] - 1) < 0.02), pick = (page, to) => page.evaluate((to) => document.querySelector(`[data-set-lang="${to}"]`).click(), to);
      const wrong = await visit(browser, set, at, async (page, is) => {
        fresh.here = await read(page);
        for (const large of ["150%", "115%"]) {
          const style = await page.addStyleTag({ content: `html { font-size: ${large}; }` }), grown = await read(page);
          is(`${wide} ${lang}: text at ${large} changes no title`, large === "115%" || !near(grown, fresh.here), grown);
          await style.evaluate((e) => e.remove());
          const now = await read(page); is(`${wide} ${lang}: another size after text at ${large} and back`, near(now, fresh.here), [now, fresh.here]);
        }
      });
      wrong.push(...await visit(browser, set, other, async (page, is) => {
        fresh.there = await read(page); await pick(page, lang);
        const now = await read(page); is(`${wide}: another size after a change to ${lang}`, near(now, fresh.here), [now, fresh.here]);
        await pick(page, lang === "en" ? "zh" : "en");
        const back = await read(page); is(`${wide}: another size after ${lang} and back`, near(back, fresh.there), [back, fresh.there]);
      }));
      wrong.push(...await visit(browser, { ...set, late: 900 }, at, async (page, is) => {
        const now = await read(page), when = await page.evaluate(() => performance.getEntriesByType("resource").filter((e) => /\.woff2\?late/.test(e.name)).map((e) => Math.round(e.responseEnd)));
        is(`${wide} ${lang}: another size when the font is late`, when.length > 0 && Math.max(...when) > 800 && near(now, fresh.here), [when, now, fresh.here]);
      }));
      return wrong;
    }))).flat();
  },
  /* The one picture people should remember. Every point of the line is compared with every letter around it. */
  async "the string bends at the slip, crosses no letter and ends as the cursor"(browser, broken) {
    const jobs = [[320, 700], [375, 844], [402, 874], [420, 912], [440, 956], [768, 1024], [1160, 800], [1440, 900], [1440, 768]].flatMap((size) => ["zh", "en"].flatMap((lang) => (size[0] > 600 ? [1] : [1, 1.235, [1.235, 1.53], 1.5, 2]).flatMap((times) => (size[0] > 374 && size[0] < 441 ? [false, true] : [false]).map((framed) => [size, lang, times, framed]))));
    const some = [[[420, 912], "zh", 1.235, false], [[1440, 900], "zh", 1, false], [[375, 844], "en", 1.5, false]];
    return (await Promise.all((broken ? some : jobs).map(([size, lang, times, framed]) => visit(browser, { size, calm: true, bent: [times, times].flat().slice(0, 2), framed, broken }, lang === "en" ? "/?lang=en" : "/", async (page, is) => {
      const doc = framed ? page.frames()[1] : page;
      await doc.waitForFunction(() => document.fonts.status === "loaded");
      await later(120);
      for (const [i, m] of (await doc.evaluate(line)).entries()) {
        const when = `${size[0]} ${lang} ×${times}${framed ? " in a frame" : ""} ${i}: `, slips = i === 1; /* the first sentence has no slip */
        is(when + "through a letter", !m.through.length, m.through.slice(0, 4));
        is(when + "not one line for the sentence", m.paths === 1 && (slips ? m.rows === 1 : m.rows < 3), m);
        is(when + "not under the last row", m.base > m.low && m.base < m.low + 0.6 * m.em, m);
        is(when + "bent somewhere else than at the slip", slips ? m.bends.length === 1 && Math.abs(m.bends[0][0] - m.slip) < 0.1 * m.em && m.bends[0][1] > 0.4 * m.em : !m.bends.length, m);
        is(when + "the wrong character", m.at === (slips ? "下" : ""), m.at);
        is(when + "does not come in from the edge of the page", m.first <= 0, m.first);
        is(when + "does not end as the cursor", Math.abs(m.end[0] - m.caret) < 1 && m.standing, m);
        is(when + "a sharp corner", m.sharp < 40, m.sharp);
        is(when + "leaves the window", m.right <= m.visible, m);
        is(when + "too thin to see", m.thick >= 4, m.thick);
        if (slips) is(when + "the note is not under the bend", m.note[0] - 2 <= m.slip && m.slip <= m.note[1] + 2 && m.note[2] - m.base - m.bends[0][1] < 0.6 * m.em, m);
      }
    })))).flat();
  },
  async "engineers’ words stay in the technical part"(browser, broken) {
    return visit(browser, { broken }, "/", async (page, is) => {
      for (const lang of ["zh", "en"]) {
        await page.click(`[data-set-lang="${lang}"]`);
        const bad = await page.evaluate(() => [...document.querySelectorAll("main section")].filter((e) => !e.querySelector("#metrics")).map((e) => e.textContent).join(" ").match(/\b(npm|cli|bug|API|PM|sync|review|deploy|commit|meeting)\b/g));
        is(lang + ": outside the technical part", !bad, bad);
      }
    });
  },
  /* On a real phone nobody could tell the headings from the examples, and then from the text. A heading is bold and at least twice as large as the
     text, which has a softer colour and fills its lines. Every example has one lighter look and stays under a heading as drawn, even where a phone
     enlarges the examples more, and an example stands nearer to its own heading than to the next. */
  async "headings lead and examples follow"(browser, broken) {
    const jobs = [[375, 1, 1], [390, 1, 1], [420, 1.235, 1.53], [768, 1, 1], [1440, 1, 1], [320, 1.235, 1.53], [320, 2, 2]].flatMap(([wide, ...bent]) => ["zh", "en"].map((lang) => [wide, lang, bent]));
    return (await Promise.all((broken ? jobs.slice(4, 6) : jobs).map(([wide, lang, bent]) => visit(browser, { size: [wide, 900], calm: true, bent, broken }, lang === "en" ? "/?lang=en" : "/", async (page, is) => {
      await later(200);
      const read = () => page.evaluate(() => {
        const range = document.createRange(), look = (e) => { const n = document.createTreeWalker(e, NodeFilter.SHOW_TEXT); let t = n.nextNode(); while (!t.data.trim()) t = n.nextNode(); const i = t.data.search(/\S/); range.setStart(t, i); range.setEnd(t, i + 1); const css = getComputedStyle(t.parentElement); return [range.getBoundingClientRect().height, Number(css.fontWeight), css.color, parseFloat(css.lineHeight) / parseFloat(css.fontSize)]; };
        const all = (q) => [...document.querySelectorAll(q)].filter((e) => e.offsetParent).map(look), [one, two] = document.querySelectorAll(".type-one"), box = (e) => e.getBoundingClientRect();
        const gap = (a) => box(a.querySelector(".strung")).top - box(a.querySelector("h2")).bottom;
        return { h1: all("h1"), h2: all("h2"), h3: all("h3, .fix-what"), said: all(".said, .fix-text"), body: all(".hero-for, .type-after, .fix-note, .split p:not(:has(a)), .download p:not(:has(a)), .steps li"), cut: [...document.querySelectorAll(".ph")].filter((e) => !e.closest("h1, h2, .said, .fix-text")).length, side: [".split h2", ".split p", ".type h2", ".type-after"].map((q) => getComputedStyle(document.querySelector(q)).color), near: Math.max(gap(one), gap(two)), far: box(two).top - box(one).bottom };
      });
      /* On the narrowest phone the title has to fit its line, so everything is closer in size there. */
      const m = await read(), when = `${wide} ${lang} ×${bent[0]}: `, narrow = wide === 320, sizes = (list) => list.map((x) => x[0]), high = (list) => Math.max(...sizes(list)), low = (list) => Math.min(...sizes(list));
      is(when + "the title does not lead", low(m.h1) > 1.17 * high(m.h2) && low(m.h1) > (narrow ? 1.2 : 1.4) * high(m.said), m);
      is(when + "an example is as large as a heading", high(m.said) <= 0.88 * low(m.h2) && (narrow || high(m.body) < low(m.said)), m);
      is(when + "the text looks like a heading", low(m.h2) > (narrow ? 1.1 : wide < 640 && lang === "en" ? 1.5 /* its title is 32 px, to stay on two lines, and leads */ : 1.9) * high(m.body) && m.side[0] !== m.side[1] && m.side[2] !== m.side[3] && m.body.every((x) => x[3] < 1.65) && !m.cut, m);
      is(when + "the examples do not look alike", (narrow || high(m.said) / low(m.said) < 1.04) && m.said.every((x) => x[1] === 500) && [...m.h1, ...m.h2, ...m.h3].every((x) => x[1] === 800) && m.body.every((x) => x[1] === 400), m);
      is(when + "a heading is no nearer to its own example", m.far > (wide < 640 ? 3 : 4) * m.near, [m.near, m.far]);
      await page.addStyleTag({ content: ".said { font-size: calc(2.5rem * var(--fit, 1)) !important; }" });
      await page.evaluate(() => { document.querySelectorAll(".hero-for").forEach((e) => { e.style.paddingBottom = "1px"; }); });
      await later(200);
      const more = await read();
      is(when + "an example enlarged by the phone outgrows the headings", high(more.said) <= 0.88 * low(more.h2), more);
    })))).flat();
  },
  /* The text runs on until its line is full, but it does not cut a word, does not start a line with a full stop and does not leave two or three characters
     alone on the last line. The words come from the browser's own dictionary, not from the marks in app.js. */
  async "Chinese words stay whole"(browser, broken) {
    const jobs = (broken ? [360, 375, 390] : [320, 360, 375, 390, 420, 440]).flatMap((wide) => [[1, 1], [1.235, 1.53], [2, 2]].map((bent) => [wide, bent]));
    const dictionary = new Intl.Segmenter("zh-Hant-TW", { granularity: "word" });
    return (await Promise.all(jobs.map(([wide, bent]) => visit(browser, { size: [wide, 900], calm: true, bent, broken }, "/", async (page, is) => {
      await page.evaluate(() => { document.querySelector('[data-set-lang="en"]').click(); document.querySelector('[data-set-lang="zh"]').click(); for (const d of document.querySelectorAll("details")) d.open = true; }); /* as app.js writes it */
      await later(200);
      const m = await page.evaluate(() => {
        const range = document.createRange(), edge = document.documentElement.clientWidth;
        return [...document.querySelectorAll(":is(p, li)[data-i18n]")].filter((e) => e.offsetParent && !e.closest(".sr")).map((e) => {
          const walk = document.createTreeWalker(e, NodeFilter.SHOW_TEXT), lines = [""];
          let top = null, right = 0;
          for (let n = walk.nextNode(); n; n = walk.nextNode()) for (let i = 0; i < n.length; i += 1) {
            range.setStart(n, i);
            range.setEnd(n, i + 1);
            const box = [...range.getClientRects()].pop();
            if (box && box.width && n.data[i].trim()) { if (top !== null && box.top > top + box.height * 0.6) lines.push(""); top = box.top; right = Math.max(right, box.right); }
            lines[lines.length - 1] += n.data[i];
          }
          return { key: e.dataset.i18n, lines, right: Math.round(right), out: right > edge - 12 };
        });
      });
      const when = `${wide} ×${bent[0]}: `, cut = [], alone = [];
      for (const { key, lines } of m) {
        const ends = new Set(), whole = lines.join("");
        let at = 0;
        for (const { segment } of dictionary.segment(whole)) ends.add(at += segment.length);
        at = 0;
        for (const [i, text] of lines.slice(0, -1).entries()) if (!ends.has(at += text.length) && !/讀完$/.test(text) || /^[，。；：、？！」）]/.test(lines[i + 1])) cut.push(`${key} ${text.slice(-4)}/${lines[i + 1].slice(0, 4)}`);
        if (lines.length > 1 && bent[0] < 2 && lines.at(-1).replace(/[^\p{L}\p{N}]/gu, "").length < 4 && lines.at(-1).trim().length < 6) alone.push(`${key} ${lines.at(-1)}`);
      }
      is(when + "nothing to read", m.length > 40, m.length);
      is(when + "past the edge", !m.some((x) => x.out), m.filter((x) => x.out));
      is(when + "a word is cut", !cut.length, cut);
      is(when + "left alone on the last line", !alone.length, alone);
    })))).flat();
  },
  /* 「WiFi 密碼我用 LINE 傳給你」: as large as the other examples, so on two lines where one is too short. */
  async "the long sentence stays large enough to read"(browser, broken) {
    return (await Promise.all([320, 375, 390, 420, 440].flatMap((wide) => [[1, 1], [1.235, 1.53], [1.5, 1.5], [2, 2]].map((bent) => visit(browser, { size: [wide, 844], calm: true, bent, broken }, "/", async (page, is) => {
      await later(150);
      const m = (await page.evaluate(line))[0], body = await page.evaluate(() => parseFloat(getComputedStyle(document.querySelector(".type-after")).fontSize));
      const right = await page.evaluate(() => { const range = document.createRange(); range.selectNodeContents(document.querySelector(".said.is-long")); return range.getBoundingClientRect().right; });
      is(`${wide} ×${bent}: past the edge`, right <= wide - 12, right);
      is(`${wide} ×${bent}: too small`, m.em >= 1.05 * body, [m.em, body, m.rows]);
      if (wide > 374 && bent[0] === 1 || wide > 419 && bent[0] < 1.3) is(`${wide} ×${bent}: more than one line`, m.rows === 1, m.rows);
    }))))).flat();
  },
  /* Letters set to 200%: what is not a headline has to grow. */
  async "the note grows with the text"(browser, broken) {
    return (await Promise.all(["zh", "en"].map(async (lang) => {
      const sizes = {}, wrong = [];
      for (const times of [1, 2]) wrong.push(...await visit(browser, { size: [390, 844], calm: true, bent: [times, times], broken }, lang === "en" ? "/?lang=en" : "/", async (page) => {
        await later(150); (sizes.gai ||= []).push(await page.evaluate(() => parseFloat(getComputedStyle(document.querySelector(".slip")).fontSize)));
      }));
      for (const [name, [one, two]] of Object.entries(sizes)) if (!(two >= 1.8 * one)) wrong.push(`${lang} ${name}: the note stays small ${JSON.stringify([one, two])}`);
      return wrong;
    }))).flat();
  },
  /* A row of Zhuyin makes the page messy. It may only stand in a note under a bend, one key hit and one key meant. */
  async "no row of Zhuyin on the page"(browser, broken) {
    return (await Promise.all(["zh", "en"].map((lang) => visit(browser, { size: [420, 912], calm: true, broken }, lang === "en" ? "/?lang=en" : "/", async (page, is) => {
      const m = await page.evaluate(() => {
        const walk = document.createTreeWalker(document.querySelector("main"), NodeFilter.SHOW_TEXT), stray = [];
        for (let n = walk.nextNode(); n; n = walk.nextNode()) if (/[\u3105-\u3129]/.test(n.data) && !n.parentElement.closest(".slip, .sr")) stray.push(n.data);
        return { stray, notes: [...document.querySelectorAll(".slip")].map((e) => (e.textContent.match(/[\u3105-\u3129]/g) || []).length), strings: document.querySelectorAll(".cord path").length, sentences: document.querySelectorAll(".said").length };
      });
      is(lang + ": Zhuyin outside a note", !m.stray.length, m.stray);
      is(lang + ": more than the slip in a note", m.notes.length === 1 && m.notes[0] === 2, m.notes);
      is(lang + ": not one string a sentence", m.strings === m.sentences && m.strings === 2, m);
    })))).flat();
  },
  /* High contrast throws colours away. Look at the picture, not at the style. Playwright's WebKit cannot do this. */
  async "the string shows in high contrast"(browser, broken) {
    if (browser.browserType().name() !== "chromium") return [];
    return (await Promise.all(["light", "dark"].map((scheme) => visit(browser, { size: [420, 912], calm: true, broken }, "/", async (page, is) => {
      await page.emulateMedia({ forcedColors: "active", colorScheme: scheme });
      await later(150);
      const m = (await page.evaluate(line))[1]; await page.evaluate((y) => scrollTo({ top: y - 300, behavior: "instant" }), m.base); const y = (await page.evaluate(line))[1].base, png = (await page.screenshot({ clip: { x: 0, y: y - 1, width: m.slip - m.em, height: 2 } })).toString("base64");
      const share = await page.evaluate(async ([png, dark]) => {
        const bytes = Uint8Array.from(atob(png), (c) => c.charCodeAt(0)), img = await createImageBitmap(new Blob([bytes], { type: "image/png" })), c = new OffscreenCanvas(img.width, img.height).getContext("2d");
        c.drawImage(img, 0, 0);
        const d = c.getImageData(0, 0, img.width, img.height).data; let seen = 0;
        for (let i = 0; i < d.length; i += 4) if (Math.abs(d[i + 1] - (dark ? 0 : 255)) > 120) seen += 1;
        return seen / (d.length / 4);
      }, [png, scheme === "dark"]);
      is(scheme + ": the string is not there", share > 0.95, share);
    })))).flat();
  },
  /* A link inside a running sentence may be lower: its line is what one aims at. */
  async "links and buttons are tall enough for a finger"(browser, broken) {
    const jobs = [320, 390, 420].flatMap((wide) => ["zh", "en"].map((lang) => [wide, lang]));
    return (await Promise.all((broken ? jobs.slice(0, 2) : jobs).map(([wide, lang]) => visit(browser, { size: [wide, 844], mobile: true, broken }, lang === "en" ? "/?lang=en" : "/", async (page, is) => {
      const low = await page.evaluate(() => {
        document.querySelectorAll("details").forEach((d) => { d.open = true; });
        const words = (e) => e.textContent.trim().length;
        return [...document.querySelectorAll("a, button, summary")].filter((e) => e.offsetParent && !e.matches(".skip-link") && !(e.closest("p, li") && !e.closest(".foot-by, .links") && words(e.closest("p, li")) > words(e) + 3))
          .map((e) => [e.textContent.trim().slice(0, 24), Math.round(e.getBoundingClientRect().height * 10) / 10]).filter(([, h]) => h < 44);
      });
      is(`${wide} ${lang}: lower than 44`, !low.length, low);
    })))).flat();
  },
  async "names for screen readers, and nothing to stop at in vain"(browser, broken) {
    return (await Promise.all(["zh", "en"].map((lang) => visit(browser, { broken }, lang === "en" ? "/?lang=en" : "/", async (page, is) => {
      const m = await page.evaluate(() => {
        document.querySelectorAll("details").forEach((d) => { d.open = true; });
        const says = (e) => e.textContent.replace(/\s+/g, " ").trim();
        return { quiet: [...document.querySelectorAll('a[target="_blank"]')].map(says).filter((t) => !/開新分頁|opens in a new tab/.test(t)), tabs: document.querySelectorAll('a[target="_blank"]').length,
          en: document.querySelector('[data-set-lang="en"]').getAttribute("aria-label"), stops: [...document.querySelectorAll("pre")].filter((e) => e.scrollWidth <= e.clientWidth && getComputedStyle(e).whiteSpace !== "pre" && e.tabIndex >= 0).length,
          unnamed: [...document.querySelectorAll("pre[tabindex]")].filter((e) => !e.getAttribute("role") || !e.getAttribute("aria-label")).length, boxes: document.querySelectorAll("pre[tabindex]").length };
      });
      is(lang + ": a link opens a new tab without saying so", m.tabs === 12 && !m.quiet.length, m);
      is(lang + ": the button EN has no name", m.en === "EN, English", m.en);
      is(lang + ": the keyboard stops at a box that does not scroll", !m.stops, m);
      is(lang + ": a box has no name", !m.unnamed && m.boxes === 1, m);
    })))).flat();
  },
  /* Say less. Outside the folds a paragraph has two sentences at most, how we tested is not
     mentioned, and nothing outside the fold says that Taipo picks wrong: the note on leaving out the tones says what helps. How the examples were chosen is said in the fold, once. */
  async "the page says little, and says it once"(browser, broken) {
    return (await Promise.all(["zh", "en"].map((lang) => visit(browser, { broken }, lang === "en" ? "/?lang=en" : "/", async (page, is) => {
      const all = await page.evaluate(() => [...document.querySelectorAll("main p, main li")].filter((e) => !e.querySelector("p") && !e.closest("details, .sr") && e.checkVisibility()).map((e) => e.textContent.replace(/\s+/g, " ").trim()));
      const long = all.filter((t) => (t.match(lang === "zh" ? /[。？！]/g : /[.?!][”)]*(?= |$)/g) || []).length > 2), text = all.join(" ");
      is(lang + ": more than two sentences", !long.length, long);
      is(lang + ": how we tested, outside the fold", !/預先算好|排序|測試程式|詞庫|in advance|ranking|test program|dictionary/i.test(text), text.match(/.{12}(預先算好|排序|測試程式|詞庫|in advance|ranking|test program|dictionary)/i));
      const wrong = (text.match(/選錯|come out wrong|picks wrong/g) || []).length;
      is(lang + ": picks wrong, said this many times", wrong === 0, wrong);
      is(lang + ": counts of right and wrong, outside the fold", !/108|28 種|80 種|正確率|accuracy/.test(text));
    })))).flat();
  },
  /* Each of these is said once now. If a later edit drops it, the page promises more than we know. */
  async "the page still says what it does not promise"(browser, broken) {
    const FACTS = {
      zh: [/例句是挑過的，不代表整體的正確率/, /預先算好/, /v0\.1\.4 的模型/, /同一版的測試程式/, /空的個人詞庫/, /例句都是用 Mac 版算的/, /正式版的排序可能不同，iPhone 版也可能選出別的字/, /像「晚上 7 點2位」。在中文和數字之間按一次空白鍵再試/, /經 Apple 公證/, /麥克風預設會待命/, /可以關掉/, /語音和觸控落點測試才要/, /Mac 版可按 ↓ 找/, /限 M 系列晶片，macOS 14 以上/, /Mac 版的整句選字需要 macOS 15 以上。macOS 14 可以安裝，但只有基本選字。/, /Taipo 1\.1。需要 iOS 18 以上。/, /iPhone：免費，iOS 18 以上。/, /Mac：免費，限 M 系列晶片，macOS 14 以上。/, /下載 Mac 版（約 \d+(\.\d)? MB）/, /Mac 約 48 MB，iPhone 約 30 MB/, /英文前後按空白鍵/, /約 1\.2 GB/, /輕按一下右 Shift 也會開始錄音，再按一下結束；錄音中按 Esc 取消/, /約 940 MB/, /在密碼欄，Taipo 不會記住你的選字/, /檢查或下載更新時，會連網/, /已免費的功能，以後也免費/],
      en: [/We chose these examples, so they do not show overall accuracy/, /run in advance/, /model from Taipo for Mac v0\.1\.4/, /test program of the same version/, /empty personal dictionary/, /All examples were run with the Mac version/, /Rankings in the released app may differ, and the iPhone app may pick other words/, /such as 晚上 7 點2位/, /notarized by Apple/, /stays on standby/, /turn that off/, /allow Full Access/, /Only voice and the touch test need it/, /On Mac, press ↓/, /M-series chips only, macOS 14/, /Whole-sentence conversion on Mac needs macOS 15 or later\. Taipo installs on macOS 14, but with basic conversion only\./, /Taipo 1\.1\. Requires iOS 18 or later\./, /iPhone: free, iOS 18 or later\./, /Mac: free, M-series chips only, macOS 14 or later\./, /Download for Mac \(about \d+(\.\d)? MB\)/, /about 48 MB on Mac, 30 MB on iPhone/, /press Space on each side/, /about 1\.2 GB/, /quick tap of Right Shift also starts recording; tap again to stop, or press Esc while recording to cancel/, /about 940 MB/, /In password fields, Taipo does not remember/, /goes online to download/],
    };
    return (await Promise.all(["zh", "en"].map((lang) => visit(browser, { broken }, lang === "en" ? "/?lang=en" : "/", async (page, is) => {
      const text = await page.evaluate(() => document.querySelector("main").textContent.replace(/\s+/g, " ")), about = await page.getAttribute('meta[name="description"]', "content");
      for (const fact of FACTS[lang]) is(`${lang}: gone from the page: ${fact.source}`, fact.test(text));
      /* 首屏和下載區說的是同一種晶片，用詞要一樣 */
      const chips = await page.evaluate(() => [...document.querySelectorAll('[data-i18n="hero_meta_mac"], [data-i18n="mac_need"]')].map((e) => (e.textContent.replace(/\s+/g, " ").match(/限 ?[^，。]+|[^,.]+ only/) || [""])[0].trim()));
      is(lang + ": the chips have two names", chips.length === 3 && chips[0] && new Set(chips).size === 1, chips);
      is(lang + ": it promises to be right", !/都會對|不會選錯|一定(會)?(選)?對|百分之百|always (right|correct)|never wrong/i.test(text));
      is("a promise larger than the one on the page", !/永久/.test(text + about) && /已免費的功能，以後也免費/.test(about), about);
      is("the description is long or speaks of technology", about.length <= 100 && !/AI|本地|離線|零|專為|大千|v\d|模型/.test(about), about);
    })))).flat();
  },
};
if (more) Object.assign(PAGE, more.checks({ visit, grow, later }));
/* ---- run ---- */
const ONLY = new RegExp(process.argv.includes("--only") ? process.argv[process.argv.indexOf("--only") + 1] : ".");
let failed = 0;
const report = (name, wrong) => { if (wrong.length) failed += 1; console.log((wrong.length ? "FAIL " : "ok   ") + name + (wrong.length ? "\n       " + wrong.join("\n       ") : "")); };
async function pool(jobs, width = 8) {
  const line = jobs.slice();
  await Promise.all(Array.from({ length: width }, async () => { for (let j = line.shift(); j; j = line.shift()) await j(); }));
}

const SIZES = [[320, 700], [390, 844], ...(more ? [[430, 932]] : []), [768, 1024], [1040, 800], [1160, 800], [1440, 900], [1440, 768]];
if (process.argv.includes("--broken")) {
  const js = (from, to) => ({ file: "app.js", from, to }), css = (from, to) => ({ file: "styles.css", from, to });
  const at = (size, lang, scale) => (b, broken) => layout(b, size, lang, scale, broken);
  const BROKEN = [
    ["phones load the Mac film, too", { file: "index.html", from: '<source media="not all and (min-width: 640px)" srcset="assets/film/ios-typing-poster.png">', to: "" }, PAGE["phones get the iPhone film, and other screens the Mac film"], "phones get the iPhone film", /352x764 zh 100%: the files of the other film/],
    ["the picture and the styles change at different widths", { file: "index.html", from: '(min-width: 640px)', to: "(min-width: 900px)" }, PAGE["phones get the iPhone film, and other screens the Mac film"], "phones get the iPhone film", /800x900 zh 200%: typing: the wrong film/],
    ["the styles change with the size of the letters", css("@media (min-width: 640px) { .on-narrow { display: none; } }", "@container page (min-width: 40rem) { .on-narrow { display: none; } }"), PAGE["phones get the iPhone film, and other screens the Mac film"], "phones get the iPhone film", /800x900 zh 200%: two films/],
    ["the hidden link takes the space", css(".actions + .hero-meta, .hero-more + .hero-meta { margin-top: 14px; }", ".actions + .hero-meta { margin-top: 14px; }"), PAGE["phones get the iPhone film, and other screens the Mac film"], "phones get the iPhone film", /800x900 zh 200%: the hidden link takes/],
    ["the English title for phones is small", css("line-height: 1.15; max-width: none; }", "line-height: 1.15; }"), PAGE["phones get the iPhone film, and other screens the Mac film"], "phones get the iPhone film", /352x764 en 100%: the title is small/],
    ["a film does not loop", { file: "index.html", from: " loop ", to: " " }, PAGE["phones get the iPhone film, and other screens the Mac film"], "phones get the iPhone film", /the wrong film/],
    ["each film remembers for itself that it was stopped", js("buildFilms([...place.querySelectorAll(\".film\")])", "place.querySelectorAll(\".film\").forEach((film) => buildFilms([film]))"), PAGE["a stopped film stays stopped when the other film takes over"], "a stopped film stays stopped", /against the visitor/],
    ["the single file links to the Chinese page", js("'a[href*=\"/ios/\"]'", "'a[href^=\"/ios/\"]'"), PAGE["the links of the single file follow the language"], "the links of the single file", /in en/],
    ["the last file alone tells", js("files.every((file) => failed.has(file))", "failed.has(files[files.length - 1])"), PAGE["one bad file does not take the button away"], "one bad file", /went with the last file/],
    ["the next file is not tried", js("now.remove();", ""), PAGE["one bad file does not take the button away"], "one bad file", /next one is not tried/],
    ["other screens show the iPhone film", css("@media (min-width: 640px) { .on-narrow { display: none; } }", ""), PAGE["phones get the iPhone film, and other screens the Mac film"], "phones get the iPhone film", /1280x800 zh 100%: two films/],
    ["the film plays for people who asked for less motion", js("calm.matches || !!", "!!"), PAGE["the film plays by itself, and only when it should"], "the film plays by itself", /calm: only/],
    ["the film plays for people who save data", js("!!(navigator.connection && navigator.connection.saveData)", "false"), PAGE["the film plays by itself, and only when it should"], "the film plays by itself", /saving: only/],
    ["the film plays where nobody sees it", js("if (!wanted() || !near)", "if (!wanted())"), PAGE["the film plays by itself, and only when it should"], "the film plays by itself", /nobody sees/],
    ["the film starts again by itself", js("near = seen[seen.length - 1].isIntersecting;", "near = seen[seen.length - 1].isIntersecting; if (!near && !wanted()) press();"), PAGE["the film plays by itself, and only when it should"], "the film plays by itself", /against the visitor/],
    ["a stopped film starts again after less motion", js("wanted = !stopped && !quietly();", "wanted = !quietly();"), PAGE["the film plays by itself, and only when it should"], "the film plays by itself", /starts again after less motion/],
    ["the picture of the film cannot be seen", css(".film-still, .film-video { position: absolute;", ".film-still { visibility: hidden; } .film-still, .film-video { position: absolute;"), PAGE["the film plays by itself, and only when it should"], "the film plays by itself", /calm: the picture cannot be seen/],
    ["the film stands still for good", js("video.play().catch(", "Promise.resolve().catch("), PAGE["the film plays by itself, and only when it should"], "the film plays by itself", /plays by itself/],
    ["the film cannot be stopped", { file: "index.html", from: '<div class="film-bar">', to: '<div class="film-bar" hidden style="display: none">' }, PAGE["the film plays by itself, and only when it should"], "the film plays by itself", /button says pause/],
    ["the film is loaded at once", { file: "index.html", from: 'preload="none"', to: 'preload="auto"' }, PAGE["the film plays by itself, and only when it should"], "the film plays by itself", /for nothing/],
    ["the film hides the picture before it plays", css(".js .film-video { opacity: 0; }", ""), PAGE["the film plays by itself, and only when it should"], "the film plays by itself", /only the picture/],
    ["a refused film says it plays", js('if (e.name === "NotAllowedError") refuse();', ""), PAGE["the film plays by itself, and only when it should"], "the film plays by itself", /refused/],
    ["a broken film keeps its button", js('film.classList.toggle("is-broken", files.every((file) => failed.has(file)))', "void 0"), PAGE["the film plays by itself, and only when it should"], "the film plays by itself", /not loaded/],
    ["the film button forgets what it does", js("word.dataset.i18n = key;", ""), PAGE["the film plays by itself, and only when it should"], "the film plays by itself", /another language/],
    ["the film is pushed down", css(".hero-try { grid-column: 2; grid-row: 1 / 6; align-self: center; margin-top: 0; }", ".hero-try { padding-top: 420px; }"), PAGE["the title, the film and a download button are on the first screen"], "the title, the film and a download button are on the first screen", /below the first screen/],
    ["the string runs through the sentence", js("mid + em * 0.82", "mid + em * 0.4"), PAGE["the string bends at the slip, crosses no letter and ends as the cursor"], "the string", /through a letter/],
    ["the bend is one character off", js("cord.slip = (at.left + at.right) / 2 - from.left;", "cord.slip = at.right + em / 2 - from.left;"), PAGE["the string bends at the slip, crosses no letter and ends as the cursor"], "the string", /somewhere else/],
    ["the bend hardly shows", js("em * 0.52, turn", "em * 0.2, turn"), PAGE["the string bends at the slip, crosses no letter and ends as the cursor"], "the string", /somewhere else/],
    ["the string stops before the cursor", js(", b), [end.x, end.top]);", ", b));"), PAGE["the string bends at the slip, crosses no letter and ends as the cursor"], "the string", /end as the cursor/],
    ["the string turns a corner", js("length: 28 }, (_, i) => {\n      const t = (i + 1) / 28", "length: 2 }, (_, i) => {\n      const t = (i + 1) / 2"), PAGE["the string bends at the slip, crosses no letter and ends as the cursor"], "the string", /sharp corner/],
    ["the note stays at the left", js("note.style.transform =", "note.dataset.x ="), PAGE["the string bends at the slip, crosses no letter and ends as the cursor"], "the string", /under the bend/],
    ["a row of Zhuyin comes back", { file: "index.html", from: '<p class="fix-text" lang="zh-Hant-TW">昶', to: '<p>ㄔㄤˇ</p><p class="fix-text" lang="zh-Hant-TW">昶' }, PAGE["no row of Zhuyin on the page"], "no row of Zhuyin on the page", /outside a note/],
    ["the string in a colour that is thrown away", css(".cord path { stroke: CanvasText; }", ".cord path { stroke: Canvas; }"), PAGE["the string shows in high contrast"], "the string shows in high contrast", /not there/],
    ["a dark page with a light page’s grey", css("--fg-soft: #b8bcc6; --mark: var(--blue-light); --rule: #717783; }\n  .ground-ink", "--fg-soft: #4a4e57; --mark: var(--blue-light); --rule: #717783; }\n  .ground-ink"), PAGE["light and dark can be read everywhere"], "light and dark can be read everywhere", /dark: too little/],
    ["the dark string in the light page’s blue", css("--mark: var(--blue-light); --rule: #717783; }\n  .ground-ink { --bg: var(--lift);", "--mark: var(--blue); --rule: #717783; }\n  .ground-ink { --bg: var(--lift); --mark: var(--blue);"), PAGE["light and dark can be read everywhere"], "light and dark can be read everywhere", /the string/],
    ["the dark film runs into the page", css("box-shadow: 0 0 0 1px var(--rule);", ""), PAGE["light and dark can be read everywhere"], "light and dark can be read everywhere", /bottom of the film/],
    ["a white slab on the dark page", css("--lift: #282b32;", "--lift: #faf9f6;"), PAGE["light and dark can be read everywhere"], "light and dark can be read everywhere", /bright at/],
    ["the icon melts into the dark page", css("outline: 1px solid #717783;", ""), PAGE["light and dark can be read everywhere"], "light and dark can be read everywhere", /icon/],
    ["the dark button keeps the light blue", css(".button:not(.button-line) { background: var(--blue-light); border-color: var(--blue-light); color: var(--ink); }", ""), PAGE["light and dark can be read everywhere"], "light and dark can be read everywhere", /button/],
    ["the light page’s small print fades", css("body, .ground-pale { --bg: var(--paper); --fg: var(--ink); --fg-soft: #4a4e57;", "body, .ground-pale { --bg: var(--paper); --fg: var(--ink); --fg-soft: #9a9ea7;"), PAGE["light and dark can be read everywhere"], "light and dark can be read everywhere", /light: too little/],
    ["no frame around the focus", css(":focus-visible { outline: 3px solid var(--mark);", ":focus-visible { outline: 3px solid var(--bg);"), PAGE["focus and selection show in light and dark"], "focus and selection show in light and dark", /no frame/],
    ["selected letters disappear", css("::selection { background: var(--blue-light); color: var(--ink); }", "::selection { background: var(--blue-light); color: var(--blue-light); }"), PAGE["focus and selection show in light and dark"], "focus and selection show in light and dark", /selected letters/],
    ["the titles forget the text size and the language", js('text ? text.getBoundingClientRect().height : 0, lang]', 'text ? 0 : 0]'), PAGE["text comes back to its size"], "text comes back to its size", /another size after/],
    ["a title stays small after large text", js('    if (fresh) document.querySelectorAll("[style*=--fit]").forEach((el) => el.style.removeProperty("--fit"));\n', '    fresh = false;\n'), PAGE["text comes back to its size"], "text comes back to its size", /and back/],
    ["the string keeps its old colour", js("box.append(svg);", "path.style.stroke = getComputedStyle(box).getPropertyValue(\"--mark\"); box.append(svg);"), PAGE["the page follows the system at once"], "the page follows the system at once", /not the dark page/],
    ["the dark page prints dark", css("@media screen and (prefers-color-scheme: dark)", "@media (prefers-color-scheme: dark)"), PAGE["paper stays light"], "paper stays light", /another page/],
    ["the bar stays white", { file: "index.html", from: 'content="#141518" media="(prefers-color-scheme: dark)"', to: 'content="#ffffff" media="(prefers-color-scheme: dark)"' }, PAGE["the browser is told about both colours"], "the browser is told about both colours", /bar is not/],
    ["scroll bars stay light", css("color-scheme: dark; --paper", "--paper"), PAGE["the browser is told about both colours"], "the browser is told about both colours", /scroll bars/],
    ["the pick is forgotten", { file: "index.html", from: "localStorage.setItem(KEY, picked)", to: "void 0" }, PAGE["the button switches light and dark"], "the button switches light and dark", /one press/],
    ["the pick stays when it is the system’s colour", { file: "index.html", from: "next === follow() ? null : next", to: "next" }, PAGE["the button switches light and dark"], "the button switches light and dark", /two presses/],
    ["it flashes", { file: "index.html", from: "read(); show();\n      document", to: "setTimeout(() => { read(); show(); }, 120);\n      document" }, PAGE["the button switches light and dark"], "the button switches light and dark", /flashes/],
    ["the bar and the tab icon keep the old colour", { file: "index.html", from: "else part.media = now;", to: "" }, PAGE["the button switches light and dark"], "the button switches light and dark", /one press/],
    ["the button always says dark", css(".theme .to-dark { display: none; }\n  .theme .to-light { display: block; }", ""), PAGE["the button switches light and dark"], "the button switches light and dark", /one press/],
    ["another tab keeps the old colour", { file: "privacy/index.html", from: 'window.addEventListener("storage"', to: 'window.addEventListener("nothing"' }, PAGE["the button switches light and dark"], "the button switches light and dark", /the other tab/],
    ["a picked colour goes to paper", { file: "index.html", from: '"(min-width: 0)") : "not all"', to: '"(min-width: 0)").replace("screen and ", "") : "not all"' }, PAGE["a picked colour looks the same, strings and paper too"], "a picked colour looks the same, strings and paper too", /on paper/],
    ["refused storage stops the button", { file: "index.html", from: "catch { /* it still works, it is only not remembered */ }", to: "finally { void 0; }" }, PAGE["the button works where nothing can be stored"], "the button works where nothing can be stored", /refused/],
    ["the name pushes the button out", css(".wordmark { display: flex; flex: 0 1 auto; flex-wrap: wrap; align-items: center; align-content: flex-start; gap: 10px;", ".wordmark { display: flex; flex: none; align-items: center; gap: 120px;"), PAGE["the first row holds on phones"], "the first row holds on phones"],
    ["a small button", css("justify-content: center; width: 44px; height: 44px; padding: 0;", "justify-content: center; width: 30px; height: 30px; padding: 0;"), PAGE["the first row holds on phones"], "the first row holds on phones"],
    ["the examples are as large as the headings again", css(".said, .fix-text { font-size: calc(1.25rem * var(--fit, 1)); font-weight: 500;", ".said, .fix-text { font-size: calc(1.625rem * var(--fit, 1)); font-weight: 700;"), PAGE["headings lead and examples follow"], "headings lead", /do not look alike/],
    ["the text has the colour of the headings", css("background: var(--bg); color: var(--fg-soft); }", "background: var(--bg); color: var(--fg); }"), PAGE["headings lead and examples follow"], "headings lead", /looks like a heading/],
    ["the text is cut into short lines again", js('slip_body: "Taipo 會看_前後文，幫你選字。"', 'slip_body: "Taipo 會看_前後文，|幫你選字。"'), PAGE["headings lead and examples follow"], "headings lead", /looks like a heading/],
    ["an example may outgrow its heading", js("title ? undefined : () => 0.84 * tall(head) / tall(el)", "undefined"), PAGE["headings lead and examples follow"], "headings lead", /outgrows/],
    ["the sections stand close together", css(".type-one + .type-one { margin-top: 48px; }", ".type-one + .type-one { margin-top: 24px; }"), PAGE["headings lead and examples follow"], "headings lead", /no nearer/],
    ["a word is cut at the end of a line", css(".whole { white-space: nowrap; }", ""), PAGE["Chinese words stay whole"], "Chinese words stay whole", /cut:/],
    ["two characters are left on the last line", js("(a + b).length < 9 ? a + b : all", "(document.querySelectorAll('p, li').forEach((e) => { e.style.textWrap = 'wrap'; }), all)"), PAGE["Chinese words stay whole"], "Chinese words stay whole", /left alone/],
    ["the text cannot break", css(".whole { white-space: nowrap; }", "[data-i18n] { white-space: nowrap; }"), PAGE["Chinese words stay whole"], "Chinese words stay whole", /past the edge/],
    ["the long sentence never takes two lines", css(".said.is-long, html:not(.js) .said { white-space: normal; }", "html:not(.js) .said { white-space: normal; }"), PAGE["the long sentence stays large enough to read"], "the long sentence stays large enough", /past the edge/],
    ["the string is measured by the computed size", js('const em = cord.em = all.find((c) => c.text > "\\u3000").box.width', "const em = cord.em = parseFloat(getComputedStyle(cord.box.querySelector('.said')).fontSize) * 0.6"), PAGE["the string bends at the slip, crosses no letter and ends as the cursor"], "the string", /through a letter|somewhere else|not under/],
    ["no string without script", css("html:not(.js) .said-text::before, ", ""), PAGE["without script"], "without script", /under every sentence/],
    ["an engineer’s sentence on the way", js('mix_body: "一次_都不用，', 'mix_body: "回 PM 也不用，'), PAGE["engineers’ words stay in the technical part"], "engineers’ words stay in the technical part"],
    ["nobody says it is a Zhuyin keyboard", js('hero_for: "一套_注音輸入法。', 'hero_for: "一套輸入法。'), PAGE["the title, the film and a download button are on the first screen"], "the title, the film and a download button are on the first screen", /says what/],
    ["address keeps no language", js("history.replaceState(null", "void (null"), PAGE["language survives reload"], "language survives reload"],
    ["dead buttons without script", css("html:not(.js) :is(.langs, .theme) { display: none; }", ""), PAGE["without script"], "without script"],
    ["an old word returns", js('dl_title: "免費下載"', 'dl_title: "帶一枝回去"'), PAGE["words that must not come back"], "words that must not come back"],
    ["a phone number comes back", { file: "index.html", from: ">可以用 LINE Pay 嗎<", to: ">我的電話是0912345678<" }, PAGE["words that must not come back"], "words that must not come back", /0912/],
    ["an example goes back to English", { file: "index.html", from: ">我快到了你先點<", to: ">我快到了你先 order<" }, PAGE["words that must not come back"], "words that must not come back", /Chinese has a word/],
    ["enlarged text is not measured", js("if (!Number.isFinite(share) || (fit === 1 && share > 0.996)) return;", "return;"), PAGE["the page fits when iOS enlarges the text"], "the page fits when iOS enlarges the text", /window|sideways|a word is split/],
    ["a heading breaks inside a word", css(":is(h1, h2) { word-break: keep-all; }", ":is(h1, h2) { word-break: break-all; }"), PAGE["the page fits when iOS enlarges the text"], "the page fits when iOS enlarges the text", /word is split/],
    ["the title is sized by the page width again", css("  .hero-title { font-size: calc(2.5rem * var(--fit, 1)); }", "  .hero-title { font-size: min(4.5rem, 14.2cqw); }"), PAGE["the title and the examples fit when a phone draws text larger"], "the title and the examples fit when a phone draws text larger", /runs past|two lines/],
    ["the answer is not measured", js('".hero-title, main h2, .said, .fix-text").forEach', '".hero-title, main h2").forEach'), PAGE["headings lead and examples follow"], "headings lead", /outgrows/],
    ["the note stays small", js("note.style.transform =", 'note.style.fontSize = "15px"; note.style.transform ='), PAGE["the note grows with the text"], "the note grows with the text", /stays small/],
    ["a link too low for a finger", css("width: 52px; height: 44px;", "width: 52px; height: 34px; min-height: 0;"), PAGE["links and buttons are tall enough for a finger"], "links and buttons are tall enough", /lower than 44/],
    ["a new tab without a word", js('new_tab: "（開新分頁）"', 'new_tab: ""'), PAGE["names for screen readers, and nothing to stop at in vain"], "names for screen readers", /without saying so/],
    ["it explains too much", js('voice_body: "中文裡_夾著英文_說也可以。"', 'voice_body: "中文裡夾著英文說也可以。|不用切換。|也不用連網。"'), PAGE["the page says little, and says it once"], "the page says little, and says it once", /two sentences/],
    ["the misses come back", js('slip_body: "Taipo 會看_前後文，幫你選字。"', 'slip_body: "Taipo 會看前後文，幫你選字，|另外 28 種會選錯。"'), PAGE["the page says little, and says it once"], "the page says little, and says it once", /this many times/],
    ["it promises to be right", js('slip_body: "Taipo 會看_前後文，幫你選字。"', 'slip_body: "Taipo 會看前後文，|手滑也都會對。"'), PAGE["the page still says what it does not promise"], "the page still says what it does not promise", /promises to be right/],
    ["how we tested comes back", js('tone_body: "打上_聲調會更準。"', 'tone_body: "打上聲調會更準，|例子是預先算好的。"'), PAGE["the page says little, and says it once"], "the page says little, and says it once", /outside the fold/],
    ["a fact goes missing", js("這個檔案_經 Apple 公證。", ""), PAGE["the page still says what it does not promise"], "the page still says what it does not promise", /公證/],
    ["only the iPhone app is said to be free", js("Mac：免費，限", "Mac：限"), PAGE["the page still says what it does not promise"], "the page still says what it does not promise", /gone from the page: Mac：免費/],
    ["the first screen and the download part name the chips differently", js("Mac: free, M-series chips only", "Mac: free, Apple silicon only"), PAGE["the page still says what it does not promise"], "the page still says what it does not promise", /the chips have two names/],
    ["the size of the download is not filled in", js("下載 Mac 版（約 ", "下載 Mac 版（【待填：安裝檔大小】）（"), PAGE["the page still says what it does not promise"], "the page still says what it does not promise", /gone from the page: 下載 Mac 版/],
    ["free for ever", { file: "index.html", from: "已免費的功能，以後也免費。\"", to: "打字永久免費。\"" }, PAGE["the page still says what it does not promise"], "the page still says what it does not promise", /larger than/],
    ["the description speaks of technology", { file: "index.html", from: 'content="Taipo 是一套注音輸入法。', to: 'content="Taipo 是本地 AI 輸入法。' }, PAGE["the page still says what it does not promise"], "the page still says what it does not promise", /speaks of technology/],
    ["the download is not in the first row", css(".nav .is-far, .nav .is-long { display: none; }", ".nav a { display: none; }"), PAGE["the first row holds on phones"], "the first row holds on phones", /"menu":""/],
    ["the menu has one more link", { file: "index.html", from: '<a href="#download">下載</a>', to: '<a href="#download">下載</a><a href="more/">更多</a>' }, PAGE["every link leads somewhere, and every file is reached"], "every link leads somewhere", /the menu: .*更多/],
    ["a link leads to no place on the page", { file: "privacy/index.html", from: 'href="../#privacy"', to: 'href="../#private"' }, PAGE["every link leads somewhere, and every file is reached"], "every link leads somewhere", /leads to no place/],
    ["no page leads to the policy", { file: ["index.html", "ios/index.html"], from: 'href="/privacy', to: 'data-was="/privacy' }, PAGE["every link leads somewhere, and every file is reached"], "every link leads somewhere", /no page leads to a file of the site.*privacy\/index\.html/],
    ["the way home forgets the language", { file: "privacy/index.html", from: 'next === "en" ? "../?lang=en" : "../"', to: '"../"' }, PAGE["the way back home keeps the language and the colour"], "the way back home keeps the language and the colour", /back home/],
    ["a link of the home page is marked as the page itself", { file: "index.html", from: '<a href="#download">下載</a>', to: '<a href="#download" aria-current="page">下載</a>' }, PAGE["the way back home keeps the language and the colour"], "the way back home keeps the language and the colour", /: \/ has a link marked as the page already/],
    ["a link of the policy is marked as the page itself", { file: "privacy/index.html", from: '<a href="../#download">下載</a>', to: '<a href="../#download" aria-current="page">下載</a>' }, PAGE["the way back home keeps the language and the colour"], "the way back home keeps the language and the colour", /: \/privacy\/ has a link marked as the page already/],
    ["the other language takes the focus away", { file: "privacy/index.html", from: "if (!document.activeElement.offsetParent)", to: "if (false)" }, PAGE["the way back home keeps the language and the colour"], "the way back home keeps the language and the colour", /focus is lost/],
    ...(more ? more.broken(PAGE) : []),
    ["the menu needs two rows", css("padding-inline: 3px; text-decoration", "padding-inline: 90px; text-decoration"), PAGE["the first row holds on phones"], "the first row holds on phones", /"high":(8|9|1\d)\d?/],
    ["the tags of the policy are enlarged twice", css("gap: 0 24px; font-size: var(--size); font-weight: 600; }", "gap: 0 24px; font-weight: 600; }"), PAGE["text on one level has one size on a phone that enlarges it"], "text on one level has one size", /without a size/],
    ["a touched link stays blue", css("@media (hover: hover) { .nav a:hover { text-decoration-line: underline; } }", ".nav a:hover { text-decoration-line: underline; }"), PAGE["text on one level has one size on a phone that enlarges it"], "text on one level has one size", /hover colour behind/],
    ["the home page says that something is not done", { file: "index.html", from: 'aria-label="EN, English"', to: 'aria-label="EN 還沒測"' }, PAGE["nothing is said about work in progress"], "nothing is said about work in progress", /還沒測/],
    ["the name sits lower than the buttons", css("font-size: 1.25rem; line-height: 1; white-space: nowrap;", "font-size: 1.25rem; line-height: 44px; white-space: nowrap;"), PAGE["the first row holds on phones"], "the first row holds on phones", /"level":5/],
    ["the page is full from side to side", css(".hero-title { --room: .86;", ".hero-title { --room: 1;"), PAGE["phones keep some room"], "phones keep some room", /"title":(0\.9|1)/],
    ["the name lands on the title", css("margin-right: auto; overflow: clip;", "margin-right: auto;"), async (b, broken) => (await Promise.all([1, 2].map((scale) => layout(b, [390, 844], "en", scale, broken)))).flat(), "layout 390 en 100% and 200%", new RegExp(`^overlap at rest .*\\["Taipo","(${["Type two", "Taipo ", ...(more ? more.titles : [])].join("|")})`)],
    ["keys sit on each other", css(".cell { color: var(--fg); font-weight: 600; }", ".cell { color: var(--fg); font-weight: 600; display: inline-block; width: 6px; }"), at([390, 844], "zh", 2), "layout 390 zh 200%", /^overlap/],
    ["desktop columns ignore the font size", css("(min-width: 72rem)", "(min-width: 1040px)"), at([1160, 800], "zh", 2), "layout 1160 zh 200%", /^squeezed/],
    ["the sentence does not fit", css(".type .strung { margin-top: 14px; }", ".type .said { font-size: 14rem !important; }"), at([1160, 1000], "zh", 1), "layout 1160 zh", /^window|sideways/],
    ["title pushes the button down", css(".hero-say { grid-row: 4; margin-top: 12px; }", ".hero-say { grid-row: 4; margin-top: 760px; }"), at([1440, 768], "zh", 1), "layout 1440x768 zh", /^download button/],
    ["words may break anywhere", css(".zh { white-space: nowrap; }", 'html[data-lang="en"] body p { line-break: anywhere; max-width: 4ch; }'), at([390, 844], "en", 1), "layout 390 en", /^split/],
    ["skip link peeks in", css("top: -12rem;", "top: -60px;"), at([390, 844], "zh", 2), "layout 390 zh 200%", /^skip link/],
    ["Mac first on a phone", css(".get-wide { display: none; }", ".get-narrow { display: none; }"), at([390, 844], "zh", 1), "layout 390 zh"],
  ];
  const [engine, browser] = engines[0], chosen = BROKEN.filter(([what, , , label]) => ONLY.test(what + " " + (label || "")));
  const before = new Map(); // several breaks share a check, the healthy site needs it once
  await pool(chosen.map(([what, broken, check, label, about = /./]) => async () => {
    const run = check;
    if (!before.has(check)) before.set(check, run(browser));
    const [well, ill] = [await before.get(check), await run(browser, broken)];
    const noticed = ill.find((w) => about.test(w) && !/^(script error|stopped)/.test(w)), good = !well.length && !!noticed;
    if (!good) failed += 1;
    console.log(`${good ? "ok  " : "FAIL"} ${engine} broken: ${what} -> ${label || check}: ${well.length ? "FAILS BEFORE BREAKING " + well[0] : noticed || "NOT NOTICED " + ill.slice(0, 3).join("; ")}`);
  }));
} else {
  const jobs = [], add = (name, work) => jobs.push([name, async () => report(name, await work())]);
  for (const [engine, browser] of engines) {
    for (const size of SIZES) for (const lang of ["zh", "en"]) for (const scale of [1, 2]) add(`${engine} layout ${size.join("x")} ${lang} ${scale * 100}%`, () => layout(browser, size, lang, scale));
    for (const name of Object.keys(PAGE)) add(`${engine} ${name}`, () => PAGE[name](browser));
  }
  await pool(jobs.filter(([name]) => ONLY.test(name)).map(([, job]) => job));
}
await Promise.all(engines.map(([, b]) => b.close()));
server.close();
if (Object.keys(lowest).length && !process.argv.includes("--broken")) console.log("lowest contrast: " + Object.entries(lowest).sort().map(([k, [v, what]]) => `${k} ${(Math.floor(v * 100) / 100).toFixed(2)} (${what})`).join("; "));
console.log(failed ? `${failed} failed` : "all passed");
process.exit(failed ? 1 : 0);
