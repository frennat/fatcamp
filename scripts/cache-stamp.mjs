/* Stamps sw.js with a hash of what it actually caches.
 *
 * The service worker only refreshes an installed copy when CACHE changes, so a
 * forgotten bump means the phone keeps serving the old app and the change looks
 * like it never shipped. That was a hand-edit before, which is exactly the kind
 * of step that gets skipped at 1am on the fifth tweak of the evening.
 *
 * Content-derived rather than incrementing: rebuilding without changing
 * anything leaves the stamp alone, so identical builds don't churn the cache. */
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync, readdirSync, existsSync } from "node:fs";

/* Everything the service worker serves has to feed the stamp, not just the
   shell. Icons were left out at first, so replacing the logo changed no hash,
   the cache name stayed put, and installed copies kept serving the old mark
   forever with nothing to indicate why. */
const files = ["index.html", "manifest.json",
               "icons/icon-192.png", "icons/icon-512.png",
               "icons/icon-180.png", "icons/maskable-512.png"];
/* The movement replays are cached on first view, not precached, but a
   re-rendered GIF keeps its name, so it has to move the stamp too or an
   installed copy keeps showing the old picture. */
if (existsSync("media/moves"))
  for (const f of readdirSync("media/moves").sort()) if (f.endsWith(".gif")) files.push("media/moves/" + f);
const h = createHash("sha256");
for (const f of files) h.update(readFileSync(f));
const stamp = h.digest("hex").slice(0, 10);

const sw = readFileSync("sw.js", "utf8");
const next = sw.replace(/const CACHE = "[^"]*";/, `const CACHE = "fatcamp-${stamp}";`);

if (next === sw) {
  const has = /const CACHE = "fatcamp-([^"]*)";/.exec(sw);
  if (!has) {
    console.error("cache-stamp: no CACHE constant found in sw.js");
    process.exit(1);
  }
  console.log(`  cache unchanged (${has[1]})`);
} else {
  writeFileSync("sw.js", next);
  console.log(`  cache stamped fatcamp-${stamp}`);
}
