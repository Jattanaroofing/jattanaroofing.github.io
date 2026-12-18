// @ts-nocheck
// =====================================================================
//  Supabase Edge Function: drive-backup
//  Google Drive backups for the Employee Time Clock.
//
//  Runs on Supabase's servers. The Google Client Secret and the Drive
//  refresh token never reach a browser:
//    * GOOGLE_CLIENT_ID / GOOGLE_CLIENT_SECRET  -> Edge Function secrets
//    * Drive refresh token                      -> private database table
//
//  Routes (one function):
//    POST  {action:"connect", return_url}  admin: get the Google consent link
//    GET   /drive-backup/callback          Google returns here after consent
//    POST  {action:"backup_now"}           admin: back up now
//    POST  {action:"list"}                 admin: list backup files
//    POST  {action:"download", file_id}    admin: fetch one backup (for restore)
//    POST  {action:"disconnect"}           admin: forget the Drive connection
//    POST  {action:"changed"}              any signed-in employee: back up right after a change
//    POST  {trigger:"auto_change"|"scheduled"} + x-cron-token header: the database (every change) / scheduler
//    POST  {action:"photos"}  (x-cron-token or signed-in employee): copy new job photos to Google Drive
//    POST  {action:"photo", photo_id}  signed-in employee allowed to see it: the full-size photo (from Drive)
//
//  Deploy with "Verify JWT" turned OFF (Google's redirect carries no Supabase
//  token); every admin action checks the caller itself.
// =====================================================================

const FOLDER_NAME = 'Employee Time Tracker Backups';
const FOLDER_MIME = 'application/vnd.google-apps.folder';
const SCOPE = 'https://www.googleapis.com/auth/drive.file';   // only files this app creates
const DRIVE = 'https://www.googleapis.com/drive/v3';
const UPLOAD = 'https://www.googleapis.com/upload/drive/v3/files';
const MAX_ATTEMPTS = 3;
const PHOTOS_FOLDER_NAME = 'Shiftora Job Photos';
const BUCKET = 'job-photos';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, GET, OPTIONS',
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
  clientId: env('GOOGLE_CLIENT_ID'),
  clientSecret: env('GOOGLE_CLIENT_SECRET'),
  retryDelayMs: Number(env('BACKUP_RETRY_DELAY_MS') || 1500),
});
const functionUrl = () => `${cfg().url}/functions/v1/drive-backup`;

class HttpError extends Error {
  constructor(status, message) { super(message); this.status = status; }
}
const json = (status, body) => new Response(JSON.stringify(body), {
  status, headers: { ...CORS, 'Content-Type': 'application/json' },
});
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function sha256hex(text) {
  const buf = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text));
  return [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

// ---------- Supabase database calls ----------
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
  if (!r.ok) throw new HttpError(r.status === 401 ? 401 : 502, (body && body.message) || `Database error ${r.status}`);
  return body;
}

async function requireMember(req) {
  const jwt = (req.headers.get('authorization') || '').replace(/^Bearer\s+/i, '');
  if (!jwt || jwt === cfg().publishableKey) throw new HttpError(401, 'Sign in required');
  let me;
  try { me = await rpc('resolve_my_access', {}, jwt); } catch { throw new HttpError(401, 'Your session has expired. Sign in again.'); }
  if (!me || me.state !== 'active') throw new HttpError(403, 'Access denied');
  return me;
}

async function requireAdmin(req) {
  const jwt = (req.headers.get('authorization') || '').replace(/^Bearer\s+/i, '');
  if (!jwt || jwt === cfg().publishableKey) throw new HttpError(401, 'Sign in required');
  let me;
  try { me = await rpc('resolve_my_access', {}, jwt); } catch { throw new HttpError(401, 'Your session has expired. Sign in again.'); }
  if (!me || me.state !== 'active' || me.role !== 'admin') throw new HttpError(403, 'Administrator access required');
  return me;
}

// ---------- Google helpers ----------
async function fetchRetry(url, opts = {}) {
  let last;
  for (let i = 1; i <= MAX_ATTEMPTS; i++) {
    try {
      const r = await fetch(url, opts);
      if (r.status !== 429 && r.status < 500) return r;
      last = new Error(`Google returned ${r.status}`);
    } catch (e) {
      last = e;
    }
    if (i < MAX_ATTEMPTS) await sleep(cfg().retryDelayMs * 3 ** (i - 1));
  }
  throw new Error(`Network problem talking to Google: ${last?.message || 'unknown error'}`);
}

async function readJson(r) {
  const t = await r.text();
  try { return t ? JSON.parse(t) : {}; } catch { return { raw: t }; }
}

