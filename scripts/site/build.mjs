#!/usr/bin/env node
/* Writes the generated parts of site/: the zh text of index.html (from the dictionary in app.js), the recorded slip,
   and what the two pages share: the row at the top, the light/dark button with its script, and the language of the smaller page.
     node scripts/site/build.mjs          write
     node scripts/site/build.mjs --check  exit 1 when a page is out of date */
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { fileURLToPath } from "node:url";
import { compare, more } from "./more.mjs";

const SITE = path.join(path.dirname(fileURLToPath(import.meta.url)), "../../site");
const wrong = more ? more.problems() : []; /* before anything is written */
if (wrong.length) { console.error("nothing is written:\n  " + wrong.join("\n  ")); process.exit(1); }
const read = (f) => fs.readFileSync(path.join(SITE, f), "utf8");
const app = read("app.js");
const zh = vm.runInNewContext("(" + app.slice(app.indexOf("{", app.indexOf("const I18N =")), app.indexOf("\n  };\n") + 4) + ")").zh;
/* The slip on the page: one recorded line of docs/design/site-redesign-2026-12-23/slip-gai.tsv. */
const later = { text: "可以改到下禮拜嗎", keys: "dk3u3e932l4vu84xu3194a87", show: "dk3u3e932l4gu84xu3194a87", ends: [2, 4, 7, 10, 14, 17, 20, 23], roman: null };

const ZHUYIN = { 1: "ㄅ", q: "ㄆ", a: "ㄇ", z: "ㄈ", 2: "ㄉ", w: "ㄊ", s: "ㄋ", x: "ㄌ", e: "ㄍ", d: "ㄎ", c: "ㄏ", r: "ㄐ", f: "ㄑ", v: "ㄒ", 5: "ㄓ", t: "ㄔ", g: "ㄕ", b: "ㄖ", y: "ㄗ", h: "ㄘ", n: "ㄙ", u: "ㄧ", j: "ㄨ", m: "ㄩ", 8: "ㄚ", i: "ㄛ", k: "ㄜ", ",": "ㄝ", 9: "ㄞ", o: "ㄟ", l: "ㄠ", ".": "ㄡ", 0: "ㄢ", p: "ㄣ", ";": "ㄤ", "/": "ㄥ", "-": "ㄦ", 3: "ˇ", 4: "ˋ", 6: "ˊ", 7: "˙" };
const roman = (d, i) => !!d.roman && i >= d.roman[0] && i <= d.roman[1];
const glyph = (d, k, i) => (roman(d, i) ? k : ZHUYIN[k]);
const cell = (d, k, i, more = "") => `<span class="cell${roman(d, i) ? " is-roman" : ""}${more}">${glyph(d, k, i)}</span>`;
const at = (d) => [...d.keys].findIndex((k, i) => k !== d.show[i]);
const said = (d) => {
  const word = [...d.text.matchAll(/[A-Za-z]+|[^\sA-Za-z]/g)][d.ends.findIndex((end) => end >= at(d))], i = word.index + (roman(d, at(d)) ? at(d) - d.roman[0] : 0);
  return `<span class="said-text">${d.text.slice(0, i)}<span class="at">${d.text[i]}</span>${d.text.slice(i + 1)}</span><i class="caret"></i>`;
};
const told = (d) => zh.slip_note.replace("{want}", cell(d, d.keys[at(d)], at(d))).replace("{hit}", cell(d, d.show[at(d)], at(d), " is-slip"));
const parts = {
  "slip:slip": told(later),
  "slip:said": said(later),
};

/* The light/dark button. The styles keep one set of dark rules, under "(prefers-color-scheme: dark)". Once a visitor picks a colour, this script rewrites
   that condition in the rule, the theme-color and the tab icon, so nothing is written twice. It stands right after the style sheet: it runs before the first
   paint. The names are inside <svg>, which fonts.py leaves out, because they are spoken and never drawn. */
