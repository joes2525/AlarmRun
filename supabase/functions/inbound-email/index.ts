// inbound-email: a staff member forwards a work order to <sender code>@<receiving domain> (e.g. saau@xxxx.resend.app).
// Resend calls this function (webhook, event "email.received"). We read the email (and any PDF) with Claude,
// match or create the property, add a to_book job, and email the sender a summary.
// Secrets (Supabase → Edge Functions → Secrets): RESEND_API_KEY, RESEND_WEBHOOK_SECRET (whsec_…), ANTHROPIC_API_KEY,
//   optional EMAIL_FROM_ADDRESS, ANTHROPIC_MODEL. Deploy with "Verify JWT" OFF (Resend can't send a Supabase login).
import { createClient } from "jsr:@supabase/supabase-js@2";
import { decodeBase64, encodeBase64 } from "jsr:@std/encoding@1/base64";

const FROM_ADDRESS = Deno.env.get("EMAIL_FROM_ADDRESS") ?? "onboarding@resend.dev";
const MODEL = Deno.env.get("ANTHROPIC_MODEL") ?? "claude-haiku-5-5";
const APP_URL = "https://joes2525.github.io/AlarmRun/";
const JOB_TYPES = ["work_order", "callout", "install", "upgrade", "annual", "pre_tenancy", "sale"];
const TYPE_LABEL: Record<string, string> = { work_order: "Work order", callout: "Breakdown", install: "Install", upgrade: "Upgrade",
  annual: "Annual", pre_tenancy: "Lease", sale: "Sale" };

const ok = (msg: string) => new Response(msg, { status: 200 });
const emailOf = (s = "") => (s.match(/<([^>]+)>/)?.[1] ?? s).trim().toLowerCase();

// Resend signs webhooks with Svix: HMAC-SHA256 of "id.timestamp.body" with the base64 part of whsec_…
async function verified(req: Request, body: string) {
  const secret = Deno.env.get("RESEND_WEBHOOK_SECRET");
  if (!secret) return true;                                   // not set yet – accept (test only)
  const id = req.headers.get("svix-id"), ts = req.headers.get("svix-timestamp"), sigs = req.headers.get("svix-signature");
  if (!id || !ts || !sigs || Math.abs(Date.now() / 1000 - Number(ts)) > 600) return false;
  const key = await crypto.subtle.importKey("raw", decodeBase64(secret.replace(/^whsec_/, "")), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = encodeBase64(new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`${id}.${ts}.${body}`))));
  return sigs.split(" ").some(s => s.split(",")[1] === mac);
}

const resend = (path: string, init: RequestInit = {}) => fetch("https://api.resend.com" + path,
  { ...init, headers: { Authorization: `Bearer ${Deno.env.get("RESEND_API_KEY")}`, "Content-Type": "application/json", ...(init.headers || {}) } });

