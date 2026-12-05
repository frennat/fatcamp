/* Checks the movement replays the app points at are really there, everywhere
 * the app is served from.
 *
 * index.html maps catalogue ids to media/moves/<key>.gif (MOVE_GIF). A key with
 * no file shows the placeholder instead of the movement, quietly, so nothing
 * else would catch it. The iOS shell serves ios/App/App/public, which Xcode
 * Cloud builds from as committed, so its copy of media/ must match byte for
 * byte or the phone ships older (or missing) replays than the web. */
import { readFileSync, readdirSync, existsSync } from "node:fs";

const SRC = "media/moves", IOS = "ios/App/App/public/media/moves";
const html = readFileSync("index.html", "utf8");
const m = /const MOVE_GIF = \{([\s\S]*?)\n\};/.exec(html);
if (!m) { console.error("verify-media: MOVE_GIF not found in index.html"); process.exit(1); }
const keys = new Set([...m[1].matchAll(/:"([^"]+)"/g)].map((x) => x[1]));
const bad = [];
for (const k of keys) if (!existsSync(`${SRC}/${k}.gif`)) bad.push(`missing ${SRC}/${k}.gif`);
const src = existsSync(SRC) ? readdirSync(SRC).filter((f) => f.endsWith(".gif")).sort() : [];
const ios = existsSync(IOS) ? readdirSync(IOS).filter((f) => f.endsWith(".gif")).sort() : [];
for (const f of src) {
  if (!ios.includes(f)) bad.push(`not in iOS public: ${f}`);
  else if (!readFileSync(`${SRC}/${f}`).equals(readFileSync(`${IOS}/${f}`))) bad.push(`stale in iOS public: ${f}`);
}
for (const f of ios) if (!src.includes(f)) bad.push(`extra in iOS public: ${f}`);
if (bad.length) {
  console.error(bad.slice(0, 20).join("\n") + (bad.length > 20 ? `\n…and ${bad.length - 20} more` : ""));
  console.error("STALE media: run npm run build (or npm run sync)");
  process.exit(1);
}
console.log(`media in sync: ${keys.size} replays referenced, ${src.length} GIFs`);