async function googleToken(refreshToken) {
  const c = cfg();
  if (!c.clientId || !c.clientSecret) throw new Error('GOOGLE_CLIENT_ID / GOOGLE_CLIENT_SECRET are not set in Edge Function secrets');
  if (!refreshToken) throw new Error('Google Drive is not connected');
  const r = await fetchRetry('https://oauth2.googleapis.com/token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ client_id: c.clientId, client_secret: c.clientSecret,
                                refresh_token: refreshToken, grant_type: 'refresh_token' }),
  });
  const j = await readJson(r);
  if (!r.ok || !j.access_token) {
    if (j.error === 'invalid_grant') throw new Error('Google Drive access was revoked or has expired. Reconnect Google Drive in Data Management.');
    throw new Error(`Could not get Google access (${j.error || r.status})`);
  }
  return j.access_token;
}

const authz = (token) => ({ Authorization: `Bearer ${token}` });

async function ensureFolder(token, folderId) {
  if (folderId) {
    const r = await fetchRetry(`${DRIVE}/files/${encodeURIComponent(folderId)}?fields=id,trashed,mimeType`, { headers: authz(token) });
    if (r.ok) {
      const f = await readJson(r);
      if (!f.trashed && f.mimeType === FOLDER_MIME) return f.id;
    } else if (r.status !== 404) {
      throw new Error(`Google Drive error ${r.status} while checking the backup folder`);
    }
  }
  const q = `name = '${FOLDER_NAME}' and mimeType = '${FOLDER_MIME}' and trashed = false and 'root' in parents`;
  const r2 = await fetchRetry(`${DRIVE}/files?q=${encodeURIComponent(q)}&fields=files(id,name)&spaces=drive`, { headers: authz(token) });
  if (!r2.ok) throw new Error(`Google Drive error ${r2.status} while finding the backup folder`);
  const list = await readJson(r2);
  let id = list.files?.[0]?.id;
  if (!id) {
    const r3 = await fetchRetry(`${DRIVE}/files?fields=id`, {
      method: 'POST',
      headers: { ...authz(token), 'Content-Type': 'application/json' },
      body: JSON.stringify({ name: FOLDER_NAME, mimeType: FOLDER_MIME, parents: ['root'],
                             description: 'Automatic backups from the Employee Time Clock. Private to this Google account.' }),
    });
    if (!r3.ok) throw new Error(`Google Drive error ${r3.status} while creating the backup folder`);
    id = (await readJson(r3)).id;
  }
  await rpc('svc_drive_set_folder', { p_folder_id: id });
  return id;
}

async function findRunFile(token, folderId, runId) {
  const q = `appProperties has { key='tcBackupRun' and value='${runId}' } and trashed = false and '${folderId}' in parents`;
  const r = await fetch(`${DRIVE}/files?q=${encodeURIComponent(q)}&fields=files(id,name,size,parents,appProperties)`, { headers: authz(token) })
    .catch(() => null);
  if (!r || !r.ok) return null;
  return (await readJson(r)).files?.[0] || null;
}

// Upload once; on a network failure, check whether the file actually landed before trying again
// (prevents duplicate uploads).
async function upload(token, folderId, name, content, runId) {
  const boundary = `tc${crypto.randomUUID().replace(/-/g, '')}`;
  const meta = { name, parents: [folderId], mimeType: 'application/json', appProperties: { tcBackupRun: runId },
                 description: 'Employee Time Clock backup' };
  const body = `--${boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n${JSON.stringify(meta)}\r\n`
             + `--${boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n${content}\r\n--${boundary}--`;
  let last;
  for (let attempt = 1; attempt <= MAX_ATTEMPTS; attempt++) {
    try {
      const r = await fetch(`${UPLOAD}?uploadType=multipart&fields=id,name,size,parents`, {
        method: 'POST',
        headers: { ...authz(token), 'Content-Type': `multipart/related; boundary=${boundary}` },
        body,
      });
      if (r.ok) return { file: await readJson(r), attempts: attempt };
      const j = await readJson(r);
      last = new Error(`Google Drive upload failed (${r.status}${j.error?.message ? ': ' + j.error.message : ''})`);
      if (r.status !== 429 && r.status < 500) { last.permanent = true; throw last; }
    } catch (e) {
      if (e.permanent) throw e;
      last = e;
    }
    const landed = await findRunFile(token, folderId, runId);
    if (landed) return { file: landed, attempts: attempt };
    if (attempt < MAX_ATTEMPTS) await sleep(cfg().retryDelayMs * 3 ** (attempt - 1));
  }
  const err = new Error(`Upload failed after ${MAX_ATTEMPTS} attempts: ${last?.message || 'network error'}`);
  err.attempts = MAX_ATTEMPTS;
  throw err;
}

