import { classifySiteContentKind } from './rules.js';
import { createHash } from 'node:crypto';
import { stringifyJSONValue } from '@meowfilm/runtime-bridge/json';
import { parseShare } from '@meowfilm/runtime-bridge/pan-resource';
import { buildEpisodeMap } from './episodes.js';
import { fields, isIdentifier, resultDetailId, text } from './identity.js';
import { invokeRecognition, providerFamily } from './rules.js';

const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const identity = value => createHash('sha256').update(stringifyJSONValue(value)).digest('hex');
const scalar = value => typeof value === 'string' || typeof value === 'number';
const coordinate = value => Number.isSafeInteger(value) && value >= 0 ? value : undefined;

function invalidDetail() {
  throw Object.assign(new Error('Invalid film playback detail'), { code: 'INVALID_DETAIL' });
}

function stringifyPlayField(value) {
  if (value === undefined || value === null) return '';
  if (typeof value === 'string') return value;
  if (typeof value === 'number' || typeof value === 'boolean') return String(value);
  if (Array.isArray(value)) {
    return value
      .filter(item => item !== undefined && item !== null)
      .map(item => typeof item === 'string' ? item : (typeof item === 'number' || typeof item === 'boolean' ? String(item) : ''))
      .join('$$$');
  }
  return '';
}

function parseEpisodeString(rawItem) {
  const trimmed = rawItem.trim();
  if (!trimmed) return null;
  const separator = trimmed.indexOf('$');
  if (separator < 0) return { name: trimmed, id: trimmed };
  const rawName = trimmed.slice(0, separator).trim();
  const rest = trimmed.slice(separator + 1).trim();
  if (!rest) return null;
  const nextSep = rest.indexOf('$');
  if (nextSep < 0) return { name: rawName || rest, id: rest };
  const firstPart = rest.slice(0, nextSep).trim();
  const secondPart = rest.slice(nextSep + 1).trim();
  if (/^https?:\/\//i.test(firstPart)) {
    const share = parseShare(firstPart);
    if (share) {
      const pwdToken = secondPart.split('$', 1)[0].trim();
      const parsedShare = /^[A-Za-z0-9]{1,16}$/.test(pwdToken) ? parseShare(firstPart, pwdToken) : share;
      return { name: rawName || firstPart, id: firstPart, ...(parsedShare ? { share: parsedShare } : {}) };
    }
    return { name: rawName || firstPart, id: firstPart };
  }
  if (!firstPart) {
    const fallback = rest.split('$').map(part => part.trim()).find(Boolean) ?? '';
    return fallback ? { name: rawName || fallback, id: fallback } : null;
  }
  return { name: rawName || rest, id: rest };
}

