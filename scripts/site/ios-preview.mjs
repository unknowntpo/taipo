// 把 iPhone 頁收成一個離線可開的 HTML，並拿掉流量統計。首頁和隱私權連到線上的 taipo.dev。
// 用法：node <這支程式> <輸出檔>
import { existsSync, readFileSync, writeFileSync } from "node:fs";
// iPhone 頁在這支程式的 ../../site/ios/。共用的圖在 repo 的 site/assets/：往上找到有 Package.swift 的那一層。
let root = new URL("./", import.meta.url);
while (!existsSync(new URL("Package.swift", root))) { const up = new URL("../", root); if (up.href === root.href) throw new Error("找不到 Package.swift"); root = up; }
const at = (p) => (p.startsWith("ios/") ? new URL("../../site/" + p, import.meta.url) : new URL("site/" + p, root));
const text = (p) => readFileSync(at(p), "utf8");
const TYPE = { svg: "image/svg+xml", woff2: "font/woff2", png: "image/png", txt: "text/plain;charset=utf-8" };
const data = (p) => `data:${TYPE[p.split(".").pop()]};base64,${readFileSync(at(p)).toString("base64")}`;
const swap = (s, from, to) => {
  if (!(from instanceof RegExp ? from.test(s) : s.includes(from))) throw new Error("not found: " + from);
  return s.replaceAll(from, () => to);
};
const inlineUrls = (css, folder) => css.replace(/url\("(?!data:)([^"]+)"\)/g, (_, p) => `url("${data((folder + p).replace("ios/../", ""))}")`);

let html = text("ios/index.html");
html = html.replace(/\s*<!-- Cloudflare Web Analytics -->.*?<!-- End Cloudflare Web Analytics -->/gs, "");
html = html.replace(/\s*<link rel="preload"[^>]*>/g, "");
html = swap(html, '<link rel="stylesheet" href="ios.css">', `<style>${inlineUrls(text("ios/ios.css"), "ios/")}</style>`);
const js = swap(swap(text("ios/ios.js"), '"../" + query', '"https://taipo.dev/" + query'), '(query ? "/privacy/" + query : "/privacy")', '"https://taipo.dev" + (query ? "/privacy/" + query : "/privacy")');
html = swap(html, /\s*<script src="ios\.js" defer><\/script>/g, `\n<script>${js}</script>`);
html = html.replace(/(src|href)="(?:\.\.\/)?((?:assets\/)?[\w./-]+\.(?:png|svg|txt))"/g, (_, a, p) => `${a}="${data(p.startsWith("assets/") ? p : "ios/" + p)}"${p.endsWith(".txt") ? ' download="LICENSES.txt"' : ""}`);
html = html.replaceAll('href="../"', 'href="https://taipo.dev/"').replace(/href="\/privacy/g, 'href="https://taipo.dev/privacy');
const left = [...html.matchAll(/\s(?:src|href)=["'](?!https?:|#|data:)([^"']*)["']/g)].map((m) => m[1]);
if (left.length) throw new Error("still external: " + left.join(", "));
writeFileSync(process.argv[2], html);
console.log(process.argv[2], (Buffer.byteLength(html) / 1024).toFixed(0) + " KB");