// Success is only reported after Google confirms the file AND its content matches byte-for-byte.
async function verify(token, folderId, fileId, runId, sha, size) {
  const r = await fetchRetry(`${DRIVE}/files/${encodeURIComponent(fileId)}?fields=id,size,parents,trashed,appProperties`, { headers: authz(token) });
  if (!r.ok) throw new Error(`Could not confirm the uploaded file (${r.status})`);
  const m = await readJson(r);
  if (m.trashed || !(m.parents || []).includes(folderId) || m.appProperties?.tcBackupRun !== runId) {
    throw new Error('Uploaded file is not in the backup folder');
  }
  if (Number(m.size) !== size) throw new Error(`Uploaded size ${m.size} does not match ${size} bytes`);
  const d = await fetchRetry(`${DRIVE}/files/${encodeURIComponent(fileId)}?alt=media`, { headers: authz(token) });
  if (!d.ok) throw new Error(`Could not read back the uploaded file (${d.status})`);
  const back = await d.text();
  if ((await sha256hex(back)) !== sha) throw new Error('Uploaded file content does not match (checksum mismatch)');
}

async function trash(token, fileId) {
  await fetch(`${DRIVE}/files/${encodeURIComponent(fileId)}`, {
    method: 'PATCH', headers: { ...authz(token), 'Content-Type': 'application/json' }, body: JSON.stringify({ trashed: true }),
  }).catch(() => {});
}

// ---------- the backup itself ----------
async function runBackup(trigger, { cronToken = null, requestedBy = null } = {}) {
  const begin = await rpc('svc_backup_begin', { p_trigger: trigger, p_cron_token: cronToken, p_requested_by: requestedBy });
  if (begin?.skip) return { status: 'skipped', reason: begin.skip };
  const runId = begin.run_id;
  let name = null, fileId = null, size = null, sha = null, attempts = 0, token = null;
  try {
    const text = await rpc('svc_backup_payload', { p_run_id: runId });
    const parsed = JSON.parse(text);
    if (parsed.format !== 'employee-time-tracker-backup' || !parsed.checksum_sha256) throw new Error('Backup data is invalid');
    sha = await sha256hex(text);
    size = new TextEncoder().encode(text).length;
    const stamp = new Date().toISOString().replace(/[:.]/g, '-');
    name = `employee-time-tracker-backup_${stamp}_v${begin.data_version}.json`;
    const conf = await rpc('svc_drive_get_config');
    token = await googleToken(conf?.refresh_token);
    const folderId = await ensureFolder(token, conf?.folder_id);
    const up = await upload(token, folderId, name, text, runId);
    attempts = up.attempts; fileId = up.file.id;
    try {
      await verify(token, folderId, fileId, runId, sha, size);
    } catch (e) {
      await trash(token, fileId);   // never leave an unverified copy looking like a good backup
      throw e;
    }
    await rpc('svc_backup_finish', { p_run_id: runId, p_status: 'succeeded', p_file_name: name, p_drive_file_id: fileId,
                                     p_size: size, p_sha256: sha, p_attempts: attempts, p_error: null });
    const pruned = await prune(token, folderId).catch(() => 0);
    return { status: 'succeeded', run_id: runId, file_name: name, drive_file_id: fileId, size_bytes: size, pruned };
  } catch (e) {
    const msg = String(e?.message || e).slice(0, 900);
    await rpc('svc_backup_finish', { p_run_id: runId, p_status: 'failed', p_file_name: name, p_drive_file_id: null,
                                     p_size: size, p_sha256: sha, p_attempts: e?.attempts || attempts, p_error: msg }).catch(() => {});
    return { status: 'failed', run_id: runId, error: msg };
  }
}

