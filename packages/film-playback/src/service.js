import { createDanmakuService } from './danmaku.js';
import { isDeepStrictEqual } from 'node:util';
import { randomUUID } from 'node:crypto';
import { isSmartSiteAllowed, readPreferences } from './policy.js';
import { createFilmCatalog } from './catalog.js';
import { createSnapshotStream } from '@meowfilm/runtime-bridge/sse';
import { codeOf, fail, fields, isIdentifier, object, requireValue, text } from './identity.js';
import { normalizeSafePoster } from './library.js';
import { cancelled, manualIdentity } from './session-helpers.js';
import { createSessionMetadata } from './session-metadata.js';
import { createSessionSnapshot } from './session-snapshot.js';
import { createSessionBrowsing } from './session-browsing.js';
import { createSessionCandidates } from './session-candidates.js';
import { createSessionSelection } from './session-selection.js';
import { createSessionLifecycle } from './session-lifecycle.js';
import { createSessionCommands } from './session-commands.js';

/** Keyword-anchored playback session owner shared identically by Windows and iOS. */
export function createPlaybackService({
  data,
  library,
  streamCleaner,
  rules,
  sourceRegistry,
  catalog = createFilmCatalog(),
  debug,
  syncHooks = null,
}) {
  const sessions = new Map();
  const sessionsByKey = new Map();
  const jobs = new Set();
  const episodeMaps = new WeakMap();
  let closed = false, closing;
  const closeController = new AbortController();
  let onReplacingCurrent = () => {};
  requireValue(rules && typeof rules.snapshot === 'function' && sourceRegistry);

  const preferences = () => readPreferences(library.read().preferences);
  let observedPreferences;
  let observedReady = false;
  void library.ready.then(() => {
    if (!closed && !observedReady) {
      try {
        observedPreferences = preferences();
        observedReady = true;
      } catch (error) {
        debug?.emit({
          level: 'warn', cat: 'film-playback', sub: 'film.settings', event: 'preferences.init_error',
          data: { code: codeOf(error) }, error,
        });
      }
    }
  }, () => {});

  function get(id) {
    requireValue(!closed, 'CLOSED');
    const session = sessions.get(id);
    requireValue(session && !session.playback.released, 'SESSION_NOT_FOUND');
    return session;
  }

  function tracked(work) {
    jobs.add(work);
    void work.finally(() => jobs.delete(work)).catch(() => {});
    return work;
  }

  async function runIO(session, token, source, candidate, operation) {
    return operation();
  }

  function currentSource(session, source) {
    if (!source) return false;
    if (source.engine === 'pan') return true;
    const current = session.candidates.sources.find(value => value.key === source.key);
    return Boolean(current && current.enabled !== false && current.generation === source.generation);
  }

  function sourceAllowed(session, source) {
    return currentSource(session, source);
  }

  function smartSourceAllowed(session, source) {
    if (!source) return false;
    if (source.engine === 'pan') return true;
    const current = session.candidates.sources.find(value => value.key === source.key);
    return Boolean(current && isSmartSiteAllowed(current, preferences()));
  }

  function currentManual(session, value) {
    return library.read().manual.find(row => row?.id === value.manualId && row.enabled !== false &&
      row.targetId === session.identity.targetId && manualIdentity(row) === value.manualIdentity);
  }

  function excluded(session, candidate) {
    session.candidates.excluded.add(candidate.id);
    if (candidate.fileIdentity && !candidate.variant) session.candidates.excluded.add(candidate.fileIdentity);
  }

  function selectionError(session, fallback) {
    return session.playback.feedbackFailure?.code ?? session.playback.selectionError ?? session.playback.error ?? fallback;
  }

  const runtime = Object.freeze({
    data, library, streamCleaner, rules, sourceRegistry, catalog, debug, syncHooks,
    sessions, sessionsByKey, episodeMaps,
    isClosed: () => closed, closeSignal: closeController.signal, preferences, get, tracked,
    publish(session) {
      if (session.playback.released) return;
      browsing.reconcileSource(session);
      session.sse.sequence++;
      for (const listener of [...session.sse.listeners]) listener();
    },
    recognized(session) {
      session.browsing.pendingBrowse?.onRecognized?.();
      if (session.browsing.sourceId !== 'smart') return;
      if (browsing.reconcileSource(session)) runtime.publish(session);
      else session.browsing.activeBrowse?.onRecognized?.();
    },
    detached(session, work) { tracked(work).catch(error => { if (!session.playback.released && !closed && !cancelled(error)) { session.playback.error = codeOf(error); runtime.publish(session); } }); },
    isActive(session, domain, token) {
      if (closed || session.playback.released) return false;
      if (domain === 'playback') return !session.playback.stopped && session.playback.activeResolution === token;
      if (domain === 'browsing') return session.browsing.activeBrowse === token;
      if (domain === 'pendingBrowse') return session.browsing.pendingBrowse === token;
      if (domain === 'search') return session.candidates.activeSearch === token;
      if (domain === 'metadata') return session.metadata.activeTask === token;
      if (domain === 'init') return session.entry.activeInit === token;
      return false;
    },
    runIO, currentSource, sourceAllowed, smartSourceAllowed, currentManual, excluded, selectionError,
    onReplacingCurrent(session, previous) { return onReplacingCurrent(session, previous); },
  });

  const danmaku = createDanmakuService({ data, get, debug });
  const metadata = createSessionMetadata({ runtime });
  const candidates = createSessionCandidates({ runtime, metadata });
  const browsing = createSessionBrowsing({ runtime, metadata, candidates });
  const selection = createSessionSelection({ runtime, metadata, candidates, browsing });
  const snapshot = createSessionSnapshot({ runtime, metadata, browsing, selection });
  const lifecycle = createSessionLifecycle({ runtime, metadata, candidates, browsing, selection, snapshot });
  onReplacingCurrent = async (session, previous) => {
    lifecycle.cancelSyncTimer(session);
    if (!previous || !previous.hasProgress) return;
    lifecycle.report(session, 'stopped', previous, true);
    const ended = Boolean(previous.endedRecorded);
    const unchanged = lifecycle.isProgressCommitted(previous, {
      position: session.playback.position,
      duration: session.playback.duration,
      paused: session.playback.paused,
      ended,
    });
    if (!unchanged) {
      await lifecycle.saveHistory(session, previous, ended, { immediate: true });
    } else if (!previous.lastCommittedState?.immediate) {
      await syncHooks?.releaseHistoryOutbox?.(session.identity.targetId);
    }
  };
  const commands = createSessionCommands({ runtime, metadata, candidates, browsing, selection, lifecycle, snapshot });

  async function refreshPreferences() {
    await library.ready;
    const next = preferences();
    if (!observedReady) {
      observedPreferences = next;
      observedReady = true;
      for (const session of sessions.values()) runtime.publish(session);
      return;
    }
    const previous = observedPreferences;
    if (isDeepStrictEqual(previous, next)) return;
    observedPreferences = next;
    const policyFields = ['ruleOrder', 'panOrder', 'keywords', 'siteCleanKeywords'];
    const policyChanged = !isDeepStrictEqual(fields(previous, policyFields), fields(next, policyFields));
    for (const session of sessions.values()) {
      if (policyChanged) {
        for (const candidate of session.candidates.items.values()) {
          if (!candidates.candidateAllowed(session, candidate, { gate: false })) session.candidates.excluded.add(candidate.id);
        }
        runtime.publish(session);
      }
      else runtime.publish(session);
    }
  }

  function events(id, after = -1, signal) {
    const session = get(id);
    requireValue(Number.isSafeInteger(after) && after >= -1);
    return createSnapshotStream({
      listeners: session.sse.listeners,
      isClosed: () => closed || session.playback.released,
      getSequence: () => session.sse.sequence,
      getSnapshot: () => snapshot.build(session),
      after,
      signal,
    });
  }

  return {
    open: (...args) => tracked(lifecycle.open(...args)),
    command: (input, options) => commands.command(input, options),
    inspectBrowse: (input, options) => commands.inspectBrowse(input, options),
    async resolvePlay(input, options) {
      const res = await selection.resolvePlay(input, options);
      if (input?.action === 'route.identity' || input?.action === 'refresh_upstream') return res;
      return { ...res, snapshot: snapshot.build(get(res.sessionId)) };
    },
    release: input => lifecycle.releaseSession(get(input.sessionId), input),
    reportProgress: (input, options) => commands.reportProgress(input, options),
    blockSource: (input, options) => commands.blockSource(input, options),
    recognizeMediaChapters: (input, options) => commands.recognizeMediaChapters(input, options),
    events,
    snapshot: input => snapshot.build(get(input.sessionId)),
    async settingsChanged() {
      await refreshPreferences();
    },
    library(input) { return library.read(input); },
    async searchSite({ sourceKey, query, page = 1 }, { signal } = {}) {
      requireValue(text(sourceKey) && text(query) && Number.isSafeInteger(page) && page > 0);
      const source = (await sourceRegistry.liveSources({ signal })).find(value => value.key === sourceKey);
      requireValue(source, 'NOT_FOUND');
      requireValue(source.enabled !== false, 'SOURCE_DISABLED');
      const result = await data.search(source, query, page, { signal, timeoutMs: 15_000 });
      return { sourceKey, sourceName: source.name, page, hasMore: result.hasMore === true,
        items: result.items.map(item => ({ detailId: item.vod_id ?? item.id ?? item.detailId,
          title: item.vod_name ?? item.title ?? item.name ?? '', remark: item.vod_remarks ?? item.remark ?? '',
          poster: normalizeSafePoster(item.vod_pic ?? (typeof item.pic === 'string' ? item.pic : (item.pic?.large ?? item.pic?.normal)) ?? item.cover_url ?? item.poster) })) };
    },
    history(input) { return library.listHistory(input); },
    async removeLibrary(input) {
      requireValue(object(input) && ['history', 'blocks'].includes(input.kind));
      if (input.kind === 'history') {
        requireValue(input.id == null || text(input.id));
        const removed = await library.removeLibraryEntries({ kind: input.kind, id: input.id ?? null, block: input.block ?? null, targetId: input.targetId ?? null });
        for (const session of sessions.values()) {
          if (input.id != null && session.identity.targetId !== input.id) continue;
          session.entry.initialHistory = null;
          if (session.playback.current) session.playback.current.lastCommittedState = null;
          session.playback.resumePosition = 0;
          session.playback.resumeCandidateId = null;
          if (session.playback.current == null) {
            session.playback.activePlayIntent = null;
            session.playback.position = 0;
            session.playback.duration = 0;
          }
          runtime.publish(session);
        }
        return removed;
      }
      requireValue((input.id == null || text(input.id)) && (input.block == null || object(input.block)) && (input.targetId == null || text(input.targetId)));
      await library.removeLibraryEntries({ kind: input.kind, id: input.id ?? null, block: input.block ?? null, targetId: input.targetId ?? null });
      return library.read();
    },
    danmaku(input) { return tracked(danmaku.read(input)); },
    prefetchPlay(input, options) { return selection.prefetchPlay(input, options); },
    async updateManual(input) {
      requireValue(object(input) && ['save', 'remove', 'removeTarget'].includes(input.action));
      let previous, updated;
      if (input.action === 'removeTarget') {
        requireValue(text(input.targetId));
        const normalizedTargetId = library.normalizeTargetId(input.targetId);
        previous = library.read().manual.filter(row => row.targetId === normalizedTargetId);
        await library.removeManualByTarget(normalizedTargetId);
        if ([...sessions.values()].some(session => !session.playback.released && session.identity.targetId === normalizedTargetId)) await lifecycle.refreshSources();
        return library.read().manual;
      } else if (input.action === 'remove') {
        requireValue(text(input.id));
        previous = library.read().manual.find(row => row?.id === input.id);
        await library.removeManual(input.id);
      } else {
          requireValue(object(input.item) && text(input.item.targetId) &&
            (text(input.item.sourceKey) && isIdentifier(input.item.detailId) || object(input.item.share) && text(input.item.provider)));
          const id = input.item.id ?? randomUUID();
          requireValue(text(id));
          const normalizedTargetId = library.normalizeTargetId(input.item.targetId);
          previous = library.read().manual.find(row => row?.id === id);
          const item = {
            ...fields(input.item, ['kind', 'title', 'name', 'sourceKey', 'detailId', 'provider',
              'seasonHint', 'enabled', 'autoDisable']),
            targetId: normalizedTargetId,
            id,
            failureCount: 0,
          };
          if (input.item.share !== undefined) {
            requireValue(object(input.item.share));
            item.share = fields(input.item.share, ['url', 'password']);
            let url;
            try { url = new URL(item.share.url); } catch { throw fail('INVALID_REQUEST'); }
            requireValue(['https:', 'http:'].includes(url.protocol) && !url.username && !url.password);
          }
          updated = item;
          await library.upsertManual(item);
      }
      const affectedTargetIds = new Set([previous?.targetId, updated?.targetId].filter(Boolean));
      const affected = [...sessions.values()].some(session => !session.playback.released && affectedTargetIds.has(session.identity.targetId));
      if (affected) await lifecycle.refreshSources();
      return library.read().manual;
    },
    invalidate: lifecycle.invalidate,
    updateSourceDisplay: lifecycle.updateSourceDisplay,
    close() {
      return closing ??= (async () => {
        closed = true;
        closeController.abort(fail('CLOSED'));
        const results = await Promise.allSettled([...sessions.values()].map(session =>
          lifecycle.destroySession(session)));
        await danmaku.close();
        await Promise.allSettled([...jobs]);
        sessionsByKey.clear();
        const failure = results.find(result => result.status === 'rejected');
        if (failure) throw failure.reason;
      })();
    },
    diagnostics() {
      let activeEventStreams = 0;
      let attachedSessions = 0;
      for (const session of sessions.values()) {
        activeEventStreams += session.sse.listeners.size;
        if (session.sse.attached) attachedSessions++;
      }
      return {
        closed,
        activeSessions: sessions.size,
        attachedSessions,
        activeJobs: jobs.size,
        activeCalculations: 0,
        activeEventStreams,
      };
    },
  };
}
