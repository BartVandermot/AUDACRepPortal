// project-writeback: writes the projects rep firms import from their own CRM
// (rep_projects, /import-projects) to Dynamics (Bart, 2026-11-19).
//
// Rules:
//   - Only open projects that are NOT registered via AVL (no matched_crm_id).
//     A registration exists in Dynamics already (PVS Portal).
//   - A project that looks like a registration (suggested_crm_id) waits until
//     the rep confirms "same project" or "different project" (0074).
//   - As a "Regular Opportunity", Origin "AUDAC Rep App", with Rep Firm and
//     Rep CRM ID. Upsert on the alternate key (Rep Firm + Rep CRM ID), so a
//     re-import updates the same opportunity and never duplicates.
//   - Owner: the app user itself (no assign). Customer: Intellimix (AVL), like
//     the registrations. Country: Canada for PAG Canada, else United States.
//   - Est. Revenue stays empty: Dynamics only has EUR and the pipeline is AVL's
//     purchase value; the rep's USD value goes in the description.
//   - Only touches opportunities it created itself (dynamics_id / Origin
//     AUDAC Rep App). Never deletes. A project that is registered via AVL
//     afterwards, or won/lost in the rep's CRM, gets its Rep App opportunity
//     closed (Canceled / Won / Lost).
//
// Called by pg_cron every 5 minutes when something waits and the switch
// (app_flags.crm_writeback_enabled) is on, or by a manager.
//
// { "fill_rep_firms": true } (Bart, 2026-11-24; pg_cron nightly after the CRM
// sync): fills the empty Rep Firm field on open deals in Dynamics with the firm
// the portal assigned them. Only that one field, only when it is empty (never
// overwrites one someone set), only open deals (Dynamics won't edit closed ones).

import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const DATAVERSE_TENANT_ID = Deno.env.get("DATAVERSE_TENANT_ID")!;
const DATAVERSE_CLIENT_ID = Deno.env.get("DATAVERSE_CLIENT_ID")!;
const DATAVERSE_CLIENT_SECRET = Deno.env.get("DATAVERSE_CLIENT_SECRET")!;
const ORG = (Deno.env.get("DATAVERSE_ORG_URL") || "").replace(/\/+$/, "");
const API = `${ORG}/api/data/v9.2`;

const COUNTRY = { US: "45adf5cd-c846-e811-a9c6-000d3a254a9a", CA: "c1abf5cd-c846-e811-a9c6-000d3a254a9a" } as const;
const PAG_CANADA_FIRM_ID = "c1a84e17-3e17-4af0-8f8b-47c229e8fda1";
const CUSTOMER_INTELLIMIX = "18930a0b-52b1-ed11-83ff-000d3aac74f3";   // INTELLIMIX CORP. (DBA AVL MEDIA GROUP)
const TYPE_REGULAR = 921970001;                                       // pvs_opportunitytype: Regular Opportunity
const ORIGIN_REP_APP = 921970002;                                     // pvs_opportunityorigincode: AUDAC Rep App
const STATUS_WON = 3, STATUS_CANCELED = 4, STATUS_LOST = 921970005;
const MAX_ATTEMPTS = 5;
const BATCH = 25;

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-sync-secret",
};
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });
const lit = (s: string) => `'${s.replace(/'/g, "''")}'`;
const usd = (n: number | null) => n == null ? null : "$" + Number(n).toLocaleString("en-US", { maximumFractionDigits: 0 });

