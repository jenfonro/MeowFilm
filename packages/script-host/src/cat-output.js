import { fault, requireValue } from './errors.js';
import { parseJSONText, cloneJSONValue } from '@meowfilm/runtime-bridge/json';
import { panReferenceKeys } from './pan-references.js';
import { formatShareUrl, parseShare, providerForHost, shareIdentity } from '@meowfilm/runtime-bridge/pan-resource';

const names = { baidu: '百度', quark: '夸克', uc: 'UC', tianyi: '天翼', yidong: '移动' };
export const panProviders = Object.freeze(Object.keys(names));
const defaults = {
  baidu: ['百度', '百度网盘', 'baidu'],
  quark: ['夸克', '夸父', 'quark'],
  uc: ['UC', 'UC网盘', '优夕'],
  tianyi: ['天翼', '天意', 'tianyi', '189'],
  yidong: ['移动', '逸动', '和彩云', '云空间', 'caiyun', 'yun139', '139'],
};

export function providerEnabled(settings, provider) {
  const value = settings.providers?.[provider];
  requireValue(value === undefined || typeof value === 'boolean', 'INVALID_ARGUMENT');
  return value === true;
}

function panProvider(flag, settings) {
  const label = String(flag).trim().toLowerCase();
  requireValue(Array.isArray(settings.mappings), 'INVALID_ARGUMENT');
  const matches = alias => alias.trim().length > 0 && label.includes(alias.trim().toLowerCase());
  const configured = settings.mappings.find(item => item.aliases.some(matches));
  if (configured) {
    requireValue(Object.hasOwn(defaults, configured.provider), 'INVALID_ARGUMENT');
    return configured.provider;
  }
  return Object.keys(defaults).find(provider =>
    [...defaults[provider], ...settings.mappings.filter(item => item.provider === provider)
      .flatMap(item => item.aliases)].some(matches));
}

function decodeClearKeyBytesHex(value, { allowUuid = false } = {}) {
  if (typeof value !== 'string') return null;
  let text = value.trim();
  if (allowUuid && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(text))
    text = text.replaceAll('-', '');
  if (/^[0-9a-f]{32}$/i.test(text)) return text.toLowerCase();
  if (!/^[A-Za-z0-9+/_-]{22}(?:==)?$/.test(text)) return null;
  const bytes = Buffer.from(text.slice(0, 22).replaceAll('-', '+').replaceAll('_', '/') + '==', 'base64');
  return bytes.length === 16 ? bytes.toString('hex') : null;
}

function normalizeCatDrm(drm) {
  if (!drm || typeof drm !== 'object' || Array.isArray(drm) ||
    (String(drm.type ?? '').toLowerCase() !== 'clearkey' &&
      String(drm.keySystem ?? '').toLowerCase() !== 'org.w3.clearkey') ||
    typeof drm.key !== 'string' || drm.clearKeys !== undefined || drm.keys !== undefined) return drm;
  const raw = drm.key.trim();
  if (!raw) return drm;
  const clearKeys = {};
  const addPair = (kid, key) => {
    const kidHex = decodeClearKeyBytesHex(kid, { allowUuid: true });
    const keyHex = decodeClearKeyBytesHex(key);
    if (kidHex === null || keyHex === null || Object.hasOwn(clearKeys, kidHex)) return false;
    clearKeys[kidHex] = keyHex;
    return true;
  };
  if (raw.startsWith('{')) {
    let rows;
    try { rows = parseJSONText(raw)?.keys; } catch { return drm; }
    if (!Array.isArray(rows) || !rows.length) return drm;
    for (const row of rows) if (row?.kty !== 'oct' || !addPair(row.kid, row.k)) return drm;
  } else {
    for (const part of raw.split(',')) {
      const pair = part.split(':');
      if (pair.length !== 2 || !addPair(pair[0], pair[1])) return drm;
    }
  }
  const { key, ...fields } = drm;
  return { ...fields, clearKeys };
}

/**
 * Keep ordinary Cat output in its public CatPaw shape. Only intercepted,
 * enabled built-in pan shares are rewritten as standard share URL episodes.
 */
