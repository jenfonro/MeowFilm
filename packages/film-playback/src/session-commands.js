import { recognizeChapters } from './chapters.js';
import { codeOf, fail, isIdentifier, object, playbackTime, requireValue, text } from './identity.js';
import { cancelled, raceBudget } from './session-helpers.js';


export function createSessionCommands({ runtime, metadata, candidates, browsing, selection, lifecycle, snapshot }) {
  const { library } = runtime;

  function detachedBrowsing(session, work) {
    const token = session.browsing.activeBrowse;
    runtime.tracked(work).catch(error => {
      if (runtime.isActive(session, 'browsing', token) && !cancelled(error)) {
        session.browsing.loading = false;
        session.browsing.refreshing = false;
        session.browsing.error = codeOf(error);
        runtime.publish(session);
      }
    });
  }

  async function command(input, { signal } = {}) {
    requireValue(object(input) && text(input.action));
    const session = runtime.get(input.sessionId);
    switch (input.action) {
      case 'upstream.activated': {
        requireValue(text(input.occurrenceId), 'INVALID_REQUEST');
        const current = session.playback.current;
        requireValue(current?.occurrenceId === input.occurrenceId, 'STALE_SESSION');
        delete current.displayOverride;
        session.playback.affinity = session.playback.nextEpisodeAffinity ?? {
          sourceKey: current.candidate.source.key,
          detailId: current.candidate.detailId ?? current.candidate.source.detailId,
          lineId: current.candidate.lineId,
        };
        session.playback.nextEpisodeAffinity = null;
        runtime.publish(session);
        break;
      }
      case 'route.invalidate':
        requireValue(text(input.routeKey), 'INVALID_REQUEST');
        await runtime.data.playRoutes.invalidate(input.routeKey);
        break;
      case 'browse.source': {
        requireValue(text(input.sourceId));
        requireValue(input.lineId == null || isIdentifier(input.lineId));
        requireValue(input.season == null || (Number.isSafeInteger(input.season) && input.season >= 0));
        await browsing.switchSource(session, input.sourceId, {
          lineId: input.lineId ?? undefined,
          season: input.season ?? undefined,
          signal,
        });
        break;
      }
      case 'browse.line': {
        requireValue(isIdentifier(input.lineId) && text(session.browsing.sourceId));
        await browsing.switchSource(session, session.browsing.sourceId, {
          lineId: input.lineId,
          signal,
        });
        break;
      }
      case 'browse.season': {
        requireValue(Number.isSafeInteger(input.season) && input.season >= 0);
        const sourceId = text(input.sourceId) || session.browsing.sourceId;
        requireValue(sourceId, 'NOT_FOUND');
        detachedBrowsing(session, browsing.selectSource(session, sourceId, { season: input.season }));
        break;
      }
      case 'browse.refresh': {
        requireValue(input.refresh === undefined || typeof input.refresh === 'boolean');
        const sourceId = text(input.sourceId) || session.browsing.sourceId;
        if (sourceId) detachedBrowsing(session, browsing.selectSource(session, sourceId, { refresh: input.refresh !== false }));
        break;
      }
      case 'select.item':
        await session.entry.initialization;
        selection.selectItem(session, input.itemId);
        runtime.publish(session);
        break;
      case 'episodes.more': detachedBrowsing(session, browsing.loadMoreSmartEpisodes(session)); break;
      case 'search.more': {
        requireValue(input.manual === undefined || typeof input.manual === 'boolean', 'INVALID_REQUEST');
        const isManual = input.manual !== false;
        if (session.candidates.noSources) break;
        delete session.playback.playIntent.sourceFilter;
        runtime.detached(session, (async () => {
          const attachmentId = session.sse.attachmentId;
          const token = {};
          session.candidates.activeSearch = token;
          try {
            await session.entry.initialization;
            if (!runtime.isActive(session, 'search', token) || !session.sse.attached ||
                session.sse.attachmentId !== attachmentId || session.playback.stopped) return;
            const sources = session.candidates.sources
              .filter(value => value.enabled !== false && value.searchable !== false);
            await Promise.all(sources.map(source => {
              const canSchedule = () => runtime.isActive(session, 'search', token);
              if (!canSchedule()) return undefined;
              if (isManual) return candidates.searchPage(session, source, { canSchedule });
              const deadline = Date.now() + 15_000;
              return raceBudget(candidates.searchPage(session, source, { canSchedule, maxPages: 3 }),
                deadline - Date.now(), runtime.closeSignal);
            }));
            if (runtime.isActive(session, 'search', token) && !session.browsing.userBrowsedSource) {
              await browsing.handoffEmptyDirectory(session);
            }
          } finally {
            if (session.candidates.activeSearch === token) session.candidates.activeSearch = null;
          }
        })());
        break;
      }
      case 'preview': {
        requireValue(typeof input.enabled === 'boolean');
        await library.setPreviewTarget(session.identity.targetId, input.enabled);
        session.playback.previewEpisodes = input.enabled;
        runtime.publish(session);
        break;
      }
      case 'shortvideo':
        requireValue(typeof input.enabled === 'boolean');
        requireValue(!input.enabled || !session.candidates.noSources, 'INVALID_REQUEST');
        session.playback.shortVideo = input.enabled;
        if (!input.enabled) {
          session.playback.shortVideoPrefetchKey = null;
          const neighbors = session.playback.shortVideoNeighbors;
          if (neighbors) { session.playback.shortVideoNeighbors = new Map(); await Promise.all([...neighbors.values()].map(entry => entry.release?.())); }
        }
        runtime.publish(session);
        break;
      case 'stop': await lifecycle.stop(session); break;
      default: throw fail('INVALID_REQUEST');
    }
    return snapshot.build(session);
  }

  async function reportProgress(input) {
    requireValue(object(input) && text(input.sessionId));
    const session = runtime.get(input.sessionId);
    const offlineFallback = input.fastStartFallback === true && session.playback.current == null;
    if (offlineFallback) {
      const meta = input.fastStartMeta;
      requireValue(object(meta), 'INVALID_REQUEST');
      const history = session.entry.initialHistory?.sourceKey === meta.sourceKey ? session.entry.initialHistory : null;
      const detailId = history?.detailId;
      const lineId = history?.lineId;
      if (!text(meta.sourceKey) || !text(meta.candidateId) || !isIdentifier(detailId) || !isIdentifier(lineId))
        return { ok: true };
      const position = playbackTime(input.position), duration = playbackTime(input.duration);
      requireValue(typeof input.paused === 'boolean');
      requireValue(input.ended === undefined || typeof input.ended === 'boolean');
      const work = metadata.buildWorkInfo(session);
      await library.saveHistory({
        targetId: session.identity.targetId, keyword: session.identity.keyword,
        title: work.title || session.identity.fallbackTitle, poster: work.poster || session.identity.fallbackPoster || '',
        kind: session.identity.kind, sourceKey: meta.sourceKey, detailId, lineId,
        lineLabel: text(meta.lineLabel) || text(history.lineLabel), candidateId: meta.candidateId,
        fileName: text(meta.fileName),
        ...(session.identity.kind === 'tv' ? { episode: {
          ...(Number.isSafeInteger(meta.season) && meta.season >= 0 ? { season: meta.season } : {}),
          ...(Number.isSafeInteger(meta.episode) && meta.episode >= 0 ? { episode: meta.episode } : {}),
          ...(Number.isSafeInteger(meta.globalEpisode) && meta.globalEpisode >= 0 ? { globalEpisode: meta.globalEpisode } : {}),
        } } : {}),
        position, duration, paused: input.paused, ended: input.ended === true, updatedAt: Date.now(),
      }, { immediate: true });
      return { ok: true };
    }
    requireValue(text(input.occurrenceId));
    const current = session.playback.current;
    requireValue(current?.occurrenceId === input.occurrenceId, 'STALE_SESSION');
    const position = playbackTime(input.position), duration = playbackTime(input.duration);
    requireValue(typeof input.paused === 'boolean');
    requireValue(input.ended === undefined || typeof input.ended === 'boolean');
    const ended = input.ended === true;
    const alreadyCommitted = lifecycle.isProgressCommitted(current, {
      position,
      duration,
      paused: input.paused,
      ended,
    });
    const wasPrewarm = Boolean(current.prewarm);
    current.hasProgress = true;
    current.prewarm = false;
    const changedPause = session.playback.paused !== input.paused;
    session.playback.position = position;
    session.playback.duration = duration;
    session.playback.paused = input.paused;
    if (ended) {
      lifecycle.cancelSyncTimer(session);
      if (!alreadyCommitted) {
        await lifecycle.saveHistory(session, current, true, { immediate: true });
      }
      current.endedRecorded = true;
    } else if (input.paused === true) {
      // R1-14: Only start pause final-sync timer on transition into paused (changedPause) or if already running;
      // repeated paused heartbeats AFTER the pause-final timer already fired and stopped do NOT restart a new 60s timer!
      if (changedPause) {
        session.playback.pendingPauseFinalSync = true;
        const cycleEndMs = session.playback.syncCycleEndMs || lifecycle.scheduleSyncTimer(session);
        if (!alreadyCommitted) {
          await lifecycle.saveHistory(session, current, false, { immediate: false, availableAtMs: cycleEndMs });
        }
      } else if (!alreadyCommitted) {
        const availableAtMs = session.playback.syncTimer ? session.playback.syncCycleEndMs : Number.MAX_SAFE_INTEGER;
        await lifecycle.saveHistory(session, current, false, { immediate: false, availableAtMs });
      }
    } else {
      // R1-14: Resuming from paused -> playing cancels any old timer and starts a fresh full 60s cycle!
      session.playback.pendingPauseFinalSync = false;
      if (changedPause) {
        lifecycle.cancelSyncTimer(session);
      }
      const cycleEndMs = lifecycle.scheduleSyncTimer(session);
      if (!alreadyCommitted) {
        await lifecycle.saveHistory(session, current, false, { immediate: false, availableAtMs: cycleEndMs });
      }
    }
    if (runtime.isClosed() || session.playback.released || session.playback.current !== current) return { ok: true };
    if (ended) session.playback.stage = 'ended';
    else if (wasPrewarm) session.playback.stage = 'playing';
    if (!ended || changedPause) lifecycle.report(session, 'progress', current, changedPause);
    if (ended || changedPause || wasPrewarm) runtime.publish(session);
    return { ok: true };
  }

  async function blockSource(input) {
    requireValue(object(input) && text(input.sessionId) && text(input.occurrenceId));
    const session = runtime.get(input.sessionId), selected = session.playback.current;
    requireValue(selected?.occurrenceId === input.occurrenceId, 'STALE_SESSION');
    requireValue(input.wholeItem === undefined || typeof input.wholeItem === 'boolean', 'INVALID_REQUEST');
    const candidate = selected.candidate, wholeItem = input.wholeItem === true;
    const block = { targetId: session.identity.targetId, sourceKey: candidate.source.key,
      detailId: candidate.detailId ?? candidate.source.detailId, ...(wholeItem ? {} : { lineId: candidate.lineId }) };
    const blockResult = await library.addBlock(block);
    if (blockResult?.historyUnbound && session.entry.initialHistory) {
      const nextHistory = {
        ...session.entry.initialHistory,
        sourceKey: '',
        detailId: '',
        lineId: '',
        lineLabel: '',
        candidateId: '',
        fileName: '',
      };
      delete nextHistory.share;
      session.entry.initialHistory = nextHistory;
      session.playback.resumeCandidateId = null;
    }
    runtime.publish(session);
    await lifecycle.drainShortVideoNeighbors(session, entry =>
      entry.candidate.source.key === candidate.source.key &&
      (entry.candidate.detailId ?? entry.candidate.source.detailId) === (candidate.detailId ?? candidate.source.detailId) &&
      (wholeItem || entry.candidate.lineId === candidate.lineId));
    if (session.playback.current !== selected) return { blocked: true, snapshot: snapshot.build(session) };
    runtime.excluded(session, candidate);
    if (session.playback.affinity?.sourceKey === candidate.source.key &&
        session.playback.affinity.detailId === (candidate.detailId ?? candidate.source.detailId) &&
        (wholeItem || session.playback.affinity.lineId === candidate.lineId)) session.playback.affinity = null;
    return { blocked: true, snapshot: snapshot.build(session) };
  }

  async function recognizeMediaChapters(input) {
    requireValue(object(input) && text(input.sessionId) && text(input.occurrenceId));
    const session = runtime.get(input.sessionId), current = session.playback.current;
    requireValue(current?.occurrenceId === input.occurrenceId, 'STALE_SESSION');
    return recognizeChapters(input.chapters);
  }

  async function inspectBrowse(input, { signal } = {}) {
    requireValue(object(input) && text(input.sessionId) && text(input.sourceId));
    requireValue(input.refresh === undefined || typeof input.refresh === 'boolean');
    const session = runtime.get(input.sessionId);
    return browsing.inspectSource(session, input.sourceId, { refresh: input.refresh === true, signal });
  }

  return { command, inspectBrowse, reportProgress, blockSource, recognizeMediaChapters };
}
