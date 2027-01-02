import { isDeepStrictEqual } from 'node:util';
import { parseShare } from '@meowfilm/runtime-bridge/pan-resource';
import { fields, identity, isIdentifier, text } from './identity.js';
import { isLineBlocked } from './policy.js';
import { formatQualityBadge, extractMaxEpisodeFromRemark, normalizeTitleKey } from './rules.js';

export { formatQualityBadge, extractMaxEpisodeFromRemark, normalizeTitleKey };

export const addressLifetime = 3 * 60_000;
const PAN_COOLDOWN_FAILURES = 3;
const PAN_COOLDOWN_MS = 10 * 60_000;

export function createPanHealth() {
  const states = new Map();
  const keyOf = provider => typeof provider === 'string' ? provider.trim().toLowerCase() : '';
  return {
    shouldSkip(provider) {
      const key = keyOf(provider);
      if (!key) return false;
      const state = states.get(key);
      if (!state || !state.cooldownUntil) return false;
      if (Date.now() < state.cooldownUntil) return true;
      state.failures = 0;
      state.cooldownUntil = 0;
      return false;
    },
    recordNetworkFailure(provider) {
      const key = keyOf(provider);
      if (!key) return;
      let state = states.get(key);
      if (!state) states.set(key, state = { failures: 0, cooldownUntil: 0 });
      if (state.cooldownUntil && Date.now() >= state.cooldownUntil) {
        state.failures = 0;
        state.cooldownUntil = 0;
      }
      state.failures += 1;
      if (state.failures >= PAN_COOLDOWN_FAILURES) {
        state.failures = 0;
        state.cooldownUntil = Date.now() + PAN_COOLDOWN_MS;
      }
    },
    recordSuccess(provider) {
      const key = keyOf(provider);
      if (!key) return;
      const state = states.get(key);
      if (state) {
        state.failures = 0;
        state.cooldownUntil = 0;
      }
    },
  };
}

export function historyHasSourceBinding(history, blocks = []) {
  if (!history || typeof history !== 'object') return false;
  const sourceKey = text(history.sourceKey);
  if (!sourceKey || !isIdentifier(history.detailId) || !isIdentifier(history.lineId) || !text(history.candidateId)) {
    return false;
  }
  if (sourceKey.startsWith('manual:') && !text(history.share?.url)) return false;
  if (Array.isArray(blocks) && blocks.length > 0 && text(history.targetId)) {
    if (isLineBlocked(blocks, history.targetId, sourceKey, history.detailId, history.lineId)) {
      return false;
    }
  }
  return true;
}

export function createSessionRecord({ id, registryKey, sessionKey, targetId, keyword, fallbackTitle,
  fallbackTitleSeason = null, fallbackPoster, kind, year, requestedSeason, requestedEpisode, restoreOnly,
  rules: capturedRules, sources: liveSources, sourcesPending = false, playIntent, kindExplicit = false }) {
  return {
    identity: { id, registryKey, sessionKey, targetId, keyword, fallbackTitle,
      fallbackTitleSeason: Number.isSafeInteger(fallbackTitleSeason) && fallbackTitleSeason > 0 ? fallbackTitleSeason : null,
      fallbackPoster, kind, kindExplicit: Boolean(kindExplicit), year, requestedSeason, requestedEpisode, restoreOnly },
    entry: { initialHistory: null, siteEntryKey: null, displayIdentity: null, resolution: 'loading', initializationError: null, activeInit: null, initialization: null },
    metadata: { tmdbSlot: null, doubanSlot: null, sources: [], views: new Map(), playbackSourceId: null,
      error: null, activeTask: null },
    browsing: { sourceId: null, lineId: null, season: requestedSeason ?? null, loading: true, refreshing: false,
      loadingMoreToken: null, error: null, userBrowsedSource: false, activeBrowse: null, pendingBrowse: null, browseWork: null },
    candidates: { rules: capturedRules, sources: liveSources, sourcesPending: Boolean(sourcesPending), noSources: false,
      results: [], resultKeys: new Set(), items: new Map(), excluded: new Set(), search: new Map(),
      discoveryComplete: false, activeSearch: null, pendingNumericSiblings: new Map(), panHealth: createPanHealth() },
    playback: { stage: 'loading', error: null, errorStage: null, selectionError: null, reportError: null,
      feedbackFailure: null, userSelected: false, playIntent, activePlayIntent: null, affinity: null,
      currentSource: null, nextEpisodeAffinity: null, stopped: false, released: false, current: null, lastFailed: null,
      constraint: { action: 'default' }, resumePosition: 0, resumeCandidateId: null, requestedPosition: undefined, position: 0, duration: 0,
      paused: false, shortVideo: false, shortVideoPrefetchKey: null, previewEpisodes: false, reportQueue: Promise.resolve(),
      refreshResolution: false, activeResolution: null, resolutionWork: null, resolvingCandidate: null,
      preserveCurrentOnFailure: false, pendingSwitchRollback: null, lockExplicitCandidate: false, syncTimer: null, syncCycleEndMs: 0, pendingPauseFinalSync: false },
    sse: { attached: true, detachedAt: 0, sequence: 0, listeners: new Set() },
  };
}

