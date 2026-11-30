// AlarmRun inspector app: today's run → inspect alarms → complete & issue certificate.
const sb = supabase.createClient(window.SUPABASE_URL, window.SUPABASE_KEY);
const $ = s => document.querySelector(s);
const esc = s => String(s ?? '').replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
const msg = t => { $('#msg').textContent = t || ''; if (t) scrollTo(0, 0); };
const show = id => ['login', 'home', 'run', 'job'].forEach(s => $('#' + s).hidden = s !== id);
const iso = d => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
const niceDate = d => new Date(d + 'T00:00').toLocaleDateString('en-AU', { weekday: 'long', day: 'numeric', month: 'short' });
const store = { get: k => { try { return localStorage.getItem(k); } catch { return null; } }, set: (k, v) => { try { localStorage.setItem(k, v); } catch {} } };

let inspectorName = '', areaOf = {};
let companyId = null, inspectorId = null, day = iso(new Date()), job = null;
// opened from the office Completed page (tech.html?job=…): edit one job, changes are logged
const officeJob = new URLSearchParams(location.search).get('job');

// ---------- start-up ----------
async function start() {
  const { data: { session } } = await sb.auth.getSession();
  if (!session) return show('login');
  // my staff row (permissions), everyone who inspects and the areas, in one round trip
  const [{ data: mine0, error }, { data: ins }, { data: areas }] = await Promise.all([
    sb.from('inspectors').select('id,name,perms,company_id,user_id').eq('user_id', session.user.id).eq('active', true).limit(1),
    sb.from('inspectors').select('id,name').eq('active', true).contains('perms', ['inspect']).order('name'),
    sb.from('suburb_areas').select('suburb,area')]);
  const me = (mine0 || []).find(r => r.user_id === session.user.id) || mine0?.[0];
  if (error || !me) return msg(error?.message || 'Your login is not linked to a company yet – ask the office for an invite');
  companyId = me.company_id;
  const p = me.perms || [], office = p.includes('office') || p.includes('owner');
  if (office) {     // office staff can view any inspector's run
    const pick = $('#asInspector'), list = ins || [];
    const def = [store.get('asInspector'), p.includes('inspect') ? me.id : null].find(id => list.some(i => i.id === id)) || list[0]?.id;
    pick.innerHTML = list.map(i => `<option value="${i.id}">Viewing as: ${esc(i.name)}</option>`).join('');
    pick.value = def; pick.hidden = false; inspectorId = def; inspectorName = list.find(i => i.id === def)?.name || '';
    pick.onchange = () => { inspectorId = pick.value; inspectorName = list.find(i => i.id === inspectorId)?.name || ''; store.set('asInspector', inspectorId); loadHome(); };
  } else if (p.includes('inspect')) { inspectorId = me.id; inspectorName = me.name; }
  else return msg('Your login doesn\'t include inspections – ask the office');
  (areas || []).forEach(a => areaOf[a.suburb] = a.area);
  if (officeJob) return openJob(officeJob, false);
  loadHome();
}

