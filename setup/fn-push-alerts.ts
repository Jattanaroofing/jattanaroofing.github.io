// @ts-nocheck
// =====================================================================
//  Supabase Edge Function: push-alerts
//  Sends Shiftora alerts as real push notifications (works when the app
//  is closed): administrators' alerts to administrators' phones, and each
//  employee's own alerts (schedule, notices, time off) to that employee's phones.
//
//  Nothing to configure and no secret to copy:
//    * the first time an administrator turns alerts on, this function
//      makes its own key pair (standard "VAPID" Web Push keys). The private
//      half is kept in a private database table that only this function can
//      read (with the project's built-in secret key);
//    * the database calls this function whenever there is a new alert.
//
//  Routes (POST JSON):
//    {action:"setup"}  signed-in person: make sure the keys exist; returns the public key
//    {action:"test"}   signed-in person: send a test alert to my own phones
//    {action:"send"}   database: push the alerts that haven't been sent yet
//
//  Deploy with "Verify JWT" turned OFF (the database's call carries no user
//  token); administrator actions check the caller themselves.
// =====================================================================

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const env = (k) => (globalThis.Deno?.env.get(k) ?? '');
function pickKey(jsonName, legacyName) {
  try {
    const o = JSON.parse(env(jsonName) || '{}');
    const v = o.default || Object.values(o)[0];
    if (v) return v;
  } catch { /* fall through */ }
  return env(legacyName);
}
const cfg = () => ({
  url: env('SUPABASE_URL').replace(/\/$/, ''),
  secretKey: pickKey('SUPABASE_SECRET_KEYS', 'SUPABASE_SERVICE_ROLE_KEY'),
  publishableKey: pickKey('SUPABASE_PUBLISHABLE_KEYS', 'SUPABASE_ANON_KEY'),
});
const functionUrl = () => `${cfg().url}/functions/v1/push-alerts`;

class HttpError extends Error {
  constructor(status, message) { super(message); this.status = status; }
}
const json = (status, body) => new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });

// ---------- database ----------
async function rpc(fn, args = {}, userJwt = null) {
  const c = cfg();
  const key = userJwt ? c.publishableKey : c.secretKey;
  const headers = { 'Content-Type': 'application/json', apikey: key };
  if (userJwt) headers.Authorization = `Bearer ${userJwt}`;
  else if (key.startsWith('eyJ')) headers.Authorization = `Bearer ${key}`;   // legacy service_role key
  const r = await fetch(`${c.url}/rest/v1/rpc/${fn}`, { method: 'POST', headers, body: JSON.stringify(args) });
  const text = await r.text();
  let body = null;
  try { body = text ? JSON.parse(text) : null; } catch { body = text; }
  if (!r.ok) throw new HttpError(r.status === 401 ? 401 : 500, (body && body.message) || `Database error ${r.status}`);
  return body;
}
async function requireUser(req) {
  const jwt = (req.headers.get('authorization') || '').replace(/^Bearer\s+/i, '');
  if (!jwt || jwt === cfg().publishableKey) throw new HttpError(401, 'Sign in required');
  let me;
  try { me = await rpc('resolve_my_access', {}, jwt); } catch { throw new HttpError(401, 'Your session has expired. Sign in again.'); }
  if (!me || me.state !== 'active') throw new HttpError(403, 'Your account isn’t active');
  return me;
}