// Older backup files are removed: thinned out (all from the last 2 days, one a day for 60 days,
// then one a month) and, when automatic deleting is on (Admin settings), everything older than the
// chosen number of days. The newest backup is always kept; every file is a complete backup.
async function backupFolderFiles(token, folderId) {
  const out = [];
  let page = '';
  for (let i = 0; i < 20; i++) {
    const q = `'${folderId}' in parents and trashed = false and mimeType = 'application/json'`;
    const r = await fetchRetry(`${DRIVE}/files?q=${encodeURIComponent(q)}&orderBy=createdTime desc&pageSize=1000`
      + `&fields=nextPageToken,files(id,name,size,createdTime)${page ? `&pageToken=${encodeURIComponent(page)}` : ''}`, { headers: authz(token) });
    if (!r.ok) throw new HttpError(502, `Google Drive error ${r.status}`);
    const j = await readJson(r);
    out.push(...(j.files || []));
    if (!j.nextPageToken) break;
    page = j.nextPageToken;
  }
  return out.sort((a, b) => String(b.createdTime).localeCompare(String(a.createdTime)));
}
async function trashFile(token, id) {
  const r = await fetch(`${DRIVE}/files/${encodeURIComponent(id)}`, {
    method: 'PATCH', headers: { ...authz(token), 'Content-Type': 'application/json' }, body: JSON.stringify({ trashed: true }),
  }).catch(() => null);
  return !!(r && (r.ok || r.status === 404));
}
async function prune(token, folderId = null) {
  const list = await rpc('svc_backup_prune_list');
  const done = [];
  let budget = 60;
  for (const x of (list || []).slice(0, 40)) {
    budget--;
    if (await trashFile(token, x.drive_file_id)) done.push(x.id);
  }
  if (done.length) await rpc('svc_backup_mark_pruned', { p_ids: done });
  // files in the folder older than the chosen number of days (also ones the app has no record of)
  const ret = await rpc('svc_backup_retention').catch(() => null);
  let byAge = 0;
  if (ret?.auto_delete && Number(ret.keep_days) > 0) {
    if (!folderId) { const conf = await rpc('svc_drive_get_config'); folderId = await ensureFolder(token, conf?.folder_id); }
    const files = await backupFolderFiles(token, folderId);
    const cutoff = Date.now() - Number(ret.keep_days) * 86400000;
    const gone = [];
    for (const f of files.slice(1)) {          // files[0] is the newest: always kept
      if (budget <= 0) break;
      if (f.id === ret.newest_file_id || !(Date.parse(f.createdTime) < cutoff)) continue;
      budget--;
      if (await trashFile(token, f.id)) gone.push(f.id);
    }
    if (gone.length) await rpc('svc_backup_mark_pruned_files', { p_file_ids: gone });
    byAge = gone.length;
  }
  return done.length + byAge;
}

// An administrator deletes backup files (Data & backups). They go to the Google Drive bin.
async function deleteFiles(req, body) {
  await requireAdmin(req);
  const ids = [...new Set((Array.isArray(body.file_ids) ? body.file_ids : []).map(String))];
  if (!ids.length) throw new HttpError(400, 'Choose at least one file');
  if (ids.length > 500 || ids.some((id) => !/^[A-Za-z0-9_-]{5,200}$/.test(id))) throw new HttpError(400, 'Invalid file id');
  const conf = await rpc('svc_drive_get_config');
  const token = await googleToken(conf?.refresh_token);
  const folderId = await ensureFolder(token, conf?.folder_id);
  const files = await backupFolderFiles(token, folderId);
  const inFolder = new Map(files.map((f) => [f.id, f]));
  if (files[0] && ids.includes(files[0].id)) throw new HttpError(400, 'The newest backup is always kept. Choose older files.');
  if (ids.some((id) => !inFolder.has(id))) throw new HttpError(403, 'That file is not in the backup folder');
  const deleted = [], failed = [];
  for (const id of ids) (await trashFile(token, id) ? deleted : failed).push(id);
  if (deleted.length) await rpc('svc_backup_mark_pruned_files', { p_file_ids: deleted });
  return json(200, { deleted: deleted.length, failed: failed.length });
}

// Back up; if more changes arrived while it ran, back up again (a few times at most)
async function backupLoop(trigger, opts) {
  let r = await runBackup(trigger, opts);
  for (let i = 0; i < 3 && r.status === 'succeeded' && trigger !== 'scheduled'; i++) {
    if (!(await rpc('svc_backup_behind').catch(() => false))) break;
    r = await runBackup(trigger === 'manual' ? 'app_change' : trigger, opts);
  }
  return r;
}

