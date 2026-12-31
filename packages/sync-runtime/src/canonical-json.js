import { createHash } from 'node:crypto';
import { fail, requireValue } from './errors.js';

export const PROVIDER_ORDER = Object.freeze(['http', 'openlist', 'webdav']);

export const SYNC_DOMAINS = Object.freeze([
  'film_history',
  'film_favorite',
  'film_preferences',
  'film_cat_sources',
  'film_scraper',
  'film_pan_accounts',
  'music_collection',
  'music_settings',
  'music_sources',
  'music_accounts',
  'novel_book',
  'novel_settings',
  'novel_sources',
]);

export const SYNC_DOMAIN_SET = new Set(SYNC_DOMAINS);

export const SHARED_CONFIG_KEYS = Object.freeze([
  'film_scraper',
  'film_cat_sources',
  'film_pan_accounts',
  'music_sources',
  'novel_sources',
]);

export const SHARED_CONFIG_KEY_SET = new Set(SHARED_CONFIG_KEYS);

export const QUEUE_PLATFORMS = Object.freeze(['ios', 'windows']);
export const QUEUE_PLATFORM_SET = new Set(QUEUE_PLATFORMS);

export const MUSIC_PLATFORMS = Object.freeze(['wy', 'tx', 'kg']);
export const MUSIC_PLATFORM_SET = new Set(MUSIC_PLATFORMS);

export const RESERVED_USERNAMES = new Set(['admin_internal', '_shared', '_admin', 'me', 'all']);
export const USERNAME_RE = /^[a-zA-Z0-9][a-zA-Z0-9._-]{1,31}$/;
export const DEVICE_ID_RE = /^[a-zA-Z0-9._-]{8,64}$/;
export const SHA256_HEX_RE = /^[0-9a-f]{64}$/;

export function validateUsername(username, code = 'INVALID_REQUEST') {
  requireValue(
    typeof username === 'string' && USERNAME_RE.test(username) && !RESERVED_USERNAMES.has(username.toLowerCase()),
    code,
    { details: { field: 'username' } },
  );
  return username;
}

export function validatePassword(password, code = 'INVALID_REQUEST') {
  requireValue(typeof password === 'string' && !password.includes('\0'), code, { details: { field: 'password' } });
  const byteLen = Buffer.byteLength(password, 'utf8');
  requireValue(byteLen >= 6 && byteLen <= 128, code, { details: { field: 'password' } });
  return password;
}

export function validateDeviceId(deviceId, code = 'INVALID_REQUEST') {
  requireValue(typeof deviceId === 'string' && DEVICE_ID_RE.test(deviceId), code, { details: { field: 'deviceId' } });
  return deviceId;
}

export function validateDomain(domain, code = 'INVALID_REQUEST') {
  requireValue(typeof domain === 'string' && SYNC_DOMAIN_SET.has(domain), code, { details: { field: 'domain' } });
  return domain;
}

export function validateEntityKey(entityKey, code = 'INVALID_REQUEST') {
  requireValue(typeof entityKey === 'string' && !/[\u0000-\u001f\u007f]/.test(entityKey), code, { details: { field: 'entityKey' } });
  const byteLen = Buffer.byteLength(entityKey, 'utf8');
  requireValue(byteLen >= 1 && byteLen <= 512, code, { details: { field: 'entityKey' } });
  return entityKey;
}

export function validateSharedKey(key) {
  requireValue(typeof key === 'string' && SHARED_CONFIG_KEY_SET.has(key), 'INVALID_SHARED_KEY', { details: { key } });
  return key;
}

export function validateQueuePlatform(platform) {
  requireValue(typeof platform === 'string' && QUEUE_PLATFORM_SET.has(platform), 'INVALID_PLATFORM', { details: { platform } });
  return platform;
}

export function validateMusicPlatform(platform) {
  requireValue(typeof platform === 'string' && MUSIC_PLATFORM_SET.has(platform), 'INVALID_PLATFORM', { details: { platform } });
  return platform;
}

export function normalizeEndpoint(raw) {
  requireValue(typeof raw === 'string' && raw.trim().length > 0, 'INVALID_REQUEST', { details: { field: 'endpoint' } });
  let url;
  try {
    url = new URL(raw.trim());
  } catch {
    fail('INVALID_REQUEST', { details: { field: 'endpoint' } });
  }
  requireValue(url.protocol === 'http:' || url.protocol === 'https:', 'INVALID_REQUEST', { details: { field: 'endpoint' } });
  requireValue(!url.username && !url.password, 'INVALID_REQUEST', { details: { field: 'endpoint' } });
  url.hash = '';
  url.search = '';
  return url.href.replace(/\/+$/, '');
}