// ---------- bytes ----------
const enc = new TextEncoder();
const b64u = (buf) => {
  const b = buf instanceof Uint8Array ? buf : new Uint8Array(buf);
  let s = ''; for (const x of b) s += String.fromCharCode(x);
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
};
const unb64u = (s) => {
  const t = s.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((s.length + 3) % 4);
  const bin = atob(t); const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
};
const concat = (...parts) => {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let o = 0; for (const p of parts) { out.set(p, o); o += p.length; }
  return out;
};
async function hmac(key, data) {
  const k = await crypto.subtle.importKey('raw', key, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return new Uint8Array(await crypto.subtle.sign('HMAC', k, data));
}

// ---------- VAPID keys (made once, kept in the database) ----------
async function makeVapidKeys() {
  const kp = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']);
  const pub = new Uint8Array(await crypto.subtle.exportKey('raw', kp.publicKey));
  const jwk = await crypto.subtle.exportKey('jwk', kp.privateKey);
  return { publicKey: b64u(pub), privateJwk: { kty: 'EC', crv: 'P-256', x: jwk.x, y: jwk.y, d: jwk.d } };
}
async function vapidHeader(endpoint, keys, subject) {
  const aud = new URL(endpoint).origin;
  const header = b64u(enc.encode(JSON.stringify({ typ: 'JWT', alg: 'ES256' })));
  const claims = b64u(enc.encode(JSON.stringify({ aud, exp: Math.floor(Date.now() / 1000) + 12 * 3600, sub: subject })));
  const key = await crypto.subtle.importKey('jwk', { ...keys.vapid_private, ext: true }, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
  const sig = new Uint8Array(await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, key, enc.encode(`${header}.${claims}`)));
  return `vapid t=${header}.${claims}.${b64u(sig)}, k=${keys.vapid_public}`;
}

// ---------- message encryption (RFC 8291 / RFC 8188 "aes128gcm") ----------
// `fixed` is only used by the tests (known salt and server key from the RFC's worked example).
export async function encryptPayload(plaintext, p256dh, authSecret, fixed = null) {
  const uaPublic = unb64u(p256dh);
  const auth = unb64u(authSecret);
  const salt = fixed?.salt ? unb64u(fixed.salt) : crypto.getRandomValues(new Uint8Array(16));
  let asPrivate, asPublic;
  if (fixed?.asPrivate) {
    const pub = unb64u(fixed.asPublic);
    asPrivate = await crypto.subtle.importKey('jwk', { kty: 'EC', crv: 'P-256', d: fixed.asPrivate, x: b64u(pub.slice(1, 33)), y: b64u(pub.slice(33, 65)), ext: true },
      { name: 'ECDH', namedCurve: 'P-256' }, false, ['deriveBits']);
    asPublic = pub;
  } else {
    const kp = await crypto.subtle.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']);
    asPrivate = kp.privateKey;
    asPublic = new Uint8Array(await crypto.subtle.exportKey('raw', kp.publicKey));
  }
  const uaKey = await crypto.subtle.importKey('raw', uaPublic, { name: 'ECDH', namedCurve: 'P-256' }, false, []);
  const ecdhSecret = new Uint8Array(await crypto.subtle.deriveBits({ name: 'ECDH', public: uaKey }, asPrivate, 256));
  // IKM = HKDF(salt = auth secret, ikm = ECDH secret, info = "WebPush: info" 0x00 ua_public as_public, 32 bytes)
  const prkKey = await hmac(auth, ecdhSecret);
  const ikm = (await hmac(prkKey, concat(enc.encode('WebPush: info\0'), uaPublic, asPublic, new Uint8Array([1])))).slice(0, 32);
  // content key and nonce
  const prk = await hmac(salt, ikm);
  const cek = (await hmac(prk, concat(enc.encode('Content-Encoding: aes128gcm\0'), new Uint8Array([1])))).slice(0, 16);
  const nonce = (await hmac(prk, concat(enc.encode('Content-Encoding: nonce\0'), new Uint8Array([1])))).slice(0, 12);
  const record = concat(typeof plaintext === 'string' ? enc.encode(plaintext) : plaintext, new Uint8Array([2]));   // 0x02 = last record
  const key = await crypto.subtle.importKey('raw', cek, { name: 'AES-GCM' }, false, ['encrypt']);
  const cipher = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce }, key, record));
  const rs = new Uint8Array([0, 0, 16, 0]);   // record size 4096
  return concat(salt, rs, new Uint8Array([asPublic.length]), asPublic, cipher);
}