// ---------- job photos in Google Drive ----------
function storageHeaders(extra = {}) {
  const c = cfg();
  const h = { apikey: c.secretKey, ...extra };
  if (c.secretKey.startsWith('eyJ')) h.Authorization = `Bearer ${c.secretKey}`;   // legacy service_role key
  return h;
}
const objectUrl = (path) => `${cfg().url}/storage/v1/object/${BUCKET}/${String(path).split('/').map(encodeURIComponent).join('/')}`;
async function storageGet(path) {
  const r = await fetchRetry(objectUrl(path), { headers: storageHeaders() });
  if (!r.ok) throw new Error(`Supabase Storage ${r.status} while reading a photo`);
  return new Uint8Array(await r.arrayBuffer());
}
async function storagePut(path, bytes) {
  const r = await fetchRetry(objectUrl(path), { method: 'POST', headers: storageHeaders({ 'Content-Type': 'image/jpeg', 'x-upsert': 'true' }), body: bytes });
  if (!r.ok) throw new Error(`Supabase Storage ${r.status} while saving a photo`);
}
async function storageRemove(paths) {
  if (!paths.length) return;
  const r = await fetchRetry(`${cfg().url}/storage/v1/object/${BUCKET}`, {
    method: 'DELETE', headers: storageHeaders({ 'Content-Type': 'application/json' }), body: JSON.stringify({ prefixes: paths }) });
  if (!r.ok && r.status !== 404) throw new Error(`Supabase Storage ${r.status} while removing photos`);
}
const concatBytes = (...parts) => {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let o = 0; for (const p of parts) { out.set(p, o); o += p.length; }
  return out;
};
async function ensureNamedFolder(token, name, parentId, knownId) {
  if (knownId) {
    const r = await fetchRetry(`${DRIVE}/files/${encodeURIComponent(knownId)}?fields=id,trashed,mimeType`, { headers: authz(token) });
    if (r.ok) { const f = await readJson(r); if (!f.trashed && f.mimeType === FOLDER_MIME) return f.id; }
  }
  const safe = String(name).replace(/\\/g, '\\\\').replace(/'/g, "\\'");
  const q = `name = '${safe}' and mimeType = '${FOLDER_MIME}' and trashed = false and '${parentId}' in parents`;
  const r2 = await fetchRetry(`${DRIVE}/files?q=${encodeURIComponent(q)}&fields=files(id,name)&spaces=drive`, { headers: authz(token) });
  if (!r2.ok) throw new Error(`Google Drive error ${r2.status} while finding a photo folder`);
  const found = (await readJson(r2)).files?.[0]?.id;
  if (found) return found;
  const r3 = await fetchRetry(`${DRIVE}/files?fields=id`, { method: 'POST', headers: { ...authz(token), 'Content-Type': 'application/json' },
    body: JSON.stringify({ name, mimeType: FOLDER_MIME, parents: [parentId] }) });
  if (!r3.ok) throw new Error(`Google Drive error ${r3.status} while creating a photo folder`);
  return (await readJson(r3)).id;
}
async function findPhotoFile(token, photoId) {
  const q = `appProperties has { key='tcPhoto' and value='${photoId}' } and trashed = false`;
  const r = await fetch(`${DRIVE}/files?q=${encodeURIComponent(q)}&fields=files(id,size,parents)`, { headers: authz(token) }).catch(() => null);
  if (!r || !r.ok) return null;
  return (await readJson(r)).files?.[0] || null;
}
async function uploadPhoto(token, folderId, name, bytes, photoId, description) {
  const existing = await findPhotoFile(token, photoId);       // an earlier try may have landed
  if (existing && Number(existing.size) === bytes.length) return existing;
  const boundary = `tc${crypto.randomUUID().replace(/-/g, '')}`;
  const meta = { name, parents: [folderId], mimeType: 'image/jpeg', appProperties: { tcPhoto: photoId }, description };
  const enc = new TextEncoder();
  const body = concatBytes(enc.encode(`--${boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n${JSON.stringify(meta)}\r\n--${boundary}\r\nContent-Type: image/jpeg\r\n\r\n`),
    bytes, enc.encode(`\r\n--${boundary}--`));
  const r = await fetchRetry(`${UPLOAD}?uploadType=multipart&fields=id,size,parents`, {
    method: 'POST', headers: { ...authz(token), 'Content-Type': `multipart/related; boundary=${boundary}` }, body });
  const j = await readJson(r);
  if (!r.ok || !j.id) throw new Error(`Google Drive upload failed (${r.status}${j.error?.message ? ': ' + j.error.message : ''})`);
  if (Number(j.size) !== bytes.length) throw new Error(`Google Drive kept ${j.size} bytes instead of ${bytes.length}`);
  return j;
}
async function driveBytes(token, fileId) {
  const d = await fetchRetry(`${DRIVE}/files/${encodeURIComponent(fileId)}?alt=media`, { headers: authz(token) });
  if (!d.ok) throw new Error(`Could not read the photo from Google Drive (${d.status})`);
  return new Uint8Array(await d.arrayBuffer());
}
async function driveMove(token, fileId, folderId) {
  const m = await readJson(await fetchRetry(`${DRIVE}/files/${encodeURIComponent(fileId)}?fields=parents`, { headers: authz(token) }));
  const old = (m.parents || []).filter((x) => x !== folderId).join(',');
  const r = await fetchRetry(`${DRIVE}/files/${encodeURIComponent(fileId)}?addParents=${folderId}${old ? `&removeParents=${old}` : ''}&fields=id`,
    { method: 'PATCH', headers: { ...authz(token), 'Content-Type': 'application/json' }, body: '{}' });
  if (!r.ok) throw new Error(`Google Drive error ${r.status} while moving a photo`);
}
const photoName = (p) => {
  const d = new Date(p.taken_at);
  const stamp = d.toISOString().slice(0, 16).replace('T', ' ').replace(':', '-');
  return `${stamp} ${(p.taken_by_name || 'Photo').replace(/[\\/:*?"<>|]/g, '')} ${String(p.id).slice(0, 8)}.jpg`;
};

// Copies new photos to Drive, keeps the full photo where Admin settings say, tidies folders, removes emptied Trash files.
async function syncPhotos(budgetMs = 45000) {
  const conf = await rpc('svc_drive_get_config');
  if (!conf?.refresh_token) return { status: 'skipped', reason: 'Google Drive is not connected' };
  const started = Date.now();
  const token = await googleToken(conf.refresh_token);
  let batch = await rpc('svc_photo_sync_batch', { p_limit: 8 });
  let rootId = null;
  const root = async () => {
    if (rootId) return rootId;
    rootId = await ensureNamedFolder(token, PHOTOS_FOLDER_NAME, 'root', batch.photos_folder_id);
    if (rootId !== batch.photos_folder_id) await rpc('svc_photo_set_photos_folder', { p_folder_id: rootId });
    return rootId;
  };
  const folders = new Map();
  let copied = 0, failed = 0, errors = [];
  for (const g of batch.renames || []) {
    try {
      await fetchRetry(`${DRIVE}/files/${encodeURIComponent(g.folder_id)}?fields=id`, { method: 'PATCH',
        headers: { ...authz(token), 'Content-Type': 'application/json' }, body: JSON.stringify({ name: g.label }) });
      await rpc('svc_photo_set_group_folder', { p_group_id: g.id, p_folder_id: g.folder_id, p_name: g.label });
    } catch { /* tried again next time */ }
  }
  while (batch.items?.length) {
    for (const p of batch.items) {
      try {
        let folder = folders.get(p.group_id);
        if (!folder) {
          folder = await ensureNamedFolder(token, p.group_label, await root(), p.group_folder_id);
          if (folder !== p.group_folder_id || p.group_folder_name !== p.group_label) {
            await rpc('svc_photo_set_group_folder', { p_group_id: p.group_id, p_folder_id: folder, p_name: p.group_label });
          }
          folders.set(p.group_id, folder);
        }
        let fileId = p.drive_file_id, inStorage = p.full_in_storage, folderOk = p.drive_folder_ok;
        if (!fileId) {
          const bytes = await storageGet(p.storage_path);
          const desc = [p.street, p.locality].filter(Boolean).join(', ') + (p.note ? `\n${p.note}` : '');
          fileId = (await uploadPhoto(token, folder, photoName(p), bytes, p.id, desc)).id;
          folderOk = true;
        } else if (!folderOk) {
          await driveMove(token, fileId, folder);
          folderOk = true;
        }
        if (batch.mode === 'drive' && inStorage) {
          await storageRemove([p.storage_path]);          // only after Drive confirmed the full copy
          inStorage = false;
        } else if (batch.mode === 'supabase' && !inStorage) {
          await storagePut(p.storage_path, await driveBytes(token, fileId));
          inStorage = true;
        }
        await rpc('svc_photo_mark', { p_photo_id: p.id, p_drive_file_id: fileId, p_full_in_storage: inStorage, p_folder_ok: folderOk, p_error: null });
        copied++;
      } catch (e) {
        failed++;
        const msg = String(e?.message || e).slice(0, 300);
        errors.push(msg);
        await rpc('svc_photo_mark', { p_photo_id: p.id, p_drive_file_id: null, p_full_in_storage: null, p_folder_ok: null, p_error: msg }).catch(() => {});
      }
    }
    if (Date.now() - started > budgetMs) break;
    batch = await rpc('svc_photo_sync_batch', { p_limit: 8 });
  }
  const removed = await cleanupFiles(token).catch(() => 0);
  return { status: 'ok', done: copied, failed, removed, errors: errors.slice(0, 3) };
}

// Files of photos emptied from the Trash: removed from Supabase Storage and moved to the Drive bin
async function cleanupFiles(token) {
  const f = await rpc('svc_files_to_remove');
  if (!f.storage.length && !f.drive.length) return 0;
  const gone = [];
  if (f.storage.length) { await storageRemove(f.storage); gone.push(...f.storage); }
  const dgone = [];
  for (const id of f.drive) {
    const r = await fetch(`${DRIVE}/files/${encodeURIComponent(id)}`, { method: 'PATCH', headers: { ...authz(token), 'Content-Type': 'application/json' },
      body: JSON.stringify({ trashed: true }) }).catch(() => null);
    if (r && (r.ok || r.status === 404)) dgone.push(id);
  }
  await rpc('svc_files_removed', { p_paths: gone, p_drive_ids: dgone });
  return gone.length + dgone.length;
}

// The full-size photo for someone allowed to see it (from Supabase, or from Google Drive)
async function servePhoto(req, body) {
  const jwt = (req.headers.get('authorization') || '').replace(/^Bearer\s+/i, '');
  await requireMember(req);
  const id = String(body.photo_id || '');
  if (!/^[0-9a-f-]{36}$/i.test(id)) throw new HttpError(400, 'Invalid photo');
  let v;
  try { v = await rpc('photo_for_viewer', { p_photo_id: id }, jwt); } catch { throw new HttpError(404, 'Photo not found'); }
  let bytes;
  if (v.full_in_storage) bytes = await storageGet(v.storage_path);
  else {
    if (!v.drive_file_id) throw new HttpError(404, 'This photo is still being copied. Try again in a minute.');
    const conf = await rpc('svc_drive_get_config');
    bytes = await driveBytes(await googleToken(conf?.refresh_token), v.drive_file_id);
  }
  return new Response(bytes, { status: 200, headers: { ...CORS, 'Content-Type': 'application/octet-stream', 'Cache-Control': 'private, max-age=3600' } });
}

// ---------- OAuth connect flow ----------
async function connect(req, body) {
  const me = await requireAdmin(req);
  const c = cfg();
  if (!c.clientId || !c.clientSecret) throw new HttpError(500, 'GOOGLE_CLIENT_ID / GOOGLE_CLIENT_SECRET are not set in Edge Function secrets');
  let ret;
  try { ret = new URL(String(body.return_url || '')); } catch { throw new HttpError(400, 'Invalid return address'); }
  const state = await rpc('svc_oauth_state_create', { p_employee_id: me.employee_id, p_return_url: ret.toString() });
  const p = new URLSearchParams({
    client_id: c.clientId, redirect_uri: `${functionUrl()}/callback`, response_type: 'code', scope: SCOPE,
    access_type: 'offline', prompt: 'consent', include_granted_scopes: 'false', state,
  });
  return json(200, { auth_url: `https://accounts.google.com/o/oauth2/v2/auth?${p}`, redirect_uri: `${functionUrl()}/callback` });
}

function page(title, text) {
  const esc = (s) => String(s).replace(/[&<>"]/g, (ch) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[ch]));
  return new Response(`<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">`
    + `<title>${esc(title)}</title><body style="font-family:system-ui;padding:32px;max-width:520px;margin:auto">`
    + `<h2>${esc(title)}</h2><p>${esc(text)}</p></body>`, { status: 400, headers: { 'Content-Type': 'text/html; charset=utf-8' } });
}

function backTo(returnUrl, params) {
  const u = new URL(returnUrl);
  for (const [k, v] of Object.entries(params)) u.searchParams.set(k, v);
  return new Response(null, { status: 302, headers: { Location: u.toString() } });
}

async function callback(url) {
  const state = url.searchParams.get('state') || '';
  const st = state ? await rpc('svc_oauth_state_consume', { p_state: state }) : null;
  if (!st) return page('Link expired', 'This Google Drive connection link is invalid or has expired. Go back to the app and tap “Connect Google Drive” again.');
  if (url.searchParams.get('error')) return backTo(st.return_url, { drive: 'error', reason: url.searchParams.get('error') });
  const c = cfg();
  try {
    const r = await fetchRetry('https://oauth2.googleapis.com/token', {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ code: url.searchParams.get('code') || '', client_id: c.clientId, client_secret: c.clientSecret,
                                  redirect_uri: `${functionUrl()}/callback`, grant_type: 'authorization_code' }),
    });
    const tok = await readJson(r);
    if (!r.ok || !tok.access_token) throw new Error(tok.error || `token exchange failed (${r.status})`);
    if (!tok.refresh_token) throw new Error('no_refresh_token');
    if (tok.scope && !String(tok.scope).split(' ').includes(SCOPE)) throw new Error('drive_permission_not_granted');
    const about = await readJson(await fetchRetry(`${DRIVE}/about?fields=user(emailAddress)`, { headers: authz(tok.access_token) }));
    await rpc('svc_drive_save_connection', {
      p_refresh_token: tok.refresh_token, p_account_email: about.user?.emailAddress || null,
      p_employee_id: st.employee_id, p_function_url: functionUrl(), p_function_apikey: c.publishableKey,
    });
    await ensureFolder(tok.access_token, null);
    return backTo(st.return_url, { drive: 'connected' });
  } catch (e) {
    return backTo(st.return_url, { drive: 'error', reason: String(e.message || e).slice(0, 120) });
  }
}

async function disconnect(req) {
  await requireAdmin(req);
  const conf = await rpc('svc_drive_get_config');
  if (conf?.refresh_token) {
    await fetch('https://oauth2.googleapis.com/revoke', {
      method: 'POST', headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ token: conf.refresh_token }),
    }).catch(() => {});
  }
  await rpc('svc_drive_clear');
  return json(200, { status: 'disconnected', note: 'Existing backup files were kept in your Google Drive.' });
}

