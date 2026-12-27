/* iPhone page: the title and the headings are typed once, the string is drawn from one to the next, and the language switch.
   Without JavaScript every heading is complete, has a plain underline, and the language switch still works. */
(() => {
  "use strict";
  const $ = (id) => document.getElementById(id), root = document.documentElement;
  const calm = matchMedia("(prefers-reduced-motion: reduce)");
  const main = $("main"), svg = document.querySelector(".cord"), path = svg.querySelector("path"), title = document.querySelector("h1");

  /* The title is first, then the headings from top to bottom. Only the first one that is not done can be typed, so there is never more than one cursor. */
  const said = [...document.querySelectorAll(".said")], items = [title, ...said].map((el) => ({ el, done: true, run: null }));
  const caret = document.createElement("span");
  caret.className = "typed-caret";
  caret.setAttribute("aria-hidden", "true");
  let blinkUntil = 0, jumpUntil = 0, ready = false, failed = false, frame = 0, last = 0;

  /* ---- the string: under each sentence, around the edge of the page, on to the next one, and its end stands up as the cursor. ---- */
  /* marks: for each row, the length at which the string arrives and the length at which it leaves. */
  const cord = { rows: [], marks: [], total: 0, drawn: 0 };

  function measure() {
    const from = main.getBoundingClientRect();
    const rows = said.map((el) => {
      const box = el.getBoundingClientRect(), em = parseFloat(getComputedStyle(el).fontSize), at = el.querySelector(".at"), key = at && at.getBoundingClientRect();
      /* The bend hangs under its character only when that character is on the last line. */
      return { y: box.bottom - from.top + em * 0.32, left: box.left - from.left, right: box.right - from.left, em, at: key && box.bottom - key.bottom < em * 0.7 ? (key.left + key.right) / 2 - from.left : 0 };
    });
    return { wide: from.width, pad: parseFloat(getComputedStyle(main).paddingLeft), rows };
  }
  function outline({ wide, pad, rows }) {
    /* The string runs down between the edge of the page and the text. */
    const broad = pad > 60, edge = broad ? 40 : 14, turn = broad ? 28 : 16, stops = [];
    let toRight = true, d = `M${-(root.clientWidth - wide) / 2 - 10} ${rows[0].y}`;
    rows.forEach(({ y, left, right, em, at }, i) => {
      const way = toRight ? 1 : -1, enter = d;
      if (at) {
        const half = em * 0.75, deep = y + em * 0.5;
        d += `H${at - way * half}C${at - way * half * 0.45} ${y} ${at - way * half * 0.5} ${deep} ${at} ${deep}S${at + way * half * 0.45} ${y} ${at + way * half} ${y}`;
      }
      if (i === rows.length - 1) {
        const x = right + em * 0.45, side = wide - edge;
        d += `H${toRight ? x - 9 : left}`;
        stops.push(enter, d);
        /* From the right, the string goes under the sentence to its beginning, then back along the same line to stand up at its end.
           When there is no room between the sentence and the turn, it stands up along the turn. */
        if (toRight) d += `Q${x} ${y} ${x} ${y - 9}`;
        else if (x > side - turn / 2) d += `H${side - turn}Q${side} ${y} ${side} ${y - turn}`;
        else d += `H${x}`;
        d += `V${y - em * 1.45}`;
        return;
      }
      const side = toRight ? wide - edge : edge, next = rows[i + 1].y;
      d += `H${side - way * turn}`;
      /* The first line is drawn in full while the title's cursor blinks. */
      stops.push(i ? enter : d, d);
      d += `Q${side} ${y} ${side} ${y + turn}V${next - turn}Q${side} ${next} ${side - way * turn} ${next}`;
      toRight = !toRight;
    });
    return { d, stops };
  }
  function stroke() {
    path.style.strokeDashoffset = cord.total - cord.drawn;
    path.style.visibility = cord.drawn ? "visible" : "hidden"; /* a round end shows as a dot even at length 0 */
  }
  const lengthOf = (d) => { path.setAttribute("d", d); return path.getTotalLength(); };
  function draw() {
    if (failed) return;
    const shape = measure(), { d, stops } = outline(shape);
    if (path.getAttribute("d") !== d) {
      /* Keep the end of the string at the same place between the same two marks. */
      const old = [0, ...cord.marks, cord.total], k = Math.max(0, old.findLastIndex((m) => m <= cord.drawn)), part = k + 1 < old.length && old[k + 1] > old[k] ? (cord.drawn - old[k]) / (old[k + 1] - old[k]) : 0;
      cord.rows = shape.rows;
      cord.marks = stops.map(lengthOf);
      cord.total = lengthOf(d);
      const now = [0, ...cord.marks, cord.total];
      if (old.length === now.length) cord.drawn = now[k] + part * ((now[k + 1] ?? now[k]) - now[k]);
      path.style.strokeDasharray = cord.total;
      stroke();
    }
    wake();
  }

  /* ---- typing. The real heading keeps its place and its text; a copy that is not read aloud is typed over it. ---- */
  /* Milliseconds before each character. The title takes about two seconds, a heading at most 0.8. */
  const BEATS = [138, 122, 151, 129, 144, 118, 156, 133];
  function timing(text, big, english) {
    const all = [...text], many = all.length;
    const each = big ? (english ? 0.24 : 1) : Math.min(0.44, 5.4 / many);
    let at = big ? 280 : 0;
    return all.map((c, i) => {
      if (i) at += BEATS[i % 8] * each + (/[，,.?]/.test(all[i - 1]) ? (big ? (english ? 70 : 340) : 30) : 0);
      return at;
    });
  }
  function begin(item, now) {
    const full = item.el.querySelector(".full"), english = $("lang-en").checked;
    const source = full.querySelector(english ? ".lang-en" : ".lang-zh") || full, layer = document.createElement("span");
    layer.className = "typed";
    layer.setAttribute("aria-hidden", "true");
    layer.append(...[...source.childNodes].map((n) => n.cloneNode(true)));
    /* Each piece of text is split in two: what has been typed, and the rest, which keeps its place. */
    const walk = document.createTreeWalker(layer, NodeFilter.SHOW_TEXT), nodes = [];
    for (let n = walk.nextNode(); n; n = walk.nextNode()) if (n.data.trim()) nodes.push(n);
    const pieces = nodes.map((n) => {
      const on = document.createTextNode(""), off = document.createElement("span"), all = n.data;
      off.className = "rest";
      off.textContent = all;
      n.replaceWith(on, off);
      return { on, off, all };
    });
    const text = pieces.map((p) => p.all).join("");
    caret.classList.remove("is-done");
    item.el.append(layer, caret);
    item.run = { layer, pieces, text, due: timing(text, item.el === title, english), start: now, count: 0 };
    paint(item);
  }
  function paint({ el, run }) {
    let left = run.count, spot = null;
    run.pieces.forEach((p) => {
      const n = Math.min(left, p.all.length);
      left -= n;
      if (p.on.length !== n) { p.on.data = p.all.slice(0, n); p.off.textContent = p.all.slice(n); }
      if (n) spot = [p.on, n - 1];
    });
    const range = document.createRange(), [node, i] = spot || [run.pieces[0].off.firstChild, 0];
    range.setStart(node, i);
    range.setEnd(node, i + 1);
    const box = range.getBoundingClientRect(), home = el.getBoundingClientRect(), em = parseFloat(getComputedStyle(el).fontSize);
    caret.style.transform = `translate(${((spot ? box.right : box.left - 5) - home.left + 2).toFixed(1)}px, ${((box.top + box.bottom) / 2 - home.top - em * 0.56).toFixed(1)}px)`;
  }
  /* How much of the heading is typed, from 0 to 1. Every character has its own time, so a late one does not delay the others. */
  function advance(item, now) {
    const { run } = item, before = run.count, past = now - run.start;
    while (run.count < run.text.length && run.due[run.count] <= past) run.count += 1;
    if (run.count !== before) paint(item);
    return run.count === run.text.length ? 1 : Math.min(0.99, past / run.due.at(-1));
  }
  function finish(item) {
    if (item.done) return;
    item.done = true;
    item.el.classList.remove("wait");
    if (item.run) { item.run.layer.remove(); caret.remove(); item.run = null; }
  }
  function finishAll() {
    items.forEach(finish);
    caret.remove();
    blinkUntil = 0;
    wake();
  }
  /* If the string or the typing fails, the page becomes the one without JavaScript: every heading complete and underlined. */
  function guarded(work) {
    try { return work(); } catch (error) {
      failed = true;
      root.classList.remove("js");
      finishAll();
      throw error;
    }
  }

  /* ---- one step: the string goes as far as the reader has scrolled, but waits at a heading until it is typed. ---- */
  function step(now) {
    const top = main.getBoundingClientRect().top, line = innerHeight * 0.95, atEnd = scrollY + innerHeight >= root.scrollHeight - 160;
    const reached = cord.rows.map(({ y }) => atEnd || calm.matches || y + top <= line), far = reached.lastIndexOf(true);
    const jumping = now < jumpUntil;
    if (scrollY > 80) { finish(items[0]); blinkUntil = 0; }
    items.forEach((item, i) => { if (i && !item.done && (item.el.getBoundingClientRect().bottom < 0 || (jumping && reached[i - 1]))) finish(item); });
    if (blinkUntil && now >= blinkUntil) blinkUntil = 0;
    if (!blinkUntil && !items.some((item) => item.run)) caret.remove();

    let limit = cord.total, typed = false;
    const i = items.findIndex((item) => !item.done), item = items[i];
    if (i === 0) {
      limit = 0;
      if (!item.run && ready) begin(item, now);
      if (item.run && advance(item, now) === 1) {
        finish(item);
        item.el.append(caret);
        caret.classList.add("is-done");
        blinkUntil = now + 760;
      }
    } else if (item) {
      const [arrive, leave] = cord.marks.slice(2 * i - 2, 2 * i);
      limit = arrive;
      if (!item.run && !blinkUntil && reached[i - 1] && cord.drawn >= arrive - 2) begin(item, now);
      if (item.run) {
        const share = advance(item, now);
        typed = true;
        limit = arrive + (leave - arrive) * share;
        if (share === 1) finish(item);
      }
    }
    let want = 0;
    if (far === cord.rows.length - 1) want = cord.total;
    else if (far >= 0) want = Math.min(cord.marks[2 * far + 1] + Math.max(0, line - top - cord.rows[far].y), cord.marks[2 * far + 2]);
    /* The string never goes back. */
    const goal = Math.max(cord.drawn, Math.min(want, limit)), gone = Math.min(50, now - last), rest = goal - cord.drawn;
    if (typed || jumping || calm.matches) cord.drawn = goal;
    else cord.drawn += Math.min(rest, rest * (1 - Math.exp(-gone / (blinkUntil ? 170 : 70))) + gone * 0.5);
    stroke();
    const next = items.findIndex((it) => !it.done);
    return cord.drawn < goal || jumping || blinkUntil > 0 || typed || next === 0 || (next > 0 && reached[next - 1]);
  }
  function wake() {
    if (frame || failed || !cord.rows.length) return;
    last = performance.now();
    frame = requestAnimationFrame(function tick() {
      const now = performance.now();
      frame = 0;
      const more = guarded(() => step(now));
      last = now;
      if (more && !frame) frame = requestAnimationFrame(tick);
    });
  }

  /* ---- jumping: a heading that the reader flies past, or lands on, is shown complete. ---- */
  const seen = [[performance.now(), scrollY]];
  function scrolled() {
    const now = performance.now(), before = seen.at(-1)[1];
    seen.push([now, scrollY]);
    while (seen.length > 2 && now - seen[0][0] > 100) seen.shift();
    const fast = Math.abs(scrollY - before) > 150 || (now - seen[0][0] <= 100 && Math.abs(scrollY - seen[0][1]) > 300);
    if (fast || now < jumpUntil) jumpUntil = now + 150;
    wake();
  }
  function jumpTo(id) {
    const beat = id && $(id), i = beat ? said.findIndex((el) => beat.contains(el)) : -1;
    if (i >= 0) items.slice(0, i + 2).forEach(finish);
    jumpUntil = performance.now() + 300;
    wake();
  }
  addEventListener("scroll", scrolled, { passive: true });
  /* A window that only gets taller moves nothing, but more headings may be in it now. */
  addEventListener("resize", wake);
  addEventListener("keydown", (e) => { if (e.key === "End" || (e.metaKey && e.key === "ArrowDown")) jumpTo(""); });
  addEventListener("click", (e) => { const a = e.target.closest?.('a[href^="#"]'); if (a) jumpTo(a.hash.slice(1)); });
  addEventListener("hashchange", () => jumpTo(location.hash.slice(1)));

  /* ---- language ---- */
  const NAMES = {
    zh: { title: document.title, home: "Taipo 首頁", nav: "主要選單", langs: "語言" },
    en: { title: "Taipo for iPhone | Two languages, one keyboard", home: "Taipo home", nav: "Main", langs: "Language" }
  };
  /* The language is the button that is chosen. The style sheet follows the lang set here. */
  function applyLanguage() {
    const lang = $("lang-en").checked ? "en" : "zh", query = lang === "en" ? "?lang=en" : "", url = new URL(location.href);
    root.lang = lang === "en" ? "en" : "zh-Hant-TW";
    if ((url.searchParams.get("lang") === "en") !== (lang === "en")) {
      if (lang === "en") url.searchParams.set("lang", "en"); else url.searchParams.delete("lang");
      try { history.replaceState(null, "", url); } catch { /* a page opened from a file may not change its address */ }
    }
    document.title = NAMES[lang].title;
    ["home", "nav", "langs"].forEach((id) => $(id).setAttribute("aria-label", NAMES[lang][id]));
    document.querySelectorAll("img[data-alt-en]").forEach((img) => { img.dataset.altZh ||= img.alt; img.alt = lang === "en" ? img.dataset.altEn : img.dataset.altZh; });
    document.querySelectorAll("#home, [data-home]").forEach((a) => a.setAttribute("href", "../" + query));
    document.querySelectorAll("[data-policy]").forEach((a) => {
      const part = a.dataset.policy ? "#" + a.dataset.policy + (lang === "en" ? "-en" : "") : "";
      a.setAttribute("href", (query ? "/privacy/" + query : "/privacy") + part);
    });
    draw();
  }

  document.querySelectorAll('[name="lang"]').forEach((r) => r.addEventListener("change", () => { finishAll(); guarded(applyLanguage); }));
  const resized = new ResizeObserver(() => requestAnimationFrame(() => guarded(draw)));
  [root, main, ...said].forEach((el) => resized.observe(el));
  document.addEventListener("visibilitychange", () => { if (document.hidden) finishAll(); });
  addEventListener("pageshow", (e) => { if (e.persisted) finishAll(); });
  calm.addEventListener("change", finishAll);
  /* Do not wait for a slow font for more than a second. */
  Promise.race([document.fonts.ready, new Promise((go) => setTimeout(go, 1000))]).then(() => { ready = true; guarded(draw); });
  applyLanguage();

  /* Everything works. Only now may a heading wait for its turn, so an error above never leaves one blank.
     Type only while the page is still loading (see ios.mjs). After that the headings are already on the screen: leave them. */
  if (root.dataset.load === "type" && !document.hidden && !calm.matches) items.forEach((item) => { item.done = false; item.el.classList.add("wait"); });
  root.classList.add("js");
  root.removeAttribute("data-load");
})();