// ---------- sending ----------
async function sendOne(sub, payload, keys, subject) {
  const body = await encryptPayload(JSON.stringify(payload), sub.p256dh, sub.auth);
  let r;
  try {
    r = await fetch(sub.endpoint, { method: 'POST', body, headers: {
      'Content-Type': 'application/octet-stream', 'Content-Encoding': 'aes128gcm', TTL: '86400', Urgency: 'high',
      Authorization: await vapidHeader(sub.endpoint, keys, subject) } });
  } catch (e) {
    return { id: sub.id, result: 'failed', error: `network: ${e?.message || e}` };
  }
  if (r.status >= 200 && r.status < 300) return { id: sub.id, result: 'ok' };
  if (r.status === 404 || r.status === 410) return { id: sub.id, result: 'gone' };
  const text = await r.text().catch(() => '');
  return { id: sub.id, result: 'failed', error: `${r.status} ${text}`.slice(0, 300) };
}
async function deliver(jobs, keys) {
  const subject = keys.subject ? `mailto:${keys.subject}` : cfg().url;
  const results = await Promise.all(jobs.map(([sub, payload]) => sendOne(sub, payload, keys, subject)));
  // one status per phone: delivered if any message got through, removed if the phone unsubscribed
  const by = new Map();
  for (const x of results) {
    const prev = by.get(x.id);
    if (!prev || x.result === 'gone' || (x.result === 'ok' && prev.result !== 'gone')) by.set(x.id, x);
  }
  const all = [...by.values()];
  await rpc('svc_push_report', {
    p_ok: all.filter((x) => x.result === 'ok').map((x) => x.id),
    p_gone: all.filter((x) => x.result === 'gone').map((x) => x.id),
    p_failed: all.filter((x) => x.result === 'failed').map((x) => ({ id: x.id, error: x.error })),
  });
  return { sent: results.filter((x) => x.result === 'ok').length, removed: all.filter((x) => x.result === 'gone').length,
           failed: results.filter((x) => x.result === 'failed').length, errors: results.filter((x) => x.error).map((x) => x.error).slice(0, 3), results };
}

async function ensureKeys() {
  let c = await rpc('svc_push_get_config');
  if (!c?.vapid_public || !c?.vapid_private || c.function_url !== functionUrl()) {
    const k = c?.vapid_public && c?.vapid_private ? { publicKey: null, privateJwk: null } : await makeVapidKeys();
    c = await rpc('svc_push_init', { p_public: k.publicKey, p_private: k.privateJwk, p_function_url: functionUrl(), p_function_apikey: cfg().publishableKey || null });
  }
  return c;
}

async function send() {
  const keys = await rpc('svc_push_get_config');
  if (!keys?.vapid_private) return { sent: 0, note: 'Phone alerts are not set up yet' };
  let total = { sent: 0, removed: 0, failed: 0, errors: [] };
  for (let round = 0; round < 5; round++) {                         // a burst of alerts: a few batches
    const batch = await rpc('svc_push_claim', { p_limit: 50 });
    if (!batch.items.length) break;
    const jobs = [], covers = [];                                    // covers[k] = alert ids that job k carries
    for (const sub of batch.subscriptions) {
      const wanted = batch.items.filter((i) => !(sub.off_kinds || []).includes(i.kind));
      // several alerts at once for one phone: the newest three, then one summary
      const list = wanted.slice(-3);
      list.forEach((i) => { jobs.push([sub, { id: i.id, kind: i.kind, title: i.title, body: i.body || '', link: i.link || 'admin/notifications', unread: sub.unread }]); covers.push([i.id]); });
      if (wanted.length > 3) {
        jobs.push([sub, { id: `more-${wanted[0].id}`, kind: 'summary', title: `${wanted.length - 3} more alerts`, body: 'Open Shiftora to see them all.', link: 'admin/notifications', unread: sub.unread }]);
        covers.push(wanted.slice(0, -3).map((i) => i.id));
      }
    }
    const r = jobs.length ? await deliver(jobs, keys) : { sent: 0, removed: 0, failed: 0, errors: [], results: [] };
    await markItems(batch.items, covers, r.results);
    if (!jobs.length) continue;
    total = { sent: total.sent + r.sent, removed: total.removed + r.removed, failed: total.failed + r.failed, errors: [...total.errors, ...r.errors].slice(0, 3) };
  }
  // each employee's own alerts (schedule, notices, time off) go to that person's phones only
  for (let round = 0; round < 5; round++) {
    let batch;
    try { batch = await rpc('svc_push_claim_people', { p_limit: 100 }); } catch { break; }   // older database step
    if (!batch?.items?.length) break;
    const jobs = [], covers = [];
    for (const sub of batch.subscriptions) {
      const wanted = batch.items.filter((i) => i.employee_id === sub.employee_id && !(sub.off_kinds || []).includes(i.kind));
      const list = wanted.slice(-3);
      list.forEach((i) => { jobs.push([sub, { id: i.id, kind: i.kind, title: i.title, body: i.body || '', link: i.link || 'messages', unread: sub.unread }]); covers.push([i.id]); });
      if (wanted.length > 3) {
        jobs.push([sub, { id: `more-${wanted[0].id}`, kind: 'summary', title: `${wanted.length - 3} more messages`, body: 'Open Shiftora to see them all.', link: 'messages', unread: sub.unread }]);
        covers.push(wanted.slice(0, -3).map((i) => i.id));
      }
    }
    const r = jobs.length ? await deliver(jobs, keys) : { sent: 0, removed: 0, failed: 0, errors: [], results: [] };
    await markItems(batch.items, covers, r.results, 'svc_push_mark_people');
    total = { sent: total.sent + r.sent, removed: total.removed + r.removed, failed: total.failed + r.failed, errors: [...total.errors, ...r.errors].slice(0, 3) };
  }
  return total;
}