// ---------- read the email with Claude ----------
const FIELDS = {
  unit: "unit/flat number only, e.g. '3' for 3/12 Smith St, else empty", street_number: "e.g. '12'", street_name: "e.g. 'Smith St'",
  suburb: "suburb, e.g. 'Annerley'", postcode: "4 digits if given", agency_name: "real estate agency / client that sent the work order",
  property_manager: "property manager's name", owner_name: "property owner/landlord name if given",
  agency_email: "the agency's email address (accounts/admin/PM), not ours", agency_phone: "the agency's phone",
  tenant_name: "tenant name(s)", tenant_phone: "main tenant mobile/phone", tenant_email: "main tenant email",
  lease_start: "lease start date as YYYY-MM-DD", lease_end: "lease end / expiry date as YYYY-MM-DD",
  vacate_date: "date the tenant is vacating / moving out as YYYY-MM-DD",
  job_type: `one of ${JOB_TYPES.join(", ")} – faulty/beeping/false alarm = callout, new alarms/compliance upgrade = upgrade, otherwise work_order`,
  problem: "the work requested, one short sentence", urgency: "urgent or normal", agent_reference: "work order / job number from the agent",
  access: "keys / access / pets / times to attend", summary: "2–3 line plain summary for the office",
};
async function readEmail(subject: string, text: string, pdfs: { name: string; b64: string }[]) {
  const content: unknown[] = pdfs.slice(0, 3).map(p => ({ type: "document", source: { type: "base64", media_type: "application/pdf", data: p.b64 } }));
  content.push({ type: "text", text: `A smoke alarm company received this forwarded work order email. Extract the details with the tool. ` +
    `Ignore the staff member's own forwarding signature. Use empty strings for anything not given – never guess.\n\nSubject: ${subject}\n\n${text.slice(0, 15000)}` });
  const res = await fetch("https://api.anthropic.com/v1/messages", {
    method: "POST",
    headers: { "x-api-key": Deno.env.get("ANTHROPIC_API_KEY")!, "anthropic-version": "2023-06-01", "content-type": "application/json" },
    body: JSON.stringify({ model: MODEL, max_tokens: 1000, tool_choice: { type: "tool", name: "work_order" },
      tools: [{ name: "work_order", description: "Details of the work order",
        input_schema: { type: "object", properties: Object.fromEntries(Object.entries(FIELDS).map(([k, d]) => [k, { type: "string", description: d }])),
          required: Object.keys(FIELDS) } }],
      messages: [{ role: "user", content }] }),
  });
  if (!res.ok) throw new Error(`AI ${res.status}: ${(await res.text()).slice(0, 300)}`);
  const out = await res.json();
  const x = out.content?.find((c: { type: string }) => c.type === "tool_use")?.input ?? {};
  for (const k of Object.keys(FIELDS)) {   // the AI sometimes says "" / none / n/a for blanks
    const v = String(x[k] ?? "").trim().replace(/^["'`\s]+|["'`\s]+$/g, "");
    x[k] = /^(none|n\/?a|null|unknown|not (given|provided|stated)|-+)$/i.test(v) ? "" : v;
  }
  x.unit = x.unit.replace(/^(unit|flat|apt|apartment)\s*/i, "");
  if (!JOB_TYPES.includes(x.job_type)) x.job_type = "work_order";
  return x as Record<string, string>;
}

// ---------- main ----------
Deno.serve(async req => {
  const raw = await req.text();
  if (!(await verified(req, raw))) return new Response("bad signature", { status: 401 });
  const evt = JSON.parse(raw || "{}");
  if (evt.type !== "email.received") return ok("ignored event");
  const d = evt.data ?? {}, emailId = d.email_id ?? d.id;
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? Deno.env.get("SUPABASE_SECRET_KEY")!);

  const from = emailOf(d.from), toList: string[] = (Array.isArray(d.to) ? d.to : [d.to]).map(emailOf);
  if (from === emailOf(FROM_ADDRESS)) return ok("own email");                  // never answer ourselves

  // which company: the part before @ is its sender code
  const codes = toList.map(t => t.split("@")[0]);
  const { data: cos } = await db.from("companies").select("id,name,sender_name,sender_code,reply_to_email").not("sender_code", "is", null);
  const co = (cos ?? []).find(c => codes.includes(String(c.sender_code).toLowerCase()));
  const log = { resend_id: emailId, company_id: co?.id ?? null, from_email: from, to_email: toList.join(", "), subject: d.subject ?? "" };
  const { data: row, error: dup } = await db.from("inbound_emails").insert(log).select("id").single();
  if (dup) return ok("already processed");
  const done = (status: string, detail: string, extra: Record<string, unknown> = {}) =>
    db.from("inbound_emails").update({ status, detail, ...extra }).eq("id", row.id);

  if (!co) { await done("ignored", "No company with that sender code"); return ok("no company"); }
  // only the company's own active staff may send work orders in (anyone else is ignored, no reply)
  const { data: staff } = await db.from("inspectors").select("name").eq("company_id", co.id).eq("active", true).ilike("email", from).limit(1);
  if (!staff?.length) { await done("ignored", "Sender is not an active staff member"); return ok("not staff"); }

  try {
    // full email + attachments
    const r = await resend(`/emails/receiving/${emailId}?html_format=cid`);
    const full = await r.json();
    if (!r.ok) throw new Error(`Resend wouldn't give the email (${r.status}: ${full?.message ?? full?.name ?? ""}) – the RESEND_API_KEY may be "sending access" only; it needs Full access`);
    const text = full.text || String(full.html ?? "").replace(/<style[\s\S]*?<\/style>/gi, "").replace(/<[^>]+>/g, " ").replace(/\s+/g, " ") || "";
    const pdfs: { name: string; b64: string }[] = [];
    const atts = (await (await resend(`/emails/receiving/${emailId}/attachments`)).json())?.data ?? [];
    for (const a of atts) {
      if (!/pdf/i.test(a.content_type ?? a.filename ?? "") || !a.download_url) continue;
      const buf = new Uint8Array(await (await fetch(a.download_url)).arrayBuffer());
      if (buf.length < 5_000_000) pdfs.push({ name: a.filename, b64: encodeBase64(buf) });
    }
    await db.from("inbound_emails").update({ body: text.slice(0, 20000) }).eq("id", row.id);
    if (!text.trim() && !pdfs.length) throw new Error("The email was empty");

    const x = await readEmail(d.subject ?? "", text, pdfs);
    if (!x.street_name) throw new Error("Couldn't find a property address in the email");
    const street = (x.unit ? `${x.unit}/` : "") + `${x.street_number} ${x.street_name}`.trim();

    const changes: Ch[] = [];   // what was added/updated, for the reply
    // agency / client
    let clientId: string | null = null, clientName = x.agency_name;
    if (x.agency_name) {
      const { data: cl } = await db.from("clients").select("id,name").eq("company_id", co.id).ilike("name", `%${x.agency_name.replace(/[%_,]/g, " ")}%`).limit(2);
      if (cl?.length === 1) { clientId = cl[0].id; clientName = cl[0].name; }
      else if (!cl?.length) {   // new agency – add it
        const nc = await db.from("clients").insert({ company_id: co.id, name: x.agency_name, type: "agency",
          billing_email: x.agency_email || null, phone: x.agency_phone || null,
          notes: "Added from an emailed work order – please check the details." }).select("id,name").single();
        if (!nc.error) { clientId = nc.data.id; clientName = nc.data.name; changes.push({ f: "Client (new)", b: "", a: `${nc.data.name}${x.agency_email ? " · " + x.agency_email : ""}${x.agency_phone ? " · " + x.agency_phone : ""}` }); }
      }
    }

    // property: same suburb + street number + first word of the street name (+ unit)
    const word = x.street_name.split(/\s+/)[0].replace(/[%_,]/g, "");
    let q = db.from("properties").select("id,address_line,suburb,client_id,active,owner_name").eq("company_id", co.id)
      .ilike("address_line", `%${x.street_number}%${word}%`);
    if (x.suburb) q = q.ilike("suburb", x.suburb.trim());
    let { data: props } = await q.limit(20);
    props = (props ?? []).filter(p => {
      const a = p.address_line.toLowerCase().replace(/\s+/g, " ");
      const num = new RegExp(`(^|[/\\s])${x.street_number.toLowerCase()}\\s`);
      if (!num.test(a + " ")) return false;
      return x.unit ? a.startsWith(`${x.unit.toLowerCase()}/`) || a.includes(`unit ${x.unit.toLowerCase()} `) : !/^\S+\//.test(a);
    });
    if (props.length > 1 && clientId) props = props.filter(p => p.client_id === clientId).length ? props.filter(p => p.client_id === clientId) : props;
    if (props.length > 1) props = props.filter(p => p.active).length ? props.filter(p => p.active) : props;

    let prop = props[0], newProp = false;
    if (!prop) {   // not on file – add it
      const ins = await db.from("properties").insert({ company_id: co.id, client_id: clientId, address_line: street,
        suburb: x.suburb.toUpperCase() || null, postcode: x.postcode || null, owner_name: x.owner_name || null,
        notes: "Added from an emailed work order – please check the details." }).select("id,address_line,suburb").single();
      if (ins.error) throw new Error("Couldn't add the property: " + ins.error.message);
      prop = ins.data; newProp = true;
    }

    if (!newProp) {   // fill gaps on an existing property
      const up: Record<string, unknown> = {};
      if (!prop.client_id && clientId) { up.client_id = clientId; changes.push({ f: "Property client", b: "", a: clientName }); }
      if (!prop.owner_name && x.owner_name) { up.owner_name = x.owner_name; changes.push({ f: "Owner", b: "", a: x.owner_name }); }
      if (Object.keys(up).length) await db.from("properties").update(up).eq("id", prop.id);
    } else changes.push({ f: "Property (new)", b: "", a: `${prop.address_line}, ${prop.suburb ?? ""}` });
    changes.push(...await syncTenant(db, co.id, prop.id, x));

    const notes = [
      `${x.urgency === "urgent" ? "URGENT – " : ""}${x.problem || "Work order"}`,
      x.agent_reference && `Agent ref: ${x.agent_reference}`,
      x.property_manager && `PM: ${x.property_manager}`,
      (x.tenant_name || x.tenant_phone || x.tenant_email) && `Tenant: ${[x.tenant_name, x.tenant_phone, x.tenant_email].filter(Boolean).join(" · ")}`,
      x.access && `Access: ${x.access}`,
      `(from email: ${d.subject ?? ""})`,
    ].filter(Boolean).join("\n");
    const job = await db.from("jobs").insert({ company_id: co.id, property_id: prop.id, job_type: x.job_type, status: "to_book", notes })
      .select("id").single();
    if (job.error) throw new Error("Couldn't add the job: " + job.error.message);

    const address = `${prop.address_line}, ${prop.suburb ?? ""}`.trim();
    const multi = props.length > 1 ? `\n⚠ ${props.length} properties matched – I used the first. Check it's the right one.` : "";
    await done("added", `${TYPE_LABEL[x.job_type]} at ${address}${newProp ? " (new property)" : ""}`,
      { extracted: { ...x, changes }, job_id: job.data.id, property_id: prop.id, new_property: newProp });

    const rows: [string, string][] = [
      ["Property", address + (newProp ? "  (NEW)" : "")], ["Client", clientName || "(not found – set it on the property)"],
      ["Job type", TYPE_LABEL[x.job_type] + (x.urgency === "urgent" ? " – URGENT" : "")], ["Work", x.problem || "–"],
      ["Agent ref", x.agent_reference || "–"], ["Tenant", [x.tenant_name, x.tenant_phone, x.tenant_email].filter(Boolean).join(" · ") || "–"],
      ["Access", x.access || "–"]];
    const fixes = [`Wrong property, job type or not needed – Book → Ready to book, tick it, Cancel. Then open the right property and Log job.`,
      ...(newProp ? ["If the new property is a mistake, open it and set it to inactive."] : []),
      "Tenant, lease dates, client or owner wrong – fix them on the property page (Admin → Clients for a new client)."];
    const name = staff[0].name?.split(" ")[0] ?? "";
    await sendReply(co, from, d.subject,
      `Hi ${name},\n\nYour work order has been added to AlarmRun (Book → Ready to book).\n\n` +
      rows.map(([k, v]) => `  ${(k + ":").padEnd(11)} ${v}`).join("\n") + (multi ? "\n" + multi : "") +
      (changes.length ? "\n\nChanges made (before → after):\n" + changes.map(c => `  ${c.warn ? "⚠ " : ""}${c.f}: ${c.b || "–"} → ${c.a}`).join("\n") : "\n\nNo other details changed.") +
      `\n\nSummary: ${x.summary}\n\nTo change anything:\n` + fixes.map(f => "  • " + f).join("\n") + `\n\n${APP_URL}\n\n– AlarmRun (automatic reply)`,
      `<div style="font-family:Arial,sans-serif;font-size:14px;color:#102a43;max-width:640px">
<p>Hi ${h(name)},</p><p>Your work order has been added to AlarmRun – it's in <b>Book → Ready to book</b>.</p>
<table style="${TBL}">${rows.map(([k, v]) => `<tr><td style="${TD}width:110px;color:#627d98">${h(k)}</td><td style="${TD}">${h(v)}</td></tr>`).join("")}</table>
${multi ? `<p style="color:#c0392b">${h(multi.trim())}</p>` : ""}
<h3 style="margin:20px 0 6px;font-size:15px">Changes made</h3>
${changes.length ? `<table style="${TBL}"><tr style="background:#f0f4f8"><th style="${TD}text-align:left">What</th><th style="${TD}text-align:left">Before</th><th style="${TD}text-align:left">After</th></tr>
${changes.map(c => `<tr${c.warn ? ' style="background:#fdecea"' : ""}><td style="${TD}">${c.warn ? "⚠ " : ""}${h(c.f)}</td><td style="${TD}color:#829ab1">${h(c.b) || "–"}</td><td style="${TD}${c.warn ? "" : "color:#1e7e34;font-weight:bold"}">${h(c.a)}</td></tr>`).join("")}</table>`
        : `<p style="color:#627d98">No other details changed.</p>`}
<p style="margin-top:16px"><b>Summary:</b> ${h(x.summary)}</p>
<p><b>To change anything:</b></p><ul>${fixes.map(f => `<li>${h(f)}</li>`).join("")}</ul>
<p><a href="${APP_URL}" style="color:#2f6fed">Open AlarmRun</a></p><p style="color:#829ab1;font-size:12px">AlarmRun – automatic reply</p></div>`);
    return ok("added");
  } catch (e) {
    const why = e instanceof Error ? e.message : String(e);
    await done("failed", why);
    await sendReply(co, from, d.subject, `Sorry – the work order you forwarded couldn't be added automatically.

Reason: ${why}

Please add it by hand: Properties → find the address → Log job.
${APP_URL}

– AlarmRun (automatic reply)`);
    return ok("failed");
  }
});

type Ch = { f: string; b: string; a: string; warn?: boolean };   // one change: what, before, after
const h = (v: unknown) => String(v ?? "").replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]!));
const TBL = "border-collapse:collapse;width:100%;border:1px solid #d9e2ec", TD = "border:1px solid #d9e2ec;padding:6px 8px;";
async function sendReply(co: { name: string; sender_name: string | null; reply_to_email: string | null }, to: string, subject: string, text: string, html?: string) {
  await resend("/emails", { method: "POST", body: JSON.stringify({
    from: `AlarmRun – ${co.sender_name || co.name} <${FROM_ADDRESS}>`, to: [to],
    subject: `Re: ${subject ?? "work order"}`, text, ...(html ? { html } : {}), ...(co.reply_to_email ? { reply_to: co.reply_to_email } : {}) }) });
}

