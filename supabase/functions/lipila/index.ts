// Urunji Deli: shop "Pay balance" through Lipila mobile money.
//   POST {action:"pay", token, phone?}  -> sends a mobile money prompt to the shop's phone
//   POST {action:"check", token}        -> re-checks the shop's waiting requests with Lipila
//   POST (Lipila callback, ?cb=1)       -> re-checks that reference with Lipila, then records it
// Payments are only recorded from Lipila's own status check, never from the callback body alone.
import { createClient } from "jsr:@supabase/supabase-js@2";

const KEY = (Deno.env.get("LIPILA_API_KEY") ?? "").trim();
const BASE = (Deno.env.get("LIPILA_BASE_URL") ?? (KEY.startsWith("lsk_") ? "https://api.lipila.dev" : "https://blz.lipila.io")).replace(/\/+$/, "");
const SB_URL = Deno.env.get("SUPABASE_URL")!;
const db = createClient(SB_URL, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const CALLBACK = `${SB_URL}/functions/v1/lipila?cb=1`;

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });

// Lipila refuses requests from Supabase's servers, so when a relay is set up the call goes through
// the Urunji Deli Vercel site (api/lipila-relay.js), which holds the Lipila key.
const RELAY_URL = (Deno.env.get("LIPILA_RELAY_URL") ?? "https://mb-deli.urunji.com/api/lipila-relay").trim();
const RELAY_SECRET = (Deno.env.get("LIPILA_RELAY_SECRET") ?? "").trim();

async function lipila(path: string, init: { method?: string; body?: string; headers?: Record<string, string> } = {}) {
  let status: number, text: string;
  if (RELAY_SECRET) {
    const res = await fetch(RELAY_URL, {
      method: "POST",
      headers: { "Content-Type": "application/json", "x-relay-secret": RELAY_SECRET },
      body: JSON.stringify({ method: init.method ?? "GET", path, body: init.body ? JSON.parse(init.body) : null, callbackUrl: init.headers?.callbackUrl ?? null }),
    });
    const j = await res.json().catch(() => ({}));
    if (!res.ok) { status = 0; text = JSON.stringify({ message: "Relay " + res.status + ": " + (j.error ?? "") }); }
    else { status = Number(j.status) || 0; text = String(j.text ?? ""); }
  } else {
    const res = await fetch(BASE + path, {
      method: init.method ?? "GET",
      headers: { accept: "application/json", ...(init.body ? { "Content-Type": "application/json" } : {}), "x-api-key": KEY, ...(init.headers ?? {}) },
      body: init.body,
    });
    status = res.status; text = await res.text();
  }
  let body: any = null;
  try { body = JSON.parse(text); } catch { body = { message: text.slice(0, 300) }; }
  return { ok: status >= 200 && status < 300, status, body };
}

// Ask Lipila for the real status of one reference and store it.
async function refresh(ref: string) {
  const r = await lipila(`/api/v1/collections/check-status?referenceId=${encodeURIComponent(ref)}`, { method: "GET" });
  if (!r.ok) {
    const msg = `Status check ${r.status}: ${String(r.body?.message ?? "").slice(0, 200)}`;
    await db.rpc("deli_lipila_update", { p_ref: ref, p_status: "", p_identifier: null, p_amount: null, p_message: msg, p_raw: null });
    return { status: "pending", error: msg };
  }
  const b = r.body?.data ?? r.body ?? {};
  const amount = Number(b.amount);
  const { data, error } = await db.rpc("deli_lipila_update", {
    p_ref: ref, p_status: String(b.status ?? ""), p_identifier: b.identifier ?? b.externalId ?? null,
    p_amount: Number.isFinite(amount) && amount > 0 ? amount : null, p_message: b.message ?? null, p_raw: b,
  });
  if (error) return { status: "pending", error: error.message };
  return data;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Not found" }, 404);
  let body: any = {};
  try { body = await req.json(); } catch { /* empty */ }
  const url = new URL(req.url);

  // Lipila callback: only use the reference, then confirm with Lipila.
  if (url.searchParams.get("cb") === "1" || (!body.action && body.referenceId)) {
    const ref = String(body.referenceId ?? "");
    if (!/^UD-[0-9a-f]{32}$/.test(ref)) return json({ ok: true });
    await refresh(ref);
    return json({ ok: true });
  }

  if (!KEY && !RELAY_SECRET) return json({ error: "Online payment is not set up yet. Please call us." }, 500);

  if (body.action === "pay") {
    const { data: s, error } = await db.rpc("deli_lipila_start", { p_token: String(body.token ?? ""), p_phone: body.phone ? String(body.phone) : null });
    if (error) return json({ error: error.message }, 400);
    const payload = JSON.stringify({
      referenceId: s.reference, amount: Number(s.amount), currency: "ZMW", accountNumber: s.phone,
      narration: (s.joining ? "Urunji Deli joining + fees " : "Urunji Deli shop fees ") + String(s.shop).slice(0, 40),
    });
    let r = await lipila("/api/v1/collections/mobile-money", { method: "POST", headers: { callbackUrl: CALLBACK }, body: payload });
    // A 401 means Lipila sent nothing, so retrying once without the callback address cannot charge twice.
    // The merchant page re-checks the status itself, so the callback is optional.
    let noCallback = false;
    if (r.status === 401) { r = await lipila("/api/v1/collections/mobile-money", { method: "POST", body: payload }); noCallback = true; }
    const st = String(r.body?.status ?? r.body?.data?.status ?? "").toLowerCase();
    if (!r.ok || st === "failed") {
      const why = String(r.body?.message || r.body?.error || r.body?.title || "").slice(0, 200);
      await db.rpc("deli_lipila_update", { p_ref: s.reference, p_status: "Failed", p_identifier: null, p_amount: null, p_message: `Lipila ${r.status}${noCallback ? " (also without callback)" : ""}${why ? ": " + why : ""}`, p_raw: { http: r.status, body: r.body } });
      return json({ error: "The payment request could not be sent" + (why ? ": " + why : ` (code ${r.status})`) + ". Please try again or call us." }, 502);
    }
    if (noCallback) await db.rpc("deli_lipila_update", { p_ref: s.reference, p_status: "", p_identifier: null, p_amount: null, p_message: "Sent without callback (Lipila refused our callback address)", p_raw: null });
    return json({ ok: true, reference: s.reference, amount: s.amount, phone: s.phone });
  }

  if (body.action === "check") {
    const { data: list, error } = await db.rpc("deli_lipila_pending", { p_token: String(body.token ?? "") });
    if (error) return json({ error: error.message }, 400);
    const out = [];
    for (const p of (list ?? []).slice(0, 3)) out.push({ reference: p.reference, ...(await refresh(p.reference)) });
    return json({ ok: true, results: out });
  }

  return json({ error: "Unknown action" }, 400);
});
