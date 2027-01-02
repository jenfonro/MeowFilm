import { randomUUID } from 'node:crypto';
import { isDeepStrictEqual } from 'node:util';
import { compareCandidates, isItemBlocked, isLineBlocked } from './policy.js';
import { providerFamily, qualityKey, scoreCandidateQuality } from './rules.js';
import { parseShare } from '@meowfilm/runtime-bridge/pan-resource';
import { clone, codeOf, fail, fields, identity, isIdentifier, object, requireValue, text } from './identity.js';
import { formatEpisodeLabel, historyHasSourceBinding, historyPosition, isPanAccountUnavailable, manualIdentity, raceBudget, replaceLine, samePlayIntent } from './session-helpers.js';

const PLAYBACK_SEARCH_TIMEOUT_MS = 15_000;
const DETAIL_PAN_GATE_MS = 10_000;
const TRANSIENT_STAGES = new Set(['cached', 'searching', 'history', 'manual', 'resolving']);

function sourceLabel(candidate) {
  const site = text(candidate?.source?.name) || text(candidate?.source?.key);
  const line = text(candidate?.lineLabel);
  return site && line && line !== site ? `${site} · ${line}` : site || line;
}



function isUnexpandedHostedShare(candidate) {
  return Boolean(candidate?.share && parseShare(candidate.playId) !== null);
}


function unexcludeCandidate(session, candidate) {
  session.candidates.excluded.delete(candidate.id);
  if (candidate.fileIdentity && ![...session.candidates.items.values()].some(value =>
    value.id !== candidate.id && value.fileIdentity === candidate.fileIdentity &&
    session.candidates.excluded.has(value.id))) {
    session.candidates.excluded.delete(candidate.fileIdentity);
  }
}

function playReceipt(play) {
  const receipt = fields(play, ['parse', 'url', 'header', 'headers', 'format', 'drm', 'watchReport']);
  // Alternate routes and their headers stay with the owning occurrence.
  if (play.danmaku) receipt.danmaku = fields(play.danmaku, ['disabled', 'url', 'headers', 'format', 'inlinePayload']);
  return receipt;
}

