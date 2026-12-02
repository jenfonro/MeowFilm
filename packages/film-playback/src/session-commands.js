import { recognizeChapters } from './chapters.js';
import { clone, codeOf, fail, fields, identity, isIdentifier, object, playbackTime, requireValue, text } from './identity.js';
import { cancelled } from './session-helpers.js';

export function createSessionCommands(ctx) {
  const { library } = ctx;

  function detachedBrowsing(session, work) {
    const generation = session.browseGeneration;
    ctx.tracked(work).catch(error => {
      if (!ctx.isClosed() && !session.released && generation === session.browseGeneration && !cancelled(error)) {
        session.browsing = { ...session.browsing, loading: false, refreshing: false, error: codeOf(error) };
        ctx.publish(session);
      }
    });
  }

  async function command(input) {
    requireValue(object(input) && text(input.action));
    const session = ctx.get(input.sessionId);
    switch (input.action) {
      case 'browse.source': {
        requireValue(text(input.sourceId));
        session.userBrowsedSource = true;
        if (session.playIntent.sourceFilter && input.sourceId !== session.browsing.sourceId) delete session.playIntent.sourceFilter;
        session.browseWork = ctx.browsing.selectSource(session, input.sourceId,
          input.season !== undefined ? { season: input.season } : {});
        detachedBrowsing(session, session.browseWork);
        break;
      }
      case 'browse.line':
        requireValue(isIdentifier(input.lineId) && text(session.browsing.sourceId));
        session.browseWork = ctx.browsing.selectSource(session, session.browsing.sourceId, { lineId: input.lineId });
        detachedBrowsing(session, session.browseWork);
        break;
      case 'browse.season': {
        requireValue(Number.isSafeInteger(input.season) && input.season >= 0);
        const sourceId = text(input.sourceId) || session.browsing.sourceId;
        requireValue(sourceId, 'NOT_FOUND');
        session.browseWork = ctx.browsing.selectSource(session, sourceId, { season: input.season });
        detachedBrowsing(session, session.browseWork);
        break;
      }
      case 'browse.refresh': {
        requireValue(input.refresh === undefined || typeof input.refresh === 'boolean');
        const sourceId = text(input.sourceId) || session.browsing.sourceId;
        if (sourceId) {
          session.browseWork = ctx.browsing.selectSource(session, sourceId, { refresh: input.refresh !== false });
          detachedBrowsing(session, session.browseWork);
        }
        break;
      }
      case 'episodes.more': detachedBrowsing(session, ctx.browsing.loadMoreSmartEpisodes(session)); break;
      case 'search.more': {
        if (session.noSources) break;
        delete session.playIntent.sourceFilter;
        ctx.detached(session, (async () => {
          await session.initialization;
          const epoch = session.searchGeneration;
          for (const source of session.sources.filter(value => value.enabled !== false && value.searchable !== false)) {
            if (session.released || ctx.isClosed() || epoch !== session.searchGeneration) break;
            await ctx.candidates.searchPage(session, source);
          }
          if (!session.released && !ctx.isClosed() && session.metadataSources.length === 0 &&
              !session.userBrowsedSource && ctx.browsing.hasSmartList(session) && session.browsing.sourceId !== 'smart') {
            await ctx.browsing.selectSource(session, 'smart');
          }
        })());
        break;
      }
      case 'search.update': {
        requireValue(typeof input.query === 'string' && input.query.trim().length > 0, 'INVALID_REQUEST');
        session.keyword = input.query.trim();
        session.searchGeneration++;
        session.discoveryComplete = false;
        ctx.publish(session);
        break;
      }
      case 'preview': {
        requireValue(typeof input.enabled === 'boolean');
        await library.update(document => {
          document.previewTargets = [...document.previewTargets.filter(id => id !== session.targetId),
            ...(input.enabled ? [session.targetId] : [])];
        });
        session.previewEpisodes = input.enabled;
        ctx.publish(session);
        break;
      }
      case 'shortvideo':
        requireValue(typeof input.enabled === 'boolean');
        session.shortVideo = input.enabled;
        ctx.publish(session);
        break;
      case 'stop':
        await ctx.lifecycle.stop(session);
        break;
      default: throw fail('INVALID_REQUEST');
    }
    return ctx.snapshot.build(session);
  }

  async function searchUpdate(input) {
    requireValue(object(input) && text(input.query), 'INVALID_REQUEST');
    const session = ctx.get(input.sessionId);
    session.keyword = text(input.query);
    session.searchGeneration++;
    for (const state of session.search.values()) {
      state.page = 0;
      state.completed = false;
      state.loading = false;
      state.error = null;
      state.seen.clear();
      delete state.work;
    }
    session.results = [];
    session.resultKeys.clear();
    session.candidates.clear();
    session.playIntent = { mode: 'smart', kind: session.kind,
      ...(session.kind === 'tv' ? { season: session.browsing.season ?? 1, episode: 1 } : {}) };
    session.current = null;
    session.excluded.clear();
    session.generation++;
    session.selectionError = null;
    session.error = null;
    session.stage = 'searching';
    const snapshot = ctx.snapshot.build(session);
    ctx.publish(session);
    for (const source of session.sources) ctx.detached(session, ctx.candidates.searchPage(session, source));
    return snapshot;
  }

  async function reportProgress(input) {
    requireValue(object(input) && text(input.sessionId) && text(input.occurrenceId));
    const session = ctx.get(input.sessionId), current = session.current;
    requireValue(current?.occurrenceId === input.occurrenceId, 'STALE_SESSION');
    const position = playbackTime(input.position), duration = playbackTime(input.duration);
    requireValue(typeof input.paused === 'boolean');
    const changedPause = session.paused !== input.paused;
    const changedPausedPosition = input.paused && session.position !== position;
    session.position = position;
    session.duration = duration;
    session.paused = input.paused;
    if (changedPause || changedPausedPosition || Date.now() - session.lastHistoryWrite >= 12_000) {
      await ctx.lifecycle.saveHistory(session, current);
      if (ctx.isClosed() || session.released || session.current !== current) return ctx.snapshot.build(session);
    }
    ctx.lifecycle.report(session, 'progress', current, changedPause);
    ctx.publish(session);
    return ctx.snapshot.build(session);
  }

  async function blockSource(input) {
    requireValue(object(input) && text(input.sessionId) && text(input.occurrenceId));
    const session = ctx.get(input.sessionId), selected = session.current;
    requireValue(selected?.occurrenceId === input.occurrenceId, 'STALE_SESSION');
    requireValue(input.wholeItem === undefined || typeof input.wholeItem === 'boolean', 'INVALID_REQUEST');
    const candidate = selected.candidate, generation = session.generation, wholeItem = input.wholeItem === true;
    await library.update(document => {
      const block = { targetId: session.targetId, sourceKey: candidate.source.key,
        detailId: candidate.detailId ?? candidate.source.detailId, ...(wholeItem ? {} : { lineId: candidate.lineId }) };
      const key = identity(fields(block, ['targetId', 'sourceKey', 'detailId', 'lineId']));
      if (!document.blocks.some(row => !row.errorCode &&
          identity(fields(row, ['targetId', 'sourceKey', 'detailId', 'lineId'])) === key)) document.blocks.push(block);
    });
    if (!ctx.valid(session, generation)) return ctx.snapshot.build(session);
    ctx.excluded(session, candidate);
    if (session.affinity?.sourceKey === candidate.source.key &&
        session.affinity.detailId === (candidate.detailId ?? candidate.source.detailId) &&
        (wholeItem || session.affinity.lineId === candidate.lineId)) session.affinity = null;
    return { blocked: true, snapshot: ctx.snapshot.build(session) };
  }

  async function recognizeMediaChapters(input) {
    requireValue(object(input) && text(input.sessionId) && text(input.occurrenceId));
    const session = ctx.get(input.sessionId), current = session.current;
    requireValue(current?.occurrenceId === input.occurrenceId, 'STALE_SESSION');
    return recognizeChapters(input.chapters);
  }

  return { command, searchUpdate, reportProgress, blockSource, recognizeMediaChapters };
}