export function normalizeRemotePath(input = '/') {
  const raw = typeof input === 'string' ? input.trim().replaceAll('\\', '/') : '';
  requireValue(!raw.includes('\0'), 'INVALID_REQUEST', { details: { field: 'basePath' } });
  const parts = raw.split('/').filter(Boolean);
  for (const part of parts) {
    requireValue(part !== '.' && part !== '..', 'INVALID_REQUEST', { details: { field: 'basePath' } });
  }
  return '/' + parts.join('/');
}

export function joinRemotePath(...segments) {
  const parts = [];
  for (const seg of segments) {
    if (typeof seg !== 'string' || !seg) continue;
    for (const part of seg.replaceAll('\\', '/').split('/')) {
      if (!part || part === '.') continue;
      requireValue(part !== '..' && !part.includes('\0'), 'INVALID_REQUEST');
      parts.push(part);
    }
  }
  return '/' + parts.join('/');
}

/**
 * RFC 8785 (JCS) style deterministic UTF-8 canonical JSON serialization with no HTML escaping.
 * Keys sorted by UTF-16 code unit order; arrays keep original order; no insignificant whitespace.
 */
export function canonicalJSONString(value) {
  if (value === null) return 'null';
  const type = typeof value;
  if (type === 'boolean') return value ? 'true' : 'false';
  if (type === 'number') {
    if (!Number.isFinite(value)) fail('INVALID_REQUEST');
    return Object.is(value, -0) ? '0' : JSON.stringify(value);
  }
  if (type === 'string') return JSON.stringify(value);
  if (Array.isArray(value)) {
    const items = new Array(value.length);
    for (let i = 0; i < value.length; i++) {
      items[i] = value[i] === undefined ? 'null' : canonicalJSONString(value[i]);
    }
    return '[' + items.join(',') + ']';
  }
  if (type === 'object') {
    const keys = Object.keys(value)
      .filter(k => value[k] !== undefined)
      .sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
    const pairs = new Array(keys.length);
    for (let i = 0; i < keys.length; i++) {
      const k = keys[i];
      pairs[i] = JSON.stringify(k) + ':' + canonicalJSONString(value[k]);
    }
    return '{' + pairs.join(',') + '}';
  }
  fail('INVALID_REQUEST');
}

export function canonicalSha256(value) {
  return createHash('sha256').update(canonicalJSONString(value), 'utf8').digest('hex');
}

export function payloadDigest(op, payload) {
  if (op === 'delete') return '';
  return canonicalSha256(payload);
}

/**
 * Four-tuple total order for LWW conflict resolution:
 * (clientUpdatedAtMs, deviceId, opRank[delete=1, upsert=0], payloadSha256).
 * Returns negative if a < b, 0 if equal, positive if a > b.
 */
export function compareLwwTuple(a, b) {
  const tsDiff = (a.clientUpdatedAtMs ?? 0) - (b.clientUpdatedAtMs ?? 0);
  if (tsDiff !== 0) return tsDiff;
  const devA = String(a.deviceId ?? '');
  const devB = String(b.deviceId ?? '');
  if (devA !== devB) return devA < devB ? -1 : 1;
  const rankA = (a.op === 'delete' || a.deleted === true) ? 1 : 0;
  const rankB = (b.op === 'delete' || b.deleted === true) ? 1 : 0;
  if (rankA !== rankB) return rankA - rankB;
  const shaA = a.payloadSha256 ?? payloadDigest(a.op ?? (a.deleted ? 'delete' : 'upsert'), a.payload);
  const shaB = b.payloadSha256 ?? payloadDigest(b.op ?? (b.deleted ? 'delete' : 'upsert'), b.payload);
  if (shaA !== shaB) return shaA < shaB ? -1 : 1;
  return 0;
}

export function compareVersionStamp(a, b) {
  const tsDiff = (a?.updatedAtMs ?? 0) - (b?.updatedAtMs ?? 0);
  if (tsDiff !== 0) return tsDiff;
  const devA = String(a?.deviceId ?? '');
  const devB = String(b?.deviceId ?? '');
  if (devA !== devB) return devA < devB ? -1 : 1;
  return 0;
}
