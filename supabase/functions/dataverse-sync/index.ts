// Syncs Accounts, Contacts, and Opportunities from Dynamics 365 / Dataverse
// into crm_accounts / crm_contacts / pipeline_entries. Auth: caller must be a
// signed-in manager (checked below); Dataverse access itself uses the OAuth2
// client-credentials (S2S) flow against a dedicated Entra ID app registration
// + Dataverse Application User with a read-only security role (Account,
// Contact, Opportunity, Product, Country lookup, Account type). Secrets are
// read from the function's own environment -- never passed through the client.
//
// Processes one small page per invocation (Edge Functions have a per-call CPU
// budget; pulling a whole org's worth of records in one call blew through
// it). Either the caller drives the pagination loop (POST { phase, cursor },
// repeat with nextCursor until done=true), or POST { chain: true } starts a
// server-side chained run of all three phases, logged in sync_runs (used by
// the nightly pg_cron job and the "Sync now" buttons). Phase order matters:
// "accounts" first -- "contacts" resolves rep firm via its parent account in
// crm_accounts; "opportunities" resolves rep firm via (in priority order) the
// project's Country Lookup / free-typed Location, its Involved Installer
// account, or the Contact's own resolved firm via crm_contacts, since almost
// every opportunity is filed under Intellimix as the customer account. Each
// opportunity also brings its product lines (BOM) for the dealer value.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

const DATAVERSE_TENANT_ID = Deno.env.get("DATAVERSE_TENANT_ID")!;
const DATAVERSE_CLIENT_ID = Deno.env.get("DATAVERSE_CLIENT_ID")!;
const DATAVERSE_CLIENT_SECRET = Deno.env.get("DATAVERSE_CLIENT_SECRET")!;
const DATAVERSE_ORG_URL = (Deno.env.get("DATAVERSE_ORG_URL") || "").replace(/\/+$/, "");

const PAGE_SIZE = 100;

const US_STATE_NAMES: Record<string, string> = {
  alabama: "AL", alaska: "AK", arizona: "AZ", arkansas: "AR", california: "CA", colorado: "CO",
  connecticut: "CT", delaware: "DE", "district of columbia": "DC", florida: "FL", georgia: "GA",
  hawaii: "HI", idaho: "ID", illinois: "IL", indiana: "IN", iowa: "IA", kansas: "KS", kentucky: "KY",
  louisiana: "LA", maine: "ME", maryland: "MD", massachusetts: "MA", michigan: "MI", minnesota: "MN",
  mississippi: "MS", missouri: "MO", montana: "MT", nebraska: "NE", nevada: "NV", "new hampshire": "NH",
  "new jersey": "NJ", "new mexico": "NM", "new york": "NY", "north carolina": "NC", "north dakota": "ND",
  ohio: "OH", oklahoma: "OK", oregon: "OR", pennsylvania: "PA", "rhode island": "RI",
  "south carolina": "SC", "south dakota": "SD", tennessee: "TN", texas: "TX", utah: "UT", vermont: "VT",
  virginia: "VA", washington: "WA", "west virginia": "WV", wisconsin: "WI", wyoming: "WY",
  "puerto rico": "PR", guam: "GU",
};
const US_STATE_CODES = new Set(Object.values(US_STATE_NAMES));

const CA_PROVINCE_NAMES: Record<string, string> = {
  alberta: "AB", "british columbia": "BC", manitoba: "MB", "new brunswick": "NB",
  "newfoundland and labrador": "NL", "nova scotia": "NS", ontario: "ON",
  "prince edward island": "PE", quebec: "QC", saskatchewan: "SK",
  "northwest territories": "NT", nunavut: "NU", yukon: "YT",
};
const CA_PROVINCE_CODES = new Set(Object.values(CA_PROVINCE_NAMES));

function normalizeState(raw: unknown): string | null {
  if (!raw) return null;
  const s = String(raw).trim();
  if (!s) return null;
  if (s.length === 2 && US_STATE_CODES.has(s.toUpperCase())) return s.toUpperCase();
  return US_STATE_NAMES[s.toLowerCase()] || null;
}

// US ZIP prefix (first 3 digits) -> state, from the USPS sectional center
// assignments. Used only when a US account has no usable State in Dynamics but
// does have a ZIP -- e.g. Cleveland Sound (44120, no state) is clearly Ohio.
// Ranges are inclusive; military (APO/FPO) and unassigned prefixes are left out.
const ZIP3_STATE_RANGES: [number, number, string][] = [
  [5, 5, "NY"], [6, 7, "PR"], [9, 9, "PR"],
  [10, 27, "MA"], [28, 29, "RI"], [30, 38, "NH"], [39, 49, "ME"], [50, 54, "VT"], [55, 55, "MA"], [56, 59, "VT"],
  [60, 69, "CT"], [70, 89, "NJ"],
  [100, 149, "NY"], [150, 196, "PA"], [197, 199, "DE"],
  [200, 200, "DC"], [201, 201, "VA"], [202, 205, "DC"], [206, 219, "MD"], [220, 246, "VA"], [247, 268, "WV"],
  [270, 289, "NC"], [290, 299, "SC"],
  [300, 319, "GA"], [320, 339, "FL"], [341, 349, "FL"], [350, 369, "AL"], [370, 385, "TN"], [386, 397, "MS"], [398, 399, "GA"],
  [400, 427, "KY"], [430, 459, "OH"], [460, 479, "IN"], [480, 499, "MI"],
  [500, 528, "IA"], [530, 549, "WI"], [550, 567, "MN"], [569, 569, "DC"], [570, 577, "SD"], [580, 588, "ND"], [590, 599, "MT"],
  [600, 629, "IL"], [630, 658, "MO"], [660, 679, "KS"], [680, 693, "NE"],
  [700, 714, "LA"], [716, 729, "AR"], [730, 732, "OK"], [733, 733, "TX"], [734, 749, "OK"], [750, 799, "TX"],
  [800, 816, "CO"], [820, 831, "WY"], [832, 838, "ID"], [840, 847, "UT"], [850, 865, "AZ"], [870, 884, "NM"], [885, 885, "TX"],
  [889, 898, "NV"],
  [900, 961, "CA"], [967, 968, "HI"], [969, 969, "GU"], [970, 979, "OR"], [980, 994, "WA"], [995, 999, "AK"],
];

function stateFromZip(raw: unknown): string | null {
  const m = String(raw || "").trim().match(/^(\d{5})(?:-\d{4})?$/);
  if (!m) return null;
  const zip3 = parseInt(m[1].slice(0, 3), 10);
  const hit = ZIP3_STATE_RANGES.find(([a, b]) => zip3 >= a && zip3 <= b);
  return hit ? hit[2] : null;
}

function normalizeCountry(raw: unknown): string | null {
  if (!raw) return null;
  const s = String(raw).trim();
  if (!s) return null;
  if (s.length === 2) return s.toUpperCase();
  const nl = s.toLowerCase();
  if (nl.includes("united states")) return "US";
  if (nl === "canada") return "CA";
  return null;
}

function normalizeCompany(raw: unknown): string {
  return String(raw || "").trim().toLowerCase();
}

function normalizeEmail(raw: unknown): string | null {
  const v = String(raw || "").trim().toLowerCase();
  return v || null;
}

// Location is a free-typed project address/city, not a structured field, so
// this is necessarily best-effort: try the whole string as a state/province
// first (e.g. "PA"), then each comma-separated segment from the end (e.g.
// "Toronto, Ontario" -> "Ontario", "Orlando, Florida" -> "Florida"), then any
// individual token. A city-only value ("Montreal", "Ottawa") or something
// non-geographic ("Unknown", "Carter County") intentionally returns no match
// rather than guessing -- ambiguous free text should fall through to being
// reported as unresolved, not silently assigned to the wrong firm.
function extractLocationTerritory(raw: unknown): { code: string; country: "US" | "CA" } | null {
  const text = String(raw || "").trim();
  if (!text) return null;

  function tryMatch(segment: string): { code: string; country: "US" | "CA" } | null {
    const s = segment.trim();
    if (!s) return null;
    if (s.length === 2) {
      const up = s.toUpperCase();
      if (US_STATE_CODES.has(up)) return { code: up, country: "US" };
      if (CA_PROVINCE_CODES.has(up)) return { code: up, country: "CA" };
    }
    const low = s.toLowerCase();
    if (US_STATE_NAMES[low]) return { code: US_STATE_NAMES[low], country: "US" };
    if (CA_PROVINCE_NAMES[low]) return { code: CA_PROVINCE_NAMES[low], country: "CA" };
    return null;
  }

  const whole = tryMatch(text);
  if (whole) return whole;

  const parts = text.split(",").map((p) => p.trim()).filter(Boolean).reverse();
  for (const part of parts) {
    const m = tryMatch(part);
    if (m) return m;
  }

  const tokens = text.split(/[\s,]+/).filter(Boolean);
  for (const tok of tokens) {
    const m = tryMatch(tok);
    if (m) return m;
  }
  return null;
}

