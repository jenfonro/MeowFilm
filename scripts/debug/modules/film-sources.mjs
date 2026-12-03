import { readFileSync } from 'node:fs';
import { basename, resolve } from 'node:path';

async function call(endpoint, path, body) { const r = await fetch(`${endpoint}${path}`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) }); const v = await r.json(); if (!r.ok) throw new Error(JSON.stringify(v)); return v.data; }
async function get(endpoint, path) { const r = await fetch(`${endpoint}${path}`); const v = await r.json(); if (!r.ok) throw new Error(JSON.stringify(v)); return v.data; }
const invoke = async (endpoint, method, input = {}) => { const res = await call(endpoint, '/debug/v1/runtime/invoke', { method, input }); return res?.response?.value; };
const action = (endpoint, command, fields = {}) => call(endpoint, '/debug/v1/ui/action', { action: 'setting.action', params: { domain: 'film', command, ...fields } });
const statusRows = value => value?.instances ?? [];
export async function catWait({ endpoint, id, accountSyncRev, timeout = 45000 }) { const end = Date.now() + timeout; while (Date.now() < end) { const data = await invoke(endpoint, 'cat.script.status', {}); const rows = statusRows(data); const inst = id ? rows.find(x => x.installationId === id) : null; const bad = id ? inst?.state === 'failed' ? inst : null : rows.find(x => x.enabled && x.state === 'failed'); if (bad) throw new Error(bad.error ?? 'Cat script failed'); const ready = id ? inst?.state === 'ready' : rows.filter(x => x.enabled).every(x => x.state === 'ready'); const syncReady = accountSyncRev === undefined || Number(data?.accountSync?.revision ?? 0) >= accountSyncRev; if (ready && syncReady) return data; await new Promise(r => setTimeout(r, 250)); } throw new Error('Timed out waiting for cat scripts'); }
export async function filmSites({ endpoint, mode, keys = [], installationId }) { if (mode === 'list') return action(endpoint, 'video.list', installationId ? { installationId } : {}); const fields = { ...(installationId ? { installationId } : {}), ...(mode === 'only' ? { onlySiteKeys: keys } : mode === 'enable' ? { enableSiteKeys: keys } : { disableSiteKeys: keys }) }; return action(endpoint, 'video.set_enabled', fields); }
export async function catImport({ endpoint, sourceUrl, file, name, id, replace = false, onlySites, timeout = 45000, noWait = false }) {
  const health = await get(endpoint, '/debug/v1/health');
  const platform = health?.platform;
  const current = await invoke(endpoint, 'cat.script.status', {}); const rows = statusRows(current);
  const existing = rows.find(x => (id && x.installationId === id) || (!id && sourceUrl && x.sourceType === 'network' && x.sourceUrl === sourceUrl));
  if (existing && !replace && !file && existing.enabled === true && existing.state === 'ready') {
    id = existing.installationId; await action(endpoint, 'refresh_sources');
  } else {
    if (existing && (replace || file || existing.state === 'failed' || (id && existing.installationId !== id))) await action(endpoint, 'cat.delete', { installationId: existing.installationId });
    let result;
    if (file) {
      const abs = resolve(file);
      result = await action(endpoint, 'cat.import', { ...(id ? { installationId: id } : {}), ...(name ? { name } : {}), ...(platform === 'windows' ? { sourceType: 'local', filePath: abs } : { sourceType: 'local', source: readFileSync(abs, 'utf8'), fileName: basename(abs) }) });
    } else result = await action(endpoint, 'cat.import', { ...(id ? { installationId: id } : {}), ...(name ? { name } : {}), sourceType: 'network', sourceUrl });
    id = result?.result?.installationId ?? result?.data?.result?.installationId ?? result?.installationId ?? id;
    if (!id) {
      const updated = await invoke(endpoint, 'cat.script.status', {});
      id = statusRows(updated).find(x => (sourceUrl && x.sourceUrl === sourceUrl) || (name && x.name === name))?.installationId;
    }
    if (!noWait) await catWait({ endpoint, id, timeout });
    await action(endpoint, 'refresh_sources');
  }
  if (onlySites?.length) await filmSites({ endpoint, mode: 'only', keys: onlySites, installationId: id });
  return { installationId: id, status: existing ?? null };
}
