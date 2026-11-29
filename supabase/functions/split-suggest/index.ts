/* split-suggest — the split builder's "what should go on this day" helper.
 *
 * The phone sends one day of a split being built (its focus and the movements
 * already on it), the rest of the week, and the slice of the catalogue that
 * fits the split's gym. One small, cheap model call picks a handful of
 * movements to add and says why in a line each. The phone already shows a
 * local list from its own generator; this only replaces it when it answers.
 *
 * Gating is identical to video-agent / read-workout (owner key or a verified
 * Max JWS, then the ai_read_tick meter) — the helpers below are copied from it
 * verbatim. Suggestions get their own meter keys so they never eat into the
 * video reader's monthly reads.
 *
 * Deploy:  supabase functions deploy split-suggest --no-verify-jwt
 * Secrets: ANTHROPIC_API_KEY, MODEL, OWNER_KEY (shared with video-agent)
 * Optional: SPLIT_MONTHLY_CAP (300), SPLIT_DAILY_CAP (600)
 */

import Anthropic from "npm:@anthropic-ai/sdk";
import { createClient } from "npm:@supabase/supabase-js@2";
import * as jose from "npm:jose@5";

const BUNDLE = "com.frennat.fatcamp";
const MAX_ID = "com.frennat.fatcamp.max.monthly";

/* SHA-256 of Apple Root CA - G3, the root every real App Store transaction
 * chains to. Pinning the root (and verifying each signature down the chain)
 * is what stops a forged JWS that carries its own homemade certificates. */
const APPLE_ROOT_FP =
  Deno.env.get("APPLE_ROOT_FP") ||
  "63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function reply(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json" },
  });
}