let tokenCache: string | null = null;
async function dvToken(): Promise<string> {
  if (tokenCache) return tokenCache;
  const res = await fetch(`https://login.microsoftonline.com/${DATAVERSE_TENANT_ID}/oauth2/v2.0/token`, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ client_id: DATAVERSE_CLIENT_ID, client_secret: DATAVERSE_CLIENT_SECRET, grant_type: "client_credentials", scope: `${ORG}/.default` }),
  });
  if (!res.ok) throw new Error(`Dynamics sign-in failed: ${res.status} ${await res.text()}`);
  tokenCache = (await res.json()).access_token;
  return tokenCache!;
}
// deno-lint-ignore no-explicit-any
async function dv(method: "GET" | "POST" | "PATCH" | "DELETE", path: string, body?: unknown, extra: Record<string, string> = {}): Promise<{ ok: boolean; status: number; data: any; error: string }> {
  const res = await fetch(`${API}/${path}`, {
    method,
    headers: {
      Authorization: `Bearer ${await dvToken()}`,
      Accept: "application/json",
      "Content-Type": "application/json; charset=utf-8",
      "OData-MaxVersion": "4.0",
      "OData-Version": "4.0",
      ...(method !== "GET" ? { Prefer: "return=representation" } : {}),
      ...extra,
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  // deno-lint-ignore no-explicit-any
  let data: any = null;
  try { data = text ? JSON.parse(text) : null; } catch { /* not JSON */ }
  const error = res.ok ? "" : (data?.error?.message || text || `HTTP ${res.status}`).slice(0, 500);
  return { ok: res.ok, status: res.status, data, error };
}

// deno-lint-ignore no-explicit-any
function description(p: any, firmName: string): string {
  const lines = [
    `Imported from ${firmName}'s own CRM by the AUDAC Rep App (project id ${p.rep_crm_id}). Not registered with AVL.`,
    p.value_usd != null ? `Rep value: ${usd(p.value_usd)} (USD, from the rep's CRM)` : null,
    p.dealer_name ? `Dealer: ${p.dealer_name}` : null,
    p.stage ? `Stage in the rep's CRM: ${p.stage}` : null,
    p.entered_date ? `Entered in the rep's CRM: ${p.entered_date}` : null,
    p.sales_person ? `Sales person: ${p.sales_person}` : null,
    p.products ? `Products: ${p.products}` : null,
    p.notes ? `Notes: ${p.notes}` : null,
  ].filter(Boolean);
  return lines.join("\n").slice(0, 2000);
}

// deno-lint-ignore no-explicit-any
async function setRow(svc: any, id: string, patch: Record<string, unknown>) {
  const { error } = await svc.from("rep_projects").update(patch).eq("id", id);
  if (error) throw new Error(`rep_projects update failed: ${error.message}`);
}

// Close a Rep App opportunity (Won / Lost / Canceled).
async function closeOpportunity(oppId: string, status: number, subject: string) {
  const action = status === STATUS_WON ? "WinOpportunity" : "LoseOpportunity";
  return await dv("POST", action, {
    OpportunityClose: { subject: subject.slice(0, 200), "opportunityid@odata.bind": `/opportunities(${oppId})` },
    Status: status,
  });
}

// deno-lint-ignore no-explicit-any
async function pushOne(svc: any, p: any, firm: { name: string; account: string | null }) {
  // Registered via AVL meanwhile: close our own opportunity, the registration counts.
  if (p.matched_crm_id) {
    if (!p.dynamics_id || p.dynamics_closed_at) {
      await setRow(svc, p.id, { crm_push_status: "skipped", crm_push_error: null });
      return { project: p.project_name, result: "skipped (registered via AVL)" };
    }
    const r = await closeOpportunity(p.dynamics_id, STATUS_CANCELED, `Registered via AVL (${p.project_name})`);
    if (!r.ok) throw new Error(`Closing failed: ${r.error}`);
    await setRow(svc, p.id, { crm_push_status: "sent", crm_push_error: null, dynamics_closed_at: new Date().toISOString() });
    return { project: p.project_name, result: "closed (registered via AVL)" };
  }
  // Won / lost in the rep's CRM.
  if (p.status !== "Open") {
    if (!p.dynamics_id || p.dynamics_closed_at) {
      await setRow(svc, p.id, { crm_push_status: "skipped", crm_push_error: null });
      return { project: p.project_name, result: `skipped (${p.status.toLowerCase()}, never sent)` };
    }
    const r = await closeOpportunity(p.dynamics_id, p.status === "Won" ? STATUS_WON : STATUS_LOST, `${p.status} in ${firm.name}'s CRM`);
    if (!r.ok) throw new Error(`Closing failed: ${r.error}`);
    await setRow(svc, p.id, { crm_push_status: "sent", crm_push_error: null, dynamics_closed_at: new Date().toISOString() });
    return { project: p.project_name, result: `closed (${p.status.toLowerCase()})` };
  }

  const body: Record<string, unknown> = {
    name: String(p.project_name).slice(0, 300),
    pvs_opportunitytype: TYPE_REGULAR,
    pvs_opportunityorigincode: ORIGIN_REP_APP,
    pvs_repcrmid: String(p.rep_crm_id).slice(0, 100),
    pvs_opportunitylocation: p.location ? String(p.location).slice(0, 100) : null,
    estimatedclosedate: p.expected_close_date || null,
    description: description(p, firm.name),
    "pvs_CountryLookup@odata.bind": `/scp_countries(${p.rep_firm_id === PAG_CANADA_FIRM_ID ? COUNTRY.CA : COUNTRY.US})`,
    "customerid_account@odata.bind": `/accounts(${CUSTOMER_INTELLIMIX})`,
  };
  if (firm.account) body["pvs_RepFirmId@odata.bind"] = `/accounts(${firm.account})`;
  // Involved installer = the dealer, once it's a company in Dynamics. When the
  // rep's dealer changed to one that isn't (or not yet), the installer the
  // portal put there earlier comes off again (dynamics_installer_id, 0094);
  // one someone set by hand in Dynamics is never touched.
  const installer = p.dealer_account_external_id && !String(p.dealer_account_external_id).startsWith("manual:")
    ? String(p.dealer_account_external_id) : null;
  if (installer) body["pvs_involvedinstallerid@odata.bind"] = `/accounts(${installer})`;
  const clearInstaller = !installer && !!p.dynamics_installer_id && !!p.dynamics_id;

  // Open again in the rep's CRM (or in the app) after we closed it: reopen our own
  // opportunity first; Dynamics refuses updates to a closed one.
  if (p.dynamics_id && p.dynamics_closed_at) {
    const re = await dv("PATCH", `opportunities(${p.dynamics_id})`, { statecode: 0 }, { "If-Match": "*" });
    if (!re.ok) throw new Error(`Reopening failed: ${re.error}`);
    await setRow(svc, p.id, { dynamics_closed_at: null });
  }

  let r;
  if (p.dynamics_id) {
    // Ours already: update it (only this record).
    r = await dv("PATCH", `opportunities(${p.dynamics_id})`, body, { "If-Match": "*" });
  } else if (firm.account) {
    // Find it by Rep Firm + Rep CRM ID with a plain read, then update or create.
    // (An upsert addressed by the alternate key needs metadata privileges the
    // role doesn't have; the key itself still blocks a duplicate on create.)
    const filter = `_pvs_repfirmid_value eq ${firm.account} and pvs_repcrmid eq ${lit(String(p.rep_crm_id))}`;
    const found = await dv("GET", `opportunities?$select=opportunityid&$top=1&$filter=${encodeURIComponent(filter)}`);
    if (!found.ok) throw new Error(`Lookup failed: ${found.error}`);
    const existing = found.data?.value?.[0]?.opportunityid;
    r = existing
      ? await dv("PATCH", `opportunities(${existing})`, body, { "If-Match": "*" })
      : await dv("POST", "opportunities", body);
    if (r.ok && existing && !r.data?.opportunityid) r.data = { ...(r.data || {}), opportunityid: existing };
  } else {
    // Without the firm's Dynamics account there's no Rep Firm + Rep CRM ID key to
    // stop a second copy, so don't create one: the manager links the firm first.
    throw new Error(`${firm.name} is not linked to its Dynamics account yet; link the rep firm first`);
  }
  if (!r.ok) throw new Error(r.error);
  const oppId = r.data?.opportunityid || p.dynamics_id;
  if (clearInstaller) {
    // Only if it is still the one the portal set.
    const cur = await dv("GET", `opportunities(${oppId})?$select=_pvs_involvedinstallerid_value`);
    if (!cur.ok) throw new Error(`Reading the installer failed: ${cur.error}`);
    if (cur.data?._pvs_involvedinstallerid_value === p.dynamics_installer_id) {
      const del = await dv("DELETE", `opportunities(${oppId})/pvs_involvedinstallerid/$ref`);
      if (!del.ok) throw new Error(`Removing the old installer failed: ${del.error}`);
    }
  }
  await setRow(svc, p.id, {
    dynamics_id: oppId, crm_push_status: "sent", crm_push_error: null,
    crm_pushed_at: new Date().toISOString(), written_to_dynamics_at: new Date().toISOString(),
    dynamics_installer_id: installer,
  });
  return { project: p.project_name, result: p.dynamics_id ? "updated" : "written", id: oppId };
}

// deno-lint-ignore no-explicit-any
async function fillRepFirms(svc: any, firmById: Map<string, { name: string; account: string | null }>) {
  const { data: deals, error } = await svc.from("pipeline_entries")
    .select("crm_id, rep_firm_id, project_name").eq("status", "Open").not("crm_id", "is", null);
  if (error) throw error;
  // deno-lint-ignore no-explicit-any
  const byId = new Map<string, any>((deals || []).map((d: any) => [d.crm_id, d]));
  const ids = [...byId.keys()];
  // deno-lint-ignore no-explicit-any
  const errors: any[] = [];
  let empty = 0, filled = 0, failed = 0, noAccount = 0;
  outer:
  for (let i = 0; i < ids.length; i += 20) {
    const filter = `statecode eq 0 and _pvs_repfirmid_value eq null and (${ids.slice(i, i + 20).map((id) => `opportunityid eq ${id}`).join(" or ")})`;
    const r = await dv("GET", `opportunities?$select=opportunityid&$filter=${encodeURIComponent(filter)}`);
    if (!r.ok) throw new Error(`Reading the deals failed: ${r.error}`);
    for (const o of r.data?.value || []) {
      empty++;
      const d = byId.get(o.opportunityid);
      const firm = d ? firmById.get(d.rep_firm_id) : undefined;
      if (!firm?.account) { noAccount++; continue; }
      const u = await dv("PATCH", `opportunities(${o.opportunityid})`,
        { "pvs_RepFirmId@odata.bind": `/accounts(${firm.account})` }, { "If-Match": "*" });
      if (u.ok) filled++;
      else {
        failed++;
        errors.push({ project: d.project_name, error: u.error });
        // The same refusal every time (e.g. a missing privilege): stop asking.
        if (filled === 0 && failed >= 3) break outer;
      }
    }
  }
  return { open_deals: ids.length, empty, filled, failed, no_firm_account: noAccount, errors: errors.slice(0, 10) };
}

// A won / lost / moved deal a rep reported (Update button on My territory, or
// their CRM through the feed). Since 2026-12-08 (0096) the scheduler applies
// these by itself; { "apply_deal_update": "<id>" } is a manager's retry of
// one that failed. Won or Lost closes the opportunity with the rep's date;
// Still open with a date moves the estimated close date. The rep's note (free
// text) is not applied; it shows in the log on the admin page. The portal's
// copy of the deal changed when the rep sent it; the nightly sync then brings
// Dynamics' own values.
// deno-lint-ignore no-explicit-any
async function applyDealUpdate(svc: any, updateId: string, userId: string | null) {
  const { data: u, error } = await svc.from("deal_status_updates").select("*").eq("id", updateId).maybeSingle();
  if (error) throw error;
  if (!u) return { error: "Update not found" };
  if (u.handled_at) return { error: "This update was already processed" };
  // deno-lint-ignore no-explicit-any
  const mark = async (patch: any) => {
    const { error: e } = await svc.from("deal_status_updates").update(patch).eq("id", updateId);
    if (e) throw e;
  };
  const fail = async (msg: string) => {
    await mark({ apply_status: "failed", apply_error: msg.slice(0, 500), apply_attempts: (u.apply_attempts || 0) + 1 });
    return { error: msg };
  };

  const g = await dv("GET", `opportunities(${u.crm_id})?$select=statecode,name,pvs_opportunitylocation,_pvs_involvedinstallerid_value`);
  if (!g.ok) return await fail(`Reading the deal failed: ${g.error}`);
  if (g.data?.statecode !== 0) {
    // Closed in Dynamics already (by someone, or by an earlier update): nothing to do.
    await mark({ apply_status: "skipped", apply_error: "Already closed in Dynamics", handled_at: new Date().toISOString(), handled_by: userId });
    return { ok: true, deal: g.data?.name || u.project_name, result: "already closed in Dynamics, left alone" };
  }

  const who = u.submitted_by_email || "the rep";
  let result: string;
  // deno-lint-ignore no-explicit-any
  let portal: any = null;
  if (u.proposed_status === "Won" || u.proposed_status === "Lost") {
    const action = u.proposed_status === "Won" ? "WinOpportunity" : "LoseOpportunity";
    // A duplicate (0098, set by a manager) is closed as Canceled, not Lost,
    // so it doesn't count as a lost deal.
    const dup = u.proposed_status === "Lost" && u.close_as_duplicate === true;
    // deno-lint-ignore no-explicit-any
    const close: any = {
      subject: (dup ? `Duplicate, closed by ${who} in the AUDAC Rep App` : `${u.proposed_status}, reported by ${who} in the AUDAC Rep App`).slice(0, 200),
      "opportunityid@odata.bind": `/opportunities(${u.crm_id})`,
    };
    if (u.proposed_close_date) close.actualend = u.proposed_close_date;
    if (u.note) close.description = String(u.note).slice(0, 2000);
    const r = await dv("POST", action, { OpportunityClose: close, Status: u.proposed_status === "Won" ? STATUS_WON : dup ? STATUS_CANCELED : STATUS_LOST });
    if (!r.ok) return await fail(`Closing the deal failed: ${r.error}`);
    result = u.proposed_status === "Won" ? "closed as won" : dup ? "closed as duplicate (canceled)" : "closed as lost";
    portal = {
      status: u.proposed_status,
      // A duplicate syncs back as Lost + stage Canceled: show it so right away (0100).
      stage: dup ? "Canceled" : u.proposed_status,
      actual_close_date: u.proposed_close_date || new Date().toISOString().slice(0, 10),
    };
  } else {
    // Still open: a new expected close date, and/or the location and dealer a
    // rep filled in (0099). Those two only go into empty fields: a value
    // someone already put in Dynamics is left alone.
    const patch: Record<string, unknown> = {};
    const done: string[] = [];
    if (u.proposed_close_date) {
      patch.estimatedclosedate = u.proposed_close_date;
      done.push(`expected close date set to ${u.proposed_close_date}`);
      portal = { expected_close_date: u.proposed_close_date };
    }
    if (u.proposed_location && !String(g.data?.pvs_opportunitylocation || "").trim()) {
      patch.pvs_opportunitylocation = String(u.proposed_location).slice(0, 100);
      done.push(`location set to ${u.proposed_location}`);
    }
    if (u.proposed_dealer_account && !g.data?._pvs_involvedinstallerid_value) {
      // A company the rep added themselves gets its Dynamics id from the CRM
      // write-back; until then, try again later.
      const { data: cur } = await svc.rpc("crm_current_id", { p_kind: "account", p_id: u.proposed_dealer_account });
      const acct = String(cur || u.proposed_dealer_account);
      if (acct.startsWith("manual:")) return await fail(`The dealer ${u.proposed_dealer_name || ""} is not in Dynamics yet; trying again later`);
      patch["pvs_involvedinstallerid@odata.bind"] = `/accounts(${acct})`;
      done.push(`involved installer set to ${u.proposed_dealer_name || acct}`);
    }
    if (Object.keys(patch).length) {
      const r = await dv("PATCH", `opportunities(${u.crm_id})`, patch, { "If-Match": "*" });
      if (!r.ok) return await fail(`Updating the deal failed: ${r.error}`);
      result = done.join(", ");
    } else {
      result = u.proposed_location || u.proposed_dealer_account ? "already filled in Dynamics, left alone" : "nothing to change in Dynamics";
    }
  }

  const now = new Date().toISOString();
  await mark({ handled_at: now, handled_by: userId, apply_status: "applied", apply_error: null, applied_at: now });
  // Dynamics is already changed; a failure here only means the portal shows
  // the old state until the nightly sync, so it doesn't fail the request.
  if (portal) {
    const { error: e3 } = await svc.from("pipeline_entries").update(portal).eq("crm_id", u.crm_id);
    if (e3) console.error("Portal update after apply failed", e3.message);
  }
  return { ok: true, deal: g.data?.name || u.project_name, result, note_left: u.note || null };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  const svc = createClient(SUPABASE_URL, SERVICE_ROLE_KEY);
  try {
    // Scheduler (secret) or a manager.
    const secret = req.headers.get("x-sync-secret") || "";
    let userId: string | null = null;
    if (secret) {
      const { data: expected } = await svc.rpc("crm_sync_secret");
      if (!expected || secret !== expected) return json({ error: "Invalid secret" }, 401);
    } else {
      const jwt = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
      const { data: u, error } = await svc.auth.getUser(jwt);
      if (error || !u?.user) return json({ error: "Sign in first" }, 401);
      const { data: prof } = await svc.from("profiles").select("role").eq("id", u.user.id).maybeSingle();
      if (prof?.role !== "manager") return json({ error: "Managers only" }, 403);
      userId = u.user.id;
    }

    const { data: flag } = await svc.from("app_flags").select("value").eq("key", "crm_writeback_enabled").maybeSingle();
    if (flag?.value !== true) return json({ skipped: "Sending to Dynamics is switched off." });

    const { data: firms, error: fErr } = await svc.from("rep_firms").select("id, name, crm_account_external_id");
    if (fErr) throw fErr;
    const firmById = new Map((firms || []).map((f: any) => [f.id, { name: f.name, account: f.crm_account_external_id || null }]));

    // deno-lint-ignore no-explicit-any
    const input: any = await req.json().catch(() => ({}));
    if (input?.fill_rep_firms === true) return json(await fillRepFirms(svc, firmById));
    // A manager retrying one deal update that failed (the scheduler does the rest).
    if (typeof input?.apply_deal_update === "string") {
      if (!userId) return json({ error: "Managers only" }, 403);
      return json(await applyDealUpdate(svc, input.apply_deal_update, userId));
    }

    const { data: rows, error } = await svc.from("rep_projects")
      .select("*")
      .in("crm_push_status", ["waiting", "failed"]).lt("crm_push_attempts", MAX_ATTEMPTS)
      // The rep still has to say whether it's the same project as a registration.
      .is("suggested_crm_id", null)
      .order("last_imported_at").limit(BATCH);
    if (error) throw error;

    const results: any[] = [];
    for (const p of rows || []) {
      const firm = firmById.get(p.rep_firm_id) || { name: "the rep firm", account: null };
      try {
        results.push(await pushOne(svc, p, firm));
      } catch (e) {
        const msg = String((e as Error).message || e).slice(0, 500);
        await setRow(svc, p.id, { crm_push_status: "failed", crm_push_error: msg, crm_push_attempts: (p.crm_push_attempts || 0) + 1 });
        results.push({ project: p.project_name, result: "failed", error: msg });
      }
    }

    // Deal updates from reps, oldest first (two updates on one deal stay in order).
    const { data: updates, error: uErr } = await svc.from("deal_status_updates")
      .select("id, project_name, apply_attempts")
      .is("handled_at", null).in("apply_status", ["waiting", "failed"]).lt("apply_attempts", MAX_ATTEMPTS)
      .order("created_at").limit(BATCH);
    if (uErr) throw uErr;
    for (const u of updates || []) {
      try {
        const r = await applyDealUpdate(svc, u.id, null);
        results.push({ deal_update: u.project_name, ...r });
      } catch (e) {
        const msg = String((e as Error).message || e).slice(0, 500);
        await svc.from("deal_status_updates").update({ apply_status: "failed", apply_error: msg, apply_attempts: (u.apply_attempts || 0) + 1 }).eq("id", u.id);
        results.push({ deal_update: u.project_name, error: msg });
      }
    }
    return json({ processed: results.length, results });
  } catch (e) {
    return json({ error: String((e as Error).message || e) }, 500);
  }
});