async function listFiles(req) {
  await requireAdmin(req);
  const conf = await rpc('svc_drive_get_config');
  const token = await googleToken(conf?.refresh_token);
  const folderId = await ensureFolder(token, conf?.folder_id);
  const files = await backupFolderFiles(token, folderId);
  const ret = await rpc('svc_backup_retention').catch(() => null);
  return json(200, { folder_id: folderId, files, auto_delete: !!ret?.auto_delete, keep_days: ret?.keep_days ?? null });
}

async function download(req, body) {
  await requireAdmin(req);
  const conf = await rpc('svc_drive_get_config');
  const token = await googleToken(conf?.refresh_token);
  const folderId = await ensureFolder(token, conf?.folder_id);
  const id = String(body.file_id || '');
  if (!/^[A-Za-z0-9_-]{5,200}$/.test(id)) throw new HttpError(400, 'Invalid file id');
  const m = await fetchRetry(`${DRIVE}/files/${encodeURIComponent(id)}?fields=id,name,parents,trashed`, { headers: authz(token) });
  const meta = await readJson(m);
  if (!m.ok || meta.trashed || !(meta.parents || []).includes(folderId)) throw new HttpError(403, 'That file is not in the backup folder');
  const d = await fetchRetry(`${DRIVE}/files/${encodeURIComponent(id)}?alt=media`, { headers: authz(token) });
  if (!d.ok) throw new HttpError(502, `Could not download the file (${d.status})`);
  return json(200, { name: meta.name, content: await d.text() });
}