function b64ToBytes(b64: string): Uint8Array {
  const bin = atob(b64.replace(/-/g, "+").replace(/_/g, "/"));
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

async function sha256hex(bytes: BufferSource): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", bytes);
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/* ---- just enough DER to verify a certificate chain ----
 *
 * @peculiar/x509 kills the edge runtime at import, so the three things we
 * need from each certificate — its to-be-signed bytes, its signature, and
 * its public key — are cut straight out of the DER by hand. A certificate
 * is SEQ{ tbsCertificate, signatureAlgorithm, signature BITSTRING }, and
 * WebCrypto does the actual verifying. */

type TLV = { tag: number; hStart: number; start: number; end: number };

function derTLV(b: Uint8Array, at: number): TLV {
  const tag = b[at];
  let len = b[at + 1], next = at + 2;
  if (len & 0x80) {
    const n = len & 0x7f;
    len = 0;
    for (let i = 0; i < n; i++) len = len * 256 + b[at + 2 + i];
    next = at + 2 + n;
  }
  if (len < 0 || next + len > b.length) throw new Error("malformed certificate");
  return { tag, hStart: at, start: next, end: next + len };
}
function derChildren(b: Uint8Array, t: TLV): TLV[] {
  const out: TLV[] = [];
  let at = t.start;
  while (at < t.end) { const c = derTLV(b, at); out.push(c); at = c.end; }
  return out;
}
const rawOf = (b: Uint8Array, t: TLV) => b.subarray(t.hStart, t.end);
const bodyOf = (b: Uint8Array, t: TLV) => b.subarray(t.start, t.end);
const oidIs = (b: Uint8Array, t: TLV, hex: string) =>
  t.tag === 0x06 && [...bodyOf(b, t)].map((x) => x.toString(16).padStart(2, "0")).join("") === hex;

/* the only algorithms Apple's chain uses; anything else is refused */
function hashFor(b: Uint8Array, algSeq: TLV): string {
  const oid = derChildren(b, algSeq)[0];
  if (oidIs(b, oid, "2a8648ce3d040302")) return "SHA-256";  // ecdsa-with-SHA256
  if (oidIs(b, oid, "2a8648ce3d040303")) return "SHA-384";  // ecdsa-with-SHA384
  if (oidIs(b, oid, "2a8648ce3d040304")) return "SHA-512";  // ecdsa-with-SHA512
  throw new Error("unsupported certificate signature algorithm");
}

/* SubjectPublicKeyInfo sits in the tbs after version?, serial, sigAlg,
 * issuer, validity, subject — i.e. child 6 with the explicit version tag
 * (0xA0), child 5 without. */
function spkiOf(b: Uint8Array, cert: TLV): { spki: Uint8Array; curve: string; size: number } {
  const tbs = derChildren(b, cert)[0];
  const kids = derChildren(b, tbs);
  const spki = kids[kids[0].tag === 0xa0 ? 6 : 5];
  const curveOid = derChildren(b, derChildren(b, spki)[0])[1];
  if (oidIs(b, curveOid, "2a8648ce3d030107")) return { spki: rawOf(b, spki), curve: "P-256", size: 32 };
  if (oidIs(b, curveOid, "2b81040022"))       return { spki: rawOf(b, spki), curve: "P-384", size: 48 };
  throw new Error("unsupported certificate key type");
}

/* ECDSA signatures live in certificates as DER SEQ{r,s}; WebCrypto wants
 * raw r||s at the curve's width. */
function rawSig(b: Uint8Array, sigBits: TLV, size: number): Uint8Array {
  const der = bodyOf(b, sigBits).subarray(1);           // skip unused-bits byte
  const seq = derTLV(der, 0);
  const [r, s] = derChildren(der, seq);
  const out = new Uint8Array(size * 2);
  const put = (t: TLV, at: number) => {
    let v = bodyOf(der, t);
    while (v.length > size && v[0] === 0) v = v.subarray(1);
    out.set(v, at + size - v.length);
  };
  put(r, 0); put(s, size);
  return out;
}

/* is `cert` signed by `issuer`? */
async function signedBy(certDer: Uint8Array, issuerDer: Uint8Array): Promise<boolean> {
  const cert = derTLV(certDer, 0);
  const [tbs, sigAlg, sigBits] = derChildren(certDer, cert);
  const iss = spkiOf(issuerDer, derTLV(issuerDer, 0));
  const key = await crypto.subtle.importKey(
    "spki", iss.spki, { name: "ECDSA", namedCurve: iss.curve }, false, ["verify"]);
  return crypto.subtle.verify(
    { name: "ECDSA", hash: hashFor(certDer, sigAlg) },
    key, rawSig(certDer, sigBits, iss.size), rawOf(certDer, tbs));
}

function toPem(b64: string): string {
  return "-----BEGIN CERTIFICATE-----\n" +
    (b64.match(/.{1,64}/g) || []).join("\n") +
    "\n-----END CERTIFICATE-----";
}

/* Verify the StoreKit JWS end to end: chain signatures, root pin, JWS
 * signature against the leaf, then the claims. Returns the payload. Throws
 * with a human-sized reason on any failure. */
async function verifyTransaction(jws: string): Promise<Record<string, unknown>> {
  const header = jose.decodeProtectedHeader(jws);
  const x5c = header.x5c as string[] | undefined;
  if (!x5c || x5c.length < 2) throw new Error("transaction carries no certificate chain");

  const certs = x5c.map(b64ToBytes);

  /* Each certificate must be signed by the next one up, the root by itself,
   * and the root must be the pinned Apple root. Without this, anyone could
   * sign a payload with their own key and staple their own certificates on. */
  for (let i = 0; i < certs.length - 1; i++) {
    if (!(await signedBy(certs[i], certs[i + 1]))) {
      throw new Error("certificate chain does not verify");
    }
  }
  const root = certs[certs.length - 1];
  if (!(await signedBy(root, root))) throw new Error("root certificate does not verify");
  if ((await sha256hex(root)) !== APPLE_ROOT_FP.toLowerCase()) {
    throw new Error("chain does not end at Apple's root");
  }

  const key = await jose.importX509(toPem(x5c[0]), "ES256");
  const { payload } = await jose.compactVerify(jws, key);
  return JSON.parse(new TextDecoder().decode(payload));
}


/* ---------------------------------------------------------------------- */
/*  suggestions                                                            */
/* ---------------------------------------------------------------------- */

type Row = { id: string; n: string; cls: string; pat: string; pri: string[]; sec: string[]; eq: string[] };
type Day = { focus: string | null; moves: string[] };

const DOW = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"];

const SYSTEM = `You help someone build their own weekly training split inside a workout app. You are shown ONE day they are working on (its focus and the movements already on it), the rest of their week, and the catalogue of movements their gym can do. Suggest movements to ADD to that day.

Rules:
- Only use ids from the CATALOG. Never suggest an id already on the day.
- Fill what the day is missing for its focus: an uncovered muscle, a missing movement pattern (e.g. a vertical pull on a pull day), or a different angle on a muscle that only has one movement.
- Order a sensible day: if the day has no compound yet, the first suggestion should be one.
- Avoid repeating a movement pattern the day before or after already trains heavily, so back-to-back days don't hit the same thing.
- Respect the LIMITS (injuries / no-go areas) — skip anything that loads them.
- "why" is one short plain line (at most 70 characters), specific to this day, no hype.

Answer with JSON only, no prose: {"suggestions":[{"id":"...","why":"..."}]}`;

/* at most 90 characters, cut at a word rather than mid-word */
const clip = (t: string) => {
  t = t.replace(/\s+/g, " ").trim();
  if (t.length <= 90) return t;
  const cut = t.slice(0, 89);
  return cut.slice(0, Math.max(40, cut.lastIndexOf(" "))).replace(/[,;:\s]+$/, "") + "…";
};

const strArr = (v: unknown, max: number, len = 40) =>
  Array.isArray(v) && v.length <= max && v.every((x) => typeof x === "string" && x.length <= len)
    ? (v as string[]) : null;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return reply(405, { error: "POST only" });

  /* ---- size gate, before anything else ---- */
  const raw = await req.text();
  if (raw.length > 120_000) return reply(413, { error: "request too large" });
  let body: {
    owner?: string;
    jws?: string | null;
    day?: { dow?: number; focus?: string | null; moves?: string[] };
    split?: { n?: string; days?: Day[] };
    catalog?: Row[];
    limits?: string[];
    want?: number;
  };
  try {
    body = JSON.parse(raw);
  } catch {
    return reply(400, { error: "the request was not JSON" });
  }

  /* ---- shape ---- */
  const day = body.day;
  const dow = Number(day?.dow);
  const dayMoves = strArr(day?.moves ?? [], 40);
  const focus = day?.focus == null ? null : String(day.focus).slice(0, 20);
  if (!day || !Number.isInteger(dow) || dow < 0 || dow > 6 || !dayMoves) {
    return reply(400, { error: "day is missing or malformed" });
  }
  const catalogIn = Array.isArray(body.catalog) ? body.catalog : [];
  if (!catalogIn.length || catalogIn.length > 300) {
    return reply(400, { error: "catalog missing or oversized" });
  }
  const catalog = new Map<string, Row>();
  for (const c of catalogIn) {
    if (!c || typeof c.id !== "string" || typeof c.n !== "string" || c.id.length > 40 || c.n.length > 80) {
      return reply(400, { error: "catalog rows are malformed" });
    }
    catalog.set(c.id, {
      id: c.id, n: c.n,
      cls: String(c.cls || "").slice(0, 12), pat: String(c.pat || "").slice(0, 20),
      pri: strArr(c.pri, 12) || [], sec: strArr(c.sec, 12) || [], eq: strArr(c.eq, 12) || [],
    });
  }
  const weekIn = Array.isArray(body.split?.days) ? body.split!.days!.slice(0, 7) : [];
  const week: Day[] = weekIn.map((d) => ({
    focus: d && typeof d.focus === "string" ? d.focus.slice(0, 20) : null,
    moves: (d && strArr(d.moves ?? [], 40)) || [],
  }));
  const limits = strArr(body.limits ?? [], 20) || [];
  const want = Math.max(1, Math.min(8, Number(body.want) | 0 || 5));

  /* ---- owner key (same as video-agent) ---- */
  const ownerKey = Deno.env.get("OWNER_KEY") || "";
  const isOwner = ownerKey.length >= 32 && typeof body.owner === "string" &&
    body.owner.length === ownerKey.length &&
    (await sha256hex(new TextEncoder().encode(body.owner))) ===
      (await sha256hex(new TextEncoder().encode(ownerKey)));

  /* ---- entitlement (same as video-agent) ---- */
  let tx: Record<string, unknown> = {};
  if (!isOwner) {
    if (typeof body.jws !== "string" || !body.jws) {
      return reply(401, { error: "no subscription proof" });
    }
    try {
      tx = await verifyTransaction(body.jws);
    } catch {
      if (Deno.env.get("ALLOW_SANDBOX") === "true") {
        try {
          tx = jose.decodeJwt(body.jws) as Record<string, unknown>;
          const env = String(tx.environment || "");
          if (env !== "Sandbox" && env !== "Xcode") throw new Error("not a sandbox transaction");
        } catch {
          return reply(401, { error: "subscription proof did not verify" });
        }
      } else {
        return reply(401, { error: "subscription proof did not verify" });
      }
    }
    if (tx.bundleId !== BUNDLE) return reply(401, { error: "wrong app" });
    if (tx.productId !== MAX_ID) return reply(403, { error: "AI suggestions are a Max feature" });
    if (tx.revocationDate) return reply(403, { error: "that subscription was refunded" });
    const expires = Number(tx.expiresDate || 0);
    if (!expires || expires < Date.now()) return reply(403, { error: "that Max subscription has lapsed" });
  }

  /* ---- metering (same meter as video-agent, its own keys) ---- */
  const db = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  );
  const monthlyCap = Number(Deno.env.get("SPLIT_MONTHLY_CAP") || 300);
  const dailyCap = Number(Deno.env.get("SPLIT_DAILY_CAP") || 600);
  const subject = isOwner ? "owner" : String(tx.originalTransactionId || tx.transactionId || "unknown");
  const month = new Date().toISOString().slice(0, 7);
  const today = new Date().toISOString().slice(0, 10);

  const mine = await db.rpc("ai_read_tick", { p_key: `split:${subject}:${month}`, p_cap: monthlyCap });
  if (mine.error) return reply(500, { error: "the meter is down" });
  if (mine.data < 0) return reply(429, { error: `that's all ${monthlyCap} suggestions for this month` });

  const all = await db.rpc("ai_read_tick", { p_key: `splitall:${today}`, p_cap: dailyCap });
  if (all.error) return reply(500, { error: "the meter is down" });
  if (all.data < 0) return reply(503, { error: "suggestions are at capacity today — try tomorrow" });

  /* ---- the call ---- */
  const nameOf = (id: string) => catalog.get(id)?.n || id;
  const dayLine = (d: Day | undefined) =>
    !d || (!d.focus && !d.moves.length) ? "rest"
      : `${d.focus || "custom"}${d.moves.length ? ": " + d.moves.map(nameOf).join(", ") : " (movements not chosen yet)"}`;
  const weekLines = DOW.map((n, i) => `${i === dow ? "▶ " : "  "}${n}: ${i === dow ? "(this day)" : dayLine(week[i])}`).join("\n");
  const prompt =
    `THIS DAY: ${DOW[dow]}\nFOCUS: ${focus || "not set — infer it from the movements"}\n` +
    `ALREADY ON IT: ${dayMoves.length ? dayMoves.map((id) => `${id} (${nameOf(id)})`).join(", ") : "nothing yet"}\n\n` +
    `THE WEEK:\n${weekLines}\n\n` +
    `LIMITS: ${limits.length ? limits.join(", ") : "none"}\n\n` +
    `CATALOG (id | name | class | pattern | primary | secondary):\n` +
    [...catalog.values()].map((c) => `${c.id} | ${c.n} | ${c.cls} | ${c.pat} | ${c.pri.join(",")} | ${c.sec.join(",")}`).join("\n") +
    `\n\nSuggest up to ${want} movements to add to ${DOW[dow]}. JSON only.`;

  const anthropic = new Anthropic({ apiKey: Deno.env.get("ANTHROPIC_API_KEY") });
  const model = Deno.env.get("MODEL") || "claude-haiku-5-5";

  try {
    /* effort is an Opus/Sonnet-tier control; Haiku rejects it outright (same rule as read-workout) */
    const outputConfig: Record<string, unknown> = {};
    if (!model.includes("haiku")) outputConfig.effort = "low";
    const res = await anthropic.messages.create({
      model,
      max_tokens: 500,
      system: SYSTEM,
      output_config: {
        ...outputConfig,
        format: {
          type: "json_schema",
          schema: {
            type: "object",
            properties: {
              suggestions: {
                type: "array",
                items: {
                  type: "object",
                  properties: { id: { type: "string" }, why: { type: "string" } },
                  required: ["id", "why"],
                  additionalProperties: false,
                },
              },
            },
            required: ["suggestions"],
            additionalProperties: false,
          },
        },
      },
      messages: [{ role: "user", content: prompt }],
    } as Anthropic.MessageCreateParamsNonStreaming);

    if (res.stop_reason === "refusal") return reply(500, { error: "the AI declined" });
    const text = res.content.filter((b): b is Anthropic.TextBlock => b.type === "text").map((b) => b.text).join("");
    let parsed: { suggestions?: { id?: unknown; why?: unknown }[] } = {};
    try {
      parsed = JSON.parse(text.slice(text.indexOf("{"), text.lastIndexOf("}") + 1));
    } catch {
      return reply(500, { error: "the AI answered in a shape the app can't read" });
    }

    /* ---- server-side validation: catalogue ids only, nothing already on the day ---- */
    const have = new Set(dayMoves);
    const seen = new Set<string>();
    const suggestions: { id: string; why: string }[] = [];
    for (const s of Array.isArray(parsed.suggestions) ? parsed.suggestions : []) {
      const id = typeof s?.id === "string" ? s.id : "";
      if (!catalog.has(id) || have.has(id) || seen.has(id)) continue;
      seen.add(id);
      suggestions.push({ id, why: clip(String(s.why || "")) });
      if (suggestions.length >= want) break;
    }
    return reply(200, { suggestions, source: "ai", left: mine.data });
  } catch (e) {
    console.error("split-suggest failed:", e instanceof Error ? e.message : "unknown");
    return reply(500, { error: "the AI could not be reached" });
  }
});