const MOON = '<path d="M20 14.6A8.4 8.4 0 0 1 9.4 4a8.4 8.4 0 1 0 10.6 10.6z"/>';
const SUN = '<circle cx="12" cy="12" r="4.2"/><path d="M12 2.6v2M12 19.4v2M2.6 12h2M19.4 12h2M5.4 5.4l1.4 1.4M17.2 17.2l1.4 1.4M5.4 18.6l1.4-1.4M17.2 6.8l1.4-1.4"/>';
const face = (to, lang, name, shape) => `<svg class="to-${to} lang-${lang}" role="img" aria-label="${name}"${lang === "en" ? ' lang="en"' : ""} viewBox="0 0 24 24">${shape}</svg>`;
const button = `<button type="button" class="theme">${face("dark", "zh", "切換成深色", MOON)}${face("dark", "en", "Switch to dark", MOON)}${face("light", "zh", "切換成淺色", SUN)}${face("light", "en", "Switch to light", SUN)}</button>`;
const theme = {
  "theme:script": `<script>
    (() => {
      "use strict";
      const KEY = "taipo-theme", system = matchMedia("(prefers-color-scheme: dark)"), parts = [...document.querySelectorAll("head [media]")];
      for (const sheet of document.styleSheets) try { parts.push(...sheet.cssRules); } catch { /* not ours */ }
      const text = (part) => (part.media && part.media.mediaText !== undefined ? part.media.mediaText : part.media) || "";
      const known = parts.map((part) => [part, text(part), (text(part).match(/prefers-color-scheme: (\\w+)/) || [])[1]]).filter(([, , colour]) => colour);
      let picked = null;
      const follow = () => (system.matches ? "dark" : "light");
      const read = () => { try { const kept = localStorage.getItem(KEY); picked = kept === "dark" || kept === "light" ? kept : null; } catch { /* storage is blocked: keep what was picked on this page */ } };
      const show = () => {
        const set = picked;
        for (const [part, was, colour] of known) {
          const now = !set ? was : set === colour ? was.replace(/\\(prefers-color-scheme: \\w+\\)/, "(min-width: 0)") : "not all";
          if (part.media.mediaText !== undefined) part.media.mediaText = now; else part.media = now;
        }
      };
      read(); show();
      document.addEventListener("click", (e) => {
        if (!e.target.closest(".theme")) return;
        const next = (picked || follow()) === "dark" ? "light" : "dark";
        picked = next === follow() ? null : next;
        try { if (picked) localStorage.setItem(KEY, picked); else localStorage.removeItem(KEY); } catch { /* it still works, it is only not remembered */ }
        show();
      });
      window.addEventListener("pageshow", (e) => { if (e.persisted) { read(); show(); } });
      window.addEventListener("storage", (e) => { if (e.key === KEY || e.key === null) { read(); show(); } });
    })();
  </script>`,
};
/* The row at the top. Both languages are in the page and the styles show one, so the links keep the language without a script.
   Phones show the last link and the button for the other language. "Get" stands in for "Download" where English has no room for it. */
const MENU = [["#try", "示範", "Demo", "far"], ["#privacy", "隱私", "Privacy", "far"], ["#download", "下載", "Download", "Get"], ...(more ? more.menu : [])];
function masthead(here) {
  const home = here ? "../" : "", at = (to, en) => (to.startsWith("#") ? (home ? home + (en ? "?lang=en" : "") : "") + to : (here === to ? (en ? "" : "./") : home + to) + (en ? "?lang=en" : ""));
  const menu = (en) => `<nav class="nav lang-${en ? "en" : "zh"}" aria-label="${en ? "Main" : "主要選單"}"${en ? ' lang="en"' : ""}>${MENU.map(([to, zh, english, how]) => `
        <a${how === "far" ? ' class="is-far"' : ""} href="${at(to, en)}"${here === to ? ' aria-current="page"' : ""}>${!en ? zh : how && how !== "far" ? `<span class="is-long">${english}</span><span class="is-short">${how}</span>` : english}</a>`).join("")}
      </nav>`;
  return `<a class="skip-link" href="#main"><span class="lang-zh">跳到主要內容</span><span class="lang-en" lang="en">Skip to main content</span></a>

  <header class="masthead">
    <a class="wordmark" href="${home || "#top"}"${home ? ' aria-label="Taipo 首頁"' : ""}>Taipo</a>
    <div class="tools">
      ${menu(false)}
      ${menu(true)}
      <div class="langs" role="group" aria-label="語言 Language">
        <button type="button" data-set-lang="zh" lang="zh-Hant-TW" aria-pressed="true">繁中</button>
        <button type="button" data-set-lang="en" lang="en" aria-label="EN, English" aria-pressed="false">EN</button>
      </div>
      <noscript><a class="langs-link" href="${home ? "#en" : "#english"}" lang="en">English</a></noscript>
      ${button}
    </div>
  </header>`;
}

/* The language of a smaller page: both languages are in the page. "#voice" and "#voice-en" are the same place in the two. */
const language = (zh, en) => `<noscript><style>main .lang-en { display: block !important; margin-top: 96px; }</style></noscript>

  <script>
    (() => {
      "use strict";
      const mark = document.querySelector(".wordmark");
      function applyLang(lang) {
        const next = lang === "en" ? "en" : "zh";
        document.documentElement.lang = next === "en" ? "en" : "zh-Hant-TW";
        document.documentElement.dataset.lang = next;
        document.title = next === "en" ? "${en}" : "${zh}";
        mark.setAttribute("aria-label", next === "en" ? "Taipo home" : "Taipo 首頁");
        mark.setAttribute("href", next === "en" ? "../?lang=en" : "../");
        document.querySelectorAll("[data-set-lang]").forEach((b) => b.setAttribute("aria-pressed", String(b.dataset.setLang === next)));
      }
      applyLang(new URLSearchParams(location.search).get("lang") || (location.hash === "#en" || location.hash.endsWith("-en") ? "en" : ""));
      const part = location.hash.length > 1 && document.getElementById(location.hash.slice(1));
      if (part) part.scrollIntoView();
      document.querySelectorAll("[data-set-lang]").forEach((b) => b.addEventListener("click", () => {
        const lang = b.dataset.setLang, url = new URL(location.href);
        applyLang(lang);
        if (!document.activeElement.offsetParent) document.querySelector('[data-set-lang][aria-pressed="false"]').focus({ preventScroll: true }); /* on phones only the other language has a button */
        if (lang === "en") url.searchParams.set("lang", "en"); else url.searchParams.delete("lang");
        url.hash = url.hash.startsWith("#voice") ? (lang === "en" ? "#voice-en" : "#voice") : url.hash === "#en" ? "" : url.hash;
        try { history.replaceState(null, "", url); } catch { /* 從檔案直接打開時不能改網址 */ }
      }));
    })();
  </script>`;
