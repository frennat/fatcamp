// Workout generator tests. Run with `npm test` (Node 18+, nothing to install).
//
// A handful of fixed asks go through the real generator (the same code the
// phone runs and the forge edge function ships), each over many seeds, and
// the sessions are checked for muscle coverage and for focus days staying on
// their focus. Known gaps are written as `todo` tests: they run and report,
// but don't fail the suite until someone decides how the generator should
// behave there.
import { test, before } from "node:test";
import assert from "node:assert/strict";
import { loadGenerator } from "./load-generator.mjs";

const SEEDS = Array.from({ length: 60 }, (_, i) => i + 1);
let g;
before(async () => { g = await loadGenerator(); });

const roll = (text, seed, profile) => g.forge({ text, seed, profile });
const lifts = (r) => r.packed.moves.map((m) => g.XMAP[m.id]);
const hits = (x, muscles) => x.pri.some((m) => muscles.includes(m));
const targetsOf = (focus) => new Set(focus.flatMap((k) => g.FOCUS[k].m));

/* ---------------------------------------------------------------- the asks */
/* text -> what the parser should hear, and the muscles the day has to train
   (each inner list: at least one movement with one of these as a primary) */
const ASKS = [
  { text: "full body workout",  focus: ["full"],         count: 5,
    must: [["quads", "glutes", "hams"], ["chest", "delt_f"], ["lats", "upperback"]] },
  { text: "leg day",            focus: ["legs"],         count: 5,
    must: [["quads"], ["hams", "glutes"]] },
  { text: "8 exercise leg day", focus: ["legs"],         count: 8,
    must: [["quads"], ["glutes"]] },
  { text: "arm day",            focus: ["arms"],         count: 5,
    must: [["biceps"], ["triceps"]] },
  { text: "push day",           focus: ["push"],         count: 5,
    must: [["chest"], ["delt_f", "delt_s"], ["triceps"]] },
  { text: "pull day",           focus: ["pull"],         count: 5,
    must: [["lats", "upperback"], ["biceps"]] },
  { text: "chest day",          focus: ["chest"],        count: 5,
    must: [["chest", "chest_up"]] },
  { text: "back day",           focus: ["back"],         count: 5,
    must: [["lats"], ["upperback", "traps", "delt_r"]] },
  { text: "shoulder day",       focus: ["shoulders"],    count: 5,
    must: [["delt_s"], ["delt_f", "delt_r"]] },
  { text: "core workout",       focus: ["core"],         count: 5,
    must: [["abs"], ["obliques"]] },
  { text: "back and biceps",    focus: ["back", "arms"], count: 5,
    must: [["lats", "upperback"], ["biceps"]] },
];

/* ------------------------------------------------------------- the parser */
test("each ask is heard as the right focus and size", () => {
  for (const a of ASKS) {
    const r = roll(a.text, 1);
    assert.equal(r.heard, true, `${a.text}: not heard`);
    assert.deepEqual(r.packed.cfg.focus, a.focus, `${a.text}: focus`);
    assert.equal(r.packed.cfg.count, a.count, `${a.text}: count`);
  }
});

/* ---------------------------------------------------------- basic shape */
test("sessions are full, have no repeats and are reproducible by seed", () => {
  for (const a of ASKS) for (const seed of SEEDS.slice(0, 15)) {
    const r = roll(a.text, seed);
    const ids = r.packed.moves.map((m) => m.id);
    assert.equal(ids.length, a.count, `${a.text} #${seed}: ${ids.length} movements`);
    assert.equal(new Set(ids).size, ids.length, `${a.text} #${seed}: repeats ${ids}`);
    assert.ok(ids.every((id) => g.XMAP[id]), `${a.text} #${seed}: unknown id`);
    for (const m of r.packed.moves) assert.ok(m.sets > 0 && m.reps, `${a.text} #${seed}: ${m.id} has no dose`);
    assert.deepEqual(roll(a.text, seed).packed.moves.map((m) => m.id), ids, `${a.text} #${seed}: not deterministic`);
  }
});

/* ---------------------------------------------------------- coverage */
test("every ask trains the muscles its day is named for", () => {
  for (const a of ASKS) for (const seed of SEEDS) {
    const xs = lifts(roll(a.text, seed));
    for (const group of a.must)
      assert.ok(xs.some((x) => hits(x, group)),
        `${a.text} #${seed}: nothing hits ${group.join("/")} — got ${xs.map((x) => x.id).join(", ")}`);
  }
});

