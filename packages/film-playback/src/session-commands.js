import { recognizeChapters } from './chapters.js';
import { codeOf, fail, fields, identity, isIdentifier, object, playbackTime, requireValue, text } from './identity.js';
import { cancelled } from './session-helpers.js';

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

  async function command(input) {
    requireValue(object(input) && text(input.action));
    const session = runtime.get(input.sessionId);
    switch (input.action) {
      case 'browse.source': {
        requireValue(text(input.sourceId));
        session.browsing.userBrowsedSource = true;
        if (session.playback.playIntent.sourceFilter && input.sourceId !== session.browsing.sourceId) delete session.playback.playIntent.sourceFilter;
        const work = browsing.selectSource(session, input.sourceId, input.season !== undefined ? { season: input.season } : {});
        detachedBrowsing(session, work);
        break;
      }
      case 'browse.line': {
        requireValue(isIdentifier(input.lineId) && text(session.browsing.sourceId));
        detachedBrowsing(session, browsing.selectSource(session, session.browsing.sourceId, { lineId: input.lineId }));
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
      case 'episodes.more': detachedBrowsing(session, browsing.loadMoreSmartEpisodes(session)); break;
      case 'search.more': {
        if (session.candidates.noSources) break;
        delete session.playback.playIntent.sourceFilter;
        runtime.detached(session, (async () => {
          await session.entry.initialization;
          const token = {};
          session.candidates.activeSearch = token;
          for (const source of session.candidates.sources.filter(value => value.enabled !== false && value.searchable !== false)) {
            if (!runtime.isActive(session, 'search', token)) break;
            await candidates.searchPage(session, source, token);
          }
          if (runtime.isActive(session, 'search', token) && session.metadata.sources.length === 0 &&
              !session.browsing.userBrowsedSource && browsing.hasSmartList(session) && session.browsing.sourceId !== 'smart') {
            await browsing.selectSource(session, 'smart');
          }
        })());
        break;
      }
      case 'search.update': {
        requireValue(typeof input.query === 'string' && input.query.trim().length > 0, 'INVALID_REQUEST');
        await searchUpdate({ sessionId: input.sessionId, query: input.query.trim() });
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
        session.playback.shortVideo = input.enabled;
        runtime.publish(session);
        break;
      case 'stop': await lifecycle.stop(session); break;
      default: throw fail('INVALID_REQUEST');
    }
    return snapshot.build(session);
  }

  async function searchUpdate(input) {
    requireValue(object(input) && text(input.query), 'INVALID_REQUEST');
    const session = runtime.get(input.sessionId);
    session.identity.keyword = text(input.query);
    session.candidates.discoveryComplete = false;
    session.candidates.activeSearch = {};
    session.playback.activeResolution = null;
    for (const state of session.candidates.search.values()) {
      state.page = 0;
      state.completed = false;
      state.loading = false;
      state.error = null;
      state.seen.clear();
      delete state.work;
    }
    session.candidates.results = [];
    session.candidates.resultKeys.clear();
    session.candidates.items.clear();
    session.playback.playIntent = { mode: 'smart', kind: session.identity.kind,
      ...(session.identity.kind === 'tv' ? { season: session.browsing.season ?? 1, episode: 1 } : {}) };
    session.playback.current?.release?.();
    session.playback.current = null;
    session.candidates.excluded.clear();
    session.playback.selectionError = null;
    session.playback.error = null;
    session.playback.stage = 'searching';
    const snapshotValue = snapshot.build(session);
    runtime.publish(session);
    for (const source of session.candidates.sources) {
      runtime.detached(session, candidates.searchPage(session, source, session.candidates.activeSearch));
    }
    return snapshotValue;
  }

  async function reportProgress(input) {
    requireValue(object(input) && text(input.sessionId) && text(input.occurrenceId));
    const session = runtime.get(input.sessionId), current = session.playback.current;
    requireValue(current?.occurrenceId === input.occurrenceId, 'STALE_SESSION');
    const position = playbackTime(input.position), duration = playbackTime(input.duration);
    requireValue(typeof input.paused === 'boolean');
    const changedPause = session.playback.paused !== input.paused;
    session.playback.position = position;
    session.playback.duration = duration;
    session.playback.paused = input.paused;
    await lifecycle.saveHistory(session, current);
    if (runtime.isClosed() || session.playback.released || session.playback.current !== current) return snapshot.build(session);
    lifecycle.report(session, 'progress', current, changedPause);
    runtime.publish(session);
    return snapshot.build(session);
  }

  async function blockSource(input) {
    requireValue(object(input) && text(input.sessionId) && text(input.occurrenceId));
    const session = runtime.get(input.sessionId), selected = session.playback.current;
    requireValue(selected?.occurrenceId === input.occurrenceId, 'STALE_SESSION');
    requireValue(input.wholeItem === undefined || typeof input.wholeItem === 'boolean', 'INVALID_REQUEST');
    const candidate = selected.candidate, wholeItem = input.wholeItem === true;
    const block = { targetId: session.identity.targetId, sourceKey: candidate.source.key,
      detailId: candidate.detailId ?? candidate.source.detailId, ...(wholeItem ? {} : { lineId: candidate.lineId }) };
    await library.addBlock(block);
    if (session.playback.current !== selected) return snapshot.build(session);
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

  return { command, searchUpdate, reportProgress, blockSource, recognizeMediaChapters };
}