export function createSessionSelection({ runtime, metadata, candidates, browsing }) {
  const { data, library, streamCleaner, debug } = runtime;

  function setStage(session, token, stage, error) {
    if (token?.prewarm === true) return;
    session.playback.stage = stage;
    if (error !== undefined) session.playback.error = error;
    runtime.publish(session);
  }

  function canEarlyStopDuringDetailFission(session, result) {
    const constraint = session.playback.constraint;
    const ignoreHistoryExcluded = constraint.action === 'pan' || constraint.action === 'quality';
    const eligible = (result.recognitionCache?.candidates ?? []).filter(candidate =>
      candidates.candidateAllowed(session, candidate, { retry: ignoreHistoryExcluded }));
    if (!eligible.length) return false;
    if (constraint.action === 'pan' || constraint.action === 'quality' || constraint.action === 'quality_locked') {
      return true;
    }
    const preferences = runtime.preferences();
    const primaryRule = preferences.ruleOrder[0] ?? 'quality';
    if (primaryRule === 'quality') {
      return eligible.some(candidate => scoreCandidateQuality(candidate) >= 40);
    }
    if (primaryRule === 'pan') {
      const topPan = preferences.panOrder[0];
      return Boolean(topPan && eligible.some(candidate => providerFamily(candidate.panProvider) === topPan));
    }
    return false;
  }

  async function expandResultLines(session, result, detail, token, preferredLineId = null,
    { canSchedule, deadline, onExpanded } = {}) {
    const active = () => canSchedule ? canSchedule() : runtime.isActive(session, 'playback', token);
    const withinDeadline = () => deadline === undefined || Date.now() < deadline;
    if (!active() || !withinDeadline()) return false;
    const accounts = await data.panAccounts({ canSchedule: active }).catch(() => null);
    if (!active() || !withinDeadline()) return false;

    const panOrder = runtime.preferences().panOrder;
    const panRank = line => {
      const family = providerFamily(line?.provider);
      const index = family ? panOrder.indexOf(family) : -1;
      return index < 0 ? panOrder.length : index;
    };
    const indices = detail.lines.map((_, idx) => idx);
    indices.sort((a, b) => {
      if (preferredLineId !== null && preferredLineId !== undefined) {
        const preferred = Number(detail.lines[b]?.id === preferredLineId) -
          Number(detail.lines[a]?.id === preferredLineId);
        if (preferred) return preferred;
      }
      const rank = panRank(detail.lines[a]) - panRank(detail.lines[b]);
      return rank || a - b;
    });

    const tasks = [];
    for (const index of indices) {
      const line = result.baseDetail?.lines[index] ?? detail.lines[index];
      if (!line) continue;
      if (session.playback.playIntent.sourceFilter?.lineId !== undefined && line.id !== session.playback.playIntent.sourceFilter.lineId) continue;
      if (candidates.isLineBlocked(session, result.source.key, result.source.detailId, line.id)) continue;
      if (session.playback.constraint.action === 'pan' && providerFamily(line.provider) &&
          providerFamily(line.provider) !== providerFamily(session.playback.constraint.provider)) continue;
      if (line.expanded || !line.episodes.some(item => item.share && parseShare(item.playId) !== null)) continue;
      const shareProviders = [...new Set(line.episodes.map(item => item.share?.provider).filter(Boolean))];
      if (shareProviders.length > 0 && shareProviders.every(provider => isPanAccountUnavailable(accounts?.get(provider)))) continue;
      tasks.push(line);
    }
    if (!tasks.length) return false;

    const gateDeadline = deadline === undefined
      ? Date.now() + DETAIL_PAN_GATE_MS
      : Math.min(deadline, Date.now() + DETAIL_PAN_GATE_MS);
    const gateRemainingMs = Math.max(1, gateDeadline - Date.now());
    let gateExpired = false;
    let remaining = tasks.length;
    let anyRecognized = false;
    let earlyHit = false;
    let earlyTryChain = Promise.resolve();
    let resolveEarlyStop;
    const earlyStopDeferred = new Promise(resolve => { resolveEarlyStop = resolve; });
    let resolveGate;
    const gateWait = new Promise(resolve => { resolveGate = resolve; });
    const gateTimer = setTimeout(() => resolveGate({ timedOut: true }), gateRemainingMs);
    gateTimer.unref?.();
    let onClose;
    if (runtime.closeSignal) {
      onClose = () => resolveGate({ closed: true });
      if (runtime.closeSignal.aborted) onClose();
      else runtime.closeSignal.addEventListener('abort', onClose, { once: true });
    }
    const lineAdmitted = () => !gateExpired && !earlyHit && active() && Date.now() < gateDeadline;

    const runLine = async line => {
      try {
        const expanded = await runtime.runIO(session, token, result.source, {
          accountProviders: line.episodes.map(item => item.share?.provider ?? item.provider ?? line.provider),
        }, () => data.expand(result.source, line, {
          canSchedule: lineAdmitted,
        }));
        if (!lineAdmitted() || !result.detail) return;
        const currentIndex = result.detail.lines.findIndex(value => value.id === line.id);
        if (currentIndex < 0) return;
        replaceLine(result, result.detail, currentIndex, expanded);
        await candidates.ensureRecognized(session, result, 'playback', { canSchedule: lineAdmitted });
        if (!lineAdmitted()) return;
        anyRecognized = true;
        runtime.publish(session);
        if (remaining > 1 && canEarlyStopDuringDetailFission(session, result)) {
          if (onExpanded) {
            onExpanded();
          } else {
            earlyTryChain = earlyTryChain.then(async () => {
              if (!lineAdmitted()) return;
              if (await tryCandidate(session, token, { refresh: session.playback.refreshResolution })) {
                earlyHit = true;
                resolveEarlyStop(true);
              }
            });
            await earlyTryChain;
          }
        }
      } catch (error) {
        if (lineAdmitted()) {
          const code = codeOf(error);
          result.error = code;
          if (session.playback.playIntent.mode === 'direct' || Boolean(session.playback.playIntent.sourceFilter)) {
            session.playback.selectionError = code;
          }
          runtime.publish(session);
        }
      } finally {
        remaining -= 1;
      }
    };

    const allDone = Promise.all(tasks.map(line => runtime.tracked(runLine(line)).catch(() => {})));
    let raced;
    try {
      raced = await Promise.race([
        earlyStopDeferred.then(() => ({ early: true })),
        allDone.then(() => ({ done: true })),
        gateWait,
      ]);
    } finally {
      gateExpired = true;
      clearTimeout(gateTimer);
      if (onClose) runtime.closeSignal?.removeEventListener('abort', onClose);
    }
    await earlyTryChain;
    if (earlyHit || raced?.early) return true;
    if (!active()) return false;
    if (!anyRecognized) return false;
    if (onExpanded) {
      onExpanded();
      return false;
    }
    return await tryCandidate(session, token, { refresh: session.playback.refreshResolution });
  }

  async function installResolved(session, candidate, descriptor, cleaned, token, {
    explicit = false, position, paused, fastStartCache = null,
  } = {}) {
    if (!runtime.isActive(session, 'playback', token)) { cleaned.release(); return false; }
    const play = { ...cleaned.play, danmaku: descriptor.danmaku };
    session.playback.resolvingCandidate = null;
    session.playback.preserveCurrentOnFailure = false;
    // Update session affinity so subsequent episodes prefer the same (source, line) seamlessly!
    const resolvedAffinity = {
      sourceKey: candidate.source.key,
      detailId: candidate.detailId ?? candidate.source.detailId,
      lineId: candidate.lineId,
    };
    if (fastStartCache) {
      session.playback.nextEpisodeAffinity = resolvedAffinity;
    } else {
      session.playback.affinity = resolvedAffinity;
      session.playback.currentSource = { ...session.playback.affinity };
    }
    if (candidate.episode !== undefined && candidate.episode > 0 && session.identity.kind === 'tv') {
      session.playback.playIntent = {
        ...session.playback.playIntent,
        kind: 'tv',
        season: session.playback.playIntent.season ?? candidate.season ?? 1,
        episode: session.playback.playIntent.episode ?? candidate.episode,
        ...(candidate.globalEpisode !== undefined ? { globalEpisode: candidate.globalEpisode } : {}),
      };
    }

    const continuation = samePlayIntent(session.playback.activePlayIntent, session.playback.playIntent);

    const previous = session.playback.current;
    if (previous) {
      await runtime.onReplacingCurrent(session, previous);
      await previous.release?.();
      if (!runtime.isActive(session, 'playback', token)) { await cleaned.release?.(); return false; }
    }
    const isPrewarm = Boolean(token.prewarm && paused);
    const occurrenceId = randomUUID();
    session.playback.current = {
      id: occurrenceId,
      occurrenceId,
      candidate,
      ...(fastStartCache ? { displayOverride: fastStartCache } : {}),
      descriptor,
      routeKey: descriptor.routeKey,
      probeMeta: cleaned.probeMeta ?? descriptor.probeMeta,
      entityId: cleaned.entityId ?? descriptor.entityId,
      play,
      token,
      hasProgress: false,
      prewarm: isPrewarm,
      cleanerLastError: cleaned.lastError,
      release: cleaned.release,
      explicit,
      intent: clone(session.playback.playIntent),
      position: position !== undefined ? position
        : continuation ? session.playback.position
        : (!session.playback.resumeCandidateId || session.playback.resumeCandidateId === candidate.id ? session.playback.resumePosition : 0),
      paused: paused !== undefined ? paused : continuation ? session.playback.paused : false,
    };
    session.playback.pendingSwitchRollback = null;
    session.playback.lockExplicitCandidate = false;
    session.playback.requestedPosition = undefined;
    await pruneShortVideoNeighbors(session);
    session.playback.lastFailed = null;
    session.playback.activePlayIntent = clone(session.playback.playIntent);
    session.playback.position = session.playback.current.position;
    session.playback.paused = session.playback.current.paused;
    session.playback.duration = 0;
    if (isPrewarm) {
      session.sse.sequence += 1;
    } else {
      session.playback.stage = 'playing';
      session.playback.error = null;
      session.playback.feedbackFailure = null;
    }
    debug?.emit({
      level: 'info', cat: 'film-playback', sub: 'film.playback', event: 'playback.resolved',
      data: {
        sessionId: session.identity.id, occurrenceId, candidateId: candidate.id,
        sourceKey: candidate.source.key, provider: candidate.panProvider ?? null,
        quality: candidate.quality ?? null, explicit, continuation,
      },
    });
    if (!isPrewarm) runtime.publish(session);
    return true;
  }

  async function tryCandidate(session, token, { affinityOnly = false, refresh = false,
    skipCandidateIds = [], fastStartCache = session.playback.fastStartCache ?? null } = {}) {
    const attempted = new Set(skipCandidateIds);
    const multiSeason = browsing.isMultiSeasonSession(session);
    const preferSeason = session.playback.playIntent.season ?? 0;
    let accounts = null;

    while (runtime.isActive(session, 'playback', token)) {
      let candidate = session.playback.explicitCandidateId ? session.candidates.items.get(session.playback.explicitCandidateId) : null;
      const explicit = Boolean(candidate);
      const ignoreHistoryExcluded = session.playback.constraint.action === 'pan' || session.playback.constraint.action === 'quality';
      if (candidate && !candidates.candidateAllowed(session, candidate, { explicit, intent: session.playback.playIntent, retry: ignoreHistoryExcluded })) {
        candidate = null;
      }
      if (session.playback.explicitCandidateId && !candidate) return false;

      if (!candidate) {
        let available = [...session.candidates.items.values()].filter(value =>
          !attempted.has(value.id) &&
          (ignoreHistoryExcluded || (!session.candidates.excluded.has(value.id) &&
          !(value.fileIdentity && session.candidates.excluded.has(value.fileIdentity)))) &&
          candidates.candidateAllowed(session, value, { retry: ignoreHistoryExcluded }));

        if (accounts === null && available.some(value => Boolean(value.share?.provider))) {
          accounts = await data.panAccounts({ canSchedule: () => runtime.isActive(session, 'playback', token) }).catch(() => null);
          if (!runtime.isActive(session, 'playback', token)) return false;
        }
        if (accounts !== null) {
          available = available.filter(value =>
            !(value.share?.provider && isPanAccountUnavailable(accounts.get(value.share.provider))));
        }

        const filtered = affinityOnly && session.playback.affinity
          ? available.filter(value =>
            value.source.key === session.playback.affinity.sourceKey &&
            (value.detailId ?? value.source.detailId) === session.playback.affinity.detailId &&
            (session.playback.affinity.lineId === undefined || value.lineId === session.playback.affinity.lineId))
          : available;

        filtered.sort((a, b) => {
          if (session.playback.resumeCandidateId) {
            const rDiff = Number(b.id === session.playback.resumeCandidateId) - Number(a.id === session.playback.resumeCandidateId);
            if (rDiff) return rDiff;
          }
          // Context affinity: keep continuous playback on the same (source, line) when default constraint!
          if (session.playback.affinity && session.playback.constraint.action === 'default') {
            const sameLine = c => c.source.key === session.playback.affinity.sourceKey &&
              (c.detailId ?? c.source.detailId) === session.playback.affinity.detailId &&
              (session.playback.affinity.lineId === undefined || c.lineId === session.playback.affinity.lineId);
            const aAff = Number(sameLine(a)), bAff = Number(sameLine(b));
            if (aAff !== bAff) return bAff - aAff;
          }
          return compareCandidates(a, b, {
            preferences: runtime.preferences(),
            constraint: session.playback.constraint,
            current: session.playback.current?.candidate ?? session.playback.actionCurrent,
            multiSeason,
            preferSeason,
          });
        });
        candidate = filtered[0];
      }

      if (!runtime.isActive(session, 'playback', token)) return false;
      session.playback.explicitCandidateId = null;
      if (!candidate) return false;
      if (!runtime.currentSource(session, candidate.source)) {
        if (session.playback.lockExplicitCandidate || explicit && session.playback.playIntent.mode === 'direct') return false;
        attempted.add(candidate.id);
        continue;
      }

      if (!token.prewarm) {
        session.playback.resolvingCandidate = candidate;
        session.playback.stage = 'resolving';
        session.playback.error = null;
        runtime.publish(session);
      }
      try {
        const resolved = await runtime.runIO(session, token, candidate.source, candidate, async () => {
          if (token.skipMediaResolve) {
            if (!candidates.candidateAllowed(session, candidate, { explicit, retry: ignoreHistoryExcluded }) ||
                !runtime.isActive(session, 'playback', token)) return false;
            session.playback.resolvingCandidate = null;
            session.playback.preserveCurrentOnFailure = false;
            session.playback.selectionError = null;
            const resolvedAffinity = { sourceKey: candidate.source.key,
              detailId: candidate.detailId ?? candidate.source.detailId, lineId: candidate.lineId };
            session.playback.nextEpisodeAffinity = resolvedAffinity;
            const continuation = samePlayIntent(session.playback.activePlayIntent, session.playback.playIntent);
            const resolvedPosition = session.playback.requestedPosition !== undefined
              ? session.playback.requestedPosition
              : continuation ? session.playback.position
              : (!session.playback.resumeCandidateId || session.playback.resumeCandidateId === candidate.id ? session.playback.resumePosition : 0);
            const previous = session.playback.current;
            if (previous) {
              await runtime.onReplacingCurrent(session, previous);
              await previous.release?.();
              if (!runtime.isActive(session, 'playback', token)) return false;
            }
            const occurrenceId = randomUUID();
            const cachedDanmaku = null;
            session.playback.current = { id: occurrenceId, occurrenceId, candidate,
              mediaResolved: false, play: null, descriptor: { danmaku: cachedDanmaku, routeCacheHit: Boolean(cachedDanmaku) },
              routeKey: fastStartCache?.routeKey ?? null,
              displayOverride: fastStartCache, token, hasProgress: false, explicit,
              intent: clone(session.playback.playIntent), position: resolvedPosition, paused: Boolean(session.playback.requestedPaused) };
            session.playback.pendingSwitchRollback = null;
            session.playback.lockExplicitCandidate = false;
            session.playback.requestedPosition = undefined;
            await pruneShortVideoNeighbors(session);
            session.playback.lastFailed = null;
            session.playback.activePlayIntent = clone(session.playback.playIntent);
            session.playback.position = resolvedPosition;
            session.playback.paused = Boolean(session.playback.requestedPaused);
            session.playback.duration = 0;
            session.playback.stage = 'playing';
            session.playback.error = null;
            session.playback.feedbackFailure = null;
            runtime.publish(session);
            return true;
          }
          if (refresh) await data.invalidateResolvedAddress(candidate, { canSchedule: () => runtime.isActive(session, 'playback', token) });
          const descriptor = await data.resolve(candidate, { canSchedule: () => runtime.isActive(session, 'playback', token), refresh });
          if (!candidates.candidateAllowed(session, candidate, { explicit, retry: ignoreHistoryExcluded })) {
            return false;
          }
          if (!runtime.isActive(session, 'playback', token)) return false;
          const cleaned = descriptor.routeCacheHit && !descriptor.needsCleaner ? { play: { url: descriptor.url, headers: descriptor.headers, format: descriptor.format }, ownerId: null, format: descriptor.format, probeMeta: descriptor.probeMeta, entityId: descriptor.entityId, lastError: () => null, release() {} }
            : await streamCleaner.cleanPlayPayload(descriptor, { scope: descriptor.scope });
          if (!runtime.isActive(session, 'playback', token)) { cleaned.release(); return false; }
          await data.savePlayRoute(candidate, descriptor, cleaned);
          return installResolved(session, candidate, descriptor, cleaned, token, {
            explicit, paused: session.playback.requestedPaused,
            position: session.playback.requestedPosition, fastStartCache,
          });
        });
        if (resolved) return true;
        if (session.playback.lockExplicitCandidate) return false;
        attempted.add(candidate.id);
      } catch (error) {
        if (!runtime.isActive(session, 'playback', token)) return false;
        const errCode = codeOf(error);
        if (session.playback.lockExplicitCandidate) {
          session.playback.selectionError = errCode;
          return false;
        }
        attempted.add(candidate.id);
        if (fastStartCache?.branch === 'partial' && candidate.id === fastStartCache.candidateId &&
            session.playback.canAutoSwitch && qualityKey(fastStartCache.quality)) {
          session.playback.constraint = { action: 'quality_locked', quality: fastStartCache.quality };
          session.playback.explicitCandidateId = null;
        }
        session.playback.resolvingCandidate = null;
        if (!token.prewarm) {
          session.playback.lastFailed = {
            candidate,
            intent: clone(session.playback.playIntent),
            position: session.playback.current?.candidate.id === candidate.id ? session.playback.position : session.playback.resumePosition,
            paused: session.playback.paused,
          };
        }
        if (!ignoreHistoryExcluded && !session.playback.lockExplicitCandidate) runtime.excluded(session, candidate);
        if (token.prewarm || session.playback.playIntent.mode === 'direct' || Boolean(session.playback.playIntent.sourceFilter)) {
          session.playback.selectionError = errCode;
        }
        if (!token.prewarm) runtime.publish(session);
        if (!(explicit && session.playback.playIntent.mode === 'direct') &&
            !session.playback.lockExplicitCandidate &&
            candidate.share?.provider &&
            (errCode === 'AUTH_REQUIRED' || errCode === 'AUTH_FAILED') &&
            [...session.candidates.items.values()].some(v => v.share?.provider === candidate.share.provider && !attempted.has(v.id))) {
          accounts = await data.panAccounts({ canSchedule: () => runtime.isActive(session, 'playback', token) }).catch(() => accounts);
        }
      }
      if (explicit && session.playback.playIntent.mode === 'direct') return false;
    }
    return false;
  }

  async function consumeResult(session, result, token, preferredLineId = null) {
    if (!runtime.isActive(session, 'playback', token) || !result || !runtime.currentSource(session, result.source)) return false;
    if (result.source.engine === 'pan') return false;
    const detail = await candidates.loadDetail(session, result, token, false, false);
    if (!detail || !runtime.isActive(session, 'playback', token)) return false;
    const skipCandidateIds = (result.recognitionCache?.candidates ?? [])
      .filter(isUnexpandedHostedShare).map(candidate => candidate.id);
    if (await tryCandidate(session, token, { refresh: session.playback.refreshResolution, skipCandidateIds })) return true;
    return expandResultLines(session, result, detail, token, preferredLineId);
  }

  async function manualOutcome(row, error) {
    await library.recordManualOutcome(row, error);
  }

  async function tryHistoryShareBootstrap(session, savedHistory, token) {
    if (!savedHistory?.share?.provider || !savedHistory.share.url) return false;
    if (session.playback.constraint.action === 'pan' &&
        providerFamily(savedHistory.share.provider) !== providerFamily(session.playback.constraint.provider)) return false;
    if (candidates.isLineBlocked(session, savedHistory.sourceKey, savedHistory.detailId, savedHistory.lineId)) {
      return false;
    }
    const source = savedHistory.sourceKey?.startsWith('manual:')
      ? { key: savedHistory.sourceKey, engine: 'pan', name: savedHistory.lineLabel || '历史网盘', detailId: savedHistory.detailId }
      : session.candidates.sources.find(s => s.key === savedHistory.sourceKey);
    if (!source || (source.engine !== 'pan' && !runtime.smartSourceAllowed(session, source))) return false;

    try {
      const line = await runtime.runIO(session, token, source, { provider: savedHistory.share.provider }, () =>
        data.expand({ ...source, detailId: savedHistory.detailId }, {
          id: savedHistory.lineId,
          label: savedHistory.lineLabel || savedHistory.share.provider,
          provider: savedHistory.share.provider,
          episodes: [{
            id: savedHistory.lineId,
            name: savedHistory.title || session.identity.fallbackTitle,
            share: { ...savedHistory.share },
          }],
        }, { canSchedule: () => runtime.isActive(session, 'playback', token) }));
      if (!runtime.isActive(session, 'playback', token)) return false;

      await candidates.addResults(session, source, [{ id: savedHistory.detailId, title: savedHistory.title }], {
        kind: 'linked',
        admitted: () => runtime.isActive(session, 'playback', token),
      });
      const result = session.candidates.results.find(r => r.source.key === source.key && r.source.detailId === savedHistory.detailId);
      if (!result) return false;
      result.linkedHistory = true;
      if (!result.detail) {
        result.baseDetail = { lines: [line], detailId: savedHistory.detailId };
        result.detail = { lines: [line], detailId: savedHistory.detailId };
      } else {
        const idx = result.detail.lines.findIndex(l => l.id === line.id);
        if (idx >= 0) replaceLine(result, result.detail, idx, line);
        else result.detail = { ...result.detail, lines: [line, ...result.detail.lines] };
      }
      await candidates.ensureRecognized(session, result, 'playback');
      if (!runtime.isActive(session, 'playback', token)) return false;
      return await tryCandidate(session, token, { refresh: session.playback.refreshResolution });
    } catch (error) {
      debug?.emit({ level: 'warn', cat: 'film-playback', sub: 'film.playback', event: 'playback.history-restore-failed',
        data: { sessionId: session.identity.id, error: codeOf(error) } });
      return false;
    }
  }

  async function run(session, token, workRecord) {
    try {
      await session.entry.initialization;
      if (!runtime.isActive(session, 'playback', token)) return;
      if (session.candidates.noSources) {
        if (token.prewarm) {
          session.playback.selectionError = 'NO_VIDEO_SOURCES';
          return;
        }
        setStage(session, token, 'unavailable', 'NO_VIDEO_SOURCES');
        return;
      }
      metadata.requireFreshMetadata(session);
      if (session.playback.lockExplicitCandidate) {
        const found = await tryCandidate(session, token, { refresh: session.playback.refreshResolution });
        if (found || !runtime.isActive(session, 'playback', token)) return;
        if (session.playback.preserveCurrentOnFailure && session.playback.current) {
          session.playback.selectionError = runtime.selectionError(session, session.playback.selectionError ?? 'NO_MATCH');
          if (!rollbackPendingSwitch(session, token, { restoreActiveResolution: false })) {
            session.playback.playIntent = clone(session.playback.current.intent);
            session.playback.stage = 'playing';
            session.playback.error = null;
            session.playback.constraint = { action: 'default' };
            session.playback.resolvingCandidate = null;
            session.playback.preserveCurrentOnFailure = false;
          }
          session.playback.lockExplicitCandidate = false;
          session.playback.requestedPosition = undefined;
          runtime.publish(session);
          return;
        }
        session.playback.lockExplicitCandidate = false;
        session.playback.requestedPosition = undefined;
        const terminalError = runtime.selectionError(session, session.playback.selectionError ?? 'NO_MATCH');
        if (token.prewarm) {
          session.playback.selectionError = terminalError;
          return;
        }
        session.playback.stage = 'unavailable';
        session.playback.error = terminalError;
        runtime.publish(session);
        return;
      }

      // Direct file click or single-site Category entry (before user clicks "加载更多"):
      if (session.playback.playIntent.mode === 'direct' || session.playback.playIntent.sourceFilter) {
        if (await tryCandidate(session, token, { refresh: session.playback.refreshResolution })) return;
        if (session.playback.playIntent.mode === 'direct' && session.playback.playIntent.candidateId) {
          const candidate = session.candidates.items.get(session.playback.playIntent.candidateId);
          const result = candidate && session.candidates.results.find(value => value.source.key === candidate.source.key &&
            value.source.detailId === candidate.detailId);
          if (candidate && result && runtime.currentSource(session, result.source)) {
            const detail = result.detail ?? await candidates.loadDetail(session, result, token, false, false);
            if (!detail || !runtime.isActive(session, 'playback', token)) return;
            const line = detail.lines.find(value => String(value.id) === String(candidate.lineId));
            requireValue(line, 'NOT_FOUND');
            if (!line.expanded) {
              const panSettings = await data.interceptionSettings();
              const shouldExpand = result.source.engine === 'pan'
                ? line.episodes.some(item => item.share)
                : line.episodes.some(item => item.share && parseShare(item.playId) !== null &&
                  panSettings.providers?.[item.share.provider] === true);
              if (shouldExpand) {
                const expanded = await data.expand(result.source, line, { canSchedule: () => runtime.isActive(session, 'playback', token), panSettings });
                replaceLine(result, detail, detail.lines.findIndex(value => value.id === line.id), expanded);
                await candidates.ensureRecognized(session, result, 'playback');
              }
            }
            const refreshed = [...session.candidates.items.values()].find(value => value.source.key === result.source.key &&
              value.detailId === result.source.detailId && String(value.lineId) === String(candidate.lineId) &&
              String(value.playId) === String(candidate.playId));
            if (refreshed) {
              session.playback.explicitCandidateId = refreshed.id;
              if (await tryCandidate(session, token, { refresh: session.playback.refreshResolution })) return;
            }
          }
          if (!runtime.isActive(session, 'playback', token)) return;
          const terminalError = runtime.selectionError(session, 'MEDIA_UNAVAILABLE');
          if (token.prewarm) {
            session.playback.selectionError = terminalError;
            return;
          }
          session.playback.stage = 'unavailable';
          session.playback.error = terminalError;
          runtime.publish(session);
          return;
        }
        const filter = session.playback.playIntent.sourceFilter;
        if (filter) {
          const result = session.candidates.results.find(r => r.source.key === filter.sourceKey && r.source.detailId === filter.detailId);
          if (result) {
            const detail = await candidates.loadDetail(session, result, token, false, false);
            if (detail && runtime.isActive(session, 'playback', token)) {
              // If episode wasn't chosen yet on a single-site category card, pick first episode/file now!
              if (session.identity.kind === 'tv' && session.playback.playIntent.episode === undefined && !session.playback.explicitCandidateId) {
                const cands = result.recognitionCache?.candidates ?? [];
                const firstPlayable = cands[0];
                if (firstPlayable) {
                  if (firstPlayable.episode > 0) {
                    session.playback.playIntent = { ...session.playback.playIntent, season: firstPlayable.season ?? 1, episode: firstPlayable.episode };
                  } else {
                    session.playback.explicitCandidateId = firstPlayable.id;
                  }
                }
              }
              if (await tryCandidate(session, token, { refresh: session.playback.refreshResolution })) return;
              if (await expandResultLines(session, result, detail, token, filter.lineId)) {
                return;
              }
              // After expanding share line on single-site card, pick first playable candidate if needed:
              if (session.identity.kind === 'tv' && session.playback.playIntent.episode === undefined && !session.playback.explicitCandidateId) {
                const cands = result.recognitionCache?.candidates ?? [];
                const firstPlayable = cands[0];
                if (firstPlayable) {
                  session.playback.explicitCandidateId = firstPlayable.id;
                  if (await tryCandidate(session, token, { refresh: session.playback.refreshResolution })) return;
                }
              }
            }
          }
        }
        if (!runtime.isActive(session, 'playback', token)) return;
        const terminalError = runtime.selectionError(session, 'MEDIA_UNAVAILABLE');
        if (token.prewarm) {
          session.playback.selectionError = terminalError;
          return;
        }
        session.playback.stage = 'unavailable';
        session.playback.error = terminalError;
        runtime.publish(session);
        return;
      }

      // Ensure TMDB season metadata is fresh when playing a TV episode with TMDB mounted
      const primaryMeta = metadata.playbackMetadataSource(session);
      if (session.identity.kind === 'tv' && primaryMeta?.provider === 'tmdb' && session.playback.playIntent.season !== undefined) {
        await metadata.ensureSeasonLoaded(session, primaryMeta, session.playback.playIntent.season, {
          canSchedule: () => runtime.isActive(session, 'playback', token),
        });
        if (!runtime.isActive(session, 'playback', token)) return;
      }

      // Stage 0: Context affinity and session candidates.
      setStage(session, token, 'cached');
      if (!runtime.isActive(session, 'playback', token)) return;
      if (session.playback.affinity && session.playback.constraint.action === 'default' &&
          await tryCandidate(session, token, { affinityOnly: true, refresh: session.playback.refreshResolution })) {
        return;
      }
      if (await tryCandidate(session, token, { refresh: session.playback.refreshResolution })) return;

      // If an affine source (e.g. raw split card's Site 2) hasn't loaded its detail yet, consume ONLY it first!
      const visited = new Set();
      if (session.playback.affinity && session.playback.constraint.action === 'default') {
        const affineResult = session.candidates.results.find(r =>
          r.source.key === session.playback.affinity.sourceKey && r.source.detailId === session.playback.affinity.detailId);
        if (affineResult && !affineResult.attachedDisplayOnly) {
          visited.add(affineResult.id);
          if (await consumeResult(session, affineResult, token, session.playback.affinity.lineId)) return;
        }
      }

      // =========================================================================
      // Stage 1: Playback History (`history_list` direct pan share -> `history_detail`)
      // =========================================================================
      const skipHistoryStage = Boolean(token.skipHistory || session.playback.constraint.action !== 'default');
      const savedHistory = skipHistoryStage ? null : await library.history(session.identity.targetId);
      if (!runtime.isActive(session, 'playback', token)) return;
      if (savedHistory) {
        if (historyHasSourceBinding(savedHistory, library.read().blocks)) {
          setStage(session, token, 'history');
          // 1a. history_list: direct pan share expansion without spider detail!
          if (await tryHistoryShareBootstrap(session, savedHistory, token)) return;
          if (!runtime.isActive(session, 'playback', token)) return;
          // 1b. history_detail: load historical site detail prioritizing historical lineId!
          const histSource = session.candidates.sources.find(s => s.key === savedHistory.sourceKey);
          if (histSource && isIdentifier(savedHistory.detailId) && runtime.smartSourceAllowed(session, histSource)) {
            await candidates.addResults(session, histSource, [{ id: savedHistory.detailId, title: savedHistory.title }], {
              kind: 'linked',
              admitted: () => runtime.isActive(session, 'playback', token),
            });
            const histResult = session.candidates.results.find(r => r.source.key === histSource.key && r.source.detailId === savedHistory.detailId);
            if (histResult && !visited.has(histResult.id)) {
              histResult.linkedHistory = true;
              visited.add(histResult.id);
              if (await consumeResult(session, histResult, token, savedHistory.lineId)) return;
            }
          }
        } else {
          session.playback.resumeCandidateId = null;
        }
      }

      // =========================================================================
      // Stage 2: Manual Matches (`manual_list` pan share & `manual_detail` site)
      // =========================================================================
      let firstManualError = null;
      const manualRows = library.read().manual.filter(row => row?.targetId === session.identity.targetId && row.enabled !== false);
      if (manualRows.length) {
        setStage(session, token, 'manual');
        let manualDone = false;
        const manualAdmitted = () => !manualDone && runtime.isActive(session, 'playback', token);
        const preparedSlots = manualRows.map(() => {
          let resolveSlot;
          const promise = new Promise(resolve => { resolveSlot = resolve; });
          return { promise, resolveSlot };
        });
        let nextPreloadIndex = 0;
        const preloadManualRow = async row => {
          if (!manualAdmitted()) return { kind: 'cancelled', row };
          if (row.errorCode) return { kind: 'errorCode', row, errorCode: row.errorCode };
          if (row.share) {
            const source = {
              key: `manual:${row.id}`,
              engine: 'pan',
              name: row.name || '人工匹配',
              detailId: row.id,
              ...(row.seasonHint !== undefined ? { manualSeasonHint: row.seasonHint } : {}),
            };
            try {
              const line = await runtime.runIO(session, token, source, { provider: row.provider }, () =>
                data.expand(source, {
                  id: row.id,
                  label: row.name || row.provider,
                  provider: row.provider,
                  episodes: [{ id: row.id, name: row.name || session.identity.fallbackTitle, share: { ...row.share, provider: row.provider } }],
                }, { canSchedule: manualAdmitted }));
              return { kind: 'pan', row, source, line };
            } catch (error) {
              return { kind: 'pan', row, source, error };
            }
          }
          const source = session.candidates.sources.find(s => s.key === row.sourceKey);
          if (!source || !isIdentifier(row.detailId) || source.enabled === false) {
            return { kind: 'skip', row };
          }
          await candidates.addResults(session, source, [{ id: row.detailId, title: row.title || session.identity.fallbackTitle }], {
            kind: 'linked',
            admitted: manualAdmitted,
          });
          if (!manualAdmitted()) return { kind: 'cancelled', row };
          const result = session.candidates.results.find(r => r.source.key === source.key && r.source.detailId === row.detailId);
          if (!result) return { kind: 'skip', row };
          result.manualId = row.id;
          result.manualIdentity = manualIdentity(row);
          if (row.seasonHint !== undefined) result.source.manualSeasonHint = row.seasonHint;
          const detail = await candidates.loadDetail(session, result, token, false, false, { canSchedule: manualAdmitted });
          return { kind: 'site', row, source, result, detail };
        };
        const preloadWorkers = Promise.all(Array.from({ length: Math.min(4, manualRows.length) }, async () => {
          for (;;) {
            const index = nextPreloadIndex;
            if (index >= manualRows.length) return;
            nextPreloadIndex += 1;
            const outcome = manualAdmitted()
              ? await preloadManualRow(manualRows[index]).catch(error => ({ kind: 'error', row: manualRows[index], error }))
              : { kind: 'cancelled', row: manualRows[index] };
            preparedSlots[index].resolveSlot(outcome);
          }
        }));
        runtime.tracked(preloadWorkers).catch(() => {});
        try {
          for (let index = 0; index < manualRows.length; index += 1) {
            if (!runtime.isActive(session, 'playback', token)) return;
            const outcome = await preparedSlots[index].promise;
            if (!runtime.isActive(session, 'playback', token)) return;
            const { row } = outcome;
            if (outcome.kind === 'errorCode') {
              firstManualError ??= outcome.errorCode;
              continue;
            }
            if (outcome.kind === 'pan') {
              if (outcome.error) {
                await runtime.tracked(manualOutcome(row, outcome.error));
                firstManualError ??= codeOf(outcome.error);
                runtime.publish(session);
                continue;
              }
              const { source, line } = outcome;
              await candidates.addResults(session, source, [{ id: row.id, title: row.title || session.identity.fallbackTitle }], {
                kind: 'linked',
                admitted: () => runtime.isActive(session, 'playback', token),
              });
              const result = session.candidates.results.find(v => v.id === identity(source.key, row.id));
              if (!result) continue;
              const detail = { lines: [line], detailId: row.id };
              Object.assign(result, {
                manualId: row.id,
                manualIdentity: manualIdentity(row),
                state: 'ready',
                error: null,
                baseDetail: detail,
                detail: isDeepStrictEqual(result.detail, detail) ? result.detail : detail,
              });
              await candidates.ensureRecognized(session, result, 'playback');
              await runtime.tracked(manualOutcome(row, null));
              if (!runtime.isActive(session, 'playback', token)) return;
              if (await tryCandidate(session, token, { refresh: session.playback.refreshResolution })) return;
              continue;
            }
            if (outcome.kind === 'site') {
              const { result, detail } = outcome;
              if (visited.has(result.id)) continue;
              visited.add(result.id);
              let found = false;
              if (detail && runtime.isActive(session, 'playback', token)) {
                const skipCandidateIds = (result.recognitionCache?.candidates ?? [])
                  .filter(isUnexpandedHostedShare).map(candidate => candidate.id);
                found = await tryCandidate(session, token, { refresh: session.playback.refreshResolution, skipCandidateIds }) ||
                  await expandResultLines(session, result, detail, token);
              }
              if (runtime.isActive(session, 'playback', token)) {
                if (result.error) firstManualError ??= result.error;
                await runtime.tracked(manualOutcome(row, result.error ? fail(result.error) : null));
              }
              if (found) return;
            }
          }
        } finally {
          manualDone = true;
        }
      }

      // =========================================================================
      // Stage 3: Smart Search (Lightweight Pre-Sorted Results -> Progressive Site Search)
      // =========================================================================
      setStage(session, token, 'searching');
      let targetSeason = session.playback.playIntent.season ?? 0;
      let targetEpisode = session.playback.playIntent.episode ?? 0;

      let resolved = false;
      let resolveHit;
      const hitDeferred = new Promise(resolve => { resolveHit = resolve; });
      const siteAdmitted = () => runtime.isActive(session, 'playback', token) && !resolved;
      let consumerWork = Promise.resolve();
      let consumerQueued = false;
      let consumerRequested = false;
      const scheduleTryCandidate = () => {
        if (!siteAdmitted()) return consumerWork;
        consumerRequested = true;
        if (consumerQueued) return consumerWork;
        consumerQueued = true;
        consumerWork = consumerWork.then(async () => {
          try {
            let found = false;
            while (consumerRequested && siteAdmitted()) {
              consumerRequested = false;
              found = await tryCandidate(session, token, { refresh: session.playback.refreshResolution });
              if (found && siteAdmitted()) {
                resolved = true;
                resolveHit(true);
                break;
              }
            }
            return found;
          } finally {
            consumerQueued = false;
          }
        });
        runtime.tracked(consumerWork).catch(() => {});
        return consumerWork;
      };

      const trySortedResults = async candidatesList => {
        const sorted = candidates.sortResultsForSmartSearch(session, candidatesList, targetSeason, targetEpisode);
        const eligible = [];
        for (const result of await candidates.smartResults(session, sorted, targetSeason)) {
          if (!siteAdmitted()) return false;
          if (visited.has(result.id)) continue;
          if (!runtime.smartSourceAllowed(session, result.source)) continue;
          visited.add(result.id);
          eligible.push(result);
        }
        if (!eligible.length) return false;
        const bySite = new Map();
        for (const result of eligible) {
          const key = result.source.key;
          if (!bySite.has(key)) bySite.set(key, []);
          bySite.get(key).push(result);
        }
        const siteJobs = [...bySite.values()].map(siteResults => {
          const work = (async () => {
            for (const result of siteResults) {
              if (!siteAdmitted()) return;
              if (result.source.engine === 'pan') continue;
              const detail = await candidates.loadDetail(session, result, token, false, false, { canSchedule: siteAdmitted });
              if (!detail || !siteAdmitted()) continue;
              scheduleTryCandidate();
              await expandResultLines(session, result, detail, token, null, {
                canSchedule: siteAdmitted, onExpanded: scheduleTryCandidate,
              });
              if (!siteAdmitted()) return;
            }
          })();
          runtime.tracked(work).catch(() => {});
          return work.catch(() => {});
        });
        const firstHit = await Promise.race([hitDeferred, Promise.all(siteJobs).then(() => false)]);
        if (firstHit || resolved) return true;
        await consumerWork;
        return resolved;
      };

      if (await trySortedResults(session.candidates.results)) return;

      if (session.identity.kind === 'tv' && !metadata.playbackMetadata(session) && browsing.hasSmartList(session)) {
        const { orderedSeasons, seasonEpisodes } = browsing.smartListSeasons(session);
        if (orderedSeasons.length > 0 && !orderedSeasons.includes(targetSeason)) {
          const nextSeason = orderedSeasons[0];
          const eps = [...(seasonEpisodes.get(nextSeason)?.keys() ?? [])].sort((a, b) => a - b);
          const nextEpisode = eps.length && !eps.includes(targetEpisode) ? eps[0] : (targetEpisode || 1);
          session.playback.playIntent = { ...session.playback.playIntent, season: nextSeason, episode: nextEpisode };
          targetSeason = nextSeason;
          targetEpisode = nextEpisode;
          runtime.publish(session);
          if (await tryCandidate(session, token, { refresh: session.playback.refreshResolution })) return;
          if (await trySortedResults(session.candidates.results)) return;
        }
      }

      const searchSources = session.candidates.sources.filter(source =>
        (!session.playback.playIntent.sourceFilter || source.key === session.playback.playIntent.sourceFilter.sourceKey) &&
        runtime.smartSourceAllowed(session, source));
      const timedOutSiteKeys = new Set();
      const producerSiteErrors = new Map();
      const runSiteProducer = async source => {
        const state = session.candidates.search.get(source.key);
        const deadline = Date.now() + PLAYBACK_SEARCH_TIMEOUT_MS;
        while (siteAdmitted() && state && !state.completed && !state.error &&
            state.page < 3 && Date.now() < deadline) {
          const remainingMs = deadline - Date.now();
          const pageWork = runtime.runIO(session, token, source, null, () => candidates.searchPage(
            session, source, { canSchedule: siteAdmitted, maxPages: 3 }));
          const pageResult = await raceBudget(pageWork, remainingMs, runtime.closeSignal);
          if (pageResult.timedOut) {
            if (state.page === 0) timedOutSiteKeys.add(source.key);
            return;
          }
          if (!pageResult.value || !siteAdmitted()) return;
          const siteResults = candidates.sortResultsForSmartSearch(session,
            session.candidates.results.filter(r => r.source.key === source.key), targetSeason, targetEpisode);
          for (const result of await candidates.smartResults(session, siteResults, targetSeason)) {
            if (!siteAdmitted() || Date.now() >= deadline) return;
            if (visited.has(result.id)) continue;
            if (!runtime.smartSourceAllowed(session, result.source)) continue;
            visited.add(result.id);
            const detailRemaining = deadline - Date.now();
            if (detailRemaining <= 0) return;
            const detailWork = candidates.loadDetail(session, result, token, false, false, { canSchedule: siteAdmitted });
            const detailResult = await raceBudget(detailWork, detailRemaining, runtime.closeSignal);
            if (detailResult.timedOut || !siteAdmitted()) return;
            if (!detailResult.value) continue;
            scheduleTryCandidate();
            await expandResultLines(session, result, detailResult.value, token, null, {
              canSchedule: siteAdmitted, deadline, onExpanded: scheduleTryCandidate,
            });
            if (!siteAdmitted()) return;
          }
        }
      };
      const producerJobs = searchSources.map(source => {
        const work = Promise.resolve().then(() => runSiteProducer(source));
        runtime.tracked(work).catch(error => {
          if (siteAdmitted()) producerSiteErrors.set(source.key, codeOf(error));
        });
        return work.catch(() => {});
      });
      const allProducersSettled = Promise.all(producerJobs);
      const first = await Promise.race([hitDeferred, allProducersSettled.then(() => false)]);
      if (first || resolved) return;
      await consumerWork;
      if (resolved) return;
      if (!runtime.isActive(session, 'playback', token)) return;
      session.candidates.discoveryComplete = true;
      // Relax early-stop quality/pan gate once all sources have been searched & inspected.
      if (await tryCandidate(session, token, { refresh: session.playback.refreshResolution })) return;

      const isManualSwitch = Boolean(token.manualSwitch || ['pan', 'quality', 'switch'].includes(session.playback.constraint.action));
      let succeededSiteCount = 0;
      let failedSiteCount = 0;
      let firstSiteError = null;
      for (const source of searchSources) {
        const state = session.candidates.search.get(source.key);
        const siteError = state?.error ?? producerSiteErrors.get(source.key) ?? (timedOutSiteKeys.has(source.key) ? 'TIMEOUT' : null);
        if (state && (state.page > 0 || (state.completed && !siteError))) {
          succeededSiteCount += 1;
        } else if (siteError) {
          failedSiteCount += 1;
          firstSiteError ??= siteError;
        }
      }
      const hasAnySiteResults = session.candidates.results.some(r => !r.attachedDisplayOnly && r.source.engine !== 'pan');
      const allSitesFailed = searchSources.length > 0 && succeededSiteCount === 0 && !hasAnySiteResults && failedSiteCount === searchSources.length;

      let terminalError;
      if (session.playback.constraint.action === 'quality_locked') {
        terminalError = 'MEDIA_URL_EXPIRED';
      } else if (session.playback.feedbackFailure?.code) {
        terminalError = session.playback.feedbackFailure.code;
      } else if (allSitesFailed) {
        terminalError = firstSiteError ?? 'NO_MATCH';
      } else if (!isManualSwitch && searchSources.length === 0 && firstManualError) {
        terminalError = firstManualError;
      } else {
        terminalError = 'NO_MATCH';
      }

      if (token.prewarm) {
        session.playback.selectionError = terminalError;
        session.playback.lockExplicitCandidate = false;
        session.playback.requestedPosition = undefined;
        if (session.playback.current && !samePlayIntent(session.playback.current.intent, session.playback.playIntent)) {
          await session.playback.current.release?.();
          session.playback.current = null;
        }
        return;
      }

      session.playback.stage = 'unavailable';
      session.playback.error = terminalError;
      session.playback.selectionError = terminalError;
      if (session.playback.preserveCurrentOnFailure && session.playback.current) {
        session.playback.selectionError = session.playback.error;
        if (!rollbackPendingSwitch(session, token, { restoreActiveResolution: false })) {
          session.playback.playIntent = clone(session.playback.current.intent);
          session.playback.stage = 'playing';
          session.playback.error = null;
          session.playback.constraint = { action: 'default' };
          session.playback.resolvingCandidate = null;
          session.playback.preserveCurrentOnFailure = false;
        }
        session.playback.lockExplicitCandidate = false;
        session.playback.requestedPosition = undefined;
      }
      if (session.playback.current && !samePlayIntent(session.playback.current.intent, session.playback.playIntent)) {
        await session.playback.current.release?.();
        session.playback.current = null;
      }
      runtime.publish(session);
    } catch (error) {
      if (runtime.isActive(session, 'playback', token)) {
        if (token.prewarm) {
          session.playback.lockExplicitCandidate = false;
          session.playback.requestedPosition = undefined;
          session.playback.selectionError = runtime.selectionError(session, codeOf(error));
          if (session.playback.current && !samePlayIntent(session.playback.current.intent, session.playback.playIntent)) {
            await session.playback.current.release?.();
            session.playback.current = null;
          }
          return;
        }
        if (session.playback.preserveCurrentOnFailure && session.playback.current) {
          session.playback.selectionError = runtime.selectionError(session, codeOf(error));
          session.playback.playIntent = clone(session.playback.current.intent);
          session.playback.stage = 'playing'; session.playback.error = null;
          if (!rollbackPendingSwitch(session, token, { restoreActiveResolution: false })) {
            session.playback.playIntent = clone(session.playback.current.intent);
            session.playback.stage = 'playing';
            session.playback.error = null;
            session.playback.constraint = { action: 'default' };
            session.playback.resolvingCandidate = null;
            session.playback.preserveCurrentOnFailure = false;
          }
          session.playback.lockExplicitCandidate = false;
          session.playback.requestedPosition = undefined;
          runtime.publish(session);
          return;
        }
        session.playback.lockExplicitCandidate = false;
        session.playback.requestedPosition = undefined;
        session.playback.stage = 'error';
        session.playback.error = runtime.selectionError(session, codeOf(error));
        if (session.playback.current && !samePlayIntent(session.playback.current.intent, session.playback.playIntent)) {
          await session.playback.current.release?.();
          session.playback.current = null;
        }
        runtime.publish(session);
      }
    } finally {
      workRecord.settled = true;
    }
  }

  function rollbackPendingSwitch(session, token, { restoreActiveResolution }) {
    const pending = session.playback.pendingSwitchRollback;
    if (pending?.token !== token) return false;
    for (const key of pending.addedExcludedKeys) session.candidates.excluded.delete(key);
    session.playback.affinity = pending.previousAffinity;
    session.playback.currentSource = pending.previousCurrentSource;
    session.playback.playIntent = pending.previousPlayIntent;
    session.playback.lastFailed = pending.previousLastFailed;
    session.playback.constraint = pending.previousConstraint;
    session.playback.pendingSwitchRollback = null;
    session.playback.lockExplicitCandidate = false;
    session.playback.requestedPosition = undefined;
    session.playback.fastStartCache = null;
    if (session.playback.current) {
      session.playback.stage = 'playing';
      session.playback.error = null;
      session.playback.resolvingCandidate = null;
      session.playback.preserveCurrentOnFailure = false;
    }
    if (restoreActiveResolution === true) session.playback.activeResolution = session.playback.current?.token ?? null;
    return true;
  }

  async function start(session, {
    constraint = { action: 'default' },
    explicitCandidateId = null,
    lockExplicitCandidate = false,
    nextPlayIntent = null,
    manualSwitch = false,
    rollbackLastFailed,
    position,
    feedbackFailure = null,
    paused,
    prewarm = false,
    refresh = false,
    preserveCurrentOnFailure = false,
    promoteEntry = null,
    fastStartCache = null,
    skipMediaResolve = false,
    skipHistory = false,
  } = {}) {
    const active = session.playback.current;
    if (position === undefined && paused === false && session.playback.paused === true && active &&
        (explicitCandidateId === null || explicitCandidateId === active.candidate.id) &&
        samePlayIntent(session.playback.activePlayIntent, session.playback.playIntent) &&
        active.mediaResolved !== false && Boolean(active.play) && !refresh && constraint.action === 'default') {
      session.playback.requestedPosition = undefined;
      session.playback.activeResolution = active.token;
      active.prewarm = false;
      active.paused = false;
      session.playback.paused = false;
      active.position = session.playback.position;
      session.playback.lastFailed = null;
      session.playback.stage = 'playing';
      session.playback.error = null;
      runtime.publish(session);
      return Promise.resolve();
    }
    const requestKey = identity(nextPlayIntent ?? session.playback.playIntent, constraint, explicitCandidateId, lockExplicitCandidate, position, paused, prewarm, refresh, skipMediaResolve, Boolean(skipHistory || manualSwitch || constraint.action !== 'default'));
    const existingWork = session.playback.resolutionWork;
    if (existingWork?.key === requestKey && existingWork.token === session.playback.activeResolution &&
        runtime.isActive(session, 'playback', existingWork.token)) return existingWork.promise;
    if (session.playback.pendingSwitchRollback?.token === session.playback.activeResolution) {
      rollbackPendingSwitch(session, session.playback.activeResolution, { restoreActiveResolution: false });
    }
    const token = Object.freeze({
      prewarm: Boolean(prewarm),
      skipMediaResolve,
      manualSwitch: Boolean(manualSwitch),
      skipHistory: Boolean(skipHistory || manualSwitch || constraint.action !== 'default'),
    });
    session.playback.requestedPosition = position;
    session.playback.fastStartCache = fastStartCache;
    if (manualSwitch && session.playback.current) {
      const currentCandidate = session.playback.current.candidate;
      const sameFilter = constraint.action === 'pan' && providerFamily(constraint.provider) === providerFamily(currentCandidate?.panProvider) ||
        constraint.action === 'quality' && qualityKey(constraint.quality) === qualityKey(currentCandidate?.quality);
      const addedExcludedKeys = [];
      if (constraint.action === 'default' || sameFilter) {
        const before = new Set(session.candidates.excluded);
        runtime.excluded(session, currentCandidate);
        for (const key of session.candidates.excluded) if (!before.has(key)) addedExcludedKeys.push(key);
      }
      session.playback.pendingSwitchRollback = {
        token, addedExcludedKeys,
        previousAffinity: session.playback.affinity,
        previousCurrentSource: session.playback.currentSource,
        previousPlayIntent: clone(session.playback.playIntent),
        previousLastFailed: rollbackLastFailed !== undefined ? rollbackLastFailed : session.playback.lastFailed,
        previousConstraint: clone(session.playback.constraint),
      };
      session.playback.affinity = null;
      session.playback.currentSource = null;
    }
    if (nextPlayIntent) session.playback.playIntent = clone(nextPlayIntent);
    if (manualSwitch) delete session.playback.playIntent.sourceFilter;
    session.playback.activeResolution = token;
    session.playback.explicitCandidateId = explicitCandidateId;
    session.playback.lockExplicitCandidate = lockExplicitCandidate;
    session.playback.requestedPaused = paused;
    if (position !== undefined) session.playback.resumePosition = position;
    session.playback.refreshResolution = refresh;
    session.playback.feedbackFailure = feedbackFailure;
    session.playback.resolvingCandidate = null;
    session.playback.preserveCurrentOnFailure = Boolean(preserveCurrentOnFailure);
    session.playback.stopped = false;
    session.playback.selectionError = null;
    session.playback.constraint = clone(constraint);
    if (session.playback.current) session.playback.actionCurrent = session.playback.current.candidate;
    if (token.prewarm) {
      if (session.candidates.noSources) {
        session.playback.selectionError = 'NO_VIDEO_SOURCES';
        return Promise.resolve();
      }
    } else {
      session.playback.error = null;
      session.playback.stage = session.candidates.noSources ? 'unavailable' : 'cached';
      if (session.candidates.noSources) session.playback.error = 'NO_VIDEO_SOURCES';
    }
    if (promoteEntry) {
      if (!skipMediaResolve && (promoteEntry.mediaResolved === false || !promoteEntry.play)) throw fail('MEDIA_UNAVAILABLE');
      const resolvedPosition = position !== undefined
        ? position
        : Number.isFinite(promoteEntry.position) && promoteEntry.position > 0
          ? promoteEntry.position
          : Number.isFinite(session.playback.resumePosition) && session.playback.resumePosition > 0
            ? session.playback.resumePosition : 0;
      const promoted = { ...promoteEntry, hasProgress: false, endedRecorded: false, token, intent: clone(session.playback.playIntent), position: resolvedPosition, paused: Boolean(paused) };
      session.playback.current = promoted;
      session.playback.activePlayIntent = clone(session.playback.playIntent);
      session.playback.lastFailed = null;
      session.playback.requestedPosition = undefined;
      session.playback.position = resolvedPosition;
      session.playback.paused = Boolean(paused);
      session.playback.stage = 'playing';
      session.playback.resolvingCandidate = null;
      session.playback.preserveCurrentOnFailure = false;
      session.playback.error = null;
      await pruneShortVideoNeighbors(session);
      runtime.publish(session);
      return Promise.resolve();
    }
    if (!token.prewarm) runtime.publish(session);
    if (session.candidates.noSources) return Promise.resolve();

    const workRecord = { key: requestKey, token, promise: null, waiters: new Set(), settled: false };
    const work = runtime.tracked(run(session, token, workRecord));
    workRecord.promise = work;
    session.playback.resolutionWork = workRecord;
    void work.finally(() => { if (session.playback.resolutionWork?.promise === work) session.playback.resolutionWork = null; }).catch(error => {
      debug?.emit({ level: 'error', cat: 'film-playback', sub: 'film.playback', event: 'playback.resolution-failed', data: { error: codeOf(error) } });
    });
    return work;
  }

  function adjacent(session, direction) {
    if (session.identity.kind === 'movie') return null;
    const primaryMeta = metadata.playbackMetadata(session);
    if (primaryMeta) {
      const visible = metadata.episodeProjection(session, primaryMeta).visible;
      const idx = visible.findIndex(v =>
        (v.globalEpisode !== undefined && v.globalEpisode === session.playback.playIntent.globalEpisode) ||
        (v.season === session.playback.playIntent.season && v.episode === session.playback.playIntent.episode));
      const next = idx >= 0 ? visible[idx + direction] : null;
      if (!next) return null;
      return {
        intent: {
          mode: 'smart',
          kind: 'tv',
          season: next.season,
          episode: next.episode,
          ...(next.globalEpisode !== undefined ? { globalEpisode: next.globalEpisode } : {}),
        },
      };
    }

    if (browsing.hasSmartList(session)) {
      const { orderedSeasons, seasonEpisodes } = browsing.smartListSeasons(session);
      const flat = [];
      for (const s of orderedSeasons) {
        const eps = [...(seasonEpisodes.get(s)?.keys() ?? [])].sort((a, b) => a - b);
        for (const ep of eps) flat.push({ season: s, episode: ep });
      }
      const idx = flat.findIndex(v => v.season === session.playback.playIntent.season && v.episode === session.playback.playIntent.episode);
      const next = idx >= 0 ? flat[idx + direction] : null;
      if (!next) return null;
      return { intent: { mode: 'smart', kind: 'tv', season: next.season, episode: next.episode } };
    }

    const activeCand = session.playback.current?.candidate ?? session.playback.lastFailed?.candidate ?? session.playback.actionCurrent;
    if (!activeCand) return null;
    const result = session.candidates.results.find(r => r.source.key === activeCand.source.key && r.source.detailId === activeCand.detailId);
    const line = result?.detail?.lines.find(l => l.id === activeCand.lineId);
    const episodes = line?.episodes ?? [];
    const idx = episodes.findIndex(ep => ep.id === activeCand.episodeId);
    const nextEp = idx >= 0 ? episodes[idx + direction] : null;
    if (!nextEp) return null;
    const nextCand = (result?.recognitionCache?.candidates ?? []).find(c =>
      c.lineId === line.id && c.episodeId === nextEp.id);
    if (!nextCand) return null;
    return {
      intent: {
        mode: 'direct',
        kind: session.identity.kind,
        candidateId: nextCand.id,
        ...(nextCand.season ? { season: nextCand.season } : {}),
        ...(nextCand.episode ? { episode: nextCand.episode } : {}),
        ...(nextCand.globalEpisode ? { globalEpisode: nextCand.globalEpisode } : {}),
        ...(nextCand.fileName ? { fileName: nextCand.fileName } : {}),
      },
      candidateId: nextCand.id,
    };
  }


  function neighborCandidate(session, direction) {
    const next = adjacent(session, direction);
    if (!next) return null;
    if (next.candidateId) {
      const candidate = session.candidates.items.get(next.candidateId) ?? null;
      return candidate && !isUnexpandedHostedShare(candidate) && runtime.currentSource(session, candidate.source) ? { candidate, intent: next.intent } : null;
    }
    if (next.intent?.mode !== 'smart') return null;
    const filtered = [...session.candidates.items.values()].filter(value =>
      !isUnexpandedHostedShare(value) && runtime.currentSource(session, value.source) &&
      !(value.fileIdentity && session.candidates.excluded.has(value.fileIdentity)) &&
      candidates.candidateAllowed(session, value, { intent: next.intent }));
    filtered.sort((left, right) => {
      const sameLine = value => session.playback.affinity && value.source.key === session.playback.affinity.sourceKey &&
        (value.detailId ?? value.source.detailId) === session.playback.affinity.detailId &&
        (session.playback.affinity.lineId === undefined || value.lineId === session.playback.affinity.lineId);
      return Number(sameLine(right)) - Number(sameLine(left)) || compareCandidates(left, right, {
        preferences: runtime.preferences(), constraint: session.playback.constraint,
        current: session.playback.current?.candidate ?? session.playback.actionCurrent,
        multiSeason: browsing.isMultiSeasonSession(session), preferSeason: next.intent.season ?? 0,
      });
    });
    return filtered[0] ? { candidate: filtered[0], intent: next.intent } : null;
  }

  function isNeighborCandidateValid(session, entry) {
    const candidate = entry?.candidate;
    if (!entry || !candidate || entry.mediaResolved === false || !entry.play || entry.cleanerLastError?.() || !runtime.currentSource(session, candidate.source)) return false;
    const detailId = candidate.detailId ?? candidate.source.detailId;
    const blocks = library.read().blocks;
    if (isItemBlocked(blocks, session.identity.targetId, candidate.source.key, detailId) ||
        isLineBlocked(blocks, session.identity.targetId, candidate.source.key, detailId, candidate.lineId)) return false;
    return !session.candidates.excluded.has(candidate.id) &&
      !(candidate.fileIdentity && session.candidates.excluded.has(candidate.fileIdentity));
  }

  async function pruneShortVideoNeighbors(session) {
    const neighbors = session.playback.shortVideoNeighbors;
    if (!neighbors) return;
    const targets = [-1, 1].map(direction => adjacent(session, direction)?.intent).filter(Boolean);
    for (const [key, entry] of [...neighbors]) {
      if (entry.occurrenceId === session.playback.current?.occurrenceId) {
        neighbors.delete(key);
        continue;
      }
      if (targets.some(intent => samePlayIntent(entry.intent, intent) ||
          entry.intent?.season === intent?.season && entry.intent?.episode === intent?.episode)) continue;
      neighbors.delete(key);
      await entry.release?.();
    }
  }

  async function neighborEntryForIntent(session, intent) {
    for (const entry of session.playback.shortVideoNeighbors?.values() ?? []) {
      if (samePlayIntent(entry.intent, intent) ||
          entry.intent?.season === intent?.season && entry.intent?.episode === intent?.episode &&
          entry.candidate?.id === intent?.candidateId) {
        if (isNeighborCandidateValid(session, entry)) return entry;
        session.playback.shortVideoNeighbors.delete(entry.neighborKey);
        await entry.release?.();
        return null;
      }
    }
    return null;
  }

  function neighborKeyFor(entry) {
    return `${entry.intent?.season ?? entry.candidate?.season ?? 0}:${entry.intent?.episode ?? entry.candidate?.episode ?? 0}:${entry.candidate.id}`;
  }

  async function retainCurrentNeighbor(session, previous) {
    if (!previous || previous.mediaResolved === false || !previous.play) return;
    const retainedPosition = previous.endedRecorded === true ? 0
      : Number.isFinite(session.playback.position) && session.playback.position >= 0 ? session.playback.position
        : Number.isFinite(previous.position) && previous.position >= 0 ? previous.position : 0;
    previous.position = retainedPosition;
    const neighbors = session.playback.shortVideoNeighbors ??= new Map();
    const key = previous.neighborKey ?? neighborKeyFor(previous);
    previous.neighborKey = key;
    const old = neighbors.get(key);
    if (old && old !== previous) await old.release?.();
    neighbors.set(key, previous);
  }

  function buildPrefetchReceipt(session, sessionId, direction, entry) {
    const { candidate, intent } = entry;
    const play = playReceipt(entry.play);
    return {
      sessionId, direction, available: true, occurrenceId: entry.occurrenceId,
      ...(entry.routeKey ? { routeKey: entry.routeKey } : {}),
      ...(entry.probeMeta ? { probeMeta: entry.probeMeta } : {}),
      ...(entry.entityId ? { entityId: entry.entityId } : {}),
      candidateId: candidate.id, mode: intent?.mode ?? 'smart',
      ...(intent ? { intent: fields(intent, ['mode', 'kind', 'season', 'episode', 'globalEpisode', 'candidateId', 'itemId']) } : {}),
      play,
      sourceInfo: {
        sourceKey: candidate.source.key, detailId: candidate.detailId ?? candidate.source.detailId,
        ...(candidate.lineId !== undefined ? { lineId: candidate.lineId } : {}),
        sourceLabel: sourceLabel(candidate), episodeLabel: formatEpisodeLabel(intent, { hasTmdb: Boolean(session.metadata.tmdbSlot || session.metadata.sources.some(row => row.provider === 'tmdb')), directTarget: intent?.mode === 'direct' ? candidate : null }),
        title: metadata.buildWorkInfo(session).title, ...(candidate.quality ? { quality: candidate.quality } : {}),
        ...(candidate.panProvider ? { pan: candidate.panProvider } : {}),
      },
      resumePosition: Number.isFinite(entry.position) && entry.position > 0 ? entry.position : 0,
    };
  }

  async function prefetchPlay(input, { signal } = {}) {
    requireValue(object(input) && text(input.sessionId), 'INVALID_REQUEST');
    const direction = input.direction === undefined ? 1 : input.direction;
    requireValue(direction === 1 || direction === -1, 'INVALID_REQUEST');
    const session = runtime.get(input.sessionId);
    const unavailable = { sessionId: input.sessionId, direction, available: false };
    if (!session.playback.shortVideo) return unavailable;
    const target = neighborCandidate(session, direction);
    if (!target) return unavailable;
    const { candidate, intent } = target;
    const neighborKey = neighborKeyFor({ intent, candidate });
    const existing = session.playback.shortVideoNeighbors?.get(neighborKey) ?? await neighborEntryForIntent(session, intent);
    if (existing && isNeighborCandidateValid(session, existing)) {
      return buildPrefetchReceipt(session, input.sessionId, direction, existing);
    }
    if (existing) {
      session.playback.shortVideoNeighbors?.delete(existing.neighborKey);
      await existing.release?.();
    }
    const inflight = session.playback.shortVideoPrefetchInFlight ??= new Map();
    let shared = inflight.get(neighborKey);
    if (!shared) {
      shared = (async () => {
        const descriptor = await data.resolve(candidate, {
          canSchedule: () => !runtime.isClosed() && !session.playback.released && session.playback.shortVideo,
        });
        const cleaned = descriptor.routeCacheHit && !descriptor.needsCleaner ? { play: { url: descriptor.url, headers: descriptor.headers, format: descriptor.format }, ownerId: null, format: descriptor.format, probeMeta: descriptor.probeMeta, entityId: descriptor.entityId, lastError: () => null, release() {} }
          : await streamCleaner.cleanPlayPayload(descriptor, { scope: descriptor.scope });
        await data.savePlayRoute(candidate, descriptor, cleaned);
        if (runtime.isClosed() || session.playback.released || !session.playback.shortVideo ||
            samePlayIntent(intent, session.playback.playIntent) ||
            !isNeighborCandidateValid(session, { candidate, play: cleaned.play, mediaResolved: true, cleanerLastError: cleaned.lastError })) {
          await cleaned.release?.();
          return null;
        }
        const neighbors = session.playback.shortVideoNeighbors ??= new Map();
        const already = neighbors.get(neighborKey);
        if (already && !already.cleanerLastError?.()) {
          await cleaned.release?.();
          return already;
        }
        if (already) await already.release?.();
        const occurrenceId = randomUUID();
        const entry = {
          id: occurrenceId, occurrenceId, direction, intent: clone(intent), candidate, descriptor,
          routeKey: descriptor.routeKey, probeMeta: cleaned.probeMeta ?? descriptor.probeMeta,
          entityId: cleaned.entityId ?? descriptor.entityId,
          mediaResolved: true, play: { ...cleaned.play, danmaku: descriptor.danmaku }, cleanerLastError: cleaned.lastError, release: cleaned.release, neighborKey,
        };
        neighbors.set(neighborKey, entry);
        while (neighbors.size > 2) {
          const removable = [...neighbors.entries()].find(([, value]) =>
            value.occurrenceId !== session.playback.current?.occurrenceId);
          if (!removable) break;
          const [key, oldest] = removable;
          neighbors.delete(key);
          await oldest.release?.();
        }
        return entry;
      })();
      inflight.set(neighborKey, shared);
      shared.finally(() => {
        if (inflight.get(neighborKey) === shared) inflight.delete(neighborKey);
      }).catch(() => {});
    }
    let entry;
    if (signal) {
      if (signal.aborted) throw signal.reason ?? new Error('CANCELLED');
      entry = await new Promise((resolve, reject) => {
        const onAbort = () => reject(signal.reason ?? new Error('CANCELLED'));
        signal.addEventListener('abort', onAbort, { once: true });
        shared.then(
          value => { signal.removeEventListener('abort', onAbort); resolve(value); },
          error => { signal.removeEventListener('abort', onAbort); reject(error); },
        );
      });
    } else {
      entry = await shared;
    }
    if (!entry || session.playback.released || !session.playback.shortVideo) return unavailable;
    return buildPrefetchReceipt(session, input.sessionId, direction, entry);
  }


  function matchesHistory(history, intent, row, globalEpisode) {
    if (!history) return false;
    const rowCandidateId = intent.candidateId ?? row.candidateId ?? null;
    const histCandidateId = text(history.candidateId);
    const saved = history.episode;
    const hasGlobal = globalEpisode > 0 && saved?.globalEpisode > 0;
    const hasEpisode = row.season != null && row.episode > 0 && saved?.season != null && saved.episode > 0;
    if (hasGlobal && globalEpisode !== saved.globalEpisode) return false;
    if (hasEpisode && (row.season !== saved.season || row.episode !== saved.episode)) return false;
    return Boolean((rowCandidateId && histCandidateId && rowCandidateId === histCandidateId) || hasGlobal || hasEpisode);
  }

  function selectItem(session, itemId) {
    requireValue(text(itemId));
    const directory = browsing.buildDirectorySnapshot(session);
    const row = directory.items.find(item => item.id === itemId) ?? directory.rawItems.find(item => item.id === itemId);
    requireValue(row, 'NOT_FOUND');
    const { playback } = session;
    const history = session.entry.initialHistory;
    const candidateId = itemId.startsWith('cand:') ? itemId.slice(5) : null;
    const candidate = candidateId ? session.candidates.items.get(candidateId) : null;
    const globalEpisode = itemId.startsWith('ep:') ? Number(itemId.split(':')[3]) : (candidate?.globalEpisode ?? row.globalEpisode);
    const nextIntent = candidateId || row.direct
      ? { mode: 'direct', kind: session.identity.kind, itemId,
        ...(candidateId ? { candidateId } : {}), ...(row.direct ? { direct: row.direct } : {}),
        ...(row.season ?? candidate?.season ? { season: row.season ?? candidate.season } : {}),
        ...(row.episode ?? candidate?.episode ? { episode: row.episode ?? candidate.episode } : {}),
        ...(row.globalEpisode ?? candidate?.globalEpisode ? { globalEpisode: row.globalEpisode ?? candidate.globalEpisode } : {}),
        ...((row.fileName ?? candidate?.fileName ?? candidate?.name) ? { fileName: row.fileName ?? candidate.fileName ?? candidate.name } : {}) }
      : { mode: 'smart', kind: 'tv', season: row.season, episode: row.episode,
        ...(globalEpisode > 0 ? { globalEpisode } : {}) };

    const matches = intent => nextIntent.mode === 'direct' && !candidateId
      ? intent?.itemId === itemId : samePlayIntent(intent, nextIntent);
    const stalePrewarm = playback.current?.prewarm && !matches(playback.current.intent);
    if (stalePrewarm || !matches(playback.playIntent)) {
      if (!playback.current || stalePrewarm) releaseCurrentForSwitch(session);
      else {
        playback.resolvingCandidate = null;
        playback.lastFailed = null;
        session.candidates.excluded.clear();
      }
      playback.activeResolution = playback.current?.token ?? null;
      playback.error = null;
      playback.stage = playback.current ? 'playing' : 'idle';
    }
    playback.userSelected = true;
    playback.playIntent = nextIntent;
    const matched = matchesHistory(history, nextIntent, row, globalEpisode);
    const rowCandidateId = nextIntent.candidateId ?? row.candidateId ?? null;
    playback.resumePosition = matched ? historyPosition(history) : 0;
    playback.resumeCandidateId = matched ? rowCandidateId ?? (text(history.candidateId) || null) : null;
  }

  async function moveEpisode(session, direction) {
    const next = adjacent(session, direction);
    requireValue(next, 'NO_MATCH');
    session.playback.userSelected = true;
    session.candidates.excluded.clear();
    session.playback.resumePosition = 0;
    session.playback.resumeCandidateId = null;
    session.playback.playIntent = next.intent;
    await start(session, { explicitCandidateId: next.candidateId ?? null });
  }

  async function waitForRun(session, signal) {
    while (session.playback.resolutionWork?.promise) {
      const work = session.playback.resolutionWork.promise;
      if (!signal) await work;
      else await new Promise((resolve, reject) => {
        const cancel = () => reject(fail('CANCELLED'));
        signal.addEventListener('abort', cancel, { once: true });
        if (signal.aborted) cancel();
        work.then(resolve, reject).finally(() => signal.removeEventListener('abort', cancel));
      });
      if (session.playback.resolutionWork?.promise === work) return;
    }
  }

  async function retireCurrentForSwitch(session, { preserveLease = false } = {}) {
    const previous = session.playback.current;
    if (previous) await runtime.onReplacingCurrent(session, previous);
    if (preserveLease) {
      await retainCurrentNeighbor(session, previous);
      clearCurrentForSwitch(session);
    } else await releaseCurrentForSwitch(session, previous);
  }

  async function releaseCurrentForSwitch(session, previous = session.playback.current) {
    await previous?.release?.();
    clearCurrentForSwitch(session);
  }

  function clearCurrentForSwitch(session) {
    session.playback.current = null;
    session.playback.resolvingCandidate = null;
    session.playback.preserveCurrentOnFailure = false;
    session.playback.activePlayIntent = null;
    session.playback.lastFailed = null;
    session.playback.actionCurrent = null;
    session.playback.resumePosition = 0;
    session.playback.resumeCandidateId = null;
    session.playback.position = 0;
    session.playback.duration = 0;
    session.candidates.excluded.clear();
  }

  return {
    prefetchPlay,
    start,
    adjacent,
    selectItem,
    moveEpisode,
    peekCachedCandidate(session) {
      if (session.playback.stage !== 'cached' || session.playback.current !== null || session.playback.resolvingCandidate !== null) return null;
      const explicit = session.playback.explicitCandidateId
        ? session.candidates.items.get(session.playback.explicitCandidateId) : null;
      if (explicit && candidates.candidateAllowed(session, explicit, {
        explicit: true, intent: session.playback.playIntent,
      }) && runtime.currentSource(session, explicit.source)) return explicit;
      const filtered = [...session.candidates.items.values()].filter(candidate =>
        !session.candidates.excluded.has(candidate.id) &&
        !(candidate.fileIdentity && session.candidates.excluded.has(candidate.fileIdentity)) &&
        runtime.currentSource(session, candidate.source) && candidates.candidateAllowed(session, candidate));
      filtered.sort((a, b) => {
        if (session.playback.resumeCandidateId) {
          const diff = Number(b.id === session.playback.resumeCandidateId) - Number(a.id === session.playback.resumeCandidateId);
          if (diff) return diff;
        }
        if (session.playback.affinity && session.playback.constraint.action === 'default') {
          const sameLine = candidate => candidate.source.key === session.playback.affinity.sourceKey &&
            (candidate.detailId ?? candidate.source.detailId) === session.playback.affinity.detailId &&
            (session.playback.affinity.lineId === undefined || candidate.lineId === session.playback.affinity.lineId);
          const diff = Number(sameLine(b)) - Number(sameLine(a));
          if (diff) return diff;
        }
        return compareCandidates(a, b, {
          preferences: runtime.preferences(), constraint: session.playback.constraint,
          current: session.playback.current?.candidate ?? session.playback.actionCurrent,
          multiSeason: browsing.isMultiSeasonSession(session),
          preferSeason: session.playback.playIntent.season ?? 0,
        });
      });
      return filtered[0] ?? null;
    },
    async resolvePlay(input, { signal } = {}) {
      requireValue(object(input) && text(input.sessionId), 'INVALID_REQUEST');
      const session = runtime.get(input.sessionId);
      await session.entry.initialization;
      requireValue(!signal?.aborted && !runtime.isClosed() && !session.playback.released, 'CANCELLED');
      const waiter = {};
      const holder = { token: session.playback.activeResolution, work: session.playback.resolutionWork };
      if (holder.work) holder.work.waiters.add(waiter);
      const onAbort = () => {
        holder.work?.waiters.delete(waiter);
        if (!holder.token || session.playback.activeResolution !== holder.token ||
            holder.work?.waiters.size || session.playback.current?.token === holder.token) return;
        if (holder.token?.prewarm === true) {
          session.playback.activeResolution = session.playback.current?.token ?? null;
          session.playback.constraint = { action: 'default' };
          session.playback.lockExplicitCandidate = false;
          session.playback.requestedPosition = undefined;
          session.playback.fastStartCache = null;
          session.playback.resolvingCandidate = null;
          if (session.playback.resolutionWork?.token === holder.token) session.playback.resolutionWork = null;
          return;
        }
        if (session.playback.pendingSwitchRollback?.token === holder.token) {
          rollbackPendingSwitch(session, holder.token, { restoreActiveResolution: true });
        } else {
          session.playback.activeResolution = session.playback.current?.token ?? null;
          session.playback.constraint = { action: 'default' };
          session.playback.lockExplicitCandidate = false;
          session.playback.requestedPosition = undefined;
          session.playback.fastStartCache = null;
          if (TRANSIENT_STAGES.has(session.playback.stage)) {
            session.playback.stage = session.playback.current ? 'playing' : 'idle';
            session.playback.resolvingCandidate = null;
            session.playback.preserveCurrentOnFailure = false;
          }
        }
        if (session.playback.resolutionWork?.token === holder.token) session.playback.resolutionWork = null;
        runtime.publish(session);
      };
      signal?.addEventListener('abort', onAbort, { once: true });
      try {
        requireValue(input.prewarm === undefined || typeof input.prewarm === 'boolean', 'INVALID_REQUEST');
        requireValue(input.paused === undefined || typeof input.paused === 'boolean', 'INVALID_REQUEST');
        const action = input.action === 'prepare' ? 'play' : input.action ??
          (input.mode === 'direct' || input.direct || input.itemId ? 'direct' : 'play');
        requireValue(input.mode === undefined || ['direct', 'smart'].includes(input.mode), 'INVALID_REQUEST');
        requireValue(input.action === undefined || ['play', 'prepare', 'switch', 'retry', 'pan', 'quality', 'next', 'previous', 'episode', 'season',
          'reset_skip', 'direct', 'route.identity', 'refresh_upstream', 'undo_switch'].includes(input.action), 'INVALID_REQUEST');
        requireValue(action !== 'pan' || providerFamily(input.pan), 'INVALID_REQUEST');
        requireValue(action !== 'quality' || qualityKey(input.quality), 'INVALID_REQUEST');
        requireValue(action !== 'undo_switch' || text(input.candidateId), 'INVALID_REQUEST');
        requireValue(input.position === undefined || Number.isFinite(input.position) && input.position >= 0, 'INVALID_REQUEST');
        session.playback.stopped = false;
        if (action === 'route.identity') {
          requireValue(text(input.routeKey) && text(input.entityId), 'INVALID_REQUEST');
          await data.updatePlayRouteIdentity(input.routeKey, input.entityId, input.probeMeta);
          return { sessionId: session.identity.id, routeKey: input.routeKey, entityId: input.entityId };
        }
        if (action === 'refresh_upstream') {
          requireValue(text(input.candidateId), 'INVALID_REQUEST');
          const current = session.playback.current;
          if (current?.candidate?.id !== input.candidateId || !runtime.currentSource(session, current.candidate.source)) {
            throw fail('STALE_SESSION');
          }
          const canSchedule = () => !runtime.isClosed() && !session.playback.released && !signal?.aborted &&
            session.playback.current?.occurrenceId === current.occurrenceId;
          if (current.mediaResolved !== false) {
            await data.invalidatePlayRoute(current.candidate, current.routeKey);
            await data.invalidateResolvedAddress(current.candidate, { signal, canSchedule });
          }
          const descriptor = await data.resolve(current.candidate, { signal, canSchedule, refresh: current.mediaResolved !== false });
          if (!canSchedule()) throw fail('STALE_SESSION');
          const addresses = (Array.isArray(descriptor.url) ? descriptor.url : [descriptor.url])
            .map(item => typeof item === 'string' ? item : item?.url)
            .filter(Boolean);
          const hasDirectAddress = addresses.some(address => {
            try {
              const host = new URL(address).hostname.toLowerCase();
              return !['localhost', '127.0.0.1', '::1', '[::1]', '0.0.0.0'].includes(host);
            } catch { return false; }
          });
          const isClearKeyDrm = descriptor.drm != null && (
            String(descriptor.drm?.type ?? '').trim().toLowerCase() === 'clearkey' ||
            String(descriptor.drm?.keySystem ?? '').trim().toLowerCase() === 'org.w3.clearkey'
          );
          if ((descriptor.drm != null && !isClearKeyDrm) || !hasDirectAddress) throw fail('MEDIA_UNAVAILABLE');
          const cleaned = descriptor.routeCacheHit && !descriptor.needsCleaner && !isClearKeyDrm
            ? {
              play: {
                url: descriptor.url, headers: descriptor.headers, format: descriptor.format,
                ...(descriptor.drm !== undefined ? { drm: descriptor.drm } : {}),
              },
              ownerId: null, format: descriptor.format, probeMeta: descriptor.probeMeta, entityId: descriptor.entityId,
              lastError: () => null, release() {},
            }
            : await streamCleaner.cleanPlayPayload(descriptor, { scope: descriptor.scope });
          if (!canSchedule()) { await cleaned.release?.(); throw fail('STALE_SESSION'); }
          try {
            await data.savePlayRoute(current.candidate, descriptor, cleaned);
          } catch (error) {
            await cleaned.release?.();
            throw error;
          }
          if (!canSchedule()) { await cleaned.release?.(); throw fail('STALE_SESSION'); }
          const previousRelease = current.release;
          current.descriptor = descriptor;
          current.play = { ...cleaned.play, danmaku: descriptor.danmaku };
          current.mediaResolved = true;
          current.routeKey = descriptor.routeKey;
          current.probeMeta = cleaned.probeMeta ?? descriptor.probeMeta;
          current.entityId = cleaned.entityId ?? descriptor.entityId;
          current.release = cleaned.release;
          current.cleanerLastError = cleaned.lastError;
          if (previousRelease && previousRelease !== cleaned.release) {
            await previousRelease();
          }
          return {
            sessionId: session.identity.id, candidateId: current.candidate.id, routeKey: descriptor.routeKey,
            mediaResolved: true, play: playReceipt(current.play),
          };
        }
        let resultMode = action === 'direct' ? 'direct' : 'smart';
        const fastStartCache = input.fastStartCache ?? null;
        requireValue(fastStartCache === null || object(fastStartCache) && ['complete', 'partial'].includes(fastStartCache.branch) &&
          (fastStartCache.skipMediaResolve === undefined || typeof fastStartCache.skipMediaResolve === 'boolean') &&
          (fastStartCache.skipMediaResolve !== true || fastStartCache.branch === 'complete'), 'INVALID_REQUEST');
        const skipMediaResolve = fastStartCache?.skipMediaResolve === true && !['retry', 'switch', 'undo_switch', 'pan', 'quality'].includes(action);
        let resolutionToken, promotedEntry = null;
        const invokeStart = options => {
          const promise = start(session, { ...options, prewarm: input.prewarm, promoteEntry: promotedEntry,
            skipMediaResolve: options.skipMediaResolve ?? skipMediaResolve });
          resolutionToken = session.playback.activeResolution;
          holder.work?.waiters.delete(waiter);
          holder.token = resolutionToken;
          holder.work = session.playback.resolutionWork?.token === resolutionToken
            ? session.playback.resolutionWork : null;
          holder.work?.waiters.add(waiter);
          if (signal?.aborted) onAbort();
          return promise;
        };
        const intent = session.playback.playIntent;
        const selectedDirect = action === 'play' && intent.mode === 'direct' &&
          input.season === undefined && input.episode === undefined && input.mode !== 'smart';
        if (action === 'direct' || selectedDirect && !intent.candidateId) {
          const direct = selectedDirect ? intent.direct : input.direct;
          const itemId = selectedDirect ? intent.itemId : input.itemId;
          requireValue(direct === undefined || object(direct), 'INVALID_REQUEST');
          if (direct) {
            requireValue(text(direct.sourceKey) && isIdentifier(direct.detailId) && isIdentifier(direct.lineId) &&
              isIdentifier(direct.playFlag) && isIdentifier(direct.playId) &&
              (direct.fileName === undefined || typeof direct.fileName === 'string') &&
              (direct.pathName === undefined || typeof direct.pathName === 'string'), 'INVALID_REQUEST');
          } else if (!itemId) {
            requireValue(text(input.sourceKey) && isIdentifier(input.detailId) && isIdentifier(input.lineId) &&
              isIdentifier(input.playFlag) && isIdentifier(input.playId), 'INVALID_REQUEST');
          }
          let candidate = itemId && (itemId.startsWith('cand:') || session.candidates.items.has(itemId))
            ? session.candidates.items.get(itemId.startsWith('cand:') ? itemId.slice(5) : itemId)
            : undefined;
          if (!candidate) {
            const sourceKey = direct?.sourceKey ?? input.sourceKey;
            const detailId = direct?.detailId ?? input.detailId;
            const result = sourceKey !== undefined && detailId !== undefined
              ? session.candidates.results.find(value => value.source.key === sourceKey && value.source.detailId === detailId)
              : session.candidates.results.find(value => value.id === session.browsing.sourceId);
            requireValue(result, 'NOT_FOUND');
            requireValue(!direct?.sourceKey || direct.sourceKey === result.source.key, 'NOT_FOUND');
            requireValue(direct?.detailId === undefined || direct.detailId === result.source.detailId, 'NOT_FOUND');
            const preToken = Symbol('play.resolve.direct');
            session.playback.activeResolution = preToken;
            holder.token = preToken;
            const token = session.playback.activeResolution;
            let detail = result.detail ?? await candidates.loadDetail(session, result, token, false, false);
            requireValue(detail, runtime.selectionError(session, 'NOT_FOUND'));
            const panSettings = await data.interceptionSettings({ signal });
            const expectedLineId = direct?.lineId ?? input.lineId ?? session.browsing.lineId;
            const linesToExpand = [];
            for (let index = 0; index < detail.lines.length; index++) {
              const currentLine = detail.lines[index];
              if (expectedLineId !== undefined && String(currentLine.id) !== String(expectedLineId)) continue;
              const line = result.baseDetail?.lines.find(value => String(value.id) === String(currentLine.id)) ?? currentLine;
              if (line.expanded) continue;
              const shouldExpand = result.source.engine === 'pan'
                ? line.episodes.some(episode => episode.share)
                : line.episodes.some(episode => episode.share && parseShare(episode.playId) !== null &&
                  panSettings.providers?.[episode.share.provider] === true);
              if (shouldExpand) linesToExpand.push({ lineId: currentLine.id, line });
            }
            if (linesToExpand.length > 0) {
              const expandedLines = await Promise.all(linesToExpand.map(async ({ lineId, line }) => ({
                lineId,
                expanded: await data.expand(result.source, line, {
                  canSchedule: () => runtime.isActive(session, 'playback', token), panSettings,
                }),
              })));
              if (runtime.isActive(session, 'playback', token)) {
                for (const { lineId, expanded } of expandedLines) {
                  const idx = detail.lines.findIndex(value => value.id === lineId);
                  if (idx >= 0) detail = replaceLine(result, detail, idx, expanded);
                }
              }
            }
            await candidates.ensureRecognized(session, result, 'playback');
            requireValue(runtime.isActive(session, 'playback', token), 'CANCELLED');
          const rawReference = itemId?.startsWith(`raw:${result.id}:`) ? itemId.slice(`raw:${result.id}:`.length) : null;
          const rawLine = rawReference === null ? null : [...detail.lines]
            .sort((left, right) => String(right.id).length - String(left.id).length)
            .find(value => rawReference.startsWith(`${value.id}:`));
          const rawEpisodeText = rawLine ? rawReference.slice(`${rawLine.id}:`.length) : '';
          const episodeIndex = rawLine && /^(?:0|[1-9]\d*)$/.test(rawEpisodeText) ? Number(rawEpisodeText) : undefined;
          const requestedLineId = direct?.lineId ?? input.lineId ?? rawLine?.id ?? session.browsing.lineId;
          const line = detail.lines.find(value => String(value.id) === String(requestedLineId)) ??
            (requestedLineId === undefined ? detail.lines[0] : null);
          requireValue(line, 'NOT_FOUND');
          if (itemId?.startsWith('raw:')) requireValue(rawLine && episodeIndex !== undefined && rawLine.id === line.id, 'NOT_FOUND');
            const playId = direct?.playId ?? input.playId;
            const episode = playId !== undefined
              ? line?.episodes.find(value => (value.playId ?? value.id) === playId) ?? null
              : episodeIndex === undefined ? null
                : line?.episodes.find(value => value.index === episodeIndex) ?? line?.episodes[episodeIndex];
            const selectedPlayId = playId ?? episode?.playId ?? episode?.id;
            const flag = direct?.playFlag ?? input.playFlag ?? line?.flag ?? line?.id;
            requireValue(line && episode && String(flag) === String(line.flag ?? line.id) &&
              String(selectedPlayId) === String(episode.playId ?? episode.id) &&
              (direct?.fileName === undefined || direct.fileName === (episode.fileName ?? episode.name)) &&
              (direct?.pathName === undefined || direct.pathName === episode.path), 'NOT_FOUND');
            candidate = [...session.candidates.items.values()].find(value => value.source.key === result.source.key &&
              value.detailId === result.source.detailId && (direct?.lineId === undefined || value.lineId === direct.lineId) &&
              value.flag === (line.flag ?? line.id) && value.playId === selectedPlayId &&
              (episode.index === undefined || value.index === episode.index));
            if (!candidate) {
              requireValue(isIdentifier(selectedPlayId), 'NOT_FOUND');
            const resource = episode.share ? identity('share', episode.share.provider,
                episode.share.shareId ?? episode.share.id ?? episode.share.url, selectedPlayId)
                : identity('script', result.source.key, result.source.detailId, line.id, selectedPlayId);
              candidate = {
                id: identity('direct', result.source.key, result.source.detailId, line.id, resource),
                fileIdentity: resource,
                source: result.source,
                detailId: result.source.detailId,
                lineId: line.id,
                lineLabel: line.label,
                flag: line.flag ?? line.id,
                playId: selectedPlayId,
                episodeId: episode.id,
                index: episode.index,
                kind: session.identity.kind,
                eligible: true,
                name: episode.name,
                fileName: episode.fileName ?? episode.name,
                ...(episode.path === undefined ? {} : { path: episode.path }),
                ...(episode.provider === undefined ? {} : { provider: episode.provider }),
                ...(episode.share === undefined ? {} : { share: episode.share, panProvider: episode.share.provider }),
                ...fields(episode, ['season', 'episode', 'globalEpisode', 'quality', 'resolution', 'fps', 'codec']),
              };
            }
          }
          requireValue(candidate, 'NOT_FOUND');
          session.candidates.items.set(candidate.id, candidate);
          session.candidates.excluded.clear();
          resultMode = 'direct';
          const previousIntent = clone(session.playback.playIntent);
          session.playback.playIntent = { mode: 'direct', kind: session.identity.kind, candidateId: candidate.id,
            ...(itemId ? { itemId } : {}),
            ...(candidate.season ? { season: candidate.season } : {}),
            ...(candidate.episode ? { episode: candidate.episode } : {}),
            ...(candidate.globalEpisode ? { globalEpisode: candidate.globalEpisode } : {}),
            ...(candidate.fileName ? { fileName: candidate.fileName } : {}) };
          if (selectedDirect) {
            if (session.playback.resumeCandidateId) session.playback.resumeCandidateId = candidate.id;
          } else if (!samePlayIntent(previousIntent, session.playback.playIntent)) {
            await retireCurrentForSwitch(session);
          }
          await invokeStart({
            explicitCandidateId: candidate.id,
            paused: input.paused ?? false,
            ...(input.position !== undefined ? { position: input.position } : {}),
            ...(fastStartCache ? { fastStartCache } : {}),
          });
        } else if (action === 'retry' && session.playback.playIntent.mode === 'direct' && session.playback.current?.candidate) {
          const candidate = session.playback.current.candidate;
          session.playback.lastFailed = { ...session.playback.current, position: session.playback.position, paused: session.playback.paused };
          session.candidates.items.set(candidate.id, candidate);
          session.playback.resumeCandidateId = candidate.id;
          if (input.position !== undefined) {
            session.playback.resumePosition = input.position;
            session.playback.position = input.position;
          }
          resultMode = 'direct';
          await invokeStart({
            explicitCandidateId: candidate.id,
            paused: input.paused ?? session.playback.paused,
            refresh: true,
            lockExplicitCandidate: true,
            skipMediaResolve: false,
            ...(input.position === undefined ? {} : { position: input.position }),
          });
        } else if (selectedDirect) {
          const candidate = session.candidates.items.get(intent.candidateId);
          requireValue(candidate, 'NOT_FOUND');
          resultMode = 'direct';
          await invokeStart({
            explicitCandidateId: candidate.id, paused: input.paused ?? false,
            refresh: !session.playback.current?.prewarm,
            ...(input.position !== undefined ? { position: input.position } : {}),
            ...(fastStartCache ? { fastStartCache } : {}),
          });
        } else {
          requireValue(input.mode !== 'direct' && ['smart', 'play'].includes(input.mode ?? 'smart') &&
            ['play', 'switch', 'retry', 'pan', 'quality', 'next', 'previous', 'episode', 'season', 'reset_skip', 'undo_switch'].includes(action),
          'INVALID_REQUEST');
          requireValue(input.globalEpisode === undefined ||
            Number.isSafeInteger(input.globalEpisode) && input.globalEpisode > 0, 'INVALID_REQUEST');
          requireValue((input.season === undefined && input.episode === undefined) ||
            session.identity.kind === 'tv' && Number.isSafeInteger(input.season) && input.season > 0 &&
            Number.isSafeInteger(input.episode) && input.episode > 0, 'INVALID_REQUEST');
          requireValue(input.failedCandidateId === undefined || action === 'switch', 'INVALID_REQUEST');
          requireValue(input.excludeCandidateIds === undefined || action === 'switch' && Array.isArray(input.excludeCandidateIds) &&
            input.excludeCandidateIds.every(text), 'INVALID_REQUEST');
          if (action === 'switch') {
            for (const candidateId of input.excludeCandidateIds ?? []) {
              const candidate = session.candidates.items.get(candidateId);
              if (candidate) {
                runtime.excluded(session, candidate);
                await data.invalidatePlayRoute(candidate, candidate.routeKey);
              } else session.candidates.excluded.add(candidateId);
            }
          }
          const previousIntent = clone(session.playback.playIntent);
          const rollbackLastFailed = session.playback.lastFailed;
          let targetIntent = null;
          let explicitCandidateId = null;
          let nextPlayIntent = null;
          let lockExplicitCandidate = false;
          if (action === 'undo_switch') {
            const candidate = session.candidates.items.get(text(input.candidateId));
            requireValue(candidate, 'NOT_FOUND');
            unexcludeCandidate(session, candidate);
            nextPlayIntent = clone(session.playback.current?.intent ?? session.playback.playIntent);
            delete nextPlayIntent.sourceFilter;
            explicitCandidateId = candidate.id;
            session.playback.resumeCandidateId = candidate.id;
            lockExplicitCandidate = true;
            if (input.position !== undefined) {
              session.playback.resumePosition = input.position;
              session.playback.position = input.position;
            }
          }
          if (Number.isSafeInteger(input.season) && input.season > 0 ||
              Number.isSafeInteger(input.episode) && input.episode > 0) {
            requireValue(session.identity.kind === 'tv' && Number.isSafeInteger(input.season) && input.season > 0 &&
              Number.isSafeInteger(input.episode) && input.episode > 0, 'INVALID_REQUEST');
            targetIntent = { mode: 'smart', kind: 'tv', season: input.season, episode: input.episode,
              ...(Number.isSafeInteger(input.globalEpisode) && input.globalEpisode > 0
                ? { globalEpisode: input.globalEpisode } : {}) };
          } else if (action === 'next' || action === 'previous') {
            const next = adjacent(session, action === 'next' ? 1 : -1);
            requireValue(next, 'NO_MATCH');
            targetIntent = next.intent;
            if (next.intent.mode === 'direct') {
              resultMode = 'direct';
              explicitCandidateId = next.candidateId ?? null;
            }
          }
          const isTargetSwitch = action === 'next' || action === 'previous' ||
            (['play', 'episode', 'season'].includes(action) && targetIntent !== null && !samePlayIntent(previousIntent, targetIntent));
          const adjacentTarget = action === 'next' || action === 'previous' || Boolean(targetIntent &&
            [-1, 1].some(direction => { const value = adjacent(session, direction); return value && samePlayIntent(value.intent, targetIntent); }));
          if (targetIntent) {
            session.playback.playIntent = targetIntent;
          }
          if (isTargetSwitch) {
            if (session.playback.nextEpisodeAffinity) {
              session.playback.affinity = session.playback.nextEpisodeAffinity;
              session.playback.nextEpisodeAffinity = null;
            }
            const shortSwitch = session.playback.shortVideo && !input.refresh && input.failedCandidateId === undefined &&
              adjacentTarget;
            promotedEntry = shortSwitch && targetIntent ? await neighborEntryForIntent(session, targetIntent) : null;
            if (promotedEntry) {
              const neighbors = session.playback.shortVideoNeighbors;
              neighbors?.delete(promotedEntry.neighborKey ?? neighborKeyFor(promotedEntry));
            }
            await retireCurrentForSwitch(session, { preserveLease: shortSwitch });
          }
          if (action === 'reset_skip') session.candidates.excluded.clear();
          if ((action === 'retry' || action === 'switch') &&
              !session.playback.lastFailed?.candidate && session.playback.current?.candidate) {
            session.playback.lastFailed = { ...session.playback.current, position: session.playback.position, paused: session.playback.paused };
          }
          if ((action === 'switch' || action === 'pan' || action === 'quality') && session.playback.playIntent.mode === 'direct') {
            const active = session.playback.current?.candidate ?? session.playback.actionCurrent ?? session.playback.lastFailed?.candidate;
            const intent = session.playback.playIntent;
            const season = intent.season ?? active?.season;
            const episode = intent.episode ?? active?.episode;
            const globalEpisode = intent.globalEpisode ?? active?.globalEpisode;
            nextPlayIntent = episode > 0
              ? { mode: 'smart', kind: 'tv', season: season ?? 1, episode,
                ...(globalEpisode ? { globalEpisode } : {}) }
              : { mode: 'smart', kind: session.identity.kind };
          }
          if (action === 'undo_switch') session.playback.lastFailed = null;
          if (input.failedCandidateId !== undefined) {
            requireValue(text(input.failedCandidateId), 'INVALID_REQUEST');
            const failedEntry = session.playback.current?.candidate.id === input.failedCandidateId
              ? session.playback.current : session.playback.lastFailed?.candidate.id === input.failedCandidateId
                ? session.playback.lastFailed : null;
            const mediaError = failedEntry?.cleanerLastError?.();
            if (action === 'switch' && (!input.failureCode || ['FILM_OPEN_FAILED', 'FILM_PLAYBACK_FAILED', 'HTTP_STATUS_FAILED'].includes(input.failureCode)) &&
                typeof mediaError === 'string' && mediaError.startsWith('MEDIA_')) input.failureCode = mediaError;
            const failedReceipt = session.playback.current?.candidate.id === input.failedCandidateId
              ? session.playback.current
              : session.playback.lastFailed?.candidate.id === input.failedCandidateId ? session.playback.lastFailed : null;
            const selectedFailed = failedReceipt?.candidate ?? null;
            requireValue(selectedFailed || action === 'switch' && (text(input.lockQuality) || input.excludeCandidateIds?.length), 'NOT_FOUND');
            if (!selectedFailed) {
              if (Number.isFinite(input.position) && input.position >= 0) session.playback.resumePosition = input.position;
              session.playback.refreshResolution = true;
            }
            requireValue(input.failureStatus === undefined || Number.isSafeInteger(input.failureStatus) &&
              [401, 403, 410].includes(input.failureStatus), 'INVALID_REQUEST');
            if (input.failureStatus !== undefined && selectedFailed) {
              await data.invalidatePlayRoute(selectedFailed, failedReceipt?.routeKey);
              await data.invalidateResolvedAddress(selectedFailed);
            }
            if (selectedFailed) runtime.excluded(session, selectedFailed);
            if (selectedFailed && session.playback.current?.candidate.id === input.failedCandidateId) {
              session.playback.actionCurrent = session.playback.current.candidate;
              session.playback.lastFailed = { ...session.playback.current, position: session.playback.position, paused: session.playback.paused };
              await session.playback.current.release?.();
              session.playback.current = null;
            }
            if (action === 'switch') {
              if (selectedFailed && (!session.playback.lastFailed?.candidate || session.playback.lastFailed.candidate.id !== selectedFailed.id)) {
                session.playback.lastFailed = {
                  candidate: selectedFailed,
                  intent: clone(session.playback.playIntent),
                  position: session.playback.resumePosition,
                  paused: session.playback.paused,
                };
              }
              session.playback.refreshResolution = true;
              if (Number.isFinite(input.position) && input.position >= 0) session.playback.resumePosition = input.position;
              else if (!text(input.lockQuality)) session.playback.resumePosition = 0;
              session.playback.resumeCandidateId = null;
            }
          }
          if (action === 'retry') {
            const candidate = session.playback.lastFailed?.candidate ?? session.playback.current?.candidate;
            if (candidate) {
              const failed = session.playback.lastFailed?.candidate ? session.playback.lastFailed : {
                ...session.playback.current, position: session.playback.position, paused: session.playback.paused,
              };
              session.playback.lastFailed = failed;
              const candidateIntent = failed.intent ?? session.playback.playIntent;
              unexcludeCandidate(session, candidate);
              session.playback.playIntent = candidateIntent.mode === 'direct' && candidate.episode > 0
                ? { ...candidateIntent, mode: 'smart' }
                : candidateIntent.mode === 'direct' ? { mode: 'smart', kind: session.identity.kind } : clone(candidateIntent);
              session.playback.resumePosition = input.position ?? failed.position ?? session.playback.resumePosition;
              session.playback.resumeCandidateId = candidate.id;
              session.playback.activePlayIntent = clone(session.playback.playIntent);
              session.playback.position = session.playback.resumePosition;
              explicitCandidateId = candidate.id;
              lockExplicitCandidate = true;
            }
          }
          if (action === 'play' && !targetIntent && session.playback.lastFailed?.candidate) {
            const candidate = session.playback.lastFailed.candidate;
            unexcludeCandidate(session, candidate);
            session.playback.playIntent = clone(session.playback.lastFailed.intent ?? session.playback.playIntent);
            session.playback.resumePosition = session.playback.lastFailed.position ?? session.playback.resumePosition;
            session.playback.resumeCandidateId = candidate.id;
            session.playback.activePlayIntent = clone(session.playback.playIntent);
            session.playback.position = session.playback.resumePosition;
          }
          const constraint = action === 'pan' ? { action: 'pan', provider: input.pan }
            : action === 'quality' ? { action: 'quality', quality: input.quality }
              : action === 'switch' && text(input.lockQuality) ? { action: 'quality_locked', quality: text(input.lockQuality) }
                : { action: 'default' };
          const restorePaused = input.paused ?? (action === 'undo_switch' ? session.playback.paused : isTargetSwitch ? false
            : (action === 'retry' || action === 'play' || action === 'switch'
              ? session.playback.lastFailed?.paused : undefined));
          const failureCode = action === 'switch' ? text(input.failureCode) : '';
          const isAutoSwitch = action === 'switch' && (input.failedCandidateId !== undefined ||
            Boolean(text(input.lockQuality)) || Boolean(input.excludeCandidateIds?.length));
          session.playback.preserveCurrentOnFailure = Boolean(!isAutoSwitch && session.playback.current && input.failedCandidateId === undefined &&
            (action === 'pan' || action === 'quality' || action === 'switch'));
          session.playback.canAutoSwitch = resultMode === 'smart' && !session.playback.playIntent.sourceFilter;
          await invokeStart({
            constraint, paused: restorePaused, refresh: action === 'retry' || action === 'switch',
            explicitCandidateId,
            ...(fastStartCache ? { fastStartCache } : {}),
            ...(['retry', 'switch', 'undo_switch', 'pan', 'quality'].includes(action) ? { skipMediaResolve: false } : {}),
            lockExplicitCandidate,
            ...(nextPlayIntent ? { nextPlayIntent } : {}),
            manualSwitch: !isAutoSwitch && input.failedCandidateId === undefined && ['pan', 'quality', 'switch'].includes(action),
            skipHistory: ['pan', 'quality', 'switch'].includes(action),
            ...(!isAutoSwitch && input.failedCandidateId === undefined && ['pan', 'quality', 'switch'].includes(action) ? { rollbackLastFailed } : {}),
            ...(input.position !== undefined ? { position: input.position } : {}),
            preserveCurrentOnFailure: Boolean(!isAutoSwitch && session.playback.current && (action === 'undo_switch' ||
              input.failedCandidateId === undefined && (action === 'pan' || action === 'quality' || action === 'switch'))),
            ...(action === 'switch' ? {
              feedbackFailure: failureCode
                ? { code: failureCode, stage: 'playback' }
                : (isAutoSwitch ? session.playback.feedbackFailure : null),
            } : {}),
          });
        }
        requireValue(!signal?.aborted && session.playback.activeResolution === resolutionToken, 'CANCELLED');
        await waitForRun(session, signal);
        requireValue(!signal?.aborted && session.playback.activeResolution === resolutionToken, 'CANCELLED');
        const selected = session.playback.current;
        requireValue(selected?.candidate && selected.token === session.playback.activeResolution &&
          (selected.mediaResolved === false ? resolutionToken?.skipMediaResolve === true : Boolean(selected.play)),
          runtime.selectionError(session, 'MEDIA_UNAVAILABLE'));
        const play = selected.play ? playReceipt(selected.play) : null;

        return {
          sessionId: session.identity.id,
          occurrenceId: selected.occurrenceId,
          candidateId: selected.candidate.id,
          routeKey: selected.routeKey,
          mediaResolved: selected.mediaResolved !== false,
          ...(selected.probeMeta ? { probeMeta: selected.probeMeta } : {}),
          ...(selected.entityId ? { entityId: selected.entityId } : {}),
          mode: resultMode,
          canAutoSwitch: resultMode === 'smart' && !session.playback.playIntent.sourceFilter,
          play: clone(play),
          sourceInfo: {
            sourceKey: selected.candidate.source.key,
            detailId: selected.candidate.detailId ?? selected.candidate.source.detailId,
            lineId: selected.candidate.lineId,
            sourceLabel: sourceLabel(selected.candidate),
            episodeLabel: formatEpisodeLabel(selected.intent, { hasTmdb: Boolean(session.metadata.tmdbSlot || session.metadata.sources.some(row => row.provider === 'tmdb')), directTarget: selected.intent?.mode === 'direct' ? selected.candidate : null }),
            title: metadata.buildWorkInfo(session).title,
            ...(selected.candidate.quality ? { quality: selected.candidate.quality } : {}),
            ...(selected.candidate.panProvider ? { pan: selected.candidate.panProvider } : {}),
          },
          resumePosition: selected.position,
        };
      } finally {
        holder.work?.waiters.delete(waiter);
        if (holder.token && session.playback.activeResolution === holder.token && holder.work?.settled === true &&
            holder.work.waiters.size === 0 && session.playback.current &&
            session.playback.current.token !== holder.token) {
          session.playback.activeResolution = session.playback.current.token;
        }
        signal?.removeEventListener('abort', onAbort);
      }
    },
  };
}
