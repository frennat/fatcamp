// Loads the workout generator out of index.html for tests, with no browser and
// no build step. It is the same module scripts/build-forge.mjs ships to the
// forge edge function, plus a few internals exported so tests can inspect them.
import { readFileSync, writeFileSync, mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { forgeSource } from "../scripts/build-forge.mjs";

export async function loadGenerator() {
  const html = readFileSync(new URL("../index.html", import.meta.url), "utf8");
  const { out } = forgeSource(html);
  const src = out + "\nexport { M, MUSCLE_IDS, X, XMAP, FOCUS, PRESETS, EQUIP };\n";
  const file = join(mkdtempSync(join(tmpdir(), "fatcamp-gen-")), "gen.mjs");
  writeFileSync(file, src);
  return import(pathToFileURL(file).href);
}