export const cancelled = error =>
  ['CLOSED', 'CANCELLED', 'STALE_ACCOUNT', 'STALE_SOURCE', 'STALE_SESSION', 'STALE_METADATA'].includes(error?.code);

export const historyPosition = row => (!row || row.ended) ? 0 : row.position;

export const manualIdentity = row => identity(fields(row, ['targetId', 'kind', 'sourceKey', 'detailId',
  'provider', 'share', 'seasonHint']));

export const metadataIdentity = row => `meta:${row.provider}:${row.kind}:${String(row.metadataId)}`;

export function parseMetadataSourceId(sourceId) {
  if (typeof sourceId !== 'string') return null;
  const match = /^meta:(tmdb|douban):(movie|tv):(.+)$/.exec(sourceId);
  if (!match) return null;
  return { provider: match[1], kind: match[2], metadataId: match[3] };
}

export function resolveIntentDirectTarget(session, intent) {
  if (intent?.mode !== 'direct') return null;
  return session?.candidates?.items?.get(intent.candidateId) ?? intent.direct ?? (intent.fileName ? { fileName: intent.fileName } : null);
}

export function resolveIntentCoordinates(intent, directTarget = null) {
  return {
    season: intent?.season ?? (intent?.mode === 'direct' ? directTarget?.season : undefined),
    episode: intent?.episode ?? (intent?.mode === 'direct' ? directTarget?.episode : undefined),
  };
}

export function formatEpisodeLabel(intent, { hasTmdb = false, directTarget = null } = {}) {
  const { season, episode } = resolveIntentCoordinates(intent, directTarget);
  if (episode > 0) return season > 1 ? `第${season}季 第${String(episode).padStart(2, '0')}集` : `第${String(episode).padStart(2, '0')}集`;
  if (intent?.mode === 'direct' && !(hasTmdb && intent.kind === 'movie')) return text(intent.fileName ?? directTarget?.fileName ?? directTarget?.name);
  return '';
}

export function matchesPlayIntentHistory(intent, history, hasTmdb = false) {
  if (!history || history.ended || !(history.position > 0) || !(history.duration > 0)) return false;
  const histCandidateId = text(history.candidateId);
  if (intent?.kind === 'movie') return hasTmdb || intent.mode === 'direct'
    ? (intent.mode !== 'direct' || Boolean(histCandidateId && histCandidateId === intent.candidateId)) : true;
  const saved = history.episode;
  if (!saved) return false;
  if (intent?.mode === 'direct' && intent.candidateId && histCandidateId && histCandidateId === intent.candidateId) return true;
  if (intent?.globalEpisode !== undefined && saved.globalEpisode !== undefined) return intent.globalEpisode === saved.globalEpisode;
  return intent?.season === saved.season && intent?.episode === saved.episode;
}