async function getDataverseToken(): Promise<string> {
  const tokenUrl = `https://login.microsoftonline.com/${DATAVERSE_TENANT_ID}/oauth2/v2.0/token`;
  const body = new URLSearchParams({
    grant_type: "client_credentials",
    client_id: DATAVERSE_CLIENT_ID,
    client_secret: DATAVERSE_CLIENT_SECRET,
    scope: `${DATAVERSE_ORG_URL}/.default`,
  });
  const res = await fetch(tokenUrl, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body,
  });
  if (!res.ok) throw new Error(`Dataverse token request failed: ${res.status} ${await res.text()}`);
  const json = await res.json();
  return json.access_token as string;
}

async function fetchOnePage(url: string, token: string): Promise<{ rows: any[]; nextLink: string | null; status: number; bodyText?: string }> {
  const res = await fetch(url, {
    headers: {
      Authorization: `Bearer ${token}`,
      Accept: "application/json",
      "OData-MaxVersion": "4.0",
      "OData-Version": "4.0",
      Prefer: `odata.include-annotations="OData.Community.Display.V1.FormattedValue",odata.maxpagesize=${PAGE_SIZE}`,
    },
  });
  if (!res.ok) return { rows: [], nextLink: null, status: res.status, bodyText: await res.text() };
  const body = await res.json();
  return { rows: body.value || [], nextLink: body["@odata.nextLink"] || null, status: 200 };
}

// Follow Dynamics merges (0101). A merged record turns inactive in Dataverse with
// merged = true and masterid pointing at the record it was merged into; the
// deactivation sweep then marks it inactive here. For up to 50 inactive records
// not checked yet, ask Dataverse whether they were merged and, if so, re-point
// the portal's activities, deals, leads etc. to the master (apply_crm_merge).
// Never throws: a failure here must not fail the sync run.
async function followMerges(svc: any, token: string, kind: "account" | "contact"): Promise<Record<string, any>> {
  const table = kind === "account" ? "crm_accounts" : "crm_contacts";
  const entity = kind === "account" ? "accounts" : "contacts";
  const idField = kind === "account" ? "accountid" : "contactid";
  const out = { checked: 0, relinked: 0, masterMissing: 0, error: null as string | null };
  try {
    const { data: pending, error } = await svc.from(table)
      .select("external_id")
      .eq("is_active", false)
      .neq("source", "manual")
      .is("merge_checked_at", null)
      .limit(50);
    if (error) throw new Error(error.message);
    const ids = (pending || []).map((r: any) => r.external_id)
      .filter((id: string) => /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id || ""));
    if (!ids.length) return out;

    const filter = ids.map((id: string) => `${idField} eq ${id}`).join(" or ");
    const url = `${DATAVERSE_ORG_URL}/api/data/v9.2/${entity}?$select=${idField},merged,_masterid_value&$filter=${encodeURIComponent(filter)}`;
    const page = await fetchOnePage(url, token);
    if (page.status !== 200) throw new Error(`Dataverse ${entity} merge lookup failed: ${page.status} ${page.bodyText}`);
    const byId = new Map(page.rows.map((r: any) => [String(r[idField]).toLowerCase(), r]));

    for (const id of ids) {
      const r: any = byId.get(id.toLowerCase());
      // Not returned = deleted in Dynamics: nothing to follow, just mark it checked.
      const master = r && r.merged && r._masterid_value ? String(r._masterid_value) : null;
      const { data: result, error: rpcErr } = await svc.rpc("apply_crm_merge", { p_kind: kind, p_old: id, p_master: master });
      if (rpcErr) throw new Error(`apply_crm_merge ${id}: ${rpcErr.message}`);
      out.checked++;
      if (result === "relinked") out.relinked++;
      if (result === "master_missing") out.masterMissing++;
    }
  } catch (e) {
    out.error = e instanceof Error ? e.message : String(e);
    console.error(`followMerges(${kind})`, out.error);
  }
  return out;
}

// Only the first page of a fresh sync (no cursor yet) carries a $filter, since a
// nextLink already has whatever filter was used baked into it. Tries each URL in
// order (most restrictive first) and uses the first one Dataverse accepts -- e.g.
// if the guessed relationship/field names for the country filter are wrong, this
// falls back to "active records only" rather than silently pulling the entire
// (possibly huge) unfiltered table, which is the actual failure mode we hit.
async function fetchFirstPageLadder(
  levels: { level: string; url: string }[],
  token: string,
): Promise<{ rows: any[]; nextLink: string | null; filterLevel: string }> {
  let lastError: { status: number; bodyText?: string } | null = null;
  for (const { level, url } of levels) {
    const page = await fetchOnePage(url, token);
    if (page.status === 200) return { rows: page.rows, nextLink: page.nextLink, filterLevel: level };
    lastError = page;
  }
  throw new Error(`Dataverse request failed: ${lastError?.status} ${lastError?.bodyText}`);
}

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", ...corsHeaders },
  });
}

const ACCOUNTS_SELECT = [
  "accountid", "name", "address1_line1", "address1_city",
  "address1_stateorprovince", "address1_postalcode",
  "telephone1", "websiteurl", "customertypecode", "businesstypecode",
  "pvs_audacpartnertype", "accountclassificationcode",
  "_scp_countrylookup_value", "_parentaccountid_value", "modifiedon",
].join(",");

const CONTACTS_SELECT = ["contactid", "fullname", "emailaddress1", "_parentcustomerid_value", "modifiedon"].join(",");

const OPPORTUNITIES_SELECT = [
  "opportunityid", "name", "estimatedvalue", "actualvalue", "estimatedclosedate",
  "actualclosedate", "createdon", "statuscode", "statecode",
  "_pvs_involvedinstallerid_value", "_parentcontactid_value",
  "pvs_opportunitylocation", "_pvs_countrylookup_value",
  "pvs_opportunitytype", "pvs_opportunityorigincode", "rtn_verticalcode",
].join(",");

// BOM of a page of opportunities: one request per 40 ids. Reading the lines is
// best-effort -- if it fails (e.g. a missing privilege) the deals still sync,
// just without products, and the error is reported in the run's output.
async function fetchProductLines(oppIds: string[], token: string): Promise<{ lines: any[]; error: string | null }> {
  const lines: any[] = [];
  for (let i = 0; i < oppIds.length; i += 40) {
    const chunk = oppIds.slice(i, i + 40);
    const filter = chunk.map((id) => `_opportunityid_value eq ${id}`).join(" or ");
    let url: string | null = `${DATAVERSE_ORG_URL}/api/data/v9.2/opportunityproducts?$select=opportunityproductid,_opportunityid_value,quantity,productdescription&$expand=productid($select=productnumber,name)&$filter=${encodeURIComponent(filter)}`;
    while (url) {
      const page = await fetchOnePage(url, token);
      if (page.status !== 200) return { lines, error: `opportunityproducts ${page.status}: ${(page.bodyText || "").slice(0, 300)}` };
      lines.push(...page.rows);
      url = page.nextLink;
    }
  }
  return { lines, error: null };
}

// We only care about active US/Canada accounts (rep territories are US states).
// The Country entity's Web API relationship/attribute names aren't readable by this
// Application User (its security role lacks the metadata-read privilege, confirmed
// via a 403 on EntityDefinitions), so filtering by relationship path isn't available.
// Instead this filters directly on the raw lookup GUID (_scp_countrylookup_value),
// which needs no relationship traversal at all. The two GUIDs below were read
// directly off real account records (address1_stateorprovince eq 'CA' / 'Ontario')
// via a throwaway diagnostic function and confirmed against a live filtered query
// (582 accounts, 676 contacts) before being hardcoded here.
const COUNTRY_GUID_US = "45adf5cd-c846-e811-a9c6-000d3a254a9a";
const COUNTRY_GUID_CA = "c1abf5cd-c846-e811-a9c6-000d3a254a9a";

// PAG Canada covers the entire country -- not a per-province territory like
// the US states, so this is a flat country match rather than anything
// state-list-driven. Hardcoded rather than looked up by name for the same
// reason the COUNTRY_GUIDs above are: it's one known, essentially permanent
// mapping, confirmed directly against rep_firms (2026-09-16) rather than
// something worth a schema column for a single country.
const PAG_CANADA_FIRM_ID = "c1a84e17-3e17-4af0-8f8b-47c229e8fda1";

