#!/usr/bin/env node
import { execFileSync } from 'node:child_process';
import { mkdirSync, readFileSync, writeFileSync, rmSync, existsSync, statSync, readdirSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { relative, isAbsolute } from 'node:path';
import { homedir } from 'node:os';
import { fileURLToPath } from 'node:url';
import { launch } from './debug/launcher.mjs';
import { runBatch, readBatch } from './debug/batch.mjs';
import { output as writeOutput } from './debug/output.mjs';
import { waitPlayback } from './debug/modules/playback.mjs';
import { filmSites, catImport, catWait } from './debug/modules/film-sources.mjs';
import { waitSearch } from './debug/modules/film-search.mjs';
import { exportSettings, importSettings } from './debug/modules/settings-transfer.mjs';
import { releaseWindowsSession, listWindowsSessions } from './debug/win-registry.mjs';
import { releaseSimulator, terminateApp } from './debug/ios-sim-pool.mjs';

const DEFAULT_IOS_BUNDLE_ID = 'dev.meowfilm.aggregate';
const DEFAULT_IOS_DEBUG_REL = 'Library/Application Support/meowfilm-debug';

class CliError extends Error {
  constructor(message, { exitCode = 1, details } = {}) {
    super(message);
    this.exitCode = exitCode;
    this.details = details;
  }
}

let outputOptions = {};
let activeToken = null;

function parseScalar(raw) {
  if (raw === 'true') return true;
  if (raw === 'false') return false;
  if (raw === 'null') return null;
  if (/^-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?$/.test(raw)) {
    const n = Number(raw);
    if (Number.isFinite(n)) return n;
  }
  if ((raw.startsWith('{') && raw.endsWith('}')) || (raw.startsWith('[') && raw.endsWith(']'))) {
    try { return JSON.parse(raw); } catch { /* Keep string literal. */ }
  }
  return raw;
}

const STRING_PARAM_KEYS = new Set([
  'id', 'itemId', 'sectionId', 'attemptId', 'bookId', 'sourceId', 'sessionId',
  'resourceId', 'target', 'route', 'provider', 'quality', 'aspect', 'scale',
  'domain', 'state', 'sub', 'event', 'cat', 'opId', 'traceId', 'window',
  'query', 'group', 'key', 'verb', 'kind', 'confirm', 'section', 'tab',
  'channelKey', 'remoteId', 'platform', 'submode', 'title', 'label',
]);

function parseKeyValue(token) {
  const idx = token.indexOf('=');
  if (idx <= 0) throw new CliError(`Invalid --param value (expected key=value): ${token}`);
  const key = token.slice(0, idx);
  const raw = token.slice(idx + 1);
  if (STRING_PARAM_KEYS.has(key)) return [key, raw];
  return [key, parseScalar(raw)];
}

function parseIndexOrId(raw) {
  if (/^(?:0|[1-9][0-9]*)$/.test(raw)) return { index: Number(raw) };
  return { id: raw };
}

function parseBoolFlag(value, name) {
  if (value === true || value === 'true' || value === '1') return true;
  if (value === false || value === 'false' || value === '0') return false;
  throw new CliError(`Invalid boolean for ${name}: ${value}`);
}

function parseStrictBoolFlag(value, name) {
  if (value === 'true') return true;
  if (value === 'false') return false;
  throw new CliError(`Invalid boolean for ${name}: ${value}`);
}

function parseIntFlag(value, name, { min = 0, max = Number.MAX_SAFE_INTEGER } = {}) {
  const n = Number(value);
  if (!Number.isSafeInteger(n) || n < min || n > max) {
    throw new CliError(`Invalid integer for ${name}: ${value}`);
  }
  return n;
}

function isJsonPayloadToken(token) {
  const trimmed = token.trim();
  return trimmed.startsWith('{') || trimmed.startsWith('@');
}

function parseJsonObject(raw, label) {
  let text = raw;
  let stdin = false;
  if (raw.startsWith('@')) {
    const ref = raw.slice(1);
    if (!ref) throw new CliError(`Missing file path after @ for ${label}`);
    if (ref === '-') {
      stdin = true;
      try {
        text = readFileSync(0, 'utf8');
      } catch (error) {
        throw new CliError(`Cannot read ${label} from stdin: ${error.message}`);
      }
    } else {
      const filePath = resolve(ref);
      try {
        text = readFileSync(filePath, 'utf8');
      } catch (error) {
        throw new CliError(`Cannot read ${label} file ${filePath}: ${error.message}`);
      }
    }
  }
  try {
    const value = JSON.parse(text);
    if (value === null || typeof value !== 'object' || Array.isArray(value)) {
      throw new Error('Expected JSON object');
    }
    return value;
  } catch (error) {
    throw new CliError(stdin ? `Invalid JSON object for ${label} from stdin` :
      `Invalid JSON object for ${label}: ${error.message}`);
  }
}

function parseArgs(argv) {
  const global = {
    endpoint: null,
    token: null,
    target: null,
    debugDir: null,
    udid: null,
    device: null,
    bundleId: DEFAULT_IOS_BUNDLE_ID,
    jsonOutput: false,
    help: false,
  };
  const positionals = [];
  const options = new Map();
  const params = [];
  let payloadJson = null;

  const pushOption = (key, value) => {
    if (!options.has(key)) options.set(key, []);
    options.get(key).push(value);
  };

  const valueFlags = new Set([
    'endpoint', 'token', 'target', 'debug-dir', 'udid', 'device', 'bundle-id', 'out', 'attachment', 'include-personal-data', 'include-music-accounts',
    'section', 'param', 'timeout', 'max-items', 'max-depth', 'visible-only',
    'domain', 'tab', 'limit', 'since-seq', 'level', 'sub', 'event', 'op',
    'trace', 'q', 'interval', 'session', 'out', 'input', 'db', 'params', 'max-rows',
    'mode', 'duration', 'kind', 'save', 'modules', 'inline-limit', 'event-limit',
    'first-chance', 'json-params', 'window', 'data-mode', 'data-root', 'seed-from', 'seed-settings', 'ready-timeout', 'lock-timeout', 'exe', 'app', 'execution-id', 'run-id', 'select', 'max-bytes', 'max-width', 'min-pictures', 'min-position', 'stage', 'state', 'id', 'file', 'url', 'name', 'only-sites', 'only', 'enable', 'disable', 'installation-id', 'session-id', 'min-cards', 'site', 'actions', 'max-audio-tracks', 'min-audio-tracks', 'min-subtitle-tracks', 'launch-mode', 'port', 'evidence-dir', 'launch-json', 'account-sync-rev', 'session', 'kind',
  ]);

  for (let i = 0; i < argv.length; i++) {
    const token = argv[i];
    if (token === '--') {
      positionals.push(...argv.slice(i + 1));
      break;
    }
    if (token === '-h' || token === '--help') {
      global.help = true;
      continue;
    }
    if (token === '-n') {
      if (i + 1 >= argv.length) throw new CliError('Missing value for -n');
      pushOption('limit', argv[++i]);
      continue;
    }
    if (!token.startsWith('--')) {
      positionals.push(token);
      continue;
    }
    const eq = token.indexOf('=');
    const key = eq >= 0 ? token.slice(2, eq) : token.slice(2);
    let value = eq >= 0 ? token.slice(eq + 1) : undefined;

    if (key === 'json') {
      if (value !== undefined) {
        payloadJson = value;
        continue;
      }
      const next = argv[i + 1];
      const cmd = positionals[0];
      if (next && ['invoke', 'action', 'wait', 'novel', 'open', 'playback'].includes(cmd) &&
          isJsonPayloadToken(next) && payloadJson === null) {
        payloadJson = argv[++i];
      } else {
        global.jsonOutput = true;
      }
      continue;
    }

    if (valueFlags.has(key)) {
      if (value === undefined) {
        if (i + 1 >= argv.length || (['session-id', 'attachment'].includes(key) && argv[i + 1].startsWith('--'))) throw new CliError(`Missing value for --${key}`);
        value = argv[++i];
      }
      if (key === 'endpoint') global.endpoint = value;
      else if (key === 'token') global.token = value;
      else if (key === 'target') global.target = value;
      else if (key === 'debug-dir') global.debugDir = value;
      else if (key === 'udid') global.udid = value;
      else if (key === 'device') global.device = value;
      else if (key === 'bundle-id') global.bundleId = value;
      else if (key === 'param') params.push(value);
      else pushOption(key, value);
      continue;
    }

    // Boolean switches
    pushOption(key, value === undefined ? true : value);
  }

  const getOpt = key => {
    const list = options.get(key);
    return list && list.length ? list[list.length - 1] : undefined;
  };

  return { global, command: positionals[0] ?? null, args: positionals.slice(1), getOpt, options, params, payloadJson };
}

function readActiveSessionControlUrl(sessionFile) {
  let raw;
  try {
    raw = readFileSync(sessionFile, 'utf8');
  } catch (error) {
    throw new CliError(`Cannot read active-session.json at ${sessionFile}: ${error.message}`);
  }
  let session;
  try {
    session = JSON.parse(raw);
  } catch (error) {
    throw new CliError(`Invalid JSON in ${sessionFile}: ${error.message}`);
  }
  if (!session || typeof session.controlUrl !== 'string' || !session.controlUrl) {
    throw new CliError(`Missing controlUrl in ${sessionFile}`);
  }
  if (session.status === 'exited') throw new CliError(`Session ${session.sessionId} already exited at ${session.endedAt ?? 'unknown time'}`);
  return session.controlUrl.replace(/\/+$/, '');
}

function discoverEndpoint(global) {
  if (global.endpoint) {
    return global.endpoint.replace(/\/+$/, '');
  }
  if (global.debugDir && !global.target) {
    return readActiveSessionControlUrl(join(resolve(global.debugDir), 'active-session.json'));
  }
  const target = global.target ?? (process.platform === 'win32' ? 'windows' : null);
  if (target === 'windows') {
    const baseDir = global.debugDir
      ? resolve(global.debugDir)
      : process.env.LOCALAPPDATA
        ? join(process.env.LOCALAPPDATA, 'meowfilm', 'aggregate-debug')
        : null;
    if (!baseDir) {
      throw new CliError('LOCALAPPDATA is not set; specify --debug-dir or --endpoint');
    }
    return readActiveSessionControlUrl(join(baseDir, 'active-session.json'));
  }
  if (target === 'ios-sim') {
    const udid = global.udid || 'booted';
    let container;
    try {
      container = execFileSync('xcrun', ['simctl', 'get_app_container', udid, global.bundleId, 'data'], {
        encoding: 'utf8',
        stdio: ['ignore', 'pipe', 'pipe'],
      }).trim();
    } catch (error) {
      throw new CliError(`Failed to locate iOS simulator container (${udid}, ${global.bundleId}): ${error.stderr?.toString?.() || error.message}`);
    }
    return readActiveSessionControlUrl(join(container, DEFAULT_IOS_DEBUG_REL, 'active-session.json'));
  }
  if (target === 'ios-device') {
    throw new CliError('Online commands for --target ios-device require --endpoint http://<device-ip>:<port>');
  }
  throw new CliError('No target discovered. Provide --endpoint, --debug-dir, or --target <windows|ios-sim|ios-device>.');
}

function localDebugDirectory(global) {
  if (global.debugDir) return resolve(global.debugDir);
  if (process.platform === 'win32' && process.env.LOCALAPPDATA) return join(process.env.LOCALAPPDATA, 'meowfilm', 'aggregate-debug');
  if (global.target === 'ios-sim' && process.platform === 'darwin') {
    const container = execFileSync('xcrun', ['simctl', 'get_app_container', global.udid || 'booted', global.bundleId, 'data'], { encoding: 'utf8' }).trim();
    return join(container, DEFAULT_IOS_DEBUG_REL);
  }
  return null;
}

function offlineSession(global, sessionOverride, { allowNonExited = false } = {}) {
  if (global.endpoint) return null;
  const debugDir = localDebugDirectory(global);
  if (!debugDir) return null;
  const activePath = join(debugDir, 'active-session.json');
  if (!existsSync(activePath)) return null;
  const active = JSON.parse(readFileSync(activePath, 'utf8'));
  if (!sessionOverride && !allowNonExited && active.status !== 'exited') return null;
  const sessionId = sessionOverride ?? active.sessionId;
  return { debugDir, sessionId, sessionDir: join(debugDir, 'sessions', sessionId) };
}

function cleanDebugTemp({ global, runEntry, localSessionDir }) {
  const developerRoot = process.env.MEOWFILM_DEVELOPER_ROOT || (process.platform === 'win32' ? 'E:/Developer' : join(homedir(), 'Developer'));
  const tempRoot = resolve(join(developerRoot, 'temp/meowfilm-debug'));
  const activeDebugDir = global.debugDir || runEntry?.debugDir || (localSessionDir ? dirname(dirname(localSessionDir)) : null);
  const resolvedDebugDir = activeDebugDir ? resolve(activeDebugDir) : null;
  const rel = resolvedDebugDir ? relative(tempRoot, resolvedDebugDir) : '';
  if (!resolvedDebugDir || !rel || rel.startsWith('..') || isAbsolute(rel)) throw new CliError('--clean-temp requires a debug directory inside temp/meowfilm-debug');
  rmSync(dirname(resolvedDebugDir), { recursive: true, force: true });
}

async function requestJson(endpoint, method, path, body, token = activeToken) {
  const url = `${endpoint}${path}`;
  const init = {
    method,
    headers: { ...(body !== undefined ? { 'content-type': 'application/json' } : {}), ...(token ? { 'X-Meow-Debug-Token': token } : {}) },
    ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
  };
  let response;
  try {
    response = await fetch(url, init);
  } catch (error) {
    throw new CliError(`HTTP request failed (${method} ${url}): ${error.message}`);
  }
  const text = await response.text();
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    throw new CliError(`Non-JSON response (${response.status}) from ${method} ${url}: ${text.slice(0, 200)}`);
  }
  if (!response.ok || parsed?.ok === false) {
    const code = parsed?.error?.code ?? `HTTP_${response.status}`;
    const message = parsed?.error?.message ?? text.slice(0, 200);
    throw new CliError(`${code}: ${message}`, { details: parsed });
  }
  return parsed;
}