function extractRawNameFromPlayId(playId) {
  if (typeof playId !== 'string') return '';
  const raw = playId.trim();
  if (!raw) return '';
  const fields = raw.split('*');
  if (fields.length === 7 && /^https?:\/\//i.test(fields[0].trim())) return '';
  const stripMeta = value => {
    let out = typeof value === 'string' ? value.trim() : '';
    if (!out) return '';
    const dollarIdx = out.indexOf('$');
    if (dollarIdx > 0) out = out.slice(0, dollarIdx);
    out = out.replace(/#\[[^\]]*\]\s*$/g, '');
    out = out.replace(/\s*\[\s*\d+(?:\.\d+)?\s*(?:[KMGT]?B)\s*\]\s*$/gi, '');
    out = out.replace(/^【[^】]{1,16}】\s*/g, '');
    return out.trim();
  };
  if (raw.includes('***')) {
    const hit = raw.split('***').slice(1).map(stripMeta).find(Boolean);
    if (hit) return hit;
  }
  if (raw.includes('|||')) {
    const hit = raw.split('|||').slice(1).map(stripMeta).find(Boolean);
    if (hit) return hit;
  }
  const pipeParts = raw.split('|').map(stripMeta).filter(Boolean);
  if (pipeParts.length >= 4) return pipeParts[pipeParts.length - 1];
  if (raw.includes('*') && !/^https?:\/\//i.test(raw)) {
    const starParts = raw.split('*').map(stripMeta).filter(Boolean);
    if (starParts.length) return starParts[starParts.length - 1];
  }
  return '';
}

function normalizeEpisode(item, index, { provider, source, panSettings, media } = {}) {
  if (typeof item === 'string') {
    item = parseEpisodeString(item);
    if (!item) return null;
  }
  if (!object(item)) return null;
  const playId = item.playId ?? item.url ?? item.id;
  if (playId !== undefined && !scalar(playId)) return null;
  if (item.id !== undefined && !scalar(item.id)) return null;
  if (item.share !== undefined && !object(item.share)) return null;
  const parsed = typeof playId === 'string' ? parseShare(playId) : null;
  const shareCandidate = item.share ?? parsed;
  const hosted = source?.engine === 'pan' || Boolean(shareCandidate &&
    panSettings?.providers?.[shareCandidate.provider] === true);
  const share = hosted ? shareCandidate ?? undefined : undefined;
  const actualProvider = item.provider ?? provider ?? share?.provider;
  const rowId = item.id ?? playId;
  if (rowId === undefined || (typeof rowId === 'string' && rowId.trim() === '')) return null;
  const result = { ...media, ...item, id: rowId, name: item.name ?? '',
    index: item.index ?? index };
  delete result.file;
  if (media?.filename !== undefined && item.fileName === undefined) result.fileName = media.filename;
  if (result.rawName === undefined && result.fileName === undefined && typeof playId === 'string') {
    const extracted = extractRawNameFromPlayId(playId);
    if (extracted) result.rawName = extracted;
  }
  if (playId !== undefined) result.playId = playId;
  if (item.path !== undefined) result.path = item.path;
  if (share !== undefined) result.share = share;
  if (!hosted) delete result.share;
  if (actualProvider !== undefined) result.provider = actualProvider;
  return result;
}

function extractDetailEntries(raw) {
  if (Array.isArray(raw)) return raw.filter(object);
  if (raw.list !== undefined) {
    if (raw.list === null) return [];
    if (!Array.isArray(raw.list)) invalidDetail();
    return raw.list.filter(object);
  }
  if (raw.items !== undefined) {
    if (raw.items === null) return [];
    if (!Array.isArray(raw.items)) invalidDetail();
    return raw.items.filter(object);
  }
  if (raw.data !== undefined && raw.lines === undefined && raw.files === undefined &&
      raw.vod_play_url === undefined && raw.vod_play_from === undefined &&
      raw.play_url === undefined && raw.play_from === undefined &&
      raw.playUrl === undefined && raw.playFrom === undefined) {
    if (raw.data === null) return [];
    if (Array.isArray(raw.data)) return raw.data.filter(object);
    if (object(raw.data)) {
      if (raw.data.list !== undefined) {
        if (raw.data.list === null) return [];
        if (!Array.isArray(raw.data.list)) invalidDetail();
        return raw.data.list.filter(object);
      }
      if (raw.data.items !== undefined) {
        if (raw.data.items === null) return [];
        if (!Array.isArray(raw.data.items)) invalidDetail();
        return raw.data.items.filter(object);
      }
      if (Array.isArray(raw.data.vod_list)) return raw.data.vod_list.filter(object);
      return [raw.data];
    }
  }
  return [raw];
}

function parseEntryLines(detail, { source, panSettings, occurrences, seenPlaySignatures }) {
  if (Array.isArray(detail.lines)) {
    const lines = [];
    for (const line of detail.lines) {
      if (!object(line) || !Array.isArray(line.episodes)) continue;
      const id = line.id ?? line.flag ?? line.label;
      if (!scalar(id) || (typeof id === 'string' && id.trim() === '')) continue;
      const episodes = [];
      for (const item of line.episodes) {
        const ep = normalizeEpisode(item, episodes.length, { provider: line.provider, source, panSettings });
        if (ep) episodes.push(ep);
      }
      lines.push({ ...line, id, label: line.label ?? line.flag ?? String(id), flag: line.flag ?? id, episodes });
    }
    return lines;
  }
  if (Array.isArray(detail.files)) {
    const episodes = [];
    for (const item of detail.files) {
      const ep = normalizeEpisode(item, episodes.length, { provider: detail.provider, source, panSettings });
      if (ep) episodes.push(ep);
    }
    const firstProvider = episodes[0]?.provider ?? detail.provider;
    const provider = episodes.every(item => item.provider === firstProvider) ? firstProvider : undefined;
    const id = detail.lineId ?? provider ?? detail.provider ?? '线路1';
    if (!scalar(id)) invalidDetail();
    return [{ id, label: detail.label ?? String(id), ...(provider === undefined ? {} : { provider }), episodes }];
  }
  const fromText = stringifyPlayField(detail.vod_play_from ?? detail.play_from ?? detail.playFrom);
  const urlText = stringifyPlayField(detail.vod_play_url ?? detail.play_url ?? detail.playUrl);
  if (urlText.trim() === '') return [];
  const rawFlags = fromText.trim() === '' ? [] : fromText.split('$$$');
  const rawUrls = urlText.split('$$$');
  const count = Math.max(rawFlags.length, rawUrls.length);
  const lines = [];
  for (let lineIndex = 0; lineIndex < count; lineIndex++) {
    const rawFlag = lineIndex < rawFlags.length ? rawFlags[lineIndex].trim() : '';
    const rawUrlSegment = lineIndex < rawUrls.length ? rawUrls[lineIndex].trim() : '';
    if (rawUrlSegment === '') continue;
    const baseFlag = rawFlag || `线路${lineIndex + 1}`;
    const hasSubFlags = rawFlag.includes('|||');
    const hasSubUrls = rawUrlSegment.includes('|||');
    const subFlags = hasSubFlags ? rawFlag.split('|||') : [baseFlag];
    const subUrls = hasSubUrls ? rawUrlSegment.split('|||') : [rawUrlSegment];
    const subCount = Math.max(subFlags.length, subUrls.length);
    for (let subIndex = 0; subIndex < subCount; subIndex++) {
      const subSegment = subIndex < subUrls.length ? subUrls[subIndex].trim() : '';
      if (subSegment === '') continue;
      const subFlagRaw = subIndex < subFlags.length ? subFlags[subIndex].trim() : '';
      const flag = subFlagRaw || (hasSubFlags ? `线路${lineIndex + 1}-${subIndex + 1}` : baseFlag);
      const rawParts = subSegment.split(/#(?!\/(?:m|w|p)\/i\/)/).map(part => part.trim()).filter(Boolean);
      const episodes = [];
      for (const part of rawParts) {
        const ep = normalizeEpisode(part, episodes.length, { source, panSettings });
        if (ep) episodes.push(ep);
      }
      if (episodes.length === 0) continue;
      const signature = `${flag}\0${episodes.map(ep => String(ep.playId ?? ep.id)).join('\x1f')}`;
      if (seenPlaySignatures.has(signature)) continue;
      seenPlaySignatures.add(signature);
      const occurrence = occurrences.get(flag) ?? 0;
      occurrences.set(flag, occurrence + 1);
      const id = occurrence === 0 ? flag : `line:${identity([flag, occurrence])}`;
      const firstProvider = episodes[0]?.provider;
      const provider = providerFamily(firstProvider) && episodes.every(item => item.provider === firstProvider)
        ? firstProvider : undefined;
      lines.push({ id, flag, label: flag, ...(provider === undefined ? {} : { provider }), episodes });
    }
  }
  return lines;
}

function extractNavigationItem(entry, { requested, hasPlayableLines, structured }) {
  const itemId = resultDetailId(entry);
  const validId = itemId !== undefined && isIdentifier(itemId);
  const name = text(entry.vod_name ?? entry.title ?? entry.name);
  const remark = text(entry.vod_remarks ?? entry.remark);
  const tag = text(entry.vod_tag);

  if (object(entry.vod_navigation)) {
    let action = text(entry.vod_navigation.action);
    if (!action) action = tag.toLowerCase() === 'folder' ? 'category' : 'detail';
    if (/^[A-Za-z][A-Za-z0-9_-]*$/.test(action)) {
      let payload = object(entry.vod_navigation.payload) ? entry.vod_navigation.payload : null;
      if (!payload) {
        const navId = entry.vod_navigation.id ?? (validId ? itemId : undefined);
        if (navId !== undefined && isIdentifier(navId)) {
          payload = action === 'category' ? { id: navId, page: 1, filter: true, filters: {} } : { id: navId };
        }
      }
      if (payload) {
        return {
          kind: 'navigation',
          id: validId ? itemId : (payload.id !== undefined && isIdentifier(payload.id) ? payload.id : undefined),
          name,
          remark,
          tag,
          action,
          payload,
          raw: entry,
        };
      }
    }
  }

  if (!hasPlayableLines && tag.toLowerCase() === 'folder' && validId) {
    return { kind: 'folder', id: itemId, name, remark, tag, raw: entry };
  }

  if (!hasPlayableLines && !structured && validId &&
      (requested === undefined || String(itemId) !== String(requested))) {
    return { kind: 'intermediate', id: itemId, name, remark, tag, raw: entry };
  }

  return null;
}

export function normalizeDetail(raw, { source, panSettings = { providers: {} } } = {}) {
  const requested = source?.detailId;
  if (requested !== undefined && !isIdentifier(requested)) invalidDetail();
  if (raw === null || raw === undefined || (typeof raw === 'string' && raw.trim() === '')) {
    const rawTitle = text(source?.rawTitle ?? source?.title);
    const remark = text(source?.remark);
    return {
      lines: [], navigationItems: [], raw, source,
      ...(requested === undefined ? {} : { detailId: requested }),
      ...(rawTitle ? { rawTitle } : {}),
      ...(remark ? { remark } : {}),
    };
  }
  if (!object(raw) && !Array.isArray(raw)) invalidDetail();
  const entries = extractDetailEntries(raw);
  if (entries.length === 0) {
    const rawTitle = text(object(raw) ? (raw.vod_name ?? raw.title ?? raw.name ?? raw.rawTitle) : '') ||
      text(source?.rawTitle ?? source?.title);
    const remark = text(object(raw) ? (raw.vod_remarks ?? raw.remark) : '') || text(source?.remark);
    return {
      lines: [], navigationItems: [], raw, source,
      ...(requested === undefined ? {} : { detailId: requested }),
      ...(rawTitle ? { rawTitle } : {}),
      ...(remark ? { remark } : {}),
    };
  }

  const sourceKey = text(source?.key);
  const occurrences = new Map();
  const seenPlaySignatures = new Set();
  const seenLineKeys = new Set();
  const seenNavKeys = new Set();
  const lines = [];
  const navigationItems = [];
  let matchedEntry = null;
  let firstPlayableEntry = null;

  for (const entry of entries) {
    const entryId = resultDetailId(entry);
    if (!matchedEntry && requested !== undefined && entryId !== undefined && String(entryId) === String(requested)) {
      matchedEntry = entry;
    }
    const structured = Array.isArray(entry.lines) || Array.isArray(entry.files);
    const entryLines = parseEntryLines(entry, { source, panSettings, occurrences, seenPlaySignatures });
    const hasPlayableLines = entryLines.some(line => line.episodes.length > 0);
    if (hasPlayableLines && !firstPlayableEntry) firstPlayableEntry = entry;
    for (const line of entryLines) {
      const dedupKey = `${String(line.id)}\0${sourceKey}`;
      if (seenLineKeys.has(dedupKey)) continue;
      seenLineKeys.add(dedupKey);
      lines.push(line);
    }
    const nav = extractNavigationItem(entry, { requested, hasPlayableLines, structured });
    if (nav) {
      const navKey = nav.kind === 'navigation'
        ? `nav:${nav.action}:${stringifyJSONValue(nav.payload)}`
        : `${nav.kind}:${String(nav.id)}`;
      if (!seenNavKeys.has(navKey)) {
        seenNavKeys.add(navKey);
        navigationItems.push(nav);
      }
    }
  }

  const primary = matchedEntry ?? (entries.length === 1 ? entries[0] : firstPlayableEntry ?? entries[0]);
  const detailId = requested !== undefined ? requested : resultDetailId(primary);
  if (detailId !== undefined && !isIdentifier(detailId)) invalidDetail();

  const topTitle = object(raw) ? text(raw.vod_name ?? raw.title ?? raw.name ?? raw.rawTitle) : '';
  const topRemark = object(raw) ? text(raw.vod_remarks ?? raw.remark) : '';
  const sourceTitle = text(source?.rawTitle ?? source?.title);
  const sourceRemark = text(source?.remark);
  const primaryTitle = text(primary.vod_name ?? primary.title ?? primary.name ?? primary.rawTitle);
  const primaryRemark = text(primary.vod_remarks ?? primary.remark);

  const isFolderListing = !matchedEntry && entries.length > 1 && lines.length === 0 && navigationItems.length > 0;
  const rawTitle = isFolderListing
    ? (topTitle || sourceTitle || primaryTitle)
    : (primaryTitle || topTitle || sourceTitle);
  const remark = isFolderListing
    ? (topRemark || sourceRemark)
    : (primaryRemark || topRemark || sourceRemark);

  return {
    lines, navigationItems, raw, source,
    normalized: true,
    panRevision: panSettings?.revision ?? '',
    ...(detailId === undefined ? {} : { detailId }),
    ...(rawTitle ? { rawTitle } : {}),
    ...(remark ? { remark } : {}),
    ...((primary.kind ?? classifySiteContentKind(primary)) === null ? {} : { kind: primary.kind ?? classifySiteContentKind(primary) }),
    ...(primary.season === undefined ? {} : { season: primary.season }),
  };
}

export function stableFileIdentity(file) {
  const reference = file.playId ?? file.path ?? file.name;
  if (!scalar(reference)) invalidDetail();
  return identity(['file', file.provider ?? null, reference]);
}

function fileIdentity(file, share, sourceIdentity, detailId, lineId, playId) {
  if (file) return stableFileIdentity(file);
  if (share) {
    const reference = share.shareId ?? share.id ?? share.url;
    if (!scalar(reference)) invalidDetail();
    return identity(['share', share.provider, reference, playId ?? null]);
  }
  if (playId === undefined) invalidDetail();
  return identity(['script', sourceIdentity, detailId, lineId, playId]);
}
export { fileIdentity as candidateResourceIdentity };
export const candidateIdentity = (source, detailId, lineId, resource) => identity([source, detailId, lineId, resource]);

function mapIndex(map, key) {
  const index = new Map();
  for (const item of map) {
    const value = key(item);
    if (value === undefined) continue;
    index.set(value, index.has(value) ? null : item);
  }
  return index;
}

export function contentResults(rows, { target, rules, signal, siblingContext } = {}) {
  return invokeRecognition(rules, { operation: 'recognition.content', rows, target, siblingContext }, { signal });
}

export function matchesResults(rows, { target, contentIdentity, rules, signal, siblingContext } = {}) {
  return invokeRecognition(rules, { operation: 'recognition.matches', rows, target,
    ...(contentIdentity === undefined ? {} : { contentIdentity }), siblingContext }, { signal });
}

export async function matchesResult(raw, options) {
  return (await matchesResults([raw], options))[0];
}

export async function recognizeCandidates(detail, {
  kind = 'tv',
  source = detail?.source,
  metadata = null,
  baselineMetadata = null,
  rules,
  panMappings = [],
  panSettings = { providers: {} },
  titleSeasonHint,
  rawTitle,
  signal,
  completeDirectory = true,
} = {}) {
  if (!['movie', 'tv', 'source', 'group'].includes(kind) || !source?.key) invalidDetail();
  const alreadyNormalized = Boolean(
    object(detail) &&
    detail.normalized === true &&
    Array.isArray(detail.lines) &&
    (detail.panRevision ?? '') === (panSettings?.revision ?? ''),
  );
  const normalized = alreadyNormalized ? detail : normalizeDetail(detail, { source, panSettings });
  const detailId = normalized.detailId ?? source.detailId;
  if (detailId === undefined) invalidDetail();
  const sourceIdentity = [source.key, source.engine ?? null, source.installationId ?? null, source.siteId ?? null];
  const candidateSource = { ...source, detailId };
  const effectiveRawTitle = text(rawTitle) || text(normalized.rawTitle) || text(source.rawTitle ?? source.title);

  const texts = await invokeRecognition(rules, {
    operation: 'recognition.candidates',
    target: { kind },
    source: fields(source, ['manualSeasonHint']),
    panMappings,
    detail: {
      ...fields(normalized, ['season']),
      ...(effectiveRawTitle ? { rawTitle: effectiveRawTitle } : {}),
      ...(Number.isSafeInteger(titleSeasonHint) && titleSeasonHint > 0 ? { titleSeason: titleSeasonHint } : {}),
      lines: normalized.lines.map(line => ({
        ...fields(line, ['season', 'label', 'flag', 'provider']),
        episodes: line.episodes.map(item => ({
          ...fields(item, ['name', 'rawName', 'fileName', 'path', 'season', 'episode', 'quality', 'hdr', 'provider']),
          ...fields({ fps: item.fps }, ['fps']),
          ...(Boolean(!item.path && item.name && /[\\/]/.test(item.name) && item.rawName && item.rawName !== item.name)
            ? { hasListDirs: true } : {}),
        })),
      })),
    },
  }, { signal });

  let textIndex = 0;
  const hasMetadata = Boolean(metadata && typeof metadata === 'object');
  const map = hasMetadata ? buildEpisodeMap(metadata) : [];
  const local = mapIndex(map, item => `${item.season}:${item.episode}`);
  const global = mapIndex(map, item => item.globalEpisode);
  const regularSeasons = new Set(map.filter(item => item.season > 0).map(item => item.season));
  const multiSeason = regularSeasons.size > 1 || Number(metadata?.number_of_seasons) > 1;
  const singleSeason = regularSeasons.size === 1 && regularSeasons.has(1) && !multiSeason;
  let season1Count = 0;
  for (const item of map) {
    if (item.season === 1 && item.episode > season1Count) season1Count = item.episode;
  }
  const baselineMap = baselineMetadata ? buildEpisodeMap(baselineMetadata) : [];
  const baselineLocal = baselineMap.length ? mapIndex(baselineMap, item => `${item.season}:${item.episode}`) : null;
  const baselineGlobal = baselineMap.length ? mapIndex(baselineMap, item => item.globalEpisode) : null;
  const baselineSeasons = new Set(baselineMap.filter(item => item.season > 0).map(item => item.season));
  const baselineSingleSeason = baselineSeasons.size === 1 && baselineSeasons.has(1);
  const allowSingleBaseline = multiSeason && (baselineSeasons.size === 1 || !baselineMetadata);

  const candidates = [];
  for (const line of normalized.lines) {
    for (const item of line.episodes) {
      const parsed = texts[textIndex++];
      if (!parsed.eligible && !completeDirectory) continue;
      const { fileName, path, season, episode, seasonRank = 0, sourceDirMaxEpisode = 0, panProvider, movie, quality } = parsed;
      const explicitGlobal = coordinate(item.globalEpisode);

      let mapped;
      let degraded = false;
      let implicitSeason = false;
      let effectiveRank = seasonRank;

      if (!movie && hasMetadata && (episode !== undefined && episode > 0 || explicitGlobal !== undefined)) {
        if (explicitGlobal !== undefined) {
          mapped = global.get(explicitGlobal);
          if (mapped && (season !== undefined && season !== mapped.season || episode !== undefined && episode !== mapped.episode)) {
            mapped = undefined;
          }
        }
        if (!mapped && season !== undefined && episode !== undefined) {
          const localMatch = local.get(`${season}:${episode}`);
          if (localMatch && (explicitGlobal === undefined || localMatch.globalEpisode === explicitGlobal)) {
            mapped = localMatch;
          } else if (allowSingleBaseline && season1Count > 0 && sourceDirMaxEpisode > season1Count) {
            const globalMatch = global.get(episode);
            if (globalMatch) { mapped = globalMatch; degraded = true; }
          }
        } else if (!mapped && season === undefined && episode !== undefined) {
          if (singleSeason) {
            const localMatch = local.get(`1:${episode}`);
            if (localMatch && (explicitGlobal === undefined || localMatch.globalEpisode === explicitGlobal)) {
              mapped = localMatch;
            }
          } else if (multiSeason) {
            if (allowSingleBaseline && season1Count > 0 && sourceDirMaxEpisode > season1Count) {
              const globalMatch = global.get(episode);
              if (globalMatch) { mapped = globalMatch; degraded = true; effectiveRank = 0; }
            }
            if (!mapped && season1Count > 0 && episode <= season1Count) {
              // Unseasoned title & unseasoned file can serve as lowest-priority Season 1 fallback.
              const localMatch = local.get(`1:${episode}`);
              if (localMatch) { mapped = localMatch; implicitSeason = true; effectiveRank = 0; }
            }
          }
        }
        if (!mapped && baselineMap.length > 0) {
          let baselineHit;
          if (explicitGlobal !== undefined) {
            baselineHit = baselineGlobal.get(explicitGlobal);
            if (baselineHit && (season !== undefined && season !== baselineHit.season || episode !== undefined && episode !== baselineHit.episode)) {
              baselineHit = undefined;
            }
          }
          if (!baselineHit && season !== undefined && episode !== undefined) {
            const localHit = baselineLocal.get(`${season}:${episode}`);
            if (localHit && (explicitGlobal === undefined || localHit.globalEpisode === explicitGlobal)) {
              baselineHit = localHit;
            }
          } else if (!baselineHit && season === undefined && episode !== undefined && baselineSingleSeason) {
            const localHit = baselineLocal.get(`1:${episode}`);
            if (localHit && (explicitGlobal === undefined || localHit.globalEpisode === explicitGlobal)) {
              baselineHit = localHit;
              implicitSeason = true;
              effectiveRank = 0;
            }
          }
          if (baselineHit) {
            mapped = (baselineHit.globalEpisode !== undefined ? global.get(baselineHit.globalEpisode) : undefined)
              ?? local.get(`${baselineHit.season}:${baselineHit.episode}`)
              ?? baselineHit;
          }
        }
      }

      const resourceIdentity = fileIdentity(undefined, item.share, sourceIdentity, detailId, line.id, item.playId);
      const rawProvider = item.provider ?? line.provider ?? item.share?.provider;
      const resolvedPan = providerFamily(rawProvider) ?? providerFamily(panProvider);
      const candidate = {
        id: candidateIdentity(sourceIdentity, detailId, line.id, resourceIdentity),
        fileIdentity: resourceIdentity,
        source: candidateSource,
        detailId,
        lineId: line.id,
        lineLabel: line.label,
        flag: line.flag ?? line.id,
        name: item.name,
        fileName,
        episodeId: item.id,
        index: item.index,
        kind,
        eligible: parsed.eligible,
        seasonRank: effectiveRank,
        ...(degraded ? { degraded: true } : {}),
        ...(implicitSeason ? { implicitSeason: true } : {}),
        ...(path === undefined ? {} : { path }),
        ...(item.rawName === undefined ? {} : { rawName: item.rawName }),
        ...(rawProvider === undefined ? {} : { provider: rawProvider }),
        ...(resolvedPan === undefined ? {} : { panProvider: resolvedPan }),
        ...Object.fromEntries(['resolution', 'fps', 'codec'].flatMap(field => {
          const value = item[field];
          return value === undefined ? [] : [[field, value]];
        })),
        ...(quality ? { quality } : {}),
        ...(item.share === undefined ? {} : { share: item.share }),
        ...(item.playId === undefined ? {} : { playId: item.playId }),
      };

      if (!movie) {
        if (mapped) {
          candidate.season = mapped.season;
          candidate.episode = mapped.episode;
          if (mapped.globalEpisode !== undefined) candidate.globalEpisode = mapped.globalEpisode;
        } else if (!hasMetadata && episode !== undefined && episode > 0) {
          candidate.season = season !== undefined && season > 0 ? season : 1;
          candidate.episode = episode;
          if (season === undefined || season <= 0) {
            candidate.implicitSeason = true;
            candidate.seasonRank = 0;
          }
          if (explicitGlobal !== undefined && explicitGlobal > 0) candidate.globalEpisode = explicitGlobal;
        } else if (!hasMetadata) {
          if (season !== undefined) candidate.season = season;
          if (episode !== undefined) candidate.episode = episode;
        }
      }
      candidates.push(candidate);
    }
  }
  return candidates;
}