// Remembers on each alert whether it reached a phone (shown on the Notifications page)
async function markItems(items, covers, results, fn = 'svc_push_mark') {
  const st = new Map(items.map((i) => [i.id, { ok: 0, failed: 0, error: null }]));
  covers.forEach((ids, k) => ids.forEach((id) => {
    const x = st.get(id); const res = results[k];
    if (!x || !res) return;
    if (res.result === 'ok') x.ok += 1; else if (res.result === 'failed') { x.failed += 1; x.error = res.error; }
  }));
  const groups = new Map();
  for (const [id, x] of st) {
    const key = x.ok ? `sent|Reached ${x.ok} phone${x.ok === 1 ? '' : 's'}` : x.failed ? `failed|${x.error || 'Not delivered'}` : 'skipped|No phone is set to receive this kind of alert';
    if (!groups.has(key)) groups.set(key, []);
    groups.get(key).push(id);
  }
  for (const [key, ids] of groups) {
    const [status, detail] = key.split(/\|(.*)/s);
    try { await rpc(fn, { p_ids: ids, p_status: status, p_detail: detail }); } catch { /* older database step: no status column yet */ }
  }
}

async function test(req) {
  const me = await requireUser(req);
  const keys = await ensureKeys();
  let subs;
  try { subs = await rpc('svc_push_my_targets', { p_employee_id: me.employee_id }); }
  catch { if (me.role !== 'admin') throw new HttpError(400, 'Run the newest database step first.'); subs = await rpc('svc_push_targets', { p_employee_id: me.employee_id }); }
  if (!subs.length) throw new HttpError(400, 'This account has no phone with alerts turned on yet.');
  const r = await deliver(subs.map((s) => [s, { id: `test-${Date.now()}`, kind: 'test', title: 'Shiftora test alert',
    body: 'Phone alerts are working.', link: me.role === 'admin' ? 'admin/notifications' : 'messages' }]), keys);
  return r;
}

async function handle(req) {
  if (req.method === 'OPTIONS') return new Response(null, { status: 204, headers: CORS });
  if (req.method !== 'POST') return json(405, { error: 'Method not allowed' });
  const body = await req.json().catch(() => ({}));
  switch (body.action) {
    case 'setup': { await requireUser(req); const c = await ensureKeys(); return json(200, { public_key: c.vapid_public }); }
    case 'test': return json(200, await test(req));
    case 'send': return json(200, await send());
    default: return json(400, { error: 'Unknown action' });
  }
}
export async function handler(req) {
  try {
    return await handle(req);
  } catch (e) {
    return json(e instanceof HttpError ? e.status : 500, { error: String(e?.message || e) });
  }
}
globalThis.Deno?.serve(handler);