async function requestBinary(endpoint, path, token = activeToken) {
  const url = `${endpoint}${path}`;
  let response;
  try {
    response = await fetch(url, { method: 'GET', headers: token ? { 'X-Meow-Debug-Token': token } : {} });
  } catch (error) {
    throw new CliError(`HTTP request failed (GET ${url}): ${error.message}`);
  }
  if (!response.ok) {
    const text = await response.text().catch(() => '');
    let parsed = null;
    try { parsed = JSON.parse(text); } catch { /* ignore */ }
    const code = parsed?.error?.code ?? `HTTP_${response.status}`;
    const msg = parsed?.error?.message ?? text.slice(0, 200);
    throw new CliError(`${code}: ${msg}`, { details: parsed });
  }
  const buffer = Buffer.from(await response.arrayBuffer());
  return { buffer, headers: response.headers, status: response.status };
}

function printResult(envelope, { jsonOutput, format, outputOptions: selectedOutput = outputOptions } = {}) {
  if (selectedOutput.out || selectedOutput.select || selectedOutput.redactUrls) {
    const value = jsonOutput ? envelope : envelope?.data ?? envelope;
    writeOutput(value, selectedOutput);
    return;
  }
  if (jsonOutput) {
    process.stdout.write(`${JSON.stringify(envelope, null, 2)}\n`);
    return;
  }
  if (typeof format === 'function') {
    const text = format(envelope?.data ?? envelope);
    if (typeof text === 'string') {
      process.stdout.write(text.endsWith('\n') ? text : `${text}\n`);
      return;
    }
  }
  process.stdout.write(`${JSON.stringify(envelope?.data ?? envelope, null, 2)}\n`);
}

function buildParamsMap(paramPairs, jsonRaw) {
  const out = jsonRaw ? parseJsonObject(jsonRaw, '--json') : {};
  for (const item of paramPairs) {
    const [k, v] = parseKeyValue(item);
    out[k] = v;
  }
  return out;
}

function formatLogLine(entry) {
  const ts = entry.ts ?? '';
  const lvl = (entry.level ?? 'info').toUpperCase().padEnd(5);
  const proc = entry.proc ?? '?';
  const cat = entry.cat ?? '';
  const sub = entry.sub ?? '';
  const ev = entry.event ?? '';
  const dur = entry.durationMs !== undefined ? ` (${entry.durationMs}ms)` : '';
  const op = entry.opId ? ` op=${entry.opId}` : '';
  const err = entry.error ? ` ERR=${entry.error.code ?? entry.error.type ?? ''}:${entry.error.message ?? ''}` : '';
  const data = entry.data === undefined ? '' : ` data=${JSON.stringify(entry.data).replace(/\s+/g, ' ').slice(0, 160)}`;
  return `[${entry.seq ?? '-'}] ${ts} ${lvl} ${proc}/${cat}:${sub} ${ev}${dur}${op}${err}${data}`;
}

function extractBlobRefsFromJsonl(text) {
  const refs = new Set();
  for (const line of text.split('\n')) {
    if (!line.trim()) continue;
    try {
      const record = JSON.parse(line);
      const stack = [record];
      while (stack.length) {
        const current = stack.pop();
        if (!current || typeof current !== 'object') continue;
        if (typeof current.$blob === 'string' && current.$blob.startsWith('blobs/') && !current.$blob.includes('..')) {
          refs.add(current.$blob);
        }
        if (typeof current.relativePath === 'string' &&
            (current.relativePath.startsWith('dumps/') || current.relativePath.startsWith('screenshots/')) &&
            !current.relativePath.includes('..')) {
          refs.add(current.relativePath);
        }
        for (const value of Object.values(current)) {
          if (value && typeof value === 'object') stack.push(value);
        }
      }
    } catch { /* Skip malformed line. */ }
  }
  return refs;
}