export function normalizeCatOutput(input, { shares = [], settings, mapUrl, operation,
  resolveReference }) {
  let result = cloneJSONValue(input);
  if (typeof result === 'string') {
    try { result = parseJSONText(result); } catch { return result; }
  }
  if (!result || typeof result !== 'object' || Array.isArray(result)) return result;
  const capturedShares = shares.filter(share => providerEnabled(settings, share.provider));
  const references = new Map(shares.map(share => ['meow_' + shareIdentity(share), share]));
  const reference = resolveReference ?? ((value, label) => {
    const lookup = token => references.has(token) ? new Set([token]) : undefined;
    const raw = panReferenceKeys(value, lookup), title = panReferenceKeys(label, lookup, { scalar: false });
    const keys = new Set([...raw.keys, ...title.keys]);
    if (raw.unknown || title.unknown || keys.size > 1) throw fault('PAN_INTERCEPTION_UNSUPPORTED');
    return references.get([...keys][0]) ?? null;
  });
  const map = value => {
    if (typeof value !== 'string') return value;
    try { return mapUrl?.(value) ?? value; }
    catch { return value; }
  };
  const rewriteShape = (value, nested = false) => {
    if (typeof value === 'string') return map(value);
    if (Array.isArray(value)) return value.map(item => rewriteShape(item, nested));
    if (!value || typeof value !== 'object') return value;
    return Object.fromEntries(Object.entries(value).map(([key, item]) => {
      if (['header', 'headers', 'cookie', 'cookies'].includes(key.toLowerCase())) return [key, item];
      const urlField = /(?:^|_)(?:url|urls|src|source|proxy|subs|subtitle|subtitles|lrc|lyric|extra|danmu|danmaku|danmuku|m3u8|mpd)$/i.test(key) ||
        /(?:Url|URL|Urls|URLs)$/.test(key);
      return [key, nested || urlField ? rewriteShape(item, true) : item];
    }));
  };
  let emittedShares = 0;
  for (const item of (Array.isArray(result.list) ? result.list : [])) {
    if (!item || typeof item !== 'object') continue;
    for (const field of ['vod_pic', 'pic', 'poster', 'logo']) {
      if (typeof item[field] === 'string') item[field] = map(item[field]);
    }
    const hasPlayStrings = typeof item.vod_play_from === 'string' && typeof item.vod_play_url === 'string';
    const emptyPlay = !String(item.vod_play_from ?? '').trim() && !String(item.vod_play_url ?? '').trim();
    const captureOnly = operation === 'detail' && result.list.length === 1 && capturedShares.length && emptyPlay;
    if (!captureOnly && !hasPlayStrings) continue;
    const flags = (hasPlayStrings ? item.vod_play_from : '').split('$$$');
    const lines = (hasPlayStrings ? item.vod_play_url : '').split('$$$');
    if (flags.length !== lines.length) continue;
    const normalized = [], seen = new Map(), opaqueProviders = new Set();
    let opaque = false;
    const appendShare = share => {
      const key = shareIdentity(share);
      const previous = seen.get(key);
      if (previous && (previous.share.password || !share.password)) return;
      const url = formatShareUrl(share);
      const label = `${names[share.provider]}-${share.shareId}`;
      if (previous) {
        previous.share = share;
        normalized[previous.lineIndex].line = `${label}$${url}`;
      } else {
        seen.set(key, { share, lineIndex: normalized.length });
        emittedShares++;
        normalized.push({ flag: label, line: `${label}$${url}` });
      }
    };
    for (let lineIndex = 0; lineIndex < Math.min(flags.length, lines.length); lineIndex++) {
      const namedProvider = panProvider(flags[lineIndex], settings);
      const parts = lines[lineIndex] === '' ? [] : lines[lineIndex].split(/#(?!\/(?:m|w|p)\/i\/)/);
      const remaining = [];
      for (const part of parts) {
        const separator = part.indexOf('$');
        const raw = separator >= 0 ? part.slice(separator + 1) : part;
        const local = map(raw);
        const original = separator >= 0 ? part.slice(0, separator + 1) + local : local;
        const issued = reference(raw, separator >= 0 ? part.slice(0, separator) : undefined);
        if (issued && !providerEnabled(settings, issued.provider))
          throw fault('PAN_INTERCEPTION_UNSUPPORTED');
        let share = issued ?? parseShare(raw);
        if (share) share = capturedShares.find(entry => shareIdentity(entry) === shareIdentity(share)) ?? share;
        if (share && providerEnabled(settings, share.provider)) {
          appendShare(share);
        } else {
          let targetProvider;
          try { targetProvider = providerForHost(new URL(raw).hostname.toLowerCase().replace(/\.$/, '')); } catch {}
          if (targetProvider && providerEnabled(settings, targetProvider)) opaqueProviders.add(targetProvider);
          if (!/^https?:\/\//i.test(raw)) {
            opaque = true;
            if (namedProvider && providerEnabled(settings, namedProvider)) opaqueProviders.add(namedProvider);
          }
          remaining.push(original);
        }
      }
      if (remaining.length || !parts.length && (flags[lineIndex] || !capturedShares.length))
        normalized.push({ flag: flags[lineIndex], line: remaining.join('#') });
    }
    if ([...opaqueProviders].some(provider => capturedShares.some(share => share.provider === provider) ||
      [...seen.values()].some(entry => entry.share.provider === provider)))
      throw fault('PAN_INTERCEPTION_UNSUPPORTED');
    // Invocation captures belong to a detail, never to every item of a batch.
    if (result.list.length === 1 && (operation === 'detail' || operation === undefined)) {
      if (opaque && capturedShares.some(share => !seen.has(shareIdentity(share))))
        throw fault('PAN_INTERCEPTION_UNSUPPORTED');
      for (const share of capturedShares) appendShare(share);
    }
    item.vod_play_from = normalized.map(row => row.flag).join('$$$');
    item.vod_play_url = normalized.map(row => row.line).join('$$$');
  }
  if (operation === 'detail' && capturedShares.length && emittedShares === 0)
    throw fault('PAN_INTERCEPTION_UNSUPPORTED');
  for (const field of ['url', 'urls', 'playUrl', 'play_url', 'proxy', 'danmuSearchUrl',
    'danmu', 'danmaku', 'danmuku', 'subs', 'subtitle', 'subtitles', 'lrc', 'lyric', 'extra']) {
    if (Object.hasOwn(result, field)) result[field] = rewriteShape(result[field], true);
  }
  if (Object.hasOwn(result, 'drm')) result.drm = normalizeCatDrm(result.drm);
  return result;
}