// Intellimix became the distributor on this date. Closed (Won/Lost) deals from
// before it belong to the previous distributor's era (see previousEra below): they
// aren't credited to any rep firm, aren't listed as skipped, and don't flag
// their contact as blocking (decided by Bart, 2026-11-04).
const DISTRIBUTOR_START = "2025-06-23";

const ACCOUNTS_URL_BASE = `${DATAVERSE_ORG_URL}/api/data/v9.2/accounts?$select=${ACCOUNTS_SELECT}`;
const ACCOUNTS_URL_LEVELS = [
  { level: "full", url: `${ACCOUNTS_URL_BASE}&$filter=statecode eq 0 and (_scp_countrylookup_value eq ${COUNTRY_GUID_US} or _scp_countrylookup_value eq ${COUNTRY_GUID_CA})` },
  { level: "active_only", url: `${ACCOUNTS_URL_BASE}&$filter=statecode eq 0` },
  { level: "none", url: ACCOUNTS_URL_BASE },
];

const CONTACTS_URL_BASE = `${DATAVERSE_ORG_URL}/api/data/v9.2/contacts?$select=${CONTACTS_SELECT}`;
const CONTACTS_URL_LEVELS = [
  { level: "full", url: `${CONTACTS_URL_BASE}&$filter=statecode eq 0 and (parentcustomerid_account/_scp_countrylookup_value eq ${COUNTRY_GUID_US} or parentcustomerid_account/_scp_countrylookup_value eq ${COUNTRY_GUID_CA})` },
  { level: "active_only", url: `${CONTACTS_URL_BASE}&$filter=statecode eq 0` },
  { level: "none", url: CONTACTS_URL_BASE },
];

// Opportunities carry their own Country Lookup field (a separate custom field
// from the one on Account -- _pvs_countrylookup_value here vs.
// _scp_countrylookup_value on accounts/contacts -- but pointing at the same
// underlying Country records, so the same two GUIDs apply). This is more
// accurate than deriving country from the customer account anyway: almost
// every opportunity is filed under Intellimix as the customer, which reflects
// the billing entity, not where the actual project is located.
// No status filter -- Won and Lost opportunities are pulled too (see the
// per-row status handling below), not just Open, since losing that outcome
// the moment a deal closes would throw away real information (win rate,
// actual vs. estimated value, which reps are actually closing).
const OPPORTUNITIES_URL_BASE = `${DATAVERSE_ORG_URL}/api/data/v9.2/opportunities?$select=${OPPORTUNITIES_SELECT}`;
const OPPORTUNITIES_URL_LEVELS = [
  { level: "full", url: `${OPPORTUNITIES_URL_BASE}&$filter=_pvs_countrylookup_value eq ${COUNTRY_GUID_US} or _pvs_countrylookup_value eq ${COUNTRY_GUID_CA}` },
  { level: "none", url: OPPORTUNITIES_URL_BASE },
];

// Leads (Read granted to the "Rep Portal Sync" role on 2026-11-05): only
// US/Canada leads created since Intellimix became distributor -- the ones
// AUDAC forwards to the rep firms and wants a follow-up on. A lead that later
// leaves that filter (country corrected) is caught by the sweep at the end of
// the leads phase.
const LEADS_SELECT = [
  "leadid", "fullname", "companyname", "emailaddress1", "telephone1", "mobilephone",
  "address1_city", "address1_stateorprovince", "address1_postalcode", "subject", "description",
  "leadsourcecode", "pvs_leadwebsource", "statecode", "statuscode", "createdon",
  "_scp_countrylookup_value", "_parentaccountid_value", "_parentcontactid_value",
].join(",");
const LEADS_URL_BASE = `${DATAVERSE_ORG_URL}/api/data/v9.2/leads?$select=${LEADS_SELECT}`;
const LEADS_URL_LEVELS = [
  { level: "full", url: `${LEADS_URL_BASE}&$filter=(_scp_countrylookup_value eq ${COUNTRY_GUID_US} or _scp_countrylookup_value eq ${COUNTRY_GUID_CA}) and createdon ge ${DISTRIBUTOR_START}T00:00:00Z` },
];

// Diagnostic-only counts, so the actual expected record counts can be checked before
// running a real sync. Dataverse's bare /$count sub-path doesn't support $filter at
// all in this org (confirmed: fails identically regardless of filter content) --
// uses ?$count=true on the base collection instead and reads @odata.count.
async function fetchFilteredCount(entity: "accounts" | "contacts" | "opportunities", filter: string | null, token: string): Promise<number | null> {
  const idField = entity === "contacts" ? "contactid" : entity === "opportunities" ? "opportunityid" : "accountid";
  const url = filter
    ? `${DATAVERSE_ORG_URL}/api/data/v9.2/${entity}?$select=${idField}&$count=true&$filter=${encodeURIComponent(filter)}`
    : `${DATAVERSE_ORG_URL}/api/data/v9.2/${entity}?$select=${idField}&$count=true`;
  const res = await fetch(url, {
    headers: { Authorization: `Bearer ${token}`, Accept: "application/json", "OData-MaxVersion": "4.0", "OData-Version": "4.0", Prefer: "odata.maxpagesize=1" },
  });
  if (!res.ok) return null;
  const body = await res.json();
  return body?.["@odata.count"] ?? null;
}

async function getCounts(): Promise<Record<string, any>> {
  const token = await getDataverseToken();
  const accFilter = `statecode eq 0 and (_scp_countrylookup_value eq ${COUNTRY_GUID_US} or _scp_countrylookup_value eq ${COUNTRY_GUID_CA})`;
  const conFilter = `statecode eq 0 and (parentcustomerid_account/_scp_countrylookup_value eq ${COUNTRY_GUID_US} or parentcustomerid_account/_scp_countrylookup_value eq ${COUNTRY_GUID_CA})`;
  const oppFilter = `_pvs_countrylookup_value eq ${COUNTRY_GUID_US} or _pvs_countrylookup_value eq ${COUNTRY_GUID_CA}`;
  const [accFull, accActive, accNone, conFull, conActive, conNone, oppUsCanada, oppNone] = await Promise.all([
    fetchFilteredCount("accounts", accFilter, token),
    fetchFilteredCount("accounts", "statecode eq 0", token),
    fetchFilteredCount("accounts", null, token),
    fetchFilteredCount("contacts", conFilter, token),
    fetchFilteredCount("contacts", "statecode eq 0", token),
    fetchFilteredCount("contacts", null, token),
    fetchFilteredCount("opportunities", oppFilter, token),
    fetchFilteredCount("opportunities", null, token),
  ]);
  return {
    accounts: { activeUsCanada: accFull, activeOnly: accActive, total: accNone },
    contacts: { activeUsCanada: conFull, activeOnly: conActive, total: conNone },
    opportunities: { usCanada: oppUsCanada, total: oppNone },
  };
}

type Phase = "accounts" | "contacts" | "opportunities" | "leads";

