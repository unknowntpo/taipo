// 把 site/ 收成一個離線可開的 HTML：字型、樣式、程式、圖示和隱私權頁都放進同一個檔案，並拿掉流量統計。
// 用法：node scripts/site/preview.mjs <輸出檔> [一打開先看哪一頁，例如 policy]
import { readFileSync, writeFileSync } from "node:fs";
import { more } from "./more.mjs";
const at = (p) => new URL("../../site/" + p, import.meta.url);
const text = (p) => readFileSync(at(p), "utf8");
const data = (p, type) => `data:${type};base64,${readFileSync(at(p)).toString("base64")}`;
const swap = (s, from, to) => {
  if (!(from instanceof RegExp ? from.test(s) : s.includes(from))) throw new Error("not found: " + from);
  return s.replace(from, () => to);
};
const inline = (code) => `<script>${code.replaceAll("</script", "<\\/script")}</script>`;

const extra = more ? more.single(text) : null; /* 還沒公開的那一頁，見 more.mjs */
const css = (text("styles.css") + (extra ? extra.css : "")).replace(/url\("(assets\/[^"]+)"\)/g, (_, p) => `url("${data(p, p.endsWith(".svg") ? "image/svg+xml" : "font/woff2")}")`);
const beacon = /\s*<script type='module' src='https:\/\/static\.cloudflareinsights\.com[^>]*><\/script>/;

/* 兩頁收在同一個檔案。連結先改成頁內錨點，沒有 JavaScript 也跳得到；有 JavaScript 時一次只看一頁，深淺色和語言共用。網址後面加 #policy 會直接打開隱私權頁。 */
const inside = (part) => (extra ? extra.links(part) : part).replace(/href="\/privacy\/?(?:#([\w-]+))?"/g, (_, id) => `href="#${id || "policy"}" data-policy`);
const article = text("privacy/index.html").match(/<article>[\s\S]*<\/article>/)[0].replace(/href="\.\.\/[^"]*"/g, 'href="#top"');
const policy = `${extra ? extra.html : ""}<div id="policy" class="paper ground-pale" tabindex="-1"><div class="wrap">${article}</div></div>
<style>[hidden], .js #policy:not(.is-open) { display: none !important; } #policy { background: var(--bg); min-height: 100vh; outline: 0; }</style>
<noscript><style>#policy .lang-en { display: block !important; margin-top: 96px; }</style></noscript>`;
const pages = `(() => {
  const home = [...document.querySelectorAll("main, footer")], pages = [...document.querySelectorAll("#policy, #fonts${extra ? ", #" + extra.id : ""}")];
  const show = (page) => {
    home.forEach((e) => { e.hidden = !!page; });
    pages.forEach((e) => e.classList.toggle("is-open", e === page));
    document.querySelectorAll("[data-page]").forEach((a) => { if (page && a.dataset.page === page.id) a.setAttribute("aria-current", "page"); else a.removeAttribute("aria-current"); });
    scrollTo({ top: 0, behavior: "instant" }); if (page) page.focus({ preventScroll: true });
  };
  const open = () => pages.find((p) => p.classList.contains("is-open")) || null;
  const owner = (id) => { const e = id && document.getElementById(id); return (e && pages.find((p) => p.contains(e))) || null; };
  /* 每按一次連結就記一筆，「上一頁」回得去。"top" 和整頁都從選單開始看，不從內文開始。 */
  const go = (id) => {
    const page = owner(id), part = document.getElementById(document.documentElement.dataset.lang === "en" && document.getElementById(id + "-en") ? id + "-en" : id);
    show(page);
    if (part && part !== page && id !== "top") part.scrollIntoView();
  };
  document.addEventListener("click", (e) => {
    const a = e.target.closest('a[href^="#"]'); if (!a) return;
    const id = a.getAttribute("href").slice(1);
    if (a.closest(".skip-link")) { if (open()) { e.preventDefault(); open().focus(); } return; }
    if (!open() && !owner(id) && id !== "top") return;
    e.preventDefault();
    try { history.pushState(null, "", "#" + id); } catch {}
    go(id);
  });
  addEventListener("popstate", () => { const id = location.hash.slice(1); if (owner(id) !== open()) go(id); });
  const first = location.hash.slice(1) || "${process.argv[3] || ""}";
  if (owner(first)) { go(first); if (first === open().id) addEventListener("load", () => setTimeout(() => scrollTo({ top: 0, behavior: "instant" }))); }
})();`;

/* iPhone 的 Safari 不播 data: 的影片，換成 blob: 就可以 */
const film = `(() => { document.querySelectorAll(".film-video").forEach((v) => { const [, body] = v.src.split(","); v.src = URL.createObjectURL(new Blob([Uint8Array.from(atob(body), (c) => c.charCodeAt(0))], { type: "video/mp4" })); }); })();`;

let html = inside(text("index.html"));
if (extra) html = swap(html, /<body[^>]*>/, html.match(/<body[^>]*>/)[0] + extra.top);
html = swap(html, beacon, "");
html = swap(html, /\s*<link rel="preload"[^>]*>/, "");
for (const icon of ["taipo-mark.svg", "taipo-mark-dark.svg"]) html = swap(html, `href="assets/${icon}"`, `href="${data("assets/" + icon, "image/svg+xml")}"`);
html = swap(html, '<link rel="stylesheet" href="styles.css">', `<style>${css}</style>`);
html = swap(html, /\s*<script src="app\.js" defer><\/script>/, "");
html = html.replace(/<source src="[^"]*\.webm"[^>]*>/g, "").replace(/(<video[^>]*)><source src="([^"]+\.mp4)"[^>]*>/g, '$1 src="$2">'); /* 這個檔案只放 MP4 */
html = html.replace(/<source media="[^"]*" srcset="[^"]*">/g, "");
html = swap(html, 'src="assets/film/typing.png"', `src="${data("assets/film/typing.png", "image/png")}"`);
html = swap(html, 'src="assets/film/slip.png"', `src="${data("assets/film/slip.png", "image/png")}"`);
for (const name of ["ios-typing-poster", "ios-slip-poster"]) html = swap(html, `src="assets/film/${name}.png"`, `src="${data(`assets/film/${name}.png`, "image/png")}"`);
for (const name of ["typing", "slip", "ios-typing", "ios-slip"]) html = swap(html, `src="assets/film/${name}.mp4"`, `src="${data(`assets/film/${name}.mp4`, "video/mp4")}"`);
html = swap(html, "</body>", policy + inline(film) + inline(text("app.js")) + inline(pages) + "\n</body>");
html = html.replaceAll('href="assets/fonts/LICENSES.txt"', `href="${data("assets/fonts/LICENSES.txt", "text/plain;charset=utf-8")}" download="LICENSES.txt"`);
html = html.replaceAll('href="/ios/"', 'href="https://taipo.dev/ios/"'); /* iPhone 頁不收進來 */
const left = [...html.matchAll(/(?:src|href)=["'](?!https?:|#|data:|mailto:|\/\/)([^"']*)["']/g)].map((m) => m[1]);
if (left.length) throw new Error("still external: " + left.join(", "));
writeFileSync(process.argv[2], html);
console.log(process.argv[2], (Buffer.byteLength(html) / 1024).toFixed(0) + " KB");
