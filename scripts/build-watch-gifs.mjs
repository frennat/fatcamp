/* Writes ios/App/FatcampWatch/MoveGifs.json: catalogue id -> replay key, taken
 * from MOVE_GIF in index.html, so the watch can find the same GIF the phone
 * plays. The GIFs themselves are not copied: the watch target bundles
 * ios/App/App/public/media/moves as a folder reference.
 *
 *   node scripts/build-watch-gifs.mjs          write it
 *   node scripts/build-watch-gifs.mjs --check  fail if it is stale */
import { readFileSync, writeFileSync, existsSync } from "node:fs";

const OUT = "ios/App/FatcampWatch/MoveGifs.json";
const html = readFileSync("index.html", "utf8");
const m = /const MOVE_GIF = \{([\s\S]*?)\n\};/.exec(html);
if (!m) { console.error("build-watch-gifs: MOVE_GIF not found in index.html"); process.exit(1); }
const map = Object.fromEntries([...m[1].matchAll(/([A-Za-z0-9_]+):"([^"]+)"/g)].map((x) => [x[1], x[2]]));
const sorted = Object.fromEntries(Object.keys(map).sort().map((k) => [k, map[k]]));
const json = JSON.stringify(sorted, null, 1) + "\n";

if (process.argv.includes("--check")) {
  if (!existsSync(OUT) || readFileSync(OUT, "utf8") !== json) {
    console.error(`STALE ${OUT}: run npm run build (or node scripts/build-watch-gifs.mjs)`);
    process.exit(1);
  }
  console.log(`watch replay map in sync: ${Object.keys(sorted).length} ids`);
} else {
  writeFileSync(OUT, json);
  console.log(`wrote ${OUT}: ${Object.keys(sorted).length} ids`);
}