// One page of one phase -- the unit of work both the browser-driven loops and
// the server-side chained run (below) are built from. Returns the page result
// (done / nextCursor / counters) instead of an HTTP response.
// deno-lint-ignore no-explicit-any
async function runPage(svc: any, phase: Phase, cursor: string | null, syncStartedAt: string | null, updatedBy: string | null): Promise<Record<string, any>> {
    const token = await getDataverseToken();

    if (phase === "accounts") {
      let rows: any[], nextLink: string | null, filterLevel: string | null;
      if (cursor) {
        const page = await fetchOnePage(cursor, token);
        if (page.status !== 200) throw new Error(`Dataverse request failed: ${page.status} ${page.bodyText}`);
        rows = page.rows; nextLink = page.nextLink; filterLevel = null;
      } else {
        const first = await fetchFirstPageLadder(ACCOUNTS_URL_LEVELS, token);
        rows = first.rows; nextLink = first.nextLink; filterLevel = first.filterLevel;
      }

      const { data: firms } = await svc.from("rep_firms").select("id, states, crm_account_external_id").eq("status", "active");
      const firmsCache = firms || [];
      const firmIdByCrmAccountId = new Map<string, string>(
        firmsCache.filter((f: any) => f.crm_account_external_id).map((f: any) => [f.crm_account_external_id, f.id]),
      );
      // A handful of states are split between two firms by sub-region (e.g.
      // Western vs Eastern PA) rather than assigned whole to one -- both
      // firms list the state in their .states array, so plain matching can't
      // tell them apart. rep_firm_zip_ranges disambiguates those specific
      // state+firm pairs by zip3; only states that actually need it have any
      // rows here, so this is a no-op fallback everywhere else.
      const { data: zipRanges } = await svc.from("rep_firm_zip_ranges").select("rep_firm_id, state_code, zip3_start, zip3_end");
      const zipRangesByState = new Map<string, { repFirmId: string; start: number; end: number }[]>();
      for (const z of zipRanges || []) {
        const list = zipRangesByState.get(z.state_code) || [];
        list.push({ repFirmId: z.rep_firm_id, start: z.zip3_start, end: z.zip3_end });
        zipRangesByState.set(z.state_code, list);
      }
      function resolveFirmIdByState(stateCode: string | null, countryCode: string | null, zip: string | null): string | null {
        // PAG Canada covers the whole country, no province breakdown needed.
        if (countryCode === "CA") return PAG_CANADA_FIRM_ID;
        if (!stateCode || countryCode !== "US") return null;
        const ranges = zipRangesByState.get(stateCode);
        if (ranges) {
          const zip3 = zip && /^\d{3}/.test(zip) ? parseInt(zip.slice(0, 3), 10) : null;
          if (zip3 != null) {
            const match = ranges.find((r) => zip3 >= r.start && zip3 <= r.end);
            if (match) return match.repFirmId;
          }
          // Zip missing or outside every known range for a split state -- fall
          // through to whole-state matching below rather than guessing.
        }
        const firm = firmsCache.find((f: any) => Array.isArray(f.states) && f.states.includes(stateCode));
        return firm ? firm.id : null;
      }

      // A manager can manually correct one account's rep firm on the CRM
      // Data page -- rep_firm_overridden marks that so this sync leaves
      // rep_firm_id alone for that row instead of blindly recomputing it
      // from the parent account/state every time, which would otherwise
      // silently undo the correction (the same fix already applied to
      // crm_contacts in migration 0020).
      const accountIdsThisPage = rows.map((r: any) => r.accountid);
      let acctOverriddenById = new Map<string, { repFirmId: string | null }>();
      if (accountIdsThisPage.length) {
        const { data: existing } = await svc.from("crm_accounts").select("external_id, rep_firm_id").in("external_id", accountIdsThisPage).eq("rep_firm_overridden", true);
        acctOverriddenById = new Map((existing || []).map((a: any) => [a.external_id, { repFirmId: a.rep_firm_id }]));
      }

      // Rep firms are themselves Accounts under Intellimix -- an account whose
      // parentaccountid IS one of those rep-firm accounts is authoritatively that
      // firm's, no state-guessing needed. State matching is only a fallback for
      // accounts not under a rep firm parent (or whose parent isn't one we know).
      let matchedByParent = 0, matchedByState = 0, outOfTerritory = 0, noState = 0, preservedOverrides = 0;
      const upserts = rows
        .filter((r: any) => r.name)
        .map((r: any) => {
          const countryText = r["_scp_countrylookup_value@OData.Community.Display.V1.FormattedValue"] ?? null;
          const countryCode = normalizeCountry(countryText);
          // State field first; for a US account without one, the ZIP decides.
          const stateCode = normalizeState(r.address1_stateorprovince)
            || (countryCode === "US" ? stateFromZip(r.address1_postalcode) : null);
          const parentId = r._parentaccountid_value || null;

          const overridden = acctOverriddenById.get(r.accountid);
          let repFirmId: string | null;
          if (overridden) {
            repFirmId = overridden.repFirmId;
            preservedOverrides++;
          } else if (firmIdByCrmAccountId.has(r.accountid)) {
            // This account IS a rep firm's own identity record, not a dealer
            // under one -- so it's parented under Intellimix (or has no US
            // state at all), and neither parent-match nor state-match below
            // would ever resolve it to itself. Checked before both.
            repFirmId = firmIdByCrmAccountId.get(r.accountid)!;
            matchedByParent++;
          } else {
            repFirmId = parentId ? firmIdByCrmAccountId.get(parentId) ?? null : null;
            if (repFirmId) matchedByParent++;
            else {
              repFirmId = resolveFirmIdByState(stateCode, countryCode, r.address1_postalcode || null);
              if (repFirmId) matchedByState++;
              else if (stateCode && countryCode === "US") outOfTerritory++;
              else noState++;
            }
          }

          return {
            external_id: r.accountid,
            name: r.name,
            name_key: normalizeCompany(r.name),
            street: r.address1_line1 || null,
            city: r.address1_city || null,
            state_raw: r.address1_stateorprovince || null,
            state_code: stateCode,
            zip: r.address1_postalcode || null,
            country_code: countryCode,
            website: r.websiteurl || null,
            phone: r.telephone1 || null,
            relationship_type: r["customertypecode@OData.Community.Display.V1.FormattedValue"] ?? null,
            business_type: r["businesstypecode@OData.Community.Display.V1.FormattedValue"] ?? null,
            audac_partner_type: r["pvs_audacpartnertype@OData.Community.Display.V1.FormattedValue"] ?? null,
            classification: r["accountclassificationcode@OData.Community.Display.V1.FormattedValue"] ?? null,
            parent_account_external_id: parentId,
            rep_firm_id: repFirmId,
            rep_firm_overridden: !!overridden,
            is_active: true,
            last_synced_at: syncStartedAt || new Date().toISOString(),
            updated_by: updatedBy,
            updated_at: new Date().toISOString(),
          };
        });

      if (upserts.length) {
        const { error } = await svc.from("crm_accounts").upsert(upserts, { onConflict: "external_id" });
        if (error) throw new Error(`crm_accounts upsert failed: ${error.message}`);
      }

      // Last page of a run that's tracking itself (see syncStartedAt above) --
      // anything still marked active that this run didn't just re-confirm
      // (last_synced_at from a prior run, or never synced) is no longer in
      // Dataverse's active set, i.e. deactivated since the last sync. Manual
      // (non-Dataverse) rows are never touched by this.
      let deactivated = 0;
      let merges: Record<string, any> | null = null;
      if (!nextLink && syncStartedAt) {
        const { data: staleRows, error: sweepErr } = await svc.from("crm_accounts")
          .update({ is_active: false })
          .eq("is_active", true)
          .neq("source", "manual")
          .or(`last_synced_at.is.null,last_synced_at.lt.${syncStartedAt}`)
          .select("external_id");
        if (sweepErr) throw new Error(`crm_accounts deactivation sweep failed: ${sweepErr.message}`);
        deactivated = staleRows?.length || 0;
        merges = await followMerges(svc, token, "account");
      }

      return ({
        phase: "accounts",
        done: !nextLink,
        nextCursor: nextLink,
        processed: upserts.length,
        deactivated,
        merges,
        matched: matchedByParent + matchedByState,
        matchedByParent,
        matchedByState,
        outOfTerritory,
        noState,
        preservedOverrides,
        filterLevel,
      });
    } else if (phase === "contacts") {
      let rows: any[], nextLink: string | null, filterLevel: string | null;
      if (cursor) {
        const page = await fetchOnePage(cursor, token);
        if (page.status !== 200) throw new Error(`Dataverse request failed: ${page.status} ${page.bodyText}`);
        rows = page.rows; nextLink = page.nextLink; filterLevel = null;
      } else {
        const first = await fetchFirstPageLadder(CONTACTS_URL_LEVELS, token);
        rows = first.rows; nextLink = first.nextLink; filterLevel = first.filterLevel;
      }

      const parentIds = [...new Set(rows.map((r: any) => r._parentcustomerid_value).filter(Boolean))];
      let parentFirmById = new Map<string, string | null>();
      if (parentIds.length) {
        const { data: parents } = await svc.from("crm_accounts").select("external_id, rep_firm_id").in("external_id", parentIds);
        parentFirmById = new Map((parents || []).map((p: any) => [p.external_id, p.rep_firm_id]));
      }

      // A manager can manually correct one contact's rep firm on the Reps
      // page -- rep_firm_overridden marks that so this sync leaves rep_firm_id
      // alone for that row instead of blindly recomputing it from the parent
      // account every time, which would otherwise silently undo the correction.
      const contactIdsThisPage = rows.map((r: any) => r.contactid);
      let overriddenById = new Map<string, { repFirmId: string | null }>();
      if (contactIdsThisPage.length) {
        const { data: existing } = await svc.from("crm_contacts").select("external_id, rep_firm_id").in("external_id", contactIdsThisPage).eq("rep_firm_overridden", true);
        overriddenById = new Map((existing || []).map((c: any) => [c.external_id, { repFirmId: c.rep_firm_id }]));
      }

      let matchedToFirm = 0, preservedOverrides = 0;
      const upserts = rows
        .filter((r: any) => r.fullname || r.emailaddress1)
        .map((r: any) => {
          const parentId = r._parentcustomerid_value || null;
          const overridden = overriddenById.get(r.contactid);
          const repFirmId = overridden ? overridden.repFirmId : (parentId ? parentFirmById.get(parentId) ?? null : null);
          if (overridden) preservedOverrides++;
          if (repFirmId) matchedToFirm++;
          return {
            external_id: r.contactid,
            full_name: r.fullname || null,
            email: r.emailaddress1 || null,
            email_key: normalizeEmail(r.emailaddress1),
            parent_account_external_id: parentId,
            rep_firm_id: repFirmId,
            rep_firm_overridden: !!overridden,
            is_active: true,
            last_synced_at: syncStartedAt || new Date().toISOString(),
            updated_by: updatedBy,
            updated_at: new Date().toISOString(),
          };
        });

      if (upserts.length) {
        const { error } = await svc.from("crm_contacts").upsert(upserts, { onConflict: "external_id" });
        if (error) throw new Error(`crm_contacts upsert failed: ${error.message}`);
      }

      // Same deactivation sweep as accounts, see there for the reasoning.
      let deactivated = 0;
      let merges: Record<string, any> | null = null;
      if (!nextLink && syncStartedAt) {
        const { data: staleRows, error: sweepErr } = await svc.from("crm_contacts")
          .update({ is_active: false })
          .eq("is_active", true)
          .neq("source", "manual")
          .or(`last_synced_at.is.null,last_synced_at.lt.${syncStartedAt}`)
          .select("external_id");
        if (sweepErr) throw new Error(`crm_contacts deactivation sweep failed: ${sweepErr.message}`);
        deactivated = staleRows?.length || 0;
        merges = await followMerges(svc, token, "contact");
      }

      return ({
        phase: "contacts",
        done: !nextLink,
        nextCursor: nextLink,
        processed: upserts.length,
        deactivated,
        merges,
        matchedToFirm,
        preservedOverrides,
        filterLevel,
      });
    } else if (phase === "opportunities") {
      let rows: any[], nextLink: string | null, filterLevel: string | null;
      if (cursor) {
        const page = await fetchOnePage(cursor, token);
        if (page.status !== 200) throw new Error(`Dataverse request failed: ${page.status} ${page.bodyText}`);
        rows = page.rows; nextLink = page.nextLink; filterLevel = null;
      } else {
        const first = await fetchFirstPageLadder(OPPORTUNITIES_URL_LEVELS, token);
        rows = first.rows; nextLink = first.nextLink; filterLevel = first.filterLevel;
      }

      // Almost every opportunity is filed under Intellimix as the customer
      // account, which doesn't identify a rep firm -- see the resolution order
      // in the loop below. An opportunity that
      // resolves none of these has nowhere to go (unlike crm_contacts,
      // pipeline_entries.rep_firm_id is not-null) and is skipped -- its
      // Contact (if any) is flagged blocks_pipeline_sync so it's visible on
      // Accounts & Contacts without anyone needing to watch this sync's live output.
      const installerIds = [...new Set(rows.map((r: any) => r._pvs_involvedinstallerid_value).filter(Boolean))];
      let installerById = new Map<string, { name: string; repFirmId: string | null }>();
      if (installerIds.length) {
        const { data: accts } = await svc.from("crm_accounts").select("external_id, name, rep_firm_id").in("external_id", installerIds);
        installerById = new Map((accts || []).map((a: any) => [a.external_id, { name: a.name, repFirmId: a.rep_firm_id }]));
      }

      const contactIds = [...new Set(rows.map((r: any) => r._parentcontactid_value).filter(Boolean))];
      let contactById = new Map<string, { repFirmId: string | null }>();
      if (contactIds.length) {
        const { data: contacts } = await svc.from("crm_contacts").select("external_id, rep_firm_id").in("external_id", contactIds);
        contactById = new Map((contacts || []).map((c: any) => [c.external_id, { repFirmId: c.rep_firm_id }]));
      }

      const { data: firms } = await svc.from("rep_firms").select("id, states").eq("status", "active");
      const firmsCache = firms || [];

      // Dataverse's standard Opportunity statecode option set: 0 Open, 1 Won, 2 Lost.
      const STATUS_BY_STATECODE: Record<number, "Open" | "Won" | "Lost"> = { 0: "Open", 1: "Won", 2: "Lost" };
      const syncMonth = new Date().toISOString().slice(0, 7);
      let matchedByInstaller = 0, matchedByContactAccount = 0, matchedByCountry = 0, matchedByLocation = 0, skippedNoMatch = 0, historical = 0;
      let bomLines = 0;
      let bomError: string | null = null;
      let openCount = 0, wonCount = 0, lostCount = 0;
      const blockingContactIds = new Set<string>();
      const resolvedContactIds = new Set<string>();
      const upserts: any[] = [];
      const skipped: any[] = [];
      const historicalIds: string[] = [];
      const seenAt = new Date().toISOString();

      for (const r of rows) {
        const status = STATUS_BY_STATECODE[r.statecode] ?? null;
        // Previous-distributor era: closed before the start date -- or created
        // AND expected to close before it. The second test catches old deals
        // that were only closed administratively later (a Feb 2026 cleanup set
        // actualclosedate on 2021-2024 deals), without touching a deal created
        // just before the start that was genuinely won afterwards.
        const createdOn = String(r.createdon || "").slice(0, 10);
        const expectedOn = String(r.estimatedclosedate || "").slice(0, 10);
        const closedOn = String(r.actualclosedate || r.estimatedclosedate || "").slice(0, 10);
        const previousEra = (closedOn && closedOn < DISTRIBUTOR_START)
          || (createdOn && expectedOn && createdOn < DISTRIBUTOR_START && expectedOn < DISTRIBUTOR_START);
        if ((status === "Won" || status === "Lost") && previousEra) {
          historical++;
          historicalIds.push(r.opportunityid);
          continue;
        }

        const installerId = r._pvs_involvedinstallerid_value || null;
        const installer = installerId ? installerById.get(installerId) : undefined;
        const contactId = r._parentcontactid_value || null;
        const contactName = r["_parentcontactid_value@OData.Community.Display.V1.FormattedValue"] || null;

        // Rep firm, in order (2026-11-19): where the PROJECT is comes first --
        // the deal's Country Lookup (Canada = PAG Canada) or its Location --
        // then the dealer (Involved Installer), then the contact. A national
        // integrator such as AVI-SPL is tied to one firm by its HQ address,
        // and the contact on PVS Portal registrations is AVL's own person, so
        // neither says where the project is.
        let repFirmId: string | null = null;
        const territory = extractLocationTerritory(r.pvs_opportunitylocation);
        const contactFirmId = contactId ? (contactById.get(contactId)?.repFirmId || null) : null;
        // Split states (PA, NY, CA, NV) have two firms: then the dealer's or
        // the contact's firm decides when it is one of them, else the first.
        const candidates: any[] = !territory || territory.country === "CA" ? []
          : firmsCache.filter((f: any) => Array.isArray(f.states) && f.states.includes(territory.code));
        const locationFirm = !territory ? null
          : territory.country === "CA" ? { id: PAG_CANADA_FIRM_ID }
          : candidates.find((f: any) => f.id === installer?.repFirmId)
            || candidates.find((f: any) => f.id === contactFirmId)
            || candidates[0] || null;
        if (r._pvs_countrylookup_value === COUNTRY_GUID_CA) {
          // PAG Canada covers the whole country ("Canada", "Montreal",
          // "Toronto" never matched a province).
          repFirmId = PAG_CANADA_FIRM_ID;
          matchedByCountry++;
        } else if (territory) {
          // The project's state is known: that decides, even when no firm
          // covers it (then the deal is unassigned, not given to the dealer's firm).
          if (locationFirm) { repFirmId = locationFirm.id; matchedByLocation++; }
          else skippedNoMatch++;
        } else if (installer?.repFirmId) {
          repFirmId = installer.repFirmId;
          matchedByInstaller++;
        } else {
          const contact = contactId ? contactById.get(contactId) : undefined;
          if (contact?.repFirmId) {
            repFirmId = contact.repFirmId;
            matchedByContactAccount++;
          } else skippedNoMatch++;
        }

        // Tracks whether this opportunity's Contact record itself is the
        // reason a rep firm couldn't be found -- even if the location
        // fallback above saved this particular deal, the contact still
        // deserves the flag when it hasn't resolved anything, so it's fixed
        // before the next one that has no location to fall back on.
        if (contactId) {
          if (repFirmId) resolvedContactIds.add(contactId);
          else blockingContactIds.add(contactId);
        }

        if (!repFirmId) {
          skipped.push({
            crm_id: r.opportunityid,
            name: r.name || null,
            status,
            value_usd: r.estimatedvalue ?? null,
            created_date: r.createdon ? String(r.createdon).slice(0, 10) : null,
            expected_close_date: r.estimatedclosedate ? String(r.estimatedclosedate).slice(0, 10) : null,
            contact_external_id: contactId,
            contact_name: contactName,
            installer_external_id: installerId,
            installer_name: installer?.name || r["_pvs_involvedinstallerid_value@OData.Community.Display.V1.FormattedValue"] || null,
            location: r.pvs_opportunitylocation || null,
            last_seen_at: seenAt,
          });
          continue;
        }

        if (status === "Won") wonCount++;
        else if (status === "Lost") lostCount++;
        else openCount++;

        // An open deal is tagged with the month it was CREATED in CRM, not
        // whichever month a sync happens to run -- that makes reporting_month
        // a stable, one-row-per-opportunity assignment (re-syncing later
        // upserts the same row instead of leaving behind a stale snapshot
        // under every month someone happened to click Sync) and reads as
        // "how much pipeline did we generate in month X," which is the more
        // useful number than "how much is open as of right now." A closed
        // deal instead gets the month it actually closed in, so a win/loss
        // lands on the scorecard for when it really happened, not when it
        // was first opened.
        const reportingMonth = status === "Open"
          ? (r.createdon ? String(r.createdon).slice(0, 7) : syncMonth)
          : (r.actualclosedate ? String(r.actualclosedate).slice(0, 7) : syncMonth);

        upserts.push({
          rep_firm_id: repFirmId,
          reporting_month: reportingMonth,
          // The dealer. Not the contact: on PVS Portal registrations that is
          // AVL's own person (Jay Perry), which reps took for the company.
          account_name: installer?.name || r["_pvs_involvedinstallerid_value@OData.Community.Display.V1.FormattedValue"] || "Dealer not specified",
          account_external_id: installerId,
          project_name: r.name || null,
          location: r.pvs_opportunitylocation || null,
          opportunity_type: r["pvs_opportunitytype@OData.Community.Display.V1.FormattedValue"] ?? null,
          origin: r["pvs_opportunityorigincode@OData.Community.Display.V1.FormattedValue"] ?? null,
          vertical: r["rtn_verticalcode@OData.Community.Display.V1.FormattedValue"] ?? null,
          stage: r["statuscode@OData.Community.Display.V1.FormattedValue"] ?? null,
          status,
          value_usd: r.estimatedvalue ?? null,
          actual_value_usd: r.actualvalue ?? null,
          created_date: r.createdon ? String(r.createdon).slice(0, 10) : null,
          expected_close_date: r.estimatedclosedate ? String(r.estimatedclosedate).slice(0, 10) : null,
          actual_close_date: r.actualclosedate ? String(r.actualclosedate).slice(0, 10) : null,
          crm_id: r.opportunityid,
          contact_external_id: contactId,
          contact_name: contactName,
          last_synced_at: syncStartedAt || seenAt,
        });
      }

      // Skipped deals are kept (not silently dropped) so the manager can see
      // which ones are missing and why; a deal that resolves now leaves the list.
      if (skipped.length) {
        const { error } = await svc.from("crm_skipped_opportunities").upsert(skipped, { onConflict: "crm_id" });
        if (error) throw new Error(`crm_skipped_opportunities upsert failed: ${error.message}`);
      }
      if (upserts.length) {
        await svc.from("crm_skipped_opportunities").delete().in("crm_id", upserts.map((u) => u.crm_id));
      }
      // Previous-distributor-era deals: out of both lists.
      if (historicalIds.length) {
        await svc.from("crm_skipped_opportunities").delete().in("crm_id", historicalIds);
        await svc.from("pipeline_entries").delete().in("crm_id", historicalIds);
      }
      // After the last page of a logged full run, anything not seen in it is
      // gone from Dynamics (or out of scope) and no longer "skipped".
      if (!nextLink && syncStartedAt) {
        await svc.from("crm_skipped_opportunities").delete().lt("last_seen_at", syncStartedAt);
      }

      if (upserts.length) {
        // crm_id alone -- not (crm_id, reporting_month) -- so a deal that
        // transitions from Open to Won/Lost (which moves it from its created
        // month to its closed month) updates its one existing row instead of
        // leaving a stale duplicate behind under the old month.
        const { error } = await svc.from("pipeline_entries").upsert(upserts, { onConflict: "crm_id" });
        if (error) throw new Error(`pipeline_entries upsert failed: ${error.message}`);

        // BOM: replace this page's product lines, then recalculate the dealer value.
        const oppIds = upserts.map((u) => u.crm_id);
        const { lines, error: bomErr } = await fetchProductLines(oppIds, token);
        if (bomErr) {
          bomError = bomErr;
        } else {
          const rowsBom = lines.map((l: any) => ({
            line_id: l.opportunityproductid,
            crm_id: l._opportunityid_value,
            product_number: l.productid?.productnumber || null,
            product_name: l.productid?.name || l.productdescription || null,
            quantity: Number(l.quantity || 0),
            synced_at: seenAt,
          }));
          if (rowsBom.length) {
            const { error: e1 } = await svc.from("pipeline_entry_products").upsert(rowsBom, { onConflict: "line_id" });
            if (e1) throw new Error(`pipeline_entry_products upsert failed: ${e1.message}`);
          }
          // Lines removed from a deal in Dynamics.
          const { error: e2 } = await svc.from("pipeline_entry_products").delete().in("crm_id", oppIds).lt("synced_at", seenAt);
          if (e2) throw new Error(`pipeline_entry_products cleanup failed: ${e2.message}`);
          bomLines += rowsBom.length;
          const { error: e3 } = await svc.rpc("refresh_dealer_values", { p_crm_ids: oppIds });
          if (e3) throw new Error(`refresh_dealer_values failed: ${e3.message}`);
        }
      }

      // Last page of a logged full run: a synced deal this run didn't see is
      // gone from Dynamics (deleted, e.g. a duplicate, or moved out of
      // US/Canada) and must stop counting in the portal's pipeline. Only
      // CRM-synced rows (crm_id set) -- CSV-imported pipeline is never touched.
      let removedFromDynamics = 0;
      if (!nextLink && syncStartedAt) {
        const { data: gone, error: sweepErr } = await svc.from("pipeline_entries")
          .delete()
          .not("crm_id", "is", null)
          .or(`last_synced_at.is.null,last_synced_at.lt.${syncStartedAt}`)
          .select("crm_id");
        if (sweepErr) throw new Error(`pipeline_entries cleanup failed: ${sweepErr.message}`);
        removedFromDynamics = gone?.length || 0;
      }

      // A contact seen on at least one unresolved deal this page stays
      // flagged even if it also resolved a different deal -- there's still
      // real pipeline data being lost for the one that didn't resolve.
      for (const id of blockingContactIds) resolvedContactIds.delete(id);
      if (blockingContactIds.size) {
        await svc.from("crm_contacts").update({ blocks_pipeline_sync: true }).in("external_id", [...blockingContactIds]);
      }
      if (resolvedContactIds.size) {
        await svc.from("crm_contacts").update({ blocks_pipeline_sync: false }).in("external_id", [...resolvedContactIds]);
      }

      return ({
        phase: "opportunities",
        done: !nextLink,
        nextCursor: nextLink,
        processed: upserts.length,
        matchedByInstaller,
        matchedByContactAccount,
        matchedByCountry,
        matchedByLocation,
        skippedNoMatch,
        historical,
        removedFromDynamics,
        openCount,
        wonCount,
        lostCount,
        bomLines,
        bomError,
        filterLevel,
      });
    } else {
      // Leads: the lead's Parent Account is who AUDAC forwarded it to (the
      // "Forward Lead" e-mail template names it). When that is a rep firm's
      // own account, the lead belongs to that firm. Otherwise (Intellimix,
      // or nothing, e.g. trade-show lists) the territory decides: Canada ->
      // PAG Canada, else state (or ZIP) with the split-state ZIP ranges. The
      // parent account is NOT resolved through crm_accounts.rep_firm_id: the
      // Canadian Intellimix account sits under PAG Canada there, which sent
      // US web leads to PAG. Which leads a rep is asked to follow up on is
      // decided in SQL (crm_lead_route). Never deleted here: follow-ups
      // live in lead_followups.
      let rows: any[], nextLink: string | null, filterLevel: string | null;
      if (cursor) {
        const page = await fetchOnePage(cursor, token);
        if (page.status !== 200) throw new Error(`Dataverse request failed: ${page.status} ${page.bodyText}`);
        rows = page.rows; nextLink = page.nextLink; filterLevel = null;
      } else {
        const first = await fetchFirstPageLadder(LEADS_URL_LEVELS, token);
        rows = first.rows; nextLink = first.nextLink; filterLevel = first.filterLevel;
      }

      const { data: firms } = await svc.from("rep_firms").select("id, states, crm_account_external_id").eq("status", "active");
      const firmsCache = firms || [];
      const firmByOwnAccount = new Map<string, string>(
        firmsCache.filter((f: any) => f.crm_account_external_id).map((f: any) => [f.crm_account_external_id, f.id]),
      );
      const { data: zipRanges } = await svc.from("rep_firm_zip_ranges").select("rep_firm_id, state_code, zip3_start, zip3_end");
      function firmForState(stateCode: string | null, zip: string | null): string | null {
        if (!stateCode) return null;
        const ranges = (zipRanges || []).filter((z: any) => z.state_code === stateCode);
        const zip3 = zip && /^\d{3}/.test(zip) ? parseInt(zip.slice(0, 3), 10) : null;
        if (ranges.length && zip3 != null) {
          const m = ranges.find((z: any) => zip3 >= z.zip3_start && zip3 <= z.zip3_end);
          if (m) return m.rep_firm_id;
        }
        const f = firmsCache.find((x: any) => Array.isArray(x.states) && x.states.includes(stateCode));
        return f ? f.id : null;
      }

      let matched = 0, unassigned = 0;
      const now = new Date().toISOString();
      // One lead row. The country comes from the lead's own country GUID:
      // US or Canada are routed as before; any other country (a lead whose
      // country was corrected in Dynamics, see the sweep below) belongs to no
      // rep firm and gets no US state. otherIso resolves such a GUID to its
      // ISO code (null when unknown -- never guessed as US).
      const toRow = (r: any, otherIso: (guid: string | null) => string | null) => {
        const countryGuid: string | null = r._scp_countrylookup_value || null;
        const isCanada = countryGuid === COUNTRY_GUID_CA;
        const isUs = countryGuid === COUNTRY_GUID_US;
        const countryCode = isCanada ? "CA" : isUs ? "US" : otherIso(countryGuid);
        const zip = r.address1_postalcode || null;
        const stateCode = isUs ? (normalizeState(r.address1_stateorprovince) || stateFromZip(zip)) : null;
        const repFirmId = !(isUs || isCanada) ? null
          : (r._parentaccountid_value && firmByOwnAccount.get(r._parentaccountid_value))
            || (isCanada ? PAG_CANADA_FIRM_ID : firmForState(stateCode, zip));
        if (repFirmId) matched++; else unassigned++;
        const fmt = (k: string) => r[`${k}@OData.Community.Display.V1.FormattedValue`] ?? null;
        return {
          external_id: r.leadid,
          full_name: r.fullname || null,
          company: r.companyname || null,
          email: r.emailaddress1 || null,
          phone: r.telephone1 || r.mobilephone || null,
          city: r.address1_city || null,
          state_raw: r.address1_stateorprovince || null,
          state_code: stateCode,
          zip,
          country_code: countryCode,
          subject: r.subject || null,
          description: r.description ? String(r.description).slice(0, 2000) : null,
          source: fmt("leadsourcecode"),
          web_source: fmt("pvs_leadwebsource"),
          crm_status: fmt("statecode"),
          crm_status_reason: fmt("statuscode"),
          created_on: r.createdon || null,
          parent_account_external_id: r._parentaccountid_value || null,
          parent_contact_external_id: r._parentcontactid_value || null,
          rep_firm_id: repFirmId || null,
          last_synced_at: syncStartedAt || now,
        };
      };
      // The main fetch only holds US/Canada leads, so otherIso is never needed.
      const upserts = rows.map((r: any) => toRow(r, () => null));
      if (upserts.length) {
        const { error } = await svc.from("crm_leads").upsert(upserts, { onConflict: "external_id" });
        if (error) throw new Error(`crm_leads upsert failed: ${error.message}`);
      }

      // Last page of a logged full run: a lead synced before that this run
      // didn't see has left the US/Canada filter -- in practice its country
      // was corrected in Dynamics (e.g. a German company first filed as US).
      // Re-read exactly those leads from Dynamics (read-only) and rewrite them
      // with their real country, which takes them away from the rep firm.
      // Leads Dynamics no longer returns (deleted) are left as they are and
      // only counted. Never deleted here: follow-ups live in lead_followups.
      let movedOut = 0, notInDynamics = 0, sweepError: string | null = null;
      if (!nextLink && syncStartedAt) {
        const { data: unseen, error: unseenErr } = await svc.from("crm_leads")
          .select("external_id, country_code")
          .or(`last_synced_at.is.null,last_synced_at.lt.${syncStartedAt}`)
          .limit(500);
        if (unseenErr) throw new Error(`crm_leads unseen lookup failed: ${unseenErr.message}`);
        const unseenIds: string[] = (unseen || []).map((u: any) => u.external_id);
        // A country code set by hand earlier is kept when the lookup gives none.
        const knownCc = new Map<string, string | null>((unseen || []).map((u: any) => [u.external_id, u.country_code]));
        const found: any[] = [];
        for (let i = 0; i < unseenIds.length && !sweepError; i += 50) {
          const filter = unseenIds.slice(i, i + 50).map((id) => `leadid eq ${id}`).join(" or ");
          let url: string | null = `${LEADS_URL_BASE}&$filter=${encodeURIComponent(filter)}`;
          while (url) {
            const page = await fetchOnePage(url, token);
            if (page.status !== 200) { sweepError = `leads ${page.status}: ${(page.bodyText || "").slice(0, 300)}`; break; }
            found.push(...page.rows);
            url = page.nextLink;
          }
        }
        if (!sweepError) {
          notInDynamics = unseenIds.length - found.length;
          // ISO codes of the countries these leads moved to. Best-effort: if the
          // sync role can't read the Country table, the code stays null.
          const isoByGuid = new Map<string, string | null>();
          for (const r of found) {
            const g = r._scp_countrylookup_value;
            if (!g || g === COUNTRY_GUID_US || g === COUNTRY_GUID_CA || isoByGuid.has(g)) continue;
            let iso: string | null = null;
            const res = await fetch(`${DATAVERSE_ORG_URL}/api/data/v9.2/scp_countries(${g})?$select=scp_iso`, {
              headers: { Authorization: `Bearer ${token}`, Accept: "application/json", "OData-MaxVersion": "4.0", "OData-Version": "4.0" },
            });
            if (res.ok) {
              const code = String((await res.json())?.scp_iso || "").trim().toUpperCase();
              if (/^[A-Z]{2}$/.test(code)) iso = code;
            } else {
              await res.body?.cancel();
            }
            isoByGuid.set(g, iso || normalizeCountry(r["_scp_countrylookup_value@OData.Community.Display.V1.FormattedValue"]));
          }
          const [pageMatched, pageUnassigned] = [matched, unassigned];
          const sweepRows = found.map((r: any) => toRow(r, (g) => (g ? isoByGuid.get(g) ?? null : null)));
          [matched, unassigned] = [pageMatched, pageUnassigned];
          for (const x of sweepRows as any[]) {
            const prev = knownCc.get(x.external_id);
            if (!x.country_code && prev && prev !== "US" && prev !== "CA") x.country_code = prev;
          }
          movedOut = sweepRows.filter((x: any) => x.country_code !== "US" && x.country_code !== "CA").length;
          if (sweepRows.length) {
            const { error } = await svc.from("crm_leads").upsert(sweepRows, { onConflict: "external_id" });
            if (error) throw new Error(`crm_leads sweep upsert failed: ${error.message}`);
          }
        }
      }
      return ({ phase: "leads", done: !nextLink, nextCursor: nextLink, processed: upserts.length, matched, unassigned, movedOut, notInDynamics, sweepError, filterLevel });
    }
}