export function samePlayIntent(a, b) {
  if (!a || !b || a.mode !== b.mode || a.kind !== b.kind) return false;
  if (a.mode === 'direct') return a.candidateId === b.candidateId;
  if (a.kind === 'movie') return true;
  if (a.globalEpisode !== undefined && b.globalEpisode !== undefined) return a.globalEpisode === b.globalEpisode;
  return a.season === b.season && a.episode === b.episode;
}

export function mergeSeason(provider, metadata, season, value) {
  const key = provider === 'douban' ? 'doubanSeasons' : 'seasons';
  const rows = [...(metadata?.[key] ?? [])];
  const index = rows.findIndex(row => (row.season_number ?? row.season) === season);
  const row = {
    ...(index < 0 ? {} : rows[index]),
    ...value,
    [key === 'seasons' ? 'season_number' : 'season']: season,
  };
  if (key === 'doubanSeasons' && !Object.hasOwn(value, 'episodes')) delete row.episodes;
  if (index >= 0 && isDeepStrictEqual(rows[index], row)) return metadata;
  if (index < 0) rows.push(row);
  else rows[index] = row;
  rows.sort((a, b) => (a.season_number ?? a.season) - (b.season_number ?? b.season));
  return { ...metadata, [key]: rows };
}

export function isUnexpandedShareEpisode(ep, { isManual = false, lineExpanded = false } = {}) {
  if (lineExpanded === true) return false;
  if (isManual === true) return Boolean(ep?.share);
  return Boolean(ep?.share && parseShare(ep.playId) !== null);
}

export function lineHasUnexpandedShare(line, isManual = false) {
  return Boolean(line && !line.expanded && line.episodes?.some(ep =>
    isUnexpandedShareEpisode(ep, { isManual, lineExpanded: false })));
}

export function mergeExpandedLines(previousDetail, baseDetail) {
  if (!previousDetail?.lines?.length || !baseDetail?.lines?.length) {
    return { ...baseDetail, lines: [...(baseDetail?.lines ?? [])] };
  }
  const expandedById = new Map();
  for (const line of previousDetail.lines) {
    if (line?.expanded === true) expandedById.set(String(line.id), line);
  }
  if (!expandedById.size) {
    return { ...baseDetail, lines: [...baseDetail.lines] };
  }
  const lines = baseDetail.lines.map(line => expandedById.get(String(line.id)) ?? line);
  return { ...baseDetail, lines };
}

export function replaceLine(result, detail, index, line) {
  if (result.detail !== detail) return result.detail;
  if (detail.lines[index] === line || isDeepStrictEqual(detail.lines[index], line)) return detail;
  const lines = [...detail.lines];
  lines[index] = line;
  return result.detail = { ...detail, lines };
}

export function panDisplayLabel(provider) {
  switch (provider) {
    case 'yidong': return '移动';
    case 'tianyi': return '天翼';
    case 'quark': return '夸克';
    case 'uc': return 'UC';
    case 'baidu': return '百度';
    default: return provider || '';
  }
}

export function raceBudget(promise, remainingMs, closeSignal) {
  if (closeSignal?.aborted || remainingMs <= 0) return Promise.resolve({ timedOut: true, closed: Boolean(closeSignal?.aborted) });
  let timer;
  let onAbort;
  const timeout = new Promise(resolve => { timer = setTimeout(() => resolve({ timedOut: true, closed: false }), remainingMs); });
  const closed = closeSignal ? new Promise(resolve => { onAbort = () => resolve({ timedOut: true, closed: true }); closeSignal.addEventListener('abort', onAbort, { once: true }); }) : new Promise(() => {});
  return Promise.race([Promise.resolve(promise).then(value => ({ value })), timeout, closed]).finally(() => {
    clearTimeout(timer);
    if (onAbort) closeSignal.removeEventListener('abort', onAbort);
    Promise.resolve(promise).catch(() => {});
  });
}