// ---------- entry point ----------
async function handle(req) {
  if (req.method === 'OPTIONS') return new Response(null, { status: 204, headers: CORS });
  const url = new URL(req.url);
  if (req.method === 'GET' && url.pathname.endsWith('/callback')) return callback(url);
  if (req.method !== 'POST') return json(405, { error: 'Method not allowed' });

  const body = await req.json().catch(() => ({}));
  const cronToken = req.headers.get('x-cron-token');
  if (cronToken) {
    if (body.action === 'photos' || body.action === 'cleanup') {
      if (!(await rpc('svc_check_cron_token', { p_token: cronToken }).catch(() => false))) throw new HttpError(401, 'Invalid scheduler token');
      return json(200, { photos: await syncPhotos() });
    }
    if (body.action === 'prune') {
      if (!(await rpc('svc_check_cron_token', { p_token: cronToken }).catch(() => false))) throw new HttpError(401, 'Invalid scheduler token');
      const conf = await rpc('svc_drive_get_config');
      if (!conf?.refresh_token) return json(200, { pruned: 0 });
      const token = await googleToken(conf.refresh_token);
      return json(200, { pruned: await prune(token, await ensureFolder(token, conf.folder_id)) });
    }
    const trigger = body.trigger === 'scheduled' ? 'scheduled' : 'auto_change';
    const r = await backupLoop(trigger, { cronToken });
    const photos = await syncPhotos().catch((e) => ({ status: 'failed', error: String(e?.message || e) }));
    return json(200, { ...r, photos });
  }
  switch (body.action) {
    case 'photos': {
      await requireMember(req);
      return json(200, { photos: await syncPhotos() });
    }
    case 'photo': return servePhoto(req, body);
    case 'connect': return connect(req, body);
    case 'backup_now': {
      const me = await requireAdmin(req);
      return json(200, await runBackup('manual', { requestedBy: me.employee_id }));
    }
    case 'changed': {
      const me = await requireMember(req);
      const r = await backupLoop('app_change', { requestedBy: me.employee_id });
      const photos = await syncPhotos().catch((e) => ({ status: 'failed', error: String(e?.message || e) }));
      return json(200, { ...r, photos });
    }
    case 'list': return listFiles(req);
    case 'delete_files': return deleteFiles(req, body);
    case 'download': return download(req, body);
    case 'disconnect': return disconnect(req);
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