// ---------------------------------------------------------------------------
// Server-side chained runs (nightly schedule + "Sync now" buttons).
//
// A full sync is ~20 pages across three phases; each page must run in its own
// invocation (per-call CPU budget, see the header). So a run is a chain: every
// hop processes one page in the background (EdgeRuntime.waitUntil), records
// progress in sync_runs, then POSTs the next hop to this same function. Hops
// and the pg_cron trigger authenticate with a shared secret that lives only in
// Supabase Vault (read via the service-role-only crm_sync_secret() RPC) --
// never in code or env. People still authenticate with a manager session.
// verify_jwt stays ON for this function: secret-only callers also send the
// project's public anon JWT so the gateway lets them through, and the secret
// check below is what actually authorizes them.
// ---------------------------------------------------------------------------
declare const EdgeRuntime: { waitUntil(p: Promise<unknown>): void };
const SELF_URL = `${SUPABASE_URL}/functions/v1/dataverse-sync`;
const ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY") || "";
const RUN_STALE_MS = 30 * 60 * 1000;
const NEXT_PHASE: Record<Phase, Phase | null> = { accounts: "contacts", contacts: "opportunities", opportunities: "leads", leads: null };

let cachedSecret: string | null = null;
// deno-lint-ignore no-explicit-any
async function getSyncSecret(svc: any): Promise<string | null> {
  if (cachedSecret) return cachedSecret;
  const { data, error } = await svc.rpc("crm_sync_secret");
  if (error || !data) return null;
  cachedSecret = String(data);
  return cachedSecret;
}
function safeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

