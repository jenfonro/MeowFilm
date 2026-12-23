import { isDeepStrictEqual } from 'node:util';
import { randomUUID } from 'node:crypto';
import { isSmartSiteAllowed, readPreferences } from './policy.js';
import { createFilmCatalog } from './catalog.js';
import { createSnapshotStream } from '@meowfilm/runtime-bridge/sse';
import { codeOf, fail, fields, isIdentifier, object, requireValue, text } from './identity.js';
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
}) {
  const sessions = new Map();
  const sessionsByKey = new Map();
  const jobs = new Set();
  const episodeMaps = new WeakMap();
  let closed = false, closing;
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
    requireValue(session && !session.playback.released, 'NOT_FOUND');
    return session;
  }

  function tracked(work) {
    jobs.add(work);
    void work.finally(() => jobs.delete(work)).catch(() => {});
    return work;
  }

  async function runIO(session, token, source, candidate, operation) {
    const activity = { token, source, candidate };
    session.playback.runActivity = activity;
    try { return await operation(); }
    finally { if (session.playback.runActivity === activity) session.playback.runActivity = null; }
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
    data, library, streamCleaner, rules, sourceRegistry, catalog, debug,
    sessions, sessionsByKey, episodeMaps,
    isClosed: () => closed, preferences, get, tracked,
    publish(session) { if (session.playback.released) return; session.sse.sequence++; for (const listener of [...session.sse.listeners]) listener(); },
    detached(session, work) { tracked(work).catch(error => { if (!session.playback.released && !closed && !cancelled(error)) { session.playback.error = codeOf(error); runtime.publish(session); } }); },
    isActive(session, domain, token) {
      if (closed || session.playback.released) return false;
      if (domain === 'playback') return !session.playback.stopped && session.playback.activeResolution === token;
      if (domain === 'browsing') return session.browsing.activeBrowse === token;
      if (domain === 'search') return session.candidates.activeSearch === token;
      if (domain === 'metadata') return session.metadata.activeTask === token;
      if (domain === 'init') return session.entry.activeInit === token;
      return false;
    },
    runIO, currentSource, sourceAllowed, smartSourceAllowed, currentManual, excluded, selectionError,
    onReplacingCurrent(session, previous) { return onReplacingCurrent(session, previous); },
  });

  const metadata = createSessionMetadata({ runtime });
  const candidates = createSessionCandidates({ runtime, metadata });
  const browsing = createSessionBrowsing({ runtime, metadata, candidates });
  const selection = createSessionSelection({ runtime, metadata, candidates, browsing });
  const snapshot = createSessionSnapshot({ runtime, metadata, browsing, selection });
  const lifecycle = createSessionLifecycle({ runtime, metadata, candidates, browsing, selection, snapshot });
  onReplacingCurrent = (session, previous) => {
    if (previous.prewarm) return;
    lifecycle.report(session, 'stopped', previous, true);
    return lifecycle.saveHistory(session, previous);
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
          if (!candidates.candidateAllowed(session, candidate)) session.candidates.excluded.add(candidate.id);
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
    command: commands.command,
    async resolvePlay(input, options) { const res = await selection.resolvePlay(input, options); return { ...res, snapshot: snapshot.build(get(res.sessionId)) }; },
    release: input => lifecycle.releaseSession(get(input.sessionId), input),
    reportProgress: (input, options) => commands.reportProgress(input, options),
    blockSource: (input, options) => commands.blockSource(input, options),
    recognizeMediaChapters: (input, options) => commands.recognizeMediaChapters(input, options),
    events,
    snapshot: input => snapshot.build(get(input.sessionId)),
    async settingsChanged() {
      await refreshPreferences();
    },
    library(input) { return library.list(input); },
    async removeLibrary(input) {
      requireValue(object(input) && ['history', 'blocks'].includes(input.kind));
      if (input.kind === 'history') {
        requireValue(input.id == null || text(input.id));
        await library.removeLibraryEntries({ kind: input.kind, id: input.id ?? null, block: input.block ?? null });
        for (const session of sessions.values()) {
          if (input.id != null && session.identity.targetId !== input.id) continue;
          session.entry.initialHistory = null;
          session.playback.resumePosition = 0;
          session.playback.resumeCandidateId = null;
          if (session.playback.current == null) {
            session.playback.activePlayIntent = null;
            session.playback.position = 0;
            session.playback.duration = 0;
          }
          runtime.publish(session);
        }
      } else {
        requireValue((input.id == null || text(input.id)) && (input.block == null || object(input.block)));
        const blockId = input.id != null ? text(input.id) : (text(input.block?.id) || null);
        const target = input.block != null && !blockId
          ? fields(input.block, ['targetId', 'sourceKey', 'detailId', 'lineId'])
          : null;
        await library.removeLibraryEntries({ kind: input.kind, id: input.id ?? null, block: input.block ?? null });
      }
      return library.list();
    },
    async updateManual(input) {
      requireValue(object(input) && ['save', 'remove'].includes(input.action));
      let previous, updated;
      if (input.action === 'remove') {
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
      for (const session of sessions.values()) {
        if (session.playback.released || !affectedTargetIds.has(session.identity.targetId)) continue;
        await lifecycle.refreshSources();
      }
      return library.read().manual;
    },
    invalidate: lifecycle.invalidate,
    updateSourceDisplay: lifecycle.updateSourceDisplay,
    close() {
      return closing ??= (async () => {
        closed = true;
        const results = await Promise.allSettled([...sessions.values()].map(session =>
          lifecycle.destroySession(session)));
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