async function expandBlobRefs(value, endpoint, debugDir, sessionId) {
  if (Array.isArray(value)) return Promise.all(value.map(item => expandBlobRefs(item, endpoint, debugDir, sessionId)));
  if (value && typeof value === 'object') {
    if (typeof value.$blob === 'string') {
      const rel = value.$blob.replace(/^\//, ''); const hash = rel.match(/([a-f0-9]{64})/i)?.[1];
      if (!hash) return value;
      if (debugDir) {
        const activeId = sessionId ?? (() => { try { return JSON.parse(readFileSync(join(resolve(debugDir), 'active-session.json'), 'utf8')).sessionId; } catch { return null; } })();
        if (activeId) {
          const base = join(resolve(debugDir), 'sessions', activeId, 'blobs');
          try { return JSON.parse(readFileSync(join(base, `${hash}.json`), 'utf8')); } catch {}
          try { return readFileSync(join(base, `${hash}.txt`), 'utf8'); } catch {}
        }
      }
      try { const { buffer } = await requestBinary(endpoint, `/debug/v1/blobs/${hash}${sessionId ? `?sessionId=${encodeURIComponent(sessionId)}` : ''}`); const text = buffer.toString('utf8'); try { return JSON.parse(text); } catch { return text; } } catch { return value; }
    }
    return Object.fromEntries(await Promise.all(Object.entries(value).map(async ([key,item]) => [key, await expandBlobRefs(item, endpoint, debugDir, sessionId)])));
  }
  return value;
}

async function pullOfflineIosDevice({ global, sessionId, outDir }) {
  if (!global.device) {
    throw new CliError('Offline pull for --target ios-device requires --device <id>');
  }
  const targetDir = resolve(outDir);
  mkdirSync(targetDir, { recursive: true });
  const remoteSource = sessionId
    ? `${DEFAULT_IOS_DEBUG_REL}/sessions/${sessionId}`
    : DEFAULT_IOS_DEBUG_REL;
  try {
    execFileSync('xcrun', [
      'devicectl', 'device', 'copy', 'from',
      '--device', global.device,
      '--domain-type', 'appDataContainer',
      '--domain-identifier', global.bundleId,
      '--source', remoteSource,
      '--destination', targetDir,
    ], { stdio: 'inherit' });
  } catch (error) {
    throw new CliError(`devicectl copy failed: ${error.message}`);
  }
  return { mode: 'devicectl', device: global.device, source: remoteSource, destination: targetDir };
}

async function pullOnlineSession({ endpoint, sessionId, outDir }) {
  const targetDir = resolve(outDir);
  mkdirSync(targetDir, { recursive: true });
  const sessionsEnv = await requestJson(endpoint, 'GET', '/debug/v1/sessions');
  const sessions = Array.isArray(sessionsEnv.data) ? sessionsEnv.data : (sessionsEnv.data?.sessions ?? []);
  let selected = sessionId
    ? sessions.find(item => item.sessionId === sessionId || item.id === sessionId)
    : sessions.find(item => item.active) ?? sessions[0];
  const resolvedId = sessionId ?? selected?.sessionId ?? selected?.id ?? null;
  const sessionQuery = resolvedId ? `?sessionId=${encodeURIComponent(resolvedId)}` : '';

  const downloaded = [];
  const missing = [];
  const tryDownload = async (relPath, { optional = false } = {}) => {
    if (typeof relPath !== 'string' || !relPath || relPath.startsWith('/') || relPath.split('/').includes('..')) {
      missing.push(String(relPath));
      return null;
    }
    const encoded = relPath.split('/').map(encodeURIComponent).join('/');
    try {
      const { buffer } = await requestBinary(endpoint, `/debug/v1/files/${encoded}${sessionQuery}`);
      const dest = join(targetDir, ...relPath.split('/'));
      mkdirSync(dirname(dest), { recursive: true });
      writeFileSync(dest, buffer);
      downloaded.push({ path: relPath, bytes: buffer.byteLength });
      return buffer;
    } catch {
      if (!optional) missing.push(relPath);
      return null;
    }
  };

  await tryDownload('session.json');

  const blobRefs = new Set();
  const knownFiles = new Set();
  if (Array.isArray(selected?.files)) {
    for (const rel of selected.files) {
      if (typeof rel === 'string' && rel) knownFiles.add(rel);
    }
  }
  const catEnv = await requestJson(endpoint, 'GET', `/debug/v1/logs/categories${sessionQuery}`);
  const categories = Array.isArray(catEnv.data)
    ? catEnv.data
    : Array.isArray(catEnv.data?.categories) ? catEnv.data.categories : [];
  for (const item of categories) {
    if (typeof item === 'string') {
      if (item) knownFiles.add(`logs/${item}.jsonl`);
      continue;
    }
    if (typeof item?.file === 'string' && item.file) {
      knownFiles.add(item.file);
      continue;
    }
    const name = item?.cat ?? item?.category ?? item?.name;
    if (name) knownFiles.add(`logs/${name}.jsonl`);
  }
  // Child stdout/stderr logs exist only where the platform captures them (Windows).
  const platformLogs = ['logs/runtime-node.stdout.log', 'logs/runtime-node.stderr.log'];
  for (const rel of platformLogs) if (!knownFiles.has(rel)) await tryDownload(rel, { optional: true });

  for (const rel of knownFiles) {
    const buf = await tryDownload(rel);
    if (buf && rel.endsWith('.jsonl')) {
      for (const ref of extractBlobRefsFromJsonl(buf.toString('utf8'))) blobRefs.add(ref);
    }
  }
  // An externalized JSON event body may itself reference folded string/binary blobs.
  for (const rel of blobRefs) {
    if (knownFiles.has(rel)) continue;
    const buf = await tryDownload(rel);
    if (!buf) continue;
    if (rel.endsWith('.json')) {
      for (const ref of extractBlobRefsFromJsonl(buf.toString('utf8'))) blobRefs.add(ref);
    }
  }
  const result = { mode: 'http', endpoint, sessionId: resolvedId, destination: targetDir, files: downloaded };
  if (missing.length) {
    throw new CliError(`PULL_INCOMPLETE: ${missing.length} referenced file(s) could not be downloaded: ${missing.join(', ')}`, {
      details: { ok: false, error: { code: 'PULL_INCOMPLETE', message: 'Referenced files could not be downloaded', details: { ...result, missing } } },
    });
  }
  return result;
}

function printUsage() {
  const usage = `MeowFilm Unified Debug CLI (scripts/debug.mjs)

Usage:
  node scripts/debug.mjs [global-options] <command> [command-options]

Global options:
  --endpoint <url>              Explicit Control API URL (e.g. http://127.0.0.1:19777)
  --target <windows|ios-sim|ios-device>
  --debug-dir <path>            Explicit debug root containing active-session.json
  --udid <udid>                 iOS simulator UDID (default: booted)
  --device <id>                 iOS device identifier (for devicectl offline pull)
  --bundle-id <id>              iOS app bundle ID (default: ${DEFAULT_IOS_BUNDLE_ID})
  --out <path> --select <paths> --redact-urls
  --max-bytes <n> --max-width <px> (screenshot output limits)
  --json                        Output raw JSON response envelope
  -h, --help                    Show this help

Commands:
  launch --target <windows|ios-sim> [--seed-from <dir|default>] [--data-mode <isolated|default>]
  registry --target <windows|ios-sim>
  batch <steps.json|@file|->
  settings-export [--out <settings.json>] [--include-personal-data <true|false>] [--include-music-accounts <true|false>] | settings-import <settings.json|@->
  cat-import (--url <url>|--file <path>) | cat-wait | film-sites --list|--only <csv>|--enable <csv>|--disable <csv>
  wait-search [--session-id <sessionId>] [--min-cards <n>]
  wait-search --release --session-id <sessionId> --attachment <attachmentId> [--min-cards <n>]
  wait-playback [--domain film|music] [--min-pictures <n>]
  status                                         Health + current UI state
  caps                                           Platform capabilities
  config [--modules <csv>] [--inline-limit <n>] [--event-limit <n>] [--first-chance <bool>]
  open <target> [--section <s>] [--param k=v] [--json '<obj>'|@<file>|@-] [--wait-idle] [--timeout <ms>]
  back | forward | refresh
  state | content [--max-items <n>] [--include-raw] | tree [--max-depth <n>] [--window <name>] [--all] | images
  click-item <sectionIndexOrId> <itemIndexOrId> [verb] [--wait-idle] [--timeout <ms>]
  click-row <indexOrId> [verb] [--wait-idle] [--timeout <ms>]
  tab <group> <indexOrId> [--wait-idle] [--timeout <ms>]
  search <query> [--domain music|film|novel] [--tab <t>] [--wait-idle] [--timeout <ms>]
  action <actionName> [--param k=v] [--json '<obj>'|@<file>|@-] [--wait-idle] [--timeout <ms>]
  wait <condition> [--timeout <ms>] [--param k=v] [--json '<obj>'|@<file>|@-]
  playback [state|play|pause|toggle|stop|next|prev|seek <sec>|rate <r>|volume <v>|mute [bool]|aspect <a>|pip <start|stop>|fullscreen [bool]|panel <settings|danmaku|info|pan|quality|rate|none>|select_video_track <id>|select_audio_track <id>|select_subtitle_track <id|off>|<cmd>] [--domain music|film] [--param k=v] [--json '<obj>'|@<file>|@-]
  novel <command> [--param k=v] [--json '<obj>'|@<file>|@-]
  logs [cat] [-n 50] [--since-seq <n>] [--level <l>] [--sub <s>] [--event <e>] [--op <id>] [--trace <id>] [--q <str>] [--follow]
       [--session <id>]
  blob <sha256> [--session <id>] [--out <file>]
  invoke <method> [--json '<obj>'|@<file>|@-|--input '<obj>'|@<file>|@-] [--timeout <ms>]
  sql "<SELECT ...>" [--db data|cache] [--params '<jsonArray>'] [--max-rows <n>]
  diag <summary|threads|gc|dump|heapsnapshot|cpu-profile|exceptions> [--mode mini|heap] [--duration <ms>] [--limit <n>] [--kind <k>]
  screenshot [--window <name>] [--out <file.png>] [--save <true|false>] [--max-bytes <n>] [--max-width <px>]
  pull [--session <id>] --out <dir>
  quit [--timeout <ms>] [--allow-dirty-exit] [--run-id <id>] [--execution-id <id>] [--clean-temp]
  Global output: --out <path> --select <paths> --redact-urls
`;
  process.stdout.write(usage);
}

export async function runCli(argv = process.argv.slice(2)) {
  const parsed = parseArgs(argv);
  const { global, command, args, getOpt, params, payloadJson } = parsed;
  const sessionPath = global.debugDir ? join(resolve(global.debugDir), getOpt('session') ? 'sessions' : 'active-session.json') : null;
  if (!global.token) {
    const candidates = sessionPath ? [sessionPath] : [];
    if (getOpt('session') && global.debugDir) candidates[0] = join(resolve(global.debugDir), 'sessions', getOpt('session'), 'session.json');
    for (const path of candidates) { try { const value = JSON.parse(readFileSync(path, 'utf8')).sessionToken; if (typeof value === 'string' && value) { global.token = value; break; } } catch {} }
  }
  global.token ||= process.env.MEOWFILM_DEBUG_TOKEN || null;
  activeToken = global.token;
  outputOptions = { out: getOpt('out'), select: getOpt('select'), redactUrls: Boolean(getOpt('redact-urls')) };

  if (global.help || !command || command === 'help') {
    printUsage();
    return 0;
  }

  if (command === 'launch') {
    const target = global.target ?? getOpt('target');
    if (!target) throw new CliError('launch requires --target windows|ios-sim');
    const data = await launch({ target, options: {
      target, dataMode: getOpt('data-mode'), dataRoot: getOpt('data-root'), debugDir: global.debugDir,
      seedFrom: getOpt('seed-from'), seedSettings: getOpt('seed-settings'), exe: getOpt('exe'), app: getOpt('app'),
      udid: global.udid, bundleId: global.bundleId, port: getOpt('port') ? Number(getOpt('port')) : 0,
      launchMode: getOpt('launch-mode'), readyTimeout: getOpt('ready-timeout') ? Number(getOpt('ready-timeout')) : 45000,
      lockTimeout: getOpt('lock-timeout') ? Number(getOpt('lock-timeout')) : 300000, runId: getOpt('run-id'),
      executionId: getOpt('execution-id'), exclusiveDesktop: Boolean(getOpt('exclusive-desktop')),
      forceInstall: Boolean(getOpt('force-install')), resetAppData: Boolean(getOpt('reset-app-data')),
      noWaitRuntime: Boolean(getOpt('no-wait-runtime')),
    } });
    printResult({ ok: true, data }, { jsonOutput: true }); return 0;
  }
  if (command === 'registry') { if (!global.target) throw new CliError('registry requires --target windows|ios-sim'); if (global.target === 'windows') { const data = await listWindowsSessions(); printResult({ ok: true, data }, { jsonOutput: global.jsonOutput }); return 0; } const { simulatorRegistry } = await import('./debug/ios-sim-pool.mjs'); printResult({ ok: true, data: simulatorRegistry() }, { jsonOutput: global.jsonOutput }); return 0; }
  if (command === 'batch') {
    const config = readBatch(args[0]);
    const launchJson = getOpt('launch-json') ?? undefined;
    const pullOnFail = getOpt('pull-on-fail') === undefined ? true : parseBoolFlag(getOpt('pull-on-fail'), '--pull-on-fail');
    const pullOnExit = getOpt('pull-on-exit') === undefined ? false : parseBoolFlag(getOpt('pull-on-exit'), '--pull-on-exit');
    const quitOnExit = getOpt('quit-on-exit') === undefined ? Boolean(config.launch || launchJson) : parseBoolFlag(getOpt('quit-on-exit'), '--quit-on-exit');
    await runBatch(config, { out: getOpt('out'), evidenceDir: getOpt('evidence-dir'), pullOnExit, pullOnFail, quitOnExit, cleanTemp: Boolean(getOpt('clean-temp')), redactUrls: Boolean(getOpt('redact-urls')), launchJson, global }); return 0;
  }
  if (command === 'settings-export' || command === 'settings-import') {
    const includePersonalData = getOpt('include-personal-data') === undefined ? undefined : parseStrictBoolFlag(getOpt('include-personal-data'), '--include-personal-data');
    const includeMusicAccounts = getOpt('include-music-accounts') === undefined ? undefined : parseStrictBoolFlag(getOpt('include-music-accounts'), '--include-music-accounts');
    const endpoint = discoverEndpoint(global); const result = command === 'settings-export' ? await exportSettings({ endpoint, out: getOpt('out'), token: global.token, includePersonalData, includeMusicAccounts }) : await importSettings({ endpoint, source: args[0], token: global.token });
    printResult(result, { jsonOutput: global.jsonOutput, outputOptions: { ...outputOptions, out: undefined } }); return 0;
  }
  if (['cat-import', 'cat-wait', 'film-sites', 'wait-search', 'wait-playback'].includes(command)) {
    const release = command === 'wait-search' && parseBoolFlag(getOpt('release') ?? false, '--release');
    if (release && (!getOpt('session-id')?.trim() || !getOpt('attachment')?.trim())) {
      throw new CliError('wait-search --release requires --session-id <sessionId> and --attachment <attachmentId> from the same film.search.open response');
    }
    const endpoint = discoverEndpoint(global); let result;
    if (command === 'cat-wait') result = await catWait({ endpoint, token: global.token, id: getOpt('id'), accountSyncRev: getOpt('account-sync-rev') === undefined ? undefined : Number(getOpt('account-sync-rev')), timeout: Number(getOpt('timeout') ?? 45000) });
    else if (command === 'cat-import') result = await catImport({ endpoint, token: global.token, sourceUrl: getOpt('url'), file: getOpt('file'), name: getOpt('name'), id: getOpt('id'), replace: Boolean(getOpt('replace')), onlySites: getOpt('only-sites')?.split(',').filter(Boolean), timeout: Number(getOpt('timeout') ?? 45000), noWait: Boolean(getOpt('no-wait')) });
    else if (command === 'film-sites') { const mode = getOpt('list') ? 'list' : getOpt('only') ? 'only' : getOpt('enable') ? 'enable' : getOpt('disable') ? 'disable' : null; if (!mode) throw new CliError('film-sites requires one of --list, --only, --enable, or --disable'); const optionKey = mode === 'only' ? 'only' : mode; result = await filmSites({ endpoint, token: global.token, mode, keys: String(getOpt(optionKey) ?? '').split(',').filter(Boolean), installationId: getOpt('installation-id') }); }
    else if (command === 'wait-search') result = await waitSearch({
      request: (method, path, body) => requestJson(endpoint, method, path, body, global.token),
      sessionId: getOpt('session-id'), minCards: Number(getOpt('min-cards') ?? 0),
      settled: getOpt('settled') !== false, timeout: Number(getOpt('timeout') ?? 90000),
      release, attachmentId: getOpt('attachment'),
    });
    else result = await waitPlayback({ endpoint, token: global.token, options: { domain: getOpt('domain'), state: getOpt('state'), stage: getOpt('stage'), minPictures: Number(getOpt('min-pictures') ?? 0), minPosition: Number(getOpt('min-position') ?? 0), requireVideoSize: Boolean(getOpt('require-video-size')), requireCanSeek: Boolean(getOpt('require-can-seek')), minAudioTracks: Number(getOpt('min-audio-tracks') ?? 0), minSubtitleTracks: Number(getOpt('min-subtitle-tracks') ?? 0), timeout: Number(getOpt('timeout') ?? 45000), failFast: !getOpt('no-fail-fast') } });
    printResult({ ok: true, data: result }, { jsonOutput: global.jsonOutput }); return 0;
  }
  if (command === 'pull' && global.target === 'ios-device' && !global.endpoint) {
    const outDir = getOpt('out');
    if (!outDir) throw new CliError('pull requires --out <dir>');
    const data = await pullOfflineIosDevice({ global, sessionId: getOpt('session'), outDir });
    printResult({ ok: true, data }, { jsonOutput: global.jsonOutput, outputOptions: { ...outputOptions, out: undefined } });
    return 0;
  }

  let offline = (command === 'logs' || command === 'blob') ? offlineSession(global, getOpt('session')) : null;
  let endpoint;
  let endpointUnavailable = false;
  try { endpoint = offline ? null : discoverEndpoint(global); }
  catch (error) {
    if (global.debugDir && ['logs','blob'].includes(command)) { offline = offlineSession(global, getOpt('session'), { allowNonExited: true }); if (!offline) throw error; endpoint = null; }
    else if (command === 'quit' && (getOpt('run-id') || getOpt('execution-id') || getOpt('clean-temp'))) { endpointUnavailable = true; endpoint = null; }
    else throw error;
  }
  if ((command === 'logs' || command === 'blob') && !offline && global.debugDir) {
    try { await fetch(`${endpoint}/debug/v1/health`); }
    catch { offline = offlineSession(global, getOpt('session'), { allowNonExited: true }); endpoint = offline ? null : endpoint; }
  }
  const waitFlags = () => {
    const out = {};
    if (getOpt('wait-idle') !== undefined) out.waitIdle = parseBoolFlag(getOpt('wait-idle'), '--wait-idle');
    if (getOpt('timeout') !== undefined) out.timeoutMs = parseIntFlag(getOpt('timeout'), '--timeout', { min: 1 });
    return out;
  };

  switch (command) {
    case 'status': {
      const [health, state] = await Promise.all([
        requestJson(endpoint, 'GET', '/debug/v1/health'),
        requestJson(endpoint, 'GET', '/debug/v1/ui/state'),
      ]);
      const combined = { ok: true, ts: health.ts, data: { health: health.data, state: state.data } };
      printResult(combined, {
        jsonOutput: global.jsonOutput,
        format: d => [
          `Session:  ${d.health?.sessionId ?? '-'} (${d.health?.platform ?? '-'} pid=${d.health?.pid ?? '-'})`,
          `Endpoint: ${endpoint}`,
          `Runtime:  ${d.health?.runtimeConnected ? `connected (${d.health?.runtimeBaseUrl ?? ''})` : 'disconnected'}`,
          `Route:    ${d.state?.target ?? d.state?.route ?? '-'} — ${d.state?.title ?? ''}`,
          `Busy:     ${Boolean(d.state?.isBusy)}${d.state?.isError ? `  Error: ${d.state?.errorText ?? ''}` : ''}`,
        ].join('\n'),
      });
      return 0;
    }
    case 'caps': {
      const res = await requestJson(endpoint, 'GET', '/debug/v1/capabilities');
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'config': {
      const body = {};
      if (getOpt('modules') !== undefined) {
        body.modules = String(getOpt('modules')).split(',').map(s => s.trim()).filter(Boolean);
      }
      if (getOpt('inline-limit') !== undefined) {
        body.inlineLimit = parseIntFlag(getOpt('inline-limit'), '--inline-limit', { min: 0 });
      }
      if (getOpt('event-limit') !== undefined) {
        body.eventBytesLimit = parseIntFlag(getOpt('event-limit'), '--event-limit', { min: 0 });
      }
      if (getOpt('first-chance') !== undefined) {
        body.firstChanceExceptions = parseBoolFlag(getOpt('first-chance'), '--first-chance');
      }
      const res = await requestJson(endpoint, 'POST', '/debug/v1/config', body);
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'open': {
      const target = args[0];
      if (!target) throw new CliError('open requires <target>');
      const extra = buildParamsMap(params, payloadJson ?? getOpt('json-params'));
      if (getOpt('section') !== undefined) extra.section = getOpt('section');
      const body = {
        target,
        ...(Object.keys(extra).length ? { params: extra } : {}),
        ...waitFlags(),
      };
      const res = await requestJson(endpoint, 'POST', '/debug/v1/nav/open', body);
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'back':
    case 'forward':
    case 'refresh': {
      const res = await requestJson(endpoint, 'POST', `/debug/v1/nav/${command}`, {});
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'state': {
      const res = await requestJson(endpoint, 'GET', '/debug/v1/ui/state');
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'content': {
      const qs = new URLSearchParams();
      if (getOpt('max-items') !== undefined) qs.set('maxItems', String(parseIntFlag(getOpt('max-items'), '--max-items', { min: 1 })));
      if (getOpt('include-raw') !== undefined) qs.set('includeRaw', String(parseBoolFlag(getOpt('include-raw'), '--include-raw')));
      const suffix = qs.toString() ? `?${qs.toString()}` : '';
      const res = await requestJson(endpoint, 'GET', `/debug/v1/ui/content${suffix}`);
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'tree': {
      const qs = new URLSearchParams();
      if (getOpt('max-depth') !== undefined) qs.set('maxDepth', String(parseIntFlag(getOpt('max-depth'), '--max-depth', { min: 1 })));
      if (getOpt('all') !== undefined) qs.set('visibleOnly', 'false');
      else if (getOpt('visible-only') !== undefined) qs.set('visibleOnly', String(parseBoolFlag(getOpt('visible-only'), '--visible-only')));
      if (getOpt('window')) qs.set('window', String(getOpt('window')));
      const suffix = qs.toString() ? `?${qs.toString()}` : '';
      const res = await requestJson(endpoint, 'GET', `/debug/v1/ui/tree${suffix}`);
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'images': {
      const res = await requestJson(endpoint, 'GET', '/debug/v1/ui/images');
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'click-item': {
      const [sectionArg, itemArg, verb] = args;
      if (sectionArg === undefined || itemArg === undefined) {
        throw new CliError('click-item requires <sectionIndexOrId> <itemIndexOrId> [verb]');
      }
      const sectionSel = parseIndexOrId(sectionArg);
      const itemSel = parseIndexOrId(itemArg);
      const actionParams = {
        ...(sectionSel.index !== undefined ? { sectionIndex: sectionSel.index } : { sectionId: sectionSel.id }),
        ...(itemSel.index !== undefined ? { itemIndex: itemSel.index } : { itemId: itemSel.id }),
        ...(verb ? { verb } : {}),
      };
      const res = await requestJson(endpoint, 'POST', '/debug/v1/ui/action', {
        action: 'section.item.invoke',
        params: actionParams,
        ...waitFlags(),
      });
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'click-row': {
      const [rowArg, verb] = args;
      if (rowArg === undefined) throw new CliError('click-row requires <indexOrId> [verb]');
      const rowSel = parseIndexOrId(rowArg);
      const res = await requestJson(endpoint, 'POST', '/debug/v1/ui/action', {
        action: 'list.item.invoke',
        params: { ...rowSel, ...(verb ? { verb } : {}) },
        ...waitFlags(),
      });
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'tab': {
      const [group, target] = args;
      if (!group || target === undefined) throw new CliError('tab requires <group> <indexOrId>');
      const sel = parseIndexOrId(target);
      const res = await requestJson(endpoint, 'POST', '/debug/v1/ui/action', {
        action: 'tab.select',
        params: { group, ...sel },
        ...waitFlags(),
      });
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'search': {
      const query = args.join(' ');
      if (!query) throw new CliError('search requires <query>');
      const actionParams = { query };
      if (getOpt('domain') !== undefined) actionParams.target = getOpt('domain');
      if (getOpt('tab') !== undefined) actionParams.tab = getOpt('tab');
      const res = await requestJson(endpoint, 'POST', '/debug/v1/ui/action', {
        action: 'search.submit',
        params: actionParams,
        ...waitFlags(),
      });
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'action': {
      const actionName = args[0];
      if (!actionName) throw new CliError('action requires <actionName>');
      const actionParams = buildParamsMap(params, payloadJson ?? getOpt('json-params'));
      const res = await requestJson(endpoint, 'POST', '/debug/v1/ui/action', {
        action: actionName,
        params: actionParams,
        ...waitFlags(),
      });
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'wait': {
      const condition = args[0];
      if (!condition) throw new CliError('wait requires <condition>');
      const waitParams = buildParamsMap(params, payloadJson ?? getOpt('json-params'));
      const timeoutMs = getOpt('timeout') !== undefined
        ? parseIntFlag(getOpt('timeout'), '--timeout', { min: 1 })
        : 15000;
      const res = await requestJson(endpoint, 'POST', '/debug/v1/ui/wait', {
        condition,
        params: waitParams,
        timeoutMs,
      });
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'playback': {
      const sub = args[0] ?? 'state';
      if (sub === 'state') {
        const res = await requestJson(endpoint, 'GET', '/debug/v1/playback/state');
        printResult(res, { jsonOutput: global.jsonOutput });
        return 0;
      }
      let normalized = sub === 'prev' ? 'previous' : sub;
      const cmdParams = buildParamsMap(params, payloadJson ?? getOpt('json-params'));
      if (normalized === 'panel') { const panel = args[1]; if (!['settings', 'danmaku', 'info', 'pan', 'quality', 'rate', 'none'].includes(panel)) throw new CliError('playback panel expects settings|danmaku|info|pan|quality|rate|none'); cmdParams.panel = panel; normalized = 'panel'; }
      const posArg = args[1];
      if (normalized === 'pip' && posArg !== undefined) {
        const lowered = posArg.toLowerCase();
        if (['start', 'on', 'true', '1'].includes(lowered)) normalized = 'pip_start';
        else if (['stop', 'off', 'false', '0'].includes(lowered)) normalized = 'pip_stop';
        else throw new CliError(`Invalid pip action: ${posArg} (expected start|stop)`);
      } else if (normalized === 'shortvideo' && posArg !== undefined && cmdParams.enabled === undefined) {
        cmdParams.enabled = parseBoolFlag(posArg, 'shortvideo');
      } else if (normalized === 'seek' && posArg !== undefined && cmdParams.seconds === undefined) {
        const sec = Number(posArg);
        if (!Number.isFinite(sec) || sec < 0) throw new CliError(`Invalid seek seconds: ${posArg}`);
        cmdParams.seconds = sec;
      } else if (normalized === 'rate' && posArg !== undefined && cmdParams.rate === undefined) {
        const rate = Number(posArg);
        if (!Number.isFinite(rate) || rate <= 0) throw new CliError(`Invalid playback rate: ${posArg}`);
        cmdParams.rate = rate;
      } else if (normalized === 'volume' && posArg !== undefined && cmdParams.volume === undefined) {
        const vol = Number(posArg);
        if (!Number.isFinite(vol) || vol < 0 || vol > 1) throw new CliError(`Invalid volume: ${posArg}`);
        cmdParams.volume = vol;
      } else if (normalized === 'mute' && posArg !== undefined && cmdParams.muted === undefined) {
        cmdParams.muted = parseBoolFlag(posArg, 'mute');
      } else if (normalized === 'aspect' && posArg !== undefined && cmdParams.aspect === undefined) {
        cmdParams.aspect = posArg;
      } else if (normalized === 'fullscreen' && posArg !== undefined && cmdParams.enabled === undefined) {
        cmdParams.enabled = parseBoolFlag(posArg, 'fullscreen');
      } else if (normalized === 'pan' && posArg !== undefined && cmdParams.provider === undefined) {
        cmdParams.provider = posArg;
      } else if (normalized === 'quality' && posArg !== undefined && cmdParams.quality === undefined) {
        cmdParams.quality = posArg;
      } else if (['select_episode', 'select_source', 'select_line', 'select_candidate'].includes(normalized) && posArg !== undefined &&
                 cmdParams.index === undefined && cmdParams.id === undefined) {
        Object.assign(cmdParams, parseIndexOrId(posArg));
      } else if (normalized === 'select_season' && posArg !== undefined &&
                 cmdParams.season === undefined && cmdParams.index === undefined && cmdParams.id === undefined) {
        if (/^(?:[1-9][0-9]*)$/.test(posArg)) cmdParams.season = Number(posArg);
        else cmdParams.id = posArg;
      } else if (['select_video_track', 'select_audio_track', 'select_subtitle_track'].includes(normalized) &&
                 posArg !== undefined && cmdParams.id === undefined && cmdParams.index === undefined) {
        const lowered = posArg.toLowerCase();
        if (normalized === 'select_subtitle_track' && ['off', 'none', 'disable', '-1'].includes(lowered)) {
          cmdParams.disable = true;
          cmdParams.id = -1;
        } else if (/^-?(?:0|[1-9][0-9]*)$/.test(posArg)) {
          cmdParams.id = Number(posArg);
        } else {
          cmdParams.id = posArg;
        }
      }
      let domain = getOpt('domain');
      if (!domain) {
        const st = await requestJson(endpoint, 'GET', '/debug/v1/playback/state');
        domain = st?.data?.activeOwner;
        if (!domain) {
          if (st?.data?.film && st.data.film.state && st.data.film.state !== 'stopped') domain = 'film';
          else if (st?.data?.music && st.data.music.state && st.data.music.state !== 'stopped') domain = 'music';
        }
        if (!domain) {
          const ui = await requestJson(endpoint, 'GET', '/debug/v1/ui/state');
          const route = ui.data?.target ?? ui.data?.route ?? ui.data?.currentRoute ?? '';
          if (['film.playback', 'film.detail', 'film/playback', 'film/detail'].includes(String(route)) || String(route).startsWith('film.')) domain = 'film';
          else if (['music.player', 'music.queue'].includes(route)) domain = 'music';
        }
        if (!domain) throw new CliError('No active playback owner; specify --domain music|film');
      }
      const res = await requestJson(endpoint, 'POST', '/debug/v1/playback/command', {
        domain,
        command: normalized,
        ...(Object.keys(cmdParams).length ? { params: cmdParams } : {}),
      });
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'novel': {
      const cmd = args[0];
      if (!cmd) throw new CliError('novel requires <command>');
      const cmdParams = buildParamsMap(params, payloadJson ?? getOpt('json-params'));
      const res = await requestJson(endpoint, 'POST', '/debug/v1/novel/command', {
        command: cmd,
        ...(Object.keys(cmdParams).length ? { params: cmdParams } : {}),
      });
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'logs': {
      const cat = args[0];
      const offlineRead = async () => {
        const directory = join(offline.sessionDir, 'logs');
        if (!cat) {
          const files = readdirSync(directory).filter(name => name.endsWith('.jsonl'));
          const categories = files.map(name => { const rows = readFileSync(join(directory, name), 'utf8').split('\n').filter(Boolean); return { cat: name.slice(0, -6), lines: rows.length }; });
          printResult({ ok: true, data: categories }, { jsonOutput: global.jsonOutput }); return 0;
        }
        const path = join(directory, `${cat}.jsonl`);
        let entries = existsSync(path) ? readFileSync(path, 'utf8').split('\n').filter(Boolean).map(line => JSON.parse(line)) : [];
        if (getOpt('since-seq') !== undefined) entries = entries.filter(x => x.seq > Number(getOpt('since-seq')));
        if (getOpt('level')) entries = entries.filter(x => x.level === getOpt('level'));
        if (getOpt('sub')) entries = entries.filter(x => x.sub === getOpt('sub'));
        if (getOpt('event')) entries = entries.filter(x => x.event === getOpt('event'));
        if (getOpt('op')) entries = entries.filter(x => x.opId === getOpt('op'));
        if (getOpt('trace')) entries = entries.filter(x => x.traceId === getOpt('trace'));
        if (getOpt('q')) entries = entries.filter(x => JSON.stringify(x).includes(String(getOpt('q'))));
        const limit = getOpt('limit') === undefined ? entries.length : Number(getOpt('limit'));
        entries = entries.slice(-limit);
        if (getOpt('expand-blobs')) for (const entry of entries) entry.data = await expandBlobRefs(entry.data, null, offline.debugDir, offline.sessionId);
        printResult({ ok: true, data: entries }, { jsonOutput: global.jsonOutput }); return 0;
      };
      if (offline) return await offlineRead();
      if (!cat) {
        const qs = getOpt('session') !== undefined ? `?sessionId=${encodeURIComponent(getOpt('session'))}` : '';
        const res = await requestJson(endpoint, 'GET', `/debug/v1/logs/categories${qs}`);
        printResult(res, { jsonOutput: global.jsonOutput });
        return 0;
      }
      const follow = Boolean(getOpt('follow'));
      const expandBlobs = Boolean(getOpt('expand-blobs'));
      const intervalMs = getOpt('interval') !== undefined
        ? parseIntFlag(getOpt('interval'), '--interval', { min: 100, max: 60000 })
        : 500;
      let sinceSeq = getOpt('since-seq') !== undefined
        ? parseIntFlag(getOpt('since-seq'), '--since-seq', { min: 0 })
        : undefined;
      const buildQuery = () => {
        const qs = new URLSearchParams();
        qs.set('cat', cat);
        if (getOpt('limit') !== undefined) qs.set('limit', String(parseIntFlag(getOpt('limit'), '--limit', { min: 1, max: 2000 })));
        if (sinceSeq !== undefined) qs.set('sinceSeq', String(sinceSeq));
        if (getOpt('level') !== undefined) qs.set('level', String(getOpt('level')));
        if (getOpt('sub') !== undefined) qs.set('sub', String(getOpt('sub')));
        if (getOpt('event') !== undefined) qs.set('event', String(getOpt('event')));
        if (getOpt('op') !== undefined) qs.set('opId', String(getOpt('op')));
        if (getOpt('trace') !== undefined) qs.set('traceId', String(getOpt('trace')));
        if (getOpt('q') !== undefined) qs.set('q', String(getOpt('q')));
        if (getOpt('session') !== undefined) qs.set('sessionId', String(getOpt('session')));
        return `/debug/v1/logs/tail?${qs.toString()}`;
      };
      if (!follow) {
        let res;
        try { res = await requestJson(endpoint, 'GET', buildQuery()); }
        catch (error) {
          if (!global.debugDir) throw error;
          const active = JSON.parse(readFileSync(join(resolve(global.debugDir), 'active-session.json'), 'utf8'));
          const sessionId = getOpt('session') ?? active.sessionId; const dir = join(resolve(global.debugDir), 'sessions', sessionId, 'logs');
          const { readdirSync } = await import('node:fs');
          let entries = readdirSync(dir).filter(name => !cat || name === `${cat}.jsonl`).flatMap(name => readFileSync(join(dir,name),'utf8').split('\n').filter(Boolean).map(line=>JSON.parse(line)));
          if (sinceSeq !== undefined) entries = entries.filter(x => x.seq > sinceSeq);
          for (const [key, prop] of [['level','level'],['sub','sub'],['event','event'],['op','opId'],['trace','traceId']]) if (getOpt(key) !== undefined) entries = entries.filter(x => x[prop] === getOpt(key));
          if (getOpt('q') !== undefined) entries = entries.filter(x => JSON.stringify(x).includes(String(getOpt('q'))));
          if (getOpt('limit') !== undefined) entries = entries.slice(-parseIntFlag(getOpt('limit'), '--limit', { min: 1, max: 2000 }));
          res = { data: entries };
        }
        const entries = Array.isArray(res.data) ? res.data : (res.data?.events ?? res.data?.entries ?? res.data?.items ?? []);
        if (expandBlobs) for (const entry of entries) entry.data = await expandBlobRefs(entry.data, endpoint, global.debugDir, getOpt('session'));
        printResult(res, {
          jsonOutput: global.jsonOutput,
          format: () => entries.map(formatLogLine).join('\n'),
        });
        return 0;
      }
      let stopped = false;
      const onStop = () => { stopped = true; };
      process.on('SIGINT', onStop);
      process.on('SIGTERM', onStop);
      try {
        while (!stopped) {
          const res = await requestJson(endpoint, 'GET', buildQuery());
          const entries = Array.isArray(res.data) ? res.data : (res.data?.events ?? res.data?.entries ?? res.data?.items ?? []);
        if (expandBlobs) for (const entry of entries) entry.data = await expandBlobRefs(entry.data, endpoint, global.debugDir, getOpt('session'));
          for (const entry of entries) {
            if (typeof entry.seq === 'number' && (sinceSeq === undefined || entry.seq > sinceSeq)) {
              sinceSeq = entry.seq;
            }
            process.stdout.write(global.jsonOutput
              ? `${JSON.stringify(entry)}\n`
              : `${formatLogLine(entry)}\n`);
          }
          if (!stopped) await new Promise(r => setTimeout(r, intervalMs));
        }
      } finally {
        process.off('SIGINT', onStop);
        process.off('SIGTERM', onStop);
      }
      return 0;
    }
    case 'blob': {
      const sha256 = args[0];
      if (!sha256) throw new CliError('blob requires <sha256>');
      if (offline) {
        const base = join(offline.sessionDir, 'blobs'); let path = join(base, `${sha256}.json`);
        if (!existsSync(path)) path = join(base, `${sha256}.txt`);
        const buffer = readFileSync(path); const outPath = getOpt('out');
        if (outPath) { const dest = resolve(outPath); mkdirSync(dirname(dest), { recursive: true }); writeFileSync(dest, buffer); printResult({ ok: true, data: { sha256, path: dest, bytes: buffer.length } }, { jsonOutput: global.jsonOutput, outputOptions: { ...outputOptions, out: undefined } }); }
        else printResult({ ok: true, data: { sha256, bytes: buffer.length, text: path.endsWith('.json') ? JSON.parse(buffer.toString('utf8')) : buffer.toString('utf8') } }, { jsonOutput: global.jsonOutput, outputOptions: { ...outputOptions, out: undefined } });
        return 0;
      }
      const qs = getOpt('session') ? `?sessionId=${encodeURIComponent(getOpt('session'))}` : '';
      let buffer, headers;
      try { ({ buffer, headers } = await requestBinary(endpoint, `/debug/v1/blobs/${encodeURIComponent(sha256)}${qs}`)); }
      catch (error) {
        if (!global.debugDir) throw error;
        const active = JSON.parse(readFileSync(join(resolve(global.debugDir), 'active-session.json'), 'utf8'));
        const session = getOpt('session') ?? active.sessionId; const base = join(resolve(global.debugDir), 'sessions', session, 'blobs');
        let path = join(base, `${sha256}.json`); if (!existsSync(path)) path = join(base, `${sha256}.txt`);
        buffer = readFileSync(path); headers = new Headers({ 'content-type': path.endsWith('.json') ? 'application/json' : 'text/plain' });
      }
      const outPath = getOpt('out');
      if (outPath) {
        const dest = resolve(outPath);
        mkdirSync(dirname(dest), { recursive: true });
        writeFileSync(dest, buffer);
        printResult({
          ok: true,
          data: { sha256, path: dest, bytes: buffer.byteLength, contentType: headers.get('content-type') },
        }, { jsonOutput: global.jsonOutput, outputOptions: { ...outputOptions, out: undefined } });
      } else if (global.jsonOutput) {
        const contentType = headers.get('content-type') ?? 'application/octet-stream';
        const isText = contentType.startsWith('text/') || contentType.includes('json');
        printResult({
          ok: true,
          data: {
            sha256,
            bytes: buffer.byteLength,
            contentType,
            ...(isText ? { text: buffer.toString('utf8') } : { base64: buffer.toString('base64') }),
          },
        }, { jsonOutput: true, outputOptions: { ...outputOptions, out: undefined } });
      } else {
        process.stdout.write(buffer);
      }
      return 0;
    }
    case 'invoke': {
      const method = args[0];
      if (!method) throw new CliError('invoke requires <method>');
      const rawInput = payloadJson ?? getOpt('input') ?? getOpt('json-params');
      const input = rawInput ? parseJsonObject(rawInput, '--json/--input') : {};
      for (const item of params) { const [key, value] = parseKeyValue(item); input[key] = value; }
      const body = { method, input };
      if (getOpt('timeout') !== undefined) body.timeoutMs = parseIntFlag(getOpt('timeout'), '--timeout', { min: 1 });
      const res = await requestJson(endpoint, 'POST', '/debug/v1/runtime/invoke', body);
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'sql': {
      const sql = args[0];
      if (!sql) throw new CliError('sql requires "<SELECT ...>"');
      const body = { sql };
      if (getOpt('db') !== undefined) {
        const dbName = String(getOpt('db')).trim();
        if (dbName !== 'data' && dbName !== 'cache') throw new CliError('--db must be "data" or "cache"');
        body.db = dbName;
      }
      if (getOpt('params') !== undefined) {
        try {
          const parsedParams = JSON.parse(getOpt('params'));
          if (!Array.isArray(parsedParams)) throw new Error('Expected JSON array');
          body.params = parsedParams;
        } catch (error) {
          throw new CliError(`Invalid --params JSON array: ${error.message}`);
        }
      }
      if (getOpt('max-rows') !== undefined) body.maxRows = parseIntFlag(getOpt('max-rows'), '--max-rows', { min: 1 });
      const res = await requestJson(endpoint, 'POST', '/debug/v1/storage/query', body);
      printResult(res, { jsonOutput: global.jsonOutput });
      return 0;
    }
    case 'diag': {
      const sub = args[0] ?? 'summary';
      if (sub === 'summary') {
        const res = await requestJson(endpoint, 'GET', '/debug/v1/diag/summary');
        printResult(res, { jsonOutput: global.jsonOutput });
        return 0;
      }
      if (sub === 'threads') {
        const res = await requestJson(endpoint, 'GET', '/debug/v1/diag/threads');
        printResult(res, { jsonOutput: global.jsonOutput });
        return 0;
      }
      if (sub === 'gc') {
        const res = await requestJson(endpoint, 'POST', '/debug/v1/diag/gc', {});
        printResult(res, { jsonOutput: global.jsonOutput });
        return 0;
      }
      if (sub === 'dump') {
        const body = {};
        if (getOpt('mode') !== undefined) body.mode = getOpt('mode');
        const res = await requestJson(endpoint, 'POST', '/debug/v1/diag/dump', body);
        printResult(res, { jsonOutput: global.jsonOutput });
        return 0;
      }
      if (sub === 'heapsnapshot') {
        const res = await requestJson(endpoint, 'POST', '/debug/v1/diag/node/heapsnapshot', {});
        printResult(res, { jsonOutput: global.jsonOutput });
        return 0;
      }
      if (sub === 'cpu-profile') {
        const durationMs = getOpt('duration') !== undefined
          ? parseIntFlag(getOpt('duration'), '--duration', { min: 500, max: 60000 })
          : 5000;
        const res = await requestJson(endpoint, 'POST', '/debug/v1/diag/node/cpu-profile', { durationMs });
        printResult(res, { jsonOutput: global.jsonOutput });
        return 0;
      }
      if (sub === 'exceptions') {
        const qs = new URLSearchParams();
        if (getOpt('limit') !== undefined) qs.set('limit', String(parseIntFlag(getOpt('limit'), '--limit', { min: 1 })));
        if (getOpt('kind') !== undefined) qs.set('kind', String(getOpt('kind')));
        const suffix = qs.toString() ? `?${qs.toString()}` : '';
        const res = await requestJson(endpoint, 'GET', `/debug/v1/diag/exceptions${suffix}`);
        printResult(res, { jsonOutput: global.jsonOutput });
        return 0;
      }
      throw new CliError(`Unknown diag subcommand: ${sub}`);
    }
    case 'screenshot': {
      const save = getOpt('save') !== undefined ? parseBoolFlag(getOpt('save'), '--save') : true;
      const qs = new URLSearchParams({ save: String(save), format: 'png' });
      const win = getOpt('window');
      if (win !== undefined && String(win).trim() !== '') {
        qs.set('window', String(win).trim());
      }
      let { buffer, headers } = await requestBinary(endpoint, `/debug/v1/ui/screenshot?${qs.toString()}`);
      const remotePath = headers.get('x-meow-screenshot-path');
      const outPath = getOpt('out') ? resolve(getOpt('out')) : null;
      if (outPath) {
        mkdirSync(dirname(outPath), { recursive: true });
        writeFileSync(outPath, buffer);
        let finalBuffer = buffer;
        const maxBytes = getOpt('max-bytes') === undefined ? null : parseIntFlag(getOpt('max-bytes'), '--max-bytes', { min: 1 });
        const maxWidth = getOpt('max-width') === undefined ? null : parseIntFlag(getOpt('max-width'), '--max-width', { min: 1 });
        if ((maxBytes && buffer.byteLength > maxBytes) || maxWidth) {
          let limit = maxWidth ?? 2048;
          if (process.platform === 'darwin') {
            execFileSync('/usr/bin/sips', ['-Z', String(limit), outPath], { stdio: 'ignore' });
            while (maxBytes && statSync(outPath).size > maxBytes && limit > 64) {
              limit = Math.floor(limit * 0.85);
              execFileSync('/usr/bin/sips', ['-Z', String(limit), outPath], { stdio: 'ignore' });
            }
          }
          else if (process.platform === 'win32') {
            const script = `Add-Type -AssemblyName System.Drawing\n$p = '${outPath.replaceAll("'", "''")}'\n$bytes = [System.IO.File]::ReadAllBytes($p)\n$stream = New-Object System.IO.MemoryStream(,$bytes)\n$bitmap = [System.Drawing.Bitmap]::FromStream($stream)\n$limit = ${limit}\n$maxBytes = ${maxBytes ?? 0}\ndo { $scale = [Math]::Min(1.0, $limit / [double]$bitmap.Width); $width = [Math]::Max(1,[int]($bitmap.Width * $scale)); $height=[Math]::Max(1,[int]($bitmap.Height*$scale)); $scaled=New-Object System.Drawing.Bitmap($width,$height); $graphics=[System.Drawing.Graphics]::FromImage($scaled); $graphics.DrawImage($bitmap,0,0,$width,$height); $graphics.Dispose(); $memory=New-Object System.IO.MemoryStream; $scaled.Save($memory,[System.Drawing.Imaging.ImageFormat]::Png); $scaled.Dispose(); $output=$memory.ToArray(); $memory.Dispose(); $limit=[Math]::Floor($limit*0.85) } while ($maxBytes -gt 0 -and $output.Length -gt $maxBytes -and $limit -gt 64)\n$bitmap.Dispose(); $stream.Dispose()\n$tmp = $p + '.tmp'; [System.IO.File]::WriteAllBytes($tmp,$output); Move-Item -LiteralPath $tmp -Destination $p -Force`;
            execFileSync('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', '-'], { input: script, stdio: ['pipe', 'ignore', 'pipe'] });
          }
          finalBuffer = readFileSync(outPath);
        }
        buffer = finalBuffer;
      }
      printResult({
        ok: true,
        data: { bytes: buffer.byteLength, outPath, remotePath },
      }, {
        jsonOutput: global.jsonOutput,
        outputOptions: { ...outputOptions, out: undefined },
        format: d => `Screenshot captured (${d.bytes} bytes)${d.outPath ? ` -> ${d.outPath}` : ''}${d.remotePath ? ` [remote: ${d.remotePath}]` : ''}`,
      });
      return 0;
    }
    case 'pull': {
      const outDir = getOpt('out');
      if (!outDir) throw new CliError('pull requires --out <dir>');
      const data = await pullOnlineSession({ endpoint, sessionId: getOpt('session'), outDir });
      printResult({ ok: true, data }, {
        jsonOutput: global.jsonOutput,
        outputOptions: { ...outputOptions, out: undefined },
        format: d => `Pulled ${d.files.length} files from ${d.sessionId ?? 'active session'} -> ${d.destination}`,
      });
      return 0;
    }
    case 'quit': {
      const hasCleanup = Boolean(getOpt('run-id') || getOpt('execution-id') || getOpt('clean-temp'));
      const timeoutMs = getOpt('timeout') !== undefined
        ? parseIntFlag(getOpt('timeout'), '--timeout', { min: 1 })
        : 10000;
      let health = {}, localSessionDir = null, alreadyExited = endpointUnavailable;
      if (!endpointUnavailable) {
        try {
          const healthRes = await requestJson(endpoint, 'GET', '/debug/v1/health');
          health = healthRes.data ?? {};
          localSessionDir = typeof health.sessionDir === 'string' && existsSync(health.sessionDir) ? resolve(health.sessionDir) : null;
        } catch (error) {
          if (!hasCleanup) throw error;
          alreadyExited = true;
        }
      }
      if (alreadyExited) {
        const runEntry = getOpt('run-id') ? (await listWindowsSessions()).sessions.find(item => item.runId === getOpt('run-id')) : null;
        const activeDebugDir = global.debugDir || runEntry?.debugDir;
        let exitSummary, sessionId;
        if (activeDebugDir) {
          try {
            const active = JSON.parse(readFileSync(join(activeDebugDir, 'active-session.json'), 'utf8'));
            sessionId = getOpt('session') ?? active.sessionId;
            exitSummary = JSON.parse(readFileSync(join(activeDebugDir, 'sessions', sessionId, 'session.json'), 'utf8')).exitSummary;
          } catch {}
        }
        try {
          if (getOpt('run-id')) {
            try { if (runEntry?.taskName && process.platform === 'win32') execFileSync('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', '-'], { input: `$n = '${runEntry.taskName.replaceAll("'", "''")}'\nStop-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue\nUnregister-ScheduledTask -TaskName $n -Confirm:$false -ErrorAction SilentlyContinue`, stdio: ['pipe', 'ignore', 'pipe'] }); } finally { await releaseWindowsSession(getOpt('run-id')); }
          }
          if (getOpt('execution-id')) {
            try { if (global.udid && process.platform === 'darwin') terminateApp(global.udid, global.bundleId); } finally { if (process.platform === 'darwin') releaseSimulator(getOpt('execution-id')); }
          }
          if (getOpt('clean-temp')) cleanDebugTemp({ global, runEntry, localSessionDir });
        } catch (error) { if (!hasCleanup) throw error; }
        printResult({ ok: true, data: { alreadyExited: true, exited: true, exitSummary: exitSummary ?? null } }, { jsonOutput: global.jsonOutput, outputOptions: { ...outputOptions, out: undefined } });
        return 0;
      }
      const platform = health.platform;
      const pid = typeof health.pid === 'number' && health.pid > 0 ? health.pid : null;
      const host = (() => {
        try { return new URL(endpoint).hostname; } catch { return ''; }
      })();
      const isLoopback = host === '127.0.0.1' || host === 'localhost' || host === '::1' || host === '[::1]';

      if (platform === 'windows') {
        const closeRes = await requestJson(endpoint, 'POST', '/debug/v1/ui/action', {
          action: 'window.close_request',
          params: { exit: true },
        });
        const closeResult = closeRes?.data?.result ?? {};
        if (closeResult.hiddenToTray) {
          throw new CliError('Window was hidden to tray instead of exiting (closeBehavior is MinimizeToTray).');
        }
        if (closeResult.dialogOpen) {
          await requestJson(endpoint, 'POST', '/debug/v1/ui/action', {
            action: 'dialog.action',
            params: { action: 'exit' },
          });
        }
      } else if (platform === 'ios') {
        await requestJson(endpoint, 'POST', '/debug/v1/ui/action', {
          action: 'app.quit',
          params: {},
        });
      } else {
        throw new CliError(`Unsupported platform for quit: ${platform ?? 'unknown'}`);
      }

      const deadline = Date.now() + timeoutMs;
      const canProbeLocalPid = isLoopback && pid !== null && !(platform === 'ios' && process.platform !== 'darwin');
      let exited = false;
      while (Date.now() < deadline) {
        if (canProbeLocalPid) {
          try {
            process.kill(pid, 0);
          } catch (error) {
            if (error?.code === 'ESRCH') {
              if (process.platform === 'win32') {
                const table = execFileSync('tasklist', ['/FI', `PID eq ${pid}`, '/FO', 'CSV', '/NH'], {
                  encoding: 'utf8',
                  stdio: ['ignore', 'pipe', 'ignore'],
                });
                if (!table.trimStart().startsWith('"')) {
                  exited = true;
                  break;
                }
              } else {
                exited = true;
                break;
              }
            }
          }
        } else {
          try {
            await fetch(`${endpoint}/debug/v1/health`, { method: 'GET' });
          } catch {
            exited = true;
            break;
          }
        }
        await new Promise(r => setTimeout(r, 100));
      }
      if (!exited) {
        throw new CliError(`Timed out waiting ${timeoutMs}ms for session ${health.sessionId ?? ''} (pid=${pid ?? '-'}) to exit.`);
      }
      let exitSummary;
      if (isLoopback && localSessionDir) {
        const file = join(localSessionDir, 'session.json'); const until = Date.now() + 3000;
        while (Date.now() < until) {
          try { const session = JSON.parse(readFileSync(file, 'utf8')); if (session.status === 'exited') { exitSummary = session.exitSummary; break; } } catch {}
          await new Promise(r => setTimeout(r, 100));
        }
      }
      try {
      const runEntry = getOpt('run-id') ? (await listWindowsSessions()).sessions.find(item => item.runId === getOpt('run-id')) : null;
      if (getOpt('run-id')) {
        try { if (runEntry?.taskName && process.platform === 'win32') execFileSync('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', '-'], { input: `$n = '${runEntry.taskName.replaceAll("'", "''")}'\nStop-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue\nUnregister-ScheduledTask -TaskName $n -Confirm:$false -ErrorAction SilentlyContinue`, stdio: ['pipe', 'ignore', 'pipe'] }); } finally { await releaseWindowsSession(getOpt('run-id')); }
      }
      if (getOpt('execution-id')) {
        try { if (global.udid && process.platform === 'darwin') terminateApp(global.udid, global.bundleId); } finally { if (process.platform === 'darwin') releaseSimulator(getOpt('execution-id')); }
      }
      if (getOpt('clean-temp')) cleanDebugTemp({ global, runEntry, localSessionDir });
      } catch (cleanupError) { if (!exitSummary || (exitSummary.clean !== false && exitSummary.cleanDrain !== false)) throw cleanupError; }
      if (exitSummary && (exitSummary.clean === false || exitSummary.cleanDrain === false) && !getOpt('allow-dirty-exit')) throw new CliError(`Session exited with unclean drain: ${JSON.stringify(exitSummary)}`);
      printResult({
        ok: true,
        data: { sessionId: health.sessionId ?? null, platform, pid, exited: true, exitSummary: exitSummary ?? null },
      }, {
        jsonOutput: global.jsonOutput,
        format: d => `Session ${d.sessionId ?? '-'} (${d.platform ?? '-'} pid=${d.pid ?? '-'}) exited`,
      });
      return 0;
    }
    default:
      throw new CliError(`Unknown command: ${command}. Run with --help to see available commands.`);
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const cliArgv = process.argv.slice(2);
  const wantsJson = cliArgv.some((token, idx) => token === '--json' && !(idx + 1 < cliArgv.length && isJsonPayloadToken(cliArgv[idx + 1])));
  runCli(cliArgv).then(
    code => { process.exitCode = code; },
    error => {
      if (error instanceof CliError) {
        if (wantsJson) {
          const payload = error.details && typeof error.details === 'object'
            ? error.details
            : { ok: false, error: { code: 'CLI_ERROR', message: error.message } };
          process.stdout.write(`${JSON.stringify(payload, null, 2)}\n`);
        } else {
          process.stderr.write(`Error: ${error.message}\n`);
        }
        process.exitCode = error.exitCode;
      } else {
        process.stderr.write(`Unexpected error: ${error?.stack ?? error}\n`);
        process.exitCode = 1;
      }
    },
  );
}