// deno-lint-ignore no-explicit-any
async function callHop(svc: any, hop: Record<string, unknown>): Promise<void> {
  const secret = await getSyncSecret(svc);
  if (!secret) throw new Error("Sync secret missing from Vault");
  const res = await fetch(SELF_URL, {
    method: "POST",
    headers: { "Content-Type": "application/json", "x-sync-secret": secret, Authorization: `Bearer ${ANON_KEY}`, apikey: ANON_KEY },
    body: JSON.stringify({ chain: true, ...hop }),
  });
  if (!res.ok) throw new Error(`Next sync step failed to start: ${res.status} ${await res.text()}`);
}

// deno-lint-ignore no-explicit-any
async function startRun(svc: any, trigger: "scheduled" | "manual", startedBy: string | null): Promise<{ runId: string; alreadyRunning: boolean }> {
  const { data: running } = await svc.from("sync_runs").select("id, updated_at").eq("status", "running").order("started_at", { ascending: false }).limit(1);
  const current = running?.[0];
  if (current) {
    if (Date.now() - new Date(current.updated_at).getTime() < RUN_STALE_MS) return { runId: current.id, alreadyRunning: true };
    const now = new Date().toISOString();
    await svc.from("sync_runs").update({ status: "error", error: "Stopped responding (no progress for 30 minutes)", finished_at: now, updated_at: now }).eq("id", current.id);
  }
  const startedAt = new Date().toISOString();
  const { data, error } = await svc.from("sync_runs")
    .insert({ trigger, started_by: startedBy, started_at: startedAt, updated_at: startedAt, status: "running", phase: "accounts", pages: 0, summary: {} })
    .select("id").single();
  if (error) throw new Error(`Could not start sync run: ${error.message}`);
  EdgeRuntime.waitUntil(callHop(svc, { runId: data.id, phase: "accounts", cursor: null, syncStartedAt: startedAt, updatedBy: startedBy })
    .catch((e) => failRun(svc, data.id, e)));
  return { runId: data.id, alreadyRunning: false };
}

