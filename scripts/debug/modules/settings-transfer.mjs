import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';

async function jsonRequest(endpoint, method, path, body) {
  const response = await fetch(`${endpoint}${path}`, { method, ...(body === undefined ? {} : { headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) }) });
  const value = await response.json(); if (!response.ok) throw new Error(JSON.stringify(value)); return value;
}

async function withSettingsRoute(endpoint, callback) {
  const health = await jsonRequest(endpoint, 'GET', '/debug/v1/health');
  const state = await jsonRequest(endpoint, 'GET', '/debug/v1/ui/state');
  const opened = health.data?.platform === 'windows' && state.data?.target !== 'settings.general';
  if (!opened) return callback();
  await jsonRequest(endpoint, 'POST', '/debug/v1/nav/open', { target: 'settings.general', params: { section: 'data' } });
  try { return await callback(); }
  finally { await jsonRequest(endpoint, 'POST', '/debug/v1/nav/back', {}); }
}

async function action(endpoint, command, path) {
  return jsonRequest(endpoint, 'POST', '/debug/v1/ui/action', { action: 'setting.action', params: { domain: 'general', command, path } });
}

export async function exportSettings({ endpoint, out }) {
  let temporary;
  const destination = out ? resolve(out) : (temporary = join(mkdtempSync(join(tmpdir(), 'meowfilm-settings-')), 'settings.json'));
  mkdirSync(dirname(destination), { recursive: true });
  try {
    await withSettingsRoute(endpoint, () => action(endpoint, 'export_settings', destination));
    const settings = JSON.parse(readFileSync(destination, 'utf8'));
    if (!out) return settings;
    return { path: destination };
  } finally { if (temporary) rmSync(dirname(temporary), { recursive: true, force: true }); }
}

export async function importSettings({ endpoint, source }) {
  let temporaryDirectory;
  let path;
  if (source === '@-') {
    temporaryDirectory = mkdtempSync(join(tmpdir(), 'meowfilm-settings-'));
    path = join(temporaryDirectory, 'settings.json');
    writeFileSync(path, readFileSync(0), { mode: 0o600 });
  } else path = resolve(source);
  try { return await withSettingsRoute(endpoint, () => action(endpoint, 'import_settings', path)); }
  finally { if (temporaryDirectory) rmSync(temporaryDirectory, { recursive: true, force: true }); }
}