test("full body coverage stays broad", () => {
  for (const seed of SEEDS) {
    const r = roll("full body workout", seed);
    /* 5 movements can't light all 23 muscles; ~74% is typical today */
    assert.ok(r.packed.coverage >= 65, `#${seed}: full-body coverage ${r.packed.coverage}%`);
    const xs = lifts(r);
    const upper = xs.some((x) => hits(x, ["chest", "lats", "upperback", "delt_f", "delt_s"]));
    const lower = xs.some((x) => hits(x, ["quads", "glutes", "hams"]));
    assert.ok(upper && lower, `#${seed}: full body missing ${upper ? "lower" : "upper"} body`);
  }
});

test("focus days cover their own muscles almost completely", () => {
  for (const a of ASKS.filter((a) => !a.focus.includes("full"))) for (const seed of SEEDS) {
    const r = roll(a.text, seed);
    assert.ok(r.packed.coverage >= 85, `${a.text} #${seed}: focus coverage ${r.packed.coverage}%`);
  }
});

/* ---------------------------------------------------------- staying on focus */
test("focus days stay on focus", () => {
  for (const a of ASKS.filter((a) => !a.focus.includes("full"))) {
    const T = targetsOf(a.focus);
    for (const seed of SEEDS) {
      for (const x of lifts(roll(a.text, seed))) {
        if (x.pat === "core") continue;        /* core work is allowed on any day */
        const on = x.pri.filter((m) => T.has(m)).length;
        assert.ok(on >= Math.ceil(x.pri.length / 2),
          `${a.text} #${seed}: ${x.id} is off focus (primaries ${x.pri.join(", ")})`);
      }
    }
  }
});

test("leg day never hands you upper-body lifts", () => {
  const upper = ["chest", "chest_up", "lats", "upperback", "delt_f", "delt_s", "delt_r", "biceps", "triceps"];
  for (const seed of SEEDS) for (const x of lifts(roll("leg day", seed)))
    assert.ok(!hits(x, upper), `#${seed}: ${x.id} (${x.pri.join(", ")}) on leg day`);
});

test("asking for more than a focus can fill trims the sheet instead of drifting", () => {
  /* 20 movements of pure calves doesn't exist; the sheet should shrink, not
     fill up with chest work */
  for (const seed of SEEDS.slice(0, 10)) {
    const r = roll("20 exercises arms", seed);
    const T = targetsOf(r.packed.cfg.focus);
    for (const x of lifts(r)) if (x.pat !== "core")
      assert.ok(x.pri.some((m) => T.has(m)), `#${seed}: ${x.id} has no arm primary`);
  }
});

/* ---------------------------------------------------------- known gaps */
test("'upper body' is heard as an upper-body day", { todo: "parser has no 'upper body' focus; it falls back to full body" }, () => {
  const r = roll("upper body", 1);
  assert.notDeepEqual(r.packed.cfg.focus, ["full"]);
  for (const seed of SEEDS) for (const x of lifts(roll("upper body", seed)))
    assert.ok(!hits(x, ["quads", "hams", "glutes", "calves"]), `#${seed}: ${x.id} on upper body day`);
});

test("'10 arm exercises' asks for 10 movements", { todo: "count regex needs the number right before 'exercises'" }, () => {
  assert.equal(roll("give me 10 arm exercises", 1).packed.cfg.count, 10);
});

test("chest day has more than one chest movement", { todo: "chest focus gets one press, then fills delts/triceps" }, () => {
  for (const seed of SEEDS) {
    const n = lifts(roll("chest day", seed)).filter((x) => hits(x, ["chest", "chest_up"])).length;
    assert.ok(n >= 2, `#${seed}: only ${n} chest movement(s)`);
  }
});

test("an 8-movement leg day trains hamstrings directly", { todo: "~40% of seeds stack squats and hip thrusts with no hinge or curl; hams only get secondary work" }, () => {
  for (const seed of SEEDS) {
    const xs = lifts(roll("8 exercise leg day", seed));
    assert.ok(xs.some((x) => hits(x, ["hams"])), `#${seed}: no hamstring primary — ${xs.map((x) => x.id).join(", ")}`);
  }
});