// deno-lint-ignore no-explicit-any
async function failRun(svc: any, runId: string, err: unknown) {
  const now = new Date().toISOString();
  await svc.from("sync_runs").update({ status: "error", error: String((err as Error)?.message || err).slice(0, 2000), finished_at: now, updated_at: now }).eq("id", runId);
}

// Adds this page's numeric counters into the run summary, per phase.
// deno-lint-ignore no-explicit-any
function mergeSummary(summary: Record<string, any>, phase: Phase, result: Record<string, any>) {
  const cur = summary[phase] || {};
  for (const [k, v] of Object.entries(result)) {
    if (typeof v === "number") cur[k] = (cur[k] || 0) + v;
  }
  if (result.filterLevel) cur.filterLevel = result.filterLevel;
  if (result.sweepError) cur.sweepError = result.sweepError;
  // Merges followed on the phase's last page (0101).
  if (result.merges) {
    cur.mergesChecked = (cur.mergesChecked || 0) + (result.merges.checked || 0);
    cur.mergesRelinked = (cur.mergesRelinked || 0) + (result.merges.relinked || 0);
    cur.mergesMasterMissing = (cur.mergesMasterMissing || 0) + (result.merges.masterMissing || 0);
    if (result.merges.error) cur.mergeError = result.merges.error;
  }
  summary[phase] = cur;
  return summary;
}