// ---------- home ----------
async function loadHome() {
  show('home'); msg('');
  const t = iso(new Date()), end = new Date(); end.setDate(end.getDate() + 21);
  const h = new Date().getHours();
  $('#hello').textContent = `${h < 12 ? 'Good morning' : h < 17 ? 'Good afternoon' : 'Good evening'}${inspectorName ? ', ' + inspectorName : ''}`;
  $('#today').textContent = new Date().toLocaleDateString('en-AU', { weekday: 'long', day: 'numeric', month: 'long' });
  const { data, error } = await sb.from('jobs').select('id,status,scheduled_start,route_order,properties(address_line,suburb,postcode)')
    .eq('inspector_id', inspectorId).gte('scheduled_start', t + 'T00:00').lte('scheduled_start', iso(end) + 'T23:59')
    .in('status', ['booked', 'in_progress', 'completed', 'no_access']).order('scheduled_start').order('route_order', { nullsFirst: false });
  if (error) return msg(error.message);
  const todays = data.filter(j => j.scheduled_start.slice(0, 10) === t);
  const done = todays.filter(j => ['completed', 'no_access'].includes(j.status)).length;
  const next = todays.find(j => ['booked', 'in_progress'].includes(j.status));
  const days = {};
  data.filter(j => j.scheduled_start.slice(0, 10) > t && ['booked', 'in_progress'].includes(j.status))
    .forEach(j => (days[j.scheduled_start.slice(0, 10)] ??= []).push(j));
  const areas = js => [...new Set(js.map(j => areaOf[(j.properties?.suburb || '').trim().toUpperCase()] || j.properties?.suburb))].slice(0, 3).join(', ');
  const p = next?.properties || {};
  $('#homeBody').innerHTML = `
    <div class="card"><div class="muted">Today</div>
      ${todays.length ? `<div class="big">${todays.length - done} <span style="font-size:16px;font-weight:400">to go of ${todays.length}</span></div>
        <div class="bar"><i style="width:${Math.round(done / todays.length * 100)}%"></i></div>
        <div class="muted">${esc(areas(todays))}</div>
        <button class="primary" data-day="${t}" style="margin-top:10px">${done ? 'Continue' : 'Start'} today's run</button>`
      : '<p>No inspections booked today. Enjoy! 🙂</p>'}
    </div>
    ${next ? `<div class="card"><div class="muted">Next job</div><h3>${esc(p.address_line)}</h3><div class="muted">${esc(p.suburb)} ${esc(p.postcode)}</div>
      <div class="row"><button data-job="${next.id}">Open job</button>
        <a href="https://www.google.com/maps/dir/?api=1&destination=${encodeURIComponent(`${p.address_line}, ${p.suburb} QLD ${p.postcode || ''}`)}" target="_blank"><button style="width:100%">🧭 Navigate</button></a></div></div>` : ''}
    <h3 style="margin:16px 2px 8px">Coming up</h3>
    ${Object.keys(days).length ? Object.entries(days).map(([d, js]) => `<div class="card day" data-day="${d}">
        <div><b>${new Date(d + 'T00:00').toLocaleDateString('en-AU', { weekday: 'long', day: 'numeric', month: 'short' })}</b><div class="muted">${esc(areas(js))}</div></div>
        <div class="count">${js.length}</div></div>`).join('')
      : '<div class="card muted">Nothing else booked in the next 3 weeks yet.</div>'}`;
}
$('#homeBody').onclick = e => {
  const j = e.target.closest('[data-job]'); if (j) return openJob(j.dataset.job);
  const d = e.target.closest('[data-day]'); if (d) { day = d.dataset.day; loadRun(); }
};
$('#toHome').onclick = () => loadHome();

// ---------- today's run ----------
async function loadRun() {
  show('run'); msg('');
  $('#dayLabel').textContent = day === iso(new Date()) ? 'Today' : niceDate(day);
  const { data, error } = await sb.from('jobs')
    .select('id,job_type,status,route_order,notes,approved_at,property_id,properties(id,address_line,suburb,postcode,access_notes,key_number,clients(name))')
    .eq('inspector_id', inspectorId).gte('scheduled_start', day + 'T00:00').lte('scheduled_start', day + 'T23:59')
    .in('status', ['booked', 'in_progress', 'completed', 'no_access']).order('route_order', { nullsFirst: false });
  if (error) return msg(error.message);
  const label = { callout: 'Breakdown', annual: 'Annual', pre_tenancy: 'Lease', sale: 'Sale', install: 'Install', work_order: 'Work order', upgrade: 'Upgrade' };
  const left = data.filter(j => ['booked', 'in_progress'].includes(j.status)).length;
  $('#jobs').innerHTML = `<p class="muted">${data.length} jobs · ${left} to do</p>` + (data.map((j, i) => {
    const p = j.properties || {}, done = !['booked', 'in_progress'].includes(j.status);
    return `<div class="card ${done ? 'done' : ''}" data-job="${j.id}">
      <h3><span class="num">${i + 1}</span>${esc(p.address_line)}</h3>
      <div class="muted">${esc(p.suburb)} ${esc(p.postcode)} · ${esc(p.clients?.name)}
        <span class="tag">${label[j.job_type] || esc(j.job_type)}</span>${done ? `<span class="tag">${j.status === 'completed' ? (j.approved_at ? '✓ approved' : '✓ done – tap to edit') : (j.approved_at ? 'no access' : 'no access – tap to edit')}</span>` : ''}</div>
      ${j.notes ? `<div style="margin-top:6px">${esc(j.notes)}</div>` : ''}
      ${p.key_number ? `<div style="margin-top:4px">🔑 Key ${esc(p.key_number)}</div>` : ''}
      ${p.access_notes ? `<div class="muted" style="margin-top:4px">${esc(p.access_notes)}</div>` : ''}
    </div>`;
  }).join('') || '<div class="card">No jobs booked for this day.</div>');
  runJobs = data; reordering = false; $('#reorder').textContent = '↕ Reorder';
}

// ---------- reorder ----------
let runJobs = [], reordering = false, movedId = null;
$('#reorder').onclick = async () => {
  if (!reordering) { reordering = true; movedId = null; $('#reorder').textContent = '✓ Save order'; return drawReorder(); }
  const todo = runJobs.filter(j => ['booked', 'in_progress'].includes(j.status)), done = runJobs.length - todo.length;
  $('#reorder').disabled = true;
  const res = await Promise.all(todo.map((j, i) => sb.from('jobs').update({ route_order: done + i + 1 }).eq('id', j.id)));
  $('#reorder').disabled = false; reordering = false; $('#reorder').textContent = '↕ Reorder';
  msg(res.find(r => r.error)?.error.message || ''); loadRun();
};
function drawReorder() {
  const todo = runJobs.filter(j => ['booked', 'in_progress'].includes(j.status));
  $('#jobs').innerHTML = '<p class="muted">Move jobs up or down, then tap Save order.</p>' + todo.map((j, i) => `<div class="card day${j.id === movedId ? ' moved' : ''}">
    <div><b>${i + 1}. ${esc(j.properties?.address_line)}</b><div class="muted">${esc(j.properties?.suburb)}</div></div>
    <div style="display:flex;gap:6px"><button data-mv="${i}" data-d="-1" ${i ? '' : 'disabled'}>▲</button><button data-mv="${i}" data-d="1" ${i < todo.length - 1 ? '' : 'disabled'}>▼</button></div></div>`).join('');
}
$('#jobs').addEventListener('click', e => {
  const b = e.target.closest('[data-mv]'); if (!b || !reordering) return;
  e.stopPropagation();
  const todo = runJobs.filter(j => ['booked', 'in_progress'].includes(j.status)), rest = runJobs.filter(j => !todo.includes(j));
  const i = +b.dataset.mv, k = i + +b.dataset.d;
  [todo[i], todo[k]] = [todo[k], todo[i]];
  movedId = todo[k].id; runJobs = [...rest, ...todo]; drawReorder();
  document.querySelector('#jobs .moved')?.scrollIntoView({ block: 'nearest', behavior: 'smooth' });
}, true);

$('#jobs').onclick = e => { const c = e.target.closest('[data-job]'); if (c) openJob(c.dataset.job); };
const shiftDay = n => { const d = new Date(day + 'T00:00'); d.setDate(d.getDate() + n); day = iso(d); loadRun(); };
$('#prevDay').onclick = () => shiftDay(-1);
$('#nextDay').onclick = () => shiftDay(1);

// ---------- one job ----------
// colour of each action button when picked: serviced green, replaced/moved blue, missing yellow, damaged/expired red
const actColour = a => /servic/i.test(a) ? 'act-g' : /replac|mov/i.test(a) ? 'act-b' : /missing/i.test(a) ? 'act-y' : /damag|expir/i.test(a) ? 'act-r' : '';
let lists = null;   // locations, device types, actions, quotes (from the Prices page)
async function loadLists() {
  if (lists) return;
  const { data } = await sb.from('price_items').select('kind,name').eq('active', true).order('sort');
  lists = { location: [], device_type: [], action: [], quote: [], replace_reason: [], extra: [] };
  (data || []).forEach(r => lists[r.kind]?.push(r.name));
}
const opts = (arr, sel, blank) => (blank ? `<option value="">${blank}</option>` : '') + arr.map(x => `<option${x === sel ? ' selected' : ''}>${esc(x)}</option>`).join('');
const today = () => iso(new Date());
// shrink phone photos (~3–5 MB) to ~200–300 KB before upload; falls back to the original if the browser can't read it
const shrink = (file, max = 1600) => new Promise(res => { const img = new Image();
  img.onerror = () => res(file);
  img.onload = () => { const k = Math.min(1, max / Math.max(img.width, img.height));
    const c = document.createElement('canvas'); c.width = Math.round(img.width * k); c.height = Math.round(img.height * k);
    c.getContext('2d').drawImage(img, 0, 0, c.width, c.height); URL.revokeObjectURL(img.src);
    c.toBlob(b => res(b || file), 'image/jpeg', 0.8); };
  img.src = URL.createObjectURL(file); });
const upload = async (file, name) => {
  msg('Uploading photo…');
  file = await shrink(file);
  const path = `${companyId}/${job.id}/${name}-${Date.now()}.jpg`;
  const { error } = await sb.storage.from('photos').upload(path, file, { contentType: 'image/jpeg' });
  msg(error ? 'Photo upload failed: ' + error.message : '');
  return error ? null : path;
};

async function openJob(id, push = true) {
  if (push) history.pushState({ job: id }, '', '#job');
  show('job'); msg(''); $('#jobBody').innerHTML = '<p class="muted">Loading…</p>'; scrollTo(0, 0);
  await loadLists();
  const { data: j, error } = await sb.from('jobs')
    .select(`id,job_type,status,locked,approved_at,notes,tenant_note,property_id,outcome,outcome_notes,comment_photo,blind_cleats,blind_cleats_needed,safety_switch,safety_switch_notes,
      properties(address_line,suburb,postcode,access_notes,key_number,notes,storeys,bedrooms,ceiling_access,clients(name,notes)),
      alarm_checks(alarm_id,action,replace_reason,quote,photo_path)`).eq('id', id).single();
  if (error) return msg(error.message);
  const prev = {}; (j.alarm_checks || []).forEach(c => prev[c.alarm_id] = c);   // answers from an earlier save
  const ids = Object.keys(prev);
  const [{ data: alarms }, { data: ten }, { data: changes }] = await Promise.all([
    sb.from('alarms').select('id,location,sensor_type,power_source,brand,manufacture_date,expiry_date')
      .eq('property_id', j.property_id).or(`active.eq.true${ids.length ? `,id.in.(${ids.join(',')})` : ''}`).order('location'),
    sb.from('tenancies').select('tenant_names,mobile,email,notes,tenant_notes,extra_phones').eq('property_id', j.property_id).order('lease_start', { ascending: false, nullsFirst: false }).limit(1),
    sb.from('job_changes').select('at,by_name,what').eq('job_id', id).order('at')]);
  const p = j.properties || {};
  job = { ...j, tenant: ten?.[0] || {},
    extra: { ceiling_access: p.ceiling_access || '', storeys: p.storeys || '', bedrooms: p.bedrooms || '',
      blind_cleats: j.blind_cleats || '', blind_cleats_needed: j.blind_cleats_needed || '', safety_switch: j.safety_switch || '',
      safety_switch_notes: j.safety_switch_notes || '', comment: j.outcome_notes || '', comment_photo: j.comment_photo || '',
      inspected_on: [bneDay(j.completed_at || j.scheduled_start) || bneToday(), bneToday()].sort()[0] },   // booked date, but never in the future
    items: (alarms || []).map(a => { const c = prev[a.id] || {};
      return { alarm_id: a.id, location: a.location, device_type: cap(a.sensor_type), manufacture_date: a.manufacture_date,
        expiry_date: a.expiry_date, brand: a.brand, power_source: a.power_source, action: c.action || '', quote: c.quote || '',
        replace_reason: c.replace_reason || '', photo_path: c.photo_path || '',
        new_type: c.action === 'Replaced' ? cap(a.sensor_type) : '', new_date: c.action === 'Replaced' ? a.manufacture_date : '' }; }) };
  job.changes = changes || [];
  job.orig = JSON.parse(JSON.stringify({ outcome: j.outcome, extra: job.extra, items: job.items }));   // as saved – to log what changes
  // unsaved progress from earlier on this phone (kept until Compliant/Non-compliant is saved)
  if (!job.locked && !job.approved_at && !officeJob) try {
    const d = JSON.parse(localStorage.getItem('draft:' + job.id) || 'null');
    if (d) { Object.assign(job.extra, d.extra); d.items.forEach(di => { const it = job.items.find(x => x.alarm_id === di.alarm_id); if (it) Object.assign(it, di); }); }
  } catch {}
  renderJob();
}
// save progress on this phone after every change – instant, and works without signal
const saveDraft = () => { if (!job || job.locked || job.approved_at) return;
  try { localStorage.setItem('draft:' + job.id, JSON.stringify({ at: Date.now(), extra: job.extra,
    items: job.items.map(({ alarm_id, action, quote, replace_reason, photo_path, new_type, new_date }) => ({ alarm_id, action, quote, replace_reason, photo_path, new_type, new_date })) })); } catch {} };
const dropDraft = id => { try { localStorage.removeItem('draft:' + id); } catch {} };
const bneDay = v => v ? new Date(v).toLocaleDateString('en-CA', { timeZone: 'Australia/Brisbane' }) : '';   // YYYY-MM-DD in Queensland
const bneToday = () => bneDay(new Date());
const cap = s => s ? s[0].toUpperCase() + s.slice(1) : '';

function renderJob() {
  saveDraft();
  const p = job.properties || {}, t = job.tenant, x = job.extra;
  const editing = ['completed', 'no_access'].includes(job.status) && !job.approved_at && !job.locked;   // until the office approves
  const done = !editing && (job.locked || !['booked', 'in_progress'].includes(job.status));
  const addr = encodeURIComponent(`${p.address_line}, ${p.suburb} QLD ${p.postcode || ''}`);
  const notes = [['Agent', p.clients?.notes], ['Property', p.notes], ['Key number', p.key_number], ['Keys / access', p.access_notes], ['Tenant', t.notes], ['From tenant (always)', t.tenant_notes], ['From tenant (this visit)', job.tenant_note], ['Other tenant phones', (t.extra_phones || []).join(', ')], ['Job', job.notes]].filter(n => n[1]);
  $('#jobBody').innerHTML = `
    <div class="card">
      <h3>${esc(p.address_line)}</h3><div class="muted">${esc(p.suburb)} ${esc(p.postcode)} · ${esc(p.clients?.name)}</div>
      <p><b>${esc(t.tenant_names || 'No tenant on file')}</b></p>
      <div class="row">
        ${t.mobile ? `<a href="tel:${esc(t.mobile.replace(/\s/g, ''))}"><button style="width:100%">📞 Call</button></a>` : ''}
        <a href="https://www.google.com/maps/dir/?api=1&destination=${addr}" target="_blank"><button style="width:100%">🧭 Navigate</button></a>
      </div>
    </div>
    <div class="card"><h3>Notes</h3>${notes.length ? notes.map(([k, v]) => `<p style="margin:6px 0"><b>${k}:</b> ${esc(v)}</p>`).join('') : '<p class="muted">No notes for this property.</p>'}</div>
    ${done ? `<div class="card">${job.approved_at ? '✓ This inspection has been approved by the office and can no longer be changed.' : `This job is ${esc(job.status.replace('_', ' '))}.`}</div>` : `
    ${editing ? `<div class="card" style="background:#e3f0ff">${job.status === 'no_access' ? `No access${job.outcome_notes ? ' – ' + esc(job.outcome_notes) : ''}. If you got in later, record the inspection below.` : `✓ Completed (${job.outcome === 'compliant' ? 'compliant' : 'non-compliant'}).`} You can still make changes until the office approves it.</div>` : ''}
    <h3>Alarms & devices (${job.items.length})</h3>
    ${job.items.map(itemCard).join('')}
    <div class="card" id="addBox">${job.adding ? addForm() : '<button class="primary" id="addOpen" style="background:#323f4b">➕ Add</button>'}</div>

    <div class="card"><h3>Blind cleats</h3>
      <div class="seg">${['Compliant', 'Needed', 'Installed'].map(v => `<button data-x="blind_cleats" data-v="${v}" class="${{ Compliant: 'act-g', Needed: 'act-y', Installed: 'act-b' }[v]}${x.blind_cleats === v ? ' on' : ''}">${v}</button>`).join('')}</div>
      ${['Needed', 'Installed'].includes(x.blind_cleats) ? `<label class="muted">How many ${x.blind_cleats === 'Needed' ? 'needed (quoted)' : 'installed (invoiced)'}?</label>
        <input type="number" min="1" data-xi="blind_cleats_needed" value="${esc(x.blind_cleats_needed || '')}">` : ''}
      <h3 style="margin-top:12px">Safety switch</h3>
      <div class="seg">${['Tested OK', 'Failed', 'No safety switch', 'Not tested'].map(v => `<button data-x="safety_switch" data-v="${v}" class="${{ 'Tested OK': 'act-g', Failed: 'act-r', 'No safety switch': 'act-r', 'Not tested': 'act-y' }[v]}${x.safety_switch === v ? ' on' : ''}">${v}</button>`).join('')}</div>
      ${x.safety_switch === 'Not tested' ? `<textarea rows="2" data-xi="safety_switch_notes" placeholder="Why wasn't it tested?">${esc(x.safety_switch_notes || '')}</textarea>` : ''}
    </div>

    <div class="card"><h3>Comments</h3>
      <textarea rows="3" data-xi="comment" placeholder="Anything the office or agent should know">${esc(x.comment || '')}</textarea>
      <label class="photo-btn">📷 ${x.comment_photo ? 'Retake photo' : 'Add photo'}<input type="file" accept="image/*" capture="environment" data-photo="comment" hidden></label>
      ${x.comment_photo ? '<span class="photo-ok">Photo saved ✓</span>' : ''}
    </div>

    <div class="card"><h3>Property details</h3>
      <label class="muted">Ceiling access</label><select data-xi="ceiling_access">${opts(['Easy', 'Limited', 'None'], x.ceiling_access, '—')}</select>
      <div class="row"><div><label class="muted">Levels</label><input type="number" min="1" data-xi="storeys" value="${esc(x.storeys)}"></div>
        <div><label class="muted">Bedrooms</label><input type="number" min="0" data-xi="bedrooms" value="${esc(x.bedrooms)}"></div></div>
    </div>

    <div class="card"><h3>Inspection date</h3>
      <input type="date" data-xi="inspected_on" id="inspDate" max="${bneToday()}" value="${esc(x.inspected_on)}">
      <div id="dateFlag" class="date-flag"${x.inspected_on && x.inspected_on !== bneToday() ? '' : ' hidden'}>⚠ This isn't today's date</div>
    </div>

    <div class="finish">
      <button class="go" data-finish="compliant">✓ Compliant</button>
      <button class="stop" data-finish="non_compliant">✗ Non-compliant</button>
      <button class="warn" data-finish="no_access">No access</button>
    </div>`}` + (job.changes.length ? `<div class="card"><h3>Change history</h3>${job.changes.map(c => `<div style="margin-bottom:8px"><b>${esc(c.by_name || 'Someone')}</b> <span class="muted">${new Date(c.at).toLocaleString('en-AU', { timeZone: 'Australia/Brisbane', day: 'numeric', month: 'short', hour: 'numeric', minute: '2-digit' })}</span><br>${esc(c.what).replace(/\n/g, '<br>')}</div>`).join('')}</div>` : '');
}

function itemCard(it, i) {
  const expired = it.expiry_date && it.expiry_date < today();
  return `<div class="card">
    <h3>${esc(it.location)} <span class="tag">${esc(it.device_type || '?')}</span>${it.alarm_id ? '' : ' <span class="tag">new</span>'}</h3>
    <div class="muted">${esc(it.brand || '')} ${it.manufacture_date ? 'made ' + esc(it.manufacture_date.slice(0, 7)) : ''}
      ${it.expiry_date ? `<span class="${expired ? 'bad' : ''}">· expires ${esc(it.expiry_date.slice(0, 7))}${expired ? ' – EXPIRED' : ''}</span>` : ''}</div>
    <div class="seg">${lists.action.map(a => `<button data-i="${i}" data-act="${esc(a)}" class="${actColour(a)}${it.action === a ? ' on' : ''}">${esc(a)}</button>`).join('')}</div>
    ${it.action === 'Replaced' ? `<div class="replace">
      <label class="muted">Why was it replaced?</label><select data-i="${i}" data-f="replace_reason">${opts(lists.replace_reason, it.replace_reason, 'Choose reason')}</select>
      <label class="muted">New device type</label><select data-i="${i}" data-f="new_type">${opts(lists.device_type, it.new_type, 'Choose type')}</select>
      <label class="muted">New manufacture date</label><input type="month" data-i="${i}" data-f="new_date" value="${esc((it.new_date || '').slice(0, 7))}"></div>` : ''}
    <label class="muted">Quote</label><select data-i="${i}" data-f="quote">${opts(lists.quote, it.quote, 'No quote')}</select>
    <label class="photo-btn">📷 ${it.photo_path ? 'Retake photo' : 'Photo'}<input type="file" accept="image/*" capture="environment" data-photo="${i}" hidden></label>
    ${it.photo_path ? '<span class="photo-ok">Photo saved ✓</span>' : ''}
    ${it.alarm_id ? '' : `<button class="link" data-remove="${i}">Remove</button>`}
  </div>`;
}

function addForm() {
  const n = job.adding;
  return `<h3>Add an alarm or device</h3>
    <label class="muted">Location</label><select id="adLoc">${opts(lists.location, n.location, 'Choose location')}</select>
    <label class="muted">Type</label><select id="adType">${opts(lists.device_type, '', 'Choose type')}</select>
    <label class="muted">Manufacture date</label><input id="adDate" type="month">
    <label class="muted">Action</label><select id="adAct">${opts(lists.action, '', 'Choose action')}</select>
    <label class="muted">Quote</label><select id="adQuote">${opts(lists.quote, '', 'No quote')}</select>
    <div class="row"><button class="primary" id="adSave">Add</button><button id="adCancel">Cancel</button></div>`;
}

$('#jobBody').addEventListener('click', async e => {
  const t = e.target.closest('button'); if (!t) return;
  if (t.dataset.act) { const it = job.items[+t.dataset.i]; it.action = it.action === t.dataset.act ? '' : t.dataset.act; return renderJob(); }
  if (t.dataset.x) { job.extra[t.dataset.x] = job.extra[t.dataset.x] === t.dataset.v ? '' : t.dataset.v; return renderJob(); }   // tap again to clear
  if (t.dataset.remove) { job.items.splice(+t.dataset.remove, 1); return renderJob(); }
  if (t.id === 'addOpen') { job.adding = {}; renderJob(); return $('#addBox').scrollIntoView({ block: 'center' }); }
  if (t.id === 'adCancel') { job.adding = null; return renderJob(); }
  if (t.id === 'adSave') {
    if (!$('#adLoc').value || !$('#adType').value || !$('#adAct').value) return msg('Choose a location, type and action');
    job.items.push({ alarm_id: null, location: $('#adLoc').value, device_type: $('#adType').value, manufacture_date: $('#adDate').value ? $('#adDate').value + '-01' : '',
      action: $('#adAct').value, quote: $('#adQuote').value });
    job.adding = null; msg(''); return renderJob();
  }
  if (t.dataset.finish) return finish(t.dataset.finish, t);
});

// typing in comments/notes is saved as you type
$('#jobBody').addEventListener('input', e => { const t = e.target;
  if (t.dataset.xi && t.matches('textarea,input[type=text],input:not([type])')) { job.extra[t.dataset.xi] = t.value; saveDraft(); } });
$('#jobBody').addEventListener('change', async e => {
  const t = e.target;
  if (t.dataset.f) { const it = job.items[+t.dataset.i]; it[t.dataset.f] = t.type === 'month' ? t.value + '-01' : t.value; return saveDraft(); }
  if (t.id === 'inspDate') $('#dateFlag').hidden = !t.value || t.value === bneToday();
  if (t.dataset.xi) { job.extra[t.dataset.xi] = t.value; return saveDraft(); }
  if (t.dataset.photo && t.files[0]) {
    const isComment = t.dataset.photo === 'comment';
    const lbl = t.closest('label'); lbl.nextElementSibling?.classList.contains('photo-ok') && lbl.nextElementSibling.remove();
    lbl.insertAdjacentHTML('afterend', '<span class="photo-busy">Uploading…</span>');   // until the tick appears
    const path = await upload(t.files[0], isComment ? 'comment' : 'item' + t.dataset.photo);
    if (!path) { lbl.parentNode.querySelector('.photo-busy')?.remove(); return; }
    if (isComment) job.extra.comment_photo = path; else job.items[+t.dataset.photo].photo_path = path;
    renderJob();
  }
});

async function finish(outcome, btn) {
  if (outcome === 'no_access') {
    const why = prompt('Why was there no access? (e.g. no one home, keys didn\'t work)'); if (!why) return;
    const { error } = await sb.from('jobs').update({ status: 'no_access', outcome: 'no_access', outcome_notes: why }).eq('id', job.id);
    if (error) return msg(error.message);
    alert('Marked as no access – the office will rebook'); return backToRun();
  }
  const noAction = job.items.filter(it => !it.action);
  if (noAction.length && !confirm(`${noAction.length} item(s) have no action chosen. Finish anyway?`)) return;
  if (!job.extra.inspected_on) return msg('Please enter the inspection date');
  if (job.extra.inspected_on > bneToday()) return msg('The inspection date can\'t be in the future');
  if (job.extra.inspected_on !== bneToday() && !confirm(`The inspection date is ${new Date(job.extra.inspected_on + 'T00:00').toLocaleDateString('en-AU', { weekday: 'long', day: 'numeric', month: 'long' })} – not today. Is that right?`)) return;
  if (!job.extra.blind_cleats || !job.extra.safety_switch) return msg('Please answer the blind cleats and safety switch questions');
  if (['Needed', 'Installed'].includes(job.extra.blind_cleats) && !job.extra.blind_cleats_needed) return msg('Enter how many blind cleats');
  const badRep = job.items.find(it => it.action === 'Replaced' && (!it.replace_reason || !it.new_type));
  if (badRep) return msg(`${badRep.location}: choose why it was replaced and the new device type`);
  if (outcome === 'compliant') {   // anything that doesn't look compliant? warn before issuing the certificate
    const today = new Date().toISOString().slice(0, 10), warn = [];
    job.items.forEach(it => {
      const c = actColour(it.action || '');
      if (!it.action) warn.push(`${it.location}: no action chosen`);
      else if (c === 'act-y' || c === 'act-r') warn.push(`${it.location}: ${it.action}`);
      else if (it.action !== 'Replaced' && it.expiry_date && it.expiry_date < today) warn.push(`${it.location}: expired and not replaced`);
      if (it.quote) warn.push(`${it.location}: quote – ${it.quote}`);
    });
    if (warn.length && !confirm('⚠ These alarms don\'t look compliant:\n\n• ' + warn.join('\n• ') + '\n\nIssue a COMPLIANT certificate anyway?')) return;
    if (!warn.length && !confirm('Issue a COMPLIANT certificate?')) return;
  } else if (!confirm('Mark as NON-COMPLIANT?')) return;
  btn.disabled = true;
  const items = job.items.map(it => {
    const rep = it.action === 'Replaced';
    return { alarm_id: it.alarm_id, location: it.location, action: it.action, quote: it.quote, photo_path: it.photo_path,
      replace_reason: rep ? it.replace_reason : null,
      device_type: rep ? it.new_type : it.device_type, manufacture_date: rep ? (it.new_date || '') : it.manufacture_date };
  });
  const wasDone = ['completed', 'no_access'].includes(job.status);
  const note = wasDone && officeJob ? prompt('Reason for the change (optional) – saved in the change history:', '') : null;
  const { data: cert, error } = await sb.rpc('complete_job', { p_job: job.id, p_items: items, p_outcome: outcome, p_extra: job.extra });
  btn.disabled = false;
  if (error) return msg(error.message);
  dropDraft(job.id);
  if (wasDone) {   // log what changed (only for jobs already completed once)
    const lines = diffJob(outcome);
    if (note) lines.push('Note: ' + note);
    if (lines.length) await sb.from('job_changes').insert({ company_id: companyId, job_id: job.id, what: lines.join('\n') });
  }
  alert(`${job.status === 'completed' ? 'Changes saved' : 'Done'} ✓ Certificate ${cert} (${outcome === 'compliant' ? 'compliant' : 'NOT compliant'})`);
  if (officeJob) { window.close(); location.href = 'index.html'; return; }   // back to the office
  backToRun();
}
// readable list of what changed since the job was opened
const XL = { ceiling_access: 'Ceiling access', storeys: 'Levels', bedrooms: 'Bedrooms', blind_cleats: 'Blind cleats', blind_cleats_needed: 'Blind cleats (number)',
  safety_switch: 'Safety switch', safety_switch_notes: 'Safety switch notes', comment: 'Comment', comment_photo: 'Comment photo', inspected_on: 'Inspection date' };
function diffJob(outcome) {
  const o = job.orig, out = [], v = x => x === '' || x == null ? '(blank)' : String(x);
  const res = x => ({ compliant: 'Compliant', non_compliant: 'Non-compliant', no_access: 'No access' }[x] || v(x));
  if (o.outcome !== outcome) out.push(`Result: ${res(o.outcome)} → ${res(outcome)}`);
  for (const k in XL) if (k === 'comment_photo' ? o.extra[k] !== job.extra[k] : v(o.extra[k]) !== v(job.extra[k]))
    out.push(k === 'comment_photo' ? 'Comment photo changed' : `${XL[k]}: ${v(o.extra[k])} → ${v(job.extra[k])}`);
  job.items.forEach(it => {
    const b = o.items.find(x => x.alarm_id === it.alarm_id) || {}, f = [];
    if (v(b.action) !== v(it.action)) f.push(`${v(b.action)} → ${v(it.action)}`);
    if (v(b.replace_reason) !== v(it.replace_reason)) f.push(`reason ${v(b.replace_reason)} → ${v(it.replace_reason)}`);
    if (v(b.new_type) !== v(it.new_type)) f.push(`new type ${v(b.new_type)} → ${v(it.new_type)}`);
    if (v(b.new_date) !== v(it.new_date)) f.push(`new date ${v(b.new_date)} → ${v(it.new_date)}`);
    if (v(b.quote) !== v(it.quote)) f.push(`quote ${v(b.quote)} → ${v(it.quote)}`);
    if ((b.photo_path || '') !== (it.photo_path || '')) f.push('photo changed');
    if (f.length) out.push(`${it.location}: ${f.join(', ')}`);
  });
  return out;
}

// phone/browser back button returns to the run instead of leaving the app
const backToRun = () => { if (history.state?.job) history.back(); else loadRun(); };
$('#back').onclick = backToRun;
window.addEventListener('popstate', () => loadRun());

// ---------- login ----------
$('#loginForm').onsubmit = async e => {
  e.preventDefault();
  const f = new FormData(e.target);
  const { error } = await sb.auth.signInWithPassword({ email: f.get('email'), password: f.get('password') });
  if (error) return msg(error.message);
  msg(''); start();
};
$('#logout').onclick = async () => { await sb.auth.signOut(); show('login'); };

start();