// ---------- tenant: add, fill in or update the current tenancy ----------
const isDate = (v: string) => /^\d{4}-\d{2}-\d{2}$/.test(v) && !isNaN(Date.parse(v));
const words = (v = "") => new Set(v.toLowerCase().replace(/[^a-z\s]/g, " ").split(/\s+/).filter(w => w.length > 2 && !["and", "the", "mrs", "miss"].includes(w)));
const sameDigits = (a = "", b = "") => a.replace(/\D/g, "").slice(-9) === b.replace(/\D/g, "").slice(-9);
// deno-lint-ignore no-explicit-any
async function syncTenant(db: any, companyId: string, propertyId: string, x: Record<string, string>): Promise<Ch[]> {
  const out: Ch[] = [];
  const dates: Record<string, string> = {};
  for (const k of ["lease_start", "lease_end", "vacate_date"]) if (isDate(x[k])) dates[k] = x[k];
  if (!x.tenant_name && !x.tenant_phone && !x.tenant_email && !Object.keys(dates).length) return out;
  const { data: list } = await db.from("tenancies").select("id,tenant_names,mobile,email,extra_phones,extra_emails,lease_start,lease_end,vacate_date,property_manager")
    .eq("property_id", propertyId).order("lease_start", { ascending: false, nullsFirst: false }).order("created_at", { ascending: false }).limit(1);
  const t = list?.[0];
  const nw = words(x.tenant_name), ow = words(t?.tenant_names);
  const same = !t || !x.tenant_name || !t.tenant_names || [...nw].some(w => ow.has(w));
  const label: Record<string, string> = { lease_start: "Lease start", lease_end: "Lease end", vacate_date: "Vacate date" };

  if (!t || (!same && dates.lease_start)) {   // no tenancy yet, or a new tenant with a new lease
    if (!x.tenant_name) return out;
    const ins = await db.from("tenancies").insert({ company_id: companyId, property_id: propertyId, tenant_names: x.tenant_name,
      mobile: x.tenant_phone || null, email: x.tenant_email || null, property_manager: x.property_manager || null, ...dates });
    if (ins.error) return [{ f: "Tenant", b: "", a: `Couldn't add: ${ins.error.message}`, warn: true }];
    if (t && !t.vacate_date) {   // previous tenant moved out the day before
      const d = new Date(dates.lease_start); d.setDate(d.getDate() - 1);
      await db.from("tenancies").update({ vacate_date: d.toISOString().slice(0, 10) }).eq("id", t.id);
      out.push({ f: "Previous tenant vacate date", b: `${t.tenant_names}: –`, a: d.toISOString().slice(0, 10) });
    }
    out.push({ f: "Tenant (new)", b: t?.tenant_names ?? "", a: [x.tenant_name, x.tenant_phone, x.tenant_email].filter(Boolean).join(" · ") });
    for (const k of Object.keys(dates)) out.push({ f: label[k], b: "", a: dates[k] });
    return out;
  }
  if (!same) {   // different name but no new lease date – don't guess, flag it
    out.push({ f: "Tenant – NOT changed", b: t.tenant_names, a: `Email says ${x.tenant_name}. If they've moved in, add them on the property page.`, warn: true });
    return out;
  }
  const up: Record<string, unknown> = {};
  if (x.tenant_name && !t.tenant_names) { up.tenant_names = x.tenant_name; out.push({ f: "Tenant name", b: "", a: x.tenant_name }); }
  if (x.tenant_phone && !sameDigits(x.tenant_phone, t.mobile ?? "") && !(t.extra_phones ?? []).some((p: string) => sameDigits(p, x.tenant_phone))) {
    if (!t.mobile) up.mobile = x.tenant_phone; else up.extra_phones = [...(t.extra_phones ?? []), x.tenant_phone];
    out.push({ f: t.mobile ? "Tenant phone (extra)" : "Tenant phone", b: t.mobile ?? "", a: t.mobile ? `${t.mobile} + ${x.tenant_phone}` : x.tenant_phone });
  }
  const em = x.tenant_email.toLowerCase();
  if (em && em !== (t.email ?? "").toLowerCase() && !(t.extra_emails ?? []).map((e: string) => e.toLowerCase()).includes(em)) {
    if (!t.email) up.email = x.tenant_email; else up.extra_emails = [...(t.extra_emails ?? []), x.tenant_email];
    out.push({ f: t.email ? "Tenant email (extra)" : "Tenant email", b: t.email ?? "", a: t.email ? `${t.email} + ${x.tenant_email}` : x.tenant_email });
  }
  for (const k of Object.keys(dates)) if (dates[k] !== t[k]) { up[k] = dates[k]; out.push({ f: label[k], b: t[k] ?? "", a: dates[k] }); }
  if (x.property_manager && !t.property_manager) up.property_manager = x.property_manager;
  if (Object.keys(up).length) {
    const r = await db.from("tenancies").update(up).eq("id", t.id);
    if (r.error) return [{ f: "Tenant", b: "", a: `Couldn't update: ${r.error.message}`, warn: true }];
  }
  return out;
}
