// rep-feed: rep firms' own CRMs (Zoho first) push AUDAC activities and
// projects to the portal (Bart, 2026-12-04; migration 0082).
//
//   POST https://dhabmvpngjgrepyklius.supabase.co/functions/v1/rep-feed
//   X-Api-Key: audac_...            (or Authorization: Bearer audac_..., or "api_key" in the body)
//   { "activities": [ {...} ], "projects": [ {...} ] }   or one record: { "type": "activity", ... }
//   { "type": "ping" } checks the key and writes nothing.
//
// The key is made per firm by a manager on /feeds; only its SHA-256 is stored.
// A key can only write, and only for its own firm. All rules (matching,
// duplicates, review list) live in rep_feed_ingest(). We never hold the
// firm's CRM credentials: their CRM calls us.
//
// Accepts JSON, or a flat form post (Zoho webhooks) as one record.
// Deployed with verify_jwt false: the API key is the authentication.

import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const svc = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false },
});
const MAX_BYTES = 1_000_000;
const KEY_RE = /^audac_[0-9a-f]{48}$/;

const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } });

async function sha256(s: string): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return Array.from(new Uint8Array(d)).map((b) => b.toString(16).padStart(2, "0")).join("");
}

Deno.serve(async (req) => {
  if (req.method === "GET") {
    return json({ ok: true, message: "AUDAC Rep Portal feed. POST activities/projects with your firm's API key in the X-Api-Key header. Guide: https://audac-rep-portal.vercel.app/feed-guide" });
  }
  if (req.method !== "POST") return json({ ok: false, error: "Use POST" }, 405);
  if (Number(req.headers.get("content-length") || 0) > MAX_BYTES) return json({ ok: false, error: "Body too large (max 1 MB)" }, 413);

  const raw = await req.text();
  if (raw.length > MAX_BYTES) return json({ ok: false, error: "Body too large (max 1 MB)" }, 413);

  let body: Record<string, unknown>;
  const ctype = req.headers.get("content-type") || "";
  try {
    if (ctype.includes("application/x-www-form-urlencoded")) {
      body = Object.fromEntries(new URLSearchParams(raw));
    } else {
      body = JSON.parse(raw || "{}");
    }
  } catch {
    return json({ ok: false, error: "Body is not valid JSON" }, 400);
  }
  if (!body || typeof body !== "object" || Array.isArray(body)) return json({ ok: false, error: "Body must be a JSON object" }, 400);

  const auth = req.headers.get("authorization") || "";
  const key = (req.headers.get("x-api-key") || (auth.toLowerCase().startsWith("bearer ") ? auth.slice(7) : "") ||
    String(body.api_key || "")).trim();
  delete body.api_key;
  if (!KEY_RE.test(key)) return json({ ok: false, error: "Missing or malformed API key" }, 401);

  const { data, error } = await svc.rpc("rep_feed_ingest", { p_key_hash: await sha256(key), p_body: body });
  if (error) {
    console.error("rep_feed_ingest", error.message);
    return json({ ok: false, error: "Server error, nothing was written. Try again later." }, 500);
  }
  const status = Number((data as { status?: number })?.status) || 200;
  return json(data, status);
});
