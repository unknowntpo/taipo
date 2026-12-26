/* A page that is not out yet. The file bench-scores.json switches it on. Without that file (more = null) the site has no such page and no link to it,
   and build.mjs and check.mjs need nothing outside scripts/ and site/. The page itself stays in docs/, which is not public, until it is out.
   compare: while it is off, a look at whether work on it has changed site/. null where there is no docs/. */
import fs from "node:fs";
const HERE = new URL("./", import.meta.url), PAGE = new URL("../../docs/site-bench/", HERE), SAME = new URL("site-same.mjs", PAGE);
export const more = fs.existsSync(new URL("bench-scores.json", HERE)) ? (await import(new URL("index.mjs", PAGE).href)).default(HERE) : null;
export const compare = !more && fs.existsSync(SAME) ? (await import(SAME.href)).compare : null;