// deno-lint-ignore no-explicit-any
async function runHop(svc: any, hop: { runId: string; phase: Phase; cursor: string | null; syncStartedAt: string; updatedBy: string | null }) {
  try {
    const { data: run } = await svc.from("sync_runs").select("status, summary, pages").eq("id", hop.runId).single();
    if (!run || run.status !== "running") return; // run was stopped or marked dead meanwhile
    const result = await runPage(svc, hop.phase, hop.cursor, hop.syncStartedAt, hop.updatedBy);
    const summary = mergeSummary(run.summary || {}, hop.phase, result);
    const nextPhase = result.done ? NEXT_PHASE[hop.phase] : hop.phase;
    const now = new Date().toISOString();
    if (nextPhase) {
      await svc.from("sync_runs").update({ summary, pages: (run.pages || 0) + 1, phase: nextPhase, updated_at: now }).eq("id", hop.runId);
      await callHop(svc, { runId: hop.runId, phase: nextPhase, cursor: result.done ? null : result.nextCursor, syncStartedAt: hop.syncStartedAt, updatedBy: hop.updatedBy });
    } else {
      const { count } = await svc.from("crm_contacts").select("external_id", { count: "exact", head: true }).eq("blocks_pipeline_sync", true);
      summary.blockingContacts = count ?? null;
      await svc.from("sync_runs").update({ summary, pages: (run.pages || 0) + 1, phase: "done", status: "ok", finished_at: now, updated_at: now }).eq("id", hop.runId);
    }
  } catch (err) {
    await failRun(svc, hop.runId, err);
  }
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  try {
    const svc = createClient(SUPABASE_URL, SERVICE_ROLE_KEY);

    // deno-lint-ignore no-explicit-any
    let payload: any = {};
    try {
      payload = await req.json();
    } catch {
      // no body -> start accounts phase from the beginning
    }

    // Who's calling: the scheduler / a chained hop (shared secret, checked
    // first -- their Authorization is just the public anon JWT the gateway
    // needs), or a person (must hold a manager session).
    const secretHeader = req.headers.get("x-sync-secret") || "";
    let managerId: string | null = null;
    let viaSecret = false;
    if (secretHeader) {
      const expected = await getSyncSecret(svc);
      if (!expected || !safeEqual(secretHeader, expected)) return jsonResponse({ error: "Invalid sync secret" }, 401);
      viaSecret = true;
    } else {
      const jwt = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
      if (!jwt) return jsonResponse({ error: "Missing Authorization header" }, 401);
      const { data: userData, error: userErr } = await svc.auth.getUser(jwt);
      if (userErr || !userData?.user) return jsonResponse({ error: "Invalid session" }, 401);
      const { data: profile } = await svc.from("profiles").select("role").eq("id", userData.user.id).maybeSingle();
      if (!profile || profile.role !== "manager") return jsonResponse({ error: "Manager role required" }, 403);
      managerId = userData.user.id;
    }

    // Chained full runs.
    if (payload.chain) {
      if (payload.runId) {
        if (!viaSecret) return jsonResponse({ error: "Sync steps can only be started by the sync itself" }, 403);
        const phase: Phase = payload.phase === "contacts" ? "contacts" : payload.phase === "opportunities" ? "opportunities" : payload.phase === "leads" ? "leads" : "accounts";
        EdgeRuntime.waitUntil(runHop(svc, { runId: String(payload.runId), phase, cursor: payload.cursor || null, syncStartedAt: String(payload.syncStartedAt), updatedBy: payload.updatedBy || null }));
        return jsonResponse({ accepted: true }, 202);
      }
      const run = await startRun(svc, viaSecret ? "scheduled" : "manual", managerId);
      return jsonResponse(run, run.alreadyRunning ? 200 : 202);
    }

    // Classic one-page calls (browser-driven loops): managers only.
    if (!managerId) return jsonResponse({ error: "Manager role required" }, 403);

    if (payload.phase === "count") {
      return jsonResponse(await getCounts());
    }

    const phase: Phase = payload.phase === "contacts" ? "contacts" : payload.phase === "opportunities" ? "opportunities" : payload.phase === "leads" ? "leads" : "accounts";
    const cursor = payload.cursor || null;
    // The same value the caller sends on every page of one logical sync run
    // (set once, before the first request) -- lets the final page tell "every
    // active account/contact just re-confirmed by this run" from "hasn't been
    // seen by any run since before this one started," i.e. deactivated in
    // Dataverse since the last sync. Left undefined by an older/other caller,
    // the sweep simply doesn't run rather than guessing -- never deactivating
    // anything on a false assumption.
    const syncStartedAt = payload.syncStartedAt || null;
    return jsonResponse(await runPage(svc, phase, cursor, syncStartedAt, managerId));
  } catch (err) {
    return jsonResponse({ error: String((err as Error)?.message || err) }, 500);
  }
});
