// 產生社群分享圖 site/assets/og.png（1200×630）：把首頁第一屏收成只剩標題、一行說明和一句示範。
// 用法：在 site/ 開本機伺服器後
//   PLAYWRIGHT=<playwright-core 的 index.mjs 路徑> CHROME=<無頭瀏覽器路徑> node scripts/site/og.mjs http://127.0.0.1:8799/
// 注意：這支程式拍的是舊首屏的打字示範，現在的首頁已經換成影片，所以還不能跑。正式影片進來後再改；目前的 og.png 是用提交 dd4b6e1a 的首頁拍的。
import { fileURLToPath } from "node:url";
const { chromium } = await import(process.env.PLAYWRIGHT || "playwright-core");
const out = fileURLToPath(new URL("../../site/assets/og.png", import.meta.url));
const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {});
const page = await browser.newPage({ viewport: { width: 1200, height: 630 }, reducedMotion: "reduce" });
await page.route(/cloudflareinsights/, (r) => r.fulfill({ contentType: "text/javascript", body: "" }));
await page.goto(process.argv[2]);
await page.addStyleTag({ content: `
  .tools, .hero-say, .bench-pick, .bench-foot, .try-notes { display: none !important; }
  .hero .wrap { display: block !important; max-width: none; padding: 14px 64px 0 !important; }
  .hero-title { font-size: 92px !important; line-height: 1.16; padding: 0; }
  .hero-title .ph { display: inline-block !important; }
  .hero-for { margin-top: 10px; font-size: 27px !important; }
  .hero-try { margin-top: 24px !important; }
  .bench { margin-inline: -64px; padding: 30px 64px !important; min-height: 400px; }
  .strung { --cord: 8px; }
  .hero .slip { font-size: 32px; }
  .hero .said { font-size: 116px !important; }
` });
await page.evaluate(() => document.fonts.ready);
await page.waitForTimeout(300); // app.js 量完字寬、畫好藍線
await page.screenshot({ path: out });
await browser.close();
