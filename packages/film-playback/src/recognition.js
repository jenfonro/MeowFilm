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

function normalizeEpisode(item, index, { provider, source, panSettings, media } = {}) {
  if (typeof item === 'string') {
    const separator = item.indexOf('$');
    item = separator >= 0 ? { name: item.slice(0, separator), id: item.slice(separator + 1) } : { name: item, id: item };
  }
  if (!object(item)) invalidDetail();
  const playId = item.playId ?? item.url ?? item.id;
  if (playId !== undefined && !scalar(playId)) invalidDetail();
  if (item.id !== undefined && !scalar(item.id)) invalidDetail();
  if (item.share !== undefined && !object(item.share)) invalidDetail();
  const parsed = typeof playId === 'string' ? parseShare(playId) : null;
  const shareCandidate = item.share ?? parsed;
  const hosted = source?.engine === 'pan' || Boolean(shareCandidate &&
    panSettings?.providers?.[shareCandidate.provider] === true);
  const share = hosted ? shareCandidate ?? undefined : undefined;
  const actualProvider = item.provider ?? provider ?? share?.provider;
  const rowId = item.id ?? playId;
  if (rowId === undefined) invalidDetail();
  const result = { ...media, ...item, id: rowId, name: item.name ?? '',
    index: item.index ?? index };
  delete result.file;
  if (media?.filename !== undefined && item.fileName === undefined) result.fileName = media.filename;
  if (playId !== undefined) result.playId = playId;
  if (item.path !== undefined) result.path = item.path;
  if (share !== undefined) result.share = share;
  if (!hosted) delete result.share;
  if (actualProvider !== undefined) result.provider = actualProvider;
  return result;
}

export function normalizeDetail(raw, { source, panSettings = { providers: {} } } = {}) {
  if (!object(raw)) invalidDetail();
  const requested = source?.detailId;
  if (requested !== undefined && !isIdentifier(requested)) invalidDetail();
  let detail = raw;
  if (raw.list !== undefined) {
    if (!Array.isArray(raw.list)) invalidDetail();
    if (raw.list.length === 0) {
      const rawTitle = text(source?.rawTitle ?? source?.title);
      const remark = text(source?.remark);
      return {
        lines: [], raw, source,
        ...(requested === undefined ? {} : { detailId: requested }),
        ...(rawTitle ? { rawTitle } : {}),
        ...(remark ? { remark } : {}),
      };
    }
    if (raw.list.length === 1) {
      if (!object(raw.list[0])) invalidDetail();
      detail = raw.list[0];
    } else {
      let vodIndex = requested === undefined ? -1
        : raw.list.findIndex(item => resultDetailId(item) === requested);
      if (vodIndex < 0 && requested !== undefined) {
        vodIndex = raw.list.findIndex(item => {
          const itemId = resultDetailId(item);
          return itemId !== undefined && String(itemId) === String(requested);
        });
      }
      if (vodIndex < 0 || !object(raw.list[vodIndex])) invalidDetail();
      detail = raw.list[vodIndex];
    }
  }
  const detailId = requested !== undefined ? requested : resultDetailId(detail);
  if (detailId !== undefined && !isIdentifier(detailId)) invalidDetail();
  const rawTitle = text(detail.vod_name ?? detail.title ?? detail.name) || text(source?.rawTitle ?? source?.title);
  const remark = text(detail.vod_remarks ?? detail.remark) || text(source?.remark);
  let lines;
  if (Array.isArray(detail.lines)) {
    lines = detail.lines.map(line => {
      if (!object(line) || !Array.isArray(line.episodes)) invalidDetail();
      const id = line.id ?? line.flag ?? line.label;
      if (!scalar(id)) invalidDetail();
      return { ...line, id, label: line.label ?? line.flag ?? String(id), flag: line.flag ?? id,
        episodes: line.episodes.map((item, index) => normalizeEpisode(item, index, { provider: line.provider, source, panSettings })) };
    });
  } else if (Array.isArray(detail.files)) {
    const episodes = detail.files.map((item, index) => normalizeEpisode(item, index, { provider: detail.provider, source, panSettings }));
    const firstProvider = episodes[0]?.provider ?? detail.provider;
    const provider = episodes.every(item => item.provider === firstProvider) ? firstProvider : undefined;
    const id = detail.lineId ?? provider ?? detail.provider;
    if (!scalar(id)) invalidDetail();
    lines = [{ id, label: detail.label ?? String(id), ...(provider === undefined ? {} : { provider }), episodes }];
  } else {
    const playFrom = detail.vod_play_from;
    const playUrl = detail.vod_play_url;
    if ((playFrom !== undefined && playFrom !== null && typeof playFrom !== 'string') ||
        (playUrl !== undefined && playUrl !== null && typeof playUrl !== 'string')) {
      invalidDetail();
    }
    const fromText = typeof playFrom === 'string' ? playFrom : '';
    const urlText = typeof playUrl === 'string' ? playUrl : '';
    if (urlText.trim() === '') {
      lines = [];
    } else if (fromText.trim() === '') {
      invalidDetail();
    } else {
      const flags = fromText.split('$$$');
      const urls = urlText.split('$$$');
      while (flags.length > 0 && urls.length > 0 &&
          flags[flags.length - 1].trim() === '' && urls[urls.length - 1].trim() === '') {
        flags.pop();
        urls.pop();
      }
      if (flags.length !== urls.length) invalidDetail();
      const occurrences = new Map();
      lines = [];
      for (let lineIndex = 0; lineIndex < flags.length; lineIndex++) {
        const flag = flags[lineIndex];
        const urlSegment = urls[lineIndex];
        if (!isIdentifier(flag)) {
          if (urlSegment.trim() === '') continue;
          invalidDetail();
        }
        const occurrence = occurrences.get(flag) ?? 0;
        occurrences.set(flag, occurrence + 1);
        const id = occurrence === 0 ? flag : `line:${identity([flag, occurrence])}`;
        const rawParts = urlSegment === '' ? []
          : urlSegment.split(/#(?!\/(?:m|w|p)\/i\/)/).filter(part => part.trim() !== '');
        const episodes = rawParts.map((item, index) => normalizeEpisode(item, index, { source, panSettings }));
        const firstProvider = episodes[0]?.provider;
        const provider = providerFamily(firstProvider) && episodes.every(item => item.provider === firstProvider)
          ? firstProvider : undefined;
        lines.push({ id, flag, label: flag, ...(provider === undefined ? {} : { provider }), episodes });
      }
    }
  }
  return {
    lines, raw, source,
    ...(detailId === undefined ? {} : { detailId }),
    ...(rawTitle ? { rawTitle } : {}),
    ...(remark ? { remark } : {}),
    ...(detail.kind === undefined ? {} : { kind: detail.kind }),
    ...(detail.season === undefined ? {} : { season: detail.season }),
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

export function contentResults(rows, { target, rules, signal } = {}) {
  return invokeRecognition(rules, { operation: 'recognition.content', rows, target }, { signal });
}

export function matchesResults(rows, { target, contentIdentity, rules, signal } = {}) {
  return invokeRecognition(rules, { operation: 'recognition.matches', rows, target,
    ...(contentIdentity === undefined ? {} : { contentIdentity }) }, { signal });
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
  const normalized = normalizeDetail(detail, { source, panSettings });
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
          ...fields(item, ['name', 'fileName', 'path', 'season', 'episode', 'quality', 'hdr', 'provider']),
          ...fields({ fps: item.fps }, ['fps']),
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
  const baselineSeasons = new Set(baselineMap.filter(item => item.season > 0).map(item => item.season));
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
