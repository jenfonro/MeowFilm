import { createHash } from 'node:crypto';
import { cloneJSONValue, parseJSONText, stringifyJSONValue, isRawJSON } from '@meowfilm/runtime-bridge/json';
import { normalizeNFKC } from '@meowfilm/runtime-bridge';

export const fail = (code, options) => Object.assign(new Error(code, options), { code });
export const requireValue = (value, code = 'INVALID_REQUEST') => { if (!value) throw fail(code); };
export const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
export const text = value => typeof value === 'string' ? value.trim() : '';
export const isIdentifier = value => !!text(value) || Number.isSafeInteger(value);
export function playbackTime(value) {
  const number = isRawJSON(value) ? Number(value.rawJSON) : value;
  requireValue(Number.isFinite(number) && number >= 0);
  return number;
}
export const clone = value => value === undefined ? undefined : cloneJSONValue(value);
export function fields(value, keys) {
  requireValue(object(value));
  return Object.fromEntries(keys.filter(key => value[key] !== undefined).map(key => [key, clone(value[key])]));
}
export function freeze(value) {
  if (value && typeof value === 'object') {
    for (const item of Object.values(value)) freeze(item);
    Object.freeze(value);
  }
  return value;
}

const isSearchProjection = value => value?.vod_id == null &&
  value?.sourceKind === 'site' && !!text(value.siteKey) && object(value.raw);
export const resultDetailId = value => value?.vod_id ??
  (isSearchProjection(value) ? value.detailId : value?.id ?? value?.detailId);

function canonical(value) {
  if (Array.isArray(value)) return value.map(canonical);
  if (object(value) && !isRawJSON(value) &&
      [Object.prototype, null].includes(Object.getPrototypeOf(value)))
    return Object.fromEntries(Object.keys(value).sort().map(key => [key, canonical(value[key])]));
  return value;
}
export const identity = (...parts) => createHash('sha256')
  .update(stringifyJSONValue(canonical(parts.map(part => part === undefined ? null : part)))).digest('hex');
export const variantParentId = id => typeof id === 'string' && /^[a-f0-9]{64}:[a-f0-9]{64}$/.test(id)
  ? id.slice(0, 64) : null;
export const sourceIdentity = source => identity(source.engine ?? 'cat', source.installationId, source.siteId);
export const sourceRevision = source => identity(sourceIdentity(source), source.generation);
export const codeOf = error => typeof error?.code === 'string' && /^[A-Z][A-Z0-9_]{0,63}$/.test(error.code)
  ? error.code : 'UPSTREAM_ERROR';

// Unicode 15.0 Cf + punctuation/whitespace, without \p{...} for ICU-less NodeMobile.
const workKeyStrip = /[\u00ad\u0600-\u0605\u061c\u06dd\u070f\u0890-\u0891\u08e2\u180e\u200b-\u200f\u202a-\u202e\u2060-\u2064\u2066-\u206f\ufeff\ufff9-\ufffb\u{110bd}\u{110cd}\u{13430}-\u{1343f}\u{1bca0}-\u{1bca3}\u{1d173}-\u{1d17a}\u{e0001}\u{e0020}-\u{e007f}\s.\-_,，:：;；!！?？·•/\\|《》「」『』【】()（）\[\]{}]+/gu;

export function normalizeWorkKey(value) {
  const normalized = normalizeNFKC(text(value)).toLowerCase().replace(workKeyStrip, '');
  return normalized || normalizeNFKC(text(value)).toLowerCase();
}

export function workTargetId(keyword) {
  const key = normalizeWorkKey(keyword);
  requireValue(key.length > 0);
  return `work:${key}`;
}

const nativeMediaErrorCodes = new Set(['FILM_LOAD_FAILED', 'FILM_NETWORK_ERROR', 'FILM_ABORTED']);

export function playbackFeedbackFailure(code, stage) {
  requireValue(['prepare', 'playback'].includes(stage));
  requireValue(code === undefined || code === 'FAILED' ||
    typeof code === 'string' && /^[A-Z][A-Z0-9_]{0,63}$/.test(code));
  return code === undefined ? null : { code: code === 'FAILED' ? 'UPSTREAM_ERROR' : code,
    stage: nativeMediaErrorCodes.has(code) ? stage : 'receipt' };
}

export function checkSource(source) {
  requireValue(object(source) && (source.engine ?? 'cat') === 'cat' &&
    text(source.installationId) && text(source.siteId) &&
    Number.isSafeInteger(source.generation) && source.generation > 0);
  requireValue(source.key === undefined || text(source.key));
  return { ...clone(source), engine: source.engine ?? 'cat',
    key: source.key === undefined ? sourceIdentity(source) : text(source.key) };
}

export function parseSourceValue(value) {
  if (value === null || value === undefined) return null;
  if (typeof value === 'string') {
    const cleaned = value.replace(/^\uFEFF/, '');
    if (cleaned.trim() === '') return null;
    try { return parseJSONText(cleaned); } catch { return cleaned; }
  }
  return value;
}