const write = (page, parts) => Object.entries(parts).reduce((s, [name, body]) => {
  if (!s.includes(`<!-- ${name} -->`)) throw new Error("no place for " + name);
  return s.replace(new RegExp(`(<!-- ${name} -->)[^]*?(<!-- /${name} -->)`, "g"), (_, a, b) => a + body + b);
}, page);

const escape = (s) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
const own = (name) => vm.runInNewContext(app.match(new RegExp(`const ${name} = (.*);\\n`))[1]); /* the same as in app.js */
const breaks = own("breaks"), whole = own("whole");
const text = (s) => breaks(s).split("_").map((w) => (whole(w) ? escape(w).replace(/^(.*\S)(\s*)$/, '<span class="whole">$1</span>$2') : escape(w))).join("");
const phrases = (s, prose) => (s.includes("|") ? s.split("|").map((p) => `<span class="ph">${escape(p).replace(/_/g, "<wbr>")}</span>`).join("") : prose ? text(s) : escape(s));

const before = read("index.html");
let html = write(before, { ...parts, ...theme, "page:masthead": masthead("") });
html = html.replace(/(<(\w+)[^>]*\sdata-i18n="(\w+)"[^>]*>)[^]*?(<\/\2>)/g, (all, start, tag, key, close) => {
  if (zh[key] === undefined) throw new Error("no zh text for " + key);
  if (zh[key].includes("_") && !/^(p|li|h[12])$/.test(tag)) throw new Error("only a paragraph, a list item or a heading takes marks: " + key);
  if (tag === "span" && zh[key].includes("|")) throw new Error("use a block element for " + key);
  return start + phrases(zh[key], tag === "p" || tag === "li") + close;
});
html = html.replace(/<(\w+)([^>]*?)(?:\s+aria-label="[^"]*")?(\s+data-i18n-label="(\w+)")/g, (_, tag, rest, attr, key) => `<${tag}${rest} aria-label="${escape(zh[key])}"${attr}`);

const policy = read("privacy/index.html"), CHECK = process.argv.includes("--check"), MADE = "made by scripts/site/build.mjs, which may delete it";
const pages = {
  "index.html": html,
  "privacy/index.html": write(policy, { ...theme, "page:masthead": masthead("privacy/"), "page:language": language("Taipo | 隱私權政策", "Taipo | Privacy Policy") }),
  ...(more ? Object.fromEntries(Object.entries(more.files({ write, theme, masthead, language, text, escape })).map(([name, now]) => [name, name.endsWith(".css") ? `/* ${MADE} */\n${now}` : now.replace("<head>", `<head>\n  <!-- ${MADE} -->`)])) : {}),
};
for (const [name, now] of Object.entries(pages)) {
  const file = path.join(SITE, name), was = fs.existsSync(file) ? fs.readFileSync(file, "utf8") : "";
  if (!CHECK) { fs.mkdirSync(path.dirname(file), { recursive: true }); fs.writeFileSync(file, now); console.log("wrote site/" + name); }
  else if (now === was) console.log(`site/${name} is up to date`);
  else { console.error(`site/${name} is out of date: run node scripts/site/build.mjs`); process.exitCode = 1; }
}
/* What was written while the page was switched on goes away, but only when every file in site/bench/ has the mark of this program. */
const OLD = path.join(SITE, "bench"), found = more ? undefined : fs.lstatSync(OLD, { throwIfNoEntry: false });
const refuse = (what) => { console.error(what); process.exitCode = 1; };
if (found && CHECK) refuse("site/bench does not belong there: run node scripts/site/build.mjs");
else if (found && !found.isDirectory()) refuse("site/bench is not a folder: it is left alone");
else if (found) {
  const names = fs.readdirSync(OLD), own = (name) => ["index.html", "bench.css"].includes(name) && fs.lstatSync(path.join(OLD, name)).isFile() && fs.readFileSync(path.join(OLD, name), "utf8").includes(MADE);
  if (!names.every(own)) refuse("site/bench has files that build.mjs did not make, so nothing there is deleted: " + names.filter((name) => !own(name)).join(", "));
  else { for (const name of names) fs.rmSync(path.join(OLD, name)); fs.rmdirSync(OLD); }
}
if (CHECK && compare && !compare()) process.exitCode = 1;
